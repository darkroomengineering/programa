import AppKit
import QuartzCore

/// Lightweight pass-through AppKit overlay that renders either an in-viewport
/// "New since" horizontal hairline divider or an off-screen floating catch-up
/// pill above the terminal viewport.
@MainActor
final class ScrollbackNewSinceOverlayView: NSView {
    private enum DisplayMode: Equatable {
        case hidden
        case inViewport(since: Date, markerRow: UInt64, hairlineY: CGFloat)
        case offScreenAbove(since: Date, markerRow: UInt64, newRowCount: UInt64)
    }

    private enum Layout {
        static let horizontalInset: CGFloat = 10
        static let trailingRailClearance: CGFloat = ScrollbackLandmarkRailView.railWidth + 10
        static let pillTopMargin: CGFloat = 8
        static let pillHeight: CGFloat = 26
        static let pillEdgeInset: CGFloat = 3
        static let pillJumpLeadingPadding: CGFloat = 8
        static let pillJumpTrailingPadding: CGFloat = 7
        static let pillIconSize: CGFloat = 10
        static let pillIconSpacing: CGFloat = 5
        static let pillDismissSize: CGFloat = 20
        static let pillJumpToDismissGap: CGFloat = 2
        static let pillMinWidth: CGFloat = 116
        static let hairlineLeftInset: CGFloat = 10
        static let hairlineFadeWidth: CGFloat = 24
        static let hairlineBadgeGap: CGFloat = 8
        static let hairlineBadgeHeight: CGFloat = 20
        static let hairlineDotSize: CGFloat = 5
        static let hairlineBadgeLeadingPadding: CGFloat = 7
        static let hairlineDotSpacing: CGFloat = 5
        static let hairlineDismissGap: CGFloat = 4
        static let hairlineDismissSize: CGFloat = 14
        static let hairlineBadgeTrailingPadding: CGFloat = 3
        static let fadeInDuration: TimeInterval = 0.14
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var onJumpToNewSince: ((UInt64) -> Void)?
    var onDismiss: (() -> Void)?

    private var displayMode: DisplayMode = .hidden
    private var lastTopInset: CGFloat = 0
    private var cachedSinceDate: Date?
    private var cachedTimeString: String = ""
    private var cachedPillTimeString: String?
    private var cachedPillRowCount: UInt64?

    // Mode 2: Off-screen floating catch-up pill.
    private let pillContainerView = NSView(frame: .zero)
    private let pillBackgroundView = NSVisualEffectView(frame: .zero)
    private let pillJumpButton = NonFocusStealingPillButton(frame: .zero)
    private let pillArrowView = NSImageView(frame: .zero)
    private let pillTitleLabel = NSTextField(labelWithString: "")
    private let pillDismissButton = NonFocusStealingPillButton(frame: .zero)

    // Mode 1: In-viewport hairline trailing badge & subtle dismiss button.
    private let hairlineBadgeContainerView = NSView(frame: .zero)
    private let hairlineBadgeBackgroundView = NSVisualEffectView(frame: .zero)
    private let hairlineAccentDotView = NSView(frame: .zero)
    private let hairlineLabel = NSTextField(labelWithString: "")
    private let hairlineDismissButton = NonFocusStealingPillButton(frame: .zero)

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        if NSApp.currentEvent?.type == .scrollWheel {
            return nil
        }

        let localPoint = superview.map { convert(point, from: $0) } ?? point

        if !pillContainerView.isHidden, pillContainerView.frame.contains(localPoint) {
            let dismissRect = convert(pillDismissButton.bounds, from: pillDismissButton)
            if dismissRect.contains(localPoint) {
                return pillDismissButton
            }
            return pillJumpButton
        }

        if !hairlineDismissButton.isHidden {
            let dismissRect = convert(hairlineDismissButton.bounds, from: hairlineDismissButton)
            if dismissRect.contains(localPoint) {
                return hairlineDismissButton
            }
        }

        return nil
    }

