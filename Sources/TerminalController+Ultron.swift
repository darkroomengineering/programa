import Foundation

extension TerminalController {
    nonisolated func v2UltronDispatch(params: [String: Any]) -> V2CallResult {
        guard let title = v2String(params, "title")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return .err(code: "invalid_params", message: "title is required", data: nil)
        }
        let source = v2String(params, "source")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = (source?.isEmpty == false) ? source! : "programa.ultron"
        let rawBody = v2String(params, "body")
        let sanitizedBody = UltronEventEnvelope.sanitizeMetadataBody(rawBody, maxBytes: 512)
        let links = (params["links"] as? [String: String]) ?? [:]
        let taskId = v2String(params, "id") ?? UUID().uuidString

        guard let record = UltronTaskQueueStore.shared.enqueueTask(
            id: taskId,
            title: title,
            repository: v2String(params, "repository"),
            prompt: rawBody,
            provider: v2String(params, "provider"),
            seatName: v2String(params, "seat_name"),
            initialState: .working,
            statusDetail: sanitizedBody,
            links: links
        ) else {
            return .err(code: "internal_error", message: "Failed to persist dispatched Ultron task", data: nil)
        }

        let envelope = UltronEventEnvelope(
            source: resolvedSource,
            kind: .taskUpdate,
            taskId: record.id,
            status: record.state.rawValue,
            title: record.title,
            body: sanitizedBody,
            links: record.links
        )
        UltronTaskQueueStore.shared.recordEnvelope(envelope)

