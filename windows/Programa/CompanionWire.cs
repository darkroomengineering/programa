using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Programa;

/// <summary>The iPhone companion's wire format, byte-compatible with macOS's
/// MobileChat/CompanionWire.swift, which the iPhone app decodes with Swift's default
/// JSONDecoder: an enum case is an object with one key, its labeled values in an object
/// (<c>{"pair":{"code":…,"deviceName":…}}</c>), an unlabeled value under <c>_0</c>, a case with
/// no values <c>{}</c>, absent optionals left out, ids as upper-case UUID strings, and dates as
/// seconds since 2001-01-01 UTC.</summary>
internal static partial class CompanionWire
{
    internal const int MaximumRequestBytes = 40 * 1024;
    internal const int MaximumResponseBytes = 256 * 1024;

    private static readonly DateTimeOffset ReferenceDate = new(2001, 1, 1, 0, 0, 0, TimeSpan.Zero);

    /// <summary>What a phone asks (MobileChatRequest). Task requests (start, reply, history,
    /// closeWorkspace) arrive as <see cref="Unsupported"/>: Windows has no task inbox yet.</summary>
    internal abstract record Request
    {
        internal sealed record Pair(string Code, string DeviceName) : Request;
        internal sealed record List : Request;
        internal sealed record Global(GlobalChatRequest Value) : Request;
        /// <summary>Opens a stream of <c>MobileChatPush</c> frames on this connection instead of one answer. Windows
        /// sends every topic when a stream opens, so the phone's <c>epoch</c> and <c>after</c> are read but not needed.</summary>
        internal sealed record Subscribe(Guid? Epoch, long? After) : Request;
        /// <summary>Opens a stream of live terminal frames; a null surface names the workspace's focused terminal.</summary>
        internal sealed record LiveTerminal(Guid WorkspaceId, Guid? SurfaceId) : Request;
        /// <summary>A first-class workspace request (WorkspaceWire.swift), decoupled from the Global chat.</summary>
        internal sealed record Workspace(WorkspaceRequest Value) : Request;
        internal sealed record Unsupported : Request;
    }

    internal enum Failure { Unauthorized, InvalidRequest, NotFound, Busy, Unavailable, Storage }

    internal sealed record OpenWorkspace(Guid Id, string Title, GlobalChatActivity? Activity);

    internal sealed record OpenWorkspaces(IReadOnlyList<OpenWorkspace> Items, bool HasMore);

