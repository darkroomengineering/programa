using System.Globalization;
using System.Text;

namespace Programa;

/// <summary>The phone's styled copy of a terminal's screen (LiveTerminalStyledScreen): colors as "#RRGGBB", where
/// null means the screen's own <see cref="Fg"/> or <see cref="Bg"/>, attributes as <see cref="Style.Flags"/>, and
/// each line as runs of one style. The phone draws it in place of the plain text, which is still sent.</summary>
internal sealed record LiveTerminalStyledScreen(
    string? Fg, string? Bg, bool AltScreen, LiveTerminalStyledScreen.Point? Cursor,
    IReadOnlyList<LiveTerminalStyledScreen.Style> Palette, IReadOnlyList<IReadOnlyList<LiveTerminalStyledScreen.Run>> Lines)
{
    internal const int Bold = 1, Faint = 2, Italic = 4, Underline = 8, Inverse = 16, Strikethrough = 32;

    internal sealed record Style(string? Fg, string? Bg, int Flags);

    /// <summary>Text <paramref name="T"/> in palette entry <paramref name="S"/>; <paramref name="C"/> is its column
    /// when blank cells come before it, and <paramref name="W"/> its width in cells when that differs from its
    /// character count.</summary>
    internal sealed record Run(string T, int S, int? C = null, int? W = null);

    /// <summary>The cursor, as a line of <see cref="Lines"/> and a column.</summary>
    internal sealed record Point(int Row, int Column);

    // The lists compare by content, so an unchanged screen is not sent to the phone again.
    public bool Equals(LiveTerminalStyledScreen? other) =>
        other is not null && Fg == other.Fg && Bg == other.Bg && AltScreen == other.AltScreen && Cursor == other.Cursor &&
        Palette.SequenceEqual(other.Palette) && Lines.Count == other.Lines.Count &&
        Lines.Zip(other.Lines).All(pair => pair.First.SequenceEqual(pair.Second));

    public override int GetHashCode() => HashCode.Combine(Fg, Bg, AltScreen, Cursor, Palette.Count, Lines.Count);
}

internal static class LiveTerminalStyle
{
    /// <summary>Lines the phone gets at most, and the estimated size a frame keeps under, as macOS.</summary>
    internal const int MaximumLines = 120, MaximumEstimatedBytes = 110 * 1024;

    /// <summary>The styled screen of <paramref name="snapshot"/>, or null when there is none to send: the view is
    /// scrolled back (the plain text is always the bottom of the screen), or the screen does not fit a frame.
    /// <paramref name="foreground"/> and <paramref name="background"/> are the terminal's default colors.</summary>
    internal static LiveTerminalStyledScreen? From(TerminalSnapshot snapshot, TerminalColor foreground, TerminalColor background,
        bool altScreen, int maximumEstimatedBytes = MaximumEstimatedBytes)
    {
        if (snapshot.Rows <= 0 || snapshot.DisplayOffset != 0) return null;
        var palette = new List<LiveTerminalStyledScreen.Style> { new(null, null, 0) };
        var indexes = new Dictionary<LiveTerminalStyledScreen.Style, int> { [palette[0]] = 0 };
        var rows = new List<RowBuilder>(snapshot.Rows);
        for (var row = 0; row < snapshot.Rows; row++) rows.Add(new RowBuilder());
        foreach (var cell in snapshot.Cells)
        {
            if (cell.Row < 0 || cell.Row >= snapshot.Rows || cell.Width == 0) continue;
            var style = StyleOf(cell, foreground, background);
            var blank = string.IsNullOrEmpty(cell.Text) || cell.Text == " ";
            // A blank cell in the default style is the background; it is only kept between text of that style.
            if (blank && style.Fg is null && style.Bg is null && style.Flags == 0) continue;
            if (!indexes.TryGetValue(style, out var index))
            {
                index = palette.Count;
                palette.Add(style);
                indexes[style] = index;
            }
            rows[cell.Row].Add(cell.Column, blank ? " " : cell.Text, Math.Max(1, (int)cell.Width), index);
        }

        var lines = rows.Select(builder => (IReadOnlyList<LiveTerminalStyledScreen.Run>)builder.Runs()).ToList();
        var cursor = snapshot.Cursor;
        // Rows below the cursor that hold nothing are left out, as macOS does.
        var keep = cursor.Visible ? Math.Min(Math.Max(cursor.Row + 1, 1), snapshot.Rows) : 0;
        while (lines.Count > keep && lines[^1].Count == 0) lines.RemoveAt(lines.Count - 1);
        var dropped = 0;
        if (lines.Count > MaximumLines)
        {
            dropped = lines.Count - MaximumLines;
            lines.RemoveRange(0, dropped);
        }
        var estimated = palette.Count * 48 + 256 + lines.Sum(Estimate);
        while (estimated > maximumEstimatedBytes && lines.Count > 1)
        {
            estimated -= Estimate(lines[0]);
            lines.RemoveAt(0);
            dropped++;
        }
        if (estimated > maximumEstimatedBytes) return null;
        var cursorLine = cursor.Row - dropped;
        var point = cursor.Visible && cursorLine >= 0 && cursorLine < lines.Count
            ? new LiveTerminalStyledScreen.Point(cursorLine, Math.Max(0, cursor.Column)) : null;
        return new LiveTerminalStyledScreen(Hex(foreground), Hex(background), altScreen, point, palette, lines);
    }

