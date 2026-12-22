using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Programa;

/// <summary>`--walkthrough`: the scene runner on the real window (see <see cref="Walkthrough"/>). Fixtures are temp git
/// repositories and terminals that print synthetic OSC 7501 reports; nothing reaches an agent, Engine or the network.</summary>
public sealed partial class MainWindow
{
    private string? _walkthroughFixtures;
    private WalkthroughHandover? _walkthroughHandover;

    /// <summary>A workspace a scene set up on a repository: its ids, the repository and its commit when the app quit.</summary>
    private sealed record WalkthroughPlace(string WorkspaceId, string SurfaceId, string Path, string Revision);

    /// <summary>What a scene's first launch leaves its second one, beside the session the app saved by itself: the fixture
    /// folder still on disk, what to expect in it, and the text a person would paste again.</summary>
    private sealed record WalkthroughHandover(string Fixtures, WalkthroughPlace[] Places, string? Clipboard = null);

    private static string WalkthroughHandoverPath(Walkthrough.Request request) => Path.Combine(request.DataFolder, "handover.json");

    /// <summary>Ends a scene's first launch: the app then quits, saving its session, and `&lt;scene&gt;-restarted` goes on from it.</summary>
    private void WalkthroughHandOver(WalkthroughRun run, WalkthroughHandover handover)
    {
        Directory.CreateDirectory(run.Request.DataFolder);
        File.WriteAllText(WalkthroughHandoverPath(run.Request), JsonSerializer.Serialize(handover));
        _walkthroughHandover = handover;
    }

    /// <summary>What the first launch left. Its fixture folder is deleted at the end, so it must be the one that launch
    /// made: the folder's owner file names the data folder both launches share, which no other run uses.</summary>
    private static WalkthroughHandover WalkthroughTakeOver(Walkthrough.Request request)
    {
        var handover = JsonSerializer.Deserialize<WalkthroughHandover>(File.ReadAllText(WalkthroughHandoverPath(request)))
            ?? throw new InvalidDataException("the first launch left no handover");
        if (Path.GetDirectoryName(handover.Fixtures) != Path.TrimEndingDirectorySeparator(Path.GetTempPath()) ||
            !Path.GetFileName(handover.Fixtures).StartsWith(WalkthroughFixturePrefix, StringComparison.Ordinal))
            throw new InvalidDataException($"{handover.Fixtures} is not a walkthrough's fixture folder");
        var owner = Path.Combine(handover.Fixtures, WalkthroughOwnerFile);
        if (!File.Exists(owner) || File.ReadAllText(owner) != request.DataFolder)
            throw new InvalidDataException($"{handover.Fixtures} does not belong to the run in {request.DataFolder}");
        return handover;
    }

    /// <summary>A new fixture folder that says which run it belongs to.</summary>
    private static string WalkthroughMakeFixtures(Walkthrough.Request request)
    {
        var folder = Directory.CreateTempSubdirectory(WalkthroughFixturePrefix).FullName;
        File.WriteAllText(Path.Combine(folder, WalkthroughOwnerFile), request.DataFolder);
        return folder;
    }

    private const string WalkthroughFixturePrefix = "programa-walkthrough-";
    private const string WalkthroughOwnerFile = "walkthrough-owner.txt";

