import Foundation
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

// MARK: - Deterministic Virtual Clock

private final class FakeBoardClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(start: Date = Date(timeIntervalSince1970: 1_750_000_000)) {
        self.current = start
    }

    var now: Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

// MARK: - Faithful In-Memory Synthetic Darky Board Server

/// Implements Darky's `/board/v1/*` HTTP contract in memory for 100% offline behavioral tests:
/// bearer auth, explicit `Content-Length`, strict `_FIELDS` whitelist, lease expiry, reclaim,
/// attempt bumping, and stale-holder rejection.
private final class SyntheticDarkyBoardServer: DarkyBoardTransport, @unchecked Sendable {
    struct StoredTask {
        let id: Int64
        var channel: String
        var title: String
        var body: String?
        var labels: [String]
        var linearIssue: String?
        var idempotencyKey: String?
        var status: String
        var attempt: Int
        var leaseToken: String?
        var leaseExpiresAt: Date?
        var claimedBy: String?
        var result: DarkyBoardJSONValue?
        var receipt: DarkyBoardJSONValue?
        var posts: [[String: DarkyBoardJSONValue]]
    }

    private let lock = NSLock()
    private let clock: FakeBoardClock
    private let actorByToken: [String: String]
    private var nextTaskID: Int64 = 1
    private var nextPostID: Int64 = 1
    private var nextLeaseSeq: Int = 1
    private var tasks: [Int64: StoredTask] = [:]
    private var taskIDByIdempotencyKey: [String: Int64] = [:]
    private(set) var recordedRequests: [URLRequest] = []
    private var forcedTransportError: Error?

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(
        clock: FakeBoardClock,
        actorByToken: [String: String] = [
            "token-worker-a": "worker-a",
            "token-worker-b": "worker-b",
        ]
    ) {
        self.clock = clock
        self.actorByToken = actorByToken
    }

    func setForcedTransportError(_ error: Error?) {
        lock.withLock { forcedTransportError = error }
    }

    func requestCount() -> Int {
        lock.withLock { recordedRequests.count }
    }

    func storedTask(id: Int64) -> StoredTask? {
        lock.withLock { tasks[id] }
    }

    func send(_ request: URLRequest) async throws -> DarkyBoardHTTPResponse {
        let transportError: Error? = lock.withLock {
            recordedRequests.append(request)
            return forcedTransportError
        }
        if let transportError {
            throw transportError
        }
        return lock.withLock { handleLocked(request) }
    }

