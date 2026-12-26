namespace Programa;

/// <summary>The first-class workspace contract the phone shares with macOS (MobileChat/WorkspaceWire.swift): what a
/// phone asks about this PC's workspaces and what it is answered. CompanionWire.Workspace.cs reads and writes them in
/// Swift's Codable shape.</summary>
internal enum RemoteHostPlatform { Macos, Windows }

/// <summary>What the paired phone may do here, so it hides what it can't (WorkspaceCapabilities).</summary>
internal sealed record WorkspaceCapabilities(
    bool CanView, bool CanControl, bool CanCreate, bool CanCloneGitHub, bool CanUseGlobalChat, bool CanDiff, bool CanDiffActions,
    bool CanManagePanes, bool CanManagePorts, bool SupportsPush, bool SupportsLiveTerminal)
{
    internal static readonly WorkspaceCapabilities None = new(false, false, false, false, false, false, false, false, false, false, false);
}

internal sealed record RemotePort(int Port, int Pid, string Process);

internal enum RemotePullRequestStatus { Open, Draft, Merged, Closed }

internal enum RemotePullRequestChecks { Pending, Pass, Fail, Unknown }

internal sealed record RemotePullRequest(int Number, string Label, RemotePullRequestStatus Status, RemotePullRequestChecks Checks,
    string? HeadSha = null, string? Url = null, Guid? SurfaceId = null, bool CanShip = false);

internal sealed record RemoteSurface(Guid Id, Guid? PaneId, string Title, GlobalChatProvider? Provider, GlobalChatActivity? Activity,
    GlobalChatPrompt? Prompt, bool IsFocused);

internal sealed record RemoteWorkspace(Guid Id, Guid? ReferenceId, string Title, string? Directory, string? RepoRoot, string? GitBranch,
    bool IsWorktree, bool IsPinned, int UnreadCount, RemotePullRequest? PullRequest, IReadOnlyList<RemotePort> Ports,
    IReadOnlyList<RemoteSurface> Surfaces);

internal enum RemoteRepositorySource { Configured, OpenWorkspace, Discovered }

/// <summary>A Git checkout the phone may start a workspace in. <see cref="DisplayPath"/> is shortened to start with
/// <c>~</c> under the user's profile.</summary>
internal sealed record RemoteRepository(Guid Id, string Name, string DisplayPath, RemoteRepositorySource Source, string? DefaultBranch = null);

internal enum WorkspaceAttentionKind { Prompt, Ask, UsageLimit, ReadyPR }

internal sealed record WorkspaceAttentionItem(Guid Id, WorkspaceAttentionKind Kind, Guid WorkspaceId, Guid? SurfaceId, string WorkspaceTitle,
    string? SurfaceTitle, DateTimeOffset Date, GlobalChatPrompt? Prompt = null, GlobalChatAsk? Ask = null, GlobalChatUsageLimit? UsageLimit = null,
    RemotePullRequest? PullRequest = null);

/// <summary>WorkspaceSnapshot on the wire. Named apart from the core's <see cref="WorkspaceSnapshot"/>. Artifacts are
/// always empty on Windows.</summary>
internal sealed record RemoteWorkspaceSnapshot(string HostName, RemoteHostPlatform HostPlatform, WorkspaceCapabilities Capabilities,
    IReadOnlyList<RemoteWorkspace> Workspaces, IReadOnlyList<RemoteRepository> Repositories, IReadOnlyList<string> Layouts,
    IReadOnlyList<WorkspaceAttentionItem> Attention);

internal enum WorkspaceCreateMode { Terminal, Agent, WorktreeTerminal, WorktreeAgent }

internal static class WorkspaceCreateModes
{
    internal static bool UsesWorktree(this WorkspaceCreateMode mode) => mode is WorkspaceCreateMode.WorktreeTerminal or WorkspaceCreateMode.WorktreeAgent;

    internal static bool LaunchesAgent(this WorkspaceCreateMode mode) => mode is WorkspaceCreateMode.Agent or WorkspaceCreateMode.WorktreeAgent;
}

/// <summary>Where a new workspace opens (WorkspaceTarget): a listed repository, an open workspace's repository, or a folder.</summary>
internal abstract record WorkspaceCreateTarget
{
    internal sealed record Repository(Guid Id) : WorkspaceCreateTarget;
    internal sealed record WorkspaceRepo(Guid WorkspaceId) : WorkspaceCreateTarget;
    internal sealed record AtPath(string Value) : WorkspaceCreateTarget;
}

internal sealed record WorkspaceCreateSpec(Guid Id, WorkspaceCreateMode Mode, WorkspaceCreateTarget Target, string? Title = null, string? Branch = null,
    string? BaseBranch = null, string? Layout = null, string? Command = null, GlobalChatProvider? Provider = null, string? Prompt = null);

/// <summary>GitHub's visibility values, written upper-case as GitHub and Swift's raw values spell them.</summary>
internal enum GitHubVisibility { Public, Private, Internal }

