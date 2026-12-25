import Foundation
import Testing
@testable import MeetingKit

@Suite struct CalendarLinkTests {
    /// Address, service, room. All invented.
    static let calls: [(String, CallService, String)] = [
        ("https://zoom.us/j/87636383039?pwd=abc.1", .zoom, "87636383039"),
        ("https://us02web.zoom.us/j/87636383039", .zoom, "87636383039"),
        ("https://example-inc.zoom.us/my/anna.example", .zoom, "anna.example"),
        ("https://us02web.zoom.us/w/87636383039?tk=x", .zoom, "87636383039"),
        ("https://agency.zoomgov.com/j/1601234567", .zoom, "1601234567"),
        ("https://app.zoom.us/wc/join/87636383039", .zoom, "87636383039"),
        ("https://zoom.us/wc/87636383039/start", .zoom, "87636383039"),
        ("https://meet.google.com/abc-defg-hij", .googleMeet, "abc-defg-hij"),
        ("https://meet.google.com/ABC-defg-hij?authuser=1&hs=122", .googleMeet, "abc-defg-hij"),
        ("https://meet.google.com/lookup/exampleroom", .googleMeet, "exampleroom"),
        ("https://teams.microsoft.com/l/meetup-join/19%3ameeting_AbC%40thread.v2/0?context=%7b%22Tid%22%3a%22x%22%7d", .teams, "19:meeting_abc@thread.v2"),
        ("https://teams.microsoft.com/meet/2345678901234?p=xYz", .teams, "2345678901234"),
        ("https://teams.live.com/meet/9361234567890?p=x", .teams, "9361234567890"),
        ("https://gov.teams.microsoft.us/l/meetup-join/19%3ameeting_x%40thread.v2/0", .teams, "19:meeting_x@thread.v2"),
        ("https://teams.microsoft.com/_#/l/meetup-join/19:meeting_x@thread.v2/0?context=y", .teams, "19:meeting_x@thread.v2"),
        ("https://teams.microsoft.com/dl/launcher/launcher.html?url=%2F_%23%2Fl%2Fmeetup-join%2F19%3Ameeting_x%40thread.v2%2F0&type=meetup-join", .teams, "19:meeting_x@thread.v2"),
        ("https://example.webex.com/meet/anna.example", .webex, "anna.example"),
        ("https://example.webex.com/example/j.php?MTID=m1234abcd", .webex, "m1234abcd"),
        ("https://example.webex.com/wbxmjs/joinservice/sites/example/meeting/download/1234abcd", .webex, "1234abcd"),
        ("https://whereby.com/anna-example", .whereby, "whereby.com/anna-example"),
        ("https://www.whereby.com/anna-example", .whereby, "whereby.com/anna-example"),
        ("https://example.whereby.com/team", .whereby, "example.whereby.com/team"),
        ("https://meet.jit.si/ExampleStandup", .jitsi, "meet.jit.si/examplestandup"),
        ("https://meet.jit.si/Büro", .jitsi, "meet.jit.si/büro"),
        ("https://8x8.vc/example/standup", .jitsi, "8x8.vc/example/standup"),
        ("https://jitsi.example.org/standup", .jitsi, "jitsi.example.org/standup"),
        ("https://global.gotomeeting.com/join/123456789", .goTo, "123456789"),
        ("https://meet.goto.com/123456789", .goTo, "123456789"),
        ("https://www.gotomeet.me/annaexample", .goTo, "annaexample"),
        ("https://app.slack.com/huddle/T0123/C0456", .slack, "t0123/c0456"),
        ("https://call.whatsapp.com/video/AbCdEf123", .whatsApp, "AbCdEf123"),
        ("https://facetime.apple.com/join#v=1&p=abc&k=def", .faceTime, "v=1&p=abc&k=def"),
        ("https://signal.link/call/#key=abcd-efgh", .signal, "key=abcd-efgh"),
        ("http://zoom.us/j/87636383039", .zoom, "87636383039"),
    ]

