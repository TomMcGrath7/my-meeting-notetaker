import Foundation
import MeetingKit

/// One call of the command line.
struct Command {
    let typed: Typed
    let library: Library
    var console: Console
    let environment: [String: String]
    let settings: MeetingSettings
    /// Nil where there is no Mac.
    let devices: Devices?

    var store: MeetingStore { library.store }

    func run(_ spec: CommandSpec) async throws -> Int32 {
        switch spec.name {
        case "list": try list()
        case "show": try show()
        case "transcript": try transcript()
        case "summary": try text("summary", \.summary, none: "has no summary yet. Make one with `meetings summarise`.")
        case "notes": try text("notes", \.notes, none: "has no notes.")
        case "search": return try await search()
        case "follow": try await follow()
        case "path": try path()
        case "summarise": try await summarise()
        case "record":
            // Neither the recording nor its end may wait for whoever reads the lines.
            let (console, finish) = self.console.inBackground()
            defer { finish() }
            var command = self
            command.console = console
            return try await command.record()
        case "watch": try await watch()
        case "import": return try importOldRuns()
        case "doctor":
            try nothingMore(0)
            return try await Doctor(library: library, environment: environment, settings: settings).report(typed.json, console)
        case "mcp":
            try nothingMore(0)
            return await MCPServer(library: library).serve(console)
        case "version":
            try nothingMore(0)
            if typed.json { print(["version": MeetingTools.version]) } else { console.out("meetings \(MeetingTools.version)\n") }
        default: throw UsageProblem("There is no command \"\(spec.name)\".")
        }
        return 0
    }

    // MARK: helpers

    func print(_ value: some Encodable) { console.out(SafeText.json(Self.json(value)) + "\n") }

