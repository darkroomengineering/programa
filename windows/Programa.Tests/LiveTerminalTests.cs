using System.Text;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>The phone's push and live terminal streams: their requests and frames on the wire, what each stream sends
/// and when, and typing from the live view.</summary>
[TestClass]
public sealed class LiveTerminalTests
{
    private static readonly Guid Workspace = Guid.Parse("6F9619FF-8B86-D011-B42D-00C04FC964FF");
    private static readonly Guid Surface = Guid.Parse("0A1B2C3D-4E5F-4061-8273-8495A6B7C8D9");
    private static readonly DateTimeOffset Start = new(2026, 12, 9, 9, 0, 0, TimeSpan.Zero);

    private static CompanionWire.Request? Decode(string json) => CompanionWire.Decode(Encoding.UTF8.GetBytes(json));

    private static GlobalChatRequest? Global(string inner) => (Decode("{\"global\":{\"_0\":" + inner + "}}") as CompanionWire.Request.Global)?.Value;

    private static JsonObject Parse(byte[] bytes) => (JsonObject)JsonNode.Parse(bytes)!;

    [TestMethod]
    public void DecodesTheStreamRequests()
    {
        var epoch = Guid.NewGuid();
        Assert.AreEqual(new CompanionWire.Request.Subscribe(null, null), Decode("""{"subscribe":{}}"""));
        Assert.AreEqual(new CompanionWire.Request.Subscribe(epoch, 42), Decode($$$"""{"subscribe":{"epoch":"{{{CompanionWire.Uuid(epoch)}}}","after":42}}"""));
        Assert.IsNull(Decode("""{"subscribe":{"after":"x"}}"""));
        Assert.AreEqual(new CompanionWire.Request.LiveTerminal(Workspace, null), Decode($$$"""{"liveTerminal":{"workspaceID":"{{{Workspace}}}"}}"""));
        Assert.AreEqual(new CompanionWire.Request.LiveTerminal(Workspace, Surface),
            Decode($$$"""{"liveTerminal":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}"}}"""));
        Assert.IsNull(Decode("""{"liveTerminal":{}}"""));
    }

    [TestMethod]
    public void DecodesEachKindOfTerminalInput()
    {
        var id = Guid.NewGuid();
        GlobalChatRequest? Input(string input) =>
            Global($$$"""{"terminalInput":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","input":{{{input}}},"id":"{{{id}}}"}}""");
        Assert.AreEqual(new GlobalChatRequest.TerminalInput(Workspace, Surface, new LiveTerminalInput.Text("ls\n"), id), Input("""{"text":{"_0":"ls\n"}}"""));
        Assert.AreEqual(new LiveTerminalInput.Paste("a\nb"), (Input("""{"paste":{"_0":"a\nb"}}""") as GlobalChatRequest.TerminalInput)?.Typed);
        Assert.AreEqual(new LiveTerminalInput.Key(LiveTerminalKey.CtrlC), (Input("""{"key":{"_0":"ctrlC"}}""") as GlobalChatRequest.TerminalInput)?.Typed);
        Assert.AreEqual(new LiveTerminalInput.Key(LiveTerminalKey.Up), (Input("""{"key":{"_0":"up"}}""") as GlobalChatRequest.TerminalInput)?.Typed);
        Assert.AreEqual(new LiveTerminalInput.Control("r"), (Input("""{"control":{"_0":"r"}}""") as GlobalChatRequest.TerminalInput)?.Typed);
        // A key the phone may not name, and an unknown case, are refused.
        Assert.IsNull(Input("""{"key":{"_0":"f12"}}"""));
        Assert.IsNull(Input("""{"raw":{"_0":"x"}}"""));
    }

    [TestMethod]
    public void OnlyBoundedInputIsAcceptable()
    {
        Assert.IsTrue(new LiveTerminalInput.Text("x").IsAcceptable);
        Assert.IsFalse(new LiveTerminalInput.Text("").IsAcceptable);
        Assert.IsFalse(new LiveTerminalInput.Text(new string('x', LiveTerminalInput.MaximumTextBytes + 1)).IsAcceptable);
        Assert.IsTrue(new LiveTerminalInput.Paste(new string('x', LiveTerminalInput.MaximumPasteBytes)).IsAcceptable);
        Assert.IsTrue(new LiveTerminalInput.Control("z").IsAcceptable);
        Assert.IsFalse(new LiveTerminalInput.Control("Z").IsAcceptable);
        Assert.IsFalse(new LiveTerminalInput.Control("ab").IsAcceptable);
        Assert.AreEqual("ctrl+c", MainWindow.GlobalAccess.KeyName(LiveTerminalKey.CtrlC));
        Assert.AreEqual("backspace", MainWindow.GlobalAccess.KeyName(LiveTerminalKey.Backspace));
        Assert.IsNotNull(NamedKeys.Parse(MainWindow.GlobalAccess.KeyName(LiveTerminalKey.Escape)));
    }

