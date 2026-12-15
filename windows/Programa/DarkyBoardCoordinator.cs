using System.Globalization;
using System.Text.Json.Nodes;

namespace Programa;

// Shared agent work on Darky's board, as on macOS (Sources/DarkyBoardCoordinator.swift). The coordinator
// leaves the standalone `agent.task.*` helpers alone: with no board configured it performs no network
// call and every `board.*` method says so, and a connected board's failures (policy denials, claim
// conflicts, stale leases, an unreachable server) surface as errors; they never fall back to local state.

/// <summary>The five identifiers of shared board work, never merged into one: the parent issue (Linear's
/// key, Darky's `linear_issue`), the board task id, the worker role, the claim attempt (0 before the first
/// claim) and the event id (`idempotency_key` on create, unique per lifecycle event).</summary>
internal sealed record SharedBoardIdentity
{
    internal string? ParentIssue { get; }
    internal string BoardTaskId { get; }
    internal string Role { get; }
    internal int Attempt { get; }
    internal string EventId { get; }

    internal SharedBoardIdentity(string? parentIssue, string boardTaskId, string role, int attempt, string eventId)
    {
        ParentIssue = DarkyBoardText.NullIfBlank(parentIssue);
        BoardTaskId = boardTaskId.Trim();
        Role = role.Trim();
        Attempt = attempt;
        EventId = eventId.Trim();
    }

    internal SharedBoardIdentity WithEventId(string eventId) => new(ParentIssue, BoardTaskId, Role, Attempt, eventId);

    internal JsonObject Json() => new()
    {
        ["parent_issue"] = ParentIssue,
        ["board_task_id"] = BoardTaskId,
        ["role"] = Role,
        ["attempt"] = Attempt,
        ["event_id"] = EventId,
    };
}

internal static class DarkyBoardText
{
    internal static string? NullIfBlank(string? text) => text?.Trim() is { Length: > 0 } trimmed ? trimmed : null;
}

// MARK: Policy (checked separately from the lease)

internal enum DarkyBoardPolicyAction { Create, Claim, Renew, Post, Complete, Fail }

/// <summary>The policy revision and grant a caller presents, evaluated apart from any lease token.</summary>
internal sealed record DarkyBoardPolicyCheck
{
    internal string? PolicyRevision { get; }
    internal string? GrantId { get; }

    internal DarkyBoardPolicyCheck(string? policyRevision = null, string? grantId = null)
    {
        PolicyRevision = DarkyBoardText.NullIfBlank(policyRevision);
        GrantId = DarkyBoardText.NullIfBlank(grantId);
    }
}

internal sealed record DarkyBoardPolicyRequest(
    DarkyBoardPolicyAction Action, string? Channel, string? ParentIssue, string? BoardTaskId, string Role,
    int? Attempt, string EventId, string WorkerId, string? PolicyRevision, string? GrantId);

internal sealed record DarkyBoardPolicyDecision(bool Allowed, string PolicyRevision, string? GrantId, string Code, string Reason)
{
    internal static DarkyBoardPolicyDecision Allow(string policyRevision, string? grantId) => new(true, policyRevision, grantId, "", "");
    internal static DarkyBoardPolicyDecision Deny(string code, string reason) => new(false, "", null, code, reason);
}

internal interface IDarkyBoardPolicyValidating
{
    Task<DarkyBoardPolicyDecision> ValidateAsync(DarkyBoardPolicyRequest request);
}

internal sealed record DarkyBoardPolicySnapshot
{
    private readonly string? _revision;

    internal string? Revision { get => _revision; init => _revision = DarkyBoardText.NullIfBlank(value); }
    internal IReadOnlySet<string>? AllowedGrants { get; init; }
    internal IReadOnlySet<string>? AllowedRoles { get; init; }
    internal IReadOnlySet<string>? AllowedChannels { get; init; }
    internal bool Revoked { get; init; }
    internal DateTimeOffset? ExpiresAt { get; init; }
}

