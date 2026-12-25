import Foundation

/// Names one meeting for good: the folder name without the year folder, for example
/// `2026-12-24 14.00 Weekly sync`. It never changes once the folder exists, also not when the title does.
public struct MeetingID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
    public var description: String { rawValue }
}

/// How far a meeting has come. Each step only starts when the one before it is safely on disk.
public enum MeetingState: String, Codable, Sendable, CaseIterable {
    /// Audio is being written now, or the app died while it was (see `Recovery`).
    case recording
    /// The audio is complete; the careful transcript has not been made yet.
    case recorded
    case transcribed
    case summarised
}

public struct Person: Codable, Hashable, Sendable {
    public var name: String
    public var email: String?
    public init(name: String, email: String? = nil) {
        self.name = name
        self.email = email
    }
}

/// `meeting.json` in the meeting's folder: the facts, without the text. Unknown keys written by a
/// newer version are kept by the store when it rewrites the file.
public struct Meeting: Codable, Equatable, Sendable {
    /// Version of the folder format. Raise it only when an older reader would misread the files.
    public static let currentFormat = 1

    public var format: Int
    public var id: MeetingID
    public var title: String
    public var start: Date
    /// Nil while recording.
    public var end: Date?
    public var state: MeetingState
    /// The app the call ran in ("Zoom", "Google Meet"), when known.
    public var app: String?
    public var calendarEventID: String?
    public var people: [Person]
    /// Which engine and model wrote what, so a reader can judge the text: "live", "transcript", "summary".
    public var madeBy: [String: String]
    /// Plain sentences about what went wrong or is missing ("The other side was not recorded: ...").
    /// Never empty the list silently: a reader must be able to see that a transcript is not whole.
    public var problems: [String]
    /// Which transcript the line numbers in `summary.md` belong to: a short sum of `transcript.jsonl` as it was
    /// then. Nil without a summary, and when a program that does not know this wrote it.
    public var summaryOf: String?

    public init(format: Int = Meeting.currentFormat, id: MeetingID, title: String, start: Date,
                end: Date? = nil, state: MeetingState = .recording, app: String? = nil,
                calendarEventID: String? = nil, people: [Person] = [],
                madeBy: [String: String] = [:], problems: [String] = [], summaryOf: String? = nil) {
        self.format = format
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.state = state
        self.app = app
        self.calendarEventID = calendarEventID
        self.people = people
        self.madeBy = madeBy
        self.problems = problems
        self.summaryOf = summaryOf
    }
}

extension Meeting {
    /// Lists that are empty may be left out by whoever wrote the file.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(format: try c.decode(Int.self, forKey: .format), id: try c.decode(MeetingID.self, forKey: .id),
                  title: try c.decode(String.self, forKey: .title), start: try c.decode(Date.self, forKey: .start),
                  end: try c.decodeIfPresent(Date.self, forKey: .end), state: try c.decode(MeetingState.self, forKey: .state),
                  app: try c.decodeIfPresent(String.self, forKey: .app),
                  calendarEventID: try c.decodeIfPresent(String.self, forKey: .calendarEventID),
                  people: try c.decodeIfPresent([Person].self, forKey: .people) ?? [],
                  madeBy: try c.decodeIfPresent([String: String].self, forKey: .madeBy) ?? [:],
                  problems: try c.decodeIfPresent([String].self, forKey: .problems) ?? [],
                  summaryOf: try c.decodeIfPresent(String.self, forKey: .summaryOf))
    }
}
