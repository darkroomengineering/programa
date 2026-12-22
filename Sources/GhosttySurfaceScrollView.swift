import Foundation
import SwiftUI
import AppKit
import QuartzCore
import Darwin
import Bonsplit
import IOSurface

// MARK: - Scroll View Wrapper
// Layering contract: SurfaceSearchOverlay stays mounted from this file — see
// CLAUDE.md "Terminal find layering contract".

private final class GhosttyScrollView: NSScrollView {
    weak var surfaceView: GhosttyNSView?

    // Keep keyboard routing on the terminal surface; this wrapper is viewport plumbing.
    override var acceptsFirstResponder: Bool { false }

    override func scrollWheel(with event: NSEvent) {
        guard let surfaceView else {
            super.scrollWheel(with: event)
            return
        }

        // Route wheel gestures to the terminal surface so Ghostty handles scrollback.
        // Letting NSScrollView consume these events moves the wrapper viewport itself,
        // which causes pane-content drift instead of terminal scrollback movement.
        GhosttyNSView.focusLog("GhosttyScrollView.scrollWheel: surface scroll")
        if window?.firstResponder !== surfaceView {
            window?.makeFirstResponder(surfaceView)
        }
        surfaceView.scrollWheel(with: event)
    }
}

private final class GhosttyFlashOverlayView: NSView {
    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private final class GhosttyPassthroughVisualEffectView: NSVisualEffectView {
    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

func shouldAllowEnsureFocusWindowActivation(
    activeTabManager: TabManager?,
    targetTabManager: TabManager,
    keyWindow: NSWindow?,
    mainWindow: NSWindow?,
    targetWindow: NSWindow
) -> Bool {
    guard activeTabManager === targetTabManager || (keyWindow == nil && mainWindow == nil) else {
        return false
    }

    if let keyWindow {
        return keyWindow === targetWindow
    }

    if let mainWindow {
        return mainWindow === targetWindow
    }

    return true
}

struct SuppressedFirstResponderFocusReapplyGate {
    private(set) var isPending = false

    mutating func schedule() {
        isPending = true
    }

    mutating func cancel() {
        isPending = false
    }

    mutating func allowsFocusReassertion(
        force: Bool,
        isHiddenForFocus: Bool,
        portalSize: CGSize,
        surfaceSize: CGSize
    ) -> Bool {
        guard isPending || force else { return true }

        guard !isHiddenForFocus,
              portalSize.width > 1,
              portalSize.height > 1,
              surfaceSize.width > 1,
              surfaceSize.height > 1 else {
            isPending = true
            return false
        }

        return true
    }

    mutating func complete() {
        isPending = false
    }
}

final class GhosttySurfaceScrollView: NSView {
    enum FlashStyle {
        case navigation
        case notification
    }

    static func flashStyle(for reason: WorkspaceAttentionFlashReason) -> FlashStyle {
        switch reason {
        case .navigation:
            return .navigation
        case .notificationArrival, .notificationDismiss, .manualUnreadDismiss, .debug:
            return .notification
        }
    }

    private static func flashPresentation(for style: FlashStyle) -> WorkspaceAttentionFlashPresentation {
        switch style {
        case .navigation:
            return WorkspaceAttentionCoordinator.flashStyle(for: .navigation)
        case .notification:
            return WorkspaceAttentionCoordinator.flashStyle(for: .notificationArrival)
        }
    }

    private enum NotificationRingMetrics {
        static let inset = PanelOverlayRingMetrics.inset
        static let cornerRadius = PanelOverlayRingMetrics.cornerRadius
        static let lineWidth = PanelOverlayRingMetrics.lineWidth
    }

    private let backgroundView: NSView
    private let scrollView: GhosttyScrollView
    private let documentView: NSView
    let surfaceView: GhosttyNSView
    private let inactiveOverlayView: GhosttyFlashOverlayView
    private let dropZoneOverlayView: GhosttyFlashOverlayView
    private let notificationRingOverlayView: GhosttyFlashOverlayView
    private let notificationRingLayer: CAShapeLayer
    private let flashOverlayView: GhosttyFlashOverlayView
    private let flashLayer: CAShapeLayer
    private var lastFlashStyle: FlashStyle = .navigation
    private let keyboardCopyModeBadgeContainerView: GhosttyFlashOverlayView
    private let keyboardCopyModeBadgeView: GhosttyPassthroughVisualEffectView
    private let keyboardCopyModeBadgeIconView: NSImageView
    private let keyboardCopyModeBadgeLabel: NSTextField
    private var searchOverlayHostingView: NSHostingView<SurfaceSearchOverlay>?
    private var deferredSearchOverlayMutationWorkItem: DispatchWorkItem?
    private var lastSearchOverlayStateID: ObjectIdentifier?
    private var searchOverlayMutationGeneration: UInt64 = 0
    private var agentInterruptedBannerHostingView: NSHostingView<AgentInterruptedBanner>?
    private var agentInterruptedBannerAction: ((AgentInterruptedBannerAction) -> Void)?
    private let landmarkRailView = ScrollbackLandmarkRailView(frame: .zero)
    private let newSinceOverlayView = ScrollbackNewSinceOverlayView(frame: .zero)
    private weak var landmarkStore: ScrollbackLandmarkStore?
    private var lastJumpedLandmark: (row: UInt64, targetTopRow: UInt64)?
#if DEBUG
    // Test-only override for the mounted-search-field-focus path's window.isKeyWindow
    // guard. Headless XCTest hosts frequently cannot make a plain NSWindow genuinely
    // key at the WindowServer level (even after NSApp.activate), so tests that need to
    // exercise the real focus-push behavior have no way to satisfy that guard otherwise.
    // Does not affect production: nil (the default) always falls through to the real
    // window.isKeyWindow value.
    private var isKeyWindowOverrideForTesting: Bool?
#endif
#if DEBUG
    func setIsKeyWindowOverrideForTesting(_ value: Bool?) {
        isKeyWindowOverrideForTesting = value
        updateLandmarkViewingState()
    }
#endif
    var isHostWindowKey: Bool {
#if DEBUG
        if let isKeyWindowOverrideForTesting { return isKeyWindowOverrideForTesting }
#endif
        return window?.isKeyWindow ?? false
    }
    private var observers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    // Teardown-race guard (forensic evidence: 6/7 CI minidumps traced to a
    // NotificationCenter.addObserver(queue: .main) block reached via
    // _dispatch_call_block_and_release touching reused memory). NotificationCenter's
    // removeObserver does NOT cancel a block already handed off to the main
    // OperationQueue — during rapid window create/close, a block enqueued against
    // the *previous* window/registration batch can still run after
    // viewDidMoveToWindow has already torn down and re-registered observers for a
    // new window. Every block captures the generation live at its own registration
    // and no-ops if the instance has since moved on to a newer generation. Live
    // (current) blocks always match, so #241 occlusion-heal semantics on
    // didBecomeKey/didChangeOcclusionState are unaffected.
    private var windowObserverGeneration: UInt64 = 0
    private enum ScrollPosition {
        case following
        case reviewing
    }
    private enum ScrollOwnership {
        case stationary(ScrollPosition)
        case dragging(ScrollPosition)
        case awaitingWheel(ScrollPosition, dragging: Bool)

        var position: ScrollPosition {
            switch self {
            case .stationary(let position), .dragging(let position), .awaitingWheel(let position, _):
                return position
            }
        }

        var isDragging: Bool {
            switch self {
            case .stationary: return false
            case .dragging: return true
            case .awaitingWheel(_, let dragging): return dragging
            }
        }
    }
    private var scrollOwnership: ScrollOwnership = .stationary(.following)
    private var isLiveScrolling: Bool {
        get { scrollOwnership.isDragging }
        set {
            if case .awaitingWheel(let position, _) = scrollOwnership {
                scrollOwnership = .awaitingWheel(position, dragging: newValue)
            } else {
                scrollOwnership = newValue ? .dragging(scrollOwnership.position) : .stationary(scrollOwnership.position)
            }
        }
    }
    private var lastSentRow: Int?
    /// Tracks whether the user has scrolled away from the bottom to review scrollback.
    /// When true, auto-scroll should be suspended to prevent the "doomscroll" bug
    /// where the terminal fights the user's scroll position.
    private var userScrolledAwayFromBottom: Bool {
        get {
            if case .reviewing = scrollOwnership.position { return true }
            return false
        }
        set {
            let position: ScrollPosition = newValue ? .reviewing : .following
            switch scrollOwnership {
            case .stationary: scrollOwnership = .stationary(position)
            case .dragging: scrollOwnership = .dragging(position)
            case .awaitingWheel(_, let dragging):
                scrollOwnership = .awaitingWheel(position, dragging: dragging)
            }
        }
    }
    /// Threshold in points from bottom to consider "at bottom" (allows for minor float drift)
    private static let scrollToBottomThreshold: CGFloat = 5.0
    // private(set): read from the debug-only RenderStats extension
    // (GhosttyTerminalView+RenderStats.swift), written only here.
    private enum FocusRepair {
        case idle
        case awaitingGeometry
        case scheduled(UUID)
        case scheduledAwaitingGeometry(UUID)

        var requiresGeometry: Bool {
            switch self {
            case .awaitingGeometry, .scheduledAwaitingGeometry: return true
            case .idle, .scheduled: return false
            }
        }

        var token: UUID? {
            switch self {
            case .scheduled(let token), .scheduledAwaitingGeometry(let token): return token
            case .idle, .awaitingGeometry: return nil
            }
        }
    }
    private enum FocusState {
        case inactive(SearchFocusTarget)
        case active(SearchFocusTarget, FocusRepair)

        var target: SearchFocusTarget {
            switch self {
            case .inactive(let target), .active(let target, _): return target
            }
        }
    }
    private var focusState: FocusState = .active(.searchField, .idle)
    private var focusIntentGeneration: UInt64 = 0
    private(set) var isActive: Bool {
        get {
            if case .active = focusState { return true }
            return false
        }
        set {
            guard newValue != isActive else { return }
            focusIntentGeneration &+= 1
            focusState = newValue ? .active(focusState.target, .idle) : .inactive(focusState.target)
        }
    }
    private var focusRepair: FocusRepair {
        get {
            if case .active(_, let repair) = focusState { return repair }
            return .idle
        }
        set {
            guard isActive else { return }
            focusState = .active(focusState.target, newValue)
        }
    }
    private var lastFocusRefreshAt: CFTimeInterval = 0
    // Hidden/tiny focus retry is bounded by layout/visibility signals, not a timer loop.
    private var lastRequestedPortalOcclusionVisible: Bool?
    /// Whether this surface's NSWindow is currently visible (not miniaturized,
    /// not fully occluded, not on an inactive Space). Combined with the
    /// intra-app pane visibility tracked on `surfaceView.isVisibleInUI` via
    /// AND to decide the effective occlusion value pushed to ghostty.
    private var isWindowVisible = true
    private var activeDropZone: DropZone?
    private var pendingDropZone: DropZone?
    private var dropZoneOverlayAnimationGeneration: UInt64 = 0
    /// Tracks whether keyboard focus should go to the search field or the terminal
    /// when the window becomes key while the find bar is open.
    enum SearchFocusTarget {
        case searchField
        case terminal
    }
    private(set) var searchFocusTarget: SearchFocusTarget {
        get { focusState.target }
        set {
            guard newValue != focusState.target else { return }
            focusIntentGeneration &+= 1
            focusState = isActive ? .active(newValue, .idle) : .inactive(newValue)
        }
    }

#if DEBUG
    private var lastDropZoneOverlayLogSignature: String?
    private var lastDragGeometryLogSignature: String?
    private var dragLayoutLogSequence: UInt64 = 0
    private static let tabTransferPasteboardType = NSPasteboard.PasteboardType("com.splittabbar.tabtransfer")
    private static let sidebarTabReorderPasteboardType = NSPasteboard.PasteboardType("com.darkroom.programa.sidebar-tab-reorder")
    private static var flashCounts: [UUID: Int] = [:]
    private static var presentCounts: [UUID: Int] = [:]
    private static var lastPresentTimes: [UUID: CFTimeInterval] = [:]
    private static var lastContentsKeys: [UUID: String] = [:]

    static func flashCount(for surfaceId: UUID) -> Int {
        flashCounts[surfaceId, default: 0]
    }

    static func resetFlashCounts() {
        flashCounts.removeAll()
    }

    private static func recordFlash(for surfaceId: UUID) {
        flashCounts[surfaceId, default: 0] += 1
    }

    static func contentsKey(for layer: CALayer?) -> String {
        guard let modelLayer = layer else { return "nil" }
        // Prefer the presentation layer to better reflect what the user sees on screen.
        let layer = modelLayer.presentation() ?? modelLayer
        guard let contents = layer.contents else { return "nil" }
        // Prefer pointer identity for object/CFType contents.
        if let obj = contents as AnyObject? {
            let ptr = Unmanaged.passUnretained(obj).toOpaque()
            var key = "0x" + String(UInt(bitPattern: ptr), radix: 16)

            // For IOSurface-backed terminal layers, the IOSurface object can remain stable while
            // its contents change. Include the IOSurface seed so "new frame rendered" is visible
            // to debug/test tooling even when the pointer identity doesn't change.
            let cf = contents as CFTypeRef
            if CFGetTypeID(cf) == IOSurfaceGetTypeID() {
                let surfaceRef = (contents as! IOSurfaceRef)
                let seed = IOSurfaceGetSeed(surfaceRef)
                key += ":seed=\(seed)"
            }

            return key
        }
        return String(describing: contents)
    }

    static func updatePresentStats(surfaceId: UUID, layer: CALayer?) -> (count: Int, last: CFTimeInterval, key: String) {
        let key = contentsKey(for: layer)
        if lastContentsKeys[surfaceId] != key {
            presentCounts[surfaceId, default: 0] += 1
            lastPresentTimes[surfaceId] = CACurrentMediaTime()
            lastContentsKeys[surfaceId] = key
        }
        return (presentCounts[surfaceId, default: 0], lastPresentTimes[surfaceId, default: 0], key)
    }

    var debugSurfaceId: UUID? {
        surfaceView.terminalSurface?.id
    }

    var debugCellSize: CGSize {
        surfaceView.cellSize
    }

    private func debugPointInSurface(_ point: NSPoint) -> NSPoint {
        surfaceView.convert(point, from: self)
    }

    func debugSimulateSelection(from startPoint: NSPoint, to endPoint: NSPoint) -> Bool {
        surfaceView.debugSimulateSelection(
            from: debugPointInSurface(startPoint),
            to: debugPointInSurface(endPoint)
        )
    }

    func debugSimulateCommandHover(at point: NSPoint) -> Bool {
        surfaceView.debugSimulateCommandHover(at: debugPointInSurface(point))
    }

    func debugSimulateCommandHoverDetails(at point: NSPoint) -> [String: Any] {
        surfaceView.debugSimulateCommandHoverDetails(at: debugPointInSurface(point))
    }

    func debugSimulateCommandClick(at point: NSPoint) -> [String: Any] {
        surfaceView.debugSimulateCommandClick(at: debugPointInSurface(point))
    }
#endif

    func portalBindingGuardState() -> (surfaceId: UUID?, generation: UInt64?, state: String) {
        guard let terminalSurface = surfaceView.terminalSurface else {
            return (surfaceId: nil, generation: nil, state: "missingSurface")
        }
        return (
            surfaceId: terminalSurface.id,
            generation: terminalSurface.portalBindingGeneration(),
            state: terminalSurface.portalBindingStateLabel()
        )
    }

    func canAcceptPortalBinding(expectedSurfaceId: UUID?, expectedGeneration: UInt64?) -> Bool {
        guard let terminalSurface = surfaceView.terminalSurface else { return false }
        return terminalSurface.canAcceptPortalBinding(
            expectedSurfaceId: expectedSurfaceId,
            expectedGeneration: expectedGeneration
        )
    }

    func prepareOwnedPortalHostForTransientReattach(hostId: ObjectIdentifier, reason: String) {
        surfaceView.terminalSurface?.preparePortalHostReplacementIfOwned(
            hostId: hostId,
            reason: reason
        )
    }

    init(surfaceView: GhosttyNSView) {
        self.surfaceView = surfaceView
        backgroundView = NSView(frame: .zero)
        scrollView = GhosttyScrollView()
        inactiveOverlayView = GhosttyFlashOverlayView(frame: .zero)
        dropZoneOverlayView = GhosttyFlashOverlayView(frame: .zero)
        notificationRingOverlayView = GhosttyFlashOverlayView(frame: .zero)
        notificationRingLayer = CAShapeLayer()
        flashOverlayView = GhosttyFlashOverlayView(frame: .zero)
        flashLayer = CAShapeLayer()
        keyboardCopyModeBadgeContainerView = GhosttyFlashOverlayView(frame: .zero)
        keyboardCopyModeBadgeView = GhosttyPassthroughVisualEffectView(frame: .zero)
        keyboardCopyModeBadgeIconView = NSImageView(frame: .zero)
        keyboardCopyModeBadgeLabel = NSTextField(labelWithString: terminalKeyboardCopyModeIndicatorText)
        // No AppKit scrollers: Ghostty owns scrollback and all wheel gestures
        // are forwarded to the surface (see GhosttyScrollView.scrollWheel), so
        // the NSScrollView scroller is vestigial. Leaving the vertical scroller
        // on reserved a legacy gutter with no working thumb when macOS "Show
        // scroll bars" is set to Always, stealing width from terminal content.
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.usesPredominantAxisScrolling = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.clipsToBounds = true
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.backgroundColor = .clear
        scrollView.surfaceView = surfaceView

        documentView = NSView(frame: .zero)
        documentView.clipsToBounds = true
        scrollView.clipsToBounds = true
        surfaceView.clipsToBounds = true
        scrollView.documentView = documentView
        documentView.addSubview(surfaceView)

        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true

        backgroundView.wantsLayer = true
        let initialTerminalBackground = GhosttyApp.shared.defaultBackgroundColor
            .withAlphaComponent(GhosttyApp.shared.effectiveTerminalBackgroundOpacity)
        backgroundView.layer?.backgroundColor = initialTerminalBackground.cgColor
        backgroundView.layer?.isOpaque = initialTerminalBackground.alphaComponent >= 1.0
        addSubview(backgroundView)
        addSubview(scrollView)
        inactiveOverlayView.wantsLayer = true
        inactiveOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        inactiveOverlayView.isHidden = true
        addSubview(inactiveOverlayView)
        dropZoneOverlayView.wantsLayer = true
        dropZoneOverlayView.layer?.backgroundColor = programaAccentNSColor().withAlphaComponent(0.25).cgColor
        dropZoneOverlayView.layer?.borderColor = programaAccentNSColor().cgColor
        dropZoneOverlayView.layer?.borderWidth = 2
        dropZoneOverlayView.layer?.cornerRadius = ChromeScale.rowCornerRadius
        dropZoneOverlayView.isHidden = true
        notificationRingOverlayView.wantsLayer = true
        notificationRingOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        notificationRingOverlayView.layer?.masksToBounds = false
        notificationRingOverlayView.autoresizingMask = [.width, .height]
        notificationRingLayer.fillColor = NSColor.clear.cgColor
        notificationRingLayer.strokeColor = NSColor.systemBlue.cgColor
        notificationRingLayer.lineWidth = NotificationRingMetrics.lineWidth
        notificationRingLayer.lineJoin = .round
        notificationRingLayer.lineCap = .round
        notificationRingLayer.shadowColor = NSColor.systemBlue.cgColor
        notificationRingLayer.shadowOpacity = 0.35
        notificationRingLayer.shadowRadius = 3
        notificationRingLayer.shadowOffset = .zero
        notificationRingLayer.opacity = 0
        notificationRingOverlayView.layer?.addSublayer(notificationRingLayer)
        notificationRingOverlayView.isHidden = true
        addSubview(notificationRingOverlayView)
        flashOverlayView.wantsLayer = true
        flashOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        flashOverlayView.layer?.masksToBounds = false
        flashOverlayView.autoresizingMask = [.width, .height]
        flashLayer.fillColor = NSColor.clear.cgColor
        flashLayer.strokeColor = WorkspaceAttentionCoordinator.flashStyle(for: .navigation).accent.strokeColor.cgColor
        flashLayer.lineWidth = NotificationRingMetrics.lineWidth
        flashLayer.lineJoin = .round
        flashLayer.lineCap = .round
        flashLayer.shadowColor = WorkspaceAttentionCoordinator.flashStyle(for: .navigation).accent.strokeColor.cgColor
        flashLayer.shadowOpacity = Float(WorkspaceAttentionCoordinator.flashStyle(for: .navigation).glowOpacity)
        flashLayer.shadowRadius = WorkspaceAttentionCoordinator.flashStyle(for: .navigation).glowRadius
        flashLayer.shadowOffset = .zero
        flashLayer.opacity = 0
        flashOverlayView.layer?.addSublayer(flashLayer)
        // Hidden while idle so the shadowed layer is not composited at opacity 0.
        flashOverlayView.isHidden = true
        addSubview(flashOverlayView)
        // Scrollback landmarks & "New since" overlays live in the AppKit portal layer,
        // below keyboardCopyModeBadgeContainerView, searchOverlayHostingView, and
        // agentInterruptedBannerHostingView.
        addSubview(newSinceOverlayView)
        addSubview(landmarkRailView)
        landmarkRailView.attachPreviewLens(to: self)
        landmarkRailView.onJumpToLandmark = { [weak self] landmark in
            self?.jumpToLandmark(landmark)
        }
        newSinceOverlayView.onJumpToNewSince = { [weak self] row in
            self?.jumpToRow(row, pulseLandmarkID: ScrollbackLandmarkStore.newSinceLandmarkID)
        }
        newSinceOverlayView.onDismiss = { [weak self] in
            self?.landmarkStore?.dismissCatchUpMarker()
        }
        keyboardCopyModeBadgeContainerView.translatesAutoresizingMaskIntoConstraints = false
        keyboardCopyModeBadgeContainerView.wantsLayer = true
        keyboardCopyModeBadgeContainerView.layer?.masksToBounds = false
        keyboardCopyModeBadgeContainerView.layer?.shadowColor = NSColor.black.cgColor
        keyboardCopyModeBadgeContainerView.layer?.shadowOpacity = 0.22
        keyboardCopyModeBadgeContainerView.layer?.shadowRadius = 10
        keyboardCopyModeBadgeContainerView.layer?.shadowOffset = CGSize(width: 0, height: 2)
        keyboardCopyModeBadgeView.translatesAutoresizingMaskIntoConstraints = false
        keyboardCopyModeBadgeView.wantsLayer = true
        keyboardCopyModeBadgeView.material = .hudWindow
        keyboardCopyModeBadgeView.blendingMode = .withinWindow
        keyboardCopyModeBadgeView.state = .active
        keyboardCopyModeBadgeView.layer?.cornerRadius = 18
        keyboardCopyModeBadgeView.layer?.masksToBounds = true
        keyboardCopyModeBadgeView.layer?.borderWidth = 1
        keyboardCopyModeBadgeView.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        keyboardCopyModeBadgeView.alphaValue = 0.97
        keyboardCopyModeBadgeIconView.translatesAutoresizingMaskIntoConstraints = false
        keyboardCopyModeBadgeIconView.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: 13,
            weight: .regular,
            scale: .medium
        )
        keyboardCopyModeBadgeIconView.image = NSImage(
            systemSymbolName: "keyboard.badge.ellipsis",
            accessibilityDescription: terminalKeyTableIndicatorAccessibilityLabel
        )
        keyboardCopyModeBadgeIconView.contentTintColor = NSColor.secondaryLabelColor
        keyboardCopyModeBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        keyboardCopyModeBadgeLabel.textColor = NSColor.labelColor
        keyboardCopyModeBadgeLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        keyboardCopyModeBadgeLabel.lineBreakMode = .byTruncatingTail
        keyboardCopyModeBadgeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        keyboardCopyModeBadgeLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        keyboardCopyModeBadgeContainerView.addSubview(keyboardCopyModeBadgeView)
        keyboardCopyModeBadgeView.addSubview(keyboardCopyModeBadgeIconView)
        keyboardCopyModeBadgeView.addSubview(keyboardCopyModeBadgeLabel)
        NSLayoutConstraint.activate([
            keyboardCopyModeBadgeView.topAnchor.constraint(equalTo: keyboardCopyModeBadgeContainerView.topAnchor),
            keyboardCopyModeBadgeView.bottomAnchor.constraint(equalTo: keyboardCopyModeBadgeContainerView.bottomAnchor),
            keyboardCopyModeBadgeView.leadingAnchor.constraint(equalTo: keyboardCopyModeBadgeContainerView.leadingAnchor),
            keyboardCopyModeBadgeView.trailingAnchor.constraint(equalTo: keyboardCopyModeBadgeContainerView.trailingAnchor),
            keyboardCopyModeBadgeView.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            keyboardCopyModeBadgeIconView.leadingAnchor.constraint(equalTo: keyboardCopyModeBadgeView.leadingAnchor, constant: 12),
            keyboardCopyModeBadgeIconView.centerYAnchor.constraint(equalTo: keyboardCopyModeBadgeView.centerYAnchor),
            keyboardCopyModeBadgeIconView.widthAnchor.constraint(equalToConstant: 18),
            keyboardCopyModeBadgeIconView.heightAnchor.constraint(equalToConstant: 18),
            keyboardCopyModeBadgeLabel.leadingAnchor.constraint(equalTo: keyboardCopyModeBadgeIconView.trailingAnchor, constant: 7),
            keyboardCopyModeBadgeLabel.trailingAnchor.constraint(equalTo: keyboardCopyModeBadgeView.trailingAnchor, constant: -14),
            keyboardCopyModeBadgeLabel.topAnchor.constraint(equalTo: keyboardCopyModeBadgeView.topAnchor, constant: 8),
            keyboardCopyModeBadgeLabel.bottomAnchor.constraint(equalTo: keyboardCopyModeBadgeView.bottomAnchor, constant: -8),
        ])
        keyboardCopyModeBadgeContainerView.isHidden = true
        addSubview(keyboardCopyModeBadgeContainerView)
        NSLayoutConstraint.activate([
            keyboardCopyModeBadgeContainerView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            keyboardCopyModeBadgeContainerView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])

        scrollView.contentView.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            self?.handleScrollChange()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.isLiveScrolling = true
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.isLiveScrolling = false
            // Final scroll position check to update userScrolledAwayFromBottom state
            self?.handleLiveScroll()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.handleLiveScroll()
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidUpdateScrollbar,
            object: surfaceView,
            queue: .main
        ) { [weak self] notification in
            self?.handleScrollbarUpdate(notification)
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let readySurfaceId = notification.userInfo?["surfaceId"] as? UUID,
                  readySurfaceId == self.surfaceView.terminalSurface?.id else {
                return
            }
            // Session restore can request focus before the runtime surface exists.
            // Re-run the normal first-responder/focus path once the surface is live.
            guard self.isActive || self.surfaceView.desiredFocus || self.isSurfaceViewFirstResponder() else {
                return
            }
            self.scheduleAutomaticFirstResponderApply(reason: "surfaceDidBecomeReady")
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidReceiveWheelScroll,
            object: surfaceView,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.lastJumpedLandmark = nil
            self.scrollOwnership = .awaitingWheel(
                self.scrollOwnership.position,
                dragging: self.scrollOwnership.isDragging
            )
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttySearchFocus,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let surface = notification.object as? TerminalSurface,
                  surface === self.surfaceView.terminalSurface else { return }
            self.searchFocusTarget = .searchField
            self.cancelSuppressedFirstResponderFocusReapply()
            // Explicitly unfocus the terminal so the cursor stops blinking
            // when the search field takes over.
            surface.setFocus(false)
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidUpdateCellSize,
            object: surfaceView,
            queue: .main
        ) { [weak self] _ in
            self?.synchronizeScrollView()
            self?.refreshLandmarkOverlays(pulse: false)
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil,
            // Match AppKit's geometry change immediately so the terminal width
            // does not stay stuck behind a legacy scrollbar gutter.
            queue: nil
        ) { [weak self] _ in
            self?.handlePreferredScrollerStyleChange()
        })

    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    deinit {
#if DEBUG
        dlog(
            "surface.hosted.deinit surface=\(debugSurfaceId?.uuidString.prefix(5) ?? "nil") " +
            "inWindow=\(window != nil ? 1 : 0) hasSuperview=\(superview != nil ? 1 : 0) " +
            "hidden=\(isHidden ? 1 : 0) frame=\(String(format: "%.1fx%.1f", frame.width, frame.height))"
        )
#endif
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObserverGeneration &+= 1
        deferredSearchOverlayMutationWorkItem?.cancel()
        dropZoneOverlayView.removeFromSuperview()
    }

    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsetsZero }

    // Avoid stealing focus on scroll; focus is managed explicitly by the surface view.
    override var acceptsFirstResponder: Bool { false }

    override func layout() {
        super.layout()
        synchronizeGeometryAndContent()
        scheduleSuppressedFirstResponderFocusReapplyIfReady(
            reason: "becomeFirstResponder.hiddenOrTiny.layout"
        )
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard activeDropZone != nil || pendingDropZone != nil else { return }
        attachDropZoneOverlayIfNeeded()
        if let zone = activeDropZone ?? pendingDropZone {
            applyDropZoneOverlayFrame(dropZoneOverlayFrame(for: zone, in: bounds.size))
        }
    }

    /// Reconcile AppKit geometry with ghostty surface geometry synchronously.
    /// Used after split topology mutations (close/split) to prevent a stale one-frame
    /// IOSurface size from being presented after pane expansion.
    @discardableResult
    func reconcileGeometryNow() -> Bool {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.reconcileGeometryNow()
            }
            return false
        }

        return synchronizeGeometryAndContent()
    }

    /// Request an immediate terminal redraw after geometry updates so stale IOSurface
    /// contents do not remain stretched during live resize churn.
    func refreshSurfaceNow(reason: String = "portal.refreshSurfaceNow") {
        surfaceView.terminalSurface?.forceRefresh(reason: reason)
    }

    @discardableResult
    private func synchronizeGeometryAndContent() -> Bool {
        let preservedReviewOriginY = preservesViewportDuringLayout
            ? max(scrollView.contentView.bounds.origin.y, 0)
            : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let previousSurfaceSize = surfaceView.frame.size
        _ = setFrameIfNeeded(backgroundView, to: bounds)
        _ = setFrameIfNeeded(scrollView, to: bounds)
        let targetSize = scrollView.bounds.size
#if DEBUG
        logLayoutDuringActiveDrag(targetSize: targetSize)
#endif
        let targetSurfaceFrame = CGRect(origin: surfaceView.frame.origin, size: targetSize)
        _ = setFrameIfNeeded(surfaceView, to: targetSurfaceFrame)
        let targetDocumentFrame = CGRect(
            origin: documentView.frame.origin,
            size: CGSize(width: scrollView.bounds.width, height: documentView.frame.height)
        )
        _ = setFrameIfNeeded(documentView, to: targetDocumentFrame)
        _ = setFrameIfNeeded(inactiveOverlayView, to: bounds)
        if let zone = activeDropZone {
            attachDropZoneOverlayIfNeeded()
            _ = setFrameIfNeeded(
                dropZoneOverlayView,
                to: dropZoneOverlayFrame(for: zone, in: bounds.size)
            )
        }
        if let pending = pendingDropZone,
           bounds.width > 2,
           bounds.height > 2 {
            pendingDropZone = nil
#if DEBUG
            let frame = dropZoneOverlayFrame(for: pending, in: bounds.size)
            logDropZoneOverlay(event: "flushPending", zone: pending, frame: frame)
#endif
            // Reuse the normal show/update path so deferred overlays get the
            // same initial animation as direct drop-zone activation.
            setDropZoneOverlay(zone: pending)
        }
        _ = setFrameIfNeeded(notificationRingOverlayView, to: bounds)
        _ = setFrameIfNeeded(flashOverlayView, to: bounds)
        if let overlay = searchOverlayHostingView {
            _ = setFrameIfNeeded(overlay, to: bounds)
        }
        layoutAgentInterruptedBanner()
        layoutLandmarkOverlays()
        // NSScrollView can defer clip-view/content-size updates until its own layout pass,
        // which makes interactive width changes arrive a queue turn late on Sequoia.
        scrollView.layoutSubtreeIfNeeded()
        updateNotificationRingPath()
        updateFlashPath(style: lastFlashStyle)
        updateFlashAppearance(style: lastFlashStyle)
        synchronizeScrollView(preservedReviewOriginY: preservedReviewOriginY)
        synchronizeSurfaceView()
        let didCoreSurfaceChange = synchronizeCoreSurface()
        refreshLandmarkOverlays(pulse: false)
        return !sizeApproximatelyEqual(previousSurfaceSize, targetSize) || didCoreSurfaceChange
    }

    @discardableResult
    private func setFrameIfNeeded(_ view: NSView, to frame: CGRect) -> Bool {
        guard !HostedViewPortalRegistry.rectApproximatelyEqual(view.frame, frame, epsilon: 0.5) else { return false }
        view.frame = frame
        return true
    }

    private func sizeApproximatelyEqual(_ lhs: CGSize, _ rhs: CGSize, epsilon: CGFloat = 0.0001) -> Bool {
        abs(lhs.width - rhs.width) <= epsilon && abs(lhs.height - rhs.height) <= epsilon
    }

    private func pointApproximatelyEqual(_ lhs: CGPoint, _ rhs: CGPoint, epsilon: CGFloat = 0.5) -> Bool {
        abs(lhs.x - rhs.x) <= epsilon && abs(lhs.y - rhs.y) <= epsilon
    }

    private func dropZoneOverlayContainerView() -> NSView {
        superview ?? self
    }

    private func attachDropZoneOverlayIfNeeded() {
        // Keep the hover indicator outside the hosted terminal subtree so it stays purely additive
        // and cannot invalidate the scroll/surface layout that Ghostty renders into.
        let container = dropZoneOverlayContainerView()
        if dropZoneOverlayView.superview !== container {
            dropZoneOverlayView.removeFromSuperview()
            if container === self {
                addSubview(dropZoneOverlayView, positioned: .above, relativeTo: nil)
            } else {
                container.addSubview(dropZoneOverlayView, positioned: .above, relativeTo: self)
            }
#if DEBUG
            logDropZoneOverlay(event: "attach", zone: activeDropZone ?? pendingDropZone, frame: dropZoneOverlayView.frame)
#endif
            return
        }

        guard container !== self else { return }
        guard let hostedIndex = container.subviews.firstIndex(of: self),
              let overlayIndex = container.subviews.firstIndex(of: dropZoneOverlayView),
              overlayIndex <= hostedIndex else { return }
        container.addSubview(dropZoneOverlayView, positioned: .above, relativeTo: self)
    }

    /// Cancels in-flight overlay animations but first bakes the presentation layer's
    /// current frame/opacity into the model, so the next animation starts from where
    /// the overlay visibly is instead of snapping to the previous target.
    private func settleDropZoneOverlayAtPresentation() {
        guard let layer = dropZoneOverlayView.layer else { return }
        if let presentation = layer.presentation(), layer.animationKeys()?.isEmpty == false {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dropZoneOverlayView.frame = presentation.frame
            dropZoneOverlayView.alphaValue = CGFloat(presentation.opacity)
            CATransaction.commit()
        }
        layer.removeAllAnimations()
    }

    private func applyDropZoneOverlayFrame(_ frame: CGRect) {
        if HostedViewPortalRegistry.rectApproximatelyEqual(dropZoneOverlayView.frame, frame, epsilon: 0.5) { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropZoneOverlayView.frame = frame
        CATransaction.commit()
    }

#if DEBUG
    private static func isDragMouseEvent(_ eventType: NSEvent.EventType?) -> Bool {
        switch eventType {
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    private func hasActiveDragLoggingContext() -> Bool {
        let pasteboardTypes = NSPasteboard(name: .drag).types
        let hasTabDrag = pasteboardTypes?.contains(Self.tabTransferPasteboardType) == true
        let hasSidebarDrag = pasteboardTypes?.contains(Self.sidebarTabReorderPasteboardType) == true
        let eventType = NSApp.currentEvent?.type
        return activeDropZone != nil ||
            pendingDropZone != nil ||
            ((hasTabDrag || hasSidebarDrag) && Self.isDragMouseEvent(eventType))
    }

    private func logDragGeometryChange(event: String, old: CGPoint, new: CGPoint) {
        guard hasActiveDragLoggingContext() else { return }

        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let overlaySuperviewClass = dropZoneOverlayView.superview.map { String(describing: type(of: $0)) } ?? "nil"
        let signature =
            "\(event)|\(surface)|\(String(format: "%.1f,%.1f", old.x, old.y))|" +
            "\(String(format: "%.1f,%.1f", new.x, new.y))|\(overlaySuperviewClass)|\(dropZoneOverlayView.isHidden ? 1 : 0)"
        guard lastDragGeometryLogSignature != signature else { return }
        lastDragGeometryLogSignature = signature
        dlog(
            "terminal.dragGeometry event=\(event) surface=\(surface) " +
            "old=\(String(format: "%.1f,%.1f", old.x, old.y)) " +
            "new=\(String(format: "%.1f,%.1f", new.x, new.y)) " +
            "overlaySuper=\(overlaySuperviewClass) " +
            "overlayExternal=\(dropZoneOverlayView.superview === self ? 0 : 1) " +
            "overlayHidden=\(dropZoneOverlayView.isHidden ? 1 : 0)"
        )
    }

    private func logLayoutDuringActiveDrag(targetSize: CGSize) {
        let pasteboardTypes = NSPasteboard(name: .drag).types
        let hasTabDrag = pasteboardTypes?.contains(Self.tabTransferPasteboardType) == true
        let hasSidebarDrag = pasteboardTypes?.contains(Self.sidebarTabReorderPasteboardType) == true
        let eventType = NSApp.currentEvent?.type
        let hasActiveDrag =
            activeDropZone != nil ||
            pendingDropZone != nil ||
            ((hasTabDrag || hasSidebarDrag) && Self.isDragMouseEvent(eventType))
        guard hasActiveDrag else { return }

        dragLayoutLogSequence &+= 1
        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let activeZone = activeDropZone.map { String(describing: $0) } ?? "none"
        let pendingZone = pendingDropZone.map { String(describing: $0) } ?? "none"
        let event = eventType.map { String(describing: $0) } ?? "nil"
        let overlaySuperviewClass = dropZoneOverlayView.superview.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "terminal.layout.drag surface=\(surface) seq=\(dragLayoutLogSequence) " +
            "activeZone=\(activeZone) pendingZone=\(pendingZone) " +
            "hasTabDrag=\(hasTabDrag ? 1 : 0) hasSidebarDrag=\(hasSidebarDrag ? 1 : 0) " +
            "event=\(event) inWindow=\(window != nil ? 1 : 0) " +
            "overlaySuper=\(overlaySuperviewClass) overlayExternal=\(dropZoneOverlayView.superview === self ? 0 : 1) " +
            "scrollOrigin=\(String(format: "%.1f,%.1f", scrollView.contentView.bounds.origin.x, scrollView.contentView.bounds.origin.y)) " +
            "surfaceOrigin=\(String(format: "%.1f,%.1f", surfaceView.frame.origin.x, surfaceView.frame.origin.y)) " +
            "bounds=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
            "target=\(String(format: "%.1fx%.1f", targetSize.width, targetSize.height))"
        )
    }
#endif

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusIntentGeneration &+= 1
        focusRepair = focusRepair.requiresGeometry ? .awaitingGeometry : .idle
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.removeAll()
        windowObserverGeneration &+= 1
        let observerGeneration = windowObserverGeneration
        guard let window else {
            updateLandmarkViewingState()
            return
        }
        surfaceView.terminalSurface?.syncGhosttyFocus()
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.windowObserverGeneration == observerGeneration else { return }
            let searchActive = self.surfaceView.terminalSurface?.searchState != nil
#if DEBUG
            dlog("find.window.didBecomeKey surface=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") searchActive=\(searchActive) focusTarget=\(self.searchFocusTarget) firstResponder=\(String(describing: self.window?.firstResponder))")
#endif
            self.scheduleAutomaticFirstResponderApply(reason: "didBecomeKey")
            // Ghostty focus is withheld while the window is not key; a terminal that was
            // already first responder does not become it again here.
            self.surfaceView.terminalSurface?.syncGhosttyFocus()
            // A window cannot become key while miniaturized or fully occluded, so becoming
            // key implies visible. This corrects spurious occlusion=false notifications
            // that AppKit can deliver to other windows during a new-window creation burst.
#if DEBUG
            dlog("terminal.occlusion.recheck-on-key surface=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil")")
#endif
            self.updateWindowVisibility(true)
            self.updateLandmarkViewingState(isWindowKeyOverride: true)
        })
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.windowObserverGeneration == observerGeneration,
                  let window = self.window else { return }
            let searchActive = self.surfaceView.terminalSurface?.searchState != nil
            // Losing key window does not always trigger first-responder resignation, so force
            // the focused terminal view to yield responder to keep Ghostty cursor/focus state in sync.
            if let fr = window.firstResponder as? NSView,
               fr === self.surfaceView || fr.isDescendant(of: self.surfaceView) {
#if DEBUG
                dlog("find.window.didResignKey surface=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") searchActive=\(searchActive) resigningFirstResponder")
#endif
                window.makeFirstResponder(nil)
            } else {
#if DEBUG
                dlog("find.window.didResignKey surface=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") searchActive=\(searchActive) firstResponder=\(String(describing: window.firstResponder)) (not terminal, skipping)")
#endif
            }
            self.surfaceView.terminalSurface?.syncGhosttyFocus()
            self.updateLandmarkViewingState(isWindowKeyOverride: false)
        })
        if window.isKeyWindow {
            scheduleAutomaticFirstResponderApply(reason: "viewDidMoveToWindow")
        }
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.windowObserverGeneration == observerGeneration,
                  let window = self.window else { return }
            self.updateWindowVisibility(window.occlusionState.contains(.visible) || window.isKeyWindow)
        })
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.windowObserverGeneration == observerGeneration else { return }
            self.updateWindowVisibility(false)
        })
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.windowObserverGeneration == observerGeneration,
                  let window = self.window else { return }
            self.updateWindowVisibility(window.occlusionState.contains(.visible) || window.isKeyWindow)
        })
        updateWindowVisibility((window.occlusionState.contains(.visible) || window.isKeyWindow) && !window.isMiniaturized)
        updateLandmarkViewingState()
    }

    func attachSurface(_ terminalSurface: TerminalSurface) {
        surfaceView.attachSurface(terminalSurface)
        // A visibility update can arrive before the runtime surface is attached.
        // Re-apply the current effective state so the renderer mirror and Ghostty
        // occlusion state always start in sync with this host view.
        lastRequestedPortalOcclusionVisible = nil
        applyEffectiveOcclusion()
    }

    func setFocusHandler(_ handler: (() -> Void)?) {
        guard let handler else {
            surfaceView.onFocus = nil
            return
        }
        surfaceView.onFocus = { [weak self] in
            // When the terminal surface gains focus (click, tab, etc.), update the
            // search focus target so window reactivation restores terminal focus.
            if self?.surfaceView.terminalSurface?.searchState != nil {
                self?.searchFocusTarget = .terminal
            }
            handler()
        }
    }

    func beginFindEscapeSuppression() {
        surfaceView.beginFindEscapeSuppression()
    }

    func setTriggerFlashHandler(_ handler: (() -> Void)?) {
        surfaceView.onTriggerFlash = handler
    }

    func setBackgroundColor(_ color: NSColor) {
        guard let layer = backgroundView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = color.cgColor
        layer.isOpaque = color.alphaComponent >= 1.0
        CATransaction.commit()
    }

    func setInactiveOverlay(color: NSColor, opacity: CGFloat, visible: Bool) {
        let clampedOpacity = max(0, min(1, opacity))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inactiveOverlayView.layer?.backgroundColor = color.withAlphaComponent(clampedOpacity).cgColor
        inactiveOverlayView.isHidden = !(visible && clampedOpacity > 0.0001)
        CATransaction.commit()
    }

    func setNotificationRing(visible: Bool) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setNotificationRing(visible: visible)
            }
            return
        }

        let targetHidden = !visible
        let targetOpacity: Float = visible ? 1 : 0
        guard notificationRingOverlayView.isHidden != targetHidden ||
                notificationRingLayer.opacity != targetOpacity else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        notificationRingOverlayView.isHidden = targetHidden
        notificationRingLayer.opacity = targetOpacity
        CATransaction.commit()
    }

    private func cancelDeferredSearchOverlayMutation() {
        deferredSearchOverlayMutationWorkItem?.cancel()
        deferredSearchOverlayMutationWorkItem = nil
    }

    private func scheduleDeferredSearchOverlayMutation(
        generation: UInt64,
        _ mutation: @escaping () -> Void
    ) {
        cancelDeferredSearchOverlayMutation()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.searchOverlayMutationGeneration == generation else { return }
            self.deferredSearchOverlayMutationWorkItem = nil
            mutation()
        }
        deferredSearchOverlayMutationWorkItem = work
        DispatchQueue.main.async(execute: work)
    }

    private func updateKeyboardCopyModeBadgeZOrder(relativeTo overlay: NSView?) {
        guard !keyboardCopyModeBadgeContainerView.isHidden else { return }
        if let overlay, overlay.superview === self {
            addSubview(keyboardCopyModeBadgeContainerView, positioned: .above, relativeTo: overlay)
        } else {
            addSubview(keyboardCopyModeBadgeContainerView, positioned: .above, relativeTo: nil)
        }
    }

    private func makeSearchOverlayRootView(
        terminalSurface: TerminalSurface,
        searchState: TerminalSurface.SearchState
    ) -> SurfaceSearchOverlay {
        SurfaceSearchOverlay(
            tabId: terminalSurface.tabId,
            surfaceId: terminalSurface.id,
            searchState: searchState,
            canApplyFocusRequest: { [weak self] in
                self?.canApplyMountedSearchFieldFocusRequest() ?? false
            },
            onMoveFocusToTerminal: { [weak self] in
                self?.searchFocusTarget = .terminal
                self?.moveFocus()
            },
            onNavigateSearch: { [weak terminalSurface] action in
                _ = terminalSurface?.performBindingAction(action)
            },
            onFieldDidFocus: { [weak self, weak terminalSurface] in
                self?.searchFocusTarget = .searchField
                terminalSurface?.setFocus(false)
            },
            onClose: { [weak self, weak terminalSurface] in
                terminalSurface?.searchState = nil
                self?.moveFocus()
            }
        )
    }

    private func findEditableSearchField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable {
            return field
        }
        for subview in view.subviews {
            if let field = findEditableSearchField(in: subview) {
                return field
            }
        }
        return nil
    }

    private func mountedSearchFieldIfAvailable() -> NSTextField? {
        guard let overlay = searchOverlayHostingView,
              overlay.superview === self else {
            return nil
        }
        return findEditableSearchField(in: overlay)
    }

    private func mountedSearchFieldOwnsResponder(
        _ responder: NSResponder?,
        field: NSTextField? = nil
    ) -> Bool {
        guard let responder else { return false }
        guard let field = field ?? mountedSearchFieldIfAvailable() else { return false }
        return responder === field || field.currentEditor() === responder
    }

    private func resolvedKeyboardFocusOwnerView(for responder: NSResponder?) -> NSView? {
        guard let responder else { return nil }

        let mountedSearchField = mountedSearchFieldIfAvailable()
        if mountedSearchFieldOwnsResponder(responder, field: mountedSearchField) {
            return mountedSearchField
        }

        if let editor = responder as? NSTextView,
           editor.isFieldEditor {
            var current = editor.nextResponder
            while let next = current {
                if let view = next as? NSView {
                    return view
                }
                current = next.nextResponder
            }
            return editor.superview ?? editor
        }

        return responder as? NSView
    }

    private func canApplyMountedSearchFieldFocusRequest() -> Bool {
        guard let terminalSurface = surfaceView.terminalSurface else {
            // No terminal surface at all (e.g. a standalone/untracked hosted view
            // during creation/reparent races, or a test harness that never wires
            // one up) — there is no other pane whose focus could be stolen.
            return true
        }
        guard let app = AppDelegate.shared,
              let manager = app.tabManagerFor(tabId: terminalSurface.tabId) else {
            // No AppDelegate/TabManager registration exists for this tab at all,
            // so nothing else could be holding focus — allow it.
            return true
        }
        guard let workspace = manager.tabs.first(where: { $0.id == terminalSurface.tabId }) else {
            // TabManager exists but has no workspace entry for this tab — same
            // "nothing to protect against" case as above.
            return true
        }
        guard manager.selectedTabId == terminalSurface.tabId else {
            // A workspace entry exists but a different tab is selected — another
            // pane may currently own focus, so keep the existing protection.
            return false
        }
        return workspace.focusedPanelId == terminalSurface.id
    }

    private func requestMountedSearchFieldFocus(
        generation: UInt64,
        force: Bool,
        attemptsRemaining: Int = 4
    ) {
        guard searchOverlayMutationGeneration == generation else { return }
        guard force || searchFocusTarget == .searchField else { return }
        guard canApplyMountedSearchFieldFocusRequest() else { return }
        let windowIsKey = isHostWindowKey
        guard let overlay = searchOverlayHostingView,
              overlay.superview === self,
              let window,
              windowIsKey else {
            return
        }

        guard let field = findEditableSearchField(in: overlay) else {
            guard attemptsRemaining > 0 else { return }
            let focusGeneration = focusIntentGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                guard let self, self.focusIntentGeneration == focusGeneration else { return }
                self.requestMountedSearchFieldFocus(
                    generation: generation,
                    force: force,
                    attemptsRemaining: attemptsRemaining - 1
                )
            }
            return
        }

        let firstResponder = window.firstResponder
        let alreadyFocused = mountedSearchFieldOwnsResponder(firstResponder, field: field)
        guard !alreadyFocused else { return }

        surfaceView.terminalSurface?.setFocus(false)
        let result = window.makeFirstResponder(field)
