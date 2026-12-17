import Darwin
import Foundation

extension ProgramaCLI {
    private static let ultronValidStates: Set<String> = [
        "working",
        "waiting_for_human",
        "blocked",
        "done",
        "failed",
    ]
    private static let ultronReceiptValidKinds: Set<String> = [
        "build",
        "test",
        "browsee",
        "ax",
        "ci",
        "command",
    ]
    private static let ultronReceiptValidVerdicts: Set<String> = [
        "pass",
        "fail",
        "cannot_tell",
    ]

    private static let ultronDispatchMethod = "ultron.dispatch"
    private static let ultronTasksListMethod = "ultron.tasks.list"
    private static let ultronTasksUpdateMethod = "ultron.tasks.update"
    private static let ultronSeatsListMethod = "ultron.seats.list"

    func ultronDescriptors() -> [CommandDescriptor] {
        let valueOptions: Set<String> = [
            "title", "body", "source", "slack", "linear", "link",
            "repo", "seat", "provider", "payload", "id",
            "state", "limit", "detail",
            "workspace", "surface", "trace", "kind", "verdict",
            "exit-code", "command", "artifact", "summary",
            "heading", "note", "timestamp",
        ]
        let booleanOptions: Set<String> = [
            "stdin", "json", "include-terminal",
        ]
        return [
            CommandDescriptor(
                names: ["ultron"],
                helpLines: [
                    "ultron <enqueue|dispatch|list|update|seats|receipt|memory> [flags]",
                ],
                connectionPolicy: .socket,
                argumentContract: .registered,
                detailedUsage: """
                Usage: programa ultron <subcommand> [flags]

                Subcommands:
                  enqueue --title <title> [--body <body>] [--source <source>]
                          [--slack <url>] [--linear <url>] [--link key=value]
                          [--repo <name>] [--seat <name>] [--provider <name>]
                          [--id <id>] [--payload <json>] [--stdin] [--json]
                      Enqueue a work item into the durable Ultron task queue and emit
                      its shared event envelope.

                  dispatch --title <title> [--body <body>] [--source <source>]
                           [--slack <url>] [--linear <url>] [--link key=value]
                           [--repo <name>] [--seat <name>] [--provider <name>]
                           [--id <id>] [--payload <json>] [--stdin] [--json]
                      Alias for enqueue, designed for Mesinyer and external dispatchers
                      accepting {title, body, source, links: {slack?, linear?}} via
                      CLI flags, --payload <json>, or --stdin. Flags override JSON fields.

                  list [--state working|waiting_for_human|blocked|done|failed]
                       [--seat <name>] [--limit N] [--json]
                      List tasks in the durable Ultron task queue.

                  update <task_id> --state <state> [--detail <text>]
                         [--source <src>] [--json]
                      Transition an Ultron task to a new explicit state.

                  seats [--include-terminal] [--json]
                      List Ultron seats and their explicit states.

                  receipt record [--workspace <uuid>] [--surface <uuid>] [--trace <uuid>]
                                 --kind <build|test|browsee|ax|ci|command>
                                 [--verdict <pass|fail|cannot_tell>] [--exit-code <int>]
                                 [--command <str>] [--artifact <path>] --summary <text> [--json]
                      Attach a verification proof receipt to an Ultron turn trace.
                      Defaults --workspace from $PROGRAMA_WORKSPACE_ID and --surface
                      from $PROGRAMA_SURFACE_ID when run inside a Programa surface.

                  receipt list [--workspace <uuid>] [--surface <uuid>] [--limit <n>] [--json]
                      List recent Ultron turn traces with their proof verdicts and receipts.

                  memory show [--json]
                      Show SOUL.md (user-owned, read-only) and BODY.md (agent-owned living
                      memory) paths and contents.

                  memory recall <query> [--limit <n>] [--json]
                      Search BODY.md operational memory by keyword (1-25 hits, default 6).

                  memory append --heading <heading> --note <note> [--timestamp <iso8601>] [--json]
                      Atomically append a dated operational note to BODY.md (never modifies SOUL.md).

                  memory path [--json]
                      Print the resolved directory, SOUL.md, and BODY.md paths.

                Examples:
                  programa ultron enqueue --title "Fix CI" --repo programa --linear https://linear.app/...
                  echo '{"title":"Triage thread","source":"mesinyer","links":{"slack":"https://..."}}' | programa ultron dispatch --stdin --json
                  programa ultron list --state working --limit 20
                  programa ultron update task-001 --state done --detail "Merged PR"
                  programa ultron seats --include-terminal
                  programa ultron receipt record --workspace 22222222-2222-2222-2222-222222222222 --kind test --exit-code 0 --command "cargo test" --summary "42 tests passed"
                  programa ultron receipt list --limit 10
                  programa ultron memory show
                  programa ultron memory recall "release pipeline" --limit 5
                  programa ultron memory append --heading "Release Pipeline" --note "Run check-structural-budgets before push."
                  programa ultron memory path --json
                """,
                grammar: CLIArgumentGrammar(
                    valueOptions: valueOptions,
                    repeatableValueOptions: ["link"],
                    booleanOptions: booleanOptions,
                    minPositionals: 1,
                    maxPositionals: nil,
                    validate: { _, parsed in
                        try self.validateUltronArguments(
                            positionals: parsed.positional,
                            options: parsed.options
                        )
                    }
                ),
                execute: { ctx in
                    try self.runUltronCommand(
                        ctx: ctx,
                        valueOptions: valueOptions,
                        booleanOptions: booleanOptions
                    )
                }
            ),
        ]
    }