    private func handleLocked(_ request: URLRequest) -> DarkyBoardHTTPResponse {
        // 1. Authenticate Bearer token identically to darky/agent_board/api.py
        guard let auth = request.value(forHTTPHeaderField: "Authorization"),
              auth.hasPrefix("Bearer ") else {
            return errorResponse(401, code: "unauthorized", message: "missing bearer token")
        }
        let token = String(auth.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespaces)
        guard let actor = actorByToken[token] else {
            return errorResponse(401, code: "unauthorized", message: "unknown or revoked token")
        }

        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return errorResponse(400, code: "bad_request", message: "malformed URL")
        }
        let method = request.httpMethod ?? "GET"
        var path = components.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }

        expireStaleLeasesLocked()

        if method == "GET" && path == "/board/v1/me" {
            return jsonResponse(200, .object(["name": .string(actor)]))
        }

        if method == "POST" && path == "/board/v1/tasks" {
            switch parseBody(request, verb: "create") {
            case .error(let resp): return resp
            case .ok(let data):
                if let rawKey = data["idempotency_key"], case .null = rawKey {
                    return errorResponse(400, code: "bad_request", message: "idempotency_key must be an identifier")
                }
                if let key = data["idempotency_key"]?.stringValue, let existingID = taskIDByIdempotencyKey[key],
                   let existing = tasks[existingID] {
                    var payload: [String: DarkyBoardJSONValue] = taskJSON(existing)
                    payload["replayed"] = .bool(true)
                    return jsonResponse(200, .object(payload))
                }
                guard let channel = data["channel"]?.stringValue, !channel.isEmpty,
                      let title = data["title"]?.stringValue, !title.isEmpty else {
                    return errorResponse(400, code: "bad_request", message: "channel and title are required")
                }
                let id = nextTaskID
                nextTaskID += 1
                let task = StoredTask(
                    id: id,
                    channel: channel,
                    title: title,
                    body: data["body"]?.stringValue,
                    labels: data["labels"]?.stringArrayValue ?? [],
                    linearIssue: data["linear_issue"]?.stringValue,
                    idempotencyKey: data["idempotency_key"]?.stringValue,
                    status: "queued",
                    attempt: 0,
                    leaseToken: nil,
                    leaseExpiresAt: nil,
                    claimedBy: nil,
                    result: nil,
                    receipt: nil,
                    posts: []
                )
                tasks[id] = task
                if let key = task.idempotencyKey {
                    taskIDByIdempotencyKey[key] = id
                }
                return jsonResponse(201, .object(taskJSON(task)))
            }
        }

        if method == "GET" && path == "/board/v1/tasks" {
            let queryItems = components.queryItems ?? []
            let channel = queryItems.first(where: { $0.name == "channel" })?.value
            let status = queryItems.first(where: { $0.name == "status" })?.value
            let labels = queryItems.filter { $0.name == "label" }.compactMap(\.value)
            let limit = queryItems.first(where: { $0.name == "limit" })?.value.flatMap(Int.init) ?? 50
            let filtered = tasks.values
                .filter { task in
                    (channel == nil || task.channel == channel)
                        && (status == nil || task.status == status)
                        && (labels.isEmpty || Set(labels).isSubset(of: Set(task.labels)))
                }
                .sorted { $0.id < $1.id }
                .prefix(limit)
                .map { DarkyBoardJSONValue.object(taskJSON($0)) }
            return jsonResponse(200, .object(["tasks": .array(Array(filtered))]))
        }

        if method == "POST" && path == "/board/v1/tasks/claim" {
            switch parseBody(request, verb: "claim") {
            case .error(let resp): return resp
            case .ok(let data):
                let channel = data["channel"]?.stringValue ?? ""
                let requestedLabels = data["labels"]?.stringArrayValue ?? []
                let leaseSeconds = data["lease_seconds"]?.intValue ?? 600
                guard let candidateID = tasks.values
                    .filter({ task in
                        task.status == "queued"
                            && (channel.isEmpty || task.channel == channel)
                            && (requestedLabels.isEmpty || Set(requestedLabels).isSubset(of: Set(task.labels)))
                    })
                    .sorted(by: { $0.id < $1.id })
                    .first?.id,
                    var task = tasks[candidateID] else {
                    return jsonResponse(200, .object(["task": .null]))
                }
                task.status = "claimed"
                task.attempt += 1
                let token = "lease-\(task.id)-attempt-\(task.attempt)-seq-\(nextLeaseSeq)"
                nextLeaseSeq += 1
                task.leaseToken = token
                task.leaseExpiresAt = clock.now.addingTimeInterval(TimeInterval(leaseSeconds))
                task.claimedBy = actor
                tasks[candidateID] = task
                return jsonResponse(200, .object(["task": .object(taskJSON(task))]))
            }
        }

        if path.hasPrefix("/board/v1/tasks/") {
            let suffix = String(path.dropFirst("/board/v1/tasks/".count))
            let parts = suffix.split(separator: "/").map(String.init)
            guard let idText = parts.first, let taskID = Int64(idText) else {
                return errorResponse(404, code: "not_found", message: "no such endpoint")
            }
            guard var task = tasks[taskID] else {
                return errorResponse(404, code: "not_found", message: "task not found")
            }
            if parts.count == 1 && method == "GET" {
                return jsonResponse(200, .object(taskJSON(task)))
            }
            guard parts.count == 2 else {
                return errorResponse(404, code: "not_found", message: "no such endpoint")
            }
            let verb = parts[1]
            if verb == "receipt" {
                guard method == "GET" else {
                    return errorResponse(405, code: "method_not_allowed", message: "use GET for task receipt")
                }
                return jsonResponse(200, .object([
                    "task_id": .int(taskID),
                    "receipt": task.receipt ?? .null,
                ]))
            }
            guard method == "POST" else {
                return errorResponse(405, code: "method_not_allowed", message: "use POST for task actions")
            }

            switch parseBody(request, verb: verb) {
            case .error(let resp): return resp
            case .ok(let data):
                if verb == "cancel" {
                    task.status = "cancelled"
                    task.leaseToken = nil
                    task.leaseExpiresAt = nil
                    tasks[taskID] = task
                    return jsonResponse(200, .object(taskJSON(task)))
                }

                let leaseToken = data["lease_token"]?.stringValue ?? ""
                guard task.status == "claimed",
                      let activeToken = task.leaseToken,
                      activeToken == leaseToken,
                      task.claimedBy == actor,
                      let expiresAt = task.leaseExpiresAt,
                      clock.now < expiresAt else {
                    return errorResponse(
                        409,
                        code: "stale_lease",
                        message: "lease is expired or superseded by another holder"
                    )
                }

                switch verb {
                case "renew":
                    let leaseSeconds = data["lease_seconds"]?.intValue ?? 600
                    task.leaseExpiresAt = clock.now.addingTimeInterval(TimeInterval(leaseSeconds))
                    tasks[taskID] = task
                    return jsonResponse(200, .object(taskJSON(task)))

                case "posts":
                    let postID = nextPostID
                    nextPostID += 1
                    var postObj: [String: DarkyBoardJSONValue] = [
                        "id": .int(postID),
                        "task_id": .int(taskID),
                        "actor": .string(actor),
                        "body": .string(data["body"]?.stringValue ?? ""),
                        "internal": .bool(data["internal"]?.boolValue ?? false),
                    ]
                    if let payload = data["payload"] { postObj["payload"] = payload }
                    if let schema = data["payload_schema"] { postObj["payload_schema"] = schema }
                    task.posts.append(postObj)
                    tasks[taskID] = task
                    return jsonResponse(201, .object(postObj))

                case "complete":
                    task.status = "completed"
                    task.result = data["result"]
                    if let receipt = data["receipt"] {
                        task.receipt = receipt
                    }
                    task.leaseToken = nil
                    task.leaseExpiresAt = nil
                    tasks[taskID] = task
                    return jsonResponse(200, .object(taskJSON(task)))

                case "fail":
                    let isFinal = data["final"]?.boolValue ?? false
                    task.status = isFinal ? "failed" : "queued"
                    task.leaseToken = nil
                    task.leaseExpiresAt = nil
                    task.claimedBy = nil
                    tasks[taskID] = task
                    return jsonResponse(200, .object(taskJSON(task)))

                default:
                    return errorResponse(404, code: "not_found", message: "unknown task verb")
                }
            }
        }

        return errorResponse(404, code: "not_found", message: "no such endpoint")
    }

    private func expireStaleLeasesLocked() {
        let now = clock.now
        for (id, var task) in tasks where task.status == "claimed" {
            if let expiresAt = task.leaseExpiresAt, now >= expiresAt {
                task.status = "queued"
                task.leaseToken = nil
                task.leaseExpiresAt = nil
                task.claimedBy = nil
                tasks[id] = task
            }
        }
    }

    private enum BodyParseResult {
        case ok([String: DarkyBoardJSONValue])
        case error(DarkyBoardHTTPResponse)
    }

    private func parseBody(
        _ request: URLRequest,
        verb: String
    ) -> BodyParseResult {
        guard let contentLengthHeader = request.value(forHTTPHeaderField: "Content-Length"),
              let expectedLength = Int(contentLengthHeader) else {
            return .error(errorResponse(400, code: "bad_request", message: "send one Content-Length and no Transfer-Encoding"))
        }
        guard request.value(forHTTPHeaderField: "Transfer-Encoding") == nil else {
            return .error(errorResponse(400, code: "bad_request", message: "Transfer-Encoding is forbidden"))
        }
        let bodyData = request.httpBody ?? Data()
        guard bodyData.count == expectedLength else {
            return .error(errorResponse(400, code: "bad_request", message: "body length mismatch"))
        }
        guard let decoded = try? JSONDecoder().decode(DarkyBoardJSONValue.self, from: bodyData),
              let dict = decoded.objectValue else {
            return .error(errorResponse(400, code: "bad_request", message: "body must be a JSON object"))
        }
        guard let allowed = DarkyBoardClient.allowedFields[verb] else {
            return .error(errorResponse(404, code: "not_found", message: "unknown verb"))
        }
        let unknown = Set(dict.keys).subtracting(allowed)
        if !unknown.isEmpty {
            return .error(errorResponse(
                400,
                code: "bad_request",
                message: "unknown fields: \(unknown.sorted().joined(separator: ", "))"
            ))
        }
        return .ok(dict)
    }

    private func taskJSON(_ task: StoredTask) -> [String: DarkyBoardJSONValue] {
        var obj: [String: DarkyBoardJSONValue] = [
            "id": .int(task.id),
            "channel": .string(task.channel),
            "title": .string(task.title),
            "status": .string(task.status),
            "labels": .array(task.labels.map { .string($0) }),
            "attempt": .int(Int64(task.attempt)),
            "replayed": .bool(false),
        ]
        if let body = task.body { obj["body"] = .string(body) }
        if let linearIssue = task.linearIssue { obj["linear_issue"] = .string(linearIssue) }
        if let idempotencyKey = task.idempotencyKey { obj["idempotency_key"] = .string(idempotencyKey) }
        if let leaseToken = task.leaseToken { obj["lease_token"] = .string(leaseToken) }
        if let leaseExpiresAt = task.leaseExpiresAt {
            obj["lease_expires_at"] = .string(Self.isoFormatter.string(from: leaseExpiresAt))
        }
        if let claimedBy = task.claimedBy { obj["claimed_by"] = .string(claimedBy) }
        if let result = task.result { obj["result"] = result }
        return obj
    }

    private func jsonResponse(_ status: Int, _ value: DarkyBoardJSONValue) -> DarkyBoardHTTPResponse {
        let data = (try? JSONEncoder().encode(value)) ?? Data()
        return DarkyBoardHTTPResponse(
            statusCode: status,
            headers: ["Content-Type": "application/json", "Content-Length": String(data.count)],
            body: data
        )
    }

    private func errorResponse(_ status: Int, code: String, message: String) -> DarkyBoardHTTPResponse {
        jsonResponse(status, .object([
            "error": .string(code),
            "message": .string(message),
        ]))
    }
}

