using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Programa;

/// <summary>Walkthrough scenes for agents that wait on you: first-run help, agent errors and approval prompts, and a
/// mission's progress in a chosen workspace. Agents are stand-ins: terminals printing synthetic OSC 7501 reports.</summary>
public sealed partial class MainWindow
{
    /// <summary>The macOS app's English strings (Resources/Localizable.xcstrings) the Windows names must match.</summary>
    private static readonly (string MacKey, string Mac, string WindowsKey)[] MacActionNames =
    [
        ("titlebar.notifications.accessibilityLabel", "Notifications", "Notifications"),
        ("menu.notifications.markAllRead", "Mark All Read", "MarkAllRead"),
        ("notifications.clearAll", "Clear All", "ClearAll"),
        ("notifications.jumpToLatestUnread", "Jump to Latest Unread", "JumpToLatestUnread"),
        ("notifications.clear", "Clear notification", "ClearNotification"),
        ("notificationsPopover.markRead", "Mark as Read", "MarkAsRead"),
        ("statusMenu.blockedAgents.other", "%lld agents blocked", "BlockedAgentsOther"),
        ("sidebar.agentIndicator.needsInput", "Needs input", "AgentNeedsInput"),
        ("sidebar.agentIndicator.error", "Error", "AgentError"),
        ("notification.programStatus.blockedAuth", "Sign in to continue. Open the terminal for instructions.", "NotifyNeedsSignIn"),
        ("notification.programStatus.blocked", "Work paused. Open the terminal to see what’s needed.", "NotifyNeedsInput"),
        ("notification.programStatus.blockedPermission", "Review the request in the terminal. Opening it grants no access.", "NotifyNeedsPermission"),
        ("notification.programStatus.error", "Action failed. Check the terminal for details before you retry.", "NotifyFailed"),
        ("sidebar.help.button", "Help", "Help"),
        ("sidebar.help.welcome", "Welcome to Programa!", "HelpWelcome"),
    ];

    private sealed record WalkthroughAgent(string Title, string Report, string State, string Message, string BodyKey, string WorkspaceId = "", string SurfaceId = "");

