import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Where every file of one meeting is. The names are the format: other programs read them.
public struct MeetingFiles: Sendable, Equatable {
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    /// The facts: title, times, people, what made the text, what went wrong.
    public var facts: URL { folder.appendingPathComponent("meeting.json") }
    /// The transcript that counts, one JSON line per spoken line.
    public var transcript: URL { folder.appendingPathComponent("transcript.jsonl") }
    /// The same transcript for reading. Made from `transcript`; edits here are not read back.
    public var transcriptText: URL { folder.appendingPathComponent("transcript.md") }
    /// What was shown while the call ran, kept after the careful transcript has replaced it.
    public var liveTranscript: URL { folder.appendingPathComponent("transcript.live.jsonl") }
    public var summary: URL { folder.appendingPathComponent("summary.md") }
    /// What the owner typed. Only the notes field of the live window writes to it after it was created.
    public var notes: URL { folder.appendingPathComponent("notes.md") }
    public var audioFolder: URL { folder.appendingPathComponent("audio", isDirectory: true) }
    public func audio(_ channel: AudioChannel) -> URL { audioFolder.appendingPathComponent("\(channel.rawValue).wav") }
}

public enum StoreError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case badID(String)
    case noSuchMeeting(String)
    case unreadable(String, reason: String)
    case newerFormat(String, Int)

    public var description: String {
        switch self {
        case .badID(let id): return "\"\(id)\" is not the name of a meeting."
        case .noSuchMeeting(let id): return "There is no meeting called \"\(id)\"."
        case .unreadable(let id, let reason): return "The meeting \"\(id)\" cannot be read: \(reason)"
        case .newerFormat(let id, let n):
            return "The meeting \"\(id)\" was written by a newer version (format \(n)). Update this app."
        }
    }
    public var errorDescription: String? { description }
}

/// All meetings, as plain folders: `<root>/2026/2026-12-24 14.00 Weekly sync/`. There is no database
/// behind it: what is in the folders is the truth, and any program may read it at any time.
public struct MeetingStore: Sendable {
    public let root: URL
    private let timeZone: TimeZone

    public init(root: URL, timeZone: TimeZone = .current) {
        self.root = root.standardizedFileURL
        self.timeZone = timeZone
    }

