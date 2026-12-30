import Foundation

/// Tracks whether the output read so far leaves the terminal on its alternate screen. It understands just enough of
/// the byte stream for that: `CSI ? ... h` and `CSI ? ... l` with mode 47, 1047 or 1049, and a full reset.
struct TerminalStreamAlternateScreen: Equatable {
    private enum State: Equatable {
        case ground, escape, control
        case privateModes(value: Int, matched: Bool)
    }

    private(set) var isActive: Bool
    private var state = State.ground

    init(isActive: Bool = false) {
        self.isActive = isActive
    }

    /// Returns how many bytes of `bytes` lead up to and include the first switch back to the primary screen, or nil
    /// when there is none.
    mutating func read(_ bytes: Data) -> Int? {
        bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int? in
            guard let base = buffer.baseAddress else { return nil }
            var left: Int?
            var index = 0
            while index < buffer.count {
                // Only ESC can leave ground. A sequence split across reads still needs every byte.
                if case .ground = state, buffer[index] != 0x1B {
                    guard let escape = memchr(base + index, 0x1B, buffer.count - index) else { break }
                    index = base.distance(to: escape)
                }
                let active = step(buffer[index])
                index += 1
                guard let active else { continue }
                if isActive, !active, left == nil { left = index }
                isActive = active
            }
            return left
        }
    }

    /// Returns the screen a byte switches to, when it completes a switch.
    private mutating func step(_ byte: UInt8) -> Bool? {
        if byte == 0x1B {
            state = .escape
            return nil
        }
        switch (state, byte) {
        case (.ground, _):
            return nil
        case (.escape, UInt8(ascii: "[")):
            state = .control
            return nil
        case (.escape, UInt8(ascii: "c")):
            state = .ground
            return false
        case (.control, UInt8(ascii: "?")):
            state = .privateModes(value: 0, matched: false)
            return nil
        case let (.privateModes(value, matched), UInt8(ascii: "0")...UInt8(ascii: "9")):
            state = .privateModes(value: min(value * 10 + Int(byte - UInt8(ascii: "0")), 100_000), matched: matched)
            return nil
        case let (.privateModes(value, matched), UInt8(ascii: ";")):
            state = .privateModes(value: 0, matched: matched || Self.isSwitch(value))
            return nil
        case let (.privateModes(value, matched), UInt8(ascii: "h")), let (.privateModes(value, matched), UInt8(ascii: "l")):
            state = .ground
            return matched || Self.isSwitch(value) ? byte == UInt8(ascii: "h") : nil
        case (.privateModes, 0..<0x20), (.control, 0..<0x20):
            // Control characters run inside a sequence without ending it, except cancel and substitute.
            if byte == 0x18 || byte == 0x1A { state = .ground }
            return nil
        default:
            state = .ground
            return nil
        }
    }

    private static func isSwitch(_ mode: Int) -> Bool {
        mode == 47 || mode == 1047 || mode == 1049
    }
}

/// What the main actor says about a watched terminal.
enum TerminalStreamCheck: Equatable {
    struct Screen: Equatable {
        struct Cursor: Equatable {
            let x: Double
            let y: Double
        }

        let columns: UInt16
        let rows: UInt16
        /// Nil unless the check asked for it and nothing was printed since the journal was read.
        var cursor: Cursor?
    }

    case open(Screen)
    /// Nothing may leave the Mac.
    case held(TerminalStreamFrame.Hold)
    case ended(TerminalStreamFrame.End)
}

/// The screen as terminal bytes, and the offset of the first output byte it doesn't reflect.
struct TerminalStreamSeed: Equatable {
    let epoch: UUID
    let offset: UInt64
    let screen: TerminalStreamCheck.Screen
    let bytes: Data
}

enum TerminalStreamSnapshot: Equatable {
    case ready(TerminalStreamSeed)
    /// The terminal is between two consistent states. Nothing was formatted.
    case notReady
    /// The journal no longer holds the output after the snapshot.
    case stale
    /// The seed is over the size limit.
    case tooLarge
    case refused(TerminalStreamCheck)
}

/// The Mac's side of a terminal stream, without a network, a terminal or a clock. The caller reads the journal first
/// and asks the main actor second, then hands both over: output is sent only when the check that allows it is newer
/// than the output.
struct TerminalStreamSender {
    typealias Instant = ContinuousClock.Instant

    enum Next: Equatable {
        case keepGoing
        /// Send the frames, then finish the stream.
        case finish
        /// Close the connection at once, so nothing it still queues leaves the Mac.
        case disconnect
    }

    struct Step: Equatable {
        var frames: [TerminalStreamFrame] = []
        var next = Next.keepGoing
    }

    static let scrollbackRows = [1000, 250, 0]
    static let snapshotInterval: Duration = .seconds(1)
    static let snapshotRetry: Duration = .milliseconds(100)
    static let snapshotPatience: Duration = .seconds(5)
    static let resizeSettle: Duration = .milliseconds(150)
    static let heartbeat: Duration = .seconds(TerminalStreamWire.heartbeatSeconds)

