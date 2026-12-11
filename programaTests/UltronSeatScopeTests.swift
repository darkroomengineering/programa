import XCTest
#if canImport(Programa_DEV)
@testable import Programa_DEV
#else
@testable import Programa
#endif

private struct UltronSeatScopeTestError: Error {}

final class UltronSeatScopeTests: XCTestCase {
    private func makeScope() -> SeatScope {
        SeatScope(seatId: "seat-\(UUID().uuidString)")
    }

    // MARK: - LIFO order across all 6 SeatResourceKind cases

    func testLIFODisposalOrderAcrossAllKinds() {
        let scope = makeScope()
        let kinds: [SeatResourceKind] = [.browseeTabLease, .worktree, .portForward, .watcher, .subscription, .custom]
        var order: [Int] = []
        let lock = NSLock()
        for (index, kind) in kinds.enumerated() {
            let n = index + 1
            scope.register(id: "res-\(n)", kind: kind) {
                lock.lock()
                order.append(n)
                lock.unlock()
            }
        }
        let count = scope.reap(reason: "test-lifo")
        XCTAssertEqual(count, 6)
        XCTAssertEqual(order, [6, 5, 4, 3, 2, 1])
    }

    // MARK: - Idempotency (repeated + concurrent reap)

    func testReapIsIdempotentRepeatedAndConcurrent() {
        // Sequential repeated reaps
        let scope = makeScope()
        var executed: [String] = []
        let lock = NSLock()
        for i in 1...4 {
            scope.register(id: "res-\(i)", kind: .custom) {
                lock.lock()
                executed.append("res-\(i)")
                lock.unlock()
            }
        }
        let first = scope.reap(reason: "first")
        XCTAssertEqual(first, 4)
        let second = scope.reap(reason: "second")
        XCTAssertEqual(second, 0)
        let third = scope.reap(reason: "third")
        XCTAssertEqual(third, 0)
        XCTAssertEqual(executed.count, 4)
        XCTAssertEqual(Set(executed).count, 4)

        // Concurrent reaps: each disposable executes exactly once
        let scope2 = makeScope()
        var executed2: [String] = []
        let lock2 = NSLock()
        for i in 1...6 {
            scope2.register(id: "c-\(i)", kind: .custom) {
                lock2.lock()
                executed2.append("c-\(i)")
                lock2.unlock()
            }
        }
        var reapResults: [Int] = []
        let resultsLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let r = scope2.reap(reason: "race")
            resultsLock.lock()
            reapResults.append(r)
            resultsLock.unlock()
        }
        XCTAssertEqual(reapResults.reduce(0, +), 6)
        XCTAssertEqual(executed2.count, 6)
        XCTAssertEqual(Set(executed2).count, 6)
    }

    // MARK: - Post-close registration guard

    func testRegisterAfterCloseExecutesCleanupImmediately() {
        let scope = makeScope()
        scope.register(id: "a", kind: .custom) { }
        let reaped = scope.reap(reason: "close")
        XCTAssertEqual(reaped, 1)
        XCTAssertTrue(scope.isClosed)

        var ran = false
        let token = scope.register(id: "late", kind: .custom) {
            ran = true
        }
        XCTAssertTrue(ran)
        XCTAssertEqual(token.id, "late")
        XCTAssertEqual(token.kind, .custom)
        XCTAssertEqual(scope.activeResourceCount, 0)
    }

    // MARK: - Error isolation

    func testReapIsolatesErrorsAndContinuesLIFO() {
        let scope = makeScope()
        var order: [Int] = []
        let lock = NSLock()
        for i in 1...3 {
            scope.register(id: "e-\(i)", kind: .custom) {
                lock.lock()
                order.append(i)
                lock.unlock()
                if i == 2 { throw UltronSeatScopeTestError() }
            }
        }
        let count = scope.reap(reason: "test-errors")
        XCTAssertEqual(count, 3)
        XCTAssertEqual(order, [3, 2, 1])
        XCTAssertEqual(scope.activeResourceCount, 0)
    }

    // MARK: - Token scoping & post-reap zombie guard

    func testDifferentResourceKindsWithSameIDDoNotClobberEachOther() {
        let scope = makeScope()
        let lock = NSLock()
        var disposed: [SeatResourceKind] = []

        let watcherToken = scope.registerWatcher(id: "shared-id") {
            lock.lock()
            disposed.append(.watcher)
            lock.unlock()
        }
        let portToken = scope.registerPortForward(id: "shared-id") {
            lock.lock()
            disposed.append(.portForward)
            lock.unlock()
        }

        XCTAssertNotEqual(watcherToken, portToken)
        XCTAssertEqual(scope.activeResourceCount, 2)
        XCTAssertTrue(scope.unregister(watcherToken))
        XCTAssertEqual(scope.activeResourceCount, 1)

        let reaped = scope.reap(reason: "test-kind-isolation")
        XCTAssertEqual(reaped, 1)
        lock.lock()
        let result = disposed
        lock.unlock()
        XCTAssertEqual(result, [.portForward])
    }

    func testLateRegistrationAfterRegistryReapDisposesImmediatelyUntilExplicitReopen() {
        let registry = SeatScopeRegistry()
        let seatId = "seat-late-\(UUID().uuidString)"

        let firstScope = registry.openScope(forSeatId: seatId)
        firstScope.register(id: "r1", kind: .custom) {}
        XCTAssertEqual(registry.reap(seatId: seatId, reason: "seat.done"), 1)
        XCTAssertTrue(registry.isReaped(seatId: seatId))
        XCTAssertNil(registry.existingScope(forSeatId: seatId))

        // Late registration after reap must dispose immediately and leave no zombie scope.
        var lateDisposed = false
        let lateScope = registry.scope(forSeatId: seatId)
        XCTAssertTrue(lateScope.isClosed)
        lateScope.register(id: "late", kind: .browseeTabLease) {
            lateDisposed = true
        }
        XCTAssertTrue(lateDisposed)
        XCTAssertNil(registry.existingScope(forSeatId: seatId))

        // Explicit reopen starts a fresh live run for the same seatId.
        let reopened = registry.openScope(forSeatId: seatId)
        XCTAssertFalse(reopened.isClosed)
        XCTAssertFalse(registry.isReaped(seatId: seatId))
        var nextRunDisposed = false
        reopened.register(id: "r2", kind: .custom) {
            nextRunDisposed = true
        }
        XCTAssertFalse(nextRunDisposed)
        XCTAssertEqual(registry.reap(seatId: seatId, reason: "seat.done.2"), 1)
        XCTAssertTrue(nextRunDisposed)
    }
}