    private func validateUltronArguments(
        positionals: [String],
        options: [String: String]
    ) throws {
        guard let subcommand = positionals.first else {
            throw CLIError(message: "ultron requires a subcommand (enqueue, dispatch, list, update, seats, receipt, memory)")
        }

        if subcommand == "receipt" {
            try validateUltronReceiptArguments(positionals: positionals, options: options)
            return
        }
        if subcommand == "memory" {
            try validateUltronMemoryArguments(positionals: positionals, options: options)
            return
        }

        let allowedOptions: Set<String>
        switch subcommand {
        case "enqueue", "dispatch":
            allowedOptions = [
                "title", "body", "source", "slack", "linear", "link",
                "repo", "seat", "provider", "payload", "id", "stdin", "json",
            ]
        case "list":
            allowedOptions = ["state", "seat", "limit", "json"]
        case "update":
            allowedOptions = ["state", "detail", "source", "json"]
        case "seats":
            allowedOptions = ["include-terminal", "json"]
        default:
            throw CLIError(message: "ultron: unknown subcommand '\(subcommand)' (expected enqueue, dispatch, list, update, seats, receipt, memory)")
        }

        if let invalid = options.keys.sorted().first(where: { !allowedOptions.contains($0) }) {
            throw CLIError(message: "ultron \(subcommand): unexpected option --\(invalid)")
        }

        switch subcommand {
        case "enqueue", "dispatch":
            guard positionals.count == 1 else {
                throw CLIError(message: "ultron \(subcommand) takes no positional arguments")
            }
            if options["payload"] != nil && options["stdin"] != nil {
                throw CLIError(message: "ultron \(subcommand): cannot pass both --payload and --stdin")
            }
            if let link = options["link"] {
                _ = try Self.parseUltronLinkPair(link)
            }
            if let rawPayload = options["payload"] {
                let payloadDict = try Self.parseUltronJSONPayload(rawPayload, sourceName: "--payload")
                let mergedTitle = Self.nonEmptyTrimmed(options["title"])
                    ?? Self.nonEmptyTrimmed(payloadDict["title"] as? String)
                if mergedTitle == nil {
                    throw CLIError(message: "ultron \(subcommand): title is required (via --title or JSON payload)")
                }
            } else if options["stdin"] == nil {
                if Self.nonEmptyTrimmed(options["title"]) == nil {
                    throw CLIError(message: "ultron \(subcommand): --title is required (or pass --payload <json> / --stdin)")
                }
            }

        case "list":
            guard positionals.count == 1 else {
                throw CLIError(message: "ultron list takes no positional arguments")
            }
            if let state = options["state"] {
                try Self.validateUltronState(state, subcommand: "list")
            }
            if let rawLimit = options["limit"] {
                guard let limit = Int(rawLimit), (1...500).contains(limit) else {
                    throw CLIError(message: "ultron list: --limit must be an integer from 1 to 500")
                }
            }

        case "update":
            guard positionals.count == 2,
                  Self.nonEmptyTrimmed(positionals[1]) != nil else {
                throw CLIError(message: "ultron update requires <task_id>")
            }
            guard let state = options["state"] else {
                throw CLIError(message: "ultron update: --state is required")
            }
            try Self.validateUltronState(state, subcommand: "update")

        case "seats":
            guard positionals.count == 1 else {
                throw CLIError(message: "ultron seats takes no positional arguments")
            }

        default:
            break
        }
    }

    private func runUltronCommand(
        ctx: CommandContext,
        valueOptions: Set<String>,
        booleanOptions: Set<String>
    ) throws {
        let parsed = try preflightFlagArguments(
            ctx.commandArgs,
            command: "ultron",
            valueFlags: valueOptions,
            booleanFlags: booleanOptions,
            repeatableValueFlags: ["link"]
        )
        try validateUltronArguments(positionals: parsed.positional, options: parsed.options)

        let subcommand = parsed.positional[0]
        let emitJSON = ctx.jsonOutput || parsed.options["json"] != nil

        switch subcommand {
        case "enqueue", "dispatch":
            try runUltronDispatch(
                subcommand: subcommand,
                commandArgs: ctx.commandArgs,
                options: parsed.options,
                client: ctx.client,
                emitJSON: emitJSON
            )

        case "list":
            try runUltronList(
                options: parsed.options,
                client: ctx.client,
                emitJSON: emitJSON
            )

        case "update":
            try runUltronUpdate(
                taskId: parsed.positional[1].trimmingCharacters(in: .whitespacesAndNewlines),
                options: parsed.options,
                client: ctx.client,
                emitJSON: emitJSON
            )

        case "seats":
            try runUltronSeats(
                options: parsed.options,
                client: ctx.client,
                emitJSON: emitJSON
            )

        case "receipt":
            let action = parsed.positional[1]
            switch action {
            case "record":
                try runUltronReceiptRecord(
                    options: parsed.options,
                    client: ctx.client,
                    emitJSON: emitJSON
                )
            case "list":
                try runUltronReceiptList(
                    options: parsed.options,
                    client: ctx.client,
                    emitJSON: emitJSON
                )
            default:
                throw CLIError(message: "ultron receipt: unknown action '\(action)' (expected record, list)")
            }

        case "memory":
            try runUltronMemoryCommand(
                positionals: parsed.positional,
                options: parsed.options,
                emitJSON: emitJSON
            )

        default:
            throw CLIError(message: "ultron: unknown subcommand '\(subcommand)'")
        }
    }

