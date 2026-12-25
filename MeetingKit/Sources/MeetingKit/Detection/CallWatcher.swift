import Foundation

/// Decides when to ask "take notes?", when to record and when to stop.
///
/// A plain value without a clock: everything that happens is handed in with its time, and what is to be done
/// comes back. It never records without a yes, except for apps the owner set to `always`, and never has two
/// questions open.
///
/// How it thinks of a call: an app takes the microphone and holds it (a `Hold`) until it has let go for
/// `letGo` seconds. Asked is once for each hold, and once for each event in the calendar; `EventMatcher` says
/// which of the two belong together.
///
/// A yes to the question of the calendar starts the recording at once, also when nobody has joined yet: the
/// owner sees that it works, and the first words are never lost. The app that joins later is then taken to
/// carry the call (`Action.update`).
public struct CallWatcher: Sendable {
    public private(set) var settings: Settings

    /// One app's use of the microphone, from taking it to letting go of it for good.
    private struct Hold {
        /// Whether to ask about it. `settled`: we did, or it was recorded. `refused`: the owner said no.
        enum Standing { case open, settled, refused }
        var app: KnownApp
        var since: Date
        var playingSince: Date?
        /// Since when it has let go; nil while it holds on.
        var goneSince: Date?
        /// Since when its call is over although it may hold on.
        var overSince: Date?
        /// It may have begun before `since`: it was there when we first looked.
        var isOlder: Bool
        var standing = Standing.open
        /// The owner told us that it is in a call, so there is nothing to wait for.
        var isSure = false
        /// The owner pressed "stop" since it took the microphone: it gets a question, also when it is always recorded.
        var asksFirst = false

        var isOn: Bool { goneSince == nil && overSince == nil }
        /// Apps that make calls, not ones that merely listen.
        var isCall: Bool { [.call, .messenger, .browser].contains(app.kind) }
    }

    private struct Ask {
        let question: Question
        let since: Date
        var app: String?
        var event: CalendarEvent?
    }

    private struct Recording {
        let id: RecordingID
        var context: CallContext
        /// Only the owner ends it: he started it by hand, or went on with it when its app had let go.
        var byHand: Bool
        let since: Date
        /// The app that carries the call; nil until one has joined, as for a meeting in a room.
        var app: String?
        /// The app that carried it until the owner went on without one.
        var formerApp: String?
        /// The call already ran when the recording began, so there is no doubt which one it is.
        var isJoined: Bool
        /// It joined later, but at a time or in a way that leaves little doubt.
        var isCarried = false
        /// When an app of this call last held the microphone.
        var lastUse: Date
        /// Since when the microphone is free, once that is sure.
        var freeSince: Date?
        /// The event that may have begun when the app was gone from the microphone for a moment, or joined late.
        var next: CalendarEvent?
        /// The shorter of the two silences; nil until one was reported.
        var quiet: TimeInterval?
        var question: StopQuestion?
        var questionSince = Date.distantPast
        // The owner answered "go on" to a question of this kind.
        var goOnBeforeNext = false, goOnInSilence = false, goOnPastEnd = false
        var hasStarted = false
    }

    private enum Phase { case idle, asking(Ask), recording(Recording) }

    private struct Asked {
        var event: CalendarEvent
        var outcome: Outcome
        /// Whose call the no was about, when it came before its time; nil when it was about the event itself. Each of
        /// these has a place of its own, and the calendar still asks.
        var app: String?
        /// How far a no reaches: a call that begins later is another one, even with the same link.
        var until = Date.distantPast

        /// Whether it was said about this event, which was not moved to a later time since.
        func isAbout(_ other: CalendarEvent) -> Bool {
            (event.id == other.id && other.start < event.start.addingTimeInterval(60)) || CalendarRules.isSame(event, other)
        }
    }

    /// What became of the question about an event. `unanswered`: nobody was there to answer, so the call may
    /// be asked about once more when it really begins.
    private enum Outcome { case unanswered, refused, recorded }

    private var phase = Phase.idle
    private var holds: [String: Hold] = [:]
    private var events: [CalendarEvent] = []
    private var asked: [Asked] = []
    private var lastNumber = 0
    private var hasSeenMicrophone = false

    /// The time on the clock, for everything that has to do with the calendar.
    private var wall = Date.distantPast
    /// Our own time, for everything that is waited for: like the clock, but it never goes back.
    private var now = Date.distantPast
    private var shift: TimeInterval = 0
    private var asleepSince: Date?
    /// The last time the Mac slept.
    private var nap: ClosedRange<Date>?
    /// The event whose recording was cut off by that sleep.
    private var cutOff: String?
    /// The last time nothing at all was heard for ten seconds or more: on the clock, and in our own time.
    private var gap: (wall: Date, from: Date, to: Date)?