    /// <summary>The request in <paramref name="bytes"/>, or null when it is not one.</summary>
    internal static Request? Decode(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length == 0 || bytes.Length > MaximumRequestBytes) return null;
        try
        {
            if (JsonNode.Parse(bytes) is not JsonObject root || Case(root) is not (var name, var body)) return null;
            return name switch
            {
                "pair" => body is JsonObject pair && Text(pair, "code") is { } code && Text(pair, "deviceName") is { } device ? new Request.Pair(code, device) : null,
                "list" => new Request.List(),
                "global" => body is JsonObject wrapper && wrapper["_0"] is JsonObject inner && DecodeGlobal(inner) is { } global ? new Request.Global(global) : null,
                "subscribe" => body is JsonObject subscribe && OptionalId(subscribe, "epoch", out var epoch) && OptionalLong(subscribe, "after", out var after)
                    ? new Request.Subscribe(epoch, after) : null,
                "liveTerminal" => body is JsonObject live && Id(live, "workspaceID") is { } workspaceId && OptionalId(live, "surfaceID", out var surfaceId)
                    ? new Request.LiveTerminal(workspaceId, surfaceId) : null,
                "workspace" => body is JsonObject wrapper && wrapper["_0"] is JsonObject inner && DecodeWorkspace(inner) is { } workspace
                    ? new Request.Workspace(workspace) : null,
                "start" or "reply" or "history" or "closeWorkspace" => new Request.Unsupported(),
                _ => null,
            };
        }
        catch (Exception error) when (error is JsonException or InvalidOperationException or FormatException or ArgumentException) { return null; }
    }

    private static GlobalChatRequest? DecodeGlobal(JsonObject root)
    {
        if (Case(root) is not (var name, var body) || body is not JsonObject value) return null;
        return name switch
        {
            "snapshot" => new GlobalChatRequest.Snapshot(),
            "history" => Id(value, "before") is { } before ? new GlobalChatRequest.History(before) : null,
            "send" => Id(value, "id") is { } id && Text(value, "text") is { } text && Id(value, "providerRevision") is { } revision
                && OptionalId(value, "workspaceID", out var workspace)
                ? new GlobalChatRequest.Send(id, text, workspace, revision) : null,
            "switchProvider" => Id(value, "id") is { } id && Provider(value["provider"]) is { } provider && Text(value, "handoff") is { } handoff
                && Id(value, "providerRevision") is { } revision
                ? new GlobalChatRequest.SwitchProvider(id, provider, handoff, revision) : null,
            "markSeen" => value["through"] is JsonValue through && through.TryGetValue<long>(out var seen) ? new GlobalChatRequest.MarkSeen(seen) : null,
            "terminal" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId ? new GlobalChatRequest.Terminal(workspaceId, surfaceId) : null,
            "deliver" => Id(value, "actionID") is { } action ? new GlobalChatRequest.Deliver(action) : null,
            "dismiss" => Id(value, "actionID") is { } action ? new GlobalChatRequest.Dismiss(action) : null,
            "answer" => Id(value, "promptID") is { } prompt && value["allow"] is JsonValue allow && allow.TryGetValue<bool>(out var allowed)
                ? new GlobalChatRequest.Answer(prompt, allowed) : null,
            "stop" => Id(value, "turnID") is { } turn ? new GlobalChatRequest.Stop(turn) : null,
            "clear" => Id(value, "id") is { } id ? new GlobalChatRequest.Clear(id) : null,
            "choose" => Id(value, "cardID") is { } card && value["option"] is JsonValue option && option.TryGetValue<int>(out var index)
                ? new GlobalChatRequest.Choose(card, index) : null,
            "startTask" => Id(value, "actionID") is { } action && value["source"] is JsonObject source && TaskSource(source) is { } shown
                ? new GlobalChatRequest.StartTask(action, shown) : null,
            "pick" => Id(value, "promptID") is { } prompt && value["number"] is JsonValue number && number.TryGetValue<int>(out var picked)
                ? new GlobalChatRequest.Pick(prompt, picked) : null,
            "input" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId
                && OptionalText(value, "text", out var typed) && OptionalText(value, "key", out var key) && OptionalId(value, "promptID", out var promptId)
                ? new GlobalChatRequest.Input(workspaceId, surfaceId, typed, key, promptId) : null,
            "diff" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId ? new GlobalChatRequest.Diff(workspaceId, surfaceId) : null,
            "reviewComment" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId && Text(value, "filePath") is { } path
                && value["startLine"] is JsonValue start && start.TryGetValue<int>(out var startLine) && value["endLine"] is JsonValue end && end.TryGetValue<int>(out var endLine)
                && Text(value, "text") is { } comment
                && OptionalText(value, "worktree", out var worktree) ? new GlobalChatRequest.ReviewComment(workspaceId, surfaceId, path, startLine, endLine, comment, worktree) : null,
            "reviewRemoveComment" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId && Id(value, "commentID") is { } commentId
                && OptionalText(value, "worktree", out var worktree) ? new GlobalChatRequest.ReviewRemoveComment(workspaceId, surfaceId, commentId, worktree) : null,
            "reviewSend" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId && OptionalText(value, "worktree", out var worktree) ? new GlobalChatRequest.ReviewSend(workspaceId, surfaceId, worktree) : null,
            "askToFix" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId && Text(value, "filePath") is { } path
                && OptionalText(value, "worktree", out var worktree) ? new GlobalChatRequest.AskToFix(workspaceId, surfaceId, path, worktree) : null,
            "revertFile" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId && Text(value, "filePath") is { } path
                && Text(value, "revision") is { } revision
                && OptionalText(value, "worktree", out var worktree) ? new GlobalChatRequest.RevertFile(workspaceId, surfaceId, path, revision, worktree) : null,
            "terminalInput" => Id(value, "workspaceID") is { } workspaceId && Id(value, "surfaceID") is { } surfaceId && Id(value, "id") is { } id
                && value["input"] is JsonObject input && TerminalInput(input) is { } typed
                ? new GlobalChatRequest.TerminalInput(workspaceId, surfaceId, typed, id) : null,
            "launchTask" => Id(value, "id") is { } id && Id(value, "repositoryID") is { } repository && Text(value, "title") is { } title
                && Text(value, "prompt") is { } prompt && (value["provider"] is null || Provider(value["provider"]) is not null)
                ? new GlobalChatRequest.LaunchTask(id, repository, title, prompt, Provider(value["provider"])) : null,
            _ => null,
        };
    }

    /// <summary>A live terminal input (LiveTerminalInput); null for an unknown case or key.</summary>
    private static LiveTerminalInput? TerminalInput(JsonObject root)
    {
        if (Case(root) is not (var name, var body) || body is not JsonObject value || value["_0"] is not JsonValue unlabeled
            || !unlabeled.TryGetValue<string>(out var text)) return null;
        return name switch
        {
            "text" => new LiveTerminalInput.Text(text),
            "paste" => new LiveTerminalInput.Paste(text),
            "key" => Enum.GetValues<LiveTerminalKey>().Where(key => Camel(key.ToString()) == text)
                .Select(key => (LiveTerminalInput?)new LiveTerminalInput.Key(key)).FirstOrDefault(),
            "control" => new LiveTerminalInput.Control(text),
            _ => null,
        };
    }

    /// <summary>A task's source (GlobalChatTaskProposal.Source); null for a case Windows does not offer, such as clone.</summary>
    private static GlobalChatTaskSource? TaskSource(JsonObject root)
    {
        if (Case(root) is not (var name, var body) || body is not JsonObject value) return null;
        return name switch
        {
            "granted" => Id(value, "repositoryID") is { } id ? new GlobalChatTaskSource.Granted(id) : null,
            "grantedCheckout" => Id(value, "repositoryID") is { } id && Text(value, "path") is { } path ? new GlobalChatTaskSource.GrantedCheckout(id, path) : null,
            "checkout" => Text(value, "path") is { } path ? new GlobalChatTaskSource.Checkout(path) : null,
            _ => null,
        };
    }

    private static JsonObject TaskSource(GlobalChatTaskSource source) => source switch
    {
        GlobalChatTaskSource.Granted granted => Wrap("granted", new JsonObject { ["repositoryID"] = Uuid(granted.RepositoryId) }),
        GlobalChatTaskSource.GrantedCheckout shown => Wrap("grantedCheckout", new JsonObject { ["repositoryID"] = Uuid(shown.RepositoryId), ["path"] = shown.Path }),
        GlobalChatTaskSource.Checkout checkout => Wrap("checkout", new JsonObject { ["path"] = checkout.Path }),
        _ => new JsonObject(),
    };

    private static (string Name, JsonNode? Body)? Case(JsonObject root) =>
        root.Count == 1 ? (root.First().Key, root.First().Value) : null;

    private static string? Text(JsonObject value, string key) =>
        value[key] is JsonValue node && node.TryGetValue<string>(out var text) ? text : null;

    private static Guid? Id(JsonObject value, string key) =>
        Text(value, key) is { } text && Guid.TryParseExact(text, "D", out var id) ? id : null;

    /// <summary>An optional string: absent (or null) is fine, anything else must be a string.</summary>
    private static bool OptionalText(JsonObject value, string key, out string? text)
    {
        text = null;
        if (value[key] is null) return true;
        text = Text(value, key);
        return text is not null;
    }

    /// <summary>An optional integer: absent (or null) is fine, anything else must be one.</summary>
    private static bool OptionalLong(JsonObject value, string key, out long? number)
    {
        number = null;
        if (value[key] is null) return true;
        if (value[key] is not JsonValue node || !node.TryGetValue<long>(out var parsed)) return false;
        number = parsed;
        return true;
    }

    /// <summary>An optional id: absent (or null) is fine, anything else must be an id.</summary>
    private static bool OptionalId(JsonObject value, string key, out Guid? id)
    {
        id = null;
        if (value[key] is null) return true;
        id = Id(value, key);
        return id is not null;
    }

    private static GlobalChatProvider? Provider(JsonNode? node) =>
        node is JsonValue value && value.TryGetValue<string>(out var text) ? text switch
        {
            "codex" => GlobalChatProvider.Codex,
            "claude" => GlobalChatProvider.Claude,
            _ => null,
        } : null;

    internal static byte[] Paired() => Encode(Wrap("paired", new JsonObject()));

    internal static byte[] Failed(Failure failure) => Encode(Wrap("failure", Unlabeled(Camel(failure.ToString()))));

    /// <summary>The inbox snapshot (MobileChatSnapshot): no repositories or tasks, the shared
    /// workspaces when the owner shares them, and the Global chat.</summary>
    internal static byte[] Snapshot(OpenWorkspaces? workspaces, IReadOnlyList<TaskRepository>? repositories = null, AwakeStatus? awake = null)
    {
        // Only a phone with explicit access receives the Task Access repository list.
        var shared = new JsonArray((repositories ?? []).Select(repository => (JsonNode?)new JsonObject { ["id"] = Uuid(repository.Id), ["name"] = repository.Name }).ToArray());
        var snapshot = new JsonObject { ["repositories"] = shared, ["jobs"] = new JsonArray() };
        if (workspaces is not null)
        {
            var items = new JsonArray();
            foreach (var item in workspaces.Items)
            {
                var row = new JsonObject { ["id"] = Uuid(item.Id), ["title"] = item.Title };
                if (item.Activity is { } activity) row["activity"] = Camel(activity.ToString());
                items.Add(row);
            }
            snapshot["openWorkspaces"] = new JsonObject { ["items"] = items, ["hasMore"] = workspaces.HasMore };
        }
        snapshot["supportsGlobalChat"] = true;
        snapshot["supportsPush"] = true;
        snapshot["supportsLiveTerminal"] = true;
        snapshot["supportsWorkspaces"] = true;
        // Whether this PC is kept awake (app.keepMacAwake); older phones ignore it.
        if (awake is { } status) snapshot["macAwakeStatus"] = Camel(status.ToString());
        return Encode(Wrap("snapshot", Unlabeled(snapshot)));
    }

    /// <summary>A Global chat answer, shrunk to a failure when it would not fit the response limit.</summary>
    internal static byte[] Global(GlobalChatResponse response)
    {
        var encoded = Encode(Wrap("global", Unlabeled(GlobalResponse(response))));
        return encoded.Length <= MaximumResponseBytes ? encoded : Failed(Failure.Unavailable);
    }

    internal static JsonObject GlobalResponse(GlobalChatResponse response) => response switch
    {
        GlobalChatResponse.Snapshot snapshot => Wrap("snapshot", Unlabeled(GlobalSnapshot(snapshot.Value))),
        GlobalChatResponse.Messages messages => Wrap("messages", Unlabeled(new JsonArray(messages.Value.Select(Message).ToArray<JsonNode?>()))),
        GlobalChatResponse.Terminal terminal => Wrap("terminal", Unlabeled(new JsonObject
        {
            ["workspaceID"] = Uuid(terminal.Value.WorkspaceId), ["surfaceID"] = Uuid(terminal.Value.SurfaceId),
            ["title"] = terminal.Value.Title, ["text"] = terminal.Value.Text,
        })),
        GlobalChatResponse.Diff diff => Wrap("diff", Unlabeled(DiffNode(diff.Value))),
        GlobalChatResponse.Failure failure => Wrap("failure", Unlabeled(Camel(failure.Issue.ToString()))),
        GlobalChatResponse.LiveTerminal live => Wrap("liveTerminal", Unlabeled(Frame(live.Value))),
        _ => Wrap("failure", Unlabeled("unavailable")),
    };

    private static JsonObject GlobalSnapshot(GlobalChatSnapshot value)
    {
        var snapshot = new JsonObject
        {
            ["messages"] = new JsonArray(value.Messages.Select(Message).ToArray<JsonNode?>()),
            ["hasEarlier"] = value.HasEarlier,
            ["workspaces"] = new JsonArray(value.Workspaces.Select(Workspace).ToArray<JsonNode?>()),
            ["events"] = new JsonArray(value.Events.Select(Event).ToArray<JsonNode?>()),
            ["seenThrough"] = value.SeenThrough,
            ["provider"] = Camel(value.Provider.ToString()),
            ["providerRevision"] = Uuid(value.ProviderRevision),
            ["persona"] = Camel(value.Persona.ToString()),
            ["identity"] = new JsonObject { ["name"] = value.Identity.Name, ["emoji"] = value.Identity.Emoji },
            ["busy"] = value.Busy,
        };
        if (value.PendingAction is { } action) snapshot["pendingAction"] = ActionNode(action);
        if (value.PendingTask is { } task) snapshot["pendingTask"] = TaskNode(task);
        // A phone that reads cards ignores pendingAction and pendingTask, so the cards repeat them.
        snapshot["cards"] = new JsonArray(value.Cards.Select(card => (JsonNode?)Card(card)).ToArray());
        if (value.UsageLimits.Count > 0) snapshot["usageLimits"] = new JsonArray(value.UsageLimits.Select(action => (JsonNode?)ActionNode(action)).ToArray());
        if (value.Issue is { } issue) snapshot["issue"] = Camel(issue.ToString());
        if (value.RunningTurn is { } turn) snapshot["runningTurn"] = Uuid(turn);
        // Clear is accepted, so the phone offers it; clearedThrough tells it to drop the pages it loaded.
        snapshot["supportsClear"] = true;
        // The phone may launch directly when both repository access and terminal typing are allowed.
        // The read-only diff and its review actions (comments, send, ask to fix, revert).
        snapshot["supportsDiff"] = true;
        snapshot["supportsDiffActions"] = true;
        snapshot["supportsPick"] = true;
        // Push streams of the inbox and this snapshot, and the live terminal view (typing in it follows
        // allowsTerminalControl).
        snapshot["supportsPush"] = true;
        snapshot["supportsLiveTerminal"] = true;
        snapshot["supportsInput"] = true;
        snapshot["supportsDirectTaskLaunch"] = value.SupportsDirectTaskLaunch;
        snapshot["allowsTerminalControl"] = value.AllowsTerminalControl;
        if (value.ClearedThrough is { } cleared) snapshot["clearedThrough"] = Uuid(cleared);
        return snapshot;
    }

    /// <summary>A live terminal frame (LiveTerminalFrame), as the live stream and a terminal input's answer carry it.</summary>
    internal static JsonObject Frame(LiveTerminalFrame frame) => frame switch
    {
        LiveTerminalFrame.Screen screen => Wrap("screen", Unlabeled(ScreenNode(screen.Value))),
        LiveTerminalFrame.End end => Wrap("end", Unlabeled(Camel(end.Reason.ToString()))),
        _ => Wrap("heartbeat", new JsonObject()),
    };

    private static JsonObject ScreenNode(LiveTerminalScreen screen)
    {
        var node = new JsonObject { ["surfaceID"] = Uuid(screen.SurfaceId), ["title"] = screen.Title, ["text"] = screen.Text };
        if (screen.Columns is { } columns) node["columns"] = columns;
        if (screen.Rows is { } rows) node["rows"] = rows;
        if (screen.Styled is { } styled) node["styled"] = StyledNode(styled);
        return node;
    }

    /// <summary>A styled screen (LiveTerminalStyledScreen) as Swift's coders write it: nil optionals left out, and
    /// <c>flags</c>, <c>t</c> and <c>s</c> always present.</summary>
    internal static JsonObject StyledNode(LiveTerminalStyledScreen styled)
    {
        var node = new JsonObject { ["altScreen"] = styled.AltScreen };
        if (styled.Fg is { } fg) node["fg"] = fg;
        if (styled.Bg is { } bg) node["bg"] = bg;
        if (styled.Cursor is { } cursor) node["cursor"] = new JsonObject { ["row"] = cursor.Row, ["column"] = cursor.Column, ["visible"] = true };
        var palette = new JsonArray();
        foreach (var style in styled.Palette)
        {
            var entry = new JsonObject { ["flags"] = style.Flags };
            if (style.Fg is { } styleFg) entry["fg"] = styleFg;
            if (style.Bg is { } styleBg) entry["bg"] = styleBg;
            palette.Add(entry);
        }
        node["palette"] = palette;
        var lines = new JsonArray();
        foreach (var line in styled.Lines)
        {
            var runs = new JsonArray();
            foreach (var run in line)
            {
                var entry = new JsonObject { ["t"] = run.T, ["s"] = run.S };
                if (run.C is { } column) entry["c"] = column;
                if (run.W is { } width) entry["w"] = width;
                runs.Add(entry);
            }
            lines.Add(runs);
        }
        node["lines"] = lines;
        return node;
    }

    /// <summary>The push topics (MobileChatPush.Topic): the inbox's answer, the Global chat snapshot, and the workspace snapshot.</summary>
    internal enum Topic { List, Global, Workspaces }

    /// <summary>One push frame's body (MobileChatPush): <paramref name="response"/> is the encoded answer a poll of the
    /// topic would get, or null with no topic for a heartbeat that says every change up to <paramref name="sequence"/>
    /// was sent. The crate adds the length prefix.</summary>
    internal static byte[] Push(Guid epoch, long sequence, Topic? topic, byte[]? response)
    {
        var head = new JsonObject { ["epoch"] = Uuid(epoch), ["sequence"] = sequence };
        if (topic is not { } shown || response is null) return Encode(head);
        head["topic"] = Camel(shown.ToString());
        // The answer is spliced in as it was encoded, so it is not parsed again.
        var text = head.ToJsonString();
        var prefix = Encoding.UTF8.GetBytes(text[..^1] + ",\"response\":");
        return [.. prefix, .. response, (byte)'}'];
    }

    /// <summary>A diff (GlobalChatDiff) as Swift's coders write it: optional fields left out when nil.</summary>
    internal static JsonObject DiffNode(GlobalChatDiff diff)
    {
        var node = new JsonObject
        {
            ["workspaceID"] = Uuid(diff.WorkspaceId), ["surfaceID"] = Uuid(diff.SurfaceId),
            ["files"] = new JsonArray(diff.Files.Select(file =>
            {
                var item = new JsonObject
                {
                    ["path"] = file.Path, ["status"] = file.Status, ["additions"] = file.Additions, ["deletions"] = file.Deletions,
                    ["hunks"] = new JsonArray(file.Hunks.Select(hunk => (JsonNode?)new JsonObject
                    {
                        ["header"] = hunk.Header, ["lines"] = new JsonArray(hunk.Lines.Select(line => (JsonNode?)line).ToArray()),
                    }).ToArray()),
                    ["revision"] = file.Revision,
                };
                if (file.OldPath is { } old) item["oldPath"] = old;
                if (file.Skipped is { } skip) item["skip"] = Camel(skip.ToString());
                return (JsonNode?)item;
            }).ToArray()),
            ["omittedFiles"] = diff.OmittedFiles,
        };
        if (diff.Note is { } note) node["note"] = Camel(note.ToString());
        if (diff.Worktree is { } worktree) node["worktree"] = worktree;
        if (diff.Comments is { } comments)
            node["comments"] = new JsonArray(comments.Select(comment => (JsonNode?)new JsonObject
            {
                ["id"] = Uuid(comment.Id), ["filePath"] = comment.FilePath, ["startLine"] = comment.StartLine, ["endLine"] = comment.EndLine,
                ["text"] = comment.Text, ["isStale"] = comment.IsStale,
            }).ToArray());
        return node;
    }

    private static JsonObject ActionNode(GlobalChatAction action)
    {
        var node = new JsonObject
        {
            ["id"] = Uuid(action.Id), ["workspaceID"] = Uuid(action.WorkspaceId), ["surfaceID"] = Uuid(action.SurfaceId),
            ["workspaceTitle"] = action.WorkspaceTitle, ["surfaceTitle"] = action.SurfaceTitle, ["text"] = action.Text,
        };
        if (action.UsageLimit is { } limit)
        {
            var usage = new JsonObject { ["provider"] = Camel(limit.Provider.ToString()), ["notice"] = limit.Notice };
            if (limit.ResetsAt is { } resets) usage["resetsAt"] = Date(resets);
            if (limit.ResumeAt is { } resume) usage["resumeAt"] = Date(resume);
            node["usageLimit"] = usage;
        }
        return node;
    }

    private static JsonObject TaskNode(GlobalChatTaskProposal task) => new()
    {
        // Older phones require repositoryID; an ungranted source has none yet, so the task's own id stands in.
        ["id"] = Uuid(task.Id), ["source"] = TaskSource(task.Source),
        ["repositoryID"] = Uuid(task.Source is GlobalChatTaskSource.Granted granted ? granted.RepositoryId : task.Id),
        ["repositoryName"] = task.RepositoryName, ["title"] = task.Title, ["prompt"] = task.Prompt,
    };

    /// <summary>A card (GlobalChatCard): its state and content as Swift's enum coding writes them.</summary>
    internal static JsonObject Card(GlobalChatCard card)
    {
        var state = card.State switch
        {
            { Status: GlobalChatCardStatus.Answered, Choice: var choice } => Wrap("answered", new JsonObject { ["choice"] = choice ?? "" }),
            { Status: GlobalChatCardStatus.Failed, Failure: var failure } => Wrap("failed", Unlabeled(Camel((failure ?? GlobalChatCardFailure.NotWaiting).ToString()))),
            var other => Wrap(Camel(other.Status.ToString()), new JsonObject()),
        };
        JsonObject content;
        if (card.Ask is { } ask)
        {
            var node = new JsonObject
            {
                ["workspaceID"] = Uuid(ask.WorkspaceId), ["surfaceID"] = Uuid(ask.SurfaceId),
                ["workspaceTitle"] = ask.WorkspaceTitle, ["surfaceTitle"] = ask.SurfaceTitle,
                ["question"] = ask.Question, ["options"] = new JsonArray(ask.Options.Select(option => (JsonNode?)option).ToArray()),
            };
            if (ask.Provider is { } provider) node["provider"] = Camel(provider.ToString());
            content = Wrap("ask", Unlabeled(node));
        }
        else if (card.Ship is { } ship)
            content = Wrap("ship", Unlabeled(new JsonObject
            {
                ["workspaceID"] = Uuid(ship.WorkspaceId), ["surfaceID"] = Uuid(ship.SurfaceId), ["workspaceTitle"] = ship.WorkspaceTitle,
                ["number"] = ship.Number, ["label"] = ship.Label, ["headSHA"] = ship.HeadSha,
            }));
        else if (card.FollowUp is { } followUp) content = Wrap("followUp", Unlabeled(ActionNode(followUp)));
        else if (card.Task is { } task) content = Wrap("task", Unlabeled(TaskNode(task)));
        else content = new JsonObject();
        return new JsonObject { ["id"] = Uuid(card.Id), ["date"] = Date(card.Date), ["state"] = state, ["content"] = content };
    }

    private static JsonObject Message(GlobalChatMessage message)
    {
        var node = new JsonObject
        {
            ["id"] = Uuid(message.Id), ["role"] = Camel(message.Role.ToString()), ["text"] = message.Text, ["date"] = Date(message.Date),
        };
        if (message.Provider is { } provider) node["provider"] = Camel(provider.ToString());
        if (message.WorkspaceId is { } workspace) node["workspaceID"] = Uuid(workspace);
        if (message.SurfaceId is { } surface) node["surfaceID"] = Uuid(surface);
        return node;
    }

    private static JsonObject Workspace(GlobalChatWorkspace workspace)
    {
        var node = WorkspaceNode(workspace);
        if (workspace.ReadyPullRequest is { } ready)
        {
            var pullRequest = new JsonObject { ["number"] = ready.Number, ["label"] = ready.Label };
            if (ready.SurfaceId is { } surface) pullRequest["surfaceID"] = Uuid(surface);
            node["readyPullRequest"] = pullRequest;
        }
        return node;
    }

    private static JsonObject WorkspaceNode(GlobalChatWorkspace workspace) => new()
    {
        ["id"] = Uuid(workspace.Id),
        ["title"] = workspace.Title,
        ["surfaces"] = new JsonArray(workspace.Surfaces.Select(surface =>
        {
            var node = new JsonObject { ["id"] = Uuid(surface.Id), ["title"] = surface.Title };
            if (surface.Provider is { } provider) node["provider"] = Camel(provider.ToString());
            if (surface.Activity is { } activity) node["activity"] = Camel(activity.ToString());
            if (surface.Prompt is { } prompt)
            {
                node["prompt"] = new JsonObject { ["id"] = Uuid(prompt.Id), ["kind"] = Camel(prompt.Kind.ToString()), ["text"] = prompt.Text };
                if (prompt.OptionCount is { } options) node["prompt"]!["optionCount"] = options;
            }
            return (JsonNode?)node;
        }).ToArray()),
    };

    private static JsonObject Event(GlobalChatEvent value)
    {
        var node = new JsonObject
        {
            ["id"] = value.Id, ["kind"] = Camel(value.Kind.ToString()), ["date"] = Date(value.Date),
            ["workspaceID"] = Uuid(value.WorkspaceId), ["surfaceID"] = Uuid(value.SurfaceId),
            ["workspaceTitle"] = value.WorkspaceTitle, ["surfaceTitle"] = value.SurfaceTitle,
        };
        if (value.Text is { } text) node["text"] = text;
        return node;
    }

    /// <summary>Swift's default Date encoding: seconds since 2001-01-01 00:00 UTC.</summary>
    internal static double Date(DateTimeOffset date) => (date - ReferenceDate).TotalSeconds;

    internal static DateTimeOffset Date(double seconds) => ReferenceDate + TimeSpan.FromSeconds(seconds);

    /// <summary>Swift's UUID encoding: upper-case, hyphenated.</summary>
    internal static string Uuid(Guid id) => id.ToString("D").ToUpperInvariant();

    private static string Camel(string name) => char.ToLowerInvariant(name[0]) + name[1..];

    private static JsonObject Wrap(string name, JsonNode body) => new() { [name] = body };

    private static JsonObject Unlabeled(JsonNode value) => new() { ["_0"] = value };

    internal static byte[] Encode(JsonNode node) => Encoding.UTF8.GetBytes(node.ToJsonString());

    /// <summary>The pairing link the QR code holds (MobileChatPairingCode.url).</summary>
    internal static string PairingUrl(string ticket, string token, string hostName) =>
        $"programa-pair://pair?v=1&t={Uri.EscapeDataString(ticket)}&k={Uri.EscapeDataString(token)}&n={Uri.EscapeDataString(hostName)}";

    /// <summary>A phone's name as it may be kept: trimmed, at most 256 bytes, no control characters.</summary>
    internal static string? ValidDeviceName(string value)
    {
        var name = value.Trim();
        return name.Length == 0 || Encoding.UTF8.GetByteCount(name) > 256 || name.Any(char.IsControl) ? null : name;
    }

    /// <summary>Compares two pairing tokens in time that does not depend on where they differ.</summary>
    internal static bool SameToken(string expected, string offered) =>
        System.Security.Cryptography.CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(expected), Encoding.UTF8.GetBytes(offered));
}
