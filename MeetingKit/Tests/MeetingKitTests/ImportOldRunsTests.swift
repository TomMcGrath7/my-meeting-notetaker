import Foundation
import Testing
@testable import MeetingKit

@Suite struct ImportOldRunsTests {
    private static let vienna = TimeZone(identifier: "Europe/Vienna")!

    /// A folder as `notetaker.py` leaves it. `names` is what the last step made of the voices.
    private static func old(_ folder: URL, audio: String = "/recordings/2026-12-24 14.00 Office move.m4a", names: [String] = ["Kim", "Anna Example", "SPEAKER_02"],
                            words: String = "shall we start", notes: String? = "# Office move\n\nAnna sends the offer.\n", sound: Bool = true) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let segments: [[String: Any]] = [
            ["speaker": names[0], "start": 0.5, "end": 3.0, "text": "Shall we start?", "flagged": false, "flag_reason": ""],
            ["speaker": names[1], "start": 4.0, "end": 9.5, "text": " Yes, I will send the offer. ", "flagged": true, "flag_reason": "two voices"],
            ["speaker": names[2], "start": 10.0, "end": 12.0, "text": "Good.", "flagged": false, "flag_reason": ""],
            ["speaker": names[2], "start": 13.0, "end": 14.0, "text": "  ", "flagged": false, "flag_reason": ""],
        ]
        let spoken = words.split(separator: " ").enumerated().map { ["text": String($0.element), "start": Double($0.offset), "end": Double($0.offset) + 0.5] as [String: Any] }
        let all: [String: Any] = ["audio": audio, "turns": [[String: Any]](), "words": spoken, "segments": segments, "label_map": [String: String]()]
        try JSONSerialization.data(withJSONObject: all).write(to: folder.appendingPathComponent("pipeline.json"))
        if let notes { try Data(notes.utf8).write(to: folder.appendingPathComponent("notes.md")) }
        if sound {
            let writer = try WAVWriter(folder.appendingPathComponent("audio.wav"))
            try writer.append([Int16](repeating: 1000, count: rate))
            try writer.close()
        }
    }

    /// Every file with its content and its time.
    private static func look(_ folder: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let url = folder.appendingPathComponent(name)
            let facts = try FileManager.default.attributesOfItem(atPath: url.path)
            guard facts[.type] as? FileAttributeType == .typeRegular else { continue }
            out[name] = "\(facts[.modificationDate] as? Date ?? .distantPast) \(shortSum(try Data(contentsOf: url)))"
        }
        return out
    }

    @Test func anOldRunBecomesAMeeting() throws {
        let from = try TempFolder(), t = TempStore()
        try Self.old(from.file("out-20261225-090000"))
        let before = try Self.look(from.url)
        let runs = try ImportOldRuns(store: t.store, owner: "Kim", timeZone: Self.vienna).run(from.url)
        #expect(runs.count == 1)
        guard case .made(let id) = runs[0].outcome else { Issue.record("\(runs[0].outcome)"); return }

        let meeting = try t.store.load(id), files = try t.store.files(id), lines = try t.store.transcript(id)
        #expect(id.rawValue == "2026-12-24 14.00 Office move" && meeting.start == christmasEve && meeting.end == christmasEve + 12)
        #expect(meeting.state == .summarised && meeting.people == [Person(name: "Anna Example")] && meeting.problems == [])
        #expect(lines.map(\.speaker) == ["Kim", "Anna Example", "Speaker 1"] && lines.map(\.unsure) == [false, true, false])
        #expect(lines[1].text == "Yes, I will send the offer." && lines.allSatisfy { $0.channel == .mixed })
        #expect(try t.store.text(at: files.summary)?.contains("Anna sends the offer.") == true)
        #expect(t.store.summaryDoubt(meeting) == nil)
        #expect(try WAVReader(files.audio(.mixed)).seconds == 1)
        #expect(try Self.look(from.url) == before)
    }

    @Test func aSecondRunMakesNoDoubles() throws {
        let from = try TempFolder(), t = TempStore(), runner = ImportOldRuns(store: t.store, timeZone: Self.vienna)
        try Self.old(from.file("a"))
        // The same recording once more, with other names for the voices, and another recording.
        try Self.old(from.file("b"), names: ["Kim", "Robin", "Robin"], notes: nil)
        try Self.old(from.file("c/deeper"), words: "something else entirely")

        let look = try runner.run(from.url, dryRun: true)
        #expect(look.map(\.outcome) == [.wouldMake, .isThere(from.file("a").path), .wouldMake])
        #expect(try t.store.ids().isEmpty)

        let first = try runner.run(from.url)
        #expect(try t.store.ids().count == 2)
        guard case .made(let a) = first[0].outcome, case .made(let c) = first[2].outcome else { Issue.record("\(first)"); return }
        #expect(first[1].outcome == .isThere(a.rawValue))
        // Also after the owner has given it another title.
        try t.store.update(a) { $0.title = "Relocation" }
        #expect(try runner.run(from.url).map(\.outcome) == [.isThere(a.rawValue), .isThere(a.rawValue), .isThere(c.rawValue)])
        #expect(try t.store.ids().count == 2)
    }

    /// Half a meeting would be repaired at the next start as if a recording had died, and be there twice afterwards.
    @Test func anImportThatWasKilledLeavesNoMeetingAndNoDoubles() throws {
        let from = try TempFolder(), t = TempStore(), runner = ImportOldRuns(store: t.store, timeZone: Self.vienna)
        try Self.old(from.file("a"))
        let yard = t.store.hidden(ImportOldRuns.yard), half = try yard.create(title: "Office move", start: christmasEve).id
        try Data("half of the sound".utf8).write(to: yard.files(half).audio(.mixed))
        #expect(try t.store.ids().isEmpty)
        #expect(Recovery.run(t.store, now: christmasEve).repaired.isEmpty)

        // Somebody else has the name already.
        let other = try t.store.create(title: "Office move", start: christmasEve).id
        let runs = try runner.run(from.url)
        guard case .made(let id) = runs[0].outcome else { Issue.record("\(runs[0].outcome)"); return }
        #expect(id.rawValue == "\(other.rawValue) 2")
        let meeting = try t.store.load(id)
        #expect(meeting.id == id && meeting.state == .summarised)
        #expect(try t.store.transcript(id).count == 3)
        #expect(try Set(t.store.ids()) == [other, id])
        #expect(try FileManager.default.contentsOfDirectory(atPath: yard.root.path) == [])
        #expect(try String(contentsOf: t.store.files(id).facts, encoding: .utf8).contains("\"\(id.rawValue)\""))

        // Two at once would both bring in the same recording.
        let lock = try MeetingLock.hold(yard.root)
        #expect(throws: FileProblem.self) { try runner.run(from.url) }
        withExtendedLifetime(lock) {}
    }

    @Test func whatCannotBeReadIsToldAndHoldsUpNothing() throws {
        let from = try TempFolder(), t = TempStore()
        for (name, text) in [("1 broken", "{ audio:"), ("2 empty", #"{"audio": "a.m4a", "segments": []}"#), ("3 wrong", #"{"segments": [{"speaker": "Kim", "start": "soon"}]}"#)] {
            try FileManager.default.createDirectory(at: from.file(name), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: from.file(name).appendingPathComponent("pipeline.json"))
        }
        try Self.old(from.file("4 good"), notes: nil, sound: false)
        let runs = try ImportOldRuns(store: t.store, timeZone: Self.vienna).run(from.url)
        #expect(runs.count == 4)
        for run in runs.prefix(3) {
            guard case .failed(let why) = run.outcome else { Issue.record("\(run)"); continue }
            #expect(why.hasPrefix("pipeline.json"), "\(why)")
        }
        guard case .made(let id) = runs[3].outcome else { Issue.record("\(runs[3])"); return }
        let meeting = try t.store.load(id)
        #expect(meeting.state == .transcribed && meeting.problems == ["The sound was not brought in: there is no audio.wav in the old folder."])
        #expect(try t.store.ids() == [id])

        #expect(throws: FileProblem.self) { try ImportOldRuns(store: t.store).run(from.file("nothing")) }
        #expect(throws: FileProblem.self) { try ImportOldRuns(store: t.store).run(t.store.root) }
    }

    @Test func aTimeThatIsNotThatOfTheMeetingIsNoted() throws {
        let from = try TempFolder(), t = TempStore(), runner = ImportOldRuns(store: t.store, timeZone: Self.vienna)
        try Self.old(from.file("out-20261224-140000"), audio: "/nowhere/New Recording 12.m4a", words: "one")
        try Self.old(from.file("out-20261225-090000"), audio: "/nowhere/2026-12-24 Standup.m4a", words: "two")
        let runs = try runner.run(from.url, dryRun: true)
        #expect(runs[0].title == "New Recording 12" && runs[0].start == christmasEve && runs[0].doubts.count == 1)
        #expect(runs[0].doubts.first?.contains("not known") == true)
        #expect(runs[1].title == "Standup" && runs[1].start == christmasEve - 7200 && runs[1].doubts.first?.contains("12:00") == true)

        // The sound file itself is still there.
        let audio = from.file("memo.m4a")
        try Data("sound".utf8).write(to: audio)
        try FileManager.default.setAttributes([.modificationDate: christmasEve - 86_400], ofItemAtPath: audio.path)
        try Self.old(from.file("z"), audio: audio.path, words: "three")
        let last = try #require(try runner.run(from.url, dryRun: true).last)
        #expect(last.start == christmasEve - 86_400 && last.doubts.first?.contains("memo.m4a") == true)

        // A file of the same name in the folder this runs in is another one.
        let here = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.currentDirectoryPath)
        let name = try #require(here.first { !$0.hasPrefix(".") && ImportOldRuns.stamp($0) == nil })
        try Self.old(from.file("zz"), audio: name, words: "four")
        let relative = try #require(try runner.run(from.url, dryRun: true).last)
        #expect(relative.doubts.first?.contains("not known") == true, "\(relative.doubts)")
    }

    @Test(arguments: [("20261224 140000-1A2B3C4D", "Meeting", [2026, 12, 24, 14, 0, 0]), ("2026-12-24 14.00 Office move", "Office move", [2026, 12, 24, 14, 0]),
                      ("Standup 2026-12-24", "Standup", [2026, 12, 24]), ("New Recording 12", "New Recording 12", []), ("", "Meeting", []),
                      ("call with 20261399 people", "call with 20261399 people", []), ("1234567890123", "Meeting", [])] as [(String, String, [Int])])
    func namesOfRecordingsAreUnderstood(name: String, title: String, parts: [Int]) {
        #expect(ImportOldRuns.title(name) == title)
        #expect(ImportOldRuns.stamp(name)?.parts ?? [] == parts)
    }
}
