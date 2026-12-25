import Foundation
import MeetingKit
import Testing
@testable import MeetingMac

@Suite struct CalendarRulesTests {
    private func event(_ id: String, _ title: String, declined: Bool = false, invited: Bool) -> FoundEvent {
        let start = Date(timeIntervalSince1970: 0)
        let event = CalendarEvent(id: id, title: title, start: start, end: start, isDeclined: declined)
        return FoundEvent(event: event, invitesOwner: invited)
    }

    /// In a colleague's shared calendar and as an invitation: the same id twice.
    @Test func anEventIsThereOnceAndTheInvitationCounts() {
        let found = [event("a", "shared", invited: false), event("b", "other", invited: false),
                     event("a", "invitation", declined: true, invited: true)]
        let events = oneOfEach(found)
        #expect(events.map(\.title) == ["invitation", "other"] && events.first?.isDeclined == true)
        #expect(oneOfEach(found.reversed()).map(\.title) == ["invitation", "other"])
    }

    @Test func ofTwoInvitationsTheAcceptedOneCounts() {
        let found = [event("a", "work", declined: true, invited: true), event("a", "private", invited: true)]
        #expect(oneOfEach(found).map(\.title) == ["private"])
    }

    @Test func everyWeekHasItsOwnID() {
        #expect(occurrenceID("e", occurrence: nil) == "e")
        #expect(occurrenceID("e", occurrence: Date(timeIntervalSince1970: 60)) == "e@60")
    }

    @Test func addressesOfGuests() throws {
        #expect(mailAddress(try #require(URL(string: "mailto:anna%2Bx@example.com?subject=a"))) == "anna+x@example.com")
        #expect(mailAddress(try #require(URL(string: "/aOTg/principal/"))) == nil)
        let mail = try #require(URL(string: "mailto:a@example.com")), other = try #require(URL(string: "x:y"))
        #expect(guest(name: nil, address: mail) == Person(name: "a@example.com", email: "a@example.com"))
        #expect(guest(name: " ", address: other) == nil)
        #expect(guest(name: "Anna ", address: other) == Person(name: "Anna"))
        let twice = [Person(name: "A", email: "a@example.com"), Person(name: "B", email: "A@example.com")]
        #expect(withoutDoubles(twice).count == 1)
    }
}

@Suite struct PermissionRulesTests {
    /// A build without a fixed certificate loses the permission without a word, see Signing.md.
    @Test func proofIsGoodForAMonthAndForOneBuild() {
        let now = Date(timeIntervalSince1970: 10_000_000), day = 86_400.0
        #expect(Permission.isFresh(heard: now, built: now - day, now: now))
        #expect(Permission.isFresh(heard: now - day, built: nil, now: now))
        #expect(!Permission.isFresh(heard: now - 2 * day, built: now - day, now: now))
        #expect(!Permission.isFresh(heard: now - 31 * day, built: nil, now: now))
        #expect(!Permission.isFresh(heard: now + 60, built: nil, now: now))
        #expect(!Permission.isFresh(heard: nil, built: nil, now: now))
    }

    @Test func errorNumbersAreShownTheWayPeopleSearchForThem() {
        #expect(errorCode(0x216f626a) == "error '!obj'" && errorCode(-50) == "error -50")
    }
}
