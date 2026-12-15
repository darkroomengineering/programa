namespace Programa;

/// <summary>The paired phone's view of this PC's workspaces (CompanionWorkspaceService's host), as macOS's
/// MobileChatWorkspaceHost: the same workspaces, terminals, prompts and cards the Global chat sees, created and changed
/// without moving the owner's selection. Runs on the UI thread; git and gh run off it.</summary>
public sealed partial class MainWindow
{
    internal sealed class CompanionWorkspaceHost : ICompanionWorkspaceHost
    {
        internal static readonly CompanionWorkspaceHost Shared = new();

        private static readonly TimeSpan AgentPromptTimeout = TimeSpan.FromSeconds(60);
        private static readonly TimeSpan LayoutsLifetime = TimeSpan.FromSeconds(10);
        private const int MaximumDiscovered = 500;

        private (DateTimeOffset At, IReadOnlyList<string> Names)? _layouts;

        public string HostName
        {
            get
            {
                var name = Utf8Text.Bounded(Environment.MachineName.Trim(), 240);
                return name.Length > 0 ? name : GlobalChatText.Get("CompanionThisPC", "This PC");
            }
        }

        public bool CanCloneGitHub => PullRequests.GhExecutable is not null;

        public string DeveloperRoot => GitHubClone.DeveloperRoot(GitHubClone.Home);

        public bool DirectoryExists(string path) => System.IO.Directory.Exists(path);

        /// <summary>Every shared workspace by its phone id, the active window's first.</summary>
        private static Dictionary<Guid, (MainWindow Window, WorkspaceSnapshot Workspace)> Places()
        {
            var places = new Dictionary<Guid, (MainWindow, WorkspaceSnapshot)>();
            var windows = WindowRegistry.Current is { } current ? WindowRegistry.Windows.OrderBy(window => window == current ? 0 : 1) : WindowRegistry.Windows.AsEnumerable();
            foreach (var window in windows)
                foreach (var workspace in window._snapshot.Workspaces)
                    if (GlobalAccess.Shared.Shows(window, workspace)) places.TryAdd(GlobalIds.For(workspace.Id), (window, workspace));
            return places;
        }

        private static IEnumerable<TerminalView> TerminalsOf(MainWindow window, WorkspaceSnapshot workspace) =>
            workspace.Panes.SelectMany(pane => pane.Surfaces).Select(surface => window._terminals.GetValueOrDefault(surface.Id)).OfType<TerminalView>();

        /// <summary>The focused terminal's folder, else the first terminal's.</summary>
        private static string? DirectoryOf(MainWindow window, WorkspaceSnapshot workspace)
        {
            var focused = workspace.SelectedPane?.SelectedSurfaceId is { } id ? window._terminals.GetValueOrDefault(id) : null;
            return focused?.WorkingDirectory ?? TerminalsOf(window, workspace).Select(terminal => terminal.WorkingDirectory).FirstOrDefault(directory => directory is not null);
        }

        /// <summary>The checkout holding <paramref name="directory"/> and whether it is a linked worktree, read from the
        /// folders rather than by running git.</summary>
        internal static (string Path, bool IsWorktree)? RepositoryRoot(string directory)
        {
            try
            {
                for (var current = new DirectoryInfo(directory); current is not null; current = current.Parent)
                {
                    var dotGit = Path.Combine(current.FullName, ".git");
                    if (System.IO.Directory.Exists(dotGit)) return (current.FullName, false);
                    if (File.Exists(dotGit)) return (current.FullName, true);
                }
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or System.Security.SecurityException) { }
            return null;
        }

