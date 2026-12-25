import Foundation
import Testing
@testable import MeetingKit
// Used by both test targets (the other one has a link to this file).

/// Collects what is made while a test runs.
final class Made<T: Sendable>: @unchecked Sendable {  // `made` is only touched under the lock.
    private let lock = NSLock()
    private var made: [T] = []
    var all: [T] { lock.withLock { made } }
    func add(_ one: T) -> T {
        lock.withLock { made.append(one) }
        return one
    }
}

/// The microphone of the Mac, used by whom a test says.
final class ScriptedMic: MicUseSource, @unchecked Sendable {  // `sent` belongs to the test, one step after the other.
    let users: AsyncStream<Set<MicUser>>
    private let out: AsyncStream<Set<MicUser>>.Continuation
    private let asked: Made<Bool>
    private var sent = 1

    init() {
        let (all, out) = AsyncStream<Set<MicUser>>.makeStream()
        let asked = Made<Bool>()
        self.out = out
        self.asked = asked
        users = AsyncStream(unfolding: {
            _ = asked.add(true)
            for await next in all { return next }
            return nil
        })
        out.yield([])
    }

    /// From now on these apps have it, and nobody else. Returns when the director has taken that in: it asks for
    /// the next change only then.
    func use(_ ids: String..., playing: Bool = true) async throws {
        sent += 1
        out.yield(Set(ids.map { MicUser(bundleID: $0, isPlaying: playing) }))
        try await eventually("the director hears about the microphone") { asked.all.count > sent }
    }
}

final class ScriptedCalendar: CalendarSource, @unchecked Sendable {  // What changes is only touched under the lock.
    let changes: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var events: [CalendarEvent] = []
    private var problem: Error?

    init() { (changes, changed) = AsyncStream.makeStream() }

    func put(_ events: [CalendarEvent], problem: Error? = nil) {
        lock.withLock { (self.events, self.problem) = (events, problem) }
        changed.yield()
    }

    func events(from: Date, to: Date) async throws -> [CalendarEvent] {
        let (events, problem) = lock.withLock { (self.events, self.problem) }
        if let problem { throw problem }
        return events
    }
}

/// A director with everything around it in the hands of the test: time, microphone, calendar, sound, live engine.
/// Files are real, and so is Ollama's side of the connection.
///
/// `@unchecked Sendable`: nothing in it changes but parts that look after themselves, and `folder`, which only
/// disappears.
final class Stage: @unchecked Sendable {
    static let zoom = "us.zoom.xos", teams = "com.microsoft.teams2"

    let folder: TempFolder
    let clock: ManualClock
    let mic: ScriptedMic
    let calendar: ScriptedCalendar
    /// One for each recording, in order.
    let sources: Made<ScriptedSource>, engines: Made<ScriptedEngine>
    let file: SettingsFile
    let director: Director
    var store: MeetingStore { director.store }

    /// `after`: the same folder at the same time, as when the app is started again.
    ///
    /// The time of a test runs much faster than its threads, so by default nobody's patience ever ends.
    init(after earlier: Stage? = nil, settings choose: (inout MeetingSettings) -> Void = { _ in }, engineLimit: Double = 1e5,
         source prepare: @escaping @Sendable (ScriptedSource, Int) -> Void = { _, _ in },
         liveEngine: (@Sendable (MeetingSettings) -> (any LiveTranscriber)?)? = nil, transcriber: (any FinalTranscriber)? = nil,
         calendar own: (any CalendarSource)? = nil) throws {
        let folder = try earlier?.folder ?? TempFolder()
        let clock = earlier?.clock ?? ManualClock()
        let mic = ScriptedMic(), calendar = ScriptedCalendar()
        let sources = Made<ScriptedSource>(), engines = Made<ScriptedEngine>()
        let file = SettingsFile(in: folder.url)
        try file.change(choose)
        var options = RecordingOptions()
        options.sourceLimit = 1e5
        options.engineLimit = engineLimit
        options.behind = 1e5
        let scripted: @Sendable (MeetingSettings) -> (any LiveTranscriber)? = { _ in engines.add(ScriptedEngine()) }
        let parts = Director.Parts(
            microphone: mic, calendar: own ?? calendar,
            sound: {
                let source = ScriptedSource()
                prepare(source, sources.all.count)
                return sources.add(source)
            },
            liveEngine: liveEngine ?? scripted, transcriber: { _ in transcriber },
            // Port 9 is closed: no test may meet an Ollama that happens to run here.
            model: { try await $0.openModel(["OLLAMA_HOST": "127.0.0.1:9"]) })
        director = Director(settings: file, parts: parts, options: options, time: clock.time, timeZone: TimeZone(identifier: "Europe/Vienna")!)
        self.folder = folder
        self.clock = clock
        self.mic = mic
        self.calendar = calendar
        self.sources = sources
        self.engines = engines
        self.file = file
    }

