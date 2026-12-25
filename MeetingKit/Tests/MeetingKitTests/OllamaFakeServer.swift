import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A real server on a loopback port that answers as a test tells it to and remembers what it was asked.
/// Used by both test targets (the other one has a link to this file).
final class FakeServer: @unchecked Sendable {  // Everything that changes is touched under the lock.
    struct Request: Sendable {
        var line: String
        var head: String
        var body: Data
        var path: String { line.split(separator: " ").dropFirst().first.map(String.init) ?? "" }
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    }

    enum Step: Sendable {
        case send(String)
        case wait(Double)
        /// Holds the connection open until the other side hangs up.
        case hang
    }

    let port: Int
    var address: String { "http://127.0.0.1:\(port)" }
    private let listener: Int32
    private let lock = NSLock()
    private var seen: [Request] = []
    private var hangUps = 0
    private let answer: @Sendable (Request, Int) -> [Step]

    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return seen }
    /// How often the other side ended the connection before the answer did.
    var abandoned: Int { lock.lock(); defer { lock.unlock() }; return hangUps }

    /// `answer` gets the request and how many came before it.
    init(_ answer: @escaping @Sendable (Request, Int) -> [Step]) {
        self.answer = answer
        #if canImport(Darwin)
        listener = socket(AF_INET, SOCK_STREAM, 0)
        #else
        listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listener = listener
        port = withUnsafeMutablePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                precondition(bind(listener, a, size) == 0 && listen(listener, 16) == 0)
                getsockname(listener, a, &size)
            }
            return Int(UInt16(bigEndian: p.pointee.sin_port))
        }
        Thread.detachNewThread { [weak self] in
            while true {
                // Looks up now and then, so that the thread ends with the server.
                var p = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                let ready = poll(&p, 1, 50)
                if self == nil { close(listener); return }
                if ready <= 0 { continue }
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { continue }
                Thread.detachNewThread { [weak self] in self?.serve(fd); close(fd) }
            }
        }
    }

    private func serve(_ fd: Int32) {
        #if canImport(Darwin)
        // Linux has a flag for this in `send`. Without it, a client that hangs up ends the whole test run.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var all = Data(), buffer = [UInt8](repeating: 0, count: 65_536), request: Request?
        while request == nil {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { return }
            all += buffer[..<n]
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
            let length = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            let body = Data(all[end.upperBound...])
            if body.count >= length { request = Request(line: head.components(separatedBy: "\r\n")[0], head: head, body: body) }
        }
        guard let request else { return }
        lock.lock()
        let before = seen.count
        seen.append(request)
        lock.unlock()
        for step in answer(request, before) {
            switch step {
            case .wait(let s): usleep(UInt32(s * 1_000_000))
            case .hang:
                while recv(fd, &buffer, buffer.count, 0) > 0 {}
                lock.lock(); hangUps += 1; lock.unlock()
            case .send(let text):
                #if canImport(Darwin)
                let flags: Int32 = 0
                #else
                let flags = Int32(MSG_NOSIGNAL)
                #endif
                let bytes = Array(text.utf8)
                var done = 0
                while done < bytes.count {
                    let n = bytes.withUnsafeBytes { send(fd, $0.baseAddress! + done, bytes.count - done, flags) }
                    if n <= 0 { return }
                    done += n
                }
            }
        }
    }

    static func reply(_ body: String, status: Int = 200) -> [Step] {
        [.send("HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")]
    }
}

/// An Ollama as far as the note taker can see: one model, and answers from a script.
enum FakeOllama {
    struct Answer: Sendable {
        var text: String
        var thinking = ""
        var reason = "stop"
        /// Nil: about as many as the prompt really has.
        var read: Int?
        var finishes = true
    }

    static func json(_ value: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]), as: UTF8.self)
    }

    static func prompt(_ request: FakeServer.Request) -> String {
        (request.json["messages"] as? [[String: Any]] ?? []).compactMap { $0["content"] as? String }.joined(separator: "\n")
    }

    /// The way Ollama streams: one JSON object per line, in chunks.
    static func stream(_ answer: Answer, to request: FakeServer.Request) -> [FakeServer.Step] {
        var rows: [String] = []
        if !answer.thinking.isEmpty { rows.append(json(["message": ["role": "assistant", "content": "", "thinking": answer.thinking]])) }
        let half = answer.text.index(answer.text.startIndex, offsetBy: answer.text.count / 2)
        for part in [answer.text[..<half], answer.text[half...]] {
            rows.append(json(["message": ["role": "assistant", "content": String(part)], "done": false]))
        }
        if answer.finishes {
            rows.append(json(["message": ["role": "assistant", "content": ""], "done": true, "done_reason": answer.reason,
                              "prompt_eval_count": answer.read ?? prompt(request).count / 4]))
        }
        let chunks = rows.map { row -> String in
            let line = row + "\n"
            return String(line.utf8.count, radix: 16) + "\r\n" + line + "\r\n"
        }
        return [.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")] + chunks.map { .send($0) } + [.send("0\r\n\r\n")]
    }

    static func server(facts: String = #"{"capabilities":["completion"],"model_info":{"general.architecture":"test","test.context_length":40960}}"#,
                       tags: String = #"{"models":[{"name":"small:4b","size":2500000000},{"name":"big:cloud","size":300,"remote_host":"https://ollama.com:443","remote_model":"big"}]}"#,
                       _ chat: @escaping @Sendable (FakeServer.Request, Int) -> [FakeServer.Step]) -> FakeServer {
        let chats = Counter()
        return FakeServer { request, _ in
            switch request.path {
            case "/api/tags": return FakeServer.reply(tags)
            case "/api/show": return FakeServer.reply(facts)
            case "/api/chat": return chat(request, chats.next())
            default: return FakeServer.reply(#"{"error":"no such page"}"#, status: 404)
            }
        }
    }
}

final class Counter: @unchecked Sendable {  // The number is only touched under the lock.
    private let lock = NSLock()
    private var n = 0
    /// 0, 1, 2, ...
    func next() -> Int { lock.lock(); defer { n += 1; lock.unlock() }; return n }
}