        public IReadOnlyList<RemoteWorkspace> Workspaces()
        {
            var places = Places();
            var result = new List<RemoteWorkspace>();
            foreach (var shared in GlobalAccess.Shared.Snapshot())
            {
                if (!places.TryGetValue(shared.Id, out var place)) continue;
                var (window, workspace) = place;
                var surfaces = shared.Surfaces.ToDictionary(surface => surface.Id);
                var remote = new List<RemoteSurface>();
                foreach (var pane in workspace.Panes)
                    foreach (var surface in pane.Surfaces)
                        if (surfaces.TryGetValue(GlobalIds.For(surface.Id), out var found))
                            remote.Add(new RemoteSurface(found.Id, GlobalIds.For(pane.Id), found.Title, found.Provider, found.Activity, found.Prompt,
                                workspace.SelectedPaneId == pane.Id && pane.SelectedSurfaceId == surface.Id));
                var directory = DirectoryOf(window, workspace);
                var root = directory is null ? null : RepositoryRoot(directory);
                var focusedId = workspace.SelectedPane?.SelectedSurfaceId;
                var branch = (focusedId is null ? null : window._branches.GetValueOrDefault(focusedId)) ?? (directory is null ? null : GitInfo.Branch(directory));
                var ports = window._ports.Where(entry => entry.WorkspaceId == workspace.Id)
                    .Select(entry => new RemotePort(entry.Port, (int)entry.Pid, entry.Command)).ToList();
                result.Add(new RemoteWorkspace(shared.Id, null, shared.Title, directory, root?.Path, branch is null ? null : Utf8Text.Bounded(branch, 256),
                    root?.IsWorktree ?? false, workspace.Pinned, _notifications.UnreadCount(workspace.Id), PullRequestOf(window, workspace, shared.Id), ports, remote));
            }
            return result;
        }

        /// <summary>The first tab's pull request, as the sidebar shows it, and whether Ship may go to it.</summary>
        private static RemotePullRequest? PullRequestOf(MainWindow window, WorkspaceSnapshot workspace, Guid workspaceId)
        {
            foreach (var terminal in TerminalsOf(window, workspace))
            {
                if (window.SurfacePullRequest(terminal.SurfaceId) is not { } reported) continue;
                RemotePullRequestStatus? status = reported.State switch
                {
                    "open" => RemotePullRequestStatus.Open,
                    "draft" => RemotePullRequestStatus.Draft,
                    "merged" => RemotePullRequestStatus.Merged,
                    "closed" => RemotePullRequestStatus.Closed,
                    _ => null,
                };
                if (status is not { } shown) continue;
                var checks = reported.Checks switch
                {
                    "pass" => RemotePullRequestChecks.Pass,
                    "fail" => RemotePullRequestChecks.Fail,
                    "pending" => RemotePullRequestChecks.Pending,
                    _ => RemotePullRequestChecks.Unknown,
                };
                var surfaceId = GlobalIds.For(terminal.SurfaceId);
                var head = window.ProbedPullRequest(terminal.SurfaceId)?.Info.HeadSha;
                var canShip = GlobalAccess.Shared.Binding(workspaceId, surfaceId) is { IsReady: true };
                return new RemotePullRequest(reported.Number, Utf8Text.Bounded(reported.Label, 64), shown, checks, head, reported.Url, surfaceId, canShip);
            }
            return null;
        }

        private sealed record Listed(RemoteRepository Repository, string Path);

