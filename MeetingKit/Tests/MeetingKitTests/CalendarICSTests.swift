import Foundation
import Testing
@testable import MeetingKit

/// Reads calendar text the way a file is read, for an owner in Vienna.
func read(_ body: String, from: String = "2026-01-01", to: String = "2027-01-01", owner: [String] = [], zone: String = "Europe/Vienna") -> ICSCalendar.Reading {
    var reader = ICSReader(from: day(from), to: day(to), timeZone: TimeZone(identifier: zone)!, owner: Set(owner))
    reader.read(Array("BEGIN:VCALENDAR\nVERSION:2.0\n\(body)\nEND:VCALENDAR\n".replacingOccurrences(of: "\n", with: "\r\n").utf8), name: "test")
    return reader.reading
}

/// Midnight UTC of "2026-12-24".
func day(_ text: String) -> Date {
    let n = text.split(separator: "-").map { Int($0)! }
    return Date(timeIntervalSince1970: Double(Day.number(n[0], n[1], n[2]) * 86_400))
}

/// "12-24 14:00" for each start, in Vienna.
func starts(_ reading: ICSCalendar.Reading, zone: String = "Europe/Vienna") -> [String] {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: zone)
    f.dateFormat = "MM-dd HH:mm"
    return reading.events.map { f.string(from: $0.start) }
}

func vevent(_ lines: String..., uid: String = "a@example.com") -> String {
    (["BEGIN:VEVENT", "UID:\(uid)", "SUMMARY:Sync"] + lines + ["END:VEVENT"]).joined(separator: "\n")
}

@Suite struct CalendarICSTests {
    @Test func aPlainEventIsRead() throws {
        let r = read("""
        X-WR-CALNAME:Work
        BEGIN:VEVENT
        UID:a@example.com
        SUMMARY:Planning\\, part 2\\; final
        DTSTART;TZID=Europe/Vienna:20261224T140000
        DTEND;TZID=Europe/Vienna:20261224T150000
        LOCATION:https://zoom.us/j/87636383039
        ORGANIZER;CN=Tom Example:mailto:owner@example.com
        ATTENDEE;CN="Example, Anna";PARTSTAT=ACCEPTED:mailto:anna@example.com
        ATTENDEE;PARTSTAT=ACCEPTED:MAILTO:Owner@example.com
        ATTENDEE;CUTYPE=ROOM;CN=Room 4:mailto:room4@example.com
        BEGIN:VALARM
        TRIGGER:-PT15M
        DESCRIPTION:Not the description of the event
        END:VALARM
        END:VEVENT
        """, owner: ["owner@example.com"])
        #expect(r.problems.isEmpty)
        let e = try #require(r.events.first)
        #expect(r.events.count == 1)
        #expect(e.title == "Planning, part 2; final")
        #expect(e.start == christmasEve && e.end == christmasEve.addingTimeInterval(3600))
        #expect(e.guests == [Person(name: "Example, Anna", email: "anna@example.com")])
        #expect(e.joinLink?.absoluteString == "https://zoom.us/j/87636383039")
        #expect(e.calendarName == "Work" && !e.isAllDay && !e.isDeclined)
    }

    @Test func aLongLineIsPutTogetherAlsoInTheMiddleOfALetter() {
        // "Grüße" cut between the two bytes of ü, and a link cut in half.
        var bytes = Array("BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:a\r\nDTSTART:20261224T130000Z\r\nSUMMARY:Gr".utf8)
        bytes += [0xC3, 13, 10, 32, 0xBC] + Array("ße\r\nDESCRIPTION:see https://zoom.us/j/876\r\n\t36383039 ok\r\nEND:VEVENT\r\nEND:VCALENDAR".utf8)
        var reader = ICSReader(from: day("2026-01-01"), to: day("2027-01-01"), timeZone: TimeZone(identifier: "UTC")!, owner: [])
        reader.read(bytes, name: "x")
        #expect(reader.reading.events.first?.title == "Grüße")
        #expect(reader.reading.events.first?.joinLink?.absoluteString == "https://zoom.us/j/87636383039")
    }

