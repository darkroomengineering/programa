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

    private static let approvalScreen = "Bash command\n  printf '…' > out\n\nDo you want to proceed?\n❯ 1. Yes\n  2. No"

    private func approval(_ text: String) -> GlobalChatPrompt {
        GlobalChatPrompt(id: UUID(), kind: .permission, text: text)
    }

    func testAClaudeApprovalThatNamesNoCommandIsNeverAllowed() {
        var gate = GlobalChatAllowGate()
        let prompt = approval("Claude needs your permission to use Bash")
        XCTAssertTrue(gate.cutOff(previewing: prompt.id, shown: prompt, preview: Self.approvalScreen, whole: true, screen: "a"))
        XCTAssertFalse(gate.allows(prompt, screen: "a"))
    }

    func testACardCannotAllowAGenericApprovalWithoutAPreview() {
        var gate = GlobalChatAllowGate()
        let prompt = approval("Claude Code needs your attention")
        XCTAssertFalse(prompt.reportsWholeCommand)
        XCTAssertFalse(gate.allows(prompt, screen: "a"))
    }

    func testACardAllowsOnlyAWholeReportedCommand() {
        var gate = GlobalChatAllowGate()
        XCTAssertTrue(gate.allows(approval("Permission to run: swift build"), screen: nil))
        XCTAssertFalse(gate.allows(approval("Permission to run: swift build …"), screen: nil))
        XCTAssertFalse(gate.allows(approval("Permission to use Edit on Sources/App.swift"), screen: nil))
        XCTAssertFalse(gate.allows(approval("Explore: Permission to run: swift build"), screen: nil))
    }

    func testAPreviewForAnotherPromptVerifiesNothing() {
        var gate = GlobalChatAllowGate()
        let shown = approval("Permission to run: printf '…' > out")
        XCTAssertTrue(gate.cutOff(previewing: UUID(), shown: shown, preview: Self.approvalScreen, whole: true, screen: "a"))
        XCTAssertTrue(gate.cutOff(previewing: nil, shown: shown, preview: Self.approvalScreen, whole: true, screen: "a"))
        XCTAssertFalse(gate.allows(shown, screen: "a"))
    }

    func testAPreviewVerifiesItsApprovalForTheScreenItShowedOnce() {
        var gate = GlobalChatAllowGate()
        // The command holds an ellipsis, so only a preview, never the card, can vouch for it.
        let shown = approval("Permission to run: printf '…' > out")
        XCTAssertFalse(gate.cutOff(previewing: shown.id, shown: shown, preview: Self.approvalScreen, whole: true, screen: "a"))
        XCTAssertTrue(gate.allows(shown, screen: "a"))
        XCTAssertFalse(gate.allows(shown, screen: "a"), "a verification allowed twice")

        XCTAssertFalse(gate.cutOff(previewing: shown.id, shown: shown, preview: Self.approvalScreen, whole: true, screen: "a"))
        XCTAssertFalse(gate.allows(shown, screen: "b"), "Allow went through after the screen changed")

        XCTAssertTrue(gate.cutOff(previewing: shown.id, shown: shown, preview: Self.approvalScreen, whole: false, screen: "a"))
        XCTAssertFalse(gate.allows(shown, screen: "a"), "a preview missing part of the screen verified the approval")
    }

    func testATerminalRequestFromAnOlderCompanionNamesNoPrompt() throws {
        let workspaceID = UUID(), surfaceID = UUID()
        let old = #"{"terminal":{"workspaceID":"\#(workspaceID)","surfaceID":"\#(surfaceID)"}}"#
        guard case let .terminal(_, _, promptID) = try JSONDecoder().decode(GlobalChatRequest.self, from: Data(old.utf8)) else {
            return XCTFail("an older companion's terminal request did not decode")
        }
        XCTAssertNil(promptID)
        let promptIDSent = UUID()
        let new = try JSONEncoder().encode(GlobalChatRequest.terminal(workspaceID: workspaceID, surfaceID: surfaceID, promptID: promptIDSent))
        guard case let .terminal(_, _, decoded) = try JSONDecoder().decode(GlobalChatRequest.self, from: new) else {
            return XCTFail("a terminal request did not round-trip")
        }
        XCTAssertEqual(decoded, promptIDSent)
    }
}