// MARK: - Test Suite

final class DarkyBoardBridgeTests: XCTestCase {
    private func makeWorker(
        token: String,
        transport: DarkyBoardTransport,
        policy: DarkyBoardPolicyValidating,
        clock: FakeBoardClock
    ) throws -> DarkyBoardCoordinator {
        let config = try DarkyBoardConfig(
            baseURLString: "http://100.64.10.20:8788",
            bearerToken: token,
            defaultChannel: "engineering"
        )
        let client = DarkyBoardClient(config: config, transport: transport)
        return DarkyBoardCoordinator(
            client: client,
            policyValidator: policy,
            clock: { clock.now }
        )
    }

    // MARK: 1. Separate Identifiers Preserved

    func testSeparateIdentifiersPreservedAcrossCreateClaimPostComplete() async throws {
        let clock = FakeBoardClock()
        let server = SyntheticDarkyBoardServer(clock: clock)
        let policy = DarkyBoardPolicyValidator(
            snapshot: DarkyBoardPolicySnapshot(
                revision: "policy-rev-1",
                allowedGrants: ["grant-a"],
                allowedRoles: ["implementer", "planner"],
                allowedChannels: ["engineering"]
            ),
            clock: { clock.now }
        )
        let workerA = try makeWorker(token: "token-worker-a", transport: server, policy: policy, clock: clock)
        let grant = DarkyBoardPolicyCheck(policyRevision: "policy-rev-1", grantID: "grant-a")

        let created = try await workerA.createTask(
            title: "Wire Darky board bridge",
            parentIssue: "INC-2489",
            role: "planner",
            workerID: "worker-a",
            eventID: "evt-create-001",
            policyCheck: grant
        )
        XCTAssertEqual(created.identity.parentIssue, "INC-2489")
        XCTAssertEqual(created.identity.boardTaskID, "1")
        XCTAssertEqual(created.identity.role, "planner")
        XCTAssertEqual(created.identity.attempt, 0)
        XCTAssertEqual(created.identity.eventID, "evt-create-001")
        XCTAssertEqual(
            Set([
                created.identity.parentIssue!,
                created.identity.boardTaskID,
                created.identity.role,
                String(created.identity.attempt),
                created.identity.eventID,
            ]).count,
            5,
            "All five identifiers must remain distinct and unconflated"
        )

        let claim = try await XCTUnwrapAsync(
            try await workerA.claim(
                role: "implementer",
                workerID: "worker-a",
                eventID: "evt-claim-002",
                policyCheck: grant
            )
        )
        XCTAssertEqual(claim.lease.identity.parentIssue, "INC-2489")
        XCTAssertEqual(claim.lease.identity.boardTaskID, "1")
        XCTAssertEqual(claim.lease.identity.role, "implementer")
        XCTAssertEqual(claim.lease.identity.attempt, 1)
        XCTAssertEqual(claim.lease.identity.eventID, "evt-claim-002")

        let posted = try await workerA.post(
            lease: claim.lease,
            body: "Implemented HTTP client",
            payload: .object(["step": .string("client")]),
            eventID: "evt-post-003",
            policyCheck: grant
        )
        XCTAssertEqual(posted.identity.parentIssue, "INC-2489")
        XCTAssertEqual(posted.identity.boardTaskID, "1")
        XCTAssertEqual(posted.identity.role, "implementer")
        XCTAssertEqual(posted.identity.attempt, 1)
        XCTAssertEqual(posted.identity.eventID, "evt-post-003")

        let completed = try await workerA.complete(
            lease: claim.lease,
            result: .object(["status": .string("merged")]),
            eventID: "evt-complete-004",
            policyCheck: grant
        )
        XCTAssertEqual(completed.identity.parentIssue, "INC-2489")
        XCTAssertEqual(completed.identity.boardTaskID, "1")
        XCTAssertEqual(completed.identity.role, "implementer")
        XCTAssertEqual(completed.identity.attempt, 1)
        XCTAssertEqual(completed.identity.eventID, "evt-complete-004")
        XCTAssertEqual(completed.task.status, "completed")
        XCTAssertEqual(completed.task.result, .object(["status": .string("merged")]))
    }

