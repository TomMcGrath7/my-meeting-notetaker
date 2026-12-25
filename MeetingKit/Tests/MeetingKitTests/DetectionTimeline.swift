import Foundation
import Testing
@testable import MeetingKit

/// A small language for what happens to a `CallWatcher`: one thing a line, each with its time.
///
///     0s zoom on
///     3s expect ask Zoom
///     5s yes
///     5s expect start Zoom
///
/// 0s is 14:00. Between the lines a tick comes every second. Every action must be expected, at its second and
/// in its order. "Really started" follows each start by itself.
struct Timeline {
    static let apps = ["zoom": "us.zoom.xos", "teams": "com.microsoft.teams2", "chrome": "com.google.Chrome.helper", "safari": "com.apple.Safari", "facetime": "com.apple.FaceTime",
                       "whatsapp": "net.whatsapp.WhatsApp", "siri": "com.apple.Siri", "other": "org.example.Other"]

    var watcher: CallWatcher
    var events: [CalendarEvent]
    /// The apps on the microphone, and whether they play sound.
    var users: [String: Bool] = [:]
    var questions: [CallWatcher.QuestionID] = [], stopQuestions: [CallWatcher.QuestionID] = [], recordings: [CallWatcher.RecordingID] = []
    var got: [String] = [], want: [String] = []
    // All in thousandths of a second.
    var now: Int?
    var nextTick = 0, clock = 0
    var isTicking = true

    init(_ events: [CalendarEvent] = [], settings: CallWatcher.Settings = .init()) {
        watcher = CallWatcher(settings: settings)
        self.events = events
    }

    mutating func play(_ script: String) {
        for line in script.split(separator: "\n") {
            let words = line.split(separator: "#", omittingEmptySubsequences: false)[0].split(separator: " ").map(String.init)
            guard let first = words.first else { continue }
            guard let time = Self.time(first), time >= now ?? time else { fatalError("no time, or one that is past: \(line)") }
            if now == nil { nextTick = time }
            pass(until: time)
            let rest = Array(words.dropFirst())
            if rest.first == "expect" {
                want.append(([Self.show(time)] + rest.dropFirst().map { word in Self.time(word).map(Self.show) ?? word }).joined(separator: " "))
            } else { obey(rest, line) }
        }
    }

    private mutating func pass(until time: Int) {
        while nextTick <= time {
            now = nextTick
            if isTicking { send(.tick) }
            nextTick += 1000
        }
        now = time
    }

    private mutating func obey(_ words: [String], _ line: Substring) {
        switch (words.first ?? "", words.dropFirst().joined(separator: " ")) {
        case ("wait", _): break
        case ("yes", ""): questions.last.map { send(.answer($0, .yes)) }
        case ("yes", "to the first"): questions.first.map { send(.answer($0, .yes)) }
        case ("not", "now"): questions.last.map { send(.answer($0, .notNow)) }
        case ("never", ""): questions.last.map { send(.answer($0, .neverForApp)) }
        case ("it", "is over"): stopQuestions.last.map { send(.answerStop($0, stop: true)) }
        case ("go", "on"): stopQuestions.last.map { send(.answerStop($0, stop: false)) }
        case ("press", "record"): send(.startByHand)
        case ("press", "stop"): send(.stopByHand)
        case ("recording", "failed"): recordings.last.map { send(.recordingFailed($0)) }
        case ("recording", "broke off"): recordings.last.map { send(.recordingEnded($0)) }
        case ("recording", "one broke off"): recordings.first.map { send(.recordingEnded($0)) }
        case ("quiet", let sides):
            let times = sides.split(separator: " ").compactMap { Self.time(String($0)) }.map { Double($0) / 1000 }
            send(.silence(me: times[0], them: times.last ?? 0))
        case ("sleep", ""): isTicking = false; send(.willSleep)
        case ("doze", ""): isTicking = false
        // Ticks come again, but nobody has said yet that the Mac is awake.
        case ("stir", ""): isTicking = true; send(.tick)
        case ("wake", ""): isTicking = true; send(.didWake)
        case ("clock", let by): clock += Self.time(by) ?? 0
        case ("calendar", let titles): send(.calendar(events.filter { titles.split(separator: " ").contains($0.title[...]) }))
        case ("move", let what):
            let words = what.split(separator: " ").map(String.init), by = Double(Self.time(words[1]) ?? 0) / 1000
            for i in events.indices where events[i].title == words[0] {
                events[i].start += by
                events[i].end += by
            }
            send(.calendar(events))
        case (let app, let does) where Self.apps[app] != nil:
            switch does {
            case "on": users[app] = false
            case "plays": users[app] = true
            case "off": users[app] = nil
            case "ended": return send(.callEnded(bundleID: Self.apps[app]!))
            default: fatalError("what does it do? \(line)")
            }
            send(.micUsers(Set(users.map { MicUser(bundleID: Self.apps[$0.key]!, isPlaying: $0.value) })))
        default: fatalError("not a word of this language: \(line)")
        }
    }

