import Foundation
import Darwin

extension ProgramaCLI {
    // MARK: - Asset and file-open commands

    private static let validOpenDirections: [String] = ["left", "right", "up", "down"]
    private static let openOptionsUsage =
        "[--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--direction right|down|left|up]"

    /// `programa model [open] <path>`: an image or 3D model in the asset panel.
    func runModelCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String? = nil
    ) throws {
        var args = commandArgs

        let (workspaceOpt, argsAfterWorkspace) = parseOption(args, name: "--workspace")
        let (windowOpt, argsAfterWindow) = parseOption(argsAfterWorkspace, name: "--window")
        let (surfaceOpt, argsAfterSurface) = parseOption(argsAfterWindow, name: "--surface")
        let (directionOpt, argsAfterDirection) = parseOption(argsAfterSurface, name: "--direction")
        args = argsAfterDirection

        // Determine subcommand. Explicit "open" is supported, otherwise treat
        // a single positional argument as shorthand path.
        let subArgs: [String]
        if let first = args.first, first.lowercased() == "open" {
            subArgs = Array(args.dropFirst())
        } else if args.count == 1, let first = args.first, !first.hasPrefix("-") {
            subArgs = [first]
        } else {
            // Allow path-like first tokens (e.g. scene.glb) with trailing args
            // so we can surface specific trailing-arg/flag errors below.
            if let first = args.first, first.hasPrefix("-") {
                throw CLIError(message: "model open: unknown flag '\(first)'. Usage: programa model open <path> \(Self.openOptionsUsage)")
            } else if let first = args.first, looksLikePath(first) || first.contains(".") {
                subArgs = args
            } else if let first = args.first {
                throw CLIError(message: "Unknown model subcommand: \(first). Usage: programa model open <path>")
            } else {
                subArgs = []
            }
        }

        try runPanelOpen(
            command: "model open",
            positionals: subArgs,
            allowedKinds: [.image, .model],
            workspaceOpt: workspaceOpt,
            windowOpt: windowOpt ?? windowOverride,
            surfaceOpt: surfaceOpt,
            directionOpt: directionOpt,
            client: client,
            jsonOutput: jsonOutput,
            idFormat: idFormat
        )
    }

    /// `programa open <path>`: Markdown opens in the Markdown panel, images and 3D models in the
    /// asset panel. Any other extension is an error.
    func runOpenCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowOverride: String? = nil
    ) throws {
        let (workspaceOpt, argsAfterWorkspace) = parseOption(commandArgs, name: "--workspace")
        let (windowOpt, argsAfterWindow) = parseOption(argsAfterWorkspace, name: "--window")
        let (surfaceOpt, argsAfterSurface) = parseOption(argsAfterWindow, name: "--surface")
        let (directionOpt, positionals) = parseOption(argsAfterSurface, name: "--direction")

        try runPanelOpen(
            command: "open",
            positionals: positionals,
            allowedKinds: [.markdown, .image, .model],
            workspaceOpt: workspaceOpt,
            windowOpt: windowOpt ?? windowOverride,
            surfaceOpt: surfaceOpt,
            directionOpt: directionOpt,
            client: client,
            jsonOutput: jsonOutput,
            idFormat: idFormat
        )
    }

    private func runPanelOpen(
        command: String,
        positionals: [String],
        allowedKinds: [PanelFileKind],
        workspaceOpt: String?,
        windowOpt: String?,
        surfaceOpt: String?,
        directionOpt: String?,
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        let usage = "Usage: programa \(command) <path> \(Self.openOptionsUsage)"
        guard let rawPath = positionals.first, !rawPath.isEmpty, !rawPath.hasPrefix("-") else {
            if let flag = positionals.first, flag.hasPrefix("-") {
                throw CLIError(message: "\(command): unknown flag '\(flag)'. \(usage)")
            }
            throw CLIError(message: "\(command) requires a file path. \(usage)")
        }
        let trailingArgs = Array(positionals.dropFirst())
        if let unknownFlag = trailingArgs.first(where: { $0.hasPrefix("-") }) {
            throw CLIError(message: "\(command): unknown flag '\(unknownFlag)'. \(usage)")
        }
        if let extraArg = trailingArgs.first {
            throw CLIError(message: "\(command): unexpected argument '\(extraArg)'. \(usage)")
        }

        let kind = try Self.panelFileKind(of: rawPath, command: command, allowedKinds: allowedKinds)

        let direction = (directionOpt ?? "right").lowercased()
        guard Self.validOpenDirections.contains(direction) else {
            throw CLIError(
                message: "\(command): invalid direction '\(directionOpt ?? direction)'. Expected one of: left, right, up, down"
            )
        }

        let absolutePath = resolvePath(rawPath)

        var params: [String: Any] = ["path": absolutePath, "direction": direction]
        if let surfaceRaw = surfaceOpt {
            if let surface = try normalizeSurfaceHandle(surfaceRaw, client: client) {
                params["surface_id"] = surface
            }
        }
        let workspaceRaw = workspaceOpt ?? (windowOpt == nil ? ProcessInfo.processInfo.environment["PROGRAMA_WORKSPACE_ID"] : nil)
        if let workspaceRaw {
            if let workspace = try normalizeWorkspaceHandle(workspaceRaw, client: client) {
                params["workspace_id"] = workspace
            }
        }
        if let windowRaw = windowOpt {
            if let window = try normalizeWindowHandle(windowRaw, client: client) {
                params["window_id"] = window
            }
        }

        let method = kind == .markdown ? V2MethodNames.markdownOpen : V2MethodNames.assetOpen
        let payload = try client.sendV2(method: method, params: params)

        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
        } else {
            let surfaceText = formatHandle(payload, kind: "surface", idFormat: idFormat) ?? "unknown"
            let paneText = formatHandle(payload, kind: "pane", idFormat: idFormat) ?? "unknown"
            let filePath = (payload["path"] as? String) ?? absolutePath
            print("OK surface=\(surfaceText) pane=\(paneText) path=\(filePath)")
        }
    }

    /// The panel kind for `path`, or a usage error naming every supported extension.
    static func panelFileKind(of path: String, command: String, allowedKinds: [PanelFileKind]) throws -> PanelFileKind {
        if let kind = PanelFileKind(path: path), allowedKinds.contains(kind) {
            return kind
        }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let extDisplay = ext.isEmpty ? "(none)" : ".\(ext)"
        var lines: [String] = []
        if allowedKinds.contains(.markdown) {
            lines.append("Markdown: \(PanelFileKind.dottedList(PanelFileKind.markdownExtensions))")
        }
        lines.append("Images: \(PanelFileKind.dottedList(PanelFileKind.imageExtensions))")
        lines.append("3D models: \(PanelFileKind.dottedList(PanelFileKind.modelExtensions))")
        throw CLIError(
            message: "\(command): unsupported file format '\(extDisplay)'. Supported formats:\n  "
                + lines.joined(separator: "\n  ")
        )
    }

    func modelSubcommandUsage(_ command: String) -> String? {
        switch command {
        case "model":
            return """
            Usage: programa model open <path> [options]
                   programa model <path>       (shorthand for 'open')

            Open a 3D model or an image in the asset preview panel with live file watching.
            Supported 3D formats: \(PanelFileKind.dottedList(PanelFileKind.modelExtensions)).
            Supported images: \(PanelFileKind.dottedList(PanelFileKind.imageExtensions)).

            Options:
              --workspace <id|ref>         Target workspace (default: $PROGRAMA_WORKSPACE_ID)
              --surface <id|ref>           Source surface to split from (default: focused surface)
              --window <id|ref>            Target window
              --direction <left|right|up|down>  Split direction (default: right)

            Examples:
              programa model open scene.glb
              programa model ~/assets/character.gltf
              programa model open ./parts/bracket.stl --workspace workspace:2
              programa model open mesh.obj --direction down
              programa model open print.3mf
            """
        case "open":
            return """
            Usage: programa open <path> [options]

            Open a file in the Programa panel that previews it, split beside the current surface,
            with live file watching:
              Markdown:  \(PanelFileKind.dottedList(PanelFileKind.markdownExtensions)) (Markdown panel)
              Images:    \(PanelFileKind.dottedList(PanelFileKind.imageExtensions)) (asset panel)
              3D models: \(PanelFileKind.dottedList(PanelFileKind.modelExtensions)) (asset panel)
            Any other extension is an error.

            Options:
              --workspace <id|ref>         Target workspace (default: $PROGRAMA_WORKSPACE_ID)
              --surface <id|ref>           Source surface to split from (default: focused surface)
              --window <id|ref>            Target window
              --direction <left|right|up|down>  Split direction (default: right)

            Examples:
              programa open README.md --workspace workspace:2
              programa open screenshot.png --workspace workspace:2
              programa open ./parts/bracket.stl --direction down
            """
        default:
            return nil
        }
    }
}
