import Foundation
import SwiftTerm

// On the Mac this file is part of the unit tests only, and the rest comes from the app.
#if os(macOS)
#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif
#endif

/// The phone's terminal engine: SwiftTerm's parser and grid, with nothing that acts outside them.
///
/// It reads bytes any program can write. So it uses only `Terminal`, never SwiftTerm's views; everything the engine
/// would send back, copy, open or announce is dropped; and `TerminalStreamFilter` removes images and most commands
/// before the engine sees them. Not thread-safe: `TerminalStreamEngine` owns it.
nonisolated final class SwiftTermGrid {
    static let maximumHistoryRows = 1_000
    /// Longer than any emoji or letter with its marks. What joins past it is dropped.
    static let maximumJoinedScalars = 16
    /// The engine keeps every new character it has ever drawn. This many after the snapshot, the grid is worn out.
    static let maximumTableEntries = 100_000
    /// How much is read, and roughly how many cells are drawn, between two looks at whether to go on.
    static let sliceBytes = 1_024
    static let sliceCells = 16 * 1_024

    let engine: Terminal
    let host: Host
    private var filter: TerminalStreamFilter
    private(set) var palette = TerminalPalette()
    private var snapshotEntries = 0

    init(columns: Int, rows: Int) {
        host = Host(columns: columns, rows: rows)
        filter = TerminalStreamFilter(columns: columns, rows: rows)
        var options = TerminalOptions(
            cols: columns, rows: rows,
            // A very wide grid keeps less history, so what it can take up doesn't depend on the width.
            scrollback: min(Self.maximumHistoryRows, TerminalStreamWire.maximumGridCells / max(columns, 1)),
            enableSixelReported: false
        )
        options.kittyGraphics = KittyGraphicsConfiguration(
            storageLimitBytes: 0, localMediaPolicy: [], maximumImageDimension: 0, maximumImageBytes: 0
        )
        options.inlineImages = InlineImageConfiguration(
            maximumPixelDimension: 0, maximumDecodedBytes: 0, maximumDisplayDimension: 0, maximumDisplayRows: 0
        )
        options.maximumOscBytes = 64 * 1024
        engine = Terminal(delegate: host, options: options)
        engine.silentLog = true
        // The filter lets none of these through. This is for the day it does.
        for command in Self.ignoredCommands { engine.registerOscHandler(code: command) { _ in } }
    }

    /// Titles, documents, folders, links, notifications, the clipboard, prompt marks and iTerm2's commands. The colors
    /// are here too: `palette` has them.
    static let ignoredCommands = Array(TerminalStreamFilter.colorCommands) + [0, 1, 2, 6, 7, 8, 9, 52, 133, 777, 1337]

    /// Between a program's "begin" and "end synchronized update", when what is drawn isn't meant to be seen yet.
    var isDrawing: Bool { filter.isDrawing }
    /// The Mac has to send a new snapshot, for a new grid.
    var isWornOut: Bool { filter.tableEntries - snapshotEntries > Self.maximumTableEntries }

    /// Call once the Mac's snapshot has been fed.
    func finishSnapshot() {
        palette.keepAsDefaults()
        snapshotEntries = filter.tableEntries
    }

    /// Draws `data`, and asks in between whether to go on. Returns false when it stopped early, which leaves the grid
    /// somewhere in the middle: it must not be shown.
    @discardableResult
    func feed(_ data: Data, while shouldContinue: () -> Bool = { true }) -> Bool {
        var cells = 0
        for start in stride(from: data.startIndex, to: data.endIndex, by: Self.sliceBytes) {
            if start > data.startIndex {
                guard shouldContinue() else { return false }
            }
            for piece in filter.pieces(of: data[start..<min(start + Self.sliceBytes, data.endIndex)]) {
                guard let drawn = draw(piece, while: shouldContinue) else { return false }
                cells += drawn
                guard cells >= Self.sliceCells else { continue }
                guard shouldContinue() else { return false }
                cells = 0
            }
        }
        host.keepSize(of: engine)
        return true
    }

    /// Returns about how many cells that took, or nil if stopped early.
    private func draw(_ piece: TerminalStreamFilter.Piece, while shouldContinue: () -> Bool) -> Int? {
        switch piece {
        case let .bytes(bytes):
            engine.feed(byteArray: bytes)
            return bytes.reduce(bytes.count) { $1 == 0x0a ? $0 + engine.cols : $0 }
        case let .repeated(character, count):
            for start in stride(from: 0, to: count, by: Self.sliceBytes) {
                if start > 0 {
                    guard shouldContinue() else { return nil }
                }
                let length = min(Self.sliceBytes, count - start)
                engine.feed(byteArray: Array(repeatElement(character, count: length).joined()))
            }
            return count
        case let .control(sequence):
            return run(sequence)
        case let .joiner(bytes):
            guard hasRoomToJoin else { return 1 }
            let last = lastCharacter
            engine.feed(byteArray: bytes)
            if bytes == Array("\u{fe0f}".utf8), let last, lastCharacter != last { moveToNextLine() }
            keepCursorInside()
            return 1
        case let .color(command, content):
            palette.apply(command: command, content)
            return 1
        }
    }

    /// The character that fills up the line, when it takes one column.
    private var lastCharacter: Character? {
        guard engine.buffer.x == engine.cols,
              let cell = engine.getCharData(col: engine.cols - 1, row: engine.buffer.y), cell.width == 1 else { return nil }
        return engine.getCharacter(for: cell)
    }

    /// U+FE0F makes a character two columns wide, which the last column has no room for. It belongs on the next line
    /// then, as if it had been that wide all along.
    private func moveToNextLine() {
        guard let character = lastCharacter else { return }
        engine.buffer.x = engine.cols - 1
        engine.feed(text: "\u{1b}[X")
        engine.buffer.x = engine.cols
        engine.feed(text: String(character))
    }

    private func run(_ sequence: [UInt8]) -> Int {
        let buffer = engine.buffer
        let cursor = (buffer.x, buffer.y)
        let isControl = sequence.starts(with: Array("\u{1b}[".utf8))
        let command = String(decoding: isControl ? sequence.filter { !(0x30...0x3b).contains($0) } : sequence, as: UTF8.self)
        // On a full line the engine's cursor is past the last column, and the terminal's is still in it.
        let isFull = buffer.x >= engine.cols
        if isFull, sequence != Array("\u{1b}[3J".utf8), Self.usesColumn.contains(command) { buffer.x = engine.cols - 1 }
        switch command {
        case "\t" where isFull, "\u{1b}[I" where isFull: break
        case "\u{1b}[L", "\u{1b}[M": moveLines(sequence, in: buffer)
        default: engine.feed(byteArray: sequence)
        }
        if isFull, command == "\u{1b}M" { buffer.x = engine.cols }
        keepCursorInside()
        if engine.buffer !== buffer, command != "\u{1b}c" {
            // The cursor goes along to the other screen, unless the program asked for the one it saved.
            if command == "\u{1b}[?h" {
                (engine.buffer.x, engine.buffer.y) = cursor
            } else if sequence != Array("\u{1b}[?1049l".utf8) {
                (engine.buffer.x, engine.buffer.y) = (min(cursor.0, engine.cols - 1), cursor.1)
            }
            // Each of the engine's two screens has its own margins. A terminal has one set for both.
            (engine.buffer.scrollTop, engine.buffer.scrollBottom) = (buffer.scrollTop, buffer.scrollBottom)
            (engine.buffer.marginLeft, engine.buffer.marginRight) = (buffer.marginLeft, buffer.marginRight)
        }
        // The engine clears the program's own screen only when it wasn't showing already.
        if sequence == Array("\u{1b}[?1049h".utf8) { engine.feed(text: "\u{1b}[2J") }
        return command == "\t" || command == "\u{1b}[m" ? 1 : engine.cols * engine.rows
    }

    private static let usesColumn = Set("ABCDEFGJKLMPXZ@`ade".map { "\u{1b}[\($0)" })
        .union(["\u{1b}['}", "\u{1b}['~", "\u{1b}6", "\u{1b}9"])

    /// Inserts or deletes lines, and leaves the cursor in the first column as terminals do.
    private func moveLines(_ sequence: [UInt8], in buffer: Buffer) {
        guard (buffer.scrollTop...buffer.scrollBottom).contains(buffer.y),
              (buffer.marginLeft...buffer.marginRight).contains(min(buffer.x, engine.cols - 1)) else { return }
        // Between side margins the engine takes the height of the region for the number of lines below the cursor.
        let top = buffer.scrollTop
        buffer.scrollTop = buffer.y
        engine.feed(byteArray: sequence)
        buffer.scrollTop = top
        buffer.x = buffer.marginLeft
    }

    /// The engine can leave the cursor further out than the column after the last one, where its next command would
    /// read past the end of the line and stop the app.
    private func keepCursorInside() {
        let buffer = engine.buffer
        if buffer.x > engine.cols { buffer.x = engine.cols }
        if buffer.y >= engine.rows { buffer.y = engine.rows - 1 }
    }

    /// Skips the filter, to test what the engine does with a sequence the filter would have stopped.
    func feedUnfiltered(_ bytes: [UInt8]) {
        engine.feed(byteArray: bytes)
        host.keepSize(of: engine)
    }

    /// The last `count` rows, and never fewer than the screen has.
    func grid(rows count: Int = GlobalChatTerminal.visibleLines) -> TerminalGrid {
        let trimmed = engine.buffer.totalLinesTrimmed
        let history = engine.getTopVisibleRow()
        let start = max(0, history + engine.rows - max(count, engine.rows))
        let rows = (start..<(history + engine.rows)).map { index -> [TerminalGrid.Cell] in
            guard let line = engine.getScrollInvariantLine(row: trimmed + index) else { return [] }
            var cells = (0..<min(line.count, engine.cols)).map { cell(line[$0]) }
            // The engine can write over half of a wide character. A terminal clears the other half.
            for index in cells.indices {
                let isHalf = cells[index].width == 2 && (index + 1 == cells.count || cells[index + 1].width != 0)
                    || cells[index].width == 0 && (index == 0 || cells[index - 1].width != 2)
                if isHalf { cells[index] = .init(character: nil, width: 1, style: cells[index].style) }
            }
            return cells
        }
        let cursor = engine.getCursorLocation()
        return TerminalGrid(
            columns: engine.cols, rows: rows, screenRows: engine.rows,
            cursor: host.isCursorHidden ? nil : .init(
                // Past the last column while the next character is still to wrap.
                row: history - start + min(max(cursor.y, 0), engine.rows - 1), column: min(max(cursor.x, 0), engine.cols - 1)
            ),
            isAlternate: engine.isCurrentBufferAlternate
        )
    }

    private var hasRoomToJoin: Bool {
        let cursor = engine.getCursorLocation()
        var column = min(cursor.x, engine.cols) - 1
        while column > 0, engine.getCharData(col: column, row: cursor.y)?.width == 0 { column -= 1 }
        guard let cell = engine.getCharData(col: column, row: cursor.y) else { return false }
        return engine.getCharacter(for: cell).unicodeScalars.count < Self.maximumJoinedScalars
    }

    private func cell(_ data: CharData) -> TerminalGrid.Cell {
        let attribute = data.attribute
        var flags = 0
        for (style, flag) in styleFlags where attribute.style.contains(style) { flags |= flag }
        let character = engine.getCharacter(for: data)
        return TerminalGrid.Cell(
            // Concealed text too. It is on the Mac's screen, and hiding it here could hide what a command does.
            character: character == "\u{0}" ? nil : character,
            width: Int(data.width),
            style: .init(foreground: Self.ink(attribute.fg), background: Self.ink(attribute.bg), flags: flags)
        )
    }

    private let styleFlags: [(CharacterStyle, Int)] = [
        (.bold, LiveTerminalStyledScreen.Style.bold), (.dim, LiveTerminalStyledScreen.Style.faint),
        (.italic, LiveTerminalStyledScreen.Style.italic), (.underline, LiveTerminalStyledScreen.Style.underline),
        (.inverse, LiveTerminalStyledScreen.Style.inverse), (.crossedOut, LiveTerminalStyledScreen.Style.strikethrough),
    ]

    private static func ink(_ color: Attribute.Color) -> TerminalGrid.Ink {
        switch color {
        case let .ansi256(code): .palette(code)
        case let .trueColor(red, green, blue): .rgb(red, green, blue)
        case .defaultColor, .defaultInvertedColor: .standard
        }
    }

    /// What the engine asks of the app around it. The answer is always nothing.
    final class Host: TerminalDelegate {
        private let columns: Int
        private let rows: Int
        private(set) var isCursorHidden = false

        init(columns: Int, rows: Int) {
            self.columns = columns
            self.rows = rows
        }

        /// Only the Mac sizes the grid. A program can ask for 80 or 132 columns; this undoes it in the same step, so
        /// what follows is laid out for the real size.
        func keepSize(of engine: Terminal) { engine.resize(cols: columns, rows: rows) }
        func sizeChanged(source: Terminal) { keepSize(of: source) }

        func showCursor(source: Terminal) { isCursorHidden = false }
        func hideCursor(source: Terminal) { isCursorHidden = true }

        func send(source: Terminal, data: ArraySlice<UInt8>) {}
        func isProcessTrusted(source: Terminal) -> Bool { false }
        func clipboardRead(source: Terminal) -> Data? { nil }
        func clipboardCopy(source: Terminal, content: Data) {}
        func windowCommand(source: Terminal, command: Terminal.WindowManipulationCommand) -> [UInt8]? { nil }
        func notify(source: Terminal, title: String, body: String) {}
        func iTermContent(source: Terminal, content: ArraySlice<UInt8>) {}
        func createImage(source: Terminal, data: Data, width: ImageSizeRequest, height: ImageSizeRequest, preserveAspectRatio: Bool) {}
        func createImageFromBitmap(source: Terminal, bytes: inout [UInt8], width: Int, height: Int) {}
    }
}
