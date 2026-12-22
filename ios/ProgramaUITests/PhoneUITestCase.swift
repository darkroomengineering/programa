import XCTest

/// What the phone tests of scripts/run-phone-harness.sh share.
@MainActor
class PhoneUITestCase: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        return app
    }

    /// A value the script passes to one test.
    func setting(_ name: String) throws -> String {
        try XCTUnwrap(ProcessInfo.processInfo.environment["PROGRAMA_PHONE_HARNESS_\(name)"], "Missing \(name)")
    }

    /// Tells the script the phone shows what the test needs, then waits until the script changed the Mac.
    func waitForTheMac() throws {
        let ready = try setting("READY_FILE"), changed = try setting("CHANGED_FILE")
        try Data().write(to: URL(fileURLWithPath: ready))
        let isChanged = expectation(
            for: NSPredicate { _, _ in FileManager.default.fileExists(atPath: changed) }, evaluatedWith: nil
        )
        wait(for: [isChanged], timeout: 90)
    }

    func element(_ query: XCUIElementQuery, containing text: String) -> XCUIElement {
        query.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch
    }

    func require(_ element: XCUIElement, _ what: String, in app: XCUIApplication, timeout: TimeInterval = 30) {
        guard !element.waitForExistence(timeout: timeout) else { return }
        attachScreenshot(named: "phone-missing")
        XCTFail("Expected \(what). On screen: \(visibleText(in: app))")
    }

    /// Text labels only. The code field is a secure field, so it is not among them.
    func visibleText(in app: XCUIApplication) -> String {
        app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
    }

    func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
