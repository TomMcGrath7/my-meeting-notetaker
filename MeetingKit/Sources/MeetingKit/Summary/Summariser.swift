import Foundation

public enum SummaryError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case stillRecording(String)
    case cutOff(String, tokens: Int)
    case empty(String)
    case windowTooSmall(String, Int)
    case transcriptChanged(String)

    public var description: String {
        switch self {
        case .stillRecording(let id):
            return "\"\(id)\" is still being recorded, or the app died while it was. Stop the recording first, or start the app once to repair it."
        case .cutOff(let model, let tokens):
            return "The answer of \(model) was cut off twice, the second time after \(tokens) tokens. "
                + "It may be repeating itself: try again or choose another model. No summary was written."
        case .empty(let model): return "\(model) gave an empty answer. Try again or choose another model. No summary was written."
        case .windowTooSmall(let model, let tokens):
            return "The window of \(model) is too small for this meeting: \(tokens) tokens. Choose a model with a larger one. No summary was written."
        case .transcriptChanged(let id):
            return "The transcript of \"\(id)\" changed while the summary was being made, so its line numbers no longer fit. Make the summary again."
        }
    }
    public var errorDescription: String? { description }
}

/// Makes a summary from a transcript of any length, with any `TextModel`.
public struct Summariser: Sendable {
    /// Below this nothing is summarised: a model asked about ten words invents the rest.
    static let fewestWords = 25

    private let model: any TextModel
    private let language: String?

