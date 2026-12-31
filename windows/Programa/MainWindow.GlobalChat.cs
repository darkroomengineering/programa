using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Programa;

/// <summary>The Global chat's view of every window, as macOS's GlobalWorkspaceAccess: the open
/// workspaces and their terminals (worktree folder rows and sign-in workspaces left out), each
/// terminal's agent, activity and pending prompt, a preview of its output, follow-ups held for 90
/// seconds until the owner confirms them, approvals answered with the agent's own allow-once key, and
/// a journal of what the agents did.</summary>
public sealed partial class MainWindow
{
    private static GlobalChatController? _globalChat;
    private static GlobalChatUsageLimits? _usageLimits;

    /// <summary>Offers to resume agents stopped at their usage limit; made on the UI thread on first use.</summary>
    internal static GlobalChatUsageLimits UsageLimits =>
        _usageLimits ??= new GlobalChatUsageLimits(GlobalAccess.Shared, new DispatcherScheduler(Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread()),
            store: GlobalChatPendingStateStore.Shared, isPrivateWorkspace: GlobalAccess.Shared.IsPrivate);

    /// <summary>Runs an action later on the UI thread's queue.</summary>
    private sealed class DispatcherScheduler(Microsoft.UI.Dispatching.DispatcherQueue queue) : IGlobalChatScheduler
    {
        public IDisposable After(TimeSpan delay, Action action)
        {
            var timer = queue.CreateTimer();
            timer.Interval = delay;
            timer.IsRepeating = false;
            timer.Tick += (_, _) => action();
            timer.Start();
            return new Stop(timer);
        }

        private sealed class Stop(Microsoft.UI.Dispatching.DispatcherQueueTimer timer) : IDisposable
        {
            public void Dispose() => timer.Stop();
        }
    }

    /// <summary>The one Global chat, shared by every window; made on the UI thread on first use.</summary>
    internal static GlobalChatController GlobalChat
    {
        get
        {
            if (_globalChat is not null) return _globalChat;
            var dispatcher = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
            _globalChat = new GlobalChatController(GlobalChatController.DefaultDirectory, GlobalAccess.Shared, new GlobalChatProviderRunner(),
                () => { var settings = AppSettings.Load(); return (settings.GlobalChatPersona, settings.GlobalChatIdentity); },
                action => dispatcher.TryEnqueue(() => action()), GlobalTasks.Shared, GlobalChatAsks.Shared,
                new GlobalChatShips(GlobalAccess.Shared, action => dispatcher.TryEnqueue(() => action()),
                    store: GlobalChatPendingStateStore.Shared, isPrivateWorkspace: GlobalAccess.Shared.IsPrivate), UsageLimits)
            {
                AllowsTyping = () => Companion.ControlWorkspaces,
            };
            return _globalChat;
        }
    }

    /// <summary>The app is quitting: a reply the disk refused gets one more try. Does nothing when no chat ran.</summary>
    internal static void SaveUnsavedGlobalChat() => _globalChat?.SaveUnsaved();

    internal sealed class GlobalAccess : IGlobalWorkspaces, IGlobalShipAccess, IGlobalUsageAccess
    {
        internal static readonly GlobalAccess Shared = new();

        private const int MaximumEvents = 64;
        private readonly record struct Target(Guid WorkspaceId, Guid SurfaceId);
        private sealed record Prompt(GlobalChatPrompt Value, ProgramStatusRecord Record, string? Session, DateTimeOffset ShownAt);
        private sealed record RunnableAgent(string Provider, string Session, uint Pid, string Fingerprint);
        private sealed record Lease(GlobalChatAction Action, RunnableAgent Agent, DateTimeOffset Expiry);

        private readonly List<GlobalChatEvent> _journal = [];
        private long _sequence = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() * 1000;
        private readonly Dictionary<Target, Prompt> _prompts = [];
        private readonly Dictionary<Guid, Lease> _leases = [];
        /// <summary>Workspaces the chat leaves alone: the ones its Sign In opened.</summary>
        private readonly HashSet<string> _private = new(StringComparer.Ordinal);
        internal event Action? PrivacyChanged;

        /// <summary>Leaves the workspace out of the chat from now on. What the chat already holds about it (asks, Ship cards,
        /// usage-limit resumes) is dropped from memory and from the file that keeps them across restarts.</summary>
        internal void MarkPrivate(string workspaceId)
        {
            _private.Add(workspaceId);
            PrivacyChanged?.Invoke();
            var id = GlobalIds.For(workspaceId);
            if (_globalChat is { } chat) chat.PurgePrivateWorkspace(id);
            else
            {
                GlobalChatAsks.Shared.PurgePrivateWorkspace(id);
                _usageLimits?.PurgePrivateWorkspace(id);
            }
            // Cards no object holds yet (the chat starts on first use) are still on disk.
            GlobalChatPendingStateStore.Shared.PurgeWorkspace(id);
        }

