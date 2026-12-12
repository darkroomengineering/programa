using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>Ultra's Ship cards: when a pull request is offered, what Ship asks GitHub before it types the merge
/// request, how a card settles as the pull request moves on, and the card on the iPhone wire.</summary>
[TestClass]
public sealed class GlobalChatShipTests
{
    private static readonly Guid Workspace = Guid.NewGuid(), Surface = Guid.NewGuid();
    private const string Head = "0123456789abcdef0123456789abcdef01234567", Next = "89abcdef0123456789abcdef0123456789abcdef";
    private const string Repo = "darkroom/api";

    private sealed class Access : IGlobalShipAccess
    {
        internal string Status = "open";
        internal string? Checks = "pass";
        internal string? HeadSha = Head;
        internal string? Session = "claude-code:s1";
        internal bool Shown = true;
        internal GlobalShipVerdict Answer = GlobalShipVerdict.Ready;
        internal DateTimeOffset? ProbedAt;
        internal readonly List<(int, string, string, string)> Asked = [];
        internal int Refreshes;

        private bool Ready => Shown && Status == "open" && Checks == "pass";

        public IReadOnlyList<GlobalShipCandidate> Candidates() =>
            Ready && Binding(Workspace, Surface) is { } binding ? [new GlobalShipCandidate(Workspace, "api", Surface, binding, ProbedAt)] : [];
        public bool Visible(Guid workspaceId) => Shown && workspaceId == Workspace;
        public GlobalShipBinding? Binding(Guid workspaceId, Guid surfaceId) =>
            Shown && HeadSha is { } head && Session is { } session ? new GlobalShipBinding(12, "PR", head, Ready, Repo, @"C:\code\api", session) : null;
        public GlobalShipPullRequest? PullRequest(Guid workspaceId, string repoSlug, int number) =>
            Shown && repoSlug == Repo && number == 12 ? new GlobalShipPullRequest(Status, HeadSha, Checks) : null;
        public bool Refresh(Guid workspaceId, Guid surfaceId)
        {
            Refreshes++;
            return true;
        }
        public GlobalShipVerdict Verdict(int number, string repoSlug, string directory, string headSha)
        {
            Asked.Add((number, repoSlug, directory, headSha));
            return Answer;
        }
    }

    private readonly List<GlobalChatAction> _typed = [];
    private readonly List<GlobalChatAction> _recorded = [];
    private bool _waiting = true;

    private GlobalChatAction? Prepare(Guid workspaceId, Guid surfaceId, string text) =>
        _waiting ? new GlobalChatAction(Guid.NewGuid(), workspaceId, surfaceId, "api", "claude", text) : null;

    private bool Deliver(GlobalChatAction action)
    {
        _typed.Add(action);
        return true;
    }

    private static GlobalChatShips Ships(Access access) => new(access, action => action(), offThread: work => Task.FromResult(work()));

    private GlobalChatShips.Choice Press(GlobalChatShips ships, Guid id) => ships.Ship(id, Prepare, Deliver, _recorded.Add);

    [TestMethod]
    public void OnlyASameRepositoryReadyPullRequestAtTheCheckedOutCommitCanBeShipped()
    {
        string Item(string extra) => "[{\"number\":12,\"state\":\"OPEN\",\"url\":\"https://github.com/darkroom/api/pull/12\",\"updatedAt\":\"x\",\"headRefOid\":\"" + Head + "\"" + extra + "}]";
        var shippable = PullRequests.Preferred(Item(",\"isDraft\":false,\"isCrossRepository\":false"), Head)!;
        Assert.AreEqual(Head, shippable.HeadSha);
        Assert.AreEqual(Repo, shippable.RepoSlug);
        Assert.IsNull(PullRequests.Preferred(Item(",\"isDraft\":false,\"isCrossRepository\":true"), Head)!.HeadSha);
        Assert.IsNull(PullRequests.Preferred(Item(",\"isDraft\":true,\"isCrossRepository\":false"), Head)!.HeadSha);
        Assert.IsNull(PullRequests.Preferred(Item(",\"isDraft\":false"), Head)!.HeadSha);
        Assert.IsNull(PullRequests.Preferred(Item(",\"isDraft\":false,\"isCrossRepository\":false"), Next)!.HeadSha);
        Assert.IsNull(PullRequests.RepoSlug("https://github.com/darkroom/api;rm -rf/pull/12"));
        Assert.IsNull(PullRequests.RepoSlug("https://example.com/darkroom/api/pull/12"));
    }

