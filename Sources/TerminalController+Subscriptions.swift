// Socket event subscriptions (#167): push agent-state, output, and workspace-lifecycle events
// over a long-lived connection instead of making external tools (dashboards, orchestrators, a
// menu bar on another machine) poll `surface.list`/`workspace.list` in a loop.
//
// Design (see docs/socket-api.md "Socket Event Subscriptions (#167)" for the full spec):
//   - `subscribe` upgrades the calling connection: it keeps answering ordinary v2 requests on
//     the same connection (including `unsubscribe`), but frames pushed by
//     `SocketEventBroadcaster` are interleaved on the same socket, serialized through
//     `SocketConnection.writeLock` so a push can never corrupt an in-flight response line.
//   - The one-shot `surface.wait` helpers (#166) remain the front door for simple "wait for one
//     thing" callers; subscriptions are for consumers that want many events over time, so a
//     casual caller never has to touch a queue/backpressure/reconnect model.
//   - Backpressure: each subscription owns a bounded (256-event) drop-oldest queue drained on
//     its own dedicated serial dispatch queue -- never on the thread that mutated app state, so
//     a slow/blocked client socket write never stalls a telemetry mutation or the main thread.
//     When the queue overflows, a synthetic `{"event":"dropped","count":N}` frame is spliced in
//     ahead of the next real frame so a client always knows to re-sync via `surface.list`/
//     `workspace.list` rather than silently missing events.
//   - Disconnect: the first failed `write()` (client gone) tears the subscription down and
//     unregisters it from the broadcaster; `handleClient`'s read-loop teardown also
//     unconditionally tears down any subscription on that connection (client-initiated close,
//     or the app shutting the listener down).
import Bonsplit
import Foundation

/// Event classes selectable via `subscribe`'s `classes` param (#167).
enum SocketEventClass: String, CaseIterable {
    case agentState = "agent_state"
    case output
    case workspaceLifecycle = "workspace_lifecycle"
    case needsInput = "needs_input"
    case envelope = "envelope"
}

/// Notification kinds whose macOS banner a socket client can take over with
/// `notification.claim_banners`.
enum NotificationBannerClaimKind: String, CaseIterable {
    /// Notifications posted by `agent.needs_input`.
    case needsInput = "needs_input"
}

/// The banner kinds each live connection claims. A claim ends with its connection:
/// `SocketConnection.teardown()` releases it on every close path, so a client that quits or
/// crashes hands the banners back to Programa without having to say so.
final class NotificationBannerClaims: @unchecked Sendable {
    static let shared = NotificationBannerClaims()

    private let lock = NSLock()
    private var kindsByConnection: [ObjectIdentifier: Set<NotificationBannerClaimKind>] = [:]

    func set(_ kinds: Set<NotificationBannerClaimKind>, for connection: SocketConnection) {
        lock.lock()
        defer { lock.unlock() }
        kindsByConnection[ObjectIdentifier(connection)] = kinds.isEmpty ? nil : kinds
    }

    func isClaimed(_ kind: NotificationBannerClaimKind) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return kindsByConnection.values.contains { $0.contains(kind) }
    }
}

/// Wraps a single accepted v2 socket connection (one per `TerminalController.handleClient`
/// invocation) so that ordinary request/response writes and subscription event pushes -- which
/// can originate from different threads -- serialize onto the same underlying fd through one
/// lock, and so a subscription can be torn down deterministically when the connection closes.
final class SocketConnection: @unchecked Sendable {
    private let socket: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private enum State {
        case open
        case awaitingAck(EventSubscription)
        case subscribed(EventSubscription)
        case closed

        var subscription: EventSubscription? {
            switch self {
            case .awaitingAck(let subscription), .subscribed(let subscription): return subscription
            case .open, .closed: return nil
            }
        }
    }
    private var state: State = .open

