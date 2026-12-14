using System.Text;
using System.Text.RegularExpressions;
using Markdig;
using Markdig.Extensions.Alerts;
using Markdig.Extensions.CustomContainers;
using Markdig.Extensions.Tables;
using Markdig.Extensions.TaskLists;
using Markdig.Syntax;
using Markdig.Syntax.Inlines;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Foundation;
using Windows.System;
using Windows.UI;
using Windows.UI.Core;
using Block = Markdig.Syntax.Block;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;
using MarkdownInline = Markdig.Syntax.Inlines.Inline;
using ShapeLine = Microsoft.UI.Xaml.Shapes.Line;
using ShapePolygon = Microsoft.UI.Xaml.Shapes.Polygon;
using XamlInline = Microsoft.UI.Xaml.Documents.Inline;

namespace Programa;

/// <summary>A tab that shows something other than a terminal; the panel is its own element.</summary>
internal interface IPanel : IDisposable
{
    string Title { get; }
    string Glyph { get; }
    string? Tooltip { get; }
}

/// <summary>The words the rendered page shows, passed in so the renderer needs no app resources.</summary>
internal sealed record MarkdownLabels(string Before, string After, string Truncated, string UnavailableTitle, string UnavailableMessage)
{
    internal static MarkdownLabels Localized() => new(
        Localizer.Get("MarkdownCompareBefore"), Localizer.Get("MarkdownCompareAfter"), Localizer.Get("MarkdownTruncated"),
        Localizer.Get("MarkdownFileUnavailableTitle"), Localizer.Get("MarkdownFileUnavailableMessage"));
}

/// <summary>A `:::compare` block's two sides, as macOS MarkdownAlertParser reads them.</summary>
internal sealed record MarkdownCompare(string Language, string Before, string After);

internal enum MarkdownTableAlignment
{
    Left,
    Center,
    Right,
}

internal abstract record MarkdownInlineNode;
internal sealed record MarkdownTextInline(string Text) : MarkdownInlineNode;
internal sealed record MarkdownCodeInline(string Code) : MarkdownInlineNode;
internal sealed record MarkdownLineBreakInline(bool IsHard) : MarkdownInlineNode;
internal sealed record MarkdownEmphasisInline(bool IsBold, bool IsItalic, bool IsStrikethrough, IReadOnlyList<MarkdownInlineNode> Children) : MarkdownInlineNode;
internal sealed record MarkdownLinkInline(string Target, IReadOnlyList<MarkdownInlineNode> Children) : MarkdownInlineNode;
internal sealed record MarkdownImageInline(string Target, string Alt) : MarkdownInlineNode;

internal abstract record MarkdownBlockNode;
internal sealed record MarkdownHeadingNode(int Level, IReadOnlyList<MarkdownInlineNode> Inlines, string PlainText) : MarkdownBlockNode;
internal sealed record MarkdownParagraphNode(IReadOnlyList<MarkdownInlineNode> Inlines, string PlainText) : MarkdownBlockNode;
internal sealed record MarkdownCodeNode(string Language, string Code) : MarkdownBlockNode;
internal sealed record MarkdownMermaidNode(string Source, MermaidDiagram? Diagram) : MarkdownBlockNode;
internal sealed record MarkdownQuoteNode(IReadOnlyList<MarkdownBlockNode> Children) : MarkdownBlockNode;
internal sealed record MarkdownAlertNode(string Kind, IReadOnlyList<MarkdownBlockNode> Children) : MarkdownBlockNode;
internal sealed record MarkdownListNode(bool IsOrdered, int StartIndex, IReadOnlyList<MarkdownListItemNode> Items) : MarkdownBlockNode;
internal sealed record MarkdownListItemNode(bool? IsChecked, IReadOnlyList<MarkdownBlockNode> Children);
internal sealed record MarkdownTableNode(IReadOnlyList<MarkdownTableAlignment> Alignments, IReadOnlyList<MarkdownTableRowNode> Rows) : MarkdownBlockNode;
internal sealed record MarkdownTableRowNode(bool IsHeader, IReadOnlyList<MarkdownTableCellNode> Cells);
internal sealed record MarkdownTableCellNode(IReadOnlyList<MarkdownInlineNode> Inlines, string PlainText);
internal sealed record MarkdownCompareNode(MarkdownCompare Compare, string BeforeLabel, string AfterLabel) : MarkdownBlockNode;
internal sealed record MarkdownThematicBreakNode : MarkdownBlockNode;

internal sealed record MarkdownFindMatch(int BlockIndex, int Offset, int Length);

/// <summary>Parsed native markdown model: blocks, mermaid presence, availability, and searchable text.</summary>
internal sealed record MarkdownDocumentModel(
    string? FilePath,
    bool IsUnavailable,
    bool IsTruncated,
    IReadOnlyList<MarkdownBlockNode> Blocks,
    bool HasMermaid,
    string PlainText);

internal sealed record MermaidFlowchartNode(string Id, string Label, string Shape);
internal sealed record MermaidFlowchartEdge(string From, string To, string? Label, bool Dashed);
internal sealed record MermaidSequenceMessage(string From, string To, string Label, bool Dashed);

