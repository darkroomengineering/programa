using System.Text;
using System.Text.RegularExpressions;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Programa;

/// <summary>Links, as Ghostty opens them with ⌘-click on macOS: Ctrl+click opens a URL, file path or
/// an OSC 8 hyperlink, and holding Ctrl over one underlines it and shows the hand cursor.</summary>
public sealed partial class TerminalView
{
    private static readonly Regex UrlPattern = new(@"\b(?:https?|file)://[^\s<>""'`]+", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    private static readonly Regex PathPattern = new(@"""(?<path>[^""]+)""|'(?<path>[^']+)'|(?<path>[^\s<>""'`|]+)");
    internal event Action<string, Uri>? FileLinkRequested;
    /// <summary>The link Ctrl is hovering: its row, first and last column, and URI.</summary>
    private (int Row, int Start, int End, string Uri)? _hoverLink;

    private static string TrimUrlMatch(string raw)
    {
        var value = raw.TrimEnd('.', ',', ';', ':', '!', '?', '\'', '"', ']', '}');
        // A closing parenthesis belongs to the URL only when it opened one, as in Wikipedia links.
        while (value.EndsWith(')') && value.Count(c => c == '(') < value.Count(c => c == ')'))
            value = value[..^1].TrimEnd('.', ',', ';', ':', '!', '?');
        return value;
    }

    // Hover never probes the filesystem. Resolve relative paths against the shell only on click.
    private static IEnumerable<(int Index, string Value)> Links(string text)
    {
        foreach (Match match in UrlPattern.Matches(text))
            yield return (match.Index, TrimUrlMatch(match.Value));

        foreach (Match match in PathPattern.Matches(text))
        {
            var token = match.Groups["path"];
            var value = token.Index == match.Index ? TrimUrlMatch(token.Value.TrimStart('(', '[', '{')) : token.Value;
            if (value.Contains("://") || value.Length == 0) continue;
            if (!Path.HasExtension(value) && !value.Contains('\\') && !value.Contains('/')) continue;
            yield return (token.Index + token.Value.IndexOf(value, StringComparison.Ordinal), value);
        }
    }

    /// <summary>The URL or path in <paramref name="text"/> covering <paramref name="column"/>, without the
    /// punctuation that usually ends a sentence after it.</summary>
    internal static (int Start, int End, string Uri)? UrlAt(string text, int column)
    {
        foreach (var (index, value) in Links(text))
        {
            if (column >= index && column < index + value.Length)
                return (index, index + value.Length - 1, value);
        }
        return null;
    }

    /// <summary>The URL in <paramref name="text"/> covering terminal <paramref name="column"/>,
    /// mapping each UTF-16 code unit back to its terminal cell's start and end columns so surrogate
    /// pairs, combining marks, and wide grapheme clusters never shift URL hit-testing.</summary>
    internal static (int Start, int End, string Uri)? UrlAt(
        string text,
        IReadOnlyList<int> charToStartColumn,
        IReadOnlyList<int> charToEndColumn,
        int column)
    {
        if (charToStartColumn.Count != text.Length || charToEndColumn.Count != text.Length) return null;
        foreach (var (index, value) in Links(text))
        {
            if (value.Length == 0) continue;
            var startColumn = charToStartColumn[index];
            var endColumn = charToEndColumn[index + value.Length - 1];
            if (column >= startColumn && column <= endColumn)
                return (startColumn, endColumn, value);
        }
        return null;
    }

    /// <summary>Reconstructs one viewport row while preserving multi-codepoint grapheme clusters
    /// and wide-character spans, then finds any plain URL covering <paramref name="column"/>.</summary>
    internal static (int Start, int End, string Uri)? UrlInRow(
        IReadOnlyList<TerminalCell> cells,
        int row,
        int columns,
        int column)
    {
        if (columns <= 0 || column < 0 || column >= columns) return null;
        var rowCells = new TerminalCell?[columns];
        foreach (var cell in cells)
            if (cell.Row == row && cell.Column >= 0 && cell.Column < columns)
                rowCells[cell.Column] = cell;

        var text = new StringBuilder(columns);
        var charToStartColumn = new List<int>(columns);
        var charToEndColumn = new List<int>(columns);
        for (var col = 0; col < columns; col++)
        {
            var cell = rowCells[col];
            // Wide-character spacer cells are covered by the preceding wide cell's column span.
            if (cell is { Width: 0 }) continue;
            if (cell is { Text.Length: > 0 })
            {
                var endColumn = Math.Min(columns - 1, col + Math.Max(cell.Width, 1) - 1);
                text.Append(cell.Text);
                for (var i = 0; i < cell.Text.Length; i++)
                {
                    charToStartColumn.Add(col);
                    charToEndColumn.Add(endColumn);
                }
            }
            else
            {
                text.Append(' ');
                charToStartColumn.Add(col);
                charToEndColumn.Add(col);
            }
        }
        return UrlAt(text.ToString(), charToStartColumn, charToEndColumn, column);
    }

    /// <summary>The link at a visible cell: its OSC 8 hyperlink, else a URL in the row's text.</summary>
    private (int Row, int Start, int End, string Uri)? LinkAt(nuint column, nuint row)
    {
        if (_session is not { } session) return null;
        TerminalSnapshot? snapshot;
        lock (_snapshotGate) snapshot = _snapshot;
        if (snapshot is null || (int)row >= snapshot.Rows || (int)column >= snapshot.Columns) return null;
        if (NativeTerminal.LinkAt(session, column, row) is { Length: > 0 } uri)
        {
            // The run of cells around this one that carry the same link.
            var start = (int)column;
            var end = (int)column;
            while (start > 0 && NativeTerminal.LinkAt(session, (nuint)(start - 1), row) == uri) start--;
            while (end + 1 < snapshot.Columns && NativeTerminal.LinkAt(session, (nuint)(end + 1), row) == uri) end++;
            return ((int)row, start, end, uri);
        }
        return UrlInRow(snapshot.Cells, (int)row, snapshot.Columns, (int)column) is { } url
            ? ((int)row, url.Start, url.End, url.Uri)
            : null;
    }

    /// <summary>Ctrl+left click on a link opens it; true when it did.</summary>
    private bool OpenLinkOnClick(PointerRoutedEventArgs args, nuint column, nuint row)
    {
        if (!args.KeyModifiers.HasFlag(VirtualKeyModifiers.Control) || LinkAt(column, row) is not { } link) return false;
        if (!Uri.TryCreate(link.Uri, UriKind.Absolute, out var uri))
        {
            // The terminal starts in the user's home when no working directory was supplied.
            var directory = WorkingDirectory ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            try { uri = new Uri(Path.GetFullPath(link.Uri, directory)); }
            catch (Exception error) when (error is ArgumentException or NotSupportedException or PathTooLongException or UriFormatException)
            {
                return false;
            }
        }
        if (uri.IsFile) FileLinkRequested?.Invoke(SurfaceId, uri);
        else if (uri.Scheme is "http" or "https" or "mailto") _ = Launcher.LaunchUriAsync(uri);
        args.Handled = true;
        return true;
    }

    /// <summary>Underlines the link under the pointer while Ctrl is held, with the hand cursor.</summary>
    private void UpdateHoverLink(PointerRoutedEventArgs args, nuint column, nuint row)
    {
        var hover = args.KeyModifiers.HasFlag(VirtualKeyModifiers.Control) ? LinkAt(column, row) : null;
        if (hover == _hoverLink) return;
        _hoverLink = hover;
        ApplyPointerCursor();
        _canvas.Invalidate();
    }

    /// <summary>The shape the program last asked for with OSC 22 (core's <c>pointer_shape</c> numbers); the I-beam until it asks.</summary>
    private uint _pointerShape = uint.MaxValue;

    /// <summary>The hand over a Ctrl-hovered link, else the program's pointer shape, as Ghostty shows it.</summary>
    private void ApplyPointerCursor() =>
        ProtectedCursor = InputSystemCursor.Create(_hoverLink is not null ? InputSystemCursorShape.Hand : CursorShape(_pointerShape));

    /// <summary>The Windows cursor for an OSC 22 shape, following macOS's choices where Windows has one.</summary>
    internal static InputSystemCursorShape CursorShape(uint shape) => shape switch
    {
        1 => InputSystemCursorShape.Arrow,
        2 => InputSystemCursorShape.Hand,
        3 => InputSystemCursorShape.Cross,
        4 => InputSystemCursorShape.SizeAll,
        5 => InputSystemCursorShape.UniversalNo,
        6 => InputSystemCursorShape.Help,
        7 => InputSystemCursorShape.Wait,
        8 => InputSystemCursorShape.AppStarting,
        9 => InputSystemCursorShape.SizeWestEast,
        10 => InputSystemCursorShape.SizeNorthSouth,
        11 => InputSystemCursorShape.SizeNortheastSouthwest,
        12 => InputSystemCursorShape.SizeNorthwestSoutheast,
        _ => InputSystemCursorShape.IBeam,
    };

    private bool InHoverLink(TerminalCell cell) =>
        _hoverLink is { } link && cell.Row == link.Row && cell.Column >= link.Start && cell.Column <= link.End;
}