    @Test(arguments: [
        "DTSTART;TZID=Europe/Vienna:20261224T140000", "DTSTART:20261224T130000Z", "DTSTART:20261224T140000",
        "DTSTART;TZID=W. Europe Standard Time:20261224T140000", "DTSTART;TZID=\"W. Europe Standard Time\":20261224T140000",
        "DTSTART;TZID=America/New_York:20261224T080000", "DTSTART;TZID=Eastern Standard Time:20261224T080000",
        "DTSTART;TZID=/citadel.org/20210210_1/Europe/Berlin:20261224T140000",
    ]) func everyWayToWriteATimeGivesTheSameMoment(line: String) {
        let r = read(vevent(line))
        #expect(r.events.map(\.start) == [christmasEve])
        #expect(r.problems.isEmpty)
    }

    @Test func everyWindowsNameLeadsToAZoneThatExists() {
        for name in ["W. Europe Standard Time", "UTC", "FLE Standard Time", "Greenland Standard Time", "Central Asia Standard Time", "UTC-11", "India Standard Time", "South Sudan Standard Time"] {
            #expect(ICSZone.windows(name).flatMap { TimeZone(identifier: $0) } != nil, "\(name)")
        }
        #expect(read(vevent("DTSTART;TZID=India Standard Time:20261224T183000")).events.first?.start == christmasEve)
    }

    @Test func aZoneDescribedInTheFileIsUsed() {
        let zone = """
        BEGIN:VTIMEZONE
        TZID:Customized Time Zone
        BEGIN:STANDARD
        DTSTART:16010101T030000
        TZOFFSETFROM:+0200
        TZOFFSETTO:+0100
        RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=-1SU;BYMONTH=10
        END:STANDARD
        BEGIN:DAYLIGHT
        DTSTART:16010101T020000
        TZOFFSETFROM:+0100
        TZOFFSETTO:+0200
        RRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=-1SU;BYMONTH=3
        END:DAYLIGHT
        END:VTIMEZONE

        """
        let r = read(zone + vevent("DTSTART;TZID=Customized Time Zone:20261019T090000", "RRULE:FREQ=WEEKLY;COUNT=2"))
        #expect(r.problems.isEmpty)
        #expect(starts(r, zone: "UTC") == ["10-19 07:00", "10-26 08:00"])
        #expect(starts(read(zone + vevent("DTSTART;TZID=Customized Time Zone:20260715T090000")), zone: "UTC") == ["07-15 07:00"])
    }

    @Test func anUnknownZoneIsReportedNotGuessedInSilence() {
        let r = read(vevent("DTSTART;TZID=../../etc/passwd:20261224T140000"))
        #expect(r.events.map(\.start) == [christmasEve])
        #expect(r.problems.count == 1 && r.problems[0].contains("time zone"))
    }

    @Test func timesThatDoNotExistOrComeTwice() {
        // 02:30 is skipped on 29 March and comes twice on 25 October.
        #expect(starts(read(vevent("DTSTART;TZID=Europe/Vienna:20260329T023000")), zone: "UTC") == ["03-29 01:30"])
        #expect(starts(read(vevent("DTSTART;TZID=Europe/Vienna:20261025T023000")), zone: "UTC") == ["10-25 00:30"])
    }

    @Test func wholeDaysAndLengths() throws {
        let days = read(vevent("DTSTART;VALUE=DATE:20260328", "DTEND;VALUE=DATE:20260330"))
        #expect(days.events.first?.isAllDay == true)
        #expect(days.events.map(\.start) == [day("2026-03-27").addingTimeInterval(23 * 3600)])
        #expect(days.events.map(\.end) == [day("2026-03-29").addingTimeInterval(22 * 3600)])   // summer time began
        #expect(read(vevent("DTSTART;VALUE=DATE:20260328")).events.first.map { $0.end.timeIntervalSince($0.start) } == 86_400)
        let lengths: [(String, Double)] = [("PT1H30M", 5400), ("P1D", 86_400), ("PT45M", 2700), ("P1W", 604_800), ("P1DT1H", 90_000)]
        for (text, length) in lengths {
            #expect(read(vevent("DTSTART:20261224T130000Z", "DURATION:\(text)")).events.first.map { $0.end.timeIntervalSince($0.start) } == length)
        }
        #expect(read(vevent("DTSTART:20261224T130000Z", "DURATION:soon")).problems.count == 1)
        #expect(read(vevent("DTSTART:20261224T130000Z", "X-MICROSOFT-CDO-ALLDAYEVENT:TRUE")).events.first?.isAllDay == true)
    }

