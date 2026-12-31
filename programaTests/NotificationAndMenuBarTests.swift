import XCTest
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import ObjectiveC.runtime
import Bonsplit
import UserNotifications

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class NotificationPageSelectionTests: XCTestCase {
    func testArrivalPreservesExistingSelection() {
        let selected = UUID()
        XCTAssertEqual(NotificationPageSelection.reconcile(selected, visibleIds: [UUID(), selected]), selected)
    }

    func testRemovalOrUnreadFilterChoosesRemainingItemAndEmptyListClearsSelection() {
        let remaining = UUID()
        XCTAssertEqual(NotificationPageSelection.reconcile(UUID(), visibleIds: [remaining]), remaining)
        XCTAssertNil(NotificationPageSelection.reconcile(remaining, visibleIds: []))
        XCTAssertEqual(NotificationPageSelection.reconcile(nil, visibleIds: [remaining]), remaining)
    }
}

/// The banner of an approval can be read on the lock screen, so it names no path; the in-app text keeps it.
final class ApprovalBannerTextTests: XCTestCase {
    private func banner(_ body: String, kind: ProgramStatusKind? = .permission) -> String {
        TerminalNotification(
            id: UUID(), tabId: UUID(), surfaceId: UUID(), title: "Claude Code", subtitle: "Permission", body: body,
            createdAt: Date(), isRead: false, promptKind: kind
        ).bannerText(body)
    }

    func testAnApprovalBannerNamesNoPath() {
        let cases = [
            "cat Sources/App.swift": "cat <path>",
            "./scripts/build.sh": "<path>",
            "git diff origin/main": "git diff <path>",
            "curl https://example.com": "curl <path>",
            "cat ~/Developer/app/README.md > ~": "cat <path> > <path>",
            "FOO=/etc/hosts make": "<path> make",
            "open \"/Users/me/My Files/plan.pdf\" -g": "open <path> -g",
            "open '/Users/me/My Files/plan.pdf' -g": "open <path> -g",
            #"open /Users/me/My\ Files/plan.pdf -g"#: "open <path> -g",
            "git show HEAD~1": "git show HEAD~1",
            "swift build": "swift build",
        ]
        for (command, shown) in cases {
            XCTAssertEqual(banner("Permission to run: \(command)"), "Permission to run: \(shown)")
        }
    }

    func testAHelpersNameAndAFileApprovalNameNoPath() {
        XCTAssertEqual(
            banner("Review Bob's Sources/App.swift: Permission to run: cat a/b"),
            "Review Bob's <path> Permission to run: cat <path>"
        )
        XCTAssertEqual(banner("Permission to use Edit on App.swift"), "Permission to use Edit on <path>")
        XCTAssertEqual(banner("Permission to use Edit on Makefile"), "Permission to use Edit on <path>")
        XCTAssertEqual(banner("Permission to use Edit on Sources/App.swift"), "Permission to use Edit on <path>")
        XCTAssertEqual(
            banner("Permission to use Edit on Sources/Confidential Acquisition.pdf"), "Permission to use Edit on <path>"
        )
    }

