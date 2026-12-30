import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

import Darwin

/// Which terminals may send. The line modes are read from real pseudo-terminals.
final class TerminalStreamGateTests: XCTestCase {
    private typealias Mode = TerminalStreamGate.LineMode

    func testOnlyALineReaderWithoutEchoIsAPasswordPrompt() {
        func gate(_ mode: Mode?) -> TerminalStreamGate { .evaluate(isSigningIn: false, lineMode: mode) }
        XCTAssertEqual(gate(Mode(readsLines: true, echoes: false)), .held(.passwordPrompt))
        XCTAssertEqual(gate(Mode(readsLines: true, echoes: true)), .open)
        // Agents, editors and pagers.
        XCTAssertEqual(gate(Mode(readsLines: false, echoes: false)), .open)
        XCTAssertEqual(gate(Mode(readsLines: false, echoes: true)), .open)
        XCTAssertEqual(gate(nil), .open)
        XCTAssertNil(TerminalStreamGate.evaluateIfAvailable(isSigningIn: false, lineMode: nil))
        XCTAssertEqual(TerminalStreamGate.evaluateIfAvailable(isSigningIn: true, lineMode: nil), .held(.authPrompt))
    }

    func testASignInHoldsWhateverTheLineMode() {
        for mode in [nil, Mode(readsLines: true, echoes: true), Mode(readsLines: false, echoes: false)] {
            XCTAssertEqual(TerminalStreamGate.evaluate(isSigningIn: true, lineMode: mode), .held(.authPrompt))
        }
    }

    /// The Mac holds the master side; the program changes the mode on the other one.
    func testTheMasterSideSeesTheModeAProgramSets() throws {
        var master: Int32 = -1, terminal: Int32 = -1
        XCTAssertEqual(openpty(&master, &terminal, nil, nil, nil), 0)
        defer { close(master); close(terminal) }
        var attributes = termios()

        func set(on: Int32, off: Int32) {
            XCTAssertEqual(tcgetattr(terminal, &attributes), 0)
            attributes.c_lflag |= tcflag_t(on)
            attributes.c_lflag &= ~tcflag_t(off)
            XCTAssertEqual(tcsetattr(terminal, TCSANOW, &attributes), 0)
        }
        set(on: ICANON | ECHO, off: 0)
        XCTAssertEqual(Mode(descriptor: master), Mode(readsLines: true, echoes: true))
        set(on: 0, off: ECHO)
        XCTAssertEqual(Mode(descriptor: master), Mode(readsLines: true, echoes: false))
        set(on: 0, off: ICANON)
        XCTAssertEqual(Mode(descriptor: master), Mode(readsLines: false, echoes: false))
        XCTAssertNil(Mode(descriptor: -1))
    }
}
