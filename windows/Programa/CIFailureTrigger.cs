using System.Globalization;

namespace Programa;

// Event-driven CI failure and route triggers feeding the workspace attention list (macOS WorkspaceCIFailureTrigger).
// The parts that decide something (deduplication, scrubbing, the delivery guard) are plain values and functions, so they
// are tested without a window or a process; CIFailureTrigger wires them to the pull request lookup, the routes, the
// notifications and the phone's attention list (the phone's sweep, once a second, picks changes up), and never moves focus. Workspace and surface ids are the core's own
// ids; the phone's Guids are made at the projection (GlobalIds).

/// <summary>A non-focus-stealing attention item from a CI failure or an `attention` route.</summary>
internal sealed record WorkspaceAttentionTriggerPayload(Guid Id, string WorkspaceId, string? SurfaceId, string WorkspaceTitle, string? SurfaceTitle,
    string Title, string Summary, string? ActionLabel, string? PromptText, CIFailurePacket? CiFailure, DateTimeOffset CreatedAt);

/// <summary>A tab's pull request as the lookup read it: <see cref="HeadSha"/> is the shippable head (null for a draft, a fork
/// or a commit that is not checked out), and <see cref="RepoSlug"/> and <see cref="Directory"/> say where `gh` may ask.</summary>
internal sealed record CIPullRequest(int Number, string State, string? Checks, string? HeadSha, string? RepoSlug, string Directory);

internal enum CIFailureDecisionKind { Trigger, Deduplicated, Reset, Ignore }

internal readonly record struct CIFailureDecision(CIFailureDecisionKind Kind, string? HeadSha = null);

/// <summary>Deduplicates failing checks per (workspace, head commit): the same failing commit triggers once per workspace
/// until a new commit lands, the checks pass, or the pull request merges, closes or goes away.</summary>
internal sealed class CIFailureDeduplicator
{
    internal const int MaximumTrackedWorkspaces = 256;

    private readonly Dictionary<string, string> _triggered = new(StringComparer.Ordinal);
    private readonly List<string> _order = [];

    internal string? LastTriggeredSha(string workspaceId) => _triggered.GetValueOrDefault(workspaceId);

    internal CIFailureDecision Evaluate(string workspaceId, string state, string? checks, string? headSha)
    {
        if (state != "open" || checks == "pass") return Clear(workspaceId) ? new(CIFailureDecisionKind.Reset) : new(CIFailureDecisionKind.Ignore);
        var sha = NormalizedSha(headSha);
        if (checks == "fail")
        {
            if (sha is null) return new(CIFailureDecisionKind.Ignore);
            if (_triggered.TryGetValue(workspaceId, out var existing) && existing == sha) return new(CIFailureDecisionKind.Deduplicated);
            Record(workspaceId, sha);
            return new(CIFailureDecisionKind.Trigger, sha);
        }
        // A new commit still pending forgets the old failure.
        if (_triggered.TryGetValue(workspaceId, out var previous) && sha is not null && sha != previous)
        {
            Clear(workspaceId);
            return new(CIFailureDecisionKind.Reset);
        }
        return new(CIFailureDecisionKind.Ignore);
    }

    internal bool Reset(string workspaceId) => Clear(workspaceId);

    private void Record(string workspaceId, string sha)
    {
        _triggered[workspaceId] = sha;
        _order.Remove(workspaceId);
        _order.Add(workspaceId);
        while (_triggered.Count > MaximumTrackedWorkspaces)
        {
            _triggered.Remove(_order[0]);
            _order.RemoveAt(0);
        }
    }

    private bool Clear(string workspaceId)
    {
        if (!_triggered.Remove(workspaceId)) return false;
        _order.Remove(workspaceId);
        return true;
    }

    /// <summary>7 to 40 lowercase hex digits, or null.</summary>
    internal static string? NormalizedSha(string? raw)
    {
        var trimmed = raw?.Trim().ToLowerInvariant();
        return trimmed is { Length: >= 7 and <= 40 } && trimmed.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f') ? trimmed : null;
    }
}

internal enum CIFailureAgentState { Idle, Working, Blocked }

