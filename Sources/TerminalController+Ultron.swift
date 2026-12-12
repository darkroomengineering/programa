import Foundation
import Bonsplit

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

    nonisolated func v2UltronTasksCreate(
        params: [String: Any],
        store: UltronTaskQueueStore = .shared
    ) -> V2CallResult {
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
        let eventId = params["create_event_id"] as? String
        if params["create_event_id"] != nil, eventId == nil { return v2InvalidParam("create_event_id") }
        let taskId = v2String(params, "id")
        if params["id"] != nil, taskId == nil { return v2InvalidParam("id") }
        if eventId != nil {
            let fields: Set<String> = [
                "create_event_id", "id", "title", "source", "repository", "prompt", "provider",
                "seat_name", "rig_name", "workspace_id", "surface_id", "state", "detail",
            ]
            for (name, value) in params where name != "links" {
                guard fields.contains(name), let text = value as? String, !text.contains("\0") else {
                    return v2InvalidParam("task creation parameters")
                }
            }
            if params["links"] != nil, !(params["links"] is [String: String]) { return v2InvalidParam("links") }
        }
        let request = UltronTaskQueueStore.Creation(
            id: taskId,
            title: title,
            source: v2String(params, "source"),
            repository: v2String(params, "repository"),
            prompt: v2String(params, "prompt"),
            provider: v2String(params, "provider"),
            seatName: v2String(params, "seat_name"),
            rigName: v2String(params, "rig_name"),
            workspaceId: v2String(params, "workspace_id"),
            surfaceId: v2String(params, "surface_id"),
            initialState: state,
            statusDetail: v2String(params, "detail"),
            links: (params["links"] as? [String: String]) ?? [:]
        )
        let record: UltronTaskRecord
        do {
            record = try store.createTask(request, eventId: eventId)
        } catch UltronTaskQueueStore.CreationError.conflict {
            return .err(code: "invalid_params", message: "Invalid or conflicting create_event_id or task id", data: nil)
        } catch {
            return .err(code: "internal_error", message: "Failed to persist Ultron task", data: nil)
        }
        return .ok([
            "task": record.toDictionary(),
            "counts": store.countsByState()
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
        guard let id = v2String(params, "id"), !id.contains("\0") else {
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

    // MARK: - Proof Receipts

    private nonisolated static let ultronReceiptMaxSummaryChars = 2000
    private nonisolated static let ultronReceiptMaxCommandChars = 1000
    private nonisolated static let ultronReceiptMaxArtifactPathChars = 1024

    nonisolated func v2UltronReceiptRecord(params: [String: Any]) -> V2CallResult {
        guard let workspaceID = v2CachedUUID(params, "workspace_id") else {
            return .err(
                code: "invalid_params",
                message: "workspace_id is required and must be a valid UUID or cached workspace handle",
                data: nil
            )
        }

        let surfaceID: UUID?
        if v2HasNonNullParam(params, "surface_id") {
            guard let resolved = v2CachedUUID(params, "surface_id") else {
                return .err(
                    code: "invalid_params",
                    message: "surface_id must be a valid UUID or cached surface handle",
                    data: nil
                )
            }
            surfaceID = resolved
        } else {
            surfaceID = nil
        }

        let traceID: UUID?
        if v2HasNonNullParam(params, "trace_id") {
            guard let rawTraceID = v2String(params, "trace_id"),
                  let parsedTraceID = UUID(uuidString: rawTraceID) else {
                return .err(code: "invalid_params", message: "trace_id must be a valid UUID", data: nil)
            }
            traceID = parsedTraceID
        } else {
            traceID = nil
        }

        guard let rawKind = v2String(params, "kind"),
              let kind = UltronProofKind(rawValue: rawKind.lowercased()) else {
            return .err(
                code: "invalid_params",
                message: "kind is required and must be one of: build, test, browsee, ax, ci, command",
                data: nil
            )
        }

        guard let summary = v2String(params, "summary") else {
            return .err(code: "invalid_params", message: "summary is required and must be non-empty", data: nil)
        }
        guard summary.count <= Self.ultronReceiptMaxSummaryChars else {
            return .err(
                code: "invalid_params",
                message: "summary exceeds maximum length of \(Self.ultronReceiptMaxSummaryChars) characters",
                data: nil
            )
        }

        let command: String?
        if v2HasNonNullParam(params, "command") {
            guard params["command"] is String else {
                return .err(code: "invalid_params", message: "command must be a string", data: nil)
            }
            let trimmed = v2String(params, "command")
            if let trimmed, trimmed.count > Self.ultronReceiptMaxCommandChars {
                return .err(
                    code: "invalid_params",
                    message: "command exceeds maximum length of \(Self.ultronReceiptMaxCommandChars) characters",
                    data: nil
                )
            }
            command = trimmed
        } else {
            command = nil
        }

        let artifactPath: String?
        if v2HasNonNullParam(params, "artifact_path") {
            guard params["artifact_path"] is String else {
                return .err(code: "invalid_params", message: "artifact_path must be a string", data: nil)
            }
            let trimmed = v2String(params, "artifact_path")
            if let trimmed, trimmed.count > Self.ultronReceiptMaxArtifactPathChars {
                return .err(
                    code: "invalid_params",
                    message: "artifact_path exceeds maximum length of \(Self.ultronReceiptMaxArtifactPathChars) characters",
                    data: nil
                )
            }
            artifactPath = trimmed
        } else {
            artifactPath = nil
        }

        let exitCode: Int?
        if v2HasNonNullParam(params, "exit_code") {
            guard let parsedExitCode = v2Int(params, "exit_code") else {
                return .err(code: "invalid_params", message: "exit_code must be an integer", data: nil)
            }
            exitCode = parsedExitCode
        } else {
            exitCode = nil
        }

        let explicitVerdict: UltronProofVerdict?
        if v2HasNonNullParam(params, "verdict") {
            guard let rawVerdict = v2String(params, "verdict"),
                  let parsedVerdict = UltronProofVerdict(rawValue: rawVerdict.lowercased()) else {
                return .err(
                    code: "invalid_params",
                    message: "verdict must be one of: pass, fail, cannot_tell",
                    data: nil
                )
            }
            explicitVerdict = parsedVerdict
        } else {
            explicitVerdict = nil
        }

        let receipt: UltronProofReceipt
        if let explicitVerdict {
            receipt = UltronProofReceipt(
                kind: kind,
                verdict: explicitVerdict,
                summary: summary,
                command: command,
                exitCode: exitCode,
                artifactPath: artifactPath
            )
        } else {
            receipt = UltronProofReceipt.fromExitCode(
                exitCode,
                kind: kind,
                command: command,
                summary: summary,
                artifactPath: artifactPath
            )
        }

        guard let updatedTrace = UltronTurnTraceStore.shared.attachProofReceipt(
            receipt,
            traceID: traceID,
            workspaceID: workspaceID,
            surfaceID: surfaceID
        ) else {
            return .err(
                code: "not_found",
                message: "No matching turn trace found for proof receipt",
                data: nil
            )
        }

        // Notify observers and persist the updated Ultron state snapshot asynchronously without
        // blocking the socket handler on the main thread.
        let recentTraces = UltronTurnTraceStore.shared.recent()
        MobileChatChangeSignal.shared.note(.global)
        DispatchQueue.main.async { @MainActor in
            let current = GlobalWorkspaceAccess.shared.snapshot()
            let stateSnapshot = UltronStateSnapshotBuilder.build(from: current, turnTraces: recentTraces)
            UltronStateSnapshotStore.shared.persistIfChanged(stateSnapshot)
        }

        return .ok([
            "ok": true,
            "trace_id": updatedTrace.id.uuidString,
            "workspace_id": updatedTrace.workspaceID.uuidString,
            "surface_id": updatedTrace.surfaceID.uuidString,
            "proof_verdict": updatedTrace.effectiveProofVerdict.rawValue,
            "receipt": Self.v2ProofReceiptDictionary(receipt),
            "receipt_count": updatedTrace.proofReceipts?.count ?? 0,
        ])
    }

    nonisolated func v2UltronReceiptList(params: [String: Any]) -> V2CallResult {
        let workspaceID: UUID?
        if v2HasNonNullParam(params, "workspace_id") {
            guard let resolved = v2CachedUUID(params, "workspace_id") else {
                return .err(
                    code: "invalid_params",
                    message: "workspace_id must be a valid UUID or cached workspace handle",
                    data: nil
                )
            }
            workspaceID = resolved
        } else {
            workspaceID = nil
        }

        let surfaceID: UUID?
        if v2HasNonNullParam(params, "surface_id") {
            guard let resolved = v2CachedUUID(params, "surface_id") else {
                return .err(
                    code: "invalid_params",
                    message: "surface_id must be a valid UUID or cached surface handle",
                    data: nil
                )
            }
            surfaceID = resolved
        } else {
            surfaceID = nil
        }

        let limit: Int
        if v2HasNonNullParam(params, "limit") {
            guard let rawLimit = v2Int(params, "limit") else {
                return .err(code: "invalid_params", message: "limit must be an integer", data: nil)
            }
            limit = max(1, min(rawLimit, 100))
        } else {
            limit = 20
        }

        let traces: [UltronTurnTrace]
        if let workspaceID {
            traces = UltronTurnTraceStore.shared.traces(
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                limit: limit
            )
        } else if let surfaceID {
            traces = Array(
                UltronTurnTraceStore.shared.recent(limit: UltronTurnTraceStore.maxEntries)
                    .filter { $0.surfaceID == surfaceID }
                    .prefix(limit)
            )
        } else {
            traces = UltronTurnTraceStore.shared.recent(limit: limit)
        }

        return .ok([
            "traces": traces.map { Self.v2TurnTraceReceiptDictionary($0) },
            "count": traces.count,
        ])
    }

    private nonisolated static func v2ProofReceiptDictionary(_ receipt: UltronProofReceipt) -> [String: Any] {
        var dict: [String: Any] = [
            "id": receipt.id,
            "kind": receipt.kind.rawValue,
            "verdict": receipt.verdict.rawValue,
            "summary": receipt.summary,
            "recorded_at": v2UltronISO8601(receipt.recordedAt),
        ]
        if let command = receipt.command {
            dict["command"] = command
        }
        if let exitCode = receipt.exitCode {
            dict["exit_code"] = exitCode
        }
        if let artifactPath = receipt.artifactPath {
            dict["artifact_path"] = artifactPath
        }
        return dict
    }

    private nonisolated static func v2TurnTraceReceiptDictionary(_ trace: UltronTurnTrace) -> [String: Any] {
        var dict: [String: Any] = [
            "trace_id": trace.id.uuidString,
            "workspace_id": trace.workspaceID.uuidString,
            "surface_id": trace.surfaceID.uuidString,
            "provider": trace.provider,
            "model": trace.model,
            "status": trace.status,
            "ended_at": v2UltronISO8601(trace.endedAt),
            "proof_verdict": trace.effectiveProofVerdict.rawValue,
            "receipts": (trace.proofReceipts ?? []).map { v2ProofReceiptDictionary($0) },
        ]
        if let summary = trace.summary {
            dict["summary"] = summary
        }
        return dict
    }

    private nonisolated static func v2UltronISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    // MARK: - Race Comparison Panel

    nonisolated func v2RaceOpen(params: [String: Any]) -> V2CallResult {
        v2RaceOpen(params: params, store: .shared, tabManagerOverride: nil)
    }

    nonisolated func v2RaceOpen(
        params: [String: Any],
        store: RaceSessionStore,
        tabManagerOverride: TabManager? = nil
    ) -> V2CallResult {
        let rawDirection: String
        if v2HasNonNullParam(params, "direction") {
            guard let parsed = v2String(params, "direction") else {
                return .err(
                    code: "invalid_params",
                    message: "direction must be one of: right, down, left, up",
                    data: nil
                )
            }
            rawDirection = parsed.lowercased()
        } else {
            rawDirection = "right"
        }

        let orientation: SplitOrientation
        let insertFirst: Bool
        switch rawDirection {
        case "right":
            orientation = .horizontal
            insertFirst = false
        case "left":
            orientation = .horizontal
            insertFirst = true
        case "down":
            orientation = .vertical
            insertFirst = false
        case "up":
            orientation = .vertical
            insertFirst = true
        default:
            return .err(
                code: "invalid_params",
                message: "Invalid direction '\(rawDirection)' (right|down|left|up)",
                data: nil
            )
        }

        let targetSession: RaceSession
        if v2HasNonNullParam(params, "session_id") {
            guard let query = v2String(params, "session_id") else {
                return .err(
                    code: "invalid_params",
                    message: "session_id must be a non-empty string",
                    data: nil
                )
            }
            let sessions = store.allSessions()
            let lowered = query.lowercased()
            if let exactUUID = UUID(uuidString: query),
               let matched = sessions.first(where: { $0.id == exactUUID }) {
                targetSession = matched
            } else if let prefixMatched = sessions.first(where: {
                $0.id.uuidString.lowercased().hasPrefix(lowered)
            }) {
                targetSession = prefixMatched
            } else {
                return .err(
                    code: "not_found",
                    message: "Race session '\(query)' not found.",
                    data: ["session_id": query]
                )
            }
        } else {
            guard let latest = store.latestSession() else {
                return .err(
                    code: "not_found",
                    message: "No race session found. Start one with `programa race`.",
                    data: nil
                )
            }
            targetSession = latest
        }

        // Main-actor execution is required here because inspecting Workspace panels and creating
        // a Bonsplit split (AppKit view hierarchy) must run on the main thread.
        return v2MainSync {
            guard let tabManager = tabManagerOverride ?? self.v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let workspace = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }

            let windowId = self.v2ResolveWindowId(tabManager: tabManager)

            let existingPanel = self.orderedPanels(in: workspace)
                .compactMap { $0 as? RacePanel }
                .first(where: { $0.sessionID == targetSession.id || $0.session?.id == targetSession.id })
                ?? workspace.panels.values
                    .compactMap { $0 as? RacePanel }
                    .first(where: { $0.sessionID == targetSession.id || $0.session?.id == targetSession.id })

            if let existingPanel {
                existingPanel.refresh()
                let paneUUID = workspace.paneId(forPanelId: existingPanel.id)?.id
                return .ok([
                    "panel_id": existingPanel.id.uuidString,
                    "surface_id": existingPanel.id.uuidString,
                    "surface_ref": self.v2Ref(kind: .surface, uuid: existingPanel.id),
                    "workspace_id": workspace.id.uuidString,
                    "workspace_ref": self.v2Ref(kind: .workspace, uuid: workspace.id),
                    "pane_id": self.v2OrNull(paneUUID?.uuidString),
                    "pane_ref": self.v2Ref(kind: .pane, uuid: paneUUID),
                    "window_id": self.v2OrNull(windowId?.uuidString),
                    "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                    "session_id": targetSession.id.uuidString,
                    "reused": true,
                ])
            }

            // Socket focus policy: race.open is non-focus-intent, so v2FocusAllowed() returns false
            // and neither macOS app activation nor in-app focus is stolen.
            guard let createdPanel = workspace.newRaceSplit(
                orientation: orientation,
                insertFirst: insertFirst,
                sessionID: targetSession.id,
                focus: self.v2FocusAllowed()
            ) else {
                return .err(
                    code: "internal_error",
                    message: "Failed to open race comparison panel",
                    data: nil
                )
            }

            let paneUUID = workspace.paneId(forPanelId: createdPanel.id)?.id
            return .ok([
                "panel_id": createdPanel.id.uuidString,
                "surface_id": createdPanel.id.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: createdPanel.id),
                "workspace_id": workspace.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: workspace.id),
                "pane_id": self.v2OrNull(paneUUID?.uuidString),
                "pane_ref": self.v2Ref(kind: .pane, uuid: paneUUID),
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                "session_id": targetSession.id.uuidString,
                "reused": false,
            ])
        }
    }
}
