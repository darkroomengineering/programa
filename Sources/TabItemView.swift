// TabItemView + its exclusive helper-view cluster. Do NOT touch TabItemView's
// Equatable conformance, its precomputed let parameters, or the .equatable() call
// site in VerticalTabsSidebar (Sources/VerticalTabsSidebar.swift) — see CLAUDE.md
// typing-latency-sensitive paths.
//
// TabItemView is internal (not private) so VerticalTabsSidebar, defined in
// Sources/VerticalTabsSidebar.swift, can construct it.

import AppKit
import Bonsplit
import Combine
import SwiftUI

private let sidebarVisiblePortLimit = 3

struct SidebarTrailingAccessorySlot<Content: View>: View {
    let minimumWidth: CGFloat
    let minimumHeight: CGFloat
    let alignment: Alignment
    let content: Content

    init(
        minimumWidth: CGFloat,
        minimumHeight: CGFloat,
        alignment: Alignment,
        @ViewBuilder content: () -> Content
    ) {
        self.minimumWidth = minimumWidth
        self.minimumHeight = minimumHeight
        self.alignment = alignment
        self.content = content()
    }

    var body: some View {
        content.frame(minWidth: minimumWidth, minHeight: minimumHeight, alignment: alignment)
    }
}

/// Density-tunable geometry for a single sidebar row. Built once per
/// `VerticalTabsSidebar.body` evaluation from `ChromeDensity` (see
/// `WindowChrome.swift`) and passed down so every row shares one snapshot
/// instead of re-reading `ChromeDensity` per row.
struct SidebarRowMetrics: Equatable {
    let verticalPadding: CGFloat
    let horizontalPadding: CGFloat
    let cornerRadius: CGFloat
    let titleFontSize: CGFloat

    /// Fixed leading column for the row's status glyphs (pin, worktree, unread), so
    /// every title starts at the same x whether or not a glyph is present. The
    /// footer's icon buttons share this column.
    static let leadingIconSlotWidth: CGFloat = 16
    static let leadingIconGap: CGFloat = 6
    /// Center of the leading icon column from the sidebar edge (8pt list edge +
    /// 8pt row padding + half the slot); the header controls mirror it trailing.
    static var trailingIconColumnCenter: CGFloat {
        8 + ChromeDensity.sidebarRowHorizontalPadding + leadingIconSlotWidth / 2
    }

    static var current: SidebarRowMetrics {
        SidebarRowMetrics(
            verticalPadding: ChromeDensity.sidebarRowVerticalPadding,
            horizontalPadding: ChromeDensity.sidebarRowHorizontalPadding,
            cornerRadius: ChromeDensity.sidebarRowCornerRadius,
            titleFontSize: ChromeDensity.sidebarTitleFontSize
        )
    }
}

enum SidebarTitle {
    /// Spinner frames agents put at the start of their terminal title: braille spinners,
    /// quarter-circle spinners, and Claude Code's star frames. An explicit set, so ordinary
    /// symbols such as "©" or "™" are never stripped.
    private static func isStatusGlyph(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2801...0x28FF, 0x25D0...0x25D3, 0x25F4...0x25F7,
             0x00B7, 0x2722, 0x2733, 0x2736, 0x273B, 0x273D:
            return true
        default:
            return false
        }
    }

    /// Drops one leading spinner glyph plus its following space ("◐ Fix tests" becomes
    /// "Fix tests"). A title made of the glyph alone is left as is.
    static func strippingLeadingStatusGlyph(_ title: String) -> String {
        guard let first = title.unicodeScalars.first,
              isStatusGlyph(first),
              let firstCharacter = title.first,
              firstCharacter.unicodeScalars.count == 1 || firstCharacter.unicodeScalars.dropFirst().allSatisfy({ $0.value == 0xFE0E }),
              title.dropFirst().first == " " else {
            return title
        }
        let rest = title.dropFirst(2)
        return rest.isEmpty ? title : String(rest)
    }
}

private enum SidebarWorktreeCreationResult: Sendable {
    case success(path: String, branch: String, checkout: WorktreeCheckout)
    case branchCheckedOut(path: String)
    case pathExists(path: String)
    case failure(message: String)
}

// PERF: TabItemView is Equatable so SwiftUI skips body re-evaluation when
// the parent rebuilds with unchanged values. Without this, every TabManager
// or NotificationStore publish causes ALL tab items to re-evaluate (~18% of
// main thread during typing). If you add new properties, update == below.
// Reactive workspace state inside the row must not rely on parent diffs alone:
// `.equatable()` can otherwise leave sidebar badges/details stale until an
// unrelated parent change sneaks through. Keep the workspace reference plain
// and bridge only sidebar-visible workspace changes into local state.
// Do NOT add @EnvironmentObject or new @Binding without updating ==.
// Do NOT remove .equatable() from the ForEach call site in VerticalTabsSidebar.
struct TabItemView: View, Equatable {
    private static let workspaceObservationCoalesceInterval: RunLoop.SchedulerTimeType.Stride = .milliseconds(40)

    // Closures, Bindings, and object references are excluded from ==
    // because they're recreated every parent eval. Render-affecting binding state
    // is supplied separately through immutable snapshots below.
    nonisolated static func == (lhs: TabItemView, rhs: TabItemView) -> Bool {
        lhs.tab === rhs.tab &&
        lhs.index == rhs.index &&
        lhs.isActive == rhs.isActive &&
        lhs.workspaceShortcutDigit == rhs.workspaceShortcutDigit &&
        lhs.workspaceShortcutModifierSymbol == rhs.workspaceShortcutModifierSymbol &&
        lhs.canCloseWorkspace == rhs.canCloseWorkspace &&
        lhs.accessibilityWorkspaceCount == rhs.accessibilityWorkspaceCount &&
        lhs.unreadCount == rhs.unreadCount &&
        lhs.latestNotificationText == rhs.latestNotificationText &&
        lhs.latestNotificationDate == rhs.latestNotificationDate &&
        lhs.rowSpacing == rhs.rowSpacing &&
        lhs.showsModifierShortcutHints == rhs.showsModifierShortcutHints &&
        lhs.contextMenuWorkspaceIds == rhs.contextMenuWorkspaceIds &&
        lhs.settings == rhs.settings &&
        lhs.showsWorktreeBadge == rhs.showsWorktreeBadge &&
        lhs.isWorktreeFolder == rhs.isWorktreeFolder &&
        lhs.isWorktreeFolderCollapsed == rhs.isWorktreeFolderCollapsed &&
        lhs.worktreeChildCount == rhs.worktreeChildCount &&
        lhs.runningHelperCount == rhs.runningHelperCount &&
        lhs.finishedHelperCount == rhs.finishedHelperCount &&
        lhs.rowMetrics == rhs.rowMetrics &&
        // Keep these immutable render snapshots last so `==` and body consume
        // the same drag state without reading Binding storage during typing.
        lhs.draggedTabIdSnapshot == rhs.draggedTabIdSnapshot &&
        lhs.dropIndicatorSnapshot == rhs.dropIndicatorSnapshot
    }

    // Use plain references instead of @EnvironmentObject to avoid subscribing
    // to ALL changes on these objects. Body reads use precomputed parameters;
    // action handlers use the plain references without triggering re-evaluation.
    let tabManager: TabManager
    let notificationStore: TerminalNotificationStore
    @Environment(\.colorScheme) private var colorScheme
    let tab: Workspace
    let index: Int
    let isActive: Bool
    let workspaceShortcutDigit: Int?
    let workspaceShortcutModifierSymbol: String
    let canCloseWorkspace: Bool
    let accessibilityWorkspaceCount: Int
    let unreadCount: Int
    let latestNotificationText: String?
    let latestNotificationDate: Date?
    let rowSpacing: CGFloat
    let setSelectionToTabs: () -> Void
    @Binding var selectedTabIds: Set<UUID>
    @Binding var lastSidebarSelectionIndex: Int?
    let showsModifierShortcutHints: Bool
    let dragAutoScrollController: SidebarDragAutoScrollController
    let draggedTabIdSnapshot: UUID?
    let dropIndicatorSnapshot: SidebarDropIndicator?
    // Mutation-only bindings; body rendering uses the immutable snapshots above.
    @Binding var draggedTabId: UUID?
    @Binding var dropIndicator: SidebarDropIndicator?
    let contextMenuWorkspaceIds: [UUID]
    let settings: SidebarTabItemSettingsSnapshot
    /// Set at creation time by `worktree.create`/`worktree.open` (`Workspace.worktreeParentWorkspaceId`).
    /// Precomputed by the caller (VerticalTabsSidebar) and included in `==` -- see the
    /// Equatable typing-latency contract at the top of this file. Do NOT read
    /// `tab.worktreeParentWorkspaceId` directly in `body`.
    let showsWorktreeBadge: Bool
    let isWorktreeFolder: Bool
    let isWorktreeFolderCollapsed: Bool
    let worktreeChildCount: Int
    /// Unfinished `runs_with_parent` helpers (Claude subagents), precomputed by the caller
    /// from `AgentSupervisionRegistry.runningHelperCounts` and included in `==`.
    let runningHelperCount: Int
    /// Finished `runs_with_parent` helpers not yet cleared, from
    /// `AgentSupervisionRegistry.finishedHelperCounts`; keeps the helpers line reachable.
    let finishedHelperCount: Int
    /// Precomputed by the caller (VerticalTabsSidebar) from `ChromeDensity` and
    /// included in `==` -- see the Equatable typing-latency contract at the
    /// top of this file.
    let rowMetrics: SidebarRowMetrics
    @State private var workspaceObservationGeneration: UInt64 = 0
    @State private var isHovering = false
    @State private var isShowingHelpers = false
    @State private var rowHeight: CGFloat = 1
    // Cached results of the expensive bonsplit tree walk + branch/dir/PR snapshot.
    // Updated only by the debounced detail-data publisher and onAppear —
    // NOT by immediate title changes or lightweight render telemetry.
    @State private var cachedBranchDirectoryLines: [VerticalBranchDirectoryLine] = []
    @State private var cachedPullRequestRows: [PullRequestDisplay] = []

    var isMultiSelected: Bool {
        selectedTabIds.contains(tab.id)
    }

    private var isBeingDragged: Bool {
        draggedTabIdSnapshot == tab.id
    }

    private var sidebarShortcutHintXOffset: Double {
        settings.sidebarShortcutHintXOffset
    }

    private var sidebarShortcutHintYOffset: Double {
        settings.sidebarShortcutHintYOffset
    }

    private var alwaysShowShortcutHints: Bool {
        settings.alwaysShowShortcutHints
    }

    private var sidebarShowGitBranch: Bool {
        settings.showsGitBranch
    }

    private var sidebarShowGitBranchIcon: Bool {
        settings.showsGitBranchIcon
    }

    private var activeTabIndicatorStyle: SidebarActiveTabIndicatorStyle {
        settings.activeTabIndicatorStyle
    }

    private var sidebarSelectionColorHex: String? {
        settings.selectionColorHex
    }

    private var sidebarNotificationBadgeColorHex: String? {
        settings.notificationBadgeColorHex
    }

    private var titleFontWeight: Font.Weight {
        .semibold
    }

    private var showsLeadingRail: Bool {
        explicitRailColor != nil
    }

    private var activeBorderLineWidth: CGFloat {
        switch activeTabIndicatorStyle {
        case .leftRail:
            return 0
        case .solidFill:
            return isActive ? 1.5 : 0
        }
    }

    private var activeBorderColor: Color {
        guard isActive else { return .clear }
        switch activeTabIndicatorStyle {
        case .leftRail:
            return .clear
        case .solidFill:
            return Color.primary.opacity(0.5)
        }
    }

    /// Only a user-chosen selection color needs a forced light foreground. The
    /// default selection is a translucent neutral wash, where standard adaptive
    /// primary/secondary text keeps contrast in both schemes (Maps-style).
    private var usesInvertedActiveForeground: Bool {
        isActive && sidebarSelectionColorHex != nil
    }

