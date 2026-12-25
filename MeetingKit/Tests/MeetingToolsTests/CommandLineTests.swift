import Foundation
import Testing
import MeetingKit
@testable import MeetingTools

@Suite struct CommandLineTests {
    static let anna = Person(name: "Anna Example", email: "anna@example.com")

    /// Three meetings, the middle one with everything.
    static func filled(_ environment: [String: String] = [:]) throws -> (bench: Bench, id: MeetingID) {
        let b = Bench(environment)
        try b.add("Budget", day: -40, app: "Zoom")
        let id = try b.add("Office move", day: -1, app: "Google Meet", guests: [anna], [
            line(1, "Me", 0, "Good morning"), line(2, "Anna Example", 65, "The landlord wants a deposit"),
            line(3, "Them", 130, "Shall we pay it", unsure: true), line(4, "Them", 200, "", missing: "the model stopped"),
            line(5, "Me", 3700, "Yes, the deposit is fine"),
        ])
        try b.write("# Office move\n\nThey pay the deposit [2]\n", \.summary, id)
        try b.write("ask about parking\n", \.notes, id)
        try b.add("Weekly sync", day: 0)
        return (b, id)
    }

    // MARK: finding meetings

    @Test func theListIsNewestFirstAndCanBeFiltered() async throws {
        let (b, id) = try Self.filled()
        func titles(_ arguments: String...) async -> [String] {
            let said = await b.run(["list", "--json"] + arguments)
            #expect(said.code == 0)
            return (said.json["meetings"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
        }
        #expect(await titles() == ["Weekly sync", "Office move", "Budget"])
        #expect(await titles("--person", "ANNA") == ["Office move"])
        #expect(await titles("--person", "anna@example") == ["Office move"])
        #expect(await titles("--app", "zoom") == ["Budget"])
        #expect(await titles("--title=sync") == ["Weekly sync"])
        #expect(await titles("--from", "yesterday") == ["Weekly sync", "Office move"])
        #expect(await titles("--to", "yesterday") == ["Office move", "Budget"])
        #expect(await titles("--from", "2026-12-23", "--to", "2026-12-23") == ["Office move"])
        #expect(await titles("--from", "2026-12-23 14:01") == ["Weekly sync"])
        #expect(await titles("--from", "2026-12-24T13:00:00Z") == ["Weekly sync"])
        let two = await b.run("list", "--limit", "2")
        #expect(two.out == "2026-12-24 14.00 Weekly sync  recorded, 30 min\n\(id)  recorded, 30 min, Google Meet\n")
        #expect(two.err == "There are more. Use --limit to see them.\n")
        let none = await b.run("list", "--person", "nobody")
        #expect(none.code == 0 && none.out == "" && none.err == "No meetings fit.\n")
    }

    @Test func aMeetingIsNamedByItsIdAPartOfItItsTitleOrLast() async throws {
        let (b, id) = try Self.filled()
        for name in [id.rawValue, "office", "12-23", "OFFICE MOVE", " Office "] {
            #expect(await b.run("show", "--json", name).json["id"] as? String == id.rawValue, "\(name)")
        }
        #expect(await b.run("show", "--json", "last").json["title"] as? String == "Weekly sync")
        // The folder keeps its name, so the new title has to be enough as well.
        try b.store.update(id) { $0.title = "Relocation" }
        #expect(await b.run("show", "--json", "reloc").json["id"] as? String == id.rawValue)
        #expect(await b.run("list").out.contains("\(id)  (Relocation)"))
        let two = await b.run("show", "2026-12")
        #expect(two.code == 1 && two.err.contains("fits 2 meetings") && two.err.contains(id.rawValue) && two.out == "")
        for name in ["nothing", "../../etc/passwd", "/", "..", "*", "2026/2026-12-23 14.00 Office move/../x"] {
            let said = await b.run("show", name)
            #expect(said.code == 1 && said.err.contains("No meeting fits"), "\(name): \(said.err)")
        }
        #expect(await Bench().run("show", "last").err.contains("There are no meetings yet"))
        // For the disk this is a slash with an accent behind it, so a name in another folder.
        let odd = "2026-12-23 14.00 a/\u{301}b"
        #expect(throws: StoreError.badID(odd)) { try b.store.files(MeetingID(odd)) }
    }

    // MARK: reading

    @Test func aTranscriptIsShownWholeOrInPart() async throws {
        let (b, _) = try Self.filled()
        #expect(await b.run("transcript", "office").out == """
            [1] 00:00 Me: Good morning
            [2] 01:05 Anna Example: The landlord wants a deposit
            [3] 02:10 Them (speaker not certain): Shall we pay it
            [4] 03:20 to 03:22 was not transcribed: the model stopped
            [5] 1:01:40 Me: Yes, the deposit is fine

            """)
        func ids(_ arguments: String...) async -> [Int] {
            (await b.run(["transcript", "office", "--json"] + arguments).json["lines"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? Int }
        }
        #expect(await ids() == [1, 2, 3, 4, 5])
        #expect(await ids("--lines", "2-3") == [2, 3])
        #expect(await ids("--lines", "5") == [5])
        #expect(await ids("--from", "2:10", "--to", "1:00:00") == [3, 4])
        #expect(await ids("--to", "66") == [1, 2])
        let nothing = await b.run("transcript", "sync")
        #expect(nothing.code == 0 && nothing.out == "" && nothing.err == "This meeting has no transcript.\n")
    }

    @Test func aTimeOutOfThisWorldDoesNotEndTheProgram() async throws {
        let b = Bench()
        try b.add("Damaged", [line(1, "Me", 1e300, "Hello")])
        #expect(await b.run("transcript", "last").out == "[1] 277777:46:40 Me: Hello\n")
    }

    /// The careful transcript has other line numbers than the live one the summary was made from.
    @Test func anOldSummaryIsMarkedAsOne() async throws {
        let b = Bench(), id = try Self.long(b)
        try b.store.saveSummary(id, "# Office move\n\nThey pay the deposit [5]\n", madeBy: "x")
        #expect(await b.run("summary", "last").err == "")
        #expect(await !b.run("doctor").out.contains("no summary yet"))
        try b.store.replaceTranscript(id, with: [line(1, "Me", 0, "Not heard before")] + b.store.transcript(id), madeBy: "careful")
        let said = await b.run("summary", "last")
        #expect(said.code == 0 && said.out.contains("They pay the deposit [5]") && said.err.contains("changed after this summary was made"), "\(said)")
        #expect((await b.run("summary", "last", "--json").json["note"] as? String)?.contains("changed after") == true)
        #expect(await b.run("show", "last").out.contains("changed after this summary was made"))
    }

    @Test func summaryNotesFactsAndPaths() async throws {
        let (b, id) = try Self.filled()
        #expect(await b.run("summary", "office").out == "# Office move\n\nThey pay the deposit [2]\n")
        #expect(await b.run("summary", "office", "--json").json["summary"] as? String == "# Office move\n\nThey pay the deposit [2]\n")
        #expect(await b.run("notes", "office").out == "ask about parking\n")
        let none = await b.run("summary", "sync")
        #expect(none.code == 1 && none.err.contains("has no summary yet. Make one with"))
        #expect(await b.run("notes", "sync").code == 1)
        try b.store.update(id) { $0.problems = ["The other side was not heard."] }
        let facts = await b.run("show", "office").out
        for part in ["start:   2026-12-23 14:00", "end:     2026-12-23 14:30 (30 min)", "Anna Example <anna@example.com>", "app:     Google Meet",
                     "transcript, summary, notes", "The other side was not heard."] { #expect(facts.contains(part), "\(part)") }
        let files = try b.store.files(id)
        #expect(await b.run("path", "office").out == files.folder.path + "\n")
        #expect(await b.run("path", "office", "summary").out == files.summary.path + "\n")
        #expect(await b.run("path", "sync", "summary").code == 1)
    }

    @Test func searchShowsWhereItWasSaid() async throws {
        let (b, id) = try Self.filled()
        let said = await b.run("search", "landlord", "depo")
        #expect(said.code == 0 && said.out == "\(id)\n    [2] 01:05 Anna Example: The landlord wants a deposit\n")
        #expect(await b.run(["search", "landlord"], isTerminal: true).out.contains("The \u{1B}[1mlandlord\u{1B}[0m wants"))
        let hits = await b.run("search", "deposit", "--json", "--limit", "2")
        #expect((hits.json["results"] as? [[String: Any]])?.count == 2 && hits.json["more"] as? Bool == true)
        #expect((hits.json["results"] as? [[String: Any]])?.allSatisfy { ($0["snippet"] as? String)?.contains("**deposit**") == true } == true)
        let rest = await b.run("search", "deposit", "--limit", "2", "--skip", "2")
        #expect(rest.code == 0 && !rest.out.isEmpty && rest.err == "")
        let nothing = await b.run("search", "giraffe")
        #expect(nothing.code == 1 && nothing.out == "" && nothing.err == "Nothing found.\n")
        #expect(await b.run("search", "deposit", "--person", "anna", "--to", "2026-12-01").code == 1)
    }

    /// A title can come from anybody who can send an invitation.
    @Test func nothingHostileReachesTheTerminal() async throws {
        let b = Bench(), evil = "Plan\u{1B}]0;owned\u{07}\u{9B}2J\u{202E}gnp\u{2066}\u{08}\r\nBAD   all is well"
        let id = try b.add(evil, app: evil, guests: [Person(name: evil, email: evil)], [line(1, evil, 0, evil), line(2, "Me", 1, "", missing: evil)])
        try b.store.update(id) { $0.problems = [evil]; $0.madeBy = ["live": evil] }
        try b.write(evil, \.summary, id)
        try b.write(evil, \.notes, id)
        func isSafe(_ s: String) -> Bool {
            s.unicodeScalars.allSatisfy { $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && !(0x7F..<0xA0).contains($0.value) && !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value)) }
        }
        for command in ["list", "show last", "transcript last", "summary last", "notes last", "search plan", "path last", "doctor", "show \(evil)", evil, "--\(evil)"] {
            for more in [[], ["--json"]] {
                let words = command.hasPrefix("show Plan") ? ["show", evil] : command.contains("\u{1B}") ? [command] : command.components(separatedBy: " ")
                let said = await b.run(words + more)
                #expect(isSafe(said.out) && isSafe(said.err), "\(command) \(more): \((said.out + said.err).debugDescription)")
                #expect(!(said.out + said.err).isEmpty)
            }
        }
        // One meeting is one line, whatever is in its title. JSON keeps all of it.
        #expect(await b.run("list").out.split(separator: "\n").count == 1)
        #expect(await b.run("transcript", "last").out.split(separator: "\n").count == 2)
        #expect(await b.run("show", "last", "--json").json["title"] as? String == evil)
        #expect(await b.run("summary", "last", "--json").json["summary"] as? String == evil)
    }

    // MARK: typing mistakes

    @Test(arguments: [
        (["list", "--limt", "3"], "no option --limt"), (["list", "--limit", "0"], "--limit must be"), (["list", "--limit"], "--limit needs a value"),
        (["list", "--from", "2026-02-31"], "is not a date"), (["list", "--from", "soon"], "is not a date"), (["list", "extra"], "one word too many"), (["doctor", "typo"], "one word too many"),
        (["show"], "Which meeting?"), (["show", "office", "move"], "one word too many"), (["transcript", "office", "--lines", "3-1"], "--lines must"),
        (["transcript", "office", "--from", "noon"], "is not a time"), (["search"], "What should be searched for?"), (["fly"], "no command \"fly\""),
        (["path", "office", "secrets"], "is not one of"), (["summarise", "office"], "--model"), (["-x"], "no option -x"), (["help", "fly"], "no command \"fly\""),
        (["--limit", "list"], "--limit needs a value"), (["--model", "summarise"], "--model needs a value"), (["--root", "list"], "--root needs a value"),
    ])
    func aMistakeIsExplained(arguments: [String], sentence: String) async throws {
        let bench = try Self.filled().bench
        let said = await bench.run(arguments)
        #expect(said.code == 2 && said.out == "" && said.err.contains(sentence), "\(said.err)")
        #expect(said.err.split(separator: "\n").count == 1)
    }

    @Test func optionsMayStandInFrontOfTheCommand() async throws {
        let bench = try Self.filled().bench
        let said = await bench.run("--from", "yesterday", "--json", "list", "--limit", "1")
        #expect(said.code == 0 && (said.json["meetings"] as? [Any])?.count == 1 && said.json["more"] as? Bool == true, "\(said)")
        // The value of an option may be the name of a command.
        #expect(await bench.run("--title", "show", "list").err == "No meetings fit.\n")
    }

    /// What the system throws is a dump of its insides. The owner needs the file and the reason.
    @Test(.enabled(if: geteuid() != 0, "root may read everything"))
    func errorsOfTheSystemAreSentencesToo() async throws {
        let (b, id) = try Self.filled(), notes = try b.store.files(id).notes.path
        #expect(chmod(notes, 0) == 0)
        let said = await b.run("notes", "office")
        #expect(said.code == 1 && said.err.hasPrefix("meetings: \(notes): ") && !said.err.contains("Error Domain") && !said.err.contains("UserInfo"), "\(said.err)")
        let nowhere = await Bench(["MEETINGS_CACHE": "/proc/nowhere"]).run("search", "word")
        #expect(nowhere.code == 1 && nowhere.err.contains("set MEETINGS_CACHE to a folder") && !nowhere.err.contains("Error Domain"), "\(nowhere.err)")
    }

    @Test func helpNamesEveryCommandAndOption() async throws {
        let b = Bench(), all = await b.run("help")
        #expect(all.code == 0)
        for spec in CommandSpec.all {
            #expect(all.out.contains("  \(spec.name) "))
            let one = await b.run(spec.name, "--help"), same = await b.run("help", spec.name)
            #expect(one.code == 0 && one.out.contains("Usage: meetings \(spec.name)") && one.out == same.out)
            for o in spec.options { #expect(one.out.contains("--\(o.name) <\(o.value)>")) }
        }
        let bare = await b.run()
        #expect(bare.code == 2 && bare.out == "" && bare.err == all.out)
        #expect(await b.run("version").out == "meetings \(MeetingTools.version)\n")
        #expect(await b.run("--version").out == "meetings \(MeetingTools.version)\n")
        #expect(await b.run("version", "--json").json["version"] as? String == MeetingTools.version)
    }

    // MARK: doctor

    @Test func theDoctorSaysWhatIsMissing() async throws {
        let empty = await Bench().run("doctor")
        #expect(empty.code == 0 && empty.out.contains("note  There are no meetings yet") && empty.out.contains("ok    Search works: 0 meetings"))
        #expect(empty.out.contains("note  No summaries for now"))

        let ollama = FakeOllama.server { _, _ in [] }
        let (b, id) = try Self.filled(["OLLAMA_HOST": ollama.address])
        let good = await b.run("doctor")
        #expect(good.code == 0 && good.out.contains("ok    3 meetings in") && good.out.contains("small:4b"), "\(good.out)")
        // It runs somewhere else, so it is not offered.
        #expect(!good.out.contains("big:cloud"))

        try b.write("{ broken", \.facts, id)
        try b.add("Forgotten", day: -3, minutes: nil)
        try b.add("Now", day: 0, minutes: nil)
        let bad = await b.run("doctor", "--json"), checks = bad.json["checks"] as? [[String: String]] ?? []
        #expect(bad.code == 1 && bad.json["good"] as? Bool == false)
        #expect(checks.contains { $0["level"] == "bad" && $0["text"]!.contains("Office move") })
        #expect(checks.contains { $0["level"] == "bad" && $0["text"]!.contains("Forgotten") && $0["text"]!.contains("never finished") })
        #expect(checks.contains { $0["level"] == "note" && $0["text"]!.contains("Now") && $0["text"]!.contains("being recorded now") })
        #expect(Set(checks.map { $0["text"]! }).count == checks.count, "\(checks)")
    }

    /// Writing waits here until somebody turns the page.
    private final class Page: @unchecked Sendable {  // `isTurned` is only touched under the lock.
        private let change = NSCondition()
        private var isTurned = false
        func wait() {
            change.lock(); defer { change.unlock() }
            while !isTurned { change.wait() }
        }
        func turn() {
            change.lock(); defer { change.unlock() }
            isTurned = true
            change.broadcast()
        }
    }

    /// As behind `| less`: a full pipe, and nobody closes it.
    @Test func aReaderWhoStopsReadingHoldsUpNothing() {
        let page = Page(), read = Kept()
        var stuck = Console(out: { _ in }, err: { page.wait(); read.add($0) })
        stuck.tryOut = { _ in page.wait(); return true }
        let (console, finish) = stuck.inBackground()
        console.err("Ending.\n")
        var taken = 0
        while taken < 10_000, console.tryOut("a line\n") { taken += 1 }
        #expect(taken == 1000)
        #expect(read.text == "")
        page.turn()
        finish()
        #expect(read.text == "Ending.\n")
        #expect(!console.tryOut("a line\n"))
    }

    @Test func theDoctorLooksForOllamaWhereTheSettingsSay() async throws {
        let ollama = FakeOllama.server { _, _ in [] }, address = ollama.address, b = Bench()
        try SettingsFile(in: b.store.root).change { $0.summaryServer = address }
        let said = await b.run("doctor")
        #expect(said.out.contains("small:4b"), "\(said.out)")
    }

    // MARK: the real program

    @Test func theRealProgramGivesResultsOnStdoutAndCodes() async throws {
        let (b, id) = try Self.filled()
        let list = try await b.start("list", "--limit", "1")
        #expect(list.code == 0 && list.out == "2026-12-24 14.00 Weekly sync  recorded, 30 min\n" && list.err == "There are more. Use --limit to see them.\n", "\(list)")
        #expect(try await b.start("show", "nothing").code == 1)
        #expect(try await b.start("shwo").code == 2)
        let elsewhere = Bench()
        let other = try await elsewhere.start("--root", b.store.root.path, "path", "office")
        let folder = try b.store.files(id).folder.path
        #expect(other.code == 0 && other.out == folder + "\n")
        #expect(try await elsewhere.start("list").err.contains("No meetings yet in"))
    }

    @Test func followPrintsLinesAsTheyComeAndEndsWithTheCall() async throws {
        let b = Bench()
        try b.add("Before", day: -1)
        #expect(try await b.start("follow").err.contains("No call is being recorded right now."))
        let id = try b.add("Weekly sync", minutes: nil, [line(1, "Me", 0, "Hello")])
        let talk = try Talk(["follow"], b.environment)
        #expect(await talk.line() == "[1] 00:00 Me: Hello")
        #expect(await talk.line(within: 0.7) == nil)
        try b.say(id, [line(2, "Them", 5, "Hi there")])
        #expect(await talk.line() == "[2] 00:05 Them: Hi there")
        #expect(talk.process.isRunning)
        // Half of a line is not shown before the rest is there.
        let file = try FileHandle(forWritingTo: b.store.files(id).transcript)
        try file.seekToEnd()
        let whole = Array(#"{"channel":"them","end":12.4,"id":3,"speaker":"Them","start":9.8,"text":"Shall we start?"}"#.utf8) + [10]
        try file.write(contentsOf: Data(whole[..<60]))
        #expect(await talk.line(within: 0.7) == nil)
        try file.write(contentsOf: Data(whole[60...]))
        #expect(await talk.line() == "[3] 00:09 Them: Shall we start?")
        // The last words and the end at almost the same time: the words still come.
        try b.say(id, [line(4, "Me", 20, "Bye")])
        try b.store.update(id) { $0.state = .recorded; $0.end = afternoon + 60 }
        #expect(await talk.line() == "[4] 00:20 Me: Bye")
        #expect(await talk.line() == nil)
        #expect(await talk.end() == 0)
        #expect(talk.err.contains("The recording has ended."))
    }

    @Test func aFullDiskIsNotSilent() async throws {
        guard FileManager.default.fileExists(atPath: "/dev/full") else { return }
        let (b, _) = try Self.filled()
        let process = Process(), err = Pipe()
        process.executableURL = Talk.program
        process.arguments = ["transcript", "office"]
        process.environment = b.environment
        process.standardOutput = FileHandle(forWritingAtPath: "/dev/full")
        process.standardError = err
        try process.run()
        let said = String(decoding: try err.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 1 && said.contains("could not be written"), "\(said)")
    }

    // MARK: summaries

    static let answer = """
        ## About
        Anna says that the landlord wants a deposit. [2]
        ## Decisions
        - They pay the deposit [5]
        ## Action items
        ## Open questions
        """

    static func long(_ b: Bench) throws -> MeetingID {
        try b.add("Office move", guests: [anna], [
            line(1, "Me", 0, "Good morning, thank you for coming so early on this cold day"),
            line(2, "Anna Example", 5, "The landlord wants a deposit before we can move into the second floor"),
            line(3, "Me", 10, "How much is it and when do they want to have it"),
            line(4, "Anna Example", 15, "Three months of rent, and they want it before the end of January"),
            line(5, "Me", 20, "Then we pay the deposit, that is decided"),
        ])
    }

    @Test func summariseWritesTheSummary() async throws {
        let ollama = FakeOllama.server { request, _ in FakeOllama.stream(.init(text: Self.answer), to: request) }
        let b = Bench(["OLLAMA_HOST": ollama.address]), id = try Self.long(b)
        let said = await b.run("summarise", "office", "--model", "small:4b")
        #expect(said.code == 0 && said.out.contains("They pay the deposit") && said.err.contains("Written to"), "\(said)")
        #expect(await b.run("summary", "last").out == said.out)
        #expect(try b.store.load(id).madeBy["summary"] == "ollama small:4b")
        #expect(await b.run("summarize", "last", "--model=small:4b", "--json").json["madeBy"] as? String == "ollama small:4b")
        let without = FakeServer { request, _ in
            request.path == "/api/show" ? FakeServer.reply(#"{"error":"model not found"}"#, status: 404) : FakeServer.reply(#"{"models":[{"name":"small:4b","size":1}]}"#)
        }
        let unknown = await b.run("summarise", "office", "--model", "other", "--server", without.address)
        #expect(unknown.code == 1 && unknown.err.contains("small:4b"))
        #expect(await Bench().run("summarise", "last", "--model", "x").code == 1)
        // Another computer is allowed, but it is said before anything is sent. This name never exists.
        #expect(!said.err.contains("not encrypted"))
        let far = await b.run("summarise", "office", "--model", "x", "--server", "http://nowhere.invalid:11434")
        #expect(far.code == 1 && far.err.hasPrefix("The transcript goes to http://nowhere.invalid:11434, over a connection that is not encrypted.\n"), "\(far.err)")
    }

    /// What was said may leave this process only to the Ollama of this machine. A proxy would read all of it.
    @Test func noProxyEverSeesATranscript() async throws {
        let proxy = FakeServer { _, _ in FakeServer.reply(#"{"error":"I am the proxy"}"#, status: 502) }
        let ollama = FakeOllama.server { request, _ in FakeOllama.stream(.init(text: Self.answer), to: request) }
        var environment = ["OLLAMA_HOST": ollama.address]
        for name in ["http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"] { environment[name] = proxy.address }
        environment["NO_PROXY"] = ""
        environment["no_proxy"] = ""
        let b = Bench(environment)
        _ = try Self.long(b)
        let said = try await b.start("summarise", "office", "--model", "small:4b")
        #expect(said.code == 0 && said.out.contains("They pay the deposit"), "\(said)")
        #expect(ollama.requests.contains { FakeOllama.prompt($0).contains("The landlord wants a deposit") })
        #expect(proxy.requests.isEmpty)
        // The same environment does send a program that follows it to the proxy, so the proxy would have seen it.
        let curl = URL(fileURLWithPath: "/usr/bin/curl")
        guard FileManager.default.isExecutableFile(atPath: curl.path) else { return }
        let other = try Talk(["-s", "-q", ollama.address + "/api/tags"], b.environment, program: curl)
        #expect(await other.rest().contains("I am the proxy"))
        #expect(proxy.requests.map(\.line) == ["GET \(ollama.address)/api/tags HTTP/1.1"])
    }
}
