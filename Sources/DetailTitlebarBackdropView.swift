import AppKit
import ObjectiveC
import QuartzCore

/// Visual specification for the detail column's top titlebar backdrop strip.
struct DetailTitlebarBackdropSpec: Equatable {
    let isDark: Bool
    let appearanceName: NSAppearance.Name
    let baseFillColor: NSColor?
    let hoverTintColor: NSColor
    let hoverMaterial: NSVisualEffectView.Material
}

/// Pure policy resolving the detail-column titlebar backdrop appearance from the
/// active terminal's color, opacity, window-glass setting, and fullscreen state.
enum DetailTitlebarBackdropPolicy {
    static let defaultFallbackDark = NSColor(srgbRed: 0.153, green: 0.157, blue: 0.133, alpha: 1.0)

    /// Prefers a per-surface OSC 11 override when present, then the configured default
    /// terminal background when it has been resolved away from AppKit's `.windowBackgroundColor`
    /// placeholder; otherwise falls back to Ghostty's dark baseline so startup never flashes white.
    static func effectiveTerminalColor(
        surfaceOverride: NSColor?,
        defaultBackground: NSColor,
        fallbackDark: NSColor = defaultFallbackDark
    ) -> NSColor {
        if let surfaceOverride {
            return surfaceOverride
        }
        if defaultBackground.type == .catalog && defaultBackground == NSColor.windowBackgroundColor {
            return fallbackDark
        }
        return defaultBackground
    }

    static func resolve(
        terminalColor: NSColor,
        terminalOpacity: Double,
        isWholeWindowGlass: Bool,
        isFullScreen: Bool
    ) -> DetailTitlebarBackdropSpec {
        let clampedOpacity = max(0.0, min(1.0, terminalOpacity))
        let isDark = !terminalColor.isLightColor
        let appearanceName: NSAppearance.Name = isDark ? .darkAqua : .aqua

        let baseFillColor: NSColor?
        if isFullScreen || isWholeWindowGlass {
            baseFillColor = nil
        } else if clampedOpacity >= 0.999 {
            baseFillColor = terminalColor.withAlphaComponent(1.0)
        } else {
            baseFillColor = terminalColor.withAlphaComponent(CGFloat(clampedOpacity))
        }

        // `.hudWindow` under `.darkAqua` yields a deep dark frost over dark terminals in
        // macOS Light Mode; `.headerView` under `.aqua` yields a crisp light frost.
        let hoverMaterial: NSVisualEffectView.Material = isDark ? .hudWindow : .headerView

        // Subtle luminance-matched frost tint keeps the hover band readable even over
        // pure `#000000` black or `#FFFFFF` white terminals.
        let hoverTintColor: NSColor = isDark
            ? NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.11)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.28)

        return DetailTitlebarBackdropSpec(
            isDark: isDark,
            appearanceName: appearanceName,
            baseFillColor: baseFillColor,
            hoverTintColor: hoverTintColor,
            hoverMaterial: hoverMaterial
        )
    }
}

/// Pure hover-visibility state machine for the detail-column titlebar blur strip.
struct DetailTitlebarHoverState: Equatable {
    var isWindowKey: Bool = false
    var isPointerInsideHeader: Bool = false
    var isFullScreen: Bool = false

    var showsHoverBlur: Bool {
        isWindowKey && isPointerInsideHeader && !isFullScreen
    }

    var targetHoverAlpha: CGFloat {
        showsHoverBlur ? 1.0 : 0.0
    }
}

/// Extends the active terminal's background cleanly behind the detail column's top
/// toolbar strip and reveals a subtle, feathered translucent blur on pointer hover.
@MainActor
final class DetailTitlebarBackdropView: NSView {
    static let defaultHeaderHeight: CGFloat = 40
    private static let featherEdgeHeight: CGFloat = 10
    private static let hoverEnterDuration: TimeInterval = 0.18
    private static let hoverExitDuration: TimeInterval = 0.22
    private static var windowAssociationKey: UInt8 = 0

    private final class WeakBox {
        weak var value: DetailTitlebarBackdropView?
        init(_ value: DetailTitlebarBackdropView) { self.value = value }
    }

