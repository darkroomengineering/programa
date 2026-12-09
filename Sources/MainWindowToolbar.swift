import AppKit
import Combine

extension Notification.Name {
    /// Posted with the window as the object after the main window toolbar adds or removes items.
    static let programaMainWindowToolbarDidChange = Notification.Name("programa.mainWindowToolbarDidChange")
}

/// The main window's system toolbar: `[toggle, (notifications, new tab), tracking separator]`.
/// `sidebar.left` stays at one fixed leading position immediately after the traffic lights in both
/// expanded and collapsed states so toggling the sidebar never moves the button under the cursor.
@MainActor
final class MainWindowToolbar: NSObject, NSToolbarDelegate {
    static let groupID = NSToolbarItem.Identifier("titlebarControl.group")
    static let notificationsID = NSToolbarItem.Identifier("titlebarControl.showNotifications")
    static let newTabID = NSToolbarItem.Identifier("titlebarControl.newTab")
    static let toggleID = NSToolbarItem.Identifier("titlebarControl.toggleSidebar")
    static let trackingID = NSToolbarItem.Identifier("titlebarControl.sidebarTracking")
    /// Gap between the collapsed-sidebar controls and the content after them.
    static let controlsTrailingGap: CGFloat = 10
    private static let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
    private nonisolated static let identifierPrefix = "programa.main.titlebar."
    private static var associationKey: UInt8 = 0

    private weak var window: NSWindow?
    private weak var splitView: NSSplitView?
    private weak var notificationsItem: NSToolbarItem?
    private var buttonItems: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
    private var unreadCancellable: AnyCancellable?
    private var shortcutObserver: NSObjectProtocol?
    private var showsUnreadImage: Bool?

    deinit {
        if let shortcutObserver {
            NotificationCenter.default.removeObserver(shortcutObserver)
        }
    }

    /// Toolbars that share an identifier sync item removals across windows, so every main
    /// window gets its own.
    nonisolated static func makeIdentifier() -> NSToolbar.Identifier {
        NSToolbar.Identifier(identifierPrefix + UUID().uuidString)
    }

    static func isMainWindowToolbar(_ toolbar: NSToolbar) -> Bool {
        toolbar.identifier.hasPrefix(identifierPrefix)
    }

    /// Installs the toolbar once the window's sidebar split exists. Called from the split
    /// view reaching the window and from `configureMainWindow`, whichever runs last wins.
    static func installIfNeeded(on window: NSWindow) {
        if window.toolbar?.delegate is MainWindowToolbar { return }
        guard let split = sidebarSplitView(in: window.contentView),
              let controller = split.delegate as? MainSidebarSplitViewController else { return }
        let delegate = MainWindowToolbar()
        delegate.window = window
        delegate.splitView = split
        // NSToolbar.delegate is weak.
        objc_setAssociatedObject(window, &associationKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        let toolbar = NSToolbar(identifier: makeIdentifier())
        toolbar.delegate = delegate
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.titlebarSeparatorStyle = .none
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        setSidebarCollapsed(controller.isSidebarCollapsed, in: window)
        if let themeFrame = window.contentView?.superview {
            let router = MainWindowToolbarHitView(frame: themeFrame.bounds)
            router.contentHost = controller.contentHost
            router.autoresizingMask = [.width, .height]
            themeFrame.addSubview(router, positioned: .above, relativeTo: nil)
        }
    }

    /// With the sidebar collapsed the tracking separator is removed rather than hidden so it does
    /// not reserve phantom width, while `toggleID` and `groupID` stay anchored at the exact same
    /// leading position immediately after the traffic lights.
    static func setSidebarCollapsed(_ collapsed: Bool, in window: NSWindow) {
        guard let toolbar = window.toolbar, toolbar.delegate is MainWindowToolbar else { return }
        if collapsed {
            for index in toolbar.items.indices.reversed()
            where toolbar.items[index].itemIdentifier == trackingID {
                toolbar.removeItem(at: index)
            }
        } else {
            if !toolbar.items.contains(where: { $0.itemIdentifier == trackingID }) {
                toolbar.insertItem(withItemIdentifier: trackingID, at: toolbar.items.count)
            }
        }
        NotificationCenter.default.post(name: .programaMainWindowToolbarDidChange, object: window)
        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            identifyButtons(in: window)
        }
    }

