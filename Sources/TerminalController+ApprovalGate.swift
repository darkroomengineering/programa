import Foundation

/// `gate.open`, `gate.list`, and `gate.resolve`: structured milestone approval gates backed by
/// verification proof receipts and branched outcomes (approve, changes_requested, hold, supersede).
extension TerminalController {
    private nonisolated static let gateMaxTitleChars = 256
    private nonisolated static let gateMaxSummaryChars = 4000
    /// One character can hold any number of combining marks, so characters alone bound nothing.
    private nonisolated static let gateMaxTitleBytes = 1024
    private nonisolated static let gateMaxSummaryBytes = 16384
    private nonisolated static let gateMaxDiffSummaryChars = 4000
    private nonisolated static let gateMaxPRLabelChars = 128
    private nonisolated static let gateMaxNoteChars = 2000
    private nonisolated static let gateMaxFeedbackChars = 4000
    private nonisolated static let gateMaxReceiptSummaryChars = 2000
    private nonisolated static let gateMaxReceiptCommandChars = 1000
    private nonisolated static let gateMaxReceiptArtifactPathChars = 1024
    private nonisolated static let validGateStateKinds: Set<String> = [
        "pending", "approved", "changes_requested", "held", "superseded",
    ]

    nonisolated func v2GateOpen(params: [String: Any]) -> V2CallResult {
        v2GateOpen(params: params, store: .shared, resolveTitles: true)
    }

    nonisolated func v2GateOpen(
        params: [String: Any],
        store: WorkspaceApprovalGateStore,
        resolveTitles: Bool = false
    ) -> V2CallResult {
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

        guard let title = v2String(params, "title") else {
            return .err(code: "invalid_params", message: "title is required and must be non-empty", data: nil)
        }
        guard title.count <= Self.gateMaxTitleChars else {
            return .err(
                code: "invalid_params",
                message: "title exceeds maximum length of \(Self.gateMaxTitleChars) characters",
                data: nil
            )
        }

        guard title.utf8.count <= Self.gateMaxTitleBytes else {
            return .err(
                code: "invalid_params",
                message: "title exceeds maximum length of \(Self.gateMaxTitleBytes) UTF-8 bytes",
                data: nil
            )
        }

        guard let summary = v2String(params, "summary") else {
            return .err(code: "invalid_params", message: "summary is required and must be non-empty", data: nil)
        }
        guard summary.count <= Self.gateMaxSummaryChars else {
            return .err(
                code: "invalid_params",
                message: "summary exceeds maximum length of \(Self.gateMaxSummaryChars) characters",
                data: nil
            )
        }
        guard summary.utf8.count <= Self.gateMaxSummaryBytes else {
            return .err(
                code: "invalid_params",
                message: "summary exceeds maximum length of \(Self.gateMaxSummaryBytes) UTF-8 bytes",
                data: nil
            )
        }

        let diffSummary: String?
        if v2HasNonNullParam(params, "diff_summary") {
            guard params["diff_summary"] is String else {
                return .err(code: "invalid_params", message: "diff_summary must be a string", data: nil)
            }
            let trimmed = v2String(params, "diff_summary")
            if let trimmed, trimmed.count > Self.gateMaxDiffSummaryChars {
                return .err(
                    code: "invalid_params",
                    message: "diff_summary exceeds maximum length of \(Self.gateMaxDiffSummaryChars) characters",
                    data: nil
                )
            }
            diffSummary = trimmed
        } else {
            diffSummary = nil
        }

        let prLabel: String?
        if v2HasNonNullParam(params, "pr_label") {
            guard params["pr_label"] is String else {
                return .err(code: "invalid_params", message: "pr_label must be a string", data: nil)
            }
            let trimmed = v2String(params, "pr_label")
            if let trimmed, trimmed.count > Self.gateMaxPRLabelChars {
                return .err(
                    code: "invalid_params",
                    message: "pr_label exceeds maximum length of \(Self.gateMaxPRLabelChars) characters",
                    data: nil
                )
            }
            prLabel = trimmed
        } else {
            prLabel = nil
        }

        let supersedePending: Bool
        if v2HasNonNullParam(params, "supersede_pending") {
            guard let parsed = v2Bool(params, "supersede_pending") else {
                return .err(code: "invalid_params", message: "supersede_pending must be a boolean", data: nil)
            }
            supersedePending = parsed
        } else {
            supersedePending = false
        }

        let receipts: [UltronProofReceipt]
        if v2HasNonNullParam(params, "receipts") {
            guard let rawReceipts = params["receipts"] as? [Any] else {
                return .err(code: "invalid_params", message: "receipts must be an array of receipt objects", data: nil)
            }
            switch Self.parseGateReceipts(rawReceipts) {
            case let .success(parsed):
                receipts = parsed
            case let .failure(errorResult):
                return errorResult
            }
        } else {
            receipts = []
        }

        let titles: (workspaceTitle: String?, surfaceTitle: String?)
        if resolveTitles {
            // Main: read workspace and surface display titles from AppDelegate on MainActor;
            // changes no focus or selection.
            titles = v2MainSync {
                guard let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID) else {
                    return (nil, nil)
                }
                let surfaceTitle = surfaceID.flatMap { workspace.panelTitle(panelId: $0) }
                return (workspace.title, surfaceTitle)
            }
        } else {
            titles = (nil, nil)
        }

