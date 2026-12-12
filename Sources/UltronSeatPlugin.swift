import Foundation

/// The seat a plugin is attached to. The host seat (`SeatPluginHost.hostSeatId`) stands for
/// Programa itself: it lives as long as the socket listener and receives every envelope.
public struct SeatPluginSeat: Hashable, Sendable {
    public let seatId: String
    public let panelId: UUID?
    public let workspaceId: UUID?

    public var isHost: Bool { seatId == SeatPluginHost.hostSeatId }
}

/// An external integration that attaches to Ultron seats without touching Ultron internals.
///
/// The host gives each plugin its own `SeatScope` per seat. Everything the plugin creates for
/// that seat (hooks, timers, tasks, leases, caches) must be registered into that scope: the host
/// reaps it when the plugin is unloaded, and the seat's own scope reaps it when the seat closes.
/// Plugins carry no prompt or model loop; Programa stays the workspace and multiplexer.
public protocol SeatPlugin: AnyObject, Sendable {
    var id: String { get }
    /// Called once per seat run, on first use of the plugin on that seat.
    func onAttach(seat: SeatPluginSeat, scope: SeatScope)
    /// Called for every envelope delivered to `seat`. The host seat receives every envelope;
    /// an envelope whose `links` name a live seat (`surfaceId`, else `seatName`) also reaches it.
    func onEvent(_ event: UltronEventEnvelope, seat: SeatPluginSeat, scope: SeatScope)
}

public extension SeatPlugin {
    func onEvent(_ event: UltronEventEnvelope, seat: SeatPluginSeat, scope: SeatScope) {}
}

/// Loads `SeatPlugin`s and binds each one's per-seat scope into the seat's `SeatScope`.
public final class SeatPluginHost: @unchecked Sendable {
    public static let hostSeatId = "programa.host"
    public static let shared = SeatPluginHost()

    private struct AttachmentKey: Hashable {
        let pluginId: String
        let seatId: String
    }

    private struct Attachment {
        let scope: SeatScope
        let parent: SeatScope
        let token: SeatDisposableToken
    }

    private let registry: SeatScopeRegistry
    private let lock = NSLock()
    private var plugins: [String: SeatPlugin] = [:]
    private var loadOrder: [String] = []
    private var attachments: [AttachmentKey: Attachment] = [:]

    public init(registry: SeatScopeRegistry = .shared) {
        self.registry = registry
    }

    /// Opens the host seat. Idempotent; call again after `stop` to resume delivery.
    public func start() {
        registry.openScope(forSeatId: Self.hostSeatId)
    }

    /// Reaps the host seat, and with it every plugin resource attached there.
    @discardableResult
    public func stop(reason: String = "host.stopped") -> Int {
        registry.reap(seatId: Self.hostSeatId, reason: reason)
    }

