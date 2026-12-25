import Foundation
import Testing
@testable import MeetingKit

/// The error a call throws, as the owner reads it.
func sentence(_ call: () async throws -> Any) async -> String {
    do { _ = try await call(); return "no error" } catch { return "\(error)" }
}

@Suite struct OllamaTests {
    private func open(_ fake: FakeServer, _ name: String = "small:4b", contextLimit: Int = 32_768,
                      silence: Double = 5, total: Double = 10) async throws -> OllamaModel {
        try await OllamaModel.open(name, on: OllamaServer(fake.address), contextLimit: contextLimit, silenceLimit: silence, totalLimit: total)
    }

    @Test func anAnswerInPiecesIsPutTogether() async throws {
        let fake = FakeOllama.server { r, _ in FakeOllama.stream(.init(text: "Grüße an \u{1F469}\u{200D}\u{1F4BB} alle", read: 7), to: r) }
        let model = try await open(fake)
        #expect(model.name == "ollama small:4b")
        let reply = try await model.complete(system: "s", user: "u", maxTokens: 100)
        #expect(reply == ModelReply(text: "Grüße an \u{1F469}\u{200D}\u{1F4BB} alle", promptTokens: 7, cutOff: false))
    }

    @Test func theWindowIsAlwaysSentAndHoldsPromptAndAnswer() async throws {
        let fake = FakeOllama.server { r, _ in FakeOllama.stream(.init(text: "ok"), to: r) }
        let model = try await open(fake)
        _ = try await model.complete(system: "s", user: "u", maxTokens: 100)
        _ = try await model.complete(system: "s", user: String(repeating: "word ", count: 6000), maxTokens: 1000)
        let chats = fake.requests.filter { $0.path == "/api/chat" }
        let options = chats.map { $0.json["options"] as! [String: Any] }
        #expect(options.map { $0["num_ctx"] as? Int } == [4096, 12_288])  // 30,000 bytes: 10,001 tokens, and 1,000
        #expect(options.map { $0["num_predict"] as? Int } == [100, 1000])
        #expect(chats[0].json["truncate"] as? Bool == false && chats[0].json["shift"] as? Bool == false)
        #expect(chats[0].json["keep_alive"] as? String == "30s")
        #expect(chats[0].json["think"] == nil)  // this model does not think
    }

    @Test func theSmallerOfLimitAndModelCounts() async throws {
        let fake = FakeOllama.server { r, _ in FakeOllama.stream(.init(text: "ok"), to: r) }
        #expect(try await open(fake).contextTokens == 32_768)
        #expect(try await open(fake, contextLimit: 100_000).contextTokens == 40_960)
    }

