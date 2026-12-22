import Foundation

/// Identifies the host app when running coding agent CLIs (temp directories, agent names,
/// session titles, shell lookup markers, and system prompt).
public struct AppIdentity: Equatable, Sendable {
    /// Display name used for temp folder prefixes and OpenCode session titles (e.g. `"Dimmela"`, `"Takku"`).
    public let name: String
    /// Lowercase ASCII identifier used for agent names, tool sentinels, and shell markers (e.g. `"dimmela"`, `"takku"`).
    public let slug: String
    /// System prompt sent to coding agents that allow replacing their built-in prompt.
    public let systemPrompt: String

    public init(name: String, slug: String, systemPrompt: String) {
        self.name = name
        self.slug = slug
        self.systemPrompt = systemPrompt
    }

    var shellMarker: String { "\(slug.uppercased())_FOUND=" }
    var modelListPlaceholder: String { "\(slug)-lists-models" }
    var copilotDisabledTool: String { "\(slug)_none" }
    var openCodeAgent: String { slug }
    var openCodeTitle: String { name }
    var openCodeWorkFolderName: String { "\(name)-opencode-work" }
    var antigravityAgent: String { slug }
    var locatePrefix: String { "\(name)-locate-" }

    func tempFolderPrefix(for cli: AgentCLI) -> String {
        "\(name)-\(cli.rawValue)-"
    }
}
