using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Programa;

/// <summary>The sidebar footer's Provider Usage button, as on macOS: a panel with how much of the Claude and
/// OpenAI rate limits is left, read each time it opens ("Loading usage…" until the first answer).</summary>
public sealed partial class MainWindow
{
    /// <summary>The last answer, shown while a new read runs; account-wide, so every window shares it.</summary>
    private static readonly ProviderUsageCache Usage = new();

    private bool _showProviderUsage = AppSettings.Load().ShowProviderUsage;
    private AppBarButton? _usageButton;
    private UsagePanel? _usagePanel;

    private sealed class UsagePanel
    {
        internal StackPanel Body { get; } = new() { Spacing = 12, Width = 280 };
        internal ProviderUsageCache.Refresh Refresh { get; } = Usage.BeginRefresh();
        internal List<Task<UsageResult>> Pending { get; } = [];
    }

    private AppBarButton UsageButton()
    {
        var label = Localizer.Get("UsageButton");
        _usageButton = new AppBarButton { Icon = new FontIcon { Glyph = ((char)0xEC4A).ToString() }, LabelPosition = CommandBarLabelPosition.Collapsed, Width = 44, MinHeight = 44 };
        AutomationProperties.SetName(_usageButton, label);
        ToolTipService.SetToolTip(_usageButton, label);
        _usageButton.Click += (_, _) => ShowUsagePanel();
        return _usageButton;
    }

    private void ShowUsagePanel()
    {
        if (_usageButton?.XamlRoot is null) return;
        StopUsageRefresh();
        var panel = _usagePanel = new UsagePanel();
        var flyout = new Flyout { Content = new ScrollViewer { Content = panel.Body, MaxHeight = 480 } };
        Closed += UsageWindowClosed;
        flyout.Closed += (_, _) => { if (_usagePanel == panel) StopUsageRefresh(); };
        Usage.BeginFleet(panel.Refresh);
        RenderUsage(panel.Body, refreshing: true);
        ShowFooterFlyout(flyout, _usageButton);
        if (_usagePanel == panel)
        {
            _ = RefreshFleetAsync(panel);
            _ = RefreshUsageAsync(panel);
        }
    }

    private void UsageWindowClosed(object sender, WindowEventArgs args) => StopUsageRefresh();

    private void StopUsageRefresh()
    {
        if (_usagePanel is not { } panel) return;
        Closed -= UsageWindowClosed;
        _usagePanel = null;
        panel.Refresh.Cancel();
        Usage.CancelFleet(panel.Refresh);
        RenderOpenUsagePanels();
    }

    /// <summary>The refresh ring stays while a provider or Fleet is still reading.</summary>
    private static bool UsageRefreshing(UsagePanel panel) => panel.Pending.Count > 0 || Usage.Fleet.IsLoading;

    private static void RenderOpenUsagePanels()
    {
        foreach (var window in WindowRegistry.Windows)
        {
            if (window._usagePanel is { } open) RenderUsage(open.Body, UsageRefreshing(open));
        }
    }

    /// <summary>Fleet's boxes, read beside the providers so a slow Fleet never holds them up.</summary>
    private async Task RefreshFleetAsync(UsagePanel panel)
    {
        FleetResult result;
        try { result = await Task.Run(() => FleetStatus.FetchAsync(panel.Refresh.Token), panel.Refresh.Token); }
        catch (OperationCanceledException) { return; }
        if (Usage.MergeFleet(panel.Refresh, result)) RenderOpenUsagePanels();
    }

    /// <summary>Each provider's answer replaces its last one as it comes, so a slow Antigravity read never holds
    /// up Claude and OpenAI; the refresh ring stays until the last one answers.</summary>
    private async Task RefreshUsageAsync(UsagePanel panel)
    {
        var pending = panel.Pending;
        pending.AddRange(ProviderUsage.FetchEach(panel.Refresh.Token));
        while (pending.Count > 0)
        {
            var done = await Task.WhenAny(pending);
            pending.Remove(done);
            UsageResult result;
            try { result = await done; }
            catch (OperationCanceledException) { return; }
            if (_usagePanel != panel) return;
            // A sign-out must also clear a panel that finished reading in another window.
            var accepted = Usage.Merge(panel.Refresh, result);
            if (accepted) _ = SyncEngineCapacityAsync();
            foreach (var window in WindowRegistry.Windows)
            {
                if (window._usagePanel is { } open && (accepted || open == panel))
                    RenderUsage(open.Body, UsageRefreshing(open));
            }
        }
    }

    private static async Task SyncEngineCapacityAsync()
    {
        var snapshot = Usage.Results?.Where(result => result.State == "available").ToList();
        if (snapshot is not { Count: > 0 }) return;
        var order = Usage.BeginEngineSync();
        var now = DateTimeOffset.UtcNow;
        var outcome = await Task.Run(() => new EngineCapacityExport(snapshot, now).SaveIfConfigured());
        if (!Usage.RecordEngineSync(order, outcome, now)) return;
        RenderOpenUsagePanels();
    }

