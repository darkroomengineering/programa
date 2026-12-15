namespace Programa;

/// <summary>A workspace's pull request is open and its checks passed (macOS GlobalChatShip). Ship types a fixed merge
/// request, pinned to <see cref="HeadSha"/>, into the agent's terminal; Hold settles the card.</summary>
internal sealed record GlobalChatShip(Guid WorkspaceId, Guid SurfaceId, string WorkspaceTitle, int Number, string Label, string HeadSha);

/// <summary>What Ship needs from the terminal whose lookup found a pull request: that it is open and passing at a
/// full head commit, where to ask GitHub again, and the agent session to tell (macOS ShipBinding).</summary>
internal sealed record GlobalShipBinding(int Number, string Label, string HeadSha, bool IsReady, string RepoSlug, string Directory, string Session);

/// <summary>An open, passing pull request and the first terminal of its workspace that could ship it.</summary>
internal sealed record GlobalShipCandidate(Guid WorkspaceId, string WorkspaceTitle, Guid SurfaceId, GlobalShipBinding Binding, DateTimeOffset? ProbedAt);

/// <summary>A workspace's pull request as its last lookup saw it: open, merged or closed, its head when shippable.</summary>
internal sealed record GlobalShipPullRequest(string Status, string? HeadSha, string? Checks);

/// <summary>The workspaces as Ship cards see them (macOS GlobalWorkspaceAccess's Ship half).</summary>
internal interface IGlobalShipAccess
{
    /// <summary>Each visible workspace's open, passing pull requests, in tab order.</summary>
    IReadOnlyList<GlobalShipCandidate> Candidates();
    /// <summary>Whether the workspace is one Ultra sees (open, not a folder row, not private).</summary>
    bool Visible(Guid workspaceId);
    /// <summary>The terminal's binding: null unless it is reachable, runs a hook-named Claude Code or Codex session,
    /// and its pull request came from a lookup with a shippable head.</summary>
    GlobalShipBinding? Binding(Guid workspaceId, Guid surfaceId);
    /// <summary>The workspace's pull request with this number in <paramref name="repoSlug"/>, whatever its state.</summary>
    GlobalShipPullRequest? PullRequest(Guid workspaceId, string repoSlug, int number);
    /// <summary>Looks the terminal's pull request up again now. False when nothing started.</summary>
    bool Refresh(Guid workspaceId, Guid surfaceId);
    /// <summary>Asks GitHub and git again. Blocks.</summary>
    GlobalShipVerdict Verdict(int number, string repoSlug, string directory, string headSha);
}

