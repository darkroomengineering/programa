import AppKit
import Bonsplit
import Combine
import SwiftUI

/// Owns the app's notifications popover. It anchors to the main window toolbar's bell, in
/// full screen too, and falls back to the window's top-left corner when the toolbar is hidden.
@MainActor
final class NotificationsPopoverController: NSObject, NSPopoverDelegate {
    private lazy var popover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.animates = true
        popover.delegate = self
        return popover
    }()

    var isShown: Bool { popover.isShown }

    var isShowingEmptyState: Bool {
        popover.isShown && Self.isEmpty(notifications: .shared, pendingReviews: .shared)
    }

    /// Nothing to list: no notifications, no pending reviews and no pending review notice.
    static func isEmpty(notifications: TerminalNotificationStore, pendingReviews: PendingReviewStore) -> Bool {
        notifications.notifications.isEmpty && pendingReviews.items.isEmpty && pendingReviews.lastNotice == nil
    }

    func toggle(animated: Bool, window: NSWindow? = nil) {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        show(animated: animated, window: window)
    }

    func show(animated: Bool, window: NSWindow? = nil) {
        guard !popover.isShown,
              let window = window ?? Self.preferredMainWindow(),
              let contentView = window.contentView else { return }
        // Recreate the content each time so no SwiftUI observers outlive a closed popover.
        let hostingController = NSHostingController(
            rootView: NotificationsPopoverView(
                notificationStore: TerminalNotificationStore.shared,
                onDismiss: { [weak self] in self?.popover.performClose(nil) }
            )
        )
        // Popover content must not observe safe-area changes: SwiftUI's observation
        // recurses through invalidateSafeAreaInsets on ambient display events until
        // AppKit's layout-loop guard kills the app (issue #307/#308 — the opt-out does
        // not cascade to sibling hosts, so every new hosting controller needs its own).
        hostingController.safeAreaRegions = []
        hostingController.view.wantsLayer = true
        hostingController.view.layer?.backgroundColor = .clear
        popover.contentViewController = hostingController
        popover.animates = animated

        if let bell = MainWindowToolbar.notificationsItem(in: window) {
            popover.show(relativeTo: bell)
        } else {
            contentView.layoutSubtreeIfNeeded()
            let bounds = contentView.bounds
            let anchorRect = NSRect(x: 12, y: bounds.maxY - 8, width: 1, height: 1)
            popover.show(relativeTo: anchorRect, of: contentView, preferredEdge: .maxY)
        }
        // The popover never becomes the app's key window: it shares key state with the main
        // window, whose first responder stays the terminal, so Tab and typing would reach the
        // terminal behind it. Its content takes first responder instead; the terminal focus
        // repairs check `holdsKeyboardFocus` so they do not take it back while it is open.
        let popoverWindow = hostingController.view.window
#if DEBUG
        focusProbe.start(popoverWindow: popoverWindow)
#endif
        popoverWindow?.makeFirstResponder(hostingController.view)
#if DEBUG
        dlog("popover.focus take responder=\(popoverWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") " +
             "popoverIsAppKey=\(NSApp.keyWindow === popoverWindow && popoverWindow != nil ? 1 : 0)")
#endif
    }

#if DEBUG
    private let focusProbe = NotificationsPopoverFocusProbe()
