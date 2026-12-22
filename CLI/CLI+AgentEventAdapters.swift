import CryptoKit
import Foundation

/// Provider adapters that translate Claude Code, Codex, and OpenCode hook events into
/// normalized `agent.event` socket calls; call sites live in CLI+Hooks.swift.
extension ProgramaCLI {
    /// A PermissionRequest payload carries the pending tool call but no message; name what
    /// the agent wants to do so Global chat can ask about it in a sentence. Emails and most keys
    /// are hidden (`ApprovalRedactor`). Paths stay: the cards need them, and the app hides them
    /// from the lock screen (`ApprovalBannerText`).
    func describePermissionRequest(_ object: [String: Any]) -> String? {
        guard let tool = object["tool_name"] as? String, !tool.isEmpty else { return nil }
        let input = object["tool_input"] as? [String: Any]
        let argv = input?["command"] as? [String]
        let command = (input?["command"] as? String)
            ?? argv?.map { $0.contains(where: \.isWhitespace) || $0.isEmpty ? "'\($0)'" : $0 }.joined(separator: " ")
            ?? (input?["cmd"] as? String)
        let lowerTool = tool.lowercased()
        if let command, !command.isEmpty, ["bash", "shell", "exec", "command", "terminal"].contains(where: lowerTool.contains) {
            // The phone allows a command whose text it shows, so that text must read exactly as the
            // command. The summary is one line and the app gets `|` as `¦`; a command those change (a
            // multi-line script, a run of spaces, a tab, a no-break space, a `¦` of its own, a redacted
            // span), with an argument that can't be quoted faithfully, with letters that can read as
            // another command, or with inputs the card leaves out is marked as cut off ("…"), which is
            // deny-only.
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            let shown = normalizedSingleLine(ApprovalRedactor.redact(trimmed))
            let unfaithful = shown != trimmed || trimmed.contains("¦") || argv?.contains(where: { $0.contains("'") }) == true
                || ApprovalRedactor.readsSecretElsewhere(trimmed) || Self.canReadAsAnotherCommand(trimmed)
                || object[Self.omittedInputsKey] != nil
            return "Permission to run: \(shown)\(unfaithful ? " …" : "")"
        }
        if let path = (input?["file_path"] as? String) ?? (input?["path"] as? String), !path.isEmpty {
            return "Permission to use \(tool) on \(ApprovalRedactor.redact(shortenPath(path)))"
        }
        return "Permission to use \(tool)"
    }

    /// Set on a hook payload whose tool call has inputs a command card does not show.
    static let omittedInputsKey = "tool_input_omitted"

    /// The inputs a command card shows, or that do not change what the command does.
    static let commandCardInputs: Set<String> = ["command", "description", "timeout", "run_in_background"]

    /// Whether the letters of a command can read as another one: right-to-left letters swap places on screen, and a
    /// word that mixes Latin with Cyrillic or Greek letters (`gіthub`) passes for a Latin one.
    static func canReadAsAnotherCommand(_ command: String) -> Bool {
        let word = #"[\p{L}\p{M}\p{N}]*"#, lookalike = #"[\p{Cyrillic}\p{Greek}]"#
        return command.range(
            of: #"[\p{bc=R}\p{bc=AL}\p{bc=AN}]|\p{Latin}"# + word + lookalike + "|" + lookalike + word + #"\p{Latin}"#,
            options: .regularExpression
        ) != nil
    }

    /// The tool call of a PermissionRequest as fields, for the Mac and phone cards. Its command reads exactly as the
    /// one in `describePermissionRequest`, so the text Allow is judged on is the text a card shows.
    func permissionDetail(_ object: [String: Any]) -> PermissionDetail? {
        guard let tool = object["tool_name"] as? String, !tool.isEmpty else { return nil }
        let input = object["tool_input"] as? [String: Any] ?? [:]
        var detail = PermissionDetail(tool: tool)
        let text = describePermissionRequest(object)
        if let text, text.hasPrefix("Permission to run: ") { detail.command = String(text.dropFirst("Permission to run: ".count)) }
        func shown(_ value: String, _ limit: Int) -> String {
            truncate(normalizedSingleLine(ApprovalRedactor.redact(value)), maxLength: limit)
        }
        if let path = (input["file_path"] as? String) ?? (input["path"] as? String), !path.isEmpty {
            detail.path = shown(Self.cardPath(path, cwd: object["cwd"] as? String), 300)
        }
        let named: Set<String> = ["command", "cmd", "file_path", "path"]
        var arguments: [PermissionDetail.Argument] = []
        for key in input.keys.sorted() where !named.contains(key) && arguments.count < 8 {
            let value: String
            switch input[key] {
            case let string as String: value = shown(string, 160)
            case let number as NSNumber: value = number.stringValue
            default: continue
            }
            arguments.append(.init(name: String(key.prefix(40)), value: value))
        }
        detail.arguments = arguments.isEmpty ? nil : arguments
        return detail
    }

