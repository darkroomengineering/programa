import Foundation

/// Why a workspace cannot be grouped under another one.
enum MissionGroupError: Error, Equatable {
    case workspaceNotFound
    case parentNotFound
    case ownParent
    case parentIsNested
    case hasChildren
    case nestedAsWorktree
    case nestedAsHelper
}

extension TabManager {
    /// Nests `workspaceId` under `parentId` in the sidebar, or returns it to the top level for nil.
    /// The link is only a place in the sidebar: it never carries worktree cleanup or helper
    /// supervision, and never changes selection. A collapsed folder opens rather than swallow the
    /// workspace on screen, or its first row.
    func setMissionParent(of workspaceId: UUID, to parentId: UUID?) throws(MissionGroupError) {
        guard let workspace = tabs.first(where: { $0.id == workspaceId }) else { throw .workspaceNotFound }
        if let parentId {
            guard parentId != workspaceId else { throw .ownParent }
            guard let parent = tabs.first(where: { $0.id == parentId }) else { throw .parentNotFound }
            guard openParent(of: parent) == nil else { throw .parentIsNested }
            guard !tabs.contains(where: { $0.sidebarParentWorkspaceId == workspaceId }) else { throw .hasChildren }
            if openParent(of: workspace) != nil, workspace.missionParentWorkspaceId == nil {
                throw workspace.worktreeParentWorkspaceId == nil ? .nestedAsHelper : .nestedAsWorktree
            }
            if parent.worktreeRole.isCollapsedFolder,
               workspaceId == selectedTabId || !tabs.contains(where: { $0.sidebarParentWorkspaceId == parentId }) {
                parent.worktreeRole = parent.worktreeRole.settingCollapsed(false)
            }
        }
        guard workspace.missionParentWorkspaceId != parentId else { return }
        workspace.missionParentWorkspaceId = parentId
        // Publishes the change even when the order stays the same; `tabs` puts the row in its place.
        tabs = Array(tabs)
    }

    /// Returns a closing or departing workspace's group to the top level.
    func leaveMissionGroup(_ workspace: Workspace) {
        for child in tabs where child.missionParentWorkspaceId == workspace.id {
            child.missionParentWorkspaceId = nil
        }
        workspace.missionParentWorkspaceId = nil
    }

    /// Rebuilds the saved groups once every restored workspace exists and worktree links are set.
    /// A link to a missing or ambiguous parent, or one that would close a loop, is dropped.
    static func restoreMissionGroups(
        _ saved: some Sequence<SessionWorkspaceSnapshot>,
        in workspaces: [Workspace],
        bySavedId: [UUID: Workspace]
    ) {
        let byId = Dictionary(workspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (snapshot, workspace) in zip(saved, workspaces) {
            guard workspace.worktreeParentWorkspaceId == nil,
                  let parent = snapshot.missionParentWorkspaceId.flatMap({ bySavedId[$0] }) else { continue }
            var ancestor: Workspace? = parent
            while let current = ancestor, current !== workspace {
                ancestor = current.sidebarParentWorkspaceId.flatMap { byId[$0] }
            }
            if ancestor == nil { workspace.missionParentWorkspaceId = parent.id }
        }
    }

    /// The rows `workspaceId` is nested under, nearest first. A collapsed folder among them hides it.
    func sidebarAncestors(of workspaceId: UUID) -> [Workspace] {
        var ancestors: [Workspace] = []
        var visited: Set<UUID> = [workspaceId]
        var current = tabs.first { $0.id == workspaceId }.flatMap(openParent)
        while let ancestor = current, visited.insert(ancestor.id).inserted {
            ancestors.append(ancestor)
            current = openParent(of: ancestor)
        }
        return ancestors
    }

    /// The workspace's parent row, if that parent is still open in this window.
    private func openParent(of workspace: Workspace) -> Workspace? {
        workspace.sidebarParentWorkspaceId.flatMap { parentId in tabs.first { $0.id == parentId } }
    }
}