    private var activePrimaryTextColor: Color {
        usesInvertedActiveForeground
            ? Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: 1.0))
            : .primary
    }

    private func activeSecondaryColor(_ opacity: Double = 0.75) -> Color {
        usesInvertedActiveForeground
            ? Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: CGFloat(opacity)))
            : .secondary
    }

    private var activeUnreadBadgeFillColor: Color {
        if let hex = sidebarNotificationBadgeColorHex, let nsColor = NSColor(hex: hex) {
            return Color(nsColor: nsColor)
        }
        return usesInvertedActiveForeground ? Color.white.opacity(0.25) : programaAccentColor()
    }

    // MARK: - Agent status badge (issue #164, v1 hook tier)
    //
    // Worst-of aggregate across every surface in this workspace (a single blocked surface
    // makes the whole tab read as blocked). Fed exclusively by installed lifecycle hooks
    // (Claude Code / Codex / OpenCode) via `Workspace.panelAgentStates` — no in-body
    // subscription needed: `tab` is read directly (same pattern as `tab.progress` /
    // `tab.isPinned` above), and `panelAgentStates` is already wired into
    // `sidebarRenderStateObservationPublisher` (Workspace.swift), so `.onReceive`
    // below already triggers the re-render this relies on. No change to
    // TabItemView's Equatable conformance or precomputed `let` parameters is
    // needed or should be made — see CLAUDE.md typing-latency-sensitive paths.
    private var agentIndicator: SidebarAgentIndicator? {
        SidebarAgentIndicator.make(for: tab)
    }

    /// Program-set titles lose a leading spinner glyph only while the agent status shows that
    /// state; without it the glyph is the row's only activity sign. A title the user
    /// typed is shown exactly as written.
    private func sidebarDisplayTitle(indicator: SidebarAgentIndicator?) -> String {
        guard tab.customTitle == nil, indicator != nil else { return tab.title }
        return SidebarTitle.strippingLeadingStatusGlyph(tab.title)
    }

    /// Status entry keys/values that duplicate agent state in the metadata rows.
    /// Filtered out at render time so older CLI builds that still send them don't double up
    /// with the agent status line.
    private static let agentStateStatusKeys: Set<String> = ["claude_code", "codex", "opencode"]
    private static let agentStateStatusValues: Set<String> = ["Running", "Waiting", "Needs input", "Idle"]

    private func agentIndicatorTintColor(_ indicator: SidebarAgentIndicator) -> Color {
        switch indicator.tint {
        case .blocked: return .red
        case .working: return programaAccentColor()
        // The badge backing is the window color, so the inverted selected-row foreground would vanish on it.
        case .idle: return .secondary
        case .done: return .green
        case .error: return .red
        }
    }

    private func agentStatusPill(_ indicator: SidebarAgentIndicator) -> some View {
        let tint = agentIndicatorTintColor(indicator)
        return HStack(spacing: 3) {
            Image(systemName: indicator.systemImage)
                .font(.system(size: ChromeScale.captionFontSize, weight: .medium))
                .accessibilityHidden(true)
            Text(indicator.label)
                .font(.system(size: ChromeScale.captionFontSize))
                .lineLimit(1)
        }
        .foregroundColor(tint)
        .opacity(indicator.isStale ? 0.55 : 1)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        // The tints (accent blue, green, red) can match the selected row's fill or the
        // wallpaper behind the glass, so the pill carries its own backing: a translucent
        // window-tinted fill that still lets the glass through, with a Liquid Glass-style rim.
        .background(
            Capsule(style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.8))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.38), .white.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                )
        )
        .fixedSize(horizontal: true, vertical: false)
        .safeHelp(indicator.label)
    }

    private var activeProgressTrackColor: Color {
        usesInvertedActiveForeground ? Color.white.opacity(0.15) : Color.secondary.opacity(0.2)
    }

    private var activeProgressFillColor: Color {
        usesInvertedActiveForeground ? Color.white.opacity(0.8) : programaAccentColor()
    }

    private var shortcutHintEmphasis: Double {
        usesInvertedActiveForeground ? 1.0 : 0.9
    }

    private var showCloseButton: Bool {
        (isHovering || isActive) && canCloseWorkspace && !(showsModifierShortcutHints || alwaysShowShortcutHints)
    }

    /// The close button or shortcut hint shows without hover, so the elapsed time steps left
    /// of it. Hover is left out on purpose: the time hides on hover, and keying this on hover
    /// would shift the title's fade edge the moment the pointer enters the row.
    private var showsTrailingAccessory: Bool {
        showsWorkspaceShortcutHint
            || (isActive && canCloseWorkspace && !(showsModifierShortcutHints || alwaysShowShortcutHints))
    }

    private var workspaceShortcutLabel: String? {
        guard let workspaceShortcutDigit else { return nil }
        return "\(workspaceShortcutModifierSymbol)\(workspaceShortcutDigit)"
    }

    private var showsWorkspaceShortcutHint: Bool {
        (showsModifierShortcutHints || alwaysShowShortcutHints) && workspaceShortcutLabel != nil
    }

    private var trailingAccessoryWidth: CGFloat {
        SidebarTrailingAccessoryWidthPolicy.width(
            canCloseWorkspace: canCloseWorkspace,
            showsWorkspaceShortcutHint: showsWorkspaceShortcutHint,
            workspaceShortcutLabel: workspaceShortcutLabel,
            debugXOffset: sidebarShortcutHintXOffset
        )
    }

    // Read imperatively instead of @Environment(\.accessibilityReduceMotion): this
    // struct's Equatable conformance and typing-latency contract (CLAUDE.md) forbid
    // adding environment/observed properties that would need to join `==`.
    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Height of the title line; the leading icon centers on it.
    private static let titleLineHeight: CGFloat = 18

    private struct RowStatus {
        enum Source { case agent, notification, log }
        let text: String
        let source: Source
        /// Shown as a glyph beside the text when the agent state is what the line describes.
        let indicator: SidebarAgentIndicator?
        let date: Date?
    }

    private func rowStatus(indicator: SidebarAgentIndicator?) -> RowStatus? {
        if let indicator, indicator.tint == .working || indicator.tint == .blocked {
            return RowStatus(text: indicator.label, source: .agent, indicator: indicator, date: indicator.lastEventAt)
        }
        if let latestNotificationText {
            return RowStatus(text: latestNotificationText, source: .notification, indicator: nil, date: latestNotificationDate)
        }
        if let indicator {
            return RowStatus(text: indicator.label, source: .agent, indicator: indicator, date: indicator.lastEventAt)
        }
        if let latestLog = tab.logEntries.last {
            return RowStatus(text: latestLog.message, source: .log, indicator: nil, date: latestLog.timestamp)
        }
        return nil
    }

    /// The program in the workspace: the reporting agent's logo, else a terminal glyph.
    /// Worktree folder rows keep their collapse control here instead.
    @ViewBuilder
    private func leadingIcon(indicator: SidebarAgentIndicator?) -> some View {
        let worktreeFolderTooltip = String(localized: "sidebar.worktreeFolder.tooltip", defaultValue: "Worktree folder")
        if isWorktreeFolder {
            if worktreeChildCount > 0 {
                Button {
                    tabManager.setWorktreeFolderCollapsed(
                        tab,
                        collapsed: !isWorktreeFolderCollapsed
                    )
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isWorktreeFolderCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: ChromeScale.captionFontSize, weight: .semibold))
                        Image(systemName: "folder.fill")
                            .font(.system(size: ChromeScale.leadingIconSize, weight: .medium))
                    }
                    .foregroundColor(activeSecondaryColor(0.78))
                    .frame(height: 20)
                }
                .buttonStyle(.plain)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .padding(.horizontal, -12)
                .padding(.vertical, -12)
                .safeHelp(worktreeFolderTooltip)
                .accessibilityLabel(Text(worktreeFolderTooltip))
            } else {
                Image(systemName: "folder")
                    .font(.system(size: ChromeScale.leadingIconSize, weight: .medium))
                    .foregroundColor(activeSecondaryColor(0.78))
                    .safeHelp(worktreeFolderTooltip)
                    .accessibilityLabel(Text(worktreeFolderTooltip))
            }
        } else if case .asset(let name)? = indicator?.agentIcon {
            Image(name, bundle: .main)
                .resizable()
                .scaledToFit()
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
        } else if let agentIcon = indicator?.agentIcon, let image = AgentIconImageResolver.image(for: agentIcon) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: ChromeScale.leadingIconSize, weight: .medium))
                .foregroundColor(activeSecondaryColor(0.75))
                .accessibilityHidden(true)
        }
    }

    /// Opens the row's context menu from the hover `•••` button, at the pointer.
    private func showRowMenu() {
        #if DEBUG
        dlog("sidebar.contextMenu.open workspace=\(tab.id.uuidString.prefix(5)) targets=\(contextMenuWorkspaceIds.count) method=moreButton")
        #endif
        buildWorkspaceContextMenu(colorScheme: colorScheme)
            .popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    var body: some View {
        let _ = workspaceObservationGeneration
        let closeWorkspaceTooltip = String(localized: "sidebar.closeWorkspace.tooltip", defaultValue: "Close Workspace")
        let protectedWorkspaceTooltip = String(
            localized: "sidebar.pinnedWorkspaceProtected.tooltip",
            defaultValue: "Pinned workspace. Closing requires confirmation."
        )
        let closeButtonTooltip = tab.isPinned
            ? protectedWorkspaceTooltip
            : KeyboardShortcutSettings.Action.closeWorkspace.tooltip(closeWorkspaceTooltip)
        let worktreeBadgeTooltip = String(localized: "sidebar.worktreeBadge.tooltip", defaultValue: "Git worktree workspace")
        let worktreeBadgeAccessibilityLabel = String(localized: "sidebar.worktreeBadge.accessibilityLabel", defaultValue: "Git worktree workspace")
        let accessibilityHintText = String(localized: "sidebar.workspace.accessibilityHint", defaultValue: "Activate to focus this workspace. Drag to reorder, or use Move Up and Move Down actions.")
        let moveUpActionText = String(localized: "sidebar.workspace.moveUpAction", defaultValue: "Move Up")
        let moveDownActionText = String(localized: "sidebar.workspace.moveDownAction", defaultValue: "Move Down")
        // Read from cache — updated only by the debounced publisher and onAppear.
        // Title-keystroke re-renders skip this tree walk.
        let branchDirectoryLines: [VerticalBranchDirectoryLine] = cachedBranchDirectoryLines.compactMap {
            $0.droppingRedundantDirectory(title: tab.title)
        }
        let pullRequestRows: [PullRequestDisplay] = cachedPullRequestRows
        let branchLinesContainBranch = sidebarShowGitBranch && branchDirectoryLines.contains { $0.branch != nil }

        let indicator = agentIndicator
        let status = rowStatus(indicator: indicator)
        let moreActionsLabel = String(localized: "sidebar.workspace.moreActions", defaultValue: "More Actions")

        HStack(alignment: .top, spacing: SidebarRowMetrics.leadingIconGap) {
            leadingIcon(indicator: indicator)
                .frame(minWidth: SidebarRowMetrics.leadingIconSlotWidth, minHeight: Self.titleLineHeight, alignment: .center)

            VStack(alignment: .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        let displayTitle = sidebarDisplayTitle(indicator: indicator)
                        Text(displayTitle)
                            .font(.system(size: rowMetrics.titleFontSize, weight: titleFontWeight))
                            .foregroundColor(activePrimaryTextColor)
                            .modifier(SidebarTrailingFade())
                            .layoutPriority(0)
                            .safeHelp(displayTitle)

                        if showsWorktreeBadge && !isWorktreeFolder {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: ChromeScale.secondaryFontSize, weight: .medium))
                                .foregroundColor(activeSecondaryColor(0.7))
                                .safeHelp(worktreeBadgeTooltip)
                                .accessibilityLabel(Text(worktreeBadgeAccessibilityLabel))
                                .layoutPriority(1)
                        }

                        if tab.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: ChromeScale.secondaryFontSize, weight: .medium))
                                .foregroundColor(activeSecondaryColor(0.8))
                                .safeHelp(protectedWorkspaceTooltip)
                                .layoutPriority(1)
                        }

                        if unreadCount > 0 {
                            ZStack {
                                Circle()
                                    .fill(activeUnreadBadgeFillColor)
                                Text("\(unreadCount)")
                                    .font(.system(size: ChromeScale.badgeFontSize, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundColor(.white)
                            }
                            .frame(width: 16, height: 16)
                            .layoutPriority(1)
                        }

                        // The elapsed time sits flush right while the trailing controls are hidden.
                        // On hover the `•••` menu replaces it; both swap instantly.
                        ZStack(alignment: .trailing) {
                            if let since = status?.date {
                                SidebarElapsedTimeLabel(since: since, color: activeSecondaryColor(0.7))
                                    .padding(.trailing, showsTrailingAccessory ? trailingAccessoryWidth + 4 : 0)
                                    .opacity(isHovering ? 0 : 1)
                            }
                            HStack(spacing: 4) {
                                Button(action: { showRowMenu() }) {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: ChromeScale.controlIconSize, weight: .regular))
                                        .foregroundColor(activeSecondaryColor(0.8))
                                        .frame(width: ChromeScale.minimumHitTarget, height: ChromeScale.minimumHitTarget)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .frame(width: ChromeScale.minimumHitTarget, height: 16)
                                .safeHelp(moreActionsLabel)
                                .accessibilityLabel(Text(moreActionsLabel))
                                .opacity(isHovering ? 1 : 0)
                                .allowsHitTesting(isHovering)

                                SidebarTrailingAccessorySlot(
                                    minimumWidth: trailingAccessoryWidth,
                                    minimumHeight: 16,
                                    alignment: .trailing
                                ) {
                                    ZStack(alignment: .trailing) {
                                        Button(action: {
                                            #if DEBUG
                                            dlog("sidebar.close workspace=\(tab.id.uuidString.prefix(5)) method=button")
                                            #endif
                                            tabManager.closeWorkspaceWithConfirmation(tab)
                                        }) {
                                            Image(systemName: "xmark")
                                                .font(.system(size: ChromeScale.closeIconSize, weight: .semibold))
                                                .foregroundColor(activeSecondaryColor(0.7))
                                                .frame(width: ChromeScale.minimumHitTarget, height: ChromeScale.minimumHitTarget)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .safeHelp(closeButtonTooltip)
                                        .accessibilityLabel(Text(closeWorkspaceTooltip))
                                        .frame(width: SidebarTrailingAccessoryWidthPolicy.closeButtonWidth, height: 16, alignment: .center)
                                        .opacity(showCloseButton && !showsWorkspaceShortcutHint ? 1 : 0)
                                        .allowsHitTesting(showCloseButton && !showsWorkspaceShortcutHint)

                                        if showsWorkspaceShortcutHint, let workspaceShortcutLabel {
                                            ShortcutHintPill(emphasis: shortcutHintEmphasis) {
                                                Text(workspaceShortcutLabel)
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                                    .monospacedDigit()
                                                    .foregroundColor(activePrimaryTextColor)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                            }
                                                .offset(
                                                    x: ShortcutHintDebugSettings.clamped(sidebarShortcutHintXOffset),
                                                    y: ShortcutHintDebugSettings.clamped(sidebarShortcutHintYOffset)
                                                )
                                                .transition(.opacity)
                                        }
                                    }
                                    .animation(.easeOut(duration: 0.14), value: showsModifierShortcutHints || alwaysShowShortcutHints)
                                }
                            }
                        }
                        .layoutPriority(1)
                    }
                    .frame(minHeight: Self.titleLineHeight)

                    // One status line: agent state while it works or waits, else the latest
                    // message, else the agent's resting state, else the latest log line.
                    if let status, let statusIndicator = status.indicator {
                        agentStatusPill(statusIndicator)
                    } else if let status {
                        Text(status.text)
                            .font(.system(size: ChromeScale.secondaryFontSize))
                            .foregroundColor(activeSecondaryColor(0.8))
                            .modifier(SidebarTrailingFade())
                            .safeHelp(status.text)
                    }
                }

                if let description = tab.customDescription {
                    SidebarWorkspaceDescriptionText(
                        markdown: description,
                        isActive: usesInvertedActiveForeground
                    )
                    .id(description)
                }

                if runningHelperCount > 0 || finishedHelperCount > 0 {
                    Button(action: {
                        isShowingHelpers.toggle()
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "person.2")
                                .font(.system(size: ChromeScale.captionFontSize))
                                .accessibilityHidden(true)
                            Text(helperLineLabel)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: ChromeScale.captionFontSize, weight: .semibold))
                                .accessibilityHidden(true)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: ChromeScale.captionFontSize))
                        .foregroundColor(activeSecondaryColor(0.8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .safeHelp(String(localized: "sidebar.helpers.show", defaultValue: "Show helpers and their reports"))
                    .popover(isPresented: $isShowingHelpers, arrowEdge: .trailing) {
                        AgentHelpersPopover(workspace: tab)
                    }
                }

                let metadataEntries = visibleStatusEntries
                let metadataBlocks = tab.sidebarMetadataBlocksInDisplayOrder()
                if !metadataEntries.isEmpty {
                    SidebarMetadataRows(
                        entries: metadataEntries,
                        isActive: usesInvertedActiveForeground,
                        onFocus: { updateSelection() }
                    )
                    .transition(.opacity)
                }
                if !metadataBlocks.isEmpty {
                    SidebarMetadataMarkdownBlocks(
                        blocks: metadataBlocks,
                        isActive: usesInvertedActiveForeground,
                        onFocus: { updateSelection() }
                    )
                    .transition(.opacity)
                }

                if status?.source != .log, let latestLog = tab.logEntries.last {
                    HStack(spacing: 4) {
                        Image(systemName: logLevelIcon(latestLog.level))
                            .font(.system(size: ChromeScale.captionFontSize))
                            .foregroundColor(logLevelColor(latestLog.level, isActive: usesInvertedActiveForeground))
                        Text(latestLog.message)
                            .font(.system(size: ChromeScale.captionFontSize))
                            .foregroundColor(activeSecondaryColor(0.8))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .transition(.opacity)
                }

                if let progress = tab.progress {
                    VStack(alignment: .leading, spacing: 2) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(activeProgressTrackColor)
                                Capsule()
                                    .fill(activeProgressFillColor)
                                    .frame(width: max(0, geo.size.width * CGFloat(progress.value)))
                            }
                        }
                        .frame(height: 3)

                        if let label = progress.label {
                            Text(label)
                                .font(.system(size: ChromeScale.captionFontSize))
                                .foregroundColor(activeSecondaryColor(0.6))
                                .lineLimit(1)
                        }
                    }
                    .transition(.opacity)
                }

                if !branchDirectoryLines.isEmpty {
                    HStack(alignment: .top, spacing: 3) {
                        if sidebarShowGitBranchIcon, branchLinesContainBranch {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: ChromeScale.captionFontSize))
                                .foregroundColor(activeSecondaryColor(0.6))
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(branchDirectoryLines.enumerated()), id: \.offset) { _, line in
                                HStack(spacing: 3) {
                                    if let branch = line.branch {
                                        Text(branch)
                                            .font(.system(size: ChromeScale.captionFontSize, design: .monospaced))
                                            .foregroundColor(activeSecondaryColor(0.75))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                    if line.branch != nil, line.directory != nil {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 3))
                                            .foregroundColor(activeSecondaryColor(0.6))
                                            .padding(.horizontal, 1)
                                    }
                                    if let directory = line.directory {
                                        Text(directory)
                                            .font(.system(size: ChromeScale.captionFontSize, design: .monospaced))
                                            .foregroundColor(activeSecondaryColor(0.75))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                }
                            }
                        }
                    }
                }

                if !pullRequestRows.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(pullRequestRows) { pullRequest in
                            Button(action: {
                                openPullRequestLink(pullRequest.url)
                            }) {
                                HStack(spacing: 4) {
                                    PullRequestStatusIcon(
                                        status: pullRequest.status,
                                        color: pullRequestForegroundColor
                                    )
                                    Text("\(pullRequest.label) #\(pullRequest.number)")
                                        .underline()
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Text(pullRequestStatusLabel(pullRequest.status, checks: pullRequest.checks))
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .font(.system(size: ChromeScale.captionFontSize, weight: .semibold))
                                .foregroundColor(pullRequestForegroundColor)
                            }
                            .buttonStyle(.plain)
                            .safeHelp(String(localized: "sidebar.pullRequest.openTooltip", defaultValue: "Open \(pullRequest.label) #\(pullRequest.number)"))
                        }
                    }
                }

                // Pending reviews: every distinct diff for this workspace; identical mirrors collapse
                // within the same authorized project and revision while preserving all source choices.
                // Click-only, rechecked before opening, never sends, approves, or merges automatically.
                let pendingReviews = tab.pendingReviewItems
                if !pendingReviews.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(pendingReviews) { item in
                            if item.isCollapsedMirror {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Image(systemName: "plus.forwardslash.minus")
                                            .font(.system(size: ChromeScale.captionFontSize, weight: .semibold))
                                            .accessibilityHidden(true)
                                        Text(reviewNudgeFileCountLabel(item.revision.fileCount))
                                            .lineLimit(1)
                                        Text(verbatim: "·")
                                            .accessibilityHidden(true)
                                        Text(PendingReviewAccessibilityFormatter.mirrorCountLabel(item.sources.count))
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .font(.system(size: ChromeScale.captionFontSize, weight: .semibold))
                                    .foregroundColor(pullRequestForegroundColor)

                                    ForEach(item.sources) { source in
                                        Button(action: {
                                            openPendingReview(item: item, source: source)
                                        }) {
                                            HStack(spacing: 4) {
                                                Text(source.surfaceTitle ?? source.workspaceTitle)
                                                    .lineLimit(1)
                                                    .truncationMode(.tail)
                                                Text(verbatim: "·")
                                                    .accessibilityHidden(true)
                                                Text(String(localized: "sidebar.reviewNudge.action", defaultValue: "Review"))
                                                    .underline()
                                                    .lineLimit(1)
                                                Spacer(minLength: 0)
                                            }
                                            .font(.system(size: ChromeScale.captionFontSize, weight: .medium))
                                            .foregroundColor(pullRequestForegroundColor)
                                            .padding(.leading, 12)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(PendingReviewAccessibilityFormatter.rowLabel(for: item, source: source))
                                        .accessibilityHint(PendingReviewAccessibilityFormatter.reopenHint())
                                        .safeHelp(String(localized: "sidebar.reviewNudge.tooltip", defaultValue: "Open the review panel for these changes"))
                                    }
                                }
                            } else {
                                let source = item.primarySource
                                Button(action: {
                                    openPendingReview(item: item, source: source)
                                }) {
                                    HStack(spacing: 4) {
                                        Image(systemName: "plus.forwardslash.minus")
                                            .font(.system(size: ChromeScale.captionFontSize, weight: .semibold))
                                            .accessibilityHidden(true)
                                        Text(reviewNudgeFileCountLabel(item.revision.fileCount))
                                            .lineLimit(1)
                                        if pendingReviews.count > 1,
                                           let surfaceTitle = source.surfaceTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                                           !surfaceTitle.isEmpty {
                                            Text(verbatim: "·")
                                                .accessibilityHidden(true)
                                            Text(surfaceTitle)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                        Text(verbatim: "·")
                                            .accessibilityHidden(true)
                                        Text(String(localized: "sidebar.reviewNudge.action", defaultValue: "Review"))
                                            .underline()
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .font(.system(size: ChromeScale.captionFontSize, weight: .semibold))
                                    .foregroundColor(pullRequestForegroundColor)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(PendingReviewAccessibilityFormatter.rowLabel(for: item, source: source))
                                .accessibilityHint(PendingReviewAccessibilityFormatter.reopenHint())
                                .safeHelp(String(localized: "sidebar.reviewNudge.tooltip", defaultValue: "Open the review panel for these changes"))
                            }
                        }
                    }
                }

                trackedJobsAndPorts
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: tab.logEntries.count)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: tab.progress != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: tab.metadataBlocks.count)
        .padding(.leading, showsWorktreeBadge ? 14 : 0)
        .padding(.horizontal, rowMetrics.horizontalPadding)
        .padding(.vertical, rowMetrics.verticalPadding)
        .background(
            SidebarRowFill(
                baseColor: backgroundColor,
                isRaised: usesRaisedSelection,
                isHovered: isHovering && !isActive && !isMultiSelected,
                cornerRadius: rowMetrics.cornerRadius
            )
                .overlay {
                    RoundedRectangle(cornerRadius: rowMetrics.cornerRadius, style: .continuous)
                        .strokeBorder(activeBorderColor, lineWidth: activeBorderLineWidth)
                }
                .overlay(alignment: .leading) {
                    if showsLeadingRail {
                        // The vertical inset keeps the rail on the straight part of the
                        // row edge, clear of the continuous corner curve.
                        Capsule(style: .continuous)
                            .fill(railColor)
                            .frame(width: 3)
                            .padding(.leading, 3)
                            .padding(.vertical, 6)
                    }
                }
        )
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        rowHeight = max(proxy.size.height, 1)
                    }
                    .onChange(of: proxy.size.height) { _, newHeight in
                        rowHeight = max(newHeight, 1)
                    }
            }
        }
        .contentShape(Rectangle())
        .opacity(isBeingDragged ? 0.6 : 1)
        .overlay {
            MiddleClickCapture {
                #if DEBUG
                dlog("sidebar.close workspace=\(tab.id.uuidString.prefix(5)) method=middleClick")
                #endif
                tabManager.closeWorkspaceWithConfirmation(tab)
            }
        }
        .overlay {
            // Native AppKit context menu, built from live state at click time. Do not
            // use SwiftUI's `.contextMenu` here: this row's body re-evaluates as often
            // as every 40ms (`workspaceObservationGeneration`, hover, param changes),
            // SwiftUI rebuilds an open `.contextMenu` on each re-evaluation, and macOS
            // closes the menu and any open submenu (e.g. Workspace Color) when it does.
            SidebarRowContextMenuCapture {
                #if DEBUG
                dlog("sidebar.contextMenu.open workspace=\(tab.id.uuidString.prefix(5)) targets=\(contextMenuWorkspaceIds.count)")
                #endif
                return buildWorkspaceContextMenu(colorScheme: colorScheme)
            }
        }
        .overlay(alignment: .top) {
            if showsCenteredTopDropIndicator {
                Rectangle()
                    .fill(programaAccentColor())
                    .frame(height: 2)
                    .padding(.horizontal, 8)
                    .offset(y: index == 0 ? 0 : -(rowSpacing / 2))
            }
        }
        .onReceive(
            tab.sidebarImmediateObservationPublisher
                .receive(on: RunLoop.main)
        ) { _ in
#if DEBUG
            let description = tab.customDescription ?? ""
            dlog(
                "sidebar.row.invalidate workspace=\(tab.id.uuidString.prefix(8)) " +
                "source=immediate " +
                "title=\"\(debugCommandPaletteTextPreview(tab.title))\" " +
                "descLen=\((description as NSString).length) " +
                "desc=\"\(debugCommandPaletteTextPreview(description))\""
            )
#endif
            workspaceObservationGeneration &+= 1
        }
        .onReceive(
            tab.sidebarRenderStateObservationPublisher
                .receive(on: RunLoop.main)
                // Sidebar telemetry can arrive as a short burst. Coalesce it so
                // the row redraws once with the settled state instead of blinking.
                .debounce(for: Self.workspaceObservationCoalesceInterval, scheduler: RunLoop.main)
        ) { _ in
#if DEBUG
            let description = tab.customDescription ?? ""
            dlog(
                "sidebar.row.invalidate workspace=\(tab.id.uuidString.prefix(8)) " +
                "source=render-state " +
                "title=\"\(debugCommandPaletteTextPreview(tab.title))\" " +
                "descLen=\((description as NSString).length) " +
                "desc=\"\(debugCommandPaletteTextPreview(description))\""
            )
#endif
            workspaceObservationGeneration &+= 1
        }
        .onReceive(
            tab.sidebarDetailDataObservationPublisher
                .receive(on: RunLoop.main)
                // Directory, branch, PR, and panel-topology updates often settle
                // together at prompt time. Rebuild their shared snapshot once.
                .debounce(for: Self.workspaceObservationCoalesceInterval, scheduler: RunLoop.main)
        ) { _ in
#if DEBUG
            let description = tab.customDescription ?? ""
            dlog(
                "sidebar.row.invalidate workspace=\(tab.id.uuidString.prefix(8)) " +
                "source=detail-data " +
                "title=\"\(debugCommandPaletteTextPreview(tab.title))\" " +
                "descLen=\((description as NSString).length) " +
                "desc=\"\(debugCommandPaletteTextPreview(description))\""
            )
#endif
            // Refresh expensive caches (tree walk, branch/dir/PR) before
            // signalling a redraw. Immediate title changes and lightweight
            // render telemetry intentionally skip this work.
            recomputeSidebarDetailCache()
            workspaceObservationGeneration &+= 1
        }
        .onDrag {
            #if DEBUG
            dlog("sidebar.onDrag tab=\(tab.id.uuidString.prefix(5))")
            #endif
            draggedTabId = tab.id
            dropIndicator = nil
            return SidebarTabDragPayload.provider(for: tab.id)
        }
        .internalOnlyTabDrag()
        .onDrop(of: SidebarTabDragPayload.dropContentTypes, delegate: SidebarTabDropDelegate(
            targetTabId: tab.id,
            tabManager: tabManager,
            draggedTabId: $draggedTabId,
            selectedTabIds: $selectedTabIds,
            lastSidebarSelectionIndex: $lastSidebarSelectionIndex,
            targetRowHeight: rowHeight,
            dragAutoScrollController: dragAutoScrollController,
            dropIndicator: $dropIndicator
        ))
        .onDrop(of: BonsplitTabDragPayload.dropContentTypes, delegate: SidebarBonsplitTabDropDelegate(
            targetWorkspaceId: tab.id,
            tabManager: tabManager,
            selectedTabIds: $selectedTabIds,
            lastSidebarSelectionIndex: $lastSidebarSelectionIndex
        ))
        .onTapGesture {
            updateSelection()
        }
        // Hover tracking lives in a leaf view that captures only the state
        // binding. An `.onHover` closure here captures the whole row value,
        // including `tab`, and SwiftUI's context-menu responder tree kept
        // those closures alive after the row was gone: closed Workspace
        // objects stayed resident (7 live for 1 open workspace in a heap dump).
        .background(SidebarRowHoverProbe(isHovering: $isHovering))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityTitle))
        .accessibilityAddTraits(isActive || isMultiSelected ? .isSelected : [])
        .accessibilityIdentifier("sidebarWorkspace.\(tab.id.uuidString)")
        .accessibilityHint(Text(accessibilityHintText))
        .accessibilityAction(named: Text(moveUpActionText)) {
            moveBy(-1)
        }
        .accessibilityAction(named: Text(moveDownActionText)) {
            moveBy(1)
        }
        .onAppear {
            // Prime the cache so branch/dir/PR rows appear immediately,
            // before the first debounced publisher fires.
            recomputeSidebarDetailCache()
        }
    }

    private func contextMenuLabel(multi: String, single: String, isMulti: Bool) -> String {
        isMulti ? multi : single
    }

    /// Shows a `StoredShortcut` on an `NSMenuItem`. Chorded shortcuts have no single
    /// menu-item key equivalent, so they show none.
    private func applyShortcut(_ shortcut: StoredShortcut, to item: NSMenuItem) {
        guard let key = shortcut.menuItemKeyEquivalent else { return }
        item.keyEquivalent = key
        item.keyEquivalentModifierMask = shortcut.modifierFlags
    }

    /// Builds the sidebar row's context menu from live state at click time.
    private func buildWorkspaceContextMenu(colorScheme: ColorScheme) -> NSMenu {
        let targetIds = contextMenuWorkspaceIds
        let isMulti = targetIds.count > 1
        let menu = NSMenu()
        menu.autoenablesItems = false

        let shouldPin = !tab.isPinned
        let pinLabel = shouldPin
            ? contextMenuLabel(
                multi: String(localized: "contextMenu.pinWorkspaces", defaultValue: "Pin Workspaces"),
                single: String(localized: "contextMenu.pinWorkspace", defaultValue: "Pin Workspace"),
                isMulti: isMulti)
            : contextMenuLabel(
                multi: String(localized: "contextMenu.unpinWorkspaces", defaultValue: "Unpin Workspaces"),
                single: String(localized: "contextMenu.unpinWorkspace", defaultValue: "Unpin Workspace"),
                isMulti: isMulti)
        let closeLabel = contextMenuLabel(
            multi: String(localized: "contextMenu.closeWorkspaces", defaultValue: "Close Workspaces"),
            single: String(localized: "contextMenu.closeWorkspace", defaultValue: "Close Workspace"),
            isMulti: isMulti)
        let markReadLabel = contextMenuLabel(
            multi: String(localized: "contextMenu.markWorkspacesRead", defaultValue: "Mark Workspaces as Read"),
            single: String(localized: "contextMenu.markWorkspaceRead", defaultValue: "Mark Workspace as Read"),
            isMulti: isMulti)
        let markUnreadLabel = contextMenuLabel(
            multi: String(localized: "contextMenu.markWorkspacesUnread", defaultValue: "Mark Workspaces as Unread"),
            single: String(localized: "contextMenu.markWorkspaceUnread", defaultValue: "Mark Workspace as Unread"),
            isMulti: isMulti)
        let clearLatestNotificationLabel = contextMenuLabel(
            multi: String(localized: "contextMenu.clearLatestNotifications", defaultValue: "Clear Latest Notifications"),
            single: String(localized: "contextMenu.clearLatestNotification", defaultValue: "Clear Latest Notification"),
            isMulti: isMulti)
        let renameWorkspaceShortcut = KeyboardShortcutSettings.shortcut(for: .renameWorkspace)
        let editWorkspaceDescriptionShortcut = KeyboardShortcutSettings.shortcut(for: .editWorkspaceDescription)
        let closeWorkspaceShortcut = KeyboardShortcutSettings.shortcut(for: .closeWorkspace)

        menu.addItem(SidebarMenuItem(title: pinLabel) { [self] in
            for id in targetIds {
                if let tab = tabManager.tabs.first(where: { $0.id == id }) {
                    tabManager.setPinned(tab, pinned: shouldPin)
                }
            }
            syncSelectionAfterMutation()
        })

        let renameItem = SidebarMenuItem(
            title: String(localized: "contextMenu.renameWorkspace", defaultValue: "Rename Workspace…")
        ) { [self] in promptRename() }
        applyShortcut(renameWorkspaceShortcut, to: renameItem)
        menu.addItem(renameItem)

        if tab.hasCustomTitle {
            menu.addItem(SidebarMenuItem(
                title: String(localized: "contextMenu.removeCustomWorkspaceName", defaultValue: "Remove Custom Workspace Name")
            ) { [self] in tabManager.clearCustomTitle(tabId: tab.id) })
        }

        if !isMulti {
            menu.addItem(SidebarMenuItem(
                title: String(localized: "contextMenu.copyWorkspaceLink", defaultValue: "Copy Workspace Link")
            ) { [self] in
                let item = AppReference.workspacePasteboardItem(
                    id: tab.referenceID, name: sidebarDisplayTitle(indicator: agentIndicator)
                )
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([item])
            })
            let editDescriptionItem = SidebarMenuItem(
                title: String(localized: "contextMenu.editWorkspaceDescription", defaultValue: "Edit Workspace Description…")
            ) { [self] in beginWorkspaceDescriptionEditFromContextMenu() }
            applyShortcut(editWorkspaceDescriptionShortcut, to: editDescriptionItem)
            menu.addItem(editDescriptionItem)

            if tab.hasCustomDescription {
                menu.addItem(SidebarMenuItem(
                    title: String(localized: "contextMenu.clearWorkspaceDescription", defaultValue: "Clear Workspace Description")
                ) { [self] in tabManager.clearCustomDescription(tabId: tab.id) })
            }
        }

        if !isMulti, !showsWorktreeBadge {
            menu.addItem(.separator())

            if isWorktreeFolder {
                menu.addItem(SidebarMenuItem(
                    title: String(localized: "contextMenu.newWorktreeWorkspace", defaultValue: "New Worktree Workspace…")
                ) { [self] in promptNewWorktreeWorkspace() })

                if worktreeChildCount > 0 {
                    let title = isWorktreeFolderCollapsed
                        ? String(localized: "contextMenu.expandWorktreeFolder", defaultValue: "Expand Worktree Folder")
                        : String(localized: "contextMenu.collapseWorktreeFolder", defaultValue: "Collapse Worktree Folder")
                    menu.addItem(SidebarMenuItem(title: title) { [self] in
                        tabManager.setWorktreeFolderCollapsed(tab, collapsed: !isWorktreeFolderCollapsed)
                    })
                }

                menu.addItem(SidebarMenuItem(
                    title: String(localized: "contextMenu.stopUsingAsWorktreeFolder", defaultValue: "Stop Using as Worktree Folder")
                ) { [self] in tabManager.disableWorktreeFolder(tab) })
            } else {
                menu.addItem(SidebarMenuItem(
                    title: String(localized: "contextMenu.useAsWorktreeFolder", defaultValue: "Use as Worktree Folder")
                ) { [self] in enableWorktreeFolder() })
            }
        }

        let colorItem = NSMenuItem(
            title: String(localized: "contextMenu.workspaceColor", defaultValue: "Workspace Color"),
            action: nil,
            keyEquivalent: ""
        )
        colorItem.submenu = buildWorkspaceColorMenu(targetIds: targetIds, colorScheme: colorScheme)
        menu.addItem(colorItem)

        menu.addItem(.separator())

        menu.addItem(SidebarMenuItem(
            title: String(localized: "contextMenu.moveUp", defaultValue: "Move Up"),
            isEnabled: index != 0
        ) { [self] in moveBy(-1) })

        menu.addItem(SidebarMenuItem(
            title: String(localized: "contextMenu.moveDown", defaultValue: "Move Down"),
            isEnabled: index < tabManager.tabs.count - 1
        ) { [self] in moveBy(1) })

        menu.addItem(SidebarMenuItem(
            title: String(localized: "contextMenu.moveToTop", defaultValue: "Move to Top"),
            isEnabled: !targetIds.isEmpty
        ) { [self] in
            tabManager.moveTabsToTop(Set(targetIds))
            syncSelectionAfterMutation()
        })

        let referenceWindowId = AppDelegate.shared?.windowId(for: tabManager)
        let windowMoveTargets = AppDelegate.shared?.windowMoveTargets(referenceWindowId: referenceWindowId) ?? []
        let moveMenuTitle = isMulti
            ? String(localized: "contextMenu.moveWorkspacesToWindow", defaultValue: "Move Workspaces to Window")
            : String(localized: "contextMenu.moveWorkspaceToWindow", defaultValue: "Move Workspace to Window")
        let moveMenuItem = NSMenuItem(title: moveMenuTitle, action: nil, keyEquivalent: "")
        moveMenuItem.isEnabled = !targetIds.isEmpty
        let moveSubmenu = NSMenu()
        moveSubmenu.autoenablesItems = false
        moveSubmenu.addItem(SidebarMenuItem(
            title: String(localized: "contextMenu.newWindow", defaultValue: "New Window"),
            isEnabled: !targetIds.isEmpty
        ) { [self] in moveWorkspacesToNewWindow(targetIds) })
        if !windowMoveTargets.isEmpty {
            moveSubmenu.addItem(.separator())
        }
        for target in windowMoveTargets {
            moveSubmenu.addItem(SidebarMenuItem(
                title: target.label,
                isEnabled: !target.isCurrentWindow && !targetIds.isEmpty
            ) { [self] in moveWorkspaces(targetIds, toWindow: target.windowId) })
        }
        moveMenuItem.submenu = moveSubmenu
        menu.addItem(moveMenuItem)

        menu.addItem(.separator())

        let closeItem = SidebarMenuItem(title: closeLabel, isEnabled: !targetIds.isEmpty) { [self] in
            closeTabs(targetIds, allowPinned: true)
        }
        applyShortcut(closeWorkspaceShortcut, to: closeItem)
        menu.addItem(closeItem)

        menu.addItem(SidebarMenuItem(
            title: String(localized: "contextMenu.closeOtherWorkspaces", defaultValue: "Close Other Workspaces"),
            isEnabled: tabManager.tabs.count > 1 && targetIds.count != tabManager.tabs.count
        ) { [self] in closeOtherTabs(targetIds) })

        menu.addItem(SidebarMenuItem(
            title: String(localized: "contextMenu.closeWorkspacesBelow", defaultValue: "Close Workspaces Below"),
            isEnabled: index < tabManager.tabs.count - 1
        ) { [self] in closeTabsBelow(tabId: tab.id) })

        menu.addItem(SidebarMenuItem(
            title: String(localized: "contextMenu.closeWorkspacesAbove", defaultValue: "Close Workspaces Above"),
            isEnabled: index != 0
        ) { [self] in closeTabsAbove(tabId: tab.id) })

        menu.addItem(.separator())

        menu.addItem(SidebarMenuItem(
            title: markReadLabel,
            isEnabled: hasUnreadNotifications(in: targetIds)
        ) { [self] in markTabsRead(targetIds) })

        menu.addItem(SidebarMenuItem(
            title: markUnreadLabel,
            isEnabled: hasReadNotifications(in: targetIds)
        ) { [self] in markTabsUnread(targetIds) })

        menu.addItem(SidebarMenuItem(
            title: clearLatestNotificationLabel,
            isEnabled: hasLatestNotifications(in: targetIds)
        ) { [self] in clearLatestNotifications(targetIds) })

        return menu
    }

    private func buildWorkspaceColorMenu(targetIds: [UUID], colorScheme: ColorScheme) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        if tab.customColor != nil {
            let clearItem = SidebarMenuItem(
                title: String(localized: "contextMenu.clearColor", defaultValue: "Clear Color")
            ) { [self] in applyTabColor(nil, targetIds: targetIds) }
            clearItem.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: nil)
            submenu.addItem(clearItem)
        }

        let chooseCustomItem = SidebarMenuItem(
            title: String(localized: "contextMenu.chooseCustomColor", defaultValue: "Choose Custom Color…")
        ) { [self] in promptCustomColor(targetIds: targetIds) }
        chooseCustomItem.image = NSImage(systemSymbolName: "paintpalette", accessibilityDescription: nil)
        submenu.addItem(chooseCustomItem)

        let palette = WorkspaceTabColorSettings.palette()
        if !palette.isEmpty {
            submenu.addItem(.separator())
        }

        for entry in palette {
            let swatchColor = WorkspaceTabColorSettings.displayNSColor(
                hex: entry.hex,
                colorScheme: colorScheme,
                forceBright: activeTabIndicatorStyle == .leftRail
            ) ?? NSColor(hex: entry.hex) ?? .gray
            let item = SidebarMenuItem(title: entry.name) { [self] in
                applyTabColor(entry.hex, targetIds: targetIds)
            }
            item.image = coloredCircleImage(color: swatchColor)
            submenu.addItem(item)
        }

        return submenu
    }

    private var selectionBackgroundColor: NSColor {
        if let hex = sidebarSelectionColorHex, let parsed = NSColor(hex: hex) {
            return parsed
        }
        // Default: quiet neutral selection that harmonizes with the glass sidebar
        // instead of a saturated accent card.
        return NSColor.quaternaryLabelColor
    }

    /// The default active row is a raised pill; a custom selection color keeps
    /// its flat fill.
    private var usesRaisedSelection: Bool {
        isActive && activeTabIndicatorStyle == .leftRail
            && sidebarSelectionColorHex.flatMap { NSColor(hex: $0) } == nil
    }

    private var backgroundColor: Color {
        switch activeTabIndicatorStyle {
        case .leftRail:
            if isActive        { return Color(nsColor: selectionBackgroundColor) }
            if isMultiSelected { return programaAccentColor().opacity(0.25) }
            return Color.clear
        case .solidFill:
            // A custom color takes precedence over the plain selection wash so an
            // active row keeps showing its color (the active state still reads via
            // the border overlay below) instead of the custom color disappearing
            // behind a flat selection fill.
            if let custom = resolvedCustomTabColor {
                if isActive { return custom.opacity(0.85) }
                if isMultiSelected { return custom.opacity(0.35) }
                return custom.opacity(0.7)
            }
            if isActive { return Color(nsColor: selectionBackgroundColor) }
            if isMultiSelected { return programaAccentColor().opacity(0.25) }
            return Color.clear
        }
    }

    private var railColor: Color {
        explicitRailColor ?? .clear
    }

    private var explicitRailColor: Color? {
        // .leftRail always shows the custom color as an edge stripe (active or not) —
        // it has no other way to carry a custom color while active. .solidFill instead
        // carries the custom color directly in the row's background fill (see
        // `backgroundColor` below), so it doesn't also need the rail; showing both
        // would be a redundant triple indicator alongside the active border.
        guard activeTabIndicatorStyle == .leftRail,
              let custom = resolvedCustomTabColor else {
            return nil
        }
        return custom.opacity(0.95)
    }

    private var resolvedCustomTabColor: Color? {
        guard let hex = tab.customColor else { return nil }
        return WorkspaceTabColorSettings.displayColor(
            hex: hex,
            colorScheme: colorScheme,
            forceBright: activeTabIndicatorStyle == .leftRail
        )
    }

    private var showsCenteredTopDropIndicator: Bool {
        guard draggedTabIdSnapshot != nil, let indicator = dropIndicatorSnapshot else { return false }
        if indicator.tabId == tab.id && indicator.edge == .top {
            return true
        }

        guard indicator.edge == .bottom,
              let currentIndex = tabManager.tabs.firstIndex(where: { $0.id == tab.id }),
              currentIndex > 0
        else {
            return false
        }
        return tabManager.tabs[currentIndex - 1].id == indicator.tabId
    }

    /// The agent status line is the single source for agent state, so drop status entries that
    /// repeat it (older CLI builds still send them). Other status entries (verbose tool
    /// descriptions, progress, ports, PR, mission progress) render as is.
    private var visibleStatusEntries: [SidebarStatusEntry] {
        tab.sidebarStatusEntriesInDisplayOrder().filter { entry in
            !(Self.agentStateStatusKeys.contains(entry.key) && Self.agentStateStatusValues.contains(entry.value))
        }
    }

    /// The combined row speaks `accessibilityTitle` in place of its children's text, so the title
    /// carries the status lines the row shows.
    private var accessibilityStatusText: String {
        visibleStatusEntries.map { entry in
            let trimmed = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return entry.key }
            guard entry.format == .markdown,
                  let attributed = try? AttributedString(
                      markdown: trimmed, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                  ) else { return trimmed }
            return String(attributed.characters)
        }
        .joined(separator: ", ")
    }

    /// `.combine` hides the description's own accessibility element, so the row label carries
    /// the description (markdown rendered to plain text, line breaks kept) after the position,
    /// then the status lines.
    private var accessibilityTitle: String {
        let position = String(localized: "accessibility.workspacePosition", defaultValue: "\(tab.title), workspace \(index + 1) of \(accessibilityWorkspaceCount)")
        var parts = [position]
        if let description = tab.customDescription {
            parts.append(SidebarMarkdownRenderer.renderWorkspaceDescription(description).map { String($0.characters) } ?? description)
        }
        let status = accessibilityStatusText
        if !status.isEmpty { parts.append(status) }
        return parts.joined(separator: ", ")
    }

    private func moveBy(_ delta: Int) {
        let targetIndex = index + delta
        guard targetIndex >= 0, targetIndex < tabManager.tabs.count else { return }
        guard tabManager.reorderWorkspace(tabId: tab.id, toIndex: targetIndex) else { return }
        selectedTabIds = [tab.id]
        lastSidebarSelectionIndex = tabManager.tabs.firstIndex { $0.id == tab.id }
        tabManager.selectTab(tab)
        setSelectionToTabs()
    }

    private func updateSelection() {
        #if DEBUG
        let mods = NSEvent.modifierFlags
        var modStr = ""
        if mods.contains(.command) { modStr += "cmd " }
        if mods.contains(.shift) { modStr += "shift " }
        if mods.contains(.option) { modStr += "opt " }
        if mods.contains(.control) { modStr += "ctrl " }
        dlog("sidebar.select workspace=\(tab.id.uuidString.prefix(5)) modifiers=\(modStr.isEmpty ? "none" : modStr.trimmingCharacters(in: .whitespaces))")
        #endif
        let modifiers = NSEvent.modifierFlags
        let isCommand = modifiers.contains(.command)
        let isShift = modifiers.contains(.shift)
        let wasSelected = tabManager.selectedTabId == tab.id

        if isShift, let lastIndex = lastSidebarSelectionIndex {
            let lower = min(lastIndex, index)
            let upper = max(lastIndex, index)
            let rangeIds = tabManager.tabs[lower...upper].map { $0.id }
            if isCommand {
                selectedTabIds.formUnion(rangeIds)
            } else {
                selectedTabIds = Set(rangeIds)
            }
        } else if isCommand {
            if selectedTabIds.contains(tab.id) {
                selectedTabIds.remove(tab.id)
            } else {
                selectedTabIds.insert(tab.id)
            }
        } else {
            selectedTabIds = [tab.id]
        }

        lastSidebarSelectionIndex = index
        tabManager.selectTab(tab)
        // Must never touch `panelAgentPresence`: focusing the workspace never clears needs-input.
        if wasSelected, !isCommand, !isShift {
            tabManager.dismissNotificationOnDirectInteraction(
                tabId: tab.id,
                surfaceId: tabManager.focusedSurfaceId(for: tab.id)
            )
        }
        setSelectionToTabs()
    }

    private func closeTabs(_ targetIds: [UUID], allowPinned: Bool) {
        tabManager.closeWorkspacesWithConfirmation(targetIds, allowPinned: allowPinned)
        syncSelectionAfterMutation()
    }

    private func closeOtherTabs(_ targetIds: [UUID]) {
        let keepIds = Set(targetIds)
        let idsToClose = tabManager.tabs.compactMap { keepIds.contains($0.id) ? nil : $0.id }
        closeTabs(idsToClose, allowPinned: true)
    }

    private func closeTabsBelow(tabId: UUID) {
        guard let anchorIndex = tabManager.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let idsToClose = tabManager.tabs.suffix(from: anchorIndex + 1).map { $0.id }
        closeTabs(idsToClose, allowPinned: true)
    }

    private func closeTabsAbove(tabId: UUID) {
        guard let anchorIndex = tabManager.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let idsToClose = tabManager.tabs.prefix(upTo: anchorIndex).map { $0.id }
        closeTabs(idsToClose, allowPinned: true)
    }

    private func markTabsRead(_ targetIds: [UUID]) {
        for id in targetIds {
            notificationStore.markRead(forTabId: id)
        }
    }

    private func markTabsUnread(_ targetIds: [UUID]) {
        for id in targetIds {
            notificationStore.markUnread(forTabId: id)
        }
    }

    private func clearLatestNotifications(_ targetIds: [UUID]) {
        for id in targetIds {
            notificationStore.clearLatestNotification(forTabId: id)
        }
    }

    private func hasUnreadNotifications(in targetIds: [UUID]) -> Bool {
        let targetSet = Set(targetIds)
        return notificationStore.notifications.contains { $0.tabId.map(targetSet.contains) == true && !$0.isRead }
    }

    private func hasReadNotifications(in targetIds: [UUID]) -> Bool {
        let targetSet = Set(targetIds)
        return notificationStore.notifications.contains { $0.tabId.map(targetSet.contains) == true && $0.isRead }
    }

    private func hasLatestNotifications(in targetIds: [UUID]) -> Bool {
        targetIds.contains { notificationStore.latestNotification(forTabId: $0) != nil }
    }

    private func syncSelectionAfterMutation() {
        let existingIds = Set(tabManager.tabs.map { $0.id })
        selectedTabIds = selectedTabIds.filter { existingIds.contains($0) }
        if selectedTabIds.isEmpty, let selectedId = tabManager.selectedTabId {
            selectedTabIds = [selectedId]
        }
        if let selectedId = tabManager.selectedTabId {
            lastSidebarSelectionIndex = tabManager.tabs.firstIndex { $0.id == selectedId }
        }
    }

    private func moveWorkspaces(_ workspaceIds: [UUID], toWindow windowId: UUID) {
        guard let app = AppDelegate.shared else { return }
        let orderedWorkspaceIds = tabManager.tabs.compactMap { workspaceIds.contains($0.id) ? $0.id : nil }
        guard !orderedWorkspaceIds.isEmpty else { return }

        for (index, workspaceId) in orderedWorkspaceIds.enumerated() {
            let shouldFocus = index == orderedWorkspaceIds.count - 1
            _ = app.moveWorkspaceToWindow(workspaceId: workspaceId, windowId: windowId, focus: shouldFocus)
        }

        selectedTabIds.subtract(orderedWorkspaceIds)
        syncSelectionAfterMutation()
    }

    private func moveWorkspacesToNewWindow(_ workspaceIds: [UUID]) {
        guard let app = AppDelegate.shared else { return }
        let orderedWorkspaceIds = tabManager.tabs.compactMap { workspaceIds.contains($0.id) ? $0.id : nil }
        guard let firstWorkspaceId = orderedWorkspaceIds.first else { return }

        let shouldFocusImmediately = orderedWorkspaceIds.count == 1
        guard let newWindowId = app.moveWorkspaceToNewWindow(workspaceId: firstWorkspaceId, focus: shouldFocusImmediately) else {
            return
        }

        if orderedWorkspaceIds.count > 1 {
            for workspaceId in orderedWorkspaceIds.dropFirst() {
                _ = app.moveWorkspaceToWindow(workspaceId: workspaceId, windowId: newWindowId, focus: false)
            }
            if let finalWorkspaceId = orderedWorkspaceIds.last {
                _ = app.moveWorkspaceToWindow(workspaceId: finalWorkspaceId, windowId: newWindowId, focus: true)
            }
        }

        selectedTabIds.subtract(orderedWorkspaceIds)
        syncSelectionAfterMutation()
    }

    private struct VerticalBranchDirectoryLine {
        let branch: String?
        let directory: String?

        /// The home directory, or a directory the title already shows, adds no information.
        func droppingRedundantDirectory(title: String) -> VerticalBranchDirectoryLine? {
            guard let directory, directory == "~" || directory == title else { return self }
            return branch.map { VerticalBranchDirectoryLine(branch: $0, directory: nil) }
        }
    }

    /// Recomputes the expensive sidebar detail caches (bonsplit tree walk,
    /// branch/directory lines, PR snapshot) and writes them into @State.
    /// Must be called only from the debounced detail-data publisher and onAppear,
    /// never from immediate title changes or lightweight render telemetry.
    private func recomputeSidebarDetailCache() {
        let orderedPanelIds = tab.sidebarOrderedPanelIds()
        cachedBranchDirectoryLines = verticalBranchDirectoryLines(orderedPanelIds: orderedPanelIds)
        cachedPullRequestRows = pullRequestDisplays(orderedPanelIds: orderedPanelIds)
    }

    private func verticalBranchDirectoryLines(orderedPanelIds: [UUID]) -> [VerticalBranchDirectoryLine] {
        let entries = tab.sidebarBranchDirectoryEntriesInDisplayOrder(orderedPanelIds: orderedPanelIds)
        let home = SidebarPathFormatter.homeDirectoryPath
        return entries.compactMap { entry in
            let branchText: String? = {
                guard sidebarShowGitBranch, let branch = entry.branch else { return nil }
                return "\(branch)\(entry.isDirty ? "*" : "")"
            }()

            let directoryText: String? = {
                guard let directory = entry.directory else { return nil }
                let shortened = SidebarPathFormatter.shortenedPath(directory, homeDirectoryPath: home)
                return shortened.isEmpty ? nil : shortened
            }()

            switch (branchText, directoryText) {
            case let (branch?, directory?):
                return VerticalBranchDirectoryLine(branch: branch, directory: directory)
            case let (branch?, nil):
                return VerticalBranchDirectoryLine(branch: branch, directory: nil)
            case let (nil, directory?):
                return VerticalBranchDirectoryLine(branch: nil, directory: directory)
            default:
                return nil
            }
        }
    }

    private struct PullRequestDisplay: Identifiable {
        let id: String
        let number: Int
        let label: String
        let url: URL
        let status: SidebarPullRequestStatus
        let checks: SidebarPullRequestChecksStatus?
    }

    private func pullRequestDisplays(orderedPanelIds: [UUID]) -> [PullRequestDisplay] {
        tab.sidebarPullRequestsInDisplayOrder(orderedPanelIds: orderedPanelIds).map { pullRequest in
            PullRequestDisplay(
                id: "\(pullRequest.label.lowercased())#\(pullRequest.number)|\(pullRequest.url.absoluteString)",
                number: pullRequest.number,
                label: pullRequest.label,
                url: pullRequest.url,
                status: pullRequest.status,
                checks: pullRequest.checks
            )
        }
    }

    private var pullRequestForegroundColor: Color {
        activeSecondaryColor(0.75)
    }

    private func openPullRequestLink(_ url: URL) {
        updateSelection()
        ExternalOpenPolicy.open(url)
    }

    private func openPendingReview(item: PendingReviewItem, source: PendingReviewSource) {
        updateSelection()
        PendingReviewStore.shared.reopen(item: item, source: source)
    }

    private func reviewNudgeFileCountLabel(_ count: Int) -> String {
        count == 1
            ? String(localized: "sidebar.reviewNudge.oneFileChanged", defaultValue: "1 file changed")
            : String(localized: "sidebar.reviewNudge.filesChanged", defaultValue: "\(count) files changed")
    }

    private var helperLineLabel: String {
        if runningHelperCount > 0 {
            return runningHelperCount == 1
                ? String(localized: "sidebar.helpers.oneRunning", defaultValue: "1 helper running")
                : String(localized: "sidebar.helpers.running", defaultValue: "\(runningHelperCount) helpers running")
        }
        return finishedHelperCount == 1
            ? String(localized: "sidebar.helpers.oneFinished", defaultValue: "1 helper finished")
            : String(localized: "sidebar.helpers.finished", defaultValue: "\(finishedHelperCount) helpers finished")
    }

    @ViewBuilder
    private var trackedJobsAndPorts: some View {
        ForEach(tab.trackedJobs) { job in
            let name = job.name.isEmpty
                ? String(localized: "sidebar.job.server", defaultValue: "Server")
                : job.name
            HStack(spacing: 4) {
                Text(verbatim: name)
                    .lineLimit(1)
                    .safeHelp(name)
                Text(job.state.title)
                    .fixedSize()
                ForEach(Array(job.ports.prefix(sidebarVisiblePortLimit)), id: \.self) { port in
                    if job.state == .running {
                        sidebarPortLink(port)
                    } else {
                        Text(verbatim: ":\(port)")
                            .fixedSize()
                    }
                }
                if job.ports.count > sidebarVisiblePortLimit {
                    sidebarPortOverflow(job.ports.count - sidebarVisiblePortLimit)
                }
            }
            .font(.system(size: ChromeScale.captionFontSize))
            .foregroundColor(activeSecondaryColor(0.85))
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        let jobPorts = Set(tab.trackedJobs.filter { $0.state == .running }.flatMap(\.ports))
        let unattributedPorts = tab.listeningPorts.filter { !jobPorts.contains($0) }
        if !unattributedPorts.isEmpty {
            HStack(spacing: 4) {
                ForEach(Array(unattributedPorts.prefix(sidebarVisiblePortLimit)), id: \.self) { port in
                    sidebarPortLink(port)
                }
                if unattributedPorts.count > sidebarVisiblePortLimit {
                    sidebarPortOverflow(unattributedPorts.count - sidebarVisiblePortLimit)
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: ChromeScale.captionFontSize, design: .monospaced))
            .foregroundColor(activeSecondaryColor(0.75))
            .lineLimit(1)
        }
    }

    private func sidebarPortOverflow(_ count: Int) -> some View {
        Text(String(localized: "sidebar.ports.overflow", defaultValue: "+\(count)"))
            .fixedSize()
    }

    private func sidebarPortLink(_ port: Int) -> some View {
        Button {
            openPortLink(port)
        } label: {
            Text(verbatim: ":\(port)").underline()
        }
        .buttonStyle(.plain)
        .fixedSize()
        .safeHelp(String(localized: "sidebar.port.openTooltip", defaultValue: "Open localhost:\(String(port))"))
    }

    private func openPortLink(_ port: Int) {
        guard let url = URL(string: "http://localhost:\(port)") else { return }
        updateSelection()
        ExternalOpenPolicy.open(url)
    }

    private func pullRequestStatusLabel(
        _ status: SidebarPullRequestStatus,
        checks _: SidebarPullRequestChecksStatus?
    ) -> String {
        switch status {
        case .open: return String(localized: "sidebar.pullRequest.statusOpen", defaultValue: "open")
        case .merged: return String(localized: "sidebar.pullRequest.statusMerged", defaultValue: "merged")
        case .closed: return String(localized: "sidebar.pullRequest.statusClosed", defaultValue: "closed")
        }
    }

    private func logLevelIcon(_ level: SidebarLogLevel) -> String {
        switch level {
        case .info: return "circle.fill"
        case .progress: return "arrowtriangle.right.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }

    private func logLevelColor(_ level: SidebarLogLevel, isActive: Bool) -> Color {
        if isActive {
            switch level {
            case .info:
                return Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: 0.5))
            case .progress:
                return Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: 0.8))
            case .success:
                return Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: 0.9))
            case .warning:
                return Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: 0.9))
            case .error:
                return Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: 0.9))
            }
        }
        switch level {
        case .info: return .secondary
        case .progress: return .blue
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private struct PullRequestStatusIcon: View {
        let status: SidebarPullRequestStatus
        let color: Color
        private static let frameSize: CGFloat = 12

        var body: some View {
            switch status {
            case .open:
                PullRequestOpenIcon(color: color)
            case .merged:
                PullRequestMergedIcon(color: color)
            case .closed:
                Image(systemName: "xmark.circle")
                    .font(.system(size: ChromeScale.captionFontSize, weight: .regular))
                    .foregroundColor(color)
                    .frame(width: Self.frameSize, height: Self.frameSize)
            }
        }
    }

    private struct PullRequestOpenIcon: View {
        let color: Color
        private static let stroke = StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round)
        private static let nodeDiameter: CGFloat = 3.0
        private static let frameSize: CGFloat = 13

        var body: some View {
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: 3.0, y: 4.8))
                    path.addLine(to: CGPoint(x: 3.0, y: 9.2))

                    path.move(to: CGPoint(x: 4.8, y: 3.0))
                    path.addLine(to: CGPoint(x: 9.4, y: 3.0))
                    path.addLine(to: CGPoint(x: 11.0, y: 4.6))
                    path.addLine(to: CGPoint(x: 11.0, y: 9.2))
                }
                .stroke(color, style: Self.stroke)

                Circle()
                    .stroke(color, lineWidth: Self.stroke.lineWidth)
                    .frame(width: Self.nodeDiameter, height: Self.nodeDiameter)
                    .position(x: 3.0, y: 3.0)

                Circle()
                    .stroke(color, lineWidth: Self.stroke.lineWidth)
                    .frame(width: Self.nodeDiameter, height: Self.nodeDiameter)
                    .position(x: 3.0, y: 11.0)

                Circle()
                    .stroke(color, lineWidth: Self.stroke.lineWidth)
                    .frame(width: Self.nodeDiameter, height: Self.nodeDiameter)
                    .position(x: 11.0, y: 11.0)
            }
            .frame(width: Self.frameSize, height: Self.frameSize)
        }
    }

    private struct PullRequestMergedIcon: View {
        let color: Color
        private static let stroke = StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round)
        private static let nodeDiameter: CGFloat = 3.0
        private static let frameSize: CGFloat = 13

        var body: some View {
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: 4.6, y: 4.6))
                    path.addLine(to: CGPoint(x: 7.1, y: 7.0))
                    path.addLine(to: CGPoint(x: 9.2, y: 7.0))

                    path.move(to: CGPoint(x: 4.6, y: 9.4))
                    path.addLine(to: CGPoint(x: 7.1, y: 7.0))
                }
                .stroke(color, style: Self.stroke)

                Circle()
                    .stroke(color, lineWidth: Self.stroke.lineWidth)
                    .frame(width: Self.nodeDiameter, height: Self.nodeDiameter)
                    .position(x: 3.0, y: 3.0)

                Circle()
                    .stroke(color, lineWidth: Self.stroke.lineWidth)
                    .frame(width: Self.nodeDiameter, height: Self.nodeDiameter)
                    .position(x: 3.0, y: 11.0)

                Circle()
                    .stroke(color, lineWidth: Self.stroke.lineWidth)
                    .frame(width: Self.nodeDiameter, height: Self.nodeDiameter)
                    .position(x: 11.0, y: 7.0)
            }
            .frame(width: Self.frameSize, height: Self.frameSize)
        }
    }

    private func applyTabColor(_ hex: String?, targetIds: [UUID]) {
        for targetId in targetIds {
            tabManager.setTabColor(tabId: targetId, color: hex)
        }
    }

    private func promptCustomColor(targetIds: [UUID]) {
        let alert = NSAlert()
        alert.messageText = String(localized: "alert.customColor.title", defaultValue: "Custom Workspace Color")
        alert.informativeText = String(localized: "alert.customColor.message", defaultValue: "Enter a hex color in the format #RRGGBB.")

        let seed = tab.customColor ?? WorkspaceTabColorSettings.customPaletteEntries().first?.hex ?? ""
        let input = NSTextField(string: seed)
        input.placeholderString = "#1565C0"
        input.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        alert.accessoryView = input
        alert.addButton(withTitle: String(localized: "alert.customColor.apply", defaultValue: "Apply"))
        alert.addButton(withTitle: String(localized: "alert.customColor.cancel", defaultValue: "Cancel"))

        let alertWindow = alert.window
        alertWindow.initialFirstResponder = input
        DispatchQueue.main.async {
            alertWindow.makeFirstResponder(input)
            input.selectText(nil)
        }

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        guard let normalized = WorkspaceTabColorSettings.addCustomColor(input.stringValue) else {
            showInvalidColorAlert(input.stringValue)
            return
        }
        applyTabColor(normalized, targetIds: targetIds)
    }

    private func showInvalidColorAlert(_ value: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "alert.invalidColor.title", defaultValue: "Invalid Color")
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            alert.informativeText = String(localized: "alert.invalidColor.emptyMessage", defaultValue: "Enter a hex color in the format #RRGGBB.")
        } else {
            alert.informativeText = String(localized: "alert.invalidColor.invalidMessage", defaultValue: "\"\(trimmed)\" is not a valid hex color. Use #RRGGBB.")
        }
        alert.addButton(withTitle: String(localized: "alert.invalidColor.ok", defaultValue: "OK"))
        _ = alert.runModal()
    }

    private func promptRename() {
        let alert = NSAlert()
        alert.messageText = String(localized: "alert.renameWorkspace.title", defaultValue: "Rename Workspace")
        alert.informativeText = String(localized: "alert.renameWorkspace.message", defaultValue: "Enter a custom name for this workspace.")
        let input = NSTextField(string: tab.customTitle ?? tab.title)
        input.placeholderString = String(localized: "alert.renameWorkspace.placeholder", defaultValue: "Workspace name")
        input.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        alert.accessoryView = input
        alert.addButton(withTitle: String(localized: "alert.renameWorkspace.rename", defaultValue: "Rename"))
        alert.addButton(withTitle: String(localized: "alert.renameWorkspace.cancel", defaultValue: "Cancel"))
        let alertWindow = alert.window
        alertWindow.initialFirstResponder = input
        DispatchQueue.main.async {
            alertWindow.makeFirstResponder(input)
            input.selectText(nil)
        }
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        tabManager.setCustomTitle(tabId: tab.id, title: input.stringValue)
    }

    private func enableWorktreeFolder() {
        let workspaceId = tab.id
        let directory = tab.currentDirectory
        Task { @MainActor in
            let repoRoot = await Task.detached(priority: .userInitiated) {
                GitWorktreeManager.resolveRepoRoot(from: directory)
            }.value
            guard let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else { return }
            guard let repoRoot else {
                showWorktreeFolderError(
                    title: String(localized: "alert.worktreeFolder.notGitRepo.title", defaultValue: "Git Repository Required"),
                    message: String(localized: "alert.worktreeFolder.notGitRepo.message", defaultValue: "This workspace is not inside a Git repository.")
                )
                return
            }
            tabManager.enableWorktreeFolder(workspace, repoRoot: repoRoot)
        }
    }

    private func promptNewWorktreeWorkspace() {
        guard case .folder(let folderId, let repoRoot?, _) = tab.worktreeRole else { return }
        let parentWorkspaceId = tab.id
        let tabManager = self.tabManager
        WorktreeWorkspaceSheetController.present(repoRoot: repoRoot) { sheetResult in
            guard let sheetResult else { return }
            let branch = sheetResult.branch.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !branch.isEmpty else {
                showWorktreeFolderError(
                    title: String(localized: "alert.worktreeFolder.createFailed.title", defaultValue: "Couldn’t Create Worktree"),
                    message: String(localized: "alert.newWorktreeWorkspace.branchRequired", defaultValue: "Enter a branch name.")
                )
                return
            }
            let initialTerminalInput = sheetResult.initialTerminalInput

            Task { @MainActor in
                let result = await Task.detached(priority: .userInitiated) { () -> SidebarWorktreeCreationResult in
                    let baseDirectory = StorageSettings.read().directory
                    let path = (baseDirectory as NSString)
                        .appendingPathComponent(GitWorktreeManager.repoName(forRepoRoot: repoRoot))
                        .appending("/" + GitWorktreeManager.branchSlug(branch))
                    switch GitWorktreeManager.create(repoRoot: repoRoot, branch: branch, base: nil, path: path) {
                    case .success(let entry, let branchExisted):
                        return .success(
                            path: entry.path,
                            branch: entry.branch ?? branch,
                            checkout: branchExisted ? .existingBranch : .newBranch(head: entry.headSHA)
                        )
                    case .branchCheckedOut(let existingPath):
                        return .branchCheckedOut(path: existingPath)
                    case .worktreePathExists:
                        return .pathExists(path: path)
                    case .gitCommandFailed(let message):
                        return .failure(message: message)
                    }
                }.value

                let folder = tabManager.tabs.first(where: {
                    $0.isWorktreeFolder && $0.worktreeRole.folderId == folderId
                })
                switch result {
                case .success(let path, let createdBranch, let checkout):
                    if let folder {
                        tabManager.setWorktreeFolderCollapsed(folder, collapsed: false)
                    }
                    let workspace = tabManager.addWorktreeWorkspace(
                        path: path,
                        branch: createdBranch,
                        repoRoot: repoRoot,
                        parentWorkspaceId: parentWorkspaceId,
                        select: true,
                        initialTerminalInput: initialTerminalInput
                    )
                    workspace.beginWorktreeProvisioning(repoRoot: repoRoot, worktreePath: path, checkout: checkout, canPrompt: true)
                case .branchCheckedOut(let path):
                    showWorktreeFolderError(
                        title: String(localized: "alert.worktreeFolder.createFailed.title", defaultValue: "Couldn’t Create Worktree"),
                        message: String(localized: "alert.worktreeFolder.branchCheckedOut", defaultValue: "That branch is already checked out at \(path).")
                    )
                case .pathExists(let path):
                    showWorktreeFolderError(
                        title: String(localized: "alert.worktreeFolder.createFailed.title", defaultValue: "Couldn’t Create Worktree"),
                        message: String(localized: "alert.worktreeFolder.pathExists", defaultValue: "A file or folder already exists at \(path).")
                    )
                case .failure(let message):
                    let displayMessage = message == "not_a_git_repo"
                        ? String(localized: "alert.worktreeFolder.notGitRepo.message", defaultValue: "This workspace is not inside a Git repository.")
                        : message
                    showWorktreeFolderError(
                        title: String(localized: "alert.worktreeFolder.createFailed.title", defaultValue: "Couldn’t Create Worktree"),
                        message: displayMessage
                    )
                }
            }
        }
    }

    private func showWorktreeFolderError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "alert.worktreeFolder.ok", defaultValue: "OK"))
        _ = alert.runModal()
    }

    private func beginWorkspaceDescriptionEditFromContextMenu() {
        selectedTabIds = [tab.id]
        lastSidebarSelectionIndex = index
        tabManager.selectTab(tab)
        setSelectionToTabs()
        _ = AppDelegate.shared?.requestEditWorkspaceDescriptionViaCommandPalette()
    }
}