        private static string Display(string path)
        {
            var home = GitHubClone.Home;
            return path.StartsWith(home + System.IO.Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ? "~" + path[home.Length..] : path;
        }

        private static Guid RepositoryId(string path) => GlobalIds.For("repository:" + path.TrimEnd('\\', '/').ToUpperInvariant());

        /// <summary>The open workspaces' checkouts, each once.</summary>
        private static List<string> OpenRoots() => Places().Values
            .Select(place => DirectoryOf(place.Window, place.Workspace) is { } directory ? RepositoryRoot(directory)?.Path : null)
            .OfType<string>().Distinct(StringComparer.OrdinalIgnoreCase).ToList();

        private List<Listed> Listing(bool discovered)
        {
            var listed = new List<Listed>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            void Add(Guid id, string name, string path, RemoteRepositorySource source)
            {
                if (seen.Add(path.TrimEnd('\\', '/')))
                    listed.Add(new Listed(new RemoteRepository(id, Utf8Text.Bounded(name, 256), Display(path), source, GitInfo.Branch(path)), path));
            }
            foreach (var repository in TaskAccess.Shared.Repositories) Add(repository.Id, repository.Name, repository.Checkout, RemoteRepositorySource.Configured);
            foreach (var root in OpenRoots()) Add(RepositoryId(root), System.IO.Path.GetFileName(root), root, RemoteRepositorySource.OpenWorkspace);
            if (discovered)
                foreach (var root in Discover(DeveloperRoot)) Add(RepositoryId(root), System.IO.Path.GetFileName(root), root, RemoteRepositorySource.Discovered);
            return listed;
        }

        /// <summary>Checkouts one or two levels under the developer folder, hidden folders skipped.</summary>
        private static List<string> Discover(string root)
        {
            var found = new List<string>();
            if (!System.IO.Directory.Exists(root)) return found;
            var level = new List<string> { root };
            for (var depth = 0; depth < 2 && level.Count > 0 && found.Count < MaximumDiscovered; depth++)
            {
                var next = new List<string>();
                foreach (var folder in level)
                {
                    List<string> children;
                    try { children = System.IO.Directory.EnumerateDirectories(folder).ToList(); }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException) { continue; }
                    foreach (var child in children)
                    {
                        if (System.IO.Path.GetFileName(child).StartsWith('.')) continue;
                        if (System.IO.Directory.Exists(System.IO.Path.Combine(child, ".git"))) found.Add(child);
                        else next.Add(child);
                        if (found.Count >= MaximumDiscovered) break;
                    }
                }
                level = next;
            }
            return found;
        }

        public IReadOnlyList<RemoteRepository> Repositories(bool discovered) => Listing(discovered).Select(item => item.Repository).ToList();

        public string? RepositoryPath(Guid repositoryId, bool discovered) =>
            Listing(discovered).FirstOrDefault(item => item.Repository.Id == repositoryId)?.Path;

        public string? WorkspaceRepository(Guid workspaceId) =>
            Places().TryGetValue(workspaceId, out var place) && DirectoryOf(place.Window, place.Workspace) is { } directory
                ? RepositoryRoot(directory)?.Path ?? directory : null;

        public IReadOnlyList<string> KnownRoots()
        {
            var roots = TaskAccess.Shared.Repositories.Select(item => item.Checkout).ToList();
            foreach (var (window, workspace) in Places().Values)
                if (DirectoryOf(window, workspace) is { } directory)
                {
                    roots.Add(directory);
                    if (RepositoryRoot(directory) is { } root) roots.Add(root.Path);
                }
            return roots.Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        }

        public IReadOnlyList<string> Layouts()
        {
            var now = DateTimeOffset.UtcNow;
            if (_layouts is { } cached && now - cached.At < LayoutsLifetime) return cached.Names;
            var names = Programa.Layouts.All().Where(layout => layout.Error is null).Select(layout => layout.Name)
                .Concat(Programa.Layouts.Presets.Select(preset => preset.Name)).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
            _layouts = (now, names);
            return names;
        }

        private static LayoutNode? FindLayout(string name) =>
            Programa.Layouts.Presets.FirstOrDefault(preset => string.Equals(preset.Name, name, StringComparison.OrdinalIgnoreCase)).Layout
                ?? Programa.Layouts.Find(name)?.Layout;

