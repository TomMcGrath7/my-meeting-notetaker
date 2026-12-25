import Foundation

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
    /// What the owner typed. The app creates it once and never writes to it again.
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
            return "The meeting \"\(id)\" was written by a newer version (format \(n)). Update this app to change it."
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

    /// A title as part of a folder name: nothing a file system or a shell trips over, and short enough
    /// that the longest file name inside still fits (names may be 255 bytes).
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
        while out.utf8.count > 120 { out.removeLast() }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    /// An id comes from outside (a command line, an agent), so it must not be able to name anything
    /// but a meeting folder.
    static func isValid(_ id: MeetingID) -> Bool {
        let s = Array(id.rawValue.utf8)
        guard s.count >= 16, s.count <= 200, !id.rawValue.contains("/"), !s.contains(0) else { return false }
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
        try SafeFile.makeFolder(root.appendingPathComponent(String(base.prefix(4)), isDirectory: true))
        for n in 1...999 {
            let id = MeetingID(n == 1 ? base : "\(base) \(n)")
            let files = try files(id)
            do {
                // Fails when the folder exists, so two programs can never share one.
                try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: SafeFile.folderMode])
            } catch {
                if FileManager.default.fileExists(atPath: files.folder.path) { continue }
                throw error
            }
            try SafeFile.makeFolder(files.audioFolder)
            let shown = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let meeting = Meeting(id: id, title: shown.isEmpty ? "Meeting" : shown, start: start,
                                  app: context?.app, calendarEventID: context?.event?.id,
                                  people: context?.event?.guests ?? [])
            try save(meeting)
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
            m.id = id
            return m
        } catch {
            throw StoreError.unreadable(id.rawValue, reason: Self.reason(error))
        }
    }

    /// Writes `meeting.json`. Keys this version does not know, written by a newer one or by hand, stay.
    public func save(_ meeting: Meeting) throws {
        let files = try files(meeting.id)
        guard var new = try JSONSerialization.jsonObject(with: Self.encoder.encode(meeting)) as? [String: Any] else {
            throw StoreError.unreadable(meeting.id.rawValue, reason: "the facts are not an object")
        }
        if let data = try? Data(contentsOf: files.facts),
           let old = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let format = old["format"] as? Int, format > Meeting.currentFormat {
                throw StoreError.newerFormat(meeting.id.rawValue, format)
            }
            for (key, value) in old where new[key] == nil && !Self.knownKeys.contains(key) { new[key] = value }
        }
        let data = try JSONSerialization.data(withJSONObject: new,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try SafeFile.write(data + Data("\n".utf8), to: files.facts)
    }

    /// Reads, changes and writes the facts. One program (the app) changes a meeting at a time.
    @discardableResult
    public func update(_ id: MeetingID, _ change: (inout Meeting) -> Void) throws -> Meeting {
        var m = try load(id)
        change(&m)
        m.id = id
        try save(m)
        return m
    }

    /// Every meeting, newest first. A folder that cannot be read is named in `broken`, not skipped.
    public func list() throws -> (meetings: [Meeting], broken: [StoreError]) {
        var meetings: [Meeting] = [], broken: [StoreError] = []
        for id in try ids() {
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
    public func ids() throws -> [MeetingID] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        var out: [MeetingID] = []
        for year in try fm.contentsOfDirectory(atPath: root.path) where year.count == 4 && Int(year) != nil {
            let folder = root.appendingPathComponent(year, isDirectory: true)
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
                let id = MeetingID(name)
                if Self.isValid(id), name.hasPrefix(year) { out.append(id) }
            }
        }
        return out.sorted { $0.rawValue > $1.rawValue }
    }

    // MARK: transcript

    /// Opens the transcript for adding lines while the call runs. If the app dies, all lines that were
    /// added are there.
    public func transcriptWriter(_ id: MeetingID) throws -> TranscriptWriter {
        let url = try files(id).transcript
        try Self.dropTornLine(url)
        return TranscriptWriter(file: try AppendFile(url))
    }

    /// After a crash the last line may be half there. Adding to it would spoil the next line too.
    static func dropTornLine(_ url: URL) throws {
        guard let data = try? Data(contentsOf: url), let last = data.last, last != UInt8(ascii: "\n") else { return }
        let whole = data.lastIndex(of: UInt8(ascii: "\n")).map { data.distance(from: data.startIndex, to: $0) + 1 } ?? 0
        try SafeFile.write(data.prefix(whole), to: url)
    }

    /// The lines in order of start. A last line cut in half by a crash is left out; a bad line in the
    /// middle is an error, since text would be missing without anybody knowing.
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
        let whole = data.last == UInt8(ascii: "\n")
        let rows = data.split(separator: UInt8(ascii: "\n"))
        var lines: [TranscriptLine] = []
        lines.reserveCapacity(rows.count)
        for (i, row) in rows.enumerated() {
            do { lines.append(try decoder.decode(TranscriptLine.self, from: Data(row))) } catch {
                if i == rows.count - 1 && !whole { break }
                throw FileProblem(sentence: "line \(i + 1) is damaged")
            }
        }
        return lines.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// Puts a better transcript in place of the live one, which is kept as `transcript.live.jsonl`, and
    /// writes the readable version. Lines are numbered anew from 1 in order of start.
    @discardableResult
    public func replaceTranscript(_ id: MeetingID, with lines: [TranscriptLine], madeBy: String) throws -> [TranscriptLine] {
        let files = try files(id), fm = FileManager.default
        var numbered = lines.sorted { ($0.start, $0.end, $0.id) < ($1.start, $1.end, $1.id) }
        for i in numbered.indices { numbered[i].id = i + 1 }
        if fm.fileExists(atPath: files.transcript.path), !fm.fileExists(atPath: files.liveTranscript.path) {
            try fm.copyItem(at: files.transcript, to: files.liveTranscript)
        }
        var data = Data()
        for line in numbered { data += try TranscriptWriter.encode(line) }
        try SafeFile.write(data, to: files.transcript)
        let meeting = try update(id) { $0.madeBy["transcript"] = madeBy }
        try SafeFile.write(TranscriptText.markdown(meeting, numbered), to: files.transcriptText)
        return numbered
    }

    /// Writes `transcript.md` again from the lines, for example when a recording stops.
    public func writeTranscriptText(_ id: MeetingID) throws {
        try SafeFile.write(TranscriptText.markdown(try load(id), try transcript(id)), to: try files(id).transcriptText)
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
        d.dateDecodingStrategy = .iso8601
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
