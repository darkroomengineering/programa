using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Programa;

/// <summary>Where a gate stands. Only a pending gate settles, and a settled gate never reopens: every move goes through
/// <see cref="Transition"/>. Each state carries its own data.</summary>
internal abstract record ApprovalGateState
{
    private ApprovalGateState() { }

    internal sealed record Pending : ApprovalGateState;
    internal sealed record Approved(string? Note) : ApprovalGateState;
    internal sealed record ChangesRequested(string Feedback) : ApprovalGateState;
    internal sealed record Held : ApprovalGateState;
    internal sealed record Superseded : ApprovalGateState;

    internal bool IsPending => this is Pending;

    internal bool IsSettled => !IsPending;

    internal string WireKind => this switch
    {
        Pending => "pending",
        Approved => "approved",
        ChangesRequested => "changes_requested",
        Held => "held",
        _ => "superseded",
    };

    /// <summary>The approval's note, when this is an approval that has one.</summary>
    internal string? ApprovedNote => (this as Approved)?.Note;

    /// <summary>The feedback, when this is changes requested.</summary>
    internal string? RequestedFeedback => (this as ChangesRequested)?.Feedback;

    /// <summary>The state after moving to <paramref name="next"/>, or null when that is not allowed: only a pending gate settles;
    /// approval keeps its note trimmed (none when blank); changes requested needs feedback that is not blank.</summary>
    internal ApprovalGateState? Transition(ApprovalGateState next)
    {
        if (!IsPending) return null;
        switch (next)
        {
            case Approved approved:
                var note = approved.Note?.Trim();
                return new Approved(string.IsNullOrEmpty(note) ? null : note);
            case ChangesRequested requested:
                var feedback = requested.Feedback.Trim();
                return feedback.Length == 0 ? null : new ChangesRequested(feedback);
            case Held or Superseded:
                return next;
            default:
                return null;
        }
    }
}

/// <summary>A milestone approval gate: a title and summary, the proof receipts behind them and what the owner decided.
/// The proof verdict is always rolled up from the receipts, so it cannot disagree with them.</summary>
internal sealed record ApprovalGate(Guid Id, Guid WorkspaceId, Guid? SurfaceId, string Title, string Summary,
    IReadOnlyList<UltronProofReceipt> Receipts, string? DiffSummary, string? PrLabel, ApprovalGateState State, DateTimeOffset CreatedAt,
    DateTimeOffset? ResolvedAt, GlobalChatDecisionResolver? ResolvedBy, string? WorkspaceTitle, string? SurfaceTitle)
{
    internal UltronProofVerdict ProofVerdict => UltronProofReceipt.Rollup(Receipts);

    /// <summary>This gate settled to <paramref name="next"/>, or null when its state may not move there.</summary>
    internal ApprovalGate? Transitioning(ApprovalGateState next, GlobalChatDecisionResolver resolvedBy, DateTimeOffset at) =>
        State.Transition(next) is { } settled ? this with { State = settled, ResolvedAt = at, ResolvedBy = resolvedBy } : null;
}

/// <summary>How the owner resolves a pending gate.</summary>
internal abstract record ApprovalGateOutcome
{
    private ApprovalGateOutcome() { }

    /// <summary>Records the approval, and types a confirmation into the waiting terminal when asked.</summary>
    internal sealed record Approve(string? Note = null, bool DeliverConfirmation = false) : ApprovalGateOutcome;
    /// <summary>Needs feedback that is not blank, and types it into the waiting terminal, never into a sign-in or a busy turn.</summary>
    internal sealed record ChangesRequested(string Feedback) : ApprovalGateOutcome;
    /// <summary>Holds the gate and types nothing.</summary>
    internal sealed record Hold : ApprovalGateOutcome;
}

internal enum ApprovalGateDelivery
{
    NotRequested, Delivered, SkippedNoSurface, SkippedPrivateWorkspace, SkippedAuthPrompt, SkippedBusyOrNotWaiting, SkippedInvalidInput, SkippedDeliveryFailed,
}

