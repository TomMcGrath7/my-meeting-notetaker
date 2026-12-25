import Foundation

/// What is done with a meeting once its recording is complete: the careful transcript when that is switched on, then
/// the summary. A step that fails leaves everything before it in place, says so in the meeting's `problems`, and can
/// be done again.
public struct AfterCall: Sendable {
    public enum Step: String, Sendable { case transcript, summary }

    /// How the sentence of a failed step begins. The next attempt finds it by that and takes it back.
    static let noTranscript = "The careful transcript was not made:"
    static let noSummary = "No summary was made:"

    private let store: MeetingStore
    private let settings: MeetingSettings
    private let transcriber: (any FinalTranscriber)?
    private let model: @Sendable (MeetingSettings) async throws -> any TextModel

    public init(store: MeetingStore, settings: MeetingSettings, transcriber: (any FinalTranscriber)? = nil,
                model: @escaping @Sendable (MeetingSettings) async throws -> any TextModel = { try await $0.openModel() }) {
        self.store = store
        self.settings = settings
        self.transcriber = transcriber
        self.model = model
    }

    /// Takes back what an earlier attempt left in the meeting's `problems`, after somebody else has made the summary.
    public static func summaryWasMade(_ id: MeetingID, in store: MeetingStore) {
        guard (try? store.load(id))?.problems.contains(where: { $0.hasPrefix(noSummary) }) == true else { return }
        _ = try? store.update(id) { meeting in meeting.problems.removeAll { $0.hasPrefix(noSummary) } }
    }

    /// Returns what did not work, as sentences. Throws only when it was cancelled; the meeting is then as if the step
    /// that was cut off had never begun.
    public func run(_ id: MeetingID, progress: @escaping @Sendable (Step, String) -> Void = { _, _ in }) async throws -> [String] {
        // Somebody has deleted it while it waited for its turn.
        do { _ = try store.load(id) } catch StoreError.noSuchMeeting { return [] } catch {}
        var failures: [String] = []
        if settings.finalPass, (try? store.load(id))?.madeBy["transcript"] == nil {
            if let why = try await attempt(id, Self.noTranscript, { try await transcribe(id, progress) }) { failures.append(why) }
        }
        if let why = try await attempt(id, Self.noSummary, { try await summarise(id, progress) }) { failures.append(why) }
        return failures
    }

    private func attempt(_ id: MeetingID, _ lead: String, _ work: () async throws -> Void) async throws -> String? {
        var failure: String?
        do { try await work() } catch {
            try Task.checkCancellation()
            failure = "\(lead) \(error.localizedDescription)"
        }
        do {
            let sentence = failure
            try store.update(id) { meeting in
                meeting.problems.removeAll { $0.hasPrefix(lead) }
                if let sentence { meeting.problems.append(sentence) }
            }
        } catch {
            failure = [failure, "The facts of the meeting cannot be saved: \(error.localizedDescription)"].compactMap { $0 }.joined(separator: " ")
        }
        return failure
    }

    private func transcribe(_ id: MeetingID, _ progress: @escaping @Sendable (Step, String) -> Void) async throws {
        guard let transcriber else {
            throw FileProblem(sentence: "This version cannot make one yet. Set \"finalPass\" to false in the settings.")
        }
        let meeting = try store.load(id), files = try store.files(id)
        if meeting.state == .recording { throw SummaryError.stillRecording(id.rawValue) }
        var sound: [AudioChannel: URL] = [:]
        for channel in AudioChannel.allCases where FileManager.default.fileExists(atPath: files.audio(channel).path) {
            sound[channel] = files.audio(channel)
        }
        guard !sound.isEmpty else { throw FileProblem(sentence: "The sound of this meeting is not there.") }
        progress(.transcript, "Writing the careful transcript.")
        let result = try await transcriber.transcribe(files: sound, people: meeting.people) { _, what in progress(.transcript, what) }
        // An empty one would take the place of what was heard during the call.
        guard result.lines.contains(where: { $0.missing == nil && !$0.text.allSatisfy(\.isWhitespace) }) else {
            throw FileProblem(sentence: "It came back empty, so the live transcript stays.")
        }
        try Task.checkCancellation()
        try store.replaceTranscript(id, with: result.lines, madeBy: transcriber.name)
        try store.update(id) { meeting in
            meeting.state = .transcribed
            for problem in result.problems where !meeting.problems.contains(problem) { meeting.problems.append(problem) }
        }
    }

    private func summarise(_ id: MeetingID, _ progress: @escaping @Sendable (Step, String) -> Void) async throws {
        progress(.summary, "Looking for the model.")
        let model = try await self.model(settings)
        try await Summariser(model: model, language: settings.summaryLanguage).summarise(id, in: store) { progress(.summary, $0) }
    }

    /// Deletes the sound of meetings that ended more than `keepSoundDays` days ago, when that is set: only the two
    /// files of our own recordings, and only where something was written down. Elsewhere the sound is all there is.
    /// Returns sentences about what could not be deleted.
    public func deleteOldSound(now: Date) async -> [String] {
        guard let days = settings.keepSoundDays, days > 0 else { return [] }
        let meetings: [Meeting]
        do { meetings = try store.list().meetings } catch { return ["Old sound cannot be deleted: \(error.localizedDescription)"] }
        var problems: [String] = []
        for meeting in meetings {
            guard let end = meeting.end, meeting.state != .recording, now.timeIntervalSince(end) > Double(days) * 86_400 else { continue }
            do {
                let files = try store.files(meeting.id)
                let sound = [files.audio(.me), files.audio(.them)].filter { FileManager.default.fileExists(atPath: $0.path) }
                guard !sound.isEmpty, try store.transcript(meeting.id).contains(where: { $0.missing == nil }) else { continue }
                // The note first: sound that is gone without a word would look like a fault.
                let note = "The sound was deleted after \(days) days, as the settings say."
                try store.update(meeting.id) { if !$0.problems.contains(note) { $0.problems.append(note) } }
                for url in sound { try FileManager.default.removeItem(at: url) }
            } catch { problems.append("The sound of \"\(meeting.id)\" cannot be deleted: \(error.localizedDescription)") }
        }
        return problems
    }
}
