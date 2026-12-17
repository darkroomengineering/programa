using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace Programa;

/// <summary>One rate-limit window. Kind is "session" (Claude's 5 hour window), "window" (a Codex window
/// shorter than a week), "weekly", "duration" (named by <see cref="Minutes"/>), or "named" (an Antigravity
/// window the CLI names itself, in <see cref="Name"/>, with no known length: Minutes is 0). Group is an
/// Antigravity model group, shown before the window ("Gemini · Weekly"). ResetsAt is null when nothing
/// has used the window yet.</summary>
internal sealed record UsageWindow(string Id, string Kind, int Minutes, int UsedPercent, DateTimeOffset? ResetsAt, string? Group = null, string? Name = null);

/// <summary>Codex's plan and credits; Unlimited and Balance are set only when the account has credits.</summary>
internal sealed record UsageSummary(string? Plan, bool Unlimited, string? Balance, int? ResetCredits);

internal enum EngineSyncStatus { Idle, Synced, Failed }

/// <summary>State is "available", "unavailable" (left out of the popover) or "failed" with Error:
/// claudeInvalid, claudeRead, claudeSignedOut, claudeNoActiveWindow, codexInvalid, codexRead or antigravityRead.</summary>
internal sealed record UsageResult(string Provider, string State, IReadOnlyList<UsageWindow> Windows, UsageSummary? Summary = null,
    string? Error = null, DateTimeOffset? ObservedAt = null, bool PercentagesInRange = true)
{
    internal static UsageResult Unavailable(string provider) => new(provider, "unavailable", []);

    internal static UsageResult Failed(string provider, string error) => new(provider, "failed", [], null, error);
}

/// <summary>The windows share this cache on the UI thread. Each provider advances independently.</summary>
internal sealed class ProviderUsageCache
{
    internal sealed class Refresh(long order)
    {
        private readonly CancellationTokenSource _stop = new();
        internal long Order { get; } = order;
        internal CancellationToken Token => _stop.Token;
        internal void Cancel() => _stop.Cancel();
    }

    private long _next;
    private long _syncOrder;
    private long _fleetOrder;
    private readonly Dictionary<string, long> _published = [];
    internal List<UsageResult>? Results { get; private set; }
    internal EngineSyncStatus EngineSyncState { get; private set; } = EngineSyncStatus.Idle;
    internal DateTimeOffset? EngineLastSyncedAt { get; private set; }
    internal FleetState Fleet { get; private set; } = FleetState.None;

    internal Refresh BeginRefresh() => new(++_next);

    /// <summary>Starts <paramref name="refresh"/>'s Fleet read: a section already shown keeps its last snapshot while it loads.</summary>
    internal void BeginFleet(Refresh refresh)
    {
        _fleetOrder = refresh.Order;
        if (Fleet.IsVisible) Fleet = new FleetState.Loading(Fleet.Snapshot);
    }

    /// <summary>Only the newest Fleet read lands, and not after its panel closed.</summary>
    internal bool MergeFleet(Refresh refresh, FleetResult result)
    {
        if (refresh.Token.IsCancellationRequested || refresh.Order != _fleetOrder) return false;
        Fleet = Fleet.With(result);
        return true;
    }

    /// <summary>A panel closed mid-read: its section goes back to the last snapshot, or away when there was none.</summary>
    internal void CancelFleet(Refresh refresh)
    {
        if (refresh.Order != _fleetOrder || Fleet is not FleetState.Loading loading) return;
        Fleet = loading.Previous is { } previous ? new FleetState.Loaded(previous) : FleetState.None;
    }

    internal long BeginEngineSync() => ++_syncOrder;

    internal bool RecordEngineSync(long order, EngineCapacityExport.SyncOutcome outcome, DateTimeOffset syncedAt)
    {
        if (order != _syncOrder) return false;
        switch (outcome)
        {
            case EngineCapacityExport.SyncOutcome.Skipped:
                EngineSyncState = EngineSyncStatus.Idle;
                EngineLastSyncedAt = null;
                break;
            case EngineCapacityExport.SyncOutcome.Synced:
                EngineSyncState = EngineSyncStatus.Synced;
                EngineLastSyncedAt = syncedAt;
                break;
            case EngineCapacityExport.SyncOutcome.Failed:
                EngineSyncState = EngineSyncStatus.Failed;
                break;
        }
        return true;
    }