    /// `MEETINGS_HOME` when set, else `~/Meetings`.
    public static func defaultRoot(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let set = environment["MEETINGS_HOME"], !set.isEmpty {
            return URL(fileURLWithPath: (set as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Meetings", isDirectory: true)
    }

    // MARK: names

    /// `2026-12-24 14.00 Weekly sync`. Local time, since that is how the owner remembers the meeting.
    static func name(for title: String, start: Date, timeZone: TimeZone) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: start)
        func pad(_ n: Int?, _ width: Int) -> String {
            let s = String(n ?? 0)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        let stamp = "\(pad(c.year, 4))-\(pad(c.month, 2))-\(pad(c.day, 2)) \(pad(c.hour, 2)).\(pad(c.minute, 2))"
        let clean = safeTitle(title)
        return clean.isEmpty ? stamp : "\(stamp) \(clean)"
    }

    /// A title as part of a folder name: nothing a file system or a shell trips over, and short enough.
    /// Names may be 255 bytes, and some disks write "\u{e9}" as two characters: so that length counts.
    static func safeTitle(_ title: String) -> String {
        var out = ""
        for ch in title.precomposedStringWithCanonicalMapping {
            let bad = ch.unicodeScalars.contains {
                "/\\:*?\"<>|".unicodeScalars.contains($0) || $0.properties.generalCategory == .control
                    || $0.properties.generalCategory == .format || $0.value == 0x2028 || $0.value == 0x2029
            }
            if bad || ch.isWhitespace {
                if !out.hasSuffix(" ") { out.append(" ") }
            } else {
                out.append(ch)
            }
        }
        while out.decomposedStringWithCanonicalMapping.utf8.count > 120 { out.removeLast() }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    /// An id comes from outside (a command line, an agent), so it must not be able to name anything
    /// but a meeting folder.
    static func isValid(_ id: MeetingID) -> Bool {
        let s = Array(id.rawValue.utf8)
        // In bytes, as the disk sees them: with an accent behind it a slash is another character for Swift.
        guard s.count >= 16, s.count <= 255, !s.contains(UInt8(ascii: "/")), !s.contains(0) else { return false }
        let shape = Array("dddd-dd-dd dd.dd".utf8)
        for (i, want) in shape.enumerated() {
            let isDigit = s[i] >= 48 && s[i] <= 57
            if want == UInt8(ascii: "d") ? !isDigit : s[i] != want { return false }
        }
        return s.count == 16 || s[16] == UInt8(ascii: " ")
    }

    public func files(_ id: MeetingID) throws -> MeetingFiles {
        guard Self.isValid(id) else { throw StoreError.badID(id.rawValue) }
        return MeetingFiles(folder: root
            .appendingPathComponent(String(id.rawValue.prefix(4)), isDirectory: true)
            .appendingPathComponent(id.rawValue, isDirectory: true))
    }

    // MARK: meetings

    /// Makes the folder and `meeting.json`. Two meetings in the same minute with the same title get
    /// " 2", " 3" behind the name.
    public func create(title: String, start: Date, context: CallContext? = nil) throws -> Meeting {
        // Whole seconds: that is what the file keeps.
        let start = Date(timeIntervalSince1970: start.timeIntervalSince1970.rounded(.down))
        let base = Self.name(for: title, start: start, timeZone: timeZone)
        let year = root.appendingPathComponent(String(base.prefix(4)), isDirectory: true)
        try SafeFile.makeFolder(year)
        for n in 1...999 {
            let id = MeetingID(n == 1 ? base : "\(base) \(n)")
            let files = try files(id)
            // Refused when the name is taken, so two programs can never share a folder.
            guard try SafeFile.alone(in: year, { try SafeFile.makeNewFolder(files.folder) }) else { continue }
            let shown = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let meeting = Meeting(id: id, title: shown.isEmpty ? "Meeting" : shown, start: start,
                                  app: context?.app, calendarEventID: context?.event?.id,
                                  people: context?.event?.guests ?? [])
            do {
                try SafeFile.makeFolder(files.audioFolder)
                try save(meeting)
            } catch {
                // Not even started: an empty folder would only take the name.
                try? FileManager.default.removeItem(at: files.folder)
                throw error
            }
            // The names of new folders have to survive a power cut as well.
            SafeFile.syncFolder(year)
            SafeFile.syncFolder(root)
            return meeting
        }
        throw FileProblem(sentence: "There are already 999 meetings called \"\(base)\".")
    }

    public func load(_ id: MeetingID) throws -> Meeting {
        let files = try files(id)
        guard FileManager.default.fileExists(atPath: files.facts.path) else {
            throw StoreError.noSuchMeeting(id.rawValue)
        }
        do {
            var m = try Self.decoder.decode(Meeting.self, from: Data(contentsOf: files.facts))
            // The folder's name is the id, also after somebody copied or renamed the folder.
            m.id = Self.nameOnDisk(id, files.folder)
            return m
        } catch {
            try checkFormat(id)
            throw StoreError.unreadable(id.rawValue, reason: Self.reason(error))
        }
    }

    /// A Mac finds "weekly sync" also when the folder is called "Weekly sync". The name on the disk counts.
    static func nameOnDisk(_ id: MeetingID, _ folder: URL) -> MeetingID {
        #if canImport(Darwin)
        let real = try? folder.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
        return spelled(id, as: real.map { ($0 as NSString).lastPathComponent })
        #else
        return id
        #endif
    }

    /// `real` when it is the same name in capitals or small letters. Another name is the target of a link.
    static func spelled(_ id: MeetingID, as real: String?) -> MeetingID {
        guard let real, real.caseInsensitiveCompare(id.rawValue) == .orderedSame else { return id }
        return MeetingID(real)
    }

    /// Writes `meeting.json` as given. To change something, use `update`: it cannot undo what somebody
    /// else wrote in the meantime. Keys this version does not know, written by a newer one or by hand, stay.
    public func save(_ meeting: Meeting) throws { try alone(meeting.id) { try write(meeting) } }

    /// Reads, changes and writes the facts, while nobody else does. `change` must not change a meeting
    /// through the store itself: that would wait for its own end, and is refused. In a meeting of another year
    /// it is not refused, but two programs that do so can wait for each other for ever.
    @discardableResult
    public func update(_ id: MeetingID, _ change: (inout Meeting) -> Void) throws -> Meeting {
        try alone(id) { try changed(id, change) }
    }

    private func changed(_ id: MeetingID, _ change: (inout Meeting) -> Void) throws -> Meeting {
        var m = try load(id)
        let real = m.id
        change(&m)
        m.id = real
        try write(m)
        return m
    }

    private func write(_ meeting: Meeting) throws {
        let id = meeting.id.rawValue
        guard meeting.format <= Meeting.currentFormat else { throw StoreError.newerFormat(id, meeting.format) }
        guard var new = try JSONSerialization.jsonObject(with: Self.encoder.encode(meeting)) as? [String: Any] else {
            throw StoreError.unreadable(id, reason: "the facts are not an object")
        }
        if let old = try rawFacts(meeting.id) {
            try checkFormat(meeting.id)
            for (key, value) in old where new[key] == nil && !Self.knownKeys.contains(key) { new[key] = value }
            let rows = old["people"] as? [[String: Any]] ?? []
            let addresses = Set(meeting.people.compactMap(\.email))
            new["people"] = meeting.people.map { person -> [String: Any] in
                // By name only when the address there is nobody else's: two people can be called Alex.
                var row = rows.first { person.email != nil && $0["email"] as? String == person.email }
                    ?? rows.first {
                        $0["name"] as? String == person.name && !addresses.contains($0["email"] as? String ?? "")
                    } ?? [:]
                row["name"] = person.name
                row["email"] = person.email
                return row
            }
        }
        let data = try JSONSerialization.data(withJSONObject: new,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try SafeFile.write(data + Data("\n".utf8), to: try files(meeting.id).facts)
    }

    /// `meeting.json` as it is, nil when there is none. One that cannot be read is an error and not nil:
    /// writing over it would lose what it holds.
    private func rawFacts(_ id: MeetingID) throws -> [String: Any]? {
        let url = try files(id).facts
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let facts = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw StoreError.unreadable(id.rawValue, reason: "meeting.json is damaged or cannot be opened") }
        return facts
    }

    /// Files of a newer format may be read, never written.
    private func checkFormat(_ id: MeetingID) throws {
        if let format = try rawFacts(id)?["format"] as? Int, format > Meeting.currentFormat {
            throw StoreError.newerFormat(id.rawValue, format)
        }
    }

    /// Runs `work` while no other part of this app and no other program changes a meeting. The lock is on
    /// the folder of the year, for a moment only; the folder of a meeting is locked while it is recorded.
    private func alone<T>(_ id: MeetingID, _ work: () throws -> T) throws -> T {
        try SafeFile.alone(in: files(id).folder.deletingLastPathComponent(), work)
    }

    /// A store inside this one that `list` does not show, to make meetings in that nobody may see half done.
    func hidden(_ name: String) -> MeetingStore {
        MeetingStore(root: root.appendingPathComponent(".\(name)", isDirectory: true), timeZone: timeZone)
    }

    /// Takes over a finished meeting from a hidden store, in one step: whoever looks sees all of it or nothing.
    func takeOver(_ id: MeetingID, from hidden: MeetingStore) throws -> MeetingID {
        let from = try hidden.files(id).folder, year = try files(id).folder.deletingLastPathComponent()
        try SafeFile.makeFolder(year)
        for n in 1...999 {
            let new = MeetingID(n == 1 ? id.rawValue : "\(id.rawValue) \(n)"), to = try files(new).folder
            // `create` takes its names under the same lock, so nobody gets this one in between.
            let isMoved = try SafeFile.alone(in: year) { () -> Bool in
                if FileManager.default.fileExists(atPath: to.path) { return false }
                let (done, code) = SafeFile.call(from, to) { rename($0, $1) }
                if done != 0, code == EEXIST || code == ENOTEMPTY { return false }
                guard done == 0 else { throw FileProblem("cannot move the meeting to", to, errno: code) }
                return true
            }
            guard isMoved else { continue }
            SafeFile.syncFolder(year)
            SafeFile.syncFolder(root)
            // The id in the file is the name of the folder.
            if n > 1 { _ = try? update(new) { _ in } }
            return new
        }
        throw FileProblem(sentence: "There are already 999 meetings called \"\(id.rawValue)\".")
    }

    /// Every meeting, newest first. A folder that cannot be read is named in `broken`, not skipped.
    public func list() throws -> (meetings: [Meeting], broken: [StoreError]) {
        var (ids, broken) = try scan()
        var meetings: [Meeting] = []
        for id in ids {
            do { meetings.append(try load(id)) } catch let e as StoreError {
                // A folder without facts is not a meeting (yet): somebody else's folder, or one being made.
                if case .noSuchMeeting = e { continue }
                broken.append(e)
            }
        }
        meetings.sort { ($0.start, $0.id.rawValue) > ($1.start, $1.id.rawValue) }
        return (meetings, broken)
    }

    /// The names only, newest first, without opening a file.
    public func ids() throws -> [MeetingID] { try scan().ids }

    /// `strays` are meetings whose folder was renamed or moved so that it is no longer found by its name.
    private func scan() throws -> (ids: [MeetingID], strays: [StoreError]) {
        let fm = FileManager.default
        func isFolder(_ url: URL) -> Bool {
            var folder: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue
        }
        guard fm.fileExists(atPath: root.path) else { return ([], []) }
        var ids: [MeetingID] = [], strays: [StoreError] = []
        for year in try fm.contentsOfDirectory(atPath: root.path) where year.count == 4 && Int(year) != nil {
            let folder = root.appendingPathComponent(year, isDirectory: true)
            guard isFolder(folder) else { continue }
            for name in try fm.contentsOfDirectory(atPath: folder.path) where !name.hasPrefix(".") {
                let inside = folder.appendingPathComponent(name, isDirectory: true)
                if Self.isValid(MeetingID(name)), name.hasPrefix(year) {
                    if isFolder(inside) { ids.append(MeetingID(name)) }
                } else if fm.fileExists(atPath: MeetingFiles(folder: inside).facts.path) {
                    strays.append(.unreadable("\(year)/\(name)", reason: "its folder must be called like "
                        + "\"2026-12-24 14.00 Any title\" and lie in the folder of that year. Rename it."))
                }
            }
        }
        return (ids.sorted { $0.rawValue > $1.rawValue }, strays)
    }

    // MARK: transcript

    /// Opens the transcript for adding lines while the call runs. If the app dies, all lines that were
    /// added are there. Until it is closed nobody else can write to the transcript or replace it.
    public func transcriptWriter(_ id: MeetingID) throws -> TranscriptWriter {
        try alone(id) {
            guard try rawFacts(id) != nil else { throw StoreError.noSuchMeeting(id.rawValue) }
            try checkFormat(id)
            let file = try AppendFile(try files(id).transcript, onlyWriter: true)
            // After a crash the last line may be half there. Adding to it would spoil the next one too.
            try file.dropTornLine()
            return TranscriptWriter(file: file)
        }
    }

    /// Repairs a transcript whose app died in the middle of a line.
    static func dropTornLine(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let file = try AppendFile(url, onlyWriter: true)
        try file.dropTornLine()
        try file.syncAndClose()
    }

    /// The lines in order of start. What stands behind the last line end is still being written, or was
    /// cut in half by a crash: it is left out. A bad line before that is an error, since text would be missing without anybody knowing.
    public func transcript(_ id: MeetingID) throws -> [TranscriptLine] {
        let url = try files(id).transcript
        guard FileManager.default.fileExists(atPath: url.path) else {
            _ = try load(id)
            return []
        }
        do { return try Self.parseLines(Data(contentsOf: url)) } catch {
            throw StoreError.unreadable(id.rawValue, reason: "transcript.jsonl: \(Self.reason(error))")
        }
    }

    static func parseLines(_ data: Data) throws -> [TranscriptLine] {
        let decoder = JSONDecoder()
        let end = data.lastIndex(of: UInt8(ascii: "\n")) ?? data.startIndex
        let rows = data[..<end].split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        var lines: [TranscriptLine] = []
        lines.reserveCapacity(rows.count)
        for (i, row) in rows.enumerated() where !row.isEmpty {
            do { lines.append(try decoder.decode(TranscriptLine.self, from: Data(row))) } catch {
                throw FileProblem(sentence: "line \(i + 1) is damaged")
            }
        }
        return lines.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// Puts a better transcript in place of the live one, which is kept as `transcript.live.jsonl`, and
    /// writes the readable version. Lines are numbered anew from 1 in order of start. `madeBy` is written
    /// last: as long as `meeting.json` does not name it, this was not finished and can be done again.
    @discardableResult
    public func replaceTranscript(_ id: MeetingID, with lines: [TranscriptLine], madeBy: String) throws -> [TranscriptLine] {
        let files = try files(id), fm = FileManager.default
        var numbered = lines.sorted { ($0.start, $0.end, $0.id) < ($1.start, $1.end, $1.id) }
        for i in numbered.indices { numbered[i].id = i + 1 }
        var data = Data()
        for line in numbered { data += try TranscriptWriter.encode(line) }
        return try alone(id) {
            let meeting = try load(id)
            try checkFormat(id)
            if fm.fileExists(atPath: files.transcript.path) {
                // Refused while a recording still adds lines: they would go to the file that is replaced here.
                let old = try AppendFile(files.transcript, onlyWriter: true)
                defer { old.letGo() }
                let before = try Data(contentsOf: files.transcript)
                // The same lines: a first try that was cut off after this step. They were never the live ones.
                if before != data, !fm.fileExists(atPath: files.liveTranscript.path) {
                    try SafeFile.write(before, to: files.liveTranscript)
                }
                try SafeFile.write(data, to: files.transcript)
            } else {
                try SafeFile.write(data, to: files.transcript)
            }
            try SafeFile.write(TranscriptText.markdown(meeting, numbered), to: files.transcriptText)
            _ = try changed(id) { $0.madeBy["transcript"] = madeBy }
            return numbered
        }
    }

    /// Writes `transcript.md` again from the lines, for example when a recording stops.
    public func writeTranscriptText(_ id: MeetingID) throws {
        try alone(id) {
            try checkFormat(id)
            try SafeFile.write(TranscriptText.markdown(try load(id), try transcript(id)), to: try files(id).transcriptText)
        }
    }

    // MARK: text files

    /// The text of `summary.md` or `notes.md`; nil when it was not written.
    public func text(at url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    // MARK: coding

    private static let knownKeys: Set<String> = ["format", "id", "title", "start", "end", "state", "app",
                                                 "calendarEventID", "people", "madeBy", "problems", "summaryOf"]

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        // Other languages write fractions of a second as well: "2026-12-24T13:00:00.000Z".
        d.dateDecodingStrategy = .custom { decoder in
            let box = try decoder.singleValueContainer(), text = try box.decode(String.self)
            if let date = (try? Date(text, strategy: .iso8601))
                ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) { return date }
            throw DecodingError.dataCorruptedError(in: box, debugDescription: "not a date")
        }
        return d
    }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }

    static func reason(_ error: Error) -> String {
        switch error {
        case let e as FileProblem: return e.description
        case DecodingError.keyNotFound(let key, _): return "\"\(key.stringValue)\" is missing"
        case DecodingError.typeMismatch(_, let c), DecodingError.valueNotFound(_, let c), DecodingError.dataCorrupted(let c):
            let path = c.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? "it is not valid JSON" : "\"\(path)\" has a wrong value"
        default: return error.localizedDescription
        }
    }
}

/// Adds lines to `transcript.jsonl` while a call runs.
public final class TranscriptWriter: Sendable {
    private let file: AppendFile
    init(file: AppendFile) { self.file = file }

    public func append(_ line: TranscriptLine) throws { try file.append(try Self.encode(line)) }
    public func sync() throws { try file.sync() }
    public func close() throws { try file.syncAndClose() }

    static func encode(_ line: TranscriptLine) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(line) + Data("\n".utf8)
    }
}
