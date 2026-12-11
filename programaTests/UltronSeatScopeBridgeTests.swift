import XCTest
#if canImport(Programa_DEV)
@testable import Programa_DEV
#else
@testable import Programa
#endif

extension UltronSeatScopeTests {
    func testBrowseeRuntimeBridgeLeaseReleaseOnSeatScopeReap() {
        let seatId = "seat-bridge-\(UUID().uuidString)"
        let tabId = "tab-\(UUID().uuidString)"
        let bridge = BrowseeRuntimeBridge()

        bridge.recordLease(tabId: tabId, seatId: seatId)

        XCTAssertTrue(bridge.leasedTabs(forSeatId: seatId).contains(tabId))
        let scope = SeatScopeRegistry.shared.existingScope(forSeatId: seatId)
        XCTAssertNotNil(scope)
        XCTAssertEqual(scope?.activeResourceCountsByKind()[.browseeTabLease], 1)

        SeatScopeRegistry.shared.reap(seatId: seatId, reason: "test-bridge-reap")

        XCTAssertTrue(bridge.leasedTabs(forSeatId: seatId).isEmpty)
    }

    func testUltronSSEServerSeatSubscriptionDetachOnSeatScopeReap() {
        let seatId = "seat-sse-\(UUID().uuidString)"
        let server = UltronSSEServer()

        server.subscribe(seatId: seatId, scopeRegistry: .shared) { _ in }

        XCTAssertEqual(server.activeSeatSubscriptionCount(forSeatId: seatId), 1)

        SeatScopeRegistry.shared.reap(seatId: seatId, reason: "test-sse-reap")

        XCTAssertEqual(server.activeSeatSubscriptionCount(forSeatId: seatId), 0)
    }

    func testBrowseeRuntimeBridgeLateLeaseAfterReapDisposesImmediatelyAndReopenAllowsReacquisition() {
        let seatId = "seat-late-bridge-\(UUID().uuidString)"
        let tabId = "tab-\(UUID().uuidString)"
        let bridge = BrowseeRuntimeBridge()
        defer { SeatScopeRegistry.shared.reap(seatId: seatId, reason: "test-cleanup") }

        SeatScopeRegistry.shared.openScope(forSeatId: seatId)
        SeatScopeRegistry.shared.reap(seatId: seatId, reason: "seat.done")

        // Late lease arriving after teardown must immediately release and leave no zombie scope.
        bridge.recordLease(tabId: tabId, seatId: seatId)
        XCTAssertTrue(bridge.leasedTabs(forSeatId: seatId).isEmpty)
        XCTAssertNil(SeatScopeRegistry.shared.existingScope(forSeatId: seatId))

        // Reopening the seat for a new run allows clean reacquisition and subsequent reap.
        SeatScopeRegistry.shared.openScope(forSeatId: seatId)
        bridge.recordLease(tabId: tabId, seatId: seatId)
        XCTAssertTrue(bridge.leasedTabs(forSeatId: seatId).contains(tabId))
        SeatScopeRegistry.shared.reap(seatId: seatId, reason: "seat.done.2")
        XCTAssertTrue(bridge.leasedTabs(forSeatId: seatId).isEmpty)
    }

    func testUltronSSEServerReapInsideSubscriberCallbackDoesNotDeadlock() {
        let seatId = "seat-sse-reentrant-\(UUID().uuidString)"
        let registry = SeatScopeRegistry()
        let server = UltronSSEServer()
        let expectation = expectation(description: "re-entrant reap inside SSE callback completes")

        server.subscribe(seatId: seatId, scopeRegistry: registry) { _ in
            registry.reap(seatId: seatId, reason: "callback-reap")
            expectation.fulfill()
        }

        XCTAssertEqual(server.activeSeatSubscriptionCount(forSeatId: seatId), 1)
        server.broadcast(UltronEventEnvelope(source: "test", kind: .seatState, title: "done"))
        wait(for: [expectation], timeout: 2.0)
        XCTAssertEqual(server.activeSeatSubscriptionCount(forSeatId: seatId), 0)
    }
}
