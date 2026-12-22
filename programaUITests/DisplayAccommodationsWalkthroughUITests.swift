import AppKit
import XCTest

/// Settings, the main window and the setup assistant with macOS's Increase Contrast and Reduce Motion on.
/// Programa reads both from macOS, so nightly-extended-tests.yml turns them on around this class and off
/// again; elsewhere it skips. A snapshot cannot show motion: whether it feels right needs a person.
final class DisplayAccommodationsWalkthroughUITests: WalkthroughUITestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PROGRAMA_UI_DISPLAY_ACCOMMODATIONS"] == "1",
                          "Needs Increase Contrast and Reduce Motion, which nightly-extended-tests.yml turns on")
        let workspace = NSWorkspace.shared
        XCTAssertTrue(workspace.accessibilityDisplayShouldIncreaseContrast, "macOS did not take the Increase Contrast setting")
        XCTAssertTrue(workspace.accessibilityDisplayShouldReduceMotion, "macOS did not take the Reduce Motion setting")
    }

    func testLightTextStandsOutInGeneralAppearanceAndTerminal() throws {
        try checkContrast(["general", "appearance", "terminal"], appearance: "light")
    }

    func testLightTextStandsOutInNotificationsAgentsAndIntegrations() throws {
        try checkContrast(["notifications", "agents", "integrations"], appearance: "light")
    }

    func testLightTextStandsOutInStorageAutomationAndShortcuts() throws {
        try checkContrast(["storage", "automation", "shortcuts"], appearance: "light")
    }

    func testDarkTextStandsOutInGeneralAppearanceAndTerminal() throws {
        try checkContrast(["general", "appearance", "terminal"], appearance: "dark")
    }

    func testDarkTextStandsOutInNotificationsAgentsAndIntegrations() throws {
        try checkContrast(["notifications", "agents", "integrations"], appearance: "dark")
    }

    func testDarkTextStandsOutInStorageAutomationAndShortcuts() throws {
        try checkContrast(["storage", "automation", "shortcuts"], appearance: "dark")
    }

    /// With motion reduced, everything that slides or unfolds still gets where it was going: a settings
    /// group opens and closes, each setup step replaces the last, and the sidebar hides and comes back.
    func testEveryMoveStillArrivesWithReducedMotion() throws {
        try launchApp()
        let window = try openSettings(at: "integrations.install")
        let group = "Advanced Setup"
        // Opening Settings on the group's own row opens the group.
        for wanted in ["Expanded", "Collapsed", "Expanded"] {
            var control: SettingsPane.Control?
            XCTAssertTrue(waitUntil(5) {
                control = try? readPane(window).controls.first { $0.name.hasPrefix(group) }
                return control?.value == wanted
            }, "“\(group)” is \(control?.value ?? "missing"), not \(wanted)")
            capture("group-\(wanted.lowercased())", window)
            click(try XCTUnwrap(control).frame, in: window)
        }
        window.buttons[XCUIIdentifierCloseWindow].click()
        XCTAssertTrue(window.waitForNonExistence(timeout: 5), "Settings did not close")

        let main = app.windows.firstMatch
        let sidebar = element("Sidebar")
        let toggle = main.descendants(matching: .any).matching(identifier: "titlebarControl.toggleSidebar").firstMatch
        XCTAssertTrue(waitUntil(10) { toggle.exists && toggle.isHittable }, "no sidebar button")
        toggle.click()
        XCTAssertTrue(waitUntil(3) { !sidebar.exists || !sidebar.isHittable }, "the sidebar did not hide")
        capture("sidebar-hidden")
        toggle.click()
        XCTAssertTrue(waitUntil(3) { sidebar.exists && sidebar.isHittable }, "the sidebar did not come back")
        capture("sidebar-shown")

        app.menuBars.menuBarItems["Help"].click()
        require(app.menuItems["Set Up Programa…"], "Set Up Programa… menu item").click()
        let panel = require(element("programa.setupAssistant"), "setup assistant")
        for step in 1...4 {
            requireText("Step \(step) of 4")
            if step > 1 { requireAbsent("Step \(step - 1) of 4") }
            capture("setup-step-\(step)", panel)
            require(panel.buttons[step < 4 ? "Continue" : "Done"], "the button that leaves step \(step)").click()
        }
        XCTAssertTrue(waitUntil(5) { !element("programa.setupAssistant").exists }, "Done closes the assistant")
    }

    /// Measures every line of text in the panes, from top to bottom and with every group open, from
    /// screenshots. Text inside buttons and other controls is not measured. Under 3:1 fails. Lines under
    /// 4.5:1, the usual limit for body text, are listed for a person to judge, because `contrast` errs
    /// towards too low.
    private func checkContrast(_ categories: [String], appearance: String) throws {
        try launchApp(arguments: ["-appearanceMode", appearance])
        capture("main-window-\(appearance)")
        let window = openSettings()
        var counts: [String] = []
        var all: [String] = []
        var low: [String] = []
        var unreadable: [String] = []
        var missed: [String] = []
        for category in categories {
            // Pages overlap; a line is known by its text and its place in the pane.
            var seen = Set<String>()
            var shown = Set<String>()
            var measured = 0
            var dimmed = 0
            let bottom = try scrollThrough(category, in: window) { pane, page, picture in
                let origin = window.frame.origin
                keep(picture, "\(category)-\(appearance)-contrast-\(page)")
                let image = try XCTUnwrap(NSBitmapImageRep(data: picture.pngRepresentation)?.cgImage)
                let scale = CGFloat(image.width) / window.frame.width
                let disabled = pane.controls.filter { !$0.isEnabled }
                for line in pane.lines where pane.shows(line.frame) && !line.text.isEmpty {
                    shown.insert(line.text)
                    let place = "\(Int(line.frame.minX.rounded())) \(Int((line.frame.minY - pane.top).rounded())) \(line.text)"
                    guard seen.insert(place).inserted else { continue }
                    // Text beside a disabled control is dimmed on purpose.
                    if disabled.contains(where: { $0.frame.minY < line.frame.maxY && line.frame.minY < $0.frame.maxY }) {
                        dimmed += 1
                        continue
                    }
                    let area = line.frame.offsetBy(dx: -origin.x, dy: -origin.y)
                        .applying(CGAffineTransform(scaleX: scale, y: scale))
                    let ratio = try XCTUnwrap(Self.contrast(in: image, area), "“\(line.text)” at \(line.frame) is not in the screenshot")
                    measured += 1
                    let entry = String(format: "%.1f  %@: %@", ratio, category, String(line.text.prefix(80)))
                    all.append(entry)
                    if ratio < 4.5 { low.append(entry) }
                    if ratio < 3 { unreadable.append(entry) }
                }
            }
            missed += bottom.lines.map(\.text).filter { !$0.isEmpty && !shown.contains($0) }.map { "\(category): \($0)" }
            counts.append("\(category): \(measured) lines measured, \(dimmed) beside disabled controls left out")
            XCTAssertGreaterThan(measured, 2, "\(category): too few lines were measured to say anything")
        }
        let listed = counts + ["\(low.count) under 4.5:1"] + low + ["", "Every line measured:"] + all
        attach(listed.joined(separator: "\n"), named: "contrast \(appearance)")
        if !missed.isEmpty { attach(missed.joined(separator: "\n"), named: "not measured \(appearance)") }
        XCTAssertTrue(unreadable.isEmpty, "text under 3:1 with Increase Contrast on:\n\(unreadable.joined(separator: "\n"))")
        XCTAssertTrue(missed.isEmpty, "text that was never fully in view, so never measured:\n\(missed.joined(separator: "\n"))")
    }

    /// WCAG contrast between a line's background and its text. The background is the most common luminance
    /// in `area`. Text pixels are the ones that differ from it by more than 1.2:1. Most of those are the
    /// blended edges of strokes, and the single most extreme one can be brighter or darker than the text
    /// is. So the text's luminance is the median of the fifth of them that differs most, about 5-9% of
    /// `area`. Counting from the text's own pixels keeps short text in a wide frame from being averaged
    /// with its background. On a 1x screenshot of Settings, secondary text with a colour of 3.95:1
    /// measures 3.5-3.6. With under 0.5% of `area` standing out there is no text to see, which is 1:1.
    private static func contrast(in image: CGImage, _ area: CGRect) -> Double? {
        guard let crop = image.cropping(to: area.integral), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: crop.width, height: crop.height, bitsPerComponent: 8,
                                          bytesPerRow: crop.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            return true
        }
        guard drawn else { return nil }
        let linear = (0...255).map { value -> Double in
            let channel = Double(value) / 255
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        var counts: [Int: Int] = [:]
        let luminance = stride(from: 0, to: bytes.count, by: 4).map { index -> Double in
            let value = 0.2126 * linear[Int(bytes[index])] + 0.7152 * linear[Int(bytes[index + 1])] + 0.0722 * linear[Int(bytes[index + 2])]
            counts[Int(value * 500), default: 0] += 1
            return value
        }
        guard let common = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        let background = Double(common) / 500
        let text = luminance.map { (max($0, background) + 0.05) / (min($0, background) + 0.05) }.filter { $0 > 1.2 }.sorted(by: >)
        guard text.count * 200 > luminance.count else { return 1 }
        return text[text.count / 5 / 2]
    }
}