    internal bool Merge(Refresh refresh, UsageResult result)
    {
        // A sign-out or a read error supersedes any older answer too.
        if (refresh.Token.IsCancellationRequested || _published.GetValueOrDefault(result.Provider) >= refresh.Order) return false;
        _published[result.Provider] = refresh.Order;
        Results = ProviderUsage.Merge(Results, result);
        return true;
    }
}

/// <summary>Provider usage as on macOS (Sources/ClaudeQuotaMonitor.swift): Claude from the statusline's
/// ~/.claude/tmp/rate-limits.json when `claude auth status` says signed in, OpenAI from `codex app-server`'s
/// account and rate-limit RPCs, Antigravity from `agy -p /usage --output-format json`
/// (Sources/AntigravityUsageFetcher.swift). Read on demand, Claude and OpenAI each with a 5 second limit,
/// Antigravity with macOS's 90 seconds, as it asks its server.</summary>
internal static class ProviderUsage
{
    /// <summary>The providers in the order the popover lists them.</summary>
    internal static readonly string[] Providers = ["claude", "codex", "antigravity"];

    private static readonly string Home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    /// <summary>NSDate.distantFuture, the latest reset time a countdown is shown for.</summary>
    private const double LatestSeconds = 64_092_211_200;

    internal static async Task<List<UsageResult>> FetchAllAsync(CancellationToken token) => [.. await Task.WhenAll(FetchEach(token))];

    /// <summary>One read per provider, in <see cref="Providers"/> order, so the popover can show each as it answers.</summary>
    internal static Task<UsageResult>[] FetchEach(CancellationToken token)
    {
        var timeout = TimeSpan.FromSeconds(5);
        var claude = Task.Run(() => FetchClaudeAsync(Find("claude"), Path.Combine(Home, ".claude", "tmp", "rate-limits.json"), timeout, DateTimeOffset.UtcNow, token), token);
        var codex = Task.Run(() => Find("codex") is { } codexPath ? FetchCodexAsync(codexPath, ["app-server"], timeout, token) : Task.FromResult(UsageResult.Unavailable("codex")), token);
        var antigravity = Task.Run(() => Find("agy") is { } agyPath ? FetchAntigravityAsync(agyPath, ["-p", "/usage", "--output-format", "json"], TimeSpan.FromSeconds(90), token) : Task.FromResult(UsageResult.Unavailable("antigravity")), token);
        return [claude, codex, antigravity];
    }

    /// <summary>The results with <paramref name="result"/> in its provider's place, in the popover's order. On the
    /// first read, providers still out are simply missing, so the loading state ends with the first answer.</summary>
    internal static List<UsageResult> Merge(List<UsageResult>? results, UsageResult result) =>
        [.. (results ?? []).Where(item => item.Provider != result.Provider).Append(result).OrderBy(item => Array.IndexOf(Providers, item.Provider))];

    /// <summary>A provider CLI (claude, codex) as Programa runs it; also the Global chat's.</summary>
    internal static string? FindExecutable(string name) => Find(name);

