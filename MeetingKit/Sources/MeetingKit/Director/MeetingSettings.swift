import Foundation

/// What the owner has chosen. Every key may be missing in the file; then the value here counts.
public struct MeetingSettings: Codable, Equatable, Sendable {
    /// The owner's name in transcripts. Nil: "Me".
    public var owner: String?
    /// Where the meetings are, as a whole path or one that begins with `~/`, if that is not the folder this file is
    /// in. Counts from the next start.
    public var library: String?
    /// How many minutes before a meeting in the calendar to ask, 0 to 60.
    public var askMinutesBefore = 1.0
    /// What to do about a call in an app, by the ids in `KnownApps.swift`. Apps that are not here are asked about.
    public var apps: [String: CallWatcher.Rule] = [:]
    /// The live engine as it would be typed in a terminal, word by word. Nil: no text while the call runs.
    public var engine: [String]?
    /// The language of the calls ("en", "nl"). Nil leaves it to the engine.
    public var language: String?
    /// The model of Ollama that writes the summaries. There is no default: which one fits is the owner's choice.
    public var summaryModel: String?
    /// Where Ollama listens. Nil: `OLLAMA_HOST`, or this machine. Transcripts go to another one without encryption.
    public var summaryServer: String?
    /// The language of the summaries. Nil: the one that was spoken.
    public var summaryLanguage: String?
    /// Whether a careful transcript is made after the call.
    public var finalPass = false
    /// The path of `notetaker.py`, which makes it.
    public var notetaker: String?
    /// After how many days the sound of a meeting is deleted. Nil keeps it.
    public var keepSoundDays: Int?
    /// Whether earlier meetings are worked on while a call is recorded. That takes memory the call may need.
    public var workDuringCalls = false

    enum CodingKeys: String, CodingKey, CaseIterable {
        case owner, library, askMinutesBefore, apps, engine, language, summaryModel, summaryServer, summaryLanguage
        case finalPass, notetaker, keepSoundDays, workDuringCalls
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        library = try c.decodeIfPresent(String.self, forKey: .library)
        askMinutesBefore = try c.decodeIfPresent(Double.self, forKey: .askMinutesBefore) ?? 1
        apps = try c.decodeIfPresent([String: CallWatcher.Rule].self, forKey: .apps) ?? [:]
        engine = try c.decodeIfPresent([String].self, forKey: .engine)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        summaryModel = try c.decodeIfPresent(String.self, forKey: .summaryModel)
        summaryServer = try c.decodeIfPresent(String.self, forKey: .summaryServer)
        summaryLanguage = try c.decodeIfPresent(String.self, forKey: .summaryLanguage)
        finalPass = try c.decodeIfPresent(Bool.self, forKey: .finalPass) ?? false
        notetaker = try c.decodeIfPresent(String.self, forKey: .notetaker)
        keepSoundDays = try c.decodeIfPresent(Int.self, forKey: .keepSoundDays)
        workDuringCalls = try c.decodeIfPresent(Bool.self, forKey: .workDuringCalls) ?? false

        // Better a sentence now than meetings in a folder nobody finds, or sound that is deleted at once.
        if let library, !library.hasPrefix("/"), !library.hasPrefix("~/") {
            throw DecodingError.dataCorruptedError(forKey: .library, in: c, debugDescription: "not a whole path")
        }
        if let keepSoundDays, keepSoundDays < 1 {
            throw DecodingError.dataCorruptedError(forKey: .keepSoundDays, in: c, debugDescription: "less than a day")
        }
        if !(0...60).contains(askMinutesBefore) {
            throw DecodingError.dataCorruptedError(forKey: .askMinutesBefore, in: c, debugDescription: "not 0 to 60")
        }
    }

    /// What `CallWatcher` goes by.
    public var watching: CallWatcher.Settings {
        var out = CallWatcher.Settings()
        out.askBefore = min(max(0, askMinutesBefore), 60) * 60
        out.rules = apps
        return out
    }

    /// How to start the live engine; nil when none is set.
    public var engineCommand: EngineCommand? {
        let words = (engine ?? []).map(Self.wholePath)
        guard let program = words.first, !program.isEmpty else { return nil }
        return EngineCommand(program: program, arguments: Array(words.dropFirst()), language: language)
    }