/// <summary>Fails closed: policy revision, grant, revocation, expiry, role and channel are checked on every
/// create, claim, renew, post, complete and fail, whatever the lease says.</summary>
internal sealed class DarkyBoardPolicyValidator(DarkyBoardPolicySnapshot snapshot, Func<DateTimeOffset>? clock = null) : IDarkyBoardPolicyValidating
{
    private readonly object _lock = new();
    private DarkyBoardPolicySnapshot _snapshot = snapshot;
    private readonly Func<DateTimeOffset> _clock = clock ?? (() => DateTimeOffset.UtcNow);

    internal static DarkyBoardPolicyValidator FromEnvironment(IReadOnlyDictionary<string, string> env, Func<DateTimeOffset>? clock = null)
    {
        string? Value(string name) => env.TryGetValue($"PROGRAMA_DARKY_BOARD_POLICY_{name}", out var own) ? own
            : env.TryGetValue($"DARKY_BOARD_POLICY_{name}", out var shared) ? shared : null;
        var revoked = (Value("REVOKED") ?? "").Trim().ToLowerInvariant() is "1" or "true" or "yes" or "on";
        return new DarkyBoardPolicyValidator(new DarkyBoardPolicySnapshot
        {
            Revision = DarkyBoardText.NullIfBlank(env.GetValueOrDefault("PROGRAMA_DARKY_BOARD_POLICY_REVISION")) ?? env.GetValueOrDefault("DARKY_BOARD_POLICY_REVISION"),
            AllowedGrants = CsvSet(Value("GRANT")),
            AllowedRoles = CsvSet(Value("ROLES")),
            AllowedChannels = CsvSet(Value("CHANNELS")),
            Revoked = revoked,
        }, clock);
    }

    private static HashSet<string>? CsvSet(string? raw)
    {
        if (raw is null) return null;
        var values = raw.Split(',').Select(item => item.Trim()).Where(item => item.Length > 0).ToHashSet();
        return values.Count == 0 ? null : values;
    }

    internal DarkyBoardPolicySnapshot CurrentSnapshot()
    {
        lock (_lock) return _snapshot;
    }

    internal void Update(Func<DarkyBoardPolicySnapshot, DarkyBoardPolicySnapshot> change)
    {
        lock (_lock) _snapshot = change(_snapshot);
    }

    internal void Revoke() => Update(current => current with { Revoked = true });

    public Task<DarkyBoardPolicyDecision> ValidateAsync(DarkyBoardPolicyRequest request) => Task.FromResult(Validate(request));

    private DarkyBoardPolicyDecision Validate(DarkyBoardPolicyRequest request)
    {
        var state = CurrentSnapshot();
        if (state.Revoked) return DarkyBoardPolicyDecision.Deny("policy_revoked", "Board policy has been revoked");
        if (state.Revision is not { Length: > 0 } active) return DarkyBoardPolicyDecision.Deny("policy_missing", "No active board policy revision is configured");
        if (state.ExpiresAt is { } expiresAt && _clock() >= expiresAt) return DarkyBoardPolicyDecision.Deny("policy_expired", "Board policy grant has expired");
        if (request.PolicyRevision is { } requested && requested != active)
            return DarkyBoardPolicyDecision.Deny("policy_revision_mismatch", $"Policy revision '{requested}' does not match active revision '{active}'");
        if (state.AllowedGrants is { } grants && (request.GrantId is not { } grant || !grants.Contains(grant)))
            return DarkyBoardPolicyDecision.Deny("policy_grant_invalid", $"Missing or revoked policy grant for action '{request.Action.ToString().ToLowerInvariant()}'");
        if (state.AllowedRoles is { } roles && !roles.Contains(request.Role))
            return DarkyBoardPolicyDecision.Deny("policy_role_denied", $"Role '{request.Role}' is not authorized by board policy");
        if (state.AllowedChannels is { } channels && request.Channel is { } channel && !channels.Contains(channel))
            return DarkyBoardPolicyDecision.Deny("policy_channel_denied", $"Channel '{channel}' is not authorized by board policy");
        return DarkyBoardPolicyDecision.Allow(active, request.GrantId);
    }
}

