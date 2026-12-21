import Foundation
import Darwin

/// browsee, Darkroom's agent browser: where its app, its stdio MCP helper (`browsee-mcp`) and
/// its MCP socket live. Pure so lookups can be tested without the real filesystem.
enum BrowseeApp {
    static let bundleIdentifier = "com.darkroom.browsee"
    static let serverName = "browsee"
    /// The session every agent shares when it is not in a pane. Codex hands stdio servers a
    /// filtered environment without `PROGRAMA_SURFACE_ID`, so all its panes share this one.
    static let sharedSession = "programa"
    /// Kept under Codex's default 10 s MCP startup timeout, so a launch that never finishes
    /// reports this command's error instead of the client's timeout.
    static let launchWait: TimeInterval = 8

    static func installation(home: String?, isExecutable: (String) -> Bool) -> (app: String, helper: String)? {
        var candidates = ["/Applications/browsee.app"]
        if let home, !home.isEmpty {
            candidates.insert((home as NSString).appendingPathComponent("Applications/browsee.app"), at: 0)
        }
        for app in candidates {
            for directory in ["Helpers", "MacOS"] {
                let helper = (app as NSString).appendingPathComponent("Contents/\(directory)/browsee-mcp")
                if isExecutable(helper) { return (app, helper) }
            }
        }
        return nil
    }

    /// `programa-<surface id>` inside a Programa pane, so each pane's agent sees only the tabs
    /// it opened; `sharedSession` elsewhere. browsee accepts 1-128 letters, digits, `-`, `_`, `.`.
    static func session(explicit: String?, environment: [String: String]) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        guard let surface = environment["PROGRAMA_SURFACE_ID"], !surface.isEmpty else { return sharedSession }
        let candidate = "\(sharedSession)-\(surface)"
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard candidate.count <= 128, candidate.unicodeScalars.allSatisfy(allowed.contains) else { return sharedSession }
        return candidate
    }
}

/// A `browsee` server as Claude Code, Codex or Antigravity has it registered.
struct BrowseeRegistration: Equatable {
    let command: String
    let args: [String]
    /// The entry sets environment variables of its own; ours sets none.
    let hasEnvironment: Bool

    init(command: String, args: [String], hasEnvironment: Bool = false) {
        self.command = command
        self.args = args
        self.hasEnvironment = hasEnvironment
    }

    /// The `mcpServers.browsee` entry of Claude Code or Antigravity, or Codex's `transport`. An
    /// HTTP server has no command.
    init(entry: [String: Any]) {
        command = entry["command"] as? String ?? ""
        args = entry["args"] as? [String] ?? []
        hasEnvironment = ["env", "env_vars"].contains { key in
            switch entry[key] {
            case let list as [Any]: return !list.isEmpty
            case let map as [String: Any]: return !map.isEmpty
            default: return false
            }
        }
    }

    var shown: String {
        guard !command.isEmpty else { return "a non-stdio server" }
        return ([command] + args).joined(separator: " ") + (hasEnvironment ? " (with its own environment)" : "")
    }
}

enum BrowseeClient: String {
    case claude = "Claude Code"
    case codex = "Codex"
    /// Antigravity's CLI, `agy`. Its `mcp add` writes Antigravity's global MCP config,
    /// `~/.gemini/config/mcp_config.json`.
    case antigravity = "Antigravity"
}

/// What `install-mcp` or `uninstall-mcp` does for one client: the commands to run in order, and
/// the line the preview shows. The server runs this CLI's `browsee mcp`, which starts browsee
/// when it is closed and then becomes `browsee-mcp`. Pure so the decision table and the exact
/// argv can be tested without spawning a process.
struct BrowseeMCPStep: Equatable {
    let commands: [[String]]
    let summary: String

    /// Codex and Antigravity get the shared session explicitly, as `programa setup` registers it:
    /// Codex filters the environment of the servers it starts, and Antigravity documents nothing
    /// about it.
    static func desired(_ client: BrowseeClient, programaCLI: String) -> BrowseeRegistration {
        let args = ["browsee", "mcp"] + (client == .claude ? [] : ["--session", BrowseeApp.sharedSession])
        return BrowseeRegistration(command: programaCLI, args: args)
    }

