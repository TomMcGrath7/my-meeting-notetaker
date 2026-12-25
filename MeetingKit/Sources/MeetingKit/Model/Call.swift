import Foundation

/// One program that is using the microphone right now.
public struct MicUser: Hashable, Codable, Sendable {
    /// The app's bundle id, or the path of a program without one.
    public var bundleID: String
    public var name: String?
    /// True while the program also plays sound. A messenger that records a voice message does not; one
    /// in a call does.
    public var isPlaying: Bool
    public init(bundleID: String, name: String? = nil, isPlaying: Bool = false) {
        self.bundleID = bundleID
        self.name = name
        self.isPlaying = isPlaying
    }
}

/// Which programs use the microphone: Core Audio on the Mac, a script in a test.
public protocol MicUseSource: Sendable {
    /// The whole set, once at the start and again at every change. Never holds this app itself.
    var users: AsyncStream<Set<MicUser>> { get }
}

/// An entry in the calendar, already freed of the calendar's own oddities.
public struct CalendarEvent: Hashable, Codable, Sendable, Identifiable {
    /// Unique per occurrence: a weekly meeting has another id every week.
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    /// True when the owner said no, or the event was cancelled.
    public var isDeclined: Bool
    /// The guests, without the owner.
    public var guests: [Person]
    /// The link to join the call, when one was found in the event.
    public var joinLink: URL?
    public var calendarName: String?

    public init(id: String, title: String, start: Date, end: Date, isAllDay: Bool = false,
                isDeclined: Bool = false, guests: [Person] = [], joinLink: URL? = nil,
                calendarName: String? = nil) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.isDeclined = isDeclined
        self.guests = guests
        self.joinLink = joinLink
        self.calendarName = calendarName
    }
}

/// Where calendar entries come from: EventKit on the Mac, .ics files anywhere.
public protocol CalendarSource: Sendable {
    func events(from: Date, to: Date) async throws -> [CalendarEvent]
    /// Fires when something changed and `events` should be asked again.
    var changes: AsyncStream<Void> { get }
}

/// What is known about a call when the owner is asked about it or a recording starts.
public struct CallContext: Hashable, Codable, Sendable {
    /// "Zoom", "Google Meet", "WhatsApp"; nil when only the calendar speaks for it.
    public var app: String?
    public var event: CalendarEvent?
    public init(app: String? = nil, event: CalendarEvent? = nil) {
        self.app = app
        self.event = event
    }

    /// What to call the meeting: the calendar's title, else the app and the word call.
    public var suggestedTitle: String {
        if let title = event?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        if let app = app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty { return "\(app) call" }
        return "Meeting"
    }
}