    /// Who falls out of a call or takes a break is back within this time.
    private static let rejoin: TimeInterval = 5 * 60

    public init(settings: Settings = Settings()) { self.settings = settings }

    public var state: State {
        switch phase {
        case .idle: return .idle
        case .asking(let ask): return .asking(ask.question)
        case .recording(let r): return r.hasStarted ? .recording(r.id, r.context) : .starting(r.id, r.context)
        }
    }

    /// Takes in what happened at `time` and says what is to be done now.
    public mutating func handle(_ input: Input, at time: Date) -> [Action] {
        var out: [Action] = []
        let previous = (wall: wall, now: now)
        // The ticks are our clock: one that lies behind says that it was set back. Anything else that lies behind is
        // only late, and counts from the last time we know.
        let isBehind = time.addingTimeInterval(shift) < now
        if isBehind, input == .tick { shift = now.timeIntervalSince(time) }
        if !isBehind || input == .tick { wall = time }
        now = max(now, time.addingTimeInterval(shift))
        if previous.now != .distantPast, wait(previous.now) >= 10 { gap = (previous.wall, previous.now, now) }

        switch input {
        case .tick: break
        case .micUsers(let users):
            // First what was true until this moment: the tick before may be a second old. But nothing may begin
            // yet, since the app that would have been next may be the one that lets go.
            advance(&out, mayBegin: false)
            take(users)
        case .callEnded(let bundleID):
            advance(&out, mayBegin: false)
            let id = KnownApps.find(bundleID).id
            if let hold = holds[id], hold.overSince == nil { holds[id]?.overSince = hold.goneSince ?? now }
        case .calendar(let all): events = CalendarRules.meetings(all)
        case .settings(let new): settings = new
        case .answer(let id, let answer): take(answer, to: id, &out)
        case .answerStop(let id, let stop): takeStop(stop, to: id, &out)
        case .startByHand: startByHand(&out)
        case .stopByHand:
            if case .recording(let r) = phase { endForOwner(r, at: wall, &out) }
            // This press never starts a recording. Whoever is in the next call already is asked about.
            for id in holds.keys { holds[id]?.asksFirst = true }
        case .recordingStarted(let id):
            if case .recording(var r) = phase, r.id == id { r.hasStarted = true; phase = .recording(r) }
        case .recordingFailed(let id), .recordingEnded(let id):
            // Not asked about again: it would most likely break off again. The owner is told why, and can press record.
            if case .recording(let r) = phase, r.id == id { close(r, &out) }
        case .silence(let me, let them):
            if case .recording(var r) = phase { r.quiet = max(0, min(me, them)); phase = .recording(r) }
        case .willSleep: if asleepSince == nil { fallAsleep(at: wall, &out) }
        case .didWake:
            // Nobody told us that it went to sleep: then it was when we heard nothing. A tick may have come before
            // this word. Without such a gap it did not sleep at all, or we were told twice.
            if asleepSince == nil, mayHaveSlept, let gap {
                if let begun = phaseSince, begun > gap.from { asleepSince = gap.wall } else { fallAsleep(at: gap.wall, &out) }
            }
            if asleepSince != nil { wakeUp() }
        }
        advance(&out)
        return out
    }

    /// What time alone decides.
    private mutating func advance(_ out: inout [Action], mayBegin: Bool = true) {
        guard asleepSince == nil else { return }
        forgetHolds()
        if case .recording(let r) = phase { watch(r, &out) }
        if case .asking(let ask) = phase { watch(ask, mayBegin: mayBegin, &out) }
        if mayBegin, case .idle = phase { look(&out) }
    }

    // MARK: - The microphone

    private mutating func take(_ users: Set<MicUser>) {
        var apps: [String: (app: KnownApp, isPlaying: Bool)] = [:]
        for user in users {
            let app = KnownApps.find(user)
            apps[app.id] = (app, user.isPlaying || apps[app.id]?.isPlaying == true)
        }
        for id in holds.keys where apps[id] == nil && holds[id]?.goneSince == nil {
            holds[id]?.goneSince = now
            holds[id]?.playingSince = nil
            // A refused call that is joined again soon is still the same one.
            if holds[id]?.standing == .refused, let event = event(of: id) {
                for i in places(event, for: id) { asked[i].until = max(asked[i].until, wall.addingTimeInterval(Self.rejoin)) }
            }
        }
        for (id, use) in apps {
            var hold = holds[id] ?? Hold(app: use.app, since: now, isOlder: !hasSeenMicrophone)
            var isAnother = false
            if let gone = hold.goneSince {
                // Back again. After a real break it may be another call.
                isAnother = hold.overSince != nil || wait(gone) >= settings.letGo
                if isAnother {
                    hold.since = now
                    hold.isOlder = false
                    hold.isSure = false
                    hold.asksFirst = false
                }
                hold.goneSince = nil
                hold.overSince = nil
            }
            hold.playingSince = use.isPlaying ? hold.playingSince ?? now : nil
            holds[id] = hold
            // "Not now" was about the call before, when the calendar says that the next one begins.
            if isAnother, hold.standing == .refused, let event = event(of: id), !isRefused(event, by: id),
               isStarting(event) { holds[id]?.standing = .open }
        }
        hasSeenMicrophone = true
    }

