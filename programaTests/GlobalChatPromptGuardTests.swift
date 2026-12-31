import AppKit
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

    func testMixedTerminalTextPreservesBytesAndStillRevealsHiddenCharacters() {
        let visible = "│ build\tcafe\u{0301}\n→ 完了"
        let exact = GlobalWorkspaceAccess.revealed(visible, limit: visible.utf8.count)
        XCTAssertTrue(exact.utf8.elementsEqual(visible.utf8))
        XCTAssertEqual(GlobalWorkspaceAccess.revealed(visible, limit: visible.utf8.count - 1), "│ build\tcafe\u{0301}\n→ 完…")

        let marked = visible + "\u{1B}\u{7F}\u{200B}\u{202E}\u{FE0F}"
        XCTAssertEqual(GlobalWorkspaceAccess.revealed(marked), visible + "⟨U+001B⟩⟨U+007F⟩⟨U+200B⟩⟨U+202E⟩⟨U+FE0F⟩")
        let oneMarker = visible + "⟨U+001B⟩"
        XCTAssertEqual(GlobalWorkspaceAccess.revealed(marked, limit: oneMarker.utf8.count), oneMarker + "…")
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

    func testReportedToolAndCommandMustMatchTheCard() {
        var prompt = approval("Permission to run: ls")
        for request in [ApprovalRequest(tool: "mcp__prod__shell", command: "ls"),
                        ApprovalRequest(tool: "Bash", command: "rm"),
                        ApprovalRequest(tool: "Bash")] {
            prompt.request = request
            XCTAssertFalse(GlobalChatAllowGate.allows(prompt))
            XCTAssertTrue(GlobalChatAllowGate.previewCutOff(requested: prompt.id, shown: prompt))
        }
        prompt.request = ApprovalRequest(tool: "Bash", command: "ls")
        XCTAssertTrue(GlobalChatAllowGate.allows(prompt))
        prompt = approval("Permission to run: ls ¦ wc -l")
        prompt.request = ApprovalRequest(tool: "shell", command: "ls | wc -l")
        XCTAssertTrue(GlobalChatAllowGate.allows(prompt))
        XCTAssertFalse(GlobalChatAllowGate.allows(approval("Permission to run: cat \u{0585}utput")))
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

/// A phone's Allow, Deny or pick is one key typed into the terminal, so it must not land in text the person at the
/// Mac typed at that prompt.
@MainActor
final class GlobalChatAnswerDraftTests: XCTestCase {
    private let t0: TimeInterval = 1_000

    private func gate(after events: [PersonDraftEvent]) -> PersonDraftGate {
        events.reduce(.open) { PersonDraftGate.next($0, $1) }
    }

    func testAnAnswerWaitsWhileThePersonTypesAtThePrompt() {
        let approval = gate(after: [.agentPrompt(.permission, at: t0), .typed(at: t0 + 1), .typed(at: t0 + 2)])
        XCTAssertTrue(GlobalChatAnswerGate.refuses(approval), "\(approval)")
        let question = gate(after: [.agentPrompt(.question, at: t0), .typed(at: t0 + 1)])
        XCTAssertTrue(GlobalChatAnswerGate.refuses(question), "\(question)")
        // Text from before the prompt that the person went on typing at it.
        for kind in [ProgramStatusKind.permission, .question] {
            let resumed = gate(after: [.typed(at: t0), .agentPrompt(kind, at: t0 + 1), .typed(at: t0 + 2)])
            XCTAssertTrue(GlobalChatAnswerGate.refuses(resumed), "\(resumed)")
        }
    }

    func testAnAnswerGoesThroughWhenTheTextWasTypedBeforeThePrompt() {
        for kind in [ProgramStatusKind.permission, .question] {
            let untouched = gate(after: [.agentPrompt(kind, at: t0)])
            XCTAssertFalse(GlobalChatAnswerGate.refuses(untouched), "\(untouched)")
            let drawnOver = gate(after: [.typed(at: t0), .agentPrompt(kind, at: t0 + 1)])
            XCTAssertFalse(GlobalChatAnswerGate.refuses(drawnOver), "\(drawnOver)")
        }
    }

    /// Runs `body` with a live approval in a real workspace the phone can reach. `before` runs before the agent reports it.
    private func withApproval(
        _ text: String = "Permission to run: ls -la",
        provider: String = "claude-code",
        before: (TerminalSurface) -> Void = { _ in },
        _ body: (_ promptID: UUID, _ surface: TerminalSurface) async -> Void
    ) async throws {
        let original = AppDelegate.shared
        let app = AppDelegate()
        AppDelegate.shared = app
        defer { AppDelegate.shared = original }
        let manager = TabManager()
        app.tabManager = manager
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false
        )
        app.registerMainWindow(
            window, windowId: UUID(), tabManager: manager, sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState()
        )
        defer { withExtendedLifetime(window) {} }

        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelID = try XCTUnwrap(workspace.focusedPanelId)
        let surface = try XCTUnwrap(workspace.panels[panelID] as? TerminalPanel).surface
        defer { AgentResumeStore.shared.forget(panelId: panelID) }

        before(surface)
        let session = AgentSessionKey(provider: provider, sessionId: UUID().uuidString, pid: nil)
        workspace.updatePanelAgentState(
            panelId: panelID, state: .blocked, source: .hooks, sessionKey: session, promptKind: .permission
        )
        let access = GlobalWorkspaceAccess.shared
        access.notePrompt(
            workspace: workspace, surfaceID: panelID, kind: "permission", session: session, text: text
        )
        let shown = access.snapshot().flatMap(\.surfaces).first { $0.id == panelID }?.prompt
        if provider == "codex" {
            XCTAssertNil(shown, "The terminal has no Codex approval menu")
            let reported = try XCTUnwrap(access.reportedPromptID(workspaceID: workspace.id, surfaceID: panelID))
            await body(reported, surface)
            return
        }
        await body(try XCTUnwrap(shown, "the phone must be shown the approval").id, surface)
    }

    func testFirstLocalKeyHoldsBothPhoneAnswersAndEnterUntilCleared() async throws {
        try await withApproval { promptID, surface in
            let access = GlobalWorkspaceAccess.shared
            surface.noteDraftEvent(.typed(at: ProcessInfo.processInfo.systemUptime))
            XCTAssertFalse(access.answer(promptID: promptID, allow: true))
            XCTAssertFalse(access.answer(promptID: promptID, allow: false))
            guard case .failure(.stale) = await press(.enter, at: surface, promptID: promptID) else {
                return XCTFail("Enter interrupted the first typed key")
            }
            XCTAssertTrue(access.isLive(promptID: promptID))
            surface.noteDraftEvent(.cleared)
            XCTAssertTrue(access.answer(promptID: promptID, allow: true))
        }
    }

    func testRepeatedPermissionWithoutIDKeepsTheLocalEditUntilCleared() async throws {
        try await withApproval { promptID, surface in
            let access = GlobalWorkspaceAccess.shared
            guard let workspace = surface.owningWorkspace(),
                  let session = workspace.panelAgentPresence[surface.id]?.sessionKey else {
                return XCTFail("The reported permission has no session")
            }
            surface.noteDraftEvent(.typed(at: ProcessInfo.processInfo.systemUptime))
            workspace.updatePanelAgentState(
                panelId: surface.id, state: .blocked, source: .hooks, sessionKey: session, promptKind: .permission
            )
            access.notePrompt(
                workspace: workspace, surfaceID: surface.id, kind: "permission", session: session, text: "Permission to run: ls -la"
            )
            XCTAssertTrue(access.isLive(promptID: promptID))
            XCTAssertFalse(access.answer(promptID: promptID, allow: true))
            surface.noteDraftEvent(.cleared)
            XCTAssertTrue(access.answer(promptID: promptID, allow: true))
        }
    }

    func testAVisibleCodexMenuRequiresAnExplicitChoiceInsteadOfEnter() {
        let approval = GlobalChatPrompt(id: UUID(), kind: .permission, text: "Permission to run: ls -la")
        XCTAssertTrue(GlobalWorkspaceAccess.showsCodexApprovalMenu("Would you like to run the following command?"))
        for input in [LiveTerminalInput.key(.enter), .text("y"), .paste("1"), .control("m")] {
            XCTAssertFalse(GlobalChatAnswerGate.accepts(input, for: approval, provider: "codex"))
        }
        XCTAssertTrue(GlobalChatAnswerGate.accepts(.key(.escape), for: approval, provider: "codex"))
        XCTAssertTrue(GlobalChatAnswerGate.accepts(.key(.enter), for: approval, provider: "claude-code"))
    }

    func testSubmittingOrDismissingAfterOneKeyRetiresTheApproval() async throws {
        for end in [PersonDraftEvent.submitted, .dismissed] {
            try await withApproval { promptID, surface in
                surface.noteDraftEvent(.typed(at: ProcessInfo.processInfo.systemUptime))
                surface.noteDraftEvent(end)
                XCTAssertFalse(GlobalWorkspaceAccess.shared.isLive(promptID: promptID))
                XCTAssertFalse(GlobalWorkspaceAccess.shared.answer(promptID: promptID, allow: true))
            }
        }
    }

    func testReportedCodexApprovalWithoutMenuCannotReceiveEnter() async throws {
        try await withApproval(provider: "codex") { promptID, surface in
            guard case .failure(.stale) = await press(.enter, at: surface, promptID: promptID) else {
                return XCTFail("Enter reached a terminal without a Codex approval menu")
            }
            XCTAssertTrue(GlobalWorkspaceAccess.shared.isShowing(promptID: promptID, workspaceID: surface.tabId, surfaceID: surface.id))
        }
    }

    func testAllowAndDenyLeaveTheApprovalOpenWhileThePersonTypesAtIt() async throws {
        try await withApproval { promptID, surface in
            let now = ProcessInfo.processInfo.systemUptime
            surface.noteDraftEvent(.typed(at: now))
            surface.noteDraftEvent(.typed(at: now))
            for allow in [true, false] {
                XCTAssertFalse(GlobalWorkspaceAccess.shared.answer(promptID: promptID, allow: allow), "allow: \(allow)")
                // Every key the phone sends resolves the prompt, so one still live was sent nothing.
                XCTAssertTrue(GlobalWorkspaceAccess.shared.isLive(promptID: promptID), "allow: \(allow)")
            }
            XCTAssertTrue(surface.draftGate.isDrafting, "the person's text is still theirs")
        }
    }

    func testAllowAndDenyAnswerAnApprovalDrawnOverEarlierText() async throws {
        for allow in [true, false] {
            try await withApproval(before: { $0.noteDraftEvent(.typed(at: ProcessInfo.processInfo.systemUptime)) }) { promptID, _ in
                XCTAssertTrue(GlobalWorkspaceAccess.shared.answer(promptID: promptID, allow: allow), "allow: \(allow)")
                XCTAssertFalse(GlobalWorkspaceAccess.shared.isLive(promptID: promptID), "allow: \(allow)")
            }
        }
    }

    /// What the phone sends for one key, with the approval it answers or none.
    private func press(_ key: LiveTerminalKey, at surface: TerminalSurface, promptID: UUID?) async -> WorkspaceResponse {
        await CompanionWorkspaceService.shared.handle(
            .input(workspaceID: surface.tabId, surfaceID: surface.id, input: .key(key), id: UUID(), promptID: promptID),
            canView: { true }, canControl: { true }, canUseGlobalChat: { false }
        )
    }

    /// The hook hides the key, so the phone offers Allow (Enter) in the terminal instead of Allow.
    func testAllowInTheTerminalLeavesTheApprovalOpenWhileThePersonTypesAtIt() async throws {
        try await withApproval("Permission to run: TOKEN=<token> make …") { promptID, surface in
            let now = ProcessInfo.processInfo.systemUptime
            surface.noteDraftEvent(.typed(at: now))
            surface.noteDraftEvent(.typed(at: now))
            guard case .failure(.stale) = await press(.enter, at: surface, promptID: promptID) else {
                return XCTFail("Enter reached the approval the person types at")
            }
            XCTAssertTrue(GlobalWorkspaceAccess.shared.isLive(promptID: promptID))
            // A delivered Enter submits the draft, so one that is still there was sent nothing.
            XCTAssertTrue(surface.draftGate.isDrafting, "the person's text is still theirs")

            surface.noteDraftEvent(.cleared)
            guard case .inputDelivered = await press(.enter, at: surface, promptID: promptID) else {
                return XCTFail("Enter must answer the approval once the person's text is gone")
            }
        }
    }

    func testTypingInTheLiveTerminalIsNotHeldByThePersonsText() async throws {
        try await withApproval { _, surface in
            let now = ProcessInfo.processInfo.systemUptime
            surface.noteDraftEvent(.typed(at: now))
            surface.noteDraftEvent(.typed(at: now))
            guard case .inputDelivered = await press(.enter, at: surface, promptID: nil) else {
                return XCTFail("a key that names no prompt is live typing")
            }
            XCTAssertFalse(surface.draftGate.isDrafting)
        }
    }
}
