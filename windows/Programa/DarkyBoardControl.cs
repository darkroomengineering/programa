using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Programa;

/// <summary>`board.*`, the shared agent board over the control pipe, as on macOS
/// (Sources/TerminalController+DarkyBoard.swift). Its own type, so MainWindow's static method list can read it
/// whatever the file order. Every method is app-wide and runs off the UI thread: the board is a network call.</summary>
internal static class DarkyBoardControl
{
    internal static readonly string[] Methods =
    [
        "board.status", "board.task.create", "board.task.list", "board.task.claim",
        "board.task.renew", "board.task.post", "board.task.complete", "board.task.fail",
    ];

    internal static async Task<object?> HandleAsync(string method, JsonElement p, DarkyBoardCoordinator? coordinator = null)
    {
        coordinator ??= DarkyBoardCoordinator.Shared;
        var args = new Params(p);
        try
        {
            return method switch
            {
                "board.status" => (await coordinator.StatusAsync(args.Flag("check_remote", false)).ConfigureAwait(false)).Json(),
                "board.task.create" => await CreateAsync(coordinator, args).ConfigureAwait(false),
                "board.task.list" => await ListAsync(coordinator, args).ConfigureAwait(false),
                "board.task.claim" => await ClaimAsync(coordinator, args).ConfigureAwait(false),
                "board.task.renew" => await RenewAsync(coordinator, args).ConfigureAwait(false),
                "board.task.post" => await PostAsync(coordinator, args).ConfigureAwait(false),
                "board.task.complete" => await CompleteAsync(coordinator, args).ConfigureAwait(false),
                "board.task.fail" => await FailAsync(coordinator, args).ConfigureAwait(false),
                _ => throw new ControlException("method_not_found", $"{method} is not available on Windows yet."),
            };
        }
        catch (DarkyBoardCoordinatorException error)
        {
            throw ToControlError(error);
        }
    }

    private static async Task<object?> CreateAsync(DarkyBoardCoordinator board, Params a)
    {
        var created = await board.CreateTaskAsync(
            title: a.Text("title", required: true, 2_048)!, role: a.Text("role", false, 256) ?? "agent", workerId: a.Text("worker_id", false, 256) ?? "programa",
            channel: a.Text("channel", false, 256), body: a.Text("body", false, 131_072), labels: a.Strings("labels"),
            parentIssue: a.Text("parent_issue", false, 256), eventId: a.Text("event_id", false, 256), deps: a.Int64s("deps"),
            delaySeconds: a.Int("delay_seconds", 0), maxAttempts: a.Int("max_attempts", 1), resultSchema: a.Text("result_schema", false, 256),
            excludeDepVendors: a.OptionalFlag("exclude_dep_vendors"), requireAssignment: a.OptionalFlag("require_assignment"), policyCheck: a.Policy()).ConfigureAwait(false);
        return new JsonObject { ["task"] = created.Task.Json(), ["identity"] = created.Identity.Json(), ["policy_revision"] = created.PolicyRevision };
    }

    private static async Task<object?> ListAsync(DarkyBoardCoordinator board, Params a)
    {
        var tasks = await board.ListTasksAsync(a.Text("channel", false, 256), a.Text("status", false, 64), a.Strings("labels") ?? [], a.Int("limit", 1) ?? 50).ConfigureAwait(false);
        return new JsonObject { ["tasks"] = new JsonArray(tasks.Select(task => (JsonNode?)task.Json()).ToArray()), ["count"] = tasks.Count };
    }

    private static async Task<object?> ClaimAsync(DarkyBoardCoordinator board, Params a)
    {
        var claim = await board.ClaimAsync(
            role: a.Text("role", true, 256)!, workerId: a.Text("worker_id", true, 256)!, channel: a.Text("channel", false, 256), labels: a.Strings("labels"),
            leaseSeconds: a.Int("lease_seconds", 1) ?? 600, wait: a.Int("wait", 0) ?? 0, eventId: a.Text("event_id", false, 256), policyCheck: a.Policy()).ConfigureAwait(false);
        if (claim is null)
            return new JsonObject { ["claimed"] = false, ["task"] = null, ["lease_token"] = null, ["lease_expires_at"] = null, ["identity"] = null };
        return new JsonObject
        {
            ["claimed"] = true, ["task"] = claim.Task.Json(), ["lease_token"] = claim.Lease.LeaseToken,
            ["lease_expires_at"] = DarkyBoardCoordinator.FormatIso8601(claim.Lease.LeaseExpiresAt),
            ["identity"] = claim.Lease.Identity.Json(), ["policy_revision"] = claim.Lease.PolicyRevision,
        };
    }