/// <summary>What the target terminal looks like right before a trigger prompt is typed.</summary>
internal sealed record CIFailureDeliveryReadiness(bool IsPrivateWorkspace, bool SurfaceExists, bool IsShowingAuthPrompt, bool HasOtherPromptHold,
    CIFailureAgentState? AgentState, bool CanAutoSubmit, bool HasUnsentDraft, bool IsShellPromptIdle)
{
    internal static readonly CIFailureDeliveryReadiness Unavailable = new(false, false, false, false, null, false, false, false);
}

internal enum CIFailureDeliveryRefusal
{
    PrivateWorkspace, SurfaceUnavailable, AuthPromptShowing, PromptHoldShowing, AgentBusy, AgentNotReady, DraftInProgress, InvalidPrompt,
}

internal readonly record struct CIFailureDeliveryOutcome(CIFailureDeliveryRefusal? Refusal)
{
    internal static readonly CIFailureDeliveryOutcome Delivered = new((CIFailureDeliveryRefusal?)null);
    internal bool IsDelivered => Refusal is null;
    internal static CIFailureDeliveryOutcome Refused(CIFailureDeliveryRefusal refusal) => new(refusal);
}

/// <summary>Allows typing a trigger prompt only into a non-private workspace whose agent is idle at its prompt, with no sign-in
/// or approval showing, no unsent draft, and text a follow-up may carry.</summary>
internal static class CIFailureDeliveryGuard
{
    internal static CIFailureDeliveryRefusal? Refusal(CIFailureDeliveryReadiness readiness, string promptText)
    {
        if (readiness.IsPrivateWorkspace) return CIFailureDeliveryRefusal.PrivateWorkspace;
        if (!readiness.SurfaceExists) return CIFailureDeliveryRefusal.SurfaceUnavailable;
        if (readiness.IsShowingAuthPrompt) return CIFailureDeliveryRefusal.AuthPromptShowing;
        if (readiness.HasOtherPromptHold) return CIFailureDeliveryRefusal.PromptHoldShowing;
        if (readiness.AgentState == CIFailureAgentState.Working) return CIFailureDeliveryRefusal.AgentBusy;
        if (readiness.AgentState != CIFailureAgentState.Idle || !readiness.CanAutoSubmit || readiness.IsShellPromptIdle) return CIFailureDeliveryRefusal.AgentNotReady;
        if (readiness.HasUnsentDraft) return CIFailureDeliveryRefusal.DraftInProgress;
        return GlobalChatFollowUp.Accepts(promptText) ? null : CIFailureDeliveryRefusal.InvalidPrompt;
    }
}

/// <summary>Everything the coordinator reads or does outside itself. The defaults do nothing, so a bare coordinator is inert;
/// the app installs the live one (MainWindow.CIFailureTrigger.cs).</summary>
internal sealed record CIFailureEnvironment
{
    internal Func<string, bool> IsPrivateWorkspace { get; init; } = _ => false;
    internal Func<string, string?> WorkspaceTitle { get; init; } = _ => null;
    internal Func<string, string, string?> SurfaceTitle { get; init; } = (_, _) => null;
    internal Func<string, string, CIFailureDeliveryReadiness> DeliveryReadiness { get; init; } = (_, _) => CIFailureDeliveryReadiness.Unavailable;
    /// <summary>Types the prompt and presses Enter, true when it did (workspace, surface, text).</summary>
    internal Func<string, string, string, bool> DeliverPrompt { get; init; } = (_, _, _) => false;
    /// <summary>A notification for the workspace (workspace, surface, title, body).</summary>
    internal Action<string, string?, string, string> PostNotification { get; init; } = (_, _, _, _) => { };
    internal Action<RouteEvent> EmitRouteEvent { get; init; } = _ => { };
    internal Func<string, string, int, string, string, string, CIFailurePacket> FetchPacket { get; init; } =
        (workspaceId, surfaceId, number, repoSlug, headSha, directory) => CIFailureFetcher.FetchPacket(workspaceId, surfaceId, number, repoSlug, headSha, directory);
    /// <summary>Runs a continuation where the coordinator lives (the UI thread).</summary>
    internal Action<Action> RunOnUi { get; init; } = action => action();
    internal Func<DateTimeOffset> Now { get; init; } = () => DateTimeOffset.UtcNow;
}

