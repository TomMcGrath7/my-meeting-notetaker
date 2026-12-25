import Foundation

// MARK: - Speech to text while the call runs

/// What a live engine says while it listens.
public enum LiveEvent: Sendable, Equatable {
    /// A guess at the line being spoken now. Replaces the previous guess of the same channel.
    case partial(channel: AudioChannel, start: Double, text: String)
    /// The line is done and will not change. Its words carry times when the engine knows them. `speaker`
    /// is the engine's own label for the voice ("1", "2"), nil when it cannot tell voices apart.
    case final(channel: AudioChannel, start: Double, end: Double, text: String, words: [Word], speaker: String?)
    /// This stretch was not transcribed (the engine fell behind or failed). It must show as a hole in
    /// the transcript, never as silence.
    case missed(channel: AudioChannel, start: Double, end: Double, reason: String)
}

/// A speech engine that works while sound comes in. One instance per recording.
public protocol LiveTranscriber: Sendable {
    /// Written to `meeting.json`: engine and model, for example "speech-swift nemotron-streaming".
    var name: String { get }
    /// Loads the model. Throws an error a person can act on ("The model is not downloaded: run ...").
    func prepare() async throws
    /// Blocks of one channel come in order. Must return quickly: work that takes time happens elsewhere,
    /// and what cannot be kept up with is reported as `missed`.
    func feed(_ block: AudioBlock) async
    /// No more sound. Every open line is finished as `final`, then `events` ends. An engine that broke
    /// down for good reports everything after that as `missed`; the recording goes on without it. This may
    /// also come while `prepare` is still loading: a call that is over waits for no model.
    func finish() async
    var events: AsyncStream<LiveEvent> { get }
    /// Why the engine broke down for good, as a sentence; nil while it works or can be started again.
    var failure: String? { get async }
}

extension LiveTranscriber {
    /// For an engine that cannot break down on its own.
    public var failure: String? { nil }
}

// MARK: - Careful transcript after the call

public struct FinalTranscript: Sendable, Equatable {
    /// In order of start. A stretch that failed is a line with `missing`, not an error for the whole.
    public var lines: [TranscriptLine]
    /// Plain sentences for `Meeting.problems`: "The voices on the other side could not be told apart."
    public var problems: [String]
    public init(lines: [TranscriptLine], problems: [String] = []) {
        self.lines = lines
        self.problems = problems
    }
}

/// Makes the lasting transcript from the finished audio, with more time and better models than live.
public protocol FinalTranscriber: Sendable {
    var name: String { get }
    /// `files` holds one audio file per recorded channel. `progress` gets how much is done, 0 to 1 (nil
    /// when nobody knows), and what is being done.
    func transcribe(files: [AudioChannel: URL], people: [Person], progress: @Sendable (Double?, String) -> Void)
        async throws -> FinalTranscript
}

// MARK: - Language model

public struct ModelReply: Sendable, Equatable {
    public var text: String
    /// How many tokens of the prompt the model really read, when the server says so.
    public var promptTokens: Int?
    /// True when the answer ends because the token limit was reached: it is not whole.
    public var cutOff: Bool
    /// A sentence for the reader when it is not certain that the model read the whole prompt.
    public var doubt: String?
    public init(text: String, promptTokens: Int? = nil, cutOff: Bool = false, doubt: String? = nil) {
        self.text = text
        self.promptTokens = promptTokens
        self.cutOff = cutOff
        self.doubt = doubt
    }
}

/// A language model that writes the summary. The default one runs on this machine.
public protocol TextModel: Sendable {
    /// Written to `meeting.json`, for example "ollama qwen3:8b".
    var name: String { get }
    /// How many tokens fit in one call, prompt and answer together. Known from the start: a model that has
    /// to ask its server first does so before it is handed out.
    var contextTokens: Int { get }
    func complete(system: String, user: String, maxTokens: Int) async throws -> ModelReply
}
