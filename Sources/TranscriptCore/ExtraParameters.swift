import Foundation

/// A JSON object of extra request parameters written by the user, added to every request as written.
/// Each top-level key replaces what the app would send for it, with no deep merge.
public enum ExtraParameters {
    /// Top-level keys written by the client itself for `api`: the user cannot replace them.
    public static func reservedKeys(for api: ProviderAPI) -> [String] {
        ["model", api == .responses ? "input" : "messages"]
    }

    public enum Problem: LocalizedError, Equatable, Sendable {
        case notJSON
        case notAnObject
        case reserved(String)

        public var errorDescription: String? {
            switch self {
            case .notJSON:
                "Extra parameters: this is not valid JSON."
            case .notAnObject:
                "Extra parameters: write a JSON object, between { and }."
            case .reserved(let key):
                "Extra parameters: \"\(key)\" is set automatically and cannot be replaced."
            }
        }
    }

    /// Parses and validates `text`; blank text produces an empty dictionary.
    public static func parse(_ text: String, api: ProviderAPI = .chatCompletions) throws -> [String: Any] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [:] }
        guard let value = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: .fragmentsAllowed) else {
            throw Problem.notJSON
        }
        guard let object = value as? [String: Any] else { throw Problem.notAnObject }
        if let key = reservedKeys(for: api).first(where: { object[$0] != nil }) { throw Problem.reserved(key) }
        return object
    }

    /// Merges `parameters` into `body`, replacing any top-level keys of the same name.
    public static func applying(_ parameters: [String: Any], to body: Data) throws -> Data {
        guard !parameters.isEmpty, var object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return body
        }
        object.merge(parameters) { _, written in written }
        return try JSONSerialization.data(withJSONObject: object)
    }
}