    func testQuestionsAndCompletionsHideFilesAndPaths() {
        XCTAssertEqual(banner("Which file, a/b or c/d?", kind: .question), "Which file, <path> or <path>")
        XCTAssertEqual(banner("Built build/app", kind: nil), "Built <path>")
        XCTAssertEqual(banner("Open \"Payroll July.pdf\" or .env?", kind: .question), "Open <path> or <path>")
        XCTAssertEqual(banner(#"Saved "C:\Private Docs\Payroll.pdf" today"#, kind: nil), "Saved <path> today")
        XCTAssertEqual(banner("It's ready. Version 3.2", kind: nil), "It's ready. Version 3.2")
    }

    func testAnIncompletePreviewCannotExposeTheStartOfAPipeline() {
        let cut = "Permission to run: open \"/Users/me/My Files/cut…"
        XCTAssertEqual(ApprovalBannerText.hidingPaths(cut), "Permission to run: open <path>")
        XCTAssertEqual(banner(cut), "…")
        XCTAssertEqual(banner("echo hunter2 | … (Yes, No)", kind: .question), "…")
    }

    func testSuccessiveBannersKeepRuleOrderAndUnicodeBoundaries() {
        let cases = [
            ("🔑 cafe\u{301} TOKEN=abc", "🔑 cafe\u{301} TOKEN=<token>"),
            ("🔔 a@b.test and d@e.test", "🔔 <email> and <email>"),
            ("a@b.test-suffix", "<email>"),
            ("token='unfinished", "token=<token>"),
            ("echo 'probe' | sudo -p 'a b' -S cat", "<token>"),
            ("echo \u{202e} --with-token", "<token>"),
            ("📂 .env 3.14 a.表 file.7z", "📂 <path> 3.14 <path> <path>"),
            ("open \"秘密 Docs.pdf", "open <path>"),
            ("echo normal", "echo normal"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(Array(banner(input).utf8), Array(expected.utf8), input)
        }
    }

    func testTerminalOutputKeepsAttributionAndInAppContext() {
        let notification = TerminalNotification(
            id: UUID(), tabId: UUID(), surfaceId: UUID(), title: "Payroll.pdf",
            subtitle: TerminalNotificationStore.terminalOutputSubtitle(tabTitle: "team/private"),
            body: "Built src/app with TOKEN=hunter2", createdAt: Date(), isRead: false, promptKind: nil
        )
        XCTAssertEqual(notification.bannerText(notification.title), "<path>")
        XCTAssertEqual(notification.bannerSubtitle,
                       TerminalNotificationStore.terminalOutputSubtitle(tabTitle: "<path>"))
        XCTAssertEqual(notification.bannerText(notification.body), "Built <path> with TOKEN=<token>")
        XCTAssertEqual(notification.title, "Payroll.pdf")
        XCTAssertEqual(notification.body, "Built src/app with TOKEN=hunter2")
        let title = "echo hunter2 | gh auth login --with-token"
        let output = TerminalNotification(
            id: UUID(), tabId: UUID(), surfaceId: nil, title: "Build",
            subtitle: TerminalNotificationStore.terminalOutputSubtitle(tabTitle: title),
            body: "Finished", createdAt: Date(), isRead: false
        )
        XCTAssertEqual(output.bannerSubtitle, TerminalNotificationStore.terminalOutputSubtitle(tabTitle: "<token>"))
        XCTAssertEqual(output.subtitle, TerminalNotificationStore.terminalOutputSubtitle(tabTitle: title))
    }
}

@MainActor
final class NotificationDockBadgeTests: XCTestCase {
    private final class NotificationSettingsAlertSpy: NSAlert {
        private(set) var beginSheetModalCallCount = 0
        private(set) var runModalCallCount = 0
        var nextResponse: NSApplication.ModalResponse = .alertFirstButtonReturn

        override func beginSheetModal(
            for sheetWindow: NSWindow,
            completionHandler handler: ((NSApplication.ModalResponse) -> Void)?
        ) {
            beginSheetModalCallCount += 1
            handler?(nextResponse)
        }

        override func runModal() -> NSApplication.ModalResponse {
            runModalCallCount += 1
            return nextResponse
        }
    }

    override func tearDown() {
        TerminalNotificationStore.shared.resetNotificationSettingsPromptHooksForTesting()
        TerminalNotificationStore.shared.replaceNotificationsForTesting([])
        TerminalNotificationStore.shared.resetNotificationDeliveryHandlerForTesting()
        TerminalNotificationStore.shared.resetSuppressedNotificationFeedbackHandlerForTesting()
        super.tearDown()
    }

    func testDockBadgeLabelEnabledAndCounted() {
        XCTAssertEqual(TerminalNotificationStore.dockBadgeLabel(unreadCount: 1, isEnabled: true), "1")
        XCTAssertEqual(TerminalNotificationStore.dockBadgeLabel(unreadCount: 42, isEnabled: true), "42")
        XCTAssertEqual(TerminalNotificationStore.dockBadgeLabel(unreadCount: 100, isEnabled: true), "99+")
    }

    func testDockBadgeLabelHiddenWhenDisabledOrZero() {
        XCTAssertNil(TerminalNotificationStore.dockBadgeLabel(unreadCount: 0, isEnabled: true))
        XCTAssertNil(TerminalNotificationStore.dockBadgeLabel(unreadCount: 5, isEnabled: false))
    }

    func testDockBadgeLabelShowsRunTagEvenWithoutUnread() {
        XCTAssertEqual(
            TerminalNotificationStore.dockBadgeLabel(unreadCount: 0, isEnabled: true, runTag: "verify-tag"),
            "verify-tag"
        )
    }

    func testDockBadgeLabelCombinesRunTagAndUnreadCount() {
        XCTAssertEqual(
            TerminalNotificationStore.dockBadgeLabel(unreadCount: 7, isEnabled: true, runTag: "verify"),
            "verify:7"
        )
        XCTAssertEqual(
            TerminalNotificationStore.dockBadgeLabel(unreadCount: 120, isEnabled: true, runTag: "verify"),
            "verify:99+"
        )
    }

    /// The menu bar extra is opt-in: absent an explicit preference it stays hidden,
    /// and an existing choice in either direction is honored rather than overridden.
    func testMenuBarExtraPreferenceDefaultsToHiddenAndHonorsExplicitChoice() {
        let suiteName = "MenuBarExtraVisibilityTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        XCTAssertFalse(MenuBarExtraSettings.showsMenuBarExtra(defaults: defaults))

        defaults.set(true, forKey: MenuBarExtraSettings.showInMenuBarKey)
        XCTAssertTrue(MenuBarExtraSettings.showsMenuBarExtra(defaults: defaults))

        defaults.set(false, forKey: MenuBarExtraSettings.showInMenuBarKey)
        XCTAssertFalse(MenuBarExtraSettings.showsMenuBarExtra(defaults: defaults))
    }

    func testNotificationSoundUsesSystemSoundForDefaultAndNamedSounds() {
        let suiteName = "NotificationDockBadgeTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        XCTAssertTrue(NotificationSoundSettings.usesSystemSound(defaults: defaults))

        defaults.set("Ping", forKey: NotificationSoundSettings.key)
        XCTAssertTrue(NotificationSoundSettings.usesSystemSound(defaults: defaults))
        XCTAssertNotNil(NotificationSoundSettings.sound(defaults: defaults))
    }

    func testNotificationSoundDisablesSystemSoundForNone() {
        let suiteName = "NotificationDockBadgeTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        defaults.set("none", forKey: NotificationSoundSettings.key)
        XCTAssertFalse(NotificationSoundSettings.usesSystemSound(defaults: defaults))
        XCTAssertNil(NotificationSoundSettings.sound(defaults: defaults))
    }

    func testFocusedTerminalNotificationStillRunsLocalSoundFeedbackWhenExternalDeliveryIsSuppressed() throws {
        guard let originalShared = AppDelegate.shared else {
            XCTFail("AppDelegate.shared must be set for this test")
            return
        }
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = originalShared }
        let manager = TabManager()
        let owningWindow = registerFocusedNotificationWindow(appDelegate: appDelegate, manager: manager)
        defer { withExtendedLifetime(owningWindow) {} }
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        let originalAppFocusOverride = AppFocusState.overrideIsFocused

        var deliveredNotificationIDs: [UUID] = []
        var localFeedbackNotificationIDs: [UUID] = []

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, notification in
            deliveredNotificationIDs.append(notification.id)
        }
        store.configureSuppressedNotificationFeedbackHandlerForTesting { _, notification in
            localFeedbackNotificationIDs.append(notification.id)
        }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        AppFocusState.overrideIsFocused = true

        defer {
            store.replaceNotificationsForTesting([])
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
            AppFocusState.overrideIsFocused = originalAppFocusOverride
        }

        guard let workspace = manager.selectedWorkspace,
              let terminalPanel = workspace.focusedTerminalPanel else {
            XCTFail("Expected selected workspace with a focused terminal panel")
            return
        }

        store.addNotification(
            tabId: workspace.id,
            surfaceId: terminalPanel.id,
            title: "Unread",
            subtitle: "",
            body: ""
        )

        let createdNotificationID = try XCTUnwrap(store.notifications.first?.id)
        XCTAssertTrue(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: terminalPanel.id))
        XCTAssertTrue(deliveredNotificationIDs.isEmpty)
        XCTAssertEqual(localFeedbackNotificationIDs.count, 1)
        XCTAssertEqual(localFeedbackNotificationIDs, [createdNotificationID])
    }

