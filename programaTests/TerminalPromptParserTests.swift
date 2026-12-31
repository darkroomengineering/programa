import Foundation
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class TerminalPromptParserTests: XCTestCase {
    func testParsesClaudeNumberedMenuWithCursorAndSubtitles() {
        let screen = """
        Which approach should we use?

        ❯ 1. Server-side rendering
             Renders HTML on the server with zero client JS
          2. Static generation
             Pre-builds pages at deploy time
          3. Type something.

        Enter to select · ↑/↓ to navigate · Esc to cancel
        """

        let parsed = TerminalPromptParser.parse(screenText: screen, explicitPrompt: nil)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.source, .screenMenu)
        XCTAssertEqual(parsed?.question, "Which approach should we use?")
        XCTAssertEqual(parsed?.supportsEscapeCancel, true)
        XCTAssertEqual(parsed?.options.count, 3)

        XCTAssertEqual(parsed?.options[0].badge, "1")
        XCTAssertEqual(parsed?.options[0].title, "Server-side rendering")
        XCTAssertEqual(parsed?.options[0].detail, "Renders HTML on the server with zero client JS")
        XCTAssertEqual(parsed?.options[0].isHighlighted, true)
        XCTAssertEqual(parsed?.options[0].action, .cursorDelta(0))

        XCTAssertEqual(parsed?.options[1].badge, "2")
        XCTAssertEqual(parsed?.options[1].title, "Static generation")
        XCTAssertEqual(parsed?.options[1].detail, "Pre-builds pages at deploy time")
        XCTAssertEqual(parsed?.options[1].isHighlighted, false)
        XCTAssertEqual(parsed?.options[1].action, .cursorDelta(1))

        XCTAssertEqual(parsed?.options[2].badge, "3")
        XCTAssertEqual(parsed?.options[2].isCustomReply, true)
        XCTAssertEqual(parsed?.options[2].action, .focusReply(cursorDelta: 2))
    }

    func testParsesCursorOnSecondOptionComputesUpDelta() {
        let screen = """
        Would you like to proceed?
          1. Yes, allow once
        › 2. Yes, always allow
          3. No, tell Codex what to do differently

        Press enter to confirm or esc to cancel
        """

        let parsed = TerminalPromptParser.parse(screenText: screen, explicitPrompt: nil)
        XCTAssertEqual(parsed?.options.count, 3)
        XCTAssertEqual(parsed?.options[0].action, .cursorDelta(-1))
        XCTAssertEqual(parsed?.options[1].isHighlighted, true)
        XCTAssertEqual(parsed?.options[1].action, .cursorDelta(0))
        XCTAssertEqual(parsed?.options[2].isCustomReply, true)
        XCTAssertEqual(parsed?.options[2].action, .focusReply(cursorDelta: 1))
    }

    func testEnrichesHookQuestionWithoutLabelsFromScreen() {
        let promptID = UUID()
        let hookPrompt = GlobalChatPrompt(
            id: promptID,
            kind: .question,
            text: "Choose deployment target",
            optionCount: 3,
            optionLabels: nil
        )
        let screen = """
        Choose deployment target
        ❯ 1. Preview
          2. Staging
          3. Production
        Enter to select
        """

        let parsed = TerminalPromptParser.parse(screenText: screen, explicitPrompt: hookPrompt)
        XCTAssertEqual(parsed?.source, .hook(promptID: promptID))
        XCTAssertEqual(parsed?.options.map(\.title), ["Preview", "Staging", "Production"])
        XCTAssertEqual(parsed?.options[1].action, .hookPick(promptID: promptID, number: 2))
    }

    func testHookQuestionDoesNotBorrowMismatchedScreenBlock() {
        let promptID = UUID()
        let hookPrompt = GlobalChatPrompt(
            id: promptID,
            kind: .question,
            text: "Choose deployment target",
            optionCount: 3,
            optionLabels: nil
        )
        let unrelatedScreen = """
        Select another thing
        ❯ 1. Alpha
          2. Beta
        Enter to select
        """

        let parsed = TerminalPromptParser.parse(screenText: unrelatedScreen, explicitPrompt: hookPrompt)
        XCTAssertEqual(parsed?.options.map(\.title), ["Option 1", "Option 2", "Option 3"])
    }

    func testReturnsNilForPermissionPromptSoDedicatedAllowDenyGateRuns() {
        let prompt = GlobalChatPrompt(
            id: UUID(),
            kind: .permission,
            text: "Permission to run: git status"
        )
        let parsed = TerminalPromptParser.parse(screenText: "❯ 1. Yes\n  2. No\nEnter to select", explicitPrompt: prompt)
        XCTAssertNil(parsed)
    }

    func testParsesArrowOnlyMenuWithFooterHint() {
        let screen = """
        Select a model:
        ❯ claude-opus-4-6
          gpt-5.4
          gemini-3.1-pro
        ↑/↓ to navigate · Enter to select
        """

        let parsed = TerminalPromptParser.parse(screenText: screen, explicitPrompt: nil)
        XCTAssertEqual(parsed?.source, .screenMenu)
        XCTAssertEqual(parsed?.question, "Select a model:")
        XCTAssertEqual(parsed?.options.map(\.title), ["claude-opus-4-6", "gpt-5.4", "gemini-3.1-pro"])
        XCTAssertEqual(parsed?.options[0].action, .cursorDelta(0))
        XCTAssertEqual(parsed?.options[2].action, .cursorDelta(2))
    }

    func testParsesClassicShellNumberedAndYesNoPrompts() {
        let shellMenu = """
        Select environment:
          1) staging
          2) production
        Enter choice [1-2]:
        """
        let menu = TerminalPromptParser.parse(screenText: shellMenu, explicitPrompt: nil)
        XCTAssertEqual(menu?.options.map(\.title), ["staging", "production"])
        XCTAssertEqual(menu?.options[0].action, .text("1\r"))
        XCTAssertEqual(menu?.options[1].action, .text("2\r"))

        let confirm = TerminalPromptParser.parse(screenText: "Proceed with installation? [Y/n]", explicitPrompt: nil)
        XCTAssertEqual(confirm?.source, .screenConfirmation)
        XCTAssertEqual(confirm?.question, "Proceed with installation?")
        XCTAssertEqual(confirm?.options.count, 2)
        XCTAssertEqual(confirm?.options[0].isHighlighted, true)
        XCTAssertEqual(confirm?.options[0].action, .text("y\r"))
        XCTAssertEqual(confirm?.options[1].action, .text("n\r"))

        let sshConfirm = TerminalPromptParser.parse(
            screenText: "Are you sure you want to continue connecting (yes/no/[fingerprint])?",
            explicitPrompt: nil
        )
        XCTAssertEqual(sshConfirm?.source, .screenConfirmation)
        XCTAssertEqual(sshConfirm?.options[0].action, .text("yes\r"))
        XCTAssertEqual(sshConfirm?.options[1].action, .text("no\r"))
    }

    func testRejectsOrdinaryNumberedMarkdownAndLogs() {
        let prose = """
        Here is what I fixed:
        1. Updated the wire codec
        2. Added unit tests
        3. Verified the iOS build

        All checks are green.
        frz@mac programa %
        """
        XCTAssertNil(TerminalPromptParser.parse(screenText: prose, explicitPrompt: nil))

        let trailingSummary = """
        Summary:
        1. Updated the wire codec
        2. Added unit tests
        """
        XCTAssertNil(TerminalPromptParser.parse(screenText: trailingSummary, explicitPrompt: nil))
    }

    func testReaderFormatterStripsBoxCapsAndCollapsesBlankRuns() {
        let raw = """
        ╭──────────────────────────╮
        │ Build succeeded          │
        ╰──────────────────────────╯



            let x = 1
        """
        let formatted = TerminalReaderFormatter.formatLines(from: raw)
        XCTAssertEqual(formatted, ["Build succeeded", "", "    let x = 1"])
    }

    func testTerminalPreviewKeepsAlignedColumnsAndTrimsOnlyWhitespaceScalars() {
        let aligned = "  build" + String(repeating: " ", count: 120) + "done"
        let raw = aligned + " \t\n  cafe\u{0301}\u{00A0}\u{2003}\n│ text      │ \n\nx\u{0600} \n \t\n"
        let expected = aligned + "\n  cafe\u{0301}\n│ text      │\n\nx\u{0600}"
        XCTAssertTrue(GlobalChatTerminal.recent(raw).utf8.elementsEqual(expected.utf8))
        XCTAssertEqual(TerminalReaderFormatter.formatLines(from: raw), [aligned, "  cafe\u{0301}", "text", "", "x\u{0600}"])
    }

    func testTerminalPreviewDropsBlankTailBeforeTakingTheLastRows() {
        let rows = (0...120).map { "row \($0)" }
        let raw = rows.joined(separator: "\t\n") + "\n \t\n\u{3000}\n"
        XCTAssertEqual(GlobalChatTerminal.recent(raw), rows.dropFirst().joined(separator: "\n"))
        XCTAssertEqual(GlobalChatTerminal.recent("a \r\n  b \t"), "a \r\n  b")
        XCTAssertEqual(GlobalChatTerminal.recent(" \n\t\u{2028}"), "")
    }

    func testGhosttyRenderGridConversionPreservesColorsCursorAndCaps() throws {
        let json = """
        {
          "format": "cmux.render-grid.v1",
          "surface_id": "test",
          "state_seq": 1,
          "columns": 80,
          "rows": 3,
          "full": true,
          "cursor": { "row": 1, "column": 4, "visible": true, "style": "block", "blinking": false },
          "styles": [
            { "id": 0, "foreground": "#E6EDF3", "background": "#0F1117", "bold": false, "faint": false, "italic": false, "underline": false, "blink": false, "inverse": false, "invisible": false, "strikethrough": false, "overline": false },
            { "id": 1, "foreground": "#3FB950", "background": "#0F1117", "bold": true, "faint": false, "italic": false, "underline": false, "blink": false, "inverse": false, "invisible": false, "strikethrough": false, "overline": false }
          ],
          "row_spans": [
            { "row": 0, "column": 0, "style_id": 1, "cell_width": 6, "text": "+added" },
            { "row": 1, "column": 0, "style_id": 0, "cell_width": 4, "text": "$ ls" }
          ],
          "active_screen": "primary",
          "scrollback_rows": 1,
          "scrollback_spans": [
            { "row": 0, "column": 0, "style_id": 0, "cell_width": 7, "text": "history" }
          ]
        }
        """

        let styled = try XCTUnwrap(LiveTerminalStyledScreen.fromGhosttyRenderGrid(Data(json.utf8)))
        XCTAssertEqual(styled.fg, "#E6EDF3")
        XCTAssertEqual(styled.bg, "#0F1117")
        XCTAssertEqual(styled.altScreen, false)
        XCTAssertEqual(styled.lines.count, 3)
        XCTAssertEqual(styled.lines[0].first?.t, "history")
        XCTAssertEqual(styled.lines[1].first?.t, "+added")
        XCTAssertEqual(styled.lines[1].first?.s, 1)
        XCTAssertEqual(styled.palette[1].fg, "#3FB950")
        XCTAssertNil(styled.palette[1].bg)
        XCTAssertEqual(styled.palette[1].flags, LiveTerminalStyledScreen.Style.bold)
        // Cursor row 1 in viewport + 1 scrollback line = row 2 in combined lines.
        XCTAssertEqual(styled.cursor, LiveTerminalStyledScreen.Cursor(row: 2, column: 4, visible: true))

        // Verify round-trip Codable compatibility on LiveTerminalScreen.
        let screen = LiveTerminalScreen(
            surfaceID: UUID(),
            title: "zsh",
            text: "history\n+added\n$ ls",
            columns: 80,
            rows: 3,
            styled: styled
        )
        let encoded = try JSONEncoder().encode(screen)
        let decoded = try JSONDecoder().decode(LiveTerminalScreen.self, from: encoded)
        XCTAssertEqual(decoded, screen)

        // When front-trimming drops the cursor's row, the cursor must be discarded rather than shifted onto row 0.
        let trimmed = try XCTUnwrap(LiveTerminalStyledScreen.fromGhosttyRenderGrid(Data(json.utf8), maxLines: 1))
        XCTAssertEqual(trimmed.lines.count, 1)
        XCTAssertEqual(trimmed.cursor, LiveTerminalStyledScreen.Cursor(row: 0, column: 4, visible: true))

        let cursorAtTopJSON = json.replacingOccurrences(of: "\"row\": 1, \"column\": 4", with: "\"row\": 0, \"column\": 2")
        let droppedCursor = try XCTUnwrap(LiveTerminalStyledScreen.fromGhosttyRenderGrid(Data(cursorAtTopJSON.utf8), maxLines: 1))
        XCTAssertNil(droppedCursor.cursor)
    }
}
