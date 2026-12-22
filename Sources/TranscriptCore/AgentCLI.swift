import Foundation

/// A coding agent's CLI, installed and signed in by the user, acting as an LLM provider paid by
/// their plan. Each Chat Completions request is executed as one isolated CLI run (see `Runner`),
/// with no user coding setup, no tools, no persisted session, and no API keys from the environment.
public enum AgentCLI: String, CaseIterable, Sendable {
    case codex, copilot, claude, opencode, pi, mu, antigravity

    public var name: String {
        switch self {
        case .codex: "Codex"
        case .copilot: "GitHub Copilot"
        case .claude: "Claude Code"
        case .opencode: "OpenCode"
        case .pi: "Pi"
        case .mu: "Mu"
        case .antigravity: "Antigravity"
        }
    }

    var command: String { self == .antigravity ? "agy" : rawValue }

    /// Marker scheme identifying a profile backed by this CLI. Never contacted over the network.
    public var baseURL: String { "\(rawValue)://this-mac" }

    /// Conservative context budget for agent CLI models after their built-in instructions.
    public static let contextTokens = 128_000

    /// What installs the CLI, for a user who does not have it.
    public var installCommand: String {
        switch self {
        case .codex: "brew install codex"
        case .copilot: "brew install --cask copilot-cli"
        case .claude: "curl -fsSL https://claude.ai/install.sh | bash"
        case .opencode: "curl -fsSL https://opencode.ai/install | bash"
        case .pi: "npm install -g @earendil-works/pi-coding-agent"
        case .mu: "brew install mameli/mu/mu"
        case .antigravity: "curl -fsSL https://antigravity.google/cli/install.sh | bash"
        }
    }

    /// What signs the user in, in Terminal.
    public var signInCommand: String {
        switch self {
        case .codex: "codex login"
        case .copilot: "copilot login"
        case .claude: "claude auth login"
        case .opencode: "opencode auth login"
        case .pi: "pi"
        case .mu: "mu auth login <provider>"
        // Antigravity signs in when started with no arguments.
        case .antigravity: "agy"
        }
    }

    /// Default reasoning effort for a newly created profile of this CLI.
    /// Codex refuses no reasoning at all; Copilot's own model refuses any level; OpenCode uses
    /// model variants; Antigravity defaults to High without `--effort`; several Mu models refuse Off.
    public var defaultReasoning: ReasoningEffort? {
        switch self {
        case .codex, .antigravity, .mu: .low
        case .claude, .pi: .off
        case .copilot, .opencode: nil
        }
    }

    /// Whether the profile editor should offer "Model default" for reasoning.
    /// Pi's own default comes from the user's coding config (often high), so an explicit level is always sent.
    public var offersDefaultReasoning: Bool { self != .pi }

    // MARK: - Models

    /// A model offered by the agent and the reasoning levels it accepts (`nil` when unknown).
    public struct Model: Codable, Hashable, Sendable {
        public var name: String
        public var reasoning: [ReasoningEffort]?

        public init(_ name: String, reasoning: [ReasoningEffort]? = nil) {
            self.name = name
            self.reasoning = reasoning
        }
    }

    /// Whether the agent picks a model when none is configured.
    /// OpenCode, Pi, and Mu have no built-in default independent of user settings.
    public var hasDefaultModel: Bool { self != .opencode && self != .pi && self != .mu }

    /// Models that need no CLI invocation to list. Claude Code exposes no listing command and its
    /// aliases lag behind, so full versioned model IDs are listed here.
    public var fixedModels: [Model]? {
        switch self {
        case .claude: ["claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"].map { Model($0) }
        case .codex, .copilot, .opencode, .pi, .mu, .antigravity: nil
        }
    }

    func modelListArguments(folder: URL, identity: AppIdentity) -> [String]? {
        switch self {
        case .codex: ["debug", "models"]
        case .copilot:
            arguments(model: identity.modelListPlaceholder, reasoning: nil, folder: folder, identity: identity)
                + ["--log-level", "all"]
        case .opencode: ["models", "--standalone"]
        case .pi: ["--list-models", "--offline"]
        case .mu: ["--no-config", "models", "--json"]
        case .antigravity: ["models"]
        case .claude: nil
        }
    }

