import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The Mac's side of the stream as decisions: what goes out for each thing the terminal and the main actor say.
final class TerminalStreamSenderTests: XCTestCase {
    private typealias Sender = TerminalStreamSender
    private typealias Screen = TerminalStreamCheck.Screen

    private let epoch = UUID()
    private let start = ContinuousClock.now
    private let screen = Screen(columns: 80, rows: 24, cursor: nil)

    private func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

    private func seed(
        _ text: String = "screen", offset: UInt64 = 100, columns: UInt16 = 80, cursor: Screen.Cursor? = nil
    ) -> TerminalStreamSeed {
        .init(
            epoch: epoch, offset: offset, screen: Screen(columns: columns, rows: 24, cursor: cursor), bytes: Data(text.utf8)
        )
    }

    private func bytes(_ text: String, from offset: UInt64 = 100) -> TerminalStreamJournal.ReadResult {
        .bytes(Data(text.utf8), next: offset + UInt64(text.utf8.count))
    }

    private func waiting() -> Sender {
        var sender = Sender(start: .snapshot, epoch: epoch, hasPrimaryScreen: true, now: start)
        XCTAssertEqual(sender.apply(.open(screen), read: nil, now: start), .init())
        XCTAssertEqual(sender.snapshotRequest(now: start), 1000)
        return sender
    }

    /// A sender whose phone has the whole seed, at `start`.
    private func live(_ seed: TerminalStreamSeed? = nil) -> Sender {
        let seed = seed ?? self.seed()
        var sender = waiting()
        _ = sender.apply(.ready(seed), now: start)
        while sender.hasPendingContent { _ = sender.apply(.open(seed.screen), read: nil, now: start) }
        XCTAssertEqual(sender.readOffset, seed.offset)
        return sender
    }

    func testSnapshotGoesOutInCheckedChunksAndThenDataContinuesFromItsOffset() {
        let limit = TerminalStreamWire.maximumContentBytes
        let text = String(repeating: "x", count: limit) + "tail"
        var sender = waiting()
        XCTAssertEqual(sender.apply(.ready(seed(text)), now: start).frames, [
            .hello(version: 1, epoch: epoch),
            .snapshot(offset: 100, columns: 80, rows: 24, seedBytes: UInt32(text.utf8.count)),
        ])
        XCTAssertNil(sender.readOffset)
        XCTAssertEqual(sender.apply(.open(screen), read: nil, now: start).frames, [.seed(Data(text.utf8.prefix(limit)))])
        XCTAssertEqual(sender.apply(.open(screen), read: nil, now: start).frames, [.seed(Data("tail".utf8))])
        XCTAssertFalse(sender.hasPendingContent)
        XCTAssertEqual(sender.readOffset, 100)
        XCTAssertEqual(
            sender.apply(.open(screen), read: bytes("hello"), now: at(33)).frames, [.data(offset: 100, Data("hello".utf8))]
        )
        XCTAssertEqual(sender.readOffset, 105)
    }

    func testAResumePointContinuesWithoutASnapshot() {
        var sender = Sender(start: .resume(from: 40), epoch: epoch, hasPrimaryScreen: true, now: start)
        XCTAssertEqual(
            sender.apply(.open(screen), read: nil, now: start).frames, [.hello(version: 1, epoch: epoch), .resumed(offset: 40)]
        )
        XCTAssertEqual(sender.readOffset, 40)
        XCTAssertEqual(sender.apply(.open(screen), read: bytes("a", from: 40), now: at(33)).frames, [.data(offset: 40, Data("a".utf8))])
    }

    /// Programa's shell integration leaves the alternate screen at every prompt, whether or not a program was on it.
    func testAPromptAfterAResumeCostsASnapshotOnlyWithoutThePrimaryScreen() {
        for hasPrimary in [true, false] {
            var sender = Sender(start: .resume(from: 40), epoch: epoch, hasPrimaryScreen: hasPrimary, now: start)
            _ = sender.apply(.open(screen), read: nil, now: start)
            let step = sender.apply(.open(screen), read: bytes("\u{1b}7\u{1b}[?1049l$ ", from: 40), now: at(33))
            XCTAssertEqual(step.frames.count, hasPrimary ? 1 : 0)
            XCTAssertEqual(sender.snapshotRequest(now: at(33)), hasPrimary ? nil : 1000)
        }
    }

