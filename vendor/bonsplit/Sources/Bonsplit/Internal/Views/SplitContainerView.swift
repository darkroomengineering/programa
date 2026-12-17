import SwiftUI
import AppKit

private var splitContainerProgrammaticSyncDepth = 0

private class ThemedSplitView: NSSplitView {
    var customDividerColor: NSColor?

    override var dividerColor: NSColor {
        customDividerColor ?? super.dividerColor
    }

    override var isOpaque: Bool { false }
}

#if DEBUG
private func debugPointString(_ point: NSPoint) -> String {
    let x = Int(point.x.rounded())
    let y = Int(point.y.rounded())
    return "\(x)x\(y)"
}

private func debugRectString(_ rect: NSRect) -> String {
    let x = Int(rect.origin.x.rounded())
    let y = Int(rect.origin.y.rounded())
    let w = Int(rect.size.width.rounded())
    let h = Int(rect.size.height.rounded())
    return "\(x):\(y)+\(w)x\(h)"
}

private final class DebugSplitView: ThemedSplitView {
    var debugSplitToken: String = "none"
    private var lastLoggedEventTimestampMs: Int = -1

    override func hitTest(_ point: NSPoint) -> NSView? {
        let result = super.hitTest(point)
        guard let event = NSApp.currentEvent else { return result }
        guard event.type == .leftMouseDown else { return result }
        guard event.window == window else { return result }
        let eventTimestampMs = Int((event.timestamp * 1000).rounded())
        guard eventTimestampMs != lastLoggedEventTimestampMs else { return result }
        lastLoggedEventTimestampMs = eventTimestampMs

        let dividerRect = debugDividerRect()
        let hitRect = dividerRect?.insetBy(dx: -4, dy: -4)
        let onDivider = dividerRect?.contains(point) == true
        let nearDivider = hitRect?.contains(point) == true
        let targetClass = result.map { NSStringFromClass(type(of: $0)) } ?? "nil"

        dlog(
            "divider.hitTest split=\(debugSplitToken) point=\(debugPointString(point)) target=\(targetClass) onDivider=\(onDivider ? 1 : 0) nearDivider=\(nearDivider ? 1 : 0)"
        )

        return result
    }

    private func debugDividerRect() -> NSRect? {
        guard arrangedSubviews.count >= 2 else { return nil }

        let a = arrangedSubviews[0].frame
        let b = arrangedSubviews[1].frame
        let thickness = dividerThickness

        if isVertical {
            guard a.width > 1, b.width > 1 else { return nil }
            let x = max(0, a.maxX)
            return NSRect(x: x, y: 0, width: thickness, height: bounds.height)
        }

        guard a.height > 1, b.height > 1 else { return nil }
        let y = max(0, a.maxY)
        return NSRect(x: 0, y: y, width: bounds.width, height: thickness)
    }
}
#endif

