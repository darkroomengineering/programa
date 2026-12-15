using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>A clock the tests move by hand.</summary>
internal sealed class FakeBoardClock
{
    private readonly object _lock = new();
    private DateTimeOffset _now = DateTimeOffset.FromUnixTimeSeconds(1_750_000_000);

    internal DateTimeOffset Now { get { lock (_lock) return _now; } }

    internal void Advance(double seconds)
    {
        lock (_lock) _now = _now.AddSeconds(seconds);
    }
}

/// <summary>Darky's `/board/v1/*` HTTP contract in memory: bearer auth, one explicit Content-Length, the strict
/// `_FIELDS` allowlist, lease expiry, reclaim with a bumped attempt, and stale-holder rejection.</summary>
internal sealed class SyntheticDarkyBoardServer(FakeBoardClock clock) : IDarkyBoardTransport
{
    internal sealed class StoredTask
    {
        public long Id;
        public string Channel = "";
        public string Title = "";
        public string? Body;
        public List<string> Labels = [];
        public string? LinearIssue;
        public string? IdempotencyKey;
        public string Status = "queued";
        public int Attempt;
        public string? LeaseToken;
        public DateTimeOffset? LeaseExpiresAt;
        public string? ClaimedBy;
        public JsonNode? Result;
        public JsonNode? Receipt;
    }

    private readonly object _lock = new();
    private readonly Dictionary<string, string> _actorByToken = new() { ["token-worker-a"] = "worker-a", ["token-worker-b"] = "worker-b" };
    private long _nextTaskId = 1, _nextPostId = 1;
    private int _nextLease = 1;
    private readonly Dictionary<long, StoredTask> _tasks = [];
    private readonly Dictionary<string, long> _byIdempotencyKey = [];
    private readonly List<DarkyBoardRequest> _requests = [];
    private Exception? _forcedError;

    internal IReadOnlyList<DarkyBoardRequest> Requests { get { lock (_lock) return _requests.ToList(); } }
    internal int RequestCount { get { lock (_lock) return _requests.Count; } }

    internal void ForceTransportError(Exception? error)
    {
        lock (_lock) _forcedError = error;
    }

    internal StoredTask? Stored(long id)
    {
        lock (_lock) return _tasks.GetValueOrDefault(id);
    }

    public Task<DarkyBoardHttpResponse> SendAsync(DarkyBoardRequest request)
    {
        lock (_lock)
        {
            _requests.Add(request);
            if (_forcedError is { } error) return Task.FromException<DarkyBoardHttpResponse>(error);
            return Task.FromResult(Handle(request));
        }
    }

    private static string Iso(DateTimeOffset time) => time.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", System.Globalization.CultureInfo.InvariantCulture);

    private DarkyBoardHttpResponse Handle(DarkyBoardRequest request)
    {
        if (request.Header("Authorization") is not { } auth || !auth.StartsWith("Bearer ", StringComparison.Ordinal))
            return Error(401, "unauthorized", "missing bearer token");
        if (!_actorByToken.TryGetValue(auth["Bearer ".Length..].Trim(), out var actor)) return Error(401, "unauthorized", "unknown or revoked token");

        var uri = new Uri(request.Url);
        var path = uri.AbsolutePath.Length > 1 ? uri.AbsolutePath.TrimEnd('/') : uri.AbsolutePath;
        var query = System.Web.HttpUtility.ParseQueryString(uri.Query);
        ExpireStaleLeases();

        if (request.Method == "GET" && path == "/board/v1/me") return Json(200, new JsonObject { ["name"] = actor });

        if (request.Method == "POST" && path == "/board/v1/tasks")
        {
            if (ParseBody(request, "create", out var data) is { } bad) return bad;
            if (data!.ContainsKey("idempotency_key") && data["idempotency_key"] is null) return Error(400, "bad_request", "idempotency_key must be an identifier");
            if (BoardJson.Str(data["idempotency_key"]) is { } key && _byIdempotencyKey.TryGetValue(key, out var existingId))
            {
                var replay = TaskJson(_tasks[existingId]);
                replay["replayed"] = true;
                return Json(200, replay);
            }
            if (BoardJson.Str(data["channel"]) is not { Length: > 0 } channel || BoardJson.Str(data["title"]) is not { Length: > 0 } title)
                return Error(400, "bad_request", "channel and title are required");
            var task = new StoredTask
            {
                Id = _nextTaskId++, Channel = channel, Title = title, Body = BoardJson.Str(data["body"]), Labels = BoardJson.StringArray(data["labels"]),
                LinearIssue = BoardJson.Str(data["linear_issue"]), IdempotencyKey = BoardJson.Str(data["idempotency_key"]),
            };
            _tasks[task.Id] = task;
            if (task.IdempotencyKey is not null) _byIdempotencyKey[task.IdempotencyKey] = task.Id;
            return Json(201, TaskJson(task));
        }

        if (request.Method == "GET" && path == "/board/v1/tasks")
        {
            var labels = query.GetValues("label") ?? [];
            var limit = int.TryParse(query["limit"], out var parsedLimit) ? parsedLimit : 50;
            var listed = _tasks.Values
                .Where(task => (query["channel"] is not { } channel || task.Channel == channel) && (query["status"] is not { } status || task.Status == status)
                    && labels.All(task.Labels.Contains))
                .OrderBy(task => task.Id).Take(limit).Select(task => (JsonNode?)TaskJson(task)).ToArray();
            return Json(200, new JsonObject { ["tasks"] = new JsonArray(listed) });
        }

        if (request.Method == "POST" && path == "/board/v1/tasks/claim")
        {
            if (ParseBody(request, "claim", out var data) is { } bad) return bad;
            var channel = BoardJson.Str(data!["channel"]) ?? "";
            var wanted = BoardJson.StringArray(data["labels"]);
            var leaseSeconds = BoardJson.Int(data["lease_seconds"]) ?? 600;
            var candidate = _tasks.Values.Where(task => task.Status == "queued" && (channel.Length == 0 || task.Channel == channel) && wanted.All(task.Labels.Contains))
                .OrderBy(task => task.Id).FirstOrDefault();
            if (candidate is null) return Json(200, new JsonObject { ["task"] = null });
            candidate.Status = "claimed";
            candidate.Attempt++;
            candidate.LeaseToken = $"lease-{candidate.Id}-attempt-{candidate.Attempt}-seq-{_nextLease++}";
            candidate.LeaseExpiresAt = clock.Now.AddSeconds(leaseSeconds);
            candidate.ClaimedBy = actor;
            return Json(200, new JsonObject { ["task"] = TaskJson(candidate) });
        }

        if (path.StartsWith("/board/v1/tasks/", StringComparison.Ordinal))
        {
            var parts = path["/board/v1/tasks/".Length..].Split('/', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 0 || !long.TryParse(parts[0], out var taskId)) return Error(404, "not_found", "no such endpoint");
            if (!_tasks.TryGetValue(taskId, out var task)) return Error(404, "not_found", "task not found");
            if (parts.Length == 1 && request.Method == "GET") return Json(200, TaskJson(task));
            if (parts.Length != 2) return Error(404, "not_found", "no such endpoint");
            var verb = parts[1];
            if (request.Method != "POST") return Error(405, "method_not_allowed", "use POST for task actions");
            if (ParseBody(request, verb, out var data) is { } bad) return bad;

            var leaseToken = BoardJson.Str(data!["lease_token"]) ?? "";
            if (task.Status != "claimed" || task.LeaseToken != leaseToken || task.ClaimedBy != actor || task.LeaseExpiresAt is not { } expiresAt || clock.Now >= expiresAt)
                return Error(409, "stale_lease", "lease is expired or superseded by another holder");

            switch (verb)
            {
                case "renew":
                    task.LeaseExpiresAt = clock.Now.AddSeconds(BoardJson.Int(data["lease_seconds"]) ?? 600);
                    return Json(200, TaskJson(task));
                case "posts":
                    var post = new JsonObject
                    {
                        ["id"] = _nextPostId++, ["task_id"] = taskId, ["actor"] = actor, ["body"] = BoardJson.Str(data["body"]) ?? "",
                        ["internal"] = BoardJson.Bool(data["internal"]) ?? false,
                    };
                    if (data["payload"] is { } payload) post["payload"] = payload.DeepClone();
                    if (data["payload_schema"] is { } schema) post["payload_schema"] = schema.DeepClone();
                    return Json(201, post);
                case "complete":
                    task.Status = "completed";
                    task.Result = data["result"]?.DeepClone();
                    task.Receipt = data["receipt"]?.DeepClone();
                    task.LeaseToken = null;
                    task.LeaseExpiresAt = null;
                    return Json(200, TaskJson(task));
                case "fail":
                    task.Status = BoardJson.Bool(data["final"]) == true ? "failed" : "queued";
                    task.LeaseToken = null;
                    task.LeaseExpiresAt = null;
                    task.ClaimedBy = null;
                    return Json(200, TaskJson(task));
            }
        }
        return Error(404, "not_found", "no such endpoint");
    }

