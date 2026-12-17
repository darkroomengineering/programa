//! MCP capability tiers (`observe` < `collaborate` < `full`), as on macOS
//! (CLI-MCP/MCPCapabilityTier.swift, docs/mcp-server.md): `--tier` or `PROGRAMA_MCP_TIER` picks
//! which tools `programa-mcp` lists and lets an agent call. The classification is the macOS one,
//! so a tool needs the same tier on both platforms.

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Tier {
    Observe,
    Collaborate,
    Full,
}

pub const ENV: &str = "PROGRAMA_MCP_TIER";
const VALID: &str = "observe, collaborate, full";

impl Tier {
    pub fn name(self) -> &'static str {
        match self {
            Tier::Observe => "observe",
            Tier::Collaborate => "collaborate",
            Tier::Full => "full",
        }
    }

    fn parse(value: &str) -> Option<Tier> {
        match value.to_ascii_lowercase().as_str() {
            "observe" => Some(Tier::Observe),
            "collaborate" => Some(Tier::Collaborate),
            "full" => Some(Tier::Full),
            _ => None,
        }
    }

    pub fn allows(self, tool: &str, method: Option<&str>) -> bool {
        self >= minimum_tier(tool, method)
    }
}

/// The tier and where it came from (for the startup log line), or the usage error.
/// `--tier <v>` or `--tier=<v>` (the last one wins) beats `PROGRAMA_MCP_TIER`; the default is `full`.
/// Matching is case-insensitive, and an unknown or missing value is an error, never a fallback.
pub fn resolve(args: &[String], env: Option<String>) -> Result<(Tier, String), String> {
    let missing = || format!("Missing value for --tier. Valid tiers: {VALID}.");
    let mut flag: Option<String> = None;
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if arg == "--tier" {
            let value = args.get(index + 1).map(|v| v.trim()).unwrap_or_default();
            if value.is_empty() {
                return Err(missing());
            }
            flag = Some(value.to_owned());
            index += 2;
            continue;
        }
        if let Some(value) = arg.strip_prefix("--tier=") {
            let value = value.trim();
            if value.is_empty() {
                return Err(missing());
            }
            flag = Some(value.to_owned());
        }
        index += 1;
    }
    let invalid = |value: &str, source: &str| {
        format!("Invalid MCP capability tier '{value}' from {source}. Valid tiers: {VALID}.")
    };
    if let Some(value) = flag {
        return Tier::parse(&value)
            .map(|tier| (tier, "--tier argument".to_owned()))
            .ok_or_else(|| invalid(&value, "--tier"));
    }
    if let Some(value) = env.as_deref().map(str::trim).filter(|v| !v.is_empty()) {
        return Tier::parse(value)
            .map(|tier| (tier, format!("{ENV} override")))
            .ok_or_else(|| invalid(value, ENV));
    }
    Ok((Tier::Full, "default".to_owned()))
}

/// Matches the macOS focus-intent socket methods.
const FOCUS_METHODS: &[&str] = &[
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
];

const DESTRUCTIVE: &[&str] = &[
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
];

const MUTATION: &[&str] = &[
    "set", "clear", "update", "report", "write", "send", "create", "add", "put", "post", "patch",
    "mark", "apply", "save", "trigger", "start", "stop", "finish", "claim", "spawn", "move",
    "reorder", "rename", "split", "resize", "swap", "break", "join", "open", "refresh", "kick",
];