    [TestMethod]
    public void EnterDoesNotAnswerACodexApproval()
    {
        static bool Accepts(LiveTerminalInput input, GlobalChatPromptKind kind, string app) => MainWindow.GlobalAccess.AnswersPrompt(input, kind, app);
        var enter = new LiveTerminalInput.Key(LiveTerminalKey.Enter);
        // Enter takes whichever option is highlighted, so only the card's Allow can approve.
        foreach (var input in new LiveTerminalInput[] { enter, new LiveTerminalInput.Text("y"), new LiveTerminalInput.Paste("1"), new LiveTerminalInput.Control("m") })
            Assert.IsFalse(Accepts(input, GlobalChatPromptKind.Permission, "codex"), input.ToString());
        foreach (var input in new LiveTerminalInput[] { new LiveTerminalInput.Key(LiveTerminalKey.Escape), new LiveTerminalInput.Key(LiveTerminalKey.CtrlC), new LiveTerminalInput.Control("c") })
            Assert.IsTrue(Accepts(input, GlobalChatPromptKind.Permission, "codex"), input.ToString());
        Assert.IsTrue(Accepts(enter, GlobalChatPromptKind.Question, "codex"));
        Assert.IsTrue(Accepts(enter, GlobalChatPromptKind.Permission, "claude-code"));
    }

    [TestMethod]
    public void EncodesLiveTerminalFramesAsSwiftDoes()
    {
        var screen = Parse(CompanionWire.Encode(CompanionWire.Frame(new LiveTerminalFrame.Screen(new LiveTerminalScreen(Surface, "pwsh", "PS> _", 80, 24)))));
        var value = screen["screen"]!["_0"]!;
        Assert.AreEqual(CompanionWire.Uuid(Surface), value["surfaceID"]!.GetValue<string>());
        Assert.AreEqual("PS> _", value["text"]!.GetValue<string>());
        Assert.AreEqual(80, value["columns"]!.GetValue<int>());
        Assert.AreEqual("""{"heartbeat":{}}""", Encoding.UTF8.GetString(CompanionWire.Encode(CompanionWire.Frame(new LiveTerminalFrame.Heartbeat()))));
        Assert.AreEqual("""{"end":{"_0":"authPrompt"}}""", Encoding.UTF8.GetString(CompanionWire.Encode(CompanionWire.Frame(new LiveTerminalFrame.End(LiveTerminalEnd.AuthPrompt)))));
        var answer = Parse(CompanionWire.Global(new GlobalChatResponse.LiveTerminal(new LiveTerminalFrame.Heartbeat())));
        Assert.IsNotNull(answer["global"]!["_0"]!["liveTerminal"]!["_0"]!["heartbeat"]);
    }

    [TestMethod]
    public void BothSnapshotsOfferPushAndTheLiveTerminal()
    {
        var inbox = Parse(CompanionWire.Snapshot(null))["snapshot"]!["_0"]!;
        Assert.IsTrue(inbox["supportsPush"]!.GetValue<bool>());
        Assert.IsTrue(inbox["supportsLiveTerminal"]!.GetValue<bool>());
        Assert.IsTrue(inbox["supportsWorkspaces"]!.GetValue<bool>());
        var empty = new GlobalChatSnapshot([], false, [], [], 0, GlobalChatProvider.Claude, Guid.NewGuid(), GlobalChatPersona.Neutral,
            new GlobalChatIdentity("Ultra", null), false, null, null);
        var chat = Parse(CompanionWire.Global(new GlobalChatResponse.Snapshot(empty)))["global"]!["_0"]!["snapshot"]!["_0"]!;
        Assert.IsTrue(chat["supportsPush"]!.GetValue<bool>());
        Assert.IsTrue(chat["supportsLiveTerminal"]!.GetValue<bool>());
    }