    /// An entry that runs anything else, an older Programa included, is replaced: removed, then
    /// added again, because `claude mcp add` refuses a name that exists. Codex and Antigravity
    /// take the same `mcp add <name> -- <command>` and `mcp remove <name>`.
    static func build(
        _ client: BrowseeClient,
        executable: String,
        programaCLI: String,
        existing: BrowseeRegistration?,
        install: Bool
    ) -> BrowseeMCPStep {
        let name = BrowseeApp.serverName
        let remove = client == .claude
            ? [executable, "mcp", "remove", "--scope", "user", name]
            : [executable, "mcp", "remove", name]
        guard install else {
            guard let existing else { return BrowseeMCPStep(commands: [], summary: "browsee not registered, skipping") }
            return BrowseeMCPStep(commands: [remove], summary: "remove browsee: \(existing.shown)")
        }
        let wanted = desired(client, programaCLI: programaCLI)
        let server = [wanted.command] + wanted.args
        let add = client == .claude
            ? [executable, "mcp", "add", "--scope", "user", "--transport", "stdio", name, "--"] + server
            : [executable, "mcp", "add", name, "--"] + server
        guard let existing else { return BrowseeMCPStep(commands: [add], summary: "add browsee: \(wanted.shown)") }
        if existing == wanted { return BrowseeMCPStep(commands: [], summary: "browsee already registered, skipping") }
        return BrowseeMCPStep(commands: [remove, add], summary: "replace browsee: \(existing.shown) -> \(wanted.shown)")
    }
}

extension ProgramaCLI {
    private var browseeHome: String { Self.integrationExpandTilde("~") }

    private var browseeFallbackFolder: String {
        #if DEBUG
        // Tests keep their sockets out of the real fallback folder. Release builds ignore it.
        if let folder = ProcessInfo.processInfo.environment["PROGRAMA_BROWSEE_SOCKET_FOLDER_FOR_TESTING"], !folder.isEmpty {
            return folder
        }
        #endif
        return "/tmp/browsee-\(geteuid())"
    }

    private func browseeReadySocket(installation: DarkroomPeer.Installation?) -> String? {
        BrowseeSocket.endpoint(pids: installation?.runningPIDs, home: browseeHome, fallbackFolder: browseeFallbackFolder)
    }