    func testNotificationAuthorizationStateMappingCoversKnownUNAuthorizationStatuses() {
        XCTAssertEqual(TerminalNotificationStore.authorizationState(from: .notDetermined), .notDetermined)
        XCTAssertEqual(TerminalNotificationStore.authorizationState(from: .denied), .denied)
        XCTAssertEqual(TerminalNotificationStore.authorizationState(from: .authorized), .authorized)
        XCTAssertEqual(TerminalNotificationStore.authorizationState(from: .provisional), .provisional)
    }

    func testNotificationAuthorizationStateDeliveryCapability() {
        XCTAssertFalse(NotificationAuthorizationState.unknown.allowsDelivery)
        XCTAssertFalse(NotificationAuthorizationState.notDetermined.allowsDelivery)
        XCTAssertFalse(NotificationAuthorizationState.denied.allowsDelivery)
        XCTAssertTrue(NotificationAuthorizationState.authorized.allowsDelivery)
        XCTAssertTrue(NotificationAuthorizationState.provisional.allowsDelivery)
        XCTAssertTrue(NotificationAuthorizationState.ephemeral.allowsDelivery)
    }

    func testNotificationAuthorizationDefersFirstPromptWhileAppIsInactive() {
        XCTAssertTrue(
            TerminalNotificationStore.shouldDeferAutomaticAuthorizationRequest(
                status: .notDetermined,
                isAppActive: false
            )
        )
        XCTAssertFalse(
            TerminalNotificationStore.shouldDeferAutomaticAuthorizationRequest(
                status: .notDetermined,
                isAppActive: true
            )
        )
        XCTAssertFalse(
            TerminalNotificationStore.shouldDeferAutomaticAuthorizationRequest(
                status: .authorized,
                isAppActive: false
            )
        )
    }

    func testNotificationAuthorizationRequestGatingAllowsSettingsRetry() {
        XCTAssertTrue(
            TerminalNotificationStore.shouldRequestAuthorization(
                isAutomaticRequest: false,
                hasRequestedAutomaticAuthorization: true
            )
        )
        XCTAssertTrue(
            TerminalNotificationStore.shouldRequestAuthorization(
                isAutomaticRequest: true,
                hasRequestedAutomaticAuthorization: false
            )
        )
        XCTAssertFalse(
            TerminalNotificationStore.shouldRequestAuthorization(
                isAutomaticRequest: true,
                hasRequestedAutomaticAuthorization: true
            )
        )
    }

    func testAutomaticAuthorizationRequestsAreSuppressedUnderAutomatedTests() {
        // The system permission dialog activates the app, which would foreground it in the
        // middle of focus regressions; only delivery-triggered requests are affected.
        XCTAssertFalse(
            TerminalNotificationStore.shouldRequestAuthorization(
                isAutomaticRequest: true,
                hasRequestedAutomaticAuthorization: false,
                isRunningUnderAutomatedTests: true
            )
        )
        XCTAssertTrue(
            TerminalNotificationStore.shouldRequestAuthorization(
                isAutomaticRequest: false,
                hasRequestedAutomaticAuthorization: false,
                isRunningUnderAutomatedTests: true
            )
        )
    }

    func testNotificationSettingsPromptUsesSheetAndNeverRunsModal() {
        let store = TerminalNotificationStore.shared
        let alertSpy = NotificationSettingsAlertSpy()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        var openedURL: URL?
        store.configureNotificationSettingsPromptHooksForTesting(
            windowProvider: { window },
            alertFactory: { alertSpy },
            scheduler: { _, block in block() },
            urlOpener: { openedURL = $0 }
        )

        store.promptToEnableNotificationsForTesting()
        // See the identical comment on this pattern in
        // testNotificationSettingsPromptRetriesUntilWindowExists below: under a full
        // serial suite run the main queue can carry a real backlog from other tests'
        // pending async work, so give this more than the bare minimum headroom.
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5.0)

