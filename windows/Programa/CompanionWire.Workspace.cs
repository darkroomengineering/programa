using System.Text.Json.Nodes;

namespace Programa;

/// <summary>The workspace requests and answers (MobileChat/WorkspaceWire.swift) in Swift's Codable shape: a request is
/// <c>{"workspace":{"_0":{case:{…}}}}</c>, labeled values sit in the case's object, an unlabeled one under <c>_0</c>,
/// absent optionals are left out, and every non-optional field is written even when it holds its Swift default, since
/// Swift's synthesized decoder requires it.</summary>
internal static partial class CompanionWire
{
    private static WorkspaceRequest? DecodeWorkspace(JsonObject root)
    {
        if (Case(root) is not (var name, var body) || body is not JsonObject value) return null;
        return name switch
        {
            "snapshot" => new WorkspaceRequest.Snapshot(),
            "create" => value["_0"] is JsonObject spec && CreateSpec(spec) is { } create ? new WorkspaceRequest.Create(create) : null,
            "inspectGitHubRepo" => Text(value, "slug") is { } slug ? new WorkspaceRequest.InspectGitHubRepo(slug) : null,
            "cloneAndCreate" => value["_0"] is JsonObject spec && CloneSpec(spec) is { } clone ? new WorkspaceRequest.CloneAndCreate(clone) : null,
            "rename" => Id(value, "workspaceID") is { } workspace && Text(value, "title") is { } title ? new WorkspaceRequest.Rename(workspace, title) : null,
            "close" => Id(value, "workspaceID") is { } workspace ? new WorkspaceRequest.Close(workspace) : null,
            "createPane" => value["_0"] is JsonObject spec && PaneSpec(spec) is { } pane ? new WorkspaceRequest.CreatePane(pane) : null,
            "closePane" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface ? new WorkspaceRequest.ClosePane(workspace, surface) : null,
            "terminal" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface && OptionalId(value, "promptID", out var prompt)
                ? new WorkspaceRequest.Terminal(workspace, surface, prompt) : null,
            "input" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface && value["input"] is JsonObject input
                && TerminalInput(input) is { } typed && Id(value, "id") is { } id && OptionalId(value, "promptID", out var prompt)
                ? new WorkspaceRequest.Input(workspace, surface, typed, id, prompt) : null,
            "answerPrompt" => Id(value, "promptID") is { } prompt && Bool(value, "allow") is { } allow ? new WorkspaceRequest.AnswerPrompt(prompt, allow) : null,
            "pickPrompt" => Id(value, "promptID") is { } prompt && Int(value, "number") is { } number ? new WorkspaceRequest.PickPrompt(prompt, number) : null,
            "chooseAsk" => Id(value, "cardID") is { } card && Int(value, "option") is { } option ? new WorkspaceRequest.ChooseAsk(card, option) : null,
            "shipPR" => Id(value, "workspaceID") is { } workspace && Text(value, "headSHA") is { } head ? new WorkspaceRequest.ShipPR(workspace, head) : null,
            "scheduleUsageLimitResume" => Id(value, "actionID") is { } action ? new WorkspaceRequest.ScheduleUsageLimitResume(action) : null,
            "dismissAttention" => Id(value, "id") is { } id ? new WorkspaceRequest.DismissAttention(id) : null,
            "diff" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface ? new WorkspaceRequest.Diff(workspace, surface) : null,
            "reviewComment" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface && Text(value, "filePath") is { } path
                && Int(value, "startLine") is { } start && Int(value, "endLine") is { } end && Text(value, "text") is { } text
                && OptionalText(value, "worktree", out var worktree) ? new WorkspaceRequest.ReviewComment(workspace, surface, path, start, end, text, worktree) : null,
            "reviewRemoveComment" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface && Id(value, "commentID") is { } comment
                && OptionalText(value, "worktree", out var worktree) ? new WorkspaceRequest.ReviewRemoveComment(workspace, surface, comment, worktree) : null,
            "reviewSend" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface && OptionalText(value, "worktree", out var worktree) ? new WorkspaceRequest.ReviewSend(workspace, surface, worktree) : null,
            "askToFix" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface && Text(value, "filePath") is { } path
                && OptionalText(value, "worktree", out var worktree) ? new WorkspaceRequest.AskToFix(workspace, surface, path, worktree) : null,
            "revertFile" => Id(value, "workspaceID") is { } workspace && Id(value, "surfaceID") is { } surface && Text(value, "filePath") is { } path
                && Text(value, "revision") is { } revision && OptionalText(value, "worktree", out var worktree) ? new WorkspaceRequest.RevertFile(workspace, surface, path, revision, worktree) : null,
            "stopPort" => Id(value, "workspaceID") is { } workspace && Int(value, "pid") is { } pid ? new WorkspaceRequest.StopPort(workspace, pid) : null,
            "searchRepositories" => Text(value, "query") is { } query ? new WorkspaceRequest.SearchRepositories(query) : null,
            _ => null,
        };
    }