    private async Task RunWalkthroughAsync(Walkthrough.Request request)
    {
        Directory.CreateDirectory(request.Folder);
        var run = new WalkthroughRun(this, request);
        Exception? crash = null;
        try
        {
            if (request.WalkthroughRestarted) _walkthroughHandover = WalkthroughTakeOver(request);
            _walkthroughFixtures = _walkthroughHandover?.Fixtures ?? WalkthroughMakeFixtures(request);
            // Claude's own session store is never read: the scenes that need one write it here.
            AgentSessions.ClaudeProjects = Directory.CreateDirectory(Path.Combine(_walkthroughFixtures, "claude-projects")).FullName;
            run.Begin("setup");
            run.Assert("first terminal started", await WalkthroughRun.Until(() => _terminals.Values.FirstOrDefault()?.HasSnapshot == true, 20000));
            run.Note("window: " + await run.Resize(1320, 860));
            run.Assert("keys reach the window through SendInput", await run.PrepareKeyboard(), "window in the foreground", "not in the foreground");
            var scale = new Windows.UI.ViewManagement.UISettings().TextScaleFactor;
            if (request.Enlarged) run.Assert("system text scale is enlarged", scale >= 2, ">= 2", scale.ToString(System.Globalization.CultureInfo.InvariantCulture));
            await (request.Scene switch
            {
                "review-findings" => ReviewFindingsScene(run),
                "review-findings-restarted" => ReviewFindingsRestartedScene(run, _walkthroughHandover!),
                "run-inspector" => RunInspectorScene(run, () => RunInspectorSteps(run)),
                "run-inspector-restarted" => RunInspectorScene(run, () => RunInspectorRestartedSteps(run, _walkthroughHandover!)),
                "first-run-approvals" => FirstRunApprovalsScene(run),
                "waiting-for-you" => WaitingForYouScene(run),
                _ => MissionProgressScene(run),
            });
        }
        catch (Exception error)
        {
            crash = error;
            LaunchLog.Write($"walkthrough {request.Scene} crashed: {error}");
        }
        ReviewHistoryReader.EngineFixture = null;
        try { run.WriteReport(crash); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { LaunchLog.Write($"walkthrough report not written: {error.Message}"); }
        LaunchLog.Write($"walkthrough {request.Scene}: {(crash is null && run.Failures == 0 ? "passed" : $"{run.Failures} miss(es){(crash is null ? "" : ", crashed")}")}");
        if (!request.WalkthroughRestarted && _walkthroughHandover is not null)
        {
            // Quit as a person does: it saves the session the second launch opens. The fixtures stay for it.
            // The process may end with its last window, so the result is set first.
            Environment.ExitCode = crash is null && run.Failures == 0 ? 0 : 1;
            WindowRegistry.Quit();
            await Task.Delay(1000);
            Environment.Exit(Environment.ExitCode);
        }
        // Shells first, so the temp repositories they sit in can go.
        foreach (var terminal in _terminals.Values.ToList()) terminal.Close();
        await Task.Delay(500);
        try { if (_walkthroughFixtures is { } folder) Directory.Delete(folder, recursive: true); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        Environment.Exit(crash is null && run.Failures == 0 ? 0 : 1);
    }

    // ---- Fixtures ----

    /// <summary>A 64-digit lowercase hex digest of the seed, as Engine writes ids and digests.</summary>
    private static string WalkthroughDigest(string seed) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(seed)));

    /// <summary>Runs git in a fixture repository; returns its trimmed output, throwing on failure. Git sees none of
    /// the caller's GIT_* variables (GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE would aim it at a real repository) and
    /// no system or global config, so hooks, templates and signing settings stay out of the fixtures.</summary>
    private string WalkthroughGit(string repository, params string[] arguments)
    {
        var start = new ProcessStartInfo("git") { WorkingDirectory = repository, UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var name in start.Environment.Keys.Where(name => name.StartsWith("GIT_", StringComparison.OrdinalIgnoreCase)).ToList())
            start.Environment.Remove(name);
        var globalConfig = Path.Combine(_walkthroughFixtures!, "empty.gitconfig");
        if (!File.Exists(globalConfig)) File.WriteAllText(globalConfig, "");
        start.Environment["GIT_CONFIG_NOSYSTEM"] = "1";
        start.Environment["GIT_CONFIG_GLOBAL"] = globalConfig;
        start.Environment["GIT_TERMINAL_PROMPT"] = "0";
        foreach (var argument in new[] { "-c", "user.name=Walkthrough", "-c", "user.email=walkthrough@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false" }.Concat(arguments))
            start.ArgumentList.Add(argument);
        using var process = Process.Start(start) ?? throw new InvalidOperationException("git did not start");
        var output = process.StandardOutput.ReadToEnd();
        var errors = process.StandardError.ReadToEnd();
        process.WaitForExit();
        if (process.ExitCode != 0) throw new InvalidOperationException($"git {string.Join(' ', arguments)} failed: {errors}");
        return output.Trim();
    }

