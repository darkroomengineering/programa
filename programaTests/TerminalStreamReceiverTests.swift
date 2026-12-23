import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The phone's side: bytes reach the engine once, in order and without a gap, or the phone starts over.
final class TerminalStreamReceiverTests: XCTestCase {
    private let epoch = UUID()

    private func live(at offset: UInt64 = 100) -> TerminalStreamReceiver {
        var receiver = TerminalStreamReceiver()
        _ = receiver.apply(.hello(version: 1, epoch: epoch))
        _ = receiver.apply(.snapshot(offset: offset, columns: 80, rows: 24, seedBytes: 0))
        return receiver
    }

    private func bytes(_ range: Range<UInt8>) -> Data { Data(range) }

    func testSnapshotThenDataFeedsTheEngineAndMovesTheResumePoint() {
        var receiver = TerminalStreamReceiver()
        XCTAssertNil(receiver.resumePoint)
        XCTAssertEqual(receiver.apply(.hello(version: 1, epoch: epoch)), [])
        XCTAssertEqual(
            receiver.apply(.snapshot(offset: 100, columns: 80, rows: 24, seedBytes: 5)), [.reset(columns: 80, rows: 24)]
        )
        XCTAssertEqual(receiver.apply(.seed(bytes(0..<3))), [.feed(bytes(0..<3))])
        XCTAssertNil(receiver.resumePoint, "half a seed is not a screen")
        XCTAssertEqual(receiver.apply(.seed(bytes(3..<5))), [.feed(bytes(3..<5))])
        XCTAssertEqual(receiver.resumePoint, .init(epoch: epoch, offset: 100))
        XCTAssertEqual(receiver.apply(.data(offset: 100, bytes(0..<7))), [.feed(bytes(0..<7))])
        XCTAssertEqual(receiver.resumePoint, .init(epoch: epoch, offset: 107))
        XCTAssertEqual(receiver.apply(.heartbeat), [])
    }

    func testRepeatedBytesAreDroppedAndOverlapsTrimmed() {
        var receiver = live()
        _ = receiver.apply(.data(offset: 100, bytes(0..<10)))
        XCTAssertEqual(receiver.apply(.data(offset: 100, bytes(0..<10))), [])
        XCTAssertEqual(receiver.apply(.data(offset: 95, bytes(0..<4))), [])
        XCTAssertEqual(receiver.apply(.data(offset: 105, bytes(5..<15))), [.feed(bytes(10..<15))])
        XCTAssertEqual(receiver.resumePoint?.offset, 115)
    }

    func testAGapStartsOverWithoutAResumePoint() {
        var receiver = live()
        XCTAssertEqual(receiver.apply(.data(offset: 101, bytes(0..<1))), [.restart])
        XCTAssertNil(receiver.resumePoint)
    }

    func testResumeContinuesOnlyFromTheSamePoint() {
        for (named, offset, resumes) in [(epoch, UInt64(100), true), (epoch, 99, false), (UUID(), 100, false)] {
            var receiver = live()
            receiver.disconnected()
            XCTAssertEqual(receiver.resumePoint?.offset, 100)
            _ = receiver.apply(.hello(version: 1, epoch: named))
            XCTAssertEqual(receiver.apply(.resumed(offset: offset)), resumes ? [] : [.restart])
            XCTAssertEqual(receiver.resumePoint != nil, resumes)
        }
    }

    func testASeedCutOffByADisconnectIsNotResumed() {
        var receiver = TerminalStreamReceiver()
        _ = receiver.apply(.hello(version: 1, epoch: epoch))
        _ = receiver.apply(.snapshot(offset: 100, columns: 80, rows: 24, seedBytes: 5))
        _ = receiver.apply(.seed(bytes(0..<3)))
        receiver.disconnected()
        XCTAssertNil(receiver.resumePoint)
    }

    func testFramesOutOfPlaceStartOver() {
        var fresh = TerminalStreamReceiver()
        XCTAssertEqual(fresh.apply(.snapshot(offset: 0, columns: 80, rows: 24, seedBytes: 1)), [.restart], "no epoch")
        XCTAssertEqual(fresh.apply(.data(offset: 0, bytes(0..<1))), [.restart])
        XCTAssertEqual(fresh.apply(.resumed(offset: 0)), [.restart])
        XCTAssertEqual(fresh.apply(.seed(bytes(0..<1))), [.restart])

        var seeding = TerminalStreamReceiver()
        _ = seeding.apply(.hello(version: 1, epoch: epoch))
        _ = seeding.apply(.snapshot(offset: 0, columns: 80, rows: 24, seedBytes: 2))
        XCTAssertEqual(seeding.apply(.seed(bytes(0..<3))), [.restart], "longer than declared")

        var resumed = live()
        resumed.disconnected()
        XCTAssertEqual(resumed.apply(.data(offset: 100, bytes(0..<1))), [.restart], "data before the epoch is named")
    }

    func testAHoldForgetsTheScreenAndASnapshotFollows() {
        var receiver = live()
        XCTAssertEqual(receiver.apply(.hold(.resizing)), [.hold(.resizing)])
        XCTAssertNil(receiver.resumePoint)
        let next = UUID()
        _ = receiver.apply(.hello(version: 1, epoch: next))
        XCTAssertEqual(
            receiver.apply(.snapshot(offset: 7, columns: 90, rows: 30, seedBytes: 0)), [.reset(columns: 90, rows: 30)]
        )
        XCTAssertEqual(receiver.resumePoint, .init(epoch: next, offset: 7))
    }

    func testNothingFollowsAnEndUntilTheNextConnection() {
        var receiver = live()
        XCTAssertEqual(receiver.apply(.end(.closed)), [.end(.closed)])
        XCTAssertEqual(receiver.apply(.data(offset: 100, bytes(0..<1))), [])
        XCTAssertNil(receiver.resumePoint)
        receiver.disconnected()
        _ = receiver.apply(.hello(version: 1, epoch: epoch))
        XCTAssertEqual(
            receiver.apply(.snapshot(offset: 7, columns: 90, rows: 30, seedBytes: 0)), [.reset(columns: 90, rows: 30)]
        )
        var newer = TerminalStreamReceiver()
        XCTAssertEqual(newer.apply(.hello(version: 9, epoch: epoch)), [.end(.unavailable)])
    }
}
