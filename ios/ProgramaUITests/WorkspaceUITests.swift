import XCTest

/// What a paired phone does with the Mac's workspaces. scripts/run-phone-harness.sh puts the Mac in the state
/// each test names, runs the test, then checks what reached the agent, the repository and the system.
@MainActor
final class WorkspaceUITests: PhoneUITestCase {
    /// The first look at the Mac's workspaces after pairing, when the phone fetches everything at once.
    func testShowsTheSharedWorkspace() throws {
        let app = launch()
        require(element(app.buttons, containing: try setting("WORKSPACE")), "the shared workspace", in: app, timeout: 120)
        attachScreenshot(named: "phone-workspaces")
    }

    // MARK: - Agent prompts

    func testAllowsTheExactCommandTheAgentAsksFor() throws {
        let command = try setting("COMMAND")
        let app = launch()
        let card = element(app.buttons, containing: "Permission to run: \(command)")
        require(card, "the exact command", in: app, timeout: 120)
        attachScreenshot(named: "phone-approval")
        app.buttons["Allow"].firstMatch.tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 30), "The approval is still up. On screen: \(visibleText(in: app))")
        attachScreenshot(named: "phone-allowed")
    }

    /// The card names the file, never a placeholder, and has no Allow: the hook reports no whole command for an
    /// edit, so it is answered from the terminal that shows it.
    func testAnswersAFileEditFromItsTerminal() throws {
        let app = launch()
        let card = element(app.buttons, containing: "Permission to use Edit on \(try setting("FILE_NAME"))")
        require(card, "the file the agent asks to edit", in: app, timeout: 120)
        attachScreenshot(named: "phone-edit-approval")
        XCTAssertFalse(card.label.contains("<path>"), "The card hides the path: \(card.label)")
        XCTAssertFalse(app.buttons["Allow"].exists, "An edit must be reviewed before it is allowed")
        app.buttons["Review"].firstMatch.tap()
        require(element(app.staticTexts, containing: "Do you want to make this edit?"), "the terminal's question", in: app)
        let allow = app.buttons["Allow (Enter)"]
        require(allow, "Allow (Enter)", in: app)
        attachScreenshot(named: "phone-edit-terminal")
        allow.tap()
        XCTAssertTrue(allow.waitForNonExistence(timeout: 30), "The approval is still up. On screen: \(visibleText(in: app))")
    }

    func testPicksAnOptionOfAQuestion() throws {
        let app = launch()
        let card = element(app.buttons, containing: try setting("QUESTION"))
        require(card, "the exact question", in: app, timeout: 120)
        let first = app.buttons["1. \(try setting("FIRST_OPTION"))"], second = app.buttons["2. \(try setting("SECOND_OPTION"))"]
        require(first, "the first option", in: app)
        require(second, "the second option", in: app)
        attachScreenshot(named: "phone-question")
        second.tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 30), "The question is still up. On screen: \(visibleText(in: app))")
    }

    /// A menu no hook reports: the phone shows the terminal's last lines and can type and press keys there.
    func testRepliesToAMenuAndClosesItWithEscape() throws {
        let app = launch()
        openWorkspace(in: app)
        require(element(app.staticTexts, containing: "Select a model"), "the menu in the terminal", in: app, timeout: 60)
        XCTAssertFalse(element(app.staticTexts, containing: "Answer on").exists, "The phone sends the person to the Mac")
        attachScreenshot(named: "phone-menu")
        let field = app.descendants(matching: .any).matching(NSPredicate(
            format: "placeholderValue IN %@", ["Reply or type to terminal…", "Or type a custom reply…"]
        )).firstMatch
        require(field, "the reply field", in: app)
        field.tap()
        // The keyboard and the app each have a button called Send, so each is found by a query only it matches.
        send(try setting("REPLY"), from: field, with: app.keyboards.buttons["Send"], named: "keyboard", in: app)
        send(try setting("SECOND_REPLY"), from: field, with: app.buttons["WorkspaceReplySend"], named: "app", in: app)
        let keys = app.buttons["Show Terminal Keys"]
        if keys.waitForExistence(timeout: 10) { keys.tap() }
        for key in ["Ctrl-C", "Enter"] {
            require(app.buttons[key].firstMatch, "the key \(key)", in: app)
        }
        app.buttons["Esc"].firstMatch.tap()
        XCTAssertTrue(
            element(app.staticTexts, containing: "claude: escape").waitForExistence(timeout: 30),
            "The menu is still open. On screen: \(visibleText(in: app))"
        )
    }

    /// The person starts typing at the Mac after the prompt appeared: the phone's answer would land in their text.
    func testAllowIsRefusedWhileThePersonTypesAtTheMac() throws {
        let app = launch()
        let card = element(app.buttons, containing: "Permission to run: \(try setting("COMMAND"))")
        require(card, "the exact command", in: app, timeout: 120)
        try waitForTheMac()
        XCTAssertTrue(card.exists, "Typing at the Mac closed the prompt on the phone")
        app.buttons["Allow"].firstMatch.tap()
        let alert = app.alerts["Action Failed"]
        require(alert, "a refusal", in: app)
        attachScreenshot(named: "phone-refused")
        alert.buttons["OK"].tap()
        XCTAssertTrue(card.waitForExistence(timeout: 10), "The refused answer closed the prompt")
        XCTAssertTrue(app.buttons["Allow"].firstMatch.exists, "The prompt can no longer be answered")
    }

    /// A command with something hidden, such as an email address, has no Allow on its card. It is answered from the
    /// terminal, with the same rule.
    func testAllowEnterIsRefusedWhileThePersonTypesAtTheMac() throws {
        let app = launch()
        let card = element(app.buttons, containing: "Permission to run: \(try setting("COMMAND"))")
        require(card, "the approval", in: app, timeout: 120)
        XCTAssertFalse(app.buttons["Allow"].exists, "A command that is not shown whole must be reviewed first")
        app.buttons["Review"].firstMatch.tap()
        let allow = app.buttons["Allow (Enter)"]
        require(allow, "Allow (Enter)", in: app)
        try waitForTheMac()
        XCTAssertTrue(allow.exists, "Typing at the Mac closed the prompt on the phone")
        allow.tap()
        let refusal = element(app.staticTexts, containing: "This changed on your computer.")
        require(refusal, "a refusal", in: app)
        attachScreenshot(named: "phone-enter-refused")
        XCTAssertTrue(allow.exists, "The refused answer closed the prompt")
    }

    // MARK: - Changes

    func testCommentsOnAChangedLine() throws {
        let app = launch()
        openChanges(in: app)
        for line in [try setting("LINE"), try setting("OTHER_LINE")] {
            require(element(app.descendants(matching: .any), containing: "+\(line)"), "the added line \(line)", in: app)
        }
        attachScreenshot(named: "phone-changes")
        let line = element(app.descendants(matching: .any), containing: "+\(try setting("LINE"))")
        line.tap()
        let field = app.descendants(matching: .any)
            .matching(NSPredicate(format: "placeholderValue == %@", "What should change here?")).firstMatch
        require(field, "the comment field", in: app)
        field.tap()
        field.typeText("discard me")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 10), "Cancel left the draft open")
        require(line, "the original line after Cancel", in: app)
        line.tap()
        require(field, "a fresh comment field", in: app)
        XCTAssertFalse(app.buttons["Add"].isEnabled, "The editor kept the discarded text")
        field.tap()
        let comment = try setting("COMMENT")
        field.typeText(comment)
        app.buttons["Add"].tap()
        require(app.buttons["Send 1 comment to the agent"], "the comment to be pending", in: app)
        require(app.staticTexts[comment], "the comment under its line", in: app)
        attachScreenshot(named: "phone-comment")
    }

    func testDeletesItsComment() throws {
        let app = launch()
        openChanges(in: app)
        let comment = app.staticTexts[try setting("COMMENT")]
        require(comment, "the comment", in: app)
        app.buttons["Delete Comment"].firstMatch.tap()
        XCTAssertTrue(comment.waitForNonExistence(timeout: 30), "The comment is still there")
        attachScreenshot(named: "phone-comment-deleted")
    }

    func testSendsBothCommentsToTheAgent() throws {
        let app = launch()
        openChanges(in: app)
        require(app.staticTexts[try setting("COMMENT")], "the phone's comment", in: app)
        require(app.staticTexts[try setting("MAC_COMMENT")], "the Mac's comment", in: app)
        attachScreenshot(named: "phone-both-comments")
        app.buttons["Send 2 comments to the agent"].tap()
        require(app.alerts["Sent to the agent."], "the comments to be sent", in: app)
    }

    func testAsksTheAgentToFixAFile() throws {
        let app = launch()
        openChanges(in: app)
        openActions(of: try setting("FILE_NAME"), in: app)
        app.buttons["Ask the Agent to Fix"].tap()
        require(app.alerts["Sent to the agent."], "the request to be sent", in: app)
    }

    func testRefusesToRevertAFileThatChangedSinceItWasShown() throws {
        let app = launch()
        openChanges(in: app)
        let file = try setting("FILE_NAME")
        require(element(app.staticTexts, containing: file), file, in: app)
        try waitForTheMac()
        revert(file, in: app)
        let alert = app.alerts["The changes you opened are out of date. Reload to see the current changes."]
        require(alert, "the revert to be refused", in: app)
        attachScreenshot(named: "phone-stale-revert")
        alert.buttons["Reload"].tap()
        require(element(app.descendants(matching: .any), containing: "+extra"), "the line added on the Mac", in: app)
        attachScreenshot(named: "phone-reloaded-changes")
    }

    func testRevertsAFileAfterNamingIt() throws {
        let app = launch()
        openChanges(in: app)
        let file = try setting("FILE_NAME"), line = try setting("LINE")
        revert(file, in: app)
        XCTAssertTrue(
            element(app.descendants(matching: .any), containing: "+\(line)").waitForNonExistence(timeout: 30),
            "The diff still shows \(line)"
        )
        attachScreenshot(named: "phone-reverted")
    }

    // MARK: - Keep awake and access

    func testShowsTheMacIsKeptAwake() { checkAwakeStatus("Programa is keeping your Mac awake") }

    func testShowsTheMacCanSleep() { checkAwakeStatus("Your Mac can sleep") }

    func testShowsKeepAwakeIsOff() { checkAwakeStatus("Keep Mac Awake While Agents Run is off on your Mac") }

    func testClearsTheWorkspacesWhenAccessIsRemoved() throws {
        let app = launch()
        let workspace = element(app.buttons, containing: try setting("WORKSPACE"))
        require(workspace, "the shared workspace", in: app, timeout: 60)
        try waitForTheMac()
        let cleared = workspace.waitForNonExistence(timeout: 15)
        let told = element(app.staticTexts, containing: "This iPhone no longer has access.").waitForExistence(timeout: 5)
        attachScreenshot(named: "phone-access-removed")
        XCTAssertTrue(cleared, "The phone still shows the Mac's workspace")
        XCTAssertTrue(told, "The phone doesn't say it was removed. On screen: \(visibleText(in: app))")
    }

    func testForgetsTheComputer() throws {
        // Fails outside the harness, before it unpairs a simulator someone uses.
        _ = try setting("WORKSPACE")
        let app = launch()
        openSettings(in: app)
        app.buttons["Forget Computer…"].tap()
        let confirm = app.buttons["Forget Computer"]
        require(confirm, "a confirmation", in: app)
        confirm.tap()
        require(app.buttons["Scan Pairing Code"], "the pairing screen", in: app)
    }

    // MARK: - Steps

    /// Types a reply and sends it with one of the two Send buttons.
    private func send(
        _ reply: String, from field: XCUIElement, with button: XCUIElement, named name: String, in app: XCUIApplication
    ) {
        field.typeText(reply)
        require(button, "the \(name)'s Send button", in: app)
        attachScreenshot(named: "phone-reply-typed-\(name)")
        button.tap()
        // A reply the Mac refuses comes back into the field.
        let refused = app.staticTexts["Your computer didn’t accept that input. Try again."].waitForExistence(timeout: 5)
        attachScreenshot(named: "phone-reply-sent-\(name)")
        XCTAssertFalse(refused, "The Mac refused the reply sent with the \(name)'s button")
        XCTAssertFalse((field.value as? String ?? "").contains(reply), "The \(name)'s Send left the reply in the field")
    }

    private func openWorkspace(in app: XCUIApplication) {
        let name = ProcessInfo.processInfo.environment["PROGRAMA_PHONE_HARNESS_WORKSPACE"] ?? ""
        let workspace = element(app.buttons, containing: name)
        require(workspace, "the workspace in \(name)", in: app, timeout: 60)
        workspace.tap()
        require(app.buttons["Info"], "the workspace's screen", in: app)
    }

    private func openChanges(in app: XCUIApplication) {
        openWorkspace(in: app)
        app.buttons["Changes"].tap()
        require(app.navigationBars["Changes"], "the changes", in: app)
    }

    /// The menu in the header of one file, found by the header's row.
    private func openActions(of file: String, in app: XCUIApplication) {
        let header = element(app.staticTexts, containing: file)
        require(header, file, in: app)
        let row = header.frame
        let menus = app.buttons.matching(identifier: "File Actions").allElementsBoundByIndex
        guard let menu = menus.first(where: { $0.frame.minY < row.maxY && $0.frame.maxY > row.minY }) else {
            return XCTFail("No File Actions beside \(file) at \(row), only at \(menus.map(\.frame))")
        }
        menu.tap()
    }

    private func revert(_ file: String, in app: XCUIApplication) {
        openActions(of: file, in: app)
        app.buttons["Revert This File"].tap()
        require(element(app.staticTexts, containing: "This discards your changes to \(file)"), "a confirmation that names \(file)", in: app)
        attachScreenshot(named: "phone-revert-confirmation")
        app.buttons["Revert"].tap()
    }

    private func openSettings(in app: XCUIApplication) {
        let settings = app.buttons["Settings"]
        require(settings, "the Settings button", in: app, timeout: 60)
        settings.tap()
    }

    private func checkAwakeStatus(_ label: String) {
        let app = launch()
        openSettings(in: app)
        require(app.staticTexts[label], "\"\(label)\"", in: app, timeout: 60)
        attachScreenshot(named: "phone-awake-status")
    }
}
