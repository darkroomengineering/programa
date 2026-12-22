import AppKit
import SwiftUI
import Foundation
import Bonsplit
import CoreVideo
import Combine

extension TabManager {
    func sessionAutosaveFingerprint() -> Data? {
        SessionPersistenceStore.canonicalContentIdentity(
            for: sessionSnapshot(includeScrollback: false)
        )
    }

    func sessionSnapshot(includeScrollback: Bool) -> SessionTabManagerSnapshot {
        let restorableTabs = tabs
            .prefix(SessionPersistencePolicy.maxWorkspacesPerWindow)
        let workspaceSnapshots = restorableTabs
            .map { $0.sessionSnapshot(includeScrollback: includeScrollback) }
        let selectedWorkspaceIndex = selectedTabId.flatMap { selectedTabId in
            restorableTabs.firstIndex(where: { $0.id == selectedTabId })
        }
        return SessionTabManagerSnapshot(
            selectedWorkspaceIndex: selectedWorkspaceIndex,
            workspaces: workspaceSnapshots
        )
    }

    private func releaseRestoredAwayWorkspace(_ workspace: Workspace) {
        // Session restore replaces the bootstrap workspace objects with freshly
        // restored ones. Tear the old graph down after the atomic swap so late
        // panel/socket callbacks cannot keep mutating hidden pre-restore state.
        AppDelegate.shared?.notificationStore?.clearNotifications(forTabId: workspace.id)
        workspace.teardownAllPanels()
        workspace.owningTabManager = nil
    }

