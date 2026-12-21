import Foundation

/// Supported coding-agent CLIs that Programa can inspect and register MCP servers into.
enum MCPHostKind: String, CaseIterable, Codable, Sendable {
    case claude
    case codex
    case antigravity
    case cursor
    case windsurf
    case opencode
    case gemini

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex CLI"
        case .antigravity: return "Antigravity"
        case .cursor: return "Cursor"
        case .windsurf: return "Windsurf"
        case .opencode: return "OpenCode"
        case .gemini: return "Gemini CLI"
        }
    }

    var configFormat: MCPHostConfigFormat {
        self == .codex ? .toml : .json
    }

    /// Sensitive config files (which may hold auth tokens or env vars) default to 0600 on creation.
    var prefersRestrictedFileMode: Bool {
        switch self {
        case .claude, .codex, .gemini:
            return true
        case .antigravity, .cursor, .windsurf, .opencode:
            return false
        }
    }
}

enum MCPHostConfigFormat: String, Codable, Sendable {
    case json
    case toml
}

/// Canonical stdio MCP server registration target.
struct MCPServerSpec: Equatable, Codable, Sendable {
    let name: String
    let command: String
    let args: [String]
}

/// Detection result for Browsee / `browsee-mcp` presence and its resolved MCP server command.
struct MCPBrowseeSpec: Equatable, Codable, Sendable {
    let detected: Bool
    let appPath: String?
    let helperPath: String?
    let runtimeConfigPath: String?
    let serverSpec: MCPServerSpec?
}

/// Detection result for one coding-agent CLI host.
struct MCPHostDetection: Equatable, Codable, Sendable {
    let host: MCPHostKind
    let detected: Bool
    let executablePath: String?
    let configPath: String
    let siblingJSONCPath: String?
}

/// Health of a single MCP server registration (`programa` or `browsee`) inside a host config.
struct MCPServerHealth: Equatable, Codable, Sendable {
    /// One of `"registered"`, `"missing"`, `"drifted"`, `"skipped"`, `"unparseable"`.
    let status: String
    let detail: String
    let configuredCommand: String?
}

/// Aggregate MCP registration health report for one coding-agent CLI, shared by `setup` and `doctor`.
struct MCPHostHealthReport: Equatable, Codable, Sendable {
    let id: String
    let displayName: String
    let detected: Bool
    let configPath: String
    /// One of `"ok"`, `"degraded"`, `"error"`.
    let status: String
    let programaMcp: MCPServerHealth
    let browseeMcp: MCPServerHealth
    let fix: String
}

/// Pure mutation plan produced by JSON and Codex TOML planners.
enum MCPConfigMutationPlan: Equatable, Sendable {
    case alreadyCurrent
    case update(newContent: String, updatedServers: [String], skippedServers: [String])
    case unparseable(reason: String)
}

/// Injectable environment and filesystem probes so detection, planning, and health evaluation
/// run hermetically in unit tests without touching the real `$HOME` or `/Applications`.
struct MCPHostEnvironment: Sendable {
    let homeDirectory: String
    let environment: [String: String]
    let fileExists: @Sendable (String) -> Bool
    let isExecutable: @Sendable (String) -> Bool
    let readFile: @Sendable (String) -> String?

    init(
        homeDirectory: String,
        environment: [String: String] = [:],
        fileExists: @escaping @Sendable (String) -> Bool,
        isExecutable: @escaping @Sendable (String) -> Bool,
        readFile: @escaping @Sendable (String) -> String?
    ) {
        self.homeDirectory = homeDirectory
        self.environment = environment
        self.fileExists = fileExists
        self.isExecutable = isExecutable
        self.readFile = readFile
    }

