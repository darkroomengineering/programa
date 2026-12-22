using System.Text;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Windows.System;

namespace Programa.Tests;

[TestClass]
public sealed class KeyEncodingTests
{
    private static string Encode(VirtualKey key, bool ctrl = false, bool alt = false, bool shift = false, bool kitty = false) =>
        Encoding.ASCII.GetString(TerminalView.EncodeKey(key, ctrl, alt, shift, appCursor: false, kitty) ?? []);

    [TestMethod]
    public void LegacyModeKeepsXtermBytes()
    {
        Assert.AreEqual("\r", Encode(VirtualKey.Enter, shift: true));
        Assert.AreEqual("\x03", Encode(VirtualKey.C, ctrl: true));
        Assert.AreEqual("\x1b", Encode(VirtualKey.Escape));
        Assert.AreEqual("\x1b[Z", Encode(VirtualKey.Tab, shift: true));
    }

    [TestMethod]
    public void KittyDisambiguateUsesCsiU()
    {
        // Shift+Enter must stay distinct from Enter: agents insert a newline instead of submitting.
        Assert.AreEqual("\x1b[13;2u", Encode(VirtualKey.Enter, shift: true, kitty: true));
        Assert.AreEqual("\r", Encode(VirtualKey.Enter, kitty: true));
        Assert.AreEqual("\x1b[27u", Encode(VirtualKey.Escape, kitty: true));
        Assert.AreEqual("\x1b[99;5u", Encode(VirtualKey.C, ctrl: true, kitty: true));
        Assert.AreEqual("\x1b[97;6u", Encode(VirtualKey.A, ctrl: true, shift: true, kitty: true));
        Assert.AreEqual("\x1b[98;3u", Encode(VirtualKey.B, alt: true, kitty: true));
        Assert.AreEqual("\x1b[9;2u", Encode(VirtualKey.Tab, shift: true, kitty: true));
        Assert.AreEqual("\x1b[127;5u", Encode(VirtualKey.Back, ctrl: true, kitty: true));
        // Arrows keep their legacy CSI form; plain text is left to the text box.
        Assert.AreEqual("\x1b[1;5A", Encode(VirtualKey.Up, ctrl: true, kitty: true));
        Assert.AreEqual("", Encode(VirtualKey.A, kitty: true));
    }

    [TestMethod]
    public void TextBoxCopiesOfKeysAlreadySentAreDropped()
    {
        var pending = new Queue<uint>(['k', 'e', 'y']);
        // The text box reports late: two keys at once, then the third.
        Assert.AreEqual("", TerminalView.WithoutKeyEchoes("ke", pending));
        Assert.AreEqual("", TerminalView.WithoutKeyEchoes("y", pending));
        // Text no key sent goes through whole.
        Assert.AreEqual("hello", TerminalView.WithoutKeyEchoes("hello", pending));
        pending.Enqueue('n');
        Assert.AreEqual("é", TerminalView.WithoutKeyEchoes("né", pending));
        // A key the text box never reported does not double the next one.
        pending.Enqueue('a');
        pending.Enqueue('b');
        Assert.AreEqual("", TerminalView.WithoutKeyEchoes("b", pending));
        Assert.AreEqual(0, pending.Count);
    }

    [TestMethod]
    public void AKeyTheTextBoxNeverReportedSwallowsNoLaterText()
    {
        var pending = new Queue<uint>(['a']);
        // At the next key event the text box is still empty, so no copy of the key is coming.
        Assert.AreEqual("", TerminalView.WithoutKeyEchoes("", pending));
        Assert.AreEqual("apple", TerminalView.WithoutKeyEchoes("apple", pending));
        for (var key = 0; key < 1000; key++)
        {
            Assert.AreEqual("", TerminalView.WithoutKeyEchoes("", pending));
            pending.Enqueue('x');
        }
        Assert.AreEqual(1, pending.Count);
    }
}

[TestClass]
public sealed class LinkTests
{
    [TestMethod]
    public void UrlsAreFoundUnderTheClickWithoutTrailingPunctuation()
    {
        const string text = "See https://example.com/a?b=1. Or (https://en.wikipedia.org/wiki/Rust_(language)) now";
        Assert.AreEqual((4, 28, "https://example.com/a?b=1"), TerminalView.UrlAt(text, 10));
        Assert.AreEqual((4, 28, "https://example.com/a?b=1"), TerminalView.UrlAt(text, 28));
        Assert.IsNull(TerminalView.UrlAt(text, 29));
        Assert.AreEqual("https://en.wikipedia.org/wiki/Rust_(language)", TerminalView.UrlAt(text, 40)?.Uri);
        Assert.IsNull(TerminalView.UrlAt(text, 0));
        Assert.IsNull(TerminalView.UrlAt("no links here", 3));
    }
}
