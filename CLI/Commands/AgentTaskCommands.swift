import Foundation

extension ProgramaCLI {
    func agentTaskDescriptor() -> CommandDescriptor {
        let flags = ["id", "workspace", "host", "depends-on", "surface", "task", "state", "summary", "timeout"]
        let booleanFlags = ["active", "if-ready"]
        return CommandDescriptor(
            names: ["agent-task"],
            helpLines: ["agent-task <start|list|claim|update|finish|wait> ..."],
            detailedUsage: """
            Usage: programa agent-task <subcommand> [flags]

              start <description> [--id <uuid>] [--workspace <ref>] [--host <name>]
                                  [--depends-on <uuid,uuid,...>]
              list [--workspace <ref>] [--active]
              claim <uuid> [--surface <ref>] [--if-ready]
              update <uuid> [--surface <ref>] [--task <description>] [--state <idle|working|blocked>]
              finish <uuid> [--surface <ref>] [--state <completed|failed|cancelled>] [--summary <text>]
              wait <uuid> [--timeout <seconds>]

            Capture the first claim outside terminal scrollback:
              token=$(programa --json agent-task claim <uuid> | jq -er .claim_token)
              PROGRAMA_CLAIM_TOKEN="$token" programa agent-task finish <uuid>
            Start publishes a shared task that any Programa worktree can see and claim.
            List shows the app-wide board unless a workspace is specified.
            Workspace for start and surface for claim/update/finish default to the caller's
            Programa environment. Wait returns every dependency's final state, defaulting
            to a 30-second timeout. Claim with --if-ready succeeds only when every
            prerequisite completed, and otherwise lists the blocking tasks. Use global --json for machine-readable results.

            Examples:
              programa agent-task start "Review PR diff" --workspace workspace:2
              programa agent-task list --workspace workspace:2 --active
              programa agent-task claim 77777777-7777-7777-7777-777777777777 --surface surface:2 --if-ready
              programa agent-task finish 77777777-7777-7777-7777-777777777777 --surface surface:2 --state completed
            """,
            grammar: CLIArgumentGrammar(
                valueOptions: Set(flags), booleanOptions: Set(booleanFlags), minPositionals: 1, maxPositionals: 2,
                validate: { _, parsed in
                    _ = try self.agentTaskRequest(positionals: parsed.positional, options: parsed.options)
                }
            ),
            execute: { ctx in
                let parsed = try self.preflightFlagArguments(
                    ctx.commandArgs, command: "agent-task", valueFlags: Set(flags), booleanFlags: Set(booleanFlags)
                )
                let request = try self.agentTaskRequest(positionals: parsed.positional, options: parsed.options)
                if request.method == V2MethodNames.agentTaskClaim && isatty(STDOUT_FILENO) != 0 {
                    throw CLIError(message: "Redirect claim output to protect the token. See programa agent-task --help.")
                }
                let payload = try ctx.client.sendV2(
                    method: request.method, params: request.params, minimumReceiveTimeout: request.receiveTimeout
                )
                if ctx.jsonOutput {
                    print(self.jsonString(payload))
                } else if let dependencies = payload["dependencies"] as? [[String: Any]] {
                    for dependency in dependencies {
                        print("\(dependency["id"] ?? "") \(dependency["state"] ?? "")")
                    }
                    if dependencies.isEmpty { print("OK (no dependencies)") }
                } else {
                    let records = (payload["agent"] as? [String: Any]).map { [$0] }
                        ?? (payload["agents"] as? [[String: Any]] ?? [])
                    if let token = payload["claim_token"] as? String {
                        print("claim_token: \(token)")
                    }
                    for record in records {
                        let owner = (record["surface_id"] as? String)
                            ?? (record["interrupted"] as? Bool == true ? "interrupted" : "unclaimed")
                        let task = AgentTaskFormatter.description(record["task"] as? String ?? "")
                        let dependencies = record["depends_on"] as? [String] ?? []
                        let suffix = dependencies.isEmpty ? "" : " [depends on \(dependencies.joined(separator: ", "))]"
                        print("\(record["id"] ?? "") \(record["state"] ?? "") \(owner) \(task)\(suffix)")
                    }
                }
            }
        )
    }

    private func agentTaskRequest(
        positionals: [String], options: [String: String]
    ) throws -> (method: String, params: [String: Any], receiveTimeout: TimeInterval?) {
        guard let subcommand = positionals.first else {
            throw CLIError(message: "agent-task requires a subcommand")
        }
        let method: String
        let allowedOptions: Set<String>
        switch subcommand {
        case "start":
            method = V2MethodNames.agentTaskStart
            allowedOptions = ["id", "workspace", "host", "depends-on"]
        case "list":
            method = V2MethodNames.agentTaskList
            allowedOptions = ["workspace", "active"]
        case "claim":
            method = V2MethodNames.agentTaskClaim
            allowedOptions = ["surface", "if-ready"]
        case "update":
            method = V2MethodNames.agentTaskUpdate
            allowedOptions = ["surface", "task", "state"]
        case "finish":
            method = V2MethodNames.agentTaskFinish
            allowedOptions = ["surface", "state", "summary"]
        case "wait":
            method = V2MethodNames.agentTaskWait
            allowedOptions = ["timeout"]
        default:
            throw CLIError(message: "agent-task: unknown subcommand '\(subcommand)'")
        }
        if let invalid = options.keys.sorted().first(where: { !allowedOptions.contains($0) }) {
            throw CLIError(message: "agent-task \(subcommand): unexpected option --\(invalid)")
        }
        if subcommand == "list" {
            guard positionals.count == 1 else { throw CLIError(message: "agent-task list takes no positional arguments") }
            var params: [String: Any] = ["shared": true, "include_finished": options["active"] == nil]
            params["workspace_id"] = options["workspace"]
            return (method, params, nil)
        }
        guard positionals.count == 2, !positionals[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError(message: "agent-task \(subcommand) requires \(subcommand == "start" ? "a description" : "a task UUID")")
        }
        let environment = ProcessInfo.processInfo.environment
        if subcommand == "start" {
            guard let workspace = options["workspace"] ?? environment["PROGRAMA_WORKSPACE_ID"] else {
                throw CLIError(message: "agent-task start requires --workspace outside a Programa surface")
            }
            var params: [String: Any] = [
                "shared": true, "workspace_id": workspace, "task": positionals[1], "host": options["host"] ?? "programa",
            ]
            params["agent_id"] = options["id"]
            params["depends_on"] = options["depends-on"]?.components(separatedBy: ",")
            return (method, params, nil)
        }
        var params: [String: Any] = ["agent_id": positionals[1]]
        if subcommand == "wait" {
            guard let seconds = Int(options["timeout"] ?? "30"), (1...3_600).contains(seconds) else {
                throw CLIError(message: "agent-task wait: --timeout must be an integer from 1 to 3600")
            }
            params["timeout_ms"] = seconds * 1_000
            return (method, params, Double(seconds) + 5)
        }
        guard let surface = options["surface"] ?? environment["PROGRAMA_SURFACE_ID"] else {
            throw CLIError(message: "agent-task \(subcommand) requires --surface outside a Programa surface")
        }
        params["surface_id"] = surface
        if options["if-ready"] != nil { params["if_ready"] = true }
        if subcommand == "finish" || subcommand == "update" {
            params["claim_token"] = environment["PROGRAMA_CLAIM_TOKEN"]
        }
        params["state"] = options["state"]
        params["task"] = options["task"]
        params["summary"] = options["summary"]
        return (method, params, nil)
    }
}
