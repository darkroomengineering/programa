namespace Programa;

/// <summary>An agent stopped at its usage limit (macOS GlobalChatUsageLimit). <see cref="Notice"/> is the line as the
/// agent printed it, untrusted terminal text; <see cref="ResetsAt"/> is null when no reset time could be read, and
/// <see cref="ResumeAt"/> is set once the owner chose to resume.</summary>
internal sealed record GlobalChatUsageLimit(DateTimeOffset? ResetsAt, GlobalChatProvider Provider, string Notice, DateTimeOffset? ResumeAt = null);

/// <summary>A terminal as the usage-limit offers see it.</summary>
internal sealed record GlobalUsagePlace(string WorkspaceTitle, string SurfaceTitle, bool Working);

/// <summary>The agent that hit a limit: a resume goes only to the same session and process.</summary>
internal sealed record GlobalUsageAgent(GlobalChatProvider Provider, string Session, uint? Pid);

internal interface IGlobalUsageAccess
{
    GlobalUsagePlace? Place(Guid workspaceId, Guid surfaceId);
    GlobalUsageAgent? Agent(Guid workspaceId, Guid surfaceId);
    /// <summary>The terminal's last lines, or null when it cannot be read.</summary>
    string? Screen(Guid workspaceId, Guid surfaceId);
    GlobalChatAction? Prepare(Guid workspaceId, Guid surfaceId, string text);
    bool Deliver(GlobalChatAction action);
}

/// <summary>Runs an action later on the UI thread.</summary>
internal interface IGlobalChatScheduler
{
    IDisposable After(TimeSpan delay, Action action);
}

/// <summary>Offers to resume an agent that stopped at its usage limit (macOS GlobalChatUsageLimits). When a turn ends
/// with a limit notice on screen, Ultra shows a card for that terminal; if the owner picks Resume, a minute after the
/// reset Programa types a short continue message into it and says so in the chat. With a store, the resumes of
/// workspaces that are not private persist across restarts: <see cref="Reconcile"/> arms the ones still ahead for
/// terminals still open and prunes the expired ones and those whose terminal is gone, rather than resuming late.
/// Everything here runs on the UI thread.</summary>
internal sealed class GlobalChatUsageLimits
{
    private sealed class Card(GlobalChatAction action, GlobalUsageAgent? agent, string? session, string notice)
    {
        internal GlobalChatAction Action { get; set; } = action;
        /// <summary>The live agent that hit the limit; null for a resume restored after a restart.</summary>
        internal GlobalUsageAgent? Agent { get; } = agent;
        /// <summary>The hook session persisted across restarts, so a restored resume still goes to the same agent.</summary>
        internal string? Session { get; } = session;
        internal string Notice { get; } = notice;
        internal IDisposable? Timer { get; set; }
        /// <summary>The agent reported work after the card appeared, so it is no longer stopped at the limit.</summary>
        internal bool WorkedSince { get; set; }
    }

    internal const string ContinueText = "continue";
    private const int MaximumCards = 16, MaximumSeen = 64;
    private static readonly TimeSpan ScanDelay = TimeSpan.FromMilliseconds(1500), Nap = TimeSpan.FromSeconds(60);

    /// <summary>What <see cref="Reconcile"/> did with each resume.</summary>
    internal sealed record ReconcileResult
    {
        internal List<Guid> RescheduledIds { get; } = [];
        internal List<Guid> ExpiredIds { get; } = [];
        internal List<Guid> MissingTargetIds { get; } = [];
        internal List<Guid> PrivateRemovedIds { get; } = [];
    }

    private readonly IGlobalUsageAccess _access;
    private readonly IGlobalChatScheduler _scheduler;
    private readonly GlobalChatPendingStateStore? _store;
    private readonly Func<Guid, bool> _isPrivate;
    private readonly Func<DateTimeOffset> _now;
    private readonly TimeZoneInfo _zone;
    private readonly List<Card> _cards = [];
    /// <summary>Terminals waiting to be read, and whether a hook reported a usage-limit stop for each.</summary>
    private readonly Dictionary<(Guid, Guid), bool> _pendingScans = [];
    /// <summary>Notices already offered, by terminal and line, with when they stop counting.</summary>
    private readonly Dictionary<string, DateTimeOffset> _seen = new(StringComparer.Ordinal);

