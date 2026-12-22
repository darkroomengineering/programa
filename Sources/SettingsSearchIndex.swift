import Foundation

/// Every row in the Settings window that search and deep links can reach, other than the per-action
/// shortcut rows (see `SettingsItem.shortcutAnchor(for:)`). The raw value is the row's anchor id:
/// its settings.json key where it has one, otherwise `<category>.<name>`. Rows read their title and
/// description from here, so what search matches is always what the window shows.
enum SettingsItem: String, CaseIterable, Sendable {
    // General
    case settingsFile = "general.settingsFile"
    case newWorkspacePlacement = "app.newWorkspacePlacement"
    case showInMenuBar = "notifications.showInMenuBar"
    case warnBeforeQuit = "app.warnBeforeQuit"
    case confirmCloseLastPane = "app.confirmCloseLastPane"
    case commandPaletteSearchesAllSurfaces = "app.commandPaletteSearchesAllSurfaces"
    case reviewPanel = "app.reviewPanel"
    case openFilesInPanels = "app.openFilesInPanels"
    case externalAppOpenAllowlist = "browser.externalAppOpenAllowlist"
    case resetAll = "general.resetAll"

    // Appearance
    case appearance = "app.appearance"
    case minimalMode = "app.minimalMode"
    case showClaudeQuota = "sidebarAppearance.showClaudeQuota"
    case activeTabIndicator = "appearance.activeTabIndicator"
    case selectionColor = "appearance.selectionColor"
    case notificationBadgeColor = "appearance.notificationBadgeColor"
    case alwaysShowShortcutHints = "appearance.alwaysShowShortcutHints"
    case matchTerminalBackground = "sidebarAppearance.matchTerminalBackground"
    case sidebarTint = "appearance.sidebarTint"
    case sidebarTintOpacity = "appearance.sidebarTintOpacity"
    case windowGlass = "appearance.windowGlass"
    case tabBarGlass = "appearance.tabBarGlass"
    case overlayGlass = "appearance.overlayGlass"

    // Terminal
    case lightTheme = "app.terminalTheme"
    case darkTheme = "terminal.darkTheme"
    case font = "app.terminalFont"
    case saveScrollbackOnQuit = "app.saveScrollbackOnQuit"
    case focusFollowsMouse = "app.focusFollowsMouse"

    // Notifications
    case desktopNotifications = "notifications.desktopNotifications"
    case notificationSound = "notifications.sound"
    case usageWarning = "notifications.usageWarning"

    // Agents
    case claudeCodeIntegration = "automation.claudeCodeIntegration"
    case claudeTeamsByDefault = "automation.claudeTeamsByDefault"
    case autoResumeAgents = "app.autoResumeAgents"
    case resumeAgentsAfterRestore = "app.resumeAgentsAfterRestore"
    case reapLeftoverAgentProcesses = "app.reapLeftoverAgentProcesses"
    case keepMacAwake = "app.keepMacAwake"
    case agentScreenDetection = "automation.agentScreenDetection"
    case holdAgentTextWhileTyping = "automation.holdAgentTextWhileTyping"
    case protectApprovalPrompts = "automation.protectApprovalPrompts"
    case globalChatPersona = "globalChat.persona"
    case globalChatIdentity = "globalChat.name"
    case globalChatAutoApprove = "globalChat.autoApprove"

    // Worktrees & Storage
    case worktreeDirectory = "worktrees.directory"
    case autoRemoveMergedWorktrees = "worktrees.autoRemoveMerged"
    case autoRemoveWorktreesAfterHours = "worktrees.autoRemoveAfterHours"
    case autoCleanCaches = "storage.autoCleanCaches"
    case lowDiskWarning = "storage.lowDiskWarningGB"

    // Automation
    case socketControlMode = "automation.socketControlMode"
    case socketPassword = "automation.socketPassword"
    case trustedDirectories = "customCommands.trustedDirectories"

    // Integrations
    case discoveredApps = "integrations.darkroomApps"
    case taskAccess = "integrations.taskAccess"
    case iphoneConnection = "integrations.iphoneConnection"
    case installIntegrations = "integrations.install"

    // Shortcuts
    case shortcutChords = "shortcuts.bindings"

