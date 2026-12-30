import Foundation
import SwiftUI
import AppKit
import QuartzCore
import Combine
import CoreText
import Darwin
import Carbon.HIToolbox
import Bonsplit
import IOSurface
import os

/// Carries an already-running child's pty master fd + pid (issue #182,
/// `Sources/SessionEscrow.swift`; retrieved from the escrow
/// holder via `SessionEscrowClient.retrieve`) from
/// `Workspace+Persistence.swift`'s `createPanel(from:inPane:)` down to
/// `TerminalSurface.createSurface(for:)`, where it becomes
/// `ghostty_surface_config_s.revive_pty_fd`/`revive_child_pid` instead of
/// the normal openpty+fork+exec path.
struct TerminalSurfaceReviveDescriptor {
    /// Caller-owned master pty fd. Ownership transfers to the ghostty
    /// surface once `ghostty_surface_new` succeeds; on failure
    /// `createSurface` closes it itself, since ghostty never took
    /// ownership in that case.
    let masterFD: Int32
    let childPID: Int64
    /// When `childPID` started, as the run that spawned it saved it; nil when unknown.
    let childStarted: TerminalController.ProcessStart?
    /// Pre-crash screen text (frame + WAL delta,
    /// `SessionWALStore.readFallbackScrollbackText`) to seed into the
    /// fresh surface via `ghostty_surface_process_output` right after
    /// creation, so the user sees prior output above the now-live session.
    /// Nil if no usable scrollback was available.
    let scrollbackText: String?
    /// Digest of the `PROGRAMA_STATUS_TOKEN` the revived shell was spawned with, from the session
    /// snapshot; nil when unknown, so its OSC 7501 reports stay unsigned.
    var programStatusTokenDigest: ProgramStatusToken.Digest? = nil
}

final class TerminalSurfaceRegistry {
    static let shared = TerminalSurfaceRegistry()

    // `NSHashTable<AnyObject>.weakObjects()` does not reliably weak-store pure Swift
    // classes that aren't NSObject subclasses: TerminalSurface instances stored in one
    // never release even after every other strong reference is dropped, permanently
    // blocking `deinit` (see testSearchOverlayMountDoesNotRetainTerminalSurface). Do not
    // switch this to NSHashTable. A plain Swift `weak` box array is the reliable way to hold
    // weak references to a non-NSObject class; ARC handles it correctly regardless of
    // Objective-C bridging.
    private struct WeakSurfaceBox {
        weak var surface: TerminalSurface?
    }

    private let lock = NSLock()
    private var surfaceBoxes: [WeakSurfaceBox] = []
    private var runtimeSurfaceOwners: [UInt: UUID] = [:]
    private var runtimeSurfacePointersByOwner: [UUID: ghostty_surface_t] = [:]
    private var runtimeSurfaceTTYDevices: [UUID: UInt32] = [:]

    private init() {}

    func register(_ surface: TerminalSurface) {
        lock.lock()
        defer { lock.unlock() }
        surfaceBoxes.removeAll { $0.surface == nil }
        surfaceBoxes.append(WeakSurfaceBox(surface: surface))
    }

    func registerRuntimeSurface(_ surface: ghostty_surface_t, ownerId: UUID) {
        lock.lock()
        defer { lock.unlock() }
        runtimeSurfaceOwners[UInt(bitPattern: surface)] = ownerId
        runtimeSurfacePointersByOwner[ownerId] = surface
        runtimeSurfaceTTYDevices.removeValue(forKey: ownerId)
    }

    func unregisterRuntimeSurface(_ surface: ghostty_surface_t, ownerId: UUID) {
        lock.lock()
        defer { lock.unlock() }
        let key = UInt(bitPattern: surface)
        guard runtimeSurfaceOwners[key] == ownerId else { return }
        runtimeSurfaceOwners.removeValue(forKey: key)
        if runtimeSurfacePointersByOwner[ownerId] == surface {
            runtimeSurfacePointersByOwner.removeValue(forKey: ownerId)
        }
        runtimeSurfaceTTYDevices.removeValue(forKey: ownerId)
    }

    /// Returns the live surface's controlling TTY device and unique runtime pointer token.
    /// Lazily resolves the PTY path under `lock` so `unregisterRuntimeSurface` cannot race
    /// ahead of `ghostty_surface_free` while reading the C surface handle.
    func runtimeSurfaceTTYIdentity(for ownerId: UUID) -> (ttyDevice: UInt32, surfaceToken: UInt)? {
        lock.lock()
        guard let surface = runtimeSurfacePointersByOwner[ownerId] else {
            lock.unlock()
            return nil
        }
        let token = UInt(bitPattern: surface)
        if let cached = runtimeSurfaceTTYDevices[ownerId] {
            lock.unlock()
            return (cached, token)
        }
        let ptyPath = SessionWALStore.resolveSurfaceIdentity(surface: surface).ptyPath
        lock.unlock()

        guard let ptyPath else { return nil }
        var st = stat()
        guard stat(ptyPath, &st) == 0, st.st_rdev != 0 else { return nil }
        let ttyDevice = UInt32(bitPattern: st.st_rdev)

        lock.lock()
        defer { lock.unlock() }
        guard runtimeSurfacePointersByOwner[ownerId] == surface else { return nil }
        runtimeSurfaceTTYDevices[ownerId] = ttyDevice
        return (ttyDevice, token)
    }

