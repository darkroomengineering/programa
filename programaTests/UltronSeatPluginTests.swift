import XCTest
#if canImport(Programa_DEV)
@testable import Programa_DEV
#else
@testable import Programa
#endif

/// Records attach and event calls; every attach registers one watcher into the passed scope.
private final class RecordingSeatPlugin: SeatPlugin, @unchecked Sendable {
    let id: String
    private let lock = NSLock()
    private var _attachedSeats: [SeatPluginSeat] = []
    private var _events: [(seatId: String, envelopeId: String)] = []
    private var _disposedSeatIds: [String] = []

    init(id: String) {
        self.id = id
    }

    var attachedSeats: [SeatPluginSeat] { lock.withLock { _attachedSeats } }
    var events: [(seatId: String, envelopeId: String)] { lock.withLock { _events } }
    var disposedSeatIds: [String] { lock.withLock { _disposedSeatIds } }

    func onAttach(seat: SeatPluginSeat, scope: SeatScope) {
        lock.withLock { _attachedSeats.append(seat) }
        scope.registerWatcher(id: "\(id).watcher") { [weak self] in
            guard let self else { return }
            self.lock.withLock { self._disposedSeatIds.append(seat.seatId) }
        }
    }

    func onEvent(_ event: UltronEventEnvelope, seat: SeatPluginSeat, scope: SeatScope) {
        lock.withLock { _events.append((seat.seatId, event.id)) }
    }
}

private final class EnvelopeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _envelopes: [UltronEventEnvelope] = []
    var envelopes: [UltronEventEnvelope] { lock.withLock { _envelopes } }
    func append(_ envelope: UltronEventEnvelope) { lock.withLock { _envelopes.append(envelope) } }
}

private final class FetchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func increment() { lock.withLock { _count += 1 } }
}

final class UltronSeatPluginTests: XCTestCase {
    private var registry: SeatScopeRegistry!
    private var host: SeatPluginHost!

    override func setUp() {
        super.setUp()
        registry = SeatScopeRegistry()
        host = SeatPluginHost(registry: registry)
    }

    override func tearDown() {
        registry.reapAll(reason: "test-teardown")
        host = nil
        registry = nil
        super.tearDown()
    }

    private func seatId() -> String { "seat-\(UUID().uuidString)" }

    // MARK: - Attach

    func testPluginAttachesOncePerSeatRunWithSeatBinding() throws {
        let plugin = RecordingSeatPlugin(id: "recorder")
        XCTAssertTrue(host.load(plugin))
        XCTAssertFalse(host.load(RecordingSeatPlugin(id: "recorder")), "duplicate ids must be refused")

        let seat = seatId()
        let panelId = UUID()
        let workspaceId = UUID()
        registry.openScope(forSeatId: seat, panelId: panelId, workspaceId: workspaceId)

        let first = try XCTUnwrap(host.scope(forPluginId: "recorder", seatId: seat))
        let second = try XCTUnwrap(host.scope(forPluginId: "recorder", seatId: seat))

        XCTAssertTrue(first === second)
        XCTAssertEqual(plugin.attachedSeats, [SeatPluginSeat(seatId: seat, panelId: panelId, workspaceId: workspaceId)])
        XCTAssertEqual(first.activeResourceCountsByKind()[.watcher], 1)
        XCTAssertEqual(registry.existingScope(forSeatId: seat)?.activeResourceCountsByKind()[.plugin], 1)
        XCTAssertEqual(host.attachedSeatIds(forPluginId: "recorder"), [seat])
        XCTAssertNil(host.scope(forPluginId: "not-loaded", seatId: seat))
    }

    // MARK: - Event dispatch

    func testDispatchReachesHostSeatAndLiveTargetSeatOnly() {
        let plugin = RecordingSeatPlugin(id: "recorder")
        host.load(plugin)

        let untargeted = UltronEventEnvelope(source: "test", kind: .healthChange, title: "before start")
        host.dispatch(untargeted)
        XCTAssertTrue(plugin.events.isEmpty, "a stopped host delivers nothing")

        host.start()
        let seat = seatId()
        registry.openScope(forSeatId: seat)

        let global = UltronEventEnvelope(source: "test", kind: .healthChange, title: "global")
        let targeted = UltronEventEnvelope(source: "test", kind: .seatState, title: "seat", links: ["surfaceId": seat])
        let byName = UltronEventEnvelope(source: "test", kind: .seatState, title: "named", links: ["seatName": seat])
        let unknown = UltronEventEnvelope(source: "test", kind: .seatState, title: "unknown", links: ["surfaceId": seatId()])
        for envelope in [global, targeted, byName, unknown] {
            host.dispatch(envelope)
        }

        let delivered = plugin.events.map { "\($0.seatId)|\($0.envelopeId)" }
        let hostSeat = SeatPluginHost.hostSeatId
        XCTAssertEqual(delivered, [
            "\(hostSeat)|\(global.id)",
            "\(hostSeat)|\(targeted.id)", "\(seat)|\(targeted.id)",
            "\(hostSeat)|\(byName.id)", "\(seat)|\(byName.id)",
            "\(hostSeat)|\(unknown.id)",
        ])
        XCTAssertEqual(Set(plugin.attachedSeats.map(\.seatId)), [hostSeat, seat])
    }