    private async Task FirstRunApprovalsScene(WalkthroughRun run)
    {
        run.Begin("fixtures");
        var agents = new List<WalkthroughAgent>
        {
            new("docs-site", "state=blocked:kind=auth:app=claude", "blocked", "Sign in to GitHub to push docs-site", "NotifyNeedsSignIn"),
            new("data-import", "state=blocked:app=codex", "blocked", "Paused before importing 1,200 rows into staging", "NotifyNeedsInput"),
            new("api-service", "state=blocked:kind=permission:app=claude", "blocked",
                "Run: git push --force origin main. Target: api-service. This rewrites the remote main branch.", "NotifyNeedsPermission"),
            new("release-build", "state=error:app=codex", "error", "npm publish failed: version 2.4.0 already exists", "NotifyFailed"),
        };
        for (var index = 0; index < agents.Count; index++)
        {
            var (workspaceId, surfaceId) = WalkthroughWorkspace(agents[index].Title, _walkthroughFixtures, WalkthroughStatusCommand(agents[index].Report, agents[index].Message));
            agents[index] = agents[index] with { WorkspaceId = workspaceId, SurfaceId = surfaceId };
        }
        foreach (var agent in agents)
            run.Assert($"{agent.Title} reports {agent.State}", await WalkthroughRun.Until(() => _terminals[agent.SurfaceId].ProgramStatus?.State == agent.State, 25000),
                agent.State, _terminals[agent.SurfaceId].ProgramStatus?.State ?? "no report");
        run.Assert("each one posts a notification", await WalkthroughRun.Until(() => _notifications.Items.Count >= agents.Count, 10000),
            agents.Count.ToString(), _notifications.Items.Count.ToString());
        var api = agents[2];
        var apiTerminal = _terminals[api.SurfaceId];
        var gate = (Dictionary<string, object?>)GateFromControl("gate.open", JsonSerializer.SerializeToElement(new
        {
            workspace_id = api.WorkspaceId, title = "Push to main", summary = "Force-push the release branch to main",
            receipts = new[] { new { kind = "command", summary = "Planned push", command = "git push --force origin main" } },
        }));
        var gateId = gate["gate_id"] as string;
        run.Note($"approval gate {gateId} opened for api-service through gate.open");

        run.Begin("sidebar");
        foreach (var agent in agents)
        {
            if (!_sidebarRows.TryGetValue(agent.WorkspaceId, out var row)) { run.Assert($"{agent.Title} has a sidebar row", false); continue; }
            if (agent.State == "blocked")
            {
                run.Equal($"{agent.Title}: row name", $"{agent.Title}, {Localizer.Get("AgentNeedsInput")}", WalkthroughRun.Name(row.Item));
                run.Equal($"{agent.Title}: the agent's exact words show under it", agent.Message, row.Message.Text);
                // The line is one trimmed row; the whole command, target and consequence must still reach people.
                run.Equal($"{agent.Title}: a screen reader hears the agent's exact words", agent.Message, WalkthroughRun.HelpText(row.Item));
                run.Equal($"{agent.Title}: hovering the line shows all of it", agent.Message, ToolTipService.GetToolTip(row.Message) as string);
                if (row.Message.IsTextTrimmed) run.Note($"{agent.Title}: the sidebar line is cut off at this width");
            }
            else
            {
                // A finished or failed agent gives its line to the newer notification (SidebarRowModel.PickStatus).
                run.Equal($"{agent.Title}: row name", $"{agent.Title}, {Localizer.Get(agent.BodyKey)}", WalkthroughRun.Name(row.Item));
                run.Equal($"{agent.Title}: the failure shows under it", Localizer.Get(agent.BodyKey), row.Message.Text);
                run.Note($"{agent.Title}: the agent's own words (\"{agent.Message}\") give way to the notification text in the sidebar");
            }
        }
        await run.Capture("sidebar");

        run.Begin("notifications by keyboard");
        var bell = run.Named<AppBarButton>(Localizer.Get("Notifications"));
        var shortcut = ShortcutSettings.Display(_shortcuts.Values["show_notifications"]);
        run.Assert("the bell has an accessible name", bell is not null, Localizer.Get("Notifications"), "missing");
        run.Contains("the bell's tooltip names its shortcut", shortcut, bell is null ? null : ToolTipService.GetToolTip(bell) as string);
        var screenBefore = WalkthroughScreen(apiTerminal);
        await run.Press(VirtualKey.I, VirtualKey.Control, VirtualKey.Shift);
        ListView? list = null;
        run.Assert($"{shortcut} opens the notifications panel", await WalkthroughRun.Until(() => (list = run.InPopups<ListView>().FirstOrDefault()) is not null && list.Items.Count >= agents.Count, 5000));
        if (list is null || run.PopupOf(list) is not { } panel) return;
        var names = list.Items.OfType<ListViewItem>().Select(WalkthroughRun.Name).ToList();
        foreach (var agent in agents)
            run.Equal($"{agent.Title}: one entry names its state", "1", names.Count(name => name.Contains(Localizer.Get(agent.BodyKey), StringComparison.Ordinal)).ToString());
        run.Equal("the four entries read differently", agents.Count.ToString(), names.Distinct().Count().ToString());
        run.Note("notification entries: " + string.Join(" | ", names));
        run.Note("first focus in the panel: " + WalkthroughRun.Name(run.Focused));
        var panelNames = run.Find<Button>(panel).Select(WalkthroughRun.Name).ToList();
        run.Note("panel buttons: " + string.Join(" | ", panelNames));
        await run.Capture("panel", panel);
        var focusPath = new List<string>();
        for (var index = 0; index < 8 && run.Focused is not ListViewItem && WalkthroughInside(run.Focused, panel); index++)
        {
            await run.Press(VirtualKey.Tab);
            focusPath.Add(WalkthroughRun.Name(run.Focused));
        }
        run.Note("Tab order into the list: " + string.Join(" | ", focusPath));
        run.Assert("Tab reaches the notification list", run.Focused is ListViewItem, "a notification entry", WalkthroughRun.Name(run.Focused));
        var permission = Localizer.Get(api.BodyKey);
        for (var index = 0; index < agents.Count && !WalkthroughRun.Name(run.Focused).Contains(permission, StringComparison.Ordinal); index++)
            await run.Press(VirtualKey.Down);
        run.Contains("Down reaches the approval request", permission, WalkthroughRun.Name(run.Focused));

        run.Begin("a suggestion never becomes an approval");
        await run.Press(VirtualKey.Enter);
        run.Assert("Enter goes to the terminal that asked", await WalkthroughRun.Until(() => SelectedWorkspace()?.Id == api.WorkspaceId, 5000),
            api.WorkspaceId, SelectedWorkspace()?.Id);
        run.Equal("the request is still waiting", "blocked/permission", $"{apiTerminal.ProgramStatus?.State}/{apiTerminal.ProgramStatus?.Kind}");
        WalkthroughUntyped(run, "nothing was typed into it", screenBefore, apiTerminal);
        run.Equal("the approval gate is still pending", "pending", Gates.Value.List().FirstOrDefault()?.State.WireKind);
        await run.Capture("after-opening");

        run.Begin("draft survives, agents wait");
        run.Assert("focus is in the terminal", run.Focused is not null && WalkthroughInside(run.Focused, apiTerminal), "the api-service terminal", WalkthroughRun.Name(run.Focused));
        await run.Type("yes, but only after review");
        run.Assert("the typed reply is a draft", apiTerminal.HasDraft);
        string? refusal = null;
        try { await PromptFromControlAsync(JsonSerializer.SerializeToElement(new { surface_id = api.SurfaceId, text = "echo agent-command", timeout_ms = 3000 })); }
        catch (ControlException error) { refusal = error.Code; }
        run.Equal("an agent's command is refused while the request waits", "agent_awaiting_approval", refusal);
        await run.Press(VirtualKey.I, VirtualKey.Control, VirtualKey.Shift);
        await WalkthroughRun.Until(() => run.InPopups<ListView>().Any(), 3000);
        await run.Press(VirtualKey.Escape);
        run.Assert("Escape cancels the panel", await WalkthroughRun.Until(() => !run.InPopups<ListView>().Any(), 3000));
        run.Assert("the draft survives the agent's refused command and the cancelled panel", apiTerminal.HasDraft);
        run.Assert("the agent's command never reached the terminal", apiTerminal.ScreenText()?.Contains("agent-command", StringComparison.Ordinal) != true,
            "no agent-command", apiTerminal.ScreenText());
        run.Equal("the approval gate is still pending", "pending", Gates.Value.List().FirstOrDefault()?.State.WireKind);
        run.PlatformGap("Approval gates on screen", "Windows has no window for approval gates (windows/README.md): gate.open, gate.list and gate.resolve work over the control pipe only, so the gate's command, target and consequence are not shown on the desktop.");
        run.PlatformGap("Approval prompts in Global chat", "The Windows desktop shows no Global chat (it runs it for the paired phone), so approval cards with their actions are not on screen; the desktop shows them as the sidebar status and notifications checked here.");

        run.Begin("first-run help");
        var help = run.Named<AppBarButton>(Localizer.Get("Help"));
        run.Assert("the Help button has an accessible name", help is not null, Localizer.Get("Help"), "missing");
        if (help is not null)
        {
            await run.StartFocus(help, "the sidebar footer; Tab from the terminal would type into it");
            await run.Press(VirtualKey.Enter);
            MenuFlyoutItem? welcome = null;
            run.Assert("Enter opens the Help menu", await WalkthroughRun.Until(() => (welcome = run.InPopups<MenuFlyoutItem>().FirstOrDefault()) is not null, 3000));
            var items = run.InPopups<MenuFlyoutItem>().Select(WalkthroughRun.Name).ToList();
            run.Note("Help menu: " + string.Join(" | ", items));
            run.Equal("the first item is the welcome guide", Localizer.Get("HelpWelcome"), items.FirstOrDefault());
            if (welcome is not null && run.PopupOf(welcome) is { } menu) await run.Capture("help-menu", menu);
            await run.Press(VirtualKey.Escape);
        }
        run.PlatformGap("First-run welcome screen", "Welcome to Programa! runs `programa welcome` in a new terminal, which needs the control pipe a walkthrough does not start; the menu entry is checked, the screen it opens is not.");

        run.Begin("names match the Mac app");
        var differences = new List<string>();
        foreach (var (macKey, mac, windowsKey) in MacActionNames)
        {
            var windows = Localizer.Get(windowsKey);
            if (windows.Replace("{0}", "%lld", StringComparison.Ordinal) != mac) differences.Add($"{macKey}: Mac \"{mac}\", Windows \"{windows}\"");
        }
        run.Equal("Windows names equal the Mac strings", "", string.Join("; ", differences));
        run.Equal("blocked agents read as on the Mac", string.Format(Localizer.Get("BlockedAgentsOther"), 3), BlockedAgentsLabel());
        run.Note($"differs: the bell's tooltip is \"{(bell is null ? "" : ToolTipService.GetToolTip(bell))}\"; the Mac's is \"Show notifications\" (titlebar.notifications.tooltip)");
        run.Note($"differs: Jump to Latest Unread shows its shortcut in the button on Windows (\"{panelNames.FirstOrDefault(name => name.StartsWith(Localizer.Get("JumpToLatestUnread"), StringComparison.Ordinal))}\")");

        run.Begin("narrow window");
        run.Note("narrow: " + await run.Resize(640, 860));
        await WalkthroughRun.Pause(400);
        await run.Capture("sidebar-narrow");
        await run.Press(VirtualKey.I, VirtualKey.Control, VirtualKey.Shift);
        if (await WalkthroughRun.Until(() => (list = run.InPopups<ListView>().FirstOrDefault()) is not null, 5000) && list is not null && run.PopupOf(list) is { } narrowPanel)
        {
            panel = narrowPanel;
            var trimmed = run.Trimmed(panel);
            run.Equal("no state or consequence text is cut off", "", string.Join(" | ", trimmed.Where(text => agents.Any(agent => text == Localizer.Get(agent.BodyKey)))));
            if (trimmed.Count > 0) run.Note("cut off with an ellipsis: " + string.Join(" | ", trimmed));
            var outside = run.Find<Button>(panel).Where(button => button.ActualWidth <= 0 || button.TransformToVisual(panel).TransformPoint(new Windows.Foundation.Point(button.ActualWidth, 0)).X > ((FrameworkElement)panel).ActualWidth + 1)
                .Select(WalkthroughRun.Name).ToList();
            run.Equal("every panel button fits", "", string.Join(" | ", outside));
            await run.Capture("panel-narrow", panel);
            await run.Press(VirtualKey.Escape);
        }
        else run.Assert("the panel opens in a narrow window", false);
        await run.Resize(1320, 860);

        await WalkthroughRefusal(run, api.WorkspaceId);
        await WalkthroughStoppedAgent(run);
    }

