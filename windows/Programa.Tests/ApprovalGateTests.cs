using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using static Programa.ApprovalGateState;

namespace Programa.Tests;

/// <summary>Milestone approval gates (`gate.open`, `gate.list`, `gate.resolve`): the fail-closed proof rollup, the one-way state
/// machine, the three outcomes and what each types into a terminal, what reaches disk and the decision history, and the control
/// methods' validation.</summary>
[TestClass]
public sealed class ApprovalGateTests
{
    private string _directory = "";

    [TestInitialize]
    public void Setup() => _directory = Path.Combine(Path.GetTempPath(), "programa-approval-gates-" + Guid.NewGuid().ToString("N"));

    [TestCleanup]
    public void Cleanup()
    {
        try { Directory.Delete(_directory, true); }
        catch (DirectoryNotFoundException) { }
    }

    private sealed class Fixture
    {
        internal required string GateFile, HistoryFile;
        internal required GlobalChatDecisionHistoryStore History;
        internal required ApprovalGateStore Store;
        internal readonly HashSet<Guid> Private = [];
        internal readonly List<(Guid Workspace, Guid Surface, string Message)> Deliveries = [];
        internal ApprovalGateDelivery Answer = ApprovalGateDelivery.Delivered;
    }

    private Fixture Stores(params Guid[] privateWorkspaces)
    {
        var gateFile = Path.Combine(_directory, "approval-gates.json");
        var historyFile = Path.Combine(_directory, "ultron-decisions.json");
        var history = new GlobalChatDecisionHistoryStore(historyFile);
        Fixture? fixture = null;
        var store = new ApprovalGateStore(gateFile, history, workspace => fixture!.Private.Contains(workspace), (workspace, surface, message) =>
        {
            fixture!.Deliveries.Add((workspace, surface, message));
            return fixture.Answer;
        });
        fixture = new Fixture { GateFile = gateFile, HistoryFile = historyFile, History = history, Store = store };
        foreach (var workspace in privateWorkspaces) fixture.Private.Add(workspace);
        return fixture;
    }

    private static readonly DateTimeOffset T0 = new(2025, 10, 9, 8, 53, 20, TimeSpan.Zero);

    private static UltronProofReceipt Receipt(UltronProofKind kind, UltronProofVerdict verdict, string summary) =>
        new(UltronProofReceipt.NewId(), kind, verdict, summary, null, null, null, T0);

    // MARK: fail-closed proof rollup

    [TestMethod]
    public void ProofVerdictRollupIsFailClosed()
    {
        var store = Stores().Store;
        var workspace = Guid.NewGuid();
        var passBuild = Receipt(UltronProofKind.Build, UltronProofVerdict.Pass, "Debug build succeeded");
        var passTest = Receipt(UltronProofKind.Test, UltronProofVerdict.Pass, "All unit tests passed");
        var unknownBrowsee = Receipt(UltronProofKind.Browsee, UltronProofVerdict.CannotTell, "Browser offline");
        var failCi = Receipt(UltronProofKind.Ci, UltronProofVerdict.Fail, "Lint check failed");

        Assert.AreEqual(UltronProofVerdict.CannotTell, store.Open(workspace, "No receipts milestone", "Ready for review").ProofVerdict);
        Assert.AreEqual(UltronProofVerdict.Pass, store.Open(workspace, "Verified milestone", "Build and tests green", receipts: [passBuild, passTest]).ProofVerdict);
        Assert.AreEqual(UltronProofVerdict.CannotTell,
            store.Open(workspace, "Partially verified", "Browser check inconclusive", receipts: [passBuild, passTest, unknownBrowsee]).ProofVerdict);
        Assert.AreEqual(UltronProofVerdict.Fail,
            store.Open(workspace, "Failing milestone", "CI lint failed", receipts: [passBuild, unknownBrowsee, failCi]).ProofVerdict);
    }

    [TestMethod]
    public void ExitCodeDecidesAReceiptsVerdict()
    {
        Assert.AreEqual(UltronProofVerdict.Pass, UltronProofReceipt.FromExitCode(0, UltronProofKind.Test, "ok", T0).Verdict);
        Assert.AreEqual(UltronProofVerdict.Fail, UltronProofReceipt.FromExitCode(2, UltronProofKind.Test, "bad", T0).Verdict);
        Assert.AreEqual(UltronProofVerdict.CannotTell, UltronProofReceipt.FromExitCode(null, UltronProofKind.Test, "unknown", T0).Verdict);
    }

    // MARK: state machine

