import AppKit
import Bonsplit
import SwiftUI

/// SwiftUI view that presents a MarkdownPanel without depending on a concrete renderer.
struct MarkdownPanelView: View {
    @ObservedObject var panel: MarkdownPanel
    let isFocused: Bool
    let isVisibleInUI: Bool
    let portalPriority: Int
    let onRequestPanelFocus: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if panel.isFileUnavailable {
                fileUnavailableView
            } else {
                markdownContentView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundColor)
        .overlay {
            // One transaction keeps SwiftUI from coalescing or interrupting the sequence.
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
                // Observe left-clicks without intercepting them so markdown text
                // selection and link activation continue to use the native path.
                MarkdownPointerObserver(onPointerDown: onRequestPanelFocus)
            }
        }
        .overlay(alignment: .top) {
            if let state = panel.searchState {
                MarkdownSearchOverlay(
                    panelId: panel.id,
                    searchState: state,
                    onNext: { panel.findNext() },
                    onPrevious: { panel.findPrevious() },
                    onClose: { panel.hideFind() }
                )
            }
        }
    }

    // MARK: - Content

    private var markdownContentView: some View {
        ZStack {
            formattedContentView
                .opacity(panel.searchState == nil ? 1 : 0)
                .allowsHitTesting(panel.searchState == nil)
                .accessibilityHidden(panel.searchState != nil)

            if let state = panel.searchState {
                MarkdownSearchDocument(searchState: state)
                    // The Find bar can dock in either upper or lower corner.
                    .padding(.vertical, 64)
            }
        }
    }

    private var formattedContentView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // File path breadcrumb
                filePathHeader
                    .padding(.horizontal, 24)
                    .padding(.top, 16)
                    .padding(.bottom, 8)

                Divider()
                    .padding(.horizontal, 16)

                if panel.isTruncated {
                    truncationNotice
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                }

                MarkdownDocumentView(
                    document: panel.parsedDocument,
                    baseURL: URL(fileURLWithPath: panel.filePath).deletingLastPathComponent(),
                    presentation: markdownPresentation
                )
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
            }
        }
    }

    private var truncationNotice: some View {
        Label(
            String(
                localized: "workspace.markdown.truncated",
                defaultValue: "This file is larger than 2 MB. Only the first 2 MB is shown."
            ),
            systemImage: "exclamationmark.triangle"
        )
        .font(.caption)
        .foregroundColor(.secondary)
    }

    private var filePathHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.richtext")
                .symbolRasterSize(12)
                .foregroundColor(.secondary)
            Text(panel.filePath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
    }

    private var fileUnavailableView: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.questionmark")
                .symbolRasterSize(40)
                .foregroundColor(.secondary)
            Text(String(localized: "markdown.fileUnavailable.title", defaultValue: "File unavailable"))
                .font(.headline)
                .foregroundColor(.primary)
            Text(panel.filePath)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
            Text(String(localized: "markdown.fileUnavailable.message", defaultValue: "The file may have been moved or deleted."))
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var markdownPresentation: MarkdownDocumentPresentation {
        MarkdownDocumentPresentation(colorScheme: colorScheme)
    }

    private var backgroundColor: Color {
        markdownPresentation.backgroundColor
    }
}

/// Observes navigation directly; the panel does not forward nested state changes.
private struct MarkdownSearchDocument: NSViewRepresentable {
    @ObservedObject var searchState: MarkdownSearchState

    func makeNSView(context: Context) -> MarkdownSearchTextView {
        MarkdownSearchTextView(frame: .zero)
    }

    func updateNSView(_ nsView: MarkdownSearchTextView, context: Context) {
        nsView.update(text: searchState.searchText, selectedRange: searchState.selectedRange)
    }
}

