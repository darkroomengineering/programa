using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class TrackedJobsTests
{
    private static readonly HashSet<string> OpenTabs = new(["tab"], StringComparer.Ordinal);

    [TestMethod]
    public void RunJobsStartOnceEndOnceAndKeepTwoOutcomes()
    {
        var workspace = Guid.NewGuid().ToString();
        Assert.IsFalse(TrackedJobs.Report(workspace, "a", "tab", null, "running"), "a job starts with a name");
        Assert.IsFalse(TrackedJobs.Report(workspace, "a", "tab", "Tests", "failed"), "an unknown job cannot end");
        Assert.IsTrue(TrackedJobs.Report(workspace, "a", "tab", "Tests", "running"));
        Assert.IsFalse(TrackedJobs.Report(workspace, "a", "other", null, "failed"), "only its own tab ends it");
        Assert.IsTrue(TrackedJobs.Report(workspace, "a", "tab", null, "failed"));
        Assert.IsFalse(TrackedJobs.Report(workspace, "a", "tab", null, "succeeded"), "it ends once");
        Assert.AreEqual(("Tests", "failed"), (TrackedJobs.Of(workspace).Single().Name, TrackedJobs.Of(workspace).Single().State));

        foreach (var (id, state) in new[] { ("b", "succeeded"), ("c", "exited") })
        {
            TrackedJobs.Report(workspace, id, "tab", id, "running");
            TrackedJobs.Report(workspace, id, "tab", null, state);
        }
        TrackedJobs.Report(workspace, "d", "tab", "Build", "running");
        CollectionAssert.AreEqual(new[] { "d", "c", "b" }, TrackedJobs.Of(workspace).Select(job => job.Id).ToArray());
    }

    [TestMethod]
    public void ListenersBecomeServerJobsUntilTheyStop()
    {
        var workspace = Guid.NewGuid().ToString();
        TrackedJobs.Report(workspace, "run", "tab", "Tests", "running");
        Assert.IsTrue(TrackedJobs.UpdateServers(workspace, [("tab", 10u, "node", [3001]), ("tab", 10u, "node", [3000]), (null, 20u, "vite", [5173])], OpenTabs));
        var server = TrackedJobs.Of(workspace).First(job => job.Pid == 10);
        CollectionAssert.AreEqual(new[] { 3000, 3001 }, server.Ports.ToArray());
        Assert.AreEqual(3, TrackedJobs.Of(workspace).Count);

        // The same program under the same pid keeps its job; nothing changed, nothing to redraw.
        Assert.IsFalse(TrackedJobs.UpdateServers(workspace, [("tab", 10u, "node", [3000, 3001]), (null, 20u, "vite", [5173])], OpenTabs));
        Assert.AreEqual(server.Id, TrackedJobs.Of(workspace).First(job => job.Pid == 10).Id);
        // A reused pid is another program: a new job.
        TrackedJobs.UpdateServers(workspace, [("tab", 10u, "python", [8000])], OpenTabs);
        Assert.AreEqual("python", TrackedJobs.Of(workspace).Single(job => job.Pid == 10).Name);
        Assert.IsFalse(TrackedJobs.Of(workspace).Any(job => job.Name == "vite"));
        // A run-job whose tab closed goes with it.
        TrackedJobs.UpdateServers(workspace, [], new HashSet<string>());
        Assert.AreEqual(0, TrackedJobs.Of(workspace).Count);
    }

    [TestMethod]
    public void ARunJobWhoseWrapperDiedEnds()
    {
        var workspace = Guid.NewGuid().ToString();
        var start = DateTimeOffset.UtcNow;
        var alive = new HashSet<int> { 41 };
        TrackedJobs.Report(workspace, "owned", "tab", "Tests", "running", reporterPid: 41, now: start);
        TrackedJobs.Report(workspace, "unowned", "tab", "Build", "running", now: start);
        TrackedJobs.UpdateServers(workspace, [("tab", 10u, "node", [3000])], OpenTabs);

        Assert.IsFalse(TrackedJobs.ReapAbandoned(workspace, start.AddMinutes(1), alive.Contains), "its wrapper still runs");
        alive.Clear();
        Assert.IsTrue(TrackedJobs.ReapAbandoned(workspace, start.AddMinutes(1), alive.Contains));
        Assert.AreEqual("exited", TrackedJobs.Of(workspace).Single(job => job.Id == "owned").State);
        // A job that named no wrapper keeps running for 12 hours; a server's lifetime is the port scan's.
        Assert.AreEqual("running", TrackedJobs.Of(workspace).Single(job => job.Id == "unowned").State);
        Assert.AreEqual("running", TrackedJobs.Of(workspace).Single(job => job.Pid == 10).State);
        Assert.IsTrue(TrackedJobs.ReapAbandoned(workspace, start + TrackedJob.UnownedRunningLease + TimeSpan.FromSeconds(1), alive.Contains));
        Assert.AreEqual("exited", TrackedJobs.Of(workspace).Single(job => job.Id == "unowned").State);
        Assert.AreEqual("running", TrackedJobs.Of(workspace).Single(job => job.Pid == 10).State);
        // A late final report changes nothing.
        Assert.IsFalse(TrackedJobs.Report(workspace, "owned", "tab", null, "succeeded"));
    }

    [TestMethod]
    public void TheCurrentProcessIsAliveAndAnUnusedPidIsNot()
    {
        Assert.IsTrue(TrackedJob.IsProcessAlive(Environment.ProcessId));
        Assert.IsFalse(TrackedJob.IsProcessAlive(0));
        Assert.IsFalse(TrackedJob.IsProcessAlive(-5));
    }

    [TestMethod]
    public void ARunJobFollowsItsTabToAnotherWorkspace()
    {
        // The jobs are app-wide: ids no other test uses, so their jobs never move here.
        var (from, to) = (Guid.NewGuid().ToString(), Guid.NewGuid().ToString());
        var (tab, other, run, stay) = (Guid.NewGuid().ToString(), Guid.NewGuid().ToString(), Guid.NewGuid().ToString(), Guid.NewGuid().ToString());
        TrackedJobs.Report(from, run, tab, "Tests", "running", reporterPid: 7);
        TrackedJobs.Report(from, stay, other, "Lint", "running");
        var layout = new Dictionary<string, string> { [tab] = to, [other] = from };
        Assert.IsTrue(TrackedJobs.FollowSurfaces(layout));
        Assert.AreEqual(stay, TrackedJobs.Of(from).Single().Id);
        Assert.AreEqual((run, 7), (TrackedJobs.Of(to).Single().Id, TrackedJobs.Of(to).Single().ReporterPid));
        Assert.IsFalse(TrackedJobs.FollowSurfaces(layout));
        // The wrapper still names the workspace it started in; its final report lands where the job is now.
        Assert.IsTrue(TrackedJobs.Report(from, run, tab, null, "succeeded"));
        Assert.AreEqual("succeeded", TrackedJobs.Of(to).Single().State);
        // The tab's new workspace still has it open, so the job stays there.
        TrackedJobs.UpdateServers(to, [], new HashSet<string>([tab]));
        Assert.AreEqual(1, TrackedJobs.Of(to).Count);
    }

    [TestMethod]
    public void AtMostThreePortsShow()
    {
        Assert.AreEqual(0, TrackedJobs.Capped([1, 2, 3]).More);
        var (shown, more) = TrackedJobs.Capped([1, 2, 3, 4, 5]);
        CollectionAssert.AreEqual(new[] { 1, 2, 3 }, shown.ToArray());
        Assert.AreEqual(2, more);
    }
}
