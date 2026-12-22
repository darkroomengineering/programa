import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The phone's reply field: which edits are its keyboard's Send key.
final class SendKeyTests: XCTestCase {
    private func assertText(_ before: String, _ after: String, line: UInt = #line) {
        XCTAssertEqual(SendKeyEdit(before: before, after: after), .text, line: line)
    }

    func testALineBreakTypedAtTheEndSendsTheDraftWithoutIt() {
        XCTAssertEqual(SendKeyEdit(before: "run the tests", after: "run the tests\n"), .send("run the tests"))
        XCTAssertEqual(SendKeyEdit(before: "first\nsecond", after: "first\nsecond\n"), .send("first\nsecond"))
        XCTAssertEqual(SendKeyEdit(before: "テスト", after: "テスト\n"), .send("テスト"))
    }

    func testABlankDraftSendsNothingAndTakesNoLineBreak() {
        XCTAssertEqual(SendKeyEdit(before: "", after: "\n"), .ignored(""))
        XCTAssertEqual(SendKeyEdit(before: "  ", after: "  \n"), .ignored("  "))
        XCTAssertEqual(SendKeyEdit(before: "\n", after: "\n\n"), .ignored("\n"))
    }

    func testPastedTextNeverSends() {
        assertText("", "make build\n")
        assertText("run ", "run make build\n")
        assertText("run ", "run make\nbuild")
        assertText("run", "run\n\n")
        assertText("run", "run\r\n")
        assertText("old draft", "new draft\n")
    }

    func testALineBreakAwayFromTheEndNeverSends() {
        assertText("run tests", "run\n tests")
        assertText("run tests", "\nrun tests")
        assertText("run tests", "run\n")
    }

    func testAReplacementInTheSameEditNeverSends() {
        assertText("teh", "the\n")
        assertText("run teh tests", "run the tests\n")
        assertText("run the", "run the tests\n")
    }

    func testConfirmingJapaneseInputNeverSends() {
        assertText("にほんご", "にほんご")
        assertText("にほんご", "日本語")
        assertText("これはにほんご", "これは日本語\n")
    }

    func testTypingAndDeletingNeverSend() {
        assertText("ru", "run")
        assertText("run\n", "run")
        assertText("run\n", "")
        assertText("", "run")
    }
}
