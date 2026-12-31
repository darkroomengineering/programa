using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI;
using Windows.UI.Core;

namespace Programa;

/// <summary>The diff review panel, as on macOS: a terminal's uncommitted changes (or its branch since a
/// base branch) beside it, with comments on new-file line ranges that Send to agent pastes into that
/// terminal. Click a line number to comment; Shift+click extends the range. Rendered with native WinUI 3
/// controls following the app theme.</summary>
public sealed partial class ReviewPanel : Grid, IPanel
{
    private readonly FontFamily MonoFont = new("Cascadia Mono, Consolas");
    private readonly SolidColorBrush WhiteBrush = new(Colors.White);
    private readonly SolidColorBrush TransparentBrush = new(Colors.Transparent);
    private readonly SolidColorBrush StatusAddedBrush = new(Color.FromArgb(255, 0x2D, 0xA4, 0x4E));
    private readonly SolidColorBrush StatusDeletedBrush = new(Color.FromArgb(255, 0xCF, 0x22, 0x2E));
    private readonly SolidColorBrush StatusRenamedBrush = new(Color.FromArgb(255, 0x82, 0x50, 0xDF));
    private readonly SolidColorBrush StatusModifiedBrush = new(Color.FromArgb(255, 0x6E, 0x77, 0x81));

    private readonly Func<string?> _directory;
    private readonly Func<string?> _workspaceId;
    private readonly Func<UnopenedReviews?> _unopened;
    private readonly ReviewComments _comments = new();
    private (string? Workspace, string? Directory) _reviewOwner;
    private readonly Border _headerBorder;
    private readonly TextBlock _titleBlock;
    private readonly Button _revertButton;
    private readonly Button _refreshButton;
    private readonly Button _sendButton;
    private readonly ScrollViewer _scroll;
    private readonly RunInspector _inspector;
    private readonly StackPanel _contentPanel = new() { Spacing = 0 };
    private readonly HashSet<string> _collapsedFiles = new(StringComparer.Ordinal);
    private LineSelection? _selection;
    private string _draftText = string.Empty;
    private bool _focusComposerOnRender;
    private bool _disposed;

    private sealed record LineSelection(string FilePath, int Anchor, int Start, int End);

    private sealed record Palette(
        SolidColorBrush Background,
        SolidColorBrush Surface,
        SolidColorBrush Text,
        SolidColorBrush Muted,
        SolidColorBrush Border,
        SolidColorBrush AddBackground,
        SolidColorBrush DeleteBackground,
        SolidColorBrush HunkBackground,
        SolidColorBrush SelectedBackground,
        SolidColorBrush StaleBorder,
        SolidColorBrush StaleBackground,
        SolidColorBrush StaleAccent);

    internal string SourceSurfaceId { get; }
    internal string Mode { get; }
    internal string? BaseBranch { get; }
    internal ReviewSnapshot? Snapshot { get; private set; }
    internal string? Error { get; private set; }
    internal DateTimeOffset GeneratedAt { get; private set; }
    internal IReadOnlyList<ReviewComment> Comments => _comments.Items;
    /// <summary>The worktree the changes and their comments belong to; null until it is known.</summary>
    internal string? WorktreeRoot { get; private set; }
    /// <summary>The panel's Send to agent button was clicked.</summary>
    internal event Action<ReviewPanel>? SendRequested;
    /// <summary>The Revert Files to Before Last Turn (or Undo File Revert) button was clicked.</summary>
    internal event Action<ReviewPanel>? RevertRequested;
    /// <summary>The kind of the reviewed terminal's newest turn checkpoint, which names the header's
    /// revert button; null hides it.</summary>
    internal string? CheckpointKind => LatestCheckpoint?.Kind;
    /// <summary>The reviewed terminal's newest turn checkpoint, which the revert button acts on.</summary>
    internal Checkpoint? LatestCheckpoint { get; private set; }

    public string Title => Mode == "branch" ? string.Format(Localizer.Get("ReviewTitleBranch"), BaseBranch ?? "origin/main") : Localizer.Get("ReviewTitleUncommitted");
    public string Glyph => "\uE70F";
    public string? Tooltip => Snapshot?.Root;

