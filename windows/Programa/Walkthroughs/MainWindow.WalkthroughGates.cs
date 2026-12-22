using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Programa;

/// <summary>`waiting-for-you`: a person settles the approval gates of a mission's grouped workspaces from the keyboard.</summary>
public sealed partial class MainWindow
{
    private async Task WaitingForYouScene(WalkthroughRun run)
    {
        run.Begin("a grouped workspace");
        var lead = WalkthroughWorkspace("checkout-lead", _walkthroughFixtures);
        var worker = WalkthroughWorkspace("payments-api", _walkthroughFixtures);
        await WalkthroughSelectByKeys(run, lead.WorkspaceId);
        SetParentFromControl(JsonSerializer.SerializeToElement(new { workspace_id = worker.WorkspaceId, parent_workspace_id = lead.WorkspaceId }));
        SidebarMetadata.FromControl("workspace.set_status", worker.WorkspaceId,
            JsonSerializer.SerializeToElement(new { key = "engine.mission", value = "Waiting for approval", icon = "hand.raised", color = "#FF9500" }), DateTimeOffset.UtcNow);
        await WalkthroughRun.Pause(500);
        run.Equal("the selection stays", lead.WorkspaceId, SelectedWorkspace()?.Id);
        run.Equal("the workspace sits under its lead", lead.WorkspaceId, _snapshot.Workspaces.First(item => item.Id == worker.WorkspaceId).ParentId);
        var leadRow = _sidebarRows[lead.WorkspaceId];
        var workerRow = _sidebarRows[worker.WorkspaceId];
        run.Equal("the grouped workspace keeps its title", "payments-api", workerRow.Title.Text);
        run.Equal("a screen reader hears the second level", "2", AutomationProperties.GetLevel(workerRow.Item).ToString());
        run.Contains("its row says why it waits", "Waiting for approval", run.Text(workerRow.Item));
        run.Assert("the lead's arrow is a group's, not a worktree folder's", run.Named<Button>(Localizer.Get("CollapseWorkspaceGroup"), leadRow.Item) is not null
            && run.Named<Button>(Localizer.Get("CollapseWorktrees"), leadRow.Item) is null);
        await run.Capture("grouped");
        if (run.Named<Button>(Localizer.Get("CollapseWorkspaceGroup"), leadRow.Item) is { } arrow)
        {
            await run.StartFocus(arrow, "the lead's arrow");
            await run.Press(VirtualKey.Space);
            run.Assert("Space hides the group", await WalkthroughRun.Until(() => !_sidebarRows.ContainsKey(worker.WorkspaceId), 3000));
            if (run.Named<Button>(Localizer.Get("ExpandWorkspaceGroup"), _sidebarRows[lead.WorkspaceId].Item) is { } expand)
            {
                await run.StartFocus(expand, "the lead's arrow");
                await run.Press(VirtualKey.Space);
            }
            run.Assert("Space shows it again", await WalkthroughRun.Until(() => _sidebarRows.ContainsKey(worker.WorkspaceId), 3000));
        }

        run.Begin("gates wait at the top of the panel");
        const string LongSummary = "Adds the payment retry queue, moves the webhook handler onto it, and deletes the old cron job. "
            + "The queue keeps failed charges for seven days, retries them with a growing delay, and stops after five tries. "
            + "The webhook handler answers at once and leaves the work to the queue, so a slow provider no longer times out. "
            + "Staging has run it since Monday without a lost charge, and the dashboard shows the queue's length.";
        // The first line wraps, so the last one does not fit in three.
        const string WrappingSummary = "Renames charge to payment everywhere: the API, the webhook handler, the dashboard and the public docs.\nKeeps no alias.\nOld clients stop working.";
        Guid OpenGate(string title, string summary, string? surfaceId, object[] receipts)
        {
            var gate = (Dictionary<string, object?>)GateFromControl("gate.open", JsonSerializer.SerializeToElement(new
            {
                workspace_id = worker.WorkspaceId, surface_id = surfaceId, title, summary, receipts, pr_label = "PR #42",
            }));
            return Guid.Parse((string)gate["gate_id"]!);
        }
        object Receipt(int exitCode) => new { kind = "test", summary = "unit tests", command = "bun test", exit_code = exitCode };
        var drop = OpenGate("Drop the old table", "Removes the unused charges table.", worker.SurfaceId, [Receipt(1)]);
        var rename = OpenGate("Rename the charge API", WrappingSummary, null, []);
        var ship = OpenGate("Ship the retry queue", LongSummary, worker.SurfaceId, [Receipt(0)]);
        var workerTerminal = _terminals[worker.SurfaceId];
        await WalkthroughRun.Until(() => ActiveTerminal() is { } active && run.Focused is not null && WalkthroughInside(run.Focused, active), 3000);
        UIElement? panel = null;
        async Task<bool> OpenPanel()
        {
            await run.Press(VirtualKey.I, VirtualKey.Control, VirtualKey.Shift);
            panel = null;
            return await WalkthroughRun.Until(() => run.InPopups<WaitingGatesView>().FirstOrDefault(view => view.Visibility == Visibility.Visible) is { } view
                && (panel = run.PopupOf(view)) is not null && run.Focused is not null && WalkthroughInside(run.Focused, panel), 5000);
        }
        bool OnRow(string title) => run.Focused is UserControl row && WalkthroughRun.Name(row).StartsWith(title + ",", StringComparison.Ordinal);
        Button? GateButton(string key, string title) => panel is null ? null : run.Named<Button>($"{Localizer.Get(key)}, {title}", panel);
        async Task<bool> TabToButton(string key, string title)
        {
            if (panel is null || GateButton(key, title) is not { } target) return run.Assert($"{title}: has {Localizer.Get(key)}", false);
            return await WalkthroughReach(run, node => ReferenceEquals(node, target), panel, target, WalkthroughRun.Name(target));
        }
        if (!run.Assert("the panel opens with the section", await OpenPanel()) || panel is null) return;
        run.Contains("the section has its heading", Localizer.Get("WaitingGatesTitle"), run.Text(panel));
        run.Equal("the one that waited longest first", "Drop the old table | Rename the charge API | Ship the retry queue", string.Join(" | ",
            run.Texts(panel).Where(text => text is "Drop the old table" or "Rename the charge API" or "Ship the retry queue")));
        run.Assert("focus starts on the oldest gate, not on a button", OnRow("Drop the old table"), "the Drop the old table row", WalkthroughRun.Name(run.Focused));
        run.Equal("its row reads whole", $"Drop the old table, payments-api, {Localizer.Get("GateProofFailed")}, PR #42", WalkthroughRun.Name(run.Focused));
        foreach (var verdict in new[] { "GateProofPassed", "GateProofFailed", "GateProofCannotTell" })
            run.Contains($"the panel says \"{Localizer.Get(verdict)}\"", Localizer.Get(verdict), run.Text(panel));
        run.Assert("a short summary whose last line does not fit has Show more",
            run.Named<HyperlinkButton>($"{Localizer.Get("SidebarShowMore")}, Rename the charge API", panel) is not null);
        await run.Capture("waiting", panel);

        run.Begin("another gate comes and goes");
        var passing = OpenGate("Bump a dependency", "Superseded by the agent a moment later.", null, []);
        await WalkthroughRun.Pause(400);
        run.Contains("the open panel shows it", "Bump a dependency", run.Text(panel));
        run.Assert("focus stays on the row the person is on", OnRow("Drop the old table"), "the Drop the old table row", WalkthroughRun.Name(run.Focused));
        GateFromControl("gate.resolve", JsonSerializer.SerializeToElement(new { gate_id = passing.ToString("D"), outcome = "supersede" }));
        await WalkthroughRun.Pause(400);
        run.Assert("it leaves when the agent withdraws it", !run.Texts(panel).Contains("Bump a dependency"));
        run.Assert("focus still stays", OnRow("Drop the old table"), "the Drop the old table row", WalkthroughRun.Name(run.Focused));

        run.Begin("approve");
        await TabToButton("GateApprove", "Drop the old table");
        await run.Press(VirtualKey.Space);
        run.Equal("Space on Approve approves the gate", "approved", Gates.Value.Gate(drop)?.State.WireKind);
        run.Equal("it is recorded as decided on the desktop", "desktop", Gates.Value.Gate(drop)?.ResolvedBy?.Raw());
        run.Assert("focus moves to the next gate", OnRow("Rename the charge API"), "the Rename the charge API row", WalkthroughRun.Name(run.Focused));

        run.Begin("request changes");
        await TabToButton("GateRequestChanges", "Rename the charge API");
        await run.Press(VirtualKey.Space);
        run.Assert("focus goes to the feedback box", await WalkthroughRun.Until(() => run.Focused is TextBox, 3000), "the feedback box", WalkthroughRun.Name(run.Focused));
        await run.Press(VirtualKey.Enter);
        run.Contains("blank feedback is refused in words", Localizer.Get("GateFeedbackRequired"), run.Text(panel));
        run.Equal("the gate still waits", "pending", Gates.Value.Gate(rename)?.State.WireKind);
        run.Assert("focus stays in the feedback box", run.Focused is TextBox, "the feedback box", WalkthroughRun.Name(run.Focused));
        await run.Capture("feedback", panel);
        // Each change is a row that moved: the gate below then ignores the pointer for a moment.
        var moves = 0;
        void Moved() => moves++;
        Waiting.Value.Changed += Moved;
        await run.Type("K");
        run.Assert("the rows below wait when the warning goes", await WalkthroughRun.Until(() => moves > 0, 3000));
        moves = 0;
        await run.Type("eep charge");
        run.Equal("typing on the same line moves nothing", "0", moves.ToString());
        Waiting.Value.Changed -= Moved;
        await run.Type(" as an alias");
        await run.Press(VirtualKey.Enter);
        run.Equal("Enter requests the changes", "changes_requested", Gates.Value.Gate(rename)?.State.WireKind);
        run.Equal("with the words the person wrote", "Keep charge as an alias", Gates.Value.Gate(rename)?.State.RequestedFeedback);
        var undelivered = Localizer.Get("GateNotDeliveredNoTerminal");
        run.Contains("the row says the feedback was not delivered", undelivered, run.Text(panel));
        run.Assert("focus is on that row", OnRow("Rename the charge API"), "the Rename the charge API row", WalkthroughRun.Name(run.Focused));
        run.Contains("a screen reader hears it", undelivered, WalkthroughRun.Name(run.Focused));
        await run.Capture("not-delivered", panel);
        await TabToButton("GateDismiss", "Rename the charge API");
        await run.Press(VirtualKey.Space);
        run.Assert("Dismiss puts it away and focus moves on", OnRow("Ship the retry queue"), "the Ship the retry queue row", WalkthroughRun.Name(run.Focused));

        run.Begin("read it all, then look");
        var more = $"{Localizer.Get("SidebarShowMore")}, Ship the retry queue";
        if (run.Assert("a long summary has Show more", run.Named<HyperlinkButton>(more, panel) is not null) && run.Named<HyperlinkButton>(more, panel) is { } showMore)
        {
            await WalkthroughReach(run, node => ReferenceEquals(node, showMore), panel, showMore, "Show more");
            await run.Press(VirtualKey.Space);
            run.Assert("Show more shows all of it", !run.Trimmed(panel).Contains(LongSummary));
            await run.Capture("whole-summary", panel);
        }
        await TabToButton("GateGoToWorkspace", "Ship the retry queue");
        await run.Press(VirtualKey.Space);
        run.Assert("Go to Workspace shows the gate's workspace", await WalkthroughRun.Until(() => SelectedWorkspace()?.Id == worker.WorkspaceId, 5000), worker.WorkspaceId, SelectedWorkspace()?.Id);
        run.Assert("focus is in its terminal", await WalkthroughRun.Until(() => run.Focused is not null && WalkthroughInside(run.Focused, workerTerminal), 3000), "the payments-api terminal", WalkthroughRun.Name(run.Focused));
        run.Equal("the gate still waits", "pending", Gates.Value.Gate(ship)?.State.WireKind);
        await run.Capture("workspace");

        run.Begin("hold");
        await WalkthroughRun.Until(() => WalkthroughScreen(workerTerminal).Length > 0, 10000);
        var screenBefore = WalkthroughScreen(workerTerminal);
        if (!run.Assert("the panel opens again", await OpenPanel()) || panel is null) return;
        await TabToButton("GateHold", "Ship the retry queue");
        await run.Press(VirtualKey.Space);
        run.Equal("Space on Hold holds the gate", "held", Gates.Value.Gate(ship)?.State.WireKind);
        run.Assert("the section goes with the last gate", await WalkthroughRun.Until(() => !run.InPopups<WaitingGatesView>().Any(view => view.Visibility == Visibility.Visible), 3000));
        // With notifications below, focus goes on to them; without any, the panel closes and the terminal has it.
        run.Assert("focus is not lost", await WalkthroughRun.Until(() => run.Focused is { } focused
            && (WalkthroughInside(focused, workerTerminal) || run.Popups().Any(popup => WalkthroughInside(focused, popup))), 3000), "the panel or the terminal", WalkthroughRun.Name(run.Focused));
        WalkthroughUntyped(run, "holding types nothing into the terminal", screenBefore, workerTerminal);
        run.Contains("the mission status is left alone", "Waiting for approval", run.Text(_sidebarRows[worker.WorkspaceId].Item));
        await run.Capture("done");
        run.Note("feedback that reaches a waiting agent is not exercised here: no agent runs in a walkthrough.");
    }
}
