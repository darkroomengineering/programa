import AppKit
import Bonsplit
import ObjectiveC

extension Notification.Name {
    /// Posted by the terminal portal (object: NSWindow) after it repositions a
    /// hosted SwiftUI container — the chrome anchors inside move without their
    /// own frames changing.
    static let programaTerminalPortalDidMoveHostedContent =
        Notification.Name("programaTerminalPortalDidMoveHostedContent")
}

#if compiler(>=6.2)
@MainActor
@available(macOS 26.0, *)
final class WindowPaneChromePortalRegistry: NSObject, BonsplitPaneChromePortalBridge {
    private static var associationKey: UInt8 = 0

    static func bridge(for window: NSWindow) -> WindowPaneChromePortalRegistry {
        if let existing = objc_getAssociatedObject(window, &associationKey) as? WindowPaneChromePortalRegistry {
            existing.ensureInstalled()
            return existing
        }
        let bridge = WindowPaneChromePortalRegistry(window: window)
        objc_setAssociatedObject(window, &associationKey, bridge, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return bridge
    }

    let supportsNativePaneChrome = true

    private weak var window: NSWindow?
    private let hostView = PaneChromePortalHostView(frame: .zero)
    private var bars: [PaneID: NativePaneTabBarView] = [:]
    private var reusableBars: [NativePaneTabBarView] = []
    private static let maxReusableBars = 16
    private var descriptors: [PaneID: BonsplitPaneChromeDescriptor] = [:]
    private var observers: [NSObjectProtocol] = []
    private var anchorObservers: [PaneID: (anchor: NSView, tokens: [NSObjectProtocol])] = [:]
    private weak var cachedTerminalHost: WindowTerminalHostView?
    private var isTornDown = false
    private var lastCanSplit: Bool?
    private var reassertScheduled = false

    private init(window: NSWindow) {
        self.window = window
        super.init()
        hostView.translatesAutoresizingMaskIntoConstraints = false
        hostView.wantsLayer = true
        hostView.layer?.backgroundColor = NSColor.clear.cgColor
        applyTerminalAppearance()
        installObservers(window)
        ensureInstalled()
    }

    /// Pills float over terminal content, so their glass and labels must resolve
    /// contrast against the terminal background, not the window appearance —
    /// otherwise a light-mode window draws near-black labels on a dark terminal.
    private func applyTerminalAppearance() {
        let name: NSAppearance.Name =
            SidebarTerminalAppearance.colorScheme() == .dark ? .darkAqua : .aqua
        if hostView.appearance?.name != name {
            hostView.appearance = NSAppearance(named: name)
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for entry in anchorObservers.values {
            for token in entry.tokens { NotificationCenter.default.removeObserver(token) }
        }
    }

    func updatePaneChrome(_ descriptor: BonsplitPaneChromeDescriptor) {
        descriptors[descriptor.paneID] = descriptor
        if let anchor = descriptor.anchorView {
            observeAnchor(anchor, paneID: descriptor.paneID)
        }
        ensureInstalled()
#if DEBUG
        dlog(
            "paneChrome.update pane=\(descriptor.paneID.id.uuidString.prefix(5)) " +
            "tabs=\(descriptor.tabs.count) visible=\(descriptor.isVisible ? 1 : 0) " +
            "anchorWin=\(descriptor.anchorView?.window != nil ? 1 : 0) " +
            "hostSuper=\(hostView.superview != nil ? 1 : 0)"
        )
#endif
        let bar = bars[descriptor.paneID] ?? {
            let newBar = reusableBars.popLast() ?? NativePaneTabBarView(frame: .zero)
            if let lastCanSplit {
                newBar.setCanSplit(lastCanSplit)
            }
            bars[descriptor.paneID] = newBar
            if newBar.superview !== hostView {
                hostView.addSubview(newBar)
            }
            return newBar
        }()
        bar.update(descriptor)
        synchronize(descriptor.paneID)
        refreshSplitAvailability()
        scheduleSettledSynchronize()
    }

    /// Cap workspace splits at a 2x2-equivalent depth; deeper trees degenerate
    /// into slivers. Checked here (live pane count) rather than at publish time,
    /// where it goes stale when panes collapse without a republish. At the cap
    /// the split buttons stay visible but disabled so the affordance doesn't vanish.
    /// Counts registered panes, not visible ones: zoomed-away panes still
    /// exist, and the Workspace delegate vetoes splits on the same predicate.
    /// Anchors can move to another window (workspace drag-out); their stale
    /// descriptors must not count toward this window's panes.
    private func refreshSplitAvailability() {
        let paneCount = descriptors.values.filter { $0.anchorView?.window === window }.count
        let canSplit = paneCount < SplitPolicy.maxPanesPerWorkspace
        guard canSplit != lastCanSplit else { return }
        lastCanSplit = canSplit
        for bar in bars.values { bar.setCanSplit(canSplit) }
    }

    func removePaneChrome(for paneID: PaneID, anchorView: NSView) {
        let matches = descriptors[paneID]?.anchorView === anchorView
#if DEBUG
        dlog(
            "paneChrome.remove pane=\(paneID.id.uuidString.prefix(5)) " +
            "matches=\(matches ? 1 : 0) remaining=\(descriptors.count)"
        )
#endif
        guard matches else { return }
        descriptors.removeValue(forKey: paneID)
        if let bar = bars.removeValue(forKey: paneID) {
            bar.resetForPoolReuse()
            bar.removeFromSuperview()
            if reusableBars.count < Self.maxReusableBars {
                reusableBars.append(bar)
            }
        }
        if let entry = anchorObservers.removeValue(forKey: paneID) {
            for token in entry.tokens { NotificationCenter.default.removeObserver(token) }
        }
        refreshSplitAvailability()
        // Split-tree churn can register two anchor instances for one pane; the
        // dying instance publishes last and its dismantle lands here, deleting the
        // survivor's registration. Ask live anchors to reassert on the next turn —
        // scoped to this window so workspace churn (a storm of pane closes) does
        // not trigger app-wide republish storms.
        // Capture the window itself: posting with a nil object would be an
        // app-wide broadcast (the storm this scoping exists to prevent), and a
        // window that died before the post has no anchors left to reassert.
        if !reassertScheduled {
            reassertScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reassertScheduled = false
                guard let window = self.window else { return }
                NotificationCenter.default.post(
                    name: BonsplitPaneChromeAnchorNotifications.reassertRequest,
                    object: window
                )
            }
        }
    }

    private func installObservers(_ window: NSWindow) {
        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                // Live resize fires per frame; coalesce to one pass per runloop turn.
                MainActor.assumeIsolated { self?.scheduleSynchronizeAll() }
            })
        }
        observers.append(center.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? NSSplitView)?.window === self.window else { return }
                // Interactive divider drags fire per tick; coalesce like resize.
                self.scheduleSynchronizeAll()
            }
        })
        // Split collapses and divider animation move the anchor via its
        // ancestors — the anchor's own frame never changes, so resync whenever
        // an ancestor of any anchor resizes (coalesced). Ancestors are arbitrary
        // views, so this pair stays app-global with a cheap window gate; the
        // anchors' own geometry is tracked per-object in observeAnchor(_:paneID:).
        for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self,
                          !self.descriptors.isEmpty,
                          !(self.syncAllScheduled && self.window?.inLiveResize != true),
                          let view = note.object as? NSView,
                          !(view is NSClipView),
                          view.window === self.window else { return }
                    let ancestorOfAnchor = self.descriptors.values.contains {
                        guard let anchor = $0.anchorView, anchor !== view else { return false }
                        return anchor.isDescendant(of: view)
                    }
                    if ancestorOfAnchor { self.scheduleSynchronizeAll() }
                }
            })
        }
        observers.append(center.addObserver(
            forName: .programaTerminalPortalDidMoveHostedContent,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? NSWindow) === self.window else { return }
                self.scheduleSynchronizeAll()
            }
        })
        observers.append(center.addObserver(
            forName: .ghosttyDefaultBackgroundDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTerminalAppearance() }
        })
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.teardown() }
        })