        public IReadOnlyList<WorkspaceAttentionItem> Attention()
        {
            var unknown = DateTimeOffset.MinValue;
            var items = new List<WorkspaceAttentionItem>();
            var shared = GlobalAccess.Shared.Snapshot();
            foreach (var workspace in shared)
                foreach (var surface in workspace.Surfaces)
                    if (surface.Prompt is { } prompt)
                        items.Add(new WorkspaceAttentionItem(prompt.Id, WorkspaceAttentionKind.Prompt, workspace.Id, surface.Id, workspace.Title, surface.Title, unknown, Prompt: prompt));
            foreach (var card in GlobalChatAsks.Shared.Cards)
                if (card is { State.IsPending: true, Ask: { } ask })
                    items.Add(new WorkspaceAttentionItem(card.Id, WorkspaceAttentionKind.Ask, ask.WorkspaceId, ask.SurfaceId, ask.WorkspaceTitle, ask.SurfaceTitle, card.Date, Ask: ask));
            foreach (var action in UsageLimits.Actions)
                if (action.UsageLimit is { } limit)
                    items.Add(new WorkspaceAttentionItem(action.Id, WorkspaceAttentionKind.UsageLimit, action.WorkspaceId, action.SurfaceId, action.WorkspaceTitle,
                        action.SurfaceTitle, unknown, UsageLimit: limit));
            foreach (var workspace in shared)
                if (workspace.ReadyPullRequest is { } ready)
                    items.Add(new WorkspaceAttentionItem(GlobalIds.For($"ready-pr:{workspace.Id:N}:{ready.Number}"), WorkspaceAttentionKind.ReadyPR, workspace.Id,
                        ready.SurfaceId, workspace.Title, null, unknown,
                        PullRequest: new RemotePullRequest(ready.Number, ready.Label, RemotePullRequestStatus.Open, RemotePullRequestChecks.Pass, SurfaceId: ready.SurfaceId)));
            // CI failures and attention routes, for the workspaces shown here; one without a surface of its own goes to the focused tab.
            if (CIFailureTrigger.Shared.PendingItems.Count > 0)
            {
                var fallbackSurfaces = new Dictionary<Guid, Guid>();
                foreach (var (id, (_, workspace)) in Places())
                    if ((workspace.SelectedPane?.SelectedSurfaceId ?? workspace.Panes.SelectMany(pane => pane.Surfaces).FirstOrDefault()?.Id) is { } surface)
                        fallbackSurfaces[id] = GlobalIds.For(surface);
                items.AddRange(CIFailureTrigger.Shared.AttentionItems(fallbackSurfaces.Keys.ToHashSet(), fallbackSurfaces));
            }
            return items;
        }

        public async Task<(Guid? WorkspaceId, WorkspaceIssue? Issue)> CreateAsync(string directory, WorkspaceCreateSpec spec, Func<bool> stillAllowed)
        {
            LayoutNode? layout = null;
            if (spec.Layout is { } name && (layout = FindLayout(name)) is null) return (null, WorkspaceIssue.Invalid);
            var provider = spec.Provider ?? GlobalChatProvider.Claude;
            var initialCommand = spec.Mode.LaunchesAgent() ? provider.Raw() : spec.Command is { } command ? CompanionWorkspaceService.ValidCommand(command) : null;
            string? created;
            if (spec.Mode.UsesWorktree())
            {
                (string Root, WorktreeEntry Entry, string Main) made;
                try
                {
                    made = await Task.Run(() =>
                    {
                        var root = Worktrees.RepoRoot(directory);
                        var entry = Worktrees.Create(root, spec.Branch ?? GlobalChatTasks.Branch(spec.Id), spec.BaseBranch, null);
                        return (root, entry, Worktrees.List(root)[0].Path);
                    });
                }
                catch (Worktrees.GitException error)
                {
                    return (null, error.Code switch
                    {
                        "not_a_git_repo" => WorkspaceIssue.Invalid,
                        "branch_checked_out" or "worktree_path_exists" => WorkspaceIssue.DestinationTaken,
                        _ => WorkspaceIssue.Unavailable,
                    });
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or System.ComponentModel.Win32Exception)
                {
                    return (null, WorkspaceIssue.Unavailable);
                }
                var window = Target();
                if (!stillAllowed() || window is null)
                {
                    try { await Task.Run(() => Worktrees.Remove(made.Root, made.Entry, force: false)); }
                    catch (Exception error) when (error is Worktrees.GitException or IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception) { }
                    return (null, window is null ? WorkspaceIssue.Unavailable : WorkspaceIssue.Disabled);
                }
                created = Dispatching(() => window.OpenWorktree(made.Root, made.Entry, focus: false, layout, initialCommand, made.Main));
                return Finish(window, created, spec);
            }
            {
                var window = Target();
                if (window is null) return (null, WorkspaceIssue.Unavailable);
                created = Dispatching(() =>
                {
                    if (layout is not null)
                    {
                        var id = window.ApplyLayout(layout, null, directory, focus: false, title: spec.Title);
                        if (initialCommand is not null) window.QueueInitialCommand(id, initialCommand);
                        return id;
                    }
                    var workspaceId = Id("workspace");
                    var surfaceId = Id("surface");
                    window.CreateKeepingSelection(new { command = "create_workspace", workspace_id = workspaceId, pane_id = Id("pane"), surface_id = surfaceId,
                        session_id = Id("session"), placement = WorkspacePlacement }, workspaceId, surfaceId, directory, initialCommand);
                    return workspaceId;
                });
                return Finish(window, created, spec);
            }
        }