    func restoreSessionSnapshot(_ snapshot: SessionTabManagerSnapshot) {
        let previousTabs = tabs
        for tab in previousTabs {
            unwireTerminalCloseTracking(for: tab)
        }
        let existingProbeKeys = Set(workspaceGitProbeGenerationByKey.keys)
            .union(workspaceGitProbeTimersByKey.keys)
        for key in existingProbeKeys {
            clearWorkspaceGitProbe(key)
        }
        workspaceGitTrackedDirectoryByKey.removeAll()
        workspaceGitMetadataLastRefreshedAt.removeAll()

        // Clear non-@Published state without touching tabs/selectedTabId yet.
        lastFocusedPanelByTab.removeAll()
        pendingPanelTitleUpdates.removeAll()
        tabHistory.removeAll()
        historyIndex = -1
        isNavigatingHistory = false
        resetSelectionLifecycle()
        workspaceCycleCooldownTask?.cancel()
        workspaceCycleCooldownTask = nil
        isWorkspaceCycleHot = false

        // Build the new workspace list locally to avoid intermediate @Published
        // emissions (empty tabs, nil selectedTabId) that can leave SwiftUI's
        // mountedWorkspaceIds empty and cause a frozen blank launch state (#399).
        var newTabs: [Workspace] = []
        let workspaceSnapshots = snapshot.workspaces
            .prefix(SessionPersistencePolicy.maxWorkspacesPerWindow)
        for workspaceSnapshot in workspaceSnapshots {
            let ordinal = Self.nextPortOrdinal
            Self.nextPortOrdinal += 1
            var workspace = Workspace(
                title: workspaceSnapshot.processTitle,
                workingDirectory: workspaceSnapshot.currentDirectory,
                portOrdinal: ordinal,
                createInitialTerminal: false
            )
            workspace.owningTabManager = self
            workspace.restoreSessionSnapshot(workspaceSnapshot)
            if workspace.panels.isEmpty {
                workspace.teardownAllPanels()
                workspace.owningTabManager = nil
                workspace = Workspace(
                    title: workspaceSnapshot.processTitle,
                    workingDirectory: workspaceSnapshot.currentDirectory,
                    portOrdinal: ordinal
                )
                workspace.owningTabManager = self
            }
            wireTerminalCloseTracking(for: workspace)
            newTabs.append(workspace)
        }

        if newTabs.isEmpty {
            let ordinal = Self.nextPortOrdinal
            Self.nextPortOrdinal += 1
            let fallback = Workspace(title: "Terminal 1", portOrdinal: ordinal)
            fallback.owningTabManager = self
            wireTerminalCloseTracking(for: fallback)
            newTabs.append(fallback)
        }

        // Workspace instance IDs are intentionally regenerated on restore. Remap saved
        // parent identities only after every workspace exists; duplicate IDs are ambiguous.
        let savedIdCounts = workspaceSnapshots.reduce(into: [UUID: Int]()) { counts, workspace in
            if let id = workspace.id { counts[id, default: 0] += 1 }
        }
        var workspacesBySavedId: [UUID: Workspace] = [:]
        for (saved, workspace) in zip(workspaceSnapshots, newTabs) {
            if let id = saved.id, savedIdCounts[id] == 1 {
                workspacesBySavedId[id] = workspace
            }
        }
        // Two folders with one saved identity are ambiguous: the first keeps it.
        var worktreeFoldersById: [UUID: Workspace] = [:]
        for workspace in newTabs {
            guard case .folder(let folderId, _, _) = workspace.worktreeRole else { continue }
            if worktreeFoldersById[folderId] == nil {
                worktreeFoldersById[folderId] = workspace
            } else {
                workspace.worktreeRole = .none
            }
        }
        var proposedParents: [UUID: Workspace] = [:]
        for (saved, workspace) in zip(workspaceSnapshots, newTabs) {
            if let parentId = saved.worktreeParentWorkspaceId {
                proposedParents[workspace.id] = workspacesBySavedId[parentId]
            } else if saved.id == nil, case .child(let folderId) = workspace.worktreeRole {
                // Older snapshots only persisted folder membership.
                proposedParents[workspace.id] = worktreeFoldersById[folderId]
            }
        }
        for workspace in newTabs {
            var visited: Set<UUID> = [workspace.id]
            var ancestor = proposedParents[workspace.id]
            var hasCycle = false
            while let current = ancestor {
                guard visited.insert(current.id).inserted else {
                    hasCycle = true
                    break
                }
                ancestor = proposedParents[current.id]
            }
            // A child's folder membership follows the parent link restore actually rebuilt.
            guard !hasCycle, let parent = proposedParents[workspace.id] else {
                if !workspace.isWorktreeFolder { workspace.worktreeRole = .none }
                continue
            }
            workspace.worktreeParentWorkspaceId = parent.id
            if !workspace.isWorktreeFolder {
                workspace.worktreeRole = parent.worktreeRole.roleForChild
            }
        }

        Self.restoreMissionGroups(workspaceSnapshots, in: newTabs, bySavedId: workspacesBySavedId)

        // Determine selection before mutating @Published properties.
        var newSelectedId: UUID?
        if let selectedWorkspaceIndex = snapshot.selectedWorkspaceIndex,
           newTabs.indices.contains(selectedWorkspaceIndex) {
            newSelectedId = newTabs[selectedWorkspaceIndex].id
        } else {
            newSelectedId = newTabs.first?.id
        }
        if let selectedWorkspace = newTabs.first(where: { $0.id == newSelectedId }),
           let parentId = selectedWorkspace.worktreeParentWorkspaceId,
           let collapsedParent = newTabs.first(where: {
               $0.id == parentId && $0.worktreeRole.isCollapsedFolder
           }) {
            newSelectedId = collapsedParent.id
        }

        // Single atomic assignment of @Published properties so SwiftUI observers
        // never see an intermediate state with empty tabs or nil selection.
        tabs = newTabs
        selectedTabId = newSelectedId
        let existingIds = Set(newTabs.map(\.id))
        pruneBackgroundWorkspaceLoads(existingIds: existingIds)
        sidebarSelectedWorkspaceIds.formIntersection(existingIds)
        for workspace in previousTabs {
            releaseRestoredAwayWorkspace(workspace)
        }
        for workspace in newTabs {
            let terminalPanels = workspace.panels.values.compactMap { $0 as? TerminalPanel }
            for terminalPanel in terminalPanels {
                scheduleInitialWorkspaceGitMetadataRefreshIfPossible(
                    workspaceId: workspace.id,
                    panelId: terminalPanel.id
                )
            }
        }

        if let selectedTabId {
            NotificationCenter.default.post(
                name: .ghosttyDidFocusTab,
                object: nil,
                userInfo: [GhosttyNotificationKey.tabId: selectedTabId]
            )
        }
    }
}
