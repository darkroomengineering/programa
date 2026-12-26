import Foundation

/// The most recent rows of the phone's terminal engine, in the terms the app draws them in. Engines fill one in, so
/// nothing outside the adapter knows which engine there is.
nonisolated struct TerminalGrid: Sendable, Equatable {
    enum Ink: Sendable, Equatable, Hashable {
        case standard
        case palette(UInt8)
        case rgb(UInt8, UInt8, UInt8)
    }

    struct Style: Sendable, Equatable, Hashable {
        var foreground = Ink.standard
        var background = Ink.standard
        /// The bits of `LiveTerminalStyledScreen.Style`.
        var flags = 0

        static let plain = Style()
    }

    struct Cell: Sendable, Equatable {
        /// Nil where nothing was ever written.
        var character: Character?
        /// 0 for the second half of a wide character.
        var width = 1
        var style = Style.plain
    }

    struct Cursor: Sendable, Equatable {
        /// Counts from the first row of `rows`.
        var row: Int
        var column: Int
    }

    var columns: Int
    /// Rows of history first, then the screen.
    var rows: [[Cell]]
    /// How many of `rows` are the screen.
    var screenRows: Int
    /// Nil while a program hides it.
    var cursor: Cursor?
    var isAlternate = false
}

/// The colors a terminal's programs draw with, as its OSC commands set them.
nonisolated struct TerminalPalette: Sendable, Equatable {
    private struct Colors: Sendable, Equatable {
        var indexed: [String]
        /// Nil until the terminal names it, which leaves the app's own color.
        var foreground: String?
        var background: String?
    }

    private var colors: Colors
    private var defaults: Colors

    init() {
        colors = Colors(indexed: Self.xterm)
        defaults = colors
    }

    var foreground: String? { colors.foreground }
    var background: String? { colors.background }
    subscript(index: UInt8) -> String { colors.indexed[Int(index)] }

    /// What the colors are now is what a program's reset goes back to. For when the snapshot has been read.
    mutating func keepAsDefaults() { defaults = colors }

    /// Runs one OSC color command. Questions and what doesn't parse change nothing.
    mutating func apply(command: Int, _ content: [UInt8]) {
        let fields = String(decoding: content, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
        switch command {
        case 4:
            for pair in stride(from: 0, to: fields.count - 1, by: 2) {
                guard let index = UInt8(fields[pair]), let color = Self.color(fields[pair + 1]) else { continue }
                colors.indexed[Int(index)] = color
            }
        case 10, 11, 12:
            // One command can go on to set the next ones in line.
            for (offset, field) in fields.prefix(13 - command).enumerated() {
                guard let color = Self.color(field) else { continue }
                switch command + offset {
                case 10: colors.foreground = color
                case 11: colors.background = color
                default: break
                }
            }
        case 104:
            if fields.allSatisfy(\.isEmpty) {
                colors.indexed = defaults.indexed
            } else {
                for index in fields.compactMap({ UInt8($0) }) { colors.indexed[Int(index)] = defaults.indexed[Int(index)] }
            }
        case 110: colors.foreground = defaults.foreground
        case 111: colors.background = defaults.background
        default: break
        }
    }

    /// `rgb:` with one to four hex digits for each part, or `#` with three equal groups of them.
    static func color(_ text: Substring) -> String? {
        let parts: [Substring]
        if text.hasPrefix("rgb:") {
            parts = text.dropFirst(4).split(separator: "/", omittingEmptySubsequences: false)
        } else if text.hasPrefix("#") {
            let digits = text.dropFirst()
            guard digits.count % 3 == 0, (3...12).contains(digits.count) else { return nil }
            let size = digits.count / 3
            parts = (0..<3).map { digits.dropFirst($0 * size).prefix(size) }
        } else {
            return nil
        }
        guard parts.count == 3 else { return nil }
        var values: [UInt8] = []
        for part in parts {
            guard (1...4).contains(part.count), part.utf8.allSatisfy({ UInt8(ascii: "0") <= $0 }),
                  let value = Int(part, radix: 16) else { return nil }
            values.append(UInt8(value * 255 / ((1 << (4 * part.count)) - 1)))
        }
        return hex(values[0], values[1], values[2])
    }

    static func hex(_ red: UInt8, _ green: UInt8, _ blue: UInt8) -> String {
        let digits = Array("0123456789ABCDEF")
        var text = "#"
        for part in [red, green, blue] {
            text.append(digits[Int(part >> 4)])
            text.append(digits[Int(part & 15)])
        }
        return text
    }

    /// What xterm starts with. The Mac's snapshot brings its own colors.
    private static let xterm: [String] = {
        let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
        let base = [
            "#000000", "#CD0000", "#00CD00", "#CDCD00", "#0000EE", "#CD00CD", "#00CDCD", "#E5E5E5",
            "#7F7F7F", "#FF0000", "#00FF00", "#FFFF00", "#5C5CFF", "#FF00FF", "#00FFFF", "#FFFFFF",
        ]
        let cube = (0..<216).map { hex(levels[$0 / 36], levels[$0 / 6 % 6], levels[$0 % 6]) }
        let grays = (0..<24).map { step -> String in
            let level = UInt8(8 + 10 * step)
            return hex(level, level, level)
        }
        return base + cube + grays
    }()
}

nonisolated extension TerminalGrid {
    /// What the app's terminal views take: the screen as plain text and as styled lines, cut like the Mac cuts its own.
    func screen(surfaceID: UUID, title: String, palette: TerminalPalette) -> LiveTerminalScreen {
        var styles: [LiveTerminalStyledScreen.Style] = []
        var styleIndexes: [Style: Int] = [:]
        func index(of style: Style) -> Int {
            if let known = styleIndexes[style] { return known }
            styleIndexes[style] = styles.count
            styles.append(.init(
                fg: Self.color(style.foreground, in: palette), bg: Self.color(style.background, in: palette),
                flags: style.flags
            ))
            return styles.count - 1
        }
        _ = index(of: .plain)

        // A program that paints the top of an empty screen leaves blank rows below, which would push it out of view.
        var end = rows.count
        let kept = cursor.map { $0.row + 1 } ?? 0
        while end > kept, rows[end - 1].allSatisfy(\.isBlank) { end -= 1 }
        let start = max(0, end - GlobalChatTerminal.visibleLines)

        var lines: [[LiveTerminalStyledScreen.Run]] = []
        var text: [String] = []
        for row in rows[start..<end] {
            let (runs, plain) = Self.line(row, index: index)
            lines.append(runs)
            text.append(plain)
        }
        let shownCursor = cursor.flatMap { cursor -> LiveTerminalStyledScreen.Cursor? in
            guard (start..<end).contains(cursor.row) else { return nil }
            return .init(row: cursor.row - start, column: cursor.column, visible: true)
        }
        return LiveTerminalScreen(
            surfaceID: surfaceID, title: title, text: text.joined(separator: "\n"),
            columns: columns, rows: screenRows,
            styled: LiveTerminalStyledScreen(
                fg: palette.foreground, bg: palette.background, altScreen: isAlternate, cursor: shownCursor,
                palette: styles, lines: lines
            )
        )
    }

    private static func color(_ ink: Ink, in palette: TerminalPalette) -> String? {
        switch ink {
        case .standard: nil
        case let .palette(index): palette[index]
        case let .rgb(red, green, blue): TerminalPalette.hex(red, green, blue)
        }
    }

    /// One row as runs of equal style, and as text. Cells nothing was written to become a gap before the next run.
    private static func line(
        _ cells: [Cell], index: (Style) -> Int
    ) -> (runs: [LiveTerminalStyledScreen.Run], text: String) {
        var runs: [LiveTerminalStyledScreen.Run] = []
        var plain = ""
        var column = 0
        /// Where the last run ended, and the run being built.
        var covered = 0
        var open: (text: String, style: Style, start: Int, width: Int)?

        func close() {
            guard let run = open else { return }
            runs.append(.init(
                t: run.text, s: index(run.style), c: run.start > covered ? run.start : nil,
                w: run.width == run.text.count ? nil : run.width
            ))
            covered = run.start + run.width
            open = nil
        }

        for cell in cells where cell.width > 0 {
            defer { column += cell.width }
            if cell.isBlank {
                close()
                plain.append(" ")
                continue
            }
            let shown = cell.character.map(Self.revealed) ?? " "
            plain += shown
            if open?.style == cell.style {
                open?.text += shown
                open?.width += cell.width
            } else {
                close()
                open = (shown, cell.style, column, cell.width)
            }
        }
        close()
        while plain.last == " " { plain.removeLast() }
        return (runs, plain)
    }

    /// Characters that would hide part of what the terminal holds are spelled out, as in the Mac's own screens. The
    /// parts of an emoji and the empty Braille cell that graphs are drawn with are what they look like.
    private static func revealed(_ character: Character) -> String {
        let scalars = Array(character.unicodeScalars)
        guard scalars.contains(where: { $0.value > 0x7e && $0.hidesText }) else { return String(character) }
        var shown = ""
        for (index, scalar) in scalars.enumerated() {
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            let belongs: Bool = switch scalar {
            case "\u{2800}": true
            case "\u{200D}": scalars[..<index].last { $0 != "\u{FE0F}" }?.isPicture == true && next?.isPicture == true
            case "\u{FE0E}", "\u{FE0F}": index > 0 && (scalars[index - 1].isPicture || next == "\u{20E3}")
            default: false
            }
            if scalar.hidesText, !belongs {
                shown += String(format: "⟨U+%04X⟩", scalar.value)
            } else {
                shown.unicodeScalars.append(scalar)
            }
        }
        return shown
    }
}

private nonisolated extension TerminalGrid.Cell {
    var isBlank: Bool { character == nil && style == .plain }
}

private nonisolated extension Unicode.Scalar {
    /// An emoji on its own. Digits, `#` and `*` count as emoji too, because keycaps are made of them.
    var isPicture: Bool { properties.isEmoji && value > 0x7f }
}

nonisolated extension Unicode.Scalar {
    /// Whether text with this scalar can hide part of itself: control, format and other invisible characters
    /// (variation selectors, fillers), and line or paragraph separators.
    var hidesText: Bool {
        CharacterSet.controlCharacters.contains(self) || properties.isDefaultIgnorableCodePoint
            || self == "\u{2028}" || self == "\u{2029}" || self == "\u{2800}"
            || self == "\u{1D159}" || self == "\u{FFFC}"
    }
}
