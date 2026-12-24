import Foundation

/// The time as a recording sees it. The app uses `system`; a test brings its own, so that hours pass in
/// milliseconds.
public struct RecordingClock: Sendable {
    public var now: @Sendable () -> Date
    /// Waits this many seconds, or throws when the waiting task is cancelled.
    public var sleep: @Sendable (Double) async throws -> Void

    public init(now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (Double) async throws -> Void) {
        self.now = now
        self.sleep = sleep
    }

    public static let system = RecordingClock(
        now: { Date() }, sleep: { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) })

    /// Waits for `work`, but no longer than `seconds`; says whether it was done in time. Work that takes
    /// longer goes on by itself: only the waiting ends, so something that hangs cannot hold up a stop.
    func finishes(within seconds: Double, _ work: @escaping @Sendable () async -> Void) async -> Bool {
        let (first, out) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let sleep = self.sleep
        Task { await work(); out.yield(true); out.finish() }
        let alarm = Task { if (try? await sleep(seconds)) != nil { out.yield(false); out.finish() } }
        defer { alarm.cancel() }
        for await done in first { return done }
        return false
    }
}