    [TestMethod]
    public void AReconnectionCanDeliverDisabledAfterAHigherGlobalSequence()
    {
        var previous = new PushStream();
        var prior = Encoding.UTF8.GetBytes("""{"global":{"_0":{"snapshot":{}}}}""");
        for (var index = 0; index < 5; index++) previous.Sent(CompanionWire.Topic.Global, prior, Start);
        var high = Parse(previous.Heartbeat(Start + PushStream.HeartbeatInterval)!);
        var replacement = new PushStream();
        replacement.Sent(CompanionWire.Topic.List, "{}"u8.ToArray(), Start);
        var disabled = CompanionWire.Global(new GlobalChatResponse.Failure(GlobalChatIssue.Disabled));
        var low = Parse(replacement.Change(CompanionWire.Topic.Global, disabled)!);
        Assert.AreEqual(5L, high["sequence"]!.GetValue<long>());
        Assert.AreEqual(2L, low["sequence"]!.GetValue<long>());
        Assert.AreNotEqual(high["epoch"]!.GetValue<string>(), low["epoch"]!.GetValue<string>());
        Assert.AreEqual("disabled", low["response"]!["global"]!["_0"]!["failure"]!["_0"]!.GetValue<string>());
    }

    [TestMethod]
    public void EachTopicFollowsItsOwnGrant()
    {
        var viewOnly = new CompanionGrant(true, false, false, WorkspaceScope.AllowedFolders);
        var chatOnly = new CompanionGrant(false, false, true, WorkspaceScope.AllowedFolders);
        Assert.IsTrue(Companion.Carries(CompanionWire.Topic.Workspaces, viewOnly));
        Assert.IsFalse(Companion.Carries(CompanionWire.Topic.Global, viewOnly));
        Assert.IsTrue(Companion.Carries(CompanionWire.Topic.Global, chatOnly));
        Assert.IsFalse(Companion.Carries(CompanionWire.Topic.Workspaces, chatOnly));
        Assert.IsTrue(Companion.Carries(CompanionWire.Topic.List, CompanionGrant.None));
        // A stream remembers what it sent, so a turned-off topic can send its Disabled answer once.
        var stream = new PushStream();
        Assert.IsFalse(stream.HasSent(CompanionWire.Topic.Workspaces));
        var snapshot = """{"workspace":{"_0":{"snapshot":{}}}}"""u8.ToArray();
        Assert.AreEqual("workspaces", Parse(stream.Change(CompanionWire.Topic.Workspaces, snapshot)!)["topic"]!.GetValue<string>());
        stream.Sent(CompanionWire.Topic.Workspaces, snapshot, Start);
        Assert.IsTrue(stream.HasSent(CompanionWire.Topic.Workspaces));
    }

    [TestMethod]
    public void ASubscriptionSendsATopicOnlyWhenItChangedAndBeatsWhenQuiet()
    {
        var epoch = Guid.NewGuid();
        var stream = new PushStream(epoch);
        var list = Encoding.UTF8.GetBytes("""{"snapshot":{"_0":{"jobs":[]}}}""");
        var first = stream.Change(CompanionWire.Topic.List, list);
        Assert.IsNotNull(first);
        var push = Parse(first);
        Assert.AreEqual(CompanionWire.Uuid(epoch), push["epoch"]!.GetValue<string>());
        Assert.AreEqual(1, push["sequence"]!.GetValue<long>());
        Assert.AreEqual("list", push["topic"]!.GetValue<string>());
        Assert.IsNotNull(push["response"]!["snapshot"]);
        stream.Sent(CompanionWire.Topic.List, list, Start);

        // The same answer again is not sent; a changed one is, with the next sequence.
        Assert.IsNull(stream.Change(CompanionWire.Topic.List, [.. list]));
        var changed = Encoding.UTF8.GetBytes("""{"snapshot":{"_0":{"jobs":[1]}}}""");
        Assert.AreEqual(2, Parse(stream.Change(CompanionWire.Topic.List, changed)!)["sequence"]!.GetValue<long>());
        // An answer over the frame limit stays with the phone's poll.
        Assert.IsNull(stream.Change(CompanionWire.Topic.Global, new byte[CompanionWire.MaximumResponseBytes]));

        Assert.IsNull(stream.Heartbeat(Start + TimeSpan.FromSeconds(9)));
        var beat = Parse(stream.Heartbeat(Start + PushStream.HeartbeatInterval)!);
        Assert.AreEqual(1, beat["sequence"]!.GetValue<long>());
        Assert.IsNull(beat["topic"]);
        Assert.IsNull(beat["response"]);
    }