#if DEBUG
        dlog(
            "find.mountedFieldFocus surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "result=\(result ? 1 : 0) attemptsRemaining=\(attemptsRemaining) " +
            "firstResponder=\(String(describing: window.firstResponder))"
        )
#endif
        guard !result, attemptsRemaining > 0 else { return }
        let focusGeneration = focusIntentGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, self.focusIntentGeneration == focusGeneration else { return }
            self.requestMountedSearchFieldFocus(
                generation: generation,
                force: force,
                attemptsRemaining: attemptsRemaining - 1
            )
        }
    }

    func setSearchOverlay(searchState: TerminalSurface.SearchState?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setSearchOverlay(searchState: searchState)
            }
            return
        }

        // Layering contract: keep terminal Cmd+F UI inside this portal-hosted AppKit view.
        // SwiftUI panel-level overlays can fall behind portal-hosted terminal surfaces.
        guard let terminalSurface = surfaceView.terminalSurface,
              let searchState else {
            searchOverlayMutationGeneration &+= 1
            let mutationGeneration = searchOverlayMutationGeneration
            let hadOverlay = searchOverlayHostingView != nil
            lastSearchOverlayStateID = nil
            searchFocusTarget = .searchField
            guard hadOverlay else {
                cancelDeferredSearchOverlayMutation()
                return
            }
#if DEBUG
            dlog("find.setSearchOverlay REMOVE surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") hadOverlay=\(hadOverlay)")
#endif
            scheduleDeferredSearchOverlayMutation(generation: mutationGeneration) { [weak self] in
                self?.searchOverlayHostingView?.removeFromSuperview()
                self?.searchOverlayHostingView = nil
                self?.layoutLandmarkOverlays()
                self?.refreshLandmarkOverlays(pulse: false)
            }
            return
        }

        let searchStateID = ObjectIdentifier(searchState)
        if let overlay = searchOverlayHostingView,
           lastSearchOverlayStateID == searchStateID,
           overlay.superview === self {
            // Redundant call for an overlay that's already mounted with this exact
            // search state (e.g. a caller assigning `terminalSurface.searchState` and
            // then also calling this directly, or a SwiftUI observer re-driving the
            // same state independently). Nothing about the overlay actually changes,
            // so deliberately do NOT bump `searchOverlayMutationGeneration` here: doing
            // so would silently invalidate an in-flight `requestMountedSearchFieldFocus`
            // retry chain scheduled by the call that originally mounted this overlay,
            // permanently stranding the search field unfocused.
            cancelDeferredSearchOverlayMutation()
            _ = setFrameIfNeeded(overlay, to: bounds)
            updateKeyboardCopyModeBadgeZOrder(relativeTo: overlay)
            return
        }

        searchOverlayMutationGeneration &+= 1
        let mutationGeneration = searchOverlayMutationGeneration
        let hadOverlay = searchOverlayHostingView != nil