    [TestMethod]
    public void OnlyPendingSettlesAndSettledNeverMoves()
    {
        ApprovalGateState pending = new Pending();
        Assert.IsNull(pending.Transition(new Pending()));
        Assert.AreEqual(new Approved("Ship it"), pending.Transition(new Approved("  Ship it  ")));
        Assert.AreEqual(new Approved(null), pending.Transition(new Approved("   ")));
        Assert.AreEqual(new ChangesRequested("Add coverage"), pending.Transition(new ChangesRequested("  Add coverage ")));
        Assert.IsNull(pending.Transition(new ChangesRequested("   \n\t  ")));
        Assert.AreEqual(new Held(), pending.Transition(new Held()));
        Assert.AreEqual(new Superseded(), pending.Transition(new Superseded()));

        ApprovalGateState[] settled = [new Approved(null), new Approved("LGTM"), new ChangesRequested("Fix tests"), new Held(), new Superseded()];
        ApprovalGateState[] targets = [new Pending(), new Approved("Again"), new ChangesRequested("More changes"), new Held(), new Superseded()];
        foreach (var state in settled)
        {
            Assert.IsTrue(state.IsSettled);
            Assert.IsFalse(state.IsPending);
            foreach (var target in targets) Assert.IsNull(state.Transition(target), $"{state} must never move to {target}");
        }
    }

    [TestMethod]
    public void SettledGateCannotSettleAgainInTheStore()
    {
        var fixture = Stores();
        var gate = fixture.Store.Open(Guid.NewGuid(), "Deploy phase 1", "Migration ready");
        var approved = fixture.Store.Resolve(gate.Id, new ApprovalGateOutcome.Approve("Looks good"), GlobalChatDecisionResolver.Companion);
        Assert.AreEqual(new Approved("Looks good"), approved.Gate.State);

        foreach (var attempt in new Action[]
        {
            () => fixture.Store.Resolve(gate.Id, new ApprovalGateOutcome.Hold(), GlobalChatDecisionResolver.Terminal),
            () => fixture.Store.Resolve(gate.Id, new ApprovalGateOutcome.ChangesRequested("Wait"), GlobalChatDecisionResolver.Companion),
            () => fixture.Store.Supersede(gate.Id),
        })
        {
            var error = Assert.ThrowsExactly<ApprovalGateException>(attempt);
            Assert.AreEqual(ApprovalGateError.AlreadySettled, error.Error);
            Assert.AreEqual(new Approved("Looks good"), error.Current);
        }
        Assert.AreEqual(new Approved("Looks good"), fixture.Store.Gate(gate.Id)!.State);
        Assert.AreEqual(GlobalChatDecisionResolver.Companion, fixture.Store.Gate(gate.Id)!.ResolvedBy);
    }

    [TestMethod]
    public void UnknownGateIsNotFound()
    {
        var error = Assert.ThrowsExactly<ApprovalGateException>(() => Stores().Store.Supersede(Guid.NewGuid()));
        Assert.AreEqual(ApprovalGateError.NotFound, error.Error);
    }

    [TestMethod]
    public void SupersedePendingOnlySupersedesOpenGatesOfTheSameTarget()
    {
        var fixture = Stores();
        var workspace = Guid.NewGuid();
        Guid surfaceA = Guid.NewGuid(), surfaceB = Guid.NewGuid();
        var openA = fixture.Store.Open(workspace, "Draft 1", "First pass", surfaceA);
        var heldA = fixture.Store.Open(workspace, "Held gate", "Stay held", surfaceA);
        fixture.Store.Resolve(heldA.Id, new ApprovalGateOutcome.Hold(), GlobalChatDecisionResolver.Terminal);
        var openB = fixture.Store.Open(workspace, "Other surface", "Stay pending", surfaceB);

        var replacement = fixture.Store.Open(workspace, "Draft 2", "Updated milestone", surfaceA, supersedePending: true);

        Assert.AreEqual(new Superseded(), fixture.Store.Gate(openA.Id)!.State);
        Assert.AreEqual(GlobalChatDecisionResolver.System, fixture.Store.Gate(openA.Id)!.ResolvedBy);
        Assert.AreEqual(new Held(), fixture.Store.Gate(heldA.Id)!.State);
        Assert.AreEqual(new Pending(), fixture.Store.Gate(openB.Id)!.State);
        Assert.AreEqual(new Pending(), fixture.Store.Gate(replacement.Id)!.State);
        var decision = fixture.History.Recent(10).First(entry => entry.Id == openA.Id);
        Assert.AreEqual(GlobalChatDecisionResolver.System, decision.ResolvedBy);
        Assert.AreEqual("Superseded", decision.Outcome);
    }

    [TestMethod]
    public void BlankTitleOrSummaryDoesNotOpen()
    {
        var store = Stores().Store;
        Assert.AreEqual(ApprovalGateError.InvalidTitle, Assert.ThrowsExactly<ApprovalGateException>(() => store.Open(Guid.NewGuid(), "  ", "Summary")).Error);
        Assert.AreEqual(ApprovalGateError.InvalidSummary, Assert.ThrowsExactly<ApprovalGateException>(() => store.Open(Guid.NewGuid(), "Title", "\n")).Error);
    }

