import Foundation

/// How to start a speech engine.
public struct EngineCommand: Sendable, Equatable {
    /// A path, or the name of a program to be looked for in the usual places.
    public var program: String
    public var arguments: [String]
    /// Added to this app's own environment.
    public var environment: [String: String]
    /// The language of the call ("en", "nl"). Nil leaves it to the engine.
    public var language: String?

    public init(program: String, arguments: [String] = [], environment: [String: String] = [:], language: String? = nil) {
        self.program = program
        self.arguments = arguments
        self.environment = environment
        self.language = language
    }
}

/// How patient `EngineProcess` is, in seconds.
public struct EngineLimits: Sendable, Equatable {
    /// Loading the model.
    public var load = 120.0
    /// Sound of one channel kept for an engine that is behind. Beyond it what waits is given up, as one
    /// hole, and the engine goes on with what is said now. More than `RecordingOptions.behind`: that much
    /// comes at once when the model has loaded, and the engine needs time to show that it catches up.
    public var behind = 90.0
    /// An engine that takes no sound for this long hangs.
    public var stall = 20.0
    /// Finishing the last lines after the call.
    public var finish = 15.0
    /// How many times in one call an engine that crashed is started again.
    public var restarts = 3
    public init() {}
}

/// Why there is no live transcript, as a sentence for the owner.
public struct EngineProblem: Error, Equatable, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(_ sentence: String) { description = sentence }
    public var errorDescription: String? { description }
}

