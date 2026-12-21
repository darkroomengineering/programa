import Foundation

/// Owns argv parsing, descriptor lookup, validation, help routing, and local/socket dispatch.
struct CLICommandDispatcher {
    let cli: ProgramaCLI
    private var args: [String] { cli.args }

    func run() throws {
    let processEnv = ProcessInfo.processInfo.environment
    let envSocketPath: String? = {
        for key in ["PROGRAMA_SOCKET_PATH", "PROGRAMA_SOCKET"] {
            guard let raw = processEnv[key] else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }()
    var socketPath = envSocketPath ?? CLISocketPathResolver.defaultSocketPath
    var socketPathSource: CLISocketPathSource
    if let envSocketPath {
        socketPathSource = CLISocketPathResolver.isImplicitDefaultPath(envSocketPath) ? .implicitDefault : .environment
    } else {
        socketPathSource = .implicitDefault
    }
    var jsonOutput = false
    var idFormatArg: String? = nil
    var windowId: String? = nil
    var socketPasswordArg: String? = nil
    var passwordFromStdin = false

    var index = 1
    while index < args.count {
        let arg = args[index]
        if let (value, width) = try cli.globalOptionValue(args, at: index, name: "--socket", missingMessage: "--socket requires a path") {
            socketPath = value
            socketPathSource = .explicitFlag
            index += width
            continue
        }
        if arg == "--json" {
            jsonOutput = true
            index += 1
            continue
        }
        if let (value, width) = try cli.globalOptionValue(args, at: index, name: "--id-format", missingMessage: "--id-format requires a value (refs|uuids|both)") {
            idFormatArg = value
            index += width
            continue
        }
        if let (value, width) = try cli.globalOptionValue(args, at: index, name: "--window", missingMessage: "--window requires a window id") {
            windowId = value
            index += width
            continue
        }
        if let (value, width) = try cli.globalOptionValue(args, at: index, name: "--password", missingMessage: "--password requires a value", allowsDashValue: true) {
            socketPasswordArg = value
            index += width
            continue
        }
        if arg == "--password-stdin" {
            passwordFromStdin = true
            index += 1
            continue
        }
        if arg == "-v" || arg == "--version" {
            cli.printVersion(jsonOutput: jsonOutput)
            return
        }
        if arg == "--app-link-status" { try cli.printAppLinkStatus(socketPath: CLISocketPathResolver.resolve(requestedPath: socketPath, source: socketPathSource, environment: processEnv)); return }
        if arg == "-h" || arg == "--help" {
            print(cli.usage())
            return
        }
        if arg.hasPrefix("-") {
            throw CLIError(message: "Unknown global option: \(arg)")
        }
        break
    }

    guard index < args.count else {
        print(cli.usage())
        throw CLIError(message: "Missing command")
    }

    if passwordFromStdin {
        guard socketPasswordArg == nil else { throw CLIError(message: "--password and --password-stdin cannot be used together") }
        socketPasswordArg = try readPasswordLine()
    }

    let command = args[index]
    let commandArgs = Array(args[(index + 1)...])

    guard let descriptor = cli.commandDescriptor(named: command) else {
        // Filesystem opening is a fallback only after command lookup, so a
        // registered command can never be mistaken for a path.
        if cli.looksLikePath(command) {
            let resolvedSocketPath = CLISocketPathResolver.resolve(
                requestedPath: socketPath,
                source: socketPathSource,
                environment: processEnv
            )
            try cli.openPath(command, socketPath: resolvedSocketPath, explicitPassword: socketPasswordArg)
            return
        }
        throw CLIError(message: "Unknown command: \(command). Run 'programa help' to see available commands.")
    }

    if descriptor.helpPolicy == .programa,
       cli.hasFlag(commandArgs, name: "--help") || cli.hasFlag(commandArgs, name: "-h") {
        guard cli.dispatchSubcommandHelp(command: command, commandArgs: commandArgs) else {
            throw CLIError(message: "No help is available for command: \(command)")
        }
        return
    }

    try cli.validateArguments(commandArgs, for: command, contract: descriptor.argumentContract)
    let idFormat = try cli.resolvedIDFormat(jsonOutput: jsonOutput, raw: idFormatArg)

    var resolvedSocketPathCache: String?
    func resolveSocketPath() -> String {
        if let resolvedSocketPathCache { return resolvedSocketPathCache }
        let resolved = CLISocketPathResolver.resolve(
            requestedPath: socketPath,
            source: socketPathSource,
            environment: processEnv
        )
        resolvedSocketPathCache = resolved
        return resolved
    }

    switch command {
    case "version":
        cli.printVersion(jsonOutput: jsonOutput)
        return
    case "help":
        print(cli.usage())
        return
    case "welcome":
        cli.printWelcome(socketPath: resolveSocketPath(), explicitPassword: socketPasswordArg)
        return
    case "shortcuts":
        try cli.runShortcuts(
            commandArgs: commandArgs,
            socketPath: resolveSocketPath(),
            explicitPassword: socketPasswordArg,
            jsonOutput: jsonOutput
        )
        return
    case "feedback":
        try cli.runFeedback(
            commandArgs: commandArgs,
            socketPath: resolveSocketPath(),
            explicitPassword: socketPasswordArg,
            jsonOutput: jsonOutput
        )
        return
    case "themes": return try cli.runThemes(commandArgs: commandArgs, jsonOutput: jsonOutput)
    case "mission": return try cli.runMission(jsonOutput: jsonOutput)
    case "config":
        cli.runConfigCheck(commandArgs: commandArgs)
    case "claude-teams":
        try cli.runClaudeTeams(
            commandArgs: commandArgs,
            socketPath: resolveSocketPath(),
            explicitPassword: socketPasswordArg
        )
        return
    case "apps": return try cli.runApps(arguments: commandArgs, jsonOutput: jsonOutput, socketPath: resolveSocketPath, explicitPassword: socketPasswordArg)
    case "browsee": return try cli.runBrowsee(arguments: commandArgs, socketPath: resolveSocketPath, explicitPassword: socketPasswordArg)
    case "doctor": return try cli.runDoctor(commandArgs: commandArgs, socketPath: resolveSocketPath(), explicitPassword: socketPasswordArg, jsonOutput: jsonOutput)
    case "context": return try cli.runContext(commandArgs: commandArgs, socketPath: resolveSocketPath(), explicitPassword: socketPasswordArg, jsonOutput: jsonOutput)
    default:
        break
    }

    if try HookInstallationCoordinator(cli: cli).dispatch(command: command, arguments: commandArgs) {
        return
    }

    // Codex and OpenCode hooks no-op when not inside programa, before any socket
    // connection, so they don't fail when no socket exists.
    if command == "codex-hook" || command == "opencode-hook",
       ProcessInfo.processInfo.environment["PROGRAMA_SURFACE_ID"] == nil {
        print("{}")
        return
    }

    guard descriptor.connectionPolicy == .socket else {
        throw CLIError(message: "Unsupported \(command) subcommand")
    }
    guard let execute = descriptor.execute else {
        throw CLIError(message: "Command is unavailable: \(command)")
    }

    // The claude wrapper marks headless (-p) runs; hooks installed in ~/.claude still fire there, but nobody at this terminal is waiting.
    if command == "claude-hook", ProcessInfo.processInfo.environment["PROGRAMA_CLAUDE_HEADLESS"] == "1", let ack = cli.failOpenHookAck(command: command) { print(ack); return }
    let resolvedSocketPath = resolveSocketPath()

    let client = SocketClient(path: resolvedSocketPath)
    defer { client.close() }

    do {
        try client.connectWithTransientRetry()
        try cli.authenticateClientIfNeeded(
            client,
            explicitPassword: socketPasswordArg,
            socketPath: resolvedSocketPath
        )
    } catch {
        // An agent hook must never fail because programa is not reachable (app quit,
        // restarting, or the socket missing): it acks like a handled event and exits 0.
        guard let ack = cli.failOpenHookAckEmittingProgramStatus(command: command, commandArgs: commandArgs) else { throw error }
        print(ack)
        return
    }

    // `--window` scopes requests to that window without focusing it (socket focus policy).
    if let windowId {
        let normalizedWindow = try cli.normalizeWindowHandle(windowId, client: client) ?? windowId
        try requireWindowExists(normalizedWindow, client: client)
        client.routingWindowId = normalizedWindow
    }

    let ctx = CommandContext(
        command: command,
        commandArgs: commandArgs,
        client: client,
        jsonOutput: jsonOutput,
        idFormat: idFormat,
        idFormatArgProvided: idFormatArg != nil,
        windowId: windowId,
        socketPasswordArg: socketPasswordArg
    )
    try execute(ctx)
}

    /// Rejects an unknown `--window` through a read-only query; methods without `window_id` ignore it.
    private func requireWindowExists(_ handle: String, client: SocketClient) throws {
        let windows = (try client.sendV2(method: V2MethodNames.windowList)["windows"] as? [[String: Any]]) ?? []
        guard windows.contains(where: { ($0["ref"] as? String) == handle
            || ($0["id"] as? String)?.caseInsensitiveCompare(handle) == .orderedSame }) else {
            throw CLIError(message: "not_found: Window not found")
        }
    }

    /// Reads one stdin line byte by byte, so later input stays unread for commands that read stdin.
    private func readPasswordLine() throws -> String {
        var bytes: [UInt8] = [], byte: UInt8 = 0
        while Darwin.read(STDIN_FILENO, &byte, 1) == 1, byte != UInt8(ascii: "\n") { bytes.append(byte) }
        guard !bytes.isEmpty else { throw CLIError(message: "--password-stdin read an empty password") }
        return String(decoding: bytes, as: UTF8.self)
    }
}