        internal bool IsPrivate(string workspaceId) => _private.Contains(workspaceId);

        /// <summary>Whether the chat leaves this workspace alone (a Sign In workspace), by its Global chat id.</summary>
        internal bool IsPrivate(Guid workspaceId) => _private.Any(id => GlobalIds.For(id) == workspaceId);

        /// <summary>The display titles of a workspace and, when named, one of its terminals, for the decision history.
        /// Private workspaces answer too: the caller keeps what it reads out of any persistent record.</summary>
        internal (string? Workspace, string? Surface) Titles(Guid workspaceId, Guid? surfaceId)
        {
            foreach (var window in WindowRegistry.Windows)
                foreach (var workspace in window._snapshot.Workspaces)
                {
                    if (GlobalIds.For(workspace.Id) != workspaceId) continue;
                    var terminal = surfaceId is { } id ? Terminals(window, workspace).FirstOrDefault(item => GlobalIds.For(item.SurfaceId) == id) : null;
                    return (Utf8Text.Bounded(window.WorkspaceTitle(workspace), 256), terminal is null ? null : Utf8Text.Bounded(window.TabTitle(terminal), 256));
                }
            return (null, null);
        }

        /// <summary>Types an approval gate's message into the terminal as the agent's next message, only if the terminal is
        /// shared, not at a sign-in, not stopped at a question or approval, its agent not working, the text acceptable and the
        /// agent one a follow-up can go to (idle, nothing typed there). Says why when it does not.</summary>
        internal ApprovalGateDelivery DeliverToWaitingSurface(Guid workspaceId, Guid surfaceId, string message)
        {
            if (IsPrivate(workspaceId)) return ApprovalGateDelivery.SkippedPrivateWorkspace;
            var target = new Target(workspaceId, surfaceId);
            if (Resolve(target) is not (_, _, var terminal)) return ApprovalGateDelivery.SkippedBusyOrNotWaiting;
            if (terminal.EffectiveStatus?.Kind == "auth") return ApprovalGateDelivery.SkippedAuthPrompt;
            if (ActivePrompt(target, terminal) is not null || terminal.StoppedForInput || terminal.RouteState == "working" || terminal.AgentState.State == "working")
                return ApprovalGateDelivery.SkippedBusyOrNotWaiting;
            if (!GlobalChatFollowUp.Accepts(message)) return ApprovalGateDelivery.SkippedInvalidInput;
            if (Prepare(workspaceId, surfaceId, message) is not { } action) return ApprovalGateDelivery.SkippedBusyOrNotWaiting;
            return Deliver(action) ? ApprovalGateDelivery.Delivered : ApprovalGateDelivery.SkippedDeliveryFailed;
        }

        public IReadOnlyList<GlobalChatWorkspace> Snapshot()
        {
            var live = new HashSet<Target>();
            var seen = new HashSet<string>(StringComparer.Ordinal);
            var result = new List<GlobalChatWorkspace>();
            foreach (var window in OrderedWindows())
                foreach (var workspace in window._snapshot.Workspaces)
                {
                    if (!Visible(window, workspace) || !seen.Add(workspace.Id)) continue;
                    var workspaceGuid = GlobalIds.For(workspace.Id);
                    var surfaces = new List<GlobalChatSurface>();
                    GlobalChatPullRequest? ready = null;
                    foreach (var terminal in Terminals(window, workspace))
                    {
                        var target = new Target(workspaceGuid, GlobalIds.For(terminal.SurfaceId));
                        // The first tab's open pull request whose checks passed, as the macOS sidebar orders them.
                        if (ready is null && window.SurfacePullRequest(terminal.SurfaceId) is { State: "open", Checks: "pass" } pullRequest)
                            ready = new GlobalChatPullRequest(pullRequest.Number, Utf8Text.Bounded(pullRequest.Label, 64), target.SurfaceId);
                        var prompt = ActivePrompt(target, terminal);
                        if (prompt is not null) live.Add(target);
                        surfaces.Add(new GlobalChatSurface(target.SurfaceId, Utf8Text.Bounded(window.TabTitle(terminal), 256),
                            GlobalChatNames.ProviderFor(terminal.EffectiveStatus?.App), Activity(terminal.AgentState.State), prompt));
                    }
                    result.Add(new GlobalChatWorkspace(workspaceGuid, Utf8Text.Bounded(window.WorkspaceTitle(workspace), 256), surfaces, ready));
                }
            foreach (var stale in _prompts.Keys.Where(key => !live.Contains(key)).ToList()) _prompts.Remove(stale);
            return result;
        }

