import Foundation

/// What to look for, as a person types it, and where.
public struct SearchQuery: Equatable, Sendable {
    /// Words and `"a phrase"`. The last word may be the beginning of one. Case and accents do not matter.
    public var text: String
    /// Meetings that began at or after `from`, and before `until`.
    public var from: Date?
    public var until: Date?
    /// Part of the name of a guest or a speaker.
    public var person: String?
    /// Part of the name of the app the call ran in.
    public var app: String?
    public var limit: Int
    /// How many results to leave out, for the next page.
    public var offset: Int
    /// So that one long meeting does not fill the list. `SearchHit.moreInMeeting` tells what is left out.
    public var perMeeting: Int

    public init(_ text: String, from: Date? = nil, until: Date? = nil, person: String? = nil, app: String? = nil,
                limit: Int = 20, offset: Int = 0, perMeeting: Int = 3) {
        self.text = text
        self.from = from
        self.until = until
        self.person = person
        self.app = app
        self.limit = max(1, limit)
        self.offset = max(0, offset)
        self.perMeeting = max(1, perMeeting)
    }

    /// Nobody types more, and a pasted page would keep the machine busy for minutes.
    static let mostTerms = 32, mostCharacters = 2000

    /// The words and phrases as SQLite's full text search wants them, each in quotes, so that nothing in
    /// them can be read as an operator.
    var terms: [String] {
        var out: [String] = [], rest = text.prefix(Self.mostCharacters)
        func add(_ words: some StringProtocol, open: Bool) {
            // Only letters and digits are indexed: a dash on its own would match nothing.
            let clean = String(String.UnicodeScalarView(words.unicodeScalars.filter { $0 != "\"" && $0.properties.generalCategory != .control }))
            guard clean.unicodeScalars.contains(where: Self.isIndexed) else { return }
            var forms = [clean]
            // The index folds "ü" to "u" by itself, but not "ß", which half of the keyboards do not have. So every
            // "ss" may be one: of the two in "Wasserstrasse" only the second is. The first three are tried both ways.
            let parts = clean.lowercased().replacingOccurrences(of: "ß", with: "ss").components(separatedBy: "ss")
            if parts.count > 1 {
                var spelled = [parts[0]]
                for (i, part) in parts.dropFirst().enumerated() {
                    let signs = i < 3 ? ["ss", "ß"] : ["ss"]
                    spelled = signs.flatMap { sign in spelled.map { "\($0)\(sign)\(part)" } }
                }
                forms += spelled.filter { $0 != clean }
            }
            // An accent may be a character of its own behind its letter.
            let last = clean.unicodeScalars.last { $0.properties.generalCategory != .nonspacingMark }.map(Self.isIndexed) ?? false
            let quoted = forms.map { "\"\($0)\"\(open && last ? "*" : "")" }
            let term = quoted.count == 1 ? quoted[0] : "(\(quoted.joined(separator: " OR ")))"
            if !out.contains(term) { out.append(term) }
        }
        while !rest.isEmpty, out.count < Self.mostTerms {
            if rest.first?.isWhitespace == true { rest.removeFirst(); continue }
            if let quote = rest.first, "\"“”„«»".contains(quote) {
                rest.removeFirst()
                let end = rest.firstIndex { "\"“”«»".contains($0) } ?? rest.endIndex
                add(rest[..<end], open: false)
                rest = rest[end...].dropFirst()
            } else {
                let end = rest.firstIndex { $0.isWhitespace || "\"“”„«»".contains($0) } ?? rest.endIndex
                add(rest[..<end], open: end == rest.endIndex)
                rest = rest[end...]
            }
        }
        return out
    }

    /// What the tokenizer of the index takes for part of a word.
    private static func isIndexed(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber, .privateUse: true
        default: false
        }
    }
}

public struct SearchHit: Equatable, Sendable {
    public enum Place: String, Codable, Sendable { case title, people, transcript, summary, notes }

    public var meeting: MeetingID
    public var title: String
    public var start: Date
    public var place: Place
    /// The number of the transcript line, its time in the recording and who spoke; only for `transcript`.
    public var line: Int?
    public var time: Double?
    public var speaker: String?
    public var pieces: [Piece]
    /// Matches in this meeting that are not in the list.
    public var moreInMeeting = 0

    /// The text around the match, cut where the match begins and ends.
    public struct Piece: Equatable, Sendable {
        public var text: String
        public var isMatch: Bool
    }

    /// The text around the match, with marks of your choice: `snippet("**", "**")`.
    public func snippet(_ open: String = "", _ close: String = "") -> String {
        pieces.map { $0.isMatch ? open + $0.text + close : $0.text }.joined()
    }
}

public struct SearchResults: Equatable, Sendable {
    public var hits: [SearchHit] = []
    /// There are more: ask again with a higher `offset`.
    public var more = false
    /// False when no meeting holds all of the words, and these hold only some.
    public var hasAllWords = true
    /// Plain sentences about what was not searched.
    public var problems: [String] = []
}