    private func runUltronDispatch(
        subcommand: String,
        commandArgs: [String],
        options: [String: String],
        client: SocketClient,
        emitJSON: Bool
    ) throws {
        var jsonPayload: [String: Any] = [:]
        if let rawPayload = options["payload"] {
            jsonPayload = try Self.parseUltronJSONPayload(rawPayload, sourceName: "--payload")
        } else if options["stdin"] != nil {
            let stdinData = FileHandle.standardInput.readDataToEndOfFile()
            let stdinText = String(decoding: stdinData, as: UTF8.self)
            jsonPayload = try Self.parseUltronJSONPayload(stdinText, sourceName: "--stdin")
        }

        guard let title = Self.nonEmptyTrimmed(options["title"])
            ?? Self.nonEmptyTrimmed(jsonPayload["title"] as? String) else {
            throw CLIError(message: "ultron \(subcommand): title is required")
        }

        let body = Self.nonEmptyTrimmed(options["body"])
            ?? Self.nonEmptyTrimmed(jsonPayload["body"] as? String)
        let source = Self.nonEmptyTrimmed(options["source"])
            ?? Self.nonEmptyTrimmed(jsonPayload["source"] as? String)
        let repository = Self.nonEmptyTrimmed(options["repo"])
            ?? Self.nonEmptyTrimmed(jsonPayload["repository"] as? String)
            ?? Self.nonEmptyTrimmed(jsonPayload["repo"] as? String)
        let seatName = Self.nonEmptyTrimmed(options["seat"])
            ?? Self.nonEmptyTrimmed(jsonPayload["seat_name"] as? String)
            ?? Self.nonEmptyTrimmed(jsonPayload["seatName"] as? String)
        let provider = Self.nonEmptyTrimmed(options["provider"])
            ?? Self.nonEmptyTrimmed(jsonPayload["provider"] as? String)
        let explicitId = Self.nonEmptyTrimmed(options["id"])
            ?? Self.nonEmptyTrimmed(jsonPayload["id"] as? String)

        var links: [String: String] = [:]
        if let jsonLinks = jsonPayload["links"] as? [String: Any] {
            for (key, value) in jsonLinks {
                if let str = Self.nonEmptyTrimmed(value as? String) {
                    links[key] = str
                }
            }
        }
        let repeatedLinks = parseRepeatedOption(commandArgs, name: "--link").0
        for rawPair in repeatedLinks {
            let (key, value) = try Self.parseUltronLinkPair(rawPair)
            links[key] = value
        }
        if let slack = Self.nonEmptyTrimmed(options["slack"]) {
            links["slack"] = slack
        }
        if let linear = Self.nonEmptyTrimmed(options["linear"]) {
            links["linear"] = linear
        }

        var params: [String: Any] = ["title": title]
        if let body { params["body"] = body }
        if let source { params["source"] = source }
        if !links.isEmpty { params["links"] = links }
        if let repository { params["repository"] = repository }
        if let seatName { params["seat_name"] = seatName }
        if let provider { params["provider"] = provider }
        if let explicitId { params["id"] = explicitId }

        let response = try client.sendV2(method: Self.ultronDispatchMethod, params: params)
        if emitJSON {
            print(jsonString(response))
            return
        }

        let task = (response["task"] as? [String: Any]) ?? response
        let taskId = (task["id"] as? String) ?? (response["id"] as? String) ?? ""
        let state = (task["state"] as? String) ?? (task["status"] as? String) ?? "working"
        let returnedTitle = (task["title"] as? String) ?? title
        print("Enqueued task \(taskId) [\(state)]: \(returnedTitle)")
        if let sseUrl = Self.extractUltronSSEUrl(from: response) {
            print("  sse: \(sseUrl)")
        }
    }

    private func runUltronList(
        options: [String: String],
        client: SocketClient,
        emitJSON: Bool
    ) throws {
        var params: [String: Any] = [:]
        if let state = options["state"] {
            params["state"] = state
        }
        if let seat = Self.nonEmptyTrimmed(options["seat"]) {
            params["seat_name"] = seat
        }
        if let rawLimit = options["limit"], let limit = Int(rawLimit) {
            params["limit"] = limit
        }

        let response = try client.sendV2(method: Self.ultronTasksListMethod, params: params)
        if emitJSON {
            print(jsonString(response))
            return
        }

        let tasks = response["tasks"] as? [[String: Any]] ?? []
        if tasks.isEmpty {
            print("No Ultron tasks found.")
            return
        }
        for task in tasks {
            let id = (task["id"] as? String) ?? ""
            let state = (task["state"] as? String) ?? (task["status"] as? String) ?? ""
            let title = (task["title"] as? String) ?? ""
            let seat = Self.nonEmptyTrimmed((task["seatName"] as? String) ?? (task["seat_name"] as? String))
            let repo = Self.nonEmptyTrimmed(task["repository"] as? String)
            var meta: [String] = []
            if let seat { meta.append("seat=\(seat)") }
            if let repo { meta.append("repo=\(repo)") }
            let metaSuffix = meta.isEmpty ? "" : " (\(meta.joined(separator: ", ")))"
            print("\(id) [\(state)] \(title)\(metaSuffix)")
        }
    }

    private func runUltronUpdate(
        taskId: String,
        options: [String: String],
        client: SocketClient,
        emitJSON: Bool
    ) throws {
        guard let state = options["state"] else {
            throw CLIError(message: "ultron update: --state is required")
        }
        var params: [String: Any] = [
            "id": taskId,
            "state": state,
        ]
        if let detail = Self.nonEmptyTrimmed(options["detail"]) {
            params["detail"] = detail
        }
        if let source = Self.nonEmptyTrimmed(options["source"]) {
            params["source"] = source
        }

        let response = try client.sendV2(method: Self.ultronTasksUpdateMethod, params: params)
        if emitJSON {
            print(jsonString(response))
            return
        }

        let task = (response["task"] as? [String: Any]) ?? response
        let returnedId = (task["id"] as? String) ?? taskId
        let returnedState = (task["state"] as? String) ?? state
        let title = Self.nonEmptyTrimmed(task["title"] as? String)
        let detail = Self.nonEmptyTrimmed((task["statusDetail"] as? String) ?? (task["detail"] as? String))
        let titleSuffix = title.map { ": \($0)" } ?? ""
        print("Updated task \(returnedId) [\(returnedState)]\(titleSuffix)")
        if let detail {
            print("  detail: \(detail)")
        }
    }

    private func runUltronSeats(
        options: [String: String],
        client: SocketClient,
        emitJSON: Bool
    ) throws {
        let includeTerminal = options["include-terminal"] != nil
        let response = try client.sendV2(
            method: Self.ultronSeatsListMethod,
            params: ["include_terminal": includeTerminal]
        )
        if emitJSON {
            print(jsonString(response))
            return
        }

        let seats = response["seats"] as? [[String: Any]] ?? []
        if seats.isEmpty {
            print("No Ultron seats found.")
            return
        }
        for seat in seats {
            let seatName = (seat["seatName"] as? String) ?? (seat["seat_name"] as? String) ?? ""
            let state = (seat["state"] as? String) ?? ""
            let surfaceId = (seat["surfaceId"] as? String) ?? (seat["surface_id"] as? String) ?? ""
            var extras: [String] = []
            if !surfaceId.isEmpty { extras.append("surface=\(surfaceId)") }
            if let provider = Self.nonEmptyTrimmed(seat["provider"] as? String) {
                extras.append("provider=\(provider)")
            }
            if let taskId = Self.nonEmptyTrimmed((seat["taskId"] as? String) ?? (seat["task_id"] as? String)) {
                extras.append("task=\(taskId)")
            }
            if let detail = Self.nonEmptyTrimmed(seat["detail"] as? String) {
                extras.append("detail=\(detail)")
            }
            let suffix = extras.isEmpty ? "" : " (\(extras.joined(separator: ", ")))"
            print("\(seatName) [\(state)]\(suffix)")
        }
    }