        public GlobalChatTerminal? Terminal(Guid workspaceId, Guid surfaceId)
        {
            // A sign-in prompt's screen is not shown.
            if (Resolve(new Target(workspaceId, surfaceId)) is not (var window, _, var terminal) || terminal.EffectiveStatus?.Kind == "auth") return null;
            terminal.EnsureStarted();
            var text = Utf8Text.Suffix(terminal.OutputText(200), 12 * 1024);
            return new GlobalChatTerminal(workspaceId, surfaceId, Utf8Text.Bounded(window.TabTitle(terminal), 256), text);
        }

        public GlobalChatAction? Prepare(Guid workspaceId, Guid surfaceId, string text)
        {
            var input = text.Trim();
            if (!GlobalChatFollowUp.Accepts(input)) return null;
            if (Resolve(new Target(workspaceId, surfaceId)) is not (var window, var workspace, var terminal) || Runnable(terminal) is not { } agent) return null;
            var action = new GlobalChatAction(Guid.NewGuid(), workspaceId, surfaceId, Utf8Text.Bounded(window.WorkspaceTitle(workspace), 256),
                Utf8Text.Bounded(window.TabTitle(terminal), 256), input);
            var now = DateTimeOffset.UtcNow;
            foreach (var expired in _leases.Where(pair => pair.Value.Expiry <= now).Select(pair => pair.Key).ToList()) _leases.Remove(expired);
            if (_leases.Count >= 16) _leases.Remove(_leases.MinBy(pair => pair.Value.Expiry).Key);
            _leases[action.Id] = new Lease(action, agent, now.AddSeconds(90));
            return action;
        }

        public bool Deliver(GlobalChatAction action)
        {
            if (!_leases.Remove(action.Id, out var lease) || lease.Expiry <= DateTimeOffset.UtcNow || lease.Action != action) return false;
            // The agent must be the same one, idle at the same screen, as when the follow-up was proposed.
            if (Resolve(new Target(action.WorkspaceId, action.SurfaceId)) is not (_, _, var terminal) || Runnable(terminal) != lease.Agent
                || NamedKeys.Parse("enter") is not { } enter) return false;
            try
            {
                terminal.PasteText(lease.Action.Text);
                if (Runnable(terminal) is not { } current || current.Session != lease.Agent.Session || current.Pid != lease.Agent.Pid) return false;
                return terminal.SendNamedKey(enter);
            }
            catch (ControlException) { return false; }
        }

        /// <summary>The terminal an agent's ask binds to: the Claude Code or Codex session its hooks named, busy or not,
        /// and its shell. Null when the terminal is gone or private.</summary>
        internal GlobalAskTarget? AskTarget(Guid workspaceId, Guid surfaceId)
        {
            if (Resolve(new Target(workspaceId, surfaceId)) is not (var window, var workspace, var terminal)) return null;
            var app = terminal.HookStatus?.App;
            var provider = GlobalChatNames.ProviderFor(app);
            var session = HookSession(terminal);
            return new GlobalAskTarget(Utf8Text.Bounded(window.WorkspaceTitle(workspace), 256), Utf8Text.Bounded(window.TabTitle(terminal), 256),
                provider, session, terminal.ShellPid);
        }

        public GlobalUsagePlace? Place(Guid workspaceId, Guid surfaceId) =>
            Resolve(new Target(workspaceId, surfaceId)) is (var window, var workspace, var terminal)
                ? new GlobalUsagePlace(Utf8Text.Bounded(window.WorkspaceTitle(workspace), 256), Utf8Text.Bounded(window.TabTitle(terminal), 256),
                    terminal.RouteState == "working" || terminal.AgentState.State == "working")
                : null;

        public GlobalUsageAgent? Agent(Guid workspaceId, Guid surfaceId)
        {
            if (Resolve(new Target(workspaceId, surfaceId)) is not (_, _, var terminal) || HookSession(terminal) is not { } session
                || GlobalChatNames.ProviderFor(terminal.HookStatus?.App) is not { } provider) return null;
            return new GlobalUsageAgent(provider, session, terminal.ShellPid is 0 ? null : AgentProcess(terminal.ShellPid, provider));
        }

        public string? Screen(Guid workspaceId, Guid surfaceId) =>
            Resolve(new Target(workspaceId, surfaceId)) is (_, _, var terminal) ? terminal.OutputText(60) : null;

        /// <summary>The Claude Code or Codex session the terminal's hooks named, busy or not, as "app:session".</summary>
        private static string? HookSession(TerminalView terminal) =>
            terminal.HookStatus?.App is { } app && GlobalChatNames.ProviderFor(app) is not null && terminal.RoutesFromHooks
                && terminal.RouteWriter is { Length: > 0 } writer ? $"{app}:{writer}" : null;