    func runtimeSurfaceOwnerId(_ surface: ghostty_surface_t) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        return runtimeSurfaceOwners[UInt(bitPattern: surface)]
    }

    func allSurfaces() -> [TerminalSurface] {
        lock.lock()
        surfaceBoxes.removeAll { $0.surface == nil }
        let objects = surfaceBoxes.compactMap { $0.surface }
        lock.unlock()
        return objects.sorted { lhs, rhs in
            lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

struct ProgramaPortRangeAssignment: Equatable, Sendable {
    let start: Int
    let end: Int
    let size: Int
}

enum ProgramaPortRangePolicy {
    static let defaultBase = 9_100
    static let defaultRange = 10
    static let minimumPort = 1
    static let maximumPort = 65_535

    static func isValid(base: Int, range: Int) -> Bool {
        guard (minimumPort ... maximumPort).contains(base),
              (minimumPort ... maximumPort).contains(range) else {
            return false
        }
        let (end, overflow) = base.addingReportingOverflow(range - 1)
        return !overflow && end <= maximumPort
    }

    static func assignment(
        base requestedBase: Int,
        range requestedRange: Int,
        ordinal requestedOrdinal: Int
    ) -> ProgramaPortRangeAssignment {
        let base: Int
        let range: Int
        if isValid(base: requestedBase, range: requestedRange) {
            base = requestedBase
            range = requestedRange
        } else {
            base = defaultBase
            range = defaultRange
        }

        let slotCount = max(1, (maximumPort - base + 1) / range)
        let ordinal = max(0, requestedOrdinal) % slotCount
        let (offset, offsetOverflow) = ordinal.multipliedReportingOverflow(by: range)
        let (start, startOverflow) = base.addingReportingOverflow(offset)
        let (end, endOverflow) = start.addingReportingOverflow(range - 1)

        guard !offsetOverflow, !startOverflow, !endOverflow,
              (minimumPort ... maximumPort).contains(start),
              (minimumPort ... maximumPort).contains(end) else {
            return ProgramaPortRangeAssignment(
                start: defaultBase,
                end: defaultBase + defaultRange - 1,
                size: defaultRange
            )
        }
        return ProgramaPortRangeAssignment(start: start, end: end, size: range)
    }

    static func assignment(ordinal: Int) -> ProgramaPortRangeAssignment {
        assignment(base: defaultBase, range: defaultRange, ordinal: ordinal)
    }
}

// MARK: - Terminal Surface (owns the ghostty_surface_t lifecycle)

final class TerminalSurface: Identifiable, ObservableObject {
    final class SearchState: ObservableObject {
        @Published var needle: String
        @Published var selected: UInt?
        @Published var total: UInt?

        init(needle: String = "") {
            self.needle = needle
            self.selected = nil
            self.total = nil
        }
    }

    private struct PendingKeyEvent {
        let keycode: UInt32
        let mods: ghostty_input_mods_e
        let label: String
    }

    private enum PendingSocketInput {
        case text(Data)
        /// Text delivered through the key-text path (`sendInput`), not as a paste.
        case keyText(String)
        /// Text from `sendPaste`: the bracketed-paste decision is made at delivery time.
        case paste(String)
        case key(PendingKeyEvent)

        var estimatedBytes: Int {
            switch self {
            case .text(let data):
                return data.count
            case .paste(let text):
                return max(text.utf8.count, 1)
            case .keyText(let text):
                return max(text.utf8.count, 1)
            case .key(let event):
                return max(event.label.utf8.count, 1)
            }
        }
    }

    /// Single-owner transport used only after registry removal and `surface` nil-ing.
    /// The replay queue orders this free after earlier replay work; only the main-actor
    /// task unwraps the pointer and frees it once.
    private struct DeferredSurfaceFree: @unchecked Sendable {
        let pointer: ghostty_surface_t
    }

    private(set) var surface: ghostty_surface_t?
    private weak var attachedView: GhosttyNSView?

    private var rendererRealized = true
    private(set) var rendererLastVisibleAt: TimeInterval = Date().timeIntervalSince1970
    private var rendererPortalVisible = false

    /// Whether the runtime Ghostty surface exists and has not begun teardown.
    ///
    /// Use this as a quick availability check. Before passing `surface` to
    /// Ghostty C APIs that dereference the pointer (e.g.
    /// `ghostty_surface_inherited_config`, `ghostty_surface_quicklook_font`),
    /// call `liveSurfaceForGhosttyAccess(reason:)` so stale freed pointers are
    /// rejected and quarantined.
    var hasLiveSurface: Bool { surface != nil && portalLifecycleState == .live }

    /// Whether the terminal surface view is currently attached to a window.
    ///
    /// Use the hosted view rather than the inner surface view, since the surface can be
    /// temporarily unattached (surface not yet created / reparenting) even while the panel
    /// is already in the window.
    var isViewInWindow: Bool { hostedView.window != nil }
    let id: UUID
    private(set) var tabId: UUID
    /// Port ordinal for PROGRAMA_PORT range assignment
    var portOrdinal: Int = 0
    private let surfaceContext: ghostty_surface_context_e
    private let configTemplate: ProgramaSurfaceConfigTemplate?
    private let workingDirectory: String?
    private let initialCommand: String?
    private let initialEnvironmentOverrides: [String: String]
    private let initializedForSessionRestore: Bool
    var requestedWorkingDirectory: String? { workingDirectory }
    private var additionalEnvironment: [String: String]
    let hostedView: GhosttySurfaceScrollView
    let scrollbackLandmarks = ScrollbackLandmarkStore()
    private let surfaceView: GhosttyNSView
    private var lastPixelWidth: UInt32 = 0
    private var lastPixelHeight: UInt32 = 0
    private var lastXScale: CGFloat = 0
    private var lastYScale: CGFloat = 0
    private let debugMetadataLock = NSLock()
    private let createdAt: Date = Date()
    private var runtimeSurfaceCreatedAt: Date?
    private var teardownRequestedAt: Date?
    private var teardownRequestReason: String?
    private var pendingSocketInputQueue: [PendingSocketInput] = []
    private var pendingSocketInputBytes: Int = 0
    private let maxPendingSocketInputBytes = 1_048_576
    /// Unsent person input (TerminalSurface+DraftGate.swift). Never `@Published`: keyDown
    /// writes it on every keystroke of a draft, and a publish would invalidate SwiftUI each time.
    private(set) var draftGate: PersonDraftGate = .open

    /// Dismisses an active "New since" catch-up marker on real user keyboard/text input.
    /// Kept O(1) with a single state check so typing latency is unaffected when idle.
    func noteLandmarkUserInput() {
        MainActor.assumeIsolated {
            guard scrollbackLandmarks.catchUpState.isShowingMarker else { return }
            scrollbackLandmarks.noteUserInput()
        }
    }

    func noteDraftEvent(_ event: PersonDraftEvent) {
        switch event {
        case .typed, .dismissed:
            noteLandmarkUserInput()
        case .submitted, .cleared:
            if NSApp?.currentEvent?.type == .keyDown {
                noteLandmarkUserInput()
            }
        case .socketWriteDelivered, .agentPrompt, .agentPromptClosed, .expired,
             .shellReturned, .shellPromptMarked, .shellCommandStarted:
            break
        }
        // After the first key the gate may already be open, even when the approval is still pending.
        switch event {
        case .cleared, .submitted, .dismissed:
            if !draftGate.isPromptShowing {
                MainActor.assumeIsolated {
                    _ = GlobalWorkspaceAccess.shared.notePromptEdit(workspaceID: tabId, surfaceID: id, event: event)
                }
            }
        default: break
        }
        let next = PersonDraftGate.next(draftGate, event)
        guard next != draftGate else { return }
#if DEBUG
        logDraftGateTransition(from: draftGate, to: next, event: event)
#endif
        // Two enum case checks: this runs on every keystroke of a draft.
        let closesPrompt = draftGate.isPromptShowing && !next.isPromptShowing
        draftGate = next
        if closesPrompt {
            // Every caller is on the main thread: keyDown, IME, drag-drop, socket writes inside
            // their main hop, and the workspace's own agent-state updates.
            MainActor.assumeIsolated { owningWorkspace()?.panelPromptClosed(id, by: event) }
        }
    }
    private var backgroundSurfaceStartQueued = false
    private var surfaceCallbackContext: Unmanaged<GhosttySurfaceCallbackContext>?
    /// Per-surface userdata for the PTY tee that feeds the session
    /// WAL. See SessionOutputTapSpike.swift (SessionWALStore) for the
    /// threading/lock tradeoff and full lifecycle contract. Registered right
    /// after `ghostty_surface_new` succeeds; cleared + released at every
    /// teardown site paired with `surfaceCallbackContext` below.
    private var outputTapContext: Unmanaged<SessionWALStore.Context>?
    /// The registered tap's context, which owns the raw-output journal slot (`TerminalStreamHub`); nil until the tee is registered.
    var outputStreamContext: SessionWALStore.Context? { outputTapContext?.takeUnretainedValue() }
    /// Issue #182 slice 1 (`Sources/SessionEscrow.swift`): guards
    /// `attemptSessionEscrow` so the PTY master fd is dup'd and handed to
    /// the escrow holder at most once per surface, never on a timer. Set
    /// synchronously (main actor) the moment the attempt starts, before the
    /// async send even begins.
    private var hasAttemptedSessionEscrow = false

    /// Issue #182 slice 2: set from `init`, consumed (cleared) the moment
    /// `createSurface` copies it into `surfaceConfig` -- see
    /// `TerminalSurfaceReviveDescriptor`'s doc comment.
    private var reviveDescriptor: TerminalSurfaceReviveDescriptor?

    /// True until this terminal is reattached to a program that kept running while the app was closed.
    var isAwaitingReattach: Bool { surface == nil && reviveDescriptor != nil }

    /// Digest of the `PROGRAMA_STATUS_TOKEN` this surface's shell holds: set at each spawn, or
    /// adopted from the revive descriptor in `init`. OSC 7501 reports are checked against it.
    private(set) var programStatusTokenDigest: ProgramStatusToken.Digest?

    /// Stands in for a spawn, which unit tests never run. Production sets the digest only in
    /// `init` and `createSurface`.
    func setProgramStatusTokenDigestForTesting(_ digest: ProgramStatusToken.Digest?) {
        programStatusTokenDigest = digest
    }
    /// restore-replay-residuals (fresh-spawn scrollback collapse): prepared
    /// fallback-restore scrollback text for a FRESH (non-revived) spawn --
    /// e.g. session restore when no escrowed child could be reattached. Fed
    /// straight into `replayRevivedScrollback` from `createSurface`, with no
    /// settle gate and no fallback timer -- see `createSurface`'s fresh-seed
    /// arm. Set from `init`; consumed (cleared) the moment `createSurface`
    /// reads it, same one-shot discipline as `reviveDescriptor` above. Nil
    /// (not just empty) means "nothing to seed" -- the overwhelming
    /// majority of surface creations never touch the deferred-seed
    /// machinery at all.
    private var pendingFreshSeedText: String?
    /// restore-replay-residuals: pre-crash scrollback text (and whether the
    /// revived shell owns the terminal, so mouse-mode reset should run) that
    /// `createSurface` has captured but not yet replayed, because a REVIVE
    /// must wait for the surface to reach a settled size (the raw WAL bytes
    /// it replays are width-sensitive -- see PR #242). A fresh spawn's
    /// prepared seed text (`pendingFreshSeedText`) does not go through this
    /// field; it is sanitized, reflowable text and is fed to
    /// `replayRevivedScrollback` directly from `createSurface` instead. Set
    /// at most once per surface (in `createSurface`); consumed exactly once
    /// by `seedRevivedScrollbackIfPending()`, whichever trigger (the first
    /// post-creation `updateSize` call, or a bounded fallback timer) runs
    /// first. `text` may be empty -- a revive with no scrollback to seed
    /// still needs this set so the post-seed SIGWINCH nudge below still
    /// fires and the PTY tee still gets registered.
    private var pendingReviveSeed: (text: String, resetModes: Bool, workingDirectory: String?)?
    /// restore-replay-residuals (divider-race fix, garbled residual spinner
    /// output on multi-pane restore): `true` while this surface's
    /// `pendingReviveSeed` must not be consumed yet, because
    /// `TerminalSurface.isSessionRestoreSettling` was active when this surface
    /// was created -- the split tree's persisted divider fractions
    /// (`Workspace+Persistence.applySessionDividerPositions`) may not have
    /// finished propagating through SwiftUI/AppKit relayout, so any
    /// `updateSize` landing this early can still be at the wrong
    /// (pre-restore-divider) width. While gated, `seedRevivedScrollbackIfPending`
    /// no-ops for every trigger, and the fallback timer re-arms itself instead
    /// of firing early (see `scheduleReviveSeedFallbackTimer`). Cleared by
    /// `TerminalSurface.clearSessionRestoreGateAndFlushPendingSurfaces(generation:)`,
    /// which also immediately re-attempts the seed.
    private var isGatedForSessionRestoreSettle = false
    /// The restore generation this surface is gated under; nil once ungated.
    /// See `TerminalSurface.currentSessionRestoreGeneration`.
    private var gatedRestoreGeneration: Int?
    /// restore-replay-residuals: the revived pty's foreground process group
    /// and child pid, snapshotted in `createSurface` before ghostty takes
    /// ownership of the fd. Consumed exactly once by
    /// `seedRevivedScrollbackIfPending()` to deliver a one-shot SIGWINCH
    /// nudge after replay settles. `SIGWINCH`'s default disposition is
    /// ignore, so a stale or reused target is a silent no-op.
    private var pendingReviveWinchPGID: pid_t?
    private var pendingReviveWinchChildPID: Int64?

    private static func isSessionLeader(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
        // EPROC_SLEADER from <sys/sysctl.h>.
        return info.kp_eproc.e_flag & 0x2 != 0
    }

    /// Serial queue the revive-replay chunk loop runs on, off the main
    /// thread. See the 0.4.231 app-mailbox deadlock documented on
    /// `seedRevivedScrollbackIfPending` for why this cannot run on main.
    /// Also serializes this surface's deferred `ghostty_surface_free` (in
    /// `performSurfaceTeardown`) after any in-flight replay for this surface,
    /// via FIFO ordering on this same queue -- see that method's comment.
    private let reviveReplayQueue = DispatchQueue(
        label: "com.darkroom.programa.revive-replay",
        qos: .userInitiated
    )
    /// Set before the surface's C pointer is freed (`performSurfaceTeardown`)
    /// so an in-flight revive-replay chunk loop stops promptly instead of
    /// continuing to feed a surface that is about to disappear.
    private let reviveReplayCanceled = OSAllocatedUnfairLock(initialState: false)

    /// Pid registered with `TerminalController.registerRevivedRoot` for this
    /// surface, if it was revived from escrow. Held so teardown can withdraw
    /// the authorization again — see #286.
    private var authorizedRevivedRootPID: pid_t?
    /// The terminal's own process, pinned with its start time once per created surface (see
    /// `BrowseeTrustGrant.pinRoot`). `browsee.trust_key` vouches only for processes under it, so a
    /// process that later reuses the pid does not pass for it.
    private var rootPin = RootPin.unsettled
    var pinnedRoot: TerminalController.PinnedProcess? {
        guard case let .settled(root) = rootPin else { return nil }
        return root
    }

    private enum RootPin {
        /// Programa has not seen this surface's process yet.
        case unsettled
        /// Decided for the life of the surface, never re-pinned: nil when Programa vouches for none.
        case settled(TerminalController.PinnedProcess?)
    }
    /// The desired focus state for the Ghostty C surface. May be set before the
    /// C surface exists (e.g. during layout restoration); `createSurface`
    /// reapplies this value once the runtime surface exists, then keeps using it
    /// as a dedup guard to avoid redundant `ghostty_surface_set_focus` calls
    /// (prevents prompt redraws with P10k).
    ///
    /// Start unfocused and only opt into focus when the workspace/AppKit focus
    /// path explicitly requests it so background panes do not keep a focused
    /// state unless the workspace focus path requests it.
    private var desiredFocusState: Bool = false
    /// The focus value last pushed to the Ghostty C surface: `desiredFocusState` while the
    /// host window is key, otherwise false. Ghostty runs a vsync display link (and redraws
    /// on every tick) for each focused, visible surface, so a restored window that never
    /// became key must not report focus. nil until pushed to the current C surface.
    private var pushedGhosttyFocus: Bool?
#if DEBUG
    private var needsConfirmCloseOverrideForTesting: Bool?
    private var runtimeSurfaceFreedOutOfBandForTesting = false
#endif
    private enum PortalLifecycleState: String {
        case live
        case closing
        case closed
    }
    private struct PortalHostLease {
        let hostId: ObjectIdentifier
        let paneId: UUID
        let instanceSerial: UInt64
        let inWindow: Bool
        let area: CGFloat
    }
    private var portalLifecycleState: PortalLifecycleState = .live
    private var portalLifecycleGeneration: UInt64 = 1
    private var activePortalHostLease: PortalHostLease?
    @Published var searchState: SearchState? = nil {
	        didSet {
	            if let searchState {
#if DEBUG
                dlog("find.searchState created tab=\(tabId.uuidString.prefix(5)) surface=\(id.uuidString.prefix(5))")
#endif
                searchNeedleCancellable = searchState.$needle
                    .removeDuplicates()
                    .map { needle -> AnyPublisher<String, Never> in
                        if needle.isEmpty || needle.count >= 3 {
                            return Just(needle).eraseToAnyPublisher()
                        }

                        return Just(needle)
                            .delay(for: .milliseconds(300), scheduler: DispatchQueue.main)
                            .eraseToAnyPublisher()
                    }
                    .switchToLatest()
                    .sink { [weak self] needle in
#if DEBUG
                        dlog("find.needle updated tab=\(self?.tabId.uuidString.prefix(5) ?? "?") surface=\(self?.id.uuidString.prefix(5) ?? "?") chars=\(needle.count)")
#endif
                        _ = self?.performBindingAction("search:\(needle)")
                    }
            } else if oldValue != nil {
                searchNeedleCancellable = nil
#if DEBUG
                dlog("find.searchState cleared tab=\(tabId.uuidString.prefix(5)) surface=\(id.uuidString.prefix(5))")
#endif
                _ = performBindingAction("end_search")
            }
        }
    }
    @Published private(set) var keyboardCopyModeActive: Bool = false
    /// One-shot readiness flag for the underlying Ghostty surface. Flips false -> true exactly
    /// once, the moment `createSurface(for:)` successfully creates the runtime surface. Drives
    /// the terminal loading spinner in `TerminalPanelView`. Never read on keystroke-hot paths.
    @Published private(set) var isSurfaceReady: Bool = false
    private var searchNeedleCancellable: AnyCancellable?
    var currentKeyStateIndicatorText: String? { surfaceView.currentKeyStateIndicatorText }

    init(
        tabId: UUID,
        context: ghostty_surface_context_e,
        configTemplate: ProgramaSurfaceConfigTemplate?,
        workingDirectory: String? = nil,
        initialCommand: String? = nil,
        initialEnvironmentOverrides: [String: String] = [:],
        additionalEnvironment: [String: String] = [:],
        reviveDescriptor: TerminalSurfaceReviveDescriptor? = nil,
        pendingScrollbackSeedText: String? = nil
    ) {
        self.id = UUID()
        self.tabId = tabId
        self.surfaceContext = context
        self.configTemplate = configTemplate
        self.workingDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = initialCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialCommand = (trimmedCommand?.isEmpty == false) ? trimmedCommand : nil
        self.initialEnvironmentOverrides = Self.mergedNormalizedEnvironment(base: [:], overrides: initialEnvironmentOverrides)
        self.initializedForSessionRestore = reviveDescriptor != nil || pendingScrollbackSeedText != nil
        self.additionalEnvironment = Self.mergedNormalizedEnvironment(base: [:], overrides: additionalEnvironment)
        self.reviveDescriptor = reviveDescriptor
        // Adopted here, not in `createSurface`: a revived panel in a hidden tab may not create its
        // runtime surface this launch, and an autosave meanwhile must keep the shell's digest.
        self.programStatusTokenDigest = reviveDescriptor?.programStatusTokenDigest
        self.pendingFreshSeedText = pendingScrollbackSeedText
        // Match Ghostty's own SurfaceView: ensure a non-zero initial frame so the backing layer
        // has non-zero bounds and the renderer can initialize without presenting a blank/stretched
        // intermediate frame on the first real resize.
        let view = GhosttyNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        self.surfaceView = view
        self.hostedView = GhosttySurfaceScrollView(surfaceView: view)
        // Surface is created when attached to a view
        hostedView.attachSurface(self)
        hostedView.attachLandmarkStore(scrollbackLandmarks)
        TerminalSurfaceRegistry.shared.register(self)

        // Deferred realization: a revived panel restored into a hidden tab may
        // never create its runtime surface this launch, so the normal re-escrow
        // trigger (resolveSessionWALIdentity, run from createSurface) may never
        // fire. Until it does, the retrieved master fd exists ONLY in this
        // process — the next quit or crash closes it and SIGHUPs the child,
        // resetting every tab except the active one on update. Hand the fd to the
        // escrow holder immediately instead of waiting for the tab to be shown.
        if let descriptor = reviveDescriptor, !SessionMachineryGate.isUnitTesting {
            escrowRevivedDescriptorImmediately(descriptor)
        }
    }

    func updateWorkspaceId(_ newTabId: UUID) {
        tabId = newTabId
        attachedView?.tabId = newTabId
        surfaceView.tabId = newTabId
        // Keep the registry's snapshot in sync so callbacks resolving this pointer see the
        // new tabId -- the registry (not this object) is what callbacks actually read.
        if let pointer = surfaceCallbackContext?.toOpaque() {
            GhosttySurfaceUserdataRegistry.updateTabId(pointer: pointer, tabId: newTabId)
        }
    }

    private static func mergedNormalizedEnvironment(
        base: [String: String],
        overrides: [String: String]
    ) -> [String: String] {
        var merged: [String: String] = [:]
        merged.reserveCapacity(base.count + overrides.count)
        for (rawKey, value) in base {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            merged[key] = value
        }
        for (rawKey, value) in overrides {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            merged[key] = value
        }
        return merged
    }

    // MARK: - Session-restore divider-settle gate (restore-replay-residuals)
    //
    // Fixes the multi-pane restore race where a revived surface's one-shot
    // `pendingReviveSeed` was consumed at the FIRST post-creation `updateSize`
    // call -- which, for any pane in a non-50/50 split, lands at bonsplit's
    // default divider fraction, not the persisted one
    // (`Workspace+Persistence.restoreSessionSnapshot` applies persisted divider
    // positions only after every pane's panels already exist). Replaying
    // \r-overwritten spinner output at a narrower-than-capture width makes every
    // wrapped frame visible instead of overwritten -- the exact garbled/repeated
    // "thinking" spinner symptom. A generation counter (not a plain bool) so two
    // restores overlapping in time (e.g. multiple windows relaunching at once)
    // can't have one restore's gate-clear prematurely release a still-in-flight
    // sibling restore's surfaces.

    /// Bumped once per `restoreSessionSnapshot` pass; the resulting value gates
    /// every surface that pass revives via `attemptSessionReattach`.
    static var currentSessionRestoreGeneration = 0
    /// Number of restore passes that have not yet finished applying divider
    /// positions + settled one extra main-queue turn. A counter, not a bool:
    /// app relaunch restores many workspaces back-to-back, and each pass must
    /// keep the gate open until its own clear runs -- a later pass starting
    /// must not let an earlier pass's clear release surfaces early, nor may an
    /// earlier pass's clear close the gate on a later in-flight pass.
    private static var settlingRestorePassCount = 0
    /// `true` while any restore pass is still settling.
    static var isSessionRestoreSettling: Bool { settlingRestorePassCount > 0 }
    /// Called by `Workspace+Persistence.restoreSessionSnapshot` at the top of
    /// each pass, before any panel/surface is created.
    static func beginSessionRestorePass() -> Int {
        currentSessionRestoreGeneration += 1
        settlingRestorePassCount += 1
        return currentSessionRestoreGeneration
    }
    /// Surfaces gated under the *current* generation, so
    /// `clearSessionRestoreGateAndFlushPendingSurfaces(generation:)` can nudge
    /// exactly the surfaces belonging to the restore pass it is closing out.
    /// Weak: a surface torn down mid-restore must not be kept alive here. A
    /// Swift `weak` box, not `NSHashTable.weakObjects()`, which does not
    /// reliably weak-store this non-NSObject class (see
    /// `TerminalSurfaceRegistry`).
    private struct WeakRestoreSettleBox {
        weak var surface: TerminalSurface?
    }
    private static var surfacesAwaitingRestoreSettle: [WeakRestoreSettleBox] = []

    /// Staggers multi-pane session-restore `ghostty_surface_new` calls to one per
    /// main-queue turn so restoring a deep split layout yields to input and socket
    /// RPCs between spawns instead of pinning the main thread for seconds.
    private enum RestoredSurfaceCreateQueue {
        case idle
        case active(pending: [WeakRestoreSettleBox])
    }

    private static var restoredSurfaceCreateQueue: RestoredSurfaceCreateQueue = .idle
    private static let restoredSurfaceDrainInterval: DispatchTimeInterval = .milliseconds(16)

    private static func enqueueRestoredSurfaceCreation(_ surface: TerminalSurface) -> Bool {
        switch restoredSurfaceCreateQueue {
        case .idle:
            // Let the first restored surface in a turn create synchronously so
            // single-pane restores stay immediate, then yield one frame between
            // subsequent panes so input and socket RPCs interleave cleanly.
            restoredSurfaceCreateQueue = .active(pending: [])
            DispatchQueue.main.asyncAfter(deadline: .now() + restoredSurfaceDrainInterval) {
                drainNextRestoredSurfaceCreation()
            }
            return false
        case .active(var pending):
            if !pending.contains(where: { $0.surface === surface }) {
                pending.append(WeakRestoreSettleBox(surface: surface))
                restoredSurfaceCreateQueue = .active(pending: pending)
            }
            return true
        }
    }

    /// Whether restored terminals are still waiting for their one-per-turn creation.
    static var hasPendingRestoredSurfaceCreations: Bool {
        switch restoredSurfaceCreateQueue {
        case .idle: return false
        case .active: return true
        }
    }

    var isQueuedForRestoreCreation: Bool {
        guard case .active(let pending) = Self.restoredSurfaceCreateQueue else { return false }
        return pending.contains { $0.surface === self }
    }

    private static func drainNextRestoredSurfaceCreation() {
        guard case .active(var pending) = restoredSurfaceCreateQueue else { return }
        while !pending.isEmpty {
            let next = pending.removeFirst().surface
            guard let surface = next,
                  surface.surface == nil,
                  surface.allowsRuntimeSurfaceCreation(),
                  let view = surface.attachedView,
                  view.window != nil else {
                continue
            }
            restoredSurfaceCreateQueue = .active(pending: pending)
            surface.createSurface(for: view)
            _ = view.updateSurfaceSize()
            view.applySurfaceBackground()
            view.applySurfaceColorScheme(force: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + restoredSurfaceDrainInterval) {
                drainNextRestoredSurfaceCreation()
            }
            return
        }
        restoredSurfaceCreateQueue = .idle
    }

    private func realizeQueuedRestoredSurfaceIfNeeded() {
        guard surface == nil,
              allowsRuntimeSurfaceCreation(),
              let view = attachedView,
              view.window != nil else { return }
        guard case .active(var pending) = Self.restoredSurfaceCreateQueue else { return }
        pending.removeAll { $0.surface == nil }
        guard let index = pending.firstIndex(where: { $0.surface === self }) else {
            Self.restoredSurfaceCreateQueue = .active(pending: pending)
            return
        }
        pending.remove(at: index)
        Self.restoredSurfaceCreateQueue = .active(pending: pending)
        createSurface(for: view)
        _ = view.updateSurfaceSize()
        view.applySurfaceBackground()
        view.applySurfaceColorScheme(force: true)
    }

    private static func addAwaitingRestoreSettle(_ surface: TerminalSurface) {
        surfacesAwaitingRestoreSettle.removeAll { $0.surface == nil || $0.surface === surface }
        surfacesAwaitingRestoreSettle.append(WeakRestoreSettleBox(surface: surface))
    }

    private static func removeAwaitingRestoreSettle(_ surface: TerminalSurface) {
        surfacesAwaitingRestoreSettle.removeAll { $0.surface == nil || $0.surface === surface }
    }

    /// Called by `Workspace+Persistence.restoreSessionSnapshot` after
    /// `applySessionDividerPositions` has run and one additional main-queue
    /// turn has elapsed. Releases exactly the surfaces gated under
    /// `generation` -- each restore pass clears its own generation, so
    /// back-to-back workspace restores (app relaunch) can't strand an earlier
    /// pass's surfaces on the fallback-timer ceiling.
    static func clearSessionRestoreGateAndFlushPendingSurfaces(generation: Int) {
        settlingRestorePassCount = max(0, settlingRestorePassCount - 1)
        let pending = surfacesAwaitingRestoreSettle.compactMap(\.surface)
            .filter { $0.gatedRestoreGeneration == generation }
        for surface in pending {
            removeAwaitingRestoreSettle(surface)
        }
        for surface in pending {
            surface.isGatedForSessionRestoreSettle = false
            surface.gatedRestoreGeneration = nil
            surface.seedRevivedScrollbackIfPending(trigger: "restore-settle-gate-cleared")
        }
    }

    /// Bounded fallback re-arm ceiling for `scheduleReviveSeedFallbackTimer`:
    /// 40 attempts * 0.15s = 6s. A gate still open after 6s means
    /// `restoreSessionSnapshot` never reached its clear call for this
    /// generation (a bug elsewhere) -- force the seed through rather than hold
    /// it forever.
    private static let reviveSeedFallbackMaxAttempts = 40

    /// restore-replay-residuals: bounded fallback that guarantees
    /// `pendingReviveSeed` eventually gets consumed even if no `updateSize`
    /// call ever lands (a surface created already at its final size). While
    /// `isGatedForSessionRestoreSettle` is still active, firing here would
    /// just reintroduce the divider-race this gate exists to close, so the
    /// timer re-arms itself instead of consuming, up to
    /// `reviveSeedFallbackMaxAttempts`.
    private func scheduleReviveSeedFallbackTimer(attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            if self.isGatedForSessionRestoreSettle, attempt < Self.reviveSeedFallbackMaxAttempts {
                self.scheduleReviveSeedFallbackTimer(attempt: attempt + 1)
                return
            }
            if self.isGatedForSessionRestoreSettle {
                // Ceiling reached -- force through rather than hold the seed
                // forever; see `reviveSeedFallbackMaxAttempts`'s doc comment.
                self.isGatedForSessionRestoreSettle = false
                self.gatedRestoreGeneration = nil
                Self.removeAwaitingRestoreSettle(self)
            }
            self.seedRevivedScrollbackIfPending(trigger: "fallback-timer")
        }
    }

    static let managedTerminalType = "xterm-256color"
    static let managedTerminalProgram = "ghostty"
    static let managedColorTerm = "truecolor"

    static func applyManagedTerminalIdentityEnvironment(
        to environment: inout [String: String],
        protectedKeys: inout Set<String>
    ) {
        environment["TERM"] = managedTerminalType
        protectedKeys.insert("TERM")
        environment["COLORTERM"] = managedColorTerm
        protectedKeys.insert("COLORTERM")
        environment["TERM_PROGRAM"] = managedTerminalProgram
        protectedKeys.insert("TERM_PROGRAM")
    }

    static func mergedStartupEnvironment(
        base: [String: String],
        protectedKeys: Set<String>,
        additionalEnvironment: [String: String],
        initialEnvironmentOverrides: [String: String]
    ) -> [String: String] {
        var merged = base
        for (key, value) in additionalEnvironment where !key.isEmpty && !value.isEmpty && !protectedKeys.contains(key) {
            merged[key] = value
        }
        for (key, value) in initialEnvironmentOverrides where !protectedKeys.contains(key) {
            merged[key] = value
        }
        return merged
    }

    static func applyManagedFishStartupEnvironment(
        integrationDir: String,
        to environment: inout [String: String],
        protectedKeys: inout Set<String>
    ) {
        let normalizedIntegrationDir = URL(fileURLWithPath: integrationDir, isDirectory: true)
            .standardizedFileURL
            .path
        let integrationFile = URL(fileURLWithPath: normalizedIntegrationDir, isDirectory: true)
            .appendingPathComponent("fish/config.fish")
            .path

        environment["PROGRAMA_FISH_INTEGRATION_FILE"] = integrationFile
        environment["PROGRAMA_FISH_USER_CONFIG_ALREADY_LOADED"] = "1"
        protectedKeys.insert("PROGRAMA_FISH_INTEGRATION_FILE")
        protectedKeys.insert("PROGRAMA_FISH_USER_CONFIG_ALREADY_LOADED")
    }

    static func managedFishShellCommand(shell: String) -> String {
        let initCommand = #"source "$PROGRAMA_FISH_INTEGRATION_FILE""#
        return "\(GhosttyPasteboardHelper.shellSingleQuoted(shell)) -il --init-command \(GhosttyPasteboardHelper.shellSingleQuoted(initCommand))"
    }

    func isAttached(to view: GhosttyNSView) -> Bool {
        attachedView === view && surface != nil
    }

    func portalBindingGeneration() -> UInt64 {
        portalLifecycleGeneration
    }

    func portalBindingStateLabel() -> String {
        portalLifecycleState.rawValue
    }

    @MainActor
    var isPristineForCustomLayout: Bool {
        guard portalLifecycleState == .live,
              surface == nil,
              initialCommand == nil,
              initialEnvironmentOverrides.isEmpty,
              additionalEnvironment.isEmpty,
              configTemplate?.command?.isEmpty ?? true,
              configTemplate?.initialInput?.isEmpty ?? true,
              configTemplate?.environmentVariables.isEmpty ?? true,
              !backgroundSurfaceStartQueued,
              !initializedForSessionRestore,
              pendingSocketInputQueue.isEmpty,
              reviveDescriptor == nil,
              pendingFreshSeedText == nil,
              pendingReviveSeed == nil,
              !hasAttemptedSessionEscrow else { return false }
        return withDebugMetadataLock {
            runtimeSurfaceCreatedAt == nil && teardownRequestedAt == nil
        }
    }

    private func withDebugMetadataLock<T>(_ body: () -> T) -> T {
        debugMetadataLock.lock()
        defer { debugMetadataLock.unlock() }
        return body()
    }

    func debugCreatedAt() -> Date {
        withDebugMetadataLock { createdAt }
    }

    func debugRuntimeSurfaceCreatedAt() -> Date? {
        withDebugMetadataLock { runtimeSurfaceCreatedAt }
    }

    func debugTeardownRequest() -> (requestedAt: Date?, reason: String?) {
        withDebugMetadataLock { (teardownRequestedAt, teardownRequestReason) }
    }

    func debugLastKnownWorkspaceId() -> UUID {
        tabId
    }

    func debugSurfaceContextLabel() -> String {
        programaSurfaceContextName(surfaceContext)
    }

    func debugInitialCommand() -> String? {
        initialCommand
    }

    func debugPortalHostLease() -> (hostId: String?, paneId: UUID?, inWindow: Bool?, area: CGFloat?) {
        guard let activePortalHostLease else {
            return (nil, nil, nil, nil)
        }
        return (
            hostId: String(describing: activePortalHostLease.hostId),
            paneId: activePortalHostLease.paneId,
            inWindow: activePortalHostLease.inWindow,
            area: activePortalHostLease.area
        )
    }

    func canAcceptPortalBinding(expectedSurfaceId: UUID?, expectedGeneration: UInt64?) -> Bool {
        guard portalLifecycleState == .live else { return false }
        if let expectedSurfaceId, expectedSurfaceId != id {
            return false
        }
        if let expectedGeneration, expectedGeneration != portalLifecycleGeneration {
            return false
        }
        return true
    }

    @MainActor
    func liveSurfaceForGhosttyAccess(reason: String) -> ghostty_surface_t? {
        guard hasLiveSurface, let surface else { return nil }
        let registry = TerminalSurfaceRegistry.shared
        let registeredOwnerId = registry.runtimeSurfaceOwnerId(surface)
        guard registeredOwnerId == id,
              programaSurfacePointerAppearsLive(surface) else {
            let callbackContext = surfaceCallbackContext
            surfaceCallbackContext = nil
            // Pointer may already be reowned/recycled here — do not touch the
            // C surface, just forget our bookkeeping (mirrors callbackContext
            // above). Not a real close: keep the WAL directory (default
            // deleteDirectory: false).
            SessionWALStore.shared.unregister(surface: nil, surfaceId: id.uuidString)
            outputTapContext?.release()
            outputTapContext = nil
            registry.unregisterRuntimeSurface(surface, ownerId: id)
            self.surface = nil
            activePortalHostLease = nil
            recordTeardownRequest(reason: reason)
            markPortalLifecycleClosed(reason: reason)
#if DEBUG
            let registeredOwnerToken = registeredOwnerId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            dlog(
                "surface.lifecycle.stale surface=\(id.uuidString.prefix(5)) " +
                "workspace=\(tabId.uuidString.prefix(5)) reason=\(reason) " +
                "registryOwner=\(registeredOwnerToken)"
            )
#endif
            GhosttySurfaceUserdataRegistry.release(callbackContext)
            return nil
        }
        return surface
    }

    private static let portalHostAreaThreshold: CGFloat = 4

    private static func portalHostArea(for bounds: CGRect) -> CGFloat {
        max(0, bounds.width) * max(0, bounds.height)
    }

    private static func portalHostIsUsable(_ lease: PortalHostLease) -> Bool {
        lease.inWindow && lease.area > portalHostAreaThreshold
    }

    @discardableResult
    func preparePortalHostReplacementIfOwned(hostId: ObjectIdentifier, reason: String) -> Bool {
        guard let current = activePortalHostLease, current.hostId == hostId else { return false }
        // SwiftUI can tear down and rebuild the host NSView during split churn. Keep the
        // existing portal binding alive, but make the old lease non-usable so the next
        // distinct host in the same pane can claim immediately instead of waiting for a
        // later layout-follow-up retry.
        activePortalHostLease = PortalHostLease(
            hostId: current.hostId,
            paneId: current.paneId,
            instanceSerial: current.instanceSerial,
            inWindow: false,
            area: current.area
        )
#if DEBUG
        dlog(
            "terminal.portal.host.rearm surface=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) host=\(hostId) pane=\(current.paneId.uuidString.prefix(5)) " +
            "area=\(String(format: "%.1f", current.area))"
        )
#endif
        return true
    }

    func claimPortalHost(
        hostId: ObjectIdentifier,
        paneId: PaneID,
        instanceSerial: UInt64,
        inWindow: Bool,
        bounds: CGRect,
        reason: String
    ) -> Bool {
        let next = PortalHostLease(
            hostId: hostId,
            paneId: paneId.id,
            instanceSerial: instanceSerial,
            inWindow: inWindow,
            area: Self.portalHostArea(for: bounds)
        )

        if let current = activePortalHostLease {
            if current.hostId == hostId {
                activePortalHostLease = next
                return true
            }

            let currentUsable = Self.portalHostIsUsable(current)
            let nextUsable = Self.portalHostIsUsable(next)
            // During split churn SwiftUI can briefly keep the old host alive while the new
            // host for the same pane is already in the window. Prefer the newer live host
            // immediately so the surface moves with the pane instead of waiting for a later
            // update from unrelated focus/layout work.
            let newerSamePaneHostReady =
                current.paneId == paneId.id &&
                nextUsable &&
                next.instanceSerial > current.instanceSerial
            // A dragged terminal must hand off immediately when it moves to a different pane.
            // Waiting for the old host to become "worse" leaves the moved pane blank/stale.
            let shouldReplace =
                current.paneId != paneId.id ||
                !currentUsable ||
                newerSamePaneHostReady

            if shouldReplace {
#if DEBUG
                dlog(
                    "terminal.portal.host.claim surface=\(id.uuidString.prefix(5)) " +
                    "reason=\(reason) host=\(hostId) pane=\(paneId.id.uuidString.prefix(5)) " +
                    "inWin=\(inWindow ? 1 : 0) " +
                    "size=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
                    "replacingHost=\(current.hostId) replacingPane=\(current.paneId.uuidString.prefix(5)) " +
                    "replacingInWin=\(current.inWindow ? 1 : 0) " +
                    "replacingArea=\(String(format: "%.1f", current.area))"
                )
#endif
                activePortalHostLease = next
                return true
            }

#if DEBUG
            dlog(
                "terminal.portal.host.skip surface=\(id.uuidString.prefix(5)) " +
                "reason=\(reason) host=\(hostId) pane=\(paneId.id.uuidString.prefix(5)) " +
                "inWin=\(inWindow ? 1 : 0) " +
                "size=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
                "ownerHost=\(current.hostId) ownerPane=\(current.paneId.uuidString.prefix(5)) " +
                "ownerInWin=\(current.inWindow ? 1 : 0) " +
                "ownerArea=\(String(format: "%.1f", current.area))"
            )
#endif
            return false
        }

        activePortalHostLease = next
#if DEBUG
        dlog(
            "terminal.portal.host.claim surface=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) host=\(hostId) pane=\(paneId.id.uuidString.prefix(5)) " +
            "inWin=\(inWindow ? 1 : 0) " +
            "size=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) replacingHost=nil"
        )
#endif
        return true
    }

    private func recordTeardownRequest(reason: String) {
        withDebugMetadataLock {
            if teardownRequestedAt == nil {
                teardownRequestedAt = Date()
            }
            if let existing = teardownRequestReason, !existing.isEmpty {
                return
            }
            teardownRequestReason = reason
        }
    }

    private func recordRuntimeSurfaceCreation() {
        withDebugMetadataLock {
            runtimeSurfaceCreatedAt = Date()
        }
    }

    private func allowsRuntimeSurfaceCreation() -> Bool {
        portalLifecycleState == .live
    }

    func beginPortalCloseLifecycle(reason: String) {
        guard portalLifecycleState != .closed else { return }
        guard portalLifecycleState != .closing else { return }
        recordTeardownRequest(reason: reason)
        portalLifecycleState = .closing
        portalLifecycleGeneration &+= 1
#if DEBUG
        dlog(
            "surface.lifecycle.close.begin surface=\(id.uuidString.prefix(5)) " +
            "workspace=\(tabId.uuidString.prefix(5)) reason=\(reason) " +
            "generation=\(portalLifecycleGeneration)"
        )
#endif
    }

    private func markPortalLifecycleClosed(reason: String) {
        guard portalLifecycleState != .closed else { return }
        portalLifecycleState = .closed
        portalLifecycleGeneration &+= 1
#if DEBUG
        dlog(
            "surface.lifecycle.close.sealed surface=\(id.uuidString.prefix(5)) " +
            "workspace=\(tabId.uuidString.prefix(5)) reason=\(reason) " +
            "generation=\(portalLifecycleGeneration)"
        )
#endif
    }

    /// Single teardown path for the runtime surface plus its callback/tap
    /// handoff state, shared by the two *real* close paths —
    /// `teardownSurface()` and `deinit` — both of which can independently
    /// decide to tear the same surface down. Snapshots and nils every piece of
    /// state a second call could act on (surface, surfaceCallbackContext,
    /// outputTapContext, reviveDescriptor), so calling this from either site can
    /// never double-free or double-release: a second call sees `surface == nil`
    /// and no-ops at the `guard`.
    ///
    /// Deliberately NOT folded in here (real semantic differences that resist
    /// unification):
    /// - `liveSurfaceForGhosttyAccess(reason:)` — the pointer there may already
    ///   be reowned/recycled by another surface, so it must NOT call
    ///   `ghostty_surface_free` or touch the C surface at all; it only forgets
    ///   Swift-side bookkeeping.
    /// - `releaseSurfaceForTesting()` — deliberately does NOT call
    ///   `markPortalLifecycleClosed`, so `portalLifecycleState` stays `.live`
    ///   and a subsequent `requestBackgroundSurfaceStartIfNeeded()` /
    ///   `createSurface()` can still recreate the runtime surface. This is
    ///   load-bearing for the "detach race" regression tests in
    ///   `TerminalAndGhosttyTests.swift`, which release the surface and then
    ///   assert it gets recreated on next keystroke.
    /// - `replaceSurfaceWithFreedPointerForTesting()` — deliberately leaves
    ///   `self.surface` non-nil after freeing, to simulate a stale Swift
    ///   wrapper whose native surface was already freed out-of-band. Folding
    ///   it into the nil-as-idempotency-guard shape here would erase the exact
    ///   dangling-pointer scenario that fixture exists to test.
    ///
    /// The free stays deferred to a `Task { @MainActor in }` (#432); do not
    /// make it synchronous.
    ///
    /// Deliberately not `@MainActor`: `deinit` is always nonisolated in Swift's
    /// concurrency model and cannot call a main-actor-isolated method
    /// synchronously, so this stays a plain nonisolated method callable from
    /// both `deinit` and the `@MainActor`-isolated `teardownSurface()`.
    private func performSurfaceTeardown(reason: String) {
        let isApplicationTerminating = SessionMachineryGate.isApplicationTerminating
        // Stop any in-flight revive-replay chunk loop for this surface
        // promptly, before the free below can enqueue behind it. Harmless
        // (and cheap) to set even when no replay is running.
        reviveReplayCanceled.withLock { $0 = true }

        if let leftoverReviveDescriptor = reviveDescriptor {
            close(leftoverReviveDescriptor.masterFD)
            reviveDescriptor = nil
        }
        // #286: withdraw this session's ancestry authorization before the pid
        // can be recycled by an unrelated process.
        if let authorizedRoot = authorizedRevivedRootPID {
            TerminalController.unregisterRevivedRoot(authorizedRoot)
            authorizedRevivedRootPID = nil
        }
        rootPin = .unsettled
        if Self.shouldReleaseEscrowOnTeardown(reason: reason, isApplicationTerminating: isApplicationTerminating) {
            SessionEscrowClient.shared.release(surfaceId: id.uuidString)
        }
        markPortalLifecycleClosed(reason: reason)

        let callbackContext = surfaceCallbackContext
        surfaceCallbackContext = nil
        let tapContext = outputTapContext
        outputTapContext = nil
        // Snapshot before any possible async hop so a deferred Task below
        // never needs to capture `self` for logging/unregistration.
        let surfaceIdForTap = id.uuidString

        let surfaceToFree = surface
        if let surfaceToFree {
            TerminalSurfaceRegistry.shared.unregisterRuntimeSurface(surfaceToFree, ownerId: id)
        }
        surface = nil

        guard let surfaceToFree else {
#if DEBUG
            dlog(
                "surface.lifecycle.\(reason).skip surface=\(surfaceIdForTap.prefix(5)) " +
                "workspace=\(tabId.uuidString.prefix(5))"
            )
#endif
            GhosttySurfaceUserdataRegistry.release(callbackContext)
            tapContext?.release()
            // A restored tab never shown still owns a session directory (restore
            // seed, deferred-revive escrow stamp) that a final close must remove.
            Self.unregisterSessionWALForTeardown(
                surface: nil,
                surfaceId: surfaceIdForTap,
                reason: reason,
                isApplicationTerminating: isApplicationTerminating
            )
            return
        }

#if DEBUG
        if runtimeSurfaceFreedOutOfBandForTesting {
            runtimeSurfaceFreedOutOfBandForTesting = false
            GhosttySurfaceUserdataRegistry.release(callbackContext)
            tapContext?.release()
            return
        }
#endif

        let deferredSurfaceFree = DeferredSurfaceFree(pointer: surfaceToFree)

#if DEBUG
        dlog(
            "surface.lifecycle.\(reason).begin surface=\(surfaceIdForTap.prefix(5)) " +
            "workspace=\(tabId.uuidString.prefix(5))"
        )
#endif

        // Route the free through `reviveReplayQueue` so it can never run
        // while a background revive-replay chunk loop for this surface still
        // holds `surfaceToFree`. That queue is serial (FIFO), so this block
        // only starts once any replay enqueued before this teardown call has
        // finished (or observed `reviveReplayCanceled` and broken out).
        // Deliberately does not capture `self` -- everything the Task body
        // needs is snapshotted above.
        reviveReplayQueue.async {
            Task { @MainActor in
                let surfaceToFree = deferredSurfaceFree.pointer
                // Keep free behavior aligned across teardown sites: perform the runtime
                // teardown on the next main-actor turn so SIGHUP delivery is
                // deterministic but non-reentrant. Clear the PTY tee right before
                // free, per the C API contract. Retain recovery metadata whenever
                // the holder retains the session, using the disposition captured
                // before this asynchronous teardown was scheduled.
                Self.unregisterSessionWALForTeardown(
                    surface: surfaceToFree,
                    surfaceId: surfaceIdForTap,
                    reason: reason,
                    isApplicationTerminating: isApplicationTerminating
                )
                GhosttyApp.cancelConfirmationsBeforeFree(surfaceToFree)
                ghostty_surface_free(surfaceToFree)
                GhosttySurfaceUserdataRegistry.release(callbackContext)
                tapContext?.release()
#if DEBUG
                dlog(
                    "surface.lifecycle.\(reason).end surface=\(surfaceIdForTap.prefix(5)) freed=1"
                )
#endif
            }
        }
    }

    /// Explicitly free the Ghostty runtime surface. Idempotent — safe to call
    /// before deinit; deinit will skip the free if already torn down.
    @MainActor
    func teardownSurface() {
        recordTeardownRequest(reason: "surface.teardown")
        performSurfaceTeardown(reason: "teardown")
    }

#if DEBUG
    private static let surfaceLogPath = "/tmp/programa-ghostty-surface.log"
    private static let sizeLogPath = "/tmp/programa-ghostty-size.log"

    func debugDesiredFocusState() -> Bool {
        desiredFocusState
    }

    func debugPushedGhosttyFocus() -> Bool? {
        pushedGhosttyFocus
    }

    private static func surfaceLog(_ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        if let handle = FileHandle(forWritingAtPath: surfaceLogPath) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            _ = FileManager.default.createFile(atPath: surfaceLogPath, contents: line.data(using: .utf8))
        }
    }

    private static func sizeLog(_ message: String) {
        let env = ProcessInfo.processInfo.environment
        guard env["PROGRAMA_UI_TEST_SPLIT_CLOSE_RIGHT_VISUAL"] == "1" else { return }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        if let handle = FileHandle(forWritingAtPath: sizeLogPath) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            _ = FileManager.default.createFile(atPath: sizeLogPath, contents: line.data(using: .utf8))
        }
    }
    #endif

    /// Match upstream Ghostty AppKit sizing: framebuffer dimensions are derived
    /// from backing-space points and truncated (never rounded up).
    private func pixelDimension(from value: CGFloat) -> UInt32 {
        guard value.isFinite else { return 0 }
        let floored = floor(max(0, value))
        if floored >= CGFloat(UInt32.max) {
            return UInt32.max
        }
        return UInt32(floored)
    }

    private func scaleFactors(for view: GhosttyNSView) -> (x: CGFloat, y: CGFloat, layer: CGFloat) {
        let scale = max(
            1.0,
            view.window?.backingScaleFactor
                ?? view.layer?.contentsScale
                ?? NSScreen.main?.backingScaleFactor
                ?? 1.0
        )
        return (scale, scale, scale)
    }

    private func scaleApproximatelyEqual(_ lhs: CGFloat, _ rhs: CGFloat, epsilon: CGFloat = 0.0001) -> Bool {
        abs(lhs - rhs) <= epsilon
    }

    func attachToView(_ view: GhosttyNSView) {
#if DEBUG
        dlog(
            "surface.attach surface=\(id.uuidString.prefix(5)) view=\(Unmanaged.passUnretained(view).toOpaque()) " +
            "attached=\(attachedView != nil ? 1 : 0) hasSurface=\(surface != nil ? 1 : 0) inWindow=\(view.window != nil ? 1 : 0)"
        )
#endif

        // If already attached to this view, nothing to do.
        // Still re-assert the display id: during split close tree restructuring, the view can be
        // removed/re-added (or briefly have window/screen nil) without recreating the surface.
        // Ghostty's vsync-driven renderer depends on having a valid display id; if it is missing
        // or stale, the surface can appear visually frozen until a focus/visibility change.
        // SwiftUI also re-enters this path for ordinary state propagation (drag hover, active
        // markers, visibility flags), so avoid forcing a geometry refresh when the attachment
        // itself is unchanged.
        if attachedView === view && surface != nil {
#if DEBUG
            dlog("surface.attach.reuse surface=\(id.uuidString.prefix(5)) view=\(Unmanaged.passUnretained(view).toOpaque())")
#endif
            if let screen = view.window?.screen ?? NSScreen.main,
               let displayID = screen.displayID,
               displayID != 0,
               let s = surface {
                ghostty_surface_set_display_id(s, displayID)
            }
            return
        }

        if let attachedView, attachedView !== view {
#if DEBUG
            dlog(
                "surface.attach.skip surface=\(id.uuidString.prefix(5)) reason=alreadyAttachedToDifferentView " +
                "current=\(Unmanaged.passUnretained(attachedView).toOpaque()) new=\(Unmanaged.passUnretained(view).toOpaque())"
            )
#endif
            return
        }

        attachedView = view

        // If surface doesn't exist yet, create it once the view is in a real window so
        // content scale and pixel geometry are derived from the actual backing context.
        if surface == nil {
            guard allowsRuntimeSurfaceCreation() else {
#if DEBUG
                dlog(
                    "surface.attach.skip surface=\(id.uuidString.prefix(5)) " +
                    "reason=lifecycle.\(portalLifecycleState.rawValue)"
                )
#endif
                return
            }
            guard view.window != nil else {
#if DEBUG
                dlog(
                    "surface.attach.defer surface=\(id.uuidString.prefix(5)) reason=noWindow " +
                    "bounds=\(String(format: "%.1fx%.1f", view.bounds.width, view.bounds.height))"
                )
#endif
                return
            }
            if initializedForSessionRestore,
               !SessionMachineryGate.isUnitTesting,
               Self.enqueueRestoredSurfaceCreation(self) {
#if DEBUG
                dlog("surface.attach.deferRestore surface=\(id.uuidString.prefix(5))")
#endif
                return
            }
#if DEBUG
            dlog("surface.attach.create surface=\(id.uuidString.prefix(5))")
#endif
            createSurface(for: view)
#if DEBUG
            dlog("surface.attach.create.done surface=\(id.uuidString.prefix(5)) hasSurface=\(surface != nil ? 1 : 0)")
#endif
        } else if let screen = view.window?.screen ?? NSScreen.main,
                  let displayID = screen.displayID,
                  displayID != 0,
                  let s = surface {
            // Surface exists but we're (re)attaching after a view hierarchy move; ensure display id.
            ghostty_surface_set_display_id(s, displayID)
#if DEBUG
            dlog("surface.attach.displayId surface=\(id.uuidString.prefix(5)) display=\(displayID)")
#endif
        }
    }

    private func createSurface(for view: GhosttyNSView) {
        guard allowsRuntimeSurfaceCreation() else {
#if DEBUG
            dlog(
                "surface.create.skip surface=\(id.uuidString.prefix(5)) " +
                "reason=lifecycle.\(portalLifecycleState.rawValue)"
            )
            Self.surfaceLog(
                "createSurface SKIPPED surface=\(id.uuidString) tab=\(tabId.uuidString) lifecycle=\(portalLifecycleState.rawValue)"
            )
#endif
            return
        }
        #if DEBUG
        let resourcesDir = getenv("GHOSTTY_RESOURCES_DIR").flatMap { String(cString: $0) } ?? "(unset)"
        let terminfo = getenv("TERMINFO").flatMap { String(cString: $0) } ?? "(unset)"
        let xdg = getenv("XDG_DATA_DIRS").flatMap { String(cString: $0) } ?? "(unset)"
        let manpath = getenv("MANPATH").flatMap { String(cString: $0) } ?? "(unset)"
        Self.surfaceLog("createSurface start surface=\(id.uuidString) tab=\(tabId.uuidString) bounds=\(view.bounds) inWindow=\(view.window != nil) resources=\(resourcesDir) terminfo=\(terminfo) xdg=\(xdg) manpath=\(manpath)")
        #endif

        guard let app = GhosttyApp.shared.app else {
            NSLog("Ghostty app not initialized")
            #if DEBUG
            Self.surfaceLog("createSurface FAILED surface=\(id.uuidString): ghostty app not initialized")
            #endif
            return
        }

        let scaleFactors = scaleFactors(for: view)

        var baseConfig = configTemplate ?? ProgramaSurfaceConfigTemplate()
        var surfaceConfig = ghostty_surface_config_new()
        // Issue #182 slice 2: consume the revive descriptor exactly once --
        // cleared immediately so a later `createSurface` retry (e.g. a
        // deferred background-start attempt) never tries to revive a
        // second time with an fd ghostty may already have taken ownership
        // of. Defaults (-1/-1 from `ghostty_surface_config_new()`) mean
        // "spawn normally" when there's nothing to revive.
        let consumedReviveDescriptor = reviveDescriptor
        reviveDescriptor = nil
        if let consumedReviveDescriptor {
            surfaceConfig.revive_pty_fd = consumedReviveDescriptor.masterFD
            surfaceConfig.revive_child_pid = consumedReviveDescriptor.childPID
        }
        // restore-replay-residuals (fresh-spawn scrollback collapse): same
        // exactly-once consumption discipline as the revive descriptor
        // above. Only meaningful when there's no revive descriptor -- a
        // surface can't simultaneously be an escrow revival (live child
        // already running) and a fresh spawn seeded from historical text.
        let consumedFreshSeedText = consumedReviveDescriptor == nil ? pendingFreshSeedText : nil
        pendingFreshSeedText = nil
        surfaceConfig.font_size = baseConfig.fontSize
        surfaceConfig.wait_after_command = baseConfig.waitAfterCommand
        surfaceConfig.platform_tag = GHOSTTY_PLATFORM_MACOS
        surfaceConfig.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(
            nsview: Unmanaged.passUnretained(view).toOpaque()
        ))
        let callbackContext = Unmanaged.passRetained(GhosttySurfaceCallbackContext(surfaceId: id))
        GhosttySurfaceUserdataRegistry.register(callbackContext.toOpaque(), surfaceId: id, tabId: tabId)
        surfaceConfig.userdata = callbackContext.toOpaque()
        surfaceConfig.spawn_cb = { userdata, argv, envp, cwd, tty in
            PaneLaunchdSpawner.spawn(userdata: userdata, argv: argv, envp: envp, cwd: cwd, tty: tty)
        }
        surfaceConfig.spawn_userdata = callbackContext.toOpaque()
        GhosttySurfaceUserdataRegistry.release(surfaceCallbackContext)
        surfaceCallbackContext = callbackContext
        surfaceConfig.scale_factor = scaleFactors.layer
        surfaceConfig.context = surfaceContext
