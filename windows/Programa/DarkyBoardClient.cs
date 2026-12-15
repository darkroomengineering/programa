using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Programa;

// The HTTP client for Darky's shared agent board (`/board/v1/*`), as on macOS (Sources/DarkyBoardClient.swift):
// bearer auth, one explicit Content-Length, a strict per-verb field allowlist, a 512 KiB body cap, and a
// base URL limited to IPv4 loopback, Tailscale or HTTPS. The transport is injectable so tests use a fake.

internal enum DarkyBoardConfigErrorKind { MissingUrl, MissingToken, InvalidUrl, DisallowedHost, InvalidToken, InvalidChannel }

internal sealed class DarkyBoardConfigException(DarkyBoardConfigErrorKind kind, string message) : Exception(message)
{
    public DarkyBoardConfigErrorKind Kind { get; } = kind;

    internal static DarkyBoardConfigException MissingUrl() => new(DarkyBoardConfigErrorKind.MissingUrl, "Darky board token is set without PROGRAMA_DARKY_BOARD_URL / DARKY_BOARD_URL");
    internal static DarkyBoardConfigException MissingToken() => new(DarkyBoardConfigErrorKind.MissingToken, "Darky board URL is set without PROGRAMA_DARKY_BOARD_TOKEN / DARKY_BOARD_TOKEN");
    internal static DarkyBoardConfigException InvalidUrl(string detail) => new(DarkyBoardConfigErrorKind.InvalidUrl, $"Invalid Darky board URL: {detail}");
    internal static DarkyBoardConfigException DisallowedHost(string host) => new(DarkyBoardConfigErrorKind.DisallowedHost, $"Disallowed Darky board host for plain HTTP or bind address: {host}");
    internal static DarkyBoardConfigException InvalidToken(string detail) => new(DarkyBoardConfigErrorKind.InvalidToken, $"Invalid Darky board bearer token: {detail}");
    internal static DarkyBoardConfigException InvalidChannel(string detail) => new(DarkyBoardConfigErrorKind.InvalidChannel, $"Invalid Darky board channel: {detail}");
}

internal sealed class DarkyBoardConfig
{
    internal static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(5);
    internal const int MaxTokenLength = 200;

    /// <summary>The validated base URL without a trailing slash.</summary>
    internal string BaseUrl { get; }
    internal string BearerToken { get; }
    internal string? DefaultChannel { get; }
    internal TimeSpan RequestTimeout { get; }

    internal DarkyBoardConfig(string baseUrl, string bearerToken, string? defaultChannel = null, TimeSpan? requestTimeout = null)
    {
        BaseUrl = ValidateBaseUrl(baseUrl);
        BearerToken = ValidateBearerToken(bearerToken);
        var channel = defaultChannel?.Trim();
        if (!string.IsNullOrEmpty(channel))
        {
            if (!PrintableAscii(channel)) throw DarkyBoardConfigException.InvalidChannel("channel must contain printable ASCII without whitespace");
            DefaultChannel = channel;
        }
        RequestTimeout = Max(TimeSpan.FromSeconds(0.5), requestTimeout ?? DefaultTimeout);
    }

    private static TimeSpan Max(TimeSpan a, TimeSpan b) => a >= b ? a : b;

    private static bool PrintableAscii(string text) => Encoding.UTF8.GetBytes(text).All(b => b is >= 0x21 and <= 0x7E);

    /// <summary>The board URL and token come from the environment, as on macOS: neither set is standalone
    /// offline mode (null); one without the other, or an invalid value, fails closed.</summary>
    internal static DarkyBoardConfig? FromEnvironment(IReadOnlyDictionary<string, string> env)
    {
        var rawUrl = FirstNonEmpty(env, "PROGRAMA_DARKY_BOARD_URL", "DARKY_BOARD_URL");
        var rawToken = FirstPresentNonEmpty(env, "PROGRAMA_DARKY_BOARD_TOKEN", "DARKY_BOARD_TOKEN");
        var rawChannel = FirstNonEmpty(env, "PROGRAMA_DARKY_BOARD_CHANNEL", "DARKY_BOARD_CHANNEL");
        if (rawUrl is null && rawToken is null) return null;
        if (rawUrl is null) throw DarkyBoardConfigException.MissingUrl();
        if (rawToken is null) throw DarkyBoardConfigException.MissingToken();
        return new DarkyBoardConfig(rawUrl, rawToken, rawChannel);
    }