    /// Toolbar items have no accessibility identifier of their own and AppKit leaves their
    /// buttons' empty, so UI tests could not find them; tag each button with its item's id.
    /// A changed item set gets its buttons in the toolbar's next layout pass, which need not
    /// have run by this turn; lay the titlebar out first so the walk sees those buttons.
    private static func identifyButtons(in window: NSWindow) {
        guard let titlebarView = window.standardWindowButton(.closeButton)?.superview else { return }
        (titlebarView.superview ?? titlebarView).layoutSubtreeIfNeeded()
        let identifiers: [Selector: NSToolbarItem.Identifier] = [
            #selector(showNotifications(_:)): notificationsID,
            #selector(newTab(_:)): newTabID,
            #selector(toggleSidebar(_:)): toggleID,
        ]
        func visit(_ view: NSView) {
            if let button = view as? NSButton {
                if button.target is MainWindowToolbar, let action = button.action,
                   let identifier = identifiers[action], button.accessibilityIdentifier() != identifier.rawValue {
                    button.setAccessibilityIdentifier(identifier.rawValue)
                }
                return
            }
            view.subviews.forEach(visit)
        }
        visit(titlebarView.superview ?? titlebarView)
    }

    /// Window x of the trailing edge of the toolbar buttons while the sidebar is collapsed
    /// and they sit right after the traffic lights. Toolbar items expose no frame, so this
    /// reads the titlebar's buttons that target this delegate; nil when the sidebar is
    /// expanded or no button is laid out. Mid-animation the buttons report in-between frames.
    static func collapsedControlsTrailingEdge(in window: NSWindow) -> CGFloat? {
        guard let toolbar = window.toolbar, toolbar.isVisible, toolbar.delegate is MainWindowToolbar,
              !toolbar.items.contains(where: { $0.itemIdentifier == trackingID }),
              let titlebarView = window.standardWindowButton(.closeButton)?.superview else { return nil }
        let container = titlebarView.superview ?? titlebarView
        container.layoutSubtreeIfNeeded()
        var trailingEdge: CGFloat?
        func visit(_ view: NSView) {
            if let button = view as? NSButton {
                if button.target is MainWindowToolbar, !button.isHiddenOrHasHiddenAncestor {
                    let maxX = button.convert(button.bounds, to: nil).maxX
                    trailingEdge = max(trailingEdge ?? maxX, maxX)
                }
                return
            }
            view.subviews.forEach(visit)
        }
        visit(container)
        return trailingEdge
    }

    private static var cachedCollapsedTrailingEdge: CGFloat?