    /// <summary>A new git repository under the fixture folder with src/app.ts committed twice: its top level as git
    /// names it, the commits' ids, and an uncommitted edit so the review has a diff.</summary>
    private (string Path, string First, string Second) WalkthroughRepository(string name)
    {
        var path = Path.Combine(_walkthroughFixtures!, name);
        Directory.CreateDirectory(Path.Combine(path, "src"));
        WalkthroughGit(path, "init", "-q", "--template=", "-b", "main");
        // Stage nothing until git's repository is the one just made: a marker written into the new .git must be
        // where git says its git directory is.
        var marker = $"walkthrough-{Guid.NewGuid():N}";
        File.WriteAllText(Path.Combine(path, ".git", marker), "");
        var gitDirectory = WalkthroughGit(path, "rev-parse", "--absolute-git-dir");
        if (!File.Exists(Path.Combine(gitDirectory, marker)))
            throw new InvalidOperationException($"git in {path} uses {gitDirectory}, not the fixture repository");
        string Lines(string tag) => string.Join("\n", Enumerable.Range(1, 12).Select(line => $"export const {name}{line} = \"{tag} {name} line {line}\";")) + "\n";
        File.WriteAllText(Path.Combine(path, "src", "app.ts"), Lines("first"));
        WalkthroughGit(path, "add", "-A");
        WalkthroughGit(path, "commit", "-q", "-m", "first");
        var first = WalkthroughGit(path, "rev-parse", "HEAD");
        File.WriteAllText(Path.Combine(path, "src", "app.ts"), Lines("second"));
        WalkthroughGit(path, "commit", "-q", "-am", "second");
        var second = WalkthroughGit(path, "rev-parse", "HEAD");
        File.AppendAllText(Path.Combine(path, "src", "app.ts"), $"export const pending = \"{name} uncommitted\";\n");
        // Git's own spelling of the folder (long names, not the 8.3 temp path), as the Review panel reads it.
        return (Path.GetFullPath(WalkthroughGit(path, "rev-parse", "--show-toplevel")), first, second);
    }

    /// <summary>A workspace (not selected) with one terminal in <paramref name="directory"/> that first runs <paramref name="command"/>.</summary>
    private (string WorkspaceId, string SurfaceId) WalkthroughWorkspace(string title, string? directory, string? command = null)
    {
        var workspaceId = Id("workspace");
        var surfaceId = Id("surface");
        CreateKeepingSelection(new { command = "create_workspace", workspace_id = workspaceId, pane_id = Id("pane"), surface_id = surfaceId, session_id = Id("session"), placement = WorkspacePlacement },
            workspaceId, surfaceId, directory, command);
        Apply(new { command = "rename_workspace", workspace_id = workspaceId, title });
        return (workspaceId, surfaceId);
    }

    /// <summary>A PowerShell line that prints one OSC 7501 report (msg in base64, as the protocol requires) and then
    /// waits, so no prompt clears it.</summary>
    private static string WalkthroughStatusCommand(string report, string? message) =>
        $"[Console]::Write([char]27 + ']7501;{report}{(message is null ? "" : ":msg=" + Convert.ToBase64String(Encoding.UTF8.GetBytes(message)))}' + [char]27 + '\\'); Start-Sleep -Seconds 900";

    /// <summary>Picks a workspace with its Ctrl+number shortcut, as a person would.</summary>
    private async Task<bool> WalkthroughSelectByKeys(WalkthroughRun run, string workspaceId)
    {
        var number = _snapshot.Workspaces.ToList().FindIndex(workspace => workspace.Id == workspaceId) + 1;
        if (number is < 1 or > 8) return run.Assert($"workspace {workspaceId} has a Ctrl+number shortcut", false, "position 1-8", number.ToString());
        await run.Press(VirtualKey.Number0 + number, VirtualKey.Control);
        return run.Assert($"Ctrl+{number} selects the workspace", await WalkthroughRun.Until(() => SelectedWorkspace()?.Id == workspaceId, 3000),
            workspaceId, SelectedWorkspace()?.Id);
    }