        XCTAssertEqual(alertSpy.beginSheetModalCallCount, 1)
        XCTAssertEqual(alertSpy.runModalCallCount, 0)
        XCTAssertEqual(
            openedURL?.absoluteString,
            "x-apple.systempreferences:com.apple.preference.notifications"
        )
    }

    func testNotificationSettingsPromptRetriesUntilWindowExists() {
        let store = TerminalNotificationStore.shared
        let alertSpy = NotificationSettingsAlertSpy()
        alertSpy.nextResponse = .alertSecondButtonReturn

        var queuedRetryBlocks: [() -> Void] = []
        var promptWindow: NSWindow?
        store.configureNotificationSettingsPromptHooksForTesting(
            windowProvider: { promptWindow },
            alertFactory: { alertSpy },
            scheduler: { _, block in queuedRetryBlocks.append(block) },
            urlOpener: { _ in XCTFail("Should not open settings for Not Now response") }
        )

        store.promptToEnableNotificationsForTesting()
        // promptToEnableNotifications() hops through its own DispatchQueue.main.async
        // before reaching the scheduler call this test observes. That hop is queued
        // ahead of `drained`'s, so FIFO ordering guarantees it always runs first — but
        // under a full serial suite run, the main queue can carry a real backlog from
        // other tests' pending async work, so give this more than the bare minimum
        // headroom rather than treating an occasional miss as a hard failure.
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5.0)

        XCTAssertEqual(alertSpy.beginSheetModalCallCount, 0)
        XCTAssertEqual(alertSpy.runModalCallCount, 0)
        XCTAssertEqual(queuedRetryBlocks.count, 1)
        // Guard against a crash (rather than a clean test failure) corrupting the rest
        // of the suite run if the assertion above ever does fail.
        guard !queuedRetryBlocks.isEmpty else { return }

        promptWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        queuedRetryBlocks.removeFirst()()

        XCTAssertEqual(alertSpy.beginSheetModalCallCount, 1)
        XCTAssertEqual(alertSpy.runModalCallCount, 0)
    }

    func testNotificationIndexesTrackUnreadCountsByTabAndSurface() {
        let tabA = UUID()
        let tabB = UUID()
        let surfaceA = UUID()
        let surfaceB = UUID()
        let notificationAUnread = TerminalNotification(
            id: UUID(),
            tabId: tabA,
            surfaceId: surfaceA,
            title: "A unread",
            subtitle: "",
            body: "",
            createdAt: Date(),
            isRead: false
        )
        let notificationARead = TerminalNotification(
            id: UUID(),
            tabId: tabA,
            surfaceId: surfaceB,
            title: "A read",
            subtitle: "",
            body: "",
            createdAt: Date(),
            isRead: true
        )
        let notificationBUnread = TerminalNotification(
            id: UUID(),
            tabId: tabB,
            surfaceId: nil,
            title: "B unread",
            subtitle: "",
            body: "",
            createdAt: Date(),
            isRead: false
        )

        let store = TerminalNotificationStore.shared
        store.replaceNotificationsForTesting([
            notificationAUnread,
            notificationARead,
            notificationBUnread
        ])

        XCTAssertEqual(store.unreadCount, 2)
        XCTAssertEqual(store.unreadCount(forTabId: tabA), 1)
        XCTAssertEqual(store.unreadCount(forTabId: tabB), 1)
        XCTAssertTrue(store.hasUnreadNotification(forTabId: tabA, surfaceId: surfaceA))
        XCTAssertFalse(store.hasUnreadNotification(forTabId: tabA, surfaceId: surfaceB))
        XCTAssertTrue(store.hasUnreadNotification(forTabId: tabB, surfaceId: nil))
        XCTAssertEqual(store.latestNotification(forTabId: tabA)?.id, notificationAUnread.id)
        XCTAssertEqual(store.latestNotification(forTabId: tabB)?.id, notificationBUnread.id)
    }

    func testNotificationIndexesUpdateAfterReadAndClearMutations() {
        let tab = UUID()
        let surfaceUnread = UUID()
        let surfaceRead = UUID()
        let unreadNotification = TerminalNotification(
            id: UUID(),
            tabId: tab,
            surfaceId: surfaceUnread,
            title: "Unread",
            subtitle: "",
            body: "",
            createdAt: Date(),
            isRead: false
        )
        let readNotification = TerminalNotification(
            id: UUID(),
            tabId: tab,
            surfaceId: surfaceRead,
            title: "Read",
            subtitle: "",
            body: "",
            createdAt: Date(),
            isRead: true
        )

        let store = TerminalNotificationStore.shared
        store.replaceNotificationsForTesting([unreadNotification, readNotification])
        XCTAssertEqual(store.unreadCount(forTabId: tab), 1)
        XCTAssertTrue(store.hasUnreadNotification(forTabId: tab, surfaceId: surfaceUnread))

        store.markRead(forTabId: tab, surfaceId: surfaceUnread)
        XCTAssertEqual(store.unreadCount(forTabId: tab), 0)
        XCTAssertFalse(store.hasUnreadNotification(forTabId: tab, surfaceId: surfaceUnread))
        XCTAssertEqual(store.latestNotification(forTabId: tab)?.id, unreadNotification.id)

        store.clearNotifications(forTabId: tab)
        XCTAssertEqual(store.unreadCount(forTabId: tab), 0)
        XCTAssertNil(store.latestNotification(forTabId: tab))
    }

    func testClearLatestNotificationRemovesOnlyCurrentSidebarPreviewSource() {
        let tab = UUID()
        let latestSurface = UUID()
        let previousSurface = UUID()
        let latestNotification = TerminalNotification(
            id: UUID(),
            tabId: tab,
            surfaceId: latestSurface,
            title: "Latest",
            subtitle: "",
            body: "",
            createdAt: Date(),
            isRead: true
        )
        let previousNotification = TerminalNotification(
            id: UUID(),
            tabId: tab,
            surfaceId: previousSurface,
            title: "Previous",
            subtitle: "",
            body: "",
            createdAt: Date().addingTimeInterval(-1),
            isRead: true
        )

        let store = TerminalNotificationStore.shared
        store.replaceNotificationsForTesting([latestNotification, previousNotification])
        XCTAssertEqual(store.latestNotification(forTabId: tab)?.id, latestNotification.id)

        store.clearLatestNotification(forTabId: tab)
        XCTAssertEqual(store.latestNotification(forTabId: tab)?.id, previousNotification.id)
    }

    func testMarkUnreadForTabBumpsThatTabsNotificationsToTop() {
        let tabA = UUID()
        let tabB = UUID()
        let tabC = UUID()
        let first = TerminalNotification(
            id: UUID(), tabId: tabA, surfaceId: nil, title: "First", subtitle: "", body: "",
            createdAt: Date(), isRead: true
        )
        let second = TerminalNotification(
            id: UUID(), tabId: tabB, surfaceId: nil, title: "Second", subtitle: "", body: "",
            createdAt: Date(), isRead: true
        )
        let third = TerminalNotification(
            id: UUID(), tabId: tabC, surfaceId: nil, title: "Third", subtitle: "", body: "",
            createdAt: Date(), isRead: true
        )

        let store = TerminalNotificationStore.shared
        store.replaceNotificationsForTesting([first, second, third])

        // tabB's notification is not first in the list; marking it unread should bump it to
        // the top of the list while preserving the relative order of the rest.
        store.markUnread(forTabId: tabB)

        XCTAssertEqual(store.notifications.map(\.id), [second.id, first.id, third.id])
        XCTAssertFalse(store.notifications.first { $0.id == second.id }?.isRead ?? true)
    }

    func testMarkUnreadByIdBumpsSingleNotificationToTop() {
        let tab = UUID()
        let first = TerminalNotification(
            id: UUID(), tabId: tab, surfaceId: nil, title: "First", subtitle: "", body: "",
            createdAt: Date(), isRead: true
        )
        let second = TerminalNotification(
            id: UUID(), tabId: tab, surfaceId: nil, title: "Second", subtitle: "", body: "",
            createdAt: Date(), isRead: true
        )
        let third = TerminalNotification(
            id: UUID(), tabId: tab, surfaceId: nil, title: "Third", subtitle: "", body: "",
            createdAt: Date(), isRead: true
        )

        let store = TerminalNotificationStore.shared
        store.replaceNotificationsForTesting([first, second, third])

        store.markUnread(id: third.id)

        XCTAssertEqual(store.notifications.map(\.id), [third.id, first.id, second.id])
        XCTAssertFalse(store.notifications.first?.isRead ?? true)
    }
}