    private void ExpireStaleLeases()
    {
        foreach (var task in _tasks.Values.Where(task => task.Status == "claimed" && task.LeaseExpiresAt is { } expiresAt && clock.Now >= expiresAt))
        {
            task.Status = "queued";
            task.LeaseToken = null;
            task.LeaseExpiresAt = null;
            task.ClaimedBy = null;
        }
    }

    /// <summary>The error response when the body breaks the wire contract, else null with the parsed body.</summary>
    private static DarkyBoardHttpResponse? ParseBody(DarkyBoardRequest request, string verb, out JsonObject? data)
    {
        data = null;
        if (request.Header("Content-Length") is not { } length || !int.TryParse(length, out var expected))
            return Error(400, "bad_request", "send one Content-Length and no Transfer-Encoding");
        if (request.Header("Transfer-Encoding") is not null) return Error(400, "bad_request", "Transfer-Encoding is forbidden");
        var body = request.Body ?? [];
        if (body.Length != expected) return Error(400, "bad_request", "body length mismatch");
        if (JsonNode.Parse(body) is not JsonObject parsed) return Error(400, "bad_request", "body must be a JSON object");
        if (!DarkyBoardClient.AllowedFields.TryGetValue(verb, out var allowed)) return Error(404, "not_found", "unknown verb");
        var unknown = parsed.Select(field => field.Key).Where(key => !allowed.Contains(key)).Order(StringComparer.Ordinal).ToList();
        if (unknown.Count > 0) return Error(400, "bad_request", $"unknown fields: {string.Join(", ", unknown)}");
        data = parsed;
        return null;
    }

    private static JsonObject TaskJson(StoredTask task)
    {
        var json = new JsonObject
        {
            ["id"] = task.Id, ["channel"] = task.Channel, ["title"] = task.Title, ["status"] = task.Status,
            ["labels"] = new JsonArray(task.Labels.Select(label => (JsonNode?)label).ToArray()), ["attempt"] = task.Attempt, ["replayed"] = false,
        };
        if (task.Body is not null) json["body"] = task.Body;
        if (task.LinearIssue is not null) json["linear_issue"] = task.LinearIssue;
        if (task.IdempotencyKey is not null) json["idempotency_key"] = task.IdempotencyKey;
        if (task.LeaseToken is not null) json["lease_token"] = task.LeaseToken;
        if (task.LeaseExpiresAt is { } expiresAt) json["lease_expires_at"] = Iso(expiresAt);
        if (task.ClaimedBy is not null) json["claimed_by"] = task.ClaimedBy;
        if (task.Result is not null) json["result"] = task.Result.DeepClone();
        return json;
    }

    private static DarkyBoardHttpResponse Json(int status, JsonNode value) =>
        new(status, new Dictionary<string, string> { ["Content-Type"] = "application/json" }, Encoding.UTF8.GetBytes(value.ToJsonString()));

    private static DarkyBoardHttpResponse Error(int status, string code, string message) =>
        Json(status, new JsonObject { ["error"] = code, ["message"] = message });
}

/// <summary>A transport whose answers the test scripts, for the statuses the synthetic board never sends.</summary>
internal sealed class ScriptedBoardTransport(Func<DarkyBoardRequest, DarkyBoardHttpResponse> respond) : IDarkyBoardTransport
{
    public Task<DarkyBoardHttpResponse> SendAsync(DarkyBoardRequest request) => Task.FromResult(respond(request));
}

/// <summary>A transport that fails the test if anything reaches it: standalone mode has zero network dependency.</summary>
internal sealed class ForbiddenBoardTransport : IDarkyBoardTransport
{
    public Task<DarkyBoardHttpResponse> SendAsync(DarkyBoardRequest request) => throw new AssertFailedException($"Unexpected board request {request.Method} {request.Url}");
}

[TestClass]
public sealed class DarkyBoardTests
{
    private static DarkyBoardCoordinator MakeWorker(string token, IDarkyBoardTransport transport, IDarkyBoardPolicyValidating policy, FakeBoardClock clock)
    {
        var config = new DarkyBoardConfig("http://100.64.10.20:8788", token, "engineering");
        return new DarkyBoardCoordinator(new DarkyBoardClient(config, transport), policy, () => clock.Now);
    }

    private static DarkyBoardPolicyValidator Policy(FakeBoardClock clock, DarkyBoardPolicySnapshot snapshot) => new(snapshot, () => clock.Now);

    private static async Task<DarkyBoardCoordinatorException> Rejected(Func<Task> call) =>
        await Assert.ThrowsExactlyAsync<DarkyBoardCoordinatorException>(call);

    private static JsonObject Obj(string key, JsonNode? value) => new() { [key] = value };

    private static JsonElement Params(object value) => JsonSerializer.SerializeToElement(value);

    // MARK: 1. Separate identifiers

    [TestMethod]
    public async Task SeparateIdentifiersArePreservedAcrossCreateClaimPostComplete()
    {
        var clock = new FakeBoardClock();
        var server = new SyntheticDarkyBoardServer(clock);
        var policy = Policy(clock, new DarkyBoardPolicySnapshot
        {
            Revision = "policy-rev-1", AllowedGrants = new HashSet<string> { "grant-a" },
            AllowedRoles = new HashSet<string> { "implementer", "planner" }, AllowedChannels = new HashSet<string> { "engineering" },
        });
        var worker = MakeWorker("token-worker-a", server, policy, clock);
        var grant = new DarkyBoardPolicyCheck("policy-rev-1", "grant-a");

        var created = await worker.CreateTaskAsync("Wire Darky board bridge", "planner", "worker-a", parentIssue: "INC-2489", eventId: "evt-create-001", policyCheck: grant);
        Assert.AreEqual("INC-2489", created.Identity.ParentIssue);
        Assert.AreEqual("1", created.Identity.BoardTaskId);
        Assert.AreEqual("planner", created.Identity.Role);
        Assert.AreEqual(0, created.Identity.Attempt);
        Assert.AreEqual("evt-create-001", created.Identity.EventId);
        Assert.HasCount(5, new HashSet<string> { created.Identity.ParentIssue!, created.Identity.BoardTaskId, created.Identity.Role, created.Identity.Attempt.ToString(), created.Identity.EventId },
            "all five identifiers stay distinct and unconflated");

        var claim = await worker.ClaimAsync("implementer", "worker-a", eventId: "evt-claim-002", policyCheck: grant);
        Assert.IsNotNull(claim);
        Assert.AreEqual(("INC-2489", "1", "implementer", 1, "evt-claim-002"),
            (claim.Lease.Identity.ParentIssue, claim.Lease.Identity.BoardTaskId, claim.Lease.Identity.Role, claim.Lease.Identity.Attempt, claim.Lease.Identity.EventId));

        var posted = await worker.PostAsync(claim.Lease, "Implemented HTTP client", Obj("step", "client"), eventId: "evt-post-003", policyCheck: grant);
        Assert.AreEqual(("INC-2489", "1", "implementer", 1, "evt-post-003"),
            (posted.Identity.ParentIssue, posted.Identity.BoardTaskId, posted.Identity.Role, posted.Identity.Attempt, posted.Identity.EventId));

        var completed = await worker.CompleteAsync(claim.Lease, Obj("status", "merged"), eventId: "evt-complete-004", policyCheck: grant);
        Assert.AreEqual(("INC-2489", "1", "implementer", 1, "evt-complete-004"),
            (completed.Identity.ParentIssue, completed.Identity.BoardTaskId, completed.Identity.Role, completed.Identity.Attempt, completed.Identity.EventId));
        Assert.AreEqual("completed", completed.Task.Status);
        Assert.IsTrue(JsonNode.DeepEquals(Obj("status", "merged"), completed.Task.Result));
        Assert.AreEqual(0, worker.ActiveLeaseCount(), "a completed task drops its lease");
    }

