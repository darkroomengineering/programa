// Session snapshot/restore (sessionSnapshot, restoreSessionSnapshot, and their layout/panel helpers).

import Foundation
import SwiftUI
import AppKit
import Bonsplit

extension Workspace {
    func sessionSnapshot(includeScrollback: Bool) -> SessionWorkspaceSnapshot {
        let tree = bonsplitController.treeSnapshot()
        let layout = sessionLayoutSnapshot(from: tree)

        let orderedPanelIds = sidebarOrderedPanelIds()
        var seen: Set<UUID> = []
        var allPanelIds: [UUID] = []
        for panelId in orderedPanelIds where seen.insert(panelId).inserted {
            allPanelIds.append(panelId)
        }
        for panelId in panels.keys.sorted(by: { $0.uuidString < $1.uuidString }) where seen.insert(panelId).inserted {
            allPanelIds.append(panelId)
        }

        let panelSnapshots = allPanelIds
            .prefix(SessionPersistencePolicy.maxPanelsPerWorkspace)
            .compactMap { sessionPanelSnapshot(panelId: $0, includeScrollback: includeScrollback) }

        let statusSnapshots = statusEntries.values
            .sorted { lhs, rhs in lhs.key < rhs.key }
            .map { entry in
                SessionStatusEntrySnapshot(
                    key: entry.key,
                    value: entry.value,
                    icon: entry.icon,
                    color: entry.color,
                    timestamp: entry.timestamp.timeIntervalSince1970
                )
            }
        let logSnapshots = logEntries.map { entry in
            SessionLogEntrySnapshot(
                message: entry.message,
                level: entry.level.rawValue,
                source: entry.source,
                timestamp: entry.timestamp.timeIntervalSince1970
            )
        }

        let progressSnapshot = progress.map { progress in
            SessionProgressSnapshot(value: progress.value, label: progress.label)
        }
        let gitBranchSnapshot = gitBranch.map { branch in
            SessionGitBranchSnapshot(branch: branch.branch, isDirty: branch.isDirty)
        }

        return SessionWorkspaceSnapshot(
            processTitle: processTitle,
            customTitle: customTitle,
            customDescription: customDescription,
            customColor: customColor,
            isPinned: isPinned,
            currentDirectory: currentDirectory,
            focusedPanelId: focusedPanelId,
            layout: layout,
            panels: panelSnapshots,
            statusEntries: statusSnapshots,
            logEntries: logSnapshots,
            progress: progressSnapshot,
            gitBranch: gitBranchSnapshot,
            worktreeRole: worktreeRole,
            worktreeBranch: worktreeBranch,
            id: id,
            referenceID: referenceID,
            worktreeParentWorkspaceId: worktreeParentWorkspaceId,
            missionParentWorkspaceId: missionParentWorkspaceId
        )
    }

