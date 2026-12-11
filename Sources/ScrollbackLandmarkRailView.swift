import AppKit
import QuartzCore

/// Quiet, fade-when-idle vertical rail mounted along the trailing edge of an
/// overflowing terminal scroll view to visualize and scrub scrollback landmarks.
@MainActor
final class ScrollbackLandmarkRailView: NSView {
    nonisolated static let railWidth: CGFloat = 18

    private enum Layout {
        static let verticalInset: CGFloat = 8
        static let trackWidth: CGFloat = 6
        static let idleThumbWidth: CGFloat = 4
        static let activeThumbWidth: CGFloat = 6
        static let minThumbHeight: CGFloat = 12
        static let subtleTickWidth: CGFloat = 8
        static let prominentTickWidth: CGFloat = 10
        static let newSinceTickWidth: CGFloat = 12
        static let highlightedTickWidth: CGFloat = 12
        static let highlightedNewSinceTickWidth: CGFloat = 14
        static let standardTickHeight: CGFloat = 2
        static let prominentTickHeight: CGFloat = 2.5
        static let lensHorizontalGap: CGFloat = 8
        static let lensParentPadding: CGFloat = 8
    }

    private enum Opacity {
        static let idle: CGFloat = 0.22
        static let active: CGFloat = 0.95
        static let fadeDuration: TimeInterval = 0.16
        static let updatePulseDuration: TimeInterval = 1.8
        static let jumpPulseDuration: TimeInterval = 1.6
    }

    var onJumpToLandmark: ((ScrollbackLandmark) -> Void)?

    private weak var store: ScrollbackLandmarkStore?
    private weak var previewLensParentView: NSView?
    private let previewLensView = ScrollbackLandmarkPreviewLensView(frame: .zero)

    private var cachedLandmarks: [ScrollbackLandmark] = []
    private var cachedTotalRows: UInt64 = 0
    private var cachedViewportRows: UInt64 = 0
    private var cachedViewportOffset: UInt64 = 0

    private var trackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var isScrubbing = false
    private var isPulseActive = false
    private var hoveredLandmarkID: UUID?
    private var pulsedLandmarkID: UUID?
    private var lastScrubbedLandmarkID: UUID?
    private var pulseFadeWorkItem: DispatchWorkItem?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        alphaValue = Opacity.idle
        isHidden = true
        setAccessibilityRole(.group)
        setAccessibilityLabel(
            String(
                localized: "scrollback.landmarks.rail.accessibilityLabel",
                defaultValue: "Scrollback landmarks"
            )
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        pulseFadeWorkItem?.cancel()
    }

    func attachPreviewLens(to parentView: NSView) {
        previewLensParentView = parentView
        if previewLensView.superview !== parentView {
            previewLensView.removeFromSuperview()
            if superview === parentView {
                parentView.addSubview(previewLensView, positioned: .above, relativeTo: self)
            } else {
                parentView.addSubview(previewLensView)
            }
        }
        previewLensView.isHidden = true
        if let hovered = activeHoveredLandmark() {
            positionAndShowPreviewLens(for: hovered, animated: false)
        }
    }

    func update(store: ScrollbackLandmarkStore, pulse: Bool = false) {
        self.store = store

        let shouldShow = store.isOverflowing && store.hasAnyDisplayLandmarks
        guard shouldShow else {
            if !isHidden || !cachedLandmarks.isEmpty {
                hideAndReset()
            }
            return
        }

        let landmarks = store.allDisplayLandmarks
        let totalRows = store.totalRows
        let viewportRows = store.viewportRows
        let viewportOffset = store.viewportOffset

        let didChangeVisibility = isHidden
        let didChangeData = didChangeVisibility
            || totalRows != cachedTotalRows
            || viewportRows != cachedViewportRows
            || viewportOffset != cachedViewportOffset
            || landmarks != cachedLandmarks

        cachedTotalRows = totalRows
        cachedViewportRows = viewportRows
        cachedViewportOffset = viewportOffset
        cachedLandmarks = landmarks

        if didChangeVisibility {
            isHidden = false
            applyTargetAlpha(animated: false)
        }

        if pulse {
            triggerPulse(for: nil, duration: Opacity.updatePulseDuration)
        }

        if let hoveredID = hoveredLandmarkID {
            if let updatedHovered = cachedLandmarks.first(where: { $0.id == hoveredID }) {
                positionAndShowPreviewLens(for: updatedHovered, animated: false)
            } else {
                hoveredLandmarkID = nil
                previewLensView.hide(animated: false)
            }
        }

        if didChangeData {
            needsDisplay = true
        }
    }

