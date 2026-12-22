import AppKit
import XCTest

/// What one accessibility snapshot of the Settings window says about the pane on its right. One
/// snapshot per step is fast enough to check every control of every pane within a test's time limit.
struct SettingsPane {
    struct Control {
        let type: XCUIElement.ElementType
        /// The control's own name, or the text beside it when it has none.
        let name: String
        /// Text beside a control helps to find it and to report it. It is not an accessible name:
        /// `checkNames` asks for the title the control is linked to.
        let hasOwnName: Bool
        let value: String
        let frame: CGRect
        let isEnabled: Bool
        let hasFocus: Bool
        /// Set for radio buttons: Tab stops once per group and the arrow keys move inside it.
        let radioGroup: Int?
        let node: XCUIElementSnapshot

        var summary: String {
            let source = name.isEmpty ? "NO NAME" : (hasOwnName ? "“\(name)”" : "beside “\(name)”")
            return "type \(type.rawValue) \(source)\(isEnabled ? "" : " disabled")"
        }
    }

    struct Line {
        let text: String
        let frame: CGRect
    }

    /// The part of the pane that is on screen, below the toolbar and beside the sidebar.
    let viewport: CGRect
    let controls: [Control]
    let lines: [Line]
    /// A focus stop in the pane that is none of its controls.
    let strayFocus: Control?

    private static let controlTypes: Set<XCUIElement.ElementType> = [
        .button, .checkBox, .switch, .toggle, .popUpButton, .menuButton, .radioButton, .textField, .secureTextField,
        .textView, .slider, .colorWell, .link, .stepper, .comboBox, .segmentedControl, .disclosureTriangle,
    ]

    init?(window: XCUIElementSnapshot) {
        let scrollers = window.subtree.filter { $0.elementType == .scrollView }
        let isSidebar = { (scroller: XCUIElementSnapshot) in
            scroller.subtree.contains { $0.identifier.hasPrefix("SettingsCategory.") }
        }
        guard let scroller = scrollers.filter({ !isSidebar($0) }).max(by: { $0.subtree.count < $1.subtree.count }) else { return nil }
        let sidebarEdge = scrollers.first(where: isSidebar)?.frame.maxX ?? window.frame.minX
        let toolbarEdge = window.subtree.first { $0.elementType == .toolbar }?.frame.maxY ?? window.frame.minY + 52
        let corner = CGPoint(x: max(scroller.frame.minX, sidebarEdge), y: max(scroller.frame.minY, toolbarEdge))
        viewport = CGRect(x: corner.x, y: corner.y,
                          width: min(scroller.frame.maxX, window.frame.maxX) - corner.x,
                          height: min(scroller.frame.maxY, window.frame.maxY) - corner.y)

        var found: [(node: XCUIElementSnapshot, radioGroup: Int?)] = []
        var lines: [Line] = []
        var groups = 0
        func collect(_ node: XCUIElementSnapshot, radioGroup: Int?) {
            var radioGroup = radioGroup
            switch node.elementType {
            case .scrollBar:
                return
            case .staticText where !node.frame.isEmpty:
                lines.append(Line(text: node.spokenText, frame: node.frame))
            case .radioGroup:
                groups += 1
                radioGroup = groups
            case let type where Self.controlTypes.contains(type) && !node.frame.isEmpty:
                found.append((node, radioGroup))
                return
            default:
                break
            }
            for child in node.children { collect(child, radioGroup: radioGroup) }
        }
        for child in scroller.children { collect(child, radioGroup: nil) }

        func control(_ node: XCUIElementSnapshot, radioGroup: Int?) -> Control {
            let own = [node.label, node.title].first { !$0.isEmpty }
            let row = lines.filter {
                $0.frame.maxX <= node.frame.minX + 1 && $0.frame.minY < node.frame.maxY + 6 && $0.frame.maxY > node.frame.minY - 6
            }.min { $0.frame.minY < $1.frame.minY }
            return Control(type: node.elementType, name: own ?? row?.text ?? "", hasOwnName: own != nil,
                           value: node.value.map { "\($0)" } ?? "", frame: node.frame, isEnabled: node.isEnabled,
                           hasFocus: node.subtree.contains { $0.hasKeyboardFocus }, radioGroup: radioGroup, node: node)
        }
        controls = found.map { control($0.node, radioGroup: $0.radioGroup) }
        self.lines = lines
        strayFocus = controls.contains { $0.hasFocus } ? nil
            : scroller.subtree.last { $0.hasKeyboardFocus }.map { control($0, radioGroup: nil) }
    }

