using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Programa;

/// <summary>The Global chat's records, as macOS's MobileChat/CompanionWire.swift: what the chat
/// screen (and later the paired iPhone) asks the controller and what it answers.</summary>
internal enum GlobalChatProvider { Codex, Claude }

internal enum GlobalChatPersona { Neutral, Kawaii, Overseer }

internal enum GlobalChatIssue { Disabled, Invalid, Busy, Stale, Unavailable, ProviderUnavailable, SignInRequired, Storage }

internal enum GlobalChatPromptKind { Question, Permission }

internal enum GlobalChatEventKind { NeedsInput, Working, Idle, Completed, Failed }

internal enum GlobalChatRole { User, Assistant, Activity }

internal enum GlobalChatActivity { Working, Blocked, Idle }

internal static class GlobalChatNames
{
    internal const string SettingsPersona = "persona", SettingsName = "name", SettingsEmoji = "emoji";
    internal const GlobalChatPersona DefaultPersona = GlobalChatPersona.Overseer;

    internal static string Title(this GlobalChatProvider provider) => provider == GlobalChatProvider.Codex ? "Codex" : "Claude Code";

    internal static string Raw(this GlobalChatProvider provider) => provider == GlobalChatProvider.Codex ? "codex" : "claude";

    internal static GlobalChatPersona? ParsePersona(string? raw) => raw switch
    {
        "neutral" => GlobalChatPersona.Neutral,
        "kawaii" => GlobalChatPersona.Kawaii,
        "overseer" => GlobalChatPersona.Overseer,
        _ => null,
    };

    internal static string Raw(this GlobalChatPersona persona) => persona switch
    {
        GlobalChatPersona.Neutral => "neutral",
        GlobalChatPersona.Kawaii => "kawaii",
        _ => "overseer",
    };

    /// <summary>The provider an agent hook or presence names: codex, or claude-code (claude).</summary>
    internal static GlobalChatProvider? ProviderFor(string? name) => name switch
    {
        "codex" => GlobalChatProvider.Codex,
        "claude-code" or "claude" => GlobalChatProvider.Claude,
        _ => null,
    };
}

/// <summary>The name and emoji the owner gives the Global chat (globalChat.name and globalChat.emoji):
/// whitespace runs collapse, the name keeps 24 characters and the emoji its first character.</summary>
internal sealed record GlobalChatIdentity
{
    internal const string DefaultName = "Ultra", DefaultEmoji = "🤖";
    internal const int MaximumNameLength = 24;
    internal static readonly GlobalChatIdentity Standard = new(null, null);

    public string Name { get; }
    public string Emoji { get; }

