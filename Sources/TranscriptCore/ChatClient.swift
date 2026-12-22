import Foundation

public struct ChatMessage: Codable, Equatable, Sendable {
    public enum Sender: String, Codable, Sendable {
        case system, user, assistant
    }

    public let role: Sender
    public let content: String

    public init(role: Sender, content: String) {
        self.role = role
        self.content = content
    }
}

/// Client for OpenAI-compatible Chat Completions (`/chat/completions`) and Responses (`/responses`) APIs:
/// remote providers and local servers such as llama.cpp, Ollama, or LM Studio.
public struct ChatClient: Sendable {
    /// Pause schedule for transient retryable failures.
    public struct RetryPolicy: Equatable, Sendable {
        public let waits: [Duration]
        /// A provider asking to wait longer than this via `Retry-After` is not waited for.
        public let longestWait: Duration

        public init(waits: [Duration], longestWait: Duration) {
            self.waits = waits
            self.longestWait = longestWait
        }

        /// Short retries for interactive flows where the user is waiting (e.g. dictation paste).
        public static let interactive = RetryPolicy(waits: [.seconds(1), .seconds(3)], longestWait: .seconds(5))
        /// Longer retries for background processing (e.g. meeting summaries).
        public static let batch = RetryPolicy(waits: [.seconds(5), .seconds(20)], longestWait: .seconds(60))
    }

    public enum Failure: LocalizedError, Equatable, Sendable {
        /// The provider answered with an HTTP error. When it refused the request (400, 422),
        /// `reasoning` and `hasExtraParameters` report what the request added beyond plain defaults.
        case http(
            status: Int,
            message: String,
            reasoning: ReasoningEffort? = nil,
            hasExtraParameters: Bool = false
        )
        /// No usable text in the reply.
        case emptyReply
        /// The model stopped at the length limit: the reply is cut short.
        case truncated
        /// A Responses API call returned an explicit failure or incomplete non-length status.
        case responseFailed(message: String)
        /// The provider answered HTTP 402 (payment required / credit exhausted).
        case paymentRequired(message: String)
        /// Nothing answers at a loopback server's address on this Mac (`host:port`).
        case localServerNotRunning(address: String, port: Int?)

        public var errorDescription: String? {
            switch self {
            case .http(let status, let message, let reasoning, let hasExtraParameters):
                Self.withSettings(
                    "The provider answered with error \(status): \(message)",
                    reasoning,
                    hasExtraParameters
                )
            case .emptyReply:
                "The provider returned no text."
            case .truncated:
                "The model's reply was cut off by the length limit."
            case .responseFailed(let message):
                "The provider could not complete the response: \(message)"
            case .paymentRequired(let message):
                message.isEmpty ? "Payment required by the provider (error 402)." : "Payment required by the provider (error 402): \(message)"
            case .localServerNotRunning(let address, 11434):
                "Nothing answers at \(address): Ollama is not open. Start Ollama, then try again."
            case .localServerNotRunning(let address, 1234):
                "Nothing answers at \(address): LM Studio's server is not running. Start it in LM Studio's Developer tab, then try again."
            case .localServerNotRunning(let address, _):
                "Nothing answers at \(address): the server on this Mac (llama.cpp, Ollama or LM Studio) is not running. Start it, then try again."
            }
        }

        private static func withSettings(
            _ error: String,
            _ reasoning: ReasoningEffort?,
            _ hasExtraParameters: Bool
        ) -> String {
            let settings: String? = switch (reasoning, hasExtraParameters) {
            case (let reasoning?, true):
                "The profile sets Reasoning: \(reasoning.displayName) and Extra parameters."
            case (let reasoning?, false):
                "The profile sets Reasoning: \(reasoning.displayName)."
            case (nil, true):
                "The profile sets Extra parameters."
            case (nil, false):
                nil
            }
            guard let settings else { return error }
            // A message cut at 300 characters ends with "…": no full stop after it.
            return error + (error.last.map { ".!?…".contains($0) } == true ? " " : ". ") + settings
        }
    }

    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public let baseURL: URL
    private let apiKey: String?
    public let model: String
    public let api: ProviderAPI
    public let reasoning: ReasoningEffort?
    private let extraParameters: String?
    private var transport: Transport

    public init(
        baseURL: URL,
        apiKey: String?,
        model: String,
        reasoning: ReasoningEffort? = nil,
        extraParameters: String? = nil,
        api: ProviderAPI = .chatCompletions,
        transport: @escaping Transport
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.api = api
        self.reasoning = reasoning
        self.extraParameters = extraParameters
        self.transport = transport
    }