    var subscription: EventSubscription? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard case .subscribed(let subscription) = state else { return nil }
        return subscription
    }

    init(socket: Int32) {
        self.socket = socket
    }

    /// Writes one newline-terminated ordinary v2 response to the connection's socket. Pushed
    /// event frames use `writeEventLine`; both paths share the lock that prevents interleaving.
    /// Returns `false` on a write failure (client gone), at which point the caller should treat
    /// the connection as dead (the read loop will observe this on its next `read()` regardless).
    @discardableResult
    func writeLine(_ line: String) -> Bool {
        writeLine(line, activatesPendingSubscription: true)
    }

    /// Event frames share the response write lock but must never activate a subscription that
    /// is waiting for its subscribe acknowledgment. An old subscription can still have a frame
    /// in flight while it is being replaced, so treating every successful write as an
    /// acknowledgment would let that old frame activate the replacement too early.
    @discardableResult
    func writeEventLine(_ line: String) -> Bool {
        writeLine(line, activatesPendingSubscription: false)
    }

    private func writeLine(_ line: String, activatesPendingSubscription: Bool) -> Bool {
        let bytes = Array((line + "\n").utf8)
        writeLock.lock()
        defer { writeLock.unlock() }
        stateLock.lock()
        if case .closed = state {
            stateLock.unlock()
            return false
        }
        let pendingID: UUID?
        if case .awaitingAck(let pending) = state { pendingID = pending.id } else { pendingID = nil }
        stateLock.unlock()

        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBufferPointer { buffer -> Int in
                write(socket, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            }
            if written <= 0 {
                discardPendingSubscription(id: pendingID, reason: "response_write_failure")
                return false
            }
            offset += written
        }
        if activatesPendingSubscription {
            activatePendingSubscription(id: pendingID)
        }
        return true
    }

    private func activatePendingSubscription(id: UUID?) {
        stateLock.lock()
        guard case .awaitingAck(let pending) = state, pending.id == id else {
            stateLock.unlock()
            return
        }
        state = .subscribed(pending)
        stateLock.unlock()
        pending.activate()
    }

    private func discardPendingSubscription(id: UUID?, reason: String) {
        stateLock.lock()
        guard case .awaitingAck(let pending) = state, pending.id == id else {
            stateLock.unlock()
            return
        }
        state = .open
        stateLock.unlock()
        pending.teardown(reason: reason)
    }

    /// Attaches a subscription to this connection, tearing down any previous one first --
    /// `subscribe` replaces an existing subscription rather than stacking a second one (a
    /// connection has at most one).
    func attach(_ subscription: EventSubscription) {
        stateLock.lock()
        if case .closed = state {
            stateLock.unlock()
            subscription.teardown(reason: "connection_closed")
            return
        }
        let previous = state.subscription
        state = .awaitingAck(subscription)
        SocketEventBroadcaster.shared.replace(
            previous: previous.map { [$0] } ?? [],
            with: subscription
        )
        stateLock.unlock()
        previous?.teardown(reason: "replaced_by_new_subscription")
    }

    func detachSubscription() {
        stateLock.lock()
        if case .closed = state {
            stateLock.unlock()
            return
        }
        let previous = state.subscription
        state = .open
        stateLock.unlock()
        previous?.teardown(reason: "unsubscribed")
    }

    /// Replaces this connection's banner claim (`notification.claim_banners`); an empty set
    /// releases it. Checked against `.closed` under `stateLock` so a claim can never be recorded
    /// after `teardown()` has released it.
    func claimBanners(_ kinds: Set<NotificationBannerClaimKind>) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if case .closed = state { return }
        NotificationBannerClaims.shared.set(kinds, for: self)
    }

    /// Called from `handleClient`'s `defer`, in addition to (and before) closing the raw fd.
    func teardown() {
        writeLock.lock()
        stateLock.lock()
        let previous = state.subscription
        state = .closed
        stateLock.unlock()
        writeLock.unlock()
        NotificationBannerClaims.shared.set([], for: self)
        if previous != nil {
            dilog("socket.conn", "teardown hadSubscription=true")
        }
        previous?.teardown(reason: "connection_closed")
    }
}

/// A single connection's live event subscription (#167). Backpressure/disconnect semantics are
/// documented on the file header; this type owns the bounded queue and the dedicated drain
/// queue that decouples "an app-state mutation happened" from "write it to a socket".
final class EventSubscription: @unchecked Sendable {
    let id = UUID()
    let classes: Set<SocketEventClass>
    /// Surfaces this subscription wants `output` events for. Required (and non-empty) when
    /// `classes` contains `.output` -- broadcasting every keystroke on every surface to every
    /// subscriber by default would be prohibitively expensive, so `output` is opt-in per surface.
    let outputSurfaceIds: Set<UUID>

