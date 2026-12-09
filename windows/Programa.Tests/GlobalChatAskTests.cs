using System.Collections.Concurrent;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>Agents' ask cards (`programa ask`): the rules a question passes, one open ask per terminal, the owner's
/// answer reaching only the agent that asked, and the card on the iPhone wire.</summary>
[TestClass]
public sealed class GlobalChatAskTests
{
    private static readonly Guid Workspace = Guid.NewGuid(), Surface = Guid.NewGuid();
    private string _directory = "";
    private readonly ConcurrentQueue<Action> _posted = new();
    private DateTimeOffset _now = new(2026, 12, 1, 9, 0, 0, TimeSpan.Zero);
    private readonly Dictionary<(Guid, Guid), GlobalAskTarget> _terminals = [];

    [TestInitialize]
    public void Setup()
    {
        _directory = Path.Combine(Path.GetTempPath(), "programa-asks-" + Guid.NewGuid().ToString("N"));
        _terminals[(Workspace, Surface)] = Target("claude-code:s1");
    }

    [TestCleanup]
    public void Cleanup()
    {
        try { Directory.Delete(_directory, true); }
        catch (DirectoryNotFoundException) { }
    }

    private static GlobalAskTarget Target(string? session) => new("api", "claude", GlobalChatProvider.Claude, session, 42);

    private GlobalChatAsks Asks() => new((workspace, surface) => _terminals.GetValueOrDefault((workspace, surface)), () => _now);

    private static readonly string[] Choices = ["Keep the cache", "Drop it"];

    private sealed class Workspaces : IGlobalWorkspaces
    {
        internal readonly List<GlobalChatAction> Delivered = [];
        internal bool Waiting = true;

        public IReadOnlyList<GlobalChatWorkspace> Snapshot() => [];
        public GlobalChatTerminal? Terminal(Guid workspaceId, Guid surfaceId) => null;
        public GlobalChatAction? Prepare(Guid workspaceId, Guid surfaceId, string text) =>
            Waiting ? new GlobalChatAction(Guid.NewGuid(), workspaceId, surfaceId, "api", "claude", text) : null;
        public bool Deliver(GlobalChatAction action)
        {
            Delivered.Add(action);
            return true;
        }
        public bool Answer(Guid promptId, bool allow) => false;
        public IReadOnlyList<GlobalChatEvent> Events() => [];
    }

    private sealed class Runner : IGlobalChatRunner
    {
        public Task<GlobalProviderReply> RunAsync(GlobalChatProvider provider, string prompt, string? sessionId, string directory, CancellationToken token) =>
            Task.FromResult(new GlobalProviderReply("""{"reply":"ok","followUp":null,"preview":null}""", null));
    }

    [TestMethod]
    public void AQuestionNeedsTwoToFiveOneLineOptionsThatDoNotMimicUltrasButtons()
    {
        var valid = GlobalChatAsks.Validated("  Which way?  ", [" Keep the cache", "Drop it\t"]);
        Assert.IsNotNull(valid);
        Assert.AreEqual("Which way?", valid.Value.Question);
        CollectionAssert.AreEqual(Choices, valid.Value.Options);

        Assert.IsNull(GlobalChatAsks.Validated("Which way?", ["Only one"]));
        Assert.IsNull(GlobalChatAsks.Validated("Which way?", ["a", "b", "c", "d", "e", "f"]));
        Assert.IsNull(GlobalChatAsks.Validated("Which way?", ["Same", "Same"]));
        Assert.IsNull(GlobalChatAsks.Validated("/compact", Choices));
        Assert.IsNull(GlobalChatAsks.Validated("", Choices));
        Assert.IsNull(GlobalChatAsks.Validated(new string('x', 1025), Choices));
        Assert.IsNull(GlobalChatAsks.Validated("Which way?", ["Keep", "- Drop"]));
        Assert.IsNull(GlobalChatAsks.Validated("Which way?", ["Keep", "Drop    it"]));
        Assert.IsNull(GlobalChatAsks.Validated("Which way?", ["Keep", "Drop\nit"]));
        Assert.IsNull(GlobalChatAsks.Validated("Which‮way?", Choices));
        Assert.IsNull(GlobalChatAsks.Validated("Which way?", ["Keep", "Drop​it"]));
        Assert.IsNull(GlobalChatAsks.Validated("Which way?", ["Keep", new string('x', 201)]));
        // Ultra's own buttons, in either language and however they are dressed up.
        Assert.IsNull(GlobalChatAsks.Validated("Merge?", ["Ship", "Wait"]));
        Assert.IsNull(GlobalChatAsks.Validated("Send?", ["Don’t send!", "Send later"]));
        Assert.IsNull(GlobalChatAsks.Validated("Run it?", ["Allow", "Not yet"]));
        Assert.IsNull(GlobalChatAsks.Validated("実行？", ["許可", "後で"]));
        Assert.IsNotNull(GlobalChatAsks.Validated("Ship it now?", ["Ship it now", "Wait for review"]));
    }

