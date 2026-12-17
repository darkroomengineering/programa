using System.Diagnostics;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Programa;

/// <summary>Panels: tabs that show something other than a terminal (markdown files, diff reviews).
/// The core's surfaces are all terminals, so the window keeps which ones are panels, and saves
/// that with the session.</summary>
public sealed partial class MainWindow
{
    private readonly Dictionary<string, IPanel> _panels = new(StringComparer.Ordinal);
    /// <summary>Saved markdown panels not created yet (their workspace has not been shown since launch).</summary>
    private Dictionary<string, string> _restorePanels = new(StringComparer.Ordinal);

    private Dictionary<string, string> _restoreAssets = new(StringComparer.Ordinal);

    private string? PanelPath(string id) => _panels.GetValueOrDefault(id) switch
    {
        AssetPanel asset => asset.FilePath,
        MarkdownPanel markdown => markdown.FilePath,
        _ => _restoreAssets.GetValueOrDefault(id) ?? _restorePanels.GetValueOrDefault(id),
    };

    private IPanel? PanelFor(string surfaceId)
    {
        if (_panels.TryGetValue(surfaceId, out var panel)) return panel;
        if (_restorePanels.Remove(surfaceId, out var path)) return _panels[surfaceId] = NewMarkdownPanel(path);
        if (_restoreAssets.Remove(surfaceId, out var asset)) return _panels[surfaceId] = NewAssetPanel(asset);
        if (_restoreReviews.Remove(surfaceId, out var review)) return _panels[surfaceId] = CreateReviewPanel(review.Source, review.Mode, review.BaseBranch);
        return null;
    }

    private bool IsPanel(string surfaceId) =>
        _panels.ContainsKey(surfaceId) || _restorePanels.ContainsKey(surfaceId) || _restoreAssets.ContainsKey(surfaceId) || _restoreReviews.ContainsKey(surfaceId);

    /// <summary>What a pane's host shows for a surface: its terminal or its panel.</summary>
    private FrameworkElement? SurfaceElement(string surfaceId) =>
        _terminals.GetValueOrDefault(surfaceId) as FrameworkElement ?? _panels.GetValueOrDefault(surfaceId) as FrameworkElement;

    private TabViewItem PanelTab(string workspaceId, string paneId, string surfaceId, IPanel panel)
    {
        var title = SurfaceTitle(surfaceId) ?? panel.Title;
        var item = new TabViewItem
        {
            Header = TabHeader(title, IsPinnedSurface(surfaceId), unread: false),
            IconSource = new FontIconSource { Glyph = panel.Glyph },
            Tag = new SurfaceTag(workspaceId, paneId, surfaceId),
            ContextFlyout = TabMenu(workspaceId, paneId, surfaceId),
        };
        AutomationProperties.SetName(item, title);
        if (panel.Tooltip is { } tooltip) ToolTipService.SetToolTip(item, tooltip);
        _tabItems[surfaceId] = item;
        return item;
    }

    /// <summary>Splits a new pane holding <paramref name="panel"/> beside the target surface, keeping the
    /// selection where it was unless <paramref name="focus"/>; left and up put it first.</summary>
    private (string SurfaceId, string PaneId, string WorkspaceId) SplitPanel(JsonElement p, IPanel panel, bool focus)
    {
        var (workspace, pane, _) = SplitSource(p);
        var (direction, insertFirst) = SplitPlacement(Text(p, "direction") ?? "right");
        var previous = SelectedWorkspace();
        var previousPane = previous?.SelectedPane;
        var newPane = Id("pane");
        var surfaceId = Id("surface");
        _panels[surfaceId] = panel;
        _snapshot = Dispatch(new { command = "split_pane", workspace_id = workspace.Id, pane_id = pane.Id, split_id = Id("split"), new_pane_id = newPane, new_surface_id = surfaceId, session_id = Id("session"), direction, ratio = 0.5, insert_first = insertFirst });
        if (focus) _snapshot = Dispatch(new { command = "select_workspace", workspace_id = workspace.Id });
        else if (previous is not null && previousPane is not null)
            _snapshot = Dispatch(new { command = "select_surface", workspace_id = previous.Id, pane_id = previousPane.Id, surface_id = previousPane.SelectedSurfaceId });
        ProjectSnapshot();
        return (surfaceId, newPane, workspace.Id);
    }

