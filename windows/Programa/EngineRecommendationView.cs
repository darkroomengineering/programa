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
        internal sealed record Confirmed(EngineRecommendation.LaunchHandoff Handoff, bool Copied, LaunchState Launch) : ConfirmationState;
    }

    private abstract record LaunchState
    {
        internal sealed record CopyOnly : LaunchState;
        internal sealed record Checking : LaunchState;
        internal sealed record Bound(MainWindow.EngineTarget Target, EngineAccountProbe Probe,
            Dictionary<string, EngineAccountBinding> Bindings) : LaunchState;
        internal sealed record Result(string MessageKey) : LaunchState;
    }

    private readonly MainWindow _window;
    private readonly TextBlock _status = Line("");
    private readonly StackPanel _result = new() { Spacing = 8 };
    private readonly DispatcherTimer _clock = new();
    private Action? _refresh;
    private EngineRecommendation.Discovered? _current;
    private string? _manualPath;
    private readonly Button _automatic = MainWindow.SettingsAction("EngineAutomatic");
    private CancellationTokenSource? _preview;
    private int _visit;
    private int _loadGeneration;

    internal EngineRecommendationView(MainWindow window)
    {
        _window = window;
        Spacing = 8;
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
            _refresh = null;
            _current = null;
            _result.Children.Clear();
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
        var workspace = _window.SelectedWorkspaceTitle;
        _preview?.Cancel();
        using var preview = new CancellationTokenSource();
        _preview = preview;
        try
        {
            var discovered = await Task.Run(() =>
                EngineRecommendationRunner.ResolveAsync(explicitPath, workspace, preview.Token));
            if (!Current()) return;
            if (discovered is null || (discovered.Path is null && workspace != _window.SelectedWorkspaceTitle))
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

        static LaunchState.Result Refused(EngineLaunchRefusal refusal) => new(refusal.Kind switch
        {
            EngineLaunchRefusalKind.NotInstalled => "EngineLaunchMissing",
            EngineLaunchRefusalKind.Unauthenticated => "EngineLaunchSignedOut",
            EngineLaunchRefusalKind.AccountIdentityMismatch => "EngineLaunchChanged",
            _ => "EngineLaunchUnverified",
        });

        async Task CheckOrLaunchAsync(EngineRecommendation.LaunchHandoff handoff, LaunchState.Bound? bound = null)
        {
            var visit = _visit;
            var pending = new ConfirmationState.Confirmed(handoff, false, new LaunchState.Checking());
            confirmationState = pending;
            RenderConfirmation(EngineAccountProbe.Now());
            bool Current() => IsLoaded && visit == _visit && ReferenceEquals(_current?.Report, report)
                && ReferenceEquals(confirmationState, pending);
            void Finish(LaunchState result)
            {
                if (!Current()) return;
                confirmationState = pending with { Launch = result };
                RenderConfirmation(EngineAccountProbe.Now());
            }
            if (!Current()) return;
            var target = _window.CaptureEngineTarget();
            if (target is null || (bound is not null && target != bound.Target))
            {
                Finish(new LaunchState.Result("EngineLaunchTargetChanged"));
                return;
            }
            if (bound is null)
            {
                var probe = new EngineAccountProbe();
                var binding = await Task.Run<LaunchState>(() =>
                    EngineAccountGate.Bind(report, handoff, probe.Probe, EngineAccountProbe.Now, out var accounts)
                        is { } refusal ? Refused(refusal) : new LaunchState.Bound(target, probe, accounts));
                Finish(binding);
                return;
            }
            var decision = await Task.Run(() => EngineAccountGate.VerifyBeforeLaunch(
                report, handoff, bound.Bindings, bound.Probe.Probe, EngineAccountProbe.Now));
            if (!Current()) return;
            if (decision is EngineLaunchDecision.Refused denied) { Finish(Refused(denied.Refusal)); return; }
            var ready = (EngineLaunchDecision.Ready)decision;
            if (EngineAccountGate.ValidateDispatch(report, handoff, ready, EngineAccountProbe.Now()) is { } late)
            {
                Finish(Refused(late));
                return;
            }
            // Match macOS. Check every seat, but opening a split starts only the director.
            Finish(new LaunchState.Result(_window.OpenEngineSplit(target, ready.Seats[0])
                ? "EngineLaunchStarted" : "EngineLaunchTargetChanged"));
        }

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
                            ? new ConfirmationState.Confirmed(verified, false, new LaunchState.CopyOnly())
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
                    if (candidate.Outcome == "review")
                    {
                        body.Children.Add(Line(Localizer.Get("EngineLaunchConsent")));
                        var check = MainWindow.SettingsAction("EngineLaunchCheck");
                        check.Click += async (_, _) =>
                        {
                            if (confirmationState is ConfirmationState.Reviewing
                                && report.ConfirmSelection(EngineAccountProbe.Now()) is { } verified)
                                await CheckOrLaunchAsync(verified);
                        };
                        buttons.Children.Add(check);
                    }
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
                            confirmationState = confirmed with { Copied = true };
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
                    switch (confirmed.Launch)
                    {
                        case LaunchState.Checking:
                            copy.IsEnabled = false;
                            body.Children.Add(Line(Localizer.Get("EngineLaunchChecking")));
                            break;
                        case LaunchState.Bound bound:
                            body.Children.Add(Line(bound.Target.Directory));
                            var launch = MainWindow.SettingsAction("EngineLaunchDirector");
                            launch.Click += async (_, _) =>
                            {
                                if (ReferenceEquals(confirmationState, confirmed))
                                    await CheckOrLaunchAsync(confirmed.Handoff, bound);
                            };
                            buttons.Children.Add(launch);
                            break;
                        case LaunchState.Result result:
                            body.Children.Add(Line(Localizer.Get(result.MessageKey)));
                            if (result.MessageKey == "EngineLaunchStarted")
                                title.Text = Localizer.Get("EngineLaunchDirectorTitle");
                            break;
                    }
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