    /// A file path as a card shows it: relative to the agent's working directory (its worktree) when inside it,
    /// else relative to the home folder, else as sent.
    static func cardPath(_ path: String, cwd: String?, home: String = NSHomeDirectory()) -> String {
        func relative(_ root: String) -> String? {
            let base = root.hasSuffix("/") ? String(root.dropLast()) : root
            guard !base.isEmpty, path.hasPrefix(base + "/") else { return nil }
            return String(path.dropFirst(base.count + 1))
        }
        if let cwd, let inside = relative(cwd) { return inside }
        if let inside = relative(home) { return "~/" + inside }
        // Outside both: the folders above the file could name anyone, so only its last two parts show.
        return path.hasPrefix("/") ? "…/" + path.split(separator: "/").suffix(2).joined(separator: "/") : path
    }

    func describeAskUserQuestion(_ object: [String: Any]?) -> String? {
        guard let object,
              let input = object["tool_input"] as? [String: Any],
              let questions = input["questions"] as? [[String: Any]],
              let first = questions.first else { return nil }

        var parts: [String] = []

        if let question = first["question"] as? String, !question.isEmpty {
            parts.append(question)
        } else if let header = first["header"] as? String, !header.isEmpty {
            parts.append(header)
        }

        if let options = first["options"] as? [[String: Any]] {
            let labels = options.compactMap { $0["label"] as? String }
            if !labels.isEmpty {
                parts.append(labels.map { "[\($0)]" }.joined(separator: " "))
            }
        }

        if parts.isEmpty { return "Asking a question" }
        return parts.joined(separator: "\n")
    }

    /// The first AskUserQuestion's option labels in menu order, up to nine single-digit picks.
    /// An empty label preserves the position of an option whose label is unavailable.
    func askUserQuestionOptionLabels(_ object: [String: Any]?) -> [String]? {
        let options = ((object?["tool_input"] as? [String: Any])?["questions"] as? [[String: Any]])?.first?["options"] as? [Any]
        guard let options, !options.isEmpty else { return nil }
        return options.prefix(9).map { option in
            let label = (option as? [String: Any])?["label"] as? String ?? ""
            return String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        }
    }

    /// Reports a normalized `agent.event` (docs/plans/agent-events.md) alongside the
    /// existing three-state `surface.report_agent_state` calls in CLI+Hooks.swift.
    /// Best-effort like `reportAgentState`/`clearAgentState`: a hook must
    /// never fail the user's tool call because programa's socket is unreachable.
    func reportAgentEvent(
        client: SocketClient,
        provider: String,
        eventType: String,
        workspaceId: String,
        surfaceId: String,
        sessionId: String? = nil,
        pid: Int? = nil,
        transcriptPath: String? = nil,
        stopReason: String? = nil
    ) {
        var params: [String: Any] = [
            "provider": provider,
            "event_type": eventType,
            "workspace_id": workspaceId,
            "surface_id": surfaceId,
        ]
        if let sessionId, !sessionId.isEmpty {
            params["session_id"] = sessionId
        }
        if let pid {
            params["pid"] = pid
        }
        if let transcriptPath, !transcriptPath.isEmpty {
            params["transcript_path"] = transcriptPath
        }
        if let stopReason {
            params["stop_reason"] = stopReason
        }
        _ = try? client.sendV2(method: V2MethodNames.agentEvent, params: params)
    }

    /// Reports a surface's agent activity state, then a matching `agent.event`, in that
    /// order, with the same workspace/surface ids -- combines the two adjacent calls a hook
    /// call site in CLI+Hooks.swift would otherwise make back-to-back: two socket
    /// sends, in that order, with the same arguments.
    func reportAgentStateAndEvent(
        client: SocketClient,
        provider: String,
        eventType: String,
        workspaceId: String,
        surfaceId: String,
        state: CLIAgentActivityState,
        sessionId: String? = nil,
        pid: Int? = nil,
        transcriptPath: String? = nil,
        stopReason: String? = nil
    ) {
        switch eventType {
        case "turn.started", "item.started", "item.completed": emitProgramStatus(state: "working", app: provider)
        case "turn.completed": emitProgramStatus(state: "done", app: provider)
        default: break
        }
        reportAgentState(client: client, workspaceId: workspaceId, surfaceId: surfaceId, state: state, provider: provider, sessionId: sessionId, pid: pid)
        reportAgentEvent(
            client: client, provider: provider, eventType: eventType, workspaceId: workspaceId, surfaceId: surfaceId,
            sessionId: sessionId, pid: pid, transcriptPath: transcriptPath, stopReason: stopReason
        )
    }

