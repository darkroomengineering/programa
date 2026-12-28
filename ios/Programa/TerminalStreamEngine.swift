import Foundation

// On the Mac this file is part of the unit tests only, and the rest comes from the app.
#if os(macOS)
#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif
#endif

/// How one connection came to its end, and what to do next.
enum TerminalStreamEnding: Sendable, Equatable {
    /// The Mac cut it to take back what it had queued.
    case interrupted
    /// The phone needs a new snapshot.
    case restart
    case ended(TerminalStreamFrame.End)

    enum Step: Sendable, Equatable {
        case reconnect(after: Duration)
        case refused
        case unavailable
    }

    /// After an interruption the next answer says whether the terminal is locked, so it is asked for at once. Anything
    /// else that keeps happening must not become a loop without a pause.
    func next(hasShownScreen: Bool) -> Step {
        switch self {
        case .interrupted: .reconnect(after: hasShownScreen ? .zero : .seconds(1))
        case .restart: .reconnect(after: .seconds(1))
        case .ended(.disabled): .refused
        // The Mac started the terminal's output over. The next answer says whether it is still there.
        case .ended(.unavailable) where hasShownScreen: .reconnect(after: .seconds(1))
        case .ended: .unavailable
        }
    }
}

/// Reads one connection's stream into a grid, away from the main thread, and publishes what the grid shows at most ten
/// times a second.
actor TerminalStreamEngine {
    enum Next: Sendable, Equatable {
        case keepReading
        /// Ask again on a new connection, for a new snapshot.
        case restart
        case ended(TerminalStreamFrame.End)
    }

    private static let interval: Duration = .milliseconds(100)
    /// Lets the rest of a burst arrive before the first of it is drawn.
    private static let settle: Duration = .milliseconds(15)
    /// How long a program may keep an update of its own unfinished. The Mac's terminal waits as long.
    private static let maximumDrawing: Duration = .seconds(1)
    /// How long the phone may work on one frame. Output that takes longer is made to keep it busy.
    static let frameBudget: Duration = .seconds(2)

    private let surfaceID: UUID
    private let title: String
    private let frameBudget: Duration
    private let publish: @Sendable (LiveTerminalUpdate) -> Void

    private var receiver = TerminalStreamReceiver()
    private var grid: SwiftTermGrid?
    /// False until the snapshot is whole.
    private var isSeeded = false
    private var pending: Task<Void, Never>?
    private var lastPublished: ContinuousClock.Instant?
    /// Whether this connection has shown a screen.
    var hasPublished: Bool { lastPublished != nil }

    init(
        surfaceID: UUID, title: String, frameBudget: Duration = TerminalStreamEngine.frameBudget,
        publish: @escaping @Sendable (LiveTerminalUpdate) -> Void
    ) {
        self.surfaceID = surfaceID
        self.title = title
        self.frameBudget = frameBudget
        self.publish = publish
    }

    /// `isCut` says whether the connection is already gone. Then what is left of the frame is not drawn, and the
    /// caller learns why from its next read.
    func apply(_ frame: TerminalStreamFrame, isCut: @Sendable () -> Bool = { false }) -> Next {
        let deadline = ContinuousClock.now + frameBudget
        for action in receiver.apply(frame) {
            switch action {
            case let .reset(columns, rows):
                pending?.cancel()
                pending = nil
                grid = SwiftTermGrid(columns: columns, rows: rows)
                isSeeded = false
            case let .feed(bytes):
                let isWhole = grid?.feed(bytes) { !isCut() && !Task.isCancelled && ContinuousClock.now < deadline }
                guard isWhole == false else { continue }
                stop()
                return isCut() || Task.isCancelled ? .keepReading : .restart
            case .hold(.resizing):
                // Lasts a moment and ends in a snapshot. The last screen is still one the Mac showed.
                pending?.cancel()
                pending = nil
            case .hold:
                lock()
            case let .end(reason):
                stop()
                return .ended(reason)
            case .restart:
                stop()
                return .restart
            }
        }
        guard receiver.resumePoint != nil, let grid else { return .keepReading }
        if !isSeeded {
            isSeeded = true
            grid.finishSnapshot()
        }
        if grid.isWornOut {
            stop()
            return .restart
        }
        if frame != .heartbeat { publishSoon() }
        return .keepReading
    }

    /// Replaces the screen with the lock. Nothing read before this is shown after it.
    func lock() {
        stop()
        publish(.locked)
    }

    /// Forgets the grid. No screen is published after this.
    func stop() {
        pending?.cancel()
        pending = nil
        grid = nil
    }

    private func publishSoon() {
        guard pending == nil else { return }
        let clock = ContinuousClock()
        let now = clock.now
        let due = max(now + Self.settle, lastPublished.map { $0 + Self.interval } ?? now)
        pending = Task {
            try? await Task.sleep(until: due, clock: clock)
            while !Task.isCancelled, grid?.isDrawing == true, clock.now < now + Self.maximumDrawing {
                try? await Task.sleep(for: Self.settle)
            }
            // Canceled tasks were replaced or must not show anything, and leave `pending` alone.
            guard !Task.isCancelled, let grid else { return }
            pending = nil
            lastPublished = clock.now
            publish(.screen(grid.grid().screen(surfaceID: surfaceID, title: title, palette: grid.palette)))
        }
    }
}