        public IReadOnlyList<GlobalShipCandidate> Candidates()
        {
            var result = new List<GlobalShipCandidate>();
            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (var window in OrderedWindows())
                foreach (var workspace in window._snapshot.Workspaces)
                {
                    if (!Visible(window, workspace) || !seen.Add(workspace.Id)) continue;
                    var workspaceId = GlobalIds.For(workspace.Id);
                    // Each pull request once, with the first tab that can ship it; one no tab can ship is left out.
                    var offered = new HashSet<(string, int)>();
                    foreach (var terminal in Terminals(window, workspace))
                    {
                        if (ShipBinding(window, terminal) is not { IsReady: true } binding || !offered.Add((binding.RepoSlug, binding.Number))) continue;
                        result.Add(new GlobalShipCandidate(workspaceId, Utf8Text.Bounded(window.WorkspaceTitle(workspace), 256), GlobalIds.For(terminal.SurfaceId),
                            binding, window.ProbedPullRequest(terminal.SurfaceId)?.ProbedAt));
                    }
                }
            return result;
        }

        public bool Visible(Guid workspaceId) =>
            WindowRegistry.Windows.Any(window => window._snapshot.Workspaces.Any(workspace => GlobalIds.For(workspace.Id) == workspaceId && Visible(window, workspace)));

        public GlobalShipBinding? Binding(Guid workspaceId, Guid surfaceId) =>
            Resolve(new Target(workspaceId, surfaceId)) is (var window, _, var terminal) ? ShipBinding(window, terminal) : null;

        private static GlobalShipBinding? ShipBinding(MainWindow window, TerminalView terminal)
        {
            if (window.ProbedPullRequest(terminal.SurfaceId) is not ({ RepoSlug: { } slug, HeadSha: { } head } info, var directory, _)
                || HookSession(terminal) is not { } session) return null;
            return new GlobalShipBinding(info.Number, "PR", head, info.State == "open" && info.Checks == "pass", slug, directory, session);
        }

        public GlobalShipPullRequest? PullRequest(Guid workspaceId, string repoSlug, int number)
        {
            foreach (var window in WindowRegistry.Windows)
                foreach (var workspace in window._snapshot.Workspaces)
                {
                    if (GlobalIds.For(workspace.Id) != workspaceId || !Visible(window, workspace)) continue;
                    foreach (var terminal in Terminals(window, workspace))
                        if (window.ProbedPullRequest(terminal.SurfaceId) is ({ } info, _, _) && info.RepoSlug == repoSlug && info.Number == number)
                            return new GlobalShipPullRequest(info.State, info.HeadSha, info.Checks);
                }
            return null;
        }

        public bool Refresh(Guid workspaceId, Guid surfaceId) =>
            Resolve(new Target(workspaceId, surfaceId)) is (var window, _, var terminal) && window.RefreshPullRequest(terminal.SurfaceId);

        public GlobalShipVerdict Verdict(int number, string repoSlug, string directory, string headSha) =>
            PullRequests.ShipVerdict(number, repoSlug, directory, headSha);

        /// <summary>Gives a started task's agent its prompt: pasted as one block and submitted, once the agent in that
        /// terminal is <paramref name="provider"/>, idle at its prompt with nothing typed. False while it is not.</summary>
        internal bool SendTaskPrompt(Guid workspaceId, Guid surfaceId, GlobalChatProvider provider, string prompt)
        {
            if (Resolve(new Target(workspaceId, surfaceId)) is not (_, _, var terminal) || Runnable(terminal) is not { } agent
                || GlobalChatNames.ProviderFor(agent.Provider) != provider || NamedKeys.Parse("enter") is not { } enter) return false;
            try { terminal.PasteText(prompt); }
            catch (ControlException) { return false; }
            // Pasted, so it is not pasted again; a lost Enter leaves the prompt typed for the owner to send.
            try { terminal.SendNamedKey(enter); }
            catch (ControlException) { }
            return true;
        }

        /// <summary>Answers an approval prompt with the agent's own allow-once key, so the answer does
        /// not depend on where the highlight sits: `y` in Codex, `1` in Claude Code. Escape declines.
        /// Neither key is sent while the person types at the prompt (<see cref="PersonDraft.HoldsAnswer"/>).</summary>
        public bool Answer(Guid promptId, bool allow)
        {
            if (_prompts.FirstOrDefault(pair => pair.Value.Value.Id == promptId) is not { Value: { } stored } match) return false;
            if (Resolve(match.Key) is not (_, _, var terminal) || ActivePrompt(match.Key, terminal) is not { Kind: GlobalChatPromptKind.Permission }
                || terminal.DraftHoldsAnswer(stored.ShownAt)) return false;
            try
            {
                if (!allow) return NamedKeys.Parse("escape") is { } escape && terminal.SendNamedKey(escape);
                if (!CompanionWorkspaceService.ReportsWholeCommand(stored.Value)) return false;
                if ((stored.Record.App switch { "codex" => "y", "claude-code" or "claude" => "1", _ => (string?)null }) is not { } shortcut) return false;
                terminal.SendText(shortcut);
                return true;
            }
            catch (ControlException) { return false; }
        }