    func restoreSessionSnapshot(_ snapshot: SessionWorkspaceSnapshot) {
        referenceID = snapshot.referenceID ?? snapshot.id ?? id
        restoredTerminalScrollbackByPanelId.removeAll(keepingCapacity: false)

        // Bump the restore generation and open the settle gate before any panel/surface gets
        // created below. Any surface revived via `attemptSessionReattach`
        // during this pass (`TerminalSurface.createSurface`) registers itself
        // under `restoreGeneration` and holds its one-shot scrollback seed
        // until this same pass clears the gate below, after divider positions
        // are applied. See `TerminalSurface.isSessionRestoreSettling`'s doc
        // comment for the divider race this prevents.
        let restoreGeneration = TerminalSurface.beginSessionRestorePass()
        restoringSnapshotWorkspaceId = snapshot.id
        defer { restoringSnapshotWorkspaceId = nil }

        if let normalizedCurrentDirectory = normalizedSidebarDirectory(snapshot.currentDirectory) {
            currentDirectory = normalizedCurrentDirectory
        }

        // Recovery input can be user-edited or come from an older/crashed build. Keep the
        // first snapshot for a panel ID instead of trapping in
        // `Dictionary(uniqueKeysWithValues:)` when malformed input contains duplicates.
        // The layout refers to panels by ID, so later duplicates cannot be addressed
        // independently anyway.
        var panelSnapshotsById: [UUID: SessionPanelSnapshot] = [:]
        for panelSnapshot in snapshot.panels where panelSnapshotsById[panelSnapshot.id] == nil {
            panelSnapshotsById[panelSnapshot.id] = panelSnapshot
        }
        isRestoringSessionLayout = true
        isProgrammaticSplit = true
        let leafEntries = restoreSessionLayout(snapshot.layout)
        isProgrammaticSplit = false
        isRestoringSessionLayout = false
        var oldToNewPanelIds: [UUID: UUID] = [:]

        for entry in leafEntries {
            restorePane(
                entry.paneId,
                snapshot: entry.snapshot,
                panelSnapshotsById: panelSnapshotsById,
                oldToNewPanelIds: &oldToNewPanelIds
            )
        }

        applyPendingReviewPanelSourceFixups(oldToNewPanelIds: oldToNewPanelIds)
        pruneSurfaceMetadata(validSurfaceIds: Set(panels.keys))
        applySessionDividerPositions(snapshotNode: snapshot.layout, liveNode: bonsplitController.treeSnapshot())

        // Give bonsplit's SwiftUI/AppKit relayout for the
        // divider fractions just applied above one additional main-queue turn
        // before releasing any surface gated under this restore pass -- see
        // `TerminalSurface.isSessionRestoreSettling`'s doc comment.
        //
        // The gate waits two turns: the primary-window restore path
        // runs this restore before `window.setFrame(restoredFrame, display:
        // true)` (`AppDelegate.swift` restore-then-setFrame ordering), and the
        // terminal portal's own geometry sync is itself deferred past the
        // current layout turn (`TerminalWindowPortalRegistry
        // .scheduleExternalGeometrySynchronize`,
        // `GhosttyTerminalView+SwiftUIWrapper.swift`). A single turn would release the
        // gate before the surface sees the final window width, and
        // width-dependent WAL replay would scatter text across the wrong
        // columns on restore.
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                TerminalSurface.clearSessionRestoreGateAndFlushPendingSurfaces(generation: restoreGeneration)
            }
        }

        applyProcessTitle(snapshot.processTitle)
        setCustomTitle(snapshot.customTitle)
        setCustomDescription(snapshot.customDescription)
        setCustomColor(snapshot.customColor)
        isPinned = snapshot.isPinned
        if case .folder(let folderId, let repoRoot, let collapsed) = snapshot.worktreeRole {
            worktreeRole = .folder(
                id: folderId, repoRoot: normalizedSidebarDirectory(repoRoot), collapsed: collapsed
            )
        } else {
            worktreeRole = snapshot.worktreeRole
        }
        worktreeBranch = normalizedSidebarBranchName(snapshot.worktreeBranch)
        worktreeParentWorkspaceId = nil
        missionParentWorkspaceId = nil

        // Status entries and agent PIDs are ephemeral runtime state tied to running
        // processes (e.g. claude_code "Running"). Don't restore them across app
        // restarts because the processes that set them are gone.
        statusEntries.removeAll()
        agentPIDs.removeAll()
        agentListeningPorts.removeAll()
        restoreSidebarLogEntries(snapshot.logEntries.map { entry in
            SidebarLogEntry(
                message: entry.message,
                level: SidebarLogLevel(rawValue: entry.level) ?? .info,
                source: entry.source,
                timestamp: Date(timeIntervalSince1970: entry.timestamp)
            )
        })
        progress = nil
        if let restoredProgress = snapshot.progress {
            _ = setSidebarProgress(value: restoredProgress.value, label: restoredProgress.label)
        }
        gitBranch = snapshot.gitBranch.flatMap { restoredBranch in
            normalizedBoundedSidebarBranchName(restoredBranch.branch).map {
                SidebarGitBranchState(branch: $0, isDirty: restoredBranch.isDirty)
            }
        }

        recomputeListeningPorts()

        if let focusedOldPanelId = snapshot.focusedPanelId,
           let focusedNewPanelId = oldToNewPanelIds[focusedOldPanelId],
           panels[focusedNewPanelId] != nil {
            focusPanel(focusedNewPanelId)
        } else if let fallbackFocusedPanelId = focusedPanelId, panels[fallbackFocusedPanelId] != nil {
            focusPanel(fallbackFocusedPanelId)
        } else {
            scheduleFocusReconcile()
        }
    }

    /// Remaps each restored review panel's `sourceSurfaceId` from its pre-restore (old) value to
    /// the newly-created panel id, once every pane in the layout has been restored and
    /// `oldToNewPanelIds` is complete. Installs the auto-refresh subscription only after the
    /// remap, since it captures `sourceSurfaceId` at install time. A review panel whose source
    /// terminal no longer exists after restore (e.g. it failed to recreate) keeps its stale old
    /// id -- the panel simply shows its "not a git repository"/empty state rather than crashing.
    private func applyPendingReviewPanelSourceFixups(oldToNewPanelIds: [UUID: UUID]) {
        guard !pendingReviewPanelSourceFixups.isEmpty else { return }
        for (reviewPanelId, oldSourceSurfaceId) in pendingReviewPanelSourceFixups {
            guard let reviewPanel = panels[reviewPanelId] as? ReviewPanel else { continue }
            if let newSourceSurfaceId = oldToNewPanelIds[oldSourceSurfaceId] {
                reviewPanel.sourceSurfaceId = newSourceSurfaceId
            }
            reviewPanel.sendToSourceSurface = makeReviewSendClosure(for: reviewPanel)
            installReviewPanelSubscription(reviewPanel)
            reviewPanel.refresh()
        }
        pendingReviewPanelSourceFixups.removeAll()
    }

    private func sessionLayoutSnapshot(from node: ExternalTreeNode) -> SessionWorkspaceLayoutSnapshot {
        switch node {
        case .pane(let pane):
            let panelIds = sessionPanelIDs(for: pane)
            let selectedPanelId = pane.selectedTabId.flatMap(sessionPanelID(forExternalTabIDString:))
            return .pane(
                SessionPaneLayoutSnapshot(
                    panelIds: panelIds,
                    selectedPanelId: selectedPanelId
                )
            )
        case .split(let split):
            return .split(
                SessionSplitLayoutSnapshot(
                    orientation: split.orientation.lowercased() == "vertical" ? .vertical : .horizontal,
                    dividerPosition: split.dividerPosition,
                    first: sessionLayoutSnapshot(from: split.first),
                    second: sessionLayoutSnapshot(from: split.second)
                )
            )
        }
    }

    private func sessionPanelIDs(for pane: ExternalPaneNode) -> [UUID] {
        var panelIds: [UUID] = []
        var seen = Set<UUID>()
        for tab in pane.tabs {
            guard let panelId = sessionPanelID(forExternalTabIDString: tab.id) else { continue }
            if seen.insert(panelId).inserted {
                panelIds.append(panelId)
            }
        }
        return panelIds
    }

    private func sessionPanelID(forExternalTabIDString tabIDString: String) -> UUID? {
        guard let tabUUID = UUID(uuidString: tabIDString) else { return nil }
        for (surfaceId, panelId) in surfaceIdToPanelId {
            guard let surfaceUUID = sessionSurfaceUUID(for: surfaceId) else { continue }
            if surfaceUUID == tabUUID {
                return panelId
            }
        }
        return nil
    }

    private func sessionSurfaceUUID(for surfaceId: TabID) -> UUID? {
        struct EncodedSurfaceID: Decodable {
            let id: UUID
        }

        guard let data = try? JSONEncoder().encode(surfaceId),
              let decoded = try? JSONDecoder().decode(EncodedSurfaceID.self, from: data) else {
            return nil
        }
        return decoded.id
    }

    private func sessionPanelSnapshot(panelId: UUID, includeScrollback: Bool) -> SessionPanelSnapshot? {
        guard let panel = panels[panelId] else { return nil }

        let panelTitle = panelTitles[panelId] ?? panel.displayTitle
        let customTitle = panelCustomTitles[panelId]
        let directory = panelDirectories[panelId]
        let isPinned = pinnedPanelIds.contains(panelId)
        let customColorHex = panelColorHexes[panelId]
        let isManuallyUnread = manualUnreadPanelIds.contains(panelId)
        let branchSnapshot = panelGitBranches[panelId].map {
            SessionGitBranchSnapshot(branch: $0.branch, isDirty: $0.isDirty)
        }
        let listeningPorts = (surfaceListeningPorts[panelId] ?? []).sorted()
        let ttyName = surfaceTTYNames[panelId]

        let terminalSnapshot: SessionTerminalPanelSnapshot?
        let markdownSnapshot: SessionMarkdownPanelSnapshot?
        let reviewSnapshot: SessionReviewPanelSnapshot?
        let assetSnapshot: SessionAssetPanelSnapshot?
        let raceSnapshot: SessionRacePanelSnapshot?
        switch panel.panelType {
        case .terminal:
            guard let terminalPanel = panel as? TerminalPanel else { return nil }
            let shouldPersistScrollback = ScrollbackPersistenceSettings.isEnabled()
                && terminalPanel.shouldPersistScrollbackForSessionSnapshot()
            let capturedScrollback = includeScrollback && shouldPersistScrollback
                ? TerminalController.shared.readTerminalTextForSnapshot(
                    terminalPanel: terminalPanel,
                    includeScrollback: true,
                    lineLimit: SessionPersistencePolicy.maxScrollbackLinesPerTerminal
                )
                : nil
            let resolvedScrollback = terminalSnapshotScrollback(
                panelId: panelId,
                capturedScrollback: capturedScrollback,
                includeScrollback: includeScrollback,
                allowFallbackScrollback: shouldPersistScrollback
            )
            let unopenedReviews = terminalPanel.unopenedReviews.sorted { $0.key < $1.key }
                .filter { !$0.value.comments.isEmpty }
                .map { SessionUnopenedReviewSnapshot(root: $0.key, comments: $0.value.comments) }
            terminalSnapshot = SessionTerminalPanelSnapshot(
                workingDirectory: panelDirectories[panelId],
                scrollback: resolvedScrollback,
                programStatusTokenDigest: terminalPanel.surface.programStatusTokenDigest,
                unopenedReviews: unopenedReviews.isEmpty ? nil : unopenedReviews
            )
            markdownSnapshot = nil
            reviewSnapshot = nil
            assetSnapshot = nil
            raceSnapshot = nil
        case .markdown:
            guard let markdownPanel = panel as? MarkdownPanel else { return nil }
            terminalSnapshot = nil
            markdownSnapshot = SessionMarkdownPanelSnapshot(filePath: markdownPanel.filePath)
            reviewSnapshot = nil
            assetSnapshot = nil
            raceSnapshot = nil
        case .review:
            guard let reviewPanel = panel as? ReviewPanel else { return nil }
            terminalSnapshot = nil
            markdownSnapshot = nil
            reviewSnapshot = SessionReviewPanelSnapshot(
                sourceSurfaceId: reviewPanel.sourceSurfaceId,
                mode: reviewPanel.mode.rawValue,
                baseBranch: reviewPanel.baseBranch,
                comments: reviewPanel.comments,
                reviewedWorktree: reviewPanel.reviewedWorktree
            )
            assetSnapshot = nil
            raceSnapshot = nil
        case .asset:
            guard let assetPanel = panel as? AssetPanel else { return nil }
            terminalSnapshot = nil
            markdownSnapshot = nil
            reviewSnapshot = nil
            assetSnapshot = SessionAssetPanelSnapshot(filePath: assetPanel.filePath)
            raceSnapshot = nil
        case .race:
            guard let racePanel = panel as? RacePanel else { return nil }
            terminalSnapshot = nil
            markdownSnapshot = nil
            reviewSnapshot = nil
            assetSnapshot = nil
            raceSnapshot = SessionRacePanelSnapshot(sessionID: racePanel.sessionID)
        }

        return SessionPanelSnapshot(
            id: panelId,
            type: panel.panelType,
            title: panelTitle,
            customTitle: customTitle,
            directory: directory,
            isPinned: isPinned,
            customColorHex: customColorHex,
            isManuallyUnread: isManuallyUnread,
            gitBranch: branchSnapshot,
            listeningPorts: listeningPorts,
            ttyName: ttyName,
            terminal: terminalSnapshot,
            markdown: markdownSnapshot,
            review: reviewSnapshot,
            asset: assetSnapshot,
            race: raceSnapshot,
            agentResume: panel.panelType == .terminal ? AgentResumeStore.shared.target(panelId: panelId) : nil,
            agentWasRunning: panel.panelType == .terminal ? panelAgentPresence[panelId] != nil : nil,
            reattachedShellIds: RestoredSessionIdAliases.shared.shellIds(forPanelId: panelId),
            trustOriginSurfaceId: BrowseeTrustOrigins.shared.origin(forPanelId: panelId)
        )
    }

    /// The text typed into a freshly spawned restored shell to resume the agent that was running
    /// in it at quit, or nil when nothing should be resumed. A Claude session quit before its
    /// first prompt has no transcript, so its pane reopens as a plain shell.
    nonisolated static func autoResumeInput(
        for snapshot: SessionPanelSnapshot,
        paneDirectory: String?,
        isEnabled: Bool,
        directoryExists: (String) -> Bool = { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        },
        claudeTranscriptExists: (String) -> Bool = { AgentResumeCommand.claudeTranscriptExists(sessionId: $0) }
    ) -> String? {
        guard isEnabled,
              snapshot.type == .terminal,
              snapshot.agentWasRunning == true,
              let target = snapshot.agentResume,
              let line = AgentResumeCommand.line(
                for: target, paneDirectory: paneDirectory, directoryExists: directoryExists
              ),
              !AgentResumeCommand.claudeTranscriptIsMissing(for: target, transcriptExists: claudeTranscriptExists)
        else { return nil }
        return line + "\n"
    }

    nonisolated static func resolvedSnapshotTerminalScrollback(
        capturedScrollback: String?,
        fallbackScrollback: String?,
        allowFallbackScrollback: Bool = true
    ) -> String? {
        if let captured = SessionPersistencePolicy.truncatedScrollback(capturedScrollback) {
            return captured
        }
        guard allowFallbackScrollback else { return nil }
        return SessionPersistencePolicy.truncatedScrollback(fallbackScrollback)
    }

    private func terminalSnapshotScrollback(
        panelId: UUID,
        capturedScrollback: String?,
        includeScrollback: Bool,
        allowFallbackScrollback: Bool = true
    ) -> String? {
        guard includeScrollback else { return nil }
        let fallback = allowFallbackScrollback ? restoredTerminalScrollbackByPanelId[panelId] : nil
        let resolved = Self.resolvedSnapshotTerminalScrollback(
            capturedScrollback: capturedScrollback,
            fallbackScrollback: fallback,
            allowFallbackScrollback: allowFallbackScrollback
        )
        if let resolved {
            restoredTerminalScrollbackByPanelId[panelId] = resolved
        } else {
            restoredTerminalScrollbackByPanelId.removeValue(forKey: panelId)
        }
        return resolved
    }

    private func restoreSessionLayout(_ layout: SessionWorkspaceLayoutSnapshot) -> [SessionPaneRestoreEntry] {
        guard let rootPaneId = bonsplitController.allPaneIds.first else {
            return []
        }

        var leaves: [SessionPaneRestoreEntry] = []
        restoreSessionLayoutNode(layout, inPane: rootPaneId, leaves: &leaves)
        return leaves
    }

    private func restoreSessionLayoutNode(
        _ node: SessionWorkspaceLayoutSnapshot,
        inPane paneId: PaneID,
        leaves: inout [SessionPaneRestoreEntry]
    ) {
        switch node {
        case .pane(let pane):
            leaves.append(SessionPaneRestoreEntry(paneId: paneId, snapshot: pane))
        case .split(let split):
            guard let secondPaneId = bonsplitController.splitPane(
                paneId,
                orientation: split.orientation.splitOrientation
            ) else {
                leaves.append(
                    SessionPaneRestoreEntry(
                        paneId: paneId,
                        snapshot: SessionPaneLayoutSnapshot(panelIds: [], selectedPanelId: nil)
                    )
                )
                return
            }

            restoreSessionLayoutNode(split.first, inPane: paneId, leaves: &leaves)
            restoreSessionLayoutNode(split.second, inPane: secondPaneId, leaves: &leaves)
        }
    }

    private func restorePane(
        _ paneId: PaneID,
        snapshot: SessionPaneLayoutSnapshot,
        panelSnapshotsById: [UUID: SessionPanelSnapshot],
        oldToNewPanelIds: inout [UUID: UUID]
    ) {
        let existingTabs = bonsplitController.tabs(inPane: paneId)
        let existingPanelIds = existingTabs.compactMap { panelIdFromSurfaceId($0.id) }
        let placeholderTabIds = existingTabs
            .filter { panelIdFromSurfaceId($0.id) == nil }
            .map(\.id)
        let desiredOldPanelIds = snapshot.panelIds.filter { panelSnapshotsById[$0] != nil }

        var createdPanelIds: [UUID] = []
        for oldPanelId in desiredOldPanelIds {
            guard let panelSnapshot = panelSnapshotsById[oldPanelId] else { continue }
            guard let createdPanelId = createPanel(from: panelSnapshot, inPane: paneId) else { continue }
            createdPanelIds.append(createdPanelId)
            oldToNewPanelIds[oldPanelId] = createdPanelId
        }

        if createdPanelIds.isEmpty {
            if existingPanelIds.isEmpty,
               let fallbackPanel = newTerminalSurface(inPane: paneId, focus: false) {
                for tabId in placeholderTabIds {
                    bonsplitController.closeTab(tabId)
                }
                if let fallbackTabId = surfaceIdFromPanelId(fallbackPanel.id) {
                    bonsplitController.focusPane(paneId)
                    bonsplitController.selectTab(fallbackTabId)
                }
            }
            return
        }

        for oldPanelId in existingPanelIds where !createdPanelIds.contains(oldPanelId) {
            _ = closePanel(oldPanelId, force: true)
        }

        for tabId in placeholderTabIds {
            bonsplitController.closeTab(tabId)
        }

        if createdPanelIds.count > 1 {
            for (index, panelId) in createdPanelIds.enumerated() {
                _ = reorderSurface(panelId: panelId, toIndex: index)
            }
        }

        let selectedPanelId: UUID? = {
            // The selected panel can be missing when its snapshot did not decode.
            if let selectedOldId = snapshot.selectedPanelId,
               let selectedNewId = oldToNewPanelIds[selectedOldId] {
                return selectedNewId
            }
            return createdPanelIds.first
        }()

        if let selectedPanelId,
           let selectedTabId = surfaceIdFromPanelId(selectedPanelId) {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(selectedTabId)
        }
    }

    private func createPanel(from snapshot: SessionPanelSnapshot, inPane paneId: PaneID) -> UUID? {
        switch snapshot.type {
        case .terminal:
            let workingDirectory = normalizedSidebarDirectory(snapshot.terminal?.workingDirectory)
                ?? normalizedSidebarDirectory(snapshot.directory)
                ?? currentDirectory

            // Try to reattach to a still-alive escrowed child (issue #182)
            // before falling back to the spawn-fresh + WAL-tail replay path
            // below. Best-effort: any failure (never escrowed, holder
            // unreachable, token mismatch, child already exited, timeout)
            // falls through to that path.
            if let revivedPanelId = attemptSessionReattach(
                snapshot: snapshot,
                inPane: paneId,
                workingDirectory: workingDirectory
            ) {
                return revivedPanelId
            }

            // Prefer the clean-quit/autosave scrollback text. If it's missing or
            // blank -- the app died before the next snapshot captured it -- fall
            // back to this same OLD session's WAL tail (issue #181). `snapshot.id`
            // is the pre-restore panel/surface UUID, which is also the WAL
            // session directory name (TerminalPanel.id == TerminalSurface.id).
            // The result feeds the exact same replay/truncation path either way;
            // this is purely an alternative source of scrollback bytes.
            let hasStoredScrollback = snapshot.terminal?.scrollback?.contains { !$0.isWhitespace } ?? false
            let scrollbackText = ScrollbackPersistenceSettings.isEnabled()
                ? (hasStoredScrollback
                    ? snapshot.terminal?.scrollback
                    : SessionWALStore.shared.readFallbackScrollbackText(sessionId: snapshot.id.uuidString))
                : nil
            // Routed through the fresh surface's revive-seed path
            // (`TerminalSurface.pendingReviveSeed` / `seedRevivedScrollbackIfPending`);
            // see `SessionFreshSpawnScrollbackSeed`'s doc comment.
            let recoveryNotice = String(
                localized: "session_recovery.freshShell.notice",
                defaultValue: "A new shell was started because the previous process could not be reconnected."
            )
            let preparedScrollback = SessionFreshSpawnScrollbackSeed.preparedText(for: scrollbackText)
            let preparedSeedText = (preparedScrollback ?? "") + "\r\n" + recoveryNotice + "\r\n"
            // Fresh spawn only: a reattached pane (above) still has its agent running.
            let resumeInput = Self.autoResumeInput(
                for: snapshot,
                paneDirectory: workingDirectory,
                isEnabled: AgentAutoResumeSettings.isEnabled()
            )
            // At launch the line waits for the restore to settle; otherwise the shell gets it at spawn.
            let holdsResume = resumeInput != nil && AgentResumeLaunchGate.holdsRestoredResumes
            guard let terminalPanel = newTerminalSurface(
                inPane: paneId,
                focus: false,
                workingDirectory: workingDirectory,
                pendingScrollbackSeedText: preparedSeedText,
                initialInput: holdsResume ? nil : resumeInput
            ) else {
                return nil
            }
            if holdsResume, let resumeInput {
                AgentResumeLaunchGate.hold(resumeInput, for: terminalPanel)
            }
            // Seed what the terminal was fed, not the raw source: the next launch
            // usually reattaches this shell and replays the frame unsanitized.
            if preparedScrollback != nil {
                SessionWALStore.shared.seedRestoredFrame(sessionId: terminalPanel.id.uuidString, text: preparedSeedText)
            }
            let fallbackScrollback = SessionPersistencePolicy.truncatedScrollback(scrollbackText)
            if let fallbackScrollback {
                restoredTerminalScrollbackByPanelId[terminalPanel.id] = fallbackScrollback
            } else {
                restoredTerminalScrollbackByPanelId.removeValue(forKey: terminalPanel.id)
            }
            applySessionPanelMetadata(snapshot, toPanelId: terminalPanel.id)
            if resumeInput != nil {
                BrowseeTrustOrigins.shared.carry(from: snapshot, toPanelId: terminalPanel.id, resumed: true)
                restoreRunningAgentPresence(snapshot, toPanelId: terminalPanel.id)
            }
            // The new panel owns a fresh WAL. Discard consumed history
            // without losing an outstanding claim or its tombstone.
            SessionWALStore.shared.discardOrphanedSession(sessionId: snapshot.id.uuidString)
            return terminalPanel.id
        case .markdown:
            guard let filePath = snapshot.markdown?.filePath,
                  let markdownPanel = newMarkdownSurface(
                    inPane: paneId,
                    filePath: filePath,
                    focus: false
                  ) else {
                return nil
            }
            applySessionPanelMetadata(snapshot, toPanelId: markdownPanel.id)
            return markdownPanel.id
        case .asset:
            guard let filePath = snapshot.asset?.filePath ?? snapshot.model?.filePath,
                  let assetPanel = newAssetSurface(
                    inPane: paneId,
                    filePath: filePath,
                    focus: false
                  ) else {
                return nil
            }
            applySessionPanelMetadata(snapshot, toPanelId: assetPanel.id)
            return assetPanel.id
        case .review:
            // Re-runs `git diff` fresh rather than persisting stale content (see
            // `SessionReviewPanelSnapshot`'s doc comment). `sourceSurfaceId` here is still the
            // OLD panel id -- remapped in `restoreSessionSnapshot`'s post-restore fixup pass,
            // since the source terminal may be restored in a pane visited after this one.
            guard let reviewSnapshot = snapshot.review,
                  let mode = ReviewDiffMode(rawValue: reviewSnapshot.mode) else {
                return nil
            }
            let savedDirectory = normalizedSidebarDirectory(reviewSnapshot.reviewedWorktree) ?? normalizedSidebarDirectory(snapshot.directory)
            let directory = savedDirectory ?? currentDirectory
            let baseBranch = normalizedBoundedSidebarBranchName(reviewSnapshot.baseBranch) ?? "origin/main"
            let reviewPanel = ReviewPanel(
                workspaceId: id,
                sourceSurfaceId: reviewSnapshot.sourceSurfaceId,
                directory: directory,
                mode: mode,
                baseBranch: baseBranch
            )
            // Foundation can save /var where realpath returns /private/var. Accept those two
            // spellings of the same folder without following an arbitrary alias on restore.
            let reviewedRoot = reviewSnapshot.reviewedWorktree ?? savedDirectory.flatMap { folder -> String? in
                guard let root = reviewPanel.reviewedWorktree, let path = realpath(folder, nil) else { return nil }
                defer { free(path) }
                let resolved = String(cString: path)
                guard folder == resolved || folder == (resolved as NSString).standardizingPath,
                      WorktreeStorage.isPath(resolved, equalToOrInside: root, caseInsensitive: false) else { return nil }
                return root
            }
            reviewPanel.restoreComments(reviewSnapshot.comments ?? [], from: reviewedRoot)
            panels[reviewPanel.id] = reviewPanel
            panelTitles[reviewPanel.id] = reviewPanel.displayTitle
            if let savedDirectory { updatePanelDirectory(panelId: reviewPanel.id, directory: savedDirectory) }

            guard let newTabId = bonsplitController.createTab(
                title: reviewPanel.displayTitle,
                icon: reviewPanel.displayIcon,
                kind: SurfaceKind.review,
                isDirty: reviewPanel.isDirty,
                isLoading: false,
                isPinned: false,
                inPane: paneId
            ) else {
                panels.removeValue(forKey: reviewPanel.id)
                panelTitles.removeValue(forKey: reviewPanel.id)
                panelDirectories.removeValue(forKey: reviewPanel.id)
                return nil
            }
            surfaceIdToPanelId[newTabId] = reviewPanel.id
            pendingReviewPanelSourceFixups[reviewPanel.id] = reviewSnapshot.sourceSurfaceId
            applySessionPanelMetadata(snapshot, toPanelId: reviewPanel.id)
            return reviewPanel.id
        case .race:
            guard let racePanel = newRaceSurface(
                inPane: paneId,
                sessionID: snapshot.race?.sessionID,
                focus: false
            ) else {
                return nil
            }
            applySessionPanelMetadata(snapshot, toPanelId: racePanel.id)
            return racePanel.id
        }
    }

    /// The reattach half of `createPanel(from:inPane:)`'s `.terminal` case
    /// (issue #182). `snapshot.id` is the pre-restore panel/surface
    /// UUID, which is also the WAL session directory name (`TerminalPanel
    /// .id == TerminalSurface.id`) -- the same key the non-revive fallback
    /// path already reads for scrollback. Returns the new panel id on
    /// success (revival already seeds scrollback and re-escrows via the
    /// normal `TerminalSurface.createSurface`/`resolveSessionWALIdentity`
    /// path, so the caller must not also spawn fresh or WAL-replay); nil on
    /// any failure so the caller falls through to its spawn-fresh path.
    /// Synchronous and launch-time only, same contract as the WAL restore
    /// reads it builds on.
    ///
    /// Thin wrapper over `revivePanel(sessionId:inPane:workingDirectory:)`
    /// (below), which holds every bit of the actual retrieve/build/cleanup
    /// logic. This wrapper only adds the snapshot-specific bookkeeping
    /// (`applySessionPanelMetadata`) once the generic revive succeeds.
    private func attemptSessionReattach(
        snapshot: SessionPanelSnapshot,
        inPane paneId: PaneID,
        workingDirectory: String?
    ) -> UUID? {
        // A shell revived on an earlier relaunch still reports with the ids it was spawned with.
        let sessionIds = RestoredSessionIdAliases.ShellIds(surfaceId: snapshot.id, workspaceId: restoringSnapshotWorkspaceId)
        let shellIds = snapshot.reattachedShellIds ?? sessionIds
        guard let panelId = revivePanel(
            sessionId: snapshot.id.uuidString,
            inPane: paneId,
            workingDirectory: workingDirectory,
            shellIds: shellIds,
            programStatusTokenDigest: snapshot.terminal?.programStatusTokenDigest
        ) else {
            return nil
        }
        aliasRetiredIds(sessionIds, to: panelId, with: RestoredSessionIdAliases.shared.registerPreviousSession)
        applySessionPanelMetadata(snapshot, toPanelId: panelId)
        BrowseeTrustOrigins.shared.carry(from: snapshot, toPanelId: panelId, resumed: false)
        restoreRunningAgentPresence(snapshot, toPanelId: panelId)
        // A revived shell reported its tty to the previous app instance and never
        // reports it again, so the port scanner must learn it here. Fresh-spawn
        // fallbacks skip this: their snapshot tty may now belong to another terminal.
        if let ttyName = surfaceTTYNames[panelId] {
            PortScanner.shared.registerTTY(workspaceId: id, panelId: panelId, ttyName: ttyName)
            PortScanner.shared.kick(workspaceId: id, panelId: panelId)
        }
        return panelId
    }

    /// The generic escrow-retrieve-and-build-panel primitive. Given only a session id -- no `SessionPanelSnapshot` -- looks
    /// up `meta.json`, retrieves the escrowed PTY fd from the holder, and
    /// builds a live `TerminalPanel` seeded with pre-crash scrollback.
    /// Callers own attaching any of their own bookkeeping (title, pin
    /// state, etc.) on top of the returned panel id; this method itself is
    /// pure revive-and-build so it can be shared between the coarse-snapshot
    /// restore path (via `attemptSessionReattach`) and the orphan
    /// reconciliation pass (`AppDelegate.reconcileOrphanedEscrowedSessions`),
    /// with no duplicated retrieve/cleanup logic between them. Synchronous
    /// and launch-time only, same contract as `attemptSessionReattach`.
    func revivePanel(
        sessionId: String,
        inPane paneId: PaneID,
        workingDirectory: String?,
        shellIds: RestoredSessionIdAliases.ShellIds? = nil,
        programStatusTokenDigest: ProgramStatusToken.Digest? = nil
    ) -> UUID? {
        guard !SessionMachineryGate.isUnitTesting else { return nil }
        let oldSessionId = sessionId
        guard let meta = SessionWALStore.shared.readMeta(sessionId: oldSessionId),
              case .held(let socketPath, let tokenHex) = meta.escrowClaim,
              let childPID = meta.childPID else {
            dilog("escrow.reattach", "session=\(oldSessionId.prefix(8)) outcome=fallback reason=not_escrowed")
            return nil
        }
        let masterFD: Int32
        switch SessionEscrowClient.retrieveOutcome(
            sessionId: oldSessionId,
            tokenHex: tokenHex,
            socketPath: socketPath
        ) {
        case .granted(let fd):
            masterFD = fd
        case .denied(.unknownSession):
            // Only this denial proves the session was absent. The holder
            // may have accepted another deposit while the reply was in flight.
            if let paths = SessionWALPaths.make(sessionId: oldSessionId) {
                do {
                    try SessionWALCore.clearEscrowClaim(at: paths, ifMatching: meta.escrowClaim)
                } catch {
                    dilog("escrow.reattach", "session=\(oldSessionId.prefix(8)) clear_failed error=\(error)")
                }
            }
            dilog("escrow.reattach", "session=\(oldSessionId.prefix(8)) outcome=fallback reason=denied_permanent")
            return nil
        case .denied, .failed:
            dilog("escrow.reattach", "session=\(oldSessionId.prefix(8)) outcome=fallback reason=retrieve_failed")
            return nil
        }

        let scrollbackText = SessionWALStore.shared.readFallbackScrollbackText(sessionId: oldSessionId)
        let reviveDescriptor = TerminalSurfaceReviveDescriptor(
            masterFD: masterFD,
            childPID: Int64(childPID),
            childStarted: meta.childStarted,
            scrollbackText: scrollbackText,
            programStatusTokenDigest: programStatusTokenDigest
        )

        guard let terminalPanel = newTerminalSurface(
            inPane: paneId,
            focus: false,
            workingDirectory: workingDirectory,
            reviveDescriptor: reviveDescriptor
        ) else {
            dilog("escrow.reattach", "session=\(oldSessionId.prefix(8)) outcome=fallback reason=panel_creation_failed")
            return nil
        }
        if let scrollbackText {
            SessionWALStore.shared.seedRestoredFrame(sessionId: terminalPanel.id.uuidString, text: scrollbackText)
        }

        // This old session's directory has now been given its one chance to
        // be read (childPID/token/scrollback); the new panel above has its
        // own fresh WAL directory going forward under a new id, so the old
        // one is dead weight. `force` because the escrow claim was just
        // CONSUMED by the successful retrieve above -- the holder removed
        // the session from its registry, so meta.json's escrow fields are
        // stale despite a fresh-looking heartbeat, and the preservation
        // check must not keep this directory alive.
        SessionWALStore.shared.discardOrphanedSession(sessionId: oldSessionId, force: true)
        if let shellIds = shellIds ?? UUID(uuidString: oldSessionId).map({ .init(surfaceId: $0, workspaceId: nil) }) {
            aliasRetiredIds(shellIds, to: terminalPanel.id, with: RestoredSessionIdAliases.shared.registerReattach)
        }
        dilog("escrow.reattach", "session=\(oldSessionId.prefix(8)) outcome=revived newPanel=\(terminalPanel.id.uuidString.prefix(8))")
        return terminalPanel.id
    }

    /// A manual snapshot restore can run while the original panel is still open; its live id must
    /// keep reaching it, so only a surface that no longer exists gets an alias.
    private func aliasRetiredIds(
        _ ids: RestoredSessionIdAliases.ShellIds,
        to panelId: UUID,
        with register: (RestoredSessionIdAliases.ShellIds, UUID, UUID?) -> Void
    ) {
        guard AppDelegate.shared?.locateSurface(surfaceId: ids.surfaceId) == nil else { return }
        let workspaceIsGone = ids.workspaceId.map { AppDelegate.shared?.tabManagerFor(tabId: $0) == nil } ?? false
        register(ids, panelId, workspaceIsGone ? id : nil)
    }

    /// Only for a pane whose agent is alive (reattached) or is being resumed by typed input: the
    /// presence has no pid, so nothing marks it stale, and it is what keeps the pane on child exit.
    func restoreRunningAgentPresence(_ snapshot: SessionPanelSnapshot, toPanelId panelId: UUID) {
        guard snapshot.type == .terminal, snapshot.agentWasRunning == true, let agentResume = snapshot.agentResume else { return }
        updatePanelAgentState(
            panelId: panelId, state: .idle,
            sessionKey: AgentSessionKey(provider: agentResume.provider, sessionId: agentResume.sessionId, pid: nil)
        )
    }

    private func applySessionPanelMetadata(_ snapshot: SessionPanelSnapshot, toPanelId panelId: UUID) {
        if let title = snapshot.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            panelTitles[panelId] = title
            panelsWithLiveTitle.insert(panelId)
            if !Self.isTerminalStartupTitle(title) {
                panelsHoldingRestoredTitle.insert(panelId)
            }
            syncResolvedPanelTitle(panelId: panelId)
        }

        setPanelCustomTitle(panelId: panelId, title: snapshot.customTitle)
        setPanelPinned(panelId: panelId, pinned: snapshot.isPinned)
        setPanelColor(panelId: panelId, hex: snapshot.customColorHex)

        if snapshot.isManuallyUnread {
            markPanelUnread(panelId)
        } else {
            clearManualUnread(panelId: panelId)
        }

        if let directory = normalizedSidebarDirectory(snapshot.directory) {
            updatePanelDirectory(panelId: panelId, directory: directory)
        }

        if let branch = snapshot.gitBranch,
           let normalizedBranch = normalizedBoundedSidebarBranchName(branch.branch) {
            updatePanelGitBranch(panelId: panelId, branch: normalizedBranch, isDirty: branch.isDirty)
        } else {
            panelGitBranches.removeValue(forKey: panelId)
        }

        surfaceListeningPorts[panelId] = Array(Set(snapshot.listeningPorts)).sorted()

        if snapshot.type == .terminal, let agentResume = snapshot.agentResume {
            AgentResumeStore.shared.restore(agentResume, panelId: panelId)
        }

        if let terminalPanel = terminalPanel(for: panelId) {
            for review in snapshot.terminal?.unopenedReviews ?? [] {
                guard let root = review.root else { continue }
                unopenedReview(for: terminalPanel, root: root, directory: root).restoreComments(review.comments, from: root)
            }
        }

        if let ttyName = normalizedSidebarTTYName(snapshot.ttyName) {
            _ = setSidebarTTYName(panelId: panelId, ttyName: ttyName)
        } else {
            surfaceTTYNames.removeValue(forKey: panelId)
        }

    }

    private func applySessionDividerPositions(
        snapshotNode: SessionWorkspaceLayoutSnapshot,
        liveNode: ExternalTreeNode
    ) {
        switch (snapshotNode, liveNode) {
        case (.split(let snapshotSplit), .split(let liveSplit)):
            if let splitID = UUID(uuidString: liveSplit.id) {
                _ = bonsplitController.setDividerPosition(
                    CGFloat(snapshotSplit.dividerPosition),
                    forSplit: splitID,
                    fromExternal: true
                )
            }
            applySessionDividerPositions(snapshotNode: snapshotSplit.first, liveNode: liveSplit.first)
            applySessionDividerPositions(snapshotNode: snapshotSplit.second, liveNode: liveSplit.second)
        default:
            return
        }
    }
}
