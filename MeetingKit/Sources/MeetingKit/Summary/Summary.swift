import Foundation

/// What a summary says. `lines` are always numbers of transcript lines that exist.
public struct Summary: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var text: String
        public var lines: [Int]
    }

    public struct Action: Equatable, Sendable {
        /// Nil when nobody in particular took it on, or when the model named somebody who is not in the meeting.
        public var who: String?
        /// The name is only a guess, because the lines are marked as not certain.
        public var isUnsure = false
        public var what: String
        /// As it was said: "Friday". Nil when no date was named.
        public var due: String?
        public var lines: [Int]
    }

    public var about = ""
    public var decisions: [Item] = []
    public var actions: [Action] = []
    public var questions: [Item] = []
    /// What the notes on a part hold and the final answer does not, and what stood outside of the form.
    public var alsoNoted: [Item] = []
    /// The model's own words, when they did not have the form that was asked for.
    public var plain: String?
    /// How many pointers to lines that do not exist were taken out.
    public var removedPointers = 0
    /// Names that are neither in the transcript nor on the guest list, and were taken out.
    public var removedNames: [String] = []
    /// What looks like a name in the text and was never said. It stays where it is, and the reader is told.
    public var unheardNames: [String] = []
    /// Why it is not certain that the model read all of the meeting: see `ModelReply.doubt`.
    public var doubts: [String] = []
    /// What the reader must know about how this was made, in plain sentences.
    public var notices: [String] = []
    /// The whole transcript, when it was too short to summarise.
    public var tooShort: [TranscriptLine]?

    public init() {}

    var isEmpty: Bool { about.isEmpty && decisions.isEmpty && actions.isEmpty && questions.isEmpty && plain == nil }

    /// Every statement with the lines it rests on, whatever it is.
    var items: [Item] {
        decisions + actions.map { a in
            Item(text: (a.who.map { "\($0)\(a.isUnsure ? " (speaker not certain)" : ""): " } ?? "") + a.what + (a.due.map { " (\($0))" } ?? ""), lines: a.lines)
        } + questions + alsoNoted
    }

    /// An answer without the form, line by line.
    var plainItems: [Item] {
        (plain ?? "").split(whereSeparator: \.isNewline).filter { !words(String($0)).isEmpty }.map { row in
            Item(text: SummaryReply.withoutBullet(SummaryReply.withoutPointers(String(row))), lines: SummaryReply.pointers(in: String(row)).flatMap(\.1))
        }
    }

    /// Which of `items` are not among `kept`. One kept item stands for one item with the same line, the closest
    /// in words first: two things said in one line are two things.
    static func missing(_ items: [Item], in kept: [Item]) -> [Item] {
        let own = items.map { Set(words($0.text)) }, others = kept.map { Set(words($0.text)) }
        var pairs: [(item: Int, other: Int, common: Double)] = []
        for (i, a) in items.enumerated() {
            for (k, b) in kept.enumerated() {
                let common = Double(own[i].intersection(others[k]).count) / Double(max(1, own[i].union(others[k]).count))
                // An item that lost its line on the way can only be known by its words.
                if !Set(a.lines).isDisjoint(with: b.lines) || (a.lines.isEmpty || b.lines.isEmpty) && common > 0.5 { pairs.append((i, k, common)) }
            }
        }
        var found = Set<Int>(), used = Set<Int>()
        for p in pairs.sorted(by: { ($1.common, $0.item, $0.other) < ($0.common, $1.item, $1.other) }) where !found.contains(p.item) && !used.contains(p.other) {
            found.insert(p.item)
            used.insert(p.other)
        }
        return items.indices.filter { !found.contains($0) }.map { items[$0] }
    }

    /// `summary.md`. What is missing or doubtful comes first, because a reader stops early.
    func markdown(_ meeting: Meeting, _ lines: [TranscriptLine], _ language: MeetingLanguage) -> String {
        let headings = language.headings
        let starts = Dictionary(lines.map { ($0.id, $0.start) }, uniquingKeysWith: { a, _ in a })
        func source(_ ids: [Int]) -> String {
            guard let first = ids.first else { return " [?]" }
            return " [\(ids.map(String.init).joined(separator: ", "))]" + (starts[first].map { " \(clock($0))" } ?? "")
        }
        func section(_ title: String, _ rows: [String]) -> String {
            rows.isEmpty ? "" : "\n## \(title)\n\n" + rows.map { "- \($0)\n" }.joined()
        }

        var out = "# \(Self.harmless(meeting.title))\n\n"
        let notes = meeting.problems + Self.holes(lines) + notices + ownNotices
        if !notes.isEmpty { out += notes.map { "> Note: \(Self.harmless($0))\n" }.joined() + "\n" }
        if let tooShort {
            if tooShort.isEmpty { return out + "Nothing was said that could be summarised.\n" }
            return out + "Too little was said for a summary. This is all of it:\n\n" + tooShort.map {
                "- \(Self.harmless($0.speaker))\($0.unsure ? " (speaker not certain)" : ""): \(Self.harmless($0.text))\(source([$0.id]))\n"
            }.joined()
        }
        let also = section(headings.alsoNoted, alsoNoted.map { Self.harmless($0.text) + source($0.lines) })
        if let plain {
            return out + plain.split(whereSeparator: \.isNewline).map { Self.harmless(String($0)) }.filter { !$0.isEmpty }
                .joined(separator: "\n\n") + "\n" + also
        }
        if !about.isEmpty { out += Self.harmless(about) + "\n" }
        out += section(headings.decisions, decisions.map { Self.harmless($0.text) + source($0.lines) })
        out += section(headings.actions, actions.map { a in
            var row = "[ ] "
            if let who = a.who { row += "**\(Self.harmless(who))**\(a.isUnsure ? " (speaker not certain)" : ""): " }
            row += Self.harmless(a.what)
            if let due = a.due {
                let said = Self.harmless(due)
                row += fold(said).hasPrefix(fold(headings.by) + " ") ? " (\(said))" : " (\(headings.by) \(said))"
            }
            return row + source(a.lines)
        })
        return out + section(headings.questions, questions.map { Self.harmless($0.text) + source($0.lines) }) + also
    }

    private var ownNotices: [String] {
        var out = doubts
        if plain != nil { out.append("The model did not keep to the form it was asked for. This is what it wrote, unsorted.") }
        if removedPointers > 0 {
            out.append("The model pointed to transcript lines that do not exist (\(removedPointers) time\(removedPointers == 1 ? "" : "s")). Those pointers were removed.")
        }
        if !removedNames.isEmpty {
            out.append("The model named somebody who is neither in the transcript nor on the guest list: \(removedNames.joined(separator: ", ")). The name was removed.")
        }
        if !unheardNames.isEmpty {
            let more = unheardNames.count > 10 ? " and \(unheardNames.count - 10) more" : ""
            out.append("These look like names, but nobody said them and they are not on the guest list: \(unheardNames.prefix(10).joined(separator: ", "))\(more). Check them.")
        }
        let without = decisions.filter(\.lines.isEmpty).count + actions.filter(\.lines.isEmpty).count + questions.filter(\.lines.isEmpty).count
        if without > 0 { out.append("\(without) item\(without == 1 ? "" : "s") marked [?] name\(without == 1 ? "s" : "") no line of the transcript. Check before relying on \(without == 1 ? "it" : "them").") }
        if !alsoNoted.isEmpty { out.append("Under the last heading stands what the model noted on the way but did not list in the end, or wrote outside of the form.") }
        return out
    }

    /// The stretches without text, in one sentence. The first ten by time, the rest as a number.
    private static func holes(_ lines: [TranscriptLine]) -> [String] {
        let holes = lines.filter { $0.missing != nil }
        guard !holes.isEmpty else { return [] }
        let named = holes.prefix(10).map { "\(clock($0.start)) to \(clock($0.end)) (\($0.missing ?? ""))" }.joined(separator: ", ")
        let more = holes.count > 10 ? " and \(holes.count - 10) more" : ""
        return ["Not transcribed, so not in this summary: \(named)\(more)."]
    }

    /// Text of a model or a meeting inside a Markdown file: one line that cannot become a heading, and
    /// nothing that makes a viewer fetch a picture from the internet.
    static func harmless(_ s: String) -> String {
        var out = one(s)
        while let first = out.first, "#>".contains(first) { out = String(out.dropFirst()).trimmingCharacters(in: .whitespaces) }
        var result = ""
        var last: Character?
        for ch in out {
            // All of them: with one taken out, "!![" would become "![".
            if ch == "[" { while result.last == "!" { result.removeLast() } }
            if last == "<", ch.isLetter || "/!?".contains(ch) { result.append(" ") }
            result.append(ch)
            last = ch
        }
        return result
    }
}
