import Foundation
import Testing
import MeetingKit
@testable import MeetingTools
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

let vienna = TimeZone(identifier: "Europe/Vienna")!
/// 24 December 2026, 14:00 in Vienna.
let afternoon = Date(timeIntervalSince1970: 1_798_117_200)

struct Said: Sendable {
    var code: Int32
    var out: String
    var err: String
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] ?? [:] }
}

/// A folder with meetings, gone after the test, and two ways to call `meetings` on it: inside of the test
/// with a clock that stands still, and as the real program.
final class Bench: Sendable {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tools-\(UUID().uuidString)")
    let store: MeetingStore
    let environment: [String: String]

    init(_ more: [String: String] = [:]) {
        store = MeetingStore(root: folder.appendingPathComponent("Meetings"), timeZone: vienna)
        // Port 9 is closed: no test may meet an Ollama that happens to run here.
        environment = ["MEETINGS_HOME": store.root.path, "MEETINGS_CACHE": folder.appendingPathComponent("cache").path, "TZ": "Europe/Vienna",
                       "OLLAMA_HOST": "127.0.0.1:9"].merging(more) { _, b in b }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    func add(_ title: String, day: Double = 0, app: String? = nil, guests: [Person] = [], minutes: Double? = 30, _ lines: [TranscriptLine] = []) throws -> MeetingID {
        try add(title, at: afternoon + day * 86_400, app: app, guests: guests, minutes: minutes, lines)
    }

    /// Without `minutes` the recording still runs.
    @discardableResult
    func add(_ title: String, at start: Date, app: String? = nil, guests: [Person] = [], minutes: Double? = 30, _ lines: [TranscriptLine] = []) throws -> MeetingID {
        let event = CalendarEvent(id: "e", title: title, start: start, end: start, guests: guests)
        let m = try store.create(title: title, start: start, context: CallContext(app: app, event: event))
        if !lines.isEmpty { try say(m.id, lines) }
        if let minutes { try store.update(m.id) { $0.state = .recorded; $0.end = start + minutes * 60 } }
        return m.id
    }

    func say(_ id: MeetingID, _ lines: [TranscriptLine]) throws {
        let writer = try store.transcriptWriter(id)
        for line in lines { try writer.append(line) }
        try writer.close()
    }

    func write(_ text: String, _ file: KeyPath<MeetingFiles, URL>, _ id: MeetingID) throws {
        try Data(text.utf8).write(to: store.files(id)[keyPath: file])
    }

    func run(_ arguments: String..., isTerminal: Bool = false, now: Date = afternoon + 3600) async -> Said { await run(arguments, isTerminal: isTerminal, now: now) }

    func run(_ arguments: [String], isTerminal: Bool = false, now: Date = afternoon + 3600) async -> Said {
        let out = Kept(), err = Kept()
        let code = await MeetingTools.run(arguments, environment: environment, console: Console(out: out.add, err: err.add, isTerminal: isTerminal),
                                          timeZone: vienna, now: { now })
        return Said(code: code, out: out.text, err: err.text)
    }

    /// The real program, from start to end.
    func start(_ arguments: String..., environment more: [String: String] = [:]) async throws -> Said {
        let talk = try Talk(arguments, environment.merging(more) { _, b in b })
        talk.close()
        let out = await talk.rest()
        return Said(code: await talk.end(), out: out, err: talk.err)
    }
}

final class Kept: @unchecked Sendable {  // The text is only touched under the lock.
    private let lock = NSLock()
    private var kept = ""
    var text: String { lock.lock(); defer { lock.unlock() }; return kept }
    @Sendable func add(_ s: String) { lock.lock(); kept += s; lock.unlock() }
}

/// A running program that a test writes to and reads from.
final class Talk: @unchecked Sendable {  // Used by one test, one step after the other.
    /// The built `meetings` lies beside the tests.
    static let program: URL = {
        let paths = CommandLine.arguments + Bundle.allBundles.map(\.bundlePath)
        for path in paths {
            if let end = path.range(of: ".xctest") { return URL(fileURLWithPath: String(path[..<end.lowerBound])).deletingLastPathComponent().appendingPathComponent("meetings") }
        }
        return Bundle.main.bundleURL.appendingPathComponent("meetings")
    }()

    let process = Process()
    private let input = Pipe(), output = Pipe()
    private let errors = FileManager.default.temporaryDirectory.appendingPathComponent("err-\(UUID().uuidString)")
    private var waiting: [UInt8] = []
    var err: String { (try? String(contentsOf: errors, encoding: .utf8)) ?? "" }

    init(_ arguments: [String], _ environment: [String: String], program: URL = Talk.program, nonBlocking: Bool = false) throws {
        // Without this, writing to a program that has ended would end the tests.
        signal(SIGPIPE, SIG_IGN)
        _ = FileManager.default.createFile(atPath: errors.path, contents: nil)
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        if nonBlocking {
            let fd = input.fileHandleForReading.fileDescriptor
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
        process.standardOutput = output
        process.standardError = try FileHandle(forWritingTo: errors)
        try process.run()
    }

    deinit {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: errors)
    }

    func send(_ line: String) { send(Data((line + "\n").utf8)) }
    func send(_ data: Data) { try? input.fileHandleForWriting.write(contentsOf: data) }
    func close() { try? input.fileHandleForWriting.close() }
    /// As `| head` does when it has enough.
    func stopReading() { try? output.fileHandleForReading.close() }

    /// The next line, or nil when there is none within `seconds` or the program has closed its output.
    func line(within seconds: Double = 20) async -> String? {
        await withCheckedContinuation { c in
            Thread.detachNewThread { [self] in
                let until = Date() + seconds, fd = output.fileHandleForReading.fileDescriptor
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    if let end = waiting.firstIndex(of: 10) {
                        let line = String(decoding: waiting[..<end], as: UTF8.self)
                        waiting.removeFirst(end + 1)
                        return c.resume(returning: line)
                    }
                    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let left = Int32(max(0, until.timeIntervalSinceNow * 1000))
                    guard left > 0, poll(&p, 1, left) > 0 else { return c.resume(returning: nil) }
                    let n = read(fd, &buffer, buffer.count)
                    guard n > 0 else { return c.resume(returning: nil) }
                    waiting += buffer[..<n]
                }
            }
        }
    }

    /// Everything until the output is closed.
    func rest() async -> String {
        var out = ""
        while let next = await line() { out += next + "\n" }
        defer { waiting = [] }
        return out + String(decoding: waiting, as: UTF8.self)
    }

    /// The exit code. A program that does not end by itself is stopped and gives -1.
    func end(within seconds: Double = 20) async -> Int32 {
        let until = Date() + seconds
        while process.isRunning {
            if Date() > until { process.terminate(); return -1 }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return process.terminationReason == .exit ? process.terminationStatus : -2
    }
}

func line(_ id: Int, _ speaker: String, _ start: Double, _ text: String, unsure: Bool = false, missing: String? = nil) -> TranscriptLine {
    TranscriptLine(id: id, channel: speaker == "Me" ? .me : .them, speaker: speaker, start: start, end: start + 2, text: text, unsure: unsure, missing: missing)
}
