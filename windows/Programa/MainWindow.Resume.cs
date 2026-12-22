using System.Text.Json;

namespace Programa;

/// <summary>Resume Agent Session, as on macOS: each terminal remembers the last Claude Code session it
/// ran (saved with the session, since agents do not survive a quit on Windows), and the palette's
/// Resume Agent Session or `programa resume` types its resume command at the shell prompt.</summary>
public sealed partial class MainWindow
{
    /// <summary>Called on each status change: a Claude Code turn that ended names its session, guessed
    /// from Claude's store only when no hook reported it (Claude started without the `claude` function).</summary>
    private void NoteAgentSession(TerminalView terminal)
    {
        // app.reapLeftoverAgentProcesses: what runs under the shell now is a Claude Code session.
        // Header changes come often (spinner titles), so settings.json is read only for a shell not watched yet.
        if (terminal.EffectiveStatus is { App: "claude-code" } && terminal.ShellPid is not 0 and var shell)
        {
            if (!LeftoverReaper.Watching(shell) && AppSettings.Load().ReapLeftoverAgentProcesses) LeftoverReaper.Watch(shell);
            LeftoverReaper.MarkAgents(shell);
        }
        if (terminal.EffectiveStatus is not { App: "claude-code", State: not "working" } || terminal.Cwd is not { } cwd) return;
        if (terminal.AgentSessionFromHook) return;
        if (AgentSessions.LatestClaude(cwd) is { } session) terminal.LastAgentSession = session;
    }

    /// <summary>Whether an agent in this window is working or waiting on you, for app.keepMacAwake (AwakeKeeper).</summary>
    internal bool HasActiveAgent() => _terminals.Values.Any(terminal => terminal.AgentState.State is "working" or "blocked");

    /// <summary>Puts each new terminal's shell in a reaper job every 3 seconds while app.reapLeftoverAgentProcesses
    /// is on, so what a Claude session starts is recorded from its first process.</summary>
    private void StartLeftoverReaper()
    {
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(3);
        timer.Tick += (_, _) =>
        {
            var unwatched = _terminals.Values.Select(terminal => terminal.ShellPid).Where(pid => pid != 0 && !LeftoverReaper.Watching(pid)).ToList();
            if (unwatched.Count == 0 || !AppSettings.Load().ReapLeftoverAgentProcesses) return;
            foreach (var pid in unwatched) LeftoverReaper.Watch(pid);
        };
        timer.Start();
        Closed += (_, _) => timer.Stop();
    }

    /// <summary>`agent.event`, from the agent hooks and `programa agent-event`: session.started records
    /// the exact session Claude runs in the terminal; session.exited keeps it for resume. Every event
    /// reports its state, as macOS does, and the result names it.</summary>
    private object AgentEventFromControl(JsonElement p)
    {
        var eventType = Text(p, "event_type")?.Trim().ToLowerInvariant() ?? "";
        if (!AgentEventStates.TryGetValue(eventType, out var state))
            throw new ControlException("invalid_params", "Invalid event_type — use: " + string.Join(", ", AgentEventStates.Keys));
        var (workspace, _, surfaceId) = SurfaceTarget(p);
        var terminal = TerminalFor(workspace.Id, surfaceId);
        if (eventType == "session.started" && Text(p, "session_id") is { } id && AgentSessions.IsSessionId(id))
        {
            terminal.LastAgentSession = new AgentSession(Text(p, "provider") ?? "claude", id, terminal.Cwd);
            terminal.AgentSessionFromHook = true;
        }
        // A session the hooks opened and never closed, when the shell shows a prompt again, was killed.
        if (eventType == "session.started") terminal.HookSessionOpen = true;
        else if (eventType == "session.exited") terminal.HookSessionOpen = false;
        if (eventType == "session.started") terminal.HideInterruptedBanner();
        // The state the event means (docs/plans/agent-events.md); session.exited clears it. The hooks'
        // provider "claude" is the badge's "claude-code", which their state reports name.
        var provider = Text(p, "provider") is "claude" ? "claude-code" : Text(p, "provider");
        var previous = terminal.RouteState;
        terminal.ReportHookState(state, provider, Text(p, "session_id"), false, false);
        GlobalAccess.Shared.NoteHookChange(this, workspace, terminal, previous, eventType, Text(p, "stop_reason"));
        return state is null
            ? new { workspace_id = workspace.Id, surface_id = surfaceId, event_type = eventType }
            : new { workspace_id = workspace.Id, surface_id = surfaceId, event_type = eventType, state, source = "hooks" };
    }