#if DEBUG
        let templateFontText = String(format: "%.2f", surfaceConfig.font_size)
        dlog(
            "zoom.create surface=\(id.uuidString.prefix(5)) context=\(programaSurfaceContextName(surfaceContext)) " +
            "templateFont=\(templateFontText)"
        )
#endif
        var envVars: [ghostty_env_var_s] = []
        var envStorage: [(UnsafeMutablePointer<CChar>, UnsafeMutablePointer<CChar>)] = []
        defer {
            for (key, value) in envStorage {
                free(key)
                free(value)
            }
        }

        var env = baseConfig.environmentVariables

        var protectedStartupEnvironmentKeys: Set<String> = []
        Self.applyManagedTerminalIdentityEnvironment(
            to: &env,
            protectedKeys: &protectedStartupEnvironmentKeys
        )
        func setManagedEnvironmentValue(_ key: String, _ value: String) {
            env[key] = value
            protectedStartupEnvironmentKeys.insert(key)
        }

        setManagedEnvironmentValue("PROGRAMA_SURFACE_ID", id.uuidString)
        // A revived shell keeps the token it was spawned with (its digest came from `init`).
        if consumedReviveDescriptor == nil {
            let statusToken = ProgramStatusToken.generate()
            setManagedEnvironmentValue(ProgramStatusToken.environmentKey, statusToken)
            programStatusTokenDigest = ProgramStatusToken.digest(of: statusToken)
        }
        setManagedEnvironmentValue("PROGRAMA_WORKSPACE_ID", tabId.uuidString)
        // Backward-compatible shell integration keys used by existing scripts/tests.
        setManagedEnvironmentValue("PROGRAMA_PANEL_ID", id.uuidString)
        setManagedEnvironmentValue("PROGRAMA_TAB_ID", tabId.uuidString)
        let socketPath = SocketControlSettings.socketPath()
        setManagedEnvironmentValue("PROGRAMA_SOCKET_PATH", socketPath)
        // Backward-compatible alias expected by older scripts and third-party integrations.
        setManagedEnvironmentValue("PROGRAMA_SOCKET", socketPath)
        if let bundledCLIURL = Bundle.main.resourceURL?.appendingPathComponent("bin/programa"),
           FileManager.default.isExecutableFile(atPath: bundledCLIURL.path) {
            setManagedEnvironmentValue("PROGRAMA_BUNDLED_CLI_PATH", bundledCLIURL.path)
        }
        if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
            setManagedEnvironmentValue("PROGRAMA_BUNDLE_ID", bundleId)
        }
        // One Launch Services call per spawn, resolved and mapped through
        // BrowserAvailability so the env var and the `app.browsers` socket
        // command agree on short keys. Clear + protect both keys first so a
        // stale value inherited from the base/initial environment can't
        // survive a failed resolution -- these two are only populated on
        // success, so the "absent on failure" contract needs an explicit
        // clear, unlike the always-set managed keys above.
        env.removeValue(forKey: "PROGRAMA_DEFAULT_BROWSER")
        env.removeValue(forKey: "PROGRAMA_DEFAULT_BROWSER_BUNDLE_ID")
        protectedStartupEnvironmentKeys.insert("PROGRAMA_DEFAULT_BROWSER")
        protectedStartupEnvironmentKeys.insert("PROGRAMA_DEFAULT_BROWSER_BUNDLE_ID")
        if let defaultBrowser = BrowserAvailability.resolveDefaultBrowser() {
            setManagedEnvironmentValue("PROGRAMA_DEFAULT_BROWSER", defaultBrowser.shortKey)
            setManagedEnvironmentValue("PROGRAMA_DEFAULT_BROWSER_BUNDLE_ID", defaultBrowser.bundleIdentifier)
        }

        // The policy wraps the monotonic ordinal within the available port space, so
        // long-running sessions can never trap or emit an invalid TCP port.
        do {
            let assignment = ProgramaPortRangePolicy.assignment(ordinal: portOrdinal)
            setManagedEnvironmentValue("PROGRAMA_PORT", String(assignment.start))
            setManagedEnvironmentValue("PROGRAMA_PORT_END", String(assignment.end))
            setManagedEnvironmentValue("PROGRAMA_PORT_RANGE", String(assignment.size))
        }

        let claudeHooksEnabled = ClaudeCodeIntegrationSettings.hooksEnabled()
        if !claudeHooksEnabled {
            setManagedEnvironmentValue("PROGRAMA_CLAUDE_HOOKS_DISABLED", "1")
        }
        if !ClaudeCodeIntegrationSettings.teamsByDefault() {
            setManagedEnvironmentValue("PROGRAMA_CLAUDE_TEAMS_DISABLED", "1")
        }

        if let cliBinPath = Bundle.main.resourceURL?.appendingPathComponent("bin").path {
            let currentPath = env["PATH"]
                ?? getenv("PATH").map { String(cString: $0) }
                ?? ProcessInfo.processInfo.environment["PATH"]
                ?? ""
            if let path = TerminalPathEnvironment.startupPath(prependingDirectory: cliBinPath, to: currentPath) {
                setManagedEnvironmentValue("PATH", path)
            }
        }

        // Shell integration: inject ZDOTDIR wrapper for zsh shells.
        let shellIntegrationEnabled = UserDefaults.standard.object(forKey: "sidebarShellIntegration") as? Bool ?? true
        if shellIntegrationEnabled,
           let integrationDir = Bundle.main.resourceURL?.appendingPathComponent("shell-integration").path {
            setManagedEnvironmentValue("PROGRAMA_SHELL_INTEGRATION", "1")
            setManagedEnvironmentValue("PROGRAMA_SHELL_INTEGRATION_DIR", integrationDir)

            let shell = (env["SHELL"]?.isEmpty == false ? env["SHELL"] : nil)
                ?? getenv("SHELL").map { String(cString: $0) }
                ?? ProcessInfo.processInfo.environment["SHELL"]
                ?? "/bin/zsh"
            let shellName = URL(fileURLWithPath: shell).lastPathComponent
            if shellName == "zsh" {
                if GhosttyApp.shared.shellIntegrationMode() != "none" {
                    setManagedEnvironmentValue("PROGRAMA_LOAD_GHOSTTY_ZSH_INTEGRATION", "1")
                }
                let candidateZdotdir = (env["ZDOTDIR"]?.isEmpty == false ? env["ZDOTDIR"] : nil)
                    ?? getenv("ZDOTDIR").map { String(cString: $0) }
                    ?? (ProcessInfo.processInfo.environment["ZDOTDIR"]?.isEmpty == false ? ProcessInfo.processInfo.environment["ZDOTDIR"] : nil)

                if let candidateZdotdir, !candidateZdotdir.isEmpty {
                    var isGhosttyInjected = false
                    let ghosttyResources = (env["GHOSTTY_RESOURCES_DIR"]?.isEmpty == false ? env["GHOSTTY_RESOURCES_DIR"] : nil)
                        ?? getenv("GHOSTTY_RESOURCES_DIR").map { String(cString: $0) }
                        ?? (ProcessInfo.processInfo.environment["GHOSTTY_RESOURCES_DIR"]?.isEmpty == false ? ProcessInfo.processInfo.environment["GHOSTTY_RESOURCES_DIR"] : nil)
                    if let ghosttyResources {
                        let ghosttyZdotdir = URL(fileURLWithPath: ghosttyResources)
                            .appendingPathComponent("shell-integration/zsh").path
                        isGhosttyInjected = (candidateZdotdir == ghosttyZdotdir)
                    }
                    if !isGhosttyInjected {
                        setManagedEnvironmentValue("PROGRAMA_ZSH_ZDOTDIR", candidateZdotdir)
                    }
                }

                setManagedEnvironmentValue("ZDOTDIR", integrationDir)
            } else if shellName == "bash" {
                if GhosttyApp.shared.shellIntegrationMode() != "none" {
                    setManagedEnvironmentValue("PROGRAMA_LOAD_GHOSTTY_BASH_INTEGRATION", "1")
                }
                // macOS ships /bin/bash 3.2, where Ghostty's automatic bash
                // integration is unsupported and HOME-based wrapper startup is
                // not reliable. Bootstrap Programa bash integration on the
                // first interactive prompt by exporting the shared bootstrap
                // script as PROMPT_COMMAND. The script lives in
                // Resources/shell-integration so the app and the regression
                // test share one source of truth. Doc comments and blank
                // lines are stripped so users never see them in
                // $PROMPT_COMMAND; the test mirrors this.
                let bashBootstrapPath = (integrationDir as NSString)
                    .appendingPathComponent("programa-bash-bootstrap.bash")
                if let rawBootstrap = try? String(contentsOfFile: bashBootstrapPath, encoding: .utf8) {
                    let bootstrap = rawBootstrap
                        .components(separatedBy: "\n")
                        .filter { line in
                            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            return !trimmed.isEmpty && !trimmed.hasPrefix("#")
                        }
                        .joined(separator: "\n")
                    if !bootstrap.isEmpty {
                        setManagedEnvironmentValue("PROMPT_COMMAND", bootstrap)
                    }
                }
            } else if shellName == "fish" {
                Self.applyManagedFishStartupEnvironment(
                    integrationDir: integrationDir,
                    to: &env,
                    protectedKeys: &protectedStartupEnvironmentKeys
                )
                if baseConfig.command?.isEmpty != false {
                    baseConfig.command = Self.managedFishShellCommand(shell: shell)
                }
            }
        }
        env = Self.mergedStartupEnvironment(
            base: env,
            protectedKeys: protectedStartupEnvironmentKeys,
            additionalEnvironment: additionalEnvironment,
            initialEnvironmentOverrides: initialEnvironmentOverrides
        )

        if !env.isEmpty {
            envVars.reserveCapacity(env.count)
            envStorage.reserveCapacity(env.count)
            for (key, value) in env {
                guard let keyPtr = strdup(key), let valuePtr = strdup(value) else { continue }
                envStorage.append((keyPtr, valuePtr))
                envVars.append(ghostty_env_var_s(key: keyPtr, value: valuePtr))
            }
        }

        let createSurface = { [self] in
            if !envVars.isEmpty {
                let envVarsCount = envVars.count
                envVars.withUnsafeMutableBufferPointer { buffer in
                    surfaceConfig.env_vars = buffer.baseAddress
                    surfaceConfig.env_var_count = envVarsCount
                    self.surface = ghostty_surface_new(app, &surfaceConfig)
                }
            } else {
                self.surface = ghostty_surface_new(app, &surfaceConfig)
            }
        }

        let resolvedWorkingDirectory: String? = {
            if let workingDirectory, !workingDirectory.isEmpty {
                return workingDirectory
            }
            return baseConfig.workingDirectory
        }()
        let resolvedCommand: String? = {
            if let initialCommand, !initialCommand.isEmpty {
                return initialCommand
            }
            return baseConfig.command
        }()
        let resolvedInitialInput = baseConfig.initialInput
        func withOptionalCString<T>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
            guard let value else {
                return body(nil)
            }
            return value.withCString(body)
        }

        let createWithCommandAndWorkingDirectory = {
            withOptionalCString(resolvedCommand) { cCommand in
                surfaceConfig.command = cCommand
                withOptionalCString(resolvedWorkingDirectory) { cWorkingDir in
                    surfaceConfig.working_directory = cWorkingDir
                    withOptionalCString(resolvedInitialInput) { cInitialInput in
                        surfaceConfig.initial_input = cInitialInput
                        createSurface()
                    }
                }
            }
        }

        // Snapshot who owns the revived pty *before* ghostty takes the fd.
        // When the shell itself is the foreground process group there is no
        // live program left to re-arm mouse reporting after the scrollback
        // replay below, so the modes that replay restores have to be disarmed.
        // When a TUI is in the foreground it survived the relaunch inside the
        // escrowed pty and still expects those modes -- leave them alone.
        let revivedShellOwnsTerminal: Bool = {
            guard let consumedReviveDescriptor else { return false }
            let foregroundGroup = tcgetpgrp(consumedReviveDescriptor.masterFD)
            // No answer (closed fd, no foreground group): prefer a usable
            // prompt over a TUI's mouse, since the prompt is the common case.
            guard foregroundGroup >= 0 else { return true }
            // A pane started as a launchd job records its job leader, not the
            // tty's session leader, so match on the session-leader flag too.
            return Int64(foregroundGroup) == consumedReviveDescriptor.childPID
                || Self.isSessionLeader(foregroundGroup)
        }()

        // restore-replay-residuals: snapshot the same foreground-group read's
        // raw value (still before ghostty takes ownership of the fd below),
        // plus the descriptor's childPID, for the one-shot post-replay
        // SIGWINCH nudge in `seedRevivedScrollbackIfPending()`. A live TUI
        // that survived the relaunch (and thus handles SIGWINCH) repaints
        // over any replay artifacts on its own -- this is what today's
        // manual window-resize workaround relies on happening incidentally.
        if let consumedReviveDescriptor {
            let foregroundGroup = tcgetpgrp(consumedReviveDescriptor.masterFD)
            pendingReviveWinchPGID = foregroundGroup > 0 ? foregroundGroup : nil
            pendingReviveWinchChildPID = consumedReviveDescriptor.childPID

            // #286: this child was forked by the previous app process and is
            // now reparented to launchd, so nothing running inside it can ever
            // walk its ancestry back to us. Authorize it explicitly, or every
            // `programa` command typed in this pane is refused for the life of
            // the session. Cleared in `teardownSurface()` and on the creation
            // failure path below.
            if consumedReviveDescriptor.childPID > 0 {
                let root = pid_t(consumedReviveDescriptor.childPID)
                authorizedRevivedRootPID = root
                TerminalController.registerRevivedRoot(root)
                PaneLaunchdSpawner.monitorRevivedRoot(root, surfaceID: id)
            }
            // While Programa was closed the root may have exited and another process taken its pid.
            let revivedRoot = pid_t(exactly: consumedReviveDescriptor.childPID) ?? 0
            rootPin = .settled(BrowseeTrustGrant.pinRoot(
                pid: revivedRoot, started: TerminalController.processStart(revivedRoot),
                recorded: consumedReviveDescriptor.childStarted, revived: true
            ))
        }

        createWithCommandAndWorkingDirectory()

        if surface == nil {
            // ghostty never took ownership of a revival fd when creation
            // itself failed -- close it here so it isn't leaked. This is
            // the one path in `createSurface` allowed to close it: every
            // other path either transfers ownership into ghostty (success)
            // or hasn't consumed the descriptor at all yet (early returns
            // above, which leave `reviveDescriptor` set for a later retry).
            if let consumedReviveDescriptor {
                close(consumedReviveDescriptor.masterFD)
            }
            // A retry of `createSurface` reuses this same TerminalSurface
            // instance with `reviveDescriptor` already nil, so nothing would
            // otherwise clear these on a failed-then-retried creation --
            // leaving a stale seed/winch target for a surface the retry
            // creates without ever revisiting this revive branch.
            pendingReviveSeed = nil
            pendingReviveWinchPGID = nil
            pendingReviveWinchChildPID = nil
            if let root = authorizedRevivedRootPID {
                TerminalController.unregisterRevivedRoot(root)
                authorizedRevivedRootPID = nil
            }
            rootPin = .unsettled
            GhosttySurfaceUserdataRegistry.release(surfaceCallbackContext)
            surfaceCallbackContext = nil
            NSLog("Failed to create ghostty surface")
            #if DEBUG
            Self.surfaceLog("createSurface FAILED surface=\(id.uuidString): ghostty_surface_new returned nil")
            if let cfg = GhosttyApp.shared.config {
                let count = Int(ghostty_config_diagnostics_count(cfg))
                Self.surfaceLog("createSurface diagnostics count=\(count)")
                for i in 0..<count {
                    let diag = ghostty_config_get_diagnostic(cfg, UInt32(i))
                    let msg = String(cString: diag.message)
                    Self.surfaceLog("  [\(i)] \(msg)")
                }
            } else {
                Self.surfaceLog("createSurface diagnostics: config=nil")
            }
            #endif
            return
        }
        guard let createdSurface = surface else { return }
        TerminalSurfaceRegistry.shared.registerRuntimeSurface(createdSurface, ownerId: id)
        rendererRealized = true
        recordRuntimeSurfaceCreation()

        // For vsync-driven rendering, Ghostty needs to know which display we're on so it can
        // start a CVDisplayLink with the right refresh rate. If we don't set this early, the
        // renderer can believe vsync is "running" but never deliver frames, which looks like a
        // frozen terminal until focus/visibility changes force a synchronous draw.
        //
        // `view.window?.screen` can be transiently nil during early attachment; fall back to the
        // primary screen so we always set *some* display ID, then update again on screen changes.
        if let screen = view.window?.screen ?? NSScreen.main,
           let displayID = screen.displayID,
           displayID != 0 {
            ghostty_surface_set_display_id(createdSurface, displayID)
        }

        // Size the grid BEFORE any scrollback replay below. `ghostty_surface_new`
        // births every surface at a hardcoded 800x600 placeholder
        // (`ghostty/src/apprt/embedded.zig`), so replaying a transcript first
        // parses it against a grid that is not this pane's width. Soft-wrapped
        // lines survive that -- a later resize reflows them -- but the absolute
        // cursor addressing in any captured TUI redraw writes glyphs to cells
        // chosen for the placeholder width, and no later resize can move them
        // back. That is layout damage baked in at replay time, which is why it
        // outlives every attempt to fix it by resizing the window.
        ghostty_surface_set_content_scale(createdSurface, scaleFactors.x, scaleFactors.y)
        let backingSize = view.convertToBacking(NSRect(origin: .zero, size: view.bounds.size)).size
        let wpx = pixelDimension(from: backingSize.width)
        let hpx = pixelDimension(from: backingSize.height)
        if wpx > 0, hpx > 0 {
            ghostty_surface_set_size(createdSurface, wpx, hpx)
            lastPixelWidth = wpx
            lastPixelHeight = hpx
            lastXScale = scaleFactors.x
            lastYScale = scaleFactors.y
        }

        // restore-replay-residuals: pre-crash scrollback replay via
        // `ghostty_surface_process_output` -- bypasses the pty entirely
        // (writing to the pty *master* would appear as new keyboard INPUT to
        // the revived child, not output) -- is deferred to
        // `seedRevivedScrollbackIfPending()` rather than run here. Doing it
        // here would replay the transcript's absolute-cursor-positioned
        // redraws against whatever transitional size the surface happens to
        // have at `ghostty_surface_new` time; on the primary-window restore
        // path that size is not proven final yet (`restoreSessionSnapshot`
        // runs before `setFrame(restoredFrame)`), so replay damage gets
        // baked in at the wrong width and survives every later resize. The
        // actual `pendingReviveSeed` storage is armed last, near the end of
        // this function -- see that site for why and for the accepted
        // live-output interleaving tradeoff.
        // restore-replay-residuals (fresh-spawn scrollback collapse): a
        // fresh spawn with prepared seed text defers tap registration the
        // same way a revive does, below -- its seeded historical text must
        // not be captured into the new session's own `wal.log` either.
        let willDeferSeedAndTap = consumedReviveDescriptor != nil
            || (consumedFreshSeedText?.isEmpty == false)
        if !willDeferSeedAndTap {
            // Register the PTY tee now that the runtime surface
            // definitely exists, wiring it into the session WAL writer. See
            // SessionOutputTapSpike.swift (SessionWALStore). The revive case
            // registers this later, inside `seedRevivedScrollbackIfPending()`;
            // the fresh-spawn-with-seed-text case registers it later too,
            // inside `replayRevivedScrollback`'s finish work.
            outputTapContext?.release()
            outputTapContext = SessionWALStore.shared.register(
                surface: createdSurface,
                surfaceId: id.uuidString,
                workingDirectory: resolvedWorkingDirectory
            )
        }
        if SessionMachineryGate.isUnitTesting {
            return
        }
        // childPID/ptyPath may not be available yet (the child may not have
        // spawned). Bounded retry, re-reading `self.surface` fresh each
        // attempt rather than caching `createdSurface` across the delay --
        // see resolveSessionWALIdentity's doc comment. Also the trigger for
        // re-escrow (`attemptSessionEscrow`, inside the retry loop) after a
        // successful revival: it runs unconditionally for every surface, so
        // a revived surface's live fd gets handed back to the holder again
        // exactly like a freshly spawned one, with no special-casing needed
        // here.
        resolveSessionWALIdentity(surfaceId: id.uuidString, attempt: 0)

        // Some GhosttyKit builds can drop inherited font_size during post-create
        // config/scale reconciliation. If runtime points don't match the inherited
        // template points, re-apply via binding action so all creation paths
        // (new surface, split, new workspace) preserve zoom from the source terminal.
        if let inheritedFontPoints = configTemplate?.fontSize,
           inheritedFontPoints > 0 {
            let currentFontPoints = programaCurrentSurfaceFontSizePoints(createdSurface)
            let shouldReapply = {
                guard let currentFontPoints else { return true }
                return abs(currentFontPoints - inheritedFontPoints) > 0.05
            }()
            if shouldReapply {
                let action = String(format: "set_font_size:%.3f", inheritedFontPoints)
                _ = performBindingAction(action)
            }
        }

        // Re-apply the desired focus state after creation so the live runtime
        // surface converges with any focus changes that happened while the
        // surface was being initialized.
        pushedGhosttyFocus = nil
        syncGhosttyFocus()

        flushPendingSocketInputIfNeeded()

        // Kick an initial draw after creation/size setup. On some startup paths Ghostty can
        // miss the first vsync callback and sit on a blank frame until another focus/visibility
        // transition nudges the renderer.
        view.forceRefreshSurface()
        ghostty_surface_refresh(createdSurface)

        // restore-replay-residuals: arm the deferred REVIVE seed LAST, after
        // every other piece of post-creation setup above (WAL identity
        // resolution, font/focus reconciliation, pending socket input
        // flush, initial redraw kick). This closes a structural reentrancy
        // window: if any layout path calls `updateSize` reentrantly *during*
        // `createSurface` (unproven but untraced), it must find
        // `pendingReviveSeed` still nil and no-op -- only the first
        // `updateSize` call landing strictly after `createSurface` returns
        // (or the fallback timer below) is allowed to trigger the seed. The
        // FRESH-spawn arm below does not use `pendingReviveSeed` at all --
        // see that arm for why it dispatches its own replay directly
        // instead.
        //
        // Accepted tradeoff: the pty is live from the moment
        // `ghostty_surface_new` succeeds, so live output can render before
        // this deferred historical seed runs, for up to
        // ~150ms (a minimum, not a cap: `asyncAfter` can slip further under
        // main-queue pressure). Any live output *painted* during that window
        // is overwritten on screen when the seed finally runs (seeding
        // always writes over whatever is currently displayed) -- that part
        // is cosmetic. But the PTY tee is also deferred until the same
        // point (see the tee-registration comment above), so any pty bytes
        // that arrive during this window are never appended to this
        // session's own `wal.log` at all -- a real, if small, WAL recording
        // gap, not just a cosmetic one. It is bounded and self-healing: the
        // next periodic frame capture (`SessionWALPolicy.frameCaptureInterval`
        // in SessionWALStore.swift, ~25s) re-snapshots the full on-screen
        // state regardless of what the WAL missed, so the durable loss from
        // this window is at most the delta between two frame captures, not
        // an unbounded gap. Combined with the SIGWINCH nudge fired
        // immediately after seeding (in `seedRevivedScrollbackIfPending`),
        // which makes any live TUI that survived the relaunch repaint over
        // whatever artifacts remain, this is judged an acceptable tradeoff.
        // A true ordering barrier -- buffering all live pty output until the
        // seed commits -- would need cooperation from ghostty itself and is
        // disproportionate to a bounded, self-healing window.
        if let consumedReviveDescriptor {
            pendingReviveSeed = (
                text: consumedReviveDescriptor.scrollbackText ?? "",
                resetModes: revivedShellOwnsTerminal,
                workingDirectory: resolvedWorkingDirectory
            )
            // Divider-race fix: if this surface is being created as part of an
            // in-flight `restoreSessionSnapshot` pass, gate seed consumption
            // until that pass explicitly clears it (after divider positions
            // are applied + one settled main-queue turn) -- see
            // `isGatedForSessionRestoreSettle`'s doc comment.
            if TerminalSurface.isSessionRestoreSettling {
                isGatedForSessionRestoreSettle = true
                gatedRestoreGeneration = TerminalSurface.currentSessionRestoreGeneration
                TerminalSurface.addAwaitingRestoreSettle(self)
            }
            // Bounded fallback: covers a surface created already at its
            // final size, where no further `updateSize` call ever lands to
            // trigger the primary path in `seedRevivedScrollbackIfPending()`.
            // Also the safety net if the gate above is somehow never cleared
            // -- see `scheduleReviveSeedFallbackTimer`'s bounded re-arm.
            scheduleReviveSeedFallbackTimer()
        } else if let consumedFreshSeedText, !consumedFreshSeedText.isEmpty {
            // restore-replay-residuals (fresh-spawn scrollback collapse):
            // the revive path above defers because its raw WAL bytes are
            // width-sensitive (PR #242); `consumedFreshSeedText` is
            // sanitized, reflowable plain text
            // (`SessionFreshSpawnScrollbackSeed.preparedText`), with no
            // width dependency to protect, so it replays immediately here,
            // before the fresh shell this surface just spawned has a
            // chance to print its own prompt -- the seed lands first,
            // ahead of the shell's first output in practice, though not
            // guaranteed -- the child is spawned on ghostty's IO thread at
            // `ghostty_surface_new` and can in principle win the race to
            // print before this call's queue dispatch lands; if it does,
            // the seed still appends at the cursor rather than overwriting
            // a prompt. `resetModes: false` because
            // the mode-disable sequence is already baked into
            // `consumedFreshSeedText` upstream; applying it twice would be
            // redundant. `pendingReviveWinchPGID`/`pendingReviveWinchChildPID`
            // are never set on this path, so `replayRevivedScrollback`'s
            // post-seed SIGWINCH nudge is a no-op here -- there is no
            // pre-crash TUI to repaint. Called directly, not through
            // `seedRevivedScrollbackIfPending`: this text needs neither the
            // settle gate (nothing width-sensitive to protect) nor a
            // main-queue hop -- that function's hop exists to keep
            // `ghostty_surface_process_output` off the caller's AppKit
            // layout pass (#285), and that call already runs on
            // `reviveReplayQueue`, not on this synchronous call's
            // main-thread portion (a `surface` read, two field reads, and a
            // queue dispatch).
            replayRevivedScrollback(
                pending: (
                    text: consumedFreshSeedText,
                    resetModes: false,
                    workingDirectory: resolvedWorkingDirectory
                ),
                trigger: "fresh-seed-immediate"
            )
        }

        NotificationCenter.default.post(
            name: .terminalSurfaceDidBecomeReady,
            object: self,
            userInfo: [
                "surfaceId": id,
                "workspaceId": tabId
            ]
        )
        isSurfaceReady = true

