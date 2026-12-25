import Foundation

/// Makes meetings out of the folders that `notetaker.py` wrote: the transcript with its speakers, the notes as the
/// summary, and the sound when it is there.
///
/// The old folders are only read. Each recording is known by its words, so it is brought in once, however often this
/// is run and however often `notetaker.py` was run on it.
public struct ImportOldRuns: Sendable {
    public enum Outcome: Sendable, Equatable {
        case made(MeetingID)
        /// Only looked at.
        case wouldMake
        /// This recording is there already: the id of the meeting, or in a dry run the path of the folder before it.
        case isThere(String)
        case failed(String)
    }

    public struct Run: Sendable, Equatable {
        public var folder: URL
        public var title = ""
        public var start: Date?
        public var lines = 0
        public var hasNotes = false, hasSound = false
        /// What is not certain about it, as sentences. They are in the meeting's `problems` too.
        public var doubts: [String] = []
        public var outcome: Outcome
    }

    /// Under this key in a meeting's `madeBy` stands which recording it came from.
    static let key = "import"
    /// Meetings are put together in this hidden folder beside the others, and moved out when they are whole.
    static let yard = "import"
    /// How deep below the given folder to look.
    static let deepest = 4

    private let store: MeetingStore
    private let timeZone: TimeZone
    private let owner: String?

    /// `timeZone` is where the recordings were made: names of files hold local times. `owner` is left out of the guests.
    public init(store: MeetingStore, owner: String? = nil, timeZone: TimeZone = .current) {
        self.store = store
        self.owner = owner
        self.timeZone = timeZone
    }

    /// Looks for `pipeline.json` in this folder and those below it. Throws only when the folder itself cannot be read;
    /// what is wrong with one run is in its outcome.
    public func run(_ folder: URL, dryRun: Bool = false) throws -> [Run] {
        let found = try Self.folders(folder)
        if found.isEmpty { throw FileProblem(sentence: "There is no output of notetaker.py (pipeline.json) in \(folder.path).") }
        let yard = store.hidden(Self.yard), lock = try dryRun ? nil : Self.open(yard.root)
        defer {
            // The empty folder stays: the lock is on it, and whoever waits for that must find the same one.
            if !dryRun { try? Self.empty(yard.root) }
            withExtendedLifetime(lock) {}
        }
        var known: [String: String] = [:]
        for meeting in try store.list().meetings {
            if let mark = meeting.madeBy[Self.key] { known[mark] = meeting.id.rawValue }
        }
        return found.map { folder in
            var run = Run(folder: folder, outcome: .wouldMake)
            do {
                let old = try read(folder, &run)
                if let there = known[old.mark] {
                    run.outcome = .isThere(there)
                } else if dryRun {
                    known[old.mark] = folder.path
                } else {
                    let id = try make(old, run, in: yard)
                    known[old.mark] = id.rawValue
                    run.outcome = .made(id)
                }
            } catch { run.outcome = .failed(MeetingStore.reason(error)) }
            return run
        }
    }

    /// Empties it too: what is in there was left by an import that was killed.
    private static func open(_ yard: URL) throws -> MeetingLock {
        try SafeFile.makeFolder(yard)
        switch try MeetingLock.take(yard) {
        case .held(let lock), .unsupported(let lock):
            try empty(yard)
            return lock
        case .busy: throw FileProblem(sentence: "Another import is running. Start this one again when that one is done.")
        }
    }