    /// Live environment backed by `ProcessInfo` and `FileManager.default`, honoring `$HOME`.
    static func live(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> MCPHostEnvironment {
        let envHome = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = (envHome?.isEmpty == false ? envHome! : NSHomeDirectory())
        return MCPHostEnvironment(
            homeDirectory: home,
            environment: environment,
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
            readFile: { try? String(contentsOfFile: $0, encoding: .utf8) }
        )
    }

    func expandTilde(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        if path == "~" { return homeDirectory }
        return (homeDirectory as NSString).appendingPathComponent(String(path.dropFirst(2)))
    }

    func envValue(_ key: String) -> String? {
        guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    func findExecutable(named names: [String], extraPaths: [String]) -> String? {
        let pathDirs = (environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        for name in names {
            for dir in pathDirs {
                let candidate = (dir as NSString).appendingPathComponent(name)
                if isExecutable(candidate) { return candidate }
            }
        }
        for path in extraPaths {
            if isExecutable(path) { return path }
        }
        return nil
    }

    func findExecutable(named name: String, extraPaths: [String] = []) -> String? {
        findExecutable(named: [name], extraPaths: extraPaths)
    }

    func commandExists(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("/") || trimmed.hasPrefix("~") {
            return isExecutable(expandTilde(trimmed))
        }
        return findExecutable(named: trimmed) != nil
    }
}

/// Foundation-only multi-CLI detector, idempotent config planner, and registration health evaluator.
enum MCPHostRegistry {
    static let programaServerName = "programa"
    static let programaBinaryName = "programa-mcp"
    static let browseeServerName = "browsee"
    static let browseeBinaryName = "browsee-mcp"
    static let browseeSharedSession = "programa"

    // MARK: - Path & Host Detection

    static func openCodeConfigDir(env: MCPHostEnvironment) -> String {
        if let override = env.envValue("OPENCODE_CONFIG_DIR") {
            return env.expandTilde(override)
        }
        if let xdg = env.envValue("XDG_CONFIG_HOME") {
            return (env.expandTilde(xdg) as NSString).appendingPathComponent("opencode")
        }
        return (env.homeDirectory as NSString).appendingPathComponent(".config/opencode")
    }

    static func codexHomeDir(env: MCPHostEnvironment) -> String {
        if let override = env.envValue("CODEX_HOME") {
            return env.expandTilde(override)
        }
        return (env.homeDirectory as NSString).appendingPathComponent(".codex")
    }

    static func claudeConfigDir(env: MCPHostEnvironment) -> String {
        if let override = env.envValue("CLAUDE_CONFIG_DIR") {
            return env.expandTilde(override)
        }
        return (env.homeDirectory as NSString).appendingPathComponent(".claude")
    }

    static func configPath(for host: MCPHostKind, env: MCPHostEnvironment) -> String {
        let home = env.homeDirectory as NSString
        switch host {
        case .claude:
            if let override = env.envValue("CLAUDE_CONFIG_DIR") {
                return (env.expandTilde(override) as NSString).appendingPathComponent(".claude.json")
            }
            return home.appendingPathComponent(".claude.json")
        case .codex:
            return (codexHomeDir(env: env) as NSString).appendingPathComponent("config.toml")
        case .antigravity:
            if let override = env.envValue("ANTIGRAVITY_MCP_CONFIG") {
                return env.expandTilde(override)
            }
            // Antigravity's global MCP config, the file `agy mcp add` writes.
            return home.appendingPathComponent(".gemini/config/mcp_config.json")
        case .cursor:
            return home.appendingPathComponent(".cursor/mcp.json")
        case .windsurf:
            return home.appendingPathComponent(".codeium/windsurf/mcp_config.json")
        case .opencode:
            return (openCodeConfigDir(env: env) as NSString).appendingPathComponent("opencode.json")
        case .gemini:
            return home.appendingPathComponent(".gemini/settings.json")
        }
    }

    static func detectHost(_ host: MCPHostKind, env: MCPHostEnvironment) -> MCPHostDetection {
        let home = env.homeDirectory
        let path = configPath(for: host, env: env)

        switch host {
        case .claude:
            let executable = env.findExecutable(named: ["claude"], extraPaths: [
                "\(home)/.local/bin/claude",
                "\(home)/.bun/bin/claude",
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
            ])
            let claudeDir = claudeConfigDir(env: env)
            let detected = executable != nil
                || env.fileExists(claudeDir)
                || env.fileExists(path)
            return MCPHostDetection(
                host: host,
                detected: detected,
                executablePath: executable,
                configPath: path,
                siblingJSONCPath: nil
            )

        case .codex:
            let executable = env.findExecutable(named: ["codex"], extraPaths: [
                "\(home)/.local/bin/codex",
                "\(home)/.bun/bin/codex",
                "/opt/homebrew/bin/codex",
                "/usr/local/bin/codex",
                "/Applications/Codex.app/Contents/Resources/codex",
            ])
            let codexDir = codexHomeDir(env: env)
            let detected = executable != nil || env.fileExists(codexDir)
            return MCPHostDetection(
                host: host,
                detected: detected,
                executablePath: executable,
                configPath: path,
                siblingJSONCPath: nil
            )

        case .antigravity:
            let executable = env.findExecutable(named: ["agy", "antigravity"], extraPaths: [
                "\(home)/.local/bin/agy",
                "\(home)/.local/bin/antigravity",
                "/opt/homebrew/bin/agy",
                "/usr/local/bin/agy",
            ])
            let detected = executable != nil
                || env.fileExists("/Applications/Antigravity.app")
                || env.fileExists("\(home)/.gemini/antigravity")
                || env.fileExists(path)
            return MCPHostDetection(
                host: host,
                detected: detected,
                executablePath: executable,
                configPath: path,
                siblingJSONCPath: nil
            )

        case .cursor:
            let executable = env.findExecutable(named: ["cursor", "cursor-agent"], extraPaths: [
                "\(home)/.local/bin/cursor",
                "\(home)/.local/bin/cursor-agent",
                "/opt/homebrew/bin/cursor",
                "/usr/local/bin/cursor",
            ])
            let detected = executable != nil
                || env.fileExists("/Applications/Cursor.app")
                || env.fileExists("\(home)/.cursor")
            return MCPHostDetection(
                host: host,
                detected: detected,
                executablePath: executable,
                configPath: path,
                siblingJSONCPath: nil
            )

        case .windsurf:
            let executable = env.findExecutable(named: ["windsurf"], extraPaths: [
                "\(home)/.local/bin/windsurf",
                "/opt/homebrew/bin/windsurf",
                "/usr/local/bin/windsurf",
            ])
            let detected = executable != nil
                || env.fileExists("/Applications/Windsurf.app")
                || env.fileExists("\(home)/.codeium/windsurf")
            return MCPHostDetection(
                host: host,
                detected: detected,
                executablePath: executable,
                configPath: path,
                siblingJSONCPath: nil
            )

        case .opencode:
            let executable = env.findExecutable(named: ["opencode"], extraPaths: [
                "\(home)/.local/bin/opencode",
                "\(home)/.bun/bin/opencode",
                "/opt/homebrew/bin/opencode",
                "/usr/local/bin/opencode",
            ])
            let configDir = openCodeConfigDir(env: env)
            let jsoncPath = (configDir as NSString).appendingPathComponent("opencode.jsonc")
            let detected = executable != nil || env.fileExists(configDir)
            return MCPHostDetection(
                host: host,
                detected: detected,
                executablePath: executable,
                configPath: path,
                siblingJSONCPath: env.fileExists(jsoncPath) ? jsoncPath : nil
            )

        case .gemini:
            let executable = env.findExecutable(named: ["gemini"], extraPaths: [
                "\(home)/.local/bin/gemini",
                "\(home)/.bun/bin/gemini",
                "/opt/homebrew/bin/gemini",
                "/usr/local/bin/gemini",
            ])
            let detected = executable != nil || env.fileExists(path)
            return MCPHostDetection(
                host: host,
                detected: detected,
                executablePath: executable,
                configPath: path,
                siblingJSONCPath: nil
            )
        }
    }

    // MARK: - Browsee Detection

    static func detectBrowsee(
        programaCLIPath: String?,
        env: MCPHostEnvironment
    ) -> MCPBrowseeSpec {
        let home = env.homeDirectory
        let appCandidates = [
            "\(home)/Applications/browsee.app",
            "\(home)/Applications/Browsee.app",
            "/Applications/browsee.app",
            "/Applications/Browsee.app",
        ]

        var matchedApp: String?
        var bundledHelper: String?
        for app in appCandidates {
            for subdir in ["Helpers", "MacOS"] {
                let helper = (app as NSString).appendingPathComponent("Contents/\(subdir)/\(browseeBinaryName)")
                if env.isExecutable(helper) {
                    matchedApp = app
                    bundledHelper = helper
                    break
                }
            }
            if matchedApp != nil { break }
        }

        let standaloneHelper = env.findExecutable(named: [browseeBinaryName], extraPaths: [
            "/opt/homebrew/bin/\(browseeBinaryName)",
            "/usr/local/bin/\(browseeBinaryName)",
            "\(home)/.local/bin/\(browseeBinaryName)",
        ])

        var runtimeCandidates: [String] = []
        if let xdg = env.envValue("XDG_CONFIG_HOME") {
            runtimeCandidates.append((env.expandTilde(xdg) as NSString).appendingPathComponent("browsee/runtime.json"))
        }
        let defaultRuntime = (home as NSString).appendingPathComponent(".config/browsee/runtime.json")
        if !runtimeCandidates.contains(defaultRuntime) {
            runtimeCandidates.append(defaultRuntime)
        }
        let runtimeConfig = runtimeCandidates.first { env.fileExists($0) }

        let detected = matchedApp != nil || standaloneHelper != nil || runtimeConfig != nil
        let spec: MCPServerSpec?
        if matchedApp != nil, let cli = programaCLIPath, !cli.isEmpty {
            spec = MCPServerSpec(
                name: browseeServerName,
                command: cli,
                args: ["browsee", "mcp", "--session", browseeSharedSession]
            )
        } else if let helper = bundledHelper ?? standaloneHelper {
            spec = MCPServerSpec(
                name: browseeServerName,
                command: helper,
                args: ["--session", browseeSharedSession]
            )
        } else if runtimeConfig != nil, let cli = programaCLIPath, !cli.isEmpty {
            spec = MCPServerSpec(
                name: browseeServerName,
                command: cli,
                args: ["browsee", "mcp", "--session", browseeSharedSession]
            )
        } else {
            spec = nil
        }

        return MCPBrowseeSpec(
            detected: detected,
            appPath: matchedApp,
            helperPath: bundledHelper ?? standaloneHelper,
            runtimeConfigPath: runtimeConfig,
            serverSpec: spec
        )
    }

    static func desiredServers(
        programaMCPBinary: String?,
        programaCLIPath: String?,
        env: MCPHostEnvironment
    ) -> (servers: [MCPServerSpec], browsee: MCPBrowseeSpec) {
        let browsee = detectBrowsee(programaCLIPath: programaCLIPath, env: env)
        var specs: [MCPServerSpec] = []
        if let programaMCPBinary, !programaMCPBinary.isEmpty {
            specs.append(MCPServerSpec(name: programaServerName, command: programaMCPBinary, args: []))
        }
        if let browseeServer = browsee.serverSpec {
            specs.append(browseeServer)
        }
        return (specs, browsee)
    }

    // MARK: - Ownership Heuristics

    static func isOwnedServerEntry(name: String, command: String?, args: [String]) -> Bool {
        guard let raw = command else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let binary = (trimmed as NSString).lastPathComponent
        switch name {
        case programaServerName:
            return binary == programaBinaryName
        case browseeServerName:
            if binary == browseeBinaryName { return true }
            if binary == "programa", args.first == "browsee" { return true }
            return false
        default:
            return false
        }
    }

    private static func isBareCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.contains("/") && !trimmed.hasPrefix("~")
    }

    private static func isValidBareOwnedEntry(
        name: String,
        entry: ParsedServerEntry,
        spec: MCPServerSpec,
        commandExists: (String) -> Bool
    ) -> Bool {
        guard entry.isStdio,
              entry.isEnabled,
              let command = entry.command,
              isBareCommand(command),
              entry.args == spec.args,
              isOwnedServerEntry(name: name, command: command, args: entry.args),
              commandExists(command) else {
            return false
        }
        return true
    }

    // MARK: - Idempotent JSON Planner

    static func planJSONRegistration(
        host: MCPHostKind,
        existingContent: String?,
        existingJSONCPath: String? = nil,
        desiredServers: [MCPServerSpec],
        commandExists: (String) -> Bool = { _ in true }
    ) -> MCPConfigMutationPlan {
        precondition(host.configFormat == .json, "planJSONRegistration requires a JSON host")

        if host == .opencode, existingContent == nil, let existingJSONCPath {
            return .unparseable(reason: "\(existingJSONCPath) is JSONC; Programa does not rewrite JSONC configs")
        }
        if desiredServers.isEmpty {
            return .alreadyCurrent
        }

        var root: [String: Any] = [:]
        if let existingContent {
            let trimmed = existingContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard let data = existingContent.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                    return .unparseable(reason: "Config is not valid strict JSON (or contains JSONC comments)")
                }
                root = parsed
            }
        }

        let serversKey = (host == .opencode) ? "mcp" : "mcpServers"
        if let rawServers = root[serversKey], !(rawServers is [String: Any]) {
            return .unparseable(reason: "\"\(serversKey)\" must be a JSON object")
        }
        var servers = root[serversKey] as? [String: Any] ?? [:]

        var updated: [String] = []
        var skipped: [String] = []

        for spec in desiredServers {
            if let existingRaw = servers[spec.name] {
                guard let existingEntry = existingRaw as? [String: Any] else {
                    skipped.append(spec.name)
                    continue
                }
                if jsonEntryMatches(host: host, entry: existingEntry, spec: spec) {
                    continue
                }
                let parsed = parseJSONServerEntry(host: host, entry: existingEntry)
                if isValidBareOwnedEntry(
                    name: spec.name,
                    entry: parsed,
                    spec: spec,
                    commandExists: commandExists
                ) {
                    continue
                }
                let owned = isOwnedServerEntry(name: spec.name, command: parsed.command, args: parsed.args)
                if owned {
                    servers[spec.name] = renderJSONEntry(host: host, spec: spec)
                    updated.append(spec.name)
                } else {
                    skipped.append(spec.name)
                }
            } else {
                servers[spec.name] = renderJSONEntry(host: host, spec: spec)
                updated.append(spec.name)
            }
        }

        if updated.isEmpty {
            return .alreadyCurrent
        }

        root[serversKey] = servers
        guard JSONSerialization.isValidJSONObject(root),
              let encoded = try? JSONSerialization.data(
                  withJSONObject: root,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let rendered = String(data: encoded, encoding: .utf8) else {
            return .unparseable(reason: "Failed to serialize updated JSON config")
        }
        return .update(newContent: rendered + "\n", updatedServers: updated, skippedServers: skipped)
    }

    private static func renderJSONEntry(host: MCPHostKind, spec: MCPServerSpec) -> [String: Any] {
        switch host {
        case .claude:
            return [
                "type": "stdio",
                "command": spec.command,
                "args": spec.args,
            ]
        case .opencode:
            return [
                "type": "local",
                "command": [spec.command] + spec.args,
                "enabled": true,
            ]
        case .antigravity, .cursor, .windsurf, .gemini:
            return [
                "command": spec.command,
                "args": spec.args,
            ]
        case .codex:
            return [:]
        }
    }

    private static func jsonEntryMatches(host: MCPHostKind, entry: [String: Any], spec: MCPServerSpec) -> Bool {
        switch host {
        case .claude:
            guard (entry["type"] as? String) == "stdio",
                  (entry["command"] as? String) == spec.command else {
                return false
            }
            let args = entry["args"] as? [String] ?? []
            return args == spec.args
        case .opencode:
            guard (entry["type"] as? String) == "local",
                  (entry["command"] as? [String]) == ([spec.command] + spec.args) else {
                return false
            }
            return entry["enabled"] == nil || (entry["enabled"] as? Bool) == true
        case .antigravity, .cursor, .windsurf, .gemini:
            guard (entry["command"] as? String) == spec.command else { return false }
            let args = entry["args"] as? [String] ?? []
            return args == spec.args
        case .codex:
            return false
        }
    }

    private struct ParsedServerEntry: Equatable {
        let command: String?
        let args: [String]
        let isStdio: Bool
        let isEnabled: Bool
    }

    private static func parseJSONServerEntry(host: MCPHostKind, entry: [String: Any]) -> ParsedServerEntry {
        switch host {
        case .opencode:
            let type = entry["type"] as? String
            let isLocal = type == "local"
            let enabled = (entry["enabled"] as? Bool) ?? true
            if let cmdList = entry["command"] as? [String], let first = cmdList.first {
                return ParsedServerEntry(
                    command: first,
                    args: Array(cmdList.dropFirst()),
                    isStdio: isLocal,
                    isEnabled: enabled
                )
            }
            return ParsedServerEntry(command: nil, args: [], isStdio: isLocal, isEnabled: enabled)

        case .claude, .antigravity, .cursor, .windsurf, .gemini:
            let type = entry["type"] as? String
            let isStdio = (type == nil || type == "stdio") && (entry["command"] as? String) != nil
            let command = entry["command"] as? String
            let args = entry["args"] as? [String] ?? []
            let enabled = (entry["enabled"] as? Bool) ?? !(entry["disabled"] as? Bool ?? false)
            return ParsedServerEntry(command: command, args: args, isStdio: isStdio, isEnabled: enabled)

        case .codex:
            return ParsedServerEntry(command: nil, args: [], isStdio: false, isEnabled: false)
        }
    }

    // MARK: - Idempotent Codex TOML Planner

    private enum TOMLStringMode {
        case none
        case basic
        case literal
        case multilineBasic
        case multilineLiteral
    }

    private struct TOMLLine {
        let raw: String
        let text: String
        let startsInString: Bool
    }

    private struct TOMLTableSection {
        let headerLineIndex: Int
        let endLineIndex: Int
        let segments: [String]
        let isArrayOfTables: Bool
    }

    private struct TOMLScanResult {
        let lines: [TOMLLine]
        let sections: [TOMLTableSection]
        let newline: String
    }

    private enum TOMLScanOutcome {
        case ok(TOMLScanResult)
        case unparseable(String)
    }

    static func tomlEscapeBasicString(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count + 2)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x5C: out += "\\\\"
            case 0x22: out += "\\\""
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x00...0x1F, 0x7F:
                out += String(format: "\\u%04X", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return "\"\(out)\""
    }

    static func renderCodexTOMLSection(_ spec: MCPServerSpec, newline: String = "\n") -> String {
        var lines: [String] = []
        let headerKey = isBareTOMLKey(spec.name) ? spec.name : tomlEscapeBasicString(spec.name)
        lines.append("[mcp_servers.\(headerKey)]")
        lines.append("command = \(tomlEscapeBasicString(spec.command))")
        if !spec.args.isEmpty {
            let renderedArgs = spec.args.map(tomlEscapeBasicString).joined(separator: ", ")
            lines.append("args = [\(renderedArgs)]")
        }
        return lines.joined(separator: newline) + newline
    }

    static func planCodexTOMLRegistration(
        existingContent: String?,
        desiredServers: [MCPServerSpec],
        commandExists: (String) -> Bool = { _ in true }
    ) -> MCPConfigMutationPlan {
        if desiredServers.isEmpty {
            return .alreadyCurrent
        }

        let source = existingContent ?? ""
        let scanOutcome = scanTOML(source)
        let scan: TOMLScanResult
        switch scanOutcome {
        case .ok(let result):
            scan = result
        case .unparseable(let reason):
            return .unparseable(reason: reason)
        }

        let newline = scan.newline
        var replacements: [(range: Range<Int>, text: String)] = []
        var sectionsToAppend: [MCPServerSpec] = []
        var updated: [String] = []
        var skipped: [String] = []

        for spec in desiredServers {
            let matchingTables = scan.sections.filter {
                !$0.isArrayOfTables && $0.segments == ["mcp_servers", spec.name]
            }
            if matchingTables.count > 1 {
                return .unparseable(reason: "Duplicate [mcp_servers.\(spec.name)] tables in config.toml")
            }

            if let section = matchingTables.first {
                let parsed = parseCodexTOMLSection(lines: scan.lines, section: section)
                if parsed.command == spec.command && parsed.args == spec.args && parsed.isEnabled {
                    continue
                }
                if isValidBareOwnedEntry(
                    name: spec.name,
                    entry: parsed,
                    spec: spec,
                    commandExists: commandExists
                ) {
                    continue
                }
                let owned = isOwnedServerEntry(name: spec.name, command: parsed.command, args: parsed.args)
                if owned {
                    // Replace only lines belonging to [mcp_servers.<name>], preserving trailing blank
                    // separator lines before the next [table] header byte-for-byte.
                    var contentEnd = section.endLineIndex
                    while contentEnd > section.headerLineIndex + 1 {
                        let prev = scan.lines[contentEnd - 1]
                        if !prev.startsInString && prev.text.trimmingCharacters(in: .whitespaces).isEmpty {
                            contentEnd -= 1
                        } else {
                            break
                        }
                    }
                    let rendered = renderCodexTOMLSection(spec, newline: newline)
                    replacements.append((range: section.headerLineIndex..<contentEnd, text: rendered))
                    updated.append(spec.name)
                } else {
                    skipped.append(spec.name)
                }
                continue
            }

            // Check if defined via inline table under `[mcp_servers]` or dotted key at root.
            if let inlineHit = findInlineCodexMCPServer(name: spec.name, scan: scan) {
                if inlineHit.entry.command == spec.command
                    && inlineHit.entry.args == spec.args
                    && inlineHit.entry.isEnabled {
                    continue
                }
                if isValidBareOwnedEntry(
                    name: spec.name,
                    entry: inlineHit.entry,
                    spec: spec,
                    commandExists: commandExists
                ) {
                    continue
                }
                skipped.append(spec.name)
                continue
            }

            sectionsToAppend.append(spec)
            updated.append(spec.name)
        }

        if updated.isEmpty {
            return .alreadyCurrent
        }

        // Apply surgical in-place replacements without touching any other line's bytes.
        var rendered = ""
        if replacements.isEmpty {
            rendered = source
        } else {
            let sortedReplacements = replacements.sorted { $0.range.lowerBound < $1.range.lowerBound }
            var cursor = 0
            for replacement in sortedReplacements {
                while cursor < replacement.range.lowerBound {
                    rendered += scan.lines[cursor].raw
                    cursor += 1
                }
                rendered += replacement.text
                cursor = replacement.range.upperBound
            }
            while cursor < scan.lines.count {
                rendered += scan.lines[cursor].raw
                cursor += 1
            }
        }

        // Append missing [mcp_servers.<name>] sections at EOF after a clean blank line.
        if !sectionsToAppend.isEmpty {
            if !rendered.isEmpty {
                if !rendered.hasSuffix("\n") {
                    rendered += newline
                }
                if !rendered.hasSuffix("\n\n") && !rendered.hasSuffix("\r\n\r\n") {
                    rendered += newline
                }
            }
            for (index, spec) in sectionsToAppend.enumerated() {
                if index > 0 {
                    rendered += newline
                }
                rendered += renderCodexTOMLSection(spec, newline: newline)
            }
        }

        return .update(newContent: rendered, updatedServers: updated, skippedServers: skipped)
    }

    private static func scanTOML(_ source: String) -> TOMLScanOutcome {
        let newline = detectNewline(in: source)
        var lines: [TOMLLine] = []
        var mode: TOMLStringMode = .none
        let scalars = source.unicodeScalars
        var cursor = scalars.startIndex

        while cursor < scalars.endIndex {
            let newlineIdx = scalars[cursor...].firstIndex(of: "\n")
            let lineEnd = newlineIdx.map { scalars.index(after: $0) } ?? scalars.endIndex
            var contentEnd = newlineIdx ?? scalars.endIndex
            if contentEnd > cursor, scalars[scalars.index(before: contentEnd)] == "\r" {
                contentEnd = scalars.index(before: contentEnd)
            }
            let startsInString = (mode != .none)
            let raw = String(scalars[cursor..<lineEnd])
            let text = String(scalars[cursor..<contentEnd])
            lines.append(TOMLLine(raw: raw, text: text, startsInString: startsInString))
            mode = advanceTOMLStringMode(in: text, from: mode)
            if mode == .basic || mode == .literal {
                return .unparseable("Unterminated single-line TOML string")
            }
            cursor = lineEnd
        }

        if mode != .none {
            return .unparseable("Unterminated multiline TOML string")
        }

        var headerPositions: [(index: Int, segments: [String], isArrayOfTables: Bool)] = []
        for (index, line) in lines.enumerated() where !line.startsInString {
            let stripped = stripTOMLComment(line.text).trimmingCharacters(in: .whitespaces)
            guard stripped.hasPrefix("[") else { continue }
            guard let parsedHeader = parseTOMLTableHeader(stripped) else {
                return .unparseable("Malformed TOML table header on line \(index + 1)")
            }
            headerPositions.append((index, parsedHeader.segments, parsedHeader.isArrayOfTables))
        }

        var sections: [TOMLTableSection] = []
        for i in headerPositions.indices {
            let header = headerPositions[i]
            let endIndex = (i + 1 < headerPositions.count) ? headerPositions[i + 1].index : lines.count
            sections.append(TOMLTableSection(
                headerLineIndex: header.index,
                endLineIndex: endIndex,
                segments: header.segments,
                isArrayOfTables: header.isArrayOfTables
            ))
        }

        return .ok(TOMLScanResult(lines: lines, sections: sections, newline: newline))
    }

    private static func detectNewline(in source: String) -> String {
        let scalars = source.unicodeScalars
        guard let nl = scalars.firstIndex(of: "\n") else { return "\n" }
        return nl > scalars.startIndex && scalars[scalars.index(before: nl)] == "\r" ? "\r\n" : "\n"
    }

    private static func advanceTOMLStringMode(in line: String, from initial: TOMLStringMode) -> TOMLStringMode {
        var mode = initial
        var cursor = line.startIndex
        while cursor < line.endIndex {
            let suffix = line[cursor...]
            switch mode {
            case .none:
                if line[cursor] == "#" { return .none }
                if suffix.hasPrefix("\"\"\"") {
                    mode = .multilineBasic
                    cursor = line.index(cursor, offsetBy: 3)
                } else if suffix.hasPrefix("'''") {
                    mode = .multilineLiteral
                    cursor = line.index(cursor, offsetBy: 3)
                } else if line[cursor] == "\"" {
                    mode = .basic
                    cursor = line.index(after: cursor)
                } else if line[cursor] == "'" {
                    mode = .literal
                    cursor = line.index(after: cursor)
                } else {
                    cursor = line.index(after: cursor)
                }
            case .basic:
                if line[cursor] == "\\" {
                    cursor = line.index(after: cursor)
                    if cursor < line.endIndex { cursor = line.index(after: cursor) }
                } else {
                    if line[cursor] == "\"" { mode = .none }
                    cursor = line.index(after: cursor)
                }
            case .literal:
                if line[cursor] == "'" { mode = .none }
                cursor = line.index(after: cursor)
            case .multilineBasic:
                if suffix.hasPrefix("\"\"\"") {
                    let afterThree = line.index(cursor, offsetBy: 3)
                    if afterThree < line.endIndex && line[afterThree] == "\"" {
                        cursor = line.index(after: cursor)
                    } else {
                        mode = .none
                        cursor = afterThree
                    }
                } else if line[cursor] == "\\" {
                    cursor = line.index(after: cursor)
                    if cursor < line.endIndex { cursor = line.index(after: cursor) }
                } else {
                    cursor = line.index(after: cursor)
                }
            case .multilineLiteral:
                if suffix.hasPrefix("'''") {
                    let afterThree = line.index(cursor, offsetBy: 3)
                    if afterThree < line.endIndex && line[afterThree] == "'" {
                        cursor = line.index(after: cursor)
                    } else {
                        mode = .none
                        cursor = afterThree
                    }
                } else {
                    cursor = line.index(after: cursor)
                }
            }
        }
        return mode
    }

    private static func stripTOMLComment(_ line: String) -> String {
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var cursor = line.startIndex
        while cursor < line.endIndex {
            let ch = line[cursor]
            if inBasic {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inBasic = false
                }
            } else if inLiteral {
                if ch == "'" { inLiteral = false }
            } else {
                if ch == "#" {
                    return String(line[..<cursor])
                } else if ch == "\"" {
                    inBasic = true
                } else if ch == "'" {
                    inLiteral = true
                }
            }
            cursor = line.index(after: cursor)
        }
        return line
    }

