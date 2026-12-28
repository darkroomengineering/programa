using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class AwakeKeeperTests
{
    private static readonly DateTimeOffset Start = new(2026, 12, 21, 9, 0, 0, TimeSpan.Zero);

    [TestMethod]
    public void HoldsWhileNeededAndReleasesTwoMinutesAfter()
    {
        var idle = AwakeState.Off.Next(enabled: true, paired: true, agentIsActive: false, Start);
        Assert.AreEqual(AwakeStatus.CanSleep, idle.Status);

        var holding = idle.Next(true, true, true, Start);
        Assert.AreEqual(AwakeStatus.KeepingAwake, holding.Status);

        // The last agent goes idle: still held through the release delay, and the delay starts then, not later.
        var releasing = holding.Next(true, true, false, Start.AddSeconds(10));
        Assert.AreEqual(AwakeStatus.KeepingAwake, releasing.Status);
        Assert.AreEqual(Start.AddSeconds(10), releasing.IdleSince);
        Assert.AreEqual(AwakeStatus.KeepingAwake, releasing.Next(true, true, false, Start.AddSeconds(129)).Status);
        Assert.AreEqual(Start.AddSeconds(10), releasing.Next(true, true, false, Start.AddSeconds(129)).IdleSince);
        Assert.AreEqual(AwakeStatus.CanSleep, releasing.Next(true, true, false, Start.AddSeconds(130)).Status);
    }

    [TestMethod]
    public void AnAgentStartingAgainCancelsThePendingRelease()
    {
        var releasing = new AwakeState(true, true, Start);
        var again = releasing.Next(true, true, true, Start.AddSeconds(60));
        Assert.IsNull(again.IdleSince);
        // Idle again later: a fresh two minutes from then.
        Assert.AreEqual(AwakeStatus.KeepingAwake, again.Next(true, true, false, Start.AddSeconds(90)).Next(true, true, false, Start.AddSeconds(200)).Status);
    }

    [TestMethod]
    public void RemovingThePhoneReleasesAtOnce()
    {
        var working = new AwakeState(true, true, null);
        var waiting = new AwakeState(true, true, Start);
        foreach (var held in new[] { working, waiting })
        {
            var removed = held.Next(enabled: true, paired: false, agentIsActive: true, Start.AddSeconds(1));
            Assert.AreEqual(AwakeStatus.CanSleep, removed.Status);
            Assert.IsFalse(removed.Holding);
        }
    }

    [TestMethod]
    public void TurningTheSettingOffReleasesAtOnce()
    {
        var holding = new AwakeState(true, true, null);
        var off = holding.Next(enabled: false, paired: true, agentIsActive: true, Start);
        Assert.AreEqual(AwakeStatus.Off, off.Status);
        Assert.IsFalse(off.Holding);
        Assert.AreEqual(AwakeStatus.CanSleep, off.Next(true, true, false, Start).Status);
    }

    [TestMethod]
    public void TheSettingUsesTheMacKeyAndDefaultsOn()
    {
        Assert.IsTrue(AppSettings.Parse("{}").KeepMacAwake);
        Assert.IsFalse(AppSettings.Parse("""{ "app": { "keepMacAwake": false } }""").KeepMacAwake);
        Assert.AreEqual(SettingsCategory.Agents, SettingsCatalog.Resolve("app.keepMacAwake")?.Category);
    }
}
