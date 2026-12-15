using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;

namespace Programa;

/// A saved Engine audit explanation. It is never a grant or a command to run.
internal sealed record EngineRecommendation(int Version, string Project, string? Revision, string? Profile,
    long AsOf, long? ExpiresAt, bool Performance, string Outcome, EngineRecommendation.Seat[] Options,
    EngineRecommendation.Block[] Blocked)
{
    internal const int MaximumBytes = 64 * 1024;
    // Reserved even when a local preview is re-opened from a JSON file.
    internal const string LocalPreviewRevision = "local-preview";
    internal bool IsLocalPreview => Revision == LocalPreviewRevision;
    internal const long NoExpiry = 9_007_199_254_740_991;
    internal const long FreshForMilliseconds = 10 * 60 * 1000;
    internal sealed record Seat(string Stage, string Harness, string Model, string Account, string Pool,
        string Status, string Capacity, long? ObservedAt, double? Remaining)
    {
        internal bool IsStale(long now) => ObservedAt is { } at && now - at > FreshForMilliseconds;
    }
    internal sealed record Block(string Stage, string Model, string Reason);

    internal string SummaryKey => IsLocalPreview && Outcome == "review" ? "EnginePreviewOnly" : Outcome switch
    {
        "review" => "EngineReview",
        "preview-only" => "EnginePreviewOnly",
        _ => "EngineManual",
    };

    internal string? WarningKey(long now) => now < AsOf ? "EngineInvalid"
        : ExpiresAt is { } expires && expires != NoExpiry && expires <= now ? "EngineExpired"
        : now - AsOf > FreshForMilliseconds ? "EngineOld"
        : Options.Any(seat => seat.Status == "selected" && seat.IsStale(now)) ? "EngineStaleReading"
        : null;

    internal bool IsCurrent(long now) => WarningKey(now) is null;

    internal bool ShowsChoice(long now) => IsCurrent(now) && Options.Any(seat => seat.Status == "selected");

    internal sealed record SeatHandoff(
        string Stage,
        string Model,
        string Harness,
        string ExpectedAccount,
        string Pool,
        string Freshness,
        long? ObservedAt,
        double? Remaining,
        string RecommendationRevision,
        string PolicyProfile);

    /// <summary>A verified, non-executing workspace launch handoff payload produced only after explicit user
    /// confirmation. Carries exact model, harness, expected account, and revision so no unconfirmed fallback
    /// can silently run.</summary>
    internal sealed record LaunchHandoff(
        int Version,
        string Project,
        string PolicyProfile,
        string RecommendationRevision,
        string Outcome,
        long AsOf,
        long? ExpiresAt,
        long ConfirmedAt,
        bool AllowSilentFallback,
        SeatHandoff[] Seats)
    {
        private static readonly JsonSerializerOptions HandoffJson = new()
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            WriteIndented = true,
        };

        internal string ToJson() => JsonSerializer.Serialize(this, HandoffJson);
    }

    internal bool CanConfirm(long now) => ConfirmSelection(now) is not null;

    /// <summary>Builds a verified, non-executing handoff payload when the report is fresh, non-expired,
    /// non-manual, and has an eligible selected seat for every required stage.</summary>
    internal LaunchHandoff? ConfirmSelection(long now)
    {
        if (IsLocalPreview || !IsCurrent(now) || Outcome == "manual" || Profile is null || Revision is null)
            return null;
        string[] requiredStages = Performance ? ["director", "performance"] : ["director"];
        var seats = new List<SeatHandoff>(requiredStages.Length);
        foreach (var stage in requiredStages)
        {
            var seat = Options.FirstOrDefault(option => option.Stage == stage && option.Status == "selected");
            if (seat is null || seat.IsStale(now)) return null;
            var freshness = seat.ObservedAt is { } observed && observed <= now ? "fresh" : "unknown";
            seats.Add(new SeatHandoff(
                seat.Stage,
                seat.Model,
                seat.Harness,
                seat.Account,
                seat.Pool,
                freshness,
                seat.ObservedAt,
                seat.Remaining,
                Revision,
                Profile));
        }
        return new LaunchHandoff(
            Version,
            Project,
            Profile,
            Revision,
            Outcome,
            AsOf,
            ExpiresAt,
            now,
            AllowSilentFallback: false,
            [.. seats]);
    }

    internal bool IsHandoffValid(LaunchHandoff handoff, long now)
    {
        var current = ConfirmSelection(now);
        return current is not null
            && handoff.Version == current.Version
            && handoff.Project == current.Project
            && handoff.PolicyProfile == current.PolicyProfile
            && handoff.RecommendationRevision == current.RecommendationRevision
            && handoff.Outcome == current.Outcome
            && handoff.AsOf == current.AsOf
            && handoff.ExpiresAt == current.ExpiresAt
            && !handoff.AllowSilentFallback
            && handoff.Seats.SequenceEqual(current.Seats);
    }

    internal bool MatchesContent(EngineRecommendation other) =>
        Version == other.Version
        && Project == other.Project
        && Revision == other.Revision
        && Profile == other.Profile
        && AsOf == other.AsOf
        && ExpiresAt == other.ExpiresAt
        && Performance == other.Performance
        && Outcome == other.Outcome
        && Options.SequenceEqual(other.Options)
        && Blocked.SequenceEqual(other.Blocked);

    // A model-wide limit needs a current reading for every account that contributed to it.
    internal bool ShowsBlock(Block block, long now) => IsCurrent(now) && (block.Reason != "exhausted"
        || !Options.Any(seat => seat.Stage == block.Stage && seat.Model == block.Model
            && seat.Status == "exhausted" && seat.IsStale(now)));

    internal TimeSpan RefreshDelay(long now)
    {
        // Recheck the wall clock after sleep or a time change even without window activation.
        long delay = 60_000;
        void At(long time)
        {
            if (time > now) delay = Math.Min(delay, time - now);
        }
        At(AsOf);
        At(AsOf + FreshForMilliseconds + 1);
        if (ExpiresAt is { } expires && expires != NoExpiry) At(expires);
        foreach (var seat in Options)
            if (seat.ObservedAt is { } at) At(at + FreshForMilliseconds + 1);
        return TimeSpan.FromMilliseconds(delay);
    }

    internal static string FormatTime(long value, TimeZoneInfo? zone = null, CultureInfo? culture = null)
    {
        var utc = DateTimeOffset.FromUnixTimeMilliseconds(value);
        try
        {
            // ToLocalTime silently clamps dates outside the local range, changing the instant.
            var local = utc.ToOffset((zone ?? TimeZoneInfo.Local).GetUtcOffset(utc));
            return local.ToString("G", culture ?? CultureInfo.CurrentCulture);
        }
        catch (ArgumentOutOfRangeException)
        {
            return utc.ToString("yyyy-MM-dd HH:mm:ss.fff 'UTC'", CultureInfo.InvariantCulture);
        }
    }

    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        AllowDuplicateProperties = false,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        RespectRequiredConstructorParameters = true,
        RespectNullableAnnotations = true,
        MaxDepth = 4,
    };

    internal sealed record Discovered(string? Path, EngineRecommendation Report);

    private sealed record PersistedState(string? LastPath);

    internal static string StatePath { get; set; } = Path.Combine(
        BuildIdentity.DataDirectory, $"engine-recommendation{BuildIdentity.DevSuffix}.json");

    internal static string? LoadLastPath(string? statePath = null)
    {
        var path = statePath ?? StatePath;
        try
        {
            if (!File.Exists(path)) return null;
            var state = JsonSerializer.Deserialize<PersistedState>(File.ReadAllText(path));
            return string.IsNullOrWhiteSpace(state?.LastPath) ? null : state.LastPath;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException
            or ArgumentException or NotSupportedException or System.Security.SecurityException)
        {
            return null;
        }
    }

    internal static void SaveLastPath(string pickedPath, string? statePath = null)
    {
        var path = statePath ?? StatePath;
        try
        {
            var directory = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);
            File.WriteAllText(path, JsonSerializer.Serialize(new PersistedState(pickedPath)));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException
            or NotSupportedException or System.Security.SecurityException)
        {
            LaunchLog.Write($"engine recommendation: last path not saved: {error.Message}");
        }
    }

    internal static Discovered? ResolveLatest(string? explicitPath, string? savedPath, string? directory = null)
    {
        var auto = DiscoverLatest(directory);
        if (!string.IsNullOrEmpty(explicitPath) && Open(explicitPath) is { } explicitReport)
        {
            if (auto is not null && auto.Report.AsOf > explicitReport.AsOf)
                return auto;
            return new Discovered(explicitPath, explicitReport);
        }
        if (auto is not null)
            return auto;
        if (!string.IsNullOrEmpty(savedPath) && Open(savedPath) is { } savedReport)
            return new Discovered(savedPath, savedReport);
        return null;
    }

    private static readonly HashSet<string> IgnoredDiscoveryNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "programa-capacity.json",
        "public-audit.json",
    };

    private const int MaxDiscoveryCandidates = 64;

    internal static string DefaultDirectory() =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".engine");

    internal static Discovered? DiscoverLatest(string? directory = null)
    {
        var dir = directory ?? DefaultDirectory();
        if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) return null;
        try
        {
            if (!Resident(File.GetAttributes(dir))) return null;
            var candidates = Directory.EnumerateFiles(dir, "*.json", SearchOption.TopDirectoryOnly)
                .Where(path => !IgnoredDiscoveryNames.Contains(Path.GetFileName(path)))
                .Select(path => (Path: path, Modified: File.GetLastWriteTimeUtc(path)))
                .OrderByDescending(item => item.Modified)
                .ThenBy(item => Path.GetFileName(item.Path), StringComparer.OrdinalIgnoreCase)
                .Take(MaxDiscoveryCandidates);

            Discovered? best = null;
            var bestModified = DateTime.MinValue;
            foreach (var candidate in candidates)
            {
                var report = Open(candidate.Path);
                if (report is null) continue;
                if (best is null
                    || report.AsOf > best.Report.AsOf
                    || (report.AsOf == best.Report.AsOf && candidate.Modified > bestModified))
                {
                    best = new Discovered(candidate.Path, report);
                    bestModified = candidate.Modified;
                }
            }
            return best;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException
            or NotSupportedException or System.Security.SecurityException)
        {
            return null;
        }
    }

    internal static EngineRecommendation? Open(string path)
    {
        var bytes = ReadLocalJson(path);
        return bytes is null ? null : Parse(bytes, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    }

    internal static byte[]? ReadLocalJson(string path)
    {
        // The picker can return remote files, cloud placeholders and links. Stay on a local drive.
        if (path.Length < 3 || !char.IsAsciiLetter(path[0]) || path[1] != ':' || path[2] != '\\'
            || path.AsSpan(2).Contains(':') || !path.EndsWith(".json", StringComparison.OrdinalIgnoreCase))
            return null;
        var full = Path.GetFullPath(path);
        var root = Path.GetPathRoot(full)!;
        if (new DriveInfo(root).DriveType != DriveType.Fixed) return null;
        var current = root;
        foreach (var part in full[root.Length..].Split(Path.DirectorySeparatorChar))
        {
            current = Path.Join(current, part);
            if (!Resident(File.GetAttributes(current))) return null;
        }

        // Do not follow a replacement link or recall a cloud placeholder at open. Check the
        // object we actually opened before reading from that same, non-writable handle.
        const uint genericRead = 0x80000000, openExisting = 3, noRecall = 0x00100000, openReparsePoint = 0x00200000;
        using var handle = CreateFileW(full, genericRead, FileShare.Read, 0, openExisting, noRecall | openReparsePoint, 0);
        if (handle.IsInvalid || !Resident(File.GetAttributes(handle))) return null;
        var expected = @"\\?\" + full;
        var resolved = new char[expected.Length + 1];
        var length = GetFinalPathNameByHandleW(handle, resolved, (uint)resolved.Length, 0);
        if (length != expected.Length || !resolved.AsSpan(0, expected.Length).Equals(expected, StringComparison.OrdinalIgnoreCase))
            return null;
        using var file = new FileStream(handle, FileAccess.Read);
        return ReadBytes(file);
    }

    internal static bool Resident(FileAttributes attributes)
    {
        const FileAttributes recallOnOpen = (FileAttributes)0x00040000, unpinned = (FileAttributes)0x00100000,
            recallOnRead = (FileAttributes)0x00400000;
        return (attributes & (FileAttributes.ReparsePoint | FileAttributes.Offline | FileAttributes.Device
            | recallOnOpen | unpinned | recallOnRead)) == 0;
    }

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, FileShare share, nint security,
        uint creation, uint flags, nint template);

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, [Out] char[] path, uint length, uint flags);

    internal static EngineRecommendation? Read(Stream file, long now)
    {
        var bytes = ReadBytes(file);
        return bytes is null ? null : Parse(bytes, now);
    }

    private static byte[]? ReadBytes(Stream file)
    {
        if (!file.CanSeek) return null;
        var size = file.Length;
        if (size is <= 0 or > MaximumBytes) return null;
        var bytes = new byte[size];
        if (file.ReadAtLeast(bytes, bytes.Length, throwOnEndOfStream: false) != size) return null;
        if (file.ReadByte() != -1) return null;
        return bytes;
    }

    private static EngineRecommendation? Parse(byte[] bytes, long now)
    {
        try
        {
            var report = JsonSerializer.Deserialize<EngineRecommendation>(bytes, Json);
            return report is not null && report.Valid(now) ? report : null;
        }
        catch (JsonException) { return null; }
    }

    private static bool Identifier(string? value) => value is { Length: > 0 and <= 256 }
        && !value.Any(char.IsWhiteSpace) && !GlobalChatTasks.HidesAny(value);

    private bool Valid(long now)
    {
        if (Version != 1 || !Identifier(Project) || AsOf < 0 || AsOf > now
            || Profile is not (null or "approved-cloud" or "restricted" or "disabled" or "local-only")
            || (Profile is null) != (Revision is null) || (Profile is null) != (ExpiresAt is null)
            || (Revision is not null && !Identifier(Revision))
            || ExpiresAt is < 0 || (ExpiresAt != NoExpiry && ExpiresAt > DateTimeOffset.MaxValue.ToUnixTimeMilliseconds()))
            return false;

        bool Stage(string stage) => stage == "director" || (Performance && stage == "performance");
        var selected = new Dictionary<string, Seat>();
        var seats = new HashSet<(string Stage, string Model, string Account)>();
        var readings = new Dictionary<(string Pool, string Account), (long? ObservedAt, double? Remaining)>();
        foreach (var seat in Options)
        {
            if (seat is null || !Stage(seat.Stage) || !Identifier(seat.Account)
                || !seats.Add((seat.Stage, seat.Model, seat.Account))
                || seat.Status is not ("selected" or "eligible" or "unavailable" or "exhausted")
                || Destination(seat.Stage, seat.Model) != (seat.Harness, seat.Pool)
                || !ValidCapacity(seat)
                || (seat.Status == "selected" && !selected.TryAdd(seat.Stage, seat))) return false;

            // Engine reads a pool once per account. Uninstalled models have no reading.
            if (seat.Status == "unavailable") continue;
            var key = (seat.Pool, seat.Account);
            var reading = (seat.ObservedAt, seat.Remaining);
            if (!readings.TryAdd(key, reading) && readings[key] != reading) return false;
        }
        var blocked = new Dictionary<(string Stage, string Model), string>();
        foreach (var block in Blocked)
        {
            if (block is null || !Stage(block.Stage)
                || (block.Model != "unsupported" && Destination(block.Stage, block.Model) is null)
                || (block.Reason == "unsupported" && block.Model != "unsupported")
                || (block.Model == "unsupported" && block.Reason is "denied" or "unavailable" or "exhausted")
                || !blocked.TryAdd((block.Stage, block.Model), block.Reason)
                || !ValidReason(block.Reason))
                return false;
            // An unsupported explicit request leaves no candidates, even when policy supplies the reason.
            if (block.Model == "unsupported" && (Options.Any(seat => seat.Stage == block.Stage)
                || Blocked.Count(other => other?.Stage == block.Stage) != 1)) return false;
        }

        // A model can have several accounts. Only a model with no usable account is blocked.
        foreach (var group in Options.GroupBy(seat => (seat.Stage, seat.Model)))
        {
            var usable = group.Any(seat => seat.Status is "selected" or "eligible");
            if (usable && !selected.ContainsKey(group.Key.Stage)) return false;
            var expected = usable ? null : group.Any(seat => seat.Status == "exhausted") ? "exhausted" : "unavailable";
            blocked.Remove(group.Key, out var reason);
            if (expected != reason) return false;
        }
        if (blocked.Values.Any(reason => reason is "exhausted" or "unavailable")) return false;

        // Treat the claimed outcome as untrusted. An explanation can include a partial recommendation.
        if (Profile is null or "disabled" or "local-only" || ExpiresAt <= AsOf)
            return Options.Length == 0 && Outcome == "manual";
        if (!selected.ContainsKey("director") || (Performance && !selected.ContainsKey("performance")))
            return Outcome == "manual";
        var previewOnly = Profile != "approved-cloud" || selected.Values.Any(seat => seat.Account != "current" || seat.Pool == "agy-claude");
        return Outcome == (previewOnly ? "preview-only" : "review");
    }

    // The v1 Engine audit catalog. A report cannot move a model to another role or provider.
    private static (string Harness, string Pool)? Destination(string stage, string model) => (stage, model) switch
    {
        ("director", "gpt-6.3-astra") or ("performance", "gpt-6.2-sol") => ("codex", "codex"),
        ("director", "claude-opus-5-5") or ("performance", "claude-sonnet-5-5") => ("claude", "claude"),
        ("director", "gemini-4-hydrogen-medium") or ("performance", "gemini-4-neon-high") => ("agy", "agy-gemini"),
        ("director", "claude-opus-5-5-medium") or ("performance", "claude-sonnet-5-5-medium") => ("agy", "agy-claude"),
        _ => null,
    };

    private bool ValidReason(string reason) => reason switch
    {
        "missing-policy" or "project-mismatch" => Profile is null,
        "revision-changed" or "policy-not-effective" => Profile is not null && Options.Length == 0,
        "expired-policy" => ExpiresAt <= AsOf,
        "ai-disabled" => Profile == "disabled",
        "no-local-planner" => Profile == "local-only",
        "unsupported" or "denied" or "unavailable" or "exhausted" => Profile is "approved-cloud" or "restricted" && ExpiresAt > AsOf,
        _ => false,
    };

    private bool ValidCapacity(Seat seat)
    {
        if (seat.Capacity == "unknown")
            return seat.ObservedAt is null && seat.Remaining is null && seat.Status != "exhausted";
        if (seat.Status == "unavailable" || seat.ObservedAt is not { } observed || observed < 0 || observed > AsOf
            || seat.Remaining is not (>= 0 and <= 100)) return false;
        // A zero from an old reading is stale, not evidence the account is exhausted.
        var expected = AsOf - observed > FreshForMilliseconds ? "stale" : seat.Remaining == 0 ? "exhausted" : "fresh";
        return seat.Capacity == expected && (seat.Status == "exhausted") == (expected == "exhausted");
    }
}
