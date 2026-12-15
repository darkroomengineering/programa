using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Programa;

/// <summary>A persisted <see cref="GlobalChatCard"/> and the agent session and repository its owner needs to reconcile it
/// after a restart (macOS GlobalChatPersistedCard).</summary>
internal sealed record GlobalChatPersistedCard(GlobalChatCard Card, string? Session = null, string? RepoSlug = null);

/// <summary>A scheduled usage-limit resume, so a future one can be armed again after a restart and an expired or
/// orphaned one pruned (macOS GlobalChatPersistedUsageLimitResume).</summary>
internal sealed record GlobalChatPersistedUsageLimitResume(Guid WorkspaceId, Guid SurfaceId, GlobalChatAction Action, DateTimeOffset ResumeAt,
    GlobalChatProvider Provider, string Notice, string? Session = null);

/// <summary>The file's contents (macOS GlobalChatPendingState).</summary>
internal sealed record GlobalChatPendingState(int Version, DateTimeOffset UpdatedAt, List<GlobalChatPersistedCard> Cards, List<GlobalChatPersistedUsageLimitResume> UsageLimits)
{
    internal const int CurrentVersion = 1;
}

/// <summary>Ultra's pending and recent cards and scheduled usage-limit resumes, kept across restarts in
/// <c>ultron-pending-state.json</c> beside the other app state (a development build's own file, as the session's is),
/// readable by the current user alone and replaced atomically (macOS GlobalChatPendingStateStore). Cards and resumes
/// of private workspaces are never kept, 128 cards and 32 resumes at most, and the file 512 KB at most. Terminal text
/// is stripped of escape and control characters, cut to a size and scrubbed of credentials before it is written.
/// Several owners share the file, each saving only its own cards.</summary>
internal sealed class GlobalChatPendingStateStore
{
    internal const int DefaultMaxCards = 128, DefaultMaxUsageLimits = 32, MaximumFileBytes = 512 * 1024;

    internal static string DefaultPath { get; } = Path.Combine(BuildIdentity.DataDirectory, $"ultron-pending-state{BuildIdentity.DevSuffix}.json");

    private static readonly Lazy<GlobalChatPendingStateStore> Instance = new(() => new GlobalChatPendingStateStore(DefaultPath));

    /// <summary>The app's one store.</summary>
    internal static GlobalChatPendingStateStore Shared => Instance.Value;

    private readonly object _lock = new();
    private readonly string _path;
    private readonly int _maxCards, _maxUsageLimits;
    private List<GlobalChatPersistedCard> _cards = [];
    private List<GlobalChatPersistedUsageLimitResume> _usageLimits = [];
    private DateTimeOffset _updatedAt = DateTimeOffset.UtcNow;
    private byte[]? _lastPersisted;

    internal GlobalChatPendingStateStore(string path, int maxCards = DefaultMaxCards, int maxUsageLimits = DefaultMaxUsageLimits)
    {
        _path = path;
        _maxCards = Math.Max(1, maxCards);
        _maxUsageLimits = Math.Max(1, maxUsageLimits);
        lock (_lock) Load();
    }

    internal IReadOnlyList<GlobalChatPersistedCard> LoadCards()
    {
        lock (_lock) return [.. _cards];
    }

    internal IReadOnlyList<GlobalChatPersistedUsageLimitResume> LoadUsageLimits()
    {
        lock (_lock) return [.. _usageLimits];
    }

    /// <summary>Keeps <paramref name="cards"/> in place of the stored cards <paramref name="owns"/> claims, leaving the
    /// others as they are, minus any in a workspace <paramref name="isPrivateWorkspace"/> names.</summary>
    internal void SaveCards(IEnumerable<GlobalChatPersistedCard> cards, Func<GlobalChatCard, bool> owns, Func<Guid, bool>? isPrivateWorkspace = null)
    {
        lock (_lock)
        {
            var kept = _cards.Where(entry => !owns(entry.Card));
            var added = cards.Where(entry => entry.Card.Target is not { } target || isPrivateWorkspace?.Invoke(target.WorkspaceId) != true).Select(Scrubbed);
            _cards = Normalize([.. kept.Concat(added).OrderBy(entry => entry.Card.Date)]);
            PersistIfChanged();
        }
    }

    internal void SaveUsageLimits(IEnumerable<GlobalChatPersistedUsageLimitResume> usageLimits, Func<Guid, bool>? isPrivateWorkspace = null)
    {
        lock (_lock)
        {
            _usageLimits = NormalizeUsageLimits([.. usageLimits.Where(resume => isPrivateWorkspace?.Invoke(resume.WorkspaceId) != true).Select(Scrubbed)]);
            PersistIfChanged();
        }
    }

    /// <summary>Forgets every card and resume of a workspace.</summary>
    internal void PurgeWorkspace(Guid workspaceId)
    {
        lock (_lock)
        {
            var removed = _cards.RemoveAll(entry => entry.Card.Target?.WorkspaceId == workspaceId) + _usageLimits.RemoveAll(resume => resume.WorkspaceId == workspaceId);
            if (removed > 0) PersistIfChanged();
        }
    }

