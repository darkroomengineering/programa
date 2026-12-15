using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>Ultra's pending cards and scheduled usage-limit resumes across a restart: what is kept and how (atomic, owner
/// only, bounded, scrubbed), what a restart does with each (arm, prune, supersede), and that a private workspace is never
/// kept.</summary>
[TestClass]
public sealed class DurableAttentionStoreTests
{
    private const string Head = "0123456789abcdef0123456789abcdef01234567", Repo = "darkroomengineering/programa";
    private static readonly DateTimeOffset Base = new(2026, 12, 1, 9, 0, 0, TimeSpan.Zero);
    private string _directory = "";

    [TestInitialize]
    public void Setup() => _directory = Path.Combine(Path.GetTempPath(), "programa-durable-" + Guid.NewGuid().ToString("N"));

    [TestCleanup]
    public void Cleanup()
    {
        try { Directory.Delete(_directory, true); }
        catch (DirectoryNotFoundException) { }
    }

    private string FilePath => Path.Combine(_directory, "ultron-pending-state.json");

    private static GlobalChatWorkspace Workspace(Guid id, string title, params Guid[] surfaces) =>
        new(id, title, [.. surfaces.Select((surface, index) => new GlobalChatSurface(surface, $"Agent {index + 1}", GlobalChatProvider.Claude, GlobalChatActivity.Idle, null))]);

    private static GlobalAskTarget Terminal(string? session) => new("payments", "Claude", GlobalChatProvider.Claude, session, 42);

    private static bool IsOwnerOnly(string path)
    {
        if (!OperatingSystem.IsWindows()) return (File.GetUnixFileMode(path) & ~(UnixFileMode.UserRead | UnixFileMode.UserWrite)) == 0;
        var security = new FileInfo(path).GetAccessControl();
        using var user = System.Security.Principal.WindowsIdentity.GetCurrent();
        var rules = security.GetAccessRules(true, true, typeof(System.Security.Principal.SecurityIdentifier)).Cast<System.Security.AccessControl.FileSystemAccessRule>().ToList();
        return security.AreAccessRulesProtected && rules.Count == 1 && rules[0].AccessControlType == System.Security.AccessControl.AccessControlType.Allow
            && rules[0].IdentityReference.Equals(user.User);
    }

    /// <summary>A pull request open with every check passed, in a workspace Ultra can see.</summary>
    private sealed class ShipAccess(Guid workspace, Guid surface) : IGlobalShipAccess
    {
        internal bool Shown = true;
        private GlobalShipBinding Binding => new(88, "PR", Head, true, Repo, @"C:\code\programa", "claude-code:s1");

        public IReadOnlyList<GlobalShipCandidate> Candidates() => Shown ? [new GlobalShipCandidate(workspace, "payments", surface, Binding, null)] : [];
        public bool Visible(Guid workspaceId) => Shown && workspaceId == workspace;
        GlobalShipBinding? IGlobalShipAccess.Binding(Guid workspaceId, Guid surfaceId) => Shown ? Binding : null;
        public GlobalShipPullRequest? PullRequest(Guid workspaceId, string repoSlug, int number) => Shown ? new GlobalShipPullRequest("open", Head, "pass") : null;
        public bool Refresh(Guid workspaceId, Guid surfaceId) => false;
        public GlobalShipVerdict Verdict(int number, string repoSlug, string directory, string headSha) => GlobalShipVerdict.Ready;
    }

    private sealed class UsageAccess : IGlobalUsageAccess
    {
        internal GlobalUsagePlace? At = new("api", "claude", false);
        internal GlobalUsageAgent? Running = new(GlobalChatProvider.Codex, "codex:s1", 42);
        internal string? Text = "■ You’ve hit your usage limit. Try again in 2 hours.";
        internal readonly List<string> Typed = [];

        public GlobalUsagePlace? Place(Guid workspaceId, Guid surfaceId) => At;
        public GlobalUsageAgent? Agent(Guid workspaceId, Guid surfaceId) => Running;
        public string? Screen(Guid workspaceId, Guid surfaceId) => Text;
        public GlobalChatAction? Prepare(Guid workspaceId, Guid surfaceId, string text) => new(Guid.NewGuid(), workspaceId, surfaceId, "api", "claude", text);
        public bool Deliver(GlobalChatAction action)
        {
            Typed.Add(action.Text);
            return true;
        }
    }

