import Foundation

public enum SeatResourceKind: String, Codable, Sendable, CaseIterable {
    case browseeTabLease = "browseeTabLease"
    case worktree = "worktree"
    case portForward = "portForward"
    case watcher = "watcher"
    case subscription = "subscription"
    case custom = "custom"
    /// A `SeatPlugin`'s own scope on this seat; reaping it disposes everything the plugin made.
    case plugin = "plugin"
}

public protocol SeatDisposable: Sendable {
    var id: String { get }
    var kind: SeatResourceKind { get }
    func dispose() throws
}

public struct SeatDisposableToken: Hashable, Sendable {
    public let id: String
    public let kind: SeatResourceKind

    public init(id: String, kind: SeatResourceKind) {
        self.id = id
        self.kind = kind
    }
}

public final class SeatScope: @unchecked Sendable {
    private struct ResourceEntry {
        let id: String
        let kind: SeatResourceKind
        let cleanup: () throws -> Void
    }

    public let seatId: String

    private let lock = NSLock()
    private var _panelId: UUID?
    private var _workspaceId: UUID?
    private var _isClosed = false
    private var _closedReason: String?
    private var resources: [SeatDisposableToken: ResourceEntry] = [:]
    private var insertionOrder: [SeatDisposableToken] = []

    public init(seatId: String, panelId: UUID? = nil, workspaceId: UUID? = nil) {
        self.seatId = seatId
        self._panelId = panelId
        self._workspaceId = workspaceId
    }

    public var panelId: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return _panelId
    }

    public var workspaceId: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return _workspaceId
    }

    public var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isClosed
    }

    public var closedReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return _closedReason
    }

    public var activeResourceCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return resources.count
    }

    public func bind(panelId: UUID?, workspaceId: UUID?) {
        lock.lock()
        defer { lock.unlock() }
        _panelId = panelId
        _workspaceId = workspaceId
    }

    public func activeResourceCountsByKind() -> [SeatResourceKind: Int] {
        lock.lock()
        defer { lock.unlock() }
        var counts: [SeatResourceKind: Int] = [:]
        for entry in resources.values {
            counts[entry.kind, default: 0] += 1
        }
        return counts
    }

    @discardableResult
    public func register(id: String, kind: SeatResourceKind, cleanup: @escaping () throws -> Void) -> SeatDisposableToken {
        let token = SeatDisposableToken(id: id, kind: kind)
        lock.lock()
        if _isClosed {
            lock.unlock()
            do {
                try cleanup()
            } catch {
                NSLog("[SeatScope] register after close: disposable '%@' (%@) threw: %@", id, kind.rawValue, error.localizedDescription)
            }
            return token
        }
        if resources[token] != nil {
            insertionOrder.removeAll { $0 == token }
        }
        resources[token] = ResourceEntry(id: id, kind: kind, cleanup: cleanup)
        insertionOrder.append(token)
        lock.unlock()
        return token
    }

    @discardableResult
    public func register(_ disposable: SeatDisposable) -> SeatDisposableToken {
        register(id: disposable.id, kind: disposable.kind) {
            try disposable.dispose()
        }
    }

    @discardableResult
    public func unregister(_ token: SeatDisposableToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard resources.removeValue(forKey: token) != nil else { return false }
        insertionOrder.removeAll { $0 == token }
        return true
    }

    @discardableResult
    public func unregister(id: String, kind: SeatResourceKind? = nil) -> Bool {
        if let kind {
            return unregister(SeatDisposableToken(id: id, kind: kind))
        }
        lock.lock()
        defer { lock.unlock() }
        let matching = insertionOrder.filter { $0.id == id }
        guard !matching.isEmpty else { return false }
        for token in matching {
            resources.removeValue(forKey: token)
        }
        insertionOrder.removeAll { $0.id == id }
        return true
    }

    @discardableResult
    public func reap(reason: String) -> Int {
        lock.lock()
        if _isClosed {
            lock.unlock()
            return 0
        }
        _isClosed = true
        _closedReason = reason
        let entries = insertionOrder.reversed().compactMap { resources[$0] }
        resources.removeAll()
        insertionOrder.removeAll()
        lock.unlock()

        var count = 0
        for entry in entries {
            count += 1
            do {
                try entry.cleanup()
            } catch {
                NSLog("[SeatScope] reap: disposable '%@' (%@) threw: %@", entry.id, entry.kind.rawValue, error.localizedDescription)
            }
        }
        return count
    }

    @discardableResult
    public func close(reason: String) -> Int {
        reap(reason: reason)
    }

    @discardableResult
    public func registerBrowseeTabLease(tabId: String, cleanup: @escaping () throws -> Void) -> SeatDisposableToken {
        register(id: tabId, kind: .browseeTabLease, cleanup: cleanup)
    }

    @discardableResult
    public func registerWorktree(path: String, cleanup: @escaping () throws -> Void) -> SeatDisposableToken {
        register(id: path, kind: .worktree, cleanup: cleanup)
    }

    @discardableResult
    public func registerPortForward(id: String = UUID().uuidString, localPort: Int? = nil, cleanup: @escaping () throws -> Void) -> SeatDisposableToken {
        register(id: id, kind: .portForward, cleanup: cleanup)
    }

    @discardableResult
    public func registerWatcher(id: String = UUID().uuidString, path: String? = nil, cleanup: @escaping () throws -> Void) -> SeatDisposableToken {
        register(id: id, kind: .watcher, cleanup: cleanup)
    }

    @discardableResult
    public func registerSubscription(id: String = UUID().uuidString, cleanup: @escaping () throws -> Void) -> SeatDisposableToken {
        register(id: id, kind: .subscription, cleanup: cleanup)
    }
}

