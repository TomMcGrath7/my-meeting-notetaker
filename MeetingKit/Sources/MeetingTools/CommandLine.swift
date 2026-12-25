import Dispatch
import Foundation
import MeetingKit
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Where a command writes: results to `out`, everything else to `err`.
public struct Console: Sendable {
    public var out: @Sendable (String) -> Void
    public var err: @Sendable (String) -> Void
    /// Whether `out` is a terminal, so that matches may be shown in bold.
    public var isTerminal: Bool
    /// Like `out`, but false when it could not be written, and the program goes on.
    var tryOut: @Sendable (String) -> Bool
    public init(out: @escaping @Sendable (String) -> Void, err: @escaping @Sendable (String) -> Void, isTerminal: Bool = false) {
        self.out = out
        self.err = err
        self.isTerminal = isTerminal
        tryOut = { out($0); return true }
    }

    /// The real one. Nothing is held back: `follow` and the MCP server are read while they run.
    public static var standard: Console {
        var console = Console(out: { text in
            guard put(text, 1) else {
                // A full disk behind `meetings transcript last > file` must not look like a short meeting.
                _ = put("meetings: the output could not be written: \(String(cString: strerror(errno))).\n", 2)
                exit(1)
            }
        }, err: { _ = put($0, 2) }, isTerminal: isatty(1) == 1)
        console.tryOut = { put($0, 1) }
        return console
    }

    /// The same for a command that must not wait: a reader who has stopped reading (`| less`, and nobody turns the
    /// page) holds up nothing then. `finish` gives what is still on its way a moment.
    func inBackground() -> (console: Console, finish: @Sendable () -> Void) {
        let write = tryOut, tell = err
        let lines = Backlog(write), said = Backlog { tell($0); return true }
        var console = self
        console.tryOut = { lines.add($0) }
        console.err = { _ = said.add($0) }
        return (console, { lines.finish(); said.finish() })
    }

    private static func put(_ text: String, _ file: Int32) -> Bool {
        var rest = Array(text.utf8)[...]
        while !rest.isEmpty {
            let n = rest.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
            if n >= 0 { rest = rest.dropFirst(n); continue }
            if errno == EAGAIN {
                // The other end made the pipe non-blocking and is slow.
                var p = pollfd(fd: file, events: Int16(POLLOUT), revents: 0)
                _ = poll(&p, 1, 1000)
            } else if errno != EINTR { return false }
        }
        return true
    }
}

/// Texts that are written one after the other on a thread of their own.
///
/// `@unchecked Sendable`: `waiting` and `works` are only touched under the lock of `change`.
final class Backlog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "meetings.output")
    private let change = NSCondition()
    private let write: @Sendable (String) -> Bool
    private var waiting = 0
    private var works = true

    init(_ write: @escaping @Sendable (String) -> Bool) { self.write = write }

    /// False from the moment that a text could not be written, or that a thousand of them wait for a reader.
    func add(_ text: String) -> Bool {
        change.lock(); defer { change.unlock() }
        works = works && waiting < 1000
        guard works else { return false }
        waiting += 1
        queue.async { [self] in
            let isWritten = write(text)
            change.lock(); defer { change.unlock() }
            waiting -= 1
            if !isWritten { works = false }
            change.broadcast()
        }
        return true
    }

    /// Returns when everything is written, and after two seconds at the latest.
    func finish() {
        let until = Date() + 2
        change.lock(); defer { change.unlock() }
        while waiting > 0, change.wait(until: until) {}
    }
}

/// The command was typed wrongly: exit code 2.
struct UsageProblem: Error, CustomStringConvertible {
    let description: String
    init(_ sentence: String) { description = sentence }
}

struct CommandSpec: Sendable {
    let name: String
    /// What stands behind the name in the help: `<id>`.
    let words: String
    let about: String
    /// Options with a value: name, what the value is called, explanation.
    var options: [(name: String, value: String, about: String)] = []
    /// Options that are on or off.
    var switches: [(name: String, about: String)] = []
    var details = ""

