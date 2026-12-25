import Foundation
import Testing
@testable import MeetingKit

/// The real engine with real speech. Runs only where it is set up:
///
///     MEETINGKIT_SHERPA_PYTHON=.../engine/bin/python MEETINGKIT_SHERPA_MODEL=.../sherpa-onnx-nemotron-... \
///     MEETINGKIT_SPEECH_SAMPLES=folder swift test --filter EngineSherpa
///
/// The folder holds recordings of one voice, 16 kHz mono, as `name.LANGUAGE.wav` with their words in `name.LANGUAGE.txt`.
private enum SetUp {
    static let environment = ProcessInfo.processInfo.environment
    static let python = environment["MEETINGKIT_SHERPA_PYTHON"], model = environment["MEETINGKIT_SHERPA_MODEL"]
    static let samples: [SpeechSample] = {
        guard python != nil, model != nil, let path = environment["MEETINGKIT_SPEECH_SAMPLES"] else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "wav" }.sorted { $0.path < $1.path }.map(SpeechSample.init)
    }()
}

private func plain(_ s: String) -> [String] {
    s.lowercased().filter { $0 != "'" && $0 != "’" }.split { !$0.isLetter && !$0.isNumber }.map(String.init)
}

struct SpeechSample: CustomTestStringConvertible, Sendable {
    let file: URL
    var language: String { file.deletingPathExtension().pathExtension }
    var testDescription: String { file.lastPathComponent }
    /// With a second and a half of quiet behind it, as a call has.
    func sound() throws -> [Int16] {
        let r = try WAVReader(file)
        return try r.read(from: 0, count: r.samples) + [Int16](repeating: 0, count: 24_000)
    }
    func words() throws -> [String] { plain(try String(contentsOf: file.deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8)) }
}

@Suite(.serialized, .enabled(if: !SetUp.samples.isEmpty, "the engine is not set up here"))
struct EngineSherpaTests {
    /// Words wrong, missing or too many.
    static func errors(_ right: [String], _ heard: [String]) -> Int {
        var row = Array(0...heard.count)
        for (i, x) in right.enumerated() {
            var last = row[0]
            row[0] = i + 1
            for (j, y) in heard.enumerated() {
                (last, row[j + 1]) = (row[j + 1], min(last + (x == y ? 0 : 1), row[j + 1] + 1, row[j] + 1))
            }
        }
        return row[heard.count]
    }

    /// One call: sound per channel, as fast as the engine takes it or as fast as it was spoken. Gives the
    /// words, and how many seconds were given up because the machine is too slow.
    private func call(_ sound: [AudioChannel: [Int16]], _ language: String?, realSpeed: Bool,
                      _ what: String) async throws -> (text: [AudioChannel: [String]], missed: Double) {
        var limits = EngineLimits()
        if !realSpeed { limits.behind = 100_000; limits.finish = 600 }
        let engine = EngineProcess(EngineCommand(program: SetUp.python!, arguments: [
            enginesFolder.appendingPathComponent("sherpa_engine.py").path, "--model", SetUp.model!,
        ], language: language), limits: limits)
        let clock = ContinuousClock(), loading = clock.now
        try await engine.prepare()
        let loaded = clock.now - loading, began = clock.now
        let listener = Task { () -> [(Duration, LiveEvent)] in
            var all: [(Duration, LiveEvent)] = []
            for await e in engine.events { all.append((clock.now - began, e)) }
            return all
        }
        let length = sound.values.map(\.count).max() ?? 0
        for i in stride(from: 0, to: length, by: 1600) {
            if realSpeed { try await clock.sleep(until: began + .seconds(Double(i + 1600) / 16_000)) }
            for (channel, all) in sound where i < all.count {
                await engine.feed(AudioBlock(channel: channel, start: Double(i) / 16_000, samples: Array(all[i..<min(i + 1600, all.count)])))
            }
        }
        // The most memory it ever had, from the system's own books, while it still exists.
        var memory = 0
        if !realSpeed { try await eventually("everything taken", within: 600) { await engine.waiting == 0 } }
        if let pid = await engine.processID, let status = try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8),
           let line = status.split(separator: "\n").first(where: { $0.hasPrefix("VmHWM") }) {
            memory = Int(line.filter(\.isNumber)).map { $0 / 1024 } ?? 0
        }
        await engine.finish()
        let took = clock.now - began, events = await listener.value

