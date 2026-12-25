import Foundation

/// Ties all parts together: it watches for calls, asks, records, stops, and has the summary written.
///
/// It decides little itself. When to ask, record and stop is up to `CallWatcher`; what happens to the sound to
/// `RecordingSession`; what is done with a meeting afterwards to `AfterCall`. An app or a command line draws what
/// `states` says and passes on what the owner clicks.
///
/// Lives until `quit()`, which must be called before the program ends. If it was not, the next `start()` repairs
/// what is left.
public actor Director {
    /// What it needs from outside.
    public struct Parts: Sendable {
        public var microphone: any MicUseSource
        public var calendar: (any CalendarSource)?
        /// A new one for each recording.
        public var sound: @Sendable () -> any AudioSource
        /// A new one for each recording; nil: no text while the call runs.
        public var liveEngine: @Sendable (MeetingSettings) -> (any LiveTranscriber)?
        /// Nil: nothing here can make the careful transcript.
        public var transcriber: @Sendable (MeetingSettings) -> (any FinalTranscriber)?
        public var model: @Sendable (MeetingSettings) async throws -> any TextModel

        public init(microphone: any MicUseSource, calendar: (any CalendarSource)? = nil,
                    sound: @escaping @Sendable () -> any AudioSource,
                    liveEngine: @escaping @Sendable (MeetingSettings) -> (any LiveTranscriber)? = { $0.liveEngine() },
                    transcriber: @escaping @Sendable (MeetingSettings) -> (any FinalTranscriber)? = { _ in nil },
                    model: @escaping @Sendable (MeetingSettings) async throws -> any TextModel = { try await $0.openModel() }) {
            self.microphone = microphone
            self.calendar = calendar
            self.sound = sound
            self.liveEngine = liveEngine
            self.transcriber = transcriber
            self.model = model
        }
    }

    private struct Running {
        let id: CallWatcher.RecordingID
        let source: any AudioSource
        let session: RecordingSession
        /// What is known about the call, and how much of that `meeting.json` says.
        var context: CallContext
        var saved: CallContext
        var state = RecordingState()
        /// How far the recording was when each side was last heard.
        var heard: [AudioChannel: Double] = [:]
        var task: Task<Void, Never>?
    }

    /// The newest state, for one window. States in between are skipped when the window is slow.
    public nonisolated let states: AsyncStream<DirectorState>
    private let out: AsyncStream<DirectorState>.Continuation
    public private(set) var state = DirectorState()

    public nonisolated let store: MeetingStore
    private let file: SettingsFile
    public private(set) var settings: MeetingSettings
    private let parts: Parts
    private let options: RecordingOptions
    private let time: RecordingClock

    private var watcher: CallWatcher
    private var hasStarted = false
    private var quitting: Task<Void, Never>?
    private var helpers: [Task<Void, Never>] = []
    private var lookingBack: Task<(meetings: [MeetingID], problems: [String]), Never>?

    private var question: (asked: CallWatcher.Question, until: Date)?
    private var stopQuestion: (asked: CallWatcher.StopQuestion, until: Date?)?
    /// The one recording there is.
    private var current: Running?
    /// Those that are over and still write down their last words.
    private var closing: [Running] = []

    private var waiting: [MeetingID] = []
    private var job: (id: MeetingID, task: Task<Void, Never>)?
    private var work: DirectorState.Work?
    private var troubles: [(key: String, text: String)] = []

    private var calendarIsOld = true, calendarIsBeingRead = false
    private var calendarReadAt = Date.distantPast

    /// Below this nobody is speaking near the microphone: the noise of a room is quieter, as a rule by far.
    private static let quiet = 0.005

    public init(settings file: SettingsFile = SettingsFile(), parts: Parts, options: RecordingOptions = RecordingOptions(),
                time: RecordingClock = .system, timeZone: TimeZone = .current) {
        let (settings, problem) = file.load()
        self.file = file
        self.settings = settings
        self.parts = parts
        self.options = options
        self.time = time
        store = MeetingStore(root: file.library(settings), timeZone: timeZone)
        watcher = CallWatcher(settings: settings.watching)
        if let problem { troubles = [("settings", problem)] }
        (states, out) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    // MARK: beginning and end

    /// Repairs what a run that died left behind, then watches for calls.
    public func start() async {
        guard !hasStarted, quitting == nil else { return }
        hasStarted = true
        show()
        let looking = Task { [store, settings, time] in await Self.lookBack(store, settings, now: time.now()) }
        lookingBack = looking
        let left = await looking.value
        guard quitting == nil else { return }
        if !left.problems.isEmpty { trouble("start", left.problems.joined(separator: " ")) }
        for id in left.meetings { putInLine(id) }

        let users = parts.microphone.users
        helpers.append(Task { for await now in users { take(.micUsers(now)) } })
        if let changes = parts.calendar?.changes {
            helpers.append(Task { for await _ in changes { calendarIsOld = true } })
        }
        helpers.append(Task { while (try? await time.sleep(1)) != nil { tick() } })
        tick()
        goOnWorking()
    }

    /// Not on the actor: with many meetings it takes a moment, and nothing else should wait for that.
    private static func lookBack(_ store: MeetingStore, _ settings: MeetingSettings, now: Date) async -> (meetings: [MeetingID], problems: [String]) {
        let report = Recovery.run(store, now: now)
        var meetings = report.repaired
        let all = (try? store.list())?.meetings ?? []
        for meeting in all.reversed() where meeting.state != .recording && !meetings.contains(meeting.id) {
            // Those of the last day that nobody got round to. What was tried and failed waits for the owner.
            let isNew = now.timeIntervalSince(meeting.end ?? meeting.start) < 86_400
            let wasTried = meeting.madeBy["summary"] != nil || meeting.problems.contains { $0.hasPrefix(AfterCall.noSummary) }
            if isNew, !wasTried { meetings.append(meeting.id) }
        }
        let notDeleted = await AfterCall(store: store, settings: settings).deleteOldSound(now: now)
        return (meetings, report.problems + notDeleted)
    }

    /// Closes a running recording properly and lets go of everything. A summary that is not done waits for the next
    /// start. May be called more than once; each call returns when all is closed.
    public func quit() async {
        if quitting == nil { quitting = Task { await closeAll() } }
        await quitting?.value
    }

    private func closeAll() async {
        helpers.forEach { $0.cancel() }
        helpers = []
        question = nil
        endCurrent()
        job?.task.cancel()
        while let task = closing.first?.task { await task.value }
        // A model that does not listen must not hold up the end of the program.
        if let task = job?.task { _ = await time.finishes(within: 10) { await task.value } }
        // It repairs and deletes files.
        _ = await lookingBack?.value
        show()
        out.finish()
    }

    // MARK: what the owner does

    /// False when the question is no longer open. Then nothing happens, also not after a yes.
    @discardableResult
    public func answer(_ id: CallWatcher.QuestionID, _ answer: CallWatcher.Answer) -> Bool {
        guard question?.asked.id == id else { return false }
        question = nil
        take(.answer(id, answer))
        return true
    }

    /// The answer to "Is the call over?" False when the question is no longer open.
    @discardableResult
    public func answerStop(_ id: CallWatcher.QuestionID, stop: Bool) -> Bool {
        guard stopQuestion?.asked.id == id else { return false }
        stopQuestion = nil
        take(.answerStop(id, stop: stop))
        return true
    }

    /// The button "record", with or without a call.
    public func startRecording() { take(.startByHand) }
    public func stopRecording() { take(.stopByHand) }

    /// Writes the summary of a meeting again, or for the first time; it waits for its turn. One that is still being
    /// recorded or closed gets its summary by itself.
    public func summarise(_ id: MeetingID) {
        guard current?.state.meeting != id, !closing.contains(where: { $0.state.meeting == id }) else { return }
        putInLine(id)
        goOnWorking()
        show()
    }

    /// Changes the settings and saves them. They count at once, but for the engine and the owner's name in a recording
    /// that runs, and the folder of the meetings.
    public func change(_ edit: @Sendable (inout MeetingSettings) -> Void) {
        save(edit)
        take(.settings(settings.watching))
        goOnWorking()
        show()
    }

    public func dismissTroubles() {
        troubles = []
        show()
    }

    // MARK: what the Mac says

    /// The call in this app is over although it keeps the microphone, as Teams does.
    public func callEnded(bundleID: String) { take(.callEnded(bundleID: bundleID)) }
    public func willSleep() { take(.willSleep) }
    public func didWake() {
        calendarIsOld = true
        take(.didWake)
    }

    // MARK: watching

    /// Once a second. Tests call it too, so that they need not wait for the clock's own turn.
    func tick() {
        if let r = current, r.state.phase == .recording {
            take(.silence(me: r.state.elapsed - (r.heard[.me] ?? 0), them: r.state.elapsed - (r.heard[.them] ?? 0)))
        }
        take(.tick)
        lookAtCalendar()
    }

    private func take(_ input: CallWatcher.Input) {
        guard quitting == nil else { return }
        for action in watcher.handle(input, at: time.now()) { carryOut(action) }
        show()
    }

    private func carryOut(_ action: CallWatcher.Action) {
        let now = time.now()
        switch action {
        case .ask(let asked): question = (asked, now.addingTimeInterval(asked.showFor))
        case .askToStop(let asked): stopQuestion = (asked, asked.countdown.map { now.addingTimeInterval($0) })
        case .withdraw(let id):
            if question?.asked.id == id { question = nil }
            if stopQuestion?.asked.id == id { stopQuestion = nil }
        case .start(let id, let context):
            question = nil
            record(id, context)
        case .update(let id, let context):
            guard current?.id == id else { return }
            current?.context = context
            saveContext()
        case .stop(let id, _, _): if current?.id == id { endCurrent() }
        case .saveRule(let app, let rule): save { $0.apps[app] = rule }
        }
    }

    /// Now and then, and after every change; a burst of changes is read once.
    private func lookAtCalendar() {
        let now = time.now()
        guard let calendar = parts.calendar, quitting == nil, !calendarIsBeingRead,
              calendarIsOld || abs(now.timeIntervalSince(calendarReadAt)) >= 300 else { return }
        calendarIsOld = false
        calendarIsBeingRead = true
        calendarReadAt = now
        Task {
            do {
                let events = try await calendar.events(from: now.addingTimeInterval(-3600), to: now.addingTimeInterval(6 * 3600))
                trouble("calendar", nil)
                take(.calendar(events))
            } catch {
                // What was read before still counts.
                trouble("calendar", error.localizedDescription)
                show()
            }
            calendarIsBeingRead = false
        }
    }

    // MARK: recording

    private func record(_ id: CallWatcher.RecordingID, _ context: CallContext) {
        trouble("recording", nil)
        if !settings.workDuringCalls { job?.task.cancel() }
        let source = parts.sound()
        let session = RecordingSession(store: store, source: source, transcriber: parts.liveEngine(settings), context: context,
                                       owner: settings.owner, options: options, time: time)
        // The call before this one has to let go of the microphone first. Its last words may take half a minute more,
        // and the beginning of a call does not wait for those.
        let before = closing.map { ($0.session, $0.source) }, limit = options.sourceLimit
        current = Running(id: id, source: source, session: session, context: context, saved: context)
        current?.task = Task {
            for (oldSession, oldSource) in before {
                await oldSession.willStop()
                _ = await time.finishes(within: limit) { await oldSource.stop() }
            }
            // What goes wrong is in the states too, and those always end. This start may not: macOS can keep it waiting
            // for ever, so nobody waits for it here.
            Task { _ = try? await session.start() }
            for await state in session.updates { follow(state, id) }
            ended(id, await session.stop())
        }
    }

    private func follow(_ state: RecordingState, _ id: CallWatcher.RecordingID) {
        if var r = current, r.id == id {
            let hasBegun = r.state.phase != .recording && state.phase == .recording
            r.state = state
            for channel in [AudioChannel.me, .them] {
                if (state.levels[channel] ?? 0) >= Self.quiet { r.heard[channel] = state.elapsed }
                if let line = state.lines.last(where: { $0.channel == channel && $0.missing == nil }) {
                    r.heard[channel] = max(r.heard[channel] ?? 0, line.end)
                }
            }
            current = r
            if hasBegun {
                saveContext()
                take(.recordingStarted(id))
            }
        } else if let i = closing.firstIndex(where: { $0.id == id }) {
            closing[i].state = state
        }
        show()
    }

    /// The app or the event became known after the start. A title that somebody has changed since stays.
    private func saveContext() {
        guard let r = current, let id = r.state.meeting, r.context != r.saved else { return }
        let old = r.saved, new = r.context
        do {
            try store.update(id) { meeting in
                meeting.app = new.app ?? meeting.app
                if let event = new.event {
                    meeting.calendarEventID = event.id
                    if meeting.people.isEmpty { meeting.people = event.guests }
                }
                if meeting.title == old.suggestedTitle { meeting.title = new.suggestedTitle }
            }
            current?.saved = new
            trouble("facts", nil)
        } catch { trouble("facts", "What the calendar says about this call cannot be saved: \(error.localizedDescription)") }
    }

    private func endCurrent() {
        guard var r = current else { return }
        current = nil
        stopQuestion = nil
        r.state.phase = .stopping
        closing.append(r)
        let session = r.session
        Task { await session.stop() }
    }

    /// The recording is closed, whoever ended it. `meeting` is nil when nothing was recorded.
    private func ended(_ id: CallWatcher.RecordingID, _ meeting: Meeting?) {
        guard let r = current?.id == id ? current : closing.first(where: { $0.id == id }) else { return }
        if let why = r.state.failure { trouble("recording", why) }
        // One that could not be closed properly is repaired at the next start, and gets its summary then.
        if let meeting, meeting.state != .recording { putInLine(meeting.id) }
        closing.removeAll { $0.id == id }
        if current?.id == id {
            // It never began, or it broke off by itself.
            current = nil
            stopQuestion = nil
            take(meeting == nil ? .recordingFailed(id) : .recordingEnded(id))
        }
        goOnWorking()
        show()
    }

    // MARK: after the call

    /// Each meeting waits only once.
    private func putInLine(_ id: MeetingID) {
        if !waiting.contains(id), job?.id != id { waiting.append(id) }
    }

    /// Takes the next meeting. One at a time, and not beside a call unless the owner wants that.
    private func goOnWorking() {
        guard job == nil, quitting == nil, let id = waiting.first,
              settings.workDuringCalls || (current == nil && closing.isEmpty) else { return }
        waiting.removeFirst()
        let now = time.now()
        let after = AfterCall(store: store, settings: settings, transcriber: parts.transcriber(settings), model: parts.model)
        work = DirectorState.Work(meeting: id, step: .summary, says: "")
        job = (id, Task {
            do {
                let failures = try await after.run(id) { step, says in Task { await self.progressed(id, step, says) } }
                let notDeleted = await after.deleteOldSound(now: now)
                done(id, failures, notDeleted)
            } catch {
                // Broken off for a call, or for the end of the program: its turn comes again.
                done(id, nil, [])
            }
        })
    }

    private func progressed(_ id: MeetingID, _ step: AfterCall.Step, _ says: String) {
        guard job?.id == id else { return }
        work = DirectorState.Work(meeting: id, step: step, says: says)
        show()
    }

    private func done(_ id: MeetingID, _ failures: [String]?, _ others: [String]) {
        job = nil
        work = nil
        if let failures {
            if !failures.isEmpty {
                trouble("work", "\(id): \(failures.joined(separator: " "))")
            } else if troubles.contains(where: { $0.key == "work" && $0.text.hasPrefix("\(id): ") }) {
                // Only what was wrong with this one is put right.
                trouble("work", nil)
            }
            trouble("old sound", others.isEmpty ? nil : others.joined(separator: " "))
        } else if !waiting.contains(id) {
            waiting.insert(id, at: 0)
        }
        goOnWorking()
        show()
    }

    // MARK: helpers

    private func save(_ edit: (inout MeetingSettings) -> Void) {
        do {
            let (new, problem) = try file.change(edit)
            settings = new
            trouble("settings", problem)
        } catch {
            edit(&settings)
            trouble("settings", "The settings cannot be saved, so this counts only until the app is closed: \(error.localizedDescription)")
        }
    }

    /// A newer sentence with the same key takes the place of the old one; nil: it was put right.
    private func trouble(_ key: String, _ text: String?) {
        troubles.removeAll { $0.key == key }
        if let text { troubles.append((key, text)) }
    }

    private func show() {
        var new = DirectorState()
        if let r = current {
            // The session keeps the title it began with.
            var recording = r.state
            recording.title = r.context.suggestedTitle
            if recording.phase == .idle || recording.phase == .starting {
                new.phase = .starting(title: recording.title)
            } else if let stopQuestion {
                new.phase = .stopQuestion(stopQuestion.asked, until: stopQuestion.until, recording)
            } else {
                new.phase = .recording(recording)
            }
        } else if let question {
            new.phase = .question(question.asked, until: question.until)
        } else if let r = closing.last {
            var recording = r.state
            recording.title = r.context.suggestedTitle
            new.phase = .recording(recording)
        }
        new.work = work
        new.troubles = troubles.map(\.text)
        guard new != state else { return }
        state = new
        out.yield(new)
    }
}
