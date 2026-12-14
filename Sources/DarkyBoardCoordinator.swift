import Foundation

// MARK: - Separate Shared Identifiers

/// Carries the five distinct identifiers for shared Darky board work without ever conflating
/// or overloading them into a single ID or digest.
struct SharedBoardIdentity: Codable, Sendable, Equatable {
    /// Parent issue identifier (e.g. Linear key `"INC-2489"`), mapped to Darky's `linear_issue`.
    let parentIssue: String?
    /// Darky board task identifier (e.g. `"42"`), distinct from `parentIssue` and `eventID`.
    let boardTaskID: String
    /// Worker role performing the task (e.g. `"implementer"`, `"reviewer"`).
    let role: String
    /// Monotonically increasing claim attempt number (`0` before first claim, `1+` when claimed).
    let attempt: Int
    /// Event / idempotency identifier (`idempotency_key` on create; unique per lifecycle event).
    let eventID: String

    enum CodingKeys: String, CodingKey {
        case parentIssue = "parent_issue"
        case boardTaskID = "board_task_id"
        case role
        case attempt
        case eventID = "event_id"
    }

    init(
        parentIssue: String?,
        boardTaskID: String,
        role: String,
        attempt: Int,
        eventID: String
    ) {
        self.parentIssue = parentIssue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.boardTaskID = boardTaskID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        self.attempt = attempt
        self.eventID = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func withEventID(_ nextEventID: String) -> SharedBoardIdentity {
        SharedBoardIdentity(
            parentIssue: parentIssue,
            boardTaskID: boardTaskID,
            role: role,
            attempt: attempt,
            eventID: nextEventID
        )
    }

    func payload() -> [String: Any] {
        [
            "parent_issue": parentIssue ?? NSNull(),
            "board_task_id": boardTaskID,
            "role": role,
            "attempt": attempt,
            "event_id": eventID,
        ]
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

// MARK: - Independent Policy Validation (Separate From Lease)

enum DarkyBoardPolicyAction: String, Sendable, Equatable {
    case create
    case claim
    case renew
    case post
    case complete
    case fail
    case cancel
}

/// Caller-supplied policy attributes evaluated independently of lease tokens.
struct DarkyBoardPolicyCheck: Sendable, Equatable {
    let policyRevision: String?
    let grantID: String?

    init(policyRevision: String? = nil, grantID: String? = nil) {
        self.policyRevision = policyRevision?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.grantID = grantID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

struct DarkyBoardPolicyRequest: Sendable, Equatable {
    let action: DarkyBoardPolicyAction
    let channel: String?
    let parentIssue: String?
    let boardTaskID: String?
    let role: String
    let attempt: Int?
    let eventID: String
    let workerID: String
    let policyRevision: String?
    let grantID: String?
}

enum DarkyBoardPolicyDecision: Sendable, Equatable {
    case allow(policyRevision: String, grantID: String?)
    case deny(code: String, reason: String)
}

protocol DarkyBoardPolicyValidating: Sendable {
    func validate(_ request: DarkyBoardPolicyRequest) async -> DarkyBoardPolicyDecision
}

struct DarkyBoardPolicySnapshot: Sendable, Equatable {
    var revision: String?
    var allowedGrants: Set<String>?
    var allowedRoles: Set<String>?
    var allowedChannels: Set<String>?
    var revoked: Bool
    var expiresAt: Date?

    init(
        revision: String? = nil,
        allowedGrants: Set<String>? = nil,
        allowedRoles: Set<String>? = nil,
        allowedChannels: Set<String>? = nil,
        revoked: Bool = false,
        expiresAt: Date? = nil
    ) {
        self.revision = revision?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.allowedGrants = allowedGrants
        self.allowedRoles = allowedRoles
        self.allowedChannels = allowedChannels
        self.revoked = revoked
        self.expiresAt = expiresAt
    }
}

/// Fail-closed policy validator that checks policy revision, grant validity, revocation, expiry,
/// role scope, and channel scope completely independently of Darky lease validity.
final class DarkyBoardPolicyValidator: DarkyBoardPolicyValidating, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: DarkyBoardPolicySnapshot
    private let clock: @Sendable () -> Date

    init(
        snapshot: DarkyBoardPolicySnapshot,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.snapshot = snapshot
        self.clock = clock
    }

    static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> DarkyBoardPolicyValidator {
        let revision = env["PROGRAMA_DARKY_BOARD_POLICY_REVISION"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? env["DARKY_BOARD_POLICY_REVISION"]?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        let grants = parseCSVSet(env["PROGRAMA_DARKY_BOARD_POLICY_GRANT"] ?? env["DARKY_BOARD_POLICY_GRANT"])
        let roles = parseCSVSet(env["PROGRAMA_DARKY_BOARD_POLICY_ROLES"] ?? env["DARKY_BOARD_POLICY_ROLES"])
        let channels = parseCSVSet(env["PROGRAMA_DARKY_BOARD_POLICY_CHANNELS"] ?? env["DARKY_BOARD_POLICY_CHANNELS"])
        let revokedRaw = (env["PROGRAMA_DARKY_BOARD_POLICY_REVOKED"] ?? env["DARKY_BOARD_POLICY_REVOKED"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let revoked = ["1", "true", "yes", "on"].contains(revokedRaw)

        let snapshot = DarkyBoardPolicySnapshot(
            revision: revision,
            allowedGrants: grants,
            allowedRoles: roles,
            allowedChannels: channels,
            revoked: revoked,
            expiresAt: nil
        )
        return DarkyBoardPolicyValidator(snapshot: snapshot, clock: clock)
    }

    func currentSnapshot() -> DarkyBoardPolicySnapshot {
        lock.withLock { snapshot }
    }

    func update(_ mutate: (inout DarkyBoardPolicySnapshot) -> Void) {
        lock.withLock { mutate(&snapshot) }
    }

    func revoke() {
        lock.withLock { snapshot.revoked = true }
    }

    func rotateRevision(_ newRevision: String) {
        lock.withLock {
            snapshot.revision = newRevision.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
    }

    func validate(_ request: DarkyBoardPolicyRequest) async -> DarkyBoardPolicyDecision {
        let state = lock.withLock { snapshot }
        if state.revoked {
            return .deny(code: "policy_revoked", reason: "Board policy has been revoked")
        }
        guard let activeRevision = state.revision, !activeRevision.isEmpty else {
            return .deny(code: "policy_missing", reason: "No active board policy revision is configured")
        }
        if let expiresAt = state.expiresAt, clock() >= expiresAt {
            return .deny(code: "policy_expired", reason: "Board policy grant has expired")
        }
        if let requestedRevision = request.policyRevision, requestedRevision != activeRevision {
            return .deny(
                code: "policy_revision_mismatch",
                reason: "Policy revision '\(requestedRevision)' does not match active revision '\(activeRevision)'"
            )
        }
        if let allowedGrants = state.allowedGrants {
            guard let grantID = request.grantID, allowedGrants.contains(grantID) else {
                return .deny(
                    code: "policy_grant_invalid",
                    reason: "Missing or revoked policy grant for action '\(request.action.rawValue)'"
                )
            }
        }
        if let allowedRoles = state.allowedRoles, !allowedRoles.contains(request.role) {
            return .deny(
                code: "policy_role_denied",
                reason: "Role '\(request.role)' is not authorized by board policy"
            )
        }
        if let allowedChannels = state.allowedChannels,
           let channel = request.channel,
           !allowedChannels.contains(channel) {
            return .deny(
                code: "policy_channel_denied",
                reason: "Channel '\(channel)' is not authorized by board policy"
            )
        }
        return .allow(policyRevision: activeRevision, grantID: request.grantID)
    }

    private static func parseCSVSet(_ raw: String?) -> Set<String>? {
        guard let raw else { return nil }
        let values = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return values.isEmpty ? nil : Set(values)
    }
}

// MARK: - Coordinator State, Results & Errors

enum DarkyBoardConnectionState: Sendable, Equatable {
    case standaloneOffline
    case connected(baseURL: URL, defaultChannel: String?)
    case misconfigured(String)

    var modeName: String {
        switch self {
        case .standaloneOffline: return "standalone_offline"
        case .connected: return "connected"
        case .misconfigured: return "misconfigured"
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

struct DarkyBoardLease: Sendable, Equatable {
    let identity: SharedBoardIdentity
    let workerID: String
    let leaseToken: String
    let leaseExpiresAt: Date?
    let channel: String?
    let policyRevision: String
    let grantID: String?

    func withUpdatedLease(
        leaseToken: String? = nil,
        leaseExpiresAt: Date?,
        eventID: String,
        policyRevision: String,
        grantID: String?
    ) -> DarkyBoardLease {
        DarkyBoardLease(
            identity: identity.withEventID(eventID),
            workerID: workerID,
            leaseToken: leaseToken ?? self.leaseToken,
            leaseExpiresAt: leaseExpiresAt,
            channel: channel,
            policyRevision: policyRevision,
            grantID: grantID
        )
    }
}

struct DarkyBoardCreateResult: Sendable, Equatable {
    let identity: SharedBoardIdentity
    let task: DarkyBoardTask
    let policyRevision: String
}

struct DarkyBoardClaimResult: Sendable, Equatable {
    let lease: DarkyBoardLease
    let task: DarkyBoardTask
}

struct DarkyBoardPostResult: Sendable, Equatable {
    let identity: SharedBoardIdentity
    let post: DarkyBoardPost
    let policyRevision: String
}

struct DarkyBoardTaskActionResult: Sendable, Equatable {
    let identity: SharedBoardIdentity
    let task: DarkyBoardTask
    let policyRevision: String
}

struct DarkyBoardStatus: Sendable, Equatable {
    let connectionState: DarkyBoardConnectionState
    let standaloneAvailable: Bool
    let activeLeaseCount: Int
    let policyRevision: String?
    let policyRevoked: Bool
    let remoteReachable: Bool?
    let actorName: String?
    let remoteError: String?

    func payload() -> [String: Any] {
        var dict: [String: Any] = [
            "mode": connectionState.modeName,
            "connected": connectionState.isConnected,
            "standalone_available": standaloneAvailable,
            "active_leases": activeLeaseCount,
            "policy_revision": policyRevision ?? NSNull(),
            "policy_revoked": policyRevoked,
        ]
        switch connectionState {
        case .standaloneOffline:
            dict["base_url"] = NSNull()
            dict["default_channel"] = NSNull()
        case .connected(let baseURL, let defaultChannel):
            dict["base_url"] = baseURL.absoluteString
            dict["default_channel"] = defaultChannel ?? NSNull()
        case .misconfigured(let reason):
            dict["base_url"] = NSNull()
            dict["default_channel"] = NSNull()
            dict["config_error"] = reason
        }
        if let remoteReachable {
            dict["remote_reachable"] = remoteReachable
        }
        if let actorName {
            dict["actor"] = actorName
        }
        if let remoteError {
            dict["remote_error"] = remoteError
        }
        return dict
    }
}

enum DarkyBoardCoordinatorError: Error, Equatable, Sendable {
    case notConfigured
    case misconfigured(String)
    case invalidInput(String)
    case policyDenied(code: String, reason: String)
    case staleLease(boardTaskID: String, attempt: Int, message: String)
    case attemptMismatch(boardTaskID: String, expected: Int, actual: Int)
    case claimConflict(boardTaskID: String?, message: String)
    case notFound(boardTaskID: String, message: String)
    case unauthorized(message: String)
    case rateLimited(retryAfter: Int?, message: String)
    case unreachable(message: String)
    case boardError(code: String, message: String)
}

// MARK: - Coordinator

/// Bridges shared agent work in Programa to Darky's `/board/v1/*` API while keeping standalone
/// `AgentSupervisionRegistry` tasks 100% offline-first.
///
/// Safety invariants:
/// 1. Every shared board mutation validates policy independently of lease tokens (fail-closed).
/// 2. Distinct IDs (`parentIssue`, `boardTaskID`, `role`, `attempt`, `eventID`) are preserved.
/// 3. Connected-board failures (policy denials, claim conflicts, stale leases, unreachable errors)
///    surface explicitly and NEVER silently split-brain into local standalone state.
final class DarkyBoardCoordinator: @unchecked Sendable {
    static let shared = DarkyBoardCoordinator.fromEnvironment()

    private struct TrackedLease: Sendable, Equatable {
        let workerID: String
        let leaseToken: String
        let attempt: Int
        let expiresAt: Date?
        let identity: SharedBoardIdentity
    }

    let connectionState: DarkyBoardConnectionState
    private let client: DarkyBoardClient?
    private let policyValidator: DarkyBoardPolicyValidating
    private let policySnapshotProvider: (@Sendable () -> DarkyBoardPolicySnapshot?)?
    private let clock: @Sendable () -> Date
    private let leaseLock = NSLock()
    private var trackedLeases: [String: TrackedLease] = [:]

    /// Creates an offline standalone coordinator that performs zero network calls.
    init(
        policyValidator: DarkyBoardPolicyValidating = DarkyBoardPolicyValidator(snapshot: DarkyBoardPolicySnapshot()),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.connectionState = .standaloneOffline
        self.client = nil
        self.policyValidator = policyValidator
        self.policySnapshotProvider = (policyValidator as? DarkyBoardPolicyValidator).map { validator in
            { @Sendable in validator.currentSnapshot() }
        }
        self.clock = clock
    }

    /// Creates a connected coordinator backed by a validated `DarkyBoardClient`.
    init(
        client: DarkyBoardClient,
        policyValidator: DarkyBoardPolicyValidating,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.connectionState = .connected(
            baseURL: client.config.baseURL,
            defaultChannel: client.config.defaultChannel
        )
        self.client = client
        self.policyValidator = policyValidator
        self.policySnapshotProvider = (policyValidator as? DarkyBoardPolicyValidator).map { validator in
            { @Sendable in validator.currentSnapshot() }
        }
        self.clock = clock
    }

    private init(
        misconfiguredReason: String,
        policyValidator: DarkyBoardPolicyValidating,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.connectionState = .misconfigured(misconfiguredReason)
        self.client = nil
        self.policyValidator = policyValidator
        self.policySnapshotProvider = (policyValidator as? DarkyBoardPolicyValidator).map { validator in
            { @Sendable in validator.currentSnapshot() }
        }
        self.clock = clock
    }

    static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment,
        transport: DarkyBoardTransport? = nil,
        policyValidator: DarkyBoardPolicyValidating? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> DarkyBoardCoordinator {
        let validator = policyValidator ?? DarkyBoardPolicyValidator.fromEnvironment(env, clock: clock)
        do {
            guard let config = try DarkyBoardConfig.fromEnvironment(env) else {
                return DarkyBoardCoordinator(policyValidator: validator, clock: clock)
            }
            let client = DarkyBoardClient(config: config, transport: transport)
            return DarkyBoardCoordinator(client: client, policyValidator: validator, clock: clock)
        } catch {
            return DarkyBoardCoordinator(
                misconfiguredReason: error.localizedDescription,
                policyValidator: validator,
                clock: clock
            )
        }
    }

    // MARK: Status & Introspection

    func activeLeaseCount() -> Int {
        leaseLock.withLock { trackedLeases.count }
    }

    func activeLease(forBoardTaskID boardTaskID: String) -> (workerID: String, leaseToken: String, attempt: Int, expiresAt: Date?)? {
        leaseLock.withLock {
            guard let entry = trackedLeases[boardTaskID] else { return nil }
            return (entry.workerID, entry.leaseToken, entry.attempt, entry.expiresAt)
        }
    }

    func status(checkRemote: Bool = false) async -> DarkyBoardStatus {
        let snapshot = policySnapshotProvider?()
        let count = activeLeaseCount()
        guard checkRemote, let client else {
            return DarkyBoardStatus(
                connectionState: connectionState,
                standaloneAvailable: true,
                activeLeaseCount: count,
                policyRevision: snapshot?.revision,
                policyRevoked: snapshot?.revoked ?? false,
                remoteReachable: nil,
                actorName: nil,
                remoteError: nil
            )
        }

        do {
            let actor = try await client.me()
            return DarkyBoardStatus(
                connectionState: connectionState,
                standaloneAvailable: true,
                activeLeaseCount: count,
                policyRevision: snapshot?.revision,
                policyRevoked: snapshot?.revoked ?? false,
                remoteReachable: true,
                actorName: actor.name,
                remoteError: nil
            )
        } catch {
            return DarkyBoardStatus(
                connectionState: connectionState,
                standaloneAvailable: true,
                activeLeaseCount: count,
                policyRevision: snapshot?.revision,
                policyRevoked: snapshot?.revoked ?? false,
                remoteReachable: false,
                actorName: nil,
                remoteError: String(describing: error)
            )
        }
    }

    // MARK: Shared Board Operations

    func createTask(
        title: String,
        channel: String? = nil,
        body: String? = nil,
        labels: [String]? = nil,
        parentIssue: String? = nil,
        role: String,
        workerID: String,
        eventID: String = UUID().uuidString,
        deps: [Int64]? = nil,
        delaySeconds: Int? = nil,
        maxAttempts: Int? = nil,
        resultSchema: String? = nil,
        excludeDepVendors: Bool? = nil,
        requireAssignment: Bool? = nil,
        policyCheck: DarkyBoardPolicyCheck = DarkyBoardPolicyCheck()
    ) async throws -> DarkyBoardCreateResult {
        let client = try requireConnectedClient()
        let trimmedTitle = try requireNonEmpty(title, field: "title")
        let resolvedChannel = try resolveChannel(channel, client: client)
        let trimmedRole = try requireNonEmpty(role, field: "role")
        let trimmedWorker = try requireNonEmpty(workerID, field: "worker_id")
        let trimmedEventID = try requireNonEmpty(eventID, field: "event_id")
        let normalizedParentIssue = parentIssue?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        let decision = try await enforcePolicy(
            DarkyBoardPolicyRequest(
                action: .create,
                channel: resolvedChannel,
                parentIssue: normalizedParentIssue,
                boardTaskID: nil,
                role: trimmedRole,
                attempt: 0,
                eventID: trimmedEventID,
                workerID: trimmedWorker,
                policyRevision: policyCheck.policyRevision,
                grantID: policyCheck.grantID
            )
        )

        let request = DarkyBoardCreateTaskRequest(
            channel: resolvedChannel,
            title: trimmedTitle,
            body: body,
            labels: labels,
            linearIssue: normalizedParentIssue,
            deps: deps,
            delaySeconds: delaySeconds,
            maxAttempts: maxAttempts,
            resultSchema: resultSchema,
            excludeDepVendors: excludeDepVendors,
            idempotencyKey: trimmedEventID,
            requireAssignment: requireAssignment
        )

        let task: DarkyBoardTask
        do {
            task = try await client.createTask(request)
        } catch let error as DarkyBoardClientError {
            throw mapClientError(error, boardTaskID: nil, attempt: 0, isLeaseAction: false)
        }

        let identity = SharedBoardIdentity(
            parentIssue: task.linearIssue ?? normalizedParentIssue,
            boardTaskID: task.id,
            role: trimmedRole,
            attempt: task.attempt,
            eventID: task.idempotencyKey ?? trimmedEventID
        )
        return DarkyBoardCreateResult(identity: identity, task: task, policyRevision: decision.policyRevision)
    }

    func listTasks(
        channel: String? = nil,
        status: String? = nil,
        labels: [String] = [],
        limit: Int = 50
    ) async throws -> [DarkyBoardTask] {
        let client = try requireConnectedClient()
        let effectiveChannel = channel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? client.config.defaultChannel
        do {
            return try await client.listTasks(
                channel: effectiveChannel,
                status: status,
                labels: labels,
                limit: limit
            )
        } catch let error as DarkyBoardClientError {
            throw mapClientError(error, boardTaskID: nil, attempt: 0, isLeaseAction: false)
        }
    }

    func getTask(
        boardTaskID: String,
        postsAfter: Int = 0,
        postsLimit: Int = 50
    ) async throws -> DarkyBoardTask {
        let client = try requireConnectedClient()
        let validID = try validateBoardTaskID(boardTaskID)
        do {
            return try await client.getTask(id: validID, postsAfter: postsAfter, postsLimit: postsLimit)
        } catch let error as DarkyBoardClientError {
            throw mapClientError(error, boardTaskID: validID, attempt: 0, isLeaseAction: false)
        }
    }

    func claim(
        channel: String? = nil,
        labels: [String]? = nil,
        leaseSeconds: Int = 600,
        wait: Int = 0,
        role: String,
        workerID: String,
        eventID: String = UUID().uuidString,
        policyCheck: DarkyBoardPolicyCheck = DarkyBoardPolicyCheck()
    ) async throws -> DarkyBoardClaimResult? {
        let client = try requireConnectedClient()
        let resolvedChannel = try resolveChannel(channel, client: client)
        let trimmedRole = try requireNonEmpty(role, field: "role")
        let trimmedWorker = try requireNonEmpty(workerID, field: "worker_id")
        let trimmedEventID = try requireNonEmpty(eventID, field: "event_id")
        guard leaseSeconds >= 1 else {
            throw DarkyBoardCoordinatorError.invalidInput("lease_seconds must be at least 1")
        }

        let decision = try await enforcePolicy(
            DarkyBoardPolicyRequest(
                action: .claim,
                channel: resolvedChannel,
                parentIssue: nil,
                boardTaskID: nil,
                role: trimmedRole,
                attempt: nil,
                eventID: trimmedEventID,
                workerID: trimmedWorker,
                policyRevision: policyCheck.policyRevision,
                grantID: policyCheck.grantID
            )
        )

        let claimedTask: DarkyBoardTask?
        do {
            claimedTask = try await client.claim(
                channel: resolvedChannel,
                labels: labels,
                leaseSeconds: leaseSeconds,
                wait: wait
            )
        } catch let error as DarkyBoardClientError {
            throw mapClientError(error, boardTaskID: nil, attempt: 0, isLeaseAction: false)
        }

        guard let task = claimedTask else {
            return nil
        }

        guard let leaseToken = task.leaseToken, !leaseToken.isEmpty else {
            throw DarkyBoardCoordinatorError.boardError(
                code: "invalid_response",
                message: "Claim response did not include a lease_token"
            )
        }

        let attempt = max(1, task.attempt)
        let identity = SharedBoardIdentity(
            parentIssue: task.linearIssue,
            boardTaskID: task.id,
            role: trimmedRole,
            attempt: attempt,
            eventID: trimmedEventID
        )
        let expiresAt = Self.parseISO8601Date(task.leaseExpiresAt)
            ?? clock().addingTimeInterval(TimeInterval(leaseSeconds))

        let lease = DarkyBoardLease(
            identity: identity,
            workerID: trimmedWorker,
            leaseToken: leaseToken,
            leaseExpiresAt: expiresAt,
            channel: task.channel ?? resolvedChannel,
            policyRevision: decision.policyRevision,
            grantID: decision.grantID
        )

        leaseLock.withLock {
            trackedLeases[task.id] = TrackedLease(
                workerID: trimmedWorker,
                leaseToken: leaseToken,
                attempt: attempt,
                expiresAt: expiresAt,
                identity: identity
            )
        }

        return DarkyBoardClaimResult(lease: lease, task: task)
    }

    func renew(
        lease: DarkyBoardLease,
        leaseSeconds: Int = 600,
        eventID: String = UUID().uuidString,
        policyCheck: DarkyBoardPolicyCheck? = nil
    ) async throws -> DarkyBoardClaimResult {
        let client = try requireConnectedClient()
        let identity = try validateLeaseIdentity(lease.identity, eventID: eventID)
        guard !lease.leaseToken.isEmpty else {
            throw DarkyBoardCoordinatorError.invalidInput("lease_token cannot be empty")
        }
        guard leaseSeconds >= 1 else {
            throw DarkyBoardCoordinatorError.invalidInput("lease_seconds must be at least 1")
        }

        let effectivePolicy = policyCheck ?? DarkyBoardPolicyCheck(
            policyRevision: lease.policyRevision,
            grantID: lease.grantID
        )
        let decision = try await enforcePolicy(
            DarkyBoardPolicyRequest(
                action: .renew,
                channel: lease.channel,
                parentIssue: identity.parentIssue,
                boardTaskID: identity.boardTaskID,
                role: identity.role,
                attempt: identity.attempt,
                eventID: identity.eventID,
                workerID: lease.workerID,
                policyRevision: effectivePolicy.policyRevision,
                grantID: effectivePolicy.grantID
            )
        )

        try verifyLocalLeaseNotSuperseded(
            boardTaskID: identity.boardTaskID,
            workerID: lease.workerID,
            leaseToken: lease.leaseToken,
            attempt: identity.attempt
        )

        let task: DarkyBoardTask
        do {
            task = try await client.renew(
                taskID: identity.boardTaskID,
                leaseToken: lease.leaseToken,
                leaseSeconds: leaseSeconds
            )
        } catch let error as DarkyBoardClientError {
            throw mapClientError(error, boardTaskID: identity.boardTaskID, attempt: identity.attempt, isLeaseAction: true)
        }

        if task.attempt > 0 && task.attempt != identity.attempt {
            throw DarkyBoardCoordinatorError.attemptMismatch(
                boardTaskID: identity.boardTaskID,
                expected: task.attempt,
                actual: identity.attempt
            )
        }

        let updatedExpiresAt = Self.parseISO8601Date(task.leaseExpiresAt)
            ?? clock().addingTimeInterval(TimeInterval(leaseSeconds))
        let updatedLease = lease.withUpdatedLease(
            leaseToken: task.leaseToken ?? lease.leaseToken,
            leaseExpiresAt: updatedExpiresAt,
            eventID: identity.eventID,
            policyRevision: decision.policyRevision,
            grantID: decision.grantID
        )

        leaseLock.withLock {
            trackedLeases[identity.boardTaskID] = TrackedLease(
                workerID: updatedLease.workerID,
                leaseToken: updatedLease.leaseToken,
                attempt: identity.attempt,
                expiresAt: updatedExpiresAt,
                identity: updatedLease.identity
            )
        }

        return DarkyBoardClaimResult(lease: updatedLease, task: task)
    }

    func post(
        lease: DarkyBoardLease,
        body: String,
        payload: DarkyBoardJSONValue? = nil,
        payloadSchema: String? = nil,
        isInternal: Bool = false,
        eventID: String = UUID().uuidString,
        policyCheck: DarkyBoardPolicyCheck? = nil
    ) async throws -> DarkyBoardPostResult {
        let client = try requireConnectedClient()
        let identity = try validateLeaseIdentity(lease.identity, eventID: eventID)
        guard !lease.leaseToken.isEmpty else {
            throw DarkyBoardCoordinatorError.invalidInput("lease_token cannot be empty")
        }

        let effectivePolicy = policyCheck ?? DarkyBoardPolicyCheck(
            policyRevision: lease.policyRevision,
            grantID: lease.grantID
        )
        let decision = try await enforcePolicy(
            DarkyBoardPolicyRequest(
                action: .post,
                channel: lease.channel,
                parentIssue: identity.parentIssue,
                boardTaskID: identity.boardTaskID,
                role: identity.role,
                attempt: identity.attempt,
                eventID: identity.eventID,
                workerID: lease.workerID,
                policyRevision: effectivePolicy.policyRevision,
                grantID: effectivePolicy.grantID
            )
        )

        try verifyLocalLeaseNotSuperseded(
            boardTaskID: identity.boardTaskID,
            workerID: lease.workerID,
            leaseToken: lease.leaseToken,
            attempt: identity.attempt
        )

        let post: DarkyBoardPost
        do {
            post = try await client.post(
                taskID: identity.boardTaskID,
                leaseToken: lease.leaseToken,
                body: body,
                payload: payload,
                payloadSchema: payloadSchema,
                isInternal: isInternal
            )
        } catch let error as DarkyBoardClientError {
            throw mapClientError(error, boardTaskID: identity.boardTaskID, attempt: identity.attempt, isLeaseAction: true)
        }

        return DarkyBoardPostResult(
            identity: identity,
            post: post,
            policyRevision: decision.policyRevision
        )
    }

    func complete(
        lease: DarkyBoardLease,
        result: DarkyBoardJSONValue? = nil,
        schema: String? = nil,
        receipt: DarkyBoardJSONValue? = nil,
        eventID: String = UUID().uuidString,
        policyCheck: DarkyBoardPolicyCheck? = nil
    ) async throws -> DarkyBoardTaskActionResult {
        let client = try requireConnectedClient()
        let identity = try validateLeaseIdentity(lease.identity, eventID: eventID)
        guard !lease.leaseToken.isEmpty else {
            throw DarkyBoardCoordinatorError.invalidInput("lease_token cannot be empty")
        }

        let effectivePolicy = policyCheck ?? DarkyBoardPolicyCheck(
            policyRevision: lease.policyRevision,
            grantID: lease.grantID
        )
        let decision = try await enforcePolicy(
            DarkyBoardPolicyRequest(
                action: .complete,
                channel: lease.channel,
                parentIssue: identity.parentIssue,
                boardTaskID: identity.boardTaskID,
                role: identity.role,
                attempt: identity.attempt,
                eventID: identity.eventID,
                workerID: lease.workerID,
                policyRevision: effectivePolicy.policyRevision,
                grantID: effectivePolicy.grantID
            )
        )

        try verifyLocalLeaseNotSuperseded(
            boardTaskID: identity.boardTaskID,
            workerID: lease.workerID,
            leaseToken: lease.leaseToken,
            attempt: identity.attempt
        )

        let task: DarkyBoardTask
        do {
            task = try await client.complete(
                taskID: identity.boardTaskID,
                leaseToken: lease.leaseToken,
                result: result,
                schema: schema,
                receipt: receipt
            )
        } catch let error as DarkyBoardClientError {
            throw mapClientError(error, boardTaskID: identity.boardTaskID, attempt: identity.attempt, isLeaseAction: true)
        }

        clearTrackedLeaseIfMatching(boardTaskID: identity.boardTaskID, leaseToken: lease.leaseToken)
        return DarkyBoardTaskActionResult(
            identity: identity,
            task: task,
            policyRevision: decision.policyRevision
        )
    }

    func fail(
        lease: DarkyBoardLease,
        error: String,
        final: Bool = false,
        eventID: String = UUID().uuidString,
        policyCheck: DarkyBoardPolicyCheck? = nil
    ) async throws -> DarkyBoardTaskActionResult {
        let client = try requireConnectedClient()
        let identity = try validateLeaseIdentity(lease.identity, eventID: eventID)
        guard !lease.leaseToken.isEmpty else {
            throw DarkyBoardCoordinatorError.invalidInput("lease_token cannot be empty")
        }

        let effectivePolicy = policyCheck ?? DarkyBoardPolicyCheck(
            policyRevision: lease.policyRevision,
            grantID: lease.grantID
        )
        let decision = try await enforcePolicy(
            DarkyBoardPolicyRequest(
                action: .fail,
                channel: lease.channel,
                parentIssue: identity.parentIssue,
                boardTaskID: identity.boardTaskID,
                role: identity.role,
                attempt: identity.attempt,
                eventID: identity.eventID,
                workerID: lease.workerID,
                policyRevision: effectivePolicy.policyRevision,
                grantID: effectivePolicy.grantID
            )
        )

        try verifyLocalLeaseNotSuperseded(
            boardTaskID: identity.boardTaskID,
            workerID: lease.workerID,
            leaseToken: lease.leaseToken,
            attempt: identity.attempt
        )

        let task: DarkyBoardTask
        do {
            task = try await client.fail(
                taskID: identity.boardTaskID,
                leaseToken: lease.leaseToken,
                error: error,
                final: final
            )
        } catch let clientError as DarkyBoardClientError {
            throw mapClientError(clientError, boardTaskID: identity.boardTaskID, attempt: identity.attempt, isLeaseAction: true)
        }

        clearTrackedLeaseIfMatching(boardTaskID: identity.boardTaskID, leaseToken: lease.leaseToken)
        return DarkyBoardTaskActionResult(
            identity: identity,
            task: task,
            policyRevision: decision.policyRevision
        )
    }

    // MARK: Internal Guards & Error Mapping

    private func requireConnectedClient() throws -> DarkyBoardClient {
        switch connectionState {
        case .standaloneOffline:
            throw DarkyBoardCoordinatorError.notConfigured
        case .misconfigured(let reason):
            throw DarkyBoardCoordinatorError.misconfigured(reason)
        case .connected:
            guard let client else {
                throw DarkyBoardCoordinatorError.notConfigured
            }
            return client
        }
    }

    private func resolveChannel(_ channel: String?, client: DarkyBoardClient) throws -> String {
        if let explicit = channel?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if let fallback = client.config.defaultChannel, !fallback.isEmpty {
            return fallback
        }
        throw DarkyBoardCoordinatorError.invalidInput("channel is required when PROGRAMA_DARKY_BOARD_CHANNEL is unset")
    }

    private func requireNonEmpty(_ value: String, field: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DarkyBoardCoordinatorError.invalidInput("\(field) cannot be empty")
        }
        return trimmed
    }

    private func validateBoardTaskID(_ raw: String) throws -> String {
        do {
            return try DarkyBoardClient.validateTaskID(raw)
        } catch {
            throw DarkyBoardCoordinatorError.invalidInput("board_task_id must be a 1-18 digit task identifier")
        }
    }

    private func validateLeaseIdentity(
        _ identity: SharedBoardIdentity,
        eventID: String
    ) throws -> SharedBoardIdentity {
        let validTaskID = try validateBoardTaskID(identity.boardTaskID)
        let validRole = try requireNonEmpty(identity.role, field: "role")
        let validEventID = try requireNonEmpty(eventID, field: "event_id")
        guard identity.attempt >= 1 else {
            throw DarkyBoardCoordinatorError.invalidInput("attempt must be >= 1 for a claimed task")
        }
        return SharedBoardIdentity(
            parentIssue: identity.parentIssue,
            boardTaskID: validTaskID,
            role: validRole,
            attempt: identity.attempt,
            eventID: validEventID
        )
    }

    private func enforcePolicy(
        _ request: DarkyBoardPolicyRequest
    ) async throws -> (policyRevision: String, grantID: String?) {
        let decision = await policyValidator.validate(request)
        switch decision {
        case .allow(let policyRevision, let grantID):
            return (policyRevision, grantID)
        case .deny(let code, let reason):
            throw DarkyBoardCoordinatorError.policyDenied(code: code, reason: reason)
        }
    }

    private func verifyLocalLeaseNotSuperseded(
        boardTaskID: String,
        workerID: String,
        leaseToken: String,
        attempt: Int
    ) throws {
        let tracked = leaseLock.withLock { trackedLeases[boardTaskID] }
        guard let tracked else { return }

        if tracked.attempt != attempt {
            throw DarkyBoardCoordinatorError.attemptMismatch(
                boardTaskID: boardTaskID,
                expected: tracked.attempt,
                actual: attempt
            )
        }
        if tracked.leaseToken != leaseToken || tracked.workerID != workerID {
            throw DarkyBoardCoordinatorError.staleLease(
                boardTaskID: boardTaskID,
                attempt: attempt,
                message: "Lease is no longer held by \(workerID); active holder is \(tracked.workerID)"
            )
        }
        if let expiresAt = tracked.expiresAt, clock() >= expiresAt {
            throw DarkyBoardCoordinatorError.staleLease(
                boardTaskID: boardTaskID,
                attempt: attempt,
                message: "Lease for task \(boardTaskID) attempt \(attempt) expired"
            )
        }
    }

    private func clearTrackedLeaseIfMatching(boardTaskID: String, leaseToken: String) {
        leaseLock.withLock {
            if trackedLeases[boardTaskID]?.leaseToken == leaseToken {
                trackedLeases.removeValue(forKey: boardTaskID)
            }
        }
    }

    private func mapClientError(
        _ error: DarkyBoardClientError,
        boardTaskID: String?,
        attempt: Int,
        isLeaseAction: Bool
    ) -> DarkyBoardCoordinatorError {
        switch error {
        case .invalidTaskID(let id):
            return .invalidInput("Invalid board_task_id: \(id)")
        case .invalidRequest(let message):
            return .invalidInput(message)
        case .bodyTooLarge(let size, let max):
            return .invalidInput("Request body (\(size) bytes) exceeds Darky board limit (\(max) bytes)")
        case .unauthorized(let message):
            return .unauthorized(message: message)
        case .forbidden(let code, let message):
            return .policyDenied(code: code, reason: message)
        case .notFound(let message):
            return .notFound(boardTaskID: boardTaskID ?? "", message: message)
        case .conflict(_, let message):
            if isLeaseAction {
                return .staleLease(
                    boardTaskID: boardTaskID ?? "",
                    attempt: attempt,
                    message: message
                )
            }
            return .claimConflict(boardTaskID: boardTaskID, message: message)
        case .rateLimited(let retryAfter, let message):
            return .rateLimited(retryAfter: retryAfter, message: message)
        case .serverUnavailable(_, _, let message):
            return .unreachable(message: message)
        case .transportFailure(let message):
            return .unreachable(message: message)
        case .httpError(_, let code, let message, _):
            return .boardError(code: code, message: message)
        case .invalidResponse(let message):
            return .boardError(code: "invalid_response", message: message)
        }
    }

    private static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }
}
