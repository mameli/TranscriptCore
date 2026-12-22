import Foundation
import os

extension AgentCLI {
    /// Typed failure reasons from an agent CLI run. Host apps can map each case to localized
    /// copy referencing their own settings paths.
    public enum Failure: LocalizedError, Equatable, Sendable {
        case notInstalled(AgentCLI)
        case notSignedIn(AgentCLI)
        case timedOut(AgentCLI)
        case emptyReply(AgentCLI)
        /// The agent has no default model (OpenCode, Pi, Mu) and none was provided.
        case noModel(AgentCLI)
        /// The model name starts with `-` and would be parsed as a CLI flag.
        case invalidModel(AgentCLI, String)
        /// The agent's own error message.
        case failed(AgentCLI, String)
        /// The CLI rejected a flag or setting that this package passes.
        case unknownOption(AgentCLI, String)

        public var errorDescription: String? {
            switch self {
            case .notInstalled(.pi):
                "Pi is not installed: install it with \(AgentCLI.pi.installCommand) in Terminal, then run pi and sign in with /login."
            case .notSignedIn(.pi):
                "Pi is not signed in to this model's provider: run pi in Terminal and sign in with /login, then try again."
            case .notInstalled(.antigravity):
                "Antigravity is not installed: install it with \(AgentCLI.antigravity.installCommand) in Terminal, then run agy and sign in."
            case .notSignedIn(.antigravity):
                "Antigravity is not signed in: run agy in Terminal and sign in, then try again."
            case .notInstalled(let cli):
                "\(cli.name) is not installed: install it with \(cli.installCommand) in Terminal, then sign in with \(cli.signInCommand)."
            case .notSignedIn(let cli):
                "\(cli.name) is not signed in: run \(cli.signInCommand) in Terminal, then try again."
            case .timedOut(let cli):
                "\(cli.name) did not answer in time."
            case .emptyReply(let cli):
                "\(cli.name) finished without writing anything."
            case .noModel(let cli):
                "\(cli.name) needs a model: choose one in its profile settings."
            case .invalidModel(let cli, let model):
                "\"\(model)\" is not a model name for \(cli.name): choose one in its profile settings."
            case .failed(let cli, let reason):
                "\(cli.name): \(reason)"
            case .unknownOption(let cli, let reason):
                "\(cli.name) does not know an option being used (\(reason)): update \(cli.name) and the app, then try again."
            }
        }
    }

    /// Runs a user-installed coding agent CLI: one process per Chat Completions request, plus
    /// sign-in checks, version lookups, and model listing. Cancelling the task terminates the process group.
    public struct Runner: Sendable {
        public let cli: AgentCLI
        public let identity: AppIdentity
        private let locate: @Sendable () async -> URL?
        private let environment: [String: String]
        private let timeout: Duration
        private let retries: Int?
        private let log: @Sendable (String) -> Void

        /// - Parameter retries: Forwarded as `--retries` to CLIs that support internal retry control
        ///   (currently Mu). Leave `nil` to keep the CLI's default retries, or pass `0` when the
        ///   host app enforces its own retry/fallback budget.
        public init(
            _ cli: AgentCLI,
            identity: AppIdentity,
            locate: (@Sendable () async -> URL?)? = nil,
            environment: [String: String] = ProcessInfo.processInfo.environment,
            timeout: Duration = .seconds(900),
            retries: Int? = nil,
            log: @escaping @Sendable (String) -> Void = { _ in }
        ) {
            self.cli = cli
            self.identity = identity
            self.locate = locate ?? { await cli.executable(identity: identity) }
            self.environment = environment
            self.timeout = timeout
            self.retries = retries
            self.log = log
        }

        /// Returns a `ChatClient` backed by this CLI runner.
        public func client(model: String, reasoning: ReasoningEffort? = nil) -> ChatClient {
            let trimmed = model.trimmingCharacters(in: .whitespaces)
            return ChatClient(
                baseURL: URL(string: cli.baseURL)!,
                apiKey: nil,
                model: trimmed.isEmpty ? cli.name : trimmed,
                reasoning: reasoning
            ) { request in
                try await complete(request, model: trimmed, reasoning: reasoning)
            }
        }

