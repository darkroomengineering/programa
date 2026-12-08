using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class UsageWarningTests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 8, 12, 0, 0, TimeSpan.Zero);

    private static UsageResult Usage(string provider, params (int Minutes, int Used, double HoursLeft)[] windows) =>
        new(provider, "available", [.. windows.Select((window, index) => new UsageWindow($"{provider}.{index}", "duration", window.Minutes, window.Used, Now.AddHours(window.HoursLeft)))]);

    [TestMethod]
    public void AWindowWarnsOnceWhenItReachesEightyPercent()
    {
        var ledger = new UsageWarningLedger();
        Assert.AreEqual(0, ledger.Claim([Usage("claude", (300, 79, 2))], Now).Count);
        var warning = ledger.Claim([Usage("claude", (300, 80, 2), (10_080, 95, 48))], Now);
        CollectionAssert.AreEqual(new[] { new UsageWarning("claude", "5h", 80, Now.AddHours(2)), new UsageWarning("claude", "7d", 95, Now.AddHours(48)) }, warning);
        // The same windows, still high: nothing more.
        Assert.AreEqual(0, ledger.Claim([Usage("claude", (300, 90, 2), (10_080, 99, 48))], Now.AddMinutes(5)).Count);
        // Other lengths are never warned about, nor are failed or missing reads.
        Assert.AreEqual(0, ledger.Claim([Usage("codex", (60, 100, 1)), UsageResult.Failed("antigravity", "antigravityRead")], Now).Count);
    }

    [TestMethod]
    public void AWindowWarnsAgainOnlyOnceItHasReset()
    {
        var ledger = new UsageWarningLedger();
        Assert.AreEqual(1, ledger.Claim([Usage("codex", (300, 85, 2))], Now).Count);
        // Under the threshold with the same reset time (within a minute) keeps the warning.
        Assert.AreEqual(0, ledger.Claim([Usage("codex", (300, 50, 2.01))], Now).Count);
        Assert.AreEqual(0, ledger.Claim([Usage("codex", (300, 85, 2))], Now).Count);
        // An early reset (a new reset time, under the threshold) rearms it.
        Assert.AreEqual(0, ledger.Claim([Usage("codex", (300, 5, 5))], Now).Count);
        Assert.AreEqual(1, ledger.Claim([Usage("codex", (300, 81, 5))], Now).Count);
        // Once the warned window has ended, the next one warns again.
        Assert.AreEqual(1, ledger.Claim([Usage("codex", (300, 81, 6))], Now.AddHours(5.5)).Count);
    }

    [TestMethod]
    public void OnlyTheMostUsedLiveWindowOfALengthCounts()
    {
        var ledger = new UsageWarningLedger();
        // Antigravity's model groups each report a weekly window; an ended one is ignored.
        var warnings = ledger.Claim([Usage("antigravity", (10_080, 82, 30), (10_080, 97, -1), (10_080, 91, 40))], Now);
        Assert.AreEqual(new UsageWarning("antigravity", "7d", 91, Now.AddHours(40)), warnings.Single());
        // A window nothing has used has no reset time and is skipped.
        var unused = new UsageResult("claude", "available", [new UsageWindow("claude.five_hour", "session", 300, 100, null)]);
        Assert.AreEqual(0, ledger.Claim([unused], Now).Count);
    }

    [TestMethod]
    public void TheLedgerIsSavedAndReadBack()
    {
        var ledger = new UsageWarningLedger();
        ledger.Claim([Usage("claude", (300, 88, 2)), Usage("antigravity", (10_080, 88, 24))], Now);
        var storage = ledger.Storage;
        CollectionAssert.AreEquivalent(new[] { "claude.5h", "antigravity.7d" }, storage.Keys.ToArray());
        Assert.AreEqual((double)Now.AddHours(2).ToUnixTimeSeconds(), storage["claude.5h"]);

        // Read back, it remembers the warning; unknown keys and bad numbers are dropped.
        var restored = new UsageWarningLedger(new Dictionary<string, double>(storage) { ["gemini.5h"] = 1, ["codex.7d"] = double.NaN });
        Assert.AreEqual(0, restored.Claim([Usage("claude", (300, 99, 2))], Now).Count);
        CollectionAssert.AreEquivalent(new[] { "claude.5h", "antigravity.7d" }, restored.Storage.Keys.ToArray());
    }
}