#if DEBUG
        dlog("find.setSearchOverlay MOUNT surface=\(terminalSurface.id.uuidString.prefix(5)) existingOverlay=\(hadOverlay ? "yes(update)" : "no(create)")")
#endif

        let rootView = makeSearchOverlayRootView(
            terminalSurface: terminalSurface,
            searchState: searchState
        )

        if let overlay = searchOverlayHostingView {
            overlay.rootView = rootView
            lastSearchOverlayStateID = searchStateID
            if overlay.superview !== self {
                // Strongly capture `terminalSurface` for the duration of this one-shot
                // deferred mount only, so a surface that is released between scheduling
                // and this async callback running (e.g. a caller that doesn't retain it
                // past the synchronous setSearchOverlay call) doesn't leave the mount
                // silently incomplete. Intentionally not persisted beyond this closure.
                scheduleDeferredSearchOverlayMutation(generation: mutationGeneration) { [weak self, weak overlay, terminalSurface] in
                    guard let self, let overlay else { return }
                    _ = terminalSurface
                    overlay.removeFromSuperview()
                    overlay.frame = self.bounds
                    overlay.autoresizingMask = [.width, .height]
                    self.addSubview(overlay)
                    self.updateKeyboardCopyModeBadgeZOrder(relativeTo: overlay)
                    self.layoutLandmarkOverlays()
                    self.refreshLandmarkOverlays(pulse: false)
                    self.requestMountedSearchFieldFocus(
                        generation: mutationGeneration,
                        force: false
                    )
                }
                return
            }
            cancelDeferredSearchOverlayMutation()
            _ = setFrameIfNeeded(overlay, to: bounds)
            updateKeyboardCopyModeBadgeZOrder(relativeTo: overlay)
            return
        }

        searchFocusTarget = .searchField
        let overlay = NSHostingView(rootView: rootView)
        // No safe area inside a pane; observation left on feeds the layout-loop
        // guard on ambient display events (issue #307).
        overlay.safeAreaRegions = []
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        searchOverlayHostingView = overlay
        lastSearchOverlayStateID = searchStateID
        // Strongly capture `terminalSurface` for the duration of this one-shot
        // deferred mount only, so a surface that is released between scheduling
        // and this async callback running (e.g. a caller that doesn't retain it
        // past the synchronous setSearchOverlay call) doesn't leave the mount
        // silently incomplete. Intentionally not persisted beyond this closure.
        scheduleDeferredSearchOverlayMutation(generation: mutationGeneration) { [weak self, weak overlay, terminalSurface] in
            guard let self, let overlay else { return }
            _ = terminalSurface
            guard self.searchOverlayHostingView === overlay else { return }
            overlay.removeFromSuperview()
            overlay.frame = self.bounds
            overlay.autoresizingMask = [.width, .height]
            self.addSubview(overlay)
            self.updateKeyboardCopyModeBadgeZOrder(relativeTo: overlay)
            self.layoutLandmarkOverlays()
            self.refreshLandmarkOverlays(pulse: false)
            self.requestMountedSearchFieldFocus(
                generation: mutationGeneration,
                force: true
            )
        }
    }

    /// Shows or removes the interrupted-agent bar across the top of the pane. Mounted here, in
    /// the portal layer, for the same reason as the find overlay.
    func setAgentInterruptedBanner(
        state: InterruptedAgentState?,
        onAction: ((AgentInterruptedBannerAction) -> Void)?
    ) {
        agentInterruptedBannerAction = onAction
        guard let state else {
            agentInterruptedBannerHostingView?.removeFromSuperview()
            agentInterruptedBannerHostingView = nil
            layoutLandmarkOverlays()
            refreshLandmarkOverlays(pulse: false)
            return
        }
        if let banner = agentInterruptedBannerHostingView {
            if banner.rootView.state != state {
                banner.rootView = makeAgentInterruptedBanner(state: state)
            }
        } else {
            let banner = NSHostingView(rootView: makeAgentInterruptedBanner(state: state))
            // No safe area inside a pane (issue #307).
            banner.safeAreaRegions = []
            banner.autoresizingMask = [.width, .minYMargin]
            agentInterruptedBannerHostingView = banner
        }
        if let banner = agentInterruptedBannerHostingView, banner.superview !== self {
            addSubview(banner, positioned: .above, relativeTo: nil)
        }
        layoutAgentInterruptedBanner()
        layoutLandmarkOverlays()
        refreshLandmarkOverlays(pulse: false)
    }

    private func makeAgentInterruptedBanner(state: InterruptedAgentState) -> AgentInterruptedBanner {
        let provider = surfaceView.terminalSurface.flatMap { AgentResumeStore.shared.target(panelId: $0.id)?.provider }
        return AgentInterruptedBanner(
            state: state,
            agentName: provider.flatMap(AgentInterruptedBanner.agentName(provider:))
        ) { [weak self] action in
            self?.agentInterruptedBannerAction?(action)
        }
    }

    private func layoutAgentInterruptedBanner() {
        guard let banner = agentInterruptedBannerHostingView else { return }
        let height = min(banner.fittingSize.height, bounds.height)
        _ = setFrameIfNeeded(
            banner,
            to: NSRect(x: bounds.minX, y: bounds.maxY - height, width: bounds.width, height: height)
        )
    }

    func syncKeyStateIndicator(text: String?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.syncKeyStateIndicator(text: text)
            }
            return
        }

        if let text, !text.isEmpty {
            keyboardCopyModeBadgeLabel.stringValue = text
            keyboardCopyModeBadgeIconView.setAccessibilityLabel(text)
            let needsReorder = keyboardCopyModeBadgeContainerView.isHidden
                || keyboardCopyModeBadgeContainerView.superview !== self
                || subviews.last !== keyboardCopyModeBadgeContainerView
            keyboardCopyModeBadgeContainerView.isHidden = false
            if needsReorder {
                updateKeyboardCopyModeBadgeZOrder(relativeTo: searchOverlayHostingView)
            }
            layoutLandmarkOverlays()
            refreshLandmarkOverlays(pulse: false)
            return
        }

        keyboardCopyModeBadgeIconView.setAccessibilityLabel(terminalKeyTableIndicatorAccessibilityLabel)
        keyboardCopyModeBadgeContainerView.isHidden = true
        layoutLandmarkOverlays()
        refreshLandmarkOverlays(pulse: false)
    }

    func refreshHostBackgroundAfterGhosttyConfigReload() {
        surfaceView.applySurfaceBackground()
        surfaceView.applyWindowBackgroundIfActive()
    }

    func applySurfaceColorScheme(force: Bool = false, appearanceOverride: NSAppearance? = nil) {
        surfaceView.applySurfaceColorScheme(force: force, appearanceOverride: appearanceOverride)
    }

    private func dropZoneOverlayFrame(for zone: DropZone, in size: CGSize) -> CGRect {
        let padding: CGFloat = 4
        let localFrame: CGRect
        switch zone {
        case .center:
            localFrame = CGRect(x: padding, y: padding, width: size.width - padding * 2, height: size.height - padding * 2)
        case .left:
            localFrame = CGRect(x: padding, y: padding, width: size.width / 2 - padding, height: size.height - padding * 2)
        case .right:
            localFrame = CGRect(x: size.width / 2, y: padding, width: size.width / 2 - padding, height: size.height - padding * 2)
        case .top:
            localFrame = CGRect(x: padding, y: size.height / 2, width: size.width - padding * 2, height: size.height / 2 - padding)
        case .bottom:
            localFrame = CGRect(x: padding, y: padding, width: size.width - padding * 2, height: size.height / 2 - padding)
        }

        let container = dropZoneOverlayView.superview ?? superview
        guard let container, container !== self else { return localFrame }
        return container.convert(localFrame, from: self)
    }

    func setDropZoneOverlay(zone: DropZone?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.setDropZoneOverlay(zone: zone)
            }
            return
        }

        if let zone, (bounds.width <= 2 || bounds.height <= 2) {
            pendingDropZone = zone
#if DEBUG
            logDropZoneOverlay(event: "deferZeroBounds", zone: zone, frame: nil)
#endif
            return
        }

        let previousZone = activeDropZone
        activeDropZone = zone
        pendingDropZone = nil

        if let zone {
#if DEBUG
            if window == nil {
                logDropZoneOverlay(event: "showNoWindow", zone: zone, frame: nil)
            }
#endif
            attachDropZoneOverlayIfNeeded()
            let targetFrame = dropZoneOverlayFrame(for: zone, in: bounds.size)
            let previousFrame = dropZoneOverlayView.frame
            let isSameFrame = HostedViewPortalRegistry.rectApproximatelyEqual(previousFrame, targetFrame, epsilon: 0.5)
            let needsFrameUpdate = !isSameFrame
            let zoneChanged = previousZone != zone

            if !dropZoneOverlayView.isHidden && !needsFrameUpdate && !zoneChanged {
                return
            }

            dropZoneOverlayAnimationGeneration &+= 1
            settleDropZoneOverlayAtPresentation()

            if dropZoneOverlayView.isHidden {
                applyDropZoneOverlayFrame(targetFrame)
                dropZoneOverlayView.alphaValue = 0
                dropZoneOverlayView.isHidden = false
#if DEBUG
                logDropZoneOverlay(event: "show", zone: zone, frame: targetFrame)
#endif

                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    dropZoneOverlayView.animator().alphaValue = 1
                } completionHandler: { [weak self] in
#if DEBUG
                    guard let self else { return }
                    guard self.activeDropZone == zone else { return }
                    self.logDropZoneOverlay(event: "showComplete", zone: zone, frame: targetFrame)
#endif
                }
                return
            }