    /// Lets go of what is over, so that the next use of the microphone is a new call.
    private mutating func forgetHolds() {
        var carrier: String?
        if case .recording(let r) = phase { carrier = r.app }
        for (id, hold) in holds where id != carrier {
            guard let gone = hold.goneSince else { continue }
            let patience: TimeInterval
            switch hold.standing {
            case .open: patience = settings.debounce
            case .settled: patience = settings.letGo
            case .refused: patience = hold.app.kind == .browser ? max(settings.mutedPage, settings.letGo) : settings.letGo
            }
            if hold.overSince != nil || wait(gone) >= patience { holds[id] = nil }
        }
    }

    private func isRipe(_ hold: Hold) -> Bool {
        guard hold.isOn else { return false }
        if hold.isSure { return true }
        switch hold.app.kind {
        case .call: return wait(hold.since) >= settings.holdCallApp
        case .messenger:
            return wait(hold.since) >= settings.holdMessenger || hold.playingSince.map { wait($0) >= settings.holdCallApp } == true
        case .browser, .unknown, .never: return wait(hold.since) >= settings.holdOther
        }
    }

    /// The app is in another call than the one that was recorded: that gets a question of its own, at once.
    private mutating func reopen(_ id: String) {
        holds[id]?.standing = .open
        holds[id]?.isSure = true
    }

    private func rule(_ app: KnownApp) -> Rule {
        if let rule = settings.rules[app.id] { return rule }
        // Somebody may have written down the id of a helper, or in other capitals.
        let same = settings.rules.filter { KnownApps.find($0.key).id == app.id }.map(\.value)
        return same.contains(.never) ? .never : same.contains(.ask) ? .ask : same.first ?? (app.kind == .never ? .never : .ask)
    }

    private func rule(_ hold: Hold) -> Rule { hold.asksFirst && rule(hold.app) == .always ? .ask : rule(hold.app) }

    private func wait(_ since: Date) -> TimeInterval { now.timeIntervalSince(since) }
    /// Our own time as the clock on the wall shows it.
    private func onWall(_ time: Date) -> Date { wall.addingTimeInterval(-wait(time)) }

    // MARK: - The calendar

    private func event(of id: String) -> CalendarEvent? {
        guard let hold = holds[id] else { return nil }
        func call(_ h: Hold) -> EventMatcher.Call { .init(app: h.app, since: onWall(h.since), isOlder: h.isOlder) }
        let others = holds.filter { $0.key != id && $0.value.isOn }.values.map(call)
        return EventMatcher.event(for: call(hold), others: others, among: events)
    }

    /// The event as the calendar has it now; nil when it is gone or was moved to a later time.
    private func current(_ event: CalendarEvent) -> CalendarEvent? {
        let now = events.first { $0.id == event.id } ?? events.first { CalendarRules.isSame($0, event) }
        return now.flatMap { $0.start < event.start.addingTimeInterval(60) ? $0 : nil }
    }

    /// Where it stands in `asked`; nil when it was not asked about, or was moved to a later time since. With an app:
    /// where the no to the call in this app stands.
    private func place(_ event: CalendarEvent, by app: String? = nil) -> Int? {
        asked.lastIndex { $0.app == app && $0.isAbout(event) }
    }

    /// All that was said about the event and holds for the call in this app.
    private func places(_ event: CalendarEvent, for id: String) -> [Int] { [place(event), place(event, by: id)].compactMap { $0 } }

    /// A meeting that is recorded after all has no refusal any more, from no app.
    private mutating func remember(_ event: CalendarEvent, _ outcome: Outcome, by app: String? = nil, until: Date = .distantPast) {
        asked.removeAll { $0.event.end < wall.addingTimeInterval(-86_400) }
        asked.removeAll { $0.isAbout(event) && (outcome == .recorded || $0.app == nil || $0.app == app) }
        asked.append(Asked(event: event, outcome: outcome, app: app, until: until))
    }

    /// The owner wants no notes of this event. Said before it is time to ask, that was about something else: a
    /// recording to try it out, a page that listened, a look into an empty room. Then the calendar still asks, and
    /// only the call in `app` is not asked about again.
    private mutating func refuse(_ event: CalendarEvent, by app: String? = nil, isOver: Bool = false) {
        if isEarly(event) {
            guard let app else { return forget(event) }
            return remember(event, .refused, by: app, until: wall.addingTimeInterval(Self.rejoin))
        }
        remember(event, .refused, until: isOver ? wall : max(wall, event.start.addingTimeInterval(EventMatcher.late)))
    }

