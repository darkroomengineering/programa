import AppKit
import Combine
import Foundation

/// On-disk envelope for a user-saved named workspace session under
/// `~/Library/Application Support/programa/named-sessions/<name>.json`.
/// Reuses `SessionWindowSnapshot` from `SessionPersistence.swift` so titles,
/// working directories, git branches, pinned state, split layout, and worktree
/// relationships follow the same encoding and restore pipeline as session history.
struct NamedWorkspaceSession: Codable, Sendable {
    var schemaVersion: Int
    var name: String
    var savedAt: Date
    var window: SessionWindowSnapshot
}

/// Lightweight summary used by the Command Palette pickers.
struct NamedWorkspaceSessionSummary: Identifiable, Hashable, Sendable {
    var name: String
    var savedAt: Date
    var workspaceCount: Int

    var id: String { name }
}

enum NamedWorkspaceSessionStoreError: Error, CustomStringConvertible {
    case invalidName
    case alreadyExists
    case notFound
    case noWorkspaces

    var description: String {
        switch self {
        case .invalidName:
            return String(
                localized: "namedSession.error.invalidName",
                defaultValue: "Session name must be non-empty and must not contain '/'."
            )
        case .alreadyExists:
            return String(
                localized: "namedSession.error.alreadyExists",
                defaultValue: "A named session with this name already exists."
            )
        case .notFound:
            return String(
                localized: "namedSession.error.notFound",
                defaultValue: "No saved session with this name."
            )
        case .noWorkspaces:
            return String(
                localized: "namedSession.error.noWorkspaces",
                defaultValue: "No workspaces to save in this window."
            )
        }
    }
}

@MainActor
final class NamedWorkspaceSessionStore: ObservableObject {
    static let shared = NamedWorkspaceSessionStore()

    @Published private(set) var summaries: [NamedWorkspaceSessionSummary] = []

    static let defaultDirectoryURL: URL = {
        if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            return appSupport
                .appendingPathComponent("programa", isDirectory: true)
                .appendingPathComponent("named-sessions", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/programa/named-sessions", isDirectory: true)
    }()

    private let watchQueue = DispatchQueue(label: "com.programa.named-session-store-watch")
    private let fileWatcher: FileWatcher
    private let directoryURL: URL

    init(directoryURL: URL? = nil, startWatching: Bool = true) {
        self.directoryURL = directoryURL ?? Self.defaultDirectoryURL
        fileWatcher = FileWatcher(queue: watchQueue)
        reload()
        if startWatching {
            self.startWatching()
        }
    }

    deinit {
        fileWatcher.stop()
    }

    // MARK: - Public API

    func list() -> [NamedWorkspaceSessionSummary] {
        summaries
    }

    func exists(name: String) -> Bool {
        guard Self.isValidName(name) else { return false }
        return FileManager.default.fileExists(atPath: filePath(for: name))
    }

    func load(name: String) -> NamedWorkspaceSession? {
        guard Self.isValidName(name) else { return nil }
        let url = URL(fileURLWithPath: filePath(for: name))
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var session = try? decoder.decode(NamedWorkspaceSession.self, from: data),
              session.schemaVersion == SessionSnapshotSchema.currentVersion,
              !session.window.tabManager.workspaces.isEmpty else {
            return nil
        }
        session.name = name
        return session
    }

    @discardableResult
    func save(name: String, window: SessionWindowSnapshot, force: Bool) throws -> String {
        guard Self.isValidName(name) else { throw NamedWorkspaceSessionStoreError.invalidName }
        guard !window.tabManager.workspaces.isEmpty else {
            throw NamedWorkspaceSessionStoreError.noWorkspaces
        }
        let path = filePath(for: name)
        if !force, FileManager.default.fileExists(atPath: path) {
            throw NamedWorkspaceSessionStoreError.alreadyExists
        }

        let sanitizedWindow = Self.sanitizedWindowSnapshot(window)
        let session = NamedWorkspaceSession(
            schemaVersion: SessionSnapshotSchema.currentVersion,
            name: name,
            savedAt: Date(),
            window: sanitizedWindow
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(session)

        try ensureDirectoryExists()
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        reload()
        return path
    }

    func remove(name: String) throws {
        guard Self.isValidName(name) else { throw NamedWorkspaceSessionStoreError.invalidName }
        let path = filePath(for: name)
        guard FileManager.default.fileExists(atPath: path) else {
            throw NamedWorkspaceSessionStoreError.notFound
        }
        try FileManager.default.removeItem(atPath: path)
        reload()
    }

    static func captureWindowSnapshot(
        tabManager: TabManager,
        sidebarState: SidebarState,
        window: NSWindow?
    ) -> SessionWindowSnapshot {
        let tabSnapshot = tabManager.sessionSnapshot(includeScrollback: false)
        let sidebarSnapshot = SessionSidebarSnapshot(
            isVisible: sidebarState.isVisible,
            selection: .tabs,
            width: SessionPersistencePolicy.sanitizedSidebarWidth(Double(sidebarState.persistedWidth))
        )
        return SessionWindowSnapshot(
            frame: window.map { SessionRectSnapshot($0.frame) },
            display: nil,
            tabManager: tabSnapshot,
            sidebar: sidebarSnapshot
        )
    }

    nonisolated static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return false }
        return !trimmed.contains("/") && !name.contains("\0")
    }

