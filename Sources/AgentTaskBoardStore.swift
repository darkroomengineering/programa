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
        /// `referenceID` of every workspace the task belonged to, which outlives a restart, so a
        /// workspace made private later still keeps the task off disk.
        var workspaceReferences: [UUID]
        var startedAt: Date
        var updatedAt: Date
        var endedAt: Date?
        /// The terminal that held the claim of an unfinished task when the board was saved.
        var owner: UUID?
    }

    var version = Self.currentVersion
    var tasks: [Task]
}

/// Whether this launch read the saved board, and so may write it.
enum AgentTaskBoardRestore: Equatable, Sendable {
    /// Not read yet: a save now would replace the previous launch's board unread.
    case pending
    /// Read, or there was none: saves keep the file current.
    case restored
    /// A saved board exists but could not be read, for example one written by a newer build.
    /// It is left untouched until a launch can read it.
    case keptUnreadable
}

/// What is on disk at the board's path.
enum AgentTaskBoardFile: Equatable, Sendable {
    case missing
    case loaded(AgentTaskBoardSnapshot)
    case unreadable
}

/// Saves the board next to the session snapshot and restores it once at the next launch.
/// It follows the session snapshot's rules: an atomic write, an unchanged file is not
/// rewritten, and a failed write is reported and leaves the last good file. A file of another
/// version or shape is not restored and is never overwritten by the same launch.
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

    nonisolated static func read(fileURL: URL) -> AgentTaskBoardFile {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        } catch {
            // Only a confirmed absence lets this launch start a new file.
            return (error as? CocoaError)?.code == .fileReadNoSuchFile ? .missing : .unreadable
        }
        guard let size = attributes[.size] as? Int,
              size <= maxFileBytes,
              let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(AgentTaskBoardSnapshot.self, from: data),
              snapshot.version == AgentTaskBoardSnapshot.currentVersion,
              // A task's privacy cannot be checked without the workspace it was published in.
              !snapshot.tasks.contains(where: \.workspaceReferences.isEmpty) else { return .unreadable }
        return .loaded(snapshot)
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
        guard isEnabled(environment: environment), registry.boardRestore == .pending else { return [] }
        switch fileURL.map(read(fileURL:)) ?? .missing {
        case .missing:
            return registry.restoreBoard(AgentTaskBoardSnapshot(tasks: []))
        case .loaded(let snapshot):
            return registry.restoreBoard(snapshot)
        case .unreadable:
            dilog("agent", "task board file unreadable; keeping it and not saving this launch")
            return registry.restoreBoard(nil)
        }
    }

    /// Saves the board only after this launch read the file, so an empty board never replaces a
    /// board that was not read yet or could not be read.
    @discardableResult
    static func save(
        _ registry: AgentSupervisionRegistry,
        fileURL: URL? = defaultFileURL(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard isEnabled(environment: environment), registry.boardRestore == .restored, let fileURL else { return false }
        return save(registry.boardSnapshot(), fileURL: fileURL)
    }

    /// Takes private tasks off disk now, after a workspace turned private or a task was claimed
    /// into one. A launch that read the file rewrites it from the board; any other launch filters
    /// the file where it lies, and removes a file it cannot read. If the rewrite fails the file is
    /// removed; the next session save writes the board again. False when a private task may remain.
    @discardableResult
    static func purgePrivate(
        _ registry: AgentSupervisionRegistry,
        fileURL: URL? = defaultFileURL(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isReferencePrivate: ((UUID) -> Bool)? = nil
    ) -> Bool {
        let isReferencePrivate = isReferencePrivate ?? { GlobalWorkspaceAccess.shared.isPrivate(reference: $0) }
        guard let fileURL, !SessionRestorePolicy.isRunningUnderAutomatedTests(environment: environment) else { return true }
        if isEnabled(environment: environment), registry.boardRestore == .restored {
            return save(registry.boardSnapshot(), fileURL: fileURL) || remove(fileURL)
        }
        switch read(fileURL: fileURL) {
        case .missing:
            return true
        case .loaded(let snapshot):
            var kept = snapshot
            // This launch may have claimed a saved task into a private workspace.
            kept.tasks.removeAll { registry.isPrivateTask($0.id) || $0.workspaceReferences.contains(where: isReferencePrivate) }
            return kept == snapshot || save(kept, fileURL: fileURL) || remove(fileURL)
        case .unreadable:
            // It may hold the workspace's tasks and cannot be filtered.
            return remove(fileURL)
        }
    }

    /// Unlinks the board file or a link in its place. Anything else at the path, such as a folder,
    /// is not the board's to delete, so the purge reports failure instead.
    private static func remove(_ fileURL: URL) -> Bool {
        var info = stat()
        if lstat(fileURL.path, &info) != 0 {
            let code = errno
            if code == ENOENT { return true }
            dilog("agent", "task board purge failed errno=\(code)")
            return false
        }
        let type = info.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFLNK else {
            dilog("agent", "task board purge skipped a non-file at the board path")
            return false
        }
        // `unlink` refuses a folder at deletion time, so a folder swapped in after the check is
        // never removed.
        if unlink(fileURL.path) == 0 { return true }
        let code = errno
        if code == ENOENT { return true }
        dilog("agent", "task board purge failed errno=\(code)")
        return false
    }
}