    @Test(arguments: calls) func aLinkThatOpensACallIsKnown(address: String, service: CallService, room: String) throws {
        let link = try #require(JoinLink(address: address))
        #expect(link.service == service)
        #expect(link.room == room)
        #expect(link.url.scheme == "https")
        // The same link is found in a sentence, in HTML, and when it is typed without https://.
        #expect(JoinLink.find(notes: "Join here (\(address)), see you.")?.room == room)
        let html = address.replacingOccurrences(of: "&", with: "&amp;")
        #expect(JoinLink.find(notes: "<p><a href=\"\(html)\">Join</a></p>")?.url == link.url)
        #expect(JoinLink.find(location: "Link:" + address.replacingOccurrences(of: "https://", with: ""))?.room == room)
    }

    @Test func aLetterBeyondASCIIBelongsToTheRoom() {
        #expect(JoinLink.find(notes: "Raum: https://meet.jit.si/Büro")?.url.absoluteString == "https://meet.jit.si/B%C3%BCro")
        #expect(JoinLink.find(notes: "https://zoom.us/my/müller")?.room == "müller")
        #expect(JoinLink.find(notes: "https://meet.jit.si/Büro")?.room != JoinLink.find(notes: "https://meet.jit.si/Bäckerei")?.room)
        // The quotation marks, dashes and blanks of other languages end it, and so does a text without blanks.
        for text in ["„https://zoom.us/j/87636383039“", "https://zoom.us/j/87636383039–14:00", "https://zoom.us/j/87636383039\u{A0}PIN", "参加：https://zoom.us/j/87636383039に"] {
            #expect(JoinLink.find(notes: text)?.room == "87636383039", "\(text)")
        }
    }

    @Test(arguments: [
        "https://support.zoom.us/hc/en-us/articles/201362193", "https://us02web.zoom.us/u/kdExample", "https://zoom.us/zoomconference?m=abc",
        "https://zoom.us/meeting/register/tJexample", "https://zoom.us/download", "https://zoom.us/j/",
        "https://meet.google.com/", "https://meet.google.com/new", "https://meet.google.com/landing", "https://tel.meet/abc-defg-hij?pin=123",
        "https://support.google.com/a/users/answer/9282720", "https://dialin.teams.microsoft.com/1234?id=5", "https://aka.ms/JoinTeamsMeeting",
        "https://teams.microsoft.com/meetingOptions/?organizerId=1", "https://teams.microsoft.com/l/channel/19%3aabc%40thread.tacv2/General",
        "https://help.webex.com/meet/article", "https://example.webex.com/example/globalcallin.php?MTID=m12", "https://example.webex.com/example/j.php?RGID=r12",
        "https://whereby.com/information/faq", "https://whereby.com/pricing", "https://help.whereby.com/room",
        "https://meet.jit.si/static/dialInInfo.html?room=ExampleStandup", "https://meet.jit.si/", "https://jitsi.org/jitsi-meet",
        "https://support.goto.com/meeting/help", "https://slack.com/help/articles/4402059015315-Use-huddles", "https://wa.me/43123456",
        "https://docs.google.com/document/d/abc/edit", "tel:+43123456", "mailto:anna@example.com",
        // Not the host it seems to be.
        "https://zoom.us.example.com/j/123456789", "https://examplezoom.us/j/123456789", "https://zoom.us@example.com/j/123456789", "https://example.com/zoom.us/j/123456789",
    ]) func aPageAboutCallsIsNotACall(address: String) {
        #expect(JoinLink(address: address) == nil)
        #expect(JoinLink.find(notes: "See \(address) for help") == nil)
    }

