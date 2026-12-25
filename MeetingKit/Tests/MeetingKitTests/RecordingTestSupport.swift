import Foundation
import Testing
@testable import MeetingKit

/// Time that passes only when a test says so.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = 0.0
    private var sleepers: [UUID: (until: Double, go: CheckedContinuation<Void, Error>)] = [:]

    var time: RecordingClock {
        RecordingClock(now: { christmasEve.addingTimeInterval(self.lock.withLock { self.t }) }, sleep: { try await self.sleep($0) })
    }

    func advance(_ seconds: Double) {
        let due = lock.withLock {
            t += seconds
            let due = sleepers.filter { $0.value.until <= t }
            for id in due.keys { sleepers[id] = nil }
            return due.values.map(\.go)
        }
        due.forEach { $0.resume() }
    }

    private func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (go: CheckedContinuation<Void, Error>) in
                let now = lock.withLock { () -> Bool in
                    if Task.isCancelled || seconds <= 0 { return true }
                    sleepers[id] = (t + seconds, go)
                    return false
                }
                if now { Task.isCancelled ? go.resume(throwing: CancellationError()) : go.resume() }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: id) }?.go.resume(throwing: CancellationError())
        }
    }
}

struct Broken: Error, LocalizedError {
    var errorDescription: String? { "the sound card caught fire" }
}

/// Sound that a test hands in block by block.
final class ScriptedSource: AudioSource, @unchecked Sendable {
    let notices: AsyncStream<String>
    let notice: AsyncStream<String>.Continuation
    private let lock = NSLock()
    private var sound: AsyncThrowingStream<AudioBlock, Error>.Continuation?
    private var _starts = 0, _stops = 0
    var startError: Error?
    /// `start` waits until this many seconds have passed on the clock.
    var startGate: (clock: ManualClock, seconds: Double)?
    var endsOnStop = true
    /// `start` waits until `stop` is called, and then fails: as when nobody has answered macOS about the microphone.
    var waitsForStop = false

    init() { (notices, notice) = AsyncStream.makeStream() }

    var starts: Int { lock.withLock { _starts } }
    var stops: Int { lock.withLock { _stops } }

    func start(channels: Set<AudioChannel>) async throws -> AsyncThrowingStream<AudioBlock, Error> {
        lock.withLock { _starts += 1 }
        if waitsForStop {
            while stops == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
            throw CancellationError()
        }
        if let gate = startGate { try? await gate.clock.time.sleep(gate.seconds) }
        if let startError { throw startError }
        let (stream, out) = AsyncThrowingStream<AudioBlock, Error>.makeStream()
        lock.withLock { sound = out }
        return stream
    }

    func stop() async {
        let out = lock.withLock { _stops += 1; return sound }
        if endsOnStop { out?.finish() }
    }

    func send(_ block: AudioBlock) { _ = lock.withLock { sound }?.yield(block) }
    func end(_ error: Error? = nil) { lock.withLock { sound }?.finish(throwing: error) }
}

/// A live engine that says what a test tells it to.
final class ScriptedEngine: LiveTranscriber, @unchecked Sendable {
    let name = "scripted engine"
    let events: AsyncStream<LiveEvent>
    let say: AsyncStream<LiveEvent>.Continuation
    private let lock = NSLock()
    private var _fed: [AudioBlock] = []
    private var _isLoaded = false
    /// A test of hours only counts the blocks.
    var forgetsSound = false
    var prepareError: Error?
    /// `prepare` is done only when this many seconds have passed on the clock.
    var loadGate: (clock: ManualClock, seconds: Double)?
    /// `prepare` is done only when this ends.
    var loading: AsyncStream<Void>?
    var hangsInFeed = false
    var hangsInFinish = false
    var ignoresFinish = false

    init() { (events, say) = AsyncStream.makeStream() }
    var fed: [AudioBlock] { lock.withLock { _fed } }
    var count: Int { lock.withLock { _fed.count } }
    var isLoaded: Bool { lock.withLock { _isLoaded } }

    func prepare() async throws {
        if let loadGate { try? await loadGate.clock.time.sleep(loadGate.seconds) }
        if let loading { for await _ in loading {} }
        if let prepareError { throw prepareError }
        lock.withLock { _isLoaded = true }
    }
    func feed(_ block: AudioBlock) async {
        if hangsInFeed { await forever() }
        var block = block
        if forgetsSound { block.samples = [] }
        lock.withLock { _fed.append(block) }
    }
    func finish() async {
        if hangsInFinish { await forever() }
        say.finish()
    }
    private func forever() async { while true { try? await Task.sleep(nanoseconds: 1_000_000_000); if Task.isCancelled { return } } }
}

let rate = AudioBlock.sampleRate

/// Sound that is loud enough to be speech, and can be told apart by its value.
func block(_ channel: AudioChannel, _ start: Double, _ seconds: Double = 0.1, value: Int16 = 1000) -> AudioBlock {
    AudioBlock(channel: channel, start: start, samples: [Int16](repeating: value, count: Int((seconds * Double(rate)).rounded())))
}

/// Waits for something that other tasks bring about. Fails after a while instead of hanging.
func eventually(_ what: String, within seconds: Double = 60, _ condition: () async throws -> Bool,
                at place: SourceLocation = #_sourceLocation) async throws {
    let end = Date().addingTimeInterval(seconds)
    while try await !condition() {
        guard Date() < end else { Issue.record("never happened: \(what)", sourceLocation: place); throw CancellationError() }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
}

/// A folder that disappears with the test.
final class TempFolder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("kit-\(UUID().uuidString)", isDirectory: true)
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: url) }
    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
}
