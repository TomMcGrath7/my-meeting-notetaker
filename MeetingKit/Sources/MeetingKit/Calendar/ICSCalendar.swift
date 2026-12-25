import Foundation

/// A calendar from `.ics` files, for people who export or synchronise their calendar as files and for
/// tests. The files are read anew at every call.
public struct ICSCalendar: CalendarSource {
    /// The events of a stretch of time, and what could not be read of the files, in plain sentences.
    public struct Reading: Sendable, Equatable {
        public var events: [CalendarEvent] = []
        public var problems: [String] = []
    }

    public let files: [URL]
    private let owner: Set<String>
    private let timeZone: TimeZone

    /// `owner` holds the mail addresses of the owner, so that he is not counted as his own guest and a
    /// meeting he declined is known as such. `timeZone` is for times without a zone and for whole days.
    public init(files: [URL], owner: [String] = [], timeZone: TimeZone = .current) {
        self.files = files
        self.owner = Set(owner.map { $0.lowercased() })
        self.timeZone = timeZone
    }

    /// What `read` finds, without the problems. Show those to the owner too: they say what is missing.
    public func events(from: Date, to: Date) async throws -> [CalendarEvent] { try read(from: from, to: to).events }

    /// Files announce nothing: ask again every few minutes.
    public var changes: AsyncStream<Void> { AsyncStream { _ in } }

    /// Every event that lies at least partly between the two moments, by start. Throws only when not one of
    /// the files can be opened.
    public func read(from: Date, to: Date) throws -> Reading {
        var reader = ICSReader(from: from, to: to, timeZone: timeZone, owner: owner)
        var opened = 0
        for file in files {
            do {
                let data = try Data(contentsOf: file)
                reader.read([UInt8](data), name: file.deletingPathExtension().lastPathComponent)
                opened += 1
            } catch {
                reader.report("The calendar file \(file.path) cannot be opened: \(error.localizedDescription)")
            }
        }
        if opened == 0, !files.isEmpty { throw FileProblem(sentence: reader.problems.joined(separator: "\n")) }
        return reader.reading
    }
}

struct ICSReader {
    /// A time as the file has it, with the zone it is meant in.
    private struct Time {
        var day: Int
        /// Nil for a whole day.
        var second: Int?
        var zone: ICSZone
        var moment: Int { zone.moment(day * 86_400 + (second ?? 0)) }
    }

    private let from: Int, to: Int
    private let local: ICSZone
    private let ownerGiven: Set<String>
    private var owner: Set<String> = []
    private var calendarName = ""
    private var zones: [String: ICSComponent] = [:]
    /// Nil for one that cannot be read, so that this is found out once and not for every event.
    private var knownZones: [String: ICSZone?] = [:]
    private var isCancelled = false
    private var found: [String: (event: CalendarEvent, version: Int)] = [:]
    private(set) var problems: [String] = []
    private var hiddenProblems = 0

    /// Steps of all repeating events together. A real calendar needs a few thousand.
    private var budget = 1_000_000
    private static let mostEvents = 20_000
    /// More than a daily meeting has in ten years. Longer lists come from events that last for centuries.
    private static let mostOccurrences = 5_000

    init(from: Date, to: Date, timeZone: TimeZone, owner: Set<String>) {
        // Four thousand years are enough, and keep the numbers small enough to calculate with.
        self.from = max(-62_000_000_000, Int(clamped: from.timeIntervalSince1970.rounded(.down)))
        self.to = min(65_000_000_000, Int(clamped: to.timeIntervalSince1970.rounded(.up)))
        local = .system(timeZone)
        ownerGiven = owner
    }

    var reading: ICSCalendar.Reading {
        let more = hiddenProblems > 0 ? ["And \(hiddenProblems) more problems of this kind."] : []
        return .init(events: found.values.map(\.event).sorted { ($0.start, $0.id) < ($1.start, $1.id) }, problems: problems + more)
    }

    mutating func report(_ sentence: String) {
        if problems.contains(sentence) { return }
        if problems.count < 50 { problems.append(sentence) } else { hiddenProblems += 1 }
    }

    // MARK: one file

