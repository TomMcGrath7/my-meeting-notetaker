import Foundation
import Testing
@testable import MeetingKit

let enginesFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("engines")

/// Collects what an engine says, so that a test can look at it while it runs.
final class Listener: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [LiveEvent] = []
    private var ended = false
    private var task: Task<Void, Never>?

    init(_ engine: any LiveTranscriber) {
        task = Task { [self] in
            for await e in engine.events { lock.withLock { all.append(e) } }
            lock.withLock { ended = true }
        }
    }

    var events: [LiveEvent] { lock.withLock { all } }
    /// True once `events` of the engine has ended.
    var isOver: Bool { lock.withLock { ended } }
    var finals: [String] { events.compactMap { if case .final(_, _, _, let text, _, _) = $0 { text } else { nil } } }
    func missed(_ channel: AudioChannel) -> [ClosedRange<Double>] {
        events.compactMap { if case .missed(channel, let a, let b, _) = $0 { a...b } else { nil } }
    }
    var reasons: Set<String> { Set(events.compactMap { if case .missed(_, _, _, let why) = $0 { why } else { nil } }) }
}

/// Real child processes throughout: `engines/fake_engine.py` with different ways to go wrong.
@Suite struct EngineProcessTests {
    private func engine(_ arguments: String..., language: String? = nil, limits: (inout EngineLimits) -> Void = { _ in }) -> EngineProcess {
        var l = EngineLimits()
        l.load = 60; l.finish = 60
        limits(&l)
        return EngineProcess(EngineCommand(program: "python3", arguments: [enginesFolder.appendingPathComponent("fake_engine.py").path] + arguments,
                                           language: language), limits: l)
    }

