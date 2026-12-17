import SwiftUI

enum MobileTerminalMode: String, CaseIterable, Identifiable {
    case reader
    case raw

    var id: String { rawValue }

    var label: String {
        switch self {
        case .reader: String(localized: "workspaces.terminal.mode.reader", defaultValue: "Reader")
        case .raw: String(localized: "workspaces.terminal.mode.raw", defaultValue: "Raw")
        }
    }

    var systemImage: String {
        switch self {
        case .reader: "text.alignleft"
        case .raw: "rectangle.grid.1x2"
        }
    }
}

/// Mobile-first terminal renderer with true Ghostty RGB styling, semantic plain-text fallback,
/// Reader (reflowed/wrapped) vs Raw (exact-column grid) modes, pinch-to-zoom, and non-fighting auto-follow.
struct MobileTerminalView: View {
    let text: String
    let styled: LiveTerminalStyledScreen?
    let columns: Int?
    let isReconnecting: Bool
    @Binding var mode: MobileTerminalMode
    @Binding var fitWidthInRaw: Bool
    @Binding var fontSize: Double

    @State private var isPinnedToBottom = true
    @State private var pinchBaseSize: Double?

    private static let minFontSize: Double = 8.5
    private static let maxFontSize: Double = 20.0
    private static let defaultCanvasBackground = Color(red: 0.059, green: 0.067, blue: 0.090)
    private static let defaultCanvasForeground = Color(red: 0.902, green: 0.929, blue: 0.953)

    private var canvasBackground: Color {
        styled?.bg.flatMap(Color.init(hex:)) ?? Self.defaultCanvasBackground
    }

    private var canvasForeground: Color {
        styled?.fg.flatMap(Color.init(hex:)) ?? Self.defaultCanvasForeground
    }

