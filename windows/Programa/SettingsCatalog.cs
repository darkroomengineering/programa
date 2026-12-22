using Darkroom.AppLink.Windows;

namespace Programa;

/// <summary>The Settings window's categories, as the macOS sidebar (Sources/SettingsNavigation.swift): three groups,
/// nine categories, each with a summary.</summary>
internal enum SettingsCategory { General, Appearance, Terminal, Shortcuts, Agents, Integrations, Notifications, Storage, Automation }

/// <summary>The headers Keyboard Shortcuts groups actions under, as macOS's ShortcutGroup, plus Terminal for the
/// Windows-only copy, paste, clear and font size actions (⌘C, ⌘V, ⌘K and ⌘= are menu items on macOS).</summary>
internal enum ShortcutGroup { AppAndWindow, Interface, Navigation, Panes, Panels, Terminal }

internal static class SettingsCatalog
{
    /// <summary>The sidebar, in macOS's order: Workspace, AI &amp; Agents, System.</summary>
    internal static readonly (string TitleKey, SettingsCategory[] Categories)[] Groups =
    [
        ("SettingsGroupWorkspace", [SettingsCategory.General, SettingsCategory.Appearance, SettingsCategory.Terminal, SettingsCategory.Shortcuts]),
        ("SettingsGroupAgents", [SettingsCategory.Agents, SettingsCategory.Integrations, SettingsCategory.Notifications]),
        ("SettingsGroupSystem", [SettingsCategory.Storage, SettingsCategory.Automation]),
    ];

    /// <summary>The id settings.open takes and returns for a category.</summary>
    internal static string Id(SettingsCategory category) => category switch
    {
        SettingsCategory.General => "general",
        SettingsCategory.Appearance => "appearance",
        SettingsCategory.Terminal => "terminal",
        SettingsCategory.Shortcuts => "shortcuts",
        SettingsCategory.Agents => "agents",
        SettingsCategory.Integrations => "integrations",
        SettingsCategory.Notifications => "notifications",
        SettingsCategory.Storage => "storage",
        _ => "automation",
    };

    internal static string TitleKey(SettingsCategory category) => category switch
    {
        SettingsCategory.General => "SettingsGeneral",
        SettingsCategory.Appearance => "SettingsAppearance",
        SettingsCategory.Terminal => "Terminal",
        SettingsCategory.Shortcuts => "SettingsShortcuts",
        SettingsCategory.Agents => "SettingsAgents",
        SettingsCategory.Integrations => "SettingsIntegrations",
        SettingsCategory.Notifications => "Notifications",
        SettingsCategory.Storage => "SettingsCategoryStorage",
        _ => "SettingsAutomation",
    };

    internal static string SummaryKey(SettingsCategory category) => "SettingsSummary" + category;

    internal const string AppsRow = "integrations.darkroomApps";
    internal const string TaskAccessRow = "integrations.taskAccess";
    internal const string MobileRow = "integrations.iphoneConnection";

    /// <summary>The rows settings.open can name, by their settings.json key (or category.name for a row with
    /// none), and the category each is in.</summary>
    internal static readonly IReadOnlyDictionary<string, SettingsCategory> Rows = new Dictionary<string, SettingsCategory>(StringComparer.Ordinal)
    {
        ["app.warnBeforeQuit"] = SettingsCategory.General,
        ["app.newWorkspacePlacement"] = SettingsCategory.General,
        ["app.confirmCloseLastPane"] = SettingsCategory.General,
        ["app.openFilesInPanels"] = SettingsCategory.General,
        ["app.commandPaletteSearchesAllSurfaces"] = SettingsCategory.General,
        ["app.reviewPanel"] = SettingsCategory.General,
        ["general.settingsFile"] = SettingsCategory.General,
        ["general.resetAll"] = SettingsCategory.General,
        ["app.appearance"] = SettingsCategory.Appearance,
        ["sidebarAppearance.showClaudeQuota"] = SettingsCategory.Appearance,
        ["app.terminalTheme"] = SettingsCategory.Terminal,
        ["app.terminalFont"] = SettingsCategory.Terminal,
        ["app.saveScrollbackOnQuit"] = SettingsCategory.Terminal,
        ["notifications.sound"] = SettingsCategory.Notifications,
        ["notifications.usageWarning"] = SettingsCategory.Notifications,
        ["notifications.desktopNotifications"] = SettingsCategory.Notifications,
        ["app.autoResumeAgents"] = SettingsCategory.Agents,
        ["app.resumeAgentsAfterRestore"] = SettingsCategory.Agents,
        ["app.reapLeftoverAgentProcesses"] = SettingsCategory.Agents,
        ["app.keepMacAwake"] = SettingsCategory.Agents,
        ["automation.agentScreenDetection"] = SettingsCategory.Agents,
        ["automation.claudeCodeIntegration"] = SettingsCategory.Agents,
        ["automation.claudeTeamsByDefault"] = SettingsCategory.Agents,
        ["automation.holdAgentTextWhileTyping"] = SettingsCategory.Agents,
        ["automation.protectApprovalPrompts"] = SettingsCategory.Agents,
        ["globalChat.persona"] = SettingsCategory.Agents,
        ["globalChat.name"] = SettingsCategory.Agents,
        ["globalChat.emoji"] = SettingsCategory.Agents,
        [AppsRow] = SettingsCategory.Integrations,
        [TaskAccessRow] = SettingsCategory.Integrations,
        [MobileRow] = SettingsCategory.Integrations,
        ["worktrees.directory"] = SettingsCategory.Storage,
        ["worktrees.autoRemoveMerged"] = SettingsCategory.Storage,
        ["worktrees.autoRemoveAfterHours"] = SettingsCategory.Storage,
        ["storage.lowDiskWarningGB"] = SettingsCategory.Storage,
        ["storage.autoCleanCaches"] = SettingsCategory.Storage,
        ["automation.socketControlMode"] = SettingsCategory.Automation,
        ["automation.socketPassword"] = SettingsCategory.Automation,
        ["customCommands.trustedDirectories"] = SettingsCategory.Automation,
    };