    func pulse(for landmarkID: UUID? = nil) {
        guard let store, store.isOverflowing, store.hasAnyDisplayLandmarks else { return }
        if isHidden {
            isHidden = false
        }
        triggerPulse(for: landmarkID, duration: Opacity.jumpPulseDuration)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if !isHidden {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func layout() {
        super.layout()
        if let hovered = activeHoveredLandmark() {
            positionAndShowPreviewLens(for: hovered, animated: false)
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        cancelPulseAndHover()
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil {
            cancelPulseAndHover()
            previewLensView.removeFromSuperview()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            cancelPulseAndHover()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHidden else { return }
        isPointerInside = true
        applyTargetAlpha(animated: true)
        updateHover(at: convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isHidden else { return }
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        if !isScrubbing {
            clearHover(animated: true)
            applyTargetAlpha(animated: true)
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isHidden else { return }
        isScrubbing = true
        lastScrubbedLandmarkID = nil
        applyTargetAlpha(animated: true)
        scrub(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isHidden, isScrubbing else { return }
        scrub(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        isScrubbing = false
        lastScrubbedLandmarkID = nil
        let point = convert(event.locationInWindow, from: nil)
        isPointerInside = bounds.contains(point)
        if isPointerInside {
            updateHover(at: point)
        } else {
            clearHover(animated: true)
            applyTargetAlpha(animated: true)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isHidden, bounds.width > 0, bounds.height > 0,
              let context = NSGraphicsContext.current?.cgContext else {
            return
        }

        let trackRect = makeTrackRect()
        guard trackRect.height > 0 else { return }

        let isInteractive = isPointerInside || isScrubbing

        // 1. Subtle vertical track capsule while hovering or scrubbing.
        if isInteractive {
            let capsuleRect = CGRect(
                x: round((bounds.width - Layout.trackWidth) * 0.5),
                y: trackRect.minY,
                width: Layout.trackWidth,
                height: trackRect.height
            )
            let capsulePath = CGPath(
                roundedRect: capsuleRect,
                cornerWidth: Layout.trackWidth * 0.5,
                cornerHeight: Layout.trackWidth * 0.5,
                transform: nil
            )
            context.setFillColor(NSColor.labelColor.withAlphaComponent(0.08).cgColor)
            context.addPath(capsulePath)
            context.fillPath()

            context.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.06).cgColor)
            context.setLineWidth(0.5)
            context.addPath(capsulePath)
            context.strokePath()
        }

        // 2. Subtle viewport thumb indicator showing current visible span within totalRows.
        drawViewportThumb(in: context, trackRect: trackRect, isInteractive: isInteractive)

        // 3. Landmark ticks drawn in zero-allocation ascending displayPriority passes so
        // prominent/attention ticks always paint above subtle ticks, matching nearestLandmark hit-testing.
        let highlightedID = hoveredLandmarkID ?? pulsedLandmarkID

        for priority in 1...4 {
            for landmark in cachedLandmarks {
                if landmark.id == highlightedID || landmark.kind.displayPriority != priority {
                    continue
                }
                drawTick(landmark, in: context, trackRect: trackRect, isHighlighted: false)
            }
        }

        if let highlightedID,
           let highlighted = cachedLandmarks.first(where: { $0.id == highlightedID }) {
            drawTick(highlighted, in: context, trackRect: trackRect, isHighlighted: true)
        }
    }

    // MARK: - Private Drawing Helpers

    private func makeTrackRect() -> CGRect {
        let inset = min(Layout.verticalInset, bounds.height * 0.25)
        let height = max(0, bounds.height - inset * 2)
        return CGRect(x: 0, y: inset, width: bounds.width, height: height)
    }

    private func yPosition(forNormalized norm: CGFloat, in trackRect: CGRect) -> CGFloat {
        let clamped = min(max(norm, 0), 1)
        return trackRect.minY + clamped * trackRect.height
    }

    private func normalizedPosition(for row: UInt64) -> CGFloat {
        if let store {
            return store.normalizedPosition(for: row)
        }
        guard cachedTotalRows > 1 else { return 0 }
        let clampedRow = min(row, cachedTotalRows - 1)
        return CGFloat(clampedRow) / CGFloat(cachedTotalRows - 1)
    }

    private func drawViewportThumb(
        in context: CGContext,
        trackRect: CGRect,
        isInteractive: Bool
    ) {
        guard cachedTotalRows > 0, cachedViewportRows > 0 else { return }

        let total = CGFloat(cachedTotalRows)
        let startNorm = min(max(CGFloat(cachedViewportOffset) / total, 0), 1)
        let endNorm = min(max(CGFloat(cachedViewportOffset &+ cachedViewportRows) / total, startNorm), 1)

        let rawTop = trackRect.minY + startNorm * trackRect.height
        let rawHeight = (endNorm - startNorm) * trackRect.height
        let thumbHeight = min(trackRect.height, max(Layout.minThumbHeight, rawHeight))
        let maxTop = trackRect.maxY - thumbHeight
        let thumbTop = min(max(rawTop, trackRect.minY), maxTop)

        let thumbWidth = isInteractive ? Layout.activeThumbWidth : Layout.idleThumbWidth
        let thumbRect = CGRect(
            x: (bounds.width - thumbWidth) * 0.5,
            y: thumbTop,
            width: thumbWidth,
            height: thumbHeight
        )
        let radius = thumbWidth * 0.5
        let path = CGPath(roundedRect: thumbRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let alpha: CGFloat = isInteractive ? 0.22 : 0.14
        context.setFillColor(NSColor.labelColor.withAlphaComponent(alpha).cgColor)
        context.addPath(path)
        context.fillPath()
    }

    private func drawTick(
        _ landmark: ScrollbackLandmark,
        in context: CGContext,
        trackRect: CGRect,
        isHighlighted: Bool
    ) {
        let normY = normalizedPosition(for: landmark.row)
        let centerY = yPosition(forNormalized: normY, in: trackRect)

        let baseColor = Self.tickColor(for: landmark.kind)
        let fillAlpha = isHighlighted ? 1.0 : Self.tickAlpha(for: landmark.kind)
        let width = tickWidth(for: landmark.kind, isHighlighted: isHighlighted)
        let height: CGFloat = (isHighlighted || landmark.kind == .newSince)
            ? Layout.prominentTickHeight
            : Layout.standardTickHeight

        let tickRect = CGRect(
            x: (bounds.width - width) * 0.5,
            y: centerY - height * 0.5,
            width: width,
            height: height
        )

        if isHighlighted {
            let haloRect = tickRect.insetBy(dx: -1.5, dy: -1.5)
            let haloRadius = haloRect.height * 0.5
            let haloPath = CGPath(
                roundedRect: haloRect,
                cornerWidth: haloRadius,
                cornerHeight: haloRadius,
                transform: nil
            )
            context.setFillColor(baseColor.withAlphaComponent(0.28).cgColor)
            context.addPath(haloPath)
            context.fillPath()
        }

        let radius = height * 0.5
        let path = CGPath(roundedRect: tickRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.setFillColor(baseColor.withAlphaComponent(fillAlpha).cgColor)
        context.addPath(path)
        context.fillPath()
    }

    private func tickWidth(for kind: ScrollbackLandmarkKind, isHighlighted: Bool) -> CGFloat {
        if isHighlighted {
            return kind == .newSince ? Layout.highlightedNewSinceTickWidth : Layout.highlightedTickWidth
        }
        switch kind {
        case .newSince:
            return Layout.newSinceTickWidth
        case .agentWaitingForHuman, .agentFailed, .agentDone:
            return Layout.prominentTickWidth
        case .commandFinished(let exitCode, _):
            if let exitCode, exitCode != 0 {
                return Layout.prominentTickWidth
            }
            return Layout.subtleTickWidth
        case .userPrompt, .agentWorking:
            return Layout.subtleTickWidth
        }
    }

    static func tickColor(for kind: ScrollbackLandmarkKind) -> NSColor {
        switch kind {
        case .userPrompt:
            return .systemBlue
        case .commandFinished(let exitCode, _):
            if let exitCode, exitCode != 0 {
                return .systemRed
            }
            return .secondaryLabelColor
        case .agentWorking:
            return .systemTeal
        case .agentWaitingForHuman:
            return .systemOrange
        case .agentDone:
            return .systemGreen
        case .agentFailed:
            return .systemRed
        case .newSince:
            return .systemPurple
        }
    }

    private static func tickAlpha(for kind: ScrollbackLandmarkKind) -> CGFloat {
        switch kind {
        case .userPrompt:
            return 0.68
        case .commandFinished(let exitCode, _):
            if let exitCode, exitCode != 0 {
                return 0.92
            }
            return 0.62
        case .agentWorking:
            return 0.72
        case .agentWaitingForHuman:
            return 0.96
        case .agentDone:
            return 0.86
        case .agentFailed:
            return 0.96
        case .newSince:
            return 0.92
        }
    }

    // MARK: - Private Interaction & Pulse State

    private func triggerPulse(for landmarkID: UUID?, duration: TimeInterval) {
        pulseFadeWorkItem?.cancel()
        isPulseActive = true
        if let landmarkID {
            pulsedLandmarkID = landmarkID
        }
        applyTargetAlpha(animated: true)
        needsDisplay = true

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isPulseActive = false
            self.pulsedLandmarkID = nil
            self.pulseFadeWorkItem = nil
            self.applyTargetAlpha(animated: true)
            self.needsDisplay = true
        }
        pulseFadeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: workItem)
    }

    private func applyTargetAlpha(animated: Bool) {
        let targetAlpha: CGFloat = (isPointerInside || isScrubbing || isPulseActive)
            ? Opacity.active
            : Opacity.idle
        guard abs(alphaValue - targetAlpha) > 0.005 else { return }

        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = targetAlpha
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = Opacity.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = targetAlpha
        }
    }

    private func normalizedY(for localPoint: NSPoint) -> CGFloat {
        let trackRect = makeTrackRect()
        guard trackRect.height > 0 else { return 0 }
        return min(max((localPoint.y - trackRect.minY) / trackRect.height, 0), 1)
    }

    private func nearestLandmark(at localPoint: NSPoint, minPixelThreshold: CGFloat) -> ScrollbackLandmark? {
        guard let store else { return nil }
        let trackRect = makeTrackRect()
        let pixelDistance = minPixelThreshold / max(trackRect.height, 1)
        let maxDistance = max(0.04, min(0.16, pixelDistance))
        return store.nearestLandmark(
            toNormalizedY: normalizedY(for: localPoint),
            maxDistance: maxDistance
        )
    }

    private func updateHover(at localPoint: NSPoint) {
        let nearest = nearestLandmark(at: localPoint, minPixelThreshold: 10)
        if nearest?.id == hoveredLandmarkID {
            if let nearest {
                positionAndShowPreviewLens(for: nearest, animated: false)
            }
            return
        }

        hoveredLandmarkID = nearest?.id
        needsDisplay = true

        if let nearest {
            positionAndShowPreviewLens(for: nearest, animated: true)
        } else {
            previewLensView.hide(animated: true)
        }
    }

    private func scrub(at localPoint: NSPoint) {
        guard let nearest = nearestLandmark(at: localPoint, minPixelThreshold: 14) else {
            return
        }

        if hoveredLandmarkID != nearest.id {
            hoveredLandmarkID = nearest.id
            needsDisplay = true
        }
        positionAndShowPreviewLens(for: nearest, animated: false)

        if lastScrubbedLandmarkID != nearest.id {
            lastScrubbedLandmarkID = nearest.id
            onJumpToLandmark?(nearest)
        }
    }

    private func activeHoveredLandmark() -> ScrollbackLandmark? {
        guard let hoveredLandmarkID else { return nil }
        return cachedLandmarks.first(where: { $0.id == hoveredLandmarkID })
    }

    private func positionAndShowPreviewLens(for landmark: ScrollbackLandmark, animated: Bool) {
        guard let parentView = previewLensParentView, !isHidden else { return }
        if previewLensView.superview !== parentView {
            attachPreviewLens(to: parentView)
        }

        let availableWidth = max(140, parentView.bounds.width - Self.railWidth - Layout.lensHorizontalGap - Layout.lensParentPadding * 2)
        let maxLensWidth = min(260, availableWidth)
        previewLensView.configure(with: landmark, maxWidth: maxLensWidth)

        let lensSize = previewLensView.fittingSize
        let trackRect = makeTrackRect()
        let tickYInRail = yPosition(forNormalized: normalizedPosition(for: landmark.row), in: trackRect)
        let tickPointInParent = parentView.convert(NSPoint(x: 0, y: tickYInRail), from: self)
        let railRectInParent = parentView.convert(bounds, from: self)

        let idealX = railRectInParent.minX - Layout.lensHorizontalGap - lensSize.width
        let minX = parentView.bounds.minX + Layout.lensParentPadding
        let lensX = max(minX, idealX)

        let idealY = tickPointInParent.y - lensSize.height * 0.5
        let minY = parentView.bounds.minY + Layout.lensParentPadding
        let maxY = max(minY, parentView.bounds.maxY - lensSize.height - Layout.lensParentPadding)
        let lensY = min(max(idealY, minY), maxY)

        previewLensView.frame = NSRect(
            x: round(lensX),
            y: round(lensY),
            width: ceil(lensSize.width),
            height: ceil(lensSize.height)
        )
        previewLensView.show(animated: animated)
    }

    private func clearHover(animated: Bool) {
        hoveredLandmarkID = nil
        previewLensView.hide(animated: animated)
    }

    private func cancelPulseAndHover() {
        pulseFadeWorkItem?.cancel()
        pulseFadeWorkItem = nil
        isPulseActive = false
        isPointerInside = false
        isScrubbing = false
        hoveredLandmarkID = nil
        pulsedLandmarkID = nil
        lastScrubbedLandmarkID = nil
        previewLensView.hide(animated: false)
    }

    private func hideAndReset() {
        cancelPulseAndHover()
        cachedLandmarks.removeAll(keepingCapacity: true)
        cachedTotalRows = 0
        cachedViewportRows = 0
        cachedViewportOffset = 0
        alphaValue = Opacity.idle
        isHidden = true
    }
}

/// Pass-through floating preview pill shown beside a hovered or scrubbed
/// landmark tick on `ScrollbackLandmarkRailView`.
@MainActor
final class ScrollbackLandmarkPreviewLensView: NSView {
    private enum Layout {
        static let horizontalPadding: CGFloat = 10
        static let verticalPadding: CGFloat = 7
        static let dotSize: CGFloat = 7
        static let titleRowSpacing: CGFloat = 6
        static let verticalSpacing: CGFloat = 3
        static let cornerRadius: CGFloat = 10
        static let minWidth: CGFloat = 110
    }

    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private let backgroundView = FlippedPassthroughVisualEffectView(frame: .zero)
    private let statusDotView = NSView(frame: .zero)
    private let titleLabel = NSTextField(labelWithString: "")
    private let timestampLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    private var currentLandmark: ScrollbackLandmark?
    private var currentAccentColor: NSColor?
    private var currentMaxWidth: CGFloat = 260
    private var cachedFittingSize = NSSize(width: 140, height: 28)

    override var acceptsFirstResponder: Bool { false }
    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { cachedFittingSize }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
    }

    func configure(with landmark: ScrollbackLandmark, maxWidth: CGFloat) {
        let clampedMaxWidth = max(Layout.minWidth, maxWidth)
        if currentLandmark == landmark && abs(currentMaxWidth - clampedMaxWidth) < 0.5 {
            return
        }
        currentLandmark = landmark
        currentMaxWidth = clampedMaxWidth

        let accentColor = ScrollbackLandmarkRailView.tickColor(for: landmark.kind)
        currentAccentColor = accentColor
        updateLayerColors()

        let resolvedTitle = landmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.stringValue = resolvedTitle.isEmpty
            ? Self.fallbackTitle(for: landmark.kind)
            : resolvedTitle

        timestampLabel.stringValue = Self.formattedTimestamp(for: landmark.timestamp)

        let resolvedDetail = Self.resolvedDetailText(for: landmark)
        detailLabel.stringValue = resolvedDetail ?? ""
        detailLabel.isHidden = resolvedDetail == nil

        layoutContent(maxWidth: clampedMaxWidth)
    }

    func show(animated: Bool) {
        guard isHidden || alphaValue < 0.99 else { return }
        if isHidden {
            alphaValue = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 1
            isHidden = false
        }
        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.10
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = 1
        }
    }

    func hide(animated: Bool) {
        guard !isHidden else { return }
        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 0
            isHidden = true
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.10
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.alphaValue <= 0.01 else { return }
                self.isHidden = true
            }
        })
    }

    override func layout() {
        super.layout()
        backgroundView.frame = bounds
    }

    // MARK: - Private Setup & Layout

    private func setupViews() {
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.22
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -2)

        backgroundView.wantsLayer = true
        backgroundView.material = .hudWindow
        backgroundView.blendingMode = .withinWindow
        backgroundView.state = .active
        backgroundView.layer?.cornerRadius = Layout.cornerRadius
        backgroundView.layer?.cornerCurve = .continuous
        backgroundView.layer?.masksToBounds = true
        backgroundView.layer?.borderWidth = 1
        addSubview(backgroundView)

        statusDotView.wantsLayer = true
        statusDotView.layer?.cornerRadius = Layout.dotSize * 0.5
        statusDotView.layer?.masksToBounds = true
        backgroundView.addSubview(statusDotView)

        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        backgroundView.addSubview(titleLabel)

        timestampLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        timestampLabel.textColor = .secondaryLabelColor
        timestampLabel.alignment = .right
        timestampLabel.maximumNumberOfLines = 1
        backgroundView.addSubview(timestampLabel)

        detailLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        detailLabel.isHidden = true
        backgroundView.addSubview(detailLabel)

        updateLayerColors()
        isHidden = true
    }

