import Foundation
import MeetingKit

extension Command {
    /// `meetings record`: one recording from the terminal, by the same way as in the app. Ends with Ctrl-C, with the
    /// terminal, after `--minutes`, or with the files.
    func record() async throws -> Int32 {
        try nothingMore(0)
        let limit = try typed.number("minutes", 1...1440).map { Double($0) * 60 }
        let source = try await sound()

        let repaired = Recovery.run(store, now: library.clock.now())
        for id in repaired.repaired { console.err("note: \"\(SafeText.line(id.rawValue))\" was not ended properly, and is repaired now.\n") }
        warn(repaired.problems)

        let engine = settings.liveEngine()
        if engine == nil { console.err("No live engine is set, so there is no text while you speak. \"engine\" in settings.json names one.\n") }
        // A session takes its title from the calendar, so a title that was typed goes in as an event.
        let now = library.clock.now()
        let event = typed.values["title"].map { CalendarEvent(id: "", title: $0, start: now, end: now) }
        let session = RecordingSession(store: store, source: source, transcriber: engine, context: CallContext(app: nil, event: event),
                                       owner: settings.owner)

        #if os(macOS)
        // A Mac nobody touches falls asleep, also in the middle of a meeting in a room.
        let awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "A meeting is being recorded")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        #endif
        Interrupts.outliveReaders()
        let interrupts = Interrupts(), console = console
        defer { interrupts.end() }
        let listener = Task {
            var isSecond = false
            for await _ in interrupts.news {
                // The second time, or when the recording is safe and only the summary is being written.
                if isSecond { exit(130) }
                if await session.state.phase == .stopped { exit(130) }
                isSecond = true
                console.err("Ending. The last words are still being written down. Ctrl-C once more leaves at once; the next start then repairs the recording.\n")
                Task { await session.stop() }
            }
        }
        defer { listener.cancel() }

        // What goes wrong is in the states too. Those always end, and this start may not.
        Task { _ = try? await session.start() }
        var teller = Teller(console: console, json: typed.json), isEnding = false
        for await state in session.updates {
            teller.take(state)
            if let limit, !isEnding, state.elapsed >= limit {
                isEnding = true
                Task { await session.stop() }
            }
        }
        guard let meeting = await session.stop() else {
            // Why, was told above.
            if teller.failure != nil { return 1 }
            throw ToolProblem("Nothing was recorded.")
        }
        if event != nil { _ = try? store.update(meeting.id) { $0.calendarEventID = nil } }
        warn(meeting.problems)
        console.err("Saved in \(SafeText.line(try store.files(meeting.id).folder.path))\n")
        let hasFailed = teller.failure != nil

        guard settings.summaryModel != nil || settings.finalPass else {
            console.err("For a summary: meetings summarise last --model <name>. With \"summaryModel\" in settings.json it is made by itself.\n")
            return hasFailed ? 1 : 0
        }
        let environment = environment
        let failures = try await AfterCall(store: store, settings: settings, model: { try await $0.openModel(environment) }).run(meeting.id) { _, says in
            console.err(SafeText.line(says) + "\n")
        }
        warn(failures)
        if failures.isEmpty { console.err("The summary is ready: meetings summary last\n") }
        return hasFailed || !failures.isEmpty ? 1 : 0
    }

    private func sound() async throws -> any AudioSource {
        if let from = typed.values["from"] {
            let paths = from.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard paths.count <= 2, paths.contains(where: { !$0.isEmpty }) else {
                throw UsageProblem("--from must look like me.wav,them.wav, or me.wav alone.")
            }
            var files: [AudioChannel: URL] = [:]
            for (channel, path) in zip([AudioChannel.me, .them], paths) where !path.isEmpty {
                files[channel] = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            }
            return try FileSound(files)
        }
        guard let devices else {
            throw ToolProblem("This can only record on a Mac. With --from me.wav,them.wav it plays two files as if they were a call.")
        }
        return await devices.sound()
    }
}

/// Shows a running recording in a terminal: the lines on the output, all else on the error output.
struct Teller {
    let console: Console
    let json: Bool
    private(set) var failure: String?
    private var shown = Set<Int>()
    private var warnings: [String] = []
    private var live = RecordingState.Live.off
    private var hasBegun = false
    private var hasReader = true
    /// The loudest of each side since the last look, and when that was.
    private var loudest: [AudioChannel: Double] = [:]
    private var lookedAt = 0.0

    init(console: Console, json: Bool) {
        self.console = console
        self.json = json
    }

    mutating func take(_ state: RecordingState) {
        if state.phase == .recording, !hasBegun {
            hasBegun = true
            tell("Recording \"\(state.title)\". Ctrl-C ends it. Every ten seconds you see how loud each side was, from 0 to 1.")
        }
        if state.live != live {
            live = state.live
            switch live {
            case .off: break
            case .loading: tell("The live engine loads its model. What is said now is written down later.")
            case .listening: tell("The live engine listens.")
            case .failed(let why): tell("No live text any more, but the recording goes on: \(why)")
            }
        }
        for warning in state.warnings where !warnings.contains(warning) { tell("note: \(warning)") }
        warnings = state.warnings
        for line in state.lines where shown.insert(line.id).inserted {
            guard hasReader else { continue }
            hasReader = console.tryOut((json ? SafeText.json(Command.json(line, pretty: false)) : Library.show(line)) + "\n")
            if !hasReader { tell("The lines cannot be written any more: nobody reads them, or the disk is full. The recording goes on.") }
        }
        for (channel, level) in state.levels { loudest[channel] = max(loudest[channel] ?? 0, level) }
        if state.phase == .recording, state.elapsed - lookedAt >= 10 {
            lookedAt = state.elapsed
            tell("\(MeetingKit.clock(state.elapsed)) recorded. You: \(Self.level(loudest[.me])), the others: \(Self.level(loudest[.them]))")
            loudest = [:]
        }
        if let why = state.failure, failure == nil {
            failure = why
            tell(why)
        }
    }

    private func tell(_ text: String) { console.err(SafeText.line(text) + "\n") }

    /// `0.034`
    private static func level(_ value: Double?) -> String {
        let n = Int((min(1, max(0, value ?? 0)) * 1000).rounded()), digits = String(n % 1000)
        return "\(n / 1000)." + String(repeating: "0", count: 3 - digits.count) + digits
    }
}