    @Test func aWeeklyMeetingStaysAtItsHourWhenSummerTimeBegins() {
        let r = read(vevent("DTSTART;TZID=Europe/Vienna:20260316T090000", "RRULE:FREQ=WEEKLY;UNTIL=20260406T215959Z"))
        #expect(starts(r) == ["03-16 09:00", "03-23 09:00", "03-30 09:00", "04-06 09:00"])
        #expect(starts(r, zone: "UTC") == ["03-16 08:00", "03-23 08:00", "03-30 07:00", "04-06 07:00"])
    }

    /// Start, rule, and the days on which it takes place. The examples of RFC 5545 where there is one.
    static let rules: [(String, String, [String])] = [
        ("20260105T090000", "FREQ=DAILY;COUNT=3", ["01-05", "01-06", "01-07"]),
        ("20260105T090000", "FREQ=DAILY;INTERVAL=10;COUNT=3", ["01-05", "01-15", "01-25"]),
        ("20260130T090000", "FREQ=DAILY;BYDAY=MO,TU,WE,TH,FR;COUNT=3", ["01-30", "02-02", "02-03"]),
        ("20260130T090000", "FREQ=DAILY;BYMONTH=2;COUNT=3", ["01-30", "02-01", "02-02"]),
        ("20260106T090000", "FREQ=WEEKLY;INTERVAL=2;WKST=MO;BYDAY=TU,SU;COUNT=4", ["01-06", "01-11", "01-20", "01-25"]),
        ("20260106T090000", "FREQ=WEEKLY;INTERVAL=2;WKST=SU;BYDAY=TU,SU;COUNT=4", ["01-06", "01-18", "01-20", "02-01"]),
        ("20260107T090000", "FREQ=WEEKLY;BYDAY=MO,WE;COUNT=4", ["01-07", "01-12", "01-14", "01-19"]),
        ("20260113T090000", "FREQ=MONTHLY;BYDAY=2TU;COUNT=3", ["01-13", "02-10", "03-10"]),
        ("20260130T090000", "FREQ=MONTHLY;BYDAY=-1FR;COUNT=3", ["01-30", "02-27", "03-27"]),
        ("20260131T090000", "FREQ=MONTHLY;COUNT=4", ["01-31", "03-31", "05-31", "07-31"]),
        ("20260131T090000", "FREQ=MONTHLY;BYMONTHDAY=-1;COUNT=4", ["01-31", "02-28", "03-31", "04-30"]),
        ("20260102T090000", "FREQ=MONTHLY;BYMONTHDAY=2,15;COUNT=4", ["01-02", "01-15", "02-02", "02-15"]),
        ("20260213T090000", "FREQ=MONTHLY;BYDAY=FR;BYMONTHDAY=13;COUNT=3", ["02-13", "03-13", "11-13"]),
        ("20260129T090000", "FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-2;COUNT=3", ["01-29", "02-26", "03-30"]),
        ("20260106T090000", "FREQ=MONTHLY;BYDAY=TU,WE,TH;BYSETPOS=1;COUNT=3", ["01-06", "02-03", "03-03"]),
        ("20260115T090000", "FREQ=MONTHLY;INTERVAL=5;COUNT=3", ["01-15", "06-15", "11-15"]),
        ("20260610T090000", "FREQ=YEARLY;BYMONTH=6,7;COUNT=2", ["06-10", "07-10"]),
        ("20260329T090000", "FREQ=YEARLY;BYDAY=-1SU;BYMONTH=3,10;COUNT=2", ["03-29", "10-25"]),
        ("20260518T090000", "FREQ=YEARLY;BYDAY=20MO;COUNT=2", ["05-18"]),
        // The month comes from the start when the rule names none: once a year, not once a month.
        ("20260101T090000", "FREQ=YEARLY;BYMONTHDAY=1;COUNT=3", ["01-01"]),
        ("20260101T090000", "FREQ=YEARLY;BYMONTHDAY=1,15;COUNT=3", ["01-01", "01-15"]),
        ("20260213T090000", "FREQ=YEARLY;BYDAY=FR;BYMONTHDAY=13;COUNT=3", ["02-13"]),
        // The first date counts, also when the rule does not name it.
        ("20260107T090000", "FREQ=WEEKLY;BYDAY=MO;COUNT=2", ["01-07", "01-12"]),
        ("20260107T090000", "FREQ=WEEKLY;UNTIL=20260114", ["01-07", "01-14"]),
        ("20260107T090000", "FREQ=WEEKLY;UNTIL=20260121T075959Z", ["01-07", "01-14"]),
        ("20260107T090000", "FREQ=WEEKLY;UNTIL=20260121T080000Z", ["01-07", "01-14", "01-21"]),
        ("20260107T090000", "FREQ=WEEKLY;BYHOUR=9;BYMINUTE=0;BYSECOND=00;COUNT=2;", ["01-07", "01-14"]),
    ]