// MARK: Results and errors

internal sealed record DarkyBoardLease(
    SharedBoardIdentity Identity, string WorkerId, string LeaseToken, DateTimeOffset? LeaseExpiresAt,
    string? Channel, string PolicyRevision, string? GrantId);

internal sealed record DarkyBoardCreateResult(SharedBoardIdentity Identity, DarkyBoardTask Task, string PolicyRevision);
internal sealed record DarkyBoardClaimResult(DarkyBoardLease Lease, DarkyBoardTask Task);
internal sealed record DarkyBoardPostResult(SharedBoardIdentity Identity, DarkyBoardPost Post, string PolicyRevision);
internal sealed record DarkyBoardTaskActionResult(SharedBoardIdentity Identity, DarkyBoardTask Task, string PolicyRevision);

internal enum DarkyBoardConnection { StandaloneOffline, Connected, Misconfigured }

internal sealed record DarkyBoardStatus(
    DarkyBoardConnection Connection, string? BaseUrl, string? DefaultChannel, string? ConfigError, int ActiveLeaseCount,
    string? PolicyRevision, bool PolicyRevoked, bool? RemoteReachable, string? ActorName, string? RemoteError)
{
    internal string ModeName => Connection switch
    {
        DarkyBoardConnection.Connected => "connected",
        DarkyBoardConnection.Misconfigured => "misconfigured",
        _ => "standalone_offline",
    };

    internal JsonObject Json()
    {
        var result = new JsonObject
        {
            ["mode"] = ModeName,
            ["connected"] = Connection == DarkyBoardConnection.Connected,
            ["standalone_available"] = true,
            ["active_leases"] = ActiveLeaseCount,
            ["policy_revision"] = PolicyRevision,
            ["policy_revoked"] = PolicyRevoked,
            ["base_url"] = BaseUrl,
            ["default_channel"] = DefaultChannel,
        };
        if (ConfigError is not null) result["config_error"] = ConfigError;
        if (RemoteReachable is { } reachable) result["remote_reachable"] = reachable;
        if (ActorName is not null) result["actor"] = ActorName;
        if (RemoteError is not null) result["remote_error"] = RemoteError;
        return result;
    }
}

internal enum DarkyBoardErrorKind
{
    NotConfigured, Misconfigured, InvalidInput, PolicyDenied, StaleLease, AttemptMismatch, ClaimConflict,
    NotFound, Unauthorized, RateLimited, Unreachable, BoardError,
}

internal sealed class DarkyBoardCoordinatorException(DarkyBoardErrorKind kind, string message) : Exception(message)
{
    public DarkyBoardErrorKind Kind { get; } = kind;
    /// <summary>The policy code of a denial, or the board's code of a BoardError.</summary>
    public string? Code { get; init; }
    public string? BoardTaskId { get; init; }
    public int Attempt { get; init; }
    public int Expected { get; init; }
    public int? RetryAfter { get; init; }
}

// MARK: Coordinator

internal sealed class DarkyBoardCoordinator
{
    private static readonly Lazy<DarkyBoardCoordinator> SharedInstance = new(() => FromEnvironment(DarkyBoardConfig.ProcessEnvironment()));

    /// <summary>The app's coordinator, configured once from the environment on first use.</summary>
    internal static DarkyBoardCoordinator Shared => SharedInstance.Value;

    private sealed record TrackedLease(string WorkerId, string LeaseToken, int Attempt, DateTimeOffset? ExpiresAt);

    private readonly DarkyBoardClient? _client;
    private readonly string? _misconfigured;
    private readonly IDarkyBoardPolicyValidating _policy;
    private readonly Func<DateTimeOffset> _clock;
    private readonly object _leaseLock = new();
    private readonly Dictionary<string, TrackedLease> _tracked = [];

