import Foundation
import MeetingKit
#if os(macOS)
import EventKit

/// The calendars of this Mac: everything that is set up in System Settings > Internet Accounts.
///
/// Safe to share between threads: it only holds a function and a list of listeners behind a lock, and the
/// event store is used on one queue.
public final class MacCalendar: CalendarSource, @unchecked Sendable {
    /// Finds the link to join a call in an event's url, place and notes. All three are written by strangers.
    public typealias FindLink = @Sendable (_ url: URL?, _ place: String?, _ notes: String?) -> URL?

    /// One for the app's whole life: making one is slow, and it must be alive to hear of changes.
    private static let store = EKEventStore()
    private static let queue = DispatchQueue(label: "meetingkit.calendar", qos: .userInitiated)
    /// The owner said yes to our own question; see `Permission.state` for why this is remembered.
    static let wasAllowed = Locked(false)

    private let findLink: FindLink
    private let changed = Broadcast<Void>(keeping: 0)
    private var observer: NSObjectProtocol?

    /// `findLink`: the core's search for a join link. Without it no event has one.
    public init(findLink: @escaping FindLink = { _, _, _ in nil }) {
        self.findLink = findLink
        let changed = changed
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: nil) { _ in
            changed.send(())
        }
        // Without a store EventKit tells of no change, and the first question may come long after the first listener.
        Self.queue.async { _ = Self.store }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Fires at any change in any calendar, often several times in a row while an account is synchronised,
    /// and when the permission is given.
    public var changes: AsyncStream<Void> { changed.listen() }

    /// Throws a sentence for the owner when the calendar may not be read. Never asks for the permission by
    /// itself; that is `Permission.calendar.request()`.
    public func events(from: Date, to: Date) async throws -> [CalendarEvent] {
        guard Permission.calendar.state == .granted else {
            throw FileProblem(sentence: "The calendar cannot be read. " + Permission.calendar.howToAllow)
        }
        guard from < to else { return [] }
        let findLink = findLink
        return await withCheckedContinuation { answer in
            // EventKit answers while we wait, which can take long with many calendars.
            Self.queue.async {
                let range = Self.store.predicateForEvents(withStart: from, end: to, calendars: nil)
                let found = Self.store.events(matching: range).compactMap { convert($0, findLink) }
                answer.resume(returning: oneOfEach(found))
            }
        }
    }

    static func askForAccess() async -> Bool {
        let allowed = (try? await store.requestFullAccessToEvents()) ?? false
        if allowed { wasAllowed.use { $0 = true } }
        return allowed
    }
}

/// Nil for an entry without a time, which EventKit's own types allow.
private func convert(_ event: EKEvent, _ findLink: MacCalendar.FindLink) -> FoundEvent? {
    guard let start = event.startDate, let end = event.endDate else { return nil }
    let everybody = event.attendees ?? []
    var guests = everybody
        .filter { !$0.isCurrentUser && $0.participantType != .room && $0.participantType != .resource }
        .map { guest(name: $0.name, address: $0.url) }
    // Some calendars do not list the one who invited among the guests.
    if let host = event.organizer, !host.isCurrentUser { guests.append(guest(name: host.name, address: host.url)) }
    let repeats = event.hasRecurrenceRules || event.isDetached
    let found = CalendarEvent(
        id: occurrenceID(event.calendarItemExternalIdentifier ?? event.calendarItemIdentifier,
                         occurrence: repeats ? (event.occurrenceDate ?? start) : nil),
        title: event.title ?? "",
        start: start, end: end, isAllDay: event.isAllDay,
        isDeclined: event.status == .canceled
            || everybody.contains { $0.isCurrentUser && $0.participantStatus == .declined },
        guests: withoutDoubles(guests.compactMap { $0 }),
        joinLink: findLink(event.url, event.location, event.notes),
        calendarName: event.calendar?.title)
    return FoundEvent(event: found, invitesOwner: everybody.contains { $0.isCurrentUser })
}
#endif

// MARK: - Small rules, free of EventKit

/// All weeks of a weekly meeting share one id, so the day it was planned for is added. That day stays the
/// same when this one meeting is moved, so a moved meeting is still known as the same.
func occurrenceID(_ id: String, occurrence: Date?) -> String {
    guard let occurrence else { return id }
    return "\(id)@\(Int(occurrence.timeIntervalSince1970))"
}

/// Nil when neither a name nor an address is known.
func guest(name: String?, address: URL) -> Person? {
    let email = mailAddress(address)
    let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if name.isEmpty { return email.map { Person(name: $0, email: $0) } }
    return Person(name: name, email: email)
}

/// "anna@example.com" from "mailto:anna@example.com". Other addresses are of no use to a reader: iCloud, for
/// one, gives a path on its server for the owner of a calendar.
func mailAddress(_ url: URL) -> String? {
    guard url.scheme?.lowercased() == "mailto" else { return nil }
    let text = url.absoluteString.dropFirst("mailto:".count).prefix { $0 != "?" }
    let address = String(text).removingPercentEncoding ?? String(text)
    return address.contains("@") ? address : nil
}

func withoutDoubles(_ people: [Person]) -> [Person] {
    var seen = Set<String>()
    return people.filter { seen.insert(($0.email ?? $0.name).lowercased()).inserted }
}

struct FoundEvent {
    var event: CalendarEvent
    /// The owner is among the guests of this copy, so it knows whether he said no.
    var invitesOwner: Bool
}

/// The same event can be there more than once, under one id: in a calendar that a colleague shares and also as
/// an invitation, or in two accounts. The copy that invites the owner counts, and of two such the accepted one.
func oneOfEach(_ found: [FoundEvent]) -> [CalendarEvent] {
    func weight(_ one: FoundEvent) -> Int { (one.invitesOwner ? 2 : 0) + (one.event.isDeclined ? 0 : 1) }
    var best: [String: FoundEvent] = [:]
    for one in found {
        if let other = best[one.event.id], weight(other) >= weight(one) { continue }
        best[one.event.id] = one
    }
    var seen = Set<String>()
    return found.compactMap { seen.insert($0.event.id).inserted ? best[$0.event.id]?.event : nil }
}