    /// Claude Code's PostToolUse, and PostToolUseFailure for a tool that failed: a tool finished,
    /// and it is the one hook that ends a stop for input in both modes. It ends the stop only
    /// once no agent on the surface still has a permission request open (`claudeToolEndsStop`);
    /// while another agent's request is up it sends nothing. It must be synchronous: Claude waits
    /// for it before the next tool, so its report lands before that tool's permission prompt can.
    /// PreToolUse is async and could land after it, so it never resumes. A denied tool fires
    /// neither hook; that agent's next finished tool, the next UserPromptSubmit or the turn's Stop
    /// ends that stop.
    ///
    /// Without native status it reports the resume in full: the signed root `working` record,
    /// `working` and `item.completed`. While Claude reports its own status
    /// (which owns the badge), it tells only event routes the agent resumed. It resolves its
    /// target like the Notification hook, and clears notifications even without a surface.
    /// A helper's child record goes back to `working` here, not at its async PreToolUse, which
    /// could land after the helper's own prompt marked that record blocked.
    func runClaudePostToolUse(_ ctx: AgentHookContext) {
        closeClaudeQuestion(store: ctx.store, parsed: ctx.parsed)
        forgetClaudePendingPermission(ctx)
        guard claudeToolEndsStop(rawInput: ctx.rawInput) else { return }
        emitClaudeSubagentStatus(ctx.parsed, scope: ctx.workspaceArg, state: "working")
        let client = ctx.client
        let session = ctx.parsed.sessionId.flatMap { ctx.store.lookup(sessionId: $0) }
        guard let workspaceId = try? resolvePreferredWorkspaceIdForClaudeHook(
            preferred: session?.workspaceId, fallback: ctx.workspaceArg, client: client
        ) else { return }
        defer { _ = try? client.sendV2(method: V2MethodNames.notificationClear, params: ["workspace_id": workspaceId]) }
        guard let surfaceId = try? resolvePreferredSurfaceIdForClaudeHook(
            preferred: session?.surfaceId, fallback: ctx.surfaceArg, workspaceId: workspaceId, client: client
        ) else { return }
        if claudeReportsOwnStatus {
            reportRouteOnlyWorking(
                client: ctx.client, provider: "claude-code", workspaceId: workspaceId, surfaceId: surfaceId,
                sessionId: ctx.parsed.sessionId, pid: session?.pid, resumed: true
            )
        } else {
            reportAgentStateAndEvent(
                client: ctx.client, provider: "claude-code", eventType: "item.completed", workspaceId: workspaceId,
                surfaceId: surfaceId, state: .working, sessionId: ctx.parsed.sessionId, pid: session?.pid
            )
        }
    }

    /// Claude Code's StopFailure: an API error, such as a usage limit, ended the turn. Claude fires
    /// it instead of Stop, so without it the terminal would stay working until it went stale.
    /// A usage limit arrives as `error: rate_limit`; only that is passed on, as the `usage_limit`
    /// stop reason that lets Ultra read the notice off the screen and offer a resume.
    func runClaudeStopFailure(_ ctx: AgentHookContext) {
        forgetClaudeOpenApprovals(ctx, keepingHelpers: true)
        clearClaudePendingQuestion(ctx)
        let session = ctx.parsed.sessionId.flatMap { ctx.store.lookup(sessionId: $0) }
        guard let workspaceId = try? resolvePreferredWorkspaceIdForClaudeHook(
            preferred: session?.workspaceId, fallback: ctx.workspaceArg, client: ctx.client
        ), let surfaceId = try? resolvePreferredSurfaceIdForClaudeHook(
            preferred: session?.surfaceId, fallback: ctx.surfaceArg, workspaceId: workspaceId, client: ctx.client
        ) else { return }
        _ = try? ctx.client.sendV2(method: V2MethodNames.workspaceSetStatus, params: [
            "workspace_id": workspaceId, "key": "claude_code", "value": "Idle", "icon": "pause.circle.fill", "color": "#8E8E93",
        ])
        reportAgentStateAndEvent(
            client: ctx.client, provider: "claude-code", eventType: "turn.aborted", workspaceId: workspaceId,
            surfaceId: surfaceId, state: .idle, sessionId: ctx.parsed.sessionId, pid: session?.pid, transcriptPath: ctx.parsed.transcriptPath,
            stopReason: ctx.parsed.object?["error"] as? String == "rate_limit" ? "usage_limit" : nil
        )
    }

    /// Codex's PostToolUse: a tool finished, so a permission request Codex raised for it was
    /// answered or auto-approved. Reporting `working` ends the stop for input and clears its
    /// notification; nothing else from Codex does until the turn's Stop. Mid-turn, only that
    /// PermissionRequest sets the saved message (prompt-submit clears it), so a tool that never
    /// asked leaves the workspace's other notifications alone.
    func runCodexPostToolUse(_ ctx: AgentHookContext) {
        let client = ctx.client
        guard let sessionId = ctx.parsed.sessionId,
              let session = ctx.store.lookup(sessionId: sessionId), session.lastBody != nil else { return }
        try? ctx.store.clearSavedMessage(sessionId: sessionId)
        guard let workspaceId = try? resolvePreferredWorkspaceIdForClaudeHook(
            preferred: session.workspaceId, fallback: ctx.workspaceArg, client: client
        ) else { return }
        _ = try? client.sendV2(method: V2MethodNames.notificationClear, params: ["workspace_id": workspaceId])
        guard let surfaceId = try? resolvePreferredSurfaceIdForClaudeHook(
            preferred: session.surfaceId, fallback: ctx.surfaceArg, workspaceId: workspaceId, client: client
        ) else { return }
        reportAgentStateAndEvent(
            client: client, provider: "codex", eventType: "item.completed", workspaceId: workspaceId,
            surfaceId: surfaceId, state: .working, sessionId: ctx.parsed.sessionId, pid: session.pid
        )
    }

