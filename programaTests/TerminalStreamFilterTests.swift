import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// What reaches the phone's terminal engine from output any program can write.
final class TerminalStreamFilterTests: XCTestCase {
    private typealias Piece = TerminalStreamFilter.Piece

    /// The pieces with neighboring bytes and sequences joined, so where the output was split doesn't show.
    private func pieces(_ chunks: [Data], filter: inout TerminalStreamFilter) -> [Piece] {
        chunks.flatMap { filter.pieces(of: $0) }.map { (piece: Piece) -> Piece in
            if case let .control(sequence) = piece { .bytes(sequence) } else { piece }
        }.reduce(into: []) { joined, piece in
            if case let .bytes(more) = piece, case let .bytes(bytes)? = joined.last {
                joined[joined.count - 1] = .bytes(bytes + more)
            } else {
                joined.append(piece)
            }
        }
    }

    private func pieces(_ bytes: [UInt8]) -> [Piece] {
        var filter = TerminalStreamFilter(columns: 20, rows: 5)
        return pieces([Data(bytes)], filter: &filter)
    }

    private func text(_ text: String) -> [Piece] { [.bytes(Array(text.utf8))] }

    private static let image = "#0;2;0;0;0~~@@vv-"
    private static let hostile: [(name: String, bytes: [UInt8])] = [
        ("Sixel", Array("a\u{1b}P0;1;0q\(image)\u{1b}\\b".utf8)),
        ("Sixel without parameters", Array("a\u{1b}Pq\(image)\u{1b}\\b".utf8)),
        ("Sixel in one-byte form after an escape", Array("a\u{1b}".utf8) + [0x90] + Array("q\(image)\u{1b}\\b".utf8)),
        ("Sixel after a cut-off control sequence", Array("a\u{1b}[1;2\u{1b}Pq\(image)\u{1b}\\b".utf8)),
        ("Sixel canceled", Array("a\u{1b}Pq\(image)\u{18}b".utf8)),
        ("Sixel with high bytes", Array("a\u{1b}Pq".utf8) + [0x9c, 0x9b, 0xff] + Array("\(image)\u{1b}\\b".utf8)),
        ("Kitty", Array("a\u{1b}_Ga=T,f=100;iVBORw0KGgo=\u{1b}\\b".utf8)),
        ("Kitty in one-byte form after an escape", Array("a\u{1b}".utf8) + [0x9f] + Array("Ga=T;AAAA\u{1b}\\b".utf8)),
        ("Kitty inside a control sequence", Array("a\u{1b}[".utf8) + [0x9f] + Array("Ga=T;AAAA\u{1b}\\b".utf8)),
        ("iTerm2 image", Array("a\u{1b}]1337;File=inline=1:AAAA\u{7}b".utf8)),
        ("clipboard", Array("a\u{1b}]52;c;aGk=\u{7}b".utf8)),
        ("clipboard with zeros in its number", Array("a\u{1b}]0052;c;aGk=\u{1b}\\b".utf8)),
        ("link", Array("a\u{1b}]8;;https://example.com\u{1b}\\b".utf8)),
        ("folder", Array("a\u{1b}]7;file://host/tmp\u{7}b".utf8)),
        ("document", Array("a\u{1b}]6;file://host/tmp/a\u{7}b".utf8)),
        ("notification", Array("a\u{1b}]9;hi\u{7}\u{1b}]777;notify;a;b\u{7}b".utf8)),
        ("title with a check mark", Array("a\u{1b}]0;✓ done\u{7}b".utf8)),
        ("window", Array("a\u{1b}[8;10;10tb".utf8)),
        ("privacy message and string", Array("a\u{1b}^x\u{1b}\\\u{1b}Xy\u{1b}\\b".utf8)),
    ]

    func testWhatIsNotTextControlOrColorIsDropped() {
        for (name, bytes) in Self.hostile { XCTAssertEqual(pieces(bytes), text("ab"), name) }
    }