    /// A live engine for one recording; nil when none is set.
    public func liveEngine() -> (any LiveTranscriber)? {
        guard let engineCommand else { return nil }
        return EngineProcess(engineCommand)
    }

    /// Where Ollama listens.
    public func ollama(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> OllamaServer {
        try summaryServer.map { try OllamaServer($0) } ?? OllamaServer.fromEnvironment(environment)
    }

    /// The model that writes the summaries. Throws a sentence that says what to do when there is none.
    public func openModel(_ environment: [String: String] = ProcessInfo.processInfo.environment) async throws -> any TextModel {
        let server = try ollama(environment)
        if let name = summaryModel, !name.allSatisfy(\.isWhitespace) { return try await OllamaModel.open(name, on: server) }
        let has: String
        do {
            let names = try await server.models().filter(\.runsHere).map(\.name)
            has = names.isEmpty ? "Ollama has none yet: get one with `ollama pull <name>`." : "Ollama has: \(names.joined(separator: ", "))."
        } catch { has = error.localizedDescription }
        throw FileProblem(sentence: "No model is chosen for summaries. Name one as \"summaryModel\" in the settings. \(has)")
    }

    /// Programs do not know the sign `~` themselves: a terminal replaces it before they see it.
    private static func wholePath(_ word: String) -> String {
        word.hasPrefix("~/") ? (word as NSString).expandingTildeInPath : word
    }
}

/// `settings.json` in the folder of the meetings: one readable file that may be changed by hand at any time.
public struct SettingsFile: Sendable {
    public let url: URL

    /// In the folder that `MEETINGS_HOME` names, else in `~/Meetings`.
    public init(_ environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(in: MeetingStore.defaultRoot(environment))
    }

    public init(in folder: URL) { url = folder.appendingPathComponent("settings.json") }

    /// Never touches the file. For one that cannot be read it gives the defaults, and a sentence that says why.
    public func load() -> (settings: MeetingSettings, problem: String?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (MeetingSettings(), nil) }
        do { return (try JSONDecoder().decode(MeetingSettings.self, from: Data(contentsOf: url)), nil) } catch {
            return (MeetingSettings(), "The settings in \(url.path) cannot be read: \(MeetingStore.reason(error)). "
                + "Until that is repaired nothing in them counts.")
        }
    }

    /// The folder with the meetings.
    public func library(_ settings: MeetingSettings) -> URL {
        guard let named = settings.library else { return url.deletingLastPathComponent() }
        return URL(fileURLWithPath: (named as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Reads the file, changes it and writes it, so that what was changed by hand in the meantime stays, and keys
    /// this version does not know too. A file that cannot be read is moved aside first; `problem` then says where to.
    @discardableResult
    public func change(_ edit: (inout MeetingSettings) -> Void) throws -> (settings: MeetingSettings, problem: String?) {
        let folder = url.deletingLastPathComponent()
        try SafeFile.makeFolder(folder)
        // The app and the command line may both do this at the same moment.
        return try SafeFile.alone(in: folder) { try changed(edit) }
    }

    private func changed(_ edit: (inout MeetingSettings) -> Void) throws -> (settings: MeetingSettings, problem: String?) {
        var settings = MeetingSettings(), problem: String?, all: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                // Read once: an editor may save it at any moment.
                let old = try Data(contentsOf: url)
                settings = try JSONDecoder().decode(MeetingSettings.self, from: old)
                all = try JSONSerialization.jsonObject(with: old) as? [String: Any] ?? [:]
            } catch {
                let aside = try moveAside()
                problem = "The settings could not be read, so new ones were begun. The old ones are in \(aside.path)."
            }
        }
        edit(&settings)
        for key in MeetingSettings.CodingKeys.allCases { all[key.rawValue] = nil }
        let mine = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any] ?? [:]
        all.merge(mine) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try SafeFile.write(data + Data("\n".utf8), to: url)
        return (settings, problem)
    }

    private func moveAside() throws -> URL {
        let fm = FileManager.default, folder = url.deletingLastPathComponent()
        var n = 1, aside = folder.appendingPathComponent("settings.damaged.json")
        while fm.fileExists(atPath: aside.path) {
            n += 1
            aside = folder.appendingPathComponent("settings.damaged \(n).json")
        }
        try fm.moveItem(at: url, to: aside)
        return aside
    }
}
