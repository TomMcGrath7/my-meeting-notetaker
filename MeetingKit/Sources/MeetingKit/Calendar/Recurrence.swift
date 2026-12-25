import Foundation

/// Days as plain numbers, counted from 1 January 1970, in the calendar of iCalendar files (Gregorian).
/// Foundation's `Calendar` would do, but not a hundred thousand times for one file.
enum Day {
    static func number(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }

    static func date(_ number: Int) -> (year: Int, month: Int, day: Int) {
        let n = number + 719_468
        let era = (n >= 0 ? n : n - 146_096) / 146_097
        let dayOfEra = n - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let m = (5 * dayOfYear + 2) / 153
        let month = m < 10 ? m + 3 : m - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, dayOfYear - (153 * m + 2) / 5 + 1)
    }

    /// 0 is Monday.
    static func weekday(_ number: Int) -> Int { floorMod(number + 3, 7) }

    static func inMonth(_ year: Int, _ month: Int) -> Range<Int> {
        number(year, month, 1)..<(month == 12 ? number(year + 1, 1, 1) : number(year, month + 1, 1))
    }

    static func floorDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? a / b : -((-a + b - 1) / b) }
    static func floorMod(_ a: Int, _ b: Int) -> Int { a - floorDiv(a, b) * b }
}

/// The RRULE of an event: how it repeats. Works on days; the time of day is always that of the first
/// one, which is what keeps a meeting at 9:00 at 9:00 when summer time begins.
struct RecurrenceRule {
    enum Frequency: String { case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY" }
    /// Says in the calendar's own words which part cannot be read.
    struct Unreadable: Error { let part: String }

    var frequency: Frequency
    var interval = 1
    var count: Int?
    /// The value of UNTIL as written: a date, or a date with a time.
    var until: String?
    /// `nth` 0 means every one: "MO" is (0, 0), "-1FR" is (-1, 4).
    var byDay: [(nth: Int, weekday: Int)] = []
    var byMonthDay: [Int] = []
    var byMonth: [Int] = []
    var bySetPos: [Int] = []
    var weekStart = 0

    /// `start` is the time of day of the first event: BYHOUR and its like say nothing new when they repeat it.
    init(_ text: String, startSecond: Int?) throws {
        var parts: [(key: String, value: String)] = []
        for part in text.uppercased().split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[1].isEmpty else { throw Unreadable(part: String(part)) }
            parts.append((pair[0], pair[1]))
        }
        guard let name = parts.first(where: { $0.key == "FREQ" })?.value else { throw Unreadable(part: "no FREQ") }
        guard let frequency = Frequency(rawValue: name) else { throw Unreadable(part: "FREQ=\(name)") }
        self.frequency = frequency

        for (key, value) in parts {
            let unreadable = Unreadable(part: "\(key)=\(value)")
            func numbers(_ range: ClosedRange<Int>, negative: Bool = false) throws -> [Int] {
                try value.split(separator: ",").map {
                    guard let n = Int($0), n != 0 || range.contains(0), range.contains(negative ? abs(n) : n) else { throw unreadable }
                    return n
                }
            }
            func isStart(_ unit: Int, _ size: Int) -> Bool { startSecond.map { value == "\($0 / unit % size)" || value == "0\($0 / unit % size)" } ?? false }
            switch key {
            case "FREQ": break
            case "INTERVAL":
                guard let n = Int(value), (1...100_000).contains(n) else { throw unreadable }
                interval = n
            case "COUNT":
                guard let n = Int(value), n > 0 else { throw unreadable }
                count = n
            case "UNTIL": until = value
            case "WKST":
                guard let day = Self.weekday(value[...]) else { throw unreadable }
                weekStart = day
            case "BYMONTH": byMonth = try numbers(1...12)
            case "BYMONTHDAY": byMonthDay = try numbers(1...31, negative: true)
            case "BYSETPOS": bySetPos = try numbers(1...366, negative: true)
            case "BYDAY":
                byDay = try value.split(separator: ",").map { part in
                    guard let day = Self.weekday(part.suffix(2)) else { throw unreadable }
                    let nth = part.dropLast(2)
                    if nth.isEmpty { return (0, day) }
                    guard let n = Int(nth), n != 0, abs(n) <= 53 else { throw unreadable }
                    return (n, day)
                }
            case "BYHOUR" where isStart(3_600, 24): break
            case "BYMINUTE" where isStart(60, 60): break
            case "BYSECOND" where isStart(1, 60): break
            case "RSCALE" where value == "GREGORIAN": break
            case "SKIP" where value == "OMIT": break
            default: throw unreadable
            }
        }
        // "The second Monday" of a day or a week means nothing, and a week has no 31st.
        if frequency == .daily || frequency == .weekly, byDay.contains(where: { $0.nth != 0 }) { throw Unreadable(part: text) }
        if frequency == .weekly, !byMonthDay.isEmpty { throw Unreadable(part: text) }
        // A year with weekdays counted from its start and days of the month at once: nobody writes that.
        if frequency == .yearly, byMonth.isEmpty, !byMonthDay.isEmpty, byDay.contains(where: { $0.nth != 0 }) { throw Unreadable(part: text) }
    }

    private static func weekday(_ s: Substring) -> Int? { ["MO", "TU", "WE", "TH", "FR", "SA", "SU"].firstIndex(of: String(s)) }

