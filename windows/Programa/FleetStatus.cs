using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;

namespace Programa;

/// <summary>Fleet's GPU boxes as the Provider Usage panel shows them, as on macOS (Sources/FleetStatusMonitor.swift).</summary>
internal sealed record FleetSnapshot(IReadOnlyList<FleetSnapshot.Box> Boxes, IReadOnlyList<FleetSnapshot.StoppedBox> Stopped,
    FleetSnapshot.QueueSummary Queue, int InFlightCount, IReadOnlyList<FleetSnapshot.ScopeStatus> Scopes)
{
    internal sealed record Box(string Id, string Provider, int Slots, int BusySlots, IReadOnlyList<string> Models,
        double? TokensPerSecond, double? UsdPerHour)
    {
        /// <summary>Busy slots as a whole percentage of all slots, 0 with no slots.</summary>
        internal int UsedPercent => Slots <= 0 ? 0 : (int)Math.Clamp(Math.Floor(Math.Clamp(BusySlots, 0, Slots) * 100.0 / Slots), 0, 100);
    }

    /// <summary>A warm stopped box, wiped after <see cref="RemainingSeconds"/>.</summary>
    internal sealed record StoppedBox(string Id, string Provider, int RemainingSeconds, double? StorageUsdPerHour, string? Gpu);

    internal sealed record QueueSummary(int Waiting, int LongestWaitSeconds, int Refused);

    /// <summary>A security scope's readiness; Action "none" means it has what it needs.</summary>
    internal sealed record ScopeStatus(string Scope, string Action, int Boxes, int TotalSlots, int BusySlots);

    internal int TotalSlots => SaturatingSum(Boxes.Select(box => box.Slots));

    internal int BusySlots => SaturatingSum(Boxes.Select(box => box.BusySlots));

    internal double? TotalUsdPerHour => Boxes.Any(box => box.UsdPerHour is not null) ? Boxes.Sum(box => box.UsdPerHour ?? 0) : null;

    internal static int SaturatingSum(IEnumerable<int> values)
    {
        long sum = 0;
        foreach (var value in values) sum = Math.Min(sum + Math.Max(value, 0), int.MaxValue);
        return (int)sum;
    }
}

internal enum FleetError { Unreachable, Unauthorized, Invalid }

/// <summary>One read: Snapshot when Fleet answered, Error when it did not, neither when Fleet is not set up.</summary>
internal sealed record FleetResult(FleetSnapshot? Snapshot, FleetError? Error)
{
    internal static readonly FleetResult Unconfigured = new(null, null);
}

/// <summary>What the panel shows of Fleet. A refresh keeps the last snapshot on screen while it runs and after it fails.</summary>
internal abstract record FleetState
{
    internal sealed record Unconfigured : FleetState;
    internal sealed record Loading(FleetSnapshot? Previous) : FleetState;
    internal sealed record Loaded(FleetSnapshot Current) : FleetState;
    internal sealed record Failed(FleetError Error, FleetSnapshot? Previous) : FleetState;

    internal static readonly FleetState None = new Unconfigured();

    internal bool IsVisible => this is not Unconfigured;

    internal bool IsLoading => this is Loading;

    internal FleetSnapshot? Snapshot => this switch
    {
        Loading loading => loading.Previous,
        Loaded loaded => loaded.Current,
        Failed failed => failed.Previous,
        _ => null,
    };

    /// <summary>The state once <paramref name="result"/> arrives.</summary>
    internal FleetState With(FleetResult result) => result switch
    {
        { Snapshot: { } snapshot } => new Loaded(snapshot),
        { Error: { } error } => new Failed(error, Snapshot),
        _ => None,
    };
}

/// <summary>Reads Fleet's `GET {FLEET_INSTALL_URL}/boxes` with the key from %USERPROFILE%\.config\fleet\fleet.env,
/// or from FLEET_INSTALL_URL with DELEGATE_KEY or FLEET_KEY in the environment. Read only when the panel opens.</summary>
internal static class FleetStatus
{
    internal sealed record Configuration(Uri BoxesUrl, string ApiKey);

