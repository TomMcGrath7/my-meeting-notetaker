import Foundation

/// Which event in the calendar a running call belongs to.
public enum EventMatcher {
    /// A call that runs now.
    public struct Call: Hashable, Sendable {
        public var app: KnownApp
        public var since: Date
        /// True when the call already ran when we began to look: it may be older than `since`.
        public var isOlder: Bool
        public init(app: KnownApp, since: Date, isOlder: Bool = false) {
            self.app = app
            self.since = since
            self.isOlder = isOlder
        }
    }

    /// Some join ten minutes before the start.
    static let early: TimeInterval = 15 * 60
    /// An event without a link says nothing about the app, so the call must begin close to it.
    static let late: TimeInterval = 15 * 60
    /// Who records by hand earlier than this is trying it out, or talks about something else.
    static let soon: TimeInterval = 2 * 60
    /// Many meetings run over.
    static let runsOver: TimeInterval = 15 * 60

    /// The event of this call. A link of the app's own service counts most, then a service the browser can
    /// hold, then an event with guests and no link; among equals the one whose start is nearest to that of the
    /// call. Nil when nothing fits, and when two fit equally well: no name is better than a wrong one.
    ///
    /// `others` are the calls that run at the same time: a Zoom event belongs to Zoom, not to the browser next to it.
    public static func event(for call: Call, others: [Call] = [], among events: [CalendarEvent]) -> CalendarEvent? {
        let near = events.filter {
            let end = CalendarRules.end(of: $0)
            // A call that began after the end of an event is another call, whatever its link says.
            return call.since >= $0.start.addingTimeInterval(-early) && call.since < (call.isOlder ? end.addingTimeInterval(runsOver) : end)
        }
        return best(CalendarRules.meetings(near).compactMap { event in
            let fit = fit(call.app, event, others: others.map(\.app))
            if fit == 0 || (fit == 1 && !call.isOlder && call.since > event.start.addingTimeInterval(late)) { return nil }
            return (event, fit, abs(call.since.timeIntervalSince(event.start)))
        })
    }

    /// The meeting that takes place now or in a moment, for a recording without a call, such as one in a room.
    public static func event(at now: Date, among events: [CalendarEvent]) -> CalendarEvent? {
        best(CalendarRules.meetings(events).compactMap {
            guard now >= $0.start.addingTimeInterval(-soon), now < CalendarRules.end(of: $0) else { return nil }
            return ($0, 1, abs(now.timeIntervalSince($0.start)))
        })
    }

    private static func best(_ fits: [(event: CalendarEvent, fit: Int, distance: TimeInterval)]) -> CalendarEvent? {
        let sorted = fits.sorted { ($1.fit, $0.distance) < ($0.fit, $1.distance) }
        guard let first = sorted.first else { return nil }
        if sorted.count > 1, sorted[1].fit == first.fit, sorted[1].distance - first.distance < 60 { return nil }
        return first.event
    }

    /// 3: the link belongs to this app, or to a service that only lives in browsers. 2: a browser, and a service
    /// that has an app as well. 1: nothing speaks against it. 0: another call.
    static func fit(_ app: KnownApp, _ event: CalendarEvent, others: [KnownApp] = []) -> Int {
        if app.kind == .never { return 0 }
        guard let service = event.joinLink.flatMap({ JoinLink($0)?.service }) else {
            // Hardly anybody plans a WhatsApp call in the calendar without saying so.
            return app.kind == .messenger ? 0 : 1
        }
        if app.service == service { return 3 }
        switch app.kind {
        case .browser:
            if !service.worksInBrowser || others.contains(where: { $0.service == service }) { return 0 }
            return service.onlyInBrowser ? 3 : 2
        // It may be a browser we do not know.
        case .unknown: return service.worksInBrowser ? 1 : 0
        case .call, .messenger, .never: return 0
        }
    }
}
