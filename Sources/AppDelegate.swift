import AppKit
import SwiftUI
import Bonsplit
import CoreGraphics
import CoreServices
import UserNotifications
import Combine
import ObjectiveC.runtime
import Darwin

private enum ProgramaThemeNotifications {
    static let reloadConfig = Notification.Name("com.darkroom.programa.themes.reload-config")
}

/// Debounces distributed theme-reload requests and skips a reload when the config files are
/// byte-for-byte as they were at the previous reload (same modification date and size).
@MainActor
final class ThemeReloadCoalescer {
    private let debounce: TimeInterval
    private var pending: DispatchWorkItem?
    private var lastFingerprint: [String]?

    init(debounce: TimeInterval = 0.25) {
        self.debounce = debounce
    }

    func request(fingerprint: @escaping () -> [String], reload: @escaping () -> Void) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let current = fingerprint()
                if current == self.lastFingerprint { return }
                self.lastFingerprint = current
                reload()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    /// Modification date and size of the config files a theme change writes. Ceiling: files pulled in
    /// through `config-file` includes and theme files are not fingerprinted, so a change confined to
    /// one of them does not force a reload; the manual reload shortcut still applies it.
    static func configFingerprint(fileManager: FileManager = .default) -> [String] {
        var paths: [String] = []
        let home = fileManager.homeDirectoryForCurrentUser
        if let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            var bundleIdentifiers = ["com.darkroom.programa", "com.mitchellh.ghostty"]
            if let current = Bundle.main.bundleIdentifier, !bundleIdentifiers.contains(current) {
                bundleIdentifiers.append(current)
            }
            for id in bundleIdentifiers {
                for name in ["config", "config.ghostty"] {
                    paths.append(appSupport.appendingPathComponent(id).appendingPathComponent(name).path)
                }
            }
        }
        for name in ["config", "config.ghostty"] {
            paths.append(home.appendingPathComponent(".config/ghostty/\(name)").path)
        }
        return paths.map { path in
            guard let attributes = try? fileManager.attributesOfItem(atPath: path) else { return "\(path)|missing" }
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = (attributes[.size] as? NSNumber)?.intValue ?? -1
            return "\(path)|\(modified)|\(size)"
        }
    }
}

private var mainWindowIdentifierGuardAssociationKey: UInt8 = 0

/// Keeps a main window's `programa.main.<id>` identifier in place. SwiftUI's
/// `AppWindowsController.makeMainWindow` assigns the scene identifier after it attaches the
/// content view, so it can land after `configureMainWindow` ran from the first `WindowAccessor`
/// callback and silently replace ours; `WindowAccessor` dedupes per window and never re-applies
/// it. Main-window routing and the UI test harnesses look windows up by this identifier.
private final class MainWindowIdentifierGuard {
    var expected: NSUserInterfaceItemIdentifier
    private var observation: NSKeyValueObservation?

    init(window: NSWindow, expected: NSUserInterfaceItemIdentifier) {
        self.expected = expected
        observation = window.observe(\.identifier, options: [.new]) { [weak self] window, _ in
            guard let self, window.identifier != self.expected else { return }
            window.identifier = self.expected
        }
    }
}

extension NSScreen {
    var programaDisplayID: UInt32? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let value = deviceDescription[key] as? NSNumber else { return nil }
        return value.uint32Value
    }

    /// Stable per-monitor identity that survives displayID reassignment across
    /// unplug/replug and sleep/wake (CGDirectDisplayID is not guaranteed stable).
    var programaStableDisplayID: String? {
        guard let displayID = programaDisplayID,
              let cfuuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            return nil
        }
        return CFUUIDCreateString(nil, cfuuid) as String?
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate, NSMenuItemValidation {
    nonisolated(unsafe) static var shared: AppDelegate?

    var core: ProgramaCoreProviding = InProcessCore.shared

    static func detectRunningUnderXCTest(_ env: [String: String]) -> Bool {
#if DEBUG
        if SessionMachineryGate.isUnitTesting { return true }
        if env.keys.contains(where: { $0.hasPrefix("PROGRAMA_UI_TEST_") }) { return true }
        return false
#else
        return false
#endif
    }

    /// True only when the XCTest bundle is injected directly into *this* process
    /// (unit tests hosted inside the app, e.g. the `programa-unit` scheme).
    /// Always `false` in Release builds.
    private func isEmbeddedUnitTestHost(_ env: [String: String]) -> Bool {
#if DEBUG
        env["XCTestBundlePath"] != nil || env["XCInjectBundle"] != nil || env["XCInjectBundleInto"] != nil
#else
        false
#endif
    }

    func isRunningUnderXCTest(_ env: [String: String]) -> Bool {
#if DEBUG
        Self.detectRunningUnderXCTest(env)
#else
        false
#endif
    }

    struct ScriptableMainWindowState {
        let windowId: UUID
        let tabManager: TabManager
        let window: NSWindow?
    }

    struct SessionDisplayGeometry {
        let displayID: UInt32?
        let stableID: String?
        let frame: CGRect
        let visibleFrame: CGRect
    }

    struct PersistedWindowGeometry: Codable, Sendable {
        let version: Int
        let frame: SessionRectSnapshot
        let display: SessionDisplaySnapshot?
    }

    nonisolated static let persistedWindowGeometrySchemaVersion = 2
    nonisolated static let persistedWindowGeometryDefaultsKey = "programa.session.lastWindowGeometry.v2"
    private nonisolated static let legacyPersistedWindowGeometryDefaultsKeys = [
        "programa.session.lastWindowGeometry.v1"
    ]

    weak var tabManager: TabManager?
    weak var notificationStore: TerminalNotificationStore?
    weak var sidebarState: SidebarState?
    weak var sidebarSelectionState: SidebarSelectionState?
    var shortcutLayoutCharacterProvider: (UInt16, NSEvent.ModifierFlags) -> String? = KeyboardLayout.character(forKeyCode:modifierFlags:)
    private var lifecycleSnapshotObservers: [NSObjectProtocol] = []
    private let themeReloadCoalescer = ThemeReloadCoalescer()
    private var windowKeyObserver: NSObjectProtocol?
    private var shortcutMonitor: Any?
    private var shortcutDefaultsObserver: NSObjectProtocol?
    private var menuBarVisibilityObserver: NSObjectProtocol?
    private var reviewPanelPolicyObserver: NSObjectProtocol?
    private var appliedReviewPanelPolicy = ReviewPanelSettings.current()
    private var splitButtonTooltipRefreshScheduled = false
    struct PendingConfiguredShortcutChord {
        let firstStroke: ShortcutStroke
        let windowNumber: Int?
    }
    var pendingConfiguredShortcutChord: PendingConfiguredShortcutChord?
    var activeConfiguredShortcutChordPrefixForCurrentEvent: ShortcutStroke?
    var configuredShortcutChordActions: [KeyboardShortcutSettings.Action] = []
    /// Modifier combinations (raw `NSEvent.ModifierFlags` values) that any app-level shortcut
    /// stroke requires, including the hardcoded Ctrl+Tab pair. `nil` until the defaults observer
    /// has populated it, in which case no event is skipped.
    var configuredShortcutTriggerModifierMasks: Set<UInt>?
    private var ghosttyConfigObserver: NSObjectProtocol?
    var ghosttyGotoSplitLeftShortcut: StoredShortcut?
    var ghosttyGotoSplitRightShortcut: StoredShortcut?
    var ghosttyGotoSplitUpShortcut: StoredShortcut?
    var ghosttyGotoSplitDownShortcut: StoredShortcut?
    private let updateController = UpdateController()
    private let notificationsPopoverController = NotificationsPopoverController()
    private var menuBarExtraController: MenuBarExtraController?
    private static let serviceErrorNoPath = NSString(string: String(localized: "error.clipboardFolderPath", defaultValue: "Could not load any folder path from the clipboard."))
    private static let didInstallWindowKeyEquivalentSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.performKeyEquivalent(with:))
        let swizzledSelector = #selector(NSWindow.programa_performKeyEquivalent(with:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallWindowFirstResponderSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.makeFirstResponder(_:))
        let swizzledSelector = #selector(NSWindow.programa_makeFirstResponder(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallWindowSendEventSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.sendEvent(_:))
        let swizzledSelector = #selector(NSWindow.programa_sendEvent(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()

#if DEBUG
    var didSetupJumpUnreadUITest = false
    var jumpUnreadFocusExpectation: (tabId: UUID, surfaceId: UUID)?
    var jumpUnreadFocusObserver: NSObjectProtocol?
    var didSetupTerminalCmdClickUITest = false
    var didSetupBonsplitTabDragUITest = false
    var terminalCmdClickUITestPoller: DispatchSourceTimer?
    var bonsplitTabDragUITestRecorder: DispatchSourceTimer?
    var didSetupMultiWindowNotificationsUITest = false
    var didSetupDisplayResolutionUITestDiagnostics = false
    var displayResolutionUITestObservers: [NSObjectProtocol] = []
    struct UITestRenderDiagnosticsSnapshot {
        let panelId: UUID
        let presentCount: Int
        let lastPresentTime: Double
        let windowVisible: Bool
        let appIsActive: Bool
        let desiredFocus: Bool
        let isFirstResponder: Bool
    }
    var debugCreateMainWindowSourceIsNativeFullScreenOverride: Bool?
    // Keep debug-only windows alive when tests intentionally inject key mismatches.
    var debugDetachedContextWindows: [NSWindow] = []
#endif

    var mainWindowContexts: [ObjectIdentifier: MainWindowContext] = [:]
    var didRegisterAnyMainWindow = false
    private var mainWindowControllers: [MainWindowController] = []

    /// Tracks the cascade point for new windows, matching Ghostty's upstream algorithm.
    /// Reset to `.zero` so the first window seeds the point from its own position.
    var lastCascadePoint = NSPoint.zero
    private enum StartupSessionState {
        case unprepared
        case preparing(UUID)
        case prepared(AppSessionSnapshot?)
        case explicitOpenAwaitingPreparation
        case skippedExplicitly
        case restoring(UUID)
        case finishing(UUID)
        case complete
    }
    private var startupSessionState: StartupSessionState = .unprepared
    private var pendingWorkspaceReference: UUID?
    var didAttemptStartupSessionRestore: Bool {
        switch startupSessionState {
        case .unprepared, .preparing, .prepared: return false
        case .explicitOpenAwaitingPreparation, .skippedExplicitly, .restoring, .finishing, .complete: return true
        }
    }
    var isApplyingStartupSessionRestore: Bool {
        if case .restoring = startupSessionState { return true }
        return false
    }
    /// True only when it is safe to enumerate the window and tab tree: the startup
    /// restore decision has resolved and no restore pass is populating a tab manager.
    /// False before the decision (including while it waits on the signing secret) and
    /// during the restore, when the tree is half-built.
    var didCompleteInitialSessionRestore: Bool {
        didAttemptStartupSessionRestore && !isApplyingStartupSessionRestore
    }
    let sessionPersistenceQueue = DispatchQueue(
        label: "com.darkroom.programa.app.sessionPersistence",
        qos: .utility
    )
    var sessionSnapshotWriter: @Sendable (AppSessionSnapshot) -> Bool = {
        SessionPersistenceStore.save($0)
    }
    // Constructed eagerly with placeholder dependencies; `configure(...)` in `init()` rebinds
    // them to the real queue/closures immediately after `super.init()` returns. See
    // `SessionAutosaveCoordinator.configure` for why this two-step exists.
    let sessionAutosave = SessionAutosaveCoordinator(
        sessionPersistenceQueue: DispatchQueue(
            label: "com.darkroom.programa.app.sessionPersistence.autosave-placeholder",
            qos: .utility
        ),
        snapshotProvider: { _ in nil },
        saveSnapshot: { _, _, completion in completion(false) },
        isTerminating: { false },
        isRunningUnderXCTest: { false }
    )
    private nonisolated static let launchServicesRegistrationQueue = DispatchQueue(
        label: "com.darkroom.programa.app.launchServicesRegistration",
        qos: .utility
    )
    private nonisolated static func enqueueLaunchServicesRegistrationWork(_ work: @escaping @Sendable () -> Void) {
        launchServicesRegistrationQueue.async(execute: work)
    }
    let appLifecycleCoordinator = AppLifecycleCoordinator()
    private var pendingQuitReplyToken: UUID?
    var isTerminatingApp: Bool { appLifecycleCoordinator.isTerminating }
    let socketListenerFailureNotice = SocketListenerFailureNotice()
#if DEBUG
    var debugSessionSnapshotSaverForTesting: ((AppSessionSnapshot) -> Bool)?
    var debugQuitSaveFailureAlertForTesting: (() -> Void)?
#endif
    private static let commandPaletteRequestGraceInterval: TimeInterval = 1.25
    private static let commandPalettePendingOpenMaxAge: TimeInterval = 8.0

    var updateViewModel: UpdateViewModel {
        updateController.viewModel
    }

    override init() {
        super.init()
        Self.shared = self
        sessionAutosave.configure(
            sessionPersistenceQueue: sessionPersistenceQueue,
            snapshotProvider: { [weak self] includeScrollback in
                self?.buildSessionSnapshot(includeScrollback: includeScrollback)
            },
            saveSnapshot: { [weak self] includeScrollback, prebuiltSnapshot, completion in
                guard let self else {
                    completion(false)
                    return
                }
                self.saveSessionSnapshot(
                    includeScrollback: includeScrollback,
                    prebuiltSnapshot: prebuiltSnapshot,
                    completion: completion
                )
            },
            isTerminating: { [weak self] in self?.isTerminatingApp ?? false },
            isRunningUnderXCTest: { [weak self] in
                guard let self else { return false }
                return self.isRunningUnderXCTest(ProcessInfo.processInfo.environment)
            }
        )
        if !isRunningUnderXCTest(ProcessInfo.processInfo.environment) {
            installSocketListenerFailureNotice()
            SettingsFileProblemsNotice.shared.install()
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // SwiftUI answers a link with another window from the app's only WindowGroup, even while
        // the main window is open, and at launch on top of the window it opens anyway. That window
        // reuses the main window's id and TabManager, and closing it ends every workspace.
        // Registered before launch finishes so the link that launches the app skips SwiftUI too.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
#if DEBUG
        traceWindowLifecycle("urlEvent")
#endif
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: text) else { return }
        application(NSApplication.shared, open: [url])
    }

    @objc private func handleOpenDocuments(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let documents = event.paramDescriptor(forKeyword: keyDirectObject) else { return }
        // Apple event lists are one-based. Forward the batch so files in one folder share a workspace.
        let items = documents.descriptorType == typeAEList
            ? (0..<documents.numberOfItems).compactMap { documents.atIndex($0 + 1) }
            : [documents]
        let urls = items.compactMap { item -> URL? in
            switch item.descriptorType {
            case typeFileURL, typeAlias, typeFSRef, typeBookmarkData: break
            default: return nil
            }
            guard let url = item.fileURLValue, url.isFileURL else { return nil }
            let host = url.host?.lowercased() ?? ""
            guard host.isEmpty || host == "localhost", url.path.hasPrefix("/"),
                  !url.path.contains("\0") else { return nil }
            return url
        }
        if !urls.isEmpty { application(NSApplication.shared, open: urls) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
#if DEBUG
        traceWindowLifecycle("delivery")
        dilog("workspace.delivery", "pid=\(getpid()) urls=\(urls.count)")
#endif
        let directories = externalOpenDirectories(from: urls)
        if !directories.isEmpty { prepareForExplicitOpenIntentAtStartup() }
        for directory in directories {
            openWorkspaceForExternalDirectory(
                workingDirectory: directory,
                debugSource: "application.openURLs"
            )
        }
        for url in urls where url.scheme?.lowercased() == "programa" && url.host?.lowercased() == "dispatch" {
            handleUltronDispatchURL(url)
        }
        if let settingsTarget = urls.compactMap({ AppReference.settingsNavigationTarget(from: $0) }).last {
            NSApp.activate(ignoringOtherApps: true)
            let settings = SettingsWindowController.shared
            settings.navigation.openFromLink(settingsTarget)
            settings.show()
        }
        if let reference = urls.compactMap({ AppReference.workspace.id(from: $0.absoluteString) }).last {
#if DEBUG
            dilog("workspace.delivery", "pid=\(getpid()) parsed=true")
#endif
            pendingWorkspaceReference = reference
        }
        openPendingWorkspaceReference()
    }

    private func handleUltronDispatchURL(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let items = components.queryItems ?? []
        func query(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var title = query("title")
        var body = query("body")
        var source = query("source")
        var repository = query("repository") ?? query("repo")
        var seatName = query("seat") ?? query("seat_name")
        var provider = query("provider")
        var links: [String: String] = [:]

        if let rawPayload = query("payload"), !rawPayload.isEmpty {
            let payloadData: Data? = {
                if let direct = rawPayload.data(using: .utf8),
                   (try? JSONSerialization.jsonObject(with: direct)) != nil {
                    return direct
                }
                var base64 = rawPayload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                while base64.count % 4 != 0 { base64.append("=") }
                return Data(base64Encoded: base64)
            }()
            if let payloadData, let dict = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any] {
                if title == nil { title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                if body == nil { body = dict["body"] as? String }
                if source == nil { source = dict["source"] as? String }
                if repository == nil { repository = dict["repository"] as? String }
                if seatName == nil { seatName = dict["seat_name"] as? String }
                if provider == nil { provider = dict["provider"] as? String }
                if let jsonLinks = dict["links"] as? [String: String] {
                    links.merge(jsonLinks) { _, new in new }
                }
            }
        }

        if let slack = query("slack"), !slack.isEmpty { links["slack"] = slack }
        if let linear = query("linear"), !linear.isEmpty { links["linear"] = linear }

        guard let resolvedTitle = title, !resolvedTitle.isEmpty else { return }
        let resolvedSource = (source?.isEmpty == false) ? source! : "programa.url"
        let sanitizedBody = UltronEventEnvelope.sanitizeMetadataBody(body, maxBytes: 512)

        guard let record = UltronTaskQueueStore.shared.enqueueTask(
            title: resolvedTitle,
            repository: repository,
            prompt: body,
            provider: provider,
            seatName: seatName,
            initialState: .working,
            statusDetail: sanitizedBody,
            links: links
        ) else { return }

        UltronTaskQueueStore.shared.recordEnvelope(UltronEventEnvelope(
            source: resolvedSource,
            kind: .taskUpdate,
            taskId: record.id,
            status: record.state.rawValue,
            title: record.title,
            body: sanitizedBody,
            links: record.links
        ))
    }

    private func openPendingWorkspaceReference() {
        guard let reference = pendingWorkspaceReference else { return }
        switch startupSessionState {
        case .complete, .explicitOpenAwaitingPreparation, .skippedExplicitly: break
        default: return
        }
        pendingWorkspaceReference = nil
        dilog("workspace.link", "pid=\(getpid()) bundle=\(Bundle.main.bundleIdentifier ?? "unknown") windows=\(mainWindowContexts.count)")
        for context in mainWindowContexts.values {
            if let workspace = context.tabManager.tabs.first(where: { $0.referenceID == reference }) {
                context.tabManager.selectWorkspace(workspace)
                _ = focusMainWindow(windowId: context.windowId)
                return
            }
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "workspaceLink.missing", defaultValue: "Workspace unavailable")
        alert.informativeText = String(localized: "workspaceLink.missing.detail", defaultValue: "This workspace is no longer open in this copy of Programa.")
        if let owner = preferredMainWindowContextForWorkspaceCreation(debugSource: "workspace.link"),
           let window = resolvedWindow(for: owner) {
            alert.beginSheetModal(for: window)
        } else {
            presentReferenceAlert(alert)
        }
    }

    func openBrowseeChatFromClipboard() {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard let url = AppReference.chatURL(fromClipboard: text), let id = AppReference.chat.id(from: url.absoluteString) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "browseeChatLink.invalid", defaultValue: "Copy a chat link or chat ID from Browsee first.")
            presentReferenceAlert(alert)
            return
        }
        openBrowseeChat(id: id)
    }

    /// Asks Browsee to open the chat. False when Browsee is not installed; a later launch failure is reported
    /// by its own error.
    @discardableResult
    func openBrowseeChat(id: UUID) -> Bool {
        guard let url = URL(string: AppReference.chat.string(for: id)) else { return false }
        guard let browsee = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.darkroom.browsee") else {
            let alert = NSAlert()
            alert.messageText = String(localized: "browseeChatLink.appMissing", defaultValue: "Install Browsee to open this chat.")
            presentReferenceAlert(alert)
            return false
        }
        NSWorkspace.shared.open([url], withApplicationAt: browsee, configuration: .init()) { _, error in
            if let error {
                DispatchQueue.main.async { NSApp.presentError(error) }
            }
        }
        return true
    }

    func openMesinyerConversationFromClipboard() {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard let url = AppReference.mesinyerConversationURL(fromClipboard: text) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "mesinyerConversation.invalid", defaultValue: "Copy a Mesinyer conversation link first.")
            presentReferenceAlert(alert)
            return
        }
        Task { @MainActor in
            let install = await Task.detached(priority: .userInitiated) { DarkroomPeer.mesinyer.installation() }.value
            guard let install, install.verified, install.advertisesStatus else {
                let alert = NSAlert()
                alert.messageText = String(localized: "mesinyerConversation.appMissing", defaultValue: "Install a current signed version of Mesinyer to open this conversation.")
                presentReferenceAlert(alert)
                return
            }
            NSWorkspace.shared.open([url], withApplicationAt: install.url, configuration: .init()) { _, error in
                if let error {
                    DispatchQueue.main.async { NSApp.presentError(error) }
                }
            }
        }
    }

    private func presentReferenceAlert(_ alert: NSAlert) {
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Leave cold opens to AppKit. Once running, SwiftUI's extra WindowGroup window can
        // take over the original window's TabManager and close its workspaces before delivery.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleOpenDocuments(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEOpenDocuments)
        )
        let env = ProcessInfo.processInfo.environment
        let isRunningUnderXCTest = isRunningUnderXCTest(env)
        Self.removeLegacyPersistedWindowGeometry()
        if !isRunningUnderXCTest {
            ScopedAgentStatusPublisher.shared.applyPreference()
            BrowseeChatAttentionFeed.start()
        }
        AgentInterruptionTracker.install()
        PaneLaunchdSpawner.sweepStaleJobs()

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleThemesReloadNotification(_:)),
            name: ProgramaThemeNotifications.reloadConfig,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

#if DEBUG
        // UI tests run on a shared VM user profile, so persisted shortcuts can drift and make
        // key-equivalent routing flaky. Force defaults for deterministic tests.
        if isRunningUnderXCTest {
            KeyboardShortcutSettings.resetAll()
        }
#endif

#if DEBUG
        writeUITestDiagnosticsIfNeeded(stage: "didFinishLaunching")
        ProgramaMainRunLoopStallMonitor.shared.installIfNeeded()
        ProgramaMainThreadTurnProfiler.shared.installIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.writeUITestDiagnosticsIfNeeded(stage: "after1s")
        }
#endif

        // UI tests frequently time out waiting for the main window if we do heavyweight
        // LaunchServices registration synchronously at startup. Skip it during XCTest
        // (the app-under-test) so the window can appear quickly.
        if !isRunningUnderXCTest {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleLaunchServicesBundleRegistration()
            }
        }
        // Register a responsive default tooltip delay (350ms vs macOS's ~1.2s default)
        // while still honoring any explicit user `defaults write NSInitialToolTipDelay`.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 350])
        NSWindow.allowsAutomaticWindowTabbing = false
        disableNativeTabbingShortcut()
        if !isRunningUnderXCTest {
            configureUserNotifications()
            installMenuBarVisibilityObserver()
            installReviewPanelPolicyObserver()
            syncMenuBarExtraVisibility()
            updateController.startUpdaterIfNeeded()
        }
        installMainWindowKeyObserver()
        refreshGhosttyGotoSplitShortcuts()
        installGhosttyConfigObserver()
        installWindowResponderSwizzles()
        installShortcutMonitor()
        installShortcutDefaultsObserver()
        RendererRealizationController.shared.start()
        if !isRunningUnderXCTest {
            WorktreeStorageMonitor.shared.start()
            ProviderUsageWarningMonitor.shared.start()
            StorageLowDiskMonitor.shared.start { capacity in
                DispatchQueue.main.async {
                    let free = ByteCountFormatter.string(fromByteCount: capacity.availableBytes, countStyle: .file)
                    var body = String(localized: "storage.warning.free", defaultValue: "\(free) free on your home volume.")
                    if let bytes = StorageHubModel.shared.cachedReclaimableBytes {
                        let reclaimable = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                        body += " " + String(localized: "storage.warning.reclaimable", defaultValue: "Worktrees and caches could free \(reclaimable).")
                    }
                    TerminalNotificationStore.shared.postAppNotification(
                        title: String(localized: "storage.warning.title", defaultValue: "Low disk space"),
                        body: body,
                        userInfo: [StorageLowDiskMonitor.notificationDestinationKey: StorageLowDiskMonitor.notificationDestination]
                    )
                }
            }
        }
        NSApp.servicesProvider = self
        if !isRunningUnderXCTest {
            scheduleMissingLaunchWindowFallback()
        }
