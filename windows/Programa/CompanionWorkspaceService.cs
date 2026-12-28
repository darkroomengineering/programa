using System.Text.Json.Serialization;

namespace Programa;

/// <summary>Which folders the phone may open new workspaces in: the Task Access repositories and the open workspaces'
/// folders, or those plus the developer folder. Saved by name in the companion's configuration.json.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<WorkspaceScope>))]
internal enum WorkspaceScope { AllowedFolders, DeveloperAndOpenWorkspaces }

/// <summary>What the owner lets the paired phone do right now: View Workspaces (read only), Control Workspaces (every
/// change; needs View), and the Global chat (on its own).</summary>
internal sealed record CompanionGrant(bool ViewWorkspaces, bool ControlWorkspaces, bool GlobalChat, WorkspaceScope Scope)
{
    internal static readonly CompanionGrant None = new(false, false, false, WorkspaceScope.AllowedFolders);
}

/// <summary>This PC's windows as the workspace service sees them. Everything runs on the UI thread; the async members
/// run git or gh off it. Ids are the Global chat's (<see cref="GlobalIds"/>), and private (sign-in) workspaces and
/// worktree folder rows are never shown or reached.</summary>
internal interface ICompanionWorkspaceHost
{
    string HostName { get; }
    bool CanCloneGitHub { get; }
    string DeveloperRoot { get; }
    IReadOnlyList<RemoteWorkspace> Workspaces();
    /// <summary>Configured repositories, then the open workspaces' ones, then (with <paramref name="discovered"/>) those
    /// under the developer folder.</summary>
    IReadOnlyList<RemoteRepository> Repositories(bool discovered);
    IReadOnlyList<string> Layouts();
    /// <summary>Waiting prompts, open asks, usage limits, ready pull requests, and CI failures and attention routes. A date of <see cref="DateTimeOffset.MinValue"/>
    /// means the host does not know when it appeared.</summary>
    IReadOnlyList<WorkspaceAttentionItem> Attention();
    /// <summary>The Task Access checkouts and the open workspaces' folders and repositories.</summary>
    IReadOnlyList<string> KnownRoots();
    string? RepositoryPath(Guid repositoryId, bool discovered);
    string? WorkspaceRepository(Guid workspaceId);
    bool DirectoryExists(string path);
    Task<(Guid? WorkspaceId, WorkspaceIssue? Issue)> CreateAsync(string directory, WorkspaceCreateSpec spec, Func<bool> stillAllowed);
    WorkspaceIssue? Rename(Guid workspaceId, string title);
    WorkspaceIssue? Close(Guid workspaceId);
    (Guid? SurfaceId, WorkspaceIssue? Issue) CreatePane(WorkspacePaneCreateSpec spec);
    WorkspaceIssue? ClosePane(Guid workspaceId, Guid surfaceId);
    WorkspaceResponse Terminal(Guid workspaceId, Guid surfaceId, Guid? promptId);
    WorkspaceIssue? Input(Guid workspaceId, Guid surfaceId, LiveTerminalInput input, Guid id, Guid? promptId);
    /// <summary>Answer, Pick, Choose and Dismiss through the Global chat's own cards and prompts.</summary>
    WorkspaceIssue? Chat(GlobalChatRequest request);
    WorkspaceIssue? ShipPR(Guid workspaceId, string headSha);
    WorkspaceIssue? ResumeUsageLimit(Guid actionId);
    Task<WorkspaceResponse> DiffAsync(GlobalChatRequest request, Func<bool> view, Func<bool> control);
    WorkspaceIssue? StopPort(Guid workspaceId, int pid);
    Task<GitHubClone.Inspection> InspectGitHubAsync(string slug, IReadOnlyList<string> knownRoots, CancellationToken cancellation);
    Task<GitHubClone.Cloned> CloneAsync(string slug, string destination, CancellationToken cancellation);
    /// <summary>Adds a fresh clone to Task Access, so it is listed and reachable like any configured repository.</summary>
    void Grant(string checkout);
}