    private static func parseTOMLTableHeader(_ trimmed: String) -> (segments: [String], isArrayOfTables: Bool)? {
        let isArray: Bool
        let inner: Substring
        if trimmed.hasPrefix("[[") {
            guard trimmed.hasSuffix("]]"), trimmed.count >= 4 else { return nil }
            isArray = true
            inner = trimmed.dropFirst(2).dropLast(2)
        } else if trimmed.hasPrefix("[") {
            guard trimmed.hasSuffix("]"), trimmed.count >= 2 else { return nil }
            isArray = false
            inner = trimmed.dropFirst().dropLast()
        } else {
            return nil
        }
        guard let segments = parseTOMLDottedKey(String(inner)), !segments.isEmpty else {
            return nil
        }
        return (segments, isArray)
    }

    private static func parseTOMLDottedKey(_ raw: String) -> [String]? {
        var segments: [String] = []
        var cursor = raw.startIndex
        let end = raw.endIndex

        func skipWhitespace() {
            while cursor < end && (raw[cursor] == " " || raw[cursor] == "\t") {
                cursor = raw.index(after: cursor)
            }
        }

        skipWhitespace()
        while cursor < end {
            if raw[cursor] == "\"" {
                guard let (decoded, next) = parseTOMLBasicString(in: raw, from: cursor) else { return nil }
                segments.append(decoded)
                cursor = next
            } else if raw[cursor] == "'" {
                guard let (decoded, next) = parseTOMLLiteralString(in: raw, from: cursor) else { return nil }
                segments.append(decoded)
                cursor = next
            } else {
                let start = cursor
                while cursor < end && isBareTOMLKeyChar(raw[cursor]) {
                    cursor = raw.index(after: cursor)
                }
                guard cursor > start else { return nil }
                segments.append(String(raw[start..<cursor]))
            }

            skipWhitespace()
            if cursor == end { break }
            guard raw[cursor] == "." else { return nil }
            cursor = raw.index(after: cursor)
            skipWhitespace()
            if cursor == end { return nil }
        }

        return segments
    }