    static func json(_ value: some Encodable, pretty: Bool = true) -> String {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    func nothingMore(_ n: Int) throws {
        if typed.words.count > n { throw UsageProblem("\"\(typed.words[n])\" is one word too many. Put quotes around a name with spaces.") }
    }

    private func meeting() throws -> Meeting {
        guard let name = typed.words.first else { throw UsageProblem("Which meeting? Give an id, a part of one, or \"last\".") }
        return try library.meeting(name)
    }

    /// A date that cannot be read is a typing mistake.
    private func date(_ name: String, isEnd: Bool = false) throws -> Date? {
        do { return try typed.values[name].map { try library.clock.moment($0, isEnd: isEnd) } } catch { throw UsageProblem("\(error)") }
    }

    func warn(_ problems: [String]) { for p in problems { console.err("note: \(SafeText.line(p))\n") } }

    // MARK: reading

    private func list() throws {
        try nothingMore(0)
        let page = try library.list(.init(from: date("from"), until: date("to", isEnd: true), person: typed.values["person"], app: typed.values["app"],
                                          title: typed.values["title"], limit: typed.number("limit", 1...100_000) ?? 20))
        let infos = try page.meetings.map(library.info)
        if typed.json {
            struct Out: Encodable { var meetings: [Library.Info]; var more: Bool; var problems: [String] }
            return print(Out(meetings: infos, more: page.more, problems: page.broken))
        }
        for m in infos {
            var row = SafeText.line(m.id)
            // The folder keeps its name when the title changes.
            if !row.hasSuffix(SafeText.line(m.title)) { row += "  (\(SafeText.line(m.title)))" }
            row += "  \(m.state)"
            if let n = m.minutes { row += ", \(n) min" }
            if let app = m.app { row += ", \(SafeText.line(app))" }
            if !m.problems.isEmpty { row += ", \(several(m.problems.count, "note"))" }
            console.out(row + "\n")
        }
        if infos.isEmpty { console.err("No meetings\(typed.values.keys.contains { $0 != "root" } ? " fit" : " yet in \(store.root.path)").\n") }
        if page.more { console.err("There are more. Use --limit to see them.\n") }
        warn(page.broken)
    }

    private func show() throws {
        let m = try meeting()
        try nothingMore(1)
        var info = try library.info(m)
        if let doubt = store.summaryDoubt(m) { info.problems.append(doubt) }
        typed.json ? print(info) : console.out(library.describe(info))
    }

    struct TranscriptOut: Encodable { var id: String; var title: String; var state: String; var problems: [String]; var lines: [TranscriptLine] }

    private func transcript() throws {
        let m = try meeting()
        try nothingMore(1)
        var lines = try store.transcript(m.id)
        func time(_ name: String) throws -> Double? {
            do { return try typed.values[name].map(Clockwork.seconds) } catch { throw UsageProblem("\(error)") }
        }
        if let from = try time("from") { lines.removeAll { $0.end < from } }
        if let to = try time("to") { lines.removeAll { $0.start > to } }
        if let range = typed.values["lines"] {
            let ends = range.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            guard (1...2).contains(ends.count), let a = ends[0], let b = ends[ends.count - 1], a <= b else {
                throw UsageProblem("--lines must look like 12 or 12-30, not \"\(range)\".")
            }
            lines.removeAll { !(a...b).contains($0.id) }
        }
        if typed.json { return print(TranscriptOut(id: m.id.rawValue, title: m.title, state: m.state.rawValue, problems: m.problems, lines: lines)) }
        warn(m.problems)
        for line in lines { console.out(Library.show(line) + "\n") }
        if lines.isEmpty { console.err(typed.values.keys.contains { $0 != "root" } ? "Nothing was said there.\n" : "This meeting has no transcript.\n") }
    }

    private func text(_ what: String, _ file: KeyPath<MeetingFiles, URL>, none: String) throws {
        let m = try meeting()
        try nothingMore(1)
        guard let text = try store.text(at: store.files(m.id)[keyPath: file]), !text.allSatisfy(\.isWhitespace) else {
            throw ToolProblem("\"\(m.id)\" \(none)")
        }
        let doubt = what == "summary" ? store.summaryDoubt(m) : nil
        if typed.json {
            var out = ["id": m.id.rawValue, "title": m.title, what: text, "madeBy": m.madeBy[what] ?? "you"]
            out["note"] = doubt
            return print(out)
        }
        warn([doubt].compactMap { $0 })
        console.out(SafeText.text(text) + (text.hasSuffix("\n") ? "" : "\n"))
    }

    private func search() async throws -> Int32 {
        guard !typed.words.isEmpty else { throw UsageProblem("What should be searched for?") }
        let query = SearchQuery(typed.words.joined(separator: " "), from: try date("from"), until: try date("to", isEnd: true), person: typed.values["person"],
                                app: typed.values["app"], limit: try typed.number("limit", 1...1000) ?? 20, offset: try typed.number("skip", 0...100_000) ?? 0)
        let results = try await library.index.search(query)
        if typed.json {
            struct Out: Encodable { var results: [Library.Hit]; var more: Bool; var hasAllWords: Bool; var problems: [String] }
            print(Out(results: results.hits.map(Library.hit), more: results.more, hasAllWords: results.hasAllWords, problems: results.problems))
        } else {
            if !results.hasAllWords { console.err("No meeting has all of these words. These have some of them.\n") }
            console.out(console.isTerminal ? Library.show(results.hits, "\u{1B}[1m", "\u{1B}[0m") : Library.show(results.hits, "", ""))
            if results.hits.isEmpty { console.err("Nothing found.\n") }
            if results.more { console.err("There is more: --skip \(query.offset + query.limit)\n") }
            warn(results.problems)
        }
        return results.hits.isEmpty ? 1 : 0
    }

    private func path() throws {
        let m = try meeting()
        try nothingMore(2)
        let files = try store.files(m.id)
        let url: URL
        switch typed.words.dropFirst().first {
        case nil: url = files.folder
        case "transcript": url = files.transcript
        case "summary": url = files.summary
        case "notes": url = files.notes
        case "facts": url = files.facts
        case "audio": url = files.audioFolder
        case let other?: throw UsageProblem("\"\(other)\" is not one of transcript, summary, notes, facts and audio.")
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolProblem("\(url.path) is not there.") }
        // Not made safe: a path that was changed would lead nowhere. Folder names never hold control characters.
        typed.json ? print(["id": m.id.rawValue, "path": url.path]) : console.out(url.path + "\n")
    }

    /// New lines, until the recording has ended. Lines come in the order in which they were finished.
    private func follow() async throws {
        try nothingMore(1)
        var wanted: Meeting
        if typed.words.isEmpty {
            guard let running = try library.running() else { throw ToolProblem("No call is being recorded right now.") }
            wanted = running
        } else {
            wanted = try meeting()
        }
        if !typed.json { console.err("\(SafeText.line(wanted.title)), \(library.clock.show(wanted.start))\n") }
        let file = try store.files(wanted.id).transcript.path
        var shown = Set<Int>(), size = -1
        while true {
            // The state first: what was written before the recording ended is then still shown.
            wanted = try store.load(wanted.id)
            // The careful transcript has other line numbers. It is not a continuation of this one.
            if !shown.isEmpty, wanted.madeBy["transcript"] != nil { break }
            let now = (try? FileManager.default.attributesOfItem(atPath: file)[.size] as? NSNumber)?.intValue ?? 0
            if now != size {
                size = now
                for line in try store.transcript(wanted.id) where shown.insert(line.id).inserted {
                    console.out((typed.json ? SafeText.json(Self.json(line, pretty: false)) : Library.show(line)) + "\n")
                }
            }
            if wanted.state != .recording { break }
            try await Task.sleep(for: .milliseconds(300))
        }
        if !typed.json { console.err("The recording has ended.\n") }
    }

    // MARK: writing the summary

    private func summarise() async throws {
        let m = try meeting()
        try nothingMore(1)
        guard let name = typed.values["model"] ?? settings.summaryModel else {
            throw UsageProblem("Name a model with --model. `ollama list` shows the ones you have.")
        }
        let window = try typed.number("window", 2048...1_048_576) ?? 32_768
        let server = try (typed.values["server"] ?? settings.summaryServer).map { try OllamaServer($0) } ?? OllamaServer.fromEnvironment(environment)
        if !server.isThisMachine { console.err("The transcript goes to \(SafeText.line(server.address)), over a connection that is not encrypted.\n") }
        let model = try await OllamaModel.open(name, on: server, contextLimit: window)
        let console = console
        let text = try await Summariser(model: model, language: typed.values["language"] ?? settings.summaryLanguage).summarise(m.id, in: store) { console.err(SafeText.line($0) + "\n") }
        AfterCall.summaryWasMade(m.id, in: store)
        let file = try store.files(m.id).summary.path
        if typed.json { return print(["id": m.id.rawValue, "madeBy": model.name, "path": file, "summary": text]) }
        console.out(SafeText.text(text))
        console.err("Written to \(file)\n")
    }
}

/// What is there, what is missing, and what to do about it.
struct Doctor {
    let library: Library
    let environment: [String: String]
    let settings: MeetingSettings

