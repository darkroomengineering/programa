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
/// reset Programa types a short continue message into it and says so in the chat. Cards and schedules live in memory
/// only: a restart drops them rather than resuming late. Everything here runs on the UI thread.</summary>
internal sealed class GlobalChatUsageLimits(IGlobalUsageAccess access, IGlobalChatScheduler scheduler, Func<DateTimeOffset>? clock = null, TimeZoneInfo? timeZone = null)
{
    private sealed class Card(GlobalChatAction action, GlobalUsageAgent agent, string notice)
    {
        internal GlobalChatAction Action { get; set; } = action;
        internal GlobalUsageAgent Agent { get; } = agent;
        internal string Notice { get; } = notice;
        internal IDisposable? Timer { get; set; }
        /// <summary>The agent reported work after the card appeared, so it is no longer stopped at the limit.</summary>
        internal bool WorkedSince { get; set; }
    }

    internal const string ContinueText = "continue";
    private const int MaximumCards = 16, MaximumSeen = 64;
    private static readonly TimeSpan ScanDelay = TimeSpan.FromMilliseconds(1500), Nap = TimeSpan.FromSeconds(60);

    private readonly Func<DateTimeOffset> _now = clock ?? (() => DateTimeOffset.UtcNow);
    private readonly TimeZoneInfo _zone = timeZone ?? TimeZoneInfo.Local;
    private readonly List<Card> _cards = [];
    /// <summary>Terminals waiting to be read, and whether a hook reported a usage-limit stop for each.</summary>
    private readonly Dictionary<(Guid, Guid), bool> _pendingScans = [];
    /// <summary>Notices already offered, by terminal and line, with when they stop counting.</summary>
    private readonly Dictionary<string, DateTimeOffset> _seen = new(StringComparer.Ordinal);

    /// <summary>Raised after any change to the cards.</summary>
    internal event Action? Changed;

    /// <summary>What happened to a scheduled resume, for the chat: the text and its terminal.</summary>
    internal event Action<string, Guid, Guid>? Outcome;

    internal IReadOnlyList<GlobalChatAction> Actions => _cards.Select(card => card.Action).ToList();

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
        scheduler.After(ScanDelay, () => Scan(workspaceId, surfaceId));
    }

    /// <summary>Schedules the resume. Null when <paramref name="id"/> is not a usage-limit card; false when it cannot
    /// be resumed.</summary>
    internal bool? Resume(Guid id)
    {
        if (_cards.FirstOrDefault(card => card.Action.Id == id) is not { } card) return null;
        if (card.Action.UsageLimit is not { ResetsAt: { } resetsAt } limit) return false;
        if (limit.ResumeAt is not null) return true;
        var now = _now();
        var deadline = resetsAt.AddSeconds(60) > now.AddSeconds(5) ? resetsAt.AddSeconds(60) : now.AddSeconds(5);
        card.Action = card.Action with { UsageLimit = limit with { ResumeAt = deadline } };
        Arm(card, deadline);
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
        card.Timer = scheduler.After(remaining < Nap ? remaining : Nap, () =>
        {
            if (_cards.Contains(card)) Arm(card, deadline);
        });
    }

    internal void Dismiss(Guid id)
    {
        if (_cards.FirstOrDefault(card => card.Action.Id == id) is not { } card) return;
        _cards.Remove(card);
        card.Timer?.Dispose();
        Changed?.Invoke();
    }

    private void Scan(Guid workspaceId, Guid surfaceId)
    {
        var reportedUsageLimit = _pendingScans.Remove((workspaceId, surfaceId), out var reported) && reported;
        var now = _now();
        // Claude Code reports a limit through its StopFailure hook (`error: rate_limit`), so its screen counts only
        // then; Codex has no such hook, so any of its turn ends does.
        if (access.Place(workspaceId, surfaceId) is not { Working: false } place || access.Agent(workspaceId, surfaceId) is not { } agent
            || (agent.Provider == GlobalChatProvider.Claude && !reportedUsageLimit)
            || access.Screen(workspaceId, surfaceId) is not { } screen || UsageLimitNotice.Find(screen, now, _zone) is not { } notice) return;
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
            agent, notice.Line));
        Changed?.Invoke();
    }

    /// <summary>Drops the oldest offer; a scheduled resume goes only when every card is scheduled, and the chat says it
    /// was cancelled.</summary>
    private void EvictOne()
    {
        var card = _cards.FirstOrDefault(card => card.Action.UsageLimit?.ResumeAt is null) ?? _cards[0];
        _cards.Remove(card);
        if (card.Timer is not { } timer) return;
        timer.Dispose();
        var action = card.Action;
        Outcome?.Invoke(string.Format(GlobalChatText.Get("GlobalLimitEvicted", "I cancelled the resume for {0} in {1}: too many agents are waiting on usage limits."),
            action.SurfaceTitle, action.WorkspaceTitle), action.WorkspaceId, action.SurfaceId);
    }

    /// <summary>The owner approved this hours ago, so everything is checked again now: the same agent process, its limit
    /// notice still the last thing it printed, and nothing on screen that Enter would choose instead of sending.</summary>
    private void Fire(Guid id)
    {
        if (_cards.FirstOrDefault(card => card.Action.Id == id) is not { } card) return;
        _cards.Remove(card);
        Changed?.Invoke();
        var action = card.Action;
        string text;
        if (access.Place(action.WorkspaceId, action.SurfaceId) is { } place)
        {
            var screen = access.Screen(action.WorkspaceId, action.SurfaceId);
            string Say(string key, string fallback) => string.Format(GlobalChatText.Get(key, fallback), place.SurfaceTitle, place.WorkspaceTitle);
            if (card.WorkedSince || place.Working)
                text = Say("GlobalLimitSkippedWorking", "{0} in {1} was already working again, so I didn’t resume it.");
            else if (access.Agent(action.WorkspaceId, action.SurfaceId) != card.Agent)
                text = Say("GlobalLimitSkippedAgent", "I didn’t resume {0} in {1}: a different agent is running there now.");
            else if (screen is not null && UsageLimitNotice.Find(screen, _now(), _zone)?.Line != card.Notice)
                text = Say("GlobalLimitSkippedNotice", "I didn’t resume {0} in {1}: its limit notice is gone.");
            else if (screen is not null && !UsageLimitNotice.BlocksTyping(screen)
                && access.Prepare(action.WorkspaceId, action.SurfaceId, ContinueText) is { } prepared && access.Deliver(prepared))
                text = Say("GlobalLimitResumed", "Its usage limit reset, so I told {0} in {1} to continue.");
            else
                text = Say("GlobalLimitSkippedBusy", "I didn’t resume {0} in {1}: it wasn’t waiting for a message.");
        }
        else
            text = string.Format(GlobalChatText.Get("GlobalLimitSkippedClosed", "I didn’t resume {0} in {1}: its terminal is closed."), action.SurfaceTitle, action.WorkspaceTitle);
        Outcome?.Invoke(text, action.WorkspaceId, action.SurfaceId);
    }
}
