import AppKit
import Foundation
import UserNotifications
import Bonsplit

enum TaggedRunBadgeSettings {
    static let environmentKey = "PROGRAMA_TAG"
    private static let maxTagLength = 10

    static func normalizedTag(from env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        normalizedTag(env[environmentKey])
    }

    static func normalizedTag(_ rawTag: String?) -> String? {
        guard var tag = rawTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty else {
            return nil
        }
        if tag.count > maxTagLength {
            tag = String(tag.prefix(maxTagLength))
        }
        return tag
    }
}

enum AppFocusState {
    static var overrideIsFocused: Bool?

    static func isAppActive() -> Bool {
        if let overrideIsFocused {
            return overrideIsFocused
        }
        return NSApp.isActive
    }

    static func isAppFocused() -> Bool {
        if let overrideIsFocused {
            return overrideIsFocused
        }
        guard NSApp.isActive else { return false }
        guard let keyWindow = NSApp.keyWindow, keyWindow.isKeyWindow else { return false }
        // Only treat the app as "focused" for notification suppression when a main terminal window
        // is key. If Settings/About/debug panels are key, we still want notifications to show.
        return keyWindow.hasProgramaMainIdentifier
    }
}

enum NotificationAuthorizationState: Equatable {
    case unknown
    case notDetermined
    case authorized
    case denied
    case provisional
    case ephemeral

    var statusLabel: String {
        switch self {
        case .unknown, .notDetermined:
            return String(localized: "settings.notifications.permission.status.notDetermined", defaultValue: "Not Requested")
        case .authorized:
            return String(localized: "settings.notifications.permission.status.authorized", defaultValue: "Allowed")
        case .denied:
            return String(localized: "settings.notifications.permission.status.denied", defaultValue: "Denied")
        case .provisional:
            return String(localized: "settings.notifications.permission.status.provisional", defaultValue: "Deliver Quietly")
        case .ephemeral:
            return String(localized: "settings.notifications.permission.status.ephemeral", defaultValue: "Temporary")
        }
    }

    var allowsDelivery: Bool {
        switch self {
        case .authorized, .provisional, .ephemeral:
            return true
        case .unknown, .notDetermined, .denied:
            return false
        }
    }
}

struct TerminalNotification: Identifiable, Hashable {
    /// Where the notification came from, and so what opening it does.
    enum Source: Hashable {
        case terminal(tabId: UUID, surfaceId: UUID?)
        /// A Browsee chat waiting on the owner. It has no workspace; opening it rechecks the request first.
        case browseeChat(BrowseeChatAttention.Request)
    }

    let id: UUID
    let source: Source
    let title: String
    let subtitle: String
    let body: String
    let createdAt: Date
    var isRead: Bool
    /// Set when the agent is blocked on this prompt; the notification leaves once the prompt is answered.
    var promptKind: ProgramStatusKind? = nil
    var request: ApprovalRequest? = nil

    init(
        id: UUID, source: Source, title: String, subtitle: String, body: String, createdAt: Date, isRead: Bool,
        promptKind: ProgramStatusKind? = nil, request: ApprovalRequest? = nil
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.createdAt = createdAt
        self.isRead = isRead
        self.promptKind = promptKind
        self.request = request
    }

    init(
        id: UUID, tabId: UUID, surfaceId: UUID?, title: String, subtitle: String, body: String, createdAt: Date,
        isRead: Bool, promptKind: ProgramStatusKind? = nil, request: ApprovalRequest? = nil
    ) {
        self.init(
            id: id, source: .terminal(tabId: tabId, surfaceId: surfaceId), title: title, subtitle: subtitle, body: body,
            createdAt: createdAt, isRead: isRead, promptKind: promptKind, request: request
        )
    }

    /// The workspace this notification belongs to; nil for a source outside the terminal.
    var tabId: UUID? {
        guard case let .terminal(tabId, _) = source else { return nil }
        return tabId
    }

    var surfaceId: UUID? {
        guard case let .terminal(_, surfaceId) = source else { return nil }
        return surfaceId
    }

    var browseeRequest: BrowseeChatAttention.Request? {
        guard case let .browseeChat(request) = source else { return nil }
        return request
    }
}