final class MenuBarBadgeLabelFormatterTests: XCTestCase {
    func testBadgeLabelFormatting() {
        XCTAssertNil(MenuBarBadgeLabelFormatter.badgeText(for: 0))
        XCTAssertEqual(MenuBarBadgeLabelFormatter.badgeText(for: 1), "1")
        XCTAssertEqual(MenuBarBadgeLabelFormatter.badgeText(for: 9), "9")
        XCTAssertEqual(MenuBarBadgeLabelFormatter.badgeText(for: 10), "9+")
        XCTAssertEqual(MenuBarBadgeLabelFormatter.badgeText(for: 47), "9+")
    }
}

@MainActor
final class FocusedNotificationIndicatorTests: XCTestCase {
    func testFocusedNotificationIndicatorRemainsVisibleAfterFocusedNotificationIsRead() {
        let originalShared = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = originalShared }
        let manager = TabManager()
        let owningWindow = registerFocusedNotificationWindow(appDelegate: appDelegate, manager: manager)
        defer { withExtendedLifetime(owningWindow) {} }
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        let originalAppFocusOverride = AppFocusState.overrideIsFocused

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        AppFocusState.overrideIsFocused = true

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
            AppFocusState.overrideIsFocused = originalAppFocusOverride
        }

        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        store.addNotification(
            tabId: workspace.id,
            surfaceId: panelId,
            title: "Focused",
            subtitle: "",
            body: ""
        )

        XCTAssertTrue(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: panelId))
        XCTAssertTrue(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: panelId))

        store.markRead(forTabId: workspace.id, surfaceId: panelId)

        XCTAssertFalse(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: panelId))
        XCTAssertTrue(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: panelId))

        store.clearFocusedReadIndicator(forTabId: workspace.id, surfaceId: panelId)

        XCTAssertFalse(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: panelId))
    }

    func testNotificationDoesNotReorderWorkspaces() {
        let originalShared = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = originalShared }
        let manager = TabManager()
        let owningWindow = registerFocusedNotificationWindow(appDelegate: appDelegate, manager: manager)
        defer { withExtendedLifetime(owningWindow) {} }
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        let originalAppFocusOverride = AppFocusState.overrideIsFocused

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        AppFocusState.overrideIsFocused = true

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
            AppFocusState.overrideIsFocused = originalAppFocusOverride
        }

        let first = manager.tabs[0]
        let second = manager.addWorkspace(select: false)
        let third = manager.addWorkspace(select: false)
        manager.tabs = [first, second, third]
        manager.selectWorkspace(first)
        let orderBefore = manager.tabs.map(\.id)

        store.addNotification(
            tabId: third.id,
            surfaceId: nil,
            title: "Background",
            subtitle: "",
            body: ""
        )

        XCTAssertEqual(manager.tabs.map(\.id), orderBefore, "A notification must not move its workspace")
        XCTAssertTrue(store.hasUnreadNotification(forTabId: third.id, surfaceId: nil))
    }

    func testNewNotificationOnDifferentSurfaceClearsPreviousFocusedReadIndicator() {
        let appDelegate = AppDelegate.shared ?? AppDelegate()
        let manager = TabManager()
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        let originalAppFocusOverride = AppFocusState.overrideIsFocused

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        AppFocusState.overrideIsFocused = true

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
            AppFocusState.overrideIsFocused = originalAppFocusOverride
        }

        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              let rightPanel = workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal) else {
            XCTFail("Expected split workspace setup")
            return
        }

        workspace.focusPanel(rightPanel.id)

        store.setFocusedReadIndicator(forTabId: workspace.id, surfaceId: rightPanel.id)
        XCTAssertTrue(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: rightPanel.id))

        store.addNotification(
            tabId: workspace.id,
            surfaceId: leftPanelId,
            title: "Left",
            subtitle: "",
            body: ""
        )

        XCTAssertFalse(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: rightPanel.id))
    }
}

