using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Programa;

/// <summary>The sidebar's "N files changed · Review" link, as macOS's review nudge: an agent's turn that left
/// uncommitted changes offers a review, and only a click opens one.</summary>
public sealed partial class MainWindow
{
    private ReviewNudges? _reviewNudges;

    /// <summary>app.reviewPanel, read once per settings load: pane headers and sidebar rows check it on every build.</summary>
    private ReviewPanelOpens _reviewPanelOpens = AppSettings.Load().ReviewPanel;

    private ReviewNudges ReviewNudgeTracker
    {
        get
        {
            if (_reviewNudges is not null) return _reviewNudges;
            _reviewNudges = new ReviewNudges(ChangeFingerprint.Of, work => DispatcherQueue.TryEnqueue(() => work()), work => Task.Run(work));
            _reviewNudges.Changed += surfaceId =>
            {
                if (WorkspaceOf(surfaceId) is { } workspace) UpdateSidebarRow(workspace.Id);
            };
            return _reviewNudges;
        }
    }

    /// <summary>A turn edge in a terminal. An open review panel already refreshes on these edges, so a workspace
    /// that has one is not probed, as on macOS.</summary>
    private void NoteReviewNudgeTurn(TerminalView terminal, string directory, bool started)
    {
        if (WorkspaceOf(terminal.SurfaceId) is not { } workspace
            || workspace.Panes.SelectMany(pane => pane.Surfaces).Any(surface => _panels.GetValueOrDefault(surface.Id) is ReviewPanel))
            return;
        if (started) ReviewNudgeTracker.TurnStarted(terminal.SurfaceId, directory);
        else ReviewNudgeTracker.TurnEnded(terminal.SurfaceId, directory);
    }

    /// <summary>Opening a review drops every nudge in its workspace.</summary>
    private void ClearReviewNudges(string workspaceId)
    {
        if (_reviewNudges is null || _snapshot.Workspaces.FirstOrDefault(item => item.Id == workspaceId) is not { } workspace) return;
        foreach (var surface in workspace.Panes.SelectMany(pane => pane.Surfaces)) _reviewNudges.Clear(surface.Id);
    }

    private HyperlinkButton ReviewNudgeLink(string workspaceId)
    {
        var link = new HyperlinkButton { Padding = new Thickness(0), Margin = new Thickness(0, 1, 0, 0), Visibility = Visibility.Collapsed };
        ToolTipService.SetToolTip(link, Localizer.Get("SidebarReviewNudgeTooltip"));
        link.Click += (_, _) =>
        {
            if (_snapshot.Workspaces.FirstOrDefault(item => item.Id == workspaceId) is not { } workspace) return;
            Apply(new { command = "select_workspace", workspace_id = workspaceId });
            var target = _reviewNudges?.Target(OrderedSurfaceIds(workspace));
            if (target is { } found && _terminals.GetValueOrDefault(found.SurfaceId) is { } terminal) _ = OpenReviewFromUiAsync(terminal);
            else ClearReviewNudges(workspaceId);
        };
        return link;
    }

    /// <summary>Shows the workspace's largest nudge, hidden while app.reviewPanel is Never.</summary>
    private void UpdateReviewNudge(List<string> surfaces, HyperlinkButton link)
    {
        var target = _reviewPanelOpens.AllowsUserOpen() ? _reviewNudges?.Target(surfaces) : null;
        if (target is not { } found)
        {
            link.Visibility = Visibility.Collapsed;
            return;
        }
        var files = found.Files == 1 ? Localizer.Get("SidebarReviewNudgeOneFile") : string.Format(Localizer.Get("SidebarReviewNudgeFiles"), found.Files);
        var action = Localizer.Get("SidebarReviewNudgeAction");
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        content.Children.Add(new FontIcon { Glyph = "", FontSize = 11 });
        content.Children.Add(new TextBlock { Text = files, FontSize = 11, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        content.Children.Add(new TextBlock { Text = "·", FontSize = 11 });
        content.Children.Add(new TextBlock { Text = action, FontSize = 11, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextDecorations = Windows.UI.Text.TextDecorations.Underline });
        link.Content = content;
        AutomationProperties.SetName(link, $"{files} · {action}");
        link.Visibility = Visibility.Visible;
    }
}
