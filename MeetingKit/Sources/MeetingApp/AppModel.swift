#if os(macOS)
import AppKit
import Combine
import MeetingKit
import MeetingMac

/// What the menu and the windows show, and what their buttons do. Every decision about a call is the `Director`'s.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var state = DirectorState()
    /// What the live window shows: the recording that runs, and after its end the last one until the next begins.
    @Published private(set) var recording = RecordingState()
    let notes = Notes()
    /// Called after each change of `state`, with the state before it.
    var changed: (@MainActor (DirectorState) -> Void)?

    let settingsFile = SettingsFile()
    let director: Director
    private let microphone: MicUse
    private let power = Power()

    init() {
        let microphone = MicUse()
        self.microphone = microphone
        var options = RecordingOptions()
        // The window shows the whole call, not only its last minutes.
        options.linesShown = 5000
        director = Director(settings: settingsFile,
                            parts: Director.Parts(microphone: microphone, calendar: AllowedCalendar(), sound: { CallSound() }),
                            options: options)
    }

    func start() {
        let director = director, endedCalls = microphone.endedCalls, events = power.events
        Task { for await state in director.states { self.take(state) } }
        Task { for await app in endedCalls { await director.callEnded(bundleID: app) } }
        Task {
            for await event in events {
                switch event {
                case .willSleep:
                    self.notes.save()
                    await director.willSleep()
                case .didWake: await director.didWake()
                }
            }
        }
        Task { await director.start() }
    }

    private func take(_ new: DirectorState) {
        let old = state
        state = new
        if let now = new.recording {
            recording = now
            // Without a folder there is nothing to write into: it is not there yet, or nothing was recorded.
            if let id = now.meeting, let files = try? director.store.files(id) { notes.open(files.notes) } else { notes.close() }
            // It may stop by itself, and a meeting without any sound is only kept when there are notes in it.
            if now.phase == .stopping { notes.save() }
        } else if case .starting(let title) = new.phase {
            // What is typed from now on is about the new meeting, not about the one before.
            if recording.phase != .starting {
                notes.close()
                recording = RecordingState()
                recording.phase = .starting
            }
            if recording.title != title { recording.title = title }
        } else if recording.meeting == nil {
            if recording.phase != .idle { recording = RecordingState() }
        } else if case .question = new.phase, recording.phase != .stopped {
            // The next call asks while the last words of this one may still be written down.
            if recording.phase != .stopping {
                notes.save()
                recording.phase = .stopping
            }
        } else if recording.phase != .stopped {
            recording.phase = .stopped
            // Without any sound it was thrown away with its folder. The state that says so may have been skipped.
            if let id = recording.meeting, let files = try? director.store.files(id),
               !FileManager.default.fileExists(atPath: files.folder.path) {
                notes.close()
                recording = RecordingState()
            }
        }
        if new.isRecording || new.work != nil {
            power.keepAwake("A meeting is being recorded or summarised")
        } else {
            power.letSleep()
        }
        changed?(old)
    }

    // MARK: what the owner does

    func startRecording() { Task { await director.startRecording() } }
    func stopRecording() {
        // First: a meeting without any sound is only kept when there are notes in it.
        notes.save()
        Task { await director.stopRecording() }
    }

    func answer(_ question: CallWatcher.Question, _ answer: CallWatcher.Answer) {
        Task {
            let wasOpen = await director.answer(question.id, answer)
            // The question went away just before the click. Whoever wants notes still wants them.
            if !wasOpen, answer == .yes { await director.startRecording() }
        }
    }

    func answer(_ question: CallWatcher.StopQuestion, stop: Bool) {
        notes.save()
        Task { await director.answerStop(question.id, stop: stop) }
    }

    func summarise(_ id: MeetingID) { Task { await director.summarise(id) } }
    func dismissTroubles() { Task { await director.dismissTroubles() } }
    @discardableResult
    func change(_ edit: @escaping @Sendable (inout MeetingSettings) -> Void) -> Task<Void, Never> {
        let director = director
        return Task { await director.change(edit) }
    }

    // MARK: files

    /// The newest meetings that are not being recorded. `meeting` is nil where its facts cannot be read.
    func lastMeetings() -> [(id: MeetingID, meeting: Meeting?)] {
        let store = director.store
        let newest = ((try? store.ids()) ?? []).prefix(6).map { (id: $0, meeting: try? store.load($0)) }
        return Array(newest.filter { $0.meeting?.state != .recording }.prefix(5))
    }

    /// Opens the summary, else the transcript, else the folder.
    func open(_ id: MeetingID) {
        guard let files = try? director.store.files(id) else { return }
        guard FileManager.default.fileExists(atPath: files.folder.path) else { return tell("This meeting is not there any more", files.folder.path) }
        let texts = [files.summary, files.transcriptText]
        let best = texts.first { FileManager.default.fileExists(atPath: $0.path) }
        if let best, NSWorkspace.shared.open(best) { return }
        NSWorkspace.shared.activateFileViewerSelecting([files.folder])
    }

    func openLibrary() {
        let root = director.store.root
        do {
            // Before the first meeting there is no folder yet.
            try SafeFile.makeFolder(root)
            if !NSWorkspace.shared.open(root) { tell("The folder of the meetings cannot be opened", root.path) }
        } catch {
            tell("The folder of the meetings is not there", "\(root.path): \(error.localizedDescription)")
        }
    }

    private func tell(_ what: String, _ why: String) {
        let alert = NSAlert()
        alert.messageText = what
        alert.informativeText = why
        NSApplication.shared.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func openSettingsFile() {
        let file = settingsFile.url, director = director
        Task {
            // There is none until something was changed for the first time.
            if !FileManager.default.fileExists(atPath: file.path) { await director.change { _ in } }
            if !NSWorkspace.shared.open(file) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
        }
    }
}

