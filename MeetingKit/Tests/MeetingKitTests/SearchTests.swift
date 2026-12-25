import Foundation
import Testing
@testable import MeetingKit
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Meetings in a folder of their own with an index beside them, both gone after the test.
final class SearchBench {
    let temp = TempStore()
    var store: MeetingStore { temp.store }
    let file: URL
    let index: SearchIndex

    init() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("index-\(UUID().uuidString)/search.sqlite")
        index = SearchIndex(store: temp.store, file: file)
    }

    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    @discardableResult
    func add(_ title: String, day: Double = 0, app: String? = nil, guests: [String] = [], _ lines: [(String, String)] = []) throws -> MeetingID {
        let start = christmasEve + day * 86_400
        let event = CalendarEvent(id: "e", title: title, start: start, end: start, guests: guests.map { Person(name: $0, email: "\($0.prefix(3).lowercased())@example.com") })
        let m = try store.create(title: title, start: start, context: CallContext(app: app, event: event))
        try say(m.id, lines)
        return m.id
    }

    func say(_ id: MeetingID, _ lines: [(String, String)]) throws {
        let before = try store.transcript(id).count
        let w = try store.transcriptWriter(id)
        for (i, l) in lines.enumerated() { try w.append(line(before + i + 1, l.0, Double(before + i) * 10, l.1)) }
        try w.close()
    }

    func find(_ text: String) async throws -> [String] {
        try await index.search(SearchQuery(text)).hits.map { "\($0.meeting.rawValue.dropFirst(17)) \($0.place.rawValue)\($0.line.map { " \($0)" } ?? "")" }
    }
}

@Suite struct SearchTests {
    @Test func everythingOfAMeetingIsFound() async throws {
        let b = SearchBench()
        let id = try b.add("Office move", guests: ["Anna Example"], [("Me", "Good morning"), ("Anna Example", "The landlord wants a deposit")])
        try b.store.saveSummary(id, "# Office move\n\n> Note: Not transcribed: 00:01\n\nThey chose the **second** floor [2] 00:10\n\n## Decisions\n\n- Pay in advance [2]\n", madeBy: "x")
        try SafeFile.write("ask about parking\n", to: b.store.files(id).notes)
        #expect(try await b.find("move") == ["Office move title"])
        #expect(try await b.find("deposit") == ["Office move transcript 2"])
        #expect(try await b.find("floor") == ["Office move summary"])
        #expect(try await b.find("parking") == ["Office move notes"])
        #expect(Set(try await b.find("anna")) == ["Office move people", "Office move transcript 2"])
        #expect(try await b.find("example.com") == ["Office move people"])
        // A remark about a gap is not something that was said.
        #expect(try await b.find("transcribed").isEmpty)
        let hit = try #require(try await b.index.search(SearchQuery("landlord deposit")).hits.first)
        #expect(hit.meeting == id && hit.line == 2 && hit.time == 10 && hit.speaker == "Anna Example" && hit.title == "Office move")
        #expect(hit.start == christmasEve)
        #expect(hit.snippet("<", ">") == "The <landlord> wants a <deposit>")
        #expect(hit.snippet() == "The landlord wants a deposit")
    }

    @Test(arguments: [
        ("uber", true), ("ÜBER", true), ("über", true), ("Strasse", true), ("straße", true), ("mun", true), ("Münch", true), ("ünch", false),
        ("\"nach München\"", true), ("\"München nach\"", false), ("„nach München“", true), ("\"nach Münch\"", false), ("münch nach", false), ("nach münch", true),
        ("financiën", true), ("financien", true), ("mañana", true), ("MANANA", true), ("reunión mañana", true), ("nino", true), ("niño", true),
        ("don't", true), ("dont", false), ("C++", true), ("3.5", true), ("35", false), ("x-ray", true),
        // Decomposed letters, as some keyboards send them.
        ("mu\u{308}nchen", true), ("man\u{303}ana", true), ("reunio\u{301}", true),
        // "ss" and "ß" stand for each other, one by one and in capitals too.
        ("STRASSE", true), ("STRA\u{1E9E}E", true), ("Wasserstrasse", true), ("wa\u{DF}erstra\u{DF}e", true),
    ])
    func wordsAreFoundTheWayPeopleTypeThem(query: String, found: Bool) async throws {
        let b = SearchBench()
        try b.add("Mixed", [("Me", "Wir fahren über die Straße nach München"), ("Me", "De financiën zijn rond"), ("Me", "La reunión es mañana con el niño"),
                            ("Me", "I don't know, C++ version 3.5 and the x-ray"), ("Me", "Das Büro in der Wasserstraße")])
        let results = try await b.index.search(SearchQuery(query))
        #expect((results.hasAllWords && !results.hits.isEmpty) == found)
    }