    /// <summary>A coordinator with no board: standalone offline, and no network call is ever made.</summary>
    internal DarkyBoardCoordinator(IDarkyBoardPolicyValidating? policy = null, Func<DateTimeOffset>? clock = null)
    {
        _policy = policy ?? new DarkyBoardPolicyValidator(new DarkyBoardPolicySnapshot());
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
    }

    internal DarkyBoardCoordinator(DarkyBoardClient client, IDarkyBoardPolicyValidating policy, Func<DateTimeOffset>? clock = null) : this(policy, clock)
    {
        _client = client;
    }

    private DarkyBoardCoordinator(string misconfigured, IDarkyBoardPolicyValidating policy, Func<DateTimeOffset>? clock) : this(policy, clock)
    {
        _misconfigured = misconfigured;
    }

    internal DarkyBoardConnection Connection => _client is not null ? DarkyBoardConnection.Connected : _misconfigured is not null ? DarkyBoardConnection.Misconfigured : DarkyBoardConnection.StandaloneOffline;

    internal static DarkyBoardCoordinator FromEnvironment(
        IReadOnlyDictionary<string, string> env, IDarkyBoardTransport? transport = null,
        IDarkyBoardPolicyValidating? policy = null, Func<DateTimeOffset>? clock = null)
    {
        var validator = policy ?? DarkyBoardPolicyValidator.FromEnvironment(env, clock);
        try
        {
            return DarkyBoardConfig.FromEnvironment(env) is { } config
                ? new DarkyBoardCoordinator(new DarkyBoardClient(config, transport), validator, clock)
                : new DarkyBoardCoordinator(validator, clock);
        }
        catch (DarkyBoardConfigException error)
        {
            return new DarkyBoardCoordinator(error.Message, validator, clock);
        }
    }

    // MARK: Status

    internal int ActiveLeaseCount()
    {
        lock (_leaseLock) return _tracked.Count;
    }

    internal async Task<DarkyBoardStatus> StatusAsync(bool checkRemote = false)
    {
        var snapshot = (_policy as DarkyBoardPolicyValidator)?.CurrentSnapshot();
        var status = new DarkyBoardStatus(Connection, _client?.Config.BaseUrl, _client?.Config.DefaultChannel, _misconfigured, ActiveLeaseCount(),
            snapshot?.Revision, snapshot?.Revoked ?? false, null, null, null);
        if (!checkRemote || _client is null) return status;
        try
        {
            return status with { RemoteReachable = true, ActorName = (await _client.MeAsync().ConfigureAwait(false)).Name };
        }
        catch (Exception error)
        {
            return status with { RemoteReachable = false, RemoteError = error.Message };
        }
    }

    // MARK: Shared board operations

    internal async Task<DarkyBoardCreateResult> CreateTaskAsync(
        string title, string role, string workerId, string? channel = null, string? body = null, IReadOnlyList<string>? labels = null,
        string? parentIssue = null, string? eventId = null, IReadOnlyList<long>? deps = null, int? delaySeconds = null, int? maxAttempts = null,
        string? resultSchema = null, bool? excludeDepVendors = null, bool? requireAssignment = null, DarkyBoardPolicyCheck? policyCheck = null)
    {
        var client = RequireConnectedClient();
        var trimmedTitle = RequireNonEmpty(title, "title");
        var resolvedChannel = ResolveChannel(channel, client);
        var trimmedRole = RequireNonEmpty(role, "role");
        var trimmedWorker = RequireNonEmpty(workerId, "worker_id");
        var trimmedEvent = RequireNonEmpty(eventId ?? Guid.NewGuid().ToString().ToUpperInvariant(), "event_id");
        var parent = DarkyBoardText.NullIfBlank(parentIssue);
        policyCheck ??= new DarkyBoardPolicyCheck();

        var decision = await EnforcePolicyAsync(new DarkyBoardPolicyRequest(DarkyBoardPolicyAction.Create, resolvedChannel, parent, null, trimmedRole, 0,
            trimmedEvent, trimmedWorker, policyCheck.PolicyRevision, policyCheck.GrantId)).ConfigureAwait(false);

        var task = await MappedAsync(() => client.CreateTaskAsync(new DarkyBoardCreateTaskRequest(resolvedChannel, trimmedTitle, body, labels, parent, deps,
            delaySeconds, maxAttempts, resultSchema, excludeDepVendors, trimmedEvent, requireAssignment)), null, 0, false).ConfigureAwait(false);

        var identity = new SharedBoardIdentity(task.LinearIssue ?? parent, task.Id, trimmedRole, task.Attempt, task.IdempotencyKey ?? trimmedEvent);
        return new DarkyBoardCreateResult(identity, task, decision.PolicyRevision);
    }