extension DirectorState {
    /// From the yes until the last words are written down.
    var isRecording: Bool {
        switch phase {
        case .starting, .recording, .stopQuestion: return true
        case .idle, .question: return false
        }
    }

    /// Whether there is something to stop. A recording that writes down its last words is over already.
    var canStop: Bool {
        if case .starting = phase { return true }
        return recording?.phase == .recording
    }

    var recording: RecordingState? {
        switch phase {
        case .recording(let recording), .stopQuestion(_, until: _, let recording): return recording
        case .idle, .question, .starting: return nil
        }
    }

    /// What happens now, in one line.
    var says: String {
        switch phase {
        case .idle: return "Waiting for a call"
        case .question(let question, until: _): return "Take notes of \(quoted(question.context.suggestedTitle))?"
        case .starting(let title): return "Starting to record \(quoted(title))"
        case .stopQuestion(_, until: _, let recording): return "Is the call \(quoted(recording.title)) over?"
        case .recording(let recording):
            if recording.phase == .stopping { return "Writing down the last words of \(quoted(recording.title))" }
            return "Recording \(quoted(recording.title)), \(MeetingKit.clock(recording.elapsed))"
        }
    }
}

/// A title as part of a sentence. Whoever sent the invitation wrote it, so it may be long or have several lines.
func quoted(_ title: String) -> String {
    let line = title.split(whereSeparator: \.isNewline).joined(separator: " ")
    let short = line.count > 45 ? String(line.prefix(44)) + "\u{2026}" : line
    return "\u{201C}\(short)\u{201D}"
}

/// The Mac's calendar once the owner has allowed it. Without the permission it is empty and not a fault every five
/// minutes: the menu and the settings say that it is missing.
struct AllowedCalendar: CalendarSource {
    private let calendar = MacCalendar { JoinLink.find(url: $0, location: $1, notes: $2)?.url }

    var changes: AsyncStream<Void> { calendar.changes }

    func events(from: Date, to: Date) async throws -> [CalendarEvent] {
        guard Permission.calendar.state == .granted else { return [] }
        return try await calendar.events(from: from, to: to)
    }
}
#endif