    private sealed class Scheduler : IGlobalChatScheduler
    {
        internal readonly List<(TimeSpan Delay, Action Action, Cancel Handle)> Pending = [];

        internal sealed class Cancel : IDisposable
        {
            internal bool Cancelled;
            public void Dispose() => Cancelled = true;
        }

        public IDisposable After(TimeSpan delay, Action action)
        {
            var handle = new Cancel();
            Pending.Add((delay, action, handle));
            return handle;
        }

        internal void RunAll()
        {
            while (Pending.Count > 0)
            {
                var (_, action, handle) = Pending[0];
                Pending.RemoveAt(0);
                if (!handle.Cancelled) action();
            }
        }
    }

    private static GlobalChatUsageLimits Limits(GlobalChatPendingStateStore store, UsageAccess access, Scheduler scheduler, Func<DateTimeOffset> now, Func<Guid, bool>? isPrivate = null) =>
        new(access, scheduler, now, TimeZoneInfo.Utc, store, isPrivate ?? (_ => false));

    /// <summary>A Codex turn ends with its limit notice on screen, and the owner chooses Resume.</summary>
    private static GlobalChatAction OfferAndResume(GlobalChatUsageLimits limits, Scheduler scheduler, Guid workspace, Guid surface)
    {
        limits.NoteHook(workspace, surface, "turn.completed", null, "idle", "working");
        scheduler.RunAll();
        var offer = limits.Actions.Single();
        Assert.AreEqual(true, limits.Resume(offer.Id));
        return limits.Actions.Single();
    }