// MARK: - Native sidebar row context menu

/// Runs `run` when its owning `NSMenuItem` is selected. Retained by the item via
/// `representedObject`, and the item is retained by its `NSMenu`, so the closure
/// lives exactly as long as the menu that owns it -- nothing to clean up between
/// context-menu presentations.
private final class SidebarMenuItemAction {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

/// One statically-shared target for every closure-backed item `SidebarMenuItem`
/// builds, so building a context menu never needs its own retained NSObject target.
private final class SidebarMenuItemTarget: NSObject {
    static let shared = SidebarMenuItemTarget()

    @objc func invoke(_ sender: NSMenuItem) {
        (sender.representedObject as? SidebarMenuItemAction)?.run()
    }
}

/// Builds a closure-backed `NSMenuItem`, the AppKit equivalent of a SwiftUI
/// `Button { handler() } label: { Text(title) }.disabled(!isEnabled)` inside a
/// `.contextMenu`.
private func SidebarMenuItem(
    title: String,
    isEnabled: Bool = true,
    handler: @escaping () -> Void
) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: #selector(SidebarMenuItemTarget.invoke(_:)), keyEquivalent: "")
    item.target = SidebarMenuItemTarget.shared
    item.representedObject = SidebarMenuItemAction(handler)
    item.isEnabled = isEnabled
    return item
}