/// Native Find document. Selection and reveal never change the first responder.
final class MarkdownSearchTextView: NSScrollView {
    let textView = NSTextView(frame: .zero)
    private var matchRange: NSRange?
    private var needsReveal = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        borderType = .noBorder
        backgroundColor = .textBackgroundColor

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .preferredFont(forTextStyle: .body)
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 24, height: 16)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor.selectedTextBackgroundColor,
            .foregroundColor: NSColor.selectedTextColor
        ]
        documentView = textView
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(text: String, selectedRange: NSRange?) {
        let length = (text as NSString).length
        let validRange = selectedRange.flatMap { range -> NSRange? in
            guard range.location != NSNotFound, range.location >= 0,
                  range.length > 0, range.location <= length,
                  range.length <= length - range.location else { return nil }
            return range
        }
        let textChanged = textView.string != text
        guard textChanged || matchRange != validRange else { return }

        if textChanged {
            textView.string = text
            textView.textStorage?.setAttributes([
                .font: NSFont.preferredFont(forTextStyle: .body),
                .foregroundColor: NSColor.textColor
            ], range: NSRange(location: 0, length: length))
        } else if let oldRange = matchRange {
            textView.textStorage?.removeAttribute(.backgroundColor, range: oldRange)
            textView.textStorage?.addAttribute(.foregroundColor, value: NSColor.textColor, range: oldRange)
        }
        matchRange = validRange
        if let validRange {
            // Stored attributes keep the hit visible while the Find field owns focus.
            textView.textStorage?.addAttributes(textView.selectedTextAttributes, range: validRange)
        } else {
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        needsReveal = validRange != nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard needsReveal, let matchRange, let textContainer = textView.textContainer,
              contentSize.width > 0, contentSize.height > 0 else { return }
        textView.layoutManager?.ensureLayout(for: textContainer)
        textView.setSelectedRange(matchRange)
        needsReveal = false
        textView.scrollRangeToVisible(matchRange)
    }
}

// MARK: - MarkdownSearchOverlay

/// Find bar overlay for MarkdownPanelView with drag-to-corner behaviour.
struct MarkdownSearchOverlay: View {
    let panelId: UUID
    @ObservedObject var searchState: MarkdownSearchState
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void