        /// Why the CLI cannot be used right now, or `nil` when checks pass without running generation.
        public func unavailability() async -> Failure? {
            guard let executable = await locate() else { return .notInstalled(cli) }
            if cli == .copilot { return AgentCLI.copilotAccount(environment: environment) == nil ? .notSignedIn(cli) : nil }
            guard let check = cli.signInCheckArguments,
                  let result = try? await runAside(executable, check, timeout: .seconds(30)),
                  result.ending == .exited
            else { return nil }
            return cli.isSignedIn(status: result.status, output: result.output, errors: result.errors) ? nil : .notSignedIn(cli)
        }

        /// Version string extracted from `--version` (e.g. `"2.2.5"`), or `nil` if unavailable.
        public func version() async -> String? {
            guard let executable = await locate(),
                  let result = try? await runAside(executable, ["--version"], timeout: .seconds(30)),
                  result.ending == .exited
            else { return nil }
            return AgentCLI.version(in: String(decoding: result.output, as: UTF8.self))
        }

        /// Models offered by the agent, or `nil` when they cannot be listed.
        public func models() async -> [Model]? {
            if let fixed = cli.fixedModels { return fixed }
            guard let executable = await locate(),
                  let place = try? Place(cli, identity: identity, environment: environment)
            else { return nil }
            defer { place.remove() }
            guard let arguments = cli.modelListArguments(folder: place.folder, identity: identity),
                  let result = try? await run(executable, arguments, in: place, input: Data("OK".utf8), timeout: .seconds(60)),
                  result.ending == .exited,
                  let listing = cli.modelListing(output: result.output, status: result.status, scratch: place.scratch)
            else { return nil }
            let models = cli.models(fromListing: listing)
            return models.isEmpty ? nil : models
        }