    /// Whether the no to this event is also one to the call in this app.
    private func isRefused(_ event: CalendarEvent, by id: String) -> Bool {
        guard let hold = holds[id] else { return false }
        return places(event, for: id).contains { asked[$0].outcome == .refused && onWall(hold.since) <= asked[$0].until }
    }

    private func isEarly(_ event: CalendarEvent) -> Bool { wall < event.start.addingTimeInterval(-settings.askBefore) }

    private mutating func forget(_ event: CalendarEvent) {
        if let i = place(event) { asked.remove(at: i) }
    }

    private func isDue(_ event: CalendarEvent) -> Bool {
        guard wall >= event.start.addingTimeInterval(-settings.askBefore), wall < CalendarRules.end(of: event) else { return false }
        let last = event.start.addingTimeInterval(settings.askAfterStart)
        // Later than that only when the Mac slept: when it was time to ask, or in the middle of the recording.
        return wall <= last || nap?.contains(last) == true || event.id == cutOff
    }

    private func isStarting(_ event: CalendarEvent) -> Bool { event.start <= wall.addingTimeInterval(EventMatcher.soon) }

    private func service(_ event: CalendarEvent?) -> CallService? { event?.joinLink.flatMap { JoinLink($0)?.service } }

    private func context(_ id: String?, _ event: CalendarEvent?) -> CallContext {
        guard let app = id.flatMap({ holds[$0]?.app }) else { return CallContext(app: nil, event: event) }
        let isPage = app.kind == .browser || app.kind == .unknown
        if isPage, let service = service(event), service.worksInBrowser { return CallContext(app: service.name, event: event) }
        return CallContext(app: app.name, event: event)
    }

    // MARK: - Nothing going on

    /// Looks for a call to ask about, first among those that run, then in the calendar.
    private mutating func look(_ out: inout [Action]) {
        if let (id, event) = alwaysCall() { return start(id, event, byHand: false, &out) }
        let calls = holds.filter { $0.value.standing == .open && isRipe($0.value) && rule($0.value) == .ask }
        for (id, _) in calls.sorted(by: { ($0.value.since, $0.key) < ($1.value.since, $1.key) }) {
            let event = event(of: id)
            // The owner already said no to this call, when the calendar asked.
            if let event, isRefused(event, by: id) { holds[id]?.standing = .refused; continue }
            return ask(id, event, &out)
        }
        for event in events where isDue(event) && place(event) == nil {
            // The call he said no to before its time still runs: this is the same question. When the Mac has just
            // woken up that must first be clear.
            let refused = holds.filter { $0.value.isOn && isRefused(event, by: $0.key) }
            if !refused.isEmpty {
                if refused.contains(where: { isRipe($0.value) }) { remember(event, .unanswered) }
                continue
            }
            // An app that is always or never recorded needs no question from the calendar either.
            if let app = service(event).flatMap(KnownApps.app(for:)), rule(app) != .ask { continue }
            let joined = holds.filter { $0.value.isOn && $0.value.isCall && self.event(of: $0.key) == event }.sorted { $0.key < $1.key }
            // It is recorded without a question once it has held the microphone for long enough.
            if joined.contains(where: { $0.value.standing == .open && rule($0.value) == .always }) { continue }
            // One that has only just taken the microphone may let go again, and must not take the question with it. It
            // joins the question later.
            let id = joined.first { $0.value.standing != .refused && isRipe($0.value) && rule($0.value) == .ask }?.key
            return ask(id, event, &out)
        }
    }

    /// A call of an app the owner set to `always`, unless he has just pressed "stop".
    private mutating func alwaysCall() -> (String, CalendarEvent?)? {
        let calls = holds.filter { $0.value.standing == .open && isRipe($0.value) && rule($0.value) == .always }
        for (id, _) in calls.sorted(by: { ($0.value.since, $0.key) < ($1.value.since, $1.key) }) {
            let event = event(of: id)
            if let event, isRefused(event, by: id) { holds[id]?.standing = .refused; continue }
            return (id, event)
        }
        return nil
    }

    private mutating func number() -> Int { lastNumber += 1; return lastNumber }

    private mutating func ask(_ id: String?, _ event: CalendarEvent?, _ out: inout [Action]) {
        let question = Question(id: QuestionID(number: number()), context: context(id, event),
                                app: id.flatMap { holds[$0]?.app }, showFor: settings.showQuestion)
        if let id { holds[id]?.standing = .settled }
        if let event { remember(event, .unanswered) }
        phase = .asking(Ask(question: question, since: now, app: id, event: event))
        out.append(.ask(question))
    }