/// <summary>The phone's workspace requests, as macOS's MobileChatWorkspaceService: every request is checked against the
/// owner's grant before it runs and again after anything it awaits, creations are done once per id however often the
/// phone retries, and nothing here moves the owner's focus. CI failure and route attention items (<see cref="CIFailureTrigger"/>)
/// answer their one-tap option and their Dismiss here, before the Global chat's cards.</summary>
internal sealed class CompanionWorkspaceService(ICompanionWorkspaceHost host, Func<DateTimeOffset>? clock = null, CIFailureTrigger? ciTrigger = null)
{
    internal const int MaximumTitleBytes = 256, MaximumCommandBytes = 1024, MaximumPromptBytes = 16 * 1024, MaximumQueryBytes = 256;
    private const int RememberedIds = 64, MaximumSearchResults = 50;

    private readonly Func<DateTimeOffset> _clock = clock ?? (() => DateTimeOffset.UtcNow);
    private CIFailureTrigger Ci => ciTrigger ?? CIFailureTrigger.Shared;
    /// <summary>Request id to what it made, so a retry answers the first result instead of making another.</summary>
    private readonly Dictionary<Guid, Guid> _done = [];
    private readonly Queue<Guid> _doneOrder = new();
    private readonly HashSet<Guid> _running = [];
    private readonly HashSet<Guid> _dismissed = [];
    private readonly Queue<Guid> _dismissedOrder = new();
    /// <summary>When each attention item was first seen, so a snapshot is the same bytes until something changes.</summary>
    private readonly Dictionary<Guid, DateTimeOffset> _firstSeen = [];

    /// <summary>The requests View Workspaces alone may make.</summary>
    internal static bool IsReadOnly(WorkspaceRequest request) =>
        request is WorkspaceRequest.Snapshot or WorkspaceRequest.Terminal or WorkspaceRequest.Diff or WorkspaceRequest.SearchRepositories;

    /// <summary>Disabled without View Workspaces, ReadOnly for a change without Control Workspaces, null when allowed.</summary>
    internal static WorkspaceIssue? Gate(WorkspaceRequest request, CompanionGrant grant) =>
        !grant.ViewWorkspaces ? WorkspaceIssue.Disabled
            : IsReadOnly(request) || grant.ControlWorkspaces ? null
            : WorkspaceIssue.ReadOnly;

    internal static WorkspaceCapabilities Capabilities(CompanionGrant grant, bool canCloneGitHub)
    {
        var view = grant.ViewWorkspaces;
        var control = view && grant.ControlWorkspaces;
        return new WorkspaceCapabilities(view, control, control, control && canCloneGitHub, grant.GlobalChat, view, control, control, control,
            SupportsPush: true, SupportsLiveTerminal: true);
    }

    internal RemoteWorkspaceSnapshot Snapshot(CompanionGrant grant) => new(
        host.HostName, RemoteHostPlatform.Windows, Capabilities(grant, host.CanCloneGitHub), host.Workspaces(), host.Repositories(discovered: false),
        host.Layouts(), Attention());