/// Native right-click/ctrl-click catcher for the sidebar row's context menu, built
/// fresh at click time instead of hanging a SwiftUI `.contextMenu` off the row's
/// body (see the `.overlay` call site in `TabItemView.body` for why). Mirrors
/// `MiddleClickCapture` (Sources/SidebarVisuals.swift): `hitTest` only claims the
/// view for the button/modifier combo it cares about, so left-click selection,
/// hover, and drag continue to hit-test through to SwiftUI/AppKit normally.
private struct SidebarRowContextMenuCapture: NSViewRepresentable {
    let buildMenu: () -> NSMenu

    func makeNSView(context: Context) -> SidebarRowContextMenuCaptureView {
        let view = SidebarRowContextMenuCaptureView()
        view.buildMenu = buildMenu
        return view
    }

    func updateNSView(_ nsView: SidebarRowContextMenuCaptureView, context: Context) {
        nsView.buildMenu = buildMenu
    }
}

private final class SidebarRowContextMenuCaptureView: NSView {
    var buildMenu: (() -> NSMenu)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Intercept right-mouse-down, and control-click too: unlike a plain
        // right-click, control-click arrives here as a genuine .leftMouseDown
        // event with the .control modifier set -- AppKit only redirects it to
        // rightMouseDown(with:) dispatch for whichever view hit-testing already
        // picked, so hitTest itself must recognize the control-click case or
        // this view is never chosen and the click falls through to plain
        // left-click selection underneath. Every other click (plain left-click
        // selection, hover, drag-reorder) continues to hit-test through to
        // SwiftUI/AppKit normally.
        guard let event = NSApp.currentEvent,
              let superview,
              bounds.contains(convert(point, from: superview)) else { return nil }
        if event.type == .rightMouseDown {
            return self
        }
        if event.type == .leftMouseDown, event.modifierFlags.contains(.control) {
            return self
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        guard event.modifierFlags.contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        rightMouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = buildMenu?() else {
            super.rightMouseDown(with: event)
            return
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = buildMenu?() else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self)
        return true
    }
}