    /// Bounded per-connection queue size before drop-oldest kicks in. 256 events comfortably
    /// covers a burst across several watched surfaces at the ~100ms output-coalescing tick (see
    /// `TerminalController.v2PollSubscribedOutputOnce`) plus agent-state/lifecycle churn, while
    /// still bounding worst-case memory for a client that stops reading.
    static let maxQueuedEvents = 256

    private weak var connection: SocketConnection?
    private let drainQueue: DispatchQueue
    private let lock = NSLock()
    private let deliveryLock = NSLock()
    private final class Buffer {
        var pending: [[String: Any]] = []
        var droppedCount = 0
    }

    private enum DeliveryState {
        case buffering(Buffer)
        case idle
        case draining(UUID, Buffer)
        case terminated
    }
    private var state: DeliveryState = .buffering(Buffer())

    init(connection: SocketConnection, classes: Set<SocketEventClass>, outputSurfaceIds: Set<UUID>) {
        self.connection = connection
        self.classes = classes
        self.outputSurfaceIds = outputSurfaceIds
        self.drainQueue = DispatchQueue(label: "programa.socket.subscription.\(id.uuidString)")
    }

    /// Enqueues `frame` for delivery. Safe to call from any thread. Drop-oldest: when the queue
    /// is already at `maxQueuedEvents`, the oldest queued event is discarded to make room for
    /// this one (a subscriber falling behind gets the *freshest* events, not a growing backlog).
    func enqueue(_ frame: [String: Any]) {
        lock.lock()
        let buffer: Buffer
        let scheduledToken: UUID?
        switch state {
        case .terminated:
            lock.unlock()
            return
        case .buffering(let existing), .draining(_, let existing):
            buffer = existing
            scheduledToken = nil
        case .idle:
            buffer = Buffer()
            let token = UUID()
            state = .draining(token, buffer)
            scheduledToken = token
        }
        if buffer.pending.count >= Self.maxQueuedEvents {
            buffer.pending.removeFirst()
            buffer.droppedCount += 1
        }
        buffer.pending.append(frame)
        lock.unlock()

        if let token = scheduledToken {
            drainQueue.async { [weak self] in self?.drain(token: token) }
        }
    }

    /// Enables delivery after the subscribe acknowledgment has been written. The connection
    /// keeps its write lock held while calling this, so a newly scheduled drain cannot overtake
    /// those response bytes on the socket.
    func activate() {
        lock.lock()
        guard case .buffering(let buffer) = state else { lock.unlock(); return }
        guard buffer.droppedCount > 0 || !buffer.pending.isEmpty else {
            state = .idle
            lock.unlock()
            return
        }
        let token = UUID()
        state = .draining(token, buffer)
        lock.unlock()

        drainQueue.async { [weak self] in self?.drain(token: token) }
    }

    private func drain(token: UUID) {
        while true {
            lock.lock()
            guard case .draining(let currentToken, let buffer) = state, currentToken == token else {
                lock.unlock()
                return
            }
            if buffer.droppedCount > 0 {
                let count = buffer.droppedCount
                buffer.droppedCount = 0
                lock.unlock()
                let droppedFrame: [String: Any] = ["event": "dropped", "count": count]
                guard writeFrame(droppedFrame, token: token) else { teardown(reason: "write_failure"); return }
                continue
            }
            guard !buffer.pending.isEmpty else {
                state = .idle
                lock.unlock()
                return
            }
            let frame = buffer.pending.removeFirst()
            lock.unlock()

            guard writeFrame(frame, token: token) else { teardown(reason: "write_failure"); return }
        }
    }

    private func writeFrame(_ frame: [String: Any], token: UUID) -> Bool {
        guard let line = SocketEventBroadcaster.encodeFrame(frame) else { return true }
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        lock.lock()
        let shouldDeliver: Bool
        if case .draining(let currentToken, _) = state { shouldDeliver = currentToken == token } else { shouldDeliver = false }
        lock.unlock()
        guard shouldDeliver else { return true }
        guard let connection else { return false }
        return connection.writeEventLine(line)
    }

