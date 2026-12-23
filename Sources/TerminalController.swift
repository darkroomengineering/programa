import AppKit
import Carbon.HIToolbox
@preconcurrency import Foundation
import Bonsplit

extension Notification.Name {
    static let socketListenerDidStart = Notification.Name("programa.socketListenerDidStart")
    static let socketListenerDidFail = Notification.Name("programa.socketListenerDidFail")
    static let terminalSurfaceDidBecomeReady = Notification.Name("programa.terminalSurfaceDidBecomeReady")
    static let terminalSurfaceHostedViewDidMoveToWindow = Notification.Name("programa.terminalSurfaceHostedViewDidMoveToWindow")
    static let mainWindowContextsDidChange = Notification.Name("programa.mainWindowContextsDidChange")
}

/// Unix socket-based controller for programmatic terminal control
/// Allows automated testing and external control of terminal tabs
@MainActor
class TerminalController {
    struct SocketListenerHealth: Sendable {
        let isRunning: Bool
        let acceptLoopAlive: Bool
        let socketPathMatches: Bool
        let socketPathExists: Bool

        var failureSignals: [String] {
            var signals: [String] = []
            if !isRunning { signals.append("not_running") }
            if !acceptLoopAlive { signals.append("accept_loop_dead") }
            if !socketPathMatches { signals.append("socket_path_mismatch") }
            if !socketPathExists { signals.append("socket_missing") }
            return signals
        }

        var isHealthy: Bool {
            failureSignals.isEmpty
        }
    }

    static let shared = TerminalController()

    nonisolated(unsafe) var socketPath = SocketControlSettings.stableDefaultSocketPath
    private enum ListenerState {
        case stopped
        case starting(UInt64)
        case listening(socket: Int32, generation: UInt64)
        case accepting(socket: Int32, generation: UInt64)
        case resuming(socket: Int32, generation: UInt64)
        case rearming(socket: Int32, generation: UInt64)
        case waitingToRearm(UInt64)

        var listener: (socket: Int32, generation: UInt64)? {
            switch self {
            case let .listening(socket, generation), let .accepting(socket, generation),
                 let .resuming(socket, generation), let .rearming(socket, generation):
                return (socket, generation)
            default: return nil
            }
        }
    }
    private nonisolated(unsafe) var listenerState: ListenerState = .stopped
    private nonisolated(unsafe) var nextAcceptLoopGeneration: UInt64 = 0
    private nonisolated var serverSocket: Int32 { listenerState.listener?.socket ?? -1 }
    private nonisolated var isRunning: Bool { listenerState.listener != nil }
    private nonisolated var activeAcceptLoopGeneration: UInt64 { listenerState.listener?.generation ?? 0 }
    private nonisolated var acceptLoopAlive: Bool {
        if case .accepting = listenerState { return true }
        if case .rearming = listenerState { return true }
        return false
    }
    private nonisolated var listenerStartInProgress: Bool {
        if case .starting = listenerState { return true }
        return false
    }
    private nonisolated var pendingAcceptLoopRearmGeneration: UInt64? {
        switch listenerState {
        case .rearming(_, let generation), .waitingToRearm(let generation): return generation
        default: return nil
        }
    }
    private nonisolated var pendingAcceptLoopResumeGeneration: UInt64? {
        if case .resuming(_, let generation) = listenerState { return generation }
        return nil
    }
    private nonisolated(unsafe) var clientAuthorizationGeneration: UInt64 = 0
    private nonisolated(unsafe) var authCredentialEpoch: UInt64 = 0
    private nonisolated(unsafe) var registeredUnixClientFDs: Set<Int32> = []
    private nonisolated(unsafe) var socketPasswordCredentialSource = SocketPasswordCredentialSource.live
    #if DEBUG
    private nonisolated(unsafe) var socketPeerPIDProviderForTesting: (@Sendable (Int32) -> pid_t?)?
    #endif
    private nonisolated let listenerStateLock = NSLock()
    var tabManager: TabManager?
    private nonisolated(unsafe) var accessMode: SocketControlMode = .programaOnly
    private let myPid = getpid()
    // Each connection has its own handler thread. "In a socket command" and focus intent
    // belong to that request, so both are thread-local; v2MainSync carries them to main.
    private nonisolated static let socketCommandActiveThreadKey = "com.darkroom.programa.socket-command-active"
    private nonisolated static let socketCommandFocusAllowanceThreadKey =
        "com.darkroom.programa.socket-command-focus-allowance"
    private nonisolated static let socketListenBacklog: Int32 = 128
    private nonisolated static let clientSendTimeoutSeconds: TimeInterval = 10
    private nonisolated static let acceptFailureBaseBackoffMs = 10
    private nonisolated static let acceptFailureMaxBackoffMs = 5_000
    private nonisolated static let acceptFailureMinimumRearmDelayMs = 100
    private nonisolated static let acceptFailureRearmThreshold = 50
    private nonisolated static let unixSocketPathMaxLength: Int = {
        var addr = sockaddr_un()
        // Reserve one byte for the null terminator.
        return MemoryLayout.size(ofValue: addr.sun_path) - 1
    }()

    private struct ListenerStateSnapshot {
        let socketPath: String
        let accessMode: SocketControlMode
        let serverSocket: Int32
        let isRunning: Bool
        let acceptLoopAlive: Bool
        let activeGeneration: UInt64
        let pendingRearmGeneration: UInt64?
        let pendingResumeGeneration: UInt64?
        let listenerStartInProgress: Bool
    }

    struct SocketRequestPolicy: Sendable {
        let socketPath: String
        let accessMode: SocketControlMode
        let requiresPasswordAuthentication: Bool
    }

    struct SocketPasswordCredentialSource: Sendable {
        let hasConfiguredPassword: @Sendable () -> Bool
        let verify: @Sendable (String) -> Bool

        static let live = SocketPasswordCredentialSource(
            hasConfiguredPassword: {
                SocketControlPasswordStore.hasConfiguredPassword(allowLazyKeychainFallback: true)
            },
            verify: { password in
                SocketControlPasswordStore.verify(
                    password: password,
                    allowLazyKeychainFallback: true
                )
            }
        )
    }

    struct UnixClientPolicy: Sendable {
        let clientGeneration: UInt64
        let authEpoch: UInt64
        let request: SocketRequestPolicy
    }

    enum SocketConnectionSource: Sendable {
        case unix(UnixClientPolicy)
        case rejectedUnix
    }

    enum AcceptFailureRecoveryAction: Equatable {
        case retryImmediately
        case resumeAfterDelay(delayMs: Int)
        case rearmAfterDelay(delayMs: Int)

        var delayMs: Int {
            switch self {
            case .retryImmediately:
                return 0
            case .resumeAfterDelay(let delayMs), .rearmAfterDelay(let delayMs):
                return delayMs
            }
        }
    }

    private enum SocketBindAttemptResult {
        case success(path: String)
        case pathTooLong(path: String)
        case failure(path: String, stage: String, errnoCode: Int32)
    }

    private static let focusIntentV2Methods: Set<String> = [
        "window.focus",
        "workspace.select",
        "review.open",
        "worktree.create",
        "worktree.open",
        "workspace.next",
        "workspace.previous",
        "workspace.last",
        "surface.focus",
        "pane.focus",
        "pane.last",
        "debug.command_palette.toggle",
        "debug.notification.focus",
        "debug.app.activate"
    ]

    enum V2HandleKind: String, CaseIterable, Sendable {
        case window
        case workspace
        case pane
        case surface
    }

    private final class V2HandleRefStore: @unchecked Sendable {
        private let lock = NSLock()
        private var nextOrdinal: [V2HandleKind: Int] = [
            .window: 1,
            .workspace: 1,
            .pane: 1,
            .surface: 1,
        ]
        private var refByUUID: [V2HandleKind: [UUID: String]] = [
            .window: [:],
            .workspace: [:],
            .pane: [:],
            .surface: [:],
        ]
        private var uuidByRef: [V2HandleKind: [String: UUID]] = [
            .window: [:],
            .workspace: [:],
            .pane: [:],
            .surface: [:],
        ]

        func ensure(kind: V2HandleKind, uuid: UUID) -> String {
            lock.lock()
            defer { lock.unlock() }

            if let existing = refByUUID[kind]?[uuid] {
                return existing
            }
            let next = nextOrdinal[kind] ?? 1
            let ref = "\(kind.rawValue):\(next)"
            var byUUID = refByUUID[kind] ?? [:]
            var byRef = uuidByRef[kind] ?? [:]
            byUUID[uuid] = ref
            byRef[ref] = uuid
            refByUUID[kind] = byUUID
            uuidByRef[kind] = byRef
            nextOrdinal[kind] = next + 1
            return ref
        }

        func knownUUID(forHandle handle: String) -> UUID? {
            lock.lock()
            defer { lock.unlock() }

            for kind in V2HandleKind.allCases {
                if let id = uuidByRef[kind]?[handle] {
                    return id
                }
            }
            // Tab refs are aliases for surface refs in tab-facing APIs.
            let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.hasPrefix("tab:"),
               let ordinal = Int(trimmed.replacingOccurrences(of: "tab:", with: "")),
               let id = uuidByRef[.surface]?["surface:\(ordinal)"] {
                return id
            }
            return nil
        }

        func prune(liveByKind: [V2HandleKind: Set<UUID>]) {
            lock.lock()
            defer { lock.unlock() }

            for kind in V2HandleKind.allCases {
                guard let live = liveByKind[kind], var byUUID = refByUUID[kind] else { continue }
                var byRef = uuidByRef[kind] ?? [:]
                for (uuid, ref) in byUUID where !live.contains(uuid) {
                    byUUID.removeValue(forKey: uuid)
                    byRef.removeValue(forKey: ref)
                }
                refByUUID[kind] = byUUID
                uuidByRef[kind] = byRef
            }
        }
    }

    // Socket v2 commands execute from detached threads, so the store owns both the mappings
    // and the lock that serializes their mutation.
    private nonisolated let v2HandleRefStore = V2HandleRefStore()

    private var socketControlPasswordObserver: NSObjectProtocol?

    private init() {

        socketControlPasswordObserver = NotificationCenter.default.addObserver(
            forName: SocketControlPasswordStore.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.socketControlPasswordDidChange()
        }

        // Wire the session-WAL periodic frame capture's main-thread/AppKit
        // VT export in. `SessionWALStore` decides *when* to capture (cadence,
        // idle-skip, offset bookkeeping) but never touches AppKit itself, so
        // it calls back out through this closure, hopping to main for the
        // export and back to its own writeQueue with the result.
        if !SessionMachineryGate.isUnitTesting {
            SessionWALStore.shared.setFrameTextProvider { [weak self] surfaceId, completion in
                Task { @MainActor [weak self] in
                    let text = self?.captureSessionWALFrameText(forSurfaceId: surfaceId)
                    completion(text)
                }
            }
        }
    }

    private nonisolated func withListenerState<T>(_ body: () -> T) -> T {
        listenerStateLock.lock()
        defer { listenerStateLock.unlock() }
        return body()
    }

    private nonisolated func listenerStateSnapshot() -> ListenerStateSnapshot {
        withListenerState {
            ListenerStateSnapshot(
                socketPath: socketPath,
                accessMode: accessMode,
                serverSocket: serverSocket,
                isRunning: isRunning,
                acceptLoopAlive: acceptLoopAlive,
                activeGeneration: activeAcceptLoopGeneration,
                pendingRearmGeneration: pendingAcceptLoopRearmGeneration,
                pendingResumeGeneration: pendingAcceptLoopResumeGeneration,
                listenerStartInProgress: listenerStartInProgress
            )
        }
    }

    private nonisolated func invalidateUnixClientsLocked() {
        clientAuthorizationGeneration &+= 1
        for clientSocket in registeredUnixClientFDs {
            _ = shutdown(clientSocket, SHUT_RDWR)
        }
    }

    private nonisolated func registerUnixClient(
        _ clientSocket: Int32,
        acceptLoopGeneration: UInt64
    ) -> UnixClientPolicy? {
        withListenerState {
            guard isRunning, acceptLoopGeneration == activeAcceptLoopGeneration else {
                return nil
            }
            registeredUnixClientFDs.insert(clientSocket)
            return UnixClientPolicy(
                clientGeneration: clientAuthorizationGeneration,
                authEpoch: authCredentialEpoch,
                request: SocketRequestPolicy(
                    socketPath: socketPath,
                    accessMode: accessMode,
                    requiresPasswordAuthentication: accessMode.requiresPasswordAuth
                )
            )
        }
    }

    private nonisolated func unregisterUnixClient(_ clientSocket: Int32) {
        withListenerState {
            _ = registeredUnixClientFDs.remove(clientSocket)
        }
    }

    private nonisolated func isUnixClientPolicyCurrent(
        _ policy: UnixClientPolicy,
        clientSocket: Int32
    ) -> Bool {
        withListenerState {
            guard isRunning,
                  registeredUnixClientFDs.contains(clientSocket),
                  policy.clientGeneration == clientAuthorizationGeneration,
                  policy.request.socketPath == socketPath,
                  policy.request.accessMode == accessMode else {
                return false
            }
            return !policy.request.requiresPasswordAuthentication || policy.authEpoch == authCredentialEpoch
        }
    }

    private nonisolated func socketControlPasswordDidChange() {
        withListenerState {
            authCredentialEpoch &+= 1
            if accessMode.requiresPasswordAuth {
                invalidateUnixClientsLocked()
            }
        }
    }

