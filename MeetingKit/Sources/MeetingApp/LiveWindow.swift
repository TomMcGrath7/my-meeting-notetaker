#if os(macOS)
import AppKit
import MeetingKit
import SwiftUI

/// The window at the side during a call: the time, how loud both sides are, what is wrong, the transcript as it comes,
/// and the owner's own notes. It stays on top, never takes the keyboard by itself, and closing it stops nothing.
@MainActor
final class LiveWindow: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var panel: NSPanel?
    /// The recordings it has opened for. Whoever closes it is left alone until the next one.
    private var openedFor = Set<MeetingID>()

    init(model: AppModel) {
        self.model = model
        super.init()
    }

    func update(from old: DirectorState) {
        let state = model.state
        if let id = state.recording?.meeting, openedFor.insert(id).inserted { show() }
        // A recording that never began or broke off must not go unnoticed.
        if old.isRecording, state.troubles.contains(where: { !old.troubles.contains($0) }) { show() }
    }

    func show() {
        let panel = panel ?? make()
        self.panel = panel
        panel.orderFrontRegardless()
    }

    private func make() -> NSPanel {
        let size = NSSize(width: 340, height: 620)
        let panel = KeyboardPanel(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        let view = FirstClickView(rootView: LiveView(model: model, notes: model.notes))
        // The owner decides about the size, not the text in it.
        view.sizingOptions = []
        panel.title = "Meetings"
        panel.contentView = view
        panel.contentMinSize = NSSize(width: 280, height: 420)
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if !panel.setFrameUsingName("LiveWindow"), let area = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width - 16, y: area.midY - panel.frame.height / 2))
        }
        panel.setFrameAutosaveName("LiveWindow")
        return panel
    }

    func windowWillClose(_ notification: Notification) { model.notes.save() }
}

/// Copy, paste and close by the keyboard also while another app is in front: its menus are at the top then, not ours.
private final class KeyboardPanel: NSPanel {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard isKeyWindow, !NSApplication.shared.isActive, let menu = NSApplication.shared.mainMenu else { return false }
        // Not the first menu: whoever presses Cmd-Q then means the app whose menus are at the top.
        return menu.items.dropFirst().contains { $0.submenu?.performKeyEquivalent(with: event) == true }
    }
}

private struct LiveView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var notes: Notes

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LiveHeader(model: model)
            if model.recording.phase == .recording {
                LevelView(name: "You", level: model.recording.levels[.me] ?? 0)
                LevelView(name: "Others", level: model.recording.levels[.them] ?? 0)
            }
            ProblemsView(model: model)
            if let hint {
                Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            TranscriptView(meeting: model.recording.meeting, lines: model.recording.lines, open: model.recording.open)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            NotesView(notes: notes)
        }
        .padding(12)
    }

    /// Why no text comes, when that is so.
    private var hint: String? {
        guard model.recording.phase == .recording else { return nil }
        switch model.recording.live {
        case .off: return "No live engine is set up, so no text comes during the call. The sound is recorded."
        case .loading: return "The live engine is loading. What is said now is written down in a moment."
        case .listening: return nil
        case .failed(let why): return "No more text comes in this call, but the sound is recorded: \(why)"
        }
    }
}

private struct LiveHeader: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !model.recording.title.isEmpty {
                Text(model.recording.title).font(.headline).lineLimit(2)
            }
            HStack {
                Text(status).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if model.state.canStop {
                    Button("Stop Recording") { model.stopRecording() }
                } else {
                    Button("Start Recording") { model.startRecording() }
                }
            }
            if model.recording.phase == .stopped, let id = model.recording.meeting {
                Button("Open This Meeting") { model.open(id) }
            }
            if let work = model.state.work {
                Text("Summary of \(quoted(work.meeting.rawValue)): \(work.says)").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var status: String {
        if case .starting = model.state.phase { return "Starting\u{2026}" }
        let time = MeetingKit.clock(model.recording.elapsed)
        switch model.recording.phase {
        case .idle, .starting: return "Waiting for a call"
        case .recording: return "Recording, \(time)"
        case .stopping: return "Writing down the last words\u{2026}"
        case .stopped: return "Over after \(time)"
        }
    }
}

private struct LevelView: View {
    let name: String
    /// 0 to 1, as `RecordingState` has it.
    let level: Double

    var body: some View {
        HStack {
            Text(name).font(.caption).frame(width: 50, alignment: .leading)
            ProgressView(value: shown)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var spoken: String { level > 0 ? "\(name): sound" : "\(name): silence" }

    /// Speech is a small part of the whole range, so the bar goes by decibels: from 60 below the loudest up to that.
    private var shown: Double { min(1, max(0, 1 + 20 * log10(max(level, 0.000_001)) / 60)) }
}

/// What is wrong now, and what went wrong before. The second kind stays until the owner has read it.
private struct ProblemsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ForEach(model.recording.warnings, id: \.self) { ProblemView(text: $0) }
        ForEach(model.state.troubles, id: \.self) { ProblemView(text: $0) }
        if !model.state.troubles.isEmpty {
            Button("Remove These Messages") { model.dismissTroubles() }
        }
    }
}

struct ProblemView: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .lineLimit(6)
            .fixedSize(horizontal: false, vertical: true)
            .help(text)
    }
}

private struct NotesView: View {
    @ObservedObject var notes: Notes

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Your notes").font(.caption)
            TextEditor(text: $notes.text)
                .font(.body)
                .frame(height: 110)
                .border(.separator)
                // Notes that found no file can still be copied.
                .disabled(notes.isLocked || (!notes.isOpen && notes.text.isEmpty))
                .accessibilityLabel("Your notes")
            if let problem = notes.problem { ProblemView(text: problem) }
        }
    }
}
#endif
