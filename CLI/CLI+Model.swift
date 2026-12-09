import Foundation
import Darwin

extension ProgramaCLI {
    // MARK: - 3D Model Commands

    private static let supportedModelExtensions: [String] = ["glb", "gltf", "stl", "obj", "3mf", "usdz"]
    private static let validModelDirections: [String] = ["left", "right", "up", "down"]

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
                throw CLIError(
                    message:
                        "model open: unknown flag '\(first)'. Usage: programa model open <path> [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--direction right|down|left|up]"
                )
            } else if let first = args.first, looksLikePath(first) || first.contains(".") {
                subArgs = args
            } else if let first = args.first {
                throw CLIError(message: "Unknown model subcommand: \(first). Usage: programa model open <path>")
            } else {
                subArgs = []
            }
        }

        guard let rawPath = subArgs.first, !rawPath.isEmpty else {
            throw CLIError(message: "model open requires a file path. Usage: programa model open <path>")
        }
        let trailingArgs = Array(subArgs.dropFirst())
        if let unknownFlag = trailingArgs.first(where: { $0.hasPrefix("-") }) {
            throw CLIError(
                message:
                    "model open: unknown flag '\(unknownFlag)'. Usage: programa model open <path> [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--direction right|down|left|up]"
            )
        }
        if let extraArg = trailingArgs.first {
            throw CLIError(
                message:
                    "model open: unexpected argument '\(extraArg)'. Usage: programa model open <path> [--workspace <id|ref|index>] [--surface <id|ref|index>] [--window <id|ref|index>] [--direction right|down|left|up]"
            )
        }

        let ext = URL(fileURLWithPath: rawPath).pathExtension.lowercased()
        guard Self.supportedModelExtensions.contains(ext) else {
            let extDisplay = ext.isEmpty ? "(none)" : ".\(ext)"
            let supportedList = Self.supportedModelExtensions.map { ".\($0)" }.joined(separator: ", ")
            throw CLIError(
                message:
                    "model open: unsupported file format '\(extDisplay)'. Supported 3D formats: \(supportedList)"
            )
        }

        let direction = (directionOpt ?? "right").lowercased()
        guard Self.validModelDirections.contains(direction) else {
            throw CLIError(
                message:
                    "model open: invalid direction '\(directionOpt ?? direction)'. Expected one of: left, right, up, down"
            )
        }

        let absolutePath = resolvePath(rawPath)

        var params: [String: Any] = ["path": absolutePath, "direction": direction]
        if let surfaceRaw = surfaceOpt {
            if let surface = try normalizeSurfaceHandle(surfaceRaw, client: client) {
                params["surface_id"] = surface
            }
        }
        let effectiveWindow = windowOpt ?? windowOverride
        let workspaceRaw = workspaceOpt ?? (effectiveWindow == nil ? ProcessInfo.processInfo.environment["PROGRAMA_WORKSPACE_ID"] : nil)
        if let workspaceRaw {
            if let workspace = try normalizeWorkspaceHandle(workspaceRaw, client: client) {
                params["workspace_id"] = workspace
            }
        }
        if let windowRaw = effectiveWindow {
            if let window = try normalizeWindowHandle(windowRaw, client: client) {
                params["window_id"] = window
            }
        }

        let payload = try client.sendV2(method: "model.open", params: params)

        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
        } else {
            let surfaceText = formatHandle(payload, kind: "surface", idFormat: idFormat) ?? "unknown"
            let paneText = formatHandle(payload, kind: "pane", idFormat: idFormat) ?? "unknown"
            let filePath = (payload["path"] as? String) ?? absolutePath
            print("OK surface=\(surfaceText) pane=\(paneText) path=\(filePath)")
        }
    }

    func modelSubcommandUsage(_ command: String) -> String? {
        switch command {
        case "model":
            return """
            Usage: programa model open <path> [options]
                   programa model <path>       (shorthand for 'open')

            Open a 3D model file in an interactive viewer panel with live file watching.
            Supported 3D formats: .glb, .gltf, .stl, .obj, .3mf.

            Options:
              --workspace <id|ref|index>   Target workspace (default: $PROGRAMA_WORKSPACE_ID)
              --surface <id|ref|index>     Source surface to split from (default: focused surface)
              --window <id|ref|index>      Target window
              --direction <left|right|up|down>  Split direction (default: right)

            Examples:
              programa model open scene.glb
              programa model ~/assets/character.gltf
              programa model open ./parts/bracket.stl --workspace 0
              programa model open mesh.obj --direction down
              programa model open print.3mf
            """
        default:
            return nil
        }
    }
}