internal static class ApprovalGateNames
{
    internal static string Raw(this ApprovalGateDelivery delivery) => delivery switch
    {
        ApprovalGateDelivery.Delivered => "delivered",
        ApprovalGateDelivery.SkippedNoSurface => "skipped_no_surface",
        ApprovalGateDelivery.SkippedPrivateWorkspace => "skipped_private_workspace",
        ApprovalGateDelivery.SkippedAuthPrompt => "skipped_auth_prompt",
        ApprovalGateDelivery.SkippedBusyOrNotWaiting => "skipped_busy_or_not_waiting",
        ApprovalGateDelivery.SkippedInvalidInput => "skipped_invalid_input",
        ApprovalGateDelivery.SkippedDeliveryFailed => "skipped_delivery_failed",
        _ => "not_requested",
    };
}

internal sealed record ApprovalGateResolution(ApprovalGate Gate, ApprovalGateDelivery Delivery, string? DeliveredMessage);

internal enum ApprovalGateError { NotFound, AlreadySettled, EmptyFeedback, InvalidTitle, InvalidSummary, InvalidTransition }

/// <summary>Why a gate could not open or settle. <see cref="Current"/> is the settled state, for AlreadySettled.</summary>
internal sealed class ApprovalGateException(ApprovalGateError error, ApprovalGateState? current = null) : Exception(error.ToString())
{
    internal ApprovalGateError Error { get; } = error;
    internal ApprovalGateState? Current { get; } = current;
}

/// <summary>Structured milestone approval gates, as macOS's WorkspaceApprovalGateStore, newest first and 200 at most (the
/// oldest settled gates go first). Kept in approval-gates.json, written whole and atomically; a private workspace's gates stay
/// in memory only, are left out of the file, and never reach the decision history. Every settling is recorded there with who
/// settled it. Delivery types into a terminal only through <see cref="_deliver"/>, which refuses a sign-in, a busy turn and
/// typed text. Runs on the UI thread, like the terminals it types into.</summary>
internal sealed class ApprovalGateStore
{
    internal const int MaxEntries = 200, MaxReceiptsPerGate = 32;
    /// <summary>Feedback past this many UTF-8 bytes is cut before it is typed into the terminal.</summary>
    internal const int MaxDeliveredFeedbackBytes = 3400;

    private sealed class ReceiptWire
    {
        [JsonPropertyName("id")] public string? Id { get; set; }
        [JsonPropertyName("kind")] public string? Kind { get; set; }
        [JsonPropertyName("verdict")] public string? Verdict { get; set; }
        [JsonPropertyName("summary")] public string? Summary { get; set; }
        [JsonPropertyName("command")] public string? Command { get; set; }
        [JsonPropertyName("exitCode")] public int? ExitCode { get; set; }
        [JsonPropertyName("artifactPath")] public string? ArtifactPath { get; set; }
        [JsonPropertyName("recordedAt")] public string? RecordedAt { get; set; }
    }

    private sealed class StateWire
    {
        [JsonPropertyName("kind")] public string? Kind { get; set; }
        [JsonPropertyName("note")] public string? Note { get; set; }
        [JsonPropertyName("feedback")] public string? Feedback { get; set; }
    }

    private sealed class GateWire
    {
        [JsonPropertyName("id")] public string? Id { get; set; }
        [JsonPropertyName("workspaceID")] public string? WorkspaceId { get; set; }
        [JsonPropertyName("surfaceID")] public string? SurfaceId { get; set; }
        [JsonPropertyName("title")] public string? Title { get; set; }
        [JsonPropertyName("summary")] public string? Summary { get; set; }
        [JsonPropertyName("receipts")] public List<ReceiptWire>? Receipts { get; set; }
        [JsonPropertyName("diffSummary")] public string? DiffSummary { get; set; }
        [JsonPropertyName("prLabel")] public string? PrLabel { get; set; }
        [JsonPropertyName("state")] public StateWire? State { get; set; }
        [JsonPropertyName("createdAt")] public string? CreatedAt { get; set; }
        [JsonPropertyName("resolvedAt")] public string? ResolvedAt { get; set; }
        [JsonPropertyName("resolvedBy")] public string? ResolvedBy { get; set; }
        [JsonPropertyName("workspaceTitle")] public string? WorkspaceTitle { get; set; }
        [JsonPropertyName("surfaceTitle")] public string? SurfaceTitle { get; set; }
    }