    #if DEBUG
    nonisolated func setSocketPasswordCredentialSourceForTesting(
        _ source: SocketPasswordCredentialSource?
    ) {
        withListenerState {
            socketPasswordCredentialSource = source ?? .live
        }
    }

    nonisolated func setSocketPeerPIDProviderForTesting(
        _ provider: (@Sendable (Int32) -> pid_t?)?
    ) {
        withListenerState {
            socketPeerPIDProviderForTesting = provider
        }
    }
    #endif

    nonisolated func activeSocketPath(preferredPath: String) -> String {
        let snapshot = listenerStateSnapshot()
        if snapshot.isRunning || snapshot.acceptLoopAlive || snapshot.listenerStartInProgress || snapshot.serverSocket >= 0 {
            return snapshot.socketPath
        }
        return preferredPath
    }

    private nonisolated func shouldContinueAcceptLoop(generation: UInt64) -> Bool {
        withListenerState {
            isRunning && generation == activeAcceptLoopGeneration
        }
    }

    nonisolated static func shouldSuppressSocketCommandActivation() -> Bool {
        (Thread.current.threadDictionary[socketCommandActiveThreadKey] as? NSNumber)?.boolValue ?? false
    }

    nonisolated static func socketCommandAllowsInAppFocusMutations() -> Bool {
        (Thread.current.threadDictionary[socketCommandFocusAllowanceThreadKey] as? NSNumber)?.boolValue ?? false
    }

    nonisolated func socketCommandAllowsInAppFocusMutations() -> Bool {
        Self.socketCommandAllowsInAppFocusMutations()
    }

    nonisolated func v2FocusAllowed(requested: Bool = true) -> Bool {
        requested && socketCommandAllowsInAppFocusMutations()
    }

    func v2MaybeFocusWindow(for tabManager: TabManager) {
        guard socketCommandAllowsInAppFocusMutations(),
              let windowId = v2ResolveWindowId(tabManager: tabManager) else { return }
        _ = AppDelegate.shared?.focusMainWindow(windowId: windowId)
        setActiveTabManager(tabManager)
    }

    func v2MaybeSelectWorkspace(_ tabManager: TabManager, workspace: Workspace) {
        guard socketCommandAllowsInAppFocusMutations() else { return }
        if tabManager.selectedTabId != workspace.id {
            tabManager.selectWorkspace(workspace)
        }
    }

    private static func socketCommandAllowsInAppFocusMutations(commandKey: String) -> Bool {
        return focusIntentV2Methods.contains(commandKey)
    }

    private nonisolated static func withSocketCommandThreadState<T>(
        inCommand: Bool,
        allowsFocusMutation: Bool,
        _ body: () -> T
    ) -> T {
        let threadDictionary = Thread.current.threadDictionary
        let keys = [socketCommandActiveThreadKey, socketCommandFocusAllowanceThreadKey]
        let previousValues = keys.map { threadDictionary[$0] }
        threadDictionary[socketCommandActiveThreadKey] = inCommand
        threadDictionary[socketCommandFocusAllowanceThreadKey] = allowsFocusMutation
        defer {
            // Assigning nil removes the key, so an outermost scope leaves no marker behind.
            for (key, previousValue) in zip(keys, previousValues) { threadDictionary[key] = previousValue }
        }
        return body()
    }

    private func withSocketCommandPolicy<T>(commandKey: String, _ body: () -> T) -> T {
        let allowsFocusMutation = Self.socketCommandAllowsInAppFocusMutations(commandKey: commandKey)
        _ = Self.v2TakeSelectorResolutionFailure()
        return Self.withSocketCommandThreadState(inCommand: true, allowsFocusMutation: allowsFocusMutation, body)
    }

#if DEBUG
    static func debugSocketCommandPolicySnapshot(
        commandKey: String
    ) -> (insideSuppressed: Bool, insideAllowsFocus: Bool, outsideSuppressed: Bool, outsideAllowsFocus: Bool) {
        var insideSuppressed = false
        var insideAllowsFocus = false
        _ = Self.shared.withSocketCommandPolicy(commandKey: commandKey) {
            insideSuppressed = Self.shouldSuppressSocketCommandActivation()
            insideAllowsFocus = Self.socketCommandAllowsInAppFocusMutations()
            return 0
        }
        return (
            insideSuppressed: insideSuppressed,
            insideAllowsFocus: insideAllowsFocus,
            outsideSuppressed: Self.shouldSuppressSocketCommandActivation(),
            outsideAllowsFocus: Self.socketCommandAllowsInAppFocusMutations()
        )
    }
#endif

    nonisolated static func shouldReplaceStatusEntry(
        current: SidebarStatusEntry?,
        key: String,
        value: String,
        icon: String?,
        color: String?,
        url: URL?,
        priority: Int,
        format: SidebarMetadataFormat
    ) -> Bool {
        guard let current else { return true }
        return current.key != key ||
            current.value != value ||
            current.icon != icon ||
            current.color != color ||
            current.url != url ||
            current.priority != priority ||
            current.format != format
    }

    nonisolated static func shouldReplaceMetadataBlock(
        current: SidebarMetadataBlock?,
        key: String,
        markdown: String,
        priority: Int
    ) -> Bool {
        guard let current else { return true }
        return current.key != key || current.markdown != markdown || current.priority != priority
    }

    nonisolated static func shouldReplaceProgress(
        current: SidebarProgressState?,
        value: Double,
        label: String?
    ) -> Bool {
        guard let current else { return true }
        return current.value != value || current.label != label
    }

    nonisolated static func shouldReplacePullRequest(
        current: SidebarPullRequestState?,
        number: Int,
        label: String,
        url: URL,
        status: SidebarPullRequestStatus,
        branch: String?,
        checks: SidebarPullRequestChecksStatus?
    ) -> Bool {
        guard let current else { return true }
        let normalizedBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBranch: String? = {
            if let normalizedBranch, !normalizedBranch.isEmpty {
                return normalizedBranch
            }
            guard current.number == number,
                  current.label == label,
                  current.url == url,
                  current.status == status else {
                return nil
            }
            return current.branch
        }()
        let effectiveChecks: SidebarPullRequestChecksStatus? = {
            if let checks {
                return checks
            }
            guard current.number == number,
                  current.label == label,
                  current.url == url,
                  current.status == status else {
                return nil
            }
            return current.checks
        }()
        return current.number != number
            || current.label != label
            || current.url != url
            || current.status != status
            || current.branch != effectiveBranch
            || current.checks != effectiveChecks
    }

    private struct SocketSurfaceKey: Hashable {
        let workspaceId: UUID
        let panelId: UUID
    }

    // `internal` (not `private`) so the dedup logic can be exercised by
    // `TerminalControllerSocketSecurityTests` via `@testable import` (regression #6618).
    final class SocketFastPathState: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.darkroom.programa.socket-fast-path")
        private var lastReportedShellStates: [SocketSurfaceKey: Workspace.PanelShellActivityState] = [:]
        private let maxTrackedShellStates = 4096

        /// Returns `true` when the incoming state differs from the last *applied* state,
        /// meaning the report is worth dispatching to the main thread.
        ///
        /// This method only reads the dedup dict; it does NOT record the new state.
        /// Call `recordShellActivity` after the update is confirmed applied on the main
        /// thread so that a failed apply (panel absent) never suppresses the next
        /// identical report.
        func shouldPublishShellActivity(
            workspaceId: UUID,
            panelId: UUID,
            state: Workspace.PanelShellActivityState
        ) -> Bool {
            let key = SocketSurfaceKey(workspaceId: workspaceId, panelId: panelId)
            return queue.sync {
                lastReportedShellStates[key] != state
            }
        }