    @Test func aTextThatDoesNotFitIsNeverSent() async throws {
        let fake = FakeOllama.server { r, _ in FakeOllama.stream(.init(text: "ok"), to: r) }
        let model = try await open(fake, contextLimit: 4096)
        await #expect(throws: PromptTooLong.self) {
            try await model.complete(system: "", user: String(repeating: "a", count: 12_000), maxTokens: 200)
        }
        #expect(!fake.requests.contains { $0.path == "/api/chat" })
    }

    /// 20,000 characters, 4,000 tokens for most models. A server with a window of 4096 drops the beginning and says 4096, or
    /// 4092 when it keeps room to go on; one that has read the text before may say 700. The answer stays, and the reader is told.
    @Test(arguments: [(4000, nil), (4096, "counted only 4096 tokens"), (4092, "counted only 4092 tokens"), (4091, nil), (700, "counted only 700 tokens"), (0, "did not say how much"), (nil, "did not say how much")] as [(Int?, String?)])
    func aCountThatDoesNotFitIsADoubtAndNoError(read: Int?, doubt: String?) async throws {
        let fake = FakeOllama.server { r, _ in
            guard let read else { return FakeServer.reply(#"{"message":{"content":"ok"},"done":true}"# + "\n") }
            return FakeOllama.stream(.init(text: "ok", read: read), to: r)
        }
        let reply = try await open(fake).complete(system: "", user: String(repeating: "word ", count: 4000), maxTokens: 100)
        #expect(reply.text == "ok" && reply.promptTokens == read)
        if let doubt { #expect(reply.doubt?.contains(doubt) == true, "\(reply)") } else { #expect(reply.doubt == nil) }
    }

    /// Nothing is left for the answer then, so the prompt was longer. Some servers cut it a little shorter than the window.
    @Test(arguments: [0, 1, 4, 64])
    func aPromptThatFillsTheWindowWasCut(left: Int) async throws {
        let fake = FakeOllama.server { r, _ in
            let window = (r.json["options"] as? [String: Any])?["num_ctx"] as? Int
            return FakeOllama.stream(.init(text: "ok", read: window.map { $0 - left }), to: r)
        }
        let model = try await open(fake)
        await #expect(throws: PromptTooLong.self) { try await model.complete(system: "", user: "u", maxTokens: 100) }
    }

    @Test func aCutOffAnswerIsMarked() async throws {
        let fake = FakeOllama.server { r, _ in FakeOllama.stream(.init(text: "half an ans", reason: "length"), to: r) }
        #expect(try await open(fake).complete(system: "", user: "", maxTokens: 10).cutOff)
    }

    @Test(arguments: [
        (#"{"capabilities":["completion","thinking"]}"#, "false", 0),
        (#"{"capabilities":["completion","thinking"],"thinking":{"values":[true,false],"default":true}}"#, "false", 0),
        (#"{"capabilities":["completion"],"thinking":{"values":[false]}}"#, "nothing", 0),
        (#"{"capabilities":["completion","thinking"],"thinking":{"values":["low","medium","high"]}}"#, "low", 4096),
    ])
    func thinkingIsSwitchedOffOrGivenRoom(facts: String, think: String, room: Int) async throws {
        let fake = FakeOllama.server(facts: facts) { r, _ in FakeOllama.stream(.init(text: "ok", thinking: "hm"), to: r) }
        let model = try await open(fake)
        #expect(try await model.complete(system: "", user: "u", maxTokens: 100).text == "ok")
        let sent = fake.requests.last!.json
        #expect((sent["think"] as? String ?? (sent["think"] as? Bool).map { "\($0)" } ?? "nothing") == think)
        #expect((sent["options"] as! [String: Any])["num_predict"] as? Int == 100 + room)
        #expect(model.contextTokens == 32_768 - room)
        #expect(try await open(fake, contextLimit: 2048).contextTokens == max(0, 2048 - room))
    }

    @Test func thinkingThatAteTheAnswerIsNoticed() async throws {
        for answer in [FakeOllama.Answer(text: "", thinking: "Let me see", reason: "length"),
                       FakeOllama.Answer(text: "<think>Let me see", reason: "length")] {
            let fake = FakeOllama.server { r, _ in FakeOllama.stream(answer, to: r) }
            #expect(await sentence { try await self.open(fake).complete(system: "", user: "u", maxTokens: 10) }.contains("on thinking and wrote nothing"))
        }
        #expect(OllamaModel.withoutThoughts("<think>a [1]</think>\n\nABOUT") == "ABOUT")
        #expect(OllamaModel.withoutThoughts("a</think>ABOUT") == "ABOUT")
        #expect(OllamaModel.withoutThoughts("ABOUT") == "ABOUT")
    }

    // MARK: what goes wrong

    @Test func noServerIsSaidWithTheNextStep() async throws {
        let text = await sentence { try await OllamaModel.open("x", on: OllamaServer("127.0.0.1:9")) }
        #expect(text == "Ollama does not answer at http://127.0.0.1:9. Start the Ollama app or run `ollama serve`, then try again.")
    }

    @Test func aMissingModelNamesTheOnesThatAreThere() async throws {
        let fake = FakeServer { r, _ in
            r.path == "/api/tags" ? FakeServer.reply(#"{"models":[{"name":"small:4b"},{"name":"big:cloud","remote_host":"x"}]}"#)
                : FakeServer.reply(#"{"error":"model 'nope' not found"}"#, status: 404)
        }
        let text = await sentence { try await self.open(fake, "nope") }
        #expect(text.contains("no model called \"nope\". It has: small:4b. Choose"))
    }

    /// Ollama has names that stand for models in somebody's cloud. Nothing may be sent to them.
    @Test func aModelThatRunsElsewhereIsRefused() async throws {
        let fake = FakeOllama.server(facts: #"{"capabilities":["completion"],"remote_host":"https://ollama.com:443","remote_model":"big"}"#) { r, _ in
            FakeOllama.stream(.init(text: "ok"), to: r)
        }
        #expect(await sentence { try await self.open(fake, "big:cloud") }.contains("does not run on this machine"))
        #expect(fake.requests.count == 1)
    }

    @Test(arguments: [
        (#"{"error":"model requires more system memory (9.1 GiB) than is available (5.2 GiB)"}"#, "not enough memory for small:4b"),
        (#"{"error":"llama runner process has terminated: signal: killed, resource limitations"}"#, "not enough memory"),
        (#"{"error":{"message":"the input length exceeds the context length"}}"#, "does not fit small:4b"),
        ("<html>Bad gateway</html>", "status 500, <html>Bad gateway</html>"),
        ("", "status 500"),
    ])
    func errorsOfTheServerBecomeSentences(body: String, expected: String) async throws {
        let fake = FakeOllama.server { _, _ in FakeServer.reply(body, status: 500) }
        #expect(await sentence { try await self.open(fake).complete(system: "", user: "", maxTokens: 10) }.contains(expected))
    }

    @Test func anErrorInTheMiddleOfAnAnswerIsAnError() async throws {
        let body = #"{"message":{"content":"half"}}"# + "\n" + #"{"error":"out of memory"}"# + "\n"
        let fake = FakeOllama.server { _, _ in FakeServer.reply(body) }
        #expect(await sentence { try await self.open(fake).complete(system: "", user: "", maxTokens: 10) }.contains("not enough memory"))
    }

    @Test func anAnswerThatStopsHalfWayIsAnError() async throws {
        let without = FakeOllama.server { r, _ in FakeOllama.stream(.init(text: "half", finishes: false), to: r) }
        #expect(await sentence { try await self.open(without).complete(system: "", user: "", maxTokens: 10) }.contains("stopped half way"))
        let cut = FakeOllama.server { r, _ in Array(FakeOllama.stream(.init(text: "half"), to: r).dropLast(2)) }
        #expect(await sentence { try await self.open(cut).complete(system: "", user: "", maxTokens: 10) }.contains("ended in the middle"))
        let rubbish = FakeOllama.server { _, _ in [.send("SSH-2.0-OpenSSH\r\n\r\n")] }
        #expect(await sentence { try await self.open(rubbish).complete(system: "", user: "", maxTokens: 10) }.contains("not HTTP"))
    }

    @Test func bothTimeLimitsHold() async throws {
        let silent = FakeOllama.server { _, _ in [.hang] }
        #expect(await sentence { try await self.open(silent, silence: 0.2).complete(system: "", user: "", maxTokens: 10) }.contains("no answer within 1 minute."))
        // One byte now and then resets the wait for the next byte, not the limit for the whole.
        let slow = FakeOllama.server { _, _ in [.send("HTTP/1.1 200 OK\r\n\r\n")] + Array(repeating: [.send(" "), .wait(0.05)], count: 200).flatMap { $0 } }
        let began = ContinuousClock.now
        #expect(await sentence { try await self.open(slow, silence: 5, total: 0.4).complete(system: "", user: "", maxTokens: 10) }.contains("no answer within"))
        #expect(ContinuousClock.now - began < .seconds(8))  // the server would go on for 10
    }

    @Test func aCancelledCallHangsUp() async throws {
        let fake = FakeOllama.server { _, _ in [.hang] }
        let model = try await open(fake, silence: 60, total: 60)
        let call = Task { try await model.complete(system: "", user: "", maxTokens: 10) }
        while fake.requests.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        while fake.abandoned == 0 { try await Task.sleep(for: .milliseconds(5)) }  // The model may stop working.
    }

    @Test(arguments: [
        ("localhost", "http://localhost:11434"), ("0.0.0.0:1234", "http://0.0.0.0:1234"), ("http://mac.local:11434/", "http://mac.local:11434"),
        ("http://127.0.0.1:11434/v1", "http://127.0.0.1:11434"), ("[::1]:11434", "http://[::1]:11434"), (" http://box ", "http://box:80"),
        (":1234", "http://127.0.0.1:1234"), ("::1", "http://[::1]:11434"), ("::", "http://[::]:11434"), ("fe80::1", "http://[fe80::1]:11434"),
    ])
    func addressesAreTakenAsPeopleWriteThem(text: String, address: String) throws {
        #expect(try OllamaServer(text).address == address)
    }

    /// What leaves this machine is said, so a name must not pass for this machine by looking like it.
    @Test(arguments: [("localhost", true), (":1234", true), ("127.0.0.1", true), ("127.0.1.1:80", true), ("[::1]:11434", true), ("::1", true), ("fe80::1", false), ("0.0.0.0", true), ("http://mac.local:11434", false),
                      ("192.168.1.5", false), ("127.example.com", false), ("localhost.example.com", false)])
    func anotherComputerIsKnownAsOne(text: String, isHere: Bool) throws {
        #expect(try OllamaServer(text).isThisMachine == isHere)
    }

    @Test(arguments: ["", "https://ollama.com", "http://tom:secret@127.0.0.1", "tom:secret@127.0.0.1:11434", "ftp://x", "http://", "http://evil%1b%5b2J.invalid:11434", "http://a%0d%0aX-Y.invalid"])
    func otherAddressesAreRefused(text: String) {
        #expect { try OllamaServer(text) } throws: { !"\($0)".contains("secret") }
    }

    @Test func anAnswerIsReadByteByByte() throws {
        let raw = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\ntransfer-encoding: Chunked\r\n\r\n6;x=y\r\nab\r\nc!\r\n1\r\nd\r\n0\r\nTrailer: 1\r\n\r\n"
        var reader = HTTPReplyReader(), reply: HTTPReply?
        for (i, byte) in raw.utf8.enumerated() {
            #expect(reply == nil, "whole too early, at byte \(i)")
            reply = try reader.add([byte])
        }
        #expect(reply == HTTPReply(status: 200, body: Data("ab\r\nc!d".utf8)))
        for bad in ["HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
                    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nabcdXX0\r\n\r\n"] {
            #expect(throws: HTTPFailure.self) { var r = HTTPReplyReader(); _ = try r.add(Array(bad.utf8)) }
        }
    }
}