    var category: SettingsCategory {
        switch self {
        case .settingsFile, .newWorkspacePlacement, .showInMenuBar, .warnBeforeQuit, .confirmCloseLastPane,
             .commandPaletteSearchesAllSurfaces, .reviewPanel, .openFilesInPanels, .externalAppOpenAllowlist, .resetAll:
            .general
        case .appearance, .minimalMode, .showClaudeQuota, .activeTabIndicator, .selectionColor,
             .notificationBadgeColor, .alwaysShowShortcutHints, .matchTerminalBackground, .sidebarTint,
             .sidebarTintOpacity, .windowGlass, .tabBarGlass, .overlayGlass:
            .appearance
        case .lightTheme, .darkTheme, .font, .saveScrollbackOnQuit, .focusFollowsMouse:
            .terminal
        case .desktopNotifications, .notificationSound, .usageWarning:
            .notifications
        case .claudeCodeIntegration, .claudeTeamsByDefault, .autoResumeAgents, .resumeAgentsAfterRestore,
             .reapLeftoverAgentProcesses, .keepMacAwake,
             .agentScreenDetection, .holdAgentTextWhileTyping, .protectApprovalPrompts, .globalChatPersona,
             .globalChatIdentity, .globalChatAutoApprove:
            .agents
        case .worktreeDirectory, .autoRemoveMergedWorktrees, .autoRemoveWorktreesAfterHours, .autoCleanCaches,
             .lowDiskWarning:
            .storage
        case .socketControlMode, .socketPassword, .trustedDirectories:
            .automation
        case .taskAccess, .iphoneConnection, .installIntegrations, .discoveredApps:
            .integrations
        case .shortcutChords:
            .shortcuts
        }
    }

    /// The registry rows whose settings.json state this row shows.
    var settingsRows: [SettingsRow] {
        switch self {
        case .lightTheme, .darkTheme: [.terminalTheme]
        case .font: [.terminalFont]
        case .globalChatIdentity: [.globalChatName, .globalChatEmoji]
        default: SettingsRow(rawValue: rawValue).map { [$0] } ?? []
        }
    }

    /// The settings.json keys this row reads, for search and the managed-by-file note.
    var settingsKeys: [String] {
        settingsRows.compactMap(\.settingsFileKey)
    }

    /// Other ids `settings.open` accepts for this row.
    private var aliases: [String] {
        settingsKeys.filter { $0 != rawValue }
    }

    static func resolving(_ id: String) -> SettingsItem? {
        SettingsItem(rawValue: id) ?? allCases.first { $0.aliases.contains(id) }
    }

    // MARK: Shortcut rows

    static let shortcutAnchorPrefix = "shortcuts.bindings."

    /// The anchor of one shortcut row: its key under settings.json's `shortcuts.bindings`.
    static func shortcutAnchor(for action: KeyboardShortcutSettings.Action) -> String {
        shortcutAnchorPrefix + action.rawValue
    }

    static func shortcutAction(forAnchor anchor: String) -> KeyboardShortcutSettings.Action? {
        guard anchor.hasPrefix(shortcutAnchorPrefix) else { return nil }
        return KeyboardShortcutSettings.Action(rawValue: String(anchor.dropFirst(shortcutAnchorPrefix.count)))
    }

    // MARK: Text

