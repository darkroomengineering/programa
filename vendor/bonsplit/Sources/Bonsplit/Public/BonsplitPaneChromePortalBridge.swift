import AppKit
import Foundation

/// A native menu item exposed to a window-level pane chrome renderer.
public enum BonsplitPaneChromeMenuItem {
    case separator
    case action(title: String, action: TabContextAction, isEnabled: Bool)
    /// A nested menu (used for the Tab Color submenu).
    indirect case submenu(title: String, items: [BonsplitPaneChromeMenuItem])
    /// A palette swatch that applies `hex` to the tab through `onApplyTabColor`.
    case tabColor(title: String, hex: String, swatch: NSColor)
}

/// Display form of a tab title for a tab pill: a path-like title ("~/a/b",
/// "/a/b") shows its last component, the home directory stays "~". Only for
/// display; tooltips and accessibility labels keep the full title.
public enum BonsplitTabTitle {
    public static func compact(_ title: String) -> String {
        guard title.hasPrefix("~") || title.hasPrefix("/") else { return title }
        let trimmed = title.count > 1 && title.hasSuffix("/") ? String(title.dropLast()) : title
        guard trimmed != "~", trimmed != "/" else { return trimmed }
        let last = (trimmed as NSString).lastPathComponent
        return last.isEmpty ? title : last
    }
}

/// Read-only tab state consumed by the native pane chrome renderer.
public struct BonsplitPaneChromeTabDescriptor {
    public let id: TabID
    public let title: String
    public let icon: String?
    public let iconImageData: Data?
    public let agentIcon: AgentIcon?
    public let isSelected: Bool
    public let isPinned: Bool
    public let isDirty: Bool
    public let showsNotificationBadge: Bool
    /// Optional "#RRGGBB" tint for the tab.
    public let customColorHex: String?
    public let accessibilityValue: String
    private let buildMenu: @MainActor () -> [BonsplitPaneChromeMenuItem]
    @MainActor public var menuItems: [BonsplitPaneChromeMenuItem] { buildMenu() }

    public init(
        id: TabID,
        title: String,
        icon: String?,
        iconImageData: Data?,
        agentIcon: AgentIcon? = nil,
        isSelected: Bool,
        isPinned: Bool,
        isDirty: Bool,
        showsNotificationBadge: Bool,
        customColorHex: String? = nil,
        accessibilityValue: String,
        menuItems: @autoclosure @escaping @MainActor () -> [BonsplitPaneChromeMenuItem]
    ) {
        self.id = id
        self.title = title
        self.icon = icon
        self.iconImageData = iconImageData
        self.agentIcon = agentIcon
        self.isSelected = isSelected
        self.isPinned = isPinned
        self.isDirty = isDirty
        self.showsNotificationBadge = showsNotificationBadge
        self.customColorHex = customColorHex
        self.accessibilityValue = accessibilityValue
        self.buildMenu = menuItems
    }
}

/// Window-independent pane state and callbacks for a native AppKit tab strip.
public final class BonsplitPaneChromeDescriptor {
    public let paneID: PaneID
    public weak var anchorView: NSView?
    public let tabs: [BonsplitPaneChromeTabDescriptor]
    public let isFocused: Bool
    public let isVisible: Bool
    public let leadingInset: CGFloat
    public let showsSplitButtons: Bool
    /// This pane is the workspace's zoomed pane.
    public let isZoomed: Bool
    /// The workspace has more than one pane, so zoom can toggle.
    public let canZoom: Bool
    /// The selected tab is a terminal, so the pane can open a review of its working tree.
    public let showsOpenReview: Bool
    public let onSelect: (TabID) -> Void
    public let onClose: (TabID) -> Void
    public let onContextAction: (TabID, TabContextAction) -> Void
    public let onApplyTabColor: (TabID, String) -> Void
    public let dragPasteboardData: (TabID) -> Data?
    public let onDragStateChanged: (TabID, Bool) -> Void
    public let validatedDropIndex: (Int) -> Int?
    public let onDropTab: (Int) -> Bool
    public let onNewTab: () -> Void
    public let onSplitRight: () -> Void
    public let onSplitDown: () -> Void
    public let onOpenReview: () -> Void

    public init(
        paneID: PaneID,
        anchorView: NSView,
        tabs: [BonsplitPaneChromeTabDescriptor],
        isFocused: Bool,
        isVisible: Bool,
        leadingInset: CGFloat,
        showsSplitButtons: Bool,
        isZoomed: Bool = false,
        canZoom: Bool = false,
        showsOpenReview: Bool = false,
        onSelect: @escaping (TabID) -> Void,
        onClose: @escaping (TabID) -> Void,
        onContextAction: @escaping (TabID, TabContextAction) -> Void,
        onApplyTabColor: @escaping (TabID, String) -> Void = { _, _ in },
        dragPasteboardData: @escaping (TabID) -> Data?,
        onDragStateChanged: @escaping (TabID, Bool) -> Void,
        validatedDropIndex: @escaping (Int) -> Int?,
        onDropTab: @escaping (Int) -> Bool,
        onNewTab: @escaping () -> Void,
        onSplitRight: @escaping () -> Void,
        onSplitDown: @escaping () -> Void,
        onOpenReview: @escaping () -> Void = {}
    ) {
        self.paneID = paneID
        self.anchorView = anchorView
        self.tabs = tabs
        self.isFocused = isFocused
        self.isVisible = isVisible
        self.leadingInset = leadingInset
        self.showsSplitButtons = showsSplitButtons
        self.isZoomed = isZoomed
        self.canZoom = canZoom
        self.showsOpenReview = showsOpenReview
        self.onSelect = onSelect
        self.onClose = onClose
        self.onContextAction = onContextAction
        self.onApplyTabColor = onApplyTabColor
        self.dragPasteboardData = dragPasteboardData
        self.onDragStateChanged = onDragStateChanged
        self.validatedDropIndex = validatedDropIndex
        self.onDropTab = onDropTab
        self.onNewTab = onNewTab
        self.onSplitRight = onSplitRight
        self.onSplitDown = onSplitDown
        self.onOpenReview = onOpenReview
    }
}

public enum BonsplitPaneChromeAnchorNotifications {
    /// Posted with the anchor NSView as object when it joins or leaves a window.
    /// The anchor's frame does not change on portal reparenting, so frame/bounds
    /// notifications alone leave window-owned chrome stuck in its pre-reparent state.
    public static let anchorDidMoveToWindow = Notification.Name("BonsplitPaneChromeAnchorDidMoveToWindow")

    /// Posted by a chrome bridge after it removes a pane's chrome. Split-tree
    /// churn can leave two anchor instances for one pane, with the dying one
    /// publishing last and then removing the survivor's registration on
    /// dismantle; live anchors respond to this by republishing themselves.
    public static let reassertRequest = Notification.Name("BonsplitPaneChromeAnchorReassertRequest")
}

/// A weak, window-owned bridge that keeps AppKit chrome outside Bonsplit's SwiftUI tree.
@MainActor
public protocol BonsplitPaneChromePortalBridge: AnyObject {
    var supportsNativePaneChrome: Bool { get }
    func updatePaneChrome(_ descriptor: BonsplitPaneChromeDescriptor)
    func removePaneChrome(for paneID: PaneID, anchorView: NSView)
}