    private func validateUltronReceiptArguments(
        positionals: [String],
        options: [String: String]
    ) throws {
        guard positionals.count >= 2 else {
            throw CLIError(message: "ultron receipt requires an action (record, list)")
        }
        guard positionals.count == 2 else {
            throw CLIError(message: "ultron receipt \(positionals[1]) takes no extra positional arguments")
        }

        let action = positionals[1]
        let allowedOptions: Set<String>
        switch action {
        case "record":
            allowedOptions = [
                "workspace", "surface", "trace", "kind", "verdict",
                "exit-code", "command", "artifact", "summary", "json",
            ]
        case "list":
            allowedOptions = ["workspace", "surface", "limit", "json"]
        default:
            throw CLIError(message: "ultron receipt: unknown action '\(action)' (expected record, list)")
        }

        if let invalid = options.keys.sorted().first(where: { !allowedOptions.contains($0) }) {
            throw CLIError(message: "ultron receipt \(action): unexpected option --\(invalid)")
        }

        switch action {
        case "record":
            let env = ProcessInfo.processInfo.environment
            let workspace = Self.nonEmptyTrimmed(options["workspace"])
                ?? Self.nonEmptyTrimmed(env["PROGRAMA_WORKSPACE_ID"])
            guard workspace != nil else {
                throw CLIError(
                    message: "ultron receipt record: --workspace is required outside a Programa surface (or set PROGRAMA_WORKSPACE_ID)"
                )
            }
            guard let rawKind = Self.nonEmptyTrimmed(options["kind"]) else {
                throw CLIError(message: "ultron receipt record: --kind is required (build, test, browsee, ax, ci, command)")
            }
            guard Self.ultronReceiptValidKinds.contains(rawKind.lowercased()) else {
                throw CLIError(
                    message: "ultron receipt record: invalid --kind '\(rawKind)' (expected: build, test, browsee, ax, ci, command)"
                )
            }
            guard let summary = Self.nonEmptyTrimmed(options["summary"]) else {
                throw CLIError(message: "ultron receipt record: --summary is required")
            }
            if summary.count > 2000 {
                throw CLIError(message: "ultron receipt record: --summary must be at most 2000 characters")
            }
            if let rawVerdict = options["verdict"] {
                let normalized = rawVerdict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard Self.ultronReceiptValidVerdicts.contains(normalized) else {
                    throw CLIError(
                        message: "ultron receipt record: invalid --verdict '\(rawVerdict)' (expected: pass, fail, cannot_tell)"
                    )
                }
            }
            if let rawExitCode = options["exit-code"] {
                guard Int(rawExitCode.trimmingCharacters(in: .whitespacesAndNewlines)) != nil else {
                    throw CLIError(message: "ultron receipt record: --exit-code must be an integer")
                }
            }
            if let rawTrace = options["trace"] {
                guard let trimmed = Self.nonEmptyTrimmed(rawTrace), UUID(uuidString: trimmed) != nil else {
                    throw CLIError(message: "ultron receipt record: --trace must be a valid UUID")
                }
            }
            if let command = Self.nonEmptyTrimmed(options["command"]), command.count > 1000 {
                throw CLIError(message: "ultron receipt record: --command must be at most 1000 characters")
            }
            if let artifact = Self.nonEmptyTrimmed(options["artifact"]), artifact.count > 1024 {
                throw CLIError(message: "ultron receipt record: --artifact must be at most 1024 characters")
            }

        case "list":
            if let rawLimit = options["limit"] {
                guard let limit = Int(rawLimit.trimmingCharacters(in: .whitespacesAndNewlines)),
                      (1...100).contains(limit) else {
                    throw CLIError(message: "ultron receipt list: --limit must be an integer from 1 to 100")
                }
            }

        default:
            break
        }
    }

    private func runUltronReceiptRecord(
        options: [String: String],
        client: SocketClient,
        emitJSON: Bool
    ) throws {
        let env = ProcessInfo.processInfo.environment
        let explicitWorkspace = Self.nonEmptyTrimmed(options["workspace"])
        let envWorkspace = Self.nonEmptyTrimmed(env["PROGRAMA_WORKSPACE_ID"])
        guard let workspaceId = explicitWorkspace ?? envWorkspace else {
            throw CLIError(
                message: "ultron receipt record: --workspace is required outside a Programa surface (or set PROGRAMA_WORKSPACE_ID)"
            )
        }

        let surfaceId: String?
        if let explicitSurface = Self.nonEmptyTrimmed(options["surface"]) {
            surfaceId = explicitSurface
        } else if explicitWorkspace == nil || explicitWorkspace?.caseInsensitiveCompare(envWorkspace ?? "") == .orderedSame {
            surfaceId = Self.nonEmptyTrimmed(env["PROGRAMA_SURFACE_ID"])
        } else {
            surfaceId = nil
        }

        guard let kind = Self.nonEmptyTrimmed(options["kind"])?.lowercased() else {
            throw CLIError(message: "ultron receipt record: --kind is required")
        }
        guard let summary = Self.nonEmptyTrimmed(options["summary"]) else {
            throw CLIError(message: "ultron receipt record: --summary is required")
        }

        var params: [String: Any] = [
            "workspace_id": workspaceId,
            "kind": kind,
            "summary": summary,
        ]
        if let surfaceId { params["surface_id"] = surfaceId }
        if let traceId = Self.nonEmptyTrimmed(options["trace"]) { params["trace_id"] = traceId }
        if let verdict = Self.nonEmptyTrimmed(options["verdict"])?.lowercased() { params["verdict"] = verdict }
        let exitCode: Int?
        if let rawExitCode = Self.nonEmptyTrimmed(options["exit-code"]), let parsed = Int(rawExitCode) {
            params["exit_code"] = parsed
            exitCode = parsed
        } else {
            exitCode = nil
        }
        let command = Self.nonEmptyTrimmed(options["command"])
        if let command { params["command"] = command }
        let artifactPath = Self.nonEmptyTrimmed(options["artifact"])
        if let artifactPath { params["artifact_path"] = artifactPath }

        let response = try client.sendV2(method: V2MethodNames.ultronReceiptRecord, params: params)
        if emitJSON {
            print(jsonString(response))
            return
        }

        let traceId = (response["trace_id"] as? String) ?? ""
        let effectiveVerdict = (response["proof_verdict"] as? String) ?? ""
        let receipt = response["receipt"] as? [String: Any]
        let receiptVerdict = (receipt?["verdict"] as? String) ?? effectiveVerdict
        let receiptCount = (response["receipt_count"] as? Int) ?? 0
        print("Recorded \(kind) receipt [\(receiptVerdict)] on trace \(traceId) (proof_verdict=\(effectiveVerdict), receipts=\(receiptCount))")
        print("  summary: \(summary)")
        if let command { print("  command: \(command)") }
        if let exitCode { print("  exit_code: \(exitCode)") }
        if let artifactPath { print("  artifact: \(artifactPath)") }
    }

