import AppKit
import Darwin
import Foundation
import os

nonisolated struct GlobalProviderReply: Sendable {
    let text: String
    let sessionID: String?
}

nonisolated enum GlobalProviderRunError: Error, Equatable {
    case executableUnavailable, authenticationRequired, policyConflict, sessionUnavailable, failed, timedOut
}

/// Chat turns in read-only mode can read files and search, but never write, run a state-changing command, use an
/// MCP server or reach Programa's socket. When Remote Control is enabled, `operatorMode` attaches the bundled
/// `programa-mcp` server so Ultron can inspect terminals and delegate work across seats directly. The autopilot
/// judge reads an untrusted command and only returns a verdict, so it runs with no tools at all.
nonisolated enum GlobalProviderAccess: Sendable {
    case readOnly, toolless, operatorMode

    var timeLimit: Duration {
        switch self {
        case .readOnly, .operatorMode: .seconds(5 * 60)
        case .toolless: .seconds(100)
        }
    }
}

nonisolated enum GlobalChatProviderRunner {
    struct BrowserScope: Sendable {
        let grant: UUID
        let revision: UUID
        let workspace: UUID?

        var session: String {
            "programa-\(grant.uuidString)-\(revision.uuidString)-\(workspace?.uuidString ?? "global")"
        }
    }

    struct BrowserPeer: Equatable, Sendable {
        let bundle: URL
        let helper: URL
        let version: String
        let pid: pid_t
        let socket: String

        static func snapshot(_ install: DarkroomPeer.Installation?) -> BrowserPeer? {
            guard let install, install.verified, install.advertisesStatus, let helper = install.entryPoint else { return nil }
            let pids = install.runningPIDs
            guard pids.count == 1, let pid = pids.first, let socket = BrowseeSocket.endpoint(pids: pids) else { return nil }
            return .init(bundle: install.url, helper: helper, version: install.version, pid: pid, socket: socket)
        }
    }

    struct BrowserTools: Sendable {
        let helper: URL
        let arguments: [String]

        init?(scope: BrowserScope, status: DarkroomPeer.Status, before: BrowserPeer?, after: BrowserPeer?) {
            guard let peer = before, peer == after,
                  status.app == DarkroomPeer.browsee.rawValue, status.bundleID == DarkroomPeer.browsee.bundleID,
                  status.present, status.verified, status.running, status.state == .ready, status.access == .allowed,
                  status.path == peer.bundle.path, !peer.version.isEmpty, status.version == peer.version,
                  status.capabilities.contains("mcp.stdio"), peer.helper.isFileURL, peer.socket.hasPrefix("/"),
                  safeArgument(peer.helper.path), safeArgument(peer.socket) else { return nil }
            helper = peer.helper
            arguments = ["--session", scope.session, "--socket", peer.socket]
        }

        static func current(_ scope: BrowserScope?, tier: String) -> BrowserTools? {
            guard let scope, normalizedUltronMCPTier(tier) != "observe",
                  let install = DarkroomPeer.browsee.installation(), let before = BrowserPeer.snapshot(install) else { return nil }
            let status = DarkroomPeer.browsee.status(for: install)
            // A restart or app replacement during discovery invalidates the earlier policy reply.
            let after = BrowserPeer.snapshot(DarkroomPeer.browsee.installation())
            return BrowserTools(scope: scope, status: status, before: before, after: after)
        }

        static func prompt(_ text: String, using browser: BrowserTools?) -> String {
            guard browser != nil else { return text }
            return "Before interacting with Browsee, acquire a tab lease and release it when finished.\n\n" + text
        }
    }

    /// Ends running providers and refuses new ones. The app's quit handler calls it, so a chat created after the quit
    /// began still finds providers refused.
    static func endProvidersForQuit() {
        GlobalProviderProcesses.quit()
    }

    /// False once Programa is quitting: a provider requested now never starts.
    static var admitsProviders: Bool { GlobalProviderProcesses.admitsNewProcesses }

    #if DEBUG
    /// Lets a test undo `endProvidersForQuit()`; the quit state is process-wide.
    static func resetQuitForTesting() { GlobalProviderProcesses.resetQuit() }
    #endif

    /// `readable` are the folders a read-only turn may read besides `directory`.
    static func run(
        provider: GlobalChatProvider, access: GlobalProviderAccess, prompt: String, sessionID: String?, directory: URL,
        readable: [URL] = [], systemPrompt: String? = nil, browserScope: BrowserScope? = nil
    ) async throws -> GlobalProviderReply {
        guard admitsProviders else { throw GlobalProviderRunError.failed }
        let socketPath: String? = access == .operatorMode ? await resolveOperatorSocketPath() : nil
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            guard let executable = executable(for: provider) else { throw GlobalProviderRunError.executableUnavailable }
            let deadline = ContinuousClock.now + access.timeLimit
            let scope = access == .operatorMode ? browserScope : nil
            switch provider {
            case .codex:
                return try runCodex(
                    executable: executable, access: access, directory: directory, readable: readable, prompt: prompt,
                    sessionID: sessionID, socketPath: socketPath, systemPrompt: systemPrompt, deadline: deadline, scope: scope
                )
            case .claude:
                return try runClaude(
                    executable: executable, access: access, directory: directory, readable: readable, prompt: prompt,
                    sessionID: sessionID, socketPath: socketPath, systemPrompt: systemPrompt, deadline: deadline, scope: scope
                )
            }
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    @MainActor
    private static func resolveOperatorSocketPath() -> String? {
        let controllerPath = TerminalController.shared.socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !controllerPath.isEmpty { return controllerPath }
        let envPath = ProcessInfo.processInfo.environment["PROGRAMA_SOCKET_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return envPath?.isEmpty == false ? envPath : nil
    }

    static func programaMCPExecutable() -> URL? {
        let bundled = Bundle.main.bundleURL.resolvingSymlinksInPath()
            .appendingPathComponent("Contents/Resources/bin/programa-mcp")
        guard bundled.resolvingSymlinksInPath().path == bundled.path,
              FileManager.default.isExecutableFile(atPath: bundled.path),
              DarkroomPeer.verifiedCode(bundled, identifier: "programa-mcp") else { return nil }
        return bundled
    }

    private static func executable(for provider: GlobalChatProvider) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let name = provider.rawValue
        var paths = [
            home.appendingPathComponent(".local/bin/\(name)").path,
            home.appendingPathComponent(".bun/bin/\(name)").path,
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
        ]
        if provider == .codex {
            paths += ["/Applications/Codex.app/Contents/Resources/codex", home.appendingPathComponent("Applications/Codex.app/Contents/Resources/codex").path]
        }
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    private struct ClaudeResult: Decodable {
        let type: String
        let is_error: Bool
        let session_id: UUID
        let result: String?
    }

    private struct ClaudeAccount: Decodable { let loggedIn: Bool }

    private static func runClaude(
        executable: URL, access: GlobalProviderAccess, directory: URL, readable: [URL], prompt: String, sessionID: String?,
        socketPath: String?, systemPrompt: String?, deadline: ContinuousClock.Instant, scope: BrowserScope?
    ) throws -> GlobalProviderReply {
        let requestedID = try validatedSessionID(sessionID) ?? UUID()
        let account = try GlobalProviderProcess(
            executable: executable, arguments: ["auth", "status", "--json"], directory: directory, deadline: deadline
        )
        account.closeInput()
        let status = try account.readToEnd()
        _ = try account.exitStatus()
        guard let auth = try? JSONDecoder().decode(ClaudeAccount.self, from: status) else {
            throw GlobalProviderRunError.failed
        }
        guard auth.loggedIn else { throw GlobalProviderRunError.authenticationRequired }
        let mcpExecutable = access == .operatorMode ? programaMCPExecutable() : nil
        let tier = ultronMCPTier()
        let browser = mcpExecutable == nil ? nil : BrowserTools.current(scope, tier: tier)
        let effectiveAccess: GlobalProviderAccess = (access == .operatorMode && mcpExecutable == nil) ? .readOnly : access
        let extraEnvironment: [String: String] = (effectiveAccess == .operatorMode ? socketPath : nil)
            .map { ["PROGRAMA_SOCKET_PATH": $0] } ?? [:]
        let systemPromptArguments: [String]
        if let systemPrompt, !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            systemPromptArguments = ["--append-system-prompt", systemPrompt]
        } else {
            systemPromptArguments = []
        }
        let worker = try GlobalProviderProcess(
            executable: executable,
            arguments: ["--print", "--input-format", "text", "--output-format", "json"]
                + claudePolicy(effectiveAccess, readable: readable, mcpExecutable: mcpExecutable, mcpTier: tier, browser: browser)
                + systemPromptArguments
                + [sessionID == nil ? "--session-id" : "--resume", requestedID.uuidString.lowercased()],
            directory: directory,
            extraEnvironment: extraEnvironment,
            deadline: deadline
        )
        try worker.write(Data(BrowserTools.prompt(prompt, using: browser).utf8))
        worker.closeInput()
        let output = try worker.readToEnd()
        guard try worker.exitStatus() == 0, let result = try? JSONDecoder().decode(ClaudeResult.self, from: output),
              result.type == "result", !result.is_error, result.session_id == requestedID, let text = result.result else {
            throw GlobalProviderRunError.failed
        }
        return try reply(text, sessionID: requestedID.uuidString.lowercased())
    }

    private static let validUltronMCPTiers: Set<String> = ["observe", "collaborate", "full"]
    static let defaultUltronMCPTier = "collaborate"

    /// Resolves Ultron's explicit MCP capability tier for `programa-mcp --tier <tier>`.
    /// Defaults to `"collaborate"` (blocking focus-stealing and destructive tools) and accepts
    /// valid `"observe"`, `"collaborate"`, or `"full"` overrides via `PROGRAMA_ULTRON_MCP_TIER`.
    static func ultronMCPTier(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        guard let raw = environment["PROGRAMA_ULTRON_MCP_TIER"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              validUltronMCPTiers.contains(raw) else {
            return defaultUltronMCPTier
        }
        return raw
    }

    private static func normalizedUltronMCPTier(_ raw: String) -> String {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return validUltronMCPTiers.contains(candidate) ? candidate : defaultUltronMCPTier
    }

    /// Claude's flags for each level. `--restricted` removes every tool that runs commands or code and confines the
    /// file tools to the working directory and `--add-dir`; `--tools` then leaves only reading and searching, and no
    /// MCP server loads. Operator mode can attach the bundled terminal and a verified browser session.
    static func claudePolicy(
        _ access: GlobalProviderAccess, readable: [URL], mcpExecutable: URL? = programaMCPExecutable(),
        mcpTier: String = ultronMCPTier(), browser: BrowserTools? = nil
    ) -> [String] {
        switch access {
        case .readOnly:
            let folders = readable.map(\.path).filter { $0.hasPrefix("/") }
            return [
                "--safe-mode", "--restricted", "--permission-prompts", "none", "--tools", "Read,Glob,Grep",
                "--disallowedTools", "mcp__*", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
            ] + (folders.isEmpty ? [] : ["--add-dir"] + folders)
        case .toolless:
            return [
                "--safe-mode", "--restricted", "--tools", "", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
                "--permission-prompts", "none",
            ]
        case .operatorMode:
            let browser = normalizedUltronMCPTier(mcpTier) == "observe" ? nil : browser
            guard let mcpExecutable,
                  let mcpConfig = claudeMCPConfig(
                      executable: mcpExecutable,
                      browser: browser,
                      mcpTier: mcpTier
                  ) else {
                return claudePolicy(.readOnly, readable: readable, mcpExecutable: nil)
            }
            let folders = readable.map(\.path).filter { $0.hasPrefix("/") }
            let allowed = browser != nil
                ? "Read,Glob,Grep,mcp__programa__*,mcp__browsee__*"
                : "Read,Glob,Grep,mcp__programa__*"
            return [
                "--permission-prompts", "none",
                "--tools", "Read,Glob,Grep",
                "--allowedTools", allowed,
                "--strict-mcp-config", "--mcp-config", mcpConfig,
            ] + (folders.isEmpty ? [] : ["--add-dir"] + folders)
        }
    }

    struct MCPCommand: Codable, Equatable {
        let command: String
        let args: [String]
    }

    static func operatorTools(executable: URL, tier: String, browser: BrowserTools?) -> [String: MCPCommand] {
        let tier = normalizedUltronMCPTier(tier)
        var tools = ["programa": MCPCommand(command: executable.path, args: ["--tier", tier, "--ultra"])]
        if let browser, tier != "observe" {
            tools["browsee"] = MCPCommand(command: browser.helper.path, args: browser.arguments)
        }
        return tools
    }

    static func claudeMCPConfig(
        executable: URL, browser: BrowserTools? = nil, mcpTier: String = ultronMCPTier()
    ) -> String? {
        let servers = operatorTools(executable: executable, tier: mcpTier, browser: browser)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(["mcpServers": servers]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Codex features each level turns off. A read-only turn keeps the shell, its only way to read files; the
    /// read-only sandbox refuses every write, network connection and the Programa socket.
    static func disabledCodexFeatures(_ access: GlobalProviderAccess) -> [String] {
        let common = [
            "apps", "browser_use", "computer_use", "hooks", "image_generation", "multi_agent", "multi_agent_v2",
            "plugins", "remote_control", "remote_plugin", "shell_snapshot", "tool_suggest",
        ]
        return access == .toolless ? common + ["shell_tool", "unified_exec"] : common
    }

    static func codexArguments(
        _ access: GlobalProviderAccess, profile: [String: String]? = nil, mcpExecutable: URL? = programaMCPExecutable(),
        mcpTier: String = ultronMCPTier(), browser: BrowserTools? = nil, disabling: [String] = []
    ) -> [String] {
        var base = [
            "app-server", "--stdio", "-c", "model_provider=\"openai\"", "-c", "web_search=\"disabled\"",
            "-c", "sandbox_mode=\"read-only\"", "-c", "approval_policy=\"never\"",
        ] + disabledCodexFeatures(access).flatMap { ["--disable", $0] }
        if access == .operatorMode, let mcpExecutable {
            guard let table = programaMCPTable(
                executable: mcpExecutable, browser: browser, mcpTier: mcpTier, disabling: disabling
            ) else { return [] }
            base += ["-c", table]
        } else if !disabling.isEmpty {
            guard let table = disabledMCPTable(for: disabling) else { return [] }
            base += ["-c", table]
        }
        guard let profile, let table = permissionsTable(profile) else { return base }
        return base + ["-c", "default_permissions=\"\(readProfile)\"", "-c", table]
    }

    /// A repeated mcp_servers override drops the earlier table. Include disabled peers in the same value.
    static func programaMCPTable(
        executable: URL, browser: BrowserTools? = nil, mcpTier: String = ultronMCPTier(), disabling: [String] = []
    ) -> String? {
        let commands = operatorTools(executable: executable, tier: mcpTier, browser: browser)
        return disabledMCPTable(for: disabling, keeping: commands)
    }

    /// The permissions profile a read-only Codex turn runs under. Codex's `read-only` sandbox alone reads the whole
    /// disk (keys, tokens, other sessions' scrollback), so the profile lists what it may read instead.
    static let readProfile = "programa_global_chat"

    /// What a read-only Codex turn may read: the system files commands need (`:minimal`), its own install folder (its
    /// sandbox helper runs from there), the turn's folder and the given repositories. Nil for a path that is not
    /// absolute. `executable` has its links resolved.
    static func codexReadable(executable: URL, directory: URL, readable: [URL]) -> [String: String]? {
        let install = executable.deletingLastPathComponent().deletingLastPathComponent()
        let paths = [install, directory] + readable
        guard paths.allSatisfy({ $0.path.hasPrefix("/") }) else { return nil }
        return Dictionary(paths.map { ($0.path, "read") }, uniquingKeysWith: { first, _ in first })
            .merging([":minimal": "read"]) { first, _ in first }
    }

    /// `permissions={<profile>={filesystem={…}}}` as TOML. Nil when a path holds a control character, which a TOML
    /// basic string can't carry as is; Codex would then read the whole value as a plain string and apply nothing.
    static func permissionsTable(_ filesystem: [String: String]) -> String? {
        var entries: [String] = []
        for (path, access) in filesystem.sorted(by: { $0.key < $1.key }) {
            guard !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
            let key = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            entries.append("\"\(key)\"=\"\(access)\"")
        }
        return "permissions={\(readProfile)={filesystem={\(entries.joined(separator: ","))}}}"
    }

    private static func runCodex(
        executable: URL, access: GlobalProviderAccess, directory: URL, readable: [URL], prompt: String, sessionID: String?,
        socketPath: String?, systemPrompt: String?, deadline: ContinuousClock.Instant, scope: BrowserScope?
    ) throws -> GlobalProviderReply {
        let requestedID = try validatedSessionID(sessionID)
        let mcpExecutable = access == .operatorMode ? programaMCPExecutable() : nil
        let effectiveAccess: GlobalProviderAccess = (access == .operatorMode && mcpExecutable == nil) ? .readOnly : access
        let extraEnvironment: [String: String] = (effectiveAccess == .operatorMode ? socketPath : nil)
            .map { ["PROGRAMA_SOCKET_PATH": $0] } ?? [:]
        // Its sandbox helper can't start Codex through a link, so a read-only turn runs the file the link points to.
        let executable = effectiveAccess != .toolless ? executable.resolvingSymlinksInPath() : executable
        let profile: [String: String]?
        if effectiveAccess != .toolless {
            guard let readable = codexReadable(executable: executable, directory: directory, readable: readable) else {
                throw GlobalProviderRunError.policyConflict
            }
            profile = readable
        } else {
            profile = nil
        }
        func start(_ arguments: [String]) throws -> CodexClient {
            guard !arguments.isEmpty, profile == nil || arguments.contains("default_permissions=\"\(readProfile)\"") else {
                throw GlobalProviderRunError.policyConflict
            }
            return try CodexClient(
                executable: executable, arguments: arguments, access: effectiveAccess, profile: profile, directory: directory,
                extraEnvironment: extraEnvironment, deadline: deadline
            )
        }

        // Inspect the user's effective registrations before overriding any reserved name for this turn.
        var client = try start(codexArguments(effectiveAccess, profile: profile, mcpExecutable: nil))
        let initial = try client.servers(in: directory)
        let tier = ultronMCPTier()
        let browser = mcpExecutable == nil ? nil : BrowserTools.current(scope, tier: tier)
        let plan = try CodexTools(initial: initial, executable: mcpExecutable, tier: tier, browser: browser)
        if !plan.commands.isEmpty || !plan.disabling.isEmpty {
            client = try start(codexArguments(
                effectiveAccess, profile: profile, mcpExecutable: mcpExecutable,
                mcpTier: tier, browser: plan.browser, disabling: plan.disabling
            ))
            try plan.verify(client.servers(in: directory))
        }
        // Omitted environments select Codex's default execution environment; an empty list disables the shell.
        let settings = CodexThreadSettings(
            cwd: directory.path, approvalPolicy: "never", sandbox: "read-only", environments: access == .toolless ? [] : nil
        )

        let account: CodexAccount = try client.request("account/read", id: 2, params: ["refreshToken": false])
        if account.requiresOpenaiAuth && account.account == nil { throw GlobalProviderRunError.authenticationRequired }

        let thread: CodexThreadEnvelope
        if let requestedID {
            do {
                thread = try client.request(
                    "thread/resume", id: 3,
                    params: CodexThreadResume(threadId: requestedID.uuidString.lowercased(), settings: settings)
                )
            } catch let error as GlobalProviderRunError where error == .failed {
                throw GlobalProviderRunError.sessionUnavailable
            }
            guard thread.thread.id == requestedID else { throw GlobalProviderRunError.sessionUnavailable }
        } else {
            let developerInstructions = systemPrompt.flatMap {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
            }
            thread = try client.request(
                "thread/start", id: 3,
                params: CodexThreadStart(settings: settings, developerInstructions: developerInstructions)
            )
        }
        let threadID = thread.thread.id.uuidString.lowercased()
        let answer = try client.turn(
            threadID: threadID, prompt: BrowserTools.prompt(prompt, using: plan.browser), environments: settings.environments
        )
        client.settle()
        return try reply(answer, sessionID: threadID)
    }

    private static func safeArgument(_ value: String) -> Bool {
        !value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    static func disabledMCPTable(for names: [String], keeping commands: [String: MCPCommand] = [:]) -> String? {
        guard names.count <= 128, Set(names).isDisjoint(with: commands.keys), names.allSatisfy({ name in
            !name.isEmpty && name.utf8.count <= 100 && name.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
        }) else { return nil }
        var entries = names.sorted().map { "\"\($0)\"={enabled=false}" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        for (name, tool) in commands.sorted(by: { $0.key < $1.key }) {
            guard name == "programa" || name == "browsee", tool.command.hasPrefix("/"),
                  ([tool.command] + tool.args).allSatisfy(safeArgument),
                  let command = try? encoder.encode(tool.command), let args = try? encoder.encode(tool.args) else { return nil }
            let environment = name == "programa" ? ",env_vars=[\"PROGRAMA_SOCKET_PATH\"]" : ""
            entries.append("\"\(name)\"={command=\(String(decoding: command, as: UTF8.self)),args=\(String(decoding: args, as: UTF8.self)),enabled=true\(environment)}")
        }
        return "mcp_servers={\(entries.joined(separator: ","))}"
    }

    struct MCPServer: Decodable {
        struct ToolRule: Decodable, Equatable {
            let approval_mode: String?
        }

        let enabled: Bool
        let command: String?
        let args: [String]?
        let env: [String: String]?
        let env_vars: [String]?
        let cwd: String?
        let url: String?
        let environment_id: String?
        let enabled_tools: [String]?
        let disabled_tools: [String]?
        let default_tools_approval_mode: String?
        let tools: [String: ToolRule]?

        // An empty allowlist denies every tool. It cannot be treated as an absent allowlist.
        func preservesAccess(of previous: MCPServer?) -> Bool {
            enabled_tools == previous?.enabled_tools && disabled_tools == previous?.disabled_tools
                && default_tools_approval_mode == previous?.default_tools_approval_mode && tools == previous?.tools
        }

        private var isLocal: Bool {
            enabled && (env?.isEmpty ?? true)
                && cwd == nil && url == nil && (environment_id == nil || environment_id == "local")
        }

        func matches(_ tool: MCPCommand, named name: String) -> Bool {
            isLocal && command == tool.command && args == tool.args
                && (env_vars ?? []) == (name == "programa" ? ["PROGRAMA_SOCKET_PATH"] : [])
        }

        // Accept the bare registrations written by the installers only on the first read.
        func installedTerminal(_ terminal: MCPCommand) -> Bool {
            isLocal && command == terminal.command && (args ?? []).isEmpty && (env_vars ?? []).isEmpty
        }

        func installedBrowser(_ browser: BrowserTools, terminal: URL) -> Bool {
            guard isLocal, (env_vars ?? []).isEmpty else { return false }
            if command == browser.helper.path { return (args ?? []).isEmpty || args == ["--session", "programa"] }
            let cli = terminal.deletingLastPathComponent().appendingPathComponent("programa")
            return command == cli.path && (args == ["browsee", "mcp"] || args == ["browsee", "mcp", "--session", "programa"])
        }
    }

    struct CodexTools {
        let browser: BrowserTools?
        let commands: [String: MCPCommand]
        let disabling: [String]
        private let registrations: [String: MCPServer]

        init(initial: [String: MCPServer], executable: URL?, tier: String, browser candidate: BrowserTools?) throws {
            let browser = candidate.flatMap { browser -> BrowserTools? in
                guard let executable else { return nil }
                if let entry = initial["browsee"], !entry.installedBrowser(browser, terminal: executable) { return nil }
                return browser
            }
            let commands = executable.map { operatorTools(executable: $0, tier: tier, browser: browser) } ?? [:]
            if let terminal = commands["programa"], let registered = initial["programa"],
               !registered.installedTerminal(terminal), !registered.matches(terminal, named: "programa") {
                throw GlobalProviderRunError.policyConflict
            }
            self.browser = commands["browsee"] == nil ? nil : browser
            self.commands = commands
            registrations = initial.filter { commands[$0.key] != nil }
            disabling = initial.compactMap { $0.value.enabled && commands[$0.key] == nil ? $0.key : nil }.sorted()
        }

        func verify(_ servers: [String: MCPServer]) throws {
            let enabled = servers.filter { $0.value.enabled }
            guard enabled.count == commands.count, commands.allSatisfy({ name, tool in
                guard let server = enabled[name] else { return false }
                return server.matches(tool, named: name) && server.preservesAccess(of: registrations[name])
            }) else { throw GlobalProviderRunError.policyConflict }
        }
    }

    private static func validatedSessionID(_ id: String?) throws -> UUID? {
        guard let id else { return nil }
        guard let value = UUID(uuidString: id) else { throw GlobalProviderRunError.sessionUnavailable }
        return value
    }

    private static func reply(_ text: String, sessionID: String) throws -> GlobalProviderReply {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 16 * 1024 else { throw GlobalProviderRunError.failed }
        return GlobalProviderReply(text: text, sessionID: sessionID)
    }

    private struct CodexThreadSettings {
        let cwd: String
        let approvalPolicy: String
        let sandbox: String
        let environments: [String]?
    }

    private struct CodexThreadStart: Encodable {
        let cwd: String
        let approvalPolicy: String
        let sandbox: String
        let environments: [String]?
        let dynamicTools: [String] = []
        let developerInstructions: String?

        init(settings: CodexThreadSettings, developerInstructions: String? = nil) {
            cwd = settings.cwd
            approvalPolicy = settings.approvalPolicy
            sandbox = settings.sandbox
            environments = settings.environments
            self.developerInstructions = developerInstructions
        }
    }

    private struct CodexThreadResume: Encodable {
        let threadId: String
        let cwd: String
        let approvalPolicy: String
        let sandbox: String
        let excludeTurns = true

        init(threadId: String, settings: CodexThreadSettings) {
            self.threadId = threadId
            cwd = settings.cwd
            approvalPolicy = settings.approvalPolicy
            sandbox = settings.sandbox
        }
    }

    private struct CodexThreadEnvelope: Decodable {
        struct Thread: Decodable { let id: UUID }
        let thread: Thread
    }

    private struct CodexAccount: Decodable {
        struct Account: Decodable { let type: String }
        let account: Account?
        let requiresOpenaiAuth: Bool
    }

    private struct CodexConfigEnvelope: Decodable {
        struct Config: Decodable {
            struct Profile: Decodable { let filesystem: [String: Loose]? }
            /// A string, or nil for any other value, such as the `glob_scan_max_depth` Codex lists among the paths.
            struct Loose: Decodable {
                let value: String?
                init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(String.self) }
            }
            let mcp_servers: [String: MCPServer]?
            let model_provider: String?
            let default_permissions: String?
            let permissions: [String: Profile]?
            let approval_policy: String?
            let sandbox_mode: String?
            let web_search: String?
            let features: [String: Bool?]?
        }
        let config: Config
    }

    private struct CodexRequest<Params: Encodable>: Encodable {
        let id: Int?
        let method: String
        let params: Params?
    }

    /// JSON-RPC ids are numbers or strings; a reply must echo the server's id unchanged.
    private enum CodexRequestID: Codable {
        case number(Int), text(String)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let number = try? value.decode(Int.self) { self = .number(number) } else { self = .text(try value.decode(String.self)) }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case let .number(number): try value.encode(number)
            case let .text(text): try value.encode(text)
            }
        }
    }

    private struct CodexMessage: Decodable {
        let id: Int?
        let method: String?
        /// The server asks the client something and waits for a reply carrying `requestID`.
        let isRequest: Bool
        /// Nil for a request whose id is neither a number nor a string; such a request fails the run.
        let requestID: CodexRequestID?

        private enum CodingKeys: String, CodingKey { case id, method }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try? fields.decode(Int.self, forKey: .id)
            method = try fields.decodeIfPresent(String.self, forKey: .method)
            isRequest = fields.contains(.id) && method != nil
            requestID = isRequest ? try? fields.decode(CodexRequestID.self, forKey: .id) : nil
        }
    }

    private struct CodexReply<Result: Encodable>: Encodable {
        let id: CodexRequestID
        let result: Result
    }

    private struct CodexReplyError: Encodable {
        struct Body: Encodable {
            let code: Int
            let message: String
        }
        let id: CodexRequestID
        let error: Body
    }

    private struct CodexToolCallFailure: Encodable {
        let contentItems: [Empty] = []
        let success = false
    }

    private struct CodexResult<Result: Decodable>: Decodable { let result: Result }
    private struct CodexNotification<Params: Decodable>: Decodable { let params: Params }
    private struct Empty: Codable {}

    private struct CodexInitialize: Encodable {
        struct Client: Encodable {
            let name = "programa"
            let title = "Programa"
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        }
        struct Capabilities: Encodable {
            // Codex gates the empty environments list behind its experimental protocol.
            let experimentalApi = true
            let requestAttestation = false
        }
        let clientInfo = Client()
        let capabilities = Capabilities()
    }

    private struct CodexTurnStart: Encodable {
        struct Text: Encodable {
            let type = "text"
            let text: String
            let text_elements: [String] = []
        }
        let threadId: String
        let input: [Text]
        let environments: [String]?
    }

    private struct CodexItem: Decodable {
        let type: String
        let text: String?
        let phase: String?

        var answer: String? {
            guard type == "agentMessage", phase == nil || phase == "final_answer" else { return nil }
            return text
        }
    }

    private struct CodexItemCompleted: Decodable {
        let threadId: String
        let turnId: String
        let item: CodexItem
    }

    private struct CodexTurn: Decodable {
        let id: String
        let status: String
        let items: [CodexItem]
    }

    private struct CodexTurnEnvelope: Decodable {
        let threadId: String?
        let turn: CodexTurn
    }

    private struct CodexClient {
        private let worker: GlobalProviderProcess
        private let decoder = JSONDecoder()
        private let encoder = JSONEncoder()

        /// Read-only turns refuse every approval and question so a turn never stops partway; the judge treats any
        /// server request as a conflict.
        private let access: GlobalProviderAccess
        /// The read profile's paths, which the loaded configuration must match exactly.
        private let profile: [String: String]?

        init(
            executable: URL, arguments: [String], access: GlobalProviderAccess, profile: [String: String]? = nil, directory: URL,
            extraEnvironment: [String: String] = [:], deadline: ContinuousClock.Instant
        ) throws {
            self.access = access
            self.profile = profile
            worker = try GlobalProviderProcess(
                executable: executable, arguments: arguments, directory: directory,
                extraEnvironment: extraEnvironment, deadline: deadline
            )
            let _: Empty = try request("initialize", id: 0, params: CodexInitialize())
            try send("initialized", id: nil, params: Empty())
        }

        func settle() {
            worker.settle()
        }

        func servers(in directory: URL) throws -> [String: MCPServer] {
            let response: CodexConfigEnvelope = try request("config/read", id: 1, params: ["cwd": directory.path])
            let config = response.config
            guard config.model_provider == "openai", config.approval_policy == "never", config.sandbox_mode == "read-only",
                  config.web_search == "disabled",
                  disabledCodexFeatures(access).allSatisfy({ config.features?[$0] == .some(false) }) else {
                throw GlobalProviderRunError.policyConflict
            }
            if let profile {
                let loaded = (config.permissions?[readProfile]?.filesystem ?? [:]).compactMapValues(\.value)
                guard config.default_permissions == readProfile, loaded == profile else { throw GlobalProviderRunError.policyConflict }
            }
            return config.mcp_servers ?? [:]
        }

        func request<Params: Encodable, Result: Decodable>(_ method: String, id: Int, params: Params) throws -> Result {
            try send(method, id: id, params: params)
            while let line = try worker.readLine() {
                let message = try decoder.decode(CodexMessage.self, from: line)
                if message.isRequest {
                    guard let request = message.requestID else { throw GlobalProviderRunError.policyConflict }
                    try answer(request, method: message.method ?? "")
                    continue
                }
                if message.id == id {
                    guard let response = try? decoder.decode(CodexResult<Result>.self, from: line) else {
                        throw GlobalProviderRunError.failed
                    }
                    return response.result
                }
            }
            throw GlobalProviderRunError.failed
        }

        func turn(threadID: String, prompt: String, environments: [String]?) throws -> String {
            let requestID = 4
            try send(
                "turn/start", id: requestID,
                params: CodexTurnStart(threadId: threadID, input: [.init(text: prompt)], environments: environments)
            )
            var id: String?
            var answers: [String: String] = [:]
            var completed: CodexTurn?
            while let line = try worker.readLine() {
                let message = try decoder.decode(CodexMessage.self, from: line)
                if message.isRequest {
                    guard let request = message.requestID else { throw GlobalProviderRunError.policyConflict }
                    try answer(request, method: message.method ?? "")
                    continue
                }
                if message.id == requestID {
                    guard let response = try? decoder.decode(CodexResult<CodexTurnEnvelope>.self, from: line) else {
                        throw GlobalProviderRunError.failed
                    }
                    id = response.result.turn.id
                }
                switch message.method {
                case "item/completed":
                    let item = try decoder.decode(CodexNotification<CodexItemCompleted>.self, from: line).params
                    if item.threadId == threadID, let answer = item.item.answer { answers[item.turnId] = answer }
                case "turn/completed":
                    let response = try decoder.decode(CodexNotification<CodexTurnEnvelope>.self, from: line).params
                    if response.threadId == threadID { completed = response.turn }
                default:
                    break
                }
                if let id, let completed, completed.id == id {
                    guard completed.status == "completed",
                          let text = completed.items.reversed().compactMap(\.answer).first ?? answers[id] else {
                        throw GlobalProviderRunError.failed
                    }
                    return text
                }
            }
            throw GlobalProviderRunError.failed
        }

        /// Shapes follow the app-server schema for each request. `approval_policy=never` should not send approvals;
        /// any that arrive are declined, questions to a person are declined or left unanswered, and anything else
        /// gets a JSON-RPC error, so the turn carries on either way.
        private func answer(_ id: CodexRequestID, method: String) throws {
            guard access != .toolless else { throw GlobalProviderRunError.policyConflict }
            switch method {
            case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
                try reply(id, result: ["decision": "decline"])
            case "execCommandApproval", "applyPatchApproval":
                try reply(id, result: ["decision": ["denied": ["rejection": "Global Chat only reads."]]])
            case "mcpServer/elicitation/request":
                try reply(id, result: ["action": "decline"])
            case "item/permissions/requestApproval":
                try reply(id, result: ["permissions": Empty()])
            case "item/tool/requestUserInput":
                try reply(id, result: ["answers": [String: Empty]()])
            case "item/tool/call":
                try reply(id, result: CodexToolCallFailure())
            default:
                var bytes = try encoder.encode(CodexReplyError(
                    id: id, error: .init(code: -32601, message: "Programa cannot answer \(method) during a chat turn.")
                ))
                bytes.append(0x0A)
                try worker.write(bytes)
            }
        }

        private func reply<Result: Encodable>(_ id: CodexRequestID, result: Result) throws {
            var bytes = try encoder.encode(CodexReply(id: id, result: result))
            bytes.append(0x0A)
            try worker.write(bytes)
        }

        private func send<Params: Encodable>(_ method: String, id: Int?, params: Params) throws {
            var bytes = try encoder.encode(CodexRequest(id: id, method: method, params: params))
            bytes.append(0x0A)
            try worker.write(bytes)
        }
    }
}

/// Each instance is owned by a single detached task. The polling window bounds cancellation latency without a reader task or an unbounded pipe buffer.
nonisolated private final class GlobalProviderProcess {
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let deadline: ContinuousClock.Instant
    private var buffer = Data()
    private var root: GlobalProviderProcesses.Identity?
    private var phase = Phase.working
    private var lastScan = ContinuousClock.now

    private enum Phase {
        /// Descendants are recorded, and releasing the process ends them all, even ones the provider no longer parents.
        case working
        /// The work ended cleanly but the provider still runs (Codex's app-server): releasing it ends only its live tree.
        case settled
        /// The provider exited on its own; background commands it left keep running.
        case finished
    }
    /// Bounds one unread line or a whole read-to-end result. A long tool turn streams far more than this in total.
    private let outputLimit = 4 * 1024 * 1024

    init(
        executable: URL, arguments: [String], directory: URL,
        extraEnvironment: [String: String] = [:], deadline: ContinuousClock.Instant
    ) throws {
        self.deadline = deadline
        process.executableURL = executable
        process.currentDirectoryURL = directory
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // The system PATH only, so the programa CLI in ~/.local/bin is not found, and no SSH agent. Programa's own
        // variables stay out unless explicitly passed in `extraEnvironment` (e.g. `PROGRAMA_SOCKET_PATH` in
        // operator mode so `programa-mcp` connects to this running instance).
        let inherited = ["USER", "LOGNAME", "LANG", "LC_ALL"]
        var controlled: [String: String] = [
            "HOME": home,
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": FileManager.default.temporaryDirectory.path,
        ]
        for (key, value) in extraEnvironment {
            controlled[key] = value
        }
        process.environment = environment.filter { inherited.contains($0.key) }.merging(controlled) { _, controlled in controlled }
        let input = stdin.fileHandleForWriting.fileDescriptor
        let output = stdout.fileHandleForReading.fileDescriptor
        guard fcntl(input, F_SETNOSIGPIPE, 1) >= 0,
              fcntl(input, F_SETFL, O_NONBLOCK) >= 0, fcntl(output, F_SETFL, O_NONBLOCK) >= 0 else {
            throw GlobalProviderRunError.failed
        }
        guard GlobalProviderProcesses.admitsNewProcesses else { throw GlobalProviderRunError.failed }
        try Task.checkCancellation()
        do {
            try process.run()
        } catch {
            throw GlobalProviderRunError.executableUnavailable
        }
        guard let identity = GlobalProviderProcesses.track(process.processIdentifier) else {
            // Untracked, it could outlive a quit, so it never runs.
            if process.isRunning {
                Darwin.kill(-process.processIdentifier, SIGKILL)
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
            throw GlobalProviderRunError.failed
        }
        root = identity
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
    }

    deinit {
        // Stop, the time limit or a failure: end every tool the provider started, even after the provider itself exited.
        if let root, phase != .finished { GlobalProviderProcesses.tearDown(root) }
        if process.isRunning { process.waitUntilExit() }
        closeInput()
        try? stdout.fileHandleForReading.close()
    }

    func exitStatus() throws -> Int32 {
        while process.isRunning {
            try checkDeadline()
            usleep(10_000)
        }
        process.waitUntilExit()
        phase = .finished
        if let root { GlobalProviderProcesses.release(root) }
        return process.terminationStatus
    }

    func closeInput() {
        try? stdin.fileHandleForWriting.close()
    }

    /// Call once the provider's turn ended cleanly while the provider itself keeps running.
    func settle() {
        guard let root, phase == .working else { return }
        phase = .settled
        GlobalProviderProcesses.forgetDescendants(of: root)
    }

    func write(_ bytes: Data) throws {
        let fd = stdin.fileHandleForWriting.fileDescriptor
        try bytes.withUnsafeBytes { storage in
            guard let base = storage.baseAddress else { return }
            var offset = 0
            while offset < storage.count {
                try wait(on: fd, event: Int16(POLLOUT))
                let count = Darwin.write(fd, base.advanced(by: offset), storage.count - offset)
                if count > 0 {
                    offset += count
                } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                    throw GlobalProviderRunError.failed
                }
            }
        }
    }

    func readLine() throws -> Data? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                if !line.isEmpty { return line }
                continue
            }
            guard let chunk = try readChunk() else {
                guard !buffer.isEmpty else { return nil }
                defer { buffer.removeAll() }
                return buffer
            }
            buffer.append(chunk)
            guard buffer.count <= outputLimit else { throw GlobalProviderRunError.failed }
        }
    }

    func readToEnd() throws -> Data {
        var data = Data()
        while let chunk = try readChunk() {
            data.append(chunk)
            guard data.count <= outputLimit else { throw GlobalProviderRunError.failed }
        }
        return data
    }

    private func readChunk() throws -> Data? {
        let fd = stdout.fileHandleForReading.fileDescriptor
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            try wait(on: fd, event: Int16(POLLIN))
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 { return nil }
            if count > 0 { return Data(bytes.prefix(count)) }
            if errno != EINTR && errno != EAGAIN { throw GlobalProviderRunError.failed }
        }
    }

    private func wait(on fd: Int32, event: Int16) throws {
        var descriptor = pollfd(fd: fd, events: event, revents: 0)
        while true {
            try checkDeadline()
            let status = Darwin.poll(&descriptor, 1, 100)
            if status > 0 { return }
            if status < 0, errno != EINTR { throw GlobalProviderRunError.failed }
        }
    }

    private func checkDeadline() throws {
        try Task.checkCancellation()
        guard .now < deadline else { throw GlobalProviderRunError.timedOut }
        if let root, phase == .working, lastScan.duration(to: .now) >= .milliseconds(100) {
            lastScan = .now
            GlobalProviderProcesses.observe(root)
        }
    }
}

