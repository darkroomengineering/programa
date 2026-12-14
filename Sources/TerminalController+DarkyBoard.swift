import Foundation

private enum DarkyBoardInputError: Error {
    case message(String)
}

private final class BoardAsyncResultBox<T: Sendable>: @unchecked Sendable {
    var result: Result<T, Error>?
}

extension TerminalController {
    /// Off-main handler: returns current Darky board bridge status and optional remote reachability.
    nonisolated func v2BoardStatus(
        params: [String: Any],
        coordinator: DarkyBoardCoordinator = .shared
    ) -> V2CallResult {
        do {
            let checkRemote = try boardBool(params, key: "check_remote", default: false)
            let result = runBoardAsyncOffMain {
                await coordinator.status(checkRemote: checkRemote)
            }
            switch result {
            case .success(let status):
                return .ok(status.payload())
            case .failure(let error):
                return boardCoordinatorError(error)
            }
        } catch DarkyBoardInputError.message(let message) {
            return .err(code: "invalid_params", message: message, data: nil)
        } catch {
            return .err(code: "invalid_params", message: "Invalid board status request", data: nil)
        }
    }

    /// Off-main handler: creates a shared task on Darky's board with separate identity fields.
    nonisolated func v2BoardTaskCreate(
        params: [String: Any],
        coordinator: DarkyBoardCoordinator = .shared
    ) -> V2CallResult {
        do {
            let title = try boardText(params, key: "title", required: true, maximumLength: 2_048)!
            let channel = try boardText(params, key: "channel", required: false, maximumLength: 256)
            let body = try boardText(params, key: "body", required: false, maximumLength: 131_072)
            let labels = try boardStringArray(params, key: "labels")
            let parentIssue = try boardText(params, key: "parent_issue", required: false, maximumLength: 256)
            let role = try boardText(params, key: "role", required: false, maximumLength: 256) ?? "agent"
            let workerID = try boardText(params, key: "worker_id", required: false, maximumLength: 256) ?? "programa"
            let eventID = try boardText(params, key: "event_id", required: false, maximumLength: 256) ?? UUID().uuidString
            let deps = try boardInt64Array(params, key: "deps")
            let delaySeconds = try boardOptionalInt(params, key: "delay_seconds", min: 0)
            let maxAttempts = try boardOptionalInt(params, key: "max_attempts", min: 1)
            let resultSchema = try boardText(params, key: "result_schema", required: false, maximumLength: 256)
            let excludeDepVendors = try boardOptionalBool(params, key: "exclude_dep_vendors")
            let requireAssignment = try boardOptionalBool(params, key: "require_assignment")
            let policyCheck = try boardPolicyCheck(params)

            let outcome = runBoardAsyncOffMain {
                try await coordinator.createTask(
                    title: title,
                    channel: channel,
                    body: body,
                    labels: labels,
                    parentIssue: parentIssue,
                    role: role,
                    workerID: workerID,
                    eventID: eventID,
                    deps: deps,
                    delaySeconds: delaySeconds,
                    maxAttempts: maxAttempts,
                    resultSchema: resultSchema,
                    excludeDepVendors: excludeDepVendors,
                    requireAssignment: requireAssignment,
                    policyCheck: policyCheck
                )
            }
            switch outcome {
            case .success(let created):
                return .ok([
                    "task": created.task.payload(),
                    "identity": created.identity.payload(),
                    "policy_revision": created.policyRevision,
                ])
            case .failure(let error):
                return boardCoordinatorError(error)
            }
        } catch DarkyBoardInputError.message(let message) {
            return .err(code: "invalid_params", message: message, data: nil)
        } catch {
            return .err(code: "invalid_params", message: "Invalid board task creation request", data: nil)
        }
    }