    internal static string Hex(TerminalColor color) => $"#{color.R:X2}{color.G:X2}{color.B:X2}";

    private static int Estimate(IReadOnlyList<LiveTerminalStyledScreen.Run> line) =>
        4 + line.Sum(run => Encoding.UTF8.GetByteCount(run.T) * 2 + 28);

    private static LiveTerminalStyledScreen.Style StyleOf(TerminalCell cell, TerminalColor foreground, TerminalColor background)
    {
        // The snapshot has already swapped the colors of inverse cells, so Inverse is never set.
        var flags = (cell.Bold ? LiveTerminalStyledScreen.Bold : 0) | (cell.Dim ? LiveTerminalStyledScreen.Faint : 0) |
            (cell.Italic ? LiveTerminalStyledScreen.Italic : 0) | (cell.Underline || cell.Undercurl ? LiveTerminalStyledScreen.Underline : 0) |
            (cell.Strikethrough ? LiveTerminalStyledScreen.Strikethrough : 0);
        string? Color(bool isExplicit, TerminalColor value, TerminalColor fallback) =>
            isExplicit && (value.R, value.G, value.B) != (fallback.R, fallback.G, fallback.B) ? Hex(value) : null;
        return new LiveTerminalStyledScreen.Style(Color(cell.ExplicitForeground, cell.Foreground, foreground),
            Color(cell.ExplicitBackground, cell.Background, background), flags);
    }

    /// <summary>One line's runs, built cell by cell in column order.</summary>
    private sealed class RowBuilder
    {
        private readonly List<LiveTerminalStyledScreen.Run> _runs = [];
        private readonly StringBuilder _text = new();
        private int _style = -1, _start, _width, _next;

        internal void Add(int column, string text, int width, int style)
        {
            var gap = column - _next;
            if (_style == style && gap >= 0 && (gap == 0 || style == 0))
            {
                // Default-style text keeps the blanks between its words in one run.
                _text.Append(' ', gap).Append(text);
                _width += gap + width;
            }
            else
            {
                Flush();
                _style = style;
                _start = column;
                _text.Append(text);
                _width = width;
            }
            _next = column + width;
        }

        internal List<LiveTerminalStyledScreen.Run> Runs()
        {
            Flush();
            return _runs;
        }

        private void Flush()
        {
            if (_style < 0) return;
            var shown = GlobalChatDiffs.Revealed(_text.ToString(), 2048);
            var expected = _runs.Count == 0 ? 0 : _runEnd;
            var count = new StringInfo(shown).LengthInTextElements;
            _runs.Add(new LiveTerminalStyledScreen.Run(shown, _style, _start > expected ? _start : null, _width != count ? _width : null));
            _runEnd = _start + _width;
            _text.Clear();
            _style = -1;
        }

        private int _runEnd;
    }
}
