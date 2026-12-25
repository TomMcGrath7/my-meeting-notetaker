import Foundation

/// What a window shows of a running recording.
public struct RecordingState: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable { case idle, starting, recording, stopping, stopped }
    public enum Live: Sendable, Equatable {
        /// No live engine was asked for.
        case off
        /// The model is being loaded; what is said now comes later.
        case loading
        case listening
        /// No live text any more, and why. The recording goes on.
        case failed(String)
    }

    public var phase = Phase.idle
    public var meeting: MeetingID?
    public var title = ""
    /// Seconds since the recording started.
    public var elapsed = 0.0
    /// Loudness now, 0 to 1, for a meter.
    public var levels: [AudioChannel: Double] = [:]
    public var live = Live.off
    /// The last lines, in order of start, exactly as they are in `transcript.jsonl`.
    public var lines: [TranscriptLine] = []
    /// What is being said now, per channel. It may still change or disappear.
    public var open: [AudioChannel: String] = [:]
    /// What is wrong right now, as plain sentences. A warning goes away when its cause does; what matters
    /// afterwards is also in the meeting's `problems`.
    public var warnings: [String] = []
    /// Set when the recording ended by itself: why.
    public var failure: String?

    public init() {}
}

/// Settings of a recording. The defaults are what the app uses.
public struct RecordingOptions: Sendable {
    public var channels: Set<AudioChannel> = [.me, .them]
    /// Complete silence of a channel for this many seconds is told.
    public var silence = 20.0
    /// Below this much free disk the owner is warned, in bytes. Both channels take 230 MB per hour.
    public var lowDisk: Int64 = 1_000_000_000
    /// How often the sound is forced onto the disk, in seconds.
    public var syncEvery = 5.0
    /// Sound of one channel that waits for a live engine, in seconds; more than this is given up for the
    /// live text.
    public var behind = 60.0
    /// How long the source of the sound may take to stop, in seconds.
    public var sourceLimit = 10.0
    /// How long the live engine may take for the last lines, in seconds.
    public var engineLimit = 30.0
    public var linesShown = 200
    /// Free bytes on the disk of a folder; nil when unknown.
    public var freeDisk: @Sendable (URL) -> Int64? = RecordingOptions.free
    public init() {}

    /// Asks for the nearest folder that exists: the meetings folder itself may be new.
    public static func free(at url: URL) -> Int64? {
        var folder = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" { folder.deleteLastPathComponent() }
        let facts = try? FileManager.default.attributesOfFileSystem(forPath: folder.path)
        return (facts?[.systemFreeSize] as? NSNumber)?.int64Value
    }
}

public enum RecordingError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case alreadyUsed
    case stoppedWhileStarting

    public var description: String {
        switch self {
        case .alreadyUsed: return "This recording was already started; a new recording needs a new session."
        case .stoppedWhileStarting: return "The recording was stopped before it began. Nothing was recorded."
        }
    }
    public var errorDescription: String? { description }
}
