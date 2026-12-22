using System.Text.Json;

namespace Programa;

/// <summary>`gate.open`, `gate.list` and `gate.resolve`, as on macOS: milestone approval gates for agents to pause at. The gates are
/// kept in approval-gates.json and the resolved decisions in ultron-decisions.json, both in %LOCALAPPDATA%\Programa (a development
/// build adds its suffix, as for session.json). None of the three changes focus or selection. The person settles them in the
/// notifications panel's Waiting for You section (<see cref="WaitingGatesView"/>).</summary>
public sealed partial class MainWindow
{
    private static readonly Lazy<ApprovalGateStore> Gates = new(() => new ApprovalGateStore(
        Path.Combine(BuildIdentity.DataDirectory, $"approval-gates{BuildIdentity.DevSuffix}.json"),
        new GlobalChatDecisionHistoryStore(Path.Combine(BuildIdentity.DataDirectory, $"ultron-decisions{BuildIdentity.DevSuffix}.json")),
        GlobalAccess.Shared.IsPrivate, GlobalAccess.Shared.DeliverToWaitingSurface));

    /// <summary>Runs on the UI thread, where the terminals live.</summary>
    internal static object GateFromControl(string method, JsonElement p) =>
        ApprovalGateControl.Handle(method, p, Gates.Value, AskId, GlobalAccess.Shared.Titles);

    /// <summary>The Waiting for You rows, one list for every window, over the workspaces open in any of them.</summary>
    private static readonly Lazy<WaitingGates> Waiting = new(() => new WaitingGates(Gates.Value, () =>
    {
        var open = new Dictionary<Guid, string>();
        foreach (var window in WindowRegistry.Windows)
            foreach (var workspace in window._snapshot.Workspaces)
                open.TryAdd(GlobalIds.For(workspace.Id), window.WorkspaceTitle(workspace));
        return open;
    }, () => TimeSpan.FromMilliseconds(PointerSettings.DoubleClickTime)));

    private static readonly Windows.UI.ViewManagement.UISettings PointerSettings = new();

    /// <summary>The open workspaces or their titles changed, in any window.</summary>
    internal static void NoteWaitingWorkspaces()
    {
        if (Waiting.IsValueCreated) Waiting.Value.WorkspacesChanged();
    }

    /// <summary>Goes to a gate's terminal, in whichever window has it, or to its workspace when the gate names none that is open.</summary>
    private void GoToGate(ApprovalGate gate)
    {
        var workspace = WindowRegistry.Windows.SelectMany(window => window._snapshot.Workspaces).FirstOrDefault(item => GlobalIds.For(item.Id) == gate.WorkspaceId);
        if (workspace is null) return;
        var terminal = workspace.Panes.SelectMany(pane => pane.Surfaces).FirstOrDefault(surface => GlobalIds.For(surface.Id) == gate.SurfaceId)?.Id;
        if ((terminal ?? workspace.SelectedPane?.SelectedSurfaceId) is { } surfaceId) JumpToSurface(surfaceId);
    }
}
