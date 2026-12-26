import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// When the phone may show a terminal, whichever order the stream and the Mac's answers arrive in.
final class TerminalScreenPhaseTests: XCTestCase {
    private let surface = UUID()
    private let start = ContinuousClock.now

    private func at(_ seconds: Int) -> ContinuousClock.Instant { start + .seconds(seconds) }

    private func live(_ text: String, shownAt seconds: Int) -> TerminalScreenPhase {
        .live(.init(text: text, styled: nil, columns: 80, surfaceID: surface, shownAt: at(seconds)))
    }

    func testAPasswordAnswerLocksAStreamedTerminal() {
        for connected in [true, false] {
            var phase = live("$ sudo ls", shownAt: 1)
            if !connected { phase.disconnect() }
            phase.apply(.authPrompt, asked: at(2), now: at(3), streams: true)
            XCTAssertEqual(phase, .authPrompt(since: at(3)))
            XCTAssertNil(phase.text)
        }
    }

    func testALatePasswordAnswerDoesNotLockANewerScreen() {
        var phase = live("done", shownAt: 5)
        phase.apply(.authPrompt, asked: at(2), now: at(6), streams: true)
        XCTAssertEqual(phase, live("done", shownAt: 5))
        phase.disconnect()
        phase.apply(.authPrompt, asked: at(2), now: at(7), streams: true)
        XCTAssertEqual(phase.text, "done")
    }

    func testALockOutlastsABrokenConnection() {
        var phase = TerminalScreenPhase.authPrompt(since: at(1))
        phase.disconnect()
        XCTAssertTrue(phase.isLocked)
    }

    func testOnlyTheStreamSaysWhatAStreamedTerminalShows() {
        var phase = TerminalScreenPhase.authPrompt(since: at(1))
        phase.apply(.text("secret", surfaceID: surface), asked: at(2), now: at(3), streams: true)
        phase.apply(.failed("x"), asked: at(2), now: at(3), streams: true)
        XCTAssertTrue(phase.isLocked)
    }

    func testWithoutAStreamAnswersShowTheTerminalButNotFromBeforeTheLock() {
        var phase = TerminalScreenPhase.authPrompt(since: at(5))
        phase.apply(.text("secret", surfaceID: surface), asked: at(4), now: at(6), streams: false)
        XCTAssertTrue(phase.isLocked)
        phase.apply(.text("after", surfaceID: surface), asked: at(7), now: at(8), streams: false)
        XCTAssertEqual(phase.text, "after")
        phase.disconnect()
        phase.apply(.failed("x"), asked: at(9), now: at(9), streams: false)
        XCTAssertEqual(phase.text, "after")
        phase = .loading
        phase.apply(.failed("x"), asked: at(9), now: at(9), streams: false)
        XCTAssertEqual(phase, .unavailable("x"))
    }
}
