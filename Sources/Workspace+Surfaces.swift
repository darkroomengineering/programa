// Surface creation/adoption/config
// inheritance members (terminal/markdown split + surface creation).

import Foundation
import SwiftUI
import AppKit
import Bonsplit

extension Workspace {
    /// Bonsplit selects every tab it creates. Re-selects `tabId` in its pane and restores the
    /// previously focused pane without running the select/focus delegate side effects, so a
    /// background tab creation leaves selection and focus exactly as they were.
    func restorePaneSelectionWithoutFocus(_ tabId: TabID) {
        let focusedPaneId = bonsplitController.focusedPaneId
        suppressSelectionDelegateCallbacks = true
        defer { suppressSelectionDelegateCallbacks = false }
        bonsplitController.selectTab(tabId)
        if let focusedPaneId {
            bonsplitController.focusPane(focusedPaneId)
        }
    }

    /// Same predicate as the `shouldSplitPane` delegate veto, checked before a split builds its
    /// panel so a vetoed split never constructs (and leaks) one.
    var canAddSplitPane: Bool {
        isRestoringSessionLayout || bonsplitController.allPaneIds.count < SplitPolicy.maxPanesPerWorkspace
    }

    private func makeReviewPanel(
        sourceSurfaceId: UUID, directory: String, mode: ReviewDiffMode, baseBranch: String
    ) -> ReviewPanel {
        let reviewPanel = ReviewPanel(
            workspaceId: id, sourceSurfaceId: sourceSurfaceId, directory: directory, mode: mode, baseBranch: baseBranch
        )
        reviewPanel.sendToSourceSurface = makeReviewSendClosure(for: reviewPanel)
        return reviewPanel
    }

    /// The uncommitted review of a terminal in the worktree `root` that no pane shows, created on first use. It
    /// opens nothing.
    func unopenedReview(for terminalPanel: TerminalPanel, root: String, directory: String) -> ReviewPanel {
        if let existing = terminalPanel.unopenedReviews[root] { return existing }
        let reviewPanel = makeReviewPanel(
            sourceSurfaceId: terminalPanel.id, directory: directory, mode: .uncommitted, baseBranch: "origin/main"
        )
        terminalPanel.unopenedReviews[root] = reviewPanel
        return reviewPanel
    }

    /// Send route for a review panel's comments. Resolves the workspace currently holding the
    /// source terminal at send time (same lookup as `installReviewPanelSubscription`) rather
    /// than capturing the creating or restoring workspace, so comments keep delivering after
    /// either panel moves. Falls back to this workspace when the source can't be located.
    func makeReviewSendClosure(for reviewPanel: ReviewPanel) -> (String) -> ReviewCommentDelivery {
        { [weak self, weak reviewPanel] text in
            guard let reviewPanel else { return .failed(.sourceUnavailable) }
            let source = reviewPanel.sourceSurfaceId
            guard let owningWorkspace = Workspace.workspaceOwning(surfaceId: source) ?? self,
                  owningWorkspace.terminalPanel(for: source) != nil else {
                return .failed(.sourceUnavailable)
            }
            guard let root = reviewPanel.reviewedWorktree,
                  let directory = owningWorkspace.panelDirectories[source],
                  ReviewDiffProber.worktreeRoot(containing: directory) == root,
                  ReviewDiffProber.worktreeRoot(containing: reviewPanel.directory) == root else {
                return .failed(.worktreeChanged)
            }
            return owningWorkspace.sendReviewComments(sourceSurfaceId: source, text: text)
        }
    }

    func seedTerminalInheritanceFontPoints(
        panelId: UUID,
        configTemplate: ProgramaSurfaceConfigTemplate?
    ) {
        guard let fontPoints = configTemplate?.fontSize, fontPoints > 0 else { return }
        terminalInheritanceFontPointsByPanelId[panelId] = fontPoints
        lastTerminalConfigInheritanceFontPoints = fontPoints
    }

    func resolvedTerminalInheritanceFontPoints(
        for terminalPanel: TerminalPanel,
        sourceSurface: ghostty_surface_t,
        inheritedConfig: ProgramaSurfaceConfigTemplate
    ) -> Float? {
        let runtimePoints = programaCurrentSurfaceFontSizePoints(sourceSurface)
        if let rooted = terminalInheritanceFontPointsByPanelId[terminalPanel.id], rooted > 0 {
            if let runtimePoints, abs(runtimePoints - rooted) > 0.05 {
                // Runtime zoom changed after lineage was seeded (manual zoom on descendant);
                // treat runtime as the new root for future descendants.
                return runtimePoints
            }
            return rooted
        }
        if inheritedConfig.fontSize > 0 {
            return inheritedConfig.fontSize
        }
        return runtimePoints
    }

