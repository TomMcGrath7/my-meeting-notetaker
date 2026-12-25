import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// One line from a speech engine. Anything that does not read as this is rubbish and is counted, not
/// obeyed. The protocol is described in `MeetingKit/engines/README.md`.
struct EngineMessage: Decodable, Sendable {
    var type: String
    var version: Int?
    var name: String?
    var languages: [String]?
    var channel: AudioChannel?
    var start: Double?
    var end: Double?
    var text: String?
    var words: [Word]?
    var speaker: String?
    var reason: String?
    var message: String?
    var fatal: Bool?
}

/// How a run of an engine ended.
struct EngineEnd: Sendable {
    /// Nil when the program could not be ended at all.
    var code: Int32?
    var bySignal = false
    /// The last line the program wrote to its error output.
    var lastWords = ""
}

/// One run of an engine: a child process with three pipes, each served by a thread of its own, so that
/// nothing the program does or fails to do can hold up anybody else. Every thread wakes up at least four
/// times a second to see whether it is over.
///
/// `@unchecked Sendable`: everything that changes is behind `lock`; `process` is set up before the
/// threads start and afterwards only kept alive.
final class EngineChild: @unchecked Sendable {
    enum Output: Sendable {
        case message(EngineMessage)
        /// The last thing given to `write` is in the pipe.
        case written
        /// Always the last one.
        case ended(EngineEnd)
    }

    static let longestLine = 1_000_000
    private static let mostUnread = 1000

    let output: AsyncStream<Output>
    let pid: Int32
    private let out: AsyncStream<Output>.Continuation
    private let process = Process()
    private let input = Pipe(), result = Pipe(), errors = Pipe()

    private let lock = NSCondition()
    private var toWrite: [Data] = []
    private var closeInput = false
    private var end: EngineEnd?
    private var unread = 0
    private var _rubbish = 0
    private var tail: [UInt8] = []

    init(program: URL, arguments: [String], environment: [String: String]) throws {
        (output, out) = AsyncStream.makeStream()
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = result
        process.standardError = errors
        // Foundation gives the child a process group of its own, on a Mac as on Linux; `kill` relies on that.
        let gone = EndBox()
        process.terminationHandler = { gone.set($0.terminationStatus, bySignal: $0.terminationReason == .uncaughtSignal) }
        try process.run()
        pid = process.processIdentifier

        let writeEnd = input.fileHandleForWriting.fileDescriptor
        _ = fcntl(writeEnd, F_SETFL, fcntl(writeEnd, F_GETFL) | O_NONBLOCK)
        #if canImport(Darwin)
        _ = fcntl(writeEnd, F_SETNOSIGPIPE, 1)
        #endif
        gone.onEnd = { [weak self] in self?.exited($0) }
        Thread.detachNewThread { [self] in writeAll(writeEnd) }
        Thread.detachNewThread { [self] in readErrors(errors.fileHandleForReading.fileDescriptor) }
        Thread.detachNewThread { [self] in readResult(result.fileHandleForReading.fileDescriptor) }
    }

    /// Never waits. The bytes go out in order; `written` follows for each call.
    func write(_ data: Data) {
        lock.withLock { toWrite.append(data) }
        lock.signal()
    }

    /// The program's input ends once everything given to `write` is out.
    func endInput() {
        lock.withLock { closeInput = true }
        lock.signal()
    }

    /// To be called after each `message`: an engine that floods us is read more slowly instead of
    /// filling the memory.
    func handled() { lock.withLock { unread -= 1 } }

    var rubbish: Int { lock.withLock { _rubbish } }

    /// Ends the program and everything it started.
    func kill() {
        lock.withLock { if end == nil { killGroup() } }
    }

    private func killGroup() {
        if getpgid(pid) == pid || getpgid(pid) == -1 { _ = systemKill(-pid, SIGKILL) }
        if end == nil { _ = systemKill(pid, SIGKILL) }
    }

    private func exited(_ how: EngineEnd) {
        lock.withLock {
            end = how
            // Whatever the program started goes with it.
            killGroup()
            closeInput = true
        }
        lock.broadcast()
    }

    private var isOver: Bool { lock.withLock { end != nil } }

    // MARK: the three threads