    private readonly string _path;
    private readonly int _maximum;
    private readonly GlobalChatDecisionHistoryStore _history;
    private readonly Func<Guid, bool> _isPrivate;
    private readonly Func<Guid, Guid, string, ApprovalGateDelivery> _deliver;
    private List<ApprovalGate> _gates = [];

    /// <summary>Raised on the UI thread after a gate opened or settled, whoever did it, once what it types has been typed.</summary>
    internal event Action? Changed;

    /// <param name="isPrivate">Whether a workspace is hidden from Ultra (Sign In workspaces).</param>
    /// <param name="deliver">Types a message into a terminal (workspace, surface, text) if it may, and says what happened.</param>
    internal ApprovalGateStore(string path, GlobalChatDecisionHistoryStore history, Func<Guid, bool> isPrivate,
        Func<Guid, Guid, string, ApprovalGateDelivery> deliver, int maximumEntries = MaxEntries)
    {
        _path = path;
        _maximum = Math.Max(1, maximumEntries);
        _history = history;
        _isPrivate = isPrivate;
        _deliver = deliver;
        Load();
    }

    /// <summary>Opens a pending gate, first superseding the workspace's pending gates (those of the same surface when
    /// <paramref name="surfaceId"/> is given) when asked.</summary>
    internal ApprovalGate Open(Guid workspaceId, string title, string summary, Guid? surfaceId = null, IReadOnlyList<UltronProofReceipt>? receipts = null,
        string? diffSummary = null, string? prLabel = null, string? workspaceTitle = null, string? surfaceTitle = null, bool supersedePending = false,
        DateTimeOffset? createdAt = null, Guid? id = null)
    {
        var trimmedTitle = title.Trim();
        if (trimmedTitle.Length == 0) throw new ApprovalGateException(ApprovalGateError.InvalidTitle);
        var trimmedSummary = summary.Trim();
        if (trimmedSummary.Length == 0) throw new ApprovalGateException(ApprovalGateError.InvalidSummary);
        var created = createdAt ?? DateTimeOffset.UtcNow;
        var proof = receipts ?? [];
        var diff = diffSummary?.Trim();
        var label = prLabel?.Trim();
        var gate = new ApprovalGate(id ?? Guid.NewGuid(), workspaceId, surfaceId, trimmedTitle, trimmedSummary,
            proof.Count > MaxReceiptsPerGate ? [.. proof.Skip(proof.Count - MaxReceiptsPerGate)] : [.. proof],
            string.IsNullOrEmpty(diff) ? null : diff, string.IsNullOrEmpty(label) ? null : label, new ApprovalGateState.Pending(), created, null, null,
            workspaceTitle, surfaceTitle);

        var superseded = new List<ApprovalGate>();
        if (supersedePending)
            for (var index = 0; index < _gates.Count; index++)
            {
                var candidate = _gates[index];
                if (!candidate.State.IsPending || candidate.WorkspaceId != workspaceId || (surfaceId is not null && candidate.SurfaceId != surfaceId)
                    || candidate.Transitioning(new ApprovalGateState.Superseded(), GlobalChatDecisionResolver.System, created) is not { } settled) continue;
                _gates[index] = settled;
                superseded.Add(settled);
            }
        _gates.RemoveAll(existing => existing.Id == gate.Id);
        _gates.Insert(0, gate);
        Trim();

        foreach (var settled in superseded) Record(settled, GlobalChatDecisionResolver.System, created);
        Persist();
        Changed?.Invoke();
        return gate;
    }

    internal ApprovalGate? Gate(Guid id) => _gates.FirstOrDefault(gate => gate.Id == id);