        do {
            let gate = try store.open(
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                title: title,
                summary: summary,
                receipts: receipts,
                diffSummary: diffSummary,
                prLabel: prLabel,
                workspaceTitle: titles.workspaceTitle,
                surfaceTitle: titles.surfaceTitle,
                supersedePending: supersedePending
            )
            return .ok([
                "ok": true,
                "gate_id": gate.id.uuidString,
                "gate": Self.v2ApprovalGateDictionary(gate),
            ])
        } catch let error as WorkspaceApprovalGateError {
            return Self.mapGateError(error)
        } catch {
            return .err(code: "internal_error", message: "Failed to open approval gate", data: nil)
        }
    }

    nonisolated func v2GateList(params: [String: Any]) -> V2CallResult {
        v2GateList(params: params, store: .shared)
    }

    nonisolated func v2GateList(
        params: [String: Any],
        store: WorkspaceApprovalGateStore
    ) -> V2CallResult {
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

        let stateKind: String?
        if v2HasNonNullParam(params, "state") {
            guard let rawState = v2String(params, "state")?.lowercased(),
                  Self.validGateStateKinds.contains(rawState) else {
                return .err(
                    code: "invalid_params",
                    message: "state must be one of: pending, approved, changes_requested, held, superseded",
                    data: nil
                )
            }
            stateKind = rawState
        } else {
            stateKind = nil
        }

        let limit: Int
        if v2HasNonNullParam(params, "limit") {
            guard let rawLimit = v2Int(params, "limit") else {
                return .err(code: "invalid_params", message: "limit must be an integer", data: nil)
            }
            limit = max(1, min(rawLimit, WorkspaceApprovalGateStore.maxEntries))
        } else {
            limit = 50
        }

        let gates = store.list(
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            stateKind: stateKind,
            includePrivate: false,
            limit: limit
        )
        return .ok([
            "gates": gates.map { Self.v2ApprovalGateDictionary($0) },
            "count": gates.count,
        ])
    }

    nonisolated func v2GateResolve(params: [String: Any]) -> V2CallResult {
        v2GateResolve(params: params, store: .shared)
    }

    nonisolated func v2GateResolve(
        params: [String: Any],
        store: WorkspaceApprovalGateStore
    ) -> V2CallResult {
        guard let rawGateID = v2String(params, "gate_id"),
              let gateID = UUID(uuidString: rawGateID) else {
            return .err(code: "invalid_params", message: "gate_id is required and must be a valid UUID", data: nil)
        }

        guard let rawOutcome = v2String(params, "outcome")?.lowercased() else {
            return .err(
                code: "invalid_params",
                message: "outcome is required and must be one of: approve, changes_requested, hold, supersede",
                data: nil
            )
        }

        let resolvedBy: GlobalChatResolvedDecision.Resolver
        if v2HasNonNullParam(params, "resolved_by") {
            guard let rawResolver = v2String(params, "resolved_by")?.lowercased(),
                  let parsedResolver = GlobalChatResolvedDecision.Resolver(rawValue: rawResolver),
                  // Only the app's own buttons may record a decision as made on the desktop.
                  parsedResolver != .desktop else {
                return .err(
                    code: "invalid_params",
                    message: "resolved_by must be one of: companion, terminal, autopilot, system",
                    data: nil
                )
            }
            resolvedBy = parsedResolver
        } else {
            resolvedBy = .terminal
        }

        let deliver: Bool
        if v2HasNonNullParam(params, "deliver") {
            guard let parsedDeliver = v2Bool(params, "deliver") else {
                return .err(code: "invalid_params", message: "deliver must be a boolean", data: nil)
            }
            deliver = parsedDeliver
        } else {
            deliver = false
        }

        let note: String?
        if v2HasNonNullParam(params, "note") {
            guard params["note"] is String else {
                return .err(code: "invalid_params", message: "note must be a string", data: nil)
            }
            let trimmed = v2String(params, "note")
            if let trimmed, trimmed.count > Self.gateMaxNoteChars {
                return .err(
                    code: "invalid_params",
                    message: "note exceeds maximum length of \(Self.gateMaxNoteChars) characters",
                    data: nil
                )
            }
            note = trimmed
        } else {
            note = nil
        }

        let feedback: String?
        if v2HasNonNullParam(params, "feedback") {
            guard params["feedback"] is String else {
                return .err(code: "invalid_params", message: "feedback must be a string", data: nil)
            }
            let trimmed = v2String(params, "feedback")
            if let trimmed, trimmed.count > Self.gateMaxFeedbackChars {
                return .err(
                    code: "invalid_params",
                    message: "feedback exceeds maximum length of \(Self.gateMaxFeedbackChars) characters",
                    data: nil
                )
            }
            feedback = trimmed
        } else {
            feedback = nil
        }

        do {
            switch rawOutcome {
            case "approve":
                let resolution = try store.resolve(
                    id: gateID,
                    outcome: .approve(note: note, deliverConfirmation: deliver),
                    resolvedBy: resolvedBy
                )
                return .ok(Self.v2ResolutionDictionary(resolution))

            case "changes_requested":
                let resolution = try store.resolve(
                    id: gateID,
                    outcome: .changesRequested(feedback: feedback ?? ""),
                    resolvedBy: resolvedBy
                )
                return .ok(Self.v2ResolutionDictionary(resolution))

            case "hold":
                let resolution = try store.resolve(
                    id: gateID,
                    outcome: .hold,
                    resolvedBy: resolvedBy
                )
                return .ok(Self.v2ResolutionDictionary(resolution))

            case "supersede":
                let gate = try store.supersede(id: gateID, resolvedBy: resolvedBy)
                let resolution = WorkspaceApprovalGateResolution(
                    gate: gate,
                    deliveryStatus: .notRequested,
                    deliveredMessage: nil
                )
                return .ok(Self.v2ResolutionDictionary(resolution))

            default:
                return .err(
                    code: "invalid_params",
                    message: "outcome must be one of: approve, changes_requested, hold, supersede",
                    data: nil
                )
            }
        } catch let error as WorkspaceApprovalGateError {
            return Self.mapGateError(error)
        } catch {
            return .err(code: "internal_error", message: "Failed to resolve approval gate", data: nil)
        }
    }

    // MARK: - Parsing & Serialization Helpers

    private enum ReceiptParseResult {
        case success([UltronProofReceipt])
        case failure(V2CallResult)
    }

    private nonisolated static func parseGateReceipts(_ rawReceipts: [Any]) -> ReceiptParseResult {
        guard rawReceipts.count <= WorkspaceApprovalGateStore.maxReceiptsPerGate else {
            return .failure(.err(
                code: "invalid_params",
                message: "receipts exceeds maximum count of \(WorkspaceApprovalGateStore.maxReceiptsPerGate)",
                data: nil
            ))
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        var parsed: [UltronProofReceipt] = []
        parsed.reserveCapacity(rawReceipts.count)

        for (index, item) in rawReceipts.enumerated() {
            guard let dict = item as? [String: Any] else {
                return .failure(.err(
                    code: "invalid_params",
                    message: "receipts[\(index)] must be a JSON object",
                    data: nil
                ))
            }

            guard let rawKind = (dict["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let kind = UltronProofKind(rawValue: rawKind.lowercased()) else {
                return .failure(.err(
                    code: "invalid_params",
                    message: "receipts[\(index)].kind must be one of: build, test, browsee, ax, ci, command",
                    data: nil
                ))
            }

            guard let rawSummary = (dict["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawSummary.isEmpty else {
                return .failure(.err(
                    code: "invalid_params",
                    message: "receipts[\(index)].summary is required and must be non-empty",
                    data: nil
                ))
            }
            guard rawSummary.count <= gateMaxReceiptSummaryChars else {
                return .failure(.err(
                    code: "invalid_params",
                    message: "receipts[\(index)].summary exceeds maximum length of \(gateMaxReceiptSummaryChars) characters",
                    data: nil
                ))
            }

            let command: String?
            if let rawCommand = dict["command"], !(rawCommand is NSNull) {
                guard let str = rawCommand as? String else {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "receipts[\(index)].command must be a string",
                        data: nil
                    ))
                }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count <= gateMaxReceiptCommandChars else {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "receipts[\(index)].command exceeds maximum length of \(gateMaxReceiptCommandChars) characters",
                        data: nil
                    ))
                }
                command = trimmed.isEmpty ? nil : trimmed
            } else {
                command = nil
            }

            let artifactPath: String?
            if let rawArtifact = dict["artifact_path"], !(rawArtifact is NSNull) {
                guard let str = rawArtifact as? String else {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "receipts[\(index)].artifact_path must be a string",
                        data: nil
                    ))
                }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count <= gateMaxReceiptArtifactPathChars else {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "receipts[\(index)].artifact_path exceeds maximum length of \(gateMaxReceiptArtifactPathChars) characters",
                        data: nil
                    ))
                }
                artifactPath = trimmed.isEmpty ? nil : trimmed
            } else {
                artifactPath = nil
            }

            let exitCode: Int?
            if let rawExit = dict["exit_code"], !(rawExit is NSNull) {
                if let value = rawExit as? Int {
                    exitCode = value
                } else if let number = rawExit as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                    exitCode = number.intValue
                } else {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "receipts[\(index)].exit_code must be an integer",
                        data: nil
                    ))
                }
            } else {
                exitCode = nil
            }

            let explicitVerdict: UltronProofVerdict?
            if let rawVerdict = dict["verdict"], !(rawVerdict is NSNull) {
                guard let str = rawVerdict as? String,
                      let verdict = UltronProofVerdict(rawValue: str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "receipts[\(index)].verdict must be one of: pass, fail, cannot_tell",
                        data: nil
                    ))
                }
                // A command that exited with an error did not pass, whatever the agent says of it.
                explicitVerdict = verdict == .pass && (exitCode ?? 0) != 0 ? .fail : verdict
            } else {
                explicitVerdict = nil
            }

            let recordedAt: Date
            if let rawRecordedAt = dict["recorded_at"], !(rawRecordedAt is NSNull) {
                guard let str = rawRecordedAt as? String, let parsedDate = isoFormatter.date(from: str) else {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "receipts[\(index)].recorded_at must be an ISO-8601 timestamp",
                        data: nil
                    ))
                }
                recordedAt = parsedDate
            } else {
                recordedAt = Date()
            }

            let explicitID: String?
            if let rawID = dict["id"], !(rawID is NSNull) {
                guard let str = rawID as? String else {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "receipts[\(index)].id must be a string",
                        data: nil
                    ))
                }
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                explicitID = trimmed.isEmpty ? nil : trimmed
            } else {
                explicitID = nil
            }

            let receipt: UltronProofReceipt
            if let explicitVerdict {
                receipt = UltronProofReceipt(
                    id: explicitID ?? UUID().uuidString,
                    kind: kind,
                    verdict: explicitVerdict,
                    summary: rawSummary,
                    command: command,
                    exitCode: exitCode,
                    artifactPath: artifactPath,
                    recordedAt: recordedAt
                )
            } else {
                let derived = UltronProofReceipt.fromExitCode(
                    exitCode,
                    kind: kind,
                    command: command,
                    summary: rawSummary,
                    artifactPath: artifactPath,
                    recordedAt: recordedAt
                )
                if let explicitID {
                    receipt = UltronProofReceipt(
                        id: explicitID,
                        kind: derived.kind,
                        verdict: derived.verdict,
                        summary: derived.summary,
                        command: derived.command,
                        exitCode: derived.exitCode,
                        artifactPath: derived.artifactPath,
                        recordedAt: derived.recordedAt
                    )
                } else {
                    receipt = derived
                }
            }
            parsed.append(receipt)
        }

        return .success(parsed)
    }

    private nonisolated static func mapGateError(_ error: WorkspaceApprovalGateError) -> V2CallResult {
        switch error {
        case .notFound:
            return .err(code: "not_found", message: "Approval gate not found", data: nil)
        case let .alreadySettled(current):
            return .err(
                code: "conflict",
                message: "Approval gate is already settled (\(current.wireKind)) and cannot transition again",
                data: ["state": current.wireKind]
            )
        case .emptyFeedback:
            return .err(
                code: "invalid_params",
                message: "feedback is required and must be non-empty when outcome is changes_requested",
                data: nil
            )
        case .invalidTitle:
            return .err(code: "invalid_params", message: "title is required and must be non-empty", data: nil)
        case .invalidSummary:
            return .err(code: "invalid_params", message: "summary is required and must be non-empty", data: nil)
        case .invalidTransition:
            return .err(code: "conflict", message: "Invalid approval gate state transition", data: nil)
        }
    }

    private nonisolated static func v2ResolutionDictionary(_ resolution: WorkspaceApprovalGateResolution) -> [String: Any] {
        var dict: [String: Any] = [
            "ok": true,
            "gate": v2ApprovalGateDictionary(resolution.gate),
            "delivery_status": resolution.deliveryStatus.rawValue,
        ]
        if let deliveredMessage = resolution.deliveredMessage {
            dict["delivered_message"] = deliveredMessage
        }
        return dict
    }

    private nonisolated static func v2ApprovalGateDictionary(_ gate: WorkspaceApprovalGate) -> [String: Any] {
        var dict: [String: Any] = [
            "id": gate.id.uuidString,
            "workspace_id": gate.workspaceID.uuidString,
            "title": gate.title,
            "summary": gate.summary,
            "proof_verdict": gate.proofVerdict.rawValue,
            "receipts": gate.receipts.map { v2GateReceiptDictionary($0) },
            "state": gate.state.wireKind,
            "created_at": v2GateISO8601(gate.createdAt),
        ]
        if let surfaceID = gate.surfaceID {
            dict["surface_id"] = surfaceID.uuidString
        }
        if let diffSummary = gate.diffSummary {
            dict["diff_summary"] = diffSummary
        }
        if let prLabel = gate.prLabel {
            dict["pr_label"] = prLabel
        }
        if let note = gate.state.note {
            dict["note"] = note
        }
        if let feedback = gate.state.feedback {
            dict["feedback"] = feedback
        }
        if let resolvedAt = gate.resolvedAt {
            dict["resolved_at"] = v2GateISO8601(resolvedAt)
        }
        if let resolvedBy = gate.resolvedBy {
            dict["resolved_by"] = resolvedBy.rawValue
        }
        return dict
    }

    private nonisolated static func v2GateReceiptDictionary(_ receipt: UltronProofReceipt) -> [String: Any] {
        var dict: [String: Any] = [
            "id": receipt.id,
            "kind": receipt.kind.rawValue,
            "verdict": receipt.verdict.rawValue,
            "summary": receipt.summary,
            "recorded_at": v2GateISO8601(receipt.recordedAt),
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

    private nonisolated static func v2GateISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