    func rememberTerminalConfigInheritanceSource(_ terminalPanel: TerminalPanel) {
        lastTerminalConfigInheritancePanelId = terminalPanel.id
        if terminalPanel.surface.hasLiveSurface,
           let sourceSurface = terminalPanel.surface.surface,
           let runtimePoints = programaCurrentSurfaceFontSizePoints(sourceSurface) {
            let existing = terminalInheritanceFontPointsByPanelId[terminalPanel.id]
            if existing == nil || abs((existing ?? runtimePoints) - runtimePoints) > 0.05 {
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] = runtimePoints
            }
            lastTerminalConfigInheritanceFontPoints =
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] ?? runtimePoints
        }
    }

    func lastRememberedTerminalPanelForConfigInheritance() -> TerminalPanel? {
        guard let panelId = lastTerminalConfigInheritancePanelId else { return nil }
        return terminalPanel(for: panelId)
    }

    func lastRememberedTerminalFontPointsForConfigInheritance() -> Float? {
        lastTerminalConfigInheritanceFontPoints
    }

    /// Candidate terminal panels used as the source when creating inherited Ghostty config.
    /// Preference order:
    /// 1) explicitly preferred terminal panel (when the caller has one),
    /// 2) selected terminal in the target pane,
    /// 3) currently focused terminal in the workspace,
    /// 4) last remembered terminal source,
    /// 5) first terminal tab in the target pane,
    /// 6) deterministic workspace fallback.
    func terminalPanelConfigInheritanceCandidates(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> [TerminalPanel] {
        var candidates: [TerminalPanel] = []
        var seen: Set<UUID> = []

        func appendCandidate(_ panel: TerminalPanel?) {
            guard let panel, seen.insert(panel.id).inserted else { return }
            candidates.append(panel)
        }

        if let preferredPanelId,
           let terminalPanel = terminalPanel(for: preferredPanelId) {
            appendCandidate(terminalPanel)
        }

        if let preferredPaneId,
           let selectedSurfaceId = bonsplitController.selectedTab(inPane: preferredPaneId)?.id,
           let selectedPanelId = panelIdFromSurfaceId(selectedSurfaceId),
           let selectedTerminalPanel = terminalPanel(for: selectedPanelId) {
            appendCandidate(selectedTerminalPanel)
        }

        if let focusedTerminalPanel {
            appendCandidate(focusedTerminalPanel)
        }

        if let rememberedTerminalPanel = lastRememberedTerminalPanelForConfigInheritance() {
            appendCandidate(rememberedTerminalPanel)
        }

        if let preferredPaneId {
            for tab in bonsplitController.tabs(inPane: preferredPaneId) {
                guard let panelId = panelIdFromSurfaceId(tab.id),
                      let terminalPanel = terminalPanel(for: panelId) else { continue }
                appendCandidate(terminalPanel)
            }
        }

        for terminalPanel in panels.values
            .compactMap({ $0 as? TerminalPanel })
            .sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            appendCandidate(terminalPanel)
        }

        return candidates
    }

    /// Picks the first terminal panel candidate used as the inheritance source.
    func terminalPanelForConfigInheritance(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> TerminalPanel? {
        terminalPanelConfigInheritanceCandidates(
            preferredPanelId: preferredPanelId,
            inPane: preferredPaneId
        ).first
    }

    func inheritedTerminalConfig(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> ProgramaSurfaceConfigTemplate? {
        // Walk candidates in priority order and use the first panel that still exposes
        // a runtime surface pointer.
        for terminalPanel in terminalPanelConfigInheritanceCandidates(
            preferredPanelId: preferredPanelId,
            inPane: preferredPaneId
        ) {
            // Pin the panel and its TerminalSurface wrapper for the duration of
            // this iteration. The raw ghostty_surface_t extracted below is owned
            // by `surface` (the TerminalSurface) — ARC must not release it while
            // ghostty_surface_inherited_config or programaCurrentSurfaceFontSizePoints
            // is still reading through the pointer.
            guard let sourceSurface = terminalPanel.surface.liveSurfaceForGhosttyAccess(reason: "inheritedTerminalConfig") else { continue }
            var config = programaInheritedSurfaceConfig(
                sourceSurface: sourceSurface,
                context: GHOSTTY_SURFACE_CONTEXT_SPLIT
            )
            if let rootedFontPoints = resolvedTerminalInheritanceFontPoints(
                for: terminalPanel,
                sourceSurface: sourceSurface,
                inheritedConfig: config
            ), rootedFontPoints > 0 {
                config.fontSize = rootedFontPoints
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] = rootedFontPoints
            }
            // Prevent ARC from releasing panel/surface before the C calls above complete.
            withExtendedLifetime((terminalPanel, terminalPanel.surface)) {}
            rememberTerminalConfigInheritanceSource(terminalPanel)
            if config.fontSize > 0 {
                lastTerminalConfigInheritanceFontPoints = config.fontSize
            }
            return config
        }

        if let fallbackFontPoints = lastTerminalConfigInheritanceFontPoints {
            var config = ProgramaSurfaceConfigTemplate()
            config.fontSize = fallbackFontPoints
#if DEBUG
            dlog(
                "zoom.inherit fallback=lastKnownFont context=split font=\(String(format: "%.2f", fallbackFontPoints))"
            )
#endif
            return config
        }

        return nil
    }

    private func applySplitFocus(to panelId: UUID, focus: Bool, previousFocusedPanelId: UUID?) {
        // Bonsplit has already selected the new pane. Resolve the terminal from the pre-split selection.
        let previousHostedView = previousFocusedPanelId.flatMap { terminalPanel(for: $0)?.hostedView }
        guard focus else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: panelId,
                previousHostedView: previousHostedView
            )
            return
        }

        let token = previousHostedView?.suppressReparentFocus()
        focusPanel(panelId, previousHostedView: previousHostedView)
        if let previousHostedView, let token {
            previousHostedView.scheduleReparentFocusClear { [weak previousHostedView] in
                previousHostedView?.clearSuppressReparentFocus(token: token)
            }
        }
    }

    @discardableResult
    func newTerminalSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        focus: Bool = true
    ) -> TerminalPanel? {
        guard let paneId = paneId(forPanelId: panelId) else { return nil }
        // Veto at the pane cap before constructing a panel.
        guard canAddSplitPane else { return nil }
        let inheritedConfig = inheritedTerminalConfig(preferredPanelId: panelId, inPane: paneId)

        // Inherit working directory: prefer the source panel's reported cwd,
        // then its requested startup cwd if shell integration has not reported
        // back yet, and finally fall back to the workspace's current directory.
        let splitWorkingDirectory: String? = {
            if let panelDirectory = panelDirectories[panelId]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !panelDirectory.isEmpty {
                return panelDirectory
            }
            if let requestedWorkingDirectory = terminalPanel(for: panelId)?
                .requestedWorkingDirectory?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !requestedWorkingDirectory.isEmpty {
                return requestedWorkingDirectory
            }
            let workspaceDirectory = currentDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            return workspaceDirectory.isEmpty ? nil : workspaceDirectory
        }()
#if DEBUG
        dlog(
            "split.cwd panelId=\(panelId.uuidString.prefix(5)) panelDir=\(panelDirectories[panelId] ?? "nil") requestedDir=\(terminalPanel(for: panelId)?.requestedWorkingDirectory ?? "nil") currentDir=\(currentDirectory) resolved=\(splitWorkingDirectory ?? "nil")"
        )
#endif

        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedConfig,
            workingDirectory: splitWorkingDirectory,
            portOrdinal: portOrdinal
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        // Pre-generate the bonsplit tab ID so we can install the panel mapping before bonsplit
        // mutates layout state (avoids transient "Empty Panel" flashes during split).
        let newTab = Bonsplit.Tab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: SurfaceKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = newPanel.id
        let previousFocusedPanelId = focusedPanelId

        // Create the split with the new tab already present in the new pane.
        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newTab, insertFirst: insertFirst) != nil else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            terminalInheritanceFontPointsByPanelId.removeValue(forKey: newPanel.id)
            newPanel.close()
            return nil
        }

