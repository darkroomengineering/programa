using System.Globalization;
using System.Text.Json;

namespace Programa;

/// <summary>A usage window past the threshold: Window is "5h" or "7d".</summary>
internal sealed record UsageWarning(string Provider, string Window, int UsedPercent, DateTimeOffset ResetsAt);

/// <summary>Which windows already got a warning, as macOS's ProviderUsageWarningLedger
/// (Sources/ProviderUsageWarning.swift): each entry is "warned for the window ending at X", keyed
/// "provider.5h" or "provider.7d". It stops mattering once X passes, or when a reading under the threshold
/// reports a reset more than a minute away from X (the provider started a new window early), so a later
/// crossing warns again. Only the 5 hour and 7 day windows are ever warned about.</summary>
internal sealed class UsageWarningLedger
{
    internal const int Threshold = 80;

    private readonly Dictionary<string, DateTimeOffset> _warned = new(StringComparer.Ordinal);

    internal UsageWarningLedger(IReadOnlyDictionary<string, double>? storage = null)
    {
        foreach (var provider in ProviderUsage.Providers)
            foreach (var window in new[] { "5h", "7d" })
                if (storage?.GetValueOrDefault($"{provider}.{window}") is { } seconds && double.IsFinite(seconds) && Math.Abs(seconds) < 1e11)
                    _warned[$"{provider}.{window}"] = DateTimeOffset.UnixEpoch.AddSeconds(seconds);
    }

    /// <summary>Unix seconds by key, the shape the ledger is saved in.</summary>
    internal Dictionary<string, double> Storage => _warned.ToDictionary(pair => pair.Key, pair => (pair.Value - DateTimeOffset.UnixEpoch).TotalSeconds, StringComparer.Ordinal);

    private static string? WindowOf(int minutes) => minutes switch { 300 => "5h", 10_080 => "7d", _ => null };

    /// <summary>Warnings due for <paramref name="results"/>, each recorded so it is not returned again for the same
    /// window. Only available results count: a failed or missing read leaves the ledger alone. A provider with
    /// several model groups reports one window per group for the same length; only the most used live one counts.</summary>
    internal List<UsageWarning> Claim(IEnumerable<UsageResult> results, DateTimeOffset now, int threshold = Threshold)
    {
        foreach (var expired in _warned.Where(pair => pair.Value <= now).Select(pair => pair.Key).ToList()) _warned.Remove(expired);
        var warnings = new List<UsageWarning>();
        foreach (var result in results.Where(result => result.State == "available"))
        {
            var mostUsed = new Dictionary<string, UsageWindow>(StringComparer.Ordinal);
            foreach (var usage in result.Windows)
            {
                if (WindowOf(usage.Minutes) is not { } length || usage.ResetsAt is not { } resets || resets <= now) continue;
                if (mostUsed.TryGetValue(length, out var current) && current.UsedPercent >= usage.UsedPercent) continue;
                mostUsed[length] = usage;
            }
            foreach (var length in new[] { "5h", "7d" })
            {
                if (!mostUsed.TryGetValue(length, out var usage)) continue;
                var resetsAt = usage.ResetsAt!.Value;
                var key = $"{result.Provider}.{length}";
                if (usage.UsedPercent < threshold)
                {
                    if (_warned.TryGetValue(key, out var warnedEnd) && Math.Abs((warnedEnd - resetsAt).TotalSeconds) > 60) _warned.Remove(key);
                    continue;
                }
                if (_warned.ContainsKey(key)) continue;
                _warned[key] = resetsAt;
                warnings.Add(new UsageWarning(result.Provider, length, usage.UsedPercent, resetsAt));
            }
        }
        return warnings;
    }
}

/// <summary>notifications.usageWarning, as macOS's ProviderUsageWarningMonitor: every 5 minutes, provider usage
/// is read as the sidebar's Provider Usage panel reads it, and one toast goes out per window crossing 80%.
/// When Windows does not show Programa's notifications, nothing is recorded, so the window still warns once
/// they are turned on. The ledger lives beside the session, so a restart does not warn again.</summary>
internal static class UsageWarnings
{
    internal static readonly TimeSpan PollInterval = TimeSpan.FromMinutes(5);

    internal static string LedgerPath { get; set; } = Path.Combine(BuildIdentity.DataDirectory, $"usage-warnings{BuildIdentity.DevSuffix}.json");

    private static bool _polling;

    /// <summary>One poll: nothing when the setting is off, toasts cannot show, or a poll is still running.</summary>
    internal static async Task PollAsync(Func<bool> canDeliver, Action<string, string> post)
    {
        if (_polling || !AppSettings.Load().UsageWarning || !canDeliver()) return;
        _polling = true;
        try
        {
            var results = await ProviderUsage.FetchAllAsync(CancellationToken.None);
            if (results.Any(result => result.State == "available"))
                await Task.Run(() => new EngineCapacityExport(results, DateTimeOffset.UtcNow).SaveIfConfigured());
            if (!AppSettings.Load().UsageWarning || !canDeliver()) return;
            foreach (var (title, body) in Evaluate(results, DateTimeOffset.Now)) post(title, body);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            LaunchLog.Write($"usage warning: {error.Message}");
        }
        finally { _polling = false; }
    }

    /// <summary>The toasts due for <paramref name="results"/>, with the ledger at <see cref="LedgerPath"/> updated.</summary>
    internal static List<(string Title, string Body)> Evaluate(IEnumerable<UsageResult> results, DateTimeOffset now)
    {
        var ledger = new UsageWarningLedger(Load());
        var warnings = ledger.Claim(results, now);
        Save(ledger.Storage);
        return [.. warnings.Select(warning => (Localizer.Get("UsageWarningTitle"), Body(warning, now)))];
    }

    /// <summary>"Claude's 5-hour window is at 82%. It resets at 3:00 PM.", with the date when it is not today.</summary>
    internal static string Body(UsageWarning warning, DateTimeOffset now)
    {
        var provider = warning.Provider switch { "claude" => "Claude", "codex" => "Codex", "antigravity" => "Antigravity", _ => warning.Provider };
        var window = Localizer.Get(warning.Window == "5h" ? "UsageWarningFiveHour" : "UsageWarningSevenDay");
        var local = warning.ResetsAt.ToLocalTime();
        var resets = local.Date == now.ToLocalTime().Date ? local.ToString("t", CultureInfo.CurrentCulture) : local.ToString("g", CultureInfo.CurrentCulture);
        return string.Format(Localizer.Get("UsageWarningBody"), provider, window, warning.UsedPercent, resets);
    }

    private static Dictionary<string, double>? Load()
    {
        try { return File.Exists(LedgerPath) ? JsonSerializer.Deserialize<Dictionary<string, double>>(File.ReadAllText(LedgerPath)) : null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    private static void Save(Dictionary<string, double> storage)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(LedgerPath)!);
            File.WriteAllText(LedgerPath, JsonSerializer.Serialize(storage));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            LaunchLog.Write($"usage warning: ledger not saved: {error.Message}");
        }
    }
}