    /// <summary>The process environment, which Windows compares without case.</summary>
    internal static IReadOnlyDictionary<string, string> ProcessEnvironment()
    {
        var env = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (System.Collections.DictionaryEntry entry in Environment.GetEnvironmentVariables())
            if (entry.Key is string key && entry.Value is string value) env[key] = value;
        return env;
    }

    private static string? FirstNonEmpty(IReadOnlyDictionary<string, string> env, params string[] keys)
    {
        foreach (var key in keys)
            if (env.TryGetValue(key, out var value) && value.Trim() is { Length: > 0 } trimmed) return trimmed;
        return null;
    }

    /// <summary>Keeps raw characters (control characters too) so <see cref="ValidateBearerToken"/> rejects them.</summary>
    private static string? FirstPresentNonEmpty(IReadOnlyDictionary<string, string> env, params string[] keys)
    {
        foreach (var key in keys)
            if (env.TryGetValue(key, out var value) && value.Length > 0) return value;
        return null;
    }

    /// <summary>Only `http://` to IPv4 loopback (127.0.0.0/8) or Tailscale CGNAT (100.64.0.0/10), or `https://`
    /// to a valid host. Rejects 0.0.0.0, plain LAN or public HTTP, IPv6 plain HTTP, userinfo, query and fragment.</summary>
    internal static string ValidateBaseUrl(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 0) throw DarkyBoardConfigException.InvalidUrl("URL cannot be empty");
        if (Encoding.UTF8.GetBytes(trimmed).Any(b => b < 0x20 || b == 0x7F)) throw DarkyBoardConfigException.InvalidUrl("URL contains control characters");
        var schemeEnd = trimmed.IndexOf("://", StringComparison.Ordinal);
        if (schemeEnd <= 0) throw DarkyBoardConfigException.InvalidUrl("scheme must be http or https");
        var scheme = trimmed[..schemeEnd].ToLowerInvariant();
        if (scheme is not ("http" or "https")) throw DarkyBoardConfigException.InvalidUrl("scheme must be http or https");

        var rest = trimmed[(schemeEnd + 3)..];
        var authorityEnd = rest.IndexOfAny(['/', '?', '#']);
        var authority = authorityEnd < 0 ? rest : rest[..authorityEnd];
        var path = authorityEnd < 0 ? "" : rest[authorityEnd..];
        if (authority.Contains('@')) throw DarkyBoardConfigException.InvalidUrl("URL must not embed credentials");
        if (path.Contains('?') || path.Contains('#')) throw DarkyBoardConfigException.InvalidUrl("base URL must not include query or fragment");

        string host;
        string? portText = null;
        if (authority.StartsWith('['))
        {
            var close = authority.IndexOf(']');
            if (close < 0) throw DarkyBoardConfigException.InvalidUrl("malformed URL");
            host = authority[1..close];
            var after = authority[(close + 1)..];
            if (after.Length > 0) portText = after.StartsWith(':') ? after[1..] : throw DarkyBoardConfigException.InvalidUrl("malformed URL");
        }
        else
        {
            var colon = authority.LastIndexOf(':');
            host = colon < 0 ? authority : authority[..colon];
            if (colon >= 0) portText = authority[(colon + 1)..];
        }
        host = host.ToLowerInvariant();
        if (host.Length == 0) throw DarkyBoardConfigException.InvalidUrl("URL must include a host");
        if (host == "0.0.0.0") throw DarkyBoardConfigException.DisallowedHost(host);
        if (scheme == "http" && !IsAllowedPlainHttpHost(host)) throw DarkyBoardConfigException.DisallowedHost(host);
        if (Uri.CheckHostName(host) == UriHostNameType.Unknown) throw DarkyBoardConfigException.InvalidUrl("malformed URL");
        if (portText is not null)
        {
            if (portText.Length == 0 || !portText.All(char.IsAsciiDigit)) throw DarkyBoardConfigException.InvalidUrl("malformed URL");
            if (!int.TryParse(portText, NumberStyles.None, CultureInfo.InvariantCulture, out var port) || port is < 1 or > 65535)
                throw DarkyBoardConfigException.InvalidUrl("port out of range");
        }

