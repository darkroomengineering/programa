namespace Programa;

/// <summary>What became of a card (macOS GlobalChatCardState). A settled card never shows live buttons again.</summary>
internal enum GlobalChatCardStatus { Pending, Answered, Replaced, Superseded, Closed, Shipped, Dismissed, Failed }

/// <summary>Why the owner's answer was not typed (macOS GlobalChatCardFailure).</summary>
internal enum GlobalChatCardFailure { TerminalClosed, AgentChanged, NotWaiting, PullRequestChanged, ChecksNotPassing, Unverified }

/// <summary>A card's state: <see cref="Choice"/> is the picked option when answered, <see cref="Failure"/> the reason when failed.</summary>
internal sealed record GlobalChatCardState(GlobalChatCardStatus Status, string? Choice = null, GlobalChatCardFailure? Failure = null)
{
    internal static readonly GlobalChatCardState Pending = new(GlobalChatCardStatus.Pending);
    internal bool IsPending => Status == GlobalChatCardStatus.Pending;
}

/// <summary>A decision an agent asked the owner through `programa ask` (macOS GlobalChatAsk). The chosen option is
/// typed into the agent's terminal as its reply.</summary>
internal sealed record GlobalChatAsk(Guid WorkspaceId, Guid SurfaceId, string WorkspaceTitle, string SurfaceTitle, GlobalChatProvider? Provider,
    string Question, IReadOnlyList<string> Options)
{
    internal const int MaximumOptions = 5;
}

/// <summary>One card in Ultra's transcript. The follow-up and task cards Windows keeps on its own are listed here too, so
/// a phone that reads the card list sees them.</summary>
internal sealed record GlobalChatCard(Guid Id, DateTimeOffset Date, GlobalChatCardState State,
    GlobalChatAsk? Ask = null, GlobalChatAction? FollowUp = null, GlobalChatTaskProposal? Task = null, GlobalChatShip? Ship = null)
{
    /// <summary>The terminal the card is about; a task has none.</summary>
    internal (Guid WorkspaceId, Guid SurfaceId)? Target =>
        Ask is { } ask ? (ask.WorkspaceId, ask.SurfaceId)
        : FollowUp is { } action ? (action.WorkspaceId, action.SurfaceId)
        : Ship is { } ship ? (ship.WorkspaceId, ship.SurfaceId)
        : null;
}

/// <summary>The terminal an ask binds to, as Ultra sees it: its agent and the session the hooks named, and its shell.</summary>
internal sealed record GlobalAskTarget(string WorkspaceTitle, string SurfaceTitle, GlobalChatProvider? Provider, string? Session, uint ShellPid);

