using Microsoft.UI.Dispatching;

namespace Programa;

/// <summary>This window's side of CI failure triggers (CIFailureTrigger): each pull request lookup feeds the coordinator, and the
/// live environment reads and types into the real terminals. Nothing here activates a window or moves focus.</summary>
public sealed partial class MainWindow
{
    /// <summary>The coordinator's environment for the running app: ids are the core's, the continuation runs on the UI thread.</summary>
    internal static CIFailureEnvironment LiveCIFailureEnvironment(DispatcherQueue dispatcher) => new()
    {
        IsPrivateWorkspace = workspaceId => GlobalAccess.Shared.IsPrivate(workspaceId),
        WorkspaceTitle = workspaceId =>
            WindowRegistry.OwnerOfWorkspace(workspaceId) is { } window && window.SharedWorkspace(workspaceId) is { } workspace
                ? Utf8Text.Bounded(window.WorkspaceTitle(workspace), 256) : null,
        SurfaceTitle = (workspaceId, surfaceId) =>
            WindowRegistry.OwnerOfWorkspace(workspaceId) is { } window && window.TerminalById(surfaceId) is { } terminal
                ? Utf8Text.Bounded(window.TabTitle(terminal), 256) : null,
        DeliveryReadiness = ReadinessOf,
        DeliverPrompt = TypeIntoAgent,
        PostNotification = (workspaceId, surfaceId, title, body) =>
        {
            if (WindowRegistry.OwnerOfWorkspace(workspaceId)?.PostRouteNotification(workspaceId, surfaceId, title, body) != true)
                WindowRegistry.Notifications.ShowAppToast(title, body);
        },
        EmitRouteEvent = routeEvent => RouteEngine.Fire(routeEvent),
        RunOnUi = action => dispatcher.TryEnqueue(() => action()),
    };

    /// <summary>The workspace when it is shown to the phone and the chat: not a worktree folder row. Null otherwise.</summary>
    private WorkspaceSnapshot? SharedWorkspace(string workspaceId) =>
        _snapshot.Workspaces.FirstOrDefault(workspace => workspace.Id == workspaceId) is { } found && !IsWorktreeFolder(found) ? found : null;

    /// <summary>What the target terminal looks like right now, read in one UI thread hop.</summary>
    private static CIFailureDeliveryReadiness ReadinessOf(string workspaceId, string surfaceId)
    {
        if (GlobalAccess.Shared.IsPrivate(workspaceId)) return CIFailureDeliveryReadiness.Unavailable with { IsPrivateWorkspace = true };
        if (WindowRegistry.OwnerOfWorkspace(workspaceId) is not { } window || window.SharedWorkspace(workspaceId) is not { } workspace
            || !workspace.Panes.SelectMany(pane => pane.Surfaces).Any(surface => surface.Id == surfaceId) || window.TerminalById(surfaceId) is not { } terminal)
            return CIFailureDeliveryReadiness.Unavailable;

        var auth = terminal.EffectiveStatus?.Kind == "auth";
        CIFailureAgentState? state = terminal.AgentState.State switch
        {
            "working" => CIFailureAgentState.Working,
            "blocked" => CIFailureAgentState.Blocked,
            "idle" => CIFailureAgentState.Idle,
            _ => null,
        };
        // A shell with no agent under it: the hooks' last report outlives an agent that exited.
        var shellAtPrompt = terminal.ShellPid != 0 && GlobalChatNames.ProviderFor(terminal.HookStatus?.App) is { } provider
            && GlobalAccess.AgentProcess(terminal.ShellPid, provider) is null;
        return new CIFailureDeliveryReadiness(IsPrivateWorkspace: false, SurfaceExists: true, IsShowingAuthPrompt: auth,
            HasOtherPromptHold: !auth && terminal.StoppedForInput, AgentState: state,
            CanAutoSubmit: terminal.RoutesFromHooks && terminal.RouteWriter is { Length: > 0 }, HasUnsentDraft: terminal.HasDraft, IsShellPromptIdle: shellAtPrompt);
    }

    /// <summary>Checks every guard again in the same hop as the paste, then pastes the prompt as one block and presses Enter.</summary>
    private static bool TypeIntoAgent(string workspaceId, string surfaceId, string promptText)
    {
        if (CIFailureDeliveryGuard.Refusal(ReadinessOf(workspaceId, surfaceId), promptText) is not null
            || WindowRegistry.OwnerOfWorkspace(workspaceId)?.TerminalById(surfaceId) is not { } terminal || NamedKeys.Parse("enter") is not { } enter) return false;
        try { terminal.PasteText(promptText); }
        catch (ControlException) { return false; }
        // Pasted, so it is not pasted again; a lost Enter leaves the prompt typed for the owner to send.
        try { terminal.SendNamedKey(enter); }
        catch (ControlException) { }
        return true;
    }

    /// <summary>A lookup of <paramref name="key"/>'s pull request answered: tells the coordinator, once per workspace holding that tab.
    /// SHORTCUT: a lookup that failed (gh missing, signed out, offline) reads as no pull request, as the sidebar chip does, so the
    /// next good lookup of a still-failing commit notifies again. ceiling: one repeat per outage. upgrade: have the lookup
    /// say "failed" apart from "none" and skip the observation.</summary>
    private void ObserveCIFailure((string Directory, string Branch) key, PullRequestInfo? pullRequest)
    {
        var observed = pullRequest is null ? null : new CIPullRequest(pullRequest.Number, pullRequest.State, pullRequest.Checks, pullRequest.HeadSha, pullRequest.RepoSlug, key.Directory);
        foreach (var workspace in _snapshot.Workspaces)
            if (workspace.Panes.SelectMany(pane => pane.Surfaces).FirstOrDefault(surface => PullRequestKey(surface.Id) == key) is { } surface)
                CIFailureTrigger.Shared.ObservePullRequest(workspace.Id, surface.Id, observed);
    }
}
