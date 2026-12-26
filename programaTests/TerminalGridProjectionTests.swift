import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The engine's grid in the terms the phone's terminal views draw.
final class TerminalGridProjectionTests: XCTestCase {
    private typealias Cell = TerminalGrid.Cell
    private typealias Style = LiveTerminalStyledScreen.Style

    private func cells(_ text: String, _ style: TerminalGrid.Style = .plain) -> [Cell] {
        text.map { Cell(character: $0, style: style) }
    }

    private func blank(_ count: Int) -> [Cell] { Array(repeating: Cell(), count: count) }

    private func screen(_ rows: [[Cell]], cursor: TerminalGrid.Cursor? = nil, palette: TerminalPalette = .init()) -> LiveTerminalScreen {
        TerminalGrid(columns: 10, rows: rows, screenRows: rows.count, cursor: cursor)
            .screen(surfaceID: UUID(), title: "zsh", palette: palette)
    }

    func testARowBecomesRunsOfOneStyleWithGaps() throws {
        let red = TerminalGrid.Style(foreground: .palette(1), flags: Style.bold)
        let shown = screen([cells("ab") + cells("cd", red) + blank(3) + cells("e") + blank(2)])
        let styled = try XCTUnwrap(shown.styled)
        XCTAssertEqual(shown.text, "abcd   e")
        XCTAssertEqual(styled.lines, [[.init(t: "ab", s: 0), .init(t: "cd", s: 1), .init(t: "e", s: 0, c: 7)]])
        XCTAssertEqual(styled.palette, [.init(), .init(fg: "#CD0000", bg: nil, flags: Style.bold)])
    }

    func testAPaintedBlankIsDrawnAndAWideCharacterTakesTwoColumns() {
        let blue = TerminalGrid.Style(background: .rgb(0, 0, 255))
        let wide = [Cell(character: "漢", width: 2), Cell(width: 0)]
        let styled = screen([[Cell(style: blue)] + wide + cells("x")]).styled
        XCTAssertEqual(styled?.lines, [[.init(t: " ", s: 1), .init(t: "漢x", s: 0, w: 3)]])
        XCTAssertEqual(styled?.palette.last?.bg, "#0000FF")
    }

    func testBlankRowsBelowTheCursorGoAndTheCursorStays() {
        let rows = [cells("one"), blank(10), blank(10), blank(10)]
        let shown = screen(rows, cursor: .init(row: 1, column: 4))
        XCTAssertEqual(shown.text, "one\n")
        XCTAssertEqual(shown.styled?.cursor, .init(row: 1, column: 4, visible: true))
        XCTAssertEqual(screen(rows).text, "one")
        XCTAssertNil(screen(rows).styled?.cursor)
    }

    func testOnlyTheLatestRowsAreSent() {
        let count = GlobalChatTerminal.visibleLines + 5
        let shown = screen((0..<count).map { cells("\($0)") }, cursor: .init(row: count - 1, column: 0))
        XCTAssertEqual(shown.styled?.lines.count, GlobalChatTerminal.visibleLines)
        XCTAssertTrue(shown.text.hasPrefix("5\n"))
        XCTAssertEqual(shown.styled?.cursor?.row, GlobalChatTerminal.visibleLines - 1)
    }

    func testHiddenCharactersAreSpelledOut() {
        XCTAssertEqual(screen([cells("rm\u{200B} x")]).text, "rm⟨U+200B⟩ x")
        XCTAssertEqual(screen([cells("a\u{202E}b")]).text, "a⟨U+202E⟩b")
        // These are how the characters are written, and hide nothing.
        for text in ["👩\u{200D}💻", "👩🏽\u{200D}💻", "❤\u{FE0F}\u{200D}🔥", "✔\u{FE0F}", "1\u{FE0F}\u{20E3}", "e\u{301}", "\u{2800}⣿"] { XCTAssertEqual(screen([cells(text)]).text, text) }
    }

    /// Digits, `#` and `*` count as emoji in Unicode.
    func testAJoinerIsHiddenOnlyBetweenTwoEmoji() {
        for (text, shown) in [
            ("1\u{200D}", "1⟨U+200D⟩"), ("#\u{200D}", "#⟨U+200D⟩"), ("1\u{FE0F}", "1⟨U+FE0F⟩"), ("👩\u{200D}", "👩⟨U+200D⟩"),
            ("👩\u{200D}\u{301}", "👩⟨U+200D⟩\u{301}"), ("a\u{FE0F}", "a⟨U+FE0F⟩"),
        ] { XCTAssertEqual(screen([cells(text)]).text, shown, shown) }
    }

    func testPaletteCommandsAndResets() {
        var palette = TerminalPalette()
        func apply(_ command: Int, _ content: String) { palette.apply(command: command, Array(content.utf8)) }
        XCTAssertNil(palette.foreground)
        XCTAssertEqual([palette[16], palette[196], palette[255]], ["#000000", "#FF0000", "#EEEEEE"])
        apply(4, "1;rgb:12/34/56;2;#fff;300;#000000")
        apply(10, "rgb:ffff/8000/0000;#010203")
        XCTAssertEqual([palette[1], palette[2], palette.foreground, palette.background], ["#123456", "#FFFFFF", "#FF7F00", "#010203"])
        palette.keepAsDefaults()
        apply(4, "1;#000000;2;#000000")
        apply(11, "#ffffff")
        apply(104, "1")
        XCTAssertEqual([palette[1], palette[2]], ["#123456", "#000000"])
        apply(104, "")
        apply(111, "")
        XCTAssertEqual([palette[2], palette.background], ["#FFFFFF", "#010203"])
        let before = palette
        for (command, content) in [(4, "1;?"), (4, "x;#000000"), (4, "1"), (10, "?"), (10, "rgb:+1/00/00"), (11, "#12345"), (4, "1;rgb:1/2")] {
            apply(command, content)
        }
        XCTAssertEqual(palette, before)
    }
}