    [TestMethod]
    public void TrimmingDropsTheOldestSettledGatesFirst()
    {
        var fixture = Stores();
        var small = new ApprovalGateStore(fixture.GateFile, fixture.History, _ => false, (_, _, _) => ApprovalGateDelivery.Delivered, maximumEntries: 3);
        var workspace = Guid.NewGuid();
        var oldPending = small.Open(workspace, "Old pending", "Still open", createdAt: T0);
        var oldSettled = small.Open(workspace, "Old settled", "Done", createdAt: T0.AddSeconds(1));
        small.Resolve(oldSettled.Id, new ApprovalGateOutcome.Hold(), GlobalChatDecisionResolver.Terminal);
        small.Open(workspace, "Middle", "Open", createdAt: T0.AddSeconds(2));
        small.Open(workspace, "Newest", "Open", createdAt: T0.AddSeconds(3));

        Assert.IsNull(small.Gate(oldSettled.Id));
        Assert.IsNotNull(small.Gate(oldPending.Id));
        Assert.AreEqual(3, small.List(includePrivate: true).Count);
    }

    // MARK: outcomes and delivery

    [TestMethod]
    public void ChangesRequestedRejectsBlankFeedbackWithoutChangingTheGate()
    {
        var fixture = Stores();
        var gate = fixture.Store.Open(Guid.NewGuid(), "Refactor parser", "Parser cleanup", Guid.NewGuid());

        foreach (var blank in new[] { "", "   ", "\n\t  \n" })
        {
            var error = Assert.ThrowsExactly<ApprovalGateException>(() =>
                fixture.Store.Resolve(gate.Id, new ApprovalGateOutcome.ChangesRequested(blank), GlobalChatDecisionResolver.Companion));
            Assert.AreEqual(ApprovalGateError.EmptyFeedback, error.Error);
        }
        Assert.AreEqual(new Pending(), fixture.Store.Gate(gate.Id)!.State);
        Assert.IsNull(fixture.Store.Gate(gate.Id)!.ResolvedAt);
        Assert.AreEqual(0, fixture.Deliveries.Count);
        Assert.AreEqual(0, fixture.History.Recent(10).Count);
    }

    [TestMethod]
    public void OutcomesDecideWhatIsTypedIntoTheTerminal()
    {
        var fixture = Stores();
        Guid workspace = Guid.NewGuid(), surface = Guid.NewGuid();
        ApprovalGate Open(string title) => fixture.Store.Open(workspace, title, "Summary", surface);

        var quiet = fixture.Store.Resolve(Open("Gate 1").Id, new ApprovalGateOutcome.Approve("Ship after QA", false), GlobalChatDecisionResolver.Companion);
        Assert.AreEqual(ApprovalGateDelivery.NotRequested, quiet.Delivery);
        Assert.IsNull(quiet.DeliveredMessage);
        Assert.AreEqual(0, fixture.Deliveries.Count);

        var confirmed = fixture.Store.Resolve(Open("Gate 2").Id, new ApprovalGateOutcome.Approve("Proceed to deploy", true), GlobalChatDecisionResolver.Companion);
        Assert.AreEqual(ApprovalGateDelivery.Delivered, confirmed.Delivery);
        Assert.AreEqual(1, fixture.Deliveries.Count);
        Assert.AreEqual((workspace, surface), (fixture.Deliveries[0].Workspace, fixture.Deliveries[0].Surface));
        StringAssert.Contains(confirmed.DeliveredMessage, "Gate 2");
        StringAssert.Contains(confirmed.DeliveredMessage, "Proceed to deploy");

        var feedback = fixture.Store.Resolve(Open("Gate 3").Id, new ApprovalGateOutcome.ChangesRequested("/unsafe-slash\u0007 Please add regression test"),
            GlobalChatDecisionResolver.Terminal);
        Assert.AreEqual(ApprovalGateDelivery.Delivered, feedback.Delivery);
        Assert.AreEqual(2, fixture.Deliveries.Count);
        Assert.IsFalse(feedback.DeliveredMessage!.StartsWith('/'));
        Assert.IsFalse(feedback.DeliveredMessage.Contains('\u0007'));
        StringAssert.Contains(feedback.DeliveredMessage, "Please add regression test");

        var held = fixture.Store.Resolve(Open("Gate 4").Id, new ApprovalGateOutcome.Hold(), GlobalChatDecisionResolver.Companion);
        Assert.AreEqual(new Held(), held.Gate.State);
        Assert.AreEqual(ApprovalGateDelivery.NotRequested, held.Delivery);
        Assert.IsNull(held.DeliveredMessage);
        Assert.AreEqual(2, fixture.Deliveries.Count);
    }

    [TestMethod]
    public void ARefusalByTheTerminalStillSettlesTheGateAndSaysWhy()
    {
        var workspace = Guid.NewGuid();
        foreach (var refusal in new[] { ApprovalGateDelivery.SkippedAuthPrompt, ApprovalGateDelivery.SkippedBusyOrNotWaiting, ApprovalGateDelivery.SkippedDeliveryFailed })
        {
            var fixture = Stores();
            fixture.Answer = refusal;
            var gate = fixture.Store.Open(workspace, "Check", "Waiting", Guid.NewGuid());
            var resolution = fixture.Store.Resolve(gate.Id, new ApprovalGateOutcome.ChangesRequested("Use token refresh"), GlobalChatDecisionResolver.Companion);
            Assert.AreEqual(new ChangesRequested("Use token refresh"), resolution.Gate.State);
            Assert.AreEqual(refusal, resolution.Delivery);
            Assert.IsNull(resolution.DeliveredMessage);
        }
    }