    [JsonConstructor]
    public GlobalChatIdentity(string? name, string? emoji)
    {
        var words = string.Join(' ', (name ?? "").Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        Name = words.Length == 0 ? DefaultName : Prefix(words, MaximumNameLength);
        var trimmed = (emoji ?? "").Trim();
        Emoji = trimmed.Length == 0 ? DefaultEmoji : Prefix(trimmed, 1);
    }

    /// <summary>The first <paramref name="count"/> user-perceived characters, as Swift counts them.</summary>
    private static string Prefix(string text, int count)
    {
        var enumerator = System.Globalization.StringInfo.GetTextElementEnumerator(text);
        var builder = new StringBuilder();
        for (var taken = 0; taken < count && enumerator.MoveNext(); taken++) builder.Append(enumerator.GetTextElement());
        return builder.ToString();
    }
}

internal sealed record GlobalChatTerminal(Guid WorkspaceId, Guid SurfaceId, string Title, string Text);

/// <summary>An agent's open question or approval. <see cref="OptionCount"/> is how many numbered options a question
/// has, when Programa could tell.</summary>
internal sealed record GlobalChatPrompt(Guid Id, GlobalChatPromptKind Kind, string Text, int? OptionCount = null);

internal sealed record GlobalChatSurface(Guid Id, string Title, GlobalChatProvider? Provider, GlobalChatActivity? Activity, GlobalChatPrompt? Prompt);

/// <summary>An open pull request whose checks passed, and the terminal it belongs to.</summary>
internal sealed record GlobalChatPullRequest(int Number, string Label, Guid? SurfaceId);

internal sealed record GlobalChatWorkspace(Guid Id, string Title, IReadOnlyList<GlobalChatSurface> Surfaces, GlobalChatPullRequest? ReadyPullRequest = null);

/// <summary>A message for one agent's terminal. <see cref="UsageLimit"/> is set on an offer to resume an agent that
/// stopped at its usage limit.</summary>
internal sealed record GlobalChatAction(Guid Id, Guid WorkspaceId, Guid SurfaceId, string WorkspaceTitle, string SurfaceTitle, string Text,
    GlobalChatUsageLimit? UsageLimit = null);

internal sealed record GlobalChatEvent(long Id, GlobalChatEventKind Kind, DateTimeOffset Date, Guid WorkspaceId, Guid SurfaceId, string WorkspaceTitle, string SurfaceTitle, string? Text);

internal sealed record GlobalChatMessage(Guid Id, GlobalChatRole Role, string Text, DateTimeOffset Date,
    GlobalChatProvider? Provider = null, Guid? WorkspaceId = null, Guid? SurfaceId = null);

internal sealed record GlobalChatSnapshot(
    IReadOnlyList<GlobalChatMessage> Messages, bool HasEarlier, IReadOnlyList<GlobalChatWorkspace> Workspaces,
    IReadOnlyList<GlobalChatEvent> Events, long SeenThrough, GlobalChatProvider Provider, Guid ProviderRevision,
    GlobalChatPersona Persona, GlobalChatIdentity Identity, bool Busy, GlobalChatAction? PendingAction, GlobalChatIssue? Issue)
{
    /// <summary>The owner message whose turn Stop can end; null while idle, during an import, and once Stop was pressed.</summary>
    internal Guid? RunningTurn { get; init; }
    /// <summary>The last message Clear hid; a screen that sees it change drops the earlier pages it loaded.</summary>
    internal Guid? ClearedThrough { get; init; }
    /// <summary>The task the last turn proposed, until the owner starts or cancels it.</summary>
    internal GlobalChatTaskProposal? PendingTask { get; init; }
    /// <summary>Agents' ask cards, live and settled, then the open follow-up and task cards, in date order.</summary>
    internal IReadOnlyList<GlobalChatCard> Cards { get; init; } = [];
    /// <summary>Whether the paired phone may type into live terminals.</summary>
    internal bool AllowsTerminalControl { get; init; }
    internal bool SupportsDirectTaskLaunch { get; init; } = true;
    /// <summary>Ship cards whose GitHub check is running; their Ship button waits.</summary>
    internal IReadOnlyList<Guid> Shipping { get; init; } = [];
    /// <summary>Agents stopped at their usage limit, each offered or scheduled to resume.</summary>
    internal IReadOnlyList<GlobalChatAction> UsageLimits { get; init; } = [];
}

/// <summary>What the chat screen asks the controller (macOS GlobalChatRequest).</summary>
internal abstract record GlobalChatRequest
{
    internal sealed record Snapshot : GlobalChatRequest;
    internal sealed record History(Guid Before) : GlobalChatRequest;
    internal sealed record Send(Guid Id, string Text, Guid? WorkspaceId, Guid ProviderRevision) : GlobalChatRequest;
    internal sealed record SwitchProvider(Guid Id, GlobalChatProvider Provider, string Handoff, Guid ProviderRevision) : GlobalChatRequest;
    internal sealed record MarkSeen(long Through) : GlobalChatRequest;
    internal sealed record Terminal(Guid WorkspaceId, Guid SurfaceId) : GlobalChatRequest;
    internal sealed record Deliver(Guid ActionId) : GlobalChatRequest;
    internal sealed record Dismiss(Guid ActionId) : GlobalChatRequest;
    internal sealed record Answer(Guid PromptId, bool Allow) : GlobalChatRequest;
    /// <summary>Ends the running turn <paramref name="TurnId"/> without a reply.</summary>
    internal sealed record Stop(Guid TurnId) : GlobalChatRequest;
    /// <summary>Hides the conversation so far without ending it; once per <paramref name="Id"/>.</summary>
    internal sealed record Clear(Guid Id) : GlobalChatRequest;
    /// <summary>Starts the proposed task <paramref name="ActionId"/>, only if it still runs in <paramref name="Source"/>.</summary>
    internal sealed record StartTask(Guid ActionId, GlobalChatTaskSource Source) : GlobalChatRequest;
    /// <summary>Answers the ask card <paramref name="CardId"/> with its option at <paramref name="Option"/>.</summary>
    internal sealed record Choose(Guid CardId, int Option) : GlobalChatRequest;
    /// <summary>Picks option <paramref name="Number"/> (1 to 9) in the question menu of prompt <paramref name="PromptId"/>.</summary>
    internal sealed record Pick(Guid PromptId, int Number) : GlobalChatRequest;
    /// <summary>Types <paramref name="Text"/> and/or presses <paramref name="Key"/> (enter, escape or ctrl-c) in a terminal
    /// whose agent waits for an answer; with <paramref name="PromptId"/>, only while that prompt shows.</summary>
    internal sealed record Input(Guid WorkspaceId, Guid SurfaceId, string? Text, string? Key, Guid? PromptId) : GlobalChatRequest;
    /// <summary>Starts a task in a Task Access repository straight from the phone, with no Ultra turn; once per <paramref name="Id"/>.</summary>
    /// <summary>One terminal's uncommitted changes, read-only.</summary>
    internal sealed record Diff(Guid WorkspaceId, Guid SurfaceId) : GlobalChatRequest;
    /// <summary>A review comment on new-file lines of the diff, the Review panel's own.</summary>
    internal sealed record ReviewComment(Guid WorkspaceId, Guid SurfaceId, string FilePath, int StartLine, int EndLine, string Text, string? Worktree = null) : GlobalChatRequest;
    internal sealed record ReviewRemoveComment(Guid WorkspaceId, Guid SurfaceId, Guid CommentId, string? Worktree = null) : GlobalChatRequest;
    /// <summary>Sends every pending review comment to the agent as one message.</summary>
    internal sealed record ReviewSend(Guid WorkspaceId, Guid SurfaceId, string? Worktree = null) : GlobalChatRequest;
    /// <summary>Asks the agent to fix one changed file, with the owner's comments on it.</summary>
    internal sealed record AskToFix(Guid WorkspaceId, Guid SurfaceId, string FilePath, string? Worktree = null) : GlobalChatRequest;
    /// <summary>Restores one tracked file to the last commit, only while it still has the changes <paramref name="Revision"/> names.</summary>
    internal sealed record RevertFile(Guid WorkspaceId, Guid SurfaceId, string FilePath, string Revision, string? Worktree = null) : GlobalChatRequest;
    internal sealed record LaunchTask(Guid Id, Guid RepositoryId, string Title, string Prompt, GlobalChatProvider? Provider) : GlobalChatRequest;
    /// <summary>Types into one terminal from the phone's live view (macOS terminalInput), once per id, only while the
    /// owner permits terminal typing.</summary>
    internal sealed record TerminalInput(Guid WorkspaceId, Guid SurfaceId, LiveTerminalInput Typed, Guid Id) : GlobalChatRequest;
}

/// <summary>What the controller answers (macOS GlobalChatResponse).</summary>
internal abstract record GlobalChatResponse
{
    internal sealed record Snapshot(GlobalChatSnapshot Value) : GlobalChatResponse;
    internal sealed record Messages(IReadOnlyList<GlobalChatMessage> Value) : GlobalChatResponse;
    internal sealed record Terminal(GlobalChatTerminal Value) : GlobalChatResponse;
    internal sealed record Diff(GlobalChatDiff Value) : GlobalChatResponse;
    internal sealed record Failure(GlobalChatIssue Issue) : GlobalChatResponse;
    /// <summary>A live terminal frame: the answer to a terminal input (a heartbeat) and each tick of a live view.</summary>
    internal sealed record LiveTerminal(LiveTerminalFrame Value) : GlobalChatResponse;
}

/// <summary>Workspace and surface ids as the Global chat names them. macOS ids are UUIDs; Windows ids
/// are `workspace-&lt;32 hex&gt;`, so the hex is the UUID, and any other id gets a stable one from its hash.</summary>
internal static class GlobalIds
{
    internal static Guid For(string id)
    {
        var dash = id.LastIndexOf('-');
        if (dash >= 0 && Guid.TryParseExact(id[(dash + 1)..], "N", out var parsed)) return parsed;
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(id));
        return new Guid(hash.AsSpan(0, 16));
    }
}

