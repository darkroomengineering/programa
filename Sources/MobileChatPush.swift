import Foundation
import IrohLib
import os

/// The last `capacity` changes of what a phone shows, as (sequence, topic). A change carries no payload: the Mac
/// builds a topic's current answer when it sends it, so a replay is one fresh answer per topic that changed.
nonisolated struct MobileChatChangeRing: Sendable {
    typealias Topic = MobileChatPush.Topic

    static let capacity = 256

    private struct Entry: Sendable {
        let sequence: Int64
        let topic: Topic
    }

    let epoch: UUID
    private(set) var head: Int64 = 0
    private var entries: [Entry] = []

    init(epoch: UUID = UUID()) {
        self.epoch = epoch
    }

    mutating func record(_ topics: Set<Topic>) -> [Topic: Int64] {
        var stamped: [Topic: Int64] = [:]
        for topic in topics.sorted(by: { $0.rawValue < $1.rawValue }) {
            head += 1
            entries.append(Entry(sequence: head, topic: topic))
            stamped[topic] = head
        }
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        return stamped
    }

    /// The topics to send a phone that last saw `after` of `epoch`, each with the sequence of its latest change. A
    /// phone from another epoch, one ahead of the head, or one behind the oldest kept change gets every topic.
    func changes(epoch: UUID?, after: Int64?) -> [Topic: Int64] {
        guard epoch == self.epoch, let after, after <= head, after >= head - Int64(entries.count) else {
            return Dictionary(uniqueKeysWithValues: Topic.allCases.map { ($0, head) })
        }
        var changed: [Topic: Int64] = [:]
        for entry in entries where entry.sequence > after { changed[entry.topic] = entry.sequence }
        return changed
    }
}