private struct SidebarWorkspaceDescriptionText: View {
    let markdown: String
    let isActive: Bool

    var body: some View {
        let renderedMarkdown = SidebarMarkdownRenderer.renderWorkspaceDescription(markdown)
        Group {
            if let renderedMarkdown {
                Text(renderedMarkdown)
            } else {
                Text(markdown)
            }
        }
        .font(.system(size: ChromeScale.secondaryFontSize))
        .foregroundColor(foregroundColor)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("SidebarWorkspaceDescriptionText")
        .accessibilityLabel(accessibilityText(renderedMarkdown: renderedMarkdown))
        .onAppear {
#if DEBUG
            let newlineCount = markdown.reduce(into: 0) { count, character in
                if character == "\n" { count += 1 }
            }
            dlog(
                "sidebar.description.render workspaceState=appear " +
                "len=\((markdown as NSString).length) " +
                "newlines=\(newlineCount) " +
                "text=\"\(debugCommandPaletteTextPreview(markdown))\""
            )
#endif
        }
        .onChange(of: markdown) { _, newValue in
#if DEBUG
            let newlineCount = newValue.reduce(into: 0) { count, character in
                if character == "\n" { count += 1 }
            }
            dlog(
                "sidebar.description.render workspaceState=change " +
                "len=\((newValue as NSString).length) " +
                "newlines=\(newlineCount) " +
                "text=\"\(debugCommandPaletteTextPreview(newValue))\""
            )
#endif
        }
    }

