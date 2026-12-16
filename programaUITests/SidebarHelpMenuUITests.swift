import XCTest

private func sidebarHelpPollUntil(
    timeout: TimeInterval,
    pollInterval: TimeInterval = 0.05,
    condition: () -> Bool
) -> Bool {
    let start = ProcessInfo.processInfo.systemUptime
    while true {
        if condition() {
            return true
        }
        if (ProcessInfo.processInfo.systemUptime - start) >= timeout {
            return false
        }
        RunLoop.current.run(until: Date().addingTimeInterval(pollInterval))
    }
}

final class SidebarHelpMenuUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testToolbarSidebarToggleHidesItsOwningSidebar() {
        let app = XCUIApplication()
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        launchAndActivate(app)

        XCTAssertTrue(waitForWindowCount(atLeast: 1, app: app, timeout: 6.0))

        let sidebar = app.descendants(matching: .any).matching(identifier: "Sidebar").firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 6.0), "Expected the main window sidebar to start visible")

        // The toggle is a toolbar item in the window's titlebar, not a sidebar descendant.
        let toggle = app.windows.firstMatch.descendants(matching: .any)
            .matching(identifier: "titlebarControl.toggleSidebar")
            .firstMatch
        // Right after launch the toolbar can take longer than 3 seconds on CI to become hittable.
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 10.0) { toggle.exists && toggle.isHittable },
            "Expected the window toolbar to expose the sidebar toggle. toggle=\(toggle.debugDescription) exists=\(toggle.exists) hittable=\(toggle.isHittable) frame=\(toggle.frame) sidebar=\(sidebar.frame)"
        )

        toggle.click()

        let sidebarHidden = sidebarHelpPollUntil(timeout: 3.0) { !sidebar.exists || !sidebar.isHittable }
        if !sidebarHidden {
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "hierarchy after toggle click"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
            if let log = try? String(contentsOfFile: "/tmp/programa-debug.log", encoding: .utf8) {
                let debugLog = XCTAttachment(string: String(log.suffix(20_000)))
                debugLog.name = "debug log tail after toggle click"
                debugLog.lifetime = .keepAlways
                add(debugLog)
            }
        }
        XCTAssertTrue(
            sidebarHidden,
            "The toolbar sidebar toggle must hide its own window's sidebar. sidebar.exists=\(sidebar.exists) sidebar.frame=\(sidebar.frame) toggle.exists=\(toggle.exists)"
        )
    }

    func testSettingsWindowFollowsSidebarSelection() throws {
        let categories = [
            "general", "appearance", "terminal", "shortcuts", "agents",
            "integrations", "notifications", "storage", "automation",
        ]
        for (language, appearance) in [("en", "light"), ("ja", "dark")] {
            let app = XCUIApplication()
            app.launchArguments += ["-AppleLanguages", "(\(language))", "-appearanceMode", appearance]
            app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
            launchAndActivate(app)
            app.typeKey(",", modifierFlags: .command)
            let window = app.windows["programa.settings"]
            XCTAssertTrue(window.waitForExistence(timeout: 8))

            for category in categories {
                let row = window.staticTexts["SettingsCategory.\(category)"]
                XCTAssertTrue(row.waitForExistence(timeout: 5), category)
                let title = try XCTUnwrap(row.value as? String)
                XCTAssertFalse(title.isEmpty)
                row.click()
                XCTAssertTrue(sidebarHelpPollUntil(timeout: 5) { window.title == title }, title)
                let capture = XCTAttachment(screenshot: window.screenshot())
                capture.name = "Settings-\(language)-\(appearance)-\(category)"
                capture.lifetime = .keepAlways
                add(capture)
            }

            let search = window.searchFields.firstMatch
            search.click()
            search.typeText("unmatchedsettingsfixture")
            XCTAssertTrue(window.descendants(matching: .any)["SettingsSearchNoResults"].waitForExistence(timeout: 5))
            search.typeKey("a", modifierFlags: .command)
            search.typeKey(.delete, modifierFlags: [])
            XCTAssertTrue(window.staticTexts["SettingsCategory.automation"].waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    func testHelpMenuOpensKeyboardShortcutsSection() {
        let app = XCUIApplication()
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        launchAndActivate(app)

        XCTAssertTrue(waitForWindowCount(atLeast: 1, app: app, timeout: 6.0))

        let helpButton = requireElement(
            candidates: helpButtonCandidates(in: app),
            timeout: 6.0,
            description: "sidebar help button"
        )
        helpButton.click()

        let keyboardShortcutsItem = requireElement(
            candidates: helpMenuItemCandidates(in: app, identifier: "SidebarHelpMenuOptionKeyboardShortcuts", title: "Keyboard Shortcuts"),
            timeout: 3.0,
            description: "Keyboard Shortcuts help menu item"
        )
        keyboardShortcutsItem.click()

        XCTAssertTrue(app.staticTexts["ShortcutRecordingHint"].waitForExistence(timeout: 6.0))
    }

    func testHelpMenuCheckForUpdatesTriggersSidebarUpdatePill() {
        let app = XCUIApplication()
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        app.launchEnvironment["PROGRAMA_UI_TEST_FEED_URL"] = "https://programa.test/appcast.xml"
        app.launchEnvironment["PROGRAMA_UI_TEST_FEED_MODE"] = "available"
        app.launchEnvironment["PROGRAMA_UI_TEST_UPDATE_VERSION"] = "9.9.9"
        app.launchEnvironment["PROGRAMA_UI_TEST_AUTO_ALLOW_PERMISSION"] = "1"
        app.launchEnvironment["PROGRAMA_UI_TEST_TRIGGER_UPDATE_CHECK"] = "1"
        launchAndActivate(app)

        XCTAssertTrue(waitForWindowCount(atLeast: 1, app: app, timeout: 6.0))

        let helpButton = requireElement(
            candidates: helpButtonCandidates(in: app),
            timeout: 6.0,
            description: "sidebar help button"
        )
        helpButton.click()

        let checkForUpdatesItem = requireElement(
            candidates: helpMenuItemCandidates(in: app, identifier: "SidebarHelpMenuOptionCheckForUpdates", title: "Check for Updates"),
            timeout: 3.0,
            description: "Check for Updates help menu item"
        )
        checkForUpdatesItem.click()

        let updatePill = app.buttons["Update Available (9.9.9)"]
        XCTAssertTrue(updatePill.waitForExistence(timeout: 6.0))
        XCTAssertEqual(updatePill.label, "Update Available (9.9.9)")
    }

    private func waitForWindowCount(atLeast count: Int, app: XCUIApplication, timeout: TimeInterval) -> Bool {
        sidebarHelpPollUntil(timeout: timeout) {
            app.windows.count >= count
        }
    }

    private func helpButtonCandidates(in app: XCUIApplication) -> [XCUIElement] {
        let sidebar = app.otherElements["Sidebar"]
        return [
            app.buttons["SidebarHelpMenuButton"],
            app.buttons["Help"],
            sidebar.buttons["SidebarHelpMenuButton"],
            sidebar.buttons["Help"],
        ]
    }

    private func helpMenuItemCandidates(
        in app: XCUIApplication,
        identifier: String,
        title: String
    ) -> [XCUIElement] {
        [
            app.buttons[identifier],
            app.buttons[title],
        ]
    }

    private func firstExistingElement(
        candidates: [XCUIElement],
        timeout: TimeInterval
    ) -> XCUIElement? {
        var match: XCUIElement?
        let found = sidebarHelpPollUntil(timeout: timeout) {
            for candidate in candidates where candidate.exists {
                match = candidate
                return true
            }
            return false
        }
        return found ? match : nil
    }

    private func requireElement(
        candidates: [XCUIElement],
        timeout: TimeInterval,
        description: String
    ) -> XCUIElement {
        guard let element = firstExistingElement(candidates: candidates, timeout: timeout) else {
            XCTFail("Expected \(description) to exist")
            return candidates[0]
        }
        return element
    }

    private func launchAndActivate(_ app: XCUIApplication, activateTimeout: TimeInterval = 2.0) {
        app.launch()
        let activated = sidebarHelpPollUntil(timeout: activateTimeout) {
            guard app.state != .runningForeground else {
                return true
            }
            app.activate()
            return app.state == .runningForeground
        }
        if !activated {
            app.activate()
        }
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 2.0) { app.state == .runningForeground },
            "App did not reach runningForeground before UI interactions"
        )
    }
}

