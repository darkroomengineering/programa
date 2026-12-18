using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>The phone's styled live screen: how a terminal snapshot becomes palette entries and runs, what is left
/// out, and how it goes on the wire.</summary>
[TestClass]
public sealed class LiveTerminalStyleTests
{
    private static readonly Guid Surface = Guid.Parse("0A1B2C3D-4E5F-4061-8273-8495A6B7C8D9");
    private static readonly TerminalColor White = new(0xEE, 0xEE, 0xEE, 255);
    private static readonly TerminalColor Black = new(0x10, 0x10, 0x10, 255);
    private static readonly TerminalColor Red = new(0xCC, 0x22, 0x11, 255);

    private static TerminalCell Cell(int column, int row, string text, TerminalColor? fg = null, TerminalColor? bg = null,
        bool bold = false, bool dim = false, int width = 1) =>
        new(column, row, text, width, fg ?? White, fg is not null, bg ?? Black, bg is not null, false, bold, false, false, false, false, dim);

    /// <summary>A screen of <paramref name="columns"/> by <paramref name="rows"/> blank cells with <paramref name="cells"/> on it.</summary>
    private static TerminalSnapshot Screen(int columns, int rows, TerminalCursor cursor, params TerminalCell[] cells)
    {
        var grid = new Dictionary<(int, int), TerminalCell>();
        for (var row = 0; row < rows; row++)
            for (var column = 0; column < columns; column++) grid[(row, column)] = Cell(column, row, " ");
        foreach (var cell in cells) grid[(cell.Row, cell.Column)] = cell;
        var ordered = grid.OrderBy(pair => pair.Key.Item1).ThenBy(pair => pair.Key.Item2).Select(pair => pair.Value).ToList();
        return new TerminalSnapshot(1, columns, rows, 0, cursor, null, ordered, false);
    }

    private static TerminalCell[] Word(int column, int row, string text, TerminalColor? fg = null, bool bold = false) =>
        text.Select((c, i) => Cell(column + i, row, c.ToString(), fg, bold: bold)).ToArray();

    [TestMethod]
    public void GroupsCellsIntoStyledRunsAgainstTheDefaultColors()
    {
        var snapshot = Screen(20, 4, new TerminalCursor(5, 1, true),
            [.. Word(0, 0, "ls"), .. Word(3, 0, "-la"), .. Word(0, 1, "ERROR", Red, bold: true), .. Word(8, 1, "x"),
             Cell(0, 2, " ", bg: Red), Cell(2, 2, "界", width: 2), Cell(3, 2, "", width: 0), Cell(4, 2, "!", dim: true)]);
        var styled = LiveTerminalStyle.From(snapshot, White, Black, altScreen: false)!;

        Assert.AreEqual("#EEEEEE", styled.Fg);
        Assert.AreEqual("#101010", styled.Bg);
        Assert.IsFalse(styled.AltScreen);
        Assert.AreEqual(new LiveTerminalStyledScreen.Style(null, null, 0), styled.Palette[0]);
        // Default-style words keep the blank between them in one run.
        CollectionAssert.AreEqual(new[] { new LiveTerminalStyledScreen.Run("ls -la", 0) }, styled.Lines[0].ToArray());
        var error = styled.Palette[styled.Lines[1][0].S];
        Assert.AreEqual(new LiveTerminalStyledScreen.Style("#CC2211", null, LiveTerminalStyledScreen.Bold), error);
        Assert.AreEqual("ERROR", styled.Lines[1][0].T);
        // Text after a gap in another style starts at its column.
        Assert.AreEqual(new LiveTerminalStyledScreen.Run("x", 0, 8), styled.Lines[1][1]);
        // A colored blank is kept; a wide glyph says its width; faint text has its own style.
        var third = styled.Lines[2];
        Assert.AreEqual(new LiveTerminalStyledScreen.Style(null, "#CC2211", 0), styled.Palette[third[0].S]);
        Assert.AreEqual(new LiveTerminalStyledScreen.Run("界", 0, 2, 2), third[1]);
        Assert.AreEqual(LiveTerminalStyledScreen.Faint, styled.Palette[third[2].S].Flags);
        Assert.IsNull(third[2].C);
        // The empty row below the content is kept only up to the cursor's row; here the cursor is on row 1.
        Assert.AreEqual(3, styled.Lines.Count);
        Assert.AreEqual(new LiveTerminalStyledScreen.Point(1, 5), styled.Cursor);
    }

