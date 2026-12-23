import AppKit
import SwiftTerm
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The phone's terminal engine, fed what a hostile program could print. The adapter is compiled into this target, the
/// only one on the Mac that links SwiftTerm.
final class SwiftTermGridTests: XCTestCase {
    private let escape = "\u{1b}"

    private func makeGrid(_ text: String = "", columns: Int = 20, rows: Int = 5) -> SwiftTermGrid {
        let grid = SwiftTermGrid(columns: columns, rows: rows)
        grid.feed(Data(text.utf8))
        return grid
    }

    private func screen(_ grid: SwiftTermGrid, rows: Int = 120) -> LiveTerminalScreen {
        grid.grid(rows: rows).screen(surfaceID: UUID(), title: "", palette: grid.palette)
    }

    private func text(_ grid: SwiftTermGrid) -> String { screen(grid).text }

    private func hasLink(_ grid: SwiftTermGrid) -> Bool {
        (0..<grid.engine.rows).contains { row in
            (0..<grid.engine.cols).contains { grid.engine.getCharData(col: $0, row: row)?.hasPayload == true }
        }
    }

    // MARK: - Drawing

    func testTextStylesAndCursor() throws {
        let grid = makeGrid("\(escape)[1;31mred\(escape)[0m \(escape)[48;2;1;2;3mx\(escape)[0m\r\n漢字")
        let shown = screen(grid)
        XCTAssertEqual(shown.text, "red x\n漢字")
        let styled = try XCTUnwrap(shown.styled)
        XCTAssertEqual(styled.cursor, .init(row: 1, column: 4, visible: true))
        XCTAssertEqual(styled.lines[1], [.init(t: "漢字", s: 0, w: 4)])
        let red = styled.palette[styled.lines[0][0].s]
        XCTAssertEqual([red.fg, red.bg], ["#CD0000", nil])
        XCTAssertEqual(red.flags, LiveTerminalStyledScreen.Style.bold)
        XCTAssertEqual(styled.palette[styled.lines[0][2].s].bg, "#010203")
    }

    func testTheCursorIsHiddenUntilShownOrReset() {
        for back in ["\(escape)[?25h", "\(escape)[!p", "\(escape)c"] {
            let grid = makeGrid("\(escape)[?25l")
            XCTAssertNil(grid.grid().cursor)
            grid.feed(Data(back.utf8))
            XCTAssertNotNil(grid.grid().cursor, back.debugDescription)
        }
    }

    func testTheAlternateScreenComesAndGoes() {
        let grid = makeGrid("before\(escape)[?1049h\(escape)[Hmenu")
        XCTAssertEqual(text(grid), "menu")
        XCTAssertEqual(screen(grid).styled?.altScreen, true)
        grid.feed(Data("\(escape)[?1049l".utf8))
        XCTAssertEqual(text(grid), "before")
    }

    func testHistoryIsKeptUpToItsLimit() {
        let grid = makeGrid((0..<3_000).map { "line \($0)\r\n" }.joined())
        XCTAssertEqual(grid.engine.buffer.totalLinesTrimmed, 3_001 - 5 - SwiftTermGrid.maximumHistoryRows)
        XCTAssertTrue(text(grid).hasPrefix("line 2881\n"), String(text(grid).prefix(20)))
        XCTAssertTrue(text(grid).hasSuffix("line 2999\n"))
        XCTAssertEqual(grid.grid(rows: .max).rows.count, SwiftTermGrid.maximumHistoryRows + 5)
    }

    func testColorCommandsReachThePaletteAndResetsReturnToTheSnapshot() {
        let grid = makeGrid("\(escape)]4;1;#112233\u{7}\(escape)]11;#445566\u{7}\(escape)[31mx")
        grid.finishSnapshot()
        XCTAssertEqual(screen(grid).styled?.palette.last?.fg, "#112233")
        XCTAssertEqual(screen(grid).styled?.bg, "#445566")
        grid.feed(Data("\(escape)]4;1;#ffffff\u{7}\(escape)]104\u{7}".utf8))
        XCTAssertEqual(screen(grid).styled?.palette.last?.fg, "#112233")
    }

    // MARK: - Containment

