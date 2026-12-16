import AppKit
import SwiftUI

// MARK: - AssetImagePanelView

/// SwiftUI view that presents an image `AssetPanel`: a toolbar with pixel size, format and file
/// size, fit and 1:1 zoom, and a zoomable, pannable AppKit viewport.
struct AssetImagePanelView: View {
    @ObservedObject var panel: AssetPanel
    let isVisibleInUI: Bool
    let onRequestPanelFocus: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var zoom: AssetImageZoom = .fit
    @State private var isSendPopoverPresented: Bool = false
    @State private var agentNoteText: String = ""
    @State private var sendErrorMessage: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            viewportContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundColor)
        .overlay {
            let flash = FocusFlashPattern.timeline(reduceMotion: reduceMotion)
            PhaseAnimator(flash.values.indices, trigger: panel.focusFlashToken) { phaseIndex in
                RoundedRectangle(cornerRadius: FocusFlashPattern.ringCornerRadius)
                    .stroke(programaAccentColor().opacity(flash.opacity(atPhase: phaseIndex)), lineWidth: 3)
                    .shadow(color: programaAccentColor().opacity(flash.opacity(atPhase: phaseIndex) * 0.35), radius: 10)
                    .padding(FocusFlashPattern.ringInset)
                    .allowsHitTesting(false)
            } animation: { phaseIndex in
                flash.phaseAnimation(at: phaseIndex)
            }
        }
        .overlay {
            if isVisibleInUI {
                AssetImagePointerObserver(onPointerDown: onRequestPanelFocus)
            }
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "photo")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
                .accessibilityHidden(true)

            Text(panel.displayTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            if let format = panel.format {
                Text(verbatim: format.badgeLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            if let image = panel.loadedImage, let asset = panel.loadedAsset {
                infoPill(image, fileSizeBytes: asset.fileSizeBytes)
            }

            Spacer(minLength: 8)

            zoomButton(
                .fit,
                label: Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 11.5, weight: .medium)),
                help: String(localized: "asset.image.zoomFit.help", defaultValue: "Fit to panel")
            )
            zoomButton(
                .actualPixels,
                label: Text(verbatim: "1:1")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced)),
                help: String(localized: "asset.image.zoomActual.help", defaultValue: "Actual pixels (1:1)")
            )
            reloadButton
            sendToAgentButton
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(toolbarBackgroundColor)
    }

    private func infoPill(_ image: LoadedAssetImage, fileSizeBytes: Int64) -> some View {
        HStack(spacing: 5) {
            Text(String(
                localized: "asset.image.pixelSize",
                defaultValue: "\(image.pixelWidth) × \(image.pixelHeight) px"
            ))
            separator
            Text(verbatim: image.typeName)
            separator
            Text(verbatim: ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file))
            if image.frameCount > 1 {
                separator
                Text(String(localized: "asset.image.firstFrame", defaultValue: "Frame 1 of \(image.frameCount)"))
            }
            if image.isDownsampled {
                separator
                Text(String(
                    localized: "asset.image.downsampled",
                    defaultValue: "Preview \(image.cgImage.width) × \(image.cgImage.height)"
                ))
            }
        }
        .font(.system(size: 10.5, design: .monospaced))
        .foregroundColor(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.primary.opacity(0.05))
        .clipShape(Capsule())
    }

    private var separator: some View {
        Text(verbatim: "·")
            .foregroundColor(.secondary.opacity(0.6))
            .accessibilityHidden(true)
    }

    private func zoomButton(_ target: AssetImageZoom, label: some View, help: String) -> some View {
        let isActive = zoom == target
        return Button {
            zoom = target
        } label: {
            label
                .foregroundColor(isActive ? programaAccentColor() : .secondary)
                .frame(width: 28, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isActive ? programaAccentColor().opacity(0.14) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(panel.loadedImage == nil)
        .safeHelp(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var reloadButton: some View {
        Button {
            panel.reloadNow()
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeHelp(String(localized: "asset.reload.help", defaultValue: "Reload from disk"))
        .accessibilityLabel(String(localized: "asset.reload.help", defaultValue: "Reload from disk"))
    }

    private var sendToAgentButton: some View {
        Button {
            sendErrorMessage = nil
            isSendPopoverPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "paperplane")
                    .font(.system(size: 10.5, weight: .medium))
                Text(String(localized: "asset.sendToAgent.button", defaultValue: "Send to Agent"))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color.primary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeHelp(String(
            localized: "asset.sendToAgent.help",
            defaultValue: "Send a note about this image to the workspace agent"
        ))
        .popover(isPresented: $isSendPopoverPresented, arrowEdge: .bottom) {
            sendToAgentPopover
        }
    }

    private var sendToAgentPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "asset.sendToAgent.title", defaultValue: "Send note to agent"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.primary)

            ZStack(alignment: .topLeading) {
                TextEditor(text: $agentNoteText)
                    .font(.system(size: 12))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 72, maxHeight: 120)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                    .accessibilityLabel(String(localized: "asset.sendToAgent.title", defaultValue: "Send note to agent"))

                if agentNoteText.isEmpty {
                    Text(String(
                        localized: "asset.sendToAgent.placeholder",
                        defaultValue: "Describe the change (e.g. crop the left margin)"
                    ))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary.opacity(0.75))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .allowsHitTesting(false)
                }
            }

            if let sendErrorMessage {
                Text(sendErrorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(String(localized: "asset.sendToAgent.cancel", defaultValue: "Cancel")) {
                    isSendPopoverPresented = false
                }
                .keyboardShortcut(.cancelAction)

                Button(String(localized: "asset.sendToAgent.send", defaultValue: "Send")) {
                    submitNoteToAgent()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(agentNoteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func submitNoteToAgent() {
        let note = agentNoteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        if panel.sendNoteToAgent(note: note, snapshotPNG: nil) {
            agentNoteText = ""
            sendErrorMessage = nil
            isSendPopoverPresented = false
        } else {
            sendErrorMessage = String(
                localized: "asset.sendToAgent.noTerminal",
                defaultValue: "No active terminal was found in this workspace."
            )
        }
    }

    // MARK: - Viewport

    @ViewBuilder
    private var viewportContent: some View {
        if let image = panel.loadedImage, let asset = panel.loadedAsset {
            ZStack(alignment: .top) {
                AssetImageViewport(
                    image: image,
                    revision: asset.revision,
                    accessibilityLabel: panel.displayTitle,
                    zoom: $zoom
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let error = panel.loadError {
                    reloadErrorBanner(message: error)
                        .padding(12)
                }
            }
        } else if let error = panel.loadError {
            errorStateView(message: error)
        } else {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(String(localized: "asset.image.loading", defaultValue: "Loading image"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func reloadErrorBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundColor(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundColor(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(String(localized: "asset.reload.button", defaultValue: "Reload")) {
                panel.reloadNow()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .shadow(color: Color.black.opacity(0.16), radius: 6, y: 2)
    }

    private func errorStateView(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "photo")
                .font(.system(size: 36))
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            Text(String(localized: "asset.image.error.title", defaultValue: "Image Unavailable"))
                .font(.headline)
                .foregroundColor(.primary)
            Text(panel.filePath)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button(String(localized: "asset.reload.button", defaultValue: "Reload")) {
                panel.reloadNow()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var backgroundColor: Color {
        colorScheme == .dark ? Color(nsColor: NSColor(white: 0.11, alpha: 1)) : Color(nsColor: .windowBackgroundColor)
    }

    private var toolbarBackgroundColor: Color {
        colorScheme == .dark ? Color(nsColor: NSColor(white: 0.14, alpha: 1)) : Color(nsColor: .controlBackgroundColor)
    }
}

// MARK: - Zoom

/// How the image is scaled. A pinch or ⌘-scroll moves it to `free`, which keeps whatever the
/// person chose until they pick fit or 1:1 again.
enum AssetImageZoom: Equatable {
    /// Scale down to fit the panel; small images stay at one image pixel per point.
    case fit
    /// One image pixel per display pixel.
    case actualPixels
    case free
}

// MARK: - AssetImageViewport

private struct AssetImageViewport: NSViewRepresentable {
    let image: LoadedAssetImage
    let revision: Int
    let accessibilityLabel: String
    @Binding var zoom: AssetImageZoom

    func makeNSView(context: Context) -> AssetImageScrollView {
        let scrollView = AssetImageScrollView()
        update(scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: AssetImageScrollView, context: Context) {
        update(scrollView)
    }

    private func update(_ scrollView: AssetImageScrollView) {
        let zoom = $zoom
        scrollView.onUserZoom = { zoom.wrappedValue = .free }
        scrollView.show(image, revision: revision, accessibilityLabel: accessibilityLabel)
        scrollView.setZoom(self.zoom)
    }
}

// MARK: - AssetImageScrollView

/// Native magnification and scrolling: pinch and ⌘-scroll zoom, scroll and drag pan.
final class AssetImageScrollView: NSScrollView {
    var onUserZoom: (() -> Void)?

    private let canvas = AssetImageCanvasView()
    private(set) var zoom: AssetImageZoom = .fit
    /// Revision of the image on the canvas; 0 before the first one.
    private var shownRevision = 0

    init() {
        super.init(frame: .zero)
        contentView = AssetImageCenteringClipView()
        documentView = canvas
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        borderType = .noBorder
        drawsBackground = false
        usesPredominantAxisScrolling = false
        allowsMagnification = true
        minMagnification = 0.01
        maxMagnification = 64
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(_ image: LoadedAssetImage, revision: Int, accessibilityLabel: String) {
        guard revision != shownRevision else { return }
        let isFirstImage = shownRevision == 0
        shownRevision = revision
        canvas.image = image.cgImage
        canvas.setFrameSize(NSSize(width: image.pixelWidth, height: image.pixelHeight))
        canvas.setAccessibilityLabel(accessibilityLabel)
        // A reload keeps the person's 1:1 or free zoom and scroll position.
        if isFirstImage || zoom == .fit {
            applyZoom()
        }
    }

    func setZoom(_ newZoom: AssetImageZoom) {
        guard newZoom != zoom else { return }
        zoom = newZoom
        applyZoom()
    }

    private func applyZoom() {
        let documentSize = canvas.frame.size
        guard documentSize.width > 0, documentSize.height > 0 else { return }
        let center = NSPoint(x: documentSize.width / 2, y: documentSize.height / 2)
        switch zoom {
        case .fit:
            setMagnification(fitMagnification(for: documentSize), centeredAt: center)
        case .actualPixels:
            setMagnification(1 / backingScale, centeredAt: center)
        case .free:
            break
        }
    }

    private func fitMagnification(for documentSize: NSSize) -> CGFloat {
        let visible = contentView.frame.size
        guard visible.width > 0, visible.height > 0 else { return 1 }
        return min(visible.width / documentSize.width, visible.height / documentSize.height, 1)
    }

    private var backingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func noteUserZoom() {
        guard zoom != .free else { return }
        zoom = .free
        onUserZoom?()
    }

    /// Runs whenever the scroll view lays out its clip view, so a fitted image follows panel resizes.
    override func tile() {
        super.tile()
        let documentSize = canvas.frame.size
        guard zoom == .fit, documentSize.width > 0, documentSize.height > 0,
              abs(magnification - max(fitMagnification(for: documentSize), minMagnification)) > 0.0001 else { return }
        applyZoom()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if zoom == .actualPixels { applyZoom() }
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        noteUserZoom()
    }

    override func smartMagnify(with event: NSEvent) {
        super.smartMagnify(with: event)
        noteUserZoom()
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
        guard delta != 0 else { return }
        let anchor = canvas.convert(event.locationInWindow, from: nil)
        setMagnification(magnification * pow(1.01, delta), centeredAt: anchor)
        noteUserZoom()
    }
}

// MARK: - AssetImageCenteringClipView

/// Centers the image while it is smaller than the panel instead of pinning it bottom-left.
private final class AssetImageCenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentFrame = documentView?.frame else { return rect }
        if rect.width > documentFrame.width {
            rect.origin.x = documentFrame.midX - rect.width / 2
        }
        if rect.height > documentFrame.height {
            rect.origin.y = documentFrame.midY - rect.height / 2
        }
        return rect
    }
}

// MARK: - AssetImageCanvasView

/// Shows the image as layer contents, so zoom is a GPU transform and never redraws the pixels.
/// Magnified pixels stay sharp (nearest neighbour); drag pans.
private final class AssetImageCanvasView: NSView {
    var image: CGImage? {
        didSet { layer?.contents = image }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resize
        layer?.magnificationFilter = .nearest
        layer?.minificationFilter = .trilinear
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.contents = image
    }

    override func resetCursorRects() {
        addCursorRect(visibleRect, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let scrollView = enclosingScrollView else { return }
        let clipView = scrollView.contentView
        let scale = max(scrollView.magnification, 0.0001)
        var origin = clipView.bounds.origin
        origin.x -= event.deltaX / scale
        origin.y += event.deltaY / scale
        let constrained = clipView.constrainBoundsRect(NSRect(origin: origin, size: clipView.bounds.size))
        clipView.scroll(to: constrained.origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.pop()
    }
}

// MARK: - AssetImagePointerObserver

private struct AssetImagePointerObserver: NSViewRepresentable {
    let onPointerDown: () -> Void

    func makeNSView(context: Context) -> MarkdownPanelPointerObserverView {
        let view = MarkdownPanelPointerObserverView()
        view.onPointerDown = onPointerDown
        return view
    }

    func updateNSView(_ nsView: MarkdownPanelPointerObserverView, context: Context) {
        nsView.onPointerDown = onPointerDown
    }
}
