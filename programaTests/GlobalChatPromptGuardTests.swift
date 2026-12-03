import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// What the phone may be offered for an agent's prompt: only the options the menu has, and Allow only
/// for a command the preview shows whole.
final class GlobalChatPromptGuardTests: XCTestCase {
    func testOptionCountReadsTheHooksLabelLine() {
        XCTAssertEqual(GlobalWorkspaceAccess.optionCount(in: "Which one?\n[Red] [Green blue] [Other]"), 3)
        XCTAssertEqual(GlobalWorkspaceAccess.optionCount(in: "[Yes] [No]"), 2)
    }

    func testOptionCountIsCappedAtNine() {
        let labels = (1...12).map { "[Option \($0)]" }.joined(separator: " ")
        XCTAssertEqual(GlobalWorkspaceAccess.optionCount(in: "Pick\n" + labels), 9)
    }

    func testOptionCountIsUnknownForOtherText() {
        XCTAssertNil(GlobalWorkspaceAccess.optionCount(in: "Claude needs your input"))
        XCTAssertNil(GlobalWorkspaceAccess.optionCount(in: "Question\n[Odd [nested] label] [No]"))
        XCTAssertNil(GlobalWorkspaceAccess.optionCount(in: "Question\n[Yes] and then [No]"))
    }

    func testCommandIsShownWholeWhenTheScreenWrapsAndBordersIt() {
        let screen = "Bash command\n  │ swift build\n  │ --configuration debug │\n\nDo you want to proceed?\n\n\n"
        XCTAssertTrue(GlobalChatTerminal.shows(command: "swift build --configuration debug", in: screen))
    }

    func testCommandMissingFromTheScreenIsNotShown() {
        XCTAssertFalse(GlobalChatTerminal.shows(command: "rm -rf build", in: "Do you want to proceed?\n1. Yes\n2. No"))
    }

    func testCutOffCommandIsNeverShown() {
        XCTAssertFalse(GlobalChatTerminal.shows(command: "swift build …", in: "swift build …"))
    }

    func testCommandAboveTheVisibleRowsIsNotShown() {
        let filler = Array(repeating: "output", count: GlobalChatTerminal.visibleLines).joined(separator: "\n")
        XCTAssertFalse(GlobalChatTerminal.shows(command: "make deploy", in: "make deploy\n" + filler))
    }

    func testAnApprovalReportsItsCommandOnly() {
        let run = GlobalChatPrompt(id: UUID(), kind: .permission, text: "Permission to run: ls -la")
        XCTAssertEqual(run.command, "ls -la")
        XCTAssertNil(GlobalChatPrompt(id: UUID(), kind: .permission, text: "Permission to use Edit").command)
        XCTAssertNil(GlobalChatPrompt(id: UUID(), kind: .question, text: "Permission to run: ls").command)
    }
}