    [TestMethod]
    public void NothingIsTypedForAGateWithoutASurfaceOrInAPrivateWorkspace()
    {
        var privateWorkspace = Guid.NewGuid();
        var fixture = Stores(privateWorkspace);
        var noSurface = fixture.Store.Open(Guid.NewGuid(), "Loose", "No terminal");
        Assert.AreEqual(ApprovalGateDelivery.SkippedNoSurface,
            fixture.Store.Resolve(noSurface.Id, new ApprovalGateOutcome.ChangesRequested("Fix"), GlobalChatDecisionResolver.Terminal).Delivery);
        var hidden = fixture.Store.Open(privateWorkspace, "Hidden", "Private", Guid.NewGuid());
        Assert.AreEqual(ApprovalGateDelivery.SkippedPrivateWorkspace,
            fixture.Store.Resolve(hidden.Id, new ApprovalGateOutcome.ChangesRequested("Fix"), GlobalChatDecisionResolver.Terminal).Delivery);
        Assert.AreEqual(0, fixture.Deliveries.Count);
    }

    [TestMethod]
    public void DeliveredTextIsCleanedAndBounded()
    {
        Assert.AreEqual("a b\nc", ApprovalGateStore.SanitizeForSurfaceDelivery("  a\u0000 b\r\u001b\nc \t"));
        Assert.AreEqual("Approval gate \"Ship\" approved. Proceed with the next step.", ApprovalGateStore.FormatApprovalConfirmation("Ship", null));
        Assert.AreEqual("Approval gate \"Ship\" approved. Proceed with the next step.", ApprovalGateStore.FormatApprovalConfirmation("Ship", " \u0007 "));
        Assert.AreEqual(256, ApprovalGateStore.SanitizeForSurfaceDelivery(new string('x', 400), 256).Length);
        // A character is never split to fit the byte budget.
        Assert.AreEqual("ééé", ApprovalGateStore.SanitizeForSurfaceDelivery("éééé", 7));
    }

    // MARK: persistence, private workspaces and the decision history