    /// Idempotent. Called on write failure (client gone), on `unsubscribe`, and from
    /// `SocketConnection.teardown()` when the connection itself is closing.
    func teardown(reason: String = "unknown") {
        lock.lock()
        let wasActive: Bool
        if case .terminated = state { wasActive = false } else { wasActive = true }
        state = .terminated
        lock.unlock()
        // A frame may already have left `pending`. Wait for that delivery to finish before
        // returning so an unsubscribe response is a barrier: no old event can follow its ack.
        deliveryLock.lock()
        deliveryLock.unlock()
        guard wasActive else { return }
        dilog("socket.subscription", "teardown reason=\(reason) classes=\(classes.map(\.rawValue).sorted().joined(separator: ","))")
        SocketEventBroadcaster.shared.unregister(self)
    }
}

/// Fan-out hub for #167 socket event subscriptions and the event-route tap. `publish*` methods are
/// safe to call from any thread and are cheap when there are no subscribers and no route wants the
/// class (the common case) -- callers on hot paths
/// (agent-state mutation, output polling) call them unconditionally rather than checking first.
final class SocketEventBroadcaster: @unchecked Sendable {
    static let shared = SocketEventBroadcaster()

    /// The in-process consumer: event routes see the frames socket clients get, whether or not a
    /// client subscribes. `output` frames are not tapped (no `surface` topics in v1).
    let routeTap = RouteTap()

    private let lock = NSLock()
    private var subscriptions: [UUID: EventSubscription] = [:]
    /// Last bounded viewport snapshot per watched surface, used to compute the newly appended
    /// tail even when the viewport scrolls and its overall length stays constant.
    private var lastOutputText: [UUID: String] = [:]

    /// Atomically swaps the connection's old subscription entries for its pending replacement.
    /// Publishers can snapshot either generation, but never both from the broadcaster registry.
    func replace(previous: [EventSubscription], with subscription: EventSubscription) {
        lock.lock()
        for old in previous {
            subscriptions.removeValue(forKey: old.id)
        }
        subscriptions[subscription.id] = subscription
        let stillWatched = Set(subscriptions.values.flatMap { $0.outputSurfaceIds })
        lastOutputText = lastOutputText.filter { stillWatched.contains($0.key) }
        lock.unlock()
    }

    func unregister(_ subscription: EventSubscription) {
        lock.lock()
        subscriptions.removeValue(forKey: subscription.id)
        let stillWatched = Set(subscriptions.values.flatMap { $0.outputSurfaceIds })
        lastOutputText = lastOutputText.filter { stillWatched.contains($0.key) }
        lock.unlock()
    }

    private func subscribers(for eventClass: SocketEventClass) -> [EventSubscription] {
        lock.lock()
        defer { lock.unlock() }
        return subscriptions.values.filter { $0.classes.contains(eventClass) }
    }

