using System.Text.Json;

namespace Programa;

/// <summary>`agent.ask` and `agent.ask.close` (`programa ask` and `programa close-ask`), as on macOS: an agent asks its
/// owner to decide through an Ultra card. An ask binds to the terminal it came from: the pipe's client process must run
/// inside that terminal's shell, so one terminal cannot ask, or close an ask, for another. Neither changes focus.</summary>
public sealed partial class MainWindow
{
    /// <summary>The pipe client's process id, which <see cref="ControlServer"/> sets for these methods; a value the
    /// client sent itself is dropped there.</summary>
    internal const string CallerPidParameter = "_caller_pid";

    private const string AskRules = "Ask a question of at most 1024 bytes and 2 to 5 distinct options of at most 200 bytes each. "
        + "The question may not start with '/'. Each option is one line that starts with a letter or digit, has no runs of "
        + "more than 3 spaces, and is not one of Ultra's own button labels (Ship, Hold, Allow, Deny, Send It, Start, Dismiss, Cancel, Don't Send, Show Me, Open Workspace). "
        + "Neither may contain control or invisible characters.";

    /// <summary>Runs on the UI thread, where the terminals and the cards live.</summary>
    internal static object AskFromControl(string method, JsonElement p)
    {
        var workspaceId = AskId(Text(p, "workspace_id")) ?? throw new ControlException("invalid_params", "workspace_id is required.");
        var surfaceId = AskId(Text(p, "surface_id")) ?? throw new ControlException("invalid_params", "surface_id is required.");
        var caller = p.ValueKind == JsonValueKind.Object && p.TryGetProperty(CallerPidParameter, out var pid) && pid.TryGetUInt32(out var value) ? value : 0;
        if (method == "agent.ask")
        {
            var options = p.TryGetProperty("options", out var list) && list.ValueKind == JsonValueKind.Array
                ? list.EnumerateArray().Select(item => item.ValueKind == JsonValueKind.String ? item.GetString()! : "").ToList()
                : [];
            if (GlobalChatAsks.Validated(Text(p, "question"), options) is not ({ } question, { } valid)) throw new ControlException("invalid_params", AskRules);
            var target = Bind(workspaceId, surfaceId, caller);
            if (target.Session is null) throw new ControlException("unavailable", "No agent session in this terminal for Ultra to reply to");
            return GlobalChatAsks.Shared.Open(question, valid, workspaceId, surfaceId, target) switch
            {
                (GlobalChatAsks.Opened.Opened, { } id) => new { ask_id = Upper(id), workspace_id = Text(p, "workspace_id"), surface_id = Text(p, "surface_id") },
                (GlobalChatAsks.Opened.TooSoon, _) => throw new ControlException("limit_reached", "This terminal asked less than a second ago"),
                _ => throw new ControlException("limit_reached", "Too many open asks. Close one with 'programa close-ask'"),
            };
        }
        var askId = Text(p, "ask_id") is { } raw && Guid.TryParse(raw, out var parsed) ? parsed : throw new ControlException("invalid_params", "ask_id is required.");
        Bind(workspaceId, surfaceId, caller);
        var state = GlobalChatAsks.Shared.Close(askId, workspaceId, surfaceId) ?? throw new ControlException("not_found", "No ask with that id from this terminal");
        return new { ask_id = Upper(askId), closed = state.Status == GlobalChatCardStatus.Closed };
    }

    /// <summary>A terminal id as the CLI sends it from its environment (`workspace-…`, `surface-…`), or as a UUID.</summary>
    internal static Guid? AskId(string? id) =>
        string.IsNullOrEmpty(id) ? null : Guid.TryParseExact(id, "D", out var uuid) ? uuid : GlobalIds.For(id);

    private static string Upper(Guid id) => id.ToString("D").ToUpperInvariant();

    private static GlobalAskTarget Bind(Guid workspaceId, Guid surfaceId, uint caller)
    {
        var target = GlobalAccess.Shared.AskTarget(workspaceId, surfaceId) ?? throw new ControlException("not_found", "Terminal not found, or hidden from Ultra");
        if (caller == 0) throw new ControlException("unavailable", "Could not identify the calling process");
        // The shell's start time pins it, so a reused pid breaks the chain (ControlServer.DescendsFrom).
        var shell = target.ShellPid;
        if (shell == 0 || LeftoverReaper.Describe(shell) is not { } process
            || !ControlServer.DescendsFrom(caller, new Dictionary<uint, long> { [shell] = process.Started }, LeftoverReaper.Describe))
            throw new ControlException("permission_denied", "Only a process running in that terminal can ask from it");
        return target;
    }
}
