import Foundation
import IrohLib
import os

/// Where a terminal stream's frames go.
protocol TerminalStreamSink: Sendable {
    /// Suspends while the reader is behind. Throws once the reader is gone.
    func write(_ data: Data) async throws
    /// Returns once the reader has everything, or is gone.
    func finish() async throws
    /// Drops whatever was written and not delivered, and makes a waiting `write` throw.
    func disconnect() async
    var isGone: Bool { get }
}

/// Sends one terminal's raw output until the reader leaves, the terminal closes or the source stops allowing it.
///
/// It polls the journal, so the terminal's reader thread never waits for or wakes anything. Each turn makes at most
/// one short call on the main actor, and none while the terminal is quiet, apart from one every `idleCheck`.
struct TerminalStreamLoop {
    static let tick: Duration = .milliseconds(33)
    static let idleCheck: Duration = .milliseconds(100)

    let source: any TerminalStreamSource
    let sink: any TerminalStreamSink
    let resume: TerminalStreamResume?
    let isAuthorized: @Sendable () async -> Bool

    func run() async {
        do { try await send() } catch {
            // The reader is gone. Connection failures can contain dial strings and peer identifiers.
        }
        await source.detach()
    }

    private func send() async throws {
        let clock = ContinuousClock()
        guard var journal = await source.attach() else {
            var reason = TerminalStreamFrame.End.unavailable
            if case let .ended(why) = await source.check(readingCursor: false) { reason = why }
            try await sink.write(TerminalStreamWire.encode(.end(reason)))
            return try await sink.finish()
        }
        let window = journal.window()
        var sender = TerminalStreamSender(
            start: .decide(
                resume: resume.map { ($0.epoch, $0.offset) }, epoch: journal.epoch, oldest: window.oldest, end: window.end
            ),
            epoch: journal.epoch, hasPrimaryScreen: journal.hasPrimaryScreen, now: clock.now
        )
        var lastCheck: ContinuousClock.Instant?

        while !Task.isCancelled, !sink.isGone {
            guard await isAuthorized() else { return await sink.disconnect() }

            var step = TerminalStreamSender.Step()
            if let rows = sender.snapshotRequest(now: clock.now) {
                let (snapshot, renewed) = await source.snapshot(scrollbackRows: rows)
                step = sender.apply(snapshot, now: clock.now)
                if let renewed {
                    journal = renewed
                    renewed.hasPrimaryScreen = sender.hasPrimaryScreen
                }
                lastCheck = clock.now
            } else {
                // The journal first and the main actor second: see `TerminalStreamSender`.
                let offset = sender.readOffset
                let read = offset.map { journal.read(from: $0, max: TerminalStreamWire.maximumContentBytes) }
                var isQuiet = false
                if case .caughtUp = read { isQuiet = true }
                let hasContent = sender.hasPendingContent || (read != nil && !isQuiet)
                if hasContent || lastCheck.map({ clock.now - $0 >= Self.idleCheck }) ?? true {
                    var check = await source.check(readingCursor: isQuiet)
                    if case var .open(screen) = check, let offset, journal.window().end > offset {
                        screen.cursor = nil
                        check = .open(screen)
                    }
                    lastCheck = clock.now
                    step = sender.apply(check, read: read, now: clock.now)
                }
            }

            for frame in step.frames {
                try await deliver(watching: sender.sentContent) { try await sink.write(TerminalStreamWire.encode(frame)) }
            }
            switch step.next {
            case .keepGoing: break
            case .finish: return try await deliver(watching: sender.sentContent) { try await sink.finish() }
            case .disconnect: return await sink.disconnect()
            }
            if !sender.hasPendingContent { try await Task.sleep(for: Self.tick) }
        }
    }

    /// A slow reader can keep a write waiting for as long as it likes. Once terminal bytes may be queued, the checks
    /// go on during it.
    private func deliver(watching: Bool, _ body: () async throws -> Void) async throws {
        guard watching else { return try await body() }
        let watcher = Task {
            while true {
                try await Task.sleep(for: Self.idleCheck)
                switch await source.check(readingCursor: false) {
                case .held(.authPrompt), .held(.passwordPrompt), .ended(.disabled):
                    return await sink.disconnect()
                default:
                    guard await isAuthorized() else { return await sink.disconnect() }
                }
            }
        }
        defer { watcher.cancel() }
        try await body()
    }
}

private final class TerminalStreamConnection: TerminalStreamSink {
    private let connection: Connection
    private let writer: SendStream
    private let gone = OSAllocatedUnfairLock(initialState: false)
    private let closed: Task<Void, Never>

    init(connection: Connection, writer: SendStream) {
        self.connection = connection
        self.writer = writer
        closed = Task { [gone] in
            _ = await connection.closed()
            gone.withLock { $0 = true }
        }
    }

    deinit { closed.cancel() }

    var isGone: Bool { gone.withLock { $0 } }

    func write(_ data: Data) async throws { try await writer.writeAll(buf: data) }

    func finish() async throws {
        try await writer.finish()
        _ = try await writer.stopped()
    }

    /// Closing the connection is what discards the bytes QUIC still queues. Resetting the stream would do it too, but
    /// waits for a blocked write.
    func disconnect() {
        gone.withLock { $0 = true }
        connection.interruptTerminalStream()
    }
}

private extension Connection {
    func interruptTerminalStream() {
        try? close(
            errorCode: TerminalStreamWire.interruptedCode, reason: Data(TerminalStreamWire.interruptedReason.utf8)
        )
    }
}

extension MobileChatHost {
    /// Answers a `.terminalStream` request with `TerminalStreamFrame`s until the phone disconnects or is removed, the
    /// terminal closes, or the permission is turned off. A phone has one such stream at a time.
    func serveTerminalStream(
        stream: BiStream, connection: Connection, id: UUID, peerID: String,
        workspaceID: UUID, surfaceID: UUID, resume: TerminalStreamResume?
    ) async {
        guard isAuthorized(peerID), let pairing = pairedDevice() else { return }
        if let previous = terminalStream, let old = connections[previous] {
            try? old.close(errorCode: 0, reason: Data())
        }
        terminalStream = id
        defer { if terminalStream == id { terminalStream = nil } }
        let source = await terminalSource(pairing.id, workspaceID, surfaceID)
        guard isAuthorized(peerID), admissions.contains(id) else { return }
        let sink = TerminalStreamConnection(connection: connection, writer: stream.send())
        guard let source else {
            try? await sink.write(TerminalStreamWire.encode(.end(.disabled)))
            try? await sink.finish()
            return
        }
        await TerminalStreamLoop(source: source, sink: sink, resume: resume) { [weak self] in
            guard let self else { return false }
            return await self.maySend(to: pairing, on: id)
        }.run()
    }

    private func maySend(to pairing: MobileChatPairing, on id: UUID) -> Bool {
        isAuthorized(pairing.peerID) && pairedDevice() == pairing && admissions.contains(id)
    }

    /// Closes the running stream's connection, with everything it still queues.
    func endTerminalStream() {
        guard let id = terminalStream, let connection = connections[id] else { return }
        terminalStream = nil
        connection.interruptTerminalStream()
    }
}