#endif

    /// Whether `responder` belongs to the open popover's content.
    func holdsKeyboardFocus(_ responder: NSResponder?) -> Bool {
        guard popover.isShown, let content = popover.contentViewController?.view else { return false }
        var current = responder
        while let candidate = current {
            if candidate === content { return true }
            current = candidate.nextResponder
        }
        return false
    }

    @discardableResult
    func dismissIfShown() -> Bool {
        guard popover.isShown else { return false }
        popover.performClose(nil)
        return true
    }

    private static func preferredMainWindow() -> NSWindow? {
        if let key = NSApp.keyWindow, key.hasProgramaMainIdentifier { return key }
        if let main = NSApp.mainWindow, main.hasProgramaMainIdentifier { return main }
        return NSApp.orderedWindows.first { $0.hasProgramaMainIdentifier && $0.isVisible }
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        // Clear the content view controller to stop SwiftUI observers when popover is hidden
        popover.contentViewController = nil
#if DEBUG
        focusProbe.stop()
        // UI-test seam: lets XCUITests check that typing stayed out of the terminal while the
        // popover was open, without the control socket. No-op unless PROGRAMA_UI_TEST_KEYEQUIV_PATH is set.
        if UITestRecorder.isEnabled,
           let panel = AppDelegate.shared?.tabManager?.selectedWorkspace?.focusedTerminalPanel {
            UITestRecorder.record([
                "terminalTextAtNotificationsPopoverClose":
                    TerminalController.shared.readTerminalTextForSnapshot(terminalPanel: panel, lineLimit: 200) ?? ""
            ])
        }
#endif
    }
}