        var result: [String: Any] = [
            "task": record.toDictionary(),
            "envelope": envelope.toJSONObject(),
            "counts": UltronTaskQueueStore.shared.countsByState(),
        ]
        if let sseUrl = UltronSSEServer.shared.sseURLString {
            result["sse_url"] = sseUrl
        }
        return .ok(result)
    }

    nonisolated func v2UltronTasksCreate(params: [String: Any]) -> V2CallResult {
        guard let title = v2String(params, "title")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return .err(code: "invalid_params", message: "title is required", data: nil)
        }
        let state: UltronWorkState
        if let rawState = v2String(params, "state") {
            guard let parsed = UltronWorkState(rawValue: rawState) else {
                return .err(
                    code: "invalid_params",
                    message: "Invalid state '\(rawState)' -- use: working, waiting_for_human, blocked, done, failed",
                    data: nil
                )
            }
            state = parsed
        } else {
            state = .working
        }
        let links = (params["links"] as? [String: String]) ?? [:]
        let taskId = v2String(params, "id") ?? UUID().uuidString
        guard let record = UltronTaskQueueStore.shared.enqueueTask(
            id: taskId,
            title: title,
            repository: v2String(params, "repository"),
            prompt: v2String(params, "prompt"),
            provider: v2String(params, "provider"),
            seatName: v2String(params, "seat_name"),
            rigName: v2String(params, "rig_name"),
            workspaceId: v2String(params, "workspace_id"),
            surfaceId: v2String(params, "surface_id"),
            initialState: state,
            statusDetail: v2String(params, "detail"),
            links: links
        ) else {
            return .err(code: "internal_error", message: "Failed to persist Ultron task", data: nil)
        }
        return .ok([
            "task": record.toDictionary(),
            "counts": UltronTaskQueueStore.shared.countsByState()
        ])
    }

    nonisolated func v2UltronTasksList(params: [String: Any]) -> V2CallResult {
        var stateFilter: UltronWorkState?
        if let rawState = v2String(params, "state") {
            guard let parsed = UltronWorkState(rawValue: rawState) else {
                return .err(
                    code: "invalid_params",
                    message: "Invalid state '\(rawState)' -- use: working, waiting_for_human, blocked, done, failed",
                    data: nil
                )
            }
            stateFilter = parsed
        }
        let seatName = v2String(params, "seat_name")
        let limit = max(1, min((params["limit"] as? Int) ?? 100, 500))
        let tasks = UltronTaskQueueStore.shared.listTasks(state: stateFilter, seatName: seatName, limit: limit)
        return .ok([
            "tasks": tasks.map { $0.toDictionary() },
            "counts": UltronTaskQueueStore.shared.countsByState(),
            "database_path": UltronTaskQueueStore.shared.databaseURL.path
        ])
    }

    nonisolated func v2UltronTasksUpdate(params: [String: Any]) -> V2CallResult {
        guard let id = v2String(params, "id"), !id.isEmpty else {
            return .err(code: "invalid_params", message: "id is required", data: nil)
        }
        guard let rawState = v2String(params, "state"), let newState = UltronWorkState(rawValue: rawState) else {
            return .err(
                code: "invalid_params",
                message: "state must be one of: working, waiting_for_human, blocked, done, failed",
                data: nil
            )
        }
        let links = params["links"] as? [String: String]
        let source = v2String(params, "source") ?? "programa.ultron"
        guard let updated = UltronTaskQueueStore.shared.transitionTask(
            id: id,
            to: newState,
            detail: v2String(params, "detail"),
            links: links,
            source: source
        ) else {
            if UltronTaskQueueStore.shared.getTask(id: id) == nil {
                return .err(code: "not_found", message: "Task '\(id)' not found", data: nil)
            }
            return .err(code: "invalid_params", message: "Invalid state transition to '\(newState.rawValue)' for task '\(id)'", data: nil)
        }
        return .ok([
            "task": updated.toDictionary(),
            "counts": UltronTaskQueueStore.shared.countsByState()
        ])
    }

    nonisolated func v2UltronSeatsList(params: [String: Any]) -> V2CallResult {
        let includeTerminal = (params["include_terminal"] as? Bool) ?? false
        let seats = UltronTaskQueueStore.shared.listSeats(includeTerminal: includeTerminal)
        return .ok([
            "seats": seats.map { $0.toDictionary() },
            "count": seats.count
        ])
    }

    nonisolated func v2UltronSeatReport(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id"), !surfaceId.isEmpty else {
            return .err(code: "invalid_params", message: "surface_id is required", data: nil)
        }
        guard let rawState = v2String(params, "state"), let state = UltronWorkState(rawValue: rawState) else {
            return .err(
                code: "invalid_params",
                message: "state must be one of: working, waiting_for_human, blocked, done, failed",
                data: nil
            )
        }
        let seatName = v2String(params, "seat_name") ?? surfaceId
        let source = v2String(params, "source") ?? "programa.rig"
        guard let record = UltronTaskQueueStore.shared.upsertSeatState(
            surfaceId: surfaceId,
            rigName: v2String(params, "rig_name"),
            seatName: seatName,
            seatRole: v2String(params, "seat_role"),
            provider: v2String(params, "provider"),
            workspaceId: v2String(params, "workspace_id"),
            state: state,
            taskId: v2String(params, "task_id"),
            detail: v2String(params, "detail"),
            source: source
        ) else {
            return .err(code: "internal_error", message: "Failed to persist Ultron seat state", data: nil)
        }
        return .ok([
            "seat": record.toDictionary()
        ])
    }

    nonisolated func v2UltronHookActivity(params: [String: Any]) -> V2CallResult {
        guard let rawKind = v2String(params, "kind"), let kind = UltronEventKind(rawValue: rawKind) else {
            return .err(
                code: "invalid_params",
                message: "kind must be one of: seat.state, task.update, needs_input, artifact.ready, health.change",
                data: nil
            )
        }
        guard let rawTitle = v2String(params, "title"),
              let title = UltronEventEnvelope.sanitizeMetadataBody(rawTitle, maxBytes: 180),
              !title.isEmpty else {
            return .err(code: "invalid_params", message: "title is required", data: nil)
        }

        let source = v2String(params, "source") ?? "programa.hook"
        let status = v2String(params, "status")
        let taskId = v2String(params, "task_id")
        let surfaceId = v2String(params, "surface_id")
        let workspaceId = v2String(params, "workspace_id")
        let seatName = v2String(params, "seat_name")
        let sanitizedBody = UltronEventEnvelope.sanitizeMetadataBody(v2String(params, "body"), maxBytes: 512)

        var links = (params["links"] as? [String: String]) ?? [:]
        if let workspaceId, !workspaceId.isEmpty { links["workspaceId"] = workspaceId }
        if let surfaceId, !surfaceId.isEmpty { links["surfaceId"] = surfaceId }
        if let seatName, !seatName.isEmpty { links["seatName"] = seatName }

        // Metadata-only state synchronization when an explicit UltronWorkState is supplied.
        if let status, let workState = UltronWorkState(rawValue: status) {
            if let taskId, !taskId.isEmpty {
                _ = UltronTaskQueueStore.shared.transitionTask(
                    id: taskId,
                    to: workState,
                    detail: sanitizedBody ?? title,
                    links: links.isEmpty ? nil : links,
                    source: source
                )
            }
            if let surfaceId, !surfaceId.isEmpty {
                _ = UltronTaskQueueStore.shared.noteSurfaceActivity(
                    surfaceId: surfaceId,
                    state: workState,
                    detail: sanitizedBody ?? title,
                    source: source
                )
            }
        }

        let envelope = UltronEventEnvelope(
            source: source,
            kind: kind,
            taskId: taskId,
            status: status,
            title: title,
            body: sanitizedBody,
            links: links
        )
        UltronTaskQueueStore.shared.recordEnvelope(envelope)
        return .ok([
            "envelope": envelope.toJSONObject()
        ])
    }
}