public final class SeatScopeRegistry: @unchecked Sendable {
    public static let shared = SeatScopeRegistry()
    private static let maxReapedTombstones = 512

    public init() {}

    private let lock = NSLock()
    private var scopes: [String: SeatScope] = [:]
    private var reapedReasons: [String: String] = [:]
    private var reapedOrder: [String] = []

    /// Explicitly opens (or reopens after a prior reap) a live scope for a seat run and binds
    /// its owning panel/workspace so panel/workspace close and reclamation always reap it.
    @discardableResult
    public func openScope(forSeatId seatId: String, panelId: UUID? = nil, workspaceId: UUID? = nil) -> SeatScope {
        lock.lock()
        defer { lock.unlock() }
        clearTombstoneLocked(seatId: seatId)
        if let existing = scopes[seatId] {
            if panelId != nil || workspaceId != nil {
                existing.bind(panelId: panelId ?? existing.panelId, workspaceId: workspaceId ?? existing.workspaceId)
            }
            return existing
        }
        let scope = SeatScope(seatId: seatId, panelId: panelId, workspaceId: workspaceId)
        scopes[seatId] = scope
        return scope
    }

    /// Returns the active scope for `seatId`, or a closed scope if `seatId` was already reaped
    /// (so late registrations arriving after teardown dispose immediately instead of creating a
    /// zombie scope). Call `openScope(forSeatId:...)` when starting a fresh run for the same seat.
    public func scope(forSeatId seatId: String, panelId: UUID? = nil, workspaceId: UUID? = nil) -> SeatScope {
        lock.lock()
        defer { lock.unlock() }
        if let existing = scopes[seatId] {
            if panelId != nil || workspaceId != nil {
                existing.bind(panelId: panelId ?? existing.panelId, workspaceId: workspaceId ?? existing.workspaceId)
            }
            return existing
        }
        if let closedReason = reapedReasons[seatId] {
            let closed = SeatScope(seatId: seatId, panelId: panelId, workspaceId: workspaceId)
            closed.reap(reason: closedReason)
            return closed
        }
        let scope = SeatScope(seatId: seatId, panelId: panelId, workspaceId: workspaceId)
        scopes[seatId] = scope
        return scope
    }

    public func isReaped(seatId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reapedReasons[seatId] != nil
    }

    public func existingScope(forSeatId seatId: String) -> SeatScope? {
        lock.lock()
        defer { lock.unlock() }
        return scopes[seatId]
    }

    public func scopes(forPanelId panelId: UUID) -> [SeatScope] {
        lock.lock()
        defer { lock.unlock() }
        return scopes.values.filter { $0.panelId == panelId }
    }

    public func scopes(forWorkspaceId workspaceId: UUID) -> [SeatScope] {
        lock.lock()
        defer { lock.unlock() }
        return scopes.values.filter { $0.workspaceId == workspaceId }
    }

    public func activeResourceCount(forSeatId seatId: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return scopes[seatId]?.activeResourceCount ?? 0
    }

    public func activeResourceCountsBySeat() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        var result: [String: Int] = [:]
        for (id, scope) in scopes {
            result[id] = scope.activeResourceCount
        }
        return result
    }

    @discardableResult
    public func reap(seatId: String, reason: String) -> Int {
        lock.lock()
        let scope = scopes.removeValue(forKey: seatId)
        recordTombstoneLocked(seatId: seatId, reason: reason)
        lock.unlock()
        guard let scope else { return 0 }
        return scope.reap(reason: reason)
    }

    @discardableResult
    public func reap(panelId: UUID, reason: String) -> Int {
        lock.lock()
        let targets = scopes.values.filter { $0.panelId == panelId }
        for target in targets {
            scopes.removeValue(forKey: target.seatId)
            recordTombstoneLocked(seatId: target.seatId, reason: reason)
        }
        lock.unlock()
        var total = 0
        for target in targets {
            total += target.reap(reason: reason)
        }
        return total
    }

    @discardableResult
    public func reap(workspaceId: UUID, reason: String) -> Int {
        lock.lock()
        let targets = scopes.values.filter { $0.workspaceId == workspaceId }
        for target in targets {
            scopes.removeValue(forKey: target.seatId)
            recordTombstoneLocked(seatId: target.seatId, reason: reason)
        }
        lock.unlock()
        var total = 0
        for target in targets {
            total += target.reap(reason: reason)
        }
        return total
    }

    @discardableResult
    public func reapAll(reason: String) -> Int {
        lock.lock()
        let targets = Array(scopes.values)
        scopes.removeAll()
        for target in targets {
            recordTombstoneLocked(seatId: target.seatId, reason: reason)
        }
        lock.unlock()
        var total = 0
        for target in targets {
            total += target.reap(reason: reason)
        }
        return total
    }

    private func recordTombstoneLocked(seatId: String, reason: String) {
        if reapedReasons[seatId] != nil {
            reapedOrder.removeAll { $0 == seatId }
        }
        reapedReasons[seatId] = reason
        reapedOrder.append(seatId)
        if reapedOrder.count > Self.maxReapedTombstones {
            let overflow = reapedOrder.count - Self.maxReapedTombstones
            for evicted in reapedOrder.prefix(overflow) {
                reapedReasons.removeValue(forKey: evicted)
            }
            reapedOrder.removeFirst(overflow)
        }
    }

    private func clearTombstoneLocked(seatId: String) {
        guard reapedReasons.removeValue(forKey: seatId) != nil else { return }
        reapedOrder.removeAll { $0 == seatId }
    }
}