    private static async Task<object?> RenewAsync(DarkyBoardCoordinator board, Params a)
    {
        var renewed = await board.RenewAsync(a.Lease(), a.Int("lease_seconds", 1) ?? 600, a.Text("event_id", false, 256), a.Policy()).ConfigureAwait(false);
        return new JsonObject
        {
            ["task"] = renewed.Task.Json(), ["lease_token"] = renewed.Lease.LeaseToken,
            ["lease_expires_at"] = DarkyBoardCoordinator.FormatIso8601(renewed.Lease.LeaseExpiresAt),
            ["identity"] = renewed.Lease.Identity.Json(), ["policy_revision"] = renewed.Lease.PolicyRevision,
        };
    }

    private static async Task<object?> PostAsync(DarkyBoardCoordinator board, Params a)
    {
        var posted = await board.PostAsync(a.Lease(), a.Text("body", true, 131_072)!, a.Json("payload"), a.Text("payload_schema", false, 256), a.Flag("internal", false),
            a.Text("event_id", false, 256), a.Policy()).ConfigureAwait(false);
        return new JsonObject { ["post"] = posted.Post.Json(), ["identity"] = posted.Identity.Json(), ["policy_revision"] = posted.PolicyRevision };
    }

    private static async Task<object?> CompleteAsync(DarkyBoardCoordinator board, Params a)
    {
        var completed = await board.CompleteAsync(a.Lease(), a.Json("result"), a.Text("schema", false, 256), a.Json("receipt"), a.Text("event_id", false, 256), a.Policy()).ConfigureAwait(false);
        return new JsonObject { ["task"] = completed.Task.Json(), ["identity"] = completed.Identity.Json(), ["policy_revision"] = completed.PolicyRevision };
    }

    private static async Task<object?> FailAsync(DarkyBoardCoordinator board, Params a)
    {
        var failed = await board.FailAsync(a.Lease(), a.Text("error", true, 16_384)!, a.Flag("final", false), a.Text("event_id", false, 256), a.Policy()).ConfigureAwait(false);
        return new JsonObject { ["task"] = failed.Task.Json(), ["identity"] = failed.Identity.Json(), ["policy_revision"] = failed.PolicyRevision };
    }

    private static ControlException ToControlError(DarkyBoardCoordinatorException error) => error.Kind switch
    {
        DarkyBoardErrorKind.NotConfigured => new("board_unconfigured", "Darky board is not configured; standalone local tasks remain available via agent.task.*", new { standalone_available = true }),
        DarkyBoardErrorKind.Misconfigured => new("board_misconfigured", error.Message, new { standalone_available = true }),
        DarkyBoardErrorKind.InvalidInput => new("invalid_params", error.Message),
        DarkyBoardErrorKind.PolicyDenied => new("policy_denied", error.Message, new { policy_code = error.Code }),
        DarkyBoardErrorKind.StaleLease => new("stale_lease", error.Message, new { board_task_id = error.BoardTaskId, attempt = error.Attempt }),
        DarkyBoardErrorKind.AttemptMismatch => new("attempt_mismatch", $"Attempt mismatch for board task {error.BoardTaskId}",
            new { board_task_id = error.BoardTaskId, expected_attempt = error.Expected, actual_attempt = error.Attempt }),
        DarkyBoardErrorKind.ClaimConflict => new("conflict", error.Message, error.BoardTaskId is null ? null : new { board_task_id = error.BoardTaskId }),
        DarkyBoardErrorKind.NotFound => new("not_found", error.Message, new { board_task_id = error.BoardTaskId }),
        DarkyBoardErrorKind.Unauthorized => new("unauthorized", error.Message),
        DarkyBoardErrorKind.RateLimited => new("rate_limited", error.Message, error.RetryAfter is { } seconds ? new { retry_after = seconds } : null),
        DarkyBoardErrorKind.Unreachable => new("unavailable", error.Message),
        _ => new("board_error", error.Message, new { board_code = error.Code }),
    };

    /// <summary>The request's parameters, checked as the macOS handlers do: strings trimmed and length-capped,
    /// integers and flags strict, and a bad one answered `invalid_params` before the board is touched.</summary>
    private sealed class Params(JsonElement p)
    {
        private bool TryGet(string key, out JsonElement value)
        {
            value = default;
            return p.ValueKind == JsonValueKind.Object && p.TryGetProperty(key, out value);
        }

