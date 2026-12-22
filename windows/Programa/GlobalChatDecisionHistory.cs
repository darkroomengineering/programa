using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Programa;

internal enum GlobalChatDecisionKind { Prompt, Ask, FollowUp, Task, Ship, UsageLimit }

/// <summary>Who settled a decision. Desktop is the app's own buttons, which `gate.resolve` may not claim.</summary>
internal enum GlobalChatDecisionResolver { Companion, Terminal, Autopilot, System, Desktop }

/// <summary>Durable record of a resolved decision, as macOS's GlobalChatResolvedDecision (MobileChat/CompanionWire.swift).</summary>
internal sealed record GlobalChatResolvedDecision(Guid Id, GlobalChatDecisionKind Kind, Guid? WorkspaceId, Guid? SurfaceId, string WorkspaceTitle,
    string? SurfaceTitle, string Summary, string Outcome, GlobalChatDecisionResolver ResolvedBy, DateTimeOffset ResolvedAt);

internal static class GlobalChatDecisionNames
{
    internal static string Raw(this GlobalChatDecisionResolver resolver) => resolver switch
    {
        GlobalChatDecisionResolver.Companion => "companion",
        GlobalChatDecisionResolver.Terminal => "terminal",
        GlobalChatDecisionResolver.Autopilot => "autopilot",
        GlobalChatDecisionResolver.Desktop => "desktop",
        _ => "system",
    };

    internal static GlobalChatDecisionResolver? ParseResolver(string? raw) => raw switch
    {
        "companion" => GlobalChatDecisionResolver.Companion,
        "terminal" => GlobalChatDecisionResolver.Terminal,
        "autopilot" => GlobalChatDecisionResolver.Autopilot,
        "system" => GlobalChatDecisionResolver.System,
        "desktop" => GlobalChatDecisionResolver.Desktop,
        _ => null,
    };

    internal static string Raw(this GlobalChatDecisionKind kind) => kind switch
    {
        GlobalChatDecisionKind.Prompt => "prompt",
        GlobalChatDecisionKind.Ask => "ask",
        GlobalChatDecisionKind.FollowUp => "followUp",
        GlobalChatDecisionKind.Task => "task",
        GlobalChatDecisionKind.Ship => "ship",
        _ => "usageLimit",
    };

    internal static GlobalChatDecisionKind? ParseKind(string? raw) => raw switch
    {
        "prompt" => GlobalChatDecisionKind.Prompt,
        "ask" => GlobalChatDecisionKind.Ask,
        "followUp" => GlobalChatDecisionKind.FollowUp,
        "task" => GlobalChatDecisionKind.Task,
        "ship" => GlobalChatDecisionKind.Ship,
        "usageLimit" => GlobalChatDecisionKind.UsageLimit,
        _ => null,
    };
}

/// <summary>What the stores that keep JSON under %LOCALAPPDATA%\Programa share: whole-second ISO 8601 dates (macOS's
/// .iso8601 strategy) and an all-or-nothing write that never leaves a half-written file behind.</summary>
internal static class PersistedJson
{
    internal static readonly JsonSerializerOptions Options = new() { DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull };

    private const string DateFormat = "yyyy-MM-dd'T'HH:mm:ssK";