    mutating func read(_ bytes: [UInt8], name: String) {
        let (file, isCut) = ICSComponent.read(bytes)
        calendarName = name
        if file.children.isEmpty { return report("The file \(name).ics is not a calendar.") }
        if isCut { report("The calendar file \(name).ics stops before its end, as if it was not copied completely: events may be missing.") }
        for calendar in file.children {
            calendarName = calendar.first("X-WR-CALNAME")?.text ?? name
            isCancelled = calendar.first("METHOD")?.value.uppercased() == "CANCEL"
            // Google names the main calendar of an account after its mail address.
            owner = ownerGiven.isEmpty && calendarName.contains("@") ? [calendarName.lowercased()] : ownerGiven
            knownZones = [:]
            zones = [:]
            for zone in calendar.every("VTIMEZONE") { if let id = zone.first("TZID")?.value { zones[id] = zone } }

            // All versions of one meeting carry the same UID: the series and its moved occurrences.
            var order: [String] = [], meetings: [String: [ICSComponent]] = [:]
            for event in calendar.name == "VEVENT" ? [calendar] : calendar.every("VEVENT") {
                let uid = event.first("UID")?.value ?? "\(event.first("DTSTART")?.value ?? "") \(event.first("SUMMARY")?.value ?? "")"
                if meetings[uid] == nil { order.append(uid) }
                meetings[uid, default: []].append(event)
            }
            for uid in order { meeting(uid, meetings[uid] ?? []) }
        }
    }

    private mutating func meeting(_ uid: String, _ versions: [ICSComponent]) {
        // The same entry can be in a file twice; the later version counts.
        let series = versions.filter { $0.first("RECURRENCE-ID") == nil }.max { sequence($0) < sequence($1) }
        var start: Time?
        if let series {
            start = series.first("DTSTART").flatMap { time($0, of: series) }
            if start == nil { report("\(title(series)) has no start that can be read and was left out.") }
        }
        // Occurrences that were moved or cancelled, by the time they were planned for.
        var changed: [String: (planned: Time, event: ICSComponent)] = [:]
        for event in versions {
            guard let property = event.first("RECURRENCE-ID") else { continue }
            guard let planned = time(property, of: event).map({ sameKind($0, as: start) }) else {
                report("One occurrence of \(title(event)) was changed, but not in a way that can be read: it was left out.")
                continue
            }
            if property.parameters["RANGE"]?.uppercased() == "THISANDFUTURE" {
                report("\(title(event)) was changed from one day on. Only that day is shown as changed.")
            }
            let key = stamp(planned)
            if let old = changed[key], sequence(old.event) > sequence(event) { continue }
            changed[key] = (planned, event)
        }
        if let series, let start {
            for (planned, length) in occurrences(series, start) where changed[stamp(planned)] == nil {
                let repeats = series.first("RRULE") != nil || series.first("RDATE") != nil
                add(series, id: repeats ? "\(uid)@\(stamp(planned))" : uid, start: planned, length: length)
            }
        }
        for (key, (planned, event)) in changed {
            let start = event.first("DTSTART").flatMap { time($0, of: event) } ?? planned
            add(event, id: "\(uid)@\(key)", start: start, length: length(event, start))
        }
    }

    private func sequence(_ event: ICSComponent) -> Int { event.first("SEQUENCE").flatMap { Int($0.value) } ?? 0 }

    private func title(_ event: ICSComponent) -> String {
        let title = event.first("SUMMARY")?.text.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(80) ?? "without a title"
        return "The event \"\(title)\" in the calendar \(calendarName)"
    }

    // MARK: repeating