    /// <summary>Gates newest first, filtered by workspace, surface and state kind; a private workspace's only with <paramref name="includePrivate"/>.</summary>
    internal IReadOnlyList<ApprovalGate> List(Guid? workspaceId = null, Guid? surfaceId = null, string? stateKind = null, bool includePrivate = false, int limit = 50)
    {
        if (limit <= 0) return [];
        var privacy = new Dictionary<Guid, bool>();
        var found = new List<ApprovalGate>();
        foreach (var gate in _gates)
        {
            if ((workspaceId is not null && gate.WorkspaceId != workspaceId) || (surfaceId is not null && gate.SurfaceId != surfaceId)
                || (stateKind is not null && gate.State.WireKind != stateKind)) continue;
            if (!includePrivate && IsPrivate(gate.WorkspaceId, privacy)) continue;
            found.Add(gate);
            if (found.Count >= limit) break;
        }
        return found;
    }

    /// <summary>Settles a pending gate. Approval types a confirmation into its surface when asked; changes requested always types
    /// the feedback; hold types nothing. A private workspace, a gate with no surface and a refusal by the terminal each settle the
    /// gate all the same and say why nothing was typed.</summary>
    internal ApprovalGateResolution Resolve(Guid id, ApprovalGateOutcome outcome, GlobalChatDecisionResolver resolvedBy, DateTimeOffset? now = null)
    {
        ApprovalGateState target;
        bool deliver;
        switch (outcome)
        {
            case ApprovalGateOutcome.Approve approve:
                var note = approve.Note?.Trim();
                target = new ApprovalGateState.Approved(string.IsNullOrEmpty(note) ? null : note);
                deliver = approve.DeliverConfirmation;
                break;
            case ApprovalGateOutcome.ChangesRequested requested:
                var feedback = requested.Feedback.Trim();
                if (feedback.Length == 0) throw new ApprovalGateException(ApprovalGateError.EmptyFeedback);
                target = new ApprovalGateState.ChangesRequested(feedback);
                deliver = true;
                break;
            default:
                target = new ApprovalGateState.Held();
                deliver = false;
                break;
        }

        var settled = Transition(id, target, resolvedBy, now ?? DateTimeOffset.UtcNow);
        try { return deliver ? Deliver(settled) : new ApprovalGateResolution(settled, ApprovalGateDelivery.NotRequested, null); }
        finally { Changed?.Invoke(); }
    }

    private ApprovalGateResolution Deliver(ApprovalGate settled)
    {
        if (settled.SurfaceId is not { } surface) return new ApprovalGateResolution(settled, ApprovalGateDelivery.SkippedNoSurface, null);
        if (_isPrivate(settled.WorkspaceId)) return new ApprovalGateResolution(settled, ApprovalGateDelivery.SkippedPrivateWorkspace, null);
        var message = settled.State switch
        {
            ApprovalGateState.Approved approved => FormatApprovalConfirmation(settled.Title, approved.Note),
            ApprovalGateState.ChangesRequested requested => FormatChangesRequestedMessage(settled.Title, requested.Feedback),
            _ => "",
        };
        if (message.Length == 0) return new ApprovalGateResolution(settled, ApprovalGateDelivery.SkippedInvalidInput, null);
        var delivery = _deliver(settled.WorkspaceId, surface, message);
        return new ApprovalGateResolution(settled, delivery, delivery == ApprovalGateDelivery.Delivered ? message : null);
    }

    /// <summary>Marks a pending gate superseded, typing nothing.</summary>
    internal ApprovalGate Supersede(Guid id, GlobalChatDecisionResolver resolvedBy = GlobalChatDecisionResolver.System, DateTimeOffset? now = null)
    {
        var settled = Transition(id, new ApprovalGateState.Superseded(), resolvedBy, now ?? DateTimeOffset.UtcNow);
        Changed?.Invoke();
        return settled;
    }

    private ApprovalGate Transition(Guid id, ApprovalGateState next, GlobalChatDecisionResolver resolvedBy, DateTimeOffset now)
    {
        var index = _gates.FindIndex(gate => gate.Id == id);
        if (index < 0) throw new ApprovalGateException(ApprovalGateError.NotFound);
        var existing = _gates[index];
        if (!existing.State.IsPending) throw new ApprovalGateException(ApprovalGateError.AlreadySettled, existing.State);
        var settled = existing.Transitioning(next, resolvedBy, now) ?? throw new ApprovalGateException(ApprovalGateError.InvalidTransition);
        _gates[index] = settled;
        Record(settled, resolvedBy, now);
        Persist();
        return settled;
    }

