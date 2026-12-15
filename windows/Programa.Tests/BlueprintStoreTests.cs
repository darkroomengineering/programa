using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class BlueprintStoreTests
{
    private string _root = "";
    private string _repo = "";
    private string _userDirectory = "";

    [TestInitialize]
    public void Setup()
    {
        _root = Directory.CreateTempSubdirectory("programa-blueprints-").FullName;
        _repo = Path.Combine(_root, "demo-repo");
        _userDirectory = Path.Combine(_root, "user-blueprints");
        Directory.CreateDirectory(_repo);
        Directory.CreateDirectory(_userDirectory);
    }

    [TestCleanup]
    public void Cleanup()
    {
        try { Directory.Delete(_root, recursive: true); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static void Write(string path, string content)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, content);
    }

    private BlueprintStore Store() => new(_userDirectory);

    private string RepoBlueprints(string file) => Path.Combine(_repo, ".programa", "blueprints", file);

    private static JsonElement Params(object value) => JsonSerializer.SerializeToElement(value);

    // Discovery

    [TestMethod]
    public void DiscoversAcrossRepoDirectoryProgramaJsonAndUserDirectory()
    {
        Write(RepoBlueprints("dev-server.json"), """
            {
              "schemaVersion": 1,
              "name": "Dev Server",
              "description": "Boot local dev server",
              "icon": "bolt.fill",
              "mode": "terminal",
              "command": "bun run dev",
              "verifyCommand": "bun run test"
            }
            """);
        Write(Path.Combine(_repo, "programa.json"), """
            {
              // JSONC comments and trailing commas are supported
              "commands": [],
              "blueprints": [
                {
                  "id": "fix-bug",
                  "name": "Fix Bug Agent",
                  "mode": "worktreeAgent",
                  "provider": "claude",
                  "baseBranch": "main",
                  "layout": "agent-shell",
                  "promptTemplate": "Investigate {{input}} on {{branch}} in {{repo}}",
                  "verifyCommand": "swift test",
                },
              ],
            }
            """);
        Write(Path.Combine(_userDirectory, "quick-codex.json"), """
            {
              "id": "quick-codex",
              "name": "Quick Codex",
              "mode": "agent",
              "provider": "codex",
              "promptTemplate": "Review {{repo}}"
            }
            """);

        var result = Store().Discover(_repo);
        Assert.AreEqual(0, result.Diagnostics.Count, string.Join("; ", result.Diagnostics.Select(item => item.Message)));
        CollectionAssert.AreEquivalent(new[] { "dev-server", "fix-bug", "quick-codex" }, result.Blueprints.Select(item => item.Id).ToList());

        var devServer = result.Find("dev-server")!;
        Assert.AreEqual(BlueprintSource.Repo, devServer.Source);
        Assert.AreEqual(BlueprintMode.Terminal, devServer.Mode);
        Assert.AreEqual("bolt.fill", devServer.Icon);
        Assert.AreEqual("bun run dev", devServer.Command);
        Assert.AreEqual("bun run test", devServer.VerifyCommand);

        var fixBug = result.Find("fix-bug")!;
        Assert.AreEqual(BlueprintSource.Repo, fixBug.Source);
        Assert.AreEqual(BlueprintMode.WorktreeAgent, fixBug.Mode);
        Assert.AreEqual(BlueprintProvider.Claude, fixBug.Provider);
        Assert.AreEqual("main", fixBug.BaseBranch);
        Assert.AreEqual("agent-shell", fixBug.Layout);

        var quickCodex = result.Find("quick-codex")!;
        Assert.AreEqual(BlueprintSource.User, quickCodex.Source);
        Assert.AreEqual(BlueprintMode.Agent, quickCodex.Mode);
        Assert.AreEqual(BlueprintProvider.Codex, quickCodex.Provider);
    }

    [TestMethod]
    public void AFileWithAByteOrderMarkLoads()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(RepoBlueprints("bom.json"))!);
        File.WriteAllText(RepoBlueprints("bom.json"), """{ "name": "Bom", "mode": "terminal" }""", new System.Text.UTF8Encoding(encoderShouldEmitUTF8Identifier: true));

        var result = Store().Discover(_repo);
        Assert.AreEqual(0, result.Diagnostics.Count);
        Assert.AreEqual("bom", result.Blueprints.Single().Id);
    }

    [TestMethod]
    public void ProgramaJsonWithoutBlueprintsKeyProducesNoDiagnostics()
    {
        Write(Path.Combine(_repo, "programa.json"), """{ "commands": [ { "name": "Test", "command": "swift test" } ] }""");

        var result = Store().Discover(_repo);
        Assert.AreEqual(0, result.Blueprints.Count);
        Assert.AreEqual(0, result.Diagnostics.Count);
    }

    [TestMethod]
    public void BlueprintsAreSortedByNameThenId()
    {
        Write(RepoBlueprints("b.json"), """{ "name": "Beta", "mode": "terminal" }""");
        Write(RepoBlueprints("a2.json"), """{ "name": "Alpha 2", "mode": "terminal" }""");
        Write(RepoBlueprints("a10.json"), """{ "name": "Alpha 10", "mode": "terminal" }""");

        CollectionAssert.AreEqual(new[] { "a2", "a10", "b" }, Store().Discover(_repo).Blueprints.Select(item => item.Id).ToList());
    }

    // Precedence

    [TestMethod]
    public void RepoOverridesUserOnSameIdWithoutErrorDiagnostic()
    {
        Write(Path.Combine(_userDirectory, "review.json"), """
            { "id": "review", "name": "User Review", "mode": "agent", "provider": "codex", "promptTemplate": "User prompt" }
            """);
        Write(RepoBlueprints("review.json"), """
            { "id": "review", "name": "Repo Review", "mode": "worktreeAgent", "provider": "claude", "promptTemplate": "Repo prompt for {{repo}}" }
            """);

        var result = Store().Discover(_repo);
        Assert.AreEqual(0, result.Diagnostics.Count);
        var blueprint = result.Blueprints.Single();
        Assert.AreEqual(BlueprintSource.Repo, blueprint.Source);
        Assert.AreEqual("Repo Review", blueprint.Name);
        Assert.AreEqual(BlueprintMode.WorktreeAgent, blueprint.Mode);
        Assert.AreEqual(BlueprintProvider.Claude, blueprint.Provider);
    }

    [TestMethod]
    public void ProgramaJsonBlueprintAlsoOverridesUserBlueprint()
    {
        Write(Path.Combine(_userDirectory, "ship.json"), """{ "id": "ship", "name": "User Ship", "mode": "terminal", "command": "echo user" }""");
        Write(Path.Combine(_repo, "programa.json"), """
            { "blueprints": [ { "id": "ship", "name": "Repo Ship", "mode": "terminal", "command": "echo repo" } ] }
            """);

        var result = Store().Discover(_repo);
        Assert.AreEqual(0, result.Diagnostics.Count);
        var ship = result.Find("ship")!;
        Assert.AreEqual(BlueprintSource.Repo, ship.Source);
        Assert.AreEqual("Repo Ship", ship.Name);
        Assert.AreEqual("echo repo", ship.Command);
    }

    [TestMethod]
    public void StandaloneRepoBlueprintWinsOverDuplicateInProgramaJsonWithDiagnostic()
    {
        Write(RepoBlueprints("lint.json"), """{ "id": "lint", "name": "Standalone Lint", "mode": "terminal", "command": "bun run lint" }""");
        Write(Path.Combine(_repo, "programa.json"), """
            { "blueprints": [ { "id": "lint", "name": "Embedded Lint", "mode": "terminal", "command": "echo embedded" } ] }
            """);

        var result = Store().Discover(_repo);
        Assert.AreEqual("Standalone Lint", result.Blueprints.Single().Name);
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.DuplicateId && item.BlueprintId == "lint"));
    }

    // Validation and resilience

    [TestMethod]
    public void RejectsPathTraversalSymlinkWhileLoadingValidSibling()
    {
        var outside = Path.Combine(_root, "outside.json");
        Write(outside, """{ "id": "escaped", "name": "Escaped Blueprint", "mode": "terminal", "command": "echo escaped" }""");
        Write(RepoBlueprints("valid-one.json"), """{ "id": "valid-one", "name": "Valid Blueprint", "mode": "terminal", "command": "echo ok" }""");
        try { File.CreateSymbolicLink(RepoBlueprints("escaped.json"), outside); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or PlatformNotSupportedException)
        {
            // Windows lets only an elevated user, or one in Developer Mode, create a symbolic link.
            Assert.Inconclusive($"Symbolic links cannot be created here: {error.Message}");
        }

        var result = Store().Discover(_repo);
        CollectionAssert.AreEqual(new[] { "valid-one" }, result.Blueprints.Select(item => item.Id).ToList());
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.PathTraversal));
    }

    [TestMethod]
    public void RejectsABlueprintsFolderThatLinksOutsideTheRepository()
    {
        var outside = Path.Combine(_root, "elsewhere");
        Write(Path.Combine(outside, "escaped.json"), """{ "id": "escaped", "name": "Escaped", "mode": "terminal" }""");
        Directory.CreateDirectory(Path.Combine(_repo, ".programa"));
        try { Directory.CreateSymbolicLink(Path.Combine(_repo, ".programa", "blueprints"), outside); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or PlatformNotSupportedException)
        {
            Assert.Inconclusive($"Symbolic links cannot be created here: {error.Message}");
        }

        var result = Store().Discover(_repo);
        Assert.AreEqual(0, result.Blueprints.Count);
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.PathTraversal));
    }

    [TestMethod]
    public void RejectsOversizedFileWhileLoadingValidSibling()
    {
        var padding = new string('a', BlueprintStore.MaxFileSizeBytes + 1024);
        Write(RepoBlueprints("huge.json"), $$"""{ "id": "huge", "name": "Huge", "mode": "terminal", "description": "{{padding}}" }""");
        Write(RepoBlueprints("small.json"), """{ "id": "small", "name": "Small", "mode": "terminal", "command": "ls" }""");

        var result = Store().Discover(_repo);
        CollectionAssert.AreEqual(new[] { "small" }, result.Blueprints.Select(item => item.Id).ToList());
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.FileTooLarge));
    }

    [TestMethod]
    public void RejectsEmptyFilesAndFoldersNamedLikeBlueprints()
    {
        Write(RepoBlueprints("empty.json"), "");
        Directory.CreateDirectory(RepoBlueprints("folder.json"));

        var codes = Store().Discover(_repo).Diagnostics.Select(item => item.Code).ToList();
        CollectionAssert.AreEquivalent(new[] { BlueprintDiagnosticCode.EmptyFile, BlueprintDiagnosticCode.NotRegularFile }, codes);
    }

    [TestMethod]
    public void RejectsInvalidIdSlugsAndMalformedFilesWithoutBreakingValidSiblings()
    {
        Write(RepoBlueprints("bad-traversal.json"), """{ "id": "../evil", "name": "Traversal ID", "mode": "terminal" }""");
        Write(RepoBlueprints("bad-space.json"), """{ "id": "bad slug with spaces", "name": "Space ID", "mode": "terminal" }""");
        Write(RepoBlueprints("bad-version.json"), """{ "id": "future", "schemaVersion": 99, "name": "Future", "mode": "terminal" }""");
        Write(RepoBlueprints("corrupt.json"), "{ not valid json at all");
        Write(RepoBlueprints("dupkey.json"), """{ "id": "dupkey", "name": "First", "name": "Second", "mode": "terminal" }""");
        Write(RepoBlueprints("good.json"), """{ "id": "good_1.0-ok", "name": "Good Blueprint", "mode": "terminal", "command": "pwd" }""");

        var result = Store().Discover(_repo);
        CollectionAssert.AreEqual(new[] { "good_1.0-ok" }, result.Blueprints.Select(item => item.Id).ToList());
        var codes = result.Diagnostics.Select(item => item.Code).ToHashSet();
        Assert.IsTrue(codes.Contains(BlueprintDiagnosticCode.InvalidId));
        Assert.IsTrue(codes.Contains(BlueprintDiagnosticCode.UnsupportedSchemaVersion));
        Assert.IsTrue(codes.Contains(BlueprintDiagnosticCode.MalformedJson));
        Assert.IsTrue(codes.Contains(BlueprintDiagnosticCode.DuplicateKey));
    }

    [TestMethod]
    public void AFieldOfTheWrongTypeSkipsOnlyThatFile()
    {
        Write(RepoBlueprints("typed.json"), """{ "id": "typed", "name": 7, "mode": "terminal" }""");
        Write(RepoBlueprints("array.json"), """[ { "id": "array", "name": "Array", "mode": "terminal" } ]""");
        Write(RepoBlueprints("fine.json"), """{ "name": "Fine", "mode": "terminal" }""");

        var result = Store().Discover(_repo);
        CollectionAssert.AreEqual(new[] { "fine" }, result.Blueprints.Select(item => item.Id).ToList());
        Assert.AreEqual(2, result.Diagnostics.Count(item => item.Code == BlueprintDiagnosticCode.MalformedJson));
    }

    [TestMethod]
    public void ProgramaJsonSkipsMalformedEntriesWithoutFailingValidSiblings()
    {
        Write(Path.Combine(_repo, "programa.json"), """
            {
              "blueprints": [
                { "id": "../escape", "name": "Bad", "mode": "terminal" },
                { "id": "missing-mode", "name": "No Mode" },
                { "id": "bad-branch", "name": "Bad Branch", "mode": "worktreeTerminal", "baseBranch": "-flag" },
                { "id": "good-embedded", "name": "Good Embedded", "mode": "worktreeTerminal", "baseBranch": "main", "command": "git status" }
              ]
            }
            """);

        var result = Store().Discover(_repo);
        CollectionAssert.AreEqual(new[] { "good-embedded" }, result.Blueprints.Select(item => item.Id).ToList());
        Assert.AreEqual(3, result.Diagnostics.Count);
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.InvalidId));
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.InvalidField && item.BlueprintId == "missing-mode"));
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.InvalidField && item.BlueprintId == "bad-branch"));
    }

    [TestMethod]
    public void ProgramaJsonThatRepeatsAKeyOrHoldsANonArrayGivesNoBlueprints()
    {
        Write(Path.Combine(_repo, "programa.json"), """{ "blueprints": [], "blueprints": [] }""");
        Assert.IsTrue(Store().Discover(_repo).Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.DuplicateKey));

        Write(Path.Combine(_repo, "programa.json"), """{ "blueprints": { "id": "x" } }""");
        var result = Store().Discover(_repo);
        Assert.AreEqual(0, result.Blueprints.Count);
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.InvalidField));
    }

    [TestMethod]
    public void AFolderKeepsAtMost128Blueprints()
    {
        for (var index = 0; index < BlueprintStore.MaxBlueprintsPerSource + 2; index++)
            Write(RepoBlueprints($"b{index:D3}.json"), $$"""{ "name": "B{{index}}", "mode": "terminal" }""");

        var result = Store().Discover(_repo);
        Assert.AreEqual(BlueprintStore.MaxBlueprintsPerSource, result.Blueprints.Count);
        Assert.IsTrue(result.Diagnostics.Any(item => item.Code == BlueprintDiagnosticCode.LimitExceeded));
    }

    [TestMethod]
    public void IdAndBranchValidationRules()
    {
        Assert.IsTrue(BlueprintStore.IsValidId("a"));
        Assert.IsTrue(BlueprintStore.IsValidId("review_v1.2-agent"));
        foreach (var bad in new[] { "", ".", "..", ".hidden", "foo..bar", "foo/bar", "foo bar", "café", new string('a', 65) })
            Assert.IsFalse(BlueprintStore.IsValidId(bad), bad);

        Assert.IsTrue(BlueprintStore.IsValidBranchName("main"));
        Assert.IsTrue(BlueprintStore.IsValidBranchName("feat/inc-2658"));
        foreach (var bad in new[] { "-orphan", "a..b", "refs/heads.lock", "bad branch", "/lead", "trail/", "a//b", "a@{b", "a\\b", "a:b", ".dot/x", "x/.dot" })
            Assert.IsFalse(BlueprintStore.IsValidBranchName(bad), bad);

        Assert.IsTrue(BlueprintStore.IsValidLayoutName("agent-shell"));
        foreach (var bad in new[] { "", " lead", "../escape", "a/b", @"a\b", ".." })
            Assert.IsFalse(BlueprintStore.IsValidLayoutName(bad), bad);
    }

    // Launch plan

    [TestMethod]
    public void LaunchPlanResolvesWorktreeAgentWithTemplateSubstitutionAndNonFocusDefault()
    {
        var blueprint = new Blueprint
        {
            Id = "bugfix-agent", Name = "Bugfix Agent", Mode = BlueprintMode.WorktreeAgent, Layout = "agent-shell", Provider = BlueprintProvider.Claude,
            PromptTemplate = "Fix {{input}} on branch {{branch}} in {{repo}} (keep {{unknown}})", BaseBranch = "main",
            VerifyCommand = "swift test --filter {{input}}",
        };
        var worktrees = Path.Combine(_root, "worktrees");

        var plan = BlueprintLaunchPlan.Resolve(blueprint, _repo, new BlueprintLaunchOverrides { Branch = "feat/fix-login", Input = "AuthTests" }, worktrees);

        Assert.AreEqual("bugfix-agent", plan.BlueprintId);
        Assert.AreEqual(BlueprintMode.WorktreeAgent, plan.Mode);
        Assert.IsTrue(plan.UsesWorktree);
        Assert.AreEqual("feat/fix-login", plan.WorktreeBranch);
        Assert.AreEqual("main", plan.BaseBranch);
        Assert.AreEqual("agent-shell", plan.Layout);
        Assert.AreEqual(BlueprintProvider.Claude, plan.Provider);
        Assert.IsNull(plan.InitialCommand);
        Assert.AreEqual("Fix AuthTests on branch feat/fix-login in demo-repo (keep {{unknown}})", plan.AgentPrompt);
        Assert.AreEqual("swift test --filter AuthTests", plan.VerifyCommand);
        Assert.AreEqual(Path.Combine(worktrees, "demo-repo", "feat-fix-login"), plan.WorkingDirectory);
        Assert.AreEqual("Bugfix Agent", plan.WorkspaceTitle);
        Assert.IsFalse(plan.Select);
    }

    [TestMethod]
    public void LaunchPlanSinglePassSubstitutionPreventsNestedTemplateExpansion()
    {
        var blueprint = new Blueprint
        {
            Id = "review", Name = "Review", Mode = BlueprintMode.Agent, Provider = BlueprintProvider.Codex,
            PromptTemplate = "Task: {{input}} (repo={{repo}}, branch={{branch}})",
        };

        var plan = BlueprintLaunchPlan.Resolve(blueprint, _repo, new BlueprintLaunchOverrides { Branch = "main", Input = "literal {{repo}} and {{branch}}" });

        Assert.AreEqual("Task: literal {{repo}} and {{branch}} (repo=demo-repo, branch=main)", plan.AgentPrompt);
    }

    [TestMethod]
    public void LaunchPlanResolvesTerminalModeAndDefaultWorktreeBranch()
    {
        var blueprint = new Blueprint
        {
            Id = "test-runner", Name = "Test Runner", Mode = BlueprintMode.WorktreeTerminal,
            Command = "echo {{repo}}:{{branch}} {{input}}", BaseBranch = "develop",
        };

        var plan = BlueprintLaunchPlan.Resolve(blueprint, _repo, new BlueprintLaunchOverrides { Input = "smoke", Title = "Smoke Run", Select = true });

        Assert.IsTrue(plan.UsesWorktree);
        Assert.AreEqual("blueprint/test-runner", plan.WorktreeBranch);
        Assert.AreEqual("develop", plan.BaseBranch);
        Assert.IsNull(plan.Provider);
        Assert.IsNull(plan.AgentPrompt);
        Assert.AreEqual("echo demo-repo:blueprint/test-runner smoke", plan.InitialCommand);
        Assert.AreEqual("Smoke Run", plan.WorkspaceTitle);
        Assert.IsTrue(plan.Select);
    }

    [TestMethod]
    public void LaunchPlanAgentModeDefaultsProviderToClaudeAndUsesInputWhenPromptTemplateAbsent()
    {
        var blueprint = new Blueprint { Id = "quick-agent", Name = "Quick Agent", Mode = BlueprintMode.Agent };

        var plan = BlueprintLaunchPlan.Resolve(blueprint, _repo, new BlueprintLaunchOverrides { Input = "Explain this codebase" });

        Assert.IsFalse(plan.UsesWorktree);
        Assert.IsNull(plan.WorktreeBranch);
        Assert.AreEqual(BlueprintProvider.Claude, plan.Provider);
        Assert.AreEqual("Explain this codebase", plan.AgentPrompt);
        Assert.AreEqual(Path.GetFullPath(_repo), plan.WorkingDirectory);
    }

    [TestMethod]
    public void LaunchPlanStripsHiddenCharactersFromCommands()
    {
        var blueprint = new Blueprint { Id = "hidden", Name = "Hidden", Mode = BlueprintMode.Terminal, Command = "echo ‮hi​  " };

        Assert.AreEqual("echo hi", BlueprintLaunchPlan.Resolve(blueprint, _repo).InitialCommand);
    }

    [TestMethod]
    public void LaunchPlanRejectsUnsafeOverrides()
    {
        var blueprint = new Blueprint { Id = "safe", Name = "Safe", Mode = BlueprintMode.WorktreeAgent, PromptTemplate = "{{input}}" };

        BlueprintLaunchProblem Problem(string repoRoot, BlueprintLaunchOverrides? overrides = null) =>
            Assert.ThrowsExactly<BlueprintLaunchException>(() => BlueprintLaunchPlan.Resolve(blueprint, repoRoot, overrides)).Problem;

        Assert.AreEqual(BlueprintLaunchProblem.InvalidRepoRoot, Problem("relative/path"));
        Assert.AreEqual(BlueprintLaunchProblem.InvalidBranch, Problem(_repo, new BlueprintLaunchOverrides { Branch = "-evil-flag" }));
        Assert.AreEqual(BlueprintLaunchProblem.InvalidBaseBranch, Problem(_repo, new BlueprintLaunchOverrides { BaseBranch = "a..b" }));
        Assert.AreEqual(BlueprintLaunchProblem.InvalidLayout, Problem(_repo, new BlueprintLaunchOverrides { Layout = "../escape" }));
        Assert.AreEqual(BlueprintLaunchProblem.InvalidInput, Problem(_repo, new BlueprintLaunchOverrides { Input = "hello‮world" }));
        Assert.AreEqual(BlueprintLaunchProblem.InvalidTitle, Problem(_repo, new BlueprintLaunchOverrides { Title = new string('t', 121) }));
    }

    // Control methods

    [TestMethod]
    public void BlueprintListReturnsDiscoveredBlueprintsAndDiagnostics()
    {
        Write(RepoBlueprints("dev.json"), """{ "id": "dev", "name": "Dev", "mode": "terminal", "command": "npm run dev" }""");
        Write(RepoBlueprints("broken.json"), "{ broken");

        var payload = (Dictionary<string, object?>)BlueprintControl.List(Params(new { repo = _repo }), Store());

        var blueprints = (List<Dictionary<string, object?>>)payload["blueprints"]!;
        var diagnostics = (List<Dictionary<string, object?>>)payload["diagnostics"]!;
        Assert.AreEqual(1, blueprints.Count);
        Assert.AreEqual("dev", blueprints[0]["id"]);
        Assert.AreEqual("terminal", blueprints[0]["mode"]);
        Assert.AreEqual("repo", blueprints[0]["source"]);
        Assert.AreEqual(1, blueprints[0]["schema_version"]);
        Assert.AreEqual("npm run dev", blueprints[0]["command"]);
        Assert.AreEqual(1, diagnostics.Count);
        Assert.AreEqual("malformedJSON", diagnostics[0]["code"]);
    }

    [TestMethod]
    public void BlueprintListWithoutARepoListsTheUsersAndRefusesABadOne()
    {
        Write(Path.Combine(_userDirectory, "mine.json"), """{ "name": "Mine", "mode": "agent", "promptTemplate": "Hi {{input}}" }""");

        var payload = (Dictionary<string, object?>)BlueprintControl.List(Params(new { }), Store());
        Assert.IsNull(payload["repo"]);
        var mine = ((List<Dictionary<string, object?>>)payload["blueprints"]!).Single();
        Assert.AreEqual("user", mine["source"]);
        Assert.AreEqual("Hi {{input}}", mine["prompt_template"]);

        Assert.AreEqual("not_found", Assert.ThrowsExactly<ControlException>(() => BlueprintControl.List(Params(new { repo = Path.Combine(_root, "missing") }), Store())).Code);
        Assert.AreEqual("invalid_params", Assert.ThrowsExactly<ControlException>(() => BlueprintControl.List(Params(new { repo = 5 }), Store())).Code);
    }

    [TestMethod]
    public void BlueprintLaunchChecksItsParametersBeforeCreatingAnything()
    {
        Write(RepoBlueprints("dev.json"), """{ "id": "dev", "name": "Dev", "mode": "terminal", "command": "npm run dev" }""");
        Write(RepoBlueprints("wt.json"), """{ "id": "wt", "name": "Worktree", "mode": "worktreeTerminal" }""");

        string Code(object request) =>
            Assert.ThrowsExactly<ControlException>(() => BlueprintControl.PrepareLaunch(Params(request), Store(), Path.Combine(_root, "worktrees"))).Code;

        Assert.AreEqual("invalid_params", Code(new { repo = _repo }));
        Assert.AreEqual("invalid_params", Code(new { id = "../x", repo = _repo }));
        Assert.AreEqual("invalid_params", Code(new { id = "dev" }));
        Assert.AreEqual("not_found", Code(new { id = "dev", repo = Path.Combine(_root, "missing") }));
        Assert.AreEqual("invalid_params", Code(new { id = "dev", repo = _repo, provider = "gemini" }));
        Assert.AreEqual("blueprint_not_found", Code(new { id = "nope", repo = _repo }));
        Assert.AreEqual("not_a_git_repo", Code(new { id = "wt", repo = _repo }));
        Assert.AreEqual("invalid_params", Code(new { id = "dev", repo = _repo, branch = "-bad" }));
        Assert.AreEqual("invalid_params", Code(new { id = "dev", repo = _repo, input = "a\u0000b" }));
    }

    [TestMethod]
    public void BlueprintLaunchResolvesAPlanThatDoesNotSelect()
    {
        Write(RepoBlueprints("dev.json"), """{ "id": "dev", "name": "Dev", "mode": "terminal", "command": "npm run dev {{input}}", "layout": "agent-shell" }""");

        var launch = BlueprintControl.PrepareLaunch(Params(new { id = "dev", repo = _repo, input = "now", title = "Mine", wait_for_setup = true }), Store(), Path.Combine(_root, "worktrees"));

        Assert.IsNull(launch.GitRoot);
        Assert.IsTrue(launch.WaitForSetup);
        Assert.IsFalse(launch.Plan.Select);
        Assert.AreEqual("npm run dev now", launch.Plan.InitialCommand);
        Assert.AreEqual("Mine", launch.Plan.WorkspaceTitle);
        Assert.AreEqual("agent-shell", launch.Plan.Layout);
        Assert.AreEqual(Path.GetFullPath(_repo), launch.Plan.WorkingDirectory);
    }

    [TestMethod]
    public void ALayoutIsFoundSavedFirstThenAsABuiltInPresetById()
    {
        var previous = Layouts.Folder;
        Layouts.Folder = Path.Combine(_root, "layouts");
        try
        {
            Assert.IsNull(BlueprintControl.FindLayout("mine"));
            Assert.AreSame(Layouts.Presets.First(item => item.Name == "Agent and Shell").Layout, BlueprintControl.FindLayout("agent-shell"));
            Assert.AreSame(Layouts.Presets.First(item => item.Name == "Three Agents").Layout, BlueprintControl.FindLayout("three-agents"));

            var saved = new LayoutPane([new LayoutSurface(Name: "shell")]);
            Layouts.Save("agent-shell", saved, force: false);
            Layouts.Save("mine", saved, force: false);
            Assert.AreEqual("shell", ((LayoutPane)BlueprintControl.FindLayout("mine")!).Surfaces[0].Name);
            Assert.AreEqual("shell", ((LayoutPane)BlueprintControl.FindLayout("agent-shell")!).Surfaces[0].Name);
        }
        finally { Layouts.Folder = previous; }
    }
}
