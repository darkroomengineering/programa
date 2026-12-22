import XCTest
import Foundation
import AppKit
import CoreGraphics

final class BonsplitTabDragUITests: XCTestCase {
    private let launchTimeout: TimeInterval = 20.0
    private let setupTimeout: TimeInterval = 25.0

    override func setUp() {
        super.setUp()
        continueAfterFailure = false

        let cleanup = XCUIApplication()
        cleanup.terminate()
        _ = cleanup.wait(for: .notRunning, timeout: 10.0)
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))
    }

    func testMinimalModeKeepsTabReorderWorking() {
        let (app, dataPath) = launchConfiguredApp()

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for minimal-mode Bonsplit tab drag UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let alphaTitle = ready["alphaTitle"] ?? "UITest Alpha"
        let betaTitle = ready["betaTitle"] ?? "UITest Beta"
        let window = app.windows.element(boundBy: 0)
        let alphaTab = app.buttons[alphaTitle]
        let betaTab = app.buttons[betaTitle]
        let dropIndicator = app.descendants(matching: .any).matching(identifier: "paneTabBar.dropIndicator").firstMatch
        let initialOrder = "\(alphaTitle)|\(betaTitle)"
        let reorderedOrder = "\(betaTitle)|\(alphaTitle)"

        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")
        XCTAssertTrue(alphaTab.waitForExistence(timeout: 5.0), "Expected alpha tab to exist")
        XCTAssertTrue(betaTab.waitForExistence(timeout: 5.0), "Expected beta tab to exist")
        XCTAssertTrue(
            waitForJSONKey("trackedPaneTabTitles", equals: initialOrder, atPath: dataPath, timeout: 5.0) != nil,
            "Expected initial tracked tab order to be \(initialOrder). data=\(loadJSON(atPath: dataPath) ?? [:])"
        )
        XCTAssertLessThan(alphaTab.frame.minX, betaTab.frame.minX, "Expected beta tab to start to the right of alpha")
        let windowFrameBeforeDrag = window.frame

        // Resolve both points in Quartz space before pressing. AppKit mouse locations
        // use a different Y axis and the virtual desktop need not start at zero.
        let desktopBounds = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        XCTAssertFalse(desktopBounds.isNull, "Expected at least one screen when converting raw mouse coordinates")
        let center = CGVector(dx: 0.5, dy: 0.5)
        alphaTab.coordinate(withNormalizedOffset: center).withOffset(CGVector(dx: -14, dy: 0)).hover()
        guard let destination = CGEvent(source: nil)?.location else {
            return XCTFail("Expected the Alpha drop position")
        }
        betaTab.coordinate(withNormalizedOffset: center).hover()
        guard let start = CGEvent(source: nil)?.location else {
            return XCTFail("Expected the Beta drag position")
        }
        XCTAssertGreaterThan(start.x, destination.x)
        guard let dragSession = beginMouseDrag(
            from: start,
            holdDuration: 0.20
        ) else {
            XCTFail("Expected raw mouse drag session to start")
            return
        }
        continueMouseDrag(
            dragSession,
            to: destination,
            steps: 28,
            dragDuration: 0.45
        )
        let dropIndicatorShown = waitForCondition(timeout: 2.0) { dropIndicator.exists }
        // A screen capture needs no accessibility snapshot, which a drag in progress can block.
        attach(XCUIScreen.main.screenshot(), named: "tab-drag-drop-indicator")
        XCTAssertTrue(
            dropIndicatorShown,
            "Expected dragging beta onto alpha to reveal the Bonsplit drop indicator."
        )
        endMouseDrag(dragSession, at: destination)
        attach(window.screenshot(), named: "tab-drag-after-drop")

        XCTAssertTrue(
            waitForJSONKey("trackedPaneTabTitles", equals: reorderedOrder, atPath: dataPath, timeout: 5.0) != nil,
            "Expected tracked tab order to become \(reorderedOrder). data=\(loadJSON(atPath: dataPath) ?? [:])"
        )
        XCTAssertTrue(
            waitForCondition(timeout: 5.0) { betaTab.frame.minX < alphaTab.frame.minX },
            "Expected dragging beta onto alpha to reorder tab frames. alpha=\(alphaTab.frame) beta=\(betaTab.frame)"
        )
        XCTAssertEqual(window.frame.origin.x, windowFrameBeforeDrag.origin.x, accuracy: 2.0, "Expected tab drag not to move the window horizontally")
        XCTAssertEqual(window.frame.origin.y, windowFrameBeforeDrag.origin.y, accuracy: 2.0, "Expected tab drag not to move the window vertically")
    }

    /// The pointer stays over Beta between the drags, so the app gets no new hover event
    /// that would tell it to hold the window still for the next one.
    func testMinimalModeKeepsWindowStillWhenSameTabIsDraggedAgain() throws {
        let (app, dataPath) = launchConfiguredApp()
        XCTAssertTrue(ensureForegroundAfterLaunch(app, timeout: launchTimeout))
        let ready = try XCTUnwrap(waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout))
        XCTAssertTrue((ready["setupError"] ?? "").isEmpty, "Setup failed: \(ready)")
        let alphaTitle = ready["alphaTitle"] ?? "UITest Alpha"
        let betaTitle = ready["betaTitle"] ?? "UITest Beta"
        let window = app.windows.firstMatch
        let alpha = app.buttons[alphaTitle]
        let beta = app.buttons[betaTitle]
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertTrue(alpha.waitForExistence(timeout: 5))
        XCTAssertTrue(beta.waitForExistence(timeout: 5))
        let initialOrder = "\(alphaTitle)|\(betaTitle)"
        let reorderedOrder = "\(betaTitle)|\(alphaTitle)"
        XCTAssertNotNil(waitForJSONKey("trackedPaneTabTitles", equals: initialOrder, atPath: dataPath, timeout: 5))
        XCTAssertGreaterThan(beta.frame.width, 80, "Expected room to drag inside the Beta pill")
        let before = window.frame

        let center = CGVector(dx: 0.5, dy: 0.5)
        alpha.coordinate(withNormalizedOffset: center).withOffset(CGVector(dx: -14, dy: 0)).hover()
        let alphaDrop = try XCTUnwrap(CGEvent(source: nil)?.location)
        beta.coordinate(withNormalizedOffset: center).hover()
        let start = try XCTUnwrap(CGEvent(source: nil)?.location)
        XCTAssertGreaterThan(start.x, alphaDrop.x)

        // Dropped where it began: the order stays and the pointer never leaves the pill.
        let nudged = CGPoint(x: start.x + 14, y: start.y)
        let inPlace = try XCTUnwrap(beginMouseDrag(from: start, holdDuration: 0.20))
        continueMouseDrag(inPlace, to: nudged, steps: 14, dragDuration: 0.30)
        endMouseDrag(inPlace, at: nudged)
        // A refused drop slides back to the pill before its drag session ends.
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        assertOrigin(of: window, matches: before, after: "the drag inside the pill")
        XCTAssertEqual(loadJSON(atPath: dataPath)?["trackedPaneTabTitles"], initialOrder)

        let reorder = try XCTUnwrap(beginMouseDrag(from: nudged, holdDuration: 0.20))
        continueMouseDrag(reorder, to: alphaDrop, steps: 28, dragDuration: 0.45)
        endMouseDrag(reorder, at: alphaDrop)
        XCTAssertNotNil(
            waitForJSONKey("trackedPaneTabTitles", equals: reorderedOrder, atPath: dataPath, timeout: 5),
            "Expected the second drag to reorder the tabs. data=\(loadJSON(atPath: dataPath) ?? [:])"
        )
        XCTAssertTrue(waitForCondition(timeout: 5) { beta.frame.minX < alpha.frame.minX })
        assertOrigin(of: window, matches: before, after: "the second drag")

        // The drop moved Beta under the resting pointer. Drag it back from there.
        let pastAlpha = CGPoint(x: start.x + 30, y: start.y)
        let dragBack = try XCTUnwrap(beginMouseDrag(from: alphaDrop, holdDuration: 0.20))
        continueMouseDrag(dragBack, to: pastAlpha, steps: 28, dragDuration: 0.45)
        endMouseDrag(dragBack, at: pastAlpha)
        XCTAssertNotNil(
            waitForJSONKey("trackedPaneTabTitles", equals: initialOrder, atPath: dataPath, timeout: 5),
            "Expected the third drag to restore the order. data=\(loadJSON(atPath: dataPath) ?? [:])"
        )
        assertOrigin(of: window, matches: before, after: "the third drag")
    }

    func testStandardModeEmptyTopTabBarDragsWindowWithoutChangingTabs() throws {
        let (app, dataPath) = launchConfiguredApp(presentationMode: .standard)
        XCTAssertTrue(ensureForegroundAfterLaunch(app, timeout: launchTimeout))
        let ready = try XCTUnwrap(waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout))
        XCTAssertTrue((ready["setupError"] ?? "").isEmpty, "Setup failed: \(ready)")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        let alphaTitle = ready["alphaTitle"] ?? "UITest Alpha"
        let betaTitle = ready["betaTitle"] ?? "UITest Beta"
        let beta = app.buttons[betaTitle]
        XCTAssertTrue(beta.waitForExistence(timeout: 5))
        let order = "\(alphaTitle)|\(betaTitle)"
        XCTAssertNotNil(waitForJSONKey("trackedPaneTabTitles", equals: order, atPath: dataPath, timeout: 5))

        let before = window.frame
        // Stay beyond the last tab and its plus button, before the trailing controls.
        let x = min(before.maxX - 180, beta.frame.maxX + 90)
        XCTAssertGreaterThan(x, beta.frame.maxX + 44, "Expected empty tab-strip space")
        let start = window.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: x - before.minX, dy: beta.frame.midY - before.minY)
        )
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 40, dy: 35)))

        XCTAssertTrue(waitForCondition(timeout: 5) {
            hypot(window.frame.minX - before.minX, window.frame.minY - before.minY) >= 20
        }, "Empty top tab-strip drag should move the window. before=\(before), after=\(window.frame)")
        XCTAssertEqual(window.frame.width, before.width, accuracy: 2)
        XCTAssertEqual(window.frame.height, before.height, accuracy: 2)
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertEqual(loadJSON(atPath: dataPath)?["trackedPaneTabTitles"], order)
        XCTAssertEqual(loadJSON(atPath: dataPath)?["trackedPaneTabCount"], "2")
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// The pointer rests where the tab drag ended, off the pill, so the press that follows
    /// must find the window movable again.
    func testStandardModeWindowDragsAgainAfterTabDragEndsOffThePill() throws {
        let (app, dataPath) = launchConfiguredApp(presentationMode: .standard)
        XCTAssertTrue(ensureForegroundAfterLaunch(app, timeout: launchTimeout))
        let ready = try XCTUnwrap(waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout))
        XCTAssertTrue((ready["setupError"] ?? "").isEmpty, "Setup failed: \(ready)")
        let window = app.windows.firstMatch
        let beta = app.buttons[ready["betaTitle"] ?? "UITest Beta"]
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertTrue(beta.waitForExistence(timeout: 5))
        let before = window.frame

        // Stay beyond the last tab and its plus button, before the trailing controls.
        let x = min(before.maxX - 180, beta.frame.maxX + 90)
        XCTAssertGreaterThan(x, beta.frame.maxX + 44, "Expected empty tab-strip space")
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: x - before.minX, dy: beta.frame.midY - before.minY))
            .hover()
        let emptyStrip = try XCTUnwrap(CGEvent(source: nil)?.location)
        beta.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        let start = try XCTUnwrap(CGEvent(source: nil)?.location)

        let tabDrag = try XCTUnwrap(beginMouseDrag(from: start, holdDuration: 0.20))
        continueMouseDrag(tabDrag, to: emptyStrip, steps: 28, dragDuration: 0.45)
        endMouseDrag(tabDrag, at: emptyStrip)
        // A refused drop slides back to the pill before its drag session ends.
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        assertOrigin(of: window, matches: before, after: "the tab drag")

        let windowDrag = try XCTUnwrap(beginMouseDrag(from: emptyStrip, holdDuration: 0.20))
        let end = CGPoint(x: emptyStrip.x + 40, y: emptyStrip.y + 35)
        continueMouseDrag(windowDrag, to: end, steps: 28, dragDuration: 0.45)
        endMouseDrag(windowDrag, at: end)
        XCTAssertTrue(waitForCondition(timeout: 5) {
            hypot(window.frame.minX - before.minX, window.frame.minY - before.minY) >= 20
        }, "Empty tab-strip space should move the window after a tab drag. before=\(before), after=\(window.frame)")
    }

    func testMinimalModePlacesPaneTabBarAtTopEdge() {
        let (app, dataPath) = launchConfiguredApp()

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for minimal-mode top-gap UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")

        let alphaTitle = ready["alphaTitle"] ?? "UITest Alpha"
        let alphaTab = app.buttons[alphaTitle]
        XCTAssertTrue(alphaTab.waitForExistence(timeout: 5.0), "Expected alpha tab to exist")

        let gapIfOriginIsBottomLeft = abs(window.frame.maxY - alphaTab.frame.maxY)
        let gapIfOriginIsTopLeft = abs(alphaTab.frame.minY - window.frame.minY)
        let topGap = min(gapIfOriginIsBottomLeft, gapIfOriginIsTopLeft)
        XCTAssertLessThanOrEqual(
            topGap,
            8,
            "Expected the selected pane tab to reach the top edge in minimal mode. window=\(window.frame) alphaTab=\(alphaTab.frame) gap.bottomLeft=\(gapIfOriginIsBottomLeft) gap.topLeft=\(gapIfOriginIsTopLeft)"
        )
    }

    func testMinimalModeKeepsSidebarRowsBelowTrafficLights() {
        let (app, dataPath) = launchConfiguredApp()

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for minimal-mode sidebar inset UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")

        let workspaceId = ready["workspaceId"] ?? ""
        let workspaceRowIdentifier = "sidebarWorkspace.\(workspaceId)"
        let workspaceRow = app.descendants(matching: .any).matching(identifier: workspaceRowIdentifier).firstMatch
        XCTAssertTrue(workspaceRow.waitForExistence(timeout: 5.0), "Expected workspace row to exist")

        let toolbar = window.toolbars.firstMatch
        XCTAssertTrue(toolbar.waitForExistence(timeout: 5.0), "Expected the main window toolbar to exist")
        // Setup resizes the window just before it reports ready, and the sidebar measures its
        // top inset on a later main-queue turn, so the row moves once after ready.
        var toolbarHeight: CGFloat = 0
        var topInset: CGFloat = 0
        _ = waitForCondition(timeout: 5.0) {
            toolbarHeight = toolbar.frame.maxY - window.frame.minY
            topInset = distanceToTopEdge(of: workspaceRow, in: window)
            return toolbarHeight > 0 && abs(topInset - (toolbarHeight + 8)) <= 4
        }
        XCTAssertGreaterThan(toolbarHeight, 0, "Expected the toolbar to have a measurable height")
        XCTAssertEqual(
            topInset,
            toolbarHeight + 8,
            accuracy: 4,
            "Expected minimal mode to keep the first sidebar row below the toolbar that holds the traffic lights. window=\(window.frame) workspaceRow=\(workspaceRow.frame) topInset=\(topInset) toolbarHeight=\(toolbarHeight)"
        )
    }

    func testStandardModeShowsWorkspaceControlsInToolbarOverSidebar() {
        let (app, dataPath) = launchConfiguredApp(presentationMode: .standard)

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for standard-mode sidebar control placement UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")

        let sidebar = app.descendants(matching: .any).matching(identifier: "Sidebar").firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5.0), "Expected sidebar to exist")

        let controls = toolbarControls(in: app)
        XCTAssertTrue(
            waitForCondition(timeout: 5.0) { controls.allSatisfy { $0.exists && $0.isHittable } },
            "Expected standard mode to show the workspace controls in the toolbar. \(describe(controls))"
        )
        assertControlsSitOverSidebar(controls, sidebar: sidebar)
    }

    func testMinimalModeKeepsSidebarControlsVisibleInToolbarOverSidebar() {
        let (app, dataPath) = launchConfiguredApp()

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for minimal-mode sidebar hover UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")

        let sidebar = app.descendants(matching: .any).matching(identifier: "Sidebar").firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5.0), "Expected sidebar to exist")

        let controls = toolbarControls(in: app)

        let alphaTitle = ready["alphaTitle"] ?? "UITest Alpha"
        let alphaTab = app.buttons[alphaTitle]
        XCTAssertTrue(alphaTab.waitForExistence(timeout: 5.0), "Expected alpha tab to exist")

        let paneLeadingGap = alphaTab.frame.minX - sidebar.frame.maxX
        XCTAssertLessThan(
            paneLeadingGap,
            28,
            "Expected visible-sidebar minimal mode to keep pane tabs tight to the sidebar edge while the traffic lights sit over the sidebar. window=\(window.frame) sidebar=\(sidebar.frame) alphaTab=\(alphaTab.frame) paneLeadingGap=\(paneLeadingGap)"
        )

        XCTAssertTrue(
            waitForCondition(timeout: 5.0) { controls.allSatisfy { $0.exists && $0.isHittable } },
            "Expected minimal-mode sidebar controls to stay in the toolbar without hovering. \(describe(controls))"
        )
        assertControlsSitOverSidebar(controls, sidebar: sidebar)

        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).hover()
        XCTAssertTrue(
            waitForCondition(timeout: 2.0) { controls.allSatisfy { $0.exists && $0.isHittable } },
            "Expected minimal-mode sidebar controls to stay visible while the pointer is over the pane. \(describe(controls))"
        )
    }

    func testMinimalModeCollapsedSidebarShowsControlsAfterTrafficLights() {
        let (app, dataPath) = launchConfiguredApp(startWithHiddenSidebar: true)

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for collapsed-sidebar minimal-mode controls UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        XCTAssertEqual(ready["sidebarVisible"], "0", "Expected hidden-sidebar UI test setup to collapse the sidebar. data=\(ready)")

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")

        let alphaTitle = ready["alphaTitle"] ?? "UITest Alpha"
        let alphaTab = app.buttons[alphaTitle]
        XCTAssertTrue(alphaTab.waitForExistence(timeout: 5.0), "Expected alpha tab to exist")

        let toggleSidebarButton = app.descendants(matching: .any).matching(identifier: "titlebarControl.toggleSidebar").firstMatch
        let notificationsButton = app.descendants(matching: .any).matching(identifier: "titlebarControl.showNotifications").firstMatch
        let newWorkspaceButton = app.descendants(matching: .any).matching(identifier: "titlebarControl.newTab").firstMatch

        hover(in: window, at: CGPoint(x: window.frame.maxX - 48, y: window.frame.minY + 18))
        let controls = [notificationsButton, newWorkspaceButton, toggleSidebarButton]
        XCTAssertTrue(
            waitForCondition(timeout: 4.0) { controls.allSatisfy { $0.exists && $0.isHittable } },
            "Expected collapsed-sidebar minimal mode to show the titlebar controls. \(describe(controls))"
        )

        // Apple HIG leading order: sidebar toggle first (fixed after traffic lights), then bell and "+".
        XCTAssertLessThan(toggleSidebarButton.frame.minX, notificationsButton.frame.minX, describe(controls))
        XCTAssertLessThan(notificationsButton.frame.minX, newWorkspaceButton.frame.minX, describe(controls))
        XCTAssertGreaterThan(
            alphaTab.frame.minX,
            newWorkspaceButton.frame.maxX,
            "Expected the first pane's tabs to start after the titlebar controls. alphaTab=\(alphaTab.frame) \(describe(controls))"
        )
    }

    func testMinimalModeSidebarControlsRemainVisibleWhileNotificationsPopoverIsShown() {
        let (app, dataPath) = launchConfiguredApp()

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for minimal-mode notifications-popover pinning UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")

        let controls = toolbarControls(in: app)
        XCTAssertTrue(
            waitForCondition(timeout: 5.0) { controls.allSatisfy { $0.exists && $0.isHittable } },
            "Expected minimal-mode sidebar controls to start visible. \(describe(controls))"
        )

        app.typeKey("i", modifierFlags: [.command])
        XCTAssertTrue(
            app.buttons["notificationsPopover.jumpToLatest"].waitForExistence(timeout: 6.0)
                || app.staticTexts["No notifications yet"].waitForExistence(timeout: 6.0),
            "Expected notifications popover to open."
        )

        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).hover()
        XCTAssertTrue(
            waitForCondition(timeout: 2.0) { controls.allSatisfy { $0.exists && $0.isHittable } },
            "Expected minimal-mode sidebar controls to remain visible while the notifications popover is open. \(describe(controls))"
        )
    }

    func testMinimalModeCollapsedSidebarKeepsPaneTabBarControlsVisible() {
        let (app, dataPath) = launchConfiguredApp(startWithHiddenSidebar: true)

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for collapsed-sidebar minimal-mode Bonsplit controls hover UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")
        let alphaTitle = ready["alphaTitle"] ?? "UITest Alpha"
        let betaTitle = ready["betaTitle"] ?? "UITest Beta"
        let alphaTab = app.buttons[alphaTitle]
        XCTAssertTrue(alphaTab.waitForExistence(timeout: 5.0), "Expected alpha tab to exist")
        let betaTab = app.buttons[betaTitle]
        XCTAssertTrue(betaTab.waitForExistence(timeout: 5.0), "Expected beta tab to exist")

        // Each pane header carries its own split, zoom and close controls at the
        // strip's trailing edge; they are always visible and do not depend on hover.
        let splitRightButton = app.buttons["Split Right"].firstMatch
        XCTAssertTrue(
            waitForCondition(timeout: 5.0) { splitRightButton.exists && splitRightButton.isHittable },
            "Expected the pane tab bar controls to be visible in collapsed-sidebar minimal mode. window=\(window.frame) alphaTab=\(alphaTab.frame) betaTab=\(betaTab.frame) button=\(splitRightButton.debugDescription)"
        )

        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).hover()
        XCTAssertTrue(
            waitForCondition(timeout: 2.0) { splitRightButton.exists && splitRightButton.isHittable },
            "Expected pane tab bar controls to stay visible away from the pane tab bar. button=\(splitRightButton.debugDescription)"
        )
    }

    func testSplitPanesWithOneTabEachKeepTheirTabBars() {
        let (app, dataPath) = launchConfiguredApp(splitPanes: true)

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for split-pane tab bar UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }

        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")

        // Each pane holds a single tab. Its tab bar still has to show, since that bar
        // carries the close and new-tab controls that undo the split. `isHittable` is
        // not usable here: XCUI cannot hit-test through the macOS 26 glass tab pills.
        let alphaTab = app.buttons[ready["alphaTitle"] ?? "UITest Alpha"]
        let betaTab = app.buttons[ready["betaTitle"] ?? "UITest Beta"]
        XCTAssertTrue(
            waitForCondition(timeout: 5.0) { alphaTab.exists && window.frame.contains(alphaTab.frame) },
            "Expected the left pane's tab bar to show its only tab. window=\(window.frame) alpha=\(alphaTab.debugDescription)"
        )
        XCTAssertTrue(
            waitForCondition(timeout: 5.0) { betaTab.exists && window.frame.contains(betaTab.frame) },
            "Expected the right pane's tab bar to show its only tab. window=\(window.frame) beta=\(betaTab.debugDescription)"
        )
        XCTAssertLessThan(alphaTab.frame.midX, betaTab.frame.midX, "Expected alpha and beta in side-by-side panes")
    }

    func testSingleTabFloatingNewTabButtonOpensATab() {
        let (app, dataPath) = launchConfiguredApp(singleTab: true)

        XCTAssertTrue(
            ensureForegroundAfterLaunch(app, timeout: launchTimeout),
            "Expected app to launch for floating new-tab button UI test. state=\(app.state.rawValue)"
        )
        XCTAssertTrue(waitForAnyJSON(atPath: dataPath, timeout: setupTimeout), "Expected tab-drag setup data at \(dataPath)")
        guard let ready = waitForJSONKey("ready", equals: "1", atPath: dataPath, timeout: setupTimeout) else {
            XCTFail("Timed out waiting for ready=1. data=\(loadJSON(atPath: dataPath) ?? [:])")
            return
        }
        if let setupError = ready["setupError"], !setupError.isEmpty {
            XCTFail("Setup failed: \(setupError)")
            return
        }

        let window = app.windows.element(boundBy: 0)
        XCTAssertTrue(window.waitForExistence(timeout: 5.0), "Expected main window to exist")

        // A single tab hides its tab bar, so the strip left in its place carries the "+".
        let alphaTab = app.buttons[ready["alphaTitle"] ?? "UITest Alpha"]
        let newTabButton = app.descendants(matching: .any).matching(identifier: "paneFloatingNewTabButton").firstMatch
        XCTAssertTrue(newTabButton.waitForExistence(timeout: 5.0), "Expected the floating new-tab button with a single tab")
        XCTAssertFalse(alphaTab.exists, "Expected the single tab's tab bar to be hidden")

        newTabButton.click()

        XCTAssertTrue(
            waitForCondition(timeout: 5.0) { alphaTab.exists && !newTabButton.exists },
            "Expected the click to open a second tab and bring the tab bar back. alpha=\(alphaTab.debugDescription)"
        )
    }

    private enum WorkspacePresentationMode: String {
        case standard
        case minimal
    }

    private func launchConfiguredApp(
        startWithHiddenSidebar: Bool = false,
        splitPanes: Bool = false,
        singleTab: Bool = false,
        presentationMode: WorkspacePresentationMode = .minimal
    ) -> (XCUIApplication, String) {
        let app = XCUIApplication()
        let dataPath = "/tmp/programa-ui-test-bonsplit-tab-drag-\(UUID().uuidString).json"
        try? FileManager.default.removeItem(atPath: dataPath)

        app.launchEnvironment["PROGRAMA_UI_TEST_BONSPLIT_TAB_DRAG_SETUP"] = "1"
        app.launchEnvironment["PROGRAMA_UI_TEST_BONSPLIT_TAB_DRAG_PATH"] = dataPath
        if startWithHiddenSidebar {
            app.launchEnvironment["PROGRAMA_UI_TEST_BONSPLIT_START_WITH_HIDDEN_SIDEBAR"] = "1"
        }
        if splitPanes {
            app.launchEnvironment["PROGRAMA_UI_TEST_BONSPLIT_SPLIT_PANES"] = "1"
        }
        if singleTab {
            app.launchEnvironment["PROGRAMA_UI_TEST_BONSPLIT_SINGLE_TAB"] = "1"
        }
        app.launchArguments += ["-workspacePresentationMode", presentationMode.rawValue]
        app.launch()
        app.activate()
        return (app, dataPath)
    }

    /// The toolbar's notifications/new workspace group and sidebar toggle.
    private func toolbarControls(in app: XCUIApplication) -> [XCUIElement] {
        [
            "titlebarControl.toggleSidebar",
            "titlebarControl.showNotifications",
            "titlebarControl.newTab",
        ].map { app.descendants(matching: .any).matching(identifier: $0).firstMatch }
    }

    /// With the sidebar expanded the toolbar tracks the sidebar divider, so the controls sit
    /// in the titlebar strip above the sidebar's trailing side.
    private func assertControlsSitOverSidebar(
        _ controls: [XCUIElement],
        sidebar: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for control in controls {
            XCTAssertTrue(
                control.frame.minX >= sidebar.frame.minX - 1 && control.frame.maxX <= sidebar.frame.maxX + 1,
                "Expected \(control.identifier) over the sidebar. sidebar=\(sidebar.frame) control=\(control.frame)",
                file: file,
                line: line
            )
        }
    }

    /// Reading `isHittable` or `frame` of a missing element fails the test with a snapshot error
    /// that hides the real assertion, so a missing control is reported with the toolbar tree.
    private func describe(_ controls: [XCUIElement]) -> String {
        var missing = false
        let summary = controls
            .map { control -> String in
                guard control.exists else {
                    missing = true
                    return "\(control.description) exists=false"
                }
                return "\(control.identifier) hittable=\(control.isHittable) frame=\(control.frame)"
            }
            .joined(separator: "; ")
        let toolbar = XCUIApplication().windows.firstMatch.toolbars.firstMatch
        guard missing, toolbar.exists else { return summary }
        return summary + "\ntoolbar=\(toolbar.debugDescription)"
    }

    private func ensureForegroundAfterLaunch(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        if app.wait(for: .runningForeground, timeout: timeout) {
            return true
        }
        if app.state == .runningBackground {
            app.activate()
            return app.wait(for: .runningForeground, timeout: 6.0)
        }
        return false
    }

    private func waitForAnyJSON(atPath path: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if loadJSON(atPath: path) != nil { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return loadJSON(atPath: path) != nil
    }

    private func waitForJSONKey(_ key: String, equals expected: String, atPath path: String, timeout: TimeInterval) -> [String: String]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = loadJSON(atPath: path), data[key] == expected {
                return data
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        if let data = loadJSON(atPath: path), data[key] == expected {
            return data
        }
        return nil
    }

    private func loadJSON(atPath path: String) -> [String: String]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return nil
        }
        return object
    }

    private func waitForCondition(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    private func hover(in window: XCUIElement, at point: CGPoint) {
        let origin = window.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(
            CGVector(
                dx: point.x - window.frame.minX,
                dy: point.y - window.frame.minY
            )
        ).hover()
    }

    private func distanceToTopEdge(of element: XCUIElement, in window: XCUIElement) -> CGFloat {
        let gapIfOriginIsBottomLeft = abs(window.frame.maxY - element.frame.maxY)
        let gapIfOriginIsTopLeft = abs(element.frame.minY - window.frame.minY)
        return min(gapIfOriginIsBottomLeft, gapIfOriginIsTopLeft)
    }

    private func assertOrigin(
        of window: XCUIElement,
        matches before: CGRect,
        after step: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let frame = window.frame
        XCTAssertEqual(frame.minX, before.minX, accuracy: 2, "Window moved horizontally after \(step)", file: file, line: line)
        XCTAssertEqual(frame.minY, before.minY, accuracy: 2, "Window moved vertically after \(step)", file: file, line: line)
    }

    private func attach(_ screenshot: XCUIScreenshot, named name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private struct RawMouseDragSession {
        let mouse: UITestMouseDriver
    }

    private func beginMouseDrag(
        from start: CGPoint,
        holdDuration: TimeInterval = 0.15
    ) -> RawMouseDragSession? {
        guard let mouse = UITestMouseDriver.make() else { return nil }
        mouse.press(at: start)
        addTeardownBlock { mouse.releaseIfPressed() }
        RunLoop.current.run(until: Date().addingTimeInterval(holdDuration))
        return RawMouseDragSession(mouse: mouse)
    }

    private func continueMouseDrag(
        _ session: RawMouseDragSession,
        to end: CGPoint,
        steps: Int = 20,
        dragDuration: TimeInterval = 0.30
    ) {
        session.mouse.move(to: end, steps: steps, duration: dragDuration)
    }

    private func endMouseDrag(
        _ session: RawMouseDragSession,
        at end: CGPoint
    ) {
        session.mouse.release(at: end)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }

}
