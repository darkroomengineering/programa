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
    public void AtMostThreePortsShow()
    {
        Assert.AreEqual(0, TrackedJobs.Capped([1, 2, 3]).More);
        var (shown, more) = TrackedJobs.Capped([1, 2, 3, 4, 5]);
        CollectionAssert.AreEqual(new[] { 1, 2, 3 }, shown.ToArray());
        Assert.AreEqual(2, more);
    }
}