    static let all: [CommandSpec] = [
        CommandSpec(name: "list", words: "", about: "The meetings, newest first", options: [
            ("from", "date", "Only meetings from this day on"),
            ("to", "date", "Only meetings up to and including this day"),
            ("person", "name", "Only with this guest (part of the name or address)"),
            ("app", "name", "Only calls in this app"),
            ("title", "text", "Only titles with this text"),
            ("limit", "n", "How many (20)"),
        ]),
        CommandSpec(name: "show", words: "<meeting>", about: "The facts of one meeting: times, people, files, problems"),
        CommandSpec(name: "transcript", words: "<meeting>", about: "What was said, with the line numbers summaries point to", options: [
            ("from", "time", "Start at this time in the recording, like 12:30"),
            ("to", "time", "Stop at this time"),
            ("lines", "a-b", "Only these line numbers: 12 or 12-30"),
        ]),
        CommandSpec(name: "summary", words: "<meeting>", about: "The summary"),
        CommandSpec(name: "notes", words: "<meeting>", about: "What you typed yourself"),
        CommandSpec(name: "search", words: "<words...>", about: "Find words in titles, people, transcripts, summaries and notes", options: [
            ("from", "date", "Only meetings from this day on"),
            ("to", "date", "Only meetings up to and including this day"),
            ("person", "name", "Only meetings where this person was a guest or spoke"),
            ("app", "name", "Only calls in this app"),
            ("limit", "n", "How many (20)"),
            ("skip", "n", "Leave out the first n, for the next page"),
        ], details: """
            Put a phrase in quotes: meetings search '"second floor" landlord'. Case and accents do not matter, and
            the last word may be the beginning of one. The first search builds an index, which can take a while.
            """),
        CommandSpec(name: "follow", words: "[meeting]", about: "Print the lines of a running call as they come, until it ends"),
        CommandSpec(name: "path", words: "<meeting> [transcript|summary|notes|facts|audio]", about: "Where the files are"),
        CommandSpec(name: "summarise", words: "<meeting>", about: "Write the summary with a model of Ollama", options: [
            ("model", "name", "Which model, if not the one in settings.json (`ollama list` shows the ones you have)"),
            ("server", "address", "Where Ollama listens (OLLAMA_HOST, or 127.0.0.1:11434)"),
            ("language", "name", "Write in this language instead of that of the meeting"),
            ("window", "tokens", "Largest window to ask for (32768). More needs more memory, less means more parts"),
        ]),
        CommandSpec(name: "record", words: "", about: "Record a call or a meeting in a room, until Ctrl-C (needs a Mac)", options: [
            ("title", "text", "What to call the meeting"),
            ("minutes", "n", "End by itself after so many minutes"),
            ("from", "me.wav,them.wav", "Play these files as if they were a call. Works without a Mac"),
        ], details: """
            The lines go to the output as they are finished, everything else to the error output. The live engine and the
            model for the summary come from settings.json in the folder of the meetings.
            """),
        CommandSpec(name: "watch", words: "", about: "Tell what the app would see and ask right now, without recording (needs a Mac)", options: [
            ("calendar", "file.ics", "Take the meetings from this file instead of the Mac's calendar"),
        ]),
        CommandSpec(name: "import", words: "<folder>", about: "Make meetings of what notetaker.py wrote into this folder and those below it",
                    switches: [("dry-run", "Only tell what would be made")], details: """
            The old folders stay as they are. A recording that is there already is left out, so this can be run again.
            """),
        CommandSpec(name: "doctor", words: "", about: "Check what is there and what is missing"),
        CommandSpec(name: "mcp", words: "", about: "Serve the meetings to an agent: Model Context Protocol on stdin and stdout, read only"),
        CommandSpec(name: "version", words: "", about: "The version of this program"),
    ]

    static func named(_ word: String) -> CommandSpec? { all.first { $0.name == (word == "summarize" ? "summarise" : word) } }

    static let everywhere: [(name: String, value: String, about: String)] = [
        ("root", "folder", "The folder with the meetings (MEETINGS_HOME, or ~/Meetings)"),
    ]

    var help: String {
        var out = "\(about).\n\nUsage: meetings \(name)\(words.isEmpty ? "" : " \(words)")\((options.isEmpty && switches.isEmpty ? "" : " [options]"))\n\nOptions:\n"
        for s in switches { out += Self.row("--\(s.name)", s.about) }
        for o in options + Self.everywhere { out += Self.row("--\(o.name) <\(o.value)>", o.about) }
        if name != "mcp", name != "watch" { out += Self.row("--json", "Answer as JSON") }
        if words.contains("meeting") { out += "\n<meeting> is an id, a part of one that fits a single meeting, or \"last\".\n" }
        return out + (details.isEmpty ? "" : "\n\(details)\n")
    }

    private static func row(_ left: String, _ right: String) -> String {
        "  \(left)\(String(repeating: " ", count: max(2, 22 - left.count)))\(right)\n"
    }

    static var overview: String {
        "Your meetings: transcripts, summaries and search, from the plain files on this machine.\n\nUsage: meetings <command> [options]\n\nCommands:\n"
            + all.map { row($0.name, $0.about) }.joined()
            + "\nOptions for every command:\n" + everywhere.map { row("--\($0.name) <\($0.value)>", $0.about) }.joined()
            + row("--json", "Answer as JSON") + row("--help", "Explain a command")
            + "\nExit codes: 0 good, 1 not found or failed, 2 typed wrongly.\n"
    }
}

