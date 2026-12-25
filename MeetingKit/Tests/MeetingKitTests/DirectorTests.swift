import Foundation
import Testing
@testable import MeetingKit
#if canImport(Glibc)
import Glibc
#endif

/// The director with a scripted Mac around it. What is on the disk afterwards is what counts.
@Suite struct DirectorTests {
    /// Summaries come from this server.
    private func with(_ server: FakeServer) -> (inout MeetingSettings) -> Void {
        return { $0.summaryModel = "small:4b"; $0.summaryServer = server.address }
    }

    private struct Careful: FinalTranscriber {
        let name = "careful"
        var lines: [TranscriptLine]
        func transcribe(files: [AudioChannel: URL], people: [Person], progress: @Sendable (Double?, String) -> Void) async throws -> FinalTranscript {
            #expect(files.keys.contains(.me) && files.keys.contains(.them) && files.keys.count == 2)
            return FinalTranscript(lines: lines, problems: ["One word was hard to hear."])
        }
    }

    // MARK: a call

    @Test func aCallIsAskedAboutRecordedAndSummarised() async throws {
        let server = Writer.server(), s = try Stage(settings: with(server))
        await s.director.start()
        #expect(await s.director.state.phase == .idle)

        try await s.mic.use(Stage.zoom)
        await s.pass(2)
        #expect(await s.question == nil)
        await s.pass(2)
        let asked = try #require(await s.question)
        #expect(asked.context.app == "Zoom" && s.sources.all.isEmpty)
        #expect(await s.director.answer(asked.id, .yes))
        let id = try await s.recording()
        // A second click changes nothing.
        #expect(await !s.director.answer(asked.id, .notNow))

        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<30)
        try await eventually("two lines in the window") { await s.running?.lines.count == 2 }
        #expect(await s.running?.title == "Zoom call")
        try await s.hangUp(id)
        try await s.summarised(id)

