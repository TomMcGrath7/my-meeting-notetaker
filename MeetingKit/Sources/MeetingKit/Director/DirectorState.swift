import Foundation

/// Everything a window has to show, always as a whole: one that is opened late needs nothing from before.
public struct DirectorState: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        /// "Do you want to take notes?" It goes away by itself at `until`.
        case question(CallWatcher.Question, until: Date)
        /// The answer was yes and nothing is recorded yet: macOS may be asking for a permission.
        case starting(title: String)
        /// What the recording says of itself. Its own `phase` is `.stopping` while the last words are written down.
        case recording(RecordingState)
        /// "Is the call over?" The recording goes on, and ends at `until` without an answer; nil: it waits for one.
        case stopQuestion(CallWatcher.StopQuestion, until: Date?, RecordingState)
    }

    /// What is being done with an earlier meeting.
    public struct Work: Sendable, Equatable {
        public var meeting: MeetingID
        public var step: AfterCall.Step
        /// "Reading part 2 of 3."
        public var says: String
    }

    public var phase = Phase.idle
    /// Can go on beside everything else.
    public var work: Work?
    /// What went wrong, as sentences for the owner, the newest last. Each stays until it is put right or dismissed.
    public var troubles: [String] = []

    public init() {}
}
