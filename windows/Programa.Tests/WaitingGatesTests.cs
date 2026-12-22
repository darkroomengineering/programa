using Microsoft.VisualStudio.TestTools.UnitTesting;
using static Programa.WaitingGateStage;

namespace Programa.Tests;

/// <summary>The Waiting for You rows: which gates show and in what order, what each decision settles, types and records, and
/// what a row says when the feedback went nowhere or someone else settled the gate first.</summary>
[TestClass]
public sealed class WaitingGatesTests
{
    private static readonly DateTimeOffset T0 = new(2026, 12, 21, 10, 0, 0, TimeSpan.Zero);
    private static readonly Guid Api = Guid.NewGuid(), Docs = Guid.NewGuid(), Secret = Guid.NewGuid();

    private string _directory = "";
    private GlobalChatDecisionHistoryStore _history = null!;
    private ApprovalGateStore _store = null!;
    private WaitingGates _waiting = null!;
    private readonly Dictionary<Guid, string> _open = new() { [Api] = "api", [Docs] = "docs", [Secret] = "secret" };
    private readonly List<string> _typed = [];
    private ApprovalGateDelivery _answer = ApprovalGateDelivery.Delivered;
    private int _changes;

    [TestInitialize]
    public void Setup()
    {
        _directory = Path.Combine(Path.GetTempPath(), "programa-waiting-gates-" + Guid.NewGuid().ToString("N"));
        _history = new GlobalChatDecisionHistoryStore(Path.Combine(_directory, "ultron-decisions.json"));
        _store = new ApprovalGateStore(Path.Combine(_directory, "approval-gates.json"), _history, workspace => workspace == Secret, (_, _, message) =>
        {
            if (_answer == ApprovalGateDelivery.Delivered) _typed.Add(message);
            return _answer;
        });
        _waiting = new WaitingGates(_store, () => _open);
        _waiting.Changed += () => _changes++;
    }

    [TestCleanup]
    public void Cleanup()
    {
        try { Directory.Delete(_directory, true); }
        catch (DirectoryNotFoundException) { }
    }

    private ApprovalGate Open(Guid workspace, string title, int second = 0, bool terminal = true) =>
        _store.Open(workspace, title, "Summary of " + title, terminal ? Guid.NewGuid() : null, createdAt: T0.AddSeconds(second));

    private string Titles() => string.Join(",", _waiting.Rows().Select(row => row.Gate.Title));

    [TestMethod]
    public void PendingGatesOfOpenWorkspacesShowNewestFirst()
    {
        Assert.AreEqual(0, _waiting.Rows().Count);
        Open(Api, "first", 1);
        Open(Guid.NewGuid(), "closed workspace", 2);
        Open(Docs, "second", 3);
        _store.Resolve(Open(Api, "settled", 4).Id, new ApprovalGateOutcome.Hold(), GlobalChatDecisionResolver.Terminal);
        Assert.AreEqual("second,first", Titles());
        Assert.AreEqual("docs", _waiting.Rows()[0].WorkspaceTitle);
        Assert.IsInstanceOfType<Deciding>(_waiting.Rows()[0].Stage);

        _open.Remove(Docs);
        var before = _changes;
        _waiting.WorkspacesChanged();
        Assert.AreEqual(before + 1, _changes);
        Assert.AreEqual("first", Titles());
    }

    [TestMethod]
    public void APrivateWorkspacesGateShowsAndStaysOutOfTheHistory()
    {
        var gate = Open(Secret, "hidden from disk");
        Assert.AreEqual("hidden from disk", Titles());
        _waiting.Approve(gate.Id);
        Assert.AreEqual("", Titles());
        Assert.AreEqual(0, _history.Recent(10).Count);
    }

    [TestMethod]
    public void EveryChangeToTheGatesIsAnnounced()
    {
        var gate = Open(Api, "one");
        Assert.AreEqual(1, _changes);
        _store.Supersede(gate.Id);
        Assert.AreEqual(2, _changes);
        var next = Open(Api, "two");
        _store.Resolve(next.Id, new ApprovalGateOutcome.Approve(), GlobalChatDecisionResolver.Companion);
        Assert.AreEqual(4, _changes);
        Assert.AreEqual("", Titles());
    }