    /// Off-main handler: lists shared tasks on Darky's board.
    nonisolated func v2BoardTaskList(
        params: [String: Any],
        coordinator: DarkyBoardCoordinator = .shared
    ) -> V2CallResult {
        do {
            let channel = try boardText(params, key: "channel", required: false, maximumLength: 256)
            let status = try boardText(params, key: "status", required: false, maximumLength: 64)
            let labels = try boardStringArray(params, key: "labels") ?? []
            let limit = try boardOptionalInt(params, key: "limit", min: 1) ?? 50

            let outcome = runBoardAsyncOffMain {
                try await coordinator.listTasks(
                    channel: channel,
                    status: status,
                    labels: labels,
                    limit: limit
                )
            }
            switch outcome {
            case .success(let tasks):
                return .ok([
                    "tasks": tasks.map { $0.payload() },
                    "count": tasks.count,
                ])
            case .failure(let error):
                return boardCoordinatorError(error)
            }
        } catch DarkyBoardInputError.message(let message) {
            return .err(code: "invalid_params", message: message, data: nil)
        } catch {
            return .err(code: "invalid_params", message: "Invalid board task list request", data: nil)
        }
    }

    /// Off-main handler: claims the next available shared task after independent policy validation.
    nonisolated func v2BoardTaskClaim(
        params: [String: Any],
        coordinator: DarkyBoardCoordinator = .shared
    ) -> V2CallResult {
        do {
            let channel = try boardText(params, key: "channel", required: false, maximumLength: 256)
            let labels = try boardStringArray(params, key: "labels")
            let leaseSeconds = try boardOptionalInt(params, key: "lease_seconds", min: 1) ?? 600
            let wait = try boardOptionalInt(params, key: "wait", min: 0) ?? 0
            let role = try boardText(params, key: "role", required: true, maximumLength: 256)!
            let workerID = try boardText(params, key: "worker_id", required: true, maximumLength: 256)!
            let eventID = try boardText(params, key: "event_id", required: false, maximumLength: 256) ?? UUID().uuidString
            let policyCheck = try boardPolicyCheck(params)

            let outcome = runBoardAsyncOffMain {
                try await coordinator.claim(
                    channel: channel,
                    labels: labels,
                    leaseSeconds: leaseSeconds,
                    wait: wait,
                    role: role,
                    workerID: workerID,
                    eventID: eventID,
                    policyCheck: policyCheck
                )
            }
            switch outcome {
            case .success(let claim):
                guard let claim else {
                    return .ok([
                        "claimed": false,
                        "task": NSNull(),
                        "lease_token": NSNull(),
                        "lease_expires_at": NSNull(),
                        "identity": NSNull(),
                    ])
                }
                return .ok([
                    "claimed": true,
                    "task": claim.task.payload(),
                    "lease_token": claim.lease.leaseToken,
                    "lease_expires_at": boardISO8601OrNull(claim.lease.leaseExpiresAt),
                    "identity": claim.lease.identity.payload(),
                    "policy_revision": claim.lease.policyRevision,
                ])
            case .failure(let error):
                return boardCoordinatorError(error)
            }
        } catch DarkyBoardInputError.message(let message) {
            return .err(code: "invalid_params", message: message, data: nil)
        } catch {
            return .err(code: "invalid_params", message: "Invalid board task claim request", data: nil)
        }
    }

    /// Off-main handler: renews an active lease after independent policy validation.
    nonisolated func v2BoardTaskRenew(
        params: [String: Any],
        coordinator: DarkyBoardCoordinator = .shared
    ) -> V2CallResult {
        do {
            let lease = try boardLeaseFromParams(params)
            let leaseSeconds = try boardOptionalInt(params, key: "lease_seconds", min: 1) ?? 600
            let eventID = try boardText(params, key: "event_id", required: false, maximumLength: 256) ?? UUID().uuidString
            let policyCheck = try boardPolicyCheck(params)

            let outcome = runBoardAsyncOffMain {
                try await coordinator.renew(
                    lease: lease,
                    leaseSeconds: leaseSeconds,
                    eventID: eventID,
                    policyCheck: policyCheck
                )
            }
            switch outcome {
            case .success(let renewed):
                return .ok([
                    "task": renewed.task.payload(),
                    "lease_token": renewed.lease.leaseToken,
                    "lease_expires_at": boardISO8601OrNull(renewed.lease.leaseExpiresAt),
                    "identity": renewed.lease.identity.payload(),
                    "policy_revision": renewed.lease.policyRevision,
                ])
            case .failure(let error):
                return boardCoordinatorError(error)
            }
        } catch DarkyBoardInputError.message(let message) {
            return .err(code: "invalid_params", message: message, data: nil)
        } catch {
            return .err(code: "invalid_params", message: "Invalid board task renew request", data: nil)
        }
    }

