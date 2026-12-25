import Dispatch
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Ctrl-C, the polite request to end that `kill` sends, and a terminal that is closed, as news instead of a sudden end.
/// Whoever makes one must listen to `news`: until `end()` nothing else happens.
///
/// `@unchecked Sendable`: the sources are made in `init`, and afterwards only cancelled, which Dispatch allows from
/// any thread.
final class Interrupts: @unchecked Sendable {
    let news: AsyncStream<Void>
    private let out: AsyncStream<Void>.Continuation
    private let sources: [DispatchSourceSignal]
    private static let signals = [SIGINT, SIGTERM, SIGHUP]

    init() {
        let (news, out) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        self.news = news
        self.out = out
        sources = Self.signals.map { number in
            #if canImport(Darwin)
            // Dispatch only listens in there. On Linux it puts in a handler of its own.
            _ = signal(number, SIG_IGN)
            #endif
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { out.yield() }
            source.resume()
            return source
        }
    }

    /// From now on, writing to somebody who no longer reads (`| head`) fails instead of ending this program.
    static func outliveReaders() { _ = signal(SIGPIPE, SIG_IGN) }

    func end() {
        for source in sources { source.cancel() }
        for number in Self.signals { _ = signal(number, SIG_DFL) }
        out.finish()
    }
}
