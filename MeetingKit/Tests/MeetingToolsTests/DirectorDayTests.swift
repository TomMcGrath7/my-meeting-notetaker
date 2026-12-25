import Foundation
import Testing
@testable import MeetingKit
@testable import MeetingTools

/// What the shared helpers count their time from.
let christmasEve = afternoon

/// The path of the fake engine beside the package.
let fakeEngine = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("engines/fake_engine.py").path

/// One afternoon from the first look into the calendar to the question of an agent: only the Mac's devices are
/// pretended. The calendar is a file, the engine a program of its own, Ollama a server, the meetings are folders.
@Suite struct DirectorDayTests {
    private static let calendar = ["BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT", "UID:move@example.com", "SUMMARY:Office move",
                                   "DTSTART:20261224T131000Z", "DTEND:20261224T134000Z", "LOCATION:https://us02web.zoom.us/j/81234567890",
                                   "ATTENDEE;CN=Anna Example;PARTSTAT=ACCEPTED:mailto:anna@example.com", "END:VEVENT",
                                   "BEGIN:VEVENT", "UID:lunch@example.com", "SUMMARY:Lunch", "DTSTART:20261224T130500Z", "DTEND:20261224T131000Z", "END:VEVENT",
                                   "END:VCALENDAR", ""].joined(separator: "\r\n")

    private static let answer = """
        ABOUT
        Anna and the owner planned the move, and the landlord wants a deposit.
        DECISIONS
        - Pay the deposit [2]
        ACTIONS
        QUESTIONS
        """

    @Test func anAfternoonFromTheCalendarToTheSearch() async throws {
        let extra = try TempFolder(), file = extra.file("calendar.ics")
        try Data(Self.calendar.utf8).write(to: file)
        let ollama = FakeOllama.server { request, _ in FakeOllama.stream(.init(text: Self.answer), to: request) }
        let address = ollama.address
        let s = try Stage(settings: {
            $0.owner = "Kim"
            $0.engine = ["python3", fakeEngine]
            $0.summaryModel = "small:4b"
            $0.summaryServer = address
        }, liveEngine: {
            // Minutes of sound come within a moment here, so the engine may be as far behind as it likes.
            var limits = EngineLimits()
            limits.behind = 1e5
            guard let command = $0.engineCommand else { return nil }
            return EngineProcess(command, limits: limits)
        }, calendar: ICSCalendar(files: [file], timeZone: vienna))
        await s.director.start()

        // 14:09. Lunch was at 14:05, and nobody asked about that.
        try await s.pass(until: "the calendar asks", atMost: 700) { await s.question != nil }
        let asked = try #require(await s.question)
        #expect(asked.context.suggestedTitle == "Office move" && s.clock.time.now() >= afternoon + 540)
        try await s.answer(.yes)
        let id = try await s.recording()
        #expect(id.rawValue.hasSuffix("Office move"))
        try await eventually("the engine listens") { await s.running?.live == .listening }

        // 14:10. Zoom takes the microphone. Both sides speak in turns: two seconds here, three there.
        try await s.mic.use(Stage.zoom)
        let source = try #require(s.sources.all.last), turns = 16
        for second in 0..<(turns * 10) {
            let me: Int16 = (0..<2).contains(second % 10) ? 1000 : 0, them: Int16 = (5..<8).contains(second % 10) ? 2000 : 0
            source.send(block(.me, Double(second), 1, value: me))
            source.send(block(.them, Double(second), 1, value: them))
            await s.pass(1)
        }
        try await eventually("all of the sound") { await s.running?.elapsed ?? 0 >= Double(turns * 10) }
        #expect(try s.store.load(id).app == "Zoom")
        // Zoom lets go. If the director is not sure that this is the end, it waits half a minute for a word.
        try await s.mic.use()
        await s.pass(45)
        try await s.summarised(id)

        // A voice message in between is no call.
        try await s.mic.use("net.whatsapp.WhatsApp", playing: false)
        await s.pass(8)
        #expect(await s.director.state.phase == .idle)
        try await s.mic.use()
        await s.pass(60)
        // Teams rings, and the owner has no wish for notes.
        try await s.mic.use(Stage.teams)
        await s.pass(4)
        try await s.answer(.notNow)
        await s.pass(60)
        try await s.mic.use()
        await s.pass(10)
        #expect(await s.director.state == DirectorState())
        await s.director.quit()

        // What is on the disk.
        let meeting = try s.store.load(id), files = try s.store.files(id)
        #expect(try s.store.ids() == [id])
        // The careful transcript could still be made.
        #expect(meeting.state == .recorded && meeting.people == [Person(name: "Anna Example", email: "anna@example.com")])
        #expect(meeting.madeBy["live"] == "fake engine" && meeting.madeBy["summary"] == "ollama small:4b")
        #expect(meeting.problems == [])
        let lines = try s.store.transcript(id)
        #expect(lines.filter { $0.speaker == "Kim" }.count == turns && lines.filter { $0.speaker == "Anna Example" }.count == turns)
        #expect(lines.contains { $0.text == "2.0 seconds" } && lines.contains { $0.text == "3.0 seconds" })
        #expect(try WAVReader(files.audio(.me)).seconds == Double(turns * 10))
        #expect(try s.store.text(at: files.transcriptText)?.contains("Anna Example") == true)

        // The command line finds it, and an agent does.
        let environment = ["MEETINGS_HOME": s.folder.url.path, "MEETINGS_CACHE": extra.file("cache").path, "TZ": "Europe/Vienna", "OLLAMA_HOST": "127.0.0.1:9"]
        let out = Kept(), err = Kept()
        let code = await MeetingTools.run(["search", "landlord", "deposit"], environment: environment, console: Console(out: out.add, err: err.add),
                                          timeZone: vienna, now: { afternoon + 7200 })
        #expect(code == 0 && out.text.contains(id.rawValue) && out.text.contains("landlord"), "\(err.text)")

        let agent = try Talk(["mcp"], environment)
        agent.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#)
        #expect(await agent.line()?.contains("2025-11-25") == true)
        agent.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        agent.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_meetings","arguments":{"query":"landlord"}}}"#)
        let answer = try #require(await agent.line())
        #expect(answer.contains(id.rawValue) && answer.contains(#""isError":false"#), "\(answer)")
        agent.close()
        #expect(await agent.end() == 0)
    }
}