    /// <summary>PATH first, then where the Claude and npm installers put tools.</summary>
    private static string? Find(string name) =>
        Storage.FindTool(name) ?? new[]
        {
            Path.Combine(Home, ".local", "bin", name + ".exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "npm", name + ".cmd"),
            Path.Combine(Home, ".bun", "bin", name + ".exe"),
        }.FirstOrDefault(File.Exists);

    // Claude

    /// <summary>How long the statusline cache can count: a weekly window stays active up to 7 days after the
    /// last Claude turn. Windows whose reset has passed are dropped one by one.</summary>
    private static readonly TimeSpan MaximumClaudeCacheAge = TimeSpan.FromDays(7);

    /// <summary>As on macOS since INC-2466: with `claude` installed, Claude always has a section. Signed out
    /// reads claudeSignedOut; signed in with no cache, a cache older than 7 days or only windows that already
    /// reset reads claudeNoActiveWindow; a cache that does not parse, claudeInvalid. A link, folder or oversized
    /// cache is never read and leaves Claude out. The plan from `claude auth status` heads the section.</summary>
    internal static async Task<UsageResult> FetchClaudeAsync(string? executable, string cachePath, TimeSpan timeout, DateTimeOffset now, CancellationToken token)
    {
        if (executable is null) return UsageResult.Unavailable("claude");
        var (signedIn, plan) = await SignedInAsync(executable, timeout, token);
        switch (signedIn)
        {
            case null: return UsageResult.Failed("claude", "claudeRead");
            case false: return UsageResult.Failed("claude", "claudeSignedOut");
        }
        var cache = ReadCache(cachePath);
        if (cache.Missing) return UsageResult.Failed("claude", "claudeNoActiveWindow");
        if (cache.Text is not { } text) return UsageResult.Unavailable("claude");
        if (ParseClaude(text) is not { } parsed || parsed.UpdatedAt > now.AddSeconds(60)) return UsageResult.Failed("claude", "claudeInvalid");
        if (now - parsed.UpdatedAt > MaximumClaudeCacheAge) return UsageResult.Failed("claude", "claudeNoActiveWindow");
        var windows = parsed.Result.Windows.Where(window => window.ResetsAt > now).ToList();
        if (windows.Count == 0) return UsageResult.Failed("claude", "claudeNoActiveWindow");
        return parsed.Result with { Windows = windows, Summary = plan is null ? null : new UsageSummary(plan, false, null, null) };
    }

    /// <summary>`claude auth status --json`'s loggedIn and, when signed in, its subscriptionType ("max"), or a
    /// null loggedIn when it cannot be read. Signed out exits non-zero while still printing the answer, which
    /// wins over the exit code.</summary>
    private static async Task<(bool? SignedIn, string? Plan)> SignedInAsync(string executable, TimeSpan timeout, CancellationToken token)
    {
        using var process = Start(executable, ["auth", "status", "--json"], input: false);
        if (process is null) return (null, null);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(timeout);
        try
        {
            // WaitAsync: a pipe read does not always stop for its token.
            var output = await process.StandardOutput.ReadToEndAsync(deadline.Token).WaitAsync(deadline.Token);
            await process.WaitForExitAsync(deadline.Token);
            if (output.Length > 65_536) return (null, null);
            using var document = JsonDocument.Parse(output);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("loggedIn", out var loggedIn)
                || loggedIn.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) return (null, null);
            if (!loggedIn.GetBoolean()) return (false, null);
            var plan = root.TryGetProperty("subscriptionType", out var type) && type.ValueKind == JsonValueKind.String ? type.GetString()?.Trim() : null;
            return (true, string.IsNullOrEmpty(plan) ? null : plan);
        }
        catch (Exception error) when (error is OperationCanceledException or JsonException or IOException or InvalidOperationException) { return (null, null); }
        finally { Kill(process); }
    }

    /// <summary>The cache when it is a plain file (not a link) of at most 1 MB. Missing is set only when
    /// nothing is there; a link, folder, oversized or unreadable file has neither.</summary>
    private static (bool Missing, string? Text) ReadCache(string path)
    {
        try
        {
            var info = new FileInfo(path);
            if (!info.Exists) return (!Directory.Exists(path), null);
            if (info.Attributes.HasFlag(FileAttributes.ReparsePoint) || info.Length > 1_048_576) return (false, null);
            return (false, File.ReadAllText(path));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return (false, null); }
    }

    /// <summary>{"five_hour":{"used_percentage":17,"resets_at":"1785171600"},"seven_day":{…},"updated_at":1785168986314}:
    /// resets_at is a string of epoch seconds, updated_at a number of epoch milliseconds. Either window may be
    /// missing, not both; anything malformed is null, never a partial result.</summary>
    internal static (UsageResult Result, DateTimeOffset UpdatedAt)? ParseClaude(string text)
    {
        try
        {
            using var document = JsonDocument.Parse(text);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return null;
            var windows = new List<UsageWindow>();
            var percentagesInRange = true;
            foreach (var (key, id, kind, minutes) in new[] { ("five_hour", "claude.five_hour", "session", 300), ("seven_day", "claude.seven_day", "weekly", 10_080) })
            {
                if (!root.TryGetProperty(key, out var window) || window.ValueKind == JsonValueKind.Null) continue;
                if (window.ValueKind != JsonValueKind.Object
                    || !window.TryGetProperty("used_percentage", out var used) || used.ValueKind != JsonValueKind.Number || !used.TryGetInt64(out var percent)
                    || !window.TryGetProperty("resets_at", out var resets) || resets.ValueKind != JsonValueKind.String
                    || !double.TryParse(resets.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var seconds)
                    || !double.IsFinite(seconds) || seconds < 0 || seconds > LatestSeconds)
                    return null;
                if (percent is < 0 or > 100) percentagesInRange = false;
                windows.Add(new UsageWindow(id, kind, minutes, (int)Math.Clamp(percent, 0, 100), DateTimeOffset.UnixEpoch.AddSeconds(seconds)));
            }
            if (windows.Count == 0 || !root.TryGetProperty("updated_at", out var updated) || updated.ValueKind != JsonValueKind.Number || !updated.TryGetInt64(out var millis))
                return null;
            var updatedAt = DateTimeOffset.UnixEpoch.AddMilliseconds(millis);
            return (new UsageResult("claude", "available", windows, ObservedAt: updatedAt, PercentagesInRange: percentagesInRange), updatedAt);
        }
        catch (Exception error) when (error is JsonException or ArgumentOutOfRangeException) { return null; }
    }

