using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Color = Windows.UI.Color;

namespace Programa;

/// <summary>The Global chat screen, as macOS's GlobalChatScreen: a header with the chat's name and
/// emoji, the provider picker and Import History; the conversation, with a welcome and suggestions
/// when it is empty; a follow-up waiting for confirmation; what the agents did while you were away;
/// the agents' open questions and approvals; and the composer. It refreshes every 4 seconds while it
/// is shown, every second while a turn runs.</summary>
internal sealed class GlobalChatView : Grid
{
    private const string LastVisibleFile = "last-visible.txt";
    private const int AwaySummaryLimit = 6;
    private const int HandoffLimit = 2_000;

    private readonly GlobalChatController _controller;
    private readonly Action<Guid> _openWorkspace;
    private readonly Action _importHistory;
    private readonly Action<GlobalChatProvider> _signIn;
    private readonly Func<ContentDialog, Task<ContentDialogResult?>> _showDialog;
    private readonly Func<bool> _isFocused;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _timer;

    private GlobalChatSnapshot? _snapshot;
    private GlobalChatIssue? _loadIssue;
    private GlobalChatIssue? _issue;
    private bool _visible;
    private Guid? _attachedWorkspace;
    private readonly List<GlobalChatMessage> _earlier = [];
    private bool _earlierExhausted;
    /// <summary>Back after an hour away (Returning), then the events to catch up on (CatchUp).</summary>
    private long? _catchUpThrough;
    private bool _returning;
    private static double _lastVisibleAt = double.NaN;
    private static DateTimeOffset _lastVisibleSaved;
    private string? _renderKey;
    private Guid? _lastBottom;
    private StackPanel? _chips;
    private readonly Action _changed;