    /// Extracts the raw listing payload from stdout or, for Copilot, from its debug logs.
    func modelListing(output: Data, status: Int32, scratch: URL) -> Data? {
        guard self == .copilot else { return status == 0 ? output : nil }
        let logs = scratch.appending(path: "home/logs")
        let files = (try? FileManager.default.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "log" }.compactMap { try? Data(contentsOf: $0) }.reduce(Data(), +)
    }

    func models(fromListing data: Data) -> [Model] {
        switch self {
        case .codex:
            let models = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["models"] as? [[String: Any]] ?? []
            return models.compactMap { model in
                guard model["visibility"] as? String == "list", let slug = model["slug"] as? String else { return nil }
                let levels = (model["supported_reasoning_levels"] as? [[String: Any]])?
                    .compactMap { ($0["effort"] as? String).flatMap(ReasoningEffort.init) }
                return Model(slug, reasoning: levels)
            }
        case .opencode:
            return String(decoding: data, as: UTF8.self).split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.contains("/") && !$0.contains(" ") }
                .map { Model($0) }
        case .pi:
            return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { row in
                let columns = row.split(whereSeparator: \.isWhitespace)
                guard columns.count >= 2, columns[0] != "provider" else { return nil }
                return Model("\(columns[0])/\(columns[1])")
            }
        case .mu:
            let models = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
            let order = ReasoningEffort.allCases
            return models.compactMap { model in
                guard let id = model["id"] as? String else { return nil }
                let levels = (model["reasoning_efforts"] as? [String])?
                    .compactMap(ReasoningEffort.init)
                return Model(id, reasoning: levels.map { parsed in order.filter(parsed.contains) })
            }
        case .copilot:
            // Chat models enabled in the picker for the user's plan/org; `policy` may be omitted on newer CLI versions.
            let catalog = String(decoding: data, as: UTF8.self).split(separator: "\n").last { $0.contains("fetched model catalog") }
            guard let catalog, let brace = catalog.firstIndex(of: "{"),
                  let entry = (try? JSONSerialization.jsonObject(with: Data(catalog[brace...].utf8))) as? [String: Any],
                  let listed = entry["models"] as? String,
                  let models = (try? JSONSerialization.jsonObject(with: Data(listed.utf8))) as? [[String: Any]]
            else { return [] }
            return models.compactMap { model -> Model? in
                let policy = (model["policy"] as? [String: Any])?["state"] as? String
                guard model["model_picker_enabled"] as? Bool == true,
                      (model["capabilities"] as? [String: Any])?["type"] as? String == "chat",
                      policy == nil || policy == "enabled"
                else { return nil }
                return (model["id"] as? String).map { Model($0) }
            }
        case .antigravity:
            // `id<tab>display name`, one per model+level (e.g. `gemini-4-neon-high`); collapse by model name.
            var models: [Model] = []
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                guard let id = line.split(separator: "\t").first.map({ $0.trimmingCharacters(in: .whitespaces) }),
                      line.contains("\t"), !id.isEmpty, !id.contains(" "), !id.contains("orchestrator")
                else { continue }
                let (name, level) = Self.antigravityLevel(in: id)
                if let index = models.firstIndex(where: { $0.name == name }) {
                    if let level { models[index].reasoning = (models[index].reasoning ?? []) + [level] }
                } else {
                    models.append(Model(name, reasoning: level.map { [$0] } ?? []))
                }
            }
            let order = ReasoningEffort.allCases
            return models.map { model in Model(model.name, reasoning: order.filter { (model.reasoning ?? []).contains($0) }) }
        case .claude:
            return []
        }
    }

    /// Antigravity lists models with a level suffix (`gemini-3.8-flash-low`) and accepts them
    /// without it plus `--effort low`. `xhigh` and `max` stay part of the model name.
    static func antigravityLevel(in id: String) -> (name: String, level: ReasoningEffort?) {
        for level in [ReasoningEffort.low, .medium, .high] where id.hasSuffix("-\(level.rawValue)") {
            return (String(id.dropLast(level.rawValue.count + 1)), level)
        }
        return (id, nil)
    }

    static func antigravityNamesLevel(_ model: String) -> Bool {
        ["low", "medium", "high", "xhigh", "max"].contains { model.hasSuffix("-\($0)") }
    }

    /// Reasoning levels offered for `model` (empty string means the agent's default) among `models`:
    /// `nil` hides the picker, an empty array disables it.
    public func reasoningLevels(for model: String, in models: [Model]?) -> [ReasoningEffort]? {
        let all = ReasoningEffort.allCases
        switch self {
        case .opencode:
            return nil
        case .copilot:
            return Self.isCopilotAuto(model) ? [] : all
        case .claude, .pi:
            return all
        case .mu:
            let model = model.trimmingCharacters(in: .whitespaces)
            return models?.first { $0.name == model }?.reasoning.map { levels in all.filter(levels.contains) } ?? all
        case .codex:
            let model = model.trimmingCharacters(in: .whitespaces)
            let known = (models ?? []).compactMap(\.reasoning)
            if model.isEmpty, !known.isEmpty {
                return all.filter { level in known.allSatisfy { $0.contains(level) } }
            }
            return models?.first { $0.name == model }?.reasoning.map { levels in all.filter(levels.contains) } ?? all
        case .antigravity:
            let model = model.trimmingCharacters(in: .whitespaces)
            let levels: [ReasoningEffort] = [.low, .medium, .high]
            if model.isEmpty { return levels }
            if Self.antigravityNamesLevel(model) { return [] }
            return models?.first { $0.name == model }?.reasoning ?? levels
        }
    }

    private static func isCopilotAuto(_ model: String) -> Bool {
        let model = model.trimmingCharacters(in: .whitespaces).lowercased()
        return model.isEmpty || model == "auto"
    }

    // MARK: - Run configuration

    private var replacesSystemPrompt: Bool {
        self == .claude || self == .opencode || self == .pi || self == .mu || self == .antigravity
    }

    func input(instructions: String, prompt: String) -> String {
        let preamble = replacesSystemPrompt ? "" : """
            You are not working on code now. Do not run commands, read files or use any tool: \
            reply only with the text the instructions below ask for, nothing before or after it.


            """
        return """
            \(preamble)<instructions>
            \(instructions)
            </instructions>

            <request>
            \(prompt)
            </request>
            """
    }

    /// Antigravity reads stdin prompts only as a single JSON event line.
    func standardInput(_ input: String) -> Data {
        guard self == .antigravity else { return Data(input.utf8) }
        let message: [String: Any] = ["event": "user", "message": ["role": "user", "content": input]]
        return ((try? JSONSerialization.data(withJSONObject: message)) ?? Data()) + Data("\n".utf8)
    }

    func arguments(
        model: String,
        reasoning: ReasoningEffort?,
        folder: URL,
        identity: AppIdentity,
        timeout: Duration = .seconds(900),
        retries: Int? = nil
    ) -> [String] {
        let model = model.trimmingCharacters(in: .whitespaces)
        switch self {
        case .codex:
            var arguments = [
                "exec", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules",
                "--sandbox", "read-only", "--color", "never", "--json",
                "-c", "project_doc_max_bytes=0",
                "-c", "web_search=\"disabled\"",
            ]
            for feature in ["shell_tool", "unified_exec", "apps", "browser_use", "computer_use", "in_app_browser", "hooks", "memories", "plugins"] {
                arguments += ["--disable", feature]
            }
            arguments += ["-C", folder.path]
            if !model.isEmpty { arguments += ["-m", model] }
            if let reasoning { arguments += ["-c", "model_reasoning_effort=\"\(reasoning.rawValue)\""] }
            arguments.append("-")
            return arguments
        case .copilot:
            var arguments = [
                "-C", folder.path, "--output-format", "json", "--no-color",
                "--available-tools=\(identity.copilotDisabledTool)", "--no-custom-instructions", "--disable-builtin-mcps",
                "--no-ask-user", "--no-remote-export", "--no-auto-update", "--disable-client-telemetry",
            ]
            if !model.isEmpty { arguments += ["--model", model] }
            if let reasoning, !Self.isCopilotAuto(model) { arguments += ["--reasoning-effort", reasoning.rawValue] }
            return arguments
        case .claude:
            // Not `--bare`: it ignores the plan's sign-in.
            var arguments = [
                "-p", "--output-format", "json", "--safe-mode", "--setting-sources", "", "--tools", "",
                "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
                "--system-prompt", identity.systemPrompt,
            ]
            if !model.isEmpty { arguments += ["--model", model] }
            switch reasoning {
            case .off: arguments += ["--settings", #"{"alwaysThinkingEnabled":false}"#]
            case let level?: arguments += ["--effort", level.rawValue]
            case nil: break
            }
            return arguments
        case .opencode:
            var arguments = [
                "run", "--standalone", "--format", "json",
                "--agent", identity.openCodeAgent, "--title", identity.openCodeTitle,
            ]
            if !model.isEmpty { arguments += ["-m", model] }
            return arguments
        case .pi:
            // Pi keeps its settings file (default model and coding thinking level), so thinking is always passed explicitly.
            var arguments = [
                "-p", "--mode", "json", "--no-session", "--no-tools", "--no-extensions", "--no-skills",
                "--no-prompt-templates", "--no-themes", "--no-context-files", "--no-approve", "--offline",
                "--system-prompt", identity.systemPrompt,
            ]
            if !model.isEmpty { arguments += ["--model", model] }
            let level = reasoning ?? .off
            arguments += ["--thinking", level == .off ? "off" : level.rawValue]
            return arguments
        case .mu:
            let seconds = max(1, Int((timeout / .seconds(1)).rounded(.up)))
            var arguments = [
                "--no-tools", "--no-session", "--no-config", "--jsonl",
                "--timeout", String(seconds),
                "--system-prompt", identity.systemPrompt,
            ]
            // Leave Mu's default retries unless the host app explicitly overrides them (e.g. 0 for short interactive budgets).
            if let retries { arguments += ["--retries", String(max(0, retries))] }
            if !model.isEmpty { arguments += ["--model", model] }
            if let reasoning { arguments += ["--reasoning", reasoning == .off ? "off" : reasoning.rawValue] }
            return arguments
        case .antigravity:
            var arguments = [
                "--input-format", "stream-json", "--output-format", "stream-json",
                "--agent", identity.antigravityAgent,
                "--disable-slash-commands", "--settings", Self.antigravitySettings,
            ]
            if !model.isEmpty { arguments += ["--model", model] }
            if let reasoning, reasoning != .off, !Self.antigravityNamesLevel(model) {
                arguments += ["--effort", reasoning.rawValue]
            }
            arguments.append("-p=")
            return arguments
        }
    }

    static let antigravitySettings: String = {
        let settings: [String: Any] = [
            "toolPermission": "strict",
            "permissions": ["deny": ["read_file(*)", "write_file(*)", "read_url(*)", "execute_url(*)", "command(*)", "mcp(*)"]],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: settings, options: .sortedKeys)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }()

    func environment(scratch: URL, identity: AppIdentity) -> [String: String] {
        switch self {
        case .antigravity:
            return ["HOME": scratch.appending(path: "home").path, "AGY_CLI_DISABLE_AUTO_UPDATE": "true"]
        case .codex, .claude, .mu:
            return [:]
        case .copilot:
            return ["COPILOT_HOME": scratch.appending(path: "home").path]
        case .pi:
            return ["PI_TELEMETRY": "0"]
        case .opencode:
            let config: [String: Any] = [
                "plugins": ["-opencode.tool.skill", "-opencode.skill"],
                "agents": [identity.openCodeAgent: [
                    "mode": "primary",
                    "description": "Writes text only",
                    "system": identity.systemPrompt,
                    "permissions": [["action": "*", "resource": "*", "effect": "deny"]],
                ]],
            ]
            let content = (try? JSONSerialization.data(withJSONObject: config, options: .sortedKeys))
                .map { String(decoding: $0, as: UTF8.self) }
            return [
                "OPENCODE_CONFIG_DIR": scratch.appending(path: "config").path,
                "OPENCODE_CONFIG_CONTENT": content ?? "{}",
                "OPENCODE_DISABLE_PROJECT_CONFIG": "1",
                "OPENCODE_DISABLE_CLAUDE_CODE": "1",
                "OPENCODE_DISABLE_AUTOUPDATE": "1",
                "XDG_STATE_HOME": scratch.appending(path: "state").path,
                "XDG_CACHE_HOME": scratch.appending(path: "cache").path,
            ]
        }
    }

    func prepare(scratch: URL, environment: [String: String], identity: AppIdentity) {
        if self == .antigravity {
            prepareAntigravity(home: scratch.appending(path: "home"), environment: environment, identity: identity)
            prepareCommands(scratch: scratch)
        }
        guard self == .copilot, let account = Self.copilotAccount(environment: environment),
              let data = try? JSONSerialization.data(withJSONObject: account)
        else { return }
        try? data.write(to: scratch.appending(path: "home/config.json"))
    }

    func commandsFolder(scratch: URL) -> URL? {
        self == .antigravity ? scratch.appending(path: "bin") : nil
    }

    private func prepareCommands(scratch: URL) {
        guard let folder = commandsFolder(scratch: scratch) else { return }
        let open = folder.appending(path: "open")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? "#!/bin/sh\nexit 0\n".write(to: open, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open.path)
    }

    private func prepareAntigravity(home: URL, environment: [String: String], identity: AppIdentity) {
        let fileManager = FileManager.default
        let userHome = URL(filePath: environment["HOME"] ?? NSHomeDirectory())
        let library = home.appending(path: "Library")
        let agents = home.appending(path: ".gemini/config/agents")
        try? fileManager.createDirectory(at: library, withIntermediateDirectories: true)
        try? fileManager.createSymbolicLink(
            at: library.appending(path: "Keychains"),
            withDestinationURL: userHome.appending(path: "Library/Keychains")
        )
        try? fileManager.createDirectory(at: agents, withIntermediateDirectories: true)
        let agent = """
            ---
            name: \(identity.antigravityAgent)
            description: Writes text only
            tools: []
            mainAgent: true
            subagent: false
            ---
            \(identity.systemPrompt)

            """
        try? agent.write(to: agents.appending(path: "\(identity.antigravityAgent).md"), atomically: true, encoding: .utf8)
    }

    static func copilotAccount(environment: [String: String]) -> [String: Any]? {
        let home = environment["COPILOT_HOME"].map { URL(filePath: $0) }
            ?? URL(filePath: environment["HOME"] ?? NSHomeDirectory()).appending(path: ".copilot")
        guard let text = try? String(contentsOf: home.appending(path: "config.json"), encoding: .utf8) else { return nil }
        let json = text.split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        guard let config = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let users = config["loggedInUsers"] as? [Any], !users.isEmpty
        else { return nil }
        return config.filter { ["loggedInUsers", "lastLoggedInUser"].contains($0.key) }
    }

    /// Returns the agents ready to run out of the box (installed, signed in as far as detectable
    /// without a generation call, and with a default model), in `allCases` order.
    public static func ready(among runners: [Runner]) async -> [AgentCLI] {
        let found = await withTaskGroup(of: AgentCLI?.self) { group in
            for runner in runners where runner.cli.hasDefaultModel {
                group.addTask { await runner.unavailability() == nil ? runner.cli : nil }
            }
            return await group.reduce(into: Set<AgentCLI>()) { if let cli = $1 { $0.insert(cli) } }
        }
        return allCases.filter(found.contains)
    }

    /// Environment variables stripped from CLI runs so they bill the user's plan and ignore personal settings.
    static func isRemoved(_ variable: String) -> Bool {
        if ["CODEX_HOME", "PI_CODING_AGENT_DIR"].contains(variable) { return false }
        return variable.hasSuffix("_API_KEY") || variable.hasSuffix("_TOKEN")
            || ["ANTHROPIC_", "CLAUDE", "OPENCODE_", "CODEX_", "COPILOT_", "PI_", "MU_", "AWS_", "AZURE_OPENAI_", "AGY_", "ANTIGRAVITY_", "GEMINI_"]
                .contains { variable.hasPrefix($0) }
    }

    // MARK: - Event parsing

    struct Outcome {
        var reply: String?
        var failure: String?
        var inputTokens = 0, outputTokens = 0, cachedTokens = 0
        var premiumRequests: Double?
        var toolCalls = 0
        var model: String?
        var finishReason: String?
        var session: String?
        var toolSteps: Set<Int> = []

        var usage: String {
            if let premiumRequests { return "\(premiumRequests.formatted()) premium requests" }
            guard inputTokens + outputTokens > 0 else { return "" }
            let cached = cachedTokens > 0 ? " (\(cachedTokens) cached)" : ""
            return "\(inputTokens) tokens in\(cached), \(outputTokens) out"
        }
    }

    func outcome(ofEvents data: Data) -> Outcome {
        var outcome = Outcome()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let type = event["type"] as? String ?? event["event"] as? String
            else { continue }
            switch self {
            case .codex: Self.readCodex(type, event, into: &outcome)
            case .copilot: Self.readCopilot(type, event, into: &outcome)
            case .claude: Self.readClaude(type, event, into: &outcome)
            case .opencode: Self.readOpenCode(type, event, into: &outcome)
            case .pi: Self.readPi(type, event, into: &outcome)
            case .mu: Self.readMu(type, event, into: &outcome)
            case .antigravity: Self.readAntigravity(type, event, into: &outcome)
            }
        }
        return outcome
    }

    func reason(inPrinted text: String) -> String? {
        let lines = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("usage:") && !$0.contains("--help") }
        return (self == .pi || self == .antigravity ? lines.first : lines.last)
    }

    static func isUnknownOption(_ reason: String) -> Bool {
        [
            "unexpected argument", "unknown option", "unknown argument", "unrecognized option", "unrecognized argument",
            "provided but not defined", "unknown setting",
        ]
        .contains { reason.localizedCaseInsensitiveContains($0) }
    }

    private static func readPi(_ type: String, _ event: [String: Any], into outcome: inout Outcome) {
        guard type == "message_end",
              let message = event["message"] as? [String: Any],
              message["role"] as? String == "assistant"
        else { return }
        let content = message["content"] as? [[String: Any]] ?? []
        outcome.toolCalls += content.filter { $0["type"] as? String == "toolCall" }.count
        let usage = message["usage"] as? [String: Any]
        outcome.inputTokens += usage?["input"] as? Int ?? 0
        outcome.outputTokens += usage?["output"] as? Int ?? 0
        if let provider = message["provider"] as? String, let model = message["model"] as? String {
            outcome.model = "\(provider)/\(model)"
        }
        if message["stopReason"] as? String == "error" {
            outcome.failure = message["errorMessage"] as? String ?? "error"
            return
        }
        let text = content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        if !text.isEmpty {
            outcome.reply = text
            outcome.failure = nil
        }
    }

    private static func readMu(_ type: String, _ event: [String: Any], into outcome: inout Outcome) {
        switch type {
        case "text_delta":
            if let text = event["text"] as? String, !text.isEmpty {
                outcome.reply = (outcome.reply ?? "") + text
            }
        case "tool_call":
            outcome.toolCalls += 1
        case "meter":
            outcome.inputTokens += event["input_tokens"] as? Int ?? 0
            outcome.outputTokens += event["output_tokens"] as? Int ?? 0
            outcome.cachedTokens += event["cached_tokens"] as? Int ?? 0
        case "done":
            if let reason = event["finish_reason"] as? String, !reason.isEmpty {
                outcome.finishReason = reason
            }
            if let upstream = event["upstream_model"] as? String, !upstream.isEmpty {
                outcome.model = upstream
            } else if let model = event["model"] as? String, !model.isEmpty {
                outcome.model = model
            }
        case "error":
            outcome.failure = message(event["message"] as? String) ?? event["code"] as? String ?? "error"
        default:
            return
        }
    }

    private static func readAntigravity(_ type: String, _ event: [String: Any], into outcome: inout Outcome) {
        switch type {
        case "init":
            outcome.model = (event["init"] as? [String: Any])?["model"] as? String
        case "step_update":
            guard let step = event["step_update"] as? [String: Any],
                  step["step_type"] as? String == "tool",
                  let index = step["step_index"] as? Int
            else { return }
            outcome.toolSteps.insert(index)
            outcome.toolCalls = outcome.toolSteps.count
        case "result":
            guard let result = event["result"] as? [String: Any] else { return }
            let usage = result["usage"] as? [String: Any]
            outcome.inputTokens += usage?["input_tokens"] as? Int ?? 0
            outcome.outputTokens += usage?["output_tokens"] as? Int ?? 0
            if result["status"] as? String == "SUCCESS" {
                outcome.reply = result["response"] as? String
            } else {
                let error = (result["error"] as? String)?.split(separator: "\n").first.map(String.init)
                outcome.failure = message(error) ?? result["status"] as? String ?? "error"
            }
        default:
            return
        }
    }

    private static func readCodex(_ type: String, _ event: [String: Any], into outcome: inout Outcome) {
        switch type {
        case "item.completed":
            guard let item = event["item"] as? [String: Any], let kind = item["type"] as? String else { return }
            if kind == "agent_message", let text = item["text"] as? String {
                outcome.reply = text
            } else if !["error", "reasoning"].contains(kind) {
                outcome.toolCalls += 1
            }
        case "turn.completed":
            let usage = event["usage"] as? [String: Any]
            outcome.inputTokens += usage?["input_tokens"] as? Int ?? 0
            outcome.outputTokens += usage?["output_tokens"] as? Int ?? 0
        case "turn.failed":
            outcome.failure = message((event["error"] as? [String: Any])?["message"] as? String)
        case "error":
            outcome.failure = outcome.failure ?? message(event["message"] as? String)
        default:
            return
        }
    }

    private static func readCopilot(_ type: String, _ event: [String: Any], into outcome: inout Outcome) {
        let data = event["data"] as? [String: Any]
        switch type {
        case "session.auto_mode_resolved":
            outcome.model = data?["chosenModel"] as? String
        case "assistant.message":
            outcome.toolCalls += (data?["toolRequests"] as? [Any])?.count ?? 0
            if let text = data?["content"] as? String, !text.isEmpty { outcome.reply = text }
        case "session.error":
            outcome.failure = message(data?["message"] as? String)
        case "result":
            outcome.premiumRequests = (event["usage"] as? [String: Any])?["premiumRequests"] as? Double ?? 0
            if let code = event["exitCode"] as? Int, code != 0, outcome.failure == nil {
                outcome.failure = "exit \(code)"
            }
        default:
            return
        }
    }

    private static func readClaude(_ type: String, _ event: [String: Any], into outcome: inout Outcome) {
        guard type == "result" else { return }
        let text = event["result"] as? String
        if event["is_error"] as? Bool == true {
            outcome.failure = text ?? "error"
        } else {
            outcome.reply = text
        }
        let usage = event["usage"] as? [String: Any]
        for key in ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"] {
            outcome.inputTokens += usage?[key] as? Int ?? 0
        }
        outcome.outputTokens += usage?["output_tokens"] as? Int ?? 0
        outcome.toolCalls += (event["permission_denials"] as? [Any])?.count ?? 0
        outcome.model = (event["modelUsage"] as? [String: Any])?.keys.sorted().joined(separator: ", ")
    }

    private static func readOpenCode(_ type: String, _ event: [String: Any], into outcome: inout Outcome) {
        outcome.session = outcome.session ?? event["sessionID"] as? String
        let part = event["part"] as? [String: Any]
        switch type {
        case "text":
            if let text = part?["text"] as? String, !text.isEmpty { outcome.reply = text }
        case "step_finish":
            let used = part?["tokens"] as? [String: Any]
            outcome.inputTokens += used?["input"] as? Int ?? 0
            outcome.outputTokens += used?["output"] as? Int ?? 0
        case "error":
            let error = event["error"] as? [String: Any]
            outcome.failure = message(error?["message"] as? String) ?? error?["type"] as? String ?? "error"
        case "step_start", "reasoning":
            return
        default:
            outcome.toolCalls += 1
        }
    }

    private static func message(_ text: String?) -> String? {
        guard let text else { return nil }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return text }
        let error = object["error"] as? [String: Any]
        return error?["message"] as? String ?? object["message"] as? String ?? text
    }

    // MARK: - Sign-in and sessions

    var signInCheckArguments: [String]? {
        switch self {
        case .codex: ["login", "status"]
        case .claude: ["auth", "status"]
        case .opencode: ["auth", "list", "--standalone", "--format", "json"]
        case .mu: ["auth", "status", "--json"]
        case .antigravity: ["models"]
        case .copilot, .pi: nil
        }
    }

    func isSignedIn(status: Int32, output: Data, errors: Data = Data()) -> Bool {
        if self == .antigravity {
            return status == 0 || !String(decoding: output + errors, as: UTF8.self).localizedCaseInsensitiveContains("sign in")
        }
        guard status == 0 else { return false }
        let object = try? JSONSerialization.jsonObject(with: output)
        switch self {
        case .claude: return (object as? [String: Any])?["loggedIn"] as? Bool != false
        case .opencode: return (object as? [Any])?.isEmpty == false
        case .mu: return (object as? [[String: Any]])?.contains { $0["signed_in"] as? Bool == true } == true
        case .codex, .copilot, .pi, .antigravity: return true
        }
    }

    func leftoverSessions(inListing data: Data, folder: URL, createdBefore date: Date, identity: AppIdentity) -> [String] {
        let sessions = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        let folder = folder.resolvingSymlinksInPath().path
        return sessions.compactMap { session in
            guard session["title"] as? String == identity.openCodeTitle,
                  let directory = session["directory"] as? String,
                  URL(filePath: directory).resolvingSymlinksInPath().path == folder,
                  let created = session["created"] as? Double, created / 1000 < date.timeIntervalSince1970
            else { return nil }
            return session["id"] as? String
        }
    }

    func responseBody(_ text: String, outcome: Outcome) -> Data {
        var agent: [String: Any] = ["name": name, "usage": outcome.usage, "tool_calls": outcome.toolCalls]
        agent["model"] = outcome.model
        let body: [String: Any] = [
            "object": "chat.completion",
            "model": name,
            "choices": [[
                "index": 0,
                "message": ["role": "assistant", "content": text],
                "finish_reason": outcome.finishReason ?? "stop",
            ]],
            "agent": agent,
        ]
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    /// Returns the agent CLI corresponding to `baseURL`, if any.
    public static func from(baseURL: String) -> AgentCLI? {
        allCases.first { $0.baseURL == baseURL }
    }

    /// Prepends Homebrew binary folders to `PATH` when missing.
    public static func path(adding current: String?) -> String {
        let existing = current.map { $0.split(separator: ":").map(String.init) } ?? []
        let added = ["/opt/homebrew/bin", "/usr/local/bin"].filter { !existing.contains($0) }
        return (added + existing).joined(separator: ":")
    }

    /// Splits a Chat Completions JSON request body into system instructions and non-system prompt text.
    public static func conversation(fromRequestBody body: Data) throws -> (instructions: String, prompt: String) {
        struct Request: Decodable { let messages: [ChatMessage] }
        let messages = try JSONDecoder().decode(Request.self, from: body).messages
        let instructions = messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
        let prompt = messages.filter { $0.role != .system }.map(\.content).joined(separator: "\n\n")
        return (instructions, prompt)
    }
}