        var text: [AudioChannel: [String]] = [:], wordDelays: [Double] = [], lineDelays: [Double] = []
        var guesses: [AudioChannel: [(Double, Int)]] = [:], missed = 0.0
        for (at, e) in events {
            let at = at / .seconds(1)
            switch e {
            case .partial(let c, _, let t): guesses[c, default: []].append((at, t.split(separator: " ").count))
            case .final(let c, let start, let end, let t, let words, _):
                #expect(start >= 0 && end >= start && end <= Double(length) / 16_000 + 0.01)
                text[c, default: []] += plain(t)
                lineDelays.append(at - end)
                for (n, w) in words.enumerated() { wordDelays.append((guesses[c]?.first { $0.1 > n }?.0 ?? at) - w.end) }
                guesses[c] = []
            case .missed(let c, let a, let b, let why):
                missed += b - a
                print("\(what): \(c.rawValue) \(a) to \(b) was missed: \(why)")
            }
        }
        func middle(_ d: [Double], _ part: Double) -> String { d.isEmpty ? "?" : String(format: "%.1f", d.sorted()[Int(Double(d.count - 1) * part)]) }
        var report = "\(what): loaded in \(loaded.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1)))), "
        report += String(format: "%.0f s of sound took %.0f s, most memory %d MB", Double(length) / 16_000, took / .seconds(1), memory)
        if realSpeed {
            report += "; a word is seen after \(middle(wordDelays, 0.5)) s (one in twenty after more than \(middle(wordDelays, 0.95)) s)"
            report += ", a line is final after \(middle(lineDelays, 0.5)) s (at most \(middle(lineDelays, 1)) s)"
        }
        print(report)
        return (text, missed)
    }

    private func check(_ sample: SpeechSample, _ heard: [String]?, _ what: String) throws {
        let right = try sample.words(), wrong = Self.errors(right, heard ?? [])
        print("\(what): \(wrong) of \(right.count) words wrong, \(String(format: "%.1f", 100 * Double(wrong) / Double(right.count))) percent")
        #expect(wrong * 3 < right.count, "\((heard ?? []).joined(separator: " "))")
    }

    @Test func silenceAndTheHissOfARoomHaveNoWords() async throws {
        var random = SystemRandomNumberGenerator()
        let hiss = (0..<60 * 16_000).map { _ in Int16.random(in: -150...150, using: &random) }
        let (text, missed) = try await call([.me: hiss, .them: hiss.map { _ in 0 }], "en", realSpeed: false, "silence")
        #expect(text.isEmpty && missed == 0)
    }

    @Test(arguments: SetUp.samples) func speechAtFullSpeed(_ sample: SpeechSample) async throws {
        let (text, missed) = try await call([.me: try sample.sound()], sample.language, realSpeed: false, "\(sample.testDescription), full speed")
        #expect(missed == 0)
        try check(sample, text[.me], "\(sample.testDescription), full speed")
    }

    /// What the app does when nobody chose a language: the model finds out by itself.
    @Test(arguments: SetUp.samples) func speechWithoutANamedLanguage(_ sample: SpeechSample) async throws {
        let what = "\(sample.testDescription), no language named"
        let (text, missed) = try await call([.me: try sample.sound()], nil, realSpeed: false, what)
        #expect(missed == 0)
        try check(sample, text[.me], what)
    }

    /// The worst a call can ask: both sides speak all the time. A machine may be too slow for that; then the
    /// numbers say so, and the words cannot be counted.
    @Test(arguments: SetUp.samples) func bothSidesAtRealSpeed(_ sample: SpeechSample) async throws {
        let sound = try sample.sound(), what = "\(sample.testDescription), both sides at real speed"
        let (text, missed) = try await call([.me: sound, .them: [Int16](repeating: 0, count: 5 * 16_000) + sound], sample.language, realSpeed: true, what)
        if missed > 0 { print("\(what): too much for this machine, \(Int(missed)) seconds were given up"); return }
        try check(sample, text[.me], what + ", me")
        try check(sample, text[.them], what + ", them")
    }

    @Test(arguments: SetUp.samples) func oneSideAtRealSpeed(_ sample: SpeechSample) async throws {
        let sound = try sample.sound(), what = "\(sample.testDescription), one side at real speed"
        let (text, missed) = try await call([.me: sound, .them: sound.map { _ in 0 }], sample.language, realSpeed: true, what)
        #expect(missed == 0)
        try check(sample, text[.me], what)
        #expect(text[.them] == nil)
    }
}