    internal async Task<WorkspaceResponse> HandleAsync(WorkspaceRequest request, Func<CompanionGrant> grant, CancellationToken cancellation)
    {
        if (Gate(request, grant()) is { } refused) return new WorkspaceResponse.Failure(refused);
        bool Allowed() => !cancellation.IsCancellationRequested && Gate(request, grant()) is null;
        WorkspaceResponse Checked(WorkspaceResponse response) =>
            Allowed() ? response : new WorkspaceResponse.Failure(Gate(request, grant()) ?? WorkspaceIssue.Unavailable);
        switch (request)
        {
            case WorkspaceRequest.Snapshot:
                return new WorkspaceResponse.Snapshot(Snapshot(grant()));
            case WorkspaceRequest.SearchRepositories search:
                return Utf8Text.Bytes(search.Query) > MaximumQueryBytes ? Fail(WorkspaceIssue.Invalid)
                    : new WorkspaceResponse.Repositories(Search(host.Repositories(discovered: grant().Scope == WorkspaceScope.DeveloperAndOpenWorkspaces), search.Query));
            case WorkspaceRequest.Terminal terminal:
                return host.Terminal(terminal.WorkspaceId, terminal.SurfaceId, terminal.PromptId);
            case WorkspaceRequest.Diff diff:
                return Checked(await host.DiffAsync(new GlobalChatRequest.Diff(diff.WorkspaceId, diff.SurfaceId), Allowed, () => Allowed() && grant().ControlWorkspaces));
            case WorkspaceRequest.Create create:
                return await OnceAsync(create.Spec.Id, () => CreateAsync(create.Spec, grant, Allowed), grant);
            case WorkspaceRequest.CloneAndCreate clone:
                return await OnceAsync(clone.Spec.Id, () => CloneAsync(clone.Spec, Allowed, cancellation), grant);
            case WorkspaceRequest.InspectGitHubRepo inspect:
                if (!GitHubClone.IsValidSlug(inspect.Slug)) return Fail(WorkspaceIssue.Invalid);
                if (!host.CanCloneGitHub) return Fail(WorkspaceIssue.GhUnavailable);
                var inspection = await host.InspectGitHubAsync(inspect.Slug, host.KnownRoots(), cancellation);
                return Checked(inspection.Preview is { } preview ? new WorkspaceResponse.GitHubPreview(preview) : Fail(inspection.Issue ?? WorkspaceIssue.Unavailable));
            case WorkspaceRequest.Rename rename:
                return ValidTitle(rename.Title) is not { } title ? Fail(WorkspaceIssue.Invalid) : Result(host.Rename(rename.WorkspaceId, title), grant);
            case WorkspaceRequest.Close close:
                return Result(host.Close(close.WorkspaceId), grant);
            case WorkspaceRequest.CreatePane pane:
                return await OnceAsync(pane.Spec.Id, () => Task.FromResult(CreatePane(pane.Spec)), grant, created: false);
            case WorkspaceRequest.ClosePane pane:
                return Result(host.ClosePane(pane.WorkspaceId, pane.SurfaceId), grant);
            case WorkspaceRequest.Input input:
                if (!input.Typed.IsAcceptable) return Fail(WorkspaceIssue.Invalid);
                return host.Input(input.WorkspaceId, input.SurfaceId, input.Typed, input.Id, input.PromptId) is { } failed
                    ? Fail(failed) : new WorkspaceResponse.InputDelivered();
            case WorkspaceRequest.AnswerPrompt answer:
                return Result(host.Chat(new GlobalChatRequest.Answer(answer.PromptId, answer.Allow)), grant);
            case WorkspaceRequest.PickPrompt pick:
                return pick.Number is < 1 or > 9 ? Fail(WorkspaceIssue.Invalid) : Result(host.Chat(new GlobalChatRequest.Pick(pick.PromptId, pick.Number)), grant);
            case WorkspaceRequest.ChooseAsk choose:
                if (choose.Option is < 0 or >= GlobalChatAsk.MaximumOptions) return Fail(WorkspaceIssue.Invalid);
                if (Ci.HasPendingItem(choose.CardId)) return Result(Issue(Ci.HandleAskOption(choose.CardId, choose.Option)), grant);
                return Result(host.Chat(new GlobalChatRequest.Choose(choose.CardId, choose.Option)), grant);
            case WorkspaceRequest.ShipPR ship:
                return !IsCommit(ship.HeadSha) ? Fail(WorkspaceIssue.Invalid) : Result(host.ShipPR(ship.WorkspaceId, ship.HeadSha), grant);
            case WorkspaceRequest.ScheduleUsageLimitResume resume:
                return Result(host.ResumeUsageLimit(resume.ActionId), grant);
            case WorkspaceRequest.DismissAttention dismiss:
                Remember(_dismissed, _dismissedOrder, dismiss.Id);
                Ci.Dismiss(dismiss.Id);
                // Asks, ship offers and usage limits settle like the chat's Dismiss; a prompt only leaves the list.
                host.Chat(new GlobalChatRequest.Dismiss(dismiss.Id));
                return new WorkspaceResponse.Snapshot(Snapshot(grant()));
            case WorkspaceRequest.ReviewComment comment:
                return Checked(await host.DiffAsync(new GlobalChatRequest.ReviewComment(comment.WorkspaceId, comment.SurfaceId, comment.FilePath,
                    comment.StartLine, comment.EndLine, comment.Text, comment.Worktree), Allowed, Allowed));
            case WorkspaceRequest.ReviewRemoveComment remove:
                return Checked(await host.DiffAsync(new GlobalChatRequest.ReviewRemoveComment(remove.WorkspaceId, remove.SurfaceId, remove.CommentId, remove.Worktree), Allowed, Allowed));
            case WorkspaceRequest.ReviewSend send:
                return Checked(await host.DiffAsync(new GlobalChatRequest.ReviewSend(send.WorkspaceId, send.SurfaceId, send.Worktree), Allowed, Allowed));
            case WorkspaceRequest.AskToFix fix:
                return Checked(await host.DiffAsync(new GlobalChatRequest.AskToFix(fix.WorkspaceId, fix.SurfaceId, fix.FilePath, fix.Worktree), Allowed, Allowed));
            case WorkspaceRequest.RevertFile revert:
                return Checked(await host.DiffAsync(new GlobalChatRequest.RevertFile(revert.WorkspaceId, revert.SurfaceId, revert.FilePath, revert.Revision, revert.Worktree), Allowed, Allowed));
            case WorkspaceRequest.StopPort stop:
                return stop.Pid <= 4 || stop.Pid == Environment.ProcessId ? Fail(WorkspaceIssue.Invalid) : Result(host.StopPort(stop.WorkspaceId, stop.Pid), grant);
            default:
                return Fail(WorkspaceIssue.Invalid);
        }
    }

