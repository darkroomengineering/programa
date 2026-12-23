import Foundation
import IrohLib

extension CompanionClient {
    /// Opens a live view of one terminal from its raw output, drawn on the phone. The view shows the lock whenever the
    /// Mac holds the output back, and stays open through it. Cancelling the consumer closes the connection.
    ///
    /// Bytes only come in: the request is the one thing sent on a stream's connection. `onRefused` runs when the Mac no
    /// longer offers streams, and `onAccessRemoved` when this phone isn't paired.
    nonisolated func terminalStream(
        workspaceID: UUID, surfaceID: UUID, title: String, on mac: PairedMac,
        onRefused: @escaping @Sendable () async -> Void, onAccessRemoved: @escaping @Sendable () async -> Void
    ) -> AsyncThrowingStream<LiveTerminalUpdate, any Error> {
        // Only the newest update counts. A slow view skips screens.
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    let request = try JSONEncoder().encode(MobileChatRequest.terminalStream(
                        workspaceID: workspaceID, surfaceID: surfaceID, resume: nil
                    ))
                    while true {
                        let engine = TerminalStreamEngine(surfaceID: surfaceID, title: title) { continuation.yield($0) }
                        let end = try await self.readTerminalStream(request, on: mac, into: engine)
                        switch end {
                        case nil:
                            // A connection that showed nothing is not asked for again without a pause.
                            if await !engine.hasPublished { try await Task.sleep(for: .seconds(1)) }
                        case .disabled:
                            await onRefused()
                            throw CompanionIssue.unreachable
                        case .unavailable where await engine.hasPublished:
                            // The Mac started the terminal's output over. The next answer says whether it is still there.
                            continue
                        case .closed, .unavailable, .other:
                            continuation.yield(.end(.unavailable))
                            continuation.finish()
                            return
                        }
                    }
                } catch {
                    if case CompanionIssue.refused(.unauthorized) = error { await onAccessRemoved() }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One connection, from the request to its end. Returns nil when the phone should ask again at once.
    private nonisolated func readTerminalStream(
        _ request: Data, on mac: PairedMac, into engine: TerminalStreamEngine
    ) async throws -> TerminalStreamFrame.End? {
        let connection = try await connect(to: mac)
        let close: @Sendable () -> Void = { try? connection.close(errorCode: 0, reason: Data()) }
        defer { close() }
        do {
            return try await withTaskCancellationHandler {
                let stream = try await Self.withDeadline(.seconds(15), abort: close) {
                    let stream = try await connection.openBi()
                    let send = stream.send()
                    try await send.writeAll(buf: request)
                    try await send.finish()
                    return stream
                }
                let receive = stream.recv()
                while true {
                    // Three heartbeats. After that the connection is gone, whatever it says.
                    let body = try await Self.withDeadline(.seconds(3 * TerminalStreamWire.heartbeatSeconds), abort: close) {
                        let header = try await receive.readExact(size: UInt32(TerminalStreamWire.headerBytes))
                        return try await receive.readExact(size: UInt32(try TerminalStreamWire.bodyLength(header)))
                    }
                    guard let frame = try TerminalStreamWire.decode(body) else { continue }
                    switch await engine.apply(frame) {
                    case .keepReading: break
                    case .restart: return nil
                    case let .ended(reason): return reason
                    }
                }
            } onCancel: {
                close()
            }
        } catch {
            // The Mac cuts a connection to take back what it had queued: a password prompt opened, or the permission
            // went away. Which one is in the next answer. Until then the terminal is locked.
            if !Task.isCancelled, connection.closeReason()?.contains(TerminalStreamWire.interruptedReason) == true {
                await engine.lock()
                return nil
            }
            await engine.stop()
            throw Self.refusal(error, on: connection)
        }
    }
}