    // MARK: Persistence

    private void Load()
    {
        try
        {
            var info = new FileInfo(_path);
            if (!info.Exists || info.LinkTarget is not null || info.Length is <= 0 or > MaximumFileBytes) return;
            var state = JsonSerializer.Deserialize<GlobalChatPendingState>(File.ReadAllBytes(_path), GlobalChatJson.Options);
            if (state is null) return;
            _updatedAt = state.UpdatedAt;
            _cards = Normalize([.. (state.Cards ?? []).Select(Scrubbed)]);
            _usageLimits = NormalizeUsageLimits([.. (state.UsageLimits ?? []).Select(Scrubbed)]);
            _lastPersisted = Encode();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or NotSupportedException or ArgumentException or NullReferenceException)
        {
            // A damaged or unreadable file starts empty; the next save replaces it.
            _cards = [];
            _usageLimits = [];
        }
    }

    /// <summary>The cards and resumes alone, so a save that changes nothing writes nothing.</summary>
    private byte[] Encode() => JsonSerializer.SerializeToUtf8Bytes(
        new GlobalChatPendingState(GlobalChatPendingState.CurrentVersion, default, _cards, _usageLimits), GlobalChatJson.Options);

    private void PersistIfChanged()
    {
        var payload = Encode();
        if (_lastPersisted is not null && payload.AsSpan().SequenceEqual(_lastPersisted)) return;
        _updatedAt = DateTimeOffset.UtcNow;
        try
        {
            var data = JsonSerializer.SerializeToUtf8Bytes(
                new GlobalChatPendingState(GlobalChatPendingState.CurrentVersion, _updatedAt, _cards, _usageLimits), GlobalChatJson.Options);
            if (data.Length > MaximumFileBytes) return;
            OwnerOnlyFile.WriteAtomically(_path, data);
            _lastPersisted = payload;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or NotSupportedException)
        {
            // Durable attention must never disrupt interactive handling.
        }
    }

    // MARK: Normalization

    /// <summary>One entry per card id, the latest winning; past the cap the oldest settled cards go first, so open ones
    /// survive.</summary>
    private List<GlobalChatPersistedCard> Normalize(List<GlobalChatPersistedCard> input)
    {
        var seen = new HashSet<Guid>();
        var normalized = new List<GlobalChatPersistedCard>();
        for (var index = input.Count - 1; index >= 0; index--)
            if (seen.Add(input[index].Card.Id)) normalized.Add(input[index]);
        normalized.Reverse();
        while (normalized.Count > _maxCards && normalized.FindIndex(entry => !entry.Card.State.IsPending) is var settled and >= 0) normalized.RemoveAt(settled);
        return normalized.Count > _maxCards ? normalized[^_maxCards..] : normalized;
    }

    private List<GlobalChatPersistedUsageLimitResume> NormalizeUsageLimits(List<GlobalChatPersistedUsageLimitResume> input)
    {
        var seen = new HashSet<Guid>();
        var normalized = new List<GlobalChatPersistedUsageLimitResume>();
        for (var index = input.Count - 1; index >= 0; index--)
            if (seen.Add(input[index].Action.Id)) normalized.Add(input[index]);
        normalized.Reverse();
        return normalized.Count > _maxUsageLimits ? normalized[^_maxUsageLimits..] : normalized;
    }

    // MARK: Scrubbing

    private static GlobalChatPersistedCard Scrubbed(GlobalChatPersistedCard entry)
    {
        var card = entry.Card;
        card = card with
        {
            FollowUp = card.FollowUp is { } action ? Scrubbed(action, 4096) : null,
            Task = card.Task is { } task ? task with
            {
                RepositoryName = ScrubSensitiveText(task.RepositoryName, 256),
                Title = ScrubSensitiveText(task.Title, 256),
                Prompt = ScrubSensitiveText(task.Prompt, 4096),
            } : null,
            Ship = card.Ship is { } ship ? ship with
            {
                WorkspaceTitle = ScrubSensitiveText(ship.WorkspaceTitle, 256),
                Label = ScrubSensitiveText(ship.Label, 128),
            } : null,
            Ask = card.Ask is { } ask ? ask with
            {
                WorkspaceTitle = ScrubSensitiveText(ask.WorkspaceTitle, 256),
                SurfaceTitle = ScrubSensitiveText(ask.SurfaceTitle, 256),
                Question = ScrubSensitiveText(ask.Question, GlobalChatAsks.MaximumQuestionBytes),
                Options = [.. ask.Options.Select(option => ScrubSensitiveText(option, GlobalChatAsks.MaximumOptionBytes))],
            } : null,
        };
        return entry with { Card = card };
    }

    private static GlobalChatPersistedUsageLimitResume Scrubbed(GlobalChatPersistedUsageLimitResume resume)
    {
        var notice = ScrubSensitiveText(resume.Notice, 512);
        var action = Scrubbed(resume.Action, 256);
        action = action with
        {
            UsageLimit = new GlobalChatUsageLimit(action.UsageLimit?.ResetsAt, resume.Provider, action.UsageLimit?.Notice ?? Utf8Text.Bounded(notice, 300), resume.ResumeAt),
        };
        return resume with { Action = action, Notice = notice };
    }