#if DEBUG
        UpdateTestSupport.applyIfNeeded(to: updateController.viewModel)
        if env["PROGRAMA_UI_TEST_MODE"] == "1" {
            let trigger = env["PROGRAMA_UI_TEST_TRIGGER_UPDATE_CHECK"] ?? "<nil>"
            let feed = env["PROGRAMA_UI_TEST_FEED_URL"] ?? "<nil>"
            UpdateLogStore.shared.append("ui test env: trigger=\(trigger) feed=\(feed)")
        }
        if env["PROGRAMA_UI_TEST_TRIGGER_UPDATE_CHECK"] == "1" {
            UpdateLogStore.shared.append("ui test trigger update check detected")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                let windowIds = NSApp.windows.map { $0.identifier?.rawValue ?? "<nil>" }
                UpdateLogStore.shared.append("ui test windows: count=\(NSApp.windows.count) ids=\(windowIds.joined(separator: ","))")
                if UpdateTestSupport.performMockFeedCheckIfNeeded(on: self.updateController.viewModel) {
                    return
                }
                self.checkForUpdates(nil)
            }
        }

        // In UI tests, `WindowGroup` occasionally fails to materialize a window quickly on the VM.
        // If there are no windows shortly after launch, force-create one so XCUITest can proceed.
        // Unit tests (embedded XCTest bundle hosted in this same process) manage their own
        // windows explicitly per test and never want a phantom default window lingering in
        // `mainWindowContexts` for the lifetime of the test run, so exclude that case here.
        if isRunningUnderXCTest, !isEmbeddedUnitTestHost(env) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                if NSApp.windows.isEmpty {
                    self.openNewMainWindow(nil)
                }
                self.moveUITestWindowToTargetDisplayIfNeeded()
                NSRunningApplication.current.activate(options: [.activateAllWindows])
                // On headless CI runners, activate() silently fails (no GUI session).
                // Force windows visible so the terminal surface starts rendering.
                for window in NSApp.windows {
                    window.orderFrontRegardless()
                }
                self.writeUITestDiagnosticsIfNeeded(stage: "afterForceWindow")
            }
        }
#endif
        QuickTerminalWindowController.shared.startGlobalHotkeyMonitoring()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
#if DEBUG
        dlog(
            "app.activation active=1 frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil") " +
            "keyWindow=\(NSApp.keyWindow?.identifier?.rawValue ?? "nil") " +
            "currentEvent=\(NSApp.currentEvent.map { String(describing: $0.type) } ?? "nil")"
        )
