import Foundation

/// Where a sound came from. A call is recorded as two separate streams, so "who is me" is known and
/// never has to be guessed.
public enum AudioChannel: String, Codable, Sendable, CaseIterable {
    /// The microphone: the owner of this Mac (and the room, when there is one).
    case me
    /// What the Mac plays: everybody else on the call.
    case them
    /// One recording that holds everybody, such as a voice memo or a meeting in a room.
    case mixed
}

/// All times are seconds since the start of the recording.
public struct Word: Codable, Hashable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(_ text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// One spoken line: what one voice said without another taking over. One JSON line in `transcript.jsonl`.
public struct TranscriptLine: Codable, Hashable, Sendable, Identifiable {
    /// Counts up from 1 within a meeting. Summaries point at lines by this number.
    public var id: Int
    public var channel: AudioChannel
    /// A name, or "Me", "Them", "Speaker 2". Never empty.
    public var speaker: String
    public var start: Double
    public var end: Double
    public var text: String
    /// True when the speaker is a guess the reader should check.
    public var unsure: Bool
    /// Set when this stretch was heard but not transcribed: why, in plain words. `text` is empty then.
    /// Every reader must show it, so that a hole is never taken for silence.
    public var missing: String?

    public init(id: Int, channel: AudioChannel, speaker: String, start: Double, end: Double,
                text: String, unsure: Bool = false, missing: String? = nil) {
        self.id = id
        self.channel = channel
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
        self.unsure = unsure
        self.missing = missing
    }

    private enum CodingKeys: String, CodingKey { case id, channel, speaker, start, end, text, unsure, missing }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        channel = try c.decode(AudioChannel.self, forKey: .channel)
        speaker = try c.decode(String.self, forKey: .speaker)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        text = try c.decode(String.self, forKey: .text)
        unsure = try c.decodeIfPresent(Bool.self, forKey: .unsure) ?? false
        missing = try c.decodeIfPresent(String.self, forKey: .missing)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(channel, forKey: .channel)
        try c.encode(speaker, forKey: .speaker)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        try c.encode(text, forKey: .text)
        if unsure { try c.encode(unsure, forKey: .unsure) }
        try c.encodeIfPresent(missing, forKey: .missing)
    }
}

public enum SpeakerName {
    public static let me = "Me"
    public static let them = "Them"
}

/// `1:02:03` or `02:03`, the way times are written in every readable file.
public func clock(_ seconds: Double) -> String {
    // A damaged file may hold anything, and a number that does not fit would end the app.
    let s = seconds.isFinite ? Int(min(max(0, seconds), 1e9)) : 0
    let (h, m, r) = (s / 3600, s / 60 % 60, s % 60)
    func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
    return h > 0 ? "\(h):\(two(m)):\(two(r))" : "\(two(m)):\(two(r))"
}