    /// The wrappers of mail filters, made with invented tokens.
    @Test(arguments: [
        "https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fexample.zoom.us%2Fj%2F87636383039%3Fpwd%3Dabc&data=05%7C01&reserved=0",
        "https://www.google.com/url?q=https://example.zoom.us/j/87636383039?pwd%3Dabc&sa=D&source=calendar&usg=x",
        "https://urldefense.proofpoint.com/v1/url?u=https://example.zoom.us/j/87636383039?pwd%3Dabc&k=x",
        "https://urldefense.proofpoint.com/v2/url?u=https-3A__example.zoom.us_j_87636383039-3Fpwd-3Dabc&d=DwMF&c=x",
        "https://urldefense.com/v3/__https://example.zoom.us/j/87636383039?pwd=abc__;!!Token!Rest$",
        "https://urldefense.com/v3/__https://example.zoom.us/j/87636383039*pwd=abc__;Pw!!Token!Rest$",
        "https://linkprotect.cudasvc.com/url?a=https%3a%2f%2fexample.zoom.us%2fj%2f87636383039%3fpwd%3dabc&c=E,1,x",
        "https://secure-web.cisco.com/1abc/https%3A%2F%2Fexample.zoom.us%2Fj%2F87636383039%3Fpwd%3Dabc",
        "https://eu-central-1.protection.sophos.com/?d=zoom.us&u=aHR0cHM6Ly9leGFtcGxlLnpvb20udXMvai84NzYzNjM4MzAzOT9wd2Q9YWJj&i=x",
        // Two filters, one after the other.
        "https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Furldefense.com%2Fv3%2F__https%3A%2F%2Fexample.zoom.us%2Fj%2F87636383039%3Fpwd%3Dabc__%3B%21%21Token%21Rest%24&data=05",
    ]) func theWrapperOfAMailFilterIsTakenOff(address: String) {
        #expect(JoinLink.find(notes: "Join: \(address)")?.url.absoluteString == "https://example.zoom.us/j/87636383039?pwd=abc")
    }

    @Test func aWrapperAroundAnythingElseGivesNoLink() {
        #expect(JoinLink(address: "https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fexample.com%2Fmenu") == nil)
        // A wrapper around itself ends.
        #expect(JoinLink(address: "https://a.example/?u=https://a.example/?u=https://a.example/?u=https://a.example/?u=https://a.example/?u=https://zoom.us/j/123456789") == nil)
    }

    @Test func theRealLinkOfAnInvitationIsFoundAmongTheOthers() {
        let zoom = """
        Anna is inviting you to a scheduled Zoom meeting.<br><br>Need help? https://support.zoom.us/hc<br>
        Join Zoom Meeting<br><a href="https://us02web.zoom.us/j/87636383039?pwd=abc&amp;uname=x">https://us02web.zoom.us/j/87636383039</a>
        Find your local number: https://us02web.zoom.us/u/kdExample
        """
        #expect(JoinLink.find(notes: zoom)?.url.absoluteString == "https://us02web.zoom.us/j/87636383039?pwd=abc&uname=x")
        let teams = """
        ________________
        Microsoft Teams Need help?<https://aka.ms/JoinTeamsMeeting?omkt=de-AT>
        Jetzt beitreten<https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0?context=%7b%7d>
        Dial in by phone  +43 1 234567,,123# Find a local number<https://dialin.teams.microsoft.com/abc?id=123>
        For organizers: Meeting options<https://teams.microsoft.com/meetingOptions/?organizerId=1>
        """
        #expect(JoinLink.find(notes: teams)?.room == "19:meeting_x@thread.v2")
    }

    @Test func whatTheOwnerWroteCountsBeforeWhatTheCalendarAdded() {
        let link = JoinLink.find(location: "https://zoom.us/j/87636383039", notes: "Join with Google Meet: https://meet.google.com/abc-defg-hij")
        #expect(link?.service == .zoom)
        #expect(JoinLink.find(url: URL(string: "https://example.com/agenda"), location: "Room 4", notes: "meet.google.com/abc-defg-hij")?.service == .googleMeet)
    }