    private readonly Border _avatar;
    private readonly TextBlock _name = new() { FontWeight = FontWeights.SemiBold, FontSize = 15 };
    private readonly TextBlock _status = new() { FontSize = 12, Opacity = 0.7 };
    private readonly DropDownButton _provider = new() { CornerRadius = new CornerRadius(12) };
    private readonly Button _import = new() { Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0) };
    private readonly Button _clear = new() { Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0) };
    /// <summary>What Needs You, pinned above the transcript.</summary>
    private readonly Border _needsYou = new() { MaxWidth = 720, Margin = new Thickness(16, 8, 16, 0), CornerRadius = new CornerRadius(16), Visibility = Visibility.Collapsed };
    private bool _needsYouExpanded;
    private string? _needsYouKey;
    private Guid? _clearedThrough;
    /// <summary>Each open prompt's card in the transcript, so What Needs You can bring it into view.</summary>
    private readonly Dictionary<Guid, FrameworkElement> _promptCards = [];
    private readonly StackPanel _transcript = new() { Spacing = 18, MaxWidth = 720, Padding = new Thickness(16) };
    private readonly ScrollViewer _scroll = new() { HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
    private readonly TextBox _draft = new()
    {
        AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 140, BorderThickness = new Thickness(0),
        Background = new SolidColorBrush(Colors.Transparent), Padding = new Thickness(16, 10, 8, 10), VerticalAlignment = VerticalAlignment.Center,
    };
    private readonly Button _send = new() { Width = 34, Height = 34, CornerRadius = new CornerRadius(17), Padding = new Thickness(0), Margin = new Thickness(4) };
    private readonly Grid _body = new();
    private readonly StackPanel _failure = new() { Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };

    internal GlobalChatView(GlobalChatController controller, Action<Guid> openWorkspace, Action importHistory, Action<GlobalChatProvider> signIn,
        Func<ContentDialog, Task<ContentDialogResult?>> showDialog, Func<bool> isFocused)
    {
        _controller = controller;
        _openWorkspace = openWorkspace;
        _importHistory = importHistory;
        _signIn = signIn;
        _showDialog = showDialog;
        _isFocused = isFocused;
        AutomationProperties.SetAutomationId(this, "GlobalChat");

        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        _avatar = Avatar(GlobalChatIdentity.DefaultEmoji, 34, false);
        AutomationProperties.SetName(_provider, Localizer.Get("GlobalProvider"));
        ToolTipService.SetToolTip(_import, Localizer.Get("GlobalImport"));
        AutomationProperties.SetName(_import, Localizer.Get("GlobalImport"));
        _import.Content = new FontIcon { Glyph = "", FontSize = 14 };
        _import.Click += (_, _) => _importHistory();
        ToolTipService.SetToolTip(_clear, Localizer.Get("GlobalClear"));
        AutomationProperties.SetName(_clear, Localizer.Get("GlobalClear"));
        _clear.Content = new FontIcon { Glyph = "\uE75C", FontSize = 14 };
        _clear.Click += (_, _) => _ = ClearAsync();
        var titles = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Children = { _name, _status } };
        var header = new Grid { Padding = new Thickness(16, 10, 16, 10), ColumnSpacing = 10 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(_avatar);
        header.Children.Add(titles);
        header.Children.Add(_provider);
        header.Children.Add(_import);
        header.Children.Add(_clear);
        SetColumn(titles, 1);
        SetColumn(_provider, 2);
        SetColumn(_import, 3);
        SetColumn(_clear, 4);
        var headerBorder = new Border { Child = header, BorderThickness = new Thickness(0, 0, 0, 1), BorderBrush = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] };
        Children.Add(headerBorder);
        _needsYou.Background = (Brush)Application.Current.Resources["SubtleFillColorSecondaryBrush"];
        Children.Add(_needsYou);
        SetRow(_needsYou, 1);

        _scroll.Content = _transcript;
        _transcript.HorizontalAlignment = HorizontalAlignment.Stretch;
        _body.Children.Add(_scroll);
        _body.Children.Add(_failure);
        Children.Add(_body);
        SetRow(_body, 2);

        AutomationProperties.SetAutomationId(_draft, "GlobalChatComposer");
        _draft.PreviewKeyDown += OnComposerKey;
        _draft.TextChanged += (_, _) => UpdateSendButton();
        _send.Content = new FontIcon { Glyph = "", FontSize = 14, Foreground = new SolidColorBrush(Colors.White) };
        AutomationProperties.SetName(_send, Localizer.Get("GlobalSend"));
        ToolTipService.SetToolTip(_send, Localizer.Get("GlobalSend"));
        _send.Click += (_, _) =>
        {
            // While a turn runs, the button stops it.
            if (_snapshot?.RunningTurn is { } turn) Mutate(new GlobalChatRequest.Stop(turn));
            else Submit(_draft.Text, fromDraft: true);
        };
        var field = new Grid();
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        field.Children.Add(_draft);
        field.Children.Add(_send);
        SetColumn(_send, 1);
        _send.VerticalAlignment = VerticalAlignment.Bottom;
        var composer = new Border
        {
            Child = field, CornerRadius = new CornerRadius(22), BorderThickness = new Thickness(1), MaxWidth = 720,
            BorderBrush = (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"],
            Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
            Margin = new Thickness(16, 4, 16, 12),
        };
        Children.Add(composer);
        SetRow(composer, 3);

        _timer = DispatcherQueue.CreateTimer();
        _timer.Tick += (_, _) => Refresh(recordFocus: _isFocused());
        _changed = () => { if (_visible) Refresh(recordFocus: false); };
        _controller.Changed += _changed;
        // The suggestions sit in a row when they fit, else in a column, as macOS's ViewThatFits.
        _transcript.SizeChanged += (_, args) => { if (_chips is not null) _chips.Orientation = ChipOrientation(args.NewSize.Width); };
        Render();
    }

    /// <summary>Shown or hidden by its window's sidebar; it only polls while shown.</summary>
    internal void SetVisible(bool visible)
    {
        if (visible == _visible) return;
        _visible = visible;
        if (!visible) { _timer.Stop(); return; }
        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var last = LastVisibleAt();
        _returning = last > 0 && now - last >= 3600;
        _catchUpThrough = null;
        Refresh(recordFocus: _isFocused());
        _timer.Start();
    }

    /// <summary>Its window closed: it stops polling and following the chat.</summary>
    internal void Detach()
    {
        _visible = false;
        _timer.Stop();
        _controller.Changed -= _changed;
    }

    private static Orientation ChipOrientation(double width) => width is > 0 and < 600 ? Orientation.Vertical : Orientation.Horizontal;

    internal void FocusComposer() => _draft.Focus(FocusState.Programmatic);

    private void Refresh(bool recordFocus)
    {
        var response = _controller.Handle(new GlobalChatRequest.Snapshot());
        Accept(response);
        if (recordFocus && response is GlobalChatResponse.Snapshot { Value: var snapshot })
        {
            SaveLastVisible();
            if (_returning)
            {
                _returning = false;
                if (snapshot.Events.Count > 0 && snapshot.Events.Max(item => item.Id) is var latest && latest > snapshot.SeenThrough) _catchUpThrough = latest;
            }
        }
        _timer.Interval = TimeSpan.FromSeconds(_snapshot?.Busy == true ? 1 : 4);
        Render();
    }

    /// <summary>Runs a request; true when it answered with a snapshot.</summary>
    private bool Mutate(GlobalChatRequest request)
    {
        _issue = null;
        var response = _controller.Handle(request);
        Accept(response);
        Render();
        return response is GlobalChatResponse.Snapshot;
    }

    private void Accept(GlobalChatResponse response)
    {
        switch (response)
        {
            case GlobalChatResponse.Snapshot { Value: var snapshot }:
                // Messages that scrolled out of the snapshot stay shown above it once earlier pages are loaded.
                if (_earlier.Count > 0 && _snapshot is { } previous && snapshot.Messages.Count > 0
                    && previous.Messages.ToList().FindIndex(item => item.Id == snapshot.Messages[0].Id) is > 0 and var boundary)
                {
                    var known = _earlier.Select(item => item.Id).ToHashSet();
                    _earlier.AddRange(previous.Messages.Take(boundary).Where(item => !known.Contains(item.Id)));
                }
                // A Clear hides everything loaded so far.
                if (snapshot.ClearedThrough != _clearedThrough)
                {
                    _clearedThrough = snapshot.ClearedThrough;
                    _earlier.Clear();
                    _earlierExhausted = false;
                }
                _snapshot = snapshot;
                _loadIssue = null;
                break;
            case GlobalChatResponse.Failure { Issue: var issue }:
                if (_snapshot is not null) _issue = issue;
                else _loadIssue = issue;
                break;
        }
    }

    // Rendering

    private void Render()
    {
        if (_snapshot is not { } snapshot)
        {
            _scroll.Visibility = Visibility.Collapsed;
            _failure.Visibility = Visibility.Visible;
            _failure.Children.Clear();
            if (_loadIssue is { } issue)
            {
                _failure.Children.Add(new TextBlock { Text = IssueLabel(issue), TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center });
                var retry = new Button { Content = Localizer.Get("GlobalRetry"), HorizontalAlignment = HorizontalAlignment.Center };
                retry.Click += (_, _) => Refresh(recordFocus: false);
                _failure.Children.Add(retry);
            }
            else _failure.Children.Add(new ProgressRing { IsActive = true });
            return;
        }
        _scroll.Visibility = Visibility.Visible;
        _failure.Visibility = Visibility.Collapsed;
        var identity = snapshot.Identity;
        ((TextBlock)_avatar.Child).Text = identity.Emoji;
        _avatar.BorderBrush = new SolidColorBrush(Tint(Colors.Red, snapshot.Busy ? 0.75 : 0.3));
        _name.Text = identity.Name;
        _status.Text = snapshot.Busy ? Localizer.Get("GlobalStatusThinking")
            : string.Format(Localizer.Get(snapshot.Workspaces.Count == 1 ? "GlobalStatusWatchingOne" : "GlobalStatusWatching"), snapshot.Workspaces.Count);
        RenderProviderMenu(snapshot);
        _import.Visibility = _controller.CanImport ? Visibility.Visible : Visibility.Collapsed;
        _import.IsEnabled = !snapshot.Busy;
        _clear.Visibility = snapshot.Messages.Count > 0 || _earlier.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        RenderNeedsYou(snapshot);
        _draft.PlaceholderText = snapshot.Persona switch
        {
            GlobalChatPersona.Kawaii => Localizer.Get("GlobalPersonaKawaiiMessage"),
            GlobalChatPersona.Overseer => Localizer.Get("GlobalPersonaOverseerMessage"),
            _ => string.Format(Localizer.Get("GlobalPersonaNeutralMessage"), identity.Name),
        };
        AutomationProperties.SetName(_draft, string.Format(Localizer.Get("GlobalMessageNamed"), identity.Name));
        UpdateSendButton();

        var key = RenderKey(snapshot);
        if (key == _renderKey) return;
        _renderKey = key;
        BuildTranscript(snapshot);
        var lastMessage = snapshot.Messages.LastOrDefault();
        var lastAsk = snapshot.Cards.LastOrDefault(card => (card.Ask is not null || card.Ship is not null) && (lastMessage is null || card.Date >= lastMessage.Date));
        var bottom = snapshot.PendingTask?.Id ?? snapshot.PendingAction?.Id ?? lastAsk?.Id ?? lastMessage?.Id;
        if (bottom != _lastBottom || _catchUpThrough is not null)
        {
            _lastBottom = bottom;
            _scroll.UpdateLayout();
            _scroll.ChangeView(null, _scroll.ScrollableHeight, null, disableAnimation: true);
        }
    }

    /// <summary>What the transcript shows, so a poll that changed nothing does not rebuild it.</summary>
    private string RenderKey(GlobalChatSnapshot snapshot) => string.Join('|',
        string.Join(',', _earlier.Select(item => item.Id)), _earlierExhausted,
        string.Join(',', snapshot.Messages.Select(item => item.Id)), snapshot.HasEarlier,
        string.Join(',', snapshot.Workspaces.Select(item => item.Id + item.Title)),
        string.Join(',', snapshot.Workspaces.SelectMany(item => item.Surfaces).Select(item => item.Prompt?.Id)),
        string.Join(',', snapshot.Events.Select(item => item.Id)), snapshot.SeenThrough, _catchUpThrough,
        string.Join(',', snapshot.Cards.Select(card => $"{card.Id}:{card.State.Status}")), string.Join(',', snapshot.Shipping),
        string.Join(',', snapshot.UsageLimits.Select(item => $"{item.Id}:{item.UsageLimit?.ResumeAt}")),
        snapshot.Busy, snapshot.PendingAction?.Id, snapshot.PendingTask?.Id, _issue ?? snapshot.Issue, snapshot.Identity, snapshot.Persona, snapshot.Provider);

    private void RenderProviderMenu(GlobalChatSnapshot snapshot)
    {
        _provider.Content = new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 6,
            Children = { new FontIcon { Glyph = "", FontSize = 12 }, new TextBlock { Text = snapshot.Provider.Title(), FontSize = 12 } },
        };
        AutomationProperties.SetItemStatus(_provider, snapshot.Provider.Title());
        _provider.IsEnabled = !snapshot.Busy;
        var menu = new MenuFlyout();
        foreach (var provider in new[] { GlobalChatProvider.Codex, GlobalChatProvider.Claude })
        {
            var item = new ToggleMenuFlyoutItem { Text = provider.Title(), IsChecked = provider == snapshot.Provider, IsEnabled = provider != snapshot.Provider };
            item.Click += (_, _) => _ = HandoffAsync(provider);
            menu.Items.Add(item);
        }
        _provider.Flyout = menu;
    }

    /// <summary>What Needs You, as macOS: one item is a single row straight to it; several collapse to one line of
    /// counts that opens the list. Rebuilt only when what it shows changes.</summary>
    private void RenderNeedsYou(GlobalChatSnapshot snapshot)
    {
        var groups = GlobalChatNeedsYou.Groups(snapshot.Workspaces);
        var items = groups.SelectMany(group => group.Items).ToList();
        if (items.Count < 2) _needsYouExpanded = false;
        var key = string.Join('|', items.Select(item => $"{item.Id}:{item.Kind}:{item.Title}:{item.Detail}:{item.PromptId}")) + _needsYouExpanded;
        if (key == _needsYouKey) return;
        _needsYouKey = key;
        if (items.Count == 0)
        {
            _needsYou.Visibility = Visibility.Collapsed;
            _needsYou.Child = null;
            return;
        }
        var panel = new StackPanel { Padding = new Thickness(14, 2, 14, 2) };
        if (items.Count == 1) panel.Children.Add(NeedsYouRow(items[0]));
        else
        {
            var counts = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            foreach (var (kind, kindItems) in groups)
            {
                if (counts.Children.Count > 0) counts.Children.Add(new TextBlock { Text = "·", Opacity = 0.5 });
                counts.Children.Add(new FontIcon { Glyph = NeedsYouGlyph(kind), FontSize = 13, Foreground = new SolidColorBrush(NeedsYouTint(kind)) });
                counts.Children.Add(new TextBlock { Text = NeedsYouCount(kind, kindItems.Count), FontWeight = FontWeights.Medium });
            }
            var line = new Grid { MinHeight = 32 };
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            counts.VerticalAlignment = VerticalAlignment.Center;
            line.Children.Add(counts);
            var chevron = new FontIcon { Glyph = _needsYouExpanded ? "\uE70E" : "\uE70D", FontSize = 11, Opacity = 0.7, VerticalAlignment = VerticalAlignment.Center };
            SetColumn(chevron, 1);
            line.Children.Add(chevron);
            var toggle = new Button
            {
                Content = line, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch,
                Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0), Padding = new Thickness(0),
            };
            AutomationProperties.SetName(toggle, Localizer.Get("GlobalNeedsYouTitle"));
            AutomationProperties.SetItemStatus(toggle, string.Join(", ", groups.Select(group => NeedsYouCount(group.Kind, group.Items.Count))));
            AutomationProperties.SetHelpText(toggle, Localizer.Get(_needsYouExpanded ? "GlobalNeedsYouCollapse" : "GlobalNeedsYouExpand"));
            toggle.Click += (_, _) =>
            {
                _needsYouExpanded = !_needsYouExpanded;
                if (_snapshot is { } current) RenderNeedsYou(current);
            };
            panel.Children.Add(toggle);
            if (_needsYouExpanded)
            {
                var list = new StackPanel { Spacing = 2, Padding = new Thickness(0, 0, 0, 8) };
                foreach (var (kind, kindItems) in groups)
                {
                    var heading = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Margin = new Thickness(0, 6, 0, 0) };
                    heading.Children.Add(new FontIcon { Glyph = NeedsYouGlyph(kind), FontSize = 11, Foreground = new SolidColorBrush(NeedsYouTint(kind)) });
                    heading.Children.Add(new TextBlock { Text = Localizer.Get(kind == GlobalChatNeedsYou.Kind.Waiting ? "GlobalNeedsYouWaiting" : "GlobalNeedsYouReady"), FontSize = 12, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(NeedsYouTint(kind)) });
                    AutomationProperties.SetHeadingLevel(heading, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level2);
                    list.Children.Add(heading);
                    foreach (var item in kindItems) list.Children.Add(NeedsYouRow(item));
                }
                panel.Children.Add(new Border { Height = 1, Background = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] });
                panel.Children.Add(new ScrollViewer { Content = list, MaxHeight = 260 });
            }
        }
        _needsYou.Child = panel;
        _needsYou.Visibility = Visibility.Visible;
    }

    /// <summary>A waiting terminal brings its prompt card into view (or opens its workspace when the card is not
    /// shown); a ready pull request opens its workspace.</summary>
    private Button NeedsYouRow(GlobalChatNeedsYou.Item item)
    {
        var row = new Grid { ColumnSpacing = 8, MinHeight = 28 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.Children.Add(new FontIcon { Glyph = NeedsYouGlyph(item.Kind), FontSize = 13, Foreground = new SolidColorBrush(NeedsYouTint(item.Kind)), VerticalAlignment = VerticalAlignment.Center });
        var titles = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        titles.Children.Add(new TextBlock { Text = item.Title, TextTrimming = TextTrimming.CharacterEllipsis });
        if (item.Detail is { } detail) titles.Children.Add(new TextBlock { Text = detail, Foreground = Secondary, TextTrimming = TextTrimming.CharacterEllipsis });
        SetColumn(titles, 1);
        row.Children.Add(titles);
        FrameworkElement trailing = item.Kind == GlobalChatNeedsYou.Kind.Waiting
            ? new TextBlock { Text = Localizer.Get("GlobalNeedsYouReply"), FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(NeedsYouTint(item.Kind)) }
            : new FontIcon { Glyph = "\uE76C", FontSize = 11, Opacity = 0.5 };
        trailing.VerticalAlignment = VerticalAlignment.Center;
        SetColumn(trailing, 2);
        row.Children.Add(trailing);
        var button = new Button
        {
            Content = row, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0), Padding = new Thickness(0),
        };
        AutomationProperties.SetName(button, item.Detail is { } named ? $"{item.Title}, {named}" : item.Title);
        button.Click += (_, _) =>
        {
            _needsYouExpanded = false;
            if (item.PromptId is { } prompt && _promptCards.TryGetValue(prompt, out var card)) card.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = true });
            else _openWorkspace(item.WorkspaceId);
            if (_snapshot is { } current) RenderNeedsYou(current);
        };
        return button;
    }

    private static string NeedsYouCount(GlobalChatNeedsYou.Kind kind, int count) =>
        string.Format(Localizer.Get(kind == GlobalChatNeedsYou.Kind.Waiting ? "GlobalNeedsYouWaitingCount" : "GlobalNeedsYouReadyCount"), count);

    private static string NeedsYouGlyph(GlobalChatNeedsYou.Kind kind) => kind == GlobalChatNeedsYou.Kind.Waiting ? "\uE8BD" : "\uE73E";

    private static Color NeedsYouTint(GlobalChatNeedsYou.Kind kind) => kind == GlobalChatNeedsYou.Kind.Waiting ? Colors.Orange : Colors.SeaGreen;

    private void BuildTranscript(GlobalChatSnapshot snapshot)
    {
        _transcript.Children.Clear();
        _chips = null;
        var shown = snapshot.Messages.Select(item => item.Id).ToHashSet();
        var messages = _earlier.Where(item => !shown.Contains(item.Id)).Concat(snapshot.Messages).ToList();
        if (messages.Count == 0) _transcript.Children.Add(Welcome(snapshot));
        if (!_earlierExhausted && (snapshot.HasEarlier || _earlier.Count > 0) && messages.Count > 0)
        {
            var first = messages[0].Id;
            var load = new Button { Content = Localizer.Get("GlobalLoadEarlier"), HorizontalAlignment = HorizontalAlignment.Center, CornerRadius = new CornerRadius(12) };
            load.Click += (_, _) => LoadEarlier(first);
            _transcript.Children.Add(load);
        }
        // Agents' ask cards sit among the messages in the order they came, so a settled one scrolls up with its conversation.
        var asks = new Queue<GlobalChatCard>(snapshot.Cards.Where(card => card.Ask is not null || card.Ship is not null).OrderBy(card => card.Date));
        FrameworkElement Shown(GlobalChatCard card) => card.Ship is { } ship ? ShipCard(card, ship, snapshot.Shipping.Contains(card.Id)) : AskCard(card);
        foreach (var message in messages)
        {
            while (asks.TryPeek(out var card) && card.Date < message.Date) _transcript.Children.Add(Shown(asks.Dequeue()));
            _transcript.Children.Add(MessageRow(message, snapshot));
        }
        while (asks.TryDequeue(out var card)) _transcript.Children.Add(Shown(card));
        foreach (var limited in snapshot.UsageLimits)
            if (limited.UsageLimit is { } limit) _transcript.Children.Add(UsageLimitCard(limited, limit));
        if (snapshot.PendingAction is { } action) _transcript.Children.Add(PendingAction(action));
        if (snapshot.PendingTask is { } task) _transcript.Children.Add(PendingTask(task));
        if (CatchUp(snapshot) is { } catchUp) _transcript.Children.Add(catchUp);
        _promptCards.Clear();
        foreach (var workspace in snapshot.Workspaces)
            foreach (var surface in workspace.Surfaces)
                if (surface.Prompt is { } prompt) _transcript.Children.Add(_promptCards[prompt.Id] = PromptCard(prompt, workspace, surface));
        if (snapshot.Busy)
        {
            var thinking = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { Avatar(snapshot.Identity.Emoji, 26, true) } };
            thinking.Children.Add(new TextBlock { Text = string.Format(Localizer.Get("GlobalThinkingNamed"), snapshot.Identity.Name), Opacity = 0.7, VerticalAlignment = VerticalAlignment.Center });
            AutomationProperties.SetName(thinking, Localizer.Get("GlobalWorking"));
            _transcript.Children.Add(thinking);
        }
        if ((_issue ?? snapshot.Issue) is { } issue)
        {
            var warning = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            warning.Children.Add(new FontIcon { Glyph = "", FontSize = 14, Foreground = new SolidColorBrush(Colors.Orange) });
            warning.Children.Add(new TextBlock { Text = IssueLabel(issue), Foreground = new SolidColorBrush(Colors.Orange), TextWrapping = TextWrapping.Wrap });
            _transcript.Children.Add(warning);
            if (issue == GlobalChatIssue.SignInRequired)
            {
                var signIn = new Button { Content = Localizer.Get("GlobalSignIn"), Style = AccentStyle };
                var provider = snapshot.Provider;
                signIn.Click += (_, _) => _signIn(provider);
                _transcript.Children.Add(signIn);
            }
        }
    }

    private FrameworkElement Welcome(GlobalChatSnapshot snapshot)
    {
        var identity = snapshot.Identity;
        var (title, subtitle) = snapshot.Persona switch
        {
            GlobalChatPersona.Kawaii => ("GlobalPersonaKawaiiEmpty", "GlobalPersonaKawaiiSubtitle"),
            GlobalChatPersona.Overseer => ("GlobalPersonaOverseerEmpty", "GlobalPersonaOverseerSubtitle"),
            _ => ("GlobalPersonaNeutralEmpty", "GlobalPersonaNeutralSubtitle"),
        };
        var panel = new StackPanel { Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center, Padding = new Thickness(0, 48, 0, 48) };
        var avatar = Avatar(identity.Emoji, 88, snapshot.Busy);
        avatar.HorizontalAlignment = HorizontalAlignment.Center;
        avatar.Margin = new Thickness(0, 0, 0, 6);
        panel.Children.Add(avatar);
        panel.Children.Add(new TextBlock { Text = string.Format(Localizer.Get(title), identity.Name), FontSize = 22, FontWeight = FontWeights.SemiBold, TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(new TextBlock { Text = Localizer.Get(subtitle), Opacity = 0.7, TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap });
        var chips = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 8, 0, 0) };
        foreach (var suggestion in new[] { "GlobalSuggestionAttention", "GlobalSuggestionSummary", "GlobalSuggestionStuck" }.Select(Localizer.Get))
        {
            var chip = new Button { Content = suggestion, CornerRadius = new CornerRadius(14), IsEnabled = !snapshot.Busy };
            chip.Click += (_, _) => Submit(suggestion, fromDraft: false);
            chips.Children.Add(chip);
        }
        chips.Orientation = ChipOrientation(_transcript.ActualWidth);
        _chips = chips;
        panel.Children.Add(chips);
        return panel;
    }

    private FrameworkElement MessageRow(GlobalChatMessage message, GlobalChatSnapshot snapshot)
    {
        var text = new TextBlock { Text = message.Text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        switch (message.Role)
        {
            case GlobalChatRole.User:
                var bubble = new Border
                {
                    Child = text, Padding = new Thickness(14, 9, 14, 9), CornerRadius = new CornerRadius(18),
                    Background = new SolidColorBrush(Tint(Accent, 0.16)), HorizontalAlignment = HorizontalAlignment.Right,
                };
                var user = new StackPanel { Spacing = 6, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(48, 0, 0, 0), Children = { bubble } };
                if (MessageWorkspace(message, snapshot) is { } userLink) { userLink.HorizontalAlignment = HorizontalAlignment.Right; user.Children.Add(userLink); }
                return user;
            case GlobalChatRole.Activity:
                var activity = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Margin = new Thickness(36, 0, 0, 0), Opacity = 0.7 };
                activity.Children.Add(new FontIcon { Glyph = "", FontSize = 14, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 2, 0, 0) });
                activity.Children.Add(text);
                return activity;
            default:
                var row = new Grid { ColumnSpacing = 10, Margin = new Thickness(0, 0, 24, 0) };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                var avatar = Avatar(snapshot.Identity.Emoji, 26, false);
                avatar.VerticalAlignment = VerticalAlignment.Top;
                row.Children.Add(avatar);
                var caption = new TextBlock { FontSize = 12 };
                caption.Inlines.Add(new Run { Text = snapshot.Identity.Name, FontWeight = FontWeights.SemiBold });
                if (message.Provider is { } provider) caption.Inlines.Add(new Run { Text = $" · {provider.Title()}", Foreground = Secondary });
                var column = new StackPanel { Spacing = 4, Children = { caption, text } };
                if (MessageWorkspace(message, snapshot) is { } link) column.Children.Add(link);
                row.Children.Add(column);
                SetColumn(column, 1);
                return row;
        }
    }

    private FrameworkElement? MessageWorkspace(GlobalChatMessage message, GlobalChatSnapshot snapshot) =>
        message.WorkspaceId is { } id && snapshot.Workspaces.FirstOrDefault(item => item.Id == id) is { } workspace
            ? WorkspaceLink(workspace.Title, id, message.SurfaceId)
            : null;

    private FrameworkElement WorkspaceLink(string title, Guid workspaceId, Guid? surfaceId)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2 };
        var open = new HyperlinkButton { Padding = new Thickness(2), FontSize = 12 };
        open.Content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Children = { new FontIcon { Glyph = "", FontSize = 12 }, new TextBlock { Text = title } } };
        open.Click += (_, _) => _openWorkspace(workspaceId);
        row.Children.Add(open);
        if (surfaceId is { } surface)
        {
            var preview = new HyperlinkButton { Padding = new Thickness(2), Content = new FontIcon { Glyph = "", FontSize = 12 } };
            ToolTipService.SetToolTip(preview, Localizer.Get("GlobalPreview"));
            AutomationProperties.SetName(preview, Localizer.Get("GlobalPreview"));
            preview.Click += (_, _) => _ = PreviewAsync(workspaceId, surface);
            row.Children.Add(preview);
        }
        return row;
    }

    private FrameworkElement PendingAction(GlobalChatAction action)
    {
        var send = new Button { Content = Localizer.Get("GlobalSendToTerminal"), Style = AccentStyle };
        send.Click += (_, _) => Mutate(new GlobalChatRequest.Deliver(action.Id));
        var cancel = new Button { Content = Localizer.Get("GlobalCancel") };
        cancel.Click += (_, _) => Mutate(new GlobalChatRequest.Dismiss(action.Id));
        return Card(Localizer.Get("GlobalReviewAction"), "", Accent,
            WorkspaceLink(action.WorkspaceTitle, action.WorkspaceId, action.SurfaceId),
            new TextBlock { Text = action.SurfaceTitle, FontSize = 12, Opacity = 0.7 },
            Code(action.Text),
            new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { send, cancel } });
    }

    /// <summary>A decision an agent asked through `programa ask`: who asked, where, the question and its options. The
    /// picked option is typed into that agent's terminal as its reply. A settled card says what became of it.</summary>
    private FrameworkElement AskCard(GlobalChatCard card)
    {
        var ask = card.Ask!;
        var agent = ask.Provider?.Title() ?? Localizer.Get("GlobalAskAgent");
        var content = new List<UIElement>
        {
            WorkspaceLink(ask.WorkspaceTitle, ask.WorkspaceId, ask.SurfaceId),
            new TextBlock { Text = ask.SurfaceTitle, FontSize = 12, Opacity = 0.7 },
            Code(ask.Question),
        };
        if (card.State.IsPending)
        {
            var buttons = new StackPanel { Spacing = 6 };
            for (var index = 0; index < ask.Options.Count; index++)
            {
                var option = index;
                var button = new Button
                {
                    Content = new TextBlock { Text = ask.Options[index], TextWrapping = TextWrapping.Wrap },
                    HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left,
                };
                button.Click += (_, _) => Mutate(new GlobalChatRequest.Choose(card.Id, option));
                buttons.Children.Add(button);
            }
            var dismiss = new Button { Content = Localizer.Get("GlobalCardDismiss") };
            dismiss.Click += (_, _) => Mutate(new GlobalChatRequest.Dismiss(card.Id));
            buttons.Children.Add(dismiss);
            content.Add(buttons);
        }
        else content.Add(new TextBlock { Text = GlobalChatAsks.Outcome(card.State), Foreground = Secondary, TextWrapping = TextWrapping.Wrap });
        var title = string.Format(Localizer.Get("GlobalAskQuestion"), agent, ask.WorkspaceTitle);
        return Card(title, "\uE897", card.State.IsPending ? Colors.Orange : Colors.Gray, [.. content]);
    }

    /// <summary>A pull request whose checks passed, as macOS's Ship card: Ship asks GitHub again and, if it is still
    /// open at that commit with every check passed, tells its agent to merge it; Hold leaves it.</summary>
    private FrameworkElement ShipCard(GlobalChatCard card, GlobalChatShip ship, bool shipping)
    {
        var content = new List<UIElement>
        {
            new TextBlock { Text = string.Format(Localizer.Get("GlobalShipAsk"), ship.Label, ship.Number, ship.WorkspaceTitle), TextWrapping = TextWrapping.Wrap },
            WorkspaceLink(ship.WorkspaceTitle, ship.WorkspaceId, ship.SurfaceId),
        };
        if (card.State.IsPending)
        {
            var go = new Button { Content = Localizer.Get(shipping ? "GlobalShipChecking" : "GlobalShipShip"), Style = AccentStyle, IsEnabled = !shipping };
            AutomationProperties.SetName(go, string.Format(Localizer.Get("GlobalShipShipNamed"), ship.Label, ship.Number));
            go.Click += (_, _) => Mutate(new GlobalChatRequest.Deliver(card.Id));
            var hold = new Button { Content = Localizer.Get("GlobalShipHold"), IsEnabled = !shipping };
            AutomationProperties.SetName(hold, string.Format(Localizer.Get("GlobalShipHoldNamed"), ship.Label, ship.Number));
            hold.Click += (_, _) => Mutate(new GlobalChatRequest.Dismiss(card.Id));
            content.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { go, hold } });
        }
        else content.Add(new TextBlock { Text = GlobalChatShips.Outcome(card.State), Foreground = Secondary, TextWrapping = TextWrapping.Wrap });
        return Card(Localizer.Get("GlobalShipTitle"), "\uE8FB", card.State.IsPending ? Colors.SeaGreen : Colors.Gray, [.. content]);
    }

    /// <summary>An agent stopped at its usage limit: offer to resume it a minute after the reset, or, once scheduled, to
    /// cancel. Without a known reset time only Dismiss is offered. The notice is the agent's own words, shown as text.</summary>
    private FrameworkElement UsageLimitCard(GlobalChatAction action, GlobalChatUsageLimit limit)
    {
        var sentence = limit.ResumeAt is { } resumeAt
            ? string.Format(Localizer.Get("GlobalLimitScheduled"), action.SurfaceTitle, action.WorkspaceTitle, LimitTime(resumeAt))
            : limit.ResetsAt is { } resetsAt
                ? string.Format(Localizer.Get("GlobalLimitHit"), limit.Provider.Title(), action.SurfaceTitle, action.WorkspaceTitle, LimitTime(resetsAt))
                : string.Format(Localizer.Get("GlobalLimitHitUnknown"), limit.Provider.Title(), action.SurfaceTitle, action.WorkspaceTitle);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        if (limit.ResumeAt is null && limit.ResetsAt is { } reset)
        {
            var at = reset.AddSeconds(60) > DateTimeOffset.UtcNow ? reset.AddSeconds(60) : DateTimeOffset.UtcNow;
            var resume = new Button { Content = string.Format(Localizer.Get("GlobalLimitResume"), LimitTime(at)), Style = AccentStyle };
            resume.Click += (_, _) => Mutate(new GlobalChatRequest.Deliver(action.Id));
            buttons.Children.Add(resume);
        }
        var dismiss = new Button { Content = Localizer.Get(limit.ResumeAt is null ? "GlobalCardDismiss" : "GlobalLimitCancel") };
        dismiss.Click += (_, _) => Mutate(new GlobalChatRequest.Dismiss(action.Id));
        buttons.Children.Add(dismiss);
        return Card(Localizer.Get("GlobalLimitTitle"), "\uE916", limit.ResumeAt is null ? Colors.Orange : Accent,
            new TextBlock { Text = sentence, TextWrapping = TextWrapping.Wrap },
            new TextBlock { Text = limit.Notice, FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 12, Foreground = Secondary, TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis },
            WorkspaceLink(action.WorkspaceTitle, action.WorkspaceId, action.SurfaceId),
            buttons);
    }

    /// <summary>A reset or resume time: the time alone today, else with its date.</summary>
    private static string LimitTime(DateTimeOffset date)
    {
        var local = date.ToLocalTime();
        return local.Date == DateTimeOffset.Now.Date ? local.ToString("t", CultureInfo.CurrentCulture) : local.ToString("g", CultureInfo.CurrentCulture);
    }

    /// <summary>Ultra's proposed task, shown exactly as it will run: where, its title and the whole prompt. Nothing
    /// runs until the owner presses Start, which sends the source the card showed.</summary>
    private FrameworkElement PendingTask(GlobalChatTaskProposal task)
    {
        var checkout = task.Source is GlobalChatTaskSource.Checkout;
        var label = checkout ? string.Format(Localizer.Get("GlobalTaskStartIn"), task.RepositoryName) : Localizer.Get("GlobalTaskStart");
        var start = new Button { Content = label, Style = AccentStyle };
        AutomationProperties.SetName(start, string.Format(Localizer.Get("GlobalTaskStartNamed"), task.Title));
        start.Click += (_, _) => Mutate(new GlobalChatRequest.StartTask(task.Id, task.Source));
        var cancel = new Button { Content = Localizer.Get("GlobalCancel") };
        AutomationProperties.SetName(cancel, string.Format(Localizer.Get("GlobalTaskCancelNamed"), task.Title));
        cancel.Click += (_, _) => Mutate(new GlobalChatRequest.Dismiss(task.Id));
        var content = new List<UIElement>
        {
            new TextBlock { Text = string.Format(Localizer.Get(checkout ? "GlobalTaskAskCheckout" : "GlobalTaskAsk"), task.RepositoryName), TextWrapping = TextWrapping.Wrap },
        };
        if (task.ShownPath is { } path)
            content.Add(new TextBlock { Text = path, FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 12, Foreground = Secondary, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
        content.Add(new TextBlock { Text = task.Title, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
        content.Add(Code(task.Prompt));
        content.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { start, cancel } });
        return Card(Localizer.Get("GlobalTaskTitle"), "\uE7C4", Accent, [.. content]);
    }

    private FrameworkElement? CatchUp(GlobalChatSnapshot snapshot)
    {
        var cutoff = _catchUpThrough is { } through && through > snapshot.SeenThrough ? through : (long?)null;
        var unseen = snapshot.Events.Where(item => item.Id > snapshot.SeenThrough && item.Id <= (cutoff ?? long.MaxValue)).ToList();
        if (unseen.Count == 0) return null;
        var latest = unseen.Max(item => item.Id);
        var summary = new RichTextBlock { IsTextSelectionEnabled = true, LineHeight = 20 };
        summary.Blocks.Add(AwaySummary(unseen, snapshot));
        var seen = new Button { Content = Localizer.Get("GlobalCaughtUp") };
        seen.Click += (_, _) => { if (Mutate(new GlobalChatRequest.MarkSeen(latest))) { _catchUpThrough = null; Render(); } };
        return Card(Localizer.Get(cutoff is not null ? "GlobalCatchUp" : "GlobalActivity"), cutoff is not null ? "" : "", Colors.DodgerBlue, summary, seen);
    }

    /// <summary>One sentence per workspace, waiting and failing ones first, so a night of events
    /// reads as a paragraph.</summary>
    private Paragraph AwaySummary(List<GlobalChatEvent> events, GlobalChatSnapshot snapshot)
    {
        var tallies = new Dictionary<Guid, AwayTally>();
        foreach (var item in events.OrderBy(item => item.Id))
        {
            var tally = tallies.GetValueOrDefault(item.WorkspaceId) ?? new AwayTally();
            tally.Title = item.WorkspaceTitle;
            tally.LastId = item.Id;
            switch (item.Kind)
            {
                case GlobalChatEventKind.Completed: tally.Finished++; break;
                case GlobalChatEventKind.Failed: tally.Failed++; break;
                case GlobalChatEventKind.NeedsInput:
                    if (Resolved(item, snapshot)) tally.Answered++;
                    else tally.Waiting = true;
                    break;
            }
            tally.Working = item.Kind == GlobalChatEventKind.Working;
            tallies[item.WorkspaceId] = tally;
        }
        var ranked = AwayTally.Rank(tallies);
        var paragraph = new Paragraph();
        foreach (var (id, tally) in ranked.Take(AwaySummaryLimit))
        {
            if (paragraph.Inlines.Count > 0) paragraph.Inlines.Add(new Run { Text = " " });
            var link = new Hyperlink { UnderlineStyle = UnderlineStyle.None };
            link.Inlines.Add(new Bold { Inlines = { new Run { Text = tally.Title } } });
            var target = events.Last(item => item.WorkspaceId == id);
            link.Click += (_, _) => _openWorkspace(target.WorkspaceId);
            paragraph.Inlines.Add(link);
            paragraph.Inlines.Add(new Run { Text = string.Format(Localizer.Get("GlobalAwaySentence"), JoinClauses(tally.Clauses())) });
        }
        var hidden = ranked.Count - AwaySummaryLimit;
        if (hidden == 1) paragraph.Inlines.Add(new Run { Text = Localizer.Get("GlobalAwayMoreOne") });
        if (hidden > 1) paragraph.Inlines.Add(new Run { Text = string.Format(Localizer.Get("GlobalAwayMore"), hidden) });
        return paragraph;
    }

    /// <summary>A list in a sentence: "a, b and c" (「a、b、c」 in Japanese).</summary>
    private static string JoinClauses(IReadOnlyList<string> clauses) => clauses.Count switch
    {
        0 => "",
        1 => clauses[0],
        _ => string.Join(Localizer.Get("GlobalListSeparator"), clauses.Take(clauses.Count - 1)) + Localizer.Get("GlobalListLastSeparator") + clauses[^1],
    };

    private static bool Resolved(GlobalChatEvent item, GlobalChatSnapshot snapshot) =>
        item.Kind == GlobalChatEventKind.NeedsInput
        && snapshot.Workspaces.FirstOrDefault(workspace => workspace.Id == item.WorkspaceId)?.Surfaces.FirstOrDefault(surface => surface.Id == item.SurfaceId)?.Prompt is null;

    private FrameworkElement PromptCard(GlobalChatPrompt prompt, GlobalChatWorkspace workspace, GlobalChatSurface surface)
    {
        var agent = surface.Provider?.Title() ?? Localizer.Get("GlobalAskAgent");
        var place = workspace.Title;
        var (sentenceKey, detail, canAllow) = GlobalChatPrompts.Describe(prompt);
        var sentence = sentenceKey == "GlobalAskUse"
            ? string.Format(Localizer.Get(sentenceKey), agent, place, detail)
            : string.Format(Localizer.Get(sentenceKey), agent, place);
        if (sentenceKey == "GlobalAskUse") detail = null;
        var column = new StackPanel { Spacing = 10 };
        column.Children.Add(new TextBlock { Text = sentence, TextWrapping = TextWrapping.Wrap });
        if (detail is not null) column.Children.Add(Code(detail));
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        if (prompt.Kind == GlobalChatPromptKind.Permission)
        {
            if (canAllow)
            {
                var allow = new Button { Content = Localizer.Get("GlobalAskAllow"), Style = AccentStyle };
                allow.Click += (_, _) => Mutate(new GlobalChatRequest.Answer(prompt.Id, true));
                buttons.Children.Add(allow);
            }
            var deny = new Button { Content = Localizer.Get("GlobalAskDeny") };
            deny.Click += (_, _) => Mutate(new GlobalChatRequest.Answer(prompt.Id, false));
            buttons.Children.Add(deny);
        }
        var preview = new Button
        {
            Content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Children = { new FontIcon { Glyph = "", FontSize = 12 }, new TextBlock { Text = Localizer.Get("GlobalPreview") } } },
        };
        preview.Click += (_, _) => _ = PreviewAsync(workspace.Id, surface.Id);
        buttons.Children.Add(preview);
        var open = new HyperlinkButton { Content = Localizer.Get("GlobalAskOpen") };
        open.Click += (_, _) => _openWorkspace(workspace.Id);
        buttons.Children.Add(open);
        column.Children.Add(buttons);
        var row = new Grid { ColumnSpacing = 12 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.Children.Add(new FontIcon { Glyph = prompt.Kind == GlobalChatPromptKind.Permission ? "" : "", FontSize = 18, Foreground = new SolidColorBrush(Colors.Orange), VerticalAlignment = VerticalAlignment.Top });
        row.Children.Add(column);
        SetColumn(column, 1);
        return new Border
        {
            Child = row, Padding = new Thickness(14), CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1),
            Background = new SolidColorBrush(Tint(Colors.Orange, 0.06)), BorderBrush = new SolidColorBrush(Tint(Colors.Orange, 0.22)),
        };
    }

    // The composer

    private void OnComposerKey(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != VirtualKey.Enter) return;
        var shift = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        if (shift) return;
        args.Handled = true;
        Submit(_draft.Text, fromDraft: true);
    }

    private bool CanSend(string text) =>
        _snapshot is { Busy: false } && text.Trim().Length > 0 && Utf8Text.Bytes(text) <= GlobalChatController.MaximumPromptBytes;

    /// <summary>Send, or Stop Responding while a turn runs, as on macOS.</summary>
    private void UpdateSendButton()
    {
        var stopping = _snapshot?.RunningTurn is not null;
        var enabled = stopping || CanSend(_draft.Text);
        _send.IsEnabled = enabled;
        _send.Background = new SolidColorBrush(enabled ? Accent : Tint(Colors.Gray, 0.35));
        ((FontIcon)_send.Content).Glyph = stopping ? "\uE71A" : "\uE74A";
        var label = Localizer.Get(stopping ? "GlobalStop" : "GlobalSend");
        AutomationProperties.SetName(_send, label);
        ToolTipService.SetToolTip(_send, label);
    }

    /// <summary>A suggestion is sent as it is and never written into the draft.</summary>
    private void Submit(string input, bool fromDraft)
    {
        if (_snapshot is not { } snapshot || !CanSend(input)) return;
        var text = input.Trim();
        if (!Mutate(new GlobalChatRequest.Send(Guid.NewGuid(), text, _attachedWorkspace, snapshot.ProviderRevision))) return;
        if (fromDraft && _draft.Text.Trim() == text)
        {
            _draft.Text = "";
            _attachedWorkspace = null;
        }
        _timer.Interval = TimeSpan.FromSeconds(1);
    }

    private void LoadEarlier(Guid boundary)
    {
        if (_earlierExhausted) return;
        _issue = null;
        switch (_controller.Handle(new GlobalChatRequest.History(boundary)))
        {
            case GlobalChatResponse.Messages { Value: var messages }:
                var existing = _earlier.Select(item => item.Id).Append(boundary).ToHashSet();
                var older = messages.Where(item => !existing.Contains(item.Id)).ToList();
                if (older.Count == 0) _earlierExhausted = true;
                else _earlier.InsertRange(0, older);
                break;
            case var other:
                Accept(other);
                break;
        }
        Render();
    }

    // Dialogs

    /// <summary>Clear Conversation: hides what is shown here and on the iPhone; Ultra keeps its context and every message.</summary>
    private async Task ClearAsync()
    {
        var dialog = new ContentDialog
        {
            Title = Localizer.Get("GlobalClearTitle"),
            Content = new TextBlock { Text = Localizer.Get("GlobalClearMessage"), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = Localizer.Get("GlobalClearConfirm"), CloseButtonText = Localizer.Get("GlobalCancel"), DefaultButton = ContentDialogButton.Close,
        };
        if (await _showDialog(dialog) != ContentDialogResult.Primary) return;
        Mutate(new GlobalChatRequest.Clear(Guid.NewGuid()));
    }

    /// <summary>Switching providers starts a fresh session; the owner reviews the notes that carry over.</summary>
    private async Task HandoffAsync(GlobalChatProvider provider)
    {
        if (_snapshot is not { } snapshot) return;
        _issue = null;
        var revision = snapshot.ProviderRevision;
        var notes = string.Join("\n\n", new[] { (GlobalChatRole.User, "GlobalLastRequest"), (GlobalChatRole.Assistant, "GlobalLastReply") }
            .Select(pair => snapshot.Messages.LastOrDefault(item => item.Role == pair.Item1) is { } last ? $"{Localizer.Get(pair.Item2)}: {Prefix(last.Text, 180)}" : null)
            .OfType<string>());
        var box = new TextBox
        {
            Text = notes, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 140, MaxHeight = 280,
            PlaceholderText = Localizer.Get("GlobalHandoffPlaceholder"),
        };
        AutomationProperties.SetName(box, Localizer.Get("GlobalHandoff"));
        var count = new TextBlock { FontSize = 12, HorizontalAlignment = HorizontalAlignment.Right };
        var error = new TextBlock { Foreground = new SolidColorBrush(Colors.Orange), TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
        var info = new TextBlock { Text = string.Format(Localizer.Get("GlobalHandoffInfo"), snapshot.Identity.Name, provider.Title()), TextWrapping = TextWrapping.Wrap, Opacity = 0.7 };
        var pills = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { Pill(snapshot.Provider.Title(), Colors.Gray), new FontIcon { Glyph = "", FontSize = 12, Opacity = 0.7 }, Pill(provider.Title(), Accent) } };
        var dialog = new ContentDialog
        {
            Title = string.Format(Localizer.Get("GlobalHandoffTitle"), provider.Title()),
            Content = new StackPanel { Spacing = 12, Width = 480, Children = { info, pills, box, count, error } },
            PrimaryButtonText = string.Format(Localizer.Get("GlobalHandoffSwitch"), provider.Title()),
            CloseButtonText = Localizer.Get("GlobalCancel"),
            DefaultButton = ContentDialogButton.Primary,
        };
        void Count()
        {
            var bytes = Utf8Text.Bytes(box.Text);
            count.Text = string.Format(Localizer.Get("GlobalHandoffCount"), bytes, HandoffLimit);
            count.Foreground = bytes > HandoffLimit ? new SolidColorBrush(Colors.Red) : Secondary;
            dialog.IsPrimaryButtonEnabled = bytes <= HandoffLimit;
        }
        box.TextChanged += (_, _) => Count();
        Count();
        dialog.PrimaryButtonClick += (_, args) =>
        {
            var response = _controller.Handle(new GlobalChatRequest.SwitchProvider(Guid.NewGuid(), provider, box.Text.Trim(), revision));
            if (response is GlobalChatResponse.Failure { Issue: var issue })
            {
                error.Text = IssueLabel(issue);
                error.Visibility = Visibility.Visible;
                args.Cancel = true;
                return;
            }
            Accept(response);
        };
        await _showDialog(dialog);
        Render();
    }

    /// <summary>A terminal's recent output, refreshed every 2 seconds; Add Output to Draft attaches
    /// it to an empty draft, with its workspace.</summary>
    private async Task PreviewAsync(Guid workspaceId, Guid surfaceId)
    {
        var text = new TextBlock { FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = 12, IsTextSelectionEnabled = true };
        var scroll = new ScrollViewer
        {
            Content = text, Width = 640, Height = 360, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollMode = ScrollMode.Auto,
        };
        GlobalChatTerminal? current = null;
        var dialog = new ContentDialog
        {
            Title = Localizer.Get("GlobalPreview"),
            Content = scroll,
            CloseButtonText = Localizer.Get("GlobalClosePreview"),
            PrimaryButtonText = Localizer.Get("GlobalPreviewDraft"),
            IsPrimaryButtonEnabled = false,
        };
        void Load()
        {
            switch (_controller.Handle(new GlobalChatRequest.Terminal(workspaceId, surfaceId)))
            {
                case GlobalChatResponse.Terminal { Value: var terminal }:
                    var atEnd = scroll.VerticalOffset >= scroll.ScrollableHeight - 4;
                    current = terminal;
                    dialog.Title = terminal.Title;
                    text.Text = terminal.Text;
                    if (atEnd) { scroll.UpdateLayout(); scroll.ChangeView(null, scroll.ScrollableHeight, null, disableAnimation: true); }
                    break;
                case GlobalChatResponse.Failure { Issue: var issue }:
                    current = null;
                    text.Text = IssueLabel(issue);
                    break;
            }
            dialog.IsPrimaryButtonEnabled = current is { Text.Length: > 0 } && _draft.Text.Length == 0;
        }
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(2);
        timer.Tick += (_, _) => Load();
        dialog.Opened += (_, _) => { Load(); timer.Start(); };
        dialog.Closed += (_, _) => timer.Stop();
        dialog.PrimaryButtonClick += (_, _) =>
        {
            if (current is null) return;
            _attachedWorkspace = current.WorkspaceId;
            _draft.Text = current.Text;
        };
        var result = await _showDialog(dialog);
        timer.Stop();
        if (result == ContentDialogResult.Primary) FocusComposer();
    }

    // Parts

    private static Border Avatar(string emoji, double size, bool active) => new()
    {
        Width = size, Height = size, CornerRadius = new CornerRadius(size / 2),
        Background = new SolidColorBrush(Tint(Colors.Red, 0.1)),
        BorderBrush = new SolidColorBrush(Tint(Colors.Red, active ? 0.75 : 0.3)),
        BorderThickness = new Thickness(Math.Max(1, size / 28)),
        Child = new TextBlock { Text = emoji, FontSize = size * 0.55, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, TextLineBounds = TextLineBounds.Tight },
    };

    private static Border Card(string title, string glyph, Color tint, params UIElement[] content)
    {
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 8,
            Children =
            {
                new FontIcon { Glyph = glyph, FontSize = 14, Foreground = new SolidColorBrush(tint) },
                new TextBlock { Text = title, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(tint) },
            },
        });
        foreach (var element in content) panel.Children.Add(element);
        return new Border
        {
            Child = panel, Padding = new Thickness(14), CornerRadius = new CornerRadius(14), BorderThickness = new Thickness(1),
            Background = new SolidColorBrush(Tint(tint, 0.06)), BorderBrush = new SolidColorBrush(Tint(tint, 0.22)),
        };
    }

    private static Border Code(string text) => new()
    {
        Padding = new Thickness(10), CornerRadius = new CornerRadius(8),
        Background = (Brush)Application.Current.Resources["SubtleFillColorSecondaryBrush"],
        Child = new TextBlock { Text = text, FontFamily = new FontFamily("Cascadia Mono, Consolas"), TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true },
    };

    private static Border Pill(string label, Color tint) => new()
    {
        Padding = new Thickness(8, 3, 8, 3), CornerRadius = new CornerRadius(10), Background = new SolidColorBrush(Tint(tint, 0.12)),
        Child = new TextBlock { Text = label, FontSize = 12, Foreground = new SolidColorBrush(tint) },
    };

    private static Color Accent => Application.Current.Resources["SystemAccentColor"] is Color color ? color : Colors.DodgerBlue;

    private static Brush Secondary => (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];

    private static Style AccentStyle => (Style)Application.Current.Resources["AccentButtonStyle"];

    private static Color Tint(Color color, double opacity) => Color.FromArgb((byte)Math.Round(255 * opacity), color.R, color.G, color.B);

    private static string Prefix(string text, int count) => text.Length <= count ? text : text[..count];

    internal static string IssueLabel(GlobalChatIssue issue) => Localizer.Get(issue switch
    {
        GlobalChatIssue.Disabled => "GlobalIssueDisabled",
        GlobalChatIssue.Invalid => "GlobalIssueInvalid",
        GlobalChatIssue.Busy => "GlobalIssueBusy",
        GlobalChatIssue.Stale => "GlobalIssueStale",
        GlobalChatIssue.Unavailable => "GlobalIssueUnavailable",
        GlobalChatIssue.ProviderUnavailable => "GlobalIssueProviderUnavailable",
        GlobalChatIssue.SignInRequired => "GlobalIssueSignInRequired",
        _ => "GlobalIssueStorage",
    });

    // When the screen was last looked at, so coming back after an hour shows what happened meanwhile.

    private static double LastVisibleAt()
    {
        if (!double.IsNaN(_lastVisibleAt)) return _lastVisibleAt;
        try
        {
            var path = Path.Combine(GlobalChatController.DefaultDirectory, LastVisibleFile);
            _lastVisibleAt = File.Exists(path) && double.TryParse(File.ReadAllText(path), System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var seconds) ? seconds : 0;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { _lastVisibleAt = 0; }
        return _lastVisibleAt;
    }

    private static void SaveLastVisible()
    {
        var now = DateTimeOffset.UtcNow;
        _lastVisibleAt = now.ToUnixTimeSeconds();
        if (now - _lastVisibleSaved < TimeSpan.FromMinutes(1)) return;
        _lastVisibleSaved = now;
        try
        {
            Directory.CreateDirectory(GlobalChatController.DefaultDirectory);
            File.WriteAllText(Path.Combine(GlobalChatController.DefaultDirectory, LastVisibleFile), _lastVisibleAt.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}

/// <summary>What an agent's prompt card says (macOS GlobalChatScreen.promptCard): the sentence's
/// resource key, the detail shown under it, and whether Allow is offered.</summary>
internal static class GlobalChatPrompts
{
    private const string RunPrefix = "Permission to run: ", UsePrefix = "Permission to use ";

    internal static (string Key, string? Detail, bool CanAllow) Describe(GlobalChatPrompt prompt)
    {
        if (prompt.Kind == GlobalChatPromptKind.Permission)
        {
            // The text `programa` hooks write for a PermissionRequest; anything else is the generic notification.
            if (prompt.Text.StartsWith(RunPrefix, StringComparison.Ordinal))
            {
                var command = prompt.Text[RunPrefix.Length..];
                // A command cut short cannot be read in full here, so it is allowed only in the terminal.
                return command.EndsWith('…') ? ("GlobalAskRunLong", command, false) : ("GlobalAskRun", command, true);
            }
            if (prompt.Text.StartsWith(UsePrefix, StringComparison.Ordinal)) return ("GlobalAskUse", prompt.Text[UsePrefix.Length..], true);
            return ("GlobalAskApprove", null, true);
        }
        return IsGeneric(prompt.Text) ? ("GlobalAskWaiting", null, true) : ("GlobalAskQuestion", prompt.Text, true);
    }

    internal static bool IsGeneric(string text)
    {
        var lower = text.ToLowerInvariant();
        return lower.EndsWith("needs your input", StringComparison.Ordinal) || lower.EndsWith("needs your attention", StringComparison.Ordinal)
            || lower.EndsWith("is waiting for your input", StringComparison.Ordinal) || lower == "waiting for input" || lower == "approval needed";
    }
}

/// <summary>One workspace's line in While You Were Away.</summary>
internal sealed class AwayTally
{
    public string Title = "";
    public int Finished, Failed, Answered;
    public bool Waiting, Working;
    public long LastId;

    /// <summary>Waiting first, then failing, then the busiest, then the most recent.</summary>
    internal static List<(Guid Id, AwayTally Tally)> Rank(Dictionary<Guid, AwayTally> tallies) =>
        tallies.Select(pair => (pair.Key, pair.Value))
            .OrderByDescending(pair => pair.Value.Waiting)
            .ThenByDescending(pair => pair.Value.Failed > 0)
            .ThenByDescending(pair => pair.Value.Finished + pair.Value.Answered)
            .ThenByDescending(pair => pair.Value.LastId)
            .ToList();

    internal List<string> Clauses()
    {
        var clauses = new List<string>();
        if (Finished == 1) clauses.Add(GlobalChatText.Get("GlobalAwayFinishedOne", "finished a run"));
        if (Finished > 1) clauses.Add(string.Format(GlobalChatText.Get("GlobalAwayFinished", "finished {0} runs"), Finished));
        if (Failed == 1) clauses.Add(GlobalChatText.Get("GlobalAwayFailedOne", "hit a failure"));
        if (Failed > 1) clauses.Add(string.Format(GlobalChatText.Get("GlobalAwayFailed", "hit {0} failures"), Failed));
        if (Answered == 1) clauses.Add(GlobalChatText.Get("GlobalAwayAnsweredOne", "got past a question"));
        if (Answered > 1) clauses.Add(string.Format(GlobalChatText.Get("GlobalAwayAnswered", "got past {0} questions"), Answered));
        if (Waiting) clauses.Add(GlobalChatText.Get("GlobalAwayWaiting", "is waiting on you"));
        else if (Working) clauses.Add(GlobalChatText.Get("GlobalAwayWorking", "is working right now"));
        if (clauses.Count == 0) clauses.Add(GlobalChatText.Get("GlobalAwayQuiet", "went quiet"));
        return clauses;
    }
}