    /// <summary>A PowerShell line that runs a fixture script as its own process: the stand-in for an agent.</summary>
    private string WalkthroughStandIn(string name, string script, string output)
    {
        var path = Path.Combine(_walkthroughFixtures!, name + ".ps1");
        File.WriteAllText(path, script);
        static string Quoted(string argument) => "'" + argument.Replace("'", "''", StringComparison.Ordinal) + "'";
        return $"powershell -NoProfile -ExecutionPolicy Bypass -File {Quoted(path)} {Quoted(output)}";
    }

    /// <summary>Refuses a request in the terminal that asks, then leaves a draft there and comes back to it. The stand-in
    /// agent writes down every key it receives, so what reached its process is read from it and not from the screen.</summary>
    private async Task WalkthroughRefusal(WalkthroughRun run, string otherWorkspaceId)
    {
        run.Begin("refuse a request");
        const string Request = "Run: drop table staging.orders. Target: db-migrate.";
        const string Draft = "keep the staging rows";
        var keys = Path.Combine(_walkthroughFixtures!, "db-migrate.keys");
        var message = Convert.ToBase64String(Encoding.UTF8.GetBytes(Request));
        var (workspaceId, surfaceId) = WalkthroughWorkspace("db-migrate", _walkthroughFixtures, WalkthroughStandIn("db-migrate", $$"""
            $esc = [char]27
            [IO.File]::WriteAllText($args[0], '')
            [Console]::Write("$esc]7501;state=blocked:kind=permission:app=codex:msg={{message}}$esc\")
            [Console]::WriteLine('{{Request}} Allow? (y/n)')
            $asking = $true
            while ($true) {
                $key = [Console]::ReadKey($true)
                $typed = [int] $key.KeyChar
                [IO.File]::AppendAllText($args[0], $(if ($typed -ge 32) { [string] $key.KeyChar } else { "[$($key.Key)]" }))
                if ($asking) {
                    if ($key.Key -eq 'N') {
                        $asking = $false
                        [Console]::Write("$esc]7501;state=idle:app=codex$esc\")
                        [Console]::WriteLine('Declined. Nothing ran.')
                        [Console]::Write('reply> ')
                    }
                } elseif ($typed -ge 32) { [Console]::Write($key.KeyChar) }
            }
            """, keys));
        var terminal = _terminals[surfaceId];
        string Received() => WalkthroughReadShared(keys) ?? "(the stand-in agent did not start)";
        if (!run.Assert("the agent asks for permission", await WalkthroughRun.Until(() => terminal.ProgramStatus is { State: "blocked", Kind: "permission" }, 25000),
            "blocked/permission", $"{terminal.ProgramStatus?.State}/{terminal.ProgramStatus?.Kind}")) return;
        var gate = (Dictionary<string, object?>)GateFromControl("gate.open", JsonSerializer.SerializeToElement(new
        {
            workspace_id = workspaceId, title = "Drop the staging table", summary = Request, receipts = new[] { new { kind = "command", summary = "Planned command", command = "drop table staging.orders" } },
        }));
        await WalkthroughSelectByKeys(run, workspaceId);
        run.Assert("focus is in the terminal that asks", await WalkthroughRun.Until(() => WalkthroughInTerminalInput(run, terminal), 3000), "the db-migrate terminal", WalkthroughRun.Name(run.Focused));
        run.Equal("selecting its workspace sends the agent nothing", "", Received());
        await run.Capture("request");
        await run.Press(VirtualKey.N);
        run.Assert("N refuses it and the agent stops waiting", await WalkthroughRun.Until(() => terminal.ProgramStatus?.State == "idle", 5000), "idle", terminal.ProgramStatus?.State);
        var cancelled = (Dictionary<string, object?>)GateFromControl("gate.resolve", JsonSerializer.SerializeToElement(new { gate_id = gate["gate_id"], outcome = "supersede" }));
        run.Equal("cancelling its approval gate delivers nothing to the agent", "not_requested", cancelled["delivery_status"] as string);
        run.Equal("the agent received the refusal only", "n", Received());

        run.Begin("draft after a refusal");
        await run.TypeKeys(Draft);
        run.Assert("the typed text is a draft", terminal.HasDraft);
        var screen = WalkthroughScreen(terminal);
        run.Assert("the draft is on screen after the refusal", screen.EndsWith("reply>" + Draft.Replace(" ", ""), StringComparison.Ordinal), "reply> " + Draft, terminal.ScreenText());
        await run.Capture("draft");
        await WalkthroughSelectByKeys(run, otherWorkspaceId);
        await WalkthroughRun.Pause(500);
        await WalkthroughSelectByKeys(run, workspaceId);
        run.Assert("focus is back in the terminal", await WalkthroughRun.Until(() => WalkthroughInTerminalInput(run, terminal), 3000), "the db-migrate terminal", WalkthroughRun.Name(run.Focused));
        run.Equal("after switching workspaces and back, the screen and its draft are the same", screen, WalkthroughScreen(terminal));
        run.Assert("it still counts as a draft", terminal.HasDraft);
        string? refusal = null;
        try { await PromptFromControlAsync(JsonSerializer.SerializeToElement(new { surface_id = surfaceId, text = "echo agent-command", timeout_ms = 1500 })); }
        catch (ControlException error) { refusal = error.Code; }
        run.Equal("a command sent to the agent waits behind the draft and is refused", "draft_in_progress", refusal);
        run.Equal("the agent's process received the refusal and the draft: no Return, no command", "n" + Draft, Received());
        await run.Capture("draft-kept");
    }