    internal GlobalChatUsageLimits(IGlobalUsageAccess access, IGlobalChatScheduler scheduler, Func<DateTimeOffset>? clock = null, TimeZoneInfo? timeZone = null,
        GlobalChatPendingStateStore? store = null, Func<Guid, bool>? isPrivateWorkspace = null)
    {
        _access = access;
        _scheduler = scheduler;
        _store = store;
        _isPrivate = isPrivateWorkspace ?? (_ => false);
        _now = clock ?? (() => DateTimeOffset.UtcNow);
        _zone = timeZone ?? TimeZoneInfo.Local;
        if (store is null) return;
        var now = _now();
        var droppedPrivate = false;
        foreach (var entry in store.LoadUsageLimits())
        {
            if (_isPrivate(entry.WorkspaceId))
            {
                droppedPrivate = true;
                continue;
            }
            var limit = entry.Action.UsageLimit;
            var action = entry.Action with { UsageLimit = new GlobalChatUsageLimit(limit?.ResetsAt, entry.Provider, limit?.Notice ?? entry.Notice, entry.ResumeAt) };
            // The notice may still be on screen; it must not come back as a new offer.
            _seen[$"{entry.SurfaceId:D}\n{entry.Notice}"] = (entry.ResumeAt > now ? entry.ResumeAt : now).AddHours(6);
            _cards.Add(new Card(action, null, entry.Session, entry.Notice));
        }
        if (droppedPrivate) PersistResumes();
    }

    /// <summary>Raised after any change to the cards.</summary>
    internal event Action? Changed;

    /// <summary>What happened to a scheduled resume, for the chat: the text and its terminal.</summary>
    internal event Action<string, Guid, Guid>? Outcome;

    internal IReadOnlyList<GlobalChatAction> Actions => _cards.Select(card => card.Action).ToList();

    /// <summary>Whether the card's resume is waiting on a timer.</summary>
    internal bool HasActiveTimer(Guid id) => _cards.FirstOrDefault(card => card.Action.Id == id)?.Timer is not null;

    internal void CancelAllTimers()
    {
        foreach (var card in _cards)
        {
            card.Timer?.Dispose();
            card.Timer = null;
        }
    }

    /// <summary>Checks the offers and scheduled resumes against the open workspaces and terminals: those of a private
    /// workspace or a closed terminal go, resumes whose time has passed are pruned, and the ones still ahead get their
    /// timer again.</summary>
    internal ReconcileResult Reconcile(IReadOnlyList<GlobalChatWorkspace> current, DateTimeOffset? now = null)
    {
        var at = now ?? _now();
        var live = current.GroupBy(workspace => workspace.Id).ToDictionary(group => group.Key, group => group.SelectMany(workspace => workspace.Surfaces.Select(surface => surface.Id)).ToHashSet());
        var result = new ReconcileResult();
        var surviving = new List<Card>();
        foreach (var card in _cards)
        {
            var id = card.Action.Id;
            if (_isPrivate(card.Action.WorkspaceId))
            {
                card.Timer?.Dispose();
                result.PrivateRemovedIds.Add(id);
                continue;
            }
            if (live.GetValueOrDefault(card.Action.WorkspaceId)?.Contains(card.Action.SurfaceId) != true)
            {
                card.Timer?.Dispose();
                result.MissingTargetIds.Add(id);
                continue;
            }
            if (card.Action.UsageLimit?.ResumeAt is { } resumeAt && card.Timer is null)
            {
                if (resumeAt <= at)
                {
                    result.ExpiredIds.Add(id);
                    continue;
                }
                Arm(card, resumeAt);
                result.RescheduledIds.Add(id);
            }
            surviving.Add(card);
        }
        var changed = surviving.Count != _cards.Count || result.RescheduledIds.Count > 0;
        if (surviving.Count != _cards.Count)
        {
            _cards.Clear();
            _cards.AddRange(surviving);
        }
        if (changed)
        {
            PersistResumes();
            Changed?.Invoke();
        }
        return result;
    }

    /// <summary>The workspace turned private: its offers and resumes are cancelled and leave the file at once.</summary>
    internal void PurgePrivateWorkspace(Guid workspaceId)
    {
        var removed = _cards.Where(card => card.Action.WorkspaceId == workspaceId).ToList();
        foreach (var card in removed) card.Timer?.Dispose();
        _cards.RemoveAll(card => card.Action.WorkspaceId == workspaceId);
        _store?.PurgeWorkspace(workspaceId);
        PersistResumes();
        if (removed.Count > 0) Changed?.Invoke();
    }