    func title(bundle: Bundle = .main, locale: Locale = .current) -> String {
        switch self {
        case .settingsFile: String(localized: "settings.app.settingsFile.title", defaultValue: "Settings File", bundle: bundle, locale: locale)
        case .newWorkspacePlacement: String(localized: "settings.app.newWorkspacePlacement", defaultValue: "New Workspace Placement", bundle: bundle, locale: locale)
        case .showInMenuBar: String(localized: "settings.app.showInMenuBar", defaultValue: "Show in Menu Bar", bundle: bundle, locale: locale)
        case .warnBeforeQuit: String(localized: "settings.app.warnBeforeQuit", defaultValue: "Warn Before Quit", bundle: bundle, locale: locale)
        case .confirmCloseLastPane: String(localized: "settings.app.confirmCloseLastPane", defaultValue: "Confirm Closing Last Tab", bundle: bundle, locale: locale)
        case .commandPaletteSearchesAllSurfaces: String(localized: "settings.app.commandPaletteSearchAllSurfaces", defaultValue: "Command Palette Searches All Surfaces", bundle: bundle, locale: locale)
        case .reviewPanel: String(localized: "settings.app.reviewPanel", defaultValue: "Review Panel Opens", bundle: bundle, locale: locale)
        case .openFilesInPanels: String(localized: "settings.app.openFilesInPanels", defaultValue: "Open Images, Models and Markdown in Programa Panels", bundle: bundle, locale: locale)
        case .externalAppOpenAllowlist: String(localized: "settings.links.allowedApps", defaultValue: "Apps Allowed to Open Links", bundle: bundle, locale: locale)
        case .resetAll: String(localized: "settings.reset.resetAll", defaultValue: "Reset All Settings", bundle: bundle, locale: locale)
        case .appearance: String(localized: "settings.app.theme", defaultValue: "Theme", bundle: bundle, locale: locale)
        case .minimalMode: String(localized: "settings.app.minimalMode", defaultValue: "Minimal Mode", bundle: bundle, locale: locale)
        case .showClaudeQuota: String(localized: "settings.sidebarAppearance.showClaudeQuota", defaultValue: "Show Provider Usage", bundle: bundle, locale: locale)
        case .activeTabIndicator: String(localized: "settings.sidebar.activeTabIndicator", defaultValue: "Selected Workspace Style", bundle: bundle, locale: locale)
        case .selectionColor: String(localized: "settings.sidebar.selectionColor", defaultValue: "Selection Color", bundle: bundle, locale: locale)
        case .notificationBadgeColor: String(localized: "settings.sidebar.badgeColor", defaultValue: "Unread Badge Color", bundle: bundle, locale: locale)
        case .alwaysShowShortcutHints: String(localized: "settings.sidebar.alwaysShowShortcutHints", defaultValue: "Always Show Shortcut Hints", bundle: bundle, locale: locale)
        case .matchTerminalBackground: String(localized: "settings.sidebarAppearance.matchTerminalBackground", defaultValue: "Match Terminal Background", bundle: bundle, locale: locale)
        case .sidebarTint: String(localized: "settings.sidebar.tint", defaultValue: "Sidebar Tint", bundle: bundle, locale: locale)
        case .sidebarTintOpacity: String(localized: "settings.sidebar.tintOpacity", defaultValue: "Tint Opacity", bundle: bundle, locale: locale)
        case .windowGlass: String(localized: "settings.glass.window", defaultValue: "Glass Window Background", bundle: bundle, locale: locale)
        case .tabBarGlass: String(localized: "settings.glass.tabBar", defaultValue: "Glass Tab Bar", bundle: bundle, locale: locale)
        case .overlayGlass: String(localized: "settings.glass.overlays", defaultValue: "Glass Overlays", bundle: bundle, locale: locale)
        case .lightTheme: String(localized: "settings.terminalTheme.light", defaultValue: "Light Theme", bundle: bundle, locale: locale)
        case .darkTheme: String(localized: "settings.terminalTheme.dark", defaultValue: "Dark Theme", bundle: bundle, locale: locale)
        case .font: String(localized: "settings.terminalFont.title", defaultValue: "Font", bundle: bundle, locale: locale)
        case .saveScrollbackOnQuit: String(localized: "settings.app.persistScrollback", defaultValue: "Save Scrollback on Quit", bundle: bundle, locale: locale)
        case .focusFollowsMouse: String(localized: "settings.app.focusFollowsMouse", defaultValue: "Focus Follows Mouse", bundle: bundle, locale: locale)
        case .desktopNotifications: String(localized: "settings.notifications.desktop.title", defaultValue: "Desktop Notifications", bundle: bundle, locale: locale)
        case .notificationSound: String(localized: "settings.notifications.sound.title", defaultValue: "Notification Sound", bundle: bundle, locale: locale)
        case .usageWarning: String(localized: "settings.notifications.usageWarning.title", defaultValue: "Usage Warnings", bundle: bundle, locale: locale)
        case .claudeCodeIntegration: String(localized: "settings.automation.claudeCode", defaultValue: "Claude Code Integration", bundle: bundle, locale: locale)
        case .claudeTeamsByDefault: String(localized: "settings.agents.claudeTeams", defaultValue: "Claude Agent Teams", bundle: bundle, locale: locale)
        case .autoResumeAgents: String(localized: "settings.app.autoResumeAgents", defaultValue: "Resume Agents on Restart", bundle: bundle, locale: locale)
        case .resumeAgentsAfterRestore: String(localized: "settings.app.resumeAgentsAfterRestore", defaultValue: "Resume Agents After Windows Load", bundle: bundle, locale: locale)
        case .keepMacAwake: String(localized: "settings.app.keepMacAwake", defaultValue: "Keep Mac Awake While Agents Run", bundle: bundle, locale: locale)
        case .reapLeftoverAgentProcesses: String(localized: "settings.app.reapLeftoverAgentProcesses", defaultValue: "Stop Leftover Agent Processes", bundle: bundle, locale: locale)
        case .agentScreenDetection: String(localized: "settings.automation.agentScreenDetection", defaultValue: "Screen-Based Agent Detection", bundle: bundle, locale: locale)
        case .holdAgentTextWhileTyping: String(localized: "settings.agents.holdAgentText", defaultValue: "Protect Unsent Typing", bundle: bundle, locale: locale)
        case .protectApprovalPrompts: String(localized: "settings.agents.protectApprovalPrompts", defaultValue: "Protect Approval Prompts", bundle: bundle, locale: locale)
        case .globalChatPersona: String(localized: "settings.globalChat.persona", defaultValue: "Global Chat Persona", bundle: bundle, locale: locale)
        case .globalChatIdentity: String(localized: "settings.globalChat.identity", defaultValue: "Global Chat Name", bundle: bundle, locale: locale)
        case .globalChatAutoApprove: String(localized: "settings.globalChat.autoApprove", defaultValue: "Let Global Chat Approve Low-Risk Actions", bundle: bundle, locale: locale)
        case .worktreeDirectory: String(localized: "settings.storage.worktreeDirectory", defaultValue: "Worktree Folder", bundle: bundle, locale: locale)
        case .autoRemoveMergedWorktrees: String(localized: "settings.storage.autoRemoveMerged", defaultValue: "Remove Merged Worktrees", bundle: bundle, locale: locale)
        case .autoRemoveWorktreesAfterHours: String(localized: "settings.storage.autoRemoveAfterHours", defaultValue: "Remove After", bundle: bundle, locale: locale)
        case .autoCleanCaches: String(localized: "settings.storage.autoCleanCaches", defaultValue: "Clean Developer Caches", bundle: bundle, locale: locale)
        case .lowDiskWarning: String(localized: "settings.storage.lowDiskWarning", defaultValue: "Low Disk Space Warning", bundle: bundle, locale: locale)
        case .socketControlMode: String(localized: "settings.automation.socketMode", defaultValue: "Socket Control Mode", bundle: bundle, locale: locale)
        case .socketPassword: String(localized: "settings.automation.socketPassword", defaultValue: "Socket Password", bundle: bundle, locale: locale)
        case .trustedDirectories: String(localized: "settings.customCommands.trustedDirectories", defaultValue: "Trusted Directories", bundle: bundle, locale: locale)
        case .taskAccess: String(localized: "mobileChat.section.taskAccess", defaultValue: "Task Access", bundle: bundle, locale: locale)
        case .iphoneConnection: String(localized: "mobileChat.section.connection", defaultValue: "Mobile Access", bundle: bundle, locale: locale)
        case .discoveredApps: String(localized: "settings.apps.heading", defaultValue: "Apps", bundle: bundle, locale: locale)
        case .installIntegrations: String(localized: "settings.integrations.installers", defaultValue: "Advanced Setup", bundle: bundle, locale: locale)
        case .shortcutChords: String(localized: "settings.shortcuts.chords", defaultValue: "Shortcut Chords", bundle: bundle, locale: locale)
        }
    }