internal sealed record GitHubRepoPreview(string Slug, GitHubVisibility Visibility, bool IsFork, string? ExistingPath, string CloneDestination);

internal sealed record WorkspaceCloneSpec(Guid Id, string Slug, string Destination, WorkspaceCreateMode Mode, string? Title = null, string? Layout = null,
    string? Command = null, GlobalChatProvider? Provider = null, string? Prompt = null);

internal enum PaneSplitDirection { Tab, Right, Down }

internal sealed record WorkspacePaneCreateSpec(Guid Id, Guid WorkspaceId, PaneSplitDirection Direction, string? Command = null,
    GlobalChatProvider? Provider = null, string? Prompt = null);

/// <summary>What the phone asks about workspaces (WorkspaceRequest).</summary>
internal abstract record WorkspaceRequest
{
    internal sealed record Snapshot : WorkspaceRequest;
    internal sealed record Create(WorkspaceCreateSpec Spec) : WorkspaceRequest;
    internal sealed record InspectGitHubRepo(string Slug) : WorkspaceRequest;
    internal sealed record CloneAndCreate(WorkspaceCloneSpec Spec) : WorkspaceRequest;
    internal sealed record Rename(Guid WorkspaceId, string Title) : WorkspaceRequest;
    internal sealed record Close(Guid WorkspaceId) : WorkspaceRequest;
    internal sealed record CreatePane(WorkspacePaneCreateSpec Spec) : WorkspaceRequest;
    internal sealed record ClosePane(Guid WorkspaceId, Guid SurfaceId) : WorkspaceRequest;
    internal sealed record Terminal(Guid WorkspaceId, Guid SurfaceId, Guid? PromptId) : WorkspaceRequest;
    /// <summary>The wire's <c>input</c> label; a member can't share its record's name.</summary>
    internal sealed record Input(Guid WorkspaceId, Guid SurfaceId, LiveTerminalInput Typed, Guid Id, Guid? PromptId) : WorkspaceRequest;
    internal sealed record AnswerPrompt(Guid PromptId, bool Allow) : WorkspaceRequest;
    internal sealed record PickPrompt(Guid PromptId, int Number) : WorkspaceRequest;
    internal sealed record ChooseAsk(Guid CardId, int Option) : WorkspaceRequest;
    internal sealed record ShipPR(Guid WorkspaceId, string HeadSha) : WorkspaceRequest;
    internal sealed record ScheduleUsageLimitResume(Guid ActionId) : WorkspaceRequest;
    internal sealed record DismissAttention(Guid Id) : WorkspaceRequest;
    internal sealed record Diff(Guid WorkspaceId, Guid SurfaceId) : WorkspaceRequest;
    internal sealed record ReviewComment(Guid WorkspaceId, Guid SurfaceId, string FilePath, int StartLine, int EndLine, string Text, string? Worktree = null) : WorkspaceRequest;
    internal sealed record ReviewRemoveComment(Guid WorkspaceId, Guid SurfaceId, Guid CommentId, string? Worktree = null) : WorkspaceRequest;
    internal sealed record ReviewSend(Guid WorkspaceId, Guid SurfaceId, string? Worktree = null) : WorkspaceRequest;
    internal sealed record AskToFix(Guid WorkspaceId, Guid SurfaceId, string FilePath, string? Worktree = null) : WorkspaceRequest;
    internal sealed record RevertFile(Guid WorkspaceId, Guid SurfaceId, string FilePath, string Revision, string? Worktree = null) : WorkspaceRequest;
    internal sealed record StopPort(Guid WorkspaceId, int Pid) : WorkspaceRequest;
    internal sealed record SearchRepositories(string Query) : WorkspaceRequest;
}

internal enum WorkspaceIssue
{
    Disabled, ReadOnly, Invalid, NotFound, Pinned, LastWorkspace, Busy, Stale, AuthPrompt, DestinationTaken, GhUnavailable, CloneFailed,
    Unavailable, Storage,
}

/// <summary>What the PC answers (WorkspaceResponse).</summary>
internal abstract record WorkspaceResponse
{
    internal sealed record Snapshot(RemoteWorkspaceSnapshot Value) : WorkspaceResponse;
    internal sealed record Created(Guid WorkspaceId, RemoteWorkspaceSnapshot Value) : WorkspaceResponse;
    internal sealed record GitHubPreview(GitHubRepoPreview Value) : WorkspaceResponse;
    internal sealed record Repositories(IReadOnlyList<RemoteRepository> Value) : WorkspaceResponse;
    /// <summary><see cref="CutOff"/> is false only when the request named the approval on screen and its whole command shows.</summary>
    internal sealed record Terminal(GlobalChatTerminal Value, bool CutOff) : WorkspaceResponse;
    internal sealed record Diff(GlobalChatDiff Value) : WorkspaceResponse;
    internal sealed record InputDelivered : WorkspaceResponse;
    internal sealed record Failure(WorkspaceIssue Issue) : WorkspaceResponse;
}
