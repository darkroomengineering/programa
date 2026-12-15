namespace Programa;

/// <summary>Agent status for agents that report nothing themselves (Codex, OpenCode, Gemini CLI,
/// Copilot CLI, Cursor Agent, Aider, older Claude Code, Antigravity), read off the screen every 2 seconds with
/// the macOS manifests. A program's own OSC 7501 report or a hook report always wins. Unlike macOS, the
/// shell's process tree says when the agent has exited: a shell with no child is at its prompt. As on macOS,
/// a child process named in a manifest's process_names is that agent too, even before its screen matches;
/// one with no screen states (Antigravity) shows its logo as idle while it runs.</summary>
public sealed partial class MainWindow
{
    private IReadOnlyList<AgentManifest> _manifests = [];
    /// <summary>The agent recognized in each terminal until its shell is back at a prompt.</summary>
    private readonly Dictionary<string, AgentManifest> _detectedAgents = new(StringComparer.Ordinal);

    private void StartAgentDetection()
    {
        _manifests = AgentDetection.Load(Path.Combine(AppContext.BaseDirectory, "AgentDetection"), AgentDetection.UserFolder);
        if (_manifests.Count == 0) return;
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(2);
        timer.Tick += (_, _) => DetectAgents();
        timer.Start();
        Closed += (_, _) => timer.Stop();
    }

    /// <summary>automation.agentScreenDetection, refreshed when settings change.</summary>
    private bool _screenDetection = AppSettings.Load().AgentScreenDetection;

    private void DetectAgents()
    {
        foreach (var closed in _detectedAgents.Keys.Where(id => !_terminals.ContainsKey(id)).ToList()) _detectedAgents.Remove(closed);
        if (!_screenDetection)
        {
            // Turned off: what was read off the screen goes; hook and program reports stay.
            foreach (var id in _detectedAgents.Keys.ToList()) if (_detectedAgents.Remove(id) && _terminals.TryGetValue(id, out var shown)) shown.ReportDetectedState(null, null);
            return;
        }
        var shells = _terminals.Values.Select(terminal => terminal.ShellPid).Where(pid => pid != 0).ToHashSet();
        var children = ProcessTree.ChildrenOf(shells);
        foreach (var terminal in _terminals.Values.ToList())
        {
            var reported = terminal.ProgramStatus is not null || terminal.HookStatus is not null;
            if (reported || !children.TryGetValue(terminal.ShellPid, out var running))
            {
                if (_detectedAgents.Remove(terminal.SurfaceId)) terminal.ReportDetectedState(null, null);
                continue;
            }
            // The last 40 lines are enough for every manifest's anchors and recognition.
            var text = terminal.OutputText(40);
            // A name other tools share (`copilot`, `goose`) only keeps the agent the screen already recognized here.
            var byProcess = AgentDetection.RecognizeProcess(_manifests, running, _detectedAgents.GetValueOrDefault(terminal.SurfaceId)?.Agent);
            if (!_detectedAgents.TryGetValue(terminal.SurfaceId, out var manifest))
            {
                if ((AgentDetection.Recognize(_manifests, text) ?? byProcess) is not { } recognized) continue;
                _detectedAgents[terminal.SurfaceId] = manifest = recognized;
            }
            else if (manifest.States.Length == 0 && byProcess != manifest)
            {
                // A process-only agent ends with its process, even if the shell still runs something else.
                _detectedAgents.Remove(terminal.SurfaceId);
                terminal.ReportDetectedState(null, null);
                continue;
            }
            // No matching pattern keeps the last state, as a spinner frame or redraw can miss every pattern. An agent
            // known by its process and not yet read off the screen shows as idle, as macOS's inferred presence.
            var classified = manifest.States.Length == 0 ? "idle" : manifest.Classify(text);
            if ((classified ?? (terminal.DetectedStatus is null && byProcess == manifest ? "idle" : null)) is { } state) terminal.ReportDetectedState(state, manifest.Agent);
        }
    }
}
