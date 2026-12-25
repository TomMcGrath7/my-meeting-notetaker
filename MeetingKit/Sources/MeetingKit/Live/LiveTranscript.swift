import Foundation

/// Turns what a live engine says about both channels into the lines of a transcript.
///
/// A line passes two stages. While it is open it may still grow, and it may still turn out to be the
/// echo of the other side; a window shows it as `open`. Then it is released: it gets its number and never
/// changes again. Released lines are what goes into the file and what the window shows as lines, so the
/// two always agree.
///
/// No clocks here: `now` is how far the recording is, in seconds.
public struct LiveTranscript: Sendable {
    /// A pause of one voice up to this long does not start a new line.
    static let pause = 2.0
    static let longestLine = 20.0
    static let mostLetters = 240
    /// An engine that is up to date says what it heard within this time.
    static let settle = 3.0
    /// Nothing waits longer than this on top of how far the engine is behind.
    static let patience = 9.0

    private struct Draft {
        var channel: AudioChannel
        var voice: String?
        var pieces: [EchoFilter.Speech]
        var missing: String?
        var start: Double
        var end: Double
        var letters: Int { pieces.reduce(0) { $0 + $1.text.count } }
    }

    private var names: SpeakerNames
    private var drafts: [Draft] = []
    /// The line being spoken, and how far the recording was when the engine said so.
    private var guesses: [AudioChannel: (start: Double, text: String, at: Double)] = [:]
    /// What the other side said lately, to compare the microphone with.
    private var theirs: [EchoFilter.Speech] = []
    /// How long after the sound the engine's last line came.
    private var lag = 0.0
    private var nextID = 1

    /// How many stretches of the microphone were left out because they were the other side's sound.
    public private(set) var echoes = 0

    public init(names: SpeakerNames) { self.names = names }

    /// What is being said now, per channel: everything that is not released yet.
    public var open: [AudioChannel: String] {
        var out: [AudioChannel: String] = [:]
        for channel in AudioChannel.allCases {
            var parts = drafts.filter { $0.channel == channel }.flatMap { $0.pieces.map(\.text) }
            if let guess = guesses[channel] { parts.append(guess.text) }
            if !parts.isEmpty { out[channel] = parts.joined(separator: " ") }
        }
        return out
    }

    public mutating func add(_ event: LiveEvent, now: Double) {
        switch event {
        case .partial(let channel, let start, let text):
            let text = Self.clean(text)
            guesses[channel] = text.isEmpty || !start.isFinite ? nil : (max(0, start), text, now)

        case .final(let channel, let start, let end, let text, let words, let voice):
            guesses[channel] = nil
            let text = Self.clean(text)
            guard !text.isEmpty, start.isFinite, end.isFinite else { return }
            let piece = EchoFilter.Speech(start: max(0, start), end: max(0, start, end), text: text, words: words)
            lag = min(60, max(0, now - piece.end))
            if channel == .them { theirs.append(piece) }
            if let i = lastDraft(channel), joins(piece, voice, drafts[i]) {
                drafts[i].pieces.append(piece)
                drafts[i].end = max(drafts[i].end, piece.end)
            } else {
                drafts.append(Draft(channel: channel, voice: voice, pieces: [piece], start: piece.start, end: piece.end))
            }

        case .missed(let channel, let start, let end, let reason):
            guard start.isFinite, end.isFinite, end > start else { return }
            // The guess was about sound that is now known to be lost.
            if let guess = guesses[channel], guess.start >= start - 1, guess.start < end { guesses[channel] = nil }
            // One hole is one line, however many pieces it is reported in and in whatever order: the piece
            // between two others may come last.
            var hole = Draft(channel: channel, pieces: [], missing: reason, start: max(0, start), end: end)
            while let i = drafts.firstIndex(where: { isOneHole(hole, $0) }) {
                let other = drafts.remove(at: i)
                hole.start = min(hole.start, other.start)
                hole.end = max(hole.end, other.end)
            }
            drafts.append(hole)
        }
    }