    var body: some View {
        GeometryReader { geometry in
            let effectiveFontSize = resolvedFontSize(containerWidth: geometry.size.width)
            let renderedText = renderedAttributedText(fontSize: effectiveFontSize)

            ScrollViewReader { proxy in
                Group {
                    if mode == .reader {
                        ScrollView(.vertical) {
                            terminalContent(renderedText, wrap: true, minWidth: geometry.size.width)
                        }
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            terminalContent(renderedText, wrap: false, minWidth: geometry.size.width)
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .defaultScrollAnchor(.bottom)
                .onScrollGeometryChange(for: Bool.self) { geo in
                    let maxOffset = max(0, geo.contentSize.height - geo.containerSize.height)
                    return geo.contentOffset.y >= maxOffset - 48
                } action: { _, nearBottom in
                    if isPinnedToBottom != nearBottom {
                        isPinnedToBottom = nearBottom
                    }
                }
                .onChange(of: contentSignature) { _, _ in
                    if isPinnedToBottom {
                        proxy.scrollTo("terminal-bottom-anchor", anchor: .bottom)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !isPinnedToBottom {
                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                isPinnedToBottom = true
                                proxy.scrollTo("terminal-bottom-anchor", anchor: .bottom)
                            }
                        } label: {
                            Label(
                                String(localized: "workspaces.terminal.jumpLatest", defaultValue: "Latest"),
                                systemImage: "arrow.down"
                            )
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 14)
                        .padding(.bottom, 12)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                    }
                }
            }
            .background(canvasBackground)
            .overlay(alignment: .top) {
                if isReconnecting {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                        Text(String(localized: "live.reconnecting", defaultValue: "Reconnecting…"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                    .padding(.top, 8)
                }
            }
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        let base = pinchBaseSize ?? fontSize
                        if pinchBaseSize == nil { pinchBaseSize = base }
                        let scaled = base * Double(value.magnification)
                        fontSize = min(Self.maxFontSize, max(Self.minFontSize, scaled))
                    }
                    .onEnded { _ in
                        pinchBaseSize = nil
                    }
            )
        }
    }

    @ViewBuilder
    private func terminalContent(_ rendered: AttributedString, wrap: Bool, minWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(rendered)
                .lineSpacing(wrap ? 2.5 : 1.0)
                .textSelection(.enabled)
                .fixedSize(horizontal: !wrap, vertical: true)
                .frame(minWidth: max(0, minWidth - 24), maxWidth: wrap ? .infinity : nil, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            Color.clear
                .frame(height: 1)
                .id("terminal-bottom-anchor")
                .accessibilityHidden(true)
        }
    }

    private var contentSignature: Int {
        var hasher = Hasher()
        hasher.combine(text.count)
        hasher.combine(text.suffix(128))
        hasher.combine(styled?.lines.count ?? 0)
        hasher.combine(styled?.cursor)
        hasher.combine(mode)
        return hasher.finalize()
    }

    private func resolvedFontSize(containerWidth: CGFloat) -> CGFloat {
        if mode == .raw && fitWidthInRaw, let columns, columns > 20 {
            let usable = max(160, containerWidth - 24)
            // Monospaced glyph advance is ~0.605 * pointSize on SF Mono.
            let fitted = Double(usable) / (Double(columns) * 0.605)
            return CGFloat(min(fontSize, max(7.5, fitted)))
        }
        return CGFloat(min(Self.maxFontSize, max(Self.minFontSize, fontSize)))
    }

    private func renderedAttributedText(fontSize: CGFloat) -> AttributedString {
        if let styled, !styled.lines.isEmpty {
            return buildStyledAttributedText(styled, fontSize: fontSize, readerMode: mode == .reader)
        }
        return buildSemanticFallbackText(text, fontSize: fontSize, readerMode: mode == .reader)
    }

    // MARK: - True Ghostty Styled Rendering

    private func buildStyledAttributedText(
        _ screen: LiveTerminalStyledScreen,
        fontSize: CGFloat,
        readerMode: Bool
    ) -> AttributedString {
        let baseFg = screen.fg.flatMap(Color.init(hex:)) ?? Self.defaultCanvasForeground
        let baseBg = screen.bg.flatMap(Color.init(hex:)) ?? Self.defaultCanvasBackground
        let baseFont = Font.system(size: fontSize, design: .monospaced)

        let resolvedPalette: [(fg: Color, bg: Color?, font: Font, underline: Bool, strike: Bool)] = screen.palette.map { style in
            let isBold = (style.flags & LiveTerminalStyledScreen.Style.bold) != 0
            let isFaint = (style.flags & LiveTerminalStyledScreen.Style.faint) != 0
            let isItalic = (style.flags & LiveTerminalStyledScreen.Style.italic) != 0
            let isUnderline = (style.flags & LiveTerminalStyledScreen.Style.underline) != 0
            let isInverse = (style.flags & LiveTerminalStyledScreen.Style.inverse) != 0
            let isStrike = (style.flags & LiveTerminalStyledScreen.Style.strikethrough) != 0

            var fg = style.fg.flatMap(Color.init(hex:)) ?? baseFg
            var bg = style.bg.flatMap(Color.init(hex:))
            if isInverse {
                let swappedFg = bg ?? baseBg
                let swappedBg = fg
                fg = swappedFg
                bg = swappedBg
            }
            if isFaint {
                fg = fg.opacity(0.58)
            }
            var font = Font.system(size: fontSize, weight: isBold ? .semibold : .regular, design: .monospaced)
            if isItalic { font = font.italic() }
            return (fg, bg, font, isUnderline, isStrike)
        }

        var result = AttributedString()
        var consecutiveBlanks = 0
        var emittedAny = false

        for (rowIdx, runs) in screen.lines.enumerated() {
            if readerMode {
                let plainRow = runs.map(\.t).joined()
                let stripped = TerminalReaderFormatter.stripTUIFrame(plainRow)
                if stripped == nil {
                    continue
                }
                if stripped!.trimmingCharacters(in: .whitespaces).isEmpty {
                    consecutiveBlanks += 1
                    if consecutiveBlanks > 1 || !emittedAny { continue }
                    if emittedAny { result.append(AttributedString("\n")) }
                    emittedAny = true
                    continue
                }
                consecutiveBlanks = 0
            }

            if emittedAny {
                result.append(AttributedString("\n"))
            }
            emittedAny = true

            let cursorCol: Int? = (!readerMode && screen.cursor?.visible == true && screen.cursor?.row == rowIdx)
                ? screen.cursor?.column
                : nil
            var cursorRendered = false

            if runs.isEmpty {
                if let cursorCol {
                    if cursorCol > 0 {
                        var spacer = AttributedString(String(repeating: " ", count: cursorCol))
                        spacer.font = baseFont
                        result.append(spacer)
                    }
                    var caret = AttributedString(" ")
                    caret.font = baseFont
                    caret.backgroundColor = baseFg.opacity(0.85)
                    result.append(caret)
                } else {
                    var emptyRun = AttributedString(" ")
                    emptyRun.font = baseFont
                    emptyRun.foregroundColor = baseFg
                    result.append(emptyRun)
                }
                continue
            }

            var currentCol = 0
            for (runIdx, run) in runs.enumerated() {
                if let targetCol = run.c, targetCol > currentCol {
                    let gapCount = readerMode ? min(targetCol - currentCol, 4) : (targetCol - currentCol)
                    if let cursorCol, !cursorRendered, cursorCol >= currentCol, cursorCol < targetCol {
                        let before = cursorCol - currentCol
                        if before > 0 {
                            var pre = AttributedString(String(repeating: " ", count: before))
                            pre.font = baseFont
                            result.append(pre)
                        }
                        var caret = AttributedString(" ")
                        caret.font = baseFont
                        caret.backgroundColor = baseFg.opacity(0.85)
                        result.append(caret)
                        let after = targetCol - cursorCol - 1
                        if after > 0 {
                            var post = AttributedString(String(repeating: " ", count: after))
                            post.font = baseFont
                            result.append(post)
                        }
                        cursorRendered = true
                    } else if gapCount > 0 {
                        var gap = AttributedString(String(repeating: " ", count: gapCount))
                        gap.font = baseFont
                        gap.foregroundColor = baseFg
                        result.append(gap)
                    }
                    currentCol = targetCol
                }

                var pieceText = run.t
                if readerMode && runIdx == runs.count - 1 {
                    while let last = pieceText.last, last == " " { pieceText.removeLast() }
                }
                if readerMode && runIdx == 0 && pieceText.hasPrefix("│ ") {
                    pieceText.removeFirst(2)
                }
                if readerMode && runIdx == runs.count - 1 && pieceText.hasSuffix(" │") {
                    pieceText.removeLast(2)
                }
                guard !pieceText.isEmpty else { continue }

                let runWidth = run.w ?? pieceText.count
                let resolved = (run.s >= 0 && run.s < resolvedPalette.count) ? resolvedPalette[run.s] : nil

                func makeChunk(_ text: String, highlightedCursor: Bool = false) -> AttributedString {
                    var chunk = AttributedString(text)
                    if let resolved {
                        chunk.font = resolved.font
                        chunk.foregroundColor = highlightedCursor ? baseBg : resolved.fg
                        if highlightedCursor {
                            chunk.backgroundColor = baseFg.opacity(0.9)
                        } else if let bg = resolved.bg {
                            chunk.backgroundColor = bg
                        }
                        if resolved.underline { chunk.underlineStyle = .single }
                        if resolved.strike { chunk.strikethroughStyle = .single }
                    } else {
                        chunk.font = baseFont
                        chunk.foregroundColor = highlightedCursor ? baseBg : baseFg
                        if highlightedCursor { chunk.backgroundColor = baseFg.opacity(0.9) }
                    }
                    return chunk
                }

                if let cursorCol, !cursorRendered, cursorCol >= currentCol, cursorCol < currentCol + runWidth {
                    let chars = Array(pieceText)
                    let localIdx = min(max(0, cursorCol - currentCol), max(0, chars.count - 1))
                    if localIdx > 0 {
                        result.append(makeChunk(String(chars[0..<localIdx])))
                    }
                    result.append(makeChunk(String(chars[localIdx]), highlightedCursor: true))
                    if localIdx + 1 < chars.count {
                        result.append(makeChunk(String(chars[(localIdx + 1)...])))
                    }
                    cursorRendered = true
                } else {
                    result.append(makeChunk(pieceText))
                }
                currentCol += runWidth
            }

            if let cursorCol, !cursorRendered, cursorCol >= currentCol {
                let pad = cursorCol - currentCol
                if pad > 0 {
                    var spacer = AttributedString(String(repeating: " ", count: pad))
                    spacer.font = baseFont
                    result.append(spacer)
                }
                var caret = AttributedString(" ")
                caret.font = baseFont
                caret.backgroundColor = baseFg.opacity(0.85)
                result.append(caret)
            }
        }

        if result.characters.isEmpty {
            var empty = AttributedString(" ")
            empty.font = baseFont
            empty.foregroundColor = baseFg
            return empty
        }
        return result
    }

    // MARK: - Semantic Plain-Text Fallback (Legacy Mac / Windows / Snapshot)

    private func buildSemanticFallbackText(
        _ raw: String,
        fontSize: CGFloat,
        readerMode: Bool
    ) -> AttributedString {
        let lines = readerMode
            ? TerminalReaderFormatter.formatLines(from: raw)
            : GlobalChatTerminal.recent(raw).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        let regularFont = Font.system(size: fontSize, design: .monospaced)
        let boldFont = Font.system(size: fontSize, weight: .semibold, design: .monospaced)

        let green = Color(red: 0.247, green: 0.725, blue: 0.314)
        let red = Color(red: 0.973, green: 0.318, blue: 0.286)
        let blue = Color(red: 0.475, green: 0.753, blue: 1.000)
        let amber = Color(red: 0.898, green: 0.678, blue: 0.298)
        let muted = Color(red: 0.486, green: 0.525, blue: 0.580)

        var output = AttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 { output.append(AttributedString("\n")) }
            var chunk = AttributedString(line.isEmpty ? " " : line)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("+") && !trimmed.hasPrefix("+++") {
                chunk.font = regularFont
                chunk.foregroundColor = green
                chunk.backgroundColor = green.opacity(0.10)
            } else if trimmed.hasPrefix("-") && !trimmed.hasPrefix("---") {
                chunk.font = regularFont
                chunk.foregroundColor = red
                chunk.backgroundColor = red.opacity(0.10)
            } else if trimmed.hasPrefix("@@") || trimmed.hasPrefix("diff --git") {
                chunk.font = boldFont
                chunk.foregroundColor = blue
            } else if trimmed.hasPrefix("❯ ") || trimmed.hasPrefix("› ") || trimmed.hasPrefix("● ") {
                chunk.font = boldFont
                chunk.foregroundColor = blue
            } else if trimmed.hasPrefix("✓") || trimmed.hasPrefix("✔") || trimmed.hasPrefix("PASS ") {
                chunk.font = boldFont
                chunk.foregroundColor = green
            } else if trimmed.hasPrefix("✗") || trimmed.hasPrefix("✘") || trimmed.hasPrefix("FAIL ") || trimmed.lowercased().hasPrefix("error:") {
                chunk.font = boldFont
                chunk.foregroundColor = red
            } else if trimmed.lowercased().hasPrefix("warning:") || trimmed.hasPrefix("⚠") {
                chunk.font = boldFont
                chunk.foregroundColor = amber
            } else if isSubtleChromeLine(trimmed) {
                chunk.font = regularFont
                chunk.foregroundColor = muted
            } else {
                chunk.font = regularFont
                chunk.foregroundColor = Self.defaultCanvasForeground
            }
            output.append(chunk)
        }
        return output
    }

    private func isSubtleChromeLine(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty else { return false }
        let chromeChars: Set<Character> = ["─", "━", "═", "╭", "╮", "╰", "╯", "┌", "┐", "└", "┘", "│", "├", "┤", "-", "=", "·", " "]
        if trimmed.allSatisfy({ chromeChars.contains($0) }) { return true }
        let lower = trimmed.lowercased()
        return lower.contains("esc to cancel") || lower.contains("enter to select") || lower.contains("? for shortcuts")
    }
}

private extension Color {
    init?(hex: String) {
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