        var normalized = $"{scheme}://{(host.Contains(':') ? $"[{host}]" : host)}{(portText is null ? "" : $":{portText}")}{path.TrimEnd('/')}";
        if (!Uri.TryCreate(normalized, UriKind.Absolute, out _)) throw DarkyBoardConfigException.InvalidUrl("could not normalize URL");
        return normalized;
    }

    internal static bool IsAllowedPlainHttpHost(string host)
    {
        var parts = host.Split('.');
        if (parts.Length != 4) return false;
        var octets = new int[4];
        for (var i = 0; i < 4; i++)
        {
            var part = parts[i];
            if (part.Length is 0 or > 3 || !part.All(char.IsAsciiDigit)) return false;
            if (part.Length > 1 && part[0] == '0') return false;
            if (!int.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out octets[i]) || octets[i] > 255) return false;
        }
        // 127.0.0.0/8 (IPv4 loopback) and 100.64.0.0/10 (Tailscale CGNAT: 100.64.0.0 to 100.127.255.255).
        return octets[0] == 127 || (octets[0] == 100 && octets[1] is >= 64 and <= 127);
    }

    /// <summary>Darky's token rules, and no header injection.</summary>
    internal static string ValidateBearerToken(string raw)
    {
        if (Encoding.UTF8.GetBytes(raw).Any(b => b < 0x20 || b == 0x7F)) throw DarkyBoardConfigException.InvalidToken("token must not contain control characters");
        var trimmed = raw.Trim(' ');
        if (trimmed.Length == 0) throw DarkyBoardConfigException.InvalidToken("token cannot be empty");
        var bytes = Encoding.UTF8.GetBytes(trimmed);
        if (bytes.Length > MaxTokenLength) throw DarkyBoardConfigException.InvalidToken($"token exceeds {MaxTokenLength} bytes");
        if (!bytes.All(b => b is >= 0x21 and <= 0x7E)) throw DarkyBoardConfigException.InvalidToken("token must contain only printable ASCII without whitespace");
        return trimmed;
    }
}

// MARK: Transport

internal sealed record DarkyBoardRequest(string Method, string Url, IReadOnlyDictionary<string, string> Headers, byte[]? Body, TimeSpan Timeout)
{
    internal string? Header(string name) => Headers.TryGetValue(name, out var value) ? value : null;
}

internal sealed class DarkyBoardHttpResponse
{
    internal int StatusCode { get; }
    internal IReadOnlyDictionary<string, string> Headers { get; }
    internal byte[] Body { get; }

    internal DarkyBoardHttpResponse(int statusCode, IReadOnlyDictionary<string, string>? headers = null, byte[]? body = null)
    {
        StatusCode = statusCode;
        Headers = new Dictionary<string, string>(headers ?? new Dictionary<string, string>(), StringComparer.OrdinalIgnoreCase);
        Body = body ?? [];
    }

    internal string? Header(string name) => Headers.TryGetValue(name, out var value) ? value : null;
}

internal interface IDarkyBoardTransport
{
    Task<DarkyBoardHttpResponse> SendAsync(DarkyBoardRequest request);
}

/// <summary>System.Net.Http, with no cookies and no redirects: the bearer token goes only to the configured URL.</summary>
internal sealed class HttpClientDarkyBoardTransport : IDarkyBoardTransport, IDisposable
{
    private readonly HttpClient _http = new(new SocketsHttpHandler { UseCookies = false, AllowAutoRedirect = false }) { Timeout = Timeout.InfiniteTimeSpan };

