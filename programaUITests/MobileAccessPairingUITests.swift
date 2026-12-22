import XCTest

/// The Mac's side of scripts/run-phone-harness.sh: turns on Mobile Access, copies a pairing code, waits for the
/// phone to use it, then does what a person at the Mac would do, one step at a time, as the script asks. The
/// script takes the code from the pasteboard and drives the phone.
///
/// The pairing code is a live credential and is on screen as a QR code until the phone pairs, so this test never
/// reads the code and takes no screenshot while it shows.
final class MobileAccessPairingUITests: XCTestCase {
    private static let phoneFinishedFileVariable = "PROGRAMA_PHONE_HARNESS_FINISHED_FILE"
    /// Directory where the script leaves the steps as files 1, 2, 3…: an action, then its argument, a line each.
    private static let stepsVariable = "PROGRAMA_PHONE_HARNESS_STEPS_DIR"
    /// The first step of a run that goes on with a phone an earlier run paired.
    private static let firstStepVariable = "PROGRAMA_PHONE_HARNESS_FIRST_STEP"

    private var app = XCUIApplication()
    private var settings: XCUIElement { app.windows["programa.settings"] }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testPairsWithThePhone() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let phoneFinishedFile = environment[Self.phoneFinishedFileVariable],
              let steps = environment[Self.stepsVariable] else {
            throw XCTSkip("Needs a phone to pair with; run scripts/run-phone-harness.sh")
        }
        launchApp()
        openSettings(at: "integrations.iphoneConnection", search: "Mobile Access")
        click("Turn On Mobile Access", in: settings, timeout: 15)
        click("Pair a Phone…", in: settings, timeout: 60)
        click("Copy Pairing Code", in: settings, timeout: 45)

        let paired = settings.buttons["Remove Access"]
        let phoneFinished = { FileManager.default.fileExists(atPath: phoneFinishedFile) }
        // The code expires after 300 s, so the phone pairs within that or never.
        waitUntil(timeout: 330) { paired.exists || phoneFinished() }
        XCTAssertTrue(paired.waitForExistence(timeout: 5), "The Mac does not list the phone as paired")
        XCTAssertFalse(settings.buttons["Copy Pairing Code"].exists, "The used pairing code is still on screen")
        attachScreenshot(named: "mac-paired")