    /// All surface ids any live subscription wants `output` events for -- polled by
    /// `TerminalController.v2PollSubscribedOutputOnce` on its ~100ms tick.
    func watchedOutputSurfaceIds() -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return subscriptions.values.reduce(into: Set<UUID>()) { $0.formUnion($1.outputSurfaceIds) }
    }

    func publishAgentState(
        workspaceId: UUID,
        surfaceId: UUID,
        state: AgentActivityState?,
        previousState: AgentActivityState?,
        source: AgentStateSource? = nil,
        writer: String? = nil,
        programStatus: [String: Any]? = nil,
        toSubscribers: Bool = true,
        toRoutes: Bool = true,
        trusted: Bool
    ) {
        MacAwakeKeeper.noteChange()
        // Routes can get a frame subscribers do not: they follow `AgentPresence.route`, which only
        // trusted reports move, while subscribers follow the displayed state.
        let subs = toSubscribers ? subscribers(for: .agentState) : []
        let tapped = toRoutes && routeTap.wants(.agentState)
        guard !subs.isEmpty || tapped else { return }
        var frame: [String: Any] = [
            "event": "agent_state",
            "workspace_id": workspaceId.uuidString,
            "surface_id": surfaceId.uuidString,
            "state": state.map { $0.rawValue } ?? NSNull(),
            "source": source.map { $0.rawValue } ?? NSNull(),
            "ts": Date().timeIntervalSince1970
        ]
        if let programStatus { frame["program_status"] = programStatus }
        for sub in subs { sub.enqueue(frame) }
        // `previous_state`, the writer and trust are for routes only; the wire frame carries none.
        if tapped { routeTap.ingest(frame, previousState: previousState, writer: writer, trusted: trusted) }
    }

    /// Published on every `agent.needs_input` call, independent of whether the agent-state write
    /// it makes wins precedence, so a consumer gets the hook's prompt text even while OSC 7501
    /// owns the surface's presence. `payload` must never carry OSC 7501 record contents.
    /// Socket subscribers only: `agent.needs_input` hands the same frame to the route engine
    /// itself, synchronously (`RouteEngine.ingestNeedsInput`), not through the tap.
    func publishNeedsInput(workspaceId: UUID, surfaceId: UUID, payload: [String: String]) {
        let subs = subscribers(for: .needsInput)
        guard !subs.isEmpty else { return }
        let frame = Self.needsInputFrame(workspaceId: workspaceId, surfaceId: surfaceId, payload: payload)
        for sub in subs { sub.enqueue(frame) }
    }

    /// The `needs_input` frame, for subscribers and for the route engine.
    static func needsInputFrame(workspaceId: UUID, surfaceId: UUID, payload: [String: String]) -> [String: Any] {
        var frame: [String: Any] = payload.filter { !$0.value.isEmpty }
        frame["event"] = "needs_input"
        frame["workspace_id"] = workspaceId.uuidString
        frame["surface_id"] = surfaceId.uuidString
        frame["ts"] = Date().timeIntervalSince1970
        return frame
    }

    func publishWorkspaceLifecycle(kind: String, workspaceId: UUID, title: String?) {
        let subs = subscribers(for: .workspaceLifecycle)
        let tapped = routeTap.wants(.workspaceLifecycle)
        guard !subs.isEmpty || tapped else { return }
        let frame: [String: Any] = [
            "event": "workspace_lifecycle",
            "kind": kind,
            "workspace_id": workspaceId.uuidString,
            "title": title.map { $0 as Any } ?? NSNull(),
            "ts": Date().timeIntervalSince1970
        ]
        for sub in subs { sub.enqueue(frame) }
        if tapped { routeTap.ingest(frame) }
    }

    func publishEnvelope(_ envelope: UltronEventEnvelope) {
        UltronSSEServer.shared.broadcast(envelope)
        let subs = subscribers(for: .envelope)
        guard !subs.isEmpty else { return }
        let frame = envelope.toJSONObject()
        for sub in subs { sub.enqueue(frame) }
    }

    /// Diffs `fullText` against the last-seen length for `surfaceId` and, only for subscriptions
    /// actually watching that surface, publishes the newly-appended tail (capped) as one
    /// coalesced `output` event -- never per-byte. Called from
    /// `TerminalController.v2PollSubscribedOutputOnce`'s ~100ms tick, already inside a
    /// `v2MainSync` hop so `fullText` is a consistent point-in-time read.
    func publishOutputIfChanged(workspaceId: UUID, surfaceId: UUID, fullText: String) {
        let subs = subscribers(for: .output).filter { $0.outputSurfaceIds.contains(surfaceId) }
        guard !subs.isEmpty else { return }

        lock.lock()
        let previousText = lastOutputText.updateValue(fullText, forKey: surfaceId)
        lock.unlock()

        guard let previousText, previousText != fullText else { return }
        let tail: String
        if fullText.hasPrefix(previousText) {
            tail = String(fullText.dropFirst(previousText.count))
        } else {
            // A bounded viewport commonly shifts by whole lines. Find the largest suffix of
            // the previous viewport that is still the prefix of the new one and emit only the
            // rows after it. This keeps output flowing after the viewport reaches full height.
            let previousLines = previousText.split(separator: "\n", omittingEmptySubsequences: false)
            let currentLines = fullText.split(separator: "\n", omittingEmptySubsequences: false)
            var overlap = min(previousLines.count, currentLines.count)
            while overlap > 0,
                  !previousLines.suffix(overlap).elementsEqual(currentLines.prefix(overlap)) {
                overlap -= 1
            }
            if overlap > 0 {
                tail = currentLines.dropFirst(overlap).joined(separator: "\n")
            } else {
                // The cursor can extend the current last line without adding a row. Preserve
                // that appended suffix when both snapshots still share a character prefix.
                let commonPrefixCount = zip(previousText, fullText).prefix { pair in
                    pair.0 == pair.1
                }.count
                guard commonPrefixCount > 0, fullText.count > commonPrefixCount else { return }
                tail = String(fullText.dropFirst(commonPrefixCount))
            }
        }
        let boundedTail = String(tail.suffix(4000))
        guard !boundedTail.isEmpty else { return }

        let frame: [String: Any] = [
            "event": "output",
            "workspace_id": workspaceId.uuidString,
            "surface_id": surfaceId.uuidString,
            "text": boundedTail,
            "ts": Date().timeIntervalSince1970
        ]
        for sub in subs { sub.enqueue(frame) }
    }

    static func encodeFrame(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              var s = String(data: data, encoding: .utf8) else {
            return nil
        }
        s = s.replacingOccurrences(of: "\n", with: "\\n")
        return s
    }
}