    @Test(arguments: rules) func aRuleGivesItsDays(start: String, rule: String, days: [String]) {
        let r = read(vevent("DTSTART;TZID=Europe/Vienna:\(start)", "RRULE:\(rule)"))
        #expect(starts(r) == days.map { $0 + " 09:00" })
        #expect(r.problems.isEmpty)
    }

    @Test func aRuleWithoutAnEndIsReadFromTheMiddle() {
        // The same days, whether the reader begins at the start of the rule or 21 years later.
        for rule in ["FREQ=DAILY;INTERVAL=3", "FREQ=WEEKLY;INTERVAL=3;BYDAY=MO,TH", "FREQ=MONTHLY;INTERVAL=7;BYMONTHDAY=29", "FREQ=YEARLY;INTERVAL=2;BYDAY=2WE;BYMONTH=5"] {
            let body = vevent("DTSTART;TZID=Europe/Vienna:20050110T090000", "RRULE:\(rule)")
            let all = read(body, from: "2005-01-01", to: "2028-01-01").events.map(\.id)
            let late = read(body, from: "2026-01-01", to: "2028-01-01").events.map(\.id)
            #expect(!late.isEmpty && Array(all.suffix(late.count)) == late, "\(rule)")
            #expect(all.count > late.count)
        }
    }

    @Test func occurrencesAreLeftOutMovedAndCancelled() throws {
        let body = [vevent("DTSTART;TZID=Europe/Vienna:20260105T090000", "RRULE:FREQ=WEEKLY;COUNT=5", "EXDATE;TZID=Europe/Vienna:20260112T090000", "RDATE;TZID=Europe/Vienna:20260107T100000"),
                    vevent("RECURRENCE-ID:20260119T080000Z", "DTSTART;TZID=Europe/Vienna:20260120T110000"),
                    vevent("RECURRENCE-ID;TZID=Europe/Vienna:20260126T090000", "DTSTART;TZID=Europe/Vienna:20260126T090000", "STATUS:CANCELLED")].joined(separator: "\n")
        let r = read(body)
        #expect(starts(r) == ["01-05 09:00", "01-07 10:00", "01-20 11:00", "01-26 09:00", "02-02 09:00"])
        #expect(r.events.map(\.isDeclined) == [false, false, false, true, false])
        #expect(r.problems.isEmpty)
        // Each week has a name of its own, and a moved week keeps it.
        #expect(Set(r.events.map(\.id)).count == 5)
        #expect(r.events[2].id == "a@example.com@20260119T080000Z")
        // Moved out of the wanted time is gone, moved into it is there.
        #expect(starts(read(body, from: "2026-01-19", to: "2026-01-20")) == [])
        #expect(starts(read(body, from: "2026-01-20", to: "2026-01-21")) == ["01-20 11:00"])
    }

    @Test func aDayWithoutATimeAlsoTakesOutAnOccurrence() {
        let r = read(vevent("DTSTART;TZID=Europe/Vienna:20260105T090000", "RRULE:FREQ=DAILY;COUNT=3", "EXDATE;VALUE=DATE:20260106"))
        #expect(starts(r) == ["01-05 09:00", "01-07 09:00"])
        let whole = read(vevent("DTSTART;VALUE=DATE:20260105", "RRULE:FREQ=DAILY;COUNT=3", "EXDATE;VALUE=DATE:20260106,20260107"))
        #expect(starts(whole) == ["01-05 00:00"])
    }

