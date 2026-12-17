import Foundation

private struct ContextSocketSection: Encodable {
    let socketPath: String
    let reachable: Bool
    let protocolVersion: String
    let envVar: String
    let diagnosticCommand: String
    let methods: [String]
}

private struct ContextWorkspaceSummary: Encodable {
    let ref: String
    let id: String
    let title: String
    let selected: Bool
}

private struct ContextSurfaceSummary: Encodable {
    let ref: String
    let id: String
    let title: String
    let selected: Bool
}

private struct ContextSurfacesSection: Encodable {
    let insidePrograma: Bool
    let workspaceId: String
    let surfaceId: String
    let liveWorkspaces: [ContextWorkspaceSummary]
    let liveSurfaces: [ContextSurfaceSummary]
    let commands: [String]
}

private struct ContextWorktreesSection: Encodable {
    let root: String
    let commands: [String]
    let guidance: String
}

private struct ContextSeatSummary: Encodable {
    let id: String
    let status: String
    let taskId: String
    let surfaceId: String
    let title: String
}

private struct ContextUltronSeatsSection: Encodable {
    let states: [String]
    let taskQueueFile: String
    let v2Methods: [String]
    let activeSeats: [ContextSeatSummary]
    let eventEnvelopeFields: [String]
    let eventStreamCommand: String
    let sseEndpoint: String
}

private struct ContextHooksSection: Encodable {
    let mode: String
    let hookCommands: [String]
    let v2Method: String
    let installCommands: [String]
    let failOpen: String
}

private struct ContextRecoverySection: Encodable {
    let steps: [String]
}

private struct ContextPayload: Encodable {
    let app: String
    let version: String
    let socket: ContextSocketSection
    let surfaces: ContextSurfacesSection
    let worktrees: ContextWorktreesSection
    let ultronSeats: ContextUltronSeatsSection
    let hooks: ContextHooksSection
    let recovery: ContextRecoverySection
}