    /// What the setting does, in one sentence that does not change with its value.
    func help(bundle: Bundle = .main, locale: Locale = .current) -> String {
        switch self {
        case .settingsFile: String(localized: "settings.app.settingsFile.help", defaultValue: "Settings in settings.json take precedence over the ones in this window.", bundle: bundle, locale: locale)
        case .newWorkspacePlacement: String(localized: "settings.app.newWorkspacePlacement.help", defaultValue: "Where new workspaces appear in the sidebar.", bundle: bundle, locale: locale)
        case .showInMenuBar: String(localized: "settings.app.showInMenuBar.subtitle", defaultValue: "Keep Programa in the menu bar for unread notifications and quick actions.", bundle: bundle, locale: locale)
        case .warnBeforeQuit: String(localized: "settings.app.warnBeforeQuit.help", defaultValue: "Ask for confirmation before the Quit Programa shortcut quits the app.", bundle: bundle, locale: locale)
        case .confirmCloseLastPane: String(localized: "settings.app.confirmCloseLastPane.help", defaultValue: "Ask before closing the last tab closes its workspace or window. Programa always asks when something is still running.", bundle: bundle, locale: locale)
        case .commandPaletteSearchesAllSurfaces: String(localized: "settings.app.commandPaletteSearchAllSurfaces.help", defaultValue: "The workspace switcher in the command palette also matches terminal and markdown surfaces in every workspace.", bundle: bundle, locale: locale)
        case .reviewPanel: String(localized: "settings.app.reviewPanel.help", defaultValue: "On Demand opens the Review panel only when you do, with its button, the sidebar link, the command palette or its shortcut. Never turns it off. When Agents Ask Too lets agents open it as well, but not with an empty diff.", bundle: bundle, locale: locale)
        case .openFilesInPanels: String(localized: "settings.app.openFilesInPanels.help", defaultValue: "Cmd-click on a path in a terminal, or a link in a Markdown panel, opens Markdown, image and 3D model files in a Programa panel. Off opens them in their default app, except that Markdown links to Markdown files still open in a panel.", bundle: bundle, locale: locale)
        case .externalAppOpenAllowlist: String(localized: "settings.links.allowedApps.subtitle", defaultValue: "Links of these kinds open in these apps without asking. Remove one to be asked again.", bundle: bundle, locale: locale)
        case .resetAll: String(localized: "settings.reset.help", defaultValue: "Return the settings in this window to their defaults.", bundle: bundle, locale: locale)
        case .appearance: String(localized: "settings.app.theme.help", defaultValue: "Use a light or dark appearance, or follow the system.", bundle: bundle, locale: locale)
        case .minimalMode: String(localized: "settings.app.minimalMode.help", defaultValue: "Hide the workspace title bar so pane tab bars sit at the top of the window.", bundle: bundle, locale: locale)
        case .showClaudeQuota: String(localized: "settings.sidebarAppearance.showClaudeQuota.subtitle", defaultValue: "Show on-demand usage for providers with available usage data in the sidebar footer.", bundle: bundle, locale: locale)
        case .activeTabIndicator: String(localized: "settings.sidebar.activeTabIndicator.help", defaultValue: "How the sidebar marks the selected workspace.", bundle: bundle, locale: locale)
        case .selectionColor: String(localized: "settings.sidebar.selectionColor.help", defaultValue: "The color of the selected workspace. Uses the accent color unless you pick one.", bundle: bundle, locale: locale)
        case .notificationBadgeColor: String(localized: "settings.sidebar.badgeColor.help", defaultValue: "The color of the unread badge on the selected workspace.", bundle: bundle, locale: locale)
        case .alwaysShowShortcutHints: String(localized: "settings.sidebar.alwaysShowShortcutHints.help", defaultValue: "Show the numbered shortcut hints on workspaces and tabs without holding the modifier key.", bundle: bundle, locale: locale)
        case .matchTerminalBackground: String(localized: "settings.sidebarAppearance.matchTerminalBackground.help", defaultValue: "Use the terminal's background color behind the sidebar instead of the tint.", bundle: bundle, locale: locale)
        case .sidebarTint: String(localized: "settings.sidebar.tint.help", defaultValue: "The color laid over the sidebar background.", bundle: bundle, locale: locale)
        case .sidebarTintOpacity: String(localized: "settings.sidebar.tintOpacity.help", defaultValue: "How strongly the tint colors the sidebar.", bundle: bundle, locale: locale)
        case .windowGlass: String(localized: "settings.glass.window.help", defaultValue: "Blur the desktop behind the window instead of drawing a solid background.", bundle: bundle, locale: locale)
        case .tabBarGlass: String(localized: "settings.glass.tabBar.help", defaultValue: "Draw pane tabs with Liquid Glass. Requires macOS 26.", bundle: bundle, locale: locale)
        case .overlayGlass: String(localized: "settings.glass.overlays.help", defaultValue: "Draw floating controls, such as the find bar and shortcut hints, with Liquid Glass. Requires macOS 26.", bundle: bundle, locale: locale)
        case .lightTheme: String(localized: "settings.terminalTheme.light.subtitle", defaultValue: "Used when Programa has a light appearance.", bundle: bundle, locale: locale)
        case .darkTheme: String(localized: "settings.terminalTheme.dark.subtitle", defaultValue: "Used when Programa has a dark appearance.", bundle: bundle, locale: locale)
        case .font: String(localized: "settings.terminalFont.subtitle", defaultValue: "Font family and size used in the terminal.", bundle: bundle, locale: locale)
        case .saveScrollbackOnQuit: String(localized: "settings.app.persistScrollback.help", defaultValue: "Save terminal scrollback when Programa quits and restore it on the next launch.", bundle: bundle, locale: locale)
        case .focusFollowsMouse: String(localized: "settings.app.focusFollowsMouse.help", defaultValue: "Automatically focus unfocused split terminal panes when moving the mouse pointer over them.", bundle: bundle, locale: locale)
        case .desktopNotifications: String(localized: "settings.notifications.desktop.help", defaultValue: "Let Programa show notifications in Notification Center.", bundle: bundle, locale: locale)
        case .notificationSound: String(localized: "settings.notifications.sound.subtitle", defaultValue: "Sound played when a notification arrives.", bundle: bundle, locale: locale)
        case .usageWarning: String(localized: "settings.notifications.usageWarning.subtitle", defaultValue: "Notify when a Claude or Codex 5-hour or 7-day usage window reaches 80%.", bundle: bundle, locale: locale)
        case .claudeCodeIntegration: String(localized: "settings.automation.claudeCode.help", defaultValue: "Show Claude Code session status and notifications in the sidebar.", bundle: bundle, locale: locale)
        case .claudeTeamsByDefault: String(localized: "settings.agents.claudeTeams.help", defaultValue: "Start claude with agent teams on, and open teammates as panes. Without it, use programa claude-teams.", bundle: bundle, locale: locale)
        case .autoResumeAgents: String(localized: "settings.app.autoResumeAgents.help", defaultValue: "Resume the Claude Code, Codex and OpenCode sessions that were running at quit, each in its pane.", bundle: bundle, locale: locale)
        case .resumeAgentsAfterRestore: String(localized: "settings.app.resumeAgentsAfterRestore.help", defaultValue: "At launch, wait until the restored windows have loaded before resuming agents, so Programa stays responsive. Agents wait at most 10 seconds, and an agent starts at once when you select its pane.", bundle: bundle, locale: locale)
        case .keepMacAwake: String(localized: "settings.app.keepMacAwake.help", defaultValue: "While an agent is working and an iPhone is paired, stop the Mac from sleeping on its own so the phone can reach it. The display can still sleep.", bundle: bundle, locale: locale)
        case .reapLeftoverAgentProcesses: String(localized: "settings.app.reapLeftoverAgentProcesses.help", defaultValue: "When Claude Code exits, stop the processes it started and left running. Processes started with nohup are kept.", bundle: bundle, locale: locale)
        case .agentScreenDetection: String(localized: "settings.automation.agentScreenDetection.help", defaultValue: "Read the terminal screen to show working, blocked and idle status for agent CLIs without an installed integration.", bundle: bundle, locale: locale)
        case .holdAgentTextWhileTyping: String(localized: "settings.agents.holdAgentText.help", defaultValue: "Agents can't send text to a pane while you have unsent typing there.", bundle: bundle, locale: locale)
        case .protectApprovalPrompts: String(localized: "settings.agents.protectApprovalPrompts.help", defaultValue: "Agents and scripts can't answer an approval prompt for you.", bundle: bundle, locale: locale)
        case .globalChatPersona: String(localized: "settings.globalChat.persona.help", defaultValue: "The voice Global Chat replies in.", bundle: bundle, locale: locale)
        case .globalChatIdentity: String(localized: "settings.globalChat.identity.subtitle", defaultValue: "The name and avatar shown in Global Chat on your iPhone. Leave the emoji empty to keep Ultra's own icon.", bundle: bundle, locale: locale)
        case .globalChatAutoApprove: String(localized: "settings.globalChat.autoApprove.help", defaultValue: "Global Chat may allow plain reads, git status and commits, builds and tests once, and tells you in the chat. Builds and tests run your project's own scripts. Everything else waits for you.", bundle: bundle, locale: locale)
        case .worktreeDirectory: String(localized: "settings.storage.worktreeDirectory.subtitle", defaultValue: "programa worktree create puts new worktrees here, one folder per repository.", bundle: bundle, locale: locale)
        case .autoRemoveMergedWorktrees: String(localized: "settings.storage.autoRemoveMerged.help", defaultValue: "Every 6 hours, remove merged worktrees with no changes from the worktree folder. Branches are kept.", bundle: bundle, locale: locale)
        case .autoRemoveWorktreesAfterHours: String(localized: "settings.storage.autoRemoveAfterHours.subtitle", defaultValue: "How long a merged worktree must go unused before it is removed.", bundle: bundle, locale: locale)
        case .autoCleanCaches: String(localized: "settings.storage.autoCleanCaches.help", defaultValue: "Every 6 hours, clean eligible Xcode, Android and package manager caches while their tools are idle.", bundle: bundle, locale: locale)
        case .lowDiskWarning: String(localized: "settings.storage.lowDiskWarning.help", defaultValue: "Warn when free space on the home volume falls below this amount.", bundle: bundle, locale: locale)
        case .socketControlMode: String(localized: "settings.automation.socketMode.help", defaultValue: "Who can control Programa through its local socket.", bundle: bundle, locale: locale)
        case .socketPassword: String(localized: "settings.automation.socketPassword.help", defaultValue: "Clients must send this password before they can use the socket.", bundle: bundle, locale: locale)
        case .trustedDirectories: String(localized: "settings.customCommands.trustedDirectories.subtitle", defaultValue: "Commands from programa.json in these directories run without confirmation. One path per line.", bundle: bundle, locale: locale)
        case .taskAccess: String(localized: "mobileChat.useOpenWorkspaces.detail", defaultValue: "Let tasks from your phone use separate copies of the Git repositories open in Programa.", bundle: bundle, locale: locale)
        case .iphoneConnection: String(localized: "mobileChat.keepOpen", defaultValue: "Keep Programa open and this Mac awake to connect from your phone.", bundle: bundle, locale: locale)
        case .discoveredApps: String(localized: "settings.apps.help", defaultValue: "Find installed apps and manage access in their settings.", bundle: bundle, locale: locale)
        case .installIntegrations: String(localized: "settings.integrations.installers.help", defaultValue: "Install agent integrations or review manual Browsee connections.", bundle: bundle, locale: locale)
        case .shortcutChords: String(localized: "settings.shortcuts.chords.subtitle", defaultValue: "Add tmux-style multi-step shortcuts in settings.json, for example [\"ctrl+b\", \"c\"].", bundle: bundle, locale: locale)
        }
    }