    // MARK: 2. Two workers: claim, expiry, reclaim, stale rejection

    [TestMethod]
    public async Task TwoWorkersClaimExpireReclaimAndTheStaleHolderIsRejected()
    {
        var clock = new FakeBoardClock();
        var server = new SyntheticDarkyBoardServer(clock);
        var policy = Policy(clock, new DarkyBoardPolicySnapshot { Revision = "policy-rev-2", AllowedGrants = new HashSet<string> { "grant-a", "grant-b" } });
        var workerA = MakeWorker("token-worker-a", server, policy, clock);
        var workerB = MakeWorker("token-worker-b", server, policy, clock);
        var grantA = new DarkyBoardPolicyCheck("policy-rev-2", "grant-a");
        var grantB = new DarkyBoardPolicyCheck("policy-rev-2", "grant-b");

        var created = await workerA.CreateTaskAsync("Two-worker handoff task", "implementer", "worker-a", parentIssue: "INC-2489", eventId: "evt-two-create", policyCheck: grantA);
        Assert.AreEqual("1", created.Identity.BoardTaskId);

        var claimA = (await workerA.ClaimAsync("implementer", "worker-a", leaseSeconds: 60, eventId: "evt-claim-a", policyCheck: grantA))!;
        Assert.AreEqual(1, claimA.Lease.Identity.Attempt);

        Assert.IsNull(await workerB.ClaimAsync("implementer", "worker-b", leaseSeconds: 60, eventId: "evt-claim-b-early", policyCheck: grantB),
            "while A's lease is live, B cannot claim the task");

        clock.Advance(65);

        var claimB = (await workerB.ClaimAsync("implementer", "worker-b", leaseSeconds: 120, eventId: "evt-claim-b-reclaim", policyCheck: grantB))!;
        Assert.AreEqual(("1", "INC-2489", 2), (claimB.Lease.Identity.BoardTaskId, claimB.Lease.Identity.ParentIssue, claimB.Lease.Identity.Attempt));
        Assert.AreNotEqual(claimA.Lease.LeaseToken, claimB.Lease.LeaseToken);

        // Every stale mutation by A is rejected: renew, post, fail and complete.
        var staleCalls = new (string Name, Func<Task> Call)[]
        {
            ("renew", () => workerA.RenewAsync(claimA.Lease, 60, "evt-stale-renew", grantA)),
            ("post", () => workerA.PostAsync(claimA.Lease, "stale update", eventId: "evt-stale-post", policyCheck: grantA)),
            ("fail", () => workerA.FailAsync(claimA.Lease, "stale crash", true, "evt-stale-fail", grantA)),
            ("complete", () => workerA.CompleteAsync(claimA.Lease, Obj("winner", "worker-a-stale"), eventId: "evt-stale-complete", policyCheck: grantA)),
        };
        foreach (var (name, call) in staleCalls)
        {
            var error = await Rejected(call);
            Assert.AreEqual(DarkyBoardErrorKind.StaleLease, error.Kind, $"stale {name}");
            Assert.AreEqual(("1", 1), (error.BoardTaskId, error.Attempt), $"stale {name}");
        }

        var mid = server.Stored(1)!;
        Assert.AreEqual(("claimed", 2, "worker-b"), (mid.Status, mid.Attempt, mid.ClaimedBy));
        Assert.IsNull(mid.Result);

        var postB = await workerB.PostAsync(claimB.Lease, "Reclaimed and finishing", eventId: "evt-post-b", policyCheck: grantB);
        Assert.AreEqual(2, postB.Identity.Attempt);
        var completeB = await workerB.CompleteAsync(claimB.Lease, Obj("winner", "worker-b"), eventId: "evt-complete-b", policyCheck: grantB);
        Assert.AreEqual("completed", completeB.Task.Status);
        Assert.IsTrue(JsonNode.DeepEquals(Obj("winner", "worker-b"), completeB.Task.Result));
        Assert.AreEqual(2, completeB.Identity.Attempt);

        var late = await Rejected(() => workerA.CompleteAsync(claimA.Lease, Obj("winner", "worker-a-late"), eventId: "evt-late-complete", policyCheck: grantA));
        Assert.AreEqual(DarkyBoardErrorKind.StaleLease, late.Kind, "a completion after completion is stale too");
    }

    [TestMethod]
    public async Task ARemoteStaleLeaseIsRejectedWhenTheLocalCoordinatorDoesNotKnowTheLease()
    {
        // A lease handed over the pipe after a restart has no local record: the board's 409 is the only judge.
        var clock = new FakeBoardClock();
        var server = new SyntheticDarkyBoardServer(clock);
        var policy = Policy(clock, new DarkyBoardPolicySnapshot { Revision = "rev" });
        var worker = MakeWorker("token-worker-a", server, policy, clock);
        await worker.CreateTaskAsync("Remote judge", "implementer", "worker-a", eventId: "evt-1");
        var claim = (await worker.ClaimAsync("implementer", "worker-a", leaseSeconds: 30, eventId: "evt-2", policyCheck: new DarkyBoardPolicyCheck("rev")))!;

        var restarted = MakeWorker("token-worker-a", server, policy, clock);
        clock.Advance(31);
        var error = await Rejected(() => restarted.PostAsync(claim.Lease, "late", eventId: "evt-3"));
        Assert.AreEqual((DarkyBoardErrorKind.StaleLease, "1", 1), (error.Kind, error.BoardTaskId, error.Attempt));
    }

    // MARK: 3. Policy is independent of the lease and fails closed