    /// Loads `plugin`. Returns false when a plugin with the same id is already loaded.
    @discardableResult
    public func load(_ plugin: SeatPlugin) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard plugins[plugin.id] == nil else { return false }
        plugins[plugin.id] = plugin
        loadOrder.append(plugin.id)
        return true
    }

    /// Unloads the plugin and reaps every scope it holds on every seat. Returns the number of
    /// plugin resources disposed.
    @discardableResult
    public func unload(pluginId: String, reason: String = "plugin.unloaded") -> Int {
        lock.lock()
        guard plugins.removeValue(forKey: pluginId) != nil else {
            lock.unlock()
            return 0
        }
        loadOrder.removeAll { $0 == pluginId }
        let owned = attachments.filter { $0.key.pluginId == pluginId }
        for key in owned.keys {
            attachments.removeValue(forKey: key)
        }
        lock.unlock()

        var total = 0
        for attachment in owned.values {
            attachment.parent.unregister(attachment.token)
            total += attachment.scope.reap(reason: reason)
        }
        return total
    }

    public var loadedPluginIds: [String] {
        lock.lock()
        defer { lock.unlock() }
        return loadOrder
    }

    public func plugin(id: String) -> SeatPlugin? {
        lock.lock()
        defer { lock.unlock() }
        return plugins[id]
    }

    public func attachedSeatIds(forPluginId pluginId: String) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(attachments.filter { $0.key.pluginId == pluginId && !$0.value.scope.isClosed }.map(\.key.seatId))
    }

    /// Returns the plugin's scope on `seatId`, attaching the plugin on first use in this seat run.
    /// A seat that was already reaped yields a closed scope, so late registrations dispose at once.
    /// Returns nil when the plugin is not loaded.
    public func scope(forPluginId pluginId: String, seatId: String) -> SeatScope? {
        guard let plugin = plugin(id: pluginId) else { return nil }
        return scope(for: plugin, seatId: seatId)
    }

    /// `scope(forPluginId:seatId:)` bound to one plugin instance, so a plugin unloaded and
    /// replaced under the same id never receives the replacement's scope.
    private func scope(for plugin: SeatPlugin, seatId: String) -> SeatScope? {
        let pluginId = plugin.id
        let key = AttachmentKey(pluginId: pluginId, seatId: seatId)
        lock.lock()
        guard plugins[pluginId] === plugin else {
            lock.unlock()
            return nil
        }
        if let live = liveAttachmentLocked(key) {
            lock.unlock()
            return live.scope
        }
        lock.unlock()

        let parent = registry.scope(forSeatId: seatId)
        let child = SeatScope(seatId: "\(seatId)#\(pluginId)", panelId: parent.panelId, workspaceId: parent.workspaceId)
        // A unique id per attachment, so a losing racer's unregister never removes the winner's entry.
        let token = parent.register(id: "plugin:\(pluginId):\(UUID().uuidString)", kind: .plugin) { [weak self, weak parent] in
            self?.forget(key, child: child)
            child.reap(reason: parent?.closedReason ?? "seat.closed")
        }
        guard !child.isClosed else { return child }

        // Attach before publishing the attachment, so no event reaches a half-attached plugin.
        // If this attempt loses a race below, reaping `child` disposes what onAttach registered.
        plugin.onAttach(seat: seat(seatId: seatId, scope: child), scope: child)

        lock.lock()
        if plugins[pluginId] !== plugin {
            lock.unlock()
            parent.unregister(token)
            child.reap(reason: "plugin.unloaded")
            return child
        }
        if let winner = liveAttachmentLocked(key) {
            lock.unlock()
            parent.unregister(token)
            child.reap(reason: "attach.superseded")
            return winner.scope
        }
        // The seat closed after the token was registered; its cleanup already reaped `child`.
        if child.isClosed {
            lock.unlock()
            return child
        }
        attachments[key] = Attachment(scope: child, parent: parent, token: token)
        lock.unlock()
        return child
    }

    /// The plugin's scope on `seatId` if it is attached in the live seat run. Never attaches.
    public func existingScope(forPluginId pluginId: String, seatId: String) -> SeatScope? {
        lock.lock()
        defer { lock.unlock() }
        return liveAttachmentLocked(AttachmentKey(pluginId: pluginId, seatId: seatId))?.scope
    }

    /// Delivers `envelope` to every loaded plugin on the host seat and, when its links name a
    /// live seat, on that seat too. Seats are never opened here: an envelope for a seat that is
    /// unknown or already reaped reaches the host seat only. A stopped host delivers nothing.
    public func dispatch(_ envelope: UltronEventEnvelope) {
        lock.lock()
        let ordered = loadOrder.compactMap { plugins[$0] }
        lock.unlock()
        guard !ordered.isEmpty, isLive(seatId: Self.hostSeatId) else { return }

        var seatIds = [Self.hostSeatId]
        if let target = envelope.links["surfaceId"] ?? envelope.links["seatName"],
           target != Self.hostSeatId,
           isLive(seatId: target) {
            seatIds.append(target)
        }

        for seatId in seatIds {
            for plugin in ordered {
                guard let scope = scope(for: plugin, seatId: seatId), !scope.isClosed else { continue }
                plugin.onEvent(envelope, seat: seat(seatId: seatId, scope: scope), scope: scope)
            }
        }
    }

    // MARK: - Private

    private func isLive(seatId: String) -> Bool {
        guard let scope = registry.existingScope(forSeatId: seatId) else { return false }
        return !scope.isClosed
    }

    private func seat(seatId: String, scope: SeatScope) -> SeatPluginSeat {
        SeatPluginSeat(seatId: seatId, panelId: scope.panelId, workspaceId: scope.workspaceId)
    }

    /// The attachment for `key` if both it and the seat run it was made for are still live.
    private func liveAttachmentLocked(_ key: AttachmentKey) -> Attachment? {
        guard let attachment = attachments[key] else { return nil }
        if !attachment.scope.isClosed, registry.existingScope(forSeatId: key.seatId) === attachment.parent {
            return attachment
        }
        attachments.removeValue(forKey: key)
        return nil
    }

    private func forget(_ key: AttachmentKey, child: SeatScope) {
        lock.lock()
        defer { lock.unlock() }
        if attachments[key]?.scope === child {
            attachments.removeValue(forKey: key)
        }
    }
}