        private static MainWindow? Target() => WindowRegistry.Current ?? WindowRegistry.Windows.FirstOrDefault();

        /// <summary>Runs a core change, null when the core refused it.</summary>
        private static string? Dispatching(Func<string> change)
        {
            try { return change(); }
            catch (Exception error) when (error is CoreCommandException or ControlException or Programa.Layouts.LayoutException) { return null; }
        }

        private static (Guid?, WorkspaceIssue?) Finish(MainWindow window, string? created, WorkspaceCreateSpec spec)
        {
            if (created is null) return (null, WorkspaceIssue.Unavailable);
            if (spec.Title is { } title && CompanionWorkspaceService.ValidTitle(title) is { } shown)
                Dispatching(() => { window.ApplyOrThrow(new { command = "rename_workspace", workspace_id = created, title = shown }); return created; });
            var workspaceId = GlobalIds.For(created);
            if (spec.Mode.LaunchesAgent() && spec.Prompt is { } prompt
                && window._snapshot.Workspaces.FirstOrDefault(item => item.Id == created)?.SelectedPane?.SelectedSurfaceId is { } surface)
                _ = DeliverPromptAsync(workspaceId, GlobalIds.For(surface), spec.Provider ?? GlobalChatProvider.Claude, prompt);
            return (workspaceId, null);
        }

        /// <summary>Pastes the phone's prompt into the new agent once its hooks report it idle at its prompt, as a started
        /// task's is; the prompt never passes through a shell. Gives up after a minute, leaving the agent open.</summary>
        private static async Task DeliverPromptAsync(Guid workspaceId, Guid surfaceId, GlobalChatProvider provider, string prompt)
        {
            for (var waited = TimeSpan.Zero; waited <= AgentPromptTimeout; waited += TimeSpan.FromSeconds(1))
            {
                if (!Companion.ControlWorkspaces) return;
                if (GlobalAccess.Shared.SendTaskPrompt(workspaceId, surfaceId, provider, prompt)) return;
                await Task.Delay(TimeSpan.FromSeconds(1));
            }
        }

        public WorkspaceIssue? Rename(Guid workspaceId, string title)
        {
            if (!Places().TryGetValue(workspaceId, out var place)) return WorkspaceIssue.NotFound;
            return Dispatching(() => { place.Window.ApplyOrThrow(new { command = "rename_workspace", workspace_id = place.Workspace.Id, title }); return title; }) is null
                ? WorkspaceIssue.Unavailable : null;
        }

        private static bool Working(TerminalView terminal) => terminal.RouteState == "working" || terminal.AgentState.State == "working";