    /// <summary>Writes the scheduled resumes of workspaces that are not private; an offer nobody chose yet is not kept.</summary>
    private void PersistResumes() => _store?.SaveUsageLimits(_cards.Where(card => card.Action.UsageLimit is { ResumeAt: not null })
        .Select(card => new GlobalChatPersistedUsageLimitResume(card.Action.WorkspaceId, card.Action.SurfaceId, card.Action, card.Action.UsageLimit!.ResumeAt!.Value,
            card.Action.UsageLimit.Provider, card.Notice, card.Session ?? card.Agent?.Session)), _isPrivate);

    /// <summary>Called for every hook report on a terminal. A turn end schedules a read of its screen.</summary>
    internal void NoteHook(Guid workspaceId, Guid surfaceId, string? eventType, string? stopReason, string? state, string? previous)
    {
        if (state == "working")
            foreach (var card in _cards.Where(card => card.Action.WorkspaceId == workspaceId && card.Action.SurfaceId == surfaceId)) card.WorkedSince = true;
        var ended = eventType switch
        {
            "turn.aborted" or "turn.completed" => true,
            null => state == "idle" && previous == "working",
            _ => false,
        };
        if (!ended) return;
        var target = (workspaceId, surfaceId);
        var usageLimit = eventType == "turn.aborted" && stopReason == "usage_limit";
        var pending = _pendingScans.TryGetValue(target, out var reported);
        _pendingScans[target] = reported || usageLimit;
        if (pending) return;
        // The hook can run before the agent has drawn its notice.
        _scheduler.After(ScanDelay, () => Scan(workspaceId, surfaceId));
    }

    /// <summary>Schedules the resume. Null when <paramref name="id"/> is not a usage-limit card; false when it cannot
    /// be resumed.</summary>
    internal bool? Resume(Guid id)
    {
        if (_cards.FirstOrDefault(card => card.Action.Id == id) is not { } card) return null;
        if (_isPrivate(card.Action.WorkspaceId))
        {
            Dismiss(id);
            return false;
        }
        if (card.Action.UsageLimit is not { ResetsAt: { } resetsAt } limit) return false;
        var now = _now();
        if (limit.ResumeAt is { } scheduled)
        {
            if (card.Timer is null && scheduled > now) Arm(card, scheduled);
            return true;
        }
        var deadline = resetsAt.AddSeconds(60) > now.AddSeconds(5) ? resetsAt.AddSeconds(60) : now.AddSeconds(5);
        card.Action = card.Action with { UsageLimit = limit with { ResumeAt = deadline } };
        Arm(card, deadline);
        PersistResumes();
        Changed?.Invoke();
        return true;
    }

    /// <summary>Waits for the wall-clock deadline in short naps, so a PC that slept past it resumes on wake.</summary>
    private void Arm(Card card, DateTimeOffset deadline)
    {
        var remaining = deadline - _now();
        if (remaining <= TimeSpan.Zero)
        {
            Fire(card.Action.Id);
            return;
        }
        card.Timer = _scheduler.After(remaining < Nap ? remaining : Nap, () =>
        {
            if (_cards.Contains(card)) Arm(card, deadline);
        });
    }

    internal void Dismiss(Guid id)
    {
        if (_cards.FirstOrDefault(card => card.Action.Id == id) is not { } card) return;
        _cards.Remove(card);
        card.Timer?.Dispose();
        PersistResumes();
        Changed?.Invoke();
    }

    private void Scan(Guid workspaceId, Guid surfaceId)
    {
        var reportedUsageLimit = _pendingScans.Remove((workspaceId, surfaceId), out var reported) && reported;
        if (_isPrivate(workspaceId)) return;
        var now = _now();
        // Claude Code reports a limit through its StopFailure hook (`error: rate_limit`), so its screen counts only
        // then; Codex has no such hook, so any of its turn ends does.
        if (_access.Place(workspaceId, surfaceId) is not { Working: false } place || _access.Agent(workspaceId, surfaceId) is not { } agent
            || (agent.Provider == GlobalChatProvider.Claude && !reportedUsageLimit)
            || _access.Screen(workspaceId, surfaceId) is not { } screen || UsageLimitNotice.Find(screen, now, _zone) is not { } notice) return;
        foreach (var stale in _seen.Where(pair => pair.Value <= now).Select(pair => pair.Key).ToList()) _seen.Remove(stale);
        var key = $"{surfaceId:D}\n{notice.Line}";
        if (_seen.ContainsKey(key)) return;
        // A dated reset long past is old scrollback, not a new stop.
        if (notice.ResetsAt is { } past && past < now.AddMinutes(-10)) return;
        if (_cards.FirstOrDefault(card => card.Action.WorkspaceId == workspaceId && card.Action.SurfaceId == surfaceId) is { } existing)
        {
            if (existing.Action.UsageLimit?.ResumeAt is not null) return;
            _cards.Remove(existing);
        }
        if (_cards.Count >= MaximumCards) EvictOne();
        _seen[key] = (notice.ResetsAt is { } resets && resets > now ? resets : now).AddHours(6);
        if (_seen.Count > MaximumSeen) _seen.Remove(_seen.MinBy(pair => pair.Value).Key);
        var limit = new GlobalChatUsageLimit(notice.ResetsAt, agent.Provider, Utf8Text.Bounded(notice.Line, 300));
        _cards.Add(new Card(new GlobalChatAction(Guid.NewGuid(), workspaceId, surfaceId, place.WorkspaceTitle, place.SurfaceTitle, ContinueText, limit),
            agent, agent.Session, notice.Line));
        Changed?.Invoke();
    }

