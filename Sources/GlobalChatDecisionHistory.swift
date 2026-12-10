import Foundation

/// Durable, thread-safe store of resolved Ultron decisions (prompts, cards, usage limits)
/// persisted atomically to `Application Support/programa[-<bundleID>]/ultron-decisions.json`.
final class GlobalChatDecisionHistoryStore: @unchecked Sendable {
    static let shared = GlobalChatDecisionHistoryStore()

    private let lock = NSLock()
    private let fileURL: URL
    private let maxEntries: Int
    private var entries: [GlobalChatResolvedDecision] = []

    init(fileURL: URL? = nil, maxEntries: Int = 100) {
        self.maxEntries = max(1, maxEntries)
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent(Self.bundleScopedDirectoryName(), isDirectory: true)
                .appendingPathComponent("ultron-decisions.json")
        }
        lock.lock()
        loadLocked()
        lock.unlock()
    }

    private static func bundleScopedDirectoryName() -> String {
        guard let bundleID = Bundle.main.bundleIdentifier,
              !bundleID.isEmpty,
              bundleID != "com.darkroom.programa" else {
            return "programa"
        }
        return "programa-\(bundleID)"
    }

    func record(_ decision: GlobalChatResolvedDecision) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.id == decision.id }
        entries.insert(decision, at: 0)
        entries.sort { $0.resolvedAt > $1.resolvedAt }
        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
        persistLocked()
    }

    func remove(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        let before = entries.count
        entries.removeAll { $0.id == id }
        if entries.count != before {
            persistLocked()
        }
    }

    func recent(limit: Int = 30) -> [GlobalChatResolvedDecision] {
        lock.lock()
        defer { lock.unlock() }
        guard limit > 0 else { return [] }
        return Array(entries.prefix(limit))
    }

    private func loadLocked() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([GlobalChatResolvedDecision].self, from: data) else { return }
        var seen = Set<UUID>()
        var unique: [GlobalChatResolvedDecision] = []
        for entry in decoded where seen.insert(entry.id).inserted {
            unique.append(entry)
        }
        unique.sort { $0.resolvedAt > $1.resolvedAt }
        entries = Array(unique.prefix(maxEntries))
    }

    private func persistLocked() {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(entries)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Non-fatal: decision history writes must never disrupt interactive prompt handling.
        }
    }
}
