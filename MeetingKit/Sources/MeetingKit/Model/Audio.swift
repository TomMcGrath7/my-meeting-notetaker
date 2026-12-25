import Foundation

/// A stretch of sound as everything in the core passes it on: 16 kHz, one channel, 16 bit.
/// The Mac adapters convert to this before anything else sees the sound.
public struct AudioBlock: Sendable, Equatable {
    public static let sampleRate = 16_000

    public var channel: AudioChannel
    /// Seconds since the start of the recording, measured on the recording's own clock. Blocks of one
    /// channel follow each other; a jump forward means sound was lost, and the recorder fills it with
    /// silence so that both channels stay in step.
    public var start: Double
    public var samples: [Int16]

    public init(channel: AudioChannel, start: Double, samples: [Int16]) {
        self.channel = channel
        self.start = start
        self.samples = samples
    }

    public var duration: Double { Double(samples.count) / Double(AudioBlock.sampleRate) }
    public var end: Double { start + duration }

    /// Loudness, 0 (digital silence) to 1.
    public var level: Double {
        guard !samples.isEmpty else { return 0 }
        var sum = 0.0
        for s in samples { let v = Double(s) / 32768; sum += v * v }
        return (sum / Double(samples.count)).squareRoot()
    }
}

/// Where sound comes from: the Mac's microphone and system audio, or a file in a test.
public protocol AudioSource: Sendable {
    /// Starts capturing. The stream ends when `stop()` is called, and throws when capturing breaks
    /// down for good. A source that loses one channel keeps the other going and says so in `notices`.
    func start(channels: Set<AudioChannel>) async throws -> AsyncThrowingStream<AudioBlock, Error>
    func stop() async
    /// Plain sentences for the owner: "The other side cannot be heard: ...".
    var notices: AsyncStream<String> { get }
}