    @Test func theLatestVersionOfAnEventCounts() {
        let r = read([vevent("DTSTART:20261224T130000Z", "SEQUENCE:2"), vevent("DTSTART:20261224T090000Z", "SEQUENCE:1")].joined(separator: "\n"))
        #expect(r.events.map(\.start) == [christmasEve])
    }

    @Test(arguments: ["FREQ=HOURLY", "FREQ=WEEKLY;BYWEEKNO=20", "FREQ=DAILY;INTERVAL=0", "FREQ=DAILY;COUNT=-1", "BYDAY=MO", "FREQ=WEEKLY;BYDAY=XX",
                      "FREQ=MONTHLY;BYMONTHDAY=32", "FREQ=DAILY;BYHOUR=9,17", "FREQ=DAILY;UNTIL=soon", "FREQ=DAILY;INTERVAL=99999999999999999999", "nonsense"])
    func aRuleThatCannotBeReadIsReported(rule: String) {
        let r = read(vevent("DTSTART;TZID=Europe/Vienna:20260105T090000", "RRULE:\(rule)"))
        #expect(starts(r) == ["01-05 09:00"])
        #expect(r.problems.count == 1)
        #expect(r.problems.first?.hasPrefix("The event \"Sync\" in the calendar test repeats in a way that cannot be read (") == true)
    }

    @Test func whatElseCannotBeReadIsReported() {
        #expect(read(vevent("DTSTART:someday")).problems == ["The event \"Sync\" in the calendar test has no start that can be read and was left out."])
        #expect(read(vevent("DTSTART:20260230T090000Z")).problems.count == 1)
        #expect(read(vevent("DTSTART:20261224T130000Z", "RRULE:FREQ=DAILY;COUNT=2", "EXDATE:never")).problems.count == 1)
        #expect(read(vevent("DTSTART:20261224T130000Z", "EXRULE:FREQ=DAILY")).problems.count == 1)
        var reader = ICSReader(from: day("2026-01-01"), to: day("2027-01-01"), timeZone: .current, owner: [])
        reader.read(Array("BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:a\nDTSTART:20261224T130000Z\nEND:VEVENT\nBEGIN:VEVENT\nUID:b\nDTST".utf8), name: "cut")
        reader.read(Array("<html>Please log in</html>".utf8), name: "login")
        #expect(reader.reading.events.count == 1)
        #expect(reader.reading.problems.count == 2)
    }

    @Test func whatTheOwnerWroteCountsBeforeTheLinkTheCalendarAdded() {
        let added = "X-GOOGLE-CONFERENCE:https://meet.google.com/abc-defg-hij"
        #expect(read(vevent("DTSTART:20261224T130000Z", "LOCATION:https://zoom.us/j/87636383039", added)).events.first?.joinLink?.host == "zoom.us")
        #expect(read(vevent("DTSTART:20261224T130000Z", "LOCATION:Room 4", added)).events.first?.joinLink?.host == "meet.google.com")
    }

    @Test func aFileCutOffBetweenTwoEventsIsReported() {
        var reader = ICSReader(from: day("2026-01-01"), to: day("2027-01-01"), timeZone: .current, owner: [])
        reader.read(Array("BEGIN:VCALENDAR\n\(vevent("DTSTART:20261224T130000Z"))\n".utf8), name: "half")
        #expect(reader.reading.events.count == 1)
        #expect(reader.reading.problems == ["The calendar file half.ics stops before its end, as if it was not copied completely: events may be missing."])
    }

    @Test func anEndThatCannotBeReadIsReported() {
        let r = read(vevent("DTSTART:20261224T130000Z", "DTEND:garbage"))
        #expect(r.events.map(\.start) == [christmasEve])
        #expect(r.problems == ["The event \"Sync\" in the calendar test has an end that cannot be read (garbage)."])
        #expect(read(vevent("DTSTART:20261224T130000Z", "RDATE;VALUE=PERIOD:20261225T130000Z/soon")).problems.count == 1)
    }

