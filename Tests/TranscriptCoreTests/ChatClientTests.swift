import Foundation
import Testing
@testable import TranscriptCore

@Suite("OpenAI-compatible client")
struct ChatClientTests {
    let messages = [ChatMessage(role: .system, content: "You write text."), ChatMessage(role: .user, content: "Summarise.")]

    @Test("Responses API sends input and nested reasoning and reads output text")
    func responsesRequest() async throws {
        let stub = StubTransport(body: #"""
            {"status":"completed","output":[
              {"type":"reasoning","summary":[]},
              {"type":"message","role":"assistant","content":[
                {"type":"output_text","text":"  ### Topics\n"},
                {"type":"output_text","text":"All good.\n"}
              ]}
            ]}
            """#)
        let client = ChatClient(
            baseURL: URL(string: "https://api.openai.com/v1/")!, apiKey: "sk-test", model: "m",
            reasoning: .high, extraParameters: #"{"max_output_tokens":4000}"#, api: .responses, transport: stub.send
        )

        #expect(try await client.complete(messages) == "### Topics\nAll good.")
        let request = try #require(stub.requests.first)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let body = try #require(stub.sentBody())
        #expect(body["input"] as? [[String: String]] == messages.map { ["role": $0.role.rawValue, "content": $0.content] })
        #expect(body["messages"] == nil)
        #expect(body["store"] as? Bool == false)
        #expect(body["reasoning"] as? [String: String] == ["effort": "high"])
        #expect(body["max_output_tokens"] as? Int == 4000)
        #expect(client.hasExtraParameters)
        #expect(client.api == .responses)
        #expect(client.agentCLI == nil)
    }

    @Test("Responses API rejects incomplete, failed, and empty replies", arguments: [
        (#"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}"#, ChatClient.Failure.truncated),
        (#"{"status":"failed","error":{"message":"Model failed"}}"#, .responseFailed(message: "Model failed")),
        (#"{"status":"completed","output":[]}"#, .emptyReply),
        (#"{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[]}"#, .responseFailed(message: "content_filter")),
    ])
    func responsesFailure(body: String, failure: ChatClient.Failure) async {
        let stub = StubTransport(body: body)
        let client = ChatClient(
            baseURL: URL(string: "https://api.openai.com/v1")!, apiKey: nil, model: "m", api: .responses, transport: stub.send
        )
        await #expect(throws: failure) { try await client.complete(messages) }
    }

    @Test("OpenRouter receives nested reasoning object, others receive reasoning_effort", arguments: [
        ("https://openrouter.ai/api/v1", ReasoningEffort.high, #"{"effort":"high"}"# as String?, nil as String?),
        ("https://api.mistral.ai/v1", .off, nil, "none"),
        ("http://localhost:8080/v1", .medium, nil, "medium"),
    ])
    func reasoning(baseURL: String, effort: ReasoningEffort, object: String?, field: String?) async throws {
        let stub = StubTransport(body: #"{"choices":[{"message":{"role":"assistant","content":"Ok."}}]}"#)
        let client = ChatClient(baseURL: URL(string: baseURL)!, apiKey: nil, model: "m", reasoning: effort, transport: stub.send)

        _ = try await client.complete(messages)

        let body = try #require(stub.sentBody())
        let sentObject = try body["reasoning"].map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        #expect(sentObject == object)
        #expect(body["reasoning_effort"] as? String == field)
    }

    @Test("Extra parameters override top-level keys without deep merge")
    func extraParameters() async throws {
        let stub = StubTransport(body: #"{"choices":[{"message":{"role":"assistant","content":"Ok."}}]}"#)
        let client = ChatClient(
            baseURL: URL(string: "https://openrouter.ai/api/v1")!, apiKey: nil, model: "m",
            reasoning: .low, extraParameters: #"{"reasoning":{"max_tokens":4000}}"#, transport: stub.send
        )

        _ = try await client.complete(messages)
        let body = try #require(stub.sentBody())
        #expect(body["reasoning"] as? [String: Int] == ["max_tokens": 4000])
    }

    @Test("HTTP 402 maps to paymentRequired; 400/422 reports reasoning only if not overridden")
    func httpErrors() async {
        let payStub = StubTransport(status: 402, body: #"{"error":{"message":"No credit left"}}"#)
        let payClient = ChatClient(baseURL: URL(string: "https://x.example/v1")!, apiKey: nil, model: "m", transport: payStub.send)
        await #expect(throws: ChatClient.Failure.paymentRequired(message: "No credit left")) {
            try await payClient.complete(messages)
        }

        let overrideStub = StubTransport(status: 400, body: #"{"error":{"message":"bad reasoning"}}"#)
        let overrideClient = ChatClient(
            baseURL: URL(string: "https://openrouter.ai/api/v1")!, apiKey: nil, model: "m",
            reasoning: .high, extraParameters: #"{"reasoning":{"max_tokens":-1}}"#, transport: overrideStub.send
        )
        await #expect(throws: ChatClient.Failure.http(status: 400, message: "bad reasoning", reasoning: nil, hasExtraParameters: true)) {
            try await overrideClient.complete(messages)
        }
    }

    @Test("Mistral chunk content and think tags are cleaned")
    func chunksAndThinking() async throws {
        let chunkStub = StubTransport(body: #"""
            {"choices":[{"message":{"role":"assistant","content":[
              {"type":"thinking","thinking":[{"type":"text","text":"Hmm"}]},
              {"type":"text","text":"Answer "}
              ,{"type":"text","text":"text."}
            ]}}]}
            """#)
        let chunkClient = ChatClient(baseURL: URL(string: "https://api.mistral.ai/v1")!, apiKey: nil, model: "m", transport: chunkStub.send)
        #expect(try await chunkClient.complete(messages) == "Answer text.")

        let thinkStub = StubTransport(body: #"{"choices":[{"message":{"role":"assistant","content":"<think>plan</think> More.</thinking>Final."}}]}"#)
        let thinkClient = ChatClient(baseURL: URL(string: "https://x.example/v1")!, apiKey: nil, model: "m", transport: thinkStub.send)
        #expect(try await thinkClient.complete(messages) == "Final.")
    }

    @Test("truncation and unreachable loopback server map to typed failures")
    func truncationAndLoopback() async throws {
        let truncatedStub = StubTransport(body: #"{"choices":[{"message":{"role":"assistant","content":"Cut"},"finish_reason":"length"}]}"#)
        let truncatedClient = ChatClient(baseURL: URL(string: "https://x.example/v1")!, apiKey: nil, model: "m", transport: truncatedStub.send)
        await #expect(throws: ChatClient.Failure.truncated) {
            try await truncatedClient.complete(messages)
        }

        let localClient = ChatClient(baseURL: URL(string: "http://localhost:11434/v1")!, apiKey: nil, model: "m") { _ in
            throw URLError(.cannotConnectToHost)
        }
        await #expect(throws: ChatClient.Failure.localServerNotRunning(address: "localhost:11434", port: 11434)) {
            try await localClient.complete(messages)
        }

        let remoteClient = ChatClient(baseURL: URL(string: "https://api.mistral.ai/v1")!, apiKey: nil, model: "m") { _ in
            throw URLError(.cannotConnectToHost)
        }
        await #expect(throws: URLError.self) {
            try await remoteClient.complete(messages)
        }
    }
}