/// Every macOS tool's explicit tier; the destructive and focus checks run before this table.
const EXPLICIT: &[(&str, Tier)] = {
    use Tier::{Collaborate as C, Full as F, Observe as O};
    &[
        ("docs_search", O),
        ("skills_search", O),
        ("memory_recall", O),
        ("system_ping", O),
        ("system_capabilities", O),
        ("system_identify", O),
        ("system_tree", O),
        ("window_list", O),
        ("window_current", O),
        ("window_create", C),
        ("window_close", F),
        ("workspace_list", O),
        ("workspace_current", O),
        ("workspace_list_status", O),
        ("workspace_list_log", O),
        ("workspace_sidebar_state", O),
        ("workspace_list_meta_blocks", O),
        ("agent_task_list", O),
        ("agent_task_wait", O),
        ("workspace_create", C),
        ("workspace_move_to_window", C),
        ("workspace_reorder", C),
        ("workspace_rename", C),
        ("workspace_equalize_splits", C),
        ("workspace_set_status", C),
        ("workspace_clear_status", C),
        ("workspace_log", C),
        ("workspace_set_progress", C),
        ("workspace_clear_progress", C),
        ("workspace_set_agent_pid", C),
        ("workspace_clear_agent_pid", C),
        ("workspace_report_meta_block", C),
        ("workspace_clear_meta_block", C),
        ("agent_spawn", C),
        ("agent_task_start", C),
        ("agent_task_claim", C),
        ("agent_task_update", C),
        ("agent_task_finish", C),
        ("agent_task_finish_session", C),
        ("agent_needs_input", C),
        ("agent_ask", C),
        ("workspace_close", F),
        ("workspace_action", F),
        ("workspace_clear_log", F),
        ("workspace_reset_sidebar", F),
        ("worktree_list", O),
        ("worktree_create", C),
        ("worktree_remove", F),
        ("layout_list", O),
        ("layout_save", C),
        ("layout_apply", C),
        ("snapshot_list", O),
        ("snapshot_restore", F),
        ("surface_list", O),
        ("surface_current", O),
        ("surface_health", O),
        ("surface_read_text", O),
        ("surface_wait", O),
        ("surface_split", C),
        ("surface_create", C),
        ("surface_move", C),
        ("surface_reorder", C),
        ("surface_refresh", C),
        ("surface_send_text", C),
        ("surface_send_paste", C),
        ("surface_send_key", C),
        ("surface_report_tty", C),
        ("surface_ports_kick", C),
        ("surface_trigger_flash", C),
        ("surface_report_pwd", C),
        ("surface_report_shell_state", C),
        ("surface_report_git_branch", C),
        ("surface_clear_git_branch", C),
        ("surface_report_pr", C),
        ("surface_clear_pr", C),
        ("surface_report_ports", C),
        ("surface_clear_ports", C),
        ("surface_report_agent_state", C),
        ("surface_clear_agent_state", C),
        ("surface_close", F),
        ("surface_action", F),
        ("tab_action", F),
        ("surface_clear_history", F),
        ("pane_list", O),
        ("pane_surfaces", O),
        ("pane_create", C),
        ("pane_resize", C),
        ("pane_swap", C),
        ("pane_break", C),
        ("pane_join", C),
        ("pane_close", F),
        ("notification_list", O),
        ("notification_create", C),
        ("notification_create_for_surface", C),
        ("notification_create_for_target", C),
        ("notification_clear", C),
        ("review_comment_list", O),
        ("review_comments", O),
        ("review_refresh", C),
        ("review_comment_add", C),
        ("review_send_comments", C),
        ("review_open", C),
        ("review_comment_remove", F),
        ("asset_open", C),
        ("model_open", C),
        ("markdown_open", C),
    ]
};

fn segments(identifier: &str) -> impl Iterator<Item = &str> {
    identifier
        .split(['_', '.', '-'])
        .filter(|segment| !segment.is_empty())
}

fn destructive(identifier: &str) -> bool {
    segments(identifier).any(|segment| DESTRUCTIVE.contains(&segment))
}

fn observe_pattern(name: &str) -> bool {
    if segments(name).any(|segment| MUTATION.contains(&segment)) {
        return false;
    }
    const SUFFIXES: &[&str] = &[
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
    ];
    const INFIXES: &[&str] = &["_read_", "_get_", "_inspect_", "_list_", "_log_"];
    SUFFIXES.iter().any(|suffix| name.ends_with(suffix))
        || INFIXES.iter().any(|infix| name.contains(infix))
}

fn collaborate_pattern(name: &str) -> bool {
    ["notification_", "review_comment", "ultron_"]
        .iter()
        .any(|prefix| name.starts_with(prefix))
}