    // MARK: - Teardown on unload

    func testUnloadReapsOnlyThatPluginsResourcesOnEverySeat() throws {
        let unloaded = RecordingSeatPlugin(id: "unloaded")
        let kept = RecordingSeatPlugin(id: "kept")
        host.load(unloaded)
        host.load(kept)

        let seatA = seatId()
        let seatB = seatId()
        for seat in [seatA, seatB] {
            registry.openScope(forSeatId: seat)
            XCTAssertNotNil(host.scope(forPluginId: "unloaded", seatId: seat))
            XCTAssertNotNil(host.scope(forPluginId: "kept", seatId: seat))
        }
        let seatScopeA = try XCTUnwrap(registry.existingScope(forSeatId: seatA))
        XCTAssertEqual(seatScopeA.activeResourceCountsByKind()[.plugin], 2)

        XCTAssertEqual(host.unload(pluginId: "unloaded"), 2)

        XCTAssertEqual(Set(unloaded.disposedSeatIds), [seatA, seatB])
        XCTAssertTrue(kept.disposedSeatIds.isEmpty)
        XCTAssertEqual(seatScopeA.activeResourceCountsByKind()[.plugin], 1)
        XCTAssertFalse(seatScopeA.isClosed, "unloading a plugin never closes the seat")
        XCTAssertEqual(host.loadedPluginIds, ["kept"])
        XCTAssertTrue(host.attachedSeatIds(forPluginId: "unloaded").isEmpty)
        XCTAssertEqual(host.unload(pluginId: "unloaded"), 0)
    }

    // MARK: - Teardown on seat close

    func testSeatCloseReapsPluginScopeAndReopenAttachesFresh() throws {
        let plugin = RecordingSeatPlugin(id: "recorder")
        host.load(plugin)
        let seat = seatId()
        registry.openScope(forSeatId: seat)

        let firstRun = try XCTUnwrap(host.scope(forPluginId: "recorder", seatId: seat))
        registry.reap(seatId: seat, reason: "seat.done")

        XCTAssertTrue(firstRun.isClosed)
        XCTAssertEqual(firstRun.closedReason, "seat.done")
        XCTAssertEqual(plugin.disposedSeatIds, [seat])
        XCTAssertTrue(host.attachedSeatIds(forPluginId: "recorder").isEmpty)

        registry.openScope(forSeatId: seat)
        let secondRun = try XCTUnwrap(host.scope(forPluginId: "recorder", seatId: seat))
        XCTAssertFalse(secondRun === firstRun)
        XCTAssertFalse(secondRun.isClosed)
        XCTAssertEqual(plugin.attachedSeats.count, 2)
    }

    func testLateScopeRequestAfterSeatCloseDisposesImmediately() throws {
        let plugin = RecordingSeatPlugin(id: "recorder")
        host.load(plugin)
        let seat = seatId()
        registry.openScope(forSeatId: seat)
        registry.reap(seatId: seat, reason: "seat.failed")

        let late = try XCTUnwrap(host.scope(forPluginId: "recorder", seatId: seat))
        XCTAssertTrue(late.isClosed)
        XCTAssertTrue(plugin.attachedSeats.isEmpty, "a closed seat is never attached")

        var disposed = false
        late.registerWatcher { disposed = true }
        XCTAssertTrue(disposed)
        XCTAssertNil(registry.existingScope(forSeatId: seat), "no zombie seat scope")
    }

    func testHostStopReapsHostSeatPluginResources() {
        let plugin = RecordingSeatPlugin(id: "recorder")
        host.load(plugin)
        host.start()
        host.dispatch(UltronEventEnvelope(source: "test", kind: .healthChange, title: "attach"))
        XCTAssertEqual(plugin.attachedSeats.map(\.seatId), [SeatPluginHost.hostSeatId])

        let seat = seatId()
        registry.openScope(forSeatId: seat)
        XCTAssertEqual(host.stop(), 1)
        XCTAssertEqual(plugin.disposedSeatIds, [SeatPluginHost.hostSeatId])

        // A stopped host delivers nothing, even to a seat that is still live.
        let eventsBefore = plugin.events.count
        host.dispatch(UltronEventEnvelope(source: "test", kind: .seatState, title: "late", links: ["surfaceId": seat]))
        XCTAssertEqual(plugin.events.count, eventsBefore)
        XCTAssertFalse(plugin.attachedSeats.map(\.seatId).contains(seat))
    }

    // MARK: - Built-in plugins

