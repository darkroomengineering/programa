using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class WorktreeSetupTests
{
    private string _root = string.Empty;

    [TestInitialize]
    public void Setup()
    {
        _root = Directory.CreateTempSubdirectory("programa-setup-").FullName;
        ProgramaConfig.GlobalPath = Path.Combine(_root, "home", "programa.json");
        ProgramaConfig.TrustStorePath = Path.Combine(_root, "store", "trusted-directories.json");
        ProgramaConfig.ManagedRoots = () => null;
        WorktreeSetupJob.LogDirectory = Path.Combine(_root, "logs");
    }

    [TestCleanup]
    public void Cleanup()
    {
        foreach (var file in Directory.EnumerateFiles(_root, "*", SearchOption.AllDirectories)) File.SetAttributes(file, FileAttributes.Normal);
        Directory.Delete(_root, recursive: true);
    }

    private static WorktreeSetupConfig Parse(string json)
    {
        using var document = JsonDocument.Parse(json);
        return WorktreeSetupConfig.Parse(document.RootElement);
    }

    [TestMethod]
    public void TheSectionParsesClampsAndRefusesInvisibleCharacters()
    {
        var config = Parse("""{"copyIgnored":[".env","config/local.json"],"script":"pnpm install","timeoutSeconds":5000}""");
        CollectionAssert.AreEqual(new[] { ".env", "config/local.json" }, config.CopyIgnored.ToArray());
        Assert.AreEqual(("pnpm install", 1800.0), (config.Script, config.TimeoutSeconds));
        Assert.AreEqual(300.0, Parse("""{"script":"x"}""").TimeoutSeconds);
        Assert.AreEqual(1.0, Parse("""{"script":"x","timeoutSeconds":0}""").TimeoutSeconds);
        Assert.IsTrue(Parse("""{"script":"  \n"}""").IsEmpty);
        // A right-to-left override, a zero-width space, a tag character and a NUL are all refused.
        foreach (var hidden in new[] { "\\u202E", "\\u200B", "\\uDB40\\uDC41", "\\u0000" })
            Assert.ThrowsExactly<WorktreeSetupConfig.InvisibleCharacterException>(() => Parse($$"""{"script":"echo a{{hidden}}b"}"""));
        Assert.ThrowsExactly<WorktreeSetupConfig.InvisibleCharacterException>(() => Parse("""{"copyIgnored":[".env\u202E"]}"""));
        Assert.ThrowsExactly<FormatException>(() => Parse("""{"copyIgnored":".env"}"""));
        Assert.ThrowsExactly<FormatException>(() => Parse("""{"script":["x"]}"""));
    }

    [TestMethod]
    public void TheApprovalTextShowsEverythingAndEscapesHiddenCharacters()
    {
        var plan = new WorktreeSetupPlan("C:\\repo", "C:\\repo\\programa.json", "d", new WorktreeSetupConfig([".env", "a\u0007b"], "one\ntwo\u2028", 300));
        var text = plan.ApprovalText(count => $"Copy ({count}):", (lines, bytes) => $"Run ({lines} lines, {bytes} bytes):");
        Assert.AreEqual("Copy (2):\n  .env\n  a\\u{0007}b\n\nRun (2 lines, 10 bytes):\none\ntwo\\u{2028}", text);
    }

    [TestMethod]
    public void ListedPathsMustStayInsideTheRepository()
    {
        Assert.AreEqual("a/b", WorktreeFileCopier.NormalizedRelativePath(" ./a//b ").Path);
        Assert.AreEqual("a/b", WorktreeFileCopier.NormalizedRelativePath("a\\b").Path);
        foreach (var refused in new[] { "", "/etc/x", "~/x", "\\x", "C:\\x", "a/../b", ".git/config", "A/.GIT/x", "a\nb", "a:stream" })
            Assert.IsNull(WorktreeFileCopier.NormalizedRelativePath(refused).Path, refused);
        Assert.AreEqual("/a\\*b\\[c\\ \\ ", WorktreeSetupJob.ExcludePattern("a*b[c  "));
    }

    [TestMethod]
    public void EditingTheSetupKeepsCommandsTrustedAndEachHasItsOwnApproval()
    {
        var repo = InitRepo("trust");
        var config = Path.Combine(repo, "programa.json");
        File.WriteAllText(config, """{"commands":[{"name":"a","command":"x"}],"worktreeSetup":{"script":"one"}}""");
        var commands = ProgramaConfig.DigestOf(config)!;
        var setup = WorktreeSetupJob.Load(repo);
        Assert.AreEqual("needs_approval", setup.Load);

        ProgramaConfig.Trust(config, commands);
        Assert.AreEqual(TrustState.Trusted, ProgramaConfig.State(config, commands));
        Assert.AreEqual("needs_approval", WorktreeSetupJob.Load(repo).Load);
        ProgramaConfig.ApproveWorktreeSetup(config, setup.Plan!.Digest);
        Assert.AreEqual("approved", WorktreeSetupJob.Load(repo).Load);

        File.WriteAllText(config, """{"commands":[{"name":"a","command":"x"}],"worktreeSetup":{"script":"two"}}""");
        Assert.AreEqual(commands, ProgramaConfig.DigestOf(config));
        Assert.AreEqual(TrustState.Trusted, ProgramaConfig.State(config, commands));
        Assert.AreEqual("needs_approval", WorktreeSetupJob.Load(repo).Load);

        File.WriteAllText(config, """{"commands":[{"name":"a","command":"y"}],"worktreeSetup":{"script":"one"}}""");
        Assert.AreEqual("approved", WorktreeSetupJob.Load(repo).Load);
        Assert.AreEqual(TrustState.Changed, ProgramaConfig.State(config, ProgramaConfig.DigestOf(config)));

        File.WriteAllText(config, """{"worktreeSetup":{"script":"a\u200Bb"}}""");
        Assert.AreEqual("invisible_characters", WorktreeSetupJob.Load(repo).Load);
        File.WriteAllText(config, """{"worktreeSetup":{"script":"a","script":"b"}}""");
        Assert.AreEqual("no_digest", WorktreeSetupJob.Load(repo).Load);
        File.WriteAllText(config, """{"worktreeSetup":{"copyIgnored":[]}}""");
        Assert.AreEqual("not_configured", WorktreeSetupJob.Load(repo).Load);
    }

    [TestMethod]
    public async Task AnApprovedSetupCopiesIgnoredFilesAndRunsOnlyOnVettedBranches()
    {
        var repo = InitRepo("app");
        File.WriteAllText(Path.Combine(repo, ".gitignore"), ".env\nsecrets/\n");
        File.WriteAllText(Path.Combine(repo, "tracked.txt"), "tracked");
        File.WriteAllText(Path.Combine(repo, "programa.json"), """
            {
              "worktreeSetup": {
                "copyIgnored": [".env", "secrets", "tracked.txt", "missing.txt", "../outside"],
                "script": "printf '%s' \"$PROGRAMA_WORKTREE_BRANCH\" > made.txt"
              }
            }
            """);
        Git(repo, "add -A");
        Git(repo, "-c user.email=t@t -c user.name=t commit -q -m setup");
        File.WriteAllText(Path.Combine(repo, ".env"), "KEY=1");
        Directory.CreateDirectory(Path.Combine(repo, "secrets"));
        File.WriteAllText(Path.Combine(repo, "secrets", "a.txt"), "a");

        // Not approved yet: an unattended caller skips it.
        var (first, existed) = Create(repo, "first");
        Assert.IsFalse(existed);
        Assert.AreEqual(new WorktreeSetupPhase.Skipped("not_trusted"), await Run(repo, first, existed, null));
        Assert.IsFalse(File.Exists(Path.Combine(first.Path, ".env")));

        var plan = WorktreeSetupJob.Load(repo).Plan!;
        ProgramaConfig.ApproveWorktreeSetup(plan.ConfigPath, plan.Digest);
        var (second, _) = Create(repo, "feature/second");
        var phases = new List<WorktreeSetupPhase>();
        var done = (WorktreeSetupPhase.Done)await Run(repo, second, false, null, phases);
        Assert.IsTrue(phases[0] is WorktreeSetupPhase.Copying && phases[1] is WorktreeSetupPhase.SettingUp, string.Join(", ", phases));
        CollectionAssert.AreEquivalent(new[] { ".env", "secrets/a.txt" }, done.Copy.CopiedPaths);
        Assert.AreEqual(1, done.Copy.SkippedExistingCount);
        CollectionAssert.AreEqual(new[] { "missing.txt" }, done.Copy.Missing);
        Assert.AreEqual("../outside", done.Copy.Problems.Single().Path);
        Assert.AreEqual("KEY=1", File.ReadAllText(Path.Combine(second.Path, ".env")));
        Assert.AreEqual("tracked", File.ReadAllText(Path.Combine(second.Path, "tracked.txt")));
        Assert.AreEqual("feature/second", File.ReadAllText(Path.Combine(second.Path, "made.txt")));
        var exclude = File.ReadAllText(Path.Combine(repo, ".git", "info", "exclude"));
        StringAssert.Contains(exclude, "/.env\n");
        StringAssert.Contains(exclude, "/secrets/a.txt\n");
        Assert.AreEqual("done", done.Payload()["state"]);

        // An existing branch is not vetted: skipped unattended, and asked about otherwise.
        Git(repo, "branch existing");
        var (third, thirdExisted) = Create(repo, "existing");
        Assert.IsTrue(thirdExisted);
        Assert.AreEqual(new WorktreeSetupPhase.Skipped("untrusted_ref"), await Run(repo, third, thirdExisted, null));
        Assert.AreEqual(new WorktreeSetupPhase.Skipped("declined"), await Run(repo, third, thirdExisted, _ => Task.FromResult(false)));
    }

    [TestMethod]
    public async Task AListedPathInsideASubmoduleDoesNotStopTheOthers()
    {
        var repo = InitRepo("submodule");
        File.WriteAllText(Path.Combine(repo, ".gitignore"), "*.secret\n");
        File.WriteAllText(Path.Combine(repo, "programa.json"),
            """{"worktreeSetup":{"copyIgnored":["a.secret","lib/demo/b.secret","lib/demo-local/c.secret"]}}""");
        Git(repo, "add -A");
        // A gitlink in the index is all git needs to call lib/demo a submodule.
        Git(repo, "update-index --add --cacheinfo 160000,1234567890123456789012345678901234567890,lib/demo");
        Git(repo, "-c user.email=t@t -c user.name=t commit -q -m setup");
        foreach (var listed in new[] { "a.secret", "lib/demo/b.secret", "lib/demo-local/c.secret" })
        {
            var file = Path.Combine(repo, listed.Replace('/', '\\'));
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            File.WriteAllText(file, listed);
        }
        var plan = WorktreeSetupJob.Load(repo).Plan!;
        ProgramaConfig.ApproveWorktreeSetup(plan.ConfigPath, plan.Digest);

        var (worktree, _) = Create(repo, "mixed");
        var done = (WorktreeSetupPhase.Done)await Run(repo, worktree, false, null);
        CollectionAssert.AreEquivalent(new[] { "a.secret", "lib/demo-local/c.secret" }, done.Copy.CopiedPaths);
        Assert.AreEqual(new WorktreeFileCopier.Problem("lib/demo/b.secret", "the path is inside a submodule"), done.Copy.Problems.Single());
        Assert.IsFalse(File.Exists(Path.Combine(worktree.Path, "lib", "demo", "b.secret")));

        // Only paths inside the submodule: nothing is left to ask git about.
        var only = WorktreeSetupJob.IgnoredPaths(["LIB/demo/b.secret", "lib/demo/b.secret"], worktree.Path)!;
        Assert.AreEqual((0, 2), (only.Ignored.Count, only.InsideSubmodule.Count));
    }

    [TestMethod]
    public async Task AFailingOrSlowScriptFailsWithItsLog()
    {
        var repo = InitRepo("fails");
        File.WriteAllText(Path.Combine(repo, "programa.json"), """{"worktreeSetup":{"script":"echo out; echo err >&2; exit 3"}}""");
        Git(repo, "add -A");
        Git(repo, "-c user.email=t@t -c user.name=t commit -q -m setup");
        var plan = WorktreeSetupJob.Load(repo).Plan!;
        ProgramaConfig.ApproveWorktreeSetup(plan.ConfigPath, plan.Digest);
        var (worktree, _) = Create(repo, "one");
        var failed = (WorktreeSetupPhase.Failed)await Run(repo, worktree, false, null);
        Assert.AreEqual(("exit_status", (int?)3), (failed.Reason, failed.ExitStatus));
        var log = File.ReadAllText(failed.LogPath!);
        StringAssert.Contains(log, "out");
        StringAssert.Contains(log, "err");

        File.WriteAllText(Path.Combine(repo, "programa.json"), """{"worktreeSetup":{"script":"sleep 30","timeoutSeconds":1}}""");
        Git(repo, "-c user.email=t@t -c user.name=t commit -q -am slow");
        plan = WorktreeSetupJob.Load(repo).Plan!;
        ProgramaConfig.ApproveWorktreeSetup(plan.ConfigPath, plan.Digest);
        var (slow, _) = Create(repo, "two");
        var timedOut = (WorktreeSetupPhase.Failed)await Run(repo, slow, false, null);
        Assert.AreEqual(("timed_out", (int?)1), (timedOut.Reason, timedOut.TimeoutSeconds));
    }

    private static async Task<WorktreeSetupPhase> Run(string repo, WorktreeEntry entry, bool existed, Func<WorktreeSetupPlan, Task<bool>>? approver, List<WorktreeSetupPhase>? phases = null)
    {
        var job = WorktreeSetupJob.Start(new WorktreeSetupJob.Request(repo, entry.Path, entry.Branch, existed, entry.Head), approver, phase => { if (phases is not null) lock (phases) phases.Add(phase); });
        var result = await job.WaitAsync(TimeSpan.FromSeconds(60));
        Assert.IsTrue(result.IsTerminal, result.ToString());
        return result;
    }

    private (WorktreeEntry Entry, bool Existed) Create(string repo, string branch)
    {
        var entry = Worktrees.Create(Worktrees.RepoRoot(repo), branch, null, Path.Combine(_root, "worktrees", Worktrees.BranchSlug(branch)), out var existed);
        return (entry, existed);
    }

    private string InitRepo(string name)
    {
        var repo = Path.Combine(_root, name);
        Directory.CreateDirectory(repo);
        Git(repo, "init -q -b main");
        Git(repo, "-c user.email=t@t -c user.name=t commit -q --allow-empty -m init");
        return repo;
    }

    private static void Git(string directory, string arguments)
    {
        using var process = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("git", arguments) { WorkingDirectory = directory, CreateNoWindow = true, RedirectStandardError = true })!;
        var error = process.StandardError.ReadToEnd();
        process.WaitForExit();
        Assert.AreEqual(0, process.ExitCode, $"git {arguments}: {error}");
    }
}