private struct NotificationsPopoverView: View {
    @ObservedObject var notificationStore: TerminalNotificationStore
    @ObservedObject private var pendingReviewStore = PendingReviewStore.shared
    @ObservedObject private var keyboardShortcutSettingsObserver = KeyboardShortcutSettingsObserver.shared
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(String(localized: "notifications.title", defaultValue: "Notifications"))
                    .font(.headline)
                Spacer()
                Button(action: jumpToLatestUnread) {
                    HStack(spacing: 6) {
                        Text(String(localized: "notifications.jumpToLatest", defaultValue: "Jump to Latest"))
                        Text(jumpToUnreadShortcut.displayString)
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("notificationsPopover.jumpToLatest")
                .accessibilityValue(jumpToUnreadShortcut.displayString)
                .safeHelp(
                    KeyboardShortcutSettings.Action.jumpToUnread.tooltip(
                        String(localized: "notifications.jumpToLatest", defaultValue: "Jump to Latest")
                    )
                )
                .disabled(!hasUnreadNotifications)

                Button(String(localized: "notifications.clearAll", defaultValue: "Clear All")) {
                    notificationStore.clearAll()
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("notificationsPopover.clearAll")
                .disabled(notificationStore.notifications.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if NotificationsPopoverController.isEmpty(notifications: notificationStore, pendingReviews: pendingReviewStore) {
                VStack(spacing: 8) {
                    Image(systemName: "bell.slash")
                        .symbolRasterSize(28)
                        .foregroundColor(.secondary)
                    Text(String(localized: "notifications.empty.title", defaultValue: "No notifications yet"))
                        .font(.headline)
                    Text(String(localized: "notifications.empty.subtitle", defaultValue: "Desktop notifications will appear here."))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(minWidth: 420, idealWidth: 520, maxWidth: 640, minHeight: 180)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        PendingReviewSection(
                            store: pendingReviewStore,
                            compact: true,
                            onReopen: { item, source in
                                pendingReviewStore.reopen(item: item, source: source) { outcome in
                                    if outcome.didOpenOrFocus {
                                        onDismiss()
                                    }
                                }
                            }
                        )

                        if !pendingReviewStore.items.isEmpty && !notificationStore.notifications.isEmpty {
                            Divider()
                                .padding(.vertical, 4)
                        }

                        ForEach(notificationStore.notifications) { notification in
                            NotificationPopoverRow(
                                notification: notification,
                                tabTitle: tabTitle(for: notification.tabId),
                                onOpen: { open(notification) },
                                onClear: { notificationStore.remove(id: notification.id) },
                                onMarkRead: { notificationStore.markRead(id: notification.id) },
                                onMarkUnread: { notificationStore.markUnread(id: notification.id) }
                            )
                        }
                    }
                    .padding(12)
                }
                .frame(minWidth: 420, idealWidth: 520, maxWidth: 640, minHeight: 320, maxHeight: 480)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            pendingReviewStore.refreshProjection(fetchMissingReadiness: true)
        }
    }

    private func tabTitle(for tabId: UUID?) -> String? {
        tabId.flatMap { AppDelegate.shared?.tabTitle(for: $0) }
    }

    private var jumpToUnreadShortcut: StoredShortcut {
        let _ = keyboardShortcutSettingsObserver.revision
        return KeyboardShortcutSettings.shortcut(for: .jumpToUnread)
    }

    private var hasUnreadNotifications: Bool {
        notificationStore.notifications.contains(where: { !$0.isRead })
    }

    private func jumpToLatestUnread() {
        AppDelegate.shared?.jumpToLatestUnread()
        onDismiss()
    }

    private func open(_ notification: TerminalNotification) {
        AppDelegate.shared?.openNotification(notification)
        onDismiss()
    }
}

private struct NotificationPopoverRow: View {
    let notification: TerminalNotification
    let tabTitle: String?
    let onOpen: () -> Void
    let onClear: () -> Void
    let onMarkRead: () -> Void
    let onMarkUnread: () -> Void

    @State private var isRowHovering = false
    @FocusState private var isRowFocused: Bool
    @State private var isClearHovering = false
    @FocusState private var isClearFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(notification.isRead ? Color.clear : programaAccentColor())
                        .frame(width: 8, height: 8)
                        .overlay(
                            Circle()
                                .stroke(programaAccentColor().opacity(notification.isRead ? 0.2 : 1), lineWidth: 1)
                        )
                        .padding(.top, 6)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(notification.title)
                                .font(.headline)
                                .foregroundColor(.primary)
                            Spacer()
                            Text(notification.createdAt.formatted(date: .omitted, time: .shortened))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        if !notification.body.isEmpty {
                            Text(notification.body)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(3)
                        }

                        if let tabTitle {
                            Text(tabTitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Spacer(minLength: 0)
                }
                .padding(.trailing, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .singleKeyboardStop(onActivate: onOpen)
            .focused($isRowFocused)
            .onHover { hovering in isRowHovering = hovering }
            .accessibilityIdentifier("NotificationPopoverRow.\(notification.id.uuidString)")
            // XCUITest's `.click()` is not always reliable for SwiftUI `Button`s hosted in an `NSPopover`.
            // Provide an explicit accessibility action so AXPress always routes to `onOpen`.
            .accessibilityAction { onOpen() }
            // A SwiftUI `.contextMenu` here hangs off `isRowHovering`/`isRowFocused`
            // state: `onHover(false)` fires as the pointer moves from the row onto the
            // open menu, re-evaluating this view's body and rebuilding the menu, which
            // macOS then closes out from under the click. A native NSMenu shown from a
            // right-mouse-down/ctrl-click catcher is immune to that re-evaluation. It sits
            // in an overlay so it hit-tests above the SwiftUI button.
            .overlay(
                NotificationRowContextMenuCatcher(
                    isRead: notification.isRead,
                    onMarkRead: onMarkRead,
                    onMarkUnread: onMarkUnread
                )
            )

            Button(action: onClear) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
                    .padding(4)
                    .background(
                        Circle()
                            .strokeBorder(programaAccentColor(), lineWidth: (isClearHovering || isClearFocused) ? 1.5 : 0)
                    )
            }
            .buttonStyle(.plain)
            .singleKeyboardStop(onActivate: onClear)
            .focused($isClearFocused)
            .onHover { hovering in isClearHovering = hovering }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(programaAccentColor(), lineWidth: (isRowHovering || isRowFocused) ? 1.5 : 0)
                )
        )
    }
}

/// Right-click catcher backing `NotificationPopoverRow`'s context menu. Sized to match
/// the row via `.background(...)`; only intercepts right-click / ctrl-click — every
/// other event falls through to the SwiftUI button/hover handling underneath.
private struct NotificationRowContextMenuCatcher: NSViewRepresentable {
    let isRead: Bool
    let onMarkRead: () -> Void
    let onMarkUnread: () -> Void

