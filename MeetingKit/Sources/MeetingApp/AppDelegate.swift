#if os(macOS)
import AppKit
import MeetingKit

/// Starts everything, passes each new state on, and ends a recording properly before the app quits.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let shared = AppDelegate()

    private let model = AppModel()
    private var menu: StatusMenu?
    private var question: QuestionPanel?
    private var live: LiveWindow?
    private var settings: SettingsWindow?
    private var isQuitting = false
    /// While a question about quitting is open.
    private var isAsking = false
    private var startsAgain = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.mainMenu = Self.mainMenu()
        let live = LiveWindow(model: model)
        self.live = live
        let settings = SettingsWindow(model: model)
        self.settings = settings
        menu = StatusMenu(model: model, showWindow: { live.show() }, showSettings: { settings.show() })
        question = QuestionPanel(model: model)
        model.changed = { [weak self] old in self?.changed(from: old) }
        model.start()
        settings.showAtFirstStart()
    }

    /// Opened again while it runs: perhaps the notch of the screen hides the item in the menu bar.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // While it still writes down the last words: then a new copy starts as soon as this one is done.
        if isQuitting { startsAgain = true } else { settings?.show() }
        return false
    }

    private func changed(from old: DirectorState) {
        menu?.update()
        live?.update(from: old)
        question?.update()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isQuitting { return .terminateLater }
        if isAsking {
            sender.activate(ignoringOtherApps: true)
            return .terminateCancel
        }
        isAsking = true
        defer { isAsking = false }
        if !model.notes.save() {
            let alert = NSAlert()
            alert.messageText = "Your notes are not saved"
            alert.informativeText = "If you quit now, they are lost. They are in the live window: copy them to another place first."
            alert.addButton(withTitle: "Go Back")
            alert.addButton(withTitle: "Quit Without Them")
            sender.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertSecondButtonReturn else {
                live?.show()
                return .terminateCancel
            }
        }
        if model.state.canStop {
            let alert = NSAlert()
            alert.messageText = "A meeting is being recorded"
            alert.informativeText = "If you quit now, the recording ends here. What was recorded is kept."
            alert.addButton(withTitle: "Stop and Quit")
            alert.addButton(withTitle: "Go On Recording")
            sender.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        isQuitting = true
        OnlyCopy.willEnd()
        model.notes.lock()
        let change = settings?.save(), model = model
        Task {
            await change?.value
            // Up to half a minute, for the last words.
            await model.director.quit()
            // The new copy waits until this one has ended.
            if startsAgain {
                _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-n", Bundle.main.bundlePath])
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Never seen, since the app has no menus of its own at the top. But copy, paste and close by the keyboard are
    /// looked up in here.
    private static func mainMenu() -> NSMenu {
        let app = NSMenu(title: "Meetings")
        app.addItem(withTitle: "Quit Meetings", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let bar = NSMenu()
        for menu in [app, edit, window] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            bar.addItem(item)
        }
        return bar
    }
}
#endif