#endif
        // `willPowerOffNotification` has no matching cancellation notification. If macOS
        // becomes active again before termination, the shutdown was cancelled: resume
        // autosave/session machinery and replace the provisional snapshot with a normal one.
        if appLifecycleCoordinator.resumeAfterCancelledPowerOff() {
            SessionMachineryGate.isApplicationTerminating = false
            saveSessionSnapshot(includeScrollback: false)
        }
        guard let notificationStore else { return }
        notificationStore.handleApplicationDidBecomeActive()
        guard let tabManager else { return }
        guard let tabId = tabManager.selectedTabId else { return }
        let surfaceId = tabManager.focusedSurfaceId(for: tabId)
        guard notificationStore.hasUnreadNotification(forTabId: tabId, surfaceId: surfaceId) else { return }

        if let surfaceId,
           let tab = tabManager.tabs.first(where: { $0.id == tabId }) {
            tab.triggerNotificationFocusFlash(panelId: surfaceId, requiresSplit: false, shouldFocus: false)
        }
        notificationStore.markRead(forTabId: tabId, surfaceId: surfaceId)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        pendingQuitReplyToken = nil
        let lifecycleDecision = appLifecycleCoordinator.beginTermination(
            isTaggedDevBuild: SocketControlSettings.isTaggedDevBuild(),
            isQuitWarningEnabled: QuitWarningSettings.isEnabled()
        )
        // A warning dialog can still cancel this termination request. The final
        // `applicationWillTerminate` callback is the only point that records a clean exit.
        let saved = saveSessionSnapshot(includeScrollback: true, removeWhenEmpty: false)
        if !saved && !mainWindowContexts.isEmpty {
            appLifecycleCoordinator.cancelTermination()
            SessionMachineryGate.isApplicationTerminating = false
            dilog("session.save", "outcome=quit_cancelled reason=snapshot_write_failed")
#if DEBUG
            if let debugQuitSaveFailureAlertForTesting {
                debugQuitSaveFailureAlertForTesting()
                return .terminateCancel
            }
#endif
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = String(localized: "dialog.quitSaveFailed.title", defaultValue: "Couldn’t Save Sessions")
            alert.informativeText = String(
                localized: "dialog.quitSaveFailed.message",
                defaultValue: "Programa stayed open because it couldn’t save your sessions. Check available disk space and try quitting again."
            )
            alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
            alert.runModal()
            return .terminateCancel
        }

        guard lifecycleDecision.shouldWarn else {
            dilog("app.quit", "pid=\(getpid()) outcome=terminate_now reason=\(lifecycleDecision.logReason)")
            finalizeStagedTerminalClosesThenMarkTerminating()
            return .terminateNow
        }
        dilog("app.quit", "pid=\(getpid()) outcome=warning reason=ordinary_quit")

        // Reply asynchronously so we can return .terminateLater now.
        let quitRequestToken = appLifecycleCoordinator.quitRequestToken
        pendingQuitReplyToken = quitRequestToken
        DispatchQueue.main.async {
            guard let quitRequestToken, self.pendingQuitReplyToken == quitRequestToken else { return }
            guard self.appLifecycleCoordinator.quitRequestToken == quitRequestToken else {
                self.pendingQuitReplyToken = nil
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            let shouldQuit = self.runQuitConfirmationAlert()
            guard self.pendingQuitReplyToken == quitRequestToken else { return }
            self.pendingQuitReplyToken = nil
            guard self.appLifecycleCoordinator.quitRequestToken == quitRequestToken else {
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            if shouldQuit {
                self.appLifecycleCoordinator.confirmQuit()
                self.finalizeStagedTerminalClosesThenMarkTerminating()
            } else {
                // Reset so that the next quit attempt can show the dialog again.
                self.appLifecycleCoordinator.cancelTermination()
                // Must be reset in lockstep, or a cancelled quit would leave
                // the session machinery treating every later close as
                // termination and never releasing escrowed sessions.
                SessionMachineryGate.isApplicationTerminating = false
            }
            NSApp.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        GlobalChatProviderRunner.endProvidersForQuit()
        QuickTerminalWindowController.shared.shutdown()
        ScopedAgentStatusPublisher.shared.stop()
        BrowseeChatAttentionFeed.stop()
        appLifecycleCoordinator.willTerminate()
        finalizeStagedTerminalClosesThenMarkTerminating()
        saveSessionSnapshot(includeScrollback: true, removeWhenEmpty: false, cleanShutdown: true)
        sessionAutosave.stopSessionAutosaveTimer()
        TerminalController.shared.stop()
        notificationStore?.clearAll()
        MobileChatCompanionModel.shared.willTerminate()
        enableSuddenTerminationIfNeeded()
    }

    /// Staged (undo-able) terminal closes finalize with the terminating flag clear so their
    /// escrowed sessions are released, not kept for the next launch's recovery.
    private func finalizeStagedTerminalClosesThenMarkTerminating() {
        SessionMachineryGate.isApplicationTerminating = false
        for context in mainWindowContexts.values {
            context.tabManager.closedTerminalUndoStore.expireAll()
        }
        SessionMachineryGate.isApplicationTerminating = true
    }

    func applicationWillResignActive(_ notification: Notification) {
#if DEBUG
        dlog("app.activation active=0 frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")")
#endif
        guard !isTerminatingApp else { return }
        clearConfiguredShortcutChordState()
        saveSessionSnapshot(includeScrollback: false)
    }

    func persistSessionForUpdateRelaunch() {
        appLifecycleCoordinator.beginUpdateRelaunch()
        // The user already consented to this termination by choosing to install
        // the update — without this, applicationShouldTerminate shows the modal
        // "Quit Programa?" warning in the middle of the update relaunch for
        // default-config users, and if Sparkle force-kills past its timeout the
        // stale cleanShutdown=false snapshot fires the crash-recovery notice as
        // a false positive on the next launch (audit 2026-08-20, H4).
        saveSessionSnapshot(includeScrollback: true, removeWhenEmpty: false)
    }

    func configure(tabManager: TabManager, notificationStore: TerminalNotificationStore, sidebarState: SidebarState) {
#if DEBUG
        traceWindowLifecycle("configure")
#endif
        self.tabManager = tabManager
        self.notificationStore = notificationStore
        self.sidebarState = sidebarState
        disableSuddenTerminationIfNeeded()
        installLifecycleSnapshotObserversIfNeeded()
        prepareStartupSessionSnapshotIfNeeded()
        sessionAutosave.startSessionAutosaveTimerIfNeeded()
#if DEBUG
        setupJumpUnreadUITestIfNeeded()
        setupTerminalCmdClickUITestIfNeeded()
        setupBonsplitTabDragUITestIfNeeded()
        setupMultiWindowNotificationsUITestIfNeeded()
        setupDisplayResolutionUITestDiagnosticsIfNeeded()

        // UI tests sometimes don't run SwiftUI `.onAppear` soon enough (or at all) on the VM.
        // The automation socket is a core testing primitive, so ensure it's started here when
        // we detect XCTest, even if the main view lifecycle is flaky.
        let env = ProcessInfo.processInfo.environment
        if isRunningUnderXCTest(env) {
            let raw = UserDefaults.standard.string(forKey: SocketControlSettings.appStorageKey)
                ?? SocketControlSettings.defaultMode.rawValue
            let userMode = SocketControlSettings.migrateMode(raw)
            let mode = SocketControlSettings.effectiveMode(userMode: userMode)
            if mode != .off {
                TerminalController.shared.start(
                    tabManager: tabManager,
                    socketPath: SocketControlSettings.socketPath(),
                    accessMode: mode
                )
                scheduleUITestSocketSanityCheckIfNeeded()
            }
        }
#endif
    }

    private func prepareStartupSessionSnapshotIfNeeded() {
        let token = UUID()
        switch startupSessionState {
        case .unprepared:
            startupSessionState = .preparing(token)
        case .explicitOpenAwaitingPreparation:
            startupSessionState = .skippedExplicitly
        default:
            return
        }
        // Archive whatever the previous launch left behind before any code path below (or
        // later in startup) can overwrite it -- including a launch that skips restore entirely
        // (explicit open intent), which otherwise clobbers the file with no way back.
        // This runs from ProgramaApp.init, before the run loop drains its first autorelease
        // pool; the local pool frees the multi-MB snapshot buffers before startup continues.
        autoreleasepool {
            let captureEnabled = SessionWALStore.shared.currentCapturePolicy().enabled
            // One read of the live file, shared by rotation and restore. Nothing in between
            // writes it: rotation writes only into session-history/.
            let liveData = SessionPersistenceStore.defaultSnapshotFileURL()
                .flatMap { SessionPersistenceStore.boundedSnapshotData(at: $0) }
            let archivedWithContent = captureEnabled ? try? SessionScrollbackPolicyStore.withContentPermission(
                at: SessionScrollbackPolicyPaths.make(), capturedGeneration: nil,
                { SessionPersistenceStore.rotateIntoHistory(data: liveData) }
            ) : nil
            if archivedWithContent == nil {
                SessionPersistenceStore.rotateIntoHistory(includeScrollback: false, data: liveData)
            }
            guard case .preparing(let currentToken) = startupSessionState, currentToken == token else { return }
            let snapshot: AppSessionSnapshot?
            switch SessionRestorePolicy.launch() {
            case .skip:
                snapshot = nil
            case .restore(let workspace):
                pendingWorkspaceReference = pendingWorkspaceReference ?? workspace
                snapshot = core.sessionSnapshots.loadWithHistoryFallback(data: liveData)
            }
            guard case .preparing(let preparedToken) = startupSessionState, preparedToken == token else { return }
            startupSessionState = .prepared(snapshot)
        }
    }

    private func persistedWindowGeometry(
        defaults: UserDefaults = .standard
    ) -> PersistedWindowGeometry? {
        guard let data = defaults.data(forKey: Self.persistedWindowGeometryDefaultsKey) else {
            return nil
        }
        guard let payload = Self.decodedPersistedWindowGeometryData(data) else {
            defaults.removeObject(forKey: Self.persistedWindowGeometryDefaultsKey)
            return nil
        }
        return payload
    }

    func persistWindowGeometry(
        frame: SessionRectSnapshot?,
        display: SessionDisplaySnapshot?,
        defaults: UserDefaults = .standard
    ) {
        guard let data = Self.encodedPersistedWindowGeometryData(frame: frame, display: display),
              defaults.data(forKey: Self.persistedWindowGeometryDefaultsKey) != data else {
            return
        }
        defaults.set(data, forKey: Self.persistedWindowGeometryDefaultsKey)
    }

    nonisolated static func encodedPersistedWindowGeometryData(
        frame: SessionRectSnapshot?,
        display: SessionDisplaySnapshot?
    ) -> Data? {
        guard let frame else { return nil }
        let payload = PersistedWindowGeometry(
            version: persistedWindowGeometrySchemaVersion,
            frame: frame,
            display: display
        )
        return try? JSONEncoder().encode(payload)
    }

    nonisolated static func decodedPersistedWindowGeometryData(_ data: Data) -> PersistedWindowGeometry? {
        guard let payload = try? JSONDecoder().decode(PersistedWindowGeometry.self, from: data),
              payload.version == persistedWindowGeometrySchemaVersion else {
            return nil
        }
        return payload
    }

    nonisolated static func removeLegacyPersistedWindowGeometry(
        defaults: UserDefaults = .standard
    ) {
        legacyPersistedWindowGeometryDefaultsKeys.forEach { defaults.removeObject(forKey: $0) }
    }

    func persistWindowGeometry(from window: NSWindow?) {
        guard let window else { return }
        persistWindowGeometry(
            frame: SessionRectSnapshot(window.frame),
            display: displaySnapshot(for: window)
        )
    }

    private func currentDisplayGeometries() -> (
        available: [SessionDisplayGeometry],
        fallback: SessionDisplayGeometry?
    ) {
        let geometry = { (screen: NSScreen) in
            SessionDisplayGeometry(
                displayID: screen.programaDisplayID,
                stableID: screen.programaStableDisplayID,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }
        return (NSScreen.screens.map(geometry), (NSScreen.main ?? NSScreen.screens.first).map(geometry))
    }

    func attemptStartupSessionRestoreIfNeeded(primaryWindow: NSWindow) {
        guard !didAttemptStartupSessionRestore else { return }
        prepareStartupSessionSnapshotIfNeeded()
        guard case .prepared(let startupSnapshot) = startupSessionState else { return }
        startupSessionState = .complete
        guard let primaryContext = contextForMainTerminalWindow(primaryWindow) else { return }

        let token = UUID()
        startupSessionState = .finishing(token)
        if startupSnapshot?.cleanShutdown == false {
            // The previous run's last snapshot was a periodic autosave, meaning the
            // process died without walking applicationWillTerminate — a crash or a
            // force kill. Escrow revives the sessions without any sign of the crash,
            // so tell the user what happened.
            notifyUncleanShutdownRecovery()
        }
        let windowsToRestore = startupSnapshot.map { SessionPersistenceStore.windowsToRestore(from: $0) } ?? []
        let primaryWindowSnapshot = windowsToRestore.first
        if let primaryWindowSnapshot {
            startupSessionState = .restoring(token)
#if DEBUG
            dlog(
                "session.restore.start windows=\(windowsToRestore.count) " +
                    "primaryFrame={\(debugSessionRectDescription(primaryWindowSnapshot.frame))} " +
                    "primaryDisplay={\(debugSessionDisplayDescription(primaryWindowSnapshot.display))}"
            )
#endif
            applySessionWindowSnapshot(
                primaryWindowSnapshot,
                to: primaryContext,
                window: primaryWindow
            )
        } else {
            let displays = currentDisplayGeometries()
            let fallbackGeometry = persistedWindowGeometry()
            if let restoredFrame = Self.resolvedStartupPrimaryWindowFrame(
                primarySnapshot: nil,
                fallbackFrame: fallbackGeometry?.frame,
                fallbackDisplaySnapshot: fallbackGeometry?.display,
                availableDisplays: displays.available,
                fallbackDisplay: displays.fallback
            ) {
                primaryWindow.setFrame(restoredFrame, display: true)
            }
        }

        if startupSnapshot != nil {
            let additionalWindows = Array(windowsToRestore.dropFirst())
#if DEBUG
            for (index, windowSnapshot) in additionalWindows.enumerated() {
                dlog(
                    "session.restore.enqueueAdditional idx=\(index + 1) " +
                        "frame={\(debugSessionRectDescription(windowSnapshot.frame))} " +
                        "display={\(debugSessionDisplayDescription(windowSnapshot.display))}"
                )
            }
#endif
            if !additionalWindows.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isStartupSessionRestoreCurrent(token) else { return }
                    for windowSnapshot in additionalWindows {
                        guard self.isStartupSessionRestoreCurrent(token) else { return }
                        _ = self.createMainWindow(sessionWindowSnapshot: windowSnapshot)
                    }
                    self.completeStartupSessionRestore(token: token)
                }
            } else {
                completeStartupSessionRestore(token: token)
            }
        } else {
            completeStartupSessionRestore(token: token)
        }
    }

    /// Posts the crash-recovery notice (system notification + a Release
    /// diagnostics line). Called once per launch, only when the loaded startup
    /// snapshot's `cleanShutdown` is explicitly false — nil means an
    /// older-schema snapshot where the answer is unknown, so we stay quiet.
    private func notifyUncleanShutdownRecovery() {
        dilog("session.restore", "uncleanShutdown detected=1")
        TerminalNotificationStore.shared.postAppNotification(
            title: String(
                localized: "crash_recovery.notification.title",
                defaultValue: "Restored after an unexpected exit"
            ),
            body: String(
                localized: "crash_recovery.notification.body",
                defaultValue: "Programa quit unexpectedly last time. Saved workspaces are being restored and available processes reconnected. Terminals that cannot reconnect start a new shell."
            )
        )
    }

    /// True from the start of the launch session restore until it completes.
    var isStartupSessionRestoreInProgress: Bool {
        switch startupSessionState {
        case .restoring, .finishing: return true
        case .unprepared, .preparing, .prepared, .explicitOpenAwaitingPreparation, .skippedExplicitly, .complete:
            return false
        }
    }

    private func isStartupSessionRestoreCurrent(_ token: UUID) -> Bool {
        switch startupSessionState {
        case .restoring(let current), .finishing(let current): return current == token
        default: return false
        }
    }

    private func completeStartupSessionRestore(token: UUID) {
        guard isStartupSessionRestoreCurrent(token) else { return }
        startupSessionState = .complete
        AgentResumeLaunchGate.startupRestoreDidComplete()
        AgentTaskBoardStore.restore(into: AgentSupervisionRegistry.shared)
        saveSessionSnapshot(includeScrollback: false)
        reconcileOrphanedEscrowedSessions()
        openPendingWorkspaceReference()
    }

    /// Reattaches escrowed sessions that the snapshot restore did not produce a panel
    /// for (#307). The coarse restore is keyed by the panel UUIDs in
    /// `session-<bundleId>.json`; if that snapshot was stale or missing at an abrupt
    /// kill, a session that is still alive and escrow-claimed on disk (`meta.json`'s
    /// `escrowed: true`) is never looked up and becomes an invisible shell (see
    /// `SessionWALStore.escrowedSessionIds(excluding:)`). This runs once, synchronously,
    /// after every normal-launch restore: it excludes every panel id the restore produced
    /// (a harmless superset that includes fresh, non-revived panels) and reattaches the
    /// rest into one clearly-labeled recovery window.
    ///
    /// Each orphan goes through `Workspace.revivePanel(sessionId:inPane:workingDirectory:)`
    /// against the new tab's initial pane, because building a
    /// `TerminalSurfaceReviveDescriptor` up front would duplicate the escrow retrieve that
    /// `revivePanel` already does. The tab's fresh panel is closed once the revived panel
    /// takes its place, so no tab shows two panels or an empty one.
    private func reconcileOrphanedEscrowedSessions() {
        // Automated runs relaunch the app many times in a row, and each run leaves its shells
        // escrowed. Snapshot restore already skips these runs; recovering their orphans would
        // add the previous run's terminals as extra workspaces to every fresh launch.
        guard !SessionRestorePolicy.isRunningUnderAutomatedTests() else {
            dilog("escrow.reconcile", "skipped=automated_tests")
            return
        }
        var known = Set<String>()
        for context in mainWindowContexts.values {
            for workspace in context.tabManager.tabs {
                for panelId in workspace.panels.keys {
                    known.insert(panelId.uuidString)
                }
            }
        }

        let ownedSocket = SessionEscrowClient.escrowSocketPath()
        let orphans = SessionWALStore.shared.escrowedSessionIds(excluding: known).filter {
            guard case .held(let socketPath, _) = $0.meta.escrowClaim else { return false }
            return socketPath == ownedSocket
        }
        guard !orphans.isEmpty else {
            dilog("escrow.reconcile", "found=0")
            return
        }

        let candidates = orphans.map {
            (sessionId: $0.sessionId, workingDirectory: $0.meta.workingDirectory)
        }
        guard let result = reconcileOrphanedEscrowedSessions(
            candidates: candidates,
            attemptRecovery: { candidate, workspace in
                guard let freshPanelId = workspace.panels.keys.first,
                      let paneId = workspace.paneId(forPanelId: freshPanelId) else {
                    return false
                }

                guard workspace.revivePanel(
                    sessionId: candidate.sessionId,
                    inPane: paneId,
                    workingDirectory: candidate.workingDirectory
                ) != nil else {
                    return false
                }

                // The revived panel now lives in the same pane as the fresh
                // placeholder panel the tab started with -- close the
                // placeholder so the tab ends up with exactly one (revived)
                // panel, never a leftover empty one.
                if !workspace.closePanel(freshPanelId, force: true) {
                    dilog(
                        "escrow.reconcile",
                        "session=\(candidate.sessionId.prefix(8)) outcome=revived reason=placeholder_close_failed panel=\(freshPanelId.uuidString.prefix(8))"
                    )
                }
                if let workingDirectory = candidate.workingDirectory,
                   !workingDirectory.isEmpty {
                    workspace.setCustomTitle(workingDirectory)
                }
                return true
            }
        ) else {
            dilog("escrow.reconcile", "found=\(orphans.count) recovered=0 reason=no_window")
            return
        }

        dilog("escrow.reconcile", "found=\(orphans.count) recovered=\(result.recoveredCount)")
    }

    func reconcileOrphanedEscrowedSessions(
        candidates: [(sessionId: String, workingDirectory: String?)],
        attemptRecovery: (
            _ candidate: (sessionId: String, workingDirectory: String?),
            _ workspace: Workspace
        ) -> Bool
    ) -> (windowId: UUID, recoveredCount: Int)? {
        guard !candidates.isEmpty else { return nil }

        let windowId = createMainWindow()
        guard let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }),
              let bootstrapWorkspace = context.tabManager.tabs.first else {
            return nil
        }
        let tabManager = context.tabManager

        var recoveredCount = 0
        var pendingFailedWorkspace: Workspace?
        var shouldCloseBootstrapWorkspace = true

        for candidate in candidates {
            let workspace = tabManager.addWorkspace(
                workingDirectory: candidate.workingDirectory,
                select: false,
                autoWelcomeIfNeeded: false
            )

            if shouldCloseBootstrapWorkspace {
                tabManager.closeWorkspace(bootstrapWorkspace)
                shouldCloseBootstrapWorkspace = false
            }
            if let failedWorkspace = pendingFailedWorkspace {
                tabManager.closeWorkspace(failedWorkspace)
                pendingFailedWorkspace = nil
            }

            if attemptRecovery(candidate, workspace) {
                recoveredCount += 1
            } else {
                pendingFailedWorkspace = workspace
            }
        }

        guard recoveredCount > 0 else {
            // Every revive attempt failed: nothing to show, and leaving an
            // empty, oddly-titled window open with only blank placeholder
            // shells would just confuse whoever opens it next.
            if let window = resolvedWindow(for: context) { disposeMainWindow(window) }
            return (windowId: windowId, recoveredCount: 0)
        }

        if let pendingFailedWorkspace {
            tabManager.closeWorkspace(pendingFailedWorkspace)
        }

        // Set the window title last, after every workspace mutation above --
        // `TabManager.updateWindowTitle(for:)` reactively overwrites
        // `window.title` on tab selection and title changes (including the
        // `setCustomTitle` calls in the loop above), so setting it any
        // earlier gets clobbered before the user ever sees it.
        resolvedWindow(for: context)?.title = String(
            localized: "session_reconcile.window.title",
            defaultValue: "Recovered Sessions"
        )

        TerminalNotificationStore.shared.postAppNotification(
            title: String(
                localized: "session_reconcile.notification.title",
                defaultValue: "Recovered \(recoveredCount) session(s) from before the last restart"
            ),
            body: String(
                localized: "session_reconcile.notification.body",
                defaultValue: "Programa found terminal sessions still running from before the last restart and reattached them into a new window."
            )
        )

        // `createMainWindow()` persisted the bootstrap workspace before
        // reconciliation replaced it. Persist the finalized recovery window
        // immediately so another abrupt exit cannot restore that stale shell.
        saveSessionSnapshot(includeScrollback: false)

        return (windowId: windowId, recoveredCount: recoveredCount)
    }

    private func applySessionWindowSnapshot(
        _ snapshot: SessionWindowSnapshot,
        to context: MainWindowContext,
        window: NSWindow?
    ) {
#if DEBUG
        dlog(
            "session.restore.apply window=\(context.windowId.uuidString.prefix(8)) " +
                "liveWin=\(window?.windowNumber ?? -1) " +
                "snapshotFrame={\(debugSessionRectDescription(snapshot.frame))} " +
                "snapshotDisplay={\(debugSessionDisplayDescription(snapshot.display))}"
        )
#endif
        context.tabManager.restoreSessionSnapshot(snapshot.tabManager)
        context.sidebarState.isVisible = snapshot.sidebar.isVisible
        context.sidebarState.persistedWidth = CGFloat(
            SessionPersistencePolicy.sanitizedSidebarWidth(snapshot.sidebar.width)
        )
        context.sidebarSelectionState.selection = snapshot.sidebar.selection.sidebarSelection

        if let restoredFrame = resolvedWindowFrame(from: snapshot), let window {
            window.setFrame(restoredFrame, display: true)
#if DEBUG
            dlog(
                "session.restore.frameApplied window=\(context.windowId.uuidString.prefix(8)) " +
                    "applied={\(debugNSRectDescription(window.frame))}"
            )
#endif
        }
    }

    private func resolvedWindowFrame(from snapshot: SessionWindowSnapshot?) -> NSRect? {
        let displays = currentDisplayGeometries()
        return Self.resolvedWindowFrame(
            from: snapshot?.frame,
            display: snapshot?.display,
            availableDisplays: displays.available,
            fallbackDisplay: displays.fallback
        )
    }

    nonisolated static func resolvedStartupPrimaryWindowFrame(
        primarySnapshot: SessionWindowSnapshot?,
        fallbackFrame: SessionRectSnapshot?,
        fallbackDisplaySnapshot: SessionDisplaySnapshot?,
        availableDisplays: [SessionDisplayGeometry],
        fallbackDisplay: SessionDisplayGeometry?
    ) -> CGRect? {
        if let primary = resolvedWindowFrame(
            from: primarySnapshot?.frame,
            display: primarySnapshot?.display,
            availableDisplays: availableDisplays,
            fallbackDisplay: fallbackDisplay
        ) {
            return primary
        }

        return resolvedWindowFrame(
            from: fallbackFrame,
            display: fallbackDisplaySnapshot,
            availableDisplays: availableDisplays,
            fallbackDisplay: fallbackDisplay
        )
    }

    nonisolated static func resolvedWindowFrame(
        from frameSnapshot: SessionRectSnapshot?,
        display displaySnapshot: SessionDisplaySnapshot?,
        availableDisplays: [SessionDisplayGeometry],
        fallbackDisplay: SessionDisplayGeometry?
    ) -> CGRect? {
        guard let frameSnapshot else { return nil }
        let frame = frameSnapshot.cgRect
        guard frame.width.isFinite,
              frame.height.isFinite,
              frame.origin.x.isFinite,
              frame.origin.y.isFinite else {
            return nil
        }

        let minWidth = CGFloat(SessionPersistencePolicy.minimumWindowWidth)
        let minHeight = CGFloat(SessionPersistencePolicy.minimumWindowHeight)
        guard frame.width >= minWidth,
              frame.height >= minHeight else {
            return nil
        }

        guard !availableDisplays.isEmpty else { return frame }

        if let targetDisplay = display(for: displaySnapshot, in: availableDisplays) {
            if shouldPreserveExactFrame(
                frame: frame,
                displaySnapshot: displaySnapshot,
                targetDisplay: targetDisplay
            ) {
                return frame
            }
            return resolvedWindowFrame(
                frame: frame,
                displaySnapshot: displaySnapshot,
                targetDisplay: targetDisplay,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        if let intersectingDisplay = availableDisplays.first(where: { $0.visibleFrame.intersects(frame) }) {
            return clampFrame(
                frame,
                within: intersectingDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        guard let fallbackDisplay else { return frame }
        if let sourceReference = displaySnapshot?.visibleFrame?.cgRect ?? displaySnapshot?.frame?.cgRect {
            return remappedFrame(
                frame,
                from: sourceReference,
                to: fallbackDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        return centeredFrame(
            frame,
            in: fallbackDisplay.visibleFrame,
            minWidth: minWidth,
            minHeight: minHeight
        )
    }

    private nonisolated static func resolvedWindowFrame(
        frame: CGRect,
        displaySnapshot: SessionDisplaySnapshot?,
        targetDisplay: SessionDisplayGeometry,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        if targetDisplay.visibleFrame.intersects(frame) {
            // Preserve the user's exact frame when enough of the top of the window
            // remains reachable on-screen; only clamp when the saved frame would
            // reopen with an inaccessible titlebar/top strip.
            if shouldPreserveAccessibleFrame(
                frame: frame,
                targetDisplay: targetDisplay
            ) {
                return frame
            }
            return clampFrame(
                frame,
                within: targetDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        if let sourceReference = displaySnapshot?.visibleFrame?.cgRect ?? displaySnapshot?.frame?.cgRect {
            return remappedFrame(
                frame,
                from: sourceReference,
                to: targetDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        return centeredFrame(
            frame,
            in: targetDisplay.visibleFrame,
            minWidth: minWidth,
            minHeight: minHeight
        )
    }

    private nonisolated static func shouldPreserveAccessibleFrame(
        frame: CGRect,
        targetDisplay: SessionDisplayGeometry,
        minimumVisibleTopStripWidth: CGFloat = 120,
        topStripHeight: CGFloat = 64,
        minimumVisibleTopStripHeight: CGFloat = 24
    ) -> Bool {
        let standardizedFrame = frame.standardized
        guard standardizedFrame.width.isFinite,
              standardizedFrame.height.isFinite,
              standardizedFrame.width > 0,
              standardizedFrame.height > 0,
              standardizedFrame.intersects(targetDisplay.frame) else {
            return false
        }

        let stripHeight = min(topStripHeight, standardizedFrame.height)
        let topStrip = CGRect(
            x: standardizedFrame.minX,
            y: standardizedFrame.maxY - stripHeight,
            width: standardizedFrame.width,
            height: stripHeight
        )
        let visibleTopStrip = topStrip.intersection(targetDisplay.visibleFrame)
        guard !visibleTopStrip.isNull else { return false }

        let requiredWidth = min(minimumVisibleTopStripWidth, standardizedFrame.width)
        let requiredHeight = min(minimumVisibleTopStripHeight, stripHeight)
        return visibleTopStrip.width >= requiredWidth
            && visibleTopStrip.height >= requiredHeight
    }

    private nonisolated static func display(
        for snapshot: SessionDisplaySnapshot?,
        in displays: [SessionDisplayGeometry]
    ) -> SessionDisplayGeometry? {
        guard let snapshot else { return nil }
        if let stableID = snapshot.stableID, !stableID.isEmpty {
            let matches = displays.filter { $0.stableID == stableID }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { return displayMatchingSnapshotGeometry(for: snapshot, in: matches) }
        }
        if let displayID = snapshot.displayID,
           let exact = displays.first(where: { $0.displayID == displayID }) {
            return exact
        }
        return displayMatchingSnapshotGeometry(for: snapshot, in: displays)
    }

    private nonisolated static func displayMatchingSnapshotGeometry(
        for snapshot: SessionDisplaySnapshot,
        in displays: [SessionDisplayGeometry]
    ) -> SessionDisplayGeometry? {
        guard let referenceRect = (snapshot.visibleFrame ?? snapshot.frame)?.cgRect else {
            return nil
        }

        let overlaps = displays.map { display -> (display: SessionDisplayGeometry, area: CGFloat) in
            (display, intersectionArea(referenceRect, display.visibleFrame))
        }
        if let bestOverlap = overlaps.max(by: { $0.area < $1.area }), bestOverlap.area > 0 {
            return bestOverlap.display
        }

        let referenceCenter = CGPoint(x: referenceRect.midX, y: referenceRect.midY)
        return displays.min { lhs, rhs in
            let lhsDistance = distanceSquared(lhs.visibleFrame, referenceCenter)
            let rhsDistance = distanceSquared(rhs.visibleFrame, referenceCenter)
            return lhsDistance < rhsDistance
        }
    }

    private nonisolated static func remappedFrame(
        _ frame: CGRect,
        from sourceRect: CGRect,
        to targetRect: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        let source = sourceRect.standardized
        let target = targetRect.standardized
        guard source.width.isFinite,
              source.height.isFinite,
              source.width > 1,
              source.height > 1,
              target.width.isFinite,
              target.height.isFinite,
              target.width > 0,
              target.height > 0 else {
            return centeredFrame(frame, in: targetRect, minWidth: minWidth, minHeight: minHeight)
        }

        let relativeX = (frame.minX - source.minX) / source.width
        let relativeY = (frame.minY - source.minY) / source.height
        let relativeWidth = frame.width / source.width
        let relativeHeight = frame.height / source.height

        let remapped = CGRect(
            x: target.minX + (relativeX * target.width),
            y: target.minY + (relativeY * target.height),
            width: target.width * relativeWidth,
            height: target.height * relativeHeight
        )
        return clampFrame(remapped, within: target, minWidth: minWidth, minHeight: minHeight)
    }

    private nonisolated static func centeredFrame(
        _ frame: CGRect,
        in visibleFrame: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        let centered = CGRect(
            x: visibleFrame.midX - (frame.width / 2),
            y: visibleFrame.midY - (frame.height / 2),
            width: frame.width,
            height: frame.height
        )
        return clampFrame(centered, within: visibleFrame, minWidth: minWidth, minHeight: minHeight)
    }

    private nonisolated static func clampFrame(
        _ frame: CGRect,
        within visibleFrame: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        guard visibleFrame.width.isFinite,
              visibleFrame.height.isFinite,
              visibleFrame.width > 0,
              visibleFrame.height > 0 else {
            return frame
        }

        let maxWidth = max(visibleFrame.width, 1)
        let maxHeight = max(visibleFrame.height, 1)
        let widthFloor = min(minWidth, maxWidth)
        let heightFloor = min(minHeight, maxHeight)

        let width = min(max(frame.width, widthFloor), maxWidth)
        let height = min(max(frame.height, heightFloor), maxHeight)
        let maxX = visibleFrame.maxX - width
        let maxY = visibleFrame.maxY - height
        let x = min(max(frame.minX, visibleFrame.minX), maxX)
        let y = min(max(frame.minY, visibleFrame.minY), maxY)

        return CGRect(x: x, y: y, width: width, height: height)
    }

    private nonisolated static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        return max(0, intersection.width) * max(0, intersection.height)
    }

    private nonisolated static func distanceSquared(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        let dx = rect.midX - point.x
        let dy = rect.midY - point.y
        return (dx * dx) + (dy * dy)
    }

    private nonisolated static func shouldPreserveExactFrame(
        frame: CGRect,
        displaySnapshot: SessionDisplaySnapshot?,
        targetDisplay: SessionDisplayGeometry
    ) -> Bool {
        guard let displaySnapshot else { return false }
        if let stableID = displaySnapshot.stableID, !stableID.isEmpty {
            guard targetDisplay.stableID == stableID else { return false }
        } else {
            guard let snapshotDisplayID = displaySnapshot.displayID,
                  let targetDisplayID = targetDisplay.displayID,
                  snapshotDisplayID == targetDisplayID else {
                return false
            }
        }

        let visibleMatches = displaySnapshot.visibleFrame.map {
            rectApproximatelyEqual($0.cgRect, targetDisplay.visibleFrame)
        } ?? false
        let frameMatches = displaySnapshot.frame.map {
            rectApproximatelyEqual($0.cgRect, targetDisplay.frame)
        } ?? false
        guard visibleMatches || frameMatches else { return false }

        return frame.width.isFinite
            && frame.height.isFinite
            && frame.origin.x.isFinite
            && frame.origin.y.isFinite
    }

    private nonisolated static func rectApproximatelyEqual(
        _ lhs: CGRect,
        _ rhs: CGRect,
        tolerance: CGFloat = 1
    ) -> Bool {
        let lhsStd = lhs.standardized
        let rhsStd = rhs.standardized
        return abs(lhsStd.origin.x - rhsStd.origin.x) <= tolerance
            && abs(lhsStd.origin.y - rhsStd.origin.y) <= tolerance
            && abs(lhsStd.size.width - rhsStd.size.width) <= tolerance
            && abs(lhsStd.size.height - rhsStd.size.height) <= tolerance
    }

    func displaySnapshot(for window: NSWindow?) -> SessionDisplaySnapshot? {
        guard let window else { return nil }
        let screen = window.screen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(window.frame) })
        guard let screen else { return nil }

        return SessionDisplaySnapshot(
            displayID: screen.programaDisplayID,
            stableID: screen.programaStableDisplayID,
            frame: SessionRectSnapshot(screen.frame),
            visibleFrame: SessionRectSnapshot(screen.visibleFrame)
        )
    }

    private func installLifecycleSnapshotObserversIfNeeded() {
        guard appLifecycleCoordinator.claimSnapshotObserverInstallation() else { return }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let powerOffObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let token = MainActor.assumeIsolated { self?.appLifecycleCoordinator.transitionToken }
            Task { @MainActor [weak self] in
                guard let self, self.appLifecycleCoordinator.transitionToken == token else { return }
                self.appLifecycleCoordinator.beginPowerOff()
                SessionMachineryGate.isApplicationTerminating = true
                // `willPowerOff` can still be cancelled. Only applicationWillTerminate may
                // label a snapshot as a clean shutdown.
                self.saveSessionSnapshot(includeScrollback: true, removeWhenEmpty: false)
            }
        }
        lifecycleSnapshotObservers.append(powerOffObserver)

        let sessionResignObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let token = MainActor.assumeIsolated { self?.appLifecycleCoordinator.transitionToken }
            Task { @MainActor [weak self] in
                guard let self, self.appLifecycleCoordinator.transitionToken == token else { return }
                if self.isTerminatingApp {
                    self.saveSessionSnapshot(includeScrollback: true, removeWhenEmpty: false)
                } else {
                    self.saveSessionSnapshot(includeScrollback: false)
                }
            }
        }
        lifecycleSnapshotObservers.append(sessionResignObserver)

        let willSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            dilog("wake.lifecycle", "willSleep")
        }
        lifecycleSnapshotObservers.append(willSleepObserver)

        let didWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemDidWake()
            }
        }
        lifecycleSnapshotObservers.append(didWakeObserver)
    }

    /// Runs everything that must be re-asserted after the Mac wakes from sleep.
    /// See `SessionEscrow.swift`'s `serve` death-detection loop for the
    /// failure this guards against: if the escrow holder measured heartbeat
    /// staleness with wall-clock time, any sleep longer than
    /// `SessionEscrowPolicy.heartbeatStaleAfter` (6s) would make it declare
    /// every escrowed PTY dead the instant the app woke and start reading
    /// from them concurrently with the still-alive app, corrupting terminal
    /// output until force-quit. Staleness is mach-uptime based (pauses across
    /// sleep); this handler also refreshes the escrow connection and renderer
    /// state on every wake as defense in depth, and records the wake in the
    /// always-on diagnostics log.
    private func handleSystemDidWake() {
        dilog("wake.lifecycle", "didWake")
        restartSocketListenerIfDead(source: "workspace.didWake")
        SessionEscrowClient.shared.notifySystemDidWake()
        RendererRealizationController.shared.scheduleImmediatePass()
    }

    func socketListenerConfigurationIfEnabled() -> (mode: SocketControlMode, path: String)? {
        let raw = UserDefaults.standard.string(forKey: SocketControlSettings.appStorageKey)
            ?? SocketControlSettings.defaultMode.rawValue
        let userMode = SocketControlSettings.migrateMode(raw)
        let mode = SocketControlSettings.effectiveMode(userMode: userMode)
        guard mode != .off else { return nil }
        if mode == .password {
            SocketControlPasswordStore.ensurePasswordIfNeeded()
        }
        return (mode: mode, path: SocketControlSettings.socketPath())
    }

    /// Restarts the listener only when it is not serving. A restart drops every connected
    /// client, so a listener that survived the wake is left alone; a stale accept loop, a
    /// missing or replaced socket file, or a refused connection all count as dead.
    func restartSocketListenerIfDead(source: String) {
        guard let config = socketListenerConfigurationIfEnabled() else { return }
        let expectedPath = TerminalController.shared.activeSocketPath(preferredPath: config.path)
        let health = TerminalController.shared.socketListenerHealth(expectedSocketPath: expectedPath)
        guard health.isHealthy else {
            dilog("wake.lifecycle", "socket unhealthy signals=\(health.failureSignals.joined(separator: ",")); restarting")
            restartSocketListenerIfEnabled(source: source)
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Two tries: a listener still waking up can miss the first 0.5 s window.
            let reachable = SocketConnectProbe.canConnect(at: expectedPath, timeout: 0.5)
                || SocketConnectProbe.canConnect(at: expectedPath, timeout: 0.5)
            guard !reachable else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    dilog("wake.lifecycle", "socket connect probe failed; restarting")
                    self?.restartSocketListenerIfEnabled(source: source)
                }
            }
        }
    }

    func restartSocketListenerIfEnabled(source: String) {
        // The active window's manager can be nil (no key main window at wake); any live one serves.
        guard let tabManager = tabManager ?? TerminalController.shared.tabManager ?? mainWindowContexts.values.first?.tabManager,
              let config = socketListenerConfigurationIfEnabled() else { return }
        let restartPath = TerminalController.shared.activeSocketPath(preferredPath: config.path)
        TerminalController.shared.stop()
        TerminalController.shared.start(tabManager: tabManager, socketPath: restartPath, accessMode: config.mode)
    }

    private func disableSuddenTerminationIfNeeded() {
        guard appLifecycleCoordinator.claimSuddenTerminationDisable() else { return }
        ProcessInfo.processInfo.disableSuddenTermination()
    }

    private func enableSuddenTerminationIfNeeded() {
        guard appLifecycleCoordinator.claimSuddenTerminationEnable() else { return }
        ProcessInfo.processInfo.enableSuddenTermination()
    }

    struct MainWindowSummary {
        let windowId: UUID
        let isKeyWindow: Bool
        let isVisible: Bool
        let workspaceCount: Int
        let selectedWorkspaceId: UUID?
    }

    struct WindowMoveTarget: Identifiable {
        let windowId: UUID
        let label: String
        let isCurrentWindow: Bool

        var id: UUID { windowId }
    }

    struct WorkspaceMoveTarget: Identifiable {
        let windowId: UUID
        let workspaceId: UUID
        let windowLabel: String
        let workspaceTitle: String
        let tabManager: TabManager
        let isCurrentWindow: Bool

        var id: String { "\(windowId.uuidString):\(workspaceId.uuidString)" }
        var label: String {
            isCurrentWindow ? workspaceTitle : "\(workspaceTitle) (\(windowLabel))"
        }
    }

    func listMainWindowSummaries() -> [MainWindowSummary] {
        let contexts = Array(mainWindowContexts.values)
        return contexts.map { ctx in
            let window = ctx.window ?? windowForMainWindowId(ctx.windowId)
            return MainWindowSummary(
                windowId: ctx.windowId,
                isKeyWindow: window?.isKeyWindow ?? false,
                isVisible: window?.isVisible ?? false,
                workspaceCount: ctx.tabManager.tabs.count,
                selectedWorkspaceId: ctx.tabManager.selectedTabId
            )
        }
    }

    func windowMoveTargets(referenceWindowId: UUID?) -> [WindowMoveTarget] {
        let orderedSummaries = orderedMainWindowSummaries(referenceWindowId: referenceWindowId)
        let labels = windowLabelsById(orderedSummaries: orderedSummaries, referenceWindowId: referenceWindowId)
        return orderedSummaries.compactMap { summary in
            guard tabManagerFor(windowId: summary.windowId) != nil else { return nil }
            let label = labels[summary.windowId] ?? "Window"
            return WindowMoveTarget(
                windowId: summary.windowId,
                label: label,
                isCurrentWindow: summary.windowId == referenceWindowId
            )
        }
    }

    func workspaceMoveTargets(excludingWorkspaceId: UUID? = nil, referenceWindowId: UUID?) -> [WorkspaceMoveTarget] {
        let orderedSummaries = orderedMainWindowSummaries(referenceWindowId: referenceWindowId)
        let labels = windowLabelsById(orderedSummaries: orderedSummaries, referenceWindowId: referenceWindowId)

        var targets: [WorkspaceMoveTarget] = []
        targets.reserveCapacity(orderedSummaries.reduce(0) { partial, summary in
            partial + summary.workspaceCount
        })

        for summary in orderedSummaries {
            guard let manager = tabManagerFor(windowId: summary.windowId) else { continue }
            let windowLabel = labels[summary.windowId] ?? "Window"
            let isCurrentWindow = summary.windowId == referenceWindowId
            for workspace in manager.tabs {
                if workspace.id == excludingWorkspaceId {
                    continue
                }
                targets.append(
                    WorkspaceMoveTarget(
                        windowId: summary.windowId,
                        workspaceId: workspace.id,
                        windowLabel: windowLabel,
                        workspaceTitle: workspaceDisplayName(workspace),
                        tabManager: manager,
                        isCurrentWindow: isCurrentWindow
                    )
                )
            }
        }

        return targets
    }

    @discardableResult
    func moveWorkspaceToWindow(workspaceId: UUID, windowId: UUID, focus: Bool = true) -> Bool {
        guard let sourceManager = tabManagerFor(tabId: workspaceId),
              let destinationManager = tabManagerFor(windowId: windowId) else {
            return false
        }

        if sourceManager === destinationManager {
            if focus {
                destinationManager.focusTab(workspaceId, suppressFlash: true)
                _ = focusMainWindow(windowId: windowId)
                TerminalController.shared.setActiveTabManager(destinationManager)
            }
            return true
        }

        guard let workspace = sourceManager.detachWorkspace(tabId: workspaceId) else { return false }
        destinationManager.attachWorkspace(workspace, select: focus)

        if focus {
            _ = focusMainWindow(windowId: windowId)
            TerminalController.shared.setActiveTabManager(destinationManager)
        }
        return true
    }

    @discardableResult
    func moveWorkspaceToNewWindow(workspaceId: UUID, focus: Bool = true) -> UUID? {
        let windowId = createMainWindow()
        guard let destinationManager = tabManagerFor(windowId: windowId) else { return nil }
        let bootstrapWorkspaceId = destinationManager.tabs.first?.id

        guard moveWorkspaceToWindow(workspaceId: workspaceId, windowId: windowId, focus: focus) else {
            _ = closeMainWindow(windowId: windowId)
            return nil
        }

        // Remove the bootstrap workspace from the new window once the moved workspace arrives.
        if let bootstrapWorkspaceId,
           bootstrapWorkspaceId != workspaceId,
           let bootstrapWorkspace = destinationManager.tabs.first(where: { $0.id == bootstrapWorkspaceId }),
           destinationManager.tabs.count > 1 {
            destinationManager.closeWorkspace(bootstrapWorkspace)
        }
        return windowId
    }

    func locateBonsplitSurface(tabId: UUID) -> (windowId: UUID, workspaceId: UUID, panelId: UUID, tabManager: TabManager)? {
        let bonsplitTabId = TabID(uuid: tabId)
        for context in mainWindowContexts.values {
            for workspace in context.tabManager.tabs {
                if let panelId = workspace.panelIdFromSurfaceId(bonsplitTabId) {
                    return (context.windowId, workspace.id, panelId, context.tabManager)
                }
            }
        }
        return nil
    }

    @discardableResult
    func moveSurface(
        panelId: UUID,
        toWorkspace targetWorkspaceId: UUID,
        targetPane: PaneID? = nil,
        targetIndex: Int? = nil,
        splitTarget: (orientation: SplitOrientation, insertFirst: Bool)? = nil,
        focus: Bool = true,
        focusWindow: Bool = true
    ) -> Bool {
#if DEBUG
        let moveStart = ProcessInfo.processInfo.systemUptime
        let splitLabel = splitTarget.map { split in
            "\(split.orientation.rawValue):\(split.insertFirst ? 1 : 0)"
        } ?? "none"
        func elapsedMs(since start: TimeInterval) -> String {
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            return String(format: "%.2f", ms)
        }
        dlog(
            "surface.move.begin panel=\(panelId.uuidString.prefix(5)) targetWs=\(targetWorkspaceId.uuidString.prefix(5)) " +
            "targetPane=\(targetPane?.id.uuidString.prefix(5) ?? "auto") targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
            "split=\(splitLabel) focus=\(focus ? 1 : 0) focusWindow=\(focusWindow ? 1 : 0)"
        )
#endif
        guard let source = locateSurface(surfaceId: panelId) else {
#if DEBUG
            dlog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sourcePanelNotFound elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let sourceWorkspace = source.tabManager.tabs.first(where: { $0.id == source.workspaceId }) else {
#if DEBUG
            dlog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sourceWorkspaceMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let destinationManager = tabManagerFor(tabId: targetWorkspaceId) else {
#if DEBUG
            dlog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=destinationManagerMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let destinationWorkspace = destinationManager.tabs.first(where: { $0.id == targetWorkspaceId }) else {
#if DEBUG
            dlog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=destinationWorkspaceMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
#if DEBUG
        dlog(
            "surface.move.route panel=\(panelId.uuidString.prefix(5)) sourceWs=\(sourceWorkspace.id.uuidString.prefix(5)) " +
            "sourceWin=\(source.windowId.uuidString.prefix(5)) destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) " +
            "sameWorkspace=\(destinationWorkspace.id == sourceWorkspace.id ? 1 : 0)"
        )
#endif

        let resolvedTargetPane = targetPane.flatMap { pane in
            destinationWorkspace.bonsplitController.allPaneIds.first(where: { $0 == pane })
        } ?? destinationWorkspace.bonsplitController.focusedPaneId
            ?? destinationWorkspace.bonsplitController.allPaneIds.first

        guard let resolvedTargetPane else {
#if DEBUG
            dlog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=targetPaneMissing " +
                "destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }

        if destinationWorkspace.id == sourceWorkspace.id {
            if let splitTarget {
                guard let sourceTabId = sourceWorkspace.surfaceIdFromPanelId(panelId),
                      sourceWorkspace.bonsplitController.splitPane(
                        resolvedTargetPane,
                        orientation: splitTarget.orientation,
                        movingTab: sourceTabId,
                        insertFirst: splitTarget.insertFirst
                      ) != nil else {
#if DEBUG
                    dlog(
                        "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sameWorkspaceSplitFailed " +
                        "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) split=\(splitLabel) " +
                        "elapsedMs=\(elapsedMs(since: moveStart))"
                    )
#endif
                    return false
                }
                if focus {
                    source.tabManager.focusTab(sourceWorkspace.id, surfaceId: panelId, suppressFlash: true)
                }
#if DEBUG
                dlog(
                    "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=sameWorkspaceSplit moved=1 " +
                    "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) elapsedMs=\(elapsedMs(since: moveStart))"
                )
#endif
                return true
            }

            let moved = sourceWorkspace.moveSurface(
                panelId: panelId,
                toPane: resolvedTargetPane,
                atIndex: targetIndex,
                focus: focus
            )
#if DEBUG
            dlog(
                "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=sameWorkspaceMove moved=\(moved ? 1 : 0) " +
                "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
                "elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return moved
        }

        let sourcePane = sourceWorkspace.paneId(forPanelId: panelId)
        let sourceIndex = sourceWorkspace.indexInPane(forPanelId: panelId)
#if DEBUG
        let detachStart = ProcessInfo.processInfo.systemUptime
#endif

        guard let detached = sourceWorkspace.detachSurface(panelId: panelId) else {
#if DEBUG
            dlog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=detachFailed " +
                "elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }
#if DEBUG
        let detachMs = elapsedMs(since: detachStart)
        let attachStart = ProcessInfo.processInfo.systemUptime
#endif
        let rollbackTarget = detachedSurfaceAttachmentTarget(
            workspace: sourceWorkspace,
            pane: sourcePane,
            index: sourceIndex,
            focus: focus
        )
        let attachmentResult = detached.resolve(
            primary: Workspace.DetachedSurfaceAttachmentTarget(
                workspace: destinationWorkspace,
                paneId: resolvedTargetPane,
                index: targetIndex,
                focus: focus
            ),
            rollback: rollbackTarget
        )
        guard case .attachedPrimary = attachmentResult else {
#if DEBUG
            dlog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=attachFailed " +
                "detachMs=\(detachMs) elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }
#if DEBUG
        let attachMs = elapsedMs(since: attachStart)
        var splitMs = "0.00"
#endif

        if let splitTarget {
#if DEBUG
            let splitStart = ProcessInfo.processInfo.systemUptime
#endif
            guard let movedTabId = destinationWorkspace.surfaceIdFromPanelId(panelId),
                  destinationWorkspace.bonsplitController.splitPane(
                    resolvedTargetPane,
                    orientation: splitTarget.orientation,
                    movingTab: movedTabId,
                    insertFirst: splitTarget.insertFirst
                ) != nil else {
                if let detachedFromDestination = destinationWorkspace.detachSurface(panelId: panelId) {
                    if let sourceTarget = detachedSurfaceAttachmentTarget(
                        workspace: sourceWorkspace,
                        pane: sourcePane,
                        index: sourceIndex,
                        focus: focus
                    ) {
                        _ = detachedFromDestination.resolve(primary: sourceTarget, rollback: nil)
                    } else {
                        detachedFromDestination.finalizePermanently()
                    }
                }
#if DEBUG
                dlog(
                    "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=postAttachSplitFailed " +
                    "detachMs=\(detachMs) attachMs=\(attachMs) elapsedMs=\(elapsedMs(since: moveStart))"
                )
#endif
                return false
            }
#if DEBUG
            splitMs = elapsedMs(since: splitStart)
#endif
        }

#if DEBUG
        let cleanupStart = ProcessInfo.processInfo.systemUptime
#endif
        cleanupEmptySourceWorkspaceAfterSurfaceMove(
            sourceWorkspace: sourceWorkspace,
            sourceManager: source.tabManager,
            sourceWindowId: source.windowId
        )
#if DEBUG
        let cleanupMs = elapsedMs(since: cleanupStart)
        let focusStart = ProcessInfo.processInfo.systemUptime
#endif

        if focus {
            let destinationWindowId = focusWindow ? windowId(for: destinationManager) : nil
            if let destinationWindowId {
                _ = focusMainWindow(windowId: destinationWindowId)
            }
            destinationManager.focusTab(targetWorkspaceId, surfaceId: panelId, suppressFlash: true)
            if let destinationWindowId {
                reassertCrossWindowSurfaceMoveFocusIfNeeded(
                    destinationWindowId: destinationWindowId,
                    sourceWindowId: source.windowId,
                    destinationWorkspaceId: targetWorkspaceId,
                    destinationPanelId: panelId,
                    destinationManager: destinationManager
                )
            }
        }
#if DEBUG
        let focusMs = elapsedMs(since: focusStart)
        dlog(
            "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=crossWorkspace moved=1 " +
            "sourceWs=\(sourceWorkspace.id.uuidString.prefix(5)) destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) " +
            "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
            "split=\(splitLabel) detachMs=\(detachMs) attachMs=\(attachMs) splitMs=\(splitMs) " +
            "cleanupMs=\(cleanupMs) focusMs=\(focusMs) elapsedMs=\(elapsedMs(since: moveStart))"
        )
#endif

        return true
    }

    @discardableResult
    func moveBonsplitTab(
        tabId: UUID,
        toWorkspace targetWorkspaceId: UUID,
        targetPane: PaneID? = nil,
        targetIndex: Int? = nil,
        splitTarget: (orientation: SplitOrientation, insertFirst: Bool)? = nil,
        focus: Bool = true,
        focusWindow: Bool = true
    ) -> Bool {
#if DEBUG
        let moveStart = ProcessInfo.processInfo.systemUptime
        func elapsedMs(since start: TimeInterval) -> String {
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            return String(format: "%.2f", ms)
        }
        dlog(
            "surface.moveBonsplit.begin tab=\(tabId.uuidString.prefix(5)) targetWs=\(targetWorkspaceId.uuidString.prefix(5)) " +
            "targetPane=\(targetPane?.id.uuidString.prefix(5) ?? "auto") targetIndex=\(targetIndex.map(String.init) ?? "nil")"
        )
#endif
        guard let located = locateBonsplitSurface(tabId: tabId) else {
#if DEBUG
            dlog(
                "surface.moveBonsplit.fail tab=\(tabId.uuidString.prefix(5)) reason=tabNotFound " +
                "targetWs=\(targetWorkspaceId.uuidString.prefix(5)) elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }
#if DEBUG
        dlog(
            "surface.moveBonsplit.located tab=\(tabId.uuidString.prefix(5)) panel=\(located.panelId.uuidString.prefix(5)) " +
            "sourceWs=\(located.workspaceId.uuidString.prefix(5)) sourceWin=\(located.windowId.uuidString.prefix(5))"
        )
#endif
        let moved = moveSurface(
            panelId: located.panelId,
            toWorkspace: targetWorkspaceId,
            targetPane: targetPane,
            targetIndex: targetIndex,
            splitTarget: splitTarget,
            focus: focus,
            focusWindow: focusWindow
        )
#if DEBUG
        dlog(
            "surface.moveBonsplit.end tab=\(tabId.uuidString.prefix(5)) panel=\(located.panelId.uuidString.prefix(5)) " +
            "moved=\(moved ? 1 : 0) elapsedMs=\(elapsedMs(since: moveStart))"
        )
#endif
        return moved
    }

    func tabManagerFor(windowId: UUID) -> TabManager? {
        mainWindowContexts.values.first(where: { $0.windowId == windowId })?.tabManager
    }

    func windowId(for tabManager: TabManager) -> UUID? {
        mainWindowContexts.values.first(where: { $0.tabManager === tabManager })?.windowId
    }

    func mainWindow(for windowId: UUID) -> NSWindow? {
        windowForMainWindowId(windowId)
    }

    func mainWindowContainingWorkspace(_ workspaceId: UUID) -> NSWindow? {
        for context in mainWindowContexts.values where context.tabManager.tabs.contains(where: { $0.id == workspaceId }) {
            if let window = context.window ?? windowForMainWindowId(context.windowId) {
                return window
            }
        }
        return nil
    }

    func scriptableMainWindows() -> [ScriptableMainWindowState] {
        var results: [ScriptableMainWindowState] = []
        var seen: Set<UUID> = []

        for window in NSApp.orderedWindows {
            guard let context = contextForMainTerminalWindow(window, reindex: false) else { continue }
            guard seen.insert(context.windowId).inserted else { continue }
            results.append(
                ScriptableMainWindowState(
                    windowId: context.windowId,
                    tabManager: context.tabManager,
                    window: context.window ?? windowForMainWindowId(context.windowId)
                )
            )
        }

        let remaining = mainWindowContexts.values
            .sorted { $0.windowId.uuidString < $1.windowId.uuidString }
            .filter { seen.insert($0.windowId).inserted }

        for context in remaining {
            results.append(
                ScriptableMainWindowState(
                    windowId: context.windowId,
                    tabManager: context.tabManager,
                    window: context.window ?? windowForMainWindowId(context.windowId)
                )
            )
        }

        return results
    }

    func scriptableMainWindow(windowId: UUID) -> ScriptableMainWindowState? {
        guard let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }) else {
            return nil
        }
        return ScriptableMainWindowState(
            windowId: context.windowId,
            tabManager: context.tabManager,
            window: context.window ?? windowForMainWindowId(context.windowId)
        )
    }

    @discardableResult
    func addWorkspace(windowId: UUID, workingDirectory: String? = nil, bringToFront shouldBringToFront: Bool = false) -> UUID? {
        guard let state = scriptableMainWindow(windowId: windowId) else { return nil }
        if shouldBringToFront, let window = state.window {
            setActiveMainWindow(window)
            bringToFront(window)
        }
        let workspace = state.tabManager.addWorkspace(
            workingDirectory: workingDirectory,
            select: shouldBringToFront
        )
        return workspace.id
    }

    func teardownCommandPaletteState(for windowId: UUID) {
        CommandPaletteController.windowLifecycle.teardown(windowId: windowId)
    }

    func markCommandPaletteOpenRequested(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        CommandPaletteController.windowLifecycle.markOpenRequested(
            windowId: windowId,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    private func postCommandPaletteRequest(
        name: Notification.Name,
        preferredWindow: NSWindow?,
        source: String
    ) {
        let targetWindow = preferredWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        markCommandPaletteOpenRequested(for: targetWindow)
        NotificationCenter.default.post(name: name, object: targetWindow)
#if DEBUG
        dlog(
            "shortcut.palette.request source=\(source) " +
            "target={\(debugWindowToken(targetWindow))}"
        )
#endif
    }

    func requestCommandPaletteCommands(preferredWindow: NSWindow? = nil, source: String = "api.commandPalette") {
        postCommandPaletteRequest(
            name: .commandPaletteRequested,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    func requestCommandPaletteSwitcher(preferredWindow: NSWindow? = nil, source: String = "api.commandPaletteSwitcher") {
        postCommandPaletteRequest(
            name: .commandPaletteSwitcherRequested,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    func requestCommandPaletteRenameTab(preferredWindow: NSWindow? = nil, source: String = "api.commandPaletteRenameTab") {
        postCommandPaletteRequest(
            name: .commandPaletteRenameTabRequested,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    func requestCommandPaletteRenameWorkspace(
        preferredWindow: NSWindow? = nil,
        source: String = "api.commandPaletteRenameWorkspace"
    ) {
        postCommandPaletteRequest(
            name: .commandPaletteRenameWorkspaceRequested,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    func requestCommandPaletteEditWorkspaceDescription(
        preferredWindow: NSWindow? = nil,
        source: String = "api.commandPaletteEditWorkspaceDescription"
    ) {
        postCommandPaletteRequest(
            name: .commandPaletteEditWorkspaceDescriptionRequested,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    private func clearCommandPalettePendingOpen(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        CommandPaletteController.windowLifecycle.clearPendingOpen(windowId: windowId)
    }

    private func pruneExpiredCommandPalettePendingOpenStates(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        CommandPaletteController.windowLifecycle.pruneExpiredPendingOpen(
            now: now,
            maximumAge: Self.commandPalettePendingOpenMaxAge
        )
    }

    private func isCommandPalettePendingOpen(for window: NSWindow) -> Bool {
        guard let windowId = mainWindowId(for: window) else { return false }
        return CommandPaletteController.windowLifecycle.isPendingOpen(
            windowId: windowId,
            now: ProcessInfo.processInfo.systemUptime,
            maximumAge: Self.commandPalettePendingOpenMaxAge
        )
    }

    private func beginCommandPaletteEscapeSuppression(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        CommandPaletteController.windowLifecycle.beginEscapeSuppression(
            windowId: windowId,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    private func endCommandPaletteEscapeSuppression(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        CommandPaletteController.windowLifecycle.endEscapeSuppression(windowId: windowId)
    }

    private func shouldConsumeSuppressedEscape(window: NSWindow?) -> Bool {
        guard let window, let windowId = mainWindowId(for: window) else { return false }
        return CommandPaletteController.windowLifecycle.shouldConsumeSuppressedEscape(
            windowId: windowId,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    private func recentCommandPaletteRequestAge(for window: NSWindow?) -> TimeInterval? {
        guard let window,
              let windowId = mainWindowId(for: window) else {
            return nil
        }
        return CommandPaletteController.windowLifecycle.recentRequestAge(
            windowId: windowId,
            now: ProcessInfo.processInfo.systemUptime,
            maximumAge: Self.commandPalettePendingOpenMaxAge,
            graceInterval: Self.commandPaletteRequestGraceInterval
        )
    }

    private func escapeSuppressionWindow(for event: NSEvent) -> NSWindow? {
        commandPaletteWindowForShortcutEvent(event) ?? event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
    }

    @discardableResult
    func clearEscapeSuppressionForKeyUp(event: NSEvent, consumeIfSuppressed: Bool = false) -> Bool {
        guard event.type == .keyUp, event.keyCode == 53 else { return false }
        let suppressionWindow = escapeSuppressionWindow(for: event)
        let didConsume = consumeIfSuppressed && shouldConsumeSuppressedEscape(window: suppressionWindow)
        if let window = suppressionWindow {
            endCommandPaletteEscapeSuppression(for: window)
#if DEBUG
            dlog(
                "shortcut.escape suppressionClear target={\(debugWindowToken(window))} " +
                "keyUpConsumed=\(didConsume ? 1 : 0)"
            )
#endif
            return didConsume
        }
        CommandPaletteController.windowLifecycle.clearAllEscapeSuppression()
#if DEBUG
        dlog("shortcut.escape suppressionClear target={nil} clearedAll=1 keyUpConsumed=\(didConsume ? 1 : 0)")
#endif
        return didConsume
    }

    func setCommandPaletteVisible(_ visible: Bool, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        let wasVisible = CommandPaletteController.windowLifecycle.setVisible(visible, windowId: windowId)
#if DEBUG
        if !visible,
           !wasVisible,
           CommandPaletteController.windowLifecycle.isPendingOpen(
               windowId: windowId,
               now: ProcessInfo.processInfo.systemUptime,
               maximumAge: Self.commandPalettePendingOpenMaxAge
           ) {
            dlog(
                "palette.visibility.retainPending " +
                "window={\(debugWindowToken(window))} visible=0 wasVisible=0 pending=1"
            )
        }
#endif
    }

    func isCommandPaletteVisible(windowId: UUID) -> Bool {
        CommandPaletteController.windowLifecycle.isVisible(windowId: windowId)
    }

    func setCommandPaletteSelectionIndex(_ index: Int, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        CommandPaletteController.windowLifecycle.setSelectionIndex(index, windowId: windowId)
    }

    func commandPaletteSelectionIndex(windowId: UUID) -> Int {
        CommandPaletteController.windowLifecycle.selectionIndex(windowId: windowId)
    }

    func setCommandPaletteSnapshot(_ snapshot: CommandPaletteDebugSnapshot, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        CommandPaletteController.windowLifecycle.setSnapshot(snapshot, windowId: windowId)
    }

    func commandPaletteSnapshot(windowId: UUID) -> CommandPaletteDebugSnapshot {
        CommandPaletteController.windowLifecycle.snapshot(windowId: windowId)
    }

    func isCommandPaletteVisible(for window: NSWindow) -> Bool {
        guard let windowId = mainWindowId(for: window) else { return false }
        return CommandPaletteController.windowLifecycle.isVisible(windowId: windowId)
    }

    func shouldBlockFirstResponderChangeWhileCommandPaletteVisible(
        window: NSWindow,
        responder: NSResponder?
    ) -> Bool {
        guard isCommandPaletteVisible(for: window) else { return false }
        guard let responder else { return false }
        guard !isCommandPaletteResponder(responder) else { return false }
        return isCommandPaletteFocusStealingTerminalResponder(responder)
    }

    private func isCommandPaletteResponder(_ responder: NSResponder) -> Bool {
        if let textView = responder as? NSTextView, textView.isFieldEditor {
            if let delegateView = textView.delegate as? NSView {
                return isInsideCommandPaletteOverlay(delegateView)
            }
            // SwiftUI can attach a non-view delegate to TextField editors.
            // When command palette is visible, its search/rename editor is the
            // only expected field editor inside the main window.
            return true
        }
        if let view = responder as? NSView {
            return isInsideCommandPaletteOverlay(view)
        }
        return false
    }

    private func isInsideCommandPaletteOverlay(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate.identifier == commandPaletteOverlayContainerIdentifier {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private func keyRoutingOwnerView(for responder: NSResponder?) -> NSView? {
        guard let responder else { return nil }
        if let editor = responder as? NSTextView,
           editor.isFieldEditor {
            return programaFieldEditorOwnerView(editor) ?? editor
        }
        return responder as? NSView
    }

    private func responderHasViableKeyRoutingOwner(
        _ responder: NSResponder,
        in window: NSWindow
    ) -> Bool {
        if let ghosttyView = programaOwningGhosttyView(for: responder) {
            if ghosttyView.window !== window {
                return false
            }
            if ghosttyView.isHiddenOrHasHiddenAncestor {
                return false
            }
            return ghosttyView === window.contentView || ghosttyView.superview != nil
        }

        guard let ownerView = keyRoutingOwnerView(for: responder) else {
            return false
        }

        if ownerView.window !== window {
            return false
        }

        if ownerView.isHiddenOrHasHiddenAncestor {
            return false
        }

        if ownerView !== window.contentView, ownerView.superview == nil {
            return false
        }

        return true
    }

    private func responderNeedsFocusedTerminalKeyRepair(
        _ responder: NSResponder?,
        in window: NSWindow,
        hostedView: GhosttySurfaceScrollView
    ) -> Bool {
        guard let responder else { return true }
        if responder is NSWindow { return true }
        // The notifications popover's content lives in the popover's window but is this
        // window's first responder while the popover is open.
        if notificationsPopoverController.holdsKeyboardFocus(responder) { return false }
        guard responderHasViableKeyRoutingOwner(responder, in: window) else {
            return true
        }
        if hostedView.responderMatchesPreferredKeyboardFocus(responder) {
            return false
        }
        // An editable text input (for example the review composer in a split) holds the
        // caret; repairing here would send its keystrokes to the terminal.
        if let textView = responder as? NSTextView, textView.isEditable {
            return false
        }
        if let textField = responder as? NSTextField, textField.isEditable {
            return false
        }
        return true
    }

    func repairFocusedTerminalKeyboardRoutingIfNeeded(
        window: NSWindow,
        event: NSEvent
    ) {
        guard event.type == .keyDown else { return }
        let normalizedFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !normalizedFlags.contains(.command) else { return }
        guard isMainTerminalWindow(window) else { return }
        guard window.attachedSheet == nil else { return }
        guard !isCommandPaletteEffectivelyVisible(for: window) else { return }
        guard let context = contextForMainWindow(window) ?? contextForMainTerminalWindow(window),
              let workspace = context.tabManager.selectedWorkspace,
              let panelId = workspace.focusedPanelId,
              let terminalPanel = workspace.terminalPanel(for: panelId) else {
            return
        }
        guard responderNeedsFocusedTerminalKeyRepair(
            window.firstResponder,
            in: window,
            hostedView: terminalPanel.hostedView
        ) else { return }

#if DEBUG
        let before = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let target = terminalPanel.hostedView.preferredPanelFocusIntentForActivation()
        dlog(
            "focus.keyRepair attempt window=\(ObjectIdentifier(window)) " +
            "workspace=\(String(workspace.id.uuidString.prefix(5))) " +
            "panel=\(String(panelId.uuidString.prefix(5))) " +
            "target=\(target == .findField ? "searchField" : "surface") " +
            "fr=\(before) keyCode=\(event.keyCode) mods=\(event.modifierFlags.rawValue)"
        )
#endif

        terminalPanel.hostedView.ensureFocus(for: workspace.id, surfaceId: panelId)

#if DEBUG
        let after = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "focus.keyRepair result window=\(ObjectIdentifier(window)) " +
            "panel=\(String(panelId.uuidString.prefix(5))) " +
            "isSurfaceResponder=\(terminalPanel.hostedView.isSurfaceViewFirstResponder() ? 1 : 0) " +
            "fr=\(after)"
        )
#endif
    }

    func locateSurface(surfaceId: UUID) -> (windowId: UUID, workspaceId: UUID, tabManager: TabManager)? {
        for ctx in mainWindowContexts.values {
            for ws in ctx.tabManager.tabs {
                if ws.panels[surfaceId] != nil {
                    return (ctx.windowId, ws.id, ctx.tabManager)
                }
            }
        }
        return nil
    }

    /// Resolve the workspace that currently owns a panel/surface ID.
    /// Prefer the provided workspace when available, then fall back to global lookup.
    func workspaceContainingPanel(
        panelId: UUID,
        preferredWorkspaceId: UUID? = nil
    ) -> (workspace: Workspace, tabManager: TabManager)? {
        if let preferredWorkspaceId,
           let manager = tabManagerFor(tabId: preferredWorkspaceId),
           let workspace = manager.tabs.first(where: { $0.id == preferredWorkspaceId }),
           workspace.panels[panelId] != nil {
            return (workspace, manager)
        }

        if let located = locateSurface(surfaceId: panelId),
           let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
           workspace.panels[panelId] != nil {
            return (workspace, located.tabManager)
        }

        if let preferredWorkspaceId,
           let manager = tabManagerFor(tabId: preferredWorkspaceId) ?? tabManager,
           let workspace = manager.tabs.first(where: { $0.id == preferredWorkspaceId }),
           workspace.panels[panelId] != nil {
            return (workspace, manager)
        }

        if let manager = tabManager,
           let workspace = manager.tabs.first(where: { $0.panels[panelId] != nil }) {
            return (workspace, manager)
        }

        return nil
    }

    func refreshTerminalSurfacesAfterGhosttyConfigReload(source: String) {
        var refreshedCount = 0
        let appAppearance = NSApp?.effectiveAppearance
        forEachTerminalPanel { terminalPanel in
            terminalPanel.hostedView.reconcileGeometryNow()
            terminalPanel.hostedView.refreshHostBackgroundAfterGhosttyConfigReload()
            terminalPanel.hostedView.applySurfaceColorScheme(force: true, appearanceOverride: appAppearance)
            terminalPanel.surface.forceRefresh(reason: "appDelegate.refreshAfterGhosttyConfigReload")
            refreshedCount += 1
        }
#if DEBUG
        dlog("reload.config.surfaceRefresh source=\(source) count=\(refreshedCount)")
#endif
    }

    private func forEachTerminalPanel(_ body: (TerminalPanel) -> Void) {
        var seenManagers: Set<ObjectIdentifier> = []

        func visitManager(_ manager: TabManager?) {
            guard let manager else { return }
            let managerId = ObjectIdentifier(manager)
            guard seenManagers.insert(managerId).inserted else { return }
            for workspace in manager.tabs {
                for panel in workspace.panels.values {
                    guard let terminalPanel = panel as? TerminalPanel else { continue }
                    body(terminalPanel)
                }
            }
        }

        visitManager(tabManager)
        for context in mainWindowContexts.values {
            visitManager(context.tabManager)
        }
    }

    func focusMainWindow(windowId: UUID) -> Bool {
        guard let window = windowForMainWindowId(windowId) else { return false }
        if TerminalController.shouldSuppressSocketCommandActivation(),
           !TerminalController.socketCommandAllowsInAppFocusMutations() {
            setActiveMainWindow(window)
            return true
        }
        bringToFront(window)
        return true
    }

    func closeMainWindow(windowId: UUID) -> Bool {
        guard let window = windowForMainWindowId(windowId) else { return false }
        disposeMainWindow(window)
        return true
    }

    /// Closing a main window frees it: its workspaces and sessions end with it.
    func disposeMainWindow(_ window: NSWindow) {
#if DEBUG
        traceWindowLifecycle("dispose")
#endif
        window.close()
    }

    private func orderedMainWindowSummaries(referenceWindowId: UUID?) -> [MainWindowSummary] {
        let summaries = listMainWindowSummaries()
        return summaries.sorted { lhs, rhs in
            let lhsIsReference = lhs.windowId == referenceWindowId
            let rhsIsReference = rhs.windowId == referenceWindowId
            if lhsIsReference != rhsIsReference { return lhsIsReference }
            if lhs.isKeyWindow != rhs.isKeyWindow { return lhs.isKeyWindow }
            if lhs.isVisible != rhs.isVisible { return lhs.isVisible }
            return lhs.windowId.uuidString < rhs.windowId.uuidString
        }
    }

    private func windowLabelsById(orderedSummaries: [MainWindowSummary], referenceWindowId: UUID?) -> [UUID: String] {
        var labels: [UUID: String] = [:]
        for (index, summary) in orderedSummaries.enumerated() {
            if summary.windowId == referenceWindowId {
                labels[summary.windowId] = String(localized: "menu.currentWindow", defaultValue: "Current Window")
            } else {
                let number = index + 1
                labels[summary.windowId] = String(localized: "menu.windowNumber", defaultValue: "Window \(number)")
            }
        }
        return labels
    }

    private func workspaceDisplayName(_ workspace: Workspace) -> String {
        let trimmed = workspace.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "workspace.displayName.fallback", defaultValue: "Workspace") : trimmed
    }

    private func detachedSurfaceAttachmentTarget(
        workspace: Workspace,
        pane: PaneID?,
        index: Int?,
        focus: Bool
    ) -> Workspace.DetachedSurfaceAttachmentTarget? {
        let resolvedPane = pane.flatMap { pane in
            workspace.bonsplitController.allPaneIds.first(where: { $0 == pane })
        } ?? workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first
        guard let resolvedPane else { return nil }
        return Workspace.DetachedSurfaceAttachmentTarget(
            workspace: workspace,
            paneId: resolvedPane,
            index: index,
            focus: focus
        )
    }

    private func cleanupEmptySourceWorkspaceAfterSurfaceMove(
        sourceWorkspace: Workspace,
        sourceManager: TabManager,
        sourceWindowId: UUID
    ) {
        guard sourceWorkspace.panels.isEmpty else { return }
        guard sourceManager.tabs.contains(where: { $0.id == sourceWorkspace.id }) else { return }

        if sourceManager.tabs.count > 1 {
            sourceManager.closeWorkspace(sourceWorkspace)
        } else {
            _ = closeMainWindow(windowId: sourceWindowId)
        }
    }

    private func reassertCrossWindowSurfaceMoveFocusIfNeeded(
        destinationWindowId: UUID,
        sourceWindowId: UUID,
        destinationWorkspaceId: UUID,
        destinationPanelId: UUID,
        destinationManager: TabManager
    ) {
        let reassert: @MainActor @Sendable () -> Void = { [weak self, weak destinationManager] in
            guard let self, let destinationManager else { return }
            guard let workspace = destinationManager.tabs.first(where: { $0.id == destinationWorkspaceId }),
                  workspace.panels[destinationPanelId] != nil else {
                return
            }
            guard let destinationWindow = self.mainWindow(for: destinationWindowId) else { return }
            guard let keyWindow = NSApp.keyWindow,
                  let keyWindowId = self.mainWindowId(for: keyWindow),
                  keyWindowId == sourceWindowId,
                  keyWindow !== destinationWindow else {
                return
            }

            self.bringToFront(destinationWindow)
            destinationManager.focusTab(
                destinationWorkspaceId,
                surfaceId: destinationPanelId,
                suppressFlash: true
            )
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: reassert)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: reassert)
    }

    private func isCommandPaletteOverlayPresented(in window: NSWindow) -> Bool {
        commandPaletteOverlayIsPresented(in: window)
    }

    private func isCommandPaletteResponderActive(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if let textView = responder as? NSTextView,
           textView.isFieldEditor,
           !(textView.delegate is NSView) {
            // Field-editor delegates can be non-view responders. Confirm the overlay is
            // mounted and visible to avoid treating unrelated editors as palette input.
            return isCommandPaletteOverlayPresented(in: window)
        }
        return isCommandPaletteResponder(responder)
    }

    private func isCommandPaletteMultilineTextResponderActive(in window: NSWindow) -> Bool {
        guard let textView = window.firstResponder as? NSTextView,
              !textView.isFieldEditor else {
            return false
        }
        return isCommandPaletteResponder(textView)
    }

    private func commandPaletteMarkedTextInput(in window: NSWindow) -> NSTextView? {
        if let textView = window.firstResponder as? NSTextView,
           isCommandPaletteResponder(textView),
           textView.hasMarkedText() {
            return textView
        }

        if let textField = window.firstResponder as? NSTextField,
           let editor = textField.currentEditor() as? NSTextView,
           isCommandPaletteResponder(editor),
           editor.hasMarkedText() {
            return editor
        }

        return nil
    }

    func isCommandPaletteEffectivelyVisible(for window: NSWindow) -> Bool {
        isCommandPaletteVisible(for: window)
            || isCommandPalettePendingOpen(for: window)
            || isCommandPaletteOverlayPresented(in: window)
            || isCommandPaletteResponderActive(in: window)
    }

    private func activeCommandPaletteWindow() -> NSWindow? {
        pruneExpiredCommandPalettePendingOpenStates()
        if let keyWindow = NSApp.keyWindow,
           isMainTerminalWindow(keyWindow),
           isCommandPaletteEffectivelyVisible(for: keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow,
           isMainTerminalWindow(mainWindow),
           isCommandPaletteEffectivelyVisible(for: mainWindow) {
            return mainWindow
        }
        if let orderedWindow = NSApp.orderedWindows.first(where: { window in
            isMainTerminalWindow(window) && isCommandPaletteEffectivelyVisible(for: window)
        }) {
            return orderedWindow
        }
        if let visibleWindowId = CommandPaletteController.windowLifecycle.firstVisibleWindowId() {
            return windowForMainWindowId(visibleWindowId)
        }
        if let pendingWindowId = CommandPaletteController.windowLifecycle.firstPendingWindowId() {
            return windowForMainWindowId(pendingWindowId)
        }
        return nil
    }

    private func commandPaletteWindowForShortcutEvent(_ event: NSEvent) -> NSWindow? {
        if let scopedWindow = mainWindowForShortcutEvent(event) {
            return scopedWindow
        }
        return activeCommandPaletteWindow()
    }

    func mainWindowForShortcutEvent(_ event: NSEvent) -> NSWindow? {
        if let window = resolvedShortcutEventWindow(event),
           isMainTerminalWindow(window) {
            return window
        }
        if let keyWindow = NSApp.keyWindow, isMainTerminalWindow(keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow, isMainTerminalWindow(mainWindow) {
            return mainWindow
        }
        return nil
    }

    func resolvedShortcutEventWindow(_ event: NSEvent) -> NSWindow? {
        if let window = event.window {
            return window
        }
        let eventWindowNumber = event.windowNumber
        guard eventWindowNumber > 0 else { return nil }
        return NSApp.window(withWindowNumber: eventWindowNumber)
    }

    /// Re-sync app-level active window pointers from the currently focused main terminal window.
    /// This keeps menu/shortcut actions window-scoped even if the cached `tabManager` drifts.
    @discardableResult
    func synchronizeActiveMainWindowContext(preferredWindow: NSWindow? = nil) -> TabManager? {
        let (context, source): (MainWindowContext?, String) = {
            if let preferredWindow,
               let context = contextForMainWindow(preferredWindow) {
                return (context, "preferredWindow")
            }
            if let context = contextForMainWindow(NSApp.keyWindow) {
                return (context, "keyWindow")
            }
            if let context = contextForMainWindow(NSApp.mainWindow) {
                return (context, "mainWindow")
            }
            if let activeManager = tabManager,
               let activeContext = mainWindowContexts.values.first(where: { $0.tabManager === activeManager }) {
                return (activeContext, "activeManager")
            }
            return (mainWindowContexts.values.first, "firstContextFallback")
        }()

#if DEBUG
        let beforeManagerToken = debugManagerToken(tabManager)
        dlog(
            "shortcut.sync.pre source=\(source) preferred={\(debugWindowToken(preferredWindow))} chosen={\(debugContextToken(context))} \(debugShortcutRouteSnapshot())"
        )
#endif
        guard let context else { return tabManager }
        let alreadyActive =
            tabManager === context.tabManager
            && sidebarState === context.sidebarState
            && sidebarSelectionState === context.sidebarSelectionState
        if alreadyActive {
#if DEBUG
            dlog(
                "shortcut.sync.post source=\(source) beforeMgr=\(beforeManagerToken) afterMgr=\(debugManagerToken(tabManager)) chosen={\(debugContextToken(context))} nochange=1 \(debugShortcutRouteSnapshot())"
            )
#endif
            return context.tabManager
        }
        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
        } else {
            tabManager = context.tabManager
            sidebarState = context.sidebarState
            sidebarSelectionState = context.sidebarSelectionState
            TerminalController.shared.setActiveTabManager(context.tabManager)
        }
#if DEBUG
        dlog(
            "shortcut.sync.post source=\(source) beforeMgr=\(beforeManagerToken) afterMgr=\(debugManagerToken(tabManager)) chosen={\(debugContextToken(context))} \(debugShortcutRouteSnapshot())"
        )
#endif
        return context.tabManager
    }

    struct FocusedTerminalShortcutContext {
        let tabManager: TabManager
        let workspaceId: UUID
        let panelId: UUID
    }

    private func resolveShortcutTabManager(for tabId: UUID, preferredWindow: NSWindow? = nil) -> TabManager? {
        if let manager = tabManagerFor(tabId: tabId) {
            return manager
        }
        if let preferredWindow,
           let context = contextForMainWindow(preferredWindow),
           context.tabManager.tabs.contains(where: { $0.id == tabId }) {
            return context.tabManager
        }
        if let activeManager = tabManager,
           activeManager.tabs.contains(where: { $0.id == tabId }) {
            return activeManager
        }
        return nil
    }

    func focusedTerminalShortcutContext(preferredWindow: NSWindow? = nil) -> FocusedTerminalShortcutContext? {
        let targetWindow = preferredWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        let responder = targetWindow?.firstResponder
            ?? NSApp.keyWindow?.firstResponder
            ?? NSApp.mainWindow?.firstResponder
        guard let ghosttyView = programaOwningGhosttyView(for: responder),
              let workspaceId = ghosttyView.tabId,
              let panelId = ghosttyView.terminalSurface?.id,
              let manager = resolveShortcutTabManager(for: workspaceId, preferredWindow: targetWindow) else {
            return nil
        }
        return FocusedTerminalShortcutContext(
            tabManager: manager,
            workspaceId: workspaceId,
            panelId: panelId
        )
    }

    func preferredMainWindowContextForShortcuts(event: NSEvent) -> MainWindowContext? {
        if let context = contextForMainWindow(event.window) {
            return context
        }
        if let context = contextForMainWindow(NSApp.keyWindow) {
            return context
        }
        if let context = contextForMainWindow(NSApp.mainWindow) {
            return context
        }
        if let activeManager = tabManager,
           let activeContext = mainWindowContexts.values.first(where: { $0.tabManager === activeManager }) {
            return activeContext
        }
        return mainWindowContexts.values.first
    }

    @discardableResult
    func toggleSidebarInActiveMainWindow(animated: Bool = true) -> Bool {
        let activeContext = tabManager.flatMap { activeManager in
            mainWindowContexts.values.first(where: { $0.tabManager === activeManager })
        }
        if let context = activeContext
            ?? contextForMainWindow(NSApp.keyWindow)
            ?? contextForMainWindow(NSApp.mainWindow)
            ?? mainWindowContexts.values.first {
            if let window = context.window ?? windowForMainWindowId(context.windowId) {
                setActiveMainWindow(window)
            }
            context.sidebarState.toggle(animated: animated)
            return true
        }
        if let sidebarState {
            sidebarState.toggle(animated: animated)
            return true
        }
        return false
    }

    func sidebarVisibility(windowId: UUID) -> Bool? {
        mainWindowContexts.values.first(where: { $0.windowId == windowId })?.sidebarState.isVisible
    }

    func toggleQuickTerminal() {
        QuickTerminalWindowController.shared.toggle()
    }

    /// Toggle the sidebar for the window identified by the given NSWindow.
    /// Used by titlebar accessory buttons so they affect their own window
    /// rather than the currently focused/key window (#1779).
    func toggleSidebarForWindow(_ window: NSWindow?) -> Bool {
        if let window {
            guard let context = contextForMainTerminalWindow(window) else {
                return false
            }
            context.sidebarState.toggle()
            return true
        }
        return toggleSidebarInActiveMainWindow()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: "")
        let newWindowItem = NSMenuItem(
            title: String(localized: "menu.file.newWindow", defaultValue: "New Window"),
            action: #selector(openNewMainWindow(_:)),
            keyEquivalent: ""
        )
        newWindowItem.target = self
        menu.addItem(newWindowItem)
        return menu
    }

    @objc func openNewMainWindow(_ sender: Any?) {
        _ = createMainWindow()
    }

    /// SwiftUI's `WindowGroup` sometimes never creates its launch window, most often for a
    /// background (`open -g`) launch. The socket listener starts from that window's `onAppear`,
    /// so such a launch has no window and no socket. Whichever window registers first runs
    /// startup session restore, so the replacement window still restores the saved session.
    private func scheduleMissingLaunchWindowFallback() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            // A window that registered and was then closed is the user's choice, not a missing one.
            guard let self, !self.didRegisterAnyMainWindow, !self.isTerminatingApp else { return }
            dilog("launch", "default window missing after 3s; creating one")
            // A background (`open -g`) launch must stay in the background.
            self.createMainWindow(activates: NSApp.isActive)
            self.restartSocketListenerIfDead(source: "launchWindowFallback")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        true
    }

    /// Shows the "Open Folder" panel and creates a workspace for the selected directory.
    /// Called from both the SwiftUI menu and `handleCustomShortcut`.
    func showOpenFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = String(localized: "menu.file.openFolder.panelTitle", defaultValue: "Open Folder")
        panel.prompt = String(localized: "menu.file.openFolder.panelPrompt", defaultValue: "Open")
        // Seed the panel with the active workspace's directory. Use the shared
        // main-window resolver so this works even when an auxiliary window is key.
        if let context = preferredMainWindowContextForWorkspaceCreation(debugSource: "openFolderPanel.seed"),
           let cwd = context.tabManager.selectedWorkspace?.currentDirectory,
           !cwd.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: cwd)
        }
        if panel.runModal() == .OK, let url = panel.url {
            openWorkspaceForExternalDirectory(
                workingDirectory: url.path,
                debugSource: "shortcut.openFolder"
            )
        }
    }

    @objc func openWindow(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openFromServicePasteboard(pasteboard, target: .window, error: error)
    }

    @objc func openTab(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openFromServicePasteboard(pasteboard, target: .workspace, error: error)
    }

    private enum ServiceOpenTarget {
        case window
        case workspace
    }

    private func openFromServicePasteboard(
        _ pasteboard: NSPasteboard,
        target: ServiceOpenTarget,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        let pathURLs = servicePathURLs(from: pasteboard)
        guard !pathURLs.isEmpty else {
            error.pointee = Self.serviceErrorNoPath
            return
        }

        let directories = externalOpenDirectories(from: pathURLs)
        guard !directories.isEmpty else {
            error.pointee = Self.serviceErrorNoPath
            return
        }

        prepareForExplicitOpenIntentAtStartup()
        for directory in directories {
            switch target {
            case .window:
                _ = createMainWindow(initialWorkingDirectory: directory)
            case .workspace:
                openWorkspaceForExternalDirectory(workingDirectory: directory, debugSource: "service.openTab")
            }
        }
    }

    private func servicePathURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let pathURLs = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !pathURLs.isEmpty {
            return pathURLs
        }

        let filenamesType = NSPasteboard.PasteboardType(rawValue: "NSFilenamesPboardType")
        if let paths = pasteboard.propertyList(forType: filenamesType) as? [String] {
            let urls = paths.map { URL(fileURLWithPath: $0) }
            if !urls.isEmpty {
                return urls
            }
        }

        if let raw = pasteboard.string(forType: .string), !raw.isEmpty {
            return raw
                .split(whereSeparator: \.isNewline)
                .map { line in
                    let text = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let fileURL = URL(string: text), fileURL.isFileURL {
                        return fileURL
                    }
                    return URL(fileURLWithPath: text)
                }
        }

        return []
    }

    private func prepareForExplicitOpenIntentAtStartup() {
        switch startupSessionState {
        case .unprepared:
            startupSessionState = .explicitOpenAwaitingPreparation
        case .preparing, .prepared:
            startupSessionState = .skippedExplicitly
        default:
            break
        }
    }

    private func externalOpenDirectories(from urls: [URL]) -> [String] {
        // LaunchServices can surface the running app bundle on relaunch; ignore self paths so
        // they do not get treated as explicit folder opens and suppress session restore.
        FinderServicePathResolver.orderedUniqueDirectories(
            from: urls.filter { $0.isFileURL },
            excludingDescendantsOf: [Bundle.main.bundleURL]
        )
    }

    private func openWorkspaceForExternalDirectory(
        workingDirectory: String,
        debugSource: String
    ) {
        if addWorkspaceInPreferredMainWindow(
            workingDirectory: workingDirectory,
            shouldBringToFront: true,
            debugSource: debugSource
        ) != nil {
            return
        }
        _ = createMainWindow(initialWorkingDirectory: workingDirectory)
    }

    @discardableResult
    func addWorkspaceInPreferredMainWindow(
        workingDirectory: String? = nil,
        shouldBringToFront: Bool = false,
        event: NSEvent? = nil,
        debugSource: String = "unspecified"
    ) -> UUID? {
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "request",
            source: debugSource,
            reason: "add_workspace",
            event: event,
            chosenContext: nil,
            workingDirectory: workingDirectory
        )
        #endif
        // Prune unconditionally, before context selection: a deallocated-window context
        // (the owning NSWindow was released without going through the normal
        // close/unregister path) must not keep reporting a non-nil
        // tabManagerFor(windowId:) just because *some other* live window ends up being
        // selected below. Selection succeeding elsewhere is not evidence the orphan was
        // ever a candidate -- only that a different, legitimate window was available.
        discardOrphanedMainWindowContexts()
        guard let context = preferredMainWindowContextForWorkspaceCreation(event: event, debugSource: debugSource) else {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "no_context",
                source: debugSource,
                reason: "context_selection_failed",
                event: event,
                chosenContext: nil,
                workingDirectory: workingDirectory
            )
            #endif
            return nil
        }
        guard let window = resolvedWindow(for: context) else {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "no_context",
                source: debugSource,
                reason: "context_window_missing",
                event: event,
                chosenContext: context,
                workingDirectory: workingDirectory
            )
            #endif
            discardOrphanedMainWindowContext(context)
            return nil
        }
        setActiveMainWindow(window)
        if shouldBringToFront {
            bringToFront(window)
        }

        let workspace: Workspace
        if let workingDirectory {
            workspace = context.tabManager.addWorkspace(workingDirectory: workingDirectory, select: true)
        } else {
            workspace = context.tabManager.addTab(select: true)
        }
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "created",
            source: debugSource,
            reason: "workspace_created",
            event: event,
            chosenContext: context,
            workspaceId: workspace.id,
            workingDirectory: workingDirectory
        )
        #endif
        return workspace.id
    }

    /// Instantly creates a new workspace in the focused workspace's working directory
    /// and launches Claude Code in it immediately, selecting the new workspace right
    /// away so the user sees Claude boot in place (no pool, no hidden workspace). Refs #137.
    @discardableResult
    func createClaudeWorkspace(event: NSEvent? = nil, debugSource: String = "unspecified") -> UUID? {
        openWorkspaceRunning("claude\n", inFocusedDirectory: true, event: event, debugSource: debugSource)
    }

    /// The integration installers target the user's global agent settings, so they open
    /// without a working-directory override.
    @discardableResult
    func openClaudeIntegrationInstaller(event: NSEvent? = nil, debugSource: String = "unspecified") -> UUID? {
        AgentIntegrationStatusStore.shared.noteInstallerOpened()
        return openWorkspaceRunning("programa claude install-integration\n", event: event, debugSource: debugSource)
    }

    @discardableResult
    func openCodexIntegrationInstaller(event: NSEvent? = nil, debugSource: String = "unspecified") -> UUID? {
        AgentIntegrationStatusStore.shared.noteInstallerOpened()
        return openWorkspaceRunning("programa codex install-integration\n", event: event, debugSource: debugSource)
    }

    @discardableResult
    func openOpenCodeIntegrationInstaller(event: NSEvent? = nil, debugSource: String = "unspecified") -> UUID? {
        AgentIntegrationStatusStore.shared.noteInstallerOpened()
        return openWorkspaceRunning("programa opencode install-integration\n", event: event, debugSource: debugSource)
    }

    @discardableResult
    func openBrowseeMCPRegistrationStatus(event: NSEvent? = nil, debugSource: String = "unspecified") -> UUID? {
        openWorkspaceRunning("programa browsee status\n", event: event, debugSource: debugSource)
    }

    private func openWorkspaceRunning(
        _ terminalInput: String,
        inFocusedDirectory: Bool = false,
        event: NSEvent?,
        debugSource: String
    ) -> UUID? {
        discardOrphanedMainWindowContexts()
        guard let context = preferredMainWindowContextForWorkspaceCreation(event: event, debugSource: debugSource) else {
            openNewMainWindow(nil)
            return nil
        }
        guard let window = resolvedWindow(for: context) else {
            discardOrphanedMainWindowContext(context)
            openNewMainWindow(nil)
            return nil
        }
        setActiveMainWindow(window)

        var cwd: String?
        if inFocusedDirectory,
           let trimmed = context.tabManager.selectedWorkspace?.currentDirectory
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            cwd = trimmed
        }

        let workspace = context.tabManager.addWorkspace(
            workingDirectory: cwd,
            initialTerminalInput: terminalInput,
            select: true
        )
        return workspace.id
    }

    private func preferredMainWindowContextForWorkspaceCreation(
        event: NSEvent? = nil,
        debugSource: String = "unspecified"
    ) -> MainWindowContext? {
        if let context = mainWindowContext(forShortcutEvent: event, debugSource: debugSource) {
            return context
        }

        // If a keyboard event identifies a specific window but that context
        // can't be resolved, do not fall back to another window.
        if shortcutEventHasAddressableWindow(event) {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_context_required_no_fallback",
                event: event,
                chosenContext: nil
            )
#endif
            return nil
        }

        if let keyWindow = NSApp.keyWindow,
           let context = contextForMainTerminalWindow(keyWindow) {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "key_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        if let mainWindow = NSApp.mainWindow,
           let context = contextForMainTerminalWindow(mainWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "main_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        for window in NSApp.orderedWindows where isMainTerminalWindow(window) {
            if let context = contextForMainTerminalWindow(window) {
                #if DEBUG
                logWorkspaceCreationRouting(
                    phase: "choose",
                    source: debugSource,
                    reason: "ordered_windows",
                    event: event,
                    chosenContext: context
                )
                #endif
                return context
            }
        }

        let fallback = mainWindowContexts.values.first(where: { resolvedWindow(for: $0) != nil })
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "choose",
            source: debugSource,
            reason: "fallback_first_context",
            event: event,
            chosenContext: fallback
        )
#endif
        return fallback
    }

    private func shortcutEventHasAddressableWindow(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return event.window != nil || event.windowNumber > 0
    }

    private func mainWindowContext(
        forShortcutEvent event: NSEvent?,
        debugSource: String = "unspecified"
    ) -> MainWindowContext? {
        guard let event else { return nil }

        if let eventWindow = event.window,
           let context = contextForMainTerminalWindow(eventWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        if event.windowNumber > 0,
           let numberedWindow = NSApp.window(withWindowNumber: event.windowNumber),
           let context = contextForMainTerminalWindow(numberedWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window_number",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        if event.windowNumber > 0,
           let context = mainWindowContexts.values.first(where: { candidate in
               let window = candidate.window ?? windowForMainWindowId(candidate.windowId)
               return window?.windowNumber == event.windowNumber
           }) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window_number_scan",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "choose",
            source: debugSource,
            reason: "event_context_not_found",
            event: event,
            chosenContext: nil
        )
        #endif
        return nil
    }

    func preferredMainWindowContextForShortcutRouting(event: NSEvent) -> MainWindowContext? {
        if let context = mainWindowContext(forShortcutEvent: event, debugSource: "shortcut.routing") {
            return context
        }

        if shortcutEventHasAddressableWindow(event) {
            if let eventWindow = resolvedShortcutEventWindow(event),
               programaWindowShouldOwnCloseShortcut(eventWindow) {
                // Auxiliary programa windows do not own a terminal tab manager. Let them fall back
                // to the active main terminal window so app shortcuts like Cmd+W still route.
            } else {
#if DEBUG
                logWorkspaceCreationRouting(
                    phase: "choose",
                    source: "shortcut.routing",
                    reason: "event_context_required_no_fallback",
                    event: event,
                    chosenContext: nil
                )
#endif
                return nil
            }
        }

        if let keyWindow = NSApp.keyWindow,
           let context = contextForMainTerminalWindow(keyWindow) {
            return context
        }

        if let mainWindow = NSApp.mainWindow,
           let context = contextForMainTerminalWindow(mainWindow) {
            return context
        }

        if let activeManager = tabManager,
           let context = mainWindowContexts.values.first(where: { $0.tabManager === activeManager }) {
            return context
        }

        return mainWindowContexts.values.first
    }

    @discardableResult
    private func synchronizeShortcutRoutingContext(event: NSEvent) -> Bool {
        guard let context = preferredMainWindowContextForShortcutRouting(event: event) else {
#if DEBUG
            FocusLogStore.shared.append(
                "shortcut.route reason=no_context_no_fallback eventWin=\(event.windowNumber) keyCode=\(event.keyCode)"
            )
#endif
            return false
        }

        let alreadyActive =
            tabManager === context.tabManager
            && sidebarState === context.sidebarState
            && sidebarSelectionState === context.sidebarSelectionState
        if alreadyActive { return true }

        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
        } else {
            tabManager = context.tabManager
            sidebarState = context.sidebarState
            sidebarSelectionState = context.sidebarSelectionState
            TerminalController.shared.setActiveTabManager(context.tabManager)
        }

#if DEBUG
        FocusLogStore.shared.append(
            "shortcut.route reason=sync activeTM=\(pointerString(tabManager)) chosen={\(summarizeContextForWorkspaceRouting(context))}"
        )
#endif
        return true
    }

    @discardableResult
    func createMainWindow(
        initialWorkingDirectory: String? = nil,
        sessionWindowSnapshot: SessionWindowSnapshot? = nil,
        activates: Bool = true
    ) -> UUID {
        let windowId = UUID()
        let tabManager = TabManager(
            initialWorkingDirectory: initialWorkingDirectory,
            createInitialWorkspace: sessionWindowSnapshot == nil
        )
        if let tabManagerSnapshot = sessionWindowSnapshot?.tabManager {
            tabManager.restoreSessionSnapshot(tabManagerSnapshot)
        }

        let sidebarWidth = sessionWindowSnapshot?.sidebar.width
            .map(SessionPersistencePolicy.sanitizedSidebarWidth)
            ?? SessionPersistencePolicy.defaultSidebarWidth
        let sidebarState = SidebarState(
            isVisible: sessionWindowSnapshot?.sidebar.isVisible ?? true,
            persistedWidth: CGFloat(sidebarWidth)
        )
        let sidebarSelectionState = SidebarSelectionState(
            selection: sessionWindowSnapshot?.sidebar.selection.sidebarSelection ?? .tabs
        )
        let notificationStore = TerminalNotificationStore.shared

        let programaConfigStore = ProgramaConfigStore()
        programaConfigStore.wireDirectoryTracking(tabManager: tabManager)
        programaConfigStore.loadAll()

        let root = ContentView(updateViewModel: updateViewModel, windowId: windowId)
            .environmentObject(tabManager)
            .environmentObject(notificationStore)
            .environmentObject(sidebarState)
            .environmentObject(sidebarSelectionState)
            .environmentObject(programaConfigStore)

        // Use the current key window's size for new windows so Cmd+Shift+N
        // creates a window matching the previous one's dimensions.
        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let sourceContext = preferredMainWindowContextForWorkspaceCreation(
            debugSource: "createMainWindow.initialGeometry"
        )
        let sourceWindow = sourceContext.flatMap { resolvedWindow(for: $0) }
        let existingFrame = sourceWindow?.frame
        let sourceWindowIsNativeFullScreen: Bool = {
#if DEBUG
            if let debugCreateMainWindowSourceIsNativeFullScreenOverride {
                return debugCreateMainWindowSourceIsNativeFullScreenOverride
            }
#endif
            return sourceWindow?.styleMask.contains(.fullScreen) == true
        }()
        let shouldTemporarilyDisallowFullScreenTiling =
            sessionWindowSnapshot == nil && sourceWindowIsNativeFullScreen
        let initialRect: NSRect
        if sessionWindowSnapshot == nil, let existingFrame {
            // Convert frame rect to content rect so the new window matches the
            // source window's actual size (frame includes titlebar insets).
            initialRect = NSWindow.contentRect(forFrameRect: existingFrame, styleMask: styleMask)
        } else {
            initialRect = NSRect(x: 0, y: 0, width: 460, height: 360)
        }

        let window = NSWindow(
            contentRect: initialRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        // When creating a new window from an existing native fullscreen window,
        // temporarily opt out of fullscreen tiling so AppKit doesn't place the
        // new window into the active fullscreen Space.
        if shouldTemporarilyDisallowFullScreenTiling {
            window.collectionBehavior.insert(.fullScreenDisallowsTiling)
        }
        window.title = ""
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Keep the window movable: AppKit validates Window > Fill / Center /
        // Move & Resize / Move to Display (and their shortcuts) against
        // `isMovable`. Native titlebar drag stays off because
        // MainWindowHostingView returns false from `mouseDownCanMoveWindow`;
        // explicit drag surfaces use `performDrag` instead.
        window.isMovableByWindowBackground = false
        let restoredFrame = resolvedWindowFrame(from: sessionWindowSnapshot)
        if let restoredFrame {
            window.setFrame(restoredFrame, display: false)
        } else {
            window.center()
            // Cascade using the same algorithm as upstream Ghostty: seed from
            // the window's own top-left on the first call, then advance the
            // cascade point for each subsequent window.
            if mainWindowContexts.count >= 1 {
                lastCascadePoint = window.cascadeTopLeft(from: lastCascadePoint)
            } else {
                lastCascadePoint = window.cascadeTopLeft(from: NSPoint(x: window.frame.minX, y: window.frame.maxY))
            }
        }
        window.contentView = MainWindowHostingView(rootView: root)

        // Keep a strong reference so the window isn't deallocated.
        let controller = MainWindowController(window: window)
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.mainWindowControllers.removeAll(where: { $0 === controller })
        }
        window.delegate = controller
        mainWindowControllers.append(controller)

        registerMainWindow(
            window,
            windowId: windowId,
            tabManager: tabManager,
            sidebarState: sidebarState,
            sidebarSelectionState: sidebarSelectionState
        )
        installFileDropOverlay(on: window)
        if TerminalController.shouldSuppressSocketCommandActivation() {
            window.orderFront(nil)
            if TerminalController.socketCommandAllowsInAppFocusMutations() {
                setActiveMainWindow(window)
            }
        } else if !activates {
            window.orderFront(nil)
            setActiveMainWindow(window)
        } else {
            window.makeKeyAndOrderFront(nil)
            setActiveMainWindow(window)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
        }
        if shouldTemporarilyDisallowFullScreenTiling {
            DispatchQueue.main.async { [weak window] in
                window?.collectionBehavior.remove(.fullScreenDisallowsTiling)
            }
        }
        if let restoredFrame {
            window.setFrame(restoredFrame, display: true)
#if DEBUG
            dlog(
                "session.restore.frameApplied window=\(windowId.uuidString.prefix(8)) " +
                    "applied={\(debugNSRectDescription(window.frame))}"
            )
#endif
        }
        return windowId
    }

    @objc func checkForUpdates(_ sender: Any?) {
        updateViewModel.overrideState = nil
        updateController.checkForUpdates()
    }

    func checkForUpdatesInCustomUI() {
        updateViewModel.overrideState = nil
        updateController.checkForUpdatesInCustomUI()
    }

    func openWelcomeWorkspace() {
        guard let context = preferredMainWindowContextForWorkspaceCreation(event: nil, debugSource: "welcome") else {
            return
        }
        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
            bringToFront(window)
        }
        let workspace = context.tabManager.addWorkspace(select: true, autoWelcomeIfNeeded: false)
        sendWelcomeCommandWhenReady(to: workspace)
    }

    func sendWelcomeCommandWhenReady(to workspace: Workspace) {
        sendTextWhenReady("programa welcome\n", to: workspace)
    }

    @objc func applyUpdateIfAvailable(_ sender: Any?) {
        updateViewModel.overrideState = nil
        updateController.installUpdate()
    }

    @objc func attemptUpdate(_ sender: Any?) {
        updateViewModel.overrideState = nil
        updateController.attemptUpdate()
    }

    func isProgramaCLIInstalledInPATH() -> Bool {
        ProgramaCLIPathInstaller().isInstalled()
    }

    @objc func installProgramaCLIInPath(_ sender: Any?) {
        let installer = ProgramaCLIPathInstaller()
        do {
            let outcome = try installer.install()
            var informativeText = String(localized: "cli.install.symlinkCreated", defaultValue: "Created symlink:\n\n\(outcome.destinationURL.path) -> \(outcome.sourceURL.path)")
            if outcome.usedAdministratorPrivileges {
                informativeText += "\n\n" + String(localized: "cli.install.adminRequired", defaultValue: "Administrator privileges were required to write to /usr/local/bin.")
            }
            presentCLIPathAlert(
                title: String(localized: "cli.installed", defaultValue: "Programa CLI Installed"),
                informativeText: informativeText,
                style: .informational
            )
        } catch {
            presentCLIPathAlert(
                title: String(localized: "cli.installFailed", defaultValue: "Couldn't Install Programa CLI"),
                informativeText: error.localizedDescription,
                style: .warning
            )
        }
    }

    @objc func uninstallProgramaCLIInPath(_ sender: Any?) {
        let installer = ProgramaCLIPathInstaller()
        do {
            let outcome = try installer.uninstall()
            let prefix = outcome.removedExistingEntry
                ? String(localized: "cli.uninstall.removed", defaultValue: "Removed \(outcome.destinationURL.path).")
                : String(localized: "cli.uninstall.notFound", defaultValue: "No Programa CLI symlink was found at \(outcome.destinationURL.path).")
            var informativeText = prefix
            if outcome.usedAdministratorPrivileges {
                informativeText += "\n\n" + String(localized: "cli.uninstall.adminRequired", defaultValue: "Administrator privileges were required to modify /usr/local/bin.")
            }
            presentCLIPathAlert(
                title: String(localized: "cli.uninstalled", defaultValue: "Programa CLI Uninstalled"),
                informativeText: informativeText,
                style: .informational
            )
        } catch {
            presentCLIPathAlert(
                title: String(localized: "cli.uninstallFailed", defaultValue: "Couldn't Uninstall Programa CLI"),
                informativeText: error.localizedDescription,
                style: .warning
            )
        }
    }

    private func presentCLIPathAlert(
        title: String,
        informativeText: String,
        style: NSAlert.Style
    ) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = informativeText
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            _ = alert.runModal()
        }
    }

    @objc func restartSocketListener(_ sender: Any?) {
        guard tabManager != nil else {
            NSSound.beep()
            return
        }

        guard socketListenerConfigurationIfEnabled() != nil else {
            TerminalController.shared.stop()
            NSSound.beep()
            return
        }
        restartSocketListenerIfEnabled(source: "menu.command")
    }

    private func setupMenuBarExtra() {
        guard menuBarExtraController == nil else { return }
        let store = TerminalNotificationStore.shared
        menuBarExtraController = MenuBarExtraController(
            notificationStore: store,
            onShowNotifications: { [weak self] in
                self?.showNotificationsPopoverFromMenuBar()
            },
            onOpenNotification: { [weak self] notification in
                self?.openNotification(notification)
            },
            onJumpToLatestUnread: { [weak self] in
                self?.jumpToLatestUnread()
            },
            getBlockedAgentCount: { [weak self] in
                self?.blockedAgentCount() ?? 0
            },
            onJumpToBlockedAgent: { [weak self] in
                _ = self?.jumpToFirstBlockedAgent()
            },
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdates(nil)
            },
            onOpenPreferences: { [weak self] in
                self?.openPreferencesWindow(debugSource: "menuBarExtra")
            },
            onQuitApp: {
                NSApp.terminate(nil)
            }
        )
    }

    /// Shows or hides the pane header Open Review button when `app.reviewPanel` changes.
    private func installReviewPanelPolicyObserver() {
        guard reviewPanelPolicyObserver == nil else { return }
        reviewPanelPolicyObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let policy = ReviewPanelSettings.current()
                guard policy != self.appliedReviewPanelPolicy else { return }
                self.appliedReviewPanelPolicy = policy
                self.scheduleSplitButtonTooltipRefreshAcrossWorkspaces()
            }
        }
    }

    private func installMenuBarVisibilityObserver() {
        guard menuBarVisibilityObserver == nil else { return }
        menuBarVisibilityObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncMenuBarExtraVisibility()
            }
        }
    }

    private func syncMenuBarExtraVisibility(defaults: UserDefaults = .standard) {
        if MenuBarExtraSettings.showsMenuBarExtra(defaults: defaults) {
            setupMenuBarExtra()
            return
        }

        menuBarExtraController?.removeFromMenuBar()
        menuBarExtraController = nil
    }

    @MainActor
    static func presentPreferencesWindow(
        navigationTarget: SettingsNavigationTarget? = nil,
        showFallbackSettingsWindow: @MainActor (SettingsNavigationTarget?) -> Void = { target in
            SettingsWindowController.shared.show(navigationTarget: target)
        },
        activateApplication: @MainActor () -> Void = {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
        }
    ) {
#if DEBUG
        dlog("settings.open.present path=customWindowDirect")
#endif
        showFallbackSettingsWindow(navigationTarget)
        activateApplication()
        if let window = SettingsWindowController.shared.window {
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.async {
                window.orderFrontRegardless()
                window.makeKeyAndOrderFront(nil)
            }
        }
#if DEBUG
        dlog("settings.open.present activate=1")
#endif
    }

    @MainActor
    func openPreferencesWindow(debugSource: String, navigationTarget: SettingsNavigationTarget? = nil) {
#if DEBUG
        dlog("settings.open.request source=\(debugSource)")
#endif
        Self.presentPreferencesWindow(navigationTarget: navigationTarget)
    }

    @objc func openPreferencesWindow() {
        openPreferencesWindow(debugSource: "appDelegate")
    }

    func refreshMenuBarExtraForDebug() {
        menuBarExtraController?.refreshForDebugControls()
    }

    func showNotificationsPopoverFromMenuBar() {
        let context: MainWindowContext? = {
            if let keyWindow = NSApp.keyWindow,
               let keyContext = contextForMainTerminalWindow(keyWindow) {
                return keyContext
            }
            if let first = mainWindowContexts.values.first {
                return first
            }
            let windowId = createMainWindow()
            return mainWindowContexts.values.first(where: { $0.windowId == windowId })
        }()

        if let context,
           let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
            bringToFront(window)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.notificationsPopoverController.show(animated: false)
        }
    }

    @objc func copyUpdateLogs(_ sender: Any?) {
        copyLogSnapshot(UpdateLogStore.shared.snapshot(), logPath: UpdateLogStore.shared.logPath(), kind: "update")
    }
    @objc func copyFocusLogs(_ sender: Any?) {
        copyLogSnapshot(FocusLogStore.shared.snapshot(), logPath: FocusLogStore.shared.logPath(), kind: "focus")
    }

    private func copyLogSnapshot(_ logText: String, logPath: String, kind: String) {
        let body = logText.isEmpty ? "No \(kind) logs captured." : logText
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(body + "\nLog file: \(logPath)", forType: .string)
    }

    /// Sends `text` to a terminal in `tab` once its surface exists. `afterSend` runs right after
    /// the text is written. When the surface is still not ready after 3 seconds the text is
    /// dropped and the user is told through an app notification.
    func sendTextWhenReady(
        _ text: String,
        to tab: Workspace,
        beforeSend: (() -> Void)? = nil,
        afterSend: ((TerminalPanel) -> Void)? = nil
    ) {
        if let terminalPanel = tab.focusedTerminalPanel,
           terminalPanel.surface.surface != nil {
            beforeSend?()
            terminalPanel.sendText(text)
            afterSend?(terminalPanel)
            return
        }

        var resolved = false
        var readyObserver: NSObjectProtocol?
        var panelsCancellable: AnyCancellable?

        func cleanupObservers() {
            if let readyObserver {
                NotificationCenter.default.removeObserver(readyObserver)
            }
            panelsCancellable?.cancel()
        }

        func finishIfReady() {
            let terminalPanel = tab.focusedTerminalPanel
            guard !resolved,
                  let terminalPanel,
                  terminalPanel.surface.surface != nil else { return }
            resolved = true
            cleanupObservers()
            beforeSend?()
            terminalPanel.sendText(text)
            afterSend?(terminalPanel)
        }

        panelsCancellable = tab.$panels
            .map { _ in () }
            .sink { _ in finishIfReady() }
        readyObserver = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { note in
            MainActor.assumeIsolated {
                guard let workspaceId = note.userInfo?["workspaceId"] as? UUID,
                      workspaceId == tab.id else { return }
                finishIfReady()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if !resolved {
                resolved = true
                cleanupObservers()
                NSLog("Command send: surface not ready after 3.0s")
                TerminalNotificationStore.shared.postAppNotification(
                    title: String(
                        localized: "terminal.sendText.notReady.title",
                        defaultValue: "Couldn\u{2019}t send text to the terminal"
                    ),
                    body: String(
                        localized: "terminal.sendText.notReady.body",
                        defaultValue: "The terminal wasn\u{2019}t ready after 3 seconds, so nothing was sent."
                    )
                )
            }
        }
    }

#if DEBUG
    let debugColorWorkspaceTitlePrefix = "Debug Color - "
    let debugPerfWorkspaceTitlePrefix = "Debug Perf - "
    var debugStressWorkspaceCreationInProgress = false
    var debugStressLagProbeEnabled = false
    let debugStressWorkspaceCount = 20
    let debugStressPaneCount = 4
    let debugStressTabsPerPane = 4
    let debugStressYieldInterval = 4
    let debugStressSurfaceLoadTimeoutSeconds: TimeInterval = 10.0
#endif

    /// `window` picks the window whose toolbar bell anchors the popover; without it the key
    /// main window does.
    func toggleNotificationsPopover(animated: Bool = true, window: NSWindow? = nil) {
        notificationsPopoverController.toggle(animated: animated, window: window)
    }

    @discardableResult
    func dismissNotificationsPopoverIfShown() -> Bool {
        notificationsPopoverController.dismissIfShown()
    }

    func isNotificationsPopoverShown() -> Bool {
        notificationsPopoverController.isShown
    }

    func notificationsPopoverHoldsKeyboardFocus(_ responder: NSResponder?) -> Bool {
        notificationsPopoverController.holdsKeyboardFocus(responder)
    }

    // MARK: - Agent status badges
    //
    // "Blocked" surfaces are surfaced in the menu bar as "N agents blocked" alongside the
    // unread count. State is fed exclusively by installed lifecycle hooks
    // (Workspace.panelAgentStates, set via surface.report_agent_state), with no
    // heuristic/screen-rule fallback.

    /// Every currently-blocked surface across all windows, as (workspaceId, surfaceId)
    /// pairs. Falls back to the active `tabManager`'s tabs when no window context is
    /// registered yet (mirrors `openNotificationFallback`'s early-boot fallback).
    func blockedAgentSurfaces() -> [(tabId: UUID, surfaceId: UUID)] {
        var seenWorkspaceIds: Set<UUID> = []
        var results: [(tabId: UUID, surfaceId: UUID)] = []

        func collect(from workspaces: [Workspace]) {
            for workspace in workspaces {
                guard seenWorkspaceIds.insert(workspace.id).inserted else { continue }
                for (panelId, state) in workspace.panelAgentStates where state == .blocked {
                    results.append((tabId: workspace.id, surfaceId: panelId))
                }
            }
        }

        for context in mainWindowContexts.values {
            collect(from: context.tabManager.tabs)
        }
        if let tabManager {
            collect(from: tabManager.tabs)
        }
        return results
    }

    func blockedAgentCount() -> Int {
        blockedAgentSurfaces().count
    }

    /// Focuses the first blocked surface found, reusing the same cross-window focus path
    /// as notification jump-to (`openNotification`).
    @discardableResult
    func jumpToFirstBlockedAgent() -> Bool {
        guard let target = blockedAgentSurfaces().first else { return false }
        return openNotification(tabId: target.tabId, surfaceId: target.surfaceId, notificationId: nil)
    }

    func jumpToLatestUnread() {
        guard let notificationStore else { return }
#if DEBUG
        if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
            writeJumpUnreadTestData([
                "jumpUnreadInvoked": "1",
                "jumpUnreadNotificationCount": String(notificationStore.notifications.count),
            ])
        }
#endif
        // Prefer the latest unread that we can actually open. In early startup (especially on the VM),
        // the window-context registry can lag behind model initialization, so fall back to whatever
        // tab manager currently owns the tab.
        for notification in notificationStore.notifications where !notification.isRead {
            if openNotification(notification) {
                return
            }
        }
    }

    /// Opens what a Notifications list item points at: its terminal, or its Browsee chat after a recheck.
    @discardableResult
    func openNotification(_ notification: TerminalNotification) -> Bool {
        switch notification.source {
        case let .terminal(tabId, surfaceId):
            return openNotification(tabId: tabId, surfaceId: surfaceId, notificationId: notification.id)
        case let .browseeChat(request):
            return BrowseeChatAttentionFeed.shared.beginOpening(request)
        }
    }

    private func installWindowResponderSwizzles() {
#if DEBUG
        _ = Self.didInstallApplicationSendEventSwizzle
#endif
        _ = Self.didInstallWindowKeyEquivalentSwizzle
        _ = Self.didInstallWindowFirstResponderSwizzle
        _ = Self.didInstallWindowSendEventSwizzle
        SwiftUIKeyViewProxyResponderGuard.install()
    }

    private func installShortcutMonitor() {
        // Local monitor only receives events when app is active (not global)
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
#if DEBUG
                let phaseTotalStart = ProcessInfo.processInfo.systemUptime
                let preludeStart = ProcessInfo.processInfo.systemUptime
                var preludeMs: Double = 0
                var shortcutMs: Double = 0
                ProgramaTypingTiming.logEventDelay(path: "appMonitor", event: event)
                let shortcutMonitorTraceEnabled =
                    ProcessInfo.processInfo.environment["PROGRAMA_SHORTCUT_MONITOR_TRACE"] == "1"
                    || UserDefaults.standard.bool(forKey: "programaShortcutMonitorTrace")
                if shortcutMonitorTraceEnabled {
                    let frType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
                    dlog(
                        "monitor.keyDown: \(NSWindow.keyDescription(event)) fr=\(frType) \(self.debugShortcutRouteSnapshot(event: event))"
                    )
                }
                preludeMs = (ProcessInfo.processInfo.systemUptime - preludeStart) * 1000.0
                let shortcutTimingStart = ProgramaTypingTiming.start()
#endif
                let shortcutStart = ProcessInfo.processInfo.systemUptime
                let handledByShortcut = self.handleCustomShortcut(event: event)
#if DEBUG
                shortcutMs = (ProcessInfo.processInfo.systemUptime - shortcutStart) * 1000.0
                ProgramaTypingTiming.logDuration(
                    path: "appMonitor.handleCustomShortcut",
                    startedAt: shortcutTimingStart,
                    event: event,
                    extra: "handled=\(handledByShortcut ? 1 : 0)"
                )
                let shortcutElapsedMs = (ProcessInfo.processInfo.systemUptime - shortcutStart) * 1000.0
                self.logSlowShortcutMonitorLatencyIfNeeded(
                    event: event,
                    handledByShortcut: handledByShortcut,
                    elapsedMs: shortcutElapsedMs
                )
                let totalMs = (ProcessInfo.processInfo.systemUptime - phaseTotalStart) * 1000.0
                ProgramaTypingTiming.logBreakdown(
                    path: "appMonitor.phase",
                    totalMs: totalMs,
                    event: event,
                    thresholdMs: 0.75,
                    parts: [
                        ("preludeMs", preludeMs),
                        ("shortcutMs", shortcutMs),
                    ],
                    extra: "handled=\(handledByShortcut ? 1 : 0)"
                )
#endif
                if handledByShortcut {
#if DEBUG
                    dlog("  → consumed by handleCustomShortcut")
#endif
                    return nil // Consume the event
                }
                return event // Pass through
            }
            if self.clearEscapeSuppressionForKeyUp(event: event, consumeIfSuppressed: true) {
                return nil
            }
            return event
        }
    }

    private func installShortcutDefaultsObserver() {
        guard shortcutDefaultsObserver == nil else { return }
        refreshConfiguredShortcutChordActions()
        // queue: nil (not .main) is required so this runs synchronously on the
        // posting thread. All call sites post this notification from the main
        // thread (see Sources/KeyboardShortcutSettings.swift setShortcut/resetShortcut/
        // resetAll, and Sources/ProgramaSettingsFileStore.swift's file watcher, which
        // hops to DispatchQueue.main.async before calling reload()). A .main queue
        // would enqueue delivery asynchronously even when posted from the main thread,
        // leaving configuredShortcutChordActions stale for one run-loop turn if a key
        // event arrives immediately after a shortcut change.
        shortcutDefaultsObserver = NotificationCenter.default.addObserver(
            forName: KeyboardShortcutSettings.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshConfiguredShortcutChordActions()
                self?.clearConfiguredShortcutChordState()
                self?.scheduleSplitButtonTooltipRefreshAcrossWorkspaces()
            }
        }
    }

    private func refreshConfiguredShortcutChordActions() {
        configuredShortcutChordActions = KeyboardShortcutSettings.Action.allCases.filter {
            KeyboardShortcutSettings.shortcut(for: $0).hasChord
        }
        // Every stroke matcher first requires the event's modifiers to equal the stroke's, so a
        // modifier combination outside this set cannot match any first stroke. Legacy Ctrl+Tab
        // and Ctrl+Shift+Tab are not actions, so they are added explicitly.
        var masks: Set<UInt> = [
            NSEvent.ModifierFlags.control.rawValue,
            NSEvent.ModifierFlags([.control, .shift]).rawValue,
        ]
        for action in KeyboardShortcutSettings.Action.allCases {
            masks.insert(KeyboardShortcutSettings.shortcut(for: action).firstStroke.modifierFlags.rawValue)
        }
        configuredShortcutTriggerModifierMasks = masks
    }

    private func clearConfiguredShortcutChordState() {
        pendingConfiguredShortcutChord = nil
        activeConfiguredShortcutChordPrefixForCurrentEvent = nil
    }

    /// Coalesce shortcut-default changes and refresh on the next runloop turn to
    /// avoid mutating Bonsplit/SwiftUI-observed state during an active update pass.
    private func scheduleSplitButtonTooltipRefreshAcrossWorkspaces() {
        guard !splitButtonTooltipRefreshScheduled else { return }
        splitButtonTooltipRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.splitButtonTooltipRefreshScheduled = false
            self.refreshSplitButtonTooltipsAcrossWorkspaces()
        }
    }

    private func refreshSplitButtonTooltipsAcrossWorkspaces() {
        var refreshedManagers: Set<ObjectIdentifier> = []
        if let manager = tabManager {
            manager.refreshSplitButtonTooltips()
            refreshedManagers.insert(ObjectIdentifier(manager))
        }
        for context in mainWindowContexts.values {
            let manager = context.tabManager
            let identifier = ObjectIdentifier(manager)
            guard refreshedManagers.insert(identifier).inserted else { continue }
            manager.refreshSplitButtonTooltips()
        }
    }

    private func installGhosttyConfigObserver() {
        guard ghosttyConfigObserver == nil else { return }
        ghosttyConfigObserver = NotificationCenter.default.addObserver(
            forName: .ghosttyConfigDidReload,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshGhosttyGotoSplitShortcuts()
            }
        }
    }

    private func refreshGhosttyGotoSplitShortcuts() {
        guard let config = GhosttyApp.shared.config else {
            ghosttyGotoSplitLeftShortcut = nil
            ghosttyGotoSplitRightShortcut = nil
            ghosttyGotoSplitUpShortcut = nil
            ghosttyGotoSplitDownShortcut = nil
            return
        }

        ghosttyGotoSplitLeftShortcut = storedShortcutFromGhosttyTrigger(
            ghostty_config_trigger(config, "goto_split:left", UInt("goto_split:left".utf8.count))
        )
        ghosttyGotoSplitRightShortcut = storedShortcutFromGhosttyTrigger(
            ghostty_config_trigger(config, "goto_split:right", UInt("goto_split:right".utf8.count))
        )
        ghosttyGotoSplitUpShortcut = storedShortcutFromGhosttyTrigger(
            ghostty_config_trigger(config, "goto_split:up", UInt("goto_split:up".utf8.count))
        )
        ghosttyGotoSplitDownShortcut = storedShortcutFromGhosttyTrigger(
            ghostty_config_trigger(config, "goto_split:down", UInt("goto_split:down".utf8.count))
        )
    }

    private func storedShortcutFromGhosttyTrigger(_ trigger: ghostty_input_trigger_s) -> StoredShortcut? {
        let key: String
        switch trigger.tag {
        case GHOSTTY_TRIGGER_PHYSICAL:
            switch trigger.key.physical {
            case GHOSTTY_KEY_ARROW_LEFT:
                key = "←"
            case GHOSTTY_KEY_ARROW_RIGHT:
                key = "→"
            case GHOSTTY_KEY_ARROW_UP:
                key = "↑"
            case GHOSTTY_KEY_ARROW_DOWN:
                key = "↓"
            case GHOSTTY_KEY_A: key = "a"
            case GHOSTTY_KEY_B: key = "b"
            case GHOSTTY_KEY_C: key = "c"
            case GHOSTTY_KEY_D: key = "d"
            case GHOSTTY_KEY_E: key = "e"
            case GHOSTTY_KEY_F: key = "f"
            case GHOSTTY_KEY_G: key = "g"
            case GHOSTTY_KEY_H: key = "h"
            case GHOSTTY_KEY_I: key = "i"
            case GHOSTTY_KEY_J: key = "j"
            case GHOSTTY_KEY_K: key = "k"
            case GHOSTTY_KEY_L: key = "l"
            case GHOSTTY_KEY_M: key = "m"
            case GHOSTTY_KEY_N: key = "n"
            case GHOSTTY_KEY_O: key = "o"
            case GHOSTTY_KEY_P: key = "p"
            case GHOSTTY_KEY_Q: key = "q"
            case GHOSTTY_KEY_R: key = "r"
            case GHOSTTY_KEY_S: key = "s"
            case GHOSTTY_KEY_T: key = "t"
            case GHOSTTY_KEY_U: key = "u"
            case GHOSTTY_KEY_V: key = "v"
            case GHOSTTY_KEY_W: key = "w"
            case GHOSTTY_KEY_X: key = "x"
            case GHOSTTY_KEY_Y: key = "y"
            case GHOSTTY_KEY_Z: key = "z"
            case GHOSTTY_KEY_DIGIT_0: key = "0"
            case GHOSTTY_KEY_DIGIT_1: key = "1"
            case GHOSTTY_KEY_DIGIT_2: key = "2"
            case GHOSTTY_KEY_DIGIT_3: key = "3"
            case GHOSTTY_KEY_DIGIT_4: key = "4"
            case GHOSTTY_KEY_DIGIT_5: key = "5"
            case GHOSTTY_KEY_DIGIT_6: key = "6"
            case GHOSTTY_KEY_DIGIT_7: key = "7"
            case GHOSTTY_KEY_DIGIT_8: key = "8"
            case GHOSTTY_KEY_DIGIT_9: key = "9"
            case GHOSTTY_KEY_BRACKET_LEFT: key = "["
            case GHOSTTY_KEY_BRACKET_RIGHT: key = "]"
            case GHOSTTY_KEY_MINUS: key = "-"
            case GHOSTTY_KEY_EQUAL: key = "="
            case GHOSTTY_KEY_COMMA: key = ","
            case GHOSTTY_KEY_PERIOD: key = "."
            case GHOSTTY_KEY_SLASH: key = "/"
            case GHOSTTY_KEY_SEMICOLON: key = ";"
            case GHOSTTY_KEY_QUOTE: key = "'"
            case GHOSTTY_KEY_BACKQUOTE: key = "`"
            case GHOSTTY_KEY_BACKSLASH: key = "\\"
            default:
                return nil
            }
        case GHOSTTY_TRIGGER_UNICODE:
            guard let scalar = UnicodeScalar(trigger.key.unicode) else { return nil }
            key = String(Character(scalar)).lowercased()
        case GHOSTTY_TRIGGER_CATCH_ALL:
            return nil
        default:
            return nil
        }

        let mods = trigger.mods.rawValue
        let command = (mods & GHOSTTY_MODS_SUPER.rawValue) != 0
        let shift = (mods & GHOSTTY_MODS_SHIFT.rawValue) != 0
        let option = (mods & GHOSTTY_MODS_ALT.rawValue) != 0
        let control = (mods & GHOSTTY_MODS_CTRL.rawValue) != 0

        // Ignore bogus empty triggers.
        if key.isEmpty || (!command && !shift && !option && !control) {
            return nil
        }

        return StoredShortcut(key: key, command: command, shift: shift, option: option, control: control)
    }

    /// Shows the Quit confirmation shared by Cmd+Q and the menu/Dock quit path; returns
    /// whether the user chose Quit. Persists the "don't warn again" checkbox.
    private func runQuitConfirmationAlert() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "dialog.quitPrograma.title", defaultValue: "Quit Programa?")
        alert.informativeText = String(localized: "dialog.quitPrograma.message", defaultValue: "This will close all windows and workspaces.")
        alert.addButton(withTitle: String(localized: "dialog.quitPrograma.quit", defaultValue: "Quit"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "dialog.dontWarnCmdQ", defaultValue: "Don't warn again for Cmd+Q")

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            QuitWarningSettings.setEnabled(false)
        }
        return response == .alertFirstButtonReturn
    }

    func handleQuitShortcutWarning() -> Bool {
        // Tagged DEV builds are ephemeral, skip quit confirmation entirely.
        if SocketControlSettings.isTaggedDevBuild() {
            NSApp.terminate(nil)
            return true
        }

        if !QuitWarningSettings.isEnabled() {
            NSApp.terminate(nil)
            return true
        }

        if runQuitConfirmationAlert() {
            // Mark as confirmed so applicationShouldTerminate does not show a
            // second alert when NSApp.terminate re-enters the delegate callback.
            appLifecycleCoordinator.confirmQuit()
            NSApp.terminate(nil)
        }
        return true
    }

    // Snapshot of whether/how the command palette is claiming keyboard input for a given
    // shortcut event's routed window. The precedence decisions in handleCustomShortcut read
    // `commandPaletteState.isEffectiveInTargetWindow` etc. declaratively instead of
    // re-deriving the interdependent booleans.
    private struct CommandPaletteInteractionState {
        let targetWindow: NSWindow?
        let shortcutWindow: NSWindow?
        let isVisibleInTargetWindow: Bool
        let isPendingOpenInTargetWindow: Bool
        let isOverlayVisibleInTargetWindow: Bool
        let isResponderActiveInTargetWindow: Bool
        let isInteractiveInTargetWindow: Bool
        let isEffectiveInTargetWindow: Bool
    }

    private func makeCommandPaletteInteractionState(for event: NSEvent) -> CommandPaletteInteractionState {
        let targetWindow = commandPaletteWindowForShortcutEvent(event)
        let shortcutWindow = shouldHandleCommandPaletteShortcutEvent(
            event,
            paletteWindow: targetWindow
        ) ? targetWindow : nil
        let isVisibleInTargetWindow = shortcutWindow.map {
            isCommandPaletteVisible(for: $0)
        } ?? false
        let isPendingOpenInTargetWindow = targetWindow.map {
            isCommandPalettePendingOpen(for: $0)
        } ?? false
        let isOverlayVisibleInTargetWindow = targetWindow.map {
            isCommandPaletteOverlayPresented(in: $0)
        } ?? false
        let isResponderActiveInTargetWindow = targetWindow.map {
            isCommandPaletteResponderActive(in: $0)
        } ?? false
        let isInteractiveInTargetWindow =
            isVisibleInTargetWindow
            || isOverlayVisibleInTargetWindow
            || isResponderActiveInTargetWindow
        let isEffectiveInTargetWindow =
            isInteractiveInTargetWindow
            || isPendingOpenInTargetWindow
        return CommandPaletteInteractionState(
            targetWindow: targetWindow,
            shortcutWindow: shortcutWindow,
            isVisibleInTargetWindow: isVisibleInTargetWindow,
            isPendingOpenInTargetWindow: isPendingOpenInTargetWindow,
            isOverlayVisibleInTargetWindow: isOverlayVisibleInTargetWindow,
            isResponderActiveInTargetWindow: isResponderActiveInTargetWindow,
            isInteractiveInTargetWindow: isInteractiveInTargetWindow,
            isEffectiveInTargetWindow: isEffectiveInTargetWindow
        )
    }

    private static let closeConfirmationTitles = [
        String(localized: "dialog.closeWorkspace.title", defaultValue: "Close workspace?"),
        String(localized: "dialog.closeWorkspaces.title", defaultValue: "Close workspaces?"),
        String(localized: "dialog.closeTab.title", defaultValue: "Close tab?"),
        String(localized: "dialog.closeOtherTabs.title", defaultValue: "Close other tabs?"),
        String(localized: "dialog.closeWindow.title", defaultValue: "Close window?"),
    ]

    // Precedence is this function's evaluation order; the first phase that claims the
    // event wins. Refs #95.
    //   1. Setup: chord-prefix bookkeeping, Ctrl+D debug probe, close-confirmation-alert
    //      passthrough, modal/sheet passthrough, command-palette state computation.
    //   2. Palette (while interactive): Escape routing (dismiss / terminal-IME bypass /
    //      suppressed-escape grace window), selection navigation, palette actions (open
    //      palette / go-to-workspace and their chord arming), and the
    //      shouldConsumeShortcutWhileCommandPaletteVisible catch-all.
    //   3. Guards: popover escape/typing consumption, shortcut-routing-context sync,
    //      Ctrl+D bypass.
    //   4. App shortcuts, reached only when nothing above claimed the event:
    //      handleConfiguredAppShortcutActions(event:...).
    func handleCustomShortcut(event: NSEvent) -> Bool {
        // `charactersIgnoringModifiers` can be nil for some synthetic NSEvents and certain special keys,
        // and under a non-Latin input source (Korean, Chinese, Japanese, etc.) it returns
        // non-ASCII characters that never match Latin shortcut keys. KeyboardLayout normalizes both.
        let chars = KeyboardLayout.normalizedCharacters(for: event)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasControl = flags.contains(.control)
        let hasCommand = flags.contains(.command)
        let hasOption = flags.contains(.option)
        let isControlOnly = hasControl && !hasCommand && !hasOption
        let controlDChar = chars == "d" || event.characters == "\u{04}"
        let isControlD = isControlOnly && (controlDChar || event.keyCode == 2)
        let configuredShortcutEventWindowNumber = configuredShortcutChordWindowNumber(for: event)
        if let pendingConfiguredShortcutChord,
           pendingConfiguredShortcutChord.windowNumber == configuredShortcutEventWindowNumber {
            activeConfiguredShortcutChordPrefixForCurrentEvent = pendingConfiguredShortcutChord.firstStroke
        } else {
            activeConfiguredShortcutChordPrefixForCurrentEvent = nil
        }
        pendingConfiguredShortcutChord = nil
        defer { activeConfiguredShortcutChordPrefixForCurrentEvent = nil }
#if DEBUG
        if isControlD {
            writeChildExitKeyboardProbe(
                [
                    "probeAppShortcutCharsHex": childExitKeyboardProbeHex(event.characters),
                    "probeAppShortcutCharsIgnoringHex": childExitKeyboardProbeHex(event.charactersIgnoringModifiers),
                    "probeAppShortcutKeyCode": String(event.keyCode),
                    "probeAppShortcutModsRaw": String(event.modifierFlags.rawValue),
                ],
                increments: ["probeAppShortcutCtrlDSeenCount": 1]
            )
        }
#endif

        // Don't steal shortcuts from close-confirmation alerts. Keep standard alert key
        // equivalents working and avoid surprising actions while the confirmation is up.
        let resolvedEventWindow = resolvedShortcutEventWindow(event)
            ?? (event.windowNumber <= 0 ? NSApp.keyWindow : nil)
        let closeConfirmationPanel = matchingCloseConfirmationPanel(
            in: NSApp.modalWindow,
            titles: Self.closeConfirmationTitles
        ) ?? matchingCloseConfirmationPanel(
            in: resolvedEventWindow,
            titles: Self.closeConfirmationTitles
        ) ?? matchingCloseConfirmationPanel(
            in: resolvedEventWindow?.attachedSheet,
            titles: Self.closeConfirmationTitles
        )
        if let closeConfirmationPanel {
            // Special-case: Cmd+D should confirm destructive close on alerts.
            // XCUITest key events often hit the app-level local monitor first, so forward the key
            // equivalent to the alert panel explicitly.
            if matchShortcut(
                event: event,
                shortcut: StoredShortcut(key: "d", command: true, shift: false, option: false, control: false)
            ),
               let root = closeConfirmationPanel.contentView,
               let closeButton = findButton(
                   in: root,
                   titled: String(localized: "common.close", defaultValue: "Close")
               ) {
                closeButton.performClick(nil)
                return true
            }
            return false
        }

        if NSApp.modalWindow != nil
            || resolvedEventWindow?.sheetParent != nil
            || resolvedEventWindow?.attachedSheet != nil {
            return false
        }

        let normalizedFlags = flags.subtracting([.numericPad, .function, .capsLock])
        let commandPaletteState = makeCommandPaletteInteractionState(for: event)
        let commandPaletteTargetWindow = commandPaletteState.targetWindow
        let commandPaletteShortcutWindow = commandPaletteState.shortcutWindow
        let commandPaletteVisibleInTargetWindow = commandPaletteState.isVisibleInTargetWindow
        let commandPalettePendingOpenInTargetWindow = commandPaletteState.isPendingOpenInTargetWindow
        let commandPaletteOverlayVisibleInTargetWindow = commandPaletteState.isOverlayVisibleInTargetWindow
        let commandPaletteResponderActiveInTargetWindow = commandPaletteState.isResponderActiveInTargetWindow
        let commandPaletteInteractiveInTargetWindow = commandPaletteState.isInteractiveInTargetWindow
        let commandPaletteEffectiveInTargetWindow = commandPaletteState.isEffectiveInTargetWindow
        let terminalHasMarkedTextInEventWindow = !normalizedFlags.contains(.command)
            && resolvedEventWindow.flatMap {
                programaOwningGhosttyView(for: $0.firstResponder)
            }?.hasMarkedText() == true

#if DEBUG
        if event.keyCode == 36 || event.keyCode == 76 {
            dlog(
                "shortcut.return.raw " +
                "interactive=\(commandPaletteInteractiveInTargetWindow ? 1 : 0) " +
                "effective=\(commandPaletteEffectiveInTargetWindow ? 1 : 0) " +
                "target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                "shortcutWindow={\(debugWindowToken(commandPaletteShortcutWindow))} " +
                "responderTarget=\(commandPaletteResponderActiveInTargetWindow ? 1 : 0) " +
                "overlayTarget=\(commandPaletteOverlayVisibleInTargetWindow ? 1 : 0) " +
                "pendingTarget=\(commandPalettePendingOpenInTargetWindow ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
        }
#endif

        if normalizedFlags.isEmpty, event.keyCode == 53 {
            let activePaletteWindow = activeCommandPaletteWindow()
            let escapePaletteWindow: NSWindow? = {
                if let targetWindow = commandPaletteTargetWindow {
                    guard commandPaletteEffectiveInTargetWindow else {
                        return nil
                    }
                    return targetWindow
                }
                return activePaletteWindow
            }()
#if DEBUG
            dlog(
                "shortcut.escape route target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                "active={\(debugWindowToken(activePaletteWindow))} " +
                "visibleTarget=\(commandPaletteVisibleInTargetWindow ? 1 : 0) " +
                "pendingTarget=\(commandPalettePendingOpenInTargetWindow ? 1 : 0) " +
                "overlayTarget=\(commandPaletteOverlayVisibleInTargetWindow ? 1 : 0) " +
                "responderTarget=\(commandPaletteResponderActiveInTargetWindow ? 1 : 0) " +
                "effectiveTarget=\(commandPaletteEffectiveInTargetWindow ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
            if commandPaletteTargetWindow != nil,
               !commandPaletteVisibleInTargetWindow,
               !commandPalettePendingOpenInTargetWindow,
               (commandPaletteOverlayVisibleInTargetWindow || commandPaletteResponderActiveInTargetWindow) {
                dlog(
                    "shortcut.escape stateMismatch target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                    "overlayTarget=\(commandPaletteOverlayVisibleInTargetWindow ? 1 : 0) " +
                    "responderTarget=\(commandPaletteResponderActiveInTargetWindow ? 1 : 0)"
                )
            }
#endif
            if terminalHasMarkedTextInEventWindow,
               !commandPaletteInteractiveInTargetWindow {
#if DEBUG
                dlog(
                    "shortcut.escape terminalImeBypass consumed=0 " +
                    "target={\(debugWindowToken(resolvedEventWindow))}"
                )
#endif
                return false
            }
            if let paletteWindow = escapePaletteWindow,
               isCommandPaletteEffectivelyVisible(for: paletteWindow) {
                if commandPaletteMarkedTextInput(in: paletteWindow) != nil {
#if DEBUG
                    dlog(
                        "shortcut.escape imeMarkedTextBypass consumed=0 target={\(debugWindowToken(paletteWindow))}"
                    )
#endif
                    return false
                }
                clearCommandPalettePendingOpen(for: paletteWindow)
                beginCommandPaletteEscapeSuppression(for: paletteWindow)
                NotificationCenter.default.post(name: .commandPaletteToggleRequested, object: paletteWindow)
#if DEBUG
                dlog("shortcut.escape paletteDismiss consumed=1 target={\(debugWindowToken(paletteWindow))}")
#endif
                return true
            }
            let suppressionWindow = commandPaletteTargetWindow
                ?? event.window
                ?? NSApp.keyWindow
                ?? NSApp.mainWindow
            if shouldConsumeSuppressedEscape(window: suppressionWindow) {
#if DEBUG
                dlog(
                    "shortcut.escape suppressionConsume consumed=1 target={\(debugWindowToken(suppressionWindow))} " +
                    "repeat=\(event.isARepeat ? 1 : 0)"
                )
#endif
                return true
            }
            if let requestAge = recentCommandPaletteRequestAge(for: suppressionWindow) {
                beginCommandPaletteEscapeSuppression(for: suppressionWindow)
#if DEBUG
                dlog(
                    "shortcut.escape requestGraceConsume consumed=1 target={\(debugWindowToken(suppressionWindow))} " +
                    "ageMs=\(Int(requestAge * 1000)) repeat=\(event.isARepeat ? 1 : 0)"
                )
#endif
                return true
            }
#if DEBUG
            dlog(
                "shortcut.escape paletteDismiss consumed=0 target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                "active={\(debugWindowToken(activePaletteWindow))}"
            )
#endif
        }

        let paletteUsesInlineTextHandling = commandPaletteShortcutWindow.map {
            isCommandPaletteMultilineTextResponderActive(in: $0)
        } ?? false

        let paletteSelectionDelta = commandPaletteSelectionDeltaForKeyboardNavigation(
            flags: event.modifierFlags,
            chars: chars,
            keyCode: event.keyCode
        )

        if shouldRouteCommandPaletteSelectionNavigation(
            delta: paletteSelectionDelta,
            isInteractive: commandPaletteInteractiveInTargetWindow,
            usesInlineTextHandling: paletteUsesInlineTextHandling
        ),
           let delta = paletteSelectionDelta,
           let paletteWindow = commandPaletteShortcutWindow {
            NotificationCenter.default.post(
                name: .commandPaletteMoveSelection,
                object: paletteWindow,
                userInfo: ["delta": delta]
            )
            return true
        }

        if commandPaletteInteractiveInTargetWindow,
           let paletteWindow = commandPaletteShortcutWindow {
            let paletteFieldEditorHasMarkedText = commandPaletteFieldEditorHasMarkedText(in: paletteWindow)
            let paletteSnapshot = mainWindowId(for: paletteWindow).map(commandPaletteSnapshot(windowId:)) ?? .empty
            let paletteUsesInlineReturnHandling = paletteUsesInlineTextHandling
            if normalizedFlags.isEmpty, event.keyCode == 53 {
                if paletteFieldEditorHasMarkedText {
                    return false
                }
                NotificationCenter.default.post(name: .commandPaletteDismissRequested, object: paletteWindow)
                return true
            }

            let shouldSubmitPalette = shouldSubmitCommandPaletteWithReturn(
                keyCode: event.keyCode,
                flags: event.modifierFlags,
                mode: paletteSnapshot.mode
            )
#if DEBUG
            if event.keyCode == 36 || event.keyCode == 76 {
                dlog(
                    "shortcut.palette.return target={\(debugWindowToken(paletteWindow))} " +
                    "mode=\(paletteSnapshot.mode) " +
                    "inline=\(paletteUsesInlineReturnHandling ? 1 : 0) " +
                    "submit=\(shouldSubmitPalette ? 1 : 0) " +
                    "marked=\(paletteFieldEditorHasMarkedText ? 1 : 0) " +
                    "\(debugShortcutRouteSnapshot(event: event))"
                )
            }
#endif
            if paletteUsesInlineReturnHandling,
               event.keyCode == 36 || event.keyCode == 76 {
                return false
            }
            if shouldSubmitPalette {
                if paletteFieldEditorHasMarkedText {
                    return false
                }
                NotificationCenter.default.post(name: .commandPaletteSubmitRequested, object: paletteWindow)
                return true
            }
        }

        if commandPaletteEffectiveInTargetWindow {
            if matchConfiguredShortcut(event: event, action: .commandPalette) {
                let targetWindow = commandPaletteTargetWindow ?? event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
                requestCommandPaletteCommands(preferredWindow: targetWindow, source: "shortcut.commandPalette")
                return true
            }

            if matchConfiguredShortcut(event: event, action: .goToWorkspace) {
                let targetWindow = commandPaletteTargetWindow ?? event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
                requestCommandPaletteSwitcher(preferredWindow: targetWindow, source: "shortcut.goToWorkspace")
                return true
            }

            if activeConfiguredShortcutChordPrefixForCurrentEvent == nil,
               armConfiguredShortcutChordIfNeeded(event: event, actions: [.commandPalette]) {
                return true
            }

            if activeConfiguredShortcutChordPrefixForCurrentEvent == nil,
               armConfiguredShortcutChordIfNeeded(event: event, actions: [.goToWorkspace]) {
                return true
            }
        }

        if shouldConsumeShortcutWhileCommandPaletteVisible(
            isCommandPaletteVisible: commandPaletteEffectiveInTargetWindow,
            normalizedFlags: normalizedFlags,
            chars: chars,
            keyCode: event.keyCode
        ) {
            return true
        }

        // When the terminal has active IME composition (e.g. Korean, Japanese, Chinese
        // input), don't intercept non-Cmd key events — let them flow through to the
        // input method. Cmd-based shortcuts (Cmd+T, Cmd+Shift+L, etc.) should still
        // work during composition since Cmd is never part of IME input sequences.
        if terminalHasMarkedTextInEventWindow {
            return false
        }

        // When the notifications popover is open, Escape should dismiss it immediately.
        if flags.isEmpty, event.keyCode == 53, notificationsPopoverController.dismissIfShown() {
            return true
        }

        // While the notifications popover is open without keyboard focus, consume plain typing so
        // key presses do not leak through into the focused terminal. When its content holds
        // focus, Tab, Space and the arrows are its own.
        if flags.isDisjoint(with: [.command, .control, .option]),
           notificationsPopoverController.isShownWithoutKeyboardFocus {
            return true
        }

        let hasEventWindowContext = shortcutEventHasAddressableWindow(event)
        let didSynchronizeShortcutContext = synchronizeShortcutRoutingContext(event: event)
        if hasEventWindowContext && !didSynchronizeShortcutContext {
#if DEBUG
            dlog("handleCustomShortcut: unresolved event window context; bypassing app shortcut handling")
#endif
            return false
        }

        // Keep keyboard routing deterministic after split close/reparent transitions:
        // before processing shortcuts, converge first responder with the focused terminal panel.
        if isControlD {
#if DEBUG
            let selected = tabManager?.selectedTabId?.uuidString.prefix(5) ?? "nil"
            let focused = tabManager?.selectedWorkspace?.focusedPanelId?.uuidString.prefix(5) ?? "nil"
            let frType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            dlog("shortcut.ctrlD stage=preReconcile selected=\(selected) focused=\(focused) fr=\(frType)")
#endif
            tabManager?.reconcileFocusedPanelFromFirstResponderForKeyboard()
            #if DEBUG
            let frAfterType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            dlog("shortcut.ctrlD stage=postReconcile fr=\(frAfterType)")
            writeChildExitKeyboardProbe([:], increments: ["probeAppShortcutCtrlDPassedCount": 1])
            #endif
            // Ctrl+D belongs to the focused terminal surface; never treat it as an app shortcut.
            return false
        }

        // Fast path for normal typing and terminal navigation keys (for example Up-arrow
        // history): plain key events have no app-level shortcut behavior.
        if normalizedFlags.isEmpty && activeConfiguredShortcutChordPrefixForCurrentEvent == nil {
            return false
        }

        return handleConfiguredAppShortcutActions(
            event: event,
            commandPaletteTargetWindow: commandPaletteTargetWindow,
        )
    }

    private func findButton(in view: NSView, titled title: String) -> NSButton? {
        if let button = view as? NSButton, button.title == title {
            return button
        }
        for subview in view.subviews {
            if let found = findButton(in: subview, titled: title) {
                return found
            }
        }
        return nil
    }

    private func matchingCloseConfirmationPanel(
        in window: NSWindow?,
        titles: [String]
    ) -> NSPanel? {
        guard let panel = window as? NSPanel,
              panel.isVisible,
              let root = panel.contentView,
              titles.contains(where: { findStaticText(in: root, equals: $0) }) else {
            return nil
        }
        return panel
    }

    private func findStaticText(in view: NSView, equals text: String) -> Bool {
        if let field = view as? NSTextField, field.stringValue == text {
            return true
        }
        for subview in view.subviews {
            if findStaticText(in: subview, equals: text) {
                return true
            }
        }
        return false
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        updateController.validateMenuItem(item)
    }

    private func configureUserNotifications() {
        let actions = [
            UNNotificationAction(
                identifier: TerminalNotificationStore.actionShowIdentifier,
                title: String(localized: "shell.notification.action.show", defaultValue: "Show")
            )
        ]

        let category = UNNotificationCategory(
            identifier: TerminalNotificationStore.categoryIdentifier,
            actions: actions,
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        // The delegate must be installed before launch returns; categories can block on
        // usernotificationsd, so they go through the bounded service.
        UNUserNotificationCenter.current().delegate = self
        UserNotificationCenterService.shared.setNotificationCategories([category])
    }

    private func disableNativeTabbingShortcut() {
        guard let menu = NSApp.mainMenu else { return }
        disableMenuItemShortcut(in: menu, action: #selector(NSWindow.toggleTabBar(_:)))
    }

    private func disableMenuItemShortcut(in menu: NSMenu, action: Selector) {
        for item in menu.items {
            if item.action == action {
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
                item.isEnabled = false
            }
            if let submenu = item.submenu {
                disableMenuItemShortcut(in: submenu, action: action)
            }
        }
    }

    func scheduleLaunchServicesBundleRegistration(
        bundleURL: URL = Bundle.main.bundleURL.standardizedFileURL,
        scheduler: @escaping (@escaping @Sendable () -> Void) -> Void = AppDelegate.enqueueLaunchServicesRegistrationWork,
        register: @escaping (CFURL) -> OSStatus = { url in
            LSRegisterURL(url, true)
        },
        breadcrumb: @escaping (_ message: String, _ data: [String: Any]) -> Void = { _, _ in }
    ) {
        let normalizedURL = bundleURL.standardizedFileURL
        breadcrumb("launchservices.register.schedule", [
            "bundlePath": normalizedURL.path
        ])

        scheduler {
            let startedAt = CFAbsoluteTimeGetCurrent()
            let registerStatus = register(normalizedURL as CFURL)
            let durationMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())

            breadcrumb("launchservices.register.complete", [
                "bundlePath": normalizedURL.path,
                "status": Int(registerStatus),
                "durationMs": durationMs
            ])

            if registerStatus != noErr {
                NSLog("LaunchServices registration failed (status: \(registerStatus)) for \(normalizedURL.path)")
            }
        }
    }

    typealias InstanceCandidate = (processIdentifier: pid_t, launchDate: Date?, isTerminated: Bool)

    /// First instance wins. Returns the pid of a live instance that launched before this one, if
    /// any. Launch order (pid breaks ties) keeps two simultaneous launches from both deferring.
    nonisolated static func existingInstanceProcessIdentifier(
        among candidates: [InstanceCandidate],
        own: (processIdentifier: pid_t, launchDate: Date?)
    ) -> pid_t? {
        func launchedEarlier(_ lhs: (pid_t, Date?), than rhs: (pid_t, Date?)) -> Bool {
            let lhsDate = lhs.1 ?? .distantPast, rhsDate = rhs.1 ?? .distantPast
            return lhsDate != rhsDate ? lhsDate < rhsDate : lhs.0 < rhs.0
        }
        return candidates
            .filter { $0.processIdentifier != own.processIdentifier && !$0.isTerminated }
            .filter { launchedEarlier(($0.processIdentifier, $0.launchDate), than: (own.processIdentifier, own.launchDate)) }
            .min { launchedEarlier(($0.processIdentifier, $0.launchDate), than: ($1.processIdentifier, $1.launchDate)) }?
            .processIdentifier
    }

    /// Runs at the top of `ProgramaApp.init`, before defaults migrations, Ghostty configuration,
    /// the socket listener, session restore or any window, so a losing launch changes nothing.
    /// Waits briefly for an exiting instance (quit-then-relaunch, Sparkle relaunch) before
    /// deferring to it.
    static func deferToExistingInstanceIfNeeded() {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return }
        let ownPid = getpid()
        let ownLaunchDate = NSRunningApplication.current.launchDate
        let embeddedCLIURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/bin/programa", isDirectory: false)
            .standardizedFileURL.resolvingSymlinksInPath()
        func liveExistingInstance() -> NSRunningApplication? {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
                .filter { $0.executableURL?.standardizedFileURL.resolvingSymlinksInPath() != embeddedCLIURL }
            guard let pid = Self.existingInstanceProcessIdentifier(
                among: apps.map { ($0.processIdentifier, $0.launchDate, $0.isTerminated) },
                own: (ownPid, ownLaunchDate)
            ) else { return nil }
            return apps.first { $0.processIdentifier == pid }
        }
        guard liveExistingInstance() != nil else { return }
        let deadline = Date().addingTimeInterval(2)
        while liveExistingInstance() != nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        guard let existing = liveExistingInstance() else {
            dilog("single_instance", "pid=\(ownPid) outcome=launch reason=previous_instance_exited")
            return
        }
        dilog("single_instance", "pid=\(ownPid) outcome=exit reason=existing_instance existing=\(existing.processIdentifier)")
        // This launch holds activation; hand it over so focus does not fall back to the
        // previous app when we exit.
        NSApplication.shared.yieldActivation(to: existing)
        existing.activate(from: .current)
        // Opening the app sends a reopen event, so the existing instance shows a window even
        // when it hid them all instead of quitting.
        if let bundleURL = existing.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            if case .restore(let reference?) = SessionRestorePolicy.launchTarget(),
               let url = URL(string: AppReference.workspace.string(for: reference)) {
                NSWorkspace.shared.open([url], withApplicationAt: bundleURL, configuration: configuration) { _, error in
                    if error != nil { dilog("workspace.link", "pid=\(ownPid) outcome=handoff_failed") }
                    exit(error == nil ? 0 : 1)
                }
            } else {
                NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { _, _ in exit(0) }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(2))
        } else {
            existing.activate()
        }
        exit(0)
    }

    nonisolated static func shouldWarnBeforeTermination(
        isTaggedDevBuild: Bool,
        isQuitWarningConfirmed: Bool,
        isQuitWarningEnabled: Bool
    ) -> Bool {
        guard !isTaggedDevBuild, !isQuitWarningConfirmed else { return false }
        return isQuitWarningEnabled
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.handleNotificationResponse(response)
            completionHandler()
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(AppNotificationRouter.presentationOptions(hasSound: notification.request.content.sound != nil))
    }

    private func handleNotificationResponse(_ response: UNNotificationResponse) {
        let request = response.notification.request
        if request.content.userInfo[StorageLowDiskMonitor.notificationDestinationKey] as? String == StorageLowDiskMonitor.notificationDestination {
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier
                || response.actionIdentifier == TerminalNotificationStore.actionShowIdentifier else { return }
            NSApp.activate(ignoringOtherApps: true)
            if mainWindowContexts.isEmpty { _ = createMainWindow() }
            if let context = contextForMainWindow(NSApp.keyWindow)
                ?? contextForMainWindow(NSApp.mainWindow) ?? mainWindowContexts.values.first,
               let window = context.window ?? windowForMainWindowId(context.windowId) {
                context.sidebarState.isVisible = true
                window.makeKeyAndOrderFront(nil)
                StorageHubModel.shared.requestOpen(window: window)
            }
            return
        }
        switch AppNotificationRouter.route(
            actionIdentifier: response.actionIdentifier,
            requestIdentifier: request.identifier,
            userInfo: request.content.userInfo
        ) {
        case .activateApplication:
            NSApp.activate(ignoringOtherApps: true)
        case .open(let tabId, let surfaceId, let notificationId):
            _ = openNotification(tabId: tabId, surfaceId: surfaceId, notificationId: notificationId)
        case .markRead(let notificationId):
            notificationStore?.markRead(id: notificationId)
        case .ignore:
            break
        }
    }

    /// Height of the titlebar and toolbar above the main window's content layout rect.
    static func titlebarPadding(for window: NSWindow) -> CGFloat {
        max(28, min(72, window.frame.height - window.contentLayoutRect.height))
    }

    private func installMainWindowKeyObserver() {
        guard windowKeyObserver == nil else { return }
        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let window = note.object as? NSWindow else { return }
                self.setActiveMainWindow(window)
            }
        }
    }

    func closeMainWindowContainingTabId(_ tabId: UUID) {
        guard let context = contextContainingTabId(tabId) else { return }
        let expectedIdentifier = "programa.main.\(context.windowId.uuidString)"
        let window: NSWindow? = context.window ?? NSApp.windows.first(where: { $0.identifier?.rawValue == expectedIdentifier })
        if let window { disposeMainWindow(window) }
    }

    @discardableResult
    func openNotification(tabId: UUID, surfaceId: UUID?, notificationId: UUID?) -> Bool {
#if DEBUG
        let isJumpUnreadUITest = ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1"
        if isJumpUnreadUITest {
            writeJumpUnreadTestData([
                "jumpUnreadOpenCalled": "1",
                "jumpUnreadOpenTabId": tabId.uuidString,
                "jumpUnreadOpenSurfaceId": surfaceId?.uuidString ?? "",
            ])
        }
#endif
        guard let context = contextContainingTabId(tabId) else {
#if DEBUG
            recordMultiWindowNotificationOpenFailureIfNeeded(
                tabId: tabId,
                surfaceId: surfaceId,
                notificationId: notificationId,
                reason: "missing_context"
            )
#endif
#if DEBUG
            if isJumpUnreadUITest {
                writeJumpUnreadTestData(["jumpUnreadOpenContextFound": "0", "jumpUnreadOpenUsedFallback": "1"])
            }
#endif
            let ok = openNotificationFallback(tabId: tabId, surfaceId: surfaceId, notificationId: notificationId)
#if DEBUG
            if isJumpUnreadUITest {
                writeJumpUnreadTestData(["jumpUnreadOpenResult": ok ? "1" : "0"])
            }
#endif
            return ok
        }
#if DEBUG
        if isJumpUnreadUITest {
            writeJumpUnreadTestData(["jumpUnreadOpenContextFound": "1", "jumpUnreadOpenUsedFallback": "0"])
        }
#endif
        return openNotificationInContext(context, tabId: tabId, surfaceId: surfaceId, notificationId: notificationId)
    }

    private func openNotificationInContext(_ context: MainWindowContext, tabId: UUID, surfaceId: UUID?, notificationId: UUID?) -> Bool {
        let expectedIdentifier = "programa.main.\(context.windowId.uuidString)"
        let window: NSWindow? = context.window ?? NSApp.windows.first(where: { $0.identifier?.rawValue == expectedIdentifier })
        guard let window else {
#if DEBUG
            recordMultiWindowNotificationOpenFailureIfNeeded(
                tabId: tabId,
                surfaceId: surfaceId,
                notificationId: notificationId,
                reason: "missing_window expectedIdentifier=\(expectedIdentifier)"
            )
#endif
            return false
        }

        context.sidebarSelectionState.selection = .tabs
        bringToFront(window)
        guard context.tabManager.focusTabFromNotification(tabId, surfaceId: surfaceId) else {
#if DEBUG
            recordMultiWindowNotificationOpenFailureIfNeeded(
                tabId: tabId,
                surfaceId: surfaceId,
                notificationId: notificationId,
                reason: "focus_failed"
            )
            if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadOpenResult": "0"])
            }
#endif
            return false
        }

