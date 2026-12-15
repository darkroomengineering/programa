using System.Text.Json;

namespace Programa;

/// <summary>`gate.open`, `gate.list` and `gate.resolve`, as on macOS: milestone approval gates for agents to pause at. The gates are
/// kept in approval-gates.json and the resolved decisions in ultron-decisions.json, both in %LOCALAPPDATA%\Programa (a development
/// build adds its suffix, as for session.json). None of the three changes focus or selection.</summary>
public sealed partial class MainWindow
{
    private static readonly Lazy<ApprovalGateStore> Gates = new(() => new ApprovalGateStore(
        Path.Combine(BuildIdentity.DataDirectory, $"approval-gates{BuildIdentity.DevSuffix}.json"),
        new GlobalChatDecisionHistoryStore(Path.Combine(BuildIdentity.DataDirectory, $"ultron-decisions{BuildIdentity.DevSuffix}.json")),
        GlobalAccess.Shared.IsPrivate, GlobalAccess.Shared.DeliverToWaitingSurface));

    /// <summary>Runs on the UI thread, where the terminals live.</summary>
    internal static object GateFromControl(string method, JsonElement p) =>
        ApprovalGateControl.Handle(method, p, Gates.Value, AskId, GlobalAccess.Shared.Titles);
}
