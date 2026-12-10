import Foundation

/// Compact per-workspace status entry written into `ultron-state.json` so sidebar pills,
/// mobile live cards, and Ultron turns can read current state without scraping transcripts.
nonisolated struct UltronWorkspaceStateSummary: Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let state: String
    let planSummary: String?
    let activeSeat: String?
}

/// Single compact JSON snapshot of what Ultron and all workspaces are doing right now.
nonisolated struct UltronStateSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let updatedAt: String
    let digest: GlobalChatDigest
    let workspaces: [UltronWorkspaceStateSummary]
}

nonisolated enum UltronStateSnapshotBuilder {
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Computes a structured live digest (`{headline, needsYou, inProgress, done}`) rolled up
    /// across all open workspaces.
    static func digest(from workspaces: [GlobalChatWorkspace]) -> GlobalChatDigest {
        var needsYouItems: [String] = []
        var inProgressItems: [String] = []
        var doneCount = 0
        var needsYouEntries: [GlobalChatDigestEntry] = []
        var inProgressEntries: [GlobalChatDigestEntry] = []
        var doneEntries: [GlobalChatDigestEntry] = []

        for workspace in workspaces {
            let waitingSurface = workspace.surfaces.first { $0.prompt != nil || $0.activity == .blocked }
            let workingSurface = workspace.surfaces.first { $0.activity == .working }
            if let waitingSurface {
                needsYouItems.append(workspace.title)
                if needsYouEntries.count < 8 {
                    let promptDetail = waitingSurface.prompt.flatMap { singleLineDetail($0.text) }
                    let fallbackDetail = singleLineDetail(waitingSurface.title)
                    needsYouEntries.append(GlobalChatDigestEntry(
                        id: "needs-you:\(workspace.id.uuidString):\(waitingSurface.id.uuidString)",
                        workspaceID: workspace.id,
                        surfaceID: waitingSurface.id,
                        title: workspace.title,
                        detail: promptDetail ?? fallbackDetail,
                        seatName: waitingSurface.seatName
                    ))
                }
            } else if let workingSurface {
                inProgressItems.append(workspace.title)
                if inProgressEntries.count < 8 {
                    inProgressEntries.append(GlobalChatDigestEntry(
                        id: "in-progress:\(workspace.id.uuidString):\(workingSurface.id.uuidString)",
                        workspaceID: workspace.id,
                        surfaceID: workingSurface.id,
                        title: workspace.title,
                        detail: singleLineDetail(workingSurface.title),
                        seatName: workingSurface.seatName
                    ))
                }
            } else if let pr = workspace.readyPullRequest {
                doneCount += 1
                if doneEntries.count < 8 {
                    let surface = pr.surfaceID.flatMap { surfaceID in
                        workspace.surfaces.first { $0.id == surfaceID }
                    }
                    doneEntries.append(GlobalChatDigestEntry(
                        id: "done:\(workspace.id.uuidString):pr-\(pr.number)",
                        workspaceID: workspace.id,
                        surfaceID: pr.surfaceID,
                        title: workspace.title,
                        detail: "\(pr.label) #\(pr.number)",
                        seatName: surface?.seatName
                    ))
                }
            }
        }

        let headline = Self.headline(
            needsYou: needsYouItems.count,
            inProgress: inProgressItems.count,
            done: doneCount,
            totalWorkspaces: workspaces.count
        )

        return GlobalChatDigest(
            headline: headline,
            needsYou: needsYouItems.count,
            inProgress: inProgressItems.count,
            done: doneCount,
            needsYouItems: Array(needsYouItems.prefix(6)),
            inProgressItems: Array(inProgressItems.prefix(6)),
            needsYouEntries: needsYouEntries,
            inProgressEntries: inProgressEntries,
            doneEntries: doneEntries
        )
    }

    /// Renders a concise human-readable digest reply for fast-path `/digest` and `/status` queries.
    static func formattedSummary(from digest: GlobalChatDigest) -> String {
        var sections: [String] = [digest.headline]

        if let entries = digest.needsYouEntries, !entries.isEmpty {
            let header = String(localized: "global.digest.section.needsYou", defaultValue: "Needs you:")
            let lines = entries.map(formatEntry)
            sections.append(([header] + lines).joined(separator: "\n"))
        } else if !digest.needsYouItems.isEmpty {
            let header = String(localized: "global.digest.section.needsYou", defaultValue: "Needs you:")
            let lines = digest.needsYouItems.map { "- \($0)" }
            sections.append(([header] + lines).joined(separator: "\n"))
        }

        if let entries = digest.inProgressEntries, !entries.isEmpty {
            let header = String(localized: "global.digest.section.inProgress", defaultValue: "In progress:")
            let lines = entries.map(formatEntry)
            sections.append(([header] + lines).joined(separator: "\n"))
        } else if !digest.inProgressItems.isEmpty {
            let header = String(localized: "global.digest.section.inProgress", defaultValue: "In progress:")
            let lines = digest.inProgressItems.map { "- \($0)" }
            sections.append(([header] + lines).joined(separator: "\n"))
        }

        if let entries = digest.doneEntries, !entries.isEmpty {
            let header = String(localized: "global.digest.section.done", defaultValue: "Ready:")
            let lines = entries.map(formatEntry)
            sections.append(([header] + lines).joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    private static func formatEntry(_ entry: GlobalChatDigestEntry) -> String {
        var label = entry.title
        if let seat = entry.seatName?.trimmingCharacters(in: .whitespacesAndNewlines), !seat.isEmpty {
            label += " (\(seat))"
        }
        if let detail = entry.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            return "- \(label): \(detail)"
        }
        return "- \(label)"
    }

    private static func singleLineDetail(_ raw: String) -> String? {
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= 160 { return collapsed }
        return String(collapsed.prefix(159)) + "…"
    }

    static func build(from workspaces: [GlobalChatWorkspace], now: Date = Date()) -> UltronStateSnapshot {
        let summaries = workspaces.map { workspace -> UltronWorkspaceStateSummary in
            let waitingSurface = workspace.surfaces.first { $0.prompt != nil || $0.activity == .blocked }
            let workingSurface = workspace.surfaces.first { $0.activity == .working }
            let state: String
            let activeSeat: String?
            let planSummary: String?
            if let waitingSurface {
                state = "waiting_for_human"
                activeSeat = waitingSurface.seatName ?? waitingSurface.provider?.rawValue ?? waitingSurface.title
                planSummary = waitingSurface.prompt?.text
            } else if let workingSurface {
                state = "working"
                activeSeat = workingSurface.provider?.rawValue ?? workingSurface.title
                planSummary = workingSurface.title
            } else if let pr = workspace.readyPullRequest {
                state = "done"
                activeSeat = nil
                planSummary = "\(pr.label) #\(pr.number)"
            } else {
                state = "idle"
                activeSeat = workspace.surfaces.first?.provider?.rawValue
                planSummary = nil
            }
            return UltronWorkspaceStateSummary(
                id: workspace.id,
                title: workspace.title,
                state: state,
                planSummary: planSummary,
                activeSeat: activeSeat
            )
        }

        return UltronStateSnapshot(
            version: UltronStateSnapshot.currentVersion,
            updatedAt: timestampFormatter.string(from: now),
            digest: digest(from: workspaces),
            workspaces: summaries
        )
    }

    private static func headline(needsYou: Int, inProgress: Int, done: Int, totalWorkspaces: Int) -> String {
        var parts: [String] = []
        if needsYou > 0 { parts.append("\(needsYou) need you") }
        if inProgress > 0 { parts.append("\(inProgress) working") }
        if done > 0 { parts.append("\(done) ready") }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        return totalWorkspaces == 0 ? "No workspaces open" : "All \(totalWorkspaces) workspaces idle"
    }
}

/// Atomically persists the latest `UltronStateSnapshot` on change without churning disk on idle polls.
final class UltronStateSnapshotStore: @unchecked Sendable {
    static let shared = UltronStateSnapshotStore()

    private let lock = NSLock()
    private let fileURL: URL
    private var lastPersistedDigest: GlobalChatDigest?
    private var lastPersistedWorkspaces: [UltronWorkspaceStateSummary]?

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            let bundleDir = Self.bundleScopedDirectoryName()
            self.fileURL = appSupport
                .appendingPathComponent(bundleDir, isDirectory: true)
                .appendingPathComponent("ultron-state.json")
        }
    }

    private static func bundleScopedDirectoryName() -> String {
        guard let bundleID = Bundle.main.bundleIdentifier,
              !bundleID.isEmpty,
              bundleID != "com.darkroom.programa" else {
            return "programa"
        }
        return "programa-\(bundleID)"
    }

    @discardableResult
    func persistIfChanged(_ snapshot: UltronStateSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if lastPersistedDigest == snapshot.digest && lastPersistedWorkspaces == snapshot.workspaces {
            return false
        }

        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
            lastPersistedDigest = snapshot.digest
            lastPersistedWorkspaces = snapshot.workspaces
            return true
        } catch {
            return false
        }
    }

    func readSnapshot() -> UltronStateSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(UltronStateSnapshot.self, from: data)
    }
}