#if DEBUG
        // Records each move of the window with its call site, so a tab drag that drags
        // the window along shows whether app code or AppKit moved it.
        observers.append(center.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let moved = note.object as? NSWindow else { return }
                let eventType = NSApp.currentEvent.map { String(describing: $0.type) } ?? "nil"
                // The first 8 frames are this closure and the notification thunks.
                let stack = Thread.callStackSymbols.dropFirst(8).prefix(10)
                    .map { $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).joined(separator: " ") }
                    .joined(separator: " | ")
                dlog("window.didMove win=\(moved.windowNumber) frame=\(NSStringFromRect(moved.frame)) isMovable=\(moved.isMovable ? 1 : 0) event=\(eventType) stack=\(stack)")
            }
        })
#endif
    }

    /// Tracks a single anchor's own frame/bounds/window-join notifications,
    /// object-scoped so app-wide view churn never reaches these handlers.
    private func observeAnchor(_ anchor: NSView, paneID: PaneID) {
        if let existing = anchorObservers[paneID] {
            if existing.anchor === anchor { return }
            for token in existing.tokens { NotificationCenter.default.removeObserver(token) }
        }
        let center = NotificationCenter.default
        var tokens: [NSObjectProtocol] = []
        for name in [
            NSView.frameDidChangeNotification,
            NSView.boundsDidChangeNotification,
            BonsplitPaneChromeAnchorNotifications.anchorDidMoveToWindow,
        ] {
            tokens.append(center.addObserver(forName: name, object: anchor, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // The anchor can join the window before the terminal host exists
                    // in the hierarchy; re-check installation before syncing.
                    self.ensureInstalled()
                    self.synchronize(paneID)
                }
            })
        }
        anchorObservers[paneID] = (anchor, tokens)
    }

    private func ensureInstalled() {
        guard !isTornDown, supportsNativePaneChrome, let window else { return }
        // Called from every descriptor update and geometry pass; a full-window
        // recursive search each time is the dominant cost, so cache the host and
        // re-find only when it leaves the window.
        // The terminal portal installs its host in the theme frame (the
        // contentView's superview), so the search must start there.
        let searchRoot = window.contentView?.superview ?? window.contentView
        let terminalHost: WindowTerminalHostView
        if let cached = cachedTerminalHost, cached.window === window {
            terminalHost = cached
        } else if let found = findTerminalHost(in: searchRoot) {
            cachedTerminalHost = found
            terminalHost = found
        } else {
#if DEBUG
            dlog("paneChrome.install.noTerminalHost win=\(window.windowNumber)")
#endif
            return
        }
        guard let container = terminalHost.superview else {
#if DEBUG
            dlog("paneChrome.install.noContainer win=\(window.windowNumber)")
#endif
            return
        }
#if DEBUG
        dlog(
            "paneChrome.install win=\(window.windowNumber) " +
            "termHost=\(ObjectIdentifier(terminalHost)) hidden=\(terminalHost.isHiddenOrHasHiddenAncestor ? 1 : 0) " +
            "termFrame=\(Int(terminalHost.frame.width))x\(Int(terminalHost.frame.height)) " +
            "already=\(hostView.superview === container ? 1 : 0)"
        )
#endif
        if hostView.superview !== container {
            hostView.removeFromSuperview()
            container.addSubview(hostView, positioned: .above, relativeTo: terminalHost)
            NSLayoutConstraint.activate([
                hostView.leadingAnchor.constraint(equalTo: terminalHost.leadingAnchor),
                hostView.trailingAnchor.constraint(equalTo: terminalHost.trailingAnchor),
                hostView.topAnchor.constraint(equalTo: terminalHost.topAnchor),
                hostView.bottomAnchor.constraint(equalTo: terminalHost.bottomAnchor),
            ])
            // A fresh install means earlier synchronize calls ran without a host
            // and hid their bars; bring them back now that geometry can resolve.
            container.layoutSubtreeIfNeeded()
            for paneID in descriptors.keys { synchronize(paneID) }
        } else if let portalIndex = container.subviews.firstIndex(of: hostView) {
            // Pane chrome must float above every content portal in this container —
            let topContentIndex = container.subviews.enumerated()
                .filter { $0.element is WindowTerminalHostView }
                .map(\.offset)
                .max()
            if let topContentIndex, portalIndex < topContentIndex {
                container.addSubview(hostView, positioned: .above, relativeTo: container.subviews[topContentIndex])
            }
        }
    }

    private func findTerminalHost(in root: NSView?) -> WindowTerminalHostView? {
        guard let root else { return nil }
        if let host = root as? WindowTerminalHostView { return host }
        for child in root.subviews {
            if let host = findTerminalHost(in: child) { return host }
        }
        return nil
    }

    private var syncAllScheduled = false
    private var settledSyncScheduled = false

    /// One extra geometry pass after churn settles: split/collapse animations keep
    /// moving anchors briefly after the last descriptor update or notification.
    private func scheduleSettledSynchronize() {
        guard !settledSyncScheduled else { return }
        settledSyncScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.settledSyncScheduled = false
#if DEBUG
            dlog("paneChrome.settledSync descriptors=\(self.descriptors.count)")
#endif
            self.synchronizeAll()
        }
    }

    /// Coalesces ancestor-resize storms (divider drags, collapse animations) into
    /// one geometry pass per runloop turn.
    private func scheduleSynchronizeAll() {
        // Live resize: a one-turn lag reads as chrome smearing behind the
        // window edge — sync immediately (same trade the terminal portal makes).
        if window?.inLiveResize == true {
            synchronizeAll()
            return
        }
        guard !syncAllScheduled else { return }
        syncAllScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncAllScheduled = false
            self.synchronizeAll()
        }
    }

    private func synchronizeAll() {
        guard !isTornDown else { return }
        ensureInstalled()
        for paneID in descriptors.keys { synchronize(paneID) }
        refreshSplitAvailability()
    }

    private func synchronize(_ paneID: PaneID) {
        guard let descriptor = descriptors[paneID],
              let anchor = descriptor.anchorView,
              anchor.window === window,
              let bar = bars[paneID],
              !anchor.isHidden,
              descriptor.isVisible else {
#if DEBUG
            let descriptor = descriptors[paneID]
            let anchor = descriptor?.anchorView
            dlog(
                "paneChrome.sync.hide pane=\(paneID.id.uuidString.prefix(5)) " +
                "hasDesc=\(descriptor != nil ? 1 : 0) hasAnchor=\(anchor != nil ? 1 : 0) " +
                "anchorWinMatch=\(anchor?.window === window ? 1 : 0) " +
                "hasBar=\(bars[paneID] != nil ? 1 : 0) " +
                "anchorHidden=\(anchor?.isHidden == true ? 1 : 0) " +
                "descVisible=\(descriptor?.isVisible == true ? 1 : 0)"
            )
#endif
            bars[paneID]?.isHidden = true
            return
        }
        let windowRect = anchor.convert(anchor.bounds, to: nil)
        guard windowRect.width > 1, windowRect.height > 1 else {
#if DEBUG
            dlog("paneChrome.sync.zeroRect pane=\(paneID.id.uuidString.prefix(5)) rect=\(windowRect)")
#endif
            bar.isHidden = true
            return
        }
        bar.frame = hostView.convert(windowRect, from: nil)
        bar.isHidden = false
#if DEBUG
        dlog(
            "paneChrome.sync.show pane=\(paneID.id.uuidString.prefix(5)) " +
            "barFrame=\(bar.frame) hostFrame=\(hostView.frame) " +
            "hostHidden=\(hostView.isHiddenOrHasHiddenAncestor ? 1 : 0)"
        )
#endif
    }

    private func teardown() {
        isTornDown = true
        descriptors.removeAll()
        for entry in anchorObservers.values {
            for token in entry.tokens { NotificationCenter.default.removeObserver(token) }
        }
        anchorObservers.removeAll()
        cachedTerminalHost = nil
        lastCanSplit = nil
        reassertScheduled = false
        bars.values.forEach { $0.removeFromSuperview() }
        bars.removeAll()
        reusableBars.forEach { $0.removeFromSuperview() }
        reusableBars.removeAll()
        hostView.removeFromSuperview()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    func nativeGlassViewsForTesting() -> [NSGlassEffectView] {
        func descendants(_ root: NSView) -> [NSView] {
            root.subviews.flatMap { [$0] + descendants($0) }
        }
        return descendants(hostView).compactMap { $0 as? NSGlassEffectView }
    }

    var hostViewForTesting: NSView { hostView }

    func nativeTabFramesForTesting(in paneID: PaneID) -> [NSRect] {
        bars[paneID]?.layoutSubtreeIfNeeded()
        return bars[paneID]?.tabFramesForTesting ?? []
    }

    func nativeVisibleTabRectForTesting(in paneID: PaneID) -> NSRect {
        bars[paneID]?.layoutSubtreeIfNeeded()
        return bars[paneID]?.visibleDocumentRectForTesting ?? .zero
    }

    func nativeTabDocumentWidthForTesting(in paneID: PaneID) -> CGFloat {
        bars[paneID]?.layoutSubtreeIfNeeded()
        return bars[paneID]?.documentWidthForTesting ?? 0
    }

    func nativeTabInsertionIndexForTesting(in paneID: PaneID, documentX: CGFloat) -> Int? {
        bars[paneID]?.validatedDropIndex(atDocumentX: documentX)
    }

    func performNativeTabDropForTesting(in paneID: PaneID, requestedIndex: Int) -> Bool {
        bars[paneID]?.performDrop(at: requestedIndex) ?? false
    }
}