    public async Task<DarkyBoardHttpResponse> SendAsync(DarkyBoardRequest request)
    {
        using var message = new HttpRequestMessage(new HttpMethod(request.Method), request.Url);
        foreach (var (name, value) in request.Headers)
            if (!name.StartsWith("Content-", StringComparison.OrdinalIgnoreCase)) message.Headers.TryAddWithoutValidation(name, value);
        if (request.Body is { } body)
        {
            var content = new ByteArrayContent(body);
            content.Headers.TryAddWithoutValidation("Content-Type", request.Header("Content-Type") ?? "application/json");
            content.Headers.ContentLength = body.Length;
            message.Content = content;
        }
        using var timeout = new CancellationTokenSource(request.Timeout);
        try
        {
            using var response = await _http.SendAsync(message, HttpCompletionOption.ResponseContentRead, timeout.Token).ConfigureAwait(false);
            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var header in response.Headers.Concat(response.Content.Headers)) headers[header.Key] = string.Join(", ", header.Value);
            return new DarkyBoardHttpResponse((int)response.StatusCode, headers, await response.Content.ReadAsByteArrayAsync(timeout.Token).ConfigureAwait(false));
        }
        catch (OperationCanceledException) when (timeout.IsCancellationRequested)
        {
            throw new TimeoutException("The board request timed out.");
        }
    }

    public void Dispose() => _http.Dispose();
}

// MARK: Errors

internal enum DarkyBoardClientErrorKind
{
    InvalidTaskId, InvalidRequest, BodyTooLarge, Unauthorized, Forbidden, NotFound, Conflict,
    RateLimited, ServerUnavailable, HttpError, InvalidResponse, TransportFailure,
}

internal sealed class DarkyBoardClientException(DarkyBoardClientErrorKind kind, string message, string? code = null, int? statusCode = null, int? retryAfter = null) : Exception(message)
{
    public DarkyBoardClientErrorKind Kind { get; } = kind;
    /// <summary>The board's `error` code (or `http_<status>`) for a failed response.</summary>
    public string? Code { get; } = code;
    public int? StatusCode { get; } = statusCode;
    public int? RetryAfter { get; } = retryAfter;
    /// <summary>For <see cref="DarkyBoardClientErrorKind.InvalidTaskId"/>, the rejected id; for BodyTooLarge, the size.</summary>
    public string? Detail { get; init; }
}

// MARK: Wire models

internal static class BoardJson
{
    internal static string? Str(JsonNode? node) => node is JsonValue v && v.TryGetValue<string>(out var text) ? text : null;

    /// <summary>An integer, or a string that holds one; never a fractional number.</summary>
    internal static long? Int64(JsonNode? node)
    {
        if (node is not JsonValue v) return null;
        if (v.GetValueKind() == JsonValueKind.Number) return v.TryGetValue<long>(out var number) ? number : null;
        return Str(node) is { } text && long.TryParse(text, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var parsed) ? parsed : null;
    }

    internal static int? Int(JsonNode? node) => Int64(node) is { } value && value is >= int.MinValue and <= int.MaxValue ? (int)value : null;

    internal static bool? Bool(JsonNode? node) => node is JsonValue v && v.GetValueKind() is JsonValueKind.True or JsonValueKind.False && v.TryGetValue<bool>(out var flag) ? flag : null;

    internal static List<string> StringArray(JsonNode? node) =>
        node is JsonArray items ? items.Select(Str).OfType<string>().ToList() : [];

    /// <summary>A string, or an integer rendered as one (board ids arrive as either).</summary>
    internal static string? Identifier(JsonNode? node) =>
        node is JsonValue v && v.GetValueKind() == JsonValueKind.Number ? (v.TryGetValue<long>(out var number) ? number.ToString(CultureInfo.InvariantCulture) : null) : Str(node);

    internal static JsonObject Clone(JsonObject node) => (JsonObject)node.DeepClone();

    private static readonly JsonWriterOptions SortedWriter = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    /// <summary>The request body: compact UTF-8 with every object's keys sorted.</summary>
    internal static byte[] EncodeSorted(JsonNode? node)
    {
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream, SortedWriter)) WriteSorted(writer, node);
        return stream.ToArray();
    }

    private static void WriteSorted(Utf8JsonWriter writer, JsonNode? node)
    {
        switch (node)
        {
            case null:
                writer.WriteNullValue();
                break;
            case JsonObject members:
                writer.WriteStartObject();
                foreach (var (key, value) in members.OrderBy(member => member.Key, StringComparer.Ordinal))
                {
                    writer.WritePropertyName(key);
                    WriteSorted(writer, value);
                }
                writer.WriteEndObject();
                break;
            case JsonArray items:
                writer.WriteStartArray();
                foreach (var item in items) WriteSorted(writer, item);
                writer.WriteEndArray();
                break;
            default:
                node.WriteTo(writer);
                break;
        }
    }
}

