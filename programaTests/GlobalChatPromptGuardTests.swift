import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// What the phone may be offered for an agent's prompt: only the options the menu has, and Allow only
/// for a command the hook reported whole.
final class GlobalChatPromptGuardTests: XCTestCase {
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

    func testAPromptFromAnOlderMacDecodesWithoutLabels() throws {
        let id = UUID()
        let old = #"{"id":"\#(id)","kind":"question","text":"Which?","optionCount":3}"#
        let decoded = try JSONDecoder().decode(GlobalChatPrompt.self, from: Data(old.utf8))
        XCTAssertNil(decoded.optionLabels)
        XCTAssertEqual(decoded.optionCount, 3)

        let labels = ["First", "Second", "Third"]
        let prompt = GlobalChatPrompt(id: id, kind: .question, text: "Which?", optionCount: 3, optionLabels: labels)
        let encoded = try JSONEncoder().encode(prompt)
        let roundTrip = try JSONDecoder().decode(GlobalChatPrompt.self, from: encoded)
        XCTAssertEqual(roundTrip.optionLabels, labels)
        XCTAssertEqual(roundTrip.optionCount, 3)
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

    @MainActor
    func testOptionLabelsOfTheWrongLengthAreDroppedNotRefused() {
        let invalidLabels: [[Any]] = [["First", "Second", "Third"], [1, false]]
        for labels in invalidLabels {
            let result = TerminalController.shared.v2AgentNeedsInput(params: [
                "workspace_id": UUID().uuidString, "surface_id": UUID().uuidString, "kind": "question",
                "option_count": 2, "option_labels": labels,
            ])
            if case let .err(code, message, _) = result { XCTFail("option_labels \(labels) failed the report: \(code) \(message)") }
        }
    }

    private func approval(_ text: String) -> GlobalChatPrompt {
        GlobalChatPrompt(id: UUID(), kind: .permission, text: text)
    }

    func testAClaudeApprovalThatNamesNoCommandIsNeverAllowed() {
        let prompt = approval("Claude needs your permission to use Bash")
        XCTAssertTrue(GlobalChatAllowGate.previewCutOff(requested: prompt.id, shown: prompt))
        XCTAssertFalse(GlobalChatAllowGate.allows(prompt))
    }

    func testACardCannotAllowAGenericApproval() {
        let prompt = approval("Claude Code needs your attention")
        XCTAssertFalse(prompt.reportsWholeCommand)
        XCTAssertFalse(GlobalChatAllowGate.allows(prompt))
    }

    func testOnlyAWholeReportedCommandIsAllowed() {
        XCTAssertTrue(GlobalChatAllowGate.allows(approval("Permission to run: swift build")))
        XCTAssertFalse(GlobalChatAllowGate.allows(approval("Permission to run: swift build …")))
        XCTAssertFalse(GlobalChatAllowGate.allows(approval("Permission to run: printf '…' > out")))
        XCTAssertFalse(GlobalChatAllowGate.allows(approval(GlobalWorkspaceAccess.revealed("Permission to run: rm -rf ./build\u{202E}"))))
        XCTAssertFalse(GlobalChatAllowGate.allows(approval("Permission to use Edit on Sources/App.swift")))
        XCTAssertFalse(GlobalChatAllowGate.allows(approval("Explore: Permission to run: swift build")))
        XCTAssertFalse(GlobalChatAllowGate.allows(GlobalChatPrompt(id: UUID(), kind: .question, text: "Permission to run: ls")))
    }

    func testAPreviewOffersAllowOnlyForTheApprovalItWasOpenedFor() {
        let shown = approval("Permission to run: swift build")
        XCTAssertFalse(GlobalChatAllowGate.previewCutOff(requested: shown.id, shown: shown))
        XCTAssertTrue(GlobalChatAllowGate.previewCutOff(requested: UUID(), shown: shown))
        XCTAssertTrue(GlobalChatAllowGate.previewCutOff(requested: nil, shown: shown))
        XCTAssertTrue(GlobalChatAllowGate.previewCutOff(requested: shown.id, shown: nil))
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

    func testAutopilotConsidersCodexApprovalsOnly() {
        XCTAssertEqual(GlobalChatAutopilot.candidate(text: "Permission to run: git status", agent: "codex"), "git status")
        XCTAssertNil(GlobalChatAutopilot.candidate(text: "Permission to run: git status", agent: "claude-code"))
    }
}