/// The lowest tier that lists and runs a tool. Focus-moving and destructive tools always need
/// `full`; then the explicit table; then read-only and coordination name patterns; anything else
/// fails closed to `full`.
pub fn minimum_tier(tool: &str, method: Option<&str>) -> Tier {
    let name = tool.trim().to_ascii_lowercase();
    let method = method.map(|method| method.trim().to_ascii_lowercase());
    if name.starts_with("focus_") {
        return Tier::Full;
    }
    if let Some(method) = &method {
        if FOCUS_METHODS.contains(&method.as_str()) || destructive(method) {
            return Tier::Full;
        }
    }
    if destructive(&name) {
        return Tier::Full;
    }
    if let Some((_, tier)) = EXPLICIT.iter().find(|(tool, _)| *tool == name) {
        return *tier;
    }
    if observe_pattern(&name) {
        return Tier::Observe;
    }
    if collaborate_pattern(&name) {
        return Tier::Collaborate;
    }
    Tier::Full
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|arg| (*arg).to_owned()).collect()
    }

    #[test]
    fn the_flag_beats_the_environment_and_full_is_the_default() {
        assert_eq!(resolve(&[], None), Ok((Tier::Full, "default".into())));
        assert_eq!(
            resolve(&[], Some(" Observe ".into())),
            Ok((Tier::Observe, "PROGRAMA_MCP_TIER override".into()))
        );
        assert_eq!(resolve(&[], Some("  ".into())).unwrap().0, Tier::Full);
        assert_eq!(
            resolve(&args(&["--tier", "COLLABORATE"]), Some("observe".into())),
            Ok((Tier::Collaborate, "--tier argument".into()))
        );
        assert_eq!(
            resolve(&args(&["--tier=observe", "--tier", "full"]), None)
                .unwrap()
                .0,
            Tier::Full
        );
    }

    #[test]
    fn a_missing_or_unknown_tier_is_an_error() {
        assert!(resolve(&args(&["--tier"]), None)
            .unwrap_err()
            .starts_with("Missing value for --tier"));
        assert!(resolve(&args(&["--tier="]), None).is_err());
        assert_eq!(
            resolve(&args(&["--tier", "admin"]), None).unwrap_err(),
            "Invalid MCP capability tier 'admin' from --tier. Valid tiers: observe, collaborate, full."
        );
        assert!(resolve(&[], Some("root".into()))
            .unwrap_err()
            .contains("from PROGRAMA_MCP_TIER"));
    }

    #[test]
    fn tools_get_the_macos_tiers() {
        let cases = [
            (
                "surface_read_text",
                Some("surface.read_text"),
                Tier::Observe,
            ),
            ("workspace_list", Some("workspace.list"), Tier::Observe),
            (
                "surface_send_text",
                Some("surface.send_text"),
                Tier::Collaborate,
            ),
            (
                "worktree_create",
                Some("worktree.create"),
                Tier::Collaborate,
            ),
            ("focus_window", Some("window.focus"), Tier::Full),
            ("focus_review_open", Some("review.open"), Tier::Full),
            ("worktree_remove", Some("worktree.remove"), Tier::Full),
            (
                "surface_clear_history",
                Some("surface.clear_history"),
                Tier::Full,
            ),
            // Windows-only methods: destructive names, read-only patterns, and fail-closed.
            ("storage_clean", Some("storage.clean"), Tier::Full),
            ("storage_scan", Some("storage.scan"), Tier::Observe),
            ("ports_list", Some("ports.list"), Tier::Observe),
            ("ports_stop", Some("ports.stop"), Tier::Full),
            ("notification_mark_read", None, Tier::Collaborate),
        ];
        for (tool, method, tier) in cases {
            assert_eq!(minimum_tier(tool, method), tier, "{tool}");
        }
        assert!(Tier::Collaborate.allows("surface_read_text", None));
        assert!(!Tier::Collaborate.allows("focus_surface", Some("surface.focus")));
    }
}