/// The lock screen gets a scrubbed copy. Cards and the in-app list keep the original text.
nonisolated enum ApprovalBannerText {
    static func display(_ text: String) -> String {
        // A hook may have cut off the password reader or a filename suffix before adding option labels.
        guard text.utf8.count <= 4096, !text.contains("…") else { return "…" }
        return hidingPaths(ApprovalRedactor.redact(text))
    }

    /// `text` with every word that holds a path hidden. In a command, a quoted or escaped word is hidden whole, so a
    /// path with spaces leaves no part behind, and an open quote (a cut-off command) runs to the end.
    static func hidingPaths(_ text: String) -> String {
        if let run = text.range(of: GlobalChatPrompt.runPrefix) {
            return hidingPaths(in: String(text[..<run.upperBound]), word: proseWord)
                + hidingPaths(in: String(text[run.upperBound...]), word: shellWord)
        }
        // A file approval's operand is one path, spaces included.
        if let use = text.range(of: #"Permission to use \S+ on "#, options: .regularExpression) {
            return hidingPaths(in: String(text[..<use.upperBound]), word: proseWord) + "<path>"
        }
        return hidingPaths(in: text, word: proseWord)
    }

    /// A command's output, line by line, with quoted paths hidden whole.
    static func hidingPaths(inOutput output: String) -> String {
        output.split(separator: "\n", omittingEmptySubsequences: false)
            .map { hidingPaths(in: String($0), word: shellWord) }.joined(separator: "\n")
    }

    private static let shellWord = #"(?:"(?:[^"\\]|\\[\s\S])*(?:"|\z)|'[^']*(?:'|\z)|\\[\s\S]|[^\s"'\\])+"#
    // In prose the apostrophe in "Bob's" is not an opening quote.
    private static let proseWord = #"(?:"(?:[^"\\]|\\[\s\S])*(?:"|\z)|(?<!\p{L})'[^']*(?:'|\z)|(?<=\p{L})'|\\[\s\S]|[^\s"'\\])+"#

    // Include dotfiles and extensions, while leaving decimal version numbers alone.
    private static let filePattern = try? NSRegularExpression(pattern: #"\.[\p{L}_]|(?<!\p{N})\.\p{N}"#)

    private static func namesFile(_ word: Substring) -> Bool {
        if word.contains("/") || word.contains("\\") || word.drop(while: { "\"'(<>".contains($0) }).hasPrefix("~") {
            return true
        }
        guard let filePattern else { return true }
        let value = String(word)
        let range = NSRange(location: 0, length: value.utf16.count)
        return filePattern.rangeOfFirstMatch(in: value, range: range).location != NSNotFound
    }

    private static func hidingPaths(in text: String, word: String) -> String {
        var result = ""
        var rest = text[...]
        while let range = rest.range(of: word, options: .regularExpression) {
            let found = rest[range]
            result += rest[..<range.lowerBound]
            result += namesFile(found) ? "<path>" : found
            rest = rest[range.upperBound...]
        }
        return result + rest
    }
}

extension TerminalNotification {
    /// This text as the system banner shows it.
    nonisolated func bannerText(_ text: String) -> String {
        ApprovalBannerText.display(text)
    }

    nonisolated var bannerSubtitle: String {
        // The localized attribution precedes the untrusted tab title in both languages.
        let prefix = TerminalNotificationStore.terminalOutputSubtitle(tabTitle: "")
        guard subtitle.hasPrefix(prefix) else { return bannerText(subtitle) }
        let tab = String(subtitle.dropFirst(prefix.count))
        return TerminalNotificationStore.terminalOutputSubtitle(tabTitle: bannerText(tab))
    }
}

@MainActor
final class TerminalNotificationStore: ObservableObject {
    private struct TabSurfaceKey: Hashable {
        let tabId: UUID
        let surfaceId: UUID?
    }

    private struct NotificationIndexes {
        var unreadCount = 0
        var unreadCountByTabId: [UUID: Int] = [:]
        var unreadByTabSurface = Set<TabSurfaceKey>()
        var latestUnreadByTabId: [UUID: TerminalNotification] = [:]
        var latestByTabId: [UUID: TerminalNotification] = [:]
    }

    static let shared = TerminalNotificationStore()

    static let categoryIdentifier = "com.darkroom.programa.userNotification"
    static let actionShowIdentifier = "com.darkroom.programa.userNotification.show"

    /// Subtitle for notifications that a program requested through terminal output (OSC 9,
    /// 777, 99). It names the source so a program can never pass its text off as a
    /// notification from Programa itself; keep it non-empty.
    nonisolated static func terminalOutputSubtitle(tabTitle: String) -> String {
        String(
            format: String(
                localized: "notification.terminalOutput.subtitle",
                defaultValue: "Terminal output · %@"
            ),
            tabTitle
        )
    }

    private enum AuthorizationRequestOrigin: String {
        case notificationDelivery = "notification_delivery"
        case settingsButton = "settings_button"
    }

    @Published private(set) var notifications: [TerminalNotification] = [] {
        didSet {
            indexes = Self.buildIndexes(for: notifications)
            refreshDockBadge()
        }
    }
    @Published private(set) var focusedReadIndicatorByTabId: [UUID: UUID] = [:]
    @Published private(set) var authorizationState: NotificationAuthorizationState = .unknown

    private let center = UserNotificationCenterService.shared
    private var hasRequestedAutomaticAuthorization = false
    private var hasDeferredAuthorizationRequest = false
    private var hasPromptedForSettings = false
    private let settingsPromptWindowRetryDelay: TimeInterval = 0.5
    private let settingsPromptWindowRetryLimit = 20
    private var notificationSettingsWindowProvider: () -> NSWindow? = {
        NSApp.keyWindow ?? NSApp.mainWindow
    }
    private var notificationSettingsAlertFactory: () -> NSAlert = {
        NSAlert()
    }
    private var notificationSettingsScheduler: (_ delay: TimeInterval, _ block: @escaping () -> Void) -> Void = {
        delay,
        block in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            block()
        }
    }
    private var notificationSettingsURLOpener: (URL) -> Void = { url in
        NSWorkspace.shared.open(url)
    }
    private var notificationDeliveryHandler: (TerminalNotificationStore, TerminalNotification) -> Void = {
        store,
        notification in
        store.scheduleUserNotification(notification)
    }
    private var suppressedNotificationFeedbackHandler: (TerminalNotificationStore, TerminalNotification) -> Void = {
        store,
        notification in
        store.playSuppressedNotificationFeedback(for: notification)
    }
    private var lastNotificationDateByCooldownKey: [String: Date] = [:]
    private var indexes = NotificationIndexes()

    private init() {
        indexes = Self.buildIndexes(for: notifications)
        refreshDockBadge()
        refreshAuthorizationStatus()
    }

    static func dockBadgeLabel(unreadCount: Int, isEnabled: Bool, runTag: String? = nil) -> String? {
        let unreadLabel: String? = {
            guard isEnabled, unreadCount > 0 else { return nil }
            if unreadCount > 99 {
                return "99+"
            }
            return String(unreadCount)
        }()

        if let tag = TaggedRunBadgeSettings.normalizedTag(runTag) {
            if let unreadLabel {
                return "\(tag):\(unreadLabel)"
            }
            return tag
        }

        return unreadLabel
    }

    var unreadCount: Int {
        indexes.unreadCount
    }

    private func logAuthorization(_ message: String) {
#if DEBUG
        dlog("notification.auth \(message)")
#endif
        NSLog("notification.auth %@", message)
    }

    private static func authorizationStatusLabel(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined:
            return "notDetermined"
        case .denied:
            return "denied"
        case .authorized:
            return "authorized"
        case .provisional:
            return "provisional"
        case .ephemeral:
            return "ephemeral"
        @unknown default:
            return "unknown(\(status.rawValue))"
        }
    }

    func refreshAuthorizationStatus() {
        center.authorizationStatus { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let status):
                self.authorizationState = Self.authorizationState(from: status)
                self.logAuthorization(
                    "refresh status=\(Self.authorizationStatusLabel(status)) mapped=\(self.authorizationState.statusLabel)"
                )
            case .failure(let failure):
                self.logAuthorization("refresh failed=\(failure)")
            }
        }
    }

    func requestAuthorizationFromSettings() {
        logAuthorization("settings request tapped state=\(authorizationState.statusLabel)")
        ensureAuthorization(origin: .settingsButton) { _ in }
    }

    func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") else {
            return
        }
        logAuthorization("open settings url=\(url.absoluteString)")
        notificationSettingsURLOpener(url)
    }

    func handleApplicationDidBecomeActive() {
        logAuthorization("app became active deferred=\(hasDeferredAuthorizationRequest)")
        if hasDeferredAuthorizationRequest {
            hasDeferredAuthorizationRequest = false
            // Only delivery-triggered requests defer, so the replay keeps that origin and stays
            // under the automatic-request rules (once per launch, never under automated tests).
            ensureAuthorization(origin: .notificationDelivery) { _ in }
            return
        }
        refreshAuthorizationStatus()
    }

    func unreadCount(forTabId tabId: UUID) -> Int {
        indexes.unreadCountByTabId[tabId] ?? 0
    }

    func hasUnreadNotification(forTabId tabId: UUID, surfaceId: UUID?) -> Bool {
        indexes.unreadByTabSurface.contains(TabSurfaceKey(tabId: tabId, surfaceId: surfaceId))
    }

    func hasVisibleNotificationIndicator(forTabId tabId: UUID, surfaceId: UUID?) -> Bool {
        hasUnreadNotification(forTabId: tabId, surfaceId: surfaceId) ||
            focusedReadIndicatorByTabId[tabId] == surfaceId
    }

    func latestNotification(forTabId tabId: UUID) -> TerminalNotification? {
        indexes.latestByTabId[tabId]
    }

    func clearLatestNotification(forTabId tabId: UUID) {
        guard let latestNotification = indexes.latestByTabId[tabId] else { return }
        remove(id: latestNotification.id)
    }

    func focusedReadIndicatorSurfaceId(forTabId tabId: UUID) -> UUID? {
        focusedReadIndicatorByTabId[tabId]
    }

    func addNotification(
        tabId: UUID,
        surfaceId: UUID?,
        title: String,
        subtitle: String,
        body: String,
        cooldownKey: String? = nil,
        cooldownInterval: TimeInterval? = nil,
        // false while a socket client shows this kind's banner itself (`notification.claim_banners`);
        // the list, sidebar and Dock badge still update.
        deliversBanner: Bool = true,
        promptKind: ProgramStatusKind? = nil,
        request: ApprovalRequest? = nil
    ) {
        let now = Date()
        let resolvedCooldownInterval: TimeInterval?
        if let cooldownInterval, cooldownInterval.isFinite, cooldownInterval > 0 {
            resolvedCooldownInterval = cooldownInterval
        } else {
            resolvedCooldownInterval = nil
        }
        if let cooldownKey,
           let resolvedCooldownInterval,
           let lastNotificationDate = lastNotificationDateByCooldownKey[cooldownKey],
           now.timeIntervalSince(lastNotificationDate) < resolvedCooldownInterval {
            return
        }

        var updated = notifications
        var idsToClear: [String] = []
        updated.removeAll { existing in
            guard existing.tabId == tabId, existing.surfaceId == surfaceId else { return false }
            idsToClear.append(existing.id.uuidString)
            return true
        }

        if let existingIndicatorSurfaceId = focusedReadIndicatorByTabId[tabId],
           existingIndicatorSurfaceId != surfaceId {
            focusedReadIndicatorByTabId.removeValue(forKey: tabId)
        }

        // Judge focus state by the tab manager that owns this tab — the primary
        // window's manager gives wrong answers for tabs in secondary windows.
        //
        // NOTE: reaching back into AppDelegate.shared for tab-manager lookups is a layering
        // smell; the store should arguably be handed the owning TabManager(s). Untangling it
        // needs a design pass on how the store is scoped/injected across windows.
        let owningTabManager = AppDelegate.shared?.tabManagerFor(tabId: tabId) ?? AppDelegate.shared?.tabManager
        let isActiveTab = owningTabManager?.selectedTabId == tabId
        let focusedSurfaceId = owningTabManager?.focusedSurfaceId(for: tabId)
        let isFocusedSurface = surfaceId == nil || focusedSurfaceId == surfaceId
        let isFocusedPanel = isActiveTab && isFocusedSurface
        let isAppFocused = AppFocusState.isAppFocused()
        let isOwningWindowKey = AppDelegate.shared?.mainWindowContainingWorkspace(tabId)?.isKeyWindow == true
        let shouldSuppressExternalDelivery = isAppFocused && isOwningWindowKey && isFocusedPanel
        if shouldSuppressExternalDelivery {
            setFocusedReadIndicator(forTabId: tabId, surfaceId: surfaceId)
        }

        let notification = TerminalNotification(
            id: UUID(),
            tabId: tabId,
            surfaceId: surfaceId,
            title: title,
            subtitle: subtitle,
            body: body,
            createdAt: now,
            isRead: false,
            promptKind: promptKind,
            request: request
        )
        updated.insert(notification, at: 0)
        notifications = updated
        if let cooldownKey, resolvedCooldownInterval != nil {
            if lastNotificationDateByCooldownKey.count > 128 {
                let cutoff = now.addingTimeInterval(-3600)
                lastNotificationDateByCooldownKey = lastNotificationDateByCooldownKey.filter { $0.value > cutoff }
            }
            lastNotificationDateByCooldownKey[cooldownKey] = now
        }
        if !idsToClear.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: idsToClear)
            center.removePendingNotificationRequests(withIdentifiers: idsToClear)
        }
        if shouldSuppressExternalDelivery {
            suppressedNotificationFeedbackHandler(self, notification)
        } else if deliversBanner {
#if DEBUG
            bannerHandoffCountForTesting += 1
#endif
            notificationDeliveryHandler(self, notification)
        }
    }

    /// Shows a waiting Browsee chat, replacing any earlier item for the same chat. List only: Browsee asks on the
    /// Mac itself and Mesinyer owns away alerts, so no banner goes out from here.
    func showBrowseeChat(_ item: BrowseeChatAttention.Item, now: Date = Date()) {
        var updated = notifications
        let replaced = updated.filter { $0.browseeRequest?.chatID == item.request.chatID }
        if replaced.count == 1, replaced[0].browseeRequest == item.request, replaced[0].title == Self.browseeTitle(item) {
            return
        }
        updated.removeAll { $0.browseeRequest?.chatID == item.request.chatID }
        updated.insert(
            TerminalNotification(
                id: UUID(), source: .browseeChat(item.request), title: Self.browseeTitle(item),
                subtitle: Self.browseeSubtitle(item.request.kind), body: "", createdAt: now, isRead: false,
                promptKind: item.request.kind
            ),
            at: 0
        )
        notifications = updated
    }

    func clearBrowseeChat(chatID: UUID) {
        guard notifications.contains(where: { $0.browseeRequest?.chatID == chatID }) else { return }
        notifications.removeAll { $0.browseeRequest?.chatID == chatID }
    }

    func clearBrowseeRequest(_ request: BrowseeChatAttention.Request) {
        guard notifications.contains(where: { $0.browseeRequest == request }) else { return }
        notifications.removeAll { $0.browseeRequest == request }
    }

    private static func browseeTitle(_ item: BrowseeChatAttention.Item) -> String {
        item.title ?? String(localized: "notification.browsee.untitled", defaultValue: "Browsee chat")
    }

    private static func browseeSubtitle(_ kind: ProgramStatusKind) -> String {
        switch kind {
        case .permission:
            String(localized: "notification.browsee.permission", defaultValue: "Browsee · Waiting for approval")
        case .question:
            String(localized: "notification.browsee.question", defaultValue: "Browsee · Waiting for an answer")
        case .auth:
            String(localized: "notification.browsee.auth", defaultValue: "Browsee · Waiting for sign-in")
        }
    }

    func markRead(id: UUID) {
        var updated = notifications
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return }
        guard !updated[index].isRead else { return }
        updated[index].isRead = true
        notifications = updated
        center.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
    }

    /// Marks a single notification unread and bumps it to the top of the list (mirrors the
    /// bump `addNotification` performs on arrival), so a manually-unread notification is easy
    /// to find again instead of staying buried at its original position.
    func markUnread(id: UUID) {
        var updated = notifications
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return }
        guard updated[index].isRead else { return }
        updated[index].isRead = false
        notifications = Self.bumpingChangedToFront(updated, changedIds: [id])
    }

    func markRead(forTabId tabId: UUID) {
        var updated = notifications
        var idsToClear: [String] = []
        for index in updated.indices {
            if updated[index].tabId == tabId && !updated[index].isRead {
                updated[index].isRead = true
                idsToClear.append(updated[index].id.uuidString)
            }
        }
        if !idsToClear.isEmpty {
            notifications = updated
            center.removeDeliveredNotifications(withIdentifiers: idsToClear)
        }
    }

    func markRead(forTabId tabId: UUID, surfaceId: UUID?) {
        var updated = notifications
        var idsToClear: [String] = []
        for index in updated.indices {
            if updated[index].tabId == tabId,
               updated[index].surfaceId == surfaceId,
               !updated[index].isRead {
                updated[index].isRead = true
                idsToClear.append(updated[index].id.uuidString)
            }
        }
        if !idsToClear.isEmpty {
            notifications = updated
            center.removeDeliveredNotifications(withIdentifiers: idsToClear)
            center.removePendingNotificationRequests(withIdentifiers: idsToClear)
        }
    }

    func markUnread(forTabId tabId: UUID) {
        var updated = notifications
        var changedIds: Set<UUID> = []
        for index in updated.indices {
            if updated[index].tabId == tabId, updated[index].isRead {
                updated[index].isRead = false
                changedIds.insert(updated[index].id)
            }
        }
        if !changedIds.isEmpty {
            notifications = Self.bumpingChangedToFront(updated, changedIds: changedIds)
        }
    }

    /// Partitions `notifications` so entries whose id is in `changedIds` move to the front
    /// (preserving their relative order), followed by the rest (also preserving relative
    /// order). Used by both `markUnread(forTabId:)` and `markUnread(id:)` so a
    /// just-marked-unread notification is bumped to the top the same way a freshly arriving
    /// notification is via `addNotification`'s `insert(at: 0)`.
    private static func bumpingChangedToFront(
        _ notifications: [TerminalNotification],
        changedIds: Set<UUID>
    ) -> [TerminalNotification] {
        var bumped: [TerminalNotification] = []
        var rest: [TerminalNotification] = []
        bumped.reserveCapacity(changedIds.count)
        rest.reserveCapacity(notifications.count)
        for notification in notifications {
            if changedIds.contains(notification.id) {
                bumped.append(notification)
            } else {
                rest.append(notification)
            }
        }
        return bumped + rest
    }

    func setFocusedReadIndicator(forTabId tabId: UUID, surfaceId: UUID?) {
        guard let surfaceId else { return }
        guard focusedReadIndicatorByTabId[tabId] != surfaceId else { return }
        focusedReadIndicatorByTabId[tabId] = surfaceId
    }

    func clearFocusedReadIndicator(forTabId tabId: UUID, surfaceId: UUID? = nil) {
        guard let existingSurfaceId = focusedReadIndicatorByTabId[tabId] else { return }
        guard surfaceId == nil || existingSurfaceId == surfaceId else { return }
        focusedReadIndicatorByTabId.removeValue(forKey: tabId)
    }

    func markAllRead() {
        var updated = notifications
        var idsToClear: [String] = []
        for index in updated.indices {
            if !updated[index].isRead {
                updated[index].isRead = true
                idsToClear.append(updated[index].id.uuidString)
            }
        }
        if !idsToClear.isEmpty {
            notifications = updated
            center.removeDeliveredNotifications(withIdentifiers: idsToClear)
            center.removePendingNotificationRequests(withIdentifiers: idsToClear)
        }
    }

    func remove(id: UUID) {
        var updated = notifications
        let removed = updated.first(where: { $0.id == id })
        let originalCount = updated.count
        updated.removeAll { $0.id == id }
        guard updated.count != originalCount else { return }
        notifications = updated
        if let removed, let tabId = removed.tabId {
            clearFocusedReadIndicator(forTabId: tabId, surfaceId: removed.surfaceId)
        }
        center.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
    }

    func clearAll() {
        guard !notifications.isEmpty || !focusedReadIndicatorByTabId.isEmpty else { return }
        let ids = notifications.map { $0.id.uuidString }
        notifications.removeAll()
        focusedReadIndicatorByTabId.removeAll()
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    func clearNotifications(forTabId tabId: UUID, surfaceId: UUID?) {
        var updated: [TerminalNotification] = []
        updated.reserveCapacity(notifications.count)
        var idsToClear: [String] = []
        for notification in notifications {
            if notification.tabId == tabId, notification.surfaceId == surfaceId {
                idsToClear.append(notification.id.uuidString)
            } else {
                updated.append(notification)
            }
        }
        guard !idsToClear.isEmpty else { return }
        notifications = updated
        clearFocusedReadIndicator(forTabId: tabId, surfaceId: surfaceId)
        center.removeDeliveredNotifications(withIdentifiers: idsToClear)
        center.removePendingNotificationRequests(withIdentifiers: idsToClear)
    }

    /// Removes the surface's notifications that ask for an answer, once the agent's prompt is answered anywhere.
    /// A notice that asks nothing, such as a completion, stays.
    func clearPromptNotifications(forTabId tabId: UUID, surfaceId: UUID) {
        let answered = notifications.filter { $0.tabId == tabId && $0.surfaceId == surfaceId && $0.promptKind != nil }
        guard !answered.isEmpty else { return }
        let ids = Set(answered.map(\.id))
        notifications.removeAll { ids.contains($0.id) }
        clearFocusedReadIndicator(forTabId: tabId, surfaceId: surfaceId)
        let idStrings = ids.map(\.uuidString)
        center.removeDeliveredNotifications(withIdentifiers: idStrings)
        center.removePendingNotificationRequests(withIdentifiers: idStrings)
    }

    /// Moves a surface's notifications to another workspace when the surface itself moves there
    /// (drag between workspaces or windows), so its unread badge and history follow it.
    func rekeyNotifications(surfaceId: UUID, fromTabId: UUID, toTabId: UUID) {
        guard fromTabId != toTabId,
              notifications.contains(where: { $0.tabId == fromTabId && $0.surfaceId == surfaceId }) else { return }
        notifications = notifications.map { notification in
            guard notification.tabId == fromTabId, notification.surfaceId == surfaceId else { return notification }
            return TerminalNotification(
                id: notification.id,
                tabId: toTabId,
                surfaceId: notification.surfaceId,
                title: notification.title,
                subtitle: notification.subtitle,
                body: notification.body,
                createdAt: notification.createdAt,
                isRead: notification.isRead,
                promptKind: notification.promptKind,
                request: notification.request
            )
        }
        clearFocusedReadIndicator(forTabId: fromTabId, surfaceId: surfaceId)
    }

    func clearNotifications(forTabId tabId: UUID) {
        var updated: [TerminalNotification] = []
        updated.reserveCapacity(notifications.count)
        var idsToClear: [String] = []
        for notification in notifications {
            if notification.tabId == tabId {
                idsToClear.append(notification.id.uuidString)
            } else {
                updated.append(notification)
            }
        }
        guard !idsToClear.isEmpty else { return }
        notifications = updated
        clearFocusedReadIndicator(forTabId: tabId)
        center.removeDeliveredNotifications(withIdentifiers: idsToClear)
        center.removePendingNotificationRequests(withIdentifiers: idsToClear)
    }

    /// App-level (not tab-scoped) system notification — crash-recovery notice and
    /// similar app-lifecycle events. Uses the same authorization flow as terminal
    /// notifications but carries no tab routing: the response handler's no-tabId
    /// branch activates the app explicitly and never jumps to a tab.
    func postAppNotification(title: String, body: String, userInfo: [String: String] = [:]) {
        ensureAuthorization(origin: .notificationDelivery) { [weak self] authorized in
            guard let self, authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = ApprovalBannerText.display(title)
            content.body = ApprovalBannerText.display(body)
            content.userInfo = userInfo
            content.sound = NotificationSoundSettings.sound()
            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )
            self.center.add(request) { result in
                if case .failure(let failure) = result {
                    NSLog("Failed to schedule app notification: \(failure)")
                }
            }
        }
    }

    private func resolvedNotificationTitle(for notification: TerminalNotification) -> String {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "Programa"
        return notification.title.isEmpty ? appName : notification.title
    }

    private func scheduleUserNotification(_ notification: TerminalNotification) {
        ensureAuthorization(origin: .notificationDelivery) { [weak self] authorized in
            guard let self, authorized else { return }
            // An approval answered while authorization was pending is already cleared; do not show it late.
            if notification.promptKind != nil, !self.notifications.contains(where: { $0.id == notification.id }) { return }
            guard let tabId = notification.tabId else { return }

            let content = UNMutableNotificationContent()
            content.title = notification.bannerText(self.resolvedNotificationTitle(for: notification))
            content.subtitle = notification.bannerSubtitle
            content.body = notification.bannerText(notification.body)
            content.sound = NotificationSoundSettings.sound()
            content.categoryIdentifier = Self.categoryIdentifier
            content.userInfo = [
                "tabId": tabId.uuidString,
                "notificationId": notification.id.uuidString,
            ]
            if let surfaceId = notification.surfaceId {
                content.userInfo["surfaceId"] = surfaceId.uuidString
            }

            let request = UNNotificationRequest(
                identifier: notification.id.uuidString,
                content: content,
                trigger: nil
            )

            self.center.add(request) { result in
                if case .failure(let failure) = result {
                    NSLog("Failed to schedule notification: \(failure)")
                }
            }
        }
    }

    private func playSuppressedNotificationFeedback(for notification: TerminalNotification) {
        NotificationSoundSettings.playSelectedSound()
    }

    private func ensureAuthorization(
        origin: AuthorizationRequestOrigin,
        _ completion: @escaping (Bool) -> Void
    ) {
        logAuthorization("ensure start origin=\(origin.rawValue)")
        center.authorizationStatus { [weak self] result in
            guard let self else {
                completion(false)
                return
            }
            let status: UNAuthorizationStatus
            switch result {
            case .success(let value):
                status = value
            case .failure(let failure):
                // A stalled notification daemon degrades to no notification, never a prompt.
                self.logAuthorization("ensure failed origin=\(origin.rawValue) failure=\(failure)")
                completion(false)
                return
            }

            self.authorizationState = Self.authorizationState(from: status)
            self.logAuthorization(
                "ensure status origin=\(origin.rawValue) status=\(Self.authorizationStatusLabel(status)) mapped=\(self.authorizationState.statusLabel) appActive=\(AppFocusState.isAppActive())"
            )
            switch status {
            case .authorized, .provisional, .ephemeral:
                completion(true)
            case .denied:
                // The settings sheet takes key focus, which swallows typed input in UI
                // regressions and can never be dismissed there.
                if SessionRestorePolicy.isRunningUnderAutomatedTests() {
                    self.logAuthorization("ensure denied origin=\(origin.rawValue) prompt_skipped_automated_tests")
                } else {
                    self.logAuthorization("ensure denied origin=\(origin.rawValue) prompting_settings")
                    self.promptToEnableNotifications()
                }
                completion(false)
            case .notDetermined:
                if Self.shouldDeferAutomaticAuthorizationRequest(
                    origin: origin,
                    status: status,
                    isAppActive: AppFocusState.isAppActive()
                ) {
                    self.logAuthorization("ensure deferred origin=\(origin.rawValue)")
                    self.hasDeferredAuthorizationRequest = true
                    completion(false)
                } else {
                    self.requestAuthorizationIfNeeded(origin: origin, completion)
                }
            @unknown default:
                self.logAuthorization("ensure unknown status origin=\(origin.rawValue)")
                completion(false)
            }
        }
    }

    private func requestAuthorizationIfNeeded(
        origin: AuthorizationRequestOrigin,
        _ completion: @escaping (Bool) -> Void
    ) {
        let isAutomaticRequest = origin == .notificationDelivery
        guard Self.shouldRequestAuthorization(
            isAutomaticRequest: isAutomaticRequest,
            hasRequestedAutomaticAuthorization: hasRequestedAutomaticAuthorization,
            isRunningUnderAutomatedTests: SessionRestorePolicy.isRunningUnderAutomatedTests()
        ) else {
            logAuthorization(
                "request blocked origin=\(origin.rawValue) automatic=\(isAutomaticRequest) hasRequestedAutomatic=\(hasRequestedAutomaticAuthorization)"
            )
            completion(false)
            return
        }
        if isAutomaticRequest {
            hasRequestedAutomaticAuthorization = true
        }
        hasDeferredAuthorizationRequest = false
        logAuthorization(
            "request starting origin=\(origin.rawValue) automatic=\(isAutomaticRequest) hasRequestedAutomatic=\(hasRequestedAutomaticAuthorization)"
        )
        center.requestAuthorization(options: [.alert, .sound]) { result in
            let granted: Bool
            switch result {
            case .success(let value):
                granted = value
            case .failure(let failure):
                granted = false
                self.logAuthorization("request failed origin=\(origin.rawValue) failure=\(failure)")
            }
            if granted {
                self.authorizationState = .authorized
            } else if result == .failure(.timedOut) {
                // The request never got through to the framework, so the user was not
                // asked; leave the once-per-launch attempt available.
                if isAutomaticRequest {
                    self.hasRequestedAutomaticAuthorization = false
                }
            } else {
                self.refreshAuthorizationStatus()
            }
            self.logAuthorization(
                "request callback origin=\(origin.rawValue) granted=\(granted) mapped=\(self.authorizationState.statusLabel)"
            )
            completion(granted)
        }
    }

    private func promptToEnableNotifications() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.hasPromptedForSettings else { return }
            self.logAuthorization("prompt settings shown")
            self.hasPromptedForSettings = true
            self.presentNotificationSettingsPrompt(attempt: 0)
        }
    }

    private func presentNotificationSettingsPrompt(attempt: Int) {
        guard let window = notificationSettingsWindowProvider() else {
            guard attempt < settingsPromptWindowRetryLimit else {
                // If no window is available after retries, allow a future denied callback
                // to prompt again when the app has a key/main window.
                hasPromptedForSettings = false
                return
            }
            notificationSettingsScheduler(settingsPromptWindowRetryDelay) { [weak self] in
                self?.presentNotificationSettingsPrompt(attempt: attempt + 1)
            }
            return
        }

        let alert = notificationSettingsAlertFactory()
        alert.messageText = String(localized: "dialog.enableNotifications.title", defaultValue: "Enable Notifications for Programa")
        alert.informativeText = String(localized: "dialog.enableNotifications.message", defaultValue: "Notifications are disabled for Programa. Enable them in System Settings to see alerts.")
        alert.addButton(withTitle: String(localized: "dialog.enableNotifications.openSettings", defaultValue: "Open Settings"))
        alert.addButton(withTitle: String(localized: "dialog.enableNotifications.notNow", defaultValue: "Not Now"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else {
                return
            }
            self?.openNotificationSettings()
        }
    }

    static func authorizationState(from status: UNAuthorizationStatus) -> NotificationAuthorizationState {
        switch status {
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        case .provisional:
            return .provisional
        case .ephemeral:
            return .ephemeral
        @unknown default:
            return .unknown
        }
    }

    static func shouldDeferAutomaticAuthorizationRequest(
        status: UNAuthorizationStatus,
        isAppActive: Bool
    ) -> Bool {
        status == .notDetermined && !isAppActive
    }

    /// Automatic (delivery-triggered) requests never run under automated tests: the system
    /// permission dialog activates the app, which breaks focus assertions in UI regressions
    /// and can never be answered there. User-initiated requests from Settings are unaffected.
    static func shouldRequestAuthorization(
        isAutomaticRequest: Bool,
        hasRequestedAutomaticAuthorization: Bool,
        isRunningUnderAutomatedTests: Bool = false
    ) -> Bool {
        guard isAutomaticRequest else { return true }
        if isRunningUnderAutomatedTests { return false }
        return !hasRequestedAutomaticAuthorization
    }

    private static func shouldDeferAutomaticAuthorizationRequest(
        origin: AuthorizationRequestOrigin,
        status: UNAuthorizationStatus,
        isAppActive: Bool
    ) -> Bool {
        guard origin == .notificationDelivery else { return false }
        return shouldDeferAutomaticAuthorizationRequest(status: status, isAppActive: isAppActive)
    }

    private static func buildIndexes(for notifications: [TerminalNotification]) -> NotificationIndexes {
        var indexes = NotificationIndexes()
        for notification in notifications {
            if !notification.isRead { indexes.unreadCount += 1 }
            guard let tabId = notification.tabId else { continue }
            if indexes.latestByTabId[tabId] == nil {
                indexes.latestByTabId[tabId] = notification
            }
            guard !notification.isRead else { continue }
            indexes.unreadCountByTabId[tabId, default: 0] += 1
            indexes.unreadByTabSurface.insert(TabSurfaceKey(tabId: tabId, surfaceId: notification.surfaceId))
            if indexes.latestUnreadByTabId[tabId] == nil {
                indexes.latestUnreadByTabId[tabId] = notification
            }
        }
        return indexes
    }

#if DEBUG
    /// Notifications handed to `notificationDeliveryHandler`, counted before authorization so a
    /// test runner without notification permission still sees them (`debug.notification.banner_count`).
    var bannerHandoffCountForTesting = 0

    func configureNotificationSettingsPromptHooksForTesting(
        windowProvider: @escaping () -> NSWindow?,
        alertFactory: @escaping () -> NSAlert,
        scheduler: @escaping (_ delay: TimeInterval, _ block: @escaping () -> Void) -> Void,
        urlOpener: @escaping (URL) -> Void
    ) {
        notificationSettingsWindowProvider = windowProvider
        notificationSettingsAlertFactory = alertFactory
        notificationSettingsScheduler = scheduler
        notificationSettingsURLOpener = urlOpener
        hasPromptedForSettings = false
    }

    func resetNotificationSettingsPromptHooksForTesting() {
        notificationSettingsWindowProvider = { NSApp.keyWindow ?? NSApp.mainWindow }
        notificationSettingsAlertFactory = { NSAlert() }
        notificationSettingsScheduler = { delay, block in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                block()
            }
        }
        notificationSettingsURLOpener = { url in
            NSWorkspace.shared.open(url)
        }
        hasPromptedForSettings = false
    }

    func configureNotificationDeliveryHandlerForTesting(
        _ handler: @escaping (TerminalNotificationStore, TerminalNotification) -> Void
    ) {
        notificationDeliveryHandler = handler
    }

    func resetNotificationDeliveryHandlerForTesting() {
        notificationDeliveryHandler = { store, notification in
            store.scheduleUserNotification(notification)
        }
    }

    func configureSuppressedNotificationFeedbackHandlerForTesting(
        _ handler: @escaping (TerminalNotificationStore, TerminalNotification) -> Void
    ) {
        suppressedNotificationFeedbackHandler = handler
    }

    func resetSuppressedNotificationFeedbackHandlerForTesting() {
        suppressedNotificationFeedbackHandler = { store, notification in
            store.playSuppressedNotificationFeedback(for: notification)
        }
    }

    func promptToEnableNotificationsForTesting() {
        promptToEnableNotifications()
    }

    func replaceNotificationsForTesting(_ notifications: [TerminalNotification]) {
        self.notifications = notifications
        focusedReadIndicatorByTabId.removeAll()
    }
#endif

    private func refreshDockBadge() {
        let label = Self.dockBadgeLabel(
            unreadCount: unreadCount,
            isEnabled: true,
            runTag: TaggedRunBadgeSettings.normalizedTag()
        )
        NSApp?.dockTile.badgeLabel = label
    }
}
