import XCTest

/// The Mac's side of scripts/run-phone-harness.sh: turns on Mobile Access, copies a pairing code and waits for the
/// phone to use it. The script takes the code from the pasteboard and drives the phone.
///
/// The pairing code is a live credential and is on screen as a QR code until the phone pairs, so this test never
/// reads the code and takes no screenshot while it shows.
final class MobileAccessPairingUITests: XCTestCase {
    private static let phoneFinishedFileVariable = "PROGRAMA_PHONE_HARNESS_FINISHED_FILE"
    /// Shell line that starts the harness's agent in the terminal once the phone may answer it.
    private static let agentCommandVariable = "PROGRAMA_PHONE_HARNESS_AGENT_COMMAND"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testPairsWithThePhone() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let phoneFinishedFile = environment[Self.phoneFinishedFileVariable],
              let agentCommand = environment[Self.agentCommandVariable] else {
            throw XCTSkip("Needs a phone to pair with; run scripts/run-phone-harness.sh")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        app.launch()
        if !app.wait(for: .runningForeground, timeout: 10) { app.activate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "Expected the main window")

        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows["programa.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15), "Expected the Settings window")
        let search = settings.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10), "Expected the Settings search field")
        search.click()
        search.typeText("Mobile Access")
        let row = settings.descendants(matching: .any)
            .matching(identifier: "SettingsSearchResult.integrations.iphoneConnection").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Expected Mobile Access in the Settings search results")
        row.click()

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

        turnOn("View Workspaces", in: settings)
        turnOn("Control Workspaces", in: settings)
        XCTAssertTrue(paired.exists, "The Mac no longer lists the phone as paired")
        attachScreenshot(named: "mac-permissions")
        settings.buttons[XCUIIdentifierCloseWindow].click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10), "Expected the Settings window to close")
        let terminal = app.windows.firstMatch
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)).click()
        app.typeText(agentCommand + "\n")

        // Quitting now would take the connection the phone is checking with it.
        waitUntil(timeout: 300, phoneFinished)
        attachScreenshot(named: "mac-agent-finished")
    }

    private func click(_ title: String, in window: XCUIElement, timeout: TimeInterval) {
        let button = window.buttons[title]
        if !button.waitForExistence(timeout: timeout) {
            if !window.buttons["Copy Pairing Code"].exists { attachScreenshot(named: "mac-missing-button") }
            XCTFail("Expected the button \"\(title)\"")
        }
        button.click()
    }

    /// Finds the switch by the row its title is in: the switch itself may carry no label.
    private func turnOn(_ title: String, in window: XCUIElement) {
        let text = window.staticTexts
            .matching(NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", title, title)).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10), "Expected the title \"\(title)\"")
        let row = text.frame
        let switches = [window.switches, window.checkBoxes, window.toggles].flatMap(\.allElementsBoundByIndex)
        guard let toggle = switches.first(where: { $0.frame.minY < row.maxY && $0.frame.maxY > row.minY }) else {
            let found = switches.map { "\($0.elementType.rawValue) \"\($0.label)\" \($0.frame)" }
            return XCTFail("No switch beside \"\(title)\" at \(row). Switches: \(found)")
        }
        let isOn = { ["1", "true"].contains("\(toggle.value ?? "")") }
        waitUntil(timeout: 10) { toggle.isEnabled }
        toggle.click()
        waitUntil(timeout: 5, isOn)
        XCTAssertTrue(isOn(), "Expected \"\(title)\" to be on, but its value is \(toggle.value ?? "missing")")
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
    }

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
