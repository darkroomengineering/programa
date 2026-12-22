import XCTest

/// The Mac's side of scripts/run-phone-harness.sh: turns on Mobile Access, copies a pairing code and waits for the
/// phone to use it. The script takes the code from the pasteboard and drives the phone.
///
/// The pairing code is a live credential and is on screen as a QR code until the phone pairs, so this test never
/// reads the code and takes no screenshot while it shows.
final class MobileAccessPairingUITests: XCTestCase {
    private static let phoneFinishedFileVariable = "PROGRAMA_PHONE_HARNESS_FINISHED_FILE"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testPairsWithThePhone() throws {
        guard let phoneFinishedFile = ProcessInfo.processInfo.environment[Self.phoneFinishedFileVariable] else {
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

        // Quitting now would take the connection the phone is checking with it.
        waitUntil(timeout: 300, phoneFinished)
        XCTAssertTrue(paired.exists, "The Mac no longer lists the phone as paired")
    }

    private func click(_ title: String, in window: XCUIElement, timeout: TimeInterval) {
        let button = window.buttons[title]
        if !button.waitForExistence(timeout: timeout) {
            if !window.buttons["Copy Pairing Code"].exists { attachScreenshot(named: "mac-missing-button") }
            XCTFail("Expected the button \"\(title)\"")
        }
        button.click()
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