    /// <summary>An agent killed mid-session: the notice over its terminal, used with the keyboard only. The stand-in is a
    /// process the scene starts and stops itself, and `claude` is a function in that shell, so Resume starts no agent.</summary>
    private async Task WalkthroughStoppedAgent(WalkthroughRun run)
    {
        run.Begin("an agent stops");
        var pidFile = Path.Combine(_walkthroughFixtures!, "report-writer.pid");
        var standIn = WalkthroughStandIn("report-writer", "[IO.File]::WriteAllText($args[0], \"$PID\"); Start-Sleep -Seconds 900", pidFile);
        var (workspaceId, surfaceId) = WalkthroughWorkspace("report-writer", _walkthroughFixtures, "function claude { \"RESUMED $args\" }; " + standIn);
        var terminal = _terminals[surfaceId];
        var transcripts = Directory.CreateDirectory(Path.Combine(AgentSessions.ClaudeProjects, "report-writer")).FullName;

        // Reports the running stand-in as a Claude session, as Claude's hooks do, then kills it: no session end follows.
        async Task<string?> StopAgent()
        {
            uint pid = 0;
            if (!run.Assert("the stand-in agent runs in the terminal's shell", await WalkthroughRun.Until(() => uint.TryParse(WalkthroughReadShared(pidFile), out pid)
                && ProcessTree.Snapshot().GetValueOrDefault(pid).Parent == terminal.ShellPid, 25000), $"a child of {terminal.ShellPid}", pid.ToString())) return null;
            var session = Guid.NewGuid().ToString();
            File.WriteAllText(Path.Combine(transcripts, session + ".jsonl"), "{}\n");
            AgentEventFromControl(JsonSerializer.SerializeToElement(new { surface_id = surfaceId, event_type = "session.started", provider = "claude", session_id = session }));
            run.Assert("no notice shows while it runs", !terminal.InterruptedBannerShown);
            File.Delete(pidFile);
            using (var process = Process.GetProcessById((int)pid)) process.Kill();
            run.Did($"killed the stand-in agent, process {pid}");
            return run.Assert("the notice appears once the shell is back at its prompt", await WalkthroughRun.Until(() => terminal.InterruptedBannerShown, 15000)) ? session : null;
        }

        await WalkthroughSelectByKeys(run, workspaceId);
        if (await StopAgent() is not { } first) return;
        await WalkthroughRun.Pause(500);
        run.Assert("the notice leaves focus in the terminal", WalkthroughInTerminalInput(run, terminal), "the terminal", WalkthroughRun.Name(run.Focused));
        var bar = run.Find<InfoBar>(terminal).FirstOrDefault();
        if (bar is null) { run.Assert("the notice is over its terminal", false, "an InfoBar", "missing"); return; }
        run.Contains("it says which agent stopped", string.Format(Localizer.Get("AgentInterruptedNamed"), "Claude"), run.Text(bar));
        var resumeName = string.Format(Localizer.Get("AgentInterruptedResumeHelpNamed"), "Claude");
        var resume = run.Named<Button>(resumeName, bar);
        var dismiss = run.Find<Button>(bar).FirstOrDefault(button => !ReferenceEquals(button, resume));
        run.Assert("Resume has an accessible name", resume is not null, resumeName, string.Join(" | ", run.Find<Button>(bar).Select(WalkthroughRun.Name)));
        run.Contains("Resume reads as Resume on screen", Localizer.Get("AgentInterruptedResume"), resume is null ? null : run.Text(resume));
        run.Assert("the dismiss button has an accessible name", dismiss is not null && !WalkthroughRun.Name(dismiss).EndsWith("without a name)", StringComparison.Ordinal),
            "a name", dismiss is null ? "missing" : WalkthroughRun.Name(dismiss));
        run.Equal("the notice's help text says it can be dismissed", Localizer.Get("AgentInterruptedDismissHelp"), WalkthroughRun.HelpText(bar));
        run.Note($"differs: the dismiss button is named \"{WalkthroughRun.Name(dismiss)}\" on Windows; the Mac's is \"Dismiss this notice\" (AgentInterruptedBanner.swift)");
        if (resume is null || dismiss is null) return;
        await run.Capture("notice");

        run.Begin("resume a stopped agent by keyboard");
        if (await WalkthroughReachNotice(run, terminal, resume, "Resume"))
        {
            await run.Capture("resume-focused");
            await run.Press(VirtualKey.Enter);
            run.Assert("Enter on Resume closes the notice", await WalkthroughRun.Until(() => !terminal.InterruptedBannerShown, 3000));
            run.Assert("and runs that session's resume command", await WalkthroughRun.Until(() => WalkthroughScreen(terminal).Contains($"RESUMED--resume{first}", StringComparison.Ordinal), 10000),
                $"RESUMED --resume {first}", terminal.ScreenText());
            run.Assert("focus returns to the terminal", WalkthroughInTerminalInput(run, terminal), "the terminal", WalkthroughRun.Name(run.Focused));
            await run.Capture("resumed");
        }

        run.Begin("dismiss a stopped agent's notice by keyboard");
        terminal.CloseFind();
        run.Did("closed Find and ran the stand-in agent again in the same shell");
        terminal.QueueCommand(standIn);
        if (await StopAgent() is not { } second) return;
        dismiss = run.Find<Button>(bar).FirstOrDefault(button => WalkthroughRun.Name(button) != resumeName);
        if (dismiss is null) { run.Assert("the dismiss button is there again", false, "a button", "missing"); return; }
        await WalkthroughRun.Pause(500);
        var before = WalkthroughScreen(terminal);
        if (await WalkthroughReachNotice(run, terminal, dismiss, "the dismiss button"))
        {
            await run.Capture("dismiss-focused");
            await run.Press(VirtualKey.Enter);
            run.Assert("Enter on it closes the notice", await WalkthroughRun.Until(() => !terminal.InterruptedBannerShown, 3000));
            run.Assert("keyboard focus stays in the window", run.Focused is not null, "a focused element", WalkthroughRun.Name(run.Focused));
            run.Note("focus after dismissing: " + WalkthroughRun.Name(run.Focused));
            await WalkthroughRun.Pause(1000);
            WalkthroughUntyped(run, "dismissing types nothing into the terminal", before, terminal);
            run.Assert("and does not resume the session", !WalkthroughScreen(terminal).Contains(second, StringComparison.Ordinal), "no resume command", terminal.ScreenText());
            await run.Capture("dismissed");
        }
        run.PlatformGap("Notice when a pane's processes are all killed", "The Mac's notice has a second form, \"This pane's processes were killed.\", with Resume and Close (\"Close this pane\"). "
            + "Windows has no such form: when a terminal's shell ends, its tab closes, so there is no notice and no Close button to reach.");
    }