    @Test(arguments: ["\"", "\"\"", "*", "a*", "(", ")", "AND", "NOT", "OR OR", "NEAR(a b)", "a AND", "body:x", "-x", "^a", "+", "a + b", "{a}", "'; DROP TABLE text; --",
                      "\u{0}", "a\u{0}b", "\\", "%", "_", "\u{1F469}\u{200D}\u{1F4BB}", "\u{301}", "🙂 a", "a\"b", "\"a", "\u{202E}a", "\u{2}a\u{3}", "日本", "ß", "“", "a “b", " \n\t "])
    func oddCharactersAreNeverAnError(query: String) async throws {
        let b = SearchBench()
        try b.add("AND OR NOT", [("Me", "a b x body near text")])
        _ = try await b.index.search(SearchQuery(query))
        #expect(try await b.find("near") == ["AND OR NOT transcript 1"], "the index survived")
        _ = try await b.index.search(SearchQuery("\(query) zzz", person: query, app: query))
    }

    @Test func aPastedPageIsAQueryToo() async throws {
        let b = SearchBench()
        try b.add("Long", [("Me", "a needle")])
        #expect(try await b.index.search(SearchQuery(String(repeating: "needle (hay) \"stack ", count: 20_000))).hits.count == 1)
    }

    @Test func wordsSpreadOverAMeetingFindItToo() async throws {
        let b = SearchBench()
        try b.add("Spread", day: 1, [("Me", "The budget is gone"), ("Anna", "Then we ask the bank")])
        try b.add("Together", [("Me", "The bank sees the budget")])
        try b.add("Half", [("Me", "Only a budget")])
        let results = try await b.index.search(SearchQuery("budget bank"))
        // One line with both words comes first, although the other meeting is newer.
        #expect(results.hits.map(\.title) == ["Together", "Spread", "Spread"])
        #expect(results.hasAllWords)
        let some = try await b.index.search(SearchQuery("budget rocket"))
        #expect(!some.hasAllWords && some.hits.count == 3)
        #expect(try await b.index.search(SearchQuery("rocket")).hasAllWords)
    }

    @Test func aTitleAndANewMeetingWeighMore() async throws {
        let b = SearchBench()
        try b.add("Old", day: -400, [("Me", "talk about pricing today")])
        try b.add("New", [("Me", "talk about pricing today")])
        try b.add("Pricing", day: -500)
        #expect(try await b.index.search(SearchQuery("pricing")).hits.map(\.title) == ["Pricing", "New", "Old"])
    }

    @Test func filtersNarrowTheSearch() async throws {
        let b = SearchBench()
        try b.add("One", app: "Zoom", guests: ["Zoë Müller"], [("Me", "the plan")])
        try b.add("Two", day: 1, app: "Google Meet", [("Jürgen", "the plan")])
        try b.add("Three", day: 2, [("Me", "the plan")])
        func titles(_ q: SearchQuery) async throws -> [String] { try await b.index.search(q).hits.map(\.title).sorted() }
        #expect(try await titles(SearchQuery("plan", person: "zoe")) == ["One"])
        #expect(try await titles(SearchQuery("plan", person: "JURGEN")) == ["Two"])
        #expect(try await titles(SearchQuery("plan", app: "meet")) == ["Two"])
        #expect(try await titles(SearchQuery("plan", from: christmasEve + 86_400)) == ["Three", "Two"])
        #expect(try await titles(SearchQuery("plan", until: christmasEve + 86_400)) == ["One"])
        #expect(try await titles(SearchQuery("plan", from: christmasEve, until: christmasEve, person: "x")) == [])
        // Also when the words are spread, and when only some are there.
        #expect(try await titles(SearchQuery("the plan nothing", person: "zoe")) == ["One"])
    }

    @Test func aLongListComesInPages() async throws {
        let b = SearchBench()
        for i in 1...7 { try b.add("M\(i)", day: Double(i), Array(repeating: ("Me", "alpha beta"), count: 5)) }
        let first = try await b.index.search(SearchQuery("alpha", limit: 10, perMeeting: 2))
        #expect(first.hits.count == 10 && first.more && first.hits.allSatisfy { $0.moreInMeeting == 3 })
        let second = try await b.index.search(SearchQuery("alpha", limit: 10, offset: 10, perMeeting: 2))
        #expect(second.hits.count == 4 && !second.more)
        #expect(Set((first.hits + second.hits).map { "\($0.meeting) \($0.line ?? 0)" }).count == 14)
        #expect(try await b.index.search(SearchQuery("alpha", limit: 10, offset: 100)).hits.isEmpty)
    }