/// <summary>Text bounded to a byte count without splitting a character.</summary>
internal static class Utf8Text
{
    internal static int Bytes(string text) => Encoding.UTF8.GetByteCount(text);

    /// <summary>The end of the text that fits in <paramref name="bytes"/>.</summary>
    internal static string Suffix(string text, int bytes)
    {
        if (Encoding.UTF8.GetByteCount(text) <= bytes) return text;
        var runes = text.EnumerateRunes().ToList();
        var used = 0;
        var start = runes.Count;
        while (start > 0 && used + runes[start - 1].Utf8SequenceLength <= bytes) used += runes[--start].Utf8SequenceLength;
        return string.Concat(runes.Skip(start).Select(rune => rune.ToString()));
    }

    internal static string Bounded(string text, int bytes)
    {
        if (Encoding.UTF8.GetByteCount(text) <= bytes) return text;
        var used = 0;
        var builder = new StringBuilder();
        foreach (var rune in text.EnumerateRunes())
        {
            used += rune.Utf8SequenceLength;
            if (used > bytes) break;
            builder.Append(rune.ToString());
        }
        return builder.ToString();
    }
}

/// <summary>Text an agent's terminal may be sent as a follow-up (macOS GlobalWorkspaceAccess.acceptsFollowUp): up to 4 KiB,
/// no slash command or shell escape, no control character but a line break.</summary>
internal static class GlobalChatFollowUp
{
    internal static bool Accepts(string text)
    {
        var input = text.Trim();
        return input.Length > 0 && Utf8Text.Bytes(input) <= 4 * 1024 && !input.StartsWith('/') && !input.StartsWith('!')
            && !input.Any(c => char.IsControl(c) && c != '\n');
    }
}