    mutating func send(_ input: CallWatcher.Input) {
        let actions = watcher.handle(input, at: christmasEve.addingTimeInterval(Double(now! + clock) / 1000))
        for action in actions {
            got.append(Self.show(now!) + " " + text(action))
            if case .start(let id, _) = action { send(.recordingStarted(id)) }
        }
    }

    private mutating func text(_ action: CallWatcher.Action) -> String {
        func name(_ c: CallContext) -> String { [c.app, c.event?.title].compactMap { $0 }.joined(separator: " / ") }
        switch action {
        case .ask(let q): questions.append(q.id); return "ask " + name(q.context)
        case .askToStop(let q):
            stopQuestions.append(q.id)
            return "ask to stop: \(q.cause)" + (q.countdown.map { " " + Self.show(Int($0 * 1000)) } ?? "")
        case .withdraw(let id): return stopQuestions.contains(id) ? "withdraw stop" : "withdraw"
        case .start(let id, let c): recordings.append(id); return ("start " + name(c)).trimmingCharacters(in: .whitespaces)
        case .update(_, let c): return "update " + name(c)
        case .stop(_, let reason, let at): return "stop \(reason) " + Self.show(Int((at.timeIntervalSince(christmasEve) * 1000).rounded()) - clock)
        case .saveRule(let app, let rule): return "save \(app) \(rule)"
        }
    }

    /// `1m30s` and `-2m`, in thousandths of a second.
    static func time(_ word: String) -> Int? {
        var rest = word.drop { $0 == "-" }, total = 0.0
        guard !rest.isEmpty else { return nil }
        while !rest.isEmpty {
            guard let unit = rest.firstIndex(where: \.isLetter), let number = Double(rest[..<unit]),
                  let scale = ["h": 3600.0, "m": 60, "s": 1][rest[unit]] else { return nil }
            total += number * scale
            rest = rest[rest.index(after: unit)...]
        }
        return Int((total * (word.hasPrefix("-") ? -1000 : 1000)).rounded())
    }

    static func show(_ time: Int) -> String {
        let seconds = Double(abs(time) % 60_000) / 1000, minutes = abs(time) / 60_000
        let s = seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
        return (time < 0 ? "-" : "") + (minutes > 0 ? "\(minutes)m" : "") + (seconds > 0 || minutes == 0 ? "\(s)s" : "")
    }
}

/// Plays a script and compares every action with what it expects.
@discardableResult
func play(_ script: String, sourceLocation: SourceLocation = #_sourceLocation) -> CallWatcher { play([], script, sourceLocation: sourceLocation) }

@discardableResult
func play(_ events: [CalendarEvent] = [], rules: [String: CallWatcher.Rule] = [:], _ script: String, sourceLocation: SourceLocation = #_sourceLocation) -> CallWatcher {
    var settings = CallWatcher.Settings()
    settings.rules = rules
    var line = Timeline(events, settings: settings)
    line.play(script)
    #expect(line.got == line.want, "\ngot\n  \(line.got.joined(separator: "\n  "))\nexpected\n  \(line.want.joined(separator: "\n  "))", sourceLocation: sourceLocation)
    return line.watcher
}
