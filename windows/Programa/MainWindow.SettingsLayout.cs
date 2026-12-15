using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Programa;

/// <summary>The Settings window's layout, as macOS's: the category sidebar in its three groups with a search box
/// above it, each category's page under its title and summary, and Keyboard Shortcuts grouped with a filter.</summary>
public sealed partial class MainWindow
{
    internal static Button SettingsAction(string key)
    {
        var label = Localizer.Get(key);
        var button = new Button { MinHeight = 44, Content = new TextBlock { Text = label, TextWrapping = TextWrapping.Wrap } };
        AutomationProperties.SetName(button, label);
        return button;
    }

    private static TextBlock SubHeading(string titleKey)
    {
        var heading = new TextBlock
        {
            Text = Localizer.Get(titleKey), TextWrapping = TextWrapping.Wrap,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, FontSize = 16, Margin = new Thickness(0, 8, 0, -4),
        };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        return heading;
    }

    /// <summary>Keyboard Shortcuts: a filter box, then each group's header and its recorder rows. The filter matches
    /// an action's name or its shortcut, as macOS's "Filter by action or shortcut".</summary>
    private (StackPanel Page, List<FrameworkElement> Rows, TextBox Filter) ShortcutsPage(Dictionary<string, Button> editors, Dictionary<string, FrameworkElement> rowIds)
    {
        var filter = new TextBox { PlaceholderText = Localizer.Get("ShortcutFilter") };
        AutomationProperties.SetName(filter, Localizer.Get("ShortcutFilter"));
        var noMatches = new TextBlock { Text = Localizer.Get("ShortcutNoMatches"), TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
        AutomationProperties.SetLiveSetting(noMatches, AutomationLiveSetting.Polite);
        var page = new StackPanel { Spacing = 8 };
        page.Children.Add(new TextBlock { Text = Localizer.Get("ShortcutRecordHint"), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 });
        page.Children.Add(filter);
        page.Children.Add(noMatches);
        var groups = new List<(TextBlock Header, List<FrameworkElement> Rows)>();
        foreach (var group in Enum.GetValues<ShortcutGroup>())
        {
            var rows = new List<FrameworkElement>();
            foreach (var (action, binding) in _shortcuts.Values.Where(pair => SettingsCatalog.GroupOf(pair.Key) == group))
            {
                var row = ShortcutRecorder(action, binding, editors);
                rowIds[SettingsCatalog.ShortcutRow(action)] = row;
                rows.Add(row);
            }
            if (rows.Count == 0) continue;
            var header = SubHeading(SettingsCatalog.TitleKey(group));
            page.Children.Add(header);
            foreach (var row in rows) page.Children.Add(row);
            groups.Add((header, rows));
        }
        filter.TextChanged += (_, _) =>
        {
            var any = false;
            foreach (var (header, rows) in groups)
            {
                var shown = 0;
                foreach (var row in rows)
                {
                    var match = SettingsCatalog.Matches(filter.Text, string.Join(' ', Words(row)));
                    row.Visibility = match ? Visibility.Visible : Visibility.Collapsed;
                    if (match) shown++;
                }
                header.Visibility = shown > 0 ? Visibility.Visible : Visibility.Collapsed;
                any |= shown > 0;
            }
            noMatches.Visibility = any ? Visibility.Collapsed : Visibility.Visible;
        };
        return (page, groups.SelectMany(group => group.Rows).ToList(), filter);
    }

    /// <summary>The sidebar and the page beside it, opened at <paramref name="first"/>. Typing in the search box
    /// lists every row that matches, category by category; picking one opens its category and scrolls to it. Returns
    /// the layout and that jump, which settings.open's row targets use too.</summary>
    private (Grid Layout, Action<SettingsCategory, FrameworkElement> Reveal) SettingsLayout(
        Dictionary<SettingsCategory, UIElement[]> pages, List<FrameworkElement> shortcutRows, TextBox shortcutFilter, SettingsCategory first)
    {
        var bar = new ListView { SelectionMode = ListViewSelectionMode.Single };
        var page = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
        var items = new Dictionary<SettingsCategory, ListViewItem>();
        var index = new List<(SettingsCategory Category, FrameworkElement Row)>();
        foreach (var (groupKey, categories) in SettingsCatalog.Groups)
        {
            // A group's name, as the macOS sidebar's section headers: shown, never selected.
            bar.Items.Add(new ListViewItem
            {
                Content = new TextBlock { Text = Localizer.Get(groupKey), TextWrapping = TextWrapping.Wrap, FontSize = 12, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold },
                IsEnabled = false, IsTabStop = false, MinHeight = 28, Padding = new Thickness(12, 8, 12, 0),
            });
            foreach (var category in categories)
            {
                var title = Localizer.Get(SettingsCatalog.TitleKey(category));
                var panel = new StackPanel { Spacing = 16, Padding = new Thickness(4, 4, 16, 16) };
                var heading = new TextBlock { Text = title, TextWrapping = TextWrapping.Wrap, FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
                AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level1);
                panel.Children.Add(new StackPanel
                {
                    Spacing = 4,
                    Children =
                    {
                        heading,
                        new TextBlock { Text = Localizer.Get(SettingsCatalog.SummaryKey(category)), TextWrapping = TextWrapping.Wrap },
                    },
                });
                foreach (var control in pages[category])
                {
                    panel.Children.Add(control);
                    if (category != SettingsCategory.Shortcuts && control is FrameworkElement row) index.Add((category, row));
                }
                if (category == SettingsCategory.Shortcuts) index.AddRange(shortcutRows.Select(row => (category, row)));
                var item = new ListViewItem
                {
                    Content = new TextBlock { Text = title, TextWrapping = TextWrapping.Wrap },
                    Tag = new ScrollViewer { Content = panel, HorizontalContentAlignment = HorizontalAlignment.Stretch },
                };
                AutomationProperties.SetName(item, title);
                AutomationProperties.SetHelpText(item, Localizer.Get(SettingsCatalog.SummaryKey(category)));
                items[category] = item;
                bar.Items.Add(item);
            }
        }

        var search = new TextBox { PlaceholderText = Localizer.Get("SettingsSearch") };
        AutomationProperties.SetName(search, Localizer.Get("SettingsSearch"));
        var results = new ListView { SelectionMode = ListViewSelectionMode.None, IsItemClickEnabled = true };
        var noResults = new TextBlock { Text = Localizer.Get("SettingsNoResults"), TextWrapping = TextWrapping.Wrap, Margin = new Thickness(4, 8, 0, 0) };
        AutomationProperties.SetLiveSetting(noResults, AutomationLiveSetting.Polite);

        void Reveal(SettingsCategory category, FrameworkElement row)
        {
            if (category == SettingsCategory.Shortcuts && shortcutFilter.Text.Length > 0) shortcutFilter.Text = string.Empty;
            bar.SelectedItem = items[category];
            page.Content = items[category].Tag;
            // After the page is laid out, or there is nothing to scroll to yet.
            DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
            {
                if (!row.IsLoaded) return;
                row.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = 0.1, AnimationDesired = false });
                var target = row as Control ?? FocusManager.FindFirstFocusableElement(row) as Control;
                target?.Focus(FocusState.Programmatic);
            });
        }

        bar.SelectionChanged += (_, _) =>
        {
            if (bar.SelectedItem is ListViewItem { Tag: UIElement shown } && string.IsNullOrWhiteSpace(search.Text)) page.Content = shown;
        };
        search.TextChanged += (_, _) =>
        {
            var query = search.Text.Trim();
            if (query.Length == 0)
            {
                page.Content = (bar.SelectedItem as ListViewItem)?.Tag;
                return;
            }
            results.Items.Clear();
            foreach (var (category, row) in index)
            {
                // A row that is hidden now (the password, outside Password mode) is not a result.
                if (category != SettingsCategory.Shortcuts && row.Visibility != Visibility.Visible) continue;
                var words = Words(row).ToList();
                if (words.Count == 0 || !SettingsCatalog.Matches(query, string.Join(' ', words) + ' ' + Localizer.Get(SettingsCatalog.TitleKey(category)),
                    AutomationProperties.GetAutomationId(row))) continue;
                var result = new StackPanel
                {
                    Padding = new Thickness(0, 4, 0, 4), Tag = (category, row),
                    Children =
                    {
                        new TextBlock { Text = words[0], TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold },
                        new TextBlock { Text = Localizer.Get(SettingsCatalog.TitleKey(category)), TextWrapping = TextWrapping.Wrap, FontSize = 12 },
                    },
                };
                AutomationProperties.SetName(result, $"{words[0]}, {Localizer.Get(SettingsCatalog.TitleKey(category))}");
                results.Items.Add(result);
            }
            page.Content = results.Items.Count == 0 ? noResults : results;
        };
        results.ItemClick += (_, args) =>
        {
            if (args.ClickedItem is not FrameworkElement { Tag: ValueTuple<SettingsCategory, FrameworkElement> target }) return;
            search.Text = string.Empty;
            Reveal(target.Item1, target.Item2);
        };

        bar.SelectedItem = items[first];
        page.Content = items[first].Tag;
        Grid.SetRow(bar, 1);
        var left = new Grid
        {
            RowSpacing = 8, RowDefinitions = { new() { Height = GridLength.Auto }, new() },
            Children = { search, bar },
        };
        var layout = new Grid
        {
            ColumnSpacing = 20,
            ColumnDefinitions = { new() { Width = new GridLength(190) }, new() },
            RowDefinitions = { new() { Height = new GridLength(0) }, new() },
        };
        Grid.SetRow(left, 1);
        Grid.SetRow(page, 1);
        Grid.SetColumn(page, 1);
        layout.Children.Add(left);
        layout.Children.Add(page);
        // Keep the same controls and selection when navigation moves above the page.
        layout.SizeChanged += (_, args) =>
        {
            var compact = args.NewSize.Width < 600;
            layout.ColumnSpacing = compact ? 0 : 20;
            layout.RowSpacing = compact ? 12 : 0;
            layout.ColumnDefinitions[0].Width = new GridLength(compact ? 0 : 190);
            layout.RowDefinitions[0].Height = new GridLength(compact ? 152 : 0);
            Grid.SetColumn(left, compact ? 1 : 0);
            Grid.SetRow(left, compact ? 0 : 1);
        };
        return (layout, Reveal);
    }

    /// <summary>The words a Settings row shows: its headers, labels, choices and button text, for search and the
    /// shortcut filter.</summary>
    private static IEnumerable<string> Words(object? element)
    {
        IEnumerable<object?> parts = element switch
        {
            string text => new object?[] { text },
            TextBlock block => new object?[] { block.Text },
            ToggleSwitch toggle => new[] { toggle.Header },
            // An editable box's list is every font or theme there is: only its header and value count.
            ComboBox { IsEditable: true } box => new[] { box.Header, box.Tag },
            ComboBox box => new[] { box.Header, box.Description }.Concat(box.ItemsSource as IEnumerable<string> ?? Enumerable.Empty<string>()),
            TextBox box => new[] { box.Header, box.Description },
            NumberBox box => new[] { box.Header },
            PasswordBox box => new[] { box.Header },
            Panel panel => panel.Children,
            Border border => new object?[] { border.Child },
            ContentControl control => new[] { control.Content },
            _ => Enumerable.Empty<object?>(),
        };
        foreach (var part in parts)
        {
            if (part is string text)
            {
                if (!string.IsNullOrWhiteSpace(text)) yield return text;
            }
            else if (part is not null)
                foreach (var word in Words(part)) yield return word;
        }
    }
}