        /// <summary>Picks option <paramref name="number"/> in an agent's question menu by pressing that digit, as the owner
        /// would, as macOS's pick: one key with no Enter, only while that question shows from the same hook report, with
        /// no sign-in open, nothing being typed at it and no more options than the menu has, so it can't reach a shell or
        /// an approval.</summary>
        public bool Pick(Guid promptId, int number)
        {
            if (number is < 1 or > 9 || _prompts.FirstOrDefault(pair => pair.Value.Value.Id == promptId) is not { Value: { } stored } match
                || number > (stored.Value.OptionCount ?? 9)) return false;
            if (Resolve(match.Key) is not (_, _, var terminal) || ActivePrompt(match.Key, terminal) is not { Kind: GlobalChatPromptKind.Question }
                || terminal.EffectiveStatus?.Kind == "auth" || terminal.DraftHoldsAnswer(stored.ShownAt)) return false;
            try
            {
                terminal.SendText(number.ToString(System.Globalization.CultureInfo.InvariantCulture));
                return true;
            }
            catch (ControlException) { return false; }
        }

        /// <summary>The keys a reply may press, by their named-key names.</summary>
        internal static readonly IReadOnlySet<string> InputKeys = new HashSet<string>(["enter", "escape", "ctrl-c"], StringComparer.Ordinal);

        /// <summary>Text a reply may type: up to 1 KiB, no control character but a line break.</summary>
        internal static bool AcceptsReply(string text) =>
            text.Length > 0 && Utf8Text.Bytes(text) <= 1024 && !text.Any(c => char.IsControl(c) && c != '\n');

        /// <summary>Types <paramref name="text"/>, then presses <paramref name="key"/>, in a terminal whose agent waits for an
        /// answer the card could not name, as macOS's sendReply. Refused for a terminal that is not waiting, a sign-in,
        /// a typed draft, an agent no hook named, and, with <paramref name="promptId"/>, once another prompt shows.</summary>
        public bool SendReply(Guid workspaceId, Guid surfaceId, string? text, string? key, Guid? promptId)
        {
            var target = new Target(workspaceId, surfaceId);
            if ((text is null && key is null) || (text is not null && !AcceptsReply(text)) || (key is not null && !InputKeys.Contains(key))) return false;
            if (Resolve(target) is not (_, _, var terminal) || !terminal.StoppedForInput || HookSession(terminal) is null
                || terminal.EffectiveStatus?.Kind == "auth" || terminal.HasDraft) return false;
            if (promptId is { } id)
            {
                if (!_prompts.TryGetValue(target, out var prompt) || prompt.Value.Id != id || ActivePrompt(target, terminal) is null) return false;
                if (EnterPicksTheHighlight(prompt.Value.Kind, prompt.Record.App) && (text is not null || key is not ("escape" or "ctrl-c"))) return false;
            }
            try
            {
                if (text is not null) terminal.SendText(text);
                return key is null || (NamedKeys.Parse(key) is { } named && terminal.SendNamedKey(named));
            }
            catch (ControlException) { return false; }
        }

        /// <summary>Codex's approval menu: Enter accepts the highlighted option, which may be more than allow once.</summary>
        private static bool EnterPicksTheHighlight(GlobalChatPromptKind kind, string? app) =>
            kind == GlobalChatPromptKind.Permission && GlobalChatNames.ProviderFor(app) == GlobalChatProvider.Codex;

        /// <summary>Whether live view input may answer a prompt, as macOS's GlobalChatAnswerGate.accepts: at a Codex approval only
        /// Escape and Ctrl+C, because the keyboard's Enter and Allow (Enter) are the same key. The card's Allow types `y`.</summary>
        internal static bool AnswersPrompt(LiveTerminalInput input, GlobalChatPromptKind kind, string? app) => !EnterPicksTheHighlight(kind, app)
            || input is LiveTerminalInput.Key { Value: LiveTerminalKey.Escape or LiveTerminalKey.CtrlC } or LiveTerminalInput.Control { Letter: "c" };

        private readonly List<Guid> _deliveredInputs = [];