internal sealed class DarkyBoardActor
{
    internal string Name { get; }
    internal DarkyBoardActor(JsonObject raw)
    {
        Name = BoardJson.Str(raw["name"]) is { Length: > 0 } name ? name : throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidResponse, "Actor response missing name");
    }
}

internal sealed class DarkyBoardTask
{
    internal string Id { get; }
    internal string? Channel { get; }
    internal string? Title { get; }
    internal string? Body { get; }
    internal string? Status { get; }
    internal IReadOnlyList<string> Labels { get; }
    internal string? LinearIssue { get; }
    internal int Attempt { get; }
    internal string? LeaseToken { get; }
    internal string? LeaseExpiresAt { get; }
    internal string? ClaimedBy { get; }
    internal string? IdempotencyKey { get; }
    internal bool Replayed { get; }
    internal JsonNode? Result { get; }
    internal JsonObject Raw { get; }

    internal DarkyBoardTask(JsonObject raw)
    {
        Id = BoardJson.Identifier(raw["id"]) is { Length: > 0 } id ? id : throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidResponse, "Task response missing id");
        Channel = BoardJson.Str(raw["channel"]);
        Title = BoardJson.Str(raw["title"]);
        Body = BoardJson.Str(raw["body"]);
        Status = BoardJson.Str(raw["status"]);
        Labels = BoardJson.StringArray(raw["labels"]);
        LinearIssue = BoardJson.Str(raw["linear_issue"]);
        Attempt = BoardJson.Int(raw["attempt"]) ?? BoardJson.Int(raw["attempts"]) ?? 0;
        LeaseToken = BoardJson.Str(raw["lease_token"]);
        LeaseExpiresAt = BoardJson.Str(raw["lease_expires_at"]);
        ClaimedBy = BoardJson.Str(raw["claimed_by"]) ?? BoardJson.Str(raw["holder"]) ?? BoardJson.Str(raw["owner"]);
        IdempotencyKey = BoardJson.Str(raw["idempotency_key"]);
        Replayed = BoardJson.Bool(raw["replayed"]) ?? false;
        Result = raw["result"];
        Raw = raw;
    }

    internal JsonObject Json() => BoardJson.Clone(Raw);
}

internal sealed class DarkyBoardPost
{
    internal JsonObject Raw { get; }
    internal string? Id { get; }
    internal string? TaskId { get; }
    internal string Body { get; }
    internal JsonNode? Payload { get; }
    internal string? PayloadSchema { get; }
    internal bool IsInternal { get; }

    internal DarkyBoardPost(JsonObject raw)
    {
        Raw = raw;
        Id = BoardJson.Identifier(raw["id"]);
        TaskId = BoardJson.Identifier(raw["task_id"]);
        Body = BoardJson.Str(raw["body"]) ?? "";
        Payload = raw["payload"];
        PayloadSchema = BoardJson.Str(raw["payload_schema"]);
        IsInternal = BoardJson.Bool(raw["internal"]) ?? false;
    }

    internal JsonObject Json() => BoardJson.Clone(Raw);
}

internal sealed record DarkyBoardCreateTaskRequest(
    string Channel,
    string Title,
    string? Body = null,
    IReadOnlyList<string>? Labels = null,
    string? LinearIssue = null,
    IReadOnlyList<long>? Deps = null,
    int? DelaySeconds = null,
    int? MaxAttempts = null,
    string? ResultSchema = null,
    bool? ExcludeDepVendors = null,
    string? IdempotencyKey = null,
    bool? RequireAssignment = null);

// MARK: Client

internal sealed class DarkyBoardClient
{
    internal const int MaxBodyBytes = 512 * 1024;

