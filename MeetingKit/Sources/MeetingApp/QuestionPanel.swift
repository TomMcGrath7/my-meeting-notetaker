#if os(macOS)
import AppKit
import MeetingKit
import SwiftUI

/// "Do you want to take notes?" and "Is the call over?", at the top right and above everything, also above a call in
/// full screen. It never takes the keyboard by itself: whoever types in the call goes on typing there. After a click on
/// it Return says yes and Escape says no; the same answers are in the menu.
@MainActor
final class QuestionPanel {
    private let model: AppModel
    private var panel: NSPanel?
    private var shown: CallWatcher.QuestionID?

    init(model: AppModel) { self.model = model }

    /// At every change of the state. Only another question changes what is on the screen.
    func update() {
        switch model.state.phase {
        case .question(let question, until: _):
            show(question.id, "Do you want to take notes?", TakeNotesView(model: model, question: question))
        case .stopQuestion(let question, until: let end, let recording):
            show(question.id, "Is the call over?",
                 CallOverView(model: model, question: question, title: recording.title, end: end))
        case .idle, .starting, .recording:
            hide()
        }
    }

    private func hide() {
        panel?.close()
        panel = nil
        shown = nil
    }

    private func show<Content: View>(_ id: CallWatcher.QuestionID, _ title: String, _ content: Content) {
        guard shown != id else { return }
        hide()
        shown = id

        let view = FirstClickView(rootView: content.frame(width: 340))
        let size = view.fittingSize
        // The panel keeps the size it has now. Left alone, the view and the window can chase each other's size.
        view.sizingOptions = []
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = title
        panel.contentView = view
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        // After the line above, which sets a lower one.
        panel.level = .statusBar
        // A panel goes away with its app in the background otherwise, and this app is always there.
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if let area = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - panel.frame.width - 16, y: area.maxY - 16))
        }
        panel.orderFrontRegardless()
        self.panel = panel

        // VoiceOver does not notice a window that comes without the keyboard.
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: "\(title) The answers are in the menu of Meetings in the menu bar.",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

/// In a window without the keyboard the first click would only give it the keyboard, and the button would need a second.
final class FirstClickView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct TakeNotesView: View {
    let model: AppModel
    let question: CallWatcher.Question

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.context.suggestedTitle).font(.headline).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if !about.isEmpty {
                Text(about).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let app = question.app {
                    Menu("More") {
                        Button("Never for \(app.name)") { model.answer(question, .neverForApp) }
                    }
                    .fixedSize()
                }
                Spacer()
                Button("Not Now") { model.answer(question, .notNow) }
                    .keyboardShortcut(.cancelAction)
                Button("Take Notes") { model.answer(question, .yes) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(16)
    }

    /// "Zoom, at 14:00, with Anna, Ben, Chris and 4 more"
    private var about: String {
        let event = question.context.event
        let names = (event?.guests ?? []).map(\.name)
        var parts: [String] = []
        if let app = question.context.app { parts.append(app) }
        if let event { parts.append("at \(event.start.formatted(date: .omitted, time: .shortened))") }
        if !names.isEmpty {
            let more = names.count > 3 ? " and \(names.count - 3) more" : ""
            parts.append("with \(names.prefix(3).joined(separator: ", "))\(more)")
        }
        return parts.joined(separator: ", ")
    }
}

private struct CallOverView: View {
    let model: AppModel
    let question: CallWatcher.StopQuestion
    let title: String
    /// When the recording ends without an answer; nil: it waits for one.
    let end: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Text(why).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let rest {
                HStack(spacing: 4) {
                    Text("The recording ends by itself in")
                    Text(timerInterval: rest, countsDown: true).monospacedDigit()
                }
            } else {
                Text("The recording goes on until you answer.")
            }
            HStack {
                Spacer()
                Button("Go On Recording") { model.answer(question, stop: false) }
                    .keyboardShortcut(.cancelAction)
                Button("Stop Recording") { model.answer(question, stop: true) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(16)
    }

    private var rest: ClosedRange<Date>? {
        let now = Date()
        return end.map { now...max(now, $0) }
    }

    private var why: String {
        switch question.cause {
        case .microphoneFree: return "The app let go of the microphone."
        case .nextCall: return "The next meeting in your calendar seems to have begun. If you stop this one, you are asked about that one."
        case .silence: return "Nothing was heard for a long time."
        case .eventOver: return "The meeting should be over by now, and it is quiet."
        }
    }
}
#endif