internal static class GlobalChatJson
{
    internal static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) },
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };
}

/// <summary>A localized string with its English fallback, for code that also runs where the app's
/// resources are not loaded (the unit tests).</summary>
internal static class GlobalChatText
{
    internal static string Get(string key, string fallback)
    {
        try { return Localizer.Get(key) is { Length: > 0 } text ? text : fallback; }
        catch (Exception) { return fallback; }
    }
}

/// <summary>What needs the owner right now, as macOS's GlobalChatNeedsYou: terminals waiting on an answer, and
/// workspaces whose pull request passed its checks while none of their agents is waiting or working. Agents that
/// are only working stay out of it, since they need nothing yet.</summary>
internal static class GlobalChatNeedsYou
{
    internal enum Kind { Waiting, Ready }

    /// <summary>Detail is the terminal's title when its workspace has several, or the pull request ("PR #12").</summary>
    internal sealed record Item(string Id, Kind Kind, Guid WorkspaceId, Guid? SurfaceId, Guid? PromptId, string Title, string? Detail);

    /// <summary>The waiting items, then the ready ones; a kind with none is left out.</summary>
    internal static List<(Kind Kind, List<Item> Items)> Groups(IEnumerable<GlobalChatWorkspace> workspaces)
    {
        var waiting = new List<Item>();
        var ready = new List<Item>();
        foreach (var workspace in workspaces)
        {
            var busy = false;
            foreach (var surface in workspace.Surfaces)
            {
                if (surface.Prompt is not null || surface.Activity == GlobalChatActivity.Blocked)
                {
                    waiting.Add(new Item($"{workspace.Id}/{surface.Id}", Kind.Waiting, workspace.Id, surface.Id, surface.Prompt?.Id,
                        workspace.Title, workspace.Surfaces.Count > 1 ? surface.Title : null));
                    busy = true;
                }
                else if (surface.Activity == GlobalChatActivity.Working) busy = true;
            }
            if (!busy && workspace.ReadyPullRequest is { } pullRequest)
                ready.Add(new Item(workspace.Id.ToString(), Kind.Ready, workspace.Id, pullRequest.SurfaceId ?? workspace.Surfaces.FirstOrDefault()?.Id, null,
                    workspace.Title, $"{pullRequest.Label} #{pullRequest.Number}"));
        }
        return new[] { (Kind.Waiting, waiting), (Kind.Ready, ready) }.Where(group => group.Item2.Count > 0).ToList();
    }
}

