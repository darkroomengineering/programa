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
        let last = try goToLastPaletteResult()
        XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(last.frame), "the last palette result \(last.frame) leaves \(window.frame)")
        XCTAssertTrue(element(last.identifier).isHittable, "the last palette result is not reachable")
        capture("command-palette-last-result")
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

    /// Presses Down Arrow until the last palette result is selected, and returns its row. The selection stops
    /// at the end, so it is there once Down was pressed more often than the highest row number in the list.
    private func goToLastPaletteResult() throws -> XCUIElementSnapshot {
        let prefix = "CommandPaletteResultRow."
        func lowest() throws -> (index: Int, row: XCUIElementSnapshot) {
            let rows = try app.snapshot().subtree.compactMap { row in
                row.identifier.hasPrefix(prefix) ? Int(row.identifier.dropFirst(prefix.count)).map { (index: $0, row: row) } : nil
            }
            return try XCTUnwrap(rows.max { $0.index < $1.index }, "no palette results")
        }
        let start = try lowest()
        for round in 1...10 {
            for _ in 0..<30 { app.typeKey(.downArrow, modifierFlags: []) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            let end = try lowest()
            guard end.index < round * 30 else { continue }
            if end.index == start.index, end.row.frame == start.row.frame {
                throw WalkthroughError("the palette did not scroll past result \(start.index)")
            }
            return end.row
        }
        throw WalkthroughError("the palette did not end within 300 results")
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
        try forgetSetup()
        try launchApp(arguments: Self.quitsWithoutAsking, asPerson: true)
        let panel = require(element("programa.setupAssistant"), "setup assistant on first launch", timeout: 20)
        requireText("Step 1 of 4")
        capture("first-launch-setup", panel)
        require(panel.buttons["Skip Setup"], "Skip Setup").click()
        XCTAssertTrue(waitUntil(5) { !element("programa.setupAssistant").exists }, "Skip Setup closes the assistant")
        let terminal = try openWorkspace(fixture.root, title: "After setup")
        XCTAssertGreaterThan(try terminalColumns(terminal, "after-setup"), 20)
        capture("after-setup")
        XCTAssertEqual(try askApp("welcome"), "true", "skipping setup was not saved")
        quit()

        try launchApp(arguments: Self.quitsWithoutAsking, asPerson: true)
        let next = try openWorkspace(fixture.root, title: "Second launch")
        _ = try settledText(next)
        // The assistant appears once the first terminal is ready, so by now it would be up.
        XCTAssertFalse(waitUntil(5) { element("programa.setupAssistant").exists }, "the assistant came back after it was skipped")
        capture("second-launch")
    }

    /// Makes the next launch a first one. The app may already have saved that setup was seen, and then the
    /// second launch would look right even if skipping saved nothing. Puts the saved value back however the
    /// test ends, and fails if it did not take.
    private func forgetSetup() throws {
        try launchApp(arguments: Self.quitsWithoutAsking)
        let saved = try askApp("welcome")
        addTeardownBlock { [self] in
            do {
                try launchApp(arguments: Self.quitsWithoutAsking)
                XCTAssertEqual(try askApp("restore-welcome", saved), saved, "whether setup was seen was not put back")
            } catch {
                XCTFail("whether setup was seen was not put back: \(error)")
            }
        }
        XCTAssertEqual(try askApp("restore-welcome", "unset"), "unset", "the app still remembers setup")
        quit()
    }

    // MARK: Steps

    private func checkSmallestWindow(_ categories: [String]) throws {
        try launchApp()
        let window = openSettings()
        shrinkToMinimum(window, CGSize(width: 680, height: 460))
        var problems: [String] = []
        for category in categories { problems += try checkFit(category, in: window) }
        report(problems, "Settings at its smallest size")
    }

    /// Every control has to be fully visible on some page and have a name, every group has to open, and
    /// nothing may stick out sideways, where no scrolling reaches it.
    private func checkFit(_ category: String, in window: XCUIElement) throws -> [String] {
        var seen = Set<String>()
        var clipped = Set<String>()
        let pane = try scrollThrough(category, in: window) { pane, page, picture in
            seen.formUnion(zip(pane.keys, pane.controls).filter { pane.shows($0.1.frame) }.map(\.0))
            let named = pane.controls.map { ($0.summary, $0.frame) } + pane.lines.map { ("text “\($0.text)”", $0.frame) }
            for (name, frame) in named where frame.minX < pane.viewport.minX - 1 || frame.maxX > pane.viewport.maxX + 1 {
                clipped.insert("\(category): \(name) spans \(Int(frame.minX))-\(Int(frame.maxX)), outside \(Int(pane.viewport.minX))-\(Int(pane.viewport.maxX))")
            }
            keep(picture, "\(category)-smallest-\(page)")
        }
        var problems = clipped.sorted()
        if pane.controls.isEmpty { problems.append("\(category): no controls") }
        for (key, control) in zip(pane.keys, pane.controls) {
            if !seen.contains(key) { problems.append("\(category): never fully visible: \(control.summary)") }
            if control.value == "Collapsed" { problems.append("\(category): never opened: \(control.summary)") }
        }
        return problems + checkNames(pane.controls, in: "\(category) with every group open", of: window)
    }

    private func checkFocusOrder(_ categories: [String]) throws {
        try launchApp()
        let window = openSettings()
        var problems: [String] = []
        for category in categories { problems += try walkFocus(category, in: window, maxStops: 45) }
        report(problems, "Settings by keyboard")
    }

    /// Tabs through a pane from its sidebar row until focus leaves it. Every control needs a name, each
    /// stop lies below the one before or beside it and shows that it has focus, and no enabled control is
    /// passed over or stopped at twice.
    private func walkFocus(_ category: String, in window: XCUIElement, maxStops: Int) throws -> [String] {
        try selectPane(category, in: window)
        var stops: [(control: SettingsPane.Control, key: String, y: CGFloat)] = []
        var pane: SettingsPane
        var pressesOutside = 0
        var found: [String] = []
        var presses: [String] = []
        func note(_ problem: String, _ picture: XCUIScreenshot) {
            found.append("\(category): \(problem)")
            let attachment = XCTAttachment(screenshot: picture)
            attachment.name = "\(category), Tab \(presses.count): \(problem)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        var held: (stop: String, key: String, frame: CGRect, top: CGFloat, picture: XCUIScreenshot)?
        var repeats = 0
        var earlier = (top: try readPane(window).top, picture: window.screenshot())
        while stops.count < maxStops, pressesOutside < 10 {
            // Tab types a tab in a text area; Control-Tab leaves it.
            app.typeKey(.tab, modifierFlags: stops.last?.control.type == .textView ? .control : [])
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let focus = try readFocus(window)
            pane = focus.pane
            let picture = window.screenshot()
            let elements = focus.focused.map { "type \($0.elementType.rawValue) “\($0.spokenText)” \($0.frame)" }
            // SwiftUI never reports focus on a radio group, so the ring that appears on it is looked for.
            let stop = try focus.stop ?? (abs(pane.top - earlier.top) >= 1 ? nil : zip(pane.keys, pane.controls).first { _, control in
                try control.radioGroup != nil && control.radioGroup != stops.last?.control.radioGroup && pane.shows(control.frame)
                    && looksDifferent(control.frame, earlier.picture, picture, in: window)
            }.map { (key: $0.0, control: $0.1) })
            earlier = (pane.top, picture)
            presses.append("\(presses.count + 1): \(stop?.control.summary ?? "outside the pane") "
                + (focus.stop == nil && stop != nil ? "[seen on screen, not reported]" : "[\(elements.joined(separator: ", "))]"))
            if let before = held, before.key != stop?.key {
                // A pane that scrolled looks different for another reason, so only a still one is compared.
                if abs(pane.top - before.top) < 1, try !looksDifferent(before.frame, before.picture, picture, in: window) {
                    note("nothing shows that focus is on \(before.stop)", before.picture)
                }
                held = nil
            }
            guard let (key, control) = stop else {
                if !stops.isEmpty { break }
                pressesOutside += 1
                continue
            }
            if stops.last?.key == key {
                if repeats == 0 { note("Tab stops more than once at \(control.summary)", picture) }
                repeats += 1
                if repeats < 4 { continue } else { break }
            }
            repeats = 0
            if stops.contains(where: { $0.key == key }) { break }
            stops.append((control, key, control.frame.midY - pane.top))
            if !control.frame.intersects(pane.viewport) {
                note("focus is out of sight on \(control.summary)", picture)
            } else if pane.shows(control.frame) {
                held = (control.summary, key, control.frame, pane.top, picture)
            }
            if stops.count == 1 { capture("\(category)-first-focus", window) }
        }
        capture("\(category)-last-focus", window)
        attach(stops.map { "\(Int($0.y)) \($0.control.summary)" }.joined(separator: "\n"), named: "focus order: \(category)")
        attach(presses.joined(separator: "\n"), named: "every Tab: \(category)")
        // The hierarchy lists what has focus, wherever it is.
        if stops.isEmpty { attachHierarchy("no focus in \(category)") }

        // The last Tab can have scrolled the pane. Focus can also stop on something that is none of its
        // controls. That needs a name too.
        pane = try readPane(window)
        let keys = Set(pane.keys)
        var problems = checkNames(pane.controls + stops.filter { !keys.contains($0.key) }.map(\.control), in: category, of: window)
            + found
        guard let last = stops.last else { return problems + ["\(category): Tab never reached the pane"] }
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

    /// Whether a control and the space around it, where a focus ring is drawn, differ between two pictures
    /// of the window. Throws for pictures that cannot be compared: they show nothing either way.
    private func looksDifferent(_ frame: CGRect, _ one: XCUIScreenshot, _ other: XCUIScreenshot, in window: XCUIElement) throws -> Bool {
        let origin = window.frame.origin
        func pixels(_ shot: XCUIScreenshot) -> [UInt8]? {
            guard let image = shot.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            let scale = CGFloat(image.width) / window.frame.width
            let area = frame.insetBy(dx: -5, dy: -5).offsetBy(dx: -origin.x, dy: -origin.y)
                .applying(CGAffineTransform(scaleX: scale, y: scale)).integral
            guard let crop = image.cropping(to: area), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: crop.width, height: crop.height, bitsPerComponent: 8,
                                              bytesPerRow: crop.width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
                return true
            }
            return drawn ? bytes : nil
        }
        guard let first = pixels(one), let second = pixels(other), first.count == second.count else {
            throw WalkthroughError("the pictures around \(frame) cannot be compared, so nothing says whether focus shows there")
        }
        var changed = 0
        for index in stride(from: 0, to: first.count, by: 4)
        where (0..<3).contains(where: { abs(Int(first[index + $0]) - Int(second[index + $0])) > 24 }) { changed += 1 }
        // A blinking insertion point is one pixel wide and no taller than its line; a ring is far more.
        return changed > 40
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