    // MARK: 2. Two-Worker Claim -> Expiry -> Reclaim -> Stale Rejection -> Current Holder Completes

    func testTwoWorkerClaimExpiryReclaimAndStaleCompletionRejection() async throws {
        let clock = FakeBoardClock()
        let server = SyntheticDarkyBoardServer(clock: clock)
        let policy = DarkyBoardPolicyValidator(
            snapshot: DarkyBoardPolicySnapshot(
                revision: "policy-rev-2",
                allowedGrants: ["grant-a", "grant-b"]
            ),
            clock: { clock.now }
        )

        let workerA = try makeWorker(token: "token-worker-a", transport: server, policy: policy, clock: clock)
        let workerB = try makeWorker(token: "token-worker-b", transport: server, policy: policy, clock: clock)
        let grantA = DarkyBoardPolicyCheck(policyRevision: "policy-rev-2", grantID: "grant-a")
        let grantB = DarkyBoardPolicyCheck(policyRevision: "policy-rev-2", grantID: "grant-b")

        // Create shared task
        let created = try await workerA.createTask(
            title: "Two-worker handoff task",
            parentIssue: "INC-2489",
            role: "implementer",
            workerID: "worker-a",
            eventID: "evt-two-create",
            policyCheck: grantA
        )
        XCTAssertEqual(created.identity.boardTaskID, "1")

        // Worker A claims attempt 1 with a 60s lease
        let claimA = try await XCTUnwrapAsync(
            try await workerA.claim(
                leaseSeconds: 60,
                role: "implementer",
                workerID: "worker-a",
                eventID: "evt-claim-a",
                policyCheck: grantA
            )
        )
        XCTAssertEqual(claimA.lease.identity.attempt, 1)

        // While Worker A's lease is active, Worker B cannot claim the same task
        let prematureClaimB = try await workerB.claim(
            leaseSeconds: 60,
            role: "implementer",
            workerID: "worker-b",
            eventID: "evt-claim-b-early",
            policyCheck: grantB
        )
        XCTAssertNil(prematureClaimB)

        // Advance clock past Worker A's 60s lease -> lease expires
        clock.advance(by: 65)

        // Worker B reclaims -> attempt 2 with a distinct lease token
        let claimB = try await XCTUnwrapAsync(
            try await workerB.claim(
                leaseSeconds: 120,
                role: "implementer",
                workerID: "worker-b",
                eventID: "evt-claim-b-reclaim",
                policyCheck: grantB
            )
        )
        XCTAssertEqual(claimB.lease.identity.boardTaskID, "1")
        XCTAssertEqual(claimB.lease.identity.parentIssue, "INC-2489")
        XCTAssertEqual(claimB.lease.identity.attempt, 2)
        XCTAssertNotEqual(claimB.lease.leaseToken, claimA.lease.leaseToken)

        // Worker A's stale renew, post, fail, and complete MUST ALL be rejected
        await assertCoordinatorError(
            try await workerA.renew(lease: claimA.lease, leaseSeconds: 60, eventID: "evt-stale-renew", policyCheck: grantA)
        ) { error in
            guard case .staleLease(let taskID, let attempt, _) = error else {
                return XCTFail("Expected staleLease on renew, got \(error)")
            }
            XCTAssertEqual(taskID, "1")
            XCTAssertEqual(attempt, 1)
        }

        await assertCoordinatorError(
            try await workerA.post(lease: claimA.lease, body: "stale update", eventID: "evt-stale-post", policyCheck: grantA)
        ) { error in
            guard case .staleLease(let taskID, let attempt, _) = error else {
                return XCTFail("Expected staleLease on post, got \(error)")
            }
            XCTAssertEqual(taskID, "1")
            XCTAssertEqual(attempt, 1)
        }

        await assertCoordinatorError(
            try await workerA.fail(lease: claimA.lease, error: "stale crash", final: true, eventID: "evt-stale-fail", policyCheck: grantA)
        ) { error in
            guard case .staleLease(let taskID, let attempt, _) = error else {
                return XCTFail("Expected staleLease on fail, got \(error)")
            }
            XCTAssertEqual(taskID, "1")
            XCTAssertEqual(attempt, 1)
        }

        await assertCoordinatorError(
            try await workerA.complete(
                lease: claimA.lease,
                result: .object(["winner": .string("worker-a-stale")]),
                eventID: "evt-stale-complete",
                policyCheck: grantA
            )
        ) { error in
            guard case .staleLease(let taskID, let attempt, _) = error else {
                return XCTFail("Expected staleLease on complete, got \(error)")
            }
            XCTAssertEqual(taskID, "1")
            XCTAssertEqual(attempt, 1)
        }

        // Server state must still belong to Worker B (attempt 2), untouched by stale Worker A
        let midTask = try XCTUnwrap(server.storedTask(id: 1))
        XCTAssertEqual(midTask.status, "claimed")
        XCTAssertEqual(midTask.attempt, 2)
        XCTAssertEqual(midTask.claimedBy, "worker-b")
        XCTAssertNil(midTask.result)

        // Worker B (current lease holder on attempt 2) posts and completes successfully
        let postB = try await workerB.post(
            lease: claimB.lease,
            body: "Reclaimed and finishing",
            eventID: "evt-post-b",
            policyCheck: grantB
        )
        XCTAssertEqual(postB.identity.attempt, 2)

        let completeB = try await workerB.complete(
            lease: claimB.lease,
            result: .object(["winner": .string("worker-b")]),
            eventID: "evt-complete-b",
            policyCheck: grantB
        )
        XCTAssertEqual(completeB.task.status, "completed")
        XCTAssertEqual(completeB.task.result, .object(["winner": .string("worker-b")]))
        XCTAssertEqual(completeB.identity.attempt, 2)

        // Even a second completion from Worker A after completion is rejected (stale)
        await assertCoordinatorError(
            try await workerA.complete(
                lease: claimA.lease,
                result: .object(["winner": .string("worker-a-late")]),
                eventID: "evt-late-complete",
                policyCheck: grantA
            )
        ) { error in
            guard case .staleLease = error else {
                return XCTFail("Expected staleLease after completion, got \(error)")
            }
        }
    }