/// <summary>Ultra's Ship cards, as macOS's GlobalChatCards keeps them: one per pull request and commit, offered while a
/// hook-named agent runs in the terminal that looked it up. Ship asks GitHub again and types the merge request only
/// if the pull request is still open at that commit with every check passed, to the same agent. With a
/// <paramref name="store"/>, the cards of workspaces that are not private persist across restarts and are checked against
/// GitHub's state again once the app is back. Everything here runs on the UI thread.</summary>
internal sealed class GlobalChatShips(IGlobalShipAccess access, Action<Action> post, Func<DateTimeOffset>? clock = null,
    Func<Func<GlobalShipVerdict>, Task<GlobalShipVerdict>>? offThread = null, GlobalChatPendingStateStore? store = null,
    Func<Guid, bool>? isPrivateWorkspace = null)
{
    internal enum Choice { Started, Sent, Settled, Stale }

    /// <summary>What a Ship press learned from GitHub that the lookup may not show yet (macOS ShipRecheck).</summary>
    internal enum Recheck { AwaitingProbe, ProbeSawChecksFail, HeadMoved, TemporarilyUnavailable }

    private sealed class Entry(GlobalChatCard card, string session, string repoSlug)
    {
        internal GlobalChatCard Card { get; set; } = card;
        internal string Session { get; } = session;
        internal string RepoSlug { get; } = repoSlug;
        internal Recheck? Recheck { get; set; }
        /// <summary>When a press found GitHub temporarily unavailable.</summary>
        internal DateTimeOffset? UnavailableSince { get; set; }
        internal GlobalChatShip Ship => Card.Ship!;
    }

    internal const string ShipChoice = "ship";
    private const int MaximumCards = 40;
    private static readonly TimeSpan RefreshInterval = TimeSpan.FromSeconds(30);

    private readonly Func<DateTimeOffset> _now = clock ?? (() => DateTimeOffset.UtcNow);
    private readonly Func<Func<GlobalShipVerdict>, Task<GlobalShipVerdict>> _offThread = offThread ?? (work => Task.Run(work));
    private readonly List<Entry> _entries = Restore(store, isPrivateWorkspace);
    private readonly HashSet<Guid> _inFlight = [];
    private readonly Dictionary<(Guid, Guid), DateTimeOffset> _lastRefreshes = [];

    internal event Action? Changed;

    private static bool IsShip(GlobalChatCard card) => card.Ship is not null;

    /// <summary>The stored Ship cards, less those of a workspace that has turned private since (which are dropped from the
    /// file too).</summary>
    private static List<Entry> Restore(GlobalChatPendingStateStore? store, Func<Guid, bool>? isPrivateWorkspace)
    {
        var stored = store?.LoadCards().Where(entry => IsShip(entry.Card) && entry.Session is not null && entry.RepoSlug is not null).ToList() ?? [];
        var entries = stored.Where(entry => isPrivateWorkspace?.Invoke(entry.Card.Ship!.WorkspaceId) != true)
            .Select(entry => new Entry(entry.Card, entry.Session!, entry.RepoSlug!)).ToList();
        if (entries.Count != stored.Count) Save(store, entries, isPrivateWorkspace);
        return entries;
    }

    private static void Save(GlobalChatPendingStateStore? store, List<Entry> entries, Func<Guid, bool>? isPrivateWorkspace) =>
        store?.SaveCards(entries.Select(entry => new GlobalChatPersistedCard(entry.Card, entry.Session, entry.RepoSlug)), IsShip, isPrivateWorkspace);

    private void Persist() => Save(store, _entries, isPrivateWorkspace);

    /// <summary>The workspace turned private: its cards leave memory and the file at once.</summary>
    internal void PurgePrivateWorkspace(Guid workspaceId)
    {
        var removed = _entries.RemoveAll(entry => entry.Ship.WorkspaceId == workspaceId);
        store?.PurgeWorkspace(workspaceId);
        if (removed > 0) Changed?.Invoke();
    }

    internal IReadOnlyList<GlobalChatCard> Cards => _entries.Select(entry => entry.Card).ToList();

    internal GlobalChatCard? Card(Guid id) => _entries.FirstOrDefault(entry => entry.Card.Id == id)?.Card;

    /// <summary>Whether a Ship press on the card is waiting on GitHub.</summary>
    internal bool InFlight(Guid id) => _inFlight.Contains(id);

    /// <summary>Hold: the owner leaves the pull request for later.</summary>
    internal bool Hold(Guid id) =>
        _entries.FirstOrDefault(entry => entry.Card.Id == id) is { } entry && !_inFlight.Contains(id) && Settle(entry, new(GlobalChatCardStatus.Dismissed));

    /// <summary>Brings the cards in line with what Ultra can see: settles cards whose workspace, terminal or pull request
    /// moved on, and offers Ship for each pull request that became ready.</summary>
    internal void Reconcile()
    {
        var changed = false;
        foreach (var entry in _entries.ToList())
        {
            if (Outcome(entry, access.Visible(entry.Ship.WorkspaceId)) is { } outcome)
            {
                changed |= Settle(entry, outcome.State, notify: false);
                if (outcome.Recheck is { } recheck) Mark(entry, recheck);
            }
            else if (entry.Card.State.Status == GlobalChatCardStatus.Superseded && WantsRefresh(entry.Card.State, entry.Recheck)
                && access.PullRequest(entry.Ship.WorkspaceId, entry.RepoSlug, entry.Ship.Number)?.Status is "merged" or "closed")
                entry.Recheck = null;
        }
        foreach (var entry in _entries.Where(entry => entry.Recheck == Recheck.AwaitingProbe))
            if (access.PullRequest(entry.Ship.WorkspaceId, entry.RepoSlug, entry.Ship.Number) is { Status: "open" } pullRequest
                && pullRequest.HeadSha == entry.Ship.HeadSha && pullRequest.Checks != "pass")
                entry.Recheck = Recheck.ProbeSawChecksFail;
        RefreshOpenTerminals();
        changed |= Offer();
        changed |= Trim();
        if (changed)
        {
            Persist();
            Changed?.Invoke();
        }
    }

    /// <summary>Whether a card keeps its commit from being offered again (macOS holdsShipOffer). One that ended because
    /// the terminal moved on, because GitHub could not be asked, or on checks the lookup has since seen fail, does not.
    /// One GitHub found at another commit does, since the lookup may still show the old commit.</summary>
    internal static bool HoldsOffer(GlobalChatCardState state, Recheck? recheck, DateTimeOffset? unavailableSince, DateTimeOffset? probedAt)
    {
        if (recheck == Recheck.TemporarilyUnavailable) return probedAt is not { } probed || probed <= unavailableSince;
        return (state.Status != GlobalChatCardStatus.Superseded || recheck == Recheck.HeadMoved)
            && state != new GlobalChatCardState(GlobalChatCardStatus.Failed, Failure: GlobalChatCardFailure.Unverified)
            && recheck != Recheck.ProbeSawChecksFail;
    }

    /// <summary>Whether a card keeps its terminal's pull request looked up: while it waits for the owner, for the merge
    /// they asked for, or for the commit that replaced the one GitHub found moved (macOS wantsShipRefresh).</summary>
    internal static bool WantsRefresh(GlobalChatCardState state, Recheck? recheck) => state.Status switch
    {
        GlobalChatCardStatus.Pending or GlobalChatCardStatus.Answered => true,
        GlobalChatCardStatus.Superseded => recheck is Recheck.HeadMoved or Recheck.TemporarilyUnavailable,
        _ => false,
    };

    private void RefreshOpenTerminals()
    {
        var now = _now();
        foreach (var stale in _lastRefreshes.Where(pair => now - pair.Value >= RefreshInterval).Select(pair => pair.Key).ToList()) _lastRefreshes.Remove(stale);
        foreach (var entry in _entries.Where(entry => WantsRefresh(entry.Card.State, entry.Recheck)))
        {
            var ship = entry.Ship;
            var surfaces = new List<Guid> { ship.SurfaceId };
            if (entry.Recheck == Recheck.TemporarilyUnavailable)
                surfaces.AddRange(access.Candidates().Where(candidate => candidate.WorkspaceId == ship.WorkspaceId && candidate.Binding.RepoSlug == entry.RepoSlug
                    && candidate.Binding.Number == ship.Number && candidate.Binding.HeadSha == ship.HeadSha && candidate.SurfaceId != ship.SurfaceId).Select(candidate => candidate.SurfaceId));
            foreach (var surface in surfaces)
                if (!_lastRefreshes.ContainsKey((ship.WorkspaceId, surface)) && access.Refresh(ship.WorkspaceId, surface)) _lastRefreshes[(ship.WorkspaceId, surface)] = now;
        }
    }

    /// <summary>Settles a card on its pull request's observed state (macOS outcome(of:)). Ship pressed waits for the
    /// merge; an open card stays only while its terminal still offers the same commit to the same agent.</summary>
    private (GlobalChatCardState State, Recheck? Recheck)? Outcome(Entry entry, bool visible)
    {
        var state = entry.Card.State;
        if (state.Status is not (GlobalChatCardStatus.Pending or GlobalChatCardStatus.Answered)) return null;
        if (!visible) return (new(GlobalChatCardStatus.Superseded), null);
        var canSupersede = state.IsPending && !_inFlight.Contains(entry.Card.Id);
        if (access.PullRequest(entry.Ship.WorkspaceId, entry.RepoSlug, entry.Ship.Number) is not { } pullRequest)
            return canSupersede ? (new(GlobalChatCardStatus.Superseded), null) : null;
        switch (pullRequest.Status)
        {
            case "merged": return (new(GlobalChatCardStatus.Shipped), null);
            case "closed": return (new(GlobalChatCardStatus.Closed), null);
        }
        if (pullRequest.HeadSha is not { } probedHead) return canSupersede ? (new(GlobalChatCardStatus.Superseded), Recheck.TemporarilyUnavailable) : null;
        if (probedHead != entry.Ship.HeadSha) return state.IsPending ? (new(GlobalChatCardStatus.Superseded), Recheck.HeadMoved) : null;
        return canSupersede && Binding(entry) is null ? (new(GlobalChatCardStatus.Superseded), null) : null;
    }

    /// <summary>The terminal's binding while it still matches the card: open and passing, the same pull request in the
    /// same repository at the same commit, and the same agent session.</summary>
    private GlobalShipBinding? Binding(Entry entry) =>
        access.Binding(entry.Ship.WorkspaceId, entry.Ship.SurfaceId) is { IsReady: true } binding && binding.Number == entry.Ship.Number
            && binding.HeadSha == entry.Ship.HeadSha && binding.RepoSlug == entry.RepoSlug && binding.Session == entry.Session ? binding : null;

    /// <summary>A card for each ready pull request and commit not offered yet. Earlier cards for the same pull request
    /// that ended without the owner's answer give way to it.</summary>
    private bool Offer()
    {
        var changed = false;
        foreach (var candidate in access.Candidates())
        {
            var binding = candidate.Binding;
            bool Same(Entry entry) => entry.Ship.WorkspaceId == candidate.WorkspaceId && entry.RepoSlug == binding.RepoSlug && entry.Ship.Number == binding.Number;
            if (_entries.Any(entry => Same(entry) && entry.Ship.HeadSha == binding.HeadSha
                && HoldsOffer(entry.Card.State, entry.Recheck, entry.UnavailableSince, candidate.ProbedAt))) continue;
            _entries.RemoveAll(entry => Same(entry) && entry.Card.State.Status is GlobalChatCardStatus.Superseded or GlobalChatCardStatus.Failed);
            var ship = new GlobalChatShip(candidate.WorkspaceId, candidate.SurfaceId, candidate.WorkspaceTitle, binding.Number, binding.Label, binding.HeadSha);
            _entries.Add(new Entry(new GlobalChatCard(Guid.NewGuid(), _now(), GlobalChatCardState.Pending, Ship: ship), binding.Session, binding.RepoSlug));
            changed = true;
        }
        return changed;
    }

    /// <summary>The owner pressed Ship. GitHub is asked again off the UI thread; the merge request, pinned to the
    /// offered repository and commit, is typed only if the pull request is still open at that commit with every check
    /// passed and the terminal still runs the same agent, waiting at its prompt. <paramref name="record"/> notes what
    /// was typed. Started means the answer comes later, through <see cref="Changed"/>.</summary>
    internal Choice Ship(Guid id, Func<Guid, Guid, string, GlobalChatAction?> prepare, Func<GlobalChatAction, bool> deliver,
        Action<GlobalChatAction> record, CancellationToken globalAccess = default, Func<bool>? allowsTyping = null)
    {
        bool Authorized() => !globalAccess.CanBeCanceled || (!globalAccess.IsCancellationRequested && allowsTyping?.Invoke() == true);
        if (!Authorized()) return Choice.Stale;
        if (_inFlight.Contains(id) || _entries.FirstOrDefault(entry => entry.Card.Id == id) is not { Card.State.IsPending: true } entry) return Choice.Stale;
        if (Binding(entry) is not { } binding)
        {
            Settle(entry, new(GlobalChatCardStatus.Superseded));
            return Choice.Settled;
        }
        _inFlight.Add(id);
        Changed?.Invoke();
        var ship = entry.Ship;
        _ = Ask();
        return Choice.Started;

        async Task Ask()
        {
            GlobalShipVerdict verdict;
            try { verdict = await _offThread(() => access.Verdict(ship.Number, binding.RepoSlug, binding.Directory, ship.HeadSha)).ConfigureAwait(false); }
            catch (Exception) { verdict = GlobalShipVerdict.Unverified; }
            post(() => Finish(id, binding, verdict, prepare, deliver, record, Authorized));
        }
    }

    /// <summary>GitHub answered. Nothing awaits from here to the keystrokes; the card or the terminal may have moved.</summary>
    private void Finish(Guid id, GlobalShipBinding binding, GlobalShipVerdict verdict, Func<Guid, Guid, string, GlobalChatAction?> prepare,
        Func<GlobalChatAction, bool> deliver, Action<GlobalChatAction> record, Func<bool> authorized)
    {
        _inFlight.Remove(id);
        if (!authorized()) { Changed?.Invoke(); return; }
        var answeredAt = _now();
        if (_entries.FirstOrDefault(entry => entry.Card.Id == id) is not { Card.State.IsPending: true } entry)
        {
            Changed?.Invoke();
            return;
        }
        var ship = entry.Ship;
        void Unavailable()
        {
            Settle(entry, new(GlobalChatCardStatus.Superseded));
            Mark(entry, Recheck.TemporarilyUnavailable, answeredAt);
            access.Refresh(ship.WorkspaceId, ship.SurfaceId);
        }
        if (verdict is not (GlobalShipVerdict.TemporarilyUnavailable or GlobalShipVerdict.HeadMoved) && Binding(entry) != binding)
        {
            // A lookup during the press may have seen a draft or another checkout. Hold the offer until a later lookup.
            Unavailable();
            return;
        }
        switch (verdict)
        {
            case GlobalShipVerdict.Ready: break;
            case GlobalShipVerdict.TemporarilyUnavailable: Unavailable(); return;
            case GlobalShipVerdict.Merged or GlobalShipVerdict.Closed or GlobalShipVerdict.HeadMoved:
                Settle(entry, new(GlobalChatCardStatus.Superseded));
                Mark(entry, Recheck.HeadMoved);
                access.Refresh(ship.WorkspaceId, ship.SurfaceId);
                return;
            case GlobalShipVerdict.ChecksNotPassing:
                Settle(entry, new(GlobalChatCardStatus.Failed, Failure: GlobalChatCardFailure.ChecksNotPassing));
                Mark(entry, Recheck.AwaitingProbe);
                return;
            default:
                Settle(entry, new(GlobalChatCardStatus.Failed, Failure: GlobalChatCardFailure.Unverified));
                return;
        }
        if (!authorized()) { Changed?.Invoke(); return; }
        var action = prepare(ship.WorkspaceId, ship.SurfaceId, Reply(ship.Number, binding.RepoSlug, ship.HeadSha));
        if (!authorized()) { Changed?.Invoke(); return; }
        if (action is null || !deliver(action))
        {
            Settle(entry, new(GlobalChatCardStatus.Failed, Failure: GlobalChatCardFailure.NotWaiting));
            return;
        }
        record(action);
        Settle(entry, new(GlobalChatCardStatus.Answered, ShipChoice));
    }

    /// <summary>The line Ship types into the agent (macOS global.ship.reply).</summary>
    internal static string Reply(int number, string repoSlug, string headSha) =>
        string.Format(GlobalChatText.Get("GlobalShipReply", "Pull request #{0} passed its checks. Merge it now with: gh pr merge {0} --repo {1} --match-head-commit {2}"), number, repoSlug, headSha);

    /// <summary>What a settled Ship card says became of it (macOS shipOutcome).</summary>
    internal static string Outcome(GlobalChatCardState state) => state.Status switch
    {
        GlobalChatCardStatus.Answered => GlobalChatText.Get("GlobalCardMergeRequested", "Asked its agent to merge. Waiting for the merge."),
        GlobalChatCardStatus.Shipped => GlobalChatText.Get("GlobalCardShipped", "Merged."),
        GlobalChatCardStatus.Closed => GlobalChatText.Get("GlobalCardPrClosed", "Closed without merging."),
        GlobalChatCardStatus.Superseded or GlobalChatCardStatus.Replaced => GlobalChatText.Get("GlobalCardPrChanged", "This pull request is no longer ready to ship."),
        GlobalChatCardStatus.Dismissed => GlobalChatText.Get("GlobalCardHeld", "Held."),
        GlobalChatCardStatus.Failed => state.Failure switch
        {
            GlobalChatCardFailure.ChecksNotPassing => GlobalChatText.Get("GlobalCardFailedChecksNotPassing", "Not sent: GitHub shows a check pending or failing."),
            GlobalChatCardFailure.PullRequestChanged => GlobalChatText.Get("GlobalCardFailedPullRequestChanged", "Not sent: GitHub shows the pull request changed since its checks passed."),
            GlobalChatCardFailure.Unverified => GlobalChatText.Get("GlobalCardFailedUnverified", "Not sent: Programa couldn’t confirm the pull request with GitHub."),
            _ => GlobalChatAsks.Outcome(state),
        },
        _ => "",
    };

    private void Mark(Entry entry, Recheck recheck, DateTimeOffset? since = null)
    {
        entry.Recheck = recheck;
        entry.UnavailableSince = recheck == Recheck.TemporarilyUnavailable ? since ?? _now() : null;
    }

    /// <summary>A card's next state (macOS transition(to:)): a pending card settles any way, and an answered one moves
    /// once more to its pull request's outcome.</summary>
    private bool Settle(Entry entry, GlobalChatCardState next, bool notify = true)
    {
        var current = entry.Card.State;
        var allowed = next.IsPending ? false
            : current.IsPending || (current.Status == GlobalChatCardStatus.Answered && next.Status is GlobalChatCardStatus.Shipped or GlobalChatCardStatus.Closed or GlobalChatCardStatus.Superseded);
        if (!allowed) return false;
        entry.Card = entry.Card with { State = next };
        if (notify)
        {
            Persist();
            Changed?.Invoke();
        }
        return true;
    }

    /// <summary>Drops the oldest settled cards past the count; open ones and ones waiting for a merge stay.</summary>
    private bool Trim()
    {
        var dropped = false;
        while (_entries.Count > MaximumCards && _entries.FindIndex(entry => !WantsRefresh(entry.Card.State, entry.Recheck)) is var index and >= 0)
        {
            _entries.RemoveAt(index);
            dropped = true;
        }
        return dropped;
    }
}
