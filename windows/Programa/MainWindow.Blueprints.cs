using System.Text.Json;

namespace Programa;

/// <summary>`blueprint.launch`, as on macOS (Sources/TerminalController+Blueprint.swift): a blueprint opens as a
/// workspace in the repository, or in a new worktree of it, with its layout, its command or its agent. It never
/// takes focus: the new workspace is not selected, whatever window is on screen. The checks are in
/// <see cref="BlueprintControl"/>; this opens the workspace on the paths worktree.create and Ultra's tasks use.</summary>
public sealed partial class MainWindow
{
    private async Task<object?> LaunchBlueprintAsync(JsonElement p)
    {
        var launch = BlueprintControl.PrepareLaunch(p, BlueprintStore.Shared, WorktreeSettings.Load().Directory);
        var plan = launch.Plan;
        // A layout that is not there is refused before git creates anything.
        LayoutNode? layout = null;
        if (plan.Layout is { } layoutName)
            layout = BlueprintControl.FindLayout(layoutName) ?? throw new ControlException("layout_not_found", $"No saved layout or preset named '{layoutName}'");

        WorktreeEntry? entry = null;
        var branchExisted = false;
        var mainCheckout = launch.GitRoot;
        if (plan.UsesWorktree)
        {
            var (gitRoot, branch) = (launch.GitRoot!, plan.WorktreeBranch!);
            try
            {
                entry = Worktrees.Create(gitRoot, branch, plan.BaseBranch, plan.WorkingDirectory, out branchExisted);
                mainCheckout = Worktrees.List(gitRoot)[0].Path;
            }
            catch (Worktrees.GitException error) when (error.Code == "branch_checked_out")
            {
                throw new ControlException(error.Code, error.Message, new { existing_path = Worktrees.List(gitRoot).FirstOrDefault(item => item.Branch == branch)?.Path });
            }
            catch (Worktrees.GitException error)
            {
                throw new ControlException(error.Code, error.Message);
            }
        }

        string workspaceId;
        string? surfaceId;
        WorktreeSetupJob? job;
        try
        {
            (workspaceId, surfaceId, job) = await OnUiThreadAsync(() => Task.FromResult(OpenBlueprintWorkspace(plan, layout, entry, branchExisted, launch.GitRoot, mainCheckout)));
        }
        catch (Exception error) when (entry is not null)
        {
            // Nothing opened, so the worktree this launch made goes, and the branch if it made that too.
            await RemoveUnusedBlueprintWorktree(launch.GitRoot!, entry, plan.WorktreeBranch!, branchExisted, error);
            throw;
        }

        if (plan.AgentPrompt is { } prompt && surfaceId is not null)
            _ = DeliverBlueprintPromptAsync(workspaceId, surfaceId, plan.WorkspaceTitle, plan.Provider == BlueprintProvider.Codex ? GlobalChatProvider.Codex : GlobalChatProvider.Claude, prompt);

        var payload = new Dictionary<string, object?>
        {
            ["blueprint_id"] = plan.BlueprintId,
            ["mode"] = plan.Mode.Wire(),
            ["workspace_id"] = workspaceId,
            ["window_id"] = WindowId,
            ["working_directory"] = entry?.Path ?? plan.WorkingDirectory,
            ["verify_command"] = plan.VerifyCommand,
        };
        if (entry is not null) payload["worktree"] = new { path = entry.Path, branch = entry.Branch, repo = plan.RepoRoot };
        if (job is not null)
        {
            var phase = launch.WaitForSetup ? await job.WaitAsync(TimeSpan.FromSeconds(WorktreeSetupConfig.MaxTimeoutSeconds + 60)) : job.Phase;
            payload["provision"] = phase.Payload();
        }
        return payload;
    }