    /// Untranslated terms people may search for that the title and description don't contain.
    var keywords: [String] {
        switch self {
        case .settingsFile: ["settings.json", "config"]
        case .reviewPanel: ["diff", "review", "agent", "open"]
        case .openFilesInPanels: ["cmd-click", "link", "image", "png", "3d", "preview", "open"]
        case .appearance: ["dark mode", "light mode"]
        case .desktopNotifications: ["permission", "alerts"]
        case .claudeCodeIntegration: ["hooks", "claude"]
        case .socketControlMode, .socketPassword: ["socket", "api", "cli"]
        case .trustedDirectories: ["programa.json", "custom commands"]
        case .discoveredApps:
            ["darkroom apps", "darkroom アプリ", "browsee", "mesinyer", "notetaker", "mcp", "connections",
             "connected apps", "manage access", "refresh", "website", "share agent status", "更新", "ウェブサイト"]
        case .iphoneConnection:
            ["iphone connection", "iphone companion", "mobile companion", "pair a phone", "iphone接続",
             "iphoneコンパニオン", "モバイルコンパニオン", "ペアリング"]
        case .installIntegrations: ["install integrations", "claude code", "codex", "opencode", "browsee", "mcp"]
        case .windowGlass, .tabBarGlass, .overlayGlass: ["liquid glass", "transparency", "blur"]
        case .selectionColor, .notificationBadgeColor, .sidebarTint: ["color", "colour"]
        case .focusFollowsMouse: ["hover", "mouse", "pane", "split", "tmux"]
        default: []
        }
    }
}