    [TestMethod]
    public void GitHubsAnswerDecidesWhetherShipTypesAnything()
    {
        string View(string state, string head, string checks, bool draft = false) =>
            "{\"state\":\"" + state + "\",\"isDraft\":" + (draft ? "true" : "false") + ",\"headRefOid\":\"" + head + "\",\"statusCheckRollup\":[" + checks + "]}";
        const string Passed = "{\"status\":\"COMPLETED\",\"conclusion\":\"SUCCESS\"}", Pending = "{\"status\":\"IN_PROGRESS\"}";
        Assert.AreEqual(GlobalShipVerdict.Ready, PullRequests.ClassifyShip(View("OPEN", Head, Passed), Head));
        Assert.AreEqual(GlobalShipVerdict.ChecksNotPassing, PullRequests.ClassifyShip(View("OPEN", Head, Passed + "," + Pending), Head));
        Assert.AreEqual(GlobalShipVerdict.ChecksNotPassing, PullRequests.ClassifyShip(View("OPEN", Head, ""), Head));
        Assert.AreEqual(GlobalShipVerdict.HeadMoved, PullRequests.ClassifyShip(View("OPEN", Next, Passed), Head));
        Assert.AreEqual(GlobalShipVerdict.TemporarilyUnavailable, PullRequests.ClassifyShip(View("OPEN", Head, Passed, draft: true), Head));
        Assert.AreEqual(GlobalShipVerdict.Merged, PullRequests.ClassifyShip(View("MERGED", Head, Passed), Head));
        Assert.AreEqual(GlobalShipVerdict.Closed, PullRequests.ClassifyShip(View("CLOSED", Head, Passed), Head));
        Assert.AreEqual(GlobalShipVerdict.Unverified, PullRequests.ClassifyShip("not json", Head));
    }

    [TestMethod]
    public void RevokingOrReplacingThePhoneWhileGitHubAnswersCannotType()
    {
        var access = new Access();
        var delayed = new Queue<Action>();
        var ships = new GlobalChatShips(access, delayed.Enqueue, offThread: work => Task.FromResult(work()));
        ships.Reconcile();
        var id = ships.Cards.Single().Id;
        var prepared = 0;
        GlobalChatAction? Capture(Guid workspace, Guid surface, string text)
        {
            prepared++;
            return Prepare(workspace, surface, text);
        }

        using var previous = new CancellationTokenSource();
        using var replacement = new CancellationTokenSource();
        var canType = true;
        Assert.AreEqual(GlobalChatShips.Choice.Started,
            ships.Ship(id, Capture, Deliver, _recorded.Add, previous.Token, () => canType));
        previous.Cancel();
        delayed.Dequeue()();
        Assert.IsFalse(ships.InFlight(id));
        Assert.AreEqual(0, prepared);
        Assert.AreEqual(GlobalChatShips.Choice.Started,
            ships.Ship(id, Capture, Deliver, _recorded.Add, replacement.Token, () => canType));
        canType = false;
        delayed.Dequeue()();
        Assert.AreEqual(0, prepared);
        Assert.AreEqual(0, _typed.Count);
        Assert.AreEqual(0, _recorded.Count);
        Assert.AreEqual(GlobalChatShips.Choice.Started, Press(ships, id));
        delayed.Dequeue()();
        Assert.AreEqual(1, _typed.Count);
        Assert.AreEqual(1, _recorded.Count);
    }

    [TestMethod]
    public void ShipTypesThePinnedMergeRequestAndTheCardFollowsTheMerge()
    {
        var access = new Access();
        var ships = Ships(access);
        ships.Reconcile();
        ships.Reconcile();
        var card = ships.Cards.Single();
        Assert.AreEqual(new GlobalChatShip(Workspace, Surface, "api", 12, "PR", Head), card.Ship);

        Assert.AreEqual(GlobalChatShips.Choice.Started, Press(ships, card.Id));
        CollectionAssert.AreEqual(new[] { (12, Repo, @"C:\code\api", Head) }, access.Asked);
        Assert.AreEqual("Pull request #12 passed its checks. Merge it now with: gh pr merge 12 --repo darkroom/api --match-head-commit " + Head, _typed.Single().Text);
        Assert.AreEqual(_typed.Single(), _recorded.Single());
        Assert.AreEqual(new GlobalChatCardState(GlobalChatCardStatus.Answered, "ship"), ships.Card(card.Id)!.State);
        Assert.AreEqual(GlobalChatShips.Choice.Stale, Press(ships, card.Id));

        access.Status = "merged";
        ships.Reconcile();
        Assert.AreEqual(GlobalChatCardStatus.Shipped, ships.Card(card.Id)!.State.Status);
        Assert.AreEqual("Merged.", GlobalChatShips.Outcome(ships.Card(card.Id)!.State));
    }