    @Test func aHostileTextCostsNoMoreThanReadingIt() {
        let started = ContinuousClock.now
        let texts = [String(repeating: "http://", count: 20_000), String(repeating: "https://a.example/?u=", count: 10_000),
                     String(repeating: "&#", count: 100_000), String(repeating: "zoom.us/", count: 20_000), String(repeating: "x", count: 300_000) + "https://zoom.us/j/123456789"]
        for text in texts { _ = JoinLink.find(notes: text) }
        #expect(ContinuousClock.now - started < .seconds(60))
        #expect(JoinLink.find(notes: String(repeating: "word ", count: 50_000) + "https://zoom.us/j/123456789") != nil)
    }
}

@Suite struct CalendarRulesTests {
    static func event(_ title: String, at minutes: Double = 0, for length: Double = 30, guests: Int = 0, link: String? = nil,
                      id: String? = nil, allDay: Bool = false, declined: Bool = false, calendar: String? = nil) -> CalendarEvent {
        let start = christmasEve.addingTimeInterval(minutes * 60)
        return CalendarEvent(id: id ?? "\(title) \(calendar ?? "")", title: title, start: start, end: start.addingTimeInterval(length * 60), isAllDay: allDay,
                             isDeclined: declined, guests: (0..<guests).map { Person(name: "Guest \($0)") }, joinLink: link.flatMap { URL(string: $0) }, calendarName: calendar)
    }
    let zoom = "https://zoom.us/j/87636383039", meet = "https://meet.google.com/abc-defg-hij"

    @Test func onlyMeetingsWithSomebodyAreWorthAsking() {
        let e = Self.event
        #expect(CalendarRules.isMeeting(e("Call", 0, 30, 0, zoom, nil, false, false, nil)))
        #expect(CalendarRules.isMeeting(e("Talk", 0, 30, 1, nil, nil, false, false, nil)))
        #expect(!CalendarRules.isMeeting(e("Focus time", 0, 120, 0, nil, nil, false, false, nil)))
        #expect(!CalendarRules.isMeeting(e("Call", 0, 30, 2, zoom, nil, false, true, nil)))
        #expect(!CalendarRules.isMeeting(e("Fair", 0, 1440, 2, zoom, nil, true, false, nil)))
        #expect(!CalendarRules.isMeeting(e("Conference", 0, 3 * 1440, 40, nil, nil, false, false, nil)))
    }

    @Test func theSameEventInTwoCalendarsCountsOnce() {
        let a = Self.event("Weekly sync", guests: 3, link: zoom, calendar: "Work")
        var b = Self.event(" weekly  Sync", link: "https://example.zoom.us/j/87636383039?pwd=x", calendar: "Home")
        #expect(CalendarRules.meetings([a, b]).map(\.id) == [a.id])
        #expect(CalendarRules.meetings([b, a]).map(\.id) == [a.id])
        b = Self.event("Copy of something", link: zoom, calendar: "Home")
        #expect(CalendarRules.meetings([a, b]).count == 1)
        // Another title and no link, another time, another room: not the same.
        #expect(CalendarRules.meetings([a, Self.event("Other", guests: 1)]).count == 2)
        #expect(CalendarRules.meetings([a, Self.event("Weekly sync", at: 30, link: zoom)]).count == 2)
        #expect(CalendarRules.meetings([a, Self.event("Weekly sync", link: meet, calendar: "Home")]).count == 2)
    }

    @Test func aMeetingDeclinedInOneCalendarIsDeclinedInAll() {
        let mine = Self.event("Weekly sync", link: zoom, declined: true, calendar: "Work"), copy = Self.event("Weekly sync", link: zoom, calendar: "Team")
        #expect(CalendarRules.meetings([mine, copy]).isEmpty)
        #expect(CalendarRules.meetings([copy, mine]).isEmpty)
        // Also when the copies lie a second apart, on both sides of a full minute.
        let early = Self.event("Weekly sync", at: -1.0 / 60, link: zoom, declined: true, calendar: "Work")
        #expect(CalendarRules.meetings([early, copy]).isEmpty)
        #expect(CalendarRules.meetings([copy, early]).isEmpty)
        // Another meeting at the same time is not touched by it.
        #expect(CalendarRules.meetings([mine, Self.event("Talk", guests: 1)]).map(\.title) == ["Talk"])
    }