/// Ending a provider ends the tools it started too (builds, gh, shells), on Stop, timeout, a finished Codex turn,
/// or quitting Programa, including tools still running after the provider itself exited.
nonisolated private enum GlobalProviderProcesses {
    /// A pid with its start time, so a pid the system reused for another process is never signaled.
    struct Identity: Hashable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64
    }

    private struct Registry {
        /// Each provider a turn still owns, with the descendants seen while it ran. An entry leaves exactly once:
        /// on a clean finish, on teardown, or when Programa quits; only the caller that removes it ends the tools.
        var owned: [Identity: [Identity]] = [:]
        /// Set once Programa starts quitting; a process started after that is ended at once.
        var quitting = false
    }

    private static let registry = OSAllocatedUnfairLock(initialState: Registry())
    /// Ends every provider a turn still owns and refuses new ones; the app's quit handler is the only caller.
    static func quit() {
        let owned = registry.withLock { registry in
            registry.quitting = true
            defer { registry.owned.removeAll() }
            return registry.owned
        }
        for (root, descendants) in owned { terminate(root, descendants: descendants) }
    }

    #if DEBUG
    static func resetQuit() {
        registry.withLock { $0.quitting = false }
    }
    #endif

    /// False once Programa is quitting, so nothing new is spawned. `track` still ends a process that started anyway.
    static var admitsNewProcesses: Bool {
        registry.withLock { !$0.quitting }
    }

    /// Nil when the process must not be used: its start time could not be read, or Programa is quitting and the
    /// process has already been ended.
    static func track(_ pid: pid_t) -> Identity? {
        guard let identity = identity(of: pid) else { return nil }
        let quitting = registry.withLock { registry in
            if !registry.quitting { registry.owned[identity] = [] }
            return registry.quitting
        }
        if quitting {
            terminate(identity, descendants: [])
            return nil
        }
        return identity
    }

    /// The provider finished on its own: background commands it left keep running, as they would in a terminal.
    static func release(_ root: Identity) {
        registry.withLock { _ = $0.owned.removeValue(forKey: root) }
    }

    /// A clean turn's commands that already left the provider's tree keep running, as after a finished Claude turn.
    static func forgetDescendants(of root: Identity) {
        registry.withLock { registry in
            if registry.owned[root] != nil { registry.owned[root] = [] }
        }
    }

    /// Ends the provider and everything it started, unless a quit already did.
    static func tearDown(_ root: Identity) {
        guard let descendants = registry.withLock({ $0.owned.removeValue(forKey: root) }) else { return }
        terminate(root, descendants: descendants)
    }

    /// Records the provider's current descendants, so tools reparented after the provider exits can still be ended.
    static func observe(_ root: Identity) {
        guard let known = registry.withLock({ $0.owned[root] }) else { return }
        let current = descendants(of: root, known: known)
        registry.withLock { registry in
            if registry.owned[root] != nil { registry.owned[root] = current }
        }
    }

    private static func descendants(of root: Identity, known: [Identity]) -> [Identity] {
        var found: [Identity] = []
        var seen: Set<pid_t> = [root.pid]
        var pending = identity(of: root.pid) == root ? [root.pid] : []
        for member in known where seen.insert(member.pid).inserted && identity(of: member.pid) == member {
            found.append(member)
            pending.append(member.pid)
        }
        while let pid = pending.popLast() {
            for child in children(of: pid) where seen.insert(child).inserted {
                guard let identity = identity(of: child) else { continue }
                found.append(identity)
                pending.append(child)
            }
        }
        return found
    }

    /// Foundation starts the CLI as the leader of its own process group, so killing the group reaches children
    /// whose parent already exited. Tools that start their own group or session (Codex runs commands in a PTY)
    /// are only reachable through the process tree, which is frozen with SIGSTOP first so nothing forks away.
    /// A recorded process is stopped only while its start time still matches, and a child only while its parent is
    /// the stopped process it was found under, so no pid signaled here belongs to another program.
    private static func terminate(_ root: Identity, descendants: [Identity]) {
        var frozen: [pid_t] = []
        var pending: [pid_t] = []
        for expected in [root] + descendants
        where !frozen.contains(expected.pid) && freeze(expected.pid, if: { identity(of: $0) == expected }) {
            frozen.append(expected.pid)
            pending.append(expected.pid)
        }
        while let pid = pending.popLast() {
            for child in children(of: pid)
            where !frozen.contains(child) && freeze(child, if: { info(of: $0).map { pid_t($0.pbi_ppid) } == pid }) {
                frozen.append(child)
                pending.append(child)
            }
        }
        // A group id is reused only once the group is empty, so a stopped member proves the group is still the root's.
        if frozen.contains(where: { info(of: $0).map { pid_t($0.pbi_pgid) } == root.pid }) { Darwin.kill(-root.pid, SIGKILL) }
        for pid in frozen { Darwin.kill(pid, SIGKILL) }
    }

    /// Stops `pid` only while `isOurs` holds for it; a pid reused between the checks is resumed and left alone.
    private static func freeze(_ pid: pid_t, if isOurs: (pid_t) -> Bool) -> Bool {
        guard pid > 1, isOurs(pid), Darwin.kill(pid, SIGSTOP) == 0 else { return false }
        guard isOurs(pid) else {
            Darwin.kill(pid, SIGCONT)
            return false
        }
        return true
    }

    private static func identity(of pid: pid_t) -> Identity? {
        info(of: pid).map { Identity(pid: pid, seconds: $0.pbi_start_tvsec, microseconds: $0.pbi_start_tvusec) }
    }

    private static func info(of pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func children(of pid: pid_t) -> [pid_t] {
        let estimate = proc_listchildpids(pid, nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 16)
        let found = pids.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        return pids.prefix(max(0, Int(found))).filter { $0 > 0 }
    }
}
