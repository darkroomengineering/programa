using System.Globalization;
using System.Text.Json;

namespace Programa;

/// <summary>`gate.open`, `gate.list` and `gate.resolve` over the control pipe, as macOS's TerminalController+ApprovalGate.swift: the
/// same params, limits, messages and replies. Runs on the UI thread, where the terminals and the store live.</summary>
internal static class ApprovalGateControl
{
    internal static readonly string[] Methods = ["gate.open", "gate.list", "gate.resolve"];

    private const int MaxTitleChars = 256, MaxSummaryChars = 4000, MaxDiffSummaryChars = 4000, MaxPrLabelChars = 128, MaxNoteChars = 2000, MaxFeedbackChars = 4000;
    // One character can hold any number of combining marks, so characters alone bound nothing.
    private const int MaxTitleBytes = 1024, MaxSummaryBytes = 16384;
    private const int MaxReceiptSummaryChars = 2000, MaxReceiptCommandChars = 1000, MaxReceiptArtifactPathChars = 1024;
    private static readonly string[] StateKinds = ["pending", "approved", "changes_requested", "held", "superseded"];

    /// <param name="resolveId">A workspace or surface id as the terminal's environment or a UUID names it; null when it names nothing.</param>
    /// <param name="titles">The display titles of a workspace and surface, for the decision history (null: none).</param>
    internal static Dictionary<string, object?> Handle(string method, JsonElement p, ApprovalGateStore store, Func<string?, Guid?> resolveId,
        Func<Guid, Guid?, (string? Workspace, string? Surface)>? titles = null, DateTimeOffset? now = null) => method switch
    {
        "gate.open" => Open(p, store, resolveId, titles, now ?? DateTimeOffset.UtcNow),
        "gate.list" => List(p, store, resolveId),
        "gate.resolve" => Resolve(p, store),
        _ => throw new ControlException("method_not_found", $"{method} is not available on Windows yet."),
    };

    private static Dictionary<string, object?> Open(JsonElement p, ApprovalGateStore store, Func<string?, Guid?> resolveId,
        Func<Guid, Guid?, (string? Workspace, string? Surface)>? titles, DateTimeOffset now)
    {
        var workspaceId = resolveId(Trimmed(p, "workspace_id"))
            ?? throw Invalid("workspace_id is required and must be a valid UUID or cached workspace handle");
        Guid? surfaceId = null;
        if (Has(p, "surface_id")) surfaceId = resolveId(Trimmed(p, "surface_id")) ?? throw Invalid("surface_id must be a valid UUID or cached surface handle");

        var title = Trimmed(p, "title") ?? throw Invalid("title is required and must be non-empty");
        if (Chars(title) > MaxTitleChars) throw Invalid($"title exceeds maximum length of {MaxTitleChars} characters");
        if (Utf8Text.Bytes(title) > MaxTitleBytes) throw Invalid($"title exceeds maximum length of {MaxTitleBytes} UTF-8 bytes");
        var summary = Trimmed(p, "summary") ?? throw Invalid("summary is required and must be non-empty");
        if (Chars(summary) > MaxSummaryChars) throw Invalid($"summary exceeds maximum length of {MaxSummaryChars} characters");
        if (Utf8Text.Bytes(summary) > MaxSummaryBytes) throw Invalid($"summary exceeds maximum length of {MaxSummaryBytes} UTF-8 bytes");
        var diffSummary = OptionalText(p, "diff_summary", MaxDiffSummaryChars);
        var prLabel = OptionalText(p, "pr_label", MaxPrLabelChars);

        var supersedePending = false;
        if (Has(p, "supersede_pending")) supersedePending = Bool(p, "supersede_pending") ?? throw Invalid("supersede_pending must be a boolean");

        var receipts = new List<UltronProofReceipt>();
        if (Has(p, "receipts"))
        {
            if (p.GetProperty("receipts").ValueKind != JsonValueKind.Array) throw Invalid("receipts must be an array of receipt objects");
            receipts = ParseReceipts(p.GetProperty("receipts"), now);
        }

        var (workspaceTitle, surfaceTitle) = titles?.Invoke(workspaceId, surfaceId) ?? (null, null);
        try
        {
            var gate = store.Open(workspaceId, title, summary, surfaceId, receipts, diffSummary, prLabel, workspaceTitle, surfaceTitle, supersedePending);
            return new() { ["ok"] = true, ["gate_id"] = Upper(gate.Id), ["gate"] = Describe(gate) };
        }
        catch (ApprovalGateException error) { throw Mapped(error); }
    }