extension TerminalController {
    /// `subscribe`: upgrades the calling connection to receive pushed events for the requested
    /// `classes` (any of `agent_state`, `output`, `workspace_lifecycle`, `needs_input`). Replaces
    /// any existing subscription on this connection. `output` requires a non-empty `surface_ids` array.
    nonisolated func v2Subscribe(params: [String: Any], connection: SocketConnection) -> V2CallResult {
        guard let rawClasses = v2StringArray(params, "classes"), !rawClasses.isEmpty else {
            return .err(
                code: "invalid_params",
                message: "classes must be a non-empty array of: agent_state, output, workspace_lifecycle, needs_input, envelope",
                data: nil
            )
        }
        var classes: Set<SocketEventClass> = []
        for raw in rawClasses {
            guard let eventClass = SocketEventClass(rawValue: raw) else {
                return .err(
                    code: "invalid_params",
                    message: "Unknown event class '\(raw)' -- use: agent_state, output, workspace_lifecycle, needs_input, envelope",
                    data: nil
                )
            }
            classes.insert(eventClass)
        }

        var outputSurfaceIds: Set<UUID> = []
        if classes.contains(.output) {
            guard let rawSurfaceIds = v2StringArray(params, "surface_ids"), !rawSurfaceIds.isEmpty else {
                return .err(
                    code: "invalid_params",
                    message: "surface_ids (non-empty array) is required when subscribing to 'output'",
                    data: nil
                )
            }
            for raw in rawSurfaceIds {
                guard let uuid = v2UUIDAny(raw) else {
                    return .err(code: "invalid_params", message: "Invalid surface id in surface_ids: \(raw)", data: nil)
                }
                outputSurfaceIds.insert(uuid)
            }
        }

        let subscription = EventSubscription(connection: connection, classes: classes, outputSurfaceIds: outputSurfaceIds)
        connection.attach(subscription)
        if classes.contains(.output) {
            v2StartOutputPollLoopIfNeeded()
        }

        return .ok([
            "subscription_id": subscription.id.uuidString,
            "classes": classes.map { $0.rawValue }.sorted(),
            "surface_ids": outputSurfaceIds.map { $0.uuidString }.sorted(),
            "max_queued_events": EventSubscription.maxQueuedEvents
        ])
    }

    /// `unsubscribe`: tears down any live subscription on the calling connection. No-ops (still
    /// `ok`) if there wasn't one, so a client doesn't need to track whether it subscribed.
    nonisolated func v2Unsubscribe(params: [String: Any], connection: SocketConnection) -> V2CallResult {
        connection.detachSubscription()
        return .ok(["unsubscribed": true])
    }