    private func isOneHole(_ hole: Draft, _ draft: Draft) -> Bool {
        // A very long one is written down in parts, so that a crash cannot hide it.
        guard draft.channel == hole.channel, draft.missing == hole.missing, draft.end - draft.start < 300,
              hole.start - draft.end <= 1, draft.start - hole.end <= 1 else { return false }
        // What lies between the two, words or a hole with another reason, stays between them.
        let from = min(hole.end, draft.end), to = max(hole.start, draft.start)
        return to - from < 0.05
            || !drafts.contains { $0.channel == hole.channel && $0.missing != hole.missing && $0.start < to && $0.end > from }
    }

    /// The lines that are done, in order of start. Call it whenever time has passed or something was added.
    ///
    /// A line waits until the engine has had time to report everything that was said beside it: a pause
    /// may turn out to be none, the other side's words may show it to be an echo, and lines are to be
    /// numbered in order of start. It never waits for long: an engine that hangs costs order, not text.
    public mutating func release(now: Double) -> [TranscriptLine] {
        let settle = max(Self.settle, lag + 1.5)
        // A guess that the engine has not touched for so long will not become a line soon: it holds up nothing.
        let guesses = self.guesses.filter { $0.value.at >= now - settle - Self.patience }
        drafts.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        var out: [TranscriptLine] = [], kept: [Draft] = []
        for draft in drafts {
            let late = now >= draft.end + settle + Self.patience
            let quiet = now >= draft.end + settle && !guesses.values.contains { $0.start <= draft.end + Self.pause }
            if late || (quiet && kept.isEmpty) { line(draft).map { out.append($0) } } else { kept.append(draft) }
        }
        drafts = kept
        let oldest = min(now, drafts.map(\.start).min() ?? now, guesses[.me]?.start ?? now) - 60
        theirs.removeAll { $0.end < oldest }
        return out
    }

    /// The recording is over: everything that is left becomes a line, also a guess that the engine never
    /// finished, since the window showed it.
    public mutating func finish(now: Double) -> [TranscriptLine] {
        for (channel, guess) in guesses {
            add(.final(channel: channel, start: guess.start, end: max(guess.start, guess.at), text: guess.text, words: [], speaker: nil), now: now)
        }
        drafts.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        let out = drafts.compactMap { line($0) }
        drafts = []
        return out
    }

    private func lastDraft(_ channel: AudioChannel) -> Int? { drafts.lastIndex { $0.channel == channel } }

    private func joins(_ piece: EchoFilter.Speech, _ voice: String?, _ draft: Draft) -> Bool {
        guard draft.missing == nil, draft.voice == voice, piece.start >= draft.start,
              piece.start - draft.end <= Self.pause, piece.end - draft.start <= Self.longestLine,
              draft.letters + piece.text.count <= Self.mostLetters else { return false }
        // Somebody else spoke in the pause: then this is a new line.
        return !drafts.contains { $0.channel != draft.channel && $0.start >= draft.end && $0.start <= piece.start }
    }

    private mutating func line(_ draft: Draft) -> TranscriptLine? {
        var draft = draft, unsure = false
        if draft.channel == .me, draft.missing == nil {
            var others = theirs
            if let guess = guesses[.them] { others.append(.init(start: guess.start, end: max(guess.start, guess.at), text: guess.text)) }
            draft.pieces.removeAll { piece in
                switch EchoFilter.judge(piece, against: others) {
                case .own: return false
                case .doubtful: unsure = true; return false
                case .echo: echoes += 1; return true
                }
            }
            guard let first = draft.pieces.first else { return nil }
            draft.start = first.start
            draft.end = draft.pieces.map(\.end).max() ?? first.end
        }
        let speaker = names.name(draft.channel, voice: draft.voice)
        defer { nextID += 1 }
        return TranscriptLine(id: nextID, channel: draft.channel, speaker: speaker.name, start: Self.round(draft.start),
                              end: Self.round(draft.end), text: draft.pieces.map(\.text).joined(separator: " "),
                              unsure: unsure || speaker.unsure, missing: draft.missing)
    }

    private static func clean(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// Hundredths of a second are plenty in a file that people read.
    private static func round(_ t: Double) -> Double { (t * 100).rounded() / 100 }
}