    private static Dictionary<string, object?> List(JsonElement p, ApprovalGateStore store, Func<string?, Guid?> resolveId)
    {
        Guid? workspaceId = null, surfaceId = null;
        if (Has(p, "workspace_id")) workspaceId = resolveId(Trimmed(p, "workspace_id")) ?? throw Invalid("workspace_id must be a valid UUID or cached workspace handle");
        if (Has(p, "surface_id")) surfaceId = resolveId(Trimmed(p, "surface_id")) ?? throw Invalid("surface_id must be a valid UUID or cached surface handle");
        string? state = null;
        if (Has(p, "state"))
            state = Trimmed(p, "state")?.ToLowerInvariant() is { } raw && StateKinds.Contains(raw) ? raw
                : throw Invalid("state must be one of: pending, approved, changes_requested, held, superseded");
        var limit = 50;
        if (Has(p, "limit")) limit = Math.Max(1, (int)Math.Min(Int(p.GetProperty("limit")) ?? throw Invalid("limit must be an integer"), ApprovalGateStore.MaxEntries));

        var gates = store.List(workspaceId, surfaceId, state, includePrivate: false, limit);
        return new() { ["gates"] = gates.Select(Describe).ToList(), ["count"] = gates.Count };
    }

    private static Dictionary<string, object?> Resolve(JsonElement p, ApprovalGateStore store)
    {
        if (Trimmed(p, "gate_id") is not { } rawGate || !Guid.TryParseExact(rawGate, "D", out var gateId)) throw Invalid("gate_id is required and must be a valid UUID");
        const string outcomes = "outcome must be one of: approve, changes_requested, hold, supersede";
        var outcome = Trimmed(p, "outcome")?.ToLowerInvariant() ?? throw Invalid("outcome is required and must be one of: approve, changes_requested, hold, supersede");

        var resolvedBy = GlobalChatDecisionResolver.Terminal;
        if (Has(p, "resolved_by"))
            // Only the app's own buttons record a decision as made on the desktop.
            resolvedBy = GlobalChatDecisionNames.ParseResolver(Trimmed(p, "resolved_by")?.ToLowerInvariant()) is { } named and not GlobalChatDecisionResolver.Desktop ? named
                : throw Invalid("resolved_by must be one of: companion, terminal, autopilot, system");
        var deliver = false;
        if (Has(p, "deliver")) deliver = Bool(p, "deliver") ?? throw Invalid("deliver must be a boolean");
        var note = OptionalText(p, "note", MaxNoteChars);
        var feedback = OptionalText(p, "feedback", MaxFeedbackChars);

        try
        {
            var resolution = outcome switch
            {
                "approve" => store.Resolve(gateId, new ApprovalGateOutcome.Approve(note, deliver), resolvedBy),
                "changes_requested" => store.Resolve(gateId, new ApprovalGateOutcome.ChangesRequested(feedback ?? ""), resolvedBy),
                "hold" => store.Resolve(gateId, new ApprovalGateOutcome.Hold(), resolvedBy),
                "supersede" => new ApprovalGateResolution(store.Supersede(gateId, resolvedBy), ApprovalGateDelivery.NotRequested, null),
                _ => throw Invalid(outcomes),
            };
            var reply = new Dictionary<string, object?> { ["ok"] = true, ["gate"] = Describe(resolution.Gate), ["delivery_status"] = resolution.Delivery.Raw() };
            if (resolution.DeliveredMessage is { } message) reply["delivered_message"] = message;
            return reply;
        }
        catch (ApprovalGateException error) { throw Mapped(error); }
    }