    [TestMethod]
    public async Task PolicyIsCheckedApartFromTheLeaseAndFailsClosed()
    {
        var clock = new FakeBoardClock();
        var server = new SyntheticDarkyBoardServer(clock);
        var policy = Policy(clock, new DarkyBoardPolicySnapshot
        {
            Revision = "rev-1", AllowedGrants = new HashSet<string> { "grant-valid" },
            AllowedRoles = new HashSet<string> { "implementer" }, AllowedChannels = new HashSet<string> { "engineering" },
        });
        var worker = MakeWorker("token-worker-b", server, policy, clock);
        var valid = new DarkyBoardPolicyCheck("rev-1", "grant-valid");

        await worker.CreateTaskAsync("Policy-gated task", "implementer", "worker-b", parentIssue: "INC-2489", eventId: "evt-pol-create", policyCheck: valid);
        var claim = (await worker.ClaimAsync("implementer", "worker-b", leaseSeconds: 600, eventId: "evt-pol-claim", policyCheck: valid))!;

        // The lease is live and unexpired; the policy is revoked underneath it.
        policy.Revoke();
        var requestsBefore = server.RequestCount;
        var denials = new (string Name, Func<Task> Call)[]
        {
            ("renew", () => worker.RenewAsync(claim.Lease, 600, "evt-pol-renew", valid)),
            ("post", () => worker.PostAsync(claim.Lease, "blocked post", eventId: "evt-pol-post", policyCheck: valid)),
            ("fail", () => worker.FailAsync(claim.Lease, "blocked fail", eventId: "evt-pol-fail", policyCheck: valid)),
            ("complete", () => worker.CompleteAsync(claim.Lease, Obj("ok", true), eventId: "evt-pol-complete", policyCheck: valid)),
        };
        foreach (var (name, call) in denials)
        {
            var error = await Rejected(call);
            Assert.AreEqual((DarkyBoardErrorKind.PolicyDenied, "policy_revoked"), (error.Kind, error.Code), name);
        }
        Assert.AreEqual(requestsBefore, server.RequestCount, "a policy denial fails closed before any HTTP request");
        Assert.AreEqual("claimed", server.Stored(1)!.Status);

        // Unrevoked with a rotated revision: the old revision is denied.
        policy.Update(snapshot => snapshot with { Revoked = false, Revision = "rev-2" });
        var mismatch = await Rejected(() => worker.CompleteAsync(claim.Lease, Obj("ok", true), eventId: "evt-pol-stale-rev", policyCheck: valid));
        Assert.AreEqual("policy_revision_mismatch", mismatch.Code);

        var badGrant = await Rejected(() => worker.CompleteAsync(claim.Lease, Obj("ok", true), eventId: "evt-pol-bad-grant", policyCheck: new DarkyBoardPolicyCheck("rev-2", "grant-revoked")));
        Assert.AreEqual("policy_grant_invalid", badGrant.Code);

        // No policy revision at all fails closed on a claim too.
        var ungranted = MakeWorker("token-worker-a", server, Policy(clock, new DarkyBoardPolicySnapshot()), clock);
        var missing = await Rejected(() => ungranted.ClaimAsync("implementer", "worker-a", eventId: "evt-pol-missing"));
        Assert.AreEqual("policy_missing", missing.Code);

        var completed = await worker.CompleteAsync(claim.Lease, Obj("ok", true), eventId: "evt-pol-complete-ok", policyCheck: new DarkyBoardPolicyCheck("rev-2", "grant-valid"));
        Assert.AreEqual(("completed", "rev-2"), (completed.Task.Status, completed.PolicyRevision));
    }

    [TestMethod]
    public async Task PolicyRoleChannelAndExpiryAreEnforced()
    {
        var clock = new FakeBoardClock();
        var policy = Policy(clock, new DarkyBoardPolicySnapshot
        {
            Revision = "rev", AllowedRoles = new HashSet<string> { "implementer" }, AllowedChannels = new HashSet<string> { "engineering" },
            ExpiresAt = clock.Now.AddSeconds(100),
        });
        var worker = MakeWorker("token-worker-a", new SyntheticDarkyBoardServer(clock), policy, clock);

        Assert.AreEqual("policy_role_denied", (await Rejected(() => worker.CreateTaskAsync("t", "reviewer", "worker-a"))).Code);
        Assert.AreEqual("policy_channel_denied", (await Rejected(() => worker.CreateTaskAsync("t", "implementer", "worker-a", channel: "design"))).Code);
        await worker.CreateTaskAsync("t", "implementer", "worker-a");
        clock.Advance(101);
        Assert.AreEqual("policy_expired", (await Rejected(() => worker.CreateTaskAsync("t2", "implementer", "worker-a"))).Code);
    }

    // MARK: 4. The HTTP contract, URL allowlist and tokens

    [TestMethod]
    public void TheBoardUrlIsLimitedToLoopbackTailscaleOrHttps()
    {
        Assert.AreEqual("http://127.0.0.1:8788", DarkyBoardConfig.ValidateBaseUrl("http://127.0.0.1:8788"));
        Assert.AreEqual("http://127.42.1.9:9000", DarkyBoardConfig.ValidateBaseUrl("http://127.42.1.9:9000/"));
        Assert.AreEqual("http://100.64.0.1:8788", DarkyBoardConfig.ValidateBaseUrl("http://100.64.0.1:8788"));
        Assert.AreEqual("http://100.127.255.254:8788", DarkyBoardConfig.ValidateBaseUrl("http://100.127.255.254:8788"));
        Assert.AreEqual("https://board.darkroom.engineering", DarkyBoardConfig.ValidateBaseUrl("https://board.darkroom.engineering"));
        Assert.AreEqual("https://board.example.com/darky", DarkyBoardConfig.ValidateBaseUrl(" https://Board.Example.com/darky// "));

        foreach (var bad in new[]
        {
            "http://0.0.0.0:8788", "https://0.0.0.0", "http://192.168.1.50:8788", "http://10.0.0.12:8788", "http://172.16.0.5:8788",
            "http://100.63.255.255:8788", "http://100.128.0.1:8788", "http://example.com:8788", "http://localhost:8788", "http://[::1]:8788",
            "http://127.1:8788", "http://127.000.000.001:8788", "ftp://127.0.0.1:8788", "http://user:pass@127.0.0.1:8788", "http://127.0.0.1:8788?foo=bar",
            "http://127.0.0.1:8788#frag", "http://127.0.0.1:0", "http://127.0.0.1:70000", "http://127.0.0.1:8788\n/x", "", "   ", "127.0.0.1:8788",
        })
            Assert.ThrowsExactly<DarkyBoardConfigException>(() => DarkyBoardConfig.ValidateBaseUrl(bad), $"expected a rejection for '{bad}'");

        Assert.AreEqual(DarkyBoardConfigErrorKind.DisallowedHost, Assert.ThrowsExactly<DarkyBoardConfigException>(() => DarkyBoardConfig.ValidateBaseUrl("http://192.168.1.50:8788")).Kind);
    }

    [TestMethod]
    public void TheBearerTokenAndChannelAreChecked()
    {
        Assert.AreEqual("valid-token_123.abc", DarkyBoardConfig.ValidateBearerToken("valid-token_123.abc"));
        Assert.AreEqual("tok", DarkyBoardConfig.ValidateBearerToken("  tok "));
        foreach (var bad in new[] { "", "   ", "tok\r\nX-Injected: 1", "tok\nen", "tok\0en", "tok\ten", "has space", "non-ascii-日本語", new string('a', 201) })
            Assert.ThrowsExactly<DarkyBoardConfigException>(() => DarkyBoardConfig.ValidateBearerToken(bad), "expected a rejection for a token");
        Assert.AreEqual(200, DarkyBoardConfig.ValidateBearerToken(new string('a', 200)).Length);

        Assert.IsNull(new DarkyBoardConfig("http://127.0.0.1:8788", "tok", "  ").DefaultChannel);
        Assert.AreEqual("engineering", new DarkyBoardConfig("http://127.0.0.1:8788", "tok", " engineering ").DefaultChannel);
        Assert.AreEqual(DarkyBoardConfigErrorKind.InvalidChannel, Assert.ThrowsExactly<DarkyBoardConfigException>(() => new DarkyBoardConfig("http://127.0.0.1:8788", "tok", "two words")).Kind);
    }

