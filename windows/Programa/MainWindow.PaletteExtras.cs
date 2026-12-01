using System.Globalization;
using Windows.ApplicationModel.DataTransfer;

namespace Programa;

/// <summary>Command palette entries macOS has that no shortcut covers: Equalize Splits, Clear
/// Workspace Name, Clear Tab Name, Open All Workspace PR Links, Paste Context From Pane…, Restore
/// Previous Session…, Open Storage and Copy Debug Info, each shown only when it applies, as on macOS.</summary>
public sealed partial class MainWindow
{
    private IEnumerable<(string Label, string Hint, string Keywords, Action Run)> ExtraPaletteEntries()
    {
        if (SelectedWorkspace() is { } workspace)
        {
            var name = _sidebarRows.GetValueOrDefault(workspace.Id)?.Title.Text ?? workspace.Title ?? workspace.Id;
            var id = workspace.Id;
            if (workspace.Panes.Count > 1)
                yield return (Localizer.Get("PaletteEqualizeSplits"), name, "split equalize balance divider layout", () => EqualizeSplits(id));
            if (workspace.Title is not null)
                yield return (Localizer.Get("PaletteClearWorkspaceName"), name, "clear workspace name", () => TryWorkspaceAction(id, "clear_name"));
            if (workspace.SelectedPane is { } pane && SurfaceTitle(pane.SelectedSurfaceId) is not null)
            {
                var (paneId, surfaceId) = (pane.Id, pane.SelectedSurfaceId);
                yield return (Localizer.Get("PaletteClearTabName"), name, "clear tab name", () => Apply(new { command = "rename_surface", workspace_id = id, pane_id = paneId, surface_id = surfaceId, title = (string?)null }));
            }
            var pullRequests = WorkspacePullRequests(workspace.Panes.SelectMany(item => item.Surfaces).Select(surface => surface.Id));
            if (pullRequests.Count > 0)
                yield return (Localizer.Get("PaletteOpenWorkspacePullRequests"), name, "pull request review merge pr mr open links workspace", () =>
                {
                    foreach (var pullRequest in pullRequests)
                        if (Uri.TryCreate(pullRequest.Url, UriKind.Absolute, out var uri) && uri.Scheme is "https" or "http") OpenUrl(uri.AbsoluteUri);
                });
        }
        if (ActiveTerminal() is { } target)
            yield return (Localizer.Get("PalettePasteContextFromPane"), string.Empty, "paste context handoff pane output agent prompt", () => _ = PickHandoffSourceAsync(target));
        if (SessionHistory.Archives(SessionStore.DefaultPath, owned: false).Count > 0)
            yield return (Localizer.Get("PaletteRestoreSession"), Localizer.Get("PaletteSession"), "restore session previous snapshot history reopen recover", () => _ = PickSessionToRestoreAsync());
        yield return (Localizer.Get("PaletteOpenStorage"), Localizer.Get("PaletteStorage"), "storage disk space cache caches clean cleanup reclaim free", ShowStoragePanel);
        yield return (Localizer.Get("PaletteCopyDebugInfo"), Localizer.Get("PaletteCopyDebugInfoHint"), "copy debug info version build bug report diagnostics system windows support about", CopyDebugInfo);
    }

    private void EqualizeSplits(string workspaceId)
    {
        if (_snapshot.Workspaces.FirstOrDefault(item => item.Id == workspaceId) is not { } workspace) return;
        var ratios = PaneGeometry.Equalized(workspace.Layout, null);
        foreach (var (splitId, ratio) in ratios)
            _snapshot = Dispatch(new { command = "resize_split", workspace_id = workspaceId, split_id = splitId, ratio });
        if (ratios.Count > 0) ProjectSnapshot();
    }