    /// A `working` report with `route_only`: it moves what event routes see of the agent, never
    /// the badge, for a hook whose badge update the program's own status owns. `resumed` lets it
    /// end a stop for input; send it only from a hook that proves the prompt was answered.
    func reportRouteOnlyWorking(
        client: SocketClient,
        provider: String,
        workspaceId: String,
        surfaceId: String,
        sessionId: String? = nil,
        pid: Int? = nil,
        resumed: Bool = false
    ) {
        var flags: [String: Any] = ["route_only": true]
        if resumed { flags["resumed"] = true }
        reportWorking(
            client: client, provider: provider, workspaceId: workspaceId, surfaceId: surfaceId,
            sessionId: sessionId, pid: pid, flags: flags
        )
    }

    /// Claude Code's PreToolUse without native status: a `working` report with `resumed: false`.
    /// It keeps the liveness clock moving where the hooks own the badge (tmux, agent teams) but
    /// never ends a stop for input: the hook is async and can land after its own tool's prompt.
    func reportClaudePreToolUseWorking(
        client: SocketClient, workspaceId: String, surfaceId: String, sessionId: String?, pid: Int?
    ) {
        reportWorking(
            client: client, provider: "claude-code", workspaceId: workspaceId, surfaceId: surfaceId,
            sessionId: sessionId, pid: pid, flags: ["resumed": false]
        )
    }

    private func reportWorking(
        client: SocketClient,
        provider: String,
        workspaceId: String,
        surfaceId: String,
        sessionId: String?,
        pid: Int?,
        flags: [String: Any]
    ) {
        var params: [String: Any] = [
            "workspace_id": workspaceId,
            "surface_id": surfaceId,
            "state": CLIAgentActivityState.working.rawValue,
            "provider": provider,
        ]
        params.merge(flags) { _, flag in flag }
        if let sessionId, !sessionId.isEmpty { params["session_id"] = sessionId }
        if let pid { params["pid"] = pid }
        _ = try? client.sendV2(method: V2MethodNames.surfaceReportAgentState, params: params)
    }

    /// Sends `agent.needs_input` (docs/plans/agent-state-unification.md T2): one atomic
    /// socket call covering the `notification.create_for_target` +
    /// `workspace.set_status` "Needs input" + `surface.report_agent_state` trio a hook
    /// would otherwise send independently for the same "needs input" moment.
    func reportAgentNeedsInput(
        client: SocketClient,
        provider: String,
        workspaceId: String,
        surfaceId: String,
        title: String,
        subtitle: String,
        body: String,
        sessionId: String? = nil,
        pid: Int? = nil,
        kind: String,
        optionLabels: [String]? = nil,
        request: PermissionDetail? = nil
    ) {
        var params: [String: Any] = [
            "workspace_id": workspaceId,
            "surface_id": surfaceId,
            "provider": provider,
            "title": title,
            "subtitle": subtitle,
            "body": body,
            "kind": kind,
        ]
        if let sessionId, !sessionId.isEmpty { params["session_id"] = sessionId }
        if let pid { params["pid"] = pid }
        if let optionLabels, !optionLabels.isEmpty {
            params["option_count"] = min(optionLabels.count, 9)
            params["option_labels"] = Array(optionLabels.prefix(9))
        }
        if kind == "permission", let request {
            params["request"] = request.params
            if let id = request.id { params["request_id"] = id }
        }
        _ = try? client.sendV2(method: V2MethodNames.agentNeedsInput, params: params)
    }

    /// Reports the matching `agent.event`, then clears the surface's reported agent
    /// activity state, with the same workspace/surface ids. The event goes first because
    /// `session.exited` alone already clears the state and supervision record, so the one
    /// request that matters lands early when a hook runs under a tight time budget.
    func clearAgentStateAndReportEvent(
        client: SocketClient,
        provider: String,
        eventType: String,
        workspaceId: String,
        surfaceId: String,
        sessionId: String? = nil
    ) {
        emitProgramStatus(state: "clear")
        reportAgentEvent(client: client, provider: provider, eventType: eventType, workspaceId: workspaceId, surfaceId: surfaceId, sessionId: sessionId)
        clearAgentState(client: client, workspaceId: workspaceId, surfaceId: surfaceId)
    }

    /// Maps a classified notification subtitle ("Permission" / "Waiting") to the matching
    /// `agent.event` type. Shared by the Claude Code and Codex notification-hook call sites in CLI+Hooks.swift.
    func reportAgentEventForClassifiedNotificationSubtitle(
        client: SocketClient,
        provider: String,
        subtitle: String,
        workspaceId: String,
        surfaceId: String,
        sessionId: String?
    ) {
        switch subtitle {
        case "Permission":
            reportAgentEvent(client: client, provider: provider, eventType: "request.opened", workspaceId: workspaceId, surfaceId: surfaceId, sessionId: sessionId)
        case "Waiting":
            reportAgentEvent(client: client, provider: provider, eventType: "user-input.requested", workspaceId: workspaceId, surfaceId: surfaceId, sessionId: sessionId)
        default:
            break
        }
    }