    [TestMethod]
    public void CardsAndResumesRoundTripThroughAnAtomicOwnerOnlyFile()
    {
        var workspace = Guid.NewGuid();
        var surface = Guid.NewGuid();
        var now = Base;
        var store = new GlobalChatPendingStateStore(FilePath);
        var asks = new GlobalChatAsks((w, s) => w == workspace && s == surface ? Terminal("claude-code:ask1") : null, () => now, store);
        var ships = new GlobalChatShips(new ShipAccess(workspace, surface), action => action(), () => now, store: store);
        var access = new UsageAccess();
        var scheduler = new Scheduler();
        var limits = Limits(store, access, scheduler, () => now);

        var (opened, askId) = asks.Open("Which target should I deploy to?", ["Staging", "Production"], workspace, surface, Terminal("claude-code:ask1"));
        Assert.AreEqual(GlobalChatAsks.Opened.Opened, opened);
        ships.Reconcile();
        var shipId = ships.Cards.Single().Id;
        // Follow-up and task cards share the file with the asks and Ship cards, each owner saving its own.
        var followUp = new GlobalChatAction(Guid.NewGuid(), workspace, surface, "payments", "Claude", "Run the integration suite");
        var task = new GlobalChatTaskProposal(Guid.NewGuid(), new GlobalChatTaskSource.GrantedCheckout(Guid.NewGuid(), @"C:\code\programa"), "programa", "Audit durable store", "Verify restart recovery behavior");
        store.SaveCards(
        [
            new GlobalChatPersistedCard(new GlobalChatCard(followUp.Id, Base.AddSeconds(-5), GlobalChatCardState.Pending, FollowUp: followUp)),
            new GlobalChatPersistedCard(new GlobalChatCard(task.Id, Base.AddSeconds(-4), new(GlobalChatCardStatus.Answered, "start"), Task: task)),
        ], card => card.FollowUp is not null || card.Task is not null);
        var resume = OfferAndResume(limits, scheduler, workspace, surface);
        limits.CancelAllTimers();

        // One file, written whole, readable only by this user, with no staged file left behind.
        Assert.IsTrue(IsOwnerOnly(FilePath));
        CollectionAssert.AreEqual(new[] { "ultron-pending-state.json" }, Directory.GetFiles(_directory).Select(Path.GetFileName).ToArray());

        // A restart: fresh objects over the same file.
        var restartedStore = new GlobalChatPendingStateStore(FilePath);
        var restartedAsks = new GlobalChatAsks((w, s) => w == workspace && s == surface ? Terminal("claude-code:ask1") : null, () => now.AddSeconds(10), restartedStore);
        var restartedShips = new GlobalChatShips(new ShipAccess(workspace, surface), action => action(), () => now.AddSeconds(10), store: restartedStore);
        var restartedLimits = Limits(restartedStore, new UsageAccess(), new Scheduler(), () => now.AddSeconds(10));

        var ask = restartedAsks.Cards.Single();
        Assert.AreEqual(askId, ask.Id);
        Assert.IsTrue(ask.State.IsPending);
        CollectionAssert.AreEqual(new[] { "Staging", "Production" }, ask.Ask!.Options.ToArray());
        var persisted = restartedStore.LoadCards();
        Assert.AreEqual("claude-code:ask1", persisted.Single(entry => entry.Card.Id == askId).Session);
        var ship = restartedShips.Cards.Single();
        Assert.AreEqual(shipId, ship.Id);
        Assert.AreEqual(Repo, persisted.Single(entry => entry.Card.Id == shipId).RepoSlug);
        Assert.AreEqual("claude-code:s1", persisted.Single(entry => entry.Card.Id == shipId).Session);
        Assert.AreEqual(Head, ship.Ship!.HeadSha);
        Assert.AreEqual(followUp, persisted.Single(entry => entry.Card.Id == followUp.Id).Card.FollowUp);
        var restoredTask = persisted.Single(entry => entry.Card.Id == task.Id).Card;
        Assert.AreEqual(task, restoredTask.Task);
        Assert.AreEqual(new GlobalChatCardState(GlobalChatCardStatus.Answered, "start"), restoredTask.State);

        var restored = restartedLimits.Actions.Single();
        Assert.AreEqual(resume.Id, restored.Id);
        Assert.AreEqual(workspace, restored.WorkspaceId);
        Assert.AreEqual(surface, restored.SurfaceId);
        Assert.AreEqual(GlobalChatProvider.Codex, restored.UsageLimit!.Provider);
        Assert.AreEqual(resume.UsageLimit!.Notice, restored.UsageLimit.Notice);
        Assert.AreEqual(Base.AddHours(2).AddMinutes(1), restored.UsageLimit.ResumeAt);
        Assert.AreEqual(resume.UsageLimit.ResumeAt, restored.UsageLimit.ResumeAt);

        // Dismissing removes the resume from the file too.
        restartedLimits.Dismiss(resume.Id);
        Assert.AreEqual(0, new GlobalChatPendingStateStore(FilePath).LoadUsageLimits().Count);
    }

