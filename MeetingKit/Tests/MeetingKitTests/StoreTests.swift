import Foundation
import Testing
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

    @Test(arguments: ["a/b: \"c\"\n#d", "../../etc", "", "   ", "...", String(repeating: "\u{e9}", count: 400), "\u{202E}evil", "\u{1F469}\u{200D}\u{1F4BB} standup"])
    func anyTitleMakesAValidName(title: String) throws {
        let t = TempStore()
        let m = try t.store.create(title: title, start: christmasEve)
        #expect(MeetingStore.isValid(m.id))
        #expect(m.id.rawValue.utf8.count <= 200)
        #expect(try t.store.list().meetings.map(\.id) == [m.id])
    }

    @Test(arguments: ["../2026-12-24 14.00 x", "2026-12-24 14.00 a/../../b", "", "..", "x", "2026-12-24 14.00\u{0}", "2026-12-24 14.00x"])
    func anIDFromOutsideCannotLeaveTheFolder(id: String) {
        let t = TempStore()
        #expect(throws: StoreError.self) { try t.store.load(MeetingID(id)) }
        #expect(throws: StoreError.self) { try t.store.files(MeetingID(id)) }
    }

    @Test func keysOfANewerVersionSurviveASave() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let url = try t.store.files(m.id).facts
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        o["colour"] = "blue"
        try JSONSerialization.data(withJSONObject: o).write(to: url)
        try t.store.update(m.id) { $0.title = "Renamed"; $0.app = nil }
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        #expect(after["colour"] as? String == "blue")
        #expect(after["title"] as? String == "Renamed")
        #expect(after["app"] == nil)
    }

    @Test func aNewerFormatIsReadButNeverOverwritten() throws {
        let t = TempStore()
        var m = try t.store.create(title: "Call", start: christmasEve)
        let url = try t.store.files(m.id).facts
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        o["format"] = 2
        try JSONSerialization.data(withJSONObject: o).write(to: url)
        #expect(try t.store.load(m.id).format == 2)
        m.format = 1
        #expect(throws: StoreError.newerFormat(m.id.rawValue, 2)) { try t.store.save(m) }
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
        // Going on after the crash does not spoil the next line.
        let again = try t.store.transcriptWriter(m.id)
        try again.append(line(3, "Me", 6, "Still here"))
        #expect(try t.store.transcript(m.id).map(\.text) == ["Hello", "Hi, na\u{ef}ve \"quotes\" and\nbreaks", "Still here"])
    }

    @Test func aBadLineInTheMiddleIsAnErrorNotAHole() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        try Data("{\"broken\n{}\n".utf8).write(to: t.store.files(m.id).transcript)
        #expect(throws: StoreError.self) { try t.store.transcript(m.id) }
    }

    @Test func theCarefulTranscriptReplacesTheLiveOneAndKeepsIt() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let w = try t.store.transcriptWriter(m.id)
        try w.append(line(1, "Me", 0, "helo"))
        try t.store.replaceTranscript(m.id, with: [line(9, "Anna", 4, "Bye"), line(7, "Me", 0, "Hello")], madeBy: "test")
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
        #expect(try mode(files.facts) == 0o600)
        #expect(try mode(files.folder) == 0o700)
    }

    @Test func nothingIsLeftBehindWhenAWriteFails() throws {
        let t = TempStore()
        let m = try t.store.create(title: "Call", start: christmasEve)
        let files = try t.store.files(m.id)
        // A folder in the way: rename onto it fails.
        try FileManager.default.createDirectory(at: files.summary, withIntermediateDirectories: false)
        #expect(throws: FileProblem.self) { try SafeFile.write("text", to: files.summary) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.folder.path).allSatisfy { !$0.hasSuffix(".tmp") })
    }

    @Test func longMonologuesKeepUsefulTimes() {
        let lines = [line(1, "Me", 0, "a"), line(2, "Me", 3, "b"), line(3, "Me", 60, "c"), line(4, "Them", 63, "d")]
        #expect(TranscriptText.blocks(lines).map(\.text) == ["a b", "c", "d"])
        #expect(clock(3723.9) == "1:02:03")
        #expect(clock(61) == "01:01")
    }
}
