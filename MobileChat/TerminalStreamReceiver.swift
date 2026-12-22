import Foundation

/// The phone's side of a terminal stream: turns frames into work for the terminal engine, and remembers across
/// connections how much output the engine has applied. Bytes reach the engine once, in order and without a gap, or the
/// receiver asks for a new connection that starts from a snapshot.
nonisolated struct TerminalStreamReceiver: Sendable, Equatable {
    enum Action: Sendable, Equatable {
        /// Start a new engine with stock settings and this grid. Discard what the old one showed.
        case reset(columns: Int, rows: Int)
        case feed(Data)
        /// The Mac sends nothing for now. What the engine shows is out of date.
        case hold(TerminalStreamFrame.Hold)
        case end(TerminalStreamFrame.End)
        /// The frames don't add up. Close the connection and ask again with `resumePoint`, which is now nil.
        case restart
    }

    private enum State: Sendable, Equatable {
        case empty
        case seeding(epoch: UUID, offset: UInt64, remaining: Int)
        case live(TerminalStreamResume)
        case ended
    }

    private var state = State.empty
    /// The epoch the current connection named last.
    private var announced: UUID?

    /// What to send with the next request. Nil asks for a snapshot.
    var resumePoint: TerminalStreamResume? {
        if case let .live(point) = state { return point }
        return nil
    }

    /// Call when a connection ends, however it ends. A half-received seed is worth nothing.
    mutating func disconnected() {
        announced = nil
        switch state {
        case .seeding, .ended: state = .empty
        case .empty, .live: break
        }
    }

    mutating func apply(_ frame: TerminalStreamFrame) -> [Action] {
        switch (frame, state) {
        case (_, .ended):
            return []

        case let (.hello(version, epoch), _):
            guard version == TerminalStreamWire.version else {
                // Asking again would only get the same answer.
                state = .ended
                return [.end(.unavailable)]
            }
            announced = epoch
            return []

        case let (.resumed(offset), .live(point)):
            guard announced == point.epoch, offset == point.offset else { return restart() }
            return []

        case let (.snapshot(offset, columns, rows, seedBytes), _):
            guard let announced else { return restart() }
            state = seedBytes == 0
                ? .live(.init(epoch: announced, offset: offset))
                : .seeding(epoch: announced, offset: offset, remaining: Int(seedBytes))
            return [.reset(columns: Int(columns), rows: Int(rows))]

        case let (.seed(bytes), .seeding(epoch, offset, remaining)):
            guard bytes.count <= remaining else { return restart() }
            state = bytes.count == remaining
                ? .live(.init(epoch: epoch, offset: offset))
                : .seeding(epoch: epoch, offset: offset, remaining: remaining - bytes.count)
            return [.feed(bytes)]

        case let (.data(offset, bytes), .live(point)):
            let (end, overflow) = offset.addingReportingOverflow(UInt64(bytes.count))
            guard !overflow, announced == point.epoch, offset <= point.offset else { return restart() }
            guard end > point.offset else { return [] }
            state = .live(.init(epoch: point.epoch, offset: end))
            return [.feed(Data(bytes.dropFirst(Int(point.offset - offset))))]

        case let (.hold(reason), _):
            state = .empty
            return [.hold(reason)]

        case (.heartbeat, _):
            return []

        case let (.end(reason), _):
            state = .ended
            return [.end(reason)]

        case (.resumed, _), (.seed, _), (.data, _):
            return restart()
        }
    }

    private mutating func restart() -> [Action] {
        state = .empty
        announced = nil
        return [.restart]
    }
}