    /// <summary>The interrupted-agent banner, as on macOS: shown only when the terminal has a session to
    /// resume (a Claude session whose transcript still exists). Resume types the resume command once the
    /// shell is at its prompt; while something runs there it does nothing and the bar stays.</summary>
    private void OnAgentInterrupted(TerminalView terminal)
    {
        if (terminal.LastAgentSession is not { } session || (session.Provider == "claude" && !AgentSessions.ClaudeTranscriptExists(session.Id))) return;
        terminal.ShowInterruptedBanner(TerminalView.AgentBrand(session.Provider), () =>
        {
            if (IsBusy(terminal) || terminal.LastAgentSession is not { } current) return false;
            terminal.SendText(AgentSessions.ResumeCommand(current, terminal.WorkingDirectory) + "\r");
            terminal.FocusTerminal();
            return true;
        });
    }

    /// <summary>Each agent event's state, as macOS's AgentEventNormalizer.</summary>
    internal static readonly IReadOnlyDictionary<string, string?> AgentEventStates = new Dictionary<string, string?>(StringComparer.Ordinal)
    {
        ["session.started"] = "idle", ["session.exited"] = null,
        ["turn.started"] = "working", ["turn.completed"] = "idle", ["turn.aborted"] = "idle",
        ["request.opened"] = "blocked", ["request.resolved"] = "working",
        ["user-input.requested"] = "blocked", ["user-input.resolved"] = "working",
        ["item.started"] = "working", ["item.completed"] = "working",
    };

    /// <summary>Whether the terminal's shell runs anything (an agent, a build) instead of sitting at its prompt.</summary>
    private static bool IsBusy(TerminalView terminal) =>
        terminal.ShellPid != 0 && ProcessTree.ChildrenOf(new HashSet<uint> { terminal.ShellPid }).Count > 0;

    /// <summary>`surface.resume_agent`: the recorded (or given) session's resume command, typed and
    /// submitted unless `print`. Refused while something runs in the terminal.</summary>
    private object ResumeAgentFromControl(JsonElement p)
    {
        var (workspace, _, surfaceId) = SurfaceTarget(p);
        var terminal = TerminalFor(workspace.Id, surfaceId);
        AgentSession? session = terminal.LastAgentSession;
        if (Text(p, "session") is { } id)
        {
            if (!AgentSessions.IsSessionId(id)) throw new ControlException("invalid_params", $"'{id}' is not a session id.");
            var provider = Text(p, "provider") ?? (session?.Id == id ? session.Provider : "claude");
            if (provider is not ("claude" or "codex" or "opencode")) throw new ControlException("invalid_params", $"provider '{provider}' is not claude, codex or opencode.");
            session = new AgentSession(provider, id, session?.Id == id ? session.Cwd : null);
        }
        if (session is null) throw new ControlException("not_found", "No agent session was recorded for this terminal.");
        var command = AgentSessions.ResumeCommand(session, terminal.WorkingDirectory);
        if (Flag(p, "print")) return new { command, sent = false };
        // Held at launch (app.resumeAgentsAfterRestore): asking for that session starts it now; its line is typed once.
        if (session == terminal.LastAgentSession && AgentResumeLaunchGate.Current?.Release(surfaceId) == true) return new { command, sent = true };
        if (IsBusy(terminal) || AgentResumeLaunchGate.Current?.Holds(surfaceId) == true)
            throw new ControlException("unavailable", "Something is still running in this terminal; resume once it is back at its prompt.");
        terminal.SendText(command + "\r");
        return new { command, sent = true };
    }

    private void ResumeAgentFromPalette(TerminalView terminal)
    {
        if (terminal.LastAgentSession is not { } session || IsBusy(terminal)) return;
        // One held at launch only needs letting go.
        if (AgentResumeLaunchGate.Current?.Release(terminal.SurfaceId) != true)
            terminal.SendText(AgentSessions.ResumeCommand(session, terminal.WorkingDirectory) + "\r");
        terminal.FocusTerminal();
    }
}