    [TestMethod]
    public void GatesRoundTripWhilePrivateOnesNeverReachDiskOrTheHistory()
    {
        Guid publicWorkspace = Guid.NewGuid(), privateWorkspace = Guid.NewGuid(), publicSurface = Guid.NewGuid(), privateSurface = Guid.NewGuid();
        var fixture = Stores(privateWorkspace);
        var receipt = UltronProofReceipt.FromExitCode(0, UltronProofKind.Test, "14/14 passed", T0, "dotnet test");

        var pending = fixture.Store.Open(publicWorkspace, "Public pending", "Awaiting sign-off", publicSurface, [receipt], "+120 -18 across 3 files", "PR #42",
            "Core Engine", "Claude", createdAt: T0);
        var resolved = fixture.Store.Open(publicWorkspace, "Public approved", "Migration verified", publicSurface, [receipt], prLabel: "PR #43",
            workspaceTitle: "Core Engine", surfaceTitle: "Codex", createdAt: T0.AddSeconds(5));
        var approval = fixture.Store.Resolve(resolved.Id, new ApprovalGateOutcome.Approve("Verified receipts"), GlobalChatDecisionResolver.Companion, T0.AddSeconds(30));
        Assert.AreEqual(GlobalChatDecisionResolver.Companion, approval.Gate.ResolvedBy);

        var secret = fixture.Store.Open(privateWorkspace, "Secret payroll milestone", "Must never touch disk", privateSurface, [receipt],
            workspaceTitle: "Private Vault", createdAt: T0.AddSeconds(10));
        var secretResolution = fixture.Store.Resolve(secret.Id, new ApprovalGateOutcome.ChangesRequested("Private feedback"), GlobalChatDecisionResolver.Terminal, T0.AddSeconds(60));
        Assert.AreEqual(ApprovalGateDelivery.SkippedPrivateWorkspace, secretResolution.Delivery);
        Assert.AreEqual(0, fixture.Deliveries.Count);

        var raw = File.ReadAllText(fixture.GateFile);
        StringAssert.Contains(raw, pending.Id.ToString("D").ToUpperInvariant());
        StringAssert.Contains(raw, resolved.Id.ToString("D").ToUpperInvariant());
        Assert.IsFalse(raw.Contains(secret.Id.ToString("D"), StringComparison.OrdinalIgnoreCase));
        Assert.IsFalse(raw.Contains("Secret payroll milestone", StringComparison.Ordinal));
        Assert.AreEqual(0, Directory.GetFiles(_directory, "*.tmp").Length + Directory.GetFiles(_directory, ".*.tmp").Length);

        var reloadedHistory = new GlobalChatDecisionHistoryStore(fixture.HistoryFile);
        var reloaded = new ApprovalGateStore(fixture.GateFile, reloadedHistory, workspace => workspace == privateWorkspace, (_, _, _) => ApprovalGateDelivery.Delivered);
        Assert.AreEqual(2, reloaded.List(includePrivate: true).Count);
        Assert.IsNull(reloaded.Gate(secret.Id));

        var again = reloaded.Gate(pending.Id)!;
        Assert.AreEqual(publicWorkspace, again.WorkspaceId);
        Assert.AreEqual(publicSurface, again.SurfaceId);
        Assert.AreEqual("Public pending", again.Title);
        Assert.AreEqual("+120 -18 across 3 files", again.DiffSummary);
        Assert.AreEqual("PR #42", again.PrLabel);
        Assert.AreEqual(UltronProofVerdict.Pass, again.ProofVerdict);
        Assert.AreEqual("dotnet test", again.Receipts[0].Command);
        Assert.AreEqual(0, again.Receipts[0].ExitCode);
        Assert.AreEqual(new Pending(), again.State);
        var approved = reloaded.Gate(resolved.Id)!;
        Assert.AreEqual(new Approved("Verified receipts"), approved.State);
        Assert.AreEqual(GlobalChatDecisionResolver.Companion, approved.ResolvedBy);
        Assert.AreEqual(T0.AddSeconds(30), approved.ResolvedAt);

        // Only the public resolution was recorded, with who settled it.
        var decisions = fixture.History.Recent(20);
        Assert.AreEqual(1, decisions.Count);
        var decision = decisions[0];
        Assert.AreEqual(resolved.Id, decision.Id);
        Assert.AreEqual(GlobalChatDecisionKind.Ask, decision.Kind);
        Assert.AreEqual(publicWorkspace, decision.WorkspaceId);
        Assert.AreEqual(publicSurface, decision.SurfaceId);
        Assert.AreEqual("Core Engine", decision.WorkspaceTitle);
        Assert.AreEqual("Codex", decision.SurfaceTitle);
        Assert.AreEqual(GlobalChatDecisionResolver.Companion, decision.ResolvedBy);
        Assert.AreEqual("Approved: Verified receipts", decision.Outcome);
        Assert.AreEqual("Public approved (PR #43) — Migration verified", decision.Summary);
        Assert.AreEqual(T0.AddSeconds(30), decision.ResolvedAt);
        CollectionAssert.AreEqual(new[] { resolved.Id }, reloadedHistory.Recent(20).Select(entry => entry.Id).ToArray());
    }

    [TestMethod]
    public void PrivateGatesAreListedOnlyOnRequest()
    {
        var hiddenWorkspace = Guid.NewGuid();
        var fixture = Stores(hiddenWorkspace);
        fixture.Store.Open(hiddenWorkspace, "Hidden", "Private");
        var shown = fixture.Store.Open(Guid.NewGuid(), "Shown", "Public");
        CollectionAssert.AreEqual(new[] { shown.Id }, fixture.Store.List().Select(gate => gate.Id).ToArray());
        Assert.AreEqual(2, fixture.Store.List(includePrivate: true).Count);
    }

    [TestMethod]
    public void AFileThatDoesNotParseIsIgnoredAndReplaced()
    {
        var fixture = Stores();
        Directory.CreateDirectory(_directory);
        File.WriteAllText(fixture.GateFile, """[{"id":"not-a-uuid"}]""");
        var store = new ApprovalGateStore(fixture.GateFile, fixture.History, _ => false, (_, _, _) => ApprovalGateDelivery.Delivered);
        Assert.AreEqual(0, store.List(includePrivate: true).Count);
        store.Open(Guid.NewGuid(), "Fresh", "After the bad file");
        Assert.AreEqual(1, new ApprovalGateStore(fixture.GateFile, fixture.History, _ => false, (_, _, _) => ApprovalGateDelivery.Delivered).List().Count);
    }

    [TestMethod]
    public void DecisionHistoryKeepsTheNewestHundredByDefaultAndReplacesARepeat()
    {
        var path = Path.Combine(_directory, "ultron-decisions.json");
        var history = new GlobalChatDecisionHistoryStore(path, maximumEntries: 3);
        var ids = Enumerable.Range(0, 5).Select(_ => Guid.NewGuid()).ToList();
        for (var index = 0; index < 5; index++)
            history.Record(new GlobalChatResolvedDecision(ids[index], GlobalChatDecisionKind.Prompt, null, null, "ws", null, "s", "o", GlobalChatDecisionResolver.Terminal, T0.AddMinutes(index)));
        history.Record(new GlobalChatResolvedDecision(ids[4], GlobalChatDecisionKind.Prompt, null, null, "ws", null, "s", "again", GlobalChatDecisionResolver.System, T0.AddMinutes(9)));

        var reloaded = new GlobalChatDecisionHistoryStore(path, maximumEntries: 3).Recent();
        CollectionAssert.AreEqual(new[] { ids[4], ids[3], ids[2] }, reloaded.Select(entry => entry.Id).ToArray());
        Assert.AreEqual("again", reloaded[0].Outcome);
        history.Remove(ids[3]);
        Assert.AreEqual(2, new GlobalChatDecisionHistoryStore(path, maximumEntries: 3).Recent().Count);
        Assert.AreEqual(0, history.Recent(0).Count);
    }