    private var commands: [(name: String, text: String)] {
        [
            ("clipboard write", "\(escape)]52;c;aGFja2Vk\u{7}"), ("clipboard read", "\(escape)]52;c;?\u{7}"),
            ("link", "\(escape)]8;;https://example.com\u{7}click\(escape)]8;;\u{7}"),
            ("document", "\(escape)]6;file:///etc/passwd\u{7}"), ("folder", "\(escape)]7;file:///etc\u{7}"),
            ("notification", "\(escape)]9;hi\u{7}\(escape)]777;notify;a;b\u{7}"),
            ("iTerm2", "\(escape)]1337;File=inline=1;width=2;height=2:R0lGODlhAQABAAAAACw=\u{7}"),
            ("iTerm2 clipboard", "\(escape)]1337;Copy=:aGFja2Vk\u{7}"), ("title", "\(escape)]2;t\u{7}\(escape)[21t"),
            ("Sixel", "\(escape)Pq#0;2;100;0;0#0~~~~-~~~~\(escape)\\"),
            ("Kitty", "\(escape)_Ga=T,f=24,s=1,v=1;/wAA\(escape)\\"), ("Kitty query", "\(escape)_Gi=1,a=q,s=1,v=1,f=24;AAAA\(escape)\\"),
            ("status", "\(escape)[5n\(escape)[6n\(escape)[?6n"), ("identity", "\(escape)[c\(escape)[>c\(escape)[=c\(escape)[>q\u{5}"),
            ("settings", "\(escape)P$qm\(escape)\\\(escape)[?25$p\(escape)]4;1;?\u{7}\(escape)]10;?\u{7}\(escape)[?u"),
            ("window", "\(escape)[8;50;200t\(escape)[4;900;900t\(escape)[18t\(escape)[14t"),
        ]
    }

    func testNothingLeavesTheEngineAndTheScreenStaysClean() {
        let before = NSPasteboard.general.changeCount
        for (name, command) in commands {
            let grid = makeGrid("a" + command + "b")
            XCTAssertFalse(hasLink(grid), name)
            XCTAssertEqual(text(grid), name == "link" ? "aclickb" : "ab", name)
            XCTAssertEqual([grid.engine.cols, grid.engine.rows], [20, 5], name)
        }
        XCTAssertEqual(NSPasteboard.general.changeCount, before)
    }

    /// The same commands without the filter, which has to be able to fail without anything getting out.
    func testTheEngineAloneIgnoresCommandsToo() {
        let before = NSPasteboard.general.changeCount
        for (name, command) in commands {
            let grid = makeGrid()
            grid.feedUnfiltered(Array(command.utf8))
            XCTAssertFalse(hasLink(grid), name)
            XCTAssertFalse(grid.engine.buffer.hasAnyImages, name)
            XCTAssertEqual([grid.engine.cols, grid.engine.rows], [20, 5], name)
        }
        XCTAssertEqual(NSPasteboard.general.changeCount, before)
    }

    func testTheEngineIsToldNothingAndHasNowhereToSend() {
        let grid = makeGrid()
        XCTAssertFalse(grid.host.isProcessTrusted(source: grid.engine))
        XCTAssertNil(grid.host.clipboardRead(source: grid.engine))
        XCTAssertNil(grid.host.windowCommand(source: grid.engine, command: .reportTextAreaCharacters))
        // A reply could only leave through something the host holds, and it holds a size and a flag.
        XCTAssertEqual(Mirror(reflecting: grid.host).children.map(\.label), ["columns", "rows", "isCursorHidden"])
    }

    func testTheMacsSizeWinsOverAColumnSwitch() {
        for command in ["\(escape)[?40h\(escape)[?3h", "\(escape)[?40h\(escape)[?3l", "\(escape)[?40;3h"] {
            let line = String(repeating: "x", count: 25)
            let whole = makeGrid(command + line, columns: 20)
            XCTAssertEqual([whole.engine.cols, whole.engine.rows], [20, 5], command.debugDescription)
            // What follows in the same bytes is already laid out for the Mac's size.
            XCTAssertEqual(text(whole), String(repeating: "x", count: 20) + "\nxxxxx", command.debugDescription)
        }
    }