    func testASnapshotKnowsWhetherItHasThePrimaryScreen() {
        XCTAssertTrue(live().hasPrimaryScreen)
        XCTAssertFalse(live(seed("\u{1b}[?1049hvim")).hasPrimaryScreen)
    }

    // MARK: Holds

    func testBytesReadBeforeAHoldIsSeenAreNotSentAndTheQueueIsDropped() {
        for hold in [TerminalStreamFrame.Hold.passwordPrompt, .authPrompt] {
            var sender = live()
            let step = sender.apply(.held(hold), read: bytes("secret"), now: at(33))
            XCTAssertEqual(step, .init(frames: [], next: .disconnect))
            XCTAssertNil(sender.readOffset)
        }
    }

    func testAHoldInsideASeedDropsTheRest() {
        var sender = waiting()
        _ = sender.apply(.ready(seed(String(repeating: "x", count: TerminalStreamWire.maximumContentBytes + 1))), now: start)
        _ = sender.apply(.open(screen), read: nil, now: start)
        XCTAssertEqual(sender.apply(.held(.passwordPrompt), read: nil, now: start), .init(frames: [], next: .disconnect))
        XCTAssertFalse(sender.hasPendingContent)
    }

    func testAPhoneThatConnectsDuringAHoldHearsWhyAndGetsASnapshotAfterIt() {
        // The resume point is worth nothing after a hold.
        for start in [TerminalStreamStart.snapshot, .resume(from: 40)] {
            var sender = Sender(start: start, epoch: epoch, hasPrimaryScreen: true, now: self.start)
            XCTAssertEqual(
                sender.apply(.held(.passwordPrompt), read: nil, now: self.start), .init(frames: [.hold(.passwordPrompt)])
            )
            XCTAssertEqual(sender.apply(.held(.passwordPrompt), read: nil, now: at(100)), .init())
            XCTAssertNil(sender.snapshotRequest(now: at(100)))
            XCTAssertNil(sender.readOffset)
            XCTAssertEqual(sender.apply(.held(.authPrompt), read: nil, now: at(200)).frames, [.hold(.authPrompt)])
            XCTAssertEqual(sender.apply(.open(screen), read: nil, now: at(300)), .init())
            XCTAssertEqual(sender.snapshotRequest(now: at(300)), 1000)
        }
    }

    func testASnapshotRefusedByAHoldSendsNothingOfIt() {
        var sender = waiting()
        XCTAssertEqual(sender.apply(.refused(.held(.passwordPrompt)), now: start), .init(frames: [.hold(.passwordPrompt)]))
        XCTAssertNil(sender.snapshotRequest(now: at(5000)))
    }

    // MARK: Endings

    func testTurningThePermissionOffDropsWhatIsQueued() {
        var running = live()
        XCTAssertEqual(running.apply(.ended(.disabled), read: bytes("x"), now: at(33)), .init(frames: [], next: .disconnect))
        var fresh = Sender(start: .snapshot, epoch: epoch, hasPrimaryScreen: true, now: start)
        XCTAssertEqual(
            fresh.apply(.ended(.disabled), read: nil, now: start), .init(frames: [.end(.disabled)], next: .finish)
        )
    }

    func testAClosedTerminalFinishesTheStream() {
        var sender = live()
        XCTAssertEqual(
            sender.apply(.ended(.closed), read: nil, now: at(33)), .init(frames: [.end(.closed)], next: .finish)
        )
        XCTAssertNil(sender.readOffset)
        XCTAssertNil(sender.snapshotRequest(now: at(5000)))
    }

    // MARK: Snapshots

    func testAnOverrunBecomesASnapshotAtMostOnceASecond() {
        var sender = live()
        let overrun = TerminalStreamJournal.ReadResult.overrun(oldest: 5_000, end: 9_000)
        XCTAssertEqual(sender.apply(.open(screen), read: overrun, now: at(200)), .init())
        XCTAssertNil(sender.readOffset, "nothing is read across the gap")
        XCTAssertNil(sender.snapshotRequest(now: at(999)))
        XCTAssertEqual(sender.snapshotRequest(now: at(1000)), 1000)
    }

    func testARefusedSnapshotIsRetriedAndThenGivenUp() {
        var sender = waiting()
        XCTAssertEqual(sender.apply(.notReady, now: start), .init())
        XCTAssertNil(sender.snapshotRequest(now: at(99)))
        XCTAssertEqual(sender.snapshotRequest(now: at(100)), 1000)
        XCTAssertEqual(sender.apply(.notReady, now: at(4999)), .init())
        XCTAssertEqual(sender.apply(.notReady, now: at(5000)), .init(frames: [.end(.unavailable)], next: .finish))
    }