    /// The older meetings fit better here, so a page that looks at the newest only shows the wrong ones.
    @Test func everyPageIsCutFromTheSameList() async throws {
        let b = SearchBench()
        for i in 1...30 {
            let filler = String(repeating: " word", count: i)
            try b.add("M\(i)", day: Double(i), [("Me", "alpha" + filler), ("Anna", "beta" + filler)])
        }
        let whole = try await b.index.search(SearchQuery("alpha beta", limit: 1000))
        #expect(whole.hits.count == 60 && !whole.more)
        var pages: [SearchHit] = [], more = true
        while more, pages.count < 100 {
            let page = try await b.index.search(SearchQuery("alpha beta", limit: 10, offset: pages.count))
            pages += page.hits
            more = page.more
        }
        #expect(pages == whole.hits)
    }

    @Test func aWordThatIsEverywhereLosesNoMeeting() async throws {
        let b = SearchBench()
        for i in 1...14 { try b.add("M\(i)", day: Double(i), Array(repeating: ("Me", "yes indeed"), count: 400)) }
        let results = try await b.index.search(SearchQuery("yes", limit: 1000))
        #expect(Set(results.hits.map(\.title)).count == 14 && results.hits.count == 42 && !results.more)
        #expect(results.hits.allSatisfy { $0.moreInMeeting == 397 })
    }

    // MARK: staying right

    @Test func changesOnDiskAreFollowed() async throws {
        let b = SearchBench()
        let id = try b.add("Running call", [("Me", "first words")])
        try b.add("Other", [("Me", "something else")])
        #expect(try await b.index.update().indexed == 2)
        #expect(try await b.index.update().indexed == 0)

        // Lines are added while the call runs, the last one half written.
        try b.say(id, [("Them", "second thoughts")])
        let url = try b.store.files(id).transcript
        try (Data(contentsOf: url) + Data("{\"id\":3,\"cha".utf8)).write(to: url)
        #expect(try await b.find("thoughts") == ["Running call transcript 2"])
        #expect(try await b.find("first") == ["Running call transcript 1"])

        // The careful transcript takes its place: the old words are gone.
        try b.store.replaceTranscript(id, with: [line(1, "Me", 0, "polished words")], madeBy: "x")
        #expect(try await b.find("thoughts").isEmpty)
        #expect(try await b.find("polished") == ["Running call transcript 1"])

        try b.store.update(id) { $0.title = "Budget round" }
        #expect(try await b.find("budget") == ["Running call title"])
        #expect(try await b.find("running").isEmpty)

        // Renamed by hand, then deleted.
        let folder = try b.store.files(id).folder, renamed = MeetingID("2026-12-24 14.00 Elsewhere")
        try FileManager.default.moveItem(at: folder, to: b.store.files(renamed).folder)
        #expect(try await b.find("polished") == ["Elsewhere transcript 1"])
        try FileManager.default.removeItem(at: b.store.files(renamed).folder)
        let last = try await b.index.update()
        #expect(last.removed == 1 && last.meetings == 1 && last.indexed == 0)
        #expect(try await b.find("polished").isEmpty)
    }

    /// Same size, same second: only the finer time or the new file gives it away.
    @Test func aChangeOfTheSameLengthIsSeen() async throws {
        let b = SearchBench()
        let id = try b.add("Call")
        try SafeFile.write("cat", to: b.store.files(id).notes)
        #expect(try await b.find("cat").count == 1)
        try SafeFile.write("dog", to: b.store.files(id).notes)
        #expect(try await b.find("cat").isEmpty)
        #expect(try await b.find("dog").count == 1)
    }

    @Test func whatCannotBeReadIsNamedEveryTimeAndTheRestIsFound() async throws {
        let b = SearchBench()
        let bad = try b.add("Bad lines", [("Me", "hidden")]), broken = try b.add("Broken facts", [("Me", "still found")])
        try b.add("Good", [("Me", "hidden treasure")])
        try Data("{\"broken\n{}\n".utf8).write(to: b.store.files(bad).transcript)
        try Data("{".utf8).write(to: b.store.files(broken).facts)
        for _ in 1...2 {
            let results = try await b.index.search(SearchQuery("hidden"))
            #expect(results.hits.map(\.title) == ["Good"])
            #expect(results.problems.count == 2)
            #expect(results.problems.contains { $0.contains("Bad lines") && $0.contains("line 1 is damaged") })
            #expect(results.problems.contains { $0.contains("Broken facts") })
        }
        #expect(try await b.find("bad") == ["Bad lines title"])
        #expect(try await b.find("still") == ["Broken facts transcript 1"])
    }

