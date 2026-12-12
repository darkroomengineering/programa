namespace Programa;

/// <summary>What a task Ultra proposed does when the owner presses Start, as macOS's GlobalChatController.run: a new
/// worktree of the repository on its own branch, opened in the background as a workspace named for the task, with
/// the provider Ultra uses started there as a visible agent. Its questions and approvals reach the owner like any
/// agent's.</summary>
public sealed partial class MainWindow
{
    /// <summary>How long the new agent has to report running, as on macOS.</summary>
    private static readonly TimeSpan TaskStartTimeout = TimeSpan.FromSeconds(60);

    internal sealed class GlobalTasks : IGlobalChatTasks
    {
        internal static readonly GlobalTasks Shared = new();

        public IReadOnlyList<TaskRepository> Repositories() => TaskAccess.Shared.Repositories;

        public string? TopLevel(string path)
        {
            try { return Worktrees.RepoRoot(path); }
            catch (Exception error) when (error is Worktrees.GitException or IOException or UnauthorizedAccessException or ArgumentException or System.ComponentModel.Win32Exception) { return null; }
        }

        public (TaskRepository? Granted, TaskGrantRefusal? Refused) Grant(string checkout) => TaskAccess.Shared.Grant(checkout, byUltra: true);

        /// <summary>macOS types the provider with the prompt read from a file by the shell. Windows shells (PowerShell,
        /// cmd.exe, or whatever the owner set) and npm's .cmd launchers cannot take arbitrary text as an argument
        /// safely, so the provider starts bare and the prompt is pasted into it, as a confirmed follow-up is, once its
        /// hooks report it idle. No shell ever parses the prompt.</summary>
        public async Task<GlobalTaskOutcome> StartAsync(TaskRepository repository, string branch, string title, string prompt, GlobalChatProvider provider, Func<bool> allowsTasks)
        {
            bool Authorized() => allowsTasks() && TaskAccess.Shared.Contains(repository);
            if (!Authorized()) return new GlobalTaskOutcome.Failed();
            WorktreeEntry entry;
            string main;
            try
            {
                (entry, main) = await Task.Run(() => (Worktrees.Create(repository.Checkout, branch, null, null), Worktrees.List(repository.Checkout)[0].Path));
            }
            catch (Exception error) when (error is Worktrees.GitException or IOException or UnauthorizedAccessException or ArgumentException or System.ComponentModel.Win32Exception)
            {
                return new GlobalTaskOutcome.Failed();
            }
            // Task Access can change while git runs.
            var window = WindowRegistry.Current ?? WindowRegistry.Windows.FirstOrDefault();
            if (!Authorized() || window is null)
            {
                await RemoveWorktree(repository.Checkout, entry);
                return new GlobalTaskOutcome.Failed();
            }
            var workspaceId = window.OpenWorktree(repository.Checkout, entry, focus: false, initialCommand: provider.Raw(), mainCheckout: main);
            window.Apply(new { command = "rename_workspace", workspace_id = workspaceId, title });
            var surfaceId = window._snapshot.Workspaces.FirstOrDefault(item => item.Id == workspaceId)?.SelectedPane?.SelectedSurfaceId;
            var (workspace, surface) = (GlobalIds.For(workspaceId), surfaceId is null ? (Guid?)null : GlobalIds.For(surfaceId));
            for (var waited = TimeSpan.Zero; waited <= TaskStartTimeout; waited += TimeSpan.FromSeconds(1))
            {
                if (!Authorized()) break;
                if (surface is { } target && GlobalAccess.Shared.SendTaskPrompt(workspace, target, provider, prompt))
                    return new GlobalTaskOutcome.Started(workspace, surface);
                await Task.Delay(TimeSpan.FromSeconds(1));
            }
            return await window.DiscardTaskWorkspace(workspaceId, surfaceId, repository.Checkout, entry)
                ? new GlobalTaskOutcome.Removed()
                : new GlobalTaskOutcome.LeftOpen(workspace, surface);
        }

        private static async Task<bool> RemoveWorktree(string repository, WorktreeEntry entry)
        {
            try
            {
                await Task.Run(() => Worktrees.Remove(repository, entry, force: false));
                return true;
            }
            catch (Exception error) when (error is Worktrees.GitException or IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception) { return false; }
        }

        /// <summary>Closes the task's workspace when nothing runs under its shell, then removes its worktree. False,
        /// leaving the workspace, when something still runs there or git keeps the worktree (it holds changes).</summary>
        internal static async Task<bool> Discard(MainWindow window, string workspaceId, string? surfaceId, string repository, WorktreeEntry entry)
        {
            if (window._snapshot.Workspaces.Any(item => item.Id == workspaceId))
            {
                if (surfaceId is not null && window._terminals.GetValueOrDefault(surfaceId) is { ShellPid: not 0 } terminal && HasChildren(terminal.ShellPid)) return false;
                window.CloseWorkspacesOn(entry.Path);
            }
            return await RemoveWorktree(repository, entry);
        }

        private static bool HasChildren(uint pid) => ProcessTree.Snapshot().Any(pair => pair.Key != pid && pair.Value.Parent == pid);
    }

    private Task<bool> DiscardTaskWorkspace(string workspaceId, string? surfaceId, string repository, WorktreeEntry entry) =>
        GlobalTasks.Discard(this, workspaceId, surfaceId, repository, entry);
}