    private static func isBareTOMLKey(_ key: String) -> Bool {
        !key.isEmpty && key.allSatisfy(isBareTOMLKeyChar)
    }

    private static func isBareTOMLKeyChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
    }

    private static func parseTOMLBasicString(in text: String, from start: String.Index) -> (String, String.Index)? {
        guard start < text.endIndex, text[start] == "\"" else { return nil }
        var cursor = text.index(after: start)
        var out = ""
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == "\"" {
                return (out, text.index(after: cursor))
            }
            if ch == "\\" {
                cursor = text.index(after: cursor)
                guard cursor < text.endIndex else { return nil }
                let esc = text[cursor]
                switch esc {
                case "\\": out.append("\\"); cursor = text.index(after: cursor)
                case "\"": out.append("\""); cursor = text.index(after: cursor)
                case "b": out.append("\u{0008}"); cursor = text.index(after: cursor)
                case "t": out.append("\t"); cursor = text.index(after: cursor)
                case "n": out.append("\n"); cursor = text.index(after: cursor)
                case "f": out.append("\u{000C}"); cursor = text.index(after: cursor)
                case "r": out.append("\r"); cursor = text.index(after: cursor)
                case "u", "U":
                    let digits = esc == "u" ? 4 : 8
                    let hexStart = text.index(after: cursor)
                    guard let hexEnd = text.index(hexStart, offsetBy: digits, limitedBy: text.endIndex),
                          let code = UInt32(text[hexStart..<hexEnd], radix: 16),
                          let scalar = UnicodeScalar(code) else {
                        return nil
                    }
                    out.unicodeScalars.append(scalar)
                    cursor = hexEnd
                default:
                    return nil
                }
            } else {
                out.append(ch)
                cursor = text.index(after: cursor)
            }
        }
        return nil
    }

    private static func parseTOMLLiteralString(in text: String, from start: String.Index) -> (String, String.Index)? {
        guard start < text.endIndex, text[start] == "'" else { return nil }
        let contentStart = text.index(after: start)
        guard let close = text[contentStart...].firstIndex(of: "'") else { return nil }
        return (String(text[contentStart..<close]), text.index(after: close))
    }

    private static func parseTOMLStringValue(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\"") {
            guard let (val, end) = parseTOMLBasicString(in: trimmed, from: trimmed.startIndex),
                  trimmed[end...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return val
        }
        if trimmed.hasPrefix("'") {
            guard let (val, end) = parseTOMLLiteralString(in: trimmed, from: trimmed.startIndex),
                  trimmed[end...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return val
        }
        return nil
    }

    private static func parseTOMLStringArray(_ rawValue: String) -> [String]? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return nil }
        let body = String(trimmed.dropFirst().dropLast())
        var result: [String] = []
        var cursor = body.startIndex
        let end = body.endIndex

        func skipTrivia() {
            while cursor < end {
                let ch = body[cursor]
                if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                    cursor = body.index(after: cursor)
                } else if ch == "#" {
                    while cursor < end && body[cursor] != "\n" {
                        cursor = body.index(after: cursor)
                    }
                } else {
                    break
                }
            }
        }

        skipTrivia()
        while cursor < end {
            if body[cursor] == "\"" {
                guard let (val, next) = parseTOMLBasicString(in: body, from: cursor) else { return nil }
                result.append(val)
                cursor = next
            } else if body[cursor] == "'" {
                guard let (val, next) = parseTOMLLiteralString(in: body, from: cursor) else { return nil }
                result.append(val)
                cursor = next
            } else {
                return nil
            }
            skipTrivia()
            if cursor == end { break }
            guard body[cursor] == "," else { return nil }
            cursor = body.index(after: cursor)
            skipTrivia()
        }
        return result
    }

    private static func splitTOMLKeyValue(_ strippedLine: String) -> (key: String, value: String)? {
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var cursor = strippedLine.startIndex
        while cursor < strippedLine.endIndex {
            let ch = strippedLine[cursor]
            if inBasic {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inBasic = false }
            } else if inLiteral {
                if ch == "'" { inLiteral = false }
            } else if ch == "\"" {
                inBasic = true
            } else if ch == "'" {
                inLiteral = true
            } else if ch == "=" {
                let key = strippedLine[..<cursor].trimmingCharacters(in: .whitespaces)
                let value = strippedLine[strippedLine.index(after: cursor)...].trimmingCharacters(in: .whitespaces)
                return (key, value)
            }
            cursor = strippedLine.index(after: cursor)
        }
        return nil
    }

    private static func hasClosedBrackets(_ text: String) -> Bool {
        var depth = 0
        var inBasic = false
        var inLiteral = false
        var escaped = false
        for ch in text {
            if inBasic {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inBasic = false }
            } else if inLiteral {
                if ch == "'" { inLiteral = false }
            } else {
                if ch == "\"" { inBasic = true }
                else if ch == "'" { inLiteral = true }
                else if ch == "[" { depth += 1 }
                else if ch == "]" { depth -= 1 }
            }
        }
        return depth <= 0
    }

    private static func parseCodexTOMLSection(
        lines: [TOMLLine],
        section: TOMLTableSection
    ) -> ParsedServerEntry {
        var command: String?
        var args: [String] = []
        var isEnabled = true
        var idx = section.headerLineIndex + 1

        while idx < section.endLineIndex {
            let line = lines[idx]
            idx += 1
            guard !line.startsInString else { continue }
            let stripped = stripTOMLComment(line.text).trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty else { continue }
            guard let (rawKey, rawValue) = splitTOMLKeyValue(stripped),
                  let keyParts = parseTOMLDottedKey(rawKey),
                  keyParts.count == 1 else {
                continue
            }
            let key = keyParts[0]
            switch key {
            case "command":
                command = parseTOMLStringValue(rawValue)
            case "args":
                var combined = rawValue
                while !hasClosedBrackets(combined), idx < section.endLineIndex {
                    let nextLine = lines[idx]
                    idx += 1
                    combined += "\n" + stripTOMLComment(nextLine.text)
                }
                if let parsedArgs = parseTOMLStringArray(combined) {
                    args = parsedArgs
                }
            case "enabled":
                if rawValue == "false" { isEnabled = false }
                else if rawValue == "true" { isEnabled = true }
            default:
                break
            }
        }

        return ParsedServerEntry(
            command: command,
            args: args,
            isStdio: command != nil,
            isEnabled: isEnabled
        )
    }

    private static func findInlineCodexMCPServer(
        name: String,
        scan: TOMLScanResult
    ) -> (lineIndex: Int, entry: ParsedServerEntry)? {
        for section in scan.sections where !section.isArrayOfTables && section.segments == ["mcp_servers"] {
            for idx in (section.headerLineIndex + 1)..<section.endLineIndex {
                let line = scan.lines[idx]
                guard !line.startsInString else { continue }
                let stripped = stripTOMLComment(line.text).trimmingCharacters(in: .whitespaces)
                guard let (rawKey, rawValue) = splitTOMLKeyValue(stripped),
                      let keyParts = parseTOMLDottedKey(rawKey),
                      keyParts.first == name else {
                    continue
                }
                if keyParts.count == 1, rawValue.hasPrefix("{"), rawValue.hasSuffix("}") {
                    let parsed = parseInlineTOMLTable(rawValue)
                    return (idx, parsed)
                }
                return (idx, ParsedServerEntry(command: nil, args: [], isStdio: false, isEnabled: true))
            }
        }

        // Check root-level dotted keys before the first [table] header.
        let rootEnd = scan.sections.first?.headerLineIndex ?? scan.lines.count
        var command: String?
        var args: [String] = []
        var enabled = true
        var firstHit: Int?
        for idx in 0..<rootEnd {
            let line = scan.lines[idx]
            guard !line.startsInString else { continue }
            let stripped = stripTOMLComment(line.text).trimmingCharacters(in: .whitespaces)
            guard let (rawKey, rawValue) = splitTOMLKeyValue(stripped),
                  let keyParts = parseTOMLDottedKey(rawKey),
                  keyParts.count >= 2,
                  keyParts[0] == "mcp_servers",
                  keyParts[1] == name else {
                continue
            }
            if firstHit == nil { firstHit = idx }
            if keyParts.count == 3 {
                switch keyParts[2] {
                case "command": command = parseTOMLStringValue(rawValue)
                case "args": args = parseTOMLStringArray(rawValue) ?? args
                case "enabled": enabled = (rawValue != "false")
                default: break
                }
            }
        }
        if let firstHit {
            return (firstHit, ParsedServerEntry(command: command, args: args, isStdio: command != nil, isEnabled: enabled))
        }
        return nil
    }

    private static func parseInlineTOMLTable(_ raw: String) -> ParsedServerEntry {
        let inner = String(raw.dropFirst().dropLast())
        var fields: [String] = []
        var current = ""
        var inBasic = false
        var inLiteral = false
        var escaped = false
        var bracketDepth = 0

        for ch in inner {
            if inBasic {
                current.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inBasic = false }
            } else if inLiteral {
                current.append(ch)
                if ch == "'" { inLiteral = false }
            } else {
                if ch == "\"" { inBasic = true; current.append(ch) }
                else if ch == "'" { inLiteral = true; current.append(ch) }
                else if ch == "[" { bracketDepth += 1; current.append(ch) }
                else if ch == "]" { bracketDepth -= 1; current.append(ch) }
                else if ch == "," && bracketDepth == 0 {
                    fields.append(current)
                    current = ""
                } else {
                    current.append(ch)
                }
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            fields.append(current)
        }

        var command: String?
        var args: [String] = []
        var enabled = true
        for field in fields {
            guard let (rawKey, rawValue) = splitTOMLKeyValue(field.trimmingCharacters(in: .whitespaces)),
                  let parts = parseTOMLDottedKey(rawKey), parts.count == 1 else {
                continue
            }
            switch parts[0] {
            case "command": command = parseTOMLStringValue(rawValue)
            case "args": args = parseTOMLStringArray(rawValue) ?? []
            case "enabled": enabled = (rawValue != "false")
            default: break
            }
        }
        return ParsedServerEntry(command: command, args: args, isStdio: command != nil, isEnabled: enabled)
    }

    // MARK: - Health Evaluator

    static func evaluateAllHosts(
        programaMCPBinary: String?,
        programaCLIPath: String?,
        env: MCPHostEnvironment
    ) -> [MCPHostHealthReport] {
        MCPHostKind.allCases.map { host in
            evaluateHostHealth(
                host: host,
                programaMCPBinary: programaMCPBinary,
                programaCLIPath: programaCLIPath,
                env: env
            )
        }
    }

    static func evaluateHostHealth(
        host: MCPHostKind,
        programaMCPBinary: String?,
        programaCLIPath: String?,
        env: MCPHostEnvironment,
        commandExists: ((String) -> Bool)? = nil
    ) -> MCPHostHealthReport {
        let resolveCommandExists = commandExists ?? env.commandExists
        let detection = detectHost(host, env: env)
        let browsee = detectBrowsee(programaCLIPath: programaCLIPath, env: env)
        let expectedPrograma = programaMCPBinary.flatMap { $0.isEmpty ? nil : MCPServerSpec(name: programaServerName, command: $0, args: []) }

        let configPath = detection.configPath
        let configExists = env.fileExists(configPath)

        // OpenCode fail-closed when opencode.jsonc exists without opencode.json.
        if host == .opencode, !configExists, let jsoncPath = detection.siblingJSONCPath {
            let reason = "\(jsoncPath) is JSONC and cannot be auto-managed"
            let programaHealth = MCPServerHealth(status: "unparseable", detail: reason, configuredCommand: nil)
            let browseeHealth: MCPServerHealth = browsee.detected
                ? MCPServerHealth(status: "unparseable", detail: reason, configuredCommand: nil)
                : MCPServerHealth(status: "skipped", detail: "Browsee not detected", configuredCommand: nil)
            return MCPHostHealthReport(
                id: host.rawValue,
                displayName: host.displayName,
                detected: detection.detected,
                configPath: configPath,
                status: detection.detected ? "degraded" : "ok",
                programaMcp: programaHealth,
                browseeMcp: browseeHealth,
                fix: detection.detected ? "Convert \(jsoncPath) to valid JSON or add MCP entries manually" : ""
            )
        }

        // Parse existing config if present.
        var parsedEntries: [String: ParsedServerEntry] = [:]
        var parseFailure: String?
        if configExists {
            if let content = env.readFile(configPath) {
                switch host.configFormat {
                case .json:
                    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        if let data = content.data(using: .utf8),
                           let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                            let key = (host == .opencode) ? "mcp" : "mcpServers"
                            if let rawServers = root[key] {
                                if let servers = rawServers as? [String: Any] {
                                    for (name, rawEntry) in servers {
                                        if let dict = rawEntry as? [String: Any] {
                                            parsedEntries[name] = parseJSONServerEntry(host: host, entry: dict)
                                        }
                                    }
                                } else {
                                    parseFailure = "\"\(key)\" in \(configPath) is not a JSON object"
                                }
                            }
                        } else {
                            parseFailure = "\(configPath) is not valid JSON (or contains JSONC comments)"
                        }
                    }

                case .toml:
                    switch scanTOML(content) {
                    case .unparseable(let reason):
                        parseFailure = "\(configPath): \(reason)"
                    case .ok(let scan):
                        for serverName in [programaServerName, browseeServerName] {
                            let matches = scan.sections.filter {
                                !$0.isArrayOfTables && $0.segments == ["mcp_servers", serverName]
                            }
                            if matches.count > 1 {
                                parseFailure = "Duplicate [mcp_servers.\(serverName)] tables in \(configPath)"
                                break
                            }
                            if let section = matches.first {
                                parsedEntries[serverName] = parseCodexTOMLSection(lines: scan.lines, section: section)
                            } else if let inlineHit = findInlineCodexMCPServer(name: serverName, scan: scan) {
                                parsedEntries[serverName] = inlineHit.entry
                            }
                        }
                    }
                }
            } else {
                parseFailure = "Unable to read \(configPath) as UTF-8"
            }
        }

        if let parseFailure {
            let programaHealth = MCPServerHealth(status: "unparseable", detail: parseFailure, configuredCommand: nil)
            let browseeHealth: MCPServerHealth = browsee.detected
                ? MCPServerHealth(status: "unparseable", detail: parseFailure, configuredCommand: nil)
                : MCPServerHealth(status: "skipped", detail: "Browsee not detected", configuredCommand: nil)
            return MCPHostHealthReport(
                id: host.rawValue,
                displayName: host.displayName,
                detected: detection.detected,
                configPath: configPath,
                status: detection.detected ? "degraded" : "ok",
                programaMcp: programaHealth,
                browseeMcp: browseeHealth,
                fix: detection.detected ? "Fix invalid syntax in \(configPath), then run: programa setup --yes" : ""
            )
        }

        let programaHealth = evaluateSingleServerHealth(
            name: programaServerName,
            entry: parsedEntries[programaServerName],
            expected: expectedPrograma,
            configPath: configPath,
            commandExists: resolveCommandExists
        )

        let browseeHealth: MCPServerHealth
        if !browsee.detected || browsee.serverSpec == nil {
            browseeHealth = MCPServerHealth(
                status: "skipped",
                detail: "Browsee not detected",
                configuredCommand: nil
            )
        } else {
            browseeHealth = evaluateSingleServerHealth(
                name: browseeServerName,
                entry: parsedEntries[browseeServerName],
                expected: browsee.serverSpec,
                configPath: configPath,
                commandExists: resolveCommandExists
            )
        }

        let allHealthy = (programaHealth.status == "registered")
            && (browseeHealth.status == "registered" || browseeHealth.status == "skipped")
        let hostStatus: String
        let fix: String
        if !detection.detected {
            hostStatus = "ok"
            fix = ""
        } else if allHealthy {
            hostStatus = "ok"
            fix = ""
        } else {
            hostStatus = "degraded"
            fix = "Run: programa setup --yes"
        }

        return MCPHostHealthReport(
            id: host.rawValue,
            displayName: host.displayName,
            detected: detection.detected,
            configPath: configPath,
            status: hostStatus,
            programaMcp: programaHealth,
            browseeMcp: browseeHealth,
            fix: fix
        )
    }

    private static func evaluateSingleServerHealth(
        name: String,
        entry: ParsedServerEntry?,
        expected: MCPServerSpec?,
        configPath: String,
        commandExists: (String) -> Bool
    ) -> MCPServerHealth {
        guard let entry else {
            return MCPServerHealth(
                status: "missing",
                detail: "\(name) MCP server is not registered in \(configPath)",
                configuredCommand: nil
            )
        }

        guard entry.isStdio, let command = entry.command, !command.isEmpty else {
            return MCPServerHealth(
                status: "drifted",
                detail: "\(name) MCP entry is not a stdio/local command",
                configuredCommand: entry.command
            )
        }

        guard entry.isEnabled else {
            return MCPServerHealth(
                status: "drifted",
                detail: "\(name) MCP entry is disabled in \(configPath)",
                configuredCommand: command
            )
        }

        let owned = isOwnedServerEntry(name: name, command: command, args: entry.args)

        guard commandExists(command) else {
            return MCPServerHealth(
                status: "drifted",
                detail: "\(name) MCP command does not exist or is not executable: \(command)",
                configuredCommand: command
            )
        }

        if let expected {
            if command == expected.command && entry.args == expected.args {
                return MCPServerHealth(
                    status: "registered",
                    detail: "\(name) MCP server registered (\(command))",
                    configuredCommand: command
                )
            }
            if isValidBareOwnedEntry(
                name: name,
                entry: entry,
                spec: expected,
                commandExists: commandExists
            ) {
                return MCPServerHealth(
                    status: "registered",
                    detail: "\(name) MCP server registered (\(command))",
                    configuredCommand: command
                )
            }
            if !owned {
                return MCPServerHealth(
                    status: "drifted",
                    detail: "\(name) MCP entry points to custom command \(command) (expected \(expected.command))",
                    configuredCommand: command
                )
            }
            return MCPServerHealth(
                status: "drifted",
                detail: "\(name) MCP entry points to \(command) (expected \(expected.command))",
                configuredCommand: command
            )
        }

        if owned {
            return MCPServerHealth(
                status: "registered",
                detail: "\(name) MCP server registered (\(command))",
                configuredCommand: command
            )
        }

        return MCPServerHealth(
            status: "drifted",
            detail: "\(name) MCP entry points to custom command \(command)",
            configuredCommand: command
        )
    }
}