/// One searchable row.
struct SettingsSearchEntry: Identifiable, Hashable, Sendable {
    /// The row's anchor id, the same id `settings.open` accepts.
    let id: String
    let category: SettingsCategory
    let title: String
    let detail: String
    let settingsKeys: [String]
    let keywords: [String]
}

enum SettingsSearchIndex {
    private static let cacheLock = NSLock()
    private static var cachedKey: (localeIdentifier: String, shortcutRevision: UInt64)?
    private static var cachedEntries: [SettingsSearchEntry]?

    /// Every row, in window order: the fixed rows, then one per keyboard shortcut action.
    static func entries(
        bundle: Bundle = .main,
        locale: Locale = .current,
        shortcutRevision: UInt64? = nil
    ) -> [SettingsSearchEntry] {
        if bundle == .main, let shortcutRevision {
            cacheLock.lock()
            if let key = cachedKey,
               key.localeIdentifier == locale.identifier,
               key.shortcutRevision == shortcutRevision,
               let entries = cachedEntries {
                cacheLock.unlock()
                return entries
            }
            cacheLock.unlock()
        }
        let fixed = SettingsItem.allCases.map { item in
            SettingsSearchEntry(
                id: item.rawValue,
                category: item.category,
                title: item.title(bundle: bundle, locale: locale),
                detail: item.help(bundle: bundle, locale: locale),
                settingsKeys: item.settingsKeys,
                keywords: item.keywords
            )
        }
        let shortcuts = KeyboardShortcutSettings.Action.allCases.map { action in
            let anchor = SettingsItem.shortcutAnchor(for: action)
            return SettingsSearchEntry(
                id: anchor,
                category: .shortcuts,
                title: action.label,
                detail: action.displayedShortcutString(for: KeyboardShortcutSettings.shortcut(for: action)),
                settingsKeys: [anchor],
                keywords: [action.rawValue]
            )
        }
        let result = fixed + shortcuts
        if bundle == .main, let shortcutRevision {
            cacheLock.lock()
            cachedKey = (locale.identifier, shortcutRevision)
            cachedEntries = result
            cacheLock.unlock()
        }
        return result
    }