    // Codex

    /// <summary>Starts the app server, waits for its initialize answer, then asks for the account and the
    /// rate limits, all within <paramref name="timeout"/>. Only the account's signed-in state is kept.</summary>
    internal static async Task<UsageResult> FetchCodexAsync(string executable, string[] arguments, TimeSpan timeout, CancellationToken token)
    {
        using var process = Start(executable, arguments, input: true);
        if (process is null) return UsageResult.Failed("codex", "codexRead");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(timeout);
        string? account = null, rateLimits = null;
        try
        {
            var version = BuildIdentity.Version;
            await Send(process, deadline.Token, new { jsonrpc = "2.0", id = 0, method = "initialize", @params = new { clientInfo = new { name = "programa", title = "Programa", version }, capabilities = new { } } });
            var initialized = false;
            var received = 0;
            while (account is null || rateLimits is null)
            {
                // WaitAsync: a pipe read does not always stop for its token.
                var line = await process.StandardOutput.ReadLineAsync(deadline.Token).AsTask().WaitAsync(deadline.Token);
                if (line is null) break;
                received += line.Length + 1;
                if (received > 1_048_576) return UsageResult.Failed("codex", "codexRead");
                switch (ResponseId(line, out var isError, out var hasResult))
                {
                    case 0 when !initialized:
                        if (isError || !hasResult) return UsageResult.Failed("codex", "codexRead");
                        initialized = true;
                        await Send(process, deadline.Token,
                            new { jsonrpc = "2.0", method = "initialized", @params = new { } },
                            new { jsonrpc = "2.0", id = 1, method = "account/read", @params = new { refreshToken = false } },
                            new { jsonrpc = "2.0", id = 2, method = "account/rateLimits/read", @params = new { } });
                        break;
                    case 1 when initialized: account = AccountMarker(line); break;
                    case 2 when initialized: rateLimits = line; break;
                }
            }
        }
        catch (Exception error) when (error is OperationCanceledException or IOException or InvalidOperationException) { }
        finally { Kill(process); }
        return account is null || rateLimits is null ? UsageResult.Failed("codex", "codexRead") : ParseCodex(account, rateLimits);
    }

    private static async Task Send(Process process, CancellationToken token, params object[] messages)
    {
        var payload = string.Concat(messages.Select(message => JsonSerializer.Serialize(message) + "\n"));
        // WaitAsync: a pipe write does not always stop for its token.
        await process.StandardInput.WriteAsync(payload.AsMemory(), token).WaitAsync(token);
        await process.StandardInput.FlushAsync(token).WaitAsync(token);
    }