    /// One call per classified provider notification (Claude Code and Codex share the
    /// "Permission"/"Waiting" classifier): a blocking subtitle becomes a single
    /// `agent.needs_input` (state + notification + supervision in one hop); anything else
    /// stays a plain notification with an idle state report. The matching `agent.event`
    /// follows in both cases.
    func reportClassifiedAgentNotification(
        client: SocketClient,
        provider: String,
        workspaceId: String,
        surfaceId: String,
        title: String,
        subtitle: String,
        body: String,
        classifiedSubtitle: String,
        sessionId: String?,
        pid: Int?,
        optionLabels: [String]? = nil,
        request: PermissionDetail? = nil
    ) {
        emitProgramStatusForNotification(app: provider, classifiedSubtitle: classifiedSubtitle, body: body)
        if agentStateForClassifiedNotificationSubtitle(classifiedSubtitle) == .blocked {
            reportAgentNeedsInput(
                client: client,
                provider: provider,
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                title: title,
                subtitle: subtitle,
                body: body,
                sessionId: sessionId,
                pid: pid,
                kind: classifiedSubtitle == "Permission" ? "permission" : "question",
                optionLabels: optionLabels,
                request: request
            )
        } else {
            // Claude's idle reminder asks nothing; posting it would also replace the turn's completion notice.
            if classifiedSubtitle != "Idle" { _ = try? client.sendV2(method: V2MethodNames.notificationCreateForTarget, params: [
                "workspace_id": workspaceId,
                "surface_id": surfaceId,
                "title": title,
                "subtitle": subtitle,
                "body": body,
            ]) }
            reportAgentState(
                client: client,
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                state: .idle,
                provider: provider,
                sessionId: sessionId,
                pid: pid
            )
        }
        reportAgentEventForClassifiedNotificationSubtitle(client: client, provider: provider, subtitle: classifiedSubtitle, workspaceId: workspaceId, surfaceId: surfaceId, sessionId: sessionId)
    }

    /// Claude Code's PermissionRequest: an agent's tool call waits on the user. It reports nothing
    /// (the Notification hook marks the stop); it records that this agent has a request open, so
    /// that no other agent's finished tool ends the stop while it is up. Claude's Notification
    /// carries no agent, and this hook is the one that names it. A later request from the same
    /// agent replaces its record: that agent's tools run one at a time, so the earlier request
    /// was already answered.
    /// A request for any tool but AskUserQuestion means the agent's own question dialog is closed,
    /// even one the user declined (which fires no PostToolUse). This hook is synchronous and runs
    /// before the request's Notification, so that Notification never reads the question and reports
    /// a `question` the socket may type into. Another agent's question stays open.
    func runClaudePermissionRequest(_ ctx: AgentHookContext) {
        if ctx.parsed.object?["tool_name"] as? String != "AskUserQuestion" { clearClaudePendingQuestion(ctx) }
        recordClaudePermissionRequest(rawInput: ctx.rawInput)
        saveClaudePendingPermission(ctx)
    }

    /// Saves what this approval asks for the Notification that follows, which names only the tool.
    /// A request with nothing to describe clears the slot, so an earlier request never stands in for it.
    func saveClaudePendingPermission(_ ctx: AgentHookContext) {
        guard let object = ctx.parsed.object, let sessionId = ctx.parsed.sessionId,
              let request = ClaudePermissionRequest(rawInput: ctx.rawInput) else { return }
        let pending = request.toolName == "AskUserQuestion" ? nil : describePermissionRequest(object).map {
            var detail = permissionDetail(object)
            detail?.id = UUID().uuidString
            return ClaudePendingPermission(
                owner: request.owner, tool: request.toolName, body: $0, savedAt: Date().timeIntervalSince1970,
                detail: detail
            )
        }
        try? ctx.store.update(sessionId: sessionId) { $0.pendingPermission = pending }
    }

    /// Claude's approval Notification says only "Claude needs your permission to use Bash"; the
    /// PermissionRequest just before it saved the command. A wrong command on the phone is worse than
    /// none, since its Allow trusts that text, so the saved text replaces the message only when it is
    /// surely this dialog's: the one request open in the terminal, the notifying agent's, for the tool
    /// the message names, saved within the last minute. The text lives until the agent moves on.
    func claudeApprovalNotification(_ notification: AgentHookNotification, _ ctx: AgentHookContext) -> AgentHookNotification {
        guard let sessionId = ctx.parsed.sessionId,
              ctx.store.lookup(sessionId: sessionId)?.pendingPermission != nil else { return notification }
        // The saved text is used once. Its request id stays until the agent moves on
        // (`forgetClaudePendingPermission`), so a repeat Notification for the request names it again.
        var taken: ClaudePendingPermission?
        try? ctx.store.update(sessionId: sessionId) {
            taken = $0.pendingPermission
            $0.pendingPermission = taken.map {
                ClaudePendingPermission(
                    owner: $0.owner, tool: $0.tool, body: "", savedAt: $0.savedAt,
                    detail: PermissionDetail(tool: $0.tool, id: $0.detail?.id), used: true
                )
            }
        }
        guard notification.classifiedSubtitle == "Permission", let saved = taken,
              let request = ClaudePermissionRequest(rawInput: ctx.rawInput), request.owner == saved.owner,
              abs(Date().timeIntervalSince1970 - saved.savedAt) < 60,
              let message = ctx.parsed.object?["message"] as? String,
              message.split(separator: " ").contains(where: { $0.trimmingCharacters(in: .punctuationCharacters) == saved.tool }),
              case .trusted(let directory) = ClaudePermissionRequest.openDirectory(create: false) else { return notification }
        defer { close(directory) }
        guard ClaudePermissionRequest.recordNames(in: directory) == [request.fileName] else { return notification }
        var described = notification
        if saved.used {
            described.request = saved.detail
            return described
        }
        described.body = truncate(saved.body, maxLength: saved.body.hasPrefix("Permission to run: ") ? 900 : 180)
        described.request = saved.detail
        return described
    }

