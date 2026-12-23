// GENERATED FILE — do not edit by hand.
// Source of truth: contracts/v2/methods.json
// Regenerate with: python3 scripts/gen-v2-contract.py
// Verify with:      scripts/check-v2-contract.sh

import Foundation

/// Named constants for every v2 socket method, generated from
/// contracts/v2/methods.json. The CLI sends v2 methods through these constants
/// (rather than repeating string literals) so a contract rename shows up as a
/// compile error at every call site instead of a silent runtime mismatch.
enum V2MethodNames {
    static let agentAsk = "agent.ask"
    static let agentAskClose = "agent.ask.close"
    static let agentDetectionClassify = "agent.detection.classify"
    static let agentDetectionList = "agent.detection.list"
    static let agentEvent = "agent.event"
    static let agentNeedsInput = "agent.needs_input"
    static let agentPrompt = "agent.prompt"
    static let agentSpawn = "agent.spawn"
    static let agentTaskClaim = "agent.task.claim"
    static let agentTaskFinish = "agent.task.finish"
    static let agentTaskFinishSession = "agent.task.finish_session"
    static let agentTaskList = "agent.task.list"
    static let agentTaskStart = "agent.task.start"
    static let agentTaskUpdate = "agent.task.update"
    static let agentTaskWait = "agent.task.wait"
    static let appBrowsers = "app.browsers"
    static let appFocusOverrideSet = "app.focus_override.set"
    static let appReloadConfig = "app.reload_config"
    static let appSimulateActive = "app.simulate_active"
    static let assetOpen = "asset.open"
    static let authLogin = "auth.login"
    static let blueprintLaunch = "blueprint.launch"
    static let blueprintList = "blueprint.list"
    static let boardStatus = "board.status"
    static let boardTaskClaim = "board.task.claim"
    static let boardTaskComplete = "board.task.complete"
    static let boardTaskCreate = "board.task.create"
    static let boardTaskFail = "board.task.fail"
    static let boardTaskList = "board.task.list"
    static let boardTaskPost = "board.task.post"
    static let boardTaskRenew = "board.task.renew"
    static let browseeTrustKey = "browsee.trust_key"
    static let debugAppActivate = "debug.app.activate"
    static let debugBonsplitUnderflowCount = "debug.bonsplit_underflow.count"
    static let debugBonsplitUnderflowReset = "debug.bonsplit_underflow.reset"
    static let debugCommandPaletteRenameInputDeleteBackward = "debug.command_palette.rename_input.delete_backward"
    static let debugCommandPaletteRenameInputInteract = "debug.command_palette.rename_input.interact"
    static let debugCommandPaletteRenameInputSelection = "debug.command_palette.rename_input.selection"
    static let debugCommandPaletteRenameTabOpen = "debug.command_palette.rename_tab.open"
    static let debugCommandPaletteResults = "debug.command_palette.results"
    static let debugCommandPaletteSelection = "debug.command_palette.selection"
    static let debugCommandPaletteToggle = "debug.command_palette.toggle"
    static let debugCommandPaletteVisible = "debug.command_palette.visible"
    static let debugEmptyPanelCount = "debug.empty_panel.count"
    static let debugEmptyPanelReset = "debug.empty_panel.reset"
    static let debugFlashCount = "debug.flash.count"
    static let debugFlashReset = "debug.flash.reset"
    static let debugGlassSet = "debug.glass.set"
    static let debugLayout = "debug.layout"
    static let debugNotificationBannerCount = "debug.notification.banner_count"
    static let debugNotificationBannerReset = "debug.notification.banner_reset"
    static let debugNotificationFocus = "debug.notification.focus"
    static let debugPanelSnapshot = "debug.panel_snapshot"
    static let debugPanelSnapshotReset = "debug.panel_snapshot.reset"
    static let debugPortalStats = "debug.portal.stats"
    static let debugRoutesLoad = "debug.routes.load"
    static let debugSamplesReset = "debug.samples.reset"
    static let debugSamplesStats = "debug.samples.stats"
    static let debugSettle = "debug.settle"
    static let debugShortcutSet = "debug.shortcut.set"
    static let debugShortcutSimulate = "debug.shortcut.simulate"
    static let debugSidebarSet = "debug.sidebar.set"
    static let debugSidebarVisible = "debug.sidebar.visible"
    static let debugTabTearOff = "debug.tab.tear_off"
    static let debugTerminalIsFocused = "debug.terminal.is_focused"
    static let debugTerminalReadText = "debug.terminal.read_text"
    static let debugTerminalRenderStats = "debug.terminal.render_stats"
    static let debugTerminalStreamAllow = "debug.terminal_stream.allow"
    static let debugTerminalStreamAttach = "debug.terminal_stream.attach"
    static let debugTerminalStreamClose = "debug.terminal_stream.close"
    static let debugTerminalStreamDetach = "debug.terminal_stream.detach"
    static let debugTerminalStreamInput = "debug.terminal_stream.input"
    static let debugTerminalStreamOpen = "debug.terminal_stream.open"
    static let debugTerminalStreamRead = "debug.terminal_stream.read"
    static let debugTerminalStreamReceive = "debug.terminal_stream.receive"
    static let debugTerminalStreamView = "debug.terminal_stream.view"
    static let debugTerminals = "debug.terminals"
    static let debugType = "debug.type"
    static let debugWindowScreenshot = "debug.window.screenshot"
    static let feedbackOpen = "feedback.open"
    static let feedbackSubmit = "feedback.submit"
    static let gateList = "gate.list"
    static let gateOpen = "gate.open"
    static let gateResolve = "gate.resolve"
    static let layoutApply = "layout.apply"
    static let layoutList = "layout.list"
    static let layoutSave = "layout.save"
    static let markdownOpen = "markdown.open"
    static let modelOpen = "model.open"
    static let notificationClaimBanners = "notification.claim_banners"
    static let notificationClear = "notification.clear"
    static let notificationCreate = "notification.create"
    static let notificationCreateForSurface = "notification.create_for_surface"
    static let notificationCreateForTarget = "notification.create_for_target"
    static let notificationList = "notification.list"
    static let paneBreak = "pane.break"
    static let paneCreate = "pane.create"
    static let paneFocus = "pane.focus"
    static let paneJoin = "pane.join"
    static let paneLast = "pane.last"
    static let paneList = "pane.list"
    static let paneResize = "pane.resize"
    static let paneSurfaces = "pane.surfaces"
    static let paneSwap = "pane.swap"
    static let portsList = "ports.list"
    static let portsStop = "ports.stop"
    static let raceOpen = "race.open"
    static let reviewCommentAdd = "review.comment.add"
    static let reviewCommentList = "review.comment.list"
    static let reviewCommentRemove = "review.comment.remove"
    static let reviewOpen = "review.open"
    static let reviewRefresh = "review.refresh"
    static let reviewSendComments = "review.send_comments"
    static let routesList = "routes.list"
    static let settingsOpen = "settings.open"
    static let shortcutsList = "shortcuts.list"
    static let snapshotList = "snapshot.list"
    static let snapshotRestore = "snapshot.restore"
    static let storageClean = "storage.clean"
    static let storageScan = "storage.scan"
    static let subscribe = "subscribe"
    static let surfaceAction = "surface.action"
    static let surfaceClearAgentState = "surface.clear_agent_state"
    static let surfaceClearGitBranch = "surface.clear_git_branch"
    static let surfaceClearHistory = "surface.clear_history"
    static let surfaceClearPorts = "surface.clear_ports"
    static let surfaceClearPr = "surface.clear_pr"
    static let surfaceClose = "surface.close"
    static let surfaceCreate = "surface.create"
    static let surfaceCurrent = "surface.current"
    static let surfaceDragToSplit = "surface.drag_to_split"
    static let surfaceFocus = "surface.focus"
    static let surfaceHealth = "surface.health"
    static let surfaceList = "surface.list"
    static let surfaceMove = "surface.move"
    static let surfacePortsKick = "surface.ports_kick"
    static let surfaceReadText = "surface.read_text"
    static let surfaceRefresh = "surface.refresh"
    static let surfaceReorder = "surface.reorder"
    static let surfaceReportAgentState = "surface.report_agent_state"
    static let surfaceReportGitBranch = "surface.report_git_branch"
    static let surfaceReportJob = "surface.report_job"
    static let surfaceReportPorts = "surface.report_ports"
    static let surfaceReportPr = "surface.report_pr"
    static let surfaceReportPwd = "surface.report_pwd"
    static let surfaceReportShellState = "surface.report_shell_state"
    static let surfaceReportTty = "surface.report_tty"
    static let surfaceResolveTty = "surface.resolve_tty"
    static let surfaceSendIfUnchanged = "surface.send_if_unchanged"
    static let surfaceSendKey = "surface.send_key"
    static let surfaceSendPaste = "surface.send_paste"
    static let surfaceSendText = "surface.send_text"
    static let surfaceSplit = "surface.split"
    static let surfaceTriggerFlash = "surface.trigger_flash"
    static let surfaceWait = "surface.wait"
    static let systemCapabilities = "system.capabilities"
    static let systemIdentify = "system.identify"
    static let systemPing = "system.ping"
    static let systemTree = "system.tree"
    static let tabAction = "tab.action"
    static let ultronDispatch = "ultron.dispatch"
    static let ultronHookActivity = "ultron.hook.activity"
    static let ultronReceiptList = "ultron.receipt.list"
    static let ultronReceiptRecord = "ultron.receipt.record"
    static let ultronSeatReport = "ultron.seat.report"
    static let ultronSeatsList = "ultron.seats.list"
    static let ultronTasksCreate = "ultron.tasks.create"
    static let ultronTasksList = "ultron.tasks.list"
    static let ultronTasksUpdate = "ultron.tasks.update"
    static let unsubscribe = "unsubscribe"
    static let windowClose = "window.close"
    static let windowCreate = "window.create"
    static let windowCurrent = "window.current"
    static let windowFocus = "window.focus"
    static let windowList = "window.list"
    static let workspaceAction = "workspace.action"
    static let workspaceClearAgentPid = "workspace.clear_agent_pid"
    static let workspaceClearLog = "workspace.clear_log"
    static let workspaceClearMetaBlock = "workspace.clear_meta_block"
    static let workspaceClearProgress = "workspace.clear_progress"
    static let workspaceClearStatus = "workspace.clear_status"
    static let workspaceClose = "workspace.close"
    static let workspaceCreate = "workspace.create"
    static let workspaceCurrent = "workspace.current"
    static let workspaceEqualizeSplits = "workspace.equalize_splits"
    static let workspaceLast = "workspace.last"
    static let workspaceList = "workspace.list"
    static let workspaceListLog = "workspace.list_log"
    static let workspaceListMetaBlocks = "workspace.list_meta_blocks"
    static let workspaceListStatus = "workspace.list_status"
    static let workspaceLog = "workspace.log"
    static let workspaceMoveToWindow = "workspace.move_to_window"
    static let workspaceNext = "workspace.next"
    static let workspacePrevious = "workspace.previous"
    static let workspaceRename = "workspace.rename"
    static let workspaceReorder = "workspace.reorder"
    static let workspaceReportMetaBlock = "workspace.report_meta_block"
    static let workspaceResetSidebar = "workspace.reset_sidebar"
    static let workspaceSelect = "workspace.select"
    static let workspaceSetAgentPid = "workspace.set_agent_pid"
    static let workspaceSetParent = "workspace.set_parent"
    static let workspaceSetProgress = "workspace.set_progress"
    static let workspaceSetStatus = "workspace.set_status"
    static let workspaceSidebarState = "workspace.sidebar_state"
    static let worktreeCreate = "worktree.create"
    static let worktreeList = "worktree.list"
    static let worktreeOpen = "worktree.open"
    static let worktreeRemove = "worktree.remove"