    internal async Task<List<DarkyBoardTask>> ListTasksAsync(string? channel = null, string? status = null, IReadOnlyList<string>? labels = null, int limit = 50)
    {
        var client = RequireConnectedClient();
        var effectiveChannel = DarkyBoardText.NullIfBlank(channel) ?? client.Config.DefaultChannel;
        return await MappedAsync(() => client.ListTasksAsync(effectiveChannel, status, labels, limit), null, 0, false).ConfigureAwait(false);
    }

    internal async Task<DarkyBoardClaimResult?> ClaimAsync(
        string role, string workerId, string? channel = null, IReadOnlyList<string>? labels = null, int leaseSeconds = 600, int wait = 0,
        string? eventId = null, DarkyBoardPolicyCheck? policyCheck = null)
    {
        var client = RequireConnectedClient();
        var resolvedChannel = ResolveChannel(channel, client);
        var trimmedRole = RequireNonEmpty(role, "role");
        var trimmedWorker = RequireNonEmpty(workerId, "worker_id");
        var trimmedEvent = RequireNonEmpty(eventId ?? Guid.NewGuid().ToString().ToUpperInvariant(), "event_id");
        if (leaseSeconds < 1) throw Invalid("lease_seconds must be at least 1");
        policyCheck ??= new DarkyBoardPolicyCheck();

        var decision = await EnforcePolicyAsync(new DarkyBoardPolicyRequest(DarkyBoardPolicyAction.Claim, resolvedChannel, null, null, trimmedRole, null,
            trimmedEvent, trimmedWorker, policyCheck.PolicyRevision, policyCheck.GrantId)).ConfigureAwait(false);

        var task = await MappedAsync(() => client.ClaimAsync(resolvedChannel, labels, leaseSeconds, wait), null, 0, false).ConfigureAwait(false);
        if (task is null) return null;
        if (task.LeaseToken is not { Length: > 0 } leaseToken)
            throw new DarkyBoardCoordinatorException(DarkyBoardErrorKind.BoardError, "Claim response did not include a lease_token") { Code = "invalid_response" };

        var attempt = Math.Max(1, task.Attempt);
        var identity = new SharedBoardIdentity(task.LinearIssue, task.Id, trimmedRole, attempt, trimmedEvent);
        var expiresAt = ParseIso8601(task.LeaseExpiresAt) ?? _clock().AddSeconds(leaseSeconds);
        var lease = new DarkyBoardLease(identity, trimmedWorker, leaseToken, expiresAt, task.Channel ?? resolvedChannel, decision.PolicyRevision, decision.GrantId);
        lock (_leaseLock) _tracked[task.Id] = new TrackedLease(trimmedWorker, leaseToken, attempt, expiresAt);
        return new DarkyBoardClaimResult(lease, task);
    }