        public WorkspaceIssue? Close(Guid workspaceId)
        {
            if (!Places().TryGetValue(workspaceId, out var place)) return WorkspaceIssue.NotFound;
            var (window, workspace) = place;
            if (workspace.Pinned) return WorkspaceIssue.Pinned;
            if (window._snapshot.Workspaces.Count <= 1) return WorkspaceIssue.LastWorkspace;
            // A working agent is never stopped from the phone; the owner closes it here.
            if (TerminalsOf(window, workspace).Any(Working)) return WorkspaceIssue.Busy;
            return Dispatching(() => { window.ApplyOrThrow(new { command = "close_workspace", workspace_id = workspace.Id }); return workspace.Id; }) is null
                ? WorkspaceIssue.Unavailable : null;
        }

        public (Guid? SurfaceId, WorkspaceIssue? Issue) CreatePane(WorkspacePaneCreateSpec spec)
        {
            if (!Places().TryGetValue(spec.WorkspaceId, out var place)) return (null, WorkspaceIssue.NotFound);
            var (window, workspace) = place;
            if (workspace.SelectedPane is not { } pane) return (null, WorkspaceIssue.NotFound);
            var initialCommand = spec.Provider is { } provider ? provider.Raw() : spec.Command is { } command ? CompanionWorkspaceService.ValidCommand(command) : null;
            var directory = window._terminals.GetValueOrDefault(pane.SelectedSurfaceId)?.WorkingDirectory;
            var surfaceId = Id("surface");
            var made = Dispatching(() =>
            {
                if (spec.Direction == PaneSplitDirection.Tab)
                    window.CreateKeepingSelection(new { command = "create_surface", workspace_id = workspace.Id, pane_id = pane.Id, surface_id = surfaceId, session_id = Id("session") },
                        workspace.Id, surfaceId, directory, initialCommand);
                else
                {
                    var (orientation, insertFirst) = SplitPlacement(spec.Direction == PaneSplitDirection.Right ? "right" : "down");
                    window.CreateKeepingSelection(new
                    {
                        command = "split_pane", workspace_id = workspace.Id, pane_id = pane.Id, split_id = Id("split"), new_pane_id = Id("pane"),
                        new_surface_id = surfaceId, session_id = Id("session"), direction = orientation, ratio = 0.5, insert_first = insertFirst,
                    }, workspace.Id, surfaceId, directory, initialCommand);
                }
                return surfaceId;
            });
            if (made is null) return (null, WorkspaceIssue.Unavailable);
            var remote = GlobalIds.For(surfaceId);
            if (spec.Provider is { } agent && spec.Prompt is { } prompt) _ = DeliverPromptAsync(spec.WorkspaceId, remote, agent, prompt);
            return (remote, null);
        }

        public WorkspaceIssue? ClosePane(Guid workspaceId, Guid surfaceId)
        {
            if (GlobalAccess.Shared.Find(workspaceId, surfaceId) is not (var window, var workspace, var terminal)) return WorkspaceIssue.NotFound;
            var pane = workspace.Panes.First(item => item.Surfaces.Any(surface => surface.Id == terminal.SurfaceId));
            if (pane.Surfaces.First(surface => surface.Id == terminal.SurfaceId).IsPinned) return WorkspaceIssue.Pinned;
            // The last tab would take its workspace with it; Close says so for a workspace.
            if (workspace.Panes.Sum(item => item.Surfaces.Count) <= 1) return WorkspaceIssue.Invalid;
            if (Working(terminal)) return WorkspaceIssue.Busy;
            return Dispatching(() =>
            {
                window.ApplyOrThrow(new { command = "close_surface", workspace_id = workspace.Id, pane_id = pane.Id, surface_id = terminal.SurfaceId });
                return terminal.SurfaceId;
            }) is null ? WorkspaceIssue.Unavailable : null;
        }