    [TestMethod]
    public void CardsWhoseTerminalOrPullRequestIsGoneAfterARestartAreSuperseded()
    {
        var live = Guid.NewGuid();
        var liveSurface = Guid.NewGuid();
        var vanishedSurface = Guid.NewGuid();
        var closedWorkspace = Guid.NewGuid();
        var closedSurface = Guid.NewGuid();
        var now = Base;
        var known = new Dictionary<(Guid, Guid), GlobalAskTarget>
        {
            [(live, liveSurface)] = Terminal("claude-code:s1"),
            [(live, vanishedSurface)] = Terminal("claude-code:s2"),
            [(closedWorkspace, closedSurface)] = Terminal("claude-code:s3"),
        };
        Guid openedBefore, vanishedWorkspaceAsk, vanishedSurfaceAsk, settledBefore;
        {
            var store = new GlobalChatPendingStateStore(FilePath);
            var asks = new GlobalChatAsks((w, s) => known.GetValueOrDefault((w, s)), () => now, store);
            string[] options = ["Yes", "No"];
            openedBefore = asks.Open("Keep going?", options, live, liveSurface, known[(live, liveSurface)]).Id!.Value;
            vanishedSurfaceAsk = asks.Open("Proceed with migration?", options, live, vanishedSurface, known[(live, vanishedSurface)]).Id!.Value;
            vanishedWorkspaceAsk = asks.Open("Finish the tests?", options, closedWorkspace, closedSurface, known[(closedWorkspace, closedSurface)]).Id!.Value;
            settledBefore = asks.Open("Already handled?", options, live, Guid.NewGuid(), Terminal("claude-code:s4")).Id!.Value;
            Assert.IsTrue(asks.Dismiss(settledBefore));
        }
        var shipSurface = Guid.NewGuid();
        var shipAccess = new ShipAccess(closedWorkspace, shipSurface);
        var firstShips = new GlobalChatShips(shipAccess, action => action(), () => now, store: new GlobalChatPendingStateStore(FilePath));
        firstShips.Reconcile();
        var shipId = firstShips.Cards.Single().Id;

        // Restart with only `live` and `liveSurface` still open: the closed workspace shows no pull request any more.
        known.Remove((live, vanishedSurface));
        known.Remove((closedWorkspace, closedSurface));
        var restartedStore = new GlobalChatPendingStateStore(FilePath);
        var restartedAsks = new GlobalChatAsks((w, s) => known.GetValueOrDefault((w, s)), () => now.AddMinutes(1), restartedStore);
        restartedAsks.SupersedeOrphans();
        shipAccess.Shown = false;
        var restartedShips = new GlobalChatShips(shipAccess, action => action(), () => now.AddMinutes(1), store: restartedStore);
        Assert.IsTrue(restartedShips.Card(shipId)!.State.IsPending, "restored as it was saved");
        restartedShips.Reconcile();

        Assert.AreEqual(GlobalChatCardStatus.Pending, restartedAsks.Card(openedBefore)!.State.Status);
        Assert.AreEqual(GlobalChatCardStatus.Superseded, restartedAsks.Card(vanishedSurfaceAsk)!.State.Status);
        Assert.AreEqual(GlobalChatCardStatus.Superseded, restartedAsks.Card(vanishedWorkspaceAsk)!.State.Status);
        Assert.AreEqual(GlobalChatCardStatus.Dismissed, restartedAsks.Card(settledBefore)!.State.Status);
        Assert.AreEqual(GlobalChatCardStatus.Superseded, restartedShips.Card(shipId)!.State.Status);

        // The new states are on disk for the run after.
        var onDisk = new GlobalChatPendingStateStore(FilePath).LoadCards().ToDictionary(entry => entry.Card.Id, entry => entry.Card.State.Status);
        Assert.AreEqual(GlobalChatCardStatus.Pending, onDisk[openedBefore]);
        Assert.AreEqual(GlobalChatCardStatus.Superseded, onDisk[vanishedSurfaceAsk]);
        Assert.AreEqual(GlobalChatCardStatus.Superseded, onDisk[vanishedWorkspaceAsk]);
        Assert.AreEqual(GlobalChatCardStatus.Superseded, onDisk[shipId]);
        Assert.AreEqual(GlobalChatCardStatus.Dismissed, onDisk[settledBefore]);
    }