    internal async Task<DarkyBoardClaimResult> RenewAsync(DarkyBoardLease lease, int leaseSeconds = 600, string? eventId = null, DarkyBoardPolicyCheck? policyCheck = null)
    {
        var client = RequireConnectedClient();
        if (leaseSeconds < 1) throw Invalid("lease_seconds must be at least 1");
        var (identity, decision) = await AuthorizeLeaseActionAsync(DarkyBoardPolicyAction.Renew, lease, eventId, policyCheck).ConfigureAwait(false);

        var task = await MappedAsync(() => client.RenewAsync(identity.BoardTaskId, lease.LeaseToken, leaseSeconds), identity.BoardTaskId, identity.Attempt, true).ConfigureAwait(false);
        if (task.Attempt > 0 && task.Attempt != identity.Attempt)
            throw new DarkyBoardCoordinatorException(DarkyBoardErrorKind.AttemptMismatch, $"Attempt mismatch for board task {identity.BoardTaskId}")
                { BoardTaskId = identity.BoardTaskId, Expected = task.Attempt, Attempt = identity.Attempt };

        var expiresAt = ParseIso8601(task.LeaseExpiresAt) ?? _clock().AddSeconds(leaseSeconds);
        var token = task.LeaseToken ?? lease.LeaseToken;
        var renewed = lease with
        {
            Identity = identity, LeaseToken = token, LeaseExpiresAt = expiresAt,
            PolicyRevision = decision.PolicyRevision, GrantId = decision.GrantId,
        };
        lock (_leaseLock) _tracked[identity.BoardTaskId] = new TrackedLease(renewed.WorkerId, token, identity.Attempt, expiresAt);
        return new DarkyBoardClaimResult(renewed, task);
    }

    internal async Task<DarkyBoardPostResult> PostAsync(
        DarkyBoardLease lease, string body, JsonNode? payload = null, string? payloadSchema = null, bool isInternal = false,
        string? eventId = null, DarkyBoardPolicyCheck? policyCheck = null)
    {
        var client = RequireConnectedClient();
        var (identity, decision) = await AuthorizeLeaseActionAsync(DarkyBoardPolicyAction.Post, lease, eventId, policyCheck).ConfigureAwait(false);
        var post = await MappedAsync(() => client.PostAsync(identity.BoardTaskId, lease.LeaseToken, body, payload, payloadSchema, isInternal),
            identity.BoardTaskId, identity.Attempt, true).ConfigureAwait(false);
        return new DarkyBoardPostResult(identity, post, decision.PolicyRevision);
    }

    internal async Task<DarkyBoardTaskActionResult> CompleteAsync(
        DarkyBoardLease lease, JsonNode? result = null, string? schema = null, JsonNode? receipt = null,
        string? eventId = null, DarkyBoardPolicyCheck? policyCheck = null)
    {
        var client = RequireConnectedClient();
        var (identity, decision) = await AuthorizeLeaseActionAsync(DarkyBoardPolicyAction.Complete, lease, eventId, policyCheck).ConfigureAwait(false);
        var task = await MappedAsync(() => client.CompleteAsync(identity.BoardTaskId, lease.LeaseToken, result, schema, receipt),
            identity.BoardTaskId, identity.Attempt, true).ConfigureAwait(false);
        ClearTrackedLeaseIfMatching(identity.BoardTaskId, lease.LeaseToken);
        return new DarkyBoardTaskActionResult(identity, task, decision.PolicyRevision);
    }

    internal async Task<DarkyBoardTaskActionResult> FailAsync(
        DarkyBoardLease lease, string error, bool final = false, string? eventId = null, DarkyBoardPolicyCheck? policyCheck = null)
    {
        var client = RequireConnectedClient();
        var (identity, decision) = await AuthorizeLeaseActionAsync(DarkyBoardPolicyAction.Fail, lease, eventId, policyCheck).ConfigureAwait(false);
        var task = await MappedAsync(() => client.FailAsync(identity.BoardTaskId, lease.LeaseToken, error, final), identity.BoardTaskId, identity.Attempt, true).ConfigureAwait(false);
        ClearTrackedLeaseIfMatching(identity.BoardTaskId, lease.LeaseToken);
        return new DarkyBoardTaskActionResult(identity, task, decision.PolicyRevision);
    }

