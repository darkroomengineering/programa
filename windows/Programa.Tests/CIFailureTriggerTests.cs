using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>CI failure triggers (macOS WorkspaceCIFailureTriggerTests): deduplication, log scrubbing and capping, the `gh`
/// fetch with its fallback, the delivery guard, the coordinator, and the `attention` route action.</summary>
[TestClass]
public sealed class CIFailureTriggerTests
{
    private static readonly string ShaA = new('a', 40);
    private static readonly string ShaB = new('b', 40);

    // ---- Deduplication

    [TestMethod]
    public void DeduplicatesPerWorkspaceAndHeadSha()
    {
        var dedup = new CIFailureDeduplicator();
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Trigger, ShaA), dedup.Evaluate("w1", "open", "fail", ShaA));
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Deduplicated), dedup.Evaluate("w1", "open", "fail", ShaA));
        // The same commit in another workspace triggers on its own.
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Trigger, ShaA), dedup.Evaluate("w2", "open", "fail", ShaA));
        // Checks flapping to pending on the same failing commit do not reset it.
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Ignore), dedup.Evaluate("w1", "open", "pending", ShaA));
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Deduplicated), dedup.Evaluate("w1", "open", "fail", ShaA));
    }

    [TestMethod]
    public void ResetsWhenANewCommitLandsOrChecksPassOrThePullRequestCloses()
    {
        var dedup = new CIFailureDeduplicator();
        Assert.AreEqual(CIFailureDecisionKind.Trigger, dedup.Evaluate("w", "open", "fail", ShaA).Kind);
        // A new failing commit triggers at once.
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Trigger, ShaB), dedup.Evaluate("w", "open", "fail", ShaB));
        Assert.AreEqual(ShaB, dedup.LastTriggeredSha("w"));

        // Passing checks reset, so the same commit failing again triggers again.
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Reset), dedup.Evaluate("w", "open", "pass", ShaB));
        Assert.IsNull(dedup.LastTriggeredSha("w"));
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Trigger, ShaB), dedup.Evaluate("w", "open", "fail", ShaB));

        // A new commit arriving as pending forgets the old failure.
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Reset), dedup.Evaluate("w", "open", "pending", ShaA));
        Assert.IsNull(dedup.LastTriggeredSha("w"));

        // Merging resets too.
        Assert.AreEqual(CIFailureDecisionKind.Trigger, dedup.Evaluate("w", "open", "fail", ShaA).Kind);
        Assert.AreEqual(new CIFailureDecision(CIFailureDecisionKind.Reset), dedup.Evaluate("w", "merged", "fail", ShaA));
        Assert.IsNull(dedup.LastTriggeredSha("w"));
    }

    [TestMethod]
    public void IgnoresAMissingOrMalformedSha()
    {
        var dedup = new CIFailureDeduplicator();
        var ignored = new CIFailureDecision(CIFailureDecisionKind.Ignore);
        Assert.AreEqual(ignored, dedup.Evaluate("w", "open", "fail", null));
        Assert.AreEqual(ignored, dedup.Evaluate("w", "open", "fail", "not-hex"));
        Assert.AreEqual(ignored, dedup.Evaluate("w", "open", "fail", "abc"));
    }

    [TestMethod]
    public void TracksAtMostTheNewest256Workspaces()
    {
        var dedup = new CIFailureDeduplicator();
        for (var index = 0; index <= CIFailureDeduplicator.MaximumTrackedWorkspaces; index++) dedup.Evaluate($"w{index}", "open", "fail", ShaA);
        Assert.IsNull(dedup.LastTriggeredSha("w0"));
        Assert.AreEqual(ShaA, dedup.LastTriggeredSha("w1"));
    }

    // ---- Log tail extraction, byte capping and scrubbing

    [TestMethod]
    public void ScrubsSecretsTokensUrlsPathsAndAnsi()
    {
        var raw = string.Join('\n',
            "\u001B[31mFAIL\u001B[0m testAuthFlow",
            "ghp_1234567890abcdef1234567890abcdef1234",
            "github_pat_11ABCDEFGH0123456789_secretValueHere",
            "sk-proj-abcdefghijklmnopqrstuvwxyz123456",
            "AKIAIOSFODNN7EXAMPLE",
            "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTYifQ.signaturevalue12345",
            "API_KEY=super_secret_value_99",
            "\"password\": \"hunter2-secret\"",
            "-----BEGIN RSA PRIVATE KEY-----",
            "MIIEowIBAAKCAQEAsecretkeymaterialhere",
            "-----END RSA PRIVATE KEY-----",
            "https://alice:topsecret@ci.example.com/run/42?token=abc",
            "/Users/alice/dev/private-repo/Sources/Auth.swift:42",
            "~/secret/.env",
            @"C:\Users\runner\secret\key.pem",
            "opaqueTokenValue0123456789abcdef",
            "AssertionError: expected 200 got 500");

        var scrubbed = CIFailureLogScrubber.Scrub(raw);

        foreach (var leaked in new[]
        {
            "\u001B", "ghp_1234567890", "github_pat_", "sk-proj-", "AKIAIOSFODNN7EXAMPLE", "eyJhbGciOiJIUzI1NiJ9", "super_secret_value_99", "hunter2-secret",
            "MIIEowIBAAKCAQEA", "topsecret", "/Users/alice", "~/secret/.env", @"C:\Users\runner", "opaqueTokenValue0123456789abcdef",
        })
            Assert.IsFalse(scrubbed.Contains(leaked, StringComparison.Ordinal), $"{leaked} leaked:\n{scrubbed}");
        StringAssert.Contains(scrubbed, "[REDACTED]");
        StringAssert.Contains(scrubbed, "FAIL testAuthFlow");
        StringAssert.Contains(scrubbed, "AssertionError: expected 200 got 500");
    }

    [TestMethod]
    public void HiddenAndControlCharactersAreDropped()
    {
        var scrubbed = CIFailureLogScrubber.Scrub("ok\u0000\u202E\u200Bgo\tnow\r\nnext\u001B]0;title\u0007 line");
        Assert.AreEqual("okgo now\nnext line", scrubbed);
    }

    [TestMethod]
    public void AHostileLogIsScrubbedInLinearTime()
    {
        // A long run of key-like characters is the case a backtracking pattern takes quadratic time on.
        var log = string.Concat(Enumerable.Repeat("a", 60 * 1024)) + "\nfailure detail";
        var clock = System.Diagnostics.Stopwatch.StartNew();
        var tail = CIFailureLogScrubber.ExtractTail(log);
        Assert.IsTrue(clock.Elapsed < TimeSpan.FromSeconds(10), $"took {clock.Elapsed}");
        StringAssert.Contains(tail, "failure detail");
    }

    [TestMethod]
    public void LogTailExtractionCapsUtf8BytesAndKeepsTheTail()
    {
        var full = string.Join('\n', Enumerable.Range(1, 200).Select(line => $"line {line}: failure detail payload padding text"));
        var tail = CIFailureLogScrubber.ExtractTail(full);
        Assert.IsTrue(Utf8Text.Bytes(tail) <= CIFailureLogScrubber.MaxLogExcerptBytes);
        Assert.IsTrue(tail.StartsWith("…\n", StringComparison.Ordinal));
        StringAssert.Contains(tail, "line 200: failure detail payload padding text");
        Assert.IsFalse(tail.Contains("line 1: failure detail", StringComparison.Ordinal));

        // One huge multibyte line stays inside a small byte cap and is still valid text.
        var capped = CIFailureLogScrubber.ExtractTail(string.Concat(Enumerable.Repeat("テスト失敗🔥", 500)), 128);
        Assert.IsTrue(Utf8Text.Bytes(capped) <= 128);
        Assert.IsTrue(capped.StartsWith('…'));
        Assert.AreEqual(capped, new UTF8Encoding(false, true).GetString(Encoding.UTF8.GetBytes(capped)));
    }

    [TestMethod]
    public void ThePromptRespectsTheFollowUpContractAndTheByteCap()
    {
        var hugeLog = string.Join('\n', Enumerable.Range(1, 300).Select(step => $"step {step}: AssertionError expected true"));
        var prompt = CIFailureLogScrubber.BuildPromptText(123, ShaA, ["macOS Build", "Unit Tests"], hugeLog);
        Assert.IsTrue(Utf8Text.Bytes(prompt) <= CIFailureLogScrubber.MaxPromptBytes);
        Assert.IsTrue(GlobalChatFollowUp.Accepts(prompt));
        StringAssert.Contains(prompt, "PR #123");
        StringAssert.Contains(prompt, "macOS Build");
        StringAssert.Contains(prompt, "step 300: AssertionError expected true");
    }

    // ---- The fetch, its parsing and its fallback

    [TestMethod]
    public void TheFetchReadsFailingChecksRunsLogFailedAndScrubsTheOutput()
    {
        const string checks = """
            [
              {"name":"Lint","bucket":"pass","state":"SUCCESS","link":"https://github.com/org/repo/actions/runs/111/job/1"},
              {"name":"Unit Tests","bucket":"fail","state":"FAILURE","link":"https://github.com/org/repo/actions/runs/987654321/job/2"},
              {"name":"Build","bucket":"fail","state":"FAILURE","link":"https://github.com/org/repo/actions/runs/987654321/job/3"}
            ]
            """;
        const string failedLog = "Running tests in /Users/ci/work/org/repo\nTOKEN=ghp_1234567890abcdef1234567890abcdef1234\nAssert failed: (\"1\") is not equal to (\"2\")";
        var calls = new List<string[]>();
        var packet = CIFailureFetcher.FetchPacket("w", "s", 77, "org/repo", ShaA, "C:\\work", runner: (arguments, _, timeout, limit) =>
        {
            calls.Add(arguments);
            Assert.AreEqual(CIFailureFetcher.DefaultTimeout, timeout);
            Assert.AreEqual(CIFailureFetcher.DefaultStdoutLimit, limit);
            return arguments[0] == "pr" ? new CIProcessResult(checks, 8, CIProcessOutcome.Exited) : new CIProcessResult(failedLog, 0, CIProcessOutcome.Exited);
        });

        Assert.AreEqual(2, calls.Count);
        CollectionAssert.AreEqual(new[] { "pr", "checks", "77", "--repo", "org/repo", "--json", "name,bucket,state,link" }, calls[0]);
        CollectionAssert.AreEqual(new[] { "run", "view", "987654321", "--repo", "org/repo", "--log-failed" }, calls[1]);
        Assert.AreEqual(("w", "s", 77, ShaA), (packet.WorkspaceId, packet.SurfaceId, packet.PrNumber, packet.HeadSha));
        CollectionAssert.AreEqual(new[] { "Unit Tests", "Build" }, packet.FailingChecks.ToArray());
        Assert.IsFalse(packet.LogExcerpt.Contains("ghp_1234567890", StringComparison.Ordinal));
        Assert.IsFalse(packet.LogExcerpt.Contains("/Users/ci", StringComparison.Ordinal));
        StringAssert.Contains(packet.LogExcerpt, "Assert failed");
        Assert.IsTrue(GlobalChatFollowUp.Accepts(packet.PromptText));
    }

    [TestMethod]
    public void TheFetchFallsBackToASummaryWhenTheLogTimesOut()
    {
        Assert.IsNull(CIFailureFetcher.ExtractRunId("https://github.com/org/repo/actions/runs/--flag/job/1"));
        Assert.AreEqual("424242", CIFailureFetcher.ExtractRunId("https://github.com/org/repo/actions/runs/424242/job/9"));
        Assert.IsNull(CIFailureFetcher.ExtractRunId("ftp://github.com/org/repo/actions/runs/424242/job/9"));
        Assert.IsNull(CIFailureFetcher.ExtractRunId("not a url"));

        const string checks = """[{"name":"CI Build","bucket":"fail","state":"FAILURE","link":"https://github.com/org/repo/actions/runs/555/job/1"}]""";
        var packet = CIFailureFetcher.FetchPacket("w", "s", 9, "org/repo", ShaB, "C:\\work", runner: (arguments, _, _, _) =>
            arguments[0] == "pr" ? new CIProcessResult(checks, 8, CIProcessOutcome.Exited) : new CIProcessResult(null, null, CIProcessOutcome.TimedOut));
        CollectionAssert.AreEqual(new[] { "CI Build" }, packet.FailingChecks.ToArray());
        StringAssert.Contains(packet.LogExcerpt, "CI Build");
        StringAssert.Contains(packet.LogExcerpt, "unavailable");
        Assert.IsTrue(GlobalChatFollowUp.Accepts(packet.PromptText));
    }

    [TestMethod]
    public void TheFetchRunsNothingForAnUnsafeRepositoryAndSurvivesNoOutput()
    {
        var ran = 0;
        var packet = CIFailureFetcher.FetchPacket("w", "s", 5, "--repo/x y", ShaA, "C:\\work", runner: (_, _, _, _) => { ran++; return new CIProcessResult(null, null, CIProcessOutcome.LaunchFailed); });
        Assert.AreEqual(0, ran);
        Assert.AreEqual(0, packet.FailingChecks.Count);
        StringAssert.Contains(packet.LogExcerpt, "PR #5");
        Assert.IsTrue(GlobalChatFollowUp.Accepts(packet.PromptText));
        Assert.IsTrue(CIFailureFetcher.IsRepositorySlug("darkroomengineering/programa.git"));
        Assert.IsFalse(CIFailureFetcher.IsRepositorySlug("a/b/c"));
        Assert.IsFalse(CIFailureFetcher.IsRepositorySlug("-x"));
        var (names, runs) = CIFailureFetcher.ParseFailingChecks("{\"not\":\"an array\"}");
        Assert.AreEqual(0, names.Count + runs.Count);
        Assert.AreEqual(0, CIFailureFetcher.ParseFailingChecks("garbage").Names.Count);
    }

    // ---- The delivery guard

    private static CIFailureDeliveryReadiness Ready(bool isPrivate = false, bool surfaceExists = true, bool auth = false, bool otherPrompt = false,
        CIFailureAgentState? agent = CIFailureAgentState.Idle, bool canAutoSubmit = true, bool draft = false, bool shellIdle = false) =>
        new(isPrivate, surfaceExists, auth, otherPrompt, agent, canAutoSubmit, draft, shellIdle);

    [TestMethod]
    public void TheDeliveryGuardRefusesBusyAuthPrivateDraftAndNotReadyTargets()
    {
        const string valid = "CI checks failed on PR #42. Please investigate.";
        Assert.IsNull(CIFailureDeliveryGuard.Refusal(Ready(), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.PrivateWorkspace, CIFailureDeliveryGuard.Refusal(Ready(isPrivate: true), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.SurfaceUnavailable, CIFailureDeliveryGuard.Refusal(Ready(surfaceExists: false), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.AuthPromptShowing, CIFailureDeliveryGuard.Refusal(Ready(auth: true), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.AgentBusy, CIFailureDeliveryGuard.Refusal(Ready(agent: CIFailureAgentState.Working), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.PromptHoldShowing, CIFailureDeliveryGuard.Refusal(Ready(otherPrompt: true), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.AgentNotReady, CIFailureDeliveryGuard.Refusal(Ready(agent: null), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.AgentNotReady, CIFailureDeliveryGuard.Refusal(Ready(agent: CIFailureAgentState.Blocked), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.AgentNotReady, CIFailureDeliveryGuard.Refusal(Ready(canAutoSubmit: false), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.AgentNotReady, CIFailureDeliveryGuard.Refusal(Ready(shellIdle: true), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.DraftInProgress, CIFailureDeliveryGuard.Refusal(Ready(draft: true), valid));
        Assert.AreEqual(CIFailureDeliveryRefusal.InvalidPrompt, CIFailureDeliveryGuard.Refusal(Ready(), "/dangerous-slash-command"));
        Assert.AreEqual(CIFailureDeliveryRefusal.InvalidPrompt, CIFailureDeliveryGuard.Refusal(Ready(), "!rm -rf"));
    }

    // ---- The coordinator

    private sealed class Harness
    {
        internal CIFailureDeliveryReadiness Readiness = Ready(agent: CIFailureAgentState.Working);
        internal bool Private;
        internal readonly List<(string Workspace, string Surface, string Text)> Delivered = [];
        internal readonly List<(string Workspace, string Title, string Body)> Posted = [];
        internal readonly List<RouteEvent> Events = [];
        internal readonly List<(string Workspace, string Surface, int Number, string Sha)> Fetches = [];
        internal readonly SemaphoreSlim Fetched = new(0);
        internal readonly CIFailureTrigger Trigger;

        internal Harness() => Trigger = new CIFailureTrigger(new CIFailureEnvironment
        {
            IsPrivateWorkspace = _ => Private,
            WorkspaceTitle = _ => "programa",
            SurfaceTitle = (_, _) => "claude",
            DeliveryReadiness = (_, _) => Readiness,
            DeliverPrompt = (workspace, surface, text) => { Delivered.Add((workspace, surface, text)); return true; },
            PostNotification = (workspace, _, title, body) =>
            {
                Posted.Add((workspace, title, body));
                Fetched.Release();
            },
            EmitRouteEvent = Events.Add,
            FetchPacket = (workspace, surface, number, _, sha, _) =>
            {
                lock (Fetches) Fetches.Add((workspace, surface, number, sha));
                return Packet(workspace, surface, number, sha);
            },
            Now = () => DateTimeOffset.FromUnixTimeSeconds(1_700_000_000),
        });
    }

    private static CIFailurePacket Packet(string workspace, string surface, int number, string sha) =>
        new(workspace, surface, number, sha, ["Unit Tests"], "AssertionError: boom", $"CI checks failed on PR #{number}. Please investigate.");

    [TestMethod]
    public void TheCoordinatorRefusesUnsafeDeliveryAndDeliversWhenIdle()
    {
        var harness = new Harness();
        var trigger = harness.Trigger;
        var workspace = Guid.NewGuid().ToString("N");
        var packet = Packet(workspace, "surface-1", 42, ShaA);

        Assert.IsTrue(trigger.CompleteCIFailureFetch(packet));
        Assert.AreEqual(1, harness.Posted.Count);
        Assert.AreEqual("PR #42 CI failed", harness.Posted[0].Title);
        Assert.AreEqual($"ci/{workspace}/failed", harness.Events[0].Topic);
        Assert.IsTrue(harness.Events[0].Trusted);
        Assert.AreEqual("Unit Tests", harness.Events[0].Fields["failing_checks"]);
        Assert.AreEqual("42", harness.Events[0].Fields["pr_number"]);
        Assert.AreEqual(ShaA, harness.Events[0].Fields["head_sha"]);

        var attention = trigger.AttentionItems(new HashSet<Guid> { GlobalIds.For(workspace) });
        Assert.AreEqual(1, attention.Count);
        Assert.AreEqual(WorkspaceAttentionKind.Ask, attention[0].Kind);
        CollectionAssert.AreEqual(new[] { CIFailureTrigger.DefaultFeedActionLabel }, attention[0].Ask!.Options.ToArray());
        Assert.AreEqual(GlobalIds.For("surface-1"), attention[0].SurfaceId);
        var id = attention[0].Id;

        // A busy agent: refused, the item stays, nothing typed.
        Assert.AreEqual(CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.AgentBusy), trigger.HandleAskOption(id, 0));
        Assert.AreEqual(0, harness.Delivered.Count);
        Assert.IsTrue(trigger.HasPendingItem(id));

        // A sign-in showing: refused, the item stays, nothing typed.
        harness.Readiness = Ready(auth: true);
        Assert.AreEqual(CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.AuthPromptShowing), trigger.HandleAskOption(id, 0));
        Assert.AreEqual(0, harness.Delivered.Count);
        Assert.IsTrue(trigger.HasPendingItem(id));

        // Only option 0 exists.
        Assert.AreEqual(CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.InvalidPrompt), trigger.HandleAskOption(id, 1));

        // An idle agent: typed once, and the item is gone.
        harness.Readiness = Ready();
        Assert.IsTrue(trigger.HandleAskOption(id, 0).IsDelivered);
        Assert.AreEqual(1, harness.Delivered.Count);
        Assert.AreEqual(packet.PromptText, harness.Delivered[0].Text);
        Assert.AreEqual((workspace, "surface-1"), (harness.Delivered[0].Workspace, harness.Delivered[0].Surface));
        Assert.IsFalse(trigger.HasPendingItem(id));
        Assert.AreEqual(CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.SurfaceUnavailable), trigger.HandleAskOption(id, 0));

        // A private workspace takes no item and no delivery.
        harness.Private = true;
        Assert.IsFalse(trigger.CompleteCIFailureFetch(packet));
        Assert.AreEqual(0, trigger.PendingItems.Count);
    }

    [TestMethod]
    public void AGoneOrPrivateTargetDropsTheItemWhenFedAndAHiddenWorkspaceIsNotProjected()
    {
        var harness = new Harness();
        var trigger = harness.Trigger;
        Assert.IsTrue(trigger.CompleteCIFailureFetch(Packet("w", "s", 1, ShaA)));
        var id = trigger.PendingItems[0].Id;

        // Not shown to the phone: left out of the projection and dropped.
        Assert.AreEqual(0, trigger.AttentionItems(new HashSet<Guid>()).Count);
        Assert.IsFalse(trigger.HasPendingItem(id));

        Assert.IsTrue(trigger.CompleteCIFailureFetch(Packet("w", "s", 1, ShaA)));
        harness.Readiness = CIFailureDeliveryReadiness.Unavailable;
        Assert.AreEqual(CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.SurfaceUnavailable), trigger.FeedToAgent(trigger.PendingItems[0].Id));
        Assert.AreEqual(0, trigger.PendingItems.Count);
    }

    [TestMethod]
    public void OnlyTheLatestCommitsFailureShowsAndThePassingChecksClearIt()
    {
        var harness = new Harness();
        var trigger = harness.Trigger;
        trigger.ObservePullRequest("w", "s", new CIPullRequest(7, "open", "fail", ShaA, "org/repo", "C:\\work"));
        Assert.IsTrue(harness.Fetched.Wait(TimeSpan.FromSeconds(10)));
        // The same failing commit again does not fetch or notify again.
        trigger.ObservePullRequest("w", "s", new CIPullRequest(7, "open", "fail", ShaA, "org/repo", "C:\\work"));
        trigger.ObservePullRequest("w", "s", new CIPullRequest(7, "open", "pending", ShaA, "org/repo", "C:\\work"));
        Assert.AreEqual(1, harness.Fetches.Count);
        Assert.AreEqual(1, trigger.PendingItems.Count);
        Assert.AreEqual(ShaA, trigger.LastTriggeredSha("w"));

        // A new failing commit replaces the item.
        trigger.ObservePullRequest("w", "s", new CIPullRequest(7, "open", "fail", ShaB, "org/repo", "C:\\work"));
        Assert.IsTrue(harness.Fetched.Wait(TimeSpan.FromSeconds(10)));
        Assert.AreEqual(2, harness.Fetches.Count);
        Assert.AreEqual(1, trigger.PendingItems.Count);
        Assert.AreEqual(ShaB, trigger.PendingItems[0].CiFailure!.HeadSha);

        trigger.ObservePullRequest("w", "s", new CIPullRequest(7, "open", "pass", ShaB, "org/repo", "C:\\work"));
        Assert.AreEqual(0, trigger.PendingItems.Count);
        Assert.IsNull(trigger.LastTriggeredSha("w"));
    }

    [TestMethod]
    public void APullRequestWithNoRepositoryOrWhoseWorkspaceClosedFetchesNothingMore()
    {
        var harness = new Harness();
        var trigger = harness.Trigger;
        // No GitHub repository to ask: nothing runs, and the commit may trigger once there is one.
        trigger.ObservePullRequest("w", "s", new CIPullRequest(7, "open", "fail", ShaA, null, "C:\\work"));
        Assert.AreEqual(0, harness.Fetches.Count);
        Assert.IsNull(trigger.LastTriggeredSha("w"));

        Assert.IsTrue(trigger.CompleteCIFailureFetch(Packet("w", "s", 7, ShaA)));
        trigger.WorkspaceClosed("w");
        Assert.AreEqual(0, trigger.PendingItems.Count);
        Assert.IsNull(trigger.LastTriggeredSha("w"));

        harness.Private = true;
        trigger.ObservePullRequest("w", "s", new CIPullRequest(7, "open", "fail", ShaA, "org/repo", "C:\\work"));
        Assert.AreEqual(0, harness.Fetches.Count);
        Assert.IsNull(trigger.LastTriggeredSha("w"));
    }

    [TestMethod]
    public void ExternalTriggersAreScrubbedCappedAndNewestFirst()
    {
        var harness = new Harness();
        var trigger = harness.Trigger;
        var now = DateTimeOffset.FromUnixTimeSeconds(1_700_000_000);
        Assert.IsTrue(trigger.EnqueueExternalTrigger(new WorkspaceAttentionTriggerPayload(Guid.NewGuid(), "w", null, "", null,
            "See https://x.example/a/b and /home/me/key", "", "   ", null, null, now)));
        var item = trigger.PendingItems[0];
        Assert.AreEqual("See … and …", item.Title);
        Assert.AreEqual(item.Title, item.Summary);
        Assert.IsNull(item.ActionLabel);
        Assert.AreEqual("programa", item.WorkspaceTitle);
        Assert.AreEqual("See … and …", harness.Posted[0].Title);
        Assert.AreEqual("…", Title(trigger, "/etc/passwd /var/log/x"));
        Assert.AreEqual("Workspace trigger", Title(trigger, "  \t "));

        for (var index = 0; index < CIFailureTrigger.MaximumPendingItems + 5; index++)
            trigger.EnqueueExternalTrigger(new WorkspaceAttentionTriggerPayload(Guid.NewGuid(), "w", null, "", null, $"item {index}", "", null, null, null, now), postNotification: false);
        Assert.AreEqual(CIFailureTrigger.MaximumPendingItems, trigger.PendingItems.Count);
        Assert.AreEqual($"item {CIFailureTrigger.MaximumPendingItems + 4}", trigger.PendingItems[0].Title);

        // No surface or prompt: nothing to tap.
        var shown = trigger.AttentionItems(new HashSet<Guid> { GlobalIds.For("w") }, new Dictionary<Guid, Guid> { [GlobalIds.For("w")] = GlobalIds.For("focused") });
        Assert.AreEqual(0, shown[0].Ask!.Options.Count);
        Assert.AreEqual(GlobalIds.For("focused"), shown[0].SurfaceId);
        trigger.Dismiss(trigger.PendingItems[0].Id);
        Assert.AreEqual(CIFailureTrigger.MaximumPendingItems - 1, trigger.PendingItems.Count);
    }

    private static string Title(CIFailureTrigger trigger, string title)
    {
        trigger.EnqueueExternalTrigger(new WorkspaceAttentionTriggerPayload(Guid.NewGuid(), "w", null, "", null, title, "", null, null, null, DateTimeOffset.UnixEpoch), postNotification: false);
        return trigger.PendingItems[0].Title;
    }

    // ---- The `attention` route action

    private static (List<RouteDefinition> Routes, List<RouteIssue> Issues) Parse(string json) =>
        Routes.Parse(JsonNode.Parse(json, null, new JsonDocumentOptions { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true }));

    private const string AttentionRoute = """
        [{ "name": "ci-attention", "on": "ci/+/failed",
           "attention": { "title": "CI failed on PR #{{pr_number}}", "body": "{{failing_checks}}", "actionLabel": "Feed CI failure to agent",
                          "prompt": "Fix CI on PR #{{pr_number}} commit {{head_sha}}" } }]
        """;

    [TestMethod]
    public void AnAttentionRouteLoadsAndEnqueuesWithoutStealingFocus()
    {
        var (routes, issues) = Parse(AttentionRoute);
        Assert.AreEqual(0, issues.Count, string.Join("; ", issues.Select(issue => issue.Message)));
        var action = (AttentionAction)routes.Single().Action;
        Assert.AreEqual("attention", action.Kind);
        Assert.IsTrue(Routes.TopicMatches(routes[0].Levels, "ci/w-1/failed"));

        var fields = new Dictionary<string, string>
        {
            ["workspace_id"] = "w-1", ["surface_id"] = "s-1", ["pr_number"] = "88", ["head_sha"] = ShaA, ["failing_checks"] = "macOS Build",
        };
        var payload = Routes.AttentionPayload(action, new RouteEvent("ci/w-1/failed", fields, "w-1", "s-1", Trusted: true), DateTimeOffset.UnixEpoch)!;
        Assert.AreEqual(("w-1", "s-1"), (payload.WorkspaceId, payload.SurfaceId));
        Assert.AreEqual("CI failed on PR #88", payload.Title);
        Assert.AreEqual("macOS Build", payload.Summary);
        Assert.AreEqual("Feed CI failure to agent", payload.ActionLabel);
        Assert.AreEqual($"Fix CI on PR #88 commit {ShaA}", payload.PromptText);

        // Through the coordinator it is one pending item with a tap that types the prompt.
        var harness = new Harness { Readiness = Ready() };
        Assert.IsTrue(harness.Trigger.EnqueueExternalTrigger(payload));
        Assert.AreEqual(1, harness.Posted.Count);
        Assert.IsTrue(harness.Trigger.FeedToAgent(harness.Trigger.PendingItems[0].Id).IsDelivered);
        Assert.AreEqual($"Fix CI on PR #88 commit {ShaA}", harness.Delivered[0].Text);
    }

    [TestMethod]
    public void AnAttentionRouteNeedsAWorkspaceAndAnEmptyPromptOffersNoAction()
    {
        var action = new AttentionAction("{{title}}", null, null, "{{head_sha}}");
        Assert.IsNull(Routes.AttentionPayload(action, new RouteEvent("x", new Dictionary<string, string>(), null, null), DateTimeOffset.UnixEpoch));
        var payload = Routes.AttentionPayload(action, new RouteEvent("x", new Dictionary<string, string> { ["title"] = "Hello" }, "w", null), DateTimeOffset.UnixEpoch)!;
        Assert.AreEqual("Hello", payload.Summary);
        Assert.IsNull(payload.PromptText);
        Assert.IsNull(payload.ActionLabel);
    }

    [TestMethod]
    public void AFreeTextFieldInAnAttentionPromptDoesNotLoad()
    {
        var (routes, issues) = Parse("""
            [
              { "name": "unsafe-attention", "on": "ci/+/failed", "attention": { "title": "CI failed", "prompt": "Fix {{body}}" } },
              { "name": "unsafe-checks", "on": "ci/+/failed", "attention": { "title": "CI failed", "prompt": "Fix {{failing_checks}}" } },
              { "name": "no-title", "on": "ci/+/failed", "attention": { "body": "x" } },
              { "name": "unknown", "on": "ci/+/failed", "attention": { "title": "{{nope}}" } },
              { "name": "two", "on": "ci/+/failed", "attention": { "title": "x" }, "notify": { "title": "x" } },
              { "name": "fine", "on": "ci/+/failed", "attention": { "title": "{{failing_checks}} {{body}}" } },
            ]
            """);
        CollectionAssert.AreEqual(new[] { "fine" }, routes.Select(route => route.Name).ToArray());
        string Issue(string name) => issues.Single(issue => issue.Name == name).Message;
        StringAssert.Contains(Issue("unsafe-attention"), "free text");
        StringAssert.Contains(Issue("unsafe-checks"), "free text");
        StringAssert.Contains(Issue("no-title"), "attention.title is required");
        StringAssert.Contains(Issue("unknown"), "not an event field");
        StringAssert.Contains(Issue("two"), "exactly one action");
    }

    // ---- The phone's one-tap answer

    [TestMethod]
    public async Task ThePhonesTapFeedsTheAgentAndRefusalsAnswerLikeMacOS()
    {
        var harness = new Harness();
        var workspace = Guid.NewGuid().ToString("N");
        Assert.IsTrue(harness.Trigger.CompleteCIFailureFetch(Packet(workspace, "surface-1", 42, ShaA)));
        var id = harness.Trigger.PendingItems[0].Id;
        var host = new CompanionWorkspaceServiceTests.FakeHost(Path.GetTempPath());
        var service = new CompanionWorkspaceService(host, ciTrigger: harness.Trigger);
        var control = new CompanionGrant(true, true, false, WorkspaceScope.AllowedFolders);
        async Task<WorkspaceResponse> Tap(WorkspaceRequest request, CompanionGrant? grant = null) => await service.HandleAsync(request, () => grant ?? control, CancellationToken.None);

        // Read only: nothing happens.
        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.ReadOnly), await Tap(new WorkspaceRequest.ChooseAsk(id, 0), new CompanionGrant(true, false, false, WorkspaceScope.AllowedFolders)));

        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.Busy), await Tap(new WorkspaceRequest.ChooseAsk(id, 0)));
        harness.Readiness = Ready(auth: true);
        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.AuthPrompt), await Tap(new WorkspaceRequest.ChooseAsk(id, 0)));
        harness.Readiness = Ready(draft: true);
        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.Busy), await Tap(new WorkspaceRequest.ChooseAsk(id, 0)));
        harness.Readiness = Ready(agent: null);
        Assert.AreEqual(new WorkspaceResponse.Failure(WorkspaceIssue.Stale), await Tap(new WorkspaceRequest.ChooseAsk(id, 0)));
        Assert.AreEqual(0, harness.Delivered.Count);
        Assert.AreEqual(0, host.ChatRequests);

        harness.Readiness = Ready();
        Assert.IsInstanceOfType<WorkspaceResponse.Snapshot>(await Tap(new WorkspaceRequest.ChooseAsk(id, 0)));
        Assert.AreEqual(1, harness.Delivered.Count);
        // The Global chat never saw the CI item's card.
        Assert.AreEqual(0, host.ChatRequests);

        // Dismiss settles an item, too.
        Assert.IsTrue(harness.Trigger.CompleteCIFailureFetch(Packet(workspace, "surface-1", 43, ShaB)));
        var second = harness.Trigger.PendingItems[0].Id;
        Assert.IsInstanceOfType<WorkspaceResponse.Snapshot>(await Tap(new WorkspaceRequest.DismissAttention(second)));
        Assert.IsFalse(harness.Trigger.HasPendingItem(second));
    }
}
