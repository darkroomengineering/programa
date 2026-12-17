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
    let mcpRegistrations: [MCPHostHealthReport]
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

                Detect installed coding-agent CLIs (Claude Code, Codex CLI, Antigravity,
                Cursor, Windsurf, OpenCode, Gemini CLI) and Browsee, then idempotently
                install or repair their Programa hooks and MCP server registrations.

                Flags:
                  --yes       Apply changes without interactive confirmation prompts
                  --dry-run   Inspect detected CLIs and report what setup would change
                  --json      Print structured JSON results

                Examples:
                  programa setup --dry-run
                  programa setup --yes --json
                """,
                grammar: CLIArgumentGrammar(booleanOptions: ["yes", "dry-run", "json"]),
                execute: nil
            ),
        ]
    }

    /// Probes every supported host CLI on disk without mutating files or launching UI.
    func detectHostCLIIntegrations() -> [HostCLIIntegrationStatus] {
        let hostEnv = liveMCPHostEnvironment()
        let claudeDir = MCPHostRegistry.claudeConfigDir(env: hostEnv)
        let codexDir = MCPHostRegistry.codexHomeDir(env: hostEnv)
        let openCodeDir = MCPHostRegistry.openCodeConfigDir(env: hostEnv)
        let cliPath = resolvedExecutableURL()?.path
        var results: [HostCLIIntegrationStatus] = []

        // 1. Claude Code
        let claudeDetection = MCPHostRegistry.detectHost(.claude, env: hostEnv)
        let claudeSettings = (claudeDir as NSString).appendingPathComponent("settings.json")
        let claudeInstalled = fileContains(claudeSettings, substring: "programa")
        results.append(HostCLIIntegrationStatus(
            id: "host.claude",
            displayName: "Claude Code",
            executablePath: claudeDetection.executablePath,
            detected: claudeDetection.detected,
            installed: claudeInstalled,
            detail: claudeInstalled
                ? "Programa hooks configured in \(claudeSettings)"
                : (claudeDetection.detected ? "Claude Code detected but Programa hooks are not installed" : "Claude Code not detected"),
            fix: claudeInstalled ? "" : "Run: programa setup --yes"
        ))

        // 2. Codex (requires both hooks.json and config.toml trust entries)
        let codexDetection = MCPHostRegistry.detectHost(.codex, env: hostEnv)
        let codexHooks = (codexDir as NSString).appendingPathComponent("hooks.json")
        let codexConfig = (codexDir as NSString).appendingPathComponent("config.toml")
        let codexInstalled = fileContains(codexHooks, substring: "programa")
            && fileContains(codexConfig, substring: "hooks.json")
        results.append(HostCLIIntegrationStatus(
            id: "host.codex",
            displayName: "Codex",
            executablePath: codexDetection.executablePath,
            detected: codexDetection.detected,
            installed: codexInstalled,
            detail: codexInstalled
                ? "Programa hooks and trust entries configured in \(codexDir)"
                : (codexDetection.detected ? "Codex detected but Programa hooks or trust entries are incomplete" : "Codex not detected"),
            fix: codexInstalled ? "" : "Run: programa setup --yes"
        ))

        // 3. OpenCode
        let openCodeDetection = MCPHostRegistry.detectHost(.opencode, env: hostEnv)
        let openCodePlugin = ((openCodeDir as NSString).appendingPathComponent("plugins") as NSString)
            .appendingPathComponent("programa.js")
        let openCodeLegacy = ((openCodeDir as NSString).appendingPathComponent("plugin") as NSString)
            .appendingPathComponent("programa.js")
        let openCodeInstalled = hostEnv.fileExists(openCodePlugin)
            || hostEnv.fileExists(openCodeLegacy)
        results.append(HostCLIIntegrationStatus(
            id: "host.opencode",
            displayName: "OpenCode",
            executablePath: openCodeDetection.executablePath,
            detected: openCodeDetection.detected,
            installed: openCodeInstalled,
            detail: openCodeInstalled
                ? "Programa OpenCode plugin installed"
                : (openCodeDetection.detected ? "OpenCode detected but Programa plugin is not installed" : "OpenCode not detected"),
            fix: openCodeInstalled ? "" : "Run: programa setup --yes"
        ))

        // 4. Browsee (detects ~/Applications/browsee.app, /Applications/{b,B}rowsee.app, browsee-mcp, runtime.json)
        let browsee = MCPHostRegistry.detectBrowsee(programaCLIPath: cliPath, env: hostEnv)
        let mcpHealth = evaluateMCPHostRegistrations()
        let detectedMCPHosts = mcpHealth.filter(\.detected)
        let browseeInstalled = browsee.detected
            && !detectedMCPHosts.isEmpty
            && detectedMCPHosts.allSatisfy { $0.browseeMcp.status == "registered" }
        let browseeLocation = browsee.appPath ?? browsee.helperPath ?? browsee.runtimeConfigPath
        results.append(HostCLIIntegrationStatus(
            id: "host.browsee",
            displayName: "Browsee",
            executablePath: browsee.helperPath,
            detected: browsee.detected,
            installed: browseeInstalled,
            detail: browseeInstalled
                ? "Browsee MCP registered across all detected coding CLIs"
                : (browsee.detected
                    ? "Browsee detected (\(browseeLocation ?? "installed")) but MCP registration is incomplete"
                    : "Browsee not detected"),
            fix: browseeInstalled ? "" : "Run: programa setup --yes"
        ))

        return results
    }

    func runSetup(commandArgs: [String]) throws {
        let dryRun = hasFlag(commandArgs, name: "--dry-run")
        let emitJSON = hasFlag(commandArgs, name: "--json")
        let statuses = detectHostCLIIntegrations()
        var outcomes: [SetupActionResult] = []
        var hadFailure = false

        // 1. Run existing hook/plugin installers for detected Claude, Codex, and OpenCode.
        for host in statuses where host.id != "host.browsee" {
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

        // 2. Idempotently auto-register programa-mcp (and browsee when present) across all 7 detected CLIs.
        let mcpResult = applyMCPHostRegistrations(dryRun: dryRun)
        for item in mcpResult.outcomes {
            if item.status == "error" {
                hadFailure = true
            }
            outcomes.append(SetupActionResult(
                id: "mcp.\(item.host.rawValue)",
                status: item.status,
                detail: item.detail
            ))
        }

        // 3. Summarize Browsee MCP registration status alongside host actions.
        let browseeUpdatedHosts = mcpResult.outcomes.filter { $0.updatedServers.contains(MCPHostRegistry.browseeServerName) }
        let detectedReports = mcpResult.reports.filter(\.detected)
        if !mcpResult.browsee.detected {
            outcomes.append(SetupActionResult(id: "host.browsee", status: "skipped", detail: "Browsee not detected"))
        } else if !browseeUpdatedHosts.isEmpty {
            let names = browseeUpdatedHosts.map(\.host.displayName).joined(separator: ", ")
            outcomes.append(SetupActionResult(
                id: "host.browsee",
                status: dryRun ? "pending" : "installed",
                detail: dryRun
                    ? "Would register Browsee MCP for \(names)"
                    : "Registered Browsee MCP for \(names)"
            ))
        } else if !detectedReports.isEmpty && detectedReports.allSatisfy({ $0.browseeMcp.status == "registered" }) {
            outcomes.append(SetupActionResult(id: "host.browsee", status: "ok", detail: "Already installed"))
        } else if detectedReports.isEmpty {
            outcomes.append(SetupActionResult(id: "host.browsee", status: "skipped", detail: "Browsee detected, but no coding CLIs detected"))
        } else {
            outcomes.append(SetupActionResult(id: "host.browsee", status: "skipped", detail: "Browsee MCP registration was not applied to all detected CLIs"))
        }

        let report = SetupReport(
            status: hadFailure ? "error" : "ok",
            dryRun: dryRun,
            hosts: outcomes,
            mcpRegistrations: mcpResult.reports
        )
        if emitJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
        } else {
            for item in outcomes {
                print("[\(item.status)] \(item.id): \(item.detail)")
            }
            let detectedMCP = mcpResult.reports.filter(\.detected)
            if !detectedMCP.isEmpty {
                print("")
                print("MCP Registrations:")
                for host in detectedMCP {
                    print("  [\(host.status)] \(host.displayName): programa-mcp=\(host.programaMcp.status), browsee-mcp=\(host.browseeMcp.status) (\(host.configPath))")
                }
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

    private func fileContains(_ path: String, substring: String) -> Bool {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return content.contains(substring)
    }
}