    struct Check: Encodable, Equatable {
        enum Level: String, Encodable { case good, note, bad }
        var level: Level
        var text: String
    }

    func report(_ json: Bool, _ console: Console) async throws -> Int32 {
        let checks = await self.checks()
        let isGood = !checks.contains { $0.level == .bad }
        if json {
            struct Out: Encodable { var good: Bool; var checks: [Check] }
            console.out(SafeText.json(Command.json(Out(good: isGood, checks: checks))) + "\n")
        } else {
            for c in checks { console.out("\(c.level == .good ? "ok  " : c.level == .note ? "note" : "BAD ")  \(SafeText.line(c.text))\n") }
        }
        return isGood ? 0 : 1
    }

    func checks() async -> [Check] {
        await meetings() + index() + ollama()
    }

    private func meetings() -> [Check] {
        let root = library.store.root.path, fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: root, isDirectory: &isFolder) else {
            return [Check(level: .note, text: "There are no meetings yet: \(root) is made with the first recording. For another folder set MEETINGS_HOME.")]
        }
        guard isFolder.boolValue, fm.isReadableFile(atPath: root) else { return [Check(level: .bad, text: "\(root) is not a folder that can be read.")] }
        var out: [Check] = []
        if !fm.isWritableFile(atPath: root) { out.append(Check(level: .bad, text: "\(root) cannot be written, so nothing can be recorded there.")) }
        do {
            let (meetings, broken) = try library.store.list()
            out.append(Check(level: .good, text: "\(several(meetings.count, "meeting")) in \(root)"))
            out += broken.map { Check(level: .bad, text: $0.description) }
            for m in meetings where m.state == .recording {
                // Nobody talks for twelve hours. A call that runs is not a fault.
                let isOld = library.clock.now().timeIntervalSince(m.start) > 12 * 3600
                out.append(Check(level: isOld ? .bad : .note, text: isOld
                    ? "\"\(m.id)\" was never finished: the app died while it was recording. Start the app once, it repairs the files."
                    : "\"\(m.id)\" is being recorded now."))
            }
            let waiting = meetings.filter { ($0.state == .recorded || $0.state == .transcribed) && $0.madeBy["summary"] == nil }.count
            if waiting > 0 { out.append(Check(level: .note, text: "\(waiting) meeting\(waiting == 1 ? " has" : "s have") no summary yet.")) }
            let open = meetings.filter { m in
                let mode = (try? fm.attributesOfItem(atPath: library.store.files(m.id).folder.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
                return mode & 0o077 != 0
            }.count
            if open > 0 { out.append(Check(level: .note, text: "Other users of this machine can look into \(several(open, "meeting folder")). `chmod -R go= \"\(root)\"` closes them.")) }
        } catch {
            out.append(Check(level: .bad, text: "The meetings cannot be listed: \(SafeText.sentence(error))"))
        }
        return out
    }

    private func index() async -> [Check] {
        do {
            let state = try await library.index.update()
            return [Check(level: .good, text: "Search works: \(several(state.meetings, "meeting")) in the index.")]
                + state.problems.map { Check(level: .bad, text: $0) }
        } catch { return [Check(level: .bad, text: "Search does not work: \(SafeText.sentence(error))")] }
    }

    /// Only summaries need it, so without it everything else is still good.
    private func ollama() async -> [Check] {
        do {
            let server = try settings.ollama(environment)
            let far = server.isThisMachine ? [] : [Check(level: .note, text: "Summaries are made at \(server.address): transcripts go there over a connection that is not encrypted.")]
            let models = try await server.models().filter(\.runsHere)
            if models.isEmpty { return far + [Check(level: .note, text: "Ollama runs but has no model of its own. Get one with `ollama pull <name>` to make summaries.")] }
            return far + [Check(level: .good, text: "Ollama runs with these models for summaries: \(models.map(\.name).joined(separator: ", "))")]
        } catch { return [Check(level: .note, text: "No summaries for now: \(SafeText.sentence(error))")] }
    }
}