/// <summary>Agents' asks, as macOS's GlobalChatCards keeps them: one open ask per terminal, bound to the agent session
/// that asked, at most 8 open across terminals and one a second from each terminal. With a <paramref name="store"/>,
/// cards of workspaces that are not private persist across restarts, and a card whose terminal or agent is gone by then
/// settles as superseded the way it does while running. Everything here runs on the UI thread.</summary>
internal sealed class GlobalChatAsks(Func<Guid, Guid, GlobalAskTarget?> target, Func<DateTimeOffset>? clock = null,
    GlobalChatPendingStateStore? store = null, Func<Guid, bool>? isPrivateWorkspace = null)
{
    internal static GlobalChatAsks Shared { get; } = new((workspace, surface) => MainWindow.GlobalAccess.Shared.AskTarget(workspace, surface),
        store: GlobalChatPendingStateStore.Shared, isPrivateWorkspace: workspace => MainWindow.GlobalAccess.Shared.IsPrivate(workspace));

    internal enum Opened { Opened, TooSoon, TooManyOpen }
    internal enum Choice { Sent, Settled, Stale }

    private sealed class Entry(GlobalChatCard card, string? session)
    {
        internal GlobalChatCard Card { get; set; } = card;
        internal string? Session { get; } = session;
        internal GlobalChatAsk Ask => Card.Ask!;
    }

    private const int MaximumOpen = 8, MaximumPerTerminal = 3, MaximumCards = 40;
    internal const int MaximumQuestionBytes = 1024, MaximumOptionBytes = 200;
    private static readonly TimeSpan Interval = TimeSpan.FromSeconds(1);

    /// <summary>Labels of Ultra's own buttons, in English and Japanese. An agent's option may not mimic one.</summary>
    private static readonly HashSet<string> ReservedLabels =
    [
        "ship", "hold", "allow", "deny", "send it", "start", "dismiss", "cancel", "don't send", "show me", "open workspace",
        "シップ", "保留", "許可", "拒否", "送信", "開始", "閉じる", "キャンセル", "送信しない", "見せて", "ワークスペースを開く",
    ];

    private readonly Func<DateTimeOffset> _now = clock ?? (() => DateTimeOffset.UtcNow);
    private readonly List<Entry> _entries = Restore(store, isPrivateWorkspace);
    private readonly Dictionary<Guid, DateTimeOffset> _lastAsks = [];

    /// <summary>Raised after any change, so the chat and the phone show it.</summary>
    internal event Action? Changed;

    private static bool IsAsk(GlobalChatCard card) => card.Ask is not null;

    /// <summary>The stored ask cards, less those of a workspace that has turned private since (which are dropped from the
    /// file too).</summary>
    private static List<Entry> Restore(GlobalChatPendingStateStore? store, Func<Guid, bool>? isPrivateWorkspace)
    {
        var stored = store?.LoadCards().Where(entry => IsAsk(entry.Card)).ToList() ?? [];
        var entries = stored.Where(entry => isPrivateWorkspace?.Invoke(entry.Card.Ask!.WorkspaceId) != true)
            .Select(entry => new Entry(entry.Card, entry.Session)).ToList();
        if (entries.Count != stored.Count) Save(store, entries, isPrivateWorkspace);
        Trim(entries);
        return entries;
    }

    private static void Save(GlobalChatPendingStateStore? store, List<Entry> entries, Func<Guid, bool>? isPrivateWorkspace) =>
        store?.SaveCards(entries.Select(entry => new GlobalChatPersistedCard(entry.Card, entry.Session)), IsAsk, isPrivateWorkspace);

    private void Persist() => Save(store, _entries, isPrivateWorkspace);

    /// <summary>The workspace turned private: its cards leave memory and the file at once.</summary>
    internal void PurgePrivateWorkspace(Guid workspaceId)
    {
        var removed = _entries.RemoveAll(entry => entry.Ask.WorkspaceId == workspaceId);
        store?.PurgeWorkspace(workspaceId);
        if (removed > 0) Changed?.Invoke();
    }

    internal IReadOnlyList<GlobalChatCard> Cards => _entries.Select(entry => entry.Card).ToList();

    internal GlobalChatCard? Card(Guid id) => _entries.FirstOrDefault(entry => entry.Card.Id == id)?.Card;

    /// <summary>Question and options as a card may show them, or null when they break a rule: the task proposals'
    /// invisible-character, leading-slash and layout checks; 2 to 5 distinct one-line options that start with a letter
    /// or digit, have no run of more than 3 spaces, and do not mimic one of Ultra's own buttons.</summary>
    internal static (string Question, List<string> Options)? Validated(string? question, IReadOnlyList<string>? options)
    {
        var text = (question ?? "").Trim();
        var choices = (options ?? []).Select(option => option.Trim(' ', '\t')).ToList();
        if (text.Length == 0 || Utf8Text.Bytes(text) > MaximumQuestionBytes || text.StartsWith('/')
            || text.EnumerateRunes().Any(rune => GlobalChatTasks.HidesText(rune) && rune.Value is not ('\n' or '\t')) || !GlobalChatTasks.ShowsWhole(text))
            return null;
        if (choices.Count is < 2 or > GlobalChatAsk.MaximumOptions || choices.Distinct(StringComparer.Ordinal).Count() != choices.Count) return null;
        foreach (var option in choices)
        {
            if (option.Length == 0 || Utf8Text.Bytes(option) > MaximumOptionBytes || !System.Text.Rune.IsLetterOrDigit(option.EnumerateRunes().First())
                || GlobalChatTasks.HidesAny(option) || SpaceRun(option) || IsReserved(option)) return null;
        }
        return (text, choices);
    }

    private static bool SpaceRun(string text)
    {
        var run = 0;
        foreach (var character in text)
        {
            run = char.IsWhiteSpace(character) ? run + 1 : 0;
            if (run > 3) return true;
        }
        return false;
    }

    private static bool IsReserved(string option) =>
        ReservedLabels.Contains(option.Replace('’', '\'').ToLowerInvariant().Trim().Trim(PunctuationAndSpace));

    private static readonly char[] PunctuationAndSpace = [.. Enumerable.Range(0x20, 0x60).Select(value => (char)value).Where(c => char.IsPunctuation(c) || c == ' '), '…', '。', '、', '！', '？'];

    /// <summary>Opens an ask card for an agent's terminal, replacing that terminal's open ask. Refused when the terminal
    /// asked less than a second ago or too many asks are open elsewhere.</summary>
    internal (Opened Result, Guid? Id) Open(string question, IReadOnlyList<string> options, Guid workspaceId, Guid surfaceId, GlobalAskTarget at)
    {
        var now = _now();
        foreach (var stale in _lastAsks.Where(pair => now - pair.Value >= Interval).Select(pair => pair.Key).ToList()) _lastAsks.Remove(stale);
        if (_lastAsks.ContainsKey(surfaceId)) return (Opened.TooSoon, null);
        SupersedeOrphans();
        bool FromTerminal(Entry entry) => entry.Ask.WorkspaceId == workspaceId && entry.Ask.SurfaceId == surfaceId;
        if (_entries.Count(entry => entry.Card.State.IsPending && !FromTerminal(entry)) >= MaximumOpen) return (Opened.TooManyOpen, null);
        _lastAsks[surfaceId] = now;
        foreach (var entry in _entries.Where(entry => entry.Card.State.IsPending && FromTerminal(entry))) Settle(entry, new(GlobalChatCardStatus.Replaced));
        var earlier = _entries.Where(FromTerminal).ToList();
        foreach (var dropped in earlier.Take(Math.Max(0, earlier.Count - (MaximumPerTerminal - 1)))) _entries.Remove(dropped);
        var card = new GlobalChatCard(Guid.NewGuid(), now, GlobalChatCardState.Pending,
            Ask: new GlobalChatAsk(workspaceId, surfaceId, at.WorkspaceTitle, at.SurfaceTitle, at.Provider, question, [.. options]));
        _entries.Add(new Entry(card, at.Session));
        Trim(_entries);
        Persist();
        Changed?.Invoke();
        return (Opened.Opened, card.Id);
    }

    /// <summary>The agent withdrew its question. Only the terminal that asked can close it. The card's state afterwards,
    /// or null when no such ask came from that terminal.</summary>
    internal GlobalChatCardState? Close(Guid id, Guid workspaceId, Guid surfaceId)
    {
        if (_entries.FirstOrDefault(entry => entry.Card.Id == id) is not { } entry || entry.Ask.WorkspaceId != workspaceId || entry.Ask.SurfaceId != surfaceId) return null;
        Settle(entry, new(GlobalChatCardStatus.Closed));
        return entry.Card.State;
    }

    internal bool Dismiss(Guid id) =>
        _entries.FirstOrDefault(entry => entry.Card.Id == id) is { } entry && Settle(entry, new(GlobalChatCardStatus.Dismissed));

    /// <summary>The terminal's open ask no longer applies: its agent started a new turn, so it got its next message some
    /// other way, or its session ended.</summary>
    internal void Supersede(Guid workspaceId, Guid surfaceId)
    {
        foreach (var entry in _entries.Where(entry => entry.Card.State.IsPending && entry.Ask.WorkspaceId == workspaceId && entry.Ask.SurfaceId == surfaceId).ToList())
            Settle(entry, new(GlobalChatCardStatus.Superseded));
    }

    /// <summary>Settles open asks whose agent is gone: the terminal closed or turned private, or another session runs
    /// there now.</summary>
    internal void SupersedeOrphans()
    {
        foreach (var entry in _entries.Where(entry => entry.Card.State.IsPending).ToList())
            if (target(entry.Ask.WorkspaceId, entry.Ask.SurfaceId) is not { Session: { } current } || current != entry.Session)
                Settle(entry, new(GlobalChatCardStatus.Superseded));
    }

    /// <summary>The owner picked an option. It is typed only into the same terminal, to the same agent session, while
    /// that agent waits at its prompt; otherwise the card says why it was not sent. <paramref name="sent"/> is what was typed.</summary>
    internal Choice Choose(Guid id, int option, Func<Guid, Guid, string, GlobalChatAction?> prepare, Func<GlobalChatAction, bool> deliver, out GlobalChatAction? sent)
    {
        sent = null;
        if (_entries.FirstOrDefault(entry => entry.Card.Id == id) is not { Card.State.IsPending: true } entry || option < 0 || option >= entry.Ask.Options.Count) return Choice.Stale;
        var ask = entry.Ask;
        Choice Reject(GlobalChatCardFailure failure)
        {
            Settle(entry, new(GlobalChatCardStatus.Failed, Failure: failure));
            return Choice.Settled;
        }
        if (target(ask.WorkspaceId, ask.SurfaceId) is not { } current) return Reject(GlobalChatCardFailure.TerminalClosed);
        if (current.Session is null || current.Session != entry.Session) return Reject(GlobalChatCardFailure.AgentChanged);
        if (prepare(ask.WorkspaceId, ask.SurfaceId, ask.Options[option]) is not { } action || !deliver(action)) return Reject(GlobalChatCardFailure.NotWaiting);
        Settle(entry, new(GlobalChatCardStatus.Answered, ask.Options[option]));
        sent = action;
        return Choice.Sent;
    }

    /// <summary>What a settled ask card says became of it (macOS global.card.*).</summary>
    internal static string Outcome(GlobalChatCardState state) => state.Status switch
    {
        GlobalChatCardStatus.Answered => string.Format(GlobalChatText.Get("GlobalCardAnswered", "You answered “{0}”."), state.Choice),
        GlobalChatCardStatus.Replaced => GlobalChatText.Get("GlobalCardReplaced", "The agent asked again below."),
        GlobalChatCardStatus.Superseded => GlobalChatText.Get("GlobalCardAskSuperseded", "This question no longer applies: the agent moved on or its terminal closed."),
        GlobalChatCardStatus.Closed => GlobalChatText.Get("GlobalCardAskClosed", "The agent closed this question."),
        GlobalChatCardStatus.Dismissed => GlobalChatText.Get("GlobalCardDismissed", "Dismissed."),
        GlobalChatCardStatus.Failed => state.Failure switch
        {
            GlobalChatCardFailure.TerminalClosed => GlobalChatText.Get("GlobalCardFailedTerminalClosed", "Not sent: the terminal closed."),
            GlobalChatCardFailure.AgentChanged => GlobalChatText.Get("GlobalCardFailedAgentChanged", "Not sent: a different agent runs in that terminal now."),
            _ => GlobalChatText.Get("GlobalCardFailedNotWaiting", "Not sent: the agent wasn’t waiting at its prompt."),
        },
        _ => "",
    };

    private bool Settle(Entry entry, GlobalChatCardState next)
    {
        if (!entry.Card.State.IsPending || next.IsPending) return false;
        entry.Card = entry.Card with { State = next };
        Persist();
        Changed?.Invoke();
        return true;
    }

    /// <summary>Drops the oldest settled cards past the count. Open cards are never dropped.</summary>
    private static void Trim(List<Entry> entries)
    {
        while (entries.Count > MaximumCards && entries.FindIndex(entry => !entry.Card.State.IsPending) is var index and >= 0) entries.RemoveAt(index);
    }
}
