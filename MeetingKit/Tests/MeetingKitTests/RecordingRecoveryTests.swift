import Foundation
import Testing
@testable import MeetingKit

@Suite struct RecordingRecoveryTests {
    /// What an app leaves behind that dies while it records: headers a little old, a line half written.
    private func dead(_ t: TempStore, seconds: Double = 90.5) throws -> MeetingID {
        let m = try t.store.create(title: "Call", start: christmasEve)
        let files = try t.store.files(m.id)
        let me = try WAVWriter(files.audio(.me)), them = try WAVWriter(files.audio(.them))
        try me.append([Int16](repeating: 4, count: Int(seconds * 16_000)))
        try them.append([Int16](repeating: 4, count: Int(seconds * 16_000) - 4000))
        me.abandon(); them.abandon()
        // The header as it was before the last sound came.
        let raw = try FileHandle(forWritingTo: files.audio(.me))
        try raw.write(contentsOf: Data(WAVHeader.bytes(samples: 16_000)))
        try raw.close()
        try (TranscriptWriter.encode(line(1, "Me", 0, "Hello")) + Data("{\"id\":2,\"chan".utf8)).write(to: files.transcript)
        return m.id
    }

    @Test func aDeadRecordingBecomesAMeetingAgain() throws {
        let t = TempStore(), id = try dead(t)
        let report = Recovery.run(t.store, now: christmasEve)
        #expect(report == .init(repaired: [id], problems: []))
        let m = try t.store.load(id), files = try t.store.files(id)
        #expect(m.state == .recorded)
        #expect(m.end == christmasEve.addingTimeInterval(91))
        #expect(m.problems == [Recovery.sentence])
        #expect(try WAVReader(files.audio(.me)).seconds == 90.5)
        #expect(try t.store.transcript(id).map(\.text) == ["Hello"])
        #expect(try Data(contentsOf: files.transcript).last == UInt8(ascii: "\n"))
        #expect(try t.store.text(at: files.transcriptText)!.contains("Hello"))

        #expect(Recovery.run(t.store, now: christmasEve) == .init())
        #expect(try t.store.load(id) == m)
    }

    @Test func aRunningRecordingIsLeftAlone() async throws {
        let t = TempStore(), deadOne = try dead(t)
        let source = ScriptedSource(), session = RecordingSession(store: t.store, source: source, time: ManualClock().time)
        let running = try await session.start()
        source.send(block(.me, 0, 3))
        try await eventually("sound") { await session.state.elapsed >= 3 }
        #expect(Recovery.run(t.store, now: christmasEve).repaired == [deadOne])
        #expect(try t.store.load(running.id).state == .recording)
        source.send(block(.me, 3, 2))
        let m = await session.stop()
        #expect(m?.problems.contains(Recovery.sentence) == false)
        #expect(try WAVReader(t.store.files(running.id).audio(.me)).seconds == 5)
    }

    /// The real thing: another program holds the meeting, and then it is killed.
    @Test func aMeetingBelongsToItsProgramUntilThatIsGone() async throws {
        let t = TempStore(), id = try dead(t)
        let p = Process(), out = Pipe()
        p.executableURL = try EngineProcess.find("python3")
        p.arguments = ["-c", "import fcntl,os,sys,time; f=os.open(sys.argv[1],os.O_RDONLY); fcntl.flock(f,fcntl.LOCK_EX); print('held',flush=True); time.sleep(600)",
                       try t.store.files(id).folder.path]
        p.standardOutput = out
        try p.run()
        #expect(try out.fileHandleForReading.read(upToCount: 4) == Data("held".utf8))
        #expect(Recovery.run(t.store, now: christmasEve) == .init())
        #expect(try t.store.load(id).state == .recording)
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
        #expect(Recovery.run(t.store, now: christmasEve).repaired == [id])
    }

