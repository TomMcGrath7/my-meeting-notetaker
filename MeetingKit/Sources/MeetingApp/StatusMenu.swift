#if os(macOS)
import AppKit
import MeetingKit
import MeetingMac

/// The item in the menu bar. Its menu is made anew each time it opens.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let model: AppModel
    private let item: NSStatusItem
    private let showWindow: @MainActor () -> Void
    private let showSettings: @MainActor () -> Void
    /// Kept, because the time in it goes on while the menu is open.
    private var stateLine: NSMenuItem?
    private var symbol = ""

    init(model: AppModel, showWindow: @escaping @MainActor () -> Void, showSettings: @escaping @MainActor () -> Void) {
        self.model = model
        self.showWindow = showWindow
        self.showSettings = showSettings
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        item.button?.imagePosition = .imageLeading
        // Figures of one width: otherwise everything beside the running time moves with it.
        item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        update()
    }

    /// At every change of the state, several times a second in a call.
    func update() {
        let state = model.state, says = state.says
        stateLine?.title = says
        guard let button = item.button else { return }
        let new = Self.symbol(state)
        if new != symbol {
            symbol = new
            button.image = NSImage(systemSymbolName: new, accessibilityDescription: "Meetings")
        }
        let time = state.canStop ? state.recording.map { MeetingKit.clock($0.elapsed) } ?? "" : ""
        if button.title != time { button.title = time }
        if button.toolTip != says {
            button.toolTip = says
            button.setAccessibilityLabel("Meetings: \(says)")
        }
    }

    private static func symbol(_ state: DirectorState) -> String {
        switch state.phase {
        case .question, .stopQuestion: return "questionmark.circle"
        case .starting, .recording: return "record.circle"
        case .idle: return state.troubles.isEmpty ? "waveform" : "exclamationmark.triangle"
        }
    }

    // MARK: the menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let model = model
        let state = model.state

        let line = NSMenuItem(title: state.says, action: nil, keyEquivalent: "")
        stateLine = line
        menu.addItem(line)
        if let work = state.work {
            menu.addItem(NSMenuItem(title: "Summary of \(quoted(work.meeting.rawValue)): \(work.says)", action: nil, keyEquivalent: ""))
        }
        if !state.troubles.isEmpty {
            let count = state.troubles.count
            add(menu, count == 1 ? "Show the Problem\u{2026}" : "Show \(count) Problems\u{2026}", showWindow)
        }
        if Permission.microphone.state != .granted { add(menu, "Allow the Microphone\u{2026}", showSettings) }
        menu.addItem(.separator())

        switch state.phase {
        case .question(let question, until: _):
            add(menu, "Take Notes", key: "r") { model.answer(question, .yes) }
            add(menu, "Not Now") { model.answer(question, .notNow) }
        case .stopQuestion(let question, until: _, _):
            add(menu, "Stop Recording", key: "r") { model.answer(question, stop: true) }
            add(menu, "Go On Recording") { model.answer(question, stop: false) }
        case .idle, .starting, .recording:
            if state.canStop {
                add(menu, "Stop Recording", key: "r") { model.stopRecording() }
            } else {
                add(menu, "Start Recording", key: "r") { model.startRecording() }
            }
        }
        add(menu, "Show the Live Window", key: "l", showWindow)
        menu.addItem(.separator())

        addMeetings(menu, state)
        add(menu, "Open the Folder of All Meetings", key: "o") { model.openLibrary() }
        menu.addItem(.separator())
        add(menu, "Settings\u{2026}", key: ",", showSettings)
        add(menu, "Quit Meetings", key: "q") { NSApplication.shared.terminate(nil) }
    }

    private func addMeetings(_ menu: NSMenu, _ state: DirectorState) {
        let model = model
        let last = model.lastMeetings()
        guard !last.isEmpty else { return }
        menu.addItem(.sectionHeader(title: "Last Meetings"))
        for (id, meeting) in last {
            let title = meeting.map { "\(quoted($0.title)), \($0.start.formatted(date: .abbreviated, time: .shortened))" }
            add(menu, title ?? id.rawValue) { model.open(id) }
        }
        // Ollama was not running, or no model was chosen: when that is put right, this makes up for it.
        let missing = last.first { $0.meeting != nil && $0.meeting?.madeBy["summary"] == nil }
        if let missing, let title = missing.meeting?.title, state.work?.meeting != missing.id {
            add(menu, "Write the Summary of \(quoted(title))") { model.summarise(missing.id) }
        }
        menu.addItem(.separator())
    }

    // MARK: items that run a closure

    /// A menu item can only hold an object.
    private final class Click {
        let run: @MainActor () -> Void
        init(_ run: @escaping @MainActor () -> Void) { self.run = run }
    }

    private func add(_ menu: NSMenu, _ title: String, key: String = "", _ run: @escaping @MainActor () -> Void) {
        let item = NSMenuItem(title: title, action: #selector(clicked(_:)), keyEquivalent: key)
        item.target = self
        item.representedObject = Click(run)
        menu.addItem(item)
    }

    @objc private func clicked(_ sender: NSMenuItem) { (sender.representedObject as? Click)?.run() }
}
#endif