        /// Records that the given state was successfully applied to the given panel.
        /// Must be called only when `updateSurfaceShellActivity` returned `true`.
        func recordShellActivity(
            workspaceId: UUID,
            panelId: UUID,
            state: Workspace.PanelShellActivityState
        ) {
            let key = SocketSurfaceKey(workspaceId: workspaceId, panelId: panelId)
            queue.async {
                if self.lastReportedShellStates.count >= self.maxTrackedShellStates {
                    self.lastReportedShellStates.removeAll(keepingCapacity: true)
                }
                self.lastReportedShellStates[key] = state
            }
        }
    }

    nonisolated static let socketFastPathState = SocketFastPathState()

    nonisolated static func normalizedExportedScreenPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed),
           url.isFileURL,
           !url.path.isEmpty {
            return url.path
        }
        return trimmed.hasPrefix("/") ? trimmed : nil
    }

    nonisolated static func shouldRemoveExportedScreenFile(
        fileURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> Bool {
        let standardizedFile = fileURL.standardizedFileURL
        let temporary = temporaryDirectory.standardizedFileURL
        return standardizedFile.path.hasPrefix(temporary.path + "/")
    }

    nonisolated static func shouldRemoveExportedScreenDirectory(
        fileURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> Bool {
        let directory = fileURL.deletingLastPathComponent().standardizedFileURL
        let temporary = temporaryDirectory.standardizedFileURL
        return directory.path.hasPrefix(temporary.path + "/")
    }

    nonisolated static func parseReportedShellActivityState(
        _ rawState: String
    ) -> Workspace.PanelShellActivityState? {
        switch rawState.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "prompt", "idle":
            return .promptIdle
        case "running", "busy", "command":
            return .commandRunning
        case "unknown", "clear":
            return .unknown
        default:
            return nil
        }
    }

    /// Validates and canonicalizes the optional `reason` argument to `surface.ports_kick`
    /// so a caller that sends a typo gets `invalid_params` instead of a silent no-op; the
    /// response echoes back the canonical value. The value is part of the socket contract
    /// only for that validation and echo — it does not select a scan strategy.
    nonisolated static func normalizedPortScanKickReason(_ rawReason: String) -> String? {
        switch rawReason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "command", "running", "foreground", "start":
            return "command"
        case "refresh", "prompt", "idle":
            return "refresh"
        default:
            return nil
        }
    }

    /// Update which window's TabManager receives socket commands.
    /// This is used when the user switches between multiple terminal windows.
    func setActiveTabManager(_ tabManager: TabManager?) {
        self.tabManager = tabManager
    }

    // MARK: - Process Ancestry Check

    /// Get the peer PID of a connected Unix domain socket using LOCAL_PEERPID.
    nonisolated func getPeerPid(_ socket: Int32) -> pid_t? {
        #if DEBUG
        if let provider = withListenerState({ socketPeerPIDProviderForTesting }) {
            return provider(socket)
        }
        #endif
        var pid: pid_t = 0
        var pidSize = socklen_t(MemoryLayout<pid_t>.size)
        let result = getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidSize)
        if result != 0 || pid <= 0 {
            return nil
        }
        return pid
    }

    /// Root pids this app adopted from escrow.
    ///
    /// A revived session's child was forked by a *previous* app process; when
    /// that process exits the child is reparented to launchd, so its ancestry
    /// can never reach `myPid` and `isDescendant` below would reject every
    /// command sent from inside that pane for the life of the session (#286).
    /// Treating the adopted child as an additional ancestry root keeps
    /// `programaOnly` meaning "processes Programa owns" — it does not widen the
    /// mode to every process running as this user, which is the boundary
    /// `programaOnly` exists to be stricter than.
    ///
    /// Entries are added when a surface is revived and removed when it is torn
    /// down, so a recycled pid cannot stay authorized past its session.
    private nonisolated static let revivedRootsLock = NSLock()
    private nonisolated(unsafe) static var revivedRoots: Set<pid_t> = []

    nonisolated static func registerRevivedRoot(_ pid: pid_t) {
        guard pid > 1 else { return }
        revivedRootsLock.lock()
        defer { revivedRootsLock.unlock() }
        revivedRoots.insert(pid)
    }

    nonisolated static func unregisterRevivedRoot(_ pid: pid_t) {
        guard pid > 1 else { return }
        revivedRootsLock.lock()
        defer { revivedRootsLock.unlock() }
        revivedRoots.remove(pid)
    }

    nonisolated static func isRevivedRoot(_ pid: pid_t) -> Bool {
        revivedRootsLock.lock()
        defer { revivedRootsLock.unlock() }
        return revivedRoots.contains(pid)
    }

    /// Check if `pid` is a descendant of this process by walking the process tree.
    func isDescendant(_ pid: pid_t) -> Bool {
        var current = pid
        // Walk up to 128 levels to avoid infinite loops from kernel bugs
        for _ in 0..<128 {
            if current == myPid || Self.isRevivedRoot(current) {
                return true
            }
            if current <= 1 {
                return false
            }
            let parent = Self.parentPid(of: current)
            if parent == current || parent < 0 {
                return false
            }
            current = parent
        }
        return false
    }

    /// Get the parent PID of a process using sysctl.
    nonisolated static func parentPid(of pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else {
            return -1
        }
        return info.kp_eproc.e_ppid
    }

    nonisolated static func acceptErrorClassification(errnoCode: Int32) -> String {
        switch errnoCode {
        case EINTR, ECONNABORTED, EAGAIN, EWOULDBLOCK:
            return "immediate_retry"
        case EMFILE, ENFILE, ENOBUFS, ENOMEM:
            return "resource_pressure"
        case EBADF, EINVAL, ENOTSOCK:
            return "fatal"
        default:
            return "retry_with_backoff"
        }
    }

    nonisolated static func shouldRearmListenerForAcceptError(errnoCode: Int32) -> Bool {
        acceptErrorClassification(errnoCode: errnoCode) == "fatal"
    }

    nonisolated static func shouldRetryAcceptImmediately(errnoCode: Int32) -> Bool {
        acceptErrorClassification(errnoCode: errnoCode) == "immediate_retry"
    }

    nonisolated static func shouldRearmForConsecutiveAcceptFailures(consecutiveFailures: Int) -> Bool {
        consecutiveFailures >= acceptFailureRearmThreshold
    }

    nonisolated static func acceptFailureBackoffMilliseconds(consecutiveFailures: Int) -> Int {
        guard consecutiveFailures > 0 else { return 0 }
        var delay = acceptFailureBaseBackoffMs
        var remaining = consecutiveFailures - 1
        while remaining > 0 {
            if delay >= acceptFailureMaxBackoffMs {
                return acceptFailureMaxBackoffMs
            }
            delay = min(delay * 2, acceptFailureMaxBackoffMs)
            remaining -= 1
        }
        return delay
    }

    nonisolated static func acceptFailureRearmDelayMilliseconds(consecutiveFailures: Int) -> Int {
        max(
            acceptFailureBackoffMilliseconds(consecutiveFailures: consecutiveFailures),
            acceptFailureMinimumRearmDelayMs
        )
    }

    nonisolated static func acceptFailureRecoveryAction(
        errnoCode: Int32,
        consecutiveFailures: Int
    ) -> AcceptFailureRecoveryAction {
        let classification = acceptErrorClassification(errnoCode: errnoCode)
        if classification == "immediate_retry" {
            return .retryImmediately
        }

        if classification == "fatal"
            || shouldRearmForConsecutiveAcceptFailures(consecutiveFailures: consecutiveFailures) {
            return .rearmAfterDelay(
                delayMs: acceptFailureRearmDelayMilliseconds(
                    consecutiveFailures: consecutiveFailures
                )
            )
        }

        return .resumeAfterDelay(
            delayMs: acceptFailureBackoffMilliseconds(
                consecutiveFailures: consecutiveFailures
            )
        )
    }

    nonisolated static func shouldUnlinkSocketPathAfterAcceptLoopCleanup(
        pathMatches: Bool,
        isRunning: Bool,
        activeGeneration: UInt64,
        listenerStartInProgress: Bool
    ) -> Bool {
        guard pathMatches else { return false }
        guard !listenerStartInProgress else { return false }
        return !isRunning && activeGeneration == 0
    }

    private nonisolated static func unixSocketAddress(path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let maxLength = unixSocketPathMaxLength + 1
        var didFit = false
        path.withCString { source in
            let sourceLength = strlen(source)
            guard sourceLength < maxLength else { return }

            _ = withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
                buffer.initializeMemory(as: UInt8.self, repeating: 0)
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
                let destination = UnsafeMutableRawPointer(pathPtr).assumingMemoryBound(to: CChar.self)
                strncpy(destination, source, maxLength - 1)
            }
            didFit = true
        }
        return didFit ? addr : nil
    }

    private nonisolated static func bindUnixSocket(_ socket: Int32, path: String) -> Int32? {
        guard var addr = unixSocketAddress(path: path) else { return nil }
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(socket, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private nonisolated static func makeSocketTimeout(_ timeout: TimeInterval) -> timeval {
        let normalizedTimeout = max(timeout, 0)
        let seconds = floor(normalizedTimeout)
        let microseconds = (normalizedTimeout - seconds) * 1_000_000
        return timeval(tv_sec: Int(seconds), tv_usec: Int32(microseconds.rounded()))
    }

    private nonisolated static func configureSocketTimeouts(
        _ fd: Int32,
        timeout: TimeInterval,
        options: [Int32] = [SO_RCVTIMEO, SO_SNDTIMEO]
    ) {
        var socketTimeout = makeSocketTimeout(timeout)
        for option in options {
            _ = withUnsafePointer(to: &socketTimeout) { ptr in
                setsockopt(fd, SOL_SOCKET, option, ptr, socklen_t(MemoryLayout<timeval>.size))
            }
        }
    }

    private nonisolated static func bindListenerSocket(_ socket: Int32, path: String) -> SocketBindAttemptResult {
        if let errnoCode = ensureSocketParentDirectoryExists(path: path) {
            return .failure(path: path, stage: "create_directory", errnoCode: errnoCode)
        }
        // Another running app (a second build, a bench, a tagged app on the default path) may be
        // serving this path; unlinking it would silently cut that app's CLI and agent hooks off.
        // Only a path proven stale or missing is unlinked. An inconclusive probe (EMFILE, EACCES,
        // a listener owned by another uid) fails as a bind error so the default path falls back.
        switch UnixDomainFDPassing.probeConnection(to: path) {
        case .stale, .missing:
            break
        case .live(let probeFD):
            close(probeFD)
            return .failure(path: path, stage: "bind", errnoCode: EADDRINUSE)
        case .indeterminate(let probeErrno):
            return .failure(path: path, stage: "bind", errnoCode: probeErrno)
        }
        if unlink(path) != 0, errno != ENOENT {
            return .failure(path: path, stage: "unlink", errnoCode: errno)
        }

        guard let bindResult = bindUnixSocket(socket, path: path) else {
            return .pathTooLong(path: path)
        }
        guard bindResult >= 0 else {
            return .failure(path: path, stage: "bind", errnoCode: errno)
        }
        return .success(path: path)
    }

    private nonisolated static func ensureSocketParentDirectoryExists(path: String) -> Int32? {
        let parentURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return nil
        } catch let error as NSError {
            if error.domain == NSPOSIXErrorDomain {
                return Int32(error.code)
            }
            return EIO
        }
    }

    nonisolated static func fallbackSocketPathAfterBindFailure(
        requestedPath: String,
        stage: String,
        errnoCode: Int32,
        currentUserID: uid_t = getuid()
    ) -> String? {
        guard requestedPath == SocketControlSettings.stableDefaultSocketPath else {
            return nil
        }

        switch stage {
        case "unlink" where errnoCode == EACCES || errnoCode == EPERM:
            return SocketControlSettings.userScopedStableSocketPath(currentUserID: currentUserID)
        case "bind" where errnoCode == EACCES || errnoCode == EPERM || errnoCode == EADDRINUSE:
            return SocketControlSettings.userScopedStableSocketPath(currentUserID: currentUserID)
        default:
            return nil
        }
    }

    func start(tabManager: TabManager, socketPath: String, accessMode: SocketControlMode) {
        start(tabManager: tabManager, socketPath: socketPath, accessMode: accessMode, rearmGeneration: nil)
    }

    private func start(tabManager: TabManager, socketPath: String, accessMode: SocketControlMode, rearmGeneration: UInt64?) {
        self.tabManager = tabManager
        if accessMode == .password {
            SocketControlPasswordStore.ensurePasswordIfNeeded()
        }

        // Screen-manifest agent detection (docs/plans/screen-manifest-detection.md): lazily
        // starts its own background sampling thread, independent of the socket listener below --
        // this is simply a convenient, always-reached app-bootstrap point to kick it off once.
        AgentScreenDetectionEngine.shared.startIfNeeded()

        let reusedListener = withListenerState {
            rearmGeneration == nil && isRunning
                && self.socketPath == socketPath
                && self.accessMode == accessMode
                && acceptLoopAlive
        }

        if reusedListener {
            applySocketPermissions()
            return
        }

        var activeSocketPath = socketPath
        guard let reservation = withListenerState({ () -> (generation: UInt64, socket: Int32, path: String)? in
            if let rearmGeneration, pendingAcceptLoopRearmGeneration != rearmGeneration { return nil }
            let previousSocket = serverSocket
            let previousPath = self.socketPath
            invalidateUnixClientsLocked()
            self.socketPath = activeSocketPath
            self.accessMode = accessMode
            nextAcceptLoopGeneration &+= 1
            listenerState = .starting(nextAcceptLoopGeneration)
            return (nextAcceptLoopGeneration, previousSocket, previousPath)
        }) else { return }
        let generation = reservation.generation
        if reservation.socket >= 0 {
            close(reservation.socket)
            unlink(reservation.path)
        }
        var listenerActivated = false
        defer {
            if !listenerActivated {
                withListenerState {
                    if case .starting(generation) = listenerState {
                        listenerState = .stopped
                    }
                }
            }
        }

        let newServerSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard newServerSocket >= 0 else {
            return reportListenerStartFailure(path: activeSocketPath, stage: "socket", errnoCode: errno)
        }

        var bindAttempt = Self.bindListenerSocket(newServerSocket, path: activeSocketPath)
        if case .failure(let failedPath, let failedStage, let failedErrnoCode) = bindAttempt,
           let fallbackPath = Self.fallbackSocketPathAfterBindFailure(
               requestedPath: failedPath,
               stage: failedStage,
               errnoCode: failedErrnoCode
           ),
           fallbackPath != failedPath {
            activeSocketPath = fallbackPath
            withListenerState {
                if case .starting(generation) = listenerState { self.socketPath = activeSocketPath }
            }
            bindAttempt = Self.bindListenerSocket(newServerSocket, path: activeSocketPath)
        }

        switch bindAttempt {
        case .success(let boundPath):
            activeSocketPath = boundPath
            withListenerState {
                if case .starting(generation) = listenerState { self.socketPath = activeSocketPath }
            }
        case .pathTooLong(let failedPath):
            close(newServerSocket)
            return reportListenerStartFailure(path: failedPath, stage: "path_too_long", errnoCode: ENAMETOOLONG)
        case .failure(let failedPath, let failedStage, let failedErrnoCode):
            close(newServerSocket)
            return reportListenerStartFailure(path: failedPath, stage: failedStage, errnoCode: failedErrnoCode)
        }

        applySocketPermissions()

        guard listen(newServerSocket, Self.socketListenBacklog) >= 0 else {
            let listenErrno = errno
            close(newServerSocket)
            return reportListenerStartFailure(path: activeSocketPath, stage: "listen", errnoCode: listenErrno)
        }

        let activated = withListenerState {
            guard case .starting(generation) = listenerState else { return false }
            listenerState = .listening(socket: newServerSocket, generation: generation)
            return true
        }
        guard activated else {
            close(newServerSocket)
            withListenerState {
                if case .stopped = listenerState { unlink(activeSocketPath) }
            }
            return
        }
        SocketControlSettings.recordLastSocketPath(activeSocketPath)
        listenerActivated = true
        let listenerSocket = newServerSocket
        dilog("socket.listener", "start path=\(activeSocketPath) accessMode=\(accessMode)")
        NotificationCenter.default.post(
            name: .socketListenerDidStart,
            object: self,
            userInfo: ["path": activeSocketPath]
        )
        SeatPluginHost.shared.startWithBuiltInPlugins()
        UltronTaskQueueStore.shared.onEnvelope = { SeatPluginHost.shared.dispatch($0) }
        UltronSSEServer.shared.start(socketPath: activeSocketPath)
        UltronTaskQueueStore.shared.recordEnvelope(UltronEventEnvelope(
            source: "programa.health",
            kind: .healthChange,
            status: "ok",
            title: "Programa socket listener started",
            body: nil,
            links: ["socketPath": activeSocketPath]
        ))

        // Wire batched port scanner results back to workspace state.
        _ = PortsHubStore.shared  // subscribes itself to the scanner's process callbacks
        PortScanner.shared.onPortsUpdated = { [weak self] workspaceId, panelId, ports in
            guard let self, let tabManager = self.tabManager else { return }
            guard let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else { return }
            let validSurfaceIds = Set(workspace.panels.keys)
            guard validSurfaceIds.contains(panelId) else { return }
            let newValue = ports.isEmpty ? nil : ports
            guard workspace.surfaceListeningPorts[panelId] != newValue else { return }
            workspace.surfaceListeningPorts[panelId] = newValue
            workspace.recomputeListeningPorts()
        }
        PortScanner.shared.onPanelForegroundCommandsUpdated = { workspaceId, panelId, commands, processIDs in
            AgentScreenDetectionEngine.shared.noteForegroundCommands(
                workspaceId: workspaceId, panelId: panelId, commands: commands, processIDs: processIDs
            )
            // Every scan, so a `run-job` wrapper that died without its final report is noticed.
            AppDelegate.shared?.workspaceFor(tabId: workspaceId)?.reapAbandonedTrackedJobs()
        }
        PortScanner.shared.onAgentPortsUpdated = { [weak self] workspaceId, ports in
            guard let self, let tabManager = self.tabManager else { return }
            guard let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else { return }
            if workspace.agentListeningPorts != ports {
                workspace.agentListeningPorts = ports
                workspace.recomputeListeningPorts()
            }
        }
        PortScanner.shared.agentPIDsProvider = { [weak self] workspaceIds in
            guard let self, let tabManager = self.tabManager else { return [:] }
            var pidsByWorkspace: [UUID: Set<Int>] = [:]
            for workspaceId in workspaceIds {
                guard let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else { continue }
                let pids = Set(workspace.agentPIDs.values.compactMap { $0 > 0 ? Int($0) : nil })
                if !pids.isEmpty {
                    pidsByWorkspace[workspaceId] = pids
                }
            }
            return pidsByWorkspace
        }

        Thread.detachNewThread { [weak self] in
            self?.acceptLoop(listenerSocket: listenerSocket, generation: generation)
        }
    }

    private func reportListenerStartFailure(path: String, stage: String, errnoCode: Int32) {
        NSLog("TerminalController: socket listener failed path=%@ stage=%@ errno=%d", path, stage, errnoCode)
        let error = "\(stage): \(String(cString: strerror(errnoCode)))"
        NotificationCenter.default.post(name: .socketListenerDidFail, object: self, userInfo: ["path": path, "error": error])
    }

    nonisolated func socketListenerHealth(expectedSocketPath: String) -> SocketListenerHealth {
        let snapshot = listenerStateSnapshot()
        let pathMatches = snapshot.socketPath == expectedSocketPath

        var st = stat()
        let exists = lstat(expectedSocketPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK

        return SocketListenerHealth(
            isRunning: snapshot.isRunning,
            acceptLoopAlive: snapshot.acceptLoopAlive,
            socketPathMatches: pathMatches,
            socketPathExists: exists
        )
    }

    nonisolated static func probeSocketPing(at socketPath: String, timeout: TimeInterval) -> String? {
        struct PingResponse: Decodable {
            struct Result: Decodable {
                let pong: Bool
            }
            let id: String
            let ok: Bool
            let result: Result
        }

        let requestId = UUID().uuidString
        let request = "{\"id\":\"\(requestId)\",\"method\":\"system.ping\",\"params\":{}}"
        guard let response = probeSocketCommand(request, at: socketPath, timeout: timeout) else { return nil }
        guard let decoded = try? JSONDecoder().decode(PingResponse.self, from: Data(response.utf8)),
              decoded.id == requestId, decoded.ok, decoded.result.pong else {
            // Preserve server diagnostics without accepting a legacy plain-text
            // PONG as if it were a validated v2 response.
            return response == "PONG" ? "invalid_response: \(response)" : response
        }
        return "PONG"
    }

    nonisolated static func probeSocketCommand(
        _ command: String,
        at socketPath: String,
        timeout: TimeInterval
    ) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        Self.configureSocketTimeouts(fd, timeout: timeout)

#if os(macOS)
        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) { ptr in
            setsockopt(
                fd,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                ptr,
                socklen_t(MemoryLayout<Int32>.size)
            )
        }
#endif

        var addr = sockaddr_un()
        memset(&addr, 0, MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)

        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= maxLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            memset(raw, 0, maxLen)
            for index in 0..<pathBytes.count {
                raw[index] = pathBytes[index]
            }
        }

        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 0
        let addrLen = socklen_t(pathOffset + pathBytes.count)
