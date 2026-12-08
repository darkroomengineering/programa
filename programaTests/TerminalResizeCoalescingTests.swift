import XCTest
@testable import Programa_DEV

final class TerminalResizeCoalescingTests: XCTestCase {
    private func grid(widthPx: UInt32, heightPx: UInt32) -> TerminalResizeCoalescing.AppliedGrid {
        TerminalResizeCoalescing.AppliedGrid(
            columns: 80, rows: 24,
            widthPx: widthPx, heightPx: heightPx,
            cellWidthPx: 10, cellHeightPx: 20
        )
    }

    private func isSameGrid(
        from applied: TerminalResizeCoalescing.AppliedGrid,
        _ width: UInt32,
        _ height: UInt32
    ) -> Bool {
        TerminalResizeCoalescing.isSameGridPixelChange(from: applied, targetWidthPx: width, targetHeightPx: height)
    }

    func testPixelOnlyResizeWithinExistingGridIsSameGrid() {
        XCTAssertTrue(isSameGrid(from: grid(widthPx: 800, heightPx: 480), 805, 485))
    }

    func testGridChangeIsNotSameGrid() {
        XCTAssertFalse(isSameGrid(from: grid(widthPx: 800, heightPx: 480), 810, 485))
        XCTAssertFalse(isSameGrid(from: grid(widthPx: 800, heightPx: 480), 805, 500))
        XCTAssertFalse(isSameGrid(from: grid(widthPx: 800, heightPx: 480), 799, 480))
    }

    func testAmbiguousPaddingStaysConservative() {
        let applied = grid(widthPx: 805, heightPx: 485)
        XCTAssertTrue(isSameGrid(from: applied, 806, 486))
        XCTAssertFalse(isSameGrid(from: applied, 810, 485))
        XCTAssertFalse(isSameGrid(from: applied, 804, 485))
        XCTAssertFalse(isSameGrid(from: applied, 799, 485))
        XCTAssertFalse(isSameGrid(from: grid(widthPx: 808, heightPx: 488), 807, 487))
    }

    func testFullCellRemainderStaysConservative() {
        XCTAssertFalse(isSameGrid(from: grid(widthPx: 810, heightPx: 500), 819, 519))
        XCTAssertFalse(isSameGrid(from: grid(widthPx: 818, heightPx: 500), 820, 519))
        XCTAssertFalse(isSameGrid(from: grid(widthPx: 810, heightPx: 500), 820, 519))
    }

    func testUnknownGridOrCellSizeAlwaysApplies() {
        var applied = grid(widthPx: 800, heightPx: 480)
        applied.cellWidthPx = 0
        XCTAssertFalse(isSameGrid(from: applied, 805, 485))
        applied = grid(widthPx: 800, heightPx: 480)
        applied.columns = 0
        XCTAssertFalse(isSameGrid(from: applied, 805, 485))
    }

    func testCoalescingOnlyDuringInteractionAndNotWhenBypassed() {
        XCTAssertTrue(TerminalResizeCoalescing.shouldCoalescePixelOnlyResize(
            windowLiveResizeActive: true, interactiveGeometryResizeActive: false, bypass: false))
        XCTAssertTrue(TerminalResizeCoalescing.shouldCoalescePixelOnlyResize(
            windowLiveResizeActive: false, interactiveGeometryResizeActive: true, bypass: false))
        XCTAssertFalse(TerminalResizeCoalescing.shouldCoalescePixelOnlyResize(
            windowLiveResizeActive: false, interactiveGeometryResizeActive: false, bypass: false))
        XCTAssertFalse(TerminalResizeCoalescing.shouldCoalescePixelOnlyResize(
            windowLiveResizeActive: true, interactiveGeometryResizeActive: true, bypass: true))
    }
}