    func testAStaleSnapshotIsRetriedAtTheSlowerRate() {
        var sender = waiting()
        XCTAssertEqual(sender.apply(.stale, now: start), .init())
        XCTAssertNil(sender.snapshotRequest(now: at(999)))
        XCTAssertEqual(sender.snapshotRequest(now: at(1000)), 1000)
    }

    func testAnOversizedSnapshotAsksForFewerRows() {
        var sender = waiting()
        for (index, rows) in [250, 0].enumerated() {
            XCTAssertEqual(sender.apply(.tooLarge, now: at(index * 100)), .init())
            XCTAssertEqual(sender.snapshotRequest(now: at((index + 1) * 100)), rows)
        }
        XCTAssertEqual(sender.apply(.tooLarge, now: at(300)), .init(frames: [.end(.unavailable)], next: .finish))
    }

    func testAnEmptyScreenNeedsNoSeedFrame() {
        var sender = waiting()
        _ = sender.apply(.ready(seed("")), now: start)
        XCTAssertFalse(sender.hasPendingContent)
        XCTAssertEqual(sender.readOffset, 100)
    }

    // MARK: Changes that print nothing

    func testAResizeStormEndsInOneSnapshotOfTheLastSize() {
        var sender = live()
        func resized(_ columns: UInt16) -> TerminalStreamCheck { .open(.init(columns: columns, rows: 24, cursor: nil)) }
        XCTAssertEqual(sender.apply(resized(90), read: bytes("x"), now: at(1000)).frames, [.hold(.resizing)])
        for step in 1...10 {
            XCTAssertEqual(sender.apply(resized(90 + UInt16(step)), read: nil, now: at(1000 + step * 100)), .init())
            XCTAssertNil(sender.snapshotRequest(now: at(1000 + step * 100)))
        }
        XCTAssertEqual(sender.apply(resized(100), read: nil, now: at(2149)), .init())
        XCTAssertNil(sender.snapshotRequest(now: at(2149)))
        XCTAssertEqual(sender.apply(resized(100), read: nil, now: at(2150)), .init())
        XCTAssertEqual(sender.snapshotRequest(now: at(2150)), 1000)
    }

    func testAResizeInsideASeedAbandonsIt() {
        var sender = waiting()
        _ = sender.apply(.ready(seed()), now: start)
        let step = sender.apply(.open(.init(columns: 90, rows: 24, cursor: nil)), read: nil, now: at(10))
        XCTAssertEqual(step.frames, [.hold(.resizing)])
        XCTAssertFalse(sender.hasPendingContent)
    }

    func testACursorThatMovesWithoutOutputIsASnapshot() {
        let before = Screen.Cursor(x: 10, y: 200), after = Screen.Cursor(x: 10, y: 20)
        func check(_ cursor: Screen.Cursor?) -> TerminalStreamCheck { .open(.init(columns: 80, rows: 24, cursor: cursor)) }
        let quiet = TerminalStreamJournal.ReadResult.caughtUp(end: 100)

        var cleared = live(seed(cursor: before))
        _ = cleared.apply(check(before), read: quiet, now: at(1100))
        XCTAssertEqual(cleared.readOffset, 100)
        _ = cleared.apply(check(nil), read: quiet, now: at(1200))
        XCTAssertEqual(cleared.readOffset, 100, "output arrived while the cursor was read")
        _ = cleared.apply(check(after), read: quiet, now: at(1300))
        XCTAssertEqual(cleared.snapshotRequest(now: at(1300)), 1000)

        // The terminal parses output after the journal has it, so the cursor may still move for a moment.
        var printing = live(seed(cursor: before))
        _ = printing.apply(check(nil), read: bytes("hi"), now: at(1100))
        let printed = TerminalStreamJournal.ReadResult.caughtUp(end: 102)
        _ = printing.apply(check(before), read: printed, now: at(1133))
        _ = printing.apply(check(after), read: printed, now: at(1300))
        _ = printing.apply(check(after), read: printed, now: at(1400))
        XCTAssertEqual(printing.readOffset, 102)
        _ = printing.apply(check(before), read: printed, now: at(1500))
        XCTAssertNil(printing.readOffset)
    }

