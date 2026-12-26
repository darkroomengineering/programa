import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// What the phone shows from a stream's frames, and that a hold replaces it with the lock.
final class TerminalStreamEngineTests: XCTestCase {
    private let surface = UUID()

    /// An engine, and everything it publishes.
    private func makeEngine(
        frameBudget: Duration = TerminalStreamEngine.frameBudget
    ) -> (TerminalStreamEngine, AsyncStream<LiveTerminalUpdate>.Iterator) {
        let (stream, continuation) = AsyncStream.makeStream(of: LiveTerminalUpdate.self)
        return (
            TerminalStreamEngine(surfaceID: surface, title: "zsh", frameBudget: frameBudget) { continuation.yield($0) }, stream.makeAsyncIterator()
        )
    }

    private func start(_ engine: TerminalStreamEngine, seed: String) async {
        let bytes = Data(seed.utf8)
        _ = await engine.apply(.hello(version: TerminalStreamWire.version, epoch: UUID()))
        _ = await engine.apply(.snapshot(offset: 0, columns: 20, rows: 5, seedBytes: UInt32(bytes.count)))
        _ = await engine.apply(.seed(bytes))
    }

    private func text(_ update: LiveTerminalUpdate?) -> String? {
        if case let .screen(screen)? = update { return screen.text }
        return nil
    }

    func testTheSnapshotAndThenTheOutputAreShown() async {
        var (engine, updates) = makeEngine()
        await start(engine, seed: "one")
        guard case let .screen(first)? = await updates.next() else { return XCTFail("no screen") }
        XCTAssertEqual([first.text, first.title], ["one", "zsh"])
        XCTAssertEqual([first.columns, first.rows], [20, 5])
        XCTAssertEqual(first.surfaceID, surface)
        let next = await engine.apply(.data(offset: 0, Data(" two".utf8)))
        XCTAssertEqual(next, .keepReading)
        let shown = await updates.next()
        XCTAssertEqual(text(shown), "one two")
    }

    func testScreensComeAtMostTenTimesASecond() async {
        var (engine, updates) = makeEngine()
        await start(engine, seed: "0")
        _ = await updates.next()
        let start = ContinuousClock.now
        for index in 0..<19 {
            _ = await engine.apply(.data(offset: UInt64(index), Data("x".utf8)))
            try? await Task.sleep(for: .milliseconds(10))
        }
        var screens = 0
        var last: String?
        while last?.count != 20 {
            last = text(await updates.next())
            screens += 1
        }
        XCTAssertLessThanOrEqual(screens, Int((ContinuousClock.now - start) / .milliseconds(100)) + 1)
    }

    func testAPasswordHoldShowsTheLockAndNothingFromBefore() async {
        for hold in [TerminalStreamFrame.Hold.authPrompt, .passwordPrompt, .other] {
            var (engine, updates) = makeEngine()
            await start(engine, seed: "secret")
            // The seed's screen is still waiting to be shown.
            let next = await engine.apply(.hold(hold))
            XCTAssertEqual(next, .keepReading)
            let locked = await updates.next()
            XCTAssertEqual(locked, .locked)
            try? await Task.sleep(for: .milliseconds(200))
            await start(engine, seed: "after")
            let shown = await updates.next()
            XCTAssertEqual(text(shown), "after", "\(hold)")
        }
    }

    func testAnInterruptedConnectionLocksAtOnce() async {
        var (engine, updates) = makeEngine()
        await start(engine, seed: "secret")
        await engine.lock()
        let locked = await updates.next()
        XCTAssertEqual(locked, .locked)
        // Late frames of the same connection show nothing.
        _ = await engine.apply(.data(offset: 0, Data("more".utf8)))
        await engine.lock()
        let again = await updates.next()
        XCTAssertEqual(again, .locked)
    }

    func testAGapOrAWornOutGridAsksForANewSnapshot() async {
        let (engine, _) = makeEngine()
        await start(engine, seed: "one")
        let gap = await engine.apply(.data(offset: 9, Data("x".utf8)))
        XCTAssertEqual(gap, .restart)

        let (worn, _) = makeEngine(frameBudget: .seconds(600))
        await start(worn, seed: "one")
        let chunk = Data(String(repeating: "😀", count: TerminalStreamWire.maximumContentBytes / 4).utf8)
        var offset: UInt64 = 0
        var next = TerminalStreamEngine.Next.keepReading
        for _ in 0..<8 where next == .keepReading {
            next = await worn.apply(.data(offset: offset, chunk))
            offset += UInt64(chunk.count)
        }
        XCTAssertEqual(next, .restart)
    }

    func testAFrameThatTakesTooLongDropsTheGrid() async {
        let (engine, _) = makeEngine(frameBudget: .zero)
        await start(engine, seed: "one")
        let busy = Data(String(repeating: "\u{1b}[9999L", count: 1_000).utf8)
        let next = await engine.apply(.data(offset: 0, busy))
        XCTAssertEqual(next, .restart)
    }

    /// The Mac cuts the connection for a password prompt while the phone is still drawing.
    func testACutConnectionStopsTheDrawing() async {
        var (engine, updates) = makeEngine(frameBudget: .seconds(600))
        await start(engine, seed: "one")
        let shown = await updates.next()
        XCTAssertEqual(text(shown), "one")
        let next = await engine.apply(.data(offset: 0, Data(String(repeating: "x\u{1b}[9999L", count: 1_000).utf8)), isCut: { true })
        XCTAssertEqual(next, .keepReading, "the next read says why")
        await engine.lock()
        let locked = await updates.next()
        XCTAssertEqual(locked, .locked, "nothing of what was cut is shown")
    }

    func testOnlyAnInterruptionReconnectsWithoutAPause() {
        XCTAssertEqual(TerminalStreamEnding.interrupted.next(hasShownScreen: true), .reconnect(after: .zero))
        for (ending, hasShown) in [(TerminalStreamEnding.interrupted, false), (.restart, true), (.restart, false), (.ended(.unavailable), true)] {
            XCTAssertEqual(ending.next(hasShownScreen: hasShown), .reconnect(after: .seconds(1)), "\(ending)")
        }
        XCTAssertEqual(TerminalStreamEnding.ended(.disabled).next(hasShownScreen: true), .refused)
        XCTAssertEqual(TerminalStreamEnding.ended(.unavailable).next(hasShownScreen: false), .unavailable)
        XCTAssertEqual(TerminalStreamEnding.ended(.closed).next(hasShownScreen: true), .unavailable)
    }

    func testTheEndIsReported() async {
        let (engine, _) = makeEngine()
        await start(engine, seed: "one")
        let next = await engine.apply(.end(.closed))
        XCTAssertEqual(next, .ended(.closed))
    }
}
