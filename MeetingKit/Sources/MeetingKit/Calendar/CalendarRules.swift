import Foundation

/// Which entries of a calendar are worth asking about.
public enum CalendarRules {
    /// A call or a meeting with somebody: a link to join, or guests. Not a whole day, not declined or
    /// cancelled, and not a note to oneself such as "Lunch" or "Focus time".
    public static func isMeeting(_ event: CalendarEvent) -> Bool {
        guard !event.isAllDay, !event.isDeclined else { return false }
        if event.joinLink != nil { return true }
        // Guests for a day and longer make a conference or a holiday, not a meeting.
        return !event.guests.isEmpty && event.end.timeIntervalSince(event.start) < 86_400
    }

    /// The meetings among these events, each once, in the order in which to ask about them: by start; of
    /// two at the same time first the one with a link to join, then the shorter one. A meeting that is declined
    /// or cancelled in one calendar is so in all of them: a shared calendar may hold a copy that does not know.
    public static func meetings(_ events: [CalendarEvent]) -> [CalendarEvent] {
        var kept: [CalendarEvent] = []
        var atMinute: [Int: [Int]] = [:]
        for event in events where isMeeting(event) || (event.isDeclined && !event.isAllDay) {
            let minute = Int(clamped: event.start.timeIntervalSince1970 / 60)
            // Copies a few seconds apart may lie on both sides of a full minute.
            let near = (minute - 1...minute + 1).flatMap { atMinute[$0] ?? [] }
            if let same = near.first(where: { isSame(kept[$0], event) }) {
                kept[same] = merged(kept[same], event)
            } else {
                atMinute[minute, default: []].append(kept.count)
                kept.append(event)
            }
        }
        return kept.filter { !$0.isDeclined }.sorted { a, b in
            if a.start != b.start { return a.start < b.start }
            if (a.joinLink == nil) != (b.joinLink == nil) { return a.joinLink != nil }
            return (a.end, a.id) < (b.end, b.id)
        }
    }

    /// The same meeting seen in two calendars: the same time, and the same link or the same title.
    public static func isSame(_ a: CalendarEvent, _ b: CalendarEvent) -> Bool {
        guard abs(a.start.timeIntervalSince(b.start)) < 60 else { return false }
        // Two links to different rooms are two meetings, also when both are called "Catch up".
        if let one = a.joinLink.map(room), let other = b.joinLink.map(room) { return one == other }
        let title = plain(a.title)
        return !title.isEmpty && title == plain(b.title)
    }

    /// When the event is over. One without a length is taken to last half an hour.
    static func end(of event: CalendarEvent) -> Date {
        event.end > event.start ? event.end : event.start.addingTimeInterval(30 * 60)
    }

    /// The copy that knows more, and what only the other one knows. Does not depend on the order.
    static func merged(_ a: CalendarEvent, _ b: CalendarEvent) -> CalendarEvent {
        func worth(_ e: CalendarEvent) -> (Int, Int) { (e.joinLink == nil ? 0 : 1, e.guests.count) }
        let aFirst = worth(a) == worth(b) ? a.id <= b.id : worth(a) > worth(b)
        var best = aFirst ? a : b
        if best.guests.isEmpty { best.guests = (aFirst ? b : a).guests }
        best.isDeclined = a.isDeclined || b.isDeclined
        return best
    }

    private static func room(_ url: URL) -> String {
        JoinLink(url).map { "\($0.service.name) \($0.room)" } ?? url.absoluteString
    }

    private static func plain(_ title: String) -> String {
        title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension Int {
    /// A number from outside may be too large for an Int, which would otherwise end the program.
    init(clamped value: Double) { self = value.isNaN ? 0 : Int(Swift.max(-1e15, Swift.min(1e15, value))) }
}