    // MARK: 3. Independent Policy Validation (Fail-Closed Even With Valid Active Lease)

    func testPolicyValidationIsIndependentOfLeaseAndFailsClosed() async throws {
        let clock = FakeBoardClock()
        let server = SyntheticDarkyBoardServer(clock: clock)
        let policy = DarkyBoardPolicyValidator(
            snapshot: DarkyBoardPolicySnapshot(
                revision: "rev-1",
                allowedGrants: ["grant-valid"],
                allowedRoles: ["implementer"],
                allowedChannels: ["engineering"]
            ),
            clock: { clock.now }
        )
        let worker = try makeWorker(token: "token-worker-b", transport: server, policy: policy, clock: clock)
        let validPolicy = DarkyBoardPolicyCheck(policyRevision: "rev-1", grantID: "grant-valid")

        _ = try await worker.createTask(
            title: "Policy-gated task",
            parentIssue: "INC-2489",
            role: "implementer",
            workerID: "worker-b",
            eventID: "evt-pol-create",
            policyCheck: validPolicy
        )
        let claim = try await XCTUnwrapAsync(
            try await worker.claim(
                leaseSeconds: 600,
                role: "implementer",
                workerID: "worker-b",
                eventID: "evt-pol-claim",
                policyCheck: validPolicy
            )
        )

        // Lease is completely valid & unexpired; now revoke policy mid-lease
        policy.revoke()
        let requestsBeforeDenials = server.requestCount()

        await assertCoordinatorError(
            try await worker.renew(lease: claim.lease, leaseSeconds: 600, eventID: "evt-pol-renew", policyCheck: validPolicy)
        ) { error in
            guard case .policyDenied(let code, _) = error else {
                return XCTFail("Expected policyDenied on renew, got \(error)")
            }
            XCTAssertEqual(code, "policy_revoked")
        }

        await assertCoordinatorError(
            try await worker.post(lease: claim.lease, body: "blocked post", eventID: "evt-pol-post", policyCheck: validPolicy)
        ) { error in
            guard case .policyDenied(let code, _) = error else {
                return XCTFail("Expected policyDenied on post, got \(error)")
            }
            XCTAssertEqual(code, "policy_revoked")
        }

        await assertCoordinatorError(
            try await worker.fail(lease: claim.lease, error: "blocked fail", eventID: "evt-pol-fail", policyCheck: validPolicy)
        ) { error in
            guard case .policyDenied(let code, _) = error else {
                return XCTFail("Expected policyDenied on fail, got \(error)")
            }
            XCTAssertEqual(code, "policy_revoked")
        }

        await assertCoordinatorError(
            try await worker.complete(
                lease: claim.lease,
                result: .object(["ok": .bool(true)]),
                eventID: "evt-pol-complete",
                policyCheck: validPolicy
            )
        ) { error in
            guard case .policyDenied(let code, _) = error else {
                return XCTFail("Expected policyDenied on complete, got \(error)")
            }
            XCTAssertEqual(code, "policy_revoked")
        }

        // Policy denials must fail-closed BEFORE sending any HTTP request
        XCTAssertEqual(server.requestCount(), requestsBeforeDenials)
        XCTAssertEqual(server.storedTask(id: 1)?.status, "claimed")

        // Unrevoke, but rotate revision -> stale revision rev-1 must be denied
        policy.update {
            $0.revoked = false
            $0.revision = "rev-2"
        }
        await assertCoordinatorError(
            try await worker.complete(
                lease: claim.lease,
                result: .object(["ok": .bool(true)]),
                eventID: "evt-pol-stale-rev",
                policyCheck: validPolicy
            )
        ) { error in
            guard case .policyDenied(let code, _) = error else {
                return XCTFail("Expected policyDenied on revision mismatch, got \(error)")
            }
            XCTAssertEqual(code, "policy_revision_mismatch")
        }

        // Wrong grant ID on current revision must also be denied
        await assertCoordinatorError(
            try await worker.complete(
                lease: claim.lease,
                result: .object(["ok": .bool(true)]),
                eventID: "evt-pol-bad-grant",
                policyCheck: DarkyBoardPolicyCheck(policyRevision: "rev-2", grantID: "grant-revoked")
            )
        ) { error in
            guard case .policyDenied(let code, _) = error else {
                return XCTFail("Expected policyDenied on invalid grant, got \(error)")
            }
            XCTAssertEqual(code, "policy_grant_invalid")
        }

        // Missing policy revision (empty validator) fails closed on claim too
        let emptyPolicy = DarkyBoardPolicyValidator(snapshot: DarkyBoardPolicySnapshot(), clock: { clock.now })
        let ungrantedWorker = try makeWorker(token: "token-worker-a", transport: server, policy: emptyPolicy, clock: clock)
        await assertCoordinatorError(
            try await ungrantedWorker.claim(role: "implementer", workerID: "worker-a", eventID: "evt-pol-missing")
        ) { error in
            guard case .policyDenied(let code, _) = error else {
                return XCTFail("Expected policyDenied on missing policy, got \(error)")
            }
            XCTAssertEqual(code, "policy_missing")
        }

        // Once valid current revision & grant are provided, the still-valid lease completes cleanly
        let completed = try await worker.complete(
            lease: claim.lease,
            result: .object(["ok": .bool(true)]),
            eventID: "evt-pol-complete-ok",
            policyCheck: DarkyBoardPolicyCheck(policyRevision: "rev-2", grantID: "grant-valid")
        )
        XCTAssertEqual(completed.task.status, "completed")
        XCTAssertEqual(completed.policyRevision, "rev-2")
    }