private final class PaneChromePortalHostView: NSView {
    override var isOpaque: Bool { false }
    // The host spans the whole window, titlebar band included. A non-opaque view
    // defaults to letting the window server start a window drag on mouseDown, which in
    // minimal mode dragged the window along with every tab drag; the tab bar's own
    // background starts deliberate window drags with performDrag instead.
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        // `point` arrives in the superview's coordinate space; NSView.hitTest on a
        // child also expects the child's superview (self) space. Convert once here,
        // never per-child, or every hit lands offset by the child's origin.
        let local = convert(point, from: superview)
        for child in subviews.reversed() where !child.isHidden && child.frame.contains(local) {
            if let hit = child.hitTest(local) { return hit }
        }
        return nil
    }
}

@MainActor
@available(macOS 26.0, *)
class PaneChromeDragBackgroundView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window, !isWindowDragSuppressed(window: window) else { return }
        if event.clickCount >= 2 {
            performStandardTitlebarDoubleClick(window: window)
        } else {
            withTemporaryWindowMovableEnabled(window: window) {
                window.performDrag(with: event)
            }
        }
    }
}

enum NativePaneTabInsertionPolicy {
    static func insertionIndex(atX x: CGFloat, tabFrames: [NSRect]) -> Int {
        tabFrames.firstIndex(where: { x < $0.midX }) ?? tabFrames.count
    }

    static func indicatorFrame(at index: Int, tabFrames: [NSRect], in bounds: NSRect) -> NSRect? {
        guard index >= 0, index <= tabFrames.count, bounds.width >= 2, bounds.height > 0 else {
            return nil
        }
        let insertionX: CGFloat
        if tabFrames.isEmpty {
            insertionX = bounds.minX
        } else if index == 0 {
            insertionX = tabFrames[0].minX
        } else if index == tabFrames.count {
            insertionX = tabFrames[tabFrames.count - 1].maxX
        } else {
            insertionX = (tabFrames[index - 1].maxX + tabFrames[index].minX) / 2
        }
        let originX = min(max(insertionX - 1, bounds.minX), bounds.maxX - 2)
        return NSRect(
            x: originX,
            y: bounds.minY + 4,
            width: 2,
            height: max(0, bounds.height - 8)
        )
    }
}

/// Horizontal tab strip that also scrolls sideways from a plain mouse wheel.
/// A transparent layer over a tab pill's glass. NSGlassEffectView wraps its content in a
/// private view that still reports mouseDownCanMoveWindow = true, so this layer covers
/// the pill's area with a view that does not. The pill's hitTest already routes pointer
/// events to its control, so the shield itself is never the hit view.
private final class TabPillWindowDragShield: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Keeps a window from moving while the pointer is over a tab pill. The window server
/// decides at mouseDown whether a press in the titlebar band drags the window, before
/// the app sees the event, so isMovable has to be off before the press. Pills share a
/// per-window count: the first hold saves isMovable and clears it, the last release
/// restores it, so moving between adjacent pills never restores it early.
@MainActor
private enum TabPillWindowMoveHold {
    private final class State {
        var count = 0
        var wasMovable = true
    }

    private static var stateKey: UInt8 = 0

