using System.Diagnostics;
using System.Text;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>The phone's read-only diff and its review actions, as macOS's GlobalChatDiffBuilder and GlobalChatDiffActions.</summary>
[TestClass]
public sealed class GlobalChatDiffTests
{
    private static readonly Guid Workspace = Guid.NewGuid(), Surface = Guid.NewGuid();

    private static ReviewFileDiff Modified(string path, params string[] added) =>
        new(path, null, "modified", [new ReviewHunk("@@ -1,1 +1,2 @@", [new ReviewDiffLine(' ', 1, 1, "keep"), .. added.Select((line, index) => new ReviewDiffLine('+', null, index + 2, line))])]);

    [TestMethod]
    public void TheDiffCarriesEachFilesLinesCountsAndRevision()
    {
        var snapshot = new ReviewSnapshot(@"C:\repo", [
            Modified("src/app.rs", "let b = 3;"),
            new("logo.png", null, "modified", [], "binary"),
            new("notes.md", null, "added", [new ReviewHunk("@@ -0,0 +1,1 @@", [new ReviewDiffLine('+', null, 1, "draft")])], Untracked: true),
        ]);
        var diff = GlobalChatDiffs.Build(Workspace, Surface, snapshot);
        Assert.AreEqual(3, diff.Files.Count);
        var app = diff.Files[0];
        CollectionAssert.AreEqual(new[] { " keep", "+let b = 3;" }, app.Hunks[0].Lines.ToArray());
        Assert.AreEqual((1, 0, (GlobalChatDiff.Skip?)null), (app.Additions, app.Deletions, app.Skipped));
        Assert.AreEqual(64, app.Revision.Length);
        Assert.AreEqual(GlobalChatDiff.Skip.Binary, diff.Files[1].Skipped);
        // An untracked file is listed but not read, as on macOS.
        Assert.AreEqual(GlobalChatDiff.Skip.Untracked, diff.Files[2].Skipped);
        Assert.AreEqual(0, diff.Files[2].Hunks.Count);
        // Another edit to the same file names another revision.
        Assert.AreNotEqual(app.Revision, GlobalChatDiffs.Revision(Modified("src/app.rs", "let b = 4;")));
        Assert.AreEqual(app.Revision, GlobalChatDiffs.Revision(Modified("src/app.rs", "let b = 3;")));

        Assert.AreEqual(GlobalChatDiff.DiffNote.NotRepository, GlobalChatDiffs.Build(Workspace, Surface, null, notRepository: true).Note);
        Assert.AreEqual(GlobalChatDiff.DiffNote.Failed, GlobalChatDiffs.Build(Workspace, Surface, null).Note);
    }

    [TestMethod]
    public void BigDiffsAreCutToFitTheResponse()
    {
        var many = Enumerable.Range(0, 45).Select(index => Modified($"f{index}.txt", "x")).ToList();
        var diff = GlobalChatDiffs.Build(Workspace, Surface, new ReviewSnapshot(@"C:\repo", many));
        Assert.AreEqual((40, 5), (diff.Files.Count, diff.OmittedFiles));

        var huge = Modified("big.txt", [.. Enumerable.Range(0, 2000).Select(index => new string('y', 100) + index)]);
        var cut = GlobalChatDiffs.Build(Workspace, Surface, new ReviewSnapshot(@"C:\repo", [huge])).Files[0];
        Assert.AreEqual(GlobalChatDiff.Skip.Truncated, cut.Skipped);
        Assert.IsTrue(cut.Hunks.Sum(hunk => hunk.Lines.Sum(line => Encoding.UTF8.GetByteCount(line))) <= GlobalChatDiffs.MaximumFileBytes);
        // The counts still cover the whole change.
        Assert.AreEqual(2000, cut.Additions);
    }

    [TestMethod]
    public void HiddenCharactersAreShownAndLongTextIsCut()
    {
        Assert.AreEqual("a⟨U+200B⟩b\tc", GlobalChatDiffs.Revealed("a\u200Bb\tc"));
        Assert.AreEqual("abc…", GlobalChatDiffs.Revealed("abcdef", 3));
    }