    private static GlobalChatAction Scrubbed(GlobalChatAction action, int maximumTextBytes) => action with
    {
        WorkspaceTitle = ScrubSensitiveText(action.WorkspaceTitle, 256),
        SurfaceTitle = ScrubSensitiveText(action.SurfaceTitle, 256),
        Text = ScrubSensitiveText(action.Text, maximumTextBytes),
        UsageLimit = action.UsageLimit is { } limit ? limit with { Notice = ScrubSensitiveText(limit.Notice, 300) } : null,
    };

    private static readonly (Regex Pattern, string Template)[] RedactionRules = [.. new (string, string)[]
    {
        // PEM private keys
        (@"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----", "[REDACTED_PRIVATE_KEY]"),
        // Bearer and Basic authorization tokens
        (@"(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{16,}", "$1 [REDACTED]"),
        // Provider and platform API keys and tokens
        (@"\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{16,}\b", "[REDACTED]"),
        (@"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b", "[REDACTED]"),
        (@"\bxox[baprs]-[A-Za-z0-9-]{10,}\b", "[REDACTED]"),
        (@"\bAKIA[0-9A-Z]{16}\b", "[REDACTED]"),
        // Inline credentials in URLs (scheme://user:pass@host)
        (@"\b([a-zA-Z][a-zA-Z0-9+.-]*://[^/\s:@]+:)[^/\s@]+@", "$1[REDACTED]@"),
        // Environment and config secret assignments (API_KEY=..., TOKEN: ..., PASSWORD=...)
        (@"(?i)\b([A-Z0-9_]*(?:API_KEY|SECRET_KEY|ACCESS_TOKEN|AUTH_TOKEN|REFRESH_TOKEN|PRIVATE_KEY|SECRET|PASSWORD|PASSWD))\s*([=:])\s*['""]?([^\s'""`]{8,})['""]?", "$1$2[REDACTED]"),
    }.Select(rule => (new Regex(rule.Item1, RegexOptions.CultureInvariant), rule.Item2))];

    /// <summary>Strips escape sequences and control characters, scrubs credential patterns from terminal text and cuts it
    /// to <paramref name="maxBytes"/> of UTF-8, with an ellipsis when it was cut.</summary>
    internal static string ScrubSensitiveText(string raw, int maxBytes)
    {
        if (raw.Length == 0 || maxBytes <= 0) return "";
        var cleaned = new StringBuilder(raw.Length);
        foreach (var rune in StripAnsi(raw).EnumerateRunes())
        {
            var value = rune.Value;
            if (value is (< 0x20 and not '\n' and not '\t') or 0x7F or (>= 0x80 and <= 0x9F)) continue;
            cleaned.Append(rune.ToString());
        }
        var result = cleaned.ToString();
        foreach (var (pattern, template) in RedactionRules) result = pattern.Replace(result, template);
        if (Encoding.UTF8.GetByteCount(result) <= maxBytes) return result;
        const string Ellipsis = "…";
        var limit = Math.Max(0, maxBytes - Encoding.UTF8.GetByteCount(Ellipsis));
        var truncated = new StringBuilder();
        var used = 0;
        for (var elements = StringInfo.GetTextElementEnumerator(result); elements.MoveNext();)
        {
            var element = (string)elements.Current;
            var size = Encoding.UTF8.GetByteCount(element);
            if (used + size > limit) break;
            truncated.Append(element);
            used += size;
        }
        return limit > 0 ? truncated + Ellipsis : truncated.ToString();
    }

    /// <summary>Removes CSI sequences (ESC [ … final byte) and OSC sequences (ESC ] … BEL or ESC \), and any other ESC with
    /// the character after it.</summary>
    private static string StripAnsi(string text)
    {
        if (!text.Contains('\u001B')) return text;
        var output = new StringBuilder(text.Length);
        var runes = text.EnumerateRunes().Select(rune => rune.Value).ToArray();
        for (var index = 0; index < runes.Length;)
        {
            if (runes[index] != 0x1B)
            {
                output.Append(char.ConvertFromUtf32(runes[index++]));
                continue;
            }
            if (++index >= runes.Length) break;
            var next = runes[index];
            if (next == '[')
            {
                for (index++; index < runes.Length;)
                {
                    var value = runes[index++];
                    if (value is >= 0x40 and <= 0x7E) break;
                }
            }
            else if (next == ']')
            {
                for (index++; index < runes.Length;)
                {
                    if (runes[index] == 0x07)
                    {
                        index++;
                        break;
                    }
                    if (runes[index] == 0x1B && index + 1 < runes.Length && runes[index + 1] == '\\')
                    {
                        index += 2;
                        break;
                    }
                    index++;
                }
            }
            else index++;
        }
        return output.ToString();
    }
}