    [TestMethod]
    public void ACheckThatFailedOnPressIsOfferedAgainOnlyAfterTheLookupSeesItFailAndPass()
    {
        var access = new Access { Answer = GlobalShipVerdict.ChecksNotPassing };
        var ships = Ships(access);
        ships.Reconcile();
        var first = ships.Cards.Single().Id;
        Press(ships, first);
        Assert.AreEqual(GlobalChatCardFailure.ChecksNotPassing, ships.Card(first)!.State.Failure);
        Assert.AreEqual(0, _typed.Count);

        // The lookup still shows the checks passing: no second card for the same commit.
        ships.Reconcile();
        Assert.AreEqual(1, ships.Cards.Count);
        access.Checks = "fail";
        ships.Reconcile();
        access.Checks = "pass";
        ships.Reconcile();
        var second = ships.Cards.Single();
        Assert.AreNotEqual(first, second.Id);
        Assert.IsTrue(second.State.IsPending);
    }

    [TestMethod]
    public void ANewCommitReplacesAnUnansweredCard()
    {
        var access = new Access();
        var ships = Ships(access);
        ships.Reconcile();
        var first = ships.Cards.Single().Id;
        access.HeadSha = Next;
        ships.Reconcile();
        var cards = ships.Cards;
        Assert.AreEqual(1, cards.Count);
        Assert.AreEqual(Next, cards[0].Ship!.HeadSha);
        Assert.AreNotEqual(first, cards[0].Id);
    }

    [TestMethod]
    public void HoldKeepsTheCommitFromBeingOfferedAgain()
    {
        var access = new Access();
        var ships = Ships(access);
        ships.Reconcile();
        var id = ships.Cards.Single().Id;
        Assert.IsTrue(ships.Hold(id));
        ships.Reconcile();
        Assert.AreEqual(GlobalChatCardStatus.Dismissed, ships.Cards.Single().State.Status);
        Assert.AreEqual("Held.", GlobalChatShips.Outcome(ships.Cards.Single().State));
    }

    [TestMethod]
    public void NothingIsTypedToAnotherAgentOrOneNotWaiting()
    {
        var access = new Access();
        var ships = Ships(access);
        ships.Reconcile();
        var first = ships.Cards.Single().Id;
        access.Session = "codex:other";
        Assert.AreEqual(GlobalChatShips.Choice.Settled, Press(ships, first));
        Assert.AreEqual(GlobalChatCardStatus.Superseded, ships.Card(first)!.State.Status);
        Assert.AreEqual(0, access.Asked.Count);

        // The new session gets its own card; an agent busy at the time gets nothing typed.
        ships.Reconcile();
        var second = ships.Cards.Single(card => card.State.IsPending).Id;
        _waiting = false;
        Press(ships, second);
        Assert.AreEqual(GlobalChatCardFailure.NotWaiting, ships.Card(second)!.State.Failure);
        Assert.AreEqual(0, _typed.Count);
    }

    [TestMethod]
    public void AnUnreachableGitHubHoldsTheOfferUntilALaterLookup()
    {
        var access = new Access { Answer = GlobalShipVerdict.TemporarilyUnavailable, ProbedAt = DateTimeOffset.UtcNow.AddMinutes(-1) };
        var ships = Ships(access);
        ships.Reconcile();
        var first = ships.Cards.Single().Id;
        Press(ships, first);
        Assert.AreEqual(GlobalChatCardStatus.Superseded, ships.Card(first)!.State.Status);
        Assert.IsTrue(access.Refreshes > 0);
        ships.Reconcile();
        Assert.AreEqual(1, ships.Cards.Count);
        access.ProbedAt = DateTimeOffset.UtcNow.AddMinutes(1);
        ships.Reconcile();
        Assert.IsTrue(ships.Cards.Single().State.IsPending);
    }

    [TestMethod]
    public void ThePhoneSeesTheShipCardAndShipsWithDeliver()
    {
        var access = new Access();
        var ships = Ships(access);
        ships.Reconcile();
        var card = ships.Cards.Single();
        var node = CompanionWire.Card(card)["content"]!["ship"]!["_0"]!;
        Assert.AreEqual(12, (int?)node["number"]);
        Assert.AreEqual(Head, (string?)node["headSHA"]);
        Assert.AreEqual("PR", (string?)node["label"]);
        Assert.AreEqual(CompanionWire.Uuid(Surface), (string?)node["surfaceID"]);
        Assert.IsNotNull(CompanionWire.Card(card)["state"]!["pending"]);
        Assert.IsInstanceOfType<JsonObject>(CompanionWire.Card(card with { State = new(GlobalChatCardStatus.Shipped) })["state"]!["shipped"]);
    }
}