        checkEverythingIsOff()
        turn("View Workspaces", on: true)
        turn("Control Workspaces", on: true)
        XCTAssertTrue(paired.exists, "The Mac no longer lists the phone as paired")
        attachScreenshot(named: "mac-permissions")
        closeSettings()
        try perform(stepsIn: steps, from: 1, until: phoneFinished)
    }

    /// The app again, after a step that failed. It ended without quitting, so it asks before it lets the phone back in.
    func testGoesOnWithThePairedPhone() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let phoneFinishedFile = environment[Self.phoneFinishedFileVariable],
              let steps = environment[Self.stepsVariable],
              let firstStep = environment[Self.firstStepVariable].flatMap(Int.init) else {
            throw XCTSkip("Needs a paired phone; run scripts/run-phone-harness.sh")
        }
        launchApp()
        openSettings(at: "integrations.iphoneConnection", search: "Mobile Access")
        let resume = settings.buttons["Resume Mobile Access"], paired = settings.buttons["Remove Access"]
        waitUntil(timeout: 30) { resume.exists || paired.exists }
        if resume.exists { resume.click() }
        XCTAssertTrue(paired.waitForExistence(timeout: 60), "The Mac does not list the phone as paired")
        turn("View Workspaces", on: true)
        turn("Control Workspaces", on: true)
        attachScreenshot(named: "mac-restarted")
        closeSettings()
        try perform(stepsIn: steps, from: firstStep) { FileManager.default.fileExists(atPath: phoneFinishedFile) }
    }

    private func launchApp() {
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        app.launch()
        if !app.wait(for: .runningForeground, timeout: 10) { app.activate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "Expected the main window")
    }

    private func perform(stepsIn steps: String, from first: Int, until phoneFinished: () -> Bool) throws {
        // Quitting would take the connection the phone is using with it, so a failed step must not end the test.
        continueAfterFailure = true
        for number in first... {
            let file = "\(steps)/\(number)"
            waitUntil(timeout: 600) { FileManager.default.fileExists(atPath: file) || phoneFinished() }
            guard let step = try? String(contentsOfFile: file, encoding: .utf8) else { break }
            let failures = testRun?.failureCount ?? 0
            let lines = step.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            XCTContext.runActivity(named: "Step \(number): \(lines[0])") { _ in
                perform(lines[0], lines.count > 1 ? lines[1] : "")
            }
            let passed = testRun?.failureCount == failures
            // The runner can write only inside its own container; the script looks there.
            try (passed ? "passed" : "failed").write(
                toFile: NSTemporaryDirectory() + "programa-phone-harness-step-\(number)", atomically: true, encoding: .utf8
            )
        }
    }

    // MARK: - Steps

    private func perform(_ action: String, _ argument: String) {
        switch action {
        case "run":
            focusTerminal()
            app.typeText(argument + "\n")
        case "type":
            focusTerminal()
            app.typeText(argument)
        case "expect-no-review":
            XCTAssertFalse(app.buttons["Refresh diff"].waitForExistence(timeout: 5), "A Review panel opened by itself")
            attachScreenshot(named: "mac-no-review")
        case "open-review":
            openReviewPanel(showing: argument)
        case "expect-text":
            XCTAssertTrue(text(argument, in: app).waitForExistence(timeout: 20), "Expected \"\(argument)\" on the Mac")
            attachScreenshot(named: "mac-review")
        case "comment":
            // <changed line>|<comment>
            let parts = argument.split(separator: "|").map(String.init)
            comment(on: parts[0], parts[1])
        case "keep-awake":
            openSettings(at: "app.keepMacAwake", search: "Keep Mac Awake")
            turn("Keep Mac Awake While Agents Run", on: argument == "on")
            closeSettings()
        case "remove-access":
            openSettings(at: "integrations.iphoneConnection", search: "Mobile Access")
            click("Remove Access", in: settings, timeout: 10)
            confirm("Remove Access")
            XCTAssertTrue(settings.buttons["Pair a Phone…"].waitForExistence(timeout: 20), "The phone is still paired")
            attachScreenshot(named: "mac-access-removed")
        case "pair":
            if !settings.exists { openSettings(at: "integrations.iphoneConnection", search: "Mobile Access") }
            click("Pair a Phone…", in: settings, timeout: 10)
            click("Copy Pairing Code", in: settings, timeout: 45)
        case "expect-all-off":
            XCTAssertTrue(settings.buttons["Remove Access"].waitForExistence(timeout: 30), "The phone did not pair again")
            checkEverythingIsOff()
            attachScreenshot(named: "mac-paired-again")
        case "turn-off-access":
            click("Turn Off", in: settings, timeout: 10)
            confirm("Turn Off")
            XCTAssertTrue(
                settings.buttons["Turn On Mobile Access"].waitForExistence(timeout: 20), "Mobile Access is still on"
            )
            closeSettings()
        default:
            XCTFail("Unknown step \(action)")
        }
    }

    /// Left of the middle, so it is the terminal with and without a Review panel beside it.
    private func focusTerminal() {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.7)).click()
    }

    /// The palette opens another panel each time, so one that is already open stays the only one.
    private func openReviewPanel(showing file: String) {
        guard !app.buttons["Refresh diff"].exists else { return }
        focusTerminal()
        app.typeKey("p", modifierFlags: [.command, .shift])
        let search = app.textFields["CommandPaletteSearchField"]
        XCTAssertTrue(search.waitForExistence(timeout: 10), "Expected the command palette")
        search.typeText("Open Review Panel")
        let row = app.descendants(matching: .any).matching(identifier: "CommandPaletteResultRow.0").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Expected Open Review Panel in the palette")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.buttons["Refresh diff"].waitForExistence(timeout: 30), "The Review panel did not open")
        attachScreenshot(named: "mac-review-opened")
        XCTAssertTrue(text(file, in: app).waitForExistence(timeout: 30), "The Review panel does not show \(file)")
    }

    private func comment(on line: String, _ comment: String) {
        let changed = text(line, in: app)
        XCTAssertTrue(changed.waitForExistence(timeout: 10), "The Review panel does not show \"\(line)\"")
        changed.click()
        let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Add a comment…")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Expected the comment field")
        field.click()
        field.typeText(comment + "\n")
        XCTAssertTrue(text(comment, in: app).waitForExistence(timeout: 10), "The comment is not listed")
        attachScreenshot(named: "mac-comment")
    }

    private func openSettings(at item: String, search query: String) {
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 15), "Expected the Settings window")
        let search = settings.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10), "Expected the Settings search field")
        search.click()
        app.typeKey("a", modifierFlags: .command)
        search.typeText(query)
        let row = settings.descendants(matching: .any).matching(identifier: "SettingsSearchResult.\(item)").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Expected \(query) in the Settings search results")
        row.click()
    }

    private func closeSettings() {
        settings.buttons[XCUIIdentifierCloseWindow].click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10), "Expected the Settings window to close")
    }

    private func confirm(_ title: String) {
        let button = app.descendants(matching: .any)
            .matching(NSPredicate(format: "elementType IN %@", [
                XCUIElement.ElementType.sheet.rawValue, XCUIElement.ElementType.dialog.rawValue,
                XCUIElement.ElementType.alert.rawValue,
            ])).buttons[title].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Expected a confirmation with \"\(title)\"")
        button.click()
    }

    /// Asks only text for its value. The value of a scroll bar is a number, and `CONTAINS` on a number throws
    /// inside the app that is asked.
    private func text(_ text: String, in element: XCUIElement) -> XCUIElement {
        let types = [XCUIElement.ElementType.staticText, .textView, .textField].map { NSNumber(value: $0.rawValue) }
        return element.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ OR (elementType IN %@ AND value CONTAINS %@)", text, types, text
        )).firstMatch
    }

    private func checkEverythingIsOff() {
        for title in ["View Workspaces", "Control Workspaces", "Share Global Chat", "Allow Browsee Control"] {
            guard let toggle = toggle(beside: title) else { continue }
            XCTAssertEqual(isOn(toggle), false, "A fresh pairing must start with \"\(title)\" off, not \(state(toggle))")
        }
    }

    private func click(_ title: String, in window: XCUIElement, timeout: TimeInterval) {
        let button = window.buttons[title]
        if !button.waitForExistence(timeout: timeout) {
            attachScreenshot(named: "mac-missing-button")
            XCTFail("Expected the button \"\(title)\"")
        }
        button.click()
    }

    /// Finds the switch by the row its title is in: the switch itself may carry no label.
    private func toggle(beside title: String) -> XCUIElement? {
        let text = settings.staticTexts
            .matching(NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", title, title)).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10), "Expected the title \"\(title)\"")
        let row = text.frame
        let switches = [settings.switches, settings.checkBoxes, settings.toggles].flatMap(\.allElementsBoundByIndex)
        let toggle = switches.first { $0.frame.minY < row.maxY && $0.frame.maxY > row.minY }
        if toggle == nil {
            let found = switches.map { "\($0.elementType.rawValue) \"\($0.label)\" \($0.frame)" }
            XCTFail("No switch beside \"\(title)\" at \(row). Switches: \(found)")
        }
        return toggle
    }

    /// Nil when the switch reports neither on nor off, so an unreadable switch passes no check.
    private func isOn(_ toggle: XCUIElement) -> Bool? {
        switch state(toggle) {
        case "1", "true": true
        case "0", "false": false
        default: nil
        }
    }

    private func state(_ toggle: XCUIElement) -> String { toggle.value.map { "\($0)" } ?? "missing" }

    private func turn(_ title: String, on: Bool) {
        guard let toggle = toggle(beside: title) else { return }
        waitUntil(timeout: 10) { toggle.isEnabled }
        guard let isOnNow = isOn(toggle) else { return XCTFail("\"\(title)\" is neither on nor off: \(state(toggle))") }
        if isOnNow != on { toggle.click() }
        waitUntil(timeout: 5) { isOn(toggle) == on }
        XCTAssertEqual(isOn(toggle), on, "\"\(title)\" has the value \(state(toggle))")
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
    }

    private func attachScreenshot(named name: String) {
        // Shown beside the QR code, so while it is there the code is too. Looked for on both sides of the
        // screenshot, because the code can appear or go while it is taken.
        let code = settings.buttons["Copy Pairing Code"]
        guard !code.exists else { return }
        let screenshot = XCUIScreen.main.screenshot()
        guard !code.exists else { return }
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