    private func isAlive(_ pid: Int32) -> Bool {
        #if os(Linux)
        // A killed child of a killed parent may stay in the list for a moment, but it does not run.
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8) else { return false }
        return !stat.contains(") Z ") && !stat.contains(") X ")
        #else
        return kill(pid, 0) == 0
        #endif
    }

    /// Speech from `a` to `b` in blocks of a tenth of a second, and then silence.
    private func speak(_ e: EngineProcess, _ channel: AudioChannel, _ a: Double, _ b: Double) async {
        for i in Int(a * 10)..<Int(b * 10) { await e.feed(block(channel, Double(i) / 10)) }
        await e.feed(block(channel, b, 0.1, value: 0))
    }

    /// After the end everything the engine said has been collected.
    private func finish(_ e: EngineProcess, _ heard: Listener) async throws {
        await e.finish()
        try await eventually("the end of the events") { heard.isOver }
    }

    @Test func bothSidesBecomeText() async throws {
        let e = engine(), heard = Listener(e)
        #expect(e.name == "python3")
        try await e.prepare()
        #expect(e.name == "fake engine")
        await speak(e, .me, 0, 1)
        await speak(e, .them, 0, 2)
        try await eventually("two lines") { heard.finals == ["1.0 seconds", "2.0 seconds"] }
        await e.feed(block(.me, 3, 0.5))
        try await finish(e, heard)
        // The line that was open came too, and then the events ended.
        #expect(heard.finals == ["1.0 seconds", "2.0 seconds", "0.5 seconds"])
        #expect(heard.reasons == [])
        guard case .final(.me, 0, 1, _, let words, nil) = heard.events.first(where: { if case .final = $0 { true } else { false } }) else { Issue.record("no line"); return }
        #expect(words == [Word("1.0 seconds", start: 0, end: 1)])
        #expect(heard.events.contains(.partial(channel: .me, start: 0, text: "listening")))
        #expect(await e.processID == nil)
        await e.finish()
        await #expect(throws: EngineProblem.self) { try await e.prepare() }
    }

    // MARK: starting

    @Test func aMissingProgramIsASentence() async throws {
        let e = EngineProcess(EngineCommand(program: "no-such-engine"))
        let heard = Listener(e)
        let error = await #expect(throws: EngineProblem.self) { try await e.prepare() }
        #expect(error?.description.contains("there is no program \"no-such-engine\"") == true)
        await e.feed(block(.me, 0, 1))
        try await finish(e, heard)
        #expect(heard.missed(.me) == [0...1])
    }

    @Test(arguments: [
        (["--error", "The model is not there: run setup."], "The model is not there: run setup."),
        (["--version", "2"], "speaks version 2 of the protocol"),
        (["--no-such-option"], "unrecognized arguments: --no-such-option"),
        (["--languages", "ja,ko"], "does not know the language \"nl\". It knows: ja, ko."),
    ])
    func anEngineThatCannotStartSaysWhy(arguments: [String], sentence: String) async throws {
        let e = EngineProcess(EngineCommand(program: "python3", arguments: [enginesFolder.appendingPathComponent("fake_engine.py").path] + arguments, language: "nl"))
        let error = await #expect(throws: EngineProblem.self) { try await e.prepare() }
        #expect(error?.description.contains(sentence) == true, "\(error?.description ?? "")")
        await e.finish()
    }

    @Test func aModelThatLoadsSlowlyMissesNothing() async throws {
        let e = engine("--load", "0.5"), heard = Listener(e)
        let ready = Task { try await e.prepare() }
        await speak(e, .me, 0, 3)
        #expect(heard.events == [])
        try await ready.value
        try await finish(e, heard)
        #expect(heard.finals == ["3.0 seconds"] && heard.reasons == [])
    }

    /// Sound that waits is counted, not the time from its first to its last: a hole in it does not make it more.
    @Test func whatWaitedForTheModelIsNotThrownAwayWhenItIsReady() async throws {
        let e = engine("--load", "0.5") { $0.behind = 5 }
        let heard = Listener(e)
        let ready = Task { try await e.prepare() }
        await speak(e, .me, 0, 3)
        await speak(e, .me, 20, 21)
        try await ready.value
        try await finish(e, heard)
        #expect(heard.finals == ["3.0 seconds", "1.0 seconds"] && heard.reasons == [])
    }

    @Test func whatIsTooMuchIsOneHolePerStretch() async throws {
        let e = engine("--no-hello") { $0.behind = 3; $0.finish = 0.3 }
        let heard = Listener(e), ready = Task { try await e.prepare() }
        try await eventually("a process") { await e.processID != nil }
        for start in [0.0, 1, 20, 21] { await e.feed(block(.them, start, 1)) }
        #expect(await e.waiting == 0)
        try await finish(e, heard)
        await #expect(throws: EngineProblem.self) { try await ready.value }
        #expect(heard.missed(.them) == [0...2, 20...22])
        #expect(heard.reasons == ["the speech engine was still loading"])
    }

    @Test func aModelThatNeverLoadsIsGivenUp() async throws {
        let e = engine("--no-hello") { $0.load = 0.5 }
        let ready = Task { try await e.prepare() }
        try await eventually("a process") { await e.processID != nil }
        let pid = await e.processID!
        let error = await #expect(throws: EngineProblem.self) { try await ready.value }
        #expect(error?.description.contains("was not ready after 1 seconds") == true)
        try await eventually("no process") { !isAlive(pid) }
        await e.finish()
    }

    /// The model takes a gigabyte: it must not go on loading for nobody.
    @Test func theCallEndsBeforeTheModelIsLoaded() async throws {
        let e = engine("--no-hello"), heard = Listener(e)
        let ready = Task { try await e.prepare() }
        try await eventually("a process") { await e.processID != nil }
        let pid = await e.processID!
        await e.feed(block(.them, 0, 2))
        let began = Date()
        try await finish(e, heard)
        // Its limits are a minute, for loading and for finishing.
        #expect(Date().timeIntervalSince(began) < 30)
        #expect(!isAlive(pid))
        await #expect(throws: EngineProblem.self) { try await ready.value }
        #expect(heard.missed(.them) == [0...2])
        #expect(heard.reasons == ["the speech engine was not ready when the call ended"])
    }

    /// The same moment after a crash is different: there is sound that only the new process can turn into text.
    @Test func aCallThatEndsWhileTheEngineComesBackKeepsItsLastWords() async throws {
        let t = try TempFolder()
        let e = engine("--load", "0.5", "--crash-after", "3", "--crash-once", t.file("crashed").path), heard = Listener(e)
        try await e.prepare()
        for i in 0..<3 { await e.feed(block(.me, Double(i) / 10)) }
        try await eventually("the hole") { !heard.reasons.isEmpty }
        await speak(e, .me, 2, 4)
        try await finish(e, heard)
        #expect(heard.finals == ["2.0 seconds"])
        #expect(heard.missed(.me).count == 1)
    }

    // MARK: trouble on the way

    @Test func aCrashCostsTheOpenLineAndNoMore() async throws {
        let t = try TempFolder()
        let e = engine("--crash-after", "15", "--crash-once", t.file("crashed").path), heard = Listener(e)
        try await e.prepare()
        await speak(e, .me, 0, 0.9)
        try await eventually("the first line") { heard.finals.count == 1 }
        for i in 10..<15 { await e.feed(block(.me, Double(i) / 10)) }
        try await eventually("the hole") { !heard.reasons.isEmpty }
        // The next process goes on.
        await speak(e, .me, 2, 4)
        try await finish(e, heard)
        #expect(heard.finals == ["0.9 seconds", "2.0 seconds"])
        #expect(heard.missed(.me).count == 1)
        #expect(abs(heard.missed(.me)[0].lowerBound - 1) < 0.01 && abs(heard.missed(.me)[0].upperBound - 1.5) < 0.01)
        #expect(heard.reasons == ["the speech engine stopped: it ended with code 3, its last words were \"out of memory in layer 7\""])
    }

    @Test func anEngineThatKeepsCrashingIsGivenUpAndEverySecondIsAccountedFor() async throws {
        let e = engine("--crash-after", "3") { $0.restarts = 2 }
        let heard = Listener(e)
        try await e.prepare()
        for i in 0..<100 { await e.feed(block(.me, Double(i) / 10)) }
        try await eventually("the end of patience") { heard.reasons.contains { $0.contains("stopped 3 times") } }
        await e.feed(block(.me, 10, 1))
        try await finish(e, heard)
        let holes = heard.missed(.me)
        #expect(holes.first?.lowerBound == 0 && holes.last?.upperBound == 11)
        #expect(zip(holes, holes.dropFirst()).allSatisfy { abs($0.upperBound - $1.lowerBound) < 0.001 })
        #expect(heard.finals == [])
        #expect(await e.failure?.contains("stopped 3 times") == true)
    }

    @Test func anEngineThatIsKilledFromOutsideComesBack() async throws {
        let e = engine(), heard = Listener(e)
        try await e.prepare()
        await speak(e, .me, 0, 1)
        try await eventually("a line") { heard.finals.count == 1 }
        let pid = await e.processID!
        kill(pid, SIGKILL)
        try await eventually("another process") { let now = await e.processID; return now != nil && now != pid }
        await speak(e, .me, 5, 6)
        try await finish(e, heard)
        #expect(heard.finals == ["1.0 seconds", "1.0 seconds"])
        // It had heard everything: no hole is made up.
        #expect(heard.reasons == [])
        #expect(await e.failure == nil)
    }

    @Test func anEngineThatStopsListeningIsStartedAgain() async throws {
        let e = engine("--hang-after", "20") { $0.stall = 0.4; $0.restarts = 1; $0.behind = 1000 }
        let heard = Listener(e)
        try await e.prepare()
        // More than fits into a pipe, so that writing gets stuck.
        for i in 0..<200 { await e.feed(block(.me, Double(i) / 2, 0.5)) }
        try await eventually("the end of patience") { heard.reasons.contains { $0.contains("stopped 2 times") && $0.contains("it stopped listening") } }
        try await finish(e, heard)
        let holes = heard.missed(.me)
        #expect(holes.first?.lowerBound == 0 && holes.last?.upperBound == 100)
    }

    @Test func feedNeverWaitsAndWhatIsTooMuchIsOneHole() async throws {
        let e = engine("--slow", "0.05") { $0.behind = 10; $0.stall = 1000; $0.finish = 0.2 }
        let heard = Listener(e)
        try await e.prepare()
        let began = Date()
        for i in 0..<300 { await e.feed(block(i % 2 == 0 ? .me : .them, Double(i / 2) * 0.2, 0.2)) }
        // The engine needs 15 seconds for this.
        #expect(Date().timeIntervalSince(began) < 5)
        try await eventually("a hole") { heard.reasons == ["the speech engine could not keep up"] }
        #expect(heard.missed(.me).allSatisfy { $0.upperBound - $0.lowerBound > 9 })
        try await finish(e, heard)
        // Whatever the machine's speed: text and holes together are the whole 30 seconds.
        for channel in [AudioChannel.me, .them] {
            var covered = heard.missed(channel)
            for case .final(channel, let a, let b, _, _, _) in heard.events { covered.append(a...b) }
            covered.sort { $0.lowerBound < $1.lowerBound }
            #expect(covered.first?.lowerBound == 0 && abs((covered.last?.upperBound ?? 0) - 30) < 0.01)
            #expect(zip(covered, covered.dropFirst()).allSatisfy { abs($0.upperBound - $1.lowerBound) < 0.01 })
        }
    }

    @Test func rubbishAndNoiseAreSurvived() async throws {
        let e = engine("--rubbish", "2000", "--stderr", "200000"), heard = Listener(e)
        try await e.prepare()
        await speak(e, .me, 0, 2)
        try await eventually("the line", within: 120) { heard.finals == ["2.0 seconds"] }
        #expect(await e.rubbish > 30_000)
        try await finish(e, heard)
        #expect(heard.reasons == [])
    }

    // MARK: the end

    @Test func anEngineThatIgnoresTheEndIsEndedWithAllItsHelpers() async throws {
        let t = try TempFolder(), file = t.file("helper")
        let e = engine("--ignore-finish", "--helper", file.path) { $0.finish = 0.3 }
        let heard = Listener(e)
        try await e.prepare()
        let pid = await e.processID!, helper = Int32(try String(contentsOf: file, encoding: .utf8))!
        #expect(isAlive(pid) && isAlive(helper))
        // Foundation does this, on a Mac and on Linux. Without it the helpers could not be found.
        #expect(getpgid(pid) == pid && getpgid(helper) == pid)
        await e.feed(block(.me, 0, 1))
        try await finish(e, heard)
        try await eventually("nobody left") { !isAlive(pid) && !isAlive(helper) }
        #expect(heard.missed(.me) == [0...1])
        #expect(heard.reasons == ["the speech engine stopped: it did not finish in time"])
    }

    /// It was ready long ago: what it did not take is not blamed on the loading.
    @Test func anEngineThatHangsAtTheEndIsToldAsThat() async throws {
        let e = engine("--hang-after", "20") { $0.stall = 1000; $0.finish = 0.3; $0.behind = 1000 }
        let heard = Listener(e)
        try await e.prepare()
        // More than fits into a pipe, so that most of it still waits here.
        for i in 0..<200 { await e.feed(block(.me, Double(i) / 2, 0.5)) }
        try await finish(e, heard)
        #expect(heard.missed(.me).last?.upperBound == 100)
        #expect(heard.reasons == ["the speech engine stopped: it did not finish in time"])
    }

    @Test func anEngineThatIsForgottenIsEnded() async throws {
        var e: EngineProcess? = engine()
        try await e!.prepare()
        let pid = await e!.processID!
        e = nil
        try await eventually("no process") { !isAlive(pid) }
    }

    /// No window may show an engine at work that was given up long ago.
    @Test func aRecordingSaysThatItsEngineIsGone() async throws {
        let temp = TempStore(), source = ScriptedSource(), e = engine("--crash-after", "3") { $0.restarts = 1 }
        let session = RecordingSession(store: temp.store, source: source, transcriber: e, time: ManualClock().time)
        let m = try await session.start()
        for s in 0..<20 { source.send(block(.me, Double(s), 1)) }
        try await eventually("the end of patience") { await e.failure != nil }
        source.send(block(.me, 20, 1))
        try await eventually("a window that says so") {
            if case .failed(let why) = await session.state.live { why.contains("stopped 2 times") } else { false }
        }
        source.send(block(.me, 21, 1))
        let done = try #require(await session.stop())
        #expect(done.problems.contains { $0.contains("There is no live transcript from") && $0.contains("stopped 2 times") })
        #expect(try WAVReader(temp.store.files(m.id).audio(.me)).seconds == 22)
        // And every second is accounted for.
        let holes = try temp.store.transcript(m.id)
        #expect(holes.allSatisfy { $0.missing != nil } && holes.first?.start == 0 && holes.last?.end == 22)
        #expect(zip(holes, holes.dropFirst()).allSatisfy { abs($0.end - $1.start) < 0.01 })
    }

    /// The whole way: a real recording with a real engine process that dies in the middle.
    @Test func aRecordingSurvivesTheDeathOfItsEngine() async throws {
        let temp = TempStore(), source = ScriptedSource(), t = try TempFolder()
        let e = engine("--crash-after", "12", "--crash-once", t.file("crashed").path)
        let session = RecordingSession(store: temp.store, source: source, transcriber: e, time: ManualClock().time)
        let m = try await session.start()
        for s in 0..<40 {
            source.send(block(.me, Double(s), 1, value: s % 10 < 5 ? 1000 : 0))
            source.send(block(.them, Double(s), 1, value: s % 10 < 5 ? 0 : 1000))
        }
        try await eventually("the sound") { await session.state.elapsed >= 40 }
        // A stop does not wait for an engine that has not started yet.
        try await eventually("an engine") { await session.state.live == .listening }
        let done = try #require(await session.stop())
        #expect(try WAVReader(temp.store.files(m.id).audio(.me)).seconds == 40)
        let lines = try temp.store.transcript(m.id)
        #expect(lines.contains { $0.missing?.contains("out of memory") == true })
        #expect(lines.filter { $0.missing == nil }.map(\.text).filter { $0 == "5.0 seconds" }.count >= 6)
        #expect(done.madeBy["live"] == "fake engine")
        #expect(done.problems.contains { $0.contains("has holes") })
    }
}