    [TestMethod]
    public void OnlyRepositoryPathsAndShortCommentsAreAccepted()
    {
        Assert.IsTrue(GlobalChatDiffs.IsValidPath("src/app.rs"));
        foreach (var path in new[] { "", "/etc/passwd", "../x", "src/./x", "src//x", @"C:\x", "C:x", "a\u0007b", @"src\app.rs" })
            Assert.IsFalse(GlobalChatDiffs.IsValidPath(path), path);
        Assert.IsTrue(GlobalChatDiffs.IsValidText("Use a constant here.\n\tThanks"));
        Assert.IsFalse(GlobalChatDiffs.IsValidText("   "));
        Assert.IsFalse(GlobalChatDiffs.IsValidText(new string('x', 401)));
        Assert.IsFalse(GlobalChatDiffs.IsValidText("bad\u001b[2J"));
        Assert.AreEqual("Please review and fix your changes in a.rs.", GlobalChatDiffs.AskToFixMessage("a.rs", []));
        var comment = new ReviewComment("comment-1", "a.rs", 3, 3, "rename this", DateTimeOffset.Now);
        Assert.AreEqual("Please fix your changes in a.rs. Review comments (1):\n\na.rs:3 — rename this", GlobalChatDiffs.AskToFixMessage("a.rs", [comment]));
        // A comment keeps one id for the phone, and another terminal's comment of the same name has another.
        Assert.AreEqual(GlobalChatDiffs.CommentId("surface-1", "comment-1"), GlobalChatDiffs.Comments("surface-1", [comment])[0].Id);
        Assert.AreNotEqual(GlobalChatDiffs.CommentId("surface-1", "comment-1"), GlobalChatDiffs.CommentId("surface-2", "comment-1"));
    }

    [TestMethod]
    public void TheWireCarriesTheDiffAndItsActions()
    {
        var file = Guid.NewGuid();
        Assert.AreEqual(new GlobalChatRequest.Diff(Workspace, Surface), Global($$$"""{"diff":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}"}}"""));
        Assert.AreEqual(new GlobalChatRequest.ReviewComment(Workspace, Surface, "a.rs", 3, 4, "why?"),
            Global($$$"""{"reviewComment":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","filePath":"a.rs","startLine":3,"endLine":4,"text":"why?"}}"""));
        Assert.AreEqual(new GlobalChatRequest.ReviewRemoveComment(Workspace, Surface, file),
            Global($$$"""{"reviewRemoveComment":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","commentID":"{{{file}}}"}}"""));
        Assert.AreEqual(new GlobalChatRequest.ReviewSend(Workspace, Surface), Global($$$"""{"reviewSend":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}"}}"""));
        Assert.AreEqual(new GlobalChatRequest.AskToFix(Workspace, Surface, "a.rs"),
            Global($$$"""{"askToFix":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","filePath":"a.rs"}}"""));
        Assert.AreEqual(new GlobalChatRequest.RevertFile(Workspace, Surface, "a.rs", "abc"),
            Global($$$"""{"revertFile":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","filePath":"a.rs","revision":"abc"}}"""));
        // The phone returns the worktree of the diff it acted on.
        Assert.AreEqual(new GlobalChatRequest.RevertFile(Workspace, Surface, "a.rs", "abc", "w1"),
            Global($$$"""{"revertFile":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","filePath":"a.rs","revision":"abc","worktree":"w1"}}"""));
        Assert.AreEqual(new GlobalChatRequest.ReviewSend(Workspace, Surface, "w1"),
            Global($$$"""{"reviewSend":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","worktree":"w1"}}"""));
        Assert.IsTrue(MainWindow.IsDiffRequest(new GlobalChatRequest.ReviewSend(Workspace, Surface)));
        Assert.IsFalse(MainWindow.IsDiffRequest(new GlobalChatRequest.Snapshot()));

        var diff = GlobalChatDiffs.Build(Workspace, Surface, new ReviewSnapshot(@"C:\repo", [Modified("a.rs", "x")])) with
        {
            Comments = [new GlobalChatDiff.Comment(file, "a.rs", 2, 2, "why?", false)],
            Worktree = "w1",
        };
        var node = JsonNode.Parse(CompanionWire.Global(new GlobalChatResponse.Diff(diff)))!["global"]!["_0"]!["diff"]!["_0"]!;
        Assert.AreEqual(CompanionWire.Uuid(Surface), node["surfaceID"]!.GetValue<string>());
        Assert.AreEqual("w1", node["worktree"]!.GetValue<string>());
        Assert.AreEqual("modified", node["files"]![0]!["status"]!.GetValue<string>());
        Assert.AreEqual("+x", node["files"]![0]!["hunks"]![0]!["lines"]![1]!.GetValue<string>());
        Assert.IsFalse(node["files"]![0]!.AsObject().ContainsKey("skip"));
        Assert.IsFalse(node.AsObject().ContainsKey("note"));
        Assert.AreEqual(0, node["omittedFiles"]!.GetValue<int>());
        Assert.AreEqual(CompanionWire.Uuid(file), node["comments"]![0]!["id"]!.GetValue<string>());
        var notes = JsonNode.Parse(CompanionWire.Global(new GlobalChatResponse.Diff(GlobalChatDiffs.Build(Workspace, Surface, null, true))))!;
        Assert.AreEqual("notRepository", notes["global"]!["_0"]!["diff"]!["_0"]!["note"]!.GetValue<string>());
    }

