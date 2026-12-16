import Foundation

/// Errors raised when parsing MCP capability tier configuration from CLI arguments
/// or environment variables.
nonisolated enum MCPCapabilityTierError: Error, Equatable, CustomStringConvertible, Sendable {
    case missingTierValue
    case invalidTier(value: String, source: String)

    var description: String {
        let valid = MCPCapabilityTier.allCases.map(\.rawValue).joined(separator: ", ")
        switch self {
        case .missingTierValue:
            return "Missing value for --tier. Valid tiers: \(valid)."
        case .invalidTier(let value, let source):
            return "Invalid MCP capability tier '\(value)' from \(source). Valid tiers: \(valid)."
        }
    }
}

/// Capability tier controlling which MCP tools `programa-mcp` advertises in
/// `tools/list` and permits in `tools/call`.
///
/// Tiers are strictly cumulative (`observe < collaborate < full`):
/// - `observe`: read-only inspection, search, telemetry reads, and passive waits.
/// - `collaborate`: non-destructive coordination (creating workspaces/panes/worktrees,
///   sending terminal input, posting notifications/review comments, updating sidebar
///   metadata, and coordinating agent tasks).
/// - `full`: everything in `collaborate`, plus focus-stealing (`focus_*`) and
///   destructive/cleanup/reset/restore operations. Unclassified tools fail closed to `full`.
///
/// Kept Foundation-only (no `import MCP`) so it compiles into both `programa-mcp`
/// and `programaTests`.
nonisolated enum MCPCapabilityTier: String, CaseIterable, Comparable, Codable, Sendable {
    case observe = "observe"
    case collaborate = "collaborate"
    case full = "full"

    static let environmentVariableName = "PROGRAMA_MCP_TIER"

    private var rank: Int {
        switch self {
        case .observe: return 0
        case .collaborate: return 1
        case .full: return 2
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rank < rhs.rank
    }

    /// Resolves the active capability tier from CLI arguments and environment.
    ///
    /// Precedence:
    /// 1. `--tier <value>` or `--tier=<value>` in `arguments` (last occurrence wins).
    /// 2. `PROGRAMA_MCP_TIER` in `environment` (trimmed; whitespace-only treated as unset).
    /// 3. `.full` when neither is provided.
    ///
    /// Parsing is case-insensitive. Unknown or missing values return `.failure` so
    /// misconfiguration fails loudly at startup instead of silently widening or narrowing access.
    static func resolve(
        arguments: [String],
        environment: [String: String]
    ) -> Result<MCPCapabilityTier, MCPCapabilityTierError> {
        var cliRawValue: String?
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--tier" {
                guard index + 1 < arguments.count else {
                    return .failure(.missingTierValue)
                }
                let next = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if next.isEmpty {
                    return .failure(.missingTierValue)
                }
                cliRawValue = next
                index += 2
                continue
            }
            if arg.hasPrefix("--tier=") {
                let value = String(arg.dropFirst("--tier=".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if value.isEmpty {
                    return .failure(.missingTierValue)
                }
                cliRawValue = value
            }
            index += 1
        }

        if let cliRawValue {
            guard let parsed = MCPCapabilityTier(rawValue: cliRawValue.lowercased()) else {
                return .failure(.invalidTier(value: cliRawValue, source: "--tier"))
            }
            return .success(parsed)
        }

        if let envRawValue = environment[environmentVariableName]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envRawValue.isEmpty {
            guard let parsed = MCPCapabilityTier(rawValue: envRawValue.lowercased()) else {
                return .failure(.invalidTier(value: envRawValue, source: environmentVariableName))
            }
            return .success(parsed)
        }

        return .success(.full)
    }

    /// Human-readable origin label describing where the resolved tier came from
    /// (for startup logging to stderr).
    static func resolveOrigin(arguments: [String], environment: [String: String]) -> String {
        if arguments.contains(where: { $0 == "--tier" || $0.hasPrefix("--tier=") }) {
            return "--tier argument"
        }
        if let envRaw = environment[environmentVariableName]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envRaw.isEmpty {
            return "\(environmentVariableName) override"
        }
        return "default"
    }

    /// Returns whether this tier permits advertising and calling the given tool.
    func allows(toolName: String, socketMethod: String? = nil) -> Bool {
        self >= Self.minimumTier(forToolName: toolName, socketMethod: socketMethod)
    }

    /// Returns the minimum capability tier required to expose and invoke `name`.
    ///
    /// Policy order:
    /// 1. Focus-stealing tools (`focus_*` or focus-intent socket methods) and destructive
    ///    operations (close/kill/delete/remove/clean/revert/destroy/reset/restore) always
    ///    require `.full`.
    /// 2. Explicit catalog classification covers every built-in MCP tool deterministically.
    /// 3. Heuristic fallbacks classify future/extension read-only (`observe`) and
    ///    non-destructive coordination (`collaborate`) tools after the `.full` checks above.
    /// 4. Any unclassified tool fails closed to `.full`.
    static func minimumTier(forToolName name: String, socketMethod: String? = nil) -> MCPCapabilityTier {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedMethod = socketMethod?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. Focus-stealing and destructive hard boundaries always require `.full`.
        if normalizedName.hasPrefix("focus_") {
            return .full
        }
        if let normalizedMethod, focusIntentSocketMethods.contains(normalizedMethod) {
            return .full
        }
        if hasDestructiveSegment(in: normalizedName) {
            return .full
        }
        if let normalizedMethod, hasDestructiveSegment(in: normalizedMethod) {
            return .full
        }

        // 2. Explicit catalog classification for every built-in and planned tool.
        if let explicit = explicitMinimumTiers[normalizedName] {
            return explicit
        }

        // 3. Safe pattern fallbacks for future/extension tools (destructive/focus already gated above).
        if matchesObservePattern(normalizedName) {
            return .observe
        }
        if matchesCollaboratePattern(normalizedName) {
            return .collaborate
        }

        // 4. Fail closed for any unclassified tool.
        return .full
    }

    // MARK: - Classification tables & rules

    /// Matches `FocusTools.swift` / `focusIntentV2Methods` in `Sources/TerminalController.swift`.
    private static let focusIntentSocketMethods: Set<String> = [
        "window.focus",
        "workspace.select",
        "workspace.next",
        "workspace.previous",
        "workspace.last",
        "surface.focus",
        "pane.focus",
        "pane.last",
        "review.open",
        "worktree.open",
    ]

    /// Segment tokens indicating destructive, cleanup, or session-restoring operations.
    private static let destructiveSegments: Set<String> = [
        "close",
        "kill",
        "delete",
        "remove",
        "clean",
        "revert",
        "destroy",
        "reset",
        "restore",
        "purge",
        "wipe",
        "terminate",
    ]

    /// Explicit tier table covering every tool in `ToolCatalog.all` (107 socket tools),
    /// `DocsSearchTool`, and known local/Phase 5 tools.
    private static let explicitMinimumTiers: [String: MCPCapabilityTier] = [
        // Local search & memory tools
        "docs_search": .observe,
        "skills_search": .observe,
        "memory_recall": .observe,
        "memory_append": .collaborate,

        // SystemTools (all read-only)
        "system_ping": .observe,
        "system_capabilities": .observe,
        "system_identify": .observe,
        "system_tree": .observe,

        // WindowTools
        "window_list": .observe,
        "window_current": .observe,
        "window_create": .collaborate,
        "window_close": .full,

        // WorkspaceTools & agent task board
        "workspace_list": .observe,
        "workspace_current": .observe,
        "workspace_list_status": .observe,
        "workspace_list_log": .observe,
        "workspace_sidebar_state": .observe,
        "workspace_list_meta_blocks": .observe,
        "agent_task_list": .observe,
        "agent_task_wait": .observe,
        "workspace_create": .collaborate,
        "workspace_move_to_window": .collaborate,
        "workspace_reorder": .collaborate,
        "workspace_rename": .collaborate,
        "workspace_equalize_splits": .collaborate,
        "workspace_set_status": .collaborate,
        "workspace_clear_status": .collaborate,
        "workspace_log": .collaborate,
        "workspace_set_progress": .collaborate,
        "workspace_clear_progress": .collaborate,
        "workspace_set_agent_pid": .collaborate,
        "workspace_clear_agent_pid": .collaborate,
        "workspace_report_meta_block": .collaborate,
        "workspace_clear_meta_block": .collaborate,
        "agent_spawn": .collaborate,
        "agent_task_start": .collaborate,
        "agent_task_claim": .collaborate,
        "agent_task_update": .collaborate,
        "agent_task_finish": .collaborate,
        "agent_task_finish_session": .collaborate,
        "agent_needs_input": .collaborate,
        "agent_ask": .collaborate,
        "workspace_close": .full,
        "workspace_action": .full, // includes close_others / close_above / close_below
        "workspace_clear_log": .full, // clears entire activity log
        "workspace_reset_sidebar": .full, // clears all sidebar context

        // WorktreeTools
        "worktree_list": .observe,
        "worktree_create": .collaborate,
        "worktree_remove": .full,

        // LayoutTools
        "layout_list": .observe,
        "layout_save": .collaborate,
        "layout_apply": .collaborate,

        // SnapshotTools
        "snapshot_list": .observe,
        "snapshot_restore": .full,

        // SurfaceTools
        "surface_list": .observe,
        "surface_current": .observe,
        "surface_health": .observe,
        "surface_read_text": .observe,
        "surface_wait": .observe,
        "surface_split": .collaborate,
        "surface_create": .collaborate,
        "surface_move": .collaborate,
        "surface_reorder": .collaborate,
        "surface_refresh": .collaborate,
        "surface_send_text": .collaborate,
        "surface_send_paste": .collaborate,
        "surface_send_key": .collaborate,
        "surface_report_tty": .collaborate,
        "surface_ports_kick": .collaborate,
        "surface_trigger_flash": .collaborate,
        "surface_report_pwd": .collaborate,
        "surface_report_shell_state": .collaborate,
        "surface_report_git_branch": .collaborate,
        "surface_clear_git_branch": .collaborate,
        "surface_report_pr": .collaborate,
        "surface_clear_pr": .collaborate,
        "surface_report_ports": .collaborate,
        "surface_clear_ports": .collaborate,
        "surface_report_agent_state": .collaborate,
        "surface_clear_agent_state": .collaborate,
        "surface_close": .full,
        "surface_action": .full, // includes close_left / close_right / close_others
        "tab_action": .full, // alias of surface_action
        "surface_clear_history": .full, // clears terminal scrollback

        // PaneTools
        "pane_list": .observe,
        "pane_surfaces": .observe,
        "pane_create": .collaborate,
        "pane_resize": .collaborate,
        "pane_swap": .collaborate,
        "pane_break": .collaborate,
        "pane_join": .collaborate,
        "pane_close": .full,

        // NotificationTools
        "notification_list": .observe,
        "notification_create": .collaborate,
        "notification_create_for_surface": .collaborate,
        "notification_create_for_target": .collaborate,
        "notification_clear": .collaborate,

        // ReviewTools
        "review_comment_list": .observe,
        "review_comments": .observe,
        "review_refresh": .collaborate,
        "review_comment_add": .collaborate,
        "review_send_comments": .collaborate,
        "review_open": .collaborate,
        "review_comment_remove": .full,

        // UltronReceiptTools
        "ultron_receipt_list": .observe,
        "ultron_receipt_record": .collaborate,

        // Inline / viewer tools
        "asset_open": .collaborate,
        "model_open": .collaborate,
        "markdown_open": .collaborate,

        // FocusTools (all focus-stealing)
        "focus_window": .full,
        "focus_workspace_select": .full,
        "focus_workspace_next": .full,
        "focus_workspace_previous": .full,
        "focus_workspace_last": .full,
        "focus_surface": .full,
        "focus_pane": .full,
        "focus_pane_last": .full,
        "focus_review_open": .full,
        "focus_worktree_open": .full,
    ]

    private static func segments(of identifier: String) -> [Substring] {
        identifier.split { $0 == "_" || $0 == "." || $0 == "-" }
    }

    private static func hasDestructiveSegment(in identifier: String) -> Bool {
        segments(of: identifier).contains { destructiveSegments.contains(String($0)) }
    }

    private static let mutationSegments: Set<String> = [
        "set",
        "clear",
        "update",
        "report",
        "write",
        "send",
        "create",
        "add",
        "append",
        "put",
        "post",
        "patch",
        "mark",
        "apply",
        "save",
        "trigger",
        "start",
        "stop",
        "finish",
        "claim",
        "spawn",
        "move",
        "reorder",
        "rename",
        "split",
        "resize",
        "swap",
        "break",
        "join",
        "open",
        "refresh",
        "kick",
    ]

    private static func matchesObservePattern(_ name: String) -> Bool {
        if segments(of: name).contains(where: { mutationSegments.contains(String($0)) }) {
            return false
        }
        let observeSuffixes = [
            "_list",
            "_current",
            "_read",
            "_status",
            "_state",
            "_info",
            "_get",
            "_inspect",
            "_scan",
            "_diff",
            "_events",
            "_logs",
            "_snapshot",
            "_search",
            "_recall",
            "_health",
            "_wait",
        ]
        if observeSuffixes.contains(where: { name.hasSuffix($0) }) {
            return true
        }
        let observeInfixTokens = ["_read_", "_get_", "_inspect_", "_list_", "_log_"]
        if observeInfixTokens.contains(where: { name.contains($0) }) {
            return true
        }
        return false
    }

    private static func matchesCollaboratePattern(_ name: String) -> Bool {
        let collaboratePrefixes = [
            "notification_",
            "review_comment",
            "ultron_",
        ]
        return collaboratePrefixes.contains(where: { name.hasPrefix($0) })
    }
}
