import Foundation

/// Pinned snapshot of previewed storage targets so `storage.clean` with `snapshot_id`
/// never silently mutates worktrees or caches that shifted after `storage.scan`.
nonisolated struct PinnedStorageSnapshot: Equatable, Sendable {
    let id: String
    let worktreePaths: Set<String>
    /// Maps each previewed cache item ID to its scanned path (or `nil` when pathless) so
    /// a cache whose location shifted between scan and clean is never silently deleted.
    let cacheItemPaths: [String: String?]
    let createdAt: Date

    func matchesCacheItem(id: String, path: String?) -> Bool {
        guard let pinnedPath = cacheItemPaths[id] else { return false }
        return pinnedPath == path
    }
}

/// Bounded LRU pin store for snapshot-pinned drill-downs (`storage.scan` -> `storage.clean`,
/// review, and race panels). Evicted or expired IDs resolve to `nil` so callers fail loudly
/// with `snapshot_expired`.
final class SnapshotPinStore: @unchecked Sendable {
    static let shared = SnapshotPinStore()

    private let lock = NSLock()
    private let maxEntries: Int
    private let ttl: TimeInterval
    private var entries: [String: PinnedStorageSnapshot] = [:]
    private var insertionOrder: [String] = []

    init(maxEntries: Int = 32, ttl: TimeInterval = 600) {
        self.maxEntries = max(1, maxEntries)
        self.ttl = max(1, ttl)
    }

    func pin(
        worktreePaths: Set<String>,
        cacheItemPaths: [String: String?],
        now: Date = Date()
    ) -> String {
        let id = "snap_\(UUID().uuidString.lowercased())"
        let record = PinnedStorageSnapshot(
            id: id,
            worktreePaths: worktreePaths,
            cacheItemPaths: cacheItemPaths,
            createdAt: now
        )
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        entries[id] = record
        insertionOrder.append(id)
        while insertionOrder.count > maxEntries {
            let evicted = insertionOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        return id
    }

    func resolve(_ id: String, now: Date = Date()) -> PinnedStorageSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked(now: now)
        return entries[id]
    }

    private func pruneExpiredLocked(now: Date) {
        let expired = entries.values
            .filter { now.timeIntervalSince($0.createdAt) > ttl }
            .map(\.id)
        guard !expired.isEmpty else { return }
        let expiredSet = Set(expired)
        for id in expiredSet {
            entries.removeValue(forKey: id)
        }
        insertionOrder.removeAll { expiredSet.contains($0) }
    }
}