    private var foregroundColor: Color {
        isActive ? .white.opacity(0.84) : .secondary.opacity(0.95)
    }

    private func accessibilityText(renderedMarkdown: AttributedString?) -> String {
        if let renderedMarkdown {
            return String(renderedMarkdown.characters)
        }
        return markdown
    }
}

enum SidebarMarkdownRenderer {
    static func renderWorkspaceDescription(_ markdown: String) -> AttributedString? {
        try? AttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
    }
}

private struct SidebarMetadataRows: View {
    let entries: [SidebarStatusEntry]
    let isActive: Bool
    let onFocus: () -> Void

    @State private var isExpanded: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let collapsedEntryLimit = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(visibleEntries, id: \.key) { entry in
                SidebarMetadataEntryRow(entry: entry, isActive: isActive, onFocus: onFocus)
            }

            if shouldShowToggle {
                Button(isExpanded ? String(localized: "sidebar.metadata.showLess", defaultValue: "Show less") : String(localized: "sidebar.metadata.showMore", defaultValue: "Show more")) {
                    onFocus()
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(isActive ? activeSecondaryTextColor : .secondary.opacity(0.9))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .safeHelp(helpText)
    }

    private var activeSecondaryTextColor: Color {
        Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: 0.65))
    }

    private var visibleEntries: [SidebarStatusEntry] {
        guard !isExpanded, entries.count > collapsedEntryLimit else { return entries }
        return Array(entries.prefix(collapsedEntryLimit))
    }

    private var helpText: String {
        entries.map { entry in
            let trimmed = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? entry.key : trimmed
        }
        .joined(separator: "\n")
    }

    private var shouldShowToggle: Bool {
        entries.count > collapsedEntryLimit
    }
}

