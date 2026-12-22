using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class AgentResumeLaunchGateTests
{
    private static TimeSpan Ms(int milliseconds) => TimeSpan.FromMilliseconds(milliseconds);

    private readonly List<string> _typed = [];

    /// <summary>A gate holding each surface, with the restore finished at 0.</summary>
    private static AgentResumeLaunchGate Gate(params string[] surfaces)
    {
        var gate = new AgentResumeLaunchGate(TimeSpan.Zero);
        foreach (var surface in surfaces) gate.Add(surface);
        gate.Settle(TimeSpan.Zero);
        return gate;
    }

    private bool Ready(AgentResumeLaunchGate gate, string surface) => gate.Defer(surface, () => _typed.Add(surface));

    [TestMethod]
    public void HeldLinesGoOutInRestoreOrderAfterAQuietHalfSecond()
    {
        var gate = Gate("a", "b");
        // b's shell reaches its prompt first; the order stays the restore's.
        Assert.IsTrue(Ready(gate, "b"));
        Assert.IsTrue(Ready(gate, "a"));
        Assert.IsFalse(Ready(gate, "other"));
        for (var now = 100; now < 500; now += 100) Assert.IsFalse(gate.Beat(Ms(now), false, null));
        Assert.AreEqual(0, _typed.Count);
        Assert.IsTrue(gate.Beat(Ms(500), false, null));
        CollectionAssert.AreEqual(new[] { "a", "b" }, _typed);
    }

    [TestMethod]
    public void ALoadingWindowOrALateBeatRestartsTheQuietPeriod()
    {
        var loading = Gate("a");
        for (var now = 100; now <= 700; now += 100) Assert.IsFalse(loading.Beat(Ms(now), true, null));
        for (var now = 800; now < 1200; now += 100) Assert.IsFalse(loading.Beat(Ms(now), false, null));
        Assert.IsTrue(loading.Beat(Ms(1200), false, null));

        var stalled = Gate("a");
        Assert.IsFalse(stalled.Beat(Ms(900), false, null));
        // 150 ms after the last beat is within the tolerance; more is a stall.
        Assert.IsFalse(stalled.Beat(Ms(1050), false, null));
        Assert.IsFalse(stalled.Beat(Ms(1201), false, null));
        for (var now = 1301; now < 1701; now += 100) Assert.IsFalse(stalled.Beat(Ms(now), false, null));
        Assert.IsTrue(stalled.Beat(Ms(1701), false, null));
    }

    [TestMethod]
    public void NothingWaitsPastTenSeconds()
    {
        var gate = Gate("a");
        Ready(gate, "a");
        for (var now = 1000; now < 10_000; now += 1000) Assert.IsFalse(gate.Beat(Ms(now), true, null));
        Assert.IsTrue(gate.Beat(Ms(10_000), true, null));
        CollectionAssert.AreEqual(new[] { "a" }, _typed);
    }

    [TestMethod]
    public void TheFocusedTerminalAndOneGettingInputGoFirst()
    {
        var gate = Gate("a", "b", "c");
        foreach (var surface in new[] { "a", "b", "c" }) Ready(gate, surface);
        Assert.IsFalse(gate.Beat(Ms(100), true, "c"));
        Assert.IsTrue(gate.Release("b"));
        Assert.IsFalse(gate.Release("b"));
        CollectionAssert.AreEqual(new[] { "c", "b" }, _typed);
        Assert.IsTrue(gate.Holds("a"));
        Assert.IsFalse(gate.Holds("b"));
    }

    [TestMethod]
    public void AReleasedTerminalWhoseShellIsNotReadyTypesItsOwnLine()
    {
        var gate = Gate("a", "closed");
        Assert.IsTrue(gate.Release("a"));
        Assert.AreEqual(0, _typed.Count);
        // At its prompt it is told the line is not held, so it types it.
        Assert.IsFalse(Ready(gate, "a"));

        Ready(gate, "closed");
        gate.Cancel("closed");
        gate.Open();
        Assert.AreEqual(0, _typed.Count);
    }

    [TestMethod]
    public void TheSettingUsesTheMacKeyAndDefaultsOn()
    {
        Assert.IsTrue(AppSettings.Parse("{}").ResumeAgentsAfterRestore);
        Assert.IsFalse(AppSettings.Parse("""{ "app": { "resumeAgentsAfterRestore": false } }""").ResumeAgentsAfterRestore);
        Assert.AreEqual(SettingsCategory.Agents, SettingsCatalog.Resolve("app.resumeAgentsAfterRestore")?.Category);
    }
}