    // MARK: what happens

    /// Time passes, and the director sees every second of it.
    func pass(_ seconds: Int) async {
        for _ in 0..<seconds {
            clock.advance(1)
            await director.tick()
        }
    }

    func pass(until what: String, atMost seconds: Int, _ condition: () async -> Bool) async throws {
        for _ in 0..<seconds {
            if await condition() { return }
            await pass(1)
        }
        try await eventually(what, condition)
    }

    /// The owner answers the question that is open.
    func answer(_ answer: CallWatcher.Answer) async throws {
        let asked = try #require(await question)
        #expect(await director.answer(asked.id, answer))
    }

    /// An app has a call, and the owner says yes. Returns when it is being recorded.
    @discardableResult
    func call(_ app: String = Stage.zoom) async throws -> MeetingID {
        try await mic.use(app)
        await pass(4)
        try await answer(.yes)
        return try await recording()
    }

    func recording() async throws -> MeetingID {
        try await eventually("a recording") { await running?.meeting != nil }
        return try #require(await running?.meeting)
    }

    /// Sound on both sides, one second at a time; `seconds` counts from the start of the recording.
    func play(_ seconds: Range<Int>, me: Int16 = 1000, them: Int16 = 2000) async throws {
        let source = try #require(sources.all.last)
        for s in seconds {
            source.send(block(.me, Double(s), 1, value: me))
            source.send(block(.them, Double(s), 1, value: them))
            await pass(1)
        }
        let end = Double(seconds.upperBound)
        try await eventually("\(end) seconds of sound") { await running?.elapsed ?? 0 >= end }
    }

    /// Enough for a summary.
    func talk(_ about: String = "office") {
        let engine = engines.all.last
        let mine = "Good morning, shall we start with the offer for the new \(about) and the deposit the landlord asked for?"
        let theirs = "Yes, I will send the signed offer to the landlord by Friday, and the movers come on Monday."
        engine?.say.yield(.final(channel: .me, start: 0.5, end: 4, text: mine, words: [], speaker: nil))
        engine?.say.yield(.final(channel: .them, start: 5, end: 9, text: theirs, words: [], speaker: nil))
    }

    /// The app lets go of the microphone. Returns when the files are closed.
    func hangUp(_ id: MeetingID) async throws {
        try await mic.use()
        await pass(7)
        try await recorded(id)
    }

    func recorded(_ id: MeetingID) async throws {
        try await eventually("\(id) is closed") { try store.load(id).state != .recording }
    }

    /// The director has nothing more to do.
    func isDone() async throws {
        try await eventually("nothing more to do") { let s = await director.state; return s.work == nil && s.phase == .idle }
    }

    func summarised(_ id: MeetingID) async throws {
        try await eventually("the summary of \(id)") { try store.load(id).madeBy["summary"] != nil }
        try await isDone()
    }

    // MARK: what the window shows

    var question: CallWatcher.Question? {
        get async {
            if case .question(let asked, _) = await director.state.phase { return asked }
            return nil
        }
    }

    /// The recording that runs, not one that is being closed.
    var running: RecordingState? {
        get async {
            switch await director.state.phase {
            case .recording(let r), .stopQuestion(_, _, let r): return r.phase == .recording ? r : nil
            case .idle, .question, .starting: return nil
            }
        }
    }
}

/// An Ollama with the model `small:4b` that writes a summary in the form the note taker asks for.
enum Writer {
    static let answer = """
        ABOUT
        They talked about the offer and the deposit.
        DECISIONS
        ACTIONS
        - Them | send the signed offer to the landlord | Friday [2]
        QUESTIONS
        """

    static func server() -> FakeServer {
        FakeOllama.server { request, _ in FakeOllama.stream(.init(text: answer), to: request) }
    }

    /// How often it was asked to write.
    static func count(_ server: FakeServer) -> Int { server.requests.filter { $0.path == "/api/chat" }.count }
}