    internal static string Iso(DateTimeOffset date) => date.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);

    /// <summary>A date as "2026-12-15T09:30:00Z" or with an offset; fractions of a second are refused, as macOS's internet date format does.</summary>
    internal static DateTimeOffset? ParseIso(string? text) =>
        DateTimeOffset.TryParseExact(text, DateFormat, CultureInfo.InvariantCulture, DateTimeStyles.None, out var date) ? date.ToUniversalTime() : null;

    /// <summary>The file's bytes, or null when there is none or it cannot be read.</summary>
    internal static byte[]? Read(string path)
    {
        try { return File.Exists(path) ? File.ReadAllBytes(path) : null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>Writes a new file beside the target, flushes it to disk, then moves it over the target. False when it could
    /// not: these records must never disturb the work that produced them. The folder is the user's own profile data.</summary>
    internal static bool Write(string path, byte[] bytes)
    {
        string? staged = null;
        try
        {
            var directory = Path.GetDirectoryName(path)!;
            Directory.CreateDirectory(directory);
            staged = Path.Combine(directory, $".{Path.GetFileName(path)}.{Guid.NewGuid():N}.tmp");
            using (var stream = new FileStream(staged, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                stream.Write(bytes);
                stream.Flush(true);
            }
            File.Move(staged, path, overwrite: true);
            staged = null;
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
        finally
        {
            if (staged is not null) try { File.Delete(staged); } catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }
}

/// <summary>Resolved Ultra decisions (prompts, cards, usage limits) in ultron-decisions.json beside the app's other state, newest
/// first and 100 at most, as macOS's GlobalChatDecisionHistoryStore, with the same file shape. Runs on the UI thread.</summary>
internal sealed class GlobalChatDecisionHistoryStore
{
    private sealed class Wire
    {
        [JsonPropertyName("id")] public string? Id { get; set; }
        [JsonPropertyName("kind")] public string? Kind { get; set; }
        [JsonPropertyName("workspaceID")] public string? WorkspaceId { get; set; }
        [JsonPropertyName("surfaceID")] public string? SurfaceId { get; set; }
        [JsonPropertyName("workspaceTitle")] public string? WorkspaceTitle { get; set; }
        [JsonPropertyName("surfaceTitle")] public string? SurfaceTitle { get; set; }
        [JsonPropertyName("summary")] public string? Summary { get; set; }
        [JsonPropertyName("outcome")] public string? Outcome { get; set; }
        [JsonPropertyName("resolvedBy")] public string? ResolvedBy { get; set; }
        [JsonPropertyName("resolvedAt")] public string? ResolvedAt { get; set; }
    }

    private readonly string _path;
    private readonly int _maximum;
    private List<GlobalChatResolvedDecision> _entries = [];

    internal GlobalChatDecisionHistoryStore(string path, int maximumEntries = 100)
    {
        _path = path;
        _maximum = Math.Max(1, maximumEntries);
        Load();
    }

    internal void Record(GlobalChatResolvedDecision decision)
    {
        _entries.RemoveAll(entry => entry.Id == decision.Id);
        _entries.Insert(0, decision);
        _entries = [.. _entries.OrderByDescending(entry => entry.ResolvedAt).Take(_maximum)];
        Persist();
    }

    internal void Remove(Guid id)
    {
        if (_entries.RemoveAll(entry => entry.Id == id) > 0) Persist();
    }

    internal IReadOnlyList<GlobalChatResolvedDecision> Recent(int limit = 30) => limit > 0 ? [.. _entries.Take(limit)] : [];

    private void Load()
    {
        if (PersistedJson.Read(_path) is not { } bytes) return;
        try
        {
            var decoded = (JsonSerializer.Deserialize<List<Wire>>(bytes, PersistedJson.Options) ?? throw new JsonException("empty")).Select(From).ToList();
            _entries = [.. decoded.DistinctBy(entry => entry.Id).OrderByDescending(entry => entry.ResolvedAt).Take(_maximum)];
        }
        // A file that does not parse is ignored, whole, as on macOS; the next record replaces it.
        catch (Exception error) when (error is JsonException or FormatException or NotSupportedException) { }
    }

    private static GlobalChatResolvedDecision From(Wire wire) => new(
        Guid.ParseExact(wire.Id ?? throw new FormatException("id"), "D"),
        GlobalChatDecisionNames.ParseKind(wire.Kind) ?? throw new FormatException("kind"),
        wire.WorkspaceId is null ? null : Guid.ParseExact(wire.WorkspaceId, "D"),
        wire.SurfaceId is null ? null : Guid.ParseExact(wire.SurfaceId, "D"),
        wire.WorkspaceTitle ?? throw new FormatException("workspaceTitle"),
        wire.SurfaceTitle,
        wire.Summary ?? throw new FormatException("summary"),
        wire.Outcome ?? throw new FormatException("outcome"),
        GlobalChatDecisionNames.ParseResolver(wire.ResolvedBy) ?? throw new FormatException("resolvedBy"),
        PersistedJson.ParseIso(wire.ResolvedAt) ?? throw new FormatException("resolvedAt"));

    private void Persist() => PersistedJson.Write(_path, JsonSerializer.SerializeToUtf8Bytes(_entries.Select(entry => new Wire
    {
        Id = Upper(entry.Id), Kind = entry.Kind.Raw(), WorkspaceId = entry.WorkspaceId is { } workspace ? Upper(workspace) : null,
        SurfaceId = entry.SurfaceId is { } surface ? Upper(surface) : null, WorkspaceTitle = entry.WorkspaceTitle, SurfaceTitle = entry.SurfaceTitle,
        Summary = entry.Summary, Outcome = entry.Outcome, ResolvedBy = entry.ResolvedBy.Raw(), ResolvedAt = PersistedJson.Iso(entry.ResolvedAt),
    }).ToList(), PersistedJson.Options));

    internal static string Upper(Guid id) => id.ToString("D").ToUpperInvariant();
}