    [TestMethod]
    public void AnActionOnAnotherWorktreesDiffIsRefused()
    {
        var id = GlobalChatDiffs.WorktreeId(@"C:\repo");
        Assert.AreEqual(32, id.Length);
        Assert.IsTrue(GlobalChatDiffs.ActsOn(id, @"c:\Repo"), "Windows paths ignore case");
        Assert.IsFalse(GlobalChatDiffs.ActsOn(id, @"C:\repo-feature"));
        Assert.IsFalse(GlobalChatDiffs.ActsOn(id, null), "the terminal left every repository");
        Assert.IsTrue(GlobalChatDiffs.ActsOn(null, @"C:\repo"), "an older phone names no worktree");
    }

    [TestMethod]
    public void CommentsWaitInTheirWorktreeUntilAPanelTakesThem()
    {
        var reviews = new UnopenedReviews();
        var first = reviews.Open(@"C:\repo").Add("a.rs", 2, 2, "why?");
        var second = reviews.Open(@"C:\repo-feature").Add("a.rs", 2, 2, "why?");
        Assert.AreNotEqual(first.Id, second.Id, "a comment keeps its id when it moves into a panel");
        Assert.AreEqual(first, reviews.Find(@"c:\repo")!.Items.Single());

        reviews.Find(@"C:\repo")!.Check([Modified("b.rs", "x")]);
        Assert.IsTrue(reviews.Find(@"C:\repo")!.Items.Single().IsStale);

        var taken = reviews.Take(@"C:\repo");
        Assert.AreEqual(first.Id, taken.Single().Id);
        Assert.IsNull(reviews.Find(@"C:\repo"));
        Assert.AreEqual(0, reviews.Take(@"C:\repo").Count);
        // The panel's terminal went to another worktree: its comments wait again.
        reviews.Keep(@"C:\repo", taken);
        Assert.AreEqual(first.Id, reviews.Find(@"C:\repo")!.Items.Single().Id);

        Assert.IsTrue(reviews.Find(@"C:\repo-feature")!.Remove(second.Id));
        reviews.DropEmpty(@"C:\repo-feature");
        reviews.DropEmpty(@"C:\repo");
        Assert.IsNull(reviews.Find(@"C:\repo-feature"));
        Assert.IsNotNull(reviews.Find(@"C:\repo"));
    }