    private mutating func start(_ id: String?, _ event: CalendarEvent?, byHand: Bool, _ out: inout [Action]) {
        if let id { holds[id]?.standing = .settled }
        if let event { remember(event, .recorded) }
        let r = Recording(id: RecordingID(number: number()), context: context(id, event), byHand: byHand, since: now,
                          app: id, isJoined: id != nil, lastUse: now)
        phase = .recording(r)
        out.append(.start(r.id, r.context))
    }

    private mutating func startByHand(_ out: inout [Action]) {
        // Whoever presses a button is awake.
        if asleepSince != nil { wakeUp() }
        switch phase {
        case .recording: return
        case .asking(let ask):
            out.append(.withdraw(ask.question.id))
            // When its call has just ended, this recording is about something else.
            start(ask.app.flatMap { holds[$0]?.isOn == true ? $0 : nil }, ask.event, byHand: true, &out)
        case .idle:
            // A call app before a browser, which may hold the microphone for something else; then the latest.
            let id = holds.filter { $0.value.isOn && $0.value.isCall && rule($0.value.app) != .never && isInCall($0.key) }.min {
                ($0.value.app.kind == .browser ? 1 : 0, $1.value.since, $0.key) < ($1.value.app.kind == .browser ? 1 : 0, $0.value.since, $1.key)
            }?.key
            // Without a call it may be a meeting in a room.
            start(id, id.map { event(of: $0) } ?? EventMatcher.event(at: wall, among: events), byHand: true, &out)
        }
    }

    /// Whether an app on the microphone is in a call, and not a page that listens or a voice message.
    private func isInCall(_ id: String) -> Bool {
        guard let hold = holds[id] else { return false }
        switch hold.app.kind {
        case .messenger: return hold.playingSince != nil || isRipe(hold)
        case .browser: return isRipe(hold) && (hold.playingSince != nil || event(of: id).map { EventMatcher.fit(hold.app, $0) >= 2 } == true)
        case .call: return true
        case .unknown, .never: return false
        }
    }

    // MARK: - A question is open

    private mutating func watch(_ old: Ask, mayBegin: Bool, _ out: inout [Action]) {
        var ask = old
        if let event = ask.event {
            ask.event = current(event)
            // Moved to a later time: it will be asked about again then.
            if ask.event == nil { forget(event) }
        }
        if let id = ask.app, holds[id]?.overSince != nil || holds[id].map({ rule($0.app) == .never }) ?? true { ask.app = nil }

        if mayBegin, let (id, event) = alwaysCall() {
            out.append(.withdraw(ask.question.id))
            // Nobody has answered this question, so it may come back.
            if let mine = ask.event { forget(mine) }
            if let mine = ask.app, mine != id { holds[mine]?.standing = .open }
            return start(id, event, byHand: false, &out)
        }
        // The call that the calendar announced has begun: still the same question.
        if ask.app == nil, let event = ask.event,
           let id = holds.keys.sorted().first(where: { holds[$0].map { $0.standing == .open && isRipe($0) && rule($0) == .ask } == true && self.event(of: $0) == event }) {
            ask.app = id
            holds[id]?.standing = .settled
        }
        phase = .asking(ask)

        let isOver: Bool
        if ask.app != nil { isOver = false } else if let event = ask.event {
            // One from the calendar waits for the call. One about a call that has ended, or was none, stays for as
            // long as the calendar would ask.
            isOver = ask.question.app == nil ? wall >= CalendarRules.end(of: event) : !isDue(event)
        } else { isOver = true }
        if isOver {
            // Joined early and left again: the calendar may still ask when it is time.
            if let event = ask.event, isEarly(event) { forget(event) }
        } else if wait(ask.since) >= ask.question.showFor, !mayHaveSlept {
            // During the call the owner saw it and let it pass. Who joined early may be away from the desk until it begins.
            if let app = ask.app {
                let isEarlyBird = ask.event.map { isEarly($0) } == true
                holds[app]?.standing = isEarlyBird ? .settled : .refused
                if let event = ask.event { refuse(event) }
            }
        } else { return }
        out.append(.withdraw(ask.question.id))
        phase = .idle
    }

    private mutating func take(_ answer: Answer, to id: QuestionID, _ out: inout [Action]) {
        guard case .asking(let ask) = phase, ask.question.id == id else { return }
        if answer == .yes { return start(ask.app, ask.event ?? ask.app.flatMap { event(of: $0) }, byHand: false, &out) }
        if answer == .neverForApp, let app = ask.question.app {
            settings.rules[app.id] = .never
            out.append(.saveRule(app: app.id, .never))
        }
        // Also the app that stands in the question, when another one has taken its place since.
        for id in [ask.app, ask.question.app?.id].compactMap({ $0 }) { holds[id]?.standing = .refused }
        if let event = ask.event { refuse(event, by: ask.app ?? ask.question.app?.id) }
        phase = .idle
    }

