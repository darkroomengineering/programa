import AppKit
import CoreGraphics
import Foundation
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class ScrollbackLandmarkTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    func testHostedOverlaysAppearOnDemandAndKeepTheRailAboveTheMarker() throws {
        _ = NSApplication.shared
        let terminal = TerminalSurface(tabId: UUID(), context: GHOSTTY_SURFACE_CONTEXT_SPLIT, configTemplate: nil)
        let host = terminal.hostedView
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        host.layoutSubtreeIfNeeded()
        let store = terminal.scrollbackLandmarks
        store.setViewing(true)
        store.updateScrollbar(total: 100, offset: 60, len: 40)
        XCTAssertFalse(host.subviews.contains { $0 is ScrollbackLandmarkRailView })
        XCTAssertFalse(host.subviews.contains { $0 is ScrollbackNewSinceOverlayView })

        store.record(kind: .userPrompt, row: 65, title: "Prompt")
        let rail = try XCTUnwrap(host.subviews.first { $0 is ScrollbackLandmarkRailView })
        XCTAssertFalse(rail.isHidden)
        XCTAssertGreaterThan(rail.frame.height, 0)
        XCTAssertFalse(host.subviews.contains { $0 is ScrollbackNewSinceOverlayView })

        store.setViewing(false)
        store.updateScrollbar(total: 150, offset: 110, len: 40)
        store.setViewing(true)
        let marker = try XCTUnwrap(host.subviews.first { $0 is ScrollbackNewSinceOverlayView })
        XCTAssertFalse(marker.isHidden)
        XCTAssertLessThan(try XCTUnwrap(host.subviews.firstIndex(of: marker)), try XCTUnwrap(host.subviews.firstIndex(of: rail)))
        store.noteUserInput()
        XCTAssertTrue(marker.isHidden)
        XCTAssertFalse(rail.isHidden)
        store.reset()
        XCTAssertTrue(rail.isHidden)
    }

    // MARK: - Kind classification

    func testLandmarkKindFailureAndAttentionClassification() {
        let nonFailures: [ScrollbackLandmarkKind] = [
            .userPrompt,
            .commandFinished(exitCode: 0, durationSeconds: 1.2),
            .commandFinished(exitCode: nil, durationSeconds: nil),
            .agentWorking,
            .agentWaitingForHuman,
            .agentDone,
            .newSince,
        ]
        for kind in nonFailures {
            XCTAssertFalse(kind.isFailure, "Expected \(kind) not to be a failure")
        }

        XCTAssertTrue(ScrollbackLandmarkKind.agentFailed.isFailure)
        XCTAssertTrue(ScrollbackLandmarkKind.commandFinished(exitCode: 1, durationSeconds: 0.4).isFailure)
        XCTAssertTrue(ScrollbackLandmarkKind.commandFinished(exitCode: -1, durationSeconds: nil).isFailure)

        XCTAssertTrue(ScrollbackLandmarkKind.agentWaitingForHuman.isAttention)
        XCTAssertTrue(ScrollbackLandmarkKind.agentFailed.isAttention)
        XCTAssertTrue(ScrollbackLandmarkKind.commandFinished(exitCode: 127, durationSeconds: 0.1).isAttention)

        XCTAssertFalse(ScrollbackLandmarkKind.userPrompt.isAttention)
        XCTAssertFalse(ScrollbackLandmarkKind.commandFinished(exitCode: 0, durationSeconds: 2.0).isAttention)
        XCTAssertFalse(ScrollbackLandmarkKind.commandFinished(exitCode: nil, durationSeconds: nil).isAttention)
        XCTAssertFalse(ScrollbackLandmarkKind.agentWorking.isAttention)
        XCTAssertFalse(ScrollbackLandmarkKind.agentDone.isAttention)
        XCTAssertFalse(ScrollbackLandmarkKind.newSince.isAttention)
    }

    // MARK: - Recording, deduplication, and ring buffer

    func testRecordOSC133CommandsPromptsAndAgentStates() {
        let store = ScrollbackLandmarkStore()
        var changeCount = 0
        store.onChange = { changeCount += 1 }

        // Default anchor row when totalRows == 0 is 0.
        store.record(kind: .userPrompt, title: "Prompt", now: baseDate)
        XCTAssertEqual(store.landmarks.last?.row, 0)

        // Default anchor row uses totalRows - 1 when scrollback is populated.
        store.updateScrollbar(total: 120, offset: 80, len: 40, now: baseDate.addingTimeInterval(1))
        store.record(
            kind: .commandFinished(exitCode: 0, durationSeconds: 1.5),
            title: "swift test",
            detail: "exit 0",
            now: baseDate.addingTimeInterval(2)
        )
        XCTAssertEqual(store.landmarks.last?.row, 119)
        XCTAssertEqual(store.landmarks.last?.kind.isFailure, false)

        store.record(
            kind: .commandFinished(exitCode: 2, durationSeconds: 0.3),
            row: 125,
            title: "cargo build",
            detail: "exit 2",
            now: baseDate.addingTimeInterval(3)
        )
        XCTAssertEqual(store.landmarks.last?.row, 125)
        XCTAssertEqual(store.landmarks.last?.kind.isFailure, true)
        XCTAssertEqual(store.landmarks.last?.kind.isAttention, true)

        store.record(kind: .agentWorking, row: 130, title: "Agent working", now: baseDate.addingTimeInterval(4))
        store.record(
            kind: .agentWaitingForHuman,
            row: 140,
            title: "Waiting for approval",
            detail: "Run migration?",
            now: baseDate.addingTimeInterval(5)
        )
        store.record(kind: .agentDone, row: 150, title: "Agent done", now: baseDate.addingTimeInterval(6))
        store.record(kind: .agentFailed, row: 160, title: "Agent failed", detail: "Timeout", now: baseDate.addingTimeInterval(7))

        XCTAssertEqual(store.landmarks.count, 7)
        XCTAssertEqual(
            store.landmarks.map(\.kind),
            [
                .userPrompt,
                .commandFinished(exitCode: 0, durationSeconds: 1.5),
                .commandFinished(exitCode: 2, durationSeconds: 0.3),
                .agentWorking,
                .agentWaitingForHuman,
                .agentDone,
                .agentFailed,
            ]
        )
        XCTAssertEqual(changeCount, 8) // 1 scrollbar update + 7 recorded landmarks
    }

    func testRecordRingBufferCapsAtMaxLandmarks() {
        let store = ScrollbackLandmarkStore()
        let totalToRecord = ScrollbackLandmarkStore.maxLandmarks + 35

        for idx in 0..<totalToRecord {
            store.record(
                kind: .userPrompt,
                row: UInt64(idx * 2),
                title: "Prompt \(idx)",
                now: baseDate.addingTimeInterval(TimeInterval(idx * 2))
            )
        }

        XCTAssertEqual(store.landmarks.count, ScrollbackLandmarkStore.maxLandmarks)
        XCTAssertEqual(store.landmarks.first?.title, "Prompt 35")
        XCTAssertEqual(store.landmarks.first?.row, 70)
        XCTAssertEqual(store.landmarks.last?.title, "Prompt \(totalToRecord - 1)")
    }

    func testRecordDeduplicatesSameKindAndRowWithinOneSecond() {
        let store = ScrollbackLandmarkStore()
        var changeCount = 0
        store.onChange = { changeCount += 1 }

        store.record(
            kind: .agentWorking,
            row: 42,
            title: "Working",
            detail: nil,
            now: baseDate
        )
        let originalID = store.landmarks[0].id
        XCTAssertEqual(changeCount, 1)

        // Exact duplicate within 1s: ignored, no onChange.
        store.record(
            kind: .agentWorking,
            row: 42,
            title: "Working",
            detail: nil,
            now: baseDate.addingTimeInterval(0.4)
        )
        XCTAssertEqual(store.landmarks.count, 1)
        XCTAssertEqual(changeCount, 1)

        // Richer title/detail within 1s: updates in place, preserves id, fires onChange.
        store.record(
            kind: .agentWorking,
            row: 42,
            title: "Working on tests",
            detail: "Running ScrollbackLandmarkTests",
            now: baseDate.addingTimeInterval(0.8)
        )
        XCTAssertEqual(store.landmarks.count, 1)
        XCTAssertEqual(store.landmarks[0].id, originalID)
        XCTAssertEqual(store.landmarks[0].title, "Working on tests")
        XCTAssertEqual(store.landmarks[0].detail, "Running ScrollbackLandmarkTests")
        XCTAssertEqual(changeCount, 2)

        // Shorter / poorer follow-up within 1s: does not overwrite richer metadata or fire onChange.
        store.record(
            kind: .agentWorking,
            row: 42,
            title: "Work",
            detail: nil,
            now: baseDate.addingTimeInterval(0.9)
        )
        XCTAssertEqual(store.landmarks.count, 1)
        XCTAssertEqual(store.landmarks[0].title, "Working on tests")
        XCTAssertEqual(store.landmarks[0].detail, "Running ScrollbackLandmarkTests")
        XCTAssertEqual(changeCount, 2)

        // Different kind on same row within 1s: NOT deduplicated.
        store.record(
            kind: .agentDone,
            row: 42,
            title: "Done",
            now: baseDate.addingTimeInterval(0.95)
        )
        XCTAssertEqual(store.landmarks.count, 2)
        XCTAssertEqual(changeCount, 3)

        // Same kind on same row at >= 1.0s apart: NOT deduplicated.
        store.record(
            kind: .agentDone,
            row: 42,
            title: "Done again",
            now: baseDate.addingTimeInterval(1.95)
        )
        XCTAssertEqual(store.landmarks.count, 3)
        XCTAssertEqual(changeCount, 4)
    }

    // MARK: - Catch-up state machine

    func testCatchUpLifecycleAwayGrowthReturnAndDismissOnInput() {
        let store = ScrollbackLandmarkStore()
        var changeCount = 0
        store.onChange = { changeCount += 1 }

        XCTAssertEqual(store.catchUpState, .caughtUp)
        XCTAssertNil(store.catchUpState.markerRow)
        XCTAssertNil(store.catchUpState.sinceDate)
        XCTAssertEqual(store.catchUpState.newRowCount, 0)
        XCTAssertFalse(store.catchUpState.isShowingMarker)
        XCTAssertFalse(store.hasAnyDisplayLandmarks)

        // Populate initial scrollback while viewing.
        store.updateScrollbar(total: 100, offset: 60, len: 40, now: baseDate)
        XCTAssertEqual(store.catchUpState, .caughtUp)
        XCTAssertEqual(changeCount, 1)

        // Redundant scrollbar update does not fire onChange.
        store.updateScrollbar(total: 100, offset: 60, len: 40, now: baseDate.addingTimeInterval(1))
        XCTAssertEqual(changeCount, 1)

        // Leave terminal -> .away with baselineRow = 100.
        let awayTime = baseDate.addingTimeInterval(10)
        store.setViewing(false, now: awayTime)
        XCTAssertFalse(store.isViewing)
        XCTAssertEqual(store.catchUpState, .away(awayAt: awayTime, baselineRow: 100, unreadRows: 0))
        XCTAssertFalse(store.catchUpState.isShowingMarker)
        XCTAssertEqual(changeCount, 2)

        // Redundant setViewing(false) does not fire onChange.
        store.setViewing(false, now: baseDate.addingTimeInterval(11))
        XCTAssertEqual(changeCount, 2)

        // Scrollback grows by 25 rows while away.
        store.updateScrollbar(total: 125, offset: 85, len: 40, now: baseDate.addingTimeInterval(15))
        XCTAssertEqual(store.catchUpState, .away(awayAt: awayTime, baselineRow: 100, unreadRows: 25))
        XCTAssertEqual(changeCount, 3)

        // noteUserInput() while .away is a no-op.
        store.noteUserInput()
        XCTAssertEqual(store.catchUpState, .away(awayAt: awayTime, baselineRow: 100, unreadRows: 25))
        XCTAssertEqual(changeCount, 3)

        // Return to terminal -> .showingMarker with exact markerRow and newRowCount.
        store.setViewing(true, now: baseDate.addingTimeInterval(20))
        XCTAssertTrue(store.isViewing)
        XCTAssertEqual(store.catchUpState, .showingMarker(since: awayTime, markerRow: 100, newRowCount: 25))
        XCTAssertEqual(store.catchUpState.markerRow, 100)
        XCTAssertEqual(store.catchUpState.sinceDate, awayTime)
        XCTAssertEqual(store.catchUpState.newRowCount, 25)
        XCTAssertTrue(store.catchUpState.isShowingMarker)
        XCTAssertTrue(store.hasAnyDisplayLandmarks)
        XCTAssertEqual(changeCount, 4)

        let synthetic = store.allDisplayLandmarks.first { $0.kind == .newSince }
        XCTAssertNotNil(synthetic)
        XCTAssertEqual(synthetic?.id, ScrollbackLandmarkStore.newSinceLandmarkID)
        XCTAssertEqual(synthetic?.row, 100)
        XCTAssertEqual(synthetic?.timestamp, awayTime)

        // Focus-away while .showingMarker preserves earlier markerRow and since date.
        store.setViewing(false, now: baseDate.addingTimeInterval(25))
        XCTAssertEqual(store.catchUpState, .showingMarker(since: awayTime, markerRow: 100, newRowCount: 25))
        XCTAssertEqual(changeCount, 5)

        // Additional output while marker is active updates newRowCount.
        store.updateScrollbar(total: 140, offset: 100, len: 40, now: baseDate.addingTimeInterval(30))
        XCTAssertEqual(store.catchUpState, .showingMarker(since: awayTime, markerRow: 100, newRowCount: 40))
        XCTAssertEqual(changeCount, 6)

        // Return again -> still showing the original markerRow with updated count.
        store.setViewing(true, now: baseDate.addingTimeInterval(35))
        XCTAssertEqual(store.catchUpState, .showingMarker(since: awayTime, markerRow: 100, newRowCount: 40))
        XCTAssertEqual(changeCount, 7)

        // User input dismisses the marker.
        store.noteUserInput()
        XCTAssertEqual(store.catchUpState, .caughtUp)
        XCTAssertFalse(store.catchUpState.isShowingMarker)
        XCTAssertFalse(store.hasAnyDisplayLandmarks)
        XCTAssertEqual(changeCount, 8)

        // Repeated user input when .caughtUp is a no-op (zero onChange).
        store.noteUserInput()
        store.noteUserInput()
        XCTAssertEqual(changeCount, 8)
    }

    func testReturningWithZeroNewRowsReturnsDirectlyToCaughtUp() {
        let store = ScrollbackLandmarkStore()
        store.updateScrollbar(total: 80, offset: 40, len: 40, now: baseDate)

        store.setViewing(false, now: baseDate.addingTimeInterval(5))
        XCTAssertEqual(
            store.catchUpState,
            .away(awayAt: baseDate.addingTimeInterval(5), baselineRow: 80, unreadRows: 0)
        )

        // Viewport scrolled without total growing -> still 0 unread rows.
        store.updateScrollbar(total: 80, offset: 20, len: 40, now: baseDate.addingTimeInterval(6))
        store.setViewing(true, now: baseDate.addingTimeInterval(10))

        XCTAssertEqual(store.catchUpState, .caughtUp)
        XCTAssertFalse(store.catchUpState.isShowingMarker)
        XCTAssertTrue(store.allDisplayLandmarks.isEmpty)
    }

    func testDismissCatchUpMarkerNoOpsWhenAlreadyCaughtUp() {
        let store = ScrollbackLandmarkStore()
        var changeCount = 0
        store.onChange = { changeCount += 1 }

        store.dismissCatchUpMarker()
        XCTAssertEqual(changeCount, 0)

        store.setViewing(false, now: baseDate)
        XCTAssertEqual(changeCount, 1)

        store.dismissCatchUpMarker()
        XCTAssertEqual(store.catchUpState, .caughtUp)
        XCTAssertEqual(changeCount, 2)

        store.dismissCatchUpMarker()
        XCTAssertEqual(changeCount, 2)
    }

    // MARK: - Scrollback clear / shrink

    func testScrollbackClearPrunesOutOfBoundsLandmarksAndStaleShowingMarker() {
        let store = ScrollbackLandmarkStore()
        store.updateScrollbar(total: 200, offset: 160, len: 40, now: baseDate)

        store.record(kind: .userPrompt, row: 10, title: "Early prompt", now: baseDate.addingTimeInterval(1))
        store.record(kind: .commandFinished(exitCode: 0, durationSeconds: 1), row: 50, title: "Mid cmd", now: baseDate.addingTimeInterval(2))
        store.record(kind: .agentFailed, row: 150, title: "Late failure", now: baseDate.addingTimeInterval(3))

        // Create a showing marker at row 200 after growing to 240.
        let awayTime = baseDate.addingTimeInterval(10)
        store.setViewing(false, now: awayTime)
        store.updateScrollbar(total: 240, offset: 200, len: 40, now: baseDate.addingTimeInterval(11))
        store.setViewing(true, now: baseDate.addingTimeInterval(12))
        XCTAssertEqual(store.catchUpState.markerRow, 200)

        // Simulate `clear`: scrollback shrinks from 240 down to 40 rows.
        store.updateScrollbar(total: 40, offset: 0, len: 40, now: baseDate.addingTimeInterval(20))

        // Only row 10 (< 40) survives; rows 50 and 150 are pruned, and markerRow 200 resets to .caughtUp.
        XCTAssertEqual(store.landmarks.map(\.row), [10])
        XCTAssertEqual(store.catchUpState, .caughtUp)
        XCTAssertFalse(store.catchUpState.isShowingMarker)
    }

    func testScrollbackClearResetsStaleAwayBaselineAndPreservesInBoundsMarker() {
        // Case 1: .away with out-of-bounds baseline re-anchors to .away at the new total
        // while still unviewed so output arriving after the clear still triggers "New since".
        let awayStore = ScrollbackLandmarkStore()
        awayStore.updateScrollbar(total: 150, offset: 110, len: 40, now: baseDate)
        awayStore.setViewing(false, now: baseDate.addingTimeInterval(1))
        awayStore.updateScrollbar(total: 180, offset: 140, len: 40, now: baseDate.addingTimeInterval(2))
        let clearTime = baseDate.addingTimeInterval(3)
        awayStore.updateScrollbar(total: 30, offset: 0, len: 30, now: clearTime)
        XCTAssertEqual(
            awayStore.catchUpState,
            .away(awayAt: clearTime, baselineRow: 30, unreadRows: 0)
        )
        // New output after the clear while still away produces a catch-up marker on return.
        awayStore.updateScrollbar(total: 55, offset: 25, len: 30, now: baseDate.addingTimeInterval(4))
        awayStore.setViewing(true, now: baseDate.addingTimeInterval(5))
        XCTAssertEqual(
            awayStore.catchUpState,
            .showingMarker(since: clearTime, markerRow: 30, newRowCount: 25)
        )

        // Case 2: .showingMarker whose markerRow remains in bounds survives with clamped newRowCount.
        let partialShrinkStore = ScrollbackLandmarkStore()
        partialShrinkStore.updateScrollbar(total: 50, offset: 10, len: 40, now: baseDate)
        let awayAt = baseDate.addingTimeInterval(1)
        partialShrinkStore.setViewing(false, now: awayAt)
        partialShrinkStore.updateScrollbar(total: 120, offset: 80, len: 40, now: baseDate.addingTimeInterval(2))
        partialShrinkStore.setViewing(true, now: baseDate.addingTimeInterval(3))
        XCTAssertEqual(partialShrinkStore.catchUpState, .showingMarker(since: awayAt, markerRow: 50, newRowCount: 70))

        // Shrink from 120 to 80 (still > markerRow 50).
        partialShrinkStore.updateScrollbar(total: 80, offset: 40, len: 40, now: baseDate.addingTimeInterval(4))
        XCTAssertEqual(partialShrinkStore.catchUpState, .showingMarker(since: awayAt, markerRow: 50, newRowCount: 30))

        // Case 3: Small shrink within 4 rows does not prune landmarks.
        let smallShrinkStore = ScrollbackLandmarkStore()
        smallShrinkStore.updateScrollbar(total: 100, offset: 60, len: 40, now: baseDate)
        smallShrinkStore.record(kind: .userPrompt, row: 99, title: "Bottom prompt", now: baseDate.addingTimeInterval(1))
        smallShrinkStore.updateScrollbar(total: 97, offset: 57, len: 40, now: baseDate.addingTimeInterval(2))
        XCTAssertEqual(smallShrinkStore.landmarks.count, 1)
    }

    // MARK: - Navigation, clamping, normalized positioning, and hover matching

    func testPreviousAndNextLandmarkNavigationIncludesNewSinceAndSameRowTieBreaking() {
        let navStore = ScrollbackLandmarkStore()
        navStore.updateScrollbar(total: 50, offset: 10, len: 40, now: baseDate)

        // Record landmarks deliberately out of row order plus two on row 30.
        navStore.record(kind: .userPrompt, row: 30, title: "Prompt at 30", now: baseDate.addingTimeInterval(2))
        navStore.record(kind: .agentWaitingForHuman, row: 30, title: "Blocked at 30", now: baseDate.addingTimeInterval(3))
        navStore.record(kind: .commandFinished(exitCode: 0, durationSeconds: 1), row: 10, title: "Cmd at 10", now: baseDate.addingTimeInterval(1))

        let awayAt = baseDate.addingTimeInterval(6)
        navStore.setViewing(false, now: awayAt)
        navStore.updateScrollbar(total: 100, offset: 60, len: 40, now: baseDate.addingTimeInterval(7))
        navStore.setViewing(true, now: baseDate.addingTimeInterval(8))
        navStore.record(kind: .agentDone, row: 80, title: "Done at 80", now: baseDate.addingTimeInterval(9))

        let display = navStore.allDisplayLandmarks
        XCTAssertEqual(display.map(\.row), [10, 30, 30, 50, 80])
        XCTAssertEqual(display[3].kind, .newSince)
        XCTAssertEqual(display[3].id, ScrollbackLandmarkStore.newSinceLandmarkID)

        // Previous navigation
        XCTAssertNil(navStore.previousLandmark(before: 0))
        XCTAssertNil(navStore.previousLandmark(before: 10))
        XCTAssertEqual(navStore.previousLandmark(before: 30)?.row, 10)
        // Multiple landmarks on row 30 -> returns the last one ("Blocked at 30").
        XCTAssertEqual(navStore.previousLandmark(before: 50)?.title, "Blocked at 30")
        // Jumping backwards from 80 hits .newSince at row 50.
        XCTAssertEqual(navStore.previousLandmark(before: 80)?.kind, .newSince)
        XCTAssertEqual(navStore.previousLandmark(before: 100)?.row, 80)

        // Next navigation
        XCTAssertEqual(navStore.nextLandmark(after: 0)?.row, 10)
        XCTAssertEqual(navStore.nextLandmark(after: 10)?.title, "Prompt at 30")
        // Jumping forwards from 30 hits .newSince at row 50.
        XCTAssertEqual(navStore.nextLandmark(after: 30)?.kind, .newSince)
        XCTAssertEqual(navStore.nextLandmark(after: 50)?.row, 80)
        XCTAssertNil(navStore.nextLandmark(after: 80))
    }

    func testTargetViewportTopRowClampingAndOverflowState() {
        let store = ScrollbackLandmarkStore()
        XCTAssertFalse(store.isOverflowing)
        XCTAssertEqual(store.targetViewportTopRow(for: 10), 0)

        // Non-overflowing scrollback (total == viewport)
        store.updateScrollbar(total: 40, offset: 0, len: 40, now: baseDate)
        XCTAssertFalse(store.isOverflowing)
        XCTAssertEqual(store.targetViewportTopRow(for: 25), 0)

        // Overflowing scrollback: total = 100, viewport = 30 -> maxViewportTopRow = 70
        store.updateScrollbar(total: 100, offset: 70, len: 30, now: baseDate.addingTimeInterval(1))
        XCTAssertTrue(store.isOverflowing)

        // Clamps below 0 safely without underflow
        XCTAssertEqual(store.targetViewportTopRow(for: 0, contextLinesAbove: 2), 0)
        XCTAssertEqual(store.targetViewportTopRow(for: 1, contextLinesAbove: 2), 0)
        XCTAssertEqual(store.targetViewportTopRow(for: 2, contextLinesAbove: 2), 0)

        // Standard middle row keeps contextLinesAbove lines above
        XCTAssertEqual(store.targetViewportTopRow(for: 50, contextLinesAbove: 2), 48)
        XCTAssertEqual(store.targetViewportTopRow(for: 50, contextLinesAbove: 5), 45)

        // Clamps above maxViewportTopRow (70)
        XCTAssertEqual(store.targetViewportTopRow(for: 72, contextLinesAbove: 2), 70)
        XCTAssertEqual(store.targetViewportTopRow(for: 99, contextLinesAbove: 2), 70)
    }

    func testNormalizedPositionAndNearestLandmarkHoverMatching() {
        let store = ScrollbackLandmarkStore()

        // Empty store edge cases
        XCTAssertEqual(store.normalizedPosition(for: 0), 0.0, accuracy: 0.0001)
        XCTAssertNil(store.nearestLandmark(toNormalizedY: 0.5))

        // totalRows = 101 -> span = 100, so row maps directly to row / 100.0
        store.updateScrollbar(total: 101, offset: 61, len: 40, now: baseDate)
        XCTAssertEqual(store.normalizedPosition(for: 0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(store.normalizedPosition(for: 50), 0.5, accuracy: 0.0001)
        XCTAssertEqual(store.normalizedPosition(for: 100), 1.0, accuracy: 0.0001)
        XCTAssertEqual(store.normalizedPosition(for: 150), 1.0, accuracy: 0.0001)

        store.record(kind: .userPrompt, row: 20, title: "Prompt 20", now: baseDate.addingTimeInterval(1))
        store.record(kind: .agentFailed, row: 50, title: "Failure 50", now: baseDate.addingTimeInterval(2))
        store.record(kind: .agentDone, row: 53, title: "Done 53", now: baseDate.addingTimeInterval(3))

        // Within default 0.04 maxDistance: 0.51 is closer to 0.50 (row 50) than 0.53 (row 53)
        XCTAssertEqual(store.nearestLandmark(toNormalizedY: 0.51)?.row, 50)
        // 0.525 is closer to 0.53 (row 53) than 0.50 (row 50)
        XCTAssertEqual(store.nearestLandmark(toNormalizedY: 0.525)?.row, 53)
        // Exact boundary distance (0.24 is 0.04 from 0.20)
        XCTAssertEqual(store.nearestLandmark(toNormalizedY: 0.24, maxDistance: 0.04)?.row, 20)
        // Beyond maxDistance -> nil
        XCTAssertNil(store.nearestLandmark(toNormalizedY: 0.35, maxDistance: 0.04))
        // NaN and negative maxDistance -> nil
        XCTAssertNil(store.nearestLandmark(toNormalizedY: .nan))
        XCTAssertNil(store.nearestLandmark(toNormalizedY: 0.5, maxDistance: -0.01))
    }

    func testNearestLandmarkPrefersHigherDisplayPriorityOnSharedRow() {
        let store = ScrollbackLandmarkStore()
        store.updateScrollbar(total: 101, offset: 61, len: 40, now: baseDate)

        // Prompt recorded first, then failure on the exact same row (50).
        store.record(kind: .userPrompt, row: 50, title: "Command started", now: baseDate.addingTimeInterval(1))
        store.record(kind: .agentFailed, row: 50, title: "Agent error", now: baseDate.addingTimeInterval(2))

        // Hit-testing row 50 must surface the higher-priority failure tick painted on top.
        XCTAssertEqual(store.nearestLandmark(toNormalizedY: 0.50)?.kind, .agentFailed)
    }

    func testLandmarkRecordedWhileAwayAtFixedCapacityStillTriggersCatchUpMarker() {
        let store = ScrollbackLandmarkStore()
        store.updateScrollbar(total: 1000, offset: 960, len: 40, now: baseDate)
        let awayAt = baseDate.addingTimeInterval(2)
        store.setViewing(false, now: awayAt)

        // Simulate scrollback already at fixed capacity (total does not grow),
        // while an agent finishes a turn.
        store.record(kind: .agentDone, title: "Agent finished", now: baseDate.addingTimeInterval(5))
        store.setViewing(true, now: baseDate.addingTimeInterval(6))

        XCTAssertEqual(
            store.catchUpState,
            .showingMarker(since: awayAt, markerRow: 999, newRowCount: 1)
        )
    }

    func testResetClearsLandmarksAndCatchUpState() {
        let store = ScrollbackLandmarkStore()
        var changeCount = 0
        store.onChange = { changeCount += 1 }

        // Reset on clean store is a no-op.
        store.reset()
        XCTAssertEqual(changeCount, 0)

        store.updateScrollbar(total: 100, offset: 60, len: 40, now: baseDate)
        store.record(kind: .userPrompt, row: 20, title: "Prompt", now: baseDate.addingTimeInterval(1))
        store.setViewing(false, now: baseDate.addingTimeInterval(2))
        store.updateScrollbar(total: 120, offset: 80, len: 40, now: baseDate.addingTimeInterval(3))
        store.setViewing(true, now: baseDate.addingTimeInterval(4))
        XCTAssertTrue(store.hasAnyDisplayLandmarks)

        let beforeResetChanges = changeCount
        store.reset()
        XCTAssertTrue(store.landmarks.isEmpty)
        XCTAssertEqual(store.catchUpState, .caughtUp)
        XCTAssertFalse(store.hasAnyDisplayLandmarks)
        XCTAssertEqual(changeCount, beforeResetChanges + 1)

        // Second reset is a no-op.
        store.reset()
        XCTAssertEqual(changeCount, beforeResetChanges + 1)
    }
}