    [TestMethod]
    public void ATerminalHasOneOpenAskAndAsksAtMostOnceASecond()
    {
        var asks = Asks();
        var (opened, first) = asks.Open("Which way?", Choices, Workspace, Surface, Target("claude-code:s1"));
        Assert.AreEqual(GlobalChatAsks.Opened.Opened, opened);
        Assert.AreEqual(GlobalChatAsks.Opened.TooSoon, asks.Open("Again?", Choices, Workspace, Surface, Target("claude-code:s1")).Result);

        _now += TimeSpan.FromSeconds(2);
        var (_, second) = asks.Open("Again?", Choices, Workspace, Surface, Target("claude-code:s1"));
        Assert.AreEqual(GlobalChatCardStatus.Replaced, asks.Card(first!.Value)!.State.Status);
        Assert.IsTrue(asks.Card(second!.Value)!.State.IsPending);

        // At most 8 open across terminals; another terminal's ninth is refused.
        for (var index = 0; index < 7; index++)
        {
            var (workspace, surface) = (Guid.NewGuid(), Guid.NewGuid());
            _terminals[(workspace, surface)] = Target($"codex:{index}");
            Assert.AreEqual(GlobalChatAsks.Opened.Opened, asks.Open("Which?", Choices, workspace, surface, Target($"codex:{index}")).Result);
        }
        var (lastWorkspace, lastSurface) = (Guid.NewGuid(), Guid.NewGuid());
        _terminals[(lastWorkspace, lastSurface)] = Target("codex:9");
        Assert.AreEqual(GlobalChatAsks.Opened.TooManyOpen, asks.Open("Which?", Choices, lastWorkspace, lastSurface, Target("codex:9")).Result);
        // A terminal with an open ask can still replace it.
        _now += TimeSpan.FromSeconds(2);
        Assert.AreEqual(GlobalChatAsks.Opened.Opened, asks.Open("Third?", Choices, Workspace, Surface, Target("claude-code:s1")).Result);
    }

    [TestMethod]
    public void OnlyTheTerminalThatAskedCanCloseItsAsk()
    {
        var asks = Asks();
        var id = asks.Open("Which way?", Choices, Workspace, Surface, Target("claude-code:s1")).Id!.Value;
        Assert.IsNull(asks.Close(id, Workspace, Guid.NewGuid()));
        Assert.IsNull(asks.Close(Guid.NewGuid(), Workspace, Surface));
        Assert.AreEqual(GlobalChatCardStatus.Closed, asks.Close(id, Workspace, Surface)!.Status);
        // Closing again reports the card as it stands.
        Assert.AreEqual(GlobalChatCardStatus.Closed, asks.Close(id, Workspace, Surface)!.Status);
    }

    [TestMethod]
    public void TheAnswerReachesOnlyTheAgentThatAskedWhileItWaits()
    {
        var asks = Asks();
        var workspaces = new Workspaces();
        Guid Ask()
        {
            _now += TimeSpan.FromSeconds(2);
            return asks.Open("Which way?", Choices, Workspace, Surface, _terminals[(Workspace, Surface)]).Id!.Value;
        }

        var sent = Ask();
        Assert.AreEqual(GlobalChatAsks.Choice.Sent, asks.Choose(sent, 1, workspaces.Prepare, workspaces.Deliver, out var action));
        Assert.AreEqual("Drop it", action!.Text);
        Assert.AreEqual(new GlobalChatCardState(GlobalChatCardStatus.Answered, "Drop it"), asks.Card(sent)!.State);
        // A settled card takes no second answer, and an option out of range is refused.
        Assert.AreEqual(GlobalChatAsks.Choice.Stale, asks.Choose(sent, 0, workspaces.Prepare, workspaces.Deliver, out _));
        Assert.AreEqual(GlobalChatAsks.Choice.Stale, asks.Choose(Ask(), 2, workspaces.Prepare, workspaces.Deliver, out _));

        workspaces.Waiting = false;
        var busy = Ask();
        Assert.AreEqual(GlobalChatAsks.Choice.Settled, asks.Choose(busy, 0, workspaces.Prepare, workspaces.Deliver, out action));
        Assert.IsNull(action);
        Assert.AreEqual(GlobalChatCardFailure.NotWaiting, asks.Card(busy)!.State.Failure);

        workspaces.Waiting = true;
        var changed = Ask();
        _terminals[(Workspace, Surface)] = Target(null);
        asks.Choose(changed, 0, workspaces.Prepare, workspaces.Deliver, out _);
        Assert.AreEqual(GlobalChatCardFailure.AgentChanged, asks.Card(changed)!.State.Failure);

        _terminals[(Workspace, Surface)] = Target("claude-code:s1");
        var closed = Ask();
        _terminals.Remove((Workspace, Surface));
        asks.Choose(closed, 0, workspaces.Prepare, workspaces.Deliver, out _);
        Assert.AreEqual(GlobalChatCardFailure.TerminalClosed, asks.Card(closed)!.State.Failure);
        Assert.AreEqual(1, workspaces.Delivered.Count);
    }