    private func writeAll(_ fd: Int32) {
        // A program that is gone must give an error here, not a signal that ends this app.
        var pipeSignal = sigset_t()
        sigemptyset(&pipeSignal)
        sigaddset(&pipeSignal, SIGPIPE)
        pthread_sigmask(SIG_BLOCK, &pipeSignal, nil)
        defer { try? input.fileHandleForWriting.close() }
        while true {
            lock.lock()
            while toWrite.isEmpty && !closeInput { lock.wait() }
            let next = toWrite.isEmpty ? nil : toWrite.removeFirst()
            lock.unlock()
            guard let next, put(next, fd) else { return }
            out.yield(.written)
        }
    }

    private func put(_ data: Data, _ fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var done = 0
            while done < raw.count {
                let n = systemWrite(fd, base + done, raw.count - done)
                if n > 0 { done += n; continue }
                if n < 0 && errno == EINTR { continue }
                guard n < 0, errno == EAGAIN, !isOver else { return false }
                var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&p, 1, 250)
            }
            return true
        }
    }

    /// Hands every piece of output to `take`, until the pipe is closed or the program is gone.
    private func readAll(_ fd: Int32, _ take: (ArraySlice<UInt8>) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 65_536), waits = 0
        while true {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, 250)
            if ready < 0 && errno == EINTR { continue }
            if ready == 0 {
                // Somebody who left the group can keep the pipe open after the program is gone.
                if isOver { waits += 1; if waits > 2 { return } }
                continue
            }
            let n = read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            take(buffer[0..<n])
        }
    }

    private func readErrors(_ fd: Int32) {
        readAll(fd) { bytes in lock.withLock { tail = Array((tail + bytes).suffix(4096)) } }
        try? errors.fileHandleForReading.close()
    }

    private func readResult(_ fd: Int32) {
        var line: [UInt8] = [], tooLong = false
        let decoder = JSONDecoder()
        readAll(fd) { bytes in
            var rest = bytes
            while let cut = rest.firstIndex(of: UInt8(ascii: "\n")) {
                line += rest[..<cut]
                if tooLong || line.count > Self.longestLine { lock.withLock { _rubbish += 1 } } else { pass(line, decoder) }
                line.removeAll(keepingCapacity: true)
                tooLong = false
                rest = rest[(cut + 1)...]
            }
            if line.count + rest.count > Self.longestLine { tooLong = true; line = [] } else if !tooLong { line += rest }
        }
        if !line.isEmpty { pass(line, decoder) }

        // An engine that closed its output has nothing more to say; it gets two seconds to leave.
        for _ in 0..<200 where !isOver { usleep(10_000) }
        kill()
        for _ in 0..<200 where !isOver { usleep(10_000) }
        // The last words may still be on their way through the other thread.
        usleep(20_000)
        let last: EngineEnd = lock.withLock {
            var e = end ?? EngineEnd(code: nil)
            let lines = String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline)
            e.lastWords = String((lines.last { !$0.allSatisfy(\.isWhitespace) } ?? "").trimmingCharacters(in: .whitespaces).prefix(300))
            closeInput = true
            return e
        }
        lock.broadcast()
        try? result.fileHandleForReading.close()
        out.yield(.ended(last))
        out.finish()
    }

    private func pass(_ line: [UInt8], _ decoder: JSONDecoder) {
        if line.allSatisfy({ $0 == 32 || $0 == 13 || $0 == 9 }) { return }
        guard let message = try? decoder.decode(EngineMessage.self, from: Data(line)) else {
            lock.withLock { _rubbish += 1 }
            return
        }
        while !isOver, lock.withLock({ unread >= Self.mostUnread }) { usleep(5_000) }
        lock.withLock { unread += 1 }
        out.yield(.message(message))
    }
}

/// The names `kill` and `write` are also methods above.
private func systemKill(_ pid: Int32, _ signal: Int32) -> Int32 { kill(pid, signal) }
private func systemWrite(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { write(fd, bytes, count) }

/// The end of a program can come before the object that waits for it is complete.
///
/// `@unchecked Sendable`: both values are behind `lock`.
private final class EndBox: @unchecked Sendable {
    private let lock = NSLock()
    private var end: EngineEnd?
    private var action: (@Sendable (EngineEnd) -> Void)?

    func set(_ code: Int32, bySignal: Bool) {
        let e = EngineEnd(code: code, bySignal: bySignal)
        let act = lock.withLock { end = e; return action }
        act?(e)
    }

    var onEnd: (@Sendable (EngineEnd) -> Void)? {
        get { lock.withLock { action } }
        set {
            let already = lock.withLock { action = newValue; return end }
            if let already { newValue?(already) }
        }
    }
}
