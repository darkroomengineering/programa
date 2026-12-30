using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace Programa;

/// <summary>Walkthrough scenes for the Review panel: its review findings history and its Run Inspector.</summary>
public sealed partial class MainWindow
{
    private const string WalkthroughSecret = "walkthrough-fake-secret-0123456789";
    private static readonly JsonSerializerOptions WalkthroughJson = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };

    // ---- Review findings ----

    private sealed record WalkthroughFinding(ReviewHistory.Finding Finding, ReviewHistory.Event[] History, string? ServedStatus = null);

    /// <summary>Engine's answers for one repository at one revision.</summary>
    private sealed record WalkthroughHistory(string Revision, string Diff, WalkthroughFinding[] Findings);

    private static ReviewHistory.Event Observed(string family, string revision, string diff, int line, params string[] refs) =>
        new("observed", family, revision, diff, DateTimeOffset.UtcNow.AddHours(-3), "src/app.ts", line, null, null, null, refs, revision);

    private static ReviewHistory.Event Verdict(string family, string revision, string diff, string verdict, string reason, string? supersededBy = null, params string[] refs) =>
        new("verdict", family, revision, diff, DateTimeOffset.UtcNow.AddHours(-2), null, null, verdict, reason, supersededBy, refs);

    private static ReviewHistory.Event Fix(string kind, string family, string revision, string diff) =>
        new(kind, family, revision, diff, DateTimeOffset.UtcNow.AddHours(-1), null, null, null, null, null, []);

    private static WalkthroughFinding Finding(string id, string status, bool blocking, int line, ReviewHistory.Event[] history, string? served = null) =>
        new(new ReviewHistory.Finding(id, status, blocking, false, line, 0, history[^1].Revision, history.Length), history, served);

    /// <summary>Answers Engine's findings query from the fixture histories: Claude only, keyed by repository and its HEAD.</summary>
    private static Func<string, string, string?, string?> WalkthroughEngine(Dictionary<string, Func<WalkthroughHistory>> histories) => (root, author, detail) =>
    {
        if (author != "claude" || !histories.TryGetValue(Path.GetFullPath(root).TrimEnd('\\', '/'), out var current)) return null;
        var history = current();
        var project = WalkthroughDigest(root);
        if (detail is null)
            return JsonSerializer.Serialize(new ReviewHistory(1, project, history.Revision, history.Diff, "ok", DateTimeOffset.UtcNow.AddMinutes(-5),
                history.Findings.Select(item => item.Finding).ToArray(), 0), WalkthroughJson);
        var match = history.Findings.FirstOrDefault(item => item.Finding.Id == detail);
        return match is null ? null : JsonSerializer.Serialize(new ReviewHistory.Detail(1, project, history.Revision, history.Diff, match.Finding.Id,
            match.ServedStatus ?? match.Finding.Status, match.Finding.Blocking, match.History, 0), WalkthroughJson);
    };

    private static string ShortId(string seed) => "#" + WalkthroughDigest(seed)[..8];

    private async Task ReviewFindingsScene(WalkthroughRun run)
    {
        run.Begin("fixtures");
        var alpha = WalkthroughRepository("alpha");
        var beta = WalkthroughRepository("beta");
        var alphaDiff = WalkthroughDigest("alpha diff");
        var blocker = WalkthroughDigest("blocker");
        var verifiedId = WalkthroughDigest("verified");
        var staleId = WalkthroughDigest("stale");
        // As Engine does, it answers for the repository's commit at the time of the question.
        WalkthroughHistory AlphaHistory()
        {
            var head = WalkthroughGit(alpha.Path, "rev-parse", "HEAD");
            if (head != alpha.Second)
            {
                var fixedDiff = WalkthroughDigest("alpha fixed diff");
                return new(head, fixedDiff,
                [
                    Finding(blocker, "fix-verified", false, 3, [
                        Observed("codex", alpha.Second, alphaDiff, 3, "src/app.ts:3", "test: app.test.ts fails on an empty list"),
                        Verdict("gemini", alpha.Second, alphaDiff, "confirmed", "Off by one when the list is empty", null, "ci: unit tests"),
                        Fix("fix-claimed", "claude", head, fixedDiff), Fix("fix-verified", "codex", head, fixedDiff)]),
                    // Decided on the earlier commit only: a dispute there leaves the finding open, a clearance there is stale.
                    Finding(WalkthroughDigest("disputed"), "open", false, 7, [
                        Observed("codex", alpha.Second, alphaDiff, 7, "src/app.ts:7"),
                        Verdict("gemini", alpha.Second, alphaDiff, "disputed", "The fallback is intended")]),
                    Finding(WalkthroughDigest("superseded"), "stale-clearance", false, 5, [
                        Observed("gemini", alpha.Second, alphaDiff, 5, "src/app.ts:5"),
                        Verdict("codex", alpha.Second, alphaDiff, "superseded", "Covered by the line 3 finding", blocker)]),
                ]);
            }
            return new(alpha.Second, alphaDiff,
            [
                Finding(blocker, "confirmed", true, 3, [
                    Observed("codex", alpha.Second, alphaDiff, 3, "src/app.ts:3", "test: app.test.ts fails on an empty list"),
                    Verdict("gemini", alpha.Second, alphaDiff, "confirmed", "Off by one when the list is empty", null, "ci: unit tests")]),
                Finding(WalkthroughDigest("disputed"), "disputed", false, 7, [
                    Observed("codex", alpha.Second, alphaDiff, 7, "src/app.ts:7"),
                    Verdict("gemini", alpha.Second, alphaDiff, "disputed", "The fallback is intended")]),
                Finding(WalkthroughDigest("superseded"), "superseded", false, 5, [
                    Observed("gemini", alpha.Second, alphaDiff, 5, "src/app.ts:5"),
                    Verdict("codex", alpha.Second, alphaDiff, "superseded", "Covered by the line 3 finding", blocker)]),
                Finding(verifiedId, "fix-verified", false, 9, [
                    Observed("codex", alpha.First, WalkthroughDigest("alpha first diff"), 9, "src/app.ts:9"),
                    Fix("fix-claimed", "claude", alpha.Second, alphaDiff), Fix("fix-verified", "gemini", alpha.Second, alphaDiff)]),
                // Its details no longer match the summary, as when the review moved on: the view must not trust them.
                Finding(staleId, "fix-claimed", true, 4, [Observed("codex", alpha.Second, alphaDiff, 4, "src/app.ts:4")], served: "confirmed"),
            ]);
        }
        var betaDiff = WalkthroughDigest("beta diff");
        var betaFinding = WalkthroughDigest("beta open");
        var histories = new Dictionary<string, Func<WalkthroughHistory>>(StringComparer.OrdinalIgnoreCase)
        {
            [alpha.Path] = AlphaHistory,
            [beta.Path] = () => new(beta.Second, betaDiff, [Finding(betaFinding, "open", false, 2, [Observed("gemini", beta.Second, betaDiff, 2, "src/app.ts:2")])]),
        };
        ReviewHistoryReader.EngineFixture = WalkthroughEngine(histories);
        var a = WalkthroughWorkspace("alpha-project", alpha.Path);
        var b = WalkthroughWorkspace("beta-project", beta.Path);
        run.Note($"two repositories, each with src/app.ts: {alpha.Path} and {beta.Path}");

        run.Begin("open review");
        await WalkthroughSelectByKeys(run, a.WorkspaceId);
        var terminal = _terminals[a.SurfaceId];
        await WalkthroughRun.Until(() => terminal.HasSnapshot && terminal.Cwd is not null, 20000);
        if (await WalkthroughOpenReview(run, a.SurfaceId) is not { } panel) return;
        var screenBefore = WalkthroughScreen(terminal);
        var sends = 0;
        panel.SendRequested += _ => sends++;
        await run.Capture("panel");

        var history = await WalkthroughOpenHistory(run, panel, "alpha");
        if (history is null) return;
        string Label(string key) => Localizer.Get("ReviewHistory" + key);
        var expected = new (string Seed, string Name)[]
        {
            ("blocker", $"{Label("Blocker")} · {Label("Confirmed")} · {ShortId("blocker")} · {Label("Line")} 3"),
            ("disputed", $"{Label("Disputed")} · {ShortId("disputed")} · {Label("Line")} 7"),
            ("superseded", $"{Label("Superseded")} · {ShortId("superseded")} · {Label("Line")} 5"),
            ("verified", $"{Label("Verified")} · {ShortId("verified")} · {Label("Line")} 9"),
            ("stale", $"{Label("Blocker")} · {Label("Claimed")} · {ShortId("stale")} · {Label("Line")} 4"),
        };
        run.Begin("findings by keyboard");
        var buttons = WalkthroughFindingButtons(run, history);
        run.Equal("finding buttons, in order", string.Join(" | ", expected.Select(item => item.Name)), string.Join(" | ", buttons.Select(WalkthroughRun.Name)));
        foreach (var button in buttons)
            run.Equal("visible text equals the accessible name", WalkthroughRun.Name(button), ((button as Button)?.Content as TextBlock)?.Text);
        run.Equal("disputed, confirmed, superseded and verified read differently", "4",
            buttons.Take(4).Select(WalkthroughRun.Name).Select(name => Regex.Replace(name, "#[0-9a-f]{8}|Line \\d+", "")).Distinct().Count().ToString());
        var order = await run.TabOrder(7);
        run.Equal("from Claude, Tab reaches the other authors, then every finding in list order",
            string.Join(" | ", new[] { Label("Codex"), Label("Gemini") }.Concat(expected.Select(item => item.Name))), string.Join(" | ", order));
        run.Equal("one Tab stop per finding", "", string.Join(", ", buttons.Where(button => !order.Contains(WalkthroughRun.Name(button))).Select(WalkthroughRun.Name)));
        await run.Capture("findings");

        run.Begin("open a blocker and its evidence");
        var blockerButton = buttons[0];
        await WalkthroughReach(run, node => ReferenceEquals(node, blockerButton), history, (Control)blockerButton, "the blocker", backwards: true);
        await run.Press(VirtualKey.Enter);
        var opened = await WalkthroughRun.Until(() => run.Text(history).Contains(Label("Source"), StringComparison.Ordinal), 15000);
        var text = run.Text(history);
        run.Assert("the blocker's details load", opened, Label("Source"), text);
        run.Contains("the verdict's reason shows", "Off by one when the list is empty", text);
        run.Contains("its evidence shows", Label("Evidence") + "\nsrc/app.ts:3\ntest: app.test.ts fails on an empty list", text);
        run.Contains("committed source from this project's src/app.ts", "second alpha line 3", text);
        run.Assert("focus stays on the finding while its details load", ReferenceEquals(run.Focused, blockerButton), "the blocker button", WalkthroughRun.Name(run.Focused));
        await run.Capture("blocker-evidence");

        run.Begin("earlier and unavailable evidence");
        var verifiedButton = buttons[3];
        await WalkthroughReach(run, node => ReferenceEquals(node, verifiedButton), history, (Control)verifiedButton, "the verified finding");
        await run.Press(VirtualKey.Enter);
        await WalkthroughRun.Until(() => run.Text(history).Contains(Label("Historical"), StringComparison.Ordinal), 15000);
        text = run.Text(history);
        run.Contains("evidence from an earlier revision is labelled", Label("Historical"), text);
        run.Contains("source it cannot read is labelled", Label("Inaccessible"), text);
        run.Assert("only one finding's details are open", !text.Contains("Off by one when the list is empty", StringComparison.Ordinal), "the blocker's details closed", text);

        var staleButton = buttons[4];
        await WalkthroughReach(run, node => ReferenceEquals(node, staleButton), history, (Control)staleButton, "the stale finding");
        await run.Press(VirtualKey.Enter);
        await WalkthroughRun.Until(() => WalkthroughRun.ItemStatus(staleButton) == Label("Stale"), 15000);
        run.Equal("stale details: the finding's name drops its decision", $"{ShortId("stale")} · {Label("Stale")}", WalkthroughRun.Name(staleButton));
        run.Equal("stale details: its item status says so", Label("Stale"), WalkthroughRun.ItemStatus(staleButton));
        text = run.Text(history);
        run.Contains("stale details are labelled in the list", Label("Stale"), text);
        run.Contains("it still needs an independent check", Label("Verify"), text);
        run.Assert("stale evidence does not clear it", !WalkthroughRun.Name(staleButton).Contains(Label("Confirmed"), StringComparison.Ordinal)
            && !WalkthroughRun.Name(staleButton).Contains(Label("Verified"), StringComparison.Ordinal), "no decision in its name", WalkthroughRun.Name(staleButton));
        await run.Capture("stale");

        run.Begin("other authors");
        var codex = run.Find<Button>(history).FirstOrDefault(button => AutomationProperties.GetAutomationId(button) == "ReviewHistoryAuthorCodex");
        if (codex is not null)
        {
            await WalkthroughReach(run, node => ReferenceEquals(node, codex), history, codex, "Codex", backwards: true);
            await run.Press(VirtualKey.Enter);
            await WalkthroughRun.Until(() => run.Text(history).Contains(Label("Unavailable"), StringComparison.Ordinal), 15000);
            run.Contains("a history Engine does not have reads as unavailable", Label("Unavailable"), run.Text(history));
            run.Assert("no other author's findings remain", WalkthroughFindingButtons(run, history).Count == 0, "0 findings", WalkthroughFindingButtons(run, history).Count.ToString());
        }
        else run.Assert("Codex author button", false, "ReviewHistoryAuthorCodex", "missing");

        run.Begin("workspace change");
        await WalkthroughSelectByKeys(run, b.WorkspaceId);
        var betaTerminal = _terminals[b.SurfaceId];
        await WalkthroughRun.Until(() => betaTerminal.HasSnapshot, 20000);
        if (await WalkthroughOpenReview(run, b.SurfaceId) is not { } betaPanel) return;
        if (await WalkthroughOpenHistory(run, betaPanel, "beta") is not { } betaHistory) return;
        var betaButtons = WalkthroughFindingButtons(run, betaHistory);
        run.Equal("the other project's review lists only its finding", $"{Label("Open")} · {ShortId("beta open")} · {Label("Line")} 2",
            string.Join(" | ", betaButtons.Select(WalkthroughRun.Name)));
        if (betaButtons.FirstOrDefault() is Control betaButton)
        {
            await WalkthroughReach(run, node => ReferenceEquals(node, betaButton), betaHistory, betaButton, "the beta finding");
            await run.Press(VirtualKey.Enter);
            await WalkthroughRun.Until(() => run.Text(betaHistory).Contains(Label("Source"), StringComparison.Ordinal), 15000);
            text = run.Text(betaHistory);
            run.Contains("same file name, this project's source", "second beta line 2", text);
            run.Assert("never the other project's source", !text.Contains("alpha line", StringComparison.Ordinal), "no alpha source", text);
        }
        await run.Capture("beta-project");
        await WalkthroughSelectByKeys(run, a.WorkspaceId);
        await WalkthroughRun.Until(() => panel.IsLoaded, 5000);
        if (await WalkthroughOpenHistory(run, panel, "alpha again") is not { } reopened) return;
        var again = WalkthroughFindingButtons(run, reopened).Select(WalkthroughRun.Name).ToList();
        run.Equal("back in the first workspace, its own findings", string.Join(" | ", expected.Select(item => item.Name)), string.Join(" | ", again));
        run.Assert("no finding from the other project", !again.Any(name => name.Contains(ShortId("beta open"), StringComparison.Ordinal)), "none", string.Join(" | ", again));

        run.Begin("commit without refreshing");
        var loadedButtons = WalkthroughFindingButtons(run, reopened);
        await WalkthroughReach(run, node => ReferenceEquals(node, loadedButtons[0]), reopened, (Control)loadedButtons[0], "the blocker");
        await run.Press(VirtualKey.Enter);
        run.Assert("before the commit, the blocker shows its evidence and source",
            await WalkthroughRun.Until(() => run.Texts(reopened).Contains(Label("Source")), 15000) && run.Text(reopened).Contains("second alpha line 3", StringComparison.Ordinal),
            "second alpha line 3", run.Text(reopened));
        WalkthroughGit(alpha.Path, "commit", "-q", "-am", "fix the empty list");
        var fixedRevision = WalkthroughGit(alpha.Path, "rev-parse", "HEAD");
        run.Did("git commit in the reviewed repository, with no refresh in the app");
        // Neither the finding picked after the commit nor the one whose evidence was open before it may show old evidence.
        foreach (var (seed, index) in new[] { ("disputed", 1), ("blocker", 0) })
        {
            var button = loadedButtons[index];
            await WalkthroughReach(run, node => ReferenceEquals(node, button), reopened, (Control)button, $"the {seed} finding", backwards: index == 0);
            await run.Press(VirtualKey.Enter);
            run.Assert($"{seed}: its item status says the review changed", await WalkthroughRun.Until(() => WalkthroughRun.ItemStatus(button) == Label("Stale"), 15000),
                Label("Stale"), WalkthroughRun.ItemStatus(button));
            run.Equal($"{seed}: its accessible name drops the old decision", $"{ShortId(seed)} · {Label("Stale")}", WalkthroughRun.Name(button));
            var shown = run.Texts(reopened);
            run.Assert($"{seed}: the text under it says to reload", shown.Contains(Label("Stale")), Label("Stale"), string.Join("\n", shown));
            run.Equal($"{seed}: no old reason, evidence or source is on screen", "", string.Join(" | ", shown.Where(line => line == Label("Source") || line == Label("Inaccessible")
                || line.StartsWith(Label("Evidence"), StringComparison.Ordinal) || line.StartsWith("src/app.ts", StringComparison.Ordinal) || line.Contains("alpha line", StringComparison.Ordinal)
                || line is "Off by one when the list is empty" or "The fallback is intended")));
            await run.Capture($"{seed}-after-commit");
        }
        run.Note($"the stale finding's button still shows \"{((loadedButtons[0] as Button)?.Content as TextBlock)?.Text}\" with the reload message under it; the Mac app does the same (ReviewHistoryView.swift), and both replace the spoken name");

        run.Begin("change revision");
        File.AppendAllText(Path.Combine(alpha.Path, "src", "app.ts"), "export const next = \"after the fix\";\n");
        var refresh = run.Named<Button>(Localizer.Get("CompanionRefresh"), panel);
        if (refresh is null) { run.Assert("Refresh button", false, Localizer.Get("CompanionRefresh"), "missing"); return; }
        var snapshot = panel.Snapshot;
        await WalkthroughReach(run, node => ReferenceEquals(node, refresh), panel, refresh, "Refresh", backwards: true);
        await run.Press(VirtualKey.Enter);
        run.Assert("Refresh reads the new revision", await WalkthroughRun.Until(() => !ReferenceEquals(panel.Snapshot, snapshot), 15000));
        // Refresh publishes the snapshot before the checkpoint lookup and panel rebuild finish.
        if (await WalkthroughOpenHistory(run, panel, "after the fix", replacing: reopened) is not { } revised) return;
        var revisedButtons = WalkthroughFindingButtons(run, revised);
        var revisedNames = new[]
        {
            $"{Label("Verified")} · {ShortId("blocker")} · {Label("Line")} 3",
            $"{Label("Open")} · {ShortId("disputed")} · {Label("Line")} 7",
            $"{Label("Expired")} · {ShortId("superseded")} · {Label("Line")} 5",
        };
        run.Equal("the blocker now reads as an independently verified fix, and neither other finding keeps its earlier decision",
            string.Join(" | ", revisedNames), string.Join(" | ", revisedButtons.Select(WalkthroughRun.Name)));
        run.Equal("their visible text says the same", string.Join(" | ", revisedNames),
            string.Join(" | ", revisedButtons.Select(button => ((button as Button)?.Content as TextBlock)?.Text)));
        if (revisedButtons.FirstOrDefault() is Control revisedButton)
        {
            await WalkthroughReach(run, node => ReferenceEquals(node, revisedButton), revised, revisedButton, "the fixed finding");
            await run.Press(VirtualKey.Enter);
            await WalkthroughRun.Until(() => run.Text(revised).Contains(Label("Verified") + " · " + Label("Codex"), StringComparison.Ordinal), 15000);
            text = run.Text(revised);
            run.Contains("the verified fix shows who verified it", $"{Label("Verified")} · {Label("Codex")} · {fixedRevision[..10]}", text);
            run.Contains("the original report is marked as an earlier revision", Label("Historical"), text);
        }
        await run.Capture("verified-fix");

        run.Begin("earlier decisions on the new revision");
        foreach (var (seed, index, decision) in new[]
        {
            ("disputed", 1, $"{Label("Disputed")} · {Label("Gemini")} · {alpha.Second[..10]}"),
            ("superseded", 2, $"{Label("Superseded")} · {Label("Codex")} · {alpha.Second[..10]}"),
        })
        {
            if (revisedButtons.ElementAtOrDefault(index) is not Control button) { run.Assert($"{seed} is listed", false, seed, "missing"); continue; }
            await WalkthroughReach(run, node => ReferenceEquals(node, button), revised, button, $"the {seed} finding");
            await run.Press(VirtualKey.Enter);
            var blocks = new List<TextBlock>();
            run.Assert($"{seed}: its earlier decision is listed", await WalkthroughRun.Until(() =>
                (blocks = run.Find<TextBlock>(revised).ToList()).Any(block => block.Text.StartsWith(decision, StringComparison.Ordinal)), 15000), decision, run.Text(revised));
            var after = blocks.SkipWhile(block => !block.Text.StartsWith(decision, StringComparison.Ordinal)).Skip(1).FirstOrDefault();
            run.Equal($"{seed}: right after it, the text says it is from an earlier revision", Label("Historical"), after?.Text);
            run.Equal($"{seed}: and a screen reader hears the same", Label("Historical"), after is null ? null : WalkthroughRun.Name(after));
            run.Equal($"{seed}: opening it leaves its name without that decision", revisedNames[index], WalkthroughRun.Name(button));
            run.Assert($"{seed}: no source from the earlier commit", !run.Texts(revised).Contains(Label("Source")), "no committed source", run.Text(revised));
            await run.Capture($"earlier-{seed}");
        }

        run.Begin("view actions only view");
        WalkthroughUntyped(run, "nothing was typed into the reviewed terminal", screenBefore, terminal);
        run.Equal("Send to agent never ran", "0", sends.ToString());
        run.Equal("no review comment was added", "0", panel.Comments.Count.ToString());
        run.Equal("no approval gate was opened or settled", "0", Gates.Value.List().Count.ToString());
        var actions = run.Find<ButtonBase>(revised).Select(WalkthroughRun.Name).ToList();
        run.Assert("the history offers no approve, send, merge, ship or CI control",
            !actions.Any(name => Regex.IsMatch(name, "approv|allow|merge|ship|send|suppress|skip ci|retry", RegexOptions.IgnoreCase)), "view-only controls", string.Join(" | ", actions));

        run.Begin("narrow window");
        run.Note("narrow: " + await run.Resize(760, 860));
        await run.Capture("narrow");
        run.Equal("no finding label is cut off when narrow", "", string.Join(" | ", run.Trimmed(revised)));
        await run.Resize(1320, 860);

        // Both workspaces have a Review panel now; the app quits with alpha-project selected.
        run.Equal("the app quits with this workspace selected", a.WorkspaceId, SelectedWorkspace()?.Id);
        WalkthroughHandOver(run, new(_walkthroughFixtures!, [new(a.WorkspaceId, a.SurfaceId, alpha.Path, fixedRevision), new(b.WorkspaceId, b.SurfaceId, beta.Path, beta.Second)]));
    }

    /// <summary>The second launch: the app has just opened the session the first one saved. Each workspace's Review panel must
    /// still review its own terminal and repository, which hold a file of the same name.</summary>
    private async Task ReviewFindingsRestartedScene(WalkthroughRun run, WalkthroughHandover handover)
    {
        run.Begin("reopen after a restart");
        var (first, other) = (handover.Places[0], handover.Places[1]);
        string Label(string key) => Localizer.Get("ReviewHistory" + key);
        WalkthroughHistory HistoryOf(WalkthroughPlace place, string seed, int line)
        {
            var head = WalkthroughGit(place.Path, "rev-parse", "HEAD");
            var diff = WalkthroughDigest(seed + " diff");
            return new(head, diff, [Finding(WalkthroughDigest(seed), "open", false, line, [Observed("codex", head, diff, line, $"src/app.ts:{line}")])]);
        }
        ReviewHistoryReader.EngineFixture = WalkthroughEngine(new(StringComparer.OrdinalIgnoreCase)
        {
            [first.Path] = () => HistoryOf(first, "alpha restarted", 6),
            [other.Path] = () => HistoryOf(other, "beta restarted", 6),
        });
        run.Equal("the workspace selected at quit is selected again", first.WorkspaceId, SelectedWorkspace()?.Id);
        run.Contains("both projects' workspaces are back", "alpha-project | beta-project",
            string.Join(" | ", _snapshot.Workspaces.Where(workspace => workspace.Id == first.WorkspaceId || workspace.Id == other.WorkspaceId)
                .OrderBy(workspace => workspace.Id == first.WorkspaceId ? 0 : 1).Select(WorkspaceTitle)));
        run.Note("shells start again on this launch: a walkthrough runs them without the terminal host, which in the installed app keeps them running across a quit");

        foreach (var (place, name, otherName) in new[] { (first, "alpha", "beta"), (other, "beta", "alpha") })
        {
            run.Begin($"{name} after the restart");
            if (SelectedWorkspace()?.Id != place.WorkspaceId) await WalkthroughSelectByKeys(run, place.WorkspaceId);
            if (await WalkthroughRestoredReview(run, place) is not { } panel) continue;
            await run.Capture("restored");
            if (await WalkthroughOpenHistory(run, panel, $"{name} after the restart") is not { } history) continue;
            var buttons = WalkthroughFindingButtons(run, history);
            run.Equal("the restored review lists only this project's finding", $"{Label("Open")} · {ShortId($"{name} restarted")} · {Label("Line")} 6",
                string.Join(" | ", buttons.Select(WalkthroughRun.Name)));
            if (buttons.FirstOrDefault() is not Control button) continue;
            await WalkthroughReach(run, node => ReferenceEquals(node, button), history, button, "the finding");
            await run.Press(VirtualKey.Enter);
            await WalkthroughRun.Until(() => run.Texts(history).Contains(Label("Source")), 15000);
            var text = run.Text(history);
            run.Contains("its evidence is this project's committed source", $"second {name} line 6", text);
            run.Contains("at the commit the project was on at quit", place.Revision[..10], text);
            run.Assert("never the other project's source", !text.Contains($"{otherName} line", StringComparison.Ordinal), $"no {otherName} source", text);
            await run.Capture("source");
        }
    }

    /// <summary>Tabs to the Review history header, opens it with Space, picks Claude with Enter and waits for the list.</summary>
    private async Task<Expander?> WalkthroughOpenHistory(WalkthroughRun run, ReviewPanel panel, string label, Expander? replacing = null)
    {
        run.Begin($"open review history ({label})");
        var title = Localizer.Get("ReviewHistoryTitle");
        Expander? expander = null;
        await WalkthroughRun.Until(() => (expander = run.Find<Expander>(panel).FirstOrDefault(item =>
            item.IsLoaded && !ReferenceEquals(item, replacing) && item.Header as string == title)) is not null, 10000);
        if (expander is null) { run.Assert("Review history section", false, title, "missing"); return null; }
        run.Equal("the section's accessible name", title, WalkthroughRun.Name(expander));
        if (run.Named<Button>(Localizer.Get("CompanionRefresh"), panel) is { } refresh && !WalkthroughInside(run.Focused, panel))
            await run.StartFocus(refresh, "focus starts in the panel's header");
        await WalkthroughReach(run, node => WalkthroughOnHeader(node, expander), panel, expander, "the Review history header");
        run.Equal("Tab stops on the Review history header", title, WalkthroughRun.Name(run.Focused));
        if (expander.IsExpanded) run.Note($"{label}: Review history was still open");
        else await run.Press(VirtualKey.Space);
        run.Assert("Space opens it", await WalkthroughRun.Until(() => expander.IsExpanded, 3000));
        await run.Press(VirtualKey.Tab);
        run.Equal("the next Tab stop is the first author", Localizer.Get("ReviewHistoryClaude"), WalkthroughRun.Name(run.Focused));
        await run.Press(VirtualKey.Enter);
        var loaded = await WalkthroughRun.Until(() => WalkthroughFindingButtons(run, expander).Count > 0, 20000);
        run.Assert("Enter on Claude loads the findings", loaded, "finding buttons", run.Text(expander));
        return loaded ? expander : null;
    }

    private static List<ButtonBase> WalkthroughFindingButtons(WalkthroughRun run, DependencyObject root) =>
        run.Find<ButtonBase>(root).Where(button => AutomationProperties.GetAutomationId(button).StartsWith("ReviewHistoryFinding", StringComparison.Ordinal)).ToList();

    // ---- Run Inspector ----

    private static string RunUsage(long? input, long? output, long? read, long? write, long? reasoning) =>
        JsonSerializer.Serialize(new Dictionary<string, long?>
        {
            ["inputTokens"] = input, ["outputTokens"] = output, ["cacheReadTokens"] = read, ["cacheWriteTokens"] = write, ["reasoningTokens"] = reasoning,
            ["totalTokens"] = input is null || output is null ? null : input + output,
        });

    private static string RunAttemptJson(int order, int retry, string harness, string? model, string reason, string outcome, string evidence, long? duration, string usage) =>
        $$"""{"order":{{order}},"retry":{{retry}},"harness":"{{harness}}","model":{{(model is null ? "null" : $"\"{model}\"")}},"durationMs":{{(duration?.ToString() ?? "null")}},"outcome":"{{outcome}}","evidence":"{{evidence}}","stopReason":"{{reason}}","usage":{{usage}}}""";

    /// <summary>Seven attempts covering every state the Inspector names, captured two hours ago.</summary>
    private static string RunSnapshotJson(string? extra = null)
    {
        var updated = DateTimeOffset.UtcNow.AddHours(-2).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", System.Globalization.CultureInfo.InvariantCulture);
        string[] attempts =
        [
            RunAttemptJson(1, 0, "claude", "claude-opus-5-5", "approval", "escalated", "missing", null, RunUsage(300, null, null, null, null)),
            RunAttemptJson(2, 0, "claude", "claude-opus-5-5", "cancelled", "cancelled", "missing", 900, RunUsage(400, 20, 0, 0, 0)),
            RunAttemptJson(3, 0, "codex", "gpt-6.3-astra", "error", "failed", "fail", 1500, RunUsage(800, 40, 0, 0, 5)),
            RunAttemptJson(4, 0, "claude", "claude-opus-5-5", "completed", "succeeded", "pass", 2100, RunUsage(1200, 80, 0, 100, 10)),
            RunAttemptJson(5, 1, "claude", "claude-sonnet-5-5", "running", "in_progress", "missing", 3300, RunUsage(48000, 120, 9000, 0, 20)),
            RunAttemptJson(6, 0, "agy", "gemini-4-neon-high", "unknown", "in_progress", "cannot_tell", null, RunUsage(null, null, null, null, null)),
            RunAttemptJson(7, 0, "claude", "claude-sonnet-5-5", "running", "in_progress", "missing", 500, RunUsage(52000, 10, 47000, 0, 0)),
        ];
        return $$"""{"schemaVersion":1,"updatedAt":"{{updated}}","attempts":[{{string.Join(",", attempts)}}],"truncated":0,"totals":{{RunUsage(null, null, null, null, null)}}{{extra}}}""";
    }

    private static void SetClipboard(string text)
    {
        var data = new DataPackage();
        data.SetText(text);
        Clipboard.SetContent(data);
    }

    /// <summary>The Run Inspector scene. It pastes from and copies to the clipboard, so it runs only when the
    /// clipboard is empty or holds text it can put back, and puts that back afterwards.</summary>
    private async Task RunInspectorScene(WalkthroughRun run, Func<Task> steps)
    {
        run.Begin("clipboard");
        var content = Clipboard.GetContent();
        string? before = null;
        string? problem = null;
        var other = content.AvailableFormats.Where(format => !format.Contains("Text", StringComparison.OrdinalIgnoreCase) && format != "Locale").ToList();
        if (other.Count > 0) problem = "it holds formats the scene cannot put back: " + string.Join(", ", other);
        else if (content.Contains(StandardDataFormats.Text))
        {
            try { before = await content.GetTextAsync(); }
            catch (Exception error) when (error is System.Runtime.InteropServices.COMException or UnauthorizedAccessException) { problem = "its text could not be read"; }
        }
        if (!run.Assert("the clipboard can be put back afterwards", problem is null, "empty or text", problem)) return;
        try { await steps(); }
        finally
        {
            if (before is null) Clipboard.Clear();
            else SetClipboard(before);
        }
    }

    private async Task RunInspectorSteps(WalkthroughRun run)
    {
        run.Begin("fixtures");
        var repository = WalkthroughRepository("inspector");
        const string Summary = "SEEDED-SUMMARY fix sign-in for tenant 4711";
        const string Command = "echo-seeded-command";
        // Secrets, a summary, ids, a path and a command the diagnostics must never carry.
        var workspace = WalkthroughWorkspace(Summary, repository.Path, $"Write-Output '{WalkthroughSecret} {Command}'");
        await WalkthroughSelectByKeys(run, workspace.WorkspaceId);
        var terminal = _terminals[workspace.SurfaceId];
        // The redaction checks below only mean something once the seeded values are really on screen.
        if (!run.Assert("the seeded secret and command are on the terminal's screen",
            await WalkthroughRun.Until(() => WalkthroughScreen(terminal).Contains(WalkthroughSecret + Command, StringComparison.Ordinal), 20000))) return;
        if (await WalkthroughOpenReview(run, workspace.SurfaceId) is not { } panel) return;

        if (await WalkthroughOpenInspector(run, panel) is not var (inspector, paste)) return;
        string Text(string key) => Localizer.Get("Inspector" + key);
        Task PasteWithKeys(string clipboard, string what) => WalkthroughPasteSnapshot(run, inspector, paste, clipboard, what);
        var emptyInspector = WalkthroughReadable(run, inspector);

        run.Begin("unavailable snapshot");
        await PasteWithKeys($"not a snapshot {WalkthroughSecret}", "text that is not a snapshot, with a fake secret");
        run.Contains("an invalid paste reads as unavailable", Text("Invalid"), run.Text(inspector));
        run.Assert("the pasted text is not shown", !run.Text(inspector).Contains(WalkthroughSecret, StringComparison.Ordinal), "no secret", run.Text(inspector));
        await PasteWithKeys(RunSnapshotJson($",\"summary\":\"{Summary}\",\"command\":\"{Command}\",\"sessionId\":\"{workspace.SurfaceId}\""), "a snapshot with extra summary, command and id fields");
        run.Contains("a snapshot with fields outside the schema is refused", Text("Invalid"), run.Text(inspector));
        await run.Capture("unavailable");

        run.Begin("stale snapshot");
        var snapshot = RunSnapshotJson();
        await PasteWithKeys(snapshot, "a valid snapshot captured two hours ago");
        var picker = await WalkthroughConfirmSnapshot(run, inspector);
        if (picker is null) return;
        run.Assert("confirming moves focus to the attempt picker", await WalkthroughRun.Until(() => WalkthroughInside(run.Focused, picker), 2000), Text("Attempt"), WalkthroughRun.Name(run.Focused));
        var text = run.Text(inspector);
        run.Contains("an old snapshot is marked outdated", Text("Stale"), text);
        run.Contains("its latest attempt reads as running at capture, not live", $"{Text("Latest")} · {Text("Running")}", text);
        run.Contains("the view says it cannot show live activity", Text("Intro"), text);
        run.Assert("nothing claims a live worker", !Regex.IsMatch(text, "running now|live worker|is running", RegexOptions.IgnoreCase), "no live wording", text);
        run.Contains("reported values are labelled as reported", Text("Reported"), text);
        run.Assert("no estimate is shown", !Regex.IsMatch(text, "estimat|\\best\\.", RegexOptions.IgnoreCase), "no estimates", text);
        run.PlatformGap("Reported data distinct from estimates", "The Windows Run Inspector shows reported values only and labels them so; it has no estimated values to set apart.");
        run.Equal("the attempt picker's accessible name", Text("Attempt"), WalkthroughRun.Name(picker));
        run.Equal("the latest attempt is selected first", "6", picker.SelectedIndex.ToString());
        await run.Capture("stale-report");

        run.Begin("every state by keyboard");
        await WalkthroughReach(run, node => WalkthroughInside(node, picker), inspector, picker, "the attempt picker");
        var states = new[] { ("Unknown", 5), ("Retrying", 4), ("Completed", 3), ("Error", 2), ("Cancelled", 1), ("Approval", 0) };
        foreach (var (state, index) in states)
        {
            await WalkthroughStepPicker(run, picker, VirtualKey.Up);
            run.Equal($"Up selects attempt #{index + 1}", index.ToString(), picker.SelectedIndex.ToString());
            run.Contains($"attempt #{index + 1} reads {state}", Text(state), run.Text(inspector));
            if (index == 4)
            {
                text = run.Text(inspector);
                run.Contains("a model switch reads as previous → selected", $"{Text("Model")}: claude-opus-5-5 → claude-sonnet-5-5", text);
                run.Contains("a cache hit reads as reported cache reads", $"{Text("Read")}: 0 → 9000", text);
                run.Contains("a context increase reads as input growth", $"{Text("Input")}: 1200 → 48000", text);
                await run.Capture("compare");
            }
            if (index == 0)
            {
                text = run.Text(inspector);
                run.Contains("missing counts stay unknown", $"{Text("Output")}: {Text("Missing")}", text);
                run.Assert("a missing count never reads as zero", !text.Contains($"{Text("Output")}: 0", StringComparison.Ordinal), "no zero", text);
                await run.Capture("blocked");
            }
        }

        run.Begin("selection survives navigation");
        await WalkthroughStepPicker(run, picker, VirtualKey.Down);
        await WalkthroughStepPicker(run, picker, VirtualKey.Down);
        run.Equal("Down twice selects attempt #3", "2", picker.SelectedIndex.ToString());
        await run.Press(VirtualKey.Tab);
        run.Equal("Tab moves on to Copy diagnostics", Text("Copy"), WalkthroughRun.Name(run.Focused));
        await run.Press(VirtualKey.Tab, VirtualKey.Shift);
        run.Assert("Shift+Tab returns to the picker", WalkthroughInside(run.Focused, picker), "the attempt picker", WalkthroughRun.Name(run.Focused));
        run.Equal("the selection is still attempt #3", "2", picker.SelectedIndex.ToString());
        await PasteWithKeys(snapshot, "the same snapshot again");
        var confirm = run.Named<Button>(Text("Confirm"), inspector);
        if (confirm is not null)
        {
            await WalkthroughReach(run, node => ReferenceEquals(node, confirm), inspector, confirm, "the confirmation");
            await run.Press(VirtualKey.Enter);
            await WalkthroughRun.Until(() => (picker = run.Find<ComboBox>(inspector).FirstOrDefault()) is not null, 5000);
            run.Equal("pasting it again keeps attempt #3 selected", "2", picker?.SelectedIndex.ToString());
            run.Assert("confirming again moves focus to the attempt picker", picker is { } again && await WalkthroughRun.Until(() => WalkthroughInside(run.Focused, again), 2000),
                Text("Attempt"), WalkthroughRun.Name(run.Focused));
        }
        else run.Assert("confirm button after pasting again", false, Text("Confirm"), run.Text(inspector));
        if (picker is null) return;

        run.Begin("copy diagnostics");
        await WalkthroughReach(run, node => WalkthroughInside(node, picker), inspector, picker, "the attempt picker", backwards: true);
        await WalkthroughStepPicker(run, picker, VirtualKey.Down);
        await WalkthroughStepPicker(run, picker, VirtualKey.Down);
        run.Equal("attempt #5 selected", "4", picker.SelectedIndex.ToString());
        SetClipboard(WalkthroughSecret);
        await run.Press(VirtualKey.Tab);
        var copy = run.Focused as Button;
        run.Equal("Tab reaches Copy diagnostics", Text("Copy"), WalkthroughRun.Name(copy));
        await run.Press(VirtualKey.Enter);
        await WalkthroughRun.Until(() => copy?.Content as string == Text("Copied"), 3000);
        run.Equal("the button confirms the copy", Text("Copied"), copy?.Content as string);
        var copied = await Clipboard.GetContent().GetTextAsync();
        var allowed = new HashSet<string>(["capturedAt", "stale", "statusAtCapture", "reason", "evidence", "retries", "durationMs", .. RunSnapshot.Keys], StringComparer.Ordinal);
        var lines = copied.Split('\n');
        // Only allowlisted text goes into the report: a field name outside it shows only when it is a plain identifier.
        var outside = lines.Select(line => line.Split('=', 2)[0]).Where(field => !allowed.Contains(field))
            .Select(field => Regex.IsMatch(field, "^[A-Za-z]{1,40}$") ? field : "(other text)").ToList();
        run.Equal("only allowlisted fields are copied", "", string.Join(", ", outside));
        run.Assert("the copy names the selected attempt's state", lines.Contains("reason=running"), "reason=running", "missing");
        run.Assert("the copy marks the snapshot stale", lines.Contains("stale=true"), "stale=true", "missing");
        foreach (var (seed, value) in new[] { ("fake secret", WalkthroughSecret), ("workspace summary", Summary), ("command", Command), ("workspace id", workspace.WorkspaceId),
            ("surface id", workspace.SurfaceId), ("repository path", repository.Path), ("model", "claude-sonnet-5-5"), ("harness", "claude") })
            run.Assert($"the copy leaves out the {seed}", !copied.Contains(value, StringComparison.OrdinalIgnoreCase), "absent", "present");
        // Allowlisted fields with plain values only (timestamps, numbers, states); anything else is withheld.
        run.Note("copied diagnostics, allowlisted fields only:\n" + string.Join("\n", lines.Where(line => allowed.Contains(line.Split('=', 2)[0]))
            .Select(line => Regex.IsMatch(line.Split('=', 2).ElementAtOrDefault(1) ?? "", "^[A-Za-z0-9_.:+-]{0,40}$") ? line : line.Split('=', 2)[0] + "=(withheld)")));
        await run.Capture("copied");

        run.Begin("narrow window");
        run.Note("narrow: " + await run.Resize(760, 860));
        await run.Capture("narrow");
        run.Equal("no Inspector text is cut off when narrow", "", string.Join(" | ", run.Trimmed(inspector)));
        await run.Resize(1320, 860);

        run.Begin("an invalid snapshot after a valid one");
        // Whatever the valid report added to the section, on screen or for a screen reader, must be gone again.
        var reported = WalkthroughReadable(run, inspector).Except(emptyInspector).ToList();
        run.Assert("the valid report is on screen first", reported.Any(text => text.Contains("claude-sonnet-5-5", StringComparison.Ordinal)) && reported.Contains(Text("Attempt")),
            "attempt #5 and the attempt picker", string.Join(" | ", reported));
        await PasteWithKeys("{\"schemaVersion\":1,\"attempts\":[]}", "a snapshot with no attempts");
        run.Assert("an error is shown", run.Texts(inspector).Contains(Text("Invalid")), Text("Invalid"), run.Text(inspector));
        var left = WalkthroughReadable(run, inspector);
        run.Equal("nothing from the valid report is left in any text, name, help text or status", "", string.Join(" | ", left.Intersect(reported)));
        run.Equal("the error is all the section adds", Text("Invalid"), string.Join(" | ", left.Except(emptyInspector)));
        run.Assert("no attempt picker, confirmation or copy button is left",
            !run.Find<ComboBox>(inspector).Any() && run.Named<Button>(Text("Confirm"), inspector) is null && run.Named<Button>(Text("Copy"), inspector) is null,
            "only Paste snapshot", string.Join(" | ", run.Find<ButtonBase>(inspector).Select(WalkthroughRun.Name)));
        await run.Capture("invalid-after-valid");

        // Attempt #5 was the last one picked; the app quits with that choice saved and the snapshot gone.
        WalkthroughHandOver(run, new(_walkthroughFixtures!, [new(workspace.WorkspaceId, workspace.SurfaceId, repository.Path, repository.Second)], snapshot));
    }

    /// <summary>The second launch: the app has just opened the session the first one saved. The Inspector keeps the chosen
    /// attempt, not the snapshot, so a person pastes the same export again and finds their attempt selected.</summary>
    private async Task RunInspectorRestartedSteps(WalkthroughRun run, WalkthroughHandover handover)
    {
        run.Begin("reopen after a restart");
        var place = handover.Places[0];
        string Text(string key) => Localizer.Get("Inspector" + key);
        run.Equal("the workspace selected at quit is selected again", place.WorkspaceId, SelectedWorkspace()?.Id);
        if (await WalkthroughRestoredReview(run, place) is not { } panel) return;
        if (await WalkthroughOpenInspector(run, panel) is not var (inspector, paste)) return;
        run.Assert("no report shows before a snapshot is pasted", !run.Find<ComboBox>(inspector).Any(), "no attempt picker", run.Text(inspector));
        run.Note("the app saves which attempt was chosen, not the snapshot, so nothing shows until the same snapshot is pasted again");
        await run.Capture("reopened");

        run.Begin("the selected attempt survives the restart");
        await WalkthroughPasteSnapshot(run, inspector, paste, handover.Clipboard!, "the snapshot from before the restart");
        if (await WalkthroughConfirmSnapshot(run, inspector) is not { } picker) return;
        run.Equal("attempt #5, chosen before the restart, is selected (the latest is #7)", "4", picker.SelectedIndex.ToString());
        run.Contains("the picker shows it", "#5", picker.SelectedItem as string);
        var text = run.Text(inspector);
        run.Contains("its details show", $"{Text("Compare")} · #4 → #5", text);
        run.Contains("with its own model", $"{Text("Model")}: claude-opus-5-5 → claude-sonnet-5-5", text);
        run.Contains("and its own state", Text("Retrying"), text);
        await run.Capture("selection");
    }

    /// <summary>Everything a person can read or hear in the section: each text, and each element's accessible name, help
    /// text and status. Scroll bars are left out; they come and go with the content's height.</summary>
    private static HashSet<string> WalkthroughReadable(WalkthroughRun run, DependencyObject root)
    {
        static bool InScrollBar(DependencyObject? node)
        {
            for (; node is not null; node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node)) if (node is ScrollBar) return true;
            return false;
        }
        return run.All(root).OfType<UIElement>().Where(element => !InScrollBar(element))
            .SelectMany(element => new[] { (element as TextBlock)?.Text, WalkthroughRun.Name(element), WalkthroughRun.HelpText(element), WalkthroughRun.ItemStatus(element) })
            .Where(text => !string.IsNullOrEmpty(text) && !text.EndsWith("without a name)", StringComparison.Ordinal)).Select(text => text!).ToHashSet(StringComparer.Ordinal);
    }

    /// <summary>Tabs to the Run Inspector header and opens it with Space; returns the section and its Paste snapshot button.</summary>
    private async Task<(Expander Inspector, Button Paste)?> WalkthroughOpenInspector(WalkthroughRun run, ReviewPanel panel)
    {
        run.Begin("open the Run Inspector");
        var title = Localizer.Get("InspectorTitle");
        var inspector = run.Find<Expander>(panel).FirstOrDefault(item => item.Header as string == title);
        if (inspector is null) { run.Assert("Run Inspector section", false, title, "missing"); return null; }
        run.Equal("the section's accessible name", title, WalkthroughRun.Name(inspector));
        if (run.Named<Button>(Localizer.Get("CompanionRefresh"), panel) is { } refresh) await run.StartFocus(refresh, "focus starts in the panel's header");
        await WalkthroughReach(run, node => WalkthroughOnHeader(node, inspector), panel, inspector, "the Run Inspector header");
        run.Equal("Tab stops on the Run Inspector header", title, WalkthroughRun.Name(run.Focused));
        await run.Press(VirtualKey.Space);
        run.Assert("Space opens it", await WalkthroughRun.Until(() => inspector.IsExpanded, 3000));
        var label = Localizer.Get("InspectorPaste");
        var paste = run.Named<Button>(label, inspector);
        if (paste is null) { run.Assert("Paste snapshot button", false, label, "missing"); return null; }
        return (inspector, paste);
    }

    /// <summary>Puts text on the clipboard and pastes it with the Paste snapshot button.</summary>
    private static async Task WalkthroughPasteSnapshot(WalkthroughRun run, Expander inspector, Button paste, string clipboard, string what)
    {
        SetClipboard(clipboard);
        run.Did($"clipboard: {what}");
        await WalkthroughReach(run, node => ReferenceEquals(node, paste), inspector, paste, "Paste snapshot", backwards: !WalkthroughOnHeader(run.Focused, inspector));
        await run.Press(VirtualKey.Enter);
        await WalkthroughRun.Pause(600);
        run.Assert("focus stays on Paste snapshot after pasting", ReferenceEquals(run.Focused, paste), Localizer.Get("InspectorPaste"), WalkthroughRun.Name(run.Focused));
    }

    /// <summary>Confirms a pasted snapshot; returns the report's attempt picker.</summary>
    private static async Task<ComboBox?> WalkthroughConfirmSnapshot(WalkthroughRun run, Expander inspector)
    {
        var label = Localizer.Get("InspectorConfirm");
        var confirm = run.Named<Button>(label, inspector);
        if (confirm is null) { run.Assert("confirm button", false, label, run.Text(inspector)); return null; }
        await WalkthroughReach(run, node => ReferenceEquals(node, confirm), inspector, confirm, "the confirmation");
        await run.Press(VirtualKey.Enter);
        ComboBox? picker = null;
        run.Assert("confirming shows the report", await WalkthroughRun.Until(() => (picker = run.Find<ComboBox>(inspector).FirstOrDefault()) is not null, 5000));
        return picker;
    }

    /// <summary>Moves the attempt picker one item with an arrow key; when the arrow opened the list instead, Enter takes the item.</summary>
    private static async Task WalkthroughStepPicker(WalkthroughRun run, ComboBox picker, VirtualKey arrow)
    {
        var before = picker.SelectedIndex;
        await run.Press(arrow);
        if (picker.IsDropDownOpen) await run.Press(VirtualKey.Enter);
        if (picker.SelectedIndex != before) return;
        // Closed WinUI combo boxes may ignore arrows: open with Alt+Down, move, take it with Enter.
        await run.Press(VirtualKey.Down, VirtualKey.Menu);
        await run.Press(arrow);
        await run.Press(VirtualKey.Enter);
        await WalkthroughRun.Until(() => !picker.IsDropDownOpen, 2000);
    }
}
