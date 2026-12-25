import Foundation

/// How many tokens a text will take, on the high side. English runs at 4 characters and more; 3 bytes
/// leave room for German and Dutch and for names. Digits count one by one, as many models read them: the
/// number and the time in front of every short transcript line add up.
public func estimatedTokens(_ text: String) -> Int {
    var digits = 0, others = 0
    for byte in text.utf8 { if byte >= 48 && byte <= 57 { digits += 1 } else { others += 1 } }
    return digits + (others + 2) / 3
}

/// A prompt does not fit the model's window. Any `TextModel` may throw it; the summariser then works in
/// smaller parts.
public struct PromptTooLong: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(_ sentence: String) { description = sentence }
    public var errorDescription: String? { description }
}

public enum OllamaError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case badAddress(String)
    case notRunning(String)
    case noSuchModel(String, installed: [String])
    /// The model is only a name here: Ollama would send the meeting to another company's computers.
    case runsElsewhere(String, host: String)
    case cannotWrite(String)
    case outOfMemory(String, detail: String)
    case tookTooLong(String, minutes: Int)
    case onlyThought(String)
    case failed(String, detail: String)

    public var description: String {
        switch self {
        case .badAddress(let why): return why
        case .notRunning(let address):
            return "Ollama does not answer at \(address). Start the Ollama app or run `ollama serve`, then try again."
        case .noSuchModel(let model, let installed):
            if installed.isEmpty {
                return "Ollama has no model called \"\(model)\", and no other one either. Get it with `ollama pull \(model)`."
            }
            return "Ollama has no model called \"\(model)\". It has: \(installed.joined(separator: ", ")). "
                + "Choose one of these, or get the other with `ollama pull \(model)`."
        case .runsElsewhere(let model, let host):
            return "\"\(model)\" does not run on this machine: Ollama would send the meeting to \(host). "
                + "Choose a model that is installed here."
        case .cannotWrite(let model):
            return "\"\(model)\" cannot write text (it is made for something else, such as search). Choose another model."
        case .outOfMemory(let model, let detail):
            return "There is not enough memory for \(model). Close other programs or choose a smaller model. Ollama says: \(detail)"
        case .tookTooLong(let model, let minutes):
            return "\(model) gave no answer within \(minutes) minute\(minutes == 1 ? "" : "s"). "
                + "Close other programs or choose a smaller model."
        case .onlyThought(let model):
            return "\(model) used up its whole answer on thinking and wrote nothing. "
                + "Choose a model without thinking, or one where it can be switched off."
        case .failed(let model, let detail):
            return "Ollama could not finish with \(model): \(detail)"
        }
    }
    public var errorDescription: String? { description }
}

/// Where Ollama listens. Calls to it never go through a proxy, whatever the machine's settings say.
public struct OllamaServer: Sendable, Equatable {
    /// For messages: `http://127.0.0.1:11434`.
    public let address: String
    /// False when the text goes over a network, where others may read it: Ollama has no encryption.
    public let isThisMachine: Bool
    private let http: PlainHTTP
    private let path: String

