import XCTest
import Foundation

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The Mac's resume decision: resume from the phone's offset only when it names this journal's
/// epoch and the offset is still held; every other request starts from a snapshot. The hold row
/// of the table is decided before this function and is not one of its inputs.
final class TerminalStreamStartTests: XCTestCase {
    private let epoch = UUID()
    private let oldest: UInt64 = 1_000
    private let end: UInt64 = 5_000

    private func decide(_ resume: (epoch: UUID, offset: UInt64)?) -> TerminalStreamStart {
        TerminalStreamStart.decide(resume: resume, epoch: epoch, oldest: oldest, end: end)
    }

    func testNoResumePointGetsSnapshot() {
        XCTAssertEqual(decide(nil), .snapshot)
    }

    func testOtherEpochGetsSnapshotEvenInsideTheWindow() {
        XCTAssertEqual(decide((epoch: UUID(), offset: 2_000)), .snapshot)
    }

    func testSameEpochInsideTheWindowResumesFromItsOffset() {
        XCTAssertEqual(decide((epoch: epoch, offset: 2_000)), .resume(from: 2_000))
    }

    func testWindowBoundsAreInclusive() {
        XCTAssertEqual(decide((epoch: epoch, offset: oldest)), .resume(from: oldest))
        XCTAssertEqual(decide((epoch: epoch, offset: end)), .resume(from: end))
    }

    func testSameEpochBeforeOldestGetsSnapshot() {
        XCTAssertEqual(decide((epoch: epoch, offset: oldest - 1)), .snapshot)
    }

    func testSameEpochPastEndGetsSnapshot() {
        XCTAssertEqual(decide((epoch: epoch, offset: end + 1)), .snapshot)
    }

    func testEmptyJournalResumesOnlyAtZero() {
        let empty = UUID()
        XCTAssertEqual(
            TerminalStreamStart.decide(resume: (epoch: empty, offset: 0), epoch: empty, oldest: 0, end: 0),
            .resume(from: 0)
        )
        XCTAssertEqual(
            TerminalStreamStart.decide(resume: (epoch: empty, offset: 1), epoch: empty, oldest: 0, end: 0),
            .snapshot
        )
    }
}