/// SwiftUI wrapper around NSSplitView for native split behavior
struct SplitContainerView<Content: View, EmptyContent: View>: NSViewRepresentable {
    @Bindable var splitState: SplitState
    let controller: SplitViewController
    let appearance: BonsplitConfiguration.Appearance
    let contentBuilder: (TabItem, PaneID) -> Content
    let emptyPaneBuilder: (PaneID) -> EmptyContent
    /// Callback when geometry changes. Bool indicates if change is during active divider drag.
    var onGeometryChange: ((_ isDragging: Bool) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            splitState: splitState,
            onGeometryChange: onGeometryChange
        )
    }

    func makeNSView(context: Context) -> NSSplitView {
        let splitView = makeSplitView(coordinator: context.coordinator)
        context.coordinator.skipNextInitialUpdate = true
        return splitView
    }

    func updateNSView(_ splitView: NSSplitView, context: Context) {
        let coordinator = context.coordinator
        coordinator.swiftUIUpdateCount &+= 1
        coordinator.renderTree = { [weak coordinator, weak splitView] in
            guard let coordinator, let splitView else { return }
            self.updateTrackingNestedSplits(splitView, coordinator: coordinator)
        }
        coordinator.rearmObservation = { [weak coordinator] in
            guard let coordinator else { return }
            self.armNestedSplitObservation(coordinator: coordinator)
        }
        updateTrackingNestedSplits(splitView, coordinator: coordinator)
    }

    /// Nested splits are plain AppKit views (see `updateChild`), so SwiftUI
    /// does not observe their state. The root observes every split below it
    /// and renders the tree again on the next turn when one changes. Only
    /// split state is read in the observation scope: pane content observes
    /// itself inside its own host. A tree holds one armed observation at a
    /// time, and it fires once before the render re-arms it, so repeated SwiftUI
    /// updates cannot stack observers that each queue a full render.
    private func updateTrackingNestedSplits(_ splitView: NSSplitView, coordinator: Coordinator) {
        if coordinator.skipNextInitialUpdate {
            coordinator.skipNextInitialUpdate = false
        } else {
            updateSplitView(splitView, coordinator: coordinator)
        }
        armNestedSplitObservation(coordinator: coordinator)
    }

    private func armNestedSplitObservation(coordinator: Coordinator) {
        guard coordinator.observedSplitStateID != splitState.id else { return }
        coordinator.observationGeneration += 1
        let generation = coordinator.observationGeneration
        coordinator.observedSplitStateID = splitState.id
        withObservationTracking {
            _ = controller.isInteractive
            Self.observeNestedSplits(of: splitState)
        } onChange: { [weak coordinator] in
            let updateCountAtChange = coordinator?.swiftUIUpdateCount
            DispatchQueue.main.async {
                guard let coordinator, coordinator.observationGeneration == generation else { return }
                coordinator.observedSplitStateID = nil
                if let updateCountAtChange, coordinator.swiftUIUpdateCount != updateCountAtChange {
                    coordinator.rearmObservation?()
                    return
                }
                coordinator.renderTree?()
            }
        }
    }

    private static func observeNestedSplits(of splitState: SplitState) {
        for child in [splitState.first, splitState.second] {
            guard case .split(let nested) = child else { continue }
            _ = nested.orientation
            _ = nested.dividerPosition
            observeNestedSplits(of: nested)
        }
    }

    func makeSplitView(coordinator: Coordinator) -> NSSplitView {
#if DEBUG
        let splitView: ThemedSplitView = {
            let debugSplitView = DebugSplitView()
            debugSplitView.debugSplitToken = String(splitState.id.uuidString.prefix(5))
            return debugSplitView
        }()
#else
        let splitView = ThemedSplitView()
#endif
        splitView.customDividerColor = TabBarColors.nsColorSeparator(for: appearance)
        splitView.isVertical = splitState.orientation == .horizontal
        splitView.dividerStyle = .thin
        splitView.delegate = coordinator
        splitView.isHidden = !controller.isInteractive
        splitView.wantsLayer = true
        splitView.layer?.backgroundColor = NSColor.clear.cgColor
        splitView.layer?.isOpaque = false

        // Keep arranged subviews stable (always 2) to avoid transient "collapse" flashes when
        // replacing pane<->split content. We swap the hosted content within these containers.
        let firstContainer = NSView()
        firstContainer.wantsLayer = true
        firstContainer.layer?.backgroundColor = NSColor.clear.cgColor
        firstContainer.layer?.isOpaque = false
        firstContainer.layer?.masksToBounds = true
        updateChild(splitState.first, in: firstContainer, slot: &coordinator.firstChild)
        splitView.addArrangedSubview(firstContainer)

        let secondContainer = NSView()
        secondContainer.wantsLayer = true
        secondContainer.layer?.backgroundColor = NSColor.clear.cgColor
        secondContainer.layer?.isOpaque = false
        secondContainer.layer?.masksToBounds = true
        updateChild(splitState.second, in: secondContainer, slot: &coordinator.secondChild)
        splitView.addArrangedSubview(secondContainer)

        coordinator.splitView = splitView
        let internalController = controller
        coordinator.isTornDown = { [weak internalController] in
            internalController?.publicController == nil
        }

        // A fresh split (non-nil origin) starts at an even 0.5 divider; capture it before clearing.
        let animationOrigin = splitState.animationOrigin
#if DEBUG
        let splitDebugToken = String(splitState.id.uuidString.prefix(5))
        let orientationToken = splitState.orientation == .horizontal ? "horizontal" : "vertical"
        let animationOriginToken: String = {
            guard let animationOrigin else { return "none" }
            switch animationOrigin {
            case .fromFirst: return "fromFirst"
            case .fromSecond: return "fromSecond"
            }
        }()
#endif

        if animationOrigin != nil {
            // Clear immediately so updates do not re-apply the entry position.
            splitState.animationOrigin = nil
        }

        let initializationToken = coordinator.dividerLifecycle.token

        // Apply the initial divider position once after initial layout scheduling.
        func applyInitialDividerPosition() {
            guard coordinator.dividerLifecycle.token == initializationToken,
                  case .awaitingLayout(_, let attempts, _) = coordinator.dividerLifecycle,
                  coordinator.splitView === splitView else { return }
            // This runs a turn after makeSplitView. If the tree was torn down in
            // between (its window closed and the controller released), laying
            // the split out would evaluate pane hosts that can no longer read
            // BonsplitController from their environment.
            guard coordinator.isTornDown?() != true else {
                coordinator.finishInitialDividerPosition()
                return
            }

            let totalSize = splitState.orientation == .horizontal
                ? splitView.bounds.width
                : splitView.bounds.height
            let availableSize = max(totalSize - splitView.dividerThickness, 0)

            guard availableSize > 0, splitView.window != nil else {
                // makeNSView can run before NSSplitView has a real frame or a
                // window; retry on the next runloop so we still apply the
                // intended entry position.
                let attempt = attempts + 1
                coordinator.dividerLifecycle = .awaitingLayout(
                    token: initializationToken,
                    attempts: attempt,
                    interaction: coordinator.dividerLifecycle.interaction
                )
#if DEBUG
                if attempt == 1 || attempt == 4 || attempt == 8 || attempt == 12 {
                    dlog(
                        "split.entry.wait split=\(splitDebugToken) orientation=\(orientationToken) " +
                        "origin=\(animationOriginToken) " +
                        "attempt=\(attempt) total=\(Int(totalSize.rounded())) available=\(Int(availableSize.rounded()))"
                    )
                }
#endif
                if attempt < 12 {
                    DispatchQueue.main.async {
                        applyInitialDividerPosition()
                    }
                    return
                }

                coordinator.finishInitialDividerPosition()
#if DEBUG
                dlog(
                    "split.entry.fallback split=\(splitDebugToken) orientation=\(orientationToken) " +
                    "origin=\(animationOriginToken) attempts=\(attempt)"
                )
#endif
                return
            }

            coordinator.finishInitialDividerPosition()

            if animationOrigin != nil {
                let targetPosition = availableSize * 0.5
                splitState.dividerPosition = 0.5

                guard coordinator.dividerLifecycle.token == initializationToken else { return }
                coordinator.setPositionSafely(targetPosition, in: splitView, layout: false)
#if DEBUG
                dlog(
                    "split.entry.apply split=\(splitDebugToken) orientation=\(orientationToken) " +
                    "origin=\(animationOriginToken) targetPx=\(Int(targetPosition.rounded()))"
                )
#endif
            } else {
                let position = availableSize * splitState.dividerPosition
                coordinator.setPositionSafely(position, in: splitView, layout: false)
            }
        }

        DispatchQueue.main.async {
            applyInitialDividerPosition()
        }

        return splitView
    }

    func updateSplitView(_ splitView: NSSplitView, coordinator: Coordinator) {
        // SwiftUI may reuse the same NSSplitView/Coordinator instance while the underlying SplitState
        // object changes (e.g., during split tree restructuring). Keep the coordinator pointed at
        // the latest state to avoid syncing geometry against a stale model.
        coordinator.update(
            splitState: splitState,
            onGeometryChange: onGeometryChange
        )
        let internalController = controller
        coordinator.isTornDown = { [weak internalController] in
            internalController?.publicController == nil
        }

        // Hide the NSSplitView when inactive so AppKit's drag routing doesn't deliver
        // drag sessions to views belonging to background workspaces. SwiftUI's
        // .allowsHitTesting(false) only affects gesture recognizers, not AppKit's
        // view-hierarchy-based NSDraggingDestination routing.
        splitView.isHidden = !controller.isInteractive
        splitView.wantsLayer = true
        splitView.layer?.backgroundColor = NSColor.clear.cgColor
        splitView.layer?.isOpaque = false
        (splitView as? ThemedSplitView)?.customDividerColor = TabBarColors.nsColorSeparator(for: appearance)

        // Update orientation if changed
        splitView.isVertical = splitState.orientation == .horizontal

        // Update children. When a child's node type changes (split→pane or pane→split),
        // replace the content inside the arranged subview, never the arranged subview
        // itself, so arrangedSubviews never briefly drops to 1.
        let arranged = splitView.arrangedSubviews
        if arranged.count >= 2 {
            let firstContainer = arranged[0]
            let secondContainer = arranged[1]
            firstContainer.wantsLayer = true
            firstContainer.layer?.backgroundColor = NSColor.clear.cgColor
            firstContainer.layer?.isOpaque = false
            secondContainer.wantsLayer = true
            secondContainer.layer?.backgroundColor = NSColor.clear.cgColor
            secondContainer.layer?.isOpaque = false

            updateChild(splitState.first, in: firstContainer, slot: &coordinator.firstChild)
            updateChild(splitState.second, in: secondContainer, slot: &coordinator.secondChild)
        }

        // Access dividerPosition to ensure SwiftUI tracks this dependency
        // Then sync if the position changed externally
        let currentPosition = splitState.dividerPosition
        coordinator.syncPosition(currentPosition, in: splitView)
    }

    static func dismantleNSView(_ splitView: NSSplitView, coordinator: Coordinator) {
        splitView.delegate = nil
        coordinator.splitView = nil
    }

    // MARK: - Helpers

    private func makeHostingController(for paneState: PaneState) -> NSHostingController<AnyView> {
        let hostingController = NSHostingController(rootView: AnyView(paneView(for: paneState)))
        // NSSplitView owns pane geometry. Keep NSHostingController from publishing
        // intrinsic-size constraints that force a minimum pane width.
        hostingController.sizingOptions = []
        // Split children live inside the pane area, not under the titlebar; the
        // window's titlebar safe area must not inset their content (same rule as
        // SinglePaneWrapper — without this, every pane of a split gains a blank
        // strip the height of the titlebar above its tab bar).
        hostingController.safeAreaRegions = []

        let hostedView = hostingController.view
        // NSSplitView lays out arranged subviews by setting frames. Leaving Auto Layout
        // enabled on these NSHostingViews can allow them to compress to 0 during
        // structural updates, collapsing panes.
        hostedView.translatesAutoresizingMaskIntoConstraints = true
        hostedView.autoresizingMask = [.width, .height]
        // Do not let SwiftUI intrinsic size push split panes wider than the model frame.
        let relaxed = NSLayoutConstraint.Priority(1)
        hostedView.setContentHuggingPriority(relaxed, for: .horizontal)
        hostedView.setContentCompressionResistancePriority(relaxed, for: .horizontal)
        hostedView.setContentHuggingPriority(relaxed, for: .vertical)
        hostedView.setContentCompressionResistancePriority(relaxed, for: .vertical)
        return hostingController
    }

    private func installHostingController(_ hostingController: NSHostingController<AnyView>, into container: NSView) {
        let hostedView = hostingController.view
        hostedView.frame = container.bounds
        hostedView.autoresizingMask = [.width, .height]
        if hostedView.superview !== container {
            container.addSubview(hostedView)
        }
    }

    /// Renders one child of a split into its arranged container.
    ///
    /// A pane gets exactly one hosting view. A nested split is a plain AppKit
    /// split view driven by this same code, not another SwiftUI host: SwiftUI
    /// walks the focusable items of every nested host when it rebuilds the key
    /// view loop, and with one host per split level that walk roughly doubled
    /// with each level (a 16-deep chain held the main thread for seconds on its
    /// first mount). Hosts are siblings, so the walk stays linear.
    ///
    /// A pane keeps its hosting view across updates and only swaps the root
    /// view, so Metal-backed content never sees a torn-down host mid-update.
    private func updateChild(_ node: SplitNode, in container: NSView, slot: inout SplitChild?) {
        switch node {
        case .pane(let paneState):
            if case .pane(let current)? = slot {
                current.rootView = AnyView(paneView(for: paneState))
                // Ensure fill if container bounds changed without a layout pass yet.
                current.view.frame = container.bounds
                return
            }
            slot?.detach()
            let hostingController = makeHostingController(for: paneState)
            installHostingController(hostingController, into: container)
            slot = .pane(hostingController)

        case .split(let nestedSplitState):
            let nested = nestedSplit(nestedSplitState)
            if case .split(let splitView, let coordinator)? = slot {
                coordinator.update(
                    splitState: nestedSplitState,
                    onGeometryChange: onGeometryChange
                )
                nested.updateSplitView(splitView, coordinator: coordinator)
                return
            }
            slot?.detach()
            let coordinator = nested.makeCoordinator()
            let splitView = nested.makeSplitView(coordinator: coordinator)
            splitView.frame = container.bounds
            splitView.autoresizingMask = [.width, .height]
            container.addSubview(splitView)
            slot = .split(splitView, coordinator)
        }
    }

    private func nestedSplit(_ nestedSplitState: SplitState) -> SplitContainerView {
        SplitContainerView(
            splitState: nestedSplitState,
            controller: controller,
            appearance: appearance,
            contentBuilder: contentBuilder,
            emptyPaneBuilder: emptyPaneBuilder,
            onGeometryChange: onGeometryChange
        )
    }

    private func paneView(for paneState: PaneState) -> some View {
        PaneContainerView(
            pane: paneState,
            controller: controller,
            contentBuilder: contentBuilder,
            emptyPaneBuilder: emptyPaneBuilder
        )
        .paneHostEnvironment(controller)
    }

    /// What a split's arranged container currently shows.
    enum SplitChild {
        case pane(NSHostingController<AnyView>)
        case split(NSSplitView, Coordinator)

        var view: NSView {
            switch self {
            case .pane(let hostingController): return hostingController.view
            case .split(let splitView, _): return splitView
            }
        }

        func detach() {
            if case .split(let splitView, _) = self { splitView.delegate = nil }
            view.removeFromSuperview()
        }
    }

    // MARK: - Coordinator

    class Coordinator: NSObject, NSSplitViewDelegate {
        enum DividerInteraction {
            case idle(position: CGFloat)
            case dragging(position: CGFloat)
            indirect case syncing(resume: DividerInteraction)

            var position: CGFloat {
                get {
                    switch self {
                    case .idle(let position), .dragging(let position): return position
                    case .syncing(let resume): return resume.position
                    }
                }
                set {
                    switch self {
                    case .idle: self = .idle(position: newValue)
                    case .dragging: self = .dragging(position: newValue)
                    case .syncing(var resume):
                        resume.position = newValue
                        self = .syncing(resume: resume)
                    }
                }
            }

            var isDragging: Bool {
                get {
                    switch self {
                    case .idle: return false
                    case .dragging: return true
                    case .syncing(let resume): return resume.isDragging
                    }
                }
                set {
                    switch self {
                    case .idle, .dragging:
                        self = newValue ? .dragging(position: position) : .idle(position: position)
                    case .syncing(var resume):
                        resume.isDragging = newValue
                        self = .syncing(resume: resume)
                    }
                }
            }
        }

        enum DividerLifecycle {
            case awaitingLayout(token: UUID, attempts: Int, interaction: DividerInteraction)
            case ready(token: UUID, interaction: DividerInteraction)

            var token: UUID {
                switch self {
                case .awaitingLayout(let token, _, _), .ready(let token, _): return token
                }
            }

            var interaction: DividerInteraction {
                get {
                    switch self {
                    case .awaitingLayout(_, _, let interaction), .ready(_, let interaction): return interaction
                    }
                }
                set {
                    switch self {
                    case .awaitingLayout(let token, let attempts, _):
                        self = .awaitingLayout(token: token, attempts: attempts, interaction: newValue)
                    case .ready(let token, _):
                        self = .ready(token: token, interaction: newValue)
                    }
                }
            }
        }

        var splitState: SplitState
        weak var splitView: NSSplitView?
        var dividerLifecycle: DividerLifecycle
        var onGeometryChange: ((_ isDragging: Bool) -> Void)?
        var lastAppliedPosition: CGFloat {
            get { dividerLifecycle.interaction.position }
            set { dividerLifecycle.interaction.position = newValue }
        }
        var isSyncingProgrammatically: Bool {
            if case .syncing = dividerLifecycle.interaction { return true }
            return false
        }
        var isDragging: Bool {
            get { dividerLifecycle.interaction.isDragging }
            set { dividerLifecycle.interaction.isDragging = newValue }
        }
        /// What each arranged container shows. Retains pane hosting
        /// controllers so SwiftUI content stays alive, and nested split
        /// coordinators so their delegates stay alive.
        var firstChild: SplitChild?
        var secondChild: SplitChild?
        /// Renders the tree again after a change observed anywhere in it.
        /// Installed by the root's `updateNSView`.
        var renderTree: (() -> Void)?
        /// Re-arms nested-split observation without re-rendering when a
        /// SwiftUI `updateNSView` already absorbed the observed change.
        var rearmObservation: (() -> Void)?
        /// Monotonic count of SwiftUI `updateNSView` calls on this root.
        var swiftUIUpdateCount = 0
        /// The split whose subtree has an armed observation, or nil when none
        /// is armed. `observationGeneration` invalidates a superseded one.
        var observedSplitStateID: UUID?
        var observationGeneration = 0
        /// `makeNSView` builds the full tree with current state; skip the immediate
        /// back-to-back `updateSplitView` pass from SwiftUI's initial `updateNSView`.
        var skipNextInitialUpdate = false
        /// Answers whether the BonsplitController behind this tree is gone.
        /// Deferred divider work checks it before laying out: a torn-down
        /// tree's pane hosts can no longer read the controller from their
        /// environment.
        var isTornDown: (() -> Bool)?
        private var dragEndMonitor: Any?

        init(
            splitState: SplitState,
            onGeometryChange: ((_ isDragging: Bool) -> Void)?
        ) {
            self.splitState = splitState
            self.onGeometryChange = onGeometryChange
            self.dividerLifecycle = .awaitingLayout(
                token: UUID(), attempts: 0, interaction: .idle(position: splitState.dividerPosition)
            )
        }

        deinit {
            removeDragEndMonitor()
        }

        private func installDragEndMonitor() {
            guard dragEndMonitor == nil else { return }
            dragEndMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                self?.finishDividerDragIfNeeded()
                return event
            }
        }

        private func removeDragEndMonitor() {
            if let monitor = dragEndMonitor {
                NSEvent.removeMonitor(monitor)
                dragEndMonitor = nil
            }
        }

        private func finishDividerDragIfNeeded() {
            removeDragEndMonitor()
            guard isDragging else { return }
            isDragging = false
#if DEBUG
            dlog("divider.dragEnd split=\(splitState.id.uuidString.prefix(5)) source=mouseUpMonitor")
#endif
            onGeometryChange?(false)
        }

        func finishInitialDividerPosition() {
            dividerLifecycle = .ready(token: dividerLifecycle.token, interaction: dividerLifecycle.interaction)
        }

        func update(
            splitState newState: SplitState,
            onGeometryChange: ((_ isDragging: Bool) -> Void)?
        ) {
            self.onGeometryChange = onGeometryChange

            // If SwiftUI reused this representable for a different split node,
            // reset our cached sync state so we don't "pin" the divider to an edge.
            if newState.id != splitState.id {
                splitState = newState
                dividerLifecycle = .ready(
                    token: UUID(), interaction: .idle(position: newState.dividerPosition)
                )
                return
            }

            // Same split node; keep reference updated anyway.
            splitState = newState
        }

        private func splitTotalSize(in splitView: NSSplitView) -> CGFloat {
            splitState.orientation == .horizontal
                ? splitView.bounds.width
                : splitView.bounds.height
        }

        private func splitAvailableSize(in splitView: NSSplitView) -> CGFloat {
            max(splitTotalSize(in: splitView) - splitView.dividerThickness, 0)
        }

        private func requestedMinimumPaneSize() -> CGFloat {
            max(
                splitState.orientation == .horizontal ? TabBarMetrics.minimumPaneWidth : TabBarMetrics.minimumPaneHeight,
                1
            )
        }

        private func effectiveMinimumPaneSize(in splitView: NSSplitView) -> CGFloat {
            let available = splitAvailableSize(in: splitView)
            guard available > 0 else { return 0 }
            // When the container is too small for both configured minimums, keep both panes
            // visible by evenly splitting the available space rather than forcing invalid bounds.
            return min(requestedMinimumPaneSize(), available / 2)
        }

        private func normalizedDividerBounds(in splitView: NSSplitView) -> ClosedRange<CGFloat> {
            let available = splitAvailableSize(in: splitView)
            guard available > 0 else { return 0...1 }
            let minNormalized = min(0.5, effectiveMinimumPaneSize(in: splitView) / available)
            return minNormalized...(1 - minNormalized)
        }

        private func clampedDividerPosition(_ position: CGFloat, in splitView: NSSplitView) -> CGFloat {
            let available = splitAvailableSize(in: splitView)
            guard available > 0 else { return 0 }
            let minPaneSize = effectiveMinimumPaneSize(in: splitView)
            let maxPosition = max(minPaneSize, available - minPaneSize)
            return min(max(position, minPaneSize), maxPosition)
        }

        private func dividerHitRectContains(_ point: NSPoint, rect: NSRect) -> Bool {
            point.x >= rect.minX &&
                point.x <= rect.maxX &&
                point.y >= rect.minY &&
                point.y <= rect.maxY
        }
