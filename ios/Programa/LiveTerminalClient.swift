import Foundation
import IrohLib

extension CompanionClient {
    /// Opens a live view of one terminal: the Mac pushes its screen on one stream, and each input goes as its own
    /// request, in order. Cancelling the stream's consumer closes the connection, which ends the Mac's side.
    /// `onAccessRemoved` runs when the Mac ends the view because this phone isn't paired.
    nonisolated func liveTerminal(
        workspaceID: UUID, surfaceID: UUID?, on mac: PairedMac, onAccessRemoved: @escaping @Sendable () async -> Void
    ) -> AsyncThrowingStream<LiveTerminalUpdate, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try JSONEncoder().encode(MobileChatRequest.liveTerminal(workspaceID: workspaceID, surfaceID: surfaceID))
                    let connection = try await self.connect(to: mac)
                    defer { try? connection.close(errorCode: 0, reason: Data()) }
                    let close: @Sendable () -> Void = { try? connection.close(errorCode: 0, reason: Data()) }
                    do {
                        try await withTaskCancellationHandler {
                            let stream = try await Self.withDeadline(.seconds(15), abort: close) {
                                let stream = try await connection.openBi()
                                let send = stream.send()
                                try await send.writeAll(buf: request)
                                try await send.finish()
                                return stream
                            }
                            let receive = stream.recv()
                            while true {
                                let body = try await Self.withDeadline(.seconds(25), abort: close) {
                                    let length = MobileChatWire.frameLength(try await receive.readExact(size: 4))
                                    guard length > 0, length <= MobileChatWire.maximumFrameBytes else {
                                        throw CompanionIssue.unexpectedReply
                                    }
                                    return try await receive.readExact(size: UInt32(length))
                                }
                                switch try JSONDecoder().decode(LiveTerminalFrame.self, from: body) {
                                case let .screen(screen): continuation.yield(.screen(screen))
                                case .heartbeat: break
                                case let .end(reason):
                                    continuation.yield(.end(reason))
                                    continuation.finish()
                                    return
                                }
                            }
                        } onCancel: {
                            close()
                        }
                    } catch {
                        throw Self.refusal(error, on: connection)
                    }
                } catch {
                    if case CompanionIssue.refused(.unauthorized) = error { await onAccessRemoved() }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
