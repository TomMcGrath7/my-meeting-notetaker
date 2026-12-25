import Foundation
import Testing
@testable import MeetingKit

@Suite struct DirectorSettingsTests {
    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    @Test func withoutAFileEverythingHasItsDefault() throws {
        let t = try TempFolder(), file = SettingsFile(in: t.url)
        let (settings, problem) = file.load()
        #expect(settings == MeetingSettings() && problem == nil)
        #expect(settings.askMinutesBefore == 1 && settings.keepSoundDays == nil && !settings.finalPass && settings.summaryModel == nil)
        #expect(settings.watching.askBefore == 60 && settings.watching.rules.isEmpty)
        #expect(settings.liveEngine() == nil)
        // Looking makes nothing.
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
    }

    @Test func whatIsSavedIsReadAgain() throws {
        let t = try TempFolder(), file = SettingsFile(in: t.url.appendingPathComponent("new folder"))
        try file.change {
            $0.owner = "Kim"
            $0.askMinutesBefore = 2.5
            $0.apps = ["us.zoom.xos": .always, "com.google.Chrome": .never]
            $0.engine = ["python3", "engine.py", "--model", "small"]
            $0.language = "nl"
            $0.keepSoundDays = 30
        }
        let settings = file.load().settings
        #expect(settings.owner == "Kim" && settings.keepSoundDays == 30)
        #expect(settings.watching.askBefore == 150 && settings.watching.rules["us.zoom.xos"] == .always)
        let command = try #require(settings.engineCommand)
        #expect(command.program == "python3" && command.arguments == ["engine.py", "--model", "small"] && command.language == "nl")
        // Taken back: the key goes too.
        try file.change { $0.owner = nil }
        #expect(file.load().settings.owner == nil)
        #expect(try !text(file.url).contains("owner"))
    }