    private static int? ResponseId(string line, out bool isError, out bool hasResult)
    {
        isError = hasResult = false;
        try
        {
            using var document = JsonDocument.Parse(line);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("id", out var id)) return null;
            isError = root.TryGetProperty("error", out _);
            hasResult = root.TryGetProperty("result", out var result) && result.ValueKind == JsonValueKind.Object;
            return id.ValueKind switch
            {
                JsonValueKind.Number when id.TryGetInt32(out var number) => number,
                JsonValueKind.String when int.TryParse(id.GetString(), out var number) => number,
                _ => null,
            };
        }
        catch (JsonException) { return null; }
    }

    /// <summary>The account answer reduced to whether it is signed in, so its email never goes further.</summary>
    private static string AccountMarker(string line)
    {
        try
        {
            using var document = JsonDocument.Parse(line);
            var root = document.RootElement;
            if (root.TryGetProperty("error", out _)) return """{"error":{}}""";
            if (!root.TryGetProperty("result", out var result) || result.ValueKind != JsonValueKind.Object || !result.TryGetProperty("account", out var account)) return "{}";
            return account.ValueKind switch
            {
                JsonValueKind.Null => """{"result":{"account":null}}""",
                JsonValueKind.Object => """{"result":{"account":{}}}""",
                _ => """{"result":{"account":"invalid"}}""",
            };
        }
        catch (JsonException) { return "{}"; }
    }

    /// <summary>The account must be signed in; the windows are the unified rateLimits (or rateLimitsByLimitId.codex
    /// when it is null or missing), never model-specific buckets.</summary>
    internal static UsageResult ParseCodex(string accountLine, string rateLimitsLine)
    {
        var invalid = UsageResult.Failed("codex", "codexInvalid");
        try
        {
            using var accountDocument = JsonDocument.Parse(accountLine);
            var accountEnvelope = accountDocument.RootElement;
            if (accountEnvelope.ValueKind != JsonValueKind.Object || accountEnvelope.TryGetProperty("error", out _)
                || !accountEnvelope.TryGetProperty("result", out var accountResult) || accountResult.ValueKind != JsonValueKind.Object
                || !accountResult.TryGetProperty("account", out var account))
                return invalid;
            if (account.ValueKind == JsonValueKind.Null) return UsageResult.Unavailable("codex");
            if (account.ValueKind != JsonValueKind.Object) return invalid;

            using var rateDocument = JsonDocument.Parse(rateLimitsLine);
            var rateEnvelope = rateDocument.RootElement;
            if (rateEnvelope.ValueKind != JsonValueKind.Object || rateEnvelope.TryGetProperty("error", out _)
                || !rateEnvelope.TryGetProperty("result", out var rate) || rate.ValueKind != JsonValueKind.Object
                || !(rate.TryGetProperty("rateLimits", out _) || rate.TryGetProperty("rateLimitsByLimitId", out _)))
                return invalid;

            JsonElement aggregate;
            if (rate.TryGetProperty("rateLimits", out var unified) && unified.ValueKind != JsonValueKind.Null)
            {
                if (unified.ValueKind != JsonValueKind.Object) return invalid;
                aggregate = unified;
            }
            else
            {
                if (!rate.TryGetProperty("rateLimitsByLimitId", out var byLimit) || byLimit.ValueKind == JsonValueKind.Null) return UsageResult.Unavailable("codex");
                if (byLimit.ValueKind != JsonValueKind.Object) return invalid;
                if (!byLimit.TryGetProperty("codex", out var codex)) return UsageResult.Unavailable("codex");
                if (codex.ValueKind != JsonValueKind.Object) return invalid;
                aggregate = codex;
            }

            var windows = new List<UsageWindow>();
            var percentagesInRange = true;
            foreach (var name in new[] { "primary", "secondary" })
            {
                if (!aggregate.TryGetProperty(name, out var raw) || raw.ValueKind == JsonValueKind.Null) continue;
                if (raw.ValueKind != JsonValueKind.Object || CodexWindow(raw, "codex." + name, ref percentagesInRange) is not { } window) return invalid;
                windows.Add(window);
            }
            if (windows.Count == 0) return UsageResult.Unavailable("codex");
            return new UsageResult("codex", "available", windows, Summary(aggregate, rate), ObservedAt: DateTimeOffset.UtcNow, PercentagesInRange: percentagesInRange);
        }
        catch (JsonException) { return invalid; }
    }

    private static UsageWindow? CodexWindow(JsonElement raw, string id, ref bool percentagesInRange)
    {
        if (Number(raw, "usedPercent") is not { } used || Number(raw, "windowDurationMins") is not { } duration || Number(raw, "resetsAt") is not { } resets) return null;
        if (duration <= 0 || duration >= long.MaxValue || resets < 0 || resets > LatestSeconds) return null;
        var minutes = (int)Math.Min(int.MaxValue, Math.Round(duration, MidpointRounding.AwayFromZero));
        if (minutes <= 0) return null;
        if (used is < 0 or > 100) percentagesInRange = false;
        var kind = minutes < 10_080 ? "window" : minutes == 10_080 ? "weekly" : "duration";
        return new UsageWindow(id, kind, minutes, (int)Math.Round(Math.Clamp(used, 0, 100), MidpointRounding.AwayFromZero), DateTimeOffset.UnixEpoch.AddSeconds(resets));
    }

    private static UsageSummary? Summary(JsonElement aggregate, JsonElement rate)
    {
        var plan = NonEmpty(aggregate, "planType");
        var unlimited = false;
        string? balance = null;
        if (aggregate.TryGetProperty("credits", out var credits) && credits.ValueKind == JsonValueKind.Object)
        {
            var has = credits.TryGetProperty("hasCredits", out var hasCredits) && hasCredits.ValueKind == JsonValueKind.True;
            unlimited = credits.TryGetProperty("unlimited", out var isUnlimited) && isUnlimited.ValueKind == JsonValueKind.True;
            if (has || unlimited) balance = NonEmpty(credits, "balance");
        }
        int? resetCredits = rate.TryGetProperty("rateLimitResetCredits", out var reset) && reset.ValueKind == JsonValueKind.Object
            && Number(reset, "availableCount") is { } count && count > 0 && count < int.MaxValue
            ? (int)Math.Round(count, MidpointRounding.AwayFromZero) : null;
        return plan is null && !unlimited && balance is null && resetCredits is null ? null : new UsageSummary(plan, unlimited, balance, resetCredits);
    }

    private static double? Number(JsonElement item, string key) =>
        item.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out var number) && double.IsFinite(number) ? number : null;

    private static string? NonEmpty(JsonElement item, string key) =>
        item.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String && value.GetString()!.Trim() is { Length: > 0 } text ? text : null;

    // Antigravity

    /// <summary>Runs the usage command in a throwaway folder whose BROWSER (and the open, xdg-open and browser
    /// launchers ahead on PATH) always fail, so a CLI that lost its login cannot open a browser while this runs in
    /// the background, with auto-update off. Its output is read up to 1 MB; more, a timeout or no exit is a failure.</summary>
    internal static async Task<UsageResult> FetchAntigravityAsync(string executable, string[] arguments, TimeSpan timeout, CancellationToken token)
    {
        string sandbox;
        try
        {
            sandbox = Directory.CreateTempSubdirectory("programa-agy-usage-").FullName;
            var bin = Directory.CreateDirectory(Path.Combine(sandbox, "bin")).FullName;
            foreach (var name in new[] { "open", "xdg-open", "browser" }) File.WriteAllText(Path.Combine(bin, name + ".cmd"), "@exit /b 1\r\n");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return UsageResult.Failed("antigravity", "antigravityRead"); }
        try
        {
            var bin = Path.Combine(sandbox, "bin");
            var environment = new Dictionary<string, string?>
            {
                ["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true",
                ["BROWSER"] = Path.Combine(bin, "browser.cmd"),
                ["PATH"] = bin + ";" + Environment.GetEnvironmentVariable("PATH"),
            };
            using var process = Start(executable, arguments, input: true, sandbox, environment);
            if (process is null) return UsageResult.Failed("antigravity", "antigravityRead");
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(timeout);
            try
            {
                // Nothing is typed in: stdin is closed at once, as macOS gives it the null device.
                process.StandardInput.Close();
                var output = new StringBuilder();
                var buffer = new char[16_384];
                var bytes = 0;
                while (true)
                {
                    // WaitAsync: a pipe read does not always stop for its token.
                    var read = await process.StandardOutput.ReadAsync(buffer, deadline.Token).AsTask().WaitAsync(deadline.Token);
                    if (read == 0) break;
                    output.Append(buffer, 0, read);
                    bytes += Encoding.UTF8.GetByteCount(buffer, 0, read);
                    if (bytes > 1_048_576) return UsageResult.Failed("antigravity", "antigravityRead");
                }
                await process.WaitForExitAsync(deadline.Token);
                return ParseAntigravity(output.ToString());
            }
            catch (Exception error) when (error is OperationCanceledException or IOException or InvalidOperationException)
            {
                return UsageResult.Failed("antigravity", "antigravityRead");
            }
            finally { Kill(process); }
        }
        finally
        {
            try { Directory.Delete(sandbox, recursive: true); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    /// <summary>Only a successful `usage` report's command.data.groups count; any other shape, a bucket that does
    /// not parse, or a repeated bucket id makes Antigravity unavailable rather than a guess.</summary>
    internal static UsageResult ParseAntigravity(string json)
    {
        var unavailable = UsageResult.Unavailable("antigravity");
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || Text(root, "status") != "SUCCESS"
                || !root.TryGetProperty("command", out var command) || command.ValueKind != JsonValueKind.Object || Text(command, "name") != "usage"
                || !command.TryGetProperty("data", out var data) || data.ValueKind != JsonValueKind.Object
                || !data.TryGetProperty("groups", out var groups) || groups.ValueKind != JsonValueKind.Array) return unavailable;
            var windows = new List<UsageWindow>();
            var seen = new HashSet<string>(StringComparer.Ordinal);
            DateTimeOffset? observedAt = DateTimeOffset.UtcNow;
            foreach (var group in groups.EnumerateArray())
            {
                if (group.ValueKind != JsonValueKind.Object || Text(group, "name") is not { } name
                    || !group.TryGetProperty("buckets", out var buckets) || buckets.ValueKind != JsonValueKind.Array) return unavailable;
                var label = ShortGroupLabel(name);
                foreach (var bucket in buckets.EnumerateArray())
                {
                    if (AntigravityWindow(bucket, label) is not { } window || !seen.Add(window.Id)) return unavailable;
                    var fraction = Number(bucket, "remaining_fraction");
                    var unused = Text(bucket, "reset_time") == "1970-01-01T00:00:00Z" && fraction == 1d;
                    if (fraction is not (>= 0d and <= 1d) || (window.ResetsAt is null && !unused))
                        observedAt = null;
                    windows.Add(window);
                }
            }
            return windows.Count == 0 ? unavailable : new UsageResult("antigravity", "available", windows, ObservedAt: observedAt);
        }
        catch (JsonException) { return unavailable; }
    }

    /// <summary>"Gemini Models" becomes "Gemini"; other names are kept as the CLI reports them.</summary>
    internal static string ShortGroupLabel(string name)
    {
        var trimmed = name.Trim();
        const string suffix = " models";
        return trimmed.Length > suffix.Length && trimmed.EndsWith(suffix, StringComparison.OrdinalIgnoreCase) ? trimmed[..^suffix.Length].Trim() : trimmed;
    }

    private static UsageWindow? AntigravityWindow(JsonElement bucket, string group)
    {
        if (bucket.ValueKind != JsonValueKind.Object || Text(bucket, "id") is not { Length: > 0 } id || Number(bucket, "remaining_fraction") is not { } fraction) return null;
        var used = (int)Math.Round((1 - Math.Clamp(fraction, 0, 1)) * 100, MidpointRounding.AwayFromZero);
        var resets = bucket.TryGetProperty("reset_time", out var raw) && raw.ValueKind == JsonValueKind.String
            && DateTimeOffset.TryParse(raw.GetString(), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var date) && date.ToUnixTimeSeconds() > 0
            ? date : (DateTimeOffset?)null;
        return Text(bucket, "window") switch
        {
            "weekly" => new UsageWindow($"antigravity.{id}", "weekly", 10_080, used, resets, group),
            "5h" => new UsageWindow($"antigravity.{id}", "duration", 300, used, resets, group),
            _ => Text(bucket, "name") is { Length: > 0 } name ? new UsageWindow($"antigravity.{id}", "named", 0, used, resets, group, name) : null,
        };
    }

    private static string? Text(JsonElement item, string key) =>
        item.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    // Processes

    private static Process? Start(string executable, IEnumerable<string> arguments, bool input, string? directory = null, IReadOnlyDictionary<string, string?>? environment = null)
    {
        var script = executable.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase) || executable.EndsWith(".bat", StringComparison.OrdinalIgnoreCase);
        var start = new ProcessStartInfo(script ? Environment.GetEnvironmentVariable("ComSpec") ?? "cmd.exe" : executable)
        {
            WorkingDirectory = directory ?? Home, CreateNoWindow = true, UseShellExecute = false,
            RedirectStandardOutput = true, RedirectStandardInput = input, StandardOutputEncoding = Encoding.UTF8,
        };
        if (script) foreach (var argument in new[] { "/d", "/c", executable }) start.ArgumentList.Add(argument);
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        foreach (var (key, value) in environment ?? new Dictionary<string, string?>()) start.Environment[key] = value;
        try { return Process.Start(start); }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException) { return null; }
    }

    private static void Kill(Process process)
    {
        try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
        catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception) { }
    }
}