        /// <summary>The visible screen of one terminal for the phone's live view, or why there is none, as macOS's
        /// liveScreen. A null <paramref name="surfaceId"/> names the workspace's focused terminal. Refuses the terminals
        /// <see cref="Terminal"/> refuses: private, gone, or at a sign-in.</summary>
        internal LiveTerminalFrame LiveScreen(Guid workspaceId, Guid? surfaceId)
        {
            if (LiveTarget(workspaceId, surfaceId) is not (var window, var terminal)) return new LiveTerminalFrame.End(LiveTerminalEnd.Unavailable);
            if (terminal.EffectiveStatus?.Kind == "auth") return new LiveTerminalFrame.End(LiveTerminalEnd.AuthPrompt);
            terminal.EnsureStarted();
            if (terminal.ScreenText() is not { } text) return new LiveTerminalFrame.End(LiveTerminalEnd.Unavailable);
            var grid = terminal.GridMetrics;
            return new LiveTerminalFrame.Screen(new LiveTerminalScreen(GlobalIds.For(terminal.SurfaceId), Utf8Text.Bounded(window.TabTitle(terminal), 256),
                Utf8Text.Suffix(text, 48 * 1024), grid?.Columns, grid?.Rows, terminal.StyledScreen()));
        }

        private (MainWindow Window, TerminalView Terminal)? LiveTarget(Guid workspaceId, Guid? surfaceId)
        {
            if (surfaceId is { } id) return Resolve(new Target(workspaceId, id)) is (var window, _, var terminal) ? (window, terminal) : null;
            foreach (var window in WindowRegistry.Windows)
                foreach (var workspace in window._snapshot.Workspaces)
                {
                    if (GlobalIds.For(workspace.Id) != workspaceId || !Visible(window, workspace)) continue;
                    var focused = workspace.Panes.FirstOrDefault(pane => pane.Id == workspace.SelectedPaneId)?.SelectedSurface?.Id;
                    var terminal = (focused is null ? null : window._terminals.GetValueOrDefault(focused)) ?? Terminals(window, workspace).FirstOrDefault();
                    return terminal is null ? null : (window, terminal);
                }
            return null;
        }

        /// <summary>Types the phone's live view input into a terminal as surface.send_text, send_paste and send_key do,
        /// with no focus change, as macOS's deliver: once per id, and refused for a gone or private terminal and while a
        /// sign-in is up.</summary>
        public bool DeliverInput(Guid workspaceId, Guid surfaceId, LiveTerminalInput input, Guid id) => DeliverInput(workspaceId, surfaceId, input, id, null);

        /// <summary>The same for input that answers <paramref name="promptId"/>: refused once that prompt is gone, while
        /// the person types at it (<see cref="PersonDraft.HoldsAnswer"/>), and when it cannot answer it (<see cref="AnswersPrompt"/>).</summary>
        internal bool DeliverInput(Guid workspaceId, Guid surfaceId, LiveTerminalInput input, Guid id, Guid? promptId)
        {
            if (_deliveredInputs.Contains(id)) return true;
            var target = new Target(workspaceId, surfaceId);
            if (!input.IsAcceptable || Resolve(target) is not (_, _, var terminal) || terminal.EffectiveStatus?.Kind == "auth") return false;
            if (promptId is { } expected && (ActivePrompt(target, terminal) is not { } shown || shown.Id != expected
                || !AnswersPrompt(input, shown.Kind, _prompts[target].Record.App) || terminal.DraftHoldsAnswer(_prompts[target].ShownAt))) return false;
            try
            {
                switch (input)
                {
                    case LiveTerminalInput.Text text: terminal.SendText(text.Value); break;
                    case LiveTerminalInput.Paste paste: terminal.PasteText(paste.Value); break;
                    case LiveTerminalInput.Key key:
                        if (NamedKeys.Parse(KeyName(key.Value)) is not { } named || !terminal.SendNamedKey(named)) return false;
                        break;
                    case LiveTerminalInput.Control control:
                        if (NamedKeys.Parse($"ctrl+{control.Letter}") is not { } chord || !terminal.SendNamedKey(chord)) return false;
                        break;
                    default: return false;
                }
            }
            catch (ControlException) { return false; }
            _deliveredInputs.Add(id);
            if (_deliveredInputs.Count > 64) _deliveredInputs.RemoveRange(0, _deliveredInputs.Count - 64);
            return true;
        }

        /// <summary>The named key a live view key presses (LiveTerminalKey.name).</summary>
        internal static string KeyName(LiveTerminalKey key) => key switch
        {
            LiveTerminalKey.CtrlC => "ctrl+c",
            LiveTerminalKey.CtrlD => "ctrl+d",
            _ => key.ToString().ToLowerInvariant(),
        };

        /// <summary>The journal, without questions that are no longer showing.</summary>
        public IReadOnlyList<GlobalChatEvent> Events() =>
            _journal.Where(item => item.Kind != GlobalChatEventKind.NeedsInput
                || (Resolve(new Target(item.WorkspaceId, item.SurfaceId)) is (_, _, var terminal) && ActivePrompt(new Target(item.WorkspaceId, item.SurfaceId), terminal) is not null)).ToList();