    /// <summary>Exact allowed field sets, matching `_FIELDS` in Darky's `agent_board/api.py`.</summary>
    internal static readonly IReadOnlyDictionary<string, IReadOnlySet<string>> AllowedFields = new Dictionary<string, IReadOnlySet<string>>
    {
        ["create"] = new HashSet<string> { "channel", "title", "body", "labels", "linear_issue", "deps", "delay_seconds", "max_attempts", "result_schema", "exclude_dep_vendors", "idempotency_key", "require_assignment" },
        ["claim"] = new HashSet<string> { "channel", "labels", "lease_seconds", "wait" },
        ["renew"] = new HashSet<string> { "lease_token", "lease_seconds" },
        ["posts"] = new HashSet<string> { "lease_token", "body", "payload", "payload_schema", "internal" },
        ["complete"] = new HashSet<string> { "lease_token", "result", "schema", "receipt" },
        ["fail"] = new HashSet<string> { "lease_token", "error", "final" },
    };

    internal DarkyBoardConfig Config { get; }
    private readonly IDarkyBoardTransport _transport;

    internal DarkyBoardClient(DarkyBoardConfig config, IDarkyBoardTransport? transport = null)
    {
        Config = config;
        _transport = transport ?? new HttpClientDarkyBoardTransport();
    }