    private static WorkspaceResponse.Failure Fail(WorkspaceIssue issue) => new(issue);

    /// <summary>A Global chat failure as the workspace answer says it.</summary>
    internal static WorkspaceIssue Issue(GlobalChatIssue issue) => issue switch
    {
        GlobalChatIssue.Disabled => WorkspaceIssue.Disabled,
        GlobalChatIssue.Invalid => WorkspaceIssue.Invalid,
        GlobalChatIssue.Busy => WorkspaceIssue.Busy,
        GlobalChatIssue.Stale => WorkspaceIssue.Stale,
        GlobalChatIssue.Storage => WorkspaceIssue.Storage,
        _ => WorkspaceIssue.Unavailable,
    };

    /// <summary>A CI trigger delivery's answer: none when it was typed, else why the phone's tap did nothing.</summary>
    internal static WorkspaceIssue? Issue(CIFailureDeliveryOutcome outcome) => outcome.Refusal switch
    {
        null => null,
        CIFailureDeliveryRefusal.AuthPromptShowing => WorkspaceIssue.AuthPrompt,
        CIFailureDeliveryRefusal.AgentBusy or CIFailureDeliveryRefusal.DraftInProgress or CIFailureDeliveryRefusal.PromptHoldShowing => WorkspaceIssue.Busy,
        CIFailureDeliveryRefusal.InvalidPrompt => WorkspaceIssue.Invalid,
        _ => WorkspaceIssue.Stale,
    };

    /// <summary>A diff answer as a workspace answer.</summary>
    internal static WorkspaceResponse Answer(GlobalChatResponse response) => response switch
    {
        GlobalChatResponse.Diff diff => new WorkspaceResponse.Diff(diff.Value),
        GlobalChatResponse.Failure failure => Fail(Issue(failure.Issue)),
        _ => Fail(WorkspaceIssue.Unavailable),
    };

