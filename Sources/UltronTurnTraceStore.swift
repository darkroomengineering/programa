import Foundation

/// One recorded agent turn trace linking usage/timing metrics with an optional git checkpoint.
nonisolated struct UltronTurnTrace: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let workspaceID: UUID
    let surfaceID: UUID
    let provider: String
    let model: String
    let startedAt: Date
    let endedAt: Date
    let durationMs: Int
    let inputTokens: Int
    let outputTokens: Int
    let cachedTokens: Int
    let checkpointRef: String?
    let changedFiles: Int?
    let insertions: Int?
    let deletions: Int?
    let summary: String?
    /// Expected values: `"completed"`, `"blocked"`, `"failed"`, `"reverted"`.
    let status: String
    var proofReceipts: [UltronProofReceipt]? = nil
    var proofVerdict: UltronProofVerdict? = nil

    var totalTokens: Int {
        inputTokens + outputTokens
    }

    var effectiveProofVerdict: UltronProofVerdict {
        if let receipts = proofReceipts, !receipts.isEmpty {
            return UltronProofReceipt.rollup(receipts)
        }
        if let verdict = proofVerdict {
            return verdict
        }
        return .cannotTell
    }

    init(
        id: UUID = UUID(),
        workspaceID: UUID,
        surfaceID: UUID,
        provider: String,
        model: String,
        startedAt: Date,
        endedAt: Date,
        durationMs: Int,
        inputTokens: Int,
        outputTokens: Int,
        cachedTokens: Int = 0,
        checkpointRef: String? = nil,
        changedFiles: Int? = nil,
        insertions: Int? = nil,
        deletions: Int? = nil,
        summary: String? = nil,
        status: String = "completed",
        proofReceipts: [UltronProofReceipt]? = nil,
        proofVerdict: UltronProofVerdict? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.provider = provider
        self.model = model
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationMs = max(0, durationMs)
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.cachedTokens = max(0, cachedTokens)
        self.checkpointRef = checkpointRef
        self.changedFiles = changedFiles
        self.insertions = insertions
        self.deletions = deletions
        self.summary = summary
        self.status = status
        self.proofReceipts = proofReceipts
        self.proofVerdict = proofVerdict
    }
}

/// Persistent bounded ring store of per-turn agent traces. Recording a trace also updates
/// `UltronUsageLedger` so workspace/model token and turn totals stay in sync.
final class UltronTurnTraceStore: @unchecked Sendable {
    static let shared = UltronTurnTraceStore()
    static let maxEntries = 200
    static let maxReceiptsPerTrace = 20

    private struct ActiveTurnKey: Hashable {
        let workspaceID: UUID
        let surfaceID: UUID
    }

    private struct ActiveTurnBuffer {
        let turnID: UUID
        let startedAt: Date
        var receipts: [UltronProofReceipt]
    }

    private let lock = NSLock()
    private let fileURL: URL
    private let maxEntries: Int
    private var entries: [UltronTurnTrace] = []
    private var activeTurns: [ActiveTurnKey: ActiveTurnBuffer] = [:]
    private var workspacePendingReceipts: [UUID: [UltronProofReceipt]] = [:]