    /// The agent moved on, so its saved approval text must not describe a later approval: its tool
    /// ran (PostToolUse), or its next tool started (PreToolUse). PreToolUse runs async and can land
    /// after the PermissionRequest for its own call, so `keepingSameCall` keeps text that describes it.
    func forgetClaudePendingPermission(_ ctx: AgentHookContext, keepingSameCall: Bool = false) {
        guard let sessionId = ctx.parsed.sessionId, let saved = ctx.store.lookup(sessionId: sessionId)?.pendingPermission,
              saved.owner == ClaudePermissionRequest(rawInput: ctx.rawInput)?.owner,
              !(keepingSameCall && ctx.parsed.object.flatMap { describePermissionRequest($0) } == saved.body)
        else { return }
        try? ctx.store.update(sessionId: sessionId) { if $0.pendingPermission == saved { $0.pendingPermission = nil } }
    }

    /// The prompt, the turn or the session ended: none of this session's requests is still up, and
    /// no saved approval text may describe a later one. `keepingHelpers` is for the main agent's
    /// turn ending (Stop, StopFailure): a background helper's request outlives it.
    func forgetClaudeOpenApprovals(_ ctx: AgentHookContext, keepingHelpers: Bool = false) {
        forgetClaudePermissionRequests(rawInput: ctx.rawInput, keepingHelpers: keepingHelpers)
        guard let sessionId = ctx.parsed.sessionId, let saved = ctx.store.lookup(sessionId: sessionId)?.pendingPermission,
              !keepingHelpers || saved.owner == ClaudePermissionRequest.owner(of: ctx.parsed.object) else { return }
        try? ctx.store.update(sessionId: sessionId) { if $0.pendingPermission == saved { $0.pendingPermission = nil } }
    }

    func clearClaudePendingQuestion(_ ctx: AgentHookContext) {
        clearClaudePendingQuestion(store: ctx.store, parsed: ctx.parsed)
    }

    /// Claude resumed, so the reporting agent's question dialog is closed and its later
    /// `permission_prompt` is a real tool approval. Only the agent that asked closes its question;
    /// `anyOwner` is for a new prompt. Lock-free read first: these hooks run on every tool, and
    /// most have no question to clear.
    func clearClaudePendingQuestion(store: ClaudeHookSessionStore, parsed: ClaudeHookParsedInput, anyOwner: Bool = false) {
        let owner = ClaudePermissionRequest.owner(of: parsed.object)
        guard let sessionId = parsed.sessionId, let record = store.lookup(sessionId: sessionId), record.pendingQuestion != nil,
              anyOwner || record.questionOwner == owner else { return }
        try? store.update(sessionId: sessionId) {
            guard anyOwner || $0.questionOwner == owner else { return }
            $0.pendingQuestion = nil
            $0.pendingQuestionLabels = nil
            $0.pendingQuestionOwner = nil
        }
    }

    /// A finished tool: the reporting agent's question is closed, and a finished AskUserQuestion
    /// is remembered so its async PreToolUse, landing late, does not reopen it.
    func closeClaudeQuestion(store: ClaudeHookSessionStore, parsed: ClaudeHookParsedInput) {
        guard parsed.object?["tool_name"] as? String == "AskUserQuestion", let sessionId = parsed.sessionId,
              let toolUseId = parsed.object?["tool_use_id"] as? String, !toolUseId.isEmpty else {
            return clearClaudePendingQuestion(store: store, parsed: parsed)
        }
        let owner = ClaudePermissionRequest.owner(of: parsed.object)
        try? store.update(sessionId: sessionId) {
            // In the same update as the mark, so a PreToolUse that saved the question meanwhile loses it.
            if $0.questionOwner == owner {
                $0.pendingQuestion = nil
                $0.pendingQuestionLabels = nil
                $0.pendingQuestionOwner = nil
            }
            // A few, since agents can ask in parallel; a late PreToolUse trails its own call closely.
            $0.answeredQuestionToolUseIds = Array((($0.answeredQuestionToolUseIds ?? []).filter { $0 != toolUseId } + [toolUseId]).suffix(8))
        }
    }