    /// Whether requests carry Extra parameters, without revealing which.
    public var hasExtraParameters: Bool {
        !((try? ExtraParameters.parse(extraParameters ?? "", api: api).isEmpty) ?? true)
    }

    /// The coding agent CLI backing this client, or `nil` for an HTTP provider.
    public var agentCLI: AgentCLI? {
        AgentCLI.allCases.first { $0.baseURL == baseURL.absoluteString }
    }

    /// Returns a copy of this client whose underlying transport is wrapped by `transform`.
    /// Useful for app-specific logging, recording, or fallback instrumentation.
    public func withTransport(_ transform: (@escaping Transport) -> Transport) -> ChatClient {
        var client = self
        client.transport = transform(transport)
        return client
    }

    /// Returns a copy of this client that retries transient failures according to `policy`.
    /// Retries missing/lost connections and HTTP 408, 429, 5xx responses, honoring `Retry-After`
    /// when it does not exceed `policy.longestWait`.
    /// Does not retry timeouts or client request errors (400, 401, 402, ...).
    public func retrying(
        policy: RetryPolicy = .batch,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) -> ChatClient {
        var client = self
        let transport = self.transport
        client.transport = { request in
            var pauses = policy.waits[...]
            while true {
                let wait: Duration
                do {
                    let (data, response) = try await transport(request)
                    guard Self.passesByItself(status: response.statusCode),
                          let pause = pauses.popFirst(),
                          case let asked = Self.retryAfter(response) ?? .zero,
                          asked <= policy.longestWait
                    else { return (data, response) }
                    wait = max(pause, asked)
                } catch let error as URLError where Self.passingErrors.contains(error.code) {
                    guard let pause = pauses.popFirst() else { throw error }
                    wait = pause
                }
                try await sleep(wait)
            }
        }
        return client
    }

    private static func passesByItself(status: Int) -> Bool {
        status == 408 || status == 429 || (500..<600).contains(status)
    }