    /// Whether the phone's engine holds the primary screen's contents. A snapshot of the alternate screen lacks them.
    private struct Screens: Equatable {
        var alternate: TerminalStreamAlternateScreen
        var hasPrimary: Bool
    }

    /// The cursor while nothing is printed. It moves without output when the screen is cleared or reset by hand.
    private enum Quiet: Equatable {
        /// The terminal may still be parsing the last output.
        case settling(since: Instant)
        case settled(TerminalStreamCheck.Screen.Cursor)
    }

    private struct Live: Equatable {
        var cursor: UInt64
        var screens: Screens
        var quiet: Quiet
    }

    private enum State: Equatable {
        case starting(TerminalStreamStart, epoch: UUID)
        case held(TerminalStreamFrame.Hold)
        case resizing(columns: UInt16, rows: UInt16, since: Instant)
        /// A snapshot counts only when it reflects the output before `atLeast`.
        case snapshotting(next: Instant, giveUp: Instant, atLeast: UInt64)
        case seeding(TerminalStreamSeed, sent: Int, Screens)
        case live(Live, columns: UInt16, rows: UInt16)
        case ended
    }

    private var state: State
    private var lastSnapshot: Instant?
    private let resumesWithPrimary: Bool
    private var lastFrame: Instant
    private var rowsIndex = 0
    /// Whether terminal bytes were handed to this connection, which may still queue them.
    private(set) var sentContent = false

    /// `hasPrimaryScreen` says it of the epoch a phone resumes in.
    init(start: TerminalStreamStart, epoch: UUID, hasPrimaryScreen: Bool, now: Instant) {
        state = .starting(start, epoch: epoch)
        resumesWithPrimary = hasPrimaryScreen
        lastFrame = now
    }

    /// Where to read the journal from, or nil when its bytes aren't wanted now.
    var readOffset: UInt64? {
        if case let .live(live, _, _) = state { return live.cursor }
        return nil
    }

    /// Whether the last snapshot sent has the primary screen's contents.
    var hasPrimaryScreen: Bool {
        switch state {
        case let .seeding(_, _, screens): screens.hasPrimary
        case let .live(live, _, _): live.screens.hasPrimary
        case .starting, .held, .resizing, .snapshotting, .ended: true
        }
    }

    /// Whether the next step can send terminal bytes without waiting for the journal.
    var hasPendingContent: Bool {
        if case .seeding = state { return true }
        return false
    }

    /// The scrollback to ask a snapshot for, or nil when none is due.
    func snapshotRequest(now: Instant) -> Int? {
        guard case let .snapshotting(next, _, _) = state, now >= next else { return nil }
        return Self.scrollbackRows[rowsIndex]
    }

    mutating func apply(_ check: TerminalStreamCheck, read: TerminalStreamJournal.ReadResult?, now: Instant) -> Step {
        let screen: TerminalStreamCheck.Screen
        switch check {
        case let .open(value): screen = value
        case .held, .ended: return stop(check, now: now)
        }

        switch state {
        case let .starting(.resume(offset), epoch):
            state = .live(
                // An epoch without the primary screen is still on the alternate one.
                Live(
                    cursor: offset,
                    screens: Screens(alternate: .init(isActive: !resumesWithPrimary), hasPrimary: resumesWithPrimary),
                    quiet: .settling(since: now)
                ),
                columns: screen.columns, rows: screen.rows
            )
            return emit([.hello(version: TerminalStreamWire.version, epoch: epoch), .resumed(offset: offset)], now: now)

        case .starting(.snapshot, _), .held:
            requestSnapshot(now: now)
            return idle(now: now)

        case let .resizing(columns, rows, since):
            if columns != screen.columns || rows != screen.rows {
                state = .resizing(columns: screen.columns, rows: screen.rows, since: now)
            } else if now - since >= Self.resizeSettle {
                requestSnapshot(now: now)
            }
            return idle(now: now)

        case .snapshotting:
            return idle(now: now)

        case let .seeding(seed, sent, screens):
            guard seed.screen.columns == screen.columns, seed.screen.rows == screen.rows else {
                return resize(to: screen, now: now)
            }
            let chunk = seed.bytes.dropFirst(sent).prefix(TerminalStreamWire.maximumContentBytes)
            state = sent + chunk.count < seed.bytes.count
                ? .seeding(seed, sent: sent + chunk.count, screens) : seeded(seed, screens, now: now)
            sentContent = true
            return emit([.seed(Data(chunk))], now: now)

        case .live(let live, let columns, let rows):
            guard columns == screen.columns, rows == screen.rows else { return resize(to: screen, now: now) }
            return advance(live, screen: screen, read: read, now: now)

        case .ended:
            return Step(next: .finish)
        }
    }