    /// A recording never goes on without its lock: the next repair would close it in the middle of the call.
    @Test func aFolderThatSomebodyKeepsIsNotRecordedInto() throws {
        let t = TempStore(), folder = try t.store.files(try t.store.create(title: "Call", start: christmasEve).id).folder
        var other: MeetingLock? = try MeetingLock.hold(folder)
        #expect(throws: FileProblem.self) { try MeetingLock.hold(folder, tries: 3) }
        #expect(other != nil)
        other = nil
        _ = try MeetingLock.hold(folder, tries: 3)
    }

    /// Some network drives know no locks. There at least two parts of this app do not get the same meeting.
    @Test func onADiskWithoutLocksThisAppStillKeepsItsPartsApart() throws {
        let t = try TempFolder()
        func attempt() throws -> MeetingLock? {
            switch try MeetingLock.takeWithoutLocks(open(t.url.path, O_RDONLY), t.url) {
            case .held(let lock), .unsupported(let lock): return lock
            case .busy: return nil
            }
        }
        var first = try attempt()
        #expect(first != nil)
        #expect(try attempt() == nil)
        first = nil
        #expect(try attempt() != nil)
    }

    /// And another program can only see that something is being written: from the first moment on, before there is sound.
    @Test func aMeetingThatWasJustMadeLooksAlive() throws {
        let t = TempStore(), files = try t.store.files(try t.store.create(title: "Call", start: christmasEve).id)
        #expect(Recovery.grewLately(files, now: Date()))
        #expect(!Recovery.grewLately(files, now: Date().addingTimeInterval(1000)))
    }

    /// "Nobody can say" is not "this disk has no locks", after which a meeting is repaired without one.
    @Test func aLockThatCannotBeAskedForIsAnError() throws {
        let t = try TempFolder()
        #expect(throws: FileProblem.self) { try MeetingLock.take(t.file("not there")) }
    }

    /// The clock of a network drive may be ahead of the Mac's. Its files are no less alive for that.
    @Test(arguments: [(0.0, true), (119.0, true), (121.0, false), (-300.0, true), (-90_000.0, false)])
    func aFileThatWasJustWrittenIsAlive(age: Double, alive: Bool) {
        #expect(Recovery.isFresh(christmasEve.addingTimeInterval(-age), now: christmasEve) == alive)
    }

    @Test func damageIsSaidAndDoesNotStopTheRepair() throws {
        let t = TempStore(), id = try dead(t), files = try t.store.files(id)
        try Data("rubbish in the middle\n{}\n".utf8).write(to: files.transcript)
        var foreign = Data(WAVHeader.bytes(samples: 4)) + Data(count: 8)
        foreign[22] = 2 // stereo
        try foreign.write(to: files.audio(.them))
        #expect(Recovery.run(t.store, now: christmasEve).repaired == [id])
        let m = try t.store.load(id)
        #expect(m.state == .recorded && m.end == christmasEve.addingTimeInterval(91))
        #expect(m.problems.count == 3)
        #expect(m.problems.contains { $0.contains("transcript is damaged") })
        #expect(m.problems.contains { $0.contains("not made by this app") })
        #expect(try Data(contentsOf: files.audio(.them)) == foreign)
    }

    @Test func aMeetingWithoutSoundIsKeptAndSaysSo() throws {
        let t = TempStore(), m = try t.store.create(title: "Call", start: christmasEve)
        #expect(Recovery.run(t.store, now: christmasEve).repaired == [m.id])
        #expect(try t.store.load(m.id).problems.contains("This recording holds no sound."))
        #expect(try t.store.load(m.id).end == christmasEve)
    }

    @Test func aMeetingOfANewerVersionIsReportedNotTouched() throws {
        let t = TempStore(), id = try dead(t), url = try t.store.files(id).facts
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        o["format"] = 2
        try JSONSerialization.data(withJSONObject: o).write(to: url)
        let report = Recovery.run(t.store, now: christmasEve)
        #expect(report.repaired.isEmpty && report.problems.count == 1)
        #expect(try t.store.load(id).state == .recording)
    }
}
