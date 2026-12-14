using System.Text;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>Mobile Access after a crash, as macOS's MobileChatPushTests (INC-2598): only a clean quit
/// vouches for the saved permissions, so anything else waits for a review on this PC.</summary>
[TestClass]
public sealed class CompanionSessionTests
{
    private string _directory = "";

    [TestInitialize]
    public void Create() => _directory = Path.Combine(Path.GetTempPath(), "programa-companion-session-" + Guid.NewGuid().ToString("N"));

    [TestCleanup]
    public void Remove()
    {
        if (Directory.Exists(_directory)) Directory.Delete(_directory, recursive: true);
    }

    private static byte[] Bytes(string text) => Encoding.UTF8.GetBytes(text);

    private static Companion.Configuration Granted() => new()
    {
        Enabled = true, PairingId = "phone", SessionId = Guid.NewGuid(),
        ViewWorkspaces = true, ControlWorkspaces = true, ShareGlobalChat = true,
    };

    [TestMethod]
    public void FirstLaunchRestoresOnlySettingsFromBeforeTheReview()
    {
        using var session = CompanionSession.Open(_directory);
        Assert.IsNotNull(session);
        Assert.IsTrue(session.CanRestore(Bytes("{}"), enrolled: false));
        Assert.IsFalse(session.CanRestore(Bytes("{}"), enrolled: true));
    }

    [TestMethod]
    public void ACleanQuitVouchesForExactlyTheSavedSettings()
    {
        var saved = Bytes("""{"Enabled":true}""");
        using (var first = CompanionSession.Open(_directory))
            first!.Finish(saved);
        using var next = CompanionSession.Open(_directory);
        Assert.IsNotNull(next);
        Assert.IsTrue(next.CanRestore(saved, enrolled: true));
        Assert.IsFalse(next.CanRestore(Bytes("""{"Enabled":false}"""), enrolled: true));
    }

    [TestMethod]
    public void ACrashAfterACleanQuitRequiresReview()
    {
        var saved = Bytes("""{"Enabled":true}""");
        using (var first = CompanionSession.Open(_directory))
            first!.Finish(saved);
        // The next run takes the receipt and crashes without finishing.
        using (CompanionSession.Open(_directory)) { }
        using var afterCrash = CompanionSession.Open(_directory);
        Assert.IsNotNull(afterCrash);
        Assert.IsFalse(afterCrash.CanRestore(saved, enrolled: true));
        Assert.IsFalse(afterCrash.CanRestore(saved, enrolled: false));
    }

    [TestMethod]
    public void AnUncommittedOrDamagedReceiptRequiresReview()
    {
        var saved = Bytes("{}");
        using (var first = CompanionSession.Open(_directory))
            first!.Finish(saved);
        var path = Path.Combine(_directory, "session");
        var receipt = File.ReadAllBytes(path);
        Assert.AreEqual(33, receipt.Length);
        receipt[0] = 0;
        File.WriteAllBytes(path, receipt);
        using (var uncommitted = CompanionSession.Open(_directory))
            Assert.IsFalse(uncommitted!.CanRestore(saved, enrolled: true));
        File.WriteAllBytes(path, [1, 2, 3]);
        using var damaged = CompanionSession.Open(_directory);
        Assert.IsFalse(damaged!.CanRestore(saved, enrolled: true));
    }

    [TestMethod]
    public void OnlyOneCopyOfProgramaHoldsTheReceipt()
    {
        using var owner = CompanionSession.Open(_directory);
        Assert.IsNotNull(owner);
        Assert.IsNull(CompanionSession.Open(_directory));
        owner.Dispose();
        using var later = CompanionSession.Open(_directory);
        Assert.IsNotNull(later);
    }

    [TestMethod]
    public void SavedAccessThatWasNotVouchedForNeedsReview()
    {
        var saved = Bytes("""{"Enabled":true}""");
        using (CompanionSession.Open(_directory)) { }
        using var interrupted = CompanionSession.Open(_directory);
        Assert.IsTrue(Companion.NeedsReview(Granted(), saved, interrupted!));
        Assert.IsTrue(Companion.NeedsReview(new Companion.Configuration { PairingId = "phone" }, saved, interrupted!));
        // Nothing on and no phone: nothing to review.
        Assert.IsFalse(Companion.NeedsReview(new Companion.Configuration(), saved, interrupted!));
    }

    [TestMethod]
    public void TheReviewListsEverySavedPermission()
    {
        var saved = Granted();
        CollectionAssert.AreEqual(
            new[] { "CompanionViewWorkspaces", "CompanionControlWorkspaces", "CompanionGlobalChat" },
            Companion.SavedPermissions(saved).ToArray());
        saved.WorkspaceScope = WorkspaceScope.DeveloperAndOpenWorkspaces;
        CollectionAssert.AreEqual(
            new[] { "CompanionViewWorkspaces", "CompanionControlWorkspaces", "CompanionScopeDeveloper", "CompanionGlobalChat" },
            Companion.SavedPermissions(saved).ToArray());
        // Control only counts under View; the Global chat stands on its own.
        saved.ViewWorkspaces = false;
        CollectionAssert.AreEqual(new[] { "CompanionGlobalChat" }, Companion.SavedPermissions(saved).ToArray());
        // Without a paired phone nothing is restored.
        saved.PairingId = null;
        Assert.AreEqual(0, Companion.SavedPermissions(saved).Count);
    }

    [TestMethod]
    public void SettingsFromBeforeTheThreeGrantsStillNeedTheirReview()
    {
        // An older file that a crash left unvouched is reviewed with its choices folded into the three grants.
        var saved = Bytes("""{"Enabled":true,"ShareOpenWorkspaces":true,"ShareGlobalChat":false,"ShareTerminalControl":true,"PairingId":"phone"}""");
        var record = System.Text.Json.JsonSerializer.Deserialize<Companion.Configuration>(saved)!;
        using (CompanionSession.Open(_directory)) { }
        using var interrupted = CompanionSession.Open(_directory);
        Assert.IsTrue(Companion.NeedsReview(record, saved, interrupted!));
        CollectionAssert.AreEqual(new[] { "CompanionViewWorkspaces", "CompanionControlWorkspaces" }, Companion.SavedPermissions(record).ToArray());
    }
}