final class NotificationMenuSnapshotBuilderTests: XCTestCase {
    func testSnapshotCountsUnreadAndLimitsRecentItems() {
        let notifications = (0..<8).map { index in
            TerminalNotification(
                id: UUID(),
                tabId: UUID(),
                surfaceId: nil,
                title: "N\(index)",
                subtitle: "",
                body: "",
                createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
                isRead: index.isMultiple(of: 2)
            )
        }

        let snapshot = NotificationMenuSnapshotBuilder.make(
            notifications: notifications,
            maxInlineNotificationItems: 3
        )

        XCTAssertEqual(snapshot.unreadCount, 4)
        XCTAssertTrue(snapshot.hasNotifications)
        XCTAssertTrue(snapshot.hasUnreadNotifications)
        XCTAssertEqual(snapshot.recentNotifications.count, 3)
        XCTAssertEqual(snapshot.recentNotifications.map(\.id), Array(notifications.prefix(3)).map(\.id))
    }

    func testStateHintTitleHandlesSingularPluralAndZero() {
        XCTAssertEqual(NotificationMenuSnapshotBuilder.stateHintTitle(unreadCount: 0), "No unread notifications")
        XCTAssertEqual(NotificationMenuSnapshotBuilder.stateHintTitle(unreadCount: 1), "1 unread notification")
        XCTAssertEqual(NotificationMenuSnapshotBuilder.stateHintTitle(unreadCount: 2), "2 unread notifications")
    }
}

final class MenuBarBuildHintFormatterTests: XCTestCase {
    func testReleaseBuildShowsNoHint() {
        XCTAssertNil(MenuBarBuildHintFormatter.menuTitle(appName: "Programa DEV menubar-extra", isDebugBuild: false))
    }

    func testDebugBuildWithTagShowsTag() {
        XCTAssertEqual(
            MenuBarBuildHintFormatter.menuTitle(appName: "Programa DEV menubar-extra", isDebugBuild: true),
            "Build Tag: menubar-extra"
        )
    }

    func testDebugBuildWithoutTagShowsUntagged() {
        XCTAssertEqual(
            MenuBarBuildHintFormatter.menuTitle(appName: "Programa DEV", isDebugBuild: true),
            "Build: DEV (untagged)"
        )
    }
}

final class MenuBarNotificationLineFormatterTests: XCTestCase {
    func testPlainTitleContainsUnreadDotBodyAndTab() {
        let notification = TerminalNotification(
            id: UUID(),
            tabId: UUID(),
            surfaceId: nil,
            title: "Build finished",
            subtitle: "",
            body: "All checks passed",
            createdAt: Date(timeIntervalSince1970: 0),
            isRead: false
        )

        let line = MenuBarNotificationLineFormatter.plainTitle(notification: notification, tabTitle: "workspace-1")
        XCTAssertTrue(line.hasPrefix("● Build finished"))
        XCTAssertTrue(line.contains("All checks passed"))
        XCTAssertTrue(line.contains("workspace-1"))
    }

    func testPlainTitleFallsBackToSubtitleWhenBodyEmpty() {
        let notification = TerminalNotification(
            id: UUID(),
            tabId: UUID(),
            surfaceId: nil,
            title: "Deploy",
            subtitle: "staging",
            body: "",
            createdAt: Date(timeIntervalSince1970: 0),
            isRead: true
        )

        let line = MenuBarNotificationLineFormatter.plainTitle(notification: notification, tabTitle: nil)
        XCTAssertTrue(line.hasPrefix("  Deploy"))
        XCTAssertTrue(line.contains("staging"))
    }

    func testMenuTitleWrapsAndTruncatesToThreeLines() {
        let notification = TerminalNotification(
            id: UUID(),
            tabId: UUID(),
            surfaceId: nil,
            title: "Extremely long notification title for wrapping behavior validation",
            subtitle: "",
            body: Array(repeating: "this body should wrap and eventually truncate", count: 8).joined(separator: " "),
            createdAt: Date(timeIntervalSince1970: 0),
            isRead: false
        )

        let title = MenuBarNotificationLineFormatter.menuTitle(
            notification: notification,
            tabTitle: "workspace-with-a-very-long-name",
            maxWidth: 120,
            maxLines: 3
        )

        XCTAssertLessThanOrEqual(title.components(separatedBy: "\n").count, 3)
        XCTAssertTrue(title.hasSuffix("…"))
    }

    func testMenuTitlePreservesShortTextWithoutEllipsis() {
        let notification = TerminalNotification(
            id: UUID(),
            tabId: UUID(),
            surfaceId: nil,
            title: "Done",
            subtitle: "",
            body: "All checks passed",
            createdAt: Date(timeIntervalSince1970: 0),
            isRead: false
        )

        let title = MenuBarNotificationLineFormatter.menuTitle(
            notification: notification,
            tabTitle: "w1",
            maxWidth: 320,
            maxLines: 3
        )

        XCTAssertFalse(title.hasSuffix("…"))
    }
}

final class MenuBarIconDebugSettingsTests: XCTestCase {
    func testDisplayedUnreadCountUsesPreviewOverrideWhenEnabled() {
        let suiteName = "MenuBarIconDebugSettingsTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: MenuBarIconDebugSettings.previewEnabledKey)
        defaults.set(7, forKey: MenuBarIconDebugSettings.previewCountKey)

        XCTAssertEqual(MenuBarIconDebugSettings.displayedUnreadCount(actualUnreadCount: 2, defaults: defaults), 7)
    }