    private static let passingErrors: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
    ]

    /// Seconds requested in `Retry-After`; the HTTP-date form is ignored.
    private static func retryAfter(_ response: HTTPURLResponse) -> Duration? {
        guard let seconds = response.value(forHTTPHeaderField: "Retry-After")
            .flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
              seconds >= 0
        else { return nil }
        return .seconds(min(seconds, 86_400))
    }

    public func complete(_ messages: [ChatMessage]) async throws -> String {
        let extra = try ExtraParameters.parse(extraParameters ?? "", api: api)
        var request = URLRequest(url: baseURL.appending(path: api == .responses ? "responses" : "chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let body: Data
        let reasoningKey: String
        if api == .responses {
            body = try JSONEncoder().encode(
                ResponsesRequest(model: model, input: messages, reasoning: reasoning.map(RequestBody.Reasoning.init))
            )
            reasoningKey = "reasoning"
        } else {
            let chatBody = RequestBody(
                model: model,
                messages: messages,
                reasoning: reasoning,
                openRouter: Self.isOpenRouter(baseURL)
            )
            body = try JSONEncoder().encode(chatBody)
            reasoningKey = chatBody.reasoningKey.stringValue
        }
        request.httpBody = try ExtraParameters.applying(extra, to: body)

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport(request)
        } catch let error as URLError where error.code == .cannotConnectToHost {
            guard let host = baseURL.host(), ProviderEndpoint.loopbackHosts.contains(host.lowercased()) else {
                throw error
            }
            throw Failure.localServerNotRunning(
                address: host + (baseURL.port.map { ":\($0)" } ?? ""),
                port: baseURL.port
            )
        }
        guard (200..<300).contains(response.statusCode) else {
            let message = Self.errorMessage(in: data)
            if response.statusCode == 402 {
                throw Failure.paymentRequired(message: message)
            }
            let refused = [400, 422].contains(response.statusCode)
            // The menu's level is not named when Extra parameters replaced it: it was not sent.
            let sentReasoning = extra[reasoningKey] == nil ? reasoning : nil
            throw Failure.http(
                status: response.statusCode,
                message: message,
                reasoning: refused ? sentReasoning : nil,
                hasExtraParameters: refused && !extra.isEmpty
            )
        }
        let content: String?
        if api == .responses {
            let result = try? JSONDecoder().decode(ResponsesResponse.self, from: data)
            if result?.error != nil { throw Failure.responseFailed(message: Self.errorMessage(in: data)) }
            if result?.status == "incomplete" {
                let reason = result?.incompleteDetails?.reason ?? "incomplete"
                throw reason == "max_output_tokens" ? Failure.truncated : Failure.responseFailed(message: reason)
            }
            guard result?.status == "completed" else { throw Failure.emptyReply }
            content = result?.output?
                .filter { $0.type == "message" && $0.role == "assistant" }
                .flatMap { $0.content ?? [] }
                .filter { $0.type == "output_text" }
                .compactMap(\.text).joined()
        } else {
            let choice = (try? JSONDecoder().decode(ResponseBody.self, from: data))?.choices.first
            guard choice?.finishReason != "length" else { throw Failure.truncated }
            content = choice?.message.content
        }
        guard let content,
              case let reply = Self.removingThinking(content).trimmingCharacters(in: .whitespacesAndNewlines),
              !reply.isEmpty
        else {
            throw Failure.emptyReply
        }
        return reply
    }

    /// OpenRouter takes reasoning under `reasoning.effort`; every other Chat Completions provider under `reasoning_effort`.
    private static func isOpenRouter(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        return host == "openrouter.ai" || host.hasSuffix(".openrouter.ai")
    }

    /// Some models emit `<think>` or `<thinking>` blocks in the reply, sometimes without an opening tag.
    private static func removingThinking(_ reply: String) -> String {
        let ends = ["</think>", "</thinking>"].compactMap { reply.range(of: $0, options: .backwards)?.upperBound }
        return ends.max().map { String(reply[$0...]) } ?? reply
    }

    /// Extracts the OpenAI-style error message (`{"error":{"message":…}}`) or raw body text, truncated at 300 chars.
    public static func errorMessage(in data: Data) -> String {
        struct ErrorBody: Decodable {
            struct Detail: Decodable { let message: String }
            let error: Detail
        }
        let message = ((try? JSONDecoder().decode(ErrorBody.self, from: data))?.error.message ?? String(decoding: data, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return message.count > 300 ? message.prefix(300).trimmingCharacters(in: .whitespacesAndNewlines) + "…" : message
    }

    private struct ResponsesRequest: Encodable {
        let model: String
        let input: [ChatMessage]
        let reasoning: RequestBody.Reasoning?
        let store = false
    }

    private struct ResponsesResponse: Decodable {
        struct Output: Decodable {
            struct Content: Decodable {
                let type: String
                let text: String?
            }
            let type: String
            let role: String?
            let content: [Content]?
        }
        struct IncompleteDetails: Decodable {
            let reason: String?
        }
        struct ErrorDetail: Decodable {
            let message: String
        }
        let status: String
        let output: [Output]?
        let incompleteDetails: IncompleteDetails?
        let error: ErrorDetail?

        enum CodingKeys: String, CodingKey {
            case status, output, error
            case incompleteDetails = "incomplete_details"
        }
    }

    private struct RequestBody: Encodable {
        struct Reasoning: Encodable {
            let effort: ReasoningEffort
        }
        let model: String
        let messages: [ChatMessage]
        /// OpenRouter: `"reasoning": {"effort": "high"}`.
        let reasoning: Reasoning?
        /// Everyone else, as OpenAI: `"reasoning_effort": "high"`. Both are left out when `nil`.
        let reasoningEffort: ReasoningEffort?
        /// The key the reasoning level goes under for this provider.
        let reasoningKey: CodingKeys

        init(model: String, messages: [ChatMessage], reasoning: ReasoningEffort?, openRouter: Bool) {
            self.model = model
            self.messages = messages
            self.reasoning = openRouter ? reasoning.map(Reasoning.init) : nil
            reasoningEffort = openRouter ? nil : reasoning
            reasoningKey = openRouter ? .reasoning : .reasoningEffort
        }

        enum CodingKeys: String, CodingKey {
            case model, messages, reasoning
            case reasoningEffort = "reasoning_effort"
        }
    }

    private struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?

                /// Mistral, when the model reasons, sends a list of chunks instead of text:
                /// the answer is in `text` chunks, the reasoning in `thinking` ones.
                struct Chunk: Decodable {
                    let type: String
                    let text: String?
                }

                enum CodingKeys: String, CodingKey { case content }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    if let text = try? container.decodeIfPresent(String.self, forKey: .content) {
                        content = text
                    } else if let chunks = try? container.decodeIfPresent([Chunk].self, forKey: .content) {
                        content = chunks.filter { $0.type == "text" }.compactMap(\.text).joined()
                    } else {
                        content = nil
                    }
                }
            }
            let message: Message
            let finishReason: String?

            enum CodingKeys: String, CodingKey {
                case message
                case finishReason = "finish_reason"
            }
        }
        let choices: [Choice]
    }
}