    private static WorkspaceCreateSpec? CreateSpec(JsonObject value)
    {
        if (Id(value, "id") is not { } id || Mode(value["mode"]) is not { } mode || value["target"] is not JsonObject target || Target(target) is not { } shown
            || !OptionalText(value, "title", out var title) || !OptionalText(value, "branch", out var branch) || !OptionalText(value, "baseBranch", out var baseBranch)
            || !OptionalText(value, "layout", out var layout) || !OptionalText(value, "command", out var command)
            || !OptionalProvider(value, out var provider) || !OptionalText(value, "prompt", out var prompt)) return null;
        return new WorkspaceCreateSpec(id, mode, shown, title, branch, baseBranch, layout, command, provider, prompt);
    }

    private static WorkspaceCloneSpec? CloneSpec(JsonObject value)
    {
        if (Id(value, "id") is not { } id || Text(value, "slug") is not { } slug || Text(value, "destination") is not { } destination
            || Mode(value["mode"]) is not { } mode || !OptionalText(value, "title", out var title) || !OptionalText(value, "layout", out var layout)
            || !OptionalText(value, "command", out var command) || !OptionalProvider(value, out var provider) || !OptionalText(value, "prompt", out var prompt)) return null;
        return new WorkspaceCloneSpec(id, slug, destination, mode, title, layout, command, provider, prompt);
    }

    private static WorkspacePaneCreateSpec? PaneSpec(JsonObject value)
    {
        PaneSplitDirection? direction = Raw(value["direction"]) switch
        {
            "tab" => PaneSplitDirection.Tab,
            "right" => PaneSplitDirection.Right,
            "down" => PaneSplitDirection.Down,
            _ => null,
        };
        if (Id(value, "id") is not { } id || Id(value, "workspaceID") is not { } workspace || direction is not { } shown
            || !OptionalText(value, "command", out var command) || !OptionalProvider(value, out var provider) || !OptionalText(value, "prompt", out var prompt)) return null;
        return new WorkspacePaneCreateSpec(id, workspace, shown, command, provider, prompt);
    }

    private static WorkspaceCreateTarget? Target(JsonObject root)
    {
        if (Case(root) is not (var name, var body) || body is not JsonObject value) return null;
        return name switch
        {
            "repository" => Id(value, "id") is { } id ? new WorkspaceCreateTarget.Repository(id) : null,
            "workspaceRepo" => Id(value, "workspaceID") is { } workspace ? new WorkspaceCreateTarget.WorkspaceRepo(workspace) : null,
            "path" => Text(value, "_0") is { } path ? new WorkspaceCreateTarget.AtPath(path) : null,
            _ => null,
        };
    }

    private static WorkspaceCreateMode? Mode(JsonNode? node) => Raw(node) switch
    {
        "terminal" => WorkspaceCreateMode.Terminal,
        "agent" => WorkspaceCreateMode.Agent,
        "worktreeTerminal" => WorkspaceCreateMode.WorktreeTerminal,
        "worktreeAgent" => WorkspaceCreateMode.WorktreeAgent,
        _ => null,
    };