    // MARK: 4. Strict HTTP Contract, Bearer Auth, Allowed Fields & URL Allowlist

    func testStrictHTTPContractAndURLAndTokenValidation() async throws {
        // Allowed URLs: IPv4 loopback (127.0.0.0/8), Tailscale CGNAT (100.64.0.0/10), HTTPS
        XCTAssertNoThrow(try DarkyBoardConfig.validateBaseURL("http://127.0.0.1:8788"))
        XCTAssertNoThrow(try DarkyBoardConfig.validateBaseURL("http://127.42.1.9:9000/"))
        XCTAssertNoThrow(try DarkyBoardConfig.validateBaseURL("http://100.64.0.1:8788"))
        XCTAssertNoThrow(try DarkyBoardConfig.validateBaseURL("http://100.127.255.254:8788"))
        XCTAssertNoThrow(try DarkyBoardConfig.validateBaseURL("https://board.darkroom.engineering"))

        // Disallowed URLs: 0.0.0.0, plain LAN/public HTTP, IPv6 HTTP, hostname HTTP, bad schemes
        for badURL in [
            "http://0.0.0.0:8788",
            "https://0.0.0.0",
            "http://192.168.1.50:8788",
            "http://10.0.0.12:8788",
            "http://172.16.0.5:8788",
            "http://100.63.255.255:8788",
            "http://100.128.0.1:8788",
            "http://example.com:8788",
            "http://localhost:8788",
            "http://[::1]:8788",
            "ftp://127.0.0.1:8788",
            "http://user:pass@127.0.0.1:8788",
            "http://127.0.0.1:8788?foo=bar",
        ] {
            XCTAssertThrowsError(try DarkyBoardConfig.validateBaseURL(badURL), "Expected rejection for \(badURL)")
        }

        // Token validation: reject control chars, CRLF injection, whitespace, empty, > 200 bytes
        XCTAssertEqual(try DarkyBoardConfig.validateBearerToken("valid-token_123.abc"), "valid-token_123.abc")
        for badToken in [
            "",
            "   ",
            "tok\r\nX-Injected: 1",
            "tok\nen",
            "tok\0en",
            "tok\ten",
            "has space",
            "non-ascii-日本語",
            String(repeating: "a", count: 201),
        ] {
            XCTAssertThrowsError(try DarkyBoardConfig.validateBearerToken(badToken), "Expected rejection for token")
        }

        // Environment parsing: unset -> nil (offline), partial -> fail-closed
        XCTAssertNil(try DarkyBoardConfig.fromEnvironment([:]))
        XCTAssertThrowsError(try DarkyBoardConfig.fromEnvironment(["PROGRAMA_DARKY_BOARD_URL": "http://127.0.0.1:8788"])) {
            XCTAssertEqual($0 as? DarkyBoardConfigError, .missingToken)
        }
        XCTAssertThrowsError(try DarkyBoardConfig.fromEnvironment(["PROGRAMA_DARKY_BOARD_TOKEN": "tok"])) {
            XCTAssertEqual($0 as? DarkyBoardConfigError, .missingURL)
        }

        // Wire headers, Content-Length, and allowed-field enforcement
        let clock = FakeBoardClock()
        let server = SyntheticDarkyBoardServer(clock: clock)
        let config = try DarkyBoardConfig(
            baseURLString: "http://127.0.0.1:8788/",
            bearerToken: "token-worker-a",
            defaultChannel: "engineering"
        )
        let client = DarkyBoardClient(config: config, transport: server)

        // Path traversal task IDs must be rejected before hitting transport
        let beforeBadID = server.requestCount()
        do {
            _ = try await client.getTask(id: "../me")
            XCTFail("Expected invalidTaskID error")
        } catch let error as DarkyBoardClientError {
            XCTAssertEqual(error, .invalidTaskID("../me"))
        }
        XCTAssertEqual(server.requestCount(), beforeBadID)

        // Exercise real wire requests and verify headers + body keys
        let created = try await client.createTask(
            DarkyBoardCreateTaskRequest(
                channel: "engineering",
                title: "Check wire format",
                linearIssue: "INC-2489",
                idempotencyKey: "evt-wire-1"
            )
        )
        let claimed = try await XCTUnwrapAsync(
            try await client.claim(channel: "engineering", leaseSeconds: 300, wait: 0)
        )
        let leaseToken = try XCTUnwrap(claimed.leaseToken)
        _ = try await client.post(taskID: created.id, leaseToken: leaseToken, body: "progress")
        _ = try await client.complete(taskID: created.id, leaseToken: leaseToken, result: .object(["done": .bool(true)]))

        XCTAssertEqual(server.recordedRequests.count, 4)
        for request in server.recordedRequests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-worker-a")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            if request.httpMethod == "POST" {
                let body = try XCTUnwrap(request.httpBody)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), String(body.count))
                XCTAssertNil(request.value(forHTTPHeaderField: "Transfer-Encoding"))
            }
        }
    }

    // MARK: 5. Offline Standalone Preservation & No Split-Brain on Remote Failures

    @MainActor
    func testOfflineStandaloneTasksStayUsableAndConnectedErrorsNeverSplitBrain() async throws {
        // Unconfigured coordinator -> standalone offline mode with zero network calls
        let offlineCoordinator = DarkyBoardCoordinator.fromEnvironment([:])
        let status = await offlineCoordinator.status(checkRemote: true)
        XCTAssertEqual(status.connectionState, .standaloneOffline)
        XCTAssertTrue(status.standaloneAvailable)
        XCTAssertNil(status.remoteReachable)

        // Standalone Programa tasks in AgentSupervisionRegistry work 100% offline
        let registry = AgentSupervisionRegistry(capacity: 8)
        let workspaceID = UUID()
        let surfaceID = UUID()
        let localHelper = try registry.start(
            host: "codex",
            task: "Offline standalone task",
            role: "implementer",
            placement: .runsWithParent,
            workspaceId: workspaceID,
            surfaceId: surfaceID
        )
        let updatedHelper = try registry.update(id: localHelper.id, state: .working)
        let finishedHelper = try registry.finish(id: updatedHelper.id, state: .completed, summary: "Done offline")
        XCTAssertEqual(finishedHelper.state, .completed)

        let localShared = try registry.start(
            host: "codex",
            task: "Offline local shared task",
            placement: .runsWithParent,
            workspaceId: workspaceID,
            dependsOn: []
        )
        let localClaim = try registry.claim(id: localShared.id, workspaceId: workspaceID, surfaceId: surfaceID)
        let localDone = try registry.finish(
            id: localShared.id,
            state: .completed,
            ownerSurfaceId: surfaceID,
            claimToken: localClaim.token
        )
        XCTAssertEqual(localDone.state, .completed)

        // Calling board.* while unconfigured surfaces explicit board_unconfigured error (never mutating AgentSupervisionRegistry)
        let controller = TerminalController.shared
        let countBefore = AgentSupervisionRegistry.shared.records().count
        let offlineBoardResult = controller.v2BoardTaskCreate(
            params: [
                "title": "Should not split-brain",
                "channel": "engineering",
                "role": "implementer",
                "worker_id": "worker-a",
            ],
            coordinator: offlineCoordinator
        )
        guard case .err(let offlineCode, _, let offlineData) = offlineBoardResult else {
            return XCTFail("Expected board_unconfigured error")
        }
        XCTAssertEqual(offlineCode, "board_unconfigured")
        XCTAssertEqual((offlineData as? [String: Any])?["standalone_available"] as? Bool, true)
        XCTAssertEqual(AgentSupervisionRegistry.shared.records().count, countBefore)

        // Connected board that becomes unreachable surfaces explicit `unavailable` error and never split-brains locally
        let clock = FakeBoardClock()
        let failingServer = SyntheticDarkyBoardServer(clock: clock)
        failingServer.setForcedTransportError(URLError(.cannotConnectToHost))
        let policy = DarkyBoardPolicyValidator(
            snapshot: DarkyBoardPolicySnapshot(revision: "rev-1"),
            clock: { clock.now }
        )
        let connectedCoordinator = try makeWorker(
            token: "token-worker-a",
            transport: failingServer,
            policy: policy,
            clock: clock
        )
        let unreachableResult = controller.v2BoardTaskCreate(
            params: [
                "title": "Remote unreachable task",
                "channel": "engineering",
                "role": "implementer",
                "worker_id": "worker-a",
                "policy_revision": "rev-1",
            ],
            coordinator: connectedCoordinator
        )
        guard case .err(let unreachableCode, _, _) = unreachableResult else {
            return XCTFail("Expected unavailable error when remote board is unreachable")
        }
        XCTAssertEqual(unreachableCode, "unavailable")
        XCTAssertEqual(AgentSupervisionRegistry.shared.records().count, countBefore)
    }

    // MARK: 6. Off-Main V2 Socket Handlers End-to-End

    @MainActor
    func testV2SocketBoardHandlersPreserveDistinctIDsAndEnforcePolicyAndLease() throws {
        let clock = FakeBoardClock()
        let server = SyntheticDarkyBoardServer(clock: clock)
        let policy = DarkyBoardPolicyValidator(
            snapshot: DarkyBoardPolicySnapshot(
                revision: "rev-v2",
                allowedGrants: ["grant-v2"]
            ),
            clock: { clock.now }
        )
        let coordinator = try makeWorker(
            token: "token-worker-a",
            transport: server,
            policy: policy,
            clock: clock
        )
        let controller = TerminalController.shared

        // board.status
        let statusResult = controller.v2BoardStatus(params: ["check_remote": true], coordinator: coordinator)
        guard case .ok(let rawStatus) = statusResult, let status = rawStatus as? [String: Any] else {
            return XCTFail("Expected ok board.status")
        }
        XCTAssertEqual(status["mode"] as? String, "connected")
        XCTAssertEqual(status["remote_reachable"] as? Bool, true)
        XCTAssertEqual(status["actor"] as? String, "worker-a")

        // board.task.create
        let createResult = controller.v2BoardTaskCreate(
            params: [
                "title": "V2 socket task",
                "parent_issue": "INC-2489",
                "role": "implementer",
                "worker_id": "worker-a",
                "event_id": "evt-v2-create",
                "policy_revision": "rev-v2",
                "grant_id": "grant-v2",
            ],
            coordinator: coordinator
        )
        guard case .ok(let rawCreate) = createResult,
              let createPayload = rawCreate as? [String: Any],
              let createIdentity = createPayload["identity"] as? [String: Any] else {
            return XCTFail("Expected ok board.task.create, got \(createResult)")
        }
        XCTAssertEqual(createIdentity["parent_issue"] as? String, "INC-2489")
        XCTAssertEqual(createIdentity["board_task_id"] as? String, "1")
        XCTAssertEqual(createIdentity["role"] as? String, "implementer")
        XCTAssertEqual(createIdentity["attempt"] as? Int, 0)
        XCTAssertEqual(createIdentity["event_id"] as? String, "evt-v2-create")

        // board.task.list
        let listResult = controller.v2BoardTaskList(params: ["status": "queued"], coordinator: coordinator)
        guard case .ok(let rawList) = listResult, let listPayload = rawList as? [String: Any] else {
            return XCTFail("Expected ok board.task.list")
        }
        XCTAssertEqual(listPayload["count"] as? Int, 1)

        // board.task.claim
        let claimResult = controller.v2BoardTaskClaim(
            params: [
                "role": "implementer",
                "worker_id": "worker-a",
                "event_id": "evt-v2-claim",
                "lease_seconds": 60,
                "policy_revision": "rev-v2",
                "grant_id": "grant-v2",
            ],
            coordinator: coordinator
        )
        guard case .ok(let rawClaim) = claimResult,
              let claimPayload = rawClaim as? [String: Any],
              let leaseToken = claimPayload["lease_token"] as? String,
              let claimIdentity = claimPayload["identity"] as? [String: Any] else {
            return XCTFail("Expected ok board.task.claim, got \(claimResult)")
        }
        XCTAssertEqual(claimPayload["claimed"] as? Bool, true)
        XCTAssertEqual(claimIdentity["attempt"] as? Int, 1)
        XCTAssertEqual(claimIdentity["parent_issue"] as? String, "INC-2489")

        // board.task.renew
        let renewResult = controller.v2BoardTaskRenew(
            params: [
                "board_task_id": "1",
                "lease_token": leaseToken,
                "attempt": 1,
                "role": "implementer",
                "worker_id": "worker-a",
                "parent_issue": "INC-2489",
                "event_id": "evt-v2-renew",
                "lease_seconds": 120,
                "policy_revision": "rev-v2",
                "grant_id": "grant-v2",
            ],
            coordinator: coordinator
        )
        guard case .ok = renewResult else {
            return XCTFail("Expected ok board.task.renew, got \(renewResult)")
        }

        // board.task.post
        let postResult = controller.v2BoardTaskPost(
            params: [
                "board_task_id": "1",
                "lease_token": leaseToken,
                "attempt": 1,
                "role": "implementer",
                "worker_id": "worker-a",
                "parent_issue": "INC-2489",
                "body": "Working via v2 socket",
                "event_id": "evt-v2-post",
                "policy_revision": "rev-v2",
                "grant_id": "grant-v2",
            ],
            coordinator: coordinator
        )
        guard case .ok = postResult else {
            return XCTFail("Expected ok board.task.post, got \(postResult)")
        }

        // Policy revoked -> board.task.complete must return policy_denied
        policy.revoke()
        let deniedComplete = controller.v2BoardTaskComplete(
            params: [
                "board_task_id": "1",
                "lease_token": leaseToken,
                "attempt": 1,
                "role": "implementer",
                "worker_id": "worker-a",
                "parent_issue": "INC-2489",
                "result": ["ok": true],
                "policy_revision": "rev-v2",
                "grant_id": "grant-v2",
            ],
            coordinator: coordinator
        )
        guard case .err(let deniedCode, _, _) = deniedComplete else {
            return XCTFail("Expected policy_denied from board.task.complete")
        }
        XCTAssertEqual(deniedCode, "policy_denied")

        // Restore policy -> board.task.complete succeeds
        policy.update { $0.revoked = false }
        let okComplete = controller.v2BoardTaskComplete(
            params: [
                "board_task_id": "1",
                "lease_token": leaseToken,
                "attempt": 1,
                "role": "implementer",
                "worker_id": "worker-a",
                "parent_issue": "INC-2489",
                "result": ["ok": true],
                "event_id": "evt-v2-complete",
                "policy_revision": "rev-v2",
                "grant_id": "grant-v2",
            ],
            coordinator: coordinator
        )
        guard case .ok(let rawComplete) = okComplete,
              let completePayload = rawComplete as? [String: Any],
              let completeTask = completePayload["task"] as? [String: Any] else {
            return XCTFail("Expected ok board.task.complete, got \(okComplete)")
        }
        XCTAssertEqual(completeTask["status"] as? String, "completed")
    }

    // MARK: Helpers

    private func XCTUnwrapAsync<T>(_ expression: @autoclosure () async throws -> T?) async throws -> T {
        let value = try await expression()
        return try XCTUnwrap(value)
    }

    private func assertCoordinatorError<T>(
        _ expression: @autoclosure () async throws -> T,
        file: StaticString = #filePath,
        line: UInt = #line,
        validate: (DarkyBoardCoordinatorError) -> Void
    ) async {
        do {
            _ = try await expression()
            XCTFail("Expected DarkyBoardCoordinatorError to be thrown", file: file, line: line)
        } catch let error as DarkyBoardCoordinatorError {
            validate(error)
        } catch {
            XCTFail("Unexpected error type: \(error)", file: file, line: line)
        }
    }
}
