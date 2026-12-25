import Foundation
import Testing
@testable import MeetingKit
#if canImport(Glibc)
import Glibc
#endif

@Suite struct RecordingSessionTests {
    /// Everything one recording needs, with time and sound in the hands of the test.
    private final class Rig: @unchecked Sendable {
        let temp = TempStore(), clock = ManualClock(), source = ScriptedSource(), engine = ScriptedEngine()
        let session: RecordingSession
        var store: MeetingStore { temp.store }

        init(live: Bool = true, guests: [Person] = [], options: RecordingOptions = .init()) {
            let event = CalendarEvent(id: "e1", title: "Weekly sync", start: christmasEve, end: christmasEve + 1800, guests: guests)
            session = RecordingSession(store: temp.store, source: source, transcriber: live ? engine : nil,
                                       context: CallContext(app: "Zoom", event: event), owner: "Kim", options: options, time: clock.time)
        }

        /// Sound on both sides, one second at a time.
        func play(_ seconds: Range<Int>, me: Int16 = 1000, them: Int16? = 2000) async throws {
            for s in seconds {
                source.send(block(.me, Double(s), 1, value: me))
                if let them { source.send(block(.them, Double(s), 1, value: them)) }
            }
            let end = Double(seconds.upperBound)
            try await eventually("\(end) seconds of sound") { await session.state.elapsed >= end }
        }

        func seconds(_ id: MeetingID, _ channel: AudioChannel) throws -> Double {
            try WAVReader(store.files(id).audio(channel)).seconds
        }

        func isEmpty() throws -> Bool { try store.ids().isEmpty }

        /// `play` is done as soon as one side is that far; the last block of the other may still be on its way.
        /// A test that takes the disk away needs both in their files.
        func bothSidesHave(_ end: Double, of id: MeetingID) async throws {
            try await eventually("\(end) seconds in both files") { try seconds(id, .me) == end && seconds(id, .them) == end }
        }

