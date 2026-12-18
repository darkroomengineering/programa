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
    private readonly Dictionary<string, (Button Button, StackPanel Details)> _findings = [];
    private ReviewHistorySelection _selection = new ReviewHistorySelection.None();
    private int _request;
    private int _detailRequest;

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
        {
            var choice = ActionButton(Label(family), () => _ = Select(family));
            AutomationProperties.SetAutomationId(choice, "ReviewHistoryAuthor" + family);
            choices.Children.Add(choice);
        }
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
        _selection = new ReviewHistorySelection.None();
        _findings.Clear();
        _content.Children.Clear();
    }

    private void ShowOnly(string key)
    {
        Clear();
        _content.Children.Add(Text(Label(key)));
    }

    private async Task Select(string family)
    {
        Clear();
        var request = _request;
        if (!authorized())
        {
            _content.Children.Add(Text(Label("Unavailable")));
            return;
        }
        _content.Children.Add(Text(Label("Loading")));
        ReviewHistory? summary = null;
        var reader = new ReviewHistoryReader(root, baseBranch, family.ToLowerInvariant());
        try
        {
            summary = await Task.Run(reader.Summary);
        }
        catch (Exception)
        {
            // An unreadable history reads as unavailable below.
        }
        if (request != _request) return;
        if (summary == null || !authorized())
        {
            ShowOnly("Unavailable");
            return;
        }
        _content.Children.Clear();
        _content.Children.Add(Text($"{Label("Loaded")} · {Label(family)} · {summary.Revision[..10]} · {summary.GeneratedAt:g}"));
        _content.Children.Add(Text(Label("Older")));
        if (summary.Findings.Length == 0) _content.Children.Add(Text(Label("None")));
        foreach (var item in summary.Findings)
        {
            var button = ActionButton(ReviewHistorySelection.Label(item, false, Localizer.Get), () => _ = Inspect(reader, summary, item));
            AutomationProperties.SetAutomationId(button, "ReviewHistoryFinding" + item.Id[..8]);
            _content.Children.Add(button);
            if (item.Blocking || item.Status == "fix-claimed") _content.Children.Add(Text(Label("Verify")));
            var details = new StackPanel { Spacing = 8 };
            _content.Children.Add(details);
            _findings[item.Id] = (button, details);
        }
        if (summary.Truncated > 0) _content.Children.Add(Text(Label("More")));
    }

    /// <summary>Reads one finding's details below its button. The list stays as it is, so the button keeps focus.</summary>
    private async Task Inspect(ReviewHistoryReader reader, ReviewHistory summary, ReviewHistory.Finding item)
    {
        if (!authorized())
        {
            ShowOnly("Stale");
            return;
        }
        if (!_findings.TryGetValue(item.Id, out var shown)) return;
        foreach (var (id, (button, details)) in _findings)
        {
            details.Children.Clear();
            AutomationProperties.SetItemStatus(button, "");
            if (id != item.Id) AutomationProperties.SetName(button, ReviewHistorySelection.Label(summary.Findings.First(f => f.Id == id), false, Localizer.Get));
        }
        var request = ++_detailRequest;
        _selection = new ReviewHistorySelection.Loading(item.Id, request);
        shown.Details.Children.Add(Text(Label("Loading")));
        AutomationProperties.SetItemStatus(shown.Button, Label("Loading"));
        ReviewHistory.Detail? detail = null;
        string? snippet = null;
        try
        {
            detail = await Task.Run(() => reader.Details(summary, item));
            if (detail?.History.LastOrDefault(e => e.Kind == "observed") is { } location)
                snippet = await Task.Run(() => reader.Source(location, detail));
        }
        catch (Exception)
        {
            detail = null;
        }
        if (ReviewHistorySelection.Settle(_selection, item.Id, request, detail, snippet) is not { } next) return;
        if (!authorized())
        {
            ShowOnly("Stale");
            return;
        }
        _selection = next;
        shown.Details.Children.Clear();
        var stale = next is ReviewHistorySelection.Stale;
        AutomationProperties.SetName(shown.Button, ReviewHistorySelection.Label(item, stale, Localizer.Get));
        AutomationProperties.SetItemStatus(shown.Button, stale ? Label("Stale") : "");
        if (next is ReviewHistorySelection.Loaded loaded) RenderHistory(loaded.Detail, loaded.Snippet, shown.Details);
        else shown.Details.Children.Add(Text(Label("Stale")));
    }

    private static void RenderHistory(ReviewHistory.Detail detail, string? snippet, StackPanel target)
    {
        var latest = detail.History.LastOrDefault(e => e.Kind == "observed");
        foreach (var item in detail.History.Reverse())
        {
            var action = item.Kind == "observed" ? Label("Observed") :
                Localizer.Get(ReviewHistory.StatusKey(item.Kind == "verdict" ? item.Verdict! : item.Kind)!);
            var actor = Label(char.ToUpperInvariant(item.Family[0]) + item.Family[1..]);
            target.Children.Add(Text($"{action} · {actor} · {item.Revision[..10]} · {item.At:g}"));
            if (item.Revision != detail.Revision || item.DiffDigest != detail.DiffDigest)
                target.Children.Add(Text(Label("Historical")));
            if (item.Reason != null) target.Children.Add(Text(item.Reason));
            if (item.SupersededBy != null) target.Children.Add(Text("→ #" + item.SupersededBy[..8]));
            if (item.Refs.Length > 0)
                target.Children.Add(Text(Label("Evidence") + "\n" + string.Join("\n", item.Refs)));
            if (item.Path == null) continue;
            target.Children.Add(Text($"{item.Path}:{item.Line}"));
            if (!ReferenceEquals(latest, item) || snippet == null)
                target.Children.Add(Text(Label("Inaccessible")));
            else
            {
                target.Children.Add(Text(Label("Source")));
                var code = Text(snippet);
                code.FontFamily = new FontFamily("Cascadia Mono, Consolas");
                target.Children.Add(code);
            }
        }
        if (detail.Truncated > 0) target.Children.Add(Text(Label("More")));
    }
}