    private static string? Raw(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private static int? Int(JsonObject value, string key) => value[key] is JsonValue node && node.TryGetValue<int>(out var number) ? number : null;

    private static bool? Bool(JsonObject value, string key) => value[key] is JsonValue node && node.TryGetValue<bool>(out var flag) ? flag : null;

    /// <summary>An optional provider: absent is fine, an unknown one is not.</summary>
    private static bool OptionalProvider(JsonObject value, out GlobalChatProvider? provider)
    {
        provider = null;
        if (value["provider"] is null) return true;
        provider = Provider(value["provider"]);
        return provider is not null;
    }

    /// <summary>A workspace answer, shrunk to a failure when it would not fit the response limit.</summary>
    internal static byte[] WorkspaceAnswer(WorkspaceResponse response)
    {
        var encoded = Encode(Wrap("workspace", Unlabeled(WorkspaceResponseNode(response))));
        return encoded.Length <= MaximumResponseBytes ? encoded
            : Encode(Wrap("workspace", Unlabeled(WorkspaceResponseNode(new WorkspaceResponse.Failure(WorkspaceIssue.Unavailable)))));
    }

    internal static JsonObject WorkspaceResponseNode(WorkspaceResponse response) => response switch
    {
        WorkspaceResponse.Snapshot snapshot => Wrap("snapshot", Unlabeled(SnapshotNode(snapshot.Value))),
        WorkspaceResponse.Created created => Wrap("created", new JsonObject { ["workspaceID"] = Uuid(created.WorkspaceId), ["snapshot"] = SnapshotNode(created.Value) }),
        WorkspaceResponse.GitHubPreview preview => Wrap("githubPreview", Unlabeled(PreviewNode(preview.Value))),
        WorkspaceResponse.Repositories repositories => Wrap("repositories", Unlabeled(new JsonArray(repositories.Value.Select(item => (JsonNode?)RepositoryNode(item)).ToArray()))),
        WorkspaceResponse.Terminal terminal => Wrap("terminal", Unlabeled(new JsonObject
        {
            ["workspaceID"] = Uuid(terminal.Value.WorkspaceId), ["surfaceID"] = Uuid(terminal.Value.SurfaceId),
            ["title"] = terminal.Value.Title, ["text"] = terminal.Value.Text, ["cutOff"] = terminal.CutOff,
        })),
        WorkspaceResponse.Diff diff => Wrap("diff", Unlabeled(DiffNode(diff.Value))),
        WorkspaceResponse.InputDelivered => Wrap("inputDelivered", new JsonObject()),
        WorkspaceResponse.Failure failure => Wrap("failure", Unlabeled(Camel(failure.Issue.ToString()))),
        _ => Wrap("failure", Unlabeled("unavailable")),
    };

    internal static JsonObject SnapshotNode(RemoteWorkspaceSnapshot snapshot) => new()
    {
        ["hostName"] = snapshot.HostName,
        ["hostPlatform"] = Camel(snapshot.HostPlatform.ToString()),
        ["capabilities"] = CapabilitiesNode(snapshot.Capabilities),
        ["workspaces"] = new JsonArray(snapshot.Workspaces.Select(item => (JsonNode?)RemoteWorkspaceNode(item)).ToArray()),
        ["repositories"] = new JsonArray(snapshot.Repositories.Select(item => (JsonNode?)RepositoryNode(item)).ToArray()),
        ["layouts"] = new JsonArray(snapshot.Layouts.Select(item => (JsonNode?)item).ToArray()),
        ["attention"] = new JsonArray(snapshot.Attention.Select(item => (JsonNode?)AttentionNode(item)).ToArray()),
        ["artifacts"] = new JsonArray(),
    };

    internal static JsonObject CapabilitiesNode(WorkspaceCapabilities value) => new()
    {
        ["canView"] = value.CanView, ["canControl"] = value.CanControl, ["canCreate"] = value.CanCreate, ["canCloneGitHub"] = value.CanCloneGitHub,
        ["canUseGlobalChat"] = value.CanUseGlobalChat, ["canDiff"] = value.CanDiff, ["canDiffActions"] = value.CanDiffActions,
        ["canManagePanes"] = value.CanManagePanes, ["canManagePorts"] = value.CanManagePorts, ["supportsPush"] = value.SupportsPush,
        ["supportsLiveTerminal"] = value.SupportsLiveTerminal,
    };

    private static JsonObject RemoteWorkspaceNode(RemoteWorkspace workspace)
    {
        var node = new JsonObject { ["id"] = Uuid(workspace.Id) };
        if (workspace.ReferenceId is { } reference) node["referenceID"] = Uuid(reference);
        node["title"] = workspace.Title;
        if (workspace.Directory is { } directory) node["directory"] = directory;
        if (workspace.RepoRoot is { } root) node["repoRoot"] = root;
        if (workspace.GitBranch is { } branch) node["gitBranch"] = branch;
        node["isWorktree"] = workspace.IsWorktree;
        node["isPinned"] = workspace.IsPinned;
        node["unreadCount"] = workspace.UnreadCount;
        if (workspace.PullRequest is { } pullRequest) node["pullRequest"] = PullRequestNode(pullRequest);
        node["ports"] = new JsonArray(workspace.Ports.Select(port => (JsonNode?)new JsonObject
        {
            ["port"] = port.Port, ["pid"] = port.Pid, ["process"] = port.Process,
        }).ToArray());
        node["surfaces"] = new JsonArray(workspace.Surfaces.Select(surface => (JsonNode?)SurfaceNode(surface)).ToArray());
        return node;
    }

    private static JsonObject SurfaceNode(RemoteSurface surface)
    {
        var node = new JsonObject { ["id"] = Uuid(surface.Id) };
        if (surface.PaneId is { } pane) node["paneID"] = Uuid(pane);
        node["title"] = surface.Title;
        if (surface.Provider is { } provider) node["provider"] = Camel(provider.ToString());
        if (surface.Activity is { } activity) node["activity"] = Camel(activity.ToString());
        if (surface.Prompt is { } prompt) node["prompt"] = PromptNode(prompt);
        node["isFocused"] = surface.IsFocused;
        return node;
    }

    private static JsonObject PromptNode(GlobalChatPrompt prompt)
    {
        var node = new JsonObject { ["id"] = Uuid(prompt.Id), ["kind"] = Camel(prompt.Kind.ToString()), ["text"] = prompt.Text };
        if (prompt.OptionCount is { } options) node["optionCount"] = options;
        return node;
    }

    private static JsonObject PullRequestNode(RemotePullRequest pullRequest)
    {
        var node = new JsonObject
        {
            ["number"] = pullRequest.Number, ["label"] = pullRequest.Label,
            ["status"] = Camel(pullRequest.Status.ToString()), ["checks"] = Camel(pullRequest.Checks.ToString()),
        };
        if (pullRequest.HeadSha is { } head) node["headSHA"] = head;
        if (pullRequest.Url is { } url) node["url"] = url;
        if (pullRequest.SurfaceId is { } surface) node["surfaceID"] = Uuid(surface);
        node["canShip"] = pullRequest.CanShip;
        return node;
    }

    private static JsonObject RepositoryNode(RemoteRepository repository)
    {
        var node = new JsonObject
        {
            ["id"] = Uuid(repository.Id), ["name"] = repository.Name, ["displayPath"] = repository.DisplayPath,
            ["source"] = Camel(repository.Source.ToString()),
        };
        if (repository.DefaultBranch is { } branch) node["defaultBranch"] = branch;
        return node;
    }

    private static JsonObject AttentionNode(WorkspaceAttentionItem item)
    {
        var node = new JsonObject
        {
            ["id"] = Uuid(item.Id), ["kind"] = Camel(item.Kind.ToString()), ["workspaceID"] = Uuid(item.WorkspaceId),
        };
        if (item.SurfaceId is { } surface) node["surfaceID"] = Uuid(surface);
        node["workspaceTitle"] = item.WorkspaceTitle;
        if (item.SurfaceTitle is { } title) node["surfaceTitle"] = title;
        node["date"] = Date(item.Date);
        if (item.Prompt is { } prompt) node["prompt"] = PromptNode(prompt);
        if (item.Ask is { } ask)
        {
            var asked = new JsonObject
            {
                ["workspaceID"] = Uuid(ask.WorkspaceId), ["surfaceID"] = Uuid(ask.SurfaceId),
                ["workspaceTitle"] = ask.WorkspaceTitle, ["surfaceTitle"] = ask.SurfaceTitle,
            };
            if (ask.Provider is { } provider) asked["provider"] = Camel(provider.ToString());
            asked["question"] = ask.Question;
            asked["options"] = new JsonArray(ask.Options.Select(option => (JsonNode?)option).ToArray());
            node["ask"] = asked;
        }
        if (item.UsageLimit is { } limit)
        {
            var usage = new JsonObject { ["provider"] = Camel(limit.Provider.ToString()), ["notice"] = limit.Notice };
            if (limit.ResetsAt is { } resets) usage["resetsAt"] = Date(resets);
            if (limit.ResumeAt is { } resume) usage["resumeAt"] = Date(resume);
            node["usageLimit"] = usage;
        }
        if (item.PullRequest is { } pullRequest) node["pullRequest"] = PullRequestNode(pullRequest);
        return node;
    }

    private static JsonObject PreviewNode(GitHubRepoPreview preview)
    {
        var node = new JsonObject
        {
            ["slug"] = preview.Slug, ["visibility"] = preview.Visibility.ToString().ToUpperInvariant(), ["isFork"] = preview.IsFork,
        };
        if (preview.ExistingPath is { } existing) node["existingPath"] = existing;
        node["cloneDestination"] = preview.CloneDestination;
        return node;
    }
}
