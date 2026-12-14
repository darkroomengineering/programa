using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;

namespace Programa;

/// Kept separate from Provider Usage, which can start provider processes when opened.
internal sealed class EngineRecommendationView : StackPanel
{
    private readonly TextBlock _status = Line("");
    private readonly StackPanel _result = new() { Spacing = 8 };
    private readonly DispatcherTimer _clock = new();
    private Action? _refresh;
    private int _visit;

    internal EngineRecommendationView(Window window)
    {
        Spacing = 8;
        var open = new Button { Content = Localizer.Get("EngineOpen"), MinHeight = 44 };
        var refresh = new Button { Content = Localizer.Get("EngineRefresh"), MinHeight = 44 };
        open.Click += async (_, _) => await PickAsync(open, refresh, window);
        refresh.Click += async (_, _) => await DiscoverAsync(open, refresh);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actions.Children.Add(open);
        actions.Children.Add(refresh);
        AutomationProperties.SetLiveSetting(_status, AutomationLiveSetting.Polite);
        _status.Visibility = Visibility.Collapsed;
        Children.Add(Line(Localizer.Get("EngineIntro")));
        Children.Add(actions);
        Children.Add(_status);
        Children.Add(_result);
        Loaded += (_, _) =>
        {
            window.Activated += Activated;
            window.Closed += Closed;
            _clock.Tick += Tick;
            if (_refresh is not null) _refresh();
            else _ = DiscoverAsync(open, refresh);
        };
        Unloaded += (_, _) => Stop();

        void Tick(object? sender, object args) => _refresh?.Invoke();
        void Activated(object sender, WindowActivatedEventArgs args)
        {
            if (args.WindowActivationState != WindowActivationState.Deactivated) _refresh?.Invoke();
        }
        void Closed(object sender, WindowEventArgs args)
        {
            _refresh = null;
            Stop();
        }
        void Stop()
        {
            _visit++;
            _clock.Stop();
            _clock.Tick -= Tick;
            window.Activated -= Activated;
            window.Closed -= Closed;
            if (!open.IsEnabled && _refresh is null) _status.Visibility = Visibility.Collapsed;
            open.IsEnabled = true;
            refresh.IsEnabled = true;
        }
    }

    private async Task DiscoverAsync(Button open, Button refresh)
    {
        var visit = _visit;
        bool Current() => IsLoaded && _visit == visit;
        open.IsEnabled = false;
        refresh.IsEnabled = false;
        try
        {
            var discovered = await Task.Run(() => EngineRecommendation.DiscoverLatest());
            if (!Current()) return;
            if (discovered is null) { Clear("EngineNoSaved"); return; }
            _result.Children.Clear();
            Render(discovered.Report);
        }
        finally
        {
            if (Current())
            {
                open.IsEnabled = true;
                refresh.IsEnabled = true;
            }
        }
    }

    private async Task PickAsync(Button open, Button refresh, Window window)
    {
        var visit = _visit;
        bool Current() => IsLoaded && _visit == visit;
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
            if (Current())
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
        _result.Children.Clear();
        _status.Visibility = Visibility.Visible;
        _status.Text = Localizer.Get(message);
    }

    private void Render(EngineRecommendation report)
    {
        _clock.Stop();
        _result.Children.Clear();
        _status.Visibility = Visibility.Visible;
        _status.Text = Localizer.Get("EngineUnverified");
        var warning = Line("");
        var summary = Line("");
        var saved = EngineRecommendation.FormatTime(report.AsOf);
        var stages = new List<Action<long, bool>>();
        AutomationProperties.SetLiveSetting(warning, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(summary, AutomationLiveSetting.Polite);
        _result.Children.Add(warning);
        _result.Children.Add(summary);
        _result.Children.Add(Line(string.Format(Localizer.Get("EngineSaved"), report.Project, saved)));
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
                        : string.Format(Localizer.Get("EngineSaved"), reading, saved);
                }
            });
        }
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