#if DEBUG
            if needsFrameUpdate || zoneChanged {
                logDropZoneOverlay(event: "update", zone: zone, frame: targetFrame)
            }
#endif
            // Reduce Motion: apply the frame directly instead of animating it sliding/
            // resizing into place; the alpha fade still runs (dissolves are allowed).
            if needsFrameUpdate && NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                applyDropZoneOverlayFrame(targetFrame)
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                if needsFrameUpdate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    dropZoneOverlayView.animator().frame = targetFrame
                }
                if dropZoneOverlayView.alphaValue < 1 {
                    dropZoneOverlayView.animator().alphaValue = 1
                }
            }
        } else {
            guard !dropZoneOverlayView.isHidden else { return }
            dropZoneOverlayAnimationGeneration &+= 1
            let animationGeneration = dropZoneOverlayAnimationGeneration
            settleDropZoneOverlayAtPresentation()
#if DEBUG
            logDropZoneOverlay(event: "hide", zone: nil, frame: nil)
#endif

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                dropZoneOverlayView.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self else { return }
                guard self.dropZoneOverlayAnimationGeneration == animationGeneration else { return }
                guard self.activeDropZone == nil else { return }
                self.dropZoneOverlayView.isHidden = true
                self.dropZoneOverlayView.alphaValue = 1
#if DEBUG
                self.logDropZoneOverlay(event: "hideComplete", zone: nil, frame: nil)
#endif
            }
        }
    }