extension ProgramaCLI {
    func contextDescriptors() -> [CommandDescriptor] {
        [
            CommandDescriptor(
                names: ["context"],
                helpLines: ["context [--json]"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa context [--json]

                Print a compact, built-in agent self-reference covering Programa's socket API,
                surfaces/workspaces, worktrees, Ultron seats and task queue, hooks, and recovery steps.

                Enriches the output with live workspace, surface, and Ultron seat data when the
                Programa socket is reachable; falls back gracefully to static reference + environment
                variables when offline.

                Flags:
                  --json    Print structured JSON instead of Markdown

                Examples:
                  programa context
                  programa context --json
                """,
                grammar: CLIArgumentGrammar(booleanOptions: ["json"]),
                execute: nil
            ),
        ]
    }

    func runContext(
        commandArgs: [String],
        socketPath: String,
        explicitPassword: String?,
        jsonOutput: Bool
    ) throws {
        let emitJSON = jsonOutput || hasFlag(commandArgs, name: "--json")
        let cliVersion = resolvedVersionInfo()["CFBundleShortVersionString"] ?? versionSummary()
        let env = ProcessInfo.processInfo.environment
        let workspaceId = env["PROGRAMA_WORKSPACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let surfaceId = env["PROGRAMA_SURFACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let insidePrograma = !workspaceId.isEmpty || !surfaceId.isEmpty
        let worktreesRoot = Self.integrationExpandTilde("~/.programa/worktrees")

        let probeTimeout: TimeInterval = 1.5
        var socketReachable = false
        var liveWorkspaces: [ContextWorkspaceSummary] = []
        var liveSurfaces: [ContextSurfaceSummary] = []
        var liveSeats: [ContextSeatSummary] = []
        var discoveredSSEUrl = "/events"

        let client = SocketClient(path: socketPath)
        defer { client.close() }

        if (try? client.connect()) != nil,
           (try? authenticateClientIfNeeded(client, explicitPassword: explicitPassword, socketPath: socketPath)) != nil,
           (try? client.sendV2(method: V2MethodNames.systemPing, receiveTimeout: probeTimeout)) != nil {
            socketReachable = true

            if let capabilities = try? client.sendV2(method: V2MethodNames.systemCapabilities, receiveTimeout: probeTimeout),
               let sseUrl = Self.extractSSEUrl(from: capabilities) {
                discoveredSSEUrl = sseUrl
            }

            if let wsResponse = try? client.sendV2(method: V2MethodNames.workspaceList, receiveTimeout: probeTimeout),
               let workspaces = wsResponse["workspaces"] as? [[String: Any]] {
                liveWorkspaces = workspaces.map { ws in
                    ContextWorkspaceSummary(
                        ref: (ws["ref"] as? String) ?? "",
                        id: (ws["id"] as? String) ?? "",
                        title: (ws["title"] as? String) ?? "",
                        selected: (ws["selected"] as? Bool) ?? false
                    )
                }
            }

            var surfaceParams: [String: Any] = [:]
            if !workspaceId.isEmpty {
                surfaceParams["workspace_id"] = workspaceId
            }
            if let surfResponse = try? client.sendV2(method: V2MethodNames.surfaceList, params: surfaceParams, receiveTimeout: probeTimeout),
               let surfaces = surfResponse["surfaces"] as? [[String: Any]] {
                liveSurfaces = surfaces.map { s in
                    ContextSurfaceSummary(
                        ref: (s["ref"] as? String) ?? "",
                        id: (s["id"] as? String) ?? "",
                        title: (s["title"] as? String) ?? "",
                        selected: (s["selected"] as? Bool) ?? false
                    )
                }
            }

            if let seatsResponse = try? client.sendV2(method: V2MethodNames.ultronSeatsList, receiveTimeout: probeTimeout),
               let seats = seatsResponse["seats"] as? [[String: Any]] {
                liveSeats = seats.map { seat in
                    ContextSeatSummary(
                        id: (seat["id"] as? String) ?? (seat["seat_id"] as? String) ?? (seat["seatName"] as? String) ?? "",
                        status: (seat["status"] as? String) ?? (seat["state"] as? String) ?? "",
                        taskId: (seat["task_id"] as? String) ?? (seat["taskId"] as? String) ?? "",
                        surfaceId: (seat["surface_id"] as? String) ?? (seat["surfaceId"] as? String) ?? "",
                        title: (seat["title"] as? String) ?? (seat["seatName"] as? String) ?? ""
                    )
                }
            }
        }

        let payload = ContextPayload(
            app: "programa",
            version: cliVersion,
            socket: ContextSocketSection(
                socketPath: socketPath,
                reachable: socketReachable,
                protocolVersion: "v2 JSON-RPC (newline-delimited {\"id\",\"method\",\"params\"})",
                envVar: "PROGRAMA_SOCKET_PATH",
                diagnosticCommand: "programa doctor --json",
                methods: ["system.ping", "system.identify", "system.capabilities"]
            ),
            surfaces: ContextSurfacesSection(
                insidePrograma: insidePrograma,
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                liveWorkspaces: liveWorkspaces,
                liveSurfaces: liveSurfaces,
                commands: [
                    "programa list-workspaces",
                    "programa surface list",
                    "programa read-screen",
                    "programa send",
                    "programa wait-surface",
                ]
            ),
            worktrees: ContextWorktreesSection(
                root: worktreesRoot,
                commands: [
                    "programa worktree create <branch>",
                    "programa worktree list",
                    "programa worktree remove <branch|path>",
                ],
                guidance: "Isolate parallel agent branches in dedicated git worktrees under ~/.programa/worktrees so concurrent edits never collide."
            ),
            ultronSeats: ContextUltronSeatsSection(
                states: ["working", "waiting_for_human", "blocked", "done", "failed"],
                taskQueueFile: "ultron-tasks.sqlite",
                v2Methods: [
                    "ultron.dispatch",
                    "ultron.tasks.create",
                    "ultron.tasks.list",
                    "ultron.tasks.update",
                    "ultron.seats.list",
                    "ultron.seat.report",
                    "ultron.hook.activity",
                ],
                activeSeats: liveSeats,
                eventEnvelopeFields: ["id", "source", "kind", "ts", "taskId", "status", "title", "body", "links"],
                eventStreamCommand: "programa watch-events --envelope [--format sse] | dispatch: programa ultron enqueue / programa://dispatch",
                sseEndpoint: discoveredSSEUrl
            ),
            hooks: ContextHooksSection(
                mode: "metadata-only activity hooks",
                hookCommands: ["claude-hook", "codex-hook", "opencode-hook"],
                v2Method: "ultron.hook.activity",
                installCommands: [
                    "programa claude install-integration",
                    "programa codex install-integration",
                    "programa opencode install-integration",
                ],
                failOpen: "Hooks fail open (return {} and exit 0) when run outside Programa or when the socket is unreachable."
            ),
            recovery: ContextRecoverySection(
                steps: [
                    "Run `programa doctor --json` to verify socket connectivity, task queue, SSE server, hooks, and worktrees root.",
                    "After a `{\"event\":\"dropped\"}` gap on event streams, re-sync state with `programa list-workspaces` and `ultron.tasks.list`.",
                    "After an app restart, resume in-flight work from the durable SQLite task queue (`ultron-tasks.sqlite`) via `ultron.tasks.list`.",
                    "Unblock `waiting_for_human` or `blocked` seats by sending input with `programa send` or updating seat state via `ultron.seat.report`.",
                ]
            )
        )

        if emitJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(payload)
            print(String(decoding: data, as: UTF8.self))
            return
        }

        print(Self.renderContextMarkdown(payload))
    }

    private static func renderContextMarkdown(_ p: ContextPayload) -> String {
        var lines: [String] = []
        lines.append("# Programa Agent Context")
        lines.append("")
        lines.append("App: `\(p.app)` v\(p.version) · Socket: `\(p.socket.socketPath)` (\(p.socket.reachable ? "reachable" : "offline"))")
        lines.append("")

        lines.append("## 1. Socket")
        lines.append("- Path: `\(p.socket.socketPath)` (override via `\(p.socket.envVar)` or `--socket <path>`)")
        lines.append("- Protocol: \(p.socket.protocolVersion)")
        lines.append("- Diagnostics: `\(p.socket.diagnosticCommand)`")
        lines.append("- Core methods: `\(p.socket.methods.joined(separator: "`, `"))`")
        lines.append("")

        lines.append("## 2. Surfaces & Workspaces")
        lines.append("- Inside Programa: `\(p.surfaces.insidePrograma)`")
        lines.append("- `PROGRAMA_WORKSPACE_ID`: `\(p.surfaces.workspaceId.isEmpty ? "(unset)" : p.surfaces.workspaceId)`")
        lines.append("- `PROGRAMA_SURFACE_ID`: `\(p.surfaces.surfaceId.isEmpty ? "(unset)" : p.surfaces.surfaceId)`")
        if !p.surfaces.liveWorkspaces.isEmpty {
            let wsSummary = p.surfaces.liveWorkspaces.map { ws in
                let label = ws.ref.isEmpty ? ws.id : ws.ref
                let star = ws.selected ? "*" : ""
                let title = ws.title.isEmpty ? "" : " (\(ws.title))"
                return "`\(label)\(star)`\(title)"
            }.joined(separator: ", ")
            lines.append("- Live workspaces (\(p.surfaces.liveWorkspaces.count)): \(wsSummary)")
        }
        if !p.surfaces.liveSurfaces.isEmpty {
            let surfSummary = p.surfaces.liveSurfaces.map { s in
                let label = s.ref.isEmpty ? s.id : s.ref
                let star = s.selected ? "*" : ""
                let title = s.title.isEmpty ? "" : " (\(s.title))"
                return "`\(label)\(star)`\(title)"
            }.joined(separator: ", ")
            lines.append("- Live surfaces (\(p.surfaces.liveSurfaces.count)): \(surfSummary)")
        }
        lines.append("- Key commands: `\(p.surfaces.commands.joined(separator: "`, `"))`")
        lines.append("")

        lines.append("## 3. Worktrees")
        lines.append("- Root: `\(p.worktrees.root)`")
        lines.append("- Commands: `\(p.worktrees.commands.joined(separator: "`, `"))`")
        lines.append("- \(p.worktrees.guidance)")
        lines.append("")

        lines.append("## 4. Ultron Seats & Task Queue")
        lines.append("- Explicit states: `\(p.ultronSeats.states.joined(separator: " | "))`")
        lines.append("- Durable queue: `\(p.ultronSeats.taskQueueFile)`")
        lines.append("- v2 methods: `\(p.ultronSeats.v2Methods.joined(separator: "`, `"))`")
        if !p.ultronSeats.activeSeats.isEmpty {
            let seatSummary = p.ultronSeats.activeSeats.map { seat in
                let label = seat.id.isEmpty ? seat.surfaceId : seat.id
                let state = seat.status.isEmpty ? "unknown" : seat.status
                return "`\(label)` [\(state)]"
            }.joined(separator: ", ")
            lines.append("- Live active seats (\(p.ultronSeats.activeSeats.count)): \(seatSummary)")
        } else {
            lines.append("- Live active seats: 0")
        }
        lines.append("- Event envelope: `{\(p.ultronSeats.eventEnvelopeFields.joined(separator: ", "))}`")
        lines.append("- Stream: `\(p.ultronSeats.eventStreamCommand)` and local SSE `\(p.ultronSeats.sseEndpoint)`")
        lines.append("")

        lines.append("## 5. Hooks")
        lines.append("- Model: \(p.hooks.mode) (`\(p.hooks.hookCommands.joined(separator: "`, `"))` -> `\(p.hooks.v2Method)`)")
        lines.append("- Installers: `\(p.hooks.installCommands.joined(separator: "`, `"))`")
        lines.append("- Fail-open: \(p.hooks.failOpen)")
        lines.append("")

        lines.append("## 6. Recovery")
        for step in p.recovery.steps {
            lines.append("- \(step)")
        }

        return lines.joined(separator: "\n")
    }
}
