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

    /// Follows what the watcher says and does its own, much simpler bookkeeping of what is allowed.
    struct Referee {
        typealias W = CallWatcher
        let apps = ["us.zoom.xos", "com.microsoft.teams2", "com.google.Chrome", "net.whatsapp.WhatsApp", "com.apple.Siri", "org.example.Other"]
        var watcher: W
        var faults: [String] = [], log: [String] = []
        /// Writing it all down takes most of the time, so that is done only for a seed that failed.
        var isLogged = false
        var asks = 0, starts = 0, stops: [W.StopReason: Int] = [:], stopQuestions = 0

        /// The time on the wall, and the sum of all its steps forward: what a wait is measured in.
        var wall = christmasEve, passed = 0.0
        var users: [String: Bool] = [:]
        /// When each app let go of the microphone.
        var offSince: [String: Double] = [:]
        /// Apps whose call is over by the hint, while they still hold the microphone.
        var over: Set<String> = []
        /// Apps the owner said "not now" to, until they have been off for good.
        var refused: Set<String> = []
        var question: (id: W.QuestionID, app: String?, since: Double)?
        var stopQuestion: (id: W.QuestionID, countdown: Double?, since: Double)?
        var recording: W.RecordingID?
        /// The apps seen since the recording began, the recorded one among them.
        var members: Set<String> = []
        var numbers: Set<Int> = []
        /// The recording was started by hand.
        var isByHand = false
        /// Events the calendar asked about, until something happens that allows a second time.
        var askedEvents: Set<String> = []
        var isAsleep = false

        func isGone(_ app: String) -> Bool { offSince[app].map { passed - $0 >= watcher.settings.letGo - 1e-6 } ?? (users[app] == nil) || over.contains(app) }

        mutating func send(_ input: W.Input, after seconds: Double = 0) {
            wall += seconds
            passed += max(0, seconds)
            for app in refused where isGone(app) && users[app] == nil { refused.remove(app) }
            // It may be back with this very input, after it was gone for good.
            let wasGone = members.contains(where: isGone)

            let askedApp = question?.app
            var isYes = false, isStop = false
            switch input {
            case .micUsers(let all):
                for app in apps {
                    if let user = all.first(where: { $0.bundleID == app }) {
                        if users[app] == nil, isGone(app) { over.remove(app) }
                        users[app] = user.isPlaying
                        offSince[app] = nil
                        if recording != nil { members.insert(app) }
                    } else if users.removeValue(forKey: app) != nil { offSince[app] = passed }
                }
            case .callEnded(let app): if users[app] != nil || !isGone(app) { over.insert(app) }
            case .answer(let id, let answer) where id == question?.id:
                isYes = answer == .yes
                if !isYes, let app = question?.app { refused.insert(app) }
                question = nil
            case .answerStop(let id, let stop) where id == stopQuestion?.id:
                isStop = stop
                stopQuestion = nil
            case .recordingFailed(let id), .recordingEnded(let id): if id == recording { recording = nil }
            case .willSleep: isAsleep = true; askedEvents = []
            case .didWake: isAsleep = false; askedEvents = []
            // Whoever presses record has changed his mind.
            case .startByHand: isAsleep = false; refused = []
            case .calendar, .settings: askedEvents = []
            default: break
            }

            var ranOut = false
            let actions = watcher.handle(input, at: wall)
            if isLogged, input != .tick { log.append("\(passed) \(input)") }
            for action in actions {
                if isLogged { log.append("    \(action)") }
                switch action {
                case .ask(let q):
                    asks += 1
                    check(question == nil && stopQuestion == nil && recording == nil, "two questions, or one during a recording")
                    check(!isAsleep, "a question during sleep")
                    check(numbers.insert(q.id.number).inserted, "a number twice")
                    if let app = q.app {
                        check(users[app.id] != nil && !over.contains(app.id), "a question about an app without a call")
                        check((watcher.settings.rules[app.id] ?? (app.kind == .never ? .never : .ask)) == .ask, "a question against the rule")
                        check(!refused.contains(app.id), "not now was forgotten")
                    } else if let event = q.context.event {
                        check(askedEvents.insert("\(event.id) \(event.start)").inserted, "an event was asked about twice")
                    } else { check(false, "a question about nothing") }
                    question = (q.id, q.app?.id, passed)
                case .askToStop(let q):
                    stopQuestions += 1
                    check(question == nil && stopQuestion == nil, "two questions")
                    check(q.recording == recording, "a question about another recording")
                    check(numbers.insert(q.id.number).inserted, "a number twice")
                    stopQuestion = (q.id, q.countdown, passed)
                case .withdraw(let id):
                    if id == question?.id { question = nil } else if let open = stopQuestion, open.id == id {
                        ranOut = open.countdown.map { passed - open.since >= $0 - 1e-6 } ?? false
                        stopQuestion = nil
                    } else { check(false, "withdrew what is not open") }
                case .start(let id, _):
                    starts += 1
                    check(question == nil && stopQuestion == nil && recording == nil, "a start with something else open")
                    check(numbers.insert(id.number).inserted, "a number twice")
                    let always = users.keys.contains { watcher.settings.rules[$0] == .always && !over.contains($0) }
                    check(isYes || input == .startByHand || always, "a start without a yes")
                    recording = id
                    isByHand = input == .startByHand
                    // It may have pushed aside a question that nobody has answered, and that may come back.
                    if !isYes { askedEvents = [] }
                    // A yes may come just after the app let go.
                    members = Set(apps.filter { users[$0] != nil || !isGone($0) || $0 == askedApp })
                case .update(let id, _):
                    check(id == recording, "news about another recording")
                    // By its link the app belongs to a call that got a yes since.
                    refused = []
                case .stop(let id, let reason, let at):
                    stops[reason, default: 0] += 1
                    check(id == recording, "stopped another recording")
                    check(stopQuestion == nil, "a stop with a question left open")
                    check(at <= max(wall, christmasEve.addingTimeInterval(passed)), "a stop in the future")
                    switch reason {
                    case .owner: check(isStop || input == .stopByHand, "the owner did not stop it")
                    case .sleep: check(input == .willSleep || input == .didWake, "no sleep")
                    case .callEnded, .nextCall:
                        check(reason == .nextCall || !isByHand || ranOut, "what was started by hand ended without a question")
                        check(wasGone || members.contains(where: isGone), "stopped although nobody let go for long enough")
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
                check(question.map { passed - $0.since < watcher.settings.showQuestion + 1e-6 } ?? true, "a question stays open")
                check(stopQuestion.map { passed - $0.since < ($0.countdown ?? .infinity) + 1e-6 } ?? true, "the countdown ran out")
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
        let links = ["https://zoom.us/j/87636383039", "https://zoom.us/j/99999999999", "https://meet.google.com/abc-defg-hij", nil]
        var events = (0..<3).map { i in
            CalendarRulesTests.event("E\(i)", at: Double(dice.pick([-1, 0, 1, 1, 2, 3])), for: Double(dice.pick([1, 2, 3])), guests: 1, link: dice.pick(links))
        }
        line.send(.calendar(events))
        for _ in 0..<40 {
            // Ticks until something happens, a second apart.
            var gap = dice.pick([0, 0.2, 0.4, 1, 2, 3.5, 4.9, 5.1, 7, 14])
            while gap >= 1 { line.send(.tick, after: 1); gap -= 1 }
            switch Int.random(in: 0..<30, using: &dice) {
            case 0..<11:
                var users = line.users
                let app = dice.pick(line.apps)
                if users[app] == nil || dice.chance(0.1) { users[app] = dice.chance(0.6) } else { users[app] = nil }
                line.send(.micUsers(Set(users.map { MicUser(bundleID: $0.key, isPlaying: $0.value) })), after: gap)
            case 11..<17:
                if let open = line.question?.id { line.send(.answer(open, dice.pick([.yes, .yes, .yes, .notNow, .notNow, .neverForApp])), after: gap) }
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
            case 23, 24: line.send(.silence(me: dice.pick([0, 20, 70]), them: dice.pick([0, 20, 70])), after: gap)
            case 25:
                line.send(.willSleep, after: gap)
                line.send(.didWake, after: dice.pick([1, 30, 200]))
            case 26: line.send(.didWake, after: dice.pick([1, 30, 200]))
            case 27: line.send(.tick, after: dice.pick([-600, -20, -1, 20]))
            case 28:
                let id = dice.chance(0.5) ? line.recording : nil
                line.send(.recordingEnded(id ?? .init(number: Int.random(in: 100...200, using: &dice))), after: gap)
            default:
                var settings = line.watcher.settings
                settings.rules[dice.pick(line.apps)] = dice.pick([.ask, .always, .never])
                line.send(.settings(settings), after: gap)
            }
        }
        // Everybody goes home. No question may be left.
        line.send(.micUsers([]))
        line.send(.calendar([]))
        line.send(.silence(me: 0, them: 0))
        for _ in 0..<20 { line.send(.tick, after: 1) }
        line.check(line.question == nil, "a question is left")
        line.send(.stopByHand)
        line.check(line.watcher.state == .idle, "it does not come to rest")
        return line
    }

    @Test(arguments: 0..<4) func whateverHappensTheRulesHold(part: Int) {
        var asks = 0, starts = 0, stopQuestions = 0, stops: [CallWatcher.StopReason: Int] = [:]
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
            stops.merge(line.stops, uniquingKeysWith: +)
        }
        // The timelines are worth something only when all of it really happens in them.
        #expect(asks > 2 * count && starts > count && stopQuestions > count / 4, "\(asks) \(starts) \(stopQuestions)")
        for reason in [CallWatcher.StopReason.callEnded, .owner, .nextCall, .sleep] { #expect(stops[reason, default: 0] > count / 75, "\(stops)") }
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
