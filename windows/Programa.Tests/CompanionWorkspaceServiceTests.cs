using System.Text;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>The phone's workspace requests (MobileChat/WorkspaceWire.swift): the JSON Swift's default coders write and
/// read, the three permission tiers, and the GitHub clone checks, against a host that stands in for this PC's windows.</summary>
[TestClass]
public sealed class CompanionWorkspaceServiceTests
{
    private static readonly Guid Workspace = Guid.Parse("6F9619FF-8B86-D011-B42D-00C04FC964FF");
    private static readonly Guid Surface = Guid.Parse("0A1B2C3D-4E5F-4061-8273-8495A6B7C8D9");
    private static readonly Guid Request = Guid.Parse("11111111-2222-4333-8444-555555555555");
    private const string W = "6F9619FF-8B86-D011-B42D-00C04FC964FF";
    private const string S = "0A1B2C3D-4E5F-4061-8273-8495A6B7C8D9";
    private const string R = "11111111-2222-4333-8444-555555555555";

    private static readonly CompanionGrant Off = CompanionGrant.None;
    private static readonly CompanionGrant View = new(true, false, false, WorkspaceScope.AllowedFolders);
    private static readonly CompanionGrant Control = new(true, true, false, WorkspaceScope.AllowedFolders);

    private string _directory = "";