        let meeting = try s.store.load(id)
        #expect(meeting.title == "Zoom call" && meeting.app == "Zoom" && meeting.problems == [])
        #expect(meeting.madeBy["summary"] == "ollama small:4b" && meeting.madeBy["live"] == "scripted engine")
        #expect(try s.store.text(at: s.store.files(id).summary)?.contains("send the signed offer to the landlord") == true)
        #expect(try WAVReader(s.store.files(id).audio(.them)).seconds == 30)
        #expect(await s.director.state == DirectorState())
        #expect(s.sources.all.count == 1 && s.sources.all[0].stops >= 1)
        await s.director.quit()
    }

    @Test func notNowIsForThisCallOnly() async throws {
        let s = try Stage()
        await s.director.start()
        try await s.mic.use(Stage.zoom)
        await s.pass(4)
        try await s.answer(.notNow)
        await s.pass(600)
        #expect(await s.director.state.phase == .idle)
        try await s.mic.use()
        await s.pass(60)
        try await s.mic.use(Stage.zoom)
        await s.pass(4)
        #expect(await s.question != nil)
        #expect(s.sources.all.isEmpty)
        #expect(try s.store.ids().isEmpty)
        await s.director.quit()
    }

    @Test func neverForThisAppIsInTheSettingsAtOnce() async throws {
        let s = try Stage(settings: { $0.owner = "Kim" })
        await s.director.start()
        try await s.mic.use(Stage.zoom)
        await s.pass(4)
        try await s.answer(.neverForApp)
        let saved = s.file.load()
        #expect(saved.problem == nil && saved.settings.apps == [Stage.zoom: .never] && saved.settings.owner == "Kim")
        try await s.mic.use()
        await s.pass(60)
        try await s.mic.use(Stage.zoom)
        await s.pass(60)
        #expect(await s.director.state.phase == .idle)
        await s.director.quit()
    }

    @Test func anAppThatIsAlwaysRecordedNeedsNoAnswer() async throws {
        let s = try Stage(settings: { $0.apps = [Stage.zoom: .always] })
        await s.director.start()
        try await s.mic.use(Stage.zoom)
        await s.pass(4)
        let id = try await s.recording()
        try await s.play(0..<3)
        try await s.hangUp(id)
        #expect(try s.store.load(id).end == s.store.load(id).start + 3)
        await s.director.quit()
    }

    @Test func aYesThatComesTooLateRecordsNothing() async throws {
        let s = try Stage()
        await s.director.start()
        try await s.mic.use(Stage.zoom)
        await s.pass(4)
        let asked = try #require(await s.question)
        try await s.mic.use()
        await s.pass(10)
        #expect(await s.director.state.phase == .idle)
        #expect(await !s.director.answer(asked.id, .yes))
        await s.pass(10)
        #expect(await s.director.state.phase == .idle)
        #expect(s.sources.all.isEmpty)
        await s.director.quit()
    }

    /// The first engine hangs over its last words. The beginning of the next call must not wait for that.
    @Test func twoCallsBackToBackAreTwoMeetings() async throws {
        let server = Writer.server(), s = try Stage(settings: with(server), engineLimit: 30)
        await s.director.start()
        let first = try await s.call()
        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<30)
        s.engines.all[0].hangsInFinish = true
        try await s.mic.use()
        await s.pass(7)
        try await eventually("the first sound is over") { s.sources.all[0].stops >= 1 }

        let second = try await s.call(Stage.teams)
        #expect(first != second)
        #expect(try s.store.load(first).state == .recording)
        try await s.play(0..<5)
        s.talk("bicycle")
        try await s.play(5..<12)
        try await s.hangUp(second)
        await s.pass(31)
        try await s.summarised(first)
        try await s.summarised(second)

        let (one, two) = (try s.store.load(first), try s.store.load(second))
        #expect(one.title == "Zoom call" && two.title == "Microsoft Teams call")
        #expect(try WAVReader(s.store.files(first).audio(.me)).seconds == 30)
        #expect(try WAVReader(s.store.files(second).audio(.me)).seconds == 12)
        #expect(two.problems == [])
        #expect(try s.store.transcript(second).contains { $0.text.contains("bicycle") })
        #expect(try s.store.transcript(first).allSatisfy { !$0.text.contains("bicycle") })
        await s.director.quit()
    }

    @Test func aMeetingInARoomIsStartedAndEndedByHand() async throws {
        let s = try Stage()
        await s.director.start()
        await s.director.startRecording()
        let id = try await s.recording()
        try await s.play(0..<4)
        await s.director.startRecording()
        #expect(s.sources.all.count == 1)
        await s.director.stopRecording()
        try await s.recorded(id)
        try await s.isDone()
        let meeting = try s.store.load(id)
        #expect(meeting.title == "Meeting" && meeting.app == nil && meeting.end == meeting.start + 4)
        await s.director.quit()
    }

    /// What was begun by hand is only asked about when the app lets go, and goes on after a no.
    @Test func theQuestionAtTheEndCountsDown() async throws {
        let s = try Stage()
        await s.director.start()
        try await s.mic.use(Stage.zoom)
        await s.pass(2)
        await s.director.startRecording()
        let id = try await s.recording()
        try await s.play(0..<5)

        func stopQuestion() async throws -> (id: CallWatcher.QuestionID, until: Date?) {
            guard case .stopQuestion(let asked, let until, _) = await s.director.state.phase else { throw Broken() }
            #expect(asked.cause == .microphoneFree)
            return (asked.id, until)
        }
        try await s.mic.use()
        await s.pass(7)
        let first = try await stopQuestion()
        let until = try #require(first.until)
        #expect(until > s.clock.time.now())
        #expect(await s.director.answerStop(first.id, stop: false))
        #expect(await !s.director.answerStop(first.id, stop: true))
        await s.pass(120)
        #expect(await s.running?.meeting == id)

        try await s.mic.use(Stage.zoom)
        await s.pass(4)
        try await s.mic.use()
        await s.pass(7)
        _ = try await stopQuestion()
        // Nobody answers.
        await s.pass(31)
        try await s.recorded(id)
        try await s.isDone()
        await s.director.quit()
    }

    @Test func aMeetingInTheCalendarGivesTitleAndGuests() async throws {
        let s = try Stage()
        let start = christmasEve + 600
        let event = CalendarEvent(id: "e1", title: "Office move", start: start, end: start + 1800, guests: [Person(name: "Anna Example", email: "anna@example.com")],
                                  joinLink: URL(string: "https://us02web.zoom.us/j/81234567890"))
        s.calendar.put([event])
        await s.director.start()
        try await s.pass(until: "the calendar asks", atMost: 700) { await s.question != nil }
        let asked = try #require(await s.question)
        #expect(asked.context.event == event && asked.context.app == nil)
        #expect(s.clock.time.now() >= start - 60)
        #expect(await s.director.answer(asked.id, .yes))
        let id = try await s.recording()
        #expect(id.rawValue.hasSuffix("Office move"))
        #expect(try s.store.load(id).app == nil)

        // The app joins the recording that already runs.
        try await s.mic.use(Stage.zoom)
        await s.pass(5)
        let meeting = try s.store.load(id)
        #expect(meeting.app == "Zoom" && meeting.title == "Office move" && meeting.people == event.guests && meeting.calendarEventID == "e1")
        try await s.play(0..<3)
        await s.director.stopRecording()
        try await s.recorded(id)
        await s.director.quit()
    }

    @Test func aCalendarThatCannotBeReadIsToldUntilItCan() async throws {
        let s = try Stage()
        s.calendar.put([], problem: Broken())
        await s.director.start()
        try await eventually("the sentence") { await s.director.state.troubles == ["the sound card caught fire"] }
        s.calendar.put([])
        try await s.pass(until: "it is put right", atMost: 700) { await s.director.state.troubles.isEmpty }
        await s.director.quit()
    }

    // MARK: accidents

    @Test func anEngineThatDiesCostsNoSound() async throws {
        let s = try Stage()
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<5)
        try await eventually("it listens") { await s.running?.live == .listening }
        s.talk()
        s.engines.all[0].say.finish()
        try await eventually("the window says so") { if case .failed? = await s.running?.live { true } else { false } }
        try await s.play(5..<60)
        try await s.hangUp(id)
        try await s.isDone()
        let meeting = try s.store.load(id)
        #expect(meeting.problems.contains { $0.hasPrefix("There is no live transcript from") })
        #expect(try WAVReader(s.store.files(id).audio(.me)).seconds == 60)
        #expect(try s.store.transcript(id).filter { $0.missing == nil }.count == 2)
        await s.director.quit()
    }

    @Test func aRecordingThatCannotBeginIsToldAndNotTriedAgainByItself() async throws {
        let s = try Stage(source: { source, number in if number == 0 { source.startError = Broken() } })
        await s.director.start()
        try await s.mic.use(Stage.zoom)
        await s.pass(4)
        try await s.answer(.yes)
        try await eventually("the sentence") { await s.director.state.troubles == ["The recording could not start: the sound card caught fire"] }
        await s.pass(60)
        #expect(await s.director.state.phase == .idle)
        #expect(try s.store.ids().isEmpty)
        // The owner can try again, and then it is put right.
        await s.director.startRecording()
        let id = try await s.recording()
        #expect(await s.director.state.troubles.isEmpty)
        try await s.play(0..<2)
        await s.director.stopRecording()
        try await s.recorded(id)
        await s.director.quit()
    }

    /// macOS may never answer about the microphone. That costs this recording and nothing else.
    @Test func aStartThatNeverReturnsHoldsUpNothing() async throws {
        let never = ManualClock()
        let s = try Stage(source: { source, number in if number == 0 { source.startGate = (never, 1) } })
        await s.director.start()
        await s.director.startRecording()
        try await eventually("it waits for the microphone") { s.sources.all.first?.starts == 1 }
        await s.director.stopRecording()
        try await eventually("it is given up") {
            s.clock.advance(1e5)
            return await s.director.state.phase == .idle
        }
        await s.director.startRecording()
        let id = try await s.recording()
        try await s.play(0..<2)
        // macOS answers after all. Nothing comes of it.
        let late = s.sources.all[0], stops = late.stops
        never.advance(10)
        try await eventually("the late sound is stopped") { late.stops > stops }
        await s.director.quit()
        #expect(try s.store.ids() == [id] && s.store.load(id).state == .recorded)
    }

    /// The next recording stops the sound of the one before it, whichever of the two comes first.
    @Test func aRecordingThatIsOverBeforeItBeganIsNoTrouble() async throws {
        let s = try Stage(source: { source, number in source.waitsForStop = number == 0 })
        await s.director.start()
        await s.director.startRecording()
        try await eventually("it waits for the microphone") { s.sources.all.first?.starts == 1 }
        await s.director.stopRecording()
        await s.director.startRecording()
        let id = try await s.recording()
        try await s.play(0..<2)
        await s.director.quit()
        #expect(await s.director.state.troubles == [])
        #expect(try s.store.ids() == [id])
    }

    #if os(Linux)
    @Test func aFullDiskEndsTheRecordingAndKeepsWhatIsThere() async throws {
        let s = try Stage()
        await s.director.start()
        let id = try await s.call(), sound = try s.store.files(id).audio(.them).path
        try await s.play(0..<7)
        // From now on the open file is /dev/full, and the system itself refuses every write.
        let full = open("/dev/full", O_WRONLY)
        for fd in try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").compactMap(Int32.init) {
            if let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(fd)"), path == sound { dup2(full, fd) }
        }
        close(full)
        let source = s.sources.all[0]
        source.send(block(.me, 7, 1)); source.send(block(.them, 7, 1))
        try await s.recorded(id)
        try await s.isDone()
        #expect(await s.director.state.troubles.contains { $0.contains("No space left on device") })
        #expect(try s.store.load(id).problems.contains { $0.contains("No space left on device") })
        #expect(try WAVReader(s.store.files(id).audio(.them)).seconds == 7)
        // The call goes on. It would only break off again, so nobody is asked.
        await s.pass(60)
        #expect(await s.director.state.phase == .idle)
        await s.director.quit()
    }
    #endif

    @Test func withoutOllamaTheMeetingWaitsForAnotherTry() async throws {
        let s = try Stage(settings: { $0.summaryModel = "small:4b" })
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<20)
        try await s.hangUp(id)
        try await eventually("the sentence") { await s.director.state.troubles.contains { $0.contains(AfterCall.noSummary) } }
        #expect(try s.store.load(id).problems.count == 1 && s.store.load(id).problems[0].hasPrefix(AfterCall.noSummary))
        #expect(try s.store.transcript(id).count == 2)

        // Ollama is there now.
        let server = Writer.server()
        let address = server.address
        await s.director.change { $0.summaryServer = address }
        await s.director.summarise(id)
        try await s.summarised(id)
        #expect(try s.store.load(id).problems == [])
        #expect(await s.director.state.troubles == [])
        await s.director.quit()
    }

    @Test func withoutAChosenModelTheSentenceNamesThoseThatAreThere() async throws {
        let server = Writer.server(), address = server.address
        let s = try Stage(settings: { $0.summaryServer = address })
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<3)
        try await s.hangUp(id)
        try await eventually("the sentence") { !(try s.store.load(id).problems.isEmpty) }
        let problem = try #require(try s.store.load(id).problems.first)
        #expect(problem.contains("summaryModel") && problem.contains("small:4b") && !problem.contains("big:cloud"))
        #expect(Writer.count(server) == 0)
        await s.director.quit()
    }

    @Test func aSummaryMakesWayForACallAndIsMadeAfterIt() async throws {
        // The first time it is asked it never answers.
        let server = FakeOllama.server { request, n in n == 0 ? [.hang] : FakeOllama.stream(.init(text: Writer.answer), to: request) }
        let s = try Stage(settings: with(server))
        await s.director.start()
        let first = try await s.call()
        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<20)
        try await s.hangUp(first)
        try await eventually("the model is at work") { Writer.count(server) == 1 }
        #expect(await s.director.state.work?.meeting == first)

        let second = try await s.call(Stage.teams)
        try await eventually("it was broken off") { server.abandoned == 1 }
        try await eventually("no work") { await s.director.state.work == nil }
        #expect(try s.store.load(first).problems == [] && s.store.load(first).madeBy["summary"] == nil)
        try await s.play(0..<5)
        s.talk("bicycle")
        try await s.play(5..<20)
        try await s.hangUp(second)
        try await s.summarised(first)
        try await s.summarised(second)
        let asked = server.requests.filter { $0.path == "/api/chat" }.map { FakeOllama.prompt($0).contains("bicycle") }
        #expect(asked == [false, false, true])
        await s.director.quit()
    }

    @Test func aSummaryThatIsAskedForTooEarlyIsMadeOnce() async throws {
        let server = Writer.server(), s = try Stage(settings: with(server), engineLimit: 30)
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<20)
        s.engines.all[0].hangsInFinish = true
        try await s.mic.use()
        await s.pass(7)
        try await eventually("the sound is over") { s.sources.all[0].stops >= 1 }
        #expect(try s.store.load(id).state == .recording)
        await s.director.summarise(id)
        try await eventually("it is closed") {
            await s.pass(1)
            return try s.store.load(id).state != .recording
        }
        try await s.summarised(id)
        #expect(Writer.count(server) == 1)
        await s.director.quit()
    }

    @Test func aFailureStaysInTheWindowWhenTheNextMeetingGoesWell() async throws {
        let server = FakeOllama.server { request, n in n == 0 ? FakeServer.reply("{}", status: 500) : FakeOllama.stream(.init(text: Writer.answer), to: request) }
        let s = try Stage(settings: with(server))
        await s.director.start()
        let bad = try await s.call()
        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<20)
        try await s.hangUp(bad)
        try await eventually("the sentence") { await s.director.state.troubles.contains { $0.hasPrefix("\(bad): ") } }

        let good = try await s.call(Stage.teams)
        try await s.play(0..<5)
        s.talk("bicycle")
        try await s.play(5..<20)
        try await s.hangUp(good)
        try await s.summarised(good)
        #expect(await s.director.state.troubles.contains { $0.hasPrefix("\(bad): ") })
        await s.director.summarise(bad)
        try await s.summarised(bad)
        #expect(await s.director.state.troubles == [])
        await s.director.quit()
    }

    @Test func aMeetingThatWasDeletedWhileItWaitedIsLeftOut() async throws {
        let server = Writer.server(), t = TempStore()
        var settings = MeetingSettings()
        with(server)(&settings)
        let id = try t.store.create(title: "Gone", start: christmasEve).id
        try FileManager.default.removeItem(at: t.store.files(id).folder)
        #expect(try await AfterCall(store: t.store, settings: settings).run(id) == [])
        #expect(server.requests.isEmpty)
    }

    // MARK: the end, and the next start

    @Test func quittingDuringARecordingClosesItAndTheNextStartMakesTheSummary() async throws {
        let server = Writer.server(), s = try Stage(settings: with(server))
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<20)
        await s.director.quit()
        var last = DirectorState()
        for await state in s.director.states { last = state }
        #expect(last.phase == .idle)
        let meeting = try s.store.load(id)
        #expect(meeting.state == .recorded && meeting.end == meeting.start + 20 && meeting.problems == [])
        #expect(try s.store.transcript(id).count == 2 && Writer.count(server) == 0)
        // Nothing happens after the end.
        await s.director.startRecording()
        #expect(s.sources.all.count == 1)

        let next = try Stage(after: s)
        await next.director.start()
        try await next.summarised(id)
        await next.director.quit()
    }

    @Test func theNextStartRepairsWhatDiedAndLooksForWhatWasLeft() async throws {
        let server = Writer.server(), s = try Stage(settings: with(server)), store = s.store
        func add(_ title: String, daysAgo: Double, _ change: (inout Meeting) -> Void = { $0.state = .recorded }) throws -> MeetingID {
            let start = christmasEve - daysAgo * 86_400
            let id = try store.create(title: title, start: start).id
            try store.update(id) { $0.end = start + 60; change(&$0) }
            return id
        }
        let left = try add("Left", daysAgo: 0.5), old = try add("Old", daysAgo: 3)
        let failed = try add("Failed", daysAgo: 0.5) { $0.state = .recorded; $0.problems = ["\(AfterCall.noSummary) Ollama was not there."] }
        let died = try add("Died", daysAgo: 0.1) { $0.state = .recording; $0.end = nil }
        let sound = try WAVWriter(store.files(died).audio(.me))
        try sound.append([Int16](repeating: 1000, count: 5 * rate))
        sound.abandon()

        await s.director.start()
        try await s.summarised(left)
        try await s.summarised(died)
        #expect(try store.load(died).problems.contains(Recovery.sentence) && store.load(died).end == store.load(died).start + 5)
        #expect(try store.load(old).madeBy["summary"] == nil && store.load(failed).madeBy["summary"] == nil)
        // Nothing was said in any of them, and no model is asked about that.
        #expect(Writer.count(server) == 0)
        await s.director.quit()
    }

    @Test func sleepEndsTheRecordingAndWakingAsksAnew() async throws {
        let s = try Stage()
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<5)
        await s.director.willSleep()
        try await s.recorded(id)
        s.clock.advance(3600)
        await s.director.didWake()
        #expect(await s.question == nil)
        await s.pass(4)
        #expect(await s.question?.context.app == "Zoom")
        #expect(try s.store.load(id).end == s.store.load(id).start + 5)
        await s.director.quit()
    }

    // MARK: settings

    @Test func settingsThatChangeDuringACallCountFromThenOn() async throws {
        let server = Writer.server(), address = server.address, s = try Stage()
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<5)
        s.talk()
        // By hand, in an editor, with a key nobody knows.
        try Data(#"{"owner": "Kim", "colour": "green"}"#.utf8).write(to: s.file.url)
        await s.director.change { $0.apps[Stage.teams] = .never; $0.summaryModel = "small:4b"; $0.summaryServer = address }
        #expect(await s.running?.meeting == id)
        #expect(await s.director.settings.owner == "Kim")
        #expect(try String(contentsOf: s.file.url, encoding: .utf8).contains("green"))
        try await s.play(5..<20)
        try await s.hangUp(id)
        try await s.summarised(id)
        try await s.mic.use(Stage.teams)
        await s.pass(60)
        #expect(await s.director.state.phase == .idle)
        await s.director.quit()
    }

    @Test func damagedSettingsAreToldAndNotLost() async throws {
        let first = try Stage()
        try Data("{ owner: Kim".utf8).write(to: first.file.url)
        let director = Director(settings: first.file, parts: .init(microphone: first.mic, sound: { ScriptedSource() }), time: first.clock.time)
        await director.start()
        #expect(await director.state.troubles.contains { $0.contains("cannot be read") })
        #expect(try String(contentsOf: first.file.url, encoding: .utf8) == "{ owner: Kim")
        await director.change { $0.owner = "Robin" }
        #expect(await director.state.troubles.contains { $0.contains("settings.damaged.json") })
        #expect(try String(contentsOf: first.folder.file("settings.damaged.json"), encoding: .utf8) == "{ owner: Kim")
        await director.quit()
    }

    // MARK: the careful transcript

    @Test func theCarefulTranscriptTakesThePlaceOfTheLiveOne() async throws {
        let lines = [line(1, "Kim", 1, "Good morning, the careful one heard every single word of this.", channel: .me)]
        let s = try Stage(settings: { $0.finalPass = true }, transcriber: Careful(lines: lines))
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<20)
        try await s.hangUp(id)
        try await eventually("both steps") { try s.store.load(id).problems.contains { $0.hasPrefix(AfterCall.noSummary) } }
        let meeting = try s.store.load(id)
        #expect(meeting.madeBy["transcript"] == "careful" && meeting.state == .transcribed)
        #expect(meeting.problems.contains("One word was hard to hear."))
        #expect(try s.store.transcript(id).map(\.text) == lines.map(\.text))
        await s.director.quit()
    }

    @Test func anEmptyCarefulTranscriptLeavesTheLiveOne() async throws {
        let server = Writer.server(), choose = with(server)
        let s = try Stage(settings: { choose(&$0); $0.finalPass = true }, transcriber: Careful(lines: []))
        await s.director.start()
        let id = try await s.call()
        try await s.play(0..<5)
        s.talk()
        try await s.play(5..<20)
        try await s.hangUp(id)
        try await s.summarised(id)
        let meeting = try s.store.load(id)
        #expect(meeting.madeBy["transcript"] == nil && meeting.problems.count == 1)
        #expect(meeting.problems[0].hasPrefix(AfterCall.noTranscript) && meeting.problems[0].contains("empty"))
        #expect(try s.store.transcript(id).count == 2)
        await s.director.quit()
    }
}
