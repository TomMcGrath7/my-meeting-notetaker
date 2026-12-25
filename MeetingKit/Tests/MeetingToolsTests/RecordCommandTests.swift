import Foundation
import Testing
@testable import MeetingKit
@testable import MeetingTools
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// `meetings record` as the real program, with files in place of a call: they take as long as they last.
@Suite struct RecordCommandTests {
    /// The engine is a program of its own, so the way to python3 is needed too.
    private static func bench() throws -> Bench {
        let b = Bench(["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"])
        try SettingsFile(in: b.store.root).change { $0.owner = "Kim"; $0.engine = ["python3", fakeEngine] }
        return b
    }

    /// A sound file; each part is so many seconds of speech (true) or silence.
    private static func sound(_ b: Bench, _ name: String, _ parts: [(Double, Bool)]) throws -> String {
        let url = b.folder.appendingPathComponent(name), writer = try WAVWriter(url)
        for (seconds, isSpeech) in parts { try writer.append([Int16](repeating: isSpeech ? 1000 : 0, count: Int(seconds * Double(rate)))) }
        try writer.close()
        return url.path
    }

    /// The meeting that is being recorded, once there is sound in it.
    private static func running(_ b: Bench) async throws -> MeetingID {
        var found: MeetingID?
        try await eventually("a recording with sound") {
            for id in (try? b.store.ids()) ?? [] where (try? b.store.load(id))?.state == .recording {
                // A second of sound or more. The header alone has 44 bytes.
                let size = try? FileManager.default.attributesOfItem(atPath: b.store.files(id).audio(.me).path)[.size] as? NSNumber
                if (size?.intValue ?? 0) > 2 * rate { found = id }
            }
            return found != nil
        }
        return try #require(found)
    }

    @Test func filesBecomeAMeetingWithItsLines() async throws {
        let b = try Self.bench()
        let me = try Self.sound(b, "me.wav", [(1, true), (2.5, false)]), them = try Self.sound(b, "them.wav", [(2, false), (1.5, true)])
        let said = try await b.start("record", "--title", "A trial", "--from", "\(me),\(them)")
        #expect(said.code == 0, "\(said.err)")
        let id = try #require(try b.store.ids().first), meeting = try b.store.load(id)
        #expect(meeting.title == "A trial" && meeting.state == .recorded && meeting.calendarEventID == nil)
        #expect(try WAVReader(b.store.files(id).audio(.me)).seconds == 3.5)
        let folder = try b.store.files(id).folder.path
        #expect(said.err.contains("Recording \"A trial\"") && said.err.contains("Saved in \(folder)"))
        // No model is set, so it says how to get a summary.
        #expect(said.err.contains("meetings summarise last"))
        #expect(said.out == (try b.store.transcript(id)).map { Library.show($0) + "\n" }.joined())
        #expect(said.out.contains("Kim: 1.0 seconds"))
    }

    @Test func aRecordingGoesOnWhenNobodyReadsItsLines() async throws {
        // The first line is there after four seconds, in the middle of the recording.
        let b = try Self.bench(), me = try Self.sound(b, "me.wav", [(1, true), (3.5, false), (1, true), (1, false)])
        // In a shell a pipe without a reader ends a program. The tests ignore that signal, and a child would do so too.
        let asInAShell = "import os, signal, sys; signal.signal(signal.SIGPIPE, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])"
        let talk = try Talk(["python3", "-c", asInAShell, Talk.program.path, "record", "--from", me], b.environment,
                            program: URL(fileURLWithPath: "/usr/bin/env"))
        talk.stopReading()
        #expect(await talk.end(within: 60) == 0, "\(talk.err)")
        #expect(talk.err.contains("The recording goes on"), "\(talk.err)")
        let id = try #require(try b.store.ids().first)
        #expect(try b.store.load(id).state == .recorded)
        #expect(try WAVReader(b.store.files(id).audio(.me)).seconds == 6.5)
    }

    /// SIGHUP: the window of the terminal was closed.
    @Test(arguments: [SIGINT, SIGTERM, SIGHUP])
    func ctrlCClosesTheRecordingProperly(signal: Int32) async throws {
        let b = try Self.bench(), me = try Self.sound(b, "me.wav", [(1, true), (3.5, false), (120, true)])
        let talk = try Talk(["record", "--from", me], b.environment)
        let id = try await Self.running(b)
        #expect(await talk.line(within: 30)?.contains("Kim: 1.0 seconds") == true, "\(talk.err)")
        try await Task.sleep(for: .seconds(2))
        #expect(kill(talk.process.processIdentifier, signal) == 0)
        #expect(await talk.end(within: 60) == 0, "\(talk.err)")
        let meeting = try b.store.load(id)
        #expect(meeting.state == .recorded && meeting.end != nil)
        #expect(!meeting.problems.contains(Recovery.sentence))
        // The line that was being said is finished too.
        #expect(try b.store.transcript(id).filter { $0.speaker == "Kim" && $0.missing == nil }.count == 2, "\(talk.err)")
    }