    func testEverySplitGivesTheSamePieces() {
        let ordinary = Array("é✓👩\u{200D}💻\u{1b}[1;31mred\u{1b}[0m\u{1b}(0q\u{1b}(B\u{1b}]4;1;rgb:ff/00/00\u{1b}\\\u{1b}[?2026h.\u{1b}[?2026l".utf8)
        for (name, bytes) in Self.hostile + [("ordinary", ordinary)] {
            let whole = pieces(bytes)
            var byByte = TerminalStreamFilter(columns: 20, rows: 5)
            XCTAssertEqual(pieces(bytes.map { Data([$0]) }, filter: &byByte), whole, "\(name), byte by byte")
            for cut in 1..<bytes.count {
                var filter = TerminalStreamFilter(columns: 20, rows: 5)
                XCTAssertEqual(
                    pieces([Data(bytes[..<cut]), Data(bytes[cut...])], filter: &filter), whole, "\(name), cut at \(cut)"
                )
            }
        }
    }

    func testAnUnfinishedSequenceHoldsLittleAndShowsNothing() {
        let endless: [(String, UInt8)] = [
            ("\u{1b}Pq", UInt8(ascii: "~")), ("\u{1b}_G", UInt8(ascii: "A")), ("\u{1b}]52;c;", UInt8(ascii: "A")),
            ("\u{1b}]4;", UInt8(ascii: "1")), ("\u{1b}]", UInt8(ascii: "0")), ("\u{1b}[", UInt8(ascii: "1")), ("\u{1b}", UInt8(ascii: " ")),
        ]
        for (introducer, filler) in endless {
            var filter = TerminalStreamFilter(columns: 20, rows: 5)
            XCTAssertEqual(filter.pieces(of: Data(introducer.utf8)), [], introducer)
            for _ in 0..<32 {
                XCTAssertEqual(filter.pieces(of: Data(repeating: filler, count: 64 * 1024)), [], introducer)
                XCTAssertLessThanOrEqual(filter.heldBytes, TerminalStreamFilter.maximumCommandBytes + 1, introducer)
            }
            // What ends it is not shown either, and text after that is.
            XCTAssertEqual(filter.pieces(of: Data("\u{18}ok".utf8)), text("ok"), introducer)
        }
    }

    func testControlSequencesGoThroughWhole() {
        for sequence in ["\u{1b}[1;38:2::1:2:3m", "\u{1b}7", "\u{1b}(0", "\u{1b}[?1049h", "\u{1b}[?25l", "\u{1b}M"] {
            XCTAssertEqual(pieces(Array(sequence.utf8)), text(sequence))
        }
        // A control character inside one acts at once.
        XCTAssertEqual(pieces(Array("\u{1b}[2\rC".utf8)), text("\r\u{1b}[2C"))
        XCTAssertEqual(pieces(Array("\u{1b}[1\u{1a}2".utf8)), text("2"))
    }

    func testSynchronizedUpdatesAreFollowedButNotPassedOn() {
        var filter = TerminalStreamFilter(columns: 20, rows: 5)
        XCTAssertEqual(filter.pieces(of: Data("\u{1b}[?2026h".utf8)), [])
        XCTAssertTrue(filter.isDrawing)
        XCTAssertEqual(
            filter.pieces(of: Data("\u{1b}[?25;2026;7l".utf8)),
            [.control(Array("\u{1b}[?25l".utf8)), .control(Array("\u{1b}[?7l".utf8))]
        )
        XCTAssertFalse(filter.isDrawing)
        // The Mac's terminal reads a colon only in colors and styles, and doesn't mind zeros.
        XCTAssertEqual(filter.pieces(of: Data("\u{1b}[?7:2026h".utf8)), [])
        XCTAssertFalse(filter.isDrawing)
        XCTAssertEqual(filter.pieces(of: Data("\u{1b}[?7;02026h".utf8)), [.control(Array("\u{1b}[?7h".utf8))])
        XCTAssertTrue(filter.isDrawing)
        _ = filter.pieces(of: Data("\u{1b}c".utf8))
        XCTAssertFalse(filter.isDrawing)
    }

