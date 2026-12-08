import XCTest
@testable import Programa_DEV

final class TerminalScrollbackViewportTests: XCTestCase {
    private func scrollbar(total: UInt64, offset: UInt64, len: UInt64) -> GhosttyScrollbar {
        GhosttyScrollbar(total: total, offset: offset, len: len)
    }

    func testRowsBelowViewportCountsFromLiveBottom() {
        XCTAssertEqual(scrollbar(total: 100, offset: 76, len: 24).rowsBelowViewport, 0)
        XCTAssertEqual(scrollbar(total: 100, offset: 70, len: 24).rowsBelowViewport, 6)
        XCTAssertEqual(scrollbar(total: 100, offset: 0, len: 24).rowsBelowViewport, 76)
    }

    func testRowsBelowViewportClampsOutOfRangePackets() {
        XCTAssertEqual(scrollbar(total: 100, offset: 90, len: 24).rowsBelowViewport, 0)
        XCTAssertEqual(scrollbar(total: 10, offset: 0, len: 24).rowsBelowViewport, 0)
        XCTAssertTrue(scrollbar(total: 0, offset: 0, len: 0).isAtBottom)
    }

    func testPassiveBottomPacketDoesNotMoveReviewedViewport() {
        XCTAssertFalse(TerminalScrollbackViewport.shouldSynchronizeViewport(
            isReviewingScrollback: true, isExplicitScrollbarSync: false, scrollbarIsAtBottom: true))
    }

    func testNonBottomPacketMovesReviewedViewport() {
        XCTAssertTrue(TerminalScrollbackViewport.shouldSynchronizeViewport(
            isReviewingScrollback: true, isExplicitScrollbarSync: false, scrollbarIsAtBottom: false))
    }

    func testExplicitSyncAndFollowingAlwaysSynchronize() {
        XCTAssertTrue(TerminalScrollbackViewport.shouldSynchronizeViewport(
            isReviewingScrollback: true, isExplicitScrollbarSync: true, scrollbarIsAtBottom: true))
        XCTAssertTrue(TerminalScrollbackViewport.shouldSynchronizeViewport(
            isReviewingScrollback: false, isExplicitScrollbarSync: false, scrollbarIsAtBottom: true))
    }

    func testPreservedOriginClampsIntoDocumentAfterResize() {
        XCTAssertEqual(
            TerminalScrollbackViewport.clampedOriginY(300, documentHeight: 1000, viewportHeight: 400), 300)
        XCTAssertEqual(
            TerminalScrollbackViewport.clampedOriginY(900, documentHeight: 1000, viewportHeight: 400), 600)
        XCTAssertEqual(
            TerminalScrollbackViewport.clampedOriginY(-20, documentHeight: 1000, viewportHeight: 400), 0)
        XCTAssertEqual(
            TerminalScrollbackViewport.clampedOriginY(50, documentHeight: 300, viewportHeight: 400), 0)
    }

    func testDistanceFromBottomIsTheClipOriginOfANonFlippedView() {
        XCTAssertEqual(TerminalScrollbackViewport.distanceFromBottom(clipOriginY: 0), 0)
        XCTAssertEqual(TerminalScrollbackViewport.distanceFromBottom(clipOriginY: 240), 240)
        XCTAssertEqual(TerminalScrollbackViewport.distanceFromBottom(clipOriginY: -3), 0)
    }
}