#if DEBUG
        // UI test support: Jump-to-unread asserts that the correct workspace/panel is focused.
        // Recording via first-responder can be flaky on the VM, so verify focus via the model.
        recordJumpUnreadFocusFromModelIfNeeded(
            tabManager: context.tabManager,
            tabId: tabId,
            expectedSurfaceId: surfaceId
        )
#endif

        if let notificationId, let store = notificationStore {
            markReadIfFocused(
                notificationId: notificationId,
                tabId: tabId,
                surfaceId: surfaceId,
                tabManager: context.tabManager,
                notificationStore: store
            )
        }

#if DEBUG
        recordMultiWindowNotificationFocusIfNeeded(
            windowId: context.windowId,
            tabId: tabId,
            surfaceId: surfaceId,
            sidebarSelection: context.sidebarSelectionState.selection
        )
        if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
            writeJumpUnreadTestData(["jumpUnreadOpenInContext": "1", "jumpUnreadOpenResult": "1"])
        }
#endif
        return true
    }

    private func openNotificationFallback(tabId: UUID, surfaceId: UUID?, notificationId: UUID?) -> Bool {
        // If the owning window context hasn't been registered yet, fall back to the "active" window.
        guard let tabManager else {
#if DEBUG
            if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadFallbackFail": "missing_tabManager"])
            }
#endif
            return false
        }
        guard tabManager.tabs.contains(where: { $0.id == tabId }) else {
#if DEBUG
            if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadFallbackFail": "tab_not_in_active_manager"])
            }