    // MARK: Guards and error mapping

    private static DarkyBoardCoordinatorException Invalid(string message) => new(DarkyBoardErrorKind.InvalidInput, message);

    private DarkyBoardClient RequireConnectedClient() => _client
        ?? throw (_misconfigured is { } reason
            ? new DarkyBoardCoordinatorException(DarkyBoardErrorKind.Misconfigured, reason)
            : new DarkyBoardCoordinatorException(DarkyBoardErrorKind.NotConfigured, "Darky board is not configured"));

    private static string ResolveChannel(string? channel, DarkyBoardClient client) =>
        DarkyBoardText.NullIfBlank(channel) ?? client.Config.DefaultChannel ?? throw Invalid("channel is required when PROGRAMA_DARKY_BOARD_CHANNEL is unset");

    private static string RequireNonEmpty(string value, string field) =>
        DarkyBoardText.NullIfBlank(value) ?? throw Invalid($"{field} cannot be empty");

    private static string ValidateBoardTaskId(string raw)
    {
        try { return DarkyBoardClient.ValidateTaskId(raw); }
        catch (DarkyBoardClientException) { throw Invalid("board_task_id must be a 1-18 digit task identifier"); }
    }

    private async Task<DarkyBoardPolicyDecision> EnforcePolicyAsync(DarkyBoardPolicyRequest request)
    {
        var decision = await _policy.ValidateAsync(request).ConfigureAwait(false);
        return decision.Allowed ? decision : throw new DarkyBoardCoordinatorException(DarkyBoardErrorKind.PolicyDenied, decision.Reason) { Code = decision.Code };
    }

    /// <summary>The checks every renew, post, complete and fail share, in order: the identity, the lease token,
    /// the policy (with the lease's own revision and grant unless the caller names others), then whether this
    /// coordinator still holds the lease.</summary>
    private async Task<(SharedBoardIdentity Identity, DarkyBoardPolicyDecision Decision)> AuthorizeLeaseActionAsync(
        DarkyBoardPolicyAction action, DarkyBoardLease lease, string? eventId, DarkyBoardPolicyCheck? policyCheck)
    {
        var source = lease.Identity;
        var identity = new SharedBoardIdentity(source.ParentIssue, ValidateBoardTaskId(source.BoardTaskId), RequireNonEmpty(source.Role, "role"), source.Attempt,
            RequireNonEmpty(eventId ?? Guid.NewGuid().ToString().ToUpperInvariant(), "event_id"));
        if (source.Attempt < 1) throw Invalid("attempt must be >= 1 for a claimed task");
        if (lease.LeaseToken.Length == 0) throw Invalid("lease_token cannot be empty");

        var effective = policyCheck ?? new DarkyBoardPolicyCheck(lease.PolicyRevision, lease.GrantId);
        var decision = await EnforcePolicyAsync(new DarkyBoardPolicyRequest(action, lease.Channel, identity.ParentIssue, identity.BoardTaskId, identity.Role,
            identity.Attempt, identity.EventId, lease.WorkerId, effective.PolicyRevision, effective.GrantId)).ConfigureAwait(false);
        VerifyLocalLeaseNotSuperseded(identity.BoardTaskId, lease.WorkerId, lease.LeaseToken, identity.Attempt);
        return (identity, decision);
    }

