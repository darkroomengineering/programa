import Foundation

/// One competing worktree/agent attempt belonging to a `RaceSession`.
nonisolated struct RaceAttempt: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let index: Int
    let branch: String
    let agent: String
    var workspaceID: String?
    var surfaceID: String?
    var worktreePath: String?

    init(
        id: String? = nil,
        index: Int,
        branch: String,
        agent: String,
        workspaceID: String? = nil,
        surfaceID: String? = nil,
        worktreePath: String? = nil
    ) {
        self.id = id ?? "\(index):\(branch)"
        self.index = index
        self.branch = branch
        self.agent = agent
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.worktreePath = worktreePath
    }
}

/// One `programa race` run persisted in `~/.config/programa/race-sessions.json` and shared
/// between the CLI and macOS app.
nonisolated struct RaceSession: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let prompt: String
    let baseRef: String
    let prefix: String
    let createdAt: Date
    var attempts: [RaceAttempt]
    var winnerBranch: String? = nil

    init(
        id: UUID = UUID(),
        prompt: String,
        baseRef: String,
        prefix: String,
        createdAt: Date = Date(),
        attempts: [RaceAttempt],
        winnerBranch: String? = nil
    ) {
        self.id = id
        self.prompt = prompt
        self.baseRef = baseRef
        self.prefix = prefix
        self.createdAt = createdAt
        self.attempts = attempts
        self.winnerBranch = winnerBranch
    }
}

/// Live comparison metrics probed from git + `UltronUsageLedger` for one `RaceAttempt`.
nonisolated struct RaceAttemptMetrics: Equatable, Identifiable, Sendable {
    var id: String { attempt.id }
    let attempt: RaceAttempt
    /// `"committed"`, `"in_progress"`, `"clean"`, or `"missing"`.
    let status: String
    let changedFiles: Int
    let insertions: Int
    let deletions: Int
    let commitCount: Int
    let turns: Int
    let totalTokens: Int
    let durationMs: Int
}

/// Atomic JSON persistence store for `programa race` sessions at `~/.config/programa/race-sessions.json`.
/// Reads fresh from disk under a lock so sessions launched by the `programa` CLI are immediately
/// visible in the macOS app.
final class RaceSessionStore: @unchecked Sendable {
    static let shared = RaceSessionStore()
    static let maxSessions = 50