#if DEBUG
    private func logDropZoneOverlay(event: String, zone: DropZone?, frame: CGRect?) {
        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let zoneText = zone.map { String(describing: $0) } ?? "none"
        let boundsText = String(format: "%.1fx%.1f", bounds.width, bounds.height)
        let overlaySuperviewClass = dropZoneOverlayView.superview.map { String(describing: type(of: $0)) } ?? "nil"
        let scrollOriginText = String(
            format: "%.1f,%.1f",
            scrollView.contentView.bounds.origin.x,
            scrollView.contentView.bounds.origin.y
        )
        let surfaceOriginText = String(
            format: "%.1f,%.1f",
            surfaceView.frame.origin.x,
            surfaceView.frame.origin.y
        )
        let frameText: String
        if let frame {
            frameText = String(
                format: "%.1f,%.1f %.1fx%.1f",
                frame.origin.x, frame.origin.y, frame.width, frame.height
            )
        } else {
            frameText = "-"
        }
        let signature =
            "\(event)|\(surface)|\(zoneText)|\(boundsText)|\(frameText)|\(overlaySuperviewClass)|" +
            "\(scrollOriginText)|\(surfaceOriginText)|\(dropZoneOverlayView.isHidden ? 1 : 0)"
        guard lastDropZoneOverlayLogSignature != signature else { return }
        lastDropZoneOverlayLogSignature = signature
        dlog(
            "terminal.dropOverlay event=\(event) surface=\(surface) zone=\(zoneText) " +
            "hidden=\(dropZoneOverlayView.isHidden ? 1 : 0) bounds=\(boundsText) frame=\(frameText) " +
            "overlaySuper=\(overlaySuperviewClass) overlayExternal=\(dropZoneOverlayView.superview === self ? 0 : 1) " +
            "scrollOrigin=\(scrollOriginText) surfaceOrigin=\(surfaceOriginText)"
        )
    }
#endif

    func triggerFlash(style: FlashStyle = .navigation) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lastFlashStyle = style
            #if DEBUG
            if let surfaceId = self.surfaceView.terminalSurface?.id {
                Self.recordFlash(for: surfaceId)
            }
#endif
            self.updateFlashPath(style: style)
            self.updateFlashAppearance(style: style)
            let flash = FocusFlashPattern.timeline(
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
            var values = flash.values
            // A retrigger mid-flash starts from the ring's visible opacity instead of cutting to 0.
            if !values.isEmpty,
               self.flashLayer.animation(forKey: "programa.flash") != nil,
               let liveOpacity = self.flashLayer.presentation()?.opacity {
                values[0] = Double(liveOpacity)
            }
            self.flashLayer.removeAllAnimations()
            self.flashLayer.opacity = 0
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            animation.values = values.map { NSNumber(value: $0) }
            animation.keyTimes = flash.keyTimes.map { NSNumber(value: $0) }
            animation.duration = flash.duration
            animation.timingFunctions = flash.curves.map { curve in
                switch curve {
                case .easeIn:
                    return CAMediaTimingFunction(name: .easeIn)
                case .easeOut:
                    return CAMediaTimingFunction(name: .easeOut)
                }
            }
            self.flashOverlayView.isHidden = false
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                // A newer flash re-adds the same key, so only hide once none is pending.
                guard let self, self.flashLayer.animation(forKey: "programa.flash") == nil else { return }
                self.flashOverlayView.isHidden = true
            }
            self.flashLayer.add(animation, forKey: "programa.flash")
            CATransaction.commit()
        }
    }

    /// Pushes ghostty's occlusion state to `paneVisible && isWindowVisible` if that
    /// product has changed since the last push. Never called with either input
    /// clobbering the other: window-visibility changes must not override the
    /// intra-app pane state, and pane-visibility changes must not override the
    /// window state.
#if DEBUG
    /// Test-only seam: forces the effective occlusion computed below to `false`,
    /// regardless of actual window/pane visibility. Lets regression tests exercise
    /// ghostty's background (occluded) callback path -- title/pwd/OSC chatter arriving
    /// off the main-thread tick path -- without a real window occlusion transition.
    /// Mirrors the `PROGRAMA_UI_TEST_SPLIT_CLOSE_RIGHT_VISUAL` env pattern (see
    /// `TerminalSurface.sizeLog`). Cached once: read via `ProcessInfo` on every call
    /// would be wasteful for a value that never changes mid-process.
    private static let forcedOccludedForTesting: Bool = {
        ProcessInfo.processInfo.environment["PROGRAMA_FORCE_OCCLUDED"] == "1"
    }()
#endif

    private func applyEffectiveOcclusion() {
        var effective = surfaceView.isVisibleInUI && isWindowVisible
#if DEBUG
        if Self.forcedOccludedForTesting {
            effective = false
        }
#endif
        guard lastRequestedPortalOcclusionVisible != effective else { return }
        lastRequestedPortalOcclusionVisible = effective
        let terminalSurface = surfaceView.terminalSurface
        terminalSurface?.setRendererPortalVisible(effective)
        if effective {
            terminalSurface?.realizeRenderer()
        }
        terminalSurface?.setOcclusion(effective)
#if DEBUG
        dlog(
            "terminal.occlusion surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "effective=\(effective ? 1 : 0) paneVisible=\(surfaceView.isVisibleInUI ? 1 : 0) " +
            "windowVisible=\(isWindowVisible ? 1 : 0)"
        )
#endif
    }

    /// Called when the hosting NSWindow's visibility changes (occlusion state,
    /// miniaturize/deminiaturize). Updates only the window-visibility input and
    /// recomputes the effective occlusion; does not touch the intra-app pane state.
    private func updateWindowVisibility(_ visible: Bool) {
        guard isWindowVisible != visible else { return }
        isWindowVisible = visible
        applyEffectiveOcclusion()
    }

    func setVisibleInUI(_ visible: Bool) {
        let wasVisible = surfaceView.isVisibleInUI
        surfaceView.setVisibleInUI(visible)
        isHidden = !visible
        if wasVisible != visible {
            applyEffectiveOcclusion()
        }
#if DEBUG
        if wasVisible != visible {
            let transition = "\(wasVisible ? 1 : 0)->\(visible ? 1 : 0)"
            let suffix = debugVisibilityStateSuffix(transition: transition)
            debugLogWorkspaceSwitchTiming(
                event: "ws.term.visible",
                suffix: suffix
            )
        }
#endif
        if wasVisible != visible {
            NotificationCenter.default.post(
                name: .terminalPortalVisibilityDidChange,
                object: self,
                userInfo: [
                    GhosttyNotificationKey.surfaceId: surfaceView.terminalSurface?.id as Any,
                    GhosttyNotificationKey.tabId: surfaceView.tabId as Any
                ]
            )
        }
        if !visible {
            focusIntentGeneration &+= 1
            focusRepair = focusRepair.requiresGeometry ? .awaitingGeometry : .idle
            if let window, let fr = window.firstResponder as? NSView,
               fr === surfaceView || fr.isDescendant(of: surfaceView) {
                window.makeFirstResponder(nil)
            }
        } else {
            scheduleAutomaticFirstResponderApply(reason: "setVisibleInUI")
        }
        updateLandmarkViewingState()
    }

    var debugPortalVisibleInUI: Bool {
        surfaceView.isVisibleInUI
    }

    var debugPortalActive: Bool {
        isActive
    }

    var debugPortalFrameInWindow: CGRect {
        guard window != nil else { return .zero }
        return convert(bounds, to: nil)
    }

    func setActive(_ active: Bool) {
        let wasActive = isActive
        isActive = active
#if DEBUG
        if wasActive != active {
            let transition = "\(wasActive ? 1 : 0)->\(active ? 1 : 0)"
            let suffix = debugVisibilityStateSuffix(transition: transition)
            debugLogWorkspaceSwitchTiming(
                event: "ws.term.active",
                suffix: suffix
            )
        }
#endif
        if active {
            scheduleAutomaticFirstResponderApply(reason: "setActive")
        } else {
            cancelSuppressedFirstResponderFocusReapply()
            resignOwnedFirstResponderIfNeeded(reason: "setActive(false)")
        }
        updateLandmarkViewingState()
    }

#if DEBUG
    private func debugLogWorkspaceSwitchTiming(event: String, suffix: String) {
        guard let snapshot = AppDelegate.shared?.tabManager?.debugCurrentWorkspaceSwitchSnapshot() else {
            dlog("\(event) id=none \(suffix)")
            return
        }
        let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
        dlog("\(event) id=\(snapshot.id) dt=\(String(format: "%.2fms", dtMs)) \(suffix)")
    }

    private func debugFirstResponderLabel() -> String {
        guard let window, let firstResponder = window.firstResponder else { return "nil" }
        if let view = firstResponder as? NSView {
            if view === surfaceView {
                return "surfaceView"
            }
            if view.isDescendant(of: surfaceView) {
                return "surfaceDescendant"
            }
            return String(describing: type(of: view))
        }
        return String(describing: type(of: firstResponder))
    }

    private func debugVisibilityStateSuffix(transition: String) -> String {
        let surface = surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil"
        let hiddenInHierarchy = (isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor) ? 1 : 0
        let inWindow = window != nil ? 1 : 0
        let hasSuperview = superview != nil ? 1 : 0
        let hostHidden = isHidden ? 1 : 0
        let surfaceHidden = surfaceView.isHidden ? 1 : 0
        let boundsText = String(format: "%.1fx%.1f", bounds.width, bounds.height)
        let frameText = String(format: "%.1fx%.1f", frame.width, frame.height)
        let responder = debugFirstResponderLabel()
        return
            "surface=\(surface) transition=\(transition) active=\(isActive ? 1 : 0) " +
            "visibleFlag=\(surfaceView.isVisibleInUI ? 1 : 0) hostHidden=\(hostHidden) surfaceHidden=\(surfaceHidden) " +
            "hiddenHierarchy=\(hiddenInHierarchy) inWindow=\(inWindow) hasSuperview=\(hasSuperview) " +
            "bounds=\(boundsText) frame=\(frameText) firstResponder=\(responder)"
    }
