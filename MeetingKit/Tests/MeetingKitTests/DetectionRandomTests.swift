import Foundation
import Testing
@testable import MeetingKit

/// Thousands of short timelines in which anything may happen at any time, and what must hold in all of them.
@Suite struct DetectionRandomTests {
    struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func pick<T>(_ from: [T]) -> T { from[Int.random(in: from.indices, using: &self)] }
        mutating func chance(_ of: Double) -> Bool { Double.random(in: 0..<1, using: &self) < of }
    }

    static let links = ["https://zoom.us/j/87636383039", "https://zoom.us/j/99999999999", "https://meet.google.com/abc-defg-hij",
                        "https://teams.microsoft.com/l/meetup-join/19%3ax%40thread.v2/0", nil]
    static let apps = ["us.zoom.xos", "com.microsoft.teams2", "com.google.Chrome", "net.whatsapp.WhatsApp", "com.apple.Siri", "org.example.Other"]

    // Looked up so often that finding them out each time would take longer than everything else.
    static let known = Dictionary(uniqueKeysWithValues: apps.map { ($0, KnownApps.find($0)) })
    static let services: [URL: CallService] = {
        var out: [URL: CallService] = [:]
        for link in links { if let url = link.flatMap({ URL(string: $0) }) { out[url] = JoinLink(url)?.service } }
        return out
    }()
    /// How well each app fits an event with each link.
    static let fits: [String: [URL?: Int]] = known.mapValues { app in
        var out: [URL?: Int] = [:]
        for link in links { out[link.flatMap { URL(string: $0) }] = EventMatcher.fit(app, CalendarRulesTests.event("E", guests: 1, link: link)) }
        return out
    }

    /// Follows what the watcher says and does its own, simpler bookkeeping: of what is allowed, and of what must not
    /// be missed.
    ///
    /// Each meeting that is due and each call that has run for long enough must lead to a question. What excuses the
    /// watcher is written down for this one meeting or this one call, never for the rest of the timeline: a referee
    /// that looks away after the first no sees none of the faults that a no can cause.
    struct Referee {
        typealias W = CallWatcher
        /// `event` is the one the calendar has now, `was` the one it had last.
        typealias Open = (id: W.QuestionID, app: String?, since: Double, event: CalendarEvent?, was: CalendarEvent?)
        /// The owner does not want this meeting. A call that began after `until` is not meant by that. The time that is
        /// added when an app lets go is not in `atFirst`, since only the watcher knows for sure when it adds it.
        typealias No = (event: CalendarEvent, app: String?, until: Date, atFirst: Date)
        var watcher: W
        var faults: [String] = [], log: [String] = []
        /// Writing it all down takes most of the time, so that is done only for a seed that failed.
        var isLogged = false
        /// How often there was something to judge: a meeting that was due, a call that was asked about.
        var dueMeetings = 0, judgedCalls = 0
        var asks = 0, starts = 0, stops: [W.StopReason: Int] = [:], stopQuestions = 0, nextQuestions = 0

        /// The time on the wall, and the sum of all its steps forward: what a wait is measured in.
        var wall = christmasEve, passed = 0.0
        /// When the last ten seconds or more without a word were over.
        var gapEnd = -Double.infinity
        /// Nobody has said yet that the Mac is awake after them.
        var hasGap = false
        var isAsleep = false
        var calendar: [CalendarEvent] = []

        var users: [String: Bool] = [:]
        /// When each app took the microphone, and when it let go of it. A break shorter than the debounce does not count,
        /// just as for the watcher.
        var onSince: [String: Double] = [:], offSince: [String: Double] = [:]
        /// The earliest time from which the watcher may count: nor does a break after which an app is not yet gone.
        var callSince: [String: Double] = [:]
        /// Apps that held the microphone when the watcher began to look: their call may be older than it seems.
        var older: Set<String> = []
        var hasSeenMicrophone = false
        /// Apps whose call is over by the hint, and since when, while they still hold the microphone.
        var over: [String: Double] = [:]

        var question: Open?
        var stopQuestion: (id: W.QuestionID, countdown: Double?, since: Double, cause: W.StopQuestion.Cause)?
        var numbers: Set<Int> = []

        var recording: W.RecordingID?
        var context = CallContext()
        var recordedSince = 0.0
        /// The recording was started by hand, or goes on without its app because the owner said so: he ends it.
        var isByHand = false
        /// Its app had let go when he said "go on". Nobody carries it until an app has held the microphone for long enough.
        var isLeft = false
        /// The apps seen since the recording began, the recorded one among them.
        var members: Set<String> = []
        /// How much of the time since the start passed in jumps, without a tick.
        var jumps = 0.0
        var goOnAt: Double?
        /// The recorded app was away and is back, just when this event begins: is it the next call?
        var next: (app: String, event: CalendarEvent)?
        /// Apps that seemed to be in the next call, by their link, when the owner was asked about it.
        var joined: Set<String> = []
        /// The events that the calls may have been in at that moment.
        var about: [CalendarEvent] = []
        /// Since that question only the watcher knows which app carries the recording, until it says so.
        var hasMoved = false
        /// Events of which the owner said that they are not the next call.
        var wentOn: Set<String> = []

        /// Events the calendar asked about, with their start, until something happens that allows a second time.
        var askedEvents: [String: Date] = [:]
        /// Events that were asked about or recorded, each with the last time at which that was so.
        var dealtWith: [(event: CalendarEvent, at: Date)] = []
        /// Apps the owner said "not now" to, until they have been off for good.
        var refused: Set<String> = []
        /// Meetings that were turned down or let pass: a call that may belong to one needs no question. With an app it
        /// was before its time, and holds for the call in that app only.
        var turnedDown: [No] = []
        /// Apps that had a question or a recording for this use of the microphone.
        var covered: Set<String> = []
        /// Apps in the next call when the owner ended the recording: no answer to anything before counts for them.
        var free: Set<String> = []
        /// Apps that were on the microphone when the owner last pressed stop, and when that was. That press starts
        /// nothing, so they are asked about even when they are always recorded.
        var afterStop: Set<String> = [], stoppedAt = -Double.infinity

        // MARK: what it knows

        func kind(_ app: String) -> KnownApp.Kind { DetectionRandomTests.known[app]?.kind ?? .unknown }
        func fits(_ app: String, _ event: CalendarEvent) -> Bool { fit(app, event) > 0 }
        func fit(_ app: String, _ event: CalendarEvent) -> Int { DetectionRandomTests.fits[app]?[event.joinLink] ?? 0 }
        func rule(_ app: String) -> W.Rule { watcher.settings.rules[app] ?? (kind(app) == .never ? .never : .ask) }

        /// How long it must hold the microphone before it is asked about.
        func hold(_ app: String) -> Double {
            switch kind(app) {
            case .never: return .infinity
            case .call: return watcher.settings.holdCallApp
            case .messenger: return watcher.settings.holdMessenger
            case .browser, .unknown: return watcher.settings.holdOther
            }
        }
        func hasHeld(_ app: String, slack: Double = 1e-6) -> Bool {
            guard users[app] != nil, over[app] == nil, let since = onSince[app] else { return false }
            return passed - since >= hold(app) + slack
        }
        /// Whether the watcher may think so already.
        func mayHaveHeld(_ app: String) -> Bool {
            guard let since = callSince[app], lastUse(app) == passed else { return false }
            return passed - since >= (kind(app) == .messenger ? watcher.settings.holdCallApp : hold(app)) - 1e-6
        }
        /// Whether it is recorded without a question. Not the call that ran when the owner pressed stop.
        func startsByItself(_ app: String) -> Bool {
            guard watcher.settings.rules[app] == .always, over[app] == nil else { return false }
            return !afterStop.contains(app) || onSince[app] ?? passed > stoppedAt
        }
        /// When it took the microphone, on the clock.
        func onWall(_ app: String) -> Date { wall.addingTimeInterval((onSince[app] ?? passed) - passed) }
        /// Whether the no may be about the call in this app.
        func isMeant(_ app: String, by no: No) -> Bool { (no.app == nil || no.app == app) && fits(app, no.event) && onWall(app) <= no.until }

        func isGone(_ app: String) -> Bool { offSince[app].map { passed - $0 >= watcher.settings.letGo - 1e-6 } ?? (users[app] == nil) || over[app] != nil }
        /// When it last held the microphone for its call.
        func lastUse(_ app: String) -> Double { over[app] ?? offSince[app] ?? passed }
        /// The same for each app that may carry the recorded call.
        func lastUses() -> [Double] { members.filter { kind($0) != .never || watcher.settings.rules[$0] != nil }.map { lastUse($0) } }

        /// The apps that may be the one named here. A page in a browser goes by the name of its service.
        func carriers(_ context: CallContext) -> Set<String> {
            guard let name = context.app else { return [] }
            let service = context.event?.joinLink.flatMap { DetectionRandomTests.services[$0] }
            return Set(DetectionRandomTests.apps.filter { app in
                let isPage = kind(app) == .browser || kind(app) == .unknown
                return DetectionRandomTests.known[app]?.name == name || (isPage && service?.name == name)
            })
        }

        /// Those of them that were there during the recording.
        var carrying: Set<String> { carriers(context).intersection(members) }

        func isSame(_ a: CalendarEvent, _ b: CalendarEvent) -> Bool {
            abs(a.start.timeIntervalSince(b.start)) < 60 && (a.id == b.id || (a.joinLink != nil && a.joinLink == b.joinLink))
        }
        /// Whether it is the event from before, and was not moved to a later time since.
        func isStill(_ event: CalendarEvent, _ old: CalendarEvent) -> Bool {
            (old.id == event.id && event.start < old.start.addingTimeInterval(60)) || isSame(old, event)
        }
        /// The event as the calendar has it now. Moved to a later time it is another one.
        func current(_ old: CalendarEvent) -> CalendarEvent? {
            let new = calendar.first { $0.id == old.id } ?? calendar.first { isSame($0, old) }
            return new.flatMap { $0.start < old.start.addingTimeInterval(60) ? $0 : nil }
        }
        /// `next`, while the calendar has it and it is not over.
        func nextNow() -> (app: String, event: CalendarEvent)? {
            guard let next, let event = current(next.event), wall < CalendarRules.end(of: event) else { return nil }
            return (next.app, event)
        }
        func isTime(_ event: CalendarEvent) -> Bool { wall >= event.start.addingTimeInterval(-watcher.settings.askBefore) }
        func isDue(_ event: CalendarEvent) -> Bool {
            isTime(event) && wall < min(CalendarRules.end(of: event), event.start.addingTimeInterval(watcher.settings.askAfterStart))
        }
        func isDealtWith(_ event: CalendarEvent) -> Bool {
            dealtWith.contains { isStill(event, $0.event) && $0.at >= min($0.event.start, event.start).addingTimeInterval(-watcher.settings.askBefore) }
        }
        /// The apps that are, or were a moment ago, in a call that may belong to this event.
        func near(_ event: CalendarEvent) -> [String] {
            DetectionRandomTests.apps.filter { (users[$0] != nil || !isGone($0)) && fits($0, event) }
        }

        func isRecorded(_ event: CalendarEvent) -> Bool { context.event.map { $0.id == event.id || isStill(event, $0) } == true }
        /// Whether a call may be in this event by now, and no longer in the recorded one.
        func hasBegun(_ event: CalendarEvent) -> Bool {
            guard event.start <= wall.addingTimeInterval(120) else { return false }
            return context.event.map { wall >= CalendarRules.end(of: current($0) ?? $0).addingTimeInterval(-600) } ?? true
        }
        /// The event of a call in this app that began then, while these apps use the microphone.
        func event(of app: String, since: Date, among all: [String], isOlder: Bool = false) -> CalendarEvent? {
            let others = all.filter { $0 != app && over[$0] == nil }.map { EventMatcher.Call(app: KnownApps.find($0), since: wall) }
            return EventMatcher.event(for: .init(app: KnownApps.find(app), since: since, isOlder: isOlder), others: others, among: calendar)
        }
        /// The event of the call that runs in this app now. None if that depends on whether it is older than it seems.
        func event(of app: String, among all: [String]) -> CalendarEvent? {
            let found = self.event(of: app, since: onWall(app), among: all)
            guard older.contains(app) else { return found }
            return self.event(of: app, since: onWall(app), among: all, isOlder: true) == found ? found : nil
        }
        /// The events that the calls on the microphone may be in.
        func eventsNow() -> [CalendarEvent] {
            let all = Array(users.keys)
            return all.flatMap { app -> [CalendarEvent] in
                let since = [onSince[app], callSince[app]].compactMap { $0 }.map { wall.addingTimeInterval($0 - passed) }
                return since.flatMap { time in [false, true].compactMap { event(of: app, since: time, among: all, isOlder: $0) } }
            }
        }

        /// Calls that belong to another event, in a recording that no app carries, or carries any more.
        func nextCalls(slack: Double = 1e-6) -> Set<String> {
            guard recording != nil, isLeft || (context.event != nil && context.app == nil) else { return [] }
            return Set(users.keys.filter { app in
                guard hasHeld(app, slack: slack), [.call, .messenger, .browser].contains(kind(app)), rule(app) != .never,
                      !covered.contains(app), !refused.contains(app), !turnedDown.contains(where: { isMeant(app, by: $0) }) else { return false }
                // The app that was there before may have taken it up again without a word.
                if isLeft, carrying.contains(where: { $0 != app && mayHaveHeld($0) }) { return false }
                guard let other = event(of: app, among: Array(users.keys)),
                      !wentOn.contains(other.id), wall < CalendarRules.end(of: other), !isRecorded(other) else { return false }
                let mine = context.event.map { fit(app, $0) } ?? 0
                return hasBegun(other) || (fit(app, other) >= 2 && fit(app, other) > mine)
            })
        }

        // MARK: what it writes down

        /// A question or a recording about this event. Before it is time to ask, that was about something else: the
        /// calendar still asks.
        mutating func dealWith(_ event: CalendarEvent?) {
            guard let event else { return }
            guard isTime(event) else { askedEvents[event.id] = nil; return }
            if let i = dealtWith.firstIndex(where: { $0.event == event }) { dealtWith[i].at = max(dealtWith[i].at, wall) } else { dealtWith.append((event, wall)) }
        }

        mutating func forget(_ event: CalendarEvent?) {
            guard let event else { return }
            dealtWith = dealtWith.filter { !isStill(event, $0.event) }
        }

        /// `isOver`: its call has ended, so the next one with the same link is another one.
        mutating func turnDown(_ event: CalendarEvent, by app: String? = nil, isOver: Bool = false) {
            let isOnTime = isTime(event)
            guard isOnTime || app != nil else { return }
            let until = !isOnTime ? wall.addingTimeInterval(300) : isOver ? wall : max(wall, event.start.addingTimeInterval(900))
            turnedDown.append((event, isOnTime ? nil : app, until, until))
            free = free.filter { !fits($0, event) }
        }

        /// It is recorded after all, so what was refused before excuses nothing any more. The calls that run now have had
        /// their question.
        mutating func reopen(_ event: CalendarEvent?) {
            guard let event else { return }
            for no in turnedDown where isStill(event, no.event) {
                covered.formUnion(users.keys.filter { fits($0, no.event) && (no.app == nil || no.app == $0) })
            }
            turnedDown = turnedDown.filter { !isStill(event, $0.event) }
        }

        /// The app that carries the recording was away for a while. Is it in the next call now?
        mutating func comesBack(_ app: String, among all: [String]) {
            let old = nextNow()
            next = nil
            guard let other = event(of: app, among: all), !isRecorded(other), hasBegun(other) else {
                // The calendar names no other one now, so what was asked before it went away still waits for an answer.
                // After a "go on" without the app nothing does.
                if !isLeft, old?.app == app { next = old }
                return
            }
            if !wentOn.contains(other.id) { next = (app, other) }
        }

        // MARK: one thing happens

        mutating func send(_ input: W.Input, after seconds: Double = 0, late: Double = 0) {
            wall += seconds
            passed += max(0, seconds)
            jumps += max(0, seconds - 1)
            if seconds >= 10 {
                gapEnd = passed
                hasGap = true
            }
            for app in DetectionRandomTests.apps where isGone(app) && users[app] == nil {
                refused.remove(app)
                afterStop.remove(app)
            }
            // It may be back with this very input, after it was gone for good.
            let wasGone = members.contains { isGone($0) }, usesBefore = lastUses()

            let askedApp = question?.app, openCause = stopQuestion?.cause, wasRecording = recording != nil
            var isYes = false, isStop = false, isSameCall = false
            switch input {
            case .micUsers(let all):
                for app in DetectionRandomTests.apps {
                    if let user = all.first(where: { $0.bundleID == app }) {
                        if users[app] == nil {
                            let away = passed - (offSince[app] ?? -Double.infinity)
                            let isAnother = over[app] != nil || (offSince[app] != nil && away >= watcher.settings.letGo)
                            if isAnother { older.remove(app) }
                            if !hasSeenMicrophone { older.insert(app) }
                            if isGone(app) {
                                over[app] = nil
                                callSince[app] = passed
                            }
                            if away >= watcher.settings.mutedPage { covered.remove(app) }
                            if isAnother || away >= watcher.settings.debounce - 1e-6 { onSince[app] = passed }
                            if recording != nil, isAnother, !hasMoved, carrying == [app] { comesBack(app, among: all.map(\.bundleID)) }
                        }
                        users[app] = user.isPlaying
                        offSince[app] = nil
                        if recording != nil { members.insert(app) }
                    } else if users[app] != nil {
                        // Who is back soon is still in the same call.
                        for i in turnedDown.indices where isMeant(app, by: turnedDown[i]) {
                            turnedDown[i].until = max(turnedDown[i].until, wall.addingTimeInterval(300))
                        }
                        users[app] = nil
                        offSince[app] = passed
                    }
                }
                hasSeenMicrophone = true
            case .callEnded(let app): if over[app] == nil, users[app] != nil || !isGone(app) { over[app] = offSince[app] ?? passed }
            case .answer(let id, let answer) where id == question?.id:
                isYes = answer == .yes
                if !isYes, let open = question {
                    if let app = open.app { refused.insert(app) }
                    if let event = open.event {
                        turnDown(event, by: open.app)
                        dealWith(event)
                    }
                    // A no before its time, or after the event was moved, was to one call. Only the watcher knows to which
                    // when the calendar asked, or when the app in the question has gone.
                    if open.app.map({ isGone($0) }) != false, open.event.map({ isTime($0) }) != true, let event = open.event ?? open.was {
                        covered.formUnion(near(event))
                    }
                }
                question = nil
            case .answerStop(let id, let stop) where id == stopQuestion?.id:
                isStop = stop
                if !stop {
                    goOnAt = passed
                    if hasMoved { next = nil }
                    if !hasMoved, carrying.count == 1, carrying.allSatisfy({ users[$0] == nil || over[$0] != nil }) {
                        isLeft = true
                        isByHand = true
                    }
                    if stopQuestion?.cause == .nextCall {
                        isSameCall = true
                        // When the call joined a meeting in a room, only the watcher knows which event it meant.
                        wentOn.formUnion(nextNow().map { [$0.event.id] } ?? calendar.map(\.id))
                        next = nil
                    }
                }
                stopQuestion = nil
            case .recordingFailed(let id), .recordingEnded(let id):
                if id == recording {
                    recording = nil
                    dealWith(context.event)
                    covered.formUnion(carriers(context))
                }
            case .willSleep: isAsleep = true; askedEvents = [:]
            case .didWake:
                askedEvents = [:]
                // Who was meant by a no before the sleep still is.
                for i in turnedDown.indices where users.keys.contains(where: { isMeant($0, by: turnedDown[i]) }) {
                    turnedDown[i].until = max(turnedDown[i].until, wall)
                }
                beginAnew(isSure: isAsleep || (hasGap && passed - gapEnd < 10 - 1e-6))
                isAsleep = false
            // Whoever presses record has changed his mind.
            case .startByHand:
                if isAsleep { beginAnew(isSure: true) }
                isAsleep = false
                refused = []
            case .stopByHand:
                afterStop = Set(DetectionRandomTests.apps.filter { users[$0] != nil || !isGone($0) })
                stoppedAt = passed
            case .calendar(let all):
                askedEvents = [:]
                calendar = CalendarRules.meetings(all)
            case .settings: askedEvents = [:]
            default: break
            }
            if let old = question?.event {
                let moved = current(old)         // looked up first: it reads the question too
                question?.event = moved
                question?.was = old
            }

            var ranOut = false
            let actions = watcher.handle(input, at: wall.addingTimeInterval(-late))
            let hasStarted = actions.contains { action in
                if case .start = action { return true }
                return false
            }
            if isLogged, input != .tick || !actions.isEmpty { log.append("\(passed) \(input)") }
            for action in actions {
                if isLogged { log.append("    \(action)") }
                switch action {
                case .ask(let q):
                    asks += 1
                    let event = q.context.event
                    check(question == nil && stopQuestion == nil && recording == nil, "two questions, or one during a recording")
                    check(!isAsleep, "a question during sleep")
                    check(numbers.insert(q.id.number).inserted, "a number twice")
                    if let app = q.app?.id {
                        judgedCalls += 1
                        check(users[app] != nil && over[app] == nil, "a question about an app without a call")
                        check(rule(app) == .ask || (rule(app) == .always && afterStop.contains(app)), "a question against the rule")
                        check(!refused.contains(app), "not now was forgotten")
                        if let event {
                            let isRefused = turnedDown.contains { $0.app == app && isStill(event, $0.event) && onWall(app) <= $0.atFirst }
                            check(!isRefused, "a call was asked about again after a not now")
                        }
                        covered.insert(app)
                        free.remove(app)
                    } else if let event {
                        check(askedEvents[event.id] != event.start, "an event was asked about twice")
                        askedEvents[event.id] = event.start
                    } else { check(false, "a question about nothing") }
                    question = (q.id, q.app?.id, passed, event, event)
                    dealWith(event)
                case .askToStop(let q):
                    stopQuestions += 1
                    if q.cause == .nextCall {
                        nextQuestions += 1
                        about = eventsNow() + (nextNow().map { [$0.event] } ?? [])
                        if isLeft || context.app == nil {
                            check(hasMoved || DetectionRandomTests.apps.contains { mayHaveHeld($0) }, "an app joined too early")
                        } else if !hasMoved, carrying.count == 1, nextNow() == nil {
                            // It may come again when the clock was set back, or when he went on and only the watcher knows with what.
                            let isSetBack = wall < christmasEve.addingTimeInterval(passed - 1e-6)
                            check(isSetBack || about.contains { wentOn.contains($0.id) }, "asked about the next call although nobody came back")
                        }
                        joined.formUnion(nextCalls(slack: -1e-6))
                        hasMoved = hasMoved || isLeft || nextNow() == nil
                        isLeft = false
                    }
                    check(question == nil && stopQuestion == nil, "two questions")
                    check(q.recording == recording, "a question about another recording")
                    check(numbers.insert(q.id.number).inserted, "a number twice")
                    stopQuestion = (q.id, q.countdown, passed, q.cause)
                case .withdraw(let id):
                    if let open = question, open.id == id {
                        question = nil
                        if input == .willSleep || (input == .didWake && passed - gapEnd < 10) {
                            // It comes back after waking.
                            forget(open.was)
                            if let app = open.app { covered.remove(app) }
                        } else if passed - open.since >= watcher.settings.showQuestion - 1e-6 {
                            letPass(open, hasStarted: hasStarted)
                        } else {
                            check(hasStarted || open.event.map { isDue($0) } != true, "a question about a meeting that is due was taken away")
                            dealWith(open.event)
                            // Pushed aside by a recording, and not answered.
                            if hasStarted {
                                forget(open.event)
                                if let app = open.app { covered.remove(app) }
                            }
                        }
                    } else if let open = stopQuestion, open.id == id {
                        ranOut = open.countdown.map { passed - open.since >= $0 - 1e-6 } ?? false
                        stopQuestion = nil
                    } else { check(false, "withdrew what is not open") }
                case .start(let id, let new):
                    starts += 1
                    check(question == nil && stopQuestion == nil && recording == nil, "a start with something else open")
                    check(numbers.insert(id.number).inserted, "a number twice")
                    let always = users.keys.contains { startsByItself($0) }
                    check(isYes || input == .startByHand || always, "a start without a yes")
                    recording = id
                    recordedSince = passed
                    // During a recording that press does nothing.
                    isByHand = input == .startByHand && !wasRecording
                    // It may have pushed aside a question that nobody has answered, and that may come back.
                    if !isYes { askedEvents = [:] }
                    // A yes may come just after the app let go.
                    members = Set(DetectionRandomTests.apps.filter { users[$0] != nil || !isGone($0) || $0 == askedApp })
                    context = new
                    next = nil
                    joined = []
                    hasMoved = false
                    isLeft = false
                    wentOn = []
                    goOnAt = nil
                    jumps = 0
                    free.subtract(carriers(new))
                    covered.formUnion(carriers(new))
                    reopen(new.event)
                case .update(let id, let new):
                    check(id == recording, "news about another recording")
                    if isLeft || (context.app == nil && !hasMoved) {
                        let who = carriers(new)
                        check(who.contains { mayHaveHeld($0) }, "an app joined too early")
                        check(who.count != 1 || !who.isSubset(of: nextCalls(slack: -1e-6)), "the next call was taken for the old one")
                    }
                    if !isSameCall { checkTakeover(from: context, to: new) }
                    context = new
                    // In another app than that one it is no question any more: two calls at once are one recording.
                    if let app = next?.app, !carriers(new).contains(app) { next = nil }
                    hasMoved = false
                    isLeft = false
                    // By its link the app belongs to a call that got a yes since.
                    refused.subtract(carriers(new))
                    covered.formUnion(carriers(new))
                    reopen(new.event)
                case .stop(let id, let reason, let at):
                    stops[reason, default: 0] += 1
                    check(id == recording, "stopped another recording")
                    check(stopQuestion == nil, "a stop with a question left open")
                    check(at <= max(wall, christmasEve.addingTimeInterval(passed)), "a stop in the future")
                    switch reason {
                    case .owner: check(isStop || input == .stopByHand, "the owner did not stop it")
                    case .sleep: check(input == .willSleep || input == .didWake, "no sleep")
                    case .callEnded, .nextCall:
                        check(isStop || !isByHand || ranOut, "what is the owner's to end ended without a question")
                        check(isStop || wasGone || members.contains { isGone($0) }, "stopped although nobody let go for long enough")
                    }
                    let mine = hasMoved ? members : carriers(context)
                    dealWith(context.event)
                    // The next call has had no question of its own yet, unless the owner turned that event down before.
                    var asNext = nextNow().map { [$0.app] } ?? []
                    if asNext.isEmpty, openCause == .nextCall, context.app == nil, joined.count == 1 { asNext = Array(joined) }
                    asNext = asNext.filter { app in users[app] != nil && !turnedDown.contains { isMeant(app, by: $0) } }
                    if reason == .sleep { forget(context.event) } else {
                        // In the time that waits are measured in, since the clock may have been set back.
                        let ago = wall.timeIntervalSince(at), end = passed - ago
                        // Which of the apps carried the call only the watcher knows; one of them did.
                        check(end >= ((usesBefore + lastUses()).min() ?? passed) - 1e-6, "ended while the call still ran")
                        let last = mine.map { lastUse($0) }.max() ?? .infinity
                        check(reason != .callEnded || end <= max(recordedSince, last) + 1e-6, "ended later than the call")
                        check(end >= (goOnAt ?? -Double.infinity) - 1e-6, "ended before the owner said go on")
                        check(ago <= watcher.settings.letGo + watcher.settings.countdown + 2 + jumps, "ended long before now")
                        if reason == .owner, let event = context.event, wall >= event.start {
                            let there = mine.intersection(members)
                            turnDown(event, isOver: isLeft || (!there.isEmpty && there.allSatisfy { users[$0] == nil }))
                        }
                    }
                    // He says that the next call has begun, whichever app it is in.
                    if reason == .nextCall, isStop { refused = [] }
                    if reason == .sleep || (reason == .nextCall && isStop) {
                        // The app that still holds the microphone is asked about anew, if there is no doubt which one it is.
                        if carrying.count == 1 { covered.subtract(carriers(context).filter { users[$0] != nil }) }
                    } else { covered.formUnion(carriers(context)) }
                    if reason == .owner {
                        covered.subtract(asNext)
                        free.formUnion(asNext)
                        // The recorded call itself is not asked about again.
                        if openCause != .nextCall, !hasMoved, !isLeft, carrying.count == 1 {
                            refused.formUnion(carrying.filter { users[$0] != nil && over[$0] == nil })
                        }
                    }
                    recording = nil
                case .saveRule(_, let rule): check(rule == .never, "a rule the owner did not choose")
                }
            }

            switch watcher.state {
            case .idle: check(question == nil && recording == nil, "idle?")
            case .asking(let q): check(q.id == question?.id && recording == nil, "asking?")
            case .starting(let id, _), .recording(let id, _): check(id == recording && question == nil, "recording?")
            }
            if !isAsleep {
                // Just after a gap the word that the Mac slept may still come, so a question stays for ten seconds more.
                let isTooLong = question.map { passed - $0.since >= watcher.settings.showQuestion + 1e-6 } == true
                check(!isTooLong || passed - gapEnd < 10 + 1e-6, "a question stays open")
                check(stopQuestion.map { passed - $0.since < ($0.countdown ?? .infinity) + 1e-6 } ?? true, "the countdown ran out")
                if stopQuestion?.cause == .nextCall {
                    let isOn = members.contains { kind($0) != .never && !isGone($0) }
                    let isThere = calendar.contains { event in wall < CalendarRules.end(of: event) && context.event.map { isStill(event, $0) } != true }
                    check(isOn && isThere, "a question about a next call that is not there")
                    let isKept = calendar.contains { event in about.contains { $0.id == event.id || isSame($0, event) } }
                    check(isKept, "the next call is gone, but not the question about it")
                }
                checkNothingIsMissed()
            }
        }

        /// Whoever holds the microphone must hold it again for the full time, if the Mac slept.
        private mutating func beginAnew(isSure: Bool) {
            for app in onSince.keys { onSince[app] = passed }
            older.formUnion(users.keys)
            if isSure {
                callSince = onSince
                hasGap = false
            }
        }

        /// The question was shown for its full time and nobody answered.
        private mutating func letPass(_ open: Open, hasStarted: Bool) {
            // Without a reason to take it away it must wait until it is clear whether the Mac slept.
            let isCall = open.app.map { !isGone($0) && rule($0) != .never } == true
            let isMeeting = open.event.map { open.app == nil ? wall < CalendarRules.end(of: $0) : isDue($0) } == true
            check(hasStarted || !(isCall || isMeeting) || passed - gapEnd >= 10 - 1e-6, "a question ran out although the Mac may have slept")
            dealWith(open.event)
            guard let event = open.event ?? open.was else { return }
            // During the call it was seen and let pass. Before its time the calendar asks again.
            let apps = near(event)
            if !isTime(event) { covered.formUnion(apps) } else if !apps.isEmpty { turnDown(event) }
        }

        /// The recording goes on in another app. That must not be the next meeting.
        private mutating func checkTakeover(from old: CallContext, to new: CallContext) {
            let before = carriers(old)
            guard !before.isEmpty, before.isDisjoint(with: carriers(new)),
                  let app = users.keys.first(where: { DetectionRandomTests.known[$0]?.name == new.app && [.call, .messenger].contains(kind($0)) }) else { return }
            let mine = old.event.map { fit(app, $0) } ?? 0
            let better = calendar.filter { !wentOn.contains($0.id) }.contains {
                fit(app, $0) >= 2 && fit(app, $0) > mine && wall >= $0.start.addingTimeInterval(-900) && wall < CalendarRules.end(of: $0)
            }
            // With two such links nobody knows which of the two it is.
            let isClear = calendar.filter { fit(app, $0) == 3 }.count < 2
            check(!better || !isClear, "the next call was taken for the old one")
        }

        /// While nothing goes on, a meeting that is due and a call that has run for long enough lead to a question.
        /// During a recording the next call in the same app does.
        mutating func checkNothingIsMissed() {
            // The call the owner said no to is still on when the meeting begins: that is the same question. After the Mac
            // slept it must first hold the microphone for the full time again.
            var waiting: [CalendarEvent] = []
            for event in calendar where isDue(event) {
                let same = turnedDown.compactMap { no -> String? in
                    guard let app = no.app, users[app] != nil, over[app] == nil, isStill(event, no.event), isMeant(app, by: no) else { return nil }
                    return app
                }
                if same.isEmpty { continue }
                waiting.append(event)
                if same.contains(where: { passed - (callSince[$0] ?? passed) >= hold($0) - 1e-6 }) { dealWith(event) }
            }
            guard watcher.state == .idle else {
                guard recording != nil else { return }
                // When the event is gone, so is the question about it.
                if let event = next?.event, current(event) == nil { next = nil }
                // Without an app, one that is never recorded does not join.
                if let next = nextNow(), users[next.app] != nil, over[next.app] == nil,
                   !isLeft || (hasHeld(next.app) && rule(next.app) != .never) {
                    check(stopQuestion?.cause == .nextCall, "the next call began without a question")
                }
                if stopQuestion == nil { check(nextCalls().isSubset(of: joined), "a call for the next meeting joined without a question") }
                checkCarrier()
                return
            }
            let settings = watcher.settings, live = users.keys.filter { over[$0] == nil }
            // What is always recorded comes before any question.
            let always = live.contains { startsByItself($0) }
            for event in calendar where isDue(event) && !always && !waiting.contains(event) {
                // An app that is always or never recorded needs no question from the calendar.
                let service = event.joinLink.flatMap { DetectionRandomTests.services[$0] }
                if let app = service.flatMap(KnownApps.app(for:)), (settings.rules[app.id] ?? .ask) != .ask { continue }
                dueMeetings += 1
                check(isDealtWith(event), "a meeting was not asked about")
            }
            for app in live where rule(app) != .never && !covered.contains(app) && hasHeld(app) {
                let isRefused = turnedDown.contains { isMeant(app, by: $0) }
                check(isRefused && !free.contains(app), "a call was not asked about")
                // That no was to this call, for as long as it runs.
                covered.insert(app)
            }
        }

        /// Who carries the recording, as far as that can be seen from outside. When it is gone for good, somebody is asked.
        private mutating func checkCarrier() {
            if isLeft, carrying.contains(where: { mayHaveHeld($0) && (kind($0) == .messenger || callSince[$0] != onSince[$0]) }) {
                // Back already, or not quite: only the watcher knows.
                isLeft = false
                hasMoved = true
                next = nil
            }
            if isLeft, carrying.contains(where: { hasHeld($0) && rule($0) != .never }) { isLeft = false }
            guard !hasMoved, carrying.count == 1, let app = carrying.first else { return }
            if isLeft {
                if users[app] != nil, !mayHaveHeld(app) || rule(app) == .never { comesBack(app, among: Array(users.keys)) }
            } else if stopQuestion == nil {
                let isOver = isGone(app) && passed - max(lastUse(app), recordedSince) >= watcher.settings.letGo + 1e-6
                check(!isOver, "the call is over and nobody is asked")
            }
        }

        mutating func check(_ isRight: Bool, _ fault: String) {
            if !isRight { faults.append(fault); log.append("    ! " + fault) }
        }
    }

    /// Short waits, so that much happens in little time.
    static func settings(_ dice: inout Dice) -> CallWatcher.Settings {
        var s = CallWatcher.Settings()
        s.askBefore = 20; s.askAfterStart = 60; s.showQuestion = 13; s.holdOther = 6; s.holdMessenger = 7
        s.countdown = 8; s.mutedPage = 12; s.silence = 15; s.overrun = 10
        for app in ["us.zoom.xos", "com.microsoft.teams2", "com.google.Chrome"] where dice.chance(0.2) { s.rules[app] = dice.pick([.always, .never]) }
        return s
    }

    static func timeline(seed: UInt64, isLogged: Bool = false) -> Referee {
        var dice = Dice(state: seed)
        var line = Referee(watcher: CallWatcher(settings: settings(&dice)))
        line.isLogged = isLogged
        // Often the meetings are back to back, as on a full day.
        let isFull = dice.chance(0.4)
        var events: [CalendarEvent] = []
        for i in 0..<3 {
            let at = dice.pick([-1, 0, 1, 1, 2, 3]), length = dice.pick([1, 2, 3])
            events.append(CalendarRulesTests.event("E\(i)", at: Double(isFull ? 2 * i : at), for: Double(isFull ? 2 : length), guests: 1, link: dice.pick(links)))
        }
        // Or a meeting in a room has been running for a while, and is recorded.
        let isRoom = dice.chance(0.25)
        if isRoom {
            for (i, (at, length)) in [(-20, 22), (3, 2), (5, 2)].enumerated() {
                events[i].start = christmasEve.addingTimeInterval(Double(at) * 60)
                events[i].end = christmasEve.addingTimeInterval(Double(at + length) * 60)
            }
        }
        line.send(.calendar(events))
        if isRoom { line.send(.startByHand) }
        for _ in 0..<40 {
            // Ticks until something happens, a second apart.
            var gap = dice.pick([0, 0.2, 0.4, 1, 2, 3.5, 4.9, 5.1, 7, 14])
            while gap >= 1 { line.send(.tick, after: 1); gap -= 1 }
            switch Int.random(in: 0..<36, using: &dice) {
            case 0..<11:
                var users = line.users
                let app = dice.pick(apps)
                if users[app] == nil || dice.chance(0.1) { users[app] = dice.chance(0.6) } else { users[app] = nil }
                line.send(.micUsers(Set(users.map { MicUser(bundleID: $0.key, isPlaying: $0.value) })), after: gap)
            case 11..<17:
                if let open = line.question {
                    let isEarly = open.app != nil && open.event.map { !line.isTime($0) } == true
                    line.send(.answer(open.id, dice.pick([.yes, .yes, .yes, .notNow, .notNow, .neverForApp])), after: gap)
                    // Whoever says no early may close the lid and open it again when the meeting runs. Only then does the
                    // Mac say who has let go of the microphone.
                    if isEarly, line.watcher.state == .idle, dice.chance(0.3) {
                        line.send(.willSleep, after: 1)
                        line.send(.didWake, after: dice.pick([30, 60, 200]))
                        line.send(.micUsers([]), after: 0.2)
                    }
                }
                if let open = line.stopQuestion?.id { line.send(.answerStop(open, stop: dice.chance(0.4)), after: gap) }
            case 17:
                let old = CallWatcher.QuestionID(number: Int.random(in: 0...20, using: &dice))
                if old != line.question?.id, old != line.stopQuestion?.id { line.send(dice.chance(0.5) ? .answer(old, .yes) : .answerStop(old, stop: true), after: gap) }
            case 18: line.send(.startByHand, after: gap)
            case 19: line.send(.stopByHand, after: gap)
            case 20: line.send(.callEnded(bundleID: "com.microsoft.teams2"), after: gap)
            case 21, 22:
                let i = dice.pick([0, 1, 2]), by = Double(dice.pick([-120, -30, 30, 60, 120]))
                events[i].start += by
                events[i].end += by
                line.send(.calendar(events.filter { _ in dice.chance(0.8) }), after: gap)
            case 23, 24:
                let me = dice.pick([0.0, 20, 70]), them = dice.pick([0.0, 20, 70])
                line.send(.silence(me: me, them: them), after: gap)
            case 25:
                line.send(.willSleep, after: gap)
                line.send(.didWake, after: dice.pick([1, 30, 200]))
                if dice.chance(0.5) { line.send(.micUsers([]), after: 0.2) }
            case 26:
                // Nobody said that it goes to sleep. A tick may come before the word that it is awake.
                let isTick = dice.chance(0.5)
                line.send(isTick ? .tick : .didWake, after: dice.pick([1, 30, 200]))
                line.send(.didWake, after: 0.5)
                if dice.chance(0.5) { line.send(.micUsers([]), after: 0.2) }
            case 27: line.send(.tick, after: dice.pick([-600, -20, -1, 20]))
            case 28:
                let id = dice.chance(0.5) ? line.recording : nil
                line.send(.recordingEnded(id ?? .init(number: Int.random(in: 100...200, using: &dice))), after: gap)
            case 29..<34:
                // An app lets go for about as long as it takes to count as gone, and comes back: the recorded one, if
                // there is a recording. It may be quiet meanwhile, and the owner may end the recording just then.
                let on = apps.filter { line.users[$0] != nil }
                let mine = line.recording == nil ? [] : on.filter { line.carriers(line.context).contains($0) }
                guard !on.isEmpty else { break }
                let app = dice.pick(mine.isEmpty ? on : mine), all = Set(line.users.map { MicUser(bundleID: $0.key, isPlaying: $0.value) })
                line.send(.micUsers(all.filter { $0.bundleID != app }), after: gap)
                for _ in 0..<dice.pick([4, 6, 7]) { line.send(.tick, after: 1) }
                if let open = line.stopQuestion?.id, dice.chance(0.5) {
                    line.send(.answerStop(open, stop: false))
                    line.send(.silence(me: 20, them: 20), after: 1)
                }
                line.send(.micUsers(all), after: 0.3)
                if dice.chance(0.3) { line.send(.stopByHand, after: 2) }
            case 34:
                // Word of something that was a while ago.
                line.send(.tick, after: gap)
                let me = dice.pick([0.0, 20, 70]), them = dice.pick([0.0, 20, 70])
                line.send(.silence(me: me, them: them), late: dice.pick([2, 7, 30]))
            default:
                var settings = line.watcher.settings
                let app = dice.pick(apps)
                settings.rules[app] = dice.pick([.ask, .always, .never])
                line.send(.settings(settings), after: gap)
            }
        }
        // Everybody goes home. No question may be left, except whether a meeting in a room is over: that one waits for an
        // answer.
        line.send(.micUsers([]))
        line.send(.calendar([]))
        line.send(.silence(me: 0, them: 0))
        for _ in 0..<20 { line.send(.tick, after: 1) }
        let isLeft = line.stopQuestion.map { $0.cause != .microphoneFree || $0.countdown != nil } ?? false
        line.check(line.question == nil && !isLeft, "a question is left")
        line.send(.stopByHand)
        line.check(line.watcher.state == .idle, "it does not come to rest")
        return line
    }

    @Test(arguments: 0..<4) func whateverHappensTheRulesHold(part: Int) {
        var asks = 0, starts = 0, stopQuestions = 0, nextQuestions = 0, dueMeetings = 0, judgedCalls = 0, stops: [CallWatcher.StopReason: Int] = [:]
        let count = ProcessInfo.processInfo.environment["SEEDS"].flatMap(Int.init) ?? 750
        for seed in UInt64(part * count)..<UInt64((part + 1) * count) {
            let line = Self.timeline(seed: seed)
            if let fault = line.faults.first {
                Issue.record("seed \(seed): \(fault)\n\(Self.timeline(seed: seed, isLogged: true).log.joined(separator: "\n"))")
                return
            }
            asks += line.asks
            starts += line.starts
            stopQuestions += line.stopQuestions
            nextQuestions += line.nextQuestions
            dueMeetings += line.dueMeetings
            judgedCalls += line.judgedCalls
            stops.merge(line.stops, uniquingKeysWith: +)
        }
        // The timelines are worth something only when all of it really happens in them.
        #expect(asks > 2 * count && starts > count && stopQuestions > count / 4, "\(asks) \(starts) \(stopQuestions)")
        #expect(dueMeetings > 10 * count && judgedCalls > count, "\(dueMeetings) \(judgedCalls)")
        for reason in [CallWatcher.StopReason.callEnded, .owner, .sleep] { #expect(stops[reason, default: 0] > count / 75, "\(stops)") }
        // In the same app only the owner's word makes it the next call, so these are rarer.
        #expect(stops[.nextCall, default: 0] > count / 250 && nextQuestions > count / 250, "\(stops) \(nextQuestions)")
    }

    /// The owner changes the headset, the network stumbles, the app mutes by letting go: none of it ends a call.
    @Test(arguments: ["us.zoom.xos", "com.google.Chrome", "net.whatsapp.WhatsApp"]) func aShortGapNeverEndsARecording(app: String) {
        for seed in 1...300 as ClosedRange<UInt64> {
            var dice = Dice(state: seed), time = christmasEve, watcher = CallWatcher(), nextTick = time
            func user(_ id: String) -> MicUser { MicUser(bundleID: id, isPlaying: true) }
            /// Everything the watcher wants while `seconds` pass and then the microphone changes hands.
            func pass(_ seconds: Double, then users: Set<MicUser>) -> [CallWatcher.Action] {
                var out: [CallWatcher.Action] = []
                let end = time.addingTimeInterval(seconds)
                while nextTick <= end {
                    out += watcher.handle(.tick, at: nextTick)
                    nextTick += 1
                }
                time = end
                return out + watcher.handle(.micUsers(users), at: time)
            }
            _ = pass(0, then: [user(app)])
            guard case .ask(let question)? = pass(30, then: [user(app)]).first else { Issue.record("no question"); return }
            #expect(watcher.handle(.answer(question.id, .yes), at: time).count == 1)
            for _ in 0..<30 {
                let others: Set<MicUser> = dice.chance(0.3) ? [user(dice.pick(["com.apple.Siri", "com.microsoft.teams2", "org.example.Other"]))] : []
                var actions = pass(.random(in: 0.05...20, using: &dice), then: others)
                actions += pass(.random(in: 0.05...4.95, using: &dice), then: [user(app)])
                #expect(actions.isEmpty, "seed \(seed)")
            }
            // And a long one does.
            _ = pass(10, then: [])
            #expect(!pass(6, then: []).isEmpty)
        }
    }
}
