import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// What the phone may be offered for an agent's prompt: only the options the menu has, and Allow only
/// for a command the preview shows whole.
final class GlobalChatPromptGuardTests: XCTestCase {
    func testCommandIsShownWholeWhenTheScreenWrapsAndBordersIt() {
        let screen = "Bash command\n  │ swift build\n  │ --configuration debug │\n\nDo you want to proceed?\n\n\n"
        XCTAssertTrue(GlobalChatTerminal.shows(command: "swift build --configuration debug", in: screen))
    }

    func testCommandMissingFromTheScreenIsNotShown() {
        XCTAssertFalse(GlobalChatTerminal.shows(command: "rm -rf build", in: "Do you want to proceed?\n1. Yes\n2. No"))
    }

    func testPipeTheHookSwappedForABrokenBarStillMatches() {
        XCTAssertTrue(GlobalChatTerminal.shows(command: "ls ¦ wc -l", in: "ls | wc -l\nDo you want to proceed?"))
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

    func testPromptTextPastTheCapEndsInAnEllipsis() {
        let long = "Permission to run: " + String(repeating: "a", count: 5000)
        XCTAssertTrue(GlobalWorkspaceAccess.revealed(long).hasSuffix("…"))
        // A cap that falls inside a multi-byte character still marks the cut.
        XCTAssertTrue(GlobalWorkspaceAccess.revealed(String(repeating: "a", count: 4095) + "é").hasSuffix("…"))
        let whole = "Permission to run: " + String(repeating: "a", count: 4096 - 19)
        XCTAssertEqual(GlobalWorkspaceAccess.revealed(whole), whole)
    }

    @MainActor
    func testAnOutOfRangeOptionCountIsDroppedNotRefused() {
        let counts: [Any] = [0, 12, -1, "many"]
        for count in counts {
            let result = TerminalController.shared.v2AgentNeedsInput(params: [
                "workspace_id": UUID().uuidString, "surface_id": UUID().uuidString, "kind": "question", "option_count": count,
            ])
            if case let .err(code, message, _) = result { XCTFail("option_count \(count) failed the report: \(code) \(message)") }
        }
    }
}