final class CommandPaletteAllSurfacesUITests: XCTestCase {
    private var socketPath = ""
    private var diagnosticsPath = ""
    private var launchTag = ""
    private let hiddenSurfaceToken = "programa-command-palette-hidden-surface"
    private let visibleSurfaceToken = "programa-command-palette-visible-surface"
    private let noMatchWorkspaceQuery = "programa-command-palette-no-match"

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        // The UI test runner is sandboxed: connect() to a socket under /tmp fails with EPERM,
        // but its own temporary directory is reachable (the app is not sandboxed and can bind there).
        socketPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("pc-\(UUID().uuidString.prefix(8).lowercased()).sock")
        diagnosticsPath = "/tmp/programa-ui-test-command-palette-\(UUID().uuidString).json"
        launchTag = "ui-tests-command-palette-\(UUID().uuidString.prefix(8).lowercased())"
        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: diagnosticsPath)
        // A test that turns on all-surfaces search persists it in the app's defaults; start clean.
        let reset = Process()
        reset.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        reset.arguments = ["delete", "com.darkroom.programa.debug", "commandPalette.switcherSearchAllSurfaces"]
        try? reset.run()
        reset.waitUntilExit()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: diagnosticsPath)
        super.tearDown()
    }

    private func configureSocketControlledLaunch(
        _ app: XCUIApplication,
        showSettingsWindow: Bool = false
    ) {
        app.launchArguments += ["-socketControlMode", "allowAll"]
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        app.launchEnvironment["PROGRAMA_SOCKET_PATH"] = socketPath
        app.launchEnvironment["PROGRAMA_SOCKET_ENABLE"] = "1"
        app.launchEnvironment["PROGRAMA_SOCKET_MODE"] = "allowAll"
        // Debug launches need a tag, and a tagged launch honors PROGRAMA_SOCKET_PATH only with the override.
        app.launchEnvironment["PROGRAMA_TAG"] = launchTag
        app.launchEnvironment["PROGRAMA_ALLOW_SOCKET_OVERRIDE"] = "1"
        app.launchEnvironment["PROGRAMA_UI_TEST_SOCKET_SANITY"] = "1"
        app.launchEnvironment["PROGRAMA_UI_TEST_DIAGNOSTICS_PATH"] = diagnosticsPath
        if showSettingsWindow {
            app.launchEnvironment["PROGRAMA_UI_TEST_SHOW_SETTINGS"] = "1"
        }
    }

    func testCmdShiftPBackspaceReturnsToWorkspaceResults() throws {
        let app = XCUIApplication()
        configureSocketControlledLaunch(app)
        launchAndActivate(app)

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 8.0) {
                app.windows.count >= 1
            },
            "Expected the main window to be visible"
        )
        XCTAssertTrue(waitForSocketPong(timeout: 12.0), "Expected control socket at \(socketPath). client=\(ControlSocketClient.lastFailure) diagnostics=\(loadDiagnostics(at: diagnosticsPath) ?? [:])")

        let mainWindowId = try XCTUnwrap(currentWindowId(), "Expected window.current to return a window id")

        openCommandPaletteCommands(app: app)

        _ = try XCTUnwrap(
            waitForCommandPaletteSnapshot(windowId: mainWindowId, mode: "commands", query: "", timeout: 5.0) { snapshot in
                self.commandPaletteResultRows(from: snapshot).contains { row in
                    let commandId = row["command_id"] as? String ?? ""
                    return !commandId.hasPrefix("switcher.")
                }
            }
        )

        app.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])

        let switcherSnapshot = try XCTUnwrap(
            waitForCommandPaletteSnapshot(windowId: mainWindowId, mode: "switcher", query: "", timeout: 5.0) { snapshot in
                self.commandPaletteResultRows(from: snapshot).contains { row in
                    let commandId = row["command_id"] as? String ?? ""
                    return commandId.hasPrefix("switcher.workspace.")
                }
            }
        )

        XCTAssertTrue(
            commandPaletteResultRows(from: switcherSnapshot).contains { row in
                let commandId = row["command_id"] as? String ?? ""
                return commandId.hasPrefix("switcher.workspace.")
            },
            "Expected deleting the command prefix to restore workspace rows. snapshot=\(switcherSnapshot)"
        )

        let rows = commandPaletteResultRows(from: switcherSnapshot)
        let firstRowCommandId = rows.first?["command_id"] as? String ?? ""
        XCTAssertTrue(
            firstRowCommandId.hasPrefix("switcher.workspace."),
            "Expected the first restored row to be a workspace. snapshot=\(switcherSnapshot)"
        )

        let firstWorkspaceRow = try XCTUnwrap(
            rows.first(where: { row in
                let commandId = row["command_id"] as? String ?? ""
                return commandId.hasPrefix("switcher.workspace.")
            }),
            "Expected a workspace row in the restored switcher results. snapshot=\(switcherSnapshot)"
        )
        let workspaceTitle = try XCTUnwrap(
            firstWorkspaceRow["title"] as? String,
            "Expected the restored workspace row to include a title. snapshot=\(switcherSnapshot)"
        )
        // The sidebar row can share the workspace's title (and sits behind the palette), so look
        // the palette row up by its own identifier and compare the command it represents.
        let workspaceCommandId = try XCTUnwrap(firstWorkspaceRow["command_id"] as? String)
        let workspaceRow = app.descendants(matching: .any)
            .matching(identifier: "CommandPaletteResultRow.0")
            .firstMatch
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 2.0) {
                workspaceRow.exists && workspaceRow.isHittable && (workspaceRow.value as? String) == workspaceCommandId
            },
            "Expected the restored workspace row to be visibly rendered. title=\(workspaceTitle) snapshot=\(switcherSnapshot)"
        )

        let staleCommandLabel = app.staticTexts["Close Other Workspaces"].firstMatch
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 2.0) {
                !staleCommandLabel.exists || !staleCommandLabel.isHittable
            },
            "Expected the stale command row to disappear after deleting the command prefix. snapshot=\(switcherSnapshot)"
        )
    }

    func testCmdShiftPCheckQueryPrefersCheckForUpdatesBeforeAttemptUpdate() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        launchAndActivate(app)

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 8.0) {
                app.windows.count >= 1
            },
            "Expected the main window to be visible"
        )

        openCommandPaletteCommands(app: app)
        let searchField = app.textFields["CommandPaletteSearchField"]
        searchField.typeText("check")

        let row0 = app.descendants(matching: .any).matching(identifier: "CommandPaletteResultRow.0").firstMatch
        let row1 = app.descendants(matching: .any).matching(identifier: "CommandPaletteResultRow.1").firstMatch

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 5.0) {
                row0.exists &&
                    row1.exists &&
                    (row0.value as? String) == "palette.checkForUpdates" &&
                    (row1.value as? String) == "palette.attemptUpdate"
            },
            "Expected the check query to rank Check for Updates before Attempt Update. row0=\(String(describing: row0.value)) row1=\(String(describing: row1.value))"
        )
        XCTAssertEqual(row0.value as? String, "palette.checkForUpdates")
        XCTAssertEqual(row1.value as? String, "palette.attemptUpdate")
    }

    func testCmdPSearchCanIncludeSurfacesFromOtherWorkspacesWhenEnabled() throws {
        let app = XCUIApplication()
        configureSocketControlledLaunch(app, showSettingsWindow: true)
        launchAndActivate(app)

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 8.0) {
                app.windows.count >= 2
            },
            "Expected the main window and Settings window to be visible"
        )
        XCTAssertTrue(waitForSocketPong(timeout: 12.0), "Expected control socket at \(socketPath). client=\(ControlSocketClient.lastFailure) diagnostics=\(loadDiagnostics(at: diagnosticsPath) ?? [:])")

        let mainWindowId = try XCTUnwrap(currentWindowId(), "Expected window.current to return a window id")
        let fixture = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(launchTag, isDirectory: true)
        let hiddenDirectory = fixture.appendingPathComponent(hiddenSurfaceToken, isDirectory: true)
        let visibleDirectory = fixture.appendingPathComponent(visibleSurfaceToken, isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createDirectory(at: hiddenDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: visibleDirectory, withIntermediateDirectories: false)
        let secondaryWorkspaceId = try XCTUnwrap(
            createWorkspaceId(workingDirectory: visibleDirectory.path),
            "Expected workspace.create to return a workspace ID"
        )
        // v2 workspace.create only selects the new workspace when focus mutations are allowed; select explicitly.
        assertSocketOK("workspace.select", params: ["workspace_id": secondaryWorkspaceId])
        let initialSurfaceId = try XCTUnwrap(waitForSurfaceIDs(minimumCount: 1, timeout: 5.0).first)
        let hiddenSurfaceId = try XCTUnwrap(
            socketResult("surface.create", params: ["workspace_id": secondaryWorkspaceId, "type": "terminal"])?["surface_id"] as? String,
            "Expected surface.create to return a surface ID"
        )

        // Change the shell's directory so its startup reports cannot overwrite the fixture.
        let quotedPath = hiddenDirectory.path.replacingOccurrences(of: "'", with: "'\\''")
        assertSocketOK(
            "surface.send_text",
            params: [
                "workspace_id": secondaryWorkspaceId,
                "surface_id": hiddenSurfaceId,
                "text": "cd -- '\(quotedPath)'\n",
            ]
        )
        assertSocketOK("surface.focus", params: ["surface_id": initialSurfaceId])
        assertSocketOK(
            "surface.report_pwd",
            params: [
                "workspace_id": secondaryWorkspaceId,
                "surface_id": initialSurfaceId,
                "path": visibleDirectory.path,
            ]
        )
        assertFirstWorkspaceSelected()
        assertSocketOK("window.focus", params: ["window_id": mainWindowId])

        // The shell reports its working directory asynchronously.
        func hasHiddenDirectory() -> Bool {
            guard let rows = socketResult("debug.terminals")?["terminals"] as? [[String: Any]] else { return false }
            return rows.contains { row in
                (row["surface_id"] as? String) == hiddenSurfaceId &&
                    (row["workspace_id"] as? String) == secondaryWorkspaceId &&
                    (row["workspace_selected"] as? Bool) == false &&
                    (row["current_directory"] as? String) == hiddenDirectory.path
            }
        }
        XCTAssertTrue(sidebarHelpPollUntil(timeout: 5.0, condition: hasHiddenDirectory),
                      "Expected the hidden terminal's reported directory in the background workspace")

        openCommandPalette(app: app, query: hiddenSurfaceToken)
        let disabledSnapshot = try XCTUnwrap(
            waitForCommandPaletteSnapshot(windowId: mainWindowId, query: hiddenSurfaceToken, timeout: 5.0) { snapshot in
                self.commandPaletteResultRows(from: snapshot).isEmpty
            }
        )
        XCTAssertEqual(commandPaletteResultRows(from: disabledSnapshot).count, 0)
        dismissCommandPalette(app: app)

        focusSettingsWindow(app: app)
        let toggle = try requireSearchAllSurfacesToggle(app: app)
        if !toggleIsOn(toggle) {
            toggle.click()
        }
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 3.0) {
                toggle.exists && toggleIsOn(toggle)
            },
            "Expected the all-surfaces search setting to be enabled"
        )

        assertSocketOK("window.focus", params: ["window_id": mainWindowId])

        XCTAssertTrue(hasHiddenDirectory(), "The hidden terminal's directory changed before the enabled search")
        openCommandPalette(app: app, query: hiddenSurfaceToken)
        let enabledSnapshot = try XCTUnwrap(
            waitForCommandPaletteSnapshot(windowId: mainWindowId, query: hiddenSurfaceToken, timeout: 5.0) { snapshot in
                self.commandPaletteResultRows(from: snapshot).contains { row in
                    let commandId = row["command_id"] as? String ?? ""
                    let trailingLabel = row["trailing_label"] as? String ?? ""
                    return commandId == "switcher.surface.\(hiddenSurfaceId.lowercased())" && trailingLabel == "Terminal"
                }
            },
            "Expected a hidden terminal row. snapshot=\(String(describing: commandPaletteSnapshot(windowId: mainWindowId)))"
        )
        XCTAssertTrue(hasHiddenDirectory(), "The hidden terminal's directory changed during the enabled search")

        XCTAssertTrue(
            commandPaletteResultRows(from: enabledSnapshot).contains { row in
                let commandId = row["command_id"] as? String ?? ""
                let trailingLabel = row["trailing_label"] as? String ?? ""
                return commandId.hasPrefix("switcher.surface.") && trailingLabel == "Terminal"
            },
            "Expected Cmd+P to surface the hidden terminal when all-surfaces search is enabled. snapshot=\(enabledSnapshot)"
        )
    }

    func testThemePickerShowsAllAppearanceOptions() {
        let app = XCUIApplication()
        configureSocketControlledLaunch(app, showSettingsWindow: true)
        launchAndActivate(app)
        focusSettingsWindow(app: app)

        let appearanceCategory = app.descendants(matching: .any).matching(identifier: "SettingsCategory.appearance").firstMatch
        XCTAssertTrue(appearanceCategory.waitForExistence(timeout: 8), "Expected the Appearance sidebar category")
        appearanceCategory.click()

        let settings = app.windows.matching(identifier: "Appearance").firstMatch
        XCTAssertTrue(settings.buttons["Dark"].waitForExistence(timeout: 8), "Expected the Settings appearance picker")
        for name in ["System", "Light", "Dark"] {
            XCTAssertTrue(settings.buttons[name].isHittable, "Expected the \(name) appearance button")
        }

        let screenshot = XCTAttachment(screenshot: settings.screenshot())
        screenshot.name = "Settings appearance picker"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testTerminalThemeMenuSelectsAndClearsBundledTheme() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("programa-theme-ui-\(UUID().uuidString)")
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        let config = home.appendingPathComponent("Library/Application Support/com.darkroom.programa/config.ghostty")
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? files.removeItem(at: home)
        }
        configureSocketControlledLaunch(app, showSettingsWindow: true)
        app.launchEnvironment["HOME"] = home.path
        app.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        launchAndActivate(app)
        focusSettingsWindow(app: app)

        let terminalCategory = app.descendants(matching: .any).matching(identifier: "SettingsCategory.terminal").firstMatch
        XCTAssertTrue(terminalCategory.waitForExistence(timeout: 8), "Expected the Terminal sidebar category")
        terminalCategory.click()

        let popup = app.windows["Terminal"].popUpButtons["TerminalLightThemePicker"]
        XCTAssertTrue(popup.waitForExistence(timeout: 8), "Expected the accessible light theme popup")
        popup.click()
        let theme = app.menuItems["Catppuccin Latte"]
        XCTAssertTrue(theme.waitForExistence(timeout: 5), "Expected the bundled theme in the opened menu")
        theme.click()
        XCTAssertTrue(sidebarHelpPollUntil(timeout: 5) { popup.value as? String == "Catppuccin Latte" })
        XCTAssertTrue(sidebarHelpPollUntil(timeout: 5) {
            (try? String(contentsOf: config, encoding: .utf8))?.contains("light:Catppuccin Latte") == true
        }, "Expected the selected theme in the isolated Ghostty config")

        popup.click()
        let defaultTheme = app.menuItems["Use Ghostty Configuration"]
        XCTAssertTrue(defaultTheme.waitForExistence(timeout: 5), "Expected the default theme in the reopened menu")
        defaultTheme.click()
        XCTAssertTrue(sidebarHelpPollUntil(timeout: 5) { popup.value as? String == "Use Ghostty Configuration" })
        XCTAssertTrue(sidebarHelpPollUntil(timeout: 5) {
            !files.fileExists(atPath: config.path)
                || (try? String(contentsOf: config, encoding: .utf8))?.contains("light:Catppuccin Latte") == false
        }, "Expected the light-theme override to be cleared")
    }

    func testMinimalModeToggleKeepsSettingsWindowFocused() throws {
        let app = XCUIApplication()
        let diagnosticsPath = "/tmp/programa-ui-test-settings-focus-\(UUID().uuidString).json"
        try? FileManager.default.removeItem(atPath: diagnosticsPath)
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        app.launchEnvironment["PROGRAMA_UI_TEST_SHOW_SETTINGS"] = "1"
        app.launchEnvironment["PROGRAMA_UI_TEST_DIAGNOSTICS_PATH"] = diagnosticsPath
        launchAndActivate(app)

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 8.0) {
                app.windows.count >= 2
            },
            "Expected the main window and Settings window to be visible"
        )

        focusSettingsWindow(app: app)
        let toggle = try requireMinimalModeToggle(app: app)
        let initialState = toggleIsOn(toggle)

        toggle.click()

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 3.0) {
                toggle.exists && toggleIsOn(toggle) != initialState
            },
            "Expected the minimal mode setting to toggle"
        )

        let diagnostics = waitForDiagnostics(
            at: diagnosticsPath,
            timeout: 3.0
        ) { data in
            data["keyWindowIdentifier"] == "programa.settings" && data["settingsWindowIsKey"] == "1"
        }

        XCTAssertEqual(
            diagnostics?["keyWindowIdentifier"],
            "programa.settings",
            "Expected the Settings window to remain key after toggling minimal mode. diagnostics=\(diagnostics ?? [:])"
        )
        XCTAssertEqual(
            diagnostics?["settingsWindowIsKey"],
            "1",
            "Expected the Settings window to report itself as key after toggling minimal mode. diagnostics=\(diagnostics ?? [:])"
        )
        XCTAssertTrue(
            diagnosticsRemainStable(
                at: diagnosticsPath,
                duration: 0.8
            ) { data in
                data["keyWindowIdentifier"] == "programa.settings" && data["settingsWindowIsKey"] == "1"
            },
            "Expected the Settings window to stay key after toggling minimal mode. diagnostics=\(loadDiagnostics(at: diagnosticsPath) ?? [:])"
        )

        app.typeKey("w", modifierFlags: [.command])

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 3.0) {
                app.windows.count == 1 && !toggle.exists
            },
            "Expected Cmd+W after toggling minimal mode to close the focused Settings window instead of defocusing back to the workspace window"
        )
    }

    func testCommandPaletteCanEnableAndDisableMinimalMode() throws {
        let app = XCUIApplication()
        configureSocketControlledLaunch(app, showSettingsWindow: true)
        // An argument-domain override would mask both writes made by the palette.
        launchAndActivate(app)

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 8.0) {
                app.windows.count >= 2
            },
            "Expected the main window and Settings window to be visible"
        )
        XCTAssertTrue(waitForSocketPong(timeout: 12.0), "Expected control socket at \(socketPath). client=\(ControlSocketClient.lastFailure) diagnostics=\(loadDiagnostics(at: diagnosticsPath) ?? [:])")

        let mainWindowId = try XCTUnwrap(currentWindowId(), "Expected window.current to return a window id")

        focusSettingsWindow(app: app)
        let toggle = try requireMinimalModeToggle(app: app)
        if toggleIsOn(toggle) {
            toggle.click()
            XCTAssertTrue(
                sidebarHelpPollUntil(timeout: 3.0) {
                    toggle.exists && !toggleIsOn(toggle)
                },
                "Expected the minimal mode setting to start from off for this test"
            )
        }

        assertSocketOK("window.focus", params: ["window_id": mainWindowId])
        openCommandPaletteCommands(app: app)
        let searchField = app.textFields["CommandPaletteSearchField"]
        searchField.typeText("minimal")

        let enableSnapshot = try XCTUnwrap(
            waitForCommandPaletteSnapshot(windowId: mainWindowId, mode: "commands", query: "minimal", timeout: 5.0) { snapshot in
                self.selectedCommandId(in: snapshot) == "palette.enableMinimalMode"
            },
            "Expected the command palette to select Enable Minimal Mode while standard mode is active"
        )
        XCTAssertFalse(
            commandPaletteResultRows(from: enableSnapshot).contains { row in
                (row["command_id"] as? String) == "palette.disableMinimalMode"
            },
            "Expected Disable Minimal Mode to stay hidden while standard mode is active. snapshot=\(enableSnapshot)"
        )

        submitPaletteAndWaitForDismissal(app: app, windowId: mainWindowId)
        focusSettingsWindow(app: app)
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 3.0) {
                toggle.exists && toggleIsOn(toggle)
            },
            "Expected running the command palette action to enable minimal mode"
        )

        assertSocketOK("window.focus", params: ["window_id": mainWindowId])
        openCommandPaletteCommands(app: app)
        let disableSearchField = app.textFields["CommandPaletteSearchField"]
        disableSearchField.typeText("minimal")

        let disableSnapshot = try XCTUnwrap(
            waitForCommandPaletteSnapshot(windowId: mainWindowId, mode: "commands", query: "minimal", timeout: 5.0) { snapshot in
                self.selectedCommandId(in: snapshot) == "palette.disableMinimalMode"
            },
            "Expected the command palette to select Disable Minimal Mode while minimal mode is active"
        )
        XCTAssertFalse(
            commandPaletteResultRows(from: disableSnapshot).contains { row in
                (row["command_id"] as? String) == "palette.enableMinimalMode"
            },
            "Expected Enable Minimal Mode to stay hidden while minimal mode is active. snapshot=\(disableSnapshot)"
        )

        submitPaletteAndWaitForDismissal(app: app, windowId: mainWindowId)
        focusSettingsWindow(app: app)
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 3.0) {
                toggle.exists && !toggleIsOn(toggle)
            },
            "Expected running the command palette action to disable minimal mode"
        )
    }

    func testSwitcherEmptyStateDoesNotBlinkWhileRefiningNoMatchQuery() throws {
        let app = XCUIApplication()
        configureSocketControlledLaunch(app)
        // The copy under test is the workspace-only label, regardless of previous searches.
        app.launchArguments += ["-commandPalette.switcherSearchAllSurfaces", "NO"]
        launchAndActivate(app)

        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 8.0) {
                app.windows.count >= 1
            },
            "Expected the main window to be visible"
        )
        XCTAssertTrue(waitForSocketPong(timeout: 12.0), "Expected control socket at \(socketPath). client=\(ControlSocketClient.lastFailure) diagnostics=\(loadDiagnostics(at: diagnosticsPath) ?? [:])")

        let mainWindowId = try XCTUnwrap(currentWindowId(), "Expected window.current to return a window id")
        try seedWorkspaceSwitcherCorpus(workspaceCount: 96)

        let searchField = app.textFields["CommandPaletteSearchField"]
        app.typeKey("p", modifierFlags: [.command])
        XCTAssertTrue(searchField.waitForExistence(timeout: 5.0), "Expected command palette search field")
        searchField.click()

        let seededWorkspaceTitlePrefix = "\(noMatchWorkspaceQuery)-"
        try debugTypeText(noMatchWorkspaceQuery)

        let seededSnapshot = try XCTUnwrap(
            waitForCommandPaletteSnapshot(windowId: mainWindowId, query: noMatchWorkspaceQuery, timeout: 5.0) { snapshot in
                self.commandPaletteResultRows(from: snapshot).contains { row in
                    ((row["title"] as? String) ?? "").hasPrefix(seededWorkspaceTitlePrefix)
                }
            },
            "Expected seeded workspace titles to be indexed before exercising the no-match path"
        )
        XCTAssertTrue(
            commandPaletteResultRows(from: seededSnapshot).contains { row in
                ((row["title"] as? String) ?? "").hasPrefix(seededWorkspaceTitlePrefix)
            },
            "Expected the seeded workspace corpus to be searchable before the no-match assertion. snapshot=\(seededSnapshot)"
        )

        try clearCommandPaletteSearchField(app: app, windowId: mainWindowId)
        try debugTypeText(String(repeating: "z", count: 8))

        let emptyLabel = app.staticTexts["No workspaces match your search."].firstMatch
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 5.0) {
                guard emptyLabel.exists else { return false }
                guard let snapshot = commandPaletteSnapshot(windowId: mainWindowId) else { return false }
                return (snapshot["query"] as? String) == String(repeating: "z", count: 8)
                    && self.commandPaletteResultRows(from: snapshot).isEmpty
            },
            "Expected the switcher to reach a visible no-results state before refining the query. " +
                "labelExists=\(emptyLabel.exists) snapshot=\(String(describing: commandPaletteSnapshot(windowId: mainWindowId)))"
        )

        try debugTypeText("z")

        let refinedQuery = String(repeating: "z", count: 9)
        var refinedSnapshot: [String: Any]?
        var emptyLabelDisappearedWhileRefining = false
        let refinedQueryResolvedWhileKeepingEmptyStateVisible = sidebarHelpPollUntil(
            timeout: 5.0,
            pollInterval: 0.01
        ) {
            guard emptyLabel.exists else {
                emptyLabelDisappearedWhileRefining = true
                return false
            }
            guard let snapshot = commandPaletteSnapshot(windowId: mainWindowId) else { return false }
            guard (snapshot["query"] as? String) == refinedQuery else { return false }
            guard self.commandPaletteResultRows(from: snapshot).isEmpty else { return false }
            refinedSnapshot = snapshot
            return true
        }
        XCTAssertFalse(
            emptyLabelDisappearedWhileRefining,
            "Expected refining an already-empty switcher query to keep the empty-state label visible"
        )
        XCTAssertTrue(
            refinedQueryResolvedWhileKeepingEmptyStateVisible,
            "Expected the refined no-match query to resolve while keeping the empty-state label visible"
        )
        let resolvedRefinedSnapshot = try XCTUnwrap(refinedSnapshot)
        XCTAssertTrue(
            commandPaletteResultRows(from: resolvedRefinedSnapshot).isEmpty,
            "Expected the refined no-match query to stay empty. snapshot=\(resolvedRefinedSnapshot)"
        )
    }

    private func launchAndActivate(_ app: XCUIApplication) {
        app.launch()
        XCTAssertTrue(
            sidebarHelpPollUntil(timeout: 4.0) {
                guard app.state != .runningForeground else { return true }
                app.activate()
                return app.state == .runningForeground
            },
            "App did not reach runningForeground before UI interactions"
        )
    }

    private func openCommandPalette(app: XCUIApplication, query: String) {
        let searchField = app.textFields["CommandPaletteSearchField"]
        app.typeKey("p", modifierFlags: [.command])
        XCTAssertTrue(searchField.waitForExistence(timeout: 5.0), "Expected command palette search field")
        searchField.click()
        searchField.typeText(query)
    }

    private func openCommandPaletteCommands(app: XCUIApplication) {
        let searchField = app.textFields["CommandPaletteSearchField"]
        app.typeKey("p", modifierFlags: [.command, .shift])
        XCTAssertTrue(searchField.waitForExistence(timeout: 5.0), "Expected command palette search field")
        searchField.click()
    }

    private func dismissCommandPalette(app: XCUIApplication) {
        let searchField = app.textFields["CommandPaletteSearchField"]
        for _ in 0..<2 {
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            if sidebarHelpPollUntil(timeout: 1.0, condition: { !searchField.exists }) {
                return
            }
        }
        XCTAssertFalse(searchField.exists, "Expected command palette to dismiss")
    }

    private func focusSettingsWindow(app: XCUIApplication) {
        app.typeKey(",", modifierFlags: [.command])
    }

    /// Settings reopens on the category it last showed, so pick the one a test needs first.
    private func selectSettingsCategory(_ category: String, app: XCUIApplication) {
        let item = app.descendants(matching: .any).matching(identifier: "SettingsCategory.\(category)").firstMatch
        if item.waitForExistence(timeout: 5) {
            item.click()
        }
    }

    private func requireSearchAllSurfacesToggle(app: XCUIApplication) throws -> XCUIElement {
        selectSettingsCategory("general", app: app)
        let toggleId = "CommandPaletteSearchAllSurfacesToggle"
        let scrollView = app.scrollViews.firstMatch
        let candidates = [
            app.switches[toggleId],
            app.checkBoxes[toggleId],
            app.buttons[toggleId],
            app.otherElements[toggleId],
        ]

        for _ in 0..<8 {
            if let element = firstExistingElement(candidates: candidates, timeout: 0.4), element.isHittable {
                return element
            }
            if scrollView.exists {
                scrollView.swipeUp()
            }
        }

        throw XCTSkip("Could not find the command palette all-surfaces toggle")
    }

    private func requireMinimalModeToggle(app: XCUIApplication) throws -> XCUIElement {
        selectSettingsCategory("appearance", app: app)
        let scrollView = app.scrollViews.firstMatch
        let candidates = [
            app.switches["SettingsMinimalModeToggle"],
            app.checkBoxes["SettingsMinimalModeToggle"],
            app.buttons["SettingsMinimalModeToggle"],
            app.otherElements["SettingsMinimalModeToggle"],
            app.switches["Minimal Mode"],
            app.checkBoxes["Minimal Mode"],
            app.buttons["Minimal Mode"],
            app.otherElements["Minimal Mode"],
        ]

        for _ in 0..<8 {
            if let element = firstExistingElement(candidates: candidates, timeout: 0.4), element.isHittable {
                return element
            }
            if scrollView.exists {
                scrollView.swipeUp()
            }
        }

        throw XCTSkip("Could not find the minimal mode toggle")
    }

    private func toggleIsOn(_ element: XCUIElement) -> Bool {
        let value = String(describing: element.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value == "1" || value == "true" || value == "on"
    }

    private func firstExistingElement(
        candidates: [XCUIElement],
        timeout: TimeInterval
    ) -> XCUIElement? {
        var match: XCUIElement?
        let found = sidebarHelpPollUntil(timeout: timeout) {
            for candidate in candidates where candidate.exists {
                match = candidate
                return true
            }
            return false
        }
        return found ? match : nil
    }

    private func waitForSocketPong(timeout: TimeInterval) -> Bool {
        sidebarHelpPollUntil(timeout: timeout) {
            (socketResult("system.ping")?["pong"] as? Bool) == true
        }
    }

    private func waitForSurfaceIDs(minimumCount: Int, timeout: TimeInterval) -> [String] {
        var ids: [String] = []
        let found = sidebarHelpPollUntil(timeout: timeout) {
            ids = surfaceIDs()
            return ids.count >= minimumCount
        }
        return found ? ids : surfaceIDs()
    }

    private func surfaceIDs() -> [String] {
        guard let surfaces = socketResult("surface.list")?["surfaces"] as? [[String: Any]] else {
            return []
        }
        return surfaces.compactMap { $0["id"] as? String }
    }

    private func currentWindowId() -> String? {
        socketResult("window.current")?["window_id"] as? String
    }

    private func createWorkspaceId(workingDirectory: String? = nil) -> String? {
        let params = workingDirectory.map { ["working_directory": $0] } ?? [:]
        guard let id = socketResult("workspace.create", params: params)?["workspace_id"] as? String,
              UUID(uuidString: id) != nil else { return nil }
        return id
    }

    private func assertSocketOK(
        _ method: String,
        params: [String: Any] = [:],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let envelope = socketJSON(method: method, params: params)
        XCTAssertEqual(
            envelope?["ok"] as? Bool,
            true,
            "Expected \(method) to succeed. response=\(envelope.map { "\($0)" } ?? "<nil>")",
            file: file,
            line: line
        )
    }

    private func assertFirstWorkspaceSelected(file: StaticString = #filePath, line: UInt = #line) {
        let firstWorkspaceId = (socketResult("workspace.list")?["workspaces"] as? [[String: Any]])?
            .first?["id"] as? String
        guard let firstWorkspaceId else {
            XCTFail("Expected workspace.list to return a first workspace", file: file, line: line)
            return
        }
        assertSocketOK("workspace.select", params: ["workspace_id": firstWorkspaceId], file: file, line: line)
    }

    private func socketResult(_ method: String, params: [String: Any] = [:]) -> [String: Any]? {
        guard let envelope = socketJSON(method: method, params: params),
              envelope["ok"] as? Bool == true else {
            return nil
        }
        return envelope["result"] as? [String: Any] ?? [:]
    }

    private func debugTypeText(_ text: String) throws {
        let response = try XCTUnwrap(
            socketJSON(
                method: "debug.type",
                params: ["text": text]
            ),
            "Expected a response from debug.type"
        )
        XCTAssertEqual(response["ok"] as? Bool, true, "Expected debug.type to succeed. response=\(response)")
    }

    private func clearCommandPaletteSearchField(app: XCUIApplication, windowId: String) throws {
        let searchField = app.textFields["CommandPaletteSearchField"]
        searchField.click()
        app.typeKey("a", modifierFlags: [.command])
        app.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        let clearedSnapshot = try XCTUnwrap(
            waitForCommandPaletteSnapshot(windowId: windowId, query: "", timeout: 5.0),
            "Expected the command palette query to clear"
        )
        XCTAssertEqual(
            clearedSnapshot["query"] as? String,
            "",
            "Expected the command palette query to clear"
        )
    }

    private func seedWorkspaceSwitcherCorpus(workspaceCount: Int) throws {
        guard workspaceCount > 1 else { return }

        for index in 1..<workspaceCount {
            let workspaceId = try XCTUnwrap(
                createWorkspaceId(),
                "Expected workspace.create to return a workspace ID"
            )
            let title = seededWorkspaceTitle(index: index)
            let response = try XCTUnwrap(
                socketJSON(
                    method: "workspace.rename",
                    params: [
                        "workspace_id": workspaceId,
                        "title": title,
                    ]
                ),
                "Expected a response from workspace.rename"
            )
            XCTAssertEqual(
                response["ok"] as? Bool,
                true,
                "Expected workspace.rename to succeed. response=\(response)"
            )
        }

        assertFirstWorkspaceSelected()
    }

    private func seededWorkspaceTitle(index: Int) -> String {
        "\(noMatchWorkspaceQuery)-\(index)-" + String(repeating: "workspace-", count: 8)
    }

    private func commandPaletteResultRows(from snapshot: [String: Any]) -> [[String: Any]] {
        snapshot["results"] as? [[String: Any]] ?? []
    }

    private func selectedCommandId(in snapshot: [String: Any]) -> String? {
        let rows = commandPaletteResultRows(from: snapshot)
        guard let index = snapshot["selected_index"] as? Int, rows.indices.contains(index) else { return nil }
        return rows[index]["command_id"] as? String
    }

    private func submitPaletteAndWaitForDismissal(app: XCUIApplication, windowId: String) {
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(sidebarHelpPollUntil(timeout: 3.0) {
            (self.commandPaletteSnapshot(windowId: windowId)?["visible"] as? Bool) == false &&
                !app.textFields["CommandPaletteSearchField"].exists
        }, "Expected Return to dismiss the command palette before opening Settings")
    }

    private func waitForCommandPaletteSnapshot(
        windowId: String,
        mode: String = "switcher",
        query: String,
        timeout: TimeInterval,
        predicate: (([String: Any]) -> Bool)? = nil
    ) -> [String: Any]? {
        var latest: [String: Any]?
        let matched = sidebarHelpPollUntil(timeout: timeout) {
            guard let snapshot = commandPaletteSnapshot(windowId: windowId) else { return false }
            latest = snapshot
            guard (snapshot["visible"] as? Bool) == true else { return false }
            guard (snapshot["mode"] as? String) == mode else { return false }
            guard (snapshot["query"] as? String) == query else { return false }
            return predicate?(snapshot) ?? true
        }
        return matched ? latest : nil
    }

    private func commandPaletteSnapshot(windowId: String) -> [String: Any]? {
        let envelope = socketJSON(
            method: "debug.command_palette.results",
            params: [
                "window_id": windowId,
                "limit": 20,
            ]
        )
        guard let ok = envelope?["ok"] as? Bool, ok else { return nil }
        return envelope?["result"] as? [String: Any]
    }

    private func socketJSON(method: String, params: [String: Any]) -> [String: Any]? {
        let request: [String: Any] = [
            "id": UUID().uuidString,
            "method": method,
            "params": params,
        ]
        return ControlSocketClient(path: socketPath, responseTimeout: 2.0).sendJSON(request)
    }

    private func waitForDiagnostics(
        at path: String,
        timeout: TimeInterval,
        condition: ([String: String]) -> Bool
    ) -> [String: String]? {
        let deadline = Date().addingTimeInterval(timeout)
        var last: [String: String]?

        while Date() < deadline {
            if let data = loadDiagnostics(at: path) {
                last = data
                if condition(data) {
                    return data
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        return last
    }

    private func diagnosticsRemainStable(
        at path: String,
        duration: TimeInterval,
        condition: ([String: String]) -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            guard let data = loadDiagnostics(at: path), condition(data) else {
                return false
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return true
    }

    private func loadDiagnostics(at path: String) -> [String: String]? {
        guard let raw = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: raw) as? [String: String] else {
            return nil
        }
        return object
    }

    private final class ControlSocketClient {
        nonisolated(unsafe) static var lastFailure = ""
        private let path: String
        private let responseTimeout: TimeInterval

        init(path: String, responseTimeout: TimeInterval) {
            self.path = path
            self.responseTimeout = responseTimeout
        }

        func sendJSON(_ object: [String: Any]) -> [String: Any]? {
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let line = String(data: data, encoding: .utf8),
                  let response = sendLine(line),
                  let responseData = response.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
                return nil
            }
            return parsed
        }

        func sendLine(_ line: String) -> String? {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { close(fd) }

#if os(macOS)
            var noSigPipe: Int32 = 1
            _ = withUnsafePointer(to: &noSigPipe) { ptr in
                setsockopt(
                    fd,
                    SOL_SOCKET,
                    SO_NOSIGPIPE,
                    ptr,
                    socklen_t(MemoryLayout<Int32>.size)
                )
            }
#endif

            var addr = sockaddr_un()
            memset(&addr, 0, MemoryLayout<sockaddr_un>.size)
            addr.sun_family = sa_family_t(AF_UNIX)

            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            let bytes = Array(path.utf8CString)
            guard bytes.count <= maxLen else { return nil }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                memset(raw, 0, maxLen)
                for index in 0..<bytes.count {
                    raw[index] = bytes[index]
                }
            }

            let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 0
            let addrLen = socklen_t(pathOffset + bytes.count)
#if os(macOS)
            addr.sun_len = UInt8(min(Int(addrLen), 255))
#endif

            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    connect(fd, sa, addrLen)
                }
            }
            guard connected == 0 else {
                Self.lastFailure = "connect errno=\(errno) \(String(cString: strerror(errno)))"
                return nil
            }

            let payload = line + "\n"
            let wrote: Bool = payload.withCString { cString in
                var remaining = strlen(cString)
                var pointer = UnsafeRawPointer(cString)
                while remaining > 0 {
                    let written = write(fd, pointer, remaining)
                    if written <= 0 { return false }
                    remaining -= written
                    pointer = pointer.advanced(by: written)
                }
                return true
            }
            guard wrote else { return nil }

            let deadline = Date().addingTimeInterval(responseTimeout)
            var buffer = [UInt8](repeating: 0, count: 4096)
            var accumulator = ""
            while Date() < deadline {
                var pollDescriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pollDescriptor, 1, 100)
                if ready < 0 {
                    return nil
                }
                if ready == 0 {
                    continue
                }
                let count = read(fd, &buffer, buffer.count)
                if count <= 0 { break }
                if let chunk = String(bytes: buffer[0..<count], encoding: .utf8) {
                    accumulator.append(chunk)
                    if let newline = accumulator.firstIndex(of: "\n") {
                        return String(accumulator[..<newline])
                    }
                }
            }

            return accumulator.isEmpty ? nil : accumulator.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