    private const int MaxEnvFileBytes = 64 * 1024;
    internal const int MaxResponseBytes = 256 * 1024;
    private static readonly TimeSpan RequestTimeout = TimeSpan.FromSeconds(6);

    internal static string DefaultEnvFile() =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config", "fleet", "fleet.env");

    /// <summary>HTTPS anywhere, plain HTTP only to 127.0.0.1, with no user info, query or fragment.</summary>
    internal static bool IsAllowedUrl(Uri url)
    {
        if (!url.IsAbsoluteUri || url.UserInfo.Length > 0 || url.Query.Length > 0 || url.Fragment.Length > 0 || url.Host.Length == 0)
            return false;
        if (url.Scheme == Uri.UriSchemeHttps) return true;
        return url.Scheme == Uri.UriSchemeHttp && url.Host == "127.0.0.1";
    }

    /// <summary>KEY=value lines; `export`, comments, and single or double quotes as a shell reads them.</summary>
    internal static Dictionary<string, string> ParseEnvFile(string contents)
    {
        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var rawLine in contents.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            var line = rawLine.Trim(' ', '\t');
            if (line.Length == 0 || line.StartsWith('#')) continue;
            if (line.StartsWith("export ", StringComparison.Ordinal)) line = line["export ".Length..].Trim(' ', '\t');
            var equals = line.IndexOf('=');
            if (equals < 0) continue;
            var key = line[..equals].Trim(' ', '\t');
            if (!IsEnvIdentifier(key)) continue;
            values[key] = ParseEnvValue(line[(equals + 1)..].Trim(' ', '\t'));
        }
        return values;
    }

    /// <summary>The URL and key, both from the file or both from the environment, so a key kept in the file is
    /// never sent to a host the environment names.</summary>
    internal static Configuration? LoadConfiguration(string? envFile = null, IReadOnlyDictionary<string, string?>? environment = null)
    {
        static string? NonEmpty(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();
        string? Env(string name) => environment is null ? Environment.GetEnvironmentVariable(name) : environment.GetValueOrDefault(name);

        var file = ReadEnvFile(envFile ?? DefaultEnvFile());
        (string Url, string Key)? pair = null;
        if (NonEmpty(file.GetValueOrDefault("FLEET_INSTALL_URL")) is { } fileUrl && NonEmpty(file.GetValueOrDefault("FLEET_KEY")) is { } fileKey)
            pair = (fileUrl, fileKey);
        else if (NonEmpty(Env("FLEET_INSTALL_URL")) is { } envUrl && (NonEmpty(Env("DELEGATE_KEY")) ?? NonEmpty(Env("FLEET_KEY"))) is { } envKey)
            pair = (envUrl, envKey);
        if (pair is not { } found || !Uri.TryCreate(found.Url, UriKind.Absolute, out var baseUrl) || !IsAllowedUrl(baseUrl))
            return null;
        var builder = new UriBuilder(baseUrl) { Path = baseUrl.AbsolutePath.TrimEnd('/') + "/boxes" };
        return IsAllowedUrl(builder.Uri) ? new Configuration(builder.Uri, found.Key) : null;
    }

    /// <summary>The file's values when it is a plain local file of at most 64 KB: not a link, device or cloud placeholder.</summary>
    private static Dictionary<string, string> ReadEnvFile(string path)
    {
        const FileAttributes recallOnOpen = (FileAttributes)0x00040000, recallOnRead = (FileAttributes)0x00400000;
        try
        {
            var info = new FileInfo(path);
            if (!info.Exists || info.Length > MaxEnvFileBytes ||
                (info.Attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.Device |
                    FileAttributes.Offline | recallOnOpen | recallOnRead)) != 0)
                return [];
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            var buffer = new byte[MaxEnvFileBytes + 1];
            var total = 0;
            int read;
            while (total < buffer.Length && (read = stream.Read(buffer, total, buffer.Length - total)) > 0) total += read;
            if (total > MaxEnvFileBytes) return [];
            return ParseEnvFile(new UTF8Encoding(false, true).GetString(buffer, 0, total));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or
            NotSupportedException or DecoderFallbackException)
        {
            return [];
        }
    }

    internal static async Task<FleetResult> FetchAsync(CancellationToken token, string? envFile = null,
        IReadOnlyDictionary<string, string?>? environment = null, HttpMessageHandler? handler = null)
    {
        if (LoadConfiguration(envFile, environment) is not { } config) return FleetResult.Unconfigured;
        using var client = new HttpClient(handler ?? new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false },
            disposeHandler: handler is null) { Timeout = RequestTimeout };
        using var request = new HttpRequestMessage(HttpMethod.Get, config.BoxesUrl);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", config.ApiKey);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        try
        {
            using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
            if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden) return new(null, FleetError.Unauthorized);
            if (!response.IsSuccessStatusCode) return new(null, FleetError.Unreachable);
            if (response.Content.Headers.ContentLength > MaxResponseBytes) return new(null, FleetError.Invalid);
            await using var body = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
            var buffer = new byte[MaxResponseBytes + 1];
            var total = 0;
            int read;
            while (total < buffer.Length && (read = await body.ReadAsync(buffer.AsMemory(total), token).ConfigureAwait(false)) > 0) total += read;
            if (total > MaxResponseBytes) return new(null, FleetError.Invalid);
            return Parse(buffer.AsSpan(0, total)) is { } snapshot ? new(snapshot, null) : new(null, FleetError.Invalid);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
        catch (Exception error) when (error is HttpRequestException or OperationCanceledException or IOException)
        {
            return new(null, FleetError.Unreachable);
        }
    }

    /// <summary>The `/boxes` answer, or null when it is not a JSON object with a `boxes` array.</summary>
    internal static FleetSnapshot? Parse(ReadOnlySpan<byte> data)
    {
        if (data.Length > MaxResponseBytes) return null;
        JsonDocument document;
        try { document = JsonDocument.Parse(data.ToArray()); }
        catch (JsonException) { return null; }
        using (document)
        {
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("boxes", out var rawBoxes) || rawBoxes.ValueKind != JsonValueKind.Array)
                return null;

            var boxes = new List<FleetSnapshot.Box>();
            foreach (var entry in rawBoxes.EnumerateArray())
            {
                if (Text(entry, "id") is not { } id || Text(entry, "provider") is not { } provider) continue;
                var busy = Property(entry, "busy") is { ValueKind: JsonValueKind.Array } busyList ? busyList.GetArrayLength() : Int(Property(entry, "busy")) ?? 0;
                var models = Property(entry, "models") is { ValueKind: JsonValueKind.Array } modelList &&
                    modelList.EnumerateArray().All(model => model.ValueKind == JsonValueKind.String)
                    ? modelList.EnumerateArray().Select(model => model.GetString()!).ToList()
                    : [];
                var hour = Property(entry, "hour");
                boxes.Add(new(id, provider, Math.Max(Int(Property(entry, "slots")) ?? 0, 0), Math.Max(busy, 0), models,
                    Double(hour is { ValueKind: JsonValueKind.Object } ? Property(hour.Value, "tok_per_sec") : null) ?? Double(Property(entry, "tok_per_sec")),
                    Double(Property(entry, "usd_per_hour"))));
            }

            var stopped = new List<FleetSnapshot.StoppedBox>();
            if (Property(root, "stopped") is { ValueKind: JsonValueKind.Array } rawStopped)
            {
                foreach (var entry in rawStopped.EnumerateArray())
                {
                    if (Text(entry, "id") is not { } id || Text(entry, "provider") is not { } provider) continue;
                    stopped.Add(new(id, provider, Math.Max(Int(Property(entry, "remaining_secs")) ?? 0, 0),
                        Double(Property(entry, "storage_usd_per_hour")), Text(entry, "gpu")));
                }
            }

            var advice = Property(root, "advice") is { ValueKind: JsonValueKind.Object } adviceObject ? adviceObject : (JsonElement?)null;
            FleetSnapshot.QueueSummary queue;
            if (Property(root, "queue") is { ValueKind: JsonValueKind.Object } rawQueue)
            {
                var longest = Items(Property(rawQueue, "next")).Select(item => Int(Property(item, "waited_secs")) ?? 0).DefaultIfEmpty(0).Max();
                var refused = FleetSnapshot.SaturatingSum(Items(Property(rawQueue, "refused")).Select(item => Int(Property(item, "calls")) ?? 0));
                queue = new(Math.Max(Int(Property(rawQueue, "waiting")) ?? 0, 0), Math.Max(longest, 0), refused);
            }
            else
            {
                var metrics = Metrics(advice, "security-min");
                queue = new(Math.Max(Int(Metric(metrics, "waiting")) ?? 0, 0), Math.Max(Int(Metric(metrics, "longest_wait_secs")) ?? 0, 0),
                    Math.Max(Int(Metric(metrics, "refused")) ?? 0, 0));
            }

            var inFlight = Property(root, "in_flight") is { ValueKind: JsonValueKind.Array } inFlightList ? inFlightList.GetArrayLength() : 0;

            var scopes = new List<FleetSnapshot.ScopeStatus>();
            foreach (var scope in new[] { "security-min", "security-max" })
            {
                if (advice is not { } adviceRoot || Property(adviceRoot, scope) is not { ValueKind: JsonValueKind.Object } scopeObject ||
                    Text(scopeObject, "action") is not { } action) continue;
                var metrics = Metrics(advice, scope);
                scopes.Add(new(scope, action, Math.Max(Int(Metric(metrics, "boxes")) ?? 0, 0),
                    Math.Max(Int(Metric(metrics, "total_slots")) ?? 0, 0), Math.Max(Int(Metric(metrics, "busy_slots")) ?? 0, 0)));
            }

            return new FleetSnapshot(boxes, stopped, queue, inFlight, scopes);
        }
    }

    private static JsonElement? Property(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value) ? value : null;

    private static string? Text(JsonElement element, string name) =>
        Property(element, name) is { ValueKind: JsonValueKind.String } value && value.GetString() is { Length: > 0 } text ? text : null;

    private static IEnumerable<JsonElement> Items(JsonElement? element) =>
        element is { ValueKind: JsonValueKind.Array } array ? array.EnumerateArray().Where(item => item.ValueKind == JsonValueKind.Object) : [];

    private static JsonElement? Metrics(JsonElement? advice, string scope) =>
        advice is { } root && Property(root, scope) is { ValueKind: JsonValueKind.Object } scopeObject &&
        Property(scopeObject, "metrics") is { ValueKind: JsonValueKind.Object } metrics ? metrics : null;

    private static JsonElement? Metric(JsonElement? metrics, string name) => metrics is { } value ? Property(value, name) : null;

    /// <summary>A JSON number as an int, truncated and clamped; null for anything else, booleans included.</summary>
    private static int? Int(JsonElement? element)
    {
        if (element is not { ValueKind: JsonValueKind.Number } number) return null;
        if (number.TryGetInt64(out var whole)) return (int)Math.Clamp(whole, int.MinValue, int.MaxValue);
        var value = number.GetDouble();
        return double.IsFinite(value) ? (int)Math.Clamp(Math.Truncate(value), int.MinValue, int.MaxValue) : null;
    }

    private static double? Double(JsonElement? element) =>
        element is { ValueKind: JsonValueKind.Number } number && number.TryGetDouble(out var value) && double.IsFinite(value) ? value : null;

    private static bool IsEnvIdentifier(string key) =>
        key.Length > 0 && (char.IsLetter(key[0]) || key[0] == '_') && key.All(character => char.IsLetterOrDigit(character) || character == '_');

    private static string ParseEnvValue(string raw)
    {
        if (raw.StartsWith('"'))
        {
            var result = new StringBuilder();
            var escaped = false;
            foreach (var character in raw.AsSpan(1))
            {
                if (escaped)
                {
                    if (character is not ('"' or '\\')) result.Append('\\');
                    result.Append(character);
                    escaped = false;
                }
                else if (character == '\\') escaped = true;
                else if (character == '"') return result.ToString();
                else result.Append(character);
            }
            return result.ToString();
        }
        if (raw.StartsWith('\''))
        {
            var closing = raw.IndexOf('\'', 1);
            return closing < 0 ? raw[1..] : raw[1..closing];
        }
        var hash = raw.IndexOf('#');
        return (hash < 0 ? raw : raw[..hash]).Trim(' ', '\t');
    }

    /// <summary>"2 boxes · 3/8 slots · $1.20/hr", "1 warm" or "No boxes running". <paramref name="text"/> looks up a string.</summary>
    internal static string SummaryText(FleetSnapshot snapshot, Func<string, string> text)
    {
        if (snapshot.Boxes.Count > 0)
        {
            var parts = new List<string>
            {
                snapshot.Boxes.Count == 1 ? text("UsageFleetOneBox") : Format(text("UsageFleetManyBoxes"), snapshot.Boxes.Count),
                Format(text("UsageFleetSlots"), snapshot.BusySlots, snapshot.TotalSlots),
            };
            if (snapshot.TotalUsdPerHour is { } rate) parts.Add(Rate(rate));
            return string.Join(" · ", parts);
        }
        if (snapshot.Stopped.Count > 0)
            return snapshot.Stopped.Count == 1 ? text("UsageFleetOneWarm") : Format(text("UsageFleetManyWarm"), snapshot.Stopped.Count);
        return text("UsageFleetNoBoxes");
    }

    /// <summary>"42.0 tok/s · $0.60/hr · model-a, model-b", or null with nothing to show.</summary>
    internal static string? BoxDetailText(FleetSnapshot.Box box)
    {
        var parts = new List<string>();
        if (box.TokensPerSecond is { } tokens) parts.Add(string.Format(CultureInfo.InvariantCulture, "{0:0.0} tok/s", tokens));
        if (box.UsdPerHour is { } usd) parts.Add(Rate(usd));
        if (box.Models.Count > 0) parts.Add(string.Join(", ", box.Models));
        return parts.Count == 0 ? null : string.Join(" · ", parts);
    }

    /// <summary>"3 waiting (2m max) · 1 refused", or null when nothing waits or was refused.</summary>
    internal static string? QueueText(FleetSnapshot.QueueSummary queue, Func<string, string> text)
    {
        var parts = new List<string>();
        if (queue.Waiting > 0)
            parts.Add(queue.LongestWaitSeconds > 0
                ? Format(text("UsageFleetQueueWaitingWithMax"), queue.Waiting, DurationText(queue.LongestWaitSeconds, text))
                : Format(text("UsageFleetQueueWaiting"), queue.Waiting));
        if (queue.Refused > 0) parts.Add(Format(text("UsageFleetQueueRefused"), queue.Refused));
        return parts.Count == 0 ? null : string.Join(" · ", parts);
    }

    /// <summary>Seconds under a minute, then whole minutes, then whole hours.</summary>
    internal static string DurationText(int seconds, Func<string, string> text)
    {
        var clamped = Math.Max(seconds, 0);
        if (clamped < 60) return Format(text("UsageFleetSeconds"), clamped);
        var minutes = clamped / 60;
        return minutes < 60 ? Format(text("UsageResetMinutes"), minutes) : Format(text("UsageResetHours"), minutes / 60);
    }

    /// <summary>"ready" when a scope has boxes and needs nothing, "busy" when it has boxes but wants more, else "cold".</summary>
    internal static string ScopeReadiness(FleetSnapshot.ScopeStatus scope) => scope.Boxes <= 0 ? "cold" : scope.Action == "none" ? "ready" : "busy";

    private static string Rate(double usdPerHour) => string.Format(CultureInfo.InvariantCulture, "${0:0.00}/hr", usdPerHour);

    private static string Format(string format, params object[] values) => string.Format(CultureInfo.CurrentCulture, format, values);
}