#endif

    func moveFocus(from previous: GhosttySurfaceScrollView? = nil, delay: TimeInterval? = nil) {
        focusIntentGeneration &+= 1
        let generation = focusIntentGeneration
#if DEBUG
        let surfaceShort = String(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil")
        let searchActive = self.surfaceView.terminalSurface?.searchState != nil
        dlog(
            "find.moveFocus to=\(surfaceShort) " +
            "from=\(previous?.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "searchState=\(searchActive ? "active" : "nil") " +
            "delayMs=\(Int((delay ?? 0) * 1000))"
        )
#endif
        let work = { [weak self] in
            guard let self, self.focusIntentGeneration == generation else { return }
            guard let window = self.window else { return }
#if DEBUG
            let before = String(describing: window.firstResponder)
#endif
            if let previous, previous !== self {
                _ = previous.surfaceView.resignFirstResponder()
            }
            guard self.focusIntentGeneration == generation, self.window === window else { return }
            let result = window.makeFirstResponder(self.surfaceView)
#if DEBUG
            dlog(
                "find.moveFocus.apply to=\(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "result=\(result ? 1 : 0) before=\(before) after=\(String(describing: window.firstResponder))"
            )
#endif
        }

        if let delay, delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { work() }
        } else {
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async { work() }
            }
        }
    }

#if DEBUG
    @discardableResult
    func debugSimulateFileDrop(paths: [String]) -> Bool {
        surfaceView.debugSimulateFileDrop(paths: paths)
    }

    func debugPendingSurfaceSize() -> CGSize? {
        surfaceView.debugPendingSurfaceSize()
    }

    func debugRegisteredDropTypes() -> [String] {
        surfaceView.debugRegisteredDropTypes()
    }

    func debugInactiveOverlayState() -> (isHidden: Bool, alpha: CGFloat) {
        (
            inactiveOverlayView.isHidden,
            inactiveOverlayView.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent } ?? 0
        )
    }

    struct DebugDropZoneOverlayState {
        let isHidden: Bool
        let frame: CGRect
        let isAttachedToHostedView: Bool
        let isAttachedToParentContainer: Bool
    }

    func debugDropZoneOverlayState() -> DebugDropZoneOverlayState {
        DebugDropZoneOverlayState(
            isHidden: dropZoneOverlayView.isHidden,
            frame: dropZoneOverlayView.frame,
            isAttachedToHostedView: dropZoneOverlayView.superview === self,
            isAttachedToParentContainer: dropZoneOverlayView.superview === superview
        )
    }

    func debugHasSearchOverlay() -> Bool {
        guard let overlay = searchOverlayHostingView else { return false }
        return overlay.superview === self && !overlay.isHidden
    }

    func debugHasKeyboardCopyModeIndicator() -> Bool {
        keyboardCopyModeBadgeContainerView.superview === self && !keyboardCopyModeBadgeContainerView.isHidden
    }

#endif

    /// Handle file/URL drops, forwarding to the terminal as shell-escaped paths.
    func handleDroppedURLs(_ urls: [URL]) -> Bool {
        #if DEBUG
        dlog("terminal.swiftUIDrop surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") urls=\(urls.map(\.lastPathComponent))")
        #endif
        return surfaceView.handleDroppedFileURLs(urls)
    }

    func terminalViewForDrop(at point: NSPoint) -> GhosttyNSView? {
        guard bounds.contains(point), !isHidden else { return nil }
        return surfaceView
    }

#if DEBUG
    /// Sends a synthetic key press/release pair directly to the surface view.
    /// This exercises the same key path as real keyboard input (ghostty_surface_key),
    /// unlike sendText, which bypasses key translation.
    @discardableResult
    func debugSendSyntheticKeyPressAndReleaseForUITest(
        characters: String,
        charactersIgnoringModifiers: String,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags = []
    ) -> Bool {
        guard let window else { return false }
        window.makeFirstResponder(surfaceView)

        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let keyDown = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            isARepeat: false,
            keyCode: keyCode
        ) else { return false }

        guard let keyUp = NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: modifierFlags,
            timestamp: timestamp + 0.001,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            isARepeat: false,
            keyCode: keyCode
        ) else { return false }

        surfaceView.keyDown(with: keyDown)
        surfaceView.keyUp(with: keyUp)
        return true
    }

    /// Sends a synthetic Ctrl+D key press directly to the surface view.
    /// This exercises the same key path as real keyboard input (ghostty_surface_key),
    /// unlike `sendText`, which bypasses key translation.
    @discardableResult
    func sendSyntheticCtrlDForUITest(modifierFlags: NSEvent.ModifierFlags = [.control]) -> Bool {
        debugSendSyntheticKeyPressAndReleaseForUITest(
            characters: "\u{04}",
            charactersIgnoringModifiers: "d",
            keyCode: 2,
            modifierFlags: modifierFlags
        )
    }
    #endif

    func ensureFocus(for tabId: UUID, surfaceId: UUID) {
        let hasUsablePortalGeometry: Bool = {
            let size = bounds.size
            return size.width > 1 && size.height > 1
        }()
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor

        guard isActive else { return }
        guard let window else { return }
        guard surfaceView.isVisibleInUI else {
#if DEBUG
            dlog(
                "focus.ensure.defer surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "reason=not_visible"
            )
#endif
            scheduleSuppressedFirstResponderFocusReapply(reason: "ensureFocus.notVisible")
            return
        }
        guard !isHiddenForFocus, hasUsablePortalGeometry else {
#if DEBUG
            dlog(
                "focus.ensure.defer surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "reason=hidden_or_tiny hidden=\(isHiddenForFocus ? 1 : 0) " +
                "frame=\(String(format: "%.1fx%.1f", bounds.width, bounds.height))"
            )
#endif
            scheduleSuppressedFirstResponderFocusReapply(reason: "ensureFocus.hiddenOrTiny")
            return
        }

        guard let delegate = AppDelegate.shared,
              let tabManager = delegate.tabManagerFor(tabId: tabId) ?? delegate.tabManager,
              tabManager.selectedTabId == tabId else {
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.inactiveTab")
            return
        }

        guard let tab = tabManager.tabs.first(where: { $0.id == tabId }),
              let tabIdForSurface = tab.surfaceIdFromPanelId(surfaceId),
              let paneId = tab.bonsplitController.allPaneIds.first(where: { paneId in
                  tab.bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == tabIdForSurface })
              }) else {
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.missingPane")
            return
        }

        guard tab.bonsplitController.selectedTab(inPane: paneId)?.id == tabIdForSurface,
              tab.bonsplitController.focusedPaneId == paneId else {
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.unfocusedPane")
            return
        }

        // Search focus restoration — only after confirming this is the active tab/pane.
        if surfaceView.terminalSurface?.searchState != nil {
#if DEBUG
            dlog(
                "focus.ensure.search surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
                "tab=\(tabId.uuidString.prefix(5)) panel=\(surfaceId.uuidString.prefix(5)) " +
                "firstResponder=\(String(describing: window.firstResponder))"
            )
#endif
            restoreSearchFocus(window: window)
            return
        }

        if let fr = window.firstResponder as? NSView,
           fr === surfaceView || fr.isDescendant(of: surfaceView) {
            reassertTerminalSurfaceFocus(reason: "ensureFocus.alreadyFirstResponder")
            return
        }

        if !window.isKeyWindow {
            guard shouldAllowEnsureFocusWindowActivation(
                activeTabManager: delegate.tabManager,
                targetTabManager: tabManager,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow,
                targetWindow: window
            ) else {
                return
            }
            window.makeKeyAndOrderFront(nil)
        }
        let result = window.makeFirstResponder(surfaceView)
#if DEBUG
        dlog(
            "focus.ensure.apply surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "tab=\(tabId.uuidString.prefix(5)) panel=\(surfaceId.uuidString.prefix(5)) " +
            "result=\(result ? 1 : 0) firstResponder=\(String(describing: window.firstResponder))"
        )
