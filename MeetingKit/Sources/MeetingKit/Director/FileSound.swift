import Foundation

/// Plays WAV files as if they were a call, at the speed of real life: for trying things out where there is no Mac.
/// Ends by itself with the longest file.
///
/// `@unchecked Sendable`: `playing` is only touched under the lock, the rest never changes.
public final class FileSound: AudioSource, @unchecked Sendable {
    /// Files have nothing to say.
    public let notices: AsyncStream<String>
    private let readers: [AudioChannel: WAVReader]
    private let time: RecordingClock
    private let lock = NSLock()
    private var playing: Task<Void, Never>?

    /// Throws a sentence when a file is not there or has another form than the app's own recordings.
    public init(_ files: [AudioChannel: URL], time: RecordingClock = .system) throws {
        var readers: [AudioChannel: WAVReader] = [:]
        for (channel, file) in files {
            let path = file.path
            guard FileManager.default.fileExists(atPath: path) else { throw FileProblem(sentence: "There is no file \(path).") }
            let reader = try? WAVReader(file)
            guard let reader, reader.rate == AudioBlock.sampleRate else {
                throw FileProblem(sentence: "\(path) must be a WAV file with one channel, 16 bit and 16,000 samples a second. This makes one: "
                    + "ffmpeg -i <any sound> -ac 1 -ar 16000 -c:a pcm_s16le out.wav")
            }
            readers[channel] = reader
        }
        self.readers = readers
        self.time = time
        notices = AsyncStream { $0.finish() }
    }

    public func start(channels: Set<AudioChannel>) async throws -> AsyncThrowingStream<AudioBlock, Error> {
        let readers = readers.filter { channels.contains($0.key) }, time = time
        guard let length = readers.values.map(\.samples).max(), length > 0 else {
            throw FileProblem(sentence: "The files hold no sound.")
        }
        let (stream, out) = AsyncThrowingStream<AudioBlock, Error>.makeStream()
        let began = time.now(), step = AudioBlock.sampleRate / 10
        let task = Task {
            do {
                for first in stride(from: 0, to: length, by: step) {
                    // A microphone hands over a tenth of a second when it is over.
                    let end = Double(first + step) / Double(AudioBlock.sampleRate)
                    let early = end - time.now().timeIntervalSince(began)
                    if early > 0 { try await time.sleep(early) }
                    try Task.checkCancellation()
                    for (channel, reader) in readers where first < reader.samples {
                        out.yield(AudioBlock(channel: channel, start: Double(first) / Double(AudioBlock.sampleRate),
                                             samples: try reader.read(from: first, count: step)))
                    }
                }
                out.finish()
            } catch is CancellationError { out.finish() } catch { out.finish(throwing: error) }
        }
        lock.withLock { playing = task }
        return stream
    }

    public func stop() async {
        let task = lock.withLock { playing }
        task?.cancel()
        await task?.value
    }
}
