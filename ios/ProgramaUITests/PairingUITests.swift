import XCTest

/// The phone's side of scripts/run-phone-harness.sh, which pairs it with a Mac app on the same machine.
///
/// The pairing code is a live credential. It reaches the phone on the simulator's pasteboard and this
/// test never reads it, so it cannot end up in a failure message or in the test's activity log.
@MainActor
final class PairingUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testLaunchesToThePairingScreen() {
        let app = launch()
        XCTAssertTrue(app.buttons["Scan Pairing Code"].waitForExistence(timeout: 60), "Expected the pairing screen")
        attachScreenshot(named: "phone-launched")
    }

    func testPairsWithTheCodeOnThePasteboard() {
        let app = launch()
        let paste = app.buttons["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 60), "Expected the Paste button")
        paste.tap()

        let settings = app.buttons["Settings"]
        if !settings.waitForExistence(timeout: 90) {
            attachScreenshot(named: "phone-not-paired")
            XCTFail("The phone did not pair. On screen: \(visibleText(in: app))")
        }
        declineNotifications()
        settings.tap()

        // The row's label is the Mac's name and its value the connection state.
        let connected = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value IN %@", ["Live", "Online"])).firstMatch
        let isConnected = connected.waitForExistence(timeout: 60)
        attachScreenshot(named: isConnected ? "phone-connected" : "phone-not-connected")
        XCTAssertTrue(isConnected, "The phone does not list the Mac as connected. On screen: \(visibleText(in: app))")
        XCTAssertFalse(connected.label.isEmpty, "Expected the Mac's name on the connection row")
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        return app
    }

    /// The app asks to send notifications as soon as it is paired, and the alert covers its toolbar.
    private func declineNotifications() {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard alert.waitForExistence(timeout: 15) else { return }
        alert.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch.tap()
    }

    /// Text labels only. The code field is a secure field, so it is not among them.
    private func visibleText(in app: XCUIApplication) -> String {
        app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
    }

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