    /// Strips runtime-only shell reattach and scrollback fields so restoring a named
    /// session opens clean shells in the saved directories and split layouts.
    static func sanitizedWindowSnapshot(_ window: SessionWindowSnapshot) -> SessionWindowSnapshot {
        var sanitized = window
        for workspaceIndex in sanitized.tabManager.workspaces.indices {
            for panelIndex in sanitized.tabManager.workspaces[workspaceIndex].panels.indices {
                sanitized.tabManager.workspaces[workspaceIndex].panels[panelIndex].reattachedShellIds = nil
                sanitized.tabManager.workspaces[workspaceIndex].panels[panelIndex].trustOriginSurfaceId = nil
                sanitized.tabManager.workspaces[workspaceIndex].panels[panelIndex].agentResume = nil
                sanitized.tabManager.workspaces[workspaceIndex].panels[panelIndex].agentWasRunning = false
                sanitized.tabManager.workspaces[workspaceIndex].panels[panelIndex].terminal?.scrollback = nil
                sanitized.tabManager.workspaces[workspaceIndex].panels[panelIndex].terminal?.programStatusTokenDigest = nil
            }
        }
        return sanitized
    }

    // MARK: - Internals

    private func filePath(for name: String) -> String {
        (directoryURL.path as NSString).appendingPathComponent("\(name).json")
    }

    private func ensureDirectoryExists() throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    private func reload() {
        let dirURL = directoryURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fileManager = FileManager.default
            guard let fileNames = try? fileManager.contentsOfDirectory(atPath: dirURL.path) else {
                DispatchQueue.main.async {
                    self?.summaries = []
                }
                return
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var loaded: [NamedWorkspaceSessionSummary] = []
            for fileName in fileNames where fileName.hasSuffix(".json") {
                let name = String(fileName.dropLast(".json".count))
                guard Self.isValidName(name) else { continue }
                let path = (dirURL.path as NSString).appendingPathComponent("\(name).json")
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                      let session = try? decoder.decode(NamedWorkspaceSession.self, from: data) else { continue }
                loaded.append(
                    NamedWorkspaceSessionSummary(
                        name: session.name,
                        savedAt: session.savedAt,
                        workspaceCount: session.window.tabManager.workspaces.count
                    )
                )
            }
            let sorted = loaded.sorted { lhs, rhs in
                if lhs.savedAt != rhs.savedAt {
                    return lhs.savedAt > rhs.savedAt
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            DispatchQueue.main.async {
                self?.summaries = sorted
            }
        }
    }

    private func startWatching() {
        try? ensureDirectoryExists()
        _ = fileWatcher.start(
            path: directoryURL.path,
            eventMask: [.write, .delete, .rename, .extend]
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.reload()
            }
        }
    }
}