#if DEBUG
        private func debugLogDividerDragSkip(
            _ reason: String,
            splitView: NSSplitView,
            event: NSEvent? = nil,
            location: NSPoint? = nil,
            dividerRect: NSRect? = nil,
            hitRect: NSRect? = nil
        ) {
            var message = "divider.dragCheck.skip split=\(splitState.id.uuidString.prefix(5)) reason=\(reason)"
            if let event {
                let ageMs = Int(((ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000).rounded())
                message += " eventType=\(event.type.rawValue) ageMs=\(ageMs)"
            } else {
                message += " event=nil"
            }
            message += " splitWin=\(splitView.window?.windowNumber ?? -1)"
            if let location {
                message += " loc=\(debugPointString(location))"
            }
            if let dividerRect {
                message += " divider=\(debugRectString(dividerRect))"
            }
            if let hitRect {
                message += " hit=\(debugRectString(hitRect))"
            }
            dlog(message)
        }
#endif
        /// Apply external position changes to the NSSplitView
        func setPositionSafely(_ position: CGFloat, in splitView: NSSplitView, layout: Bool = true) {
            // setPosition lays the split out synchronously.
            if isTornDown?() == true { return }
            let token = dividerLifecycle.token
            dividerLifecycle.interaction = .syncing(resume: dividerLifecycle.interaction)
            splitContainerProgrammaticSyncDepth += 1
            defer {
                if dividerLifecycle.token == token,
                   case .syncing(let resume) = dividerLifecycle.interaction {
                    dividerLifecycle.interaction = resume
                }
                splitContainerProgrammaticSyncDepth = max(0, splitContainerProgrammaticSyncDepth - 1)
            }
            let clampedPosition = clampedDividerPosition(position, in: splitView)
            splitView.setPosition(clampedPosition, ofDividerAt: 0)
            if layout {
                splitView.layoutSubtreeIfNeeded()
            }
        }

        func syncPosition(_ statePosition: CGFloat, in splitView: NSSplitView) {
            guard !isSyncingProgrammatically else { return }
            guard splitContainerProgrammaticSyncDepth == 0 else { return }

            guard splitView.arrangedSubviews.count >= 2 else {
                // Structural updates can temporarily remove an arranged subview.
                // A subsequent update/layout pass will re-apply the model position.
#if DEBUG
                BonsplitDebugCounters.recordArrangedSubviewUnderflow()
#endif
                return
            }

            let availableSize = splitAvailableSize(in: splitView)

            // During view reparenting, NSSplitView can briefly report 0-sized bounds.
            // A later layout pass with real bounds will apply the model ratio.
            guard availableSize > 0 else { return }
            let stateBounds = normalizedDividerBounds(in: splitView)
            let clampedStatePosition = max(
                stateBounds.lowerBound,
                min(stateBounds.upperBound, statePosition)
            )

            // Keep the view in sync even if the model hasn't changed. Structural updates (pane↔split)
            // can temporarily reset divider positions; lastAppliedPosition alone isn't enough.
            let currentDividerPixels: CGFloat = {
                let firstSubview = splitView.arrangedSubviews[0]
                return splitState.orientation == .horizontal ? firstSubview.frame.width : firstSubview.frame.height
            }()
            let currentNormalized = max(
                stateBounds.lowerBound,
                min(stateBounds.upperBound, currentDividerPixels / availableSize)
            )

            if abs(clampedStatePosition - lastAppliedPosition) <= 0.01 &&
                abs(currentNormalized - clampedStatePosition) <= 0.01 {
                return
            }

            let pixelPosition = availableSize * clampedStatePosition
            let token = dividerLifecycle.token
            setPositionSafely(pixelPosition, in: splitView, layout: true)
            guard dividerLifecycle.token == token else { return }
            lastAppliedPosition = clampedStatePosition
        }

        func splitViewWillResizeSubviews(_ notification: Notification) {
            guard let splitView = notification.object as? NSSplitView else { return }
            // If the left mouse button isn't down, this can't be an interactive divider drag.
            // (`splitViewWillResizeSubviews` can fire for programmatic/layout-driven resizes too.)
            guard (NSEvent.pressedMouseButtons & 1) != 0 else {
#if DEBUG
                if let event = NSApp.currentEvent,
                   event.type == .leftMouseDown || event.type == .leftMouseDragged {
                    debugLogDividerDragSkip("leftMouseNotPressed", splitView: splitView, event: event)
                }
#endif
                isDragging = false
                removeDragEndMonitor()
                return
            }

            // If we're already tracking an active drag, keep the flag until mouse-up.
            if isDragging {
                return
            }

            guard let event = NSApp.currentEvent else {
#if DEBUG
                debugLogDividerDragSkip("noCurrentEvent", splitView: splitView, event: nil)
#endif
                return
            }

            // Only treat this as a divider drag if the pointer is actually on the divider.
            // This delegate callback can also fire during window resizes or structural updates,
            // and persisting divider ratios in those cases can permanently collapse a pane.
            let now = ProcessInfo.processInfo.systemUptime
            // `NSApp.currentEvent` can be stale when called from async UI work (e.g. socket commands).
            // Only trust very recent events.
            guard (now - event.timestamp) < 0.1 else {
#if DEBUG
                debugLogDividerDragSkip("staleCurrentEvent", splitView: splitView, event: event)
#endif
                return
            }
            guard event.type == .leftMouseDown || event.type == .leftMouseDragged else {
#if DEBUG
                debugLogDividerDragSkip("wrongEventType", splitView: splitView, event: event)
#endif
                return
            }
            guard event.window == splitView.window else {
#if DEBUG
                debugLogDividerDragSkip("windowMismatch", splitView: splitView, event: event)
#endif
                return
            }
            guard splitView.arrangedSubviews.count >= 2 else {
#if DEBUG
                debugLogDividerDragSkip("arrangedUnderflow", splitView: splitView, event: event)
#endif
                return
            }

            let location = splitView.convert(event.locationInWindow, from: nil)
            let a = splitView.arrangedSubviews[0].frame
            let b = splitView.arrangedSubviews[1].frame
            let thickness = splitView.dividerThickness
            let dividerRect: NSRect
            if splitView.isVertical {
                // If we don't have real frames yet (during structural updates), don't infer dragging.
                guard a.width > 1, b.width > 1 else {
#if DEBUG
                    debugLogDividerDragSkip("invalidSubviewWidths", splitView: splitView, event: event, location: location)
#endif
                    return
                }
                // Vertical divider between left/right arranged subviews.
                let x = max(0, a.maxX)
                dividerRect = NSRect(x: x, y: 0, width: thickness, height: splitView.bounds.height)
            } else {
                guard a.height > 1, b.height > 1 else {
#if DEBUG
                    debugLogDividerDragSkip("invalidSubviewHeights", splitView: splitView, event: event, location: location)
#endif
                    return
                }
                // Horizontal divider between top/bottom arranged subviews.
                let y = max(0, a.maxY)
                dividerRect = NSRect(x: 0, y: y, width: splitView.bounds.width, height: thickness)
            }
            // Match the divider's expanded effective rect and treat the max edge
            // as inside so drag tracking doesn't miss when AppKit reports a point
            // exactly on the divider boundary during multi-split resizes.
            let hitRect = dividerRect.insetBy(dx: -5, dy: -5)
            if dividerHitRectContains(location, rect: hitRect) {
                isDragging = true
                installDragEndMonitor()
#if DEBUG
                dlog(
                    "divider.dragStart split=\(splitState.id.uuidString.prefix(5)) loc=\(debugPointString(location)) divider=\(debugRectString(dividerRect)) hit=\(debugRectString(hitRect))"
                )
#endif
            } else {
#if DEBUG
                debugLogDividerDragSkip(
                    "hitRectMiss",
                    splitView: splitView,
                    event: event,
                    location: location,
                    dividerRect: dividerRect,
                    hitRect: hitRect
                )
#endif
            }
        }

        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let splitView = notification.object as? NSSplitView else { return }
#if DEBUG
            let subframes = splitView.arrangedSubviews.enumerated().map { (i, v) in
                "\(i)=\(Int(v.frame.width))x\(Int(v.frame.height))"
            }.joined(separator: " ")
            dlog("split.didResize split=\(splitState.id.uuidString.prefix(5)) orient=\(splitState.orientation == .horizontal ? "H" : "V") container=\(Int(splitView.frame.width))x\(Int(splitView.frame.height)) subs=[\(subframes)] sync=\(isSyncingProgrammatically ? 1 : 0)")
#endif
            if isSyncingProgrammatically || splitContainerProgrammaticSyncDepth > 0 {
                return
            }
            // Prevent stale drag state from persisting through programmatic/async resizes.
            let leftDown = (NSEvent.pressedMouseButtons & 1) != 0
            if !leftDown {
#if DEBUG
                if isDragging {
                    dlog("divider.dragStateReset split=\(splitState.id.uuidString.prefix(5)) reason=leftMouseReleased")
                }
#endif
                isDragging = false
                removeDragEndMonitor()
            }
            // During structural updates (pane↔split), arranged subviews can be temporarily removed.
            // Avoid persisting a dividerPosition derived from a transient 1-subview layout.
            guard splitView.arrangedSubviews.count >= 2 else {
#if DEBUG
                BonsplitDebugCounters.recordArrangedSubviewUnderflow()
#endif
                return
            }

            let availableSize = splitAvailableSize(in: splitView)

            guard availableSize > 0 else { return }

            if let firstSubview = splitView.arrangedSubviews.first {
                let dividerPosition = splitState.orientation == .horizontal
                    ? firstSubview.frame.width
                    : firstSubview.frame.height

                var normalizedPosition = dividerPosition / availableSize

                // Never persist a fully-collapsed pane ratio. (This can happen if we ever
                // see a transient 0-sized layout during a drag or structural update.)
                let normalizedBounds = normalizedDividerBounds(in: splitView)
                normalizedPosition = max(
                    normalizedBounds.lowerBound,
                    min(normalizedBounds.upperBound, normalizedPosition)
                )

                // Snap to 0.5 if very close (prevents pixel-rounding drift)
                if abs(normalizedPosition - 0.5) < 0.01 {
                    normalizedPosition = 0.5
                }

                // Check if drag ended (mouse up)
                let wasDragging = isDragging && leftDown
                if let event = NSApp.currentEvent, event.type == .leftMouseUp {
#if DEBUG
                    dlog("divider.dragEnd split=\(splitState.id.uuidString.prefix(5))")
#endif
                    isDragging = false
                    removeDragEndMonitor()
                }

                // Only update the model when the user is actively dragging. For other resizes
                // (window resizes, view reparenting, pane↔split structural updates), the model's
                // dividerPosition should remain stable; syncPosition() will keep the view aligned.
                guard wasDragging else {
#if DEBUG
                    let eventType = NSApp.currentEvent.map { String(describing: $0.type) } ?? "none"
                    dlog(
                        "divider.resizeIgnored split=\(splitState.id.uuidString.prefix(5)) eventType=\(eventType) leftDown=\(leftDown ? 1 : 0) isDragging=\(isDragging ? 1 : 0) normalized=\(String(format: "%.3f", normalizedPosition)) model=\(String(format: "%.3f", self.splitState.dividerPosition))"
                    )
#endif
                    let statePosition = self.splitState.dividerPosition
                    // Re-assert synchronously. setPositionSafely sets isSyncingProgrammatically=true,
                    // so the recursive splitViewDidResizeSubviews call is caught by the guard above.
                    // Deferring to the next runloop turn would allow the transient frame to propagate
                    // through SwiftUI layout → ghostty terminal resize → reflow, causing content shifts.
                    self.syncPosition(statePosition, in: splitView)
                    self.onGeometryChange?(false)
                    return
                }

                // NSSplitView delegate callbacks already arrive on the main thread.
                // Deferring this write through a Task can replay stale divider ratios
                // via updateNSView() and make fast drags snap back to older positions.
#if DEBUG
                dlog(
                    "divider.dragUpdate split=\(splitState.id.uuidString.prefix(5)) normalized=\(String(format: "%.3f", normalizedPosition)) px=\(Int(dividerPosition.rounded())) available=\(Int(availableSize.rounded()))"
                )
#endif
                self.splitState.dividerPosition = normalizedPosition
                self.lastAppliedPosition = normalizedPosition
                // Notify geometry change with drag state
                self.onGeometryChange?(wasDragging)
            }
        }

        func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect, forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
            let expanded = drawnRect.insetBy(dx: -5, dy: -5)
            return proposedEffectiveRect.union(expanded)
        }

        func splitView(_ splitView: NSSplitView, additionalEffectiveRectOfDividerAt dividerIndex: Int) -> NSRect {
            guard splitView.arrangedSubviews.count >= dividerIndex + 2 else { return .zero }

            let first = splitView.arrangedSubviews[dividerIndex].frame
            let second = splitView.arrangedSubviews[dividerIndex + 1].frame
            let thickness = splitView.dividerThickness

            let dividerRect: NSRect
            if splitView.isVertical {
                guard first.width > 1, second.width > 1 else { return .zero }
                let x = max(0, first.maxX)
                dividerRect = NSRect(x: x, y: 0, width: thickness, height: splitView.bounds.height)
            } else {
                guard first.height > 1, second.height > 1 else { return .zero }
                let y = max(0, first.maxY)
                dividerRect = NSRect(x: 0, y: y, width: splitView.bounds.width, height: thickness)
            }

            return dividerRect.insetBy(dx: -5, dy: -5)
        }

        func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            return max(proposedMinimumPosition, effectiveMinimumPaneSize(in: splitView))
        }

        func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
            let availableSize = splitAvailableSize(in: splitView)
            let minimumPaneSize = effectiveMinimumPaneSize(in: splitView)
            let maxCoordinate = max(minimumPaneSize, availableSize - minimumPaneSize)
            return min(proposedMaximumPosition, maxCoordinate)
        }
    }
}