/// What was typed, sorted out.
struct Typed {
    var words: [String] = []
    var values: [String: String] = [:]
    var switches: Set<String> = []
    var json = false
    var help = false

    init(_ arguments: [String], _ spec: CommandSpec?) throws {
        let known = Set(((spec?.options ?? []) + CommandSpec.everywhere).map(\.name))
        var rest = arguments[...]
        while let arg = rest.popFirst() {
            if arg == "--" { words += rest; break }
            if arg == "--json" { json = true; continue }
            if arg == "--help" || arg == "-h" { help = true; continue }
            if let on = spec?.switches.first(where: { "--\($0.name)" == arg }) { switches.insert(on.name); continue }
            guard arg.hasPrefix("-"), arg.count > 1 else { words.append(arg); continue }
            let parts = arg.drop { $0 == "-" }.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard arg.hasPrefix("--"), let name = parts.first, known.contains(name) else {
                throw UsageProblem("There is no option \(arg)\(spec.map { " for \"meetings \($0.name)\"" } ?? "").")
            }
            guard let value = parts.count == 2 ? parts[1] : rest.popFirst(), !value.isEmpty else { throw UsageProblem("--\(name) needs a value.") }
            values[name] = value
        }
    }

    func number(_ name: String, _ range: ClosedRange<Int>) throws -> Int? {
        guard let text = values[name] else { return nil }
        guard let n = Int(text), range.contains(n) else { throw UsageProblem("--\(name) must be a whole number from \(range.lowerBound) to \(range.upperBound), not \"\(text)\".") }
        return n
    }
}

extension MeetingTools {
    /// The `meetings` command. Returns the exit code: 0 good, 1 not found or failed, 2 typed wrongly.
    public static func run(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment,
                           console: Console = .standard, timeZone: TimeZone = .current,
                           now: @escaping @Sendable () -> Date = { Date() }, devices: Devices? = nil) async -> Int32 {
        do {
            let place = commandPlace(arguments)
            guard let place, let spec = CommandSpec.named(arguments[place]) else {
                if arguments == ["--version"] { console.out("meetings \(version)\n"); return 0 }
                let typed = try Typed(arguments, nil)
                if let word = typed.words.first, word != "help" { throw UsageProblem("There is no command \"\(SafeText.line(word))\".") }
                if typed.words.count > 1 {
                    guard let wanted = CommandSpec.named(typed.words[1]) else { throw UsageProblem("There is no command \"\(SafeText.line(typed.words[1]))\".") }
                    console.out(wanted.help)
                    return 0
                }
                if typed.words.isEmpty, !typed.help { console.err(CommandSpec.overview); return 2 }
                console.out(CommandSpec.overview)
                return 0
            }
            let typed = try Typed(Array(arguments[..<place] + arguments[(place + 1)...]), spec)
            if typed.help { console.out(spec.help); return 0 }
            let named = typed.values["root"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            let file = named.map { SettingsFile(in: $0) } ?? SettingsFile(environment)
            let (settings, damage) = file.load()
            if let damage { console.err("note: \(SafeText.line(damage))\n") }
            let root = named ?? file.library(settings)
            let store = MeetingStore(root: root, timeZone: timeZone)
            let library = Library(store: store, index: SearchIndex(store: store, file: SearchIndex.defaultFile(for: store.root, environment)),
                                  clock: Clockwork(timeZone: timeZone, now: now))
            return try await Command(typed: typed, library: library, console: console, environment: environment, settings: settings,
                                     devices: devices).run(spec)
        } catch let problem as UsageProblem {
            console.err("meetings: \(SafeText.line(problem.description)) See `meetings help`.\n")
            return 2
        } catch {
            console.err("meetings: \(SafeText.line(SafeText.sentence(error)))\n")
            return 1
        }
    }

    /// Where the command stands. It may be behind options: `meetings --json list`, `meetings --from yesterday list`.
    private static func commandPlace(_ arguments: [String]) -> Int? {
        let withValue = Set((CommandSpec.all.flatMap(\.options) + CommandSpec.everywhere).map { "--\($0.name)" })
        var i = 0
        while i < arguments.count {
            if !arguments[i].hasPrefix("-") { return i }
            i += withValue.contains(arguments[i]) ? 2 : 1
        }
        // A forgotten value: in `meetings --limit list` the command stands in its place.
        return arguments.firstIndex { CommandSpec.named($0) != nil }
    }
}