    @FocusState private var isSearchFieldFocused: Bool
    @State private var corner: Corner = .topRight
    @State private var dragOffset: CGSize = .zero
    @State private var barSize: CGSize = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let padding: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 4) {
                TextField(
                    String(localized: "search.placeholder", defaultValue: "Search"),
                    text: $searchState.needle
                )
                .focused($isSearchFieldFocused)
                .textFieldStyle(.plain)
                .frame(width: 180)
                .padding(.leading, 8)
                .padding(.trailing, 50)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.1))
                .cornerRadius(6)
                .overlay(alignment: .trailing) {
                    counterView
                }
                .onSubmit {
                    let isShift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                    if isShift {
                        onPrevious()
                    } else {
                        onNext()
                    }
                }
                .onExitCommand {
                    onClose()
                }

                Button(action: {
#if DEBUG
                    dlog("markdown.findbar.next panel=\(panelId.uuidString.prefix(5))")
#endif
                    onNext()
                }) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: ChromeScale.controlIconSize, weight: .regular))
                }
                .buttonStyle(SearchButtonStyle())
                .safeHelp(String(localized: "search.nextMatch.help", defaultValue: "Next match (Return)"))
                .accessibilityLabel(String(localized: "menu.find.findNext", defaultValue: "Find Next"))

                Button(action: {
#if DEBUG
                    dlog("markdown.findbar.prev panel=\(panelId.uuidString.prefix(5))")
#endif
                    onPrevious()
                }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: ChromeScale.controlIconSize, weight: .regular))
                }
                .buttonStyle(SearchButtonStyle())
                .safeHelp(String(localized: "search.previousMatch.help", defaultValue: "Previous match (Shift+Return)"))
                .accessibilityLabel(String(localized: "menu.find.findPrevious", defaultValue: "Find Previous"))

                Button(action: {
#if DEBUG
                    dlog("markdown.findbar.close panel=\(panelId.uuidString.prefix(5))")
#endif
                    onClose()
                }) {
                    Image(systemName: "xmark")
                        .font(.system(size: ChromeScale.closeIconSize, weight: .semibold))
                }
                .buttonStyle(SearchButtonStyle())
                .safeHelp(String(localized: "search.close.help", defaultValue: "Close (Esc)"))
                .accessibilityLabel(String(localized: "workspace.markdown.find.close", defaultValue: "Close Find"))
            }
            .padding(8)
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: ChromeScale.rowCornerRadius))
            .shadow(radius: 4)
            .onAppear {
#if DEBUG
                dlog("markdown.findbar.appear panel=\(panelId.uuidString.prefix(5))")
#endif
                isSearchFieldFocused = true
            }
            .background(
                GeometryReader { barGeo in
                    Color.clear.onAppear {
                        barSize = barGeo.size
                    }
                }
            )
            .padding(padding)
            .offset(dragOffset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner.alignment)
            .gesture(
                DragGesture()
                    .onChanged { value in
                        dragOffset = value.translation
                    }
                    .onEnded { value in
                        let centerPos = centerPosition(for: corner, in: geo.size, barSize: barSize)
                        let newCenter = CGPoint(
                            x: centerPos.x + value.translation.width,
                            y: centerPos.y + value.translation.height
                        )
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            corner = closestCorner(to: newCenter, in: geo.size)
                            dragOffset = .zero
                        }
                    }
            )
        }
    }

    @ViewBuilder
    private var counterView: some View {
        if let currentIndex = searchState.currentIndex {
            Text("\(currentIndex + 1)/\(searchState.matches.count)")
                .font(.caption)
                .foregroundColor(.secondary)
                .monospacedDigit()
                .padding(.trailing, 8)
        } else if !searchState.needle.isEmpty {
            Text("0/0")
                .font(.caption)
                .foregroundColor(.secondary)
                .monospacedDigit()
                .padding(.trailing, 8)
        }
    }

    // MARK: - Corner drag helpers

    enum Corner {
        case topLeft, topRight, bottomLeft, bottomRight

        var alignment: Alignment {
            switch self {
            case .topLeft: return .topLeading
            case .topRight: return .topTrailing
            case .bottomLeft: return .bottomLeading
            case .bottomRight: return .bottomTrailing
            }
        }
    }

    private func centerPosition(for corner: Corner, in containerSize: CGSize, barSize: CGSize) -> CGPoint {
        let halfWidth = barSize.width / 2 + padding
        let halfHeight = barSize.height / 2 + padding
        switch corner {
        case .topLeft:    return CGPoint(x: halfWidth, y: halfHeight)
        case .topRight:   return CGPoint(x: containerSize.width - halfWidth, y: halfHeight)
        case .bottomLeft: return CGPoint(x: halfWidth, y: containerSize.height - halfHeight)
        case .bottomRight: return CGPoint(x: containerSize.width - halfWidth, y: containerSize.height - halfHeight)
        }
    }

    private func closestCorner(to point: CGPoint, in containerSize: CGSize) -> Corner {
        let midX = containerSize.width / 2
        let midY = containerSize.height / 2
        if point.x < midX {
            return point.y < midY ? .topLeft : .bottomLeft
        }
        return point.y < midY ? .topRight : .bottomRight
    }
}

// MARK: - MarkdownPointerObserver

private struct MarkdownPointerObserver: NSViewRepresentable {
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

final class MarkdownPanelPointerObserverView: NSView {
    var onPointerDown: (() -> Void)?
    private var eventMonitor: Any?

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installEventMonitorIfNeeded()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }

    // This overlay never takes part in hit-testing; it observes left-clicks through a local
    // event monitor so markdown text selection and links keep their native handling.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func shouldHandle(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown,
              let window,
              event.window === window,
              !isHiddenOrHasHiddenAncestor else { return false }
        let point = convert(event.locationInWindow, from: nil)
        return bounds.contains(point)
    }

    func handleEventIfNeeded(_ event: NSEvent) -> NSEvent {
        guard shouldHandle(event) else { return event }
        DispatchQueue.main.async { [weak self] in
            self?.onPointerDown?()
        }
        return event
    }

    private func installEventMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            self?.handleEventIfNeeded(event) ?? event
        }
    }
}