    private bool IsPrivate(Guid workspaceId, Dictionary<Guid, bool> cache)
    {
        if (!cache.TryGetValue(workspaceId, out var hidden)) cache[workspaceId] = hidden = _isPrivate(workspaceId);
        return hidden;
    }

    private void Record(ApprovalGate gate, GlobalChatDecisionResolver resolvedBy, DateTimeOffset resolvedAt)
    {
        // A private workspace's gate never reaches the persistent decision history.
        if (_isPrivate(gate.WorkspaceId)) return;
        var outcome = gate.State switch
        {
            ApprovalGateState.Approved { Note: { Length: > 0 } note } => $"Approved: {note}",
            ApprovalGateState.Approved => "Approved",
            ApprovalGateState.ChangesRequested requested => $"Changes requested: {requested.Feedback}",
            ApprovalGateState.Held => "Held",
            ApprovalGateState.Superseded => "Superseded",
            _ => null,
        };
        if (outcome is null) return;
        var summary = gate.PrLabel is { Length: > 0 } label ? $"{gate.Title} ({label}) — {gate.Summary}" : $"{gate.Title} — {gate.Summary}";
        _history.Record(new GlobalChatResolvedDecision(gate.Id, GlobalChatDecisionKind.Ask, gate.WorkspaceId, gate.SurfaceId,
            gate.WorkspaceTitle ?? gate.WorkspaceId.ToString("D").ToUpperInvariant(), gate.SurfaceTitle, BoundedSummary(summary), BoundedSummary(outcome), resolvedBy, resolvedAt));
    }