    /// <summary>A change's answer: the failure, or the fresh snapshot.</summary>
    private WorkspaceResponse Result(WorkspaceIssue? issue, Func<CompanionGrant> grant) =>
        issue is { } failed ? Fail(failed) : new WorkspaceResponse.Snapshot(Snapshot(grant()));

    /// <summary>Runs a creation once per <paramref name="id"/>: a retry while it runs is Busy, one after it answers what
    /// it made. A failed attempt is not remembered, so the phone may try again.</summary>
    private async Task<WorkspaceResponse> OnceAsync(Guid id, Func<Task<(Guid? Made, WorkspaceIssue? Issue, Guid? WorkspaceId)>> run,
        Func<CompanionGrant> grant, bool created = true)
    {
        if (_done.TryGetValue(id, out var previous))
            return created ? new WorkspaceResponse.Created(previous, Snapshot(grant())) : new WorkspaceResponse.Snapshot(Snapshot(grant()));
        if (!_running.Add(id)) return Fail(WorkspaceIssue.Busy);
        try
        {
            var (made, issue, workspace) = await run();
            if (made is not { } result) return Fail(issue ?? WorkspaceIssue.Unavailable);
            _done[id] = workspace ?? result;
            _doneOrder.Enqueue(id);
            while (_doneOrder.Count > RememberedIds) _done.Remove(_doneOrder.Dequeue());
            var shown = grant();
            if (!shown.ViewWorkspaces) return Fail(WorkspaceIssue.Disabled);
            return created ? new WorkspaceResponse.Created(workspace ?? result, Snapshot(shown)) : new WorkspaceResponse.Snapshot(Snapshot(shown));
        }
        finally { _running.Remove(id); }
    }

    private async Task<(Guid?, WorkspaceIssue?, Guid?)> CreateAsync(WorkspaceCreateSpec spec, Func<CompanionGrant> grant, Func<bool> allowed)
    {
        if (Invalid(spec.Title, spec.Branch, spec.BaseBranch, spec.Layout, spec.Command, spec.Prompt, spec.Mode, spec.Provider) is { } invalid)
            return (null, invalid, null);
        var scope = grant().Scope;
        var directory = spec.Target switch
        {
            WorkspaceCreateTarget.Repository repository => host.RepositoryPath(repository.Id, scope == WorkspaceScope.DeveloperAndOpenWorkspaces),
            WorkspaceCreateTarget.WorkspaceRepo workspace => host.WorkspaceRepository(workspace.WorkspaceId),
            WorkspaceCreateTarget.AtPath path => AllowedDirectory(path.Value, AllowedRoots(scope)),
            _ => null,
        };
        if (directory is null) return (null, spec.Target is WorkspaceCreateTarget.AtPath ? WorkspaceIssue.Invalid : WorkspaceIssue.NotFound, null);
        if (!host.DirectoryExists(directory)) return (null, WorkspaceIssue.NotFound, null);
        var (workspaceId, issue) = await host.CreateAsync(directory, spec, allowed);
        return (workspaceId, issue, workspaceId);
    }

    private async Task<(Guid?, WorkspaceIssue?, Guid?)> CloneAsync(WorkspaceCloneSpec spec, Func<bool> allowed, CancellationToken cancellation)
    {
        if (!GitHubClone.IsValidSlug(spec.Slug)) return (null, WorkspaceIssue.Invalid, null);
        if (Invalid(spec.Title, null, null, spec.Layout, spec.Command, spec.Prompt, spec.Mode, spec.Provider) is { } invalid) return (null, invalid, null);
        if (!host.CanCloneGitHub) return (null, WorkspaceIssue.GhUnavailable, null);
        var cloned = await host.CloneAsync(spec.Slug, spec.Destination, cancellation);
        if (cloned.Path is not { } path) return (null, cloned.Issue ?? WorkspaceIssue.CloneFailed, null);
        if (!allowed()) return (null, WorkspaceIssue.Unavailable, null);
        host.Grant(path);
        var create = new WorkspaceCreateSpec(spec.Id, spec.Mode, new WorkspaceCreateTarget.AtPath(path), spec.Title, null, null, spec.Layout, spec.Command,
            spec.Provider, spec.Prompt);
        var (workspaceId, issue) = await host.CreateAsync(path, create, allowed);
        return (workspaceId, issue, workspaceId);
    }