        #if os(Linux)
        /// The disk is full for the open files whose path fits: from now on they are /dev/full, and the system
        /// itself refuses every write.
        func fillDisk(where fits: (String) -> Bool) throws {
            let full = open("/dev/full", O_WRONLY)
            defer { close(full) }
            for fd in try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").compactMap(Int32.init) {
                if let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(fd)"), fits(path) { dup2(full, fd) }
            }
        }
        #endif
    }

    private func said(_ channel: AudioChannel, _ start: Double, _ end: Double, _ text: String, voice: String? = nil) -> LiveEvent {
        .final(channel: channel, start: start, end: end, text: text, words: [], speaker: voice)
    }

    @Test func aCallBecomesPlainFiles() async throws {
        let r = Rig(guests: [Person(name: "Anna Example")])
        let m = try await r.session.start()
        #expect(m.state == .recording)
        try await r.play(0..<10)
        r.engine.say.yield(said(.me, 1, 3, "Shall we start?"))
        r.engine.say.yield(said(.them, 4, 6, "Yes, let us begin.", voice: "a"))
        try await r.play(10..<20)
        // On the disk while the call still runs.
        try await eventually("two lines") { try r.store.transcript(m.id).count == 2 }
        #expect(await r.session.state.lines == (try r.store.transcript(m.id)))
        #expect(try r.store.load(m.id).madeBy["live"] == "scripted engine")

        let done = try #require(await r.session.stop())
        #expect(done.state == .recorded && done.end == christmasEve + 20 && done.problems == [])
        #expect(try r.store.load(m.id) == done)
        #expect(try r.seconds(m.id, .me) == 20 && r.seconds(m.id, .them) == 20)
        #expect(try WAVReader(r.store.files(m.id).audio(.them)).read(count: 1) == [2000])
        #expect(try r.store.transcript(m.id).map(\.speaker) == ["Kim", "Anna Example"])
        let text = try r.store.text(at: r.store.files(m.id).transcriptText)!
        #expect(text.contains("**Kim** [00:01]\nShall we start?"))
        #expect(r.engine.fed.count == 40)
        #expect(await r.session.state.phase == .stopped)
    }

    @Test func theWindowSeesWhatTheFileHolds() async throws {
        let r = Rig()
        let m = try await r.session.start()
        let watching = Task { () -> [RecordingState] in
            var all: [RecordingState] = []
            for await s in r.session.updates { all.append(s) }
            return all
        }
        try await r.play(0..<3)
        r.engine.say.yield(.partial(channel: .me, start: 1, text: "Shall"))
        try await eventually("the guess") { await r.session.state.open == [.me: "Shall"] }
        r.engine.say.yield(said(.me, 1, 3, "Shall we?"))
        r.engine.say.yield(said(.them, 1.5, 4, "We should."))
        r.engine.say.yield(.missed(channel: .them, start: 5, end: 7, reason: "test"))
        try await r.play(3..<30)
        await r.session.stop()
        let all = await watching.value, last = try #require(all.last), file = try r.store.transcript(m.id)
        #expect(last.phase == .stopped && last.lines == file && file.count == 3)
        #expect(last.open.isEmpty)
        #expect(file.map(\.id) == [1, 2, 3])
        #expect(file.last?.missing == "test")
        // Never a line in the window that is not in the file, at any moment.
        #expect(all.allSatisfy { s in s.lines.allSatisfy(file.contains) })
    }

    @Test func anEngineThatHangsCostsNoSound() async throws {
        let r = Rig()
        r.engine.hangsInFeed = true
        r.engine.hangsInFinish = true
        let m = try await r.session.start()
        try await r.play(0..<200)
        #expect(await r.session.state.warnings.contains { $0.contains("could not keep up") })
        let stop = Task { await r.session.stop() }
        try await eventually("the end of the sound") { try WAVReader(r.store.files(m.id).audio(.me)).samples == 200 * rate }
        try await eventually("the end of patience") { r.clock.advance(5); return await r.session.state.phase == .stopped }
        let done = try #require(await stop.value)
        #expect(done.state == .recorded)
        #expect(try r.seconds(m.id, .them) == 200)
        // The whole call is marked as missing in the text, on both sides.
        let holes = try r.store.transcript(m.id)
        #expect(holes.allSatisfy { $0.missing != nil })
        for channel in [AudioChannel.me, .them] {
            let mine = holes.filter { $0.channel == channel }
            #expect(mine.map(\.start).min() == 0 && mine.map(\.end).max() == 200)
            #expect(mine.reduce(0) { $0 + $1.end - $1.start } == 200)
        }
        #expect(done.problems.contains { $0.contains("has holes") })
    }

    @Test func withoutAnEngineTheOwnerIsToldAndTheSoundIsRecorded() async throws {
        let r = Rig()
        r.engine.prepareError = EngineProblem("The model is not downloaded: run this.")
        let m = try await r.session.start()
        try await r.play(0..<30)
        try await eventually("a window that says so") { await r.session.state.live == .failed("The model is not downloaded: run this.") }
        let done = try #require(await r.session.stop())
        #expect(try r.seconds(m.id, .me) == 30)
        #expect(done.problems.contains { $0.contains("There is no live transcript") && $0.contains("run this.") && !$0.contains("..") })
        #expect(done.madeBy["live"] == nil)
        #expect(try r.store.transcript(m.id).map(\.end) == [30, 30])
    }

    /// What waited for the model is one hole, together with what is said afterwards, and nothing is told twice.
    @Test func anEngineThatFailsToLoadAfterAWhileLeavesOneHole() async throws {
        let r = Rig()
        let (loading, loaded) = AsyncStream<Void>.makeStream()
        r.engine.loading = loading
        r.engine.prepareError = EngineProblem("The model is damaged.")
        r.engine.hangsInFinish = true
        let m = try await r.session.start()
        try await r.play(0..<5)
        #expect(await r.session.state.live == .loading)
        // The failure comes while sound goes on, so it may meet the new sound in any order.
        loaded.finish()
        try await r.play(5..<30)
        try await eventually("the failure") { await r.session.state.live == .failed("The model is damaged.") }
        let stop = Task { await r.session.stop() }
        try await eventually("the end of the sound") { try WAVReader(r.store.files(m.id).audio(.them)).samples == 30 * rate }
        try await eventually("the end of patience") { r.clock.advance(5); return await r.session.state.phase == .stopped }
        _ = await stop.value
        let holes = try r.store.transcript(m.id)
        #expect(holes.map(\.start) == [0, 0] && holes.map(\.end) == [30, 30])
        #expect(holes.allSatisfy { $0.missing == "The model is damaged." })
    }

    /// An engine that is gone without a word: what it was given is a hole, and what comes after as well.
    @Test func anEngineThatFallsSilentLeavesOneHoleToTheEnd() async throws {
        let r = Rig()
        let m = try await r.session.start()
        try await r.play(0..<5)
        r.engine.say.finish()
        try await eventually("a window that says so") { await r.session.state.live == .failed("The speech engine stopped.") }
        try await r.play(5..<8)
        let done = try #require(await r.session.stop())
        #expect(done.problems.contains { $0.contains("There is no live transcript from") })
        for channel in [AudioChannel.me, .them] {
            let holes = try r.store.transcript(m.id).filter { $0.channel == channel }
            #expect(holes.allSatisfy { $0.missing != nil })
            #expect(holes.reduce(0) { $0 + $1.end - $1.start } == 8)
        }
    }

    /// No time passes on the clock here: whoever waits for the model waits for ever.
    @Test func aStopDoesNotWaitForAModelThatIsStillLoading() async throws {
        let r = Rig()
        r.engine.loadGate = (r.clock, 10_000)
        let m = try await r.session.start()
        try await r.play(0..<5)
        let stop = Task { await r.session.stop() }
        try await eventually("the end", within: 20) { await r.session.state.phase == .stopped }
        let done = try #require(await stop.value)
        let holes = try r.store.transcript(m.id)
        #expect(holes.map(\.start) == [0, 0] && holes.map(\.end) == [5, 5])
        #expect(holes.allSatisfy { $0.missing == "the speech engine was not ready when the call ended" })
        // Nothing broke: the call was only shorter than the loading.
        #expect(done.state == .recorded && done.problems.count == 1)
        #expect(done.problems.first?.contains("has holes") == true)
        // Nobody goes on loading either: its waiting was broken off.
        try await eventually("the end of the loading", within: 20) { r.engine.isLoaded }
    }

    /// An engine that dies while it loads may never answer.
    @Test func aStopDoesNotWaitForAnEngineThatIsGoneAndStillLoading() async throws {
        let r = Rig()
        r.engine.loadGate = (r.clock, 10_000)
        try await r.session.start()
        try await r.play(0..<5)
        r.engine.say.finish()
        try await eventually("a window that says so") { await r.session.state.live == .failed("The speech engine stopped.") }
        let stop = Task { await r.session.stop() }
        try await eventually("the end", within: 20) { await r.session.state.phase == .stopped }
        #expect(await stop.value?.state == .recorded)
    }

    @Test func aModelThatIsReadyAfterTheCallChangesNothing() async throws {
        let r = Rig()
        r.engine.loadGate = (r.clock, 10_000)
        let m = try await r.session.start()
        try await r.play(0..<5)
        let stop = Task { await r.session.stop() }
        try await eventually("the end of patience") { r.clock.advance(5); return await r.session.state.phase == .stopped }
        let done = try #require(await stop.value)
        r.clock.advance(20_000)
        try await eventually("the model") { r.engine.isLoaded }
        // Whatever the engine wants to say about it gets its turn first.
        for _ in 0..<50 { await Task.yield(); _ = await r.session.state }
        #expect(done.madeBy["live"] == nil && done.state == .recorded)
        #expect(try r.store.load(m.id) == done)
        #expect(await r.session.state.live != .listening)
    }

    /// While nothing plays, macOS sends nothing. The engine must hear that the sentence is over all the same.
    @Test func aSideThatStopsSendingGivesTheEngineSilence() async throws {
        let r = Rig()
        let m = try await r.session.start()
        func theirs() -> [AudioBlock] { r.engine.fed.filter { $0.channel == .them } }
        try await r.play(0..<5)
        try await r.play(5..<15, them: nil)
        try await eventually("the silence") { theirs().last?.end == 9 }
        let silence = theirs().dropFirst(5)
        #expect(silence.first?.start == 5 && silence.allSatisfy { !ChannelRecorder.hasSound($0.samples) })
        #expect(silence.reduce(0) { $0 + $1.duration } == 4)
        // No more than that, and it is only for the engine.
        try await r.play(15..<17)
        try await eventually("the sound") { theirs().last?.end == 17 }
        #expect(theirs().count == 5 + silence.count + 2)
        await r.session.stop()
        let them = try WAVReader(r.store.files(m.id).audio(.them))
        #expect(them.seconds == 17)
        #expect(try them.read(from: 5 * rate - 1, count: 2) == [2000, 0] && them.read(from: 15 * rate - 1, count: 2) == [0, 2000])
    }

    /// Sound behind a silence that covers the same time would be out of order, and lost if the engine died then.
    private func isInOrder(_ r: Rig) -> Bool {
        AudioChannel.allCases.allSatisfy { channel in
            let fed = r.engine.fed.filter { $0.channel == channel }
            return zip(fed, fed.dropFirst()).allSatisfy { $0.end <= $1.start + 0.001 }
        }
    }

    /// The Mac slept: the clock went on, the sound did not.
    @Test func afterASleepTheEngineStillGetsTheSoundInOrder() async throws {
        let r = Rig()
        try await r.session.start()
        try await r.play(0..<5)
        r.clock.advance(3600)
        try await eventually("a second of the clock") { r.clock.advance(1); return await r.session.state.elapsed > 3000 }
        try await r.play(5..<7)
        try await eventually("the sound") { r.engine.fed.last { $0.channel == .them }?.end == 7 }
        #expect(isInOrder(r))
        await r.session.stop()
    }

    @Test func aSideThatArrivesALittleLateIsStillInOrder() async throws {
        let r = Rig()
        try await r.session.start()
        try await r.play(0..<5)
        try await r.play(5..<7, them: nil)
        try await eventually("the silence") { (r.engine.fed.last { $0.channel == .them }?.end ?? 0) > 5 }
        r.source.send(block(.them, 6.5, 1, value: 2000))
        try await eventually("the sound") { r.engine.fed.last { $0.channel == .them }?.end == 7.5 }
        #expect(isInOrder(r))
        await r.session.stop()
    }

    /// Later than that, and the engine has heard silence for this time already: a hole, and nothing out of order.
    @Test func aSideThatArrivesFarTooLateIsAHoleOnce() async throws {
        let r = Rig()
        let m = try await r.session.start()
        func theirs() -> Double { r.engine.fed.last { $0.channel == .them }?.end ?? 0 }
        try await r.play(0..<5)
        try await r.play(5..<8, them: nil)
        try await eventually("the silence") { theirs() == 7 }
        for start in [5.0, 6, 7] { r.source.send(block(.them, start, 1, value: 2000)) }
        try await eventually("the sound") { theirs() == 8 }
        // It has learned: this time it waits for the same delay.
        try await r.play(8..<11, them: nil)
        for start in [8.0, 9, 10] { r.source.send(block(.them, start, 1, value: 2000)) }
        try await eventually("the sound") { theirs() == 11 }
        #expect(isInOrder(r))
        await r.session.stop()
        let holes = try r.store.transcript(m.id).filter { $0.missing != nil }
        #expect(holes.allSatisfy { $0.channel == .them && $0.start >= 5 && $0.end <= 7 })
        #expect(holes.reduce(0) { $0 + $1.end - $1.start } == 2)
        #expect(try r.seconds(m.id, .them) == 11)
    }

    /// It hung for long, and then all of it comes at once: only what the silence covered is lost to the live text.
    @Test func aSideThatWasStuckForLongIsHeardAgain() async throws {
        let r = Rig()
        let m = try await r.session.start()
        func theirs() -> Double { r.engine.fed.last { $0.channel == .them }?.end ?? 0 }
        try await r.play(0..<5)
        try await r.play(5..<30, them: nil)
        try await eventually("the silence") { theirs() == 9 }
        for start in 5..<30 { r.source.send(block(.them, Double(start), 1, value: 2000)) }
        try await eventually("the sound") { theirs() == 30 }
        #expect(isInOrder(r))
        await r.session.stop()
        let holes = try r.store.transcript(m.id).filter { $0.missing != nil }
        #expect(holes.allSatisfy { $0.channel == .them && $0.start >= 5 && $0.end <= 9 })
        #expect(holes.reduce(0) { $0 + $1.end - $1.start } == 4)
        #expect(try r.seconds(m.id, .them) == 30)
    }

    @Test func recordingWithoutLiveTextHasNoHoles() async throws {
        let r = Rig(live: false)
        let m = try await r.session.start()
        try await r.play(0..<5)
        let done = try #require(await r.session.stop())
        #expect(done.problems == [] && done.state == .recorded)
        #expect(try r.store.transcript(m.id) == [])
    }

    // MARK: silence

    @Test func completeSilenceOfTheOtherSideIsAFaultAndNoiseIsNot() async throws {
        let r = Rig(live: false)
        let m = try await r.session.start()
        try await r.play(0..<19, them: 0)
        #expect(await r.session.state.warnings == [])
        try await r.play(19..<25, them: 0)
        #expect(await r.session.state.warnings.count == 1)
        #expect(await r.session.state.warnings[0].contains("Screen & System Audio Recording"))
        #expect(try r.store.load(m.id).problems.first?.contains("The other side was completely silent from 00:00 on") == true)
        // The quietest noise there is. So the permission is there, and nobody had spoken yet.
        try await r.play(25..<60, them: 1)
        #expect(await r.session.state.warnings == [])
        #expect(try r.store.load(m.id).problems == [])
        // From now on silence is only a call in which nobody speaks.
        try await r.play(60..<90, them: 0)
        #expect(await r.session.state.warnings == ["Nothing at all has been heard from the other side for 20 seconds."])
        #expect(await r.session.stop()?.problems == [])
    }

    @Test func aMicrophoneWithoutPermissionIsToldAndAMutedOneOnlyHinted() async throws {
        let r = Rig(live: false)
        let m = try await r.session.start()
        try await r.play(0..<25, me: 0)
        #expect(await r.session.state.warnings.first?.contains("Privacy & Security > Microphone") == true)
        #expect(try r.store.load(m.id).problems.first?.contains("The microphone was completely silent") == true)
        try await r.play(25..<30)
        try await r.play(30..<55, me: 0)
        let warnings = await r.session.state.warnings
        #expect(warnings.count == 1 && warnings[0].contains("If you are not muted") && !warnings[0].contains("System Settings"))
        #expect(await r.session.stop()?.problems == [])
    }

    /// Nobody says goodbye with five minutes of silence: something broke, and nobody may have looked.
    @Test func aSideThatIsNeverHeardAgainIsToldAfterwards() async throws {
        let r = Rig(live: false)
        try await r.session.start()
        try await r.play(0..<10)
        try await r.play(10..<320, them: 0)
        #expect(await r.session.stop()?.problems
            == ["The other side was not heard any more after 00:10. If somebody was still talking, it was not recorded."])
    }

    /// Only one side's clock is mad: the file must not run ahead of the other. A real pause of that length is one.
    @Test func aJumpWithoutTimeIsReportedAndARealPauseIsFilled() async throws {
        let r = Rig(live: false)
        let m = try await r.session.start()
        try await r.play(0..<2)
        r.source.send(block(.them, 500, 1))
        try await r.play(2..<4, them: nil)
        #expect(try r.store.load(m.id).problems.filter { $0.contains("the other side's sound jumped at 00:02") }.count == 1)
        r.clock.advance(400)
        r.source.send(block(.me, 400, 1)); r.source.send(block(.them, 400, 1))
        try await eventually("the pause") { await r.session.state.elapsed >= 401 }
        let done = try #require(await r.session.stop())
        #expect(try r.seconds(m.id, .me) == 401 && r.seconds(m.id, .them) == 401)
        #expect(done.problems.count == 1)
    }

    @Test func aLostChannelDoesNotTakeTheOtherWithIt() async throws {
        let r = Rig(live: false)
        let m = try await r.session.start()
        try await r.play(0..<5)
        r.source.notice.yield("The other side cannot be heard: the output changed.")
        try await r.play(5..<40, them: nil)
        #expect(await r.session.state.warnings.contains { $0.contains("Nothing at all has been heard from the other side") })
        // It comes back, and is where it belongs.
        try await r.play(40..<45)
        let done = try #require(await r.session.stop())
        #expect(try r.seconds(m.id, .me) == 45 && r.seconds(m.id, .them) == 45)
        let them = try WAVReader(r.store.files(m.id).audio(.them))
        #expect(try them.read(from: 5 * rate, count: 1) == [0] && them.read(from: 40 * rate, count: 1) == [2000])
        // The source knows that it is a fault. Silence alone would not be one.
        #expect(done.problems == ["At 00:05: The other side cannot be heard: the output changed."])
    }

    @Test func aSideThatNeverComesIsNoEmptyFile() async throws {
        let r = Rig(live: false)
        let m = try await r.session.start()
        try await r.play(0..<3, them: nil)
        let done = try #require(await r.session.stop())
        #expect(done.problems == ["Nothing was recorded from the other side: no sound arrived."])
        #expect(!FileManager.default.fileExists(atPath: try r.store.files(m.id).audio(.them).path))
    }

    @Test func noSoundAtAllIsNoticedByTheClock() async throws {
        let r = Rig(live: false)
        try await r.session.start()
        try await eventually("the warnings") { r.clock.advance(1); return await r.session.state.warnings.count == 2 }
        // Nothing came, so nothing is kept.
        #expect(await r.session.stop() == nil)
        #expect(try r.isEmpty())
        #expect(await r.session.state.failure == "Nothing was recorded, so no meeting was kept.")
    }

    /// The Mac slept, or its clock was set: the warning must not stay when the sound is back.
    @Test func aJumpOfTheClockLeavesNoWarningBehind() async throws {
        let r = Rig(live: false)
        try await r.session.start()
        try await r.play(0..<5)
        r.clock.advance(3600)
        try await eventually("a warning") { r.clock.advance(1); return await !r.session.state.warnings.isEmpty }
        r.source.send(block(.me, 5, 1)); r.source.send(block(.them, 5, 1))
        try await eventually("calm") { await r.session.state.warnings.isEmpty }
        try await r.play(6..<8)
        #expect(await r.session.stop()?.end == christmasEve + 8)
    }

    // MARK: start and stop

    @Test func aSourceThatCannotStartLeavesNothing() async throws {
        let r = Rig()
        r.source.startError = Broken()
        await #expect(throws: Broken.self) { try await r.session.start() }
        #expect(try r.isEmpty())
        #expect(r.source.stops == 1)
        #expect(await r.session.state.phase == .stopped)
        #expect(await r.session.state.failure == "The recording could not start: the sound card caught fire")
        #expect(await r.session.stop() == nil)
        await #expect(throws: RecordingError.alreadyUsed) { try await r.session.start() }
    }

    @Test func aDiskThatCannotBeWrittenStopsTheSourceAgain() async throws {
        let t = TempStore()
        try Data().write(to: t.store.root) // A file where the folder should be.
        let source = ScriptedSource(), session = RecordingSession(store: t.store, source: source, time: ManualClock().time)
        await #expect(throws: (any Error).self) { try await session.start() }
        #expect(source.stops == 1)
        #expect(await session.state.phase == .stopped)
    }

    @Test func stoppedWhileThePermissionIsAsked() async throws {
        let r = Rig()
        r.source.startGate = (r.clock, 5)
        let start = Task { try await r.session.start() }
        try await eventually("starting") { await r.session.state.phase == .starting }
        let stop = Task { await r.session.stop() }
        try await eventually("the stop") { r.source.stops > 0 }
        r.clock.advance(5)
        #expect(await stop.value == nil)
        await #expect(throws: RecordingError.stoppedWhileStarting) { try await start.value }
        #expect(try r.isEmpty())
    }

    @Test func aSourceThatNeverStartsCannotHoldUpAStop() async throws {
        let r = Rig()
        r.source.startGate = (r.clock, 10_000)
        let start = Task { try await r.session.start() }
        try await eventually("starting") { await r.session.state.phase == .starting }
        let stop = Task { await r.session.stop() }
        try await eventually("the end of patience") { r.clock.advance(2); return await r.session.state.phase == .stopped }
        #expect(await stop.value == nil)
        // Much later it does start after all.
        r.clock.advance(20_000)
        await #expect(throws: RecordingError.stoppedWhileStarting) { try await start.value }
        #expect(try r.isEmpty())
    }

    @Test func aSourceThatDoesNotStopCannotHoldUpAStop() async throws {
        let r = Rig(live: false)
        r.source.endsOnStop = false
        let m = try await r.session.start()
        try await r.play(0..<5)
        let stop = Task { await r.session.stop() }
        try await eventually("the end of patience") { r.clock.advance(2); return await r.session.state.phase == .stopped }
        #expect(await stop.value?.state == .recorded)
        r.source.send(block(.me, 5, 1))
        #expect(try r.seconds(m.id, .me) == 5)
    }

    @Test func stoppingTwiceAndFromAClosedWindowGivesOneMeeting() async throws {
        let r = Rig()
        let m = try await r.session.start()
        try await r.play(0..<5)
        let closing = Task { await r.session.stop() }
        closing.cancel()
        async let a = r.session.stop()
        async let b = r.session.stop()
        let all = await [closing.value, a, b, r.session.stop()]
        #expect(all.allSatisfy { $0?.id == m.id && $0?.state == .recorded })
        #expect(r.source.stops == 1)
    }

    @Test func aSourceThatBreaksBeforeAnySoundLeavesNoMeeting() async throws {
        let r = Rig()
        try await r.session.start()
        r.source.end(Broken())
        try await eventually("the end") { await r.session.state.phase == .stopped }
        #expect(try r.isEmpty())
        #expect(await r.session.state.failure?.contains("the sound card caught fire") == true)
    }

    @Test func aSourceThatBreaksLaterKeepsWhatWasRecorded() async throws {
        let r = Rig()
        let m = try await r.session.start()
        try await r.play(0..<5)
        r.source.end(Broken())
        try await eventually("the end") { await r.session.state.phase == .stopped }
        let done = try r.store.load(m.id)
        #expect(done.state == .recorded && done.end == christmasEve + 5)
        #expect(done.problems.contains { $0.contains("stopped by itself: the sound card caught fire") })
        #expect(await r.session.stop()?.id == m.id)
    }

    @Test func whatTheOwnerTypedIsNeverThrownAway() async throws {
        let r = Rig(live: false)
        let m = try await r.session.start()
        try SafeFile.write("call Anna back", to: r.store.files(m.id).notes)
        #expect(await r.session.stop()?.id == m.id)
        #expect(try r.store.text(at: r.store.files(m.id).notes) == "call Anna back")
    }

    // MARK: disk

    @Test func aFullDiskIsWarnedAboutBefore() async throws {
        var options = RecordingOptions()
        options.freeDisk = { _ in 38_400_000 }
        let r = Rig(live: false, options: options)
        #expect(r.session.diskWarning() == "Only 38 MB are free on the disk: enough for about 10 minutes of recording.")
        try await r.session.start()
        #expect(await r.session.state.warnings == [r.session.diskWarning()])
        await r.session.stop()
        #expect(RecordingOptions.free(at: r.store.root.appendingPathComponent("a/b"))! > 0)
        #expect(Rig(live: false).session.diskWarning() == nil)
    }

    #if os(Linux)
    @Test func aDiskThatFillsUpEndsTheRecordingAndKeepsWhatIsThere() async throws {
        let r = Rig()
        let m = try await r.session.start()
        try await r.play(0..<7)
        try await r.bothSidesHave(7, of: m.id)
        let path = try r.store.files(m.id).audio(.them).path
        try r.fillDisk { $0 == path }
        r.source.send(block(.me, 7, 1)); r.source.send(block(.them, 7, 1))
        try await eventually("the end") { await r.session.state.phase == .stopped }
        let failure = try #require(await r.session.state.failure)
        #expect(failure.contains("No space left on device") && failure.contains("is kept"))
        let done = try r.store.load(m.id)
        #expect(done.state == .recorded && done.problems.contains(failure))
        #expect(try r.seconds(m.id, .them) == 7 && r.seconds(m.id, .me) == 8)
        #expect(r.source.stops == 1)
    }

    /// Nothing at all can be written any more: no open file, and no new one either (the folder is locked, which
    /// is as close to a full disk as a test gets without a disk of its own).
    @Test(.enabled(if: getuid() != 0, "nothing is locked for root"))
    func whenTheDiskTakesNothingMoreTheOwnerIsToldAllOfItAndTheNextStartRepairs() async throws {
        let r = Rig()
        let m = try await r.session.start(), files = try r.store.files(m.id), folder = files.folder.path
        try await r.play(0..<7)
        try await r.bothSidesHave(7, of: m.id)
        try r.fillDisk { $0.hasPrefix(folder + "/") }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        r.source.send(block(.me, 7, 1)); r.source.send(block(.them, 7, 1))
        try await eventually("the end") { await r.session.state.phase == .stopped }
        let failure = try #require(await r.session.state.failure)
        #expect(failure.contains("No space left on device") && failure.contains("could not be closed properly") && failure.contains("next start"))
        #expect(try r.store.load(m.id).state == .recording)

        // There is room again, and the app starts anew.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        #expect(Recovery.run(r.store, now: christmasEve) == .init(repaired: [m.id]))
        let after = try r.store.load(m.id)
        #expect(after.state == .recorded && after.end == christmasEve + 7)
        #expect(after.problems.contains { $0.contains("the disk took nothing more") })
        #expect(try r.seconds(m.id, .me) == 7 && r.seconds(m.id, .them) == 7)
    }

    /// The disk was full for a moment and has half of a line.
    @Test func linesTheDiskRefusedAreWrittenLater() async throws {
        let r = Rig()
        let m = try await r.session.start(), path = try r.store.files(m.id).transcript.path
        try await r.play(0..<3)
        r.engine.say.yield(said(.me, 0, 2, "one"))
        try await r.play(3..<10)
        try await eventually("a line") { try r.store.transcript(m.id).count == 1 }
        try r.fillDisk { $0 == path }
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.seekToEnd()
        try file.write(contentsOf: Data("{\"id\":2,\"chan".utf8))
        try file.close()
        r.engine.say.yield(said(.them, 8, 10, "two"))
        try await r.play(10..<20)
        try await eventually("the warning") { await r.session.state.warnings.contains { $0.contains("cannot be written") } }
        #expect(await r.session.state.lines.map(\.text) == ["one"])
        r.engine.say.yield(said(.me, 18, 20, "three"))
        try await r.play(20..<30)
        try await eventually("all lines") { try r.store.transcript(m.id).map(\.text) == ["one", "two", "three"] }
        #expect(await r.session.state.lines == (try r.store.transcript(m.id)))
        #expect(await r.session.state.warnings == [])
        let done = try #require(await r.session.stop())
        #expect(done.problems == [] && done.state == .recorded)
        #expect(try r.store.transcript(m.id).map(\.id) == [1, 2, 3])
    }

    /// Nobody says a word after the disk has room again.
    @Test func aLineTheDiskRefusedIsWrittenWithoutWaitingForTheNextOne() async throws {
        let r = Rig()
        let m = try await r.session.start(), path = try r.store.files(m.id).transcript.path
        try await r.play(0..<3)
        try r.fillDisk { $0 == path }
        r.engine.say.yield(said(.me, 0, 2, "one"))
        try await r.play(3..<10)
        try await eventually("the warning") { await r.session.state.warnings.contains { $0.contains("cannot be written") } }
        #expect(try r.store.transcript(m.id) == [])
        try await eventually("the line", within: 20) { r.clock.advance(1); return try r.store.transcript(m.id).map(\.text) == ["one"] }
        try await eventually("no warning") { r.clock.advance(1); return await !r.session.state.warnings.contains { $0.contains("cannot be written") } }
        await r.session.stop()
    }
    #endif

    // MARK: length

    /// Two hours of both sides with a line every few seconds, as fast as it goes.
    @Test func twoHoursInSecondsAndNoGrowth() async throws {
        var options = RecordingOptions()
        options.syncEvery = 600 // The disk of a test machine is shared; the length is what matters here.
        let r = Rig(options: options)
        r.engine.forgetsSound = true
        let m = try await r.session.start()
        let talking = Task { [engine = r.engine] in
            // Speaks as fast as sound comes in.
            for n in 0..<1440 {
                let start = Double(n * 5)
                while Double(engine.count) / 2 < start + 5 { try await Task.sleep(nanoseconds: 200_000) }
                engine.say.yield(.final(channel: n % 2 == 0 ? .me : .them, start: start + 0.5, end: start + 4,
                                        text: "sentence number \(n) of a very long meeting", words: [], speaker: nil))
            }
        }
        var memory: [Int] = []
        for minute in 0..<120 {
            try await r.play(minute * 60..<(minute + 1) * 60)
            // The live side may not be overtaken: this is a test of length, not of speed.
            try await eventually("the engine") { r.engine.count == (minute + 1) * 120 }
            if minute == 29 || minute == 119, let now = residentMegabytes() { memory.append(now) }
        }
        try await talking.value
        let done = try #require(await r.session.stop())
        #expect(done.end == christmasEve + 7200 && done.problems == [])
        #expect(try r.seconds(m.id, .me) == 7200 && r.seconds(m.id, .them) == 7200)
        let lines = try r.store.transcript(m.id)
        #expect(lines.count == 1440)
        #expect(lines.map(\.id) == Array(1...1440))
        #expect(await r.session.state.lines.count == 200)
        // 340 MB of sound went by in between.
        print("resident memory after 30 and 120 minutes: \(memory) MB")
        #if os(Linux)
        #expect(memory.count == 2 && memory[1] - memory[0] < 100)
        #endif
    }
}

/// How much memory this process holds; nil where nobody measures it (on a Mac).
func residentMegabytes() -> Int? {
    let pages = (try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8))?.split(separator: " ")
    return pages.flatMap { Int($0[1]) }.map { $0 * 4096 / 1_000_000 }
}