internal abstract record MermaidDiagram
{
    private static readonly Regex FlowHeaderPattern = new(@"^(?:graph|flowchart)(?:\s+(TD|TB|BT|LR|RL))?\s*$", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex FlowEdgePattern = new(
        @"(--\s*([^->|][^->]*?)\s*-->|-->\s*\|([^|]*)\||-\.-\s*([^->|][^->]*?)\s*\.->|-\.->\s*\|([^|]*)\||==\s*([^=>|][^=>]*?)\s*==>|==>\s*\|([^|]*)\||-\.->|-->|==>|---)",
        RegexOptions.Compiled);
    private static readonly Regex NodeTokenPattern = new(@"^([A-Za-z0-9_.\-]+)\s*(.*)$", RegexOptions.Compiled);
    private static readonly Regex ParticipantPattern = new(@"^(?:participant|actor)\s+([^\s]+)(?:\s+as\s+(.+))?$", RegexOptions.IgnoreCase | RegexOptions.Compiled);
    private static readonly Regex SequenceMessagePattern = new(@"^([^\s:\-]+)\s*(-->>|->>|-->|->|--x|-x|--\)|-\))([+\-]?)\s*([^\s:]+)\s*:\s*(.*)$", RegexOptions.Compiled);

    /// <summary>Parses supported Mermaid diagrams (`graph`/`flowchart` and `sequenceDiagram`); returns
    /// null for unsupported diagram types or unparseable syntax so the panel renders them as code.</summary>
    internal static MermaidDiagram? Parse(string source)
    {
        if (string.IsNullOrWhiteSpace(source)) return null;
        var lines = source.Replace("\r\n", "\n").Split('\n')
            .Select(StripComment)
            .Select(line => line.Trim())
            .Where(line => line.Length > 0)
            .ToList();
        if (lines.Count == 0) return null;

        var firstParts = SplitStatements(lines[0]);
        if (firstParts.Count == 0) return null;

        var flowHeader = FlowHeaderPattern.Match(firstParts[0]);
        if (flowHeader.Success)
        {
            var direction = flowHeader.Groups[1].Success ? flowHeader.Groups[1].Value.ToUpperInvariant() : "TD";
            var statements = firstParts.Skip(1).Concat(lines.Skip(1).SelectMany(SplitStatements));
            return ParseFlowchart(direction, statements);
        }

        if (string.Equals(firstParts[0], "sequenceDiagram", StringComparison.OrdinalIgnoreCase))
        {
            var statements = firstParts.Skip(1).Concat(lines.Skip(1));
            return ParseSequence(statements);
        }

        return null;
    }

    private static string StripComment(string line)
    {
        var index = line.IndexOf("%%", StringComparison.Ordinal);
        return index >= 0 ? line[..index] : line;
    }

    private static List<string> SplitStatements(string line)
    {
        var result = new List<string>();
        var current = new StringBuilder();
        var inQuotes = false;
        var bracketDepth = 0;
        foreach (var ch in line)
        {
            if (ch == '"') inQuotes = !inQuotes;
            else if (!inQuotes && ch is '[' or '(' or '{') bracketDepth++;
            else if (!inQuotes && ch is ']' or ')' or '}' && bracketDepth > 0) bracketDepth--;

            if (ch == ';' && !inQuotes && bracketDepth == 0)
            {
                var part = current.ToString().Trim();
                if (part.Length > 0) result.Add(part);
                current.Clear();
            }
            else
            {
                current.Append(ch);
            }
        }
        var trailing = current.ToString().Trim();
        if (trailing.Length > 0) result.Add(trailing);
        return result;
    }

    private static MermaidFlowchartDiagram? ParseFlowchart(string direction, IEnumerable<string> statements)
    {
        var nodes = new List<MermaidFlowchartNode>();
        var nodeIndex = new Dictionary<string, int>(StringComparer.Ordinal);
        var edges = new List<MermaidFlowchartEdge>();

        string RegisterNode(string raw)
        {
            var parsed = ParseFlowNode(raw);
            if (parsed is null) return string.Empty;
            if (nodeIndex.TryGetValue(parsed.Id, out var existingIndex))
            {
                var existing = nodes[existingIndex];
                if (existing.Label == existing.Id && existing.Shape == "rect" && (parsed.Label != parsed.Id || parsed.Shape != "rect"))
                    nodes[existingIndex] = parsed;
            }
            else
            {
                nodeIndex[parsed.Id] = nodes.Count;
                nodes.Add(parsed);
            }
            return parsed.Id;
        }

        foreach (var rawStatement in statements)
        {
            var statement = rawStatement.Trim();
            if (statement.Length == 0) continue;
            var firstWord = statement.Split(' ', StringSplitOptions.RemoveEmptyEntries)[0];
            if (firstWord.Equals("subgraph", StringComparison.OrdinalIgnoreCase)
                || firstWord.Equals("end", StringComparison.OrdinalIgnoreCase)
                || firstWord.Equals("direction", StringComparison.OrdinalIgnoreCase)
                || firstWord.Equals("style", StringComparison.OrdinalIgnoreCase)
                || firstWord.Equals("classDef", StringComparison.OrdinalIgnoreCase)
                || firstWord.Equals("class", StringComparison.OrdinalIgnoreCase)
                || firstWord.Equals("click", StringComparison.OrdinalIgnoreCase)
                || firstWord.Equals("linkStyle", StringComparison.OrdinalIgnoreCase)
                || firstWord.StartsWith("acc", StringComparison.OrdinalIgnoreCase))
                continue;

            var matches = FlowEdgePattern.Matches(statement);
            if (matches.Count == 0)
            {
                RegisterNode(statement);
                continue;
            }

            var cursor = 0;
            var previousId = string.Empty;
            for (var index = 0; index < matches.Count; index++)
            {
                var match = matches[index];
                var leftRaw = statement[cursor..match.Index].Trim();
                if (leftRaw.Length > 0) previousId = RegisterNode(leftRaw);

                var nextStart = match.Index + match.Length;
                var nextEnd = index + 1 < matches.Count ? matches[index + 1].Index : statement.Length;
                var rightRaw = statement[nextStart..nextEnd].Trim();
                var rightId = RegisterNode(rightRaw);

                var label = FirstCapturedGroup(match, 2, 3, 4, 5, 6, 7);
                var dashed = match.Value.Contains("-.", StringComparison.Ordinal);
                if (previousId.Length > 0 && rightId.Length > 0)
                    edges.Add(new MermaidFlowchartEdge(previousId, rightId, label, dashed));

                previousId = rightId;
                cursor = nextEnd;
            }
        }

        return nodes.Count > 0 ? new MermaidFlowchartDiagram(direction, nodes, edges) : null;
    }

    private static string? FirstCapturedGroup(Match match, params int[] groupIndices)
    {
        foreach (var groupIndex in groupIndices)
        {
            if (match.Groups[groupIndex].Success)
            {
                var value = match.Groups[groupIndex].Value.Trim().Trim('"');
                return value.Length > 0 ? value : null;
            }
        }
        return null;
    }

    private static MermaidFlowchartNode? ParseFlowNode(string raw)
    {
        var cleaned = raw.Trim();
        var classMarker = cleaned.IndexOf(":::", StringComparison.Ordinal);
        if (classMarker >= 0) cleaned = cleaned[..classMarker].Trim();
        if (cleaned.Length == 0) return null;

        var match = NodeTokenPattern.Match(cleaned);
        if (!match.Success) return null;
        var id = match.Groups[1].Value;
        var tail = match.Groups[2].Value.Trim();
        if (tail.Length == 0) return new MermaidFlowchartNode(id, id, "rect");

        string? Unwrap(string open, string close) =>
            tail.StartsWith(open, StringComparison.Ordinal) && tail.EndsWith(close, StringComparison.Ordinal) && tail.Length >= open.Length + close.Length
                ? tail[open.Length..^close.Length].Trim().Trim('"')
                : null;

        if (Unwrap("((", "))") is { } circle) return new MermaidFlowchartNode(id, circle.Length > 0 ? circle : id, "circle");
        if (Unwrap("([", "])") is { } stadium) return new MermaidFlowchartNode(id, stadium.Length > 0 ? stadium : id, "rounded");
        if (Unwrap("[[", "]]") is { } sub) return new MermaidFlowchartNode(id, sub.Length > 0 ? sub : id, "rect");
        if (Unwrap("[", "]") is { } rect) return new MermaidFlowchartNode(id, rect.Length > 0 ? rect : id, "rect");
        if (Unwrap("(", ")") is { } rounded) return new MermaidFlowchartNode(id, rounded.Length > 0 ? rounded : id, "rounded");
        if (Unwrap("{", "}") is { } diamond) return new MermaidFlowchartNode(id, diamond.Length > 0 ? diamond : id, "diamond");

        return new MermaidFlowchartNode(id, cleaned, "rect");
    }

    private static MermaidSequenceDiagram? ParseSequence(IEnumerable<string> statements)
    {
        var participants = new List<string>();
        var aliases = new Dictionary<string, string>(StringComparer.Ordinal);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var messages = new List<MermaidSequenceMessage>();

        string ResolveParticipant(string id)
        {
            var display = aliases.TryGetValue(id, out var label) ? label : id;
            if (seen.Add(display)) participants.Add(display);
            return display;
        }

        foreach (var rawStatement in statements)
        {
            var statement = rawStatement.Trim();
            if (statement.Length == 0) continue;

            var participant = ParticipantPattern.Match(statement);
            if (participant.Success)
            {
                var id = participant.Groups[1].Value.Trim();
                var display = participant.Groups[2].Success ? participant.Groups[2].Value.Trim().Trim('"') : id;
                aliases[id] = display;
                if (seen.Add(display)) participants.Add(display);
                continue;
            }

            var message = SequenceMessagePattern.Match(statement);
            if (message.Success)
            {
                var from = ResolveParticipant(message.Groups[1].Value.Trim());
                var arrow = message.Groups[2].Value;
                var to = ResolveParticipant(message.Groups[4].Value.Trim());
                var label = message.Groups[5].Value.Trim();
                var dashed = arrow.StartsWith("--", StringComparison.Ordinal);
                messages.Add(new MermaidSequenceMessage(from, to, label, dashed));
            }
        }

        return participants.Count > 0 ? new MermaidSequenceDiagram(participants, messages) : null;
    }
}

internal sealed record MermaidFlowchartDiagram(
    string Direction,
    IReadOnlyList<MermaidFlowchartNode> Nodes,
    IReadOnlyList<MermaidFlowchartEdge> Edges) : MermaidDiagram;

internal sealed record MermaidSequenceDiagram(
    IReadOnlyList<string> Participants,
    IReadOnlyList<MermaidSequenceMessage> Messages) : MermaidDiagram;

/// <summary>A markdown file shown in a pane, as on macOS (`programa markdown open`): parsed with Markdig
/// and rendered with native WinUI 3 controls under the file's path, reloaded in place when the file changes
/// on disk, following the app theme. ```mermaid flowchart/sequence blocks render on a native WinUI Canvas
/// (with monospace code fallback for other diagram types), `:::compare` blocks show Before and After side by
/// side, and `> [!NOTE]` alerts are tinted callouts. Web links open in the browser, markdown links in a new
/// tab, other targets after asking.</summary>
public sealed partial class MarkdownPanel : Grid, IPanel
{
    private static readonly FontFamily MonoFont = new("Cascadia Mono, Consolas");
    private static readonly SolidColorBrush TransparentBrush = new(Colors.Transparent);
    private static readonly SolidColorBrush WhiteBrush = new(Colors.White);

    /// <summary>Largest prefix of the file that is read and rendered, as on macOS.</summary>
    internal const int MaxDisplayBytes = 2 * 1024 * 1024;
    private static readonly MarkdownPipeline Pipeline = new MarkdownPipelineBuilder().UseAdvancedExtensions().Build();
    private static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    private readonly Border _findBar;
    private readonly TextBox _findBox = new();
    private readonly TextBlock _findStatus = new();
    private readonly ScrollViewer _scroll;
    private readonly StackPanel _documentRoot = new() { Spacing = 10, Padding = new Thickness(24, 16, 24, 32), MaxWidth = 900, HorizontalAlignment = HorizontalAlignment.Left };
    private readonly List<Border> _renderedBlocks = [];
    private readonly FileSystemWatcher? _watcher;
    private readonly DispatcherQueueTimer _debounce;
    private MarkdownDocumentModel? _document;
    private IReadOnlyList<MarkdownFindMatch> _matches = [];
    private int _matchIndex = -1;
    private int _generation;
    private bool _disposed;

    private sealed record Palette(
        SolidColorBrush Background,
        SolidColorBrush Text,
        SolidColorBrush Muted,
        SolidColorBrush Border,
        SolidColorBrush CodeBackground,
        SolidColorBrush CodeText,
        SolidColorBrush Link,
        SolidColorBrush TableHeaderBackground,
        SolidColorBrush TableStripeBackground,
        SolidColorBrush CompareBeforeHeader,
        SolidColorBrush CompareAfterHeader,
        SolidColorBrush FindHighlightBorder,
        SolidColorBrush FindHighlightBackground,
        SolidColorBrush DiagramNodeFill,
        SolidColorBrush DiagramStroke,
        Color Blue,
        Color Green,
        Color Purple,
        Color Orange,
        Color Red,
        byte AlertTintAlpha);

    internal string FilePath { get; }
    public string Title => Path.GetFileName(FilePath);
    public string Glyph { get; } = char.ConvertFromUtf32(0xE8A5);
    public string? Tooltip => FilePath;
    /// <summary>A link to something other than the web was clicked: a local file or another scheme.</summary>
    internal event Action<MarkdownPanel, Uri>? LinkRequested;

    internal MarkdownPanel(string path)
    {
        FilePath = Path.GetFullPath(path);

        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        _findBar = BuildFindBar();
        Children.Add(_findBar);
        Grid.SetRow(_findBar, 0);

        _scroll = new ScrollViewer
        {
            Content = _documentRoot,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        };
        Children.Add(_scroll);
        Grid.SetRow(_scroll, 1);

        KeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.F && InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(CoreVirtualKeyStates.Down))
            {
                ShowFind();
                args.Handled = true;
            }
        };

        _debounce = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread().CreateTimer();
        _debounce.Interval = TimeSpan.FromMilliseconds(150);
        _debounce.IsRepeating = false;
        _debounce.Tick += (_, _) => ReloadAsync();

        if (Path.GetDirectoryName(FilePath) is { } folder && Directory.Exists(folder))
        {
            // Editors save by replacing the file, so renames count as changes too; a deletion shows
            // the file as unavailable until it comes back.
            _watcher = new FileSystemWatcher(folder, Path.GetFileName(FilePath)) { NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.FileName | NotifyFilters.Size };
            FileSystemEventHandler changed = (_, _) => DispatcherQueue.TryEnqueue(() => { _debounce.Stop(); _debounce.Start(); });
            _watcher.Changed += changed;
            _watcher.Created += changed;
            _watcher.Deleted += changed;
            _watcher.Renamed += (_, _) => DispatcherQueue.TryEnqueue(() => { _debounce.Stop(); _debounce.Start(); });
            _watcher.EnableRaisingEvents = true;
        }

