import Foundation
import IrohLib

extension CompanionClient {
    /// The frames the Mac pushes on a `.subscribe` stream of its own connection. The sequence ends with an error when
    /// the stream breaks or stays silent past the Mac's heartbeat, and with no error when the Mac closes it.
    nonisolated func pushes(
        resuming cursor: (epoch: UUID, sequence: Int64)?, on mac: PairedMac
    ) -> AsyncThrowingStream<MobileChatPush, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try JSONEncoder().encode(
                        MobileChatRequest.subscribe(epoch: cursor?.epoch, after: cursor?.sequence)
                    )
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
                                continuation.yield(try JSONDecoder().decode(MobileChatPush.self, from: body))
                            }
                        } onCancel: {
                            close()
                        }
                    } catch {
                        throw Self.refusal(error, on: connection)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