    /// A permission that comes back does not change the file, so nothing else would tell.
    @Test(.enabled(if: geteuid() != 0, "root may read everything"))
    func whatCouldNotBeReadIsTriedAgain() async throws {
        let b = SearchBench(), id = try b.add("Call", [("Me", "needle")]), path = try b.store.files(id).transcript.path
        #expect(chmod(path, 0) == 0)
        let blind = try await b.index.search(SearchQuery("needle"))
        #expect(blind.hits.isEmpty && blind.problems.count == 1)
        #expect(chmod(path, 0o600) == 0)
        let seeing = try await b.index.search(SearchQuery("needle"))
        #expect(seeing.hits.count == 1 && seeing.problems.isEmpty, "\(seeing.problems)")
        #expect(try await b.index.update().indexed == 0)
    }

    @Test func deletedDamagedOrForeignTheIndexComesBack() async throws {
        let b = SearchBench()
        try b.add("Call", [("Me", "the needle")])
        let fm = FileManager.default
        #expect(try await b.find("needle").count == 1)
        // Deleted while it is open here.
        try fm.removeItem(at: b.file.deletingLastPathComponent())
        #expect(try await b.find("needle").count == 1)
        #expect(fm.fileExists(atPath: b.file.path))

        func fresh() -> SearchIndex { SearchIndex(store: b.store, file: b.file) }
        func spoil(_ change: (inout Data) -> Void) throws {
            // What another program would leave behind: everything in the main file.
            for end in ["-wal", "-shm"] { try? fm.removeItem(atPath: b.file.path + end) }
            var data = try Data(contentsOf: b.file)
            change(&data)
            try data.write(to: b.file)
        }
        for change: (inout Data) -> Void in [
            { $0 = Data("not a database at all, but long enough to look at".utf8) },
            { $0 = $0.prefix($0.count / 2) },
            { for i in 4096..<$0.count { $0[i] = UInt8(truncatingIfNeeded: i &* 31) } },
            { $0 = Data() },
        ] {
            _ = try await fresh().update()
            try spoil(change)
            #expect(try await fresh().search(SearchQuery("needle")).hits.count == 1)
        }
        // Made by an older version, with another shape.
        try fm.removeItem(at: b.file)
        do {
            let old = try SQLite(b.file)
            try old.run("CREATE TABLE meeting(id TEXT)")
            try old.run("PRAGMA user_version = 99")
        }
        #expect(try await fresh().search(SearchQuery("needle")).hits.count == 1)
        // And one that calls itself nothing, but has a table of that name.
        try fm.removeItem(at: b.file)
        do { try SQLite(b.file).run("CREATE TABLE meeting(id TEXT)") }
        #expect(try await fresh().search(SearchQuery("needle")).hits.count == 1)
    }

    @Test func aDeletedMeetingLeavesNothingInTheIndex() async throws {
        let b = SearchBench()
        let id = try b.add("Secret", [("Me", "xylophone confession")])
        try b.add("Other", [("Me", "nothing")])
        _ = try await b.index.update()
        func inFiles() -> Bool {
            ["", "-wal"].contains { end in
                (try? Data(contentsOf: URL(fileURLWithPath: b.file.path + end)))?.range(of: Data("xylophone".utf8)) != nil
            }
        }
        #expect(inFiles())
        try FileManager.default.removeItem(at: b.store.files(id).folder)
        _ = try await b.index.update()
        #expect(!inFiles())
        let mode = try FileManager.default.attributesOfItem(atPath: b.file.path)[.posixPermissions] as! NSNumber
        #expect(mode.intValue & 0o077 == 0)
    }

    @Test func manyAtOnceShareOneIndex() async throws {
        let b = SearchBench()
        for i in 1...40 { try b.add("M\(i)", day: Double(i), [("Me", "needle number \(i)")]) }
        let store = b.store, file = b.file
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 1...6 { group.addTask { try await SearchIndex(store: store, file: file).search(SearchQuery("needle", limit: 1000)).hits.count } }
            for try await count in group { #expect(count == 40) }
        }
        #expect(try await b.index.update().indexed == 0)
    }