    [TestInitialize]
    public void Create()
    {
        _directory = Path.Combine(Path.GetTempPath(), "programa-workspaces-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_directory);
    }

    [TestCleanup]
    public void Remove()
    {
        if (Directory.Exists(_directory)) GitHubClone.DeleteTree(_directory);
    }

    private static WorkspaceRequest? Decode(string inner) =>
        (CompanionWire.Decode(Encoding.UTF8.GetBytes("{\"workspace\":{\"_0\":" +
            inner.Replace("$R", R).Replace("$W", W).Replace("$S", S) + "}}")) as CompanionWire.Request.Workspace)?.Value;

    private static JsonObject Answer(WorkspaceResponse response) =>
        (JsonObject)JsonNode.Parse(CompanionWire.WorkspaceAnswer(response))!["workspace"]!["_0"]!;

    [TestMethod]
    public void DecodesEveryWorkspaceRequestInSwiftsShape()
    {
        Assert.IsInstanceOfType<WorkspaceRequest.Snapshot>(Decode("""{"snapshot":{}}"""));
        var create = (Decode("""{"create":{"_0":{"id":"$R","mode":"worktreeAgent","target":{"repository":{"id":"$W"}},"branch":"feat/x","provider":"codex","prompt":"fix it"}}}""") as WorkspaceRequest.Create)?.Spec;
        Assert.AreEqual(Request, create?.Id);
        Assert.AreEqual(WorkspaceCreateMode.WorktreeAgent, create?.Mode);
        Assert.AreEqual(new WorkspaceCreateTarget.Repository(Workspace), create?.Target);
        Assert.AreEqual(GlobalChatProvider.Codex, create?.Provider);
        Assert.AreEqual("fix it", create?.Prompt);
        Assert.IsNull(create?.Title);
        var atPath = (Decode("""{"create":{"_0":{"id":"$R","mode":"terminal","target":{"path":{"_0":"C:\\code\\api"}}}}}""") as WorkspaceRequest.Create)?.Spec;
        Assert.AreEqual(new WorkspaceCreateTarget.AtPath(@"C:\code\api"), atPath?.Target);
        var inRepo = (Decode("""{"create":{"_0":{"id":"$R","mode":"agent","target":{"workspaceRepo":{"workspaceID":"$W"}}}}}""") as WorkspaceRequest.Create)?.Spec;
        Assert.AreEqual(new WorkspaceCreateTarget.WorkspaceRepo(Workspace), inRepo?.Target);
        Assert.AreEqual("darkroom/programa", (Decode("""{"inspectGitHubRepo":{"slug":"darkroom/programa"}}""") as WorkspaceRequest.InspectGitHubRepo)?.Slug);
        var clone = (Decode("""{"cloneAndCreate":{"_0":{"id":"$R","slug":"a/b","destination":"C:\\Users\\me\\Developer\\b","mode":"terminal","title":"B"}}}""") as WorkspaceRequest.CloneAndCreate)?.Spec;
        Assert.AreEqual(@"C:\Users\me\Developer\b", clone?.Destination);
        Assert.AreEqual("B", clone?.Title);
        Assert.AreEqual(new WorkspaceRequest.Rename(Workspace, "api"), Decode("""{"rename":{"workspaceID":"$W","title":"api"}}"""));
        Assert.AreEqual(new WorkspaceRequest.Close(Workspace), Decode("""{"close":{"workspaceID":"$W"}}"""));
        var pane = (Decode("""{"createPane":{"_0":{"id":"$R","workspaceID":"$W","direction":"down","command":"npm test"}}}""") as WorkspaceRequest.CreatePane)?.Spec;
        Assert.AreEqual(PaneSplitDirection.Down, pane?.Direction);
        Assert.AreEqual("npm test", pane?.Command);
        Assert.AreEqual(new WorkspaceRequest.ClosePane(Workspace, Surface), Decode("""{"closePane":{"workspaceID":"$W","surfaceID":"$S"}}"""));
        Assert.AreEqual(new WorkspaceRequest.Terminal(Workspace, Surface, null), Decode("""{"terminal":{"workspaceID":"$W","surfaceID":"$S"}}"""));
        Assert.AreEqual(new WorkspaceRequest.Terminal(Workspace, Surface, Request), Decode("""{"terminal":{"workspaceID":"$W","surfaceID":"$S","promptID":"$R"}}"""));
        var input = Decode("""{"input":{"workspaceID":"$W","surfaceID":"$S","input":{"text":{"_0":"ls"}},"id":"$R"}}""") as WorkspaceRequest.Input;
        Assert.AreEqual(new LiveTerminalInput.Text("ls"), input?.Typed);
        Assert.AreEqual(Request, input?.Id);
        Assert.AreEqual(new WorkspaceRequest.AnswerPrompt(Request, true), Decode("""{"answerPrompt":{"promptID":"$R","allow":true}}"""));
        Assert.AreEqual(new WorkspaceRequest.PickPrompt(Request, 2), Decode("""{"pickPrompt":{"promptID":"$R","number":2}}"""));
        Assert.AreEqual(new WorkspaceRequest.ChooseAsk(Request, 1), Decode("""{"chooseAsk":{"cardID":"$R","option":1}}"""));
        Assert.AreEqual(new WorkspaceRequest.ShipPR(Workspace, "abc"), Decode("""{"shipPR":{"workspaceID":"$W","headSHA":"abc"}}"""));
        Assert.AreEqual(new WorkspaceRequest.ScheduleUsageLimitResume(Request), Decode("""{"scheduleUsageLimitResume":{"actionID":"$R"}}"""));
        Assert.AreEqual(new WorkspaceRequest.DismissAttention(Request), Decode("""{"dismissAttention":{"id":"$R"}}"""));
        Assert.AreEqual(new WorkspaceRequest.Diff(Workspace, Surface), Decode("""{"diff":{"workspaceID":"$W","surfaceID":"$S"}}"""));
        Assert.AreEqual(new WorkspaceRequest.ReviewComment(Workspace, Surface, "a.cs", 1, 3, "why?"),
            Decode("""{"reviewComment":{"workspaceID":"$W","surfaceID":"$S","filePath":"a.cs","startLine":1,"endLine":3,"text":"why?"}}"""));
        Assert.AreEqual(new WorkspaceRequest.ReviewRemoveComment(Workspace, Surface, Request),
            Decode("""{"reviewRemoveComment":{"workspaceID":"$W","surfaceID":"$S","commentID":"$R"}}"""));
        Assert.AreEqual(new WorkspaceRequest.ReviewSend(Workspace, Surface), Decode("""{"reviewSend":{"workspaceID":"$W","surfaceID":"$S"}}"""));
        Assert.AreEqual(new WorkspaceRequest.AskToFix(Workspace, Surface, "a.cs"), Decode("""{"askToFix":{"workspaceID":"$W","surfaceID":"$S","filePath":"a.cs"}}"""));
        Assert.AreEqual(new WorkspaceRequest.RevertFile(Workspace, Surface, "a.cs", "r1"),
            Decode("""{"revertFile":{"workspaceID":"$W","surfaceID":"$S","filePath":"a.cs","revision":"r1"}}"""));
        Assert.AreEqual(new WorkspaceRequest.AskToFix(Workspace, Surface, "a.cs", "w1"),
            Decode("""{"askToFix":{"workspaceID":"$W","surfaceID":"$S","filePath":"a.cs","worktree":"w1"}}"""));
        Assert.AreEqual(new WorkspaceRequest.StopPort(Workspace, 4321), Decode("""{"stopPort":{"workspaceID":"$W","pid":4321}}"""));
        Assert.AreEqual(new WorkspaceRequest.SearchRepositories("api"), Decode("""{"searchRepositories":{"query":"api"}}"""));
    }

    [TestMethod]
    public void RefusesMalformedWorkspaceRequests()
    {
        Assert.IsNull(Decode("""{"unknown":{}}"""));
        Assert.IsNull(Decode("""{"snapshot":{},"close":{}}"""));
        Assert.IsNull(Decode("""{"create":{"_0":{"id":"$R","mode":"shell","target":{"path":{"_0":"C:\\x"}}}}}"""));
        Assert.IsNull(Decode("""{"create":{"_0":{"id":"$R","mode":"agent","target":{"path":{"_0":"C:\\x"}},"provider":"gemini"}}}"""));
        Assert.IsNull(Decode("""{"createPane":{"_0":{"id":"$R","workspaceID":"$W","direction":"left"}}}"""));
        Assert.IsNull(Decode("""{"close":{"workspaceID":"not-a-uuid"}}"""));
        Assert.IsNull(Decode("""{"pickPrompt":{"promptID":"$R","number":"2"}}"""));
        // Older companion requests still decode as before.
        Assert.IsInstanceOfType<CompanionWire.Request.List>(CompanionWire.Decode("""{"list":{}}"""u8.ToArray()));
        Assert.IsInstanceOfType<CompanionWire.Request.Global>(CompanionWire.Decode("""{"global":{"_0":{"snapshot":{}}}}"""u8.ToArray()));
    }

    private static RemoteWorkspaceSnapshot Sample(DateTimeOffset date) => new("DESKTOP-1", RemoteHostPlatform.Windows,
        CompanionWorkspaceService.Capabilities(View, canCloneGitHub: true),
        [new RemoteWorkspace(Workspace, null, "api", @"C:\code\api", @"C:\code\api", "main", false, true, 2,
            new RemotePullRequest(12, "#12", RemotePullRequestStatus.Open, RemotePullRequestChecks.Pass, CanShip: true), [new RemotePort(3000, 77, "node")],
            [new RemoteSurface(Surface, null, "pwsh", GlobalChatProvider.Claude, GlobalChatActivity.Blocked,
                new GlobalChatPrompt(Request, GlobalChatPromptKind.Permission, "Permission to run: ls"), true)])],
        [new RemoteRepository(Request, "api", @"~\code\api", RemoteRepositorySource.OpenWorkspace)],
        ["dev"],
        [new WorkspaceAttentionItem(Request, WorkspaceAttentionKind.ReadyPR, Workspace, null, "api", null, date)]);

    [TestMethod]
    public void EncodesWorkspaceAnswersInSwiftsShape()
    {
        var reference = new DateTimeOffset(2001, 1, 1, 0, 0, 10, TimeSpan.Zero);
        var snapshot = Answer(new WorkspaceResponse.Snapshot(Sample(reference)))["snapshot"]!["_0"]!;
        Assert.AreEqual("DESKTOP-1", snapshot["hostName"]!.GetValue<string>());
        Assert.AreEqual("windows", snapshot["hostPlatform"]!.GetValue<string>());
        Assert.AreEqual(0, snapshot["artifacts"]!.AsArray().Count);
        Assert.AreEqual("dev", snapshot["layouts"]![0]!.GetValue<string>());
        var workspace = snapshot["workspaces"]![0]!.AsObject();
        Assert.AreEqual(W, workspace["id"]!.GetValue<string>());
        Assert.IsFalse(workspace.ContainsKey("referenceID"));
        // Swift's synthesized decoder needs every non-optional key, even ones holding their default.
        Assert.IsFalse(workspace["isWorktree"]!.GetValue<bool>());
        Assert.IsTrue(workspace["isPinned"]!.GetValue<bool>());
        Assert.AreEqual(2, workspace["unreadCount"]!.GetValue<int>());
        Assert.AreEqual("open", workspace["pullRequest"]!["status"]!.GetValue<string>());
        Assert.AreEqual("pass", workspace["pullRequest"]!["checks"]!.GetValue<string>());
        Assert.IsTrue(workspace["pullRequest"]!["canShip"]!.GetValue<bool>());
        Assert.AreEqual(3000, workspace["ports"]![0]!["port"]!.GetValue<int>());
        var surface = workspace["surfaces"]![0]!.AsObject();
        Assert.AreEqual(S, surface["id"]!.GetValue<string>());
        Assert.IsFalse(surface.ContainsKey("paneID"));
        Assert.AreEqual("claude", surface["provider"]!.GetValue<string>());
        Assert.AreEqual("blocked", surface["activity"]!.GetValue<string>());
        Assert.AreEqual("permission", surface["prompt"]!["kind"]!.GetValue<string>());
        Assert.IsTrue(surface["isFocused"]!.GetValue<bool>());
        Assert.AreEqual("openWorkspace", snapshot["repositories"]![0]!["source"]!.GetValue<string>());
        var attention = snapshot["attention"]![0]!;
        Assert.AreEqual("readyPR", attention["kind"]!.GetValue<string>());
        // Dates are seconds since 2001-01-01, as Swift's default date strategy.
        Assert.AreEqual(10d, attention["date"]!.GetValue<double>());
        var capabilities = snapshot["capabilities"]!;
        Assert.IsTrue(capabilities["canView"]!.GetValue<bool>());
        Assert.IsTrue(capabilities["canDiff"]!.GetValue<bool>());
        Assert.IsFalse(capabilities["canControl"]!.GetValue<bool>());
        Assert.IsFalse(capabilities["canCloneGitHub"]!.GetValue<bool>());
        Assert.IsTrue(capabilities["supportsPush"]!.GetValue<bool>());

        var created = Answer(new WorkspaceResponse.Created(Workspace, Sample(reference)))["created"]!;
        Assert.AreEqual(W, created["workspaceID"]!.GetValue<string>());
        Assert.IsNotNull(created["snapshot"]!["capabilities"]);
        var preview = Answer(new WorkspaceResponse.GitHubPreview(new GitHubRepoPreview("a/b", GitHubVisibility.Private, false, null, @"C:\d\b")))["githubPreview"]!["_0"]!.AsObject();
        Assert.AreEqual("PRIVATE", preview["visibility"]!.GetValue<string>());
        Assert.IsFalse(preview.ContainsKey("existingPath"));
        var terminal = Answer(new WorkspaceResponse.Terminal(new GlobalChatTerminal(Workspace, Surface, "pwsh", "$ "), CutOff: true))["terminal"]!["_0"]!;
        Assert.IsTrue(terminal["cutOff"]!.GetValue<bool>());
        Assert.AreEqual("""{"workspace":{"_0":{"inputDelivered":{}}}}""", Encoding.UTF8.GetString(CompanionWire.WorkspaceAnswer(new WorkspaceResponse.InputDelivered())));
        Assert.AreEqual("""{"workspace":{"_0":{"failure":{"_0":"readOnly"}}}}""",
            Encoding.UTF8.GetString(CompanionWire.WorkspaceAnswer(new WorkspaceResponse.Failure(WorkspaceIssue.ReadOnly))));
        Assert.AreEqual("lastWorkspace", Answer(new WorkspaceResponse.Failure(WorkspaceIssue.LastWorkspace))["failure"]!["_0"]!.GetValue<string>());
        Assert.AreEqual("ghUnavailable", Answer(new WorkspaceResponse.Failure(WorkspaceIssue.GhUnavailable))["failure"]!["_0"]!.GetValue<string>());
        Assert.AreEqual(1, Answer(new WorkspaceResponse.Repositories([new RemoteRepository(Request, "api", "~", RemoteRepositorySource.Discovered)]))["repositories"]!["_0"]!.AsArray().Count);
    }

    [TestMethod]
    public void EveryRequestFollowsTheThreeTiers()
    {
        WorkspaceRequest[] reads =
        [
            new WorkspaceRequest.Snapshot(), new WorkspaceRequest.Terminal(Workspace, Surface, null), new WorkspaceRequest.Diff(Workspace, Surface),
            new WorkspaceRequest.SearchRepositories("api"),
        ];
        WorkspaceRequest[] changes =
        [
            new WorkspaceRequest.Create(new WorkspaceCreateSpec(Request, WorkspaceCreateMode.Terminal, new WorkspaceCreateTarget.Repository(Request))),
            new WorkspaceRequest.InspectGitHubRepo("a/b"),
            new WorkspaceRequest.CloneAndCreate(new WorkspaceCloneSpec(Request, "a/b", @"C:\d\b", WorkspaceCreateMode.Terminal)),
            new WorkspaceRequest.Rename(Workspace, "x"), new WorkspaceRequest.Close(Workspace),
            new WorkspaceRequest.CreatePane(new WorkspacePaneCreateSpec(Request, Workspace, PaneSplitDirection.Tab)),
            new WorkspaceRequest.ClosePane(Workspace, Surface), new WorkspaceRequest.Input(Workspace, Surface, new LiveTerminalInput.Text("x"), Request, null),
            new WorkspaceRequest.AnswerPrompt(Request, true), new WorkspaceRequest.PickPrompt(Request, 1), new WorkspaceRequest.ChooseAsk(Request, 0),
            new WorkspaceRequest.ShipPR(Workspace, "a"), new WorkspaceRequest.ScheduleUsageLimitResume(Request), new WorkspaceRequest.DismissAttention(Request),
            new WorkspaceRequest.ReviewComment(Workspace, Surface, "a", 1, 1, "x"), new WorkspaceRequest.ReviewRemoveComment(Workspace, Surface, Request),
            new WorkspaceRequest.ReviewSend(Workspace, Surface), new WorkspaceRequest.AskToFix(Workspace, Surface, "a"),
            new WorkspaceRequest.RevertFile(Workspace, Surface, "a", "r"), new WorkspaceRequest.StopPort(Workspace, 100),
        ];
        Assert.AreEqual(24, reads.Length + changes.Length);
        foreach (var request in reads.Concat(changes)) Assert.AreEqual(WorkspaceIssue.Disabled, CompanionWorkspaceService.Gate(request, Off), request.ToString());
        foreach (var request in reads) Assert.IsNull(CompanionWorkspaceService.Gate(request, View), request.ToString());
        foreach (var request in changes) Assert.AreEqual(WorkspaceIssue.ReadOnly, CompanionWorkspaceService.Gate(request, View), request.ToString());
        foreach (var request in reads.Concat(changes)) Assert.IsNull(CompanionWorkspaceService.Gate(request, Control), request.ToString());
        // The Global chat grants nothing here on its own.
        Assert.AreEqual(WorkspaceIssue.Disabled, CompanionWorkspaceService.Gate(new WorkspaceRequest.Snapshot(), new CompanionGrant(false, false, true, WorkspaceScope.AllowedFolders)));
        Assert.IsFalse(CompanionWorkspaceService.Capabilities(Off, true).CanView);
        Assert.IsTrue(CompanionWorkspaceService.Capabilities(Control, true).CanCloneGitHub);
        Assert.IsFalse(CompanionWorkspaceService.Capabilities(Control, false).CanCloneGitHub);
    }

    [TestMethod]
    public async Task TheServiceAnswersDisabledOrReadOnlyWithoutTouchingThePC()
    {
        var host = new FakeHost(_directory);
        var service = new CompanionWorkspaceService(host);
        var rename = new WorkspaceRequest.Rename(Workspace, "x");
        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.Disabled), await service.HandleAsync(rename, () => Off, CancellationToken.None));
        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.ReadOnly), await service.HandleAsync(rename, () => View, CancellationToken.None));
        Assert.AreEqual(0, host.Renamed);
        var snapshot = await service.HandleAsync(new WorkspaceRequest.Snapshot(), () => View, CancellationToken.None) as WorkspaceResponse.Snapshot;
        Assert.AreEqual(RemoteHostPlatform.Windows, snapshot?.Value.HostPlatform);
        Assert.IsTrue(snapshot?.Value.Capabilities.CanControl == false);
        Assert.IsInstanceOfType<WorkspaceResponse.Snapshot>(await service.HandleAsync(rename, () => Control, CancellationToken.None));
        Assert.AreEqual(1, host.Renamed);
    }

    [TestMethod]
    public async Task ARetriedCreateMakesOneWorkspace()
    {
        var host = new FakeHost(_directory);
        var service = new CompanionWorkspaceService(host);
        var create = new WorkspaceRequest.Create(new WorkspaceCreateSpec(Request, WorkspaceCreateMode.Terminal, new WorkspaceCreateTarget.AtPath(_directory)));
        var first = await service.HandleAsync(create, () => Control, CancellationToken.None) as WorkspaceResponse.Created;
        var again = await service.HandleAsync(create, () => Control, CancellationToken.None) as WorkspaceResponse.Created;
        Assert.IsNotNull(first);
        Assert.AreEqual(first.WorkspaceId, again?.WorkspaceId);
        Assert.AreEqual(1, host.Created);
    }

    [TestMethod]
    public async Task AccessLostDuringACreateIsNotReportedAsSuccess()
    {
        var host = new FakeHost(_directory);
        var grant = Control;
        host.DuringCreate = () => grant = Off;
        var service = new CompanionWorkspaceService(host);
        var create = new WorkspaceRequest.Create(new WorkspaceCreateSpec(Request, WorkspaceCreateMode.Terminal, new WorkspaceCreateTarget.AtPath(_directory)));
        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.Disabled), await service.HandleAsync(create, () => grant, CancellationToken.None));
    }

    [TestMethod]
    public void NewWorkspacesOpenOnlyInsideTheAllowedFolders()
    {
        var roots = new[] { _directory };
        var inside = Path.Combine(_directory, "api");
        Assert.AreEqual(Path.GetFullPath(inside), CompanionWorkspaceService.AllowedDirectory(inside, roots));
        Assert.AreEqual(Path.GetFullPath(_directory), CompanionWorkspaceService.AllowedDirectory(_directory + Path.DirectorySeparatorChar, roots));
        Assert.IsNull(CompanionWorkspaceService.AllowedDirectory(Path.Combine(_directory, ".hidden", "x"), roots));
        Assert.IsNull(CompanionWorkspaceService.AllowedDirectory(Path.Combine(_directory, "..", "elsewhere"), roots));
        Assert.IsNull(CompanionWorkspaceService.AllowedDirectory(_directory + "-sibling", roots));
        Assert.IsNull(CompanionWorkspaceService.AllowedDirectory("relative", roots));
        // Credential folders stay out of reach even when a root sits inside one.
        var ssh = Path.Combine(_directory, ".ssh");
        Assert.IsNull(CompanionWorkspaceService.AllowedDirectory(ssh, [ssh]));
        Assert.IsNull(CompanionWorkspaceService.AllowedDirectory(Path.Combine(_directory, ".claude"), [Path.Combine(_directory, ".claude")]));
    }

    [TestMethod]
    public async Task APathOutsideTheScopeIsRefused()
    {
        var host = new FakeHost(_directory);
        var service = new CompanionWorkspaceService(host);
        var outside = new WorkspaceRequest.Create(new WorkspaceCreateSpec(Request, WorkspaceCreateMode.Terminal,
            new WorkspaceCreateTarget.AtPath(Path.Combine(Path.GetTempPath(), "programa-not-allowed"))));
        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.Invalid), await service.HandleAsync(outside, () => Control, CancellationToken.None));
        Assert.AreEqual(0, host.Created);
    }

    [TestMethod]
    public void CreationFieldsAreChecked()
    {
        Assert.AreEqual("api", CompanionWorkspaceService.ValidTitle("  api "));
        Assert.IsNull(CompanionWorkspaceService.ValidTitle("a\nb"));
        Assert.IsNull(CompanionWorkspaceService.ValidTitle(new string('x', CompanionWorkspaceService.MaximumTitleBytes + 1)));
        Assert.IsTrue(CompanionWorkspaceService.ValidBranch("feat/phone-1.2"));
        Assert.IsFalse(CompanionWorkspaceService.ValidBranch("-x"));
        Assert.IsFalse(CompanionWorkspaceService.ValidBranch("a..b"));
        Assert.IsFalse(CompanionWorkspaceService.ValidBranch("a b"));
        Assert.IsNull(CompanionWorkspaceService.ValidCommand("ls\r\nrm"));
        // A prompt needs an agent to read it.
        Assert.AreEqual(WorkspaceIssue.Invalid, CompanionWorkspaceService.Invalid(null, null, null, null, null, "hi", WorkspaceCreateMode.Terminal, null));
        Assert.IsNull(CompanionWorkspaceService.Invalid(null, null, null, null, null, "hi", WorkspaceCreateMode.Agent, GlobalChatProvider.Claude));
    }

    [TestMethod]
    public void OnlyAWholeApprovalCommandCanBeAllowedFromAPreview()
    {
        Assert.IsTrue(CompanionWorkspaceService.ReportsWholeCommand(new GlobalChatPrompt(Request, GlobalChatPromptKind.Permission, "Permission to run: ls -la")));
        Assert.IsFalse(CompanionWorkspaceService.ReportsWholeCommand(new GlobalChatPrompt(Request, GlobalChatPromptKind.Permission, "Permission to run: rm …")));
        Assert.IsFalse(CompanionWorkspaceService.ReportsWholeCommand(new GlobalChatPrompt(Request, GlobalChatPromptKind.Question, "Permission to run: ls")));
    }

    [TestMethod]
    public void GitHubSlugsAreCheckedBeforeAnythingRuns()
    {
        foreach (var slug in new[] { "darkroom/programa", "a-b/c.d_e", "A1/b2" }) Assert.IsTrue(GitHubClone.IsValidSlug(slug), slug);
        foreach (var slug in new[] { "", "a", "a/b/c", "../b", "a/..", "./b", "a b/c", "a/b;rm", "a/$(x)", "-a/b", "a/--upload-pack=x", "a\\b", "a/b\n" })
            Assert.IsFalse(GitHubClone.IsValidSlug(slug), slug);
        Assert.AreEqual("a/b", GitHubClone.SlugFromRemote("https://github.com/a/b.git"));
        Assert.AreEqual("a/b", GitHubClone.SlugFromRemote("git@github.com:a/b.git"));
        Assert.IsNull(GitHubClone.SlugFromRemote("https://gitlab.com/a/b.git"));
        var destinations = GitHubClone.Destinations("owner/name", _directory);
        Assert.AreEqual(Path.Combine(_directory, "name"), destinations[0]);
        Assert.AreEqual(Path.Combine(_directory, "name-owner"), destinations[1]);
    }

    [TestMethod]
    public async Task InspectingAsksGhForOneRepositoryAsOneArgument()
    {
        var calls = new List<IReadOnlyList<string>>();
        Task<(int, string, string)> Run(string file, IReadOnlyList<string> arguments, CancellationToken _)
        {
            calls.Add(arguments);
            return Task.FromResult((0, """{"id":"R_1","nameWithOwner":"Owner/Name","visibility":"PUBLIC","isFork":true}""", ""));
        }
        var inspection = await GitHubClone.InspectAsync("owner/name", [], _directory, "gh", Run, CancellationToken.None);
        CollectionAssert.AreEqual(new[] { "repo", "view", "github.com/owner/name", "--json", "id,nameWithOwner,visibility,isFork" }, calls[0].ToArray());
        Assert.AreEqual("Owner/Name", inspection.Preview?.Slug);
        Assert.AreEqual(GitHubVisibility.Public, inspection.Preview?.Visibility);
        Assert.IsTrue(inspection.Preview?.IsFork == true);
        Assert.AreEqual(Path.Combine(_directory, "Developer", "Name"), inspection.Preview?.CloneDestination);
        var invalid = await GitHubClone.InspectAsync("owner/name;x", [], _directory, "gh", Run, CancellationToken.None);
        Assert.AreEqual(WorkspaceIssue.Invalid, invalid.Issue);
        Assert.AreEqual(1, calls.Count);
    }

    [TestMethod]
    public async Task ACloneGoesOnlyWhereThePreviewOfferedAndRollsBackOnFailure()
    {
        var offered = Path.Combine(_directory, "Developer", "name");
        Task<(int, string, string)> Succeed(string file, IReadOnlyList<string> arguments, CancellationToken _)
        {
            Directory.CreateDirectory(Path.Combine(arguments[3], ".git"));
            File.WriteAllText(Path.Combine(arguments[3], ".git", "config"), "[remote \"origin\"]\n\turl = https://github.com/owner/name.git\n");
            return Task.FromResult((0, "", ""));
        }
        Task<(int, string, string)> Fail(string file, IReadOnlyList<string> arguments, CancellationToken _)
        {
            File.WriteAllText(Path.Combine(arguments[3], "partial"), "x");
            return Task.FromResult((1, "", "network"));
        }
        var elsewhere = await GitHubClone.CloneAsync("owner/name", Path.Combine(_directory, "elsewhere"), _directory, "gh", Succeed, CancellationToken.None);
        Assert.AreEqual(WorkspaceIssue.Invalid, elsewhere.Issue);
        var failed = await GitHubClone.CloneAsync("owner/name", offered, _directory, "gh", Fail, CancellationToken.None);
        Assert.AreEqual(WorkspaceIssue.CloneFailed, failed.Issue);
        Assert.IsFalse(Directory.Exists(offered));
        var cloned = await GitHubClone.CloneAsync("owner/name", offered, _directory, "gh", Succeed, CancellationToken.None);
        Assert.AreEqual(offered, cloned.Path);
        var taken = await GitHubClone.CloneAsync("owner/name", offered, _directory, "gh", Succeed, CancellationToken.None);
        Assert.AreEqual(WorkspaceIssue.DestinationTaken, taken.Issue);
        Assert.IsTrue(Directory.Exists(offered));
    }

    /// <summary>This PC as the service sees it: one root, counted changes, nothing on screen.</summary>
    internal sealed class FakeHost(string root) : ICompanionWorkspaceHost
    {
        internal int Created, Renamed, ChatRequests;
        internal Action? DuringCreate;

        public string HostName => "DESKTOP-1";
        public bool CanCloneGitHub => false;
        public string DeveloperRoot => root;
        public IReadOnlyList<RemoteWorkspace> Workspaces() => [];
        public IReadOnlyList<RemoteRepository> Repositories(bool discovered) => [];
        public IReadOnlyList<string> Layouts() => [];
        public IReadOnlyList<WorkspaceAttentionItem> Attention() => [];
        public IReadOnlyList<string> KnownRoots() => [root];
        public string? RepositoryPath(Guid repositoryId, bool discovered) => null;
        public string? WorkspaceRepository(Guid workspaceId) => null;
        public bool DirectoryExists(string path) => Directory.Exists(path);

        public Task<(Guid? WorkspaceId, WorkspaceIssue? Issue)> CreateAsync(string directory, WorkspaceCreateSpec spec, Func<bool> stillAllowed)
        {
            Created++;
            DuringCreate?.Invoke();
            return Task.FromResult<(Guid?, WorkspaceIssue?)>((Guid.NewGuid(), null));
        }

        public WorkspaceIssue? Rename(Guid workspaceId, string title)
        {
            Renamed++;
            return null;
        }

        public WorkspaceIssue? Close(Guid workspaceId) => WorkspaceIssue.Pinned;
        public (Guid? SurfaceId, WorkspaceIssue? Issue) CreatePane(WorkspacePaneCreateSpec spec) => (null, WorkspaceIssue.NotFound);
        public WorkspaceIssue? ClosePane(Guid workspaceId, Guid surfaceId) => WorkspaceIssue.NotFound;
        public WorkspaceResponse Terminal(Guid workspaceId, Guid surfaceId, Guid? promptId) => new WorkspaceResponse.Failure(WorkspaceIssue.NotFound);
        public WorkspaceIssue? Input(Guid workspaceId, Guid surfaceId, LiveTerminalInput input, Guid id, Guid? promptId) => WorkspaceIssue.NotFound;
        public WorkspaceIssue? Chat(GlobalChatRequest request)
        {
            ChatRequests++;
            return null;
        }
        public WorkspaceIssue? ShipPR(Guid workspaceId, string headSha) => WorkspaceIssue.Stale;
        public WorkspaceIssue? ResumeUsageLimit(Guid actionId) => WorkspaceIssue.Stale;
        public Task<WorkspaceResponse> DiffAsync(GlobalChatRequest request, Func<bool> view, Func<bool> control) =>
            Task.FromResult<WorkspaceResponse>(new WorkspaceResponse.Failure(WorkspaceIssue.NotFound));
        public WorkspaceIssue? StopPort(Guid workspaceId, int pid) => WorkspaceIssue.Unavailable;
        public Task<GitHubClone.Inspection> InspectGitHubAsync(string slug, IReadOnlyList<string> knownRoots, CancellationToken cancellation) =>
            Task.FromResult(new GitHubClone.Inspection(null, WorkspaceIssue.GhUnavailable));
        public Task<GitHubClone.Cloned> CloneAsync(string slug, string destination, CancellationToken cancellation) =>
            Task.FromResult(new GitHubClone.Cloned(null, WorkspaceIssue.GhUnavailable));
        public void Grant(string checkout) { }
    }
}
