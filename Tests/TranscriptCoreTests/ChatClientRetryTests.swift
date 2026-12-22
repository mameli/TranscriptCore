import Foundation
import Testing
import TranscriptCore

private final class FlakyTransport: @unchecked Sendable {
    enum Answer {
        case reply(String)
        case status(Int, retryAfter: String? = nil)
        case error(URLError.Code)
    }

    private let lock = NSLock()
    private let answer: (Int) -> Answer
    private var sent = 0
    private var slept: [Duration] = []

    var requests: Int { lock.withLock { sent } }
    var waits: [Duration] { lock.withLock { slept } }

    init(_ answer: @escaping (Int) -> Answer) {
        self.answer = answer
    }

    convenience init(_ answers: Answer...) {
        self.init { $0 < answers.count ? answers[$0] : .reply("All good.") }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let index = lock.withLock {
            sent += 1
            return sent - 1
        }
        let (status, body, headers): (Int, String, [String: String]?)
        switch answer(index) {
        case .reply(let text):
            let content = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
            (status, body, headers) = (200, #"{"choices":[{"message":{"role":"assistant","content":"# + content + "}}]}", nil)
        case .status(let code, let retryAfter):
            (status, body, headers) = (code, #"{"error":{"message":"busy"}}"#, retryAfter.map { ["Retry-After": $0] })
        case .error(let code):
            throw URLError(code)
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }

    func sleep(_ wait: Duration) async throws {
        lock.withLock { slept.append(wait) }
    }
}

@Suite("ChatClient retry policies")
struct ChatClientRetryTests {
    let messages = [ChatMessage(role: .user, content: "Summarise.")]

    @Test("interactive policy uses short pauses; batch policy uses longer pauses", arguments: [
        (ChatClient.RetryPolicy.interactive, [Duration.seconds(1), .seconds(3)]),
        (.batch, [.seconds(5), .seconds(20)]),
    ] as [(ChatClient.RetryPolicy, [Duration])])
    func policies(policy: ChatClient.RetryPolicy, expectedWaits: [Duration]) async throws {
        let transport = FlakyTransport(.status(503), .status(503))
        let client = ChatClient(baseURL: URL(string: "https://x.example/v1")!, apiKey: nil, model: "m", transport: transport.send)
            .retrying(policy: policy, sleep: transport.sleep)

        #expect(try await client.complete(messages) == "All good.")
        #expect(transport.requests == 3)
        #expect(transport.waits == expectedWaits)
    }

    @Test("retries cannotConnectToHost even on loopback before mapping to localServerNotRunning")
    func retriesLoopbackConnectionRefused() async throws {
        let transport = FlakyTransport(.error(.cannotConnectToHost))
        let client = ChatClient(baseURL: URL(string: "http://localhost:11434/v1")!, apiKey: nil, model: "m", transport: transport.send)
            .retrying(policy: .interactive, sleep: transport.sleep)

        #expect(try await client.complete(messages) == "All good.")
        #expect(transport.requests == 2)
        #expect(transport.waits == [.seconds(1)])

        let alwaysDown = FlakyTransport { _ in .error(.cannotConnectToHost) }
        let downClient = ChatClient(baseURL: URL(string: "http://localhost:11434/v1")!, apiKey: nil, model: "m", transport: alwaysDown.send)
            .retrying(policy: .interactive, sleep: alwaysDown.sleep)
        await #expect(throws: ChatClient.Failure.localServerNotRunning(address: "localhost:11434", port: 11434)) {
            try await downClient.complete(messages)
        }
        #expect(alwaysDown.requests == 3)
    }

    @Test("does not retry client errors including 402")
    func refusedNotRetried() async {
        for status in [400, 401, 402, 404, 422] {
            let transport = FlakyTransport { _ in .status(status) }
            let client = ChatClient(baseURL: URL(string: "https://x.example/v1")!, apiKey: nil, model: "m", transport: transport.send)
                .retrying(policy: .batch, sleep: transport.sleep)
            await #expect(throws: ChatClient.Failure.self) { try await client.complete(messages) }
            #expect(transport.requests == 1)
        }
    }

    @Test("honors Retry-After within policy.longestWait and gives up above it")
    func retryAfter() async throws {
        let ok = FlakyTransport(.status(429, retryAfter: "30"), .status(429, retryAfter: "2"))
        let okClient = ChatClient(baseURL: URL(string: "https://x.example/v1")!, apiKey: nil, model: "m", transport: ok.send)
            .retrying(policy: .batch, sleep: ok.sleep)
        #expect(try await okClient.complete(messages) == "All good.")
        #expect(ok.waits == [.seconds(30), .seconds(20)])

        let tooLong = FlakyTransport(.status(429, retryAfter: "10"))
        let interactiveClient = ChatClient(baseURL: URL(string: "https://x.example/v1")!, apiKey: nil, model: "m", transport: tooLong.send)
            .retrying(policy: .interactive, sleep: tooLong.sleep)
        await #expect(throws: ChatClient.Failure.http(status: 429, message: "busy")) {
            try await interactiveClient.complete(messages)
        }
        #expect(tooLong.requests == 1)
    }
}