    init(fileURL: URL? = nil, maxEntries: Int = UltronTurnTraceStore.maxEntries) {
        self.maxEntries = max(1, maxEntries)
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            let bundleDir: String
            if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty, bundleID != "com.darkroom.programa" {
                bundleDir = "programa-\(bundleID)"
            } else {
                bundleDir = "programa"
            }
            self.fileURL = appSupport
                .appendingPathComponent(bundleDir, isDirectory: true)
                .appendingPathComponent("ultron-turn-traces.json")
        }
        loadLocked()
    }

    /// Records a turn trace, trims to the bounded ring, persists atomically, and forwards token
    /// and duration totals into `ledger`.
    func record(_ trace: UltronTurnTrace, ledger: UltronUsageLedger = .shared) {
        let snapshot: [UltronTurnTrace]
        lock.lock()
        entries.append(trace)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        snapshot = entries
        persist(snapshot)
        lock.unlock()

        ledger.record(
            workspaceID: trace.workspaceID.uuidString,
            provider: trace.provider,
            model: trace.model,
            inputTokens: trace.inputTokens,
            outputTokens: trace.outputTokens,
            cachedTokens: trace.cachedTokens,
            durationMs: trace.durationMs,
            now: trace.endedAt
        )
    }

    /// Registers an active turn for `(workspaceID, surfaceID)` so mid-turn proof receipts buffer
    /// atomically without mutating any previously completed trace. Replaces any prior abandoned
    /// active turn for the same `(workspaceID, surfaceID)`.
    @discardableResult
    func beginActiveTurn(workspaceID: UUID, surfaceID: UUID, startedAt: Date = Date()) -> UUID {
        lock.lock()
        defer { lock.unlock() }
        let turnID = UUID()
        activeTurns[ActiveTurnKey(workspaceID: workspaceID, surfaceID: surfaceID)] = ActiveTurnBuffer(
            turnID: turnID,
            startedAt: startedAt,
            receipts: []
        )
        return turnID
    }

    /// Atomically drains pending receipts buffered for the active turn on
    /// `(trace.workspaceID, trace.surfaceID)` (plus any workspace-scoped pending receipts when
    /// this is the only active turn for `trace.workspaceID`), merges them onto `trace`, appends
    /// the completed trace, trims to the bounded ring, persists atomically, and forwards token
    /// and duration totals into `ledger`.
    func finishActiveTurnAndRecord(_ trace: UltronTurnTrace, ledger: UltronUsageLedger = .shared) {
        let recorded: UltronTurnTrace
        lock.lock()
        let key = ActiveTurnKey(workspaceID: trace.workspaceID, surfaceID: trace.surfaceID)
        let active = activeTurns.removeValue(forKey: key)
        let hasOtherActiveTurns = activeTurns.keys.contains { $0.workspaceID == trace.workspaceID }
        let workspaceReceipts = hasOtherActiveTurns
            ? []
            : (workspacePendingReceipts.removeValue(forKey: trace.workspaceID) ?? [])

        var merged = (active?.receipts ?? []) + workspaceReceipts + (trace.proofReceipts ?? [])
        if merged.count > Self.maxReceiptsPerTrace {
            merged.removeFirst(merged.count - Self.maxReceiptsPerTrace)
        }

        var updated = trace
        updated.proofReceipts = merged.isEmpty ? nil : merged
        updated.proofVerdict = merged.isEmpty
            ? (trace.proofVerdict ?? .cannotTell)
            : UltronProofReceipt.rollup(merged)
        recorded = updated

        entries.append(recorded)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        let snapshot = entries
        persist(snapshot)
        lock.unlock()

        ledger.record(
            workspaceID: recorded.workspaceID.uuidString,
            provider: recorded.provider,
            model: recorded.model,
            inputTokens: recorded.inputTokens,
            outputTokens: recorded.outputTokens,
            cachedTokens: recorded.cachedTokens,
            durationMs: recorded.durationMs,
            now: recorded.endedAt
        )
    }

    /// Attaches a structured proof receipt to a matching active turn or recorded trace (by
    /// `traceID` validated against `workspaceID` and optional `surfaceID`, or the active/latest
    /// trace for `(workspaceID, surfaceID)`). When `traceID` is nil and an active turn exists,
    /// buffers the receipt on that active turn without mutating any earlier completed trace.
    /// When `traceID` is nil and no active or recorded trace exists yet, creates a minimal
    /// completed trace carrying the receipt so receipts are never dropped.
    @discardableResult
    func attachProofReceipt(
        _ receipt: UltronProofReceipt,
        traceID: UUID? = nil,
        workspaceID: UUID,
        surfaceID: UUID? = nil
    ) -> UltronTurnTrace? {
        lock.lock()
        defer { lock.unlock() }

        let matchIndex: Int?
        if let traceID {
            if let activeKey = activeTurns.first(where: { key, buffer in
                buffer.turnID == traceID
                    && key.workspaceID == workspaceID
                    && (surfaceID == nil || key.surfaceID == surfaceID)
            })?.key, var buffer = activeTurns[activeKey] {
                buffer.receipts.append(receipt)
                if buffer.receipts.count > Self.maxReceiptsPerTrace {
                    buffer.receipts.removeFirst(buffer.receipts.count - Self.maxReceiptsPerTrace)
                }
                activeTurns[activeKey] = buffer
                return Self.activeTurnPreviewTrace(
                    key: activeKey,
                    buffer: buffer,
                    latestReceiptAt: receipt.recordedAt
                )
            }
            matchIndex = entries.lastIndex { trace in
                trace.id == traceID
                    && trace.workspaceID == workspaceID
                    && (surfaceID == nil || trace.surfaceID == surfaceID)
            }
        } else {
            if let surfaceID {
                let key = ActiveTurnKey(workspaceID: workspaceID, surfaceID: surfaceID)
                if var buffer = activeTurns[key] {
                    buffer.receipts.append(receipt)
                    if buffer.receipts.count > Self.maxReceiptsPerTrace {
                        buffer.receipts.removeFirst(buffer.receipts.count - Self.maxReceiptsPerTrace)
                    }
                    activeTurns[key] = buffer
                    return Self.activeTurnPreviewTrace(
                        key: key,
                        buffer: buffer,
                        latestReceiptAt: receipt.recordedAt
                    )
                }
            } else {
                let workspaceActiveKeys = activeTurns.keys.filter { $0.workspaceID == workspaceID }
                if workspaceActiveKeys.count == 1, let key = workspaceActiveKeys.first, var buffer = activeTurns[key] {
                    buffer.receipts.append(receipt)
                    if buffer.receipts.count > Self.maxReceiptsPerTrace {
                        buffer.receipts.removeFirst(buffer.receipts.count - Self.maxReceiptsPerTrace)
                    }
                    activeTurns[key] = buffer
                    return Self.activeTurnPreviewTrace(
                        key: key,
                        buffer: buffer,
                        latestReceiptAt: receipt.recordedAt
                    )
                } else if workspaceActiveKeys.count > 1 {
                    var pending = workspacePendingReceipts[workspaceID] ?? []
                    pending.append(receipt)
                    if pending.count > Self.maxReceiptsPerTrace {
                        pending.removeFirst(pending.count - Self.maxReceiptsPerTrace)
                    }
                    workspacePendingReceipts[workspaceID] = pending
                    return Self.workspacePendingPreviewTrace(
                        workspaceID: workspaceID,
                        receipts: pending,
                        latestReceiptAt: receipt.recordedAt
                    )
                }
            }

            matchIndex = entries.lastIndex { trace in
                trace.workspaceID == workspaceID && (surfaceID == nil || trace.surfaceID == surfaceID)
            }
        }

        if let index = matchIndex {
            var updated = entries[index]
            var receipts = updated.proofReceipts ?? []
            receipts.append(receipt)
            if receipts.count > Self.maxReceiptsPerTrace {
                receipts.removeFirst(receipts.count - Self.maxReceiptsPerTrace)
            }
            updated.proofReceipts = receipts
            updated.proofVerdict = UltronProofReceipt.rollup(receipts)
            entries[index] = updated
            persist(entries)
            return updated
        }

        guard traceID == nil else { return nil }

        let receipts = [receipt]
        let minimal = UltronTurnTrace(
            id: UUID(),
            workspaceID: workspaceID,
            surfaceID: surfaceID ?? workspaceID,
            provider: "agent",
            model: "",
            startedAt: receipt.recordedAt,
            endedAt: receipt.recordedAt,
            durationMs: 0,
            inputTokens: 0,
            outputTokens: 0,
            cachedTokens: 0,
            checkpointRef: nil,
            changedFiles: nil,
            insertions: nil,
            deletions: nil,
            summary: nil,
            status: "completed",
            proofReceipts: receipts,
            proofVerdict: UltronProofReceipt.rollup(receipts)
        )
        entries.append(minimal)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        persist(entries)
        return minimal
    }

    private static func activeTurnPreviewTrace(
        key: ActiveTurnKey,
        buffer: ActiveTurnBuffer,
        latestReceiptAt: Date
    ) -> UltronTurnTrace {
        let endedAt = max(buffer.startedAt, latestReceiptAt)
        return UltronTurnTrace(
            id: buffer.turnID,
            workspaceID: key.workspaceID,
            surfaceID: key.surfaceID,
            provider: "agent",
            model: "",
            startedAt: buffer.startedAt,
            endedAt: endedAt,
            durationMs: max(0, Int(endedAt.timeIntervalSince(buffer.startedAt) * 1000)),
            inputTokens: 0,
            outputTokens: 0,
            cachedTokens: 0,
            checkpointRef: nil,
            changedFiles: nil,
            insertions: nil,
            deletions: nil,
            summary: nil,
            status: "in_progress",
            proofReceipts: buffer.receipts,
            proofVerdict: UltronProofReceipt.rollup(buffer.receipts)
        )
    }

    private static func workspacePendingPreviewTrace(
        workspaceID: UUID,
        receipts: [UltronProofReceipt],
        latestReceiptAt: Date
    ) -> UltronTurnTrace {
        let startedAt = receipts.first?.recordedAt ?? latestReceiptAt
        let endedAt = max(startedAt, latestReceiptAt)
        return UltronTurnTrace(
            id: UUID(),
            workspaceID: workspaceID,
            surfaceID: workspaceID,
            provider: "agent",
            model: "",
            startedAt: startedAt,
            endedAt: endedAt,
            durationMs: max(0, Int(endedAt.timeIntervalSince(startedAt) * 1000)),
            inputTokens: 0,
            outputTokens: 0,
            cachedTokens: 0,
            checkpointRef: nil,
            changedFiles: nil,
            insertions: nil,
            deletions: nil,
            summary: nil,
            status: "in_progress",
            proofReceipts: receipts,
            proofVerdict: UltronProofReceipt.rollup(receipts)
        )
    }

    /// Returns the most recent trace for a workspace (and optional surface), or nil if none exists.
    func latestTrace(workspaceID: UUID, surfaceID: UUID? = nil) -> UltronTurnTrace? {
        lock.lock()
        defer { lock.unlock() }
        return entries.last { trace in
            trace.workspaceID == workspaceID && (surfaceID == nil || trace.surfaceID == surfaceID)
        }
    }

    /// Returns matching traces for a workspace (and optional surface), newest first.
    func traces(workspaceID: UUID, surfaceID: UUID? = nil, limit: Int = 40) -> [UltronTurnTrace] {
        guard limit > 0 else { return [] }
        lock.lock()
        let filtered = entries.reversed().filter { trace in
            trace.workspaceID == workspaceID && (surfaceID == nil || trace.surfaceID == surfaceID)
        }
        lock.unlock()
        return Array(filtered.prefix(limit))
    }

    /// Returns the most recent traces across all workspaces, newest first.
    func recent(limit: Int = 50) -> [UltronTurnTrace] {
        guard limit > 0 else { return [] }
        lock.lock()
        let newestFirst = Array(entries.reversed().prefix(limit))
        lock.unlock()
        return newestFirst
    }

    private func loadLocked() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([UltronTurnTrace].self, from: data) else { return }
        if decoded.count > maxEntries {
            entries = Array(decoded.suffix(maxEntries))
        } else {
            entries = decoded
        }
    }

    private func persist(_ snapshot: [UltronTurnTrace]) {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Non-fatal: trace writes must never disrupt agent turns.
        }
    }
}