    private func runUltronReceiptList(
        options: [String: String],
        client: SocketClient,
        emitJSON: Bool
    ) throws {
        var params: [String: Any] = [:]
        if let workspaceId = Self.nonEmptyTrimmed(options["workspace"]) {
            params["workspace_id"] = workspaceId
        }
        if let surfaceId = Self.nonEmptyTrimmed(options["surface"]) {
            params["surface_id"] = surfaceId
        }
        if let rawLimit = Self.nonEmptyTrimmed(options["limit"]), let limit = Int(rawLimit) {
            params["limit"] = limit
        }

        let response = try client.sendV2(method: V2MethodNames.ultronReceiptList, params: params)
        if emitJSON {
            print(jsonString(response))
            return
        }

        let traces = response["traces"] as? [[String: Any]] ?? []
        if traces.isEmpty {
            print("No Ultron turn traces found.")
            return
        }

        let header = Self.padColumn("TRACE_ID", width: 36)
            + "  " + Self.padColumn("STATUS", width: 10)
            + "  " + Self.padColumn("VERDICT", width: 11)
            + "  " + Self.padColumn("RECEIPTS", width: 8)
            + "  LATEST"
        print(header)
        for trace in traces {
            let traceId = (trace["trace_id"] as? String) ?? ""
            let status = (trace["status"] as? String) ?? ""
            let verdict = (trace["proof_verdict"] as? String) ?? "cannot_tell"
            let receipts = trace["receipts"] as? [[String: Any]] ?? []
            let latest: String
            if let last = receipts.last {
                let kind = (last["kind"] as? String) ?? ""
                let receiptVerdict = (last["verdict"] as? String) ?? ""
                let summary = Self.singleLineSummary((last["summary"] as? String) ?? "", maxChars: 72)
                latest = "[\(kind)/\(receiptVerdict)] \(summary)"
            } else if let summary = Self.nonEmptyTrimmed(trace["summary"] as? String) {
                latest = Self.singleLineSummary(summary, maxChars: 72)
            } else {
                latest = "-"
            }
            let row = Self.padColumn(traceId, width: 36)
                + "  " + Self.padColumn(status, width: 10)
                + "  " + Self.padColumn(verdict, width: 11)
                + "  " + Self.padColumn("\(receipts.count)", width: 8)
                + "  " + latest
            print(row)
        }
    }

    private static func padColumn(_ value: String, width: Int) -> String {
        if value.count >= width { return value }
        return value + String(repeating: " ", count: width - value.count)
    }

    private static func singleLineSummary(_ raw: String, maxChars: Int) -> String {
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxChars else { return collapsed }
        return String(collapsed.prefix(max(1, maxChars - 1))) + "…"
    }

    private static func validateUltronState(_ state: String, subcommand: String) throws {
        guard ultronValidStates.contains(state) else {
            throw CLIError(
                message: "ultron \(subcommand): invalid --state '\(state)' (expected: working, waiting_for_human, blocked, done, failed)"
            )
        }
    }

