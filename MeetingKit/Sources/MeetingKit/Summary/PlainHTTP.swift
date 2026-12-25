import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Why a request over `PlainHTTP` got no whole answer.
enum HTTPFailure: Error, Equatable {
    case unknownHost(String)
    /// Nobody listens at that address.
    case refused
    /// Not one byte came for this many seconds.
    case silent(Double)
    /// The whole exchange took longer than this many seconds.
    case tooSlow(Double)
    case broken(String)
}

struct HTTPReply: Equatable, Sendable {
    var status: Int
    var body: Data
}

/// A request over a plain socket. Not URLSession, because that follows the proxy settings of the machine
/// (the environment on Linux, the system settings on a Mac), and a proxy would then read a private
/// conversation on its way to a model on this very machine. A socket goes where the address says, with
/// the same code on both systems. It also follows no redirect, and its time limits are real ones.
struct PlainHTTP: Sendable, Equatable {
    let host: String
    let port: Int

    /// In seconds. `silence` is the longest wait for the next byte, `total` the end of all patience: a
    /// server that sends one byte now and then never falls silent.
    struct Limits: Sendable, Equatable {
        var silence: Double
        var total: Double
    }

    func ask(_ method: String, _ path: String, body: Data? = nil, limits: Limits) async throws -> HTTPReply {
        let shownHost = host.contains(":") ? "[\(host)]" : host
        var request = Data("""
            \(method) \(path) HTTP/1.1\r
            Host: \(shownHost):\(port)\r
            Connection: close\r
            Accept: application/json\r
            Content-Type: application/json\r
            Content-Length: \(body?.count ?? 0)\r
            \r

            """.utf8)
        if let body { request += body }
        let stop = StopFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<HTTPReply, Error>) in
                // A thread of its own: the wait can take minutes, and the few threads that run all other
                // async work must stay free.
                Thread.detachNewThread { [request] in
                    done.resume(with: Result { try Exchange(limits: limits, stop: stop).run(request, host, port) })
                }
            }
        } onCancel: {
            stop.set()
        }
    }
}

/// Safe to share: the one value is only touched under the lock.
private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class Exchange {
    private let limits: PlainHTTP.Limits, stop: StopFlag
    private let clock = ContinuousClock()
    private let began: ContinuousClock.Instant
    private var lastByte: ContinuousClock.Instant

    init(limits: PlainHTTP.Limits, stop: StopFlag) {
        self.limits = limits
        self.stop = stop
        began = clock.now
        lastByte = began
    }

    func run(_ request: Data, _ host: String, _ port: Int) throws -> HTTPReply {
        let fd = try dial(host, port)
        defer { close(fd) }
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        var sent = 0
        while sent < request.count {
            try wait(fd, POLLOUT)
            let n = request.withUnsafeBytes { raw in
                send(fd, raw.baseAddress.map { $0 + sent }, raw.count - sent, flags)
            }
            if n < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                // The server may have answered and hung up before it read everything: its answer counts.
                break
            }
            sent += n
            lastByte = clock.now
        }
        var reader = HTTPReplyReader()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            try wait(fd, POLLIN)
            let n = recv(fd, &buffer, buffer.count, 0)
            if n < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw HTTPFailure.broken(String(cString: strerror(errno)))
            }
            if n == 0 { return try reader.connectionClosed() }
            lastByte = clock.now
            if let reply = try reader.add(buffer[..<n]) { return reply }
        }
    }

    /// Tries every address of the name: "localhost" is often ::1 first, while Ollama listens on 127.0.0.1.
    private func dial(_ host: String, _ port: Int) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else {
            throw HTTPFailure.unknownHost(host)
        }
        defer { freeaddrinfo(first) }
        var failure: HTTPFailure?
        for info in sequence(first: first, next: { $0.pointee.ai_next }) {
            let a = info.pointee
            let fd = socket(a.ai_family, a.ai_socktype, a.ai_protocol)
            guard fd >= 0 else { continue }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            #if canImport(Darwin)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            #endif
            var code: Int32 = 0
            if connect(fd, a.ai_addr, a.ai_addrlen) != 0 { code = errno }
            if code == EINPROGRESS {
                do { try wait(fd, POLLOUT) } catch { close(fd); throw error }
                var size = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size)
            }
            if code == 0 { return fd }
            close(fd)
            if failure != .refused { failure = code == ECONNREFUSED ? .refused : .broken(String(cString: strerror(code))) }
        }
        throw failure ?? .broken("no connection could be opened")
    }

    /// Waits until the socket is ready, looking up often enough that a cancelled call ends at once.
    private func wait(_ fd: Int32, _ event: Int32) throws {
        while true {
            if stop.isSet { throw CancellationError() }
            let now = clock.now
            if now - began > .seconds(limits.total) { throw HTTPFailure.tooSlow(limits.total) }
            if now - lastByte > .seconds(limits.silence) { throw HTTPFailure.silent(limits.silence) }
            var p = pollfd(fd: fd, events: Int16(event), revents: 0)
            let n = poll(&p, 1, 50)
            if n > 0 { return }
            if n < 0, errno != EINTR { throw HTTPFailure.broken(String(cString: strerror(errno))) }
        }
    }
}

