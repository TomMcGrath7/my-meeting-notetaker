#if os(macOS)
import AppKit
import Combine
import MeetingKit
import MeetingMac
import SwiftUI

/// The few settings most people need, and the first thing a new owner sees. All others are in `settings.json`.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private let form: SettingsForm
    private var window: NSWindow?

    init(model: AppModel) {
        form = SettingsForm(model: model)
        super.init()
    }

    /// Opens by itself once: without the permissions the app records silence.
    func showAtFirstStart() {
        let key = "MeetingApp.settingsWereShown"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        show()
    }

    func show() {
        let window = window ?? make()
        self.window = window
        // Not while it is open: that would undo what is being typed.
        if !window.isVisible { form.load() }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Done when the task that comes back is; nil when there was nothing to save.
    @discardableResult
    func save() -> Task<Void, Never>? { form.saveName() }

    private func make() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 620),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let view = NSHostingView(rootView: SettingsView(form: form))
        view.sizingOptions = []
        window.title = "Meetings Settings"
        window.contentView = view
        window.contentMinSize = NSSize(width: 440, height: 360)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    func windowDidResignKey(_ notification: Notification) { save() }
    func windowWillClose(_ notification: Notification) { save() }
}

/// What the window shows, and where its changes go.
@MainActor
final class SettingsForm: ObservableObject {
    @Published var name = ""
    @Published private(set) var summaryModel = ""
    /// The models that can be chosen, and why there are none.
    @Published private(set) var models: [String] = []
    @Published private(set) var problem: String?
    @Published private(set) var permissions: [Permission: Permission.State] = [:]
    /// The one the owner is being asked for right now.
    @Published private(set) var asking: Permission?

    private let model: AppModel
    private var savedName = ""

    init(model: AppModel) { self.model = model }

    func load() {
        let settings = model.settingsFile.load().settings
        savedName = settings.owner ?? ""
        name = savedName
        summaryModel = settings.summaryModel ?? ""
        lookAtPermissions()
        lookForModels()
    }

    @discardableResult
    func saveName() -> Task<Void, Never>? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != savedName else { return nil }
        savedName = name
        return model.change { $0.owner = name.isEmpty ? nil : name }
    }

    func choose(_ name: String) {
        summaryModel = name
        model.change { $0.summaryModel = name.isEmpty ? nil : name }
    }

    func lookForModels() {
        let named = model.settingsFile.load().settings.summaryServer
        Task {
            do {
                let server = try named.map { try OllamaServer($0) } ?? OllamaServer.fromEnvironment()
                models = try await server.models().filter(\.runsHere).map(\.name).sorted()
                problem = models.isEmpty ? "Ollama has no model yet. Get one in Terminal, for example with: ollama pull qwen3:8b" : nil
            } catch {
                models = []
                problem = error.localizedDescription
            }
            // The chosen one stays in the list also when Ollama does not run or no longer has it.
            if !summaryModel.isEmpty, !models.contains(summaryModel) { models.append(summaryModel) }
        }
    }

    func lookAtPermissions() {
        for permission in Permission.allCases { permissions[permission] = permission.state }
    }

    func ask(for permission: Permission) {
        asking = permission
        Task {
            // Its answer and not `state`: only this knows that the sound of the Mac was not heard.
            permissions[permission] = await permission.request()
            asking = nil
        }
    }

    func openFile() { model.openSettingsFile() }
}

private struct SettingsView: View {
    @ObservedObject var form: SettingsForm

    var body: some View {
        Form {
            Section {
                ForEach(Permission.allCases, id: \.self) { PermissionView(form: form, permission: $0) }
            } header: {
                Text("What macOS must allow")
            }
            Section {
                TextField("Your name", text: $form.name, prompt: Text("Me")).onSubmit { form.saveName() }
            } footer: {
                Text("It stands before what you say in a transcript.").foregroundStyle(.secondary)
            }
            Section {
                Picker("Model for summaries", selection: Binding(get: { form.summaryModel }, set: { form.choose($0) })) {
                    Text("None, no summaries").tag("")
                    ForEach(form.models, id: \.self) { Text($0).tag($0) }
                }
                if let problem = form.problem { ProblemView(text: problem) }
                Button("Look for Models Again") { form.lookForModels() }
            } footer: {
                Text("Summaries are written on this Mac by Ollama, a free program from ollama.com.").foregroundStyle(.secondary)
            }
            Section {
                Button("Open settings.json") { form.openFile() }
            } footer: {
                Text("Everything else is in this file, also the live engine that writes text during a call. "
                    + "What you change in it counts after you quit Meetings and start it again.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        // The owner comes back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            form.lookAtPermissions()
        }
    }
}

private struct PermissionView: View {
    @ObservedObject var form: SettingsForm
    let permission: Permission

    var body: some View {
        let state = form.permissions[permission] ?? .unknown
        VStack(alignment: .leading, spacing: 6) {
            Label("\(name): \(Self.words(state))", systemImage: state == .granted ? "checkmark.circle" : "exclamationmark.circle")
            Text(advice(state)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if state == .notAsked { Button("Allow\u{2026}") { form.ask(for: permission) } }
                if permission == .systemSound { Button("Test the Sound") { form.ask(for: permission) } }
                if state == .denied, let page = permission.settings {
                    Button("Open System Settings") { NSWorkspace.shared.open(page) }
                }
            }
            .disabled(form.asking != nil)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }

    private var name: String {
        switch permission {
        case .microphone: return "Microphone"
        case .systemSound: return "Sound of this Mac"
        case .calendar: return "Calendar"
        }
    }

    private static func words(_ state: Permission.State) -> String {
        switch state {
        case .granted: return "allowed"
        case .denied: return "not allowed"
        case .notAsked: return "not asked yet"
        case .unknown: return "not known"
        }
    }

    private func advice(_ state: Permission.State) -> String {
        if form.asking == permission { return "macOS may be asking you now. Its question can be behind another window." }
        switch (permission, state) {
        case (_, .granted): return permission.reason
        case (.systemSound, .denied):
            return "The test sound was not heard. If macOS has just asked you, test again. \(permission.without) \(permission.howToAllow)"
        case (_, .denied): return "\(permission.without) \(permission.howToAllow)"
        case (.systemSound, _):
            return "macOS does not tell. The test plays a short tick and listens for it; the first time macOS asks you. \(permission.without)"
        default: return "\(permission.reason) \(permission.without)"
        }
    }
}
#endif