    /// Top of the content, which moves up as the pane scrolls down.
    var top: CGFloat { (controls.map(\.frame.minY) + lines.map(\.frame.minY)).min() ?? viewport.minY }
    var bottom: CGFloat { (controls.map(\.frame.maxY) + lines.map(\.frame.maxY)).max() ?? viewport.maxY }

    var focused: Control? { controls.first { $0.hasFocus } ?? strayFocus }

    func shows(_ frame: CGRect) -> Bool { viewport.insetBy(dx: -1, dy: -1).contains(frame) }

    /// One key per control that stays the same while the pane scrolls.
    var keys: [String] {
        var counts: [String: Int] = [:]
        return controls.map { control in
            let base = "\(control.type.rawValue) \(control.name)"
            counts[base, default: 0] += 1
            return "\(base) #\(counts[base, default: 0])"
        }
    }

    func value(of key: String) -> String? { zip(keys, controls).first { $0.0 == key }?.1.value }
}

extension XCUIElementSnapshot {
    var subtree: [XCUIElementSnapshot] { [self] + children.flatMap { $0.subtree } }

    var spokenText: String { label.isEmpty ? (value as? String ?? "") : label }

    /// The attribute `hasKeyboardFocus` queries match on. The public snapshot protocol leaves it out.
    var hasKeyboardFocus: Bool {
        let object = self as AnyObject
        guard object.responds(to: NSSelectorFromString("hasKeyboardFocus")) else { return false }
        return (object.value(forKey: "hasKeyboardFocus") as? Bool) == true
    }

    /// The text of the element macOS gives as this one's title (`AXTitleUIElement`). SwiftUI names the
    /// switches and pickers of a form only through this link, and VoiceOver reads it. XCTest asks the app
    /// for it on each call, so call it while the element is still in the window. Nil when there is no
    /// link, or it could not be read.
    var linkedTitle: String? {
        let object = self as AnyObject
        guard object.responds(to: NSSelectorFromString("titleUIElement")),
              let title = object.value(forKey: "titleUIElement") as? XCUIElementSnapshot else { return nil }
        return title.subtree.map(\.spokenText).first { !$0.isEmpty }
    }
}

