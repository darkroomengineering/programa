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

    let engine: Terminal
    let host: Host
    private var filter = TerminalStreamFilter()
    private(set) var palette = TerminalPalette()
    private var snapshotEntries = 0

    init(columns: Int, rows: Int) {
        host = Host(columns: columns, rows: rows)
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

    func feed(_ data: Data) {
        for piece in filter.pieces(of: data) {
            switch piece {
            case let .bytes(bytes): engine.feed(byteArray: bytes)
            case let .joiner(bytes): if hasRoomToJoin { engine.feed(byteArray: bytes) }
            case let .color(command, content): palette.apply(command: command, content)
            }
        }
        host.keepSize(of: engine)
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
            return (0..<min(line.count, engine.cols)).map { cell(line[$0]) }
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
            character: character == "\u{0}" ? nil : (attribute.style.contains(.invisible) ? " " : character),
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