    private func browseeResolvedInstallation() -> DarkroomPeer.Installation? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["PROGRAMA_BROWSEE_OPEN_FOR_TESTING"] != nil { return nil }
        #endif
        return DarkroomPeer.browsee.installation()
    }

    func browseeInstallation() -> (app: String, helper: String)? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["PROGRAMA_BROWSEE_OPEN_FOR_TESTING"] != nil {
            return BrowseeApp.installation(home: browseeHome) { FileManager.default.isExecutableFile(atPath: $0) }
        }
        #endif
        guard let installed = browseeResolvedInstallation(), let helper = installed.entryPoint else { return nil }
        return (installed.url.path, helper.path)
    }

    /// Launch the exact bundle resolved and verified above without raising a window.
    private func launchBrowseeInBackground(installation: DarkroomPeer.Installation?) throws {
        let opener: String = {
            #if DEBUG
            // Tests replace the opener so they never start a real browsee. Release builds ignore it.
            if let fake = ProcessInfo.processInfo.environment["PROGRAMA_BROWSEE_OPEN_FOR_TESTING"], !fake.isEmpty {
                return fake
            }
            #endif
            return "/usr/bin/open"
        }()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: opener)
        process.arguments = installation.map { ["-g", $0.url.path] } ?? ["-g", "-b", BrowseeApp.bundleIdentifier]
        // stdout is the MCP channel of the agent that started this command; keep it clean.
        process.standardOutput = FileHandle.standardError
        process.standardError = FileHandle.standardError
        try process.run()
        let deadline = DispatchTime.now() + .seconds(1)
        while process.isRunning, DispatchTime.now() < deadline { usleep(5_000) }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            throw CLIError(message: "Launch Services did not respond while opening browsee.")
        }
        guard process.terminationStatus == 0 else {
            throw CLIError(message: "Could not start browsee: open exited with status \(process.terminationStatus).")
        }
    }

    /// Becomes `browsee-mcp --session <id>` with this process's stdio. Starts browsee in the
    /// background first when its socket does not answer, then asks Programa to vouch for the
    /// pane (see `BrowseeTrust`). Writes nothing to stdout.
    private func runBrowseeMCPServer(explicitSession: String?, socketPath: () -> String, explicitPassword: String?) throws {
        let started = ProcessInfo.processInfo.systemUptime
        let installed = browseeResolvedInstallation()
        guard let helper = installed?.entryPoint ?? browseeInstallation().map({ URL(fileURLWithPath: $0.helper) }) else {
            throw CLIError(message: "browsee not found with a compatible signed MCP helper.")
        }
        var endpoint = browseeReadySocket(installation: installed)
        if endpoint == nil {
            try launchBrowseeInBackground(installation: installed)
            let deadline = DispatchTime.now() + BrowseeApp.launchWait
            while endpoint == nil, DispatchTime.now() < deadline {
                usleep(200_000)
                endpoint = browseeReadySocket(installation: installed)
            }
            guard endpoint != nil else {
                throw CLIError(message: "browsee did not start within \(Int(BrowseeApp.launchWait)) seconds. Open browsee, then restart this agent.")
            }
        }
        let environment = ProcessInfo.processInfo.environment
        var session = BrowseeApp.session(explicit: explicitSession, environment: environment)
        var trust: [String] = []
        if let pane = BrowseeTrust.pane(session: session), let handoff = browseeTrustHandoff(
            pane: pane, helper: helper, started: started, socketPath: socketPath, explicitPassword: explicitPassword
        ) {
            session = handoff.session
            trust = ["--trust-key-fd", String(handoff.reader)]
        }
        let socket = installed.flatMap { _ in endpoint }
        try execAppLinkHelper(helper, arguments: ["--session", session] + (socket.map { ["--socket", $0] } ?? []) + trust)
    }

    /// Read from Claude Code's user config, not `claude mcp get`: that command health-checks the
    /// server, and starting ours starts browsee.
    private func claudeBrowseeRegistration() -> BrowseeRegistration? {
        let configured = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = configured.flatMap { $0.isEmpty ? nil : Self.integrationExpandTilde($0) } ?? browseeHome
        let path = (folder as NSString).appendingPathComponent(".claude.json")
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = (root["mcpServers"] as? [String: Any])?[BrowseeApp.serverName] as? [String: Any] else { return nil }
        return BrowseeRegistration(entry: entry)
    }

    private func codexBrowseeRegistration(executable: String) -> BrowseeRegistration? {
        let result = CLIProcessRunner.runProcess(
            executablePath: executable,
            arguments: ["mcp", "get", BrowseeApp.serverName, "--json"],
            timeout: 30
        )
        guard result.status == 0,
              let data = result.stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return BrowseeRegistration(entry: root["transport"] as? [String: Any] ?? [:])
    }

    /// Read from the file `agy mcp add` writes; `agy mcp list` checks each server's status.
    private func antigravityBrowseeRegistration() -> BrowseeRegistration? {
        let path = MCPHostRegistry.configPath(for: .antigravity, env: liveMCPHostEnvironment())
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = (root["mcpServers"] as? [String: Any])?[BrowseeApp.serverName] as? [String: Any] else { return nil }
        return BrowseeRegistration(entry: entry)
    }

    private func browseeRegistration(_ client: BrowseeClient, executable: String) -> BrowseeRegistration? {
        switch client {
        case .claude: claudeBrowseeRegistration()
        case .codex: codexBrowseeRegistration(executable: executable)
        case .antigravity: antigravityBrowseeRegistration()
        }
    }

    private func browseeClients(searchPath: String?) -> [(BrowseeClient, String?)] {
        [
            (.claude, resolveClaudeExecutable(searchPath: searchPath)),
            (.codex, resolveCodexExecutable(searchPath: searchPath)),
            (.antigravity, resolveExecutableInSearchPath("agy", searchPath: searchPath)),
        ]
    }

    private func browseePrintClientStatus(_ client: BrowseeClient, executable: String?, programaCLI: String?) {
        guard let executable else { return print("\(client.rawValue): not found") }
        let state: String
        switch browseeRegistration(client, executable: executable) {
        case nil: state = "not registered"
        case let existing? where programaCLI.map({ BrowseeMCPStep.desired(client, programaCLI: $0) }) == existing:
            state = "registered"
        case let existing?: state = "registered, but runs \(existing.shown); run install-mcp to update it"
        }
        print("\(client.rawValue): \(executable): browsee \(state)")
    }

    func runBrowsee(arguments: [String], socketPath: () -> String, explicitPassword: String?) throws {
        let subcommand = arguments.first?.lowercased() ?? "help"
        let skipConfirm = arguments.contains("--yes") || arguments.contains("-y")
        let searchPath = ProcessInfo.processInfo.environment["PATH"]

        switch subcommand {
        case "mcp":
            try runBrowseeMCPServer(
                explicitSession: optionValue(arguments, name: "--session"), socketPath: socketPath, explicitPassword: explicitPassword
            )

        case "status":
            let installed = browseeResolvedInstallation()
            let app = installed?.url.path ?? browseeInstallation()?.app
            print("browsee: \(app ?? "not found, install browsee.app in /Applications")")
            print("Running: \(app != nil && browseeReadySocket(installation: installed) != nil ? "yes" : "no")")
            let programaCLI = resolvedExecutableURL()?.path
            for (client, executable) in browseeClients(searchPath: searchPath) {
                browseePrintClientStatus(client, executable: executable, programaCLI: programaCLI)
            }
            print("Agents reach browsee only while \"Let other apps control my tabs\" is on in browsee > Settings > Agents.")

        case "install-mcp", "uninstall-mcp":
            let install = subcommand == "install-mcp"
            // Removal only needs the client CLIs; browsee may already be gone.
            if install, browseeInstallation() == nil {
                throw CLIError(message: "browsee not found. Install browsee.app in /Applications, then re-run this command.")
            }
            guard let programaCLI = resolvedExecutableURL()?.path else {
                throw CLIError(message: "Could not resolve the path of this programa CLI.")
            }
            let clients = browseeClients(searchPath: searchPath)
            for (client, executable) in clients where executable == nil { print("\(client.rawValue): not found, skipping") }
            guard clients.contains(where: { $0.1 != nil }) else {
                throw CLIError(message: String(
                    localized: "cli.browsee.noClients", defaultValue: "No Claude Code, Codex or Antigravity CLI was found on PATH."
                ))
            }
            let steps = clients.compactMap { client, executable in
                executable.map { executable in
                    (client: client, step: BrowseeMCPStep.build(
                        client,
                        executable: executable,
                        programaCLI: programaCLI,
                        existing: browseeRegistration(client, executable: executable),
                        install: install
                    ))
                }
            }

            print("")
            for entry in steps {
                print("\(entry.client.rawValue): \(entry.step.summary)")
                for command in entry.step.commands {
                    print("  \(command.joined(separator: " "))")
                }
            }
            guard steps.contains(where: { !$0.step.commands.isEmpty }) else {
                print("Nothing to do.")
                return
            }
            if !skipConfirm {
                print("Apply these changes? [Y/n] ", terminator: "")
                // EOF (closed or non-interactive stdin) counts as "no": never fail open.
                guard let response = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                    print("")
                    print("Aborted (no confirmation on stdin; pass --yes to skip the prompt).")
                    return
                }
                if !response.isEmpty && response != "y" && response != "yes" {
                    print("Aborted.")
                    return
                }
            }

            var failures: [String] = []
            for entry in steps {
                for command in entry.step.commands {
                    guard let executable = command.first else { continue }
                    print("Running: \(command.joined(separator: " "))")
                    let result = CLIProcessRunner.runProcess(
                        executablePath: executable,
                        arguments: Array(command.dropFirst()),
                        timeout: 60
                    )
                    guard result.status == 0 else {
                        // Skip this client's later commands, but keep going with the other client.
                        let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                        failures.append("\(entry.client.rawValue): exit \(result.status)\(detail.isEmpty ? "" : ": \(detail)")")
                        break
                    }
                }
            }
            print("")
            guard failures.isEmpty else {
                throw CLIError(message: (install ? "Some registrations failed:\n  " : "Some removals failed:\n  ") + failures.joined(separator: "\n  "))
            }
            if install {
                print("Installed. Turn on \"Let other apps control my tabs\" in browsee > Settings > Agents, then start a new agent.")
            } else {
                print("Removed.")
            }

        default:
            print("Usage: programa browsee <status|install-mcp|uninstall-mcp|mcp> [--session ID] [--yes]")
            throw CLIError(message: "Unknown browsee subcommand: \(subcommand)")
        }
    }
}
