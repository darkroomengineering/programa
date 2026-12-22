namespace Programa;

/// <summary>What a row of the Waiting for You section shows under its gate.</summary>
internal abstract record WaitingGateStage
{
    private WaitingGateStage() { }

    /// <summary>The gate waits: Approve, Request Changes, Hold.</summary>
    internal sealed record Deciding : WaitingGateStage;
    /// <summary>The person is writing what should change; <paramref name="Refused"/> once they sent it blank.</summary>
    internal sealed record Writing(string Draft, bool Refused = false) : WaitingGateStage;
    /// <summary>Changes were requested, but the feedback was typed nowhere.</summary>
    internal sealed record NotDelivered(string Feedback, ApprovalGateDelivery Reason) : WaitingGateStage;
    /// <summary>Someone or something else settled the gate while the person was on its row, or writing <paramref name="Draft"/>.</summary>
    internal sealed record SettledElsewhere(ApprovalGateState State, string? Draft = null) : WaitingGateStage;

    /// <summary>The gate is settled: the row only says what happened, until it is dismissed.</summary>
    internal bool IsNotice => this is NotDelivered or SettledElsewhere;
}

internal sealed record WaitingGateRow(ApprovalGate Gate, string WorkspaceTitle, WaitingGateStage Stage);

/// <summary>The rows of the Waiting for You section, shared by every window: the pending gates of the open workspaces, newest
/// first, private workspaces included as in the notifications list below it. A decision made here is recorded as the desktop's.
/// A gate settled anywhere else leaves the list, unless the person is on its row, which then says how it was settled. What a
/// person writes survives closing the panel. Runs on the UI thread, as the store does.</summary>
internal sealed class WaitingGates
{
    private readonly ApprovalGateStore _store;
    private readonly Func<IReadOnlyDictionary<Guid, string>> _openWorkspaces;
    /// <summary>Every row that is not simply waiting for a decision.</summary>
    private readonly Dictionary<Guid, WaitingGateStage> _stages = [];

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
        var rows = new List<WaitingGateRow>();
        foreach (var gate in _store.List(includePrivate: true, limit: ApprovalGateStore.MaxEntries))
        {
            var stage = _stages.GetValueOrDefault(gate.Id) ?? new WaitingGateStage.Deciding();
            if (gate.State.IsPending == stage.IsNotice || !open.TryGetValue(gate.WorkspaceId, out var title)) continue;
            rows.Add(new WaitingGateRow(gate, title, stage));
        }
        return rows;
    }

    internal void Approve(Guid id) => Settle(id, new ApprovalGateOutcome.Approve());

    internal void Hold(Guid id) => Settle(id, new ApprovalGateOutcome.Hold());

    /// <summary>Settles the gate as changes requested and types the feedback into its terminal. Blank feedback is refused.</summary>
    internal void RequestChanges(Guid id, string feedback)
    {
        if (string.IsNullOrWhiteSpace(feedback)) Show(id, new WaitingGateStage.Writing(feedback, Refused: true));
        else Settle(id, new ApprovalGateOutcome.ChangesRequested(feedback));
    }

    internal void StartWriting(Guid id) => Show(id, new WaitingGateStage.Writing(""));

    /// <summary>Keeps what the person wrote so far; the row already shows it.</summary>
    internal void KeepDraft(Guid id, string draft)
    {
        if (_stages.GetValueOrDefault(id) is WaitingGateStage.Writing writing) _stages[id] = new WaitingGateStage.Writing(draft, writing.Refused && string.IsNullOrWhiteSpace(draft));
    }

    /// <summary>Stops writing, or puts a notice away.</summary>
    internal void Dismiss(Guid id) => Show(id, null);

    /// <summary>A workspace opened, closed or was renamed: its gates come, go or read differently.</summary>
    internal void WorkspacesChanged() => Changed?.Invoke();

    /// <summary>The panel closed: what others settled has been read. Undelivered feedback stays until it is dismissed.</summary>
    internal void PanelClosed()
    {
        Attended = () => null;
        foreach (var id in _stages.Where(item => item.Value is WaitingGateStage.SettledElsewhere).Select(item => item.Key).ToList()) _stages.Remove(id);
    }

    private void Show(Guid id, WaitingGateStage? stage)
    {
        if (stage is null) _stages.Remove(id);
        else _stages[id] = stage;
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
            if (resolution is { Gate.State.RequestedFeedback: { } feedback, Delivery: not ApprovalGateDelivery.Delivered })
                after = new WaitingGateStage.NotDelivered(feedback, resolution.Delivery);
        }
        catch (ApprovalGateException error) when (error.Current is { } settled) { after = new WaitingGateStage.SettledElsewhere(settled, draft); }
        // The gate is gone: so is its row.
        catch (ApprovalGateException error) when (error.Error == ApprovalGateError.NotFound) { }
        finally { _store.Changed += OnStoreChanged; }
        Show(id, after);
    }

    private void OnStoreChanged()
    {
        var watched = _stages.Where(item => item.Value is WaitingGateStage.Writing).Select(item => item.Key).ToList();
        if (Attended() is { } attended && !_stages.ContainsKey(attended)) watched.Add(attended);
        foreach (var id in watched)
            if (_store.Gate(id) is { State.IsPending: false } settled) _stages[id] = new WaitingGateStage.SettledElsewhere(settled.State, (_stages.GetValueOrDefault(id) as WaitingGateStage.Writing)?.Draft);
        foreach (var id in _stages.Keys.Where(id => _store.Gate(id) is null).ToList()) _stages.Remove(id);
        Changed?.Invoke();
    }
}
