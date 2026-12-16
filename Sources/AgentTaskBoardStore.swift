import Bonsplit
import Foundation

/// The local shared task board as written to disk between launches: what a person needs to
/// review it after a restart. Claim tokens, helper reports, host sessions and terminal output
/// are never part of it. This is the in-app `agent.task.*` board, not the Darky board.
struct AgentTaskBoardSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct Task: Codable, Equatable, Sendable {
        var id: UUID
        var workspaceId: UUID
        var host: String
        var task: String?
        var role: String?
        var state: AgentTaskState
        var placement: AgentTaskPlacement
        var dependsOn: [UUID]
        var startedAt: Date
        var updatedAt: Date
        var endedAt: Date?
        /// The terminal that held the claim of an unfinished task when the board was saved.
        var owner: UUID?
    }

    var version = Self.currentVersion
    var tasks: [Task]
}

/// Saves the board next to the session snapshot and restores it once at the next launch.
/// It follows the session snapshot's rules: an atomic write, an unchanged file is not
/// rewritten, a failed write is reported and leaves the last good file, and a file of another
/// version or shape is ignored.
@MainActor
enum AgentTaskBoardStore {
    /// 256 tasks with the longest allowed descriptions stay well under this.
    nonisolated static let maxFileBytes = 4 * 1024 * 1024

    /// Off under `PROGRAMA_DISABLE_SESSION_RESTORE=1` and in automated test hosts, as for the session.
    nonisolated static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["PROGRAMA_DISABLE_SESSION_RESTORE"] != "1"
            && !SessionRestorePolicy.isRunningUnderAutomatedTests(environment: environment)
    }

    /// `task-board-<bundle id>.json` beside `session-<bundle id>.json`, so tagged builds keep their own.
    nonisolated static func defaultFileURL(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        appSupportDirectory: URL? = nil
    ) -> URL? {
        guard let sessionURL = SessionPersistenceStore.defaultSnapshotFileURL(
            bundleIdentifier: bundleIdentifier, appSupportDirectory: appSupportDirectory
        ) else { return nil }
        let name = sessionURL.lastPathComponent.replacingOccurrences(of: "session-", with: "task-board-")
        return sessionURL.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false)
    }

    nonisolated static func load(fileURL: URL) -> AgentTaskBoardSnapshot? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? Int,
              size <= maxFileBytes,
              let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(AgentTaskBoardSnapshot.self, from: data),
              snapshot.version == AgentTaskBoardSnapshot.currentVersion else { return nil }
        return snapshot
    }

    @discardableResult
    nonisolated static func save(_ snapshot: AgentTaskBoardSnapshot, fileURL: URL) -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            guard data.count <= maxFileBytes else { return false }
            if (try? Data(contentsOf: fileURL)) == data { return true }
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            dilog("agent", "task board save failed error=\(error)")
            return false
        }
    }

    /// Restores the previous launch's board into `registry` once. Returns the restored tasks.
    @discardableResult
    static func restore(
        into registry: AgentSupervisionRegistry,
        fileURL: URL? = defaultFileURL(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [AgentTaskRecord] {
        guard isEnabled(environment: environment), !registry.hasRestoredBoard else { return [] }
        let snapshot = fileURL.flatMap(load(fileURL:)) ?? AgentTaskBoardSnapshot(tasks: [])
        return registry.restoreBoard(snapshot)
    }

    /// Saves the board only after this launch restored it, so an empty board never replaces
    /// the previous launch's file before that file was read.
    @discardableResult
    static func save(
        _ registry: AgentSupervisionRegistry,
        fileURL: URL? = defaultFileURL(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard isEnabled(environment: environment), registry.hasRestoredBoard, let fileURL else { return false }
        return save(registry.boardSnapshot(), fileURL: fileURL)
    }
}