    @Test func keysOfOthersAndChangesByHandStay() throws {
        let t = try TempFolder(), file = SettingsFile(in: t.url)
        try Data(#"{"owner": "Kim", "theme": {"dark": true, "size": 12}, "keepSoundDays": 7}"#.utf8).write(to: file.url)
        try file.change { $0.summaryModel = "small:4b" }
        let all = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any])
        #expect((all["theme"] as? [String: Any])?["size"] as? Int == 12)
        #expect(all["owner"] as? String == "Kim" && all["keepSoundDays"] as? Int == 7 && all["summaryModel"] as? String == "small:4b")
    }

    @Test func changesAtTheSameMomentAllCount() async throws {
        let t = try TempFolder(), file = SettingsFile(in: t.url)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<60 { group.addTask { _ = try file.change { $0.apps["org.example.app\(n)"] = .never } } }
            try await group.waitForAll()
        }
        #expect(file.load().settings.apps.count == 60)
    }

    @Test(arguments: ["{ owner: Kim }", "", "[]", #"{"owner": 5}"#, #"{"apps": {"us.zoom.xos": "sometimes"}}"#, #"{"library": "Meetings"}"#,
                      #"{"keepSoundDays": 0}"#, #"{"askMinutesBefore": 600}"#])
    func aDamagedFileIsToldAndNeverWrittenOver(content: String) throws {
        let t = try TempFolder(), file = SettingsFile(in: t.url)
        try Data(content.utf8).write(to: file.url)
        let (settings, problem) = file.load()
        #expect(settings == MeetingSettings() && problem?.contains(file.url.path) == true)
        #expect(try text(file.url) == content)

        let changed = try file.change { $0.owner = "Robin" }
        #expect(changed.problem?.contains("settings.damaged.json") == true && changed.settings.owner == "Robin")
        #expect(try text(t.file("settings.damaged.json")) == content)
        #expect(file.load().problem == nil && file.load().settings.owner == "Robin")

        // A second accident does not cost what is left of the first.
        try Data("again".utf8).write(to: file.url)
        try file.change { $0.owner = "Kim" }
        #expect(try text(t.file("settings.damaged.json")) == content)
        #expect(try text(t.file("settings.damaged 2.json")) == "again")
    }

    @Test func theFolderComesFromTheEnvironmentOrFromTheFile() throws {
        let t = try TempFolder(), file = SettingsFile(["MEETINGS_HOME": t.url.path])
        #expect(file.url.path == t.file("settings.json").path)
        #expect(file.library(file.load().settings).path == t.url.path)
        try file.change { $0.library = "/somewhere/else" }
        #expect(file.library(file.load().settings).path == "/somewhere/else")
        try file.change { $0.library = "~/Calls" }
        #expect(file.library(file.load().settings).path.hasSuffix("/Calls") && !file.library(file.load().settings).path.contains("~"))
    }

    // MARK: old sound

    @Test func oldSoundGoesOnlyWhereSomethingWasWrittenDown() async throws {
        let t = TempStore()
        func add(_ title: String, daysAgo: Double, _ lines: [TranscriptLine], state: MeetingState = .summarised) throws -> MeetingID {
            let start = christmasEve - daysAgo * 86_400, id = try t.store.create(title: title, start: start).id
            for channel in [AudioChannel.me, .them, .mixed] { try Data("sound".utf8).write(to: t.store.files(id).audio(channel)) }
            if !lines.isEmpty { try t.store.replaceTranscript(id, with: lines, madeBy: "test") }
            try t.store.update(id) { $0.state = state; $0.end = start + 60 }
            return id
        }
        func has(_ id: MeetingID, _ channel: AudioChannel) throws -> Bool { FileManager.default.fileExists(atPath: try t.store.files(id).audio(channel).path) }
        let hole = TranscriptLine(id: 1, channel: .me, speaker: "Me", start: 0, end: 9, text: "", missing: "the engine died")
        let old = try add("Old", daysAgo: 31, [line(1, "Me", 0, "Hello")]), new = try add("New", daysAgo: 29, [line(1, "Me", 0, "Hello")])
        let empty = try add("Empty", daysAgo: 31, []), holes = try add("Holes", daysAgo: 31, [hole])
        let running = try add("Running", daysAgo: 31, [line(1, "Me", 0, "Hello")], state: .recording)

        var settings = MeetingSettings()
        #expect(await AfterCall(store: t.store, settings: settings).deleteOldSound(now: christmasEve) == [])
        #expect(try has(old, .me))

        settings.keepSoundDays = 30
        #expect(await AfterCall(store: t.store, settings: settings).deleteOldSound(now: christmasEve) == [])
        #expect(try !has(old, .me) && !has(old, .them))
        // A mixed file is not one of our recordings: somebody has put it there.
        #expect(try has(old, .mixed))
        for id in [new, empty, holes, running] { #expect(try has(id, .me) && has(id, .them), "\(id)") }
        #expect(try t.store.load(old).problems == ["The sound was deleted after 30 days, as the settings say."])
        // The next day there is nothing more to say.
        #expect(await AfterCall(store: t.store, settings: settings).deleteOldSound(now: christmasEve + 86_400 / 2) == [])
        #expect(try t.store.load(old).problems.count == 1)
    }

    // MARK: sound from files

    @Test func filesArePlayedAtTheSpeedOfLife() async throws {
        let t = try TempFolder(), clock = ManualClock()
        func write(_ name: String, seconds: Double, value: Int16) throws -> URL {
            let writer = try WAVWriter(t.file(name))
            try writer.append([Int16](repeating: value, count: Int(seconds * Double(rate))))
            try writer.close()
            return t.file(name)
        }
        let source = try FileSound([.me: write("me.wav", seconds: 1, value: 100), .them: write("them.wav", seconds: 2.05, value: 200)], time: clock.time)
        let heard = Made<AudioBlock>(), began = clock.time.now()
        let stream = try await source.start(channels: [.me, .them])
        let listening = Task { for try await block in stream { _ = heard.add(block) } }
        for _ in 0..<5 { clock.advance(0.1); try await Task.sleep(nanoseconds: 5_000_000) }
        // Never sooner than it would have been said.
        let late = clock.time.now().timeIntervalSince(began) + 0.001
        #expect(heard.all.allSatisfy { $0.end <= late })
        try await eventually("the end") { clock.advance(0.1); return heard.all.last?.end == 2.05 }
        try await listening.value
        func length(_ channel: AudioChannel) -> Int { heard.all.filter { $0.channel == channel }.reduce(0) { $0 + $1.samples.count } }
        #expect(length(.me) == rate && length(.them) == rate * 205 / 100)

        #expect(throws: FileProblem.self) { try FileSound([.me: t.file("nothing.wav")]) }
        try Data("no sound at all".utf8).write(to: t.file("text.wav"))
        #expect(throws: FileProblem.self) { try FileSound([.me: t.file("text.wav")]) }
    }
}