    private static List<UltronProofReceipt> ParseReceipts(JsonElement raw, DateTimeOffset now)
    {
        if (raw.GetArrayLength() > ApprovalGateStore.MaxReceiptsPerGate)
            throw Invalid($"receipts exceeds maximum count of {ApprovalGateStore.MaxReceiptsPerGate}");
        var parsed = new List<UltronProofReceipt>();
        foreach (var (item, index) in raw.EnumerateArray().Select((item, index) => (item, index)))
        {
            var at = $"receipts[{index}]";
            if (item.ValueKind != JsonValueKind.Object) throw Invalid($"{at} must be a JSON object");
            var kind = UltronProofNames.ParseKind(Text(item, "kind")?.Trim().ToLowerInvariant())
                ?? throw Invalid($"{at}.kind must be one of: build, test, browsee, ax, ci, command");
            var summary = Text(item, "summary")?.Trim();
            if (string.IsNullOrEmpty(summary)) throw Invalid($"{at}.summary is required and must be non-empty");
            if (Chars(summary) > MaxReceiptSummaryChars) throw Invalid($"{at}.summary exceeds maximum length of {MaxReceiptSummaryChars} characters");
            var command = ReceiptText(item, "command", at, MaxReceiptCommandChars);
            var artifactPath = ReceiptText(item, "artifact_path", at, MaxReceiptArtifactPathChars);

            int? exitCode = null;
            if (Has(item, "exit_code"))
            {
                var exit = item.GetProperty("exit_code");
                exitCode = exit.ValueKind == JsonValueKind.Number && Int(exit) is { } code and >= int.MinValue and <= int.MaxValue ? (int)code
                    : throw Invalid($"{at}.exit_code must be an integer");
            }
            UltronProofVerdict? verdict = null;
            if (Has(item, "verdict"))
                verdict = item.GetProperty("verdict").ValueKind == JsonValueKind.String
                    ? UltronProofNames.ParseVerdict(item.GetProperty("verdict").GetString()!.Trim().ToLowerInvariant()) ?? throw Invalid($"{at}.verdict must be one of: pass, fail, cannot_tell")
                    : throw Invalid($"{at}.verdict must be one of: pass, fail, cannot_tell");
            // A command that exited with an error did not pass, whatever the agent says of it.
            if (verdict == UltronProofVerdict.Pass && exitCode is not (null or 0)) verdict = UltronProofVerdict.Fail;
            var recordedAt = now;
            if (Has(item, "recorded_at"))
                recordedAt = item.GetProperty("recorded_at").ValueKind == JsonValueKind.String && PersistedJson.ParseIso(item.GetProperty("recorded_at").GetString()) is { } date
                    ? date : throw Invalid($"{at}.recorded_at must be an ISO-8601 timestamp");
            string? id = null;
            if (Has(item, "id"))
                id = item.GetProperty("id").ValueKind == JsonValueKind.String ? item.GetProperty("id").GetString()!.Trim() is { Length: > 0 } text ? text : null
                    : throw Invalid($"{at}.id must be a string");

            parsed.Add(verdict is { } explicitVerdict
                ? new UltronProofReceipt(id ?? UltronProofReceipt.NewId(), kind, explicitVerdict, summary, command, exitCode, artifactPath, recordedAt)
                : UltronProofReceipt.FromExitCode(exitCode, kind, summary, recordedAt, command, artifactPath, id));
        }
        return parsed;
    }

    /// <summary>An optional receipt string: absent or null is none, text is trimmed (empty is none) and bounded.</summary>
    private static string? ReceiptText(JsonElement receipt, string name, string at, int maximum)
    {
        if (!Has(receipt, name)) return null;
        var value = receipt.GetProperty(name);
        if (value.ValueKind != JsonValueKind.String) throw Invalid($"{at}.{name} must be a string");
        var trimmed = value.GetString()!.Trim();
        if (Chars(trimmed) > maximum) throw Invalid($"{at}.{name} exceeds maximum length of {maximum} characters");
        return trimmed.Length == 0 ? null : trimmed;
    }

    /// <summary>An optional top-level string: absent or null is none, anything but a string is refused, text is trimmed (empty is none) and bounded.</summary>
    private static string? OptionalText(JsonElement p, string name, int maximum)
    {
        if (!Has(p, name)) return null;
        if (p.GetProperty(name).ValueKind != JsonValueKind.String) throw Invalid($"{name} must be a string");
        var trimmed = Trimmed(p, name);
        if (trimmed is not null && Chars(trimmed) > maximum) throw Invalid($"{name} exceeds maximum length of {maximum} characters");
        return trimmed;
    }

