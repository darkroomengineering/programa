import AppKit
import XCTest

/// Walks every Settings pane at the smallest window size and by keyboard, the main window at its
/// smallest size with large terminal text, and the setup assistant's own first launch.
final class SettingsWalkthroughUITests: WalkthroughUITestCase {
    // MARK: Smallest window

    func testGeneralAppearanceAndTerminalFitTheSmallestWindow() throws {
        try checkSmallestWindow(["general", "appearance", "terminal"])
    }

    func testNotificationsAgentsAndIntegrationsFitTheSmallestWindow() throws {
        try checkSmallestWindow(["notifications", "agents", "integrations"])
    }

    func testStorageAutomationAndShortcutsFitTheSmallestWindow() throws {
        try checkSmallestWindow(["storage", "automation", "shortcuts"])
    }

    /// The main window at its smallest size keeps the sidebar, a working terminal and the command
    /// palette. Six steps of larger text leave fewer columns, the text on screen and a working prompt.
    func testMainWindowAtItsSmallestSizeWithLargeText() throws {
        try launchApp()
        let terminal = try openWorkspace(fixture.root, title: "Small window walkthrough")
        _ = try settledText(terminal)
        let window = app.windows.firstMatch
        shrinkToMinimum(window, CGSize(width: 680, height: 460), titlebar: 60)

        let row = require(element("sidebarWorkspace.\(terminal.workspace)"), "the workspace in the sidebar")
        XCTAssertTrue(row.isHittable, "the sidebar row is not reachable")
        XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(row.frame), "the sidebar row \(row.frame) leaves \(window.frame)")
        let columns = try terminalColumns(terminal, "small")
        XCTAssertGreaterThan(columns, 20, "the terminal is too narrow to use")
        capture("main-window-smallest")