    /// Whatever only the engine would run makes the phone show another command than the Mac.
    func testCommandsTheMacsTerminalIgnoresAreDropped() {
        let ignored = [
            "(4", "(K", "-A", ".A", "/A", "%G", "%@", "#3", "#5", "#6", " F",
            "[1;1;2;2;1;1;1$v", "[65;1;1;2;2$x", "[1;1;2;2$z", "[1;1;2;2${", "[4~", "[4$~", "[4\"~", "[4 S", "[4 k",
            "[>5L", "[?5M", "[=5P", "[>5S", "[?5@", "[>5X", "[>5b", "[>5A", "[4:2L", "[2;3L", "[4;5G", "[3K", "[4J", "[>2J",
            "[?1243h", "[?2500h", "[8h", "[2h", "[?1034h", "[?3h", "[0L", "[0M", "[0P", "[0S", "[0T", "[8;10;10t", "[c", "[6n",
            "[" + String(repeating: "1;", count: 24) + "31m",
        ]
        for sequence in ignored { XCTAssertEqual(pieces(Array("a\u{1b}\(sequence)b".utf8)), text("ab"), sequence) }
        for set in "()*+" {
            for code in "0AB" { XCTAssertEqual(pieces(Array("\u{1b}\(set)\(code)".utf8)), text("\u{1b}\(set)\(code)")) }
        }
        XCTAssertEqual(pieces(Array("\u{1b}[2'~\u{1b}[2'}".utf8)), text("\u{1b}[2'~\u{1b}[2'}"))
    }

    func testCountsStopAtTheSizeOfTheGrid() {
        for (final, limit) in [("L", 5), ("M", 5), ("S", 5), ("T", 5), ("@", 20), ("P", 20), ("X", 20)] {
            for count in ["9999", "65535", "99999999999999999999999"] {
                XCTAssertEqual(pieces(Array("\u{1b}[\(count)\(final)".utf8)), text("\u{1b}[\(limit)\(final)"), final)
            }
            XCTAssertEqual(pieces(Array("\u{1b}[3\(final)".utf8)), text("\u{1b}[3\(final)"), final)
        }
        // A screenful, and as far into the next line as the whole count would end.
        XCTAssertEqual(pieces(Array("x\u{1b}[9999b".utf8)), [.bytes([0x78]), .repeated([0x78], 119)])
    }

    /// The last character printed is what repeats, not the one the cursor has moved to.
    func testRepeatingTakesTheLastCharacterPrinted() {
        XCTAssertEqual(pieces(Array("✓\u{1b}[H\u{1b}[2b".utf8)).last, .repeated(Array("✓".utf8), 2))
        XCTAssertEqual(pieces(Array("\u{1b}[2b".utf8)), [])
        XCTAssertEqual(pieces(Array("x\u{1b}c\u{1b}[2b".utf8)).contains(.repeated([0x78], 2)), false)
    }

    func testColorsArriveWithTheirNumber() {
        XCTAssertEqual(pieces(Array("\u{1b}]4;1;#ff0000\u{7}".utf8)), [.color(4, Array("1;#ff0000".utf8))])
        XCTAssertEqual(pieces(Array("\u{1b}]104\u{1b}\\x".utf8)), [.color(104, []), .bytes([0x78])])
        XCTAssertEqual(pieces(Array("\u{1b}]13;#ff0000\u{7}\u{1b}]4\u{18}\u{1b}]x;1\u{7}".utf8)), [])
    }

    func testBrokenTextBecomesReplacementCharacters() {
        XCTAssertEqual(pieces([0x61, 0xc3, 0x62]), text("a\u{FFFD}b"))
        XCTAssertEqual(pieces([0x9b, 0x33, 0x31, 0x6d]), text("\u{FFFD}31m"), "not a control sequence outside one")
        XCTAssertEqual(pieces([0xe2, 0x9c, 0x1b, 0x5b, 0x6d]), text("\u{FFFD}\u{1b}[m"))
        XCTAssertEqual(pieces([0xc2, 0x9b, 0x41]), text("A"), "C1 controls have no picture")
    }

    func testJoinersAreMarkedAndCounted() {
        var filter = TerminalStreamFilter(columns: 20, rows: 5)
        XCTAssertEqual(
            filter.pieces(of: Data("e\u{301}x".utf8)), [.bytes([0x65]), .joiner([0xcc, 0x81]), .bytes([0x78])]
        )
        XCTAssertGreaterThan(filter.tableEntries, 0)
    }
}
