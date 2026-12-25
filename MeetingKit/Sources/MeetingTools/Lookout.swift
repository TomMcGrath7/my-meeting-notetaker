import Foundation
import MeetingKit

/// Tells in sentences what `CallWatcher` is given and what it makes of it: the same rules as in the app, but nothing
/// is recorded. For finding out why a call was not noticed.
struct Lookout {
    private var watcher: CallWatcher
    private let clock: Clockwork
    private var users: Set<MicUser>?
    private var events: [CalendarEvent]?

    init(_ settings: CallWatcher.Settings, clock: Clockwork) {
        watcher = CallWatcher(settings: settings)
        self.clock = clock
    }

    /// What is to be told about this, as lines without a time.
    mutating func take(_ input: CallWatcher.Input, at time: Date) -> [String] {
        var lines: [String] = []
        switch input {
        case .micUsers(let now): lines = compare(now)
        case .calendar(let all): lines = compare(all, time)
        case .callEnded(let id): lines = ["\(Self.name(KnownApps.find(id))) says that its call is over."]
        default: break
        }
        var actions = watcher.handle(input, at: time)
        while !actions.isEmpty {
            let action = actions.removeFirst()
            lines.append(say(action))
            // As if the recording had begun at once.
            if case .start(let id, _) = action { actions += watcher.handle(.recordingStarted(id), at: time) }
        }
        return lines
    }

    // MARK: the microphone

    private mutating func compare(_ now: Set<MicUser>) -> [String] {
        let before = users ?? []
        defer { users = now }
        if now.isEmpty, users == nil { return ["Nobody uses the microphone."] }
        func ordered(_ some: Set<MicUser>) -> [MicUser] { some.sorted { $0.bundleID < $1.bundleID } }
        var lines: [String] = []
        for user in ordered(before) where !now.contains(where: { $0.bundleID == user.bundleID }) {
            lines.append("\(Self.name(user)) let go of the microphone.")
        }
        for user in ordered(now) {
            let known = before.first { $0.bundleID == user.bundleID }
            if known == nil {
                lines.append("\(Self.name(user)) uses the microphone\(user.isPlaying ? " and plays sound" : ""). \(verdict(KnownApps.find(user)))")
            } else if let known, known.isPlaying != user.isPlaying {
                lines.append("\(Self.name(user)) \(user.isPlaying ? "now plays sound too" : "plays no sound any more").")
            }
        }
        return lines
    }

    /// What kind of program it is taken for, and what follows from that.
    private func verdict(_ app: KnownApp) -> String {
        let s = watcher.settings
        let kind: String, wait: String
        switch app.kind {
        case .call: (kind, wait) = ("An app for calls", "\(Int(s.holdCallApp)) seconds")
        case .messenger:
            (kind, wait) = ("A messenger", "\(Int(s.holdMessenger)) seconds, or \(Int(s.holdCallApp)) seconds with sound")
        case .browser: (kind, wait) = ("A browser", "\(Int(s.holdOther)) seconds")
        case .unknown: (kind, wait) = ("Not a program I know", "\(Int(s.holdOther)) seconds")
        case .never: (kind, wait) = ("It listens, but never to a call", "\(Int(s.holdOther)) seconds")
        }
        // Somebody may have written down the id of a helper: the watcher looks at it the same way.
        let rules = s.rules.filter { KnownApps.find($0.key).id == app.id }.map(\.value)
        let same: CallWatcher.Rule? = rules.contains(.never) ? .never : rules.contains(.ask) ? .ask : rules.first
        switch s.rules[app.id] ?? same {
        case .never?: return "\(kind). Your settings say never, so nothing happens."
        case .always?: return "\(kind). Your settings say always, so it is recorded after \(wait)."
        case .ask?: return "\(kind). You are asked after \(wait)."
        case nil: return app.kind == .never ? "\(kind), so nothing happens." : "\(kind). You are asked after \(wait)."
        }
    }

    private static func name(_ user: MicUser) -> String {
        let app = KnownApps.find(user)
        return app.id == user.bundleID ? name(app) : "\(name(app)), as \(SafeText.line(user.bundleID)),"
    }

    /// With its id, which is what the settings want.
    private static func name(_ app: KnownApp) -> String {
        app.name == app.id ? SafeText.line(app.id) : "\(SafeText.line(app.name)) (\(SafeText.line(app.id)))"
    }

    // MARK: the calendar

    private mutating func compare(_ all: [CalendarEvent], _ time: Date) -> [String] {
        guard all != events else { return [] }
        events = all
        let meetings = CalendarRules.meetings(all), others = all.filter { !CalendarRules.isMeeting($0) }
        var lines = [meetings.isEmpty ? "The calendar has no meeting around now." : "The calendar has \(several(meetings.count, "meeting")) around now:"]
        for m in meetings {
            let service = m.joinLink.flatMap { JoinLink($0) }?.service.name
            let ask = m.start.addingTimeInterval(-watcher.settings.askBefore)
            let link = service.map { "a link to \($0)" } ?? (m.joinLink == nil ? "no link" : "a link")
            let when = ask > time ? " You are asked at \(clock.second(ask))." : ""
            lines.append("  \(clock.show(m.start)) \"\(SafeText.line(m.title))\": \(link), \(several(m.guests.count, "guest")).\(when)")
        }
        for e in others {
            let why = e.isAllDay ? "a whole day" : e.isDeclined ? "declined or cancelled" : "no link and no guests"
            lines.append("  \(clock.show(e.start)) \"\(SafeText.line(e.title))\" is not asked about: \(why).")
        }
        return lines
    }

    // MARK: what would be done

    private func say(_ action: CallWatcher.Action) -> String {
        switch action {
        case .ask(let q):
            return "WOULD ASK: Take notes of \(Self.about(q.context))? The question stays for \(Int(q.showFor / 60)) minutes."
        case .askToStop(let q):
            let why: String
            switch q.cause {
            case .microphoneFree: why = "the app let go of the microphone"
            case .nextCall: why = "the next meeting in the calendar seems to have begun"
            case .silence: why = "nothing was heard for a long time"
            case .eventOver: why = "the meeting should be over, and it is quiet"
            }
            return "WOULD ASK: Is the call over? Because \(why)." + (q.countdown.map { " Without an answer the recording ends after \(Int($0)) seconds." } ?? "")
        case .withdraw: return "The question goes away: nobody answered it in time, or it is no longer true."
        case .start(_, let context): return "WOULD RECORD \(Self.about(context)) without a question."
        case .update(_, let context): return "The recording turns out to be about \(Self.about(context))."
        case .stop(_, let reason, _):
            let why: String
            switch reason {
            case .callEnded: why = "the call is over"
            case .owner: why = "you said so"
            case .nextCall: why = "the next call has begun"
            case .sleep: why = "the Mac goes to sleep"
            }
            return "WOULD STOP the recording: \(why)."
        case .saveRule(let app, let rule): return "WOULD SAVE the rule \"\(rule.rawValue)\" for \(SafeText.line(app))."
        }
    }

    private static func about(_ context: CallContext) -> String {
        "\"\(SafeText.line(context.suggestedTitle))\"" + (context.app.map { " in \(SafeText.line($0))" } ?? "")
    }
}
