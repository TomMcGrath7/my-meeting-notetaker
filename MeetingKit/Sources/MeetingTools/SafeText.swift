import Foundation

/// Text from calendars, transcripts and models on its way to a terminal. A control character in it could
/// clear the screen, change the window's title or make one text look like another.
enum SafeText {
    /// On one line.
    static func line(_ s: String) -> String {
        text(s).split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
    }

    /// With its line ends and tabs.
    static func text(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !isUnsafe($0) }))
    }

    /// JSON loses nothing: what a terminal could trip over is written as `\u009b`. Such characters can only
    /// be inside of strings, since JSON itself is plain ASCII.
    static func json(_ s: String) -> String {
        var out = ""
        for scalar in s.unicodeScalars {
            if scalar != "\n", isUnsafe(scalar) {
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// An error the way a person reads it. Those of this package are sentences already. Those of the system are not:
    /// written out they show their insides, and their text does not say which file it is about.
    static func sentence(_ error: Error) -> String {
        let e = error as NSError
        guard [NSCocoaErrorDomain, NSPOSIXErrorDomain].contains(e.domain) else { return "\(error)" }
        let path = e.userInfo[NSFilePathErrorKey] as? String ?? (e.userInfo[NSURLErrorKey] as? URL)?.path
        return (path.map { "\($0): " } ?? "") + e.localizedDescription
    }

    private static func isUnsafe(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0..<0x20, 0x7F..<0xA0: true  // Escape, bell, backspace, and the 8-bit forms of the same.
        case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x061C: true  // Turns the direction of the text round.
        case 0x2028, 0x2029, 0xFEFF: true
        default: false
        }
    }
}

/// `1 line`, `2 lines`
func several(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

/// Dates and times the way they are typed and shown, always in the owner's time zone.
struct Clockwork: Sendable {
    let timeZone: TimeZone
    let now: @Sendable () -> Date

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c
    }

    /// `2026-12-24 14:00`
    func show(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        func pad(_ n: Int?, _ width: Int = 2) -> String {
            let s = String(n ?? 0)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        return "\(pad(c.year, 4))-\(pad(c.month))-\(pad(c.day)) \(pad(c.hour)):\(pad(c.minute))"
    }

    /// `14:00:07`
    func second(_ date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute, .second], from: date)
        return [c.hour, c.minute, c.second].map { ($0 ?? 0) < 10 ? "0\($0 ?? 0)" : "\($0 ?? 0)" }.joined(separator: ":")
    }

    /// `today`, `yesterday`, `2026-12-24`, `2026-12-24 14:00` or a full ISO time. A day on its own means its
    /// beginning, and as the end of a period the whole day.
    func moment(_ text: String, isEnd: Bool = false) throws -> Date {
        let text = text.trimmingCharacters(in: .whitespaces)
        let today = calendar.startOfDay(for: now())
        func edge(_ day: Date) -> Date { isEnd ? calendar.date(byAdding: .day, value: 1, to: day) ?? day : day }
        switch text.lowercased() {
        case "today": return edge(today)
        case "yesterday": return edge(calendar.date(byAdding: .day, value: -1, to: today) ?? today)
        default: break
        }
        if let exact = ISO8601DateFormatter().date(from: text) { return exact }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "T" })
        let day = (parts.first ?? "").split(separator: "-", omittingEmptySubsequences: false).map { $0.allSatisfy(\.isNumber) ? Int($0) : nil }
        if (1...2).contains(parts.count), day.count == 3, let y = day[0], let m = day[1], let d = day[2] {
            var wanted = DateComponents(year: y, month: m, day: d)
            if parts.count == 2 {
                let time = parts[1].split(separator: ":", omittingEmptySubsequences: false).map { $0.allSatisfy(\.isNumber) ? Int($0) : nil }
                if time.count == 2, let h = time[0], let min = time[1], h < 24, min < 60 { (wanted.hour, wanted.minute) = (h, min) } else { wanted.year = nil }
            }
            // The 31st of February would quietly become a day in March.
            if wanted.year != nil, let date = calendar.date(from: wanted),
               calendar.dateComponents([.year, .month, .day], from: date) == DateComponents(year: y, month: m, day: d) {
                return parts.count == 2 ? date : edge(date)
            }
        }
        throw ToolProblem("\"\(text)\" is not a date. Write it like 2026-12-24, \"2026-12-24 14:00\", today or yesterday.")
    }

    /// `90`, `1:30` or `1:02:03`: seconds from the start of a recording.
    static func seconds(_ text: String) throws -> Double {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ $0.map { $0 >= 0 && $0.isFinite } ?? false }) else {
            throw ToolProblem("\"\(text)\" is not a time in a recording. Write it like 12:30, 1:02:03 or 750 (seconds).")
        }
        return parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
    }
}

/// Something that did not work, in a sentence for the person or the agent who asked.
struct ToolProblem: Error, Equatable, CustomStringConvertible, LocalizedError {
    let description: String
    init(_ sentence: String) { description = sentence }
    var errorDescription: String? { description }
}
