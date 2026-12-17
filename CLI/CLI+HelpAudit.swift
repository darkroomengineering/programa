import Foundation

extension ProgramaCLI {
    /// Offline CLI registry inspection and argument-parse verification seam for tests.
    /// Never opens a socket, writes files, reads stdin, or invokes any command action.
    func runHelpAuditIfRequested() throws -> Bool {
        guard args.count >= 2, args[1] == "__cli-audit" else { return false }
        let subArgs = Array(args.dropFirst(2))
        guard let action = subArgs.first else {
            throw CLIError(message: "__cli-audit requires a subcommand: descriptors | parse")
        }
        switch action {
        case "descriptors":
            guard subArgs.count == 1 else {
                throw CLIError(message: "__cli-audit descriptors takes no arguments")
            }
            print(jsonString(["descriptors": helpAuditDescriptorManifest()]))
            return true
        case "parse":
            let rest = Array(subArgs.dropFirst())
            let argv = rest.first == "--" ? Array(rest.dropFirst()) : rest
            do {
                let result = try auditParseInvocation(argv)
                print(jsonString(result))
                return true
            } catch {
                print(jsonString(["ok": false, "error": String(describing: error)]))
                exit(1)
            }
        default:
            throw CLIError(message: "__cli-audit: unknown subcommand '\(action)'")
        }
    }

    private func helpAuditDescriptorManifest() -> [[String: Any]] {
        commandDescriptors().compactMap { descriptor -> [String: Any]? in
            guard let canonical = descriptor.names.first else { return nil }
            var entry: [String: Any] = [
                "names": descriptor.names,
                "canonical": canonical,
                "hidden": descriptor.helpLines.isEmpty,
                "help_lines": descriptor.helpLines,
                "connection_policy": descriptor.connectionPolicy == .local ? "local" : "socket",
                "help_policy": descriptor.helpPolicy == .passthrough ? "passthrough" : "programa",
                "argument_contract": contractName(descriptor.argumentContract),
            ]
            if let grammar = descriptor.grammar {
                var grammarDict: [String: Any] = [
                    "value_options": grammar.valueOptions.sorted(),
                    "repeatable_value_options": grammar.repeatableValueOptions.sorted(),
                    "boolean_options": grammar.booleanOptions.sorted(),
                    "required_options": grammar.requiredOptions,
                    "min_positionals": grammar.minPositionals,
                    "short_flags": grammar.shortFlags.sorted(),
                ]
                grammarDict["max_positionals"] = grammar.maxPositionals ?? NSNull()
                entry["grammar"] = grammarDict
            }
            return entry
        }
    }

    private func contractName(_ contract: CLICommandArgumentContract) -> String {
        switch contract {
        case .registered: return "registered"
        case .handlerParsed: return "handlerParsed"
        case .noArguments: return "noArguments"
        case .focusPanel: return "focusPanel"
        case .readScreen: return "readScreen"
        case .waitSurface: return "waitSurface"
        case .setProgress: return "setProgress"
        case .listLog: return "listLog"
        case .watchEvents: return "watchEvents"
        }
    }