    /// <summary>Review changes for the selected workspace's terminal. The action has no default shortcut, so it runs
    /// as the command palette and the pane's Review button run it.</summary>
    private async Task<ReviewPanel?> WalkthroughOpenReview(WalkthroughRun run, string sourceSurfaceId)
    {
        run.Did("command open_review (no default shortcut; the palette and pane button run the same action)");
        Commands["open_review"]();
        ReviewPanel? panel = null;
        var opened = await WalkthroughRun.Until(() =>
            (panel = _panels.Values.OfType<ReviewPanel>().FirstOrDefault(item => item.SourceSurfaceId == sourceSurfaceId)) is { IsLoaded: true, Snapshot: not null }, 15000);
        run.Assert("review panel opens beside the terminal", opened, "a loaded review panel", panel is null ? "none" : $"loaded={panel.IsLoaded}, error={panel.Error}");
        await WalkthroughRun.Pause(500);
        return opened ? panel : null;
    }

    /// <summary>The terminal's screen without whitespace, so a reflow after a split or resize reads the same.</summary>
    private static string WalkthroughScreen(TerminalView terminal) => System.Text.RegularExpressions.Regex.Replace(terminal.ScreenText() ?? "", "\\s+", "");

    /// <summary>Checks nothing was typed into the terminal since <paramref name="before"/>. A narrower pane rewraps the
    /// prompt and can push its head off screen, so the shorter screen must end the longer one; typed text would follow
    /// the prompt and break that.</summary>
    private static void WalkthroughUntyped(WalkthroughRun run, string what, string before, TerminalView terminal)
    {
        var after = WalkthroughScreen(terminal);
        run.Assert(what, after.Length > 0 && (after.EndsWith(before, StringComparison.Ordinal) || before.EndsWith(after, StringComparison.Ordinal)), before, after);
    }

    /// <summary>The Review panel the app restored in the selected workspace, once it has read its project. Checks it is the
    /// only one there and still reviews this workspace's terminal and repository.</summary>
    private async Task<ReviewPanel?> WalkthroughRestoredReview(WalkthroughRun run, WalkthroughPlace place)
    {
        List<ReviewPanel> Shown() => (SelectedWorkspace()?.Panes ?? []).SelectMany(pane => pane.Surfaces)
            .Select(surface => _panels.GetValueOrDefault(surface.Id)).OfType<ReviewPanel>().ToList();
        await WalkthroughRun.Until(() => Shown() is [{ IsLoaded: true, Snapshot: not null }], 20000);
        var panels = Shown();
        if (!run.Assert("one Review panel comes back, with its project read", panels is [{ IsLoaded: true, Snapshot: not null }], "a loaded review panel",
            panels.Count == 0 ? "none" : string.Join(", ", panels.Select(item => $"loaded={item.IsLoaded}, read={item.Snapshot is not null}, error={item.Error}")))) return null;
        run.Equal("it reviews the terminal it was opened from", place.SurfaceId, panels[0].SourceSurfaceId);
        run.Equal("it reads that terminal's repository", place.Path, panels[0].Snapshot!.Root);
        run.Equal("the terminal is back in that repository", place.Path, _terminals.GetValueOrDefault(place.SurfaceId)?.WorkingDirectory);
        return panels[0];
    }

    private static bool WalkthroughInside(DependencyObject? node, DependencyObject container) => WalkthroughRun.Inside(node, container);

    /// <summary>Moves focus with Tab (or Shift+Tab) until it matches, never leaving <paramref name="scope"/>, so Tab
    /// never lands in a terminal (which would type it). When focus leaves the scope first, the run says so and puts
    /// focus on <paramref name="fallback"/>.</summary>
    private static async Task<bool> WalkthroughReach(WalkthroughRun run, Func<DependencyObject?, bool> match, DependencyObject scope, Control fallback,
        string what, bool backwards = false, int limit = 25)
    {
        for (var index = 0; index < limit && !match(run.Focused); index++)
        {
            if (!WalkthroughInside(run.Focused, scope)) break;
            if (backwards) await run.Press(VirtualKey.Tab, VirtualKey.Shift);
            else await run.Press(VirtualKey.Tab);
        }
        if (match(run.Focused)) return true;
        run.Assert($"Tab reaches {what}", false, what, $"focus on {WalkthroughRun.Name(run.Focused)}");
        await run.StartFocus(fallback, $"Tab left the view before {what}");
        return match(run.Focused);
    }

    /// <summary>The expander's header button: what Tab stops on and Space toggles.</summary>
    private static bool WalkthroughOnHeader(DependencyObject? node, Expander expander) =>
        WalkthroughInside(node, expander) && expander.Content is DependencyObject content && !WalkthroughInside(node, content);
}