    [TestMethod]
    public void ResumesStillAheadAreArmedAgainAndExpiredOrOrphanedOnesPruned()
    {
        var restart = Base.AddHours(2);
        var live = Guid.NewGuid();
        var futureSurface = Guid.NewGuid();
        var expiredSurface = Guid.NewGuid();
        var goneWorkspace = Guid.NewGuid();
        var goneSurface = Guid.NewGuid();
        var (futureId, expiredId, missingId) = (Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid());
        var future = restart.AddMinutes(10);
        var expired = restart.AddMinutes(-2);

        GlobalChatPersistedUsageLimitResume Resume(Guid id, Guid workspace, Guid surface, DateTimeOffset resumeAt, GlobalChatProvider provider)
        {
            const string Notice = "Usage limit reached. Resets at 4:00 PM.";
            return new(workspace, surface, new GlobalChatAction(id, workspace, surface, "api", "Claude", "continue",
                new GlobalChatUsageLimit(resumeAt.AddMinutes(-1), provider, Notice, resumeAt)), resumeAt, provider, Notice, "claude-code:s1");
        }

        new GlobalChatPendingStateStore(FilePath).SaveUsageLimits(
        [
            Resume(futureId, live, futureSurface, future, GlobalChatProvider.Claude),
            Resume(expiredId, live, expiredSurface, expired, GlobalChatProvider.Codex),
            Resume(missingId, goneWorkspace, goneSurface, future, GlobalChatProvider.Codex),
        ]);

        var scheduler = new Scheduler();
        var limits = Limits(new GlobalChatPendingStateStore(FilePath), new UsageAccess(), scheduler, () => restart);

        // Loaded, but nothing is armed until the open workspaces are known.
        Assert.AreEqual(3, limits.Actions.Count);
        Assert.IsFalse(limits.HasActiveTimer(futureId));
        Assert.AreEqual(0, scheduler.Pending.Count);

        var outcome = limits.Reconcile([Workspace(live, "api", futureSurface, expiredSurface)], restart);

        CollectionAssert.AreEqual(new[] { futureId }, outcome.RescheduledIds);
        CollectionAssert.AreEqual(new[] { expiredId }, outcome.ExpiredIds);
        CollectionAssert.AreEqual(new[] { missingId }, outcome.MissingTargetIds);
        CollectionAssert.AreEqual(new[] { futureId }, limits.Actions.Select(action => action.Id).ToArray());
        Assert.IsTrue(limits.HasActiveTimer(futureId));
        Assert.AreEqual(1, scheduler.Pending.Count);
        Assert.IsFalse(limits.HasActiveTimer(expiredId));
        Assert.IsFalse(limits.HasActiveTimer(missingId));
        CollectionAssert.AreEqual(new[] { futureId }, new GlobalChatPendingStateStore(FilePath).LoadUsageLimits().Select(resume => resume.Action.Id).ToArray());
        limits.CancelAllTimers();
    }

    [TestMethod]
    public void ARestoredResumeTypesContinueOnlyToTheSameAgentSession()
    {
        var workspace = Guid.NewGuid();
        var surface = Guid.NewGuid();
        var now = Base;
        var firstScheduler = new Scheduler();
        var first = Limits(new GlobalChatPendingStateStore(FilePath), new UsageAccess(), firstScheduler, () => now);
        OfferAndResume(first, firstScheduler, workspace, surface);
        first.CancelAllTimers();
        var saved = File.ReadAllBytes(FilePath);

        string Restart(GlobalUsageAgent? agent, bool typed)
        {
            File.WriteAllBytes(FilePath, saved);
            var access = new UsageAccess { Running = agent };
            var scheduler = new Scheduler();
            var said = new List<string>();
            var limits = Limits(new GlobalChatPendingStateStore(FilePath), access, scheduler, () => now);
            limits.Outcome += (text, _, _) => said.Add(text);
            Assert.AreEqual(1, limits.Reconcile([Workspace(workspace, "api", surface)], now).RescheduledIds.Count);
            now = Base.AddHours(3);
            scheduler.RunAll();
            now = Base;
            Assert.AreEqual(typed ? 1 : 0, access.Typed.Count);
            return said.Single();
        }

        Assert.AreEqual("I didn’t resume claude in api: a different agent is running there now.", Restart(new GlobalUsageAgent(GlobalChatProvider.Codex, "codex:s2", 43), false));
        Assert.AreEqual("I didn’t resume claude in api: a different agent is running there now.", Restart(new GlobalUsageAgent(GlobalChatProvider.Claude, "codex:s1", 43), false));
        Assert.AreEqual("I didn’t resume claude in api: a different agent is running there now.", Restart(null, false));
        Assert.AreEqual("Its usage limit reset, so I told claude in api to continue.", Restart(new GlobalUsageAgent(GlobalChatProvider.Codex, "codex:s1", 99), true));
    }

