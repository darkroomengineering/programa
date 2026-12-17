using System.Text.Json;

namespace Programa;

/// <summary>Only the currently signed-in seat can be described by the sidebar.
/// Engine owns model availability, project authorization and freshness checks.
/// Mirrors macOS <c>EngineCapacityExport</c> (Sources/ClaudeQuotaMonitor.swift).</summary>
internal sealed class EngineCapacityExport
{
    internal enum SyncOutcome
    {
        Skipped,
        Synced,
        Failed,
    }

    internal sealed record Reading(string Account, string Pool, long ObservedAt, int Remaining);

    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
    };

    public IReadOnlyList<Reading> Capacity { get; }

    internal static string DirectoryPath(string? home = null) =>
        Path.Combine(home ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".engine");

    internal static bool IsConfigured(string? home = null)
    {
        var directory = DirectoryPath(home);
        try
        {
            if (!Directory.Exists(directory)) return false;
            var attributes = File.GetAttributes(directory);
            return (attributes & FileAttributes.Directory) != 0 && Resident(attributes);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException
            or NotSupportedException or System.Security.SecurityException)
        {
            return false;
        }
    }

    internal EngineCapacityExport(IEnumerable<UsageResult> results, DateTimeOffset now)
    {
        var readings = new List<Reading>();
        foreach (var result in results)
        {
            if (result.State != "available"
                || !result.PercentagesInRange
                || result.ObservedAt is not { } observed
                || observed > now)
                continue;
            var milliseconds = observed.ToUnixTimeMilliseconds();
            if (milliseconds < 0 || result.Windows.Any(window => window.UsedPercent is < 0 or > 100))
                continue;

            var remaining = new Dictionary<string, int>(StringComparer.Ordinal);
            foreach (var window in result.Windows)
            {
                if (window.ResetsAt is { } reset)
                {
                    if (reset <= now) continue;
                }
                else if (result.Provider != "antigravity" || window.UsedPercent != 0)
                {
                    continue;
                }

                var pool = (result.Provider, window.Id, window.Minutes) switch
                {
                    ("claude", "claude.five_hour", _) or ("claude", "claude.seven_day", _) => "claude",
                    ("codex", "codex.primary", _) or ("codex", "codex.secondary", _) => "codex",
                    ("antigravity", "antigravity.gemini-5h", 300) or ("antigravity", "antigravity.gemini-weekly", 10_080) => "agy-gemini",
                    ("antigravity", "antigravity.3p-5h", 300) or ("antigravity", "antigravity.3p-weekly", 10_080) => "agy-claude",
                    _ => null,
                };
                if (pool is null) continue;
                var left = 100 - window.UsedPercent;
                remaining[pool] = remaining.TryGetValue(pool, out var current) ? Math.Min(current, left) : left;
            }

            foreach (var (pool, left) in remaining)
                readings.Add(new Reading("current", pool, milliseconds, left));
        }
        readings.Sort((lhs, rhs) => string.CompareOrdinal(lhs.Pool, rhs.Pool));
        Capacity = readings;
    }

    internal SyncOutcome SaveIfConfigured(string? home = null)
    {
        var directory = DirectoryPath(home);
        if (!Path.Exists(directory)) return SyncOutcome.Skipped;
        try
        {
            Save(home);
            return SyncOutcome.Synced;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException
            or NotSupportedException or System.Security.SecurityException)
        {
            return SyncOutcome.Failed;
        }
    }

    internal void Save(string? home = null)
    {
        var directory = DirectoryPath(home);
        if (!Path.Exists(directory))
            Directory.CreateDirectory(directory);

        var dirAttributes = File.GetAttributes(directory);
        if ((dirAttributes & FileAttributes.Directory) == 0 || !Resident(dirAttributes))
            throw new UnauthorizedAccessException("Refusing to write capacity export into a non-directory or reparse point.");

        var payload = JsonSerializer.SerializeToUtf8Bytes(this, Json);
        var tempPath = Path.Combine(directory, $".capacity-{Guid.NewGuid():N}.tmp");
        var targetPath = Path.Combine(directory, "programa-capacity.json");
        try
        {
            using (var stream = new FileStream(tempPath, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                stream.Write(payload);
                stream.Flush(flushToDisk: true);
            }

            // Re-verify directory and destination right before atomic replace.
            var verifiedDir = File.GetAttributes(directory);
            if ((verifiedDir & FileAttributes.Directory) == 0 || !Resident(verifiedDir))
                throw new UnauthorizedAccessException("Refusing to publish capacity export into a reparse point.");
            if (Path.Exists(targetPath))
            {
                var targetAttributes = File.GetAttributes(targetPath);
                if ((targetAttributes & FileAttributes.Directory) != 0 || !Resident(targetAttributes))
                    throw new UnauthorizedAccessException("Refusing to replace a directory or reparse point.");
            }

            File.Move(tempPath, targetPath, overwrite: true);
        }
        finally
        {
            try
            {
                if (File.Exists(tempPath)) File.Delete(tempPath);
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    /// <summary>Whether a path is a plain local file or folder: not a link, device, offline file or a cloud
    /// placeholder that opening would download.</summary>
    internal static bool Resident(FileAttributes attributes)
    {
        const FileAttributes recallOnOpen = (FileAttributes)0x00040000, unpinned = (FileAttributes)0x00100000,
            recallOnRead = (FileAttributes)0x00400000;
        return (attributes & (FileAttributes.ReparsePoint | FileAttributes.Offline | FileAttributes.Device
            | recallOnOpen | unpinned | recallOnRead)) == 0;
    }
}