    [TestMethod]
    public void ALiveTerminalSendsAScreenOnlyWhenItChangedAndKeepsItsTerminal()
    {
        var stream = new LiveTerminalStream(null);
        LiveTerminalFrame Screen(string text) => new LiveTerminalFrame.Screen(new LiveTerminalScreen(Surface, "pwsh", text, 80, 24));
        Assert.AreEqual(Screen("a"), stream.Next(Screen("a"), Start));
        // The focused terminal resolves once; later ticks ask for that terminal.
        Assert.AreEqual(Surface, stream.SurfaceId);
        Assert.IsNull(stream.Next(Screen("a"), Start + TimeSpan.FromSeconds(1)));
        Assert.IsInstanceOfType<LiveTerminalFrame.Heartbeat>(stream.Next(Screen("a"), Start + LiveTerminalStream.HeartbeatInterval));
        Assert.AreEqual(Screen("b"), stream.Next(Screen("b"), Start + TimeSpan.FromSeconds(6)));
        // A screen the network dropped goes out again.
        stream.Dropped();
        Assert.AreEqual(Screen("b"), stream.Next(Screen("b"), Start + TimeSpan.FromSeconds(7)));
        Assert.IsInstanceOfType<LiveTerminalFrame.End>(stream.Next(new LiveTerminalFrame.End(LiveTerminalEnd.Unavailable), Start + TimeSpan.FromSeconds(8)));
    }

    private sealed class Workspaces : IGlobalWorkspaces
    {
        internal readonly List<(Guid Surface, LiveTerminalInput Input, Guid Id)> Typed = [];

        public IReadOnlyList<GlobalChatWorkspace> Snapshot() => [];
        public GlobalChatTerminal? Terminal(Guid workspaceId, Guid surfaceId) => null;
        public GlobalChatAction? Prepare(Guid workspaceId, Guid surfaceId, string text) => null;
        public bool Deliver(GlobalChatAction action) => false;
        public bool Answer(Guid promptId, bool allow) => false;
        public IReadOnlyList<GlobalChatEvent> Events() => [];

        public bool DeliverInput(Guid workspaceId, Guid surfaceId, LiveTerminalInput input, Guid id)
        {
            if (surfaceId != Surface) return false;
            Typed.Add((surfaceId, input, id));
            return true;
        }
    }

    private sealed class Runner : IGlobalChatRunner
    {
        public Task<GlobalProviderReply> RunAsync(GlobalChatProvider provider, string prompt, string? sessionId, string directory, CancellationToken token) =>
            Task.FromResult(new GlobalProviderReply("", null));
    }

    [TestMethod]
    public void TheLiveViewTypesOnlyWithRemoteControl()
    {
        var directory = Path.Combine(Path.GetTempPath(), "programa-live-" + Guid.NewGuid().ToString("N"));
        try
        {
            var workspaces = new Workspaces();
            var allowed = false;
            var controller = new GlobalChatController(directory, workspaces, new Runner(),
                () => (GlobalChatPersona.Neutral, new GlobalChatIdentity("Ultra", null)), _ => { }) { AllowsTyping = () => allowed };
            var typed = new GlobalChatRequest.TerminalInput(Workspace, Surface, new LiveTerminalInput.Text("ls\n"), Guid.NewGuid());
            Assert.AreEqual(new GlobalChatResponse.Failure(GlobalChatIssue.Stale), controller.Handle(typed));
            Assert.AreEqual(0, workspaces.Typed.Count);

            allowed = true;
            Assert.AreEqual(new GlobalChatResponse.LiveTerminal(new LiveTerminalFrame.Heartbeat()), controller.Handle(typed));
            Assert.AreEqual(typed.Typed, workspaces.Typed.Single().Input);
            Assert.AreEqual(new GlobalChatResponse.Failure(GlobalChatIssue.Stale), controller.Handle(typed with { SurfaceId = Guid.NewGuid() }));
        }
        finally
        {
            try { Directory.Delete(directory, true); }
            catch (DirectoryNotFoundException) { }
        }
    }
}