    /// The days within `window` on which the event takes place, `start` included, which always counts as the
    /// first one. `isOver` says whether a day lies after UNTIL. Every step costs one from `budget`; nil when it
    /// ran out, so that no file can keep the app busy.
    func days(start: Int, window: ClosedRange<Int>, budget: inout Int, isOver: (Int) -> Bool) -> [Int]? {
        var found = window.contains(start) ? [start] : []
        var seen = 1
        // Counting has to begin at the start; everything else can begin where the window does.
        var step = count == nil ? firstStep(start: start, before: window.lowerBound) : 0
        while true {
            let period = period(step, start: start)
            if period.lowerBound > window.upperBound { return found }
            let days = candidates(in: period, start: start)
            budget -= 1 + days.count
            if budget < 0 { return nil }
            for day in days where day > start {
                seen += 1
                if let count, seen > count { return found }
                if isOver(day) || day > window.upperBound { return found }
                if day >= window.lowerBound { found.append(day) }
            }
            step += interval
        }
    }

    /// A step a little before `day`, and one that INTERVAL really lands on.
    private func firstStep(start: Int, before day: Int) -> Int {
        guard day > start else { return 0 }
        let (a, b) = (Day.date(start), Day.date(day))
        let steps: Int
        switch frequency {
        case .daily: steps = day - start
        case .weekly: steps = (day - start) / 7
        case .monthly: steps = (b.year - a.year) * 12 + b.month - a.month
        case .yearly: steps = b.year - a.year
        }
        return max(0, (steps / interval - 1) * interval)
    }

    /// The day, week, month or year that is `step` after the one with the start.
    private func period(_ step: Int, start: Int) -> Range<Int> {
        let d = Day.date(start)
        switch frequency {
        case .daily: return (start + step)..<(start + step + 1)
        case .weekly:
            let monday = start - Day.floorMod(Day.weekday(start) - weekStart, 7) + step * 7
            return monday..<(monday + 7)
        case .monthly:
            let month = d.year * 12 + d.month - 1 + step
            return Day.inMonth(Day.floorDiv(month, 12), Day.floorMod(month, 12) + 1)
        case .yearly: return Day.number(d.year + step, 1, 1)..<Day.number(d.year + step + 1, 1, 1)
        }
    }

    private func candidates(in period: Range<Int>, start: Int) -> [Int] {
        var days: [Int]
        switch frequency {
        case .daily:
            days = [period.lowerBound].filter {
                let d = Day.date($0), length = Day.inMonth(d.year, d.month).count
                return isInMonth($0) && (byDay.isEmpty || byDay.contains { $0.weekday == Day.weekday(period.lowerBound) })
                    && (byMonthDay.isEmpty || byMonthDay.contains(d.day) || byMonthDay.contains(d.day - length - 1))
            }
        case .weekly:
            let wanted = byDay.isEmpty ? [Day.weekday(start)] : byDay.map(\.weekday)
            days = period.filter { wanted.contains(Day.weekday($0)) && isInMonth($0) }
        case .monthly:
            days = isInMonth(period.lowerBound) ? inMonth(period, start: start) : []
        case .yearly:
            let year = Day.date(period.lowerBound).year
            if byMonth.isEmpty, byMonthDay.isEmpty, !byDay.isEmpty {
                days = weekdays(in: period)
            } else {
                // RFC 5545, 3.3.10: a month that the rule does not name is that of the start. "BYMONTHDAY=1" alone is one
                // day a year, not twelve.
                let months = byMonth.isEmpty ? [Day.date(start).month] : byMonth
                days = months.flatMap { inMonth(Day.inMonth(year, $0), start: start) }
            }
        }
        days = Array(Set(days)).sorted()
        guard !bySetPos.isEmpty else { return days }
        return Set(bySetPos.map { $0 > 0 ? $0 - 1 : days.count + $0 }).sorted().filter(days.indices.contains).map { days[$0] }
    }

    private func isInMonth(_ day: Int) -> Bool { byMonth.isEmpty || byMonth.contains(Day.date(day).month) }

    private func inMonth(_ month: Range<Int>, start: Int) -> [Int] {
        guard byDay.isEmpty || !byMonthDay.isEmpty else { return weekdays(in: month) }
        // The 31st in a month without one does not take place; it does not move to the 1st.
        let days = (byMonthDay.isEmpty ? [Day.date(start).day] : byMonthDay)
            .map { $0 > 0 ? month.lowerBound + $0 - 1 : month.upperBound + $0 }.filter(month.contains)
        if byDay.isEmpty { return days }
        let allowed = Set(weekdays(in: month))
        return days.filter(allowed.contains)
    }

    /// BYDAY within a month or a year: every Monday, the second Tuesday, the last Friday.
    private func weekdays(in period: Range<Int>) -> [Int] {
        byDay.flatMap { nth, weekday -> [Int] in
            let first = period.lowerBound + Day.floorMod(weekday - Day.weekday(period.lowerBound), 7)
            let all = Array(stride(from: first, to: period.upperBound, by: 7))
            if nth == 0 { return all }
            let i = nth > 0 ? nth - 1 : all.count + nth
            return all.indices.contains(i) ? [all[i]] : []
        }
    }
}
