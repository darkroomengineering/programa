import XCTest
@testable import Bonsplit

@MainActor
final class DragSessionTests: XCTestCase {
    private func makeController() -> (SplitViewController, TabItem, PaneID) {
        let tab = TabItem(title: "One")
        let pane = PaneState(tabs: [tab])
        return (SplitViewController(rootNode: .pane(pane)), tab, pane.id)
    }

    func testNoDragSessionUntilADragBegins() {
        let (controller, _, _) = makeController()
        XCTAssertNil(controller.dragSession)
    }

    func testBeginDragRecordsTabAndSourcePane() {
        let (controller, tab, paneId) = makeController()
        let session = controller.beginDrag(tab: tab, sourcePaneId: paneId)
        XCTAssertEqual(controller.dragSession, session)
        XCTAssertEqual(session.tab.id, tab.id)
        XCTAssertEqual(session.sourcePaneId, paneId)
    }

    func testEachDragGetsANewerGeneration() {
        let (controller, tab, paneId) = makeController()
        let first = controller.beginDrag(tab: tab, sourcePaneId: paneId)
        controller.endDrag()
        let second = controller.beginDrag(tab: tab, sourcePaneId: paneId)
        XCTAssertGreaterThan(second.generation, first.generation)
    }

    func testEndDragClearsTheWholeSession() {
        let (controller, tab, paneId) = makeController()
        controller.beginDrag(tab: tab, sourcePaneId: paneId)
        controller.endDrag()
        XCTAssertNil(controller.dragSession)
    }

    func testCancelForCurrentGenerationClearsTheSession() {
        let (controller, tab, paneId) = makeController()
        let session = controller.beginDrag(tab: tab, sourcePaneId: paneId)
        XCTAssertTrue(controller.endDrag(generation: session.generation))
        XCTAssertNil(controller.dragSession)
    }

    func testStaleGenerationCannotCancelANewerDragOfTheSameTab() {
        let (controller, tab, paneId) = makeController()
        let stale = controller.beginDrag(tab: tab, sourcePaneId: paneId)
        let current = controller.beginDrag(tab: tab, sourcePaneId: paneId)
        XCTAssertFalse(controller.endDrag(generation: stale.generation))
        XCTAssertEqual(controller.dragSession, current)
    }

    func testStaleGenerationAfterDropReportsNothingToCancel() {
        let (controller, tab, paneId) = makeController()
        let session = controller.beginDrag(tab: tab, sourcePaneId: paneId)
        controller.endDrag()
        XCTAssertFalse(controller.endDrag(generation: session.generation))
        XCTAssertNil(controller.dragSession)
    }

    func testDragEndForAnotherTabLeavesTheSessionAlone() {
        let (controller, tab, paneId) = makeController()
        let session = controller.beginDrag(tab: tab, sourcePaneId: paneId)
        XCTAssertFalse(controller.endDrag(tabId: UUID()))
        XCTAssertEqual(controller.dragSession, session)
        XCTAssertTrue(controller.endDrag(tabId: tab.id))
        XCTAssertNil(controller.dragSession)
    }
}