    /// Off-main handler: posts progress on an active lease after independent policy validation.
    nonisolated func v2BoardTaskPost(
        params: [String: Any],
        coordinator: DarkyBoardCoordinator = .shared
    ) -> V2CallResult {
        do {
            let lease = try boardLeaseFromParams(params)
            let body = try boardText(params, key: "body", required: true, maximumLength: 131_072)!
            let payload = try boardOptionalJSONValue(params, key: "payload")
            let payloadSchema = try boardText(params, key: "payload_schema", required: false, maximumLength: 256)
            let isInternal = try boardBool(params, key: "internal", default: false)
            let eventID = try boardText(params, key: "event_id", required: false, maximumLength: 256) ?? UUID().uuidString
            let policyCheck = try boardPolicyCheck(params)

            let outcome = runBoardAsyncOffMain {
                try await coordinator.post(
                    lease: lease,
                    body: body,
                    payload: payload,
                    payloadSchema: payloadSchema,
                    isInternal: isInternal,
                    eventID: eventID,
                    policyCheck: policyCheck
                )
            }
            switch outcome {
            case .success(let posted):
                return .ok([
                    "post": posted.post.foundationPayload(),
                    "identity": posted.identity.payload(),
                    "policy_revision": posted.policyRevision,
                ])
            case .failure(let error):
                return boardCoordinatorError(error)
            }
        } catch DarkyBoardInputError.message(let message) {
            return .err(code: "invalid_params", message: message, data: nil)
        } catch {
            return .err(code: "invalid_params", message: "Invalid board task post request", data: nil)
        }
    }

    /// Off-main handler: submits final completion on an active lease after independent policy validation.
    nonisolated func v2BoardTaskComplete(
        params: [String: Any],
        coordinator: DarkyBoardCoordinator = .shared
    ) -> V2CallResult {
        do {
            let lease = try boardLeaseFromParams(params)
            let resultValue = try boardOptionalJSONValue(params, key: "result")
            let schema = try boardText(params, key: "schema", required: false, maximumLength: 256)
            let receipt = try boardOptionalJSONValue(params, key: "receipt")
            let eventID = try boardText(params, key: "event_id", required: false, maximumLength: 256) ?? UUID().uuidString
            let policyCheck = try boardPolicyCheck(params)

            let outcome = runBoardAsyncOffMain {
                try await coordinator.complete(
                    lease: lease,
                    result: resultValue,
                    schema: schema,
                    receipt: receipt,
                    eventID: eventID,
                    policyCheck: policyCheck
                )
            }
            switch outcome {
            case .success(let completed):
                return .ok([
                    "task": completed.task.payload(),
                    "identity": completed.identity.payload(),
                    "policy_revision": completed.policyRevision,
                ])
            case .failure(let error):
                return boardCoordinatorError(error)
            }
        } catch DarkyBoardInputError.message(let message) {
            return .err(code: "invalid_params", message: message, data: nil)
        } catch {
            return .err(code: "invalid_params", message: "Invalid board task complete request", data: nil)
        }
    }

    /// Off-main handler: reports failure on an active lease after independent policy validation.
    nonisolated func v2BoardTaskFail(
        params: [String: Any],
        coordinator: DarkyBoardCoordinator = .shared
    ) -> V2CallResult {
        do {
            let lease = try boardLeaseFromParams(params)
            let errorMessage = try boardText(params, key: "error", required: true, maximumLength: 16_384)!
            let isFinal = try boardBool(params, key: "final", default: false)
            let eventID = try boardText(params, key: "event_id", required: false, maximumLength: 256) ?? UUID().uuidString
            let policyCheck = try boardPolicyCheck(params)

            let outcome = runBoardAsyncOffMain {
                try await coordinator.fail(
                    lease: lease,
                    error: errorMessage,
                    final: isFinal,
                    eventID: eventID,
                    policyCheck: policyCheck
                )
            }
            switch outcome {
            case .success(let failed):
                return .ok([
                    "task": failed.task.payload(),
                    "identity": failed.identity.payload(),
                    "policy_revision": failed.policyRevision,
                ])
            case .failure(let error):
                return boardCoordinatorError(error)
            }
        } catch DarkyBoardInputError.message(let message) {
            return .err(code: "invalid_params", message: message, data: nil)
        } catch {
            return .err(code: "invalid_params", message: "Invalid board task fail request", data: nil)
        }
    }