    // MARK: - A recording runs

    private mutating func watch(_ old: Recording, _ out: inout [Action]) {
        var r = old
        r.next = old.next.flatMap { stillNext($0, after: old) }
        learn(&r)
        guard follow(&r, &out) else { return }
        // An app that may be in the next call belongs to that one until the owner says "go on".
        if r.app != nil, !hasNext(r) { r.context = context(r.app, r.context.event) }
        if r.context != old.context { out.append(.update(r.id, r.context)) }

        // What there is to ask. Only a free microphone can end a recording without an answer.
        if (r.quiet ?? 0) < settings.silence { r.goOnInSilence = false }
        let cause: StopQuestion.Cause? = r.freeSince != nil ? .microphoneFree
            : hasNext(r) ? .nextCall
            : (r.quiet ?? 0) >= settings.silence && !r.goOnInSilence ? .silence
            : isPastEnd(r) && !r.goOnPastEnd ? .eventOver : nil
        // "Nobody speaks" and "the meeting should be over" ask the same thing. What the microphone says does not: the
        // owner must see which of the two he answers.
        func isFromMicrophone(_ cause: StopQuestion.Cause?) -> Bool { cause == .microphoneFree || cause == .nextCall }
        if let question = r.question,
           cause == nil || (question.cause != cause && (isFromMicrophone(question.cause) || isFromMicrophone(cause))) {
            out.append(.withdraw(question.id))
            r.question = nil
        }
        if let cause, r.question == nil {
            let question = StopQuestion(id: QuestionID(number: number()), recording: r.id, cause: cause,
                                        countdown: cause == .microphoneFree && isCarriedByItsApp(r) ? settings.countdown : nil)
            r.question = question
            r.questionSince = now
            out.append(.askToStop(question))
        }
        if let free = r.freeSince, let countdown = r.question?.countdown, wait(r.questionSince) >= countdown {
            return end(r, .callEnded, at: onWall(free), &out)
        }
        phase = .recording(r)
    }

    /// The app that carries the call, and the event, may only be known after the start.
    private mutating func learn(_ r: inout Recording) {
        if r.app == nil, let (id, isCarried) = joined(r) {
            // It may be in the next call already. Only the owner knows, unless nothing is known of this one yet.
            let next = r.context.event == nil && r.formerApp == nil ? nil : nextCall(id, after: r)
            r.isCarried = isCarried
            join(id, next, &r)
        }
        if r.context.event == nil, r.freeSince == nil, let id = r.app, holds[id]?.isOn == true, let event = event(of: id), event.id != r.next?.id {
            r.context = context(id, event)
            remember(event, .recorded)
        }
    }

    /// From now on this app carries the recording.
    private mutating func join(_ id: String, _ next: CalendarEvent?, _ r: inout Recording) {
        holds[id]?.standing = .settled
        r.app = id
        r.lastUse = now
        // It may be the one he said "go on" to before.
        if next?.id != r.next?.id { r.goOnBeforeNext = false }
        r.next = next
        // In another call, perhaps: then it must not end this recording when it goes.
        if next != nil {
            r.isJoined = false
            r.isCarried = false
        }
    }

    /// Whether the owner still has to say if the next call has begun. Not when that is over.
    private func hasNext(_ r: Recording) -> Bool {
        guard r.app != nil, !r.goOnBeforeNext, let next = r.next else { return false }
        return wall < CalendarRules.end(of: next)
    }

    /// The next call as the calendar has it now; nil when it is gone. Moved by a few minutes it is still the one the
    /// app is in.
    private func stillNext(_ old: CalendarEvent, after r: Recording) -> CalendarEvent? {
        guard let next = current(old) ?? r.app.flatMap({ event(of: $0) }) else { return nil }
        return (next.id == old.id || CalendarRules.isSame(next, old)) && !isRecorded(next, by: r) ? next : nil
    }

    private func isRecorded(_ event: CalendarEvent, by r: Recording) -> Bool {
        r.context.event.map { $0.id == event.id || CalendarRules.isSame($0, event) } == true
    }

