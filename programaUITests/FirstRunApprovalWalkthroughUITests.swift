import XCTest

/// Mac walkthrough for first-run help, agent errors and approval prompts: the setup assistant by
/// keyboard, the four agent states in the notifications popover, an approval request that opening
/// never answers, and command confirmations that leave a typed draft alone.
final class FirstRunApprovalWalkthroughUITests: WalkthroughUITestCase {
    private let signInBody = "Sign in to continue. Open the terminal for instructions."
    private let pausedBody = "Work paused. Open the terminal to see what’s needed."
    private let failedBody = "Action failed. Check the terminal for details before you retry."
    private let approvalBody = "Claude wants to run rm -rf build/"

    /// Help > Set Up Programa: Return moves through every step, labels name each control, and
    /// Escape or Done closes the assistant.
    func testSetupAssistantByKeyboard() throws {
        try launchApp()
        openSetupAssistant()
        let panel = require(element("programa.setupAssistant"), "setup assistant")
        requireText("Step 1 of 4")
        requireText("Choose a Look")
        for title in ["Skip Setup", "Skip", "Continue"] {
            XCTAssertTrue(panel.buttons[title].exists, "missing \(title)")
        }
        XCTAssertFalse(panel.buttons["Back"].exists, "the first step has nowhere to go back to")
        capture("setup-1-look", panel)

        app.typeKey(.return, modifierFlags: [])
        requireText("Step 2 of 4")
        requireText("Connect Your Agents")
        for agent in ["Claude Code", "Codex", "OpenCode"] {
            let install = panel.buttons["Install \(agent) integration"]
            XCTAssertTrue(install.exists || element(containing: agent).exists, "no row for \(agent)")
        }
        XCTAssertTrue(panel.buttons["Back"].exists)
        capture("setup-2-agents", panel)

        app.typeKey(.return, modifierFlags: [])
        requireText("Step 3 of 4")
        requireText("Notifications and CLI")
        requireText("Command-Line Tool")
        capture("setup-3-permissions", panel)

        app.typeKey(.return, modifierFlags: [])
        requireText("Step 4 of 4")
        requireText("All Set")
        requireText("A few shortcuts to get you started.")
        XCTAssertFalse(panel.buttons["Skip Setup"].exists, "the last step offers Done, not Skip Setup")
        XCTAssertTrue(panel.buttons["Done"].exists)
        capture("setup-4-finish", panel)

        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !panel.exists }, "Return on Done closes the assistant")

        openSetupAssistant()
        requireText("Step 1 of 4")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !element("programa.setupAssistant").exists }, "Escape is Skip Setup")
    }

    /// Missing sign-in, paused work, a failed action and one approval request each read clearly;
    /// opening the request answers nothing, and the socket still refuses a suggested reply.
    func testAgentStatesAndApprovalRequest() throws {
        let work = fixture.url("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try launchApp()

        // Each program reports its state a few seconds later, after another workspace is in front,
        // as an agent in a background workspace would.
        for (title, report) in [("Sign-in walkthrough", "blocked:kind=auth"), ("Paused walkthrough", "blocked"),
                                ("Failed walkthrough", "error")] {
            let terminal = try openWorkspace(work, title: title)
            _ = try settledText(terminal)
            _ = try socket.call("surface.send_text", [
                "surface_id": terminal.surface,
                "text": "sleep 4; printf '\\033]7501;state=\(report)\\033\\\\'; sleep 600\n",
            ])
        }
        let approval = try openWorkspace(work, title: "Approval walkthrough")
        let approvalBefore = try settledText(approval)
        let home = try openWorkspace(work, title: "Home walkthrough")
        _ = try socket.call("agent.needs_input", [
            "workspace_id": approval.workspace, "surface_id": approval.surface, "kind": "permission",
            "provider": "claude", "session_id": "walkthrough-approval", "title": "Approval walkthrough",
            "body": approvalBody,
            "request": ["tool": "Bash", "command": "rm -rf build/", "path": work.appendingPathComponent("build").path],
        ])
        XCTAssertTrue(waitUntil(15) { notificationCount() >= 4 }, "four notifications were posted")
        let homeBefore = try settledText(home)

        app.typeKey("i", modifierFlags: .command)
        _ = require(notificationRowQuery().firstMatch, "notifications popover rows")
        var spokenRows = notificationRows().map(spoken)
        attach(spokenRows.joined(separator: "\n"), named: "notification rows as read")
        for body in [signInBody, pausedBody, failedBody, approvalBody] {
            XCTAssertTrue(spokenRows.contains { $0.contains(body) }, "no row reads “\(body)”")
        }
        capture("agent-states-popover")

        // Keyboard: Tab reaches the approval request; Space opens its workspace.
        let approvalRow = try XCTUnwrap(notificationRows().first { spoken($0).contains(approvalBody) })
        if requireKeyboardReach(approvalRow, "the approval request", maxPresses: 16) {
            app.typeKey(" ", modifierFlags: [])
        } else {
            approvalRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }
        XCTAssertTrue(waitUntil(5) {
            ((try? socket.call("workspace.current", [:]))?["workspace_id"] as? String) == approval.workspace
                || element("sidebarWorkspace.\(approval.workspace)").isSelected
        }, "opening the request shows its workspace")
        capture("approval-opened")
        XCTAssertEqual(try settledText(home), homeBefore, "keys pressed in the popover reached the terminal behind it")

        // Opening answered nothing, and a suggested reply over the socket is refused.
        XCTAssertEqual(try settledText(approval), approvalBefore, "opening the request typed into the terminal")
        do {
            _ = try socket.call("surface.send_text", ["surface_id": approval.surface, "text": "y\n"])
            XCTFail("a reply reached a terminal that is waiting on an approval prompt")
        } catch WalkthroughSocketError.rpc(let code, _) {
            XCTAssertEqual(code, "agent_awaiting_approval")
        }
        XCTAssertEqual(try settledText(approval), approvalBefore, "nothing reached the agent")
        try assertNoApprovalRecorded()

        // A narrow window keeps every state readable.
        try selectWorkspace(home)
        let window = app.windows.firstMatch
        let wide = window.frame.width
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -2, dy: -2))
        corner.press(forDuration: 0.2, thenDragTo: corner.withOffset(CGVector(dx: -(wide - 560), dy: 0)))
        attach("window width \(wide) -> \(window.frame.width)", named: "narrow window")
        XCTAssertLessThan(window.frame.width, wide, "the window did not narrow")
        app.typeKey("i", modifierFlags: .command)
        _ = require(notificationRowQuery().firstMatch, "popover in a narrow window")
        spokenRows = notificationRows().map(spoken)
        for body in [signInBody, pausedBody, failedBody] {
            XCTAssertTrue(spokenRows.contains { $0.contains(body) }, "narrow window lost “\(body)”")
        }
        for row in notificationRows() {
            XCTAssertTrue(row.isHittable, "row not reachable in a narrow window: \(spoken(row))")
        }
        capture("agent-states-narrow-window")
    }

    /// A project's command and recipe show exactly what they would run or type and where; Cancel
    /// leaves the person's draft as it was and nothing reaches the terminal while they decide.
    func testCommandConfirmationKeepsDraft() throws {
        let work = fixture.url("project")
        let marker = fixture.url("deploy-ran")
        let command = "touch \(marker.path)"
        try fixture.write("""
        {
          "commands": [{ "name": "Walkthrough deploy", "description": "Synthetic command", "command": "\(command)" }],
          "recipes": [{ "name": "Walkthrough recipe", "description": "Synthetic recipe", "prompt": "walkthrough recipe prompt" }]
        }
        """, to: "project/programa.json")
        try launchApp()
        let terminal = try openWorkspace(work, title: "Draft walkthrough")
        _ = try settledText(terminal)
        app.typeText("draft-keep-me")
        XCTAssertTrue(waitUntil(5) { (try? terminalText(terminal))?.contains("draft-keep-me") == true }, "draft typed")
        let draft = try settledText(terminal)

        runPaletteEntry("Walkthrough recipe")
        requireText("Insert types this prompt in the focused terminal. Press Return there to submit it. Cancel leaves your draft unchanged.")
        requireText("walkthrough recipe prompt")
        XCTAssertTrue(element(containing: "Insert").exists && element(containing: "Cancel").exists)
        XCTAssertEqual(try terminalText(terminal), draft, "the prompt reached the terminal before a decision")
        capture("recipe-confirmation")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !element(containing: "Insert types this prompt").exists }, "Escape cancels")
        XCTAssertEqual(try settledText(terminal), draft, "Cancel must leave the draft unchanged")

        runPaletteEntry("Walkthrough deploy")
        requireText("Run starts this command now. Cancel leaves the terminal unchanged.")
        requireText(command)
        let trust = app.checkBoxes["Always trust commands from this folder"]
        if trust.exists {
            XCTAssertEqual(trust.value as? Int, 0, "trusting the folder must be an explicit choice")
        }
        XCTAssertEqual(try terminalText(terminal), draft, "the command reached the terminal before a decision")
        capture("command-confirmation")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !element(containing: "Run starts this command now").exists }, "Escape cancels")
        XCTAssertEqual(try settledText(terminal), draft, "Cancel must leave the terminal unchanged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the command ran without approval")
        try assertNoApprovalRecorded()
    }

    // MARK: Steps

    private func openSetupAssistant() {
        let help = app.menuBars.menuBarItems["Help"]
        require(help, "Help menu").click()
        require(app.menuItems["Set Up Programa…"], "Set Up Programa… menu item").click()
        _ = require(element("programa.setupAssistant"), "setup assistant")
    }

    private func runPaletteEntry(_ name: String) {
        app.typeKey("p", modifierFlags: [.command, .shift])
        app.typeText(name)
        let first = element("CommandPaletteResultRow.0")
        XCTAssertTrue(waitUntil(8) { first.exists && spoken(first).contains(name) },
                      "palette did not offer \(name): \(spoken(first))")
        app.typeKey(.return, modifierFlags: [])
    }

    private func notificationCount() -> Int {
        let list = try? socket.call("notification.list", [:])
        return (list?["notifications"] as? [Any])?.count ?? 0
    }

    private func notificationRowQuery() -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "NotificationPopoverRow."))
    }

    private func notificationRows() -> [XCUIElement] {
        notificationRowQuery().allElementsBoundByIndex
    }
}
