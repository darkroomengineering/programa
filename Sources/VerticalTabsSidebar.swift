import AppKit
import Bonsplit
import Combine
import SwiftUI

extension Notification.Name {
    static let programaSidebarVisibilityDidChange =
        Notification.Name("programaSidebarVisibilityDidChange")
    /// Posted with the `SidebarState` as object when its show/hide animation finishes.
    static let programaSidebarToggleDidSettle =
        Notification.Name("programaSidebarToggleDidSettle")
}

final class SidebarState: ObservableObject {
    @Published var isVisible: Bool {
        didSet {
            guard isVisible != oldValue else { return }
            NotificationCenter.default.post(name: .programaSidebarVisibilityDidChange, object: nil)
        }
    }
    @Published var persistedWidth: CGFloat
    /// Read and cleared by `MainSidebarSplitViewController` for the next visibility change.
    /// Only `toggle(animated:)` sets it, so direct writes (session restore, notifications)
    /// apply without animation.
    var nextVisibilityChangeAnimates = false

    init(isVisible: Bool = true, persistedWidth: CGFloat = CGFloat(SessionPersistencePolicy.defaultSidebarWidth)) {
        self.isVisible = isVisible
        let sanitized = SessionPersistencePolicy.sanitizedSidebarWidth(Double(persistedWidth))
        self.persistedWidth = CGFloat(sanitized)
    }

    /// `animated: false` is for the keyboard shortcut, which toggles without a slide; Reduce
    /// Motion makes every toggle instant.
    @MainActor func toggle(animated: Bool = true) {
        nextVisibilityChangeAnimates = animated
        isVisible.toggle()
    }
}

struct SidebarTabItemSettingsSnapshot: Equatable {
    let sidebarShortcutHintXOffset: Double
    let sidebarShortcutHintYOffset: Double
    let alwaysShowShortcutHints: Bool
    let showsGitBranch: Bool
    let showsGitBranchIcon: Bool
    let activeTabIndicatorStyle: SidebarActiveTabIndicatorStyle
    let selectionColorHex: String?
    let notificationBadgeColorHex: String?

    init(defaults: UserDefaults = .standard) {
        sidebarShortcutHintXOffset = Self.double(
            defaults: defaults,
            key: ShortcutHintDebugSettings.sidebarHintXKey,
            defaultValue: ShortcutHintDebugSettings.defaultSidebarHintX
        )
        sidebarShortcutHintYOffset = Self.double(
            defaults: defaults,
            key: ShortcutHintDebugSettings.sidebarHintYKey,
            defaultValue: ShortcutHintDebugSettings.defaultSidebarHintY
        )
        alwaysShowShortcutHints = Self.bool(
            defaults: defaults,
            key: ShortcutHintDebugSettings.alwaysShowHintsKey,
            defaultValue: ShortcutHintDebugSettings.defaultAlwaysShowHints
        )
        showsGitBranch = Self.bool(defaults: defaults, key: "sidebarShowGitBranch", defaultValue: true)
        showsGitBranchIcon = Self.bool(defaults: defaults, key: "sidebarShowGitBranchIcon", defaultValue: false)

        activeTabIndicatorStyle = SidebarActiveTabIndicatorSettings.current(defaults: defaults)
        selectionColorHex = defaults.string(forKey: "sidebarSelectionColorHex")
        notificationBadgeColorHex = defaults.string(forKey: "sidebarNotificationBadgeColorHex")
    }

    private static func bool(
        defaults: UserDefaults,
        key: String,
        defaultValue: Bool
    ) -> Bool {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }

    private static func double(
        defaults: UserDefaults,
        key: String,
        defaultValue: Double
    ) -> Double {
        guard let value = defaults.object(forKey: key) as? NSNumber else { return defaultValue }
        return value.doubleValue
    }
}

@MainActor
private final class SidebarTabItemSettingsStore: ObservableObject {
    @Published private(set) var snapshot: SidebarTabItemSettingsSnapshot

