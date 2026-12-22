namespace Programa;

/// <summary>What a row of the Waiting for You section shows under its gate.</summary>
internal abstract record WaitingGateStage
{
    private WaitingGateStage() { }

    /// <summary>The gate waits: Approve, Request Changes, Hold.</summary>
    internal sealed record Deciding : WaitingGateStage;
    /// <summary>The person is writing what should change; <paramref name="Refused"/> is why it cannot be sent as it is.</summary>
    internal sealed record Writing(string Draft, FeedbackProblem? Refused = null) : WaitingGateStage;
    /// <summary>Changes were requested, but the feedback was typed nowhere.</summary>
    internal sealed record NotDelivered(string Feedback, ApprovalGateDelivery Reason) : WaitingGateStage;
    /// <summary>Someone or something else settled the gate while the person was on its row, or writing <paramref name="Draft"/>;
    /// no <paramref name="State"/> when the store dropped the gate.</summary>
    internal sealed record SettledElsewhere(ApprovalGateState? State, string? Draft = null) : WaitingGateStage;

    /// <summary>The gate is settled: the row only says what happened, until it is dismissed.</summary>
    internal bool IsNotice => this is NotDelivered or SettledElsewhere;
}

/// <summary>Why feedback cannot be sent whole.</summary>
internal enum FeedbackProblem { Blank, TooLong }

internal sealed record WaitingGateRow(ApprovalGate Gate, string WorkspaceTitle, WaitingGateStage Stage);

/// <summary>The rows of the Waiting for You section, shared by every window: the pending gates of the open workspaces, newest
/// first, private workspaces included as in the notifications list below it. A decision made here is recorded as the desktop's.
/// A gate settled anywhere else leaves the list, unless the person is on its row, which then says how it was settled. What a
/// person writes survives closing the panel. Runs on the UI thread, as the store does.</summary>
internal sealed class WaitingGates
{
    private readonly ApprovalGateStore _store;
    private readonly Func<IReadOnlyDictionary<Guid, string>> _openWorkspaces;
    /// <summary>Every row that is not simply waiting for a decision, with its gate: a notice outlives the gate in the store.</summary>
    private readonly Dictionary<Guid, (ApprovalGate Gate, WaitingGateStage Stage)> _stages = [];

    /// <param name="openWorkspaces">Every window's open workspaces with their titles.</param>
    internal WaitingGates(ApprovalGateStore store, Func<IReadOnlyDictionary<Guid, string>> openWorkspaces)
    {
        _store = store;
        _openWorkspaces = openWorkspaces;
        _store.Changed += OnStoreChanged;
    }

    /// <summary>Raised after the rows may have changed.</summary>
    internal event Action? Changed;

    /// <summary>The gate whose row has the person's focus, asked when the store changes.</summary>
    internal Func<Guid?> Attended { get; set; } = () => null;

    internal IReadOnlyList<WaitingGateRow> Rows()
    {
        var open = _openWorkspaces();
        var waiting = _store.List(includePrivate: true, stateKind: new ApprovalGateState.Pending().WireKind, limit: ApprovalGateStore.MaxEntries)
            .Select(gate => (Gate: gate, Stage: StageOf(gate.Id) ?? new WaitingGateStage.Deciding()));
        return [.. waiting.Concat(_stages.Values.Where(item => item.Stage.IsNotice))
            .Where(item => open.ContainsKey(item.Gate.WorkspaceId))
            .OrderByDescending(item => item.Gate.CreatedAt)
            .Select(item => new WaitingGateRow(item.Gate, open[item.Gate.WorkspaceId], item.Stage))];
    }

    /// <summary>Why this feedback cannot be sent whole, or null when it can. The terminal gets at most
    /// <see cref="ApprovalGateStore.MaxDeliveredFeedbackBytes"/> bytes: about 1130 Japanese characters.</summary>
    internal static FeedbackProblem? Problem(string feedback)
    {
        var typed = ApprovalGateStore.SanitizeForSurfaceDelivery(feedback, int.MaxValue);
        return typed.Length == 0 ? FeedbackProblem.Blank : Utf8Text.Bytes(typed) > ApprovalGateStore.MaxDeliveredFeedbackBytes ? FeedbackProblem.TooLong : null;
    }

    internal void Approve(Guid id) => Settle(id, new ApprovalGateOutcome.Approve());

