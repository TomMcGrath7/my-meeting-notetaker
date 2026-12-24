import Foundation
import MeetingKit

/// The meetings as the command line and the MCP server show them. Reads only.
struct Library: Sendable {
    let store: MeetingStore
    let index: SearchIndex
    let clock: Clockwork

    // MARK: which meeting

    /// An id, a part of one that fits a single meeting, or `last`.
    func meeting(_ text: String) throws -> Meeting {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { throw ToolProblem("No meeting was named. Give an id, a part of one, or \"last\".") }
        if text.lowercased() == "last" {
            for id in try store.ids() { if let m = try load(id) { return m } }
            throw ToolProblem("There are no meetings yet in \(store.root.path).")
        }
        let ids = try store.ids()
        // Whole ids first, and only names the store itself has listed: a path can never be one.
        if let id = ids.first(where: { $0.rawValue == text }), let m = try load(id) { return m }
        let wanted = Self.fold(text)
        var fitting = ids.filter { Self.fold($0.rawValue).contains(wanted) }
        // A title may have changed since the folder got its name.
        if fitting.isEmpty { fitting = try store.list().meetings.filter { Self.fold($0.title).contains(wanted) }.map(\.id) }
        if fitting.count > 1 {
            let some = fitting.prefix(5).map { "\"\($0)\"" }.joined(separator: ", ")
            throw ToolProblem("\"\(text)\" fits \(fitting.count) meetings: \(some)\(fitting.count > 5 ? ", ..." : ""). Give more of the name.")
        }
        guard let id = fitting.first, let m = try load(id) else { throw ToolProblem("No meeting fits \"\(text)\".") }
        return m
    }

    /// Nil for a folder that is no meeting (yet).
    private func load(_ id: MeetingID) throws -> Meeting? {
        do { return try store.load(id) } catch StoreError.noSuchMeeting { return nil }
    }

    /// The newest call that is being recorded now.
    func running() throws -> Meeting? {
        // Only the newest few: a call that runs now did not begin before many others.
        for id in try store.ids().prefix(20) {
            if let m = try? store.load(id), m.state == .recording { return m }
        }
        return nil
    }

    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    // MARK: lists

    struct Filter: Sendable {
        var from: Date?
        var until: Date?
        var person: String?
        var app: String?
        var title: String?
        /// The last meeting of the page before.
        var after: String?
        var limit = 20
    }

    struct Page: Sendable {
        var meetings: [Meeting]
        var more: Bool
        var broken: [String]
    }

    func list(_ filter: Filter) throws -> Page {
        let all = try store.list()
        func has(_ whole: String, _ part: String?) -> Bool { part.map { whole.isEmpty ? $0.isEmpty : Self.fold(whole).contains(Self.fold($0)) } ?? true }
        var meetings = all.meetings.filter { m in
            (filter.from.map { m.start >= $0 } ?? true) && (filter.until.map { m.start < $0 } ?? true) && has(m.title, filter.title)
                && has(m.app ?? "", filter.app) && has(m.people.map { "\($0.name) \($0.email ?? "")" }.joined(separator: "\n"), filter.person)
        }
        if let after = filter.after {
            guard let i = meetings.firstIndex(where: { $0.id.rawValue == after }) else {
                throw ToolProblem("The page after \"\(after)\" cannot be found any more. Start again from the first page.")
            }
            meetings.removeFirst(i + 1)
        }
        return Page(meetings: Array(meetings.prefix(filter.limit)), more: meetings.count > filter.limit, broken: all.broken.map(\.description))
    }

    // MARK: what is shown

    struct Info: Encodable, Sendable {
        var id: String
        var title: String
        var start: Date
        var end: Date?
        var minutes: Int?
        var state: String
        var app: String?
        var people: [Person]
        var madeBy: [String: String]
        var problems: [String]
        var folder: String
        /// Which of the files are there: "transcript", "summary", "notes", "audio".
        var has: [String]
    }

