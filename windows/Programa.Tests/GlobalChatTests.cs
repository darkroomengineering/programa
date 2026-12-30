using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class GlobalChatTests
{
    private string _directory = "";

    [TestInitialize]
    public void Setup() => _directory = Path.Combine(Path.GetTempPath(), "programa-global-" + Guid.NewGuid().ToString("N"));

    [TestCleanup]
    public void Cleanup()
    {
        try { Directory.Delete(_directory, true); }
        catch (DirectoryNotFoundException) { }
    }

    internal sealed class FakeWorkspaces : IGlobalWorkspaces
    {
        internal static readonly Guid Workspace = Guid.NewGuid(), Surface = Guid.NewGuid();
        internal readonly List<GlobalChatEvent> Journal = [];
        internal readonly List<GlobalChatAction> Delivered = [];
        internal bool Deliverable = true;
        internal readonly List<(Guid, bool)> Answers = [];

        public IReadOnlyList<GlobalChatWorkspace> Snapshot() =>
            [new GlobalChatWorkspace(Workspace, "api", [new GlobalChatSurface(Surface, "claude", GlobalChatProvider.Claude, GlobalChatActivity.Idle, null)])];

        public GlobalChatTerminal? Terminal(Guid workspaceId, Guid surfaceId) =>
            workspaceId == Workspace && surfaceId == Surface ? new GlobalChatTerminal(workspaceId, surfaceId, "claude", "$ ready") : null;

        public GlobalChatAction? Prepare(Guid workspaceId, Guid surfaceId, string text) =>
            Deliverable ? new GlobalChatAction(Guid.NewGuid(), workspaceId, surfaceId, "api", "claude", text) : null;

        public bool Deliver(GlobalChatAction action)
        {
            if (!Deliverable) return false;
            Delivered.Add(action);
            return true;
        }

        public bool Answer(Guid promptId, bool allow)
        {
            Answers.Add((promptId, allow));
            return true;
        }

        public IReadOnlyList<GlobalChatEvent> Events() => Journal;
    }

    internal sealed class FakeRunner : IGlobalChatRunner
    {
        internal readonly List<(GlobalChatProvider Provider, string Prompt, string? Session)> Calls = [];
        internal CancellationToken LastToken;
        internal Func<GlobalChatProvider, Task<GlobalProviderReply>> Answer = _ => Task.FromResult(new GlobalProviderReply("""{"reply":"All quiet.","followUp":null,"preview":null}""", "11111111-1111-1111-1111-111111111111"));

        public Task<GlobalProviderReply> RunAsync(GlobalChatProvider provider, string prompt, string? sessionId, string directory, CancellationToken token)
        {
            Calls.Add((provider, prompt, sessionId));
            LastToken = token;
            return Answer(provider);
        }
    }

    private GlobalChatController Controller(FakeWorkspaces? workspaces = null, FakeRunner? runner = null) =>
        new(_directory, workspaces ?? new FakeWorkspaces(), runner ?? new FakeRunner(),
            () => (GlobalChatPersona.Neutral, new GlobalChatIdentity("Ultra", null)), action => action());

    private static GlobalChatSnapshot Snapshot(GlobalChatResponse response) =>
        response is GlobalChatResponse.Snapshot { Value: var snapshot } ? snapshot : throw new AssertFailedException($"Expected a snapshot, got {response}.");

    private static GlobalChatSnapshot Current(GlobalChatController controller) => Snapshot(controller.Handle(new GlobalChatRequest.Snapshot()));

    [TestMethod]
    public void IdentityKeepsTheFirstEmojiAndTwentyFourCharactersOfTheName()
    {
        Assert.AreEqual("Ultra", GlobalChatIdentity.Standard.Name);
        Assert.AreEqual("🤖", GlobalChatIdentity.Standard.Emoji);
        var identity = new GlobalChatIdentity("  Night \n  Watch  ", " 👩‍💻🚀 ");
        Assert.AreEqual("Night Watch", identity.Name);
        Assert.AreEqual("👩‍💻", identity.Emoji);
        Assert.AreEqual(24, new GlobalChatIdentity(new string('a', 40), "").Name.Length);
        Assert.AreEqual("🤖", new GlobalChatIdentity("", "   ").Emoji);
    }

    [TestMethod]
    public void SettingsReadThePersonaNameAndEmoji()
    {
        var settings = AppSettings.Parse("""{ "globalChat": { "persona": "kawaii", "name": "Hal", "emoji": "🛰️" } }""");
        Assert.AreEqual(GlobalChatPersona.Kawaii, settings.GlobalChatPersona);
        Assert.AreEqual("Hal", settings.GlobalChatIdentity.Name);
        var defaults = AppSettings.Parse("""{ "globalChat": { "persona": "pirate" } }""");
        Assert.AreEqual(GlobalChatPersona.Overseer, defaults.GlobalChatPersona);
        Assert.AreEqual(GlobalChatIdentity.Standard, defaults.GlobalChatIdentity);
    }

    [TestMethod]
    public void AnswersReadAsJsonInOrOutOfACodeFence()
    {
        var workspace = Guid.NewGuid();
        var surface = Guid.NewGuid();
        var json = $$"""{"reply":"Sending it.","followUp":{"target":{"workspaceID":"{{workspace}}","surfaceID":"{{surface}}"},"text":"run the tests"},"preview":null}""";
        var plain = GlobalChatController.ParseAnswer(json);
        Assert.IsNotNull(plain);
        Assert.AreEqual("run the tests", plain.FollowUp?.Text);
        Assert.AreEqual(surface, plain.FollowUp?.Target.SurfaceId);
        var fenced = GlobalChatController.ParseAnswer("```json\n" + json + "\n```");
        Assert.AreEqual("Sending it.", fenced?.Reply);
        Assert.IsNull(GlobalChatController.ParseAnswer("Just prose."));
        Assert.IsNull(GlobalChatController.ParseAnswer("""{"reply":"x","followUp":{"text":"no target"}}"""));
    }

    [TestMethod]
    public void ATurnStoresTheReplyAndSurvivesARestart()
    {
        var runner = new FakeRunner();
        var controller = Controller(runner: runner);
        var revision = Current(controller).ProviderRevision;
        Snapshot(controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "  What needs me?  ", null, revision)));
        Assert.AreEqual(GlobalChatProvider.Codex, runner.Calls.Single().Provider);
        StringAssert.Contains(runner.Calls[0].Prompt, "Owner message: What needs me?");
        StringAssert.Contains(runner.Calls[0].Prompt, FakeWorkspaces.Workspace.ToString("D").ToUpperInvariant());
        var after = Current(controller);
        Assert.IsFalse(after.Busy);
        Assert.AreEqual(2, after.Messages.Count);
        Assert.AreEqual("What needs me?", after.Messages[0].Text);
        Assert.AreEqual("All quiet.", after.Messages[1].Text);
        Assert.AreEqual(GlobalChatRole.Assistant, after.Messages[1].Role);

        var reopened = Controller(runner: runner);
        Assert.AreEqual(2, Current(reopened).Messages.Count);
        reopened.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "And now?", null, revision));
        Assert.AreEqual("11111111-1111-1111-1111-111111111111", runner.Calls[^1].Session);
    }

    private GlobalChatController Limited(int bytes, FakeRunner? runner = null) =>
        new(_directory, new FakeWorkspaces(), runner ?? new FakeRunner(),
            () => (GlobalChatPersona.Neutral, new GlobalChatIdentity("Ultra", null)), action => action()) { HistoryLimit = bytes };

    [TestMethod]
    public void AConversationOverTheSizeLimitKeepsItsNewestMessages()
    {
        const int limit = 12_000;
        var controller = Limited(limit);
        var revision = Current(controller).ProviderRevision;
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "hidden", null, revision));
        Assert.IsNotNull(Snapshot(controller.Handle(new GlobalChatRequest.Clear(Guid.NewGuid()))).ClearedThrough);
        for (var turn = 0; turn < 12; turn++)
        {
            Assert.IsNull(Snapshot(controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), $"{turn} " + new string('x', 2_000), null, revision))).Issue);
            Assert.IsTrue(new FileInfo(Path.Combine(_directory, "history.json")).Length <= limit);
        }
        var shown = Current(controller);
        Assert.IsTrue(shown.Messages.Count is > 2 and < 12);
        StringAssert.StartsWith(shown.Messages[^2].Text, "11 ");
        Assert.AreEqual("All quiet.", shown.Messages[^1].Text);
        // Clear's mark went with the messages it hid.
        Assert.IsNull(shown.ClearedThrough);
        CollectionAssert.AreEqual(shown.Messages.Select(message => message.Id).ToArray(), Current(Controller()).Messages.Select(message => message.Id).ToArray());
    }

    [TestMethod]
    public void AMessageTooLargeToSaveIsRefusedAndTheConversationStays()
    {
        var runner = new FakeRunner();
        var controller = Limited(3_000, runner);
        var revision = Current(controller).ProviderRevision;
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "first", null, revision));
        Assert.AreEqual<GlobalChatResponse>(new GlobalChatResponse.Failure(GlobalChatIssue.Storage),
            controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), new string('x', 4_000), null, revision)));
        Assert.AreEqual(1, runner.Calls.Count);
        CollectionAssert.AreEqual(new[] { "first", "All quiet." }, Current(controller).Messages.Select(message => message.Text).ToArray());
        CollectionAssert.AreEqual(new[] { "first", "All quiet." }, Current(Controller()).Messages.Select(message => message.Text).ToArray());
    }

    [TestMethod]
    [DataRow(false, DisplayName = "saved as the app quits")]
    [DataRow(true, DisplayName = "saved with the next message")]
    public void AReplyThatCouldNotBeSavedStaysUntilItIs(bool sendsAgain)
    {
        var pending = new TaskCompletionSource<GlobalProviderReply>();
        var runner = new FakeRunner { Answer = _ => pending.Task };
        var controller = Controller(runner: runner);
        var revision = Current(controller).ProviderRevision;
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "hello", null, revision));
        // A folder where the file belongs makes every save fail.
        var file = Path.Combine(_directory, "history.json");
        File.Delete(file);
        Directory.CreateDirectory(file);
        pending.SetResult(new GlobalProviderReply("the answer", "33333333-3333-3333-3333-333333333333"));
        var unsaved = Current(controller);
        Assert.AreEqual("the answer", unsaved.Messages[^1].Text);
        Assert.AreEqual(GlobalChatIssue.Storage, unsaved.Issue);
        // Nothing new starts while the disk refuses it, and the reply is still there.
        Assert.AreEqual<GlobalChatResponse>(new GlobalChatResponse.Failure(GlobalChatIssue.Storage),
            controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "lost", null, revision)));
        Assert.AreEqual("the answer", Current(controller).Messages[^1].Text);

        Directory.Delete(file);
        if (sendsAgain)
        {
            runner.Answer = _ => Task.FromResult(new GlobalProviderReply("next", null));
            controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "again", null, revision));
            Assert.AreEqual("33333333-3333-3333-3333-333333333333", runner.Calls[^1].Session);
        }
        else controller.SaveUnsaved();
        Assert.IsNull(Current(controller).Issue);
        var expected = sendsAgain ? new[] { "hello", "the answer", "again", "next" } : ["hello", "the answer"];
        var reopened = Current(Controller());
        CollectionAssert.AreEqual(expected, reopened.Messages.Select(message => message.Text).ToArray());
        Assert.IsNull(reopened.Issue);
    }

    [TestMethod]
    public void TheSameSendTwiceRunsOneTurnAndASecondSendWaits()
    {
        var pending = new TaskCompletionSource<GlobalProviderReply>();
        var runner = new FakeRunner { Answer = _ => pending.Task };
        var controller = Controller(runner: runner);
        var revision = Current(controller).ProviderRevision;
        var id = Guid.NewGuid();
        Assert.IsTrue(Snapshot(controller.Handle(new GlobalChatRequest.Send(id, "hello", null, revision))).Busy);
        Snapshot(controller.Handle(new GlobalChatRequest.Send(id, "hello", null, revision)));
        Assert.AreEqual(1, runner.Calls.Count);
        Assert.AreEqual<GlobalChatResponse>(new GlobalChatResponse.Failure(GlobalChatIssue.Busy), controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "again", null, revision)));
        Assert.AreEqual<GlobalChatResponse>(new GlobalChatResponse.Failure(GlobalChatIssue.Stale), controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "old", null, Guid.NewGuid())));
        pending.SetResult(new GlobalProviderReply("plain text", null));
        var done = Current(controller);
        Assert.IsFalse(done.Busy);
        Assert.AreEqual("plain text", done.Messages[^1].Text);
    }

    [TestMethod]
    public void AnUnsignedOrMissingDefaultProviderFallsBackToTheOther()
    {
        var runner = new FakeRunner
        {
            Answer = provider => provider == GlobalChatProvider.Codex
                ? Task.FromException<GlobalProviderReply>(new GlobalProviderException(GlobalProviderRunError.ExecutableUnavailable))
                : Task.FromResult(new GlobalProviderReply("""{"reply":"From Claude."}""", "22222222-2222-2222-2222-222222222222")),
        };
        var controller = Controller(runner: runner);
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "hi", null, Current(controller).ProviderRevision));
        var after = Current(controller);
        Assert.AreEqual(GlobalChatProvider.Claude, after.Provider);
        Assert.AreEqual(GlobalChatProvider.Claude, after.Messages[^1].Provider);
        Assert.IsNull(after.Issue);
    }

    [TestMethod]
    public void AChosenProviderThatNeedsSignInSaysSo()
    {
        var runner = new FakeRunner { Answer = _ => Task.FromException<GlobalProviderReply>(new GlobalProviderException(GlobalProviderRunError.AuthenticationRequired)) };
        var controller = Controller(runner: runner);
        var switched = Snapshot(controller.Handle(new GlobalChatRequest.SwitchProvider(Guid.NewGuid(), GlobalChatProvider.Claude, "  notes  ", Current(controller).ProviderRevision)));
        Assert.AreEqual(GlobalChatProvider.Claude, switched.Provider);
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "hi", null, switched.ProviderRevision));
        Assert.AreEqual(1, runner.Calls.Count);
        StringAssert.Contains(runner.Calls[0].Prompt, "Owner-reviewed context transfer: notes");
        Assert.AreEqual(GlobalChatIssue.SignInRequired, Current(controller).Issue);
    }

    [TestMethod]
    public void AFollowUpWaitsForConfirmationAndIsDeliveredOnce()
    {
        var workspaces = new FakeWorkspaces();
        var runner = new FakeRunner
        {
            Answer = _ => Task.FromResult(new GlobalProviderReply($$$"""{"reply":"Ready to send.","followUp":{"target":{"workspaceID":"{{{FakeWorkspaces.Workspace}}}","surfaceID":"{{{FakeWorkspaces.Surface}}}"},"text":"run the tests"}}""", null)),
        };
        var controller = Controller(workspaces, runner);
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "tell it to run the tests", null, Current(controller).ProviderRevision));
        var proposed = Current(controller);
        Assert.IsNotNull(proposed.PendingAction);
        Assert.AreEqual("run the tests", proposed.PendingAction.Text);
        Assert.AreEqual(FakeWorkspaces.Surface, proposed.Messages[^1].SurfaceId);
        Assert.AreEqual(0, workspaces.Delivered.Count);

        var actionId = proposed.PendingAction.Id;
        var delivered = Snapshot(controller.Handle(new GlobalChatRequest.Deliver(actionId)));
        Assert.IsNull(delivered.PendingAction);
        Assert.AreEqual(GlobalChatRole.Activity, delivered.Messages[^1].Role);
        Snapshot(controller.Handle(new GlobalChatRequest.Deliver(actionId)));
        Assert.AreEqual(1, workspaces.Delivered.Count);
    }

    [TestMethod]
    public void AFollowUpForAnUnknownTerminalIsNotProposed()
    {
        var runner = new FakeRunner
        {
            Answer = _ => Task.FromResult(new GlobalProviderReply($$$"""{"reply":"Sure.","followUp":{"target":{"workspaceID":"{{{Guid.NewGuid()}}}","surfaceID":"{{{Guid.NewGuid()}}}"},"text":"go"}}""", null)),
        };
        var controller = Controller(runner: runner);
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "go", null, Current(controller).ProviderRevision));
        var after = Current(controller);
        Assert.IsNull(after.PendingAction);
        Assert.AreEqual(GlobalChatIssue.Stale, after.Issue);
    }

    [TestMethod]
    public void AgentEventsAreNumberedAndMarkedSeen()
    {
        var workspaces = new FakeWorkspaces();
        workspaces.Journal.Add(new GlobalChatEvent(900, GlobalChatEventKind.Completed, DateTimeOffset.UtcNow, FakeWorkspaces.Workspace, FakeWorkspaces.Surface, "api", "claude", null));
        workspaces.Journal.Add(new GlobalChatEvent(901, GlobalChatEventKind.Working, DateTimeOffset.UtcNow, FakeWorkspaces.Workspace, FakeWorkspaces.Surface, "api", "claude", null));
        var controller = Controller(workspaces);
        var snapshot = Current(controller);
        CollectionAssert.AreEqual(new long[] { 1, 2 }, snapshot.Events.Select(item => item.Id).ToArray());
        Assert.AreEqual(2, Current(controller).Events.Count);
        Assert.AreEqual(0L, snapshot.SeenThrough);
        Assert.AreEqual(2L, Snapshot(controller.Handle(new GlobalChatRequest.MarkSeen(2))).SeenThrough);
        Assert.AreEqual<GlobalChatResponse>(new GlobalChatResponse.Failure(GlobalChatIssue.Invalid), controller.Handle(new GlobalChatRequest.MarkSeen(3)));
    }

    [TestMethod]
    public void TerminalPreviewsAndApprovalsGoToTheWorkspaces()
    {
        var workspaces = new FakeWorkspaces();
        var controller = Controller(workspaces);
        var preview = controller.Handle(new GlobalChatRequest.Terminal(FakeWorkspaces.Workspace, FakeWorkspaces.Surface));
        Assert.AreEqual("$ ready", (preview as GlobalChatResponse.Terminal)?.Value.Text);
        Assert.AreEqual<GlobalChatResponse>(new GlobalChatResponse.Failure(GlobalChatIssue.Unavailable), controller.Handle(new GlobalChatRequest.Terminal(Guid.NewGuid(), Guid.NewGuid())));
        var prompt = Guid.NewGuid();
        Snapshot(controller.Handle(new GlobalChatRequest.Answer(prompt, false)));
        Assert.AreEqual((prompt, false), workspaces.Answers.Single());
    }

    [TestMethod]
    public void ImportsReadTranscriptsAndText()
    {
        var now = DateTimeOffset.UtcNow;
        var jsonl = string.Join('\n',
            """{"type":"user","timestamp":"2026-01-02T03:04:05Z","message":{"role":"user","content":"Fix the build"}}""",
            """{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Done."},{"type":"tool_use","text":"skip"}]}}""",
            """{"type":"system","message":{"role":"system","content":"ignored"}}""",
            "not json");
        var messages = GlobalChatController.ImportMessages(jsonl, "jsonl", now);
        Assert.AreEqual(2, messages.Count);
        Assert.AreEqual(GlobalChatRole.User, messages[0].Role);
        Assert.AreEqual(new DateTimeOffset(2026, 1, 2, 3, 4, 5, TimeSpan.Zero), messages[0].Date);
        Assert.AreEqual("Done.", messages[1].Text);
        var text = GlobalChatController.ImportMessages(new string('x', 25_000), "txt", now);
        Assert.AreEqual(3, text.Count);
        Assert.IsTrue(text.All(item => item.Role == GlobalChatRole.Activity));
    }

    [TestMethod]
    public void AnImportedFileGoesAheadOfTheConversationOnce()
    {
        Directory.CreateDirectory(_directory);
        var file = Path.Combine(_directory, "export.txt");
        File.WriteAllText(file, "Earlier notes");
        var controller = Controller();
        Assert.IsTrue(controller.CanImport);
        controller.ImportFile(file);
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (controller.Busy && DateTime.UtcNow < deadline) Thread.Sleep(20);
        Assert.AreEqual("Earlier notes", Current(controller).Messages.Single().Text);
        Assert.IsFalse(controller.CanImport);
    }

    [TestMethod]
    public void TheSnapshotKeepsTheNewestHundredMessages()
    {
        var messages = Enumerable.Range(0, 150).Select(index => new GlobalChatMessage(Guid.NewGuid(), GlobalChatRole.User, $"m{index}", DateTimeOffset.UtcNow)).ToList();
        var visible = GlobalChatController.VisibleMessages(messages);
        Assert.AreEqual(100, visible.Count);
        Assert.AreEqual("m149", visible[^1].Text);
        var large = Enumerable.Range(0, 10).Select(_ => new GlobalChatMessage(Guid.NewGuid(), GlobalChatRole.User, new string('y', 10_000), DateTimeOffset.UtcNow)).ToList();
        Assert.AreEqual(5, GlobalChatController.VisibleMessages(large).Count);
    }

    [TestMethod]
    public async Task QuittingEndsARunningProviderAndRefusesNewOnes()
    {
        Directory.CreateDirectory(_directory);
        var started = Path.Combine(_directory, "started");
        File.WriteAllText(Path.Combine(_directory, "claude.cmd"), "@echo off\r\necho 1> \"%~dp0started\"\r\n\"%SystemRoot%\\System32\\ping.exe\" -n 60 127.0.0.1 >nul\r\n");
        var path = Environment.GetEnvironmentVariable("PATH");
        GlobalChatProviderRunner.ResetQuitForTesting();
        try
        {
            Environment.SetEnvironmentVariable("PATH", _directory + ";" + path);
            var runner = new GlobalChatProviderRunner();
            var turn = runner.RunAsync(GlobalChatProvider.Claude, "hi", null, Path.GetTempPath(), CancellationToken.None);
            for (var tries = 0; !File.Exists(started) && !turn.IsCompleted && tries < 200; tries++) await Task.Delay(50);
            Assert.IsTrue(File.Exists(started), "the provider did not start");

            GlobalChatProviderRunner.EndProvidersForQuit();
            var ended = await Assert.ThrowsExactlyAsync<GlobalProviderException>(() => turn.WaitAsync(TimeSpan.FromSeconds(20)));
            Assert.AreEqual(GlobalProviderRunError.Failed, ended.Error);

            // A chat first opened after the quit began never heard it, and is refused too.
            File.Delete(started);
            var refused = await Assert.ThrowsExactlyAsync<GlobalProviderException>(
                () => new GlobalChatProviderRunner().RunAsync(GlobalChatProvider.Claude, "hi", null, Path.GetTempPath(), CancellationToken.None));
            Assert.AreEqual(GlobalProviderRunError.Failed, refused.Error);
            Assert.IsFalse(File.Exists(started));
        }
        finally
        {
            Environment.SetEnvironmentVariable("PATH", path);
            GlobalChatProviderRunner.ResetQuitForTesting();
        }
    }

    [TestMethod]
    public void CodexRunsUnderTheChatsPolicy()
    {
        Assert.AreEqual("mcp_servers={\"a-b\"={enabled=false},\"z\"={enabled=false}}", GlobalChatProviderRunner.DisabledMcpTable(["z", "a-b"]));
        Assert.IsNull(GlobalChatProviderRunner.DisabledMcpTable(["bad name"]));
        var features = new JsonObject();
        foreach (var feature in GlobalChatProviderRunner.DisabledCodexFeatures) features[feature] = false;
        var config = new JsonObject { ["model_provider"] = "openai", ["approval_policy"] = "never", ["sandbox_mode"] = "read-only", ["web_search"] = "disabled", ["features"] = features };
        Assert.IsTrue(GlobalChatProviderRunner.PolicyHolds(config));
        features["shell_tool"] = true;
        Assert.IsFalse(GlobalChatProviderRunner.PolicyHolds(config));
        Assert.AreEqual("hi", GlobalChatProviderRunner.CodexAnswer(new JsonObject { ["type"] = "agentMessage", ["text"] = "hi" }));
        Assert.IsNull(GlobalChatProviderRunner.CodexAnswer(new JsonObject { ["type"] = "agentMessage", ["phase"] = "commentary", ["text"] = "hm" }));
    }

    [TestMethod]
    public void ClaudeAnswersAreCheckedAgainstTheSession()
    {
        var session = Guid.NewGuid();
        Assert.AreEqual("ok", GlobalChatProviderRunner.ClaudeResult($$"""{"type":"result","is_error":false,"session_id":"{{session}}","result":"ok"}""", session));
        Assert.IsNull(GlobalChatProviderRunner.ClaudeResult($$"""{"type":"result","is_error":false,"session_id":"{{Guid.NewGuid()}}","result":"ok"}""", session));
        Assert.IsNull(GlobalChatProviderRunner.ClaudeResult($$"""{"type":"result","is_error":true,"session_id":"{{session}}","result":"no"}""", session));
        Assert.IsTrue(GlobalChatProviderRunner.SignedIn("""{"loggedIn":false}""", out var loggedIn));
        Assert.IsFalse(loggedIn);
        Assert.IsFalse(GlobalChatProviderRunner.SignedIn("Not signed in", out _));
    }

    [TestMethod]
    public void WindowsIdsMapToStableUuids()
    {
        var guid = Guid.NewGuid();
        Assert.AreEqual(guid, GlobalIds.For($"workspace-{guid:N}"));
        Assert.AreEqual(GlobalIds.For("custom"), GlobalIds.For("custom"));
        Assert.AreNotEqual(GlobalIds.For("custom"), GlobalIds.For("other"));
    }

    [TestMethod]
    public void TextIsCutOnCharacterBoundaries()
    {
        Assert.AreEqual("ab", Utf8Text.Bounded("abé", 3));
        Assert.AreEqual("abé", Utf8Text.Bounded("abé", 4));
        Assert.AreEqual("é!", Utf8Text.Suffix("abé!", 3));
        Assert.AreEqual("!", Utf8Text.Suffix("😀!", 4));
    }

    [TestMethod]
    public void AgentProcessesAreKnownByTheirImage()
    {
        Assert.IsTrue(MainWindow.GlobalAccess.IsAgentImage("claude.exe", GlobalChatProvider.Claude));
        Assert.IsTrue(MainWindow.GlobalAccess.IsAgentImage("codex-x86_64-pc-windows-msvc.exe", GlobalChatProvider.Codex));
        Assert.IsFalse(MainWindow.GlobalAccess.IsAgentImage("pwsh.exe", GlobalChatProvider.Claude));
    }

    [TestMethod]
    public void StopEndsTheRunningTurnWithoutAReply()
    {
        var pending = new TaskCompletionSource<GlobalProviderReply>();
        var runner = new FakeRunner { Answer = _ => pending.Task };
        var controller = Controller(runner: runner);
        var revision = Current(controller).ProviderRevision;
        var id = Guid.NewGuid();
        Assert.AreEqual(id, Snapshot(controller.Handle(new GlobalChatRequest.Send(id, "hello", null, revision))).RunningTurn);
        // Stopping another turn does nothing.
        Assert.AreEqual(id, Snapshot(controller.Handle(new GlobalChatRequest.Stop(Guid.NewGuid()))).RunningTurn);
        Assert.IsFalse(runner.LastToken.IsCancellationRequested);

        var stopping = Snapshot(controller.Handle(new GlobalChatRequest.Stop(id)));
        Assert.IsTrue(runner.LastToken.IsCancellationRequested);
        // Busy until the provider has exited, with nothing left to stop.
        Assert.IsTrue(stopping.Busy);
        Assert.IsNull(stopping.RunningTurn);
        Assert.IsNull(Snapshot(controller.Handle(new GlobalChatRequest.Stop(id))).RunningTurn);
        // A reply that still arrives is dropped.
        pending.SetResult(new GlobalProviderReply("too late", null));
        var done = Current(controller);
        Assert.IsFalse(done.Busy);
        Assert.IsNull(done.Issue);
        Assert.AreEqual(GlobalChatRole.User, done.Messages[^1].Role);

        // A provider that ends because it was stopped also leaves no reply, and the next turn runs.
        var cancelled = new TaskCompletionSource<GlobalProviderReply>();
        runner.Answer = _ => cancelled.Task;
        var second = Guid.NewGuid();
        controller.Handle(new GlobalChatRequest.Send(second, "again", null, revision));
        controller.Handle(new GlobalChatRequest.Stop(second));
        cancelled.SetCanceled(runner.LastToken);
        Assert.IsFalse(Current(controller).Busy);
        Assert.IsNull(Current(controller).Issue);
        runner.Answer = _ => Task.FromResult(new GlobalProviderReply("plain text", null));
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "third", null, revision));
        Assert.AreEqual("plain text", Current(controller).Messages[^1].Text);
    }

    [TestMethod]
    public void ClearHidesTheConversationButKeepsItAndTheSession()
    {
        var runner = new FakeRunner();
        var controller = Controller(runner: runner);
        var revision = Current(controller).ProviderRevision;
        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "first", null, revision));
        var before = Current(controller);
        Assert.AreEqual(2, before.Messages.Count);
        Assert.IsNull(before.ClearedThrough);

        var clear = Guid.NewGuid();
        var cleared = Snapshot(controller.Handle(new GlobalChatRequest.Clear(clear)));
        Assert.AreEqual(0, cleared.Messages.Count);
        Assert.IsFalse(cleared.HasEarlier);
        Assert.AreEqual(before.Messages[^1].Id, cleared.ClearedThrough);
        // Nothing before the mark comes back as an earlier page.
        Assert.AreEqual(0, ((GlobalChatResponse.Messages)controller.Handle(new GlobalChatRequest.History(before.Messages[^1].Id))).Value.Count);

        controller.Handle(new GlobalChatRequest.Send(Guid.NewGuid(), "second", null, revision));
        var after = Current(controller);
        CollectionAssert.AreEqual(new[] { "second", "All quiet." }, after.Messages.Select(message => message.Text).ToArray());
        Assert.AreEqual(0, ((GlobalChatResponse.Messages)controller.Handle(new GlobalChatRequest.History(after.Messages[0].Id))).Value.Count);
        // Ultra keeps its context: the provider session goes on.
        Assert.AreEqual("11111111-1111-1111-1111-111111111111", runner.Calls[^1].Session);
        // The same Clear again changes nothing; the mark survives a restart.
        Assert.AreEqual(2, Snapshot(controller.Handle(new GlobalChatRequest.Clear(clear))).Messages.Count);
        Assert.AreEqual(before.Messages[^1].Id, Current(Controller(runner: runner)).ClearedThrough);
        Assert.AreEqual(2, Current(Controller(runner: runner)).Messages.Count);
    }

    [TestMethod]
    public void WhatNeedsYouListsWaitingTerminalsThenReadyPullRequests()
    {
        var prompt = new GlobalChatPrompt(Guid.NewGuid(), GlobalChatPromptKind.Permission, "Run tests?");
        GlobalChatSurface Surface(string title, GlobalChatActivity? activity, GlobalChatPrompt? shown = null) => new(Guid.NewGuid(), title, GlobalChatProvider.Claude, activity, shown);
        var waiting = new GlobalChatWorkspace(Guid.NewGuid(), "api", [Surface("claude", GlobalChatActivity.Idle, prompt), Surface("codex", GlobalChatActivity.Idle)], new GlobalChatPullRequest(3, "PR", null));
        var blocked = new GlobalChatWorkspace(Guid.NewGuid(), "web", [Surface("claude", GlobalChatActivity.Blocked)]);
        var ready = new GlobalChatWorkspace(Guid.NewGuid(), "docs", [Surface("claude", GlobalChatActivity.Idle)], new GlobalChatPullRequest(12, "PR", null));
        var working = new GlobalChatWorkspace(Guid.NewGuid(), "site", [Surface("claude", GlobalChatActivity.Working)], new GlobalChatPullRequest(7, "PR", null));
        var quiet = new GlobalChatWorkspace(Guid.NewGuid(), "notes", [Surface("claude", null)]);

        var groups = GlobalChatNeedsYou.Groups([waiting, blocked, ready, working, quiet]);
        CollectionAssert.AreEqual(new[] { GlobalChatNeedsYou.Kind.Waiting, GlobalChatNeedsYou.Kind.Ready }, groups.Select(group => group.Kind).ToArray());
        var first = groups[0].Items[0];
        // A workspace with several terminals names the one waiting, and the item carries the prompt to answer.
        Assert.AreEqual(("api", (string?)"claude", (Guid?)prompt.Id), (first.Title, first.Detail, first.PromptId));
        Assert.AreEqual(("web", (string?)null), (groups[0].Items[1].Title, groups[0].Items[1].Detail));
        // A waiting or working workspace is not ready for review, whatever its pull request says.
        var item = groups[1].Items.Single();
        Assert.AreEqual(("docs", (string?)"PR #12", (Guid?)ready.Surfaces[0].Id), (item.Title, item.Detail, item.SurfaceId));
        Assert.AreEqual(0, GlobalChatNeedsYou.Groups([working, quiet]).Count);
    }

    [TestMethod]
    public void APhoneReplyIsShortPlainTextAndAPickIsOneDigit()
    {
        Assert.IsTrue(MainWindow.GlobalAccess.AcceptsReply("yes, go ahead\nand add a test"));
        Assert.IsFalse(MainWindow.GlobalAccess.AcceptsReply(""));
        Assert.IsFalse(MainWindow.GlobalAccess.AcceptsReply("rm -rf /\u001b[A"));
        Assert.IsFalse(MainWindow.GlobalAccess.AcceptsReply(new string('x', 1025)));
        CollectionAssert.AreEquivalent(new[] { "enter", "escape", "ctrl-c" }, MainWindow.GlobalAccess.InputKeys.ToArray());
        // A workspace view that cannot pick or type answers Stale, and a digit outside 1 to 9 never reaches it.
        var controller = Controller();
        Assert.AreEqual(new GlobalChatResponse.Failure(GlobalChatIssue.Stale), controller.Handle(new GlobalChatRequest.Pick(Guid.NewGuid(), 0)));
        Assert.AreEqual(new GlobalChatResponse.Failure(GlobalChatIssue.Stale),
            controller.Handle(new GlobalChatRequest.Input(FakeWorkspaces.Workspace, FakeWorkspaces.Surface, "y", null, null)));
    }
}