    private func auditParseInvocation(_ argv: [String]) throws -> [String: Any] {
        var globalOptions: [String] = []
        var windowId: String?
        var idFormatArg: String?
        var hasPassword = false
        var hasPasswordStdin = false
        var jsonOutput = false

        var index = 0
        while index < argv.count {
            let arg = argv[index]
            if let (_, width) = try globalOptionValue(argv, at: index, name: "--socket", missingMessage: "--socket requires a path") {
                globalOptions.append("--socket")
                index += width
                continue
            }
            if arg == "--json" {
                jsonOutput = true
                globalOptions.append("--json")
                index += 1
                continue
            }
            if let (value, width) = try globalOptionValue(argv, at: index, name: "--id-format", missingMessage: "--id-format requires a value (refs|uuids|both)") {
                idFormatArg = value
                globalOptions.append("--id-format")
                index += width
                continue
            }
            if let (value, width) = try globalOptionValue(argv, at: index, name: "--window", missingMessage: "--window requires a window id") {
                windowId = value
                globalOptions.append("--window")
                index += width
                continue
            }
            if let (_, width) = try globalOptionValue(argv, at: index, name: "--password", missingMessage: "--password requires a value", allowsDashValue: true) {
                hasPassword = true
                globalOptions.append("--password")
                index += width
                continue
            }
            if arg == "--password-stdin" {
                hasPasswordStdin = true
                globalOptions.append("--password-stdin")
                index += 1
                continue
            }
            if arg == "-v" || arg == "--version" || arg == "--app-link-status" || arg == "-h" || arg == "--help" {
                globalOptions.append(arg)
                return [
                    "ok": true,
                    "command": arg,
                    "canonical": arg,
                    "aliases": [arg],
                    "hidden": false,
                    "help_policy": "programa",
                    "connection_policy": "local",
                    "argument_contract": "global",
                    "global_options": globalOptions,
                    "options": [:] as [String: String],
                    "positionals": [] as [String],
                    "passthrough": false,
                ]
            }
            if arg.hasPrefix("-") {
                throw CLIError(message: "Unknown global option: \(arg)")
            }
            break
        }

        guard index < argv.count else {
            throw CLIError(message: "Missing command")
        }
        if hasPassword && hasPasswordStdin {
            throw CLIError(message: "--password and --password-stdin cannot be used together")
        }
        _ = try resolvedIDFormat(jsonOutput: jsonOutput, raw: idFormatArg)
        if let windowId {
            try validateAuditHandle(windowId, allowedKinds: ["window"], optionName: "--window", command: "global")
        }

        let command = argv[index]
        let commandArgs = Array(argv[(index + 1)...])
        guard let descriptor = commandDescriptor(named: command), let canonical = descriptor.names.first else {
            throw CLIError(message: "Unknown command: \(command)")
        }

        if descriptor.helpPolicy == .passthrough {
            return [
                "ok": true,
                "command": command,
                "canonical": canonical,
                "aliases": descriptor.names,
                "hidden": descriptor.helpLines.isEmpty,
                "help_policy": "passthrough",
                "connection_policy": descriptor.connectionPolicy == .local ? "local" : "socket",
                "argument_contract": contractName(descriptor.argumentContract),
                "global_options": globalOptions,
                "options": [:] as [String: String],
                "positionals": commandArgs,
                "passthrough": true,
            ]
        }

        let parsed: (positional: [String], options: [String: String])
        switch descriptor.argumentContract {
        case .registered:
            parsed = try validateRegisteredArgumentsReturningParsed(commandArgs, for: command, enforceAlways: true)
            try validateRegisteredSubcommandSemantics(command: canonical, parsed: parsed, rawArgs: commandArgs)
        case .handlerParsed:
            parsed = try validateHandlerParsedOffline(command: canonical, args: commandArgs)
        default:
            try validateArguments(commandArgs, for: command, contract: descriptor.argumentContract)
            parsed = try parseContractOptionsForAudit(command: command, contract: descriptor.argumentContract, args: commandArgs)
        }

        try validateAuditHandles(command: canonical, parsed: parsed)

        return [
            "ok": true,
            "command": command,
            "canonical": canonical,
            "aliases": descriptor.names,
            "hidden": descriptor.helpLines.isEmpty,
            "help_policy": "programa",
            "connection_policy": descriptor.connectionPolicy == .local ? "local" : "socket",
            "argument_contract": contractName(descriptor.argumentContract),
            "global_options": globalOptions,
            "options": parsed.options,
            "positionals": parsed.positional,
            "passthrough": false,
        ]
    }

    private func parseContractOptionsForAudit(
        command: String,
        contract: CLICommandArgumentContract,
        args: [String]
    ) throws -> (positional: [String], options: [String: String]) {
        switch contract {
        case .noArguments:
            return ([], [:])
        case .focusPanel:
            return try preflightFlagArguments(args, command: command, valueFlags: ["panel", "workspace"])
        case .readScreen:
            return try preflightFlagArguments(args, command: command, valueFlags: ["workspace", "surface", "lines"], booleanFlags: ["scrollback"])
        case .waitSurface:
            return try preflightFlagArguments(args, command: command, valueFlags: ["workspace", "surface", "pattern", "timeout", "lines", "agent-state"], booleanFlags: ["exit"])
        case .watchEvents:
            return try preflightFlagArguments(args, command: command, valueFlags: ["output", "format"], booleanFlags: ["agent-state", "workspace-lifecycle", "needs-input", "envelope", "no-reconnect"])
        case .setProgress:
            return try preflightFlagArguments(args, command: command, valueFlags: ["label", "workspace"])
        case .listLog:
            return try preflightFlagArguments(args, command: command, valueFlags: ["limit", "workspace"])
        case .registered, .handlerParsed:
            return ([], [:])
        }
    }