    // MARK: Helpers

    private nonisolated func runBoardAsyncOffMain<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) -> Result<T, Error> {
        let semaphore = DispatchSemaphore(value: 0)
        let box = BoardAsyncResultBox<T>()
        Task.detached(priority: .userInitiated) {
            do {
                box.result = .success(try await operation())
            } catch {
                box.result = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        return box.result ?? .failure(
            DarkyBoardCoordinatorError.unreachable(message: "Board operation terminated unexpectedly")
        )
    }

    private nonisolated func boardLeaseFromParams(_ params: [String: Any]) throws -> DarkyBoardLease {
        let boardTaskID = try boardText(params, key: "board_task_id", required: true, maximumLength: 32)!
        let leaseToken = try boardText(params, key: "lease_token", required: true, maximumLength: 512)!
        guard let attempt = try boardOptionalInt(params, key: "attempt", min: 1) else {
            throw DarkyBoardInputError.message("attempt is required and must be >= 1")
        }
        let role = try boardText(params, key: "role", required: true, maximumLength: 256)!
        let workerID = try boardText(params, key: "worker_id", required: true, maximumLength: 256)!
        let parentIssue = try boardText(params, key: "parent_issue", required: false, maximumLength: 256)
        let channel = try boardText(params, key: "channel", required: false, maximumLength: 256)
        let eventID = try boardText(params, key: "event_id", required: false, maximumLength: 256) ?? UUID().uuidString
        let policyCheck = try boardPolicyCheck(params)

        let identity = SharedBoardIdentity(
            parentIssue: parentIssue,
            boardTaskID: boardTaskID,
            role: role,
            attempt: attempt,
            eventID: eventID
        )
        return DarkyBoardLease(
            identity: identity,
            workerID: workerID,
            leaseToken: leaseToken,
            leaseExpiresAt: nil,
            channel: channel,
            policyRevision: policyCheck.policyRevision ?? "",
            grantID: policyCheck.grantID
        )
    }

    private nonisolated func boardPolicyCheck(_ params: [String: Any]) throws -> DarkyBoardPolicyCheck {
        let revision = try boardText(params, key: "policy_revision", required: false, maximumLength: 256)
        let grantID = try boardText(params, key: "grant_id", required: false, maximumLength: 256)
        return DarkyBoardPolicyCheck(policyRevision: revision, grantID: grantID)
    }

    private nonisolated func boardText(
        _ params: [String: Any],
        key: String,
        required: Bool,
        maximumLength: Int
    ) throws -> String? {
        guard let raw = params[key] else {
            if required { throw DarkyBoardInputError.message("Missing \(key)") }
            return nil
        }
        guard let string = raw as? String else {
            throw DarkyBoardInputError.message("\(key) must be a string")
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if required { throw DarkyBoardInputError.message("\(key) cannot be empty") }
            return nil
        }
        guard trimmed.utf8.count <= maximumLength else {
            throw DarkyBoardInputError.message("\(key) is too long")
        }
        return trimmed
    }

    private nonisolated func boardStringArray(_ params: [String: Any], key: String) throws -> [String]? {
        guard let raw = params[key] else { return nil }
        guard let values = raw as? [Any] else {
            throw DarkyBoardInputError.message("\(key) must be an array of strings")
        }
        var out: [String] = []
        out.reserveCapacity(values.count)
        for value in values {
            guard let string = value as? String else {
                throw DarkyBoardInputError.message("\(key) must contain only strings")
            }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out.append(trimmed) }
        }
        return out
    }

    private nonisolated func boardInt64Array(_ params: [String: Any], key: String) throws -> [Int64]? {
        guard let raw = params[key] else { return nil }
        guard let values = raw as? [Any] else {
            throw DarkyBoardInputError.message("\(key) must be an array of integers")
        }
        var out: [Int64] = []
        out.reserveCapacity(values.count)
        for value in values {
            if let intVal = value as? Int {
                out.append(Int64(intVal))
            } else if let int64Val = value as? Int64 {
                out.append(int64Val)
            } else if let number = value as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      !CFNumberIsFloatType(number) {
                out.append(number.int64Value)
            } else {
                throw DarkyBoardInputError.message("\(key) must contain only integers")
            }
        }
        return out
    }

    private nonisolated func boardOptionalInt(
        _ params: [String: Any],
        key: String,
        min minimum: Int
    ) throws -> Int? {
        guard params[key] != nil else { return nil }
        guard let value = v2Int(params, key), value >= minimum else {
            throw DarkyBoardInputError.message("\(key) must be an integer >= \(minimum)")
        }
        return value
    }

    private nonisolated func boardBool(
        _ params: [String: Any],
        key: String,
        default defaultValue: Bool
    ) throws -> Bool {
        guard params[key] != nil else { return defaultValue }
        guard let value = v2Bool(params, key) else {
            throw DarkyBoardInputError.message("\(key) must be true or false")
        }
        return value
    }

    private nonisolated func boardOptionalBool(_ params: [String: Any], key: String) throws -> Bool? {
        guard params[key] != nil else { return nil }
        guard let value = v2Bool(params, key) else {
            throw DarkyBoardInputError.message("\(key) must be true or false")
        }
        return value
    }

    private nonisolated func boardOptionalJSONValue(
        _ params: [String: Any],
        key: String
    ) throws -> DarkyBoardJSONValue? {
        guard let raw = params[key] else { return nil }
        guard let value = DarkyBoardJSONValue(foundationObject: raw) else {
            throw DarkyBoardInputError.message("\(key) must be valid JSON")
        }
        return value
    }

    private nonisolated func boardISO8601OrNull(_ date: Date?) -> Any {
        guard let date else { return NSNull() }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private nonisolated func boardCoordinatorError(_ error: Error) -> V2CallResult {
        guard let boardError = error as? DarkyBoardCoordinatorError else {
            return .err(code: "internal_error", message: error.localizedDescription, data: nil)
        }
        switch boardError {
        case .notConfigured:
            return .err(
                code: "board_unconfigured",
                message: "Darky board is not configured; standalone local tasks remain available via agent.task.*",
                data: ["standalone_available": true]
            )
        case .misconfigured(let detail):
            return .err(
                code: "board_misconfigured",
                message: detail,
                data: ["standalone_available": true]
            )
        case .invalidInput(let message):
            return .err(code: "invalid_params", message: message, data: nil)
        case .policyDenied(let code, let reason):
            return .err(code: "policy_denied", message: reason, data: ["policy_code": code])
        case .staleLease(let boardTaskID, let attempt, let message):
            return .err(
                code: "stale_lease",
                message: message,
                data: ["board_task_id": boardTaskID, "attempt": attempt]
            )
        case .attemptMismatch(let boardTaskID, let expected, let actual):
            return .err(
                code: "attempt_mismatch",
                message: "Attempt mismatch for board task \(boardTaskID)",
                data: [
                    "board_task_id": boardTaskID,
                    "expected_attempt": expected,
                    "actual_attempt": actual,
                ]
            )
        case .claimConflict(let boardTaskID, let message):
            var data: [String: Any] = [:]
            if let boardTaskID { data["board_task_id"] = boardTaskID }
            return .err(code: "conflict", message: message, data: data.isEmpty ? nil : data)
        case .notFound(let boardTaskID, let message):
            return .err(code: "not_found", message: message, data: ["board_task_id": boardTaskID])
        case .unauthorized(let message):
            return .err(code: "unauthorized", message: message, data: nil)
        case .rateLimited(let retryAfter, let message):
            let data: [String: Any]? = retryAfter.map { ["retry_after": $0] }
            return .err(code: "rate_limited", message: message, data: data)
        case .unreachable(let message):
            return .err(code: "unavailable", message: message, data: nil)
        case .boardError(let code, let message):
            return .err(code: "board_error", message: message, data: ["board_code": code])
        }
    }
}
