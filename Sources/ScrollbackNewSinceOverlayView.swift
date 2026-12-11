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
        static let pillHeight: CGFloat = 28
        static let pillHorizontalPadding: CGFloat = 11
        static let pillDismissWidth: CGFloat = 26
        static let pillDividerWidth: CGFloat = 1
        static let pillMinWidth: CGFloat = 120
        static let hairlineLeftInset: CGFloat = 8
        static let hairlineBadgeGap: CGFloat = 6
        static let hairlineBadgeHeight: CGFloat = 18
        static let hairlineBadgeHorizontalPadding: CGFloat = 7
        static let hairlineDismissSize: CGFloat = 14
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
    private let pillSeparatorView = NSView(frame: .zero)
    private let pillDismissButton = NonFocusStealingPillButton(frame: .zero)

    // Mode 1: In-viewport hairline trailing badge & subtle dismiss button.
    private let hairlineBadgeView = NSView(frame: .zero)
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

        let alignedY = floor(hairlineY) + 0.5
        guard alignedY >= 0 && alignedY <= bounds.height else { return }

        let lineStartX = Layout.hairlineLeftInset
        let lineEndX = hairlineBadgeView.isHidden
            ? max(lineStartX, bounds.width - Layout.trailingRailClearance)
            : max(lineStartX, hairlineBadgeView.frame.minX - Layout.hairlineBadgeGap)

        guard lineEndX > lineStartX + 4 else { return }

        context.saveGState()
        context.setStrokeColor(NSColor.systemPurple.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(1)
        context.move(to: CGPoint(x: lineStartX, y: alignedY))
        context.addLine(to: CGPoint(x: lineEndX, y: alignedY))
        context.strokePath()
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
        displayMode = nextMode
        lastTopInset = topInset

        switch nextMode {
        case .hidden:
            pillContainerView.isHidden = true
            hairlineBadgeView.isHidden = true
            hairlineDismissButton.isHidden = true
            isHidden = true
            if case .inViewport = previousMode {
                needsDisplay = true
            }

        case .inViewport(let since, _, _):
            let timeText = formattedTimeString(for: since)
            updateHairlineLabel(timeText: timeText)
            pillContainerView.isHidden = true
            hairlineBadgeView.isHidden = false
            hairlineDismissButton.isHidden = false
            isHidden = false
            layoutHairlineBadge()
            needsDisplay = true

        case .offScreenAbove(let since, _, let newRowCount):
            let timeText = formattedTimeString(for: since)
            updatePillContent(timeText: timeText, newRowCount: newRowCount)
            hairlineBadgeView.isHidden = true
            hairlineDismissButton.isHidden = true
            pillContainerView.isHidden = false
            isHidden = false
            layoutPill()
            if case .inViewport = previousMode {
                needsDisplay = true
            }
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
                    defaultValue: "↑ New since %@"
                ),
                timeText
            )
        case 1:
            titleText = String(
                format: String(
                    localized: "scrollback.newSince.pill.oneLine",
                    defaultValue: "↑ New since %1$@ · %2$llu line"
                ),
                timeText,
                newRowCount
            )
        default:
            titleText = String(
                format: String(
                    localized: "scrollback.newSince.pill.manyLines",
                    defaultValue: "↑ New since %1$@ · %2$llu lines"
                ),
                timeText,
                newRowCount
            )
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = .center

        let attributed = NSAttributedString(
            string: titleText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )
        pillJumpButton.attributedTitle = attributed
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
        pillContainerView.layer?.shadowOpacity = 0.22
        pillContainerView.layer?.shadowRadius = 10
        pillContainerView.layer?.shadowOffset = CGSize(width: 0, height: 2)
        pillContainerView.isHidden = true
        addSubview(pillContainerView)

        pillBackgroundView.wantsLayer = true
        pillBackgroundView.material = .hudWindow
        pillBackgroundView.blendingMode = .withinWindow
        pillBackgroundView.state = .active
        pillBackgroundView.layer?.cornerRadius = Layout.pillHeight * 0.5
        pillBackgroundView.layer?.cornerCurve = .continuous
        pillBackgroundView.layer?.masksToBounds = true
        pillBackgroundView.layer?.borderWidth = 1
        pillContainerView.addSubview(pillBackgroundView)

        pillJumpButton.target = self
        pillJumpButton.action = #selector(handleJumpAction)
        pillJumpButton.alignment = .center
        pillJumpButton.lineBreakMode = .byTruncatingTail
        pillBackgroundView.addSubview(pillJumpButton)

        pillSeparatorView.wantsLayer = true
        pillBackgroundView.addSubview(pillSeparatorView)

        let dismissSymbolConfig = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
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
        pillDismissButton.contentTintColor = .secondaryLabelColor
        pillDismissButton.setAccessibilityLabel(
            String(
                localized: "scrollback.newSince.dismiss.accessibilityLabel",
                defaultValue: "Dismiss new output marker"
            )
        )
        pillBackgroundView.addSubview(pillDismissButton)

        // In-viewport hairline badge + subtle dismiss button.
        hairlineBadgeView.wantsLayer = true
        hairlineBadgeView.layer?.cornerRadius = Layout.hairlineBadgeHeight * 0.5
        hairlineBadgeView.layer?.cornerCurve = .continuous
        hairlineBadgeView.layer?.masksToBounds = true
        hairlineBadgeView.layer?.borderWidth = 0.5
        hairlineBadgeView.isHidden = true
        addSubview(hairlineBadgeView)

        hairlineLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        hairlineLabel.textColor = .systemPurple
        hairlineLabel.lineBreakMode = .byTruncatingTail
        hairlineLabel.maximumNumberOfLines = 1
        hairlineBadgeView.addSubview(hairlineLabel)

        let tinyDismissConfig = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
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
        hairlineDismissButton.contentTintColor = .systemPurple
        hairlineDismissButton.layer?.cornerRadius = Layout.hairlineDismissSize * 0.5
        hairlineDismissButton.setAccessibilityLabel(
            String(
                localized: "scrollback.newSince.dismiss.accessibilityLabel",
                defaultValue: "Dismiss new output marker"
            )
        )
        hairlineDismissButton.isHidden = true
        hairlineBadgeView.addSubview(hairlineDismissButton)

        updateLayerColors()
    }

    private func updateLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pillBackgroundView.layer?.borderColor = NSColor.systemPurple.withAlphaComponent(0.38).cgColor
            pillSeparatorView.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            hairlineBadgeView.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.14).cgColor
            hairlineBadgeView.layer?.borderColor = NSColor.systemPurple.withAlphaComponent(0.32).cgColor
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
        let measuredTitleWidth = ceil(pillJumpButton.attributedTitle.size().width)
        let desiredJumpWidth = measuredTitleWidth + Layout.pillHorizontalPadding * 2
        let desiredTotalWidth = desiredJumpWidth + Layout.pillDividerWidth + Layout.pillDismissWidth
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

        let dismissWidth = Layout.pillDismissWidth
        let dividerWidth = Layout.pillDividerWidth
        let jumpWidth = max(40, pillBackgroundView.bounds.width - dismissWidth - dividerWidth)

        pillJumpButton.frame = NSRect(x: 0, y: 0, width: jumpWidth, height: Layout.pillHeight)
        pillSeparatorView.frame = NSRect(
            x: jumpWidth,
            y: 6,
            width: dividerWidth,
            height: Layout.pillHeight - 12
        )
        pillDismissButton.frame = NSRect(
            x: jumpWidth + dividerWidth,
            y: 0,
            width: dismissWidth,
            height: Layout.pillHeight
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
        let spacing: CGFloat = 4
        let rawBadgeWidth = Layout.hairlineBadgeHorizontalPadding
            + labelWidth
            + spacing
            + Layout.hairlineDismissSize
            + 4
        let maxBadgeWidth = max(60, bounds.width - Layout.hairlineLeftInset - Layout.trailingRailClearance)
        let badgeWidth = min(rawBadgeWidth, maxBadgeWidth)

        let badgeX = max(Layout.hairlineLeftInset, bounds.width - Layout.trailingRailClearance - badgeWidth)
        let rawBadgeY = hairlineY - Layout.hairlineBadgeHeight * 0.5
        let minBadgeY: CGFloat = 2
        let maxBadgeY = max(minBadgeY, bounds.height - Layout.hairlineBadgeHeight - 2)
        let badgeY = min(max(rawBadgeY, minBadgeY), maxBadgeY)

        hairlineBadgeView.frame = NSRect(
            x: round(badgeX),
            y: round(badgeY),
            width: ceil(badgeWidth),
            height: Layout.hairlineBadgeHeight
        )

        let dismissX = hairlineBadgeView.bounds.width - Layout.hairlineDismissSize - 3
        let dismissY = (Layout.hairlineBadgeHeight - Layout.hairlineDismissSize) * 0.5
        hairlineDismissButton.frame = NSRect(
            x: round(dismissX),
            y: round(dismissY),
            width: Layout.hairlineDismissSize,
            height: Layout.hairlineDismissSize
        )

        let availableLabelWidth = max(20, dismissX - spacing - Layout.hairlineBadgeHorizontalPadding)
        let labelY = (Layout.hairlineBadgeHeight - labelHeight) * 0.5
        hairlineLabel.frame = NSRect(
            x: Layout.hairlineBadgeHorizontalPadding,
            y: round(labelY),
            width: availableLabelWidth,
            height: labelHeight
        )
    }
}

/// Non-focus-stealing button with subtle hover tint used inside the catch-up
/// pill and in-viewport hairline badge.
@MainActor
private final class NonFocusStealingPillButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet {
            if oldValue != isHovered {
                updateHoverFill()
            }
        }
    }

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
        updateHoverFill()
    }

    private func updateHoverFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered
                ? NSColor.labelColor.withAlphaComponent(0.08).cgColor
                : NSColor.clear.cgColor
        }
    }
}