    mutating func apply(_ snapshot: TerminalStreamSnapshot, now: Instant) -> Step {
        guard case let .snapshotting(_, giveUp, atLeast) = state else { return Step() }
        func retry(after delay: Duration) -> State {
            .snapshotting(next: now + delay, giveUp: giveUp, atLeast: atLeast)
        }
        switch snapshot {
        case let .refused(check):
            return stop(check, now: now)

        case let .ready(seed) where seed.offset >= atLeast:
            guard seed.bytes.count <= TerminalStreamWire.maximumSeedBytes else { return end(.unavailable, now: now) }
            lastSnapshot = now
            var alternate = TerminalStreamAlternateScreen()
            _ = alternate.read(seed.bytes)
            let screens = Screens(alternate: alternate, hasPrimary: !alternate.isActive)
            state = seed.bytes.isEmpty ? seeded(seed, screens, now: now) : .seeding(seed, sent: 0, screens)
            return emit([
                .hello(version: TerminalStreamWire.version, epoch: seed.epoch),
                .snapshot(
                    offset: seed.offset, columns: seed.screen.columns, rows: seed.screen.rows,
                    seedBytes: UInt32(seed.bytes.count)
                ),
            ], now: now)

        case .tooLarge where rowsIndex + 1 < Self.scrollbackRows.count:
            rowsIndex += 1
            state = retry(after: Self.snapshotRetry)
            return Step()

        case .tooLarge:
            return end(.unavailable, now: now)

        case .ready, .stale, .notReady:
            guard now < giveUp else { return end(.unavailable, now: now) }
            // A refusal costs nothing; a snapshot that came out unusable was formatted under the terminal's lock.
            state = retry(after: snapshot == .notReady ? Self.snapshotRetry : Self.snapshotInterval)
            return Step()
        }
    }

    private mutating func advance(
        _ live: Live, screen: TerminalStreamCheck.Screen, read: TerminalStreamJournal.ReadResult?, now: Instant
    ) -> Step {
        var live = live
        switch read {
        case let .bytes(bytes, next):
            let left = live.screens.alternate.read(bytes)
            if !live.screens.hasPrimary, let left {
                requestSnapshot(now: now, atLeast: live.cursor + UInt64(left))
                return idle(now: now)
            }
            let offset = live.cursor
            live.cursor = next
            live.quiet = .settling(since: now)
            state = .live(live, columns: screen.columns, rows: screen.rows)
            sentContent = true
            return emit([.data(offset: offset, bytes)], now: now)

        case .overrun:
            requestSnapshot(now: now)
            return idle(now: now)

        case .caughtUp:
            guard let cursor = screen.cursor else { return idle(now: now) }
            switch live.quiet {
            case let .settling(since) where now - since >= Self.resizeSettle:
                live.quiet = .settled(cursor)
                state = .live(live, columns: screen.columns, rows: screen.rows)
            case let .settled(before) where before != cursor:
                requestSnapshot(now: now)
            case .settling, .settled:
                break
            }
            return idle(now: now)

        case nil:
            return idle(now: now)
        }
    }

    private func seeded(_ seed: TerminalStreamSeed, _ screens: Screens, now: Instant) -> State {
        .live(
            Live(
                cursor: seed.offset, screens: screens,
                quiet: seed.screen.cursor.map(Quiet.settled) ?? .settling(since: now)
            ),
            columns: seed.screen.columns, rows: seed.screen.rows
        )
    }

    private mutating func resize(to screen: TerminalStreamCheck.Screen, now: Instant) -> Step {
        state = .resizing(columns: screen.columns, rows: screen.rows, since: now)
        return emit([.hold(.resizing)], now: now)
    }

    private mutating func requestSnapshot(now: Instant, atLeast: UInt64 = 0) {
        let next = max(now, lastSnapshot.map { $0 + Self.snapshotInterval } ?? now)
        state = .snapshotting(next: next, giveUp: next + Self.snapshotPatience, atLeast: atLeast)
    }

    private mutating func stop(_ check: TerminalStreamCheck, now: Instant) -> Step {
        switch check {
        case .open:
            return Step()
        case let .held(reason):
            if case .held(reason) = state { return idle(now: now) }
            guard !sentContent else { return disconnect() }
            state = .held(reason)
            return emit([.hold(reason)], now: now)
        case .ended(.disabled) where sentContent:
            return disconnect()
        case let .ended(reason):
            return end(reason, now: now)
        }
    }

    private mutating func disconnect() -> Step {
        state = .ended
        return Step(next: .disconnect)
    }

    private mutating func end(_ reason: TerminalStreamFrame.End, now: Instant) -> Step {
        state = .ended
        lastFrame = now
        return Step(frames: [.end(reason)], next: .finish)
    }

    private mutating func emit(_ frames: [TerminalStreamFrame], now: Instant) -> Step {
        lastFrame = now
        return Step(frames: frames)
    }

    private mutating func idle(now: Instant) -> Step {
        guard now - lastFrame >= Self.heartbeat else { return Step() }
        return emit([.heartbeat], now: now)
    }
}