#endif
            return false
        }
        guard let window = (NSApp.keyWindow ?? NSApp.windows.first(where: { isMainTerminalWindow($0) })) else {
#if DEBUG
            if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadFallbackFail": "missing_window"])
            }
#endif
            return false
        }

        sidebarSelectionState?.selection = .tabs
        bringToFront(window)
        guard tabManager.focusTabFromNotification(tabId, surfaceId: surfaceId) else {
#if DEBUG
            if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData([
                    "jumpUnreadFallbackFail": "focus_failed",
                    "jumpUnreadOpenResult": "0",
                ])
            }
#endif
            return false
        }

#if DEBUG
        recordJumpUnreadFocusFromModelIfNeeded(
            tabManager: tabManager,
            tabId: tabId,
            expectedSurfaceId: surfaceId
        )
#endif

        if let notificationId, let store = notificationStore {
            markReadIfFocused(
                notificationId: notificationId,
                tabId: tabId,
                surfaceId: surfaceId,
                tabManager: tabManager,
                notificationStore: store
            )
        }
#if DEBUG
        if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
            writeJumpUnreadTestData(["jumpUnreadOpenInFallback": "1", "jumpUnreadOpenResult": "1"])
        }
#endif
        return true
    }

    func tabTitle(for tabId: UUID) -> String? {
        if let context = contextContainingTabId(tabId) {
            return context.tabManager.tabs.first(where: { $0.id == tabId })?.title
        }
        return tabManager?.tabs.first(where: { $0.id == tabId })?.title
    }

    func bringToFront(_ window: NSWindow) {
        if TerminalController.shouldSuppressSocketCommandActivation(),
           !TerminalController.socketCommandAllowsInAppFocusMutations() {
            return
        }
        setActiveMainWindow(window)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        // Improve reliability across Spaces / when other helper panels are key.
        NSRunningApplication.current.activate(options: [.activateAllWindows])
    }

    private func markReadIfFocused(
        notificationId: UUID,
        tabId: UUID,
        surfaceId: UUID?,
        tabManager: TabManager,
        notificationStore: TerminalNotificationStore
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard tabManager.selectedTabId == tabId else { return }
            if let surfaceId {
                guard tabManager.focusedSurfaceId(for: tabId) == surfaceId else { return }
            }
            notificationStore.markRead(id: notificationId)
        }
    }

    /// Configures a Programa main window's AppKit-level presentation (identifier,
    /// titlebar, movability, transparency, glass effect, decorations) and registers
    /// it for window-context tracking, then installs the file-drop overlay.
    ///
    /// This AppKit window mutation lives with the window-context layer, not the
    /// SwiftUI view layer. `ContentView`
    /// owns tracking its own `@State` (`observedWindow`, `isFullScreen`,
    /// `titlebarPadding`) — this method returns the computed titlebar padding so
    /// the caller can decide whether to update that `@State`.
    @discardableResult
    func configureMainWindow(
        _ window: NSWindow,
        windowId: UUID,
        windowIdentifier: String,
        tabManager: TabManager,
        sidebarState: SidebarState,
        sidebarSelectionState: SidebarSelectionState,
        sidebarBlendMode: String,
        bgGlassEnabled: Bool,
        bgGlassTintHex: String,
        bgGlassTintOpacity: Double
    ) -> CGFloat {
        // This function runs on every WindowAccessor update, not just once per window
        // (see the toolbar guard below), so every write here is value-diffed against
        // current state first. An unconditional set-to-same-value still fires AppKit's
        // KVO/observer machinery on each call, and repeated firing of that machinery is
        // part of what feeds the safe-area invalidation storm in issue #307 — diffing
        // stops the re-entry without changing what gets configured on first apply.
        let nextIdentifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        if let identifierGuard = objc_getAssociatedObject(window, &mainWindowIdentifierGuardAssociationKey) as? MainWindowIdentifierGuard {
            identifierGuard.expected = nextIdentifier
        } else {
            objc_setAssociatedObject(
                window,
                &mainWindowIdentifierGuardAssociationKey,
                MainWindowIdentifierGuard(window: window, expected: nextIdentifier),
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
        if window.identifier != nextIdentifier {
            window.identifier = nextIdentifier
        }
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        // The toolbar shares the titlebar row; the WindowGroup launch window would
        // otherwise show its title until the toolbar installs.
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        // isMovableByWindowBackground=true breaks sidebar tab reordering, so
        // drag-to-move goes through WindowDragHandleView's performDrag. The
        // window itself stays movable (see createMainWindow) so the Window menu
        // tiling items validate; MainWindowHostingView's mouseDownCanMoveWindow
        // override keeps clicks on sidebar buttons from becoming native drags.
        if window.isMovableByWindowBackground {
            window.isMovableByWindowBackground = false
        }
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }

        // The sidebar split may not exist yet on the first WindowAccessor callback; it
        // installs the toolbar itself when it reaches the window.
        MainWindowToolbar.installIfNeeded(on: window)
        MainWindowToolbar.clearOpaqueTitlebarBackgroundIfNeeded(in: window)

        // Keep content below the titlebar so drags on Bonsplit's tab bar don't
        // get interpreted as window drags.
        let nextTitlebarPadding = Self.titlebarPadding(for: window)
#if DEBUG
        if ProcessInfo.processInfo.environment["PROGRAMA_UI_TEST_MODE"] == "1" {
            UpdateLogStore.shared.append("ui test window accessor: id=\(windowIdentifier) visible=\(window.isVisible)")
        }
#endif
        // User settings decide whether window glass is active. The native Tahoe
        // NSGlassEffectView path vs the older NSVisualEffectView fallback is chosen
        // inside WindowGlassEffect.apply.
        let currentThemeBackground = GhosttyBackgroundTheme.currentColor()
        let shouldApplyWindowGlass = programaShouldApplyWindowGlass(bgGlassEnabled: bgGlassEnabled)
        let shouldForceTransparentHosting =
            shouldApplyWindowGlass || currentThemeBackground.alphaComponent < 0.999

        if shouldForceTransparentHosting {
            if window.isOpaque {
                window.isOpaque = false
            }
            // Keep the window clear whenever translucency is active. Relying only on
            // terminal focus-driven updates can leave stale opaque window fills.
            let clearBackground = NSColor.white.withAlphaComponent(0.001)
            if window.backgroundColor != clearBackground {
                window.backgroundColor = clearBackground
            }
            // Configure contentView hierarchy for transparency. The walk itself
            // skips views whose layer state already matches, so re-running it here
            // is cheap and still picks up any subviews added since the last call.
            if let contentView = window.contentView {
                ContentView.makeViewHierarchyTransparent(contentView)
            }
        } else {
            if window.backgroundColor != currentThemeBackground {
                window.backgroundColor = currentThemeBackground
            }
            let nextIsOpaque = currentThemeBackground.alphaComponent >= 0.999
            if window.isOpaque != nextIsOpaque {
                window.isOpaque = nextIsOpaque
            }
        }

        if shouldApplyWindowGlass {
            // Apply liquid glass effect to the window with tint from settings
            let tintColor = WindowGlassEffect.resolvedWindowTint(hex: bgGlassTintHex, opacity: bgGlassTintOpacity)
            WindowGlassEffect.apply(to: window, tintColor: tintColor)
        } else {
            WindowGlassEffect.remove(from: window)
        }
        DetailTitlebarBackdropView.updateWholeWindowGlass(
            in: window,
            isWholeWindowGlass: shouldApplyWindowGlass,
            defaultBackground: GhosttyApp.shared.defaultBackgroundColor,
            terminalOpacity: GhosttyApp.shared.effectiveTerminalBackgroundOpacity
        )
        AppDelegate.shared?.registerMainWindow(
            window,
            windowId: windowId,
            tabManager: tabManager,
            sidebarState: sidebarState,
            sidebarSelectionState: sidebarSelectionState
        )
        installFileDropOverlay(on: window)

        return nextTitlebarPadding
    }

}

private extension AppDelegate {
    @objc func handleThemesReloadNotification(_ notification: Notification) {
        themeReloadCoalescer.request(fingerprint: { ThemeReloadCoalescer.configFingerprint() }) {
            GhosttyApp.shared.reloadConfiguration(source: "distributed.programa.themes")
        }
    }
}