#if DEBUG
        dlog("split.created pane=\(paneId.id.uuidString.prefix(5)) orientation=\(orientation)")
#endif

        applySplitFocus(to: newPanel.id, focus: focus, previousFocusedPanelId: previousFocusedPanelId)

        owningTabManager?.scheduleInitialWorkspaceGitMetadataRefreshIfPossible(
            workspaceId: id,
            panelId: newPanel.id,
            reason: "splitCreate"
        )

        return newPanel
    }

    /// Create a new surface (nested tab) in the specified pane with a terminal panel.
    /// - Parameter focus: nil = focus only if the target pane is already focused (default UI behavior),
    ///                    true = force focus/selection of the new surface,
    ///                    false = never focus (used for internal placeholder repair paths).
    @discardableResult
    func newTerminalSurface(
        inPane paneId: PaneID,
        focus: Bool? = nil,
        workingDirectory: String? = nil,
        startupEnvironment: [String: String] = [:],
        reviveDescriptor: TerminalSurfaceReviveDescriptor? = nil,
        pendingScrollbackSeedText: String? = nil,
        initialInput: String? = nil,
        selectInPane: Bool = true
    ) -> TerminalPanel? {
        // `selectInPane: false` keeps the pane's selected tab (and therefore focus) unchanged.
        let shouldFocusNewTab = selectInPane && (focus ?? (bonsplitController.focusedPaneId == paneId))
        let previousSelectedTabId = selectInPane ? nil : bonsplitController.selectedTab(inPane: paneId)?.id
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView

        var inheritedConfig = inheritedTerminalConfig(inPane: paneId)
        if let initialInput, !initialInput.isEmpty {
            // Typed into the started shell; TTY input buffering runs it once the shell is ready.
            var config = inheritedConfig ?? ProgramaSurfaceConfigTemplate()
            config.initialInput = initialInput
            inheritedConfig = config
        }

        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedConfig,
            workingDirectory: workingDirectory,
            portOrdinal: portOrdinal,
            additionalEnvironment: startupEnvironment,
            reviveDescriptor: reviveDescriptor,
            pendingScrollbackSeedText: pendingScrollbackSeedText
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        guard let newTabId = bonsplitController.createTab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: SurfaceKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            terminalInheritanceFontPointsByPanelId.removeValue(forKey: newPanel.id)
            newPanel.close()
            return nil
        }

        surfaceIdToPanelId[newTabId] = newPanel.id
        if let previousSelectedTabId {
            restorePaneSelectionWithoutFocus(previousSelectedTabId)
        }

        // bonsplit's createTab may not reliably emit didSelectTab, and its internal selection
        // updates can be deferred. Force a deterministic selection + focus path so the new
        // surface becomes interactive immediately (no "frozen until pane switch" state).
        if shouldFocusNewTab {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newTabId)
            newPanel.focus()
            applyTabSelection(tabId: newTabId, inPane: paneId)
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: newPanel.id,
                previousHostedView: previousHostedView
            )
        }

        owningTabManager?.scheduleInitialWorkspaceGitMetadataRefreshIfPossible(
            workspaceId: id,
            panelId: newPanel.id,
            reason: "surfaceCreate"
        )
        return newPanel
    }

    func newMarkdownSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        filePath: String,
        focus: Bool = true
    ) -> MarkdownPanel? {
        guard let paneId = paneId(forPanelId: panelId) else { return nil }
        // Veto at the pane cap before constructing a panel.
        guard canAddSplitPane else { return nil }

        let markdownPanel = MarkdownPanel(workspaceId: id, filePath: filePath)
        panels[markdownPanel.id] = markdownPanel
        panelTitles[markdownPanel.id] = markdownPanel.displayTitle

        let newTab = Bonsplit.Tab(
            title: markdownPanel.displayTitle,
            icon: markdownPanel.displayIcon,
            kind: SurfaceKind.markdown,
            isDirty: markdownPanel.isDirty,
            isLoading: false,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = markdownPanel.id
        let previousFocusedPanelId = focusedPanelId

        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newTab, insertFirst: insertFirst) != nil else {
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            panels.removeValue(forKey: markdownPanel.id)
            panelTitles.removeValue(forKey: markdownPanel.id)
            markdownPanel.close()
            return nil
        }

        applySplitFocus(to: markdownPanel.id, focus: focus, previousFocusedPanelId: previousFocusedPanelId)

        installMarkdownPanelSubscription(markdownPanel)
        return markdownPanel
    }

    func newReviewSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        mode: ReviewDiffMode = .uncommitted,
        baseBranch: String = "origin/main",
        focus: Bool = false
    ) -> ReviewPanel? {
        guard ReviewPanelSettings.current().allowsUserOpen else { return nil }
        guard let paneId = paneId(forPanelId: panelId) else { return nil }
        // Veto at the pane cap before constructing a panel.
        guard canAddSplitPane else { return nil }

        guard let directory = sidebarResolvedDirectory(for: panelId) else {
            return nil
        }
        // The phone may have commented on this diff already; opening the review shows those comments.
        let sourceTerminal = mode == .uncommitted ? terminalPanel(for: panelId) : nil
        let root = ReviewDiffProber.worktreeRoot(containing: directory)
        let unopened = root.flatMap { sourceTerminal?.unopenedReviews[$0] }
        let reviewPanel = unopened ?? makeReviewPanel(
            sourceSurfaceId: panelId, directory: directory, mode: mode, baseBranch: baseBranch
        )
        panels[reviewPanel.id] = reviewPanel
        panelTitles[reviewPanel.id] = reviewPanel.displayTitle
        updatePanelDirectory(panelId: reviewPanel.id, directory: directory)

        let newTab = Bonsplit.Tab(
            title: reviewPanel.displayTitle,
            icon: reviewPanel.displayIcon,
            kind: SurfaceKind.review,
            isDirty: reviewPanel.isDirty,
            isLoading: false,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = reviewPanel.id
        let previousFocusedPanelId = focusedPanelId

        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newTab, insertFirst: insertFirst) != nil else {
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            panels.removeValue(forKey: reviewPanel.id)
            panelTitles.removeValue(forKey: reviewPanel.id)
            panelDirectories.removeValue(forKey: reviewPanel.id)
            // The terminal still holds a review it had before.
            if unopened == nil { reviewPanel.close() }
            return nil
        }
        if let root, let unopened {
            unopened.prepareToOpen(directory: directory, baseBranch: baseBranch)
            sourceTerminal?.unopenedReviews[root] = nil
        }
        // Otherwise the panel stays empty until the agent next goes idle. `review.open` applies
        // its own snapshot right after, which bumps the generation and drops this one.
        reviewPanel.refresh()

        applySplitFocus(to: reviewPanel.id, focus: focus, previousFocusedPanelId: previousFocusedPanelId)

        installReviewPanelSubscription(reviewPanel)
        clearReviewNudge(panelId: panelId)
        return reviewPanel
    }

    @discardableResult
    func newMarkdownSurface(
        inPane paneId: PaneID,
        filePath: String,
        focus: Bool? = nil
    ) -> MarkdownPanel? {
        let shouldFocusNewTab = focus ?? (bonsplitController.focusedPaneId == paneId)
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView

        let markdownPanel = MarkdownPanel(workspaceId: id, filePath: filePath)
        panels[markdownPanel.id] = markdownPanel
        panelTitles[markdownPanel.id] = markdownPanel.displayTitle

        guard let newTabId = bonsplitController.createTab(
            title: markdownPanel.displayTitle,
            icon: markdownPanel.displayIcon,
            kind: SurfaceKind.markdown,
            isDirty: markdownPanel.isDirty,
            isLoading: false,
            isPinned: false,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: markdownPanel.id)
            panelTitles.removeValue(forKey: markdownPanel.id)
            markdownPanel.close()
            return nil
        }

        surfaceIdToPanelId[newTabId] = markdownPanel.id
        if shouldFocusNewTab {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newTabId)
            applyTabSelection(tabId: newTabId, inPane: paneId)
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: markdownPanel.id,
                previousHostedView: previousHostedView
            )
        }

        installMarkdownPanelSubscription(markdownPanel)
        return markdownPanel
    }

    func newAssetSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        filePath: String,
        focus: Bool = true
    ) -> AssetPanel? {
        guard let paneId = paneId(forPanelId: panelId) else { return nil }
        guard canAddSplitPane else { return nil }

        let assetPanel = AssetPanel(workspaceId: id, filePath: filePath)
        panels[assetPanel.id] = assetPanel
        panelTitles[assetPanel.id] = assetPanel.displayTitle

        let newTab = Bonsplit.Tab(
            title: assetPanel.displayTitle,
            icon: assetPanel.displayIcon,
            kind: SurfaceKind.asset,
            isDirty: assetPanel.isDirty,
            isLoading: false,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = assetPanel.id
        let previousFocusedPanelId = focusedPanelId

        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newTab, insertFirst: insertFirst) != nil else {
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            panels.removeValue(forKey: assetPanel.id)
            panelTitles.removeValue(forKey: assetPanel.id)
            assetPanel.close()
            return nil
        }

        applySplitFocus(to: assetPanel.id, focus: focus, previousFocusedPanelId: previousFocusedPanelId)

        installAssetPanelSubscription(assetPanel)
        return assetPanel
    }

    func newAssetSurface(
        inPane paneId: PaneID,
        filePath: String,
        focus: Bool? = nil
    ) -> AssetPanel? {
        let shouldFocusNewTab = focus ?? (bonsplitController.focusedPaneId == paneId)
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView

        let assetPanel = AssetPanel(workspaceId: id, filePath: filePath)
        panels[assetPanel.id] = assetPanel
        panelTitles[assetPanel.id] = assetPanel.displayTitle

        guard let newTabId = bonsplitController.createTab(
            title: assetPanel.displayTitle,
            icon: assetPanel.displayIcon,
            kind: SurfaceKind.asset,
            isDirty: assetPanel.isDirty,
            isLoading: false,
            isPinned: false,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: assetPanel.id)
            panelTitles.removeValue(forKey: assetPanel.id)
            assetPanel.close()
            return nil
        }

        surfaceIdToPanelId[newTabId] = assetPanel.id
        if shouldFocusNewTab {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newTabId)
            applyTabSelection(tabId: newTabId, inPane: paneId)
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: assetPanel.id,
                previousHostedView: previousHostedView
            )
        }

        installAssetPanelSubscription(assetPanel)
        return assetPanel
    }

    @discardableResult
    func newRaceSplit(
        from panelId: UUID? = nil,
        orientation: SplitOrientation = .horizontal,
        insertFirst: Bool = false,
        sessionID: UUID? = nil,
        focus: Bool = true
    ) -> RacePanel? {
        let sourcePanelId = panelId ?? focusedPanelId ?? panels.keys.first
        guard let sourcePanelId, let paneId = paneId(forPanelId: sourcePanelId) else { return nil }
        guard canAddSplitPane else { return nil }

        let racePanel = RacePanel(workspaceId: id, sessionID: sessionID)
        panels[racePanel.id] = racePanel
        panelTitles[racePanel.id] = racePanel.displayTitle

        let newTab = Bonsplit.Tab(
            title: racePanel.displayTitle,
            icon: racePanel.displayIcon,
            kind: SurfaceKind.race,
            isDirty: racePanel.isDirty,
            isLoading: false,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = racePanel.id
        let previousFocusedPanelId = focusedPanelId

        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newTab, insertFirst: insertFirst) != nil else {
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            panels.removeValue(forKey: racePanel.id)
            panelTitles.removeValue(forKey: racePanel.id)
            racePanel.close()
            return nil
        }

        racePanel.refresh()

        applySplitFocus(to: racePanel.id, focus: focus, previousFocusedPanelId: previousFocusedPanelId)

        installRacePanelSubscription(racePanel)
        return racePanel
    }

    @discardableResult
    func newRaceSurface(
        inPane paneId: PaneID,
        sessionID: UUID? = nil,
        focus: Bool? = nil
    ) -> RacePanel? {
        let shouldFocusNewTab = focus ?? (bonsplitController.focusedPaneId == paneId)
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView

        let racePanel = RacePanel(workspaceId: id, sessionID: sessionID)
        panels[racePanel.id] = racePanel
        panelTitles[racePanel.id] = racePanel.displayTitle

        guard let newTabId = bonsplitController.createTab(
            title: racePanel.displayTitle,
            icon: racePanel.displayIcon,
            kind: SurfaceKind.race,
            isDirty: racePanel.isDirty,
            isLoading: false,
            isPinned: false,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: racePanel.id)
            panelTitles.removeValue(forKey: racePanel.id)
            racePanel.close()
            return nil
        }

        surfaceIdToPanelId[newTabId] = racePanel.id
        racePanel.refresh()

        if shouldFocusNewTab {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newTabId)
            applyTabSelection(tabId: newTabId, inPane: paneId)
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: racePanel.id,
                previousHostedView: previousHostedView
            )
        }

        installRacePanelSubscription(racePanel)
        return racePanel
    }
}
