import Foundation
import Testing
@testable import TranscriptCore

@Suite("Agent CLIs unified", .serialized)
struct AgentCLITests {
    static let prompt = [
        ChatMessage(role: .system, content: "Write a title."),
        ChatMessage(role: .user, content: "Il rilascio slitta al 20."),
    ]

    static let codexReply = """
        {"type":"thread.started","thread_id":"t"}
        {"type":"item.completed","item":{"id":"item_0","type":"command_execution","command":"ls"}}
        {"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":"Il rilascio è venerdì."}}
        {"type":"turn.completed","usage":{"input_tokens":15227,"output_tokens":28}}
        """

    @Test("Codex runs isolated with AppIdentity and records agent metadata via withTransport")
    func codex() async throws {
        let fake = try FakeCLI(.codex, [.init(pattern: "exec*", script: FakeCLI.prints(Self.codexReply))])
        let recorder = ResponseRecorder()
        let client = fake.runner().client(model: "", reasoning: AgentCLI.codex.defaultReasoning)
            .withTransport(recorder.wrap)

        let reply = try await client.complete(Self.prompt)

        #expect(reply == "Il rilascio è venerdì.")
        #expect(client.agentCLI == .codex)
        let run = try #require(fake.calls.first)
        #expect(run.arguments.contains("--ephemeral"))
        #expect(run.arguments.contains("--ignore-user-config"))
        #expect(run.arguments.contains("model_reasoning_effort=\"low\""))
        #expect(run.files.isEmpty)

        let bodyData = try #require(await recorder.bodies.first)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let agent = try #require(body["agent"] as? [String: Any])
        #expect(agent["usage"] as? String == "15227 tokens in, 28 out")
        #expect(agent["tool_calls"] as? Int == 1)
    }