    @Test func aRecordingThatWasKilledIsRepairedByTheNext() async throws {
        let b = try Self.bench(), long = try Self.sound(b, "long.wav", [(120, true)]), short = try Self.sound(b, "short.wav", [(1, true)])
        let talk = try Talk(["record", "--from", long], b.environment)
        let id = try await Self.running(b)
        #expect(kill(talk.process.processIdentifier, SIGKILL) == 0)
        #expect(await talk.end() == -2)
        #expect(try b.store.load(id).state == .recording)

        let next = try await b.start("record", "--from", short)
        #expect(next.code == 0 && next.err.contains("\"\(id)\" was not ended properly, and is repaired now."), "\(next.err)")
        let meeting = try b.store.load(id)
        #expect(meeting.state == .recorded && meeting.problems.contains(Recovery.sentence))
        #expect(try WAVReader(b.store.files(id).audio(.me)).seconds >= 1)
        #expect(try b.store.ids().count == 2)
    }

    @Test func whatCannotWorkIsToldBeforeAnythingIsMade() async throws {
        let b = Bench()
        for (arguments, code, sentence) in [
            (["record"], 1, "only record on a Mac"), (["record", "--from", "a,b,c"], 2, "--from must look like"), (["record", "--from", ","], 2, "--from must look like"),
            (["record", "--from", "/nothing/here.wav"], 1, "There is no file"), (["record", "--minutes", "0"], 2, "--minutes must be"), (["record", "now"], 2, "one word too many"),
            (["watch"], 1, "only be seen on a Mac"), (["watch", "--json"], 2, "no JSON"),
        ] as [([String], Int32, String)] {
            let said = await b.run(arguments)
            #expect(said.code == code && said.err.contains(sentence) && said.out == "", "\(arguments): \(said.code) \(said.err)")
        }
        #expect(!FileManager.default.fileExists(atPath: b.store.root.path))
    }

    @Test func settingsThatCannotBeReadAreToldWithEveryCommand() async throws {
        let b = Bench()
        try b.add("Budget")
        let file = b.store.root.appendingPathComponent("settings.json")
        try Data("{ owner: Kim".utf8).write(to: file)
        let said = await b.run("list")
        #expect(said.code == 0 && said.out.contains("Budget") && said.err.contains("cannot be read"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "{ owner: Kim")
    }

    @Test func theSettingsNameTheFolderAndTheModel() async throws {
        let server = FakeOllama.server { request, _ in FakeOllama.stream(.init(text: Writer.answer), to: request) }
        let address = server.address, b = Bench(), elsewhere = Bench()
        let id = try elsewhere.add("Office move", [
            line(1, "Me", 0, "Good morning, shall we start with the offer for the new office and the deposit the landlord asked for?"),
            line(2, "Them", 9, "Yes, I will send the signed offer to the landlord by Friday, and the movers come on Monday."),
        ])
        // As an attempt that failed leaves it.
        try elsewhere.store.update(id) { $0.problems = ["\(AfterCall.noSummary) Ollama was not there."] }
        let library = elsewhere.store.root.path
        try SettingsFile(in: b.store.root).change { $0.library = library; $0.summaryModel = "small:4b"; $0.summaryServer = address }
        let said = await b.run("summarise", "last")
        #expect(said.code == 0 && said.out.contains("send the signed offer"), "\(said.err)")
        #expect(try elsewhere.store.load(id).problems == [])
    }

    // MARK: import