    @Test func aMarkAtTheStartOfTheFileHidesNothing() {
        var reader = ICSReader(from: day("2026-01-01"), to: day("2027-01-01"), timeZone: .current, owner: [])
        let text = "BEGIN:VCALENDAR\nMETHOD:CANCEL\n\(vevent("DTSTART:20261224T130000Z"))\nEND:VCALENDAR\n"
        reader.read([0xEF, 0xBB, 0xBF] + Array(text.utf8), name: "mark")
        #expect(reader.reading.events.map(\.isDeclined) == [true])
        #expect(reader.reading.problems.isEmpty)
    }

    @Test func whoDeclinedAndWhoIsAlone() {
        let people = ["ORGANIZER:mailto:anna@example.com", "ATTENDEE;PARTSTAT=DECLINED:mailto:owner@example.com", "ATTENDEE:mailto:anna@example.com"].joined(separator: "\n")
        #expect(read(vevent("DTSTART:20261224T130000Z", people), owner: ["owner@example.com"]).events.first?.isDeclined == true)
        #expect(read(vevent("DTSTART:20261224T130000Z", people), owner: ["owner@example.com"]).events.first?.guests.count == 1)
        // Google names the main calendar after the owner.
        #expect(read("X-WR-CALNAME:owner@example.com\n" + vevent("DTSTART:20261224T130000Z", people)).events.first?.isDeclined == true)
        let alone = "ORGANIZER:mailto:owner@example.com\nATTENDEE:mailto:owner@example.com"
        #expect(read(vevent("DTSTART:20261224T130000Z", alone)).events.first?.guests == [])
        #expect(read("METHOD:CANCEL\n" + vevent("DTSTART:20261224T130000Z")).events.first?.isDeclined == true)
    }

    /// The calendar of a team does not know who said no, and a no does not make a new version.
    @Test func aNoInOneFileCountsInAll() {
        let team = vevent("DTSTART:20261224T130000Z", "SEQUENCE:1", "LOCATION:https://zoom.us/j/87636383039",
                          "ATTENDEE:mailto:anna@example.com", "ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:owner@example.com")
        let mine = vevent("DTSTART:20261224T130000Z", "SEQUENCE:1", "ATTENDEE;PARTSTAT=DECLINED:mailto:owner@example.com")
        let newer = vevent("DTSTART:20261224T140000Z", "SEQUENCE:2", "ATTENDEE:mailto:anna@example.com")
        func files(_ bodies: String...) -> [CalendarEvent] {
            var reader = ICSReader(from: day("2026-01-01"), to: day("2027-01-01"), timeZone: .current, owner: ["owner@example.com"])
            for body in bodies { reader.read(Array("BEGIN:VCALENDAR\n\(body)\nEND:VCALENDAR\n".utf8), name: "test") }
            return reader.reading.events
        }
        for events in [files(team, mine), files(mine, team)] {
            #expect(events.map(\.isDeclined) == [true])
            #expect(events.first?.joinLink != nil && events.first?.guests.count == 1)
        }
        // A new version replaces the old one, and the no with it.
        #expect(files(mine, newer).map(\.isDeclined) == [false])
        #expect(files(newer, mine).map(\.isDeclined) == [false])
    }

