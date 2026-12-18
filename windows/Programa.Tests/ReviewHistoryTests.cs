using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class ReviewHistoryTests
{
    private static readonly string Project = new('a', 64);
    private static readonly string Head = new('b', 40);
    private static readonly string Diff = new('c', 64);
    private static readonly DateTimeOffset Stamp = DateTimeOffset.FromUnixTimeSeconds(1797500000);

    [TestMethod]
    public void DetailsStayBoundToTheirProjectAndReviewedRevision()
    {
        var first = new ReviewHistory.Finding(new string('1', 64), "disputed", true, true, 14, 1, Head, 2);
        var second = new ReviewHistory.Finding(new string('2', 64), "fix-verified", false, false, 22, 0, Head, 2);
        var summary = new ReviewHistory(1, Project, Head, Diff, "ok", Stamp, [first, second], 0);
        var observed = new ReviewHistory.Event("observed", "gemini", new string('d', 40), Diff, Stamp,
            "src/example.swift", 14, null, null, null, ["source:14"]);
        var decision = new ReviewHistory.Event("verdict", "codex", Head, Diff, Stamp,
            null, null, "disputed", "Recheck the fixture", null, ["smoke test"]);
        var detail = new ReviewHistory.Detail(1, Project, Head, Diff, first.Id, first.Status, true, [observed, decision], 0);
        Assert.IsTrue(summary.Accepts(detail, first));
        Assert.IsFalse(summary.Accepts(detail, second));
        Assert.IsFalse(summary.Accepts(detail with { Project = Diff }, first));
        Assert.IsFalse(summary.Accepts(detail with { Revision = Project }, first));
        Assert.IsFalse(summary.Accepts(detail with { DiffDigest = Project }, first));
        Assert.IsFalse((summary with { Integrity = "damaged" }).Accepts(detail, first));
        var fixedDetail = detail with { Id = second.Id, Status = second.Status, Blocking = false,
            History = [observed, decision with { Kind = "fix-verified", Verdict = null }] };
        Assert.IsTrue(summary.Accepts(fixedDetail, second));
        var ambiguous = fixedDetail with { History = [observed, decision with { Kind = "fix-verified", Verdict = "confirmed" }] };
        Assert.IsFalse(summary.Accepts(ambiguous, second));
    }

    [TestMethod]
    public void UncommittedDiffChecksRepositoryFilterConfiguration()
    {
        Assert.IsTrue(ReviewHistoryReader.AllowsWorktreeDiff("global\0filter.lfs.clean\0local\0core.bare\0"));
        Assert.IsFalse(ReviewHistoryReader.AllowsWorktreeDiff("local\0filter.example.process\0"));
        Assert.IsFalse(ReviewHistoryReader.AllowsWorktreeDiff("worktree\0lfs.extension.example.clean\0"));
        Assert.IsFalse(ReviewHistoryReader.AllowsWorktreeDiff("local\0"));
        Assert.IsFalse(ReviewHistoryReader.AllowsWorktreeDiff(null));
    }

    [TestMethod]
    public void RejectsAmbiguousLocationsAndUnknownStates()
    {
        foreach (var path in new[] { "", "/root", "../outside", "src/../outside", ".Git/config", "C:\\outside", "a//b", "a\nb" })
            Assert.IsFalse(ReviewHistory.SafePath(path), path);
        Assert.IsFalse(ReviewHistory.Commit("HEAD"));
        Assert.IsFalse(ReviewHistory.Commit("deadbee"));
        Assert.IsNull(ReviewHistory.StatusKey("future-resolution"));
        string[] statuses = ["disputed", "confirmed", "stale-clearance", "refuted", "superseded", "fix-verified", "fix-claimed"];
        Assert.AreEqual(statuses.Length, statuses.Select(ReviewHistory.StatusKey).Distinct().Count());
    }

    [TestMethod]
    public void FindingDetailsSettleOnlyTheRequestStillShown()
    {
        var finding = new ReviewHistory.Finding(new string('1', 64), "disputed", true, false, 14, 0, Head, 1);
        var other = new string('2', 64);
        var detail = new ReviewHistory.Detail(1, Project, Head, Diff, finding.Id, finding.Status, true, [], 0);
        ReviewHistorySelection loading = new ReviewHistorySelection.Loading(finding.Id, 3);

        var loaded = ReviewHistorySelection.Settle(loading, finding.Id, 3, detail, "› 14  code");
        Assert.AreEqual(new ReviewHistorySelection.Loaded(detail, "› 14  code"), loaded);
        Assert.AreEqual(new ReviewHistorySelection.Stale(finding.Id), ReviewHistorySelection.Settle(loading, finding.Id, 3, null, null));
        // A newer click, another finding, or a reloaded list drops the older answer.
        Assert.IsNull(ReviewHistorySelection.Settle(loading, finding.Id, 2, detail, null));
        Assert.IsNull(ReviewHistorySelection.Settle(new ReviewHistorySelection.Loading(other, 3), finding.Id, 3, detail, null));
        Assert.IsNull(ReviewHistorySelection.Settle(new ReviewHistorySelection.None(), finding.Id, 3, detail, null));
        Assert.IsNull(ReviewHistorySelection.Settle(loaded!, finding.Id, 3, detail, null));
    }

    [TestMethod]
    public void StaleFindingLabelReplacesItsDecision()
    {
        static string Text(string key) => key;
        var finding = new ReviewHistory.Finding(new string('1', 64), "fix-verified", true, true, 22, 2, Head, 3);
        Assert.AreEqual("ReviewHistoryBlocker · ReviewHistoryVerified · #11111111 · ReviewHistoryLine 22 · ReviewHistoryRegression · ReviewHistoryMoved",
            ReviewHistorySelection.Label(finding, false, Text));
        var stale = ReviewHistorySelection.Label(finding, true, Text);
        Assert.AreEqual("#11111111 · ReviewHistoryStale", stale);
        Assert.IsFalse(stale.Contains("ReviewHistoryVerified"));
    }
}
