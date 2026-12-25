import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
@testable import MeetingKit

/// A store in a folder of its own that disappears after the test.
final class TempStore {
    let store: MeetingStore
    init() {
        store = MeetingStore(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("meetings-\(UUID().uuidString)"), timeZone: TimeZone(identifier: "Europe/Vienna")!)
    }
    deinit { try? FileManager.default.removeItem(at: store.root) }
}

/// 24 December 2026, 14:00 in Vienna.
let christmasEve = Date(timeIntervalSince1970: 1_798_117_200)

func line(_ id: Int, _ speaker: String, _ start: Double, _ text: String, channel: AudioChannel = .them) -> TranscriptLine {
    TranscriptLine(id: id, channel: channel, speaker: speaker, start: start, end: start + 2, text: text)
}

@Suite struct StoreTests {
    @Test func aMeetingIsAFolderWithAReadableName() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Weekly sync", start: christmasEve)
        #expect(m.id.rawValue == "2026-12-24 14.00 Weekly sync")
        #expect(try t.store.files(m.id).folder.path == t.store.root.path + "/2026/2026-12-24 14.00 Weekly sync")
        #expect(try t.store.load(m.id) == m)
    }

    @Test func theSameTitleInTheSameMinuteGetsItsOwnFolder() throws {
        let t = TempStore()
        let a = try t.store.create(title: "Call", start: christmasEve)
        let b = try t.store.create(title: "Call", start: christmasEve)
        #expect(a.id != b.id)
        #expect(b.id.rawValue.hasSuffix("Call 2"))
        #expect(try t.store.list().meetings.count == 2)
    }

    @Test(arguments: ["a/b: \"c\"\n#d", "../../etc", "", "   ", "...", String(repeating: "\u{e9}", count: 400), "\u{202E}evil", "\u{1F469}\u{200D}\u{1F4BB} standup",
                      "a\\b*c?d<e>f|g", " .hidden. ", String(repeating: "\u{AC00}", count: 80)])
    func anyTitleMakesAValidName(title: String) throws {
        let t = TempStore()
        let m = try t.store.create(title: title, start: christmasEve)
        #expect(MeetingStore.isValid(m.id))
        // On some disks an accent or a Korean syllable takes two or three characters.
        #expect(m.id.rawValue.decomposedStringWithCanonicalMapping.utf8.count <= 200)
        #expect(!m.id.rawValue.unicodeScalars.contains { "/\\:*?\"<>|\n\u{202E}".unicodeScalars.contains($0) })
        let name = m.id.rawValue.dropFirst(16)
        #expect(name.isEmpty || (name.hasPrefix(" ") && !name.hasPrefix(" .") && !name.hasPrefix("  ")))
        #expect(!name.hasSuffix(".") && !name.hasSuffix(" "))
        #expect(try t.store.list().meetings.map(\.id) == [m.id])
    }

    @Test(arguments: ["../2026-12-24 14.00 x", "2026-12-24 14.00 a/../../b", "", "..", "x", "2026-12-24 14.00\u{0}", "2026-12-24 14.00x"])
    func anIDFromOutsideCannotLeaveTheFolder(id: String) {
        let t = TempStore()
        #expect(throws: StoreError.badID(id)) { try t.store.load(MeetingID(id)) }
        #expect(throws: StoreError.badID(id)) { try t.store.files(MeetingID(id)) }
    }

    @Test func aBrokenLinkInTheWayIsSteppedOver() throws {
        let t = TempStore()
        try SafeFile.makeFolder(t.store.root.appendingPathComponent("2026"))
        try FileManager.default.createSymbolicLink(atPath: t.store.root.path + "/2026/2026-12-24 14.00 Call",
                                                   withDestinationPath: "/nowhere")
        #expect(try t.store.create(title: "Call", start: christmasEve).id.rawValue == "2026-12-24 14.00 Call 2")
    }

    @Test func aRenamedOrMovedMeetingIsNamedNotHidden() throws {
        let t = TempStore(), fm = FileManager.default
        let good = try t.store.create(title: "Good", start: christmasEve)
        let renamed = try t.store.create(title: "Renamed", start: christmasEve)
        let moved = try t.store.create(title: "Moved", start: christmasEve)
        let root = t.store.root.path
        try fm.moveItem(atPath: "\(root)/2026/\(renamed.id)", toPath: "\(root)/2026/My best meeting")
        try fm.createDirectory(atPath: "\(root)/2025", withIntermediateDirectories: false)
        try fm.moveItem(atPath: "\(root)/2026/\(moved.id)", toPath: "\(root)/2025/\(moved.id)")
        try Data("x".utf8).write(to: URL(fileURLWithPath: "\(root)/2026/2026-12-24 14.00 Good.zip"))
        try fm.createDirectory(atPath: "\(root)/2026/Pictures", withIntermediateDirectories: false)
        let (meetings, broken) = try t.store.list()
        #expect(meetings.map(\.id) == [good.id])
        #expect(broken.count == 2)
        for name in ["2026/My best meeting", "2025/\(moved.id)"] {
            #expect(broken.filter { $0.description.contains(name) }.count == 1)
        }
        #expect(try t.store.ids() == [good.id])
    }

    @Test func theNameOnTheDiskCounts() throws {
        let asked = MeetingID("2026-12-24 14.00 weekly sync")
        #expect(MeetingStore.spelled(asked, as: "2026-12-24 14.00 Weekly Sync").rawValue == "2026-12-24 14.00 Weekly Sync")
        #expect(MeetingStore.spelled(asked, as: "where the link goes") == asked)
        #expect(MeetingStore.spelled(asked, as: nil) == asked)
        // A folder somebody copied: its name is the id, not what the file inside still says.
        let t = TempStore(), copy = MeetingID("2026-12-24 14.00 Copy")
        let a = try t.store.create(title: "Call", start: christmasEve)
        try FileManager.default.copyItem(at: t.store.files(a.id).folder, to: t.store.files(copy).folder)
        #expect(try t.store.load(copy).id == copy)
    }

    @Test func keysOfANewerVersionSurviveASave() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve, context: CallContext(app: "Zoom"))
        let url = try t.store.files(m.id).facts
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        #expect(o["app"] as? String == "Zoom")
        o["colour"] = "blue"
        o["people"] = [["name": "Anna", "email": "anna@example.com", "role": "host"], ["name": "Ben", "role": "guest"]]
        try JSONSerialization.data(withJSONObject: o).write(to: url)
        try t.store.update(m.id) { $0.title = "Renamed"; $0.app = nil; $0.people[0].name = "Anna Example"; $0.people.append(Person(name: "Cem")) }
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        #expect(after["colour"] as? String == "blue")
        #expect(after["title"] as? String == "Renamed")
        #expect(after["app"] == nil)
        let people = after["people"] as! [[String: String]]
        #expect(people == [["name": "Anna Example", "email": "anna@example.com", "role": "host"], ["name": "Ben", "role": "guest"], ["name": "Cem"]])
    }

    @Test func twoPeopleOfOneNameKeepTheirOwnFacts() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let url = try t.store.files(m.id).facts
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        o["people"] = [["name": "Alex", "email": "a@example.com", "role": "host"], ["name": "Kim", "email": "old@example.com", "role": "guest"]]
        try JSONSerialization.data(withJSONObject: o).write(to: url)
        try t.store.update(m.id) {
            $0.people.insert(Person(name: "Alex", email: "b@example.com"), at: 0)
            $0.people[2].email = "new@example.com"
        }
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        #expect(after["people"] as! [[String: String]] == [
            ["name": "Alex", "email": "b@example.com"], ["name": "Alex", "email": "a@example.com", "role": "host"],
            ["name": "Kim", "email": "new@example.com", "role": "guest"]])
    }

    /// It would wait for its own end, for ever.
    @Test func aChangeInsideAChangeIsRefusedNotWaitedFor() throws {
        let t = TempStore()
        let a = try t.store.create(title: "A", start: christmasEve), b = try t.store.create(title: "B", start: christmasEve)
        var inner: (any Error)?
        try t.store.update(a.id) { m in
            m.title = "A2"
            do { try t.store.update(b.id) { $0.title = "B2" } } catch { inner = error }
        }
        #expect((inner as? FileProblem)?.description.contains("inside the change") == true)
        #expect(try t.store.load(a.id).title == "A2" && t.store.load(b.id).title == "B")
        try t.store.update(b.id) { $0.title = "B3" }                 // and nothing stays locked
        #expect(try t.store.load(b.id).title == "B3")
    }

    /// What `flock` does on most disks, this has to do alone on one without locks.
    @Test func thePartsOfTheAppAreKeptApartWithoutTheDisk() async throws {
        let t = TempStore()
        try SafeFile.makeFolder(t.store.root)
        let key = try #require(FileKey(at: t.store.root)), held = Held()
        #expect(try held.take(key, wait: false))
        #expect(try !held.take(key, wait: false))
        held.give(key)
        // Nothing but `held` protects this number, on purpose: without it counts get lost.
        final class Count: @unchecked Sendable { var n = 0 }
        let count = Count()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<500 {
                        guard (try? held.take(key, wait: true)) == true else { return }
                        count.n += 1
                        held.give(key)
                    }
                }
            }
        }
        #expect(count.n == 4000)
    }

    @Test func theLockIsOnTheFileThatStandsThere() throws {
        let t = TempStore()
        try SafeFile.makeFolder(t.store.root)
        let url = t.store.root.appendingPathComponent("lines")
        let old = try AppendFile(url, onlyWriter: true)
        try SafeFile.write("new\n", to: url)                        // replaced under the first writer
        let new = try AppendFile(url, onlyWriter: true)
        #expect(throws: FileProblem.self) { try AppendFile(url, onlyWriter: true) }
        try new.append(Data("line\n".utf8))
        old.letGo()
        #expect(throws: FileProblem.self) { try AppendFile(url, onlyWriter: true) }
        try new.syncAndClose()
        #expect(try String(contentsOf: url, encoding: .utf8) == "new\nline\n")
        try AppendFile(url, onlyWriter: true).syncAndClose()
    }

    /// `meeting.json` names the maker last, so a try that was cut off is seen as one and can be repeated.
    @Test func aReplacementThatWasCutOffDoesNotCountAndCanBeRepeated() throws {
        let t = TempStore(), fm = FileManager.default
        let m = try t.store.create(title: "Call", start: christmasEve), files = try t.store.files(m.id)
        let line = TranscriptLine(id: 1, channel: .them, speaker: "Them", start: 0, end: 1, text: "careful")
        try fm.createDirectory(at: files.transcriptText, withIntermediateDirectories: false)   // cannot be written
        #expect(throws: FileProblem.self) { try t.store.replaceTranscript(m.id, with: [line], madeBy: "engine") }
        #expect(try t.store.load(m.id).madeBy["transcript"] == nil)
        try fm.removeItem(at: files.transcriptText)
        try t.store.replaceTranscript(m.id, with: [line], madeBy: "engine")
        #expect(try t.store.load(m.id).madeBy["transcript"] == "engine")
        #expect(!fm.fileExists(atPath: files.liveTranscript.path))   // the careful lines were never the live ones
    }

    @Test func openingATranscriptFetchesNothing() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Hi !![x](https://example.com/a.png) <img src=x> 2 < 3", start: christmasEve)
        try t.store.writeTranscriptText(m.id)
        let text = try #require(try t.store.text(at: t.store.files(m.id).transcriptText))
        #expect(!text.contains("![") && !text.contains("<img") && text.contains("2 < 3"))
    }

    @Test(arguments: ["2026-12-24T13:00:00Z", "2026-12-24T13:00:00.000Z", "2026-12-24T14:00:00+01:00", "2026-12-24T13:00:00.123456+00:00"])
    func whatOtherProgramsWriteIsRead(date: String) throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        try Data("""
            {"format": 1, "id": "\(m.id)", "title": "Call", "start": "\(date)", "state": "recorded"}
            """.utf8).write(to: t.store.files(m.id).facts)
        let read = try t.store.load(m.id)
        #expect(abs(read.start.timeIntervalSince(christmasEve)) < 0.2)
        #expect(read.people.isEmpty && read.problems.isEmpty && read.madeBy.isEmpty)
    }

    @Test func twoAtOnceLoseNothing() async throws {
        let t = TempStore()
        let store = t.store, id = try t.store.create(title: "Call", start: christmasEve).id
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<40 { group.addTask { try store.update(id) { $0.problems.append("\(i)") } } }
            try await group.waitForAll()
        }
        #expect(Set(try store.load(id).problems) == Set((0..<40).map(String.init)))
    }

    @Test func damagedFactsAreNotWrittenOver() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let url = try t.store.files(m.id).facts
        try Data("{\"title\": \"typed by hand\",,}".utf8).write(to: url)
        #expect(throws: StoreError.self) { try t.store.save(m) }
        #expect(try String(decoding: Data(contentsOf: url), as: UTF8.self).contains("typed by hand"))
    }

    @Test func aNewerFormatIsReadButNeverOverwritten() throws {
        let t = TempStore()
        var m = try t.store.create(title: "Call", start: christmasEve)
        try t.store.replaceTranscript(m.id, with: [line(1, "Me", 0, "Hello")], madeBy: "test")
        let files = try t.store.files(m.id), url = files.facts
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        o["format"] = 2
        try JSONSerialization.data(withJSONObject: o).write(to: url)
        func everything() throws -> [String: Data] {
            var all: [String: Data] = [:]
            for name in try FileManager.default.contentsOfDirectory(atPath: files.folder.path) where name != "audio" {
                all[name] = try Data(contentsOf: files.folder.appendingPathComponent(name))
            }
            return all
        }
        let before = try everything()
        #expect(try t.store.load(m.id).format == 2)
        m.format = 1
        let no = StoreError.newerFormat(m.id.rawValue, 2)
        #expect(throws: no) { try t.store.save(m) }
        #expect(throws: no) { try t.store.update(m.id) { $0.title = "x" } }
        #expect(throws: no) { try t.store.replaceTranscript(m.id, with: [], madeBy: "x") }
        #expect(throws: no) { try t.store.writeTranscriptText(m.id) }
        #expect(throws: no) { _ = try t.store.transcriptWriter(m.id) }
        #expect(try everything() == before)
        // A state this version has never heard of: say why, not "damaged".
        o["state"] = "archived"
        try JSONSerialization.data(withJSONObject: o).write(to: url)
        #expect(throws: no) { try t.store.load(m.id) }
    }

    @Test func aDamagedMeetingIsNamedAndTheOthersStay() throws {
        let t = TempStore()
        let a = try t.store.create(title: "Good", start: christmasEve)
        let b = try t.store.create(title: "Bad", start: christmasEve)
        try Data("{\"form".utf8).write(to: t.store.files(b.id).facts)
        let (meetings, broken) = try t.store.list()
        #expect(meetings.map(\.id) == [a.id])
        #expect(broken.count == 1 && broken[0].description.contains("Bad"))
    }

    @Test func linesSurviveACrashInTheMiddleOfALine() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let w = try t.store.transcriptWriter(m.id)
        try w.append(line(1, "Me", 0, "Hello"))
        try w.append(line(2, "Them", 3, "Hi, na\u{ef}ve \"quotes\" and\nbreaks"))
        let url = try t.store.files(m.id).transcript
        try (Data(contentsOf: url) + Data("{\"id\":3,\"cha".utf8)).write(to: url)
        #expect(try t.store.transcript(m.id).count == 2)
        try w.close()
        // Going on after the crash does not spoil the next line.
        let again = try t.store.transcriptWriter(m.id)
        try again.append(line(3, "Me", 6, "Still here"))
        #expect(try t.store.transcript(m.id).map(\.text) == ["Hello", "Hi, na\u{ef}ve \"quotes\" and\nbreaks", "Still here"])
    }

    @Test func aBadLineInTheMiddleIsAnErrorNotAHole() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let good = try TranscriptWriter.encode(line(1, "Me", 0, "Hello"))
        try (good + Data("{\"broken\n".utf8) + good).write(to: t.store.files(m.id).transcript)
        #expect(throws: StoreError.unreadable(m.id.rawValue, reason: "transcript.jsonl: line 2 is damaged")) { try t.store.transcript(m.id) }
    }

    @Test func aLineCountsOnceItsLineEndIsThere() throws {
        // Whole, but without its line end: a reader must not see a line that the next start takes away.
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let url = try t.store.files(m.id).transcript
        let long = String(repeating: "word ", count: 40_000)   // longer than one piece read from the end
        try (TranscriptWriter.encode(line(1, "Me", 0, "Hello")) + TranscriptWriter.encode(line(2, "Me", 3, long)).dropLast()).write(to: url)
        #expect(try t.store.transcript(m.id).map(\.id) == [1])
        try t.store.transcriptWriter(m.id).close()
        #expect(try Data(contentsOf: url) == TranscriptWriter.encode(line(1, "Me", 0, "Hello")))
        try Data("no line end at all".utf8).write(to: url)
        try MeetingStore.dropTornLine(url)
        #expect(try Data(contentsOf: url).isEmpty)
    }

    @Test func aDiskThatFillsUpInTheMiddleOfALineSpoilsNoOther() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let file = try AppendFile(t.store.files(m.id).transcript, onlyWriter: true)
        let w = TranscriptWriter(file: file)
        try w.append(line(1, "Me", 0, "Hello"))
        let real = file.systemWrite
        var calls = 0
        file.systemWrite = { fd, p, n in
            calls += 1
            if calls == 1 { return real(fd, p, 20) }
            errno = ENOSPC
            return calls == 2 ? -1 : 0      // 0 without an error must not go round for ever
        }
        #expect(throws: FileProblem.self) { try w.append(line(2, "Me", 3, "lost")) }
        #expect(throws: FileProblem.self) { try w.append(line(3, "Me", 6, "lost too")) }
        file.systemWrite = real
        try w.append(line(4, "Me", 9, "Space again"))
        #expect(try t.store.transcript(m.id).map(\.text) == ["Hello", "Space again"])
    }

    @Test func aTranscriptHasOneWriter() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let w = try t.store.transcriptWriter(m.id)
        try w.append(line(1, "Me", 0, "Hello"))
        #expect(throws: FileProblem.self) { _ = try t.store.transcriptWriter(m.id) }
        #expect(throws: FileProblem.self) { try t.store.replaceTranscript(m.id, with: [], madeBy: "x") }
        try w.append(line(2, "Me", 3, "Still going"))
        try w.sync()
        try t.store.writeTranscriptText(m.id)
        try w.close()
        #expect(throws: FileProblem.self) { try w.append(line(3, "Me", 6, "closed")) }
        #expect(try t.store.transcript(m.id).count == 2)
        #expect(try t.store.text(at: t.store.files(m.id).transcriptText)!.contains("Hello Still going"))
        try t.store.replaceTranscript(m.id, with: [line(1, "Me", 0, "Careful")], madeBy: "x")
        #expect(try t.store.transcript(m.id).map(\.text) == ["Careful"])
    }

    @Test func theCarefulTranscriptReplacesTheLiveOneAndKeepsIt() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let w = try t.store.transcriptWriter(m.id)
        try w.append(line(1, "Me", 0, "helo"))
        try w.close()
        try t.store.replaceTranscript(m.id, with: [line(9, "Anna", 4, "Bye"), line(7, "Me", 0, "Hello")], madeBy: "test")
        #expect(try t.store.transcript(m.id).map { "\($0.id) \($0.text)" } == ["1 Hello", "2 Bye"])
        try t.store.replaceTranscript(m.id, with: [line(1, "Me", 0, "Hello again")], madeBy: "test 2")
        let files = try t.store.files(m.id)
        #expect(try MeetingStore.parseLines(Data(contentsOf: files.liveTranscript)).map(\.text) == ["helo"])
        #expect(try t.store.transcript(m.id).map(\.id) == [1])
        #expect(try t.store.load(m.id).madeBy["transcript"] == "test 2")
        #expect(try t.store.text(at: files.transcriptText)!.contains("**Me** [00:00]\nHello again"))
    }

    @Test func aHoleInTheTranscriptIsShownNotHidden() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        var hole = line(2, "Them", 2, "")
        hole.missing = "the engine fell behind"
        try t.store.replaceTranscript(m.id, with: [line(1, "Them", 0, "Before"), hole, line(3, "Them", 4, "after")], madeBy: "test")
        #expect(try t.store.transcript(m.id).map(\.missing) == [nil, "the engine fell behind", nil])
        let text = try t.store.text(at: t.store.files(m.id).transcriptText)!
        #expect(text.contains("*[00:02 to 00:04 not transcribed: the engine fell behind]*"))
        #expect(TranscriptText.blocks(try t.store.transcript(m.id)).map(\.text) == ["Before", "", "after"])
    }

    @Test func onlyTheOwnerCanReadTheFiles() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let files = try t.store.files(m.id)
        func mode(_ u: URL) throws -> Int { (try FileManager.default.attributesOfItem(atPath: u.path)[.posixPermissions] as! NSNumber).intValue & 0o777 }
        try t.store.transcriptWriter(m.id).close()
        try t.store.replaceTranscript(m.id, with: [line(1, "Me", 0, "Hello")], madeBy: "x")
        for file in [files.facts, files.transcript, files.liveTranscript, files.transcriptText] { #expect(try mode(file) == 0o600) }
        for folder in [t.store.root, files.folder.deletingLastPathComponent(), files.folder, files.audioFolder] {
            #expect(try mode(folder) == 0o700)
        }
    }

    @Test func nothingIsLeftBehindWhenAWriteFails() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let files = try t.store.files(m.id)
        // A folder in the way: rename onto it fails.
        try FileManager.default.createDirectory(at: files.summary, withIntermediateDirectories: false)
        #expect(throws: FileProblem.self) { try SafeFile.write("text", to: files.summary) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.folder.path).allSatisfy { !$0.hasSuffix(".tmp") })
        // No new file can be made here: the old one stays whole.
        let before = try Data(contentsOf: files.facts)
        #expect(chmod(files.folder.path, 0o500) == 0)
        defer { _ = chmod(files.folder.path, 0o700) }
        #expect(throws: FileProblem.self) { try t.store.update(m.id) { $0.title = "x" } }
        #expect(try Data(contentsOf: files.facts) == before)
    }

    @Test func longMonologuesKeepUsefulTimes() {
        let lines = [line(1, "Me", 0, "a"), line(2, "Me", 3, "b"), line(3, "Me", 60, "c"), line(4, "Them", 63, "d")]
        #expect(TranscriptText.blocks(lines).map(\.text) == ["a b", "c", "d"])
        // Somebody else's long line does not hide a pause.
        var long = line(1, "Me", 0, "long")
        long.end = 100
        #expect(TranscriptText.blocks([long, line(2, "Them", 10, "yes"), line(3, "Them", 50, "no")]).map(\.text) == ["long", "yes", "no"])
        #expect(clock(.nan) == "00:00" && clock(-5) == "00:00" && clock(.infinity) == "00:00" && !clock(1e300).isEmpty)
        #expect(CallContext(app: " ").suggestedTitle == "Meeting" && CallContext(app: "Zoom").suggestedTitle == "Zoom call")
        #expect(clock(3723.9) == "1:02:03")
        #expect(clock(61) == "01:01")
    }
}
