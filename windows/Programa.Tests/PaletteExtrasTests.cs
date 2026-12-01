using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class PaletteExtrasTests
{
    [TestMethod]
    public void HandoffContextDropsTrailingBlankLinesAndEndsWithANewline()
    {
        Assert.AreEqual("Context from build:\nok\nerror: x\n", PaneHandoff.Format("build", "ok\r\nerror: x\r\n  \n\n", null));
        Assert.AreEqual("Context from idle:\n(no output)\n", PaneHandoff.Format("idle", "\n \n", null));
        Assert.AreEqual("Context from a:\nb\n\nNote: fix it\n", PaneHandoff.Format("a", "b", "  fix it \n"));
        Assert.AreEqual("Context from a:\nb\n", PaneHandoff.Format("a", "b", "   "));
    }

    [TestMethod]
    public void DebugInfoNamesTheBuildAndWindows()
    {
        Assert.AreEqual("Programa: 0.4.123 (123)\nCommit: abc123\nWindows: 10.0.26100\n", DebugInfo.Text("0.4.123", "123", "abc123", new Version(10, 0, 26100, 0)));
        Assert.AreEqual("Programa: ? (?)\nWindows: 10.0.22631\n", DebugInfo.Text("", "", "", new Version(10, 0, 22631)));
    }
}
