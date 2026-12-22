import Foundation
import Testing
@testable import TranscriptCore

@Suite("Provider configuration and ExtraParameters")
struct ProviderConfigTests {
    @Test("validates https and loopback http, rejects insecure remote hosts and invalid URLs")
    func validateURL() throws {
        #expect(try ProviderEndpoint.validateBaseURL("https://openrouter.ai/api/v1").host() == "openrouter.ai")
        #expect(try ProviderEndpoint.validateBaseURL("http://localhost:11434/v1").port == 11434)
        #expect(try ProviderEndpoint.validateBaseURL("http://127.0.0.1:1234/v1").host() == "127.0.0.1")
        #expect(try ProviderEndpoint.validateBaseURL("http://[::1]:8080/v1").port == 8080)

        #expect(throws: ProviderEndpoint.ValidationError.insecureURL("http://192.168.1.10:8080/v1")) {
            try ProviderEndpoint.validateBaseURL("http://192.168.1.10:8080/v1")
        }
        #expect(throws: ProviderEndpoint.ValidationError.invalidURL("ftp://example.com")) {
            try ProviderEndpoint.validateBaseURL("ftp://example.com")
        }
        #expect(throws: ProviderEndpoint.ValidationError.noModel) {
            try ProviderEndpoint.validateBaseURL("https://openrouter.ai/api/v1", model: "   ", requireModel: true)
        }
    }

    @Test("checks loopback addresses and normalized address equality")
    func helpers() {
        #expect(ProviderEndpoint.isOnThisMac("http://localhost:11434/v1"))
        #expect(!ProviderEndpoint.isOnThisMac("https://api.mistral.ai/v1"))
        #expect(ProviderEndpoint.hasSameAddress(" https://API.Example.com/v1/ ", as: "https://api.example.com/v1"))
        #expect(!ProviderEndpoint.hasSameAddress("https://a.example/v1", as: "https://b.example/v1"))
    }

    @Test("ExtraParameters parses valid objects, rejects invalid JSON, non-objects, and reserved keys per API")
    func extraParameters() throws {
        #expect(try ExtraParameters.parse("   ").isEmpty)
        let parsed = try ExtraParameters.parse(#"{"temperature":0.2}"#)
        #expect(parsed["temperature"] as? Double == 0.2)

        #expect(throws: ExtraParameters.Problem.notJSON) {
            try ExtraParameters.parse("{bad")
        }
        #expect(throws: ExtraParameters.Problem.notAnObject) {
            try ExtraParameters.parse("[1, 2]")
        }
        #expect(throws: ExtraParameters.Problem.reserved("model")) {
            try ExtraParameters.parse(#"{"model":"x"}"#)
        }
        #expect(throws: ExtraParameters.Problem.reserved("messages")) {
            try ExtraParameters.parse(#"{"messages":[]}"#, api: .chatCompletions)
        }
        #expect(throws: ExtraParameters.Problem.reserved("input")) {
            try ExtraParameters.parse(#"{"input":[]}"#, api: .responses)
        }
        #expect(try !ExtraParameters.parse(#"{"messages":[]}"#, api: .responses).isEmpty)
    }

    @Test("LogRedaction masks URLs and macOS paths; Error.logCode omits descriptions")
    func redactionAndLogCode() {
        let error = NSError(domain: "NSCocoaErrorDomain", code: 260, userInfo: [NSLocalizedDescriptionKey: "/Users/alice/secret.md"])
        #expect(error.logCode == "NSCocoaErrorDomain 260")
        let redacted = LogRedaction.redact("POST https://corp.example/v1 failed reading /Users/alice/Notes/secret.md and file:///tmp/a")
        #expect(!redacted.contains("corp.example"))
        #expect(!redacted.contains("alice"))
        #expect(!redacted.contains("secret.md"))
        #expect(redacted.contains("<address>"))
        #expect(redacted.contains("<path>"))
    }
}