    /// <summary>One line of at most 200 characters: whitespace runs collapse, a longer text ends in an ellipsis.</summary>
    private static string BoundedSummary(string text)
    {
        var collapsed = string.Join(' ', text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        var info = new StringInfo(collapsed);
        return info.LengthInTextElements <= 200 ? collapsed : info.SubstringByTextElements(0, 199) + "…";
    }

    /// <summary>The text without control characters (a line break stays), trimmed and cut to <paramref name="maxBytes"/> of UTF-8.</summary>
    internal static string SanitizeForSurfaceDelivery(string text, int maxBytes = 3800) =>
        Utf8Text.Bounded(new string([.. text.Where(c => !char.IsControl(c) || c == '\n')]).Trim(), maxBytes);

    internal static string FormatApprovalConfirmation(string title, string? note)
    {
        var cleanTitle = SanitizeForSurfaceDelivery(title, 256);
        if (note is not null && SanitizeForSurfaceDelivery(note, 3400) is { Length: > 0 } cleanNote) return $"Approval gate \"{cleanTitle}\" approved: {cleanNote}";
        return $"Approval gate \"{cleanTitle}\" approved. Proceed with the next step.";
    }

    internal static string FormatChangesRequestedMessage(string title, string feedback) =>
        $"Changes requested on approval gate \"{SanitizeForSurfaceDelivery(title, 256)}\": {SanitizeForSurfaceDelivery(feedback, MaxDeliveredFeedbackBytes)}";

    /// <summary>Keeps the newest gates; the oldest settled ones go first, so open gates survive.</summary>
    private void Trim()
    {
        while (_gates.Count > _maximum)
        {
            var oldestSettled = _gates.FindLastIndex(gate => gate.State.IsSettled);
            _gates.RemoveAt(oldestSettled >= 0 ? oldestSettled : _gates.Count - 1);
        }
    }

    private void Load()
    {
        if (PersistedJson.Read(_path) is not { } bytes) return;
        try
        {
            var decoded = (JsonSerializer.Deserialize<List<GateWire>>(bytes, PersistedJson.Options) ?? throw new JsonException("empty")).Select(From).ToList();
            _gates = [.. decoded.DistinctBy(gate => gate.Id).OrderByDescending(gate => gate.CreatedAt)];
            Trim();
        }
        // A file that does not parse is ignored, whole, as on macOS; the next change replaces it.
        catch (Exception error) when (error is JsonException or FormatException or NotSupportedException) { }
    }

    private static ApprovalGate From(GateWire wire)
    {
        var state = wire.State ?? throw new FormatException("state");
        return new ApprovalGate(
            Guid.ParseExact(wire.Id ?? throw new FormatException("id"), "D"),
            Guid.ParseExact(wire.WorkspaceId ?? throw new FormatException("workspaceID"), "D"),
            wire.SurfaceId is null ? null : Guid.ParseExact(wire.SurfaceId, "D"),
            wire.Title ?? throw new FormatException("title"),
            wire.Summary ?? throw new FormatException("summary"),
            [.. (wire.Receipts ?? throw new FormatException("receipts")).Select(FromReceipt)],
            wire.DiffSummary, wire.PrLabel,
            state.Kind switch
            {
                "pending" => new ApprovalGateState.Pending(),
                "approved" => new ApprovalGateState.Approved(state.Note),
                "changes_requested" when state.Feedback?.Trim() is { Length: > 0 } feedback => new ApprovalGateState.ChangesRequested(feedback),
                "held" => new ApprovalGateState.Held(),
                "superseded" => new ApprovalGateState.Superseded(),
                _ => throw new FormatException("state.kind"),
            },
            PersistedJson.ParseIso(wire.CreatedAt) ?? throw new FormatException("createdAt"),
            wire.ResolvedAt is null ? null : PersistedJson.ParseIso(wire.ResolvedAt) ?? throw new FormatException("resolvedAt"),
            wire.ResolvedBy is null ? null : GlobalChatDecisionNames.ParseResolver(wire.ResolvedBy) ?? throw new FormatException("resolvedBy"),
            wire.WorkspaceTitle, wire.SurfaceTitle);
    }

    private static UltronProofReceipt FromReceipt(ReceiptWire wire) => new(
        wire.Id ?? throw new FormatException("receipt id"),
        UltronProofNames.ParseKind(wire.Kind) ?? throw new FormatException("receipt kind"),
        UltronProofNames.ParseVerdict(wire.Verdict) ?? throw new FormatException("receipt verdict"),
        wire.Summary ?? throw new FormatException("receipt summary"), wire.Command, wire.ExitCode, wire.ArtifactPath,
        PersistedJson.ParseIso(wire.RecordedAt) ?? throw new FormatException("receipt recordedAt"));

    private void Persist()
    {
        // A private workspace's gates stay out of the file.
        var privacy = new Dictionary<Guid, bool>();
        var wires = _gates.Where(gate => !IsPrivate(gate.WorkspaceId, privacy)).Select(gate => new GateWire
        {
            Id = GlobalChatDecisionHistoryStore.Upper(gate.Id), WorkspaceId = GlobalChatDecisionHistoryStore.Upper(gate.WorkspaceId),
            SurfaceId = gate.SurfaceId is { } surface ? GlobalChatDecisionHistoryStore.Upper(surface) : null, Title = gate.Title, Summary = gate.Summary,
            Receipts = [.. gate.Receipts.Select(receipt => new ReceiptWire
            {
                Id = receipt.Id, Kind = receipt.Kind.Raw(), Verdict = receipt.Verdict.Raw(), Summary = receipt.Summary, Command = receipt.Command,
                ExitCode = receipt.ExitCode, ArtifactPath = receipt.ArtifactPath, RecordedAt = PersistedJson.Iso(receipt.RecordedAt),
            })],
            DiffSummary = gate.DiffSummary, PrLabel = gate.PrLabel,
            State = new StateWire { Kind = gate.State.WireKind, Note = gate.State.ApprovedNote, Feedback = gate.State.RequestedFeedback },
            CreatedAt = PersistedJson.Iso(gate.CreatedAt), ResolvedAt = gate.ResolvedAt is { } at ? PersistedJson.Iso(at) : null,
            ResolvedBy = gate.ResolvedBy?.Raw(), WorkspaceTitle = gate.WorkspaceTitle, SurfaceTitle = gate.SurfaceTitle,
        }).ToList();
        PersistedJson.Write(_path, JsonSerializer.SerializeToUtf8Bytes(wires, PersistedJson.Options));
    }
}