    func testBrowseePluginLeasesReleaseOnSeatCloseAndOnUnload() throws {
        let bridge = BrowseeRuntimeBridge()
        host.load(BrowseeTabLeaseSeatPlugin(bridge: bridge, host: host))

        let closedSeat = seatId()
        let unloadedSeat = seatId()
        registry.openScope(forSeatId: closedSeat)
        registry.openScope(forSeatId: unloadedSeat)
        bridge.recordLease(tabId: "tab-1", seatId: closedSeat)
        bridge.recordLease(tabId: "tab-2", seatId: unloadedSeat)

        let pluginScope = try XCTUnwrap(host.existingScope(forPluginId: BrowseeTabLeaseSeatPlugin.pluginId, seatId: closedSeat))
        XCTAssertEqual(pluginScope.activeResourceCountsByKind()[.browseeTabLease], 1)
        XCTAssertEqual(bridge.leasedTabs(forSeatId: closedSeat), ["tab-1"])

        registry.reap(seatId: closedSeat, reason: "seat.done")
        XCTAssertTrue(bridge.leasedTabs(forSeatId: closedSeat).isEmpty)
        XCTAssertEqual(bridge.leasedTabs(forSeatId: unloadedSeat), ["tab-2"])

        host.unload(pluginId: BrowseeTabLeaseSeatPlugin.pluginId)
        XCTAssertTrue(bridge.leasedTabs(forSeatId: unloadedSeat).isEmpty)
        XCTAssertFalse(try XCTUnwrap(registry.existingScope(forSeatId: unloadedSeat)).isClosed)
    }

    func testBackbonePluginCachesPerSeatRunAndDropsOnSeatClose() async {
        let counter = FetchCounter()
        let pack = BackboneContextPack(
            id: "pack", scope: "team", namespace: "ultron", title: "Pack", body: "body",
            tags: [], source: "test", author: "test", updatedAt: "2026-01-01T00:00:00Z", version: 1, links: []
        )
        let plugin = BackboneContextPackSeatPlugin(host: host) {
            counter.increment()
            return [pack]
        }
        host.load(plugin)
        let seat = seatId()
        registry.openScope(forSeatId: seat)

        let first = await plugin.contextPacks(forSeatId: seat)
        let second = await plugin.contextPacks(forSeatId: seat)
        XCTAssertEqual(first, [pack])
        XCTAssertEqual(second, [pack])
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(plugin.cachedRunCount, 1)

        registry.reap(seatId: seat, reason: "seat.done")
        XCTAssertEqual(plugin.cachedRunCount, 0)
        let afterClose = await plugin.contextPacks(forSeatId: seat)
        XCTAssertTrue(afterClose.isEmpty)
        XCTAssertEqual(counter.count, 1)
    }

    func testMesinyerPluginPersistsDispatchAndPublishesEachEnvelopeOnce() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ultron-seat-plugin-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let store = UltronTaskQueueStore(databaseURL: tempURL)
        let published = EnvelopeCollector()
        let plugin = MesinyerDispatchSeatPlugin(store: store) { published.append($0) }
        host.load(plugin)
        host.start()
        store.onEnvelope = { [host] in host?.dispatch($0) }

        let dispatched = try XCTUnwrap(plugin.dispatch(.init(
            title: "Triage thread",
            source: "mesinyer",
            body: "From Slack",
            links: ["slack": "https://example.invalid/thread"]
        )))
        XCTAssertEqual(store.listTasks().map(\.id), [dispatched.task.id])
        XCTAssertEqual(dispatched.envelope.source, "mesinyer")
        XCTAssertEqual(dispatched.envelope.kind, .taskUpdate)
        // enqueueTask records its own programa.ultron envelope before the dispatcher-sourced one.
        let afterDispatch = published.envelopes
        XCTAssertEqual(afterDispatch.map(\.source), [MesinyerDispatchSeatPlugin.defaultSource, "mesinyer"])
        XCTAssertEqual(afterDispatch.map(\.taskId), [dispatched.task.id, dispatched.task.id])
        XCTAssertEqual(afterDispatch.last?.id, dispatched.envelope.id)

        // A seat-targeted envelope reaches the plugin twice (host and seat) but publishes once.
        let seat = seatId()
        registry.openScope(forSeatId: seat)
        let seatEnvelope = UltronEventEnvelope(source: "test", kind: .seatState, title: "seat", links: ["surfaceId": seat])
        store.recordEnvelope(seatEnvelope)
        XCTAssertEqual(published.envelopes.map(\.id), afterDispatch.map(\.id) + [seatEnvelope.id])

        // Without the plugin loaded nothing is published.
        host.unload(pluginId: MesinyerDispatchSeatPlugin.pluginId)
        store.recordEnvelope(UltronEventEnvelope(source: "test", kind: .healthChange, title: "after unload"))
        XCTAssertEqual(published.envelopes.count, afterDispatch.count + 1)
    }
}
