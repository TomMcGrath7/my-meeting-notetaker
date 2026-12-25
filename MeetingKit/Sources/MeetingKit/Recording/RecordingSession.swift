import Foundation

/// One recording, from the first sound to the finished files.
///
/// The sound comes first: a block is in the file before anything else looks at it, and nothing here ever
/// waits for the live engine. Whatever breaks, what was recorded until then stays, and the owner reads
/// what happened in `updates` at once and in the meeting's `problems` later.
public actor RecordingSession {
    /// The newest state, for one window. States in between are skipped when the window is slow.
    public nonisolated let updates: AsyncStream<RecordingState>
    private let out: AsyncStream<RecordingState>.Continuation
    public private(set) var state = RecordingState()

    private let store: MeetingStore
    private let source: any AudioSource
    private let transcriber: (any LiveTranscriber)?
    private let context: CallContext
    private let options: RecordingOptions
    private let time: RecordingClock

    private var starting: Task<Meeting, Error>?
    private var stopping: Task<Meeting?, Never>?
    private var stopAsked = false

    private var meeting: Meeting?
    private var lock: MeetingLock?
    private var began = Date.distantPast
    private var recorders: [AudioChannel: ChannelRecorder] = [:]
    private var soundIsOpen = false
    /// The end of the sound in the files, and when by the clock its last block came.
    private var soundUntil = 0.0, lastBlockAt = 0.0
    private var loop: Task<Void, Never>?
    private var helpers: [Task<Void, Never>] = []

    private var writer: TranscriptWriter?
    /// Finished lines that the disk has not taken yet.
    private var unwritten: [TranscriptLine] = []
    private var transcript: LiveTranscript
    private var liveIn: AsyncStream<AudioBlock>.Continuation?
    private var livePump: Task<Void, Never>?
    private var liveEvents: Task<Void, Never>?
    /// The engine has loaded its model, or failed to.
    private var isPrepared = false
    /// The recording ended before that.
    private var endedUnready = false
    /// Seconds of sound per channel that were given to the engine and that it has not accepted yet.
    private var waiting: [AudioChannel: Double] = [:]
    private var tooFarBehind: Set<AudioChannel> = []
    private var unheard = Unheard()
    /// How far the engine has the sound of a channel, how far with the silence that was put behind it, and
    /// how far the recording was when the channel last sent something.
    private var given: [AudioChannel: (sound: Double, until: Double, seenAt: Double)] = [:]
    /// So many seconds one side may send nothing, while the other does, before it counts as silent.
    private var lag = 1.0

    /// The channels that are completely silent now.
    private var silent: Set<AudioChannel> = []
    /// A side that was heard and then stayed silent for this long, until the end, is told afterwards.
    private static let longSilence = 300.0
    private var problems: [(key: String, text: String)] = []
    private var savedProblems: [String] = []
    private var warnings: [(key: String, text: String, until: Double)] = []
    private var lastShown = -1.0
    private var lastDiskLook = 0.0

    public init(store: MeetingStore, source: any AudioSource, transcriber: (any LiveTranscriber)? = nil,
                context: CallContext = CallContext(), owner: String? = nil,
                options: RecordingOptions = RecordingOptions(), time: RecordingClock = .system) {
        self.store = store
        self.source = source
        self.transcriber = transcriber
        self.context = context
        self.options = options
        self.time = time
        transcript = LiveTranscript(names: SpeakerNames(owner: owner, guests: context.event?.guests ?? []))
        state.title = context.suggestedTitle
        (updates, out) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// To be asked before a recording: a sentence when the disk is nearly full, else nil.
    public nonisolated func diskWarning() -> String? {
        guard let free = options.freeDisk(store.root), free < options.lowDisk else { return nil }
        let perMinute = Int64(options.channels.count * AudioBlock.sampleRate * 2 * 60)
        return "Only \(free / 1_000_000) MB are free on the disk: enough for about \(free / max(1, perMinute)) minutes of recording."
    }

    // MARK: start

    /// Creates the meeting and records. When this throws, nothing is left behind (an empty meeting, when another
    /// program has locked its folder). The live engine loads beside it: `state.live` says when it listens.
    @discardableResult
    public func start() async throws -> Meeting {
        guard state.phase == .idle, !stopAsked else { throw RecordingError.alreadyUsed }
        state.phase = .starting
        show()
        let job = Task { try await begin() }
        starting = job
        return try await job.value
    }

    private func begin() async throws -> Meeting {
        let sound: AsyncThrowingStream<AudioBlock, Error>
        do {
            // Before anything is on the disk: this asks for permissions and may take long or fail.
            sound = try await source.start(channels: options.channels)
            if stopAsked { throw RecordingError.stoppedWhileStarting }
        } catch {
            await source.stop()
            closeState(stopAsked ? nil : "The recording could not start: \(error.localizedDescription)")
            throw stopAsked ? RecordingError.stoppedWhileStarting : error
        }
        do {
            let meeting = try openFiles()
            run(sound)
            return meeting
        } catch {
            await source.stop()
            for r in recorders.values { r.abandon() }
            discardIfEmpty()
            lock = nil
            closeState("The recording could not start: \(error.localizedDescription)")
            throw error
        }
    }

    /// No waiting in here: between the first file and the first block nothing else gets a turn.
    private func openFiles() throws -> Meeting {
        began = time.now()
        var meeting = try store.create(title: context.suggestedTitle, start: began, context: context)
        self.meeting = meeting
        let files = try store.files(meeting.id)
        // A repair that runs right now may have seen the new folder before it was locked.
        lock = try MeetingLock.hold(files.folder)
        meeting = try store.update(meeting.id) { $0.state = .recording; $0.end = nil; $0.problems = [] }
        self.meeting = meeting
        for channel in options.channels {
            recorders[channel] = try ChannelRecorder(channel: channel, url: files.audio(channel), syncEvery: options.syncEvery)
        }
        writer = try store.transcriptWriter(meeting.id)
        soundIsOpen = true
        return meeting
    }

    private func run(_ sound: AsyncThrowingStream<AudioBlock, Error>) {
        state.phase = .recording
        state.meeting = meeting?.id
        state.title = meeting?.title ?? state.title
        if let low = diskWarning() { warn("disk", low) }

        loop = Task {
            do {
                for try await block in sound { take(block) }
                soundEnded(nil)
            } catch { soundEnded(error) }
        }
        let notices = source.notices
        helpers.append(Task { for await notice in notices { noticed(notice) } })
        helpers.append(Task { while (try? await time.sleep(1)) != nil { tick() } })
        if let transcriber { listen(with: transcriber) }
        show()
    }

    // MARK: sound

    private func take(_ block: AudioBlock) {
        guard soundIsOpen, let recorder = recorders[block.channel] else { return }
        do {
            // The other side's sound also shows how much time has passed, should the clock be set back.
            let written = try recorder.take(block, elapsed: max(elapsed, soundUntil))
            if let problem = written.problem { report("clock \(block.channel)", problem) }
            soundUntil = max(soundUntil, recorder.seconds)
            lastBlockAt = elapsed
            if let block = written.block { feed(block) }
        } catch {
            fail("The recording stopped: \(error.localizedDescription). Everything up to that moment is kept.")
            return
        }
        moveOn()
    }

    private var elapsed: Double { max(0, time.now().timeIntervalSince(began)) }

    /// How far the recording is. The sound itself says so; only when none comes from any side does the
    /// clock count on (two seconds late, since sound is always a little on its way).
    private var position: Double { soundUntil + max(0, elapsed - lastBlockAt - 2) }

    /// Once a second, so that a recording without any sound also notices it.
    private func tick() {
        guard state.phase == .recording else { return }
        if elapsed - lastDiskLook >= 60 {
            lastDiskLook = elapsed
            if let low = diskWarning() { warn("disk", low) } else { takeBack("disk") }
        }
        write([], again: true)
        moveOn()
    }

    private func moveOn() {
        watchSilence()
        feedSilence()
        write(transcript.release(now: position))
        warnings.removeAll { $0.until < position }
        show()
    }

    private func soundEnded(_ error: Error?) {
        guard state.phase == .recording, !stopAsked else { return }
        if let error {
            fail("The recording stopped by itself: \(error.localizedDescription). Everything up to that moment is kept.")
        } else {
            Task { await stop() }
        }
    }

    private func fail(_ sentence: String) {
        guard state.failure == nil else { return }
        state.failure = sentence
        report("failure", sentence)
        show(always: true)
        Task { await stop() }
    }

    // MARK: silence

    /// macOS gives perfect zeros instead of an error when an app may not hear something. A quiet room or
    /// a muted speaker still has noise.
    ///
    /// That is a fault only of a side that was never heard. Once it was, the permission is there, and silence
    /// is a call in which nobody speaks: then the window says so, and nothing is held against the meeting. A
    /// device that breaks later is told by the source, in its notices.
    private func watchSilence() {
        for (channel, recorder) in recorders {
            let isSilent = position - recorder.lastSound >= options.silence
            guard isSilent != silent.contains(channel) else { continue }
            guard isSilent else {
                silent.remove(channel)
                takeBack("silence \(channel)")
                continue
            }
            silent.insert(channel)
            let wasHeard = recorder.lastSound > 0
            warn("silence \(channel)", Self.silenceWarning(channel, wasHeard: wasHeard, seconds: Int(options.silence)))
            if !wasHeard {
                report("silence \(channel)", "\(Self.name(channel)) was completely silent from 00:00 on. If somebody was talking then, it was not recorded: the app may lack the permission, or the device was muted.")
            }
        }
    }

    private static func name(_ channel: AudioChannel) -> String { channel == .me ? "The microphone" : "The other side" }

    private static func silenceWarning(_ channel: AudioChannel, wasHeard: Bool, seconds: Int) -> String {
        channel == .me
            ? "Your microphone has given no sound at all for \(seconds) seconds. If you are not muted: check the microphone"
                + (wasHeard ? "." : ", and allow it for this app in System Settings > Privacy & Security > Microphone.")
            : "Nothing at all has been heard from the other side for \(seconds) seconds."
                + (wasHeard ? "" : " If somebody is talking, this app may not hear the sound of the Mac: allow it in System Settings > Privacy & Security > Screen & System Audio Recording.")
    }

    // MARK: live engine

    private func listen(with engine: any LiveTranscriber) {
        state.live = .loading
        let (blocks, liveIn) = AsyncStream<AudioBlock>.makeStream()
        self.liveIn = liveIn
        liveEvents = Task {
            for await event in engine.events { heard(event) }
            // The end of the events is also what a stop looks like.
            guard !stopAsked else { return }
            let why = "The speech engine stopped."
            liveFailed(why)
            // An engine that only falls silent cannot say any more what it has missed.
            unheard.takeMissed(why).forEach(add)
        }
        livePump = Task {
            // The recording may be over before this gets its first turn.
            guard !endedUnready else { return }
            var problem: String?
            do { try await engine.prepare() } catch { problem = Self.sentence(error.localizedDescription) }
            isPrepared = true
            guard !endedUnready else { return }
            if let problem {
                liveFailed(problem)
                // All that waited in `blocks` is one hole, and it is noted before any newer sound is.
                unheard.takeMissed(problem).forEach(add)
                return
            }
            liveReady(engine.name)
            for await block in blocks {
                await engine.feed(block)
                waiting[block.channel, default: 0] -= block.duration
                // What it was given and what still waits for it here, it reports as missed itself.
                if let why = await engine.failure { liveFailed(why) }
            }
        }
    }

    private var isRunning: Bool { state.phase == .recording || state.phase == .stopping }

    private func liveReady(_ name: String) {
        // A model may be ready long after the call: then it wrote none of this meeting.
        guard isRunning, state.live == .loading, let id = meeting?.id else { return }
        state.live = .listening
        do { meeting = try store.update(id) { $0.madeBy["live"] = name } } catch { cannotSave(error) }
        show(always: true)
    }

    private func liveFailed(_ why: String) {
        guard isRunning else { return }
        if case .failed = state.live { return }
        state.live = .failed(why)
        liveIn?.finish()
        report("live", "There is no live transcript from \(clock(position)) on: \(Self.sentence(why)) The sound was recorded.")
        show(always: true)
    }

    private func feed(_ block: AudioBlock) {
        guard transcriber != nil else { return }
        if case .failed(let why) = state.live { miss(block, why); return }
        if let last = given[block.channel], last.until > last.sound, block.start < last.until - 0.05 {
            // The engine has heard silence for this time and must not go back. From now on the silence waits longer.
            lag = min(5, max(lag, soundUntil - last.seenAt + 1))
            given[block.channel] = (last.sound, last.until, soundUntil)
            miss(block, "the sound of one side arrived too late")
            return
        }
        // Once behind, wait until half of it is done: one hole is easier to read around than many.
        let most = tooFarBehind.contains(block.channel) ? options.behind / 2 : options.behind
        if waiting[block.channel, default: 0] + block.duration > most {
            tooFarBehind.insert(block.channel)
            miss(block, state.live == .loading ? "the speech engine was still loading" : "the live transcript could not keep up")
            return
        }
        tooFarBehind.remove(block.channel)
        unheard.add(block)
        hand(block)
        given[block.channel] = (block.end, block.end, soundUntil)
    }

    private func hand(_ block: AudioBlock) {
        waiting[block.channel, default: 0] += block.duration
        liveIn?.yield(block)
    }

    /// While the other side plays nothing, macOS sends nothing at all. The engine must still hear that a
    /// sentence is over: its last words would stay a guess and hold up every line after them. So it gets
    /// the first four seconds of the silence, which the file gets when the sound goes on.
    ///
    /// The engine must never get sound behind a silence that covers the same time. So only the other side's
    /// sound says that time has passed, not the clock, which also runs while the Mac sleeps; and the last
    /// second is left out, since one side may arrive a little after the other. What comes later than that is
    /// a hole (see `feed`).
    private func feedSilence() {
        guard state.live == .loading || state.live == .listening else { return }
        for (channel, last) in given where !tooFarBehind.contains(channel) {
            // A side may also be far behind and send all the time, as after a sleep. That is no silence.
            let end = last.sound + min(soundUntil - last.seenAt - lag, 4)
            guard end - last.until >= 0.5 else { continue }
            let count = Int(((end - last.until) * Double(AudioBlock.sampleRate)).rounded())
            let silence = AudioBlock(channel: channel, start: last.until, samples: [Int16](repeating: 0, count: count))
            given[channel] = (last.sound, silence.end, last.seenAt)
            hand(silence)
        }
    }

    /// Sound the engine was never given.
    private func miss(_ block: AudioBlock, _ why: String) {
        add(.missed(channel: block.channel, start: block.start, end: block.end, reason: why))
    }

    private func heard(_ event: LiveEvent) {
        switch event {
        case .partial: break
        case .final(let channel, _, let end, _, _, _), .missed(let channel, _, let end, _): unheard.heard(channel, until: end)
        }
        add(event)
    }

    private func add(_ event: LiveEvent) {
        guard isRunning else { return }
        if case .missed(_, _, _, let why) = event {
            warn("missed", "Part of the call is missing from the live transcript: \(Self.sentence(why)) The sound is recorded.", for: 30)
            if !problems.contains(where: { $0.key == "missed" }) {
                report("missed", "The live transcript has holes; they are marked in it. The first one: \(Self.sentence(why))")
            }
        }
        transcript.add(event, now: position)
        write(transcript.release(now: position))
        show(always: true)
    }

    /// Lines that the disk refuses are tried `again` once a second and at the end, and with the next ones.
    private func write(_ lines: [TranscriptLine], again: Bool = false) {
        unwritten += lines
        guard !lines.isEmpty || again, !unwritten.isEmpty, let id = meeting?.id else { return }
        defer {
            state.lines.sort { ($0.start, $0.id) < ($1.start, $1.id) }
            state.lines.removeFirst(max(0, state.lines.count - options.linesShown))
        }
        do {
            // Opened anew after a failure: that cuts off the half line the disk may have taken.
            let file = try writer ?? store.transcriptWriter(id)
            writer = file
            while let line = unwritten.first {
                try file.append(line)
                state.lines.append(unwritten.removeFirst())
            }
            try file.sync()
            takeBack("transcript")
        } catch {
            // The sound matters more: it goes on until it fails itself.
            writer = nil
            report("transcript", "The live transcript could not be written: \(error.localizedDescription)")
            warn("transcript", "The live transcript cannot be written: \(error.localizedDescription)")
        }
    }

    // MARK: what the owner sees

    private func noticed(_ notice: String) {
        let text = notice.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard !text.isEmpty, state.phase == .recording else { return }
        warn("notice \(text)", text, for: 60)
        if !problems.contains(where: { $0.key == "notice \(text)" }) { report("notice \(text)", "At \(clock(position)): \(text)") }
        show(always: true)
    }

    private func warn(_ key: String, _ text: String, for seconds: Double = .infinity) {
        let new = (key: key, text: text, until: position + seconds)
        if let i = warnings.firstIndex(where: { $0.key == key }) { warnings[i] = new } else { warnings.append(new) }
        if warnings.count > 20 { warnings.removeFirst() }
    }

    /// What was wrong is right again.
    private func takeBack(_ key: String) {
        warnings.removeAll { $0.key == key }
        guard let i = problems.firstIndex(where: { $0.key == key }) else { return }
        problems.remove(at: i)
        do { try saveProblems() } catch { cannotSave(error) }
    }

    /// Puts a sentence into the meeting's `problems`; a newer one with the same key takes its place.
    private func report(_ key: String, _ text: String) {
        if let i = problems.firstIndex(where: { $0.key == key }) {
            problems[i].text = text
        } else if problems.count < 40 {
            problems.append((key, text))
        } else if problems.count == 40 {
            problems.append(("more", "More went wrong than fits in this list."))
        } else { return }
        do { try saveProblems() } catch { cannotSave(error) }
    }

    private func saveProblems() throws {
        guard let id = meeting?.id else { return }
        let new = problems.map(\.text), old = savedProblems
        meeting = try store.update(id) { m in
            m.problems.removeAll { old.contains($0) }
            m.problems += new
        }
        savedProblems = new
    }

    private func cannotSave(_ error: Error) {
        warn("facts", "The meeting's facts cannot be saved: \(error.localizedDescription)")
    }

    private func show(always: Bool = false) {
        let position = self.position
        guard always || abs(position - lastShown) >= 0.1 || state.phase != .recording else { return }
        lastShown = position
        state.elapsed = position
        state.levels = recorders.mapValues { position - $0.seconds > 1 ? 0 : $0.level }
        state.open = transcript.open
        state.warnings = warnings.map(\.text)
        out.yield(state)
    }

    private func closeState(_ failure: String?) {
        state.phase = .stopped
        let all = [state.failure, failure].compactMap { $0 }
        state.failure = all.isEmpty ? nil : all.joined(separator: " ")
        warnings = []
        show()
        out.finish()
    }

    /// Reasons come with and without their full stop.
    private static func sentence(_ s: String) -> String { s.hasSuffix(".") ? s : s + "." }

    // MARK: stop

    /// Ends the recording and returns the finished meeting; nil when there is none, because nothing was
    /// recorded. May be called at any time and more than once.
    @discardableResult
    public func stop() async -> Meeting? {
        if let stopping { return await stopping.value }
        stopAsked = true
        // In a task of its own: a window that closes and cancels its work must not break off the ending.
        let job = Task { await finishUp() }
        stopping = job
        return await job.value
    }

    /// Says that `stop` is on its way. Whoever stops the source beside it says so first: else a start that is cut
    /// off by that looks like one that failed.
    func willStop() { stopAsked = true }

    private func finishUp() async -> Meeting? {
        let source = self.source, limit = options.sourceLimit
        if let starting, state.phase == .starting {
            // `begin` sees `stopAsked` and cleans up after itself, however late it gets its turn.
            _ = await time.finishes(within: limit) { await source.stop() }
            _ = await time.finishes(within: limit) { _ = try? await starting.value }
        }
        guard state.phase == .recording else {
            if state.phase != .stopped { closeState(nil) }
            return nil
        }
        state.phase = .stopping
        show()

        _ = await time.finishes(within: limit) { await source.stop() }
        if let loop, await !time.finishes(within: limit, { await loop.value }) { loop.cancel() }
        helpers.forEach { $0.cancel() }
        // The sound is safe before anybody waits for the engine.
        closeSound()
        await finishLive()
        return finishFiles()
    }

    private func closeSound() {
        soundIsOpen = false
        for (channel, recorder) in recorders {
            do { try recorder.close() } catch {
                recorder.abandon()
                if state.failure == nil { report("close \(channel)", "The end of the sound may be missing: \(error.localizedDescription)") }
            }
            guard recorder.isEmpty else {
                if recorder.lastSound > 0, position - recorder.lastSound >= Self.longSilence {
                    report("silence \(channel)", "\(Self.name(channel)) was not heard any more after \(clock(recorder.lastSound)). If somebody was still talking, it was not recorded.")
                }
                continue
            }
            // A file without sound only looks like a recording.
            if let id = meeting?.id, let url = try? store.files(id).audio(channel) { try? FileManager.default.removeItem(at: url) }
            report("silence \(channel)", channel == .me ? "Nothing was recorded from your microphone: no sound arrived." : "Nothing was recorded from the other side: no sound arrived.")
        }
    }

    private func finishLive() async {
        guard let engine = transcriber, let livePump, let liveEvents else { return }
        liveIn?.finish()
        if !isPrepared {
            // The sound is safe, and nobody waits for a model whose call is over.
            endedUnready = true
            livePump.cancel()
            unheard.takeMissed("the speech engine was not ready when the call ended").forEach(add)
        }
        let isReady = !endedUnready
        let done = await time.finishes(within: options.engineLimit) {
            if isReady { await livePump.value }
            await engine.finish()
            if let why = await engine.failure { await self.liveFailed(why) }
            await liveEvents.value
        }
        guard !done else { return }
        livePump.cancel()
        liveEvents.cancel()
        // What became of the sound the engine still had is unknown, so it is a hole.
        unheard.takeMissed("the speech engine did not finish in time after the call").forEach(add)
    }

    private func finishFiles() -> Meeting? {
        write(transcript.finish(now: position), again: true)
        if transcript.echoes > 0 {
            report("echo", "\(transcript.echoes) \(transcript.echoes == 1 ? "line" : "lines") from your microphone only repeated the other side (sound from the loudspeakers) and were left out. With headphones this does not happen.")
        }
        do { try writer?.close() } catch { report("transcript", "The live transcript could not be written: \(error.localizedDescription)") }
        writer = nil
        defer { lock = nil }
        guard !discardIfEmpty(), let id = meeting?.id else {
            closeState(state.failure == nil ? "Nothing was recorded, so no meeting was kept." : nil)
            return nil
        }
        let seconds = recorders.values.map(\.seconds).max() ?? 0
        do {
            try saveProblems()
            try store.writeTranscriptText(id)
            meeting = try store.update(id) { m in
                m.end = m.start.addingTimeInterval(seconds.rounded())
                m.state = .recorded
            }
            closeState(nil)
        } catch {
            closeState("The sound is saved, but the meeting could not be closed properly: \(error.localizedDescription). The next start of the app does that.")
        }
        return meeting
    }

    /// Takes the folder away again when it is ours and holds nothing but what this session put there, without
    /// a second of sound or a word.
    @discardableResult
    private func discardIfEmpty() -> Bool {
        guard lock != nil, let id = meeting?.id, recorders.values.allSatisfy(\.isEmpty), state.lines.isEmpty,
              let files = try? store.files(id) else { return false }
        let fm = FileManager.default
        let known: Set = [files.facts.lastPathComponent, files.transcript.lastPathComponent, files.audioFolder.lastPathComponent]
        guard let inside = try? fm.contentsOfDirectory(atPath: files.folder.path), known.isSuperset(of: inside) else { return false }
        guard (try? fm.removeItem(at: files.folder)) != nil else { return false }
        meeting = nil
        state.meeting = nil
        return true
    }
}