    /// Rows whose title, description, settings.json key, keywords or category contain every word of
    /// the query, ignoring case, diacritics and character width. Title matches rank first.
    static func search(
        _ query: String,
        in entries: [SettingsSearchEntry],
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> [SettingsSearchEntry] {
        let terms = query.split(whereSeparator: \.isWhitespace).map { normalized(String($0)) }
        guard !terms.isEmpty else { return [] }
        var categoryTitles: [SettingsCategory: String] = [:]
        for category in SettingsCategory.allCases {
            categoryTitles[category] = normalized(category.title(bundle: bundle, locale: locale))
        }
        let ranked: [(rank: Int, offset: Int, entry: SettingsSearchEntry)] = entries.enumerated().compactMap { offset, entry in
            let title = normalized(entry.title)
            let haystack = ([title, normalized(entry.detail), categoryTitles[entry.category] ?? ""]
                + (entry.settingsKeys + entry.keywords).map(normalized))
                .joined(separator: "\n")
            guard terms.allSatisfy({ haystack.contains($0) }) else { return nil }
            let rank = terms.allSatisfy { title.contains($0) } ? (title.hasPrefix(terms[0]) ? 0 : 1) : 2
            return (rank, offset, entry)
        }
        return ranked.sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }.map(\.entry)
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