        /// <summary>agent.needs_input with a kind: the prompt the hook just reported, until it is answered.</summary>
        internal void NotePrompt(MainWindow window, WorkspaceSnapshot workspace, TerminalView terminal, string? kind, string text)
        {
            if (_private.Contains(workspace.Id) || terminal.HookStatus is not { State: "blocked" } record) return;
            GlobalChatPromptKind? valueKind = kind switch { "question" => GlobalChatPromptKind.Question, "permission" => GlobalChatPromptKind.Permission, _ => null };
            if (valueKind is null || GlobalChatNames.ProviderFor(record.App) is null) return;
            var target = new Target(GlobalIds.For(workspace.Id), GlobalIds.For(terminal.SurfaceId));
            // Hidden characters show as markers and a cut ends in "…", so a card never reads as another command.
            var normalized = GlobalChatDiffs.Revealed(text);
            if (_prompts.TryGetValue(target, out var current) && current.Value.Kind == valueKind && current.Value.Text == normalized)
            {
                if (ReferenceEquals(current.Record, record)) return;
                // Reported again while the person types at it: still the same prompt, so the phone's answer keeps waiting.
                if (current.Record.App == record.App && current.Session == terminal.RouteWriter && terminal.DraftKeepsPrompt(current.ShownAt))
                {
                    _prompts[target] = current with { Record = record };
                    return;
                }
            }
            _prompts[target] = new Prompt(new GlobalChatPrompt(Guid.NewGuid(), valueKind.Value, normalized), record, terminal.RouteWriter, DateTimeOffset.Now);
            _journal.RemoveAll(item => item.Kind == GlobalChatEventKind.NeedsInput && item.WorkspaceId == target.WorkspaceId && item.SurfaceId == target.SurfaceId);
            Append(GlobalChatEventKind.NeedsInput, window, workspace, terminal);
        }

        /// <summary>A hook's report: a finished or aborted turn, or the state moving to working or idle.</summary>
        internal void NoteHookChange(MainWindow window, WorkspaceSnapshot workspace, TerminalView terminal, string? previous, string? eventType,
            string? stopReason = null)
        {
            if (_private.Contains(workspace.Id)) return;
            var target = new Target(GlobalIds.For(workspace.Id), GlobalIds.For(terminal.SurfaceId));
            UsageLimits.NoteHook(target.WorkspaceId, target.SurfaceId, eventType, stopReason, terminal.RouteState, previous);
            if (ActivePrompt(target, terminal) is null) _prompts.Remove(target);
            // A new turn means the agent got its next message some other way, so its open ask is moot, as is one
            // whose session ended.
            if (eventType is "turn.started" or "session.exited" || (previous == "idle" && terminal.RouteState == "working"))
                GlobalChatAsks.Shared.Supersede(target.WorkspaceId, target.SurfaceId);
            switch (eventType)
            {
                case "turn.completed": Append(GlobalChatEventKind.Completed, window, workspace, terminal); break;
                case "turn.aborted": Append(GlobalChatEventKind.Failed, window, workspace, terminal); break;
                default:
                    var state = terminal.RouteState;
                    if (state is null || state == previous) return;
                    if (state == "working") Append(GlobalChatEventKind.Working, window, workspace, terminal);
                    else if (state == "idle") Append(previous == "working" ? GlobalChatEventKind.Completed : GlobalChatEventKind.Idle, window, workspace, terminal);
                    break;
            }
        }

        private void Append(GlobalChatEventKind kind, MainWindow window, WorkspaceSnapshot workspace, TerminalView terminal)
        {
            var (workspaceId, surfaceId) = (GlobalIds.For(workspace.Id), GlobalIds.For(terminal.SurfaceId));
            if (_journal.LastOrDefault(item => item.WorkspaceId == workspaceId && item.SurfaceId == surfaceId)?.Kind == kind) return;
            _journal.Add(new GlobalChatEvent(++_sequence, kind, DateTimeOffset.UtcNow, workspaceId, surfaceId,
                Utf8Text.Bounded(window.WorkspaceTitle(workspace), 256), Utf8Text.Bounded(window.TabTitle(terminal), 256), null));
            if (_journal.Count > MaximumEvents) _journal.RemoveRange(0, _journal.Count - MaximumEvents);
        }

        private GlobalChatPrompt? ActivePrompt(Target target, TerminalView terminal) =>
            _prompts.TryGetValue(target, out var prompt) && ReferenceEquals(terminal.HookStatus, prompt.Record) && terminal.StoppedForInput
                && !terminal.PromptClosedHere(prompt.ShownAt) ? prompt.Value : null;