#endif

        if !isSurfaceViewFirstResponder() {
            scheduleAutomaticFirstResponderApply(reason: "ensureFocus.afterMakeFirstResponder")
        } else {
            reassertTerminalSurfaceFocus(reason: "ensureFocus.afterMakeFirstResponder")
        }
    }

    private func matchesCurrentTerminalFocusTarget(tabId: UUID, surfaceId: UUID) -> Bool {
        guard let delegate = AppDelegate.shared,
              let tabManager = delegate.tabManagerFor(tabId: tabId) ?? delegate.tabManager,
              tabManager.selectedTabId == tabId,
              let tab = tabManager.tabs.first(where: { $0.id == tabId }),
              let tabIdForSurface = tab.surfaceIdFromPanelId(surfaceId),
              let paneId = tab.bonsplitController.allPaneIds.first(where: { paneId in
                  tab.bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == tabIdForSurface })
              }) else {
            return false
        }

        return tab.bonsplitController.selectedTab(inPane: paneId)?.id == tabIdForSurface &&
            tab.bonsplitController.focusedPaneId == paneId
    }

    var scheduleReparentFocusClear: (@escaping @MainActor () -> Void) -> Void = { clear in
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { clear() }
    }

    func suppressReparentFocus() -> UUID {
        surfaceView.reparentFocusGate.suppress()
    }

    func clearSuppressReparentFocus(token: UUID) {
        guard surfaceView.reparentFocusGate.clear(token: token) else { return }
        let hasUsablePortalGeometry: Bool = {
            let size = bounds.size
            return size.width > 1 && size.height > 1
        }()
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor
        let surfaceShort = String(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil")
        let surfaceOwnsFirstResponder = isSurfaceViewFirstResponder()

        guard surfaceView.desiredFocus || surfaceOwnsFirstResponder else { return }
        guard surfaceView.isVisibleInUI else { return }
        guard let window, window.isKeyWindow else {
            scheduleSuppressedFirstResponderFocusReapply(reason: "clearSuppressReparentFocus.inactiveWindow")
            return
        }
        guard !isHiddenForFocus, hasUsablePortalGeometry else {
#if DEBUG
            dlog(
                "focus.reparent.resume.defer surface=\(surfaceShort) " +
                "reason=hidden_or_tiny hidden=\(isHiddenForFocus ? 1 : 0) " +
                "frame=\(String(format: "%.1fx%.1f", bounds.width, bounds.height))"
            )
#endif
            scheduleSuppressedFirstResponderFocusReapply(reason: "clearSuppressReparentFocus.hiddenOrTiny")
            return
        }
        if !surfaceOwnsFirstResponder && !isSurfaceViewFirstResponder() {
#if DEBUG
            dlog(
                "focus.reparent.resume.restoreFirstResponder surface=\(surfaceShort) " +
                "firstResponder=\(String(describing: window.firstResponder))"
            )
#endif
            guard window.makeFirstResponder(surfaceView), isSurfaceViewFirstResponder() else { return }
        }
#if DEBUG
        dlog("focus.reparent.resume surface=\(surfaceShort) firstResponder=\(String(describing: window.firstResponder))")
#endif
        reassertTerminalSurfaceFocus(reason: "clearSuppressReparentFocus", force: true)
    }

    func scheduleSuppressedFirstResponderFocusReapply(reason: String) {
        if let token = focusRepair.token {
            focusRepair = .scheduledAwaitingGeometry(token)
        } else {
            focusRepair = .awaitingGeometry
        }
        scheduleAutomaticFirstResponderApply(reason: reason)
    }

    func cancelSuppressedFirstResponderFocusReapply() {
        focusIntentGeneration &+= 1
        focusRepair = .idle
    }

    func scheduleSuppressedFirstResponderFocusReapplyIfReady(reason: String) {
        guard focusRepair.requiresGeometry else { return }
        guard focusRepair.token == nil else { return }
        guard isActive, surfaceView.desiredFocus, surfaceView.isVisibleInUI else { return }
        guard isSurfaceViewFirstResponder() else { return }
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor
        guard !isHiddenForFocus,
              bounds.width > 1,
              bounds.height > 1,
              surfaceView.bounds.width > 1,
              surfaceView.bounds.height > 1 else {
            return
        }
        guard let window, window.isKeyWindow else { return }
        guard let tabId = surfaceView.tabId,
              let panelId = surfaceView.terminalSurface?.id,
              matchesCurrentTerminalFocusTarget(tabId: tabId, surfaceId: panelId),
              AppDelegate.shared?.isCommandPaletteEffectivelyVisible(for: window) != true else {
            return
        }
        scheduleAutomaticFirstResponderApply(reason: reason)
    }

    /// Returns true if the terminal's actual Ghostty surface view is (or contains) the window first responder.
    /// This is stricter than checking `hostedView` descendants, since the scroll view can sometimes become
    /// first responder transiently while focus is being applied.
    func isSurfaceViewFirstResponder() -> Bool {
        guard let window, let fr = window.firstResponder as? NSView else { return false }
        return fr === surfaceView || fr.isDescendant(of: surfaceView)
    }

    private func scheduleAutomaticFirstResponderApply(reason: String) {
        guard isActive, focusRepair.token == nil else { return }
        let token = UUID()
        focusRepair = focusRepair.requiresGeometry ? .scheduledAwaitingGeometry(token) : .scheduled(token)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.focusRepair.token == token else { return }
            self.focusRepair = self.focusRepair.requiresGeometry ? .awaitingGeometry : .idle
#if DEBUG
            let surfaceShort = String(self.surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil")
            dlog("find.applyFirstResponder.defer surface=\(surfaceShort) reason=\(reason)")
#endif
            self.applyFirstResponderIfNeeded()
        }
    }

    private func prepareTerminalSurfaceFocusReassertion(reason: String, force: Bool) -> Bool {
        let portalSize = bounds.size
        let surfaceSize = surfaceView.bounds.size
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor
        var gate = SuppressedFirstResponderFocusReapplyGate()
        if focusRepair.requiresGeometry { gate.schedule() }
        guard gate.allowsFocusReassertion(
            force: force,
            isHiddenForFocus: isHiddenForFocus,
            portalSize: portalSize,
            surfaceSize: surfaceSize
        ) else {
            if let token = focusRepair.token {
                focusRepair = .scheduledAwaitingGeometry(token)
            } else {
                focusRepair = .awaitingGeometry
            }
#if DEBUG
            let surfaceShort = String(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil")
            dlog(
                "focus.surface.reassert.skip surface=\(surfaceShort) reason=\(reason).hidden_or_tiny " +
                "hidden=\(isHiddenForFocus ? 1 : 0) force=\(force ? 1 : 0) " +
                "frame=\(String(format: "%.1fx%.1f", portalSize.width, portalSize.height)) " +
                "surfaceFrame=\(String(format: "%.1fx%.1f", surfaceSize.width, surfaceSize.height))"
            )
#endif
            return false
        }

        return true
    }

    private func reassertTerminalSurfaceFocus(reason: String, force: Bool = false) {
        guard prepareTerminalSurfaceFocusReassertion(reason: reason, force: force) else { return }
        guard let terminalSurface = surfaceView.terminalSurface else { return }
        if terminalSurface.surface == nil {
            terminalSurface.requestBackgroundSurfaceStartIfNeeded()
        }
#if DEBUG
        dlog("focus.surface.reassert surface=\(terminalSurface.id.uuidString.prefix(5)) reason=\(reason)")
#endif
        terminalSurface.setFocus(true, force: force)
        focusRepair = .idle
        refreshSurfaceAfterFocusIfNeeded(reason: reason)
    }

    private func refreshSurfaceAfterFocusIfNeeded(reason: String) {
        guard let terminalSurface = surfaceView.terminalSurface,
              isActive,
              let window,
              window.isKeyWindow,
              surfaceView.isVisibleInUI else { return }

        let now = CACurrentMediaTime()
        if now - lastFocusRefreshAt < 0.05 {
            return
        }
        lastFocusRefreshAt = now
#if DEBUG
        dlog("focus.surface.refresh surface=\(terminalSurface.id.uuidString.prefix(5)) reason=\(reason)")
#endif
        terminalSurface.forceRefresh(reason: "focus.surface.\(reason)")
    }

    private func applyFirstResponderIfNeeded() {
        let hasUsablePortalGeometry: Bool = {
            let size = bounds.size
            return size.width > 1 && size.height > 1
        }()
        let hasUsableSurfaceGeometry: Bool = {
            let size = surfaceView.bounds.size
            return size.width > 1 && size.height > 1
        }()
        let isHiddenForFocus = isHiddenOrHasHiddenAncestor || surfaceView.isHiddenOrHasHiddenAncestor
        let surfaceShort = String(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil")
        let requiresSuppressedSurfaceGeometry = focusRepair.requiresGeometry

        guard isActive else { return }
        guard surfaceView.isVisibleInUI else { return }
        guard !isHiddenForFocus,
              hasUsablePortalGeometry,
              (!requiresSuppressedSurfaceGeometry || hasUsableSurfaceGeometry) else {
#if DEBUG
            dlog(
                "focus.apply.skip surface=\(surfaceShort) " +
                "reason=hidden_or_tiny hidden=\(isHiddenForFocus ? 1 : 0) " +
                "frame=\(String(format: "%.1fx%.1f", bounds.width, bounds.height)) " +
                "surfaceFrame=\(String(format: "%.1fx%.1f", surfaceView.bounds.width, surfaceView.bounds.height))"
            )
#endif
            return
        }
        guard let window, window.isKeyWindow else { return }
        guard let tabId = surfaceView.tabId,
              let panelId = surfaceView.terminalSurface?.id,
              matchesCurrentTerminalFocusTarget(tabId: tabId, surfaceId: panelId) else {
#if DEBUG
            dlog("focus.apply.skip surface=\(surfaceShort) reason=stale_target")
#endif
            return
        }
        if AppDelegate.shared?.isCommandPaletteEffectivelyVisible(for: window) == true {
#if DEBUG
            dlog("find.applyFirstResponder SKIP surface=\(surfaceShort) reason=commandPaletteVisible")
#endif
            return
        }
        if surfaceView.terminalSurface?.searchState != nil {
            // Find bar is open. Restore focus based on what the user last intended.
            restoreSearchFocus(window: window)
            return
        }
        if let fr = window.firstResponder as? NSView,
           fr === surfaceView || fr.isDescendant(of: surfaceView) {
            reassertTerminalSurfaceFocus(reason: "applyFirstResponder.alreadyFirstResponder")
            return
        }
        if AppDelegate.shared?.notificationsPopoverHoldsKeyboardFocus(window.firstResponder) == true {
#if DEBUG
            dlog("find.applyFirstResponder SKIP surface=\(surfaceShort) reason=notificationsPopoverFocused")
#endif
            return
        }
        // Don't steal focus from a search overlay on another surface in this window.
        if let fr = window.firstResponder, isSearchOverlayOrDescendant(fr) {
#if DEBUG
            dlog("find.applyFirstResponder SKIP surface=\(surfaceShort) reason=searchOverlayFocused")
#endif
            return
        }
#if DEBUG
        dlog("find.applyFirstResponder APPLY surface=\(surfaceShort) prevFirstResponder=\(String(describing: window.firstResponder))")
#endif
        window.makeFirstResponder(surfaceView)
        if isSurfaceViewFirstResponder() {
            reassertTerminalSurfaceFocus(reason: "applyFirstResponder.afterMakeFirstResponder")
        }
    }

    /// Restore focus when window becomes key and the find bar is open.
    /// Respects `searchFocusTarget` so Escape-to-terminal intent is preserved across window switches.
    private func restoreSearchFocus(window: NSWindow) {
        let surfaceShort = String(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil")
        switch searchFocusTarget {
        case .searchField:
            cancelSuppressedFirstResponderFocusReapply()
            if let firstResponder = window.firstResponder,
               isCurrentSurfaceSearchFieldResponder(firstResponder) {
                surfaceView.terminalSurface?.setFocus(false)
#if DEBUG
                dlog(
                    "find.restoreSearchFocus.skip surface=\(surfaceShort) target=searchField " +
                    "reason=alreadyFocused firstResponder=\(String(describing: firstResponder))"
                )
#endif
                return
            }
            if let firstResponder = window.firstResponder,
               isSearchOverlayOrDescendant(firstResponder),
               !isCurrentSurfaceSearchResponder(firstResponder) {
                surfaceView.terminalSurface?.setFocus(false)
#if DEBUG
                dlog(
                    "find.restoreSearchFocus.skip surface=\(surfaceShort) target=searchField " +
                    "reason=foreignSearchResponder firstResponder=\(String(describing: firstResponder))"
                )
#endif
                return
            }
            if focusMountedSearchFieldIfAvailable(window: window, surfaceShort: surfaceShort) {
                return
            }
            // Explicitly unfocus the terminal so cursor stops blinking immediately.
            // The notification observer also does this, but it runs async when posted from main.
            surfaceView.terminalSurface?.setFocus(false)
            // Post notification — SearchTextFieldHost's Coordinator
            // observes it and calls makeFirstResponder on the native NSTextField.
            if let terminalSurface = surfaceView.terminalSurface {
                NotificationCenter.default.post(name: .ghosttySearchFocus, object: terminalSurface)
            }
#if DEBUG
            dlog(
                "find.restoreSearchFocus surface=\(surfaceShort) target=searchField " +
                "via=notification firstResponder=\(String(describing: window.firstResponder))"
            )
#endif
        case .terminal:
            let result = window.makeFirstResponder(surfaceView)
            if result, isSurfaceViewFirstResponder() {
                reassertTerminalSurfaceFocus(reason: "restoreSearchFocus.terminal")
            }
#if DEBUG
            dlog(
                "find.restoreSearchFocus surface=\(surfaceShort) target=terminal " +
                "result=\(result ? 1 : 0) firstResponder=\(String(describing: window.firstResponder))"
            )
#endif
        }
    }

    @discardableResult
    private func focusMountedSearchFieldIfAvailable(
        window: NSWindow,
        surfaceShort: String
    ) -> Bool {
        guard canApplyMountedSearchFieldFocusRequest() else {
            return false
        }
        guard let field = mountedSearchFieldIfAvailable() else {
            return false
        }

        let firstResponder = window.firstResponder
        let alreadyFocused = mountedSearchFieldOwnsResponder(firstResponder, field: field)

        surfaceView.terminalSurface?.setFocus(false)

#if DEBUG
        if alreadyFocused {
            dlog(
                "find.restoreSearchFocus.skip surface=\(surfaceShort) target=searchField " +
                "reason=mountedFieldAlreadyFocused firstResponder=\(String(describing: firstResponder))"
            )
        }
#endif
        guard !alreadyFocused else { return true }

        let result = window.makeFirstResponder(field)
        let ownsField = mountedSearchFieldOwnsResponder(window.firstResponder, field: field)

#if DEBUG
        dlog(
            "find.restoreSearchFocus surface=\(surfaceShort) target=searchField " +
            "via=mountedField result=\(result ? 1 : 0) firstResponder=\(String(describing: window.firstResponder))"
        )
#endif

        return ownsField
    }

    func capturePanelFocusIntent(in window: NSWindow?) -> TerminalPanelFocusIntent {
        if surfaceView.terminalSurface?.searchState != nil {
            if let firstResponder = window?.firstResponder as? NSView,
               (firstResponder === surfaceView || firstResponder.isDescendant(of: surfaceView)) {
                return .surface
            }
            if let firstResponder = window?.firstResponder,
               isCurrentSurfaceSearchResponder(firstResponder) {
                return .findField
            }
            if searchFocusTarget == .searchField {
                return .findField
            }
        }
        return .surface
    }

    func preferredPanelFocusIntentForActivation() -> TerminalPanelFocusIntent {
        if surfaceView.terminalSurface?.searchState != nil, searchFocusTarget == .searchField {
            return .findField
        }
        return .surface
    }

    func responderMatchesPreferredKeyboardFocus(_ responder: NSResponder) -> Bool {
        switch preferredPanelFocusIntentForActivation() {
        case .surface:
            guard let view = resolvedKeyboardFocusOwnerView(for: responder) else { return false }
            return view === surfaceView || view.isDescendant(of: surfaceView)

        case .findField:
            return isCurrentSurfaceSearchResponder(responder) &&
                isSearchOverlayOrDescendant(responder)
        }
    }

    func preparePanelFocusIntentForActivation(_ intent: TerminalPanelFocusIntent) {
        switch intent {
        case .surface:
            searchFocusTarget = .terminal
        case .findField:
            guard surfaceView.terminalSurface?.searchState != nil else { return }
            searchFocusTarget = .searchField
        }
#if DEBUG
        dlog(
            "find.preparePanelFocusIntent surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "target=\(intent == .findField ? "searchField" : "terminal")"
        )
#endif
    }

    @discardableResult
    func restorePanelFocusIntent(_ intent: TerminalPanelFocusIntent) -> Bool {
        switch intent {
        case .surface:
            searchFocusTarget = .terminal
            setActive(true)
            applyFirstResponderIfNeeded()
            return true
        case .findField:
            guard let terminalSurface = surfaceView.terminalSurface,
                  terminalSurface.searchState != nil else {
                return false
            }
            searchFocusTarget = .searchField
            setActive(true)
            if let window {
                restoreSearchFocus(window: window)
            } else {
                terminalSurface.setFocus(false)
                NotificationCenter.default.post(name: .ghosttySearchFocus, object: terminalSurface)
            }
#if DEBUG
            dlog(
                "find.restorePanelFocusIntent surface=\(terminalSurface.id.uuidString.prefix(5)) " +
                "target=searchField firstResponder=\(String(describing: window?.firstResponder))"
            )
#endif
            return true
        }
    }

    func ownedPanelFocusIntent(for responder: NSResponder) -> TerminalPanelFocusIntent? {
        if isCurrentSurfaceSearchResponder(responder) {
            return .findField
        }

        guard let view = resolvedKeyboardFocusOwnerView(for: responder) else { return nil }
        if view === surfaceView || view.isDescendant(of: surfaceView) {
            return .surface
        }
        return nil
    }

    @discardableResult
    func yieldPanelFocusIntent(_ intent: TerminalPanelFocusIntent, in window: NSWindow) -> Bool {
        guard let firstResponder = window.firstResponder,
              ownedPanelFocusIntent(for: firstResponder) == intent else {
            return false
        }

        cancelSuppressedFirstResponderFocusReapply()
        surfaceView.terminalSurface?.setFocus(false)
        resignOwnedFirstResponderIfNeeded(reason: "yieldPanelFocusIntent")
#if DEBUG
        dlog(
            "focus.handoff.yield surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "target=\(intent == .findField ? "searchField" : "terminal")"
        )
#endif
        return true
    }

    private func resignOwnedFirstResponderIfNeeded(reason: String) {
        guard let window,
              let firstResponder = window.firstResponder else { return }

        let ownsSurfaceResponder: Bool = {
            guard let view = firstResponder as? NSView else { return false }
            return view === surfaceView || view.isDescendant(of: surfaceView)
        }()

        guard ownsSurfaceResponder || isCurrentSurfaceSearchResponder(firstResponder) else { return }

        cancelSuppressedFirstResponderFocusReapply()
#if DEBUG
        dlog(
            "focus.surface.resign surface=\(surfaceView.terminalSurface?.id.uuidString.prefix(5) ?? "nil") " +
            "reason=\(reason) firstResponder=\(String(describing: firstResponder))"
        )
#endif
        window.makeFirstResponder(nil)
    }

    /// Check if a responder is inside a search overlay hosting view.
    /// Handles the AppKit field-editor case: when an NSTextField is being edited,
    /// window.firstResponder is the shared NSTextView field editor, not the text field.
    private func isSearchOverlayOrDescendant(_ responder: NSResponder) -> Bool {
        guard let view = resolvedKeyboardFocusOwnerView(for: responder) else { return false }
        var current: NSView? = view
        while let v = current {
            if v is NSHostingView<SurfaceSearchOverlay> { return true }
            current = v.superview
        }
        return false
    }

    private func isCurrentSurfaceSearchResponder(_ responder: NSResponder) -> Bool {
        guard let view = resolvedKeyboardFocusOwnerView(for: responder) else { return false }
        return view.isDescendant(of: self)
    }

    private func isCurrentSurfaceSearchFieldResponder(_ responder: NSResponder) -> Bool {
        if let mountedSearchField = mountedSearchFieldIfAvailable(),
           mountedSearchFieldOwnsResponder(responder, field: mountedSearchField) {
            return mountedSearchField.isDescendant(of: self) &&
                isSearchOverlayOrDescendant(mountedSearchField)
        }

        guard let textField = responder as? NSTextField else { return false }
        return textField.isDescendant(of: self) && isSearchOverlayOrDescendant(textField)
    }

    private func synchronizeSurfaceView() {
        let visibleRect = scrollView.contentView.documentVisibleRect
        guard !pointApproximatelyEqual(surfaceView.frame.origin, visibleRect.origin) else { return }
#if DEBUG
        logDragGeometryChange(event: "surfaceOrigin", old: surfaceView.frame.origin, new: visibleRect.origin)
#endif
        surfaceView.frame.origin = visibleRect.origin
    }

    /// Match upstream Ghostty behavior: use content area width (excluding non-content
    /// regions such as scrollbar space) when telling libghostty the terminal size.
    @discardableResult
    private func synchronizeCoreSurface() -> Bool {
        // Reserving extra overlay-scroller gutter here causes AppKit and libghostty to fight
        // over terminal columns during split churn. The width can flap by one scrollbar gutter,
        // which redraws the shell prompt multiple times on Cmd+D. Favor stable columns.
        let width = max(0, scrollView.contentSize.width)
        let height = surfaceView.frame.height
        guard width > 0, height > 0 else { return false }
        return surfaceView.pushTargetSurfaceSize(CGSize(width: width, height: height))
    }

    private func updateNotificationRingPath() {
        updateOverlayRingPath(
            layer: notificationRingLayer,
            bounds: notificationRingOverlayView.bounds,
            inset: NotificationRingMetrics.inset,
            radius: NotificationRingMetrics.cornerRadius
        )
    }

    private func updateFlashPath(style: FlashStyle) {
        let inset: CGFloat
        let radius: CGFloat
        switch style {
        case .navigation, .notification:
            inset = NotificationRingMetrics.inset
            radius = NotificationRingMetrics.cornerRadius
        }
        updateOverlayRingPath(
            layer: flashLayer,
            bounds: flashOverlayView.bounds,
            inset: inset,
            radius: radius
        )
        // The fill is clear, so the glow follows the stroke ring; an explicit stroked path keeps
        // Core Animation from deriving the shadow from the layer's alpha offscreen every frame.
        flashLayer.shadowPath = flashLayer.path?.copy(
            strokingWithWidth: flashLayer.lineWidth,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: flashLayer.miterLimit
        )
    }

    private func updateFlashAppearance(style: FlashStyle) {
        let presentation = Self.flashPresentation(for: style)
        let strokeColor = presentation.accent.strokeColor
        flashLayer.strokeColor = strokeColor.cgColor
        flashLayer.shadowColor = strokeColor.cgColor
        flashLayer.shadowOpacity = Float(presentation.glowOpacity)
        flashLayer.shadowRadius = presentation.glowRadius
    }

    private func updateOverlayRingPath(
        layer: CAShapeLayer,
        bounds: CGRect,
        inset: CGFloat,
        radius: CGFloat
    ) {
        layer.frame = bounds
        guard bounds.width > inset * 2, bounds.height > inset * 2 else {
            layer.path = nil
            return
        }
        let rect = PanelOverlayRingMetrics.pathRect(in: bounds)
        layer.path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// Whether layout must keep the clip origin the user is looking at: reviewing
    /// scrollback, or waiting for the packet a wheel gesture asked for.
    private var preservesViewportDuringLayout: Bool {
        if case .awaitingWheel = scrollOwnership { return true }
        return userScrolledAwayFromBottom
    }

    private func synchronizeScrollView(
        allowExplicitScrollbarSync: Bool = false,
        preservedReviewOriginY: CGFloat? = nil
    ) {
        var didChangeGeometry = false
        let originToPreserve = preservedReviewOriginY
            ?? (preservesViewportDuringLayout ? max(scrollView.contentView.bounds.origin.y, 0) : nil)
        let targetDocumentHeight = documentHeight()
        if abs(documentView.frame.height - targetDocumentHeight) > 0.5 {
            documentView.frame.size.height = targetDocumentHeight
            didChangeGeometry = true
        }

        // A non-flipped clip view is clamped toward its live bottom when the
        // document or viewport height changes (a pane resize). Put the origin the
        // user was reviewing back; a packet that Ghostty reports from a reflowed
        // viewport replaces it below.
        if !allowExplicitScrollbarSync, !isLiveScrolling, let originToPreserve {
            let restored = CGPoint(
                x: 0,
                y: TerminalScrollbackViewport.clampedOriginY(
                    originToPreserve,
                    documentHeight: documentView.frame.height,
                    viewportHeight: scrollView.contentView.bounds.height
                )
            )
            if !pointApproximatelyEqual(scrollView.contentView.bounds.origin, restored) {
                scrollView.contentView.scroll(to: restored)
                didChangeGeometry = true
            }
        }

        if !isLiveScrolling {
            let cellHeight = surfaceView.cellSize.height
            if cellHeight > 0, let scrollbar = surfaceView.scrollbar {
                let offsetY = CGFloat(scrollbar.rowsBelowViewport) * cellHeight
                let targetOrigin = CGPoint(x: 0, y: offsetY)
                let currentOrigin = scrollView.contentView.bounds.origin

                // Layout and document-size changes move the clip origin transiently, so
                // they never decide follow/review here; only user scrolling and the
                // wheel-driven packet do. Passive bottom packets must not override a
                // scrollback review, but the first packet caused by the user's own wheel
                // input and a non-bottom packet (Ghostty's reflowed viewport) still move it.
                let shouldAutoScroll = TerminalScrollbackViewport.shouldSynchronizeViewport(
                    isReviewingScrollback: userScrolledAwayFromBottom,
                    isExplicitScrollbarSync: allowExplicitScrollbarSync,
                    scrollbarIsAtBottom: scrollbar.isAtBottom
                )

                if shouldAutoScroll && !pointApproximatelyEqual(currentOrigin, targetOrigin) {
                    scrollView.contentView.scroll(to: targetOrigin)
                    didChangeGeometry = true
                }
                lastSentRow = Int(scrollbar.offset)
            }
        }

        if didChangeGeometry {
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func handleScrollChange() {
        synchronizeSurfaceView()
    }

    private func handleLiveScroll() {
        let cellHeight = surfaceView.cellSize.height
        guard cellHeight > 0 else { return }
        lastJumpedLandmark = nil

        let visibleRect = scrollView.contentView.documentVisibleRect
        let documentHeight = documentView.frame.height
        let scrollOffset = documentHeight - visibleRect.origin.y - visibleRect.height

        // Track if user has scrolled away from bottom to review scrollback. The clip
        // view is not flipped, so the live bottom is origin y == 0.
        let distanceFromBottom = TerminalScrollbackViewport.distanceFromBottom(clipOriginY: visibleRect.origin.y)
        userScrolledAwayFromBottom = distanceFromBottom > Self.scrollToBottomThreshold

        let row = Int(scrollOffset / cellHeight)

        guard row != lastSentRow else { return }
        lastSentRow = row
        _ = surfaceView.performBindingAction("scroll_to_row:\(row)")
    }

    private func handleScrollbarUpdate(_ notification: Notification) {
        guard let scrollbar = notification.userInfo?[GhosttyNotificationKey.scrollbar] as? GhosttyScrollbar else {
            return
        }
        let allowExplicitScrollbarSync: Bool
        if case .awaitingWheel(_, let dragging) = scrollOwnership {
            let position: ScrollPosition = scrollbar.offset + scrollbar.len < scrollbar.total ? .reviewing : .following
            scrollOwnership = dragging ? .dragging(position) : .stationary(position)
            allowExplicitScrollbarSync = true
        } else {
            allowExplicitScrollbarSync = false
        }
        surfaceView.scrollbar = scrollbar
        synchronizeScrollView(allowExplicitScrollbarSync: allowExplicitScrollbarSync)
        landmarkStore?.updateScrollbar(total: scrollbar.total, offset: scrollbar.offset, len: scrollbar.len)
    }

    // MARK: - Scrollback Landmarks & Catch-Up Navigation

    func attachLandmarkStore(_ store: ScrollbackLandmarkStore) {
        landmarkStore = store
        store.onChange = { [weak self] in
            self?.refreshLandmarkOverlays(pulse: false)
        }
        if let scrollbar = surfaceView.scrollbar {
            store.updateScrollbar(total: scrollbar.total, offset: scrollbar.offset, len: scrollbar.len)
        }
        updateLandmarkViewingState()
        refreshLandmarkOverlays(pulse: false)
    }

    func scrollToRow(_ row: UInt64) {
        let total = surfaceView.scrollbar?.total ?? landmarkStore?.totalRows ?? 0
        let len = surfaceView.scrollbar?.len ?? landmarkStore?.viewportRows ?? 0
        let maxTopRow = total > len ? total - len : 0
        let target = min(row, maxTopRow)

        let position: ScrollPosition = target < maxTopRow ? .reviewing : .following
        scrollOwnership = .stationary(position)
        lastSentRow = Int(target)

        if target == maxTopRow {
            _ = surfaceView.performBindingAction("scroll_to_bottom")
        } else {
            _ = surfaceView.performBindingAction("scroll_to_row:\(target)")
        }

        if total > 0 {
            let optimistic = GhosttyScrollbar(
                c: ghostty_action_scrollbar_s(total: total, offset: target, len: len)
            )
            surfaceView.scrollbar = optimistic
            landmarkStore?.updateScrollbar(total: total, offset: target, len: len)
        }
        synchronizeScrollView(allowExplicitScrollbarSync: true)
        lastSentRow = Int(target)
    }

    func scrollToBottom() {
        lastJumpedLandmark = nil
        let total = surfaceView.scrollbar?.total ?? landmarkStore?.totalRows ?? 0
        let len = surfaceView.scrollbar?.len ?? landmarkStore?.viewportRows ?? 0
        let maxTopRow = total > len ? total - len : 0
        scrollToRow(maxTopRow)
    }

    @discardableResult
    func jumpToPreviousLandmark() -> Bool {
        let currentTopRow = surfaceView.scrollbar?.offset ?? landmarkStore?.viewportOffset ?? 0
        let anchorRow: UInt64
        if let last = lastJumpedLandmark, last.targetTopRow == currentTopRow {
            anchorRow = last.row
        } else {
            anchorRow = currentTopRow
        }
        if let landmark = landmarkStore?.previousLandmark(before: anchorRow) {
            jumpToLandmark(landmark)
            return true
        }
        lastJumpedLandmark = nil
        return surfaceView.performBindingAction("jump_to_prompt:-1")
    }

    @discardableResult
    func jumpToNextLandmark() -> Bool {
        let currentTopRow = surfaceView.scrollbar?.offset ?? landmarkStore?.viewportOffset ?? 0
        let anchorRow: UInt64
        if let last = lastJumpedLandmark, last.targetTopRow == currentTopRow {
            anchorRow = last.row
        } else {
            anchorRow = currentTopRow
        }
        if let landmark = landmarkStore?.nextLandmark(after: anchorRow) {
            jumpToLandmark(landmark)
            return true
        }
        lastJumpedLandmark = nil
        return surfaceView.performBindingAction("jump_to_prompt:1")
    }

    @discardableResult
    func jumpToNewSinceLandmark() -> Bool {
        guard let row = landmarkStore?.catchUpState.markerRow else { return false }
        jumpToRow(row, pulseLandmarkID: ScrollbackLandmarkStore.newSinceLandmarkID)
        return true
    }

    func jumpToLandmark(_ landmark: ScrollbackLandmark) {
        jumpToRow(landmark.row, pulseLandmarkID: landmark.id)
    }

    private func jumpToRow(_ row: UInt64, pulseLandmarkID: UUID? = nil) {
        let topRow = landmarkStore?.targetViewportTopRow(for: row) ?? row
        lastJumpedLandmark = (row: row, targetTopRow: topRow)
        scrollToRow(topRow)
        if let pulseLandmarkID {
            landmarkRailView.pulse(for: pulseLandmarkID)
        }
    }

    private func updateLandmarkViewingState(isWindowKeyOverride: Bool? = nil) {
        let hostKey = isWindowKeyOverride ?? isHostWindowKey
        let viewing = hostKey && surfaceView.isVisibleInUI && isActive
        landmarkStore?.setViewing(viewing)
    }

    private func landmarkTopOverlayInset() -> CGFloat {
        var topInset: CGFloat = 0
        if let banner = agentInterruptedBannerHostingView,
           banner.superview === self,
           !banner.isHidden {
            topInset = max(topInset, banner.frame.height)
        }
        if let search = searchOverlayHostingView,
           search.superview === self,
           !search.isHidden {
            topInset = max(topInset, 52)
        }
        if !keyboardCopyModeBadgeContainerView.isHidden,
           keyboardCopyModeBadgeContainerView.superview === self {
            topInset = max(topInset, 48)
        }
        return topInset
    }

    private func layoutLandmarkOverlays() {
        _ = setFrameIfNeeded(newSinceOverlayView, to: scrollView.frame)

        let railWidth = ScrollbackLandmarkRailView.railWidth
        let trailingMargin: CGFloat = 4
        let bottomInset: CGFloat = 6
        let topInset = landmarkTopOverlayInset() + 6
        let railHeight = max(0, bounds.height - topInset - bottomInset)
        let railX = max(bounds.minX, bounds.maxX - railWidth - trailingMargin)
        let railFrame = NSRect(
            x: railX,
            y: bounds.minY + bottomInset,
            width: railWidth,
            height: railHeight
        )
        _ = setFrameIfNeeded(landmarkRailView, to: railFrame)
    }

    private func refreshLandmarkOverlays(pulse: Bool) {
        guard let store = landmarkStore else {
            landmarkRailView.isHidden = true
            newSinceOverlayView.isHidden = true
            return
        }
        landmarkRailView.update(store: store, pulse: pulse)
        newSinceOverlayView.update(
            store: store,
            cellHeight: surfaceView.cellSize.height,
            topInset: landmarkTopOverlayInset()
        )
    }

    private func handlePreferredScrollerStyleChange() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handlePreferredScrollerStyleChange()
            }
            return
        }

        // Retile just the scroll view so contentSize reflects the current
        // scrollbar mode without perturbing viewport origin or hosted view
        // geometry; the broader reconcile path caused visible content glitches.
        scrollView.tile()
        _ = synchronizeCoreSurface()
    }

    private func documentHeight() -> CGFloat {
        let contentHeight = scrollView.contentSize.height
        let cellHeight = surfaceView.cellSize.height
        if cellHeight > 0, let scrollbar = surfaceView.scrollbar {
            let documentGridHeight = CGFloat(scrollbar.total) * cellHeight
            let padding = contentHeight - (CGFloat(scrollbar.len) * cellHeight)
            return documentGridHeight + padding
        }
        return contentHeight
    }
}