    /// Takes what people write: `localhost`, `:11434`, `127.0.0.1:11434`, `::1`, `http://mac.local:11434/`, also with `/v1`.
    public init(_ text: String = "127.0.0.1:11434") throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = text.contains("://")
        // Ollama itself takes an address that is only a port.
        let isPort = text.hasPrefix(":") && !text.hasPrefix("::")
        // An address like ::1 needs brackets in a URL. Nothing else has two colons and only these characters.
        let isIPv6 = text.filter { $0 == ":" }.count > 1 && text.allSatisfy { $0.isHexDigit || ":.".contains($0) }
        let url = hasScheme ? text : isPort ? "http://127.0.0.1\(text)" : isIPv6 ? "http://[\(text)]" : "http://\(text)"
        // A URL can hide control characters as %1b, and this name goes into the request and onto the screen.
        guard let parts = URLComponents(string: url), let host = parts.host, !host.isEmpty,
              !host.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw OllamaError.badAddress("\"\(text)\" is not an address of an Ollama server. It should look like http://127.0.0.1:11434.")
        }
        // Said without repeating the address: it may hold a password.
        guard parts.user == nil, parts.password == nil else {
            throw OllamaError.badAddress("The address of the Ollama server must not hold a name or password.")
        }
        guard parts.scheme?.lowercased() == "http" else {
            throw OllamaError.badAddress("Only an http:// address works for Ollama, not \"\(text)\".")
        }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let port = parts.port ?? (hasScheme ? 80 : 11434)
        http = PlainHTTP(host: bare, port: port)
        // 0.0.0.0 is what a server listens on. A client that is given it ends up on its own machine.
        isThisMachine = ["localhost", "::1", "0.0.0.0", "::"].contains(bare.lowercased())
            || bare.hasPrefix("127.") && bare.allSatisfy { $0 == "." || $0.isASCII && $0.isNumber }
        address = "http://\(bare.contains(":") ? "[\(bare)]" : bare):\(port)"
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/v1") { path.removeLast(3) }
        self.path = path
    }

    /// `OLLAMA_HOST`, which Ollama's own programs use too, else this machine.
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> OllamaServer {
        if let set = environment["OLLAMA_HOST"], !set.isEmpty { return try OllamaServer(set) }
        return try OllamaServer()
    }

    public struct Installed: Sendable, Equatable {
        public let name: String
        public let bytes: Int
        /// False when the name only stands for a model on somebody else's computers.
        public let runsHere: Bool
    }

    /// The models this server has.
    public func models() async throws -> [Installed] {
        struct Answer: Decodable { var models: [Entry]? }
        struct Entry: Decodable { var name: String; var size: Int?; var remote_host: String?; var remote_model: String? }
        let reply = try await ask("GET", "/api/tags", limits: .init(silence: 5, total: 10), model: "the list of models")
        guard reply.status == 200, let answer = try? JSONDecoder().decode(Answer.self, from: reply.body) else {
            throw OllamaError.failed("the list of models", detail: Self.errorText(reply))
        }
        return (answer.models ?? []).map {
            Installed(name: $0.name, bytes: $0.size ?? 0, runsHere: $0.remote_host == nil && $0.remote_model == nil)
        }
    }

    func ask(_ method: String, _ path: String, body: Data? = nil, limits: PlainHTTP.Limits, model: String) async throws -> HTTPReply {
        do {
            return try await http.ask(method, self.path + path, body: body, limits: limits)
        } catch let failure as HTTPFailure {
            switch failure {
            case .refused, .unknownHost: throw OllamaError.notRunning(address)
            case .silent(let s), .tooSlow(let s): throw OllamaError.tookTooLong(model, minutes: max(1, Int((s / 60).rounded(.up))))
            case .broken(let why): throw OllamaError.failed(model, detail: why)
            }
        }
    }

    /// What the server says went wrong. Text from outside: one line, and not a whole page.
    static func errorText(_ reply: HTTPReply) -> String {
        struct Problem: Decodable { var error: ErrorText }
        if let p = try? JSONDecoder().decode(Problem.self, from: reply.body) { return p.error.text }
        let body = one(String(decoding: reply.body.prefix(300), as: UTF8.self))
        return body.isEmpty ? "status \(reply.status)" : "status \(reply.status), \(body)"
    }
}

/// Ollama writes `"error": "..."`; servers that imitate others write `"error": {"message": "..."}`.
private struct ErrorText: Decodable {
    var text: String
    init(from decoder: Decoder) throws {
        struct Long: Decodable { var message: String }
        let c = try decoder.singleValueContainer()
        let raw = try (try? c.decode(String.self)) ?? c.decode(Long.self).message
        text = String(one(raw).prefix(300))
    }
}

/// A model of an Ollama, on this machine unless the owner gave another address. There is no default model: which one fits is the owner's choice.
public struct OllamaModel: TextModel {
    public let model: String
    public let server: OllamaServer
    public var name: String { server.isThisMachine ? "ollama \(model)" : "ollama \(model) at \(server.address)" }
    /// What a prompt and its answer may take together. Room for thinking that cannot be switched off is
    /// already taken off.
    public var contextTokens: Int { max(0, window - thinking.room) }

    private let window: Int
    private let thinking: Thinking
    private let limits: PlainHTTP.Limits

    enum Thinking: Encodable, Equatable {
        /// The model does not think: say nothing.
        case never
        case off
        /// Cannot be switched off, only be kept short.
        case least(String)