        public WorkspaceResponse Terminal(Guid workspaceId, Guid surfaceId, Guid? promptId)
        {
            if (GlobalAccess.Shared.Find(workspaceId, surfaceId) is not (_, _, var terminal)) return new WorkspaceResponse.Failure(WorkspaceIssue.NotFound);
            if (terminal.EffectiveStatus?.Kind == "auth") return new WorkspaceResponse.Failure(WorkspaceIssue.AuthPrompt);
            if (GlobalAccess.Shared.Terminal(workspaceId, surfaceId) is not { } shown) return new WorkspaceResponse.Failure(WorkspaceIssue.Unavailable);
            var whole = promptId is { } id && GlobalAccess.Shared.PromptFor(workspaceId, surfaceId) is { } prompt && prompt.Id == id
                && CompanionWorkspaceService.ReportsWholeCommand(prompt);
            return new WorkspaceResponse.Terminal(shown, CutOff: !whole);
        }

        public WorkspaceIssue? Input(Guid workspaceId, Guid surfaceId, LiveTerminalInput input, Guid id, Guid? promptId)
        {
            if (GlobalAccess.Shared.Find(workspaceId, surfaceId) is not (_, _, var terminal)) return WorkspaceIssue.NotFound;
            if (terminal.EffectiveStatus?.Kind == "auth") return WorkspaceIssue.AuthPrompt;
            if (promptId is { } expected && GlobalAccess.Shared.PromptFor(workspaceId, surfaceId)?.Id != expected) return WorkspaceIssue.Stale;
            return GlobalAccess.Shared.DeliverInput(workspaceId, surfaceId, input, id) ? null : WorkspaceIssue.Stale;
        }

        public WorkspaceIssue? Chat(GlobalChatRequest request) =>
            GlobalChat.Handle(request) is GlobalChatResponse.Failure failure ? CompanionWorkspaceService.Issue(failure.Issue) : null;

        public WorkspaceIssue? ShipPR(Guid workspaceId, string headSha)
        {
            if (GlobalChat.Handle(new GlobalChatRequest.Snapshot()) is not GlobalChatResponse.Snapshot { Value: var snapshot }) return WorkspaceIssue.Unavailable;
            var card = snapshot.Cards.FirstOrDefault(item => item is { State.IsPending: true, Ship: { } ship }
                && ship.WorkspaceId == workspaceId && string.Equals(ship.HeadSha, headSha, StringComparison.OrdinalIgnoreCase));
            return card is null ? WorkspaceIssue.Stale : Chat(new GlobalChatRequest.Deliver(card.Id));
        }

        public WorkspaceIssue? ResumeUsageLimit(Guid actionId) => UsageLimits.Resume(actionId) == true ? null : WorkspaceIssue.Stale;

        public async Task<WorkspaceResponse> DiffAsync(GlobalChatRequest request, Func<bool> view, Func<bool> control) =>
            CompanionWorkspaceService.Answer(await HandleDiffAsync(request, view, control));

        public WorkspaceIssue? StopPort(Guid workspaceId, int pid)
        {
            if (!Places().TryGetValue(workspaceId, out var place)) return WorkspaceIssue.NotFound;
            var (window, workspace) = place;
            // Only a listener this workspace's terminals started, checked against a fresh scan so a reused pid is refused.
            window.ScanPorts();
            if (!window._ports.Any(entry => entry.Pid == (uint)pid && entry.WorkspaceId == workspace.Id)) return WorkspaceIssue.NotFound;
            window.StopPort((uint)pid);
            return null;
        }

        public Task<GitHubClone.Inspection> InspectGitHubAsync(string slug, IReadOnlyList<string> knownRoots, CancellationToken cancellation) =>
            GitHubClone.InspectGitHubRepoAsync(slug, knownRoots, cancellation);

        public Task<GitHubClone.Cloned> CloneAsync(string slug, string destination, CancellationToken cancellation) =>
            GitHubClone.CloneAsync(slug, destination, cancellation);

        public void Grant(string checkout) => TaskAccess.Shared.Grant(checkout, byUltra: false);
    }
}