extension WalkthroughUITestCase {
    /// Skips anywhere but a throwaway CI machine, for tests that change the app's saved access settings
    /// or run it with its background services. The Debug app on a developer's Mac shares both.
    func requireDisposableRunner() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PROGRAMA_UI_DISPOSABLE_RUNNER"] == "1",
                          "Changes saved access settings; runs in nightly-extended-tests.yml only")
    }

    func openSettings() -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        return require(app.windows["programa.settings"], "Settings window")
    }

    /// Opens Settings on a category or row, by its `settings.open` name.
    func openSettings(at target: String) throws -> XCUIElement {
        _ = try socket.call("settings.open", ["target": target])
        return require(app.windows["programa.settings"], "Settings window")
    }

    func selectPane(_ category: String, in window: XCUIElement) throws {
        let row = require(window.staticTexts["SettingsCategory.\(category)"], "\(category) in the Settings sidebar")
        let title = try XCTUnwrap(row.value as? String, "\(category) has no title")
        row.click()
        XCTAssertTrue(waitUntil(5) { window.title == title }, "\(category) did not open; the window shows \(window.title)")
    }

    func readPane(_ window: XCUIElement) throws -> SettingsPane {
        try XCTUnwrap(SettingsPane(window: window.snapshot()), "the Settings window has no pane")
    }

    /// Checks that VoiceOver has a name for every control: its own, or the title it is linked to. A control
    /// that only has text beside it does not pass. It is listed as unverified, in the log and in an
    /// attachment. A control without any text is returned as a problem.
    func checkNames(_ controls: [SettingsPane.Control], in what: String) -> [String] {
        var linked: [String] = []
        var unverified: [String] = []
        var problems: [String] = []
        for control in controls where !control.hasOwnName {
            if let title = control.node.linkedTitle {
                linked.append("\(control.summary): linked to “\(title)”")
            } else if control.name.isEmpty {
                problems.append("\(what): control without a name: type \(control.type.rawValue) at \(control.frame)")
            } else {
                unverified.append(control.summary)
            }
        }
        let own = controls.filter(\.hasOwnName)
        attach((own.map(\.summary) + linked).joined(separator: "\n"), named: "verified names: \(what)")
        if !unverified.isEmpty { attach(unverified.joined(separator: "\n"), named: "unverified names: \(what)") }
        // An activity's name is printed in the test's log.
        XCTContext.runActivity(named: "Names in \(what): \(own.count) own, \(linked.count) linked, \(unverified.count) unverified"
            + (unverified.isEmpty ? "" : ": " + unverified.joined(separator: "; "))) { _ in }
        return problems
    }

    /// Shows a pane page by page from its top to its bottom and calls `visit` on each page, with every
    /// closed group on it opened first. Returns the pane as it is at the bottom.
    func scrollThrough(_ category: String, in window: XCUIElement, visit: (SettingsPane, Int) throws -> Void) throws -> SettingsPane {
        try selectPane(category, in: window)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        var pane = try readPane(window)
        var direction: CGFloat = -1
        for page in 1...24 {
            pane = try openGroups(in: pane, of: window)
            try visit(pane, page)
            let before = pane
            pane = try scroll(before, by: direction, in: window)
            // The scroll direction follows a system setting. A pane starts at its top, so if the first
            // step does not move a pane that has more below, the other direction is down.
            if page == 1, abs(pane.top - before.top) < 1, before.bottom > before.viewport.maxY + 1 {
                direction = -direction
                pane = try scroll(before, by: direction, in: window)
            }
            if abs(pane.top - before.top) < 1 { return pane }
        }
        throw WalkthroughError("\(category) did not end within 24 pages")
    }

    /// Opens every closed group in view, one at a time. Each one moves what is below it, so the pane is
    /// read again before the next click.
    private func openGroups(in pane: SettingsPane, of window: XCUIElement) throws -> SettingsPane {
        var pane = pane
        while let (key, closed) = zip(pane.keys, pane.controls).first(where: { $0.1.value == "Collapsed" && pane.shows($0.1.frame) }) {
            click(closed.frame, in: window)
            guard waitUntil(5, { (try? readPane(window))?.value(of: key) == "Expanded" }) else {
                attachHierarchy(closed.name)
                throw WalkthroughError("“\(closed.name)” did not open")
            }
            // Opening is animated.
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            pane = try readPane(window)
        }
        return pane
    }

    /// Scrolls a little over half the visible height, so whatever one step cuts off the next one shows.
    private func scroll(_ pane: SettingsPane, by direction: CGFloat, in window: XCUIElement) throws -> SettingsPane {
        let origin = window.frame.origin
        // The left margin, clear of text areas that scroll by themselves.
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: pane.viewport.minX + 5 - origin.x, dy: pane.viewport.midY - origin.y))
            .scroll(byDeltaX: 0, deltaY: direction * pane.viewport.height * 0.6)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        return try readPane(window)
    }

    /// Clicks the middle of `frame`, given in screen points.
    func click(_ frame: CGRect, in window: XCUIElement) {
        let origin = window.frame.origin
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - origin.x, dy: frame.midY - origin.y)).click()
    }

    /// Drags the bottom-right corner until the window is `size`, or as close as its limits allow.
    func resize(_ window: XCUIElement, to size: CGSize) {
        for _ in 0..<3 {
            let before = window.frame.size
            guard abs(before.width - size.width) > 2 || abs(before.height - size.height) > 2 else { return }
            let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -2, dy: -2))
            corner.press(forDuration: 0.2, thenDragTo: corner.withOffset(
                CGVector(dx: size.width - before.width, dy: size.height - before.height)))
            if window.frame.size == before { return }
        }
    }

    /// Shrinks `window` as far as it goes and puts its size back after the test, because macOS reopens
    /// it at the size it was left. Fails unless it stops at `minimum`, or up to `titlebar` points taller.
    func shrinkToMinimum(_ window: XCUIElement, _ minimum: CGSize, titlebar: CGFloat = 0, file: StaticString = #filePath, line: UInt = #line) {
        let original = window.frame.size
        addTeardownBlock { [self] in
            if app.state == .runningForeground, window.exists { resize(window, to: original) }
        }
        resize(window, to: CGSize(width: 300, height: 200))
        attach("\(original) -> \(window.frame.size)", named: "smallest window")
        XCTAssertEqual(window.frame.width, minimum.width, accuracy: 2, "smallest width", file: file, line: line)
        XCTAssertTrue((minimum.height - 2...minimum.height + titlebar + 2).contains(window.frame.height),
                      "smallest height is \(window.frame.height), not \(minimum.height)", file: file, line: line)
    }

    /// Quits the way a person does, so the app records a clean exit. The app must have been launched
    /// with `quitsWithoutAsking`.
    func quit(file: StaticString = #filePath, line: UInt = #line) {
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15), "the app did not quit", file: file, line: line)
    }

    static var quitsWithoutAsking: [String] { ["-warnBeforeQuitShortcut", "NO"] }
}