    static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("programa", isDirectory: true)
            .appendingPathComponent("race-sessions.json")
    }

    private let lock = NSLock()
    private let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL
    }

    func save(_ session: RaceSession) {
        lock.lock()
        defer { lock.unlock() }
        var sessions = loadLocked()
        sessions.removeAll { $0.id == session.id }
        sessions.insert(session, at: 0)
        sessions.sort { $0.createdAt > $1.createdAt }
        if sessions.count > Self.maxSessions {
            sessions = Array(sessions.prefix(Self.maxSessions))
        }
        persistLocked(sessions)
    }

    func allSessions() -> [RaceSession] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked().sorted { $0.createdAt > $1.createdAt }
    }

    func latestSession() -> RaceSession? {
        allSessions().first
    }

    func session(id: UUID) -> RaceSession? {
        allSessions().first { $0.id == id }
    }

    func markWinner(sessionID: UUID, branch: String) {
        lock.lock()
        defer { lock.unlock() }
        var sessions = loadLocked()
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].winnerBranch = branch
        persistLocked(sessions)
    }

    func remove(sessionID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var sessions = loadLocked()
        let before = sessions.count
        sessions.removeAll { $0.id == sessionID }
        guard sessions.count != before else { return }
        persistLocked(sessions)
    }

    // MARK: - Live Metrics Probing (Off-Main Safe)

    private static let gitTimeout: TimeInterval = 5
    private static let gitStdoutLimit = 4 * 1024 * 1024
    private static let gitStderrLimit = 256 * 1024

    /// Probes git diff/commit stats on `attempt.worktreePath` relative to `baseRef` and joins
    /// workspace usage totals from `ledger`. Safe to call off the main thread; returns zeroed
    /// git metrics when the worktree path or git repository is unavailable.
    static func probeAttemptMetrics(
        _ attempt: RaceAttempt,
        baseRef: String,
        ledger: UltronUsageLedger = .shared
    ) -> RaceAttemptMetrics {
        let usageEntries = attempt.workspaceID.map { ledger.summary(forWorkspaceID: $0) } ?? []
        let turns = usageEntries.reduce(0) { $0 + $1.turns }
        let totalTokens = usageEntries.reduce(0) { $0 + $1.totalTokens }
        let durationMs = usageEntries.reduce(0) { $0 + $1.durationMs }

        guard let worktreePath = attempt.worktreePath,
              !worktreePath.isEmpty,
              FileManager.default.fileExists(atPath: worktreePath) else {
            return RaceAttemptMetrics(
                attempt: attempt,
                status: "missing",
                changedFiles: 0,
                insertions: 0,
                deletions: 0,
                commitCount: 0,
                turns: turns,
                totalTokens: totalTokens,
                durationMs: durationMs
            )
        }

        let effectiveBase = baseRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBase = effectiveBase.isEmpty ? "HEAD" : effectiveBase

        let commitCount: Int = {
            guard let raw = runGit(in: worktreePath, arguments: ["rev-list", "--count", "\(resolvedBase)..HEAD"]) else {
                return 0
            }
            return Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }()

        var diffStats = (files: 0, insertions: 0, deletions: 0)
        if let rawDiff = runGit(in: worktreePath, arguments: ["diff", "--numstat", "--no-ext-diff", "\(resolvedBase)...HEAD"]) {
            diffStats = parseNumstat(rawDiff)
        }

        var status: String
        if commitCount > 0 {
            status = "committed"
        } else if diffStats.files > 0 {
            status = "in_progress"
        } else if let rawWorking = runGit(in: worktreePath, arguments: ["diff", "--numstat", "--no-ext-diff", "HEAD"]) {
            let workingStats = parseNumstat(rawWorking)
            if workingStats.files > 0 {
                diffStats = workingStats
                status = "in_progress"
            } else {
                status = "clean"
            }
        } else {
            status = "clean"
        }

        return RaceAttemptMetrics(
            attempt: attempt,
            status: status,
            changedFiles: diffStats.files,
            insertions: diffStats.insertions,
            deletions: diffStats.deletions,
            commitCount: commitCount,
            turns: turns,
            totalTokens: totalTokens,
            durationMs: durationMs
        )
    }

    private static func runGit(in directory: String, arguments: [String]) -> String? {
        let result = CanonicalSubprocessRunner.runAutomaticGit(
            arguments: ["-c", "core.hooksPath=/dev/null", "-c", "core.quotePath=false"] + arguments,
            currentDirectory: directory,
            timeout: gitTimeout,
            stdoutLimit: gitStdoutLimit,
            stderrLimit: gitStderrLimit
        )
        guard result.exitStatus == 0, result.outcome == .exited else { return nil }
        return result.stdout ?? ""
    }

    private static func parseNumstat(_ raw: String) -> (files: Int, insertions: Int, deletions: Int) {
        var files = 0
        var insertions = 0
        var deletions = 0
        for line in raw.split(whereSeparator: \.isNewline) where !line.isEmpty {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, !parts[2].isEmpty else { continue }
            files += 1
            if let ins = Int(parts[0]) { insertions += ins }
            if let del = Int(parts[1]) { deletions += del }
        }
        return (files: files, insertions: insertions, deletions: deletions)
    }

    // MARK: - Persistence

    private func loadLocked() -> [RaceSession] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RaceSession].self, from: data)) ?? []
    }

    private func persistLocked(_ sessions: [RaceSession]) {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(sessions)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            // Non-fatal: race session persistence must not interrupt workspace actions.
        }
    }
}