    [TestMethod]
    public void ANewTurnOrAnotherSessionSupersedesTheOpenAsk()
    {
        var asks = Asks();
        var first = asks.Open("Which way?", Choices, Workspace, Surface, Target("claude-code:s1")).Id!.Value;
        asks.Supersede(Workspace, Surface);
        Assert.AreEqual(GlobalChatCardStatus.Superseded, asks.Card(first)!.State.Status);

        _now += TimeSpan.FromSeconds(2);
        var second = asks.Open("Which way?", Choices, Workspace, Surface, Target("claude-code:s1")).Id!.Value;
        _terminals[(Workspace, Surface)] = Target("claude-code:s2");
        asks.SupersedeOrphans();
        Assert.AreEqual(GlobalChatCardStatus.Superseded, asks.Card(second)!.State.Status);
        Assert.AreEqual("This question no longer applies: the agent moved on or its terminal closed.", GlobalChatAsks.Outcome(asks.Card(second)!.State));
    }

    [TestMethod]
    public void ChoosingRecordsTheReplyAndThePhoneSeesTheCard()
    {
        var asks = Asks();
        var workspaces = new Workspaces();
        var controller = new GlobalChatController(_directory, workspaces, new Runner(),
            () => (GlobalChatPersona.Neutral, new GlobalChatIdentity("Ultra", null)), _posted.Enqueue, null, asks);
        var id = asks.Open("Which way?", Choices, Workspace, Surface, Target("claude-code:s1")).Id!.Value;

        var before = ((GlobalChatResponse.Snapshot)controller.Handle(new GlobalChatRequest.Snapshot())).Value;
        var card = CompanionWire.Card(before.Cards.Single());
        Assert.AreEqual(CompanionWire.Uuid(id), (string?)card["id"]);
        Assert.IsNotNull(card["state"]!["pending"]);
        var ask = card["content"]!["ask"]!["_0"]!;
        Assert.AreEqual("Which way?", (string?)ask["question"]);
        Assert.AreEqual("claude", (string?)ask["provider"]);
        Assert.AreEqual(CompanionWire.Uuid(Surface), (string?)ask["surfaceID"]);
        CollectionAssert.AreEqual(Choices, ask["options"]!.AsArray().Select(option => (string?)option).ToArray());

        // The phone's choose(cardID:option:).
        var request = (CompanionWire.Decode(Encoding.UTF8.GetBytes("{\"global\":{\"_0\":{\"choose\":{\"cardID\":\"" + CompanionWire.Uuid(id) + "\",\"option\":0}}}}"))
            as CompanionWire.Request.Global)?.Value;
        Assert.AreEqual(new GlobalChatRequest.Choose(id, 0), request);
        var after = ((GlobalChatResponse.Snapshot)controller.Handle(request!)).Value;
        Assert.AreEqual("Keep the cache", after.Messages.Last().Text);
        Assert.AreEqual(GlobalChatRole.Activity, after.Messages.Last().Role);
        Assert.AreEqual("Keep the cache", (string?)CompanionWire.Card(after.Cards.Single())["state"]!["answered"]!["choice"]);
        Assert.IsInstanceOfType<GlobalChatResponse.Failure>(controller.Handle(request!));

        _now += TimeSpan.FromSeconds(2);
        var dismissed = asks.Open("Again?", Choices, Workspace, Surface, Target("claude-code:s1")).Id!.Value;
        controller.Handle(new GlobalChatRequest.Dismiss(dismissed));
        Assert.IsNotNull(CompanionWire.Card(asks.Card(dismissed)!)["state"]!["dismissed"]);
        workspaces.Waiting = false;
        _now += TimeSpan.FromSeconds(2);
        var failed = asks.Open("Third?", Choices, Workspace, Surface, Target("claude-code:s1")).Id!.Value;
        controller.Handle(new GlobalChatRequest.Choose(failed, 1));
        Assert.AreEqual("notWaiting", (string?)CompanionWire.Card(asks.Card(failed)!)["state"]!["failed"]!["_0"]);
    }

    [TestMethod]
    public void TheCallerPidComesFromThePipeNotTheClient()
    {
        using var document = JsonDocument.Parse("""{"question":"Which?","_caller_pid":1}""");
        var parameters = ControlServer.WithCaller(document.RootElement, 4242);
        Assert.AreEqual(4242u, parameters.GetProperty(MainWindow.CallerPidParameter).GetUInt32());
        Assert.AreEqual("Which?", parameters.GetProperty("question").GetString());
    }

    [TestMethod]
    public void TheCliIdsNameTheSameTerminal()
    {
        var id = Guid.NewGuid();
        Assert.AreEqual(id, MainWindow.AskId("workspace-" + id.ToString("N")));
        Assert.AreEqual(id, MainWindow.AskId(id.ToString("D").ToUpperInvariant()));
        Assert.IsNull(MainWindow.AskId(null));
    }
}