    // MARK: the control methods

    private static JsonElement Params(string json) => JsonDocument.Parse(json).RootElement;

    private static Guid? Id(string? text) => Guid.TryParse(text, out var id) ? id : null;

    private static Dictionary<string, object?> Call(Fixture fixture, string method, string json,
        Func<Guid, Guid?, (string? Workspace, string? Surface)>? titles = null) =>
        ApprovalGateControl.Handle(method, Params(json), fixture.Store, Id, titles, T0);

    private static ControlException Fails(Func<object?> call) => Assert.ThrowsExactly<ControlException>(call);

    private static Dictionary<string, object?> Map(object? value) => (Dictionary<string, object?>)value!;

    [TestMethod]
    public void ControlOpensListsAndResolvesAGate()
    {
        var fixture = Stores();
        Guid workspace = Guid.NewGuid(), surface = Guid.NewGuid();

        var opened = Call(fixture, "gate.open", $$"""
            {"workspace_id":"{{workspace}}","surface_id":"{{surface}}","title":"Release candidate","summary":"Ready for milestone review",
             "diff_summary":"+40 -10 in 2 files","pr_label":"PR #101",
             "receipts":[{"kind":"build","summary":"Build green","exit_code":0},
                         {"kind":"test","summary":"1 test failed","verdict":"fail","exit_code":1}]}
            """, (_, _) => ("Core Engine", "Claude"));
        var gateId = (string)opened["gate_id"]!;
        var gate = Map(opened["gate"]);
        Assert.AreEqual("fail", gate["proof_verdict"]);
        Assert.AreEqual("pending", gate["state"]);
        Assert.AreEqual("PR #101", gate["pr_label"]);
        Assert.AreEqual(gateId, gate["id"]);
        Assert.AreEqual(workspace.ToString("D").ToUpperInvariant(), gate["workspace_id"]);
        var receipts = (List<Dictionary<string, object?>>)gate["receipts"]!;
        Assert.AreEqual("pass", receipts[0]["verdict"]);
        Assert.AreEqual(1, receipts[1]["exit_code"]);
        Assert.AreEqual("Core Engine", fixture.Store.Gate(Guid.Parse(gateId))!.WorkspaceTitle);

        var listed = Call(fixture, "gate.list", $$"""{"workspace_id":"{{workspace}}","state":"pending"}""");
        Assert.AreEqual(1, listed["count"]);

        var empty = Fails(() => Call(fixture, "gate.resolve", $$"""{"gate_id":"{{gateId}}","outcome":"changes_requested","feedback":"   ","resolved_by":"companion"}"""));
        Assert.AreEqual("invalid_params", empty.Code);

        var resolved = Call(fixture, "gate.resolve", $$"""{"gate_id":"{{gateId}}","outcome":"changes_requested","feedback":"Fix failing unit test before merging","resolved_by":"companion"}""");
        var settled = Map(resolved["gate"]);
        Assert.AreEqual("changes_requested", settled["state"]);
        Assert.AreEqual("Fix failing unit test before merging", settled["feedback"]);
        Assert.AreEqual("companion", settled["resolved_by"]);
        Assert.AreEqual("delivered", resolved["delivery_status"]);
        StringAssert.Contains((string)resolved["delivered_message"]!, "Fix failing unit test before merging");

        var again = Fails(() => Call(fixture, "gate.resolve", $$"""{"gate_id":"{{gateId}}","outcome":"approve","resolved_by":"terminal"}"""));
        Assert.AreEqual("conflict", again.Code);
        Assert.IsNotNull(again.Data);

        var decision = fixture.History.Recent(5)[0];
        Assert.AreEqual(GlobalChatDecisionResolver.Companion, decision.ResolvedBy);
        Assert.AreEqual("Changes requested: Fix failing unit test before merging", decision.Outcome);
    }