    private func updateLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            backgroundView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            if let currentAccentColor {
                statusDotView.layer?.backgroundColor = currentAccentColor.cgColor
            }
        }
    }

    private func layoutContent(maxWidth: CGFloat) {
        let timeSize = timestampLabel.intrinsicContentSize
        let rawTitleSize = titleLabel.intrinsicContentSize
        let rawDetailSize = detailLabel.isHidden ? .zero : detailLabel.intrinsicContentSize

        let contentMaxWidth = max(Layout.minWidth - Layout.horizontalPadding * 2, maxWidth - Layout.horizontalPadding * 2)
        let topRowFixedWidth = Layout.dotSize + Layout.titleRowSpacing + Layout.titleRowSpacing + ceil(timeSize.width)
        let maxTitleWidth = max(40, contentMaxWidth - topRowFixedWidth)
        let titleWidth = min(ceil(rawTitleSize.width), maxTitleWidth)
        let topRowWidth = topRowFixedWidth + titleWidth

        let detailWidth = detailLabel.isHidden
            ? 0
            : min(ceil(rawDetailSize.width), max(40, contentMaxWidth - Layout.dotSize - Layout.titleRowSpacing))
        let secondRowTotalWidth = detailLabel.isHidden
            ? 0
            : Layout.dotSize + Layout.titleRowSpacing + detailWidth

        let innerWidth = max(topRowWidth, secondRowTotalWidth)
        let totalWidth = min(maxWidth, max(Layout.minWidth, innerWidth + Layout.horizontalPadding * 2))

        let topRowHeight = max(ceil(rawTitleSize.height), ceil(timeSize.height), Layout.dotSize)
        let detailHeight = detailLabel.isHidden ? 0 : ceil(rawDetailSize.height)
        let totalHeight = Layout.verticalPadding * 2
            + topRowHeight
            + (detailLabel.isHidden ? 0 : Layout.verticalSpacing + detailHeight)

        cachedFittingSize = NSSize(width: ceil(totalWidth), height: ceil(totalHeight))

        let usableInnerWidth = cachedFittingSize.width - Layout.horizontalPadding * 2
        let dotY = Layout.verticalPadding + (topRowHeight - Layout.dotSize) * 0.5
        statusDotView.frame = NSRect(
            x: Layout.horizontalPadding,
            y: round(dotY),
            width: Layout.dotSize,
            height: Layout.dotSize
        )

        let timeWidth = ceil(timeSize.width)
        let timeX = cachedFittingSize.width - Layout.horizontalPadding - timeWidth
        let timeY = Layout.verticalPadding + (topRowHeight - ceil(timeSize.height)) * 0.5
        timestampLabel.frame = NSRect(
            x: floor(timeX),
            y: round(timeY),
            width: timeWidth,
            height: ceil(timeSize.height)
        )

        let titleX = Layout.horizontalPadding + Layout.dotSize + Layout.titleRowSpacing
        let availableTitleWidth = max(20, timeX - Layout.titleRowSpacing - titleX)
        let titleY = Layout.verticalPadding + (topRowHeight - ceil(rawTitleSize.height)) * 0.5
        titleLabel.frame = NSRect(
            x: titleX,
            y: round(titleY),
            width: availableTitleWidth,
            height: ceil(rawTitleSize.height)
        )

        if !detailLabel.isHidden {
            let detailX = titleX
            let detailY = Layout.verticalPadding + topRowHeight + Layout.verticalSpacing
            let availableDetailWidth = max(20, usableInnerWidth - Layout.dotSize - Layout.titleRowSpacing)
            detailLabel.frame = NSRect(
                x: detailX,
                y: round(detailY),
                width: availableDetailWidth,
                height: detailHeight
            )
        }
    }

    private static func fallbackTitle(for kind: ScrollbackLandmarkKind) -> String {
        switch kind {
        case .userPrompt:
            return String(localized: "scrollback.landmarks.kind.userPrompt", defaultValue: "Prompt")
        case .commandFinished(let exitCode, _):
            if let exitCode, exitCode != 0 {
                return String(localized: "scrollback.landmarks.kind.commandFailed", defaultValue: "Command failed")
            }
            return String(localized: "scrollback.landmarks.kind.commandFinished", defaultValue: "Command finished")
        case .agentWorking:
            return String(localized: "scrollback.landmarks.kind.agentWorking", defaultValue: "Agent working")
        case .agentWaitingForHuman:
            return String(localized: "scrollback.landmarks.kind.agentWaitingForHuman", defaultValue: "Waiting for input")
        case .agentDone:
            return String(localized: "scrollback.landmarks.kind.agentDone", defaultValue: "Agent finished")
        case .agentFailed:
            return String(localized: "scrollback.landmarks.kind.agentFailed", defaultValue: "Agent failed")
        case .newSince:
            return String(localized: "scrollback.landmarks.kind.newSince", defaultValue: "New output")
        }
    }

    private static func resolvedDetailText(for landmark: ScrollbackLandmark) -> String? {
        if let rawDetail = landmark.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDetail.isEmpty {
            return rawDetail
        }
        if case .commandFinished(let exitCode, let durationSeconds) = landmark.kind {
            if let exitCode, exitCode != 0 {
                if let durationSeconds, durationSeconds >= 0.1 {
                    let durationText = formattedDuration(durationSeconds)
                    return String(
                        format: String(
                            localized: "scrollback.landmarks.command.exitAndDuration",
                            defaultValue: "Exit %1$d · %2$@"
                        ),
                        exitCode,
                        durationText
                    )
                }
                return String(
                    format: String(
                        localized: "scrollback.landmarks.command.exitCode",
                        defaultValue: "Exit %d"
                    ),
                    exitCode
                )
            }
            if let durationSeconds, durationSeconds >= 0.1 {
                return formattedDuration(durationSeconds)
            }
        }
        return nil
    }

    private static func formattedDuration(_ seconds: TimeInterval) -> String {
        if seconds < 10 {
            return String(
                format: String(
                    localized: "scrollback.landmarks.duration.subTenSeconds",
                    defaultValue: "%.1fs"
                ),
                seconds
            )
        }
        let whole = Int64(seconds.rounded())
        if whole < 60 {
            return String(
                format: String(
                    localized: "scrollback.landmarks.duration.seconds",
                    defaultValue: "%llds"
                ),
                whole
            )
        }
        let minutes = whole / 60
        let remainingSeconds = whole % 60
        if remainingSeconds == 0 {
            return String(
                format: String(
                    localized: "scrollback.landmarks.duration.minutes",
                    defaultValue: "%lldm"
                ),
                minutes
            )
        }
        return String(
            format: String(
                localized: "scrollback.landmarks.duration.minutesSeconds",
                defaultValue: "%1$lldm %2$llds"
            ),
            minutes,
            remainingSeconds
        )
    }

    private static func formattedTimestamp(for date: Date) -> String {
        let elapsed = max(0, Date().timeIntervalSince(date))
        if elapsed < 45 {
            return String(localized: "scrollback.landmarks.time.justNow", defaultValue: "Just now")
        }
        if elapsed < 3600 {
            let minutes = max(1, Int(elapsed / 60))
            return String(
                format: String(localized: "scrollback.landmarks.time.minutesAgo", defaultValue: "%lldm ago"),
                Int64(minutes)
            )
        }
        if elapsed < 6 * 3600 {
            let hours = max(1, Int(elapsed / 3600))
            return String(
                format: String(localized: "scrollback.landmarks.time.hoursAgo", defaultValue: "%lldh ago"),
                Int64(hours)
            )
        }
        return shortTimeFormatter.string(from: date)
    }
}

private final class FlippedPassthroughVisualEffectView: NSVisualEffectView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