    /// <summary>A task id is 1 to 18 digits, so it can never escape the path it is put in.</summary>
    internal static string ValidateTaskId(string taskId)
    {
        var trimmed = taskId.Trim();
        if (trimmed.Length is 0 or > 18 || !trimmed.All(char.IsAsciiDigit))
            throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidTaskId, $"Invalid board task id: {taskId}") { Detail = taskId };
        return trimmed;
    }

    // MARK: Endpoints

    internal async Task<DarkyBoardActor> MeAsync() =>
        new(await SendJsonAsync("GET", "/board/v1/me", expected: [200]).ConfigureAwait(false));

    internal async Task<DarkyBoardTask> CreateTaskAsync(DarkyBoardCreateTaskRequest request)
    {
        var fields = new JsonObject { ["channel"] = request.Channel, ["title"] = request.Title };
        if (request.Body is { } body) fields["body"] = body;
        if (request.Labels is { } labels) fields["labels"] = new JsonArray(labels.Select(label => (JsonNode?)label).ToArray());
        if (request.LinearIssue is { } linearIssue) fields["linear_issue"] = linearIssue;
        if (request.Deps is { } deps) fields["deps"] = new JsonArray(deps.Select(dep => (JsonNode?)dep).ToArray());
        if (request.DelaySeconds is { } delay) fields["delay_seconds"] = delay;
        if (request.MaxAttempts is { } maxAttempts) fields["max_attempts"] = maxAttempts;
        if (request.ResultSchema is { } resultSchema) fields["result_schema"] = resultSchema;
        if (request.ExcludeDepVendors is { } exclude) fields["exclude_dep_vendors"] = exclude;
        if (request.IdempotencyKey is { } key)
        {
            if (string.IsNullOrWhiteSpace(key)) throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidRequest, "idempotency_key cannot be empty");
            fields["idempotency_key"] = key;
        }
        if (request.RequireAssignment is { } require) fields["require_assignment"] = require;
        return new(await SendJsonAsync("POST", "/board/v1/tasks", bodyVerb: "create", bodyFields: fields, expected: [200, 201]).ConfigureAwait(false));
    }

    internal async Task<List<DarkyBoardTask>> ListTasksAsync(string? channel = null, string? status = null, IReadOnlyList<string>? labels = null, int limit = 50)
    {
        var query = new List<(string, string)>();
        if (!string.IsNullOrEmpty(channel)) query.Add(("channel", channel));
        if (!string.IsNullOrEmpty(status)) query.Add(("status", status));
        foreach (var label in labels ?? []) if (label.Length > 0) query.Add(("label", label));
        query.Add(("limit", Math.Max(1, limit).ToString(CultureInfo.InvariantCulture)));
        var response = await SendJsonAsync("GET", "/board/v1/tasks", query, expected: [200]).ConfigureAwait(false);
        if (response["tasks"] is not JsonArray tasks) throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidResponse, "listTasks response missing tasks array");
        return tasks.Select(task => task is JsonObject entry
            ? new DarkyBoardTask(entry)
            : throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidResponse, "listTasks entry must be a JSON object")).ToList();
    }

    internal async Task<DarkyBoardTask> GetTaskAsync(string id, int postsAfter = 0, int postsLimit = 50)
    {
        var validId = ValidateTaskId(id);
        var query = new List<(string, string)>
        {
            ("posts_after", Math.Max(0, postsAfter).ToString(CultureInfo.InvariantCulture)),
            ("posts_limit", Math.Max(1, postsLimit).ToString(CultureInfo.InvariantCulture)),
        };
        return new(await SendJsonAsync("GET", $"/board/v1/tasks/{validId}", query, expected: [200]).ConfigureAwait(false));
    }

    /// <summary>The next queued task, or null when there is none.</summary>
    internal async Task<DarkyBoardTask?> ClaimAsync(string channel, IReadOnlyList<string>? labels = null, int leaseSeconds = 600, int wait = 0)
    {
        var fields = new JsonObject { ["channel"] = channel, ["lease_seconds"] = Math.Max(1, leaseSeconds), ["wait"] = Math.Max(0, wait) };
        if (labels is { Count: > 0 }) fields["labels"] = new JsonArray(labels.Select(label => (JsonNode?)label).ToArray());
        var timeout = wait > 0 ? Max(Config.RequestTimeout, TimeSpan.FromSeconds(wait + 5)) : Config.RequestTimeout;
        var response = await SendJsonAsync("POST", "/board/v1/tasks/claim", bodyVerb: "claim", bodyFields: fields, timeout: timeout, expected: [200]).ConfigureAwait(false);
        if (!response.ContainsKey("task")) throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidResponse, "claim response missing task field");
        return response["task"] switch
        {
            null => null,
            JsonObject task => new DarkyBoardTask(task),
            _ => throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidResponse, "claim response task must be an object or null"),
        };
    }

    internal async Task<DarkyBoardTask> RenewAsync(string taskId, string leaseToken, int leaseSeconds = 600)
    {
        var validId = ValidateTaskId(taskId);
        RequireLeaseToken(leaseToken);
        var fields = new JsonObject { ["lease_token"] = leaseToken, ["lease_seconds"] = Math.Max(1, leaseSeconds) };
        return new(await SendJsonAsync("POST", $"/board/v1/tasks/{validId}/renew", bodyVerb: "renew", bodyFields: fields, expected: [200]).ConfigureAwait(false));
    }

    internal async Task<DarkyBoardPost> PostAsync(string taskId, string leaseToken, string body, JsonNode? payload = null, string? payloadSchema = null, bool isInternal = false)
    {
        var validId = ValidateTaskId(taskId);
        RequireLeaseToken(leaseToken);
        var fields = new JsonObject { ["lease_token"] = leaseToken, ["body"] = body, ["internal"] = isInternal };
        if (payload is not null) fields["payload"] = payload.DeepClone();
        if (payloadSchema is not null) fields["payload_schema"] = payloadSchema;
        return new(await SendJsonAsync("POST", $"/board/v1/tasks/{validId}/posts", bodyVerb: "posts", bodyFields: fields, expected: [201]).ConfigureAwait(false));
    }

    internal async Task<DarkyBoardTask> CompleteAsync(string taskId, string leaseToken, JsonNode? result = null, string? schema = null, JsonNode? receipt = null)
    {
        var validId = ValidateTaskId(taskId);
        RequireLeaseToken(leaseToken);
        var fields = new JsonObject { ["lease_token"] = leaseToken };
        if (result is not null) fields["result"] = result.DeepClone();
        if (schema is not null) fields["schema"] = schema;
        if (receipt is not null) fields["receipt"] = receipt.DeepClone();
        return new(await SendJsonAsync("POST", $"/board/v1/tasks/{validId}/complete", bodyVerb: "complete", bodyFields: fields, expected: [200]).ConfigureAwait(false));
    }

    internal async Task<DarkyBoardTask> FailAsync(string taskId, string leaseToken, string error, bool final = false)
    {
        var validId = ValidateTaskId(taskId);
        RequireLeaseToken(leaseToken);
        var fields = new JsonObject { ["lease_token"] = leaseToken, ["error"] = error, ["final"] = final };
        return new(await SendJsonAsync("POST", $"/board/v1/tasks/{validId}/fail", bodyVerb: "fail", bodyFields: fields, expected: [200]).ConfigureAwait(false));
    }

    private static void RequireLeaseToken(string leaseToken)
    {
        if (leaseToken.Length == 0) throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidRequest, "lease_token cannot be empty");
    }

    private static TimeSpan Max(TimeSpan a, TimeSpan b) => a >= b ? a : b;

    // MARK: Request encoding and error mapping

    private async Task<JsonObject> SendJsonAsync(
        string method, string path, IReadOnlyList<(string Name, string Value)>? query = null, string? bodyVerb = null,
        JsonObject? bodyFields = null, TimeSpan? timeout = null, int[]? expected = null)
    {
        var url = new StringBuilder(Config.BaseUrl).Append(path);
        if (query is { Count: > 0 })
            url.Append('?').Append(string.Join('&', query.Select(item => $"{Uri.EscapeDataString(item.Name)}={Uri.EscapeDataString(item.Value)}")));

        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            ["Authorization"] = $"Bearer {Config.BearerToken}",
            ["Accept"] = "application/json",
        };
        byte[]? body = null;
        if (bodyFields is not null)
        {
            if (bodyVerb is not null && AllowedFields.TryGetValue(bodyVerb, out var allowed))
            {
                var unknown = bodyFields.Select(field => field.Key).Where(key => !allowed.Contains(key)).Order(StringComparer.Ordinal).ToList();
                if (unknown.Count > 0)
                    throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidRequest, $"Unknown fields for {bodyVerb}: {string.Join(", ", unknown)}");
            }
            body = BoardJson.EncodeSorted(bodyFields);
            if (body.Length > MaxBodyBytes)
                throw new DarkyBoardClientException(DarkyBoardClientErrorKind.BodyTooLarge, $"Request body ({body.Length} bytes) exceeds the board limit ({MaxBodyBytes} bytes)") { Detail = body.Length.ToString(CultureInfo.InvariantCulture) };
            headers["Content-Type"] = "application/json";
            headers["Content-Length"] = body.Length.ToString(CultureInfo.InvariantCulture);
        }

        DarkyBoardHttpResponse response;
        try
        {
            response = await _transport.SendAsync(new DarkyBoardRequest(method, url.ToString(), headers, body, timeout ?? Config.RequestTimeout)).ConfigureAwait(false);
        }
        catch (DarkyBoardClientException)
        {
            throw;
        }
        catch (Exception error)
        {
            throw new DarkyBoardClientException(DarkyBoardClientErrorKind.TransportFailure, error.Message);
        }

        if (!(expected ?? [200]).Contains(response.StatusCode)) throw MapHttpError(response);
        return ParseObject(response.Body) ?? throw new DarkyBoardClientException(DarkyBoardClientErrorKind.InvalidResponse, $"Expected JSON object response from {path}");
    }

    private static JsonObject? ParseObject(byte[] body)
    {
        try { return JsonNode.Parse(body) as JsonObject; }
        catch (Exception error) when (error is JsonException or ArgumentException) { return null; }
    }

    private static DarkyBoardClientException MapHttpError(DarkyBoardHttpResponse response)
    {
        var parsed = ParseObject(response.Body);
        var status = response.StatusCode;
        var code = BoardJson.Str(parsed?["error"]) ?? $"http_{status}";
        var message = BoardJson.Str(parsed?["message"]) ?? $"HTTP {status}";
        int? retryAfter = int.TryParse(response.Header("retry-after"), NumberStyles.None, CultureInfo.InvariantCulture, out var seconds) ? seconds : null;
        var kind = status switch
        {
            401 => DarkyBoardClientErrorKind.Unauthorized,
            403 => DarkyBoardClientErrorKind.Forbidden,
            404 => DarkyBoardClientErrorKind.NotFound,
            409 or 410 => DarkyBoardClientErrorKind.Conflict,
            429 => DarkyBoardClientErrorKind.RateLimited,
            502 or 503 or 504 => DarkyBoardClientErrorKind.ServerUnavailable,
            _ => DarkyBoardClientErrorKind.HttpError,
        };
        return new DarkyBoardClientException(kind, message, code, status, retryAfter);
    }
}