    /// Where the collapsed-sidebar controls end in a windowed main window. Every main window
    /// shares the traffic lights and toolbar, so the first reading is measured once in an
    /// offscreen window with the collapsed item set; a window that has not collapsed yet uses
    /// it so its first collapse does not start from a stale inset.
    static func expectedCollapsedControlsTrailingEdge() -> CGFloat? {
        if let cachedCollapsedTrailingEdge { return cachedCollapsedTrailingEdge }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 450),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        let delegate = MainWindowToolbar()
        delegate.window = window
        let toolbar = NSToolbar(identifier: makeIdentifier())
        toolbar.delegate = delegate
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        for index in toolbar.items.indices.reversed()
        where toolbar.items[index].itemIdentifier == trackingID {
            toolbar.removeItem(at: index)
        }
        let edge = collapsedControlsTrailingEdge(in: window)
        window.toolbar = nil
        window.close()
        cachedCollapsedTrailingEdge = edge
        return edge
    }

    /// The bell of `window`'s toolbar while the toolbar is showing; the notifications
    /// popover anchors to it.
    static func notificationsItem(in window: NSWindow) -> NSToolbarItem? {
        guard let toolbar = window.toolbar, toolbar.isVisible,
              let delegate = toolbar.delegate as? MainWindowToolbar else { return nil }
        return delegate.notificationsItem
    }

    private static func sidebarSplitView(in view: NSView?) -> NSSplitView? {
        guard let view else { return nil }
        if let split = view as? NSSplitView, split is MainSidebarSplitViewMarker { return split }
        for subview in view.subviews {
            if let found = sidebarSplitView(in: subview) { return found }
        }
        return nil
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.toggleID, Self.groupID, Self.trackingID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.trackingID:
            guard let splitView else { return nil }
            return NSTrackingSeparatorToolbarItem(identifier: itemIdentifier, splitView: splitView, dividerIndex: 0)
        case Self.groupID:
            let notifications = makeItem(
                Self.notificationsID,
                symbol: "bell",
                label: String(localized: "titlebar.notifications.accessibilityLabel", defaultValue: "Notifications"),
                action: #selector(showNotifications(_:))
            )
            let newTab = makeItem(
                Self.newTabID,
                symbol: "plus",
                label: String(localized: "titlebar.newWorkspace.accessibilityLabel", defaultValue: "New Workspace"),
                action: #selector(newTab(_:))
            )
            let group = NSToolbarItemGroup(itemIdentifier: itemIdentifier)
            group.subitems = [notifications, newTab]
            notificationsItem = notifications
            observeUnreadNotifications()
            return group
        case Self.toggleID:
            return makeItem(
                Self.toggleID,
                symbol: "sidebar.left",
                label: String(localized: "titlebar.sidebar.accessibilityLabel", defaultValue: "Toggle Sidebar"),
                action: #selector(toggleSidebar(_:))
            )
        default:
            return nil
        }
    }

    private func makeItem(
        _ identifier: NSToolbarItem.Identifier,
        symbol: String,
        label: String,
        action: Selector
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(Self.symbolConfiguration)
        image?.isTemplate = true
        item.image = image
        item.label = label
        item.paletteLabel = label
        item.toolTip = Self.toolTip(for: identifier)
        item.isBordered = true
        // Explicit target: the focused terminal lives in a portal outside the split view
        // controller's responder chain, so a nil-targeted action could miss.
        item.target = self
        item.action = action
        buttonItems[identifier] = item
        observeShortcutChanges()
        return item
    }

    /// The tooltip names the item's current shortcut, so it is rebuilt on every rebinding.
    private static func toolTip(for identifier: NSToolbarItem.Identifier) -> String? {
        switch identifier {
        case notificationsID:
            return KeyboardShortcutSettings.Action.showNotifications.tooltip(
                String(localized: "titlebar.notifications.tooltip", defaultValue: "Show notifications")
            )
        case newTabID:
            return KeyboardShortcutSettings.Action.newTab.tooltip(
                String(localized: "titlebar.newWorkspace.tooltip", defaultValue: "New workspace")
            )
        case toggleID:
            return KeyboardShortcutSettings.Action.toggleSidebar.tooltip(
                String(localized: "titlebar.sidebar.tooltip", defaultValue: "Show or hide the sidebar")
            )
        default:
            return nil
        }
    }

    private func observeShortcutChanges() {
        guard shortcutObserver == nil else { return }
        shortcutObserver = NotificationCenter.default.addObserver(
            forName: KeyboardShortcutSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for (identifier, item) in self.buttonItems {
                    item.toolTip = Self.toolTip(for: identifier)
                }
            }
        }
    }

    /// Tooltip of `window`'s toolbar item, for the debug socket.
    static func toolTip(of identifier: NSToolbarItem.Identifier, in window: NSWindow) -> String? {
        (window.toolbar?.delegate as? MainWindowToolbar)?.buttonItems[identifier]?.toolTip
    }

    /// Unread notifications swap the bell for a filled bell in the accent color.
    private func observeUnreadNotifications() {
        refreshNotificationsImage()
        guard unreadCancellable == nil else { return }
        // `notifications` publishes from willSet; hopping to the next main-queue turn reads
        // the unread count after the store has rebuilt its indexes.
        unreadCancellable = TerminalNotificationStore.shared.$notifications
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshNotificationsImage() }
            }
    }

    private func refreshNotificationsImage() {
        guard let item = notificationsItem else { return }
        let hasUnread = TerminalNotificationStore.shared.unreadCount > 0
        guard showsUnreadImage != hasUnread else { return }
        showsUnreadImage = hasUnread
        if hasUnread {
            let accentConfig = Self.symbolConfiguration.applying(
                NSImage.SymbolConfiguration(paletteColors: [programaAccentNSColor()])
            )
            let image = NSImage(systemSymbolName: "bell.fill", accessibilityDescription: item.label)?
                .withSymbolConfiguration(accentConfig)
            // Toolbar buttons tint template images with the label color.
            image?.isTemplate = false
            item.image = image
        } else {
            let image = NSImage(systemSymbolName: "bell", accessibilityDescription: item.label)?
                .withSymbolConfiguration(Self.symbolConfiguration)
            image?.isTemplate = true
            item.image = image
        }
    }

    @objc private func showNotifications(_ sender: Any?) {
        AppDelegate.shared?.toggleNotificationsPopover(animated: true, window: window)
    }

    @objc private func newTab(_ sender: Any?) {
        guard let window else { return }
        AppDelegate.shared?.contextForMainTerminalWindow(window)?.tabManager.addTab()
    }

    @objc private func toggleSidebar(_ sender: Any?) {
        _ = AppDelegate.shared?.toggleSidebarForWindow(window)
    }
}