    private func validateHandlerParsedOffline(
        command: String,
        args: [String]
    ) throws -> (positional: [String], options: [String: String]) {
        switch command {
        case "shortcuts":
            let remaining = args.filter { $0 != "--" }
            if let unknown = remaining.first {
                throw CLIError(message: "shortcuts: unknown flag '\(unknown)'")
            }
            return ([], [:])
        case "feedback":
            let parsed = try preflightFlagArguments(
                args,
                command: command,
                valueFlags: ["email", "body", "image"],
                repeatableValueFlags: ["image"]
            )
            guard parsed.positional.isEmpty else {
                throw CLIError(message: "feedback: unexpected arguments: \(parsed.positional.joined(separator: " "))")
            }
            if !parsed.options.isEmpty {
                guard let email = parsed.options["email"]?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else {
                    throw CLIError(message: "feedback requires --email <email> when sending feedback")
                }
                guard let body = parsed.options["body"]?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty else {
                    throw CLIError(message: "feedback requires --body <text> when sending feedback")
                }
            }
            return parsed
        case "themes":
            guard let sub = args.first else { return ([], [:]) }
            switch sub {
            case "list", "clear":
                guard args.count == 1 else {
                    throw CLIError(message: "themes \(sub) does not take any positional arguments")
                }
                return ([sub], [:])
            case "set":
                let setArgs = Array(args.dropFirst())
                let parsed = try preflightFlagArguments(
                    setArgs,
                    command: "themes set",
                    valueFlags: ["light", "dark", "opacity", "font", "font-size"],
                    booleanFlags: ["blur", "no-blur"]
                )
                if parsed.options["blur"] != nil && parsed.options["no-blur"] != nil {
                    throw CLIError(message: "themes set: cannot pass both --blur and --no-blur")
                }
                if let opacityRaw = parsed.options["opacity"] {
                    guard let value = Double(opacityRaw), value >= 0, value <= 1 else {
                        throw CLIError(message: "themes set: --opacity must be a number between 0 and 1")
                    }
                }
                if let fontSizeRaw = parsed.options["font-size"] {
                    guard let value = Double(fontSizeRaw), value > 0 else {
                        throw CLIError(message: "themes set: --font-size must be greater than 0")
                    }
                }
                if (parsed.options["light"] != nil || parsed.options["dark"] != nil) && !parsed.positional.isEmpty {
                    throw CLIError(message: "themes set: unexpected argument '\(parsed.positional.joined(separator: " "))'")
                }
                if parsed.options.isEmpty && parsed.positional.isEmpty {
                    throw CLIError(message: "themes set requires a theme name or appearance flag")
                }
                return (["set"] + parsed.positional, parsed.options)
            default:
                if sub.hasPrefix("-") {
                    throw CLIError(message: "Unknown themes subcommand '\(sub)'")
                }
                return (args, [:])
            }
        case "config":
            let parsed = try preflightFlagArguments(args, command: command, valueFlags: ["file"])
            guard parsed.positional == ["check"] else {
                throw CLIError(message: "config: expected 'check'")
            }
            return parsed
        case "run-job":
            guard args.count >= 3, args[1] == "--", !args[0].isEmpty, !args[2].isEmpty else {
                throw CLIError(message: "programa run-job <name> -- <command> [args...]")
            }
            return (args, [:])
        default:
            return (args, [:])
        }
    }

