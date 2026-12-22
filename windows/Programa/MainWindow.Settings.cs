using System.Text.Json.Nodes;
using Microsoft.Graphics.Canvas.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;

namespace Programa;

/// <summary>Settings, as the macOS Settings window: its nine categories in three groups, a search across every row,
/// saved to the shared settings.json (only the values changed here are written) and applied to every window at once.</summary>
public sealed partial class MainWindow
{
    /// <summary>Settings, at the category or row <paramref name="target"/> names (settings.open; SettingsCatalog.Resolve).</summary>
    private async Task ShowSettingsAsync(string? target = null)
    {
        if (_dialogOpen || Root.XamlRoot is null) return;
        var app = AppSettings.Load();
        var worktrees = WorktreeSettings.Load();
        var appearanceValues = new[] { "system", "light", "dark" };
        var effectiveSize = TerminalAppearance.For(Root.ActualTheme != ElementTheme.Light).FontSize;

        var appearance = new ComboBox { Header = Localizer.Get("SettingsAppearance"), ItemsSource = new[] { Localizer.Get("AppearanceSystem"), Localizer.Get("AppearanceLight"), Localizer.Get("AppearanceDark") }, SelectedIndex = Array.IndexOf(appearanceValues, app.Appearance), MinWidth = 240 };
        var warn = new ToggleSwitch { Header = Localizer.Get("WarnBeforeQuit"), IsOn = app.WarnBeforeQuit };
        var placementValues = new[] { "top", "afterCurrent", "end" };
        var placement = new ComboBox { Header = Localizer.Get("NewWorkspacePlacement"), ItemsSource = new[] { Localizer.Get("PlacementTop"), Localizer.Get("PlacementAfterCurrent"), Localizer.Get("PlacementEnd") }, SelectedIndex = Array.IndexOf(placementValues, app.NewWorkspacePlacement), MinWidth = 240 };
        var confirmLastTab = Switch("ConfirmCloseLastPane", app.ConfirmCloseLastPane);
        var openFilesInPanels = Switch("OpenFilesInPanels", app.OpenFilesInPanels);
        var paletteAll = Switch("CommandPaletteSearchesAllSurfaces", app.CommandPaletteSearchesAllSurfaces);
        var autoResume = Switch("AutoResumeAgents", app.AutoResumeAgents);
        var resumeAfterRestore = Switch("ResumeAgentsAfterRestore", app.ResumeAgentsAfterRestore);
        resumeAfterRestore.IsEnabled = app.AutoResumeAgents;
        autoResume.Toggled += (_, _) => resumeAfterRestore.IsEnabled = autoResume.IsOn;
        var reapLeftovers = Switch("ReapLeftoverAgentProcesses", app.ReapLeftoverAgentProcesses);
        var keepAwake = Switch("KeepMacAwake", app.KeepMacAwake);
        var saveScrollback = Switch("SaveScrollbackOnQuit", app.SaveScrollbackOnQuit);
        var screenDetection = Switch("AgentScreenDetection", app.AgentScreenDetection);
        var screenDetectionNote = new TextBlock { Text = Localizer.Get("AgentScreenDetectionNote"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7, Margin = new Thickness(0, -12, 0, 0) };
        // Reset All Settings asks in a flyout: Settings is already the one dialog WinUI shows at a time.
        ContentDialog? settingsDialog = null;
        var resetConfirm = new Button { Content = Localizer.Get("ResetAllSettingsConfirm") };
        var resetFlyout = new Flyout
        {
            Content = new StackPanel
            {
                Spacing = 12, MaxWidth = 360,
                Children = { new TextBlock { Text = Localizer.Get("ResetAllSettingsMessage"), TextWrapping = TextWrapping.Wrap }, resetConfirm },
            },
        };
        var resetError = new InfoBar { Severity = InfoBarSeverity.Error, IsClosable = false, Title = Localizer.Get("SettingsError") };
        var resetAll = new StackPanel { Spacing = 4, Children = { new Button { Content = Localizer.Get("ResetAllSettings"), Flyout = resetFlyout }, resetError } };
        resetConfirm.Click += (_, _) =>
        {
            resetFlyout.Hide();
            try
            {
                ShortcutSettings.RemoveValues(ResetKeys);
                WindowRegistry.ApplySettings();
                // Closed without saving, so the rows' old values are not written back; reopening shows the defaults.
                settingsDialog?.Hide();
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidDataException)
            {
                resetError.Message = error.Message;
                resetError.IsOpen = true;
            }
        };
        var openFile = new Button { Content = Localizer.Get("SettingsFileOpen") };
        openFile.Click += (_, _) => OpenSettingsFile();
        var settingsFile = new StackPanel
        {
            Spacing = 4,
            Children = { new TextBlock { Text = Localizer.Get("SettingsFile") }, new TextBlock { Text = ShortcutSettings.SettingsPath, Opacity = 0.7, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap }, openFile },
        };
        var claudeIntegration = Switch("ClaudeCodeIntegration", app.ClaudeCodeIntegration);
        var claudeTeams = Switch("ClaudeTeamsByDefault", app.ClaudeTeamsByDefault);
        var holdText = Switch("HoldAgentTextWhileTyping", app.HoldAgentTextWhileTyping);
        var protectPrompts = Switch("ProtectApprovalPrompts", app.ProtectApprovalPrompts);
        // globalChat.persona, .name and .emoji, as in macOS Settings > Automation > Agents.
        var personas = new[] { GlobalChatPersona.Neutral, GlobalChatPersona.Kawaii, GlobalChatPersona.Overseer };
        var globalPersona = new ComboBox
        {
            Header = Localizer.Get("SettingsGlobalChatPersona"), MinWidth = 240,
            ItemsSource = new[] { "GlobalPersonaNeutral", "GlobalPersonaKawaii", "GlobalPersonaOverseer" }.Select(Localizer.Get).ToList(),
            SelectedIndex = Array.IndexOf(personas, app.GlobalChatPersona),
        };
        var globalEmoji = new TextBox { Header = Localizer.Get("SettingsGlobalChatEmoji"), Text = app.GlobalChatIdentity.Emoji, Width = 80 };
        var globalName = new TextBox { Header = Localizer.Get("SettingsGlobalChatName"), Text = app.GlobalChatIdentity.Name, MaxLength = GlobalChatIdentity.MaximumNameLength };
        Grid.SetColumn(globalName, 1);
        var globalIdentity = new StackPanel
        {
            Spacing = 4,
            Children =
            {
                new TextBlock { Text = Localizer.Get("SettingsGlobalChatIdentity") },
                new TextBlock { Text = Localizer.Get("SettingsGlobalChatIdentitySubtitle"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 },
                new Grid { ColumnSpacing = 8, ColumnDefinitions = { new() { Width = GridLength.Auto }, new() }, Children = { globalEmoji, globalName } },
            },
        };
        var newTerminalsNote = new TextBlock { Text = Localizer.Get("AppliesToNewTerminals"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 };
        // automation.socketControlMode: allowAll and the legacy names show as Automation, which is what they mean here.
        var socketModes = new[] { "off", "programaOnly", "automation", "password" };
        string[] modeKeys = ["SocketModeOff", "SocketModeProgramaOnly", "SocketModeAutomation", "SocketModePassword"];
        var socketMode = new ComboBox { Header = Localizer.Get("SocketControlMode"), ItemsSource = modeKeys.Select(Localizer.Get).ToList(), SelectedIndex = Array.IndexOf(socketModes, app.SocketControlMode), MinWidth = 240 };
        var socketModeNote = new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = 0.7, Margin = new Thickness(0, -12, 0, 0) };
        var socketPassword = new PasswordBox { Header = Localizer.Get("SocketPassword"), PlaceholderText = Localizer.Get("SocketPasswordPlaceholder"), MinWidth = 240, HorizontalAlignment = HorizontalAlignment.Left };
        var passwordNote = new TextBlock { Text = Localizer.Get(app.SocketPassword is null ? "SocketPasswordUnset" : "SocketPasswordSet"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 };
        var clearPassword = new Button { Content = Localizer.Get("SocketPasswordClear"), IsEnabled = app.SocketPassword is not null };
        var passwordCleared = false;
        clearPassword.Click += (_, _) => { passwordCleared = true; socketPassword.Password = ""; clearPassword.IsEnabled = false; passwordNote.Text = Localizer.Get("SocketPasswordCleared"); };
        var passwordRow = new StackPanel { Spacing = 4, Children = { socketPassword, passwordNote, clearPassword } };
        void ShowSocketMode()
        {
            socketModeNote.Text = Localizer.Get(modeKeys[Math.Max(0, socketMode.SelectedIndex)] + "Description");
            passwordRow.Visibility = socketMode.SelectedIndex == 3 ? Visibility.Visible : Visibility.Collapsed;
        }
        socketMode.SelectionChanged += (_, _) => ShowSocketMode();
        ShowSocketMode();

        var themes = ThemeNames();
        var themeLight = EditableBox(Localizer.Get("TerminalThemeLight"), themes, app.ThemeLight);
        var themeDark = EditableBox(Localizer.Get("TerminalThemeDark"), themes, app.ThemeDark);
        var fonts = new[] { TerminalAppearance.BundledFontFamily }.Concat(CanvasTextFormat.GetSystemFontFamilies().Order(StringComparer.OrdinalIgnoreCase)).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        var fontFamily = EditableBox(Localizer.Get("TerminalFontFamily"), fonts, app.FontFamily);
        var fontSize = new NumberBox { Header = Localizer.Get("TerminalFontSize"), Minimum = 6, Maximum = 72, Value = app.FontSize ?? effectiveSize, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline, HorizontalAlignment = HorizontalAlignment.Left };

        // notifications.sound: the Windows toast sounds, then None; a macOS name shows as the sound it plays here.
        var soundEvents = AppSettings.WindowsSounds.Select(item => (string?)item.Event).Append(null).ToList();
        var initialSound = soundEvents.IndexOf(AppSettings.SoundEventFor(app.Sound));
        var sound = new ComboBox
        {
            Header = Localizer.Get("NotificationSoundTitle"), Description = Localizer.Get("NotificationSoundSubtitle"), MinWidth = 240,
            ItemsSource = soundEvents.Select(item => Localizer.Get("Sound" + (item ?? "None"))).ToList(), SelectedIndex = initialSound,
        };
        var playSound = new Button { Content = Localizer.Get("NotificationSoundPreview"), MinHeight = 44 };
        playSound.Click += (_, _) => NotificationCenter.PlaySound(soundEvents[Math.Max(0, sound.SelectedIndex)]);
        var soundRow = new StackPanel { Spacing = 8, Children = { sound, playSound } };
        // Desktop notifications, as the macOS row: whether Windows shows them, and where to change it.
        var notificationState = new TextBlock { Text = Localizer.Get(NotificationCenter.DesktopNotificationsEnabled ? "DesktopNotificationsOn" : "DesktopNotificationsOff"), TextWrapping = TextWrapping.Wrap };
        var notificationSettings = new HyperlinkButton { Content = Localizer.Get("OpenWindowsNotificationSettings"), Padding = new Thickness(0) };
        notificationSettings.Click += (_, _) => _ = Windows.System.Launcher.LaunchUriAsync(new Uri("ms-settings:notifications"));
        var notifications = new StackPanel { Spacing = 4, Children = { new TextBlock { Text = Localizer.Get("DesktopNotifications") }, notificationState, notificationSettings } };
        var usageWarning = new ToggleSwitch { Header = Localizer.Get("UsageWarningSetting"), IsOn = app.UsageWarning };
        var usageWarningNote = new TextBlock { Text = Localizer.Get("UsageWarningSettingSubtitle"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7, Margin = new Thickness(0, -12, 0, 0) };

        var worktreeFolder = new TextBox { Header = Localizer.Get("WorktreeDirectory"), Text = worktrees.Directory };
        var autoRemove = new ToggleSwitch { Header = Localizer.Get("WorktreeAutoRemove"), IsOn = worktrees.AutoRemoveMerged };
        var autoRemoveHours = new NumberBox { Header = Localizer.Get("WorktreeAutoRemoveHours"), Minimum = 1, Value = worktrees.AutoRemoveAfterHours, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline, HorizontalAlignment = HorizontalAlignment.Left };

        var lowDisk = new NumberBox { Header = Localizer.Get("StorageLowDiskSetting"), Minimum = 0, Value = app.LowDiskWarningGB, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline, HorizontalAlignment = HorizontalAlignment.Left };
        var autoCleanCaches = new ToggleSwitch { Header = Localizer.Get("StorageAutoCleanSetting"), IsOn = app.AutoCleanCaches };

        // settings.json's list, when set, replaces the stored roots and is edited there.
        var managedRoots = app.TrustedDirectories;
        var storedRoots = ProgramaConfig.StoredRoots();
        var trustedDirectories = new TextBox
        {
            Header = Localizer.Get("TrustedDirectories"), Description = Localizer.Get(managedRoots is null ? "TrustedDirectoriesSubtitle" : "TrustedDirectoriesManaged"),
            Text = string.Join("\r", managedRoots ?? storedRoots), AcceptsReturn = true, IsReadOnly = managedRoots is not null, MinHeight = 120,
            FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Cascadia Mono, Consolas"),
        };
        var trustNote = new TextBlock { Text = Localizer.Get("TrustedDirectoriesNote"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 };
        var showUsage = new ToggleSwitch { Header = Localizer.Get("ShowProviderUsage"), IsOn = app.ShowProviderUsage };
        var showUsageNote = new TextBlock { Text = Localizer.Get("ShowProviderUsageSubtitle"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7, Margin = new Thickness(0, -12, 0, 0) };
        var reviewPanel = new ComboBox
        {
            Header = Localizer.Get("SettingsReviewPanel"), Description = Localizer.Get("SettingsReviewPanelHelp"), MinWidth = 240,
            ItemsSource = new[] { "ReviewPanelOnDemand", "ReviewPanelNever", "ReviewPanelAgentsToo" }.Select(Localizer.Get).ToList(), SelectedIndex = (int)app.ReviewPanel,
        };
        var editors = new Dictionary<string, Button>(StringComparer.Ordinal);
        var rowIds = new Dictionary<string, FrameworkElement>(StringComparer.Ordinal);
        T Row<T>(string id, T row) where T : FrameworkElement
        {
            rowIds[id] = row;
            if (string.IsNullOrEmpty(AutomationProperties.GetAutomationId(row)))
                AutomationProperties.SetAutomationId(row, id);
            return row;
        }
        var (shortcutPanel, shortcutRows, shortcutFilter) = ShortcutsPage(editors, rowIds);

        // The macOS categories, grouped as its sidebar; a sub-heading where a category holds several sections.
        var pages = new Dictionary<SettingsCategory, UIElement[]>
        {
            [SettingsCategory.General] =
            [
                Row("app.newWorkspacePlacement", placement), Row("app.warnBeforeQuit", warn), Row("app.confirmCloseLastPane", confirmLastTab),
                Row("app.commandPaletteSearchesAllSurfaces", paletteAll), Row("app.reviewPanel", reviewPanel),
                Row("app.openFilesInPanels", openFilesInPanels),
                SubHeading("SettingsSectionConfiguration"), Row("general.settingsFile", settingsFile), Row("general.resetAll", resetAll),
            ],
            [SettingsCategory.Appearance] =
            [
                Row("app.appearance", appearance), SubHeading("SettingsSidebar"), Row("sidebarAppearance.showClaudeQuota", showUsage), showUsageNote,
            ],
            [SettingsCategory.Terminal] = [Row("app.terminalTheme", themeLight), themeDark, Row("app.terminalFont", fontFamily), fontSize, Row("app.saveScrollbackOnQuit", saveScrollback)],
            [SettingsCategory.Shortcuts] = [shortcutPanel],
            [SettingsCategory.Agents] =
            [
                SubHeading("SettingsSectionSessions"), Row("app.autoResumeAgents", autoResume), Row("app.resumeAgentsAfterRestore", resumeAfterRestore),
                Row("app.reapLeftoverAgentProcesses", reapLeftovers),
                Row("app.keepMacAwake", keepAwake),
                Row("automation.claudeCodeIntegration", claudeIntegration), Row("automation.claudeTeamsByDefault", claudeTeams), newTerminalsNote,
                Row("automation.agentScreenDetection", screenDetection), screenDetectionNote,
                SubHeading("SettingsSectionSafety"), Row("automation.holdAgentTextWhileTyping", holdText), Row("automation.protectApprovalPrompts", protectPrompts),
                SubHeading("SettingsSectionGlobalChat"), Row("globalChat.persona", globalPersona), Row("globalChat.name", globalIdentity),
            ],
            [SettingsCategory.Integrations] =
            [
                Row(SettingsCatalog.AppsRow, CompanionSettings()),
                Row(SettingsCatalog.TaskAccessRow, IntegrationSection("TaskAccessTitle", new TaskAccessSettingsView(() => WinRT.Interop.WindowNative.GetWindowHandle(this)))),
                Row(SettingsCatalog.MobileRow, IntegrationSection("CompanionTitle", new CompanionSettingsView())),
            ],
            [SettingsCategory.Notifications] = [Row("notifications.sound", soundRow), Row("notifications.usageWarning", usageWarning), usageWarningNote, Row("notifications.desktopNotifications", notifications)],
            [SettingsCategory.Storage] =
            [
                SubHeading("SettingsWorktrees"), Row("worktrees.directory", worktreeFolder), Row("worktrees.autoRemoveMerged", autoRemove), Row("worktrees.autoRemoveAfterHours", autoRemoveHours),
                SubHeading("StorageTitle"), Row("storage.lowDiskWarningGB", lowDisk), Row("storage.autoCleanCaches", autoCleanCaches),
            ],
            [SettingsCategory.Automation] =
            [
                SubHeading("SettingsSectionSocketControl"), Row("automation.socketControlMode", socketMode), socketModeNote, Row("automation.socketPassword", passwordRow),
                SubHeading("SettingsCustomCommands"), Row("customCommands.trustedDirectories", trustedDirectories), trustNote,
            ],
        };
        rowIds["globalChat.emoji"] = globalIdentity;
        var opening = SettingsCatalog.Resolve(target) ?? (SettingsCategory.General, (string?)null);
        var (sections, reveal) = SettingsLayout(pages, shortcutRows, shortcutFilter, opening.Category);
        var content = new StackPanel { Spacing = 12, Children = { sections } };
        // As the macOS banner: what in settings.json is not applied.
        if (SettingsFileProblems() is { Length: > 0 } problems)
            content.Children.Insert(0, new InfoBar { Severity = InfoBarSeverity.Warning, Title = Localizer.Get("SettingsFileProblems"), Message = problems, IsOpen = true, IsClosable = false });
        var dialog = new ContentDialog { XamlRoot = Root.XamlRoot, RequestedTheme = Root.ActualTheme, Title = Localizer.Get("Settings"), Content = content, PrimaryButtonText = Localizer.Get("Save"), CloseButtonText = Localizer.Get("Cancel"), DefaultButton = ContentDialogButton.Primary };
        dialog.Resources["ContentDialogMaxWidth"] = 736.0;
        settingsDialog = dialog;
        if (opening.Row is { } openRow && rowIds.GetValueOrDefault(openRow) is { } shownRow)
            dialog.Opened += (_, _) => reveal(opening.Category, shownRow);
        ContentDialogResult result;
        void FitSettings(object sender, SizeChangedEventArgs args) => FitDialog();
        void FitDialog()
        {
            content.Width = Math.Clamp(Root.ActualWidth - 112, 240, 680);
            sections.Height = Math.Clamp(Root.ActualHeight - 220, 320, 480);
        }
        FitDialog();
        Root.SizeChanged += FitSettings;
        _dialogOpen = true;
        try { result = await dialog.ShowAsync(); }
        finally { Root.SizeChanged -= FitSettings; _dialogOpen = false; }
        if (result != ContentDialogResult.Primary) return;

        try
        {
            var shortcuts = ShortcutSettings.Create(editors.ToDictionary(pair => pair.Key, pair => (string)pair.Value.Tag, StringComparer.Ordinal));
            var changes = new List<(string, string, JsonNode?)>();
            var chosenAppearance = appearanceValues[Math.Max(0, appearance.SelectedIndex)];
            if (chosenAppearance != app.Appearance) changes.Add(("app", "appearance", chosenAppearance));
            if (warn.IsOn != app.WarnBeforeQuit) changes.Add(("app", "warnBeforeQuit", warn.IsOn));
            var chosenPlacement = placementValues[Math.Max(0, placement.SelectedIndex)];
            if (chosenPlacement != app.NewWorkspacePlacement) changes.Add(("app", "newWorkspacePlacement", chosenPlacement));
            if (reviewPanel.SelectedIndex >= 0 && (ReviewPanelOpens)reviewPanel.SelectedIndex != app.ReviewPanel)
                changes.Add(("app", "reviewPanel", ((ReviewPanelOpens)reviewPanel.SelectedIndex).Raw()));
            if (confirmLastTab.IsOn != app.ConfirmCloseLastPane) changes.Add(("app", "confirmCloseLastPane", confirmLastTab.IsOn));
            if (openFilesInPanels.IsOn != app.OpenFilesInPanels) changes.Add(("app", "openFilesInPanels", openFilesInPanels.IsOn));
            if (paletteAll.IsOn != app.CommandPaletteSearchesAllSurfaces) changes.Add(("app", "commandPaletteSearchesAllSurfaces", paletteAll.IsOn));
            if (autoResume.IsOn != app.AutoResumeAgents) changes.Add(("app", "autoResumeAgents", autoResume.IsOn));
            if (resumeAfterRestore.IsOn != app.ResumeAgentsAfterRestore) changes.Add(("app", "resumeAgentsAfterRestore", resumeAfterRestore.IsOn));
            if (reapLeftovers.IsOn != app.ReapLeftoverAgentProcesses) changes.Add(("app", "reapLeftoverAgentProcesses", reapLeftovers.IsOn));
            if (keepAwake.IsOn != app.KeepMacAwake) changes.Add(("app", "keepMacAwake", keepAwake.IsOn));
            if (saveScrollback.IsOn != app.SaveScrollbackOnQuit) changes.Add(("app", "saveScrollbackOnQuit", saveScrollback.IsOn));
            if (screenDetection.IsOn != app.AgentScreenDetection) changes.Add(("automation", "agentScreenDetection", screenDetection.IsOn));
            if (claudeIntegration.IsOn != app.ClaudeCodeIntegration) changes.Add(("automation", "claudeCodeIntegration", claudeIntegration.IsOn));
            if (claudeTeams.IsOn != app.ClaudeTeamsByDefault) changes.Add(("automation", "claudeTeamsByDefault", claudeTeams.IsOn));
            if (holdText.IsOn != app.HoldAgentTextWhileTyping) changes.Add(("automation", "holdAgentTextWhileTyping", holdText.IsOn));
            if (protectPrompts.IsOn != app.ProtectApprovalPrompts) changes.Add(("automation", "protectApprovalPrompts", protectPrompts.IsOn));
            if (globalPersona.SelectedIndex >= 0 && personas[globalPersona.SelectedIndex] != app.GlobalChatPersona)
                changes.Add(("globalChat", "persona", personas[globalPersona.SelectedIndex].Raw()));
            // Saved as typed and normalized when read; an emptied field goes back to the default.
            var chosenIdentity = new GlobalChatIdentity(globalName.Text, globalEmoji.Text);
            if (chosenIdentity.Name != app.GlobalChatIdentity.Name) changes.Add(("globalChat", "name", chosenIdentity.Name == GlobalChatIdentity.DefaultName ? null : chosenIdentity.Name));
            if (chosenIdentity.Emoji != app.GlobalChatIdentity.Emoji) changes.Add(("globalChat", "emoji", chosenIdentity.Emoji == GlobalChatIdentity.DefaultEmoji ? null : chosenIdentity.Emoji));
            var chosenMode = socketModes[Math.Max(0, socketMode.SelectedIndex)];
            if (chosenMode != app.SocketControlMode) changes.Add(("automation", "socketControlMode", chosenMode));
            if (socketPassword.Password.Length > 0) changes.Add(("automation", "socketPassword", socketPassword.Password));
            else if (passwordCleared) changes.Add(("automation", "socketPassword", null));
            var (light, dark) = (Value(themeLight), Value(themeDark));
            var themeChanged = light != app.ThemeLight || dark != app.ThemeDark;
            if (themeChanged)
                changes.Add(("app", "terminalTheme", light is null && dark is null ? null : new JsonObject { ["light"] = light, ["dark"] = dark }));
            var family = Value(fontFamily);
            var size = double.IsNaN(fontSize.Value) ? (double?)null : Math.Clamp(fontSize.Value, 6, 72);
            // A size left as it was stays unset, so the Ghostty config keeps deciding it.
            var sizeChanged = size is { } chosen && chosen != (app.FontSize ?? effectiveSize);
            var fontChanged = family != app.FontFamily || sizeChanged;
            if (fontChanged)
            {
                var font = new JsonObject();
                if (family is not null) font["family"] = family;
                if ((sizeChanged ? size : app.FontSize) is { } points) font["size"] = points;
                changes.Add(("app", "terminalFont", font.Count == 0 ? null : font));
            }
            // An untouched picker keeps the file's macOS name, even one that shares its Windows sound with others.
            if (sound.SelectedIndex != initialSound && sound.SelectedIndex >= 0)
                changes.Add(("notifications", "sound", soundEvents[sound.SelectedIndex] is { } chosenSound ? AppSettings.WindowsSounds.First(item => item.Event == chosenSound).Value : "none"));
            if (usageWarning.IsOn != app.UsageWarning) changes.Add(("notifications", "usageWarning", usageWarning.IsOn));
            if (showUsage.IsOn != app.ShowProviderUsage) changes.Add(("sidebarAppearance", "showClaudeQuota", showUsage.IsOn));
            if (Blank(worktreeFolder.Text) is { } folder && !Worktrees.SamePath(folder, worktrees.Directory)) changes.Add(("worktrees", "directory", folder));
            if (autoRemove.IsOn != worktrees.AutoRemoveMerged) changes.Add(("worktrees", "autoRemoveMerged", autoRemove.IsOn));
            if (!double.IsNaN(autoRemoveHours.Value) && autoRemoveHours.Value != worktrees.AutoRemoveAfterHours) changes.Add(("worktrees", "autoRemoveAfterHours", Math.Max(1, autoRemoveHours.Value)));
            if (!double.IsNaN(lowDisk.Value) && Math.Max(0, lowDisk.Value) != app.LowDiskWarningGB) changes.Add(("storage", "lowDiskWarningGB", Math.Max(0, lowDisk.Value)));
            if (autoCleanCaches.IsOn != app.AutoCleanCaches) changes.Add(("storage", "autoCleanCaches", autoCleanCaches.IsOn));
            if (changes.Count > 0) ShortcutSettings.SetValues(changes);
            var roots = trustedDirectories.Text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            if (managedRoots is null && !roots.SequenceEqual(storedRoots, StringComparer.OrdinalIgnoreCase)) ProgramaConfig.ReplaceRoots(roots);
            // Unchanged shortcuts are not written, so the file holds only what was chosen.
            if (shortcuts.Values.Any(pair => _shortcuts.Values.GetValueOrDefault(pair.Key) != pair.Value)) shortcuts.Save();
            WindowRegistry.ApplySettings();
        }
        catch (Exception error) { await ShowErrorAsync(Localizer.Get("SettingsError"), error.Message); }
    }

    /// <summary>Applies settings.json to this window: appearance, shortcuts, and every terminal's
    /// theme and font (keeping each terminal's own zoom).</summary>
    internal void ApplySettings()
    {
        ApplyAppearance();
        // A half-saved or mistyped file keeps the shortcuts in use, as macOS keeps its last good load.
        try { _shortcuts = ShortcutSettings.Load(); }
        catch (Exception error) { LaunchLog.Write($"settings: kept the current shortcuts: {error.Message}"); }
        foreach (var terminal in _terminals.Values) terminal.ReloadAppearance();
        var settings = AppSettings.Load();
        _screenDetection = settings.AgentScreenDetection;
        // The footer is rebuilt with the sidebar.
        var showUsage = settings.ShowProviderUsage;
        // Pane headers' Review button and the sidebar's review link follow app.reviewPanel.
        if (showUsage != _showProviderUsage || settings.ReviewPanel != _reviewPanelOpens)
        {
            _showProviderUsage = showUsage;
            _reviewPanelOpens = settings.ReviewPanel;
            ProjectSnapshot();
        }
    }

    /// <summary>app.appearance: the window's light or dark mode, or Windows' app mode for "system".</summary>
    private void ApplyAppearance()
    {
        var theme = AppSettings.Load().Theme;
        Root.RequestedTheme = theme;
        AppWindow.TitleBar.PreferredTheme = theme switch
        {
            ElementTheme.Light => Microsoft.UI.Windowing.TitleBarTheme.Light,
            ElementTheme.Dark => Microsoft.UI.Windowing.TitleBarTheme.Dark,
            _ => Microsoft.UI.Windowing.TitleBarTheme.UseDefaultAppMode,
        };
    }

    /// <summary>What Reset All Settings removes from settings.json: every key the Settings window writes, as macOS's
    /// reset puts each row back to its default. Trusted folders, the socket password and the apps allowed to open
    /// links stay, as they do on macOS.</summary>
    internal static readonly (string Section, string Key)[] ResetKeys =
    [
        ("app", "appearance"), ("app", "warnBeforeQuit"), ("app", "newWorkspacePlacement"), ("app", "confirmCloseLastPane"), ("app", "reviewPanel"),
        ("app", "openFilesInPanels"),
        ("app", "commandPaletteSearchesAllSurfaces"), ("app", "autoResumeAgents"), ("app", "resumeAgentsAfterRestore"), ("app", "reapLeftoverAgentProcesses"), ("app", "keepMacAwake"), ("app", "saveScrollbackOnQuit"),
        ("app", "terminalTheme"), ("app", "terminalFont"), ("notifications", "sound"), ("notifications", "usageWarning"), ("sidebarAppearance", "showClaudeQuota"),
        ("worktrees", "directory"), ("worktrees", "autoRemoveMerged"), ("worktrees", "autoRemoveAfterHours"),
        ("storage", "lowDiskWarningGB"), ("storage", "autoCleanCaches"),
        ("automation", "socketControlMode"), ("automation", "claudeCodeIntegration"), ("automation", "claudeTeamsByDefault"),
        ("automation", "holdAgentTextWhileTyping"), ("automation", "protectApprovalPrompts"), ("automation", "agentScreenDetection"),
        ("globalChat", "persona"), ("globalChat", "name"), ("globalChat", "emoji"), ("windows", "shortcuts"),
    ];

    /// <summary>One Keyboard Shortcuts row, as the macOS recorder: click the binding, then press the keys. Escape keeps
    /// the old binding, Backspace or Delete removes it, and a binding that is reserved or already taken is refused on
    /// the spot. The binding lives in the button's Tag.</summary>
    private static Grid ShortcutRecorder(string action, string binding, Dictionary<string, Button> editors)
    {
        var label = Localizer.Get($"Shortcut_{action}");
        var button = new Button { Tag = binding, MinWidth = 144, MinHeight = 44, HorizontalAlignment = HorizontalAlignment.Right };
        var error = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed, Margin = new Thickness(0, 4, 0, 4), FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
        AutomationProperties.SetLiveSetting(error, AutomationLiveSetting.Polite);
        var recording = false;
        void Show(string? text = null)
        {
            var value = (string)button.Tag;
            button.Content = text ?? (value.Length == 0 ? Localizer.Get("ShortcutNone") : ShortcutSettings.Display(value));
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, $"{label}: {button.Content}");
        }
        void Stop() { recording = false; Show(); }
        button.Click += (_, _) =>
        {
            if (recording) { Stop(); return; }
            recording = true;
            error.Visibility = Visibility.Collapsed;
            Show(Localizer.Get("ShortcutPress"));
        };
        button.LostFocus += (_, _) => { if (recording) Stop(); };
        button.PreviewKeyDown += (_, args) =>
        {
            if (!recording) return;
            args.Handled = true;
            if (args.Key == Windows.System.VirtualKey.Escape) { Stop(); return; }
            var pressed = args.Key is Windows.System.VirtualKey.Back or Windows.System.VirtualKey.Delete ? "" : ShortcutSettings.BindingFor(args.Key);
            if (pressed is null) return;
            var values = editors.ToDictionary(pair => pair.Key, pair => pair.Key == action ? pressed : (string)pair.Value.Tag, StringComparer.Ordinal);
            var taken = pressed.Length == 0 ? null : editors.Keys.FirstOrDefault(other => other != action && string.Equals((string)editors[other].Tag, pressed, StringComparison.OrdinalIgnoreCase));
            try
            {
                if (taken is not null) throw new InvalidDataException(string.Format(Localizer.Get("ShortcutTakenBy"), ShortcutSettings.Display(pressed), Localizer.Get($"Shortcut_{taken}")));
                ShortcutSettings.Validate(values);
                button.Tag = pressed;
            }
            catch (InvalidDataException refused)
            {
                // Validate's own messages are not localized; anything but a duplicate is a binding the terminal keeps.
                error.Text = taken is not null ? refused.Message : string.Format(Localizer.Get("ShortcutReserved"), ShortcutSettings.Display(pressed));
                error.Visibility = Visibility.Visible;
                FrameworkElementAutomationPeer.CreatePeerForElement(error)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
            }
            Stop();
        };
        Show();
        editors[action] = button;
        var row = new Grid { ColumnSpacing = 12, ColumnDefinitions = { new() { Width = new GridLength(1, GridUnitType.Star) }, new() { Width = GridLength.Auto } } };
        var name = new TextBlock { Text = label, VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap };
        Grid.SetColumn(button, 1);
        Grid.SetRow(error, 1);
        Grid.SetColumnSpan(error, 2);
        row.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        row.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        row.Children.Add(name);
        row.Children.Add(button);
        row.Children.Add(error);
        return row;
    }

    /// <summary>A switch whose on and off text say what each means, as the macOS subtitles.</summary>
    private static ToggleSwitch Switch(string key, bool on) => new()
    {
        Header = Localizer.Get(key),
        IsOn = on,
        OnContent = new TextBlock { Text = Localizer.Get(key + "On"), TextWrapping = TextWrapping.Wrap, MaxWidth = 440 },
        OffContent = new TextBlock { Text = Localizer.Get(key + "Off"), TextWrapping = TextWrapping.Wrap, MaxWidth = 440 },
    };

    /// <summary>settings.json in the default editor (Notepad when .json has none), created empty when missing.</summary>
    private static void OpenSettingsFile()
    {
        var path = ShortcutSettings.SettingsPath;
        try
        {
            if (!File.Exists(path))
            {
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                File.WriteAllText(path, "{\n}\n");
            }
            try { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(path) { UseShellExecute = true })?.Dispose(); }
            catch (System.ComponentModel.Win32Exception) { System.Diagnostics.Process.Start("notepad.exe", $"\"{path}\"")?.Dispose(); }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            LaunchLog.Write($"settings: could not open {path}: {error.Message}");
        }
    }

    /// <summary>The first problems `programa config check` would report, one per line, or null.</summary>
    private static string? SettingsFileProblems()
    {
        try
        {
            if (!File.Exists(ShortcutSettings.SettingsPath)) return null;
            var problems = SettingsCheck.Problems(File.ReadAllBytes(ShortcutSettings.SettingsPath));
            return problems.Count == 0 ? null : string.Join("\n", problems.Take(3).Select(problem => problem.Format(Path.GetFileName(ShortcutSettings.SettingsPath))));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>A section in the list; its page is kept in Tag.</summary>
    /// <summary>A combo box that also takes a typed value; empty means "from the Ghostty config".
    /// The value lives in Tag: Text is empty until the box is first shown, and a tab never opened
    /// must save what it was given.</summary>
    private static ComboBox EditableBox(string header, List<string> items, string? value)
    {
        var box = new ComboBox { Header = header, IsEditable = true, ItemsSource = items, PlaceholderText = Localizer.Get("FromGhosttyConfig"), HorizontalAlignment = HorizontalAlignment.Stretch, Tag = value };
        box.SelectedItem = items.FirstOrDefault(item => string.Equals(item, value, StringComparison.OrdinalIgnoreCase));
        box.Loaded += (_, _) => box.Text = box.Tag as string ?? string.Empty;
        box.SelectionChanged += (_, _) => { if (box.SelectedItem is string chosen) box.Tag = chosen; };
        box.TextSubmitted += (_, args) => box.Tag = Blank(args.Text);
        return box;
    }

    private static string? Value(ComboBox box) => Blank(box.Tag as string);

    private static string? Blank(string? text) => string.IsNullOrWhiteSpace(text) ? null : text.Trim();

    /// <summary>Theme names from the Ghostty themes folder and the themes bundled with the app.</summary>
    private static List<string> ThemeNames()
    {
        var configHome = Environment.GetEnvironmentVariable("XDG_CONFIG_HOME") is { Length: > 0 } xdg
            ? xdg
            : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config");
        return new[] { Path.Combine(configHome, "ghostty", "themes"), Path.Combine(AppContext.BaseDirectory, "themes") }
            .Where(Directory.Exists)
            .SelectMany(Directory.EnumerateFiles)
            .Select(Path.GetFileName)
            .OfType<string>()
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .Order(StringComparer.OrdinalIgnoreCase)
            .ToList();
    }
}
