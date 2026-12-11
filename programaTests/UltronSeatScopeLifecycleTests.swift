import XCTest
#if canImport(Programa_DEV)
@testable import Programa_DEV
#else
@testable import Programa
#endif

extension UltronSeatScopeTests {
    private func makeTempDatabaseURL(_ label: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ultron-seat-scope-lifecycle-\(label)-\(UUID().uuidString).sqlite")
    }

    func testAutomaticReapingOnDone() {
        let lock = NSLock()
        var disposedUpsert = false
        var disposedNote = false
        let surfaceId = "surface-\(UUID().uuidString)"
        let tempURL = makeTempDatabaseURL("done")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        defer { SeatScopeRegistry.shared.reap(seatId: surfaceId, reason: "test-cleanup") }

        let scope = SeatScopeRegistry.shared.scope(forSeatId: surfaceId)
        scope.register(id: "res-done-upsert", kind: .custom) {
            lock.lock()
            disposedUpsert = true
            lock.unlock()
        }

        let store = UltronTaskQueueStore(databaseURL: tempURL)
        _ = store.upsertSeatState(surfaceId: surfaceId, seatName: surfaceId, state: .done)
        lock.lock()
        let afterUpsert = disposedUpsert
        lock.unlock()
        XCTAssertTrue(afterUpsert)
        XCTAssertTrue(scope.isClosed)

        let surfaceId2 = "surface-\(UUID().uuidString)"
        let scope2 = SeatScopeRegistry.shared.scope(forSeatId: surfaceId2)
        scope2.register(id: "res-done-note", kind: .custom) {
            lock.lock()
            disposedNote = true
            lock.unlock()
        }
        _ = store.noteSurfaceActivity(surfaceId: surfaceId2, state: .done)
        lock.lock()
        let afterNote = disposedNote
        lock.unlock()
        XCTAssertTrue(afterNote)
        XCTAssertTrue(scope2.isClosed)
    }

    func testAutomaticReapingOnFailed() {
        let lock = NSLock()
        var disposedUpsert = false
        var disposedNote = false
        let surfaceId = "surface-\(UUID().uuidString)"
        let tempURL = makeTempDatabaseURL("failed")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        defer { SeatScopeRegistry.shared.reap(seatId: surfaceId, reason: "test-cleanup") }

        let scope = SeatScopeRegistry.shared.scope(forSeatId: surfaceId)
        scope.register(id: "res-failed-upsert", kind: .custom) {
            lock.lock()
            disposedUpsert = true
            lock.unlock()
        }

        let store = UltronTaskQueueStore(databaseURL: tempURL)
        _ = store.upsertSeatState(surfaceId: surfaceId, seatName: surfaceId, state: .failed)
        lock.lock()
        let afterUpsert = disposedUpsert
        lock.unlock()
        XCTAssertTrue(afterUpsert)
        XCTAssertTrue(scope.isClosed)

        let surfaceId2 = "surface-\(UUID().uuidString)"
        let scope2 = SeatScopeRegistry.shared.scope(forSeatId: surfaceId2)
        scope2.register(id: "res-failed-note", kind: .custom) {
            lock.lock()
            disposedNote = true
            lock.unlock()
        }
        _ = store.noteSurfaceActivity(surfaceId: surfaceId2, state: .failed)
        lock.lock()
        let afterNote = disposedNote
        lock.unlock()
        XCTAssertTrue(afterNote)
        XCTAssertTrue(scope2.isClosed)
    }

    func testAbruptPanelAndWorkspaceCloseReaping() {
        let registry = SeatScopeRegistry()
        let panelId = UUID()
        let workspaceId = UUID()

        let panelScope = registry.scope(forSeatId: "seat-panel-\(UUID().uuidString)", panelId: panelId)
        let workspaceScope = registry.scope(forSeatId: "seat-workspace-\(UUID().uuidString)", workspaceId: workspaceId)

        let lock = NSLock()
        var panelDisposed = false
        var workspaceDisposed = false
        panelScope.register(id: "res-panel", kind: .custom) {
            lock.lock()
            panelDisposed = true
            lock.unlock()
        }
        workspaceScope.register(id: "res-workspace", kind: .custom) {
            lock.lock()
            workspaceDisposed = true
            lock.unlock()
        }

        let panelReaped = registry.reap(panelId: panelId, reason: "test-panel-close")
        XCTAssertEqual(panelReaped, 1)
        lock.lock()
        let panelDisposedAfter = panelDisposed
        lock.unlock()
        XCTAssertTrue(panelDisposedAfter)
        XCTAssertTrue(panelScope.isClosed)
        XCTAssertFalse(workspaceScope.isClosed)

        let workspaceReaped = registry.reap(workspaceId: workspaceId, reason: "test-workspace-close")
        XCTAssertEqual(workspaceReaped, 1)
        lock.lock()
        let workspaceDisposedAfter = workspaceDisposed
        lock.unlock()
        XCTAssertTrue(workspaceDisposedAfter)
        XCTAssertTrue(workspaceScope.isClosed)
    }

    func testUpsertSeatStateBindsSeatNameToPanelAndWorkspaceForCloseReaping() {
        let panelId = UUID()
        let workspaceId = UUID()
        let surfaceId = panelId.uuidString
        let logicalSeatName = "worker-seat-\(UUID().uuidString)"
        let tempURL = makeTempDatabaseURL("bind")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        defer {
            SeatScopeRegistry.shared.reap(seatId: surfaceId, reason: "test-cleanup")
            SeatScopeRegistry.shared.reap(seatId: logicalSeatName, reason: "test-cleanup")
        }

        let store = UltronTaskQueueStore(databaseURL: tempURL)
        _ = store.upsertSeatState(
            surfaceId: surfaceId,
            seatName: logicalSeatName,
            workspaceId: workspaceId.uuidString,
            state: .working
        )

        let lock = NSLock()
        var namedSeatDisposed = false
        let namedScope = SeatScopeRegistry.shared.scope(forSeatId: logicalSeatName)
        XCTAssertEqual(namedScope.panelId, panelId)
        XCTAssertEqual(namedScope.workspaceId, workspaceId)
        namedScope.register(id: "tab-lease", kind: .browseeTabLease) {
            lock.lock()
            namedSeatDisposed = true
            lock.unlock()
        }

        // Closing the owning panel must reap resources registered under logicalSeatName too.
        let reaped = SeatScopeRegistry.shared.reap(panelId: panelId, reason: "panel.closed")
        XCTAssertEqual(reaped, 1)
        lock.lock()
        let disposed = namedSeatDisposed
        lock.unlock()
        XCTAssertTrue(disposed)
        XCTAssertTrue(namedScope.isClosed)
    }
}
