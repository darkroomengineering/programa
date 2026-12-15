import AppKit
import AppIntents
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

// MARK: - App Entity

/// A live Programa workspace exposed to Shortcuts, Spotlight, and Apple Intelligence.
struct WorkspaceAppEntity: AppEntity, Identifiable, Sendable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Workspace")
    static let defaultQuery = WorkspaceAppEntityQuery()

    let id: UUID
    let title: String
    let directory: String
    let branch: String?

    var displayRepresentation: DisplayRepresentation {
        let subtitleText: String
        if let branch, !branch.isEmpty {
            subtitleText = "\(branch) — \(directory)"
        } else {
            subtitleText = directory
        }
        return DisplayRepresentation(
            title: LocalizedStringResource(stringLiteral: title),
            subtitle: LocalizedStringResource(stringLiteral: subtitleText),
            image: .init(systemName: "terminal")
        )
    }
}

struct WorkspaceAppEntityQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [WorkspaceAppEntity] {
        let wanted = Set(identifiers)
        return await Self.allOpenEntities().filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [WorkspaceAppEntity] {
        let needle = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await Self.allOpenEntities()
        guard !needle.isEmpty else { return all }
        return all.filter { entity in
            entity.title.lowercased().contains(needle)
                || entity.directory.lowercased().contains(needle)
                || (entity.branch?.lowercased().contains(needle) ?? false)
        }
    }

    func suggestedEntities() async throws -> [WorkspaceAppEntity] {
        await Self.allOpenEntities()
    }

    @MainActor
    static func allOpenEntities() -> [WorkspaceAppEntity] {
        guard let delegate = AppDelegate.shared else { return [] }
        var seen = Set<UUID>()
        var entities: [WorkspaceAppEntity] = []
        for state in delegate.scriptableMainWindows() {
            for workspace in state.tabManager.tabs where seen.insert(workspace.id).inserted {
                entities.append(WorkspaceAppEntity(
                    id: workspace.id,
                    title: workspace.title,
                    directory: workspace.currentDirectory,
                    branch: workspace.gitBranch?.branch
                ))
            }
        }
        return entities
    }
}

// MARK: - App Intents

enum ProgramaIntentError: Error, CustomLocalizedStringResourceConvertible {
    case workspaceUnavailable
    case directoryNotFound(String)
    case unableToCreateWorkspace

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .workspaceUnavailable:
            return LocalizedStringResource("This workspace is no longer open in Programa.")
        case .directoryNotFound(let path):
            return LocalizedStringResource("Directory not found: \(path)")
        case .unableToCreateWorkspace:
            return LocalizedStringResource("Programa could not create a workspace right now.")
        }
    }
}

struct OpenWorkspaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Workspace"
    static let description = IntentDescription("Focuses an open workspace in Programa.")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Workspace")
    var workspace: WorkspaceAppEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let delegate = AppDelegate.shared,
              delegate.focusWorkspaceFromDiscovery(id: workspace.id) else {
            WorkspaceSpotlightIndexer.shared.remove(workspaceID: workspace.id)
            throw ProgramaIntentError.workspaceUnavailable
        }
        return .result()
    }
}

struct CreateWorkspaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Create Workspace"
    static let description = IntentDescription("Opens a new workspace in Programa, optionally in a specific directory.")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Directory", description: "Optional folder path for the new workspace.")
    var directory: String?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<WorkspaceAppEntity> {
        guard let delegate = AppDelegate.shared else {
            throw ProgramaIntentError.unableToCreateWorkspace
        }

        let resolvedDirectory: String?
        if let raw = directory?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                throw ProgramaIntentError.directoryNotFound(raw)
            }
            resolvedDirectory = expanded
        } else {
            resolvedDirectory = nil
        }

        guard let entity = delegate.createWorkspaceFromIntent(directory: resolvedDirectory) else {
            throw ProgramaIntentError.unableToCreateWorkspace
        }
        return .result(value: entity)
    }
}

struct ListWorkspacesIntent: AppIntent {
    static let title: LocalizedStringResource = "List Open Workspaces"
    static let description = IntentDescription("Returns the workspaces currently open in Programa.")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[WorkspaceAppEntity]> {
        .result(value: WorkspaceAppEntityQuery.allOpenEntities())
    }
}

struct ProgramaAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenWorkspaceIntent(),
            phrases: [
                "Open \(\.$workspace) in \(.applicationName)",
                "Switch to \(\.$workspace) in \(.applicationName)",
            ],
            shortTitle: "Open Workspace",
            systemImageName: "terminal"
        )
        AppShortcut(
            intent: CreateWorkspaceIntent(),
            phrases: [
                "Create a workspace in \(.applicationName)",
                "New workspace in \(.applicationName)",
            ],
            shortTitle: "Create Workspace",
            systemImageName: "plus.rectangle.on.folder"
        )
    }
}

// MARK: - Core Spotlight Indexing & UserActivity Continuation

@MainActor
final class WorkspaceSpotlightIndexer {
    static let shared = WorkspaceSpotlightIndexer()
    static let workspaceActivityType = "com.darkroom.programa.workspace"
    static let workspaceIDUserInfoKey = "workspaceID"

    private var pendingWorkItem: DispatchWorkItem?
    private var indexedIDs: Set<String> = []