    private let defaults: UserDefaults
    private var defaultsObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.snapshot = SidebarTabItemSettingsSnapshot(defaults: defaults)
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSnapshot()
            }
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    private func refreshSnapshot() {
        let nextSnapshot = SidebarTabItemSettingsSnapshot(defaults: defaults)
        guard nextSnapshot != snapshot else { return }
        snapshot = nextSnapshot
    }
}

struct VerticalTabsSidebar: View {
    @ObservedObject var updateViewModel: UpdateViewModel
    let onSendFeedback: () -> Void
    @EnvironmentObject var tabManager: TabManager
    @EnvironmentObject var notificationStore: TerminalNotificationStore
    @EnvironmentObject var sidebarState: SidebarState
    @Binding var selection: SidebarSelection
    @Binding var selectedTabIds: Set<UUID>
    @Binding var lastSidebarSelectionIndex: Int?
    /// How much of the window's titlebar and toolbar overlaps the column, measured from the
    /// column's top. The column hosts report a zero safe area (`MainWindowHostingView`), so
    /// the list clears the toolbar explicitly.
    let titlebarHeight: CGFloat
    @StateObject private var modifierKeyMonitor = SidebarShortcutHintModifierMonitor()
    @StateObject private var dragAutoScrollController = SidebarDragAutoScrollController()
    @StateObject private var dragFailsafeMonitor = SidebarDragFailsafeMonitor()
    @StateObject private var tabItemSettingsStore = SidebarTabItemSettingsStore()
    @ObservedObject private var keyboardShortcutSettingsObserver = KeyboardShortcutSettingsObserver.shared
    @ObservedObject private var agentSupervision = AgentSupervisionRegistry.shared
    @State private var draggedTabId: UUID?
    @State private var dropIndicator: SidebarDropIndicator?
    @AppStorage(WorkspacePresentationModeSettings.modeKey)
    private var workspacePresentationMode = WorkspacePresentationModeSettings.defaultMode.rawValue

    @Environment(\.accessibilityReduceTransparency) private var accessibilityReduceTransparency

    /// macOS 26+: the sidebar sits flush on the system sidebar glass.
    private var usesBackdropSidebar: Bool {
        WindowGlassEffect.isAvailable && !accessibilityReduceTransparency
    }
    /// Resolved from `ChromeDensity.sidebarRowSpacing` (see `WindowChrome.swift`).
    private var tabRowSpacing: CGFloat { ChromeDensity.sidebarRowSpacing }
    #if DEBUG
    // Subscribing here makes the whole sidebar (rows, spacing, header/panel
    // insets) re-render live when the Density Debug window's sliders change.
    @ObservedObject private var densityStore = ChromeDensityStore.shared
    #endif

    private var isMinimalMode: Bool {
        WorkspacePresentationModeSettings.mode(for: workspacePresentationMode) == .minimal
    }

    private var workspaceNumberShortcut: StoredShortcut {
        let _ = keyboardShortcutSettingsObserver.revision
        return KeyboardShortcutSettings.shortcut(for: .selectWorkspaceByNumber)
    }

