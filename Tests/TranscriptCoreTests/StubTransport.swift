import Foundation
import TranscriptCore

/// Records requests and returns prepared replies: no network calls.
final class StubTransport: @unchecked Sendable {
    private(set) var requests: [URLRequest] = []
    private let respond: (Int) -> (status: Int, body: String)

    init(status: Int = 200, body: String) {
        respond = { _ in (status, body) }
    }

    init(reply: @escaping (Int) -> String) {
        respond = { index in
            let content = String(data: try! JSONEncoder().encode(reply(index)), encoding: .utf8)!
            return (200, #"{"choices":[{"message":{"role":"assistant","content":"# + content + "}}]}")
        }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = respond(requests.count)
        requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }

    func sentBody(_ index: Int = 0) -> [String: Any]? {
        requests[index].httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}

/// Captures raw HTTP response bodies produced by `ChatClient.withTransport`.
actor ResponseRecorder {
    private(set) var bodies: [Data] = []

    nonisolated func wrap(_ next: @escaping ChatClient.Transport) -> ChatClient.Transport {
        { request in
            let (data, response) = try await next(request)
            await self.append(data)
            return (data, response)
        }
    }

    private func append(_ data: Data) {
        bodies.append(data)
    }
}

let testIdentity = AppIdentity(
    name: "TestApp",
    slug: "testapp",
    systemPrompt: "You write text for TestApp. You have no tools and you are not working on code: reply only with the text the instructions ask for, nothing before or after it."
)
