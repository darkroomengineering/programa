import Foundation

/// One frame of a `MobileChatRequest.liveTerminal` stream, framed like a push (`MobileChatWire.frame`).
nonisolated enum LiveTerminalFrame: Codable, Sendable, Equatable {
    /// The terminal's visible screen as it is now. Sent first, then again only when it changed.
    case screen(LiveTerminalScreen)
    /// Proves the stream is up while the screen is unchanged.
    case heartbeat
    /// The Mac closed the stream; nothing follows.
    case end(LiveTerminalEnd)
}

nonisolated struct LiveTerminalScreen: Codable, Sendable, Equatable {
    /// The terminal the stream resolved, which the phone names in its input requests.
    let surfaceID: UUID
    let title: String
    /// The visible rows as plain text. Always populated for backward compatibility and prompt parsing.
    let text: String
    let columns: Int?
    let rows: Int?
    /// Optional styled grid from Ghostty (true RGB colors, attributes, cursor, alt-screen). Nil from older hosts.
    var styled: LiveTerminalStyledScreen? = nil

    init(
        surfaceID: UUID,
        title: String,
        text: String,
        columns: Int?,
        rows: Int?,
        styled: LiveTerminalStyledScreen? = nil
    ) {
        self.surfaceID = surfaceID
        self.title = title
        self.text = text
        self.columns = columns
        self.rows = rows
        self.styled = styled
    }
}