#if DEBUG
        let runtimeFontText = programaCurrentSurfaceFontSizePoints(createdSurface).map {
            String(format: "%.2f", $0)
        } ?? "nil"
        dlog(
            "zoom.create.done surface=\(id.uuidString.prefix(5)) context=\(programaSurfaceContextName(surfaceContext)) " +
            "runtimeFont=\(runtimeFontText)"
        )
#endif
    }

    private static let sessionWALIdentityMaxRetries = 6
    private static let sessionWALIdentityRetryInterval: TimeInterval = 0.5

    /// Session WAL identity resolution: retries `SessionWALStore
    /// .resolveSurfaceIdentity` a bounded number of times, spaced out, so a
    /// child process that has not spawned yet at surface-creation time still
    /// gets its `childPID`/`ptyPath` recorded once it does. Re-reads
    /// `self.surface` fresh on every attempt (never captures the surface
    /// pointer passed into `createSurface` across the delay) so a surface
    /// torn down mid-retry is simply skipped rather than dereferenced --
    /// `surface` is set to nil synchronously at the top of
    /// `teardownSurface()`, before any async free runs. Not on the keystroke
    /// path: called once at surface creation, then at most
    /// `sessionWALIdentityMaxRetries` more times, spaced
    /// `sessionWALIdentityRetryInterval` apart.
    private func resolveSessionWALIdentity(surfaceId: String, attempt: Int) {
        guard let surface else { return }
        let identity = SessionWALStore.resolveSurfaceIdentity(surface: surface)
        // The first sighting of a spawned child: still this terminal's, as Programa just started it.
        // A revived surface settled its root at creation.
        if case .unsettled = rootPin, let childPID = identity.childPID {
            rootPin = .settled(BrowseeTrustGrant.pinRoot(
                pid: childPID, started: TerminalController.processStart(childPID), recorded: nil, revived: false
            ))
        }
        if identity.childPID != nil || identity.ptyPath != nil {
            SessionWALStore.shared.updateSurfaceIdentity(
                surfaceId: surfaceId,
                childPID: identity.childPID,
                childStarted: pinnedRoot.flatMap { $0.pid == identity.childPID ? $0.started : nil },
                ptyPath: identity.ptyPath
            )
        }
        if !hasAttemptedSessionEscrow, let childPID = identity.childPID {
            attemptSessionEscrow(surface: surface, surfaceId: surfaceId, childPID: childPID)
        }
        let stillMissing = identity.childPID == nil || identity.ptyPath == nil
        guard stillMissing, attempt < Self.sessionWALIdentityMaxRetries else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sessionWALIdentityRetryInterval) { [weak self] in
            self?.resolveSessionWALIdentity(surfaceId: surfaceId, attempt: attempt + 1)
        }
    }

    /// Tells the escrow holder to drop this session, but only when the
    /// surface is going away because the user closed it for good.
    ///
    /// The holder keeps a dup of the pty master, so freeing the app-side
    /// surface is not enough to hang up the terminal: without this the shell
    /// and whatever agent is running in it stay alive, invisible to the app,
    /// until the holder exits. A session closed while the app keeps running
    /// is not even covered by `unclaimedSessionTTL`, which only starts once a
    /// session is draining.
    ///
    /// Two conditions, both required:
    ///
    /// - `reason == "teardown"`, i.e. `teardownSurface()`. That is the path
    ///   `ClosedTerminalUndoStore`'s `finalize` runs, so the close-undo grace
    ///   period has already elapsed and nothing can restore this surface.
    ///   `deinit` is deliberately excluded: a surface can be deallocated for
    ///   reasons that are not a user-visible close.
    /// - the app is not terminating. Sessions open at quit MUST stay
    ///   escrowed -- reattaching them on the next launch is the entire point
    ///   of escrow, and releasing here would silently kill every running
    ///   agent on every app update.
    nonisolated static func shouldReleaseEscrowOnTeardown(
        reason: String,
        isApplicationTerminating: Bool
    ) -> Bool {
        reason == "teardown" && !isApplicationTerminating
    }

    nonisolated static func unregisterSessionWALForTeardown(
        surface: ghostty_surface_t?,
        surfaceId: String,
        reason: String,
        isApplicationTerminating: Bool,
        completion: (@Sendable () -> Void)? = nil
    ) {
        SessionWALStore.shared.unregister(
            surface: surface,
            surfaceId: surfaceId,
            deleteDirectory: shouldReleaseEscrowOnTeardown(
                reason: reason,
                isApplicationTerminating: isApplicationTerminating
            ),
            completion: completion
        )
    }

    /// `SessionEscrowClient`'s resend hook: a replacement holder knows none of
    /// the sessions the dead one held, so every still-open surface among
    /// `surfaceIds` escrows a fresh duplicate of its master again. Surfaces
    /// already torn down are skipped.
    nonisolated static func reescrowLiveSurfacesAfterHolderLoss(_ surfaceIds: Set<String>) {
        DispatchQueue.main.async {
            for surface in TerminalSurfaceRegistry.shared.allSurfaces()
            where surfaceIds.contains(surface.id.uuidString) {
                surface.reescrowAfterHolderLoss()
            }
        }
    }

    /// Re-runs the escrow this surface already did once, from whichever master
    /// it still owns: the runtime surface's, or an unconsumed revive descriptor's.
    private func reescrowAfterHolderLoss() {
        guard hasAttemptedSessionEscrow else { return }
        if let surface {
            guard let childPID = SessionWALStore.resolveSurfaceIdentity(surface: surface).childPID else { return }
            attemptSessionEscrow(surface: surface, surfaceId: id.uuidString, childPID: childPID)
        } else if let reviveDescriptor {
            hasAttemptedSessionEscrow = false
            escrowRevivedDescriptorImmediately(reviveDescriptor)
        }
    }

    /// Escrows a revive descriptor's master fd at panel construction, before any
    /// runtime surface exists. Sets `hasAttemptedSessionEscrow` first so the
    /// identity retry loop (`resolveSessionWALIdentity`, run at realization)
    /// keeps its one-shot discipline and never double-escrows the same surface.
    /// The escrow facts land via `SessionWALStore.stampDeferredReviveEscrow`,
    /// which is safe to call before the WAL writer's full registration.
    private func escrowRevivedDescriptorImmediately(_ descriptor: TerminalSurfaceReviveDescriptor) {
        guard !hasAttemptedSessionEscrow else { return }
        hasAttemptedSessionEscrow = true
        guard let childPID = Int32(exactly: descriptor.childPID) else { return }
        let dupedFD = fcntl(descriptor.masterFD, F_DUPFD_CLOEXEC, 0)
        guard dupedFD >= 0 else { return }
        let surfaceId = id.uuidString
        let walWorkingDirectory = workingDirectory
        // The original spawn's start time, not this run's read: a restore after the next relaunch
        // must compare against the process Programa started, whoever holds the pid now.
        let childStarted = descriptor.childStarted
        SessionEscrowClient.shared.escrow(
            surfaceId: surfaceId,
            dupedMasterFD: dupedFD,
            childPID: childPID
        ) { result in
            guard let result else {
                dilog("escrow.reattach", "early_reescrow session=\(surfaceId.prefix(8)) outcome=failed")
                return
            }
            dilog("escrow.reattach", "early_reescrow session=\(surfaceId.prefix(8)) outcome=ok")
            SessionWALStore.shared.stampDeferredReviveEscrow(
                surfaceId: surfaceId,
                socketPath: result.socketPath,
                token: result.tokenHex,
                childPID: childPID,
                childStarted: childStarted,
                workingDirectory: walWorkingDirectory
            )
        }
    }

    /// Escrow trigger for issue #182 (`Sources/SessionEscrow.swift`).
    /// Reads the raw pty master fd and duplicates it (`F_DUPFD_CLOEXEC`,
    /// so the copy never leaks into spawned children) -- both on the main
    /// actor, matching the cost class of the sibling `child_pid`/
    /// `pty_path` accessors in `resolveSessionWALIdentity` -- then hands the
    /// dup off to `SessionEscrowClient` on its own background queue for the
    /// actual (potentially blocking) socket send. Guarded by
    /// `hasAttemptedSessionEscrow`, set before the dup even happens, so a
    /// surface only ever attempts this once regardless of how many
    /// `resolveSessionWALIdentity` retries follow. Never touches the
    /// ghostty-owned fd itself: `ghostty_surface_pty_master_fd` does not
    /// dup or transfer ownership, so a duplicate here is required before the
    /// fd can safely outlive this surface.
    private func attemptSessionEscrow(surface: ghostty_surface_t, surfaceId: String, childPID: Int32) {
        guard !SessionMachineryGate.isUnitTesting else { return }
        hasAttemptedSessionEscrow = true
        let rawMasterFD = ghostty_surface_pty_master_fd(surface)
        guard rawMasterFD >= 0 else { return }
        let dupedFD = fcntl(rawMasterFD, F_DUPFD_CLOEXEC, 0)
        guard dupedFD >= 0 else { return }
        SessionEscrowClient.shared.escrow(
            surfaceId: surfaceId,
            dupedMasterFD: dupedFD,
            childPID: childPID
        ) { result in
            guard let result else { return }
            SessionWALStore.shared.markEscrowed(
                surfaceId: surfaceId,
                socketPath: result.socketPath,
                token: result.tokenHex
            )
            DispatchQueue.main.async {
                // Escrowed must imply snapshotted: the periodic autosave leaves an
                // 8-60s gap where this session is held by the escrow holder but
                // missing from the persisted snapshot, so a crash in that gap
                // strands the live process invisibly until the unclaimed TTL.
                AppDelegate.shared?.sessionAutosave.requestPromptSave(source: "escrowRegistered")
            }
        }
    }

    /// restore-replay-residuals: seeds pre-crash scrollback into a revived
    /// surface once it has reached a settled size, then delivers the
    /// one-shot post-revive SIGWINCH nudge. Two triggers race to call this;
    /// whichever runs first wins and the other becomes a no-op because
    /// `pendingReviveSeed` is cleared under the same main-thread discipline
    /// the rest of this file uses for surface state:
    /// - `updateSize`, on the first call after creation, fired only after
    ///   that call has applied its geometry (`"updateSize-applied"`) or
    ///   determined the existing geometry already matches
    ///   (`"updateSize-unchanged"`) -- either way, real, laid-out geometry
    ///   pushed down from AppKit, unlike the transitional/placeholder size
    ///   `createSurface` sees.
    /// - a bounded fallback timer (`"fallback-timer"`, scheduled at the end
    ///   of `createSurface`) for the case where no `updateSize` call ever
    ///   arrives.
    /// - `"restore-settle-gate-cleared"`, from
    ///   `TerminalSurface.clearSessionRestoreGateAndFlushPendingSurfaces(generation:)`,
    ///   for a surface that arrived at every other trigger while still gated.
    ///
    /// Divider-race fix: no-ops entirely while `isGatedForSessionRestoreSettle`
    /// is still active, regardless of which trigger calls in -- an `updateSize`
    /// landing during an in-flight `restoreSessionSnapshot` pass can still be at
    /// bonsplit's pre-restore-divider width, not the persisted one.
    private func seedRevivedScrollbackIfPending(trigger: String) {
        guard !isGatedForSessionRestoreSettle else { return }
        guard let pending = pendingReviveSeed else { return }
        pendingReviveSeed = nil
        guard surface != nil else { return }

        // #285: the replay must not run inside the caller's AppKit layout pass,
        // and must not be handed to ghostty in one piece.
        //
        // `ghostty_surface_process_output` holds ghostty's
        // `renderer_state.mutex` for the entire buffer it is given
        // (ghostty/src/termio/Termio.zig:678), and the VT stream handler
        // pushes to the renderer mailbox with a *blocking* `.forever` policy
        // (ghostty/src/termio/stream_handler.zig:172). A transcript large
        // enough to fill that mailbox therefore parks the main thread while it
        // still holds the very mutex the renderer needs in order to drain it —
        // the app wedges with no way out, which is what shipped in 0.4.225.
        //
        // Hopping to the next main-queue turn gets this off the layout pass;
        // feeding bounded chunks means each `process_output` call returns (and
        // so releases the mutex) long enough for the renderer to drain between
        // them. Chunk boundaries are safe anywhere: the VT parser is a stream
        // parser and already handles escape sequences and UTF-8 code points
        // split across reads, because real PTY reads split them too.
        //
        // 0.4.231: chunking alone is not enough. Every OSC sequence in the
        // replayed transcript that produces an apprt surface message (title
        // set OSC 0/2, pwd report OSC 7 -- shells emit these on every prompt)
        // is pushed by ghostty's stream handler into the app mailbox
        // (`BlockingQueue(Message, 64)`, ghostty/src/App.zig:662), which also
        // blocks with a `.forever` policy once full
        // (ghostty/src/termio/stream_handler.zig:126-137). The ONLY drainer of
        // that mailbox is `ghostty_app_tick`, which Programa runs on the main
        // thread (`GhosttyApp.swift`). Chunking the renderer mailbox does
        // nothing for this one: the renderer mailbox has an independent
        // drainer thread, but the app mailbox's only drainer is the very
        // thread running the replay. A transcript with more than 64
        // surface-message-producing sequences self-deadlocks the main thread
        // on the 65th push no matter how small the chunks are. The chunk loop
        // (and the trailing mode-reset write) therefore runs on
        // `reviveReplayQueue`, a background serial queue, not on main.
        // `ghostty_surface_process_output` is safe to call off-main: it is
        // ghostty's documented "manual API that users can call"
        // (ghostty/src/termio/Termio.zig:764-767) and takes
        // `renderer_state.mutex` itself -- the PTY read thread already calls
        // it from a non-main thread.
        DispatchQueue.main.async { [weak self] in
            self?.replayRevivedScrollback(pending: pending, trigger: trigger)
        }
    }

    /// Largest slice handed to a single `ghostty_surface_process_output` call
    /// during a revive replay. Small enough that one call cannot fill the
    /// renderer mailbox while holding `renderer_state.mutex` — see the comment
    /// in `seedRevivedScrollbackIfPending`.
    private static let reviveReplayChunkBytes = 8 * 1024

