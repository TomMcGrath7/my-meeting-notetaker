import Foundation

/// Finds the other side's words in the owner's microphone. With loudspeakers the microphone hears the
/// call too, so everything the others say would stand in the transcript twice, once under the owner's
/// name.
///
/// The rule behind every decision: a line is only dropped when it holds nothing but what the other side said
/// at that very moment, and not before the other side said it. One word may differ, since a recogniser hears
/// a name through a loudspeaker differently, but not the first or the last. Anything more may be the owner's
/// own, and then the line stays, marked as unsure.
public enum EchoFilter {
    public enum Verdict: Sendable, Equatable {
        /// The owner's own words.
        case own
        /// Nothing but the other side.
        case echo
        /// Some of both, or not to be decided.
        case doubtful
    }

    /// Text with its time, from either side. `words` may be empty when the engine gives no word times.
    public struct Speech: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var text: String
        public var words: [Word]
        public init(start: Double, end: Double, text: String, words: [Word] = []) {
            self.start = start
            self.end = end
            self.text = text
            self.words = words
        }
    }

    /// How much later than the call the microphone may have a word: the way through the loudspeaker and
    /// the room, and that two passes of a recogniser put the same word at slightly different times.
    static let latest = 1.2
    /// Words of both sides this much the other way round still count as the same words, but no longer as an
    /// echo: a microphone cannot hear a word before the Mac has played it. The other side then has the
    /// owner's voice, from somebody in the same room or a loudspeaker over there.
    static let earliest = -0.5
    /// Word times come in steps of this size, so an echo may seem to be so much too early.
    static let step = 0.08

    public static func judge(_ mine: Speech, against theirs: [Speech]) -> Verdict {
        let near = theirs.filter { $0.end > mine.start - latest - 1 && $0.start < mine.end - earliest + 1 }
        let a = tokens(mine), b = near.flatMap(tokens).sorted { $0.start < $1.start }
        guard !a.isEmpty, !b.isEmpty else { return .own }
        let match = align(a, b)

        let same = match.enumerated().compactMap { i, m in m.kind == .same ? (i, m.index) : nil }
        guard let first = same.first, let last = same.last else { return .own }
        // Somebody who repeats a sentence starts after it. An echo starts while it is still spoken.
        let delays = same.map { a[$0.0].start - b[$0.1].start }.sorted()
        let delay = delays[delays.count / 2]
        let stretch = b[last.1].end - b[first.1].start
        let allowed = min(a.count < 6 ? 0.5 : latest, max(0.4, 0.8 * stretch))
        // Too early gets no slack: with times that are only roughly known, who was first is not known either.
        let atOnce = delay >= -step && delay <= allowed + slack(a[0], b[first.1])

        // "Yes" and "Yes" at the same moment: an echo, or both of them. Nobody can tell.
        if a.count < 3 || a.reduce(0, { $0 + $1.text.count }) < 8 {
            return same.count == a.count && atOnce ? .doubtful : .own
        }
        let extra = match.contains { $0.kind == .extra }
        // The word that may differ is never the first or the last, where a "no" of the owner stands, also
        // when it sounds like theirs. Two are the owner talking over it.
        let edges = match.first?.kind == .same && match.last?.kind == .same
        if !extra, edges, a.count - same.count <= 1, same.count * 4 >= a.count * 3 {
            if atOnce { return .echo }
            return a[0].start < b[last.1].end ? .doubtful : .own
        }
        var run = 0, longest = 0
        for m in match { run = m.kind == .same ? run + 1 : 0; longest = max(longest, run) }
        return longest >= 3 && atOnce ? .doubtful : .own
    }

    /// The same for a whole transcript, for example the careful one after a call. Says how many lines
    /// were left out.
    public static func clean(_ lines: [TranscriptLine]) -> (lines: [TranscriptLine], dropped: Int) {
        let theirs = lines.filter { $0.channel == .them && $0.missing == nil }
            .map { Speech(start: $0.start, end: $0.end, text: $0.text) }
        var out: [TranscriptLine] = []
        for var line in lines {
            if line.channel == .me, line.missing == nil {
                switch judge(Speech(start: line.start, end: line.end, text: line.text), against: theirs) {
                case .echo: continue
                case .doubtful: line.unsure = true
                case .own: break
                }
            }
            out.append(line)
        }
        return (out, lines.count - out.count)
    }

    // MARK: words

    struct Token {
        var text: String
        var start: Double
        var end: Double
        /// How far off the time may be: 0 when the engine gave it, more when it was spread over a line.
        var blur: Double
    }

    /// Words as they can be compared: no case, accents or marks. Scripts without spaces give one token
    /// per character.
    static func tokens(_ s: Speech) -> [Token] {
        if !s.words.isEmpty {
            return s.words.flatMap { w in split(w.text).map { Token(text: $0, start: w.start, end: w.end, blur: 0) } }
        }
        let parts = split(s.text)
        let letters = Double(max(1, parts.reduce(0) { $0 + $1.count })), length = max(0, s.end - s.start)
        var before = 0.0
        return parts.map { part in
            let start = s.start + length * before / letters
            before += Double(part.count)
            return Token(text: part, start: start, end: s.start + length * before / letters, blur: min(2, length * 0.15))
        }
    }

    private static func split(_ text: String) -> [String] {
        var out: [String] = [], word = ""
        for ch in text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) {
            if let v = ch.unicodeScalars.first?.value, (0x3040...0x30FF).contains(v) || (0x3400...0x9FFF).contains(v) {
                if !word.isEmpty { out.append(word); word = "" }
                out.append(String(ch))
            } else if ch.isLetter || ch.isNumber {
                word.append(ch)
            } else if ch != "'" && ch != "\u{2019}", !word.isEmpty {
                out.append(word)
                word = ""
            }
        }
        if !word.isEmpty { out.append(word) }
        return out
    }

    private static func slack(_ a: Token, _ b: Token) -> Double { a.blur + b.blur }

    private static func atSameTime(_ a: Token, _ b: Token) -> Bool {
        let delay = a.start - b.start, slack = slack(a, b)
        return delay >= earliest - slack && delay <= latest + slack
    }

    // MARK: comparing

    enum Kind { case same, similar, other, extra }
    struct Match { var kind: Kind; var index: Int }

    /// For every word of `a` its partner in `b`: the cheapest way to read `a` as a piece of `b`. Words of
    /// `b` that the microphone missed cost next to nothing.
    static func align(_ a: [Token], _ b: [Token]) -> [Match] {
        enum Step { case none, pair(Kind), extra, skip, twoOfMine, twoOfTheirs }
        let w = b.count + 1
        var cost = [Double](repeating: 0, count: (a.count + 1) * w)
        var step = [Step](repeating: .none, count: cost.count)
        for i in 1...a.count {
            cost[i * w] = Double(i)
            step[i * w] = .extra
            for j in 1...b.count {
                let near = atSameTime(a[i - 1], b[j - 1])
                let kind: Kind = near ? compare(a[i - 1].text, b[j - 1].text) : .other
                var best = cost[(i - 1) * w + j - 1] + (kind == .same ? 0 : kind == .similar ? 0.6 : 1)
                var how = Step.pair(kind)
                func consider(_ c: Double, _ s: Step) { if c < best { best = c; how = s } }
                consider(cost[(i - 1) * w + j] + 1, .extra)
                // After the last word of `a` the rest of `b` is free.
                consider(cost[i * w + j - 1] + (i == a.count ? 0 : 0.05), .skip)
                // One recogniser writes "Kundentermin", the other "Kunden Termin".
                if near, i > 1, isSplit(b[j - 1].text, a[i - 2].text, a[i - 1].text) {
                    consider(cost[(i - 2) * w + j - 1] + 0.1, .twoOfMine)
                }
                if near, j > 1, isSplit(a[i - 1].text, b[j - 2].text, b[j - 1].text) {
                    consider(cost[(i - 1) * w + j - 2] + 0.1, .twoOfTheirs)
                }
                cost[i * w + j] = best
                step[i * w + j] = how
            }
        }
        var out: [Match] = [], i = a.count, j = b.count
        while i > 0 {
            switch step[i * w + j] {
            case .none, .extra: out.append(Match(kind: .extra, index: max(0, j - 1))); i -= 1
            case .skip: j -= 1
            case .pair(let kind): out.append(Match(kind: kind, index: j - 1)); i -= 1; j -= 1
            case .twoOfMine:
                out += [Match(kind: .same, index: j - 1), Match(kind: .same, index: j - 1)]
                i -= 2; j -= 1
            case .twoOfTheirs: out.append(Match(kind: .same, index: j - 2)); i -= 1; j -= 2
            }
        }
        return out.reversed()
    }

    /// Both parts must be needed for it: "building" and "no" are not the word "building".
    private static func isSplit(_ word: String, _ first: String, _ second: String) -> Bool {
        compare(first + second, word) == .same
            && distance(first + second, word) < min(distance(first, word), distance(second, word))
    }

    /// Two recognisers hear one word a little differently: when less than one letter in four differs it is
    /// still the same word; up to half, and it is similar. "Nein" is not "mein", and "can't" is not "can".
    static func compare(_ a: String, _ b: String) -> Kind {
        if a == b { return .same }
        let x = a.unicodeScalars.count, y = b.unicodeScalars.count, longest = max(x, y)
        guard abs(x - y) * 2 <= longest else { return .other }
        let distance = distance(a, b)
        return distance * 4 < longest ? .same : distance * 2 <= longest ? .similar : .other
    }

    /// How many letters have to be changed, added or left out to make one word the other.
    private static func distance(_ a: String, _ b: String) -> Int {
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        var row = Array(0...y.count)
        for i in 0..<x.count {
            var diagonal = row[0]
            row[0] = i + 1
            for j in 0..<y.count {
                let c = min(diagonal + (x[i] == y[j] ? 0 : 1), row[j] + 1, row[j + 1] + 1)
                diagonal = row[j + 1]
                row[j + 1] = c
            }
        }
        return row[y.count]
    }
}