    var body: some View {
        let tabs = tabManager.tabs
        let hierarchyEntries = tabs.map {
            SidebarWorkspaceHierarchyEntry(
                id: $0.id,
                parentId: $0.worktreeParentWorkspaceId ?? $0.agentParentWorkspaceId,
                isFolder: $0.isWorktreeFolder,
                isCollapsed: $0.isWorktreeFolderCollapsed
            )
        }
        let tabsById = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
        let visibleTabs = SidebarWorkspaceHierarchy.visibleWorkspaceIds(hierarchyEntries).compactMap {
            tabsById[$0]
        }
        let (childCountByParent, depthById): ([UUID: Int], [UUID: Int]) = {
            var childCountByParent: [UUID: Int] = [:]
            var parentById: [UUID: UUID] = [:]
            childCountByParent.reserveCapacity(hierarchyEntries.count)
            parentById.reserveCapacity(hierarchyEntries.count)
            for entry in hierarchyEntries {
                if let parentId = entry.parentId {
                    childCountByParent[parentId, default: 0] += 1
                    parentById[entry.id] = parentId
                }
            }
            var depthById: [UUID: Int] = [:]
            depthById.reserveCapacity(hierarchyEntries.count)
            for entry in hierarchyEntries {
                var depth = 0
                var cursor = entry.parentId
                var visited: Set<UUID> = [entry.id]
                while let parentId = cursor, visited.insert(parentId).inserted {
                    depth += 1
                    cursor = parentById[parentId]
                }
                depthById[entry.id] = depth
            }
            return (childCountByParent, depthById)
        }()
        let workspaceCount = tabs.count
        let canCloseWorkspace = workspaceCount > 1
        let workspaceNumberShortcut = self.workspaceNumberShortcut
        let tabItemSettings = tabItemSettingsStore.snapshot
        let tabIndexById = Dictionary(uniqueKeysWithValues: tabs.enumerated().map {
            ($0.element.id, $0.offset)
        })
        let orderedSelectedTabs = tabs.filter { selectedTabIds.contains($0.id) }
        let selectedContextTargetIds = orderedSelectedTabs.map(\.id)
        let rowMetrics = SidebarRowMetrics.current
        let runningHelperCounts = agentSupervision.runningHelperCounts
        let finishedHelperCounts = agentSupervision.finishedHelperCounts
        let sidebarContent = VStack(spacing: 0) {
            // The traffic lights and toolbar controls sit above the list; the strip is
            // the toolbar's, so it drags and double-click zooms like any titlebar.
            Color.clear
                .frame(height: titlebarHeight)
                .allowsHitTesting(false)

            GeometryReader { proxy in
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            Button {
                                selection = .globalChat
                            } label: {
                                GlobalChatSidebarLabel()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, ChromeDensity.sidebarRowHorizontalPadding)
                                    .padding(.vertical, 7)
                                    .background {
                                        if selection == .globalChat {
                                            RoundedRectangle(cornerRadius: 7).fill(.quaternary)
                                        }
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("GlobalChatSidebarButton")
                            .accessibilityAddTraits(selection == .globalChat ? .isSelected : [])
                            .padding(.horizontal, 8)
                            .padding(.top, 8)

                            // Workspaces are bounded, so prefer a non-lazy stack here.
                            // LazyVStack + drag-state invalidations can recurse through layout.
                            VStack(spacing: tabRowSpacing) {
                                ForEach(visibleTabs, id: \.id) { tab in
                                    let index = tabIndexById[tab.id] ?? 0
                                    let usesSelectedContextMenuTargets = selectedTabIds.contains(tab.id)
                                    let contextMenuWorkspaceIds = usesSelectedContextMenuTargets
                                        ? selectedContextTargetIds
                                        : [tab.id]
                                    let showsWorktreeBadge = tab.worktreeParentWorkspaceId != nil
                                    let worktreeChildCount = childCountByParent[tab.id] ?? 0
                                    let latestNotification = notificationStore.latestNotification(forTabId: tab.id)
                                    TabItemView(
                                        tabManager: tabManager,
                                        notificationStore: notificationStore,
                                        tab: tab,
                                        index: index,
                                        // While Ultra or notifications fill the window, no workspace row looks selected.
                                        isActive: selection == .tabs && tabManager.selectedTabId == tab.id,
                                        workspaceShortcutDigit: WorkspaceShortcutMapper.digitForWorkspace(
                                            at: index,
                                            workspaceCount: workspaceCount
                                        ),
                                        workspaceShortcutModifierSymbol: workspaceNumberShortcut.numberedDigitHintPrefix,
                                        canCloseWorkspace: canCloseWorkspace,
                                        accessibilityWorkspaceCount: workspaceCount,
                                        unreadCount: notificationStore.unreadCount(forTabId: tab.id),
                                        latestNotificationText: {
                                            guard let notification = latestNotification else {
                                                return nil
                                            }
                                            let text = notification.body.isEmpty ? notification.title : notification.body
                                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                            return trimmed.isEmpty ? nil : trimmed
                                        }(),
                                        latestNotificationDate: latestNotification?.createdAt,
                                        rowSpacing: tabRowSpacing,
                                        setSelectionToTabs: { selection = .tabs },
                                        selectedTabIds: $selectedTabIds,
                                        lastSidebarSelectionIndex: $lastSidebarSelectionIndex,
                                        showsModifierShortcutHints: modifierKeyMonitor.isModifierPressed,
                                        dragAutoScrollController: dragAutoScrollController,
                                        draggedTabIdSnapshot: draggedTabId,
                                        dropIndicatorSnapshot: dropIndicator,
                                        draggedTabId: $draggedTabId,
                                        dropIndicator: $dropIndicator,
                                        contextMenuWorkspaceIds: contextMenuWorkspaceIds,
                                        settings: tabItemSettings,
                                        showsWorktreeBadge: showsWorktreeBadge,
                                        isWorktreeFolder: tab.isWorktreeFolder,
                                        isWorktreeFolderCollapsed: tab.isWorktreeFolderCollapsed,
                                        worktreeChildCount: worktreeChildCount,
                                        runningHelperCount: runningHelperCounts[tab.id] ?? 0,
                                        finishedHelperCount: finishedHelperCounts[tab.id] ?? 0,
                                        rowMetrics: rowMetrics
                                    )
                                    .equatable()
                                    .padding(
                                        .leading,
                                        CGFloat(depthById[tab.id] ?? 0) * 14
                                    )
                                    .id(tab.id)
                                }
                            }
                            .padding(.vertical, 8)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)

                            SidebarEmptyArea(
                                tabManager: tabManager,
                                rowSpacing: tabRowSpacing,
                                selection: $selection,
                                selectedTabIds: $selectedTabIds,
                                lastSidebarSelectionIndex: $lastSidebarSelectionIndex,
                                dragAutoScrollController: dragAutoScrollController,
                                draggedTabId: $draggedTabId,
                                dropIndicator: $dropIndicator
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(minHeight: proxy.size.height, alignment: .top)
                    }
                    .background(
                        SidebarScrollViewResolver { scrollView in
                            dragAutoScrollController.attach(scrollView: scrollView)
                        }
                        .frame(width: 0, height: 0)
                    )
                    .background(Color.clear)
                    .modifier(ClearScrollBackground())
                    .onAppear {
                        scrollSelectedWorkspaceIntoView(scrollProxy, animated: false)
                    }
                    .onChange(of: tabManager.selectedTabId) {
                        scrollSelectedWorkspaceIntoView(scrollProxy, animated: true)
                    }
                }
            }
            SidebarFooter(updateViewModel: updateViewModel, onSendFeedback: onSendFeedback)
                .frame(maxWidth: .infinity, alignment: .leading)
            // Clearance from the window's bottom-left corner curve so the last
            // footer row doesn't ride the radius.
            .padding(.bottom, 6)
            // Empty footer space (below/around the help, usage, and feedback controls)
            // drags the window; the buttons/rows above keep their own
            // clicks via the sibling hit-test walk in windowDragHandleShouldCaptureHit.
            .background(WindowDragHandleView())
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("Sidebar")

        ZStack {
            if usesBackdropSidebar {
                // The system sidebar split item draws the glass; no base plane.
                SidebarSurface(content: sidebarContent)
            } else {
                SidebarTerminalBasePlane()
                    .ignoresSafeArea()
                SidebarSurface(content: sidebarContent)
            }
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .background(
                WindowAccessor { window in
                    modifierKeyMonitor.setHostWindow(window)
                }
                .frame(width: 0, height: 0)
            )
        .onAppear {
            modifierKeyMonitor.start()
            draggedTabId = nil
            dropIndicator = nil
            SidebarDragLifecycleNotification.postStateDidChange(
                tabId: nil,
                reason: "sidebar_appear"
            )
        }
        .onDisappear {
            modifierKeyMonitor.stop()
            dragAutoScrollController.stop()
            dragFailsafeMonitor.stop()
            draggedTabId = nil
            dropIndicator = nil
            SidebarDragLifecycleNotification.postStateDidChange(
                tabId: nil,
                reason: "sidebar_disappear"
            )
        }
        .onChange(of: draggedTabId) { _, newDraggedTabId in
            SidebarDragLifecycleNotification.postStateDidChange(
                tabId: newDraggedTabId,
                reason: "drag_state_change"
            )
#if DEBUG
            dlog("sidebar.dragState.sidebar tab=\(debugShortSidebarTabId(newDraggedTabId))")
#endif
            if newDraggedTabId != nil {
                dragFailsafeMonitor.start {
                    SidebarDragLifecycleNotification.postClearRequest(reason: $0)
                }
                return
            }
            dragFailsafeMonitor.stop()
            dragAutoScrollController.stop()
            dropIndicator = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: SidebarDragLifecycleNotification.requestClear)) { notification in
            guard draggedTabId != nil else { return }
            let reason = SidebarDragLifecycleNotification.reason(from: notification)
#if DEBUG
            dlog("sidebar.dragClear tab=\(debugShortSidebarTabId(draggedTabId)) reason=\(reason)")
#endif
            draggedTabId = nil
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Scrolls the selected workspace into view by the minimum distance (nil anchor), so a row
    /// that is already fully visible does not move. Deferred one runloop turn so a workspace
    /// added in the same update has a laid-out row to target.
    private func scrollSelectedWorkspaceIntoView(_ scrollProxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.async {
            guard let selectedId = tabManager.selectedTabId else { return }
            let isFarJump: Bool = {
                guard let scrollView = dragAutoScrollController.scrollView,
                      let index = tabManager.tabs.firstIndex(where: { $0.id == selectedId }) else {
                    return false
                }
                let visibleRect = scrollView.contentView.documentVisibleRect
                let viewportHeight = max(visibleRect.height - titlebarHeight, 1)
                let estimatedRowPitch: CGFloat = 52
                let estimatedY = CGFloat(index) * estimatedRowPitch
                let distance = if estimatedY < visibleRect.minY {
                    visibleRect.minY - estimatedY
                } else if estimatedY > visibleRect.maxY {
                    estimatedY - visibleRect.maxY
                } else {
                    CGFloat(0)
                }
                return distance >= viewportHeight
            }()
            if animated, !isFarJump, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                withAnimation(.snappy(duration: 0.2)) {
                    scrollProxy.scrollTo(selectedId)
                }
            } else {
                scrollProxy.scrollTo(selectedId)
            }
        }
    }

    private func debugShortSidebarTabId(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        return String(id.uuidString.prefix(5))
    }
}

/// Owns its own settings reads so renaming the Global chat redraws only this row.
private struct GlobalChatSidebarLabel: View {
    @AppStorage(GlobalChatIdentity.nameKey) private var name = GlobalChatIdentity.defaultName
    @AppStorage(GlobalChatIdentity.emojiKey) private var emoji = GlobalChatIdentity.defaultEmoji

    var body: some View {
        let identity = GlobalChatIdentity(name: name, emoji: emoji)
        // Same icon slot, gap and title size as a workspace row, so the icons line up.
        HStack(spacing: SidebarRowMetrics.leadingIconGap) {
            Group {
                if identity.emoji.isEmpty {
                    UltraMark()
                } else {
                    Text(verbatim: identity.emoji).font(.system(size: 13))
                }
            }
            .frame(width: SidebarRowMetrics.leadingIconSlotWidth, height: SidebarRowMetrics.leadingIconSlotWidth)
            Text(verbatim: identity.name)
                .font(.system(size: ChromeDensity.sidebarTitleFontSize, weight: .semibold))
        }
    }
}
