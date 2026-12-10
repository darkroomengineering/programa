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

    private let lock = NSLock()
    private let fileURL: URL
    private let maxEntries: Int
    private var entries: [UltronTurnTrace] = []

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

    /// Attaches a structured proof receipt to a matching trace (by `traceID`, or the latest trace
    /// for `(workspaceID, surfaceID)`). When `traceID` is nil and no trace exists yet for the
    /// workspace/surface, creates a minimal completed trace carrying the receipt so receipts
    /// recorded before a turn ends are never dropped.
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
            matchIndex = entries.lastIndex { $0.id == traceID }
        } else {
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

    /// Returns the most recent trace for a workspace (and optional surface), or nil if none exists.
    func latestTrace(workspaceID: UUID, surfaceID: UUID? = nil) -> UltronTurnTrace? {
        lock.lock()
        defer { lock.unlock() }
        return entries.last { trace in
            trace.workspaceID == workspaceID && (surfaceID == nil || trace.surfaceID == surfaceID)
        }
    }

    /// Extracts proof receipts recorded during an in-flight turn (`recordedAt >= startedAt`) so
    /// `finishTurnCheckpoint` can carry them onto the completed turn trace without leaving a
    /// duplicate synthetic placeholder trace behind.
    func takeInFlightProofReceipts(
        workspaceID: UUID,
        surfaceID: UUID,
        since startedAt: Date
    ) -> [UltronProofReceipt] {
        lock.lock()
        defer { lock.unlock() }

        let surfaceIndex = entries.lastIndex { $0.workspaceID == workspaceID && $0.surfaceID == surfaceID }
        let targetIndex: Int?
        if let surfaceIndex,
           entries[surfaceIndex].proofReceipts?.contains(where: { $0.recordedAt >= startedAt }) == true {
            targetIndex = surfaceIndex
        } else {
            targetIndex = entries.lastIndex { trace in
                trace.workspaceID == workspaceID
                    && trace.surfaceID == workspaceID
                    && Self.isSyntheticProofTrace(trace)
                    && trace.proofReceipts?.contains(where: { $0.recordedAt >= startedAt }) == true
            }
        }

        guard let index = targetIndex,
              let allReceipts = entries[index].proofReceipts,
              !allReceipts.isEmpty else {
            return []
        }

        let inFlight = allReceipts.filter { $0.recordedAt >= startedAt }
        guard !inFlight.isEmpty else { return [] }
        let earlier = allReceipts.filter { $0.recordedAt < startedAt }

        if earlier.isEmpty && Self.isSyntheticProofTrace(entries[index]) && entries[index].startedAt >= startedAt {
            entries.remove(at: index)
        } else {
            var updated = entries[index]
            updated.proofReceipts = earlier.isEmpty ? nil : earlier
            updated.proofVerdict = earlier.isEmpty ? .cannotTell : UltronProofReceipt.rollup(earlier)
            entries[index] = updated
        }
        persist(entries)
        return inFlight
    }

    private static func isSyntheticProofTrace(_ trace: UltronTurnTrace) -> Bool {
        trace.checkpointRef == nil
            && trace.durationMs == 0
            && trace.inputTokens == 0
            && trace.outputTokens == 0
            && trace.summary == nil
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