    /// Every time the event takes place that may touch the wanted stretch, with its length.
    private mutating func occurrences(_ event: ICSComponent, _ start: Time) -> [(Time, Int)] {
        let usual = length(event, start)
        var out = [stamp(start): (start, usual)]
        let reach = usual > 0 ? usual / 86_400 : 0
        let window = (Day.floorDiv(from, 86_400) - reach - 2)...max(Day.floorDiv(from, 86_400) - reach - 2, Day.floorDiv(to, 86_400) + 2)
        for property in event.all("RRULE") {
            do {
                let rule = try RecurrenceRule(property.value, startSecond: start.second)
                let isOver = try end(of: rule, start)
                // A share of the budget each, so that one endless event does not cost all the others.
                var share = min(budget, 100_000)
                let whole = share
                let days = rule.days(start: start.day, window: window, budget: &share, isOver: isOver)
                budget -= whole - max(0, share)
                guard let days, days.count <= Self.mostOccurrences else {
                    report("\(title(event)) repeats too often to read every date. Only its first one is known.")
                    continue
                }
                for day in days where day != start.day {
                    var time = start
                    time.day = day
                    out[stamp(time)] = (time, usual)
                }
            } catch {
                let part = (error as? RecurrenceRule.Unreadable)?.part ?? property.value
                report("\(title(event)) repeats in a way that cannot be read (\(part.prefix(120))). Only its first date is known.")
            }
        }
        if event.first("EXRULE") != nil { report("\(title(event)) has a rule for days on which it does not take place (EXRULE), which cannot be read. It may be shown too often.") }
        for property in event.all("RDATE") {
            for value in property.value.split(separator: ",") {
                // A single value, or a period "start/end" or "start/length".
                let parts = value.split(separator: "/").map(String.init)
                guard let first = parts.first, let extra = time(first, property.parameters, of: event).map({ sameKind($0, as: start) }) else {
                    report("\(title(event)) has an extra date that cannot be read (\(value.prefix(40))).")
                    continue
                }
                var length = usual
                if parts.count == 2 {
                    let own = duration(parts[1]) ?? time(parts[1], property.parameters, of: event).map { $0.moment - extra.moment }
                    if own == nil { report("\(title(event)) has an extra date with a length that cannot be read (\(value.prefix(80))).") }
                    length = own ?? usual
                }
                out[stamp(extra)] = (extra, length)
            }
        }
        for property in event.all("EXDATE") {
            for value in property.value.split(separator: ",") {
                guard let gone = time(String(value), property.parameters, of: event).map({ sameKind($0, as: start) }) else {
                    report("\(title(event)) does not take place on a day that cannot be read (\(value.prefix(40))). It is shown on that day.")
                    continue
                }
                out[stamp(gone)] = nil
            }
        }
        return Array(out.values)
    }

    /// Whether a day lies after the rule's UNTIL.
    private func end(of rule: RecurrenceRule, _ start: Time) throws -> (Int) -> Bool {
        guard let text = rule.until else { return { _ in false } }
        guard let until = parse(text, zone: start.zone) else { throw RecurrenceRule.Unreadable(part: "UNTIL=\(text)") }
        guard until.second != nil else { return { $0 > until.day } }
        let last = until.moment
        return { day in
            var time = start
            time.day = day
            return time.moment > last
        }
    }

    // MARK: times

    private mutating func time(_ property: ICSProperty, of event: ICSComponent) -> Time? {
        time(property.value, property.parameters, of: event)
    }

    private mutating func time(_ text: String, _ parameters: [String: String], of event: ICSComponent) -> Time? {
        guard let name = parameters["TZID"], !text.hasSuffix("Z") else { return parse(text, zone: local) }
        if let zone = zone(name) { return parse(text, zone: zone) }
        report("\(title(event)) is in the time zone \"\(name.prefix(60))\", which is not known. Its time was read as local time.")
        return parse(text, zone: local)
    }

    /// `20261224` or `20261224T140000`, with a Z at the end for UTC.
    private func parse(_ text: String, zone: ICSZone) -> Time? {
        var s = text.trimmingCharacters(in: .whitespaces).uppercased().utf8.filter { $0 != UInt8(ascii: "-") && $0 != UInt8(ascii: ":") }
        let isUTC = s.last == UInt8(ascii: "Z")
        if isUTC { s.removeLast() }
        func number(_ range: Range<Int>) -> Int? {
            s[range].allSatisfy { $0 >= 48 && $0 <= 57 } ? s[range].reduce(0) { $0 * 10 + Int($1) - 48 } : nil
        }
        guard s.count == 8 || (s.count == 15 && s[8] == UInt8(ascii: "T")), let year = number(0..<4), let month = number(4..<6),
              let day = number(6..<8), (1...12).contains(month), day >= 1, day <= Day.inMonth(year, month).count else { return nil }
        var time = Time(day: Day.number(year, month, day), second: nil, zone: s.count == 8 ? local : isUTC ? .utc : zone)
        if s.count == 15 {
            guard let hour = number(9..<11), let minute = number(11..<13), let second = number(13..<15),
                  hour < 24, minute < 60, second <= 60 else { return nil }
            time.second = hour * 3_600 + minute * 60 + min(second, 59)
        }
        return time
    }

    /// Some programs write only the day of an occurrence that has a time, or the other way round.
    private func sameKind(_ time: Time, as start: Time?) -> Time {
        guard let start, (time.second == nil) != (start.second == nil) else { return time }
        var out = start
        out.day = time.second == nil ? time.day : Day.floorDiv(time.moment + local.offset(at: time.moment), 86_400)
        return out
    }

