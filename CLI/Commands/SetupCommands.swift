import Foundation

/// Host CLI integration probe result shared by `programa setup` and `programa doctor --json`.
struct HostCLIIntegrationStatus: Encodable {
    let id: String
    let displayName: String
    let executablePath: String?
    let detected: Bool
    let installed: Bool
    let detail: String
    let fix: String
}

private struct SetupActionResult: Encodable {
    let id: String
    let status: String
    let detail: String
}

private struct SetupReport: Encodable {
    let status: String
    let dryRun: Bool
    let hosts: [SetupActionResult]
}

extension ProgramaCLI {
    func setupDescriptors() -> [CommandDescriptor] {
        [
            CommandDescriptor(
                names: ["setup"],
                helpLines: ["setup [--yes] [--dry-run] [--json]"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa setup [--yes] [--dry-run] [--json]

                Detect installed coding-agent CLIs (Claude Code, Codex, OpenCode, Browsee)
                and idempotently install or repair their Programa hook and MCP integrations.

                Flags:
                  --yes       Apply changes without interactive confirmation prompts
                  --dry-run   Inspect detected CLIs and report what setup would change
                  --json      Print structured JSON results
                """,
                grammar: CLIArgumentGrammar(booleanOptions: ["yes", "dry-run", "json"]),
                execute: nil
            ),
        ]
    }

    /// Probes every supported host CLI on disk without mutating files or launching UI.
    func detectHostCLIIntegrations() -> [HostCLIIntegrationStatus] {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let claudeDir = env["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.claude"
        let codexDir = env["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.codex"
        let xdgConfig = env["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.config"
        var results: [HostCLIIntegrationStatus] = []

        // 1. Claude Code
        let claudeBin = resolveHostBinary(named: "claude", extraPaths: [
            "\(home)/.local/bin/claude",
            "\(home)/.bun/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ])
        let claudeSettings = "\(claudeDir)/settings.json"
        let claudeInstalled = fileContains(claudeSettings, substring: "programa")
        results.append(HostCLIIntegrationStatus(
            id: "host.claude",
            displayName: "Claude Code",
            executablePath: claudeBin,
            detected: claudeBin != nil || FileManager.default.fileExists(atPath: claudeDir),
            installed: claudeInstalled,
            detail: claudeInstalled
                ? "Programa hooks configured in \(claudeSettings)"
                : (claudeBin != nil ? "Claude Code detected at \(claudeBin!) but Programa hooks are not installed" : "Claude Code not detected"),
            fix: claudeInstalled ? "" : "Run: programa setup"
        ))

        // 2. Codex (requires both hooks.json and config.toml trust/MCP entries)
        let codexBin = resolveHostBinary(named: "codex", extraPaths: [
            "\(home)/.local/bin/codex",
            "\(home)/.bun/bin/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
        ])
        let codexHooks = "\(codexDir)/hooks.json"
        let codexConfig = "\(codexDir)/config.toml"
        let codexInstalled = fileContains(codexHooks, substring: "programa")
            && fileContains(codexConfig, substring: "hooks.json")
        results.append(HostCLIIntegrationStatus(
            id: "host.codex",
            displayName: "Codex",
            executablePath: codexBin,
            detected: codexBin != nil || FileManager.default.fileExists(atPath: codexDir),
            installed: codexInstalled,
            detail: codexInstalled
                ? "Programa hooks and trust entries configured in \(codexDir)"
                : (codexBin != nil ? "Codex detected at \(codexBin!) but Programa hooks or trust entries are incomplete" : "Codex not detected"),
            fix: codexInstalled ? "" : "Run: programa setup"
        ))

        // 3. OpenCode
        let openCodeBin = resolveHostBinary(named: "opencode", extraPaths: [
            "\(home)/.local/bin/opencode",
            "\(home)/.bun/bin/opencode",
            "/opt/homebrew/bin/opencode",
            "/usr/local/bin/opencode",
        ])
        let openCodePlugin = "\(xdgConfig)/opencode/plugins/programa.js"
        let openCodeLegacy = "\(xdgConfig)/opencode/plugin/programa.js"
        let openCodeInstalled = FileManager.default.fileExists(atPath: openCodePlugin)
            || FileManager.default.fileExists(atPath: openCodeLegacy)
        results.append(HostCLIIntegrationStatus(
            id: "host.opencode",
            displayName: "OpenCode",
            executablePath: openCodeBin,
            detected: openCodeBin != nil || FileManager.default.fileExists(atPath: "\(xdgConfig)/opencode"),
            installed: openCodeInstalled,
            detail: openCodeInstalled
                ? "Programa OpenCode plugin installed"
                : (openCodeBin != nil ? "OpenCode detected at \(openCodeBin!) but Programa plugin is not installed" : "OpenCode not detected"),
            fix: openCodeInstalled ? "" : "Run: programa setup"
        ))

        // 4. Browsee
        let browseeBin = resolveHostBinary(named: "browsee", extraPaths: [
            "\(home)/.local/bin/browsee",
            "/opt/homebrew/bin/browsee",
            "/usr/local/bin/browsee",
            "/Applications/Browsee.app/Contents/Resources/bin/browsee",
        ])
        let browseeInstalled = fileContains("\(home)/.claude.json", substring: "browsee")
            || fileContains(codexConfig, substring: "browsee")
        results.append(HostCLIIntegrationStatus(
            id: "host.browsee",
            displayName: "Browsee",
            executablePath: browseeBin,
            detected: browseeBin != nil || FileManager.default.fileExists(atPath: "/Applications/Browsee.app"),
            installed: browseeInstalled,
            detail: browseeInstalled
                ? "Browsee MCP registration detected"
                : (browseeBin != nil ? "Browsee detected at \(browseeBin!) but MCP integration is not registered" : "Browsee not detected"),
            fix: browseeInstalled ? "" : "Run: programa setup"
        ))

        return results
    }

    func runSetup(commandArgs: [String]) throws {
        let dryRun = hasFlag(commandArgs, name: "--dry-run")
        let emitJSON = hasFlag(commandArgs, name: "--json")
        let assumeYes = hasFlag(commandArgs, name: "--yes")
        let statuses = detectHostCLIIntegrations()
        var outcomes: [SetupActionResult] = []
        var hadFailure = false

        for host in statuses {
            guard host.detected else {
                outcomes.append(SetupActionResult(id: host.id, status: "skipped", detail: host.detail))
                continue
            }
            if host.installed {
                outcomes.append(SetupActionResult(id: host.id, status: "ok", detail: "Already installed"))
                continue
            }
            if dryRun {
                outcomes.append(SetupActionResult(id: host.id, status: "pending", detail: "Would install \(host.displayName) integration"))
                continue
            }

            do {
                try withInstallerStdoutRedirectedToStderr(enabled: emitJSON) {
                    switch host.id {
                    case "host.claude":
                        try runClaudeInstallIntegration()
                    case "host.codex":
                        try runCodexHooksMutation(install: true)
                    case "host.opencode":
                        try runOpenCodeInstallIntegration()
                    case "host.browsee":
                        var browseeArgs = ["install-mcp"]
                        if assumeYes { browseeArgs.append("--yes") }
                        try runBrowsee(arguments: browseeArgs)
                    default:
                        break
                    }
                }
                let postStatus = detectHostCLIIntegrations().first { $0.id == host.id }
                if postStatus?.installed == true {
                    outcomes.append(SetupActionResult(id: host.id, status: "installed", detail: "Installed \(host.displayName) integration"))
                } else {
                    outcomes.append(SetupActionResult(id: host.id, status: "skipped", detail: "\(host.displayName) integration was not applied"))
                }
            } catch {
                hadFailure = true
                outcomes.append(SetupActionResult(id: host.id, status: "error", detail: "\(error)"))
            }
        }

        let report = SetupReport(
            status: hadFailure ? "error" : "ok",
            dryRun: dryRun,
            hosts: outcomes
        )
        if emitJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
        } else {
            for item in outcomes {
                print("[\(item.status)] \(item.id): \(item.detail)")
            }
        }
        if hadFailure {
            throw CLIError(message: "One or more host integrations failed during setup")
        }
    }

    /// Keeps `--json` stdout strictly parseable by routing nested installer status messages to stderr.
    private func withInstallerStdoutRedirectedToStderr<T>(enabled: Bool, body: () throws -> T) rethrows -> T {
        guard enabled else { return try body() }
        fflush(stdout)
        let savedStdout = dup(STDOUT_FILENO)
        guard savedStdout >= 0 else { return try body() }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        defer {
            fflush(stdout)
            dup2(savedStdout, STDOUT_FILENO)
            close(savedStdout)
        }
        return try body()
    }

    private func resolveHostBinary(named name: String, extraPaths: [String]) -> String? {
        let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        let candidates = pathDirs.map { "\($0)/\(name)" } + extraPaths
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func fileContains(_ path: String, substring: String) -> Bool {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return content.contains(substring)
    }
}