    func update(store: ScrollbackLandmarkStore, cellHeight: CGFloat, topInset: CGFloat) {
        guard case .showingMarker(let since, let markerRow, let newRowCount) = store.catchUpState else {
            if displayMode != .hidden || !isHidden {
                applyDisplayMode(.hidden, topInset: topInset)
            }
            return
        }

        let viewportStart = store.viewportOffset
        let viewportEnd = store.viewportOffset &+ store.viewportRows
        let safeCellHeight = max(cellHeight, 1)

        let nextMode: DisplayMode
        if markerRow >= viewportStart && markerRow < viewportEnd {
            let hairlineY = CGFloat(markerRow - viewportStart) * safeCellHeight
            nextMode = .inViewport(since: since, markerRow: markerRow, hairlineY: hairlineY)
        } else if markerRow < viewportStart {
            nextMode = .offScreenAbove(since: since, markerRow: markerRow, newRowCount: newRowCount)
        } else {
            // The marker is below the current viewport (user scrolled above it).
            nextMode = .hidden
        }

        if isEquivalent(displayMode, nextMode) && abs(lastTopInset - topInset) < 0.5 {
            return
        }

        applyDisplayMode(nextMode, topInset: topInset)
    }

    override func layout() {
        super.layout()
        layoutActiveMode()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
        if case .inViewport = displayMode {
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard case .inViewport(_, _, let hairlineY) = displayMode,
              !isHidden,
              bounds.width > 0,
              bounds.height > 0,
              let context = NSGraphicsContext.current?.cgContext else {
            return
        }

        let minLineY = max(lastTopInset, 0)
        let backingScale = window?.backingScaleFactor ?? 2.0
        let strokeWidth = 1.0 / max(backingScale, 1.0)
        let alignedY = floor(hairlineY * backingScale) / backingScale + strokeWidth * 0.5
        guard alignedY >= minLineY && alignedY <= bounds.height else { return }

        let lineStartX = Layout.hairlineLeftInset
        let lineEndX = hairlineBadgeContainerView.isHidden
            ? max(lineStartX, bounds.width - Layout.trailingRailClearance)
            : max(lineStartX, hairlineBadgeContainerView.frame.minX - Layout.hairlineBadgeGap)

        let lineLength = lineEndX - lineStartX
        guard lineLength > 8 else { return }

        let fadeFraction = min(0.25, Layout.hairlineFadeWidth / lineLength)
        var startColor = NSColor.clear.cgColor
        var midColor = NSColor.systemPurple.withAlphaComponent(0.28).cgColor
        var endColor = NSColor.systemPurple.withAlphaComponent(0.42).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            startColor = NSColor.systemPurple.withAlphaComponent(0.0).cgColor
            midColor = NSColor.systemPurple.withAlphaComponent(0.26).cgColor
            endColor = NSColor.systemPurple.withAlphaComponent(0.42).cgColor
        }

        let lineRect = CGRect(
            x: lineStartX,
            y: alignedY - strokeWidth * 0.5,
            width: lineLength,
            height: strokeWidth
        )

        context.saveGState()
        context.clip(to: lineRect)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [startColor, midColor, endColor] as CFArray,
            locations: [0.0, fadeFraction, 1.0]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: lineStartX, y: alignedY),
                end: CGPoint(x: lineEndX, y: alignedY),
                options: []
            )
        } else {
            context.setFillColor(midColor)
            context.fill(lineRect)
        }
        context.restoreGState()
    }

    // MARK: - Actions

    @objc private func handleJumpAction() {
        guard case .offScreenAbove(_, let markerRow, _) = displayMode else { return }
        onJumpToNewSince?(markerRow)
    }

    @objc private func handleDismissAction() {
        onDismiss?()
    }

    // MARK: - Private State Application

    private func isEquivalent(_ lhs: DisplayMode, _ rhs: DisplayMode) -> Bool {
        switch (lhs, rhs) {
        case (.hidden, .hidden):
            return true
        case let (.inViewport(s1, r1, y1), .inViewport(s2, r2, y2)):
            return s1 == s2 && r1 == r2 && abs(y1 - y2) < 0.5
        case let (.offScreenAbove(s1, r1, c1), .offScreenAbove(s2, r2, c2)):
            return s1 == s2 && r1 == r2 && c1 == c2
        default:
            return false
        }
    }

    private func applyDisplayMode(_ nextMode: DisplayMode, topInset: CGFloat) {
        let previousMode = displayMode
        let wasHidden = previousMode == .hidden || isHidden
        displayMode = nextMode
        lastTopInset = topInset

        switch nextMode {
        case .hidden:
            pillContainerView.isHidden = true
            hairlineBadgeContainerView.isHidden = true
            hairlineDismissButton.isHidden = true
            isHidden = true
            alphaValue = 1
            if case .inViewport = previousMode {
                needsDisplay = true
            }

        case .inViewport(let since, _, _):
            let timeText = formattedTimeString(for: since)
            updateHairlineLabel(timeText: timeText)
            pillContainerView.isHidden = true
            hairlineBadgeContainerView.isHidden = false
            hairlineDismissButton.isHidden = false
            revealIfNeeded(wasHidden: wasHidden)
            layoutHairlineBadge()
            needsDisplay = true

        case .offScreenAbove(let since, _, let newRowCount):
            let timeText = formattedTimeString(for: since)
            updatePillContent(timeText: timeText, newRowCount: newRowCount)
            hairlineBadgeContainerView.isHidden = true
            hairlineDismissButton.isHidden = true
            pillContainerView.isHidden = false
            revealIfNeeded(wasHidden: wasHidden)
            layoutPill()
            if case .inViewport = previousMode {
                needsDisplay = true
            }
        }
    }

    private func revealIfNeeded(wasHidden: Bool) {
        guard wasHidden else {
            isHidden = false
            alphaValue = 1
            return
        }
        isHidden = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            alphaValue = 1
            return
        }
        alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Layout.fadeInDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = 1
        }
    }

    private func formattedTimeString(for date: Date) -> String {
        if cachedSinceDate == date, !cachedTimeString.isEmpty {
            return cachedTimeString
        }
        let formatted = Self.timeFormatter.string(from: date)
        cachedSinceDate = date
        cachedTimeString = formatted
        cachedPillRowCount = nil
        return formatted
    }

    private func updateHairlineLabel(timeText: String) {
        let labelText = String(
            format: String(
                localized: "scrollback.newSince.hairlineLabel",
                defaultValue: "New since %@"
            ),
            timeText
        )
        if hairlineLabel.stringValue != labelText {
            hairlineLabel.stringValue = labelText
        }
    }

    private func updatePillContent(timeText: String, newRowCount: UInt64) {
        if cachedPillRowCount == newRowCount, cachedPillTimeString == timeText {
            return
        }
        cachedPillRowCount = newRowCount
        cachedPillTimeString = timeText

        let titleText: String
        switch newRowCount {
        case 0:
            titleText = String(
                format: String(
                    localized: "scrollback.newSince.pill.noCount",
                    defaultValue: "New since %@"
                ),
                timeText
            )
        case 1:
            titleText = String(
                format: String(
                    localized: "scrollback.newSince.pill.oneLine",
                    defaultValue: "New since %1$@ · %2$llu line"
                ),
                timeText,
                newRowCount
            )
        default:
            titleText = String(
                format: String(
                    localized: "scrollback.newSince.pill.manyLines",
                    defaultValue: "New since %1$@ · %2$llu lines"
                ),
                timeText,
                newRowCount
            )
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = .left

        let attributed = NSMutableAttributedString(
            string: titleText,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )
        if let separatorRange = (titleText as NSString).range(of: " · ").toOptionalRange() {
            let suffixRange = NSRange(
                location: separatorRange.location,
                length: (titleText as NSString).length - separatorRange.location
            )
            attributed.addAttributes(
                [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ],
                range: suffixRange
            )
        }

        pillTitleLabel.attributedStringValue = attributed
        pillJumpButton.setAccessibilityLabel(
            String(
                format: String(
                    localized: "scrollback.newSince.pill.accessibilityLabel",
                    defaultValue: "Jump to new output since %@"
                ),
                timeText
            )
        )
    }

    // MARK: - Private Setup & Layout

    private func setupViews() {
        wantsLayer = true
        layer?.masksToBounds = false
        isHidden = true

        // Floating off-screen catch-up pill.
        pillContainerView.wantsLayer = true
        pillContainerView.layer?.masksToBounds = false
        pillContainerView.layer?.shadowColor = NSColor.black.cgColor
        pillContainerView.layer?.shadowOpacity = 0.18
        pillContainerView.layer?.shadowRadius = 8
        pillContainerView.layer?.shadowOffset = CGSize(width: 0, height: -2)
        pillContainerView.isHidden = true
        addSubview(pillContainerView)

        pillBackgroundView.wantsLayer = true
        pillBackgroundView.material = .hudWindow
        pillBackgroundView.blendingMode = .withinWindow
        pillBackgroundView.state = .active
        pillBackgroundView.layer?.cornerRadius = Layout.pillHeight * 0.5
        pillBackgroundView.layer?.cornerCurve = .continuous
        pillBackgroundView.layer?.masksToBounds = true
        pillBackgroundView.layer?.borderWidth = 0.5
        pillContainerView.addSubview(pillBackgroundView)

        pillJumpButton.target = self
        pillJumpButton.action = #selector(handleJumpAction)
        pillJumpButton.title = ""
        pillJumpButton.layer?.cornerRadius = (Layout.pillHeight - Layout.pillEdgeInset * 2) * 0.5
        pillJumpButton.layer?.cornerCurve = .continuous
        pillBackgroundView.addSubview(pillJumpButton)

        let arrowConfig = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        pillArrowView.image = NSImage(
            systemSymbolName: "arrow.up",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(arrowConfig)
        pillArrowView.imageScaling = .scaleProportionallyDown
        pillArrowView.contentTintColor = NSColor.systemPurple.withAlphaComponent(0.9)
        pillJumpButton.addSubview(pillArrowView)

        pillTitleLabel.lineBreakMode = .byTruncatingTail
        pillTitleLabel.maximumNumberOfLines = 1
        pillTitleLabel.isSelectable = false
        pillJumpButton.addSubview(pillTitleLabel)

        let dismissSymbolConfig = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)
        let dismissImage = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: String(
                localized: "scrollback.newSince.dismiss.accessibilityLabel",
                defaultValue: "Dismiss new output marker"
            )
        )?.withSymbolConfiguration(dismissSymbolConfig)

        pillDismissButton.target = self
        pillDismissButton.action = #selector(handleDismissAction)
        pillDismissButton.image = dismissImage
        pillDismissButton.imagePosition = .imageOnly
        pillDismissButton.idleTintColor = .tertiaryLabelColor
        pillDismissButton.hoveredTintColor = .labelColor
        pillDismissButton.layer?.cornerRadius = Layout.pillDismissSize * 0.5
        pillDismissButton.layer?.cornerCurve = .continuous
        pillDismissButton.setAccessibilityLabel(
            String(
                localized: "scrollback.newSince.dismiss.accessibilityLabel",
                defaultValue: "Dismiss new output marker"
            )
        )
        pillBackgroundView.addSubview(pillDismissButton)

        // In-viewport hairline badge + subtle dismiss button.
        hairlineBadgeContainerView.wantsLayer = true
        hairlineBadgeContainerView.layer?.masksToBounds = false
        hairlineBadgeContainerView.layer?.shadowColor = NSColor.black.cgColor
        hairlineBadgeContainerView.layer?.shadowOpacity = 0.14
        hairlineBadgeContainerView.layer?.shadowRadius = 4
        hairlineBadgeContainerView.layer?.shadowOffset = CGSize(width: 0, height: -1)
        hairlineBadgeContainerView.isHidden = true
        addSubview(hairlineBadgeContainerView)

        hairlineBadgeBackgroundView.wantsLayer = true
        hairlineBadgeBackgroundView.material = .hudWindow
        hairlineBadgeBackgroundView.blendingMode = .withinWindow
        hairlineBadgeBackgroundView.state = .active
        hairlineBadgeBackgroundView.layer?.cornerRadius = Layout.hairlineBadgeHeight * 0.5
        hairlineBadgeBackgroundView.layer?.cornerCurve = .continuous
        hairlineBadgeBackgroundView.layer?.masksToBounds = true
        hairlineBadgeBackgroundView.layer?.borderWidth = 0.5
        hairlineBadgeContainerView.addSubview(hairlineBadgeBackgroundView)

        hairlineAccentDotView.wantsLayer = true
        hairlineAccentDotView.layer?.cornerRadius = Layout.hairlineDotSize * 0.5
        hairlineAccentDotView.layer?.masksToBounds = true
        hairlineBadgeBackgroundView.addSubview(hairlineAccentDotView)

        hairlineLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        hairlineLabel.textColor = .secondaryLabelColor
        hairlineLabel.lineBreakMode = .byTruncatingTail
        hairlineLabel.maximumNumberOfLines = 1
        hairlineBadgeBackgroundView.addSubview(hairlineLabel)

        let tinyDismissConfig = NSImage.SymbolConfiguration(pointSize: 7.5, weight: .semibold)
        let tinyDismissImage = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: String(
                localized: "scrollback.newSince.dismiss.accessibilityLabel",
                defaultValue: "Dismiss new output marker"
            )
        )?.withSymbolConfiguration(tinyDismissConfig)

        hairlineDismissButton.target = self
        hairlineDismissButton.action = #selector(handleDismissAction)
        hairlineDismissButton.image = tinyDismissImage
        hairlineDismissButton.imagePosition = .imageOnly
        hairlineDismissButton.idleTintColor = .tertiaryLabelColor
        hairlineDismissButton.hoveredTintColor = .labelColor
        hairlineDismissButton.layer?.cornerRadius = Layout.hairlineDismissSize * 0.5
        hairlineDismissButton.layer?.cornerCurve = .continuous
        hairlineDismissButton.setAccessibilityLabel(
            String(
                localized: "scrollback.newSince.dismiss.accessibilityLabel",
                defaultValue: "Dismiss new output marker"
            )
        )
        hairlineDismissButton.isHidden = true
        hairlineBadgeBackgroundView.addSubview(hairlineDismissButton)

        updateLayerColors()
    }

    private func updateLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let hairlineBorder = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            pillBackgroundView.layer?.borderColor = hairlineBorder
            hairlineBadgeBackgroundView.layer?.borderColor = hairlineBorder
            hairlineAccentDotView.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.85).cgColor
            pillArrowView.contentTintColor = NSColor.systemPurple.withAlphaComponent(0.9)
        }
    }

    private func layoutActiveMode() {
        switch displayMode {
        case .hidden:
            return
        case .inViewport:
            layoutHairlineBadge()
            needsDisplay = true
        case .offScreenAbove:
            layoutPill()
        }
    }

    private func layoutPill() {
        guard bounds.width > 0, bounds.height > 0 else { return }

        let maxAllowedWidth = max(
            Layout.pillMinWidth,
            bounds.width - Layout.horizontalInset - Layout.trailingRailClearance
        )
        let titleSize = pillTitleLabel.attributedStringValue.size()
        let measuredTitleWidth = ceil(titleSize.width)
        let measuredTitleHeight = ceil(titleSize.height)
        let desiredJumpWidth = Layout.pillJumpLeadingPadding
            + Layout.pillIconSize
            + Layout.pillIconSpacing
            + measuredTitleWidth
            + Layout.pillJumpTrailingPadding
        let desiredTotalWidth = Layout.pillEdgeInset
            + desiredJumpWidth
            + Layout.pillJumpToDismissGap
            + Layout.pillDismissSize
            + Layout.pillEdgeInset
        let pillWidth = min(maxAllowedWidth, max(Layout.pillMinWidth, desiredTotalWidth))

        let usableRight = bounds.width - Layout.trailingRailClearance
        let centeredX = (bounds.width - pillWidth) * 0.5
        let clampedX = min(max(Layout.horizontalInset, centeredX), max(Layout.horizontalInset, usableRight - pillWidth))
        let pillY = max(lastTopInset, 0) + Layout.pillTopMargin

        pillContainerView.frame = NSRect(
            x: round(clampedX),
            y: round(pillY),
            width: ceil(pillWidth),
            height: Layout.pillHeight
        )
        pillBackgroundView.frame = pillContainerView.bounds

        let innerHeight = Layout.pillHeight - Layout.pillEdgeInset * 2
        let dismissX = pillBackgroundView.bounds.width - Layout.pillEdgeInset - Layout.pillDismissSize
        let jumpWidth = max(48, dismissX - Layout.pillJumpToDismissGap - Layout.pillEdgeInset)

        pillJumpButton.frame = NSRect(
            x: Layout.pillEdgeInset,
            y: Layout.pillEdgeInset,
            width: jumpWidth,
            height: innerHeight
        )
        pillDismissButton.frame = NSRect(
            x: round(dismissX),
            y: round((Layout.pillHeight - Layout.pillDismissSize) * 0.5),
            width: Layout.pillDismissSize,
            height: Layout.pillDismissSize
        )

        let iconY = (innerHeight - Layout.pillIconSize) * 0.5
        pillArrowView.frame = NSRect(
            x: Layout.pillJumpLeadingPadding,
            y: round(iconY),
            width: Layout.pillIconSize,
            height: Layout.pillIconSize
        )

        let titleX = Layout.pillJumpLeadingPadding + Layout.pillIconSize + Layout.pillIconSpacing
        let availableTitleWidth = max(24, jumpWidth - titleX - Layout.pillJumpTrailingPadding)
        let titleY = (innerHeight - measuredTitleHeight) * 0.5
        pillTitleLabel.frame = NSRect(
            x: titleX,
            y: round(titleY),
            width: availableTitleWidth,
            height: measuredTitleHeight
        )
    }

    private func layoutHairlineBadge() {
        guard case .inViewport(_, _, let hairlineY) = displayMode,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }

        let labelSize = hairlineLabel.intrinsicContentSize
        let labelWidth = ceil(labelSize.width)
        let labelHeight = ceil(labelSize.height)
        let rawBadgeWidth = Layout.hairlineBadgeLeadingPadding
            + Layout.hairlineDotSize
            + Layout.hairlineDotSpacing
            + labelWidth
            + Layout.hairlineDismissGap
            + Layout.hairlineDismissSize
            + Layout.hairlineBadgeTrailingPadding
        let maxBadgeWidth = max(68, bounds.width - Layout.hairlineLeftInset - Layout.trailingRailClearance)
        let badgeWidth = min(rawBadgeWidth, maxBadgeWidth)

        let badgeX = max(Layout.hairlineLeftInset, bounds.width - Layout.trailingRailClearance - badgeWidth)
        let rawBadgeY = hairlineY - Layout.hairlineBadgeHeight * 0.5
        let minBadgeY: CGFloat = max(lastTopInset + 4, 4)
        let maxBadgeY = max(minBadgeY, bounds.height - Layout.hairlineBadgeHeight - 4)
        let badgeY = min(max(rawBadgeY, minBadgeY), maxBadgeY)

        hairlineBadgeContainerView.frame = NSRect(
            x: round(badgeX),
            y: round(badgeY),
            width: ceil(badgeWidth),
            height: Layout.hairlineBadgeHeight
        )
        hairlineBadgeBackgroundView.frame = hairlineBadgeContainerView.bounds

        let dotY = (Layout.hairlineBadgeHeight - Layout.hairlineDotSize) * 0.5
        hairlineAccentDotView.frame = NSRect(
            x: Layout.hairlineBadgeLeadingPadding,
            y: round(dotY),
            width: Layout.hairlineDotSize,
            height: Layout.hairlineDotSize
        )

        let dismissX = hairlineBadgeBackgroundView.bounds.width
            - Layout.hairlineDismissSize
            - Layout.hairlineBadgeTrailingPadding
        let dismissY = (Layout.hairlineBadgeHeight - Layout.hairlineDismissSize) * 0.5
        hairlineDismissButton.frame = NSRect(
            x: round(dismissX),
            y: round(dismissY),
            width: Layout.hairlineDismissSize,
            height: Layout.hairlineDismissSize
        )

        let labelX = Layout.hairlineBadgeLeadingPadding + Layout.hairlineDotSize + Layout.hairlineDotSpacing
        let availableLabelWidth = max(20, dismissX - Layout.hairlineDismissGap - labelX)
        let labelY = (Layout.hairlineBadgeHeight - labelHeight) * 0.5
        hairlineLabel.frame = NSRect(
            x: labelX,
            y: round(labelY),
            width: availableLabelWidth,
            height: labelHeight
        )
    }
}

private extension NSRange {
    func toOptionalRange() -> NSRange? {
        location != NSNotFound ? self : nil
    }
}

/// Non-focus-stealing button with subtle hover tint used inside the catch-up
/// pill and in-viewport hairline badge.
@MainActor
private final class NonFocusStealingPillButton: NSButton {
    var idleTintColor: NSColor? {
        didSet { updateHoverAppearance() }
    }

    var hoveredTintColor: NSColor? {
        didSet { updateHoverAppearance() }
    }

    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet {
            if oldValue != isHovered {
                updateHoverAppearance()
            }
        }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        refusesFirstResponder = true
        isBordered = false
        focusRingType = .none
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHoverAppearance()
    }

    private func updateHoverAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered
                ? NSColor.labelColor.withAlphaComponent(0.08).cgColor
                : NSColor.clear.cgColor
            if let targetTint = isHovered ? (hoveredTintColor ?? idleTintColor) : idleTintColor {
                contentTintColor = targetTint
            }
        }
    }
}