    /// <summary>Opens the plan's workspace without selecting it (unless the plan does), on the UI thread: in the new
    /// worktree when there is one, else in the plan's directory. An agent mode starts the provider bare; its prompt
    /// follows once it is ready (<see cref="DeliverBlueprintPromptAsync"/>), as a started Ultra task's does, because
    /// no Windows shell takes arbitrary text safely on a command line.</summary>
    private (string WorkspaceId, string? SurfaceId, WorktreeSetupJob? Job) OpenBlueprintWorkspace(BlueprintLaunchPlan plan, LayoutNode? layout, WorktreeEntry? entry, bool branchExisted, string? gitRoot, string? mainCheckout)
    {
        var initialCommand = plan.Mode.LaunchesAgent()
            ? (plan.Provider == BlueprintProvider.Codex ? GlobalChatProvider.Codex : GlobalChatProvider.Claude).Raw()
            : plan.InitialCommand;
        string workspaceId;
        WorktreeSetupJob? job = null;
        if (entry is not null)
        {
            workspaceId = OpenWorktree(gitRoot!, entry, plan.Select, layout, initialCommand, mainCheckout);
            Apply(new { command = "rename_workspace", workspace_id = workspaceId, title = plan.WorkspaceTitle });
            job = StartWorktreeSetup(workspaceId, gitRoot!, entry, branchExisted, canPrompt: false);
        }
        else
        {
            if (layout is not null) workspaceId = ApplyLayout(layout, null, plan.WorkingDirectory, plan.Select, plan.WorkspaceTitle);
            else
            {
                workspaceId = Id("workspace");
                var surface = Id("surface");
                var create = new { command = "create_workspace", workspace_id = workspaceId, pane_id = Id("pane"), surface_id = surface, session_id = Id("session"), placement = WorkspacePlacement };
                if (plan.Select)
                {
                    _nextTerminalDirectory = plan.WorkingDirectory;
                    Apply(create);
                }
                else CreateKeepingSelection(create, workspaceId, surface, plan.WorkingDirectory, null);
                Apply(new { command = "rename_workspace", workspace_id = workspaceId, title = plan.WorkspaceTitle });
            }
            if (initialCommand is not null) QueueInitialCommand(workspaceId, initialCommand);
        }
        var surfaceId = _snapshot.Workspaces.FirstOrDefault(item => item.Id == workspaceId)?.SelectedPane?.SelectedSurfaceId;
        return (workspaceId, surfaceId, job);
    }

    private async Task RemoveUnusedBlueprintWorktree(string gitRoot, WorktreeEntry entry, string branch, bool branchExisted, Exception original)
    {
        try
        {
            // Its shells hold the directory open on Windows, so any workspace made on it closes first.
            await OnUiThread(() => CloseWorkspacesOn(entry.Path));
            await Task.Run(() => Worktrees.Remove(gitRoot, entry, force: false));
            if (!branchExisted) await Task.Run(() => Worktrees.DeleteBranchIfUnused(gitRoot, branch));
        }
        catch (Exception error) when (error is Worktrees.GitException or ControlException or IOException or UnauthorizedAccessException)
        {
            throw new ControlException("cleanup_failed", $"{original.Message}. The unused worktree could not be removed.",
                new { original_code = (original as ControlException)?.Code ?? "internal_error", worktree_path = entry.Path });
        }
    }

    /// <summary>Pastes the prompt into the started agent once its hooks report it idle at its prompt, for up to a
    /// minute as for an Ultra task. A launch that has already answered cannot fail for it, so when the agent never
    /// gets ready a notification says the prompt was not sent.</summary>
    private async Task DeliverBlueprintPromptAsync(string workspaceId, string surfaceId, string title, GlobalChatProvider provider, string prompt)
    {
        var (workspace, surface) = (GlobalIds.For(workspaceId), GlobalIds.For(surfaceId));
        try
        {
            for (var waited = TimeSpan.Zero; waited <= TaskStartTimeout; waited += TimeSpan.FromSeconds(1))
            {
                // 0 not ready yet, 1 sent, 2 the workspace is gone.
                var state = (int)(await OnUiThread(() =>
                    _snapshot.Workspaces.All(item => item.Id != workspaceId) ? 2 : GlobalAccess.Shared.SendTaskPrompt(workspace, surface, provider, prompt) ? 1 : 0))!;
                if (state != 0) return;
                await Task.Delay(TimeSpan.FromSeconds(1));
            }
            await OnUiThread(() =>
            {
                var looking = IsLookingAt(surfaceId);
                _notifications.Post(workspaceId, surfaceId, Localizer.Get("BlueprintPromptNotSentTitle"),
                    string.Format(Localizer.Get("BlueprintPromptNotSentBody"), provider.Title(), title), toast: !looking);
                return null;
            });
        }
        catch (ControlException) { } // The app is closing.
    }
}
