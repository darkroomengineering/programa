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
        /// Set for radio buttons: Tab stops once per group and the arrow keys move inside it.
        let radioGroup: Int?
        /// Place among the window's elements of the same type, to find the control again with a query.
        let index: Int?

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
    /// Place of the pane's scroll view among the window's scroll views.
    let scrollerIndex: Int

    private static let controlTypes: Set<XCUIElement.ElementType> = [
        .button, .checkBox, .switch, .toggle, .popUpButton, .menuButton, .radioButton, .textField, .secureTextField, .searchField,
        .textView, .slider, .colorWell, .link, .stepper, .comboBox, .segmentedControl, .disclosureTriangle,
    ]

    init?(window: XCUIElementSnapshot) {
        let scrollers = window.subtree.filter { $0.elementType == .scrollView }
        let isSidebar = { (scroller: XCUIElementSnapshot) in
            scroller.subtree.contains { $0.identifier.hasPrefix("SettingsCategory.") }
        }
        guard let (scrollerIndex, scroller) = scrollers.enumerated().filter({ !isSidebar($0.element) })
            .max(by: { $0.element.subtree.count < $1.element.subtree.count }) else { return nil }
        self.scrollerIndex = scrollerIndex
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

        let sameType = Dictionary(grouping: window.subtree, by: \.elementType)
        controls = found.map { node, radioGroup in
            let index = sameType[node.elementType]?.firstIndex { $0.frame == node.frame && $0.label == node.label }
            return Self.control(node, radioGroup: radioGroup, index: index, lines: lines)
        }
        self.lines = lines
    }

    private static func control(_ node: XCUIElementSnapshot, radioGroup: Int?, index: Int?, lines: [Line]) -> Control {
        let own = [node.label, node.title].first { !$0.isEmpty }
        let row = lines.filter {
            $0.frame.maxX <= node.frame.minX + 1 && $0.frame.minY < node.frame.maxY + 6 && $0.frame.maxY > node.frame.minY - 6
        }.min { $0.frame.minY < $1.frame.minY }
        // macOS text views have no enabled attribute (reading it fails with -25205, attribute unsupported),
        // and XCUITest reports what is missing as disabled.
        let isEnabled = node.isEnabled || node.elementType == .textView
        return Control(type: node.elementType, name: own ?? row?.text ?? "", hasOwnName: own != nil,
                       value: node.value.map { "\($0)" } ?? "", frame: node.frame, isEnabled: isEnabled,
                       radioGroup: radioGroup, index: index)
    }

    /// Where Tab stopped, given what has keyboard focus inside the pane: one of its controls, or an
    /// element that is none of them. Focus on a whole radio group counts as its first button.
    func focusStop(_ focused: [XCUIElementSnapshot]) -> (key: String, control: Control)? {
        let stops = Array(zip(keys, controls))
        let hit = stops.first { stop in
            focused.contains { !$0.frame.isEmpty && stop.1.frame.insetBy(dx: -1, dy: -1).contains($0.frame) }
        } ?? stops.first { stop in
            stop.1.radioGroup != nil && focused.contains { $0.elementType == .radioGroup && $0.frame.contains(stop.1.frame) }
        }
        if let hit { return (hit.0, hit.1) }
        guard let last = focused.last else { return nil }
        let stray = Self.control(last, radioGroup: nil, index: nil, lines: lines)
        return ("other \(stray.summary)", stray)
    }

    /// Top of the content, which moves up as the pane scrolls down.
    var top: CGFloat { (controls.map(\.frame.minY) + lines.map(\.frame.minY)).min() ?? viewport.minY }
    var bottom: CGFloat { (controls.map(\.frame.maxY) + lines.map(\.frame.maxY)).max() ?? viewport.maxY }

    func shows(_ frame: CGRect) -> Bool { viewport.insetBy(dx: -1, dy: -1).contains(frame) }

    /// How far `later`, the same pane scrolled on, has to go back to show what it scrolled past: text and
    /// controls that were not fully in view here yet, and are cut off or gone at the top there. Nil when
    /// there are none.
    func skipped(by later: SettingsPane) -> CGFloat? {
        let moved = top - later.top
        let passed = (controls.map(\.frame) + lines.map(\.frame)).filter {
            $0.maxY > viewport.maxY + 1 && $0.minY - moved < later.viewport.minY - 1
        }
        guard let first = passed.map(\.minY).min() else { return nil }
        return later.viewport.minY - (first - moved) + 8
    }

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
}