    func makeNSView(context: Context) -> NotificationRowContextMenuNSView {
        NotificationRowContextMenuNSView()
    }

    func updateNSView(_ nsView: NotificationRowContextMenuNSView, context: Context) {
        nsView.isRead = isRead
        nsView.onMarkRead = onMarkRead
        nsView.onMarkUnread = onMarkUnread
    }
}

private final class NotificationRowContextMenuNSView: NSView {
    var isRead = false
    var onMarkRead: (() -> Void)?
    var onMarkUnread: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only intercept right-click and ctrl-click (left-click with the control key
        // held, which AppKit does not always redirect to rightMouseDown on its own) so
        // plain left-click, hover, and keyboard focus continue to hit-test through to
        // the SwiftUI button underneath.
        guard let event = NSApp.currentEvent else { return nil }
        let isCtrlClick = event.type == .leftMouseDown && event.modifierFlags.contains(.control)
        guard event.type == .rightMouseDown || isCtrlClick else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        guard event.modifierFlags.contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        showContextMenu(for: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        showContextMenu(for: event)
    }

    private func showContextMenu(for event: NSEvent) {
        let menu = NSMenu()
        if isRead {
            let item = NSMenuItem(
                title: String(localized: "notificationsPopover.markUnread", defaultValue: "Mark as Unread"),
                action: #selector(markUnreadAction),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        } else {
            let item = NSMenuItem(
                title: String(localized: "notificationsPopover.markRead", defaultValue: "Mark as Read"),
                action: #selector(markReadAction),
                keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func markReadAction() { onMarkRead?() }
    @objc private func markUnreadAction() { onMarkUnread?() }
}

#if DEBUG
/// Debug-log trail of keyboard focus while the notifications popover is open: which window is
/// key, what its first responder is, and the call stack behind every key-window change.
@MainActor
final class NotificationsPopoverFocusProbe {
    private var observers: [NSObjectProtocol] = []

    func start(popoverWindow: NSWindow?) {
        stop()
        Self.log("show", popoverWindow: popoverWindow)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
                let stack = Thread.callStackSymbols.dropFirst(1).prefix(16)
                    .map { $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).joined(separator: " ") }
                    .joined(separator: " | ")
                MainActor.assumeIsolated {
                    let window = (note.object as? NSWindow).map(Self.describe) ?? "nil"
                    dlog("popover.focus \(name.rawValue) window={\(window)} stack=\(stack)")
                }
            })
        }
        for delay in [0.05, 0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak popoverWindow] in
                Self.log("after \(delay)s", popoverWindow: popoverWindow)
            }
        }
    }

    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }

    static func logKey(_ event: NSEvent) {
        let target = event.window.map(describe) ?? "nil"
        let key = NSApp.keyWindow.map(describe) ?? "nil"
        dlog("popover.focus keyDown keyCode=\(event.keyCode) eventWindow={\(target)} keyWindow={\(key)}")
    }

    private static func log(_ stage: String, popoverWindow: NSWindow?) {
        let popover = popoverWindow.map(describe) ?? "nil"
        let key = NSApp.keyWindow.map(describe) ?? "nil"
        let main = NSApp.mainWindow.map(describe) ?? "nil"
        dlog("popover.focus \(stage) active=\(NSApp.isActive ? 1 : 0) popover={\(popover)} key={\(key)} main={\(main)}")
    }

    private static func describe(_ window: NSWindow) -> String {
        let responder = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        return "\(type(of: window)) id=\(window.identifier?.rawValue ?? "-") appKey=\(NSApp.keyWindow === window ? 1 : 0) " +
            "isKey=\(window.isKeyWindow ? 1 : 0) " +
            "canBecomeKey=\(window.canBecomeKey ? 1 : 0) visible=\(window.isVisible ? 1 : 0) firstResponder=\(responder)"
    }
}
#endif