    /// <summary>The surface a panel splits from: the named surface, else the named workspace's focused
    /// one (as macOS resolves `workspace_id`), else the focused surface.</summary>
    private (WorkspaceSnapshot Workspace, PaneSnapshot Pane, string SurfaceId) SplitSource(JsonElement p)
    {
        if (Text(p, "surface_id") is not null || Text(p, "workspace_id") is null) return SurfaceTarget(p);
        var workspace = WorkspaceTarget(p);
        var pane = workspace.SelectedPane ?? throw NotFound("pane");
        return (workspace, pane, pane.SelectedSurfaceId);
    }

    /// <summary>File panels: the file in a new pane beside the source surface, with macOS's checks
    /// and reply.</summary>
    private object OpenFileFromControl(JsonElement p, bool asset)
    {
        var path = Path.GetFullPath(Required(p, "path"));
        if (Directory.Exists(path)) throw new ControlException("invalid_params", $"Path is a directory, not a file: {path}", new { path });
        if (!File.Exists(path)) throw new ControlException("not_found", $"File not found: {path}", new { path });
        try { File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete).Dispose(); }
        catch (UnauthorizedAccessException) { throw new ControlException("permission_denied", $"File not readable: {path}", new { path }); }
        var (_, sourcePane, sourceSurface) = SplitSource(p);
        if (asset && FileRouter.Classify(path) is not (FileRoute.Image or FileRoute.Model))
            throw new ControlException("invalid_params", $"Unsupported asset format: {path}", new { path });
        IPanel panel = asset ? NewAssetPanel(path) : NewMarkdownPanel(path);
        try
        {
            var (surfaceId, paneId, workspaceId) = SplitPanel(p, panel, Flag(p, "focus"));
            return new { surface_id = surfaceId, pane_id = paneId, workspace_id = workspaceId, source_surface_id = sourceSurface, source_pane_id = sourcePane.Id, target_pane_id = paneId, path };
        }
        catch
        {
            panel.Dispose();
            throw;
        }
    }

    /// <summary>A markdown panel whose links this window opens.</summary>
    private MarkdownPanel NewMarkdownPanel(string path)
    {
        var panel = new MarkdownPanel(path);
        panel.LinkRequested += OnMarkdownLink;
        return panel;
    }

    /// <summary>The selected tab's markdown panel, or null.</summary>
    private MarkdownPanel? ActiveMarkdown() =>
        SelectedWorkspace()?.SelectedPane?.SelectedSurfaceId is { } id ? _panels.GetValueOrDefault(id) as MarkdownPanel : null;

    private AssetPanel NewAssetPanel(string path) => new(path, ConfirmOpenAsync);

    private void OnMarkdownLink(MarkdownPanel panel, Uri target)
    {
        var surfaceId = _panels.FirstOrDefault(item => ReferenceEquals(item.Value, panel)).Key;
        OpenLinkedFile(surfaceId, target);
    }

    private void OpenLinkedFile(string surfaceId, Uri target)
    {
        // A UNC path would reach out to a remote share (and may send credentials), so it always asks first.
        var route = target.IsFile && !target.IsUnc ? FileRouter.Classify(target.LocalPath, AppSettings.Load().OpenFilesInPanels) : FileRoute.SystemApp;
        var owner = _snapshot.Workspaces.SelectMany(workspace => workspace.Panes.Select(pane => (Workspace: workspace, Pane: pane)))
            .FirstOrDefault(item => item.Pane.Surfaces.Any(surface => surface.Id == surfaceId));
        if (route != FileRoute.SystemApp && owner.Pane is not null)
        {
            var id = Id("surface");
            _panels[id] = route == FileRoute.Markdown ? NewMarkdownPanel(target.LocalPath) : NewAssetPanel(target.LocalPath);
            Apply(new { command = "create_surface", workspace_id = owner.Workspace.Id, pane_id = owner.Pane.Id, surface_id = id, session_id = Id("session") });
            return;
        }
        _ = ConfirmOpenAsync(target);
    }

    /// <summary>browser.externalAppOpenAllowlist's entry for opening <paramref name="target"/> with the app that
    /// handles its scheme, `handler|scheme` as macOS's `bundleId|scheme`, the handler being its ProgId (or its exe
    /// when it has none). Null for a file, which always asks, as on macOS: the file is the risk, not the app.</summary>
    internal static string? AllowlistEntry(Uri target, string? handler) =>
        target.IsFile || string.IsNullOrEmpty(handler) || handler.Contains('|') ? null : $"{handler}|{target.Scheme.ToLowerInvariant()}";

    /// <summary>The app a URL scheme opens in: the ProgId you chose for it, else the exe its own registration runs.</summary>
    private static string? SchemeHandler(string scheme)
    {
        try
        {
            var choice = $@"Software\Microsoft\Windows\Shell\Associations\UrlAssociations\{scheme}\";
            if ((Microsoft.Win32.Registry.CurrentUser.OpenSubKey(choice + "UserChoiceLatest")?.GetValue("ProgId")
                ?? Microsoft.Win32.Registry.CurrentUser.OpenSubKey(choice + "UserChoice")?.GetValue("ProgId")) is string { Length: > 0 } progId)
                return progId;
            var command = Microsoft.Win32.Registry.ClassesRoot.OpenSubKey($@"{scheme}\shell\open\command")?.GetValue(null) as string;
            if (string.IsNullOrWhiteSpace(command)) return null;
            var exe = command.TrimStart().StartsWith('"') ? command.TrimStart()[1..].Split('"')[0] : command.Trim().Split(' ')[0];
            return Path.GetFileName(exe) is { Length: > 0 } name ? name : null;
        }
        catch (Exception error) when (error is System.Security.SecurityException or IOException or UnauthorizedAccessException or ArgumentException)
        {
            return null;
        }
    }

    /// <summary>macOS ExternalOpenPolicy's prompt: "Open in the default app?" with the target, and for a scheme
    /// link "Always allow for this app", which browser.externalAppOpenAllowlist remembers.</summary>
    private async Task ConfirmOpenAsync(Uri target)
    {
        if (_dialogOpen || Root.XamlRoot is null) return;
        var shown = target.IsFile ? target.LocalPath : target.AbsoluteUri;
        var entry = AllowlistEntry(target, target.IsFile ? null : SchemeHandler(target.Scheme));
        var allowlist = AppSettings.Load().ExternalAppOpenAllowlist;
        if (entry is null || !allowlist.Contains(entry, StringComparer.OrdinalIgnoreCase))
        {
            var always = new CheckBox { Content = Localizer.Get("ExternalOpenAlwaysAllow"), Visibility = entry is null ? Visibility.Collapsed : Visibility.Visible };
            _dialogOpen = true;
            try
            {
                var dialog = new ContentDialog
                {
                    XamlRoot = Root.XamlRoot,
                    Title = string.Format(Localizer.Get("ExternalOpenTitle"), Localizer.Get("ExternalOpenDefaultApp")),
                    Content = new StackPanel { Spacing = 12, Children = { new TextBlock { Text = shown, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, always } },
                    PrimaryButtonText = Localizer.Get("ExternalOpenOpen"),
                    CloseButtonText = Localizer.Get("Cancel"),
                    DefaultButton = ContentDialogButton.Close,
                };
                if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            }
            finally { _dialogOpen = false; }
            // At most 200 remembered, as on macOS; entries that are not app|scheme are dropped on the way.
            if (always.IsChecked == true && entry is not null && allowlist.Count < 200)
            {
                try { ShortcutSettings.SetValues([("browser", "externalAppOpenAllowlist", new System.Text.Json.Nodes.JsonArray([.. allowlist.Append(entry).Select(item => (System.Text.Json.Nodes.JsonNode?)item)]))]); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidDataException) { LaunchLog.Write($"external open: not remembered: {error.Message}"); }
            }
        }
        try
        {
            if (target.IsFile) Process.Start(new ProcessStartInfo(target.LocalPath) { UseShellExecute = true })?.Dispose();
            else await Windows.System.Launcher.LaunchUriAsync(target);
        }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException)
        {
            await ShowErrorAsync(shown, error.Message);
        }
    }

    private Dictionary<string, string> SavedAssets() =>
        _panels.Where(item => item.Value is AssetPanel).Select(item => KeyValuePair.Create(item.Key, ((AssetPanel)item.Value).FilePath))
            .Concat(_restoreAssets).ToDictionary(item => item.Key, item => item.Value, StringComparer.Ordinal);

    private Dictionary<string, string> SavedPanels() =>
        _panels.Where(item => item.Value is MarkdownPanel).ToDictionary(item => item.Key, item => ((MarkdownPanel)item.Value).FilePath, StringComparer.Ordinal)
            .Concat(_restorePanels).ToDictionary(item => item.Key, item => item.Value, StringComparer.Ordinal);
}
