using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace Programa;

internal sealed class RunInspector
{
    internal Expander View { get; } = new();
    private readonly Func<string?> _scope;
    private readonly StackPanel _report = new() { Spacing = 6 };
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromSeconds(30) };
    private readonly TextBlock _age = Label("");
    private readonly Button _paste = new() { Content = Text("Paste") };
    private static string Text(string key) => Localizer.Get("Inspector" + key);
    private static TextBlock Label(string text) => new() { Text = text, TextWrapping = TextWrapping.Wrap };
    private static string SelectionPath => Path.Combine(BuildIdentity.DataDirectory, $"run-selection{BuildIdentity.DevSuffix}.txt");

    internal RunInspector(Func<string?> scope)
    {
        _scope = scope;
        View.Header = Text("Title");
        View.HorizontalAlignment = HorizontalAlignment.Stretch;
        View.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        var body = new StackPanel { Spacing = 8 };
        body.Children.Add(Label(Text("Intro")));
        body.Children.Add(_paste);
        body.Children.Add(_report);
        View.Content = new ScrollViewer { Content = body, MaxHeight = 280, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
        _paste.Click += async (_, _) => await PasteAsync();
        View.Unloaded += (_, _) => _timer.Stop();
        View.Loaded += (_, _) => { if (View.IsExpanded) { UpdateAge(); _timer.Start(); } };
        View.Expanding += (_, _) => { UpdateAge(); _timer.Start(); };
        View.Collapsed += (_, _) => _timer.Stop();
        _timer.Tick += (_, _) => UpdateAge();
    }

    private (RunSnapshot Run, string Scope)? _current;

    private void Clear()
    {
        _current = null;
        _report.Children.Clear();
    }

    internal void CheckScope()
    {
        if (_current is { } current && _scope() != current.Scope) Clear();
    }

    private void UpdateAge()
    {
        CheckScope();
        if (_current is not { } current) return;
        var now = DateTimeOffset.UtcNow;
        var age = now - current.Run.Updated;
        var minutes = age.TotalMinutes < 0 ? Text("Missing") : ((long)age.TotalMinutes).ToString();
        _age.Text = (current.Run.IsStale(now) ? Text("Stale") + "\n" : "") + Text("Age") + ": " + minutes;
    }

    private async Task PasteAsync()
    {
        Clear();
        var focus = _paste.FocusState;
        _paste.IsEnabled = false;
        try
        {
            string? scope = _scope();
            var clipboard = Clipboard.GetContent();
            if (scope != null && clipboard.Contains(StandardDataFormats.Text))
            {
                var run = RunSnapshot.Parse(await clipboard.GetTextAsync(), scope);
                if (run != null && _scope() == scope && View.IsLoaded)
                {
                    _current = (run, scope);
                    _report.Children.Add(Label(run.Updated.ToLocalTime().ToString("g")));
                    var confirm = new Button { Content = Label(Text("Confirm")) };
                    AutomationProperties.SetName(confirm, Text("Confirm"));
                    confirm.Click += (_, _) =>
                    {
                        CheckScope();
                        if (!ReferenceEquals(_current?.Run, run) || !confirm.IsLoaded) return;
                        var focus = confirm.FocusState;
                        _report.Children.Clear();
                        Show(run, focus);
                    };
                    _report.Children.Add(confirm);
                    return;
                }
            }
        }
        catch (Exception e) when (e is System.Runtime.InteropServices.COMException or InvalidOperationException or UnauthorizedAccessException) { }
        finally
        {
            _paste.IsEnabled = true;
            // Disabling the focused button sent focus on to the next section; give it back.
            if (focus != FocusState.Unfocused) _paste.Focus(focus);
        }
        _report.Children.Add(Label(Text("Invalid")));
    }

    private static string Status(RunAttempt row) => Text(char.ToUpperInvariant(row.Status[0]) + row.Status[1..]);

    private static string[] Values(RunAttempt row)
    {
        string evidence = Text(row.Evidence switch { "pass" => "Pass", "fail" => "Fail", "cannot_tell" => "CannotTell", _ => "Missing" });
        return [row.Model ?? Text("Missing"), evidence, row.Retry.ToString(), .. row.Metrics.Select(n => n?.ToString() ?? Text("Missing"))];
    }

    /// <summary>Shows the confirmed report. <paramref name="focus"/> is how the removed Confirm button was focused;
    /// the attempt picker takes focus the same way so it does not fall out of the inspector.</summary>
    private void Show(RunSnapshot run, FocusState focus)
    {
        var rows = run.Attempts;
        _report.Children.Add(_age);
        UpdateAge();
        var verified = rows.LastOrDefault(row => row.Evidence == "pass");
        _report.Children.Add(Label(Text("Verified") + ": " + (verified == null ? Text("Missing") : "#" + verified.Order)));
        _report.Children.Add(Label(Text("Latest") + " · " + Status(rows[^1])));
        if (run.Truncated > 0) _report.Children.Add(Label(Text("Earlier") + ": " + run.Truncated));
        var picker = new ComboBox { Header = Text("Attempt"), HorizontalAlignment = HorizontalAlignment.Stretch };
        AutomationProperties.SetName(picker, Text("Attempt"));
        foreach (var row in rows) picker.Items.Add($"#{row.Order} · {row.Harness}");
        int index = -1;
        try
        {
            if (File.Exists(SelectionPath) && new FileInfo(SelectionPath).Length <= 80)
            {
                string saved = File.ReadAllText(SelectionPath);
                index = Array.FindIndex(rows, row => saved == $"{run.SelectionKey}:{row.Order}");
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        picker.SelectedIndex = index < 0 ? rows.Length - 1 : index;
        _report.Children.Add(picker);
        if (focus != FocusState.Unfocused)
        {
            void TakeFocus(object sender, RoutedEventArgs args)
            {
                picker.Loaded -= TakeFocus;
                picker.Focus(focus);
            }
            picker.Loaded += TakeFocus;
        }
        var details = new StackPanel { Spacing = 4 };
        _report.Children.Add(details);
        void RenderSelection()
        {
            int i = picker.SelectedIndex;
            if (i < 0) return;
            var item = rows[i];
            details.Children.Clear();
            if (i != rows.Length - 1) details.Children.Add(Label(Status(item)));
            if (i > 0) details.Children.Add(Label($"{Text("Compare")} · #{rows[i - 1].Order} → #{item.Order}"));
            var previous = i > 0 ? Values(rows[i - 1]) : null;
            var values = Values(item);
            string[] keys = ["Model", "Evidence", "Retries", "Duration", "Input", "Output", "Read", "Write", "Reasoning", "Total"];
            for (int k = 0; k < keys.Length; k++)
                details.Children.Add(Label(Text(keys[k]) + ": " + (previous == null ? "" : previous[k] + " → ") + values[k]));
            details.Children.Add(Label(Text("Reported")));
            var copy = new Button { Content = Text("Copy") };
            copy.Click += (_, _) =>
            {
                CheckScope();
                if (!ReferenceEquals(_current?.Run, run) || picker.SelectedIndex != i) return;
                try
                {
                    var data = new DataPackage();
                    data.SetText(run.Diagnostics(i, DateTimeOffset.UtcNow));
                    Clipboard.SetContent(data);
                    copy.Content = Text("Copied");
                }
                catch (Exception e) when (e is System.Runtime.InteropServices.COMException or InvalidOperationException or UnauthorizedAccessException)
                {
                    copy.Content = Text("CopyFailed");
                }
            };
            details.Children.Add(copy);
        }
        picker.SelectionChanged += (_, _) =>
        {
            CheckScope();
            if (!ReferenceEquals(_current?.Run, run)) return;
            int selected = picker.SelectedIndex;
            if (selected < 0) return;
            RenderSelection();
            try
            {
                Directory.CreateDirectory(BuildIdentity.DataDirectory);
                File.WriteAllText(SelectionPath, $"{run.SelectionKey}:{rows[selected].Order}");
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        };
        RenderSelection();
    }
}