    [TestMethod]
    public void TheEnvironmentConfiguresTheBoardOrLeavesItOffline()
    {
        Assert.IsNull(DarkyBoardConfig.FromEnvironment(new Dictionary<string, string>()));
        Assert.AreEqual(DarkyBoardConfigErrorKind.MissingToken,
            Assert.ThrowsExactly<DarkyBoardConfigException>(() => DarkyBoardConfig.FromEnvironment(new Dictionary<string, string> { ["PROGRAMA_DARKY_BOARD_URL"] = "http://127.0.0.1:8788" })).Kind);
        Assert.AreEqual(DarkyBoardConfigErrorKind.MissingUrl,
            Assert.ThrowsExactly<DarkyBoardConfigException>(() => DarkyBoardConfig.FromEnvironment(new Dictionary<string, string> { ["PROGRAMA_DARKY_BOARD_TOKEN"] = "tok" })).Kind);

        var config = DarkyBoardConfig.FromEnvironment(new Dictionary<string, string>
        {
            ["DARKY_BOARD_URL"] = "http://127.0.0.1:8788", ["PROGRAMA_DARKY_BOARD_TOKEN"] = "tok", ["DARKY_BOARD_CHANNEL"] = "engineering",
        })!;
        Assert.AreEqual(("http://127.0.0.1:8788", "tok", "engineering"), (config.BaseUrl, config.BearerToken, config.DefaultChannel));
        Assert.AreEqual(TimeSpan.FromSeconds(5), config.RequestTimeout);

        var preferred = DarkyBoardConfig.FromEnvironment(new Dictionary<string, string>
        {
            ["PROGRAMA_DARKY_BOARD_URL"] = "http://127.0.0.1:1111", ["DARKY_BOARD_URL"] = "http://127.0.0.1:2222", ["DARKY_BOARD_TOKEN"] = "tok",
        })!;
        Assert.AreEqual("http://127.0.0.1:1111", preferred.BaseUrl, "the PROGRAMA_ name wins");

        // A whitespace-only token is present, so it is validated (and refused) rather than read as unset.
        Assert.AreEqual(DarkyBoardConfigErrorKind.InvalidToken,
            Assert.ThrowsExactly<DarkyBoardConfigException>(() => DarkyBoardConfig.FromEnvironment(new Dictionary<string, string>
            {
                ["PROGRAMA_DARKY_BOARD_URL"] = "http://127.0.0.1:8788", ["PROGRAMA_DARKY_BOARD_TOKEN"] = "   ",
            })).Kind);
    }

    [TestMethod]
    public async Task EveryRequestCarriesBearerAuthAndAnExplicitContentLength()
    {
        var clock = new FakeBoardClock();
        var server = new SyntheticDarkyBoardServer(clock);
        var client = new DarkyBoardClient(new DarkyBoardConfig("http://127.0.0.1:8788/", "token-worker-a", "engineering"), server);

        var before = server.RequestCount;
        var traversal = await Assert.ThrowsExactlyAsync<DarkyBoardClientException>(() => client.GetTaskAsync("../me"));
        Assert.AreEqual((DarkyBoardClientErrorKind.InvalidTaskId, "../me"), (traversal.Kind, traversal.Detail));
        Assert.AreEqual(before, server.RequestCount, "a path-traversal id never reaches the transport");
        foreach (var bad in new[] { "", "1/2", "12a", "1234567890123456789", "-1", " " })
            await Assert.ThrowsExactlyAsync<DarkyBoardClientException>(() => client.GetTaskAsync(bad));
        Assert.AreEqual("42", DarkyBoardClient.ValidateTaskId(" 42 "));

        var created = await client.CreateTaskAsync(new DarkyBoardCreateTaskRequest("engineering", "Check wire format", LinearIssue: "INC-2489", IdempotencyKey: "evt-wire-1"));
        var claimed = (await client.ClaimAsync("engineering", leaseSeconds: 300, wait: 0))!;
        var leaseToken = claimed.LeaseToken!;
        await client.PostAsync(created.Id, leaseToken, "progress");
        await client.CompleteAsync(created.Id, leaseToken, Obj("done", true));
        await client.ListTasksAsync("engineering", "completed", ["a b"], 5);

        var requests = server.Requests;
        Assert.HasCount(5, requests);
        foreach (var request in requests)
        {
            Assert.AreEqual("Bearer token-worker-a", request.Header("Authorization"));
            Assert.AreEqual("application/json", request.Header("Accept"));
            if (request.Method != "POST") continue;
            Assert.AreEqual("application/json", request.Header("Content-Type"));
            Assert.AreEqual(request.Body!.Length.ToString(), request.Header("Content-Length"));
            Assert.IsNull(request.Header("Transfer-Encoding"));
        }
        Assert.AreEqual("http://127.0.0.1:8788/board/v1/tasks", requests[0].Url);
        Assert.AreEqual("http://127.0.0.1:8788/board/v1/tasks?channel=engineering&status=completed&label=a%20b&limit=5", requests[4].Url);
        Assert.AreEqual("""{"channel":"engineering","idempotency_key":"evt-wire-1","linear_issue":"INC-2489","title":"Check wire format"}""", Encoding.UTF8.GetString(requests[0].Body!),
            "the body is compact, with sorted keys");
    }

    [TestMethod]
    public async Task ABodyOverTheLimitIsRefusedBeforeTheTransport()
    {
        var server = new SyntheticDarkyBoardServer(new FakeBoardClock());
        var client = new DarkyBoardClient(new DarkyBoardConfig("http://127.0.0.1:8788", "token-worker-a"), server);
        var tooBig = await Assert.ThrowsExactlyAsync<DarkyBoardClientException>(() =>
            client.CreateTaskAsync(new DarkyBoardCreateTaskRequest("engineering", "big", Body: new string('x', DarkyBoardClient.MaxBodyBytes))));
        Assert.AreEqual(DarkyBoardClientErrorKind.BodyTooLarge, tooBig.Kind);
        Assert.AreEqual(0, server.RequestCount);
        await Assert.ThrowsExactlyAsync<DarkyBoardClientException>(() => client.CreateTaskAsync(new DarkyBoardCreateTaskRequest("engineering", "t", IdempotencyKey: "  ")));
        await client.CreateTaskAsync(new DarkyBoardCreateTaskRequest("engineering", "fits", Body: new string('x', 100_000)));
        Assert.AreEqual(1, server.RequestCount);
    }