    [TestMethod]
    public void ApproveAndHoldSettleAsTheDesktopAndTypeNothing()
    {
        Guid approved = Open(Api, "approve me").Id, held = Open(Api, "hold me").Id;
        _waiting.Approve(approved);
        _waiting.Hold(held);
        Assert.AreEqual(new ApprovalGateState.Approved(null), _store.Gate(approved)!.State);
        Assert.AreEqual(new ApprovalGateState.Held(), _store.Gate(held)!.State);
        Assert.IsTrue(_history.Recent(10).All(entry => entry.ResolvedBy == GlobalChatDecisionResolver.Desktop));
        Assert.AreEqual(2, _history.Recent(10).Count);
        Assert.AreEqual(0, _typed.Count);
        Assert.AreEqual("", Titles());
    }

    [TestMethod]
    public void RequestedChangesAreTypedIntoTheTerminal()
    {
        var gate = Open(Api, "push");
        _waiting.StartWriting(gate.Id);
        Assert.AreEqual(new Writing(""), _waiting.Rows().Single().Stage);
        _waiting.RequestChanges(gate.Id, "Add a test");
        Assert.AreEqual(new ApprovalGateState.ChangesRequested("Add a test"), _store.Gate(gate.Id)!.State);
        Assert.AreEqual(GlobalChatDecisionResolver.Desktop, _store.Gate(gate.Id)!.ResolvedBy);
        StringAssert.Contains(_typed.Single(), "Add a test");
        Assert.AreEqual("", Titles());
    }

    [TestMethod]
    public void BlankFeedbackIsRefusedAndTheGateStillWaits()
    {
        var gate = Open(Api, "push");
        _waiting.StartWriting(gate.Id);
        foreach (var blank in new[] { "", "  ", "\t\n", "\u001b\u0007" })
        {
            _waiting.RequestChanges(gate.Id, blank);
            Assert.AreEqual(new Writing(blank, FeedbackProblem.Blank), _waiting.Rows().Single().Stage);
        }
        Assert.IsTrue(_store.Gate(gate.Id)!.State.IsPending);
        Assert.AreEqual(0, _typed.Count);
        _waiting.KeepDraft(gate.Id, "Now with words");
        Assert.AreEqual(new Writing("Now with words"), _waiting.Rows().Single().Stage);
    }

    [TestMethod]
    public void FeedbackTooLongToTypeWholeIsRefusedAndKept()
    {
        const int limit = ApprovalGateStore.MaxDeliveredFeedbackBytes;
        var gate = Open(Api, "push");
        _waiting.StartWriting(gate.Id);
        // The limit counts UTF-8 bytes: a Japanese character is three, an emoji four.
        foreach (var tooLong in new[] { new string('a', limit + 1), new string('あ', limit / 3 + 1), string.Concat(Enumerable.Repeat("🙂", limit / 4 + 1)) })
        {
            // Said while it is written, and again when it is sent.
            Assert.AreEqual(FeedbackProblem.TooLong, _waiting.KeepDraft(gate.Id, tooLong));
            _waiting.RequestChanges(gate.Id, tooLong);
            Assert.AreEqual(new Writing(tooLong, FeedbackProblem.TooLong), _waiting.Rows().Single().Stage);
        }
        Assert.IsTrue(_store.Gate(gate.Id)!.State.IsPending);
        Assert.AreEqual(0, _typed.Count);

        var longest = new string('あ', limit / 3);
        Assert.IsNull(_waiting.KeepDraft(gate.Id, longest));
        _waiting.RequestChanges(gate.Id, longest);
        StringAssert.EndsWith(_typed.Single(), longest);
    }

    [TestMethod]
    public void LineBreaksFromTheTextBoxReachTheTerminal()
    {
        var gate = Open(Api, "push");
        _waiting.RequestChanges(gate.Id, "Add a test\rRename the file\r\nThen push");
        StringAssert.EndsWith(_typed.Single(), "Add a test\nRename the file\nThen push");
    }