/// Where the Mac says the state a phone shows changed. `note` is safe from any thread and does constant work, so
/// state owners call it from their own mutation points; bursts coalesce off the main thread before a subscribed
/// phone hears of them.
nonisolated final class MobileChatChangeSignal: Sendable {
    typealias Topic = MobileChatPush.Topic

    static let shared = MobileChatChangeSignal()
    private static let coalescing: DispatchTimeInterval = .milliseconds(150)

    struct Attachment: Sendable {
        let token: UUID
        let epoch: UUID
        let changes: [Topic: Int64]
        let head: Int64
    }

    private struct Listener {
        let token: UUID
        let deliver: @Sendable ([Topic: Int64], Int64) -> Void
    }

    private struct State {
        var ring = MobileChatChangeRing()
        var pending: Set<Topic> = []
        var scheduled = false
        var listener: Listener?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func note(_ topic: Topic) {
        let schedule = state.withLock { state in
            state.pending.insert(topic)
            guard !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        if schedule {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.coalescing) { [self] in flush() }
        }
    }

    func note(_ topics: Topic...) {
        topics.forEach(note)
    }

    /// Records a single topic directly in the ring without scheduling another coalesced wake.
    /// Used by the push sweep when it already built and diffed a fresh response.
    func recordNow(_ topic: Topic) -> Int64 {
        state.withLock { state in
            state.ring.record([topic])[topic] ?? state.ring.head
        }
    }

    private func flush() {
        // The listener runs outside the lock so a `deliver` that calls `note`, `attach` or `detach` cannot deadlock.
        let (listener, stamped, head) = state.withLock { state in
            let topics = state.pending
            state.pending = []
            state.scheduled = false
            let stamped = state.ring.record(topics)
            return (state.listener, stamped, state.ring.head)
        }
        listener?.deliver(stamped, head)
    }

    /// Makes `deliver` the one listener, replacing any other, and returns what the phone missed since `after`.
    func attach(epoch: UUID?, after: Int64?, deliver: @escaping @Sendable ([Topic: Int64], Int64) -> Void) -> Attachment {
        state.withLock { state in
            let token = UUID()
            state.listener = Listener(token: token, deliver: deliver)
            return Attachment(
                token: token, epoch: state.ring.epoch,
                changes: state.ring.changes(epoch: epoch, after: after), head: state.ring.head
            )
        }
    }

    func detach(_ token: UUID) {
        state.withLock { state in
            if state.listener?.token == token { state.listener = nil }
        }
    }
}

/// The changes waiting for one phone's stream, and the wake-up that tells its loop to send them.
nonisolated final class MobileChatSubscription: Sendable {
    typealias Topic = MobileChatPush.Topic

    private struct State {
        var changes: [Topic: Int64] = [:]
        var checks: Set<Topic> = []
        var head: Int64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let continuation: AsyncStream<Void>.Continuation
    let wake: AsyncStream<Void>

    init() {
        let made = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        wake = made.stream
        continuation = made.continuation
    }

    func mark(_ changes: [Topic: Int64], head: Int64) {
        state.withLock { state in
            for (topic, sequence) in changes { state.changes[topic] = max(state.changes[topic] ?? sequence, sequence) }
            state.head = max(state.head, head)
        }
        continuation.yield()
    }

    /// Asks the loop to compare both topics with what it last sent, for state that has no change hook.
    func checkAll() {
        state.withLock { $0.checks = Set(Topic.allCases) }
        continuation.yield()
    }

    /// Every change marked so far, the topics to compare, and the head the changes are complete up to.
    func take() -> (changes: [Topic: Int64], checks: Set<Topic>, head: Int64) {
        state.withLock { state in
            defer { state.changes = [:]; state.checks = [] }
            return (state.changes, state.checks, state.head)
        }
    }

    func finish() {
        continuation.finish()
    }
}

extension MobileChatHost {
    /// Streams `MobileChatPush` frames to the paired phone until it disconnects, is revoked, or the host closes.
    /// The phone's request is already read, so the stream's send side is free and stays open.
    func serveSubscription(
        stream: BiStream, connection: Connection, id: UUID, peerID: String, epoch: UUID?, after: Int64?
    ) async {
        guard isAuthorized(peerID) else { return }
        if let previous = subscriber, let old = connections[previous] {
            try? old.close(errorCode: 0, reason: Data())
        }
        subscriber = id
        let subscription = MobileChatSubscription()
        let signal = MobileChatChangeSignal.shared
        let attachment = signal.attach(epoch: epoch, after: after) { subscription.mark($0, head: $1) }
        subscription.mark(attachment.changes, head: attachment.head)
        let closed = Task {
            _ = await connection.closed()
            subscription.finish()
        }
        // SHORTCUT: sources without a change hook (workspace titles, pull request checks) reach the phone when this
        // sweep finds the answer differs. ceiling: a 5 s lag for them. upgrade: call `note` where each of them changes.
        let sweep = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                subscription.checkAll()
            }
        }
        defer {
            closed.cancel()
            sweep.cancel()
            signal.detach(attachment.token)
            subscription.finish()
            if subscriber == id { subscriber = nil }
        }
        let writer = stream.send()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var sent: [MobileChatPush.Topic: Data] = [:]
        var lastWrite: ContinuousClock.Instant?
        do {
            for await _ in subscription.wake {
                guard isAuthorized(peerID), admissions.contains(id) else { return }
                let (changes, checks, head) = subscription.take()
                var extraChecks = checks
                if changes[.list] != nil || changes[.global] != nil {
                    extraChecks.insert(.workspaces)
                }
                let due = changes.map { (topic: $0.key, sequence: Optional($0.value)) }.sorted { $0.sequence ?? 0 < $1.sequence ?? 0 }
                    + extraChecks.subtracting(changes.keys).map { (topic: $0, sequence: nil) }
                for (topic, sequence) in due {
                    let request: MobileChatRequest = switch topic {
                    case .list: .list
                    case .global: .global(.snapshot)
                    case .workspaces: .workspace(.snapshot)
                    }
                    let answer = await response(for: request, peerID: peerID)
                    guard isAuthorized(peerID), admissions.contains(id) else { return }
                    if case .failure(.unauthorized) = answer { return }
                    let body = try encoder.encode(answer)
                    guard sent[topic] != body else { continue }
                    // A difference discovered by the sweep gets a sequence immediately without rebuilding or re-encoding.
                    let effectiveSequence = sequence ?? signal.recordNow(topic)
                    let push = MobileChatPush(epoch: attachment.epoch, sequence: effectiveSequence, topic: topic, response: answer)
                    let frame = try encoder.encode(push)
                    // A snapshot over the limit stays with the phone's fallback poll, which fails the same way.
                    guard frame.count <= MobileChatWire.maximumFrameBytes else { continue }
                    try await writer.writeAll(buf: MobileChatWire.frame(frame))
                    sent[topic] = body
                    lastWrite = .now
                }
                if let lastWrite, ContinuousClock.now - lastWrite < .seconds(MobileChatWire.heartbeatSeconds) { continue }
                let beat = MobileChatPush(epoch: attachment.epoch, sequence: head, topic: nil, response: nil)
                try await writer.writeAll(buf: MobileChatWire.frame(try encoder.encode(beat)))
                lastWrite = .now
            }
        } catch {
            // Connection failures can contain dial strings and peer identifiers.
        }
    }
}
