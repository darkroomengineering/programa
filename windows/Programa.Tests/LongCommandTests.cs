using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class LongCommandTests
{
    [TestMethod]
    public void DurationsReadAsMacOSWritesThem()
    {
        Assert.AreEqual("0s", LongCommand.FormatDuration(TimeSpan.FromMilliseconds(400)));
        Assert.AreEqual("42s", LongCommand.FormatDuration(TimeSpan.FromSeconds(42)));
        Assert.AreEqual("1m 0s", LongCommand.FormatDuration(TimeSpan.FromSeconds(59.6)));
        Assert.AreEqual("2m 14s", LongCommand.FormatDuration(TimeSpan.FromSeconds(134)));
    }

    [TestMethod]
    public void OnlyCommandsOfThirtySecondsOrMoreNotifyAndNotBesideAHookAgent()
    {
        Assert.IsFalse(LongCommand.Notifies(TimeSpan.FromSeconds(29.9), workspaceHasHookAgent: false));
        Assert.IsTrue(LongCommand.Notifies(TimeSpan.FromSeconds(30), workspaceHasHookAgent: false));
        Assert.IsFalse(LongCommand.Notifies(TimeSpan.FromMinutes(5), workspaceHasHookAgent: true));
    }
}