/// <summary>What the phone types into a terminal from its live view (MobileChat/LiveTerminalWire.swift). Never a raw
/// key name: each case maps to keys here.</summary>
internal abstract record LiveTerminalInput
{
    internal const int MaximumTextBytes = 4 * 1024;
    internal const int MaximumPasteBytes = 6 * 1024;

    /// <summary>Typed text; line breaks and tabs act as Return and Tab, like surface.send_text.</summary>
    internal sealed record Text(string Value) : LiveTerminalInput;
    /// <summary>One paste; the terminal decides how its newlines arrive, like surface.send_paste.</summary>
    internal sealed record Paste(string Value) : LiveTerminalInput;
    internal sealed record Key(LiveTerminalKey Value) : LiveTerminalInput;
    /// <summary>Ctrl plus one letter, a to z.</summary>
    internal sealed record Control(string Letter) : LiveTerminalInput;

    /// <summary>Whether the input may be delivered: bounded, and a control names one ASCII letter.</summary>
    internal bool IsAcceptable => this switch
    {
        Text text => text.Value.Length > 0 && Utf8Text.Bytes(text.Value) <= MaximumTextBytes,
        Paste paste => paste.Value.Length > 0 && Utf8Text.Bytes(paste.Value) <= MaximumPasteBytes,
        Key => true,
        Control control => control.Letter.Length == 1 && control.Letter[0] is >= 'a' and <= 'z',
        _ => false,
    };
}

internal enum LiveTerminalKey { Enter, Tab, Escape, Backspace, Up, Down, Left, Right, CtrlC, CtrlD }

/// <summary>One frame of a live terminal stream (LiveTerminalFrame).</summary>
internal abstract record LiveTerminalFrame
{
    /// <summary>The visible screen; sent first, then only when it changed.</summary>
    internal sealed record Screen(LiveTerminalScreen Value) : LiveTerminalFrame;
    /// <summary>Proves the stream is up while the screen is unchanged.</summary>
    internal sealed record Heartbeat : LiveTerminalFrame;
    /// <summary>The stream is over; nothing follows.</summary>
    internal sealed record End(LiveTerminalEnd Reason) : LiveTerminalFrame;
}

/// <summary>A terminal's visible rows as plain text, with the terminal the stream resolved, and the same rows with
/// their colors when the terminal could give them.</summary>
internal sealed record LiveTerminalScreen(Guid SurfaceId, string Title, string Text, int? Columns, int? Rows, LiveTerminalStyledScreen? Styled = null);

internal enum LiveTerminalEnd { Unavailable, AuthPrompt }