    /// The call that belongs to a recording without one, and whether there is little doubt about it. That is one that
    /// began in a room, or that the owner went on with when its app had let go. Any app may join it once it has held
    /// the microphone for long enough: whether it is in the next call is asked then, and never passed over.
    private func joined(_ r: Recording) -> (String, isCarried: Bool)? {
        let on = holds.filter { $0.value.isOn }
        return on.compactMap { id, hold -> (id: String, fit: Int, isCarried: Bool)? in
            let isBack = id == r.formerApp
            guard hold.isCall || isBack, isRipe(hold), rule(hold.app) != .never else { return nil }
            let event = r.context.event, isPage = hold.app.kind == .browser
            let fit = event.map { EventMatcher.fit(hold.app, $0, others: on.filter { $0.key != id }.map(\.value.app)) } ?? 1
            // An app with a call the owner refused can still hold this one, if the link says so.
            guard hold.standing != .refused || fit >= 2 else { return nil }
            // Around its start a call app is taken for the call also when the event names no app, or another one:
            // many calendars add a link of their own that nobody uses.
            let isNear = !isPage && event.map { onWall(hold.since) <= $0.start.addingTimeInterval(EventMatcher.late) } == true
            let wasThere = r.byHand && hold.since <= r.since && (!isPage || hold.playingSince != nil)
            return (id, fit, isBack || (r.formerApp == nil && (isNear || wasThere)))
        }.min { ($1.fit, $0.id) < ($0.fit, $1.id) }.map { ($0.id, $0.isCarried) }
    }

    /// Follows the call by the microphone. False when the recording has ended.
    private mutating func follow(_ r: inout Recording, _ out: inout [Action]) -> Bool {
        guard let id = r.app, let hold = holds[id] else { return true }
        if hold.isOn {
            r.lastUse = now
            guard r.freeSince != nil else { return true }
            // It was gone for a while and is back: unmuted, loaded anew, or already the next call. Only the owner knows.
            r.freeSince = nil
            if let next = nextCall(id, after: r), next.id != r.next?.id {
                r.next = next
                r.goOnBeforeNext = false
            }
            return true
        }
        // Until it is gone for good, another one may be nothing.
        guard hold.overSince != nil || wait(r.lastUse) >= settings.letGo else { return true }
        let other = newcomer(r), next = other.flatMap { nextCall($0, after: r) }
        if let other, next == nil {
            // The owner moves the call to another app.
            r.freeSince = nil
            join(other, nil, &r)
            return true
        }
        let end = hold.overSince ?? r.lastUse
        if endsWithItsApp(r, hold.app) {
            self.end(r, next == nil ? .callEnded : .nextCall, at: onWall(end), &out)
            return false
        }
        r.freeSince = r.freeSince ?? end
        return true
    }

    /// Another call app that took the microphone while we recorded. One that held it before is something else. A call
    /// app that is there when the old one goes takes over at once; later it must have held it for a while, like the
    /// others. A page takes over from an app only when the link of the event runs in it.
    private func newcomer(_ r: Recording) -> String? {
        let isApp = r.app.flatMap { holds[$0]?.app.kind }.map { $0 == .call || $0 == .messenger } == true
        return holds.filter { id, hold in
            guard id != r.app, hold.isOn, hold.isCall, hold.standing == .open, hold.since >= r.since, rule(hold.app) != .never else { return false }
            if hold.app.kind == .call, r.freeSince == nil { return true }
            guard isRipe(hold) else { return false }
            if hold.app.kind == .messenger || !isApp { return true }
            let others = holds.filter { $0.key != id && $0.value.isOn }.map(\.value.app)
            return r.context.event.map { EventMatcher.fit(hold.app, $0, others: others) >= 2 } == true
        }.keys.min()
    }

    /// The event that has begun, when the calendar says that this is no longer the recorded call but the one after it.
    private func nextCall(_ id: String, after r: Recording) -> CalendarEvent? {
        guard let next = event(of: id), let app = holds[id]?.app, !isRecorded(next, by: r) else { return nil }
        let recorded = r.context.event
        // Another app than before, and its link says which meeting it is in: then it does not matter how early.
        let fit = EventMatcher.fit(app, next)
        if id != r.app, fit >= 2, recorded.map({ EventMatcher.fit(app, $0) < fit }) ?? true { return next }
        guard isStarting(next) else { return nil }
        guard let old = recorded else { return next }
        return wall >= CalendarRules.end(of: current(old) ?? old).addingTimeInterval(-10 * 60) ? next : nil
    }

    /// Whether the call is over for sure when this app lets go of the microphone. A page may only be muted, and
    /// what the owner started by hand is his to end.
    private func endsWithItsApp(_ r: Recording, _ app: KnownApp) -> Bool {
        guard !r.byHand, app.kind == .call || app.kind == .messenger else { return false }
        if r.isJoined { return true }
        // The recording was there before the call. The app may be guessed, or still be on its way into the call:
        // the preview of the camera, the waiting room.
        guard let event = r.context.event, EventMatcher.fit(app, event) == 3 else { return false }
        return wall >= event.start.addingTimeInterval(5 * 60)
    }