        var room: Int { if case .least = self { return 4096 } else { return 0 } }
        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .never: try c.encodeNil()
            case .off: try c.encode(false)
            case .least(let level): try c.encode(level)
            }
        }
    }

    /// Looks the model up, without loading it. Throws a sentence with the next step when the server does
    /// not run, the model is not there, cannot write, or would run on somebody else's computers.
    ///
    /// `contextLimit` caps the window, since it is memory on top of the model: 32,768 tokens are about
    /// 5 GB for an 8B model and hold an hour and a half of talk. Longer meetings are done in parts.
    public static func open(_ model: String, on server: OllamaServer, contextLimit: Int = 32_768,
                            silenceLimit: Double = 600, totalLimit: Double = 3600) async throws -> OllamaModel {
        struct Facts: Decodable {
            struct Levels: Decodable { var values: [Level]? }
            enum Level: Decodable {
                case on(Bool), level(String)
                init(from decoder: Decoder) throws {
                    let c = try decoder.singleValueContainer()
                    if let b = try? c.decode(Bool.self) { self = .on(b) } else { self = .level(try c.decode(String.self)) }
                }
            }
            struct Info: Decodable {
                var length: Int?
                init(from decoder: Decoder) throws {
                    // The key is named after the kind of model: "qwen3.context_length".
                    let c = try decoder.container(keyedBy: AnyKey.self)
                    for key in c.allKeys where key.stringValue.hasSuffix(".context_length") {
                        if let n = try? c.decode(Int.self, forKey: key) { length = min(length ?? n, n) }
                    }
                }
            }
            var capabilities: [String]?
            var model_info: Info?
            var thinking: Levels?
            var remote_host: String?
            var remote_model: String?
        }
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw OllamaError.badAddress("No model was named. `ollama list` shows the ones you have.") }
        let reply = try await server.ask("POST", "/api/show", body: JSONEncoder().encode(["model": model]),
                                         limits: .init(silence: 30, total: 60), model: model)
        guard reply.status == 200, let facts = try? JSONDecoder().decode(Facts.self, from: reply.body) else {
            throw try await problem(reply, model, server)
        }
        if facts.remote_host != nil || facts.remote_model != nil {
            throw OllamaError.runsElsewhere(model, host: facts.remote_host ?? "another server")
        }
        if let can = facts.capabilities, !can.isEmpty, !can.contains("completion") { throw OllamaError.cannotWrite(model) }
        var thinking = Thinking.never
        if let values = facts.thinking?.values {
            let canBeOff = values.contains { if case .on(false) = $0 { return true } else { return false } }
            let levels = values.compactMap { if case .level(let l) = $0 { return l } else { return nil } }
            if canBeOff { thinking = values.count == 1 ? .never : .off }
            else if let least = levels.first(where: { $0 == "low" }) ?? levels.first { thinking = .least(least) }
        } else if facts.capabilities?.contains("thinking") == true {
            thinking = .off
        }
        let window = max(2048, min(contextLimit, facts.model_info?.length ?? contextLimit))
        return OllamaModel(model: model, server: server, window: window, thinking: thinking,
                           limits: .init(silence: silenceLimit, total: totalLimit))
    }

    private struct Chat: Encodable {
        struct Message: Encodable { var role: String; var content: String }
        struct Options: Encodable { var num_ctx: Int; var num_predict: Int; var temperature: Double }
        var model: String
        var messages: [Message]
        var stream = true
        var think: Thinking?
        /// Long enough to go from one part of a meeting to the next, short enough that the memory is free
        /// again soon after the last.
        var keep_alive = "30s"
        /// Refuse a prompt that does not fit instead of quietly dropping its beginning. Servers from
        /// before these two existed ignore them; `doubt` is for those.
        var truncate = false
        var shift = false
        var options: Options
    }

    private struct Piece: Decodable {
        struct Message: Decodable { var content: String?; var thinking: String? }
        var message: Message?
        var done: Bool?
        var done_reason: String?
        var prompt_eval_count: Int?
        var error: ErrorText?
    }

    public func complete(system: String, user: String, maxTokens: Int) async throws -> ModelReply {
        let answer = maxTokens + thinking.room
        let need = estimatedTokens(system) + estimatedTokens(user) + answer
        guard need <= window else {
            throw PromptTooLong("The text needs a window of about \(need) tokens, and \(model) gets \(window).")
        }
        // Steps of 2048, so that parts of nearly the same length do not make Ollama load the model anew.
        let size = min(window, max(4096, (need + 2047) / 2048 * 2048))
        let chat = Chat(model: model,
                        messages: [.init(role: "system", content: system), .init(role: "user", content: user)],
                        think: thinking == .never ? nil : thinking,
                        options: .init(num_ctx: size, num_predict: answer, temperature: 0.2))
        // The answer is sent piece by piece, so that a model at work can be told from one that hangs.
        let reply = try await server.ask("POST", "/api/chat", body: JSONEncoder().encode(chat), limits: limits, model: model)
        guard reply.status == 200 else { throw try await Self.problem(reply, model, server) }

        var text = "", thoughts = "", last: Piece?
        for row in reply.body.split(separator: UInt8(ascii: "\n")) where !row.allSatisfy({ $0 <= 32 }) {
            guard let piece = try? JSONDecoder().decode(Piece.self, from: Data(row)) else {
                throw OllamaError.failed(model, detail: "it sent something that is not an answer")
            }
            if let error = piece.error { throw Self.problem(error.text, model) }
            text += piece.message?.content ?? ""
            thoughts += piece.message?.thinking ?? ""
            if piece.done == true { last = piece }
        }
        guard let last else { throw OllamaError.failed(model, detail: "the answer stopped half way") }
        let unsure = try doubt(sent: need - answer, read: last.prompt_eval_count, full: size - min(64, answer))
        let whole = Self.withoutThoughts(text)
        if whole.isEmpty, !thoughts.isEmpty || !text.isEmpty { throw OllamaError.onlyThought(model) }
        return ModelReply(text: whole, promptTokens: last.prompt_eval_count, cutOff: last.done_reason == "length", doubt: unsure)
    }

    /// A server that gives a smaller window than asked for drops the beginning of a prompt and answers
    /// from the rest as if nothing had happened. Only the number of tokens it read can give it away.
    ///
    /// Proof is a prompt that filled the window but for a few tokens, `full`: there was more of it, or there is
    /// no room for an answer. That is thrown, and the summariser takes smaller parts. All else is said to the
    /// reader and is no error: old versions of Ollama count only what was not in their cache, so a good answer
    /// can come with a low number.
    private func doubt(sent: Int, read: Int?, full: Int) throws -> String? {
        guard let read, read > 0 else {
            return "Ollama did not say how much of the text \(model) read, so a part of the meeting may be missing in this summary."
        }
        if read >= full {
            throw PromptTooLong("The text filled the whole window of \(model) (\(read) tokens), so a part of it was cut away.")
        }
        // `sent` is estimated on the high side, for plain English up to 1.7 times too high. And what is left of
        // a prompt that was cut is as long as the server's window, a multiple of 1024, or up to 4 less where it keeps
        // room to go on. By chance that is one in two hundred.
        guard Double(sent) > 1.8 * Double(read) || (read + 4) % 1024 <= 4 else { return nil }
        return "Ollama counted only \(read) tokens in a text that should have more, so \(model) may have read only a part of the meeting. "
            + "Make the summary again with a smaller window to be sure."
    }

    /// Some models write their thinking into the answer, and some of those only close it.
    static func withoutThoughts(_ text: String) -> String {
        var rest = text[...]
        if let end = rest.range(of: "</think>", options: .backwards) { rest = rest[end.upperBound...] }
        if let start = rest.range(of: "<think>") { rest = rest[..<start.lowerBound] }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func problem(_ reply: HTTPReply, _ model: String, _ server: OllamaServer) async throws -> Error {
        let text = OllamaServer.errorText(reply)
        if reply.status == 404, text.lowercased().contains("not found") {
            return OllamaError.noSuchModel(model, installed: try await server.models().filter(\.runsHere).map(\.name))
        }
        return problem(text, model)
    }

    private static func problem(_ text: String, _ model: String) -> Error {
        let low = text.lowercased()
        func has(_ parts: String...) -> Bool { parts.contains { low.contains($0) } }
        if has("system memory", "out of memory", "insufficient memory", "not enough memory", "resource limitations", "failed to allocate") {
            return OllamaError.outOfMemory(model, detail: text)
        }
        if has("context length", "context window", "prompt too long", "prompt is too long", "input length") {
            return PromptTooLong("The text does not fit \(model). Ollama says: \(text)")
        }
        return OllamaError.failed(model, detail: text)
    }
}

private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