/// <summary>Coordinates CI failure triggers and `attention` route actions: it enqueues attention items, notifies, and feeds the
/// failure to the agent on one tap only when <see cref="CIFailureDeliveryGuard"/> approves. Runs on the UI thread.</summary>
internal sealed class CIFailureTrigger(CIFailureEnvironment environment)
{
    /// <summary>The app's coordinator; the live environment replaces the inert one at startup.</summary>
    internal static CIFailureTrigger Shared { get; set; } = new(new CIFailureEnvironment());

    internal const int MaximumPendingItems = 32;

    private readonly CIFailureDeduplicator _deduplicator = new();
    private readonly List<WorkspaceAttentionTriggerPayload> _items = [];
    private readonly Dictionary<string, CancellationTokenSource> _inFlight = new(StringComparer.Ordinal);

    internal static string DefaultFeedActionLabel => GlobalChatText.Get("CITriggerFeedToAgent", "Feed CI failure to agent");

    internal IReadOnlyList<WorkspaceAttentionTriggerPayload> PendingItems => _items;

    internal bool HasPendingItem(Guid id) => _items.Any(item => item.Id == id);

    internal string? LastTriggeredSha(string workspaceId) => _deduplicator.LastTriggeredSha(workspaceId);

    /// <summary>The latest lookup of the pull request behind (<paramref name="workspaceId"/>, <paramref name="surfaceId"/>), null when it
    /// has none. A failing commit fetches its log off the UI thread once per workspace and commit, until a new commit lands or the
    /// checks pass. Private workspaces are ignored and purged.</summary>
    internal void ObservePullRequest(string workspaceId, string surfaceId, CIPullRequest? pullRequest)
    {
        if (environment.IsPrivateWorkspace(workspaceId))
        {
            CancelAndClear(workspaceId);
            return;
        }
        if (pullRequest is null)
        {
            _deduplicator.Reset(workspaceId);
            RemoveCIFailureItems(workspaceId);
            CancelInFlight(workspaceId);
            return;
        }

        var decision = _deduplicator.Evaluate(workspaceId, pullRequest.State, pullRequest.Checks, pullRequest.HeadSha);
        switch (decision.Kind)
        {
            case CIFailureDecisionKind.Reset:
                CancelInFlight(workspaceId);
                RemoveCIFailureItems(workspaceId);
                break;
            case CIFailureDecisionKind.Trigger:
                if (pullRequest.RepoSlug is not { } repoSlug || !CIFailureFetcher.IsRepositorySlug(repoSlug))
                {
                    _deduplicator.Reset(workspaceId);
                    return;
                }
                StartFetch(workspaceId, surfaceId, pullRequest.Number, repoSlug, decision.HeadSha!, pullRequest.Directory);
                break;
        }
    }

    private void StartFetch(string workspaceId, string surfaceId, int number, string repoSlug, string headSha, string directory)
    {
        CancelInFlight(workspaceId);
        var cancellation = new CancellationTokenSource();
        _inFlight[workspaceId] = cancellation;
        var fetch = environment.FetchPacket;
        _ = Task.Run(() => fetch(workspaceId, surfaceId, number, repoSlug, headSha, directory)).ContinueWith(task =>
        {
            if (!task.IsCompletedSuccessfully) return;
            environment.RunOnUi(() =>
            {
                if (!cancellation.IsCancellationRequested) CompleteCIFailureFetch(task.Result);
            });
        }, TaskScheduler.Default);
    }