    [TestMethod]
    public void ExplicitColorsEqualToTheDefaultsInheritThem()
    {
        var snapshot = Screen(4, 1, new TerminalCursor(0, 0, false), Cell(0, 0, "a", White, Black));
        var styled = LiveTerminalStyle.From(snapshot, White, Black, altScreen: true)!;
        Assert.AreEqual(1, styled.Palette.Count);
        Assert.IsTrue(styled.AltScreen);
        Assert.IsNull(styled.Cursor);
    }

    [TestMethod]
    public void RevealsHiddenCharacters()
    {
        var snapshot = Screen(4, 1, new TerminalCursor(0, 0, true), Cell(0, 0, "a\u200Bb"));
        var run = LiveTerminalStyle.From(snapshot, White, Black, false)!.Lines[0][0];
        Assert.AreEqual("a⟨U+200B⟩b", run.T);
        Assert.AreEqual(1, run.W);
    }

    [TestMethod]
    public void SendsNothingWhileScrolledBackOrTooBig()
    {
        var snapshot = Screen(10, 3, new TerminalCursor(0, 0, true), Word(0, 0, "hello"));
        Assert.IsNull(LiveTerminalStyle.From(snapshot with { DisplayOffset = 4 }, White, Black, false));
        Assert.IsNull(LiveTerminalStyle.From(snapshot, White, Black, false, maximumEstimatedBytes: 100));
        // Over budget, the oldest lines go first.
        var tall = Screen(10, 3, new TerminalCursor(0, 2, true), [.. Word(0, 0, "one"), .. Word(0, 1, "two"), .. Word(0, 2, "three")]);
        var trimmed = LiveTerminalStyle.From(tall, White, Black, false, maximumEstimatedBytes: 48 + 256 + (4 + 6 + 28) + (4 + 10 + 28))!;
        Assert.AreEqual(2, trimmed.Lines.Count);
        Assert.AreEqual("two", trimmed.Lines[0][0].T);
        Assert.AreEqual(new LiveTerminalStyledScreen.Point(1, 0), trimmed.Cursor);
    }

    [TestMethod]
    public void AnUnchangedStyledScreenIsNotSentAgain()
    {
        var snapshot = Screen(10, 2, new TerminalCursor(0, 1, true), Word(0, 0, "hi", Red));
        LiveTerminalFrame Frame() => new LiveTerminalFrame.Screen(new LiveTerminalScreen(Surface, "pwsh", "hi", 10, 2,
            LiveTerminalStyle.From(snapshot, White, Black, false)));
        var stream = new LiveTerminalStream(null);
        var start = DateTimeOffset.UnixEpoch;
        Assert.IsNotNull(stream.Next(Frame(), start));
        Assert.IsNull(stream.Next(Frame(), start + TimeSpan.FromSeconds(1)));
    }

    [TestMethod]
    public void EncodesTheStyledScreenAsSwiftDoes()
    {
        var snapshot = Screen(10, 2, new TerminalCursor(3, 0, true), [.. Word(0, 0, "hi", Red), .. Word(5, 0, "yo")]);
        var styled = LiveTerminalStyle.From(snapshot, White, Black, false);
        var frame = JsonNode.Parse(CompanionWire.Encode(CompanionWire.Frame(new LiveTerminalFrame.Screen(
            new LiveTerminalScreen(Surface, "pwsh", "hi   yo", 10, 2, styled)))))!;
        var node = frame["screen"]!["_0"]!["styled"]!;
        Assert.AreEqual("#EEEEEE", node["fg"]!.GetValue<string>());
        Assert.IsFalse(node["altScreen"]!.GetValue<bool>());
        Assert.AreEqual(3, node["cursor"]!["column"]!.GetValue<int>());
        Assert.IsTrue(node["cursor"]!["visible"]!.GetValue<bool>());
        Assert.AreEqual(0, node["palette"]![0]!["flags"]!.GetValue<int>());
        Assert.IsNull(node["palette"]![0]!["fg"]);
        Assert.AreEqual("#CC2211", node["palette"]![1]!["fg"]!.GetValue<string>());
        var first = node["lines"]![0]![0]!;
        Assert.AreEqual("hi", first["t"]!.GetValue<string>());
        Assert.AreEqual(1, first["s"]!.GetValue<int>());
        Assert.IsNull(first["c"]);
        Assert.AreEqual(5, node["lines"]![0]![1]!["c"]!.GetValue<int>());
        // A screen without colors leaves the field out, as an older Mac does.
        var plain = JsonNode.Parse(CompanionWire.Encode(CompanionWire.Frame(new LiveTerminalFrame.Screen(new LiveTerminalScreen(Surface, "pwsh", "x", 1, 1)))))!;
        Assert.IsNull(plain["screen"]!["_0"]!["styled"]);
    }
}