        private func complete(
            _ request: URLRequest,
            model: String,
            reasoning: ReasoningEffort?
        ) async throws -> (Data, HTTPURLResponse) {
            guard let executable = await locate() else { throw Failure.notInstalled(cli) }
            guard !model.isEmpty || cli.hasDefaultModel else { throw Failure.noModel(cli) }
            guard !model.hasPrefix("-") else { throw Failure.invalidModel(cli, model) }
            let (instructions, prompt) = try AgentCLI.conversation(fromRequestBody: request.httpBody ?? Data())
            let input = cli.input(instructions: instructions, prompt: prompt)
            // Signed out, Antigravity would wait a minute for a browser login.
            if cli == .antigravity, let failure = await unavailability() { throw failure }
            Place.removeLeftovers(identity: identity)
            let place = try Place(cli, identity: identity, environment: environment)
            defer { place.remove() }
            if cli == .opencode { await deleteLeftoverSessions(executable) }

            let started = ContinuousClock.now
            log("LLM request through \(cli.name), model \(model.isEmpty ? "default" : model), reasoning \(reasoning?.rawValue ?? "default"), \(input.utf8.count) bytes")
            let result = try await run(
                executable,
                cli.arguments(
                    model: model,
                    reasoning: reasoning,
                    folder: place.folder,
                    identity: identity,
                    timeout: timeout,
                    retries: retries
                ),
                in: place,
                input: cli.standardInput(input),
                timeout: timeout
            )
            let outcome = cli.outcome(ofEvents: result.output)
            if let session = outcome.session, cli == .opencode {
                await Task.detached { await deleteSession(session, executable) }.value
            }
            let seconds = ((ContinuousClock.now - started) / .seconds(1)).formatted(.number.precision(.fractionLength(1)))
            log("LLM reply through \(cli.name) in \(seconds) s: \(result.ending), exit \(result.status), model \(outcome.model ?? "not reported"), \(outcome.usage), \(outcome.toolCalls) tool calls")

            switch result.ending {
            case .cancelled: throw CancellationError()
            case .timedOut: throw Failure.timedOut(cli)
            case .exited: break
            }
            // One line only from stderr: the rest may echo the prompt.
            let printed = cli.reason(inPrinted: String(decoding: result.errors, as: UTF8.self))
            if outcome.reply == nil || result.status != 0 {
                let reason = outcome.failure ?? printed ?? "exit \(result.status)"
                log("\(cli.name) failed: \(outcome.failure ?? "exit \(result.status)")")
                let signIn = (cli == .mu && result.status == 3)
                    || ["login", "log in", "sign in", "signed in", "authenticat", "no api key"]
                    .contains { reason.localizedCaseInsensitiveContains($0) }
                if signIn { throw Failure.notSignedIn(cli) }
                if AgentCLI.isUnknownOption(reason) { throw Failure.unknownOption(cli, reason) }
                if outcome.failure != nil || result.status != 0 { throw Failure.failed(cli, reason) }
            }
            guard let reply = outcome.reply?.trimmingCharacters(in: .whitespacesAndNewlines), !reply.isEmpty else {
                throw Failure.emptyReply(cli)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (cli.responseBody(reply, outcome: outcome), response)
        }

        private func deleteLeftoverSessions(_ executable: URL) async {
            guard let result = try? await runAside(
                executable,
                ["session", "list", "--standalone", "--format", "json"],
                timeout: .seconds(60)
            ),
                  result.ending == .exited, result.status == 0
            else { return }
            let finished = Date.now.addingTimeInterval(-(timeout / .seconds(1)) - 300)
            let workFolder = Place.openCodeFolder(identity: identity)
            for session in cli.leftoverSessions(inListing: result.output, folder: workFolder, createdBefore: finished, identity: identity) {
                await deleteSession(session, executable)
            }
        }

        private func deleteSession(_ session: String, _ executable: URL) async {
            _ = try? await runAside(executable, ["session", "delete", "--standalone", session], timeout: .seconds(60))
        }

        private func runAside(_ executable: URL, _ arguments: [String], timeout: Duration) async throws -> Result {
            let place = try Place(cli, identity: identity, environment: environment)
            defer { place.remove() }
            return try await run(executable, arguments, in: place, input: Data(), timeout: timeout)
        }

        private struct Result {
            enum Ending { case exited, timedOut, cancelled }
            var ending: Ending
            var status: Int32
            var output: Data
            var errors: Data
        }

        /// Runs `executable` using temp files for stdin/stdout/stderr so full pipes cannot deadlock.
        private func run(
            _ executable: URL,
            _ arguments: [String],
            in place: Place,
            input: Data,
            timeout: Duration
        ) async throws -> Result {
            let inputFile = place.scratch.appending(path: "in")
            let outputFile = place.scratch.appending(path: "out")
            let errorFile = place.scratch.appending(path: "err")
            try input.write(to: inputFile)
            FileManager.default.createFile(atPath: outputFile.path, contents: nil)
            FileManager.default.createFile(atPath: errorFile.path, contents: nil)
            func printed(_ status: Int32, _ ending: Result.Ending) -> Result {
                Result(
                    ending: ending,
                    status: status,
                    output: (try? Data(contentsOf: outputFile)) ?? Data(),
                    errors: (try? Data(contentsOf: errorFile)) ?? Data()
                )
            }
            if Task.isCancelled { return printed(-1, .cancelled) }

            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = place.folder
            var environment = self.environment
                .filter { !AgentCLI.isRemoved($0.key) }
                .merging(cli.environment(scratch: place.scratch, identity: identity)) { $1 }
            environment["PATH"] = executable.deletingLastPathComponent().path + ":" + AgentCLI.path(adding: environment["PATH"])
            if let commands = cli.commandsFolder(scratch: place.scratch) {
                environment["PATH"] = commands.path + ":" + (environment["PATH"] ?? "")
            }
            process.environment = environment
            process.standardInput = try FileHandle(forReadingFrom: inputFile)
            process.standardOutput = try FileHandle(forWritingTo: outputFile)
            process.standardError = try FileHandle(forWritingTo: errorFile)

            let timedOut = OSAllocatedUnfairLock(initialState: false)
            let watchdog = Task {
                try await Task.sleep(for: timeout)
                if process.isRunning {
                    timedOut.withLock { $0 = true }
                    Self.stop(process)
                }
            }
            defer { watchdog.cancel() }
            let status: Int32 = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                    do { try process.run() } catch {
                        process.terminationHandler = nil
                        continuation.resume(throwing: error)
                        return
                    }
                    if Task.isCancelled { Self.stop(process) }
                }
            } onCancel: {
                if process.isRunning { Self.stop(process) }
            }
            if Task.isCancelled { return printed(status, .cancelled) }
            return printed(status, timedOut.withLock { $0 } ? .timedOut : .exited)
        }

