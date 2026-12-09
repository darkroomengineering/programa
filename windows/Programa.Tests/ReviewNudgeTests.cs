using System.Diagnostics;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class ReviewNudgeTests
{
    private static ChangeFingerprint Print(params (string Path, string Hash)[] files) =>
        new(files.Select(file => file.Path).ToHashSet(StringComparer.Ordinal), files.ToDictionary(file => file.Path, file => file.Hash, StringComparer.Ordinal));

    /// <summary>A tracker whose probes answer at once from <paramref name="answers"/>, in order.</summary>
    private static (ReviewNudges Nudges, List<string> Changes) Tracker(Queue<ChangeFingerprint?> answers)
    {
        var nudges = new ReviewNudges(_ => answers.Dequeue(), work => work(), work => Task.FromResult(work()));
        var changes = new List<string>();
        nudges.Changed += changes.Add;
        return (nudges, changes);
    }

    [TestMethod]
    public void ASecondEditToAnAlreadyDirtyFileCountsAsAChange()
    {
        var before = Print(("a.txt", "1"));
        Assert.IsFalse(Print(("a.txt", "1")).Differs(before));
        Assert.IsTrue(Print(("a.txt", "2")).Differs(before));
        Assert.IsTrue(Print(("a.txt", "1"), ("b.txt", "3")).Differs(before));
        // Past the hashing limit only the paths compare.
        var unhashed = new ChangeFingerprint(new HashSet<string>(["a.txt"]), null);
        Assert.IsFalse(unhashed.Differs(before));
    }

    [TestMethod]
    public void StatusRecordsYieldTheChangedPathsButNotARenamesSource()
    {
        var paths = ChangeFingerprint.StatusPaths(" M src/app.rs\0R  new name.txt\0old name.txt\0?? draft.md\0");
        CollectionAssert.AreEquivalent(new[] { "src/app.rs", "new name.txt", "draft.md" }, paths.ToArray());
    }

    [TestMethod]
    public void ATurnThatChangedFilesNudgesUntilTheNextTurnStarts()
    {
        var (nudges, changes) = Tracker(new([Print(("a.txt", "1")), Print(("a.txt", "2"), ("b.txt", "3")), Print(("a.txt", "2"), ("b.txt", "3"))]));
        nudges.TurnStarted("s1", "repo");
        Assert.IsNull(nudges.Nudge("s1"));
        nudges.TurnEnded("s1", "repo");
        Assert.AreEqual(2, nudges.Nudge("s1"));
        CollectionAssert.AreEqual(new[] { "s1" }, changes);
        nudges.TurnStarted("s1", "repo");
        Assert.IsNull(nudges.Nudge("s1"));
        CollectionAssert.AreEqual(new[] { "s1", "s1" }, changes);
    }

    [TestMethod]
    public void ATurnThatLeftTheDiffAsItFoundItDoesNotNudge()
    {
        var (nudges, changes) = Tracker(new([Print(("a.txt", "1")), Print(("a.txt", "1"))]));
        nudges.TurnStarted("s1", "repo");
        nudges.TurnEnded("s1", "repo");
        Assert.IsNull(nudges.Nudge("s1"));
        Assert.AreEqual(0, changes.Count);
    }

    [TestMethod]
    public void AnUnknownBaselineNudgesOnAnyChangesAndAFailedProbeNeverClearsOne()
    {
        var (nudges, _) = Tracker(new([Print(("a.txt", "1")), null]));
        nudges.TurnEnded("s1", "repo");
        Assert.AreEqual(1, nudges.Nudge("s1"));
        nudges.TurnEnded("s1", "repo");
        Assert.AreEqual(1, nudges.Nudge("s1"));
    }

    [TestMethod]
    public void TheWorkspaceOpensTheLargestDiffAndOpeningClearsIt()
    {
        var (nudges, changes) = Tracker(new([Print(("a.txt", "1")), Print(("a.txt", "1"), ("b.txt", "1")), Print(("c.txt", "1"), ("d.txt", "1"))]));
        nudges.TurnEnded("s1", "repo");
        nudges.TurnEnded("s2", "repo");
        nudges.TurnEnded("s3", "other");
        // Equal diffs break the tie by id, so the row does not flip.
        Assert.AreEqual(("s2", 2), nudges.Target(["s1", "s3", "s2"]));
        Assert.AreEqual(("s1", 1), nudges.Target(["s1"]));
        nudges.Clear("s2");
        nudges.Clear("s3");
        Assert.AreEqual(("s1", 1), nudges.Target(["s1", "s2", "s3"]));
        Assert.AreEqual(5, changes.Count);
    }

    [TestMethod]
    public void TheFingerprintSeesUntrackedFilesAndEditsToDirtyOnes()
    {
        var repo = Directory.CreateTempSubdirectory("programa-nudge-test-").FullName;
        try
        {
            Git(repo, "init -q -b main");
            Git(repo, "config core.autocrlf false");
            File.WriteAllText(Path.Combine(repo, "a.txt"), "one\n");
            Git(repo, "add -A");
            Git(repo, "-c user.email=t@t -c user.name=t commit -q -m init");
            Assert.AreEqual(0, ChangeFingerprint.Of(repo)!.Paths.Count);

            File.WriteAllText(Path.Combine(repo, "a.txt"), "two\n");
            Directory.CreateDirectory(Path.Combine(repo, "src"));
            File.WriteAllText(Path.Combine(repo, "src", "new.txt"), "new\n");
            var dirty = ChangeFingerprint.Of(repo)!;
            CollectionAssert.AreEquivalent(new[] { "a.txt", "src/new.txt" }, dirty.Paths.ToArray());

            File.WriteAllText(Path.Combine(repo, "a.txt"), "three\n");
            Assert.IsTrue(ChangeFingerprint.Of(repo)!.Differs(dirty));
        }
        finally
        {
            foreach (var file in Directory.EnumerateFiles(repo, "*", SearchOption.AllDirectories)) File.SetAttributes(file, FileAttributes.Normal);
            Directory.Delete(repo, recursive: true);
        }
    }

    private static void Git(string directory, string arguments) =>
        Process.Start(new ProcessStartInfo("git", arguments) { WorkingDirectory = directory, CreateNoWindow = true })!.WaitForExit();
}