    func info(_ m: Meeting) throws -> Info {
        let files = try store.files(m.id), fm = FileManager.default
        func isThere(_ url: URL) -> Bool { ((try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0) > 0 }
        let audio = [AudioChannel.me, .them, .mixed].contains { isThere(files.audio($0)) }
        let has = [("transcript", isThere(files.transcript)), ("summary", isThere(files.summary)), ("notes", isThere(files.notes)), ("audio", audio)]
        return Info(id: m.id.rawValue, title: m.title, start: m.start, end: m.end, minutes: m.end.map { Int(($0.timeIntervalSince(m.start) / 60).rounded()) },
                    state: m.state.rawValue, app: m.app, people: m.people, madeBy: m.madeBy, problems: m.problems, folder: files.folder.path,
                    has: has.filter(\.1).map(\.0))
    }

    /// A meeting in a few lines of text.
    func describe(_ info: Info) -> String {
        var out = "\(SafeText.line(info.title))\n  id:      \(SafeText.line(info.id))\n  start:   \(clock.show(info.start))\n"
        if let end = info.end { out += "  end:     \(clock.show(end)) (\(info.minutes ?? 0) min)\n" }
        out += "  state:   \(info.state)\n"
        if let app = info.app { out += "  app:     \(SafeText.line(app))\n" }
        if !info.people.isEmpty {
            out += "  people:  \(info.people.map { p in SafeText.line(p.name) + (p.email.map { " <\(SafeText.line($0))>" } ?? "") }.joined(separator: ", "))\n"
        }
        for (what, who) in info.madeBy.sorted(by: { $0.key < $1.key }) { out += "  \(SafeText.line(what)) made by \(SafeText.line(who))\n" }
        out += "  files:   \(info.has.isEmpty ? "none yet" : info.has.joined(separator: ", "))\n  folder:  \(SafeText.line(info.folder))\n"
        for problem in info.problems { out += "  note:    \(SafeText.line(problem))\n" }
        return out
    }

    /// `[12] 02:03 Anna: text`, the number being the one summaries point to.
    static func show(_ line: TranscriptLine) -> String {
        if let why = line.missing { return "[\(line.id)] \(MeetingKit.clock(line.start)) to \(MeetingKit.clock(line.end)) was not transcribed: \(SafeText.line(why))" }
        return "[\(line.id)] \(MeetingKit.clock(line.start)) \(SafeText.line(line.speaker))\(line.unsure ? " (speaker not certain)" : ""): \(SafeText.line(line.text))"
    }

    struct Hit: Encodable, Sendable {
        var id: String
        var title: String
        var start: Date
        /// "title", "people", "transcript", "summary" or "notes".
        var place: String
        var line: Int?
        var time: String?
        var speaker: String?
        /// The matches are between `**`.
        var snippet: String
        var moreInMeeting: Int
    }

    static func hit(_ h: SearchHit) -> Hit {
        Hit(id: h.meeting.rawValue, title: h.title, start: h.start, place: h.place.rawValue, line: h.line, time: h.time.map(MeetingKit.clock),
            speaker: h.speaker, snippet: h.snippet("**", "**"), moreInMeeting: h.moreInMeeting)
    }

    /// Search results as text, two lines for each.
    static func show(_ hits: [SearchHit], _ open: String = "**", _ close: String = "**") -> String {
        hits.map { h in
            var place = h.place.rawValue
            if let line = h.line, let time = h.time { place = "[\(line)] \(MeetingKit.clock(time)) \(SafeText.line(h.speaker ?? ""))" }
            let text = h.pieces.map { $0.isMatch ? open + SafeText.line($0.text) + close : SafeText.line($0.text) }.joined()
            return "\(SafeText.line(h.meeting.rawValue))\n    \(place): \(text)\n"
                + (h.moreInMeeting > 0 ? "    (\(h.moreInMeeting) more in this meeting)\n" : "")
        }.joined()
    }
}