    /// `language` is "de", "German" or any other name of one; nil means the main language of the meeting.
    public init(model: any TextModel, language: String? = nil) {
        self.model = model
        self.language = language.map { String(one($0).prefix(40)) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Reads the meeting from the store, writes `summary.md` and sets the state. When anything goes wrong an
    /// existing summary stays as it is. Returns the text that was written.
    @discardableResult
    public func summarise(_ id: MeetingID, in store: MeetingStore, progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> String {
        let meeting = try store.load(id)
        // Before the model works for minutes on something that cannot be saved.
        if meeting.format > Meeting.currentFormat { throw StoreError.newerFormat(id.rawValue, meeting.format) }
        if meeting.state == .recording { throw SummaryError.stillRecording(id.rawValue) }
        let lines = try store.transcript(id)
        let notes = try store.text(at: store.files(id).notes)
        var summary = try await summarise(meeting, lines, notes: notes, progress: progress)
        // The pointers are line numbers, and a careful transcript that came in meanwhile has others.
        guard try store.transcript(id) == lines else { throw SummaryError.transcriptChanged(id.rawValue) }
        if meeting.madeBy["transcript"] == nil, !lines.isEmpty {
            summary.notices.insert("Made from the live transcript. The careful one was not there yet.", at: 0)
        }
        let text = summary.markdown(try store.load(id), lines, headingLanguage(lines))
        try store.saveSummary(id, text, madeBy: summary.tooShort == nil ? model.name : "no model: too little was said")
        return text
    }

    /// The summary alone, without touching a file.
    public func summarise(_ meeting: Meeting, _ lines: [TranscriptLine], notes: String? = nil,
                          progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Summary {
        let spoken = lines.filter { $0.missing == nil && !one($0.text).isEmpty }
        let text = spoken.map(\.text)
        // Letters count too: Chinese and Japanese are written without spaces.
        if text.reduce(0, { $0 + words($1).count }) < Self.fewestWords, text.reduce(0, { $0 + $1.count }) < Self.fewestWords * 6 {
            var out = Summary()
            out.tooShort = spoken
            return out
        }
        let wanted = language.map { MeetingLanguage.named($0)?.name ?? $0 } ?? MeetingLanguage.detect(text)?.name
        var room = model.contextTokens
        while true {
            do {
                return try await Attempt(model: model, room: room, meeting: meeting, lines: lines, notes: notes,
                                         language: wanted ?? "the language most of the transcript is in", progress: progress).run()
            } catch {
                // The estimate was too low for this text, or the server gave less than it promised.
                let whole = error as? RefusedWhole
                guard let problem = whole?.problem ?? (error as? PromptTooLong) else { throw error }
                guard room / 2 >= 2048 else { throw problem }
                // With more room than the refused text has tokens, the same text would go out once more.
                room = max(2048, min(room / 2, whole?.tokens ?? room))
                progress("The text did not fit. Trying again in smaller parts.")
            }
        }
    }

    private func headingLanguage(_ lines: [TranscriptLine]) -> MeetingLanguage {
        if let language { return MeetingLanguage.named(language) ?? .en }
        return MeetingLanguage.detect(lines.map(\.text)) ?? .en
    }
}

/// A meeting that was sent in one piece and did not fit.
private struct RefusedWhole: Error {
    let problem: PromptTooLong
    let tokens: Int
}

/// One go at a summary, with a given number of tokens for each call.
private struct Attempt {
    let model: any TextModel
    let room: Int
    let meeting: Meeting
    let lines: [TranscriptLine]
    let notes: String?
    let language: String
    let progress: @Sendable (String) -> Void

    private var answer: Int { min(2000, room / 8) }

    func run() async throws -> Summary {
        // Not even the rules fit into less, and there would be nothing to cut the owner's notes to.
        guard room >= 1000 else { throw SummaryError.windowTooSmall(model.name, room) }
        var notices: [String] = []
        // The owner's notes go in front of every part, so they may take a quarter of the room and no more.
        var ownNotes = notes
        if let notes, estimatedTokens(notes) > room / 4 {
            ownNotes = SummaryPrompt.cut(notes, tokens: room / 4).first
            notices.append("Your notes are too long for \(model.name) to read whole: only their beginning steered this summary.")
        }
        let prompt = SummaryPrompt(meeting: meeting, notes: ownNotes, language: language)
        // Twice the answer: a second try after a cut-off one must fit too.
        let frame = estimatedTokens(SummaryPrompt.system) + estimatedTokens(prompt.merge("")) + 2 * answer + 50
        let budget = room - frame
        guard budget >= 300 else { throw SummaryError.windowTooSmall(model.name, room) }

        let spoken = lines.filter { $0.missing == nil }
        let names = KnownNames(meeting, lines, notes: notes)
        let speakers = Dictionary(spoken.map { ($0.id, (fold($0.speaker), $0.unsure)) }, uniquingKeysWith: { a, _ in a })
        func reader(_ ids: Set<Int>) -> SummaryReply { SummaryReply(lineIDs: ids, names: names, speakers: speakers) }

        let pieces = SummaryPrompt.pieces(lines, largest: budget / 3)
        func text(_ part: Range<Int>) -> String { pieces[part].map { $0.text + "\n" }.joined() }
        var summary: Summary
        let tokens = pieces.reduce(0) { $0 + $1.tokens }
        if tokens <= budget {
            progress("Writing the summary.")
            // Not all lines: one without a word was not shown to the model.
            do {
                summary = try await ask(prompt.whole(text(pieces.indices)), reader(Set(pieces.compactMap(\.line))))
            } catch let problem as PromptTooLong {
                throw RefusedWhole(problem: problem, tokens: tokens)
            }
        } else {
            let parts = SummaryPrompt.parts(pieces, budget: budget)
            var found: [Notes] = []
            for (i, part) in parts.enumerated() {
                progress("Reading part \(i + 1) of \(parts.count).")
                let (from, to) = (pieces[part.lowerBound].start, pieces[part].map(\.end).max() ?? 0)
                // A model that points outside of the part it was given has made the number up.
                let read = try await ask(prompt.part(text(part), i + 1, of: parts.count), reader(Set(pieces[part].compactMap(\.line))))
                found.append(Notes(title: "NOTES ON PART \(i + 1) (\(clock(from)) to \(clock(to)))", summary: read))
            }
            progress("Writing the summary from the notes on \(parts.count) parts.")
            summary = try await merge(found, prompt, budget, reader)
            notices.append("This meeting was too long for \(model.name) to read at once: it was read in \(parts.count) parts.")
            let loose = found.indices.filter { found[$0].summary.plain != nil }.map { "\($0 + 1)" }
            if !loose.isEmpty {
                notices.append("What \(model.name) noted on part \(loose.joined(separator: ", ")) did not have the form it was asked for. It stands under the last heading, unsorted.")
            }
        }
        guard !summary.isEmpty else { throw SummaryError.empty(model.name) }
        // Where the language is not known, it may be one that writes nouns like names.
        let nouns = MeetingLanguage.named(language).map { $0 == .de } ?? true
        for text in [summary.about] + (summary.items + summary.plainItems).map(\.text) {
            for name in names.unheard(in: SummaryReply.withoutPointers(text), nouns: nouns) where !summary.unheardNames.contains(name) {
                summary.unheardNames.append(name)
            }
        }
        summary.notices = notices
        return summary
    }

    private struct Notes {
        var title: String
        var summary: Summary

        var text: String {
            func rows(_ name: String, _ items: [String]) -> String {
                name + "\n" + (items.isEmpty ? "none\n" : items.map { "- \($0)\n" }.joined())
            }
            func end(_ ids: [Int]) -> String { ids.isEmpty ? "" : " [\(ids.map(String.init).joined(separator: ", "))]" }
            if let plain = summary.plain { return title + "\n" + plain + "\n\n" }
            return title + "\nABOUT\n\(summary.about)\n"
                + rows("DECISIONS", summary.decisions.map { $0.text + end($0.lines) })
                + rows("ACTIONS", summary.actions.map { "\($0.isUnsure ? "?" : $0.who ?? "?") | \($0.what) | \($0.due ?? "?")" + end($0.lines) })
                + rows("QUESTIONS", summary.questions.map { $0.text + end($0.lines) })
                + (summary.alsoNoted.isEmpty ? "" : rows("ALSO", summary.alsoNoted.map { $0.text + end($0.lines) })) + "\n"
        }

        /// Every line these notes point to.
        var ids: Set<Int> {
            Set(SummaryReply.pointers(in: summary.plain ?? summary.about).flatMap(\.1)
                + summary.decisions.flatMap(\.lines) + summary.actions.flatMap(\.lines)
                + summary.questions.flatMap(\.lines) + summary.alsoNoted.flatMap(\.lines))
        }
    }

    /// One summary from the notes on the parts. When even the notes are too long, neighbours are joined
    /// first, until the rest fits.
    private func merge(_ parts: [Notes], _ prompt: SummaryPrompt, _ budget: Int, _ reader: (Set<Int>) -> SummaryReply) async throws -> Summary {
        func join(_ notes: [Notes]) async throws -> Summary {
            var out = try await ask(prompt.merge(notes.map(\.text).joined()), reader(notes.reduce(into: Set()) { $0.formUnion($1.ids) }))
            // Counted over all steps: a doubtful part makes a doubtful whole.
            for one in notes {
                out.removedPointers += one.summary.removedPointers
                out.removedNames += one.summary.removedNames.filter { !out.removedNames.contains($0) }
                out.doubts += one.summary.doubts.filter { !out.doubts.contains($0) }
            }
            return out
        }
        var notes = parts
        while true {
            let size = notes.reduce(0) { $0 + estimatedTokens($1.text) }
            if size <= budget { break }
            var groups: [[Notes]] = [], used = 0
            for one in notes {
                let tokens = estimatedTokens(one.text)
                if groups.isEmpty || used + tokens > budget { groups.append([]); used = 0 }
                groups[groups.count - 1].append(one)
                used += tokens
            }
            var next: [Notes] = []
            for group in groups {
                if group.count == 1 { next.append(group[0]); continue }
                next.append(Notes(title: group[0].title, summary: try await join(group)))
            }
            // Going round in circles would never end.
            guard next.count < notes.count else { throw SummaryError.windowTooSmall(model.name, room) }
            notes = next
        }
        var out = try await join(notes)
        // Small models lose items on the way. What a part noted and the result does not hold is listed. Part by
        // part, since parts overlap: the same thing noted in two of them is one thing. Notes without the form
        // cannot be compared, so all of them are listed.
        let kept = out.items + out.plainItems
        for part in parts {
            for item in Summary.missing(part.summary.items, in: kept) + part.summary.plainItems where !out.alsoNoted.contains(item) { out.alsoNoted.append(item) }
        }
        return out
    }

    private func ask(_ user: String, _ reader: SummaryReply) async throws -> Summary {
        try Task.checkCancellation()
        var reply = try await model.complete(system: SummaryPrompt.system, user: user, maxTokens: answer)
        if reply.cutOff {
            progress("The answer was cut off. Trying once more with more room.")
            reply = try await model.complete(system: SummaryPrompt.system, user: user, maxTokens: 2 * answer)
            if reply.cutOff { throw SummaryError.cutOff(model.name, tokens: 2 * answer) }
        }
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { throw SummaryError.empty(model.name) }
        var out = reader.read(text)
        if let doubt = reply.doubt { out.doubts = [doubt] }
        return out
    }
}

extension MeetingStore {
    /// Writes `summary.md`, and into the facts who made it and from which transcript.
    public func saveSummary(_ id: MeetingID, _ text: String, madeBy: String) throws {
        let mark = try transcriptMark(id)
        try SafeFile.write(text, to: files(id).summary)
        try update(id) {
            $0.madeBy["summary"] = madeBy
            $0.summaryOf = mark
            // From the live transcript alone: the careful one is still to come, and whoever makes it looks for
            // meetings that are `recorded`.
            if $0.madeBy["transcript"] != nil { $0.state = .summarised }
        }
    }

    /// A sentence for the reader when the line numbers in `summary.md` belong to another transcript than the
    /// one that is there now. Nil when they fit, and when it is not known.
    public func summaryDoubt(_ meeting: Meeting) -> String? {
        guard let made = meeting.summaryOf, let now = try? transcriptMark(meeting.id), now != made else { return nil }
        return "The transcript was changed after this summary was made, so its line numbers may point to other lines. Make the summary again."
    }

    private func transcriptMark(_ id: MeetingID) throws -> String? {
        let url = try files(id).transcript
        return FileManager.default.fileExists(atPath: url.path) ? shortSum(try Data(contentsOf: url)) : nil
    }
}

/// FNV-1a: a short name for some bytes, the same in every program and on every day. Not for secrets.
func shortSum(_ bytes: some Sequence<UInt8>) -> String {
    var sum: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in bytes { sum = (sum ^ UInt64(byte)) &* 0x100_0000_01b3 }
    return String(sum, radix: 16)
}