    /// Names an occurrence by the time it was planned for, whatever zone that was written in.
    private func stamp(_ time: Time) -> String {
        func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        let moment = time.second == nil ? time.day * 86_400 : time.moment
        let d = Day.date(Day.floorDiv(moment, 86_400)), s = Day.floorMod(moment, 86_400)
        let date = "\(d.year)\(two(d.month))\(two(d.day))"
        return time.second == nil ? date : "\(date)T\(two(s / 3_600))\(two(s / 60 % 60))\(two(s % 60))Z"
    }

    /// In seconds; whole days as days of 24 hours.
    private mutating func length(_ event: ICSComponent, _ start: Time) -> Int {
        if let property = event.first("DTEND") {
            if let end = time(property, of: event) {
                let length = start.second == nil ? (end.day - start.day) * 86_400 : end.moment - start.moment
                if length < 0 { report("\(title(event)) ends before it starts.") }
                return max(start.second == nil ? 86_400 : 0, length)
            }
            report("\(title(event)) has an end that cannot be read (\(property.value.prefix(40))).")
        }
        if let text = event.first("DURATION")?.value {
            if let length = duration(text) { return max(0, length) }
            report("\(title(event)) has a length that cannot be read (\(text.prefix(40))).")
        }
        return start.second == nil ? 86_400 : 0
    }

    /// `PT1H30M`, `P1D`, `P2W`.
    private func duration(_ text: String) -> Int? {
        var s = Substring(text.uppercased()), sign = 1
        if s.first == "+" || s.first == "-" { sign = s.removeFirst() == "-" ? -1 : 1 }
        guard s.popFirst() == "P", !s.isEmpty else { return nil }
        var total = 0, digits = ""
        for ch in s {
            if ch.isASCII, ch.isNumber { digits.append(ch); continue }
            if ch == "T", digits.isEmpty { continue }
            guard let size = ["W": 604_800, "D": 86_400, "H": 3_600, "M": 60, "S": 1][ch], digits.count <= 7, let n = Int(digits) else { return nil }
            total += n * size
            // Thirty thousand years. More of these would end the program: the number no longer fits.
            if total > 1_000_000_000_000 { return nil }
            digits = ""
        }
        return digits.isEmpty ? sign * total : nil
    }

    // MARK: zones

    private mutating func zone(_ name: String) -> ICSZone? {
        if let known = knownZones[name] { return known }
        let plain = name.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        var zone = Self.system(plain) ?? ICSZone.windows(plain).flatMap(Self.system)
        if zone == nil, let own = zones[name] ?? zones[plain] { zone = changes(own) }
        // "/citadel.org/20210210_1/Europe/Berlin": some programs put their own name in front.
        var rest = plain.split(separator: "/")[...]
        while zone == nil, rest.count > 1 {
            rest = rest.dropFirst()
            zone = Self.system(rest.joined(separator: "/"))
        }
        knownZones.updateValue(zone, forKey: name)
        return zone
    }

    private static func system(_ name: String) -> ICSZone? {
        // The name comes from a file and may end up in a path inside Foundation.
        guard name.count <= 60, !name.contains(".."), name.first?.isLetter == true,
              name.utf8.allSatisfy({ $0 < 128 && (Character(UnicodeScalar($0)).isLetter || Character(UnicodeScalar($0)).isNumber || "_-+/".utf8.contains($0)) }),
              let zone = TimeZone(identifier: name) else { return nil }
        return .system(zone)
    }

    /// The changes between summer and winter time as the file itself describes them.
    private mutating func changes(_ zone: ICSComponent) -> ICSZone? {
        var out: [(at: Int, from: Int, to: Int)] = []
        // Two changes a year since 1601 are less than a thousand. A share of the budget, as for an event.
        var share = min(budget, 10_000)
        let whole = share
        defer { budget -= whole - max(0, share) }
        for part in zone.children where part.name == "STANDARD" || part.name == "DAYLIGHT" {
            guard let start = part.first("DTSTART").flatMap({ parse($0.value, zone: .utc) }), let second = start.second,
                  let before = offset(part.first("TZOFFSETFROM")), let after = offset(part.first("TZOFFSETTO")) else { return nil }
            var days = [start.day]
            for property in part.all("RRULE") {
                guard let rule = try? RecurrenceRule(property.value, startSecond: second) else { return nil }
                let until = rule.until.flatMap { parse($0, zone: .utc) }?.moment
                guard let all = rule.days(start: start.day, window: start.day...max(start.day, Day.floorDiv(to, 86_400) + 370), budget: &share, isOver: { day in
                    until.map { day * 86_400 + second - before > $0 } ?? false
                }) else { return nil }
                days = all
            }
            out += days.map { ($0 * 86_400 + second - before, before, after) }
            for property in part.all("RDATE") {
                for value in property.value.split(separator: ",") {
                    if let extra = parse(String(value), zone: .utc) { out.append((extra.moment - before, before, after)) }
                }
            }
        }
        return out.isEmpty ? nil : .changes(out.sorted { $0.at < $1.at })
    }