    @Test func ofTwoEventsAtTheSameTimeTheOneWithALinkComesFirst() {
        let workshop = Self.event("Workshop", for: 180, guests: 9), call = Self.event("Call", for: 60, link: zoom), short = Self.event("Short", for: 15, link: meet)
        #expect(CalendarRules.meetings([workshop, call, short]).map(\.title) == ["Short", "Call", "Workshop"])
    }

    // MARK: which event a call belongs to

    func match(_ bundleID: String, at minutes: Double, older: Bool = false, others: [String] = [], _ events: CalendarEvent...) -> String? {
        let call = EventMatcher.Call(app: KnownApps.find(bundleID), since: christmasEve.addingTimeInterval(minutes * 60), isOlder: older)
        return EventMatcher.event(for: call, others: others.map { .init(app: KnownApps.find($0), since: christmasEve) }, among: events)?.title
    }

    @Test func aCallBelongsToTheEventWithItsLink() {
        let z = Self.event("Zoom event", link: zoom), m = Self.event("Meet event", link: meet), talk = Self.event("Talk", guests: 2)
        #expect(match("us.zoom.xos", at: 1, z, m, talk) == "Zoom event")
        #expect(match("com.google.Chrome.helper", at: 1, z, m, talk) == "Meet event")
        // Zoom also runs in a browser, but not when Zoom itself is in a call.
        #expect(match("com.google.Chrome", at: 1, z) == "Zoom event")
        #expect(match("com.google.Chrome", at: 1, others: ["us.zoom.xos"], z) == nil)
        #expect(match("com.microsoft.teams2", at: 1, z, m) == nil)
        #expect(match("com.microsoft.teams2", at: 1, z, m, talk) == "Talk")
        #expect(match("net.whatsapp.WhatsApp", at: 1, z, m, talk) == nil)
        #expect(match("net.whatsapp.WhatsApp", at: 1, Self.event("Family", link: "https://call.whatsapp.com/video/abc")) == "Family")
    }

    @Test func aCallBelongsToTheEventOfItsTime() {
        let first = Self.event("First", for: 60, link: zoom), second = Self.event("Second", at: 60, for: 60, link: "https://zoom.us/j/99999999999")
        #expect(match("us.zoom.xos", at: -10, first, second) == "First")
        #expect(match("us.zoom.xos", at: -40, first, second) == nil)
        #expect(match("us.zoom.xos", at: 40, first, second) == "First")
        #expect(match("us.zoom.xos", at: 58, first, second) == "Second")
        #expect(match("us.zoom.xos", at: 65, first) == nil)
        // It already ran when we first looked: it may be the first event running over.
        #expect(match("us.zoom.xos", at: 65, older: true, first) == "First")
        // Without a link only a call that begins with the event is taken for it.
        let talk = Self.event("Talk", for: 60, guests: 2)
        #expect(match("us.zoom.xos", at: 5, talk) == "Talk")
        #expect(match("us.zoom.xos", at: 40, talk) == nil)
    }

    @Test func betweenTwoEquallyGoodEventsThereIsNoGuess() {
        let a = Self.event("A", link: zoom), b = Self.event("B", link: "https://zoom.us/j/99999999999"), later = Self.event("C", at: 5, link: "https://zoom.us/j/88888888888")
        #expect(match("us.zoom.xos", at: 1, a, b) == nil)
        #expect(match("us.zoom.xos", at: 1, a, later) == "A")
    }
}
