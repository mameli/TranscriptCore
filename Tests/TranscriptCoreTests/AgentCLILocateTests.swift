import Foundation
import Testing
@testable import TranscriptCore

@Suite("Finding an agent's CLI")
struct AgentCLILocateTests {
    final class Mac {
        let folder = FileManager.default.temporaryDirectory.appending(path: "TestApp-locate-test-\(UUID().uuidString)")
        var home: URL { folder.appending(path: "home") }
        var elsewhere: URL { folder.appending(path: "elsewhere") }
        var shell: URL { folder.appending(path: "shell") }
        var shellArguments: [String] {
            ((try? String(contentsOf: folder.appending(path: "shell-args"), encoding: .utf8)) ?? "")
                .split(separator: "\0").map(String.init)
        }

        init(_ cli: AgentCLI, startup: String? = nil) throws {
            let startup = startup ?? "echo 'Last login'; echo /not/it; PATH='\(elsewhere.path)':$PATH"
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            try Self.executable("#!/bin/sh\necho \(cli.rawValue)", at: elsewhere.appending(path: cli.command))
            try Self.executable("""
                #!/bin/bash
                printf '%s\\0' "$@" > '\(folder.appending(path: "shell-args").path)'
                PATH=/usr/bin:/bin
                \(startup)
                exec /bin/bash -c "$2"
                """, at: shell)
        }

        deinit {
            try? FileManager.default.removeItem(at: folder)
        }

        static func executable(_ script: String, at url: URL) throws {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    @Test("shell lookup wins over usual places and uses AppIdentity marker")
    func shellFirst() async throws {
        let mac = try Mac(.opencode)
        let found = await AgentCLI.opencode.locate(identity: testIdentity, home: mac.home, shell: mac.shell)

        #expect(found?.path == mac.elsewhere.appending(path: "opencode").path)
        #expect(mac.shellArguments.first == "-ilc")
        #expect(mac.shellArguments.last?.contains("TESTAPP_FOUND=") == true)
        #expect(mac.shellArguments.last?.contains("command -v opencode") == true)
    }

    @Test("falls back to usual places when shell misses, defines a function, or hangs", arguments: [
        "true", "claude() { :; }; export -f claude", "sleep 30",
    ])
    func usualPlaces(startup: String) async throws {
        let mac = try Mac(.claude, startup: startup)
        let usual = mac.home.appending(path: ".local/bin/claude")
        try FileManager.default.createDirectory(at: usual.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Mac.executable("#!/bin/sh\necho claude", at: usual)
        let expected = AgentCLI.claude.candidatePaths(home: mac.home).first(where: FileManager.default.isExecutableFile)

        let found = await AgentCLI.claude.locate(identity: testIdentity, home: mac.home, shell: mac.shell, timeout: .milliseconds(500))
        #expect(found?.path == expected)
    }

    @Test("extracts version from --version output", arguments: [
        ("codex-cli 0.163.0", "0.163.0"),
        ("GitHub Copilot CLI 1.0.105.\nRun 'copilot update'", "1.0.105"),
        ("2.1.282 (Claude Code)", "2.1.282"),
        ("opencode v2.2.5", "2.2.5"),
        ("no version here", nil),
    ])
    func version(printed: String, expected: String?) {
        #expect(AgentCLI.version(in: printed) == expected)
    }

    @Test("reads version from runner")
    func versionFromRun() async throws {
        let fake = try FakeCLI(.opencode, [.init(pattern: "--version", script: FakeCLI.prints("opencode v2.2.5"))])
        #expect(await fake.runner().version() == "2.2.5")
    }
}