        private static ControlException Invalid(string message) => new("invalid_params", message);

        internal string? Text(string key, bool required, int maximumLength)
        {
            if (!TryGet(key, out var raw)) return required ? throw Invalid($"Missing {key}") : null;
            if (raw.ValueKind != JsonValueKind.String) throw Invalid($"{key} must be a string");
            var trimmed = raw.GetString()!.Trim();
            if (trimmed.Length == 0) return required ? throw Invalid($"{key} cannot be empty") : null;
            if (Encoding.UTF8.GetByteCount(trimmed) > maximumLength) throw Invalid($"{key} is too long");
            return trimmed;
        }

        internal List<string>? Strings(string key)
        {
            if (!TryGet(key, out var raw)) return null;
            if (raw.ValueKind != JsonValueKind.Array) throw Invalid($"{key} must be an array of strings");
            var items = new List<string>();
            foreach (var item in raw.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.String) throw Invalid($"{key} must contain only strings");
                if (item.GetString()!.Trim() is { Length: > 0 } text) items.Add(text);
            }
            return items;
        }

        internal List<long>? Int64s(string key)
        {
            if (!TryGet(key, out var raw)) return null;
            if (raw.ValueKind != JsonValueKind.Array) throw Invalid($"{key} must be an array of integers");
            return raw.EnumerateArray().Select(item =>
                item.ValueKind == JsonValueKind.Number && item.TryGetInt64(out var number) ? number : throw Invalid($"{key} must contain only integers")).ToList();
        }

        /// <summary>An integer (a whole number, or a string holding one) of at least <paramref name="minimum"/>, or null when absent.</summary>
        internal int? Int(string key, int minimum)
        {
            if (!TryGet(key, out var raw)) return null;
            long? value = raw.ValueKind switch
            {
                JsonValueKind.Number when raw.TryGetInt64(out var whole) => whole,
                JsonValueKind.Number when raw.TryGetDouble(out var real) && double.IsFinite(real) && Math.Floor(real) == real && Math.Abs(real) < long.MaxValue => (long)real,
                JsonValueKind.String when long.TryParse(raw.GetString()!.Trim(), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var parsed) => parsed,
                _ => null,
            };
            return value is { } number && number >= minimum && number <= int.MaxValue ? (int)number : throw Invalid($"{key} must be an integer >= {minimum}");
        }

        internal bool? OptionalFlag(string key)
        {
            if (!TryGet(key, out var raw)) return null;
            return raw.ValueKind switch
            {
                JsonValueKind.True => true,
                JsonValueKind.False => false,
                JsonValueKind.Number when raw.TryGetDouble(out var number) => number != 0,
                JsonValueKind.String => raw.GetString()!.Trim().ToLowerInvariant() switch
                {
                    "1" or "true" or "yes" or "on" => true,
                    "0" or "false" or "no" or "off" => false,
                    _ => throw Invalid($"{key} must be true or false"),
                },
                _ => throw Invalid($"{key} must be true or false"),
            };
        }

        internal bool Flag(string key, bool fallback) => OptionalFlag(key) ?? fallback;

        /// <summary>Any JSON value; an explicit null is the same as leaving it out.</summary>
        internal JsonNode? Json(string key) => TryGet(key, out var raw) ? JsonNode.Parse(raw.GetRawText()) : null;

        internal DarkyBoardPolicyCheck Policy() => new(Text("policy_revision", false, 256), Text("grant_id", false, 256));

        /// <summary>The lease a renew, post, complete or fail names: the five identifiers plus the token.</summary>
        internal DarkyBoardLease Lease()
        {
            var boardTaskId = Text("board_task_id", true, 32)!;
            var leaseToken = Text("lease_token", true, 512)!;
            var attempt = Int("attempt", 1) ?? throw Invalid("attempt is required and must be >= 1");
            var role = Text("role", true, 256)!;
            var workerId = Text("worker_id", true, 256)!;
            var parentIssue = Text("parent_issue", false, 256);
            var channel = Text("channel", false, 256);
            var eventId = Text("event_id", false, 256) ?? Guid.NewGuid().ToString().ToUpperInvariant();
            var policy = Policy();
            return new DarkyBoardLease(new SharedBoardIdentity(parentIssue, boardTaskId, role, attempt, eventId), workerId, leaseToken, null, channel, policy.PolicyRevision ?? "", policy.GrantId);
        }
    }
}