    /// <summary>Drops the oldest offer; a scheduled resume goes only when every card is scheduled, and the chat says it
    /// was cancelled.</summary>
    private void EvictOne()
    {
        var card = _cards.FirstOrDefault(card => card.Action.UsageLimit?.ResumeAt is null) ?? _cards[0];
        _cards.Remove(card);
        PersistResumes();
        if (card.Timer is not { } timer) return;
        timer.Dispose();
        var action = card.Action;
        Outcome?.Invoke(string.Format(GlobalChatText.Get("GlobalLimitEvicted", "I cancelled the resume for {0} in {1}: too many agents are waiting on usage limits."),
            action.SurfaceTitle, action.WorkspaceTitle), action.WorkspaceId, action.SurfaceId);
    }

    /// <summary>Whether <paramref name="current"/> is the agent that hit the limit: the same process and session while the app
    /// ran, and after a restart the same provider and, when the hooks named one, the same session.</summary>
    private static bool MatchesExpectedAgent(Card card, GlobalUsageAgent? current)
    {
        if (card.Agent is { } expected) return current == expected;
        return current is not null && current.Provider == card.Action.UsageLimit?.Provider && (card.Session is not { Length: > 0 } session || current.Session == session);
    }

    /// <summary>The owner approved this hours ago, so everything is checked again now: the same agent process, its limit
    /// notice still the last thing it printed, and nothing on screen that Enter would choose instead of sending.</summary>
    private void Fire(Guid id)
    {
        if (_cards.FirstOrDefault(card => card.Action.Id == id) is not { } card) return;
        _cards.Remove(card);
        PersistResumes();
        Changed?.Invoke();
        var action = card.Action;
        string text;
        if (_access.Place(action.WorkspaceId, action.SurfaceId) is { } place)
        {
            var screen = _access.Screen(action.WorkspaceId, action.SurfaceId);
            string Say(string key, string fallback) => string.Format(GlobalChatText.Get(key, fallback), place.SurfaceTitle, place.WorkspaceTitle);
            if (card.WorkedSince || place.Working)
                text = Say("GlobalLimitSkippedWorking", "{0} in {1} was already working again, so I didn’t resume it.");
            else if (!MatchesExpectedAgent(card, _access.Agent(action.WorkspaceId, action.SurfaceId)))
                text = Say("GlobalLimitSkippedAgent", "I didn’t resume {0} in {1}: a different agent is running there now.");
            else if (screen is not null && UsageLimitNotice.Find(screen, _now(), _zone)?.Line != card.Notice)
                text = Say("GlobalLimitSkippedNotice", "I didn’t resume {0} in {1}: its limit notice is gone.");
            else if (screen is not null && !UsageLimitNotice.BlocksTyping(screen)
                && _access.Prepare(action.WorkspaceId, action.SurfaceId, ContinueText) is { } prepared && _access.Deliver(prepared))
                text = Say("GlobalLimitResumed", "Its usage limit reset, so I told {0} in {1} to continue.");
            else
                text = Say("GlobalLimitSkippedBusy", "I didn’t resume {0} in {1}: it wasn’t waiting for a message.");
        }
        else
            text = string.Format(GlobalChatText.Get("GlobalLimitSkippedClosed", "I didn’t resume {0} in {1}: its terminal is closed."), action.SurfaceTitle, action.WorkspaceTitle);
        Outcome?.Invoke(text, action.WorkspaceId, action.SurfaceId);
    }
}