extension WalkthroughUITestCase {
    /// Skips anywhere but a throwaway CI machine, for tests that change the app's saved access settings
    /// or run it with its background services. The Debug app on a developer's Mac shares both.
    func requireDisposableRunner() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PROGRAMA_UI_DISPOSABLE_RUNNER"] == "1",
                          "Changes saved access settings; runs in nightly-extended-tests.yml only")
    }

    /// Runs one action on the app from a terminal inside it, because the test runner's sandbox may not
    /// signal it or read its preferences. The app is found by the control socket only this test uses, so
    /// no other copy of Programa can be touched. Throws when a preference could not be read: a value nobody
    /// could read is not the same as none, and only a value that was read can be put back.
    func askApp(_ action: String, _ argument: String = "", waits: Bool = true) throws -> String {
        try fixture.write("""
        #!/bin/sh
        reply() { printf '%s\\n' "$1" > "$2.part"; mv "$2.part" "$2"; }
        app=$(/usr/sbin/lsof -t -- \(socketPath.shellQuoted))
        case "$app" in ''|*[!0-9]*) reply "error: socket owner '$app'" "$2"; exit 1 ;; esac
        path=$(ps -ww -o comm= -p "$app")
        case "$path" in *.app/Contents/MacOS/*) ;; *) reply "error: owner is $path" "$2"; exit 1 ;; esac
        id=$(defaults read "${path%/Contents/MacOS/*}/Contents/Info" CFBundleIdentifier)
        # A saved preference of the given type, "unset" for an app that has none, or an error. A failed
        # extraction does not say why, so the key is looked for among the top-level ones first.
        stored() {
          saved=$(defaults export "$id" - | plutil -convert xml1 -o - -) || { echo "error: preferences of $id cannot be read"; return; }
          case $(printf '%s\\n' "$saved" | grep -cxF "$(printf '\\t')<key>$1</key>") in
            0) echo unset ;;
            1)
              keypath=$(printf '%s' "$1" | sed 's/[.]/\\\\./g')
              printf '%s\\n' "$saved" | plutil -extract "$keypath" raw -expect "$2" -o - - 2>/dev/null ||
                echo "error: $1 of $id is saved but cannot be read" ;;
            *) echo "error: preferences of $id cannot be searched for $1" ;;
          esac
        }
        mode() { stored socketControlMode string; }
        access() { stored mobileChatCompanion.configuration data; }
        welcome() { stored programaWelcomeShown bool; }
        # Deletes a preference that was not there before, and nothing when what is there cannot be read.
        clear() { case "$2" in unset|error:*) ;; *) defaults delete "$id" "$1" ;; esac; }
        case "$1" in
          mode) reply "$(mode)" "$2" ;;
          restore-mode)
            if [ "$3" != unset ]; then defaults write "$id" socketControlMode -string "$3"
            else clear socketControlMode "$(mode)"; fi
            reply "$(mode)" "$2" ;;
          welcome) reply "$(welcome)" "$2" ;;
          restore-welcome)
            if [ "$3" != unset ]; then defaults write "$id" programaWelcomeShown -bool "$3"
            else clear programaWelcomeShown "$(welcome)"; fi
            reply "$(welcome)" "$2" ;;
          save) defaults write "$id" mobileChatCompanion.configuration -data "$3" && reply saved "$2" ;;
          read) reply "$(access)" "$2" ;;
          restore-access)
            # The app goes first, so it cannot save its own copy afterwards. That closes this terminal too.
            trap '' HUP
            kill -9 "$app"
            tries=0
            while kill -0 "$app" 2>/dev/null && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
            if [ "$3" != unset ]; then defaults write "$id" mobileChatCompanion.configuration -data "$3"
            else clear mobileChatCompanion.configuration "$(access)"; fi
            reply "$(access)" "$2" ;;
          crash) kill -9 "$app" ;;
        esac
        """, to: "app.sh")
        let terminal = try openWorkspace(fixture.root, title: "Walkthrough helper")
        _ = try settledText(terminal)
        let answer = fixture.url("answer-\(UUID().uuidString.prefix(8))")
        let command = ["sh", fixture.url("app.sh").path, action, answer.path, argument].map(\.shellQuoted).joined(separator: " ")
        _ = try socket.call("surface.send_text", ["surface_id": terminal.surface, "text": command + "\n"])
        guard waits else { return "" }
        guard waitUntil(15, { FileManager.default.fileExists(atPath: answer.path) }) else {
            throw WalkthroughError("“\(action)” did not finish")
        }
        let text = try String(contentsOf: answer, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("error:") { throw WalkthroughError("“\(action)”: \(text)") }
        return text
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

    /// What has keyboard focus inside the pane. A snapshot cannot answer this: `snapshot()` leaves out
    /// `hasKeyboardFocus`, and reads as false for every element. A query asks the app.
    private func keyboardFocus(in pane: SettingsPane, of window: XCUIElement) -> [XCUIElementSnapshot] {
        window.scrollViews.element(boundBy: pane.scrollerIndex).descendants(matching: .any)
            .matching(NSPredicate(format: "hasKeyboardFocus == true"))
            .allElementsBoundByIndex.compactMap { try? $0.snapshot() }
    }

    /// Reads the pane and where focus is in it. Tab can scroll the pane, so both are read until the pane
    /// has not moved between them. `focused` lists every element that says it has focus, for the record.
    func readFocus(_ window: XCUIElement) throws -> (pane: SettingsPane, stop: (key: String, control: SettingsPane.Control)?,
                                                     focused: [XCUIElementSnapshot]) {
        var pane = try readPane(window)
        for _ in 0..<8 {
            let focused = keyboardFocus(in: pane, of: window)
            let after = try readPane(window)
            let moved = abs(after.top - pane.top) >= 1
            pane = after
            if !moved { return (pane, pane.focusStop(focused), focused) }
        }
        throw WalkthroughError("the pane kept moving after Tab")
    }

    /// The text of the element macOS gives as this control's title (`AXTitleUIElement`). SwiftUI names the
    /// switches and pickers of a form only through this link, and VoiceOver reads it. Only an element found
    /// by a query can follow it; one from `snapshot()` always says there is no title. Nil when there is no
    /// link, it could not be read, or the query found another control.
    private func linkedTitle(of control: SettingsPane.Control, in window: XCUIElement) -> String? {
        guard let index = control.index else { return nil }
        let element = window.descendants(matching: control.type).element(boundBy: index)
        guard element.exists, element.frame == control.frame, element.responds(to: NSSelectorFromString("lastSnapshot")),
              let found = element.value(forKey: "lastSnapshot") as? NSObject,
              found.responds(to: NSSelectorFromString("titleUIElement")),
              let title = found.value(forKey: "titleUIElement") as? XCUIElementSnapshot else { return nil }
        return title.subtree.map(\.spokenText).first { !$0.isEmpty }
    }

    /// Controls that may have nothing but text beside them, by their `summary`, each with the reason why.
    /// Empty while every control of every pane has a name VoiceOver can read.
    private static let namelessForAReason: [String: String] = [:]

    /// Checks that VoiceOver has a name for every control: its own, or the title it is linked to. Any other
    /// control is returned as a problem, unless `namelessForAReason` lists it.
    func checkNames(_ controls: [SettingsPane.Control], in what: String, of window: XCUIElement) -> [String] {
        var linked: [String] = []
        var excepted: [String] = []
        var problems: [String] = []
        for control in controls where !control.hasOwnName {
            if let title = linkedTitle(of: control, in: window) {
                linked.append("\(control.summary): linked to “\(title)”")
            } else if control.name.isEmpty {
                problems.append("\(what): control without a name: type \(control.type.rawValue) at \(control.frame)")
            } else if let reason = Self.namelessForAReason[control.summary] {
                excepted.append("\(control.summary): \(reason)")
            } else {
                problems.append("\(what): only text beside it, no name: \(control.summary) at \(control.frame)")
            }
        }
        let own = controls.filter(\.hasOwnName)
        attach((own.map(\.summary) + linked).joined(separator: "\n"), named: "verified names: \(what)")
        if !excepted.isEmpty { attach(excepted.joined(separator: "\n"), named: "excepted names: \(what)") }
        // An activity's name is printed in the test's log.
        XCTContext.runActivity(named: "Names in \(what): \(own.count) own, \(linked.count) linked, \(excepted.count) excepted, "
            + "\(problems.count) missing") { _ in }
        return problems
    }

    /// Shows a pane page by page from its top to its bottom and calls `visit` on each page with its number
    /// and picture, with every closed group on it opened first. Everything in the pane is fully in view on
    /// some page, however far one scroll goes. Returns the pane as it is at the bottom, and throws when it
    /// does not get there.
    func scrollThrough(_ category: String, in window: XCUIElement,
                       visit: (SettingsPane, Int, XCUIScreenshot) throws -> Void) throws -> SettingsPane {
        try selectPane(category, in: window)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        var (pane, picture) = try settle(in: window)
        // Which direction is down follows a system setting. A pane starts at its top, where the wrong one
        // does nothing. A scroll can also get lost, so each direction has more than one try.
        var directions: [CGFloat] = [-1, -1, 1, 1]
        for page in 1...24 {
            try visit(pane, page, picture)
            guard pane.bottom > pane.viewport.maxY + 1 else { return pane }
            let before = pane
            let down = try directions.first {
                // A little over half the visible height, so whatever one step cuts off the next one shows.
                pane = try scroll(before, by: $0 * before.viewport.height * 0.6, in: window)
                return before.top - pane.top >= 1
            }
            guard let down else {
                attachHierarchy("\(category) stuck on page \(page)")
                throw WalkthroughError("\(category) stopped scrolling on page \(page) with \(Int(before.bottom - before.viewport.maxY)) points left below")
            }
            directions = [down, down, down]
            (pane, picture) = try settle(in: window)
            // A scroll that takes effect late looks lost, and lands together with the one sent in its place.
            var returns = 0
            while let distance = before.skipped(by: pane) {
                guard returns < 5 else {
                    throw WalkthroughError("\(category) scrolled past \(Int(distance)) points after page \(page) and did not come back")
                }
                returns += 1
                _ = try scroll(pane, by: -down * distance, in: window)
                (pane, picture) = try settle(in: window)
            }
        }
        throw WalkthroughError("\(category) did not end within 24 pages")
    }

    /// Opens the groups in view and takes the window's picture. The picture counts only when the pane is in
    /// the same place before and after it, because a late scroll can land in between.
    private func settle(in window: XCUIElement) throws -> (pane: SettingsPane, picture: XCUIScreenshot) {
        for _ in 0..<8 {
            let pane = try openGroups(in: readPane(window), of: window)
            let picture = window.screenshot()
            if abs(try readPane(window).top - pane.top) < 1 { return (pane, picture) }
        }
        throw WalkthroughError("the pane kept moving while its picture was taken")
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

    /// Scrolls by `distance` points and waits a moment for the pane to move.
    private func scroll(_ pane: SettingsPane, by distance: CGFloat, in window: XCUIElement) throws -> SettingsPane {
        let origin = window.frame.origin
        // The left margin, clear of text areas that scroll by themselves.
        let margin = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: pane.viewport.minX + 5 - origin.x, dy: pane.viewport.midY - origin.y))
        // A scroll goes to the view under the pointer, which is over the sidebar after a click there.
        margin.hover()
        margin.scroll(byDeltaX: 0, deltaY: distance)
        _ = try waitUntil(1) { abs(try readPane(window).top - pane.top) >= 1 }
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

private extension String {
    /// One word of a shell command, whatever is in it.
    var shellQuoted: String { "'" + replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
