import Foundation

// The built-in external bridges, each as a `SeatPlugin`. Ultron core only knows the host.

extension SeatPluginHost {
    /// Opens the host seat and loads the built-in bridges. Idempotent.
    func startWithBuiltInPlugins() {
        start()
        load(BrowseeTabLeaseSeatPlugin(host: self))
        load(BackboneContextPackSeatPlugin(host: self))
        load(MesinyerDispatchSeatPlugin())
    }
}

// MARK: - Browsee tab leases

/// Puts Browsee tab leases in the plugin's seat scope: closing the seat or unloading the plugin
/// releases every lease the seat holds.
final class BrowseeTabLeaseSeatPlugin: SeatPlugin {
    static let pluginId = "browsee"
    let id = BrowseeTabLeaseSeatPlugin.pluginId
    let bridge: BrowseeRuntimeBridge

    init(bridge: BrowseeRuntimeBridge = .shared, host: SeatPluginHost) {
        self.bridge = bridge
        let pluginId = Self.pluginId
        // Once the plugin is unloaded, leases fall back to the seat's own scope.
        bridge.scopeResolver = SeatScopeResolver(
            scope: { [weak host] seatId in
                host?.scope(forPluginId: pluginId, seatId: seatId) ?? SeatScopeResolver.seatRegistry.scope(seatId)
            },
            existingScope: { [weak host] seatId in
                host?.existingScope(forPluginId: pluginId, seatId: seatId)
                    ?? SeatScopeResolver.seatRegistry.existingScope(seatId)
            }
        )
    }

    func onAttach(seat: SeatPluginSeat, scope: SeatScope) {}
}

// MARK: - Backbone context packs

/// Fetches Shared Brain context packs once per seat run and keeps them in the plugin's seat
/// scope: closing the seat or unloading the plugin cancels an in-flight fetch and drops the cache.
final class BackboneContextPackSeatPlugin: SeatPlugin, @unchecked Sendable {
    static let pluginId = "backbone"
    let id = BackboneContextPackSeatPlugin.pluginId

    private weak var host: SeatPluginHost?
    private let fetch: @Sendable () async -> [BackboneContextPack]
    private let lock = NSLock()
    private var fetches: [String: Task<[BackboneContextPack], Never>] = [:]

    init(
        host: SeatPluginHost,
        fetch: @escaping @Sendable () async -> [BackboneContextPack] = {
            await BackboneContextPackBridge.shared.fetchContextPacks()
        }
    ) {
        self.host = host
        self.fetch = fetch
    }

    func onAttach(seat: SeatPluginSeat, scope: SeatScope) {
        let seatId = seat.seatId
        scope.register(id: "backbone.context-packs", kind: .custom) { [weak self] in
            self?.drop(seatId: seatId)
        }
    }

    /// The seat's context packs, fetched on first request in the seat run. Empty for a closed seat.
    func contextPacks(forSeatId seatId: String) async -> [BackboneContextPack] {
        guard let scope = host?.scope(forPluginId: id, seatId: seatId), !scope.isClosed else { return [] }
        let task: Task<[BackboneContextPack], Never> = lock.withLock {
            if let existing = fetches[seatId] { return existing }
            let fetch = self.fetch
            let created = Task { await fetch() }
            fetches[seatId] = created
            return created
        }
        // The seat may have closed between the check and the insert; never leave a cache behind it.
        if scope.isClosed { drop(seatId: seatId) }
        let packs = await task.value
        return task.isCancelled ? [] : packs
    }

    var cachedSeatIds: Set<String> {
        lock.withLock { Set(fetches.keys) }
    }

    private func drop(seatId: String) {
        let task = lock.withLock { fetches.removeValue(forKey: seatId) }
        task?.cancel()
    }
}

// MARK: - Mesinyer dispatch and event envelopes

/// Takes tasks dispatched by Mesinyer and other external dispatchers, and fans every Ultron
/// event envelope out to socket and SSE subscribers from the host seat.
final class MesinyerDispatchSeatPlugin: SeatPlugin {
    static let pluginId = "mesinyer"
    static let defaultSource = "programa.ultron"
    let id = MesinyerDispatchSeatPlugin.pluginId

    struct Request {
        var id: String = UUID().uuidString
        var title: String
        var source: String?
        var body: String?
        var repository: String?
        var provider: String?
        var seatName: String?
        var links: [String: String] = [:]
    }

    private let store: UltronTaskQueueStore
    private let publish: @Sendable (UltronEventEnvelope) -> Void

    init(
        store: UltronTaskQueueStore = .shared,
        publish: @escaping @Sendable (UltronEventEnvelope) -> Void = { SocketEventBroadcaster.shared.publishEnvelope($0) }
    ) {
        self.store = store
        self.publish = publish
    }

    func onAttach(seat: SeatPluginSeat, scope: SeatScope) {}

    func onEvent(_ event: UltronEventEnvelope, seat: SeatPluginSeat, scope: SeatScope) {
        // The host seat sees every envelope; publishing from seat deliveries too would duplicate it.
        guard seat.isHost else { return }
        publish(event)
    }

    /// Persists a dispatched task and records its envelope. Nil when the task cannot be stored.
    func dispatch(_ request: Request) -> (task: UltronTaskRecord, envelope: UltronEventEnvelope)? {
        let body = UltronEventEnvelope.sanitizeMetadataBody(request.body, maxBytes: 512)
        guard let record = store.enqueueTask(
            id: request.id,
            title: request.title,
            repository: request.repository,
            prompt: request.body,
            provider: request.provider,
            seatName: request.seatName,
            initialState: .working,
            statusDetail: body,
            links: request.links
        ) else {
            return nil
        }
        let source = request.source.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultSource
        let envelope = UltronEventEnvelope(
            source: source,
            kind: .taskUpdate,
            taskId: record.id,
            status: record.state.rawValue,
            title: record.title,
            body: body,
            links: record.links
        )
        store.recordEnvelope(envelope)
        return (record, envelope)
    }
}