    func testBadgeRenderConfigClampsInvalidValues() {
        let suiteName = "MenuBarIconDebugSettingsTests.Clamp.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(-100, forKey: MenuBarIconDebugSettings.badgeRectXKey)
        defaults.set(200, forKey: MenuBarIconDebugSettings.badgeRectYKey)
        defaults.set(-100, forKey: MenuBarIconDebugSettings.singleDigitFontSizeKey)
        defaults.set(100, forKey: MenuBarIconDebugSettings.multiDigitXAdjustKey)

        let config = MenuBarIconDebugSettings.badgeRenderConfig(defaults: defaults)
        XCTAssertEqual(config.badgeRect.origin.x, 0, accuracy: 0.001)
        XCTAssertEqual(config.badgeRect.origin.y, 20, accuracy: 0.001)
        XCTAssertEqual(config.singleDigitFontSize, 6, accuracy: 0.001)
        XCTAssertEqual(config.multiDigitXAdjust, 4, accuracy: 0.001)
    }

    func testBadgeRenderConfigUsesLegacySingleDigitXAdjustWhenNewKeyMissing() {
        let suiteName = "MenuBarIconDebugSettingsTests.LegacyX.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(2.5, forKey: MenuBarIconDebugSettings.legacySingleDigitXAdjustKey)

        let config = MenuBarIconDebugSettings.badgeRenderConfig(defaults: defaults)
        XCTAssertEqual(config.singleDigitXAdjust, 2.5, accuracy: 0.001)
    }
}

@MainActor

final class MenuBarIconRendererTests: XCTestCase {
    func testImageWidthDoesNotShiftWhenBadgeAppears() {
        let noBadge = MenuBarIconRenderer.makeImage(unreadCount: 0)
        let withBadge = MenuBarIconRenderer.makeImage(unreadCount: 2)

        XCTAssertEqual(noBadge.size.width, 18, accuracy: 0.001)
        XCTAssertEqual(withBadge.size.width, 18, accuracy: 0.001)
    }
}

@MainActor
private final class NotificationFocusTestWindow: NSWindow {
    var keyForTest = false
    override var isKeyWindow: Bool { keyForTest }
}

@MainActor
private func registerFocusedNotificationWindow(appDelegate: AppDelegate, manager: TabManager) -> NSWindow {
    let window = NotificationFocusTestWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 320),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.keyForTest = true
    appDelegate.registerMainWindow(window, windowId: UUID(), tabManager: manager,
        sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState())
    return window
}

@MainActor
final class MultiWindowNotificationFocusTests: XCTestCase {
    private func makeMainWindow() -> NotificationFocusTestWindow {
        NotificationFocusTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
    }

    func testNotificationSuppressedForFocusedTabInSecondaryWindow() {
        _ = NSApplication.shared
        let originalShared = AppDelegate.shared
        let originalAppFocusOverride = AppFocusState.overrideIsFocused
        let app = AppDelegate()
        AppDelegate.shared = app
        let store = TerminalNotificationStore.shared

        let windowA = makeMainWindow()
        let windowB = makeMainWindow()
        let managerA = TabManager()
        let managerB = TabManager()
        app.tabManager = managerA
        app.registerMainWindow(
            windowA,
            windowId: UUID(),
            tabManager: managerA,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )
        app.registerMainWindow(
            windowB,
            windowId: UUID(),
            tabManager: managerB,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )

        var deliveredCount = 0
        var suppressedCount = 0
        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in deliveredCount += 1 }
        store.configureSuppressedNotificationFeedbackHandlerForTesting { _, _ in suppressedCount += 1 }

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            store.resetSuppressedNotificationFeedbackHandlerForTesting()
            AppFocusState.overrideIsFocused = originalAppFocusOverride
            AppDelegate.shared = originalShared
            windowA.orderOut(nil)
            windowB.orderOut(nil)
        }

        guard let workspaceB = managerB.selectedWorkspace else {
            XCTFail("Expected managerB to have a selected workspace")
            return
        }
        guard let focusedPanelId = managerB.focusedSurfaceId(for: workspaceB.id) else {
            XCTFail("Expected a focused panel in managerB's selected workspace")
            return
        }

        AppFocusState.overrideIsFocused = true

        windowA.keyForTest = true
        windowB.keyForTest = false
        store.addNotification(tabId: workspaceB.id, surfaceId: focusedPanelId,
                              title: "Background done", subtitle: "", body: "")
        XCTAssertEqual(deliveredCount, 1, "A selected terminal in a background window must still deliver its notification")
        XCTAssertEqual(suppressedCount, 0, "Another window being key must not suppress this terminal")
        store.replaceNotificationsForTesting([])
        deliveredCount = 0
        suppressedCount = 0
        windowA.keyForTest = false
        windowB.keyForTest = true

        store.addNotification(
            tabId: workspaceB.id,
            surfaceId: focusedPanelId,
            title: "Done",
            subtitle: "",
            body: ""
        )

        XCTAssertEqual(
            suppressedCount,
            1,
            "A notification for the focused tab of its own window must be suppressed; focus state must be judged by the owning window's tab manager, not the primary window's"
        )
        XCTAssertEqual(deliveredCount, 0)
    }
}

@MainActor
final class TerminalControllerNotificationTitleTests: XCTestCase {
    func testNotificationCreateForTargetIncludesCustomPanelTitle() {
        let manager = TabManager()
        let store = TerminalNotificationStore.shared
        let originalTabManager = TerminalController.shared.tabManager

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        TerminalController.shared.tabManager = manager

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            TerminalController.shared.tabManager = originalTabManager
        }

        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with a focused panel")
            return
        }

        workspace.setPanelCustomTitle(panelId: panelId, title: "My Custom Title")

        let result = TerminalController.shared.v2NotificationCreateForTarget(params: [
            "workspace_id": workspace.id.uuidString,
            "surface_id": panelId.uuidString,
            "title": "Waiting for input"
        ])

        guard case .ok = result else {
            XCTFail("Expected v2NotificationCreateForTarget to succeed, got \(result)")
            return
        }

        XCTAssertEqual(store.notifications.first?.title, "Waiting for input — My Custom Title")
    }

    func testNotificationCreateForTargetFallsBackToPlainTitleWithoutCustomPanelTitle() {
        let manager = TabManager()
        let store = TerminalNotificationStore.shared
        let originalTabManager = TerminalController.shared.tabManager

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        TerminalController.shared.tabManager = manager

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            TerminalController.shared.tabManager = originalTabManager
        }

        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with a focused panel")
            return
        }

        let result = TerminalController.shared.v2NotificationCreateForTarget(params: [
            "workspace_id": workspace.id.uuidString,
            "surface_id": panelId.uuidString,
            "title": "Waiting for input"
        ])

        guard case .ok = result else {
            XCTFail("Expected v2NotificationCreateForTarget to succeed, got \(result)")
            return
        }

        XCTAssertEqual(store.notifications.first?.title, "Waiting for input")
    }
}