    private (Guid?, WorkspaceIssue?, Guid?) CreatePane(WorkspacePaneCreateSpec spec)
    {
        if (spec.Command is not null && ValidCommand(spec.Command) is null) return (null, WorkspaceIssue.Invalid, null);
        if (spec.Prompt is not null && (spec.Provider is null || !ValidPrompt(spec.Prompt))) return (null, WorkspaceIssue.Invalid, null);
        var (surface, issue) = host.CreatePane(spec);
        return (surface, issue, spec.WorkspaceId);
    }

    /// <summary>Why a creation's own fields are refused, or null. An agent mode needs no command; a prompt needs an agent.</summary>
    internal static WorkspaceIssue? Invalid(string? title, string? branch, string? baseBranch, string? layout, string? command, string? prompt,
        WorkspaceCreateMode mode, GlobalChatProvider? provider)
    {
        if (title is not null && ValidTitle(title) is null) return WorkspaceIssue.Invalid;
        if (branch is not null && !ValidBranch(branch)) return WorkspaceIssue.Invalid;
        if (baseBranch is not null && !ValidBranch(baseBranch)) return WorkspaceIssue.Invalid;
        if (layout is not null && ValidTitle(layout) is null) return WorkspaceIssue.Invalid;
        if (command is not null && ValidCommand(command) is null) return WorkspaceIssue.Invalid;
        if (prompt is not null && (!mode.LaunchesAgent() || !ValidPrompt(prompt))) return WorkspaceIssue.Invalid;
        if (!mode.LaunchesAgent() && provider is not null && prompt is not null) return WorkspaceIssue.Invalid;
        return null;
    }

    /// <summary>A title trimmed, 1 to 256 bytes, with no control characters; null when it is not one.</summary>
    internal static string? ValidTitle(string title)
    {
        var trimmed = title.Trim();
        return trimmed.Length == 0 || Utf8Text.Bytes(trimmed) > MaximumTitleBytes || trimmed.Any(char.IsControl) || GlobalChatTasks.HidesAny(trimmed)
            ? null : trimmed;
    }

    /// <summary>One line typed into a new shell: up to 1 KiB, no control characters, no hidden ones.</summary>
    internal static string? ValidCommand(string command)
    {
        var trimmed = command.Trim();
        return trimmed.Length == 0 || Utf8Text.Bytes(trimmed) > MaximumCommandBytes || trimmed.Any(char.IsControl) || GlobalChatTasks.HidesAny(trimmed)
            ? null : trimmed;
    }

    internal static bool ValidPrompt(string prompt) =>
        prompt.Trim().Length > 0 && Utf8Text.Bytes(prompt) <= MaximumPromptBytes && !prompt.Any(c => char.IsControl(c) && c is not ('\n' or '\t'))
        && !GlobalChatTasks.HidesAny(prompt);

    /// <summary>A branch name git would take and no shell or option parser could misread.</summary>
    internal static bool ValidBranch(string branch) =>
        branch.Length is > 0 and <= 200 && !branch.StartsWith('-') && !branch.StartsWith('/') && !branch.EndsWith('/') && !branch.EndsWith(".lock", StringComparison.Ordinal)
        && !branch.Contains("..", StringComparison.Ordinal) && !branch.Contains("//", StringComparison.Ordinal) && !branch.Contains("@{", StringComparison.Ordinal)
        && branch.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_' or '.' or '/');

    private static bool IsCommit(string sha) => sha.Length == 40 && sha.All(char.IsAsciiHexDigit);