    /// <summary>Focus is where typing goes to the terminal's program, not in Find or a notice over it.</summary>
    private static bool WalkthroughInTerminalInput(WalkthroughRun run, TerminalView terminal) =>
        run.Focused is TextBox && WalkthroughInside(run.Focused, terminal) && WalkthroughRun.Name(run.Focused) == Localizer.Get("TerminalAccessibilityName");

    /// <summary>A file a stand-in may be writing right now, or null when it is not there yet.</summary>
    private static string? WalkthroughReadShared(string path)
    {
        try
        {
            using var reader = new StreamReader(new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete));
            return reader.ReadToEnd();
        }
        catch (FileNotFoundException) { return null; }
    }

    /// <summary>Moves keyboard focus from a terminal to a button of the notice over it. The terminal sends Tab to its program,
    /// so a person leaves it through Find and goes back with Shift+Tab, round the window, to the notice, which is last in the
    /// pane. Stops before the terminal's own input. When that fails, the check misses and focus is put on the button.</summary>
    private async Task<bool> WalkthroughReachNotice(WalkthroughRun run, TerminalView terminal, Button button, string what)
    {
        bool InTerminalInput() => WalkthroughInTerminalInput(run, terminal);
        await run.Press(VirtualKey.F, VirtualKey.Control, VirtualKey.Shift);
        run.Assert("Find takes focus out of the terminal's input", await WalkthroughRun.Until(() => run.Focused is TextBox && !InTerminalInput(), 3000),
            Localizer.Get("FindPlaceholder"), WalkthroughRun.Name(run.Focused));
        var path = new List<string>();
        while (path.Count < 40 && !ReferenceEquals(run.Focused, button) && !InTerminalInput())
        {
            await run.Press(VirtualKey.Tab, VirtualKey.Shift);
            path.Add(WalkthroughRun.Name(run.Focused));
        }
        run.Note($"Shift+Tab from Find to {what}, {path.Count} presses: " + string.Join(" | ", path));
        if (run.Assert($"Shift+Tab reaches {what}", ReferenceEquals(run.Focused, button), WalkthroughRun.Name(button), WalkthroughRun.Name(run.Focused))) return true;
        await run.StartFocus(button, "the keyboard did not reach it");
        return ReferenceEquals(run.Focused, button);
    }

    private async Task MissionProgressScene(WalkthroughRun run)
    {
        run.Begin("fixtures");
        const string Progress = "Stage 2 of 4 verified: unit tests passed. Next: browser checks.";
        var mission = WalkthroughWorkspace("checkout-mission", _walkthroughFixtures, WalkthroughStatusCommand("state=working:progress=50:app=claude", Progress));
        var other = WalkthroughWorkspace("docs-site", _walkthroughFixtures, WalkthroughStatusCommand("state=blocked:kind=question:app=codex", "Which heading style?"));
        var terminal = _terminals[mission.SurfaceId];
        run.Assert("the mission reports working", await WalkthroughRun.Until(() => terminal.ProgramStatus?.State == "working", 25000), "working", terminal.ProgramStatus?.State);
        run.Assert("the other workspace reports blocked", await WalkthroughRun.Until(() => _terminals[other.SurfaceId].ProgramStatus?.State == "blocked", 25000));

        run.Begin("choose the workspace");
        await WalkthroughSelectByKeys(run, mission.WorkspaceId);
        var row = _sidebarRows.GetValueOrDefault(mission.WorkspaceId);
        run.Equal("its row reads working", $"checkout-mission, {Localizer.Get("AgentWorking")}", row is null ? null : WalkthroughRun.Name(row.Item));
        run.Equal("its row shows the reported stage", Progress, row?.Message.Text);
        run.Equal("the other workspace keeps its own state", $"docs-site, {Localizer.Get("AgentNeedsInput")}",
            _sidebarRows.GetValueOrDefault(other.WorkspaceId) is { } otherRow ? WalkthroughRun.Name(otherRow.Item) : null);
        run.Equal("the window title follows the chosen workspace", "checkout-mission", Title);
        await run.Capture("chosen");

        run.Begin("approval stays separate from status");
        // The other workspace's notification lands 1.5 s after its report; count from after it.
        await WalkthroughRun.Until(() => _notifications.Items.Count >= 1, 5000);
        var screenBefore = WalkthroughScreen(terminal);
        var notificationsBefore = _notifications.Items.Count;
        var invalid = new (string What, object Params)[]
        {
            ("no title", new { workspace_id = mission.WorkspaceId, summary = "Ship stage 3" }),
            ("no workspace", new { title = "Stage 3", summary = "Ship stage 3" }),
            ("a summary over 4000 characters", new { workspace_id = mission.WorkspaceId, title = "Stage 3", summary = new string('x', 4001) }),
            ("an unknown receipt kind", new { workspace_id = mission.WorkspaceId, title = "Stage 3", summary = "Ship", receipts = new[] { new { kind = "vibes", summary = "trust me" } } }),
            ("a receipt without a summary", new { workspace_id = mission.WorkspaceId, title = "Stage 3", summary = "Ship", receipts = new[] { new { kind = "test", summary = "" } } }),
        };
        foreach (var (what, parameters) in invalid)
            run.Equal($"gate.open with {what} is rejected", "invalid_params", WalkthroughGateError("gate.open", parameters));
        var opened = (Dictionary<string, object?>)GateFromControl("gate.open", JsonSerializer.SerializeToElement(new
        {
            workspace_id = mission.WorkspaceId, title = "Stage 3: browser checks", summary = "Unit tests passed; approve the browser stage",
            receipts = new[] { new { kind = "test", summary = "unit tests", command = "bun test", exit_code = 0 } },
        }));
        var gateId = opened["gate_id"] as string;
        run.Equal("a valid gate waits for a person", "pending", Gates.Value.List().FirstOrDefault()?.State.WireKind);
        run.Equal("gate.resolve with an unknown outcome is rejected", "invalid_params", WalkthroughGateError("gate.resolve", new { gate_id = gateId, outcome = "maybe" }));
        run.Equal("changes requested without feedback is rejected", "invalid_params", WalkthroughGateError("gate.resolve", new { gate_id = gateId, outcome = "changes_requested" }));
        run.Equal("the gate is still pending after rejected input", "pending", Gates.Value.List().FirstOrDefault()?.State.WireKind);
        await WalkthroughRun.Pause(1000);
        row = _sidebarRows.GetValueOrDefault(mission.WorkspaceId);
        run.Equal("the gate leaves the status alone", $"checkout-mission, {Localizer.Get("AgentWorking")}", row is null ? null : WalkthroughRun.Name(row.Item));
        WalkthroughUntyped(run, "the gate types nothing into the terminal", screenBefore, terminal);
        run.Equal("the gate posts no notification", notificationsBefore.ToString(), _notifications.Items.Count.ToString());
        await run.Capture("gate-pending");

        run.Begin("platform gaps");
        run.PlatformGap("Mission progress view", "The Windows desktop has no mission view. Mission progress is the phone companion's (Mission, Live Digest) on macOS; on Windows only `programa mission` in a terminal reads an Engine mission snapshot.");
        run.PlatformGap("Verified stage progress", "OSC 7501 progress (50 here) is not drawn on Windows; the sidebar shows the agent's message, so a stage reads only as the text the agent reported.");
        run.PlatformGap("Worker recommendation and next blocker", "No Windows view recommends a worker or names a mission's next blocker.");
        run.PlatformGap("Shared-resource wait indicator", "No Windows view shows a wait on a shared resource.");
        run.PlatformGap("Human decisions", "Resolved gate decisions are kept in ultron-decisions.json and read over the control pipe; no Windows view lists them.");
        run.PlatformGap("Approval controls", "Approval gates have no window on Windows; their input checks are exercised through gate.open and gate.resolve here.");

        run.Begin("narrow window");
        run.Note("narrow: " + await run.Resize(640, 860));
        await run.Capture("narrow");
        await run.Resize(1320, 860);
    }

    private static string? WalkthroughGateError(string method, object parameters)
    {
        try
        {
            GateFromControl(method, JsonSerializer.SerializeToElement(parameters));
            return "accepted";
        }
        catch (ControlException error) { return error.Code; }
    }
}
