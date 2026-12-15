using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Pickers;

namespace Programa;

/// Kept separate from Provider Usage, which can start provider processes when opened.
internal sealed class EngineRecommendationView : StackPanel
{
    private abstract record ConfirmationState
    {
        internal sealed record Idle : ConfirmationState;
        internal sealed record Reviewing : ConfirmationState;
        internal sealed record Confirmed(EngineRecommendation.LaunchHandoff Handoff, bool Copied) : ConfirmationState;
    }

    private readonly TextBlock _status = Line("");
    private readonly StackPanel _result = new() { Spacing = 8 };
    private readonly DispatcherTimer _clock = new();
    private Action? _refresh;
    private EngineRecommendation.Discovered? _current;
    private string? _manualPath;
    private readonly Func<string?> _workspaceTitle;
    private readonly Button _automatic = MainWindow.SettingsAction("EngineAutomatic");
    private CancellationTokenSource? _preview;
    private int _visit;
    private int _loadGeneration;

    internal EngineRecommendationView(Window window)
    {
        Spacing = 8;
        _workspaceTitle = () => (window as MainWindow)?.SelectedWorkspaceTitle;
        _automatic.Visibility = Visibility.Collapsed;
        var open = MainWindow.SettingsAction("EngineOpen");
        var refresh = MainWindow.SettingsAction("EngineRefresh");
        open.Click += async (_, _) => await PickAsync(open, refresh, window);
        refresh.Click += async (_, _) => await DiscoverAsync(open, refresh, quiet: false);
        _automatic.Click += async (_, _) =>
        {
            _manualPath = null;
            _automatic.Visibility = Visibility.Collapsed;
            Clear("EngineReading");
            await DiscoverAsync(open, refresh, quiet: false);
        };
        var actions = new Grid { ColumnSpacing = 8, ColumnDefinitions = { new(), new() } };
        Grid.SetColumn(refresh, 1);
        open.HorizontalAlignment = refresh.HorizontalAlignment = HorizontalAlignment.Stretch;
        actions.Children.Add(open);
        actions.Children.Add(refresh);
        AutomationProperties.SetLiveSetting(_status, AutomationLiveSetting.Polite);
        _status.Visibility = Visibility.Collapsed;
        Children.Add(Line(Localizer.Get("EngineIntro")));
        Children.Add(actions);
        Children.Add(_automatic);
        Children.Add(_status);
        Children.Add(_result);
        Loaded += (_, _) =>
        {
            window.Activated += Activated;
            window.Closed += Closed;
            _clock.Tick += Tick;
            if (_refresh is not null) _refresh();
            _ = DiscoverAsync(open, refresh, quiet: _current is not null);
        };
        Unloaded += (_, _) => Stop();

        void Tick(object? sender, object args) => _refresh?.Invoke();
        void Activated(object sender, WindowActivatedEventArgs args)
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated) return;
            _refresh?.Invoke();
            if (open.IsEnabled) _ = DiscoverAsync(open, refresh, quiet: true);
        }
        void Closed(object sender, WindowEventArgs args)
        {
            _refresh = null;
            Stop();
        }
        void Stop()
        {
            _visit++;
            _loadGeneration++;
            _clock.Stop();
            _clock.Tick -= Tick;
            _preview?.Cancel();
            window.Activated -= Activated;
            window.Closed -= Closed;
            if (!open.IsEnabled && _refresh is null) _status.Visibility = Visibility.Collapsed;
            open.IsEnabled = true;
            refresh.IsEnabled = true;
        }
    }

    private async Task DiscoverAsync(Button open, Button refresh, bool quiet)
    {
        var visit = _visit;
        var generation = ++_loadGeneration;
        bool Current() => IsLoaded && _visit == visit && _loadGeneration == generation;
        if (!quiet)
        {
            open.IsEnabled = false;
            refresh.IsEnabled = false;
        }
        var explicitPath = _manualPath;
        var workspace = _workspaceTitle();
        _preview?.Cancel();
        using var preview = new CancellationTokenSource();
        _preview = preview;
        try
        {
            var discovered = await Task.Run(() =>
                EngineRecommendationRunner.ResolveAsync(explicitPath, workspace, preview.Token));
            if (!Current()) return;
            if (discovered is null || (discovered.Path is null && workspace != _workspaceTitle()))
            {
                Clear(explicitPath is null ? "EngineNoSaved" : "EngineInvalid");
                return;
            }
            if (_current is not null
                && string.Equals(_current.Path, discovered.Path, StringComparison.OrdinalIgnoreCase)
                && _current.Report.MatchesContent(discovered.Report))
            {
                _refresh?.Invoke();
                return;
            }
            _current = discovered;
            Render(discovered.Report);
        }
        finally
        {
            if (_preview == preview) _preview = null;
            if (!quiet && IsLoaded && _visit == visit)
            {
                open.IsEnabled = true;
                refresh.IsEnabled = true;
            }
        }
    }

    private async Task PickAsync(Button open, Button refresh, Window window)
    {
        _preview?.Cancel();
        var visit = _visit;
        var generation = ++_loadGeneration;
        bool Current() => IsLoaded && _visit == visit && _loadGeneration == generation;
        open.IsEnabled = false;
        refresh.IsEnabled = false;
        try
        {
            var picker = new FileOpenPicker { SuggestedStartLocation = PickerLocationId.ComputerFolder };
            picker.FileTypeFilter.Add(".json");
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(window));
            if (await picker.PickSingleFileAsync() is not { } file || !Current()) return;
            var path = file.Path;
            Clear("EngineReading");
            var report = await Task.Run(() => EngineRecommendation.Open(path));
            if (!Current()) return;
            if (report is null) { Clear("EngineInvalid"); return; }
            _manualPath = path;
            _automatic.Visibility = Visibility.Visible;
            _current = new EngineRecommendation.Discovered(path, report);
            _ = Task.Run(() => EngineRecommendation.SaveLastPath(path));
            Render(report);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException
            or InvalidOperationException or NotSupportedException or System.Runtime.InteropServices.COMException
            or System.Security.SecurityException)
        {
            if (Current()) Clear("EngineInvalid");
        }
        finally
        {
            if (IsLoaded && _visit == visit)
            {
                open.IsEnabled = true;
                refresh.IsEnabled = true;
            }
        }
    }

    private void Clear(string message)
    {
        _clock.Stop();
        _refresh = null;
        _current = null;
        _result.Children.Clear();
        _status.Visibility = Visibility.Visible;
        _status.Text = Localizer.Get(message);
    }

    private void Render(EngineRecommendation report)
    {
        _clock.Stop();
        _result.Children.Clear();
        _status.Visibility = Visibility.Visible;
        var live = _current?.Path is null;
        _status.Text = Localizer.Get(report.IsLocalPreview ? "EngineLocalPreviewNotice"
            : live ? "EngineLiveNotice" : "EngineUnverified");
        var warning = Line("");
        warning.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        var summary = Line("");
        var saved = EngineRecommendation.FormatTime(report.AsOf);
        var stages = new List<Action<long, bool>>();
        ConfirmationState confirmationState = new ConfirmationState.Idle();
        var confirmationContainer = new StackPanel { Spacing = 8 };
        AutomationProperties.SetLiveSetting(warning, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(summary, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(confirmationContainer, AutomationLiveSetting.Polite);
        _result.Children.Add(warning);
        _result.Children.Add(summary);
        var timestamp = Localizer.Get(live ? "EngineGenerated" : "EngineSaved");
        _result.Children.Add(Line(string.Format(timestamp, report.Project, saved)));
        var profile = Localizer.Get(report.Profile switch
        {
            "approved-cloud" => "EngineCloud",
            "restricted" => "EngineRestricted",
            "local-only" => "EngineLocal",
            "disabled" => "EngineDisabled",
            _ => "EngineNoPolicy",
        });
        _result.Children.Add(Line(report.Revision is null ? profile : string.Format(Localizer.Get("EnginePolicy"), profile, report.Revision)));
        if (report.ExpiresAt is { } expires)
            _result.Children.Add(Line(expires == EngineRecommendation.NoExpiry ? Localizer.Get("EngineNoExpiry")
                : string.Format(Localizer.Get("EngineExpiry"), EngineRecommendation.FormatTime(expires))));

        Stage("director", "EngineDirector");
        if (report.Performance) Stage("performance", "EnginePerformance");

        _result.Children.Add(new Border
        {
            Height = 1,
            Background = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"],
        });
        _result.Children.Add(confirmationContainer);

        void RenderConfirmation(long now)
        {
            var candidate = report.ConfirmSelection(now);
            if (confirmationState is ConfirmationState.Reviewing && candidate is null)
                confirmationState = new ConfirmationState.Idle();
            else if (confirmationState is ConfirmationState.Confirmed confirmed && !report.IsHandoffValid(confirmed.Handoff, now))
                confirmationState = new ConfirmationState.Idle();

            confirmationContainer.Children.Clear();
            switch (confirmationState)
            {
                case ConfirmationState.Idle:
                {
                    var start = MainWindow.SettingsAction("EngineConfirmStart");
                    start.IsEnabled = candidate is not null;
                    start.Click += (_, _) =>
                    {
                        var clickNow = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                        if (report.CanConfirm(clickNow))
                        {
                            confirmationState = new ConfirmationState.Reviewing();
                            RenderConfirmation(clickNow);
                        }
                    };
                    confirmationContainer.Children.Add(start);
                    if (candidate is null)
                    {
                        var note = Line(Localizer.Get("EngineConfirmUnavailable"));
                        note.Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];
                        confirmationContainer.Children.Add(note);
                    }
                    break;
                }
                case ConfirmationState.Reviewing when candidate is not null:
                {
                    var body = new StackPanel { Spacing = 6 };
                    var title = Line(Localizer.Get("EngineConfirmReviewTitle"));
                    title.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                    AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level3);
                    body.Children.Add(title);
                    var policyLine = Line(string.Format(Localizer.Get("EnginePolicy"), profile, candidate.RecommendationRevision));
                    policyLine.Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];
                    body.Children.Add(policyLine);
                    foreach (var seat in candidate.Seats)
                        body.Children.Add(ConfirmationSeatBlock(seat, now));
                    var reviewNote = Line(Localizer.Get("EngineConfirmReviewNote"));
                    reviewNote.Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];
                    body.Children.Add(reviewNote);
                    var buttons = new StackPanel { Spacing = 8 };
                    var confirm = MainWindow.SettingsAction("EngineConfirmAction");
                    confirm.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
                    confirm.Click += (_, _) =>
                    {
                        var clickNow = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                        confirmationState = report.ConfirmSelection(clickNow) is { } verified
                            ? new ConfirmationState.Confirmed(verified, Copied: false)
                            : new ConfirmationState.Idle();
                        RenderConfirmation(clickNow);
                    };
                    var cancel = MainWindow.SettingsAction("EngineConfirmCancel");
                    cancel.Click += (_, _) =>
                    {
                        confirmationState = new ConfirmationState.Idle();
                        RenderConfirmation(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                    };
                    buttons.Children.Add(confirm);
                    buttons.Children.Add(cancel);
                    body.Children.Add(buttons);
                    confirmationContainer.Children.Add(ConfirmationCard(body));
                    break;
                }
                case ConfirmationState.Confirmed confirmed when report.IsHandoffValid(confirmed.Handoff, now):
                {
                    var body = new StackPanel { Spacing = 6 };
                    var title = Line(Localizer.Get("EngineConfirmConfirmedTitle"));
                    title.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
                    AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level3);
                    body.Children.Add(title);
                    var meta = Line(string.Join(" · ",
                        confirmed.Handoff.Project,
                        string.Format(Localizer.Get("EnginePolicy"), profile, confirmed.Handoff.RecommendationRevision),
                        Localizer.Get("EngineConfirmNoFallback")));
                    meta.Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];
                    body.Children.Add(meta);
                    foreach (var seat in confirmed.Handoff.Seats)
                        body.Children.Add(ConfirmationSeatBlock(seat, now));
                    var buttons = new StackPanel { Spacing = 8 };
                    var copy = MainWindow.SettingsAction(confirmed.Copied ? "EngineConfirmCopied" : "EngineConfirmCopy");
                    copy.Click += (_, _) =>
                    {
                        try
                        {
                            var package = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
                            package.SetText(confirmed.Handoff.ToJson());
                            Clipboard.SetContent(package);
                            confirmationState = new ConfirmationState.Confirmed(confirmed.Handoff, Copied: true);
                            RenderConfirmation(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                        }
                        catch (Exception error) when (error is System.Runtime.InteropServices.COMException or InvalidOperationException) { }
                    };
                    var clear = MainWindow.SettingsAction("EngineConfirmClear");
                    clear.Click += (_, _) =>
                    {
                        confirmationState = new ConfirmationState.Idle();
                        RenderConfirmation(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                    };
                    buttons.Children.Add(copy);
                    buttons.Children.Add(clear);
                    body.Children.Add(buttons);
                    confirmationContainer.Children.Add(ConfirmationCard(body));
                    break;
                }
            }
        }

        // Refresh the saved snapshot in place so expanded alternatives and focus survive a clock change.
        _refresh = () =>
        {
            if (!IsLoaded) return;
            _clock.Stop();
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var current = report.IsCurrent(now);
            var key = report.WarningKey(now);
            warning.Visibility = key is null ? Visibility.Collapsed : Visibility.Visible;
            warning.Text = key is null ? "" : Localizer.Get(key);
            summary.Text = Localizer.Get(report.ShowsChoice(now) ? report.SummaryKey : "EngineManual");
            foreach (var update in stages) update(now, current);
            RenderConfirmation(now);
            _clock.Interval = report.RefreshDelay(now);
            _clock.Start();
        };
        _refresh();

        void Stage(string stage, string heading)
        {
            var title = Line(Localizer.Get(heading));
            title.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
            AutomationProperties.SetHeadingLevel(title, AutomationHeadingLevel.Level3);
            _result.Children.Add(title);
            var seats = report.Options.Where(seat => seat.Stage == stage).ToArray();
            var chosen = seats.FirstOrDefault(seat => seat.Status == "selected");
            var choice = Line(Localizer.Get("EngineNoChoice"));
            _result.Children.Add(choice);
            foreach (var group in report.Blocked.Where(block => block.Stage == stage).GroupBy(block => block.Reason))
            {
                var reason = Localizer.Get("EngineBlock_" + group.Key);
                var line = Line("");
                _result.Children.Add(line);
                stages.Add((now, _) =>
                {
                    var blocks = group.Where(block => report.ShowsBlock(block, now)).ToArray();
                    var models = string.Join(", ", blocks.Select(block => block.Model).Where(model => model != "unsupported"));
                    line.Visibility = blocks.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
                    line.Text = blocks.Length == 0 ? "" : models.Length == 0 ? reason : $"{reason} · {models}";
                });
            }
            if (seats.Length == 0) return;
            var rows = new StackPanel { Spacing = 8 };
            var labels = seats.Select(seat => (Seat: seat, Label: Line(""))).ToArray();
            foreach (var row in labels) rows.Children.Add(row.Label);
            var alternatives = new Expander
            {
                Header = Localizer.Get("EngineAlternatives"),
                Content = rows,
                HorizontalAlignment = HorizontalAlignment.Stretch,
            };
            _result.Children.Add(alternatives);
            stages.Add((now, current) =>
            {
                var selected = current ? chosen : null;
                var reason = chosen is not null && chosen.IsStale(now) ? "\n" + Reading(chosen, now) : "";
                choice.Text = selected is null ? Localizer.Get("EngineNoChoice") + reason : Describe(selected, now);
                alternatives.Visibility = selected is not null && seats.Length == 1 ? Visibility.Collapsed : Visibility.Visible;
                foreach (var (seat, label) in labels)
                {
                    label.Visibility = seat == selected ? Visibility.Collapsed : Visibility.Visible;
                    if (seat == selected) continue;
                    var reading = Describe(seat, now);
                    label.Text = current && seat != chosen && !seat.IsStale(now)
                        ? Localizer.Get("EngineSeat_" + seat.Status) + " · " + reading
                        : string.Format(timestamp, reading, saved);
                }
            });
        }
    }

    private static Border ConfirmationCard(UIElement child) => new()
    {
        Padding = new Thickness(12),
        CornerRadius = new CornerRadius(6),
        BorderThickness = new Thickness(1),
        Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
        BorderBrush = (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"],
        Child = child,
    };

    private static FrameworkElement ConfirmationSeatBlock(EngineRecommendation.SeatHandoff seat, long now)
    {
        var stageTitle = Localizer.Get(seat.Stage == "director" ? "EngineDirector" : "EnginePerformance");
        var account = seat.ExpectedAccount == "current" ? Localizer.Get("EngineCurrent") : seat.ExpectedAccount;
        var harness = seat.Harness switch { "codex" => "Codex", "claude" => "Claude Code", _ => "Antigravity" };
        var freshness = seat.Freshness == "fresh" && seat.ObservedAt is { } at && at <= now && seat.Remaining is { } remaining
            ? string.Format(Localizer.Get("EngineFresh"), remaining, EngineRecommendation.FormatTime(at))
            : Localizer.Get("EngineUnknown");
        return Line($"{stageTitle} · {seat.Model} · {harness}\n{account} · {freshness}");
    }

    private static string Describe(EngineRecommendation.Seat seat, long now)
    {
        var account = seat.Account == "current" ? Localizer.Get("EngineCurrent") : seat.Account;
        var harness = seat.Harness switch { "codex" => "Codex", "claude" => "Claude Code", _ => "Antigravity" };
        return $"{seat.Model} · {harness} · {account}\n{Reading(seat, now)}";
    }

    private static string Reading(EngineRecommendation.Seat seat, long now)
    {
        if (seat.ObservedAt is not { } at || at > now || seat.Remaining is not { } remaining) return Localizer.Get("EngineUnknown");
        var key = seat.IsStale(now) ? "EngineStale" : "EngineFresh";
        return string.Format(Localizer.Get(key), remaining, EngineRecommendation.FormatTime(at));
    }

    private static TextBlock Line(string text) => new() { Text = text, TextWrapping = TextWrapping.Wrap };
}