    [TestMethod]
    public void FeedbackThatWasNotDeliveredStaysUntilDismissed()
    {
        foreach (var (refusal, terminal) in new[]
        {
            (ApprovalGateDelivery.SkippedBusyOrNotWaiting, true), (ApprovalGateDelivery.SkippedAuthPrompt, true),
            (ApprovalGateDelivery.SkippedDeliveryFailed, true), (ApprovalGateDelivery.SkippedNoSurface, false),
        })
        {
            _answer = refusal;
            var gate = Open(Api, "push", terminal: terminal);
            _waiting.RequestChanges(gate.Id, "Add a test");
            Assert.AreEqual(new NotDelivered("Add a test", refusal), _waiting.Rows().Single().Stage);
            _waiting.PanelClosed();
            Assert.AreEqual("push", Titles());
            _waiting.Dismiss(gate.Id);
            Assert.AreEqual("", Titles());
        }
    }

    [TestMethod]
    public void AGateSettledElsewhereLeavesUnlessThePersonIsOnItsRow()
    {
        ApprovalGate away = Open(Api, "away", 1), attended = Open(Api, "attended", 2);
        _waiting.Attended = () => attended.Id;
        _store.Resolve(away.Id, new ApprovalGateOutcome.Approve(), GlobalChatDecisionResolver.Companion);
        Assert.AreEqual("attended", Titles());
        _store.Resolve(attended.Id, new ApprovalGateOutcome.Hold(), GlobalChatDecisionResolver.Companion);
        Assert.AreEqual(new SettledElsewhere(new ApprovalGateState.Held()), _waiting.Rows().Single().Stage);
        _waiting.PanelClosed();
        Assert.AreEqual("", Titles());
    }

    [TestMethod]
    public void FeedbackBeingWrittenIsKeptWhenTheGateSettlesElsewhere()
    {
        var gate = Open(Api, "push");
        _waiting.StartWriting(gate.Id);
        _waiting.KeepDraft(gate.Id, "Half a sent");
        // Closing the panel keeps the draft, and so does another gate.
        _waiting.PanelClosed();
        Open(Docs, "another", 5);
        Assert.AreEqual(new Writing("Half a sent"), _waiting.Rows()[1].Stage);
        _store.Supersede(gate.Id);
        Assert.AreEqual(new SettledElsewhere(new ApprovalGateState.Superseded(), "Half a sent"), _waiting.Rows()[1].Stage);
        // Only the person puts away what they wrote.
        _waiting.PanelClosed();
        Assert.AreEqual("another,push", Titles());
        _waiting.Dismiss(gate.Id);
        Assert.AreEqual("another", Titles());
    }

    [TestMethod]
    public void AnEmptyFeedbackBoxNobodyIsInLeavesWithItsGate()
    {
        var gate = Open(Api, "push");
        _waiting.StartWriting(gate.Id);
        _store.Supersede(gate.Id);
        Assert.AreEqual("", Titles());
    }

    [TestMethod]
    public void FeedbackIsKeptWhenTheStoreDropsTheGate()
    {
        var gate = Open(Api, "oldest", -1);
        _waiting.StartWriting(gate.Id);
        _waiting.KeepDraft(gate.Id, "Half a sent");
        for (var index = 0; index < ApprovalGateStore.MaxEntries; index++) Open(Guid.NewGuid(), "filler", index);
        Assert.IsNull(_store.Gate(gate.Id));
        Assert.AreEqual(new SettledElsewhere(null, "Half a sent"), _waiting.Rows().Single().Stage);
    }

    [TestMethod]
    public void TheLoserOfARaceSeesHowTheGateWasSettled()
    {
        var gate = Open(Api, "push");
        _store.Resolve(gate.Id, new ApprovalGateOutcome.Approve("fine"), GlobalChatDecisionResolver.Companion);
        _waiting.RequestChanges(gate.Id, "Too late");
        Assert.AreEqual(new SettledElsewhere(new ApprovalGateState.Approved("fine"), "Too late"), _waiting.Rows().Single().Stage);
        Assert.AreEqual(new ApprovalGateState.Approved("fine"), _store.Gate(gate.Id)!.State);
        Assert.AreEqual(GlobalChatDecisionResolver.Companion, _store.Gate(gate.Id)!.ResolvedBy);
        Assert.AreEqual(0, _typed.Count);
        // A gate the store never had is no row and no crash.
        _waiting.Approve(Guid.NewGuid());
        Assert.AreEqual(1, _waiting.Rows().Count);
    }
}