    private void VerifyLocalLeaseNotSuperseded(string boardTaskId, string workerId, string leaseToken, int attempt)
    {
        TrackedLease? tracked;
        lock (_leaseLock) tracked = _tracked.GetValueOrDefault(boardTaskId);
        if (tracked is null) return;
        if (tracked.Attempt != attempt)
            throw new DarkyBoardCoordinatorException(DarkyBoardErrorKind.AttemptMismatch, $"Attempt mismatch for board task {boardTaskId}")
                { BoardTaskId = boardTaskId, Expected = tracked.Attempt, Attempt = attempt };
        if (tracked.LeaseToken != leaseToken || tracked.WorkerId != workerId)
            throw Stale(boardTaskId, attempt, $"Lease is no longer held by {workerId}; active holder is {tracked.WorkerId}");
        if (tracked.ExpiresAt is { } expiresAt && _clock() >= expiresAt)
            throw Stale(boardTaskId, attempt, $"Lease for task {boardTaskId} attempt {attempt} expired");
    }

    private static DarkyBoardCoordinatorException Stale(string boardTaskId, int attempt, string message) =>
        new(DarkyBoardErrorKind.StaleLease, message) { BoardTaskId = boardTaskId, Attempt = attempt };

    private void ClearTrackedLeaseIfMatching(string boardTaskId, string leaseToken)
    {
        lock (_leaseLock)
            if (_tracked.TryGetValue(boardTaskId, out var tracked) && tracked.LeaseToken == leaseToken) _tracked.Remove(boardTaskId);
    }

    private static async Task<T> MappedAsync<T>(Func<Task<T>> call, string? boardTaskId, int attempt, bool isLeaseAction)
    {
        try { return await call().ConfigureAwait(false); }
        catch (DarkyBoardClientException error) { throw MapClientError(error, boardTaskId, attempt, isLeaseAction); }
    }

    private static DarkyBoardCoordinatorException MapClientError(DarkyBoardClientException error, string? boardTaskId, int attempt, bool isLeaseAction)
    {
        var message = error.Message;
        return error.Kind switch
        {
            DarkyBoardClientErrorKind.InvalidTaskId => Invalid($"Invalid board_task_id: {error.Detail}"),
            DarkyBoardClientErrorKind.InvalidRequest or DarkyBoardClientErrorKind.BodyTooLarge => Invalid(message),
            DarkyBoardClientErrorKind.Unauthorized => new(DarkyBoardErrorKind.Unauthorized, message),
            DarkyBoardClientErrorKind.Forbidden => new(DarkyBoardErrorKind.PolicyDenied, message) { Code = error.Code },
            DarkyBoardClientErrorKind.NotFound => new(DarkyBoardErrorKind.NotFound, message) { BoardTaskId = boardTaskId ?? "" },
            DarkyBoardClientErrorKind.Conflict when isLeaseAction => Stale(boardTaskId ?? "", attempt, message),
            DarkyBoardClientErrorKind.Conflict => new(DarkyBoardErrorKind.ClaimConflict, message) { BoardTaskId = boardTaskId },
            DarkyBoardClientErrorKind.RateLimited => new(DarkyBoardErrorKind.RateLimited, message) { RetryAfter = error.RetryAfter },
            DarkyBoardClientErrorKind.ServerUnavailable or DarkyBoardClientErrorKind.TransportFailure => new(DarkyBoardErrorKind.Unreachable, message),
            DarkyBoardClientErrorKind.HttpError => new(DarkyBoardErrorKind.BoardError, message) { Code = error.Code },
            _ => new(DarkyBoardErrorKind.BoardError, message) { Code = "invalid_response" },
        };
    }

    private static readonly string[] Iso8601Formats = ["yyyy-MM-dd'T'HH:mm:ssK", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK"];

    /// <summary>An RFC 3339 time with a zone, as Darky writes `lease_expires_at`; anything else is null.</summary>
    internal static DateTimeOffset? ParseIso8601(string? raw) =>
        !string.IsNullOrEmpty(raw) && DateTimeOffset.TryParseExact(raw, Iso8601Formats, CultureInfo.InvariantCulture, DateTimeStyles.None, out var parsed) ? parsed : null;

    internal static JsonNode? FormatIso8601(DateTimeOffset? time) =>
        time?.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture);
}