        /// <summary>An agent a follow-up can go to: a Claude Code or Codex session the hooks named, idle
        /// and not stopped for input, running under the terminal's shell, with nothing typed there.</summary>
        private static RunnableAgent? Runnable(TerminalView terminal)
        {
            if (terminal.AgentState.State != "idle" || terminal.StoppedForInput || terminal.HasDraft || !terminal.RoutesFromHooks
                || terminal.HookStatus?.App is not { } app || GlobalChatNames.ProviderFor(app) is not { } provider
                || terminal.RouteWriter is not { Length: > 0 } session || terminal.ShellPid is 0 || AgentProcess(terminal.ShellPid, provider) is not { } pid) return null;
            return new RunnableAgent(app, session, pid, Fingerprint(terminal.OutputText(50)));
        }

        /// <summary>The agent's process under the shell: claude.exe or codex.exe (or the node.exe an npm
        /// install runs), at most four levels down.</summary>
        internal static uint? AgentProcess(uint shell, GlobalChatProvider provider)
        {
            var processes = ProcessTree.Snapshot();
            var level = new List<uint> { shell };
            uint? runtime = null;
            for (var depth = 0; depth < 4 && level.Count > 0; depth++)
            {
                var next = processes.Where(pair => pair.Key != pair.Value.Parent && level.Contains(pair.Value.Parent)).ToList();
                foreach (var (pid, process) in next)
                {
                    if (IsAgentImage(process.Name, provider)) return pid;
                    if (runtime is null && process.Name.Equals("node.exe", StringComparison.OrdinalIgnoreCase)) runtime = pid;
                }
                level = next.Select(pair => pair.Key).ToList();
            }
            return runtime;
        }

        internal static bool IsAgentImage(string name, GlobalChatProvider provider)
        {
            var stem = Path.GetFileNameWithoutExtension(name).ToLowerInvariant();
            return provider == GlobalChatProvider.Codex ? stem == "codex" || stem.StartsWith("codex-", StringComparison.Ordinal) : stem == "claude";
        }

        private static GlobalChatActivity? Activity(string? state) => state switch
        {
            "working" => GlobalChatActivity.Working,
            "blocked" => GlobalChatActivity.Blocked,
            "idle" => GlobalChatActivity.Idle,
            _ => null,
        };

        /// <summary>The active window first, then the others in the order they opened.</summary>
        private static IEnumerable<MainWindow> OrderedWindows() =>
            WindowRegistry.Current is { } current ? WindowRegistry.Windows.OrderBy(window => window == current ? 0 : 1) : WindowRegistry.Windows;

        private bool Visible(MainWindow window, WorkspaceSnapshot workspace) => !window.IsWorktreeFolder(workspace) && !_private.Contains(workspace.Id);

        private static IEnumerable<TerminalView> Terminals(MainWindow window, WorkspaceSnapshot workspace) =>
            workspace.Panes.SelectMany(pane => pane.Surfaces).Select(surface => window._terminals.GetValueOrDefault(surface.Id)).OfType<TerminalView>();

        /// <summary>A terminal the phone may read the diff of, as macOS's diffDirectory: shared, still open, and not at a
        /// sign-in. Null otherwise.</summary>
        internal (MainWindow Window, TerminalView Terminal)? DiffTarget(Guid workspaceId, Guid surfaceId) =>
            Resolve(new Target(workspaceId, surfaceId)) is (var window, _, var terminal) && terminal.EffectiveStatus?.Kind != "auth"
                ? (window, terminal) : null;

        /// <summary>A shared terminal by its Global chat ids: not private, not a worktree folder row, still open.</summary>
        internal (MainWindow Window, WorkspaceSnapshot Workspace, TerminalView Terminal)? Find(Guid workspaceId, Guid surfaceId) =>
            Resolve(new Target(workspaceId, surfaceId));

        /// <summary>Whether the phone may see <paramref name="workspace"/> at all.</summary>
        internal bool Shows(MainWindow window, WorkspaceSnapshot workspace) => Visible(window, workspace);

        /// <summary>The prompt showing in a terminal right now, as the hook reported it; null when none is.</summary>
        internal GlobalChatPrompt? PromptFor(Guid workspaceId, Guid surfaceId) =>
            Resolve(new Target(workspaceId, surfaceId)) is (_, _, var terminal) ? ActivePrompt(new Target(workspaceId, surfaceId), terminal) : null;

        private (MainWindow Window, WorkspaceSnapshot Workspace, TerminalView Terminal)? Resolve(Target target)
        {
            foreach (var window in WindowRegistry.Windows)
                foreach (var workspace in window._snapshot.Workspaces)
                {
                    if (GlobalIds.For(workspace.Id) != target.WorkspaceId || !Visible(window, workspace)) continue;
                    if (Terminals(window, workspace).FirstOrDefault(terminal => GlobalIds.For(terminal.SurfaceId) == target.SurfaceId) is { } found) return (window, workspace, found);
                }
            return null;
        }
    }
}
