import Foundation

/// Aggregated usage metrics for one `(workspaceID, provider, model)` bucket.
nonisolated struct UltronUsageEntry: Codable, Equatable, Sendable {
    let workspaceID: String
    let provider: String
    let model: String
    var turns: Int
    var inputTokens: Int
    var outputTokens: Int
    var cachedTokens: Int
    var durationMs: Int
    var updatedAt: Date

    var totalTokens: Int {
        inputTokens + outputTokens
    }

    var cacheHitRatio: Double {
        let denom = inputTokens + cachedTokens
        guard denom > 0 else { return 0 }
        return Double(cachedTokens) / Double(denom)
    }
}

/// Lightweight persistent per-workspace/model usage ledger driving cost/turn breakdowns
/// in the sidebar and `programa race` comparisons.
final class UltronUsageLedger: @unchecked Sendable {
    static let shared = UltronUsageLedger()

    private struct BucketKey: Hashable {
        let workspaceID: String
        let provider: String
        let model: String
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var entries: [BucketKey: UltronUsageEntry] = [:]

    init(fileURL: URL? = nil) {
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
                .appendingPathComponent("ultron-usage-ledger.json")
        }
        loadLocked()
    }

    func record(
        workspaceID: String,
        provider: String,
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cachedTokens: Int = 0,
        durationMs: Int = 0,
        now: Date = Date()
    ) {
        let key = BucketKey(
            workspaceID: workspaceID.trimmingCharacters(in: .whitespacesAndNewlines),
            provider: provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        lock.lock()
        defer { lock.unlock() }
        var entry = entries[key] ?? UltronUsageEntry(
            workspaceID: key.workspaceID,
            provider: key.provider,
            model: key.model,
            turns: 0,
            inputTokens: 0,
            outputTokens: 0,
            cachedTokens: 0,
            durationMs: 0,
            updatedAt: now
        )
        entry.turns += 1
        entry.inputTokens += max(0, inputTokens)
        entry.outputTokens += max(0, outputTokens)
        entry.cachedTokens += max(0, cachedTokens)
        entry.durationMs += max(0, durationMs)
        entry.updatedAt = now
        entries[key] = entry
        let snapshot = Array(entries.values).sorted {
            if $0.workspaceID != $1.workspaceID { return $0.workspaceID < $1.workspaceID }
            if $0.provider != $1.provider { return $0.provider < $1.provider }
            return $0.model < $1.model
        }
        persist(snapshot)
    }

    func summary(forWorkspaceID workspaceID: String) -> [UltronUsageEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values
            .filter { $0.workspaceID == workspaceID }
            .sorted { ($0.provider, $0.model) < ($1.provider, $1.model) }
    }

    func allSummaries() -> [UltronUsageEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.sorted {
            if $0.workspaceID != $1.workspaceID { return $0.workspaceID < $1.workspaceID }
            if $0.provider != $1.provider { return $0.provider < $1.provider }
            return $0.model < $1.model
        }
    }

    private func loadLocked() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([UltronUsageEntry].self, from: data) else { return }
        for entry in decoded {
            let key = BucketKey(workspaceID: entry.workspaceID, provider: entry.provider, model: entry.model)
            entries[key] = entry
        }
    }

    private func persist(_ snapshot: [UltronUsageEntry]) {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Non-fatal: usage ledger writes must never disrupt agent turns.
        }
    }
}