    [TestMethod]
    public void ControlResolvesWithApproveHoldAndSupersede()
    {
        var fixture = Stores();
        var workspace = Guid.NewGuid();
        string Open(string title) => (string)Call(fixture, "gate.open", $$"""{"workspace_id":"{{workspace}}","surface_id":"{{Guid.NewGuid()}}","title":"{{title}}","summary":"s"}""")["gate_id"]!;

        var approve = Call(fixture, "gate.resolve", $$"""{"gate_id":"{{Open("a")}}","outcome":"APPROVE","note":" fine ","deliver":"yes"}""");
        Assert.AreEqual("approved", Map(approve["gate"])["state"]);
        Assert.AreEqual("fine", Map(approve["gate"])["note"]);
        Assert.AreEqual("terminal", Map(approve["gate"])["resolved_by"]);
        Assert.AreEqual("delivered", approve["delivery_status"]);

        var hold = Call(fixture, "gate.resolve", $$"""{"gate_id":"{{Open("b")}}","outcome":"hold"}""");
        Assert.AreEqual("held", Map(hold["gate"])["state"]);
        Assert.AreEqual("not_requested", hold["delivery_status"]);
        Assert.IsFalse(hold.ContainsKey("delivered_message"));

        var supersede = Call(fixture, "gate.resolve", $$"""{"gate_id":"{{Open("c")}}","outcome":"supersede","resolved_by":"autopilot"}""");
        Assert.AreEqual("superseded", Map(supersede["gate"])["state"]);
        Assert.AreEqual("autopilot", Map(supersede["gate"])["resolved_by"]);
        Assert.AreEqual(1, fixture.Deliveries.Count);

        Assert.AreEqual("not_found", Fails(() => Call(fixture, "gate.resolve", $$"""{"gate_id":"{{Guid.NewGuid()}}","outcome":"hold"}""")).Code);
    }

    [TestMethod]
    public void ADesktopDecisionReadsBackFromTheGatesAndTheHistory()
    {
        var fixture = Stores();
        var gate = fixture.Store.Open(Guid.NewGuid(), "Ship", "Ready");
        fixture.Store.Resolve(gate.Id, new ApprovalGateOutcome.Hold(), GlobalChatDecisionResolver.Desktop);
        StringAssert.Contains(File.ReadAllText(fixture.HistoryFile), "\"desktop\"");
        var history = new GlobalChatDecisionHistoryStore(fixture.HistoryFile);
        Assert.AreEqual(GlobalChatDecisionResolver.Desktop, history.Recent(10).Single().ResolvedBy);
        var reloaded = new ApprovalGateStore(fixture.GateFile, history, _ => false, (_, _, _) => ApprovalGateDelivery.Delivered);
        Assert.AreEqual(GlobalChatDecisionResolver.Desktop, reloaded.Gate(gate.Id)!.ResolvedBy);
    }

    [TestMethod]
    public void AReceiptThatExitedWithAnErrorDidNotPass()
    {
        var fixture = Stores();
        (string Proof, string Receipt) Open(string receipt)
        {
            var opened = Call(fixture, "gate.open", $$"""{"workspace_id":"{{Guid.NewGuid()}}","title":"t","summary":"s","receipts":[{"kind":"test","summary":"x",{{receipt}}}]}""");
            var stored = fixture.Store.Gate(Guid.Parse((string)opened["gate_id"]!))!;
            return (stored.ProofVerdict.Raw(), stored.Receipts[0].Verdict.Raw());
        }
        Assert.AreEqual(("fail", "fail"), Open("\"verdict\":\"pass\",\"exit_code\":1"));
        Assert.AreEqual(("fail", "fail"), Open("\"verdict\":\"pass\",\"exit_code\":-1"));
        Assert.AreEqual(("pass", "pass"), Open("\"verdict\":\"pass\",\"exit_code\":0"));
        Assert.AreEqual(("pass", "pass"), Open("\"verdict\":\"pass\""));
        Assert.AreEqual(("cannot_tell", "cannot_tell"), Open("\"verdict\":\"cannot_tell\",\"exit_code\":1"));
    }

    [TestMethod]
    public void OpenBoundsTitleAndSummaryInBytesToo()
    {
        var fixture = Stores();
        // One character each to a person, but as long as the agent likes.
        string Marked(int marks) => "a" + new string('\u0301', marks);
        string Json(string title, string summary) => JsonSerializer.Serialize(new { workspace_id = Guid.NewGuid().ToString(), title, summary });
        StringAssert.Contains(Fails(() => Call(fixture, "gate.open", Json(Marked(512), "s"))).Message, "title exceeds maximum length of 1024 UTF-8 bytes");
        StringAssert.Contains(Fails(() => Call(fixture, "gate.open", Json("t", Marked(8192)))).Message, "summary exceeds maximum length of 16384 UTF-8 bytes");
        Assert.AreEqual(0, fixture.Store.List(includePrivate: true).Count);
        Call(fixture, "gate.open", Json(Marked(511), Marked(8191)));
        Assert.AreEqual(1, fixture.Store.List(includePrivate: true).Count);
    }