    [TestMethod]
    public void PrivateWorkspacesAreNeverKeptAndAreForgottenTheMomentTheyTurnPrivate()
    {
        var privateWorkspace = Guid.NewGuid();
        var privateSurface = Guid.NewGuid();
        var publicWorkspace = Guid.NewGuid();
        var publicSurface = Guid.NewGuid();
        var privateIds = new HashSet<Guid> { privateWorkspace };
        var now = Base;
        var store = new GlobalChatPendingStateStore(FilePath);
        var asks = new GlobalChatAsks((w, s) => Terminal("claude-code:s1"), () => now, store, privateIds.Contains);
        var access = new UsageAccess();
        var scheduler = new Scheduler();
        var limits = Limits(store, access, scheduler, () => now, privateIds.Contains);
        string[] options = ["Ship it", "Hold"];

        asks.Open("Top secret plan?", options, privateWorkspace, privateSurface, new GlobalAskTarget("secret-project", "Claude", GlobalChatProvider.Claude, "claude-code:s1", 1));
        asks.Open("Public plan?", options, publicWorkspace, publicSurface, new GlobalAskTarget("public-project", "Claude", GlobalChatProvider.Claude, "claude-code:s1", 2));
        // The private terminal's limit notice is never offered; the public one is, and its resume is kept.
        limits.NoteHook(privateWorkspace, privateSurface, "turn.completed", null, "idle", "working");
        scheduler.RunAll();
        Assert.AreEqual(0, limits.Actions.Count);
        OfferAndResume(limits, scheduler, publicWorkspace, publicSurface);

        var raw = File.ReadAllText(FilePath);
        Assert.IsFalse(raw.Contains(privateWorkspace.ToString()));
        Assert.IsFalse(raw.Contains("secret-project"));
        Assert.IsFalse(raw.Contains("Top secret plan"));
        Assert.IsTrue(raw.Contains(publicWorkspace.ToString()));
        Assert.IsTrue(raw.Contains("Public plan"));

        // A workspace already on disk when the app starts, and marked private since, is dropped on load.
        var restarted = new GlobalChatAsks((w, s) => Terminal("claude-code:s1"), () => now, new GlobalChatPendingStateStore(FilePath), id => id == publicWorkspace);
        Assert.AreEqual(0, restarted.Cards.Count);
        Assert.IsFalse(File.ReadAllText(FilePath).Contains("Public plan"));

        // Marking a workspace private purges what the chat holds about it, in memory and on disk.
        asks.Open("Another public plan?", options, publicWorkspace, Guid.NewGuid(), new GlobalAskTarget("public-project", "Claude", GlobalChatProvider.Claude, "claude-code:s1", 2));
        Assert.IsTrue(File.ReadAllText(FilePath).Contains("Another public plan"));
        privateIds.Add(publicWorkspace);
        asks.PurgePrivateWorkspace(publicWorkspace);
        limits.PurgePrivateWorkspace(publicWorkspace);
        Assert.IsFalse(asks.Cards.Any(card => card.Ask!.WorkspaceId == publicWorkspace));
        Assert.AreEqual(0, limits.Actions.Count);
        var after = File.ReadAllText(FilePath);
        Assert.IsFalse(after.Contains(publicWorkspace.ToString()));
        Assert.IsFalse(after.Contains("Public plan"));
        Assert.AreEqual(0, new GlobalChatPendingStateStore(FilePath).LoadUsageLimits().Count);
    }

    [TestMethod]
    public void ShipCardsOfAPrivateWorkspaceArePurged()
    {
        var workspace = Guid.NewGuid();
        var store = new GlobalChatPendingStateStore(FilePath);
        var ships = new GlobalChatShips(new ShipAccess(workspace, Guid.NewGuid()), action => action(), store: store);
        ships.Reconcile();
        Assert.AreEqual(1, new GlobalChatPendingStateStore(FilePath).LoadCards().Count);
        ships.PurgePrivateWorkspace(workspace);
        Assert.AreEqual(0, ships.Cards.Count);
        Assert.AreEqual(0, new GlobalChatPendingStateStore(FilePath).LoadCards().Count);
    }