    internal ReviewPanel(string sourceSurfaceId, string mode, string? baseBranch, Func<string?> directory, Func<string?> workspaceId, Func<UnopenedReviews?> unopened, ReviewSnapshot? snapshot)
    {
        SourceSurfaceId = sourceSurfaceId;
        Mode = mode;
        BaseBranch = baseBranch;
        _directory = directory;
        _workspaceId = workspaceId;
        _unopened = unopened;
        _reviewOwner = (workspaceId(), directory());
        Snapshot = snapshot;
        GeneratedAt = DateTimeOffset.Now;
        ShowWorktree(directory() is { } shown ? GlobalChatDiffs.WorktreeRoot(shown) : null);
        if (snapshot is not null) _comments.Check(snapshot.Files);

        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        _titleBlock = new TextBlock
        {
            Text = Title,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
        };

        _revertButton = new Button
        {
            Padding = new Thickness(10, 4, 10, 4),
            FontSize = 12,
            Visibility = Visibility.Collapsed,
        };
        _revertButton.Click += (_, _) => RevertRequested?.Invoke(this);

        _refreshButton = new Button
        {
            Content = new FontIcon { Glyph = "\uE72C", FontSize = 12 },
            Padding = new Thickness(8, 5, 8, 5),
        };
        var refreshLabel = Localizer.Get("CompanionRefresh");
        AutomationProperties.SetName(_refreshButton, refreshLabel);
        ToolTipService.SetToolTip(_refreshButton, refreshLabel);
        _refreshButton.Click += (_, _) => _ = RefreshAsync();

        _sendButton = new Button
        {
            Padding = new Thickness(10, 4, 10, 4),
            FontSize = 12,
            IsEnabled = false,
        };
        _sendButton.Click += (_, _) => SendRequested?.Invoke(this);

        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            VerticalAlignment = VerticalAlignment.Center,
        };
        actions.Children.Add(_revertButton);
        actions.Children.Add(_refreshButton);
        actions.Children.Add(_sendButton);

        var headerGrid = new Grid { ColumnSpacing = 8 };
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        headerGrid.Children.Add(_titleBlock);
        Grid.SetColumn(_titleBlock, 0);
        headerGrid.Children.Add(actions);
        Grid.SetColumn(actions, 1);

        _headerBorder = new Border
        {
            Padding = new Thickness(12, 8, 12, 8),
            BorderThickness = new Thickness(0, 0, 0, 1),
            Child = headerGrid,
        };
        Children.Add(_headerBorder);
        Grid.SetRow(_headerBorder, 0);

        _inspector = new RunInspector(() => _workspaceId() is { Length: > 0 } id && _directory() is { Length: > 0 } path
            ? id + ":" + path : null);
        Children.Add(_inspector.View);
        Grid.SetRow(_inspector.View, 1);

        _scroll = new ScrollViewer
        {
            Content = _contentPanel,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        };
        Children.Add(_scroll);
        Grid.SetRow(_scroll, 2);