    /// <summary>The synchronous end of a fetch, also the entry for an already built packet. False when nothing was enqueued.</summary>
    internal bool CompleteCIFailureFetch(CIFailurePacket packet)
    {
        if (_inFlight.Remove(packet.WorkspaceId, out var finished)) finished.Dispose();
        if (environment.IsPrivateWorkspace(packet.WorkspaceId))
        {
            CancelAndClear(packet.WorkspaceId);
            return false;
        }
        if (_deduplicator.LastTriggeredSha(packet.WorkspaceId) is { } expected && expected != packet.HeadSha.ToLowerInvariant()) return false;

        var checks = packet.FailingChecks.Count == 0 ? GlobalChatText.Get("CITriggerChecksFallback", "CI checks") : string.Join(", ", packet.FailingChecks.Take(3));
        var title = string.Format(CultureInfo.CurrentCulture, GlobalChatText.Get("CITriggerNotificationTitle", "PR #{0} CI failed"), packet.PrNumber);
        var summary = CIFailureText.Summary($"{checks}: {packet.LogExcerpt}", 240);
        var payload = new WorkspaceAttentionTriggerPayload(Guid.NewGuid(), packet.WorkspaceId, packet.SurfaceId, environment.WorkspaceTitle(packet.WorkspaceId) ?? "",
            environment.SurfaceTitle(packet.WorkspaceId, packet.SurfaceId), title, summary.Length == 0 ? title : summary, DefaultFeedActionLabel, packet.PromptText,
            packet, environment.Now());

        // Only the latest commit's failure shows.
        _items.RemoveAll(item => item.WorkspaceId == packet.WorkspaceId && item.CiFailure is not null);
        if (!EnqueueExternalTrigger(payload)) return false;

        // Routes may react to CI failures too.
        var now = environment.Now().ToUnixTimeMilliseconds() / 1000.0;
        var fields = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["topic"] = $"ci/{packet.WorkspaceId}/failed", ["workspace_id"] = packet.WorkspaceId, ["surface_id"] = packet.SurfaceId,
            ["pr_number"] = packet.PrNumber.ToString(CultureInfo.InvariantCulture), ["head_sha"] = packet.HeadSha,
            ["failing_checks"] = string.Join(", ", packet.FailingChecks), ["title"] = title, ["body"] = summary,
            ["ts"] = now.ToString(CultureInfo.InvariantCulture),
        };
        if (packet.FailingChecks.Count == 0) fields.Remove("failing_checks");
        if (summary.Length == 0) fields.Remove("body");
        environment.EmitRouteEvent(new RouteEvent(fields["topic"], fields, packet.WorkspaceId, packet.SurfaceId, Trusted: true));
        return true;
    }

    /// <summary>Enqueues an attention item from a CI failure or an `attention` route: refused for a private workspace, its display
    /// text scrubbed before it is stored or notified. A newest-first list of at most <see cref="MaximumPendingItems"/>.</summary>
    internal bool EnqueueExternalTrigger(WorkspaceAttentionTriggerPayload payload, bool postNotification = true)
    {
        if (environment.IsPrivateWorkspace(payload.WorkspaceId)) return false;

        var title = CIFailureText.Summary(payload.Title, 120);
        if (title.Length == 0) title = GlobalChatText.Get("CITriggerExternalTitleFallback", "Workspace trigger");
        var summary = CIFailureText.Summary(payload.Summary, 320);
        var label = payload.ActionLabel is null ? null : CIFailureText.Summary(payload.ActionLabel, 64);
        var sanitized = payload with
        {
            Title = title,
            Summary = summary.Length == 0 ? title : summary,
            WorkspaceTitle = payload.WorkspaceTitle.Length == 0 ? environment.WorkspaceTitle(payload.WorkspaceId) ?? "" : payload.WorkspaceTitle,
            SurfaceTitle = payload.SurfaceTitle ?? (payload.SurfaceId is { } surface ? environment.SurfaceTitle(payload.WorkspaceId, surface) : null),
            ActionLabel = string.IsNullOrEmpty(label) ? null : label,
        };

        _items.RemoveAll(item => item.Id == sanitized.Id);
        _items.Insert(0, sanitized);
        if (_items.Count > MaximumPendingItems) _items.RemoveRange(MaximumPendingItems, _items.Count - MaximumPendingItems);

        if (postNotification) environment.PostNotification(sanitized.WorkspaceId, sanitized.SurfaceId, sanitized.Title, sanitized.Summary);
        return true;
    }

    /// <summary>The phone's attention list for these items, as asks, without moving focus. Items of a workspace that became private
    /// or is no longer shown are dropped first.</summary>
    internal IReadOnlyList<WorkspaceAttentionItem> AttentionItems(IReadOnlySet<Guid> visibleWorkspaceIds, IReadOnlyDictionary<Guid, Guid>? fallbackSurfaceIds = null)
    {
        _items.RemoveAll(item => environment.IsPrivateWorkspace(item.WorkspaceId) || !visibleWorkspaceIds.Contains(GlobalIds.For(item.WorkspaceId)));
        return _items.Select(item =>
        {
            var workspace = GlobalIds.For(item.WorkspaceId);
            Guid? surface = null;
            if (item.SurfaceId is { } own) surface = GlobalIds.For(own);
            else if (fallbackSurfaceIds is not null && fallbackSurfaceIds.TryGetValue(workspace, out var fallback)) surface = fallback;
            // Only an item with a surface and a prompt can be fed to an agent.
            var options = new List<string>();
            if (item.SurfaceId is not null && item.PromptText is not null) options.Add(item.ActionLabel ?? DefaultFeedActionLabel);
            var question = item.Summary.Length == 0 ? item.Title : $"{item.Title}\n{item.Summary}";
            var ask = new GlobalChatAsk(workspace, surface ?? workspace, item.WorkspaceTitle, item.SurfaceTitle ?? "", null, question, options);
            return new WorkspaceAttentionItem(item.Id, WorkspaceAttentionKind.Ask, workspace, surface, item.WorkspaceTitle, item.SurfaceTitle, item.CreatedAt, Ask: ask);
        }).ToList();
    }

    /// <summary>Types the item's prompt into its agent, only when the guard approves; never into a busy turn, a sign-in or a private
    /// workspace, and never moving focus. A private or gone target also drops the item.</summary>
    internal CIFailureDeliveryOutcome FeedToAgent(Guid itemId)
    {
        var index = _items.FindIndex(item => item.Id == itemId);
        if (index < 0) return CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.SurfaceUnavailable);
        var item = _items[index];
        if (item.SurfaceId is not { } surfaceId || item.PromptText is not { } promptText) return CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.InvalidPrompt);

        if (CIFailureDeliveryGuard.Refusal(environment.DeliveryReadiness(item.WorkspaceId, surfaceId), promptText) is { } refusal)
        {
            if (refusal is CIFailureDeliveryRefusal.PrivateWorkspace or CIFailureDeliveryRefusal.SurfaceUnavailable) _items.RemoveAt(index);
            return CIFailureDeliveryOutcome.Refused(refusal);
        }
        if (!environment.DeliverPrompt(item.WorkspaceId, surfaceId, promptText)) return CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.SurfaceUnavailable);
        _items.RemoveAt(index);
        return CIFailureDeliveryOutcome.Delivered;
    }

    /// <summary>The phone's one-tap option on an item; only option 0, the feed action, exists.</summary>
    internal CIFailureDeliveryOutcome HandleAskOption(Guid itemId, int option) =>
        option == 0 ? FeedToAgent(itemId) : CIFailureDeliveryOutcome.Refused(CIFailureDeliveryRefusal.InvalidPrompt);

    internal void Dismiss(Guid id) => _items.RemoveAll(item => item.Id == id);

    internal void WorkspaceClosed(string workspaceId) => CancelAndClear(workspaceId);

    private void CancelAndClear(string workspaceId)
    {
        CancelInFlight(workspaceId);
        _deduplicator.Reset(workspaceId);
        _items.RemoveAll(item => item.WorkspaceId == workspaceId);
    }

    private void CancelInFlight(string workspaceId)
    {
        if (!_inFlight.Remove(workspaceId, out var cancellation)) return;
        cancellation.Cancel();
        cancellation.Dispose();
    }

    private void RemoveCIFailureItems(string workspaceId) => _items.RemoveAll(item => item.WorkspaceId == workspaceId && item.CiFailure is not null);
}
