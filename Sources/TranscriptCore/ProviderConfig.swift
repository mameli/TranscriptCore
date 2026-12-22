import Foundation

/// Wire protocol used for an OpenAI-compatible provider endpoint.
public enum ProviderAPI: String, Codable, CaseIterable, Hashable, Sendable {
    case chatCompletions = "chat_completions"
    case responses = "responses_api"
}

/// Reasoning effort level requested from a provider or coding agent CLI.
/// Sent as `reasoning.effort` for Responses and OpenRouter, otherwise as `reasoning_effort`.
public enum ReasoningEffort: String, Codable, CaseIterable, Hashable, Sendable {
    case off = "none", low, medium, high

    /// English display name; apps with localization catalogs can map each case directly.
    public var displayName: String {
        switch self {
        case .off: "Off"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }
}

/// Shared URL validation and address matching rules for HTTP providers.
public enum ProviderEndpoint {
    /// Plain HTTP is allowed only toward this Mac: to any other host, keys and text would travel unencrypted.
    public static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

    public enum ValidationError: LocalizedError, Equatable, Sendable {
        case invalidURL(String)
        case insecureURL(String)
        case noModel

        public var errorDescription: String? {
            switch self {
            case .invalidURL(let url):
                "Invalid provider URL: \"\(url)\" (http:// or https:// and an address are needed)."
            case .insecureURL(let url):
                "Plain-text provider URL: \"\(url)\". Use https://; http:// is allowed only for servers on this Mac."
            case .noModel:
                "No model is set for the provider."
            }
        }
    }

    /// Validates `baseURL` (and optionally `model` when `requireModel` is `true`).
    public static func validateBaseURL(_ baseURL: String, model: String? = nil, requireModel: Bool = false) throws -> URL {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host(), !host.isEmpty
        else { throw ValidationError.invalidURL(baseURL) }
        guard scheme == "https" || loopbackHosts.contains(host.lowercased()) else {
            throw ValidationError.insecureURL(baseURL)
        }
        if requireModel, (model ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError.noModel
        }
        return url
    }

    /// Whether `baseURL` points to a loopback address on this Mac.
    public static func isOnThisMac(_ baseURL: String) -> Bool {
        guard let host = URL(string: baseURL.trimmingCharacters(in: .whitespaces))?.host()?.lowercased() else {
            return false
        }
        return loopbackHosts.contains(host)
    }

    /// Whether two base URLs refer to the same endpoint, ignoring case, whitespace, and trailing slashes.
    public static func hasSameAddress(_ lhs: String, as rhs: String) -> Bool {
        normalize(lhs) == normalize(rhs)
    }

    private static func normalize(_ baseURL: String) -> String {
        baseURL.trimmingCharacters(in: .whitespaces).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