    static func backdrop(for window: NSWindow) -> DetailTitlebarBackdropView? {
        (objc_getAssociatedObject(window, &windowAssociationKey) as? WeakBox)?.value
    }

    static func update(
        in window: NSWindow,
        surfaceOverride: NSColor?,
        defaultBackground: NSColor,
        terminalOpacity: Double,
        isWholeWindowGlass: Bool
    ) {
        backdrop(for: window)?.updateAppearance(
            surfaceOverride: surfaceOverride,
            defaultBackground: defaultBackground,
            terminalOpacity: terminalOpacity,
            isWholeWindowGlass: isWholeWindowGlass
        )
    }

    static func updateWholeWindowGlass(
        in window: NSWindow,
        isWholeWindowGlass: Bool,
        defaultBackground: NSColor,
        terminalOpacity: Double
    ) {
        backdrop(for: window)?.updateWholeWindowGlass(
            isWholeWindowGlass,
            fallbackDefaultBackground: defaultBackground,
            terminalOpacity: terminalOpacity
        )
    }

    private static func register(_ view: DetailTitlebarBackdropView, for window: NSWindow) {
        objc_setAssociatedObject(window, &windowAssociationKey, WeakBox(view), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private static func unregister(_ view: DetailTitlebarBackdropView, from window: NSWindow) {
        guard backdrop(for: window) === view else { return }
        objc_setAssociatedObject(window, &windowAssociationKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private let baseColorLayer = CALayer()
    private let hoverContainerView = NSView(frame: .zero)
    private let visualEffectView = NSVisualEffectView(frame: .zero)
    private let tintOverlayView = NSView(frame: .zero)
    private let tintLayer = CALayer()
    private let featherMaskLayer = CAGradientLayer()

    private var hoverTrackingArea: NSTrackingArea?
    private var appObservers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []

    private var surfaceBackgroundOverride: NSColor?
    private var defaultBackgroundColor: NSColor
    private var terminalOpacity: Double
    private var isWholeWindowGlass: Bool
    private var hoverState = DetailTitlebarHoverState()
    private var currentSpec: DetailTitlebarBackdropSpec

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        let initialDefault = GhosttyApp.shared.defaultBackgroundColor
        let initialColor = DetailTitlebarBackdropPolicy.effectiveTerminalColor(
            surfaceOverride: nil,
            defaultBackground: initialDefault
        )
        let initialOpacity = GhosttyApp.shared.effectiveTerminalBackgroundOpacity
        let initialGlass = programaShouldUseTransparentBackgroundWindow()
        self.surfaceBackgroundOverride = nil
        self.defaultBackgroundColor = initialDefault
        self.terminalOpacity = initialOpacity
        self.isWholeWindowGlass = initialGlass
        self.currentSpec = DetailTitlebarBackdropPolicy.resolve(
            terminalColor: initialColor,
            terminalOpacity: initialOpacity,
            isWholeWindowGlass: initialGlass,
            isFullScreen: false
        )
        super.init(frame: frameRect)
        setupLayersAndSubviews()
        applySpec(currentSpec)
        installAppObservers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let center = NotificationCenter.default
        for token in appObservers {
            center.removeObserver(token)
        }
        for token in windowObservers {
            center.removeObserver(token)
        }
    }

    /// Always transparent to pointer and key hit-testing so toolbar items, tab pills,
    /// drag zones, and keyboard routing are never intercepted.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    private func setupLayersAndSubviews() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false

        // Keep base fill in a dedicated sublayer so window transparency walks that clear
        // NSView.layer.backgroundColor cannot wipe out the active terminal header fill.
        baseColorLayer.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        layer?.addSublayer(baseColorLayer)

        hoverContainerView.wantsLayer = true
        hoverContainerView.layer?.backgroundColor = NSColor.clear.cgColor
        hoverContainerView.layer?.isOpaque = false
        hoverContainerView.alphaValue = 0.0

        visualEffectView.blendingMode = .withinWindow
        visualEffectView.state = .active
        visualEffectView.autoresizingMask = [.width, .height]

        tintOverlayView.wantsLayer = true
        tintOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
        tintOverlayView.layer?.isOpaque = false
        tintOverlayView.autoresizingMask = [.width, .height]
        tintLayer.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        tintOverlayView.layer?.addSublayer(tintLayer)

        hoverContainerView.addSubview(visualEffectView)
        hoverContainerView.addSubview(tintOverlayView, positioned: .above, relativeTo: visualEffectView)

        // Unflipped NSView coordinates: y=1 is top edge, y=0 is bottom edge.
        featherMaskLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        featherMaskLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        featherMaskLayer.colors = [
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.black.withAlphaComponent(0.0).cgColor,
        ]
        featherMaskLayer.locations = [0.0, 0.8, 1.0]
        featherMaskLayer.actions = ["bounds": NSNull(), "position": NSNull(), "locations": NSNull()]
        hoverContainerView.layer?.mask = featherMaskLayer

        addSubview(hoverContainerView)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseColorLayer.frame = bounds
        hoverContainerView.frame = bounds
        visualEffectView.frame = hoverContainerView.bounds
        tintOverlayView.frame = hoverContainerView.bounds
        tintLayer.frame = tintOverlayView.bounds
        featherMaskLayer.frame = hoverContainerView.bounds
        let featherFraction = bounds.height > 0 ? min(0.35, Self.featherEdgeHeight / bounds.height) : 0.2
        let fadeStart = NSNumber(value: max(0.0, 1.0 - featherFraction))
        featherMaskLayer.locations = [0.0, fadeStart, 1.0]
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
            self.hoverTrackingArea = nil
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        hoverState.isWindowKey = window?.isKeyWindow ?? true
        hoverState.isPointerInsideHeader = true
        applyHoverAlpha(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        hoverState.isPointerInsideHeader = false
        applyHoverAlpha(animated: true)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let oldWindow = window, oldWindow !== newWindow {
            Self.unregister(self, from: oldWindow)
            removeWindowObservers()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        guard let window else {
            hoverState.isWindowKey = false
            hoverState.isPointerInsideHeader = false
            hoverState.isFullScreen = false
            applyHoverAlpha(animated: false)
            return
        }
        Self.register(self, for: window)
        installWindowObservers(for: window)
        hoverState.isWindowKey = window.isKeyWindow
        hoverState.isFullScreen = window.styleMask.contains(.fullScreen)
        hoverState.isPointerInsideHeader = false
        recomputeAndApplySpec()
        applyHoverAlpha(animated: false)
    }

    func updateAppearance(
        terminalColor: NSColor,
        terminalOpacity: Double,
        isWholeWindowGlass: Bool
    ) {
        updateAppearance(
            surfaceOverride: terminalColor,
            defaultBackground: defaultBackgroundColor,
            terminalOpacity: terminalOpacity,
            isWholeWindowGlass: isWholeWindowGlass
        )
    }

    func updateAppearance(
        surfaceOverride: NSColor?,
        defaultBackground: NSColor,
        terminalOpacity: Double,
        isWholeWindowGlass: Bool
    ) {
        self.surfaceBackgroundOverride = surfaceOverride
        self.defaultBackgroundColor = defaultBackground
        self.terminalOpacity = terminalOpacity
        self.isWholeWindowGlass = isWholeWindowGlass
        recomputeAndApplySpec()
    }

    func updateWholeWindowGlass(
        _ isWholeWindowGlass: Bool,
        fallbackDefaultBackground: NSColor,
        terminalOpacity: Double
    ) {
        self.isWholeWindowGlass = isWholeWindowGlass
        self.terminalOpacity = terminalOpacity
        self.defaultBackgroundColor = fallbackDefaultBackground
        recomputeAndApplySpec()
    }

    private func installAppObservers() {
        let center = NotificationCenter.default
        appObservers.append(
            center.addObserver(forName: .ghosttyDefaultBackgroundDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshFromGhosttyDefaults(clearSurfaceOverride: false)
                }
            }
        )
        appObservers.append(
            center.addObserver(forName: .ghosttyConfigDidReload, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshFromGhosttyDefaults(clearSurfaceOverride: true)
                }
            }
        )
    }

    private func installWindowObservers(for window: NSWindow) {
        let center = NotificationCenter.default
        windowObservers.append(
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hoverState.isWindowKey = true
                    if let currentWindow = self.window {
                        let pointInView = self.convert(currentWindow.mouseLocationOutsideOfEventStream, from: nil)
                        self.hoverState.isPointerInsideHeader = self.bounds.contains(pointInView)
                    }
                    self.applyHoverAlpha(animated: true)
                }
            }
        )
        windowObservers.append(
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hoverState.isWindowKey = false
                    self.hoverState.isPointerInsideHeader = false
                    self.applyHoverAlpha(animated: true)
                }
            }
        )
        windowObservers.append(
            center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hoverState.isFullScreen = true
                    self.hoverState.isPointerInsideHeader = false
                    self.recomputeAndApplySpec()
                    self.applyHoverAlpha(animated: false)
                }
            }
        )
        windowObservers.append(
            center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hoverState.isFullScreen = false
                    self.recomputeAndApplySpec()
                    self.applyHoverAlpha(animated: false)
                    if let currentWindow = self.window {
                        MainWindowToolbar.clearOpaqueTitlebarBackgroundIfNeeded(in: currentWindow)
                    }
                }
            }
        )
    }

    private func removeWindowObservers() {
        let center = NotificationCenter.default
        for token in windowObservers {
            center.removeObserver(token)
        }
        windowObservers.removeAll()
    }

    private func refreshFromGhosttyDefaults(clearSurfaceOverride: Bool) {
        if clearSurfaceOverride {
            surfaceBackgroundOverride = nil
        }
        defaultBackgroundColor = GhosttyApp.shared.defaultBackgroundColor
        terminalOpacity = GhosttyApp.shared.effectiveTerminalBackgroundOpacity
        isWholeWindowGlass = programaShouldUseTransparentBackgroundWindow()
        recomputeAndApplySpec()
    }

    private func recomputeAndApplySpec() {
        let effectiveColor = DetailTitlebarBackdropPolicy.effectiveTerminalColor(
            surfaceOverride: surfaceBackgroundOverride,
            defaultBackground: defaultBackgroundColor
        )
        let nextSpec = DetailTitlebarBackdropPolicy.resolve(
            terminalColor: effectiveColor,
            terminalOpacity: terminalOpacity,
            isWholeWindowGlass: isWholeWindowGlass,
            isFullScreen: hoverState.isFullScreen
        )
        guard nextSpec != currentSpec else { return }
        currentSpec = nextSpec
        applySpec(nextSpec)
    }

    private func applySpec(_ spec: DetailTitlebarBackdropSpec) {
        let targetAppearance = NSAppearance(named: spec.appearanceName)
        if appearance?.name != spec.appearanceName {
            appearance = targetAppearance
        }
        if visualEffectView.appearance?.name != spec.appearanceName {
            visualEffectView.appearance = targetAppearance
        }
        if visualEffectView.material != spec.hoverMaterial {
            visualEffectView.material = spec.hoverMaterial
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseColorLayer.backgroundColor = spec.baseFillColor?.cgColor ?? NSColor.clear.cgColor
        tintLayer.backgroundColor = spec.hoverTintColor.cgColor
        CATransaction.commit()
    }

    private func applyHoverAlpha(animated: Bool) {
        let target = hoverState.targetHoverAlpha
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !shouldAnimate {
            hoverContainerView.alphaValue = target
            return
        }
        let duration = target > 0 ? Self.hoverEnterDuration : Self.hoverExitDuration
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            hoverContainerView.animator().alphaValue = target
        }
    }

    // MARK: - Testing Seams

    var currentSpecForTesting: DetailTitlebarBackdropSpec { currentSpec }
    var hoverContainerAlphaForTesting: CGFloat { hoverContainerView.alphaValue }
    var hoverVisualEffectAppearanceNameForTesting: NSAppearance.Name? { visualEffectView.appearance?.name }
    var baseFillCGColorForTesting: CGColor? { baseColorLayer.backgroundColor }

    func setHoverStateForTesting(
        isWindowKey: Bool,
        isPointerInsideHeader: Bool,
        isFullScreen: Bool = false,
        animated: Bool = false
    ) {
        hoverState = DetailTitlebarHoverState(
            isWindowKey: isWindowKey,
            isPointerInsideHeader: isPointerInsideHeader,
            isFullScreen: isFullScreen
        )
        recomputeAndApplySpec()
        applyHoverAlpha(animated: animated)
    }
}