    @Test func anIndexThatIsHeldByAnotherProgramIsStillRead() async throws {
        let b = SearchBench()
        try b.add("Call", [("Me", "needle")])
        _ = try await b.index.update()
        try b.add("Newer", [("Me", "needle")])
        let fd = open(b.file.path + ".lock", O_RDWR)
        #expect(flock(fd, LOCK_EX) == 0)
        let results = try await SearchIndex(store: b.store, file: b.file, patience: 0.05).search(SearchQuery("needle"))
        let update = try await SearchIndex(store: b.store, file: b.file, patience: 0.05).update()
        close(fd)
        #expect(update.meetings == 1 && update.problems == results.problems)
        #expect(results.hits.map(\.title) == ["Call"])
        #expect(results.problems.first?.contains("holds 1 of 2 meetings so far. Some text may be missing.") == true)
        #expect(try await b.find("needle").count == 2)
    }

    /// The other program is at the very beginning, or throws an old index away. Whoever has no lock makes nothing
    /// and changes nothing, and says what is not there instead of failing.
    @Test(arguments: [nil, 0, 99] as [Int?])
    func anIndexThatIsBeingMadeIsLeftAlone(version: Int?) async throws {
        let b = SearchBench()
        try b.add("Call", [("Me", "needle")])
        try SafeFile.makeFolder(b.file.deletingLastPathComponent())
        if let version { try SQLite(b.file).run("PRAGMA user_version = \(version)") }
        let before = try? Data(contentsOf: b.file)
        let fd = open(b.file.path + ".lock", O_RDWR | O_CREAT, 0o600)
        #expect(flock(fd, LOCK_EX) == 0)
        let results = try await SearchIndex(store: b.store, file: b.file, patience: 0.05).search(SearchQuery("needle"))
        close(fd)
        #expect(results.hits.isEmpty && results.problems.first?.contains("holds 0 of 1 meetings so far") == true, "\(results)")
        #expect((try? Data(contentsOf: b.file)) == before)
        #expect(try await b.find("needle").count == 1)
    }

    /// SQLite makes its helper files by their name, so those of a reader of the old index would land beside the new one.
    @Test func anOldIndexIsNotThrownAwayWhileSomebodyReadsIt() async throws {
        let b = SearchBench()
        try b.add("Call", [("Me", "needle")])
        _ = try await b.index.update()
        try SQLite(b.file).run("PRAGMA user_version = 99")
        let fd = open(b.file.path + ".reading", O_RDWR | O_CREAT, 0o600)
        #expect(flock(fd, LOCK_SH) == 0)
        let store = b.store, file = b.file
        async let found = SearchIndex(store: store, file: file).search(SearchQuery("needle")).hits.count
        do {
            defer { close(fd) }   // Whatever happens here, or the search would be waited for without end.
            try await Task.sleep(for: .milliseconds(300))
            #expect(try SQLite(file, readOnly: true).rows("PRAGMA user_version") { $0.int(0) } == [99])
        }
        #expect(try await found == 1)
    }

    @Test func aPlaceThatCannotBeWrittenIsSaid() async throws {
        let b = SearchBench()
        try b.add("Call")
        let index = SearchIndex(store: b.store, file: URL(fileURLWithPath: "/proc/nowhere/search.sqlite"))
        let said = await sentence { try await index.update() }
        #expect(said.hasPrefix("The search index /proc/nowhere/search.sqlite cannot be used: ") && said.hasSuffix("or set MEETINGS_CACHE to a folder that can be written."), "\(said)")
        #expect(!said.contains("Error Domain") && !said.contains(".."), "\(said)")
    }

    @Test func theIndexHasItsPlace() {
        let root = URL(fileURLWithPath: "/home/x/Meetings"), other = URL(fileURLWithPath: "/home/x/Other")
        let file = SearchIndex.defaultFile(for: root, ["MEETINGS_CACHE": "/tmp/c"])
        #expect(file.deletingLastPathComponent().path == "/tmp/c")
        #expect(file == SearchIndex.defaultFile(for: URL(fileURLWithPath: "/home/x/./Meetings/"), ["MEETINGS_CACHE": "/tmp/c"]))
        #expect(file != SearchIndex.defaultFile(for: other, ["MEETINGS_CACHE": "/tmp/c"]))
        #expect(!SearchIndex.defaultFile(for: root, [:]).path.hasPrefix("/home/x/Meetings"))
    }
}