    private static func parseUltronLinkPair(_ raw: String) throws -> (String, String) {
        guard let eqIndex = raw.firstIndex(of: "=") else {
            throw CLIError(message: "ultron: --link must be formatted as key=value (got '\(raw)')")
        }
        let key = String(raw[..<eqIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let value = String(raw[raw.index(after: eqIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !value.isEmpty else {
            throw CLIError(message: "ultron: --link requires non-empty key and value (got '\(raw)')")
        }
        return (key, value)
    }

    private static func parseUltronJSONPayload(_ raw: String, sourceName: String) throws -> [String: Any] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            throw CLIError(message: "ultron: \(sourceName) must be a non-empty UTF-8 JSON object")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw CLIError(message: "ultron: invalid JSON in \(sourceName): \(error.localizedDescription)")
        }
        guard let dict = parsed as? [String: Any] else {
            throw CLIError(message: "ultron: \(sourceName) must be a JSON object")
        }
        return dict
    }

    private static func extractUltronSSEUrl(from payload: [String: Any]) -> String? {
        for key in ["sse_url", "sseUrl"] {
            if let value = nonEmptyTrimmed(payload[key] as? String) {
                return value
            }
        }
        if let sse = payload["sse"] as? [String: Any] {
            for key in ["url", "sse_url", "sseUrl"] {
                if let value = nonEmptyTrimmed(sse[key] as? String) {
                    return value
                }
            }
        }
        return nil
    }

    // MARK: - Ultron Memory (`SOUL.md` & `BODY.md`)

    private static let ultronMemoryDefaultLimit = 6
    private static let ultronMemoryMaxLimit = 25
    private static let ultronMemoryMaxHeadingChars = 200
    private static let ultronMemoryMaxHeadingBytes = 512
    private static let ultronMemoryMaxNoteBytes = 4_096
    private static let ultronMemoryMaxFileBytes = 32_768
    private static let ultronMemorySnippetMaxChars = 420
    private static let ultronMemoryIdentifierPunctuation = CharacterSet(charactersIn: "._-")

    private struct UltronMemorySection {
        let heading: String
        let body: String
    }

    private struct UltronMemoryHit {
        let heading: String
        let snippet: String
        let score: Int
    }

    private func validateUltronMemoryArguments(
        positionals: [String],
        options: [String: String]
    ) throws {
        guard positionals.count >= 2 else {
            throw CLIError(message: "ultron memory requires an action (show, recall, append, path)")
        }
        let action = positionals[1]
        let allowedOptions: Set<String>
        switch action {
        case "show", "path":
            allowedOptions = ["json"]
        case "recall":
            allowedOptions = ["limit", "json"]
        case "append":
            allowedOptions = ["heading", "note", "timestamp", "json"]
        default:
            throw CLIError(message: "ultron memory: unknown action '\(action)' (expected show, recall, append, path)")
        }

        if let invalid = options.keys.sorted().first(where: { !allowedOptions.contains($0) }) {
            throw CLIError(message: "ultron memory \(action): unexpected option --\(invalid)")
        }

        switch action {
        case "show", "path":
            guard positionals.count == 2 else {
                throw CLIError(message: "ultron memory \(action) takes no extra positional arguments")
            }

        case "recall":
            guard positionals.count >= 3 else {
                throw CLIError(message: "ultron memory recall requires <query>")
            }
            let query = positionals.dropFirst(2).joined(separator: " ")
            guard !Self.ultronMemoryNormalizedTerms(in: query).isEmpty else {
                throw CLIError(message: "ultron memory recall: query must contain at least one search term")
            }
            if let rawLimit = options["limit"] {
                guard let limit = Int(rawLimit.trimmingCharacters(in: .whitespacesAndNewlines)),
                      (1...Self.ultronMemoryMaxLimit).contains(limit) else {
                    throw CLIError(message: "ultron memory recall: --limit must be an integer from 1 to \(Self.ultronMemoryMaxLimit)")
                }
            }

        case "append":
            guard positionals.count == 2 else {
                throw CLIError(message: "ultron memory append takes no extra positional arguments")
            }
            guard let rawHeading = options["heading"] else {
                throw CLIError(message: "ultron memory append: --heading is required")
            }
            let cleanedHeading = Self.ultronMemorySanitizeHeading(rawHeading)
            guard !cleanedHeading.isEmpty else {
                throw CLIError(message: "ultron memory append: --heading must be non-empty")
            }
            guard cleanedHeading.count <= Self.ultronMemoryMaxHeadingChars,
                  cleanedHeading.utf8.count <= Self.ultronMemoryMaxHeadingBytes else {
                throw CLIError(message: "ultron memory append: --heading must be at most \(Self.ultronMemoryMaxHeadingChars) characters")
            }
            guard let rawNote = options["note"] else {
                throw CLIError(message: "ultron memory append: --note is required")
            }
            let cleanedNote = rawNote.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedNote.isEmpty else {
                throw CLIError(message: "ultron memory append: --note must be non-empty")
            }
            guard cleanedNote.utf8.count <= Self.ultronMemoryMaxNoteBytes else {
                throw CLIError(message: "ultron memory append: --note must be at most \(Self.ultronMemoryMaxNoteBytes) UTF-8 bytes")
            }
            if let rawTimestamp = options["timestamp"] {
                _ = try Self.ultronMemoryNormalizeTimestamp(rawTimestamp)
            }

        default:
            break
        }
    }

    private func runUltronMemoryCommand(
        positionals: [String],
        options: [String: String],
        emitJSON: Bool
    ) throws {
        let action = positionals[1]
        switch action {
        case "show":
            try runUltronMemoryShow(emitJSON: emitJSON)
        case "path":
            runUltronMemoryPath(emitJSON: emitJSON)
        case "recall":
            let query = positionals.dropFirst(2).joined(separator: " ")
            let limit: Int
            if let rawLimit = options["limit"],
               let parsed = Int(rawLimit.trimmingCharacters(in: .whitespacesAndNewlines)) {
                limit = parsed
            } else {
                limit = Self.ultronMemoryDefaultLimit
            }
            runUltronMemoryRecall(query: query, limit: limit, emitJSON: emitJSON)
        case "append":
            try runUltronMemoryAppend(options: options, emitJSON: emitJSON)
        default:
            throw CLIError(message: "ultron memory: unknown action '\(action)' (expected show, recall, append, path)")
        }
    }

    private static func ultronMemoryDirectory() -> URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !xdg.isEmpty {
            let expanded = NSString(string: xdg).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
                .appendingPathComponent("programa", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("programa", isDirectory: true)
    }

    private func runUltronMemoryPath(emitJSON: Bool) {
        let dir = Self.ultronMemoryDirectory()
        let soulURL = dir.appendingPathComponent("SOUL.md")
        let bodyURL = dir.appendingPathComponent("BODY.md")
        let soulExists = FileManager.default.fileExists(atPath: soulURL.path)
        let bodyExists = FileManager.default.fileExists(atPath: bodyURL.path)

        if emitJSON {
            print(jsonString([
                "directory": dir.path,
                "soul_path": soulURL.path,
                "soul_exists": soulExists,
                "body_path": bodyURL.path,
                "body_exists": bodyExists,
            ]))
            return
        }

        print("directory: \(dir.path)")
        print("SOUL.md:   \(soulURL.path) (\(soulExists ? "exists" : "missing"))")
        print("BODY.md:   \(bodyURL.path) (\(bodyExists ? "exists" : "missing"))")
    }

    private func runUltronMemoryShow(emitJSON: Bool) throws {
        let dir = Self.ultronMemoryDirectory()
        let soulURL = dir.appendingPathComponent("SOUL.md")
        let bodyURL = dir.appendingPathComponent("BODY.md")

        let soulInfo = try Self.ultronMemoryReadFile(at: soulURL)
        let bodyInfo = try Self.ultronMemoryReadFile(at: bodyURL)

        if emitJSON {
            print(jsonString([
                "directory": dir.path,
                "soul": [
                    "path": soulURL.path,
                    "exists": soulInfo.exists,
                    "bytes": soulInfo.bytes,
                    "content": soulInfo.content,
                ] as [String: Any],
                "body": [
                    "path": bodyURL.path,
                    "exists": bodyInfo.exists,
                    "bytes": bodyInfo.bytes,
                    "content": bodyInfo.content,
                ] as [String: Any],
            ]))
            return
        }

        print("== SOUL.md (user-owned, read-only) ==")
        print("path: \(soulURL.path)")
        if !soulInfo.exists {
            print("(not present)")
        } else if soulInfo.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            print("(empty)")
        } else {
            print(soulInfo.content)
        }
        print("")
        print("== BODY.md (agent-owned living memory) ==")
        print("path: \(bodyURL.path)")
        if !bodyInfo.exists {
            print("(not present)")
        } else if bodyInfo.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            print("(empty)")
        } else {
            print(bodyInfo.content)
        }
    }

    private func runUltronMemoryRecall(query: String, limit: Int, emitJSON: Bool) {
        let bodyURL = Self.ultronMemoryDirectory().appendingPathComponent("BODY.md")
        let hits = Self.ultronMemoryRecall(query: query, limit: limit, bodyURL: bodyURL)

        if emitJSON {
            print(jsonString([
                "query": query,
                "path": bodyURL.path,
                "results": hits.map { hit in
                    [
                        "heading": hit.heading,
                        "snippet": hit.snippet,
                        "score": hit.score,
                    ] as [String: Any]
                },
            ]))
            return
        }

        if hits.isEmpty {
            print("No matching memory entries found.")
            return
        }
        for (idx, hit) in hits.enumerated() {
            if idx > 0 { print("") }
            print("[\(hit.score)] \(hit.heading)")
            print(hit.snippet)
        }
    }

    private func runUltronMemoryAppend(options: [String: String], emitJSON: Bool) throws {
        guard let rawHeading = options["heading"] else {
            throw CLIError(message: "ultron memory append: --heading is required")
        }
        guard let rawNote = options["note"] else {
            throw CLIError(message: "ultron memory append: --note is required")
        }

        let cleanedHeading = Self.ultronMemorySanitizeHeading(rawHeading)
        let cleanedNote = rawNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let timestamp = try Self.ultronMemoryNormalizeTimestamp(options["timestamp"])

        let dir = Self.ultronMemoryDirectory().standardizedFileURL
        let bodyURL = dir.appendingPathComponent("BODY.md").standardizedFileURL
        guard bodyURL.lastPathComponent.lowercased() != "soul.md" else {
            throw CLIError(message: "ultron memory append: refusing to modify read-only SOUL.md")
        }

        try Self.ultronMemoryRejectSymlinkIfPresent(at: dir)
        try Self.ultronMemoryRejectSymlinkOrNonRegularFileIfPresent(at: bodyURL)

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw CLIError(message: "ultron memory append: failed to create \(dir.path): \(error.localizedDescription)")
        }

        try Self.ultronMemoryRejectSymlinkIfPresent(at: dir)
        try Self.ultronMemoryRejectSymlinkOrNonRegularFileIfPresent(at: bodyURL)

        let lockURL = dir.appendingPathComponent(".BODY.md.lock")
        try Self.ultronMemoryRejectSymlinkOrNonRegularFileIfPresent(at: lockURL)
        let lockFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw CLIError(message: "ultron memory append: failed to lock \(lockURL.path): \(String(cString: strerror(errno)))")
        }
        var lockSpec = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        while Darwin.fcntl(lockFD, F_SETLKW, &lockSpec) != 0 {
            if errno == EINTR { continue }
            let errText = String(cString: strerror(errno))
            Darwin.close(lockFD)
            throw CLIError(message: "ultron memory append: failed to acquire lock \(lockURL.path): \(errText)")
        }
        defer {
            var unlockSpec = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_UNLCK), l_whence: Int16(SEEK_SET))
            _ = Darwin.fcntl(lockFD, F_SETLK, &unlockSpec)
            Darwin.close(lockFD)
        }

        try Self.ultronMemoryRejectSymlinkOrNonRegularFileIfPresent(at: bodyURL)

        let existing: String
        if FileManager.default.fileExists(atPath: bodyURL.path) {
            let data: Data
            do {
                data = try Data(contentsOf: bodyURL)
            } catch {
                throw CLIError(message: "ultron memory append: failed to read \(bodyURL.path): \(error.localizedDescription)")
            }
            if data.isEmpty {
                existing = ""
            } else {
                guard let decoded = String(data: data, encoding: .utf8) else {
                    throw CLIError(message: "ultron memory append: existing BODY.md is not valid UTF-8")
                }
                existing = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else {
            existing = ""
        }

        let entry = "## \(cleanedHeading) (\(timestamp))\n\n\(cleanedNote)"
        let combined = existing.isEmpty ? entry : "\(existing)\n\n\(entry)"
        let compacted = Self.ultronMemoryCompactSections(combined, maxFileBytes: Self.ultronMemoryMaxFileBytes)
        let wasCompacted = compacted != combined
        let payload = Data((compacted + "\n").utf8)

        do {
            try payload.write(to: bodyURL, options: [.atomic])
        } catch {
            throw CLIError(message: "ultron memory append: failed to write \(bodyURL.path): \(error.localizedDescription)")
        }

        if emitJSON {
            print(jsonString([
                "ok": true,
                "path": bodyURL.path,
                "heading": cleanedHeading,
                "timestamp": timestamp,
                "bytes": payload.count,
                "compacted": wasCompacted,
            ]))
            return
        }

        let compactNote = wasCompacted ? " (compacted)" : ""
        print("Appended '\(cleanedHeading)' (\(timestamp)) to \(bodyURL.path) (\(payload.count) bytes)\(compactNote)")
    }

    private static func ultronMemoryReadFile(at url: URL) throws -> (exists: Bool, bytes: Int, content: String) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (false, 0, "")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CLIError(message: "ultron memory show: failed to read \(url.path): \(error.localizedDescription)")
        }
        if data.isEmpty {
            return (true, 0, "")
        }
        guard let content = String(data: data, encoding: .utf8) else {
            throw CLIError(message: "ultron memory show: \(url.path) is not valid UTF-8")
        }
        return (true, data.count, content)
    }

    private static func ultronMemorySanitizeHeading(_ raw: String) -> String {
        raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func ultronMemoryNormalizeTimestamp(_ raw: String?) throws -> String {
        let outputFormatter = ISO8601DateFormatter()
        outputFormatter.formatOptions = [.withInternetDateTime]
        outputFormatter.timeZone = TimeZone(secondsFromGMT: 0)

        guard let raw else {
            return outputFormatter.string(from: Date())
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError(message: "ultron memory append: --timestamp must be a valid ISO-8601 date-time string")
        }
        let fractionalParser = ISO8601DateFormatter()
        fractionalParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractionalParser.date(from: trimmed) ?? outputFormatter.date(from: trimmed) {
            return outputFormatter.string(from: parsed)
        }
        throw CLIError(message: "ultron memory append: invalid --timestamp '\(trimmed)' (expected ISO-8601 date-time)")
    }

    private static func ultronMemoryRejectSymlinkIfPresent(at url: URL) throws {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw CLIError(message: "ultron memory append: refusing to write through symbolic link '\(url.path)'")
        }
    }

    private static func ultronMemoryRejectSymlinkOrNonRegularFileIfPresent(at url: URL) throws {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw CLIError(message: "ultron memory append: refusing to write through symbolic link '\(url.path)'")
        }
        if fileType != S_IFREG {
            throw CLIError(message: "ultron memory append: refusing to overwrite non-regular file '\(url.path)'")
        }
    }

    private static func ultronMemoryRecall(query: String, limit: Int, bodyURL: URL) -> [UltronMemoryHit] {
        let queryTerms = ultronMemoryNormalizedTerms(in: query)
        guard !queryTerms.isEmpty, limit > 0 else { return [] }
        let clampedLimit = min(max(1, limit), ultronMemoryMaxLimit)

        guard let data = try? Data(contentsOf: bodyURL),
              !data.isEmpty,
              let raw = String(data: data, encoding: .utf8) else {
            return []
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let sections = ultronMemoryParseSections(trimmed)
        var scored: [(hit: UltronMemoryHit, index: Int)] = []
        for (index, section) in sections.enumerated() {
            let headingScore = ultronMemoryTokenList(in: section.heading).reduce(0) { acc, token in
                acc + (queryTerms.contains(token) ? 3 : 0)
            }
            var bodyScore = 0
            var bestLineIndex = 0
            var bestLineScore = 0
            let bodyLines = section.body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (lineIndex, line) in bodyLines.enumerated() {
                let lineMatches = ultronMemoryTokenList(in: String(line)).reduce(0) { acc, token in
                    acc + (queryTerms.contains(token) ? 1 : 0)
                }
                bodyScore += lineMatches
                if lineMatches > bestLineScore {
                    bestLineScore = lineMatches
                    bestLineIndex = lineIndex
                }
            }
            let totalScore = headingScore + bodyScore
            guard totalScore > 0 else { continue }
            let snippet = ultronMemoryMakeSnippet(from: bodyLines, around: bestLineIndex, fallback: section.heading)
            scored.append((hit: UltronMemoryHit(heading: section.heading, snippet: snippet, score: totalScore), index: index))
        }

        scored.sort { lhs, rhs in
            if lhs.hit.score != rhs.hit.score { return lhs.hit.score > rhs.hit.score }
            return lhs.index > rhs.index
        }
        return Array(scored.prefix(clampedLimit).map(\.hit))
    }

    private static func ultronMemorySplitRawSections(_ text: String) -> [String] {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var sections: [String] = []
        var current: [Substring] = []

        for line in lines {
            if line.hasPrefix("## ") {
                let block = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !block.isEmpty { sections.append(block) }
                current = [line]
            } else {
                current.append(line)
            }
        }
        let trailing = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty { sections.append(trailing) }
        return sections
    }

    private static func ultronMemoryParseSections(_ text: String) -> [UltronMemorySection] {
        let rawBlocks = ultronMemorySplitRawSections(text)
        let hasMarkdownHeadings = rawBlocks.contains { $0.hasPrefix("## ") }

        if hasMarkdownHeadings {
            return rawBlocks.map { block in
                let lines = block.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                guard let first = lines.first else { return UltronMemorySection(heading: "Memory", body: block) }
                if first.hasPrefix("## ") {
                    let heading = first.dropFirst(3).trimmingCharacters(in: .whitespaces)
                    let body = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    return UltronMemorySection(heading: heading.isEmpty ? "Memory" : heading, body: body)
                }
                let heading = String(first.prefix(80)).trimmingCharacters(in: .whitespaces)
                return UltronMemorySection(heading: heading.isEmpty ? "Memory" : heading, body: block)
            }
        }

        return text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { paragraph in
                let firstLine = paragraph.split(whereSeparator: \.isNewline).first.map(String.init) ?? paragraph
                let heading = String(firstLine.prefix(80)).trimmingCharacters(in: .whitespaces)
                return UltronMemorySection(heading: heading.isEmpty ? "Memory" : heading, body: paragraph)
            }
    }

    private static func ultronMemoryCompactSections(_ text: String, maxFileBytes: Int) -> String {
        let budget = max(1, maxFileBytes - 1)
        if text.utf8.count <= budget { return text }

        var sections = ultronMemorySplitRawSections(text)
        if sections.count <= 1 {
            sections = text
                .components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        while sections.count > 1 && sections.joined(separator: "\n\n").utf8.count > budget {
            sections.removeFirst()
        }

        let joined = sections.joined(separator: "\n\n")
        if joined.utf8.count <= budget {
            return joined
        }
        return ultronMemoryUTF8Prefix(joined, maxBytes: budget).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func ultronMemoryUTF8Prefix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        while end > utf8.startIndex && end.samePosition(in: text) == nil {
            end = utf8.index(before: end)
        }
        guard let stringEnd = end.samePosition(in: text) else { return "" }
        return String(text[..<stringEnd])
    }

    private static func ultronMemoryMakeSnippet(from lines: [Substring], around focusLine: Int, fallback: String) -> String {
        guard !lines.isEmpty else { return String(fallback.prefix(ultronMemorySnippetMaxChars)) }
        let start = max(0, focusLine - 1)
        let end = min(lines.count, focusLine + 4)
        let joined = lines[start..<end]
            .map(String.init)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = joined.isEmpty ? fallback : joined
        if candidate.count <= ultronMemorySnippetMaxChars { return candidate }
        return String(candidate.prefix(ultronMemorySnippetMaxChars - 1)) + "…"
    }

    private static func ultronMemoryTokenList(in text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber && $0 != "." && $0 != "_" && $0 != "-" }
            .map { $0.trimmingCharacters(in: ultronMemoryIdentifierPunctuation).lowercased() }
            .filter { !$0.isEmpty }
    }

    private static func ultronMemoryNormalizedTerms(in query: String) -> Set<String> {
        Set(ultronMemoryTokenList(in: query))
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