    static func acquire(_ window: NSWindow) {
        let state: State
        if let existing = objc_getAssociatedObject(window, &stateKey) as? State {
            state = existing
        } else {
            state = State()
            objc_setAssociatedObject(window, &stateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        if state.count == 0 {
            state.wasMovable = window.isMovable
            window.isMovable = false
        }
        state.count += 1
    }

    static func release(_ window: NSWindow) {
        guard let state = objc_getAssociatedObject(window, &stateKey) as? State, state.count > 0 else { return }
        state.count -= 1
        if state.count == 0 {
            window.isMovable = state.wasMovable
        }
    }
}

/// The views below opt out of window dragging for the same reason as
/// PaneChromePortalHostView: they sit in the titlebar band in minimal mode.
private final class TabStripClipView: NSClipView {
    override var mouseDownCanMoveWindow: Bool { false }
}

@available(macOS 26.0, *)
private final class PaneChromeGlassEffectView: NSGlassEffectView {
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class TabPillImageView: NSImageView {
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class TabPillLabel: NSTextField {
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class TabPillCloseButton: NSButton {
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class TabStripScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView = TabStripClipView(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func scrollWheel(with event: NSEvent) {
        // A mouse wheel reports a vertical delta with no gesture phase; trackpads and
        // Magic Mouse report phases (and horizontal deltas) and keep native handling.
        guard event.phase.isEmpty, event.momentumPhase.isEmpty,
              event.scrollingDeltaX == 0, event.scrollingDeltaY != 0,
              let documentView else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY
            : event.scrollingDeltaY * horizontalLineScroll
        let clip = contentView
        let maxX = max(0, documentView.frame.width - clip.bounds.width)
        let x = min(max(0, clip.bounds.origin.x - delta), maxX)
        clip.scroll(to: NSPoint(x: x, y: 0))
        reflectScrolledClipView(clip)
    }
}

@MainActor
@available(macOS 26.0, *)
private final class NativePaneTabBarView: PaneChromeDragBackgroundView {
    private static let tabTransferPasteboardType =
        NSPasteboard.PasteboardType("com.splittabbar.tabtransfer")
    private static let edgeFadeWidth: CGFloat = 24
    private let scrollView = TabStripScrollView(frame: .zero)
    private let edgeFadeMask = CAGradientLayer()
    // Unflipped on purpose: a flipped document view mirrors the glass pills'
    // built-in shadow upward (layer geometry flip flips shadowOffset). Layout
    // doesn't care — every child spans the full row height at y = 0.
    private let documentView = PaneChromeDragBackgroundView(frame: .zero)
    private var pillViews: [TabID: NativeGlassTabPillView] = [:]
    private var descriptor: BonsplitPaneChromeDescriptor?
    private let dropIndicator: NSView = {
        let view = NSView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        view.layer?.cornerRadius = 1
        view.setAccessibilityRole(.image)
        view.setAccessibilityIdentifier("paneTabBar.dropIndicator")
        view.setAccessibilityLabel(String(localized: "tabBar.dropIndicator", defaultValue: "Tab insertion point"))
        view.isHidden = true
        return view
    }()
    private var dropIndicatorIndex: Int?
    /// Selected tab that still has to be scrolled into view once layout knows its frame.
    private var pendingRevealTabID: TabID?
    private var lastSelectedTabID: TabID?
    /// Safari-style "+" right after the last pill. It sits outside the scroll
    /// view so it stays reachable when the tabs overflow.
    private let newTabButton = PaneHeaderControlButton(
        symbol: "plus",
        label: String(localized: "tabBar.newTab", defaultValue: "New Tab")
    )
    /// Lists every tab of the pane; shown only while the tabs overflow the strip.
    private let overflowButton = PaneHeaderControlButton(
        symbol: "chevron.down",
        label: String(localized: "tabBar.showAllTabs", defaultValue: "Show All Tabs")
    )
    private static let accessoryGap: CGFloat = 4
    /// Quiet per-pane controls at the strip's trailing edge, outside the scroll view.
    private let controls = PaneHeaderControlsView(frame: .zero)
    /// A pane with one tab drops the pill and reads as a plain card header.
    private var isHeaderMode: Bool { descriptor?.tabs.count == 1 }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        scrollView.drawsBackground = false
        // The portal lives in a full-size-content window; the automatic titlebar
        // content inset would scroll the 28pt row completely out of the clip band.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .automatic
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = documentView
        scrollView.wantsLayer = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        edgeFadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        edgeFadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        addSubview(scrollView)
        documentView.addSubview(dropIndicator, positioned: .above, relativeTo: nil)
        registerForDraggedTypes([Self.tabTransferPasteboardType])
        overflowButton.isHidden = true
        overflowButton.handler = { [weak self] in self?.showOverflowMenu() }
        addSubview(newTabButton)
        addSubview(overflowButton)
        addSubview(controls)
    }

    func setCanSplit(_ canSplit: Bool) { controls.setCanSplit(canSplit) }

    func resetForPoolReuse() {
        descriptor = nil
        lastSelectedTabID = nil
        pendingRevealTabID = nil
        clearDropIndicator()
        for pill in pillViews.values { pill.removeFromSuperview() }
        pillViews.removeAll(keepingCapacity: true)
        isHidden = true
    }

    private func showOverflowMenu() {
        guard let descriptor else { return }
        let menu = NSMenu()
        for tab in descriptor.tabs {
            let item = NSMenuItem(title: tab.title, action: #selector(overflowItemSelected(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = tab.id
            item.state = tab.isSelected ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(
            positioning: nil,
            at: NSPoint(
                x: 0,
                y: overflowButton.isFlipped ? overflowButton.bounds.maxY + 4 : overflowButton.bounds.minY - 4
            ),
            in: overflowButton
        )
    }

    @objc private func overflowItemSelected(_ sender: NSMenuItem) {
        guard let tabID = sender.representedObject as? TabID else { return }
        descriptor?.onSelect(tabID)
    }

    @objc private func clipBoundsDidChange(_ note: Notification) { updateEdgeFades() }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        // Chrome spacing grid: 4pt base, edges on 8.
        let edge: CGFloat = 8
        controls.availableWidth = max(0, bounds.width - 2 * edge)
        let controlsWidth = controls.preferredWidth
        let controlsHeight = PaneHeaderControlsView.buttonSize
        let controlsVerticalInset = max(0, ((bounds.height - controlsHeight) / 2).rounded())
        controls.frame = NSRect(
            x: bounds.maxX - edge - controlsWidth,
            y: controlsVerticalInset,
            width: controlsWidth,
            height: controlsHeight
        )
        let scrollVerticalInset = max(0, ((bounds.height - ChromeScale.minimumHitTarget) / 2).rounded())
        var scrollFrame = bounds.insetBy(dx: edge, dy: scrollVerticalInset)
        let reserved = controlsWidth > 0 ? controlsWidth + edge : 0
        scrollFrame.size.width = max(0, scrollFrame.width - reserved)
        layoutStripAccessories(in: &scrollFrame)
        scrollView.frame = scrollFrame
        layoutPills()
        // Early zero-sized layout passes can leave the clip view scrolled to a
        // negative vertical origin, which parks the whole tab row outside the
        // visible band. The row never scrolls vertically, so pin y to 0.
        let clipOrigin = scrollView.contentView.bounds.origin
        if clipOrigin.y != 0 {
            scrollView.contentView.setBoundsOrigin(NSPoint(x: clipOrigin.x, y: 0))
        }
    }

    func update(_ descriptor: BonsplitPaneChromeDescriptor) {
        self.descriptor = descriptor
        let valid = Set(descriptor.tabs.map(\.id))
        let staleIDs = pillViews.keys.filter { !valid.contains($0) }
        for id in staleIDs {
            pillViews.removeValue(forKey: id)?.removeFromSuperview()
        }
        let headerMode = isHeaderMode
        for tab in descriptor.tabs {
            let pill = pillViews[tab.id] ?? {
                let view = NativeGlassTabPillView(frame: .zero)
                pillViews[tab.id] = view
                documentView.addSubview(view)
                return view
            }()
            pill.setHeaderMode(headerMode)
            pill.update(
                tab,
                select: { [weak descriptor] in descriptor?.onSelect(tab.id) },
                close: { [weak descriptor] in descriptor?.onClose(tab.id) },
                context: { [weak descriptor] action in descriptor?.onContextAction(tab.id, action) },
                applyTabColor: { [weak descriptor] hex in descriptor?.onApplyTabColor(tab.id, hex) },
                dragData: { [weak descriptor] in descriptor?.dragPasteboardData(tab.id) },
                dragState: { [weak descriptor] active in descriptor?.onDragStateChanged(tab.id, active) }
            )
        }
        newTabButton.handler = { [weak descriptor] in descriptor?.onNewTab() }
        newTabButton.isHidden = headerMode
        controls.update(descriptor, showsNewTab: headerMode)
        let selectedTabID = descriptor.tabs.first(where: \.isSelected)?.id
        if selectedTabID != lastSelectedTabID {
            lastSelectedTabID = selectedTabID
            pendingRevealTabID = selectedTabID
        }
        if let dropIndicatorIndex,
           descriptor.validatedDropIndex(dropIndicatorIndex) == nil {
            clearDropIndicator()
        }
        // Title changes arrive outside AppKit's layout cadence; needsLayout
        // reruns layoutPills() in the next pass (widths track intrinsic size).
        needsLayout = true
    }

    private static let pillGap: CGFloat = 8

    private var orderedPills: [NativeGlassTabPillView] {
        descriptor?.tabs.compactMap { pillViews[$0.id] } ?? []
    }

    /// Pills keep a width that fits their title; a row wider than the strip
    /// scrolls instead of squeezing every title down to a clipped glyph.
    private func tabPillWidths() -> [CGFloat] {
        orderedPills.map { min(220, max(78, $0.preferredWidth)) }
    }

    /// Places the pinned "+" and, when the pills overflow, the tab-list
    /// chevron after the strip, and narrows `stripFrame` to the room left.
    /// Overflow is judged once, against the width left after the "+" only,
    /// so showing the chevron can never flip the decision back.
    private func layoutStripAccessories(in stripFrame: inout NSRect) {
        guard let descriptor, !isHeaderMode else {
            overflowButton.isHidden = true
            return
        }
        let size = PaneHeaderControlsView.buttonSize
        let gap = Self.accessoryGap
        let widths = tabPillWidths()
        let contentWidth = max(0, descriptor.leadingInset)
            + widths.reduce(0, +)
            + Self.pillGap * CGFloat(max(0, widths.count - 1))
        // In a pane too narrow for them, the "+" and then the chevron drop out
        // rather than spill over the trailing pane controls.
        let slot = size + gap
        let showsPlus = stripFrame.width >= slot
        let roomWithPlus = showsPlus ? stripFrame.width - slot : stripFrame.width
        let overflows = contentWidth > roomWithPlus + 0.5
        let showsChevron = overflows && roomWithPlus >= slot
        newTabButton.isHidden = !showsPlus
        overflowButton.isHidden = !showsChevron
        stripFrame.size.width = overflows
            ? (showsChevron ? roomWithPlus - slot : roomWithPlus)
            : contentWidth
        let y = (stripFrame.midY - size / 2).rounded()
        var x = stripFrame.maxX + gap
        if showsPlus {
            newTabButton.frame = NSRect(x: x, y: y, width: size, height: size)
            x += slot
        }
        if showsChevron {
            overflowButton.frame = NSRect(x: x, y: y, width: size, height: size)
        }
    }

    private func layoutPills() {
        guard let descriptor else { return }
        let gap = Self.pillGap
        let leadingInset = max(0, descriptor.leadingInset)
        let height = max(28, scrollView.contentSize.height)
        let pills = orderedPills

        // A header title truncates at the strip's edge.
        let headerWidth = max(0, scrollView.contentSize.width - leadingInset)
        let widths = isHeaderMode
            ? pills.map { min(headerWidth, $0.preferredWidth) }
            : tabPillWidths()

        var x = leadingInset
        for (pill, width) in zip(pills, widths) {
            pill.frame = NSRect(x: x, y: 0, width: width, height: height)
            pill.layoutSubtreeIfNeeded()
            x += width + gap
        }
        let contentEnd = pills.isEmpty ? x : x - gap
        documentView.frame = NSRect(x: 0, y: 0, width: max(contentEnd, scrollView.contentSize.width), height: height)
        constrainClipOrigin()
        revealPendingTab()
        updateEdgeFades()
        if let dropIndicatorIndex {
            positionDropIndicator(at: dropIndicatorIndex)
        }
        for pill in pills { pill.pillFrameDidSettle() }
    }

    /// Centers the newly selected tab in the strip, like the SwiftUI strip's
    /// `scrollTo(anchor: .center)`. Runs once per selection change so manual scrolling
    /// is never undone by a later layout pass.
    private func revealPendingTab() {
        guard let tabID = pendingRevealTabID else { return }
        let clip = scrollView.contentView
        // Early layout passes run before the strip has a size; keep the request pending.
        guard clip.bounds.width > 0, let pill = pillViews[tabID], pill.frame.width > 0 else { return }
        pendingRevealTabID = nil
        let maxX = max(0, documentView.frame.width - clip.bounds.width)
        let targetX = min(max(0, pill.frame.midX - clip.bounds.width / 2), maxX)
        clip.scroll(to: NSPoint(x: targetX, y: 0))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Closing tabs shrinks the document under a scrolled clip view; pull the
    /// origin back inside the new bounds.
    private func constrainClipOrigin() {
        let clip = scrollView.contentView
        let constrained = clip.constrainBoundsRect(clip.bounds).origin
        guard constrained.x != clip.bounds.origin.x else { return }
        clip.setBoundsOrigin(NSPoint(x: constrained.x, y: 0))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Fades the edge that has hidden tabs. The mask exists only while the row
    /// overflows so a row that fits renders unmasked.
    private func updateEdgeFades() {
        let bounds = scrollView.contentView.bounds
        let hasLeading = bounds.minX > 0.5
        let hasTrailing = bounds.maxX < documentView.frame.width - 0.5
        let width = scrollView.bounds.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard hasLeading || hasTrailing, width > Self.edgeFadeWidth * 2 else {
            scrollView.layer?.mask = nil
            return
        }
        let fraction = Self.edgeFadeWidth / width
        let opaque = NSColor.black.cgColor
        let clear = NSColor.clear.cgColor
        edgeFadeMask.frame = scrollView.bounds
        edgeFadeMask.colors = [hasLeading ? clear : opaque, opaque, opaque, hasTrailing ? clear : opaque]
        edgeFadeMask.locations = [0, fraction, 1 - fraction, 1].map { NSNumber(value: Double($0)) }
        scrollView.layer?.mask = edgeFadeMask
    }

    fileprivate var visibleDocumentRectForTesting: NSRect { scrollView.contentView.bounds }

    fileprivate var documentWidthForTesting: CGFloat { documentView.frame.width }

    fileprivate var tabFramesForTesting: [NSRect] {
        guard let descriptor else { return [] }
        return descriptor.tabs.compactMap { pillViews[$0.id]?.frame }
    }

    fileprivate func validatedDropIndex(atDocumentX x: CGFloat) -> Int? {
        guard let descriptor else { return nil }
        let requested = NativePaneTabInsertionPolicy.insertionIndex(
            atX: x,
            tabFrames: tabFramesForTesting
        )
        return descriptor.validatedDropIndex(requested)
    }

    fileprivate func performDrop(at requestedIndex: Int) -> Bool {
        guard let descriptor,
              let targetIndex = descriptor.validatedDropIndex(requestedIndex) else { return false }
        return descriptor.onDropTab(targetIndex)
    }

    private func validatedDropIndex(for sender: NSDraggingInfo) -> Int? {
        guard sender.draggingSource is NativeTabPillControl,
              sender.draggingPasteboard.types?.contains(Self.tabTransferPasteboardType) == true else {
            return nil
        }
        let point = documentView.convert(sender.draggingLocation, from: nil)
        return validatedDropIndex(atDocumentX: point.x)
    }

    private func updateDropIndicator(for sender: NSDraggingInfo) -> NSDragOperation {
        guard let index = validatedDropIndex(for: sender) else {
            clearDropIndicator()
            return []
        }
        dropIndicatorIndex = index
        positionDropIndicator(at: index)
        return .move
    }

    private func positionDropIndicator(at index: Int) {
        let frames = tabFramesForTesting
        guard let frame = NativePaneTabInsertionPolicy.indicatorFrame(
            at: index,
            tabFrames: frames,
            in: documentView.bounds
        ) else {
            clearDropIndicator()
            return
        }
        dropIndicator.frame = frame
        documentView.addSubview(dropIndicator, positioned: .above, relativeTo: nil)
        if dropIndicator.isHidden {
            dropIndicator.isHidden = false
            dropIndicator.setAccessibilityElement(true)
        }
    }

    private func clearDropIndicator() {
        dropIndicatorIndex = nil
        guard !dropIndicator.isHidden else { return }
        dropIndicator.setAccessibilityElement(false)
        dropIndicator.isHidden = true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
#if DEBUG
        logDropTarget("draggingEntered", sender)
#endif
        return updateDropIndicator(for: sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
#if DEBUG
        logDropTarget("draggingUpdated", sender)
#endif
        return updateDropIndicator(for: sender)
    }

#if DEBUG
    private func logDropTarget(_ phase: String, _ sender: NSDraggingInfo) {
        let location = convert(sender.draggingLocation, from: nil)
        let index = validatedDropIndex(for: sender).map { String($0) } ?? "nil"
        let windowFrame = window.map { NSStringFromRect($0.frame) } ?? "nil"
        let movable = window?.isMovable == true ? 1 : 0
        dlog("paneChrome.tabBar.\(phase) location=\(NSStringFromPoint(location)) dropIndex=\(index) windowFrame=\(windowFrame) isMovable=\(movable)")
    }
#endif

    override func draggingExited(_ sender: NSDraggingInfo?) {
        clearDropIndicator()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        validatedDropIndex(for: sender) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { clearDropIndicator() }
        guard let index = validatedDropIndex(for: sender), let descriptor else { return false }
        return descriptor.onDropTab(index)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        clearDropIndicator()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        clearDropIndicator()
    }
}

/// Quiet trailing controls for one pane's header: new tab (single-tab panes),
/// split right, split down, zoom and close. Each acts on its own pane, so
/// every pane carries a copy instead of one workspace-level cluster.
@MainActor
@available(macOS 26.0, *)
private final class PaneHeaderControlsView: NSView {
    static let buttonSize: CGFloat = 24
    private static let spacing: CGFloat = 2
    private static let horizontalPadding: CGFloat = 4

    private let glass = PaneChromeGlassEffectView(frame: .zero)
    private let contentContainer = NSView(frame: .zero)

    private let openReviewButton = PaneHeaderControlButton(
        symbol: "plus.forwardslash.minus",
        label: String(localized: "tabBar.openReview", defaultValue: "Open Review")
    )
    private let newTabButton = PaneHeaderControlButton(
        symbol: "plus",
        label: String(localized: "tabBar.newTab", defaultValue: "New Tab")
    )
    private let splitRightButton = PaneHeaderControlButton(
        symbol: "square.split.2x1",
        label: String(localized: "tabBar.splitRight", defaultValue: "Split Right")
    )
    private let splitDownButton = PaneHeaderControlButton(
        symbol: "square.split.1x2",
        label: String(localized: "tabBar.splitDown", defaultValue: "Split Down")
    )
    private let zoomButton = PaneHeaderControlButton(
        symbol: "arrow.up.left.and.arrow.down.right",
        label: String(localized: "tabBar.zoomPane", defaultValue: "Zoom Pane")
    )
    private let closeButton = PaneHeaderControlButton(
        symbol: "xmark",
        label: String(localized: "tabBar.closeTab", defaultValue: "Close Tab")
    )
    private var buttons: [PaneHeaderControlButton] {
        [openReviewButton, newTabButton, splitRightButton, splitDownButton, zoomButton, closeButton]
    }
    private var canSplit = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        #if compiler(>=6.2)
        glass.style = .regular
        glass.cornerRadius = Self.buttonSize / 2
        glass.contentView = contentContainer
        #endif
        addSubview(glass)
        for button in buttons { contentContainer.addSubview(button) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The width the header can give the row. A pane may be narrower than all
    /// five controls, so the least essential ones drop out until the row fits.
    var availableWidth: CGFloat = .greatestFiniteMagnitude {
        didSet { if oldValue != availableWidth { needsLayout = true } }
    }

    var preferredWidth: CGFloat { Self.width(of: fittedButtons().count) }

    private static func width(of count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        let padding: CGFloat = count == 1 ? 0 : horizontalPadding * 2
        return padding + CGFloat(count) * buttonSize + CGFloat(count - 1) * spacing
    }

    private func fittedButtons() -> [PaneHeaderControlButton] {
        var fitted = buttons.filter(\.isWanted)
        for dropped in [splitDownButton, splitRightButton, newTabButton, openReviewButton, zoomButton]
        where Self.width(of: fitted.count) > availableWidth {
            fitted.removeAll { $0 === dropped }
        }
        return fitted
    }

    func update(_ descriptor: BonsplitPaneChromeDescriptor, showsNewTab: Bool) {
        let selectedTab = descriptor.tabs.first(where: \.isSelected) ?? descriptor.tabs.first
        newTabButton.isWanted = showsNewTab
        openReviewButton.isWanted = descriptor.showsOpenReview
        openReviewButton.handler = { [weak descriptor] in descriptor?.onOpenReview() }
        newTabButton.handler = { [weak descriptor] in descriptor?.onNewTab() }

        splitRightButton.isWanted = descriptor.showsSplitButtons
        splitDownButton.isWanted = descriptor.showsSplitButtons
        splitRightButton.handler = { [weak descriptor] in descriptor?.onSplitRight() }
        splitDownButton.handler = { [weak descriptor] in descriptor?.onSplitDown() }
        applySplitAvailability()

        // Same path as the tab context menu's Zoom Pane / Exit Zoom item.
        zoomButton.setSymbol(
            descriptor.isZoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            label: descriptor.isZoomed
                ? String(localized: "tabBar.exitZoom", defaultValue: "Exit Zoom")
                : String(localized: "tabBar.zoomPane", defaultValue: "Zoom Pane")
        )
        zoomButton.setAvailable(descriptor.canZoom && selectedTab != nil)
        let zoomTabID = selectedTab?.id
        zoomButton.handler = { [weak descriptor] in
            guard let zoomTabID else { return }
            descriptor?.onContextAction(zoomTabID, .toggleZoom)
        }

        // A pinned tab refuses close (the pill hides its xmark); dim instead of hiding.
        closeButton.setAvailable(selectedTab.map { !$0.isPinned } ?? false)
        let closeTabID = selectedTab?.id
        closeButton.handler = { [weak descriptor] in
            guard let closeTabID else { return }
            descriptor?.onClose(closeTabID)
        }
        needsLayout = true
    }

    func setCanSplit(_ canSplit: Bool) {
        guard canSplit != self.canSplit else { return }
        self.canSplit = canSplit
        applySplitAvailability()
    }

    private func applySplitAvailability() {
        let limitTooltip = String(localized: "tabBar.splitLimitReached", defaultValue: "Split limit reached")
        splitRightButton.setAvailable(canSplit, unavailableTooltip: limitTooltip)
        splitDownButton.setAvailable(canSplit, unavailableTooltip: limitTooltip)
    }

    override func layout() {
        super.layout()
        let fitted = fittedButtons()
        glass.isHidden = fitted.isEmpty
        glass.frame = bounds
        contentContainer.frame = bounds
        let leadingPadding: CGFloat = fitted.count <= 1 ? 0 : Self.horizontalPadding
        var x: CGFloat = leadingPadding
        for button in buttons { button.isHidden = !fitted.contains { $0 === button } }
        for button in fitted {
            button.frame = NSRect(x: x, y: 0, width: Self.buttonSize, height: Self.buttonSize)
            x += Self.buttonSize + Self.spacing
        }
    }
}

/// A borderless glyph button whose hover fill appears and disappears with no
/// fade. Unavailable actions dim in place rather than vanish.
@MainActor
@available(macOS 26.0, *)
private final class PaneHeaderControlButton: NSButton {
    var handler: (() -> Void)?
    /// Whether the pane offers this action; the row may still drop it when narrow.
    var isWanted = true
    private var label: String
    private var unavailableTooltip: String?
    private var isHovered = false {
        didSet { if oldValue != isHovered { applyHoverFill() } }
    }

    init(symbol: String, label: String) {
        self.label = label
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        contentTintColor = .labelColor
        wantsLayer = true
        layer?.cornerRadius = PaneHeaderControlsView.buttonSize / 2
        target = self
        action = #selector(pressed)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        ))
        setSymbol(symbol, label: label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSymbol(_ symbol: String, label: String) {
        self.label = label
        let configuration = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium, scale: .medium)
        let base = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image = base?.withSymbolConfiguration(configuration) ?? base
        setAccessibilityLabel(label)
        toolTip = isEnabled ? label : (unavailableTooltip ?? label)
    }

    func setAvailable(_ available: Bool, unavailableTooltip: String? = nil) {
        self.unavailableTooltip = unavailableTooltip
        isEnabled = available
        contentTintColor = available ? .labelColor : .tertiaryLabelColor
        alphaValue = available ? 1 : 0.45
        toolTip = available ? label : (unavailableTooltip ?? label)
        if !available { isHovered = false }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) {
        isHovered = isEnabled
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    /// A button hidden or moved out from under the pointer gets no exit event.
    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isHovered = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyHoverFill()
    }

    private func applyHoverFill() {
        // Backing-layer property changes can pick up an implicit fade; hover is instant.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = isHovered
            ? WindowGlassEffect.surfaceLiftTint(for: effectiveAppearance, hover: true).cgColor
            : nil
        CATransaction.commit()
    }

    @objc private func pressed() { handler?() }
}

@MainActor
@available(macOS 26.0, *)
private final class NativeGlassTabPillView: NSView, NSDraggingSource {
    private let glass = PaneChromeGlassEffectView(frame: .zero)
    private let control = NativeTabPillControl(frame: .zero)
    private let windowDragShield = TabPillWindowDragShield(frame: .zero)

    // In minimal mode the pills sit in the titlebar band, where a press on a view that
    // can move the window lets the window server drag the window instead of the tab.
    override var mouseDownCanMoveWindow: Bool { false }

    var preferredWidth: CGFloat { control.preferredWidth }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        #if compiler(>=6.2)
        glass.style = .regular
        glass.cornerRadius = WindowGlassEffect.controlCornerRadius
        glass.contentView = control
        #endif
        addSubview(glass)
        addSubview(windowDragShield)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        glass.frame = bounds
        control.frame = bounds
        windowDragShield.frame = bounds
    }

    private var isHeader = false

    /// Header mode drops the glass surface: the control moves out of the glass
    /// and draws as a plain icon + title, keeping its select, drag and menu behavior.
    func setHeaderMode(_ header: Bool) {
        guard header != isHeader else { return }
        isHeader = header
        #if compiler(>=6.2)
        if header {
            glass.contentView = nil
            glass.isHidden = true
            addSubview(control)
        } else {
            control.removeFromSuperview()
            glass.contentView = control
            glass.isHidden = false
        }
        #endif
        control.isHeader = header
        applySurfaceState()
        needsLayout = true
    }

    /// NSGlassEffectView's internal hierarchy does not reliably hit-test through
    /// to the reparented contentView; route pointer events to the control directly.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        // The control shares the pill's geometry, so the pill-local point is
        // valid in the control's superview space as well.
        return control.hitTest(local) ?? control
    }

    func update(
        _ tab: BonsplitPaneChromeTabDescriptor,
        select: @escaping () -> Void,
        close: @escaping () -> Void,
        context: @escaping (TabContextAction) -> Void,
        applyTabColor: @escaping (String) -> Void,
        dragData: @escaping () -> Data?,
        dragState: @escaping (Bool) -> Void
    ) {
        control.update(
            tab, select: select, close: close, context: context,
            applyTabColor: applyTabColor, dragData: dragData, dragState: dragState
        )
        isSelected = tab.isSelected
        customTint = tab.customColorHex.flatMap { NSColor(hex: $0) }
        control.onHoverChanged = { [weak self] hovering in
            self?.isHovered = hovering
            self?.applySurfaceState()
        }
        applySurfaceState()
    }

    func pillFrameDidSettle() { control.pillFrameDidSettle() }

    private var isSelected = false
    private var isHovered = false
    /// User-chosen tab color; when set it replaces the neutral surface tone.
    private var customTint: NSColor?

    /// Maps-style states: the selected pill reads as a solid lit surface,
    /// hover lifts a quiet pill slightly, unselected pills stay quiet glass.
    /// Accent fills fight the native material; tint with the text primary.
    private func applySurfaceState() {
        #if compiler(>=6.2)
        // One shared surface tone across the strip: selected pills share it;
        // quiet pills stay untinted. labelColor@0.12
        // is a white lift in dark mode, but the same alpha in light mode is a
        // black wash that reads muddy/pressed — halve it there.
        if isHeader {
            glass.tintColor = nil
        } else if let customTint {
            // Same low-opacity wash as the SwiftUI tab bar (0.2), lifted a little
            // for hover/selected so those states stay distinguishable.
            let alpha: CGFloat = isSelected ? 0.4 : (isHovered ? 0.3 : 0.2)
            glass.tintColor = customTint.withAlphaComponent(alpha)
        } else if isSelected {
            glass.tintColor = WindowGlassEffect.surfaceLiftTint(for: effectiveAppearance)
        } else if isHovered {
            glass.tintColor = WindowGlassEffect.surfaceLiftTint(for: effectiveAppearance, hover: true)
        } else {
            glass.tintColor = nil
        }
        #endif
        alphaValue = isHeader || isSelected ? 1.0 : (isHovered ? 0.94 : 0.85)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySurfaceState()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }
}

@MainActor
@available(macOS 26.0, *)
private final class NativeTabPillControl: NSControl, NSMenuDelegate, NSDraggingSource {
    override var mouseDownCanMoveWindow: Bool { false }

    private let iconView = TabPillImageView(frame: .zero)
    private let titleField = TabPillLabel(labelWithString: "")
    private let closeButton = TabPillCloseButton(frame: .zero)
    private var tracking: NSTrackingArea?
    private var tab: BonsplitPaneChromeTabDescriptor?
    private var selectAction: (() -> Void)?
    private var closeAction: (() -> Void)?
    private var contextAction: ((TabContextAction) -> Void)?
    private var applyTabColorAction: ((String) -> Void)?
    private var dragData: (() -> Data?)?
    private var dragState: ((Bool) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    private var mouseDownPoint: NSPoint?
    private var windowDragSuppression = WindowDragSuppressionLease()
    /// The window this pill holds still while hovered; see TabPillWindowMoveHold.
    private weak var heldWindow: NSWindow?
    /// Plain card-header styling for a pane's only tab: no glass surface,
    /// no close button (the header's trailing controls own close).
    var isHeader = false {
        didSet {
            guard oldValue != isHeader else { return }
            applyStyle()
            needsLayout = true
        }
    }

    /// Icon slot shared by pill and header mode, so the title starts at the same x in both.
    private static let iconSlot: CGFloat = 16
    private static let headerTitleX: CGFloat = 12 + iconSlot + 6

    var preferredWidth: CGFloat {
        if isHeader {
            // Mirror of layout(): title origin plus a little trailing room. The
            // label's intrinsic width leaves out its cell's 2pt text inset on each
            // side; without it a title that should fit truncates by a few glyphs.
            return ceil(titleField.intrinsicContentSize.width) + 4 + Self.headerTitleX + 6
        }
        // Mirror of layout(): icon leading 12 + icon 16 + gap 6 + trailing close
        // region 34, plus breathing room so the label never truncates.
        return ceil(titleField.intrinsicContentSize.width) + 78
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleField.lineBreakMode = .byTruncatingMiddle
        titleField.font = .systemFont(ofSize: ChromeScale.primaryFontSize, weight: .medium)
        iconView.imageScaling = .scaleProportionallyDown
        let closeTitle = String(localized: "tabBar.closeTab", defaultValue: "Close Tab")
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: closeTitle)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: ChromeScale.closeIconSize, weight: .semibold))
        closeButton.setAccessibilityLabel(closeTitle)
        closeButton.toolTip = closeTitle
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        addSubview(iconView)
        addSubview(titleField)
        addSubview(closeButton)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        if isHeader {
            let icon = Self.iconSlot
            iconView.frame = NSRect(x: 12, y: ((bounds.height - icon) / 2).rounded(), width: icon, height: icon)
            titleField.frame = NSRect(
                x: Self.headerTitleX,
                y: ((bounds.height - 16) / 2).rounded(),
                width: max(10, bounds.width - Self.headerTitleX - 6),
                height: 16
            )
            return
        }
        iconView.frame = NSRect(x: 12, y: ((bounds.height - Self.iconSlot) / 2).rounded(), width: Self.iconSlot, height: Self.iconSlot)
        closeButton.frame = NSRect(x: bounds.width - 30, y: ((bounds.height - 24) / 2).rounded(), width: 24, height: 24)
        titleField.frame = NSRect(x: 34, y: (bounds.height - 18) / 2, width: max(10, bounds.width - 68), height: 18)
    }

    /// Inner label/icon views don't reliably bubble middle-click and context
    /// events; claim everything except the close button so the whole pill acts
    /// as one control.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if !closeButton.isHidden, closeButton.frame.contains(local) { return closeButton }
        return self
    }

    override func updateTrackingAreas() {
        if tracking == nil {
            installTrackingArea(pointerInside: false)
        }
        super.updateTrackingAreas()
    }

    /// `pointerInside` tells AppKit where the pointer starts, which decides whether the
    /// next event is mouseExited or mouseEntered.
    private func installTrackingArea(pointerInside: Bool) {
        if let tracking { removeTrackingArea(tracking) }
        var options: NSTrackingArea.Options = [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited]
        if pointerInside { options.insert(.assumeInside) }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self)
        addTrackingArea(area)
        tracking = area
    }

    func update(
        _ tab: BonsplitPaneChromeTabDescriptor,
        select: @escaping () -> Void,
        close: @escaping () -> Void,
        context: @escaping (TabContextAction) -> Void,
        applyTabColor: @escaping (String) -> Void,
        dragData: @escaping () -> Data?,
        dragState: @escaping (Bool) -> Void
    ) {
        self.tab = tab
        selectAction = select
        closeAction = close
        contextAction = context
        applyTabColorAction = applyTabColor
        self.dragData = dragData
        self.dragState = dragState
        applyStyle()
        if let data = tab.iconImageData, let image = NSImage(data: data) {
            iconView.image = image
        } else if let agentIcon = tab.agentIcon, let image = AgentIconImageResolver.image(for: agentIcon) {
            iconView.image = image
        } else if let icon = tab.icon {
            // Unconfigured symbols fill the whole 16pt slot; size them to the
            // leading-icon scale shared with the sidebar rows.
            let configuration = NSImage.SymbolConfiguration(pointSize: ChromeScale.leadingIconSize, weight: .medium)
            // The filled variant is a solid box that dominates the pill; the
            // strip's control capsules already use the outline variant.
            let resolvedName = icon == "terminal.fill" ? "terminal" : icon
            let symbol = NSImage(systemSymbolName: resolvedName, accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
            iconView.image = symbol?.withSymbolConfiguration(configuration) ?? symbol
        } else {
            iconView.image = nil
        }
        toolTip = tab.title
        setAccessibilityLabel(tab.title)
        setAccessibilityValue(tab.accessibilityValue)
        setAccessibilitySelected(tab.isSelected)
        needsLayout = true
    }

    private func applyStyle() {
        let isSelected = tab?.isSelected ?? false
        // Pills show a path title's last component; the header has room for the
        // whole path. Tooltip and accessibility label keep the full title.
        if let title = tab?.title {
            titleField.stringValue = isHeader ? title : BonsplitTabTitle.compact(title)
        }
        if isHeader {
            titleField.font = .systemFont(ofSize: ChromeScale.primaryFontSize, weight: .medium)
            titleField.textColor = .labelColor
        } else {
            titleField.font = .systemFont(ofSize: ChromeScale.primaryFontSize, weight: isSelected ? .semibold : .medium)
            titleField.textColor = isSelected ? .labelColor : .secondaryLabelColor
        }
        // Selection reads through the title weight and surface tone; a primary-
        // tinted filled glyph (terminal.fill is a solid box) overpowers the pill.
        iconView.contentTintColor = .secondaryLabelColor
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.isHidden = isHeader || tab?.isPinned == true
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, let selectAction else { return false }
        selectAction()
        return true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Full Keyboard Access: the pill joins the key-view loop, activates on
    // Space/Return, and draws the standard ring clipped to its capsule shape.
    // Gated like NSButton — unconditional acceptance would let a plain click
    // pull first responder off the terminal surface.
    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: bounds,
            xRadius: WindowGlassEffect.controlCornerRadius,
            yRadius: WindowGlassEffect.controlCornerRadius
        ).fill()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49, 36, 76:  // space, return, keypad enter
            selectAction?()
        default:
            super.keyDown(with: event)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isFromCurrentTrackingArea(event) else { return }
        holdWindowStill()
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard isFromCurrentTrackingArea(event) else { return }
        // A drag that leaves the pill keeps the hold until the session ends.
        if !windowDragSuppression.isArmed {
            releaseWindowHold()
        }
        onHoverChanged?(false)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        // A recycled or closed pill never sees mouseExited.
        if newWindow !== window {
            releaseWindowHold()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// An event queued for a tracking area that has since been replaced is out of date.
    private func isFromCurrentTrackingArea(_ event: NSEvent) -> Bool {
        guard let area = event.trackingArea else { return true }
        return area === tracking
    }

    private var isPointerInside: Bool {
        guard let window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor else { return false }
        // A view that does not clip to its bounds has a visibleRect that extends past them.
        return visibleRect.intersection(bounds)
            .contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// Sets the hold and the hover style from the pointer's actual location. AppKit sends
    /// no enter or exit event for a crossing it missed (during a drag session, or when the
    /// pill moved under a resting pointer), so the tracking area is replaced to match:
    /// the event that ends this state is then always sent.
    private func syncHoverToPointer() {
        let inside = isPointerInside
        installTrackingArea(pointerInside: inside)
        if inside {
            holdWindowStill()
        } else {
            releaseWindowHold()
        }
        onHoverChanged?(inside)
#if DEBUG
        dlog("paneChrome.pill.hoverSync title=\(titleField.stringValue) inside=\(inside ? 1 : 0) isMovable=\(window?.isMovable == true ? 1 : 0)")
#endif
    }

    /// Call after the pill's frame may have changed. A drop reorders the pills after the
    /// drag session ended. While a drag runs, its end does the sync instead, and hover
    /// is not tracked in a window that is not key.
    func pillFrameDidSettle() {
        guard window?.isKeyWindow == true,
              windowDragSuppressionDepth(window: window) == 0,
              isPointerInside != (heldWindow != nil) else { return }
        syncHoverToPointer()
    }

    private func holdWindowStill() {
        guard heldWindow == nil, let window else { return }
        heldWindow = window
        TabPillWindowMoveHold.acquire(window)
    }

    private func releaseWindowHold() {
        guard let window = heldWindow else { return }
        heldWindow = nil
        TabPillWindowMoveHold.release(window)
    }

    override func mouseDown(with event: NSEvent) {
#if DEBUG
        dlog("paneChrome.pill.mouseDown title=\(titleField.stringValue)")
        var chain: [String] = []
        var cursor: NSView? = self
        while let view = cursor, chain.count < 16 {
            chain.append("\(type(of: view))(opaque=\(view.isOpaque ? 1 : 0),canMoveWindow=\(view.mouseDownCanMoveWindow ? 1 : 0))")
            cursor = view.superview
        }
        dlog("paneChrome.pill.mouseDownChain \(chain.joined(separator: " < "))")
#endif
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        selectAction?()
    }

    override func mouseDragged(with event: NSEvent) {
#if DEBUG
        let windowFrame = window.map { NSStringFromRect($0.frame) } ?? "nil"
        let movable = window?.isMovable == true ? 1 : 0
        dlog("paneChrome.pill.mouseDragged title=\(titleField.stringValue) windowFrame=\(windowFrame) isMovable=\(movable) locationInWindow=\(NSStringFromPoint(event.locationInWindow))")
#endif
        guard let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) > 4,
              let data = dragData?() else { return }
        let item = NSPasteboardItem()
        item.setData(data, forType: NSPasteboard.PasteboardType("com.splittabbar.tabtransfer"))
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        draggingItem.setDraggingFrame(bounds, contents: bitmapImageRepForCachingDisplay(in: bounds))
        dragState?(true)
        // In minimal mode the pill sits in the titlebar band, where the window server
        // otherwise drags the window along with the tab. Armed here, not in mouseDown:
        // the window's sendEvent restores isMovable right after the mouseDown dispatch.
        suppressWindowDrag(trigger: "dragStart")
        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        mouseDownPoint = nil
    }

    override func mouseUp(with event: NSEvent) {
        // A drag session ends in draggingSession(_:endedAt:operation:); this covers a
        // press that never became one.
        restoreWindowDrag(trigger: "mouseUp")
        super.mouseUp(with: event)
    }

    private func suppressWindowDrag(trigger: String) {
        guard let window else { return }
#if DEBUG
        let depth = windowDragSuppression.arm(window: window)
        dlog("paneChrome.pill.dragSuppression trigger=\(trigger) depth=\(depth) wasMovable=\(windowDragSuppression.previousMovableStateDescription) nowMovable=\(window.isMovable ? 1 : 0)")
#else
        windowDragSuppression.arm(window: window)
#endif
    }

    private func restoreWindowDrag(trigger: String) {
#if DEBUG
        guard let released = windowDragSuppression.restore(fallbackWindow: window) else { return }
        let nowMovable = released.window.map { $0.isMovable ? "1" : "0" } ?? "nil"
        let windowFrame = released.window.map { NSStringFromRect($0.frame) } ?? "nil"
        dlog("paneChrome.pill.dragSuppression restore trigger=\(trigger) depth=\(released.depth) nowMovable=\(nowMovable) windowFrame=\(windowFrame)")
#else
        windowDragSuppression.restore(fallbackWindow: window)
#endif
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
#if DEBUG
        dlog("paneChrome.pill.middleClick title=\(titleField.stringValue)")
#endif
        closeAction?()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let tab else { return }
        NSMenu.popUpContextMenu(makeMenu(from: tab.menuItems), with: event, for: self)
    }

    private func makeMenu(from items: [BonsplitPaneChromeMenuItem]) -> NSMenu {
        let menu = NSMenu()
        for item in items {
            switch item {
            case .separator:
                menu.addItem(.separator())
            case .action(let title, let action, let enabled):
                let menuItem = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = ActionBox(action)
                menuItem.isEnabled = enabled
                menu.addItem(menuItem)
            case .submenu(let title, let children):
                let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                menuItem.submenu = makeMenu(from: children)
                menu.addItem(menuItem)
            case .tabColor(let title, let hex, let swatch):
                let menuItem = NSMenuItem(title: title, action: #selector(applyTabColor(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = hex
                menuItem.image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
                    swatch.setFill()
                    NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
                    return true
                }
                menu.addItem(menuItem)
            }
        }
        return menu
    }

    @objc private func applyTabColor(_ sender: NSMenuItem) {
        guard let hex = sender.representedObject as? String else { return }
        applyTabColorAction?(hex)
    }

    @objc private func closePressed() { closeAction?() }

    @objc private func menuAction(_ sender: NSMenuItem) {
        guard let action = (sender.representedObject as? ActionBox)?.action else { return }
        contextAction?(action)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        restoreWindowDrag(trigger: "dragEnd")
        syncHoverToPointer()
        dragState?(false)
        if operation == [], let tabId = tab?.id.uuid {
            TabTearOff.handleDragEnded(bonsplitTabId: tabId, at: screenPoint)
        }
    }
}

private final class ActionBox: NSObject {
    let action: TabContextAction
    init(_ action: TabContextAction) { self.action = action }
}
#endif