    /// Whether the recording is about the call in this app. If it began without one it may be a meeting in a
    /// room, during which a page used the microphone for a moment. That must not end it while nobody looks.
    private func isCarriedByItsApp(_ r: Recording) -> Bool {
        if r.isJoined || r.isCarried { return true }
        guard let event = r.context.event, let app = r.app.flatMap({ holds[$0]?.app }) else { return false }
        return EventMatcher.fit(app, event) >= 2
    }

    /// The meeting should be over, and nobody has said anything for a minute.
    private func isPastEnd(_ r: Recording) -> Bool {
        guard let event = r.context.event else { return false }
        guard wall >= CalendarRules.end(of: current(event) ?? event).addingTimeInterval(settings.overrun) else { return false }
        return r.quiet.map { $0 >= 60 } ?? (r.app.flatMap { holds[$0]?.isOn } != true)
    }

    private mutating func takeStop(_ stop: Bool, to id: QuestionID, _ out: inout [Action]) {
        guard case .recording(var r) = phase, let question = r.question, question.id == id else { return }
        r.question = nil
        if stop {
            if question.cause == .nextCall {
                if let app = r.app { reopen(app) }
                return end(r, .nextCall, at: wall, &out)
            }
            // Only a call that let go of the microphone a moment ago ended then. In a room, or after a "go on", the
            // talk went on without it.
            return endForOwner(r, at: question.countdown == nil ? wall : r.freeSince.map(onWall) ?? wall, &out)
        }
        switch question.cause {
        case .microphoneFree: break
        case .nextCall: r.goOnBeforeNext = true
        case .silence:
            r.goOnInSilence = true
            r.goOnPastEnd = r.goOnPastEnd || isPastEnd(r)
        case .eventOver: r.goOnPastEnd = true
        }
        // Whatever the question was: when its app has let go by now, it goes on like a meeting in a room.
        if let app = r.app, holds[app]?.isOn != true {
            r.formerApp = app
            r.app = nil
            r.freeSince = nil
            r.byHand = true
            r.isJoined = false
        }
        phase = .recording(r)
    }

    /// The owner wants no more notes of this call. He said nothing about another app, which may be in the next one,
    /// nor about the next call in the same app when he has not answered yet whether it has begun.
    private mutating func endForOwner(_ r: Recording, at time: Date, _ out: inout [Action]) {
        let isOn = r.app.map { holds[$0]?.isOn == true } == true
        if let app = r.app, isOn, !hasNext(r) { holds[app]?.standing = .refused }
        if let event = r.context.event {
            // It has not begun yet, so nothing says that he does not want it: when it does, the microphone may ask.
            if wall < event.start { remember(event, .unanswered) } else { refuse(event, isOver: (r.app ?? r.formerApp) != nil && !isOn) }
        }
        end(r, .owner, at: time, &out)
    }

    private mutating func end(_ r: Recording, _ reason: StopReason, at time: Date, _ out: inout [Action]) {
        close(r, &out)
        out.append(.stop(r.id, reason, at: time))
    }

    private mutating func close(_ r: Recording, _ out: inout [Action]) {
        if let question = r.question { out.append(.withdraw(question.id)) }
        // Over before the calendar would have asked: somebody tried it out, or looked in early.
        if let event = r.context.event, isEarly(event) { forget(event) }
        // The next call has had no question of its own yet.
        if let app = r.app, hasNext(r) { reopen(app) }
        phase = .idle
    }

    // MARK: - Sleep

    /// We heard nothing for a while, and only just hear something again. Whether the Mac slept we may be told next.
    private var mayHaveSlept: Bool { gap.map { wait($0.to) < 10 } == true }

    /// Since when a question is open or a recording runs.
    private var phaseSince: Date? {
        switch phase {
        case .idle: return nil
        case .asking(let ask): return ask.since
        case .recording(let r): return r.since
        }
    }

    /// Ends what runs. After waking, a call that is still there is asked about anew.
    private mutating func fallAsleep(at time: Date, _ out: inout [Action]) {
        cutOff = nil
        switch phase {
        case .idle: break
        case .asking(let ask):
            if let event = ask.event { forget(event) }
            if let app = ask.app { holds[app]?.standing = .open }
            out.append(.withdraw(ask.question.id))
            phase = .idle
        case .recording(let r):
            if let event = r.context.event { forget(event); cutOff = event.id }
            if let app = r.app { holds[app]?.standing = .open }
            end(r, .sleep, at: time, &out)
        }
        asleepSince = time
    }

    private mutating func wakeUp() {
        if let since = asleepSince { nap = since...max(since, wall) }
        asleepSince = nil
        gap = nil
        // Whatever held the microphone before must hold it again for the full time.
        for (id, hold) in holds where hold.goneSince == nil {
            holds[id]?.since = now
            holds[id]?.isOlder = true
            holds[id]?.isSure = false
            if hold.playingSince != nil { holds[id]?.playingSince = now }
        }
    }
}