    /// Claude Code's PreToolUse for AskUserQuestion: saves the question, keyed by the asking agent,
    /// for the Notification right after it (Claude reports the dialog as a generic
    /// `permission_prompt`). False for any other tool. A call that already finished is not saved.
    func saveClaudePendingQuestion(_ ctx: AgentHookContext, workspaceId: String) -> Bool {
        guard ctx.parsed.object?["tool_name"] as? String == "AskUserQuestion",
              let question = describeAskUserQuestion(ctx.parsed.object),
              let sessionId = ctx.parsed.sessionId else { return false }
        let toolUseId = (ctx.parsed.object?["tool_use_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // Keep SessionStart's surface: "" would aim notifications at the wrong workspace.
        try? ctx.store.upsert(
            sessionId: sessionId, workspaceId: workspaceId, surfaceId: ctx.store.lookup(sessionId: sessionId)?.surfaceId ?? "",
            cwd: ctx.parsed.cwd, lastSubtitle: "Waiting", lastBody: question,
            pendingQuestion: (question, askUserQuestionOptionLabels(ctx.parsed.object), ClaudePermissionRequest.owner(of: ctx.parsed.object), toolUseId)
        )
        return true
    }

    /// Whether the open question is what this Notification shows: only when the asking agent is the
    /// one notifying, and no other agent of the session has an approval open. Claude's Notification
    /// may carry no agent id, and a prompt reported as a question lets socket text reach the dialog.
    func claudeQuestionIsNotifying(_ session: ClaudeHookSessionRecord, _ parsed: ClaudeHookParsedInput) -> Bool {
        let owner = ClaudePermissionRequest.owner(of: parsed.object)
        guard session.questionOwner == owner else { return false }
        let sessionId = parsed.object?["session_id"] as? String ?? session.sessionId
        return !claudeOtherAgentHasRequest(sessionId: sessionId, owner: owner)
    }

    /// Whether, once the main agent's turn ended, a helper of its session still has a request open.
    func claudeHelperRequestOpen(rawInput: String) -> Bool {
        guard let request = ClaudePermissionRequest(rawInput: rawInput) else { return false }
        return claudeOtherAgentHasRequest(sessionId: request.sessionId, owner: request.owner)
    }

    /// Whether an agent of the session other than `owner` has a request recorded. A directory that
    /// fails its ownership checks or cannot be listed counts as one, as in `claudeToolEndsStop`.
    func claudeOtherAgentHasRequest(sessionId: String, owner: String) -> Bool {
        switch ClaudePermissionRequest.openDirectory(create: false) {
        case .missing:
            return false
        case .untrusted:
            return true
        case .trusted(let directory):
            defer { close(directory) }
            guard let names = ClaudePermissionRequest.recordNames(in: directory) else { return true }
            let prefix = ClaudePermissionRequest.sessionPrefix(sessionId)
            let own = ClaudePermissionRequest.fileName(sessionId: sessionId, owner: owner)
            return names.contains { $0.hasPrefix(prefix) && $0 != own }
        }
    }

    func recordClaudePermissionRequest(rawInput: String) {
        guard let request = ClaudePermissionRequest(rawInput: rawInput),
              case .trusted(let directory) = ClaudePermissionRequest.openDirectory(create: true) else { return }
        defer { close(directory) }
        request.write(in: directory)
    }

    /// Whether a finished tool may end the surface's stop for input. The agent that ran it has
    /// moved past any request it raised (a denied tool fires no hook, so its next tool counts too),
    /// so its own record goes first. The stop then ends only if no agent still has a request open.
    /// With no records at all (an older Claude Code, a persistent install without the
    /// PermissionRequest hook, or no surface id) every finished tool ends it. A directory that
    /// fails its ownership checks holds the stop.
    func claudeToolEndsStop(rawInput: String) -> Bool {
        switch ClaudePermissionRequest.openDirectory(create: false) {
        case .missing:
            return true
        case .untrusted:
            return false
        case .trusted(let directory):
            defer { close(directory) }
            if let request = ClaudePermissionRequest(rawInput: rawInput) {
                unlinkat(directory, request.fileName, 0)
            }
            return ClaudePermissionRequest.recordNames(in: directory)?.isEmpty == true
        }
    }

    /// Claude Code's SubagentStop: the helper ended, so a request it raised, say for a tool the
    /// user denied, is no longer up. It only drops that record; the next finished tool decides
    /// whether the stop ends. Without an `agent_id` it drops nothing.
    func forgetClaudeSubagentPermissionRequest(rawInput: String) {
        guard let request = ClaudePermissionRequest(rawInput: rawInput), request.owner != "main",
              case .trusted(let directory) = ClaudePermissionRequest.openDirectory(create: false) else { return }
        defer { close(directory) }
        unlinkat(directory, request.fileName, 0)
    }

    /// The prompt, the turn or the session ended, so none of this session's requests is still
    /// up. Only the reporting session's records go: a nested `claude -p` in the same terminal
    /// must not drop its parent's. `keepingHelpers` drops only the reporting agent's own record.
    func forgetClaudePermissionRequests(rawInput: String, keepingHelpers: Bool = false) {
        guard let request = ClaudePermissionRequest(rawInput: rawInput),
              case .trusted(let directory) = ClaudePermissionRequest.openDirectory(create: false) else { return }
        defer { close(directory) }
        let prefix = ClaudePermissionRequest.sessionPrefix(request.sessionId)
        for name in ClaudePermissionRequest.recordNames(in: directory) ?? []
        where name.hasPrefix(prefix) && (!keepingHelpers || name == request.fileName) {
            unlinkat(directory, name, 0)
        }
    }
}

extension ClaudeHookSessionRecord {
    var questionOwner: String { pendingQuestionOwner ?? "main" }
}

extension ClaudeHookSessionStore {
    /// Changes an existing record under the lock; a session with no record is left alone.
    func update(sessionId: String, _ change: (inout ClaudeHookSessionRecord) -> Void) throws {
        let normalized = normalizeSessionId(sessionId)
        try withLockedState { state in
            guard var record = state.sessions[normalized] else { return }
            change(&record)
            state.sessions[normalized] = record
        }
    }
}

/// An approval's tool call as the `agent.needs_input` `request` param carries it.
struct PermissionDetail: Codable, Equatable {
    struct Argument: Codable, Equatable {
        let name: String
        let value: String
    }

    let tool: String
    var command: String? = nil
    var path: String? = nil
    var arguments: [Argument]? = nil
    /// Identifies this request across repeat reports of it; not part of the socket `request` param.
    var id: String? = nil

    var params: [String: Any] {
        var params: [String: Any] = ["tool": tool]
        if let command { params["command"] = command }
        if let path { params["path"] = path }
        if let arguments { params["arguments"] = arguments.map { ["name": $0.name, "value": $0.value] } }
        return params
    }
}

/// A Claude Code tool approval as its PermissionRequest described it (`describePermissionRequest`).
struct ClaudePendingPermission: Codable, Equatable {
    /// `ClaudePermissionRequest.owner` of the agent that asked.
    let owner: String
    let tool: String
    let body: String
    let savedAt: TimeInterval
    var detail: PermissionDetail? = nil
    /// Its text was already sent; only the request id remains.
    var used = false
}

/// An open Claude Code permission request, kept as one small file per (session, agent) in a
/// per-surface directory under TMPDIR between the PermissionRequest hook and that agent's next
/// finished tool. Only file names are ever read back: `<session hash>-<session and agent hash>.json`.
/// The directory is trusted only when it is a real directory this user owns with no group or
/// other access, since its contents decide whether a stop for input ends.
struct ClaudePermissionRequest {
    let sessionId: String
    /// The payload's `agent_id` for a subagent, `main` for the main agent.
    let owner: String
    let toolName: String

    enum Directory {
        /// No surface id, or no request was ever recorded for the surface.
        case missing
        /// It exists but is not one this user's hook made; it holds the stop.
        case untrusted
        case trusted(Int32)
    }

    /// From a hook payload; nil when it is not a JSON object.
    init?(rawInput: String) {
        guard let data = rawInput.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        sessionId = object["session_id"] as? String ?? ""
        owner = Self.owner(of: object)
        toolName = object["tool_name"] as? String ?? ""
    }

    /// The payload's `agent_id` for a subagent, `main` for the main agent.
    static func owner(of object: [String: Any]?) -> String {
        (object?["agent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "main"
    }

    private static func hexDigest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The file name prefix all of one session's records share.
    static func sessionPrefix(_ sessionId: String) -> String { "\(hexDigest(sessionId))-" }

    var fileName: String { Self.fileName(sessionId: sessionId, owner: owner) }

    static func fileName(sessionId: String, owner: String) -> String {
        "\(sessionPrefix(sessionId))\(hexDigest("\(sessionId)\0\(owner)")).json"
    }

    /// `$TMPDIR/programa-claude-permission-<hash of PROGRAMA_SURFACE_ID>`; nil without a surface
    /// id. The id is hashed because it comes from the environment and names a path.
    static func directoryPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let surface = environment["PROGRAMA_SURFACE_ID"], !surface.isEmpty else { return nil }
        let base = environment["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 } ?? NSTemporaryDirectory()
        return (base as NSString).appendingPathComponent("programa-claude-permission-\(hexDigest(surface))")
    }

    /// Opens the surface's directory without following a symlink, and checks the opened
    /// directory itself, so the checks and every later `*at` call see the same directory.
    /// Only PermissionRequest creates it, and nothing removes it: removing it could make a
    /// concurrent request's write fail, which would end a stop early.
    static func openDirectory(create: Bool) -> Directory {
        guard let path = directoryPath() else { return .missing }
        if create, mkdir(path, 0o700) != 0, errno != EEXIST { return .untrusted }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .untrusted }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
              (info.st_mode & 0o077) == 0 else {
            close(fd)
            return .untrusted
        }
        return .trusted(fd)
    }

    /// The record files in the directory, by name; temporary files are skipped. Nil when the
    /// directory cannot be listed, which callers treat as a request still open.
    static func recordNames(in directory: Int32) -> [String]? {
        let listing = dup(directory)
        guard listing >= 0 else { return nil }
        guard let stream = fdopendir(listing) else {
            close(listing)
            return nil
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else { break }
            var raw = entry.pointee.d_name
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &raw) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name.hasSuffix(".json") { names.append(name) }
        }
        return errno == 0 ? names : nil
    }

    /// Writes a temporary 0600 file in the directory and renames it over this agent's record, so
    /// the record appears whole or not at all. Best-effort: a failure leaves no record.
    func write(in directory: Int32) {
        let fields = ["session_id": sessionId, "owner": owner, "tool_name": toolName]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        let temporary = "\(fileName).\(getpid()).\(UInt32.random(in: 0...UInt32.max)).tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard written == data.count, renameat(directory, temporary, directory, fileName) == 0 else {
            unlinkat(directory, temporary, 0)
            return
        }
    }
}