    private const string ShortcutRowPrefix = "shortcuts.bindings.";

    /// <summary>The id of a Keyboard Shortcuts row, as settings.open takes it.</summary>
    internal static string ShortcutRow(string action) => ShortcutRowPrefix + action;

    /// <summary>What a settings.open target opens: its category, and the row to show when it names one. Null when
    /// the target is unknown. keyboardShortcuts is the Shortcuts category, as on macOS.</summary>
    internal static (SettingsCategory Category, string? Row)? Resolve(string? target)
    {
        if (target is null) return (SettingsCategory.General, null);
        if (target == "keyboardShortcuts") return (SettingsCategory.Shortcuts, null);
        foreach (var category in Enum.GetValues<SettingsCategory>())
            if (Id(category) == target) return (category, null);
        if (Rows.TryGetValue(target, out var owner)) return (owner, target);
        if (target.StartsWith(ShortcutRowPrefix, StringComparison.Ordinal) && ShortcutSettings.Defaults.ContainsKey(target[ShortcutRowPrefix.Length..]))
            return (SettingsCategory.Shortcuts, target);
        return null;
    }

    /// <summary>Whether a row's text matches what was typed in the search or filter box: every word of the query,
    /// in any order and case. An empty query matches everything.</summary>
    internal static bool Matches(string query, string text, string? row = null)
    {
        // The app list loads only when its page opens. Search must work before the first check.
        text += row switch
        {
            AppsRow => " darkroom apps darkroom アプリ browsee mesinyer notetaker connections connected apps refresh website 更新 ウェブサイト",
            MobileRow => " iphone connection iphone companion mobile companion pair a phone iphone接続 iphoneコンパニオン モバイルコンパニオン ペアリング",
            _ => string.Empty,
        };
        foreach (var word in query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries))
            if (!text.Contains(word, StringComparison.CurrentCultureIgnoreCase)) return false;
        return true;
    }

    internal static Uri? Website(CompanionDiscovery.Peer peer)
    {
        if (peer is not { State: "not_installed", Present: false, Verified: false, Running: false,
            Access: "unknown", Distribution: null, Version: null, Capabilities.Length: 0 }) return null;
        return peer.App switch
        {
            "browsee" => new Uri("https://browsee.app/"),
            "mesinyer" => new Uri("https://mesinyer.darkroom.engineering/"),
            "notetaker" => new Uri("https://notetaker.darkroom.engineering/"),
            _ => null,
        };
    }

    internal static string TitleKey(ShortcutGroup group) => "ShortcutGroup" + group;

    /// <summary>The group a shortcut action is listed under; macOS's mapping, by the Windows action ids.</summary>
    internal static ShortcutGroup GroupOf(string action) => action switch
    {
        "open_settings" or "reload_configuration" or "new_window" or "close_window" or "toggle_full_screen" or "quit" => ShortcutGroup.AppAndWindow,
        "toggle_sidebar" or "new_workspace" or "new_claude_workspace" or "open_folder" or "go_to_workspace" or "command_palette"
            or "send_feedback" or "show_notifications" or "jump_to_unread" or "trigger_flash" => ShortcutGroup.Interface,
        "focus_left" or "focus_right" or "focus_up" or "focus_down" or "split_vertical" or "split_horizontal" or "toggle_zoom" => ShortcutGroup.Panes,
        "find" or "find_next" or "find_previous" or "hide_find" or "use_selection_for_find" or "open_review" => ShortcutGroup.Panels,
        "copy" or "paste" or "paste_alternate" or "clear_scrollback" or "font_bigger" or "font_smaller" or "font_reset" => ShortcutGroup.Terminal,
        _ => ShortcutGroup.Navigation,
    };
}

/// <summary>app.reviewPanel, as macOS's ReviewPanelSettings: who may open the Review panel.</summary>
internal enum ReviewPanelOpens { OnDemand, Never, AgentsToo }

internal static class ReviewPanelPolicy
{
    internal static readonly string[] Values = ["onDemand", "never", "agentsToo"];

    internal static ReviewPanelOpens? Parse(string? raw) => Array.IndexOf(Values, raw) is >= 0 and var index ? (ReviewPanelOpens)index : null;

    internal static string Raw(this ReviewPanelOpens opens) => Values[(int)opens];

    /// <summary>The command palette entry and the Open Review Panel shortcut.</summary>
    internal static bool AllowsUserOpen(this ReviewPanelOpens opens) => opens != ReviewPanelOpens.Never;

    /// <summary>review.open from the socket, route review actions and the phone.</summary>
    internal static bool AllowsAgentOpen(this ReviewPanelOpens opens) => opens == ReviewPanelOpens.AgentsToo;

    /// <summary>The refusal review.open gets when only a person may open the panel, as macOS answers it.</summary>
    internal static ControlException Disabled(ReviewPanelOpens opens) =>
        new("disabled", "The Review panel opens only on demand (setting app.reviewPanel); ask the user to open it", new { setting = "app.reviewPanel", value = opens.Raw() });
}
