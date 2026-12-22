import UIKit
import XCTest

/// The phone's side of scripts/run-phone-harness.sh, which pairs it with a Mac app on the same machine.
///
/// The pairing code is a live credential. It goes from the script's file to the pasteboard and into the
/// app with the Paste button, never as typed text, so the test's activity log does not hold it.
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

    func testPairsWithThePastedCode() throws {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["PROGRAMA_PHONE_HARNESS_CODE_FILE"])
        // Before the app launches, while this process is still in front: simctl's pasteboard command times
        // out on a busy runner. A simulator process can read the Mac's files.
        UIPasteboard.general.string = try String(contentsOfFile: path, encoding: .utf8)
        let app = launch()
        let paste = app.buttons["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 60), "Expected the Paste button")
        // Dimmed until the app sees text on the pasteboard.
        let isEnabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: paste)
        wait(for: [isEnabled], timeout: 20)
        paste.tap()

        let settings = app.buttons["Settings"]
        defer { UIPasteboard.general.items = [] }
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

    /// Runs after the pairing test, with the harness's agent waiting for permission in the Mac's terminal.
    func testAllowsTheExactCommandTheAgentAsksFor() throws {
        let command = try XCTUnwrap(ProcessInfo.processInfo.environment["PROGRAMA_PHONE_HARNESS_COMMAND"])
        let app = launch()
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Permission to run: \(command)")).firstMatch
        let showsCommand = card.waitForExistence(timeout: 120)
        attachScreenshot(named: "phone-approval")
        XCTAssertTrue(showsCommand, "The phone does not show the command. On screen: \(visibleText(in: app))")
        app.buttons["Allow"].firstMatch.tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 30), "The approval is still up. On screen: \(visibleText(in: app))")
        attachScreenshot(named: "phone-allowed")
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