    private static ControlException Mapped(ApprovalGateException error) => error.Error switch
    {
        ApprovalGateError.NotFound => new ControlException("not_found", "Approval gate not found"),
        ApprovalGateError.AlreadySettled => new ControlException("conflict",
            $"Approval gate is already settled ({error.Current!.WireKind}) and cannot transition again", new { state = error.Current.WireKind }),
        ApprovalGateError.EmptyFeedback => Invalid("feedback is required and must be non-empty when outcome is changes_requested"),
        ApprovalGateError.InvalidTitle => Invalid("title is required and must be non-empty"),
        ApprovalGateError.InvalidSummary => Invalid("summary is required and must be non-empty"),
        _ => new ControlException("conflict", "Invalid approval gate state transition"),
    };

    private static Dictionary<string, object?> Describe(ApprovalGate gate)
    {
        var gateJson = new Dictionary<string, object?>
        {
            ["id"] = Upper(gate.Id), ["workspace_id"] = Upper(gate.WorkspaceId), ["title"] = gate.Title, ["summary"] = gate.Summary,
            ["proof_verdict"] = gate.ProofVerdict.Raw(), ["receipts"] = gate.Receipts.Select(Describe).ToList(),
            ["state"] = gate.State.WireKind, ["created_at"] = PersistedJson.Iso(gate.CreatedAt),
        };
        if (gate.SurfaceId is { } surface) gateJson["surface_id"] = Upper(surface);
        if (gate.DiffSummary is { } diff) gateJson["diff_summary"] = diff;
        if (gate.PrLabel is { } label) gateJson["pr_label"] = label;
        if (gate.State.ApprovedNote is { } note) gateJson["note"] = note;
        if (gate.State.RequestedFeedback is { } feedback) gateJson["feedback"] = feedback;
        if (gate.ResolvedAt is { } at) gateJson["resolved_at"] = PersistedJson.Iso(at);
        if (gate.ResolvedBy is { } by) gateJson["resolved_by"] = by.Raw();
        return gateJson;
    }

    private static Dictionary<string, object?> Describe(UltronProofReceipt receipt)
    {
        var json = new Dictionary<string, object?>
        {
            ["id"] = receipt.Id, ["kind"] = receipt.Kind.Raw(), ["verdict"] = receipt.Verdict.Raw(), ["summary"] = receipt.Summary,
            ["recorded_at"] = PersistedJson.Iso(receipt.RecordedAt),
        };
        if (receipt.Command is { } command) json["command"] = command;
        if (receipt.ExitCode is { } code) json["exit_code"] = code;
        if (receipt.ArtifactPath is { } path) json["artifact_path"] = path;
        return json;
    }

    private static string Upper(Guid id) => GlobalChatDecisionHistoryStore.Upper(id);

    private static ControlException Invalid(string message) => new("invalid_params", message);

    /// <summary>A length in characters as a person counts them (a letter with its accents, an emoji, is one).</summary>
    private static int Chars(string text) => new StringInfo(text).LengthInTextElements;

    /// <summary>Whether the param is present and not null.</summary>
    private static bool Has(JsonElement p, string name) =>
        p.ValueKind == JsonValueKind.Object && p.TryGetProperty(name, out var value) && value.ValueKind != JsonValueKind.Null;

    private static string? Text(JsonElement p, string name) =>
        p.ValueKind == JsonValueKind.Object && p.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    /// <summary>A string param, trimmed; null when it is absent, not a string or blank.</summary>
    private static string? Trimmed(JsonElement p, string name) => Text(p, name)?.Trim() is { Length: > 0 } text ? text : null;

    /// <summary>A boolean param: true or false, a number (non-zero is true), or the words 1, true, yes, on, 0, false, no, off.</summary>
    private static bool? Bool(JsonElement p, string name)
    {
        var value = p.GetProperty(name);
        return value.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            JsonValueKind.Number => value.GetDouble() != 0,
            JsonValueKind.String => value.GetString()!.Trim().ToLowerInvariant() switch
            {
                "1" or "true" or "yes" or "on" => true,
                "0" or "false" or "no" or "off" => false,
                _ => null,
            },
            _ => null,
        };
    }

    /// <summary>A whole number: a JSON number with no fraction, or a string of digits. Not a boolean.</summary>
    private static long? Int(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.Number when value.TryGetInt64(out var whole) => whole,
        JsonValueKind.Number when value.TryGetDouble(out var real) && double.IsFinite(real) && Math.Floor(real) == real && Math.Abs(real) < 9e18 => (long)real,
        JsonValueKind.String when long.TryParse(value.GetString()!.Trim(), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var parsed) => parsed,
        _ => null,
    };
}