/// The transparent toolbar overlaps minimal-mode pane chrome. Route background hits
/// through the theme frame so AppKit retains normal mouse tracking and accessibility hits.
private final class MainWindowToolbarHitView: NSView {
    weak var contentHost: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        switch NSApp.currentEvent?.type {
        case .keyDown, .keyUp, .flagsChanged:
            return nil
        default:
            break
        }
        guard let window, let themeFrame = superview,
              window.toolbar?.isVisible == true,
              !window.styleMask.contains(.fullScreen),
              WorkspacePresentationModeSettings.isMinimal(),
              frame.contains(point),
              let titlebar = window.standardWindowButton(.closeButton)?.superview else { return nil }
        let windowPoint = themeFrame.convert(point, to: nil)
        guard windowPoint.y >= window.contentLayoutRect.maxY else { return nil }
        let container = titlebar.superview ?? titlebar
        guard let containerParent = container.superview,
              let titlebarHit = container.hitTest(containerParent.convert(windowPoint, from: nil)) else { return nil }
        // Only the titlebar and the toolbar view itself (a direct child of the titlebar) are
        // background. Anything deeper belongs to a toolbar item: on macOS 26 the item viewer,
        // not its button, takes the hit, and it sits over the pane tab bar while the sidebar
        // is collapsed.
        var ancestor: NSView? = titlebarHit
        while let view = ancestor {
            if view is NSControl || view.superview?.superview === titlebar { return nil }
            ancestor = view.superview
        }
        for sibling in themeFrame.subviews.reversed() where sibling !== self && sibling !== container {
            guard !sibling.isHiddenOrHasHiddenAncestor,
                  let hit = sibling.hitTest(point) else { continue }
            if hit === window.contentView { continue }
            if hit is MainWindowHostingViewMarker, hit !== contentHost { continue }
            return hit
        }
        return nil
    }
}