    /// `notification.claim_banners`: the calling connection shows the macOS banner for `kinds`
    /// itself while it stays connected. Replaces the connection's previous claim; `[]` releases
    /// it. Runs off-main: it only writes `NotificationBannerClaims`, which is lock-protected.
    nonisolated func v2NotificationClaimBanners(params: [String: Any], connection: SocketConnection) -> V2CallResult {
        let validKinds = NotificationBannerClaimKind.allCases.map(\.rawValue).joined(separator: ", ")
        guard let rawKinds = params["kinds"] as? [Any] else {
            return .err(code: "invalid_params", message: "kinds must be an array of: \(validKinds)", data: nil)
        }
        var kinds: Set<NotificationBannerClaimKind> = []
        for raw in rawKinds {
            guard let name = raw as? String, let kind = NotificationBannerClaimKind(rawValue: name) else {
                return .err(
                    code: "invalid_params",
                    message: "Unknown notification kind '\(raw)' -- use: \(validKinds)",
                    data: nil
                )
            }
            kinds.insert(kind)
        }
        connection.claimBanners(kinds)
        return .ok(["claimed": kinds.map(\.rawValue).sorted()])
    }

    // MARK: - Output event polling (#167 task 3)

    private nonisolated static let outputPollInterval: TimeInterval = 0.1
    private nonisolated static let outputPollLock = NSLock()
    private nonisolated(unsafe) static var outputPollTimer: DispatchSourceTimer?
    private nonisolated(unsafe) static var outputPollGeneration: UInt64 = 0

    /// Lazily starts the shared timer that drives `output` events:
    /// every ~100ms it reads each currently-watched surface's text and publishes only the newly
    /// appended tail (see `SocketEventBroadcaster.publishOutputIfChanged`) -- coalesced, not
    /// per-byte, and self-throttling. One timer serves every subscriber and surface, matching
    /// the pattern-wait poll's approach
    /// of reusing a single point-in-time text read rather than a push-based content-changed
    /// callback (Ghostty doesn't expose one at the app layer). The timer cancels itself when
    /// the final output subscriber disconnects and restarts on a later subscription.
    nonisolated func v2StartOutputPollLoopIfNeeded() {
        Self.outputPollLock.lock()
        defer { Self.outputPollLock.unlock() }
        guard Self.outputPollTimer == nil else { return }

        Self.outputPollGeneration &+= 1
        let generation = Self.outputPollGeneration
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(
            deadline: .now() + Self.outputPollInterval,
            repeating: Self.outputPollInterval,
            leeway: .milliseconds(20)
        )
        timer.setEventHandler { [weak self] in
            self?.v2PollSubscribedOutputOnce(generation: generation)
        }
        Self.outputPollTimer = timer
        timer.resume()
    }

    private nonisolated func v2PollSubscribedOutputOnce(generation: UInt64) {
        Self.outputPollLock.lock()
        let isCurrentPoll = Self.outputPollGeneration == generation && Self.outputPollTimer != nil
        Self.outputPollLock.unlock()
        guard isCurrentPoll else { return }

        let surfaceIds = SocketEventBroadcaster.shared.watchedOutputSurfaceIds()
        guard !surfaceIds.isEmpty else {
            v2StopOutputPollIfIdle(generation: generation)
            return
        }

        let snapshots: [(workspaceId: UUID, surfaceId: UUID, text: String)] = v2MainSync {
            surfaceIds.compactMap { surfaceId in
                guard let located = AppDelegate.shared?.locateSurface(surfaceId: surfaceId),
                      let ws = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                      let terminalPanel = ws.panels[surfaceId] as? TerminalPanel,
                      // Output polling needs only a bounded current viewport. Pattern waits
                      // retain the full scrollback path separately.
                      let text = self.readTerminalText(terminalPanel: terminalPanel) else {
                    return nil
                }
                return (workspaceId: ws.id, surfaceId: surfaceId, text: text)
            }
        }
        for snapshot in snapshots {
            SocketEventBroadcaster.shared.publishOutputIfChanged(
                workspaceId: snapshot.workspaceId,
                surfaceId: snapshot.surfaceId,
                fullText: snapshot.text
            )
        }
    }

    private nonisolated func v2StopOutputPollIfIdle(generation: UInt64) {
        Self.outputPollLock.lock()
        defer { Self.outputPollLock.unlock() }
        guard Self.outputPollGeneration == generation,
              let timer = Self.outputPollTimer,
              SocketEventBroadcaster.shared.watchedOutputSurfaceIds().isEmpty else {
            return
        }
        Self.outputPollTimer = nil
        timer.cancel()
    }
}