private struct SidebarMetadataEntryRow: View {
    let entry: SidebarStatusEntry
    let isActive: Bool
    let onFocus: () -> Void

    var body: some View {
        Group {
            if let url = entry.url {
                Button {
                    onFocus()
                    ExternalOpenPolicy.open(url)
                } label: {
                    rowContent(underlined: true)
                }
                .buttonStyle(.plain)
                .safeHelp(url.absoluteString)
            } else {
                rowContent(underlined: false)
                    .contentShape(Rectangle())
                    .onTapGesture { onFocus() }
            }
        }
    }

    @ViewBuilder
    private func rowContent(underlined: Bool) -> some View {
        HStack(spacing: 4) {
            if let icon = iconView {
                icon
                    .foregroundColor(foregroundColor.opacity(0.95))
            }
            metadataText(underlined: underlined)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.system(size: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var foregroundColor: Color {
        if isActive,
           let raw = entry.color,
           Color(hex: raw) != nil {
            return Color(nsColor: sidebarSelectedWorkspaceForegroundNSColor(opacity: 0.95))
        }
        if let raw = entry.color, let explicit = Color(hex: raw) {
            return explicit
        }
        return plainColor
    }

    private var plainColor: Color { isActive ? .white.opacity(0.8) : .secondary }

    /// Mission progress keeps its color on the icon, so its words stay readable at this size.
    private var textColor: Color { entry.isMissionProgress ? plainColor : foregroundColor }

    private var iconView: AnyView? {
        guard let iconRaw = entry.icon?.trimmingCharacters(in: .whitespacesAndNewlines),
              !iconRaw.isEmpty else {
            return nil
        }
        if iconRaw.hasPrefix("emoji:") {
            let value = String(iconRaw.dropFirst("emoji:".count))
            guard !value.isEmpty else { return nil }
            return AnyView(Text(value).font(.system(size: ChromeScale.captionFontSize)))
        }
        if iconRaw.hasPrefix("text:") {
            let value = String(iconRaw.dropFirst("text:".count))
            guard !value.isEmpty else { return nil }
            return AnyView(Text(value).font(.system(size: ChromeScale.captionFontSize, weight: .semibold)))
        }
        let symbolName: String
        if iconRaw.hasPrefix("sf:") {
            symbolName = String(iconRaw.dropFirst("sf:".count))
        } else {
            symbolName = iconRaw
        }
        guard !symbolName.isEmpty else { return nil }
        return AnyView(Image(systemName: symbolName).symbolRasterSize(ChromeScale.captionFontSize, weight: .medium))
    }

    @ViewBuilder
    private func metadataText(underlined: Bool) -> some View {
        let trimmed = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = trimmed.isEmpty ? entry.key : trimmed
        if entry.format == .markdown,
           let attributed = try? AttributedString(
                markdown: display,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
           ) {
            Text(attributed)
                .underline(underlined)
                .foregroundColor(textColor)
        } else {
            Text(display)
                .underline(underlined)
                .foregroundColor(textColor)
        }
    }
}

private struct SidebarMetadataMarkdownBlocks: View {
    let blocks: [SidebarMetadataBlock]
    let isActive: Bool
    let onFocus: () -> Void

    @State private var isExpanded: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let collapsedBlockLimit = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(visibleBlocks, id: \.key) { block in
                SidebarMetadataMarkdownBlockRow(
                    block: block,
                    isActive: isActive,
                    onFocus: onFocus
                )
            }

            if shouldShowToggle {
                Button(isExpanded ? String(localized: "sidebar.metadata.showLessDetails", defaultValue: "Show less details") : String(localized: "sidebar.metadata.showMoreDetails", defaultValue: "Show more details")) {
                    onFocus()
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(isActive ? .white.opacity(0.65) : .secondary.opacity(0.9))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var visibleBlocks: [SidebarMetadataBlock] {
        guard !isExpanded, blocks.count > collapsedBlockLimit else { return blocks }
        return Array(blocks.prefix(collapsedBlockLimit))
    }

    private var shouldShowToggle: Bool {
        blocks.count > collapsedBlockLimit
    }
}

private struct SidebarMetadataMarkdownBlockRow: View {
    let block: SidebarMetadataBlock
    let isActive: Bool
    let onFocus: () -> Void

    @State private var renderedMarkdown: AttributedString?

    var body: some View {
        Group {
            if let renderedMarkdown {
                Text(renderedMarkdown)
                    .foregroundColor(foregroundColor)
            } else {
                Text(block.markdown)
                    .foregroundColor(foregroundColor)
            }
        }
        .font(.system(size: 10))
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(Rectangle())
        .onTapGesture { onFocus() }
        .onAppear(perform: renderMarkdown)
        .onChange(of: block.markdown) {
            renderMarkdown()
        }
    }

    private var foregroundColor: Color {
        isActive ? .white.opacity(0.8) : .secondary
    }

    private func renderMarkdown() {
        renderedMarkdown = try? AttributedString(
            markdown: block.markdown,
            options: .init(interpretedSyntax: .full)
        )
    }
}

/// Row background. Reads window key state and color scheme here rather than in
/// `TabItemView`, whose `==` must not grow environment dependencies. Hover and
/// selection changes are deliberately unanimated.
private struct SidebarRowFill: View {
    let baseColor: Color
    let isRaised: Bool
    let isHovered: Bool
    let cornerRadius: CGFloat

    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if isRaised && controlActiveState != .inactive {
            let isDark = colorScheme == .dark
            shape
                .fill(isDark ? Color.white.opacity(0.12) : Color.white)
                .shadow(color: .black.opacity(isDark ? 0.35 : 0.10), radius: 3, x: 0, y: 1)
        } else if isRaised {
            shape.fill(Color(nsColor: .quaternaryLabelColor))
        } else if isHovered && controlActiveState != .inactive {
            shape.fill(Color.primary.opacity(0.05))
        } else {
            shape.fill(baseColor)
        }
    }
}

/// Leaf view whose only captured state is a `Binding<Bool>`, so the hover
/// closure never retains the sidebar row (and its `Workspace`) after removal.
private struct SidebarRowHoverProbe: View {
    @Binding var isHovering: Bool

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
            }
    }
}

/// One line of text that fades out at the trailing edge instead of ending in an
/// ellipsis. The text keeps its full width and the full-width frame clips it, so
/// a short line never reaches the faded zone.
private struct SidebarTrailingFade: ViewModifier {
    private static let fadeWidth: CGFloat = 18

    func body(content: Content) -> some View {
        content
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
            .mask {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: Self.fadeWidth)
                }
            }
    }
}

/// Compact elapsed time ("now", "3m", "2h", "4d"). The timeline ticks inside this
/// leaf, so the row itself never re-renders for the clock.
private struct SidebarElapsedTimeLabel: View {
    let since: Date
    let color: Color

    var body: some View {
        TimelineView(.periodic(from: since, by: 60)) { context in
            Text(Self.format(context.date.timeIntervalSince(since)))
                .font(.system(size: 10).monospacedDigit())
                .foregroundColor(color)
                .lineLimit(1)
                .fixedSize()
        }
    }

    static func format(_ interval: TimeInterval) -> String {
        let minutes = Int(max(interval, 0) / 60)
        if minutes < 1 {
            return String(localized: "sidebar.elapsed.now", defaultValue: "now")
        }
        if minutes < 60 {
            return String(localized: "sidebar.elapsed.minutes", defaultValue: "\(minutes)m")
        }
        let hours = minutes / 60
        if hours < 24 {
            return String(localized: "sidebar.elapsed.hours", defaultValue: "\(hours)h")
        }
        let days = hours / 24
        return String(localized: "sidebar.elapsed.days", defaultValue: "\(days)d")
    }
}