/// Compact styled terminal mirror derived from Ghostty's render-grid export.
nonisolated struct LiveTerminalStyledScreen: Codable, Sendable, Equatable, Hashable {
    struct Style: Codable, Sendable, Equatable, Hashable {
        /// Hex foreground color ("#RRGGBB"), or nil to inherit `LiveTerminalStyledScreen.fg`.
        var fg: String? = nil
        /// Hex background color ("#RRGGBB"), or nil to inherit `LiveTerminalStyledScreen.bg`.
        var bg: String? = nil
        /// Bitmask of visual attributes.
        var flags: Int = 0

        static let bold = 1 << 0
        static let faint = 1 << 1
        static let italic = 1 << 2
        static let underline = 1 << 3
        static let inverse = 1 << 4
        static let strikethrough = 1 << 5
    }

    struct Run: Codable, Sendable, Equatable, Hashable {
        /// Styled UTF-8 text.
        let t: String
        /// Index into `palette`.
        let s: Int
        /// 0-based column offset when preceded by default blank cells; nil means contiguous with previous run.
        var c: Int? = nil
        /// Terminal cell width when it differs from `t.count` (wide glyphs / combining sequences).
        var w: Int? = nil
    }

    struct Cursor: Codable, Sendable, Equatable, Hashable {
        /// 0-based line index into `lines`.
        let row: Int
        let column: Int
        let visible: Bool
    }

    var fg: String? = nil
    var bg: String? = nil
    var altScreen: Bool? = nil
    var cursor: Cursor? = nil
    let palette: [Style]
    let lines: [[Run]]

    /// Parses Ghostty's `cmux.render-grid.v1` JSON export into a compact, bounded mobile frame.
    /// Applies `reveal` to every text span so hidden/control characters are rendered visibly.
    static func fromGhosttyRenderGrid(
        _ data: Data,
        maxLines: Int = 120,
        maxEstimatedBytes: Int = 110 * 1024,
        reveal: (String) -> String = { $0 }
    ) -> LiveTerminalStyledScreen? {
        struct RawGrid: Decodable {
            struct RawCursor: Decodable {
                let row: Int
                let column: Int
                let visible: Bool
            }
            struct RawStyle: Decodable {
                let id: Int
                let foreground: String
                let background: String
                let bold: Bool
                let faint: Bool
                let italic: Bool
                let underline: Bool
                let inverse: Bool
                let strikethrough: Bool
            }
            struct RawSpan: Decodable {
                let row: Int
                let column: Int
                let style_id: Int
                let cell_width: Int
                let text: String
            }

            let rows: Int
            let cursor: RawCursor?
            let styles: [RawStyle]
            let row_spans: [RawSpan]
            let active_screen: String?
            let terminal_foreground: String?
            let terminal_background: String?
            let scrollback_rows: Int?
            let scrollback_spans: [RawSpan]?
        }

        guard let raw = try? JSONDecoder().decode(RawGrid.self, from: data), raw.rows > 0 else {
            return nil
        }

        let defaultRaw = raw.styles.first { $0.id == 0 }
        let baseFg = raw.terminal_foreground ?? defaultRaw?.foreground
        let baseBg = raw.terminal_background ?? defaultRaw?.background

        var styleIndexByRawID: [Int: Int] = [:]
        var palette: [Style] = []
        palette.reserveCapacity(raw.styles.count)
        for item in raw.styles {
            var flags = 0
            if item.bold { flags |= Style.bold }
            if item.faint { flags |= Style.faint }
            if item.italic { flags |= Style.italic }
            if item.underline { flags |= Style.underline }
            if item.inverse { flags |= Style.inverse }
            if item.strikethrough { flags |= Style.strikethrough }
            let fg = item.foreground == baseFg ? nil : item.foreground
            let bg = item.background == baseBg ? nil : item.background
            styleIndexByRawID[item.id] = palette.count
            palette.append(Style(fg: fg, bg: bg, flags: flags))
        }
        if palette.isEmpty {
            palette.append(Style())
            styleIndexByRawID[0] = 0
        }

        func buildRows(count: Int, spans: [RawGrid.RawSpan]) -> [[Run]] {
            guard count > 0 else { return [] }
            var grouped = Array(repeating: [RawGrid.RawSpan](), count: count)
            for span in spans where span.row >= 0 && span.row < count {
                grouped[span.row].append(span)
            }
            return grouped.map { rowSpans in
                let sorted = rowSpans.sorted { $0.column < $1.column }
                var runs: [Run] = []
                runs.reserveCapacity(sorted.count)
                var expectedCol = 0
                for span in sorted {
                    let revealed = reveal(span.text)
                    guard !revealed.isEmpty else { continue }
                    let styleIdx = styleIndexByRawID[span.style_id] ?? 0
                    let col: Int? = span.column > expectedCol ? span.column : nil
                    let cellWidth = max(1, span.cell_width)
                    let widthOverride: Int? = cellWidth != revealed.count ? cellWidth : nil
                    runs.append(Run(t: revealed, s: styleIdx, c: col, w: widthOverride))
                    expectedCol = span.column + cellWidth
                }
                return runs
            }
        }

        let isAlt = raw.active_screen == "alternate"
        let sbCount = isAlt ? 0 : max(0, raw.scrollback_rows ?? 0)
        let scrollbackLines = buildRows(count: sbCount, spans: raw.scrollback_spans ?? [])
        let viewportLines = buildRows(count: raw.rows, spans: raw.row_spans)

        var combined = scrollbackLines + viewportLines
        let initialViewportOffset = scrollbackLines.count
        var droppedFromTop = 0

        // Trim trailing empty rows below cursor (like `GlobalChatTerminal.recent`).
        let minRetainedRows: Int
        if let cursor = raw.cursor, cursor.visible {
            minRetainedRows = initialViewportOffset + min(max(cursor.row + 1, 1), raw.rows)
        } else {
            minRetainedRows = 0
        }
        while combined.count > minRetainedRows, let last = combined.last, last.isEmpty {
            combined.removeLast()
        }

        // Enforce line cap from the top (drop oldest scrollback first).
        if combined.count > maxLines {
            let dropCount = combined.count - maxLines
            combined.removeFirst(dropCount)
            droppedFromTop += dropCount
        }

        // Enforce byte budget from the top so frames stay comfortably under MobileChatWire.maximumFrameBytes.
        func estimateBytes(_ lines: [[Run]]) -> Int {
            var total = palette.count * 48 + 256
            for line in lines {
                total += 4
                for run in line {
                    total += run.t.utf8.count * 2 + 28
                }
            }
            return total
        }

        var estimated = estimateBytes(combined)
        while estimated > maxEstimatedBytes, combined.count > 1 {
            let removed = combined.removeFirst()
            droppedFromTop += 1
            estimated -= 4 + removed.reduce(0) { $0 + $1.t.utf8.count * 2 + 28 }
        }
        if estimated > maxEstimatedBytes {
            return nil
        }

        let cursor: Cursor? = raw.cursor.flatMap { c in
            guard c.visible else { return nil }
            let row = initialViewportOffset + c.row - droppedFromTop
            guard row >= 0, row < combined.count else { return nil }
            return Cursor(row: row, column: max(0, c.column), visible: true)
        }

        return LiveTerminalStyledScreen(
            fg: baseFg,
            bg: baseBg,
            altScreen: isAlt,
            cursor: cursor,
            palette: palette,
            lines: combined
        )
    }
}