    func testLeavingAnAlternateScreenThePhoneSawFirstIsASnapshot() {
        var sender = live(seed("\u{1b}[?1049hvim"))
        XCTAssertEqual(sender.apply(.open(screen), read: bytes("typing"), now: at(1000)).frames.count, 1)
        let step = sender.apply(.open(screen), read: bytes("bye\u{1b}[?1049l$ ", from: 106), now: at(1033))
        XCTAssertEqual(step, .init(), "the chunk that leaves is not sent")
        XCTAssertEqual(sender.snapshotRequest(now: at(1033)), 1000)
        // The terminal has not parsed the switch yet.
        _ = sender.apply(.ready(seed("\u{1b}[?1049hvim", offset: 106)), now: at(1033))
        XCTAssertFalse(sender.hasPendingContent)
        XCTAssertNotNil(sender.snapshotRequest(now: at(2033)))
        XCTAssertEqual(sender.apply(.ready(seed("$ ", offset: 117)), now: at(2033)).frames.count, 2)
    }

    func testAnAlternateScreenThePhoneSawOpenNeedsNoSnapshot() {
        var sender = live()
        var offset: UInt64 = 100
        for text in ["\u{1b}[?1049", "hvim", "\u{1b}[?25;1049l", "$ "] {
            let step = sender.apply(.open(screen), read: bytes(text, from: offset), now: at(1000))
            XCTAssertEqual(step.frames, [.data(offset: offset, Data(text.utf8))])
            offset += UInt64(text.utf8.count)
        }
    }

    func testAlternateScreenScannerFindsSwitchesAcrossChunks() {
        func reads(_ chunks: [String], startingActive: Bool = false) -> ([Int?], Bool) {
            var scanner = TerminalStreamAlternateScreen(isActive: startingActive)
            let left = chunks.map { scanner.read(Data($0.utf8)) }
            return (left, scanner.isActive)
        }
        for mode in ["47", "1047", "1049", "1;1049", "1049;25"] {
            XCTAssertTrue(reads(["\u{1b}[?\(mode)h"]).1, mode)
        }
        for text in ["\u{1b}[?25h", "\u{1b}[1049h", "[?1049h", "\u{1b}[?10490h", "\u{1b}[?104\u{18}9h", "\u{1b}[?1049$p"] {
            XCTAssertFalse(reads([text]).1, text.debugDescription)
        }
        let split = reads(["\u{1b}", "[", "?10", "49", "l", "x"], startingActive: true)
        XCTAssertEqual(split.0, [nil, nil, nil, nil, 1, nil])
        XCTAssertFalse(split.1)
        XCTAssertEqual(reads(["ab\u{1b}c"], startingActive: true).0, [4], "a full reset leaves it too")
        let back = reads(["\u{1b}[?1049l\u{1b}[?1049h"], startingActive: true)
        XCTAssertEqual(back.0, [8])
        XCTAssertTrue(back.1)
    }

    func testAlternateScreenExitOffsetCountsOnlyBytesInTheCurrentSlice() {
        var scanner = TerminalStreamAlternateScreen()
        XCTAssertNil(scanner.read(Data("output\u{1b}".utf8)))
        XCTAssertNil(scanner.read(Data()))

        let throughExit = "[?1049h" + String(repeating: "x", count: 4096) + "完了\u{1b}[?1049l"
        let storage = Data(("skip" + throughExit + "\u{1b}[?47h\u{1b}c").utf8)
        let slice = storage.dropFirst(4).dropLast(2)
        XCTAssertEqual(scanner.read(slice), throughExit.utf8.count)
        XCTAssertTrue(scanner.isActive, "The last switch reopens the alternate screen. The reset is outside the slice.")
    }

    func testHeartbeatsOnlyFillSilence() {
        var sender = live()
        let quiet = TerminalStreamJournal.ReadResult.caughtUp(end: 100)
        XCTAssertEqual(sender.apply(.open(screen), read: quiet, now: at(4999)), .init())
        XCTAssertEqual(sender.apply(.open(screen), read: quiet, now: at(5000)).frames, [.heartbeat])
        XCTAssertEqual(sender.apply(.open(screen), read: quiet, now: at(5100)), .init())
        XCTAssertEqual(sender.apply(.open(screen), read: quiet, now: at(10_000)).frames, [.heartbeat])
    }
}