/// A shell reattached after a relaunch keeps the surface and workspace ids it was spawned with,
/// and the CLI sends those env ids as-is, so socket handlers must resolve them to the live panel.
@MainActor
final class TerminalControllerReattachedShellIdTests: XCTestCase {
    private func withRestoredPane(
        _ body: (_ workspace: Workspace, _ panelId: UUID, _ oldSurface: UUID, _ oldWorkspace: UUID) -> Void
    ) {
        let manager = TabManager()
        let store = TerminalNotificationStore.shared
        let originalTabManager = TerminalController.shared.tabManager

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        TerminalController.shared.tabManager = manager

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            TerminalController.shared.tabManager = originalTabManager
        }

        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with a focused panel")
            return
        }

        let oldSurface = UUID(), oldWorkspace = UUID()
        RestoredSessionIdAliases.shared.registerReattach(
            .init(surfaceId: oldSurface, workspaceId: oldWorkspace),
            panelId: panelId,
            workspaceId: workspace.id
        )
        body(workspace, panelId, oldSurface, oldWorkspace)
    }

    func testNotificationCreateForTargetResolvesReattachedShellIds() {
        withRestoredPane { workspace, panelId, oldSurface, oldWorkspace in
            let result = TerminalController.shared.v2NotificationCreateForTarget(params: [
                "workspace_id": oldWorkspace.uuidString,
                "surface_id": oldSurface.uuidString,
                "title": "Waiting for input"
            ])

            guard case .ok = result else {
                XCTFail("Expected the reattached shell's ids to reach its restored panel, got \(result)")
                return
            }
            XCTAssertEqual(TerminalNotificationStore.shared.notifications.first?.tabId, workspace.id)
            XCTAssertEqual(TerminalNotificationStore.shared.notifications.first?.surfaceId, panelId)
        }
    }

    func testNotificationCreateForSurfaceResolvesReattachedSurfaceId() {
        withRestoredPane { workspace, panelId, oldSurface, _ in
            let result = TerminalController.shared.v2NotificationCreateForSurface(params: [
                "surface_id": oldSurface.uuidString,
                "title": "Done"
            ])

            guard case .ok = result else {
                XCTFail("Expected the reattached shell's surface id to reach its restored panel, got \(result)")
                return
            }
            XCTAssertEqual(TerminalNotificationStore.shared.notifications.first?.tabId, workspace.id)
            XCTAssertEqual(TerminalNotificationStore.shared.notifications.first?.surfaceId, panelId)
        }
    }

    func testUUIDParsersResolveReattachedShellIdsAndKeepLiveIds() {
        withRestoredPane { workspace, panelId, oldSurface, oldWorkspace in
            let controller = TerminalController.shared
            XCTAssertEqual(controller.v2UUID(["surface_id": oldSurface.uuidString], "surface_id"), panelId)
            XCTAssertEqual(controller.v2UUID(["workspace_id": oldWorkspace.uuidString], "workspace_id"), workspace.id)
            XCTAssertEqual(controller.v2UUIDAny(oldSurface.uuidString), panelId)
            XCTAssertEqual(controller.v2UUID(["surface_id": panelId.uuidString], "surface_id"), panelId)
            let unrelated = UUID()
            XCTAssertEqual(controller.v2UUIDAny(unrelated.uuidString), unrelated)
        }
    }
}

final class AppNotificationRouterTests: XCTestCase {
    func testDefaultActionRoutesToExactTabSurfaceAndNotification() {
        let tabId = UUID()
        let surfaceId = UUID()
        let notificationId = UUID()

        XCTAssertEqual(
            AppNotificationRouter.route(
                actionIdentifier: UNNotificationDefaultActionIdentifier,
                requestIdentifier: notificationId.uuidString,
                userInfo: ["tabId": tabId.uuidString, "surfaceId": surfaceId.uuidString]
            ),
            .open(tabId: tabId, surfaceId: surfaceId, notificationId: notificationId)
        )
    }

    func testDismissMarksReadAndMalformedTargetActivatesApplication() {
        let tabId = UUID()
        let notificationId = UUID()

        XCTAssertEqual(
            AppNotificationRouter.route(
                actionIdentifier: UNNotificationDismissActionIdentifier,
                requestIdentifier: notificationId.uuidString,
                userInfo: ["tabId": tabId.uuidString]
            ),
            .markRead(notificationId: notificationId)
        )
        XCTAssertEqual(
            AppNotificationRouter.route(
                actionIdentifier: UNNotificationDefaultActionIdentifier,
                requestIdentifier: notificationId.uuidString,
                userInfo: [:]
            ),
            .activateApplication
        )
    }

    func testPresentationOptionsOnlyRequestSoundWhenNotificationHasSound() {
        XCTAssertEqual(AppNotificationRouter.presentationOptions(hasSound: false), [.banner, .list])
        XCTAssertEqual(AppNotificationRouter.presentationOptions(hasSound: true), [.banner, .list, .sound])
    }
}
