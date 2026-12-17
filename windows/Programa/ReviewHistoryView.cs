using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Programa;

internal sealed class ReviewHistoryView(string root, string? baseBranch, Func<bool> authorized)
{
    private readonly StackPanel _content = new() { Spacing = 8 };
    private readonly Microsoft.UI.Dispatching.DispatcherQueue _dispatcher =
        Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
    private int _request;

    private static string Label(string key) => Localizer.Get("ReviewHistory" + key);

    private static TextBlock Text(string value) => new()
    {
        Text = value,
        TextWrapping = TextWrapping.Wrap,
    };

    private static Button ActionButton(string label, Action action)
    {
        var button = new Button { Content = Text(label) };
        AutomationProperties.SetName(button, label);
        button.Click += (_, _) => action();
        return button;
    }

    internal Expander Build()
    {
        var stack = new StackPanel { Spacing = 8 };
        stack.Children.Add(Text(Label("Intro")));
        var choices = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        foreach (var family in new[] { "Claude", "Codex", "Gemini" })
            choices.Children.Add(ActionButton(Label(family), () => _ = Select(family)));
        stack.Children.Add(choices);
        stack.Children.Add(_content);
        var expander = new Expander
        {
            Header = Label("Title"), Content = stack, Margin = new Thickness(12, 8, 12, 8),
            HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        expander.Collapsed += (_, _) => Clear();
        expander.Loaded += (_, _) =>
        {
            MainWindow.GlobalAccess.Shared.PrivacyChanged += CheckPrivacy;
            CheckPrivacy();
        };
        expander.Unloaded += (_, _) =>
        {
            MainWindow.GlobalAccess.Shared.PrivacyChanged -= CheckPrivacy;
            Clear();
        };
        return expander;
    }

    private void CheckPrivacy()
    {
        if (!_dispatcher.HasThreadAccess)
        {
            _dispatcher.TryEnqueue(CheckPrivacy);
            return;
        }
        if (!authorized()) Clear();
    }

    private void Clear()
    {
        _request++;
        _content.Children.Clear();
    }

    private async Task Select(string family, ReviewHistory? previous = null, ReviewHistory.Finding? selected = null)
    {
        Clear();
        var request = _request;
        if (!authorized())
        {
            _content.Children.Add(Text(Label("Unavailable")));
            return;
        }
        _content.Children.Add(Text(Label("Loading")));
        try
        {
            var reader = new ReviewHistoryReader(root, baseBranch, family.ToLowerInvariant());
            var summary = previous ?? await Task.Run(reader.Summary);
            if (request != _request) return;
            if (summary == null || !authorized()) throw new InvalidDataException();
            ReviewHistory.Detail? detail = null;
            string? snippet = null;
            if (selected != null)
            {
                detail = await Task.Run(() => reader.Details(summary, selected));
                if (request != _request) return;
                if (detail == null || !authorized()) throw new InvalidDataException();
                if (detail.History.LastOrDefault(e => e.Kind == "observed") is { } location)
                    snippet = await Task.Run(() => reader.Source(location, detail));
            }
            if (request != _request) return;
            if (!authorized()) throw new InvalidDataException();
            _content.Children.Clear();
            _content.Children.Add(Text($"{Label("Loaded")} · {Label(family)} · {summary.Revision[..10]} · {summary.GeneratedAt:g}"));
            _content.Children.Add(Text(Label("Older")));
            if (summary.Findings.Length == 0) _content.Children.Add(Text(Label("None")));
            foreach (var item in summary.Findings)
            {
                var parts = new List<string> { Localizer.Get(ReviewHistory.StatusKey(item.Status)!), "#" + item.Id[..8], $"{Label("Line")} {item.Line}" };
                if (item.Blocking) parts.Insert(0, Label("Blocker"));
                if (item.Regression) parts.Add(Label("Regression"));
                if (item.Moves > 0) parts.Add(Label("Moved"));
                _content.Children.Add(ActionButton(string.Join(" · ", parts), () => _ = Select(family, summary, item)));
                if (item.Blocking || item.Status == "fix-claimed") _content.Children.Add(Text(Label("Verify")));
                if (detail?.Id == item.Id) RenderHistory(detail, snippet);
            }
            if (summary.Truncated > 0) _content.Children.Add(Text(Label("More")));
        }
        catch (Exception)
        {
            if (request != _request) return;
            _content.Children.Clear();
            _content.Children.Add(Text(Label(selected == null ? "Unavailable" : "Stale")));
        }
    }

    private void RenderHistory(ReviewHistory.Detail detail, string? snippet)
    {
        var latest = detail.History.LastOrDefault(e => e.Kind == "observed");
        foreach (var item in detail.History.Reverse())
        {
            var action = item.Kind == "observed" ? Label("Observed") :
                Localizer.Get(ReviewHistory.StatusKey(item.Kind == "verdict" ? item.Verdict! : item.Kind)!);
            var actor = Label(char.ToUpperInvariant(item.Family[0]) + item.Family[1..]);
            _content.Children.Add(Text($"{action} · {actor} · {item.Revision[..10]} · {item.At:g}"));
            if (item.Revision != detail.Revision || item.DiffDigest != detail.DiffDigest)
                _content.Children.Add(Text(Label("Historical")));
            if (item.Reason != null) _content.Children.Add(Text(item.Reason));
            if (item.SupersededBy != null) _content.Children.Add(Text("→ #" + item.SupersededBy[..8]));
            if (item.Refs.Length > 0)
                _content.Children.Add(Text(Label("Evidence") + "\n" + string.Join("\n", item.Refs)));
            if (item.Path == null) continue;
            _content.Children.Add(Text($"{item.Path}:{item.Line}"));
            if (!ReferenceEquals(latest, item) || snippet == null)
                _content.Children.Add(Text(Label("Inaccessible")));
            else
            {
                _content.Children.Add(Text(Label("Source")));
                var code = Text(snippet);
                code.FontFamily = new FontFamily("Cascadia Mono, Consolas");
                _content.Children.Add(code);
            }
        }
        if (detail.Truncated > 0) _content.Children.Add(Text(Label("More")));
    }
}
