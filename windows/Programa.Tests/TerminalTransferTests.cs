using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class TerminalTransferTests
{
    [TestMethod]
    public void APlainPathIsTypedAsItIs() =>
        Assert.AreEqual(@"C:\src\app\main.rs", TerminalTransfer.Quote(@"C:\src\app\main.rs"));

    [TestMethod]
    public void APathWithSpacesOrShellCharactersIsDoubleQuoted()
    {
        Assert.AreEqual(@"""C:\Users\Ana Ruiz\Desktop\shot.png""", TerminalTransfer.Quote(@"C:\Users\Ana Ruiz\Desktop\shot.png"));
        Assert.AreEqual(@"""C:\work\a&b (1)\x.txt""", TerminalTransfer.Quote(@"C:\work\a&b (1)\x.txt"));
        Assert.AreEqual(@"""C:\it's\x""", TerminalTransfer.Quote(@"C:\it's\x"));
    }

    [TestMethod]
    public void APathThatShellsWouldExpandIsSingleQuoted()
    {
        Assert.AreEqual(@"'C:\$Recycle.Bin\x'", TerminalTransfer.Quote(@"C:\$Recycle.Bin\x"));
        Assert.AreEqual(@"'C:\it''s $HOME'", TerminalTransfer.Quote(@"C:\it's $HOME"));
    }

    [TestMethod]
    public void SeveralFilesAreJoinedBySpacesAndEmptyOnesSkipped()
    {
        Assert.AreEqual(@"C:\a.txt ""C:\b c.txt""", TerminalTransfer.PathsText([@"C:\a.txt", "", @"C:\b c.txt"]));
        Assert.IsNull(TerminalTransfer.PathsText([]));
        Assert.IsNull(TerminalTransfer.PathsText([""]));
    }

    [TestMethod]
    public void APastedImageIsNamedAsOnMacOS()
    {
        var path = TerminalTransfer.ImagePath(new DateTimeOffset(2026, 12, 1, 9, 5, 7, TimeSpan.Zero), Guid.Parse("0123abcd-0000-0000-0000-000000000000"), @"C:\Temp");
        Assert.AreEqual(@"C:\Temp\clipboard-2026-12-01-090507-0123ABCD.png", path);
    }
}