#if os(macOS)
        addr.sun_len = UInt8(min(Int(addrLen), 255))
#endif

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connect(fd, sockaddrPtr, addrLen)
            }
        }
        guard connectResult == 0 else { return nil }

        let payload = command + "\n"
        let wroteAll = payload.withCString { cString in
            var remaining = strlen(cString)
            var pointer = UnsafeRawPointer(cString)
            while remaining > 0 {
                let written = write(fd, pointer, remaining)
                if written <= 0 { return false }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
            return true
        }
        guard wroteAll else { return nil }

        var buffer = [UInt8](repeating: 0, count: 4096)
        var response = ""

        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                let readErrno = errno
                if readErrno == EAGAIN || readErrno == EWOULDBLOCK {
                    break
                }
                return nil
            }
            if count == 0 {
                break
            }
            if let chunk = String(bytes: buffer[0..<count], encoding: .utf8) {
                response.append(chunk)
                if let newlineIndex = response.firstIndex(of: "\n") {
                    return String(response[..<newlineIndex])
                }
            }
        }

        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated func stop() {
        let (socketToClose, socketPathToUnlink) = withListenerState {
            let socketToClose = serverSocket
            listenerState = .stopped
            invalidateUnixClientsLocked()
            if socketToClose >= 0 { unlink(socketPath) }
            return (socketToClose, socketPath)
        }
        dilog("socket.listener", "stop path=\(socketPathToUnlink)")
        UltronSSEServer.shared.stop()
        SeatPluginHost.shared.stop()
        // Only the listener that bound the path may unlink it. `socketPath` holds the stable
        // default until `start` binds, so an instance that never listened (a launch whose window
        // never appeared) would otherwise delete another running app's socket on quit.
        guard socketToClose >= 0 else { return }
        close(socketToClose)
    }

    private nonisolated func unlinkSocketPathIfListenerStillInactive(_ path: String) {
        withListenerState {
            if Self.shouldUnlinkSocketPathAfterAcceptLoopCleanup(
                pathMatches: socketPath == path,
                isRunning: isRunning,
                activeGeneration: activeAcceptLoopGeneration,
                listenerStartInProgress: listenerStartInProgress
            ) { unlink(path) }
        }
    }

    private func applySocketPermissions() {
        let (currentSocketPath, permissions) = withListenerState {
            (socketPath, mode_t(accessMode.socketFilePermissions))
        }
        if chmod(currentSocketPath, permissions) != 0 {
            NSLog("TerminalController: Failed to set socket permissions to %@ for %@", String(permissions, radix: 8), currentSocketPath)
        }
    }

    private func passwordAuthRequiredResponse(for command: String) -> String {
        let message = "Authentication required. Send auth <password> first."
        guard command.hasPrefix("{"),
              let data = command.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return "ERROR: Authentication required — send auth <password> first"
        }
        let id = dict["id"]
        return v2Error(id: id, code: "auth_required", message: message)
    }

    private func passwordLoginV2ResponseIfNeeded(
        for command: String,
        authenticated: inout Bool,
        failureLimiter: inout SocketAuthFailureLimiter
    ) -> String? {
        guard let (id, outcome) = SocketPasswordLogin.evaluate(
            command,
            credentials: { withListenerState { socketPasswordCredentialSource } },
            limiter: &failureLimiter
        ) else { return nil }
        switch outcome {
        case .invalidParams:
            return v2Error(id: id, code: "invalid_params", message: "auth.login requires params.password")
        case .unconfigured:
            return v2Error(
                id: id,
                code: "auth_unconfigured",
                message: "Password mode is enabled but no socket password is configured in Settings."
            )
        case .failed, .rateLimited:
            return v2Error(id: id, code: "auth_failed", message: outcome.rejectionMessage)
        case .succeeded:
            authenticated = true
            return v2Ok(id: id, result: ["authenticated": true])
        }
    }

    private static let ownPaneShellTelemetryMethods: Set<String> = [
        "surface.report_shell_state",
        "surface.ports_kick",
    ]

    /// Allows an unauthenticated descendant shell in password mode to emit its own pane's
    /// high-frequency telemetry only when the peer's controlling TTY matches the live target
    /// surface's PTY and remains bound to that same live surface instance.
    private func isOwnPaneShellTelemetryCommand(
        _ command: String,
        peerTTYDevice: UInt32,
        boundSurfaceToken: inout UInt?
    ) -> Bool {
        guard command.hasPrefix("{"),
              let data = command.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any],
              let method = dict["method"] as? String,
              Self.ownPaneShellTelemetryMethods.contains(method),
              let params = dict["params"] as? [String: Any],
              let surfaceId = v2CachedUUID(params, "surface_id"),
              let identity = TerminalSurfaceRegistry.shared.runtimeSurfaceTTYIdentity(for: surfaceId),
              identity.ttyDevice == peerTTYDevice else {
            return false
        }
        if let existingToken = boundSurfaceToken {
            return existingToken == identity.surfaceToken
        }
        boundSurfaceToken = identity.surfaceToken
        return true
    }

    private func authResponseIfNeeded(
        for command: String,
        authenticated: inout Bool,
        failureLimiter: inout SocketAuthFailureLimiter,
        requestPolicy: SocketRequestPolicy,
        peerTTYDevice: UInt32? = nil,
        boundSurfaceToken: inout UInt?
    ) -> String? {
        guard requestPolicy.requiresPasswordAuthentication else {
            return nil
        }
        if let v2Response = passwordLoginV2ResponseIfNeeded(
            for: command,
            authenticated: &authenticated,
            failureLimiter: &failureLimiter
        ) {
            return v2Response
        }
        if !authenticated {
            if let peerTTYDevice,
               isOwnPaneShellTelemetryCommand(
                   command,
                   peerTTYDevice: peerTTYDevice,
                   boundSurfaceToken: &boundSurfaceToken
               ) {
                return nil
            }
            return passwordAuthRequiredResponse(for: command)
        }
        return nil
    }

    private nonisolated func acceptLoop(listenerSocket: Int32, generation: UInt64) {
        let armedAcceptLoop = withListenerState {
            guard case .listening(listenerSocket, generation) = listenerState else { return false }
            listenerState = .accepting(socket: listenerSocket, generation: generation)
            return true
        }
        guard armedAcceptLoop else {
            return
        }

        var exitReason = "stopped"
        var resumeRequested = false

        defer {
            let cleanup = withListenerState {
                guard generation == activeAcceptLoopGeneration else {
                    return (
                        shouldCaptureExit: false,
                        socketToClose: Int32(-1),
                        pathToUnlink: nil as String?
                    )
                }

                if resumeRequested && exitReason == "accept_backoff_resume" {
                    return (
                        shouldCaptureExit: false,
                        socketToClose: Int32(-1),
                        pathToUnlink: nil as String?
                    )
                }

                if isRunning && exitReason == "stopped" {
                    exitReason = "unexpected_loop_exit"
                }
                let shouldCaptureExit = exitReason != "stopped"

                let rearmRequested = pendingAcceptLoopRearmGeneration == generation
                let socketToClose = serverSocket == listenerSocket ? serverSocket : -1
                listenerState = rearmRequested ? .waitingToRearm(generation) : .stopped
                invalidateUnixClientsLocked()

                var pathToUnlink: String?
                if socketToClose >= 0 {
                    if shouldCaptureExit {
                        pathToUnlink = socketPath
                    }
                }
                return (shouldCaptureExit, socketToClose, pathToUnlink)
            }

            if cleanup.socketToClose >= 0 {
                close(cleanup.socketToClose)
            }
            if let pathToUnlink = cleanup.pathToUnlink {
                unlinkSocketPathIfListenerStillInactive(pathToUnlink)
            }

        }

        var consecutiveFailures = 0

        while shouldContinueAcceptLoop(generation: generation) {
            var clientAddr = sockaddr_un()
            var clientAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)

            let clientSocket = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    accept(listenerSocket, sockaddrPtr, &clientAddrLen)
                }
            }

            guard clientSocket >= 0 else {
                if !shouldContinueAcceptLoop(generation: generation) {
                    exitReason = "stopped"
                    break
                }

                let errnoCode = errno

                if Self.shouldRetryAcceptImmediately(errnoCode: errnoCode) {
                    continue
                }

                consecutiveFailures += 1
                let recoveryAction = Self.acceptFailureRecoveryAction(
                    errnoCode: errnoCode,
                    consecutiveFailures: consecutiveFailures
                )

                let shouldRearmForFatalErrno = Self.shouldRearmListenerForAcceptError(errnoCode: errnoCode)

                if case .rearmAfterDelay(let delayMs) = recoveryAction {
                    exitReason = shouldRearmForFatalErrno
                        ? "fatal_accept_error"
                        : "persistent_accept_failures"
                    dilog(
                        "socket.accept",
                        "error classification=\(Self.acceptErrorClassification(errnoCode: errnoCode)) errno=\(errnoCode) action=rearm delayMs=\(delayMs) consecutiveFailures=\(consecutiveFailures)"
                    )
                    withListenerState {
                        guard generation == activeAcceptLoopGeneration else { return }
                        listenerState = .rearming(socket: listenerSocket, generation: generation)
                    }
                    scheduleListenerRearm(
                        generation: generation,
                        delayMs: delayMs
                    )
                    break
                }

                if case .resumeAfterDelay(let delayMs) = recoveryAction {
                    exitReason = "accept_backoff_resume"
                    resumeRequested = true
                    dilog(
                        "socket.accept",
                        "error classification=\(Self.acceptErrorClassification(errnoCode: errnoCode)) errno=\(errnoCode) action=resume delayMs=\(delayMs) consecutiveFailures=\(consecutiveFailures)"
                    )
                    withListenerState {
                        guard generation == activeAcceptLoopGeneration else { return }
                        listenerState = .resuming(socket: listenerSocket, generation: generation)
                    }
                    scheduleAcceptLoopResume(
                        listenerSocket: listenerSocket,
                        generation: generation,
                        delayMs: delayMs
                    )
                    break
                }

                continue
            }

            consecutiveFailures = 0
            // Send-only: a stalled reader (e.g. a suspended watch-events) fails the write and tears
            // down instead of pinning the writer; a receive timeout would drop idle persistent clients.
            Self.configureSocketTimeouts(clientSocket, timeout: Self.clientSendTimeoutSeconds, options: [SO_SNDTIMEO])

            // Capture peer PID immediately — before the client can disconnect.
            // ncat --send-only closes the connection right after writing, so by
            // the time a new thread starts the peer may already be gone. Its start
            // time too, before another process can take a pid freed meanwhile.
            let peerPid = getPeerPid(clientSocket)
            let peer = peerPid.flatMap(PinnedProcess.init(pid:))
            let connectionSource: SocketConnectionSource
            if let policy = registerUnixClient(clientSocket, acceptLoopGeneration: generation) {
                connectionSource = .unix(policy)
            } else {
                connectionSource = .rejectedUnix
            }

            Thread.detachNewThread { [self] in
                handleClient(clientSocket, peerPid: peerPid, peer: peer, source: connectionSource)
            }
        }
    }

    private nonisolated func scheduleAcceptLoopResume(
        listenerSocket: Int32,
        generation: UInt64,
        delayMs: Int
    ) {
        let deadline = DispatchTime.now() + .milliseconds(delayMs)
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            let shouldResume = self.withListenerState {
                guard case .resuming(listenerSocket, generation) = self.listenerState else { return false }
                self.listenerState = .listening(socket: listenerSocket, generation: generation)
                return true
            }
            guard shouldResume else { return }

            Thread.detachNewThread { [weak self] in
                self?.acceptLoop(listenerSocket: listenerSocket, generation: generation)
            }
        }
    }

    private nonisolated func scheduleListenerRearm(
        generation: UInt64,
        delayMs: Int
    ) {
        dilog("socket.accept", "rearm scheduled delayMs=\(delayMs) generation=\(generation)")
        let deadline = DispatchTime.now() + .milliseconds(delayMs)
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            guard let tabManager = self.tabManager else { return }
            guard let restartPolicy = self.withListenerState({ () -> (path: String, mode: SocketControlMode)? in
                guard self.pendingAcceptLoopRearmGeneration == generation else { return nil }
                return (self.socketPath, self.accessMode)
            }) else { return }

            dilog("socket.accept", "rearm executing path=\(restartPolicy.path)")
            self.start(tabManager: tabManager, socketPath: restartPolicy.path, accessMode: restartPolicy.mode, rearmGeneration: generation)
        }
    }

    /// Unix clients carry the listener policy captured when they were accepted.
    func handleClient(_ socket: Int32, peerPid: pid_t? = nil, peer: PinnedProcess? = nil, source: SocketConnectionSource) {
        // Owns this connection's writes (both ordinary v2 responses and any #167 subscription
        // event pushes) and its subscription lifecycle. `teardown()` (which tears down any
        // attached subscription) must run before the fd is closed -- defers unwind LIFO, so the
        // `close(socket)` defer is declared FIRST (runs last) and `connection.teardown()` is
        // declared SECOND (runs first).
        let connection = SocketConnection(socket: socket)
        Self.v2SetCurrentSocketClientFD(socket, peer: peer)  // lets long waits notice a hung-up client
        defer { close(socket) }
        defer { connection.teardown() }

        let peerPidDescription = peerPid.map { String($0) } ?? "unknown"
        let connectionStart = Date()
        var closeReason = "unknown"
        // Every hook call ends in eof, and the CLI's connect-and-hang-up probe ends in
        // access_denied_unverified; logging those rotated real incidents out within a day.
        defer {
            let durationMs = Int(Date().timeIntervalSince(connectionStart) * 1000)
            if durationMs >= 1000 || (closeReason != "eof" && closeReason != "access_denied_unverified") {
                dilog("socket.conn", "close pid=\(peerPidDescription) reason=\(closeReason) durationMs=\(durationMs)")
            }
        }

        let requestPolicy: SocketRequestPolicy
        let unixPolicy: UnixClientPolicy?
        switch source {
        case .unix(let policy):
            requestPolicy = policy.request
            unixPolicy = policy
        case .rejectedUnix:
            closeReason = "listener_stopped"
            return
        }
        defer {
            if unixPolicy != nil {
                unregisterUnixClient(socket)
            }
        }

        if let unixPolicy, !isUnixClientPolicyCurrent(unixPolicy, clientSocket: socket) {
            closeReason = "policy_revoked"
            return
        }

        // In programaOnly mode, verify the connecting process is a descendant of Programa.
        // Password mode skips it on purpose: it exists so external clients (programa-mcp started
        // by another app, scripts) can connect by proving they know the password.
        if unixPolicy != nil, requestPolicy.accessMode == .programaOnly {
            // Use pre-captured peer PID if available (captured in accept loop before
            // the peer can disconnect), falling back to live lookup.
            guard let pid = peerPid ?? getPeerPid(socket) else {
                let msg = "ERROR: Unable to verify client process\n"
                msg.withCString { ptr in _ = write(socket, ptr, strlen(ptr)) }
                closeReason = "access_denied_unverified"
                return
            }
            guard isDescendant(pid) else {
                let msg = "ERROR: Access denied — only processes started inside Programa can connect\n"
                msg.withCString { ptr in _ = write(socket, ptr, strlen(ptr)) }
                closeReason = "access_denied"
                return
            }
        }

        // Shells running inside Programa (including pane-launchd escrowed shells whose ppid is 1)
        // send preexec/precmd telemetry over the local Unix socket; resolve the peer's controlling
        // TTY once per password-mode Unix connection so reports targeting the peer's own pane stay
        // sub-ms without spawning the CLI.
        let peerTTYDevice: UInt32? = {
            guard unixPolicy != nil, requestPolicy.requiresPasswordAuthentication else { return nil }
            guard let pid = peerPid ?? getPeerPid(socket) else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == getuid(),
                  info.e_tdev != 0, info.e_tdev != UInt32.max else { return nil }
            return info.e_tdev
        }()

        // Caps the unterminated (no-newline-yet) line buffer so a client that never sends a
        // newline can't grow `pending` without bound.
        let maxPendingLineBytes = 8 * 1024 * 1024

        var buffer = [UInt8](repeating: 0, count: 4096)
        var pending = Data()
        var authenticated = false
        var boundTelemetrySurfaceToken: UInt?
        var failureLimiter = SocketAuthFailureLimiter()

        connectionLoop: while true {
            let bytesRead = read(socket, &buffer, buffer.count - 1)
            if bytesRead <= 0 {
                if bytesRead == 0 {
                    closeReason = "eof"
                } else {
                    closeReason = "read_error errno=\(errno)"
                }
                break
            }

            pending.append(contentsOf: buffer[0..<bytesRead])

            while let newlineIndex = pending.firstIndex(of: 0x0A) {
                let lineData = Data(pending[..<newlineIndex])
                pending.removeSubrange(...newlineIndex)

                if let unixPolicy, !isUnixClientPolicyCurrent(unixPolicy, clientSocket: socket) {
                    closeReason = "policy_revoked"
                    break connectionLoop
                }

                guard lineData.count <= maxPendingLineBytes else {
                    dilog("socket.conn", "request frame exceeded \(maxPendingLineBytes) bytes; closing")
                    connection.writeLine("{\"ok\":false,\"error\":{\"code\":\"payload_too_large\"}}")
                    closeReason = "payload_too_large"
                    break connectionLoop
                }
                guard let line = String(data: lineData, encoding: .utf8) else {
                    dilog("socket.conn", "request frame contained invalid UTF-8; closing")
                    connection.writeLine(v2Error(id: nil, code: "invalid_utf8", message: "Invalid UTF-8"))
                    closeReason = "invalid_utf8"
                    break connectionLoop
                }
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                if let authResponse = authResponseIfNeeded(
                    for: trimmed,
                    authenticated: &authenticated,
                    failureLimiter: &failureLimiter,
                    requestPolicy: requestPolicy,
                    peerTTYDevice: peerTTYDevice,
                    boundSurfaceToken: &boundTelemetrySurfaceToken
                ) {
                    connection.writeLine(authResponse)
                    if failureLimiter.isExhausted {
                        closeReason = "auth_failed_limit"
                        break connectionLoop
                    }
                    continue
                }

                let response = processCommand(trimmed, connection: connection, requestPolicy: requestPolicy)
                connection.writeLine(response)
            }

            if pending.count > maxPendingLineBytes {
                dilog("socket.conn", "pending line buffer exceeded \(maxPendingLineBytes) bytes; closing")
                connection.writeLine("{\"ok\":false,\"error\":{\"code\":\"payload_too_large\"}}")
                closeReason = "payload_too_large"
                break
            }
        }
        if closeReason == "unknown" {
            closeReason = "listener_stopped"
        }
    }

    private func processCommand(
        _ command: String,
        connection: SocketConnection,
        requestPolicy: SocketRequestPolicy
    ) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Empty command" }

        // Only v2 JSON-RPC is accepted. Stale clients still speaking the v1 line protocol
        // get a terse, identifiable error rather than a confusing JSON parse failure.
        guard trimmed.hasPrefix("{") else {
            return v2Error(
                id: nil,
                code: "v1_removed",
                message: "The v1 line-based socket protocol has been removed. Use the v2 JSON-RPC protocol (see docs/socket-api.md)."
            )
        }

        return processV2Command(trimmed, connection: connection, requestPolicy: requestPolicy)
    }

    // MARK: - V2 JSON Socket Protocol

    private func processV2Command(
        _ jsonLine: String,
        connection: SocketConnection,
        requestPolicy: SocketRequestPolicy
    ) -> String {
        // Socket access-mode gating applies per method name, so parse the JSON
        // request first and then check the allow-list.

        guard let data = jsonLine.data(using: .utf8) else {
            return v2Encode(["ok": false, "error": ["code": "invalid_utf8", "message": "Invalid UTF-8"]])
        }

        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return v2Encode(["ok": false, "error": ["code": "parse_error", "message": "Invalid JSON"]])
        }

        guard let dict = object as? [String: Any] else {
            return v2Encode(["ok": false, "error": ["code": "invalid_request", "message": "Expected JSON object"]])
        }

        let id: Any? = dict["id"]
        let method = (dict["method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let params: [String: Any]
        if let rawParams = dict["params"] {
            guard let objectParams = rawParams as? [String: Any] else {
                return v2Error(id: id, code: "invalid_request", message: "params must be a JSON object")
            }
            params = objectParams
        } else {
            params = [:]
        }

        guard !method.isEmpty else {
            return v2Error(id: id, code: "invalid_request", message: "Missing method")
        }

        return withSocketCommandPolicy(commandKey: method) {
            if let result = AgentRPCDispatcher.dispatch(method: method, params: params, controller: self) {
                return v2Result(id: id, result)
            }
            switch method {
        case "system.ping":
            return v2Ok(id: id, result: ["pong": true])
        case "system.capabilities":
            return v2Ok(id: id, result: v2Capabilities(requestPolicy: requestPolicy))

        case "system.identify":
            return v2Result(id: id, v2Identify(params: params, requestPolicy: requestPolicy))
        case "system.tree":
            return v2Result(id: id, self.v2SystemTree(params: params, requestPolicy: requestPolicy))
        case "browsee.trust_key":
            return v2Result(id: id, v2BrowseeTrustKey(params: params, requestPolicy: requestPolicy))
        case "auth.login":
            return v2Ok(
                id: id,
                result: [
                    "authenticated": true,
                    "required": requestPolicy.requiresPasswordAuthentication
                ]
            )

        // Windows
        case "window.list":
            return v2Result(id: id, self.v2WindowList(params: params))
        case "window.current":
            return v2Result(id: id, self.v2WindowCurrent(params: params))
        case "window.focus":
            return v2Result(id: id, self.v2WindowFocus(params: params))
        case "window.create":
            return v2Result(id: id, self.v2WindowCreate(params: params))
        case "window.close":
            return v2Result(id: id, self.v2WindowClose(params: params))

        // Workspaces
        case "workspace.list":
            return v2Result(id: id, self.v2WorkspaceList(params: params))
        case "workspace.create":
            return v2Result(id: id, self.v2WorkspaceCreate(params: params))
        case "workspace.select":
            return v2Result(id: id, self.v2WorkspaceSelect(params: params))
        case "workspace.current":
            return v2Result(id: id, self.v2WorkspaceCurrent(params: params))
        case "workspace.close":
            return v2Result(id: id, self.v2WorkspaceClose(params: params))
        case "workspace.move_to_window":
            return v2Result(id: id, self.v2WorkspaceMoveToWindow(params: params))
        case "workspace.reorder":
            return v2Result(id: id, self.v2WorkspaceReorder(params: params))
        case "workspace.set_parent":
            return v2Result(id: id, self.v2WorkspaceSetParent(params: params))
        case "workspace.rename":
            return v2Result(id: id, self.v2WorkspaceRename(params: params))
        case "workspace.action":
            return v2Result(id: id, self.v2WorkspaceAction(params: params))
        case "workspace.next":
            return v2Result(id: id, self.v2WorkspaceNext(params: params))
        case "workspace.previous":
            return v2Result(id: id, self.v2WorkspacePrevious(params: params))
        case "workspace.last":
            return v2Result(id: id, self.v2WorkspaceLast(params: params))
        case "workspace.equalize_splits":
            return v2Result(id: id, self.v2WorkspaceEqualizeSplits(params: params))
        case "workspace.set_status":
            return v2Result(id: id, self.v2WorkspaceSetStatus(params: params))
        case "workspace.clear_status":
            return v2Result(id: id, self.v2WorkspaceClearStatus(params: params))
        case "workspace.list_status":
            return v2Result(id: id, self.v2WorkspaceListStatus(params: params))
        case "workspace.log":
            return v2Result(id: id, self.v2WorkspaceLog(params: params))
        case "workspace.clear_log":
            return v2Result(id: id, self.v2WorkspaceClearLog(params: params))
        case "workspace.list_log":
            return v2Result(id: id, self.v2WorkspaceListLog(params: params))
        case "workspace.set_progress":
            return v2Result(id: id, self.v2WorkspaceSetProgress(params: params))
        case "workspace.clear_progress":
            return v2Result(id: id, self.v2WorkspaceClearProgress(params: params))
        case "workspace.sidebar_state":
            return v2Result(id: id, self.v2WorkspaceSidebarState(params: params))
        case "workspace.clear_agent_pid":
            return v2Result(id: id, self.v2WorkspaceClearAgentPID(params: params))
        case "workspace.set_agent_pid":
            return v2Result(id: id, self.v2WorkspaceSetAgentPID(params: params))
        case "workspace.report_meta_block":
            return v2Result(id: id, self.v2WorkspaceReportMetaBlock(params: params))
        case "workspace.clear_meta_block":
            return v2Result(id: id, self.v2WorkspaceClearMetaBlock(params: params))
        case "workspace.list_meta_blocks":
            return v2Result(id: id, self.v2WorkspaceListMetaBlocks(params: params))
        case "workspace.reset_sidebar":
            return v2Result(id: id, self.v2WorkspaceResetSidebar(params: params))

        // Worktrees
        case "worktree.create":
            return v2Result(id: id, self.v2WorktreeCreate(params: params))
        case "worktree.open":
            return v2Result(id: id, self.v2WorktreeOpen(params: params))
        case "worktree.remove":
            return v2Result(id: id, self.v2WorktreeRemove(params: params))
        case "worktree.list":
            return v2Result(id: id, self.v2WorktreeList(params: params))

        // Storage
        case "storage.scan":
            return v2Result(id: id, self.v2StorageScan(params: params))
        case "storage.clean":
            return v2Result(id: id, self.v2StorageClean(params: params))

        // Layouts
        case "layout.save":
            return v2Result(id: id, self.v2LayoutSave(params: params))
        case "layout.apply":
            return v2Result(id: id, self.v2LayoutApply(params: params))
        case "layout.list":
            return v2Result(id: id, self.v2LayoutList(params: params))

        // Blueprints
        case "blueprint.list":
            return v2Result(id: id, self.v2BlueprintList(params: params))
        case "blueprint.launch":
            return v2Result(id: id, self.v2BlueprintLaunch(params: params))

        // Snapshots
        case "snapshot.list":
            return v2Result(id: id, self.v2SnapshotList(params: params))
        case "snapshot.restore":
            return v2Result(id: id, self.v2SnapshotRestore(params: params))

        // Settings
        case "settings.open":
            return v2Result(id: id, self.v2SettingsOpen(params: params))
        case "shortcuts.list":
            return v2Result(id: id, self.v2ShortcutsList(params: params))

        // Feedback
        case "feedback.open":
            return v2Result(id: id, self.v2FeedbackOpen(params: params))
        case "feedback.submit":
            return v2Result(id: id, self.v2FeedbackSubmit(params: params))

        // Surfaces / input
        case "surface.list":
            return v2Result(id: id, self.v2SurfaceList(params: params))
        case "surface.current":
            return v2Result(id: id, self.v2SurfaceCurrent(params: params))
        case "surface.focus":
            return v2Result(id: id, self.v2SurfaceFocus(params: params))
        case "surface.split":
            return v2Result(id: id, self.v2SurfaceSplit(params: params))
        case "surface.create":
            return v2Result(id: id, self.v2SurfaceCreate(params: params))
        case "surface.close":
            return v2Result(id: id, self.v2SurfaceClose(params: params))
        case "surface.move":
            return v2Result(id: id, self.v2SurfaceMove(params: params))
        case "surface.reorder":
            return v2Result(id: id, self.v2SurfaceReorder(params: params))
        case "surface.action":
            return v2Result(id: id, self.v2TabAction(params: params))
        case "tab.action":
            return v2Result(id: id, self.v2TabAction(params: params))
        case "surface.drag_to_split":
            return v2Result(id: id, self.v2SurfaceDragToSplit(params: params))
        case "surface.refresh":
            return v2Result(id: id, self.v2SurfaceRefresh(params: params))
        case "surface.health":
            return v2Result(id: id, self.v2SurfaceHealth(params: params))
        case "surface.resolve_tty":
            return v2Result(id: id, self.v2SurfaceResolveTTY(params: params))
        case "surface.send_text":
            return v2Result(id: id, self.v2SurfaceSendText(params: params))
        case "surface.send_paste":
            return v2Result(id: id, self.v2SurfaceSendPaste(params: params))
        case "surface.send_key":
            return v2Result(id: id, self.v2SurfaceSendKey(params: params))
        case "surface.send_if_unchanged":
            return v2Result(id: id, self.v2SurfaceSendIfUnchanged(params: params))
        case "surface.report_tty":
            return v2Result(id: id, self.v2SurfaceReportTTY(params: params))
        case "surface.ports_kick":
            return v2Result(id: id, self.v2SurfacePortsKick(params: params))
        case "ports.list":
            return v2Result(id: id, self.v2PortsList(params: params))
        case "ports.stop":
            return v2Result(id: id, self.v2PortsStop(params: params))
        case "surface.clear_history":
            return v2Result(id: id, self.v2SurfaceClearHistory(params: params))
        case "surface.trigger_flash":
            return v2Result(id: id, self.v2SurfaceTriggerFlash(params: params))
        case "surface.report_pwd":
            return v2Result(id: id, self.v2SurfaceReportPwd(params: params))
        case "surface.report_shell_state":
            return v2Result(id: id, self.v2SurfaceReportShellState(params: params))
        case "surface.report_git_branch":
            return v2Result(id: id, self.v2SurfaceReportGitBranch(params: params))
        case "surface.clear_git_branch":
            return v2Result(id: id, self.v2SurfaceClearGitBranch(params: params))
        case "surface.report_pr":
            return v2Result(id: id, self.v2SurfaceReportPullRequest(params: params))
        case "surface.clear_pr":
            return v2Result(id: id, self.v2SurfaceClearPullRequest(params: params))
        case "surface.report_job":
            return v2Result(id: id, self.v2SurfaceReportJob(params: params))
        case "surface.report_ports":
            return v2Result(id: id, self.v2SurfaceReportPorts(params: params))
        case "surface.clear_ports":
            return v2Result(id: id, self.v2SurfaceClearPorts(params: params))
        case "surface.report_agent_state":
            return v2Result(id: id, self.v2SurfaceReportAgentState(params: params))
        case "surface.clear_agent_state":
            return v2Result(id: id, self.v2SurfaceClearAgentState(params: params))

        // Panes
        case "pane.list":
            return v2Result(id: id, self.v2PaneList(params: params))
        case "pane.focus":
            return v2Result(id: id, self.v2PaneFocus(params: params))
        case "pane.surfaces":
            return v2Result(id: id, self.v2PaneSurfaces(params: params))
        case "pane.create":
            return v2Result(id: id, self.v2PaneCreate(params: params))
        case "pane.resize":
            return v2Result(id: id, self.v2PaneResize(params: params))
        case "pane.swap":
            return v2Result(id: id, self.v2PaneSwap(params: params))
        case "pane.break":
            return v2Result(id: id, self.v2PaneBreak(params: params))
        case "pane.join":
            return v2Result(id: id, self.v2PaneJoin(params: params))
        case "pane.last":
            return v2Result(id: id, self.v2PaneLast(params: params))

        // Notifications
        case "notification.create":
            return v2Result(id: id, self.v2NotificationCreate(params: params))
        case "notification.create_for_surface":
            return v2Result(id: id, self.v2NotificationCreateForSurface(params: params))
        case "notification.create_for_target":
            return v2Result(id: id, self.v2NotificationCreateForTarget(params: params))
        case "notification.list":
            return v2Ok(id: id, result: self.v2NotificationList())
        case "notification.clear":
            return v2Result(id: id, self.v2NotificationClear(params: params))
        case "notification.claim_banners":
            return v2Result(id: id, self.v2NotificationClaimBanners(params: params, connection: connection))

        case "app.reload_config":
            return v2Result(id: id, self.v2AppReloadConfig(params: params))
        case "app.browsers":
            return v2Result(id: id, self.v2AppBrowsers())

        // Markdown
        case "markdown.open":
            return v2Result(id: id, self.v2MarkdownOpen(params: params))
        case "asset.open", "model.open":
            return v2Result(id: id, self.v2AssetOpen(params: params))

        // Race comparison panel
        case "race.open":
            return v2Result(id: id, self.v2RaceOpen(params: params))

        // Review (agent diff review panel)
        case "review.open":
            return v2Result(id: id, self.v2ReviewOpen(params: params))
        case "review.refresh":
            return v2Result(id: id, self.v2ReviewRefresh(params: params))
        case "review.comment.add":
            return v2Result(id: id, self.v2ReviewCommentAdd(params: params))
        case "review.comment.remove":
            return v2Result(id: id, self.v2ReviewCommentRemove(params: params))
        case "review.comment.list":
            return v2Result(id: id, self.v2ReviewCommentList(params: params))
        case "review.send_comments":
            return v2Result(id: id, self.v2ReviewSendComments(params: params))

        case "surface.read_text":
            return v2Result(id: id, self.v2SurfaceReadText(params: params))
        case "surface.wait":
            return v2Result(id: id, self.v2SurfaceWait(params: params))

        // Socket event subscriptions (#167)
        case "subscribe":
            return v2Result(id: id, self.v2Subscribe(params: params, connection: connection))
        case "unsubscribe":
            return v2Result(id: id, self.v2Unsubscribe(params: params, connection: connection))
        case "routes.list":
            return v2Result(id: id, self.v2RoutesList(params: params))

        // Ultron task queue, explicit seat states, and metadata-only activity hooks
        case "ultron.dispatch":
            return v2Result(id: id, self.v2UltronDispatch(params: params))
        case "ultron.tasks.create":
            return v2Result(id: id, self.v2UltronTasksCreate(params: params))
        case "ultron.tasks.list":
            return v2Result(id: id, self.v2UltronTasksList(params: params))
        case "ultron.tasks.update":
            return v2Result(id: id, self.v2UltronTasksUpdate(params: params))
        case "ultron.seats.list":
            return v2Result(id: id, self.v2UltronSeatsList(params: params))
        case "ultron.seat.report":
            return v2Result(id: id, self.v2UltronSeatReport(params: params))
        case "ultron.hook.activity":
            return v2Result(id: id, self.v2UltronHookActivity(params: params))
        case "ultron.receipt.record":
            return v2Result(id: id, self.v2UltronReceiptRecord(params: params))
        case "ultron.receipt.list":
            return v2Result(id: id, self.v2UltronReceiptList(params: params))

        // Structured milestone approval gates
        case "gate.open":
            return v2Result(id: id, self.v2GateOpen(params: params))
        case "gate.list":
            return v2Result(id: id, self.v2GateList(params: params))
        case "gate.resolve":
            return v2Result(id: id, self.v2GateResolve(params: params))

#if DEBUG
        // Debug / test-only (Release answers method_not_found)
        case "debug.terminals":
            return v2Result(id: id, self.v2DebugTerminals(params: params))
        case "app.focus_override.set":
            return v2Result(id: id, self.v2AppFocusOverride(params: params))
        case "app.simulate_active":
            return v2Result(id: id, self.v2AppSimulateActive())
        case "debug.glass.set":
            return v2Result(id: id, self.v2DebugGlassSet(params: params))
        case "debug.shortcut.set":
            return v2Result(id: id, self.v2DebugShortcutSet(params: params))
        case "debug.shortcut.simulate":
            return v2Result(id: id, self.v2DebugShortcutSimulate(params: params))
        case "debug.type":
            return v2Result(id: id, self.v2DebugType(params: params))
        case "debug.app.activate":
            return v2Result(id: id, self.v2DebugActivateApp())
        case "debug.command_palette.toggle":
            return v2Result(id: id, self.v2DebugToggleCommandPalette(params: params))
        case "debug.command_palette.rename_tab.open":
            return v2Result(id: id, self.v2DebugOpenCommandPaletteRenameTabInput(params: params))
        case "debug.command_palette.visible":
            return v2Result(id: id, self.v2DebugCommandPaletteVisible(params: params))
        case "debug.command_palette.selection":
            return v2Result(id: id, self.v2DebugCommandPaletteSelection(params: params))
        case "debug.command_palette.results":
            return v2Result(id: id, self.v2DebugCommandPaletteResults(params: params))
        case "debug.command_palette.rename_input.interact":
            return v2Result(id: id, self.v2DebugCommandPaletteRenameInputInteraction(params: params))
        case "debug.command_palette.rename_input.delete_backward":
            return v2Result(id: id, self.v2DebugCommandPaletteRenameInputDeleteBackward(params: params))
        case "debug.command_palette.rename_input.selection":
            return v2Result(id: id, self.v2DebugCommandPaletteRenameInputSelection(params: params))
        case "debug.sidebar.set":
            return v2Result(id: id, self.v2DebugSidebarSet(params: params))
        case "debug.sidebar.visible":
            return v2Result(id: id, self.v2DebugSidebarVisible(params: params))
        case "debug.tab.tear_off":
            return v2Result(id: id, self.v2DebugTabTearOff(params: params))
        case "debug.terminal.is_focused":
            return v2Result(id: id, self.v2DebugIsTerminalFocused(params: params))
        case "debug.terminal.read_text":
            return v2Result(id: id, self.v2DebugReadTerminalText(params: params))
        case "debug.terminal.render_stats":
            return v2Result(id: id, self.v2DebugRenderStats(params: params))
        case "debug.terminal_stream.attach":
            return v2Result(id: id, self.v2DebugTerminalStreamAttach(params: params))
        case "debug.terminal_stream.read":
            return v2Result(id: id, self.v2DebugTerminalStreamRead(params: params))
        case "debug.terminal_stream.detach":
            return v2Result(id: id, self.v2DebugTerminalStreamDetach(params: params))
        case "debug.terminal_stream.open":
            return v2Result(id: id, self.v2DebugTerminalStreamOpen(params: params))
        case "debug.terminal_stream.receive":
            return v2Result(id: id, self.v2DebugTerminalStreamReceive(params: params))
        case "debug.terminal_stream.allow":
            return v2Result(id: id, self.v2DebugTerminalStreamAllow(params: params))
        case "debug.terminal_stream.input":
            return v2Result(id: id, self.v2DebugTerminalStreamInput(params: params))
        case "debug.terminal_stream.view":
            return v2Result(id: id, self.v2DebugTerminalStreamView(params: params))
        case "debug.terminal_stream.close":
            return v2Result(id: id, self.v2DebugTerminalStreamClose(params: params))
        case "debug.layout":
            return v2Result(id: id, self.v2DebugLayout())
        case "debug.portal.stats":
            return v2Result(id: id, self.v2DebugPortalStats())
        case "debug.bonsplit_underflow.count":
            return v2Result(id: id, self.v2DebugBonsplitUnderflowCount())
        case "debug.bonsplit_underflow.reset":
            return v2Result(id: id, self.v2DebugResetBonsplitUnderflowCount())
        case "debug.empty_panel.count":
            return v2Result(id: id, self.v2DebugEmptyPanelCount())
        case "debug.empty_panel.reset":
            return v2Result(id: id, self.v2DebugResetEmptyPanelCount())
        case "debug.samples.stats":
            return v2Result(id: id, self.v2DebugSamplesStats(params: params))
        case "debug.samples.reset":
            return v2Result(id: id, self.v2DebugSamplesReset(params: params))
        case "debug.notification.focus":
            return v2Result(id: id, self.v2DebugFocusNotification(params: params))
        case "debug.notification.banner_count":
            return v2Result(id: id, self.v2DebugNotificationBannerCount())
        case "debug.notification.banner_reset":
            return v2Result(id: id, self.v2DebugNotificationBannerReset())
        case "debug.routes.load":
            return v2Result(id: id, self.v2DebugRoutesLoad(params: params))
        case "debug.settle":
            return v2Result(id: id, self.v2DebugSettle(params: params))
        case "debug.flash.count":
            return v2Result(id: id, self.v2DebugFlashCount(params: params))
        case "debug.flash.reset":
            return v2Result(id: id, self.v2DebugResetFlashCounts())
        case "debug.panel_snapshot":
            return v2Result(id: id, self.v2DebugPanelSnapshot(params: params))
        case "debug.panel_snapshot.reset":
            return v2Result(id: id, self.v2DebugPanelSnapshotReset(params: params))
        case "debug.window.screenshot":
            return v2Result(id: id, self.v2DebugScreenshot(params: params))
#endif

            default:
                return v2Error(id: id, code: "method_not_found", message: "Unknown method")
            }
        }
    }

    private func v2Capabilities(requestPolicy: SocketRequestPolicy) -> [String: Any] {
        var result: [String: Any] = [
            "protocol": "cmux-socket",
            "version": 2,
            "socket_path": requestPolicy.socketPath,
            "access_mode": requestPolicy.accessMode.rawValue,
            "methods": V2CommandCatalog.methods.sorted(),
            "ultron_task_create_receipts": true,
            "ultron_task_queue_path": UltronTaskQueueStore.shared.databaseURL.path
        ]
        if let sseUrl = UltronSSEServer.shared.sseURLString {
            result["sse_url"] = sseUrl
        }
        return result
    }

    // MARK: - V2 Helpers (encoding + result plumbing)

    nonisolated func v2OrNull(_ value: Any?) -> Any {
        // Avoid relying on `?? NSNull()` inference (Swift toolchains can disagree).
        if let value { return value }
        return NSNull()
    }

    nonisolated func v2MainSync<T>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                body()
            }
        }
        // AppDelegate and Workspace focus guards run inside the main-thread closure, so carry
        // this request's in-command marker and focus allowance across the hop, then restore main.
        let inCommand = Self.shouldSuppressSocketCommandActivation()
        let allowsFocusMutation = Self.socketCommandAllowsInAppFocusMutations()
        let caller = Thread.current
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                _ = Self.v2TakeSelectorResolutionFailure()
                let value = Self.withSocketCommandThreadState(inCommand: inCommand, allowsFocusMutation: allowsFocusMutation, body)
                Self.v2MoveSelectorResolutionFailure(to: caller)
                return value
            }
        }
    }

    private nonisolated func v2Ok(id: Any?, result: Any) -> String {
        return v2Encode([
            "id": v2OrNull(id),
            "ok": true,
            "result": result
        ])
    }

    private nonisolated func v2Error(id: Any?, code: String, message: String, data: Any? = nil) -> String {
        var err: [String: Any] = ["code": code, "message": message]
        if let data {
            err["data"] = data
        }
        return v2Encode([
            "id": v2OrNull(id),
            "ok": false,
            "error": err
        ])
    }

    enum V2CallResult {
        case ok(Any)
        case err(code: String, message: String, data: Any?)
    }

    nonisolated func v2InvalidParam(_ what: String) -> V2CallResult {
        return .err(code: "invalid_params", message: "Missing or invalid \(what)", data: nil)
    }

    private nonisolated func v2Result(id: Any?, _ res: V2CallResult) -> String {
        switch res {
        case .ok(let payload):
            return v2Ok(id: id, result: payload)
        case .err(let code, let message, let data):
            if code == "unavailable", let failure = Self.v2TakeSelectorResolutionFailure() {
                return v2Error(id: id, code: failure.code, message: failure.message, data: failure.data)
            }
            return v2Error(id: id, code: code, message: message, data: data)
        }
    }

    private nonisolated func v2Encode(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              var s = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":{\"code\":\"encode_error\",\"message\":\"Failed to encode JSON\"}}"
        }

        // Ensure single-line responses for the line-oriented socket protocol.
        s = s.replacingOccurrences(of: "\n", with: "\\n")
        return s
    }

    private nonisolated func v2EnsureHandleRef(kind: V2HandleKind, uuid: UUID) -> String {
        v2HandleRefStore.ensure(kind: kind, uuid: uuid)
    }

    private nonisolated func v2ResolveHandleRef(_ handle: String) -> UUID? {
        if let knownUUID = v2KnownUUID(forHandle: handle) {
            return knownUUID
        }

        // Handle refs are normally learned when they are returned to a client. Preserve
        // support for a client presenting a valid-but-not-yet-issued ref by populating the
        // index only on that cache miss. UUID-based commands, including the telemetry hot
        // paths, never pay for this full-model main-thread scan.
        v2MainSync { v2RefreshKnownRefs() }
        return v2KnownUUID(forHandle: handle)
    }

    private nonisolated func v2KnownUUID(forHandle handle: String) -> UUID? {
        v2HandleRefStore.knownUUID(forHandle: handle)
    }

    nonisolated func v2Ref(kind: V2HandleKind, uuid: UUID?) -> Any {
        guard let uuid else { return NSNull() }
        return v2EnsureHandleRef(kind: kind, uuid: uuid)
    }

    nonisolated func v2TabRef(uuid: UUID?) -> Any {
        guard let uuid else { return NSNull() }
        let surfaceRef = v2EnsureHandleRef(kind: .surface, uuid: uuid)
        return surfaceRef.replacingOccurrences(of: "surface:", with: "tab:")
    }

    private func v2RefreshKnownRefs() {
        guard let app = AppDelegate.shared else { return }

        // Refreshing is an optimization (refs otherwise mint lazily). A socket command
        // arriving during launch can reach this while session restore is still building
        // the window/tab tree, and enumerating that half-built tree faults.
        guard app.didCompleteInitialSessionRestore else { return }

        var liveWindowIds = Set<UUID>()
        var liveWorkspaceIds = Set<UUID>()
        var livePaneIds = Set<UUID>()
        var liveSurfaceIds = Set<UUID>()

        let windows = app.listMainWindowSummaries()
        for item in windows {
            liveWindowIds.insert(item.windowId)
            _ = v2EnsureHandleRef(kind: .window, uuid: item.windowId)
            if let tm = app.tabManagerFor(windowId: item.windowId) {
                for ws in tm.tabs {
                    liveWorkspaceIds.insert(ws.id)
                    _ = v2EnsureHandleRef(kind: .workspace, uuid: ws.id)
                    for paneId in ws.bonsplitController.allPaneIds {
                        livePaneIds.insert(paneId.id)
                        _ = v2EnsureHandleRef(kind: .pane, uuid: paneId.id)
                    }
                    for panelId in ws.panels.keys {
                        liveSurfaceIds.insert(panelId)
                        _ = v2EnsureHandleRef(kind: .surface, uuid: panelId)
                    }
                }
            }
        }

        v2PruneDeadHandleRefs(
            liveWindowIds: liveWindowIds,
            liveWorkspaceIds: liveWorkspaceIds,
            livePaneIds: livePaneIds,
            liveSurfaceIds: liveSurfaceIds
        )
    }

    /// Drops handle-ref entries for UUIDs no longer present in the live
    /// object graph (M8). Runs as a sweep at refresh time rather than adding teardown hooks
    /// at every window/workspace/pane/surface destruction site.
    ///
    /// Never resets the store's per-kind ordinal counter, so it stays monotonic and a
    /// pruned-then-reappearing UUID gets a brand-new ref rather than reusing a number that
    /// might still be cached by a client as pointing at the old object. Only the map entries
    /// (the thing that actually grows unbounded) are dropped.
    /// Internal (not private) so the unit-test target can exercise the never-reissue invariant
    /// directly, bypassing the AppDelegate-dependent enumeration in `v2RefreshKnownRefs`.
    nonisolated func v2PruneDeadHandleRefs(
        liveWindowIds: Set<UUID>,
        liveWorkspaceIds: Set<UUID>,
        livePaneIds: Set<UUID>,
        liveSurfaceIds: Set<UUID>
    ) {
        let liveByKind: [V2HandleKind: Set<UUID>] = [
            .window: liveWindowIds,
            .workspace: liveWorkspaceIds,
            .pane: livePaneIds,
            .surface: liveSurfaceIds,
        ]

        v2HandleRefStore.prune(liveByKind: liveByKind)
    }

    // MARK: - V2 Param Parsing

    nonisolated func v2String(_ params: [String: Any], _ key: String) -> String? {
        guard let raw = params[key] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated func v2StringArray(_ params: [String: Any], _ key: String) -> [String]? {
        if let raw = params[key] as? [String] {
            let normalized = raw
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return normalized
        }
        if let raw = params[key] as? [Any] {
            let normalized = raw
                .compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return normalized
        }
        if let single = v2String(params, key) {
            return [single]
        }
        return nil
    }

    nonisolated func v2StringMap(_ params: [String: Any], _ key: String) -> [String: String]? {
        guard let raw = params[key] else { return nil }
        if let dict = raw as? [String: String] {
            return dict
        }
        if let anyDict = raw as? [String: Any] {
            var out: [String: String] = [:]
            for (k, value) in anyDict {
                guard let stringValue = value as? String else { continue }
                out[k] = stringValue
            }
            return out
        }
        return nil
    }

    nonisolated func v2ActionKey(_ params: [String: Any], _ key: String = "action") -> String? {
        guard let action = v2String(params, key) else { return nil }
        return action.lowercased().replacingOccurrences(of: "-", with: "_")
    }

    nonisolated func v2RawString(_ params: [String: Any], _ key: String) -> String? {
        params[key] as? String
    }

    nonisolated func v2UUID(_ params: [String: Any], _ key: String) -> UUID? {
        guard let s = v2String(params, key) else { return nil }
        if let uuid = UUID(uuidString: s) {
            return RestoredSessionIdAliases.shared.resolve(uuid)
        }
        return v2ResolveHandleRef(s)
    }

    nonisolated func v2CachedUUID(_ params: [String: Any], _ key: String) -> UUID? {
        guard let s = v2String(params, key) else { return nil }
        if let uuid = UUID(uuidString: s) {
            return RestoredSessionIdAliases.shared.resolve(uuid)
        }
        // Telemetry must not block on main to refresh the handle store: clients can use UUIDs
        // or already-issued cached refs, while unknown or unissued refs fail immediately by design.
        return v2KnownUUID(forHandle: s)
    }

    nonisolated func v2UUIDAny(_ raw: Any?) -> UUID? {
        guard let s = raw as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let uuid = UUID(uuidString: trimmed) {
            return RestoredSessionIdAliases.shared.resolve(uuid)
        }
        return v2ResolveHandleRef(trimmed)
    }
    nonisolated func v2Bool(_ params: [String: Any], _ key: String) -> Bool? {
        if let b = params[key] as? Bool { return b }
        if let n = params[key] as? NSNumber { return n.boolValue }
        if let s = params[key] as? String {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "on":
                return true
            case "0", "false", "no", "off":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    func v2LocatePane(_ paneUUID: UUID) -> (windowId: UUID, tabManager: TabManager, workspace: Workspace, paneId: PaneID)? {
        guard let app = AppDelegate.shared else { return nil }
        let windows = app.listMainWindowSummaries()
        for item in windows {
            guard let tm = app.tabManagerFor(windowId: item.windowId) else { continue }
            for ws in tm.tabs {
                if let paneId = ws.bonsplitController.allPaneIds.first(where: { $0.id == paneUUID }) {
                    return (item.windowId, tm, ws, paneId)
                }
            }
        }
        return nil
    }
    nonisolated func v2Int(_ params: [String: Any], _ key: String) -> Int? {
        v2StrictIntAny(params[key])
    }

    nonisolated func v2Double(_ params: [String: Any], _ key: String) -> Double? {
        if let d = params[key] as? Double { return d }
        if let n = params[key] as? NSNumber { return n.doubleValue }
        if let s = params[key] as? String { return Double(s) }
        return nil
    }

    /// Parses an array-of-integers param (e.g. `ports`), also accepting a single scalar value.
    /// Returns `nil` if the param is present but contains a non-integer element.
    nonisolated func v2IntArray(_ params: [String: Any], _ key: String) -> [Int]? {
        guard let raw = params[key] as? [Any] else {
            if let single = v2Int(params, key) { return [single] }
            return nil
        }
        var result: [Int] = []
        result.reserveCapacity(raw.count)
        for element in raw {
            guard let value = v2StrictIntAny(element) else {
                return nil
            }
            result.append(value)
        }
        return result
    }

    nonisolated func v2HasNonNullParam(_ params: [String: Any], _ key: String) -> Bool {
        guard let raw = params[key] else { return false }
        return !(raw is NSNull)
    }

    private nonisolated func v2StrictIntAny(_ raw: Any?) -> Int? {
        guard let raw else { return nil }

        if let numberValue = raw as? NSNumber {
            if CFGetTypeID(numberValue) == CFBooleanGetTypeID() {
                return nil
            }
            let doubleValue = numberValue.doubleValue
            guard doubleValue.isFinite, floor(doubleValue) == doubleValue else {
                return nil
            }
            return Int(exactly: doubleValue)
        }

        if let intValue = raw as? Int {
            return intValue
        }

        if let stringValue = raw as? String {
            return Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return nil
    }

    nonisolated func v2PanelType(_ params: [String: Any], _ key: String) -> PanelType? {
        guard let s = v2String(params, key) else { return nil }
        return PanelType(compatibleRawValue: s.lowercased())
    }

    // MARK: - V2 Context Resolution

    func v2ResolveTabManager(params: [String: Any]) -> TabManager? {
        // The highest-priority present selector is authoritative. Prefer registered managers. An id that
        // no manager owns falls back to self.tabManager so the handler can report not_found for it
        // (v2ResolveWorkspace fails there); returning nil would surface it as "unavailable" instead.
        if v2HasNonNullParam(params, "window_id") {
            guard let windowId = v2UUID(params, "window_id") else { return v2SelectorUnresolved(params, "window_id") }
            return v2MainSync { AppDelegate.shared?.tabManagerFor(windowId: windowId) } ?? v2SelectorUnresolved(params, "window_id")
        }
        if v2HasNonNullParam(params, "workspace_id") {
            guard let workspaceId = v2UUID(params, "workspace_id") else { return v2SelectorUnresolved(params, "workspace_id") }
            return v2MainSync {
                if let tabManager = AppDelegate.shared?.tabManagerFor(tabId: workspaceId) {
                    return tabManager
                }
                return self.tabManager
            }
        }
        if v2HasNonNullParam(params, "surface_id") {
            guard let surfaceId = v2UUID(params, "surface_id") else { return v2SelectorUnresolved(params, "surface_id") }
            return v2MainSync {
                if let tabManager = AppDelegate.shared?.locateSurface(surfaceId: surfaceId)?.tabManager {
                    return tabManager
                }
                return self.tabManager
            }
        }
        if v2HasNonNullParam(params, "tab_id") {
            guard let tabId = v2UUID(params, "tab_id") else { return v2SelectorUnresolved(params, "tab_id") }
            return v2MainSync {
                if let tabManager = AppDelegate.shared?.locateSurface(surfaceId: tabId)?.tabManager {
                    return tabManager
                }
                return self.tabManager
            }
        }
        return v2MainSync { self.tabManager }
    }

    func v2ResolveWindowId(tabManager: TabManager?) -> UUID? {
        guard let tabManager else { return nil }
        return v2MainSync { AppDelegate.shared?.windowId(for: tabManager) }
    }

    // MARK: - Shared Cross-Domain Helpers (used by multiple TerminalController+*.swift files)
    //
    // v2ResolveWorkspace, the terminal-text-snapshot helpers below, orderedPanels, and
    // parseSplitDirection stay here rather than in TerminalController+Surface.swift because they
    // are called from Workspace/Pane/Notification handlers as well as from
    // AppDelegate+UITestCmdClick.swift, GhosttyTerminalView+Mouse.swift, and Workspace.swift.

    func v2ResolveWorkspace(params: [String: Any], tabManager: TabManager) -> Workspace? {
        if v2HasNonNullParam(params, "workspace_id") {
            guard let workspaceId = v2UUID(params, "workspace_id") else { return nil }
            return tabManager.tabs.first(where: { $0.id == workspaceId })
        }
        if v2HasNonNullParam(params, "surface_id") {
            guard let surfaceId = v2UUID(params, "surface_id") else { return nil }
            return tabManager.tabs.first(where: { $0.panels[surfaceId] != nil })
        }
        if v2HasNonNullParam(params, "tab_id") {
            guard let tabId = v2UUID(params, "tab_id") else { return nil }
            return tabManager.tabs.first(where: { $0.panels[tabId] != nil })
        }
        guard let wsId = tabManager.selectedTabId else { return nil }
        return tabManager.tabs.first(where: { $0.id == wsId })
    }

    /// Reads terminal text as a native String. Socket hot paths use this directly so they do
    /// not encode to base64 only to decode it again in the same process.
    func readTerminalText(terminalPanel: TerminalPanel, includeScrollback: Bool = false, lineLimit: Int? = nil) -> String? {
        guard let surface = terminalPanel.surface.surface else { return nil }

        func readSelectionText(pointTag: ghostty_point_tag_e) -> String? {
            let topLeft = ghostty_point_s(
                tag: pointTag,
                coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                x: 0,
                y: 0
            )
            let bottomRight = ghostty_point_s(
                tag: pointTag,
                coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                x: 0,
                y: 0
            )
            let selection = ghostty_selection_s(
                top_left: topLeft,
                bottom_right: bottomRight,
                rectangle: false
            )

            var text = ghostty_text_s()
            guard ghostty_surface_read_text(surface, selection, &text) else {
                return nil
            }
            defer {
                ghostty_surface_free_text(surface, &text)
            }

            guard let ptr = text.text, text.text_len > 0 else {
                return ""
            }
            let rawData = Data(bytes: ptr, count: Int(text.text_len))
            return String(decoding: rawData, as: UTF8.self)
        }

        var output: String
        if includeScrollback {
            func candidateScore(_ text: String) -> (lines: Int, bytes: Int) {
                let lines = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
                return (lines, text.utf8.count)
            }

            // Read all available regions and pick the most complete candidate.
            // Different point tags can lose different rows around resize/reflow boundaries.
            let screen = readSelectionText(pointTag: GHOSTTY_POINT_SCREEN)
            let history = readSelectionText(pointTag: GHOSTTY_POINT_SURFACE)
            let active = readSelectionText(pointTag: GHOSTTY_POINT_ACTIVE)

            var candidates: [String] = []
            if let screen {
                candidates.append(screen)
            }
            if history != nil || active != nil {
                var merged = history ?? ""
                if let active {
                    if !merged.isEmpty, !merged.hasSuffix("\n"), !active.isEmpty {
                        merged.append("\n")
                    }
                    merged.append(active)
                }
                candidates.append(merged)
            }

            if let best = candidates.max(by: { lhs, rhs in
                let left = candidateScore(lhs)
                let right = candidateScore(rhs)
                if left.lines != right.lines {
                    return left.lines < right.lines
                }
                return left.bytes < right.bytes
            }) {
                output = best
            } else {
                return nil
            }
        } else {
            guard let viewport = readSelectionText(pointTag: GHOSTTY_POINT_VIEWPORT) else {
                return nil
            }
            output = viewport
        }

        if let lineLimit {
            output = tailTerminalLines(output, maxLines: lineLimit)
        }

        return output
    }

    func readTerminalTextBase64(terminalPanel: TerminalPanel, includeScrollback: Bool = false, lineLimit: Int? = nil) -> String {
        guard terminalPanel.surface.surface != nil else { return "ERROR: Terminal surface not found" }
        guard let output = readTerminalText(
            terminalPanel: terminalPanel,
            includeScrollback: includeScrollback,
            lineLimit: lineLimit
        ) else {
            return "ERROR: Failed to read terminal text"
        }
        let base64 = output.data(using: .utf8)?.base64EncodedString() ?? ""
        return "OK \(base64)"
    }

    private struct PasteboardItemSnapshot {
        let representations: [(type: NSPasteboard.PasteboardType, data: Data)]
    }

    private func snapshotPasteboardItems(_ pasteboard: NSPasteboard) -> [PasteboardItemSnapshot] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.map { item in
            let representations = item.types.compactMap { type -> (type: NSPasteboard.PasteboardType, data: Data)? in
                guard let data = item.data(forType: type) else { return nil }
                return (type: type, data: data)
            }
            return PasteboardItemSnapshot(representations: representations)
        }
    }

    private func restorePasteboardItems(
        _ snapshots: [PasteboardItemSnapshot],
        to pasteboard: NSPasteboard
    ) {
        _ = pasteboard.clearContents()
        guard !snapshots.isEmpty else { return }

        let restoredItems = snapshots.compactMap { snapshot -> NSPasteboardItem? in
            guard !snapshot.representations.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for representation in snapshot.representations {
                item.setData(representation.data, forType: representation.type)
            }
            return item
        }
        guard !restoredItems.isEmpty else { return }
        _ = pasteboard.writeObjects(restoredItems)
    }

    private func readGeneralPasteboardString(_ pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
           let firstURL = urls.first,
           firstURL.isFileURL {
            return firstURL.path
        }
        if let value = pasteboard.string(forType: .string) {
            return value
        }
        return pasteboard.string(forType: NSPasteboard.PasteboardType("public.utf8-plain-text"))
    }

    /// Core of the VT screen export: swaps the general pasteboard, runs
    /// `write_screen_file:copy,vt` (ghostty's `.screen` location — the
    /// whole screen from the oldest scrollback row; see
    /// `ghostty/src/Surface.zig` `writeScreenFile`), reads the resulting
    /// temp file, and restores the pasteboard. Takes a `performBindingAction`
    /// closure rather than a `TerminalPanel` directly so callers that only
    /// have a `TerminalSurface` (no panel, e.g. the session-WAL periodic
    /// frame capture in `captureSessionWALFrameText(forSurfaceId:)`) can
    /// reuse it without needing to look up the wrapping panel.
    private func readTerminalTextFromVTExportCore(
        performBindingAction: (String) -> Bool,
        lineLimit: Int?
    ) -> String? {
        let pasteboard = NSPasteboard.general
        let snapshot = snapshotPasteboardItems(pasteboard)
        // If another app copies after our export write, keep its contents and drop this capture.
        var exportChangeCount: Int?
        defer { if exportChangeCount.map({ $0 == pasteboard.changeCount }) ?? true { restorePasteboardItems(snapshot, to: pasteboard) } }

        let initialChangeCount = pasteboard.changeCount
        guard performBindingAction("write_screen_file:copy,vt") else {
            return nil
        }
        guard pasteboard.changeCount != initialChangeCount else {
            return nil
        }
        exportChangeCount = pasteboard.changeCount
        guard let exportedPath = Self.normalizedExportedScreenPath(readGeneralPasteboardString(pasteboard)) else {
            return nil
        }

        let fileURL = URL(fileURLWithPath: exportedPath)
        defer {
            if Self.shouldRemoveExportedScreenFile(fileURL: fileURL) {
                try? FileManager.default.removeItem(at: fileURL)
                if Self.shouldRemoveExportedScreenDirectory(fileURL: fileURL) {
                    try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
                }
            }
        }

        guard let data = try? Data(contentsOf: fileURL),
              var output = String(data: data, encoding: .utf8),
              pasteboard.changeCount == exportChangeCount else {
            return nil
        }
        if let lineLimit {
            output = tailTerminalLines(output, maxLines: lineLimit)
        }
        return output
    }

    private func readTerminalTextFromVTExportForSnapshot(
        terminalPanel: TerminalPanel,
        lineLimit: Int?
    ) -> String? {
        readTerminalTextFromVTExportCore(
            performBindingAction: { terminalPanel.performBindingAction($0) },
            lineLimit: lineLimit
        )
    }

    /// Session-WAL periodic frame capture (issue #181 layer L1): a
    /// VT-formatted dump of the screen and its scrollback, for a live surface
    /// looked up by id. See `SessionWALStore`'s "Periodic frame capture"
    /// doc comment for the cadence/idle-skip/atomic-write contract this
    /// feeds. Reuses the exact same export core already used at
    /// quit/autosave (`readTerminalTextFromVTExportForSnapshot`); this is
    /// purely a `TerminalSurface`-only entry point since the periodic
    /// capture path never has a `TerminalPanel` in hand, only a surface id
    /// string. Returns nil (caller logs and skips this attempt) if the
    /// surface can't be found or the export itself fails.
    func captureSessionWALFrameText(forSurfaceId surfaceId: String) -> String? {
        guard let surface = TerminalSurfaceRegistry.shared.allSurfaces()
            .first(where: { $0.id.uuidString == surfaceId }) else {
            return nil
        }
        return readTerminalTextFromVTExportCore(
            performBindingAction: { surface.performBindingAction($0) },
            lineLimit: nil
        )
    }

    func readTerminalTextForSnapshot(
        terminalPanel: TerminalPanel,
        includeScrollback: Bool = false,
        lineLimit: Int? = nil
    ) -> String? {
        if includeScrollback,
           let vtOutput = readTerminalTextFromVTExportForSnapshot(
               terminalPanel: terminalPanel,
               lineLimit: lineLimit
           ) {
            return vtOutput
        }

        let response = readTerminalTextBase64(
            terminalPanel: terminalPanel,
            includeScrollback: includeScrollback,
            lineLimit: lineLimit
        )
        guard response.hasPrefix("OK ") else { return nil }
        let base64 = String(response.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        if base64.isEmpty {
            return ""
        }
        guard let data = Data(base64Encoded: base64),
              let decoded = String(data: data, encoding: .utf8) else {
            return nil
        }
        return decoded
    }

    deinit {
        if let socketControlPasswordObserver {
            NotificationCenter.default.removeObserver(socketControlPasswordObserver)
        }
        stop()
    }
}