        private static func stop(_ process: Process) {
            process.terminate()
            let group = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { kill(-group, SIGKILL) }
        }
    }

    private struct Place {
        static func openCodeFolder(identity: AppIdentity) -> URL {
            FileManager.default.temporaryDirectory.appending(path: identity.openCodeWorkFolderName)
        }

        let scratch: URL
        let folder: URL

        init(_ cli: AgentCLI, identity: AppIdentity, environment: [String: String]) throws {
            scratch = FileManager.default.temporaryDirectory
                .appending(path: "\(identity.tempFolderPrefix(for: cli))\(UUID().uuidString)")
            folder = cli == .opencode ? Self.openCodeFolder(identity: identity) : scratch.appending(path: "work")
            for subfolder in ["home", "config", "state", "cache"] {
                try FileManager.default.createDirectory(at: scratch.appending(path: subfolder), withIntermediateDirectories: true)
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            cli.prepare(scratch: scratch, environment: environment, identity: identity)
        }

        func remove() {
            try? FileManager.default.removeItem(at: scratch)
        }

        static func removeLeftovers(identity: AppIdentity) {
            let fileManager = FileManager.default
            let openCodeFolder = Self.openCodeFolder(identity: identity)
            let prefixes = AgentCLI.allCases.map { identity.tempFolderPrefix(for: $0) }
            let folders = (try? fileManager.contentsOfDirectory(
                at: fileManager.temporaryDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey]
            )) ?? []
            for folder in folders where folder != openCodeFolder && prefixes.contains(where: folder.lastPathComponent.hasPrefix) {
                let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, modified < Date.now.addingTimeInterval(-3600) {
                    try? fileManager.removeItem(at: folder)
                }
            }
        }
    }

    // MARK: - Finding the executable

    private static let found = OSAllocatedUnfairLock<[AgentCLI: URL]>(initialState: [:])

    public func executable(identity: AppIdentity, refresh: Bool = false) async -> URL? {
        if !refresh, let url = Self.found.withLock({ $0[self] }), FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        let url = await locate(identity: identity)
        Self.found.withLock { $0[self] = url }
        return url
    }

    func candidatePaths(home: URL) -> [String] {
        let folders = ["/opt/homebrew/bin", "/usr/local/bin"]
            + [".local/bin", ".cargo/bin", ".npm-global/bin", ".bun/bin", ".volta/bin", ".opencode/bin"]
            .map { home.appending(path: $0).path }
        let nvm = home.appending(path: ".nvm")
        let installed = ((try? FileManager.default.contentsOfDirectory(atPath: nvm.appending(path: "versions/node").path)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        let alias = ((try? String(contentsOf: nvm.appending(path: "alias/default"), encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = alias.hasPrefix("v") ? alias : "v" + alias
        let isDefault = { (name: String) in !alias.isEmpty && (name == version || name.hasPrefix(version + ".")) }
        let versions = (installed.filter(isDefault) + installed.filter { !isDefault($0) })
            .map { nvm.appending(path: "versions/node/\($0)/bin").path }
        return (folders + versions).map { "\($0)/\(command)" }
    }

    func locate(
        identity: AppIdentity,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        shell: URL = URL(filePath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"),
        timeout: Duration = .seconds(10)
    ) async -> URL? {
        if let found = await shellFinds(shell, identity: identity, timeout: timeout) { return found }
        return candidatePaths(home: home).first(where: FileManager.default.isExecutableFile).map { URL(filePath: $0) }
    }

    private func shellFinds(_ shell: URL, identity: AppIdentity, timeout: Duration) async -> URL? {
        let fileManager = FileManager.default
        let process = Process()
        process.executableURL = shell
        let marker = identity.shellMarker
        process.arguments = ["-ilc", "printf '\\n\(marker)%s\\n' \"$(command -v \(command))\""]
        let outputFile = fileManager.temporaryDirectory.appending(path: "\(identity.locatePrefix)\(UUID().uuidString)")
        fileManager.createFile(atPath: outputFile.path, contents: nil)
        defer { try? fileManager.removeItem(at: outputFile) }
        guard let output = try? FileHandle(forWritingTo: outputFile) else { return nil }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            if process.isRunning { kill(-process.processIdentifier, SIGKILL) }
        }
        defer { watchdog.cancel() }
        let started: Bool = await withCheckedContinuation { continuation in
            process.terminationHandler = { _ in continuation.resume(returning: true) }
            if (try? process.run()) == nil {
                process.terminationHandler = nil
                continuation.resume(returning: false)
            }
        }
        guard started, process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        let found = ((try? String(contentsOf: outputFile, encoding: .utf8)) ?? "")
            .split(separator: "\n").last { $0.hasPrefix(marker) }
            .map { String($0.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces) }
        guard let found, found.hasPrefix("/"), fileManager.isExecutableFile(atPath: found) else { return nil }
        return URL(filePath: found)
    }

    static func version(in text: String) -> String? {
        text.firstMatch(of: /\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.]+)?/).map { String($0.output) }
    }
}