#if DEBUG
    /// Test-only observation hook: invoked once per `ghostty_surface_process_output`
    /// chunk during a revive replay, with `Thread.isMainThread` captured at the
    /// moment of that call. Regression tests use this to assert the replay loop
    /// never runs on the main thread (see the 0.4.231 app-mailbox deadlock
    /// documented on `seedRevivedScrollbackIfPending`).
    static var reviveReplayChunkObserverForTesting: ((_ isMainThread: Bool) -> Void)?

    /// Test-only entry point that drives the SAME production replay pipeline
    /// (`replayRevivedScrollback`) with a caller-supplied transcript, calling
    /// `completion` once the replay — including its post-replay finish work —
    /// has completed.
    func replayRevivedScrollbackForTesting(text: String, completion: @escaping () -> Void) {
        let pending: (text: String, resetModes: Bool, workingDirectory: String?) = (
            text: text,
            resetModes: false,
            workingDirectory: nil
        )
        replayRevivedScrollback(pending: pending, trigger: "testing", completion: completion)
    }
#endif

    /// Feeds `pending`'s transcript to ghostty and performs the post-replay
    /// finish work. The chunk loop (and trailing mode-reset write) runs on
    /// `reviveReplayQueue`, off the main thread -- see the 0.4.231 comment on
    /// `seedRevivedScrollbackIfPending` for why. Finish work that touches
    /// `TerminalSurface` state (the debug log, PTY tee registration, SIGWINCH
    /// delivery) hops back to main afterward. `completion` -- used only by
    /// the DEBUG testing entry point above -- fires after that finish work
    /// completes, whether or not the surface was still live to receive it.
    private func replayRevivedScrollback(
        pending: (text: String, resetModes: Bool, workingDirectory: String?),
        trigger: String,
        completion: @escaping () -> Void = {}
    ) {
        // The surface can be torn down between the trigger and this hop (pane
        // closed mid-restore); dropping the replay is the correct outcome.
        guard let capturedSurface = surface else {
            completion()
            return
        }

        let surfaceIdString = id.uuidString
        let workingDirectory = pending.workingDirectory
        let pgid = pendingReviveWinchPGID
        let childPID = pendingReviveWinchChildPID
        pendingReviveWinchPGID = nil
        pendingReviveWinchChildPID = nil

        // Read into locals up front so the closure below has no reason to reach `self` other
        // than the `[weak self]` capture it needs for the main-queue hop at the end -- a `Self.`
        // static reference inside the closure would also capture `self` (strongly, to resolve
        // the dynamic type), which is a second, redundant path to the same capture.
        let reviveReplayChunkBytes = Self.reviveReplayChunkBytes
#if DEBUG
        let reviveReplayChunkObserverForTesting = Self.reviveReplayChunkObserverForTesting
#endif

        // `weak self` here (not just on the inner hop) is what actually lets the surface
        // deallocate mid-replay: without it the compiler captures `self` strongly by default
        // to make it available to the inner closure's own `[weak self]`.
        reviveReplayQueue.async { [reviveReplayCanceled, weak self] in
            // The chunk loop runs to completion here rather than yielding the
            // run loop between chunks. Releasing the mutex is what breaks the
            // deadlock; yielding as well would additionally let live output
            // from the revived shell land *between* chunks and interleave
            // itself into the middle of the historical transcript. A tight
            // loop keeps that window down to the gap between two calls.
            let bytes = Array(pending.text.utf8)
            var offset = 0
            while offset < bytes.count {
                if reviveReplayCanceled.withLock({ $0 }) { break }
                let end = min(offset + reviveReplayChunkBytes, bytes.count)
                bytes.withUnsafeBufferPointer { buffer in
                    guard let baseAddress = buffer.baseAddress else { return }
                    UnsafeRawPointer(baseAddress + offset)
                        .withMemoryRebound(to: CChar.self, capacity: end - offset) { chunk in
                            ghostty_surface_process_output(capturedSurface, chunk, UInt(end - offset))
                        }
                }
                offset = end
#if DEBUG
                reviveReplayChunkObserverForTesting?(Thread.isMainThread)
#endif
            }

            // The seeded transcript is historical: any DECSET inside it was
            // balanced by a DECRST that the relaunch-killed program never
            // sent, so replaying it re-arms the mode in this fresh terminal
            // for good. Disarm mouse tracking before live output resumes --
            // otherwise the revived shell's bare prompt fills with mouse
            // motion reports.
            if !bytes.isEmpty, pending.resetModes, !reviveReplayCanceled.withLock({ $0 }) {
                let modeReset = Data(TerminalReplayModeReset.disableSequence.utf8)
                modeReset.withUnsafeBytes { rawBuffer in
                    guard let baseAddress = rawBuffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    ghostty_surface_process_output(capturedSurface, baseAddress, UInt(rawBuffer.count))
                }
            }

            DispatchQueue.main.async { [weak self] in
                defer { completion() }
                guard let self, self.surface == capturedSurface else { return }

                #if DEBUG
                let currentSize = ghostty_surface_size(capturedSurface)
                dlog(
                    "session.escrow.revive.seed surface=\(surfaceIdString.prefix(8)) bytes=\(bytes.count) " +
                    "px=\(currentSize.width_px)x\(currentSize.height_px) grid=\(currentSize.columns)x\(currentSize.rows) trigger=\(trigger)"
                )
                #endif

                // Register the PTY tee now -- deliberately after seeding, so
                // this replay text is never captured into the new session's own
                // `wal.log`. Mirrors the non-revive registration in `createSurface`.
                self.outputTapContext?.release()
                self.outputTapContext = SessionWALStore.shared.register(
                    surface: capturedSurface,
                    surfaceId: surfaceIdString,
                    workingDirectory: workingDirectory
                )

                // Post-seed SIGWINCH: a live TUI that survived the relaunch (and
                // thus handles SIGWINCH) repaints over any replay artifacts on its
                // own, so the user does not have to resize the window by hand.
                // SIGWINCH's default disposition is ignore, so delivering it to a
                // stale/reused pgid or pid is a silent no-op, not a hazard.
                if let pgid, pgid > 0 {
                    killpg(pgid, SIGWINCH)
                    #if DEBUG
                    dlog("session.escrow.revive.winch surface=\(surfaceIdString.prefix(8)) pgid=\(pgid) child=0")
                    #endif
                } else if let childPID, childPID > 0 {
                    kill(pid_t(childPID), SIGWINCH)
                    #if DEBUG
                    dlog("session.escrow.revive.winch surface=\(surfaceIdString.prefix(8)) pgid=0 child=\(childPID)")
                    #endif
                }
            }
        }
    }

    /// Whether applying this size would only move pixels inside the grid Ghostty
    /// already has: same scale, and no column or row can change. The caller
    /// decides whether withholding such a write is allowed right now.
    func isSameGridPixelResize(backingSize: CGSize, xScale: CGFloat, yScale: CGFloat) -> Bool {
        guard let surface, lastPixelWidth > 0, lastPixelHeight > 0,
              scaleApproximatelyEqual(xScale, lastXScale),
              scaleApproximatelyEqual(yScale, lastYScale) else { return false }
        let wpx = pixelDimension(from: backingSize.width)
        let hpx = pixelDimension(from: backingSize.height)
        guard wpx > 0, hpx > 0, wpx != lastPixelWidth || hpx != lastPixelHeight else { return false }
        let applied = ghostty_surface_size(surface)
        return TerminalResizeCoalescing.isSameGridPixelChange(
            from: TerminalResizeCoalescing.AppliedGrid(
                columns: UInt32(applied.columns),
                rows: UInt32(applied.rows),
                widthPx: applied.width_px,
                heightPx: applied.height_px,
                cellWidthPx: applied.cell_width_px,
                cellHeightPx: applied.cell_height_px
            ),
            targetWidthPx: wpx,
            targetHeightPx: hpx
        )
    }

    @discardableResult
    func updateSize(
        width: CGFloat,
        height: CGFloat,
        xScale: CGFloat,
        yScale: CGFloat,
        backingSize: CGSize? = nil
    ) -> Bool {
        guard let surface = surface else { return false }

        let resolvedBackingWidth = backingSize?.width ?? (width * xScale)
        let resolvedBackingHeight = backingSize?.height ?? (height * yScale)
        let wpx = pixelDimension(from: resolvedBackingWidth)
        let hpx = pixelDimension(from: resolvedBackingHeight)
        // No valid geometry yet -- do not seed here, there is nothing settled
        // to seed against.
        guard wpx > 0, hpx > 0 else { return false }

        let scaleChanged = !scaleApproximatelyEqual(xScale, lastXScale) || !scaleApproximatelyEqual(yScale, lastYScale)
        let sizeChanged = wpx != lastPixelWidth || hpx != lastPixelHeight

        #if DEBUG
        Self.sizeLog("updateSize-call surface=\(id.uuidString.prefix(8)) size=\(wpx)x\(hpx) prev=\(lastPixelWidth)x\(lastPixelHeight) changed=\((scaleChanged || sizeChanged) ? 1 : 0)")
        #endif

        guard scaleChanged || sizeChanged else {
            // restore-replay-residuals: scale/size already match what this
            // surface was created with -- the "created already at its final
            // size, no further layout change ever arrives" case. Seed here,
            // against the size that is already correct, rather than relying
            // solely on the fallback timer to ever trigger the primary path.
            if pendingReviveSeed != nil {
                seedRevivedScrollbackIfPending(trigger: "updateSize-unchanged")
            }
            return false
        }

        #if DEBUG
        if sizeChanged {
            let win = attachedView?.window != nil ? "1" : "0"
            Self.sizeLog("updateSize surface=\(id.uuidString.prefix(8)) size=\(wpx)x\(hpx) prev=\(lastPixelWidth)x\(lastPixelHeight) win=\(win)")
        }
        #endif

        if scaleChanged {
            ghostty_surface_set_content_scale(surface, xScale, yScale)
            lastXScale = xScale
            lastYScale = yScale
        }

        if sizeChanged {
            ghostty_surface_set_size(surface, wpx, hpx)
            lastPixelWidth = wpx
            lastPixelHeight = hpx
        }

        // restore-replay-residuals: seed AFTER the geometry above has been
        // applied. Seeding any earlier in this function (e.g. at the top,
        // before `ghostty_surface_set_size` runs) would replay against the
        // size the surface had *before* this very call applies the new
        // geometry -- exactly the transitional-size replay damage this
        // deferred-seed mechanism exists to prevent.
        if pendingReviveSeed != nil {
            seedRevivedScrollbackIfPending(trigger: "updateSize-applied")
        }

        // Let Ghostty continue rendering on its own wakeups for steady-state frames.
        return true
    }

    /// Ask Ghostty to redraw after committed text input, without the geometry
    /// reconciliation `forceRefresh` does.
    ///
    /// PERF (#183): this runs after every printable keystroke. `forceRefresh`
    /// additionally reasserts the display id and calls `forceRefreshSurface()`,
    /// which exist for *topology* changes -- split close/reparent, and the
    /// stuck-vsync state after wake-from-sleep -- none of which a character can
    /// cause. Typing changes the grid contents, not the surface's size or which
    /// display it lives on.
    ///
    /// The early-out conditions are deliberately identical to `forceRefresh`'s,
    /// so *when* a redraw happens is unchanged; only the work done differs.
    func requestRedrawAfterInput() {
        guard let view = attachedView,
              view.window != nil,
              view.bounds.width > 0,
              view.bounds.height > 0 else {
            return
        }
        guard let surface = self.surface else { return }
        ghostty_surface_refresh(surface)
    }

    /// Force a full size recalculation and surface redraw.
    func forceRefresh(reason: String = "unspecified") {
        // PERF (#183): this diagnostic string is consumed only by the DEBUG-only `dlog` below,
        // and building it unconditionally would interpolate the view's bounds and do a
        // CAMetalLayer cast on every call, including the one that runs after each text-input
        // keystroke. Keep the whole thing inside DEBUG so release builds allocate nothing here.
        #if DEBUG
        let hasSurface = surface != nil
        let viewState: String
        if let view = attachedView {
            let inWindow = view.window != nil
            let bounds = view.bounds
            let metalOK = (view.layer as? CAMetalLayer) != nil
            viewState = "inWindow=\(inWindow) bounds=\(bounds) metalOK=\(metalOK) hasSurface=\(hasSurface)"
        } else {
            viewState = "NO_ATTACHED_VIEW hasSurface=\(hasSurface)"
        }
        dlog("forceRefresh: \(id) reason=\(reason) \(viewState)")
        #endif
        guard let view = attachedView,
              view.window != nil,
              view.bounds.width > 0,
              view.bounds.height > 0 else {
            return
        }
        guard let currentSurface = self.surface else { return }

        // Re-read self.surface before each ghostty call to guard against the surface
        // being freed during wake-from-sleep geometry reconciliation (issue #432).
        // The surface can be invalidated between calls when AppKit layout triggers
        // view lifecycle changes (e.g., forceRefreshSurface → layout → deinit → free).

        // Reassert display id on topology churn (split close/reparent) before forcing a refresh.
        // This avoids a first-run stuck-vsync state where Ghostty believes vsync is active
        // but callbacks have not resumed for the current display.
        if let displayID = (view.window?.screen ?? NSScreen.main)?.displayID,
           displayID != 0 {
            ghostty_surface_set_display_id(currentSurface, displayID)
        }

        view.forceRefreshSurface()
        guard let surface = self.surface else { return }
        ghostty_surface_refresh(surface)
    }

    func applyWindowBackgroundIfActive() {
        surfaceView.applyWindowBackgroundIfActive()
    }

    /// Keep `desiredFocusState` in sync when the hosted view's responder chain
    /// pushes focus itself through `syncGhosttyFocus` (bypassing `setFocus`).
    /// Without this, `createSurface` would replay a stale state on recreation.
    ///
    /// `desiredFocusState` must have exactly one writer per focus transition:
    /// either this method (paired with a `syncGhosttyFocus` call, or standing in
    /// for one that's deferred) or `setFocus`, never both for the same
    /// transition. Calling this immediately before `setFocus` for the same
    /// transition pre-sets the value `setFocus`'s dedup guard checks against,
    /// which makes it silently skip the real Ghostty focus push.
    func recordExternalFocusState(_ focused: Bool) {
        desiredFocusState = focused
    }

    func setFocus(_ focused: Bool, force: Bool = false) {
        if focused {
            realizeQueuedRestoredSurfaceIfNeeded()
        }
        // Only send focus events when the state changes to avoid redundant
        // prompt redraws with zsh themes like Powerlevel10k.
        guard force || focused != desiredFocusState else { return }
        desiredFocusState = focused
        // Track desired state even before the C surface exists (e.g. during
        // layout restoration). createSurface syncs the state once created.
        syncGhosttyFocus(force: force)
    }

    /// Pushes `desiredFocusState` gated on the host window being key. Every Ghostty focus
    /// push goes through here; the hosted view calls it again when its window gains or
    /// loses key status.
    func syncGhosttyFocus(force: Bool = false) {
        guard let surface = surface else { return }
        let focused = desiredFocusState && hostedView.isHostWindowKey
        guard force || pushedGhosttyFocus != focused else { return }
        pushedGhosttyFocus = focused
        ghostty_surface_set_focus(surface, focused)

        // If we focus a surface while it is being rapidly reparented (closing splits, etc),
        // Ghostty's CVDisplayLink can end up started before the display id is valid, leaving
        // hasVsync() true but with no callbacks ("stuck-vsync-no-frames"). Reasserting the
        // display id *after* focusing lets Ghostty restart the display link when needed.
        if focused {
            if let view = attachedView,
               let displayID = (view.window?.screen ?? NSScreen.main)?.displayID,
               displayID != 0 {
                ghostty_surface_set_display_id(surface, displayID)
            }
        }
    }

    func setOcclusion(_ visible: Bool) {
        guard let surface = surface else { return }
        ghostty_surface_set_occlusion(surface, visible)
    }

    var isRendererRealized: Bool { hasLiveSurface && rendererRealized }
    var isRendererPortalVisible: Bool { rendererPortalVisible }

    func setRendererPortalVisible(_ visible: Bool) {
        let wasVisible = rendererPortalVisible
        rendererPortalVisible = visible
        if visible || wasVisible {
            noteBecameVisibleForRendererReclamation()
        }
        if !visible && isRendererRealized {
            Task { @MainActor in
                RendererRealizationController.shared.noteSurfaceBecameHidden()
            }
        }
    }

    func noteBecameVisibleForRendererReclamation() {
        rendererLastVisibleAt = Date().timeIntervalSince1970
    }

    @MainActor
    func releaseRenderer() {
        guard rendererRealized, !rendererPortalVisible else { return }
        guard let surface = liveSurfaceForGhosttyAccess(reason: "renderer.release") else { return }
        if ghostty_surface_set_renderer_realized(surface, false) {
            rendererRealized = false
        }
    }

    @MainActor
    func realizeRenderer() {
        guard !rendererRealized else { return }
        guard let surface = liveSurfaceForGhosttyAccess(reason: "renderer.realize") else { return }
        if ghostty_surface_set_renderer_realized(surface, true) {
            rendererRealized = true
        } else {
            RendererRealizationController.shared.scheduleImmediatePass()
        }
    }

    func needsConfirmClose() -> Bool {
#if DEBUG
        if let needsConfirmCloseOverrideForTesting {
            return needsConfirmCloseOverrideForTesting
        }
#endif
        guard let surface = surface else { return false }
        return ghostty_surface_needs_confirm_quit(surface)
    }

    /// Every caller of the send functions below is on the main thread; this class is not
    /// annotated, so an off-main call skips the gate instead of trapping.
    private func sendHeldResumeFirst() {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { AgentResumeLaunchGate.releaseBeforeInput(to: self) }
    }

    func sendText(_ text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        sendHeldResumeFirst()
        guard let surface = surface else {
            enqueuePendingSocketInput(.text(data))
            requestBackgroundSurfaceStartIfNeeded()
            return
        }
        writeTextData(data, to: surface)
    }

    /// Sends `text` as one paste. Multi-line text is sent as is only while the foreground program
    /// has bracketed paste (DEC mode 2004) on, so its newlines stay inside one prompt. Otherwise
    /// the terminal turns every pasted newline into Return and a shell would run each line, so the
    /// newlines become spaces and the text arrives as one line at the prompt.
    func sendPaste(_ text: String) {
        guard !text.isEmpty else { return }
        sendHeldResumeFirst()
        guard let surface = surface else {
            enqueuePendingSocketInput(.paste(text))
            requestBackgroundSurfaceStartIfNeeded()
            return
        }
        deliverPaste(text, to: surface)
    }

    private func deliverPaste(_ text: String, to surface: ghostty_surface_t) {
        let resolved = isBracketedPasteEnabled(surface)
            ? text
            : text.replacingOccurrences(of: "[\\r\\n]+", with: " ", options: .regularExpression)
        guard let data = resolved.data(using: .utf8), !data.isEmpty else { return }
        writeTextData(data, to: surface)
    }

    /// Reads DEC mode 2004 from the exported terminal state. Ghostty has no direct mode query, so
    /// this takes the render-grid export with an empty scrollback. Only for rare, user-initiated
    /// sends, never per-keystroke paths. Returns false when the export is unreadable, which
    /// selects the safe single-line delivery.
    private func isBracketedPasteEnabled(_ surface: ghostty_surface_t) -> Bool {
        let surfaceId = id.uuidString
        let exported = surfaceId.withCString { ghostty_surface_render_grid_json(surface, $0, UInt(strlen($0)), 0, 0) }
        defer { ghostty_string_free(exported) }
        guard let ptr = exported.ptr, exported.len > 0 else { return false }
        let json = Data(bytes: ptr, count: Int(exported.len))
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let modes = root["modes"] as? [[String: Any]] else { return false }
        return modes.contains {
            ($0["code"] as? Int) == 2004 && ($0["ansi"] as? Bool) == false && ($0["on"] as? Bool) == true
        }
    }

    @discardableResult
    func sendNamedKey(_ keyName: String) -> Bool {
        guard let event = pendingKeyEvent(for: keyName) else { return false }
        sendHeldResumeFirst()
        if let surface = surface {
            sendKeyEvent(surface: surface, keycode: event.keycode, mods: event.mods)
        } else {
            enqueuePendingSocketInput(.key(event))
            requestBackgroundSurfaceStartIfNeeded()
        }
        return true
    }

    func isKnownNamedKey(_ keyName: String) -> Bool {
        pendingKeyEvent(for: keyName) != nil
    }

    /// Send text with control characters (Return, Tab, etc.) delivered as key
    /// events so the shell processes them, while regular text is sent via the
    /// normal key-text path.  Mirrors `TerminalController.sendSocketText`.
    ///
    /// Before the runtime surface exists the input is queued, like `sendText`,
    /// and flushed in order once it starts. Returns false only when queueing
    /// had to evict older pending input to stay under the pending-input cap.
    @discardableResult
    func sendInput(_ text: String) -> Bool {
        var segments: [PendingSocketInput] = []
        var bufferedText = ""
        var previousWasCR = false
        func flushBuffered() {
            guard !bufferedText.isEmpty else { return }
            segments.append(.keyText(bufferedText))
            bufferedText = ""
        }
        func appendKey(_ keycode: UInt32, label: String) {
            flushBuffered()
            segments.append(.key(PendingKeyEvent(keycode: keycode, mods: GHOSTTY_MODS_NONE, label: label)))
        }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A: // \n — skip if preceded by \r (already sent Return)
                if !previousWasCR {
                    appendKey(0x24, label: "enter") // kVK_Return
                }
                previousWasCR = false
            case 0x0D:
                appendKey(0x24, label: "enter") // kVK_Return
                previousWasCR = true
            case 0x09:
                appendKey(0x30, label: "tab") // kVK_Tab
                previousWasCR = false
            case 0x1B:
                appendKey(0x35, label: "escape") // kVK_Escape
                previousWasCR = false
            default:
                bufferedText.unicodeScalars.append(scalar)
                previousWasCR = false
            }
        }
        flushBuffered()
        guard !segments.isEmpty else { return true }
        sendHeldResumeFirst()

        guard let surface = surface else {
            var evicted = false
            for segment in segments where enqueuePendingSocketInput(segment) {
                evicted = true
            }
            requestBackgroundSurfaceStartIfNeeded()
            return !evicted
        }
        for segment in segments {
            deliver(segment, to: surface)
        }
        return true
    }

    private func deliver(_ input: PendingSocketInput, to surface: ghostty_surface_t) {
        switch input {
        case .text(let chunk):
            writeTextData(chunk, to: surface)
        case .paste(let text):
            deliverPaste(text, to: surface)
        case .keyText(let text):
            var buffer = text
            flushText(&buffer, surface: surface)
        case .key(let event):
            sendKeyEvent(surface: surface, keycode: event.keycode, mods: event.mods)
        }
    }

    private func flushText(_ buffer: inout String, surface: ghostty_surface_t) {
        guard !buffer.isEmpty else { return }
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = GHOSTTY_ACTION_PRESS
        keyEvent.keycode = 0
        keyEvent.mods = GHOSTTY_MODS_NONE
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.unshifted_codepoint = 0
        keyEvent.composing = false
        buffer.withCString { ptr in
            keyEvent.text = ptr
            _ = ghostty_surface_key(surface, keyEvent)
        }
        buffer.removeAll(keepingCapacity: true)
    }

    private func sendKeyEvent(
        surface: ghostty_surface_t,
        keycode: UInt32,
        mods: ghostty_input_mods_e = GHOSTTY_MODS_NONE
    ) {
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = GHOSTTY_ACTION_PRESS
        keyEvent.keycode = keycode
        keyEvent.mods = mods
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.unshifted_codepoint = 0
        keyEvent.composing = false
        keyEvent.text = nil

        // Ghostty derives both the legacy C0 byte and Kitty's CSI-u sequence from a
        // letter key's character, so it needs the text and unshifted codepoint even
        // with Ctrl held.
        let letterText = Self.canonicalLetterText(keycode: keycode, mods: mods)
        if let letterText {
            keyEvent.unshifted_codepoint = letterText.lowercased().unicodeScalars.first?.value ?? 0
            letterText.withCString { ptr in
                keyEvent.text = ptr
                _ = ghostty_surface_key(surface, keyEvent)
            }
        } else {
            _ = ghostty_surface_key(surface, keyEvent)
        }

        // A named key is a complete stroke; let Ghostty decide whether the negotiated
        // protocol reports the release. A press can tear down the runtime surface, so
        // only release into the same one.
        if self.surface == surface {
            keyEvent.action = GHOSTTY_ACTION_RELEASE
            keyEvent.text = nil
            _ = ghostty_surface_key(surface, keyEvent)
        }
    }

    private static func canonicalLetterText(keycode: UInt32, mods: ghostty_input_mods_e) -> String? {
        let letter: String
        switch Int(keycode) {
        case kVK_ANSI_A: letter = "a"
        case kVK_ANSI_B: letter = "b"
        case kVK_ANSI_C: letter = "c"
        case kVK_ANSI_D: letter = "d"
        case kVK_ANSI_E: letter = "e"
        case kVK_ANSI_F: letter = "f"
        case kVK_ANSI_G: letter = "g"
        case kVK_ANSI_H: letter = "h"
        case kVK_ANSI_I: letter = "i"
        case kVK_ANSI_J: letter = "j"
        case kVK_ANSI_K: letter = "k"
        case kVK_ANSI_L: letter = "l"
        case kVK_ANSI_M: letter = "m"
        case kVK_ANSI_N: letter = "n"
        case kVK_ANSI_O: letter = "o"
        case kVK_ANSI_P: letter = "p"
        case kVK_ANSI_Q: letter = "q"
        case kVK_ANSI_R: letter = "r"
        case kVK_ANSI_S: letter = "s"
        case kVK_ANSI_T: letter = "t"
        case kVK_ANSI_U: letter = "u"
        case kVK_ANSI_V: letter = "v"
        case kVK_ANSI_W: letter = "w"
        case kVK_ANSI_X: letter = "x"
        case kVK_ANSI_Y: letter = "y"
        case kVK_ANSI_Z: letter = "z"
        default: return nil
        }
        return mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 ? letter.uppercased() : letter
    }

    func requestBackgroundSurfaceStartIfNeeded() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.requestBackgroundSurfaceStartIfNeeded()
            }
            return
        }

        guard allowsRuntimeSurfaceCreation() else { return }
        guard surface == nil, attachedView != nil else { return }
        guard !backgroundSurfaceStartQueued else { return }
        backgroundSurfaceStartQueued = true

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.backgroundSurfaceStartQueued = false
            guard self.allowsRuntimeSurfaceCreation() else { return }
            guard self.surface == nil, let view = self.attachedView else { return }
            #if DEBUG
            let startedAt = ProcessInfo.processInfo.systemUptime
            #endif
            self.createSurface(for: view)
            #if DEBUG
            let elapsedMs = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0
            dlog(
                "surface.background_start surface=\(self.id.uuidString.prefix(8)) inWindow=\(view.window != nil ? 1 : 0) ready=\(self.surface != nil ? 1 : 0) ms=\(String(format: "%.2f", elapsedMs))"
            )
            #endif
        }
    }

    private func writeTextData(_ data: Data, to surface: ghostty_surface_t) {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            ghostty_surface_text(surface, baseAddress, UInt(rawBuffer.count))
        }
    }

    private func keycodeForLetter(_ letter: Character) -> UInt32? {
        switch String(letter).lowercased() {
        case "a": return UInt32(kVK_ANSI_A)
        case "b": return UInt32(kVK_ANSI_B)
        case "c": return UInt32(kVK_ANSI_C)
        case "d": return UInt32(kVK_ANSI_D)
        case "e": return UInt32(kVK_ANSI_E)
        case "f": return UInt32(kVK_ANSI_F)
        case "g": return UInt32(kVK_ANSI_G)
        case "h": return UInt32(kVK_ANSI_H)
        case "i": return UInt32(kVK_ANSI_I)
        case "j": return UInt32(kVK_ANSI_J)
        case "k": return UInt32(kVK_ANSI_K)
        case "l": return UInt32(kVK_ANSI_L)
        case "m": return UInt32(kVK_ANSI_M)
        case "n": return UInt32(kVK_ANSI_N)
        case "o": return UInt32(kVK_ANSI_O)
        case "p": return UInt32(kVK_ANSI_P)
        case "q": return UInt32(kVK_ANSI_Q)
        case "r": return UInt32(kVK_ANSI_R)
        case "s": return UInt32(kVK_ANSI_S)
        case "t": return UInt32(kVK_ANSI_T)
        case "u": return UInt32(kVK_ANSI_U)
        case "v": return UInt32(kVK_ANSI_V)
        case "w": return UInt32(kVK_ANSI_W)
        case "x": return UInt32(kVK_ANSI_X)
        case "y": return UInt32(kVK_ANSI_Y)
        case "z": return UInt32(kVK_ANSI_Z)
        default: return nil
        }
    }

    private func keycodeForNamedKey(_ name: String) -> UInt32? {
        switch name {
        case "enter", "return": return UInt32(kVK_Return)
        case "tab": return UInt32(kVK_Tab)
        case "escape", "esc": return UInt32(kVK_Escape)
        case "backspace": return UInt32(kVK_Delete)
        case "delete": return UInt32(kVK_ForwardDelete)
        case "space": return UInt32(kVK_Space)
        case "up": return UInt32(kVK_UpArrow)
        case "down": return UInt32(kVK_DownArrow)
        case "left": return UInt32(kVK_LeftArrow)
        case "right": return UInt32(kVK_RightArrow)
        case "\\": return UInt32(kVK_ANSI_Backslash)
        default: return nil
        }
    }

    private func pendingKeyEvent(for keyName: String) -> PendingKeyEvent? {
        let normalized = keyName.lowercased()
        switch normalized {
        case "ctrl-c", "ctrl+c", "sigint":
            return PendingKeyEvent(keycode: UInt32(kVK_ANSI_C), mods: GHOSTTY_MODS_CTRL, label: normalized)
        case "ctrl-d", "ctrl+d", "eof":
            return PendingKeyEvent(keycode: UInt32(kVK_ANSI_D), mods: GHOSTTY_MODS_CTRL, label: normalized)
        case "ctrl-z", "ctrl+z", "sigtstp":
            return PendingKeyEvent(keycode: UInt32(kVK_ANSI_Z), mods: GHOSTTY_MODS_CTRL, label: normalized)
        case "ctrl-\\", "ctrl+\\", "sigquit":
            return PendingKeyEvent(keycode: UInt32(kVK_ANSI_Backslash), mods: GHOSTTY_MODS_CTRL, label: normalized)
        case "enter", "return":
            return PendingKeyEvent(keycode: UInt32(kVK_Return), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "tab":
            return PendingKeyEvent(keycode: UInt32(kVK_Tab), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "escape", "esc":
            return PendingKeyEvent(keycode: UInt32(kVK_Escape), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "backspace":
            return PendingKeyEvent(keycode: UInt32(kVK_Delete), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "up", "arrow_up", "arrowup":
            return PendingKeyEvent(keycode: UInt32(kVK_UpArrow), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "down", "arrow_down", "arrowdown":
            return PendingKeyEvent(keycode: UInt32(kVK_DownArrow), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "left", "arrow_left", "arrowleft":
            return PendingKeyEvent(keycode: UInt32(kVK_LeftArrow), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "right", "arrow_right", "arrowright":
            return PendingKeyEvent(keycode: UInt32(kVK_RightArrow), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "shift+tab", "shift-tab", "backtab":
            return PendingKeyEvent(keycode: UInt32(kVK_Tab), mods: GHOSTTY_MODS_SHIFT, label: normalized)
        case "home":
            return PendingKeyEvent(keycode: UInt32(kVK_Home), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "end":
            return PendingKeyEvent(keycode: UInt32(kVK_End), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "delete", "del", "forward_delete":
            return PendingKeyEvent(keycode: UInt32(kVK_ForwardDelete), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "pageup", "page_up":
            return PendingKeyEvent(keycode: UInt32(kVK_PageUp), mods: GHOSTTY_MODS_NONE, label: normalized)
        case "pagedown", "page_down":
            return PendingKeyEvent(keycode: UInt32(kVK_PageDown), mods: GHOSTTY_MODS_NONE, label: normalized)
        default:
            let parts = normalized
                .split(separator: "+")
                .flatMap { $0.split(separator: "-") }
                .map(String.init)
                .filter { !$0.isEmpty }
            guard let baseKey = parts.last else { return nil }

            if parts.count == 1 {
                if let keycode = keycodeForNamedKey(baseKey) {
                    return PendingKeyEvent(keycode: keycode, mods: GHOSTTY_MODS_NONE, label: normalized)
                }
                if baseKey.count == 1,
                   let char = baseKey.first,
                   let keycode = keycodeForLetter(char) {
                    return PendingKeyEvent(keycode: keycode, mods: GHOSTTY_MODS_NONE, label: normalized)
                }
                return nil
            }

            var mods = GHOSTTY_MODS_NONE
            for mod in parts.dropLast() {
                switch mod {
                case "ctrl", "control":
                    mods = ghostty_input_mods_e(rawValue: mods.rawValue | GHOSTTY_MODS_CTRL.rawValue)
                case "shift":
                    mods = ghostty_input_mods_e(rawValue: mods.rawValue | GHOSTTY_MODS_SHIFT.rawValue)
                case "alt", "opt", "option":
                    mods = ghostty_input_mods_e(rawValue: mods.rawValue | GHOSTTY_MODS_ALT.rawValue)
                case "cmd", "command", "super":
                    mods = ghostty_input_mods_e(rawValue: mods.rawValue | GHOSTTY_MODS_SUPER.rawValue)
                default:
                    return nil
                }
            }

            if let keycode = keycodeForNamedKey(baseKey) {
                return PendingKeyEvent(keycode: keycode, mods: mods, label: normalized)
            }
            if baseKey.count == 1,
               let char = baseKey.first,
               let keycode = keycodeForLetter(char) {
                return PendingKeyEvent(keycode: keycode, mods: mods, label: normalized)
            }
            return nil
        }
    }

    /// Returns true when older pending input had to be evicted to make room.
    @discardableResult
    private func enqueuePendingSocketInput(_ input: PendingSocketInput) -> Bool {
        let incomingBytes = input.estimatedBytes
        var evictedItems = 0
        var evictedBytes = 0
        while !pendingSocketInputQueue.isEmpty,
              pendingSocketInputBytes + incomingBytes > maxPendingSocketInputBytes {
            let dropped = pendingSocketInputQueue.removeFirst()
            pendingSocketInputBytes -= dropped.estimatedBytes
            evictedItems += 1
            evictedBytes += dropped.estimatedBytes
        }
        if evictedItems > 0 {
            dilog(
                "surface.input",
                "pending_input_evicted surface=\(id.uuidString.prefix(8)) items=\(evictedItems) bytes=\(evictedBytes) cap=\(maxPendingSocketInputBytes)"
            )
        }

        pendingSocketInputQueue.append(input)
        pendingSocketInputBytes += incomingBytes
#if DEBUG
        let pendingKeys = pendingSocketInputQueue.reduce(into: 0) { count, item in
            if case .key = item {
                count += 1
            }
        }
        dlog(
            "surface.socket_input.queue surface=\(id.uuidString.prefix(8)) items=\(pendingSocketInputQueue.count) " +
            "keys=\(pendingKeys) bytes=\(pendingSocketInputBytes)"
        )
#endif
        return evictedItems > 0
    }

#if DEBUG
    /// What a terminal that has not started yet will receive, in order: text as is, keys as
    /// `<name>`.
    func debugPendingSocketInput() -> [String] {
        pendingSocketInputQueue.map { input in
            switch input {
            case .text(let data): return String(decoding: data, as: UTF8.self)
            case .keyText(let text), .paste(let text): return text
            case .key(let event): return "<\(event.label)>"
            }
        }
    }
#endif

    private func flushPendingSocketInputIfNeeded() {
        guard let surface = surface, !pendingSocketInputQueue.isEmpty else { return }
        let queued = pendingSocketInputQueue
        let queuedBytes = pendingSocketInputBytes
        pendingSocketInputQueue.removeAll(keepingCapacity: false)
        pendingSocketInputBytes = 0

        var queuedKeys = 0
        for item in queued {
            if case .key = item { queuedKeys += 1 }
            deliver(item, to: surface)
        }
#if DEBUG
        dlog(
            "surface.socket_input.flush surface=\(id.uuidString.prefix(8)) items=\(queued.count) " +
            "keys=\(queuedKeys) bytes=\(queuedBytes)"
        )
#endif
    }

    func performBindingAction(_ action: String) -> Bool {
        guard let surface = surface else { return false }
        return action.withCString { cString in
            ghostty_surface_binding_action(surface, cString, UInt(strlen(cString)))
        }
    }

    @discardableResult
    func toggleKeyboardCopyMode() -> Bool {
        let handled = surfaceView.toggleKeyboardCopyMode()
        if handled {
            setKeyboardCopyModeActive(surfaceView.isKeyboardCopyModeActive)
        }
        return handled
    }

    func setKeyboardCopyModeActive(_ active: Bool) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setKeyboardCopyModeActive(active)
            }
            return
        }

        if keyboardCopyModeActive != active {
            keyboardCopyModeActive = active
        }
        hostedView.syncKeyStateIndicator(text: surfaceView.currentKeyStateIndicatorText)
    }

    func hasSelection() -> Bool {
        guard let surface = surface else { return false }
        return ghostty_surface_has_selection(surface)
    }

#if DEBUG
    @MainActor
    func setNeedsConfirmCloseOverrideForTesting(_ value: Bool?) {
        needsConfirmCloseOverrideForTesting = value
    }

    /// Test-only seam exposing the raw `ghostty_surface_userdata` pointer this surface
    /// currently owns, so a test can capture it before teardown and then attempt to
    /// resolve it afterward (`GhosttyApp.debugCallbackContextResolves(from:)`) to prove a
    /// stale pointer is rejected instead of dereferencing freed memory.
    @MainActor
    func debugCallbackUserdataPointer() -> UnsafeMutableRawPointer? {
        surfaceCallbackContext?.toOpaque()
    }

    /// Test-only helper to deterministically simulate a released runtime surface.
    @MainActor
    func releaseSurfaceForTesting() {
        let callbackContext = surfaceCallbackContext
        surfaceCallbackContext = nil
        let tapContext = outputTapContext
        outputTapContext = nil

        guard let surfaceToFree = surface else {
            GhosttySurfaceUserdataRegistry.release(callbackContext)
            tapContext?.release()
            return
        }

        TerminalSurfaceRegistry.shared.unregisterRuntimeSurface(surfaceToFree, ownerId: id)
        surface = nil
        // Test-only teardown, not a real close: keep the WAL directory.
        SessionWALStore.shared.unregister(surface: surfaceToFree, surfaceId: id.uuidString)
        GhosttyApp.cancelConfirmationsBeforeFree(surfaceToFree)
        ghostty_surface_free(surfaceToFree)
        GhosttySurfaceUserdataRegistry.release(callbackContext)
        tapContext?.release()
    }

    /// Test-only helper to simulate a stale Swift wrapper whose native surface
    /// was already freed out-of-band.
    @MainActor
    func replaceSurfaceWithFreedPointerForTesting() {
        guard !runtimeSurfaceFreedOutOfBandForTesting else { return }

        let callbackContext = surfaceCallbackContext
        surfaceCallbackContext = nil
        let tapContext = outputTapContext
        outputTapContext = nil

        guard let surfaceToFree = surface else {
            GhosttySurfaceUserdataRegistry.release(callbackContext)
            tapContext?.release()
            return
        }

        TerminalSurfaceRegistry.shared.unregisterRuntimeSurface(surfaceToFree, ownerId: id)
        // Test-only teardown, not a real close: keep the WAL directory.
        SessionWALStore.shared.unregister(surface: surfaceToFree, surfaceId: id.uuidString)
        GhosttyApp.cancelConfirmationsBeforeFree(surfaceToFree)
        ghostty_surface_free(surfaceToFree)
        runtimeSurfaceFreedOutOfBandForTesting = true
        GhosttySurfaceUserdataRegistry.release(callbackContext)
        tapContext?.release()
    }
#endif

    deinit {
        // Keep teardown asynchronous to avoid re-entrant close/deinit loops, but retain
        // callback userdata until surface free completes so callbacks never dereference
        // a deallocated view pointer. performSurfaceTeardown's revive-descriptor
        // leak-guard covers issue #182 slice 2 (fd leak if `createSurface` never
        // consumed `reviveDescriptor`) and is a no-op whenever `createSurface` did run.
        performSurfaceTeardown(reason: "deinit")
    }
}

extension TerminalSurface {
    @MainActor
    func owningWorkspace() -> Workspace? {
        AppDelegate.shared?.workspaceFor(tabId: tabId)
    }
}