    /// Methods whose params accept `window_id`. The global `--window` option routes
    /// these to its window instead of focusing that window first.
    static let windowScoped: Set<String> = [
        "agent.detection.classify",
        "agent.prompt",
        "asset.open",
        "blueprint.launch",
        "debug.command_palette.rename_input.delete_backward",
        "debug.command_palette.rename_input.interact",
        "debug.command_palette.rename_input.selection",
        "debug.command_palette.rename_tab.open",
        "debug.command_palette.results",
        "debug.command_palette.selection",
        "debug.command_palette.toggle",
        "debug.command_palette.visible",
        "debug.sidebar.set",
        "debug.sidebar.visible",
        "debug.terminal_stream.attach",
        "debug.terminal_stream.detach",
        "debug.terminal_stream.input",
        "debug.terminal_stream.open",
        "debug.terminal_stream.view",
        "feedback.open",
        "layout.apply",
        "layout.save",
        "markdown.open",
        "model.open",
        "notification.create",
        "notification.create_for_surface",
        "notification.create_for_target",
        "pane.break",
        "pane.create",
        "pane.focus",
        "pane.last",
        "pane.list",
        "pane.resize",
        "pane.surfaces",
        "race.open",
        "review.comment.add",
        "review.comment.list",
        "review.comment.remove",
        "review.open",
        "review.refresh",
        "review.send_comments",
        "surface.action",
        "surface.clear_history",
        "surface.close",
        "surface.create",
        "surface.current",
        "surface.drag_to_split",
        "surface.focus",
        "surface.health",
        "surface.list",
        "surface.move",
        "surface.read_text",
        "surface.refresh",
        "surface.send_if_unchanged",
        "surface.send_key",
        "surface.send_paste",
        "surface.send_text",
        "surface.split",
        "surface.trigger_flash",
        "surface.wait",
        "system.identify",
        "system.tree",
        "tab.action",
        "window.close",
        "window.current",
        "window.focus",
        "workspace.action",
        "workspace.clear_meta_block",
        "workspace.close",
        "workspace.create",
        "workspace.current",
        "workspace.equalize_splits",
        "workspace.last",
        "workspace.list",
        "workspace.list_log",
        "workspace.list_meta_blocks",
        "workspace.list_status",
        "workspace.move_to_window",
        "workspace.next",
        "workspace.previous",
        "workspace.rename",
        "workspace.reorder",
        "workspace.reset_sidebar",
        "workspace.select",
        "workspace.sidebar_state",
        "worktree.create",
        "worktree.list",
        "worktree.open",
        "worktree.remove",
    ]
}