    private static func empty(_ yard: URL) throws {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: yard.path) { try fm.removeItem(at: yard.appendingPathComponent(name)) }
    }

    // MARK: finding

    private static func folders(_ top: URL) throws -> [URL] {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: top.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw FileProblem(sentence: "There is no folder \(top.path).")
        }
        var out: [URL] = []
        func look(_ folder: URL, _ depth: Int) throws {
            if fm.fileExists(atPath: folder.appendingPathComponent("pipeline.json").path) { out.append(folder) }
            guard depth < deepest else { return }
            for name in try fm.contentsOfDirectory(atPath: folder.path).sorted() where !name.hasPrefix(".") {
                let next = folder.appendingPathComponent(name)
                // Not through links: they can lead round in a circle.
                guard (try? fm.attributesOfItem(atPath: next.path)[.type] as? FileAttributeType) == .typeDirectory else { continue }
                // One that may not be read holds up nothing else.
                try? look(next, depth + 1)
            }
        }
        try look(top, 0)
        return out
    }

    // MARK: reading

    /// What of `pipeline.json` is of use here.
    private struct Pipeline: Decodable {
        struct Word: Decodable { var text: String; var start: Double; var end: Double }
        struct Segment: Decodable { var speaker: String; var start: Double; var end: Double; var text: String; var flagged: Bool? }
        var audio: String?
        var words: [Word]?
        var segments: [Segment]?
    }

    private struct Old {
        var mark: String
        var start: Date
        var lines: [TranscriptLine]
        var people: [Person]
        var notes: String?
        var sound: URL?
    }

    private func read(_ folder: URL, _ run: inout Run) throws -> Old {
        let fm = FileManager.default, file = folder.appendingPathComponent("pipeline.json")
        let pipeline: Pipeline
        do { pipeline = try JSONDecoder().decode(Pipeline.self, from: Data(contentsOf: file)) } catch {
            throw FileProblem(sentence: "pipeline.json cannot be read: \(MeetingStore.reason(error)).")
        }
        let (lines, people) = self.lines(pipeline.segments ?? [])
        run.lines = lines.count
        guard !lines.isEmpty else { throw FileProblem(sentence: "pipeline.json holds no transcript.") }

        let audio = URL(fileURLWithPath: pipeline.audio ?? "")
        let name = (pipeline.audio ?? "").isEmpty ? "" : audio.deletingPathExtension().lastPathComponent
        run.title = Self.title(name)
        // A path that is not whole counts from a folder nobody knows any more.
        let start = self.start(name, pipeline.audio?.hasPrefix("/") == true ? audio : nil, folder, file, &run.doubts)
        run.start = start

        let notes = folder.appendingPathComponent("notes.md"), sound = folder.appendingPathComponent("audio.wav")
        let text = try store.text(at: notes).flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
        run.hasNotes = text != nil
        run.hasSound = fm.fileExists(atPath: sound.path)
        if !run.hasSound { run.doubts.append("The sound was not brought in: there is no audio.wav in the old folder.") }
        return Old(mark: Self.mark(pipeline), start: start, lines: lines, people: people, notes: text, sound: run.hasSound ? sound : nil)
    }

    /// `SPEAKER_03` is a voice without a name. They are numbered in the order in which they are first heard.
    private func lines(_ segments: [Pipeline.Segment]) -> ([TranscriptLine], [Person]) {
        var lines: [TranscriptLine] = [], voices: [String] = [], people: [Person] = []
        for s in segments.sorted(by: { $0.start < $1.start }) {
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, s.start.isFinite, s.end.isFinite else { continue }
            var speaker = s.speaker.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if speaker.isEmpty || speaker.uppercased().hasPrefix("SPEAKER_") {
                if !voices.contains(speaker) { voices.append(speaker) }
                speaker = "Speaker \((voices.firstIndex(of: speaker) ?? 0) + 1)"
            } else if speaker != owner, !people.contains(where: { $0.name == speaker }) {
                people.append(Person(name: speaker))
            }
            let start = max(0, s.start)
            lines.append(TranscriptLine(id: lines.count + 1, channel: .mixed, speaker: speaker, start: start, end: max(start, s.end),
                                        text: text, unsure: s.flagged ?? false))
        }
        return (lines, people)
    }

    /// The same for every run on the same recording: later steps change names and texts of the segments, never the words.
    private static func mark(_ pipeline: Pipeline) -> String {
        var all = Data()
        for w in pipeline.words ?? [] { all += Data("\(w.text) \(clock(w.start))\n".utf8) }
        if all.isEmpty { for s in pipeline.segments ?? [] { all += Data("\(s.text) \(clock(s.start))\n".utf8) } }
        return "notetaker.py, recording \(shortSum(all))"
    }

    // MARK: when and what

    /// The name of the sound file without the date in it. Voice Memos calls its files `20261224 140000-1A2B3C4D`.
    static func title(_ name: String) -> String {
        var title = name
        if let found = stamp(name) { title.removeSubrange(found.range) }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " -_.,"))
        let isCode = title.count == 8 && title.allSatisfy(\.isHexDigit)
        return isCode || !title.contains(where: \.isLetter) ? "Meeting" : title
    }

    /// A date in a name, as `2026-12-24`, `20261224 140000` or `2026-12-24 14.00`.
    static func stamp(_ name: String) -> (range: Range<String.Index>, parts: [Int])? {
        let day = #"(20\d\d)[-_.]?(0[1-9]|1[0-2])[-_.]?(0[1-9]|[12]\d|3[01])"#
        let time = #"(?:[ T_-]+([01]\d|2[0-3])[-.:]?([0-5]\d)(?:[-.:]?([0-5]\d))?)?"#
        guard let pattern = try? NSRegularExpression(pattern: #"(?<!\d)"# + day + time + #"(?!\d)"#),
              let match = pattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let range = Range(match.range, in: name) else { return nil }
        let parts = (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: name) }.compactMap { Int(name[$0]) }
        return (range, parts)
    }

    /// The best there is, with a sentence when it is not the time of the meeting.
    private func start(_ name: String, _ audio: URL?, _ folder: URL, _ file: URL, _ doubts: inout [String]) -> Date {
        if let parts = Self.stamp(name)?.parts, let date = moment(parts) {
            if parts.count == 3 { doubts.append("At what time the meeting was is not known. It says 12:00 for that reason.") }
            return date
        }
        func changed(_ url: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        if !name.isEmpty, let audio, let date = changed(audio) {
            doubts.append("The date is that of the sound file \(audio.lastPathComponent). The meeting may have been earlier.")
            return date
        }
        doubts.append("When the meeting was is not known. The date is that of the transcription.")
        // `out-20261224-150313`, as scripts/process.sh names them.
        if let parts = Self.stamp(folder.lastPathComponent)?.parts, parts.count > 3, let date = moment(parts) { return date }
        return changed(file) ?? Date(timeIntervalSince1970: 0)
    }

    private func moment(_ parts: [Int]) -> Date? {
        guard parts.count >= 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let wanted = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts.count > 4 ? parts[3] : 12,
                                    minute: parts.count > 4 ? parts[4] : 0, second: parts.count > 5 ? parts[5] : 0)
        // The 31st of February would quietly become a day in March.
        guard let date = calendar.date(from: wanted), calendar.component(.day, from: date) == parts[2] else { return nil }
        return date
    }

    // MARK: writing

    private func make(_ old: Old, _ run: Run, in yard: MeetingStore) throws -> MeetingID {
        let meeting = try yard.create(title: run.title, start: old.start), files = try yard.files(meeting.id)
        do {
            if let sound = old.sound {
                try FileManager.default.copyItem(at: sound, to: files.audio(.mixed))
                try FileManager.default.setAttributes([.posixPermissions: Int(SafeFile.fileMode)], ofItemAtPath: files.audio(.mixed).path)
            }
            try yard.update(meeting.id) {
                $0.people = old.people
                $0.problems = run.doubts
                $0.end = $0.start.addingTimeInterval((old.lines.map(\.end).max() ?? 0).rounded())
            }
            try yard.replaceTranscript(meeting.id, with: old.lines, madeBy: "notetaker.py")
            if let notes = old.notes { try yard.saveSummary(meeting.id, notes, madeBy: "notetaker.py") }
            try yard.update(meeting.id) {
                $0.state = old.notes == nil ? .transcribed : .summarised
                $0.madeBy[Self.key] = old.mark
            }
            return try store.takeOver(meeting.id, from: yard)
        } catch {
            try? FileManager.default.removeItem(at: files.folder)
            throw error
        }
    }
}