    internal void Hold(Guid id) => Settle(id, new ApprovalGateOutcome.Hold());

    /// <summary>Settles the gate as changes requested and types the feedback into its terminal. Blank feedback, and feedback
    /// too long to type whole, is refused and stays in the row.</summary>
    internal void RequestChanges(Guid id, string feedback)
    {
        // A text box breaks lines with a carriage return, which a terminal message drops.
        feedback = feedback.ReplaceLineEndings("\n");
        if (Problem(feedback) is { } problem) Show(id, new WaitingGateStage.Writing(feedback, problem));
        else Settle(id, new ApprovalGateOutcome.ChangesRequested(feedback));
    }

    internal void StartWriting(Guid id) => Show(id, new WaitingGateStage.Writing(""));

    /// <summary>Keeps what the person wrote so far; the row already shows it. Returns what to say about it: at once when it is too
    /// long, but that it is blank only after they tried to send it.</summary>
    internal FeedbackProblem? KeepDraft(Guid id, string draft)
    {
        if (!_stages.TryGetValue(id, out var kept) || kept.Stage is not WaitingGateStage.Writing writing) return null;
        draft = draft.ReplaceLineEndings("\n");
        var problem = Problem(draft);
        if (problem == FeedbackProblem.Blank && writing.Refused != FeedbackProblem.Blank) problem = null;
        _stages[id] = (kept.Gate, new WaitingGateStage.Writing(draft, problem));
        return problem;
    }

    /// <summary>Stops writing, or puts a notice away.</summary>
    internal void Dismiss(Guid id) => Show(id, null);

    /// <summary>A workspace opened, closed or was renamed: its gates come, go or read differently.</summary>
    internal void WorkspacesChanged() => Changed?.Invoke();

    /// <summary>The panel closed: how others settled a gate has been read. What the person wrote stays until they dismiss it.</summary>
    internal void PanelClosed()
    {
        Attended = () => null;
        foreach (var id in _stages.Where(item => item.Value.Stage is WaitingGateStage.SettledElsewhere { Draft: null }).Select(item => item.Key).ToList()) _stages.Remove(id);
    }

    private WaitingGateStage? StageOf(Guid id) => _stages.TryGetValue(id, out var kept) ? kept.Stage : null;

    private void Show(Guid id, WaitingGateStage? stage)
    {
        if (stage is not null && (_stages.TryGetValue(id, out var kept) ? kept.Gate : _store.Gate(id)) is { } gate) _stages[id] = (gate, stage);
        else _stages.Remove(id);
        Changed?.Invoke();
    }

    private void Settle(Guid id, ApprovalGateOutcome outcome)
    {
        WaitingGateStage? after = null;
        var draft = (outcome as ApprovalGateOutcome.ChangesRequested)?.Feedback;
        // This decision is the person's own, so it is not reported back as someone else's.
        _store.Changed -= OnStoreChanged;
        try
        {
            var resolution = _store.Resolve(id, outcome, GlobalChatDecisionResolver.Desktop);
            if (draft is not null && resolution.Delivery != ApprovalGateDelivery.Delivered) after = new WaitingGateStage.NotDelivered(draft, resolution.Delivery);
        }
        catch (ApprovalGateException error) when (error.Error is ApprovalGateError.AlreadySettled or ApprovalGateError.NotFound)
        {
            after = new WaitingGateStage.SettledElsewhere(error.Current, draft);
        }
        finally { _store.Changed += OnStoreChanged; }
        Show(id, after);
    }

    private void OnStoreChanged()
    {
        var attended = Attended();
        foreach (var (id, kept) in _stages.ToList())
        {
            if (kept.Stage is not WaitingGateStage.Writing writing || _store.Gate(id) is { State.IsPending: true }) continue;
            var draft = Problem(writing.Draft) == FeedbackProblem.Blank ? null : writing.Draft;
            // Nothing written and nobody there: the row just goes.
            if (draft is null && id != attended) _stages.Remove(id);
            else _stages[id] = (kept.Gate, new WaitingGateStage.SettledElsewhere(_store.Gate(id)?.State, draft));
        }
        if (attended is { } focused && !_stages.ContainsKey(focused) && _store.Gate(focused) is { State.IsPending: false } settled)
            _stages[focused] = (settled, new WaitingGateStage.SettledElsewhere(settled.State));
        Changed?.Invoke();
    }
}