    /// <summary>Folders no workspace may open in, whatever the scope.</summary>
    private static readonly HashSet<string> Sensitive = new(StringComparer.OrdinalIgnoreCase) { ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".claude", ".codex", ".config", ".docker" };

    private IReadOnlyList<string> AllowedRoots(WorkspaceScope scope) =>
        scope == WorkspaceScope.DeveloperAndOpenWorkspaces ? [.. host.KnownRoots(), host.DeveloperRoot] : host.KnownRoots();

    /// <summary>The full path of <paramref name="path"/> when it is one of <paramref name="roots"/> or inside one without
    /// passing through a hidden folder; null otherwise, and always for a sensitive folder such as .ssh.</summary>
    internal static string? AllowedDirectory(string path, IReadOnlyList<string> roots)
    {
        if (!Path.IsPathFullyQualified(path) || GlobalChatTasks.HidesAny(path)) return null;
        string full;
        try { full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(path)); }
        catch (Exception error) when (error is ArgumentException or NotSupportedException or PathTooLongException) { return null; }
        if (full.Split(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar).Any(Sensitive.Contains)) return null;
        foreach (var root in roots)
        {
            string top;
            try { top = Path.TrimEndingDirectorySeparator(Path.GetFullPath(root)); }
            catch (Exception error) when (error is ArgumentException or NotSupportedException or PathTooLongException) { continue; }
            if (string.Equals(full, top, StringComparison.OrdinalIgnoreCase)) return full;
            if (!full.StartsWith(top + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) continue;
            var inside = full[(top.Length + 1)..].Split(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (inside.All(part => part.Length > 0 && !part.StartsWith('.'))) return full;
        }
        return null;
    }

    /// <summary>Repositories whose name or path holds every word of <paramref name="query"/>, configured first.</summary>
    internal static IReadOnlyList<RemoteRepository> Search(IReadOnlyList<RemoteRepository> repositories, string query)
    {
        var words = query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        return repositories.Where(repository => words.All(word => repository.Name.Contains(word, StringComparison.OrdinalIgnoreCase)
                || repository.DisplayPath.Contains(word, StringComparison.OrdinalIgnoreCase)))
            .Take(MaximumSearchResults).ToList();
    }

    /// <summary>Starts the text of an approval that shows its command (programa-cli's approval.rs).</summary>
    internal const string RunPrefix = "Permission to run: ";

    /// <summary>Whether Allow may answer <paramref name="prompt"/> from the phone: an approval whose hook reported the
    /// whole command (GlobalChatPrompt.reportsWholeCommand).</summary>
    internal static bool ReportsWholeCommand(GlobalChatPrompt prompt)
    {
        if (prompt.Kind != GlobalChatPromptKind.Permission || !prompt.Text.StartsWith(RunPrefix, StringComparison.Ordinal)) return false;
        var command = prompt.Text[RunPrefix.Length..];
        return command.Trim().Length > 0 && !command.Contains('…') && !command.Contains("⟨U+", StringComparison.Ordinal);
    }

    private IReadOnlyList<WorkspaceAttentionItem> Attention()
    {
        var now = _clock();
        var items = host.Attention().Where(item => !_dismissed.Contains(item.Id)).ToList();
        var live = items.Select(item => item.Id).ToHashSet();
        foreach (var gone in _firstSeen.Keys.Where(id => !live.Contains(id)).ToList()) _firstSeen.Remove(gone);
        return items.Select(item =>
        {
            if (item.Date != DateTimeOffset.MinValue) return item;
            if (!_firstSeen.TryGetValue(item.Id, out var seen)) _firstSeen[item.Id] = seen = now;
            return item with { Date = seen };
        }).ToList();
    }

    private static void Remember(HashSet<Guid> set, Queue<Guid> order, Guid id)
    {
        if (!set.Add(id)) return;
        order.Enqueue(id);
        while (order.Count > RememberedIds) set.Remove(order.Dequeue());
    }
}