    [TestMethod]
    public void TerminalTextIsScrubbedAndTheCardCountIsCapped()
    {
        var store = new GlobalChatPendingStateStore(FilePath, maxCards: 4);
        var workspace = Guid.NewGuid();
        var surface = Guid.NewGuid();
        const string Secret = "\u001B[31mError:\u001B[0m Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9_secret\n"
            + "OPENAI_API_KEY=sk-proj-1234567890abcdef1234567890\n"
            + "GITHUB_TOKEN=ghp_1234567890abcdefghijklmnopqrstuv\n"
            + "db=postgres://admin:supersecretpass@db.internal:5432/prod\n"
            + "Keep normal status: Pull request #42 passed checks.";
        GlobalChatPersistedCard Card(Guid id, double seconds, GlobalChatCardState state, string text) =>
            new(new GlobalChatCard(id, Base.AddSeconds(seconds), state, FollowUp: new GlobalChatAction(id, workspace, surface, "payments", "Claude", text)));
        var secretId = Guid.NewGuid();
        // Five settled cards and one open one, against a cap of four.
        var batch = Enumerable.Range(0, 5).Select(index => Card(Guid.NewGuid(), index, new(GlobalChatCardStatus.Dismissed), $"Settled #{index}")).ToList();
        batch.Add(Card(secretId, 5, GlobalChatCardState.Pending, Secret));
        store.SaveCards(batch, _ => true);

        var raw = File.ReadAllText(FilePath);
        Assert.IsFalse(raw.Contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9_secret"));
        Assert.IsFalse(raw.Contains("sk-proj-1234567890abcdef1234567890"));
        Assert.IsFalse(raw.Contains("ghp_1234567890abcdefghijklmnopqrstuv"));
        Assert.IsFalse(raw.Contains("supersecretpass"));
        Assert.IsFalse(raw.Contains("u001B"));
        Assert.IsFalse(raw.Contains("[31m"));
        Assert.IsTrue(raw.Contains("[REDACTED]"));
        Assert.IsTrue(raw.Contains("Keep normal status: Pull request #42 passed checks."));

        var reloaded = new GlobalChatPendingStateStore(FilePath, maxCards: 4).LoadCards();
        Assert.AreEqual(4, reloaded.Count);
        // The oldest settled cards go first, so the open one stays.
        Assert.IsTrue(reloaded.Any(entry => entry.Card.Id == secretId && entry.Card.State.IsPending));
    }

    [TestMethod]
    public void ScrubbedTextKeepsWholeCharactersWithinItsByteLimit()
    {
        Assert.AreEqual("ok", GlobalChatPendingStateStore.ScrubSensitiveText("o\u0007k\u007F\u0085", 100));
        Assert.AreEqual("a\tb\nc", GlobalChatPendingStateStore.ScrubSensitiveText("a\tb\nc", 100));
        Assert.AreEqual("", GlobalChatPendingStateStore.ScrubSensitiveText("anything", 0));
        Assert.AreEqual("prefix [REDACTED_PRIVATE_KEY] suffix",
            GlobalChatPendingStateStore.ScrubSensitiveText("prefix -----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY----- suffix", 200));
        Assert.AreEqual("SECRET:[REDACTED]", GlobalChatPendingStateStore.ScrubSensitiveText("SECRET: 'abcdefgh12345678'", 200));
        Assert.AreEqual("x", GlobalChatPendingStateStore.ScrubSensitiveText("\u001B[31mx\u001B[0m", 10));
        Assert.AreEqual("x", GlobalChatPendingStateStore.ScrubSensitiveText("\u001B]0;a title\u0007x", 10));
        var cut = GlobalChatPendingStateStore.ScrubSensitiveText(new string('é', 50), 21);
        Assert.IsTrue(cut.EndsWith('…'));
        Assert.IsTrue(System.Text.Encoding.UTF8.GetByteCount(cut) <= 21);
        Assert.AreEqual(new string('é', 9) + "…", cut);
    }

    [TestMethod]
    public void ADamagedFileLoadsEmptyAndTheNextSaveReplacesIt()
    {
        Directory.CreateDirectory(_directory);
        File.WriteAllText(FilePath, "{not valid json");
        var store = new GlobalChatPendingStateStore(FilePath);
        Assert.AreEqual(0, store.LoadCards().Count);
        Assert.AreEqual(0, store.LoadUsageLimits().Count);

        var asks = new GlobalChatAsks((_, _) => Terminal("claude-code:s1"), () => Base, store);
        asks.Open("Keep going?", ["Yes", "No"], Guid.NewGuid(), Guid.NewGuid(), Terminal("claude-code:s1"));
        Assert.AreEqual(1, new GlobalChatPendingStateStore(FilePath).LoadCards().Count);
    }
}
