#if os(macOS)
import Combine
import Foundation
import MeetingKit

/// What the owner types during a call, kept in `notes.md` of the meeting: saved a second after the last key.
@MainActor
final class Notes: ObservableObject {
    @Published var text = "" {
        didSet { if text != oldValue { saveSoon() } }
    }
    /// Why the notes are not in the file, as a sentence; nil while all is well.
    @Published private(set) var problem: String?
    /// False until there is a meeting to write for.
    @Published private(set) var isOpen = false
    /// The app quits: what is typed from now on might not be saved any more.
    @Published private(set) var isLocked = false

    private var file: URL?
    /// Whose notes are still in the field because they could not be saved when that meeting was closed.
    private var leftFrom: URL?
    /// What the file held when it was last read or written.
    private var saved = ""
    private var timer: Task<Void, Never>?

    /// Goes over to the notes of another meeting. What its file holds already is shown, and stays.
    func open(_ url: URL) {
        guard url != file else { return }
        close()
        file = url
        do {
            let now = try Self.read(url) ?? ""
            problem = nil
            isOpen = true
            // When their own meeting comes back, `text` and `saved` are still right, and only the saving is left to do.
            if url != leftFrom {
                saved = now
                // Notes of the meeting before come along: better in the wrong place than lost.
                text = text.isEmpty ? now : text + "\n\n" + now
            }
            leftFrom = nil
            if text != saved { saveSoon() }
        } catch {
            problem = "The notes of this meeting cannot be read, so nothing is written to them: \(error.localizedDescription)"
        }
    }

    /// Until the next meeting has its folder there is nothing to write into. Notes that cannot be saved stay in the
    /// field, and come along.
    func close() {
        guard let was = file else { return }
        timer?.cancel()
        let isSaved = save()
        if isOpen, !isSaved { leftFrom = was }
        isOpen = false
        file = nil
        if isSaved {
            text = ""
            problem = nil
        }
    }

    func lock() { isLocked = true }

    /// False when there is something that is not in the file.
    @discardableResult
    func save() -> Bool {
        guard isOpen, let file else { return text.isEmpty }
        guard text != saved else { return true }
        do {
            var new = text
            let now = try Self.read(file) ?? ""
            if !now.isEmpty, now != saved, now != text {
                // Another program wrote to the file in the meantime. Its text goes below ours, so that neither is lost.
                new += "\n" + (now.hasPrefix(saved) ? String(now.dropFirst(saved.count)) : now)
            }
            try SafeFile.write(new, to: file)
            saved = new
            // Only when they change: each of these draws the field anew while the owner types in it.
            if problem != nil { problem = nil }
            if text != new { text = new }
            return true
        } catch {
            problem = "Your notes are not saved. Copy them to another place. \(error.localizedDescription)"
            return false
        }
    }

    private func saveSoon() {
        timer?.cancel()
        guard isOpen else {
            // Copied to another place and taken out of the field: nothing is left to save.
            if text.isEmpty {
                leftFrom = nil
                if file == nil { problem = nil }
            }
            return
        }
        timer = Task { [weak self] in
            // While it fails it is tried again: the disk may be back, or have room again.
            repeat {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            } while self?.save() == false
        }
    }

    /// Nil when there is no file. Throws when there is one that is not plain text: it must not be written over.
    private static func read(_ url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8)
    }
}
#endif