/// Puts an answer together from the pieces a socket delivers, and knows whether it is whole.
struct HTTPReplyReader {
    static let largest = 64 << 20

    private enum Next { case head, bytes(Int), chunkSize, chunk(Int), trailer, untilClosed, done }
    private var next = Next.head
    private var waiting: [UInt8] = []
    private var body: [UInt8] = []
    private var status = 0

    /// Returns the answer once its last byte is there.
    mutating func add(_ more: some Sequence<UInt8>) throws -> HTTPReply? {
        waiting += more
        guard waiting.count + body.count <= Self.largest else { throw HTTPFailure.broken("the answer is far too long") }
        while try step() {}
        if case .done = next { return reply }
        return nil
    }

    mutating func connectionClosed() throws -> HTTPReply {
        if case .untilClosed = next { return reply }
        throw HTTPFailure.broken("the connection ended in the middle of the answer")
    }

    private var reply: HTTPReply { HTTPReply(status: status, body: Data(body)) }

    /// True when it came one step further.
    private mutating func step() throws -> Bool {
        switch next {
        case .head:
            guard let end = waiting.firstRange(of: Array("\r\n\r\n".utf8)) else { return false }
            let head = String(decoding: waiting[..<end.lowerBound], as: UTF8.self)
            waiting.removeSubrange(..<end.upperBound)
            try read(head)
        case .bytes(let n):
            let k = min(n, waiting.count)
            body += waiting[..<k]
            waiting.removeSubrange(..<k)
            next = k == n ? .done : .bytes(n - k)
            return k == n
        case .chunkSize:
            guard let line = takeLine() else { return false }
            let digits = line.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
            guard let size = Int(digits, radix: 16), size >= 0, size <= Self.largest else {
                throw HTTPFailure.broken("the answer is not valid HTTP")
            }
            next = size == 0 ? .trailer : .chunk(size)
        case .chunk(let n):
            guard waiting.count >= n + 2 else { return false }
            // A piece that is longer than it said would lose its end without a word.
            guard waiting[n] == 13, waiting[n + 1] == 10 else { throw HTTPFailure.broken("the answer is not valid HTTP") }
            body += waiting[..<n]
            waiting.removeSubrange(..<(n + 2))
            next = .chunkSize
        case .trailer:
            guard let line = takeLine() else { return false }
            if line.isEmpty { next = .done }
        case .untilClosed:
            body += waiting
            waiting = []
            return false
        case .done:
            return false
        }
        return true
    }

    private mutating func read(_ head: String) throws {
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2, first[0].hasPrefix("HTTP/1."), let code = Int(first[1]) else {
            throw HTTPFailure.broken("the answer is not HTTP")
        }
        status = code
        if (100..<200).contains(code) { return }  // "Continue": the real answer follows.
        next = code == 204 || code == 304 ? .done : .untilClosed
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard parts.count == 2 else { continue }
            if parts[0] == "transfer-encoding", parts[1].hasSuffix("chunked") { next = .chunkSize; return }
            if parts[0] == "content-length" {
                guard let n = Int(parts[1]), n >= 0 else { throw HTTPFailure.broken("the answer is not valid HTTP") }
                next = n == 0 ? .done : .bytes(n)
            }
        }
    }

    private mutating func takeLine() -> String? {
        guard let end = waiting.firstRange(of: Array("\r\n".utf8)) else { return nil }
        let line = String(decoding: waiting[..<end.lowerBound], as: UTF8.self)
        waiting.removeSubrange(..<end.upperBound)
        return line
    }
}