/// A speech engine in a process of its own. A crash of the engine cannot touch the recording, and all its
/// memory is given back when the call ends. The protocol is described in `MeetingKit/engines/README.md`.
///
/// Whatever goes wrong after `prepare`, no sound disappears unseen: each stretch either comes back as
/// text (or as heard and wordless), or is reported as `missed`.
public actor EngineProcess: LiveTranscriber {
    static let version = 1

    public nonisolated let events: AsyncStream<LiveEvent>
    private let out: AsyncStream<LiveEvent>.Continuation
    private nonisolated let label: Label
    /// What the engine calls itself; before it has said so, the name of the program.
    public nonisolated var name: String { label.text }

    private enum Phase { case idle, loading, ready, gaveUp(String), finished }

    private let command: EngineCommand
    private let limits: EngineLimits
    private let time: RecordingClock

    private var phase = Phase.idle
    private var child: EngineChild?
    private var run = 0
    private var restarts = 0
    private var finishing = false
    private var askedToFinish = false
    private var loaded: CheckedContinuation<Void, Error>?
    private var finished: [CheckedContinuation<Void, Never>] = []
    private var timers: [Task<Void, Never>] = []
    private var engineSays: String?
    public private(set) var failure: String?

    /// Sound that the engine has not taken yet, and how many seconds of it per channel.
    private var queue: [AudioBlock] = []
    private var queued: [AudioChannel: Double] = [:]
    /// When the block that is being written now was handed over; nil when nothing is on its way.
    private var writingSince: Date?
    /// Sound the engine has, but has said nothing about yet, per channel.
    private var unheard = Unheard()
    private var sent: [AudioChannel: Double] = [:]

    public init(_ command: EngineCommand, limits: EngineLimits = .init(), time: RecordingClock = .system) {
        self.command = command
        self.limits = limits
        self.time = time
        label = Label((command.program as NSString).lastPathComponent)
        (events, out) = AsyncStream.makeStream()
    }

    deinit {
        child?.kill()
        timers.forEach { $0.cancel() }
        out.finish()
    }

    // MARK: LiveTranscriber

    public func prepare() async throws {
        switch phase {
        case .ready: return
        case .idle: break
        case .loading: throw EngineProblem("The speech engine is already being started.")
        case .gaveUp(let why): throw EngineProblem(why)
        case .finished: throw EngineProblem("This speech engine is finished; a new recording needs a new one.")
        }
        do { try launch() } catch {
            let problem = (error as? EngineProblem) ?? EngineProblem("The speech engine cannot be started: \(error.localizedDescription)")
            giveUp(problem.description)
            throw problem
        }
        timers.append(Task { [weak self, time, limits] in
            while (try? await time.sleep(min(1, limits.stall / 4))) != nil { await self?.checkForStall() }
        })
        try await withCheckedThrowingContinuation { loaded = $0 }
    }

    public func feed(_ block: AudioBlock) {
        if case .gaveUp(let why) = phase {
            out.yield(.missed(channel: block.channel, start: block.start, end: block.end, reason: why))
            return
        }
        if case .finished = phase { return }
        guard !finishing, !block.samples.isEmpty, block.start.isFinite else { return }
        queue.append(block)
        queued[block.channel, default: 0] += block.duration
        if queued[block.channel, default: 0] > limits.behind {
            // All of it, not the oldest second again and again: one hole can be read around, a sieve cannot.
            var why = "the speech engine could not keep up"
            if case .loading = phase { why = "the speech engine was still loading" }
            missQueue(why)
        }
        pump()
    }

    public func finish() async {
        if case .finished = phase { return }
        if !finishing {
            finishing = true
            if child == nil { close(); return }
            // The call was over before the model was there: nobody waits for that. An engine that comes back
            // after a crash gets its time: sound is waiting for it.
            if loaded != nil { child?.kill() }
            pump()
            timers.append(Task { [weak self, time, limits] in
                if (try? await time.sleep(limits.finish)) != nil { await self?.outOfTime() }
            })
        }
        await withCheckedContinuation { finished.append($0) }
    }

    /// Lines from the engine that made no sense, for a test or a log.
    var rubbish: Int { child?.rubbish ?? 0 }
    var processID: Int32? { child?.pid }
    var waiting: Int { queue.count }

    // MARK: starting

    private func launch() throws {
        let program = try Self.find(command.program)
        let environment = ProcessInfo.processInfo.environment.merging(command.environment) { $1 }
        let child = try EngineChild(program: program, arguments: command.arguments, environment: environment)
        self.child = child
        run += 1
        phase = .loading
        writingSince = nil
        askedToFinish = false
        engineSays = nil
        let run = self.run
        Task { [weak self] in
            for await output in child.output {
                await self?.take(output, run)
                if case .message = output { child.handled() }
            }
        }
        timers.append(Task { [weak self, time, limits] in
            if (try? await time.sleep(limits.load)) != nil { await self?.loadedTooLong(run) }
        })
    }

    /// An app started from the Dock knows only the system's own folders, so the usual ones are added.
    static func find(_ program: String) throws -> URL {
        let missing = EngineProblem("The speech engine cannot be started: there is no program \"\(program)\" on this computer. "
            + "Install it or choose another engine; MeetingKit/engines/README.md says how.")
        let fm = FileManager.default
        if program.contains("/") {
            let path = (program as NSString).expandingTildeInPath
            guard fm.isExecutableFile(atPath: path) else { throw missing }
            return URL(fileURLWithPath: path)
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let home = fm.homeDirectoryForCurrentUser.path
        for folder in path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", "/usr/bin"] {
            let full = folder + "/" + program
            if !program.isEmpty, fm.isExecutableFile(atPath: full) { return URL(fileURLWithPath: full) }
        }
        throw missing
    }

    private func loadedTooLong(_ run: Int) {
        guard run == self.run, case .loading = phase else { return }
        giveUp("The speech engine was not ready after \(Int(limits.load.rounded(.up))) seconds and was stopped.")
    }

    // MARK: what the engine says

    private func take(_ output: EngineChild.Output, _ run: Int) {
        guard run == self.run, child != nil else { return }
        switch output {
        case .written: writingSince = nil; pump()
        case .ended(let end): ended(end)
        case .message(let m): take(m)
        }
    }

    private func take(_ m: EngineMessage) {
        switch m.type {
        case "hello":
            guard m.version == Self.version else {
                giveUp("The speech engine speaks version \(m.version.map(String.init) ?? "?") of the protocol; this app knows version \(Self.version).")
                return
            }
            if let name = m.name.map({ Self.line($0, 100) }), !name.isEmpty { label.text = name }
            if let wanted = command.language, let known = m.languages, !known.isEmpty, !known.contains(wanted) {
                giveUp("The speech engine \(name) does not know the language \"\(wanted)\". It knows: \(known.prefix(20).joined(separator: ", ")).")
                return
            }
            var start: [String: Any] = ["type": "start", "version": Self.version, "rate": AudioBlock.sampleRate]
            start["language"] = command.language
            if let data = try? JSONSerialization.data(withJSONObject: start, options: .sortedKeys) { child?.write(data + Data("\n".utf8)) }
        case "ready":
            // `finish` ends an engine that is still loading. This may have been on its way then.
            guard case .loading = phase, !(finishing && loaded != nil) else { return }
            phase = .ready
            loaded?.resume()
            loaded = nil
            pump()
        case "error":
            let said = Self.line(m.message ?? "The speech engine reported an error.", 500)
            engineSays = said
            if case .loading = phase, m.fatal ?? true { giveUp(said) } else if m.fatal ?? false { child?.kill() }
        case "partial", "final", "missed", "heard":
            guard case .ready = phase, let channel = m.channel, let known = sent[channel] else { return }
            // An engine cannot know about sound it was not given.
            func at(_ t: Double?) -> Double? { t.map { min(max(0, $0), known) } }
            let text = Self.line(m.text ?? "", 10_000)
            if m.type == "heard" {
                if let end = at(m.end) { unheard.heard(channel, until: end) }
            } else if m.type == "partial", let start = at(m.start) {
                unheard.heard(channel, until: start)
                out.yield(.partial(channel: channel, start: start, text: text))
            } else if let start = at(m.start), let end = at(m.end), end >= start {
                unheard.heard(channel, until: end)
                if m.type == "missed" {
                    out.yield(.missed(channel: channel, start: start, end: end, reason: Self.line(m.reason ?? "the speech engine skipped this part", 300)))
                } else {
                    let words = (m.words ?? []).filter { $0.start >= start - 0.5 && $0.end <= end + 0.5 && $0.end >= $0.start }
                    let voice = m.speaker.map { Self.line($0, 50) }
                    out.yield(.final(channel: channel, start: start, end: end, text: text, words: words, speaker: voice == "" ? nil : voice))
                }
            }
        default: break // A newer engine may say more than this app understands.
        }
    }

    private static func line(_ s: String, _ most: Int) -> String {
        String(s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ").prefix(most))
    }

    // MARK: sound

    private func pump() {
        guard case .ready = phase, let child, writingSince == nil else { return }
        if !queue.isEmpty {
            let block = queue.removeFirst()
            queued[block.channel, default: 0] -= block.duration
            writingSince = time.now()
            sent[block.channel] = max(sent[block.channel] ?? 0, block.end)
            unheard.add(block)
            child.write(Self.encode(block))
        } else if finishing, !askedToFinish {
            askedToFinish = true
            child.write(Data("{\"type\":\"finish\"}\n".utf8))
            child.endInput()
        }
    }

    static func encode(_ block: AudioBlock) -> Data {
        let sound = block.samples.withUnsafeBytes { Data($0) }.base64EncodedString()
        return Data("{\"type\":\"sound\",\"channel\":\"\(block.channel.rawValue)\",\"start\":\(block.start),\"samples\":\"\(sound)\"}\n".utf8)
    }

    private func missQueue(_ why: String) {
        var given = Unheard()
        queue.forEach { given.add($0) }
        given.takeMissed(why).forEach { out.yield($0) }
        queue = []
        queued = [:]
    }

    private func missUnheard(_ why: String) { unheard.takeMissed(why).forEach { out.yield($0) } }

    // MARK: trouble and the end

    private func checkForStall() {
        guard case .ready = phase, let since = writingSince, time.now().timeIntervalSince(since) > limits.stall else { return }
        engineSays = engineSays ?? "it stopped listening"
        child?.kill()
    }

    private func ended(_ end: EngineEnd) {
        child = nil
        writingSince = nil
        if finishing, askedToFinish, end.code == 0, !end.bySignal {
            unheard = Unheard()
            close()
            return
        }
        let why = Self.reason(end, engineSays)
        missUnheard("the speech engine stopped: \(why)")
        if finishing {
            // One that was never ready is told in `close`.
            if loaded == nil { missQueue("the speech engine stopped: \(why)") }
            close()
            return
        }
        if loaded != nil {
            giveUp("The speech engine did not start: \(why).")
        } else if restarts >= limits.restarts {
            giveUp("The speech engine stopped \(restarts + 1) times and was not started again: \(why).")
        } else {
            restarts += 1
            do { try launch() } catch { giveUp("The speech engine stopped and could not be started again: \(error.localizedDescription)") }
        }
    }

    static func reason(_ end: EngineEnd, _ said: String?) -> String {
        if let said { return said.hasSuffix(".") ? String(said.dropLast()) : said }
        let how: String
        if let code = end.code { how = end.bySignal ? "it crashed (signal \(code))" : "it ended with code \(code)" } else { how = "it could not be stopped" }
        return end.lastWords.isEmpty ? how : "\(how), its last words were \"\(line(end.lastWords, 300))\""
    }

    private func giveUp(_ why: String) {
        phase = .gaveUp(why)
        failure = why
        run += 1 // Nothing that is still under way counts any more.
        child?.kill()
        child = nil
        missUnheard(why)
        missQueue(why)
        loaded?.resume(throwing: EngineProblem(why))
        loaded = nil
        timers.forEach { $0.cancel() }
        timers = []
        if finishing { close() }
    }

    private func outOfTime() {
        guard finishing, let child else { return }
        engineSays = "it did not finish in time"
        child.kill()
    }

    private func close() {
        missUnheard("the speech engine stopped")
        missQueue("the speech engine was not ready when the call ended")
        phase = .finished
        loaded?.resume(throwing: EngineProblem("The recording ended before the speech engine was ready."))
        loaded = nil
        timers.forEach { $0.cancel() }
        timers = []
        out.finish()
        finished.forEach { $0.resume() }
        finished = []
    }
}

/// The name of an engine is asked for without waiting, and becomes known later.
///
/// `@unchecked Sendable`: the text is behind the lock.
private final class Label: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String
    init(_ text: String) { value = text }
    var text: String {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