        ActualThemeChanged += (_, _) => RenderDocument(preserveScroll: true);
        ReloadAsync();
    }

    private bool IsDark => ActualTheme == ElementTheme.Dark || (ActualTheme == ElementTheme.Default && Application.Current.RequestedTheme == ApplicationTheme.Dark);

    private Palette CurrentPalette() => IsDark
        ? new(
            Background: new SolidColorBrush(Color.FromArgb(255, 0x28, 0x2C, 0x34)),
            Text: new SolidColorBrush(Color.FromArgb(255, 0xE6, 0xE6, 0xE6)),
            Muted: new SolidColorBrush(Color.FromArgb(255, 0x9D, 0xA5, 0xB4)),
            Border: new SolidColorBrush(Color.FromArgb(255, 0x3E, 0x44, 0x51)),
            CodeBackground: new SolidColorBrush(Color.FromArgb(255, 0x2F, 0x34, 0x3F)),
            CodeText: new SolidColorBrush(Color.FromArgb(255, 0xE6, 0xE6, 0xE6)),
            Link: new SolidColorBrush(Color.FromArgb(255, 0x44, 0x93, 0xF8)),
            TableHeaderBackground: new SolidColorBrush(Color.FromArgb(255, 0x2F, 0x34, 0x3F)),
            TableStripeBackground: new SolidColorBrush(Color.FromArgb(18, 0xFF, 0xFF, 0xFF)),
            CompareBeforeHeader: new SolidColorBrush(Color.FromArgb(28, 0xFF, 0x45, 0x3A)),
            CompareAfterHeader: new SolidColorBrush(Color.FromArgb(28, 0x30, 0xD1, 0x58)),
            FindHighlightBorder: new SolidColorBrush(Color.FromArgb(255, 0x44, 0x93, 0xF8)),
            FindHighlightBackground: new SolidColorBrush(Color.FromArgb(40, 0x44, 0x93, 0xF8)),
            DiagramNodeFill: new SolidColorBrush(Color.FromArgb(255, 0x2F, 0x34, 0x3F)),
            DiagramStroke: new SolidColorBrush(Color.FromArgb(255, 0x9D, 0xA5, 0xB4)),
            Blue: Color.FromArgb(255, 0x0A, 0x84, 0xFF),
            Green: Color.FromArgb(255, 0x30, 0xD1, 0x58),
            Purple: Color.FromArgb(255, 0xBF, 0x5A, 0xF2),
            Orange: Color.FromArgb(255, 0xFF, 0x9F, 0x0A),
            Red: Color.FromArgb(255, 0xFF, 0x45, 0x3A),
            AlertTintAlpha: 31)
        : new(
            Background: new SolidColorBrush(Color.FromArgb(255, 0xFF, 0xFF, 0xFF)),
            Text: new SolidColorBrush(Color.FromArgb(255, 0x1F, 0x23, 0x28)),
            Muted: new SolidColorBrush(Color.FromArgb(255, 0x59, 0x63, 0x6E)),
            Border: new SolidColorBrush(Color.FromArgb(255, 0xD1, 0xD9, 0xE0)),
            CodeBackground: new SolidColorBrush(Color.FromArgb(255, 0xF6, 0xF8, 0xFA)),
            CodeText: new SolidColorBrush(Color.FromArgb(255, 0x1F, 0x23, 0x28)),
            Link: new SolidColorBrush(Color.FromArgb(255, 0x09, 0x69, 0xDA)),
            TableHeaderBackground: new SolidColorBrush(Color.FromArgb(255, 0xF6, 0xF8, 0xFA)),
            TableStripeBackground: new SolidColorBrush(Color.FromArgb(12, 0x00, 0x00, 0x00)),
            CompareBeforeHeader: new SolidColorBrush(Color.FromArgb(20, 0xFF, 0x3B, 0x30)),
            CompareAfterHeader: new SolidColorBrush(Color.FromArgb(20, 0x34, 0xC7, 0x59)),
            FindHighlightBorder: new SolidColorBrush(Color.FromArgb(255, 0x09, 0x69, 0xDA)),
            FindHighlightBackground: new SolidColorBrush(Color.FromArgb(30, 0x09, 0x69, 0xDA)),
            DiagramNodeFill: new SolidColorBrush(Color.FromArgb(255, 0xF6, 0xF8, 0xFA)),
            DiagramStroke: new SolidColorBrush(Color.FromArgb(255, 0x59, 0x63, 0x6E)),
            Blue: Color.FromArgb(255, 0x00, 0x7A, 0xFF),
            Green: Color.FromArgb(255, 0x34, 0xC7, 0x59),
            Purple: Color.FromArgb(255, 0xAF, 0x52, 0xDE),
            Orange: Color.FromArgb(255, 0xFF, 0x95, 0x00),
            Red: Color.FromArgb(255, 0xFF, 0x3B, 0x30),
            AlertTintAlpha: 20);

    private Border BuildFindBar()
    {
        _findBox.PlaceholderText = Localizer.Get("FindPlaceholder");
        _findBox.Width = 220;
        AutomationProperties.SetName(_findBox, Localizer.Get("FindPlaceholder"));
        _findBox.TextChanged += (_, _) => UpdateFind(scrollToMatch: true);
        _findBox.KeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Enter)
            {
                var shift = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(CoreVirtualKeyStates.Down);
                FindAgain(next: !shift);
                args.Handled = true;
            }
            else if (args.Key == VirtualKey.Escape)
            {
                CloseFind();
                args.Handled = true;
            }
        };

        _findStatus.VerticalAlignment = VerticalAlignment.Center;
        _findStatus.FontSize = 12;
        _findStatus.Opacity = 0.75;
        _findStatus.Margin = new Thickness(4, 0, 4, 0);
        AutomationProperties.SetLiveSetting(_findStatus, AutomationLiveSetting.Polite);

        var bar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, HorizontalAlignment = HorizontalAlignment.Right };
        bar.Children.Add(_findBox);
        bar.Children.Add(_findStatus);
        bar.Children.Add(FindButton("\uE70E", "FindPrevious", () => FindAgain(next: false)));
        bar.Children.Add(FindButton("\uE70D", "FindNext", () => FindAgain(next: true)));
        bar.Children.Add(FindButton("\uE711", "CloseFind", CloseFind));

        return new Border
        {
            Child = bar,
            Padding = new Thickness(12, 6, 12, 6),
            BorderThickness = new Thickness(0, 0, 0, 1),
            Visibility = Visibility.Collapsed,
        };
    }

    private static Button FindButton(string glyph, string labelKey, Action handler)
    {
        var button = new Button
        {
            Content = new FontIcon { Glyph = glyph, FontSize = 12 },
            Padding = new Thickness(8, 6, 8, 6),
            MinWidth = 34,
            MinHeight = 32,
        };
        var label = Localizer.Get(labelKey);
        AutomationProperties.SetName(button, label);
        ToolTipService.SetToolTip(button, label);
        button.Click += (_, _) => handler();
        return button;
    }

    /// <summary>Find in the page (macOS ⌘F): opens the native in-panel find bar.</summary>
    internal void ShowFind()
    {
        if (_disposed) return;
        _findBar.Visibility = Visibility.Visible;
        _findBox.Focus(FocusState.Programmatic);
        _findBox.SelectAll();
        if (_findBox.Text.Length > 0) UpdateFind(scrollToMatch: true);
    }

    internal void FindAgain(bool next)
    {
        if (_disposed) return;
        if (_findBar.Visibility != Visibility.Visible || _findBox.Text.Length == 0)
        {
            ShowFind();
            return;
        }
        if (_matches.Count == 0)
        {
            UpdateFind(scrollToMatch: true);
            return;
        }
        _matchIndex = (_matchIndex + (next ? 1 : -1) + _matches.Count) % _matches.Count;
        ApplyFindHighlight(scrollToMatch: true);
    }

    internal void CloseFind()
    {
        if (_disposed) return;
        _findBar.Visibility = Visibility.Collapsed;
        _matches = [];
        _matchIndex = -1;
        _findStatus.Text = string.Empty;
        ClearFindHighlights();
    }

    private void UpdateFind(bool scrollToMatch)
    {
        var query = _findBox.Text;
        if (_document is null || string.IsNullOrEmpty(query))
        {
            _matches = [];
            _matchIndex = -1;
            _findStatus.Text = string.Empty;
            ClearFindHighlights();
            return;
        }

        _matches = FindMatches(_document, query);
        if (_matches.Count == 0)
        {
            _matchIndex = -1;
            _findStatus.Text = Localizer.Get("FindNoMatches");
            ClearFindHighlights();
            if (FrameworkElementAutomationPeer.FromElement(_findStatus) is { } peer)
                peer.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
            return;
        }

        _matchIndex = _matchIndex >= 0 && _matchIndex < _matches.Count ? _matchIndex : 0;
        ApplyFindHighlight(scrollToMatch);
    }

    private void ClearFindHighlights()
    {
        foreach (var wrapper in _renderedBlocks)
        {
            wrapper.BorderBrush = TransparentBrush;
            wrapper.Background = TransparentBrush;
        }
    }

    private void ApplyFindHighlight(bool scrollToMatch)
    {
        ClearFindHighlights();
        if (_matchIndex < 0 || _matchIndex >= _matches.Count) return;
        _findStatus.Text = $"{_matchIndex + 1}/{_matches.Count}";
        var blockIndex = _matches[_matchIndex].BlockIndex;
        if (blockIndex < 0 || blockIndex >= _renderedBlocks.Count) return;
        var palette = CurrentPalette();
        var active = _renderedBlocks[blockIndex];
        active.BorderBrush = palette.FindHighlightBorder;
        active.Background = palette.FindHighlightBackground;
        if (scrollToMatch)
            active.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = 0.25, AnimationDesired = true });
    }

    private void OpenLink(string target)
    {
        if (ResolveLink(FilePath, target) is not { } uri) return;
        if (uri.Scheme is "http" or "https" or "mailto") _ = Launcher.LaunchUriAsync(uri);
        else LinkRequested?.Invoke(this, uri);
    }

    /// <summary>Reads and parses the file off the UI thread; only the newest read is shown.</summary>
    private async void ReloadAsync()
    {
        if (_disposed) return;
        var generation = ++_generation;
        var labels = MarkdownLabels.Localized();
        var path = FilePath;
        var document = await Task.Run(() => LoadDocument(path, labels));
        if (generation != _generation || _disposed) return;
        _document = document;
        RenderDocument(preserveScroll: true);
    }

    private void RenderDocument(bool preserveScroll)
    {
        if (_disposed || _document is not { } document) return;
        var palette = CurrentPalette();
        var labels = MarkdownLabels.Localized();
        var scrollOffset = preserveScroll ? _scroll.VerticalOffset : 0;

        Background = palette.Background;
        _findBar.Background = palette.CodeBackground;
        _findBar.BorderBrush = palette.Border;

        _documentRoot.Children.Clear();
        _renderedBlocks.Clear();

        if (document.IsUnavailable)
        {
            var unavailable = new StackPanel
            {
                Spacing = 6,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 64, 0, 0),
            };
            unavailable.Children.Add(new TextBlock
            {
                Text = labels.UnavailableTitle,
                FontSize = 18,
                FontWeight = FontWeights.SemiBold,
                Foreground = palette.Text,
                HorizontalAlignment = HorizontalAlignment.Center,
            });
            unavailable.Children.Add(new TextBlock
            {
                Text = document.FilePath ?? FilePath,
                FontFamily = MonoFont,
                FontSize = 12,
                Foreground = palette.Muted,
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = true,
                HorizontalAlignment = HorizontalAlignment.Center,
            });
            unavailable.Children.Add(new TextBlock
            {
                Text = labels.UnavailableMessage,
                FontSize = 12,
                Foreground = palette.Muted,
                TextWrapping = TextWrapping.Wrap,
                HorizontalAlignment = HorizontalAlignment.Center,
            });
            _documentRoot.Children.Add(unavailable);
            if (_findBar.Visibility == Visibility.Visible) UpdateFind(scrollToMatch: false);
            return;
        }

        _documentRoot.Children.Add(new TextBlock
        {
            Text = document.FilePath ?? FilePath,
            FontFamily = MonoFont,
            FontSize = 11,
            Foreground = palette.Muted,
            TextTrimming = TextTrimming.CharacterEllipsis,
            IsTextSelectionEnabled = true,
        });
        _documentRoot.Children.Add(new Border { Height = 1, Background = palette.Border, Margin = new Thickness(0, 0, 0, 6) });

        if (document.IsTruncated)
        {
            _documentRoot.Children.Add(new TextBlock
            {
                Text = $"\u26A0 {labels.Truncated}",
                FontSize = 12,
                Foreground = palette.Muted,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 0, 0, 4),
            });
        }

        foreach (var block in document.Blocks)
        {
            var wrapper = new Border
            {
                BorderThickness = new Thickness(1),
                BorderBrush = TransparentBrush,
                Background = TransparentBrush,
                CornerRadius = new CornerRadius(4),
                Padding = new Thickness(2),
                Child = RenderBlock(block, palette),
            };
            _renderedBlocks.Add(wrapper);
            _documentRoot.Children.Add(wrapper);
        }

        if (_findBar.Visibility == Visibility.Visible) UpdateFind(scrollToMatch: false);

        if (preserveScroll && scrollOffset > 0)
        {
            DispatcherQueue?.TryEnqueue(() => _scroll.ChangeView(null, scrollOffset, null, disableAnimation: true));
        }
    }

    private UIElement RenderBlock(MarkdownBlockNode block, Palette palette) => block switch
    {
        MarkdownHeadingNode heading => RenderHeading(heading, palette),
        MarkdownParagraphNode paragraph => RenderParagraph(paragraph, palette),
        MarkdownCodeNode code => RenderCodeBlock(code.Language, code.Code, palette),
        MarkdownMermaidNode mermaid => RenderMermaid(mermaid, palette),
        MarkdownAlertNode alert => RenderAlert(alert, palette),
        MarkdownQuoteNode quote => RenderQuote(quote, palette),
        MarkdownListNode list => RenderList(list, palette),
        MarkdownTableNode table => RenderTable(table, palette),
        MarkdownCompareNode compare => RenderCompare(compare, palette),
        MarkdownThematicBreakNode => new Border { Height = 1, Background = palette.Border, Margin = new Thickness(0, 8, 0, 8) },
        _ => new TextBlock { Text = string.Empty },
    };

    private UIElement RenderHeading(MarkdownHeadingNode heading, Palette palette)
    {
        var fontSize = heading.Level switch
        {
            1 => 26.0,
            2 => 21.0,
            3 => 17.0,
            4 => 15.0,
            5 => 13.5,
            _ => 12.5,
        };

        var rich = CreateRichTextBlock(heading.Inlines, palette, fontSize, FontWeights.SemiBold, heading.Level >= 6 ? palette.Muted : palette.Text);
        if (heading.Level <= 2)
        {
            var stack = new StackPanel { Spacing = 6, Margin = new Thickness(0, heading.Level == 1 ? 8 : 12, 0, 4) };
            stack.Children.Add(rich);
            stack.Children.Add(new Border { Height = 1, Background = palette.Border });
            return stack;
        }
        rich.Margin = new Thickness(0, 8, 0, 2);
        return rich;
    }

    private UIElement RenderParagraph(MarkdownParagraphNode paragraph, Palette palette)
    {
        if (paragraph.Inlines.Count == 1 && paragraph.Inlines[0] is MarkdownImageInline image)
            return RenderImage(image, palette);
        return CreateRichTextBlock(paragraph.Inlines, palette, 14, FontWeights.Normal, palette.Text);
    }

    private UIElement RenderImage(MarkdownImageInline image, Palette palette)
    {
        var uri = ResolveLink(FilePath, image.Target);
        var canLoad = uri is not null && ((uri.IsFile && File.Exists(uri.LocalPath)) || uri.Scheme is "http" or "https");
        if (!canLoad || uri is null)
        {
            return new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(image.Alt) ? image.Target : $"[{image.Alt}]",
                FontSize = 13,
                Foreground = palette.Muted,
                TextWrapping = TextWrapping.Wrap,
            };
        }

        var container = new StackPanel { Spacing = 4 };
        var img = new Image
        {
            Source = new BitmapImage(uri),
            Stretch = Stretch.Uniform,
            MaxHeight = 520,
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        if (!string.IsNullOrWhiteSpace(image.Alt)) AutomationProperties.SetName(img, image.Alt);
        img.ImageFailed += (_, _) =>
        {
            container.Children.Clear();
            container.Children.Add(new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(image.Alt) ? image.Target : $"[{image.Alt}]",
                FontSize = 13,
                Foreground = palette.Muted,
                TextWrapping = TextWrapping.Wrap,
            });
        };
        container.Children.Add(img);
        return container;
    }

    private RichTextBlock CreateRichTextBlock(IReadOnlyList<MarkdownInlineNode> inlines, Palette palette, double fontSize, Windows.UI.Text.FontWeight fontWeight, SolidColorBrush foreground)
    {
        var rich = new RichTextBlock
        {
            FontSize = fontSize,
            FontWeight = fontWeight,
            Foreground = foreground,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
            LineHeight = fontSize * 1.55,
        };
        var paragraph = new Paragraph();
        foreach (var inline in inlines) paragraph.Inlines.Add(BuildXamlInline(inline, palette, insideLink: false));
        rich.Blocks.Add(paragraph);
        return rich;
    }

    private XamlInline BuildXamlInline(MarkdownInlineNode node, Palette palette, bool insideLink)
    {
        Span Wrap(Span span, IReadOnlyList<MarkdownInlineNode> children, bool inLink)
        {
            foreach (var child in children) span.Inlines.Add(BuildXamlInline(child, palette, inLink));
            return span;
        }

        return node switch
        {
            MarkdownTextInline text => new Run { Text = text.Text },
            MarkdownCodeInline code => new Run { Text = code.Code, FontFamily = MonoFont, Foreground = palette.CodeText },
            MarkdownLineBreakInline { IsHard: true } => new LineBreak(),
            MarkdownLineBreakInline => new Run { Text = " " },
            MarkdownEmphasisInline { IsStrikethrough: true } strike => Wrap(new Span { TextDecorations = Windows.UI.Text.TextDecorations.Strikethrough }, strike.Children, insideLink),
            MarkdownEmphasisInline { IsBold: true, IsItalic: true } both => Wrap(new Bold { FontStyle = Windows.UI.Text.FontStyle.Italic }, both.Children, insideLink),
            MarkdownEmphasisInline { IsBold: true } bold => Wrap(new Bold(), bold.Children, insideLink),
            MarkdownEmphasisInline { IsItalic: true } italic => Wrap(new Italic(), italic.Children, insideLink),
            MarkdownEmphasisInline other => Wrap(new Span(), other.Children, insideLink),
            MarkdownLinkInline link when !insideLink => BuildHyperlink(link, palette),
            MarkdownLinkInline link => Wrap(new Span(), link.Children, insideLink: true),
            MarkdownImageInline image => new Run { Text = string.IsNullOrWhiteSpace(image.Alt) ? image.Target : image.Alt },
            _ => new Run { Text = string.Empty },
        };
    }

    private Hyperlink BuildHyperlink(MarkdownLinkInline link, Palette palette)
    {
        var hyperlink = new Hyperlink { Foreground = palette.Link };
        var target = link.Target;
        hyperlink.Click += (_, _) => OpenLink(target);
        if (link.Children.Count == 0) hyperlink.Inlines.Add(new Run { Text = target });
        else
        {
            foreach (var child in link.Children) hyperlink.Inlines.Add(BuildXamlInline(child, palette, insideLink: true));
        }
        return hyperlink;
    }

    private UIElement RenderCodeBlock(string language, string code, Palette palette)
    {
        var content = new StackPanel { Spacing = 0 };
        if (!string.IsNullOrWhiteSpace(language))
        {
            content.Children.Add(new Border
            {
                Padding = new Thickness(12, 4, 12, 4),
                BorderThickness = new Thickness(0, 0, 0, 1),
                BorderBrush = palette.Border,
                Child = new TextBlock
                {
                    Text = language,
                    FontFamily = MonoFont,
                    FontSize = 11,
                    Foreground = palette.Muted,
                },
            });
        }

        var codeView = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollMode = ScrollMode.Disabled,
            Content = new TextBlock
            {
                Text = code.TrimEnd('\r', '\n'),
                FontFamily = MonoFont,
                FontSize = 13,
                Foreground = palette.CodeText,
                Padding = new Thickness(14, 10, 14, 10),
                TextWrapping = TextWrapping.NoWrap,
                IsTextSelectionEnabled = true,
            },
        };
        content.Children.Add(codeView);

        return new Border
        {
            Background = palette.CodeBackground,
            BorderBrush = palette.Border,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(6),
            Child = content,
        };
    }

    private UIElement RenderQuote(MarkdownQuoteNode quote, Palette palette)
    {
        var body = new StackPanel { Spacing = 6, Padding = new Thickness(12, 2, 0, 2) };
        foreach (var child in quote.Children) body.Children.Add(RenderBlock(child, palette));
        return new Border
        {
            BorderThickness = new Thickness(3, 0, 0, 0),
            BorderBrush = palette.Border,
            Padding = new Thickness(0, 2, 0, 2),
            Child = body,
        };
    }

    private UIElement RenderAlert(MarkdownAlertNode alert, Palette palette)
    {
        var (accentColor, glyph, title) = alert.Kind switch
        {
            "TIP" => (palette.Green, "\uEA80", "Tip"),
            "IMPORTANT" => (palette.Purple, "\uE946", "Important"),
            "WARNING" => (palette.Orange, "\uE7BA", "Warning"),
            "CAUTION" => (palette.Red, "\uE783", "Caution"),
            _ => (palette.Blue, "\uE946", "Note"),
        };

        var accentBrush = new SolidColorBrush(accentColor);
        var tintBrush = new SolidColorBrush(Color.FromArgb(palette.AlertTintAlpha, accentColor.R, accentColor.G, accentColor.B));

        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        header.Children.Add(new FontIcon { Glyph = glyph, FontSize = 14, Foreground = accentBrush, VerticalAlignment = VerticalAlignment.Center });
        header.Children.Add(new TextBlock { Text = title, FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = accentBrush, VerticalAlignment = VerticalAlignment.Center });

        var content = new StackPanel { Spacing = 6, Padding = new Thickness(12, 10, 12, 10) };
        content.Children.Add(header);
        foreach (var child in alert.Children) content.Children.Add(RenderBlock(child, palette));

        var layout = new Grid();
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(3) });
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var bar = new Border { Background = accentBrush };
        layout.Children.Add(bar);
        Grid.SetColumn(bar, 0);
        layout.Children.Add(content);
        Grid.SetColumn(content, 1);

        return new Border
        {
            Background = tintBrush,
            CornerRadius = new CornerRadius(7),
            Child = layout,
        };
    }

    private UIElement RenderList(MarkdownListNode list, Palette palette)
    {
        var stack = new StackPanel { Spacing = 4, Margin = new Thickness(4, 0, 0, 0) };
        var index = list.StartIndex;
        foreach (var item in list.Items)
        {
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            UIElement marker;
            if (item.IsChecked is { } isChecked)
            {
                marker = new Border
                {
                    Width = 16,
                    Height = 16,
                    CornerRadius = new CornerRadius(3),
                    Margin = new Thickness(0, 3, 0, 0),
                    VerticalAlignment = VerticalAlignment.Top,
                    BorderThickness = new Thickness(1),
                    BorderBrush = isChecked ? new SolidColorBrush(palette.Blue) : palette.Border,
                    Background = isChecked ? new SolidColorBrush(palette.Blue) : TransparentBrush,
                    Child = isChecked ? new FontIcon { Glyph = "\uE73E", FontSize = 10, Foreground = WhiteBrush } : null,
                };
            }
            else
            {
                marker = new TextBlock
                {
                    Text = list.IsOrdered ? $"{index}." : "\u2022",
                    FontSize = 14,
                    Foreground = palette.Muted,
                    MinWidth = 18,
                    TextAlignment = list.IsOrdered ? TextAlignment.Right : TextAlignment.Center,
                    Margin = new Thickness(0, 1, 0, 0),
                };
            }

            row.Children.Add(marker);
            Grid.SetColumn(marker, 0);

            var body = new StackPanel { Spacing = 4 };
            foreach (var child in item.Children) body.Children.Add(RenderBlock(child, palette));
            row.Children.Add(body);
            Grid.SetColumn(body, 1);

            stack.Children.Add(row);
            index++;
        }
        return stack;
    }

    private UIElement RenderTable(MarkdownTableNode table, Palette palette)
    {
        var columnCount = table.Rows.Count == 0 ? 0 : table.Rows.Max(row => row.Cells.Count);
        if (columnCount == 0) return new Border();

        var grid = new Grid();
        for (var col = 0; col < columnCount; col++)
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        for (var rowIdx = 0; rowIdx < table.Rows.Count; rowIdx++)
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        for (var rowIdx = 0; rowIdx < table.Rows.Count; rowIdx++)
        {
            var row = table.Rows[rowIdx];
            var rowBg = row.IsHeader
                ? palette.TableHeaderBackground
                : (rowIdx % 2 == 0 ? palette.TableStripeBackground : TransparentBrush);

            for (var colIdx = 0; colIdx < columnCount; colIdx++)
            {
                var cell = colIdx < row.Cells.Count ? row.Cells[colIdx] : null;
                var alignment = colIdx < table.Alignments.Count ? table.Alignments[colIdx] : MarkdownTableAlignment.Left;
                var rich = CreateRichTextBlock(
                    cell?.Inlines ?? [],
                    palette,
                    13,
                    row.IsHeader ? FontWeights.SemiBold : FontWeights.Normal,
                    palette.Text);
                rich.TextAlignment = alignment switch
                {
                    MarkdownTableAlignment.Center => TextAlignment.Center,
                    MarkdownTableAlignment.Right => TextAlignment.Right,
                    _ => TextAlignment.Left,
                };

                var border = new Border
                {
                    Background = rowBg,
                    BorderBrush = palette.Border,
                    BorderThickness = new Thickness(colIdx == 0 ? 0 : 1, rowIdx == 0 ? 0 : 1, 0, 0),
                    Padding = new Thickness(10, 6, 10, 6),
                    Child = rich,
                };
                grid.Children.Add(border);
                Grid.SetRow(border, rowIdx);
                Grid.SetColumn(border, colIdx);
            }
        }

        return new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollMode = ScrollMode.Disabled,
            Content = new Border
            {
                BorderBrush = palette.Border,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(6),
                Child = grid,
            },
        };
    }

    private UIElement RenderCompare(MarkdownCompareNode node, Palette palette)
    {
        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var languageSuffix = node.Compare.Language.Length > 0 ? $" ({node.Compare.Language})" : string.Empty;
        var before = BuildCompareSide($"{node.BeforeLabel}{languageSuffix}", node.Compare.Before, palette.CompareBeforeHeader, palette);
        var after = BuildCompareSide($"{node.AfterLabel}{languageSuffix}", node.Compare.After, palette.CompareAfterHeader, palette);

        grid.Children.Add(before);
        Grid.SetColumn(before, 0);
        grid.Children.Add(after);
        Grid.SetColumn(after, 1);
        return grid;
    }

    private static Border BuildCompareSide(string title, string code, SolidColorBrush headerBackground, Palette palette)
    {
        var panel = new StackPanel { Spacing = 0 };
        panel.Children.Add(new Border
        {
            Background = headerBackground,
            BorderBrush = palette.Border,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(12, 6, 12, 6),
            Child = new TextBlock
            {
                Text = title,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = palette.Muted,
                TextTrimming = TextTrimming.CharacterEllipsis,
            },
        });
        panel.Children.Add(new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollMode = ScrollMode.Disabled,
            Content = new TextBlock
            {
                Text = code.TrimEnd('\r', '\n'),
                FontFamily = MonoFont,
                FontSize = 13,
                Foreground = palette.CodeText,
                Padding = new Thickness(12, 10, 12, 10),
                TextWrapping = TextWrapping.NoWrap,
                IsTextSelectionEnabled = true,
            },
        });

        return new Border
        {
            Background = palette.CodeBackground,
            BorderBrush = palette.Border,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(7),
            Child = panel,
        };
    }

    private UIElement RenderMermaid(MarkdownMermaidNode mermaid, Palette palette) => mermaid.Diagram switch
    {
        MermaidFlowchartDiagram flowchart => WrapDiagramCanvas(RenderFlowchartCanvas(flowchart, palette), palette),
        MermaidSequenceDiagram sequence => WrapDiagramCanvas(RenderSequenceCanvas(sequence, palette), palette),
        _ => RenderCodeBlock("mermaid", mermaid.Source, palette),
    };

    private static UIElement WrapDiagramCanvas(Canvas canvas, Palette palette) => new Border
    {
        Background = palette.Background,
        BorderBrush = palette.Border,
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(7),
        Padding = new Thickness(12),
        Child = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollMode = ScrollMode.Disabled,
            Content = canvas,
        },
    };

    private static Canvas RenderFlowchartCanvas(MermaidFlowchartDiagram diagram, Palette palette)
    {
        var horizontal = diagram.Direction is "LR" or "RL";
        var reversed = diagram.Direction is "RL" or "BT";

        // Assign each node to a topological layer while handling cycles safely.
        var incoming = diagram.Nodes.ToDictionary(node => node.Id, _ => 0, StringComparer.Ordinal);
        var outgoing = diagram.Nodes.ToDictionary(node => node.Id, _ => new List<string>(), StringComparer.Ordinal);
        foreach (var edge in diagram.Edges)
        {
            if (outgoing.TryGetValue(edge.From, out var targets) && incoming.ContainsKey(edge.To))
            {
                targets.Add(edge.To);
                incoming[edge.To]++;
            }
        }

        var depth = new Dictionary<string, int>(StringComparer.Ordinal);
        var queue = new Queue<string>();
        foreach (var node in diagram.Nodes)
        {
            if (incoming[node.Id] == 0)
            {
                depth[node.Id] = 0;
                queue.Enqueue(node.Id);
            }
        }
        if (queue.Count == 0 && diagram.Nodes.Count > 0)
        {
            depth[diagram.Nodes[0].Id] = 0;
            queue.Enqueue(diagram.Nodes[0].Id);
        }

        var relaxCount = 0;
        var maxRelax = Math.Max(16, diagram.Nodes.Count * (diagram.Edges.Count + 1));
        while (queue.Count > 0 && relaxCount++ < maxRelax)
        {
            var current = queue.Dequeue();
            var nextLayer = depth[current] + 1;
            foreach (var target in outgoing[current])
            {
                if (!depth.TryGetValue(target, out var existing) || nextLayer > existing)
                {
                    depth[target] = Math.Min(nextLayer, diagram.Nodes.Count - 1);
                    queue.Enqueue(target);
                }
            }
        }
        foreach (var node in diagram.Nodes) depth.TryAdd(node.Id, 0);

        var maxLayer = depth.Values.DefaultIfEmpty(0).Max();
        var layers = Enumerable.Range(0, maxLayer + 1).Select(_ => new List<MermaidFlowchartNode>()).ToList();
        foreach (var node in diagram.Nodes)
        {
            var layer = reversed ? maxLayer - depth[node.Id] : depth[node.Id];
            layers[layer].Add(node);
        }

        const double nodeWidth = 148;
        const double nodeHeight = 44;
        const double gapX = 48;
        const double gapY = 44;
        const double margin = 20;

        var rects = new Dictionary<string, Rect>(StringComparer.Ordinal);
        var maxCrossCount = layers.Max(layer => layer.Count);
        var canvasWidth = horizontal
            ? margin * 2 + layers.Count * nodeWidth + Math.Max(0, layers.Count - 1) * gapX
            : margin * 2 + maxCrossCount * nodeWidth + Math.Max(0, maxCrossCount - 1) * gapX;
        var canvasHeight = horizontal
            ? margin * 2 + maxCrossCount * nodeHeight + Math.Max(0, maxCrossCount - 1) * gapY
            : margin * 2 + layers.Count * nodeHeight + Math.Max(0, layers.Count - 1) * gapY;

        for (var layerIndex = 0; layerIndex < layers.Count; layerIndex++)
        {
            var layer = layers[layerIndex];
            if (horizontal)
            {
                var x = margin + layerIndex * (nodeWidth + gapX);
                var totalHeight = layer.Count * nodeHeight + Math.Max(0, layer.Count - 1) * gapY;
                var startY = (canvasHeight - totalHeight) / 2.0;
                for (var i = 0; i < layer.Count; i++)
                    rects[layer[i].Id] = new Rect(x, startY + i * (nodeHeight + gapY), nodeWidth, nodeHeight);
            }
            else
            {
                var y = margin + layerIndex * (nodeHeight + gapY);
                var totalWidth = layer.Count * nodeWidth + Math.Max(0, layer.Count - 1) * gapX;
                var startX = (canvasWidth - totalWidth) / 2.0;
                for (var i = 0; i < layer.Count; i++)
                    rects[layer[i].Id] = new Rect(startX + i * (nodeWidth + gapX), y, nodeWidth, nodeHeight);
            }
        }

        var canvas = new Canvas { Width = canvasWidth, Height = canvasHeight };

        // Draw edges first so node shapes sit cleanly on top.
        foreach (var edge in diagram.Edges)
        {
            if (!rects.TryGetValue(edge.From, out var fromRect) || !rects.TryGetValue(edge.To, out var toRect)) continue;
            var (start, end) = ConnectRects(fromRect, toRect, horizontal);
            DrawArrow(canvas, start, end, edge.Dashed, palette.DiagramStroke);

            if (!string.IsNullOrWhiteSpace(edge.Label))
            {
                var midX = (start.X + end.X) / 2.0;
                var midY = (start.Y + end.Y) / 2.0;
                var labelBox = new Border
                {
                    Background = palette.Background,
                    BorderBrush = palette.Border,
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(3),
                    Padding = new Thickness(4, 1, 4, 1),
                    Child = new TextBlock { Text = edge.Label, FontSize = 11, Foreground = palette.Muted },
                };
                Canvas.SetLeft(labelBox, Math.Max(2, midX - 28));
                Canvas.SetTop(labelBox, Math.Max(2, midY - 10));
                canvas.Children.Add(labelBox);
            }
        }

        foreach (var node in diagram.Nodes)
        {
            var rect = rects[node.Id];
            UIElement element;
            if (node.Shape == "diamond")
            {
                var diamond = new Grid { Width = rect.Width, Height = rect.Height };
                diamond.Children.Add(new ShapePolygon
                {
                    Points = new PointCollection
                    {
                        new Point(rect.Width / 2.0, 0),
                        new Point(rect.Width, rect.Height / 2.0),
                        new Point(rect.Width / 2.0, rect.Height),
                        new Point(0, rect.Height / 2.0),
                    },
                    Fill = palette.DiagramNodeFill,
                    Stroke = palette.DiagramStroke,
                    StrokeThickness = 1.5,
                });
                diamond.Children.Add(new TextBlock
                {
                    Text = node.Label,
                    FontSize = 12,
                    Foreground = palette.Text,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    Margin = new Thickness(18, 4, 18, 4),
                });
                element = diamond;
            }
            else
            {
                var radius = node.Shape switch
                {
                    "circle" => rect.Height / 2.0,
                    "rounded" => 12.0,
                    _ => 5.0,
                };
                element = new Border
                {
                    Width = rect.Width,
                    Height = rect.Height,
                    Background = palette.DiagramNodeFill,
                    BorderBrush = palette.DiagramStroke,
                    BorderThickness = new Thickness(1.5),
                    CornerRadius = new CornerRadius(radius),
                    Padding = new Thickness(8, 4, 8, 4),
                    Child = new TextBlock
                    {
                        Text = node.Label,
                        FontSize = 12,
                        Foreground = palette.Text,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center,
                        TextTrimming = TextTrimming.CharacterEllipsis,
                    },
                };
            }

            Canvas.SetLeft(element, rect.X);
            Canvas.SetTop(element, rect.Y);
            canvas.Children.Add(element);
        }

        return canvas;
    }

    private static (Point Start, Point End) ConnectRects(Rect from, Rect to, bool horizontal)
    {
        var fromCenter = new Point(from.X + from.Width / 2.0, from.Y + from.Height / 2.0);
        var toCenter = new Point(to.X + to.Width / 2.0, to.Y + to.Height / 2.0);

        if (horizontal)
        {
            if (toCenter.X >= fromCenter.X)
                return (new Point(from.X + from.Width, fromCenter.Y), new Point(to.X, toCenter.Y));
            return (new Point(from.X, fromCenter.Y), new Point(to.X + to.Width, toCenter.Y));
        }

        if (toCenter.Y >= fromCenter.Y)
            return (new Point(fromCenter.X, from.Y + from.Height), new Point(toCenter.X, to.Y));
        return (new Point(fromCenter.X, from.Y), new Point(toCenter.X, to.Y + to.Height));
    }

    private static Canvas RenderSequenceCanvas(MermaidSequenceDiagram diagram, Palette palette)
    {
        const double boxWidth = 124;
        const double boxHeight = 34;
        const double colSpacing = 160;
        const double rowHeight = 46;
        const double margin = 20;

        var count = diagram.Participants.Count;
        var canvasWidth = margin * 2 + Math.Max(0, count - 1) * colSpacing + boxWidth;
        var lifelineTop = margin + boxHeight;
        var lifelineBottom = lifelineTop + Math.Max(1, diagram.Messages.Count) * rowHeight + 24;
        var canvasHeight = lifelineBottom + margin;

        var canvas = new Canvas { Width = canvasWidth, Height = canvasHeight };
        var centerX = new Dictionary<string, double>(StringComparer.Ordinal);

        for (var i = 0; i < count; i++)
        {
            var participant = diagram.Participants[i];
            var x = margin + i * colSpacing;
            var midX = x + boxWidth / 2.0;
            centerX[participant] = midX;

            var lifeline = new ShapeLine
            {
                X1 = midX,
                Y1 = lifelineTop,
                X2 = midX,
                Y2 = lifelineBottom,
                Stroke = palette.Border,
                StrokeThickness = 1.2,
                StrokeDashArray = new DoubleCollection { 4, 4 },
            };
            canvas.Children.Add(lifeline);

            var box = new Border
            {
                Width = boxWidth,
                Height = boxHeight,
                Background = palette.DiagramNodeFill,
                BorderBrush = palette.DiagramStroke,
                BorderThickness = new Thickness(1.5),
                CornerRadius = new CornerRadius(5),
                Padding = new Thickness(8, 4, 8, 4),
                Child = new TextBlock
                {
                    Text = participant,
                    FontSize = 12,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = palette.Text,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                },
            };
            Canvas.SetLeft(box, x);
            Canvas.SetTop(box, margin);
            canvas.Children.Add(box);
        }

        for (var i = 0; i < diagram.Messages.Count; i++)
        {
            var message = diagram.Messages[i];
            if (!centerX.TryGetValue(message.From, out var fromX) || !centerX.TryGetValue(message.To, out var toX)) continue;
            var y = lifelineTop + 28 + i * rowHeight;

            if (Math.Abs(fromX - toX) < 1.0)
            {
                var loopRight = fromX + 36;
                var loopBottom = y + 18;
                canvas.Children.Add(new ShapeLine { X1 = fromX, Y1 = y, X2 = loopRight, Y2 = y, Stroke = palette.DiagramStroke, StrokeThickness = 1.5 });
                canvas.Children.Add(new ShapeLine { X1 = loopRight, Y1 = y, X2 = loopRight, Y2 = loopBottom, Stroke = palette.DiagramStroke, StrokeThickness = 1.5 });
                DrawArrow(canvas, new Point(loopRight, loopBottom), new Point(fromX, loopBottom), message.Dashed, palette.DiagramStroke);
            }
            else
            {
                DrawArrow(canvas, new Point(fromX, y), new Point(toX, y), message.Dashed, palette.DiagramStroke);
            }

            if (!string.IsNullOrWhiteSpace(message.Label))
            {
                var label = new TextBlock
                {
                    Text = message.Label,
                    FontSize = 11,
                    Foreground = palette.Text,
                };
                var labelX = Math.Min(fromX, toX) + 8;
                Canvas.SetLeft(label, labelX);
                Canvas.SetTop(label, y - 18);
                canvas.Children.Add(label);
            }
        }

        return canvas;
    }

    private static void DrawArrow(Canvas canvas, Point start, Point end, bool dashed, Brush stroke)
    {
        var line = new ShapeLine
        {
            X1 = start.X,
            Y1 = start.Y,
            X2 = end.X,
            Y2 = end.Y,
            Stroke = stroke,
            StrokeThickness = 1.5,
        };
        if (dashed) line.StrokeDashArray = new DoubleCollection { 5, 3 };
        canvas.Children.Add(line);

        var dx = end.X - start.X;
        var dy = end.Y - start.Y;
        var length = Math.Sqrt(dx * dx + dy * dy);
        if (length < 0.01) return;

        var ux = dx / length;
        var uy = dy / length;
        const double headLength = 8.0;
        const double headWidth = 4.5;
        var left = new Point(end.X - ux * headLength - uy * headWidth, end.Y - uy * headLength + ux * headWidth);
        var right = new Point(end.X - ux * headLength + uy * headWidth, end.Y - uy * headLength - ux * headWidth);

        canvas.Children.Add(new ShapePolygon
        {
            Points = new PointCollection { end, left, right },
            Fill = stroke,
        });
    }

    /// <summary>Loads a markdown file from disk into a native document model (the first 2 MB), or returns
    /// an unavailable model when it cannot be read.</summary>
    internal static MarkdownDocumentModel LoadDocument(string path, MarkdownLabels labels)
    {
        if (Read(path) is not { } content)
        {
            return new MarkdownDocumentModel(
                FilePath: path,
                IsUnavailable: true,
                IsTruncated: false,
                Blocks: [],
                HasMermaid: false,
                PlainText: $"{labels.UnavailableTitle}\n{path}\n{labels.UnavailableMessage}");
        }

        var parsed = BuildDocument(content.Text, labels);
        var prefix = content.Truncated ? $"{path}\n{labels.Truncated}\n" : $"{path}\n";
        return parsed with
        {
            FilePath = path,
            IsTruncated = content.Truncated,
            PlainText = prefix + parsed.PlainText,
        };
    }

    /// <summary>Parses GitHub-flavored markdown via Markdig into the native block/inline AST model.</summary>
    internal static MarkdownDocumentModel BuildDocument(string markdown, MarkdownLabels labels)
    {
        var document = Markdown.Parse(markdown, Pipeline);
        var hasMermaid = false;
        var blocks = ConvertBlocks(document, labels, ref hasMermaid);
        var plainText = string.Join("\n", blocks.Select(ExtractBlockPlainText).Where(text => text.Length > 0));
        return new MarkdownDocumentModel(
            FilePath: null,
            IsUnavailable: false,
            IsTruncated: false,
            Blocks: blocks,
            HasMermaid: hasMermaid,
            PlainText: plainText);
    }

    /// <summary>Resolves a markdown link relative to <paramref name="filePath"/> into a file:// URI, keeps
    /// web/mailto/external URIs, and rejects unsafe schemes (javascript:, data:, about:).</summary>
    internal static Uri? ResolveLink(string filePath, string target)
    {
        var trimmed = target.Trim();
        if (trimmed.Length == 0 || trimmed.StartsWith('#')) return null;

        try
        {
            if (Uri.TryCreate(trimmed, UriKind.Absolute, out var absolute))
            {
                var scheme = absolute.Scheme.ToLowerInvariant();
                if (scheme is "javascript" or "data" or "about") return null;
                return absolute;
            }

            var cut = trimmed.IndexOfAny(['#', '?']);
            var pathPart = cut >= 0 ? trimmed[..cut] : trimmed;
            if (pathPart.Length == 0) return null;

            var unescaped = Uri.UnescapeDataString(pathPart).Replace('/', Path.DirectorySeparatorChar);
            var fullFilePath = Path.GetFullPath(filePath);
            var baseDirectory = unescaped.StartsWith(Path.DirectorySeparatorChar)
                ? Path.GetPathRoot(fullFilePath) ?? string.Empty
                : Path.GetDirectoryName(fullFilePath) ?? string.Empty;
            var combined = Path.GetFullPath(Path.Combine(baseDirectory, unescaped.TrimStart(Path.DirectorySeparatorChar)));
            return new Uri(combined);
        }
        catch (Exception error) when (error is ArgumentException or NotSupportedException or PathTooLongException or UriFormatException)
        {
            return null;
        }
    }

    /// <summary>Finds all case-insensitive occurrences of <paramref name="query"/> across top-level blocks.</summary>
    internal static IReadOnlyList<MarkdownFindMatch> FindMatches(MarkdownDocumentModel document, string query)
    {
        if (string.IsNullOrEmpty(query) || document.IsUnavailable) return [];
        var matches = new List<MarkdownFindMatch>();
        for (var blockIndex = 0; blockIndex < document.Blocks.Count; blockIndex++)
        {
            var text = ExtractBlockPlainText(document.Blocks[blockIndex]);
            var offset = 0;
            while (offset <= text.Length - query.Length)
            {
                var found = text.IndexOf(query, offset, StringComparison.OrdinalIgnoreCase);
                if (found < 0) break;
                matches.Add(new MarkdownFindMatch(blockIndex, found, query.Length));
                offset = found + query.Length;
            }
        }
        return matches;
    }

    private static List<MarkdownBlockNode> ConvertBlocks(ContainerBlock container, MarkdownLabels labels, ref bool hasMermaid)
    {
        var result = new List<MarkdownBlockNode>();
        foreach (var child in container)
            ConvertSingleBlock(child, labels, result, ref hasMermaid);
        return result;
    }

    private static void ConvertSingleBlock(Block child, MarkdownLabels labels, List<MarkdownBlockNode> result, ref bool hasMermaid)
    {
        switch (child)
        {
            case HeadingBlock heading:
            {
                var inlines = ConvertInlines(heading.Inline);
                result.Add(new MarkdownHeadingNode(heading.Level, inlines, PlainTextOf(inlines)));
                break;
            }
            case ParagraphBlock paragraph:
            {
                var inlines = ConvertInlines(paragraph.Inline);
                if (inlines.Count > 0) result.Add(new MarkdownParagraphNode(inlines, PlainTextOf(inlines)));
                break;
            }
            case FencedCodeBlock fenced when IsMermaid(fenced):
            {
                hasMermaid = true;
                var source = fenced.Lines.ToString();
                result.Add(new MarkdownMermaidNode(source, MermaidDiagram.Parse(source)));
                break;
            }
            case FencedCodeBlock fenced:
                result.Add(new MarkdownCodeNode(fenced.Info ?? string.Empty, fenced.Lines.ToString()));
                break;
            case CodeBlock code:
                result.Add(new MarkdownCodeNode(string.Empty, code.Lines.ToString()));
                break;
            case CustomContainer custom:
            {
                if (Compare(custom) is { } compare)
                {
                    result.Add(new MarkdownCompareNode(compare, labels.Before, labels.After));
                }
                else
                {
                    result.AddRange(ConvertBlocks(custom, labels, ref hasMermaid));
                }
                break;
            }
            case AlertBlock alert:
            {
                var kind = NormalizeAlertKind(alert.Kind.ToString());
                result.Add(new MarkdownAlertNode(kind, ConvertBlocks(alert, labels, ref hasMermaid)));
                break;
            }
            case QuoteBlock quote:
            {
                if (TryConvertQuoteAsAlert(quote, labels, ref hasMermaid) is { } promotedAlert)
                    result.Add(promotedAlert);
                else
                    result.Add(new MarkdownQuoteNode(ConvertBlocks(quote, labels, ref hasMermaid)));
                break;
            }
            case ListBlock list:
            {
                var start = int.TryParse(list.OrderedStart, out var parsedStart) ? parsedStart : 1;
                var items = new List<MarkdownListItemNode>();
                foreach (var listChild in list)
                {
                    if (listChild is ListItemBlock listItem)
                        items.Add(ConvertListItem(listItem, labels, ref hasMermaid));
                }
                result.Add(new MarkdownListNode(list.IsOrdered, start, items));
                break;
            }
            case Table table:
                result.Add(ConvertTable(table));
                break;
            case ThematicBreakBlock:
                result.Add(new MarkdownThematicBreakNode());
                break;
            case HtmlBlock:
                // Raw HTML / <script> blocks are intentionally not executed or rendered as HTML.
                break;
            case ContainerBlock nested:
                result.AddRange(ConvertBlocks(nested, labels, ref hasMermaid));
                break;
        }
    }

    private static string NormalizeAlertKind(string raw) => raw.Trim().ToUpperInvariant() switch
    {
        "TIP" => "TIP",
        "IMPORTANT" => "IMPORTANT",
        "WARNING" => "WARNING",
        "CAUTION" => "CAUTION",
        _ => "NOTE",
    };

    private static MarkdownAlertNode? TryConvertQuoteAsAlert(QuoteBlock quote, MarkdownLabels labels, ref bool hasMermaid)
    {
        if (quote.Count == 0 || quote[0] is not ParagraphBlock firstParagraph) return null;
        var inlines = ConvertInlines(firstParagraph.Inline);
        if (inlines.Count == 0 || inlines[0] is not MarkdownTextInline firstText) return null;
        var match = Regex.Match(firstText.Text.TrimStart(), @"^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*", RegexOptions.IgnoreCase);
        if (!match.Success) return null;

        var kind = NormalizeAlertKind(match.Groups[1].Value);
        var children = new List<MarkdownBlockNode>();
        var remainder = firstText.Text.TrimStart()[match.Length..];
        var adjustedInlines = new List<MarkdownInlineNode>();
        if (remainder.Length > 0) adjustedInlines.Add(new MarkdownTextInline(remainder));
        var startIndex = 1;
        if (adjustedInlines.Count == 0 && inlines.Count > 1 && inlines[1] is MarkdownLineBreakInline) startIndex = 2;
        for (var i = startIndex; i < inlines.Count; i++) adjustedInlines.Add(inlines[i]);
        if (adjustedInlines.Count > 0) children.Add(new MarkdownParagraphNode(adjustedInlines, PlainTextOf(adjustedInlines)));

        for (var i = 1; i < quote.Count; i++)
            ConvertSingleBlock(quote[i], labels, children, ref hasMermaid);
        return new MarkdownAlertNode(kind, children);
    }

    private static MarkdownListItemNode ConvertListItem(ListItemBlock listItem, MarkdownLabels labels, ref bool hasMermaid)
    {
        bool? isChecked = null;
        var children = new List<MarkdownBlockNode>();
        var firstParagraphHandled = false;

        foreach (var child in listItem)
        {
            if (!firstParagraphHandled && child is ParagraphBlock paragraph)
            {
                firstParagraphHandled = true;
                var inlines = ConvertInlines(paragraph.Inline, out var taskChecked);
                if (taskChecked is not null) isChecked = taskChecked;
                if (inlines.Count > 0) children.Add(new MarkdownParagraphNode(inlines, PlainTextOf(inlines)));
                continue;
            }

            ConvertSingleBlock(child, labels, children, ref hasMermaid);
        }

        return new MarkdownListItemNode(isChecked, children);
    }

    private static MarkdownTableNode ConvertTable(Table table)
    {
        var alignments = table.ColumnDefinitions.Select(column => column.Alignment switch
        {
            TableColumnAlign.Center => MarkdownTableAlignment.Center,
            TableColumnAlign.Right => MarkdownTableAlignment.Right,
            _ => MarkdownTableAlignment.Left,
        }).ToList();

        var rows = new List<MarkdownTableRowNode>();
        foreach (var child in table)
        {
            if (child is not TableRow row) continue;
            var cells = new List<MarkdownTableCellNode>();
            foreach (var cellChild in row)
            {
                if (cellChild is not TableCell cell) continue;
                var inlines = new List<MarkdownInlineNode>();
                foreach (var block in cell.Descendants<LeafBlock>())
                {
                    if (inlines.Count > 0) inlines.Add(new MarkdownLineBreakInline(IsHard: true));
                    inlines.AddRange(ConvertInlines(block.Inline));
                }
                cells.Add(new MarkdownTableCellNode(inlines, PlainTextOf(inlines)));
            }
            rows.Add(new MarkdownTableRowNode(row.IsHeader, cells));
        }

        return new MarkdownTableNode(alignments, rows);
    }

    private static List<MarkdownInlineNode> ConvertInlines(ContainerInline? container) =>
        ConvertInlines(container, out _);

    private static List<MarkdownInlineNode> ConvertInlines(ContainerInline? container, out bool? taskChecked)
    {
        taskChecked = null;
        var result = new List<MarkdownInlineNode>();
        if (container is null) return result;

        var skipLeadingSpaceAfterTask = false;
        foreach (var child in container)
        {
            if (child is TaskList task && taskChecked is null && result.Count == 0)
            {
                taskChecked = task.Checked;
                skipLeadingSpaceAfterTask = true;
                continue;
            }

            if (skipLeadingSpaceAfterTask)
            {
                skipLeadingSpaceAfterTask = false;
                if (child is LiteralInline literal)
                {
                    var trimmed = literal.Content.ToString().TrimStart(' ');
                    if (trimmed.Length > 0) result.Add(new MarkdownTextInline(trimmed));
                    continue;
                }
            }

            if (ConvertInline(child) is { } converted) result.Add(converted);
        }

        return result;
    }

    private static MarkdownInlineNode? ConvertInline(MarkdownInline inline) => inline switch
    {
        LiteralInline literal => new MarkdownTextInline(literal.Content.ToString()),
        CodeInline code => new MarkdownCodeInline(code.Content),
        LineBreakInline lineBreak => new MarkdownLineBreakInline(lineBreak.IsHard),
        HtmlEntityInline entity => new MarkdownTextInline(entity.Transcoded.ToString()),
        EmphasisInline { DelimiterChar: '~' } strike => new MarkdownEmphasisInline(false, false, true, ConvertInlines(strike)),
        EmphasisInline emphasis => new MarkdownEmphasisInline(
            IsBold: emphasis.DelimiterCount >= 2,
            IsItalic: emphasis.DelimiterCount == 1 || emphasis.DelimiterCount >= 3,
            IsStrikethrough: false,
            Children: ConvertInlines(emphasis)),
        LinkInline { IsImage: true } image => new MarkdownImageInline(image.Url ?? string.Empty, PlainTextOf(ConvertInlines(image))),
        LinkInline link => new MarkdownLinkInline(link.Url ?? string.Empty, ConvertInlines(link)),
        AutolinkInline autolink => new MarkdownLinkInline(
            autolink.IsEmail ? $"mailto:{autolink.Url}" : autolink.Url,
            [new MarkdownTextInline(autolink.Url)]),
        HtmlInline => null,
        ContainerInline container => new MarkdownEmphasisInline(false, false, false, ConvertInlines(container)),
        _ => null,
    };

    private static string PlainTextOf(IReadOnlyList<MarkdownInlineNode> inlines)
    {
        var sb = new StringBuilder();
        foreach (var inline in inlines) AppendInlinePlainText(sb, inline);
        return sb.ToString();
    }

    private static void AppendInlinePlainText(StringBuilder sb, MarkdownInlineNode inline)
    {
        switch (inline)
        {
            case MarkdownTextInline text: sb.Append(text.Text); break;
            case MarkdownCodeInline code: sb.Append(code.Code); break;
            case MarkdownLineBreakInline { IsHard: true }: sb.Append('\n'); break;
            case MarkdownLineBreakInline: sb.Append(' '); break;
            case MarkdownEmphasisInline emphasis:
                foreach (var child in emphasis.Children) AppendInlinePlainText(sb, child);
                break;
            case MarkdownLinkInline link:
                foreach (var child in link.Children) AppendInlinePlainText(sb, child);
                break;
            case MarkdownImageInline image: sb.Append(image.Alt); break;
        }
    }

    private static string ExtractBlockPlainText(MarkdownBlockNode block) => block switch
    {
        MarkdownHeadingNode heading => heading.PlainText,
        MarkdownParagraphNode paragraph => paragraph.PlainText,
        MarkdownCodeNode code => code.Code,
        MarkdownMermaidNode mermaid => mermaid.Source,
        MarkdownQuoteNode quote => string.Join("\n", quote.Children.Select(ExtractBlockPlainText)),
        MarkdownAlertNode alert => $"{alert.Kind}\n{string.Join("\n", alert.Children.Select(ExtractBlockPlainText))}",
        MarkdownListNode list => string.Join("\n", list.Items.Select(item => string.Join("\n", item.Children.Select(ExtractBlockPlainText)))),
        MarkdownTableNode table => string.Join("\n", table.Rows.Select(row => string.Join(" ", row.Cells.Select(cell => cell.PlainText)))),
        MarkdownCompareNode compare => $"{compare.BeforeLabel}\n{compare.Compare.Before}\n{compare.AfterLabel}\n{compare.Compare.After}",
        _ => string.Empty,
    };

    /// <summary>The first <paramref name="maxBytes"/> of the file as text, as macOS reads it: UTF-8 (a cut
    /// inside a character drops it), else Latin-1, which takes any byte. UTF-16 files with a byte order
    /// mark (PowerShell's Out-File) read too. Null when the file cannot be read.</summary>
    internal static (string Text, bool Truncated)? Read(string path, int maxBytes = MaxDisplayBytes)
    {
        byte[] bytes;
        try
        {
            using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            bytes = new byte[(int)Math.Min(file.Length, maxBytes + 1L)];
            bytes = bytes[..file.ReadAtLeast(bytes, bytes.Length, throwOnEndOfStream: false)];
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
        var truncated = bytes.Length > maxBytes;
        var data = truncated ? bytes[..maxBytes] : bytes;
        if (data is [0xFF, 0xFE, ..]) return (Encoding.Unicode.GetString(data, 2, (data.Length - 2) & ~1), truncated);
        if (data is [0xFE, 0xFF, ..]) return (Encoding.BigEndianUnicode.GetString(data, 2, (data.Length - 2) & ~1), truncated);
        var start = data is [0xEF, 0xBB, 0xBF, ..] ? 3 : 0;
        for (var trim = 0; trim <= (truncated ? 3 : 0) && data.Length - start - trim >= 0; trim++)
        {
            try { return (StrictUtf8.GetString(data, start, data.Length - start - trim), truncated); }
            catch (DecoderFallbackException) { }
        }
        return (Encoding.Latin1.GetString(data), truncated);
    }

    /// <summary>A fenced block whose language is mermaid, in any case, as on macOS.</summary>
    internal static bool IsMermaid(Block block) => block is FencedCodeBlock { Info: { } info } && info.Equals("mermaid", StringComparison.OrdinalIgnoreCase);

    /// <summary>A closed `:::compare` block with exactly two fenced code blocks (other lines are ignored).
    /// A fence labeled `before` or `after` after its language takes that side; otherwise the first is
    /// Before. Null for anything else, which renders as ordinary markdown.</summary>
    internal static MarkdownCompare? Compare(CustomContainer block)
    {
        if (!string.Equals(block.Info, "compare", StringComparison.OrdinalIgnoreCase) || block.ClosingFencedCharCount == 0) return null;
        var fences = block.OfType<FencedCodeBlock>().ToList();
        if (fences.Count != 2) return null;
        static string Label(FencedCodeBlock fence) => (fence.Arguments ?? string.Empty).Split(' ', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault()?.ToLowerInvariant() ?? string.Empty;
        var before = fences.FirstOrDefault(fence => Label(fence) == "before") ?? fences[0];
        var after = fences.FirstOrDefault(fence => Label(fence) == "after") ?? fences[1];
        return new(before.Info is { Length: > 0 } language ? language : after.Info ?? string.Empty, before.Lines.ToString(), after.Lines.ToString());
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _debounce.Stop();
        _watcher?.Dispose();
        _documentRoot.Children.Clear();
        _renderedBlocks.Clear();
    }
}