    private func validateRegisteredSubcommandSemantics(
        command: String,
        parsed: (positional: [String], options: [String: String]),
        rawArgs: [String]
    ) throws {
        switch command {
        case "codex", "claude", "opencode":
            let valid: Set<String> = ["install-integration", "uninstall-integration"]
            guard let sub = parsed.positional.first, valid.contains(sub) else {
                throw CLIError(message: "\(command): unknown subcommand '\(parsed.positional.first ?? "")'")
            }
        case "apps":
            guard let sub = parsed.positional.first else {
                throw CLIError(message: "apps requires a subcommand")
            }
            switch sub {
            case "status":
                guard parsed.positional.count == 1, parsed.options["session"] == nil else {
                    throw CLIError(message: "Usage: programa apps status [--json]")
                }
            case "agent-config":
                guard parsed.positional.count == 2, parsed.options.isEmpty else {
                    throw CLIError(message: "Usage: programa apps agent-config <client>")
                }
            case "mcp":
                guard parsed.positional.count == 2,
                      ["browsee", "mesinyer"].contains(parsed.positional[1]),
                      let session = parsed.options["session"],
                      session.hasPrefix("programa-"),
                      UUID(uuidString: String(session.dropFirst(9))) != nil else {
                    throw CLIError(message: "Usage: programa apps mcp <browsee|mesinyer> --session programa-<surface UUID>")
                }
            default:
                throw CLIError(message: "apps: unknown subcommand '\(sub)'")
            }
        case "browsee":
            let valid: Set<String> = ["status", "install-mcp", "uninstall-mcp", "mcp"]
            guard let sub = parsed.positional.first, valid.contains(sub) else {
                throw CLIError(message: "browsee: unknown subcommand '\(parsed.positional.first ?? "")'")
            }
        case "storage":
            guard let sub = parsed.positional.first, ["scan", "clean"].contains(sub) else {
                throw CLIError(message: "storage: unknown subcommand '\(parsed.positional.first ?? "")'")
            }
            if sub == "scan" {
                let cleanOnly: Set<String> = ["dry-run", "include-external", "now", "xcode", "android", "packages", "caches", "item", "path"]
                if let bad = parsed.options.keys.sorted().first(where: { cleanOnly.contains($0) }) {
                    throw CLIError(message: "storage scan: --\(bad) only applies to 'storage clean'")
                }
            }
        case "agent-event":
            let validEvents: Set<String> = [
                "session.started", "session.exited",
                "turn.started", "turn.completed", "turn.aborted",
                "request.opened", "request.resolved",
                "user-input.requested", "user-input.resolved",
                "item.started", "item.completed",
            ]
            guard let event = parsed.options["event"], validEvents.contains(event) else {
                throw CLIError(message: "agent-event: invalid --event '\(parsed.options["event"] ?? "")'")
            }
        case "stop-port":
            let hasPid = parsed.options["pid"] != nil
            let hasPort = !parsed.positional.isEmpty
            guard hasPid != hasPort else {
                throw CLIError(message: "stop-port requires either <port> or --pid <pid>")
            }
            if let pidRaw = parsed.options["pid"] {
                guard let pid = Int(pidRaw), pid > 0 else {
                    throw CLIError(message: "stop-port: --pid must be a positive integer")
                }
            }
            if let portRaw = parsed.positional.first {
                guard let port = Int(portRaw), (1...65535).contains(port) else {
                    throw CLIError(message: "stop-port: invalid port '\(portRaw)'")
                }
            }
        case "handoff":
            if let linesRaw = parsed.options["lines"] {
                guard let count = Int(linesRaw), count > 0, count <= PaneHandoffFormatter.maxLineCount else {
                    throw CLIError(message: "handoff: --lines must be between 1 and \(PaneHandoffFormatter.maxLineCount)")
                }
            }
        case "review":
            if let mode = parsed.options["mode"], !["uncommitted", "branch"].contains(mode.lowercased()) {
                throw CLIError(message: "review: invalid --mode '\(mode)'")
            }
        default:
            _ = rawArgs
        }
    }

    private func validateAuditHandles(
        command: String,
        parsed: (positional: [String], options: [String: String])
    ) throws {
        let optionKinds: [String: [String]] = [
            "window": ["window"],
            "workspace": ["workspace"],
            "before-workspace": ["workspace"],
            "after-workspace": ["workspace"],
            "pane": ["pane"],
            "target-pane": ["pane"],
            "surface": ["surface"],
            "panel": ["surface"],
            "from": ["surface"],
            "to": ["surface"],
            "before-surface": ["surface"],
            "after-surface": ["surface"],
            "tab": ["tab", "surface"],
        ]
        for (option, kinds) in optionKinds {
            if let value = parsed.options[option] {
                try validateAuditHandle(value, allowedKinds: kinds, optionName: "--\(option)", command: command)
            }
        }
        for anchor in ["before", "after"] {
            if let value = parsed.options[anchor] {
                let kinds = command == "reorder-workspace" ? ["workspace"] : ["surface"]
                try validateAuditHandle(value, allowedKinds: kinds, optionName: "--\(anchor)", command: command)
            }
        }
        if command == "watch-events", let output = parsed.options["output"] {
            let ids = output.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !ids.isEmpty else {
                throw CLIError(message: "watch-events: --output requires at least one surface id")
            }
            for id in ids {
                try validateAuditHandle(id, allowedKinds: ["surface"], optionName: "--output", command: command)
            }
        }
        if let first = parsed.positional.first {
            switch command {
            case "focus-pane":
                try validateAuditHandle(first, allowedKinds: ["pane"], optionName: "<pane>", command: command)
            case "move-surface", "reorder-surface":
                try validateAuditHandle(first, allowedKinds: ["surface"], optionName: "<surface>", command: command)
            case "reorder-workspace":
                try validateAuditHandle(first, allowedKinds: ["workspace"], optionName: "<workspace>", command: command)
            default:
                break
            }
        }
    }

    private func validateAuditHandle(
        _ raw: String,
        allowedKinds: [String],
        optionName: String,
        command: String
    ) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError(message: "\(command): empty handle for \(optionName)")
        }
        if isUUID(trimmed) { return }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2,
           allowedKinds.contains(String(parts[0]).lowercased()),
           let number = Int(String(parts[1])),
           number > 0 {
            return
        }
        throw CLIError(message: "\(command): invalid handle '\(trimmed)' for \(optionName) (expected UUID or \(allowedKinds.map { "\($0):<n>" }.joined(separator: " / ")))")
    }
}
