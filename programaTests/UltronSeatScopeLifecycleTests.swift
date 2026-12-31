import SQLite3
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

    func testEnvelopeReplayPreservesCursorAndFirstPayloadAcrossRestart() {
        let url = makeTempDatabaseURL("envelope")
        defer { try? FileManager.default.removeItem(at: url) }
        let first = UltronEventEnvelope(id: "evt-a", source: "fixture", kind: .taskUpdate, title: "A")
        let second = UltronEventEnvelope(id: "evt-b", source: "fixture", kind: .taskUpdate, title: "B")
        do {
            let store = UltronTaskQueueStore(databaseURL: url)
            store.recordEnvelope(first)
            store.recordEnvelope(second)
            XCTAssertEqual(store.recentEnvelopes(), [first, second])
        }
        let reopened = UltronTaskQueueStore(databaseURL: url)
        reopened.onEnvelope = { _ in XCTFail("Replay notified again") }
        reopened.recordEnvelope(first)
        reopened.recordEnvelope(UltronEventEnvelope(id: first.id, source: first.source, kind: first.kind, title: "Changed"))
        XCTAssertEqual(reopened.recentEnvelopes(), [first, second])
        XCTAssertEqual(reopened.recentEnvelopes(afterId: first.id), [second])
        XCTAssertTrue(reopened.recentEnvelopes(afterId: second.id).isEmpty)
    }

    @MainActor
    func testTaskCreateReplayAfterLostReplyAndRestartPreservesUpdates() throws {
        let url = makeTempDatabaseURL("replay")
        defer { try? FileManager.default.removeItem(at: url) }
        let params: [String: Any] = [
            "create_event_id": "board:22:create", "title": "Review", "prompt": "Inspect the result",
            "links": ["issue": "one", "review": "two"],
        ]
        let completed: UltronTaskRecord
        let events: [UltronEventEnvelope]
        do {
            let store = UltronTaskQueueStore(databaseURL: url)
            // Drop the socket reply. Only the queue knows the generated ID.
            _ = TerminalController.shared.v2UltronTasksCreate(params: params, store: store)
            let task = try XCTUnwrap(store.listTasks().first)
            XCTAssertEqual(task.prompt, "Inspect the result")
            completed = try XCTUnwrap(store.transitionTask(id: task.id, to: .done, detail: "Verified"))
            events = store.recentEnvelopes()
            XCTAssertEqual(events.count, 2)
        }
        let reopened = UltronTaskQueueStore(databaseURL: url)
        reopened.onEnvelope = { _ in XCTFail("Replay emitted an event") }
        var retry = params
        retry["links"] = ["review": "two", "issue": "one"]
        guard case .ok(let result) = TerminalController.shared.v2UltronTasksCreate(params: retry, store: reopened),
              let task = (result as? [String: Any])?["task"] as? [String: Any] else {
            return XCTFail("Expected a task receipt")
        }
        XCTAssertEqual(task["id"] as? String, completed.id)
        XCTAssertEqual(task["state"] as? String, "done")
        XCTAssertEqual(reopened.listTasks(), [completed])
        XCTAssertEqual(reopened.recentEnvelopes(), events)
    }

    @MainActor
    func testTaskCreateRejectsConflictsAndInvalidKeys() throws {
        let url = makeTempDatabaseURL("conflict")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UltronTaskQueueStore(databaseURL: url)
        let params: [String: Any] = [
            "create_event_id": "evt", "id": "task", "title": "Review", "prompt": "Original", "source": "mesinyer",
        ]
        guard case .ok = TerminalController.shared.v2UltronTasksCreate(params: params, store: store) else {
            return XCTFail("Initial creation failed")
        }
        let task = try XCTUnwrap(store.getTask(id: "task"))
        store.onEnvelope = { _ in XCTFail("Conflict emitted an event") }
        let conflicts: [[String: Any]] = [
            ["prompt": "Changed"], ["id": "different"], ["create_event_id": "different"],
            ["links": ["issue": "other"]], ["state": "done"], ["source": "other"],
            ["unknown": "extra"], ["id": "task\0other"],
        ]
        var invalid = conflicts.map { params.merging($0) { _, new in new } }
        invalid.append(["title": "Replacement", "id": "task"])
        for key: Any in ["", " whitespace", "a\0b", String(repeating: "a", count: 129), 42, NSNull()] {
            invalid.append(["title": "Review", "create_event_id": key])
        }
        for input in invalid {
            guard case .err(code: "invalid_params", message: _, data: _) =
                    TerminalController.shared.v2UltronTasksCreate(params: input, store: store) else {
                return XCTFail("Expected an identity conflict or invalid key")
            }
        }
        XCTAssertNil(store.enqueueTask(id: task.id, title: "Replacement"))
        XCTAssertNil(store.transitionTask(id: "task\0other", to: .failed))
        XCTAssertNil(store.enqueueTask(id: "task\0other", title: "Replacement"))
        XCTAssertEqual(store.listTasks(), [task])
        XCTAssertEqual(store.recentEnvelopes().count, 1)
    }

    func testSocketCreationCannotReplaceAnUndecodableTask() throws {
        let url = makeTempDatabaseURL("future-state")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UltronTaskQueueStore(databaseURL: url)
        let original = try XCTUnwrap(store.enqueueTask(id: "future", title: "Original"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "UPDATE ultron_tasks SET state = 'unknown_state'", nil, nil, nil), SQLITE_OK)
        XCTAssertNil(store.getTask(id: original.id))
        for eventId in [nil, "event"] {
            XCTAssertThrowsError(try store.createTask(.init(id: original.id, title: "Replacement"), eventId: eventId)) {
                XCTAssertEqual($0 as? UltronTaskQueueStore.CreationError, .conflict)
            }
        }
        XCTAssertEqual(sqlite3_exec(db, "UPDATE ultron_tasks SET state = 'working'", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(store.getTask(id: original.id), original)
        XCTAssertEqual(store.recentEnvelopes().count, 1)
    }

    @MainActor
    func testOneShotSocketCreationAcceptsAnExistingProducerWithoutRetryOptions() throws {
        let url = makeTempDatabaseURL("one-shot")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UltronTaskQueueStore(databaseURL: url)
        let params = ["title": "Review", "source": "mesinyer", "prompt": "Original"]
        for _ in 0..<2 {
            guard case .ok = TerminalController.shared.v2UltronTasksCreate(params: params, store: store) else {
                return XCTFail("One-shot creation failed")
            }
        }
        XCTAssertEqual(Set(store.listTasks().map(\.id)).count, 2)
        XCTAssertEqual(store.recentEnvelopes().count, 2)
    }

    func testCreationCannotClaimExistingTaskOrStealItsEvent() throws {
        let url = makeTempDatabaseURL("existing")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UltronTaskQueueStore(databaseURL: url)
        let existing = try XCTUnwrap(store.enqueueTask(id: "existing", title: "Initial"))
        let request = UltronTaskQueueStore.Creation(id: existing.id, title: "Other")
        XCTAssertThrowsError(try store.createTask(request, eventId: "evt"))
        XCTAssertEqual(store.getTask(id: existing.id), existing)
        let accepted = try store.createTask(.init(title: "Other"), eventId: "evt")
        XCTAssertNotEqual(accepted.id, existing.id)
        let next = try store.createTask(.init(title: "Other"))
        XCTAssertNotEqual(accepted.id, next.id)
        XCTAssertEqual(store.listTasks().count, 3)
        XCTAssertEqual(store.recentEnvelopes().count, 3)
    }

    func testFailedEventWriteRollsBackTaskAndCreationReceipt() throws {
        let url = makeTempDatabaseURL("rollback")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UltronTaskQueueStore(databaseURL: url)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TRIGGER refuse_event BEFORE INSERT ON ultron_event_log
            BEGIN SELECT RAISE(ABORT, 'refuse event'); END;
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        store.onEnvelope = { _ in XCTFail("Rolled-back creation emitted an event") }
        let request = UltronTaskQueueStore.Creation(title: "Review")
        XCTAssertThrowsError(try store.createTask(request, eventId: "evt"))
        XCTAssertTrue(store.listTasks().isEmpty)
        XCTAssertTrue(store.recentEnvelopes().isEmpty)
        store.onEnvelope = nil
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER refuse_event", nil, nil, nil), SQLITE_OK)
        let task = try store.createTask(request, eventId: "evt")
        XCTAssertEqual(try store.createTask(request, eventId: "evt"), task)
        XCTAssertEqual(store.recentEnvelopes().count, 1)
    }

    func testTaskPagesPreserveTiesAndReachOlderMatchesAcrossSeats() {
        let url = makeTempDatabaseURL("pages")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UltronTaskQueueStore(databaseURL: url)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        // A two-task page probes 64 rows. Tie the two newest completed tasks.
        let dense = """
            WITH RECURSIVE tasks(n) AS (VALUES (1) UNION ALL SELECT n + 1 FROM tasks WHERE n < 65)
            INSERT INTO ultron_tasks (id, title, seat_name, state, created_at, updated_at)
            SELECT n, 'Review', CASE WHEN n % 2 = 0 THEN 'even' ELSE 'odd' END, 'done', n, min(n, 64)
            FROM tasks;
            """
        XCTAssertEqual(sqlite3_exec(db, dense, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(store.listTasks(state: .done, limit: 2).map(\.id), ["64", "65"])

        // Leave just one match among the newer tasks. The second result is beyond the probe.
        let sparse = """
            INSERT INTO ultron_tasks (id, title, state, created_at, updated_at)
            SELECT 'new-' || id, title, 'working', created_at + 100, updated_at + 100 FROM ultron_tasks;
            UPDATE ultron_tasks SET updated_at = 200 WHERE id = '65';
            """
        XCTAssertEqual(sqlite3_exec(db, sparse, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(store.listTasks(state: .done, limit: 2).map(\.id), ["65", "64"])
        XCTAssertEqual(store.listTasks(state: .done, seatName: "even", limit: 2).map(\.id), ["64", "62"])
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