    /// <summary>Paste Context From Pane…: the other terminals, in every window, and picking one pastes
    /// its last 200 lines into <paramref name="target"/>, as macOS's palette does. Nothing is submitted.</summary>
    private async Task PickHandoffSourceAsync(TerminalView target)
    {
        var entries = new List<(string Label, string Hint, Action Run)>();
        foreach (var window in WindowRegistry.Windows)
            foreach (var workspace in window._snapshot.Workspaces)
            {
                var workspaceName = window._sidebarRows.GetValueOrDefault(workspace.Id)?.Title.Text ?? workspace.Title ?? workspace.Id;
                foreach (var surface in workspace.Panes.SelectMany(pane => pane.Surfaces))
                {
                    if (window._terminals.GetValueOrDefault(surface.Id) is not { } source || ReferenceEquals(source, target)) continue;
                    var label = window.TabTitle(source);
                    entries.Add((label, workspaceName, () =>
                    {
                        source.EnsureStarted();
                        var text = PaneHandoff.Format(label, source.OutputText(PaneHandoff.DefaultLineCount), null);
                        try { target.PasteText(text); }
                        catch (ControlException) { return; }
                        target.FocusTerminal();
                    }));
                }
            }
        await ShowPickerAsync(entries, new Dictionary<string, string>(StringComparer.Ordinal), Localizer.Get("PalettePasteContextPlaceholder"), Localizer.Get("PalettePasteContextFromPane"));
    }

    /// <summary>Restore Previous Session…: the archived sessions that restore, newest first, opened as
    /// new windows (snapshot.restore).</summary>
    private async Task PickSessionToRestoreAsync()
    {
        var entries = SessionHistory.Summaries().Where(summary => summary.Restorable).Select(summary =>
        {
            var id = summary.Id;
            var label = summary.SavedAt.ToLocalTime().ToString("g", CultureInfo.CurrentCulture);
            var hint = string.Format(Localizer.Get(summary.Workspaces == 1 ? "PaletteSessionWorkspace" : "PaletteSessionWorkspaces"), summary.Workspaces);
            return (label, hint, (Action)(() =>
            {
                try { WindowRegistry.RestoreSnapshot(id); }
                catch (ControlException error) { _ = ShowErrorAsync(Localizer.Get("PaletteRestoreSession"), error.Message); }
            }));
        }).ToList();
        await ShowPickerAsync(entries, new Dictionary<string, string>(StringComparer.Ordinal), Localizer.Get("PaletteRestoreSessionPlaceholder"), Localizer.Get("PaletteRestoreSession"));
    }

    private static void CopyDebugInfo()
    {
        var package = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
        package.SetText(DebugInfo.Text(BuildIdentity.Version, BuildIdentity.Build, BuildIdentity.Commit, Environment.OSVersion.Version));
        Clipboard.SetContent(package);
    }
}

/// <summary>Another pane's recent output as context for an agent prompt (macOS PaneHandoffFormatter).</summary>
internal static class PaneHandoff
{
    internal const int DefaultLineCount = 200;

    /// <summary>The pasted block ends with a newline so what is typed next starts on its own line.</summary>
    internal static string Format(string sourceLabel, string text, string? note)
    {
        var lines = text.Replace("\r\n", "\n", StringComparison.Ordinal).Split('\n').ToList();
        while (lines.Count > 0 && string.IsNullOrWhiteSpace(lines[^1])) lines.RemoveAt(lines.Count - 1);
        var body = lines.Count == 0 ? "(no output)" : string.Join('\n', lines);
        var result = $"Context from {sourceLabel}:\n{body}\n";
        if (note?.Trim() is { Length: > 0 } trimmed) result += $"\nNote: {trimmed}\n";
        return result;
    }
}

/// <summary>Plain-text app and system details for a bug report (macOS DebugInfoReport). The labels
/// stay in English on purpose: the text is pasted into issues, not shown in the UI.</summary>
internal static class DebugInfo
{
    internal static string Text(string version, string build, string commit, Version os)
    {
        var lines = new List<string> { $"Programa: {(version.Length > 0 ? version : "?")} ({(build.Length > 0 ? build : "?")})" };
        if (commit.Length > 0) lines.Add($"Commit: {commit}");
        lines.Add($"Windows: {os.Major}.{os.Minor}.{os.Build}");
        return string.Join('\n', lines) + "\n";
    }
}
