import Foundation
import IrohLib
import os

extension MobileChatHost {
    private static let liveTerminalTick: Duration = .milliseconds(200)

    /// Streams `LiveTerminalFrame`s for one terminal until the phone disconnects, is revoked, or the terminal ends.
    /// The screen is read off the main thread's typing path: one viewport read per tick, only while a phone watches,
    /// and a frame goes out only when the screen differs from the last one sent. Typing arrives separately, as
    /// `.global(.terminalInput)` requests.
    func serveLiveTerminal(
        stream: BiStream, connection: Connection, id: UUID, peerID: String, workspaceID: UUID, surfaceID requested: UUID?
    ) async {
        // A workspace's focused terminal is resolved once, so a focus change on the Mac never moves what the phone types into.
        var surfaceID = requested
        guard isAuthorized(peerID) else { return }
        if let previous = liveTerminal, let old = connections[previous] {
            try? old.close(errorCode: 0, reason: Data())
        }
        liveTerminal = id
        let gone = OSAllocatedUnfairLock(initialState: false)
        let closed = Task {
            _ = await connection.closed()
            gone.withLock { $0 = true }
        }
        defer {
            closed.cancel()
            if liveTerminal == id { liveTerminal = nil }
        }
        let writer = stream.send()
        let encoder = JSONEncoder()
        var last: LiveTerminalScreen?
        var lastWrite = ContinuousClock.now
        do {
            while !Task.isCancelled, !gone.withLock({ $0 }) {
                guard isAuthorized(peerID), admissions.contains(id) else { return }
                let answer = await response(for: .global(.liveScreen(workspaceID: workspaceID, surfaceID: surfaceID)), peerID: peerID)
                guard isAuthorized(peerID), admissions.contains(id) else { return }
                var frame: LiveTerminalFrame
                switch answer {
                case let .global(.liveTerminal(next)): frame = next
                default: frame = .end(.unavailable)
                }
                if case let .screen(screen) = frame {
                    surfaceID = screen.surfaceID
                    if screen == last {
                        frame = .heartbeat
                    } else {
                        last = screen
                    }
                }
                if case .heartbeat = frame {
                    if ContinuousClock.now - lastWrite >= .seconds(MobileChatWire.heartbeatSeconds / 2) {
                        try await writer.writeAll(buf: MobileChatWire.frame(try encoder.encode(frame)))
                        lastWrite = .now
                    }
                } else {
                    try await writer.writeAll(buf: MobileChatWire.frame(try encoder.encode(frame)))
                    lastWrite = .now
                    if case .end = frame {
                        try await writer.finish()
                        _ = try await writer.stopped()
                        return
                    }
                }
                try await Task.sleep(for: Self.liveTerminalTick)
            }
        } catch {
            // Connection failures can contain dial strings and peer identifiers.
        }
    }
}