    @Test("Copilot uses identity tool sentinel and unified picker-enabled model filter")
    func copilotModelsAndRun() async throws {
        let catalog = #"""
            [{"id":"gpt-6.1-sol","model_picker_enabled":true,"capabilities":{"type":"chat"},"policy":{"state":"disabled"}},{"id":"gpt-6-luna","model_picker_enabled":true,"capabilities":{"type":"chat"},"policy":{"state":"enabled"}},{"id":"gpt-6.3-astra","model_picker_enabled":true,"capabilities":{"type":"chat"}},{"id":"text-embedding-3-small","model_picker_enabled":true,"capabilities":{"type":"embeddings"},"policy":{"state":"enabled"}},{"id":"gpt-4.1","model_picker_enabled":false,"capabilities":{"type":"chat"},"policy":{"state":"enabled"}}]
            """#
        let line = try String(decoding: JSONSerialization.data(withJSONObject: ["count": 5, "models": catalog]), as: UTF8.self)
        let fake = try FakeCLI(.copilot, [.init(pattern: "*--model testapp-lists-models*", script: """
            mkdir -p "$COPILOT_HOME/logs"
            cat > "$COPILOT_HOME/logs/process.log" <<'EOF'
            [DEBUG] [rust:capi_models] fetched model catalog from CAPI \(line)
            EOF
            exit 1
            """)])

        let models = await fake.runner().models()
        #expect(models?.map(\.name) == ["gpt-6-luna", "gpt-6.3-astra"])
        let run = try #require(fake.calls.first)
        #expect(run.arguments.contains("--available-tools=testapp_none"))
        #expect(AgentCLI.copilot.reasoningLevels(for: "", in: models) == [])
        #expect(AgentCLI.copilot.reasoningLevels(for: "gpt-6-luna", in: models) == ReasoningEffort.allCases)
    }

    @Test("Pi always sends an explicit thinking level (off when nil) and does not offer Model default")
    func piExplicitThinking() async throws {
        let piReply = """
            {"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"OK."}],"provider":"openai","model":"m","usage":{"input":10,"output":2},"stopReason":"stop"}}
            """
        let fake = try FakeCLI(.pi, [.init(pattern: "-p*", script: FakeCLI.prints(piReply))])

        #expect(!AgentCLI.pi.offersDefaultReasoning)
        #expect(AgentCLI.codex.offersDefaultReasoning)

        _ = try await fake.runner().client(model: "openai/m", reasoning: nil).complete(Self.prompt)
        _ = try await fake.runner().client(model: "openai/m", reasoning: .medium).complete(Self.prompt)

        #expect(fake.calls[0].value(after: "--thinking") == "off")
        #expect(fake.calls[1].value(after: "--thinking") == "medium")
    }

    @Test("Mu keeps default retries unless overridden, propagates finish_reason, maps exit 3 to notSignedIn, and lists models")
    func muUnified() async throws {
        let muReply = """
            {"type":"text_delta","text":"## Riepilogo\\n"}
            {"type":"text_delta","text":"Fatto."}
            {"type":"meter","input_tokens":120,"cached_tokens":96,"output_tokens":18}
            {"type":"done","finish_reason":"stop","model":"copilot/gpt-5.6-luna","upstream_model":"gpt-5.6-luna-2026"}
            """
        let fake = try FakeCLI(.mu, [.init(pattern: "--no-tools*", script: FakeCLI.prints(muReply))])
        let recorder = ResponseRecorder()
        let reply = try await fake.runner(timeout: .seconds(120)).client(model: "copilot/gpt-5.6-luna", reasoning: .low)
            .withTransport(recorder.wrap)
            .complete(Self.prompt)

        #expect(reply == "## Riepilogo\nFatto.")
        let run = try #require(fake.calls.first)
        #expect(run.value(after: "--timeout") == "120")
        #expect(run.value(after: "--retries") == nil)
        #expect(!run.arguments.contains("--retries"))
        #expect(run.value(after: "--reasoning") == "low")
        #expect(run.value(after: "--system-prompt") == testIdentity.systemPrompt)

        _ = try await fake.runner(timeout: .seconds(30), retries: 0)
            .client(model: "copilot/gpt-5.6-luna", reasoning: .low)
            .complete(Self.prompt)
        let overrideRun = try #require(fake.calls.last)
        #expect(overrideRun.value(after: "--timeout") == "30")
        #expect(overrideRun.value(after: "--retries") == "0")

        let rawBody = try #require(await recorder.bodies.first)
        let body = try #require(JSONSerialization.jsonObject(with: rawBody) as? [String: Any])
        let agent = try #require(body["agent"] as? [String: Any])
        #expect(agent["model"] as? String == "gpt-5.6-luna-2026")
        #expect(agent["usage"] as? String == "120 tokens in (96 cached), 18 out")
        let choice = try #require((body["choices"] as? [[String: Any]])?.first)
        #expect(choice["finish_reason"] as? String == "stop")

        let truncatedFake = try FakeCLI(.mu, [.init(pattern: "--no-tools*", script: FakeCLI.prints("""
            {"type":"text_delta","text":"Cut"}
            {"type":"done","finish_reason":"length","model":"copilot/gpt-5.6-luna"}
            """))])
        await #expect(throws: ChatClient.Failure.truncated) {
            try await truncatedFake.runner().client(model: "copilot/gpt-5.6-luna", reasoning: .low).complete(Self.prompt)
        }

        let authFail = try FakeCLI(.mu, [.init(pattern: "--no-tools*", script: FakeCLI.prints("""
            {"type":"error","code":"auth","message":"token rejected"}
            """, exit: 3))])
        await #expect(throws: AgentCLI.Failure.notSignedIn(.mu)) {
            try await authFail.runner().client(model: "copilot/gpt-5.6-luna", reasoning: .low).complete(Self.prompt)
        }
    }

    @Test("OpenCode uses AppIdentity for agent name, title, and session cleanup")
    func openCodeIdentity() async throws {
        let sessions = """
            now=$(($(date +%s) * 1000)); recent=$((now - 60000))
            printf '[{"id":"ses_left","title":"TestApp","directory":"%s","created":1793804413569},{"id":"ses_live","title":"TestApp","directory":"%s","created":%s},{"id":"ses_other","title":"Other","directory":"%s","created":1793804413569}]' "$PWD" "$PWD" "$recent" "$PWD"
            """
        let reply = """
            {"type":"text","timestamp":1,"sessionID":"ses_run","part":{"type":"text","text":"OK"}}
            {"type":"step_finish","timestamp":2,"sessionID":"ses_run","part":{"tokens":{"input":10,"output":2}}}
            """
        let fake = try FakeCLI(.opencode, [
            .init(pattern: "session list*", script: sessions),
            .init(pattern: "session delete*", script: "echo deleted"),
            .init(pattern: "run *", script: FakeCLI.prints(reply)),
        ])

        #expect(try await fake.runner().client(model: "openrouter/m").complete(Self.prompt) == "OK")
        let run = try #require(fake.calls(startingWith: ["run"]).first)
        #expect(run.value(after: "--agent") == "testapp")
        #expect(run.value(after: "--title") == "TestApp")
        #expect(fake.calls(startingWith: ["session", "delete"]).map(\.arguments.last) == ["ses_left", "ses_run"])
    }

    @Test("Antigravity uses AppIdentity agent file and groups model levels")
    func antigravity() async throws {
        let models = """
            gemini-4-neon-high\tGemini 4 Neon (High)
            gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
            gemini-4-neon-low\tGemini 4 Neon (Low)
            gemini-pro-orchestrator\tOrchestrator
            """
        let reply = """
            {"event":"init","init":{"model":"gemini-4-neon"}}
            {"event":"result","result":{"status":"SUCCESS","response":"OK","usage":{"input_tokens":50,"output_tokens":5}}}
            """
        let keep = #"cp "$HOME/.gemini/config/agents/testapp.md" "$call/agent" 2>/dev/null"#
        let fake = try FakeCLI(.antigravity, [
            .init(pattern: "models", script: keep + "\n" + FakeCLI.prints(models)),
            .init(pattern: "--input-format*", script: keep + "\n" + FakeCLI.prints(reply)),
        ])

        let listed = try #require(await fake.runner().models())
        #expect(listed == [
            AgentCLI.Model("gemini-4-neon", reasoning: [.low, .high]),
            AgentCLI.Model("gemini-4-neon-xhigh", reasoning: []),
        ])
        #expect(try await fake.runner().client(model: "gemini-4-neon", reasoning: .low).complete(Self.prompt) == "OK")
        let run = try #require(fake.calls.last)
        #expect(run.value(after: "--agent") == "testapp")
        let agent = try String(contentsOf: fake.folder.appending(path: "calls/1/agent"), encoding: .utf8)
        #expect(agent.contains("name: testapp"))
        #expect(agent.contains(testIdentity.systemPrompt))
    }

    @Test("model names starting with '-' are rejected before spawning any CLI", arguments: AgentCLI.allCases)
    func invalidModelRejected(cli: AgentCLI) async throws {
        let fake = try FakeCLI(cli, [.init(pattern: "*", script: "exit 1")])
        await #expect(throws: AgentCLI.Failure.invalidModel(cli, "--yolo")) {
            try await fake.runner().client(model: " --yolo").complete(Self.prompt)
        }
        #expect(fake.calls.isEmpty)
    }

    @Test("strips API keys and agent vars while preserving CODEX_HOME and PI_CODING_AGENT_DIR")
    func envIsolation() async throws {
        let fake = try FakeCLI(.codex, [.init(pattern: "*", script: "exit 1")])
        let env = [
            "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
            "OPENAI_API_KEY": "sk", "GITHUB_TOKEN": "ghp", "CODEX_SANDBOX": "seatbelt",
            "CODEX_HOME": "/tmp/custom-codex", "PI_CODING_AGENT_DIR": "/tmp/custom-pi",
        ]
        _ = try? await fake.runner(environment: env).client(model: "").complete(Self.prompt)
        let run = try #require(fake.calls.first)
        #expect(run.environment["OPENAI_API_KEY"] == nil)
        #expect(run.environment["GITHUB_TOKEN"] == nil)
        #expect(run.environment["CODEX_SANDBOX"] == nil)
        #expect(run.environment["CODEX_HOME"] == "/tmp/custom-codex")
        #expect(run.environment["PI_CODING_AGENT_DIR"] == "/tmp/custom-pi")
    }

    @Test("ready returns only installed, signed-in CLIs with default models in canonical order")
    func ready() async throws {
        let codex = try FakeCLI(.codex, [.init(pattern: "login status", script: "echo 'Logged in'")])
        let claude = try FakeCLI(.claude, [.init(pattern: "auth status", script: FakeCLI.prints(#"{"loggedIn":false}"#, exit: 1))])
        let mu = try FakeCLI(.mu, [.init(pattern: "auth status --json", script: FakeCLI.prints(#"[{"provider":"codex","signed_in":true}]"#))])
        let pi = try FakeCLI(.pi, [])
        let missing = AgentCLI.Runner(.antigravity, identity: testIdentity, locate: { nil })

        let ready = await AgentCLI.ready(among: [mu.runner(), pi.runner(), missing, claude.runner(), codex.runner()])
        #expect(ready == [.codex])
    }

    @Test("leftover temp folders older than an hour for the same identity are cleaned up")
    func leftoverCleanup() async throws {
        let tmp = FileManager.default.temporaryDirectory
        let old = tmp.appending(path: "TestApp-claude-\(UUID().uuidString)")
        let recent = tmp.appending(path: "TestApp-pi-\(UUID().uuidString)")
        let otherApp = tmp.appending(path: "OtherApp-claude-\(UUID().uuidString)")
        for dir in [old, recent, otherApp] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: otherApp.path)
        defer {
            try? FileManager.default.removeItem(at: recent)
            try? FileManager.default.removeItem(at: otherApp)
        }

        let fake = try FakeCLI(.codex, [.init(pattern: "exec*", script: FakeCLI.prints(Self.codexReply))])
        _ = try await fake.runner().client(model: "").complete(Self.prompt)

        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
        #expect(FileManager.default.fileExists(atPath: otherApp.path))
    }

    @Test("cancellation kills the CLI process")
    func cancellation() async throws {
        let fake = try FakeCLI(.codex, [.init(pattern: "exec*", script: "exec sleep 30")])
        let client = fake.runner().client(model: "")

        let task = Task { try await client.complete(Self.prompt) }
        var pid: Int32?
        for _ in 0..<100 where pid == nil {
            if let value = fake.calls.first?.pid { pid = value }
            else { try await Task.sleep(for: .milliseconds(50)) }
        }
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(try #require(pid), 0) != 0)
    }

    @Test("defaultReasoning matches the unified low-latency defaults")
    func defaults() {
        #expect(AgentCLI.codex.defaultReasoning == .low)
        #expect(AgentCLI.antigravity.defaultReasoning == .low)
        #expect(AgentCLI.mu.defaultReasoning == .low)
        #expect(AgentCLI.claude.defaultReasoning == .off)
        #expect(AgentCLI.pi.defaultReasoning == .off)
        #expect(AgentCLI.copilot.defaultReasoning == nil)
        #expect(AgentCLI.opencode.defaultReasoning == nil)
    }
}