    /// `+0100`, `-0330`.
    private func offset(_ property: ICSProperty?) -> Int? {
        guard let text = property?.value, let sign = text.first, sign == "+" || sign == "-", let n = Int(text.dropFirst().prefix(4)),
              text.count >= 5, n / 100 <= 14, n % 100 < 60 else { return nil }
        return (sign == "-" ? -1 : 1) * (n / 100 * 3_600 + n % 100 * 60)
    }

    // MARK: one event

    private mutating func add(_ event: ICSComponent, id: String, start: Time, length: Int) {
        let begin = start.moment
        // A whole day ends at midnight, also when that day has 23 hours.
        let end = start.second == nil ? local.moment((start.day + length / 86_400) * 86_400) : begin + length
        guard begin < to, end > from || (begin == end && begin >= from) else { return }
        let version = sequence(event)
        let old = found[id]
        if let old, old.version > version { return }
        if old == nil, found.count >= Self.mostEvents { return report("There are more than \(Self.mostEvents) events in this time: some are missing.") }

        let isAllDay = start.second == nil || event.first("X-MICROSOFT-CDO-ALLDAYEVENT")?.value.uppercased() == "TRUE"
        let (guests, ownerSaidNo) = people(event)
        let isOff = ownerSaidNo || isCancelled || event.first("STATUS")?.value.uppercased() == "CANCELLED"
        // As in `JoinLink.find`: what somebody wrote counts before what the calendar added by itself.
        let links = ["URL", "LOCATION", "CONFERENCE", "X-MICROSOFT-SKYPETEAMSMEETINGURL", "X-GOOGLE-CONFERENCE", "DESCRIPTION", "X-ALT-DESC"]
            .flatMap { event.all($0) }.map(\.text)
        let new = CalendarEvent(
            id: id, title: event.first("SUMMARY")?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            start: Date(timeIntervalSince1970: Double(begin)), end: Date(timeIntervalSince1970: Double(end)),
            isAllDay: isAllDay, isDeclined: isOff, guests: guests, joinLink: JoinLink.find(in: links)?.url,
            calendarName: calendarName)
        // A no to an invitation is no new version of it, and the calendar of the team does not know of it. So of two
        // copies of the same version neither counts more.
        if let old, old.version == version { found[id] = (CalendarRules.merged(old.event, new), version) } else { found[id] = (new, version) }
    }

    /// The guests without the owner, and whether the owner declined.
    private func people(_ event: ICSComponent) -> ([Person], Bool) {
        var out: [Person] = [], seen: Set<String> = [], ownerSaidNo = false
        for property in event.all("ATTENDEE") + event.all("ORGANIZER") {
            if ["ROOM", "RESOURCE"].contains(property.parameters["CUTYPE"]?.uppercased()) { continue }
            let address = property.value.trimmingCharacters(in: .whitespaces)
            let mail = address.lowercased().hasPrefix("mailto:") ? String(address.dropFirst(7)) : nil
            let name = property.parameters["CN"]?.trimmingCharacters(in: .whitespaces) ?? ""
            if let mail, owner.contains(mail.lowercased()) {
                if property.parameters["PARTSTAT"]?.uppercased() == "DECLINED" { ownerSaidNo = true }
                continue
            }
            let shown = name.isEmpty ? mail ?? "" : name
            if !shown.isEmpty, seen.insert((mail ?? name).lowercased()).inserted { out.append(Person(name: shown, email: mail)) }
        }
        // Nobody told us who the owner is, and the one person here invited himself: that is the owner alone.
        if owner.isEmpty, out.count == 1, event.first("ORGANIZER") != nil { out = [] }
        return (out, ownerSaidNo)
    }
}