    private var domainIdentifier: String {
        let bundle = Bundle.main.bundleIdentifier ?? "com.darkroom.programa"
        return "\(bundle).workspaces"
    }

    private var isIndexingEnabled: Bool {
        guard !SessionMachineryGate.isUnitTesting else { return false }
        return CSSearchableIndex.isIndexingAvailable()
    }

    /// Schedules a debounced Core Spotlight index update so workspace bursts and
    /// typing paths never block the main thread.
    func scheduleSync() {
        guard isIndexingEnabled else { return }
        pendingWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.syncNow()
        }
        pendingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func syncNow() {
        guard isIndexingEnabled else { return }
        let entities = WorkspaceAppEntityQuery.allOpenEntities()
        let items = entities.map { makeSearchableItem(for: $0) }
        let liveIDs = Set(items.map(\.uniqueIdentifier))
        let staleIDs = Array(indexedIDs.subtracting(liveIDs))
        indexedIDs = liveIDs

        let index = CSSearchableIndex.default()
        if !staleIDs.isEmpty {
            index.deleteSearchableItems(withIdentifiers: staleIDs, completionHandler: nil)
        }
        if !items.isEmpty {
            index.indexSearchableItems(items, completionHandler: nil)
        } else {
            index.deleteSearchableItems(withDomainIdentifiers: [domainIdentifier], completionHandler: nil)
        }
    }

    func remove(workspaceID: UUID) {
        guard isIndexingEnabled else { return }
        let identifier = itemIdentifier(for: workspaceID)
        indexedIDs.remove(identifier)
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [identifier], completionHandler: nil)
    }

    func itemIdentifier(for workspaceID: UUID) -> String {
        "\(domainIdentifier).\(workspaceID.uuidString.lowercased())"
    }

    func workspaceID(fromItemIdentifier identifier: String) -> UUID? {
        let prefix = "\(domainIdentifier)."
        guard identifier.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(prefix.count)))
    }

    private func makeSearchableItem(for entity: WorkspaceAppEntity) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = entity.title
        if let branch = entity.branch, !branch.isEmpty {
            attributes.contentDescription = "\(branch) — \(entity.directory)"
            attributes.keywords = ["workspace", "terminal", entity.title, branch, (entity.directory as NSString).lastPathComponent]
        } else {
            attributes.contentDescription = entity.directory
            attributes.keywords = ["workspace", "terminal", entity.title, (entity.directory as NSString).lastPathComponent]
        }
        return CSSearchableItem(
            uniqueIdentifier: itemIdentifier(for: entity.id),
            domainIdentifier: domainIdentifier,
            attributeSet: attributes
        )
    }
}

extension AppDelegate {
    @discardableResult
    func focusWorkspaceFromDiscovery(id: UUID) -> Bool {
        for state in scriptableMainWindows() {
            if let workspace = state.tabManager.tabs.first(where: { $0.id == id }) {
                state.tabManager.selectWorkspace(workspace)
                _ = focusMainWindow(windowId: state.windowId)
                NSApp.activate(ignoringOtherApps: true)
                return true
            }
        }
        return false
    }

    func createWorkspaceFromIntent(directory: String?) -> WorkspaceAppEntity? {
        NSApp.activate(ignoringOtherApps: true)
        if let directory {
            if let workspaceID = addWorkspaceInPreferredMainWindow(
                workingDirectory: directory,
                shouldBringToFront: true,
                debugSource: "appIntent.createWorkspace"
            ) {
                return WorkspaceAppEntityQuery.allOpenEntities().first(where: { $0.id == workspaceID })
            }
            _ = createMainWindow(initialWorkingDirectory: directory)
            return WorkspaceAppEntityQuery.allOpenEntities().last
        }

        if let manager = tabManager ?? scriptableMainWindows().first?.tabManager {
            let workspace = manager.addTab(select: true)
            if let state = scriptableMainWindows().first(where: { $0.tabManager === manager }) {
                _ = focusMainWindow(windowId: state.windowId)
            }
            return WorkspaceAppEntity(
                id: workspace.id,
                title: workspace.title,
                directory: workspace.currentDirectory,
                branch: workspace.gitBranch?.branch
            )
        }

        _ = createMainWindow()
        return WorkspaceAppEntityQuery.allOpenEntities().last
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        let workspaceID: UUID?
        if userActivity.activityType == CSSearchableItemActionType,
           let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
            workspaceID = WorkspaceSpotlightIndexer.shared.workspaceID(fromItemIdentifier: identifier)
        } else if userActivity.activityType == WorkspaceSpotlightIndexer.workspaceActivityType,
                  let raw = userActivity.userInfo?[WorkspaceSpotlightIndexer.workspaceIDUserInfoKey] as? String {
            workspaceID = UUID(uuidString: raw)
        } else {
            return false
        }

        guard let workspaceID else { return false }
        if focusWorkspaceFromDiscovery(id: workspaceID) {
            return true
        }

        WorkspaceSpotlightIndexer.shared.remove(workspaceID: workspaceID)
        let alert = NSAlert()
        alert.messageText = String(localized: "workspaceLink.missing", defaultValue: "Workspace unavailable")
        alert.informativeText = String(localized: "workspaceLink.missing.detail", defaultValue: "This workspace is no longer open in this copy of Programa.")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        return true
    }
}
