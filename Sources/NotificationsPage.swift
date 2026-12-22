import SwiftUI

/// Tagged focus identifier across sections of the local attention list so approval gates, pending
/// reviews, terminal notifications, and companion items reconcile keyboard focus without ID collisions.
nonisolated enum AttentionFocusID: Hashable, Sendable {
    case approvalGate(UUID)
    /// A button or the feedback field inside that gate's row, by name.
    case approvalGateControl(UUID, String)
    case pendingReview(String)
    case notification(UUID)

    /// The gate whose row, or a control in it, has focus.
    var gateID: UUID? {
        switch self {
        case .approvalGate(let id), .approvalGateControl(let id, _): id
        case .pendingReview, .notification: nil
        }
    }
}

nonisolated enum AttentionPageSelection {
    static func reconcile<ID: Hashable>(_ selectedId: ID?, visibleIds: [ID]) -> ID? {
        if let selectedId, visibleIds.contains(selectedId) { return selectedId }
        return visibleIds.first
    }
}

enum NotificationPageSelection {
    static func reconcile(_ selectedId: UUID?, visibleIds: [UUID]) -> UUID? {
        AttentionPageSelection.reconcile(selectedId, visibleIds: visibleIds)
    }
}

struct NotificationsPage: View {
    @EnvironmentObject var notificationStore: TerminalNotificationStore
    @EnvironmentObject var tabManager: TabManager
    @Binding var selection: SidebarSelection
    @FocusState private var focusedItemId: AttentionFocusID?
    @State private var unreadOnly = false
    @ObservedObject private var waitingGates = WaitingGates.shared
    @ObservedObject private var pendingReviewStore = PendingReviewStore.shared
    @ObservedObject private var keyboardShortcutSettingsObserver = KeyboardShortcutSettingsObserver.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if waitingGates.rows.isEmpty && visibleNotifications.isEmpty
                && pendingReviewStore.items.isEmpty && pendingReviewStore.lastNotice == nil {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        WaitingGateSection(gates: waitingGates, compact: false, focusedItemId: $focusedItemId)

                        if !waitingGates.rows.isEmpty && !(pendingReviewStore.items.isEmpty && visibleNotifications.isEmpty) {
                            Divider()
                                .padding(.vertical, 4)
                        }

                        PendingReviewSection(
                            store: pendingReviewStore,
                            compact: false,
                            focusedItemId: $focusedItemId,
                            onReopen: { item, source in
                                guard NSApp.currentEvent?.isKeyRepeat != true else { return }
                                pendingReviewStore.reopen(item: item, source: source) { outcome in
                                    if outcome.didOpenOrFocus {
                                        selection = .tabs
                                    }
                                }
                            }
                        )

                        if !pendingReviewStore.items.isEmpty && !visibleNotifications.isEmpty {
                            Divider()
                                .padding(.vertical, 4)
                        }

                        ForEach(visibleNotifications) { notification in
                            NotificationRow(
                                notification: notification,
                                tabTitle: tabTitle(for: notification.tabId),
                                onOpen: {
                                    // Focus can arrive here from a gate that was just settled with Return.
                                    guard NSApp.currentEvent?.isKeyRepeat != true else { return }
                                    // SwiftUI action closures are not guaranteed to run on the main actor.
                                    // Ensure window focus + tab selection happens on the main thread.
                                    DispatchQueue.main.async {
                                        AppDelegate.shared?.openNotification(notification)
                                        // A Browsee chat opens in Browsee; the list stays put.
                                        if notification.tabId != nil { selection = .tabs }
                                    }
                                },
                                onClear: {
                                    notificationStore.remove(id: notification.id)
                                },
                                onToggleRead: {
                                    if notification.isRead {
                                        notificationStore.markUnread(id: notification.id)
                                    } else {
                                        notificationStore.markRead(id: notification.id)
                                    }
                                },
                                focusedItemId: $focusedItemId
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            waitingGates.refresh()
            pendingReviewStore.refreshProjection(fetchMissingReadiness: true)
            reconcileFocus(initialize: true)
        }
        .onChange(of: visibleFocusIds) {
            reconcileFocus()
        }
        .onChange(of: selection) {
            if selection == .notifications {
                waitingGates.refresh()
                pendingReviewStore.refreshProjection(fetchMissingReadiness: true)
            }
            reconcileFocus(initialize: true)
        }
    }

    private var visibleNotifications: [TerminalNotification] {
        notificationStore.notifications.filter { !unreadOnly || !$0.isRead }
    }

    private var visibleFocusIds: [AttentionFocusID] {
        waitingGates.rows.map { .approvalGate($0.id) }
            + pendingReviewStore.items.map { .pendingReview($0.id) }
            + visibleNotifications.map { .notification($0.id) }
    }

    private func reconcileFocus(initialize: Bool = false) {
        guard selection == .notifications else { return }
        // A nil row focus can mean the user is operating a filter or row action.
        // Incoming notifications must not pull focus away from that control.
        guard initialize || focusedItemId != nil else { return }
        // Nor away from a gate's button or feedback, for as long as the gate is listed.
        if let id = focusedItemId?.gateID, visibleFocusIds.contains(.approvalGate(id)) { return }
        focusedItemId = AttentionPageSelection.reconcile(
            focusedItemId, visibleIds: visibleFocusIds
        )
    }

    private var header: some View {
        HStack {
            Text(String(localized: "notifications.title", defaultValue: "Notifications"))
                .font(.title2)
                .fontWeight(.semibold)

            Spacer()

            Toggle(String(localized: "notifications.unreadOnly", defaultValue: "Unread only"), isOn: $unreadOnly)
                .toggleStyle(.button)
                .frame(minHeight: 44)

            if !notificationStore.notifications.isEmpty {
                jumpToUnreadButton

                Button(String(localized: "notifications.clearAll", defaultValue: "Clear All")) {
                    notificationStore.clearAll()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "bell.slash")
                .symbolRasterSize(32)
                .foregroundColor(.secondary)
            Text(unreadOnly
                 ? String(localized: "notifications.empty.unread", defaultValue: "No unread notifications")
                 : String(localized: "notifications.empty.title", defaultValue: "No notifications yet"))
                .font(.headline)
            Text(String(localized: "notifications.empty.description", defaultValue: "Desktop notifications will appear here for quick review."))
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var jumpToUnreadButton: some View {
        if let key = jumpToUnreadShortcut.keyEquivalent {
            Button(action: {
                AppDelegate.shared?.jumpToLatestUnread()
            }) {
                HStack(spacing: 6) {
                    Text(String(localized: "notifications.jumpToLatestUnread", defaultValue: "Jump to Latest Unread"))
                    ShortcutAnnotation(text: jumpToUnreadShortcut.displayString)
                }
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(key, modifiers: jumpToUnreadShortcut.eventModifiers)
            .safeHelp(KeyboardShortcutSettings.Action.jumpToUnread.tooltip(String(localized: "notifications.jumpToLatestUnread", defaultValue: "Jump to Latest Unread")))
            .disabled(!hasUnreadNotifications)
        } else {
            Button(action: {
                AppDelegate.shared?.jumpToLatestUnread()
            }) {
                HStack(spacing: 6) {
                    Text(String(localized: "notifications.jumpToLatestUnread", defaultValue: "Jump to Latest Unread"))
                    ShortcutAnnotation(text: jumpToUnreadShortcut.displayString)
                }
            }
            .buttonStyle(.bordered)
            .safeHelp(KeyboardShortcutSettings.Action.jumpToUnread.tooltip(String(localized: "notifications.jumpToLatestUnread", defaultValue: "Jump to Latest Unread")))
            .disabled(!hasUnreadNotifications)
        }
    }

    private var jumpToUnreadShortcut: StoredShortcut {
        let _ = keyboardShortcutSettingsObserver.revision
        return KeyboardShortcutSettings.shortcut(for: .jumpToUnread)
    }

    private func tabTitle(for tabId: UUID?) -> String? {
        guard let tabId else { return nil }
        return AppDelegate.shared?.tabTitle(for: tabId) ?? tabManager.tabs.first(where: { $0.id == tabId })?.title
    }

    private var hasUnreadNotifications: Bool {
        notificationStore.notifications.contains(where: { !$0.isRead })
    }
}

struct ShortcutAnnotation: View {
    let text: String
    var accessibilityIdentifier: String? = nil

    @ViewBuilder
    var body: some View {
        if text.isEmpty {
            EmptyView()
        } else if let accessibilityIdentifier {
            badge.accessibilityIdentifier(accessibilityIdentifier)
        } else {
            badge
        }
    }

    private var badge: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: ChromeScale.chipCornerRadius)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
    }
}

private struct NotificationRow: View {
    let notification: TerminalNotification
    let tabTitle: String?
    let onOpen: () -> Void
    let onClear: () -> Void
    let onToggleRead: () -> Void
    let focusedItemId: FocusState<AttentionFocusID?>.Binding
    @State private var isExpanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 12) {
                    Circle()
                        .fill(notification.isRead ? Color.clear : programaAccentColor())
                        .frame(width: 8, height: 8)
                        .overlay(
                            Circle()
                                .stroke(programaAccentColor().opacity(notification.isRead ? 0.2 : 1), lineWidth: 1)
                        )
                        .padding(.top, 6)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(notification.title)
                                .font(.headline)
                                .foregroundColor(.primary)
                            Spacer()
                            Text(notification.createdAt.formatted(date: .omitted, time: .shortened))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        if !notification.subtitle.isEmpty {
                            Text(notification.subtitle)
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.secondary)
                        }

                        if let request = notification.request {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: request.tool)
                                    .font(.subheadline.weight(.medium))
                                if let command = request.command {
                                    Text(verbatim: command)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(isExpanded ? nil : 3)
                                }
                                if let path = request.path {
                                    Text(verbatim: path)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(isExpanded ? nil : 1)
                                }
                                ForEach(request.arguments ?? [], id: \.name) { argument in
                                    Text(verbatim: "\(argument.name): \(argument.value)")
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(isExpanded ? nil : 1)
                                }
                            }
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                        } else if !notification.body.isEmpty {
                            Text(notification.body)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(isExpanded ? nil : 3)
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
            .accessibilityIdentifier("NotificationRow.\(notification.id.uuidString)")
            .focusable()
            .focused(focusedItemId, equals: .notification(notification.id))
            .modifier(DefaultActionModifier(isActive: focusedItemId.wrappedValue == .notification(notification.id)))

            VStack(alignment: .trailing, spacing: 4) {
                Button(action: onClear) {
                    Image(systemName: "xmark")
                        .font(.system(size: ChromeScale.closeIconSize, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "notifications.clear", defaultValue: "Clear notification"))

                Button(action: onToggleRead) {
                    Text(notification.isRead
                         ? String(localized: "notifications.markUnread", defaultValue: "Mark unread")
                         : String(localized: "notifications.markRead", defaultValue: "Mark read"))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)

                if !notification.body.isEmpty || notification.request != nil {
                    Button {
                        isExpanded.toggle()
                    } label: {
                        Text(isExpanded
                             ? String(localized: "notifications.showLess", defaultValue: "Show less")
                             : String(localized: "notifications.showMore", defaultValue: "Show full message"))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }
}

private struct DefaultActionModifier: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        if isActive {
            content.keyboardShortcut(.defaultAction)
        } else {
            content
        }
    }
}