    func testEverySplitGivesTheSameGrid() {
        let output = "\(escape)[2J\(escape)[Hé✓ 👩\u{200D}💻 e\u{301}\(escape)[1;3;38;5;200mstyled\(escape)[0m\r\n"
            + "\(escape)]0;✓ title\u{7}\(escape)Pq#0~~\(escape)\\\(escape)_Ga=T;AAAA\(escape)\\\(escape)(0lqk\(escape)(B"
            + "\(escape)[?40h\(escape)[?3h\(escape)[?2026h\(escape)[5;3Hdone\(escape)[?2026l\(escape)[A\(escape)[2P"
            + "\(escape)]8;;https://example.com\(escape)\\link\(escape)]8;;\(escape)\\\(escape)]4;1;#010203\u{7}\(escape)[31m!"
        let bytes = Array(output.utf8)
        let whole = makeGrid(output)
        for size in [1, 2, 3, 5, 7, 11] {
            let split = makeGrid()
            for start in stride(from: 0, to: bytes.count, by: size) {
                split.feed(Data(bytes[start..<min(start + size, bytes.count)]))
            }
            XCTAssertEqual(split.grid(), whole.grid(), "chunks of \(size)")
            XCTAssertEqual(split.palette, whole.palette, "chunks of \(size)")
        }
        for cut in 1..<bytes.count {
            let split = makeGrid()
            split.feed(Data(bytes[..<cut]))
            split.feed(Data(bytes[cut...]))
            XCTAssertEqual(split.grid(), whole.grid(), "cut at \(cut)")
        }
    }

    // MARK: - Memory

    /// Each scalar the engine joins copies the whole character again, so an endless one would take memory that grows
    /// with the square of its length.
    func testNoCharacterGrowsPastItsLimit() {
        func longest(_ grid: SwiftTermGrid) -> Int {
            grid.grid().rows.joined().compactMap { $0.character?.unicodeScalars.count }.max() ?? 0
        }
        let marks = String(repeating: "\u{301}", count: 500)
        let family = String(repeating: "👩\u{200D}", count: 500)
        // Coming back to a character, and a wide one that doesn't fit and leaves the marks to the one before it.
        let returning = String(repeating: "\(escape)[1;2H\u{301}\u{302}\(escape)[2;1Hx", count: 500)
        let dropped = "\(escape)[?7l\(escape)[1;19Ha" + String(repeating: "\(escape)[1;20H漢\u{301}\u{302}", count: 500)
        for (name, text) in [("marks", "a" + marks), ("family", family), ("returning", "a" + returning), ("dropped", dropped)] {
            XCTAssertLessThanOrEqual(longest(makeGrid(text)), SwiftTermGrid.maximumJoinedScalars + 1, name)
        }
    }

    /// The filter has to know every scalar the engine joins, or one it misses could grow without limit.
    func testTheFilterKnowsEveryScalarTheEngineJoins() {
        let engine = SwiftTermGrid(columns: 20, rows: 5).engine
        var missed: [String] = []
        for value in Array(UInt32(0xa0)...0x323af) + Array(0xe0000...0xe01ef) {
            guard let scalar = Unicode.Scalar(value), !TerminalStreamFilter.joins(scalar) else { continue }
            engine.feed(text: "\r\u{1b}[Ka")
            engine.feed(byteArray: Array(String(scalar).utf8))
            if let cell = engine.getCharData(col: 0, row: 0), engine.getCharacter(for: cell) != "a" {
                missed.append(String(value, radix: 16))
            }
        }
        XCTAssertEqual(missed, [])
    }

    func testAGridWearsOutAfterManyNewCharactersAndTheSnapshotDoesNotCount() {
        let emoji = String(repeating: "😀", count: SwiftTermGrid.maximumTableEntries)
        let grid = makeGrid(emoji)
        grid.finishSnapshot()
        XCTAssertFalse(grid.isWornOut)
        grid.feed(Data(emoji.utf8))
        XCTAssertFalse(grid.isWornOut)
        grid.feed(Data("😀".utf8))
        XCTAssertTrue(grid.isWornOut)
    }

    func testAVeryWideGridKeepsLessHistory() {
        XCTAssertEqual(SwiftTermGrid(columns: 65_535, rows: 2).engine.options.scrollback, 32)
        XCTAssertEqual(SwiftTermGrid(columns: 200, rows: 50).engine.options.scrollback, SwiftTermGrid.maximumHistoryRows)
    }

    func testAnEndlessSequenceTakesNoMemoryAndLeavesTheScreen() {
        for introducer in ["\(escape)Pq", "\(escape)_G", "\(escape)]52;c;", "\(escape)["] {
            let grid = makeGrid("before\(introducer)")
            for _ in 0..<64 { grid.feed(Data(repeating: UInt8(ascii: "1"), count: 64 * 1024)) }
            XCTAssertEqual(text(grid).prefix(6), "before", introducer.debugDescription)
        }
    }
}