    [TestMethod]
    public void AReviewIsSentOnlyInTheWorktreeItShows()
    {
        var folder = Directory.CreateTempSubdirectory("programa-review-root-").FullName;
        try
        {
            var repo = Directory.CreateDirectory(Path.Combine(folder, "repo", "src")).Parent!.FullName;
            Git(repo, "init -q -b main");
            Git(repo, "-c user.email=t@t -c user.name=t commit -q --allow-empty -m init");
            Git(repo, "worktree add -q ../feature");
            var shown = GlobalChatDiffs.WorktreeRoot(repo);
            Assert.IsNotNull(shown);
            Assert.IsTrue(ReviewWorktree.CanSend(shown, repo));
            Assert.IsTrue(ReviewWorktree.CanSend(shown, Path.Combine(repo, "src")), "a folder inside the worktree");
            Assert.IsFalse(ReviewWorktree.CanSend(shown, Path.Combine(folder, "feature")), "a linked worktree");
            Assert.IsFalse(ReviewWorktree.CanSend(shown, null));
            Assert.IsFalse(ReviewWorktree.CanSend(null, repo), "the review never found its worktree");
        }
        finally
        {
            foreach (var file in Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories)) File.SetAttributes(file, FileAttributes.Normal);
            Directory.Delete(folder, recursive: true);
        }
    }

    [TestMethod]
    public void UnsentReviewTextKeepsThePanelInItsWorktree()
    {
        const string repo = @"C:\repo", feature = @"C:\repo-feature";
        // A branch review's comments have nowhere else to wait.
        Assert.IsTrue(ReviewWorktree.Stays("branch", repo, feature, comments: 1, draft: ""));
        Assert.IsFalse(ReviewWorktree.Stays("branch", repo, feature, comments: 0, draft: ""));
        // Uncommitted comments wait on the terminal, but a half-typed one belongs to the line on screen.
        Assert.IsFalse(ReviewWorktree.Stays("uncommitted", repo, feature, comments: 1, draft: " "));
        Assert.IsTrue(ReviewWorktree.Stays("uncommitted", repo, feature, comments: 0, draft: "why?"));
        Assert.IsFalse(ReviewWorktree.Stays("branch", repo, @"c:\Repo", comments: 1, draft: "why?"), "the same worktree");
        Assert.IsFalse(ReviewWorktree.Stays("branch", null, repo, comments: 1, draft: ""), "its worktree is not known yet");
    }

    [TestMethod]
    public void RevertRestoresOnlyTheFileThePhoneSawUnchanged()
    {
        var repo = Directory.CreateTempSubdirectory("programa-phone-diff-").FullName;
        try
        {
            Git(repo, "init -q -b main");
            Git(repo, "config core.autocrlf false");
            File.WriteAllText(Path.Combine(repo, "a.txt"), "one\n");
            Git(repo, "add -A");
            Git(repo, "-c user.email=t@t -c user.name=t commit -q -m init");
            File.WriteAllText(Path.Combine(repo, "a.txt"), "two\n");
            File.WriteAllText(Path.Combine(repo, "new.txt"), "draft\n");
            var shown = GlobalChatDiffs.Build(Workspace, Surface, ReviewDiff.Snapshot(repo, "uncommitted", null)).Files.Single(file => file.Path == "a.txt");

            File.WriteAllText(Path.Combine(repo, "a.txt"), "three\n");
            Assert.AreEqual(MainWindow.RevertResult.Changed, MainWindow.RevertFile(repo, "a.txt", shown.Revision));
            Assert.AreEqual("three\n", File.ReadAllText(Path.Combine(repo, "a.txt")));

            var current = GlobalChatDiffs.Build(Workspace, Surface, ReviewDiff.Snapshot(repo, "uncommitted", null)).Files.Single(file => file.Path == "a.txt");
            Assert.AreEqual(MainWindow.RevertResult.Reverted, MainWindow.RevertFile(repo, "a.txt", current.Revision));
            Assert.AreEqual("one\n", File.ReadAllText(Path.Combine(repo, "a.txt")));
            // An untracked file is never reverted (deleted) from the phone.
            Assert.AreEqual(MainWindow.RevertResult.Failed, MainWindow.RevertFile(repo, "new.txt", "x"));
            Assert.IsTrue(File.Exists(Path.Combine(repo, "new.txt")));
        }
        finally
        {
            foreach (var file in Directory.EnumerateFiles(repo, "*", SearchOption.AllDirectories)) File.SetAttributes(file, FileAttributes.Normal);
            Directory.Delete(repo, recursive: true);
        }
    }

    private static GlobalChatRequest? Global(string inner) =>
        (CompanionWire.Decode(Encoding.UTF8.GetBytes("{\"global\":{\"_0\":" + inner + "}}")) as CompanionWire.Request.Global)?.Value;

    private static void Git(string directory, string arguments) =>
        Process.Start(new ProcessStartInfo("git", arguments) { WorkingDirectory = directory, CreateNoWindow = true })!.WaitForExit();
}