    @Test func importTellsFirstAndThenMakesTheMeetings() async throws {
        let b = Bench(), old = b.folder.appendingPathComponent("out-20261224-150000")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data(#"{"audio": "/x/2026-12-24 14.00 Office move.m4a", "segments": [{"speaker": "Anna Example", "start": 0, "end": 2, "text": "The deposit is paid."}]}"#.utf8)
            .write(to: old.appendingPathComponent("pipeline.json"))
        let look = await b.run("import", b.folder.path, "--dry-run")
        #expect(look.code == 0 && look.out.contains("would make   \"Office move\", 2026-12-24 14:00, 1 line\n"), "\(look.out) \(look.err)")
        #expect(try b.store.ids().isEmpty)
        #expect(await b.run("import", "--json", b.folder.path).json["dryRun"] as? Bool == false)
        #expect(await b.run("transcript", "last").out == "[1] 00:00 Anna Example: The deposit is paid.\n")
        let again = await b.run("import", b.folder.path)
        #expect(again.code == 0 && again.out.hasPrefix("is there     2026-12-24 14.00 Office move\n"))
        #expect(await b.run("import").code == 2)
        #expect(await b.run("list", "--dry-run").code == 2)
        #expect(await b.run("import", "/nothing/here").code == 1)
    }

    // MARK: watch

    @Test func watchTellsWhatItSeesAndWhatItWouldDo() {
        var l = Lookout(.init(), clock: Clockwork(timeZone: vienna, now: { afternoon }))
        let zoom = MicUser(bundleID: Stage.zoom), chrome = MicUser(bundleID: "com.google.Chrome.helper", isPlaying: true)
        #expect(l.take(.micUsers([]), at: afternoon) == ["Nobody uses the microphone."])
        #expect(l.take(.micUsers([zoom]), at: afternoon + 1) == ["Zoom (us.zoom.xos) uses the microphone. An app for calls. You are asked after 3 seconds."])
        #expect(l.take(.tick, at: afternoon + 2) == [])
        #expect(l.take(.tick, at: afternoon + 4) == ["WOULD ASK: Take notes of \"Zoom call\" in Zoom? The question stays for 5 minutes."])
        #expect(l.take(.micUsers([]), at: afternoon + 10) == ["Zoom (us.zoom.xos) let go of the microphone."])
        #expect(l.take(.tick, at: afternoon + 16) == ["The question goes away: nobody answered it in time, or it is no longer true."])
        #expect(l.take(.micUsers([chrome]), at: afternoon + 60) == [
            "Google Chrome (com.google.Chrome), as com.google.Chrome.helper, uses the microphone and plays sound. A browser. You are asked after 15 seconds.",
        ])
        #expect(l.take(.callEnded(bundleID: Stage.teams), at: afternoon + 61) == ["Microsoft Teams (com.microsoft.teams2) says that its call is over."])
    }

    @Test func watchKnowsTheRulesOfTheOwner() {
        var settings = CallWatcher.Settings()
        settings.rules = [Stage.zoom: .always, "org.example.Other": .never]
        var l = Lookout(settings, clock: Clockwork(timeZone: vienna, now: { afternoon }))
        let users: Set<MicUser> = [MicUser(bundleID: Stage.zoom), MicUser(bundleID: "org.example.Other")]
        let first = l.take(.micUsers(users), at: afternoon)
        #expect(first.count == 2 && first[0].hasSuffix("Your settings say never, so nothing happens.") && first[1].hasSuffix("so it is recorded after 3 seconds."))
        #expect(l.take(.tick, at: afternoon + 3) == ["WOULD RECORD \"Zoom call\" in Zoom without a question."])
        #expect(l.take(.micUsers([]), at: afternoon + 60).count == 2)
        #expect(l.take(.tick, at: afternoon + 66) == ["WOULD STOP the recording: the call is over."])
    }

    @Test func watchTellsTheCalendarAndShowsNothingUnsafe() {
        var l = Lookout(.init(), clock: Clockwork(timeZone: vienna, now: { afternoon }))
        let start = afternoon + 600
        let call = CalendarEvent(id: "a", title: "Office\u{1B}[2J move", start: start, end: start + 60, guests: [Person(name: "Anna Example")],
                                 joinLink: URL(string: "https://us02web.zoom.us/j/81234567890"))
        let lunch = CalendarEvent(id: "b", title: "Lunch", start: start, end: start + 60)
        let lines = l.take(.calendar([call, lunch]), at: afternoon)
        #expect(lines.count == 3 && lines[0] == "The calendar has 1 meeting around now:")
        #expect(lines[1] == "  2026-12-24 14:10 \"Office[2J move\": a link to Zoom, 1 guest. You are asked at 14:09:00.")
        #expect(lines[2] == "  2026-12-24 14:10 \"Lunch\" is not asked about: no link and no guests.")
        // The same again is no news.
        #expect(l.take(.calendar([call, lunch]), at: afternoon + 60) == [])
        #expect(l.take(.tick, at: afternoon + 540) == ["WOULD ASK: Take notes of \"Office[2J move\"? The question stays for 5 minutes."])
    }

    @Test func watchRunsUntilCtrlC() async throws {
        let b = Bench()
        try FileManager.default.createDirectory(at: b.folder, withIntermediateDirectories: true)
        let file = b.folder.appendingPathComponent("calendar.ics"), start = ISO8601DateFormatter().string(from: Date() + 1800)
        let stamp = start.filter { $0 != "-" && $0 != ":" }
        try Data(["BEGIN:VCALENDAR", "BEGIN:VEVENT", "UID:a", "SUMMARY:Office move", "DTSTART:\(stamp)", "LOCATION:https://us02web.zoom.us/j/81234567890",
                  "END:VEVENT", "END:VCALENDAR", ""].joined(separator: "\r\n").utf8).write(to: file)
        let talk = try Talk(["watch", "--calendar", file.path], b.environment)
        var lines: [String] = []
        while !lines.contains(where: { $0.contains("Office move") }), let next = await talk.line(within: 30) { lines.append(next) }
        #expect(lines.contains { $0.contains("The calendar has 1 meeting around now:") }, "\(lines) \(talk.err)")
        #expect(kill(talk.process.processIdentifier, SIGINT) == 0)
        #expect(await talk.end() == 0)
        #expect(talk.err.contains("Nothing is recorded"))
    }
}