    @Test func severalFilesAreOneCalendar() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ics-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ body: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data("BEGIN:VCALENDAR\n\(body)\nEND:VCALENDAR\n".utf8).write(to: url)
            return url
        }
        let work = try file("work.ics", vevent("DTSTART:20261224T130000Z")), home = try file("home.ics", vevent("DTSTART:20261224T130000Z") + "\n" + vevent("DTSTART:20261224T150000Z", uid: "b"))
        let gone = folder.appendingPathComponent("gone.ics")
        let r = try ICSCalendar(files: [work, gone, home]).read(from: day("2026-12-24"), to: day("2026-12-25"))
        #expect(r.events.map(\.id) == ["a@example.com", "b"])
        #expect(r.events[0].calendarName == "work")
        #expect(r.problems.count == 1 && r.problems[0].contains("gone.ics"))
        let source: any CalendarSource = ICSCalendar(files: [home])
        #expect(try await source.events(from: day("2026-12-24"), to: day("2026-12-25")).count == 2)
        await #expect(throws: FileProblem.self) { try await ICSCalendar(files: [gone]).events(from: day("2026-12-24"), to: day("2026-12-25")) }
    }

    @Test func onlyWhatTouchesTheWantedTimeIsGiven() {
        let body = vevent("DTSTART:20261224T130000Z", "DTEND:20261224T140000Z")
        let at = { (minutes: Double) in christmasEve.addingTimeInterval(minutes * 60) }
        func count(_ from: Double, _ to: Double) -> Int {
            var reader = ICSReader(from: at(from), to: at(to), timeZone: .current, owner: [])
            reader.read(Array("BEGIN:VCALENDAR\n\(body)\nEND:VCALENDAR".utf8), name: "x")
            return reader.reading.events.count
        }
        #expect(count(-60, 0) == 0 && count(-60, 1) == 1 && count(30, 40) == 1 && count(60, 90) == 0)
    }

    @Test func anEventWithTooManyOpenPartsHidesNoOther() {
        let broken = "BEGIN:VEVENT\n" + String(repeating: "BEGIN:X\n", count: 5)
        #expect(read(broken + vevent("DTSTART:20261224T130000Z", uid: "good")).events.map(\.id) == ["good"])
    }

    /// Rules without an end, absurd numbers and a hundred thousand open brackets: an answer in bounded time, and
    /// a word about what is missing.
    @Test func aHostileFileCostsLittleAndIsReported() {
        let started = ContinuousClock.now
        let endless = (0..<200).map { vevent("DTSTART:16010101T000000Z", "DTEND:99991231T000000Z", "RRULE:FREQ=DAILY;COUNT=999999999", uid: "\($0)") }
        let r = read((endless + [vevent("DTSTART:20261224T130000Z", uid: "good")]).joined(separator: "\n"))
        #expect(r.events.contains { $0.id == "good" })
        #expect(r.problems.contains { $0.contains("too often") })
        let nested = read(String(repeating: "BEGIN:VEVENT\nBEGIN:X\n", count: 50_000) + String(repeating: "BEGIN:X\n", count: 50_000))
        #expect(nested.problems.count > 0)
        #expect(read(vevent("DTSTART:20261224T130000Z", "RRULE:FREQ=YEARLY;INTERVAL=100000;BYMONTH=2;BYMONTHDAY=30")).events.count == 1)
        #expect(read(vevent("DTSTART:20261224T130000Z", "DURATION:P9999999999999W")).problems.count == 1)
        var far = ICSReader(from: .distantPast, to: .distantFuture, timeZone: .current, owner: [])
        far.read(Array("BEGIN:VCALENDAR\n\(vevent("DTSTART:20261224T130000Z", "RRULE:FREQ=SECONDLY"))\nEND:VCALENDAR".utf8), name: "far")
        #expect(far.reading.events.count == 1)
        #expect(ContinuousClock.now - started < .seconds(120))
    }

    /// A zone that changes every day for twelve centuries, and an event that asks it a hundred thousand times.
    @Test func aHostileZoneCostsLittleAndIsReported() {
        let zone = """
        BEGIN:VTIMEZONE
        TZID:Mad
        BEGIN:STANDARD
        DTSTART:08000101T000000
        TZOFFSETFROM:+0200
        TZOFFSETTO:+0100
        RRULE:FREQ=DAILY
        END:STANDARD
        END:VTIMEZONE

        """
        let started = ContinuousClock.now
        let r = read(zone + vevent("DTSTART;TZID=Mad:08000101T000000", "RRULE:FREQ=DAILY;COUNT=999999;UNTIL=99991231T000000Z"))
        #expect(r.problems.contains { $0.contains("time zone \"Mad\"") })
        #expect(r.problems.contains { $0.contains("too often") })
        #expect(ContinuousClock.now - started < .seconds(20))
    }

    /// Together these weeks are more seconds than an Int can hold, which would end the program.
    @Test func aLengthBeyondAllNumbersIsReported() {
        let r = read(vevent("DTSTART:20261224T130000Z", "DURATION:P" + String(repeating: "9999999W", count: 1_600_000)))
        #expect(r.events.count == 1)
        #expect(r.problems.count == 1 && r.problems[0].contains("a length that cannot be read"))
    }
}