    [TestMethod]
    public async Task BoardFailuresMapToTheirOwnErrors()
    {
        var clock = new FakeBoardClock();
        var policy = Policy(clock, new DarkyBoardPolicySnapshot { Revision = "rev" });
        var answers = new Dictionary<string, DarkyBoardHttpResponse>();
        var transport = new ScriptedBoardTransport(request => answers[request.Url[(request.Url.LastIndexOf('/') + 1)..].Split('?')[0]]);
        var worker = MakeWorker("tok", transport, policy, clock);
        var check = new DarkyBoardPolicyCheck("rev");

        static DarkyBoardHttpResponse Reply(int status, string json, string? retryAfter = null) =>
            new(status, retryAfter is null ? null : new Dictionary<string, string> { ["Retry-After"] = retryAfter }, Encoding.UTF8.GetBytes(json));

        answers["tasks"] = Reply(401, """{"error":"unauthorized","message":"bad token"}""");
        Assert.AreEqual(DarkyBoardErrorKind.Unauthorized, (await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check))).Kind);

        answers["tasks"] = Reply(403, """{"error":"grant_revoked","message":"no grant"}""");
        var forbidden = await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check));
        Assert.AreEqual((DarkyBoardErrorKind.PolicyDenied, "grant_revoked"), (forbidden.Kind, forbidden.Code));

        answers["tasks"] = Reply(409, """{"error":"duplicate","message":"exists"}""");
        Assert.AreEqual(DarkyBoardErrorKind.ClaimConflict, (await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check))).Kind, "a conflict outside a lease is a claim conflict");

        answers["tasks"] = Reply(429, """{"error":"slow_down","message":"later"}""", "7");
        var limited = await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check));
        Assert.AreEqual((DarkyBoardErrorKind.RateLimited, 7), (limited.Kind, limited.RetryAfter));

        answers["tasks"] = Reply(503, "not json");
        Assert.AreEqual(DarkyBoardErrorKind.Unreachable, (await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check))).Kind);

        answers["tasks"] = Reply(500, """{"error":"boom","message":"it broke"}""");
        var failed = await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check));
        Assert.AreEqual((DarkyBoardErrorKind.BoardError, "boom"), (failed.Kind, failed.Code));

        answers["tasks"] = Reply(302, "");
        Assert.AreEqual(DarkyBoardErrorKind.BoardError, (await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check))).Kind, "a redirect is an error, never followed");

        answers["tasks"] = Reply(201, "[1,2]");
        var shape = await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check));
        Assert.AreEqual((DarkyBoardErrorKind.BoardError, "invalid_response"), (shape.Kind, shape.Code));

        answers["tasks"] = Reply(201, """{"title":"no id"}""");
        Assert.AreEqual("invalid_response", (await Rejected(() => worker.CreateTaskAsync("t", "r", "w", policyCheck: check))).Code);

        answers["claim"] = Reply(200, """{"task":{"id":5,"attempt":1}}""");
        var noToken = await Rejected(() => worker.ClaimAsync("r", "w", policyCheck: check));
        Assert.AreEqual("invalid_response", noToken.Code, "a claim without a lease_token is refused");
        Assert.AreEqual(0, worker.ActiveLeaseCount());

        answers["claim"] = Reply(200, """{"task":null}""");
        Assert.IsNull(await worker.ClaimAsync("r", "w", policyCheck: check));
    }

    [TestMethod]
    public async Task AUnexpectedlyHighAttemptOnRenewIsAMismatch()
    {
        var clock = new FakeBoardClock();
        var policy = Policy(clock, new DarkyBoardPolicySnapshot { Revision = "rev" });
        var transport = new ScriptedBoardTransport(request =>
            new DarkyBoardHttpResponse(200, null, Encoding.UTF8.GetBytes(request.Url.EndsWith("/claim", StringComparison.Ordinal)
                ? """{"task":{"id":9,"attempt":1,"lease_token":"L1"}}"""
                : """{"id":9,"attempt":3,"lease_token":"L1"}""")));
        var worker = MakeWorker("tok", transport, policy, clock);
        var claim = (await worker.ClaimAsync("implementer", "w", policyCheck: new DarkyBoardPolicyCheck("rev")))!;
        var error = await Rejected(() => worker.RenewAsync(claim.Lease, 60, "evt"));
        Assert.AreEqual((DarkyBoardErrorKind.AttemptMismatch, "9", 3, 1), (error.Kind, error.BoardTaskId, error.Expected, error.Attempt));
    }

    [TestMethod]
    public async Task TheHttpClientTransportSendsExactlyWhatTheClientBuilt()
    {
        using var board = new RawHttpServer();
        using var transport = new HttpClientDarkyBoardTransport();
        var client = new DarkyBoardClient(new DarkyBoardConfig($"http://127.0.0.1:{board.Port}", "tok-123", "engineering", TimeSpan.FromSeconds(5)), transport);

        board.Respond(200, """{"id":7,"channel":"engineering","title":"t","status":"queued","attempt":0}""");
        var created = await client.CreateTaskAsync(new DarkyBoardCreateTaskRequest("engineering", "t", IdempotencyKey: "evt-1"));
        Assert.AreEqual("7", created.Id);
        var sent = board.Received[0];
        Assert.AreEqual("POST /board/v1/tasks HTTP/1.1", sent.RequestLine);
        Assert.AreEqual("Bearer tok-123", sent.Headers["authorization"]);
        Assert.AreEqual("application/json", sent.Headers["accept"]);
        Assert.AreEqual("application/json", sent.Headers["content-type"]);
        Assert.AreEqual(sent.Body.Length.ToString(), sent.Headers["content-length"]);
        Assert.IsFalse(sent.Headers.ContainsKey("transfer-encoding"));
        Assert.AreEqual("""{"channel":"engineering","idempotency_key":"evt-1","title":"t"}""", Encoding.UTF8.GetString(sent.Body));

        board.Respond(200, """{"name":"worker-a"}""");
        Assert.AreEqual("worker-a", (await client.MeAsync()).Name);
        Assert.AreEqual("GET /board/v1/me HTTP/1.1", board.Received[1].RequestLine);
        Assert.AreEqual(0, board.Received[1].Body.Length);

        board.Respond(302, "", "Location: http://127.0.0.1:1/elsewhere\r\n");
        var redirect = await Assert.ThrowsExactlyAsync<DarkyBoardClientException>(() => client.MeAsync());
        Assert.AreEqual((DarkyBoardClientErrorKind.HttpError, 302), (redirect.Kind, redirect.StatusCode));
        Assert.HasCount(3, board.Received, "the redirect was not followed");
    }

    [TestMethod]
    public async Task ARefusedConnectionIsATransportFailure()
    {
        int port;
        using (var probe = new TcpListener(IPAddress.Loopback, 0))
        {
            probe.Start();
            port = ((IPEndPoint)probe.LocalEndpoint).Port;
        }
        using var transport = new HttpClientDarkyBoardTransport();
        var client = new DarkyBoardClient(new DarkyBoardConfig($"http://127.0.0.1:{port}", "tok", requestTimeout: TimeSpan.FromSeconds(2)), transport);
        var error = await Assert.ThrowsExactlyAsync<DarkyBoardClientException>(() => client.MeAsync());
        Assert.AreEqual(DarkyBoardClientErrorKind.TransportFailure, error.Kind);
    }

    // MARK: 5. Standalone offline, and no split-brain on a connected board's failures

    [TestMethod]
    public async Task StandaloneTasksStayUsableOfflineAndABoardErrorNeverFallsBackToThem()
    {
        // No board configured: standalone offline, and not one network call (the transport would fail the test).
        var offline = DarkyBoardCoordinator.FromEnvironment(new Dictionary<string, string>(), new ForbiddenBoardTransport());
        var status = await offline.StatusAsync(checkRemote: true);
        Assert.AreEqual((DarkyBoardConnection.StandaloneOffline, "standalone_offline"), (status.Connection, status.ModeName));
        Assert.IsNull(status.RemoteReachable);
        Assert.IsNull(status.BaseUrl);

        // The standalone helper registry (agent.task.*) works with no board.
        const string workspace = "workspace-offline-board";
        var t0 = DateTimeOffset.FromUnixTimeSeconds(1_750_000_000);
        var local = Helpers.Start("offline-1", null, "codex", null, "Offline standalone task", "implementer", null, "working", "runs_with_parent", workspace, null, t0);
        Assert.AreEqual("working", local.State);
        Helpers.Update("offline-1", "blocked", null, null, null, null, null, null, t0);
        Assert.AreEqual("completed", Helpers.Finish("offline-1", "completed", null, "Done offline", t0).State);
        var helpersBefore = Helpers.InWorkspace(workspace).Count;
        Assert.AreEqual(1, helpersBefore);

        // board.* with no board is an explicit board_unconfigured error that points at agent.task.*, and writes nothing locally.
        var unconfigured = await Assert.ThrowsExactlyAsync<ControlException>(() =>
            DarkyBoardControl.HandleAsync("board.task.create", Params(new { title = "Should not split-brain", channel = "engineering", role = "implementer", worker_id = "worker-a" }), offline));
        Assert.AreEqual("board_unconfigured", unconfigured.Code);
        Assert.AreEqual("""{"standalone_available":true}""", JsonSerializer.Serialize(unconfigured.Data));
        Assert.AreEqual(helpersBefore, Helpers.InWorkspace(workspace).Count);

        // A half-configured board fails closed and says why.
        var misconfigured = DarkyBoardCoordinator.FromEnvironment(new Dictionary<string, string> { ["PROGRAMA_DARKY_BOARD_URL"] = "http://127.0.0.1:8788" }, new ForbiddenBoardTransport());
        var broken = await Assert.ThrowsExactlyAsync<ControlException>(() => DarkyBoardControl.HandleAsync("board.task.list", Params(new { }), misconfigured));
        Assert.AreEqual("board_misconfigured", broken.Code);
        var brokenStatus = await misconfigured.StatusAsync();
        Assert.AreEqual(("misconfigured", true), (brokenStatus.ModeName, brokenStatus.ConfigError is not null));

        // A connected board that becomes unreachable is an explicit `unavailable`; nothing lands in the local registry.
        var clock = new FakeBoardClock();
        var server = new SyntheticDarkyBoardServer(clock);
        server.ForceTransportError(new HttpRequestException("connection refused"));
        var connected = MakeWorker("token-worker-a", server, Policy(clock, new DarkyBoardPolicySnapshot { Revision = "rev-1" }), clock);
        var unreachable = await Assert.ThrowsExactlyAsync<ControlException>(() =>
            DarkyBoardControl.HandleAsync("board.task.create", Params(new { title = "Remote unreachable task", channel = "engineering", role = "implementer", worker_id = "worker-a", policy_revision = "rev-1" }), connected));
        Assert.AreEqual("unavailable", unreachable.Code);
        Assert.AreEqual(1, server.RequestCount);
        Assert.AreEqual(helpersBefore, Helpers.InWorkspace(workspace).Count);

        var remoteDown = await connected.StatusAsync(checkRemote: true);
        Assert.AreEqual((DarkyBoardConnection.Connected, false, true), (remoteDown.Connection, remoteDown.RemoteReachable, remoteDown.Json()["standalone_available"]!.GetValue<bool>()));
        Assert.IsNotNull(remoteDown.RemoteError);
        Helpers.Discard("offline-1");
    }

    // MARK: 6. The control methods end to end

    [TestMethod]
    public async Task TheBoardMethodsRunTheWholeLifecycleOverTheControlHandlers()
    {
        var clock = new FakeBoardClock();
        var server = new SyntheticDarkyBoardServer(clock);
        var policy = Policy(clock, new DarkyBoardPolicySnapshot { Revision = "rev-v2", AllowedGrants = new HashSet<string> { "grant-v2" } });
        var board = MakeWorker("token-worker-a", server, policy, clock);

        async Task<JsonNode> Call(string method, object parameters) =>
            JsonNode.Parse(JsonSerializer.Serialize(await DarkyBoardControl.HandleAsync(method, Params(parameters), board)))!;
        async Task<ControlException> Refused(string method, object parameters) =>
            await Assert.ThrowsExactlyAsync<ControlException>(() => DarkyBoardControl.HandleAsync(method, Params(parameters), board));

        var status = await Call("board.status", new { check_remote = true });
        Assert.AreEqual(("connected", true, "worker-a"), ((string?)status["mode"], (bool?)status["remote_reachable"], (string?)status["actor"]));
        Assert.AreEqual("http://100.64.10.20:8788", (string?)status["base_url"]);
        Assert.AreEqual("engineering", (string?)status["default_channel"]);
        Assert.AreEqual(0, (int?)status["active_leases"]);

        var created = await Call("board.task.create", new
        {
            title = "V2 socket task", parent_issue = "INC-2489", role = "implementer", worker_id = "worker-a", event_id = "evt-v2-create",
            labels = new[] { "x", " " }, deps = Array.Empty<long>(), policy_revision = "rev-v2", grant_id = "grant-v2",
        });
        var createdIdentity = created["identity"]!;
        Assert.AreEqual(("INC-2489", "1", "implementer", 0, "evt-v2-create"),
            ((string?)createdIdentity["parent_issue"], (string?)createdIdentity["board_task_id"], (string?)createdIdentity["role"], (int?)createdIdentity["attempt"], (string?)createdIdentity["event_id"]));
        Assert.AreEqual("rev-v2", (string?)created["policy_revision"]);
        Assert.AreEqual(1, (int?)created["task"]!["id"]);

        var list = await Call("board.task.list", new { status = "queued" });
        Assert.AreEqual(1, (int?)list["count"]);

        var claim = await Call("board.task.claim", new { role = "implementer", worker_id = "worker-a", event_id = "evt-v2-claim", lease_seconds = 60, policy_revision = "rev-v2", grant_id = "grant-v2" });
        Assert.AreEqual(true, (bool?)claim["claimed"]);
        Assert.AreEqual(1, (int?)claim["identity"]!["attempt"]);
        Assert.AreEqual("INC-2489", (string?)claim["identity"]!["parent_issue"]);
        Assert.AreEqual("2025-06-15T15:07:40.000Z", (string?)claim["lease_expires_at"], "the lease expiry is ISO 8601 with milliseconds, in UTC");
        var leaseToken = (string)claim["lease_token"]!;

        object Lease(object? extra = null) => new Dictionary<string, object?>(extra is null ? [] : JsonSerializer.Deserialize<Dictionary<string, object?>>(JsonSerializer.Serialize(extra))!)
        {
            ["board_task_id"] = "1", ["lease_token"] = leaseToken, ["attempt"] = 1, ["role"] = "implementer", ["worker_id"] = "worker-a",
            ["parent_issue"] = "INC-2489", ["policy_revision"] = "rev-v2", ["grant_id"] = "grant-v2",
        };

        var renewed = await Call("board.task.renew", Lease(new { event_id = "evt-v2-renew", lease_seconds = 120 }));
        Assert.AreEqual("2025-06-15T15:08:40.000Z", (string?)renewed["lease_expires_at"]);
        Assert.AreEqual(leaseToken, (string?)renewed["lease_token"]);

        var posted = await Call("board.task.post", Lease(new { body = "Working via v2 socket", event_id = "evt-v2-post", payload = new { step = 1 }, payload_schema = "step/v1", @internal = true }));
        Assert.AreEqual(("Working via v2 socket", true, "step/v1"), ((string?)posted["post"]!["body"], (bool?)posted["post"]!["internal"], (string?)posted["post"]!["payload_schema"]));

        policy.Revoke();
        var denied = await Refused("board.task.complete", Lease(new { result = new { ok = true } }));
        Assert.AreEqual("policy_denied", denied.Code);
        Assert.AreEqual("""{"policy_code":"policy_revoked"}""", JsonSerializer.Serialize(denied.Data));
        policy.Update(snapshot => snapshot with { Revoked = false });

        var completed = await Call("board.task.complete", Lease(new { result = new { ok = true }, event_id = "evt-v2-complete" }));
        Assert.AreEqual("completed", (string?)completed["task"]!["status"]);
        Assert.AreEqual(true, (bool?)completed["task"]!["result"]!["ok"]);

        // A second worker's view: the completed lease is gone, and the board calls the next claim empty.
        var empty = await Call("board.task.claim", new { role = "implementer", worker_id = "worker-a", policy_revision = "rev-v2", grant_id = "grant-v2" });
        Assert.AreEqual(false, (bool?)empty["claimed"]);
        Assert.IsNull(empty["identity"]);
    }

    [TestMethod]
    public async Task TheBoardMethodsAnswerStaleLeasesAndMismatchedAttemptsWithTheirOwnCodes()
    {
        var clock = new FakeBoardClock();
        var server = new SyntheticDarkyBoardServer(clock);
        var policy = Policy(clock, new DarkyBoardPolicySnapshot { Revision = "rev" });
        var board = MakeWorker("token-worker-a", server, policy, clock);
        async Task<ControlException> Refused(string method, object parameters) =>
            await Assert.ThrowsExactlyAsync<ControlException>(() => DarkyBoardControl.HandleAsync(method, Params(parameters), board));

        await board.CreateTaskAsync("t", "implementer", "worker-a");
        var claim = (await board.ClaimAsync("implementer", "worker-a", leaseSeconds: 30, policyCheck: new DarkyBoardPolicyCheck("rev")))!;
        var lease = new { board_task_id = "1", lease_token = claim.Lease.LeaseToken, role = "implementer", worker_id = "worker-a", policy_revision = "rev" };

        var wrongAttempt = await Refused("board.task.post", new { lease.board_task_id, lease.lease_token, attempt = 2, lease.role, lease.worker_id, lease.policy_revision, body = "x" });
        Assert.AreEqual("attempt_mismatch", wrongAttempt.Code);
        Assert.AreEqual("""{"board_task_id":"1","expected_attempt":1,"actual_attempt":2}""", JsonSerializer.Serialize(wrongAttempt.Data));

        clock.Advance(31);
        var stale = await Refused("board.task.renew", new { lease.board_task_id, lease.lease_token, attempt = 1, lease.role, lease.worker_id, lease.policy_revision });
        Assert.AreEqual("stale_lease", stale.Code);
        Assert.AreEqual("""{"board_task_id":"1","attempt":1}""", JsonSerializer.Serialize(stale.Data));

        var unknown = await Refused("board.task.fail", new { board_task_id = "99", lease_token = "L", attempt = 1, role = "r", worker_id = "w", error = "boom" });
        Assert.AreEqual(("not_found", """{"board_task_id":"99"}"""), (unknown.Code, JsonSerializer.Serialize(unknown.Data)));
    }

    [TestMethod]
    public async Task TheBoardMethodsRejectBadParametersBeforeTouchingTheBoard()
    {
        var server = new SyntheticDarkyBoardServer(new FakeBoardClock());
        var board = MakeWorker("token-worker-a", server, Policy(new FakeBoardClock(), new DarkyBoardPolicySnapshot { Revision = "rev" }), new FakeBoardClock());
        async Task<string> Code(string method, object parameters) =>
            (await Assert.ThrowsExactlyAsync<ControlException>(() => DarkyBoardControl.HandleAsync(method, Params(parameters), board))).Code;

        Assert.AreEqual("invalid_params", await Code("board.task.create", new { }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = "   " }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = 5 }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = new string('x', 2_049) }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = "t", labels = "a" }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = "t", labels = new object[] { 1 } }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = "t", deps = new object[] { 1.5 } }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = "t", max_attempts = 0 }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = "t", delay_seconds = -1 }));
        Assert.AreEqual("invalid_params", await Code("board.task.create", new { title = "t", exclude_dep_vendors = "maybe" }));
        Assert.AreEqual("invalid_params", await Code("board.task.claim", new { role = "r" }));
        Assert.AreEqual("invalid_params", await Code("board.task.claim", new { role = "r", worker_id = "w", lease_seconds = 0 }));
        Assert.AreEqual("invalid_params", await Code("board.task.renew", new { board_task_id = "1", lease_token = "L", role = "r", worker_id = "w" }), "attempt is required");
        Assert.AreEqual("invalid_params", await Code("board.task.post", new { board_task_id = "../me", lease_token = "L", attempt = 1, role = "r", worker_id = "w", body = "b", policy_revision = "rev" }));
        Assert.AreEqual("invalid_params", await Code("board.task.fail", new { board_task_id = "1", lease_token = "L", attempt = 1, role = "r", worker_id = "w" }), "error is required");
        Assert.AreEqual("invalid_params", await Code("board.status", new { check_remote = "sometimes" }));
        Assert.AreEqual("method_not_found", await Code("board.task.cancel", new { }));
        Assert.AreEqual(0, server.RequestCount);

        // Numbers and flags are read as the macOS handlers read them: whole floats and numeric strings count.
        var listed = await DarkyBoardControl.HandleAsync("board.task.list", Params(new { limit = "3", labels = new[] { " " } }), board);
        Assert.AreEqual(0, (int?)JsonNode.Parse(JsonSerializer.Serialize(listed))!["count"]);
        Assert.AreEqual(1, server.RequestCount);
        Assert.AreEqual("channel=engineering&limit=3", new Uri(server.Requests[0].Url).Query.TrimStart('?'));
    }

    [TestMethod]
    public void EveryBoardMethodIsInTheContractAndListedForCapabilities()
    {
        CollectionAssert.AreEquivalent(
            new[] { "board.status", "board.task.create", "board.task.list", "board.task.claim", "board.task.renew", "board.task.post", "board.task.complete", "board.task.fail" },
            DarkyBoardControl.Methods);
    }

    /// <summary>A one-connection-at-a-time HTTP/1.1 server on loopback, for the real HttpClient transport.</summary>
    private sealed class RawHttpServer : IDisposable
    {
        internal sealed record ReceivedRequest(string RequestLine, Dictionary<string, string> Headers, byte[] Body);

        private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
        private readonly Queue<(int Status, string Body, string ExtraHeaders)> _answers = new();
        private readonly List<ReceivedRequest> _received = [];
        private readonly object _lock = new();

        internal RawHttpServer()
        {
            _listener.Start();
            _ = Task.Run(AcceptLoopAsync);
        }

        internal int Port => ((IPEndPoint)_listener.LocalEndpoint).Port;

        internal List<ReceivedRequest> Received { get { lock (_lock) return _received.ToList(); } }

        internal void Respond(int status, string body, string extraHeaders = "")
        {
            lock (_lock) _answers.Enqueue((status, body, extraHeaders));
        }

        private async Task AcceptLoopAsync()
        {
            try
            {
                while (true)
                {
                    using var client = await _listener.AcceptTcpClientAsync();
                    await ServeAsync(client);
                }
            }
            catch (Exception error) when (error is ObjectDisposedException or SocketException or InvalidOperationException) { }
        }

        private async Task ServeAsync(TcpClient client)
        {
            var stream = client.GetStream();
            var head = new List<byte>();
            var one = new byte[1];
            while (!(head.Count >= 4 && head[^4] == '\r' && head[^3] == '\n' && head[^2] == '\r' && head[^1] == '\n'))
            {
                if (await stream.ReadAsync(one) == 0) return;
                head.Add(one[0]);
            }
            var lines = Encoding.ASCII.GetString(head.ToArray()).Split("\r\n", StringSplitOptions.RemoveEmptyEntries);
            var headers = lines.Skip(1).Select(line => line.Split(':', 2)).ToDictionary(pair => pair[0].Trim().ToLowerInvariant(), pair => pair[1].Trim());
            var body = new byte[headers.TryGetValue("content-length", out var length) ? int.Parse(length) : 0];
            for (var read = 0; read < body.Length;) read += await stream.ReadAsync(body.AsMemory(read));
            (int Status, string Body, string ExtraHeaders) answer;
            lock (_lock)
            {
                _received.Add(new ReceivedRequest(lines[0], headers, body));
                answer = _answers.Count > 0 ? _answers.Dequeue() : (500, "{}", "");
            }
            var payload = Encoding.UTF8.GetBytes(answer.Body);
            var response = $"HTTP/1.1 {answer.Status} X\r\nContent-Type: application/json\r\nContent-Length: {payload.Length}\r\n{answer.ExtraHeaders}Connection: close\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(response));
            await stream.WriteAsync(payload);
            await stream.FlushAsync();
        }

        public void Dispose() => _listener.Stop();
    }
}