        ActualThemeChanged += (_, _) => Render();
        if (snapshot is not null) Render();
        _ = InitializeAsync(refresh: snapshot is null);
    }

    private bool IsDark => ActualTheme == ElementTheme.Dark || (ActualTheme == ElementTheme.Default && Application.Current.RequestedTheme == ApplicationTheme.Dark);

    private Palette CurrentPalette() => IsDark
        ? new(
            Background: new SolidColorBrush(Color.FromArgb(255, 0x28, 0x2C, 0x34)),
            Surface: new SolidColorBrush(Color.FromArgb(255, 0x21, 0x25, 0x2B)),
            Text: new SolidColorBrush(Color.FromArgb(255, 0xE6, 0xE6, 0xE6)),
            Muted: new SolidColorBrush(Color.FromArgb(255, 0x9D, 0xA5, 0xB4)),
            Border: new SolidColorBrush(Color.FromArgb(255, 0x3E, 0x44, 0x51)),
            AddBackground: new SolidColorBrush(Color.FromArgb(46, 46, 160, 67)),
            DeleteBackground: new SolidColorBrush(Color.FromArgb(46, 248, 81, 73)),
            HunkBackground: new SolidColorBrush(Color.FromArgb(255, 0x2F, 0x34, 0x3F)),
            SelectedBackground: new SolidColorBrush(Color.FromArgb(64, 56, 139, 253)),
            StaleBorder: new SolidColorBrush(Color.FromArgb(255, 0xD2, 0x99, 0x22)),
            StaleBackground: new SolidColorBrush(Color.FromArgb(30, 0xD2, 0x99, 0x22)),
            StaleAccent: new SolidColorBrush(Color.FromArgb(255, 0xE3, 0xB3, 0x41)))
        : new(
            Background: new SolidColorBrush(Color.FromArgb(255, 0xFF, 0xFF, 0xFF)),
            Surface: new SolidColorBrush(Color.FromArgb(255, 0xF6, 0xF8, 0xFA)),
            Text: new SolidColorBrush(Color.FromArgb(255, 0x1F, 0x23, 0x28)),
            Muted: new SolidColorBrush(Color.FromArgb(255, 0x59, 0x63, 0x6E)),
            Border: new SolidColorBrush(Color.FromArgb(255, 0xD1, 0xD9, 0xE0)),
            AddBackground: new SolidColorBrush(Color.FromArgb(255, 0xE6, 0xFF, 0xEC)),
            DeleteBackground: new SolidColorBrush(Color.FromArgb(255, 0xFF, 0xEB, 0xE9)),
            HunkBackground: new SolidColorBrush(Color.FromArgb(255, 0xF6, 0xF8, 0xFA)),
            SelectedBackground: new SolidColorBrush(Color.FromArgb(76, 84, 174, 255)),
            StaleBorder: new SolidColorBrush(Color.FromArgb(255, 0xBF, 0x87, 0x00)),
            StaleBackground: new SolidColorBrush(Color.FromArgb(24, 0xBF, 0x87, 0x00)),
            StaleAccent: new SolidColorBrush(Color.FromArgb(255, 0x9A, 0x67, 0x00)));

    private async Task InitializeAsync(bool refresh)
    {
        if (_disposed) return;
        if (refresh) await RefreshAsync();
        else
        {
            await RefreshCheckpointAsync(_directory());
            if (!_disposed) Render();
        }
    }

    /// <summary>Reruns the diff off the UI thread; comments whose lines are gone are kept and flagged.</summary>
    internal async Task RefreshAsync()
    {
        if (_disposed) return;
        var directory = _directory();
        var workspace = _workspaceId();
        try
        {
            var (refreshed, root) = await Task.Run(() =>
            {
                var folder = directory ?? throw new ReviewDiff.ReviewException("unavailable", Localizer.Get("ReviewNotGit"));
                return (ReviewDiff.Snapshot(folder, Mode, BaseBranch), GlobalChatDiffs.WorktreeRoot(folder));
            });
            if (_disposed || directory != _directory() || workspace != _workspaceId()) return;
            if (ReviewWorktree.Stays(Mode, WorktreeRoot, root, Comments.Count, _selection is null ? string.Empty : _draftText))
                throw new ReviewDiff.ReviewException("unavailable", Localizer.Get("ReviewWorktreeChanged"));
            _reviewOwner = (workspace, directory);
            Snapshot = refreshed;
            ShowWorktree(root);
            Error = null;
        }
        catch (ReviewDiff.ReviewException error)
        {
            Snapshot = null;
            Error = error.Message;
        }
        await RefreshCheckpointAsync(directory);
        if (_disposed) return;
        GeneratedAt = DateTimeOffset.Now;
        if (Snapshot is { } snapshot) _comments.Check(snapshot.Files);
        Render();
    }

    /// <summary>The comments follow the worktree the panel shows: when its terminal went to another one, the first
    /// one's wait on the terminal, and those made in the new one are shown.</summary>
    private void ShowWorktree(string? root)
    {
        if (root is null || ReviewWorktree.Same(root, WorktreeRoot)) return;
        _selection = null;
        if (Mode != "uncommitted")
        {
            WorktreeRoot = root;
            return;
        }
        if (WorktreeRoot is { } left && _unopened() is { } unopened)
        {
            unopened.Keep(left, Comments);
            _comments.Clear();
        }
        WorktreeRoot = root;
        _comments.Add(_unopened()?.Take(root) ?? []);
    }

    private async Task RefreshCheckpointAsync(string? directory)
    {
        var workspace = _workspaceId();
        LatestCheckpoint = directory is null || workspace is null ? null : await Task.Run(() =>
        {
            try { return Checkpoints.Newest(directory, workspace, SourceSurfaceId); }
            catch (Checkpoints.CheckpointException) { return null; }
        });
    }

    internal ReviewComment AddComment(string file, int start, int end, string text)
    {
        var comment = _comments.Add(file, start, end, text);
        if (Snapshot is { } snapshot) _comments.Check(snapshot.Files);
        Render();
        return comment;
    }

    internal bool RemoveComment(string id)
    {
        var removed = _comments.Remove(id);
        if (removed) Render();
        return removed;
    }

    internal void ClearComments()
    {
        _comments.Clear();
        Render();
    }

    private void Render()
    {
        if (_disposed) return;
        _inspector.CheckScope();
        var palette = CurrentPalette();
        var scrollOffset = _scroll.VerticalOffset;
        var focusComposer = _focusComposerOnRender;
        _focusComposerOnRender = false;

        Background = palette.Background;
        _headerBorder.Background = palette.Background;
        _headerBorder.BorderBrush = palette.Border;
        _titleBlock.Text = Title;
        _titleBlock.Foreground = palette.Text;

        if (CheckpointKind is { } kind)
        {
            _revertButton.Content = Localizer.Get(kind == Checkpoints.BeforeRevert ? "ReviewUndoRevert" : "ReviewRevert");
            _revertButton.Visibility = Visibility.Visible;
        }
        else
        {
            _revertButton.Visibility = Visibility.Collapsed;
        }

        _sendButton.Content = $"{Localizer.Get("ReviewSend")} ({Comments.Count})";
        _sendButton.IsEnabled = Comments.Count > 0;

        _contentPanel.Children.Clear();

        if (Snapshot is { } current && Error is null && _workspaceId() is { } workspace && _directory() is { } directory &&
            _reviewOwner == (workspace, directory) &&
            !MainWindow.GlobalAccess.Shared.IsPrivate(workspace))
        {
            var history = new ReviewHistoryView(current.Root, Mode == "branch" ? BaseBranch ?? "origin/main" : null,
                () => !_disposed && ReferenceEquals(Snapshot, current) && _workspaceId() == workspace &&
                    _directory() == directory && !MainWindow.GlobalAccess.Shared.IsPrivate(workspace));
            _contentPanel.Children.Add(history.Build());
        }

        var staleBanner = new StackPanel { Spacing = 8, Margin = new Thickness(12, 10, 12, 6), Visibility = Visibility.Collapsed };
        _contentPanel.Children.Add(staleBanner);

        TextBox? composerInput = null;
        var placedComments = new HashSet<string>(StringComparer.Ordinal);

        if (Error is not null)
        {
            _contentPanel.Children.Add(BuildStateNotice(Localizer.Get("ReviewError"), Error, palette));
        }
        else if (Snapshot is null || Snapshot.Files.Count == 0)
        {
            _contentPanel.Children.Add(BuildStateNotice(Localizer.Get("ReviewEmptyTitle"), Localizer.Get("ReviewEmptyMessage"), palette));
        }
        else
        {
            foreach (var file in Snapshot.Files)
            {
                var section = BuildFileSection(file, palette, placedComments, ref composerInput);
                _contentPanel.Children.Add(section);
            }
        }

        var unplaced = Comments.Where(comment => comment.IsStale || !placedComments.Contains(comment.Id)).ToList();
        if (unplaced.Count > 0)
        {
            staleBanner.Visibility = Visibility.Visible;
            if (unplaced.Any(comment => comment.IsStale))
            {
                staleBanner.Children.Add(new Border
                {
                    Padding = new Thickness(10, 6, 10, 6),
                    CornerRadius = new CornerRadius(6),
                    BorderThickness = new Thickness(1),
                    BorderBrush = palette.StaleBorder,
                    Background = palette.StaleBackground,
                    Child = new TextBlock
                    {
                        Text = Localizer.Get("ReviewStale"),
                        FontSize = 12,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = palette.StaleAccent,
                        TextWrapping = TextWrapping.Wrap,
                    },
                });
            }
            foreach (var comment in unplaced) staleBanner.Children.Add(BuildCommentCard(comment, palette, staleStyle: true));
        }

        if (focusComposer && composerInput is not null)
        {
            var target = composerInput;
            DispatcherQueue?.TryEnqueue(() => target.Focus(FocusState.Programmatic));
        }
        else if (scrollOffset > 0)
        {
            DispatcherQueue?.TryEnqueue(() => _scroll.ChangeView(null, scrollOffset, null, disableAnimation: true));
        }
    }

    private UIElement BuildStateNotice(string heading, string message, Palette palette)
    {
        var panel = new StackPanel { Spacing = 4, Padding = new Thickness(16, 20, 16, 20) };
        panel.Children.Add(new TextBlock { Text = heading, FontSize = 14, FontWeight = FontWeights.SemiBold, Foreground = palette.Text, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(new TextBlock { Text = message, FontSize = 13, Foreground = palette.Muted, TextWrapping = TextWrapping.Wrap });
        return panel;
    }

    private UIElement BuildFileSection(ReviewFileDiff file, Palette palette, HashSet<string> placedComments, ref TextBox? composerInput)
    {
        var collapsed = _collapsedFiles.Contains(file.Path);
        var container = new StackPanel { Spacing = 0 };

        var (statusLetter, statusBrush) = file.Status switch
        {
            "added" => ("A", StatusAddedBrush),
            "deleted" => ("D", StatusDeletedBrush),
            "renamed" => ("R", StatusRenamedBrush),
            _ => ("M", StatusModifiedBrush),
        };

        var chevron = new FontIcon
        {
            Glyph = collapsed ? "\uE76C" : "\uE70D",
            FontSize = 10,
            Foreground = palette.Muted,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var badge = new Border
        {
            Width = 20,
            Height = 20,
            CornerRadius = new CornerRadius(3),
            Background = statusBrush,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = statusLetter,
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = WhiteBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        var pathText = file.OldPath is null ? file.Path : $"{file.OldPath} \u2192 {file.Path}";
        var pathBlock = new TextBlock
        {
            Text = pathText,
            FontFamily = MonoFont,
            FontSize = 12,
            Foreground = palette.Text,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
        };

        var headerContent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        headerContent.Children.Add(chevron);
        headerContent.Children.Add(badge);
        headerContent.Children.Add(pathBlock);

        var body = new StackPanel { Spacing = 0, Visibility = collapsed ? Visibility.Collapsed : Visibility.Visible };

        var headerButton = new Button
        {
            Content = headerContent,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Left,
            Padding = new Thickness(12, 7, 12, 7),
            Background = palette.Surface,
            BorderThickness = new Thickness(0, 0, 0, 1),
            BorderBrush = palette.Border,
            CornerRadius = new CornerRadius(0),
        };
        var filePath = file.Path;
        headerButton.Click += (_, _) =>
        {
            if (!_collapsedFiles.Add(filePath)) _collapsedFiles.Remove(filePath);
            var isCollapsed = _collapsedFiles.Contains(filePath);
            body.Visibility = isCollapsed ? Visibility.Collapsed : Visibility.Visible;
            chevron.Glyph = isCollapsed ? "\uE76C" : "\uE70D";
        };

        container.Children.Add(headerButton);

        if (file.Note is not null)
        {
            var noteKey = file.Note switch
            {
                "binary" => "ReviewBinary",
                "too_large" => "ReviewTooLarge",
                _ => "ReviewUnreadable",
            };
            body.Children.Add(new Border
            {
                Padding = new Thickness(16, 10, 16, 10),
                BorderThickness = new Thickness(0, 0, 0, 1),
                BorderBrush = palette.Border,
                Child = new TextBlock
                {
                    Text = Localizer.Get(noteKey),
                    FontSize = 12,
                    Foreground = palette.Muted,
                    TextWrapping = TextWrapping.Wrap,
                },
            });
            container.Children.Add(body);
            return container;
        }

        // Pre-compute anchor target line per non-stale comment for this file so comments whose exact End
        // line falls outside a hunk still attach to their last visible line in [Start, End].
        var fileLines = file.Hunks.SelectMany(hunk => hunk.Lines).Where(line => line.New is not null).Select(line => line.New!.Value).ToHashSet();
        var commentsByAnchorLine = new Dictionary<int, List<ReviewComment>>();
        foreach (var comment in Comments)
        {
            if (comment.IsStale || comment.FilePath != file.Path) continue;
            var anchor = fileLines.Contains(comment.End)
                ? comment.End
                : fileLines.Where(line => line >= comment.Start && line <= comment.End).DefaultIfEmpty(0).Max();
            if (anchor <= 0) continue;
            if (!commentsByAnchorLine.TryGetValue(anchor, out var list)) commentsByAnchorLine[anchor] = list = [];
            list.Add(comment);
        }

        var composerAnchor = _selection is { } sel && sel.FilePath == file.Path
            ? (fileLines.Contains(sel.End) ? sel.End : fileLines.Where(line => line >= sel.Start && line <= sel.End).DefaultIfEmpty(0).Max())
            : 0;

        foreach (var hunk in file.Hunks)
        {
            body.Children.Add(new Border
            {
                Background = palette.HunkBackground,
                Padding = new Thickness(12, 3, 12, 3),
                BorderThickness = new Thickness(0, 0, 0, 1),
                BorderBrush = palette.Border,
                Child = new TextBlock
                {
                    Text = hunk.Header,
                    FontFamily = MonoFont,
                    FontSize = 11,
                    Foreground = palette.Muted,
                    TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true,
                },
            });

            foreach (var line in hunk.Lines)
            {
                body.Children.Add(BuildDiffRow(file.Path, line, palette));

                if (line.New is { } newLine)
                {
                    if (commentsByAnchorLine.TryGetValue(newLine, out var anchored))
                    {
                        foreach (var comment in anchored)
                        {
                            placedComments.Add(comment.Id);
                            body.Children.Add(BuildCommentCard(comment, palette, staleStyle: false));
                        }
                    }

                    if (composerAnchor == newLine && _selection is { } activeSelection)
                    {
                        var (composer, input) = BuildComposerCard(activeSelection, palette);
                        composerInput = input;
                        body.Children.Add(composer);
                    }
                }
            }
        }

        if (file.Hunks.Count > 0)
        {
            body.Children.Add(new Border { Height = 1, Background = palette.Border });
        }

        container.Children.Add(body);
        return container;
    }

    private UIElement BuildDiffRow(string filePath, ReviewDiffLine line, Palette palette)
    {
        var isSelected = _selection is { } sel
            && sel.FilePath == filePath
            && line.New is { } selectedLine
            && selectedLine >= sel.Start
            && selectedLine <= sel.End;

        var background = isSelected
            ? palette.SelectedBackground
            : line.Kind switch
            {
                '+' => palette.AddBackground,
                '-' => palette.DeleteBackground,
                _ => TransparentBrush,
            };

        var row = new Grid { Background = background };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(48) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(52) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var oldNumber = new TextBlock
        {
            Text = line.Old?.ToString() ?? string.Empty,
            FontFamily = MonoFont,
            FontSize = 12,
            Foreground = palette.Muted,
            HorizontalTextAlignment = TextAlignment.Right,
            Padding = new Thickness(4, 1, 8, 1),
            VerticalAlignment = VerticalAlignment.Top,
        };
        row.Children.Add(oldNumber);
        Grid.SetColumn(oldNumber, 0);

        if (line.New is { } targetLine)
        {
            var lineButton = new Button
            {
                Content = new TextBlock
                {
                    Text = targetLine.ToString(),
                    FontFamily = MonoFont,
                    FontSize = 12,
                    Foreground = isSelected ? palette.Text : palette.Muted,
                },
                Background = TransparentBrush,
                BorderThickness = new Thickness(0),
                CornerRadius = new CornerRadius(0),
                Padding = new Thickness(4, 1, 8, 1),
                MinWidth = 0,
                MinHeight = 0,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
            };
            AutomationProperties.SetName(lineButton, $"{filePath}:{targetLine}");
            lineButton.Click += (_, _) => OnLineClicked(filePath, targetLine);
            row.Children.Add(lineButton);
            Grid.SetColumn(lineButton, 1);
        }
        else
        {
            var emptyNew = new TextBlock
            {
                Text = string.Empty,
                FontFamily = MonoFont,
                FontSize = 12,
                Padding = new Thickness(4, 1, 8, 1),
            };
            row.Children.Add(emptyNew);
            Grid.SetColumn(emptyNew, 1);
        }

        var prefix = line.Kind is '+' or '-' ? line.Kind : ' ';
        var code = new TextBlock
        {
            Text = $"{prefix}{line.Text.Replace("\t", "    ")}",
            FontFamily = MonoFont,
            FontSize = 12,
            Foreground = palette.Text,
            Padding = new Thickness(8, 1, 12, 1),
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
        };
        row.Children.Add(code);
        Grid.SetColumn(code, 2);

        return row;
    }

    private void OnLineClicked(string filePath, int line)
    {
        var shift = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(CoreVirtualKeyStates.Down);
        if (shift && _selection is { } current && current.FilePath == filePath)
        {
            _selection = new LineSelection(filePath, current.Anchor, Math.Min(current.Anchor, line), Math.Max(current.Anchor, line));
        }
        else
        {
            if (_selection is null || _selection.FilePath != filePath) _draftText = string.Empty;
            _selection = new LineSelection(filePath, line, line, line);
        }
        _focusComposerOnRender = true;
        Render();
    }

    private (Border Card, TextBox Input) BuildComposerCard(LineSelection selection, Palette palette)
    {
        var rangeText = new TextBlock
        {
            Text = RangeLabel(selection.FilePath, selection.Start, selection.End),
            FontFamily = MonoFont,
            FontSize = 11,
            Foreground = palette.Muted,
        };

        var input = new TextBox
        {
            Text = _draftText,
            PlaceholderText = Localizer.Get("ReviewPlaceholder"),
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            MinHeight = 68,
            MaxHeight = 200,
            FontSize = 13,
        };
        input.TextChanged += (_, _) => _draftText = input.Text;
        input.PreviewKeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Enter && InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(CoreVirtualKeyStates.Down))
            {
                args.Handled = true;
                SubmitComposer();
            }
            else if (args.Key == VirtualKey.Escape)
            {
                args.Handled = true;
                CancelComposer();
            }
        };

        var addButton = new Button { Content = Localizer.Get("ReviewAdd"), Padding = new Thickness(12, 4, 12, 4), FontSize = 12 };
        addButton.Click += (_, _) => SubmitComposer();
        var cancelButton = new Button { Content = Localizer.Get("Cancel"), Padding = new Thickness(12, 4, 12, 4), FontSize = 12 };
        cancelButton.Click += (_, _) => CancelComposer();

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        buttons.Children.Add(addButton);
        buttons.Children.Add(cancelButton);

        var body = new StackPanel { Spacing = 8 };
        body.Children.Add(rangeText);
        body.Children.Add(input);
        body.Children.Add(buttons);

        var card = new Border
        {
            Margin = new Thickness(12, 6, 12, 6),
            Padding = new Thickness(10, 8, 10, 8),
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            BorderBrush = palette.Border,
            Background = palette.Background,
            Child = body,
        };
        return (card, input);
    }

    private Border BuildCommentCard(ReviewComment comment, Palette palette, bool staleStyle)
    {
        var header = RangeLabel(comment.FilePath, comment.Start, comment.End)
            + (comment.IsStale ? $" ({Localizer.Get("ReviewStale")})" : string.Empty);

        var body = new StackPanel { Spacing = 6 };
        body.Children.Add(new TextBlock
        {
            Text = header,
            FontFamily = MonoFont,
            FontSize = 11,
            Foreground = staleStyle ? palette.StaleAccent : palette.Muted,
            TextWrapping = TextWrapping.Wrap,
        });
        body.Children.Add(new TextBlock
        {
            Text = comment.Text,
            FontSize = 13,
            Foreground = palette.Text,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
        });

        var removeButton = new Button
        {
            Content = Localizer.Get("ReviewRemove"),
            Padding = new Thickness(10, 3, 10, 3),
            FontSize = 12,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        var id = comment.Id;
        removeButton.Click += (_, _) => RemoveComment(id);
        body.Children.Add(removeButton);

        return new Border
        {
            Margin = staleStyle ? new Thickness(0) : new Thickness(12, 6, 12, 6),
            Padding = new Thickness(10, 8, 10, 8),
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            BorderBrush = staleStyle ? palette.StaleBorder : palette.Border,
            Background = staleStyle ? palette.StaleBackground : palette.Background,
            Child = body,
        };
    }

    private void SubmitComposer()
    {
        if (_selection is not { } sel) return;
        var text = _draftText.Trim();
        _selection = null;
        _draftText = string.Empty;
        if (text.Length == 0)
        {
            Render();
            return;
        }
        try { AddComment(sel.FilePath, sel.Start, sel.End, text); }
        catch (ControlException) { Render(); }
    }

    private void CancelComposer()
    {
        _selection = null;
        _draftText = string.Empty;
        Render();
    }

    private static string RangeLabel(string filePath, int start, int end) =>
        $"{filePath}:{(start == end ? start.ToString() : $"{start}-{end}")}";

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _contentPanel.Children.Clear();
    }
}