    [TestMethod]
    public void ControlRefusesBadParams()
    {
        var fixture = Stores();
        var workspace = Guid.NewGuid();
        void Refuses(string method, string json, string expected)
        {
            var error = Fails(() => Call(fixture, method, json));
            Assert.AreEqual("invalid_params", error.Code, json);
            StringAssert.Contains(error.Message, expected, json);
        }

        Refuses("gate.open", """{"title":"t","summary":"s"}""", "workspace_id is required");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","summary":"s"}""", "title is required");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t"}""", "summary is required");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"{{new string('x', 257)}}","summary":"s"}""", "title exceeds maximum length of 256");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","surface_id":"nope"}""", "surface_id must be");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","diff_summary":5}""", "diff_summary must be a string");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","pr_label":"{{new string('x', 129)}}"}""", "pr_label exceeds maximum length of 128");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","supersede_pending":"maybe"}""", "supersede_pending must be a boolean");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":"x"}""", "receipts must be an array");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":[1]}""", "receipts[0] must be a JSON object");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":[{"kind":"lint","summary":"x"}]}""", "receipts[0].kind must be one of");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":[{"kind":"test"}]}""", "receipts[0].summary is required");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":[{"kind":"test","summary":"x","exit_code":true}]}""", "exit_code must be an integer");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":[{"kind":"test","summary":"x","verdict":"ok"}]}""", "verdict must be one of");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":[{"kind":"test","summary":"x","recorded_at":"yesterday"}]}""", "recorded_at must be an ISO-8601");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":[{"kind":"test","summary":"x","command":"{{new string('x', 1001)}}"}]}""", "command exceeds maximum length of 1000");
        Refuses("gate.open", $$"""{"workspace_id":"{{workspace}}","title":"t","summary":"s","receipts":[{{string.Join(',', Enumerable.Repeat("""{"kind":"test","summary":"x"}""", 33))}}]}""", "receipts exceeds maximum count of 32");
        Refuses("gate.list", """{"state":"open"}""", "state must be one of");
        Refuses("gate.list", """{"limit":"many"}""", "limit must be an integer");
        Refuses("gate.resolve", """{"outcome":"hold"}""", "gate_id is required");
        Refuses("gate.resolve", $$"""{"gate_id":"{{Guid.NewGuid()}}"}""", "outcome is required");
        Refuses("gate.resolve", $$"""{"gate_id":"{{Guid.NewGuid()}}","outcome":"hold","resolved_by":"robot"}""", "resolved_by must be one of");
        // Only the app's own buttons record a decision as made on the desktop.
        foreach (var claim in new[] { "desktop", " Desktop " })
            Refuses("gate.resolve", $$"""{"gate_id":"{{Guid.NewGuid()}}","outcome":"hold","resolved_by":"{{claim}}"}""", "resolved_by must be one of: companion, terminal, autopilot, system");
        Refuses("gate.resolve", $$"""{"gate_id":"{{Guid.NewGuid()}}","outcome":"hold","deliver":[]}""", "deliver must be a boolean");
        Refuses("gate.resolve", $$"""{"gate_id":"{{Guid.NewGuid()}}","outcome":"hold","note":3}""", "note must be a string");
        Refuses("gate.resolve", $$"""{"gate_id":"{{Guid.NewGuid()}}","outcome":"hold","feedback":"{{new string('x', 4001)}}"}""", "feedback exceeds maximum length of 4000");
        Refuses("gate.resolve", $$"""{"gate_id":"{{Guid.NewGuid()}}","outcome":"reject"}""", "outcome must be one of");
        Assert.AreEqual(0, fixture.Store.List(includePrivate: true).Count);
    }

    [TestMethod]
    public void ControlListFiltersAndBoundsTheLimit()
    {
        var fixture = Stores();
        Guid workspace = Guid.NewGuid(), surface = Guid.NewGuid();
        for (var index = 0; index < 3; index++) fixture.Store.Open(workspace, $"g{index}", "s", index == 0 ? surface : null, createdAt: T0.AddSeconds(index));
        fixture.Store.Open(Guid.NewGuid(), "elsewhere", "s");

        Assert.AreEqual(3, Call(fixture, "gate.list", $$"""{"workspace_id":"{{workspace}}"}""")["count"]);
        Assert.AreEqual(1, Call(fixture, "gate.list", $$"""{"surface_id":"{{surface}}"}""")["count"]);
        Assert.AreEqual(1, Call(fixture, "gate.list", $$"""{"workspace_id":"{{workspace}}","limit":-4}""")["count"]);
        Assert.AreEqual(0, Call(fixture, "gate.list", """{"state":"HELD"}""")["count"]);
        var all = (List<Dictionary<string, object?>>)Call(fixture, "gate.list", "{}")["gates"]!;
        Assert.AreEqual(4, all.Count);
        Assert.AreEqual("elsewhere", all[0]["title"]);
    }

    [TestMethod]
    public void ControlSupersedesThroughTheOpenFlagAndNamesTheMethodsItServes()
    {
        var fixture = Stores();
        var workspace = Guid.NewGuid();
        var first = (string)Call(fixture, "gate.open", $$"""{"workspace_id":"{{workspace}}","title":"one","summary":"s"}""")["gate_id"]!;
        Call(fixture, "gate.open", $$"""{"workspace_id":"{{workspace}}","title":"two","summary":"s","supersede_pending":true}""");
        Assert.AreEqual(new Superseded(), fixture.Store.Gate(Guid.Parse(first))!.State);
        CollectionAssert.AreEqual(new[] { "gate.open", "gate.list", "gate.resolve" }, ApprovalGateControl.Methods);
    }
}