nonisolated enum LiveTerminalEnd: String, Codable, Sendable {
    /// The terminal is gone, private, or not shown to the phone.
    case unavailable
    /// A sign-in prompt is up; the Mac never shows or types into one from the phone.
    case authPrompt
}

/// What the phone types into the terminal. Never a raw key name: the Mac maps each case itself.
nonisolated enum LiveTerminalInput: Codable, Sendable, Equatable {
    /// Typed text. Line breaks and tabs act as Return and Tab keys, like `surface.send_text`.
    case text(String)
    /// One paste; the terminal decides how newlines arrive, like `surface.send_paste`.
    case paste(String)
    case key(LiveTerminalKey)
    /// Ctrl plus one letter, `a` to `z`.
    case control(String)
}

nonisolated enum LiveTerminalKey: String, Codable, Sendable, CaseIterable {
    case enter, tab, escape, backspace, up, down, left, right
    case ctrlC, ctrlD

    /// The key name `TerminalSurface.sendNamedKey` takes.
    var name: String {
        switch self {
        case .enter: "enter"
        case .tab: "tab"
        case .escape: "escape"
        case .backspace: "backspace"
        case .up: "up"
        case .down: "down"
        case .left: "left"
        case .right: "right"
        case .ctrlC: "ctrl+c"
        case .ctrlD: "ctrl+d"
        }
    }
}

extension LiveTerminalInput {
    static let maximumTextBytes = 4 * 1024
    /// Small enough that JSON escaping stays inside `MobileChatWire.maximumRequestBytes`.
    static let maximumPasteBytes = 6 * 1024

    /// Whether the Mac may deliver this input: bounded, and `control` names one ASCII letter.
    var isAcceptable: Bool {
        switch self {
        case let .text(text): !text.isEmpty && text.utf8.count <= Self.maximumTextBytes
        case let .paste(text): !text.isEmpty && text.utf8.count <= Self.maximumPasteBytes
        case .key: true
        case let .control(letter): letter.utf8.count == 1 && letter.utf8.allSatisfy { (0x61...0x7a).contains($0) }
        }
    }
}

/// What a live terminal shows from now on, whichever way the Mac sends it.
nonisolated enum LiveTerminalUpdate: Sendable, Equatable {
    case screen(LiveTerminalScreen)
    /// The Mac shows nothing for now, and the last screen must go. A screen may follow in the same session.
    case locked
    /// Nothing follows.
    case end(LiveTerminalEnd)
}

/// A live terminal the phone holds open: the screens the Mac pushes, and a way to type back.
struct LiveTerminalSession: Sendable {
    let updates: AsyncThrowingStream<LiveTerminalUpdate, Error>
    /// Delivers input to the terminal a screen named, in the order sent; false when the Mac refused it or could not be
    /// reached.
    let send: @Sendable (UUID, LiveTerminalInput) async -> Bool
}

/// Runs one delivery at a time in the order it was queued, so a fast typist's keys reach the Mac in order even though
/// each travels as its own request.
final class LiveTerminalInputQueue: @unchecked Sendable {
    private let deliver: @Sendable (UUID, LiveTerminalInput) async -> Bool
    private let lock = NSLock()
    private var tail: Task<Bool, Never>?

    init(deliver: @escaping @Sendable (UUID, LiveTerminalInput) async -> Bool) {
        self.deliver = deliver
    }

    func send(_ surface: UUID, _ input: LiveTerminalInput) async -> Bool {
        let task: Task<Bool, Never> = lock.withLock {
            let previous = tail
            let next = Task { [deliver] in
                _ = await previous?.value
                return await deliver(surface, input)
            }
            tail = next
            return next
        }
        return await task.value
    }
}