        app.typeKey("p", modifierFlags: [.command, .shift])
        let result = require(element("CommandPaletteResultRow.0"), "command palette results")
        XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(result.frame), "the palette \(result.frame) leaves \(window.frame)")
        XCTAssertTrue(result.isHittable, "the first palette result is not reachable")
        capture("command-palette-smallest")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !element("CommandPaletteResultRow.0").exists }, "Escape closes the palette")

        // The terminal takes the zoom keys only while it has focus.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6)).click()
        for _ in 0..<6 { app.typeKey("=", modifierFlags: .command) }
        var zoomed = columns
        XCTAssertTrue(waitUntil(8) {
            zoomed = (try? terminalColumns(terminal, "large")) ?? columns
            return zoomed < columns
        }, "larger text left \(zoomed) of \(columns) columns")
        app.typeText("echo large-text-works\n")
        XCTAssertTrue(waitUntil(8) { (try? terminalText(terminal))?.contains("\nlarge-text-works") == true },
                      "typing stopped working with large text")
        attach("columns: \(columns) -> \(zoomed)", named: "large text")
        capture("main-window-large-text")
        app.typeKey("0", modifierFlags: .command)
        XCTAssertTrue(waitUntil(8) { (try? terminalColumns(terminal, "reset")) == columns }, "the text size did not go back")
    }

    // MARK: Keyboard

    func testFocusOrderAndNamesInGeneralAppearanceAndTerminal() throws {
        try checkFocusOrder(["general", "appearance", "terminal"])
    }

    func testFocusOrderAndNamesInNotificationsAgentsAndIntegrations() throws {
        try checkFocusOrder(["notifications", "agents", "integrations"])
    }

    func testFocusOrderAndNamesInStorageAndAutomation() throws {
        try checkFocusOrder(["storage", "automation"])
    }

    /// The arrow keys walk the sidebar from top to bottom and open each pane. Tab then walks the first
    /// rows of the Shortcuts pane, which repeats one kind of row for every command.
    func testSidebarByKeyboardAndFocusOrderInShortcuts() throws {
        try launchApp()
        let window = openSettings()
        let rows = try window.snapshot().subtree.filter { $0.identifier.hasPrefix("SettingsCategory.") && $0.elementType == .staticText }
            .sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(rows.count, 9, "categories in the sidebar: \(rows.map(\.identifier))")
        let first = try XCTUnwrap(rows.first)
        try selectPane(String(first.identifier.dropFirst("SettingsCategory.".count)), in: window)
        for row in rows.dropFirst() {
            app.typeKey(.downArrow, modifierFlags: [])
            XCTAssertTrue(waitUntil(5) { window.title == row.spokenText }, "Down Arrow opened \(window.title), not \(row.spokenText)")
        }
        capture("sidebar-by-keyboard", window)

        report(try walkFocus("shortcuts", in: window, maxStops: 24), "Shortcuts by keyboard")
    }

    // MARK: First launch

    /// A new person gets the setup assistant without asking for it. Skipping it is remembered: the next
    /// launch goes straight to the terminal.
    func testFirstLaunchOffersSetupOnce() throws {
        try requireDisposableRunner()
        try launchApp(arguments: Self.quitsWithoutAsking + ["-programaWelcomeShown", "NO"], asPerson: true)
        let panel = require(element("programa.setupAssistant"), "setup assistant on first launch", timeout: 20)
        requireText("Step 1 of 4")
        capture("first-launch-setup", panel)
        require(panel.buttons["Skip Setup"], "Skip Setup").click()
        XCTAssertTrue(waitUntil(5) { !element("programa.setupAssistant").exists }, "Skip Setup closes the assistant")
        let terminal = try openWorkspace(fixture.root, title: "After setup")
        XCTAssertGreaterThan(try terminalColumns(terminal, "after-setup"), 20)
        capture("after-setup")
        quit()

        try launchApp(arguments: Self.quitsWithoutAsking, asPerson: true)
        let next = try openWorkspace(fixture.root, title: "Second launch")
        _ = try settledText(next)
        // The assistant appears once the first terminal is ready, so by now it would be up.
        XCTAssertFalse(waitUntil(5) { element("programa.setupAssistant").exists }, "the assistant came back after it was skipped")
        capture("second-launch")
    }

    // MARK: Steps

    private func checkSmallestWindow(_ categories: [String]) throws {
        try launchApp()
        let window = openSettings()
        shrinkToMinimum(window, CGSize(width: 680, height: 460))
        var problems: [String] = []
        for category in categories { problems += try scrollThrough(category, in: window) }
        report(problems, "Settings at its smallest size")
    }

    /// Scrolls a pane from top to bottom, opening its closed groups on the way. Every control has to be
    /// fully visible at some point, and nothing may stick out sideways, where no scrolling reaches it.
    private func scrollThrough(_ category: String, in window: XCUIElement) throws -> [String] {
        try selectPane(category, in: window)
        var pane = try readPane(window)
        var problems: [String] = []
        if pane.controls.isEmpty { problems.append("\(category): no controls") }
        var seen = Set<String>()
        var clipped = Set<String>()
        var direction: CGFloat = -1

        for page in 1...16 {
            if let closed = pane.controls.first(where: { $0.value == "Collapsed" && pane.shows($0.frame) }) {
                click(closed.frame, in: window)
                XCTAssertTrue(waitUntil(5) {
                    pane = (try? readPane(window)) ?? pane
                    return pane.controls.contains { $0.name == closed.name && $0.value == "Expanded" }
                }, "“\(closed.name)” did not open")
            }
            seen.formUnion(zip(pane.keys, pane.controls).filter { pane.shows($0.1.frame) }.map(\.0))
            let named = pane.controls.map { ($0.summary, $0.frame) } + pane.lines.map { ("text “\($0.text)”", $0.frame) }
            for (name, frame) in named where frame.minX < pane.viewport.minX - 1 || frame.maxX > pane.viewport.maxX + 1 {
                clipped.insert("\(category): \(name) spans \(Int(frame.minX))-\(Int(frame.maxX)), outside \(Int(pane.viewport.minX))-\(Int(pane.viewport.maxX))")
            }
            capture("\(category)-smallest-\(page)", window)

            let before = pane
            pane = try scroll(before, by: direction, in: window)
            // The scroll direction follows a system setting. A pane starts at its top, so if the first
            // step does not move a pane that has more below, the other direction is down.
            if page == 1, abs(pane.top - before.top) < 1, before.bottom > before.viewport.maxY + 1 {
                direction = -direction
                pane = try scroll(before, by: direction, in: window)
            }
            if abs(pane.top - before.top) < 1 { break }
        }
        let missed = zip(pane.keys, pane.controls).filter { !seen.contains($0.0) }.map { "\(category): never fully visible: \($0.1.summary)" }
        return problems + clipped.sorted() + missed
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

    private func checkFocusOrder(_ categories: [String]) throws {
        try launchApp()
        let window = openSettings()
        var problems: [String] = []
        for category in categories { problems += try walkFocus(category, in: window, maxStops: 45) }
        report(problems, "Settings by keyboard")
    }

    /// Tabs through a pane from its sidebar row until focus leaves it. Every stop needs a name, each
    /// stop lies below the one before or beside it, and no enabled control is passed over.
    private func walkFocus(_ category: String, in window: XCUIElement, maxStops: Int) throws -> [String] {
        try selectPane(category, in: window)
        var stops: [(control: SettingsPane.Control, key: String, y: CGFloat)] = []
        var pane = try readPane(window)
        var pressesOutside = 0
        while stops.count < maxStops, pressesOutside < 10 {
            // Tab types a tab in a text area; Control-Tab leaves it.
            app.typeKey(.tab, modifierFlags: pane.focused?.type == .textView ? .control : [])
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            pane = try readPane(window)
            guard let focused = pane.focused else {
                if !stops.isEmpty { break }
                pressesOutside += 1
                continue
            }
            let key = zip(pane.keys, pane.controls).first { $0.1.hasFocus }?.0 ?? "other \(focused.summary)"
            if stops.contains(where: { $0.key == key }) { break }
            stops.append((focused, key, focused.frame.midY - pane.top))
            if stops.count == 1 { capture("\(category)-first-focus", window) }
        }
        capture("\(category)-last-focus", window)
        attach(stops.map { "\(Int($0.y)) \($0.control.summary)" }.joined(separator: "\n"), named: "focus order: \(category)")

        guard let last = stops.last else { return ["\(category): Tab never reached the pane"] }
        var problems = stops.filter { $0.control.name.isEmpty }.map { "\(category): focus stop without a name: type \($0.control.type.rawValue) at \(Int($0.y))" }
        problems += pane.controls.filter { $0.isEnabled && $0.name.isEmpty }.map { "\(category): control without a name: type \($0.type.rawValue) at \($0.frame)" }
        for (previous, next) in zip(stops, stops.dropFirst()) {
            let height = max(previous.control.frame.height, next.control.frame.height) / 2
            if next.y < previous.y - max(height, 10) {
                problems.append("\(category): focus goes up from \(previous.control.summary) to \(next.control.summary)")
            }
        }
        let reached = Set(stops.map(\.key))
        let reachedGroups = Set(stops.compactMap(\.control.radioGroup))
        for (key, control) in zip(pane.keys, pane.controls) where control.isEnabled && !reached.contains(key) {
            if let group = control.radioGroup, reachedGroups.contains(group) { continue }
            // A walk that stopped at its limit says nothing about the controls below.
            if stops.count == maxStops, control.frame.midY - pane.top > last.y { continue }
            problems.append("\(category): Tab passes over \(control.summary)")
        }
        return problems
    }

    /// Fails once with everything that was found, so one gap does not hide the others.
    private func report(_ problems: [String], _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        guard !problems.isEmpty else { return }
        attach(problems.joined(separator: "\n"), named: "problems: \(what)")
        attachHierarchy(what)
        XCTFail("\(what): \(problems.count) problems\n\(problems.joined(separator: "\n"))", file: file, line: line)
    }

    /// Columns the terminal's own shell sees.
    private func terminalColumns(_ terminal: Terminal, _ name: String) throws -> Int {
        let answer = fixture.url("columns-\(name)")
        try? FileManager.default.removeItem(at: answer)
        _ = try socket.call("surface.send_text", ["surface_id": terminal.surface, "text": "stty size > '\(answer.path)'\n"])
        var columns: Int?
        XCTAssertTrue(waitUntil(10) {
            columns = (try? String(contentsOf: answer, encoding: .utf8))?.split(whereSeparator: \.isWhitespace).last.flatMap { Int($0) }
            return columns != nil
        }, "the shell did not answer")
        return try XCTUnwrap(columns)
    }
}