    private static void RenderUsage(StackPanel body, bool refreshing)
    {
        body.Children.Clear();
        // Until something has usage to show or an error, a read still running shows as loading, not as empty.
        var results = Usage.Results ?? [];
        var fleet = Usage.Fleet;
        if (!fleet.IsVisible && (Usage.Results is null || (refreshing && results.All(result => result.State == "unavailable"))))
        {
            var loading = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Center, MinHeight = 80 };
            loading.Children.Add(new ProgressRing { IsActive = true, Width = 16, Height = 16, VerticalAlignment = VerticalAlignment.Center });
            loading.Children.Add(Secondary(Localizer.Get("UsageLoading"), 12, VerticalAlignment.Center));
            body.Children.Add(loading);
            return;
        }
        if (refreshing)
        {
            var ring = new ProgressRing { IsActive = true, Width = 12, Height = 12, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 0, 0, -12) };
            AutomationProperties.SetName(ring, Localizer.Get("UsageRefreshing"));
            body.Children.Add(ring);
        }
        var available = results.Where(result => result.State == "available").ToList();
        var failed = results.Where(result => result.State == "failed").ToList();
        if (available.Count == 0 && failed.Count == 0 && !fleet.IsVisible)
        {
            var empty = new StackPanel { Spacing = 4 };
            empty.Children.Add(new TextBlock { Text = Localizer.Get("UsageEmptyTitle"), FontSize = 12, FontWeight = FontWeights.SemiBold });
            empty.Children.Add(Secondary(Localizer.Get("UsageEmptySubtitle"), 11));
            body.Children.Add(empty);
        }
        foreach (var result in available)
        {
            if (result != available[0]) body.Children.Add(new Border { Height = 1, Background = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] });
            var section = new StackPanel { Spacing = 8 };
            var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            header.Children.Add(new TextBlock { Text = ProviderName(result.Provider), FontSize = 12, FontWeight = FontWeights.SemiBold });
            if (SummaryText(result.Summary) is { } summary) header.Children.Add(Secondary(summary, 10, VerticalAlignment.Bottom));
            section.Children.Add(header);
            foreach (var window in result.Windows) section.Children.Add(UsageRow(window));
            body.Children.Add(section);
        }
        foreach (var result in failed)
        {
            // As on macOS, a divider sets each failure apart from whatever section came before it.
            if (available.Count > 0 || result != failed[0]) body.Children.Add(new Border { Height = 1, Background = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] });
            var section = new StackPanel { Spacing = 4 };
            section.Children.Add(new TextBlock { Text = ProviderName(result.Provider), FontSize = 12, FontWeight = FontWeights.SemiBold });
            var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            line.Children.Add(new FontIcon { Glyph = ((char)0xE7BA).ToString(), FontSize = 12 });
            line.Children.Add(new TextBlock { Text = Localizer.Get(result.Error switch
            {
                "claudeInvalid" => "UsageErrorClaudeInvalid",
                "claudeRead" => "UsageErrorClaudeRead",
                "claudeSignedOut" => "UsageErrorClaudeSignedOut",
                "claudeNoActiveWindow" => "UsageErrorClaudeNoActiveWindow",
                "codexInvalid" => "UsageErrorCodexInvalid",
                "antigravityRead" => "UsageErrorAntigravityRead",
                _ => "UsageErrorCodexRead",
            }), FontSize = 11, TextWrapping = TextWrapping.Wrap });
            section.Children.Add(line);
            body.Children.Add(section);
        }
        if (fleet.IsVisible)
        {
            if (available.Count > 0 || failed.Count > 0) body.Children.Add(new Border { Height = 1, Background = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] });
            body.Children.Add(FleetSection(fleet));
        }
        if (available.Count > 0 && Usage.EngineSyncState != EngineSyncStatus.Idle)
        {
            body.Children.Add(new Border { Height = 1, Background = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] });
            body.Children.Add(EngineSyncFooter(refreshing));
        }
    }

    private static FrameworkElement EngineSyncFooter(bool refreshing)
    {
        if (Usage.EngineSyncState == EngineSyncStatus.Synced && Usage.EngineLastSyncedAt is { } syncedAt)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
            row.Children.Add(new FontIcon { Glyph = ((char)0xE73E).ToString(), FontSize = 10, Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] });
            var label = Secondary(string.Format(Localizer.Get("UsageEngineAutoSynced"), syncedAt.ToLocalTime().ToString("t", CultureInfo.CurrentCulture)), 10, VerticalAlignment.Center);
            row.Children.Add(label);
            ToolTipService.SetToolTip(row, Localizer.Get("UsageEngineAutoSyncHelp"));
            return row;
        }
        var failed = new StackPanel { Spacing = 6 };
        failed.Children.Add(Secondary(Localizer.Get("UsageEngineSyncFailed"), 11));
        var retry = new Button { Content = Localizer.Get("UsageEngineSyncRetry"), MinHeight = 44, IsEnabled = !refreshing };
        retry.Click += (_, _) => _ = SyncEngineCapacityAsync();
        failed.Children.Add(retry);
        return failed;
    }

    /// <summary>The window's name and what is left, a bar of the rest (orange from 60% used, red from 85%), and the reset.</summary>
    private static FrameworkElement UsageRow(UsageWindow window)
    {
        var name = window.Kind switch
        {
            "named" => window.Name ?? string.Empty,
            "session" => Localizer.Get("UsageCurrentSession"),
            "window" => Localizer.Get("UsageCurrentWindow"),
            "weekly" => Localizer.Get("UsageWeekly"),
            _ => string.Format(Localizer.Get(window.Minutes % 1_440 == 0 ? "UsageDurationDays" : window.Minutes % 60 == 0 ? "UsageDurationHours" : "UsageDurationMinutes"),
                window.Minutes % 1_440 == 0 ? window.Minutes / 1_440 : window.Minutes % 60 == 0 ? window.Minutes / 60 : window.Minutes),
        };
        // Antigravity's model groups: "Gemini · Weekly".
        var label = window.Group is { } group ? string.Format(Localizer.Get("UsageGroupedWindow"), group, name) : name;
        var left = string.Format(Localizer.Get("UsageLeft"), 100 - window.UsedPercent);
        var remaining = window.ResetsAt - DateTimeOffset.UtcNow;
        // A window nothing has used has no reset time, and no reset line.
        var reset = remaining is null ? null : remaining <= TimeSpan.Zero
            ? Localizer.Get("UsageResetsNow")
            : string.Format(Localizer.Get("UsageResetsIn"), remaining.Value.TotalMinutes < 60
                ? string.Format(Localizer.Get("UsageResetMinutes"), Math.Max(1, (int)remaining.Value.TotalMinutes))
                : remaining.Value.TotalHours < 24
                    ? string.Format(Localizer.Get("UsageResetHours"), (int)remaining.Value.TotalHours)
                    : string.Format(Localizer.Get("UsageResetDays"), (int)remaining.Value.TotalHours / 24));

        var row = new StackPanel { Spacing = 5 };
        var top = new Grid();
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.Children.Add(new TextBlock { Text = label, FontSize = 11, FontWeight = FontWeights.Medium, TextTrimming = TextTrimming.CharacterEllipsis });
        var percent = new TextBlock { Text = left, FontSize = 10, FontWeight = FontWeights.Medium, FontFamily = new FontFamily("Cascadia Mono, Consolas") };
        Grid.SetColumn(percent, 1);
        top.Children.Add(percent);
        row.Children.Add(top);
        row.Children.Add(new ProgressBar
        {
            Minimum = 0, Maximum = 100, Value = 100 - window.UsedPercent, Height = 4, MinHeight = 4,
            Foreground = UsageBarBrush(window.UsedPercent),
        });
        if (reset is not null) row.Children.Add(Secondary(reset, 10));
        AutomationProperties.SetName(row, reset is null ? $"{label}, {left}" : $"{label}, {left}, {reset}");
        return row;
    }

    /// <summary>Secondary below 60% used, orange from 60%, red from 85%.</summary>
    private static Brush UsageBarBrush(int usedPercent) => usedPercent switch
    {
        < 60 => (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
        < 85 => new SolidColorBrush(Colors.Orange),
        _ => new SolidColorBrush(Colors.Red),
    };

    private static string ProviderName(string provider) => Localizer.Get(provider switch
    {
        "claude" => "UsageClaude",
        "antigravity" => "UsageAntigravity",
        _ => "UsageCodex",
    });

    /// <summary>"Pro plan · 12.50 credits · 3 reset credits".</summary>
    private static string? SummaryText(UsageSummary? summary)
    {
        if (summary is null) return null;
        var parts = new List<string>();
        if (summary.Plan is { } plan) parts.Add(string.Format(Localizer.Get("UsagePlan"), CultureInfo.InvariantCulture.TextInfo.ToTitleCase(plan.ToLowerInvariant())));
        if (summary.Unlimited) parts.Add(Localizer.Get("UsageUnlimitedCredits"));
        else if (summary.Balance is { } balance) parts.Add(string.Format(Localizer.Get("UsageCreditBalance"), balance));
        if (summary.ResetCredits is { } count) parts.Add(string.Format(Localizer.Get("UsageResetCredits"), count));
        return parts.Count == 0 ? null : string.Join(" · ", parts);
    }

    private static TextBlock Secondary(string text, double size, VerticalAlignment alignment = VerticalAlignment.Top) => new()
    {
        Text = text, FontSize = size, TextWrapping = TextWrapping.Wrap, VerticalAlignment = alignment,
        Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
    };
}
