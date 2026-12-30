import XCTest
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import ObjectiveC.runtime
import Bonsplit
import UserNotifications

private final class SidebarTestClipView: NSClipView {
    var flippedForTest = false
    override var isFlipped: Bool { flippedForTest }
}

@MainActor
final class SidebarScrolledViewportTests: XCTestCase {
    func testAutoscrollEdgesAreRelativeToScrolledClipBounds() {
        let controller = SidebarDragAutoScrollController()
        for flipped in [false, true] {
            let clip = SidebarTestClipView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
            clip.flippedForTest = flipped
            for distance in [CGFloat(5), CGFloat(295), CGFloat(150)] {
                clip.bounds = NSRect(x: 0, y: 0, width: 200, height: 300)
                let zero = controller.planForMousePoint(CGPoint(x: 100, y: distance), in: clip)
                clip.bounds = NSRect(x: 0, y: 400, width: 200, height: 300)
                let scrolled = controller.planForMousePoint(CGPoint(x: 100, y: 400 + distance), in: clip)
                XCTAssertEqual(scrolled, zero, "Scrolling must preserve edge direction and speed")
                if distance == 150 { XCTAssertNil(scrolled) }
                else { XCTAssertEqual(scrolled?.direction, (distance == 5) == flipped ? .up : .down) }
            }
        }
    }
}

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

private struct ShortcutHintSizingTestLabel: View {
    let label: String

    var body: some View {
        Text(label)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
    }
}

@MainActor
final class WindowGlassEffectTests: XCTestCase {
    func testBackdropInstallsBelowContentViewAndRemovesCleanly() throws {
        _ = NSApplication.shared

        let originalContentView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let window = NSWindow(
            contentRect: originalContentView.bounds,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = originalContentView

        // Track exactly what apply() adds — the theme frame carries its own
        // system furniture (titlebar material) that a type check would match.
        let themeFrame = try XCTUnwrap(originalContentView.superview)
        let preexisting = Set(themeFrame.subviews.map(ObjectIdentifier.init))

        WindowGlassEffect.apply(to: window, tintColor: .systemBlue)

        // Inverted layout: the contentView is never replaced; the backdrop is a
        // theme-frame sibling BELOW it.
        XCTAssertTrue(window.contentView === originalContentView)
        let added = themeFrame.subviews.filter { !preexisting.contains(ObjectIdentifier($0)) }
        XCTAssertEqual(added.count, 1)
        let backdrop = try XCTUnwrap(added.first)
        XCTAssertTrue(
            WindowGlassEffect.isGlassEffectView(backdrop) || backdrop is NSVisualEffectView
        )
        let backdropIndex = try XCTUnwrap(themeFrame.subviews.firstIndex(of: backdrop))
        let contentIndex = try XCTUnwrap(themeFrame.subviews.firstIndex(of: originalContentView))
        XCTAssertLessThan(backdropIndex, contentIndex)

        WindowGlassEffect.remove(from: window)

        XCTAssertTrue(window.contentView === originalContentView)
        XCTAssertFalse(themeFrame.subviews.contains(where: { $0 === backdrop }))
    }

    func testMainWindowToolbarStaysVisibleThroughFullScreenTransitions() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let toolbar = NSToolbar(identifier: MainWindowToolbar.makeIdentifier())
        window.toolbar = toolbar
        XCTAssertTrue(toolbar.isVisible)

        // Full screen keeps the toolbar: its bell anchors the notifications popover and its
        // toggle shows the sidebar there too.
        for name in [
            NSWindow.willEnterFullScreenNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
        ] {
            NotificationCenter.default.post(name: name, object: window)
            XCTAssertTrue(toolbar.isVisible, "\(name.rawValue) hid the main window toolbar")
        }
    }

    func testNativePaneChromePillsOwnAppKitControlsAboveTerminalPortal() throws {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            _ = NSApplication.shared
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 320))
            let terminalHost = WindowTerminalHostView(frame: root.bounds)
            let anchor = NSView(frame: NSRect(x: 20, y: 270, width: 420, height: 40))
            root.addSubview(anchor)
            root.addSubview(terminalHost, positioned: .above, relativeTo: anchor)
            let window = NSWindow(
                contentRect: root.bounds,
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            defer { window.orderOut(nil) }
            window.contentView = root

            let bridge = WindowPaneChromePortalRegistry.bridge(for: window)
            let paneID = PaneID()
            var accessibilitySelection: TabID?
            var receivedDropIndex: Int?
            let tabs = ["One", "Two"].map { title in
                BonsplitPaneChromeTabDescriptor(
                    id: TabID(), title: title, icon: "terminal", iconImageData: nil,
                    isSelected: title == "One", isPinned: false, isDirty: false,
                    showsNotificationBadge: false, accessibilityValue: "", menuItems: []
                )
            }
            bridge.updatePaneChrome(BonsplitPaneChromeDescriptor(
                paneID: paneID, anchorView: anchor, tabs: tabs, isFocused: true,
                isVisible: true, leadingInset: 0, showsSplitButtons: false,
                onSelect: { accessibilitySelection = $0 }, onClose: { _ in }, onContextAction: { _, _ in },
                dragPasteboardData: { _ in nil }, onDragStateChanged: { _, _ in },
                validatedDropIndex: { (0...tabs.count).contains($0) ? $0 : nil },
                onDropTab: { receivedDropIndex = $0; return true },
                onNewTab: {}, onSplitRight: {}, onSplitDown: {}
            ))
            root.layoutSubtreeIfNeeded()

            let tabFrames = bridge.nativeTabFramesForTesting(in: paneID)
            XCTAssertEqual(tabFrames.count, 2)
            XCTAssertEqual(
                bridge.nativeTabInsertionIndexForTesting(
                    in: paneID,
                    documentX: try XCTUnwrap(tabFrames.first).midX - 1
                ),
                0
            )
            XCTAssertEqual(
                bridge.nativeTabInsertionIndexForTesting(
                    in: paneID,
                    documentX: try XCTUnwrap(tabFrames.last).maxX + 1
                ),
                2
            )
            XCTAssertTrue(bridge.performNativeTabDropForTesting(in: paneID, requestedIndex: 2))
            XCTAssertEqual(receivedDropIndex, 2)
            XCTAssertFalse(bridge.performNativeTabDropForTesting(in: paneID, requestedIndex: 3))

            let glassViews = bridge.nativeGlassViewsForTesting()
            // The two tab pills and the unified trailing pane controls capsule draw glass.
            let pillGlassViews = glassViews.filter { $0.contentView is NSControl }
            XCTAssertEqual(pillGlassViews.count, 2)
            for tab in tabs {
                let control = try XCTUnwrap(pillGlassViews.compactMap { $0.contentView as? NSControl }
                    .first { $0.accessibilityLabel() == tab.title })
                XCTAssertTrue(control.isAccessibilityElement())
                XCTAssertEqual(control.accessibilityRole(), .button)
                XCTAssertEqual(control.isAccessibilitySelected(), tab.isSelected)
                XCTAssertEqual(control.accessibilityValue() as? String, tab.accessibilityValue)
                XCTAssertTrue(control.accessibilityPerformPress())
                XCTAssertEqual(accessibilitySelection, tab.id)
            }
            XCTAssertEqual(glassViews.count, 3)
            XCTAssertTrue(bridge.hostViewForTesting.superview === terminalHost.superview)
            let siblings = terminalHost.superview?.subviews ?? []
            XCTAssertGreaterThan(
                siblings.firstIndex(of: bridge.hostViewForTesting) ?? -1,
                siblings.firstIndex(of: terminalHost) ?? -1
            )
            return
        }
        #endif

        throw XCTSkip("Native Liquid Glass requires the macOS 26 SDK and runtime")
    }

    func testNativePaneTabBarKeepsTitlesReadableAndScrollsSelectedTabIntoView() throws {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            _ = NSApplication.shared
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
            let terminalHost = WindowTerminalHostView(frame: root.bounds)
            let anchor = NSView(frame: NSRect(x: 20, y: 270, width: 360, height: 40))
            root.addSubview(anchor)
            root.addSubview(terminalHost, positioned: .above, relativeTo: anchor)
            let window = NSWindow(
                contentRect: root.bounds,
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            defer { window.orderOut(nil) }
            window.contentView = root

            let bridge = WindowPaneChromePortalRegistry.bridge(for: window)
            let paneID = PaneID()
            let ids = (0..<15).map { _ in TabID() }
            func publish(selected: Int) {
                let tabs = ids.enumerated().map { index, id in
                    BonsplitPaneChromeTabDescriptor(
                        id: id, title: "A long terminal title number \(index)", icon: "terminal",
                        iconImageData: nil, isSelected: index == selected, isPinned: false,
                        isDirty: false, showsNotificationBadge: false, accessibilityValue: "",
                        menuItems: []
                    )
                }
                bridge.updatePaneChrome(BonsplitPaneChromeDescriptor(
                    paneID: paneID, anchorView: anchor, tabs: tabs, isFocused: true,
                    isVisible: true, leadingInset: 0, showsSplitButtons: false,
                    onSelect: { _ in }, onClose: { _ in }, onContextAction: { _, _ in },
                    dragPasteboardData: { _ in nil }, onDragStateChanged: { _, _ in },
                    validatedDropIndex: { (0...tabs.count).contains($0) ? $0 : nil },
                    onDropTab: { _ in true },
                    onNewTab: {}, onSplitRight: {}, onSplitDown: {}
                ))
                root.layoutSubtreeIfNeeded()
            }

            publish(selected: 0)
            let readableMinimumWidth: CGFloat = 78
            let frames = bridge.nativeTabFramesForTesting(in: paneID)
            XCTAssertEqual(frames.count, ids.count)
            for frame in frames {
                XCTAssertGreaterThanOrEqual(frame.width, readableMinimumWidth)
            }
            let visible = bridge.nativeVisibleTabRectForTesting(in: paneID)
            XCTAssertGreaterThan(visible.width, 0)
            XCTAssertGreaterThan(bridge.nativeTabDocumentWidthForTesting(in: paneID), visible.width)
            XCTAssertLessThanOrEqual(try XCTUnwrap(frames.first).minX, visible.minX + 0.5)

            publish(selected: ids.count - 1)
            let scrolledVisible = bridge.nativeVisibleTabRectForTesting(in: paneID)
            let lastFrame = try XCTUnwrap(bridge.nativeTabFramesForTesting(in: paneID).last)
            XCTAssertGreaterThan(scrolledVisible.minX, 0)
            XCTAssertGreaterThanOrEqual(lastFrame.minX, scrolledVisible.minX)
            XCTAssertLessThanOrEqual(lastFrame.maxX, scrolledVisible.maxX)
            return
        }
        #endif

        throw XCTSkip("Native Liquid Glass requires the macOS 26 SDK and runtime")
    }

    /// Every visible pane carries its own header controls, and each acts on its own pane.
    /// A pane whose strip is hidden shows none, rather than lending them to another pane
    /// where they would create tabs in a pane the user is not working in. A pane with one
    /// tab reads as a plain header: its tab draws no glass pill.
    func testEachVisiblePaneOwnsHeaderControlsThatActOnThatPane() throws {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            _ = NSApplication.shared
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
            let terminalHost = WindowTerminalHostView(frame: root.bounds)
            let focusedAnchor = NSView(frame: NSRect(x: 0, y: 270, width: 300, height: 40))
            let otherAnchor = NSView(frame: NSRect(x: 320, y: 270, width: 300, height: 40))
            root.addSubview(focusedAnchor)
            root.addSubview(otherAnchor)
            root.addSubview(terminalHost, positioned: .above, relativeTo: otherAnchor)
            let window = NSWindow(
                contentRect: root.bounds,
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            defer { window.orderOut(nil) }
            window.contentView = root

            let bridge = WindowPaneChromePortalRegistry.bridge(for: window)
            let focusedPane = PaneID()
            let otherPane = PaneID()
            var newTabPanes: [PaneID] = []
            var splitPanes: [PaneID] = []
            func publish(_ paneID: PaneID, anchor: NSView, focused: Bool, visible: Bool) {
                let tabs = [BonsplitPaneChromeTabDescriptor(
                    id: TabID(), title: "Tab", icon: "terminal", iconImageData: nil,
                    isSelected: true, isPinned: false, isDirty: false,
                    showsNotificationBadge: false, accessibilityValue: "", menuItems: []
                )]
                bridge.updatePaneChrome(BonsplitPaneChromeDescriptor(
                    paneID: paneID, anchorView: anchor, tabs: tabs, isFocused: focused,
                    isVisible: visible, leadingInset: 0, showsSplitButtons: true,
                    onSelect: { _ in }, onClose: { _ in }, onContextAction: { _, _ in },
                    dragPasteboardData: { _ in nil }, onDragStateChanged: { _, _ in },
                    validatedDropIndex: { _ in nil }, onDropTab: { _ in false },
                    onNewTab: { newTabPanes.append(paneID) },
                    onSplitRight: { splitPanes.append(paneID) }, onSplitDown: {}
                ))
                root.layoutSubtreeIfNeeded()
            }
            func visibleButtons(labeled label: String) -> [NSButton] {
                func descendants(_ view: NSView) -> [NSView] {
                    view.subviews.flatMap { [$0] + descendants($0) }
                }
                return descendants(bridge.hostViewForTesting).compactMap { $0 as? NSButton }.filter {
                    $0.accessibilityLabel() == label && !$0.isHiddenOrHasHiddenAncestor
                }
            }
            func button(labeled label: String, in anchor: NSView) throws -> NSButton {
                try XCTUnwrap(visibleButtons(labeled: label).first {
                    anchor.frame.contains(bridge.hostViewForTesting.convert($0.bounds, from: $0))
                })
            }
            let newTab = String(localized: "tabBar.newTab", defaultValue: "New Tab")
            let splitRight = String(localized: "tabBar.splitRight", defaultValue: "Split Right")

            publish(otherPane, anchor: otherAnchor, focused: false, visible: true)
            publish(focusedPane, anchor: focusedAnchor, focused: true, visible: false)
            XCTAssertEqual(
                visibleButtons(labeled: newTab).count, 1,
                "A hidden strip hides its pane's controls instead of lending them"
            )
            try button(labeled: newTab, in: otherAnchor).performClick(nil)
            XCTAssertEqual(newTabPanes, [otherPane])

            publish(focusedPane, anchor: focusedAnchor, focused: true, visible: true)
            XCTAssertEqual(visibleButtons(labeled: newTab).count, 2, "Each visible pane has its own controls")
            try button(labeled: newTab, in: focusedAnchor).performClick(nil)
            XCTAssertEqual(newTabPanes, [otherPane, focusedPane])
            try button(labeled: splitRight, in: otherAnchor).performClick(nil)
            XCTAssertEqual(splitPanes, [otherPane], "An unfocused pane's split acts on that pane")
            let glass = bridge.nativeGlassViewsForTesting()
            let visible = glass.filter { !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertEqual(visible.count, 2, "Each pane keeps its trailing controls capsule")
            XCTAssertEqual(glass.filter { $0.isHiddenOrHasHiddenAncestor }.count, 2)
            for capsule in visible {
                XCTAssertEqual(visibleButtons(labeled: newTab).filter { $0.isDescendant(of: capsule) }.count, 1)
            }
            XCTAssertTrue(visible.allSatisfy { $0.contentView != nil && !($0.contentView is NSControl) },
                          "A pane's only tab renders as a plain header, not a glass pill")
            return
        }
        #endif

        throw XCTSkip("Native Liquid Glass requires the macOS 26 SDK and runtime")
    }

    /// The only pane of a workspace hides its tab strip while it has one tab (nothing to switch
    /// between) and shows it again at two tabs. Once split, every pane keeps its strip because it
    /// carries the controls that undo the split. A strip that doubles as the titlebar row
    /// (nonzero leading inset) stays so the window remains draggable beside the traffic lights.
    func testSinglePaneTabStripHidesAtOneTabAndReturnsAtTwoOrAfterSplit() throws {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            @MainActor final class RecordingBridge: BonsplitPaneChromePortalBridge {
                let supportsNativePaneChrome = true
                var latest: [PaneID: BonsplitPaneChromeDescriptor] = [:]
                func updatePaneChrome(_ descriptor: BonsplitPaneChromeDescriptor) {
                    latest[descriptor.paneID] = descriptor
                }
                func removePaneChrome(for paneID: PaneID, anchorView: NSView) {
                    if latest[paneID]?.anchorView === anchorView { latest[paneID] = nil }
                }
            }

            _ = NSApplication.shared
            func host(leadingInset: CGFloat) -> (BonsplitController, RecordingBridge, NSWindow) {
                var configuration = BonsplitConfiguration.default
                configuration.appearance.tabBarLiquidGlassEnabled = true
                configuration.appearance.tabBarLeadingInset = leadingInset
                let controller = BonsplitController(configuration: configuration)
                let bridge = RecordingBridge()
                controller.setPaneChromePortalBridge(bridge)
                let hostingView = NSHostingView(
                    rootView: BonsplitView(controller: controller) { _, _ in Color.clear }
                )
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                    styleMask: [.titled, .closable, .resizable],
                    backing: .buffered,
                    defer: false
                )
                window.contentView = hostingView
                hostingView.frame = window.contentLayoutRect
                return (controller, bridge, window)
            }
            func settle(until condition: () -> Bool) -> Bool {
                let deadline = Date().addingTimeInterval(2)
                while Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                    if condition() { return true }
                }
                return condition()
            }

            let (controller, bridge, window) = host(leadingInset: 0)
            defer { window.orderOut(nil) }
            var paletteReads = 0
            controller.tabColorPaletteProvider = {
                paletteReads += 1
                return []
            }
            XCTAssertTrue(controller.isInteractive)
            let pane = try XCTUnwrap(controller.allPaneIds.first)
            XCTAssertEqual(controller.tabs(inPane: pane).count, 1)
            XCTAssertTrue(
                settle { bridge.latest[pane]?.isVisible == false },
                "A lone pane with one tab hides its strip; got isVisible=\(String(describing: bridge.latest[pane]?.isVisible))"
            )

            let second = try XCTUnwrap(controller.createTab(title: "Second", inPane: pane))
            XCTAssertTrue(settle { bridge.latest[pane]?.isVisible == true },
                          "The strip returns when the pane gets a second tab")
            XCTAssertEqual(bridge.latest[pane]?.tabs.count, 2)
            XCTAssertEqual(paletteReads, 0, "Mounting tabs should not populate unopened menus")
            let tab = try XCTUnwrap(bridge.latest[pane]?.tabs.first)
            XCTAssertFalse(tab.menuItems.isEmpty)
            XCTAssertEqual(paletteReads, 1)

            XCTAssertTrue(controller.closeTab(second, inPane: pane))
            XCTAssertTrue(settle { bridge.latest[pane]?.isVisible == false },
                          "Back to one tab hides the strip again")

            let newPane = try XCTUnwrap(controller.splitPane(pane, orientation: .horizontal))
            XCTAssertNotNil(controller.createTab(title: "Right", inPane: newPane))
            XCTAssertTrue(
                settle {
                    controller.tabs(inPane: newPane).count == 1
                        && bridge.latest[pane]?.isVisible == true
                        && bridge.latest[newPane]?.isVisible == true
                },
                "After a split, each single-tab pane keeps its strip and the controls that undo the split"
            )

            let (insetController, insetBridge, insetWindow) = host(leadingInset: 80)
            defer { insetWindow.orderOut(nil) }
            let insetPane = try XCTUnwrap(insetController.allPaneIds.first)
            XCTAssertEqual(insetController.tabs(inPane: insetPane).count, 1)
            XCTAssertTrue(
                settle { insetBridge.latest[insetPane]?.isVisible == true },
                "A strip that doubles as the titlebar row stays at one tab"
            )
            return
        }
        #endif

        throw XCTSkip("Native Liquid Glass requires the macOS 26 SDK and runtime")
    }

    func testNativePaneTabInsertionIndicatorStaysInsideDocumentBounds() throws {
        #if compiler(>=6.2)
        let bounds = NSRect(x: 0, y: 0, width: 240, height: 28)
        let frames = [
            NSRect(x: 0, y: 0, width: 100, height: 28),
            NSRect(x: 108, y: 0, width: 132, height: 28),
        ]

        XCTAssertEqual(NativePaneTabInsertionPolicy.insertionIndex(atX: 49, tabFrames: frames), 0)
        XCTAssertEqual(NativePaneTabInsertionPolicy.insertionIndex(atX: 104, tabFrames: frames), 1)
        XCTAssertEqual(NativePaneTabInsertionPolicy.insertionIndex(atX: 200, tabFrames: frames), 2)

        let first = try XCTUnwrap(
            NativePaneTabInsertionPolicy.indicatorFrame(at: 0, tabFrames: frames, in: bounds)
        )
        let trailing = try XCTUnwrap(
            NativePaneTabInsertionPolicy.indicatorFrame(at: 2, tabFrames: frames, in: bounds)
        )
        XCTAssertGreaterThanOrEqual(first.minX, bounds.minX)
        XCTAssertLessThanOrEqual(trailing.maxX, bounds.maxX)
        #else
        throw XCTSkip("Native Liquid Glass requires the macOS 26 SDK")
        #endif
    }

    func testNativePaneChromeBackgroundDragsWithoutTakingControlHits() throws {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            final class DragWindow: NSWindow {
                var dragCount = 0
                var movableDuringDrag = false
                override func performDrag(with event: NSEvent) {
                    dragCount += 1
                    movableDuringDrag = isMovable
                }
            }
            let window = DragWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                                    styleMask: [.titled], backing: .buffered, defer: false)
            defer { window.orderOut(nil) }
            window.isMovable = false
            let background = PaneChromeDragBackgroundView(frame: NSRect(x: 30, y: 20, width: 320, height: 30))
            let root = try XCTUnwrap(window.contentView)
            root.addSubview(background)
            let button = NSButton(frame: NSRect(x: 10, y: 0, width: 30, height: 30))
            background.addSubview(button)
            XCTAssertTrue(root.hitTest(NSPoint(x: 50, y: 35)) === button)
            let hit = try XCTUnwrap(root.hitTest(NSPoint(x: 300, y: 35)))
            XCTAssertTrue(hit === background)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
                location: NSPoint(x: 300, y: 35), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            hit.mouseDown(with: event)
            XCTAssertEqual(window.dragCount, 1)
            XCTAssertTrue(window.movableDuringDrag)
            XCTAssertFalse(window.isMovable)
            _ = beginWindowDragSuppression(window: window)
            hit.mouseDown(with: event)
            _ = endWindowDragSuppression(window: window)
            XCTAssertEqual(window.dragCount, 1)
            return
        }
        #endif
        throw XCTSkip("Native pane chrome requires the macOS 26 SDK and runtime")
    }

    func testNativeGlassContentHostOwnsItsSwiftUIControls() throws {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            _ = NSApplication.shared
            let hostingView = NSHostingView(
                rootView: ProgramaNativeGlassContentHost(
                    content: Button("Glass Control") {},
                    tintColor: .systemBlue.withAlphaComponent(0.15),
                    cornerRadius: 10
                )
                .frame(width: 180, height: 44)
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 220, height: 100),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            defer { window.orderOut(nil) }
            window.contentView = hostingView
            hostingView.frame = window.contentLayoutRect
            hostingView.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            hostingView.layoutSubtreeIfNeeded()

            func descendants(of root: NSView) -> [NSView] {
                root.subviews.flatMap { [$0] + descendants(of: $0) }
            }

            guard let glass = descendants(of: hostingView).compactMap({ $0 as? NSGlassEffectView }).first else {
                XCTFail("Expected a native glass content host")
                return
            }
            XCTAssertNotNil(glass.contentView)
            XCTAssertTrue(
                descendants(of: glass.contentView!).contains(where: { $0 is NSHostingView<Button<Text>> }),
                "The interactive SwiftUI subtree must be installed inside NSGlassEffectView.contentView"
            )
            return
        }
        #endif

        throw XCTSkip("Native Liquid Glass requires the macOS 26 SDK and runtime")
    }

    func testShortcutHintSlotExpandsToFitRoundedWideChord() {
        _ = NSApplication.shared

        let defaults = UserDefaults.standard
        let previousOverlaySetting = defaults.object(forKey: ProgramaGlassSettings.overlaysEnabledKey)
        defaults.set(true, forKey: ProgramaGlassSettings.overlaysEnabledKey)
        defer {
            if let previousOverlaySetting {
                defaults.set(previousOverlaySetting, forKey: ProgramaGlassSettings.overlaysEnabledKey)
            } else {
                defaults.removeObject(forKey: ProgramaGlassSettings.overlaysEnabledKey)
            }
        }

        let label = "⌃⌥⌘1"
        let baseFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
        let roundedFont = baseFont.fontDescriptor.withDesign(.rounded)
            .flatMap { NSFont(descriptor: $0, size: 10) } ?? baseFont
        let expectedWidth = (label as NSString).size(withAttributes: [.font: roundedFont]).width + 12
        let reservedWidth = SidebarWorkspaceShortcutHintMetrics.hintWidth(for: label)
        let hostingView = NSHostingView(
            rootView: SidebarTrailingAccessorySlot(
                minimumWidth: reservedWidth,
                minimumHeight: 16,
                alignment: .trailing
            ) {
                ShortcutHintPill {
                    ShortcutHintSizingTestLabel(label: label)
                }
            }
        )
        hostingView.sizingOptions = [.intrinsicContentSize]

        let initialFittingSize = hostingView.fittingSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialFittingSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        window.contentView = hostingView
        hostingView.frame = window.contentLayoutRect
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        hostingView.layoutSubtreeIfNeeded()

        XCTAssertGreaterThanOrEqual(
            hostingView.fittingSize.width + 0.5,
            expectedWidth,
            "The shortcut hint must contain the rounded glyphs plus 12 points of horizontal padding"
        )

        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            func descendants(of root: NSView) -> [NSView] {
                root.subviews.flatMap { [$0] + descendants(of: $0) }
            }

            guard let glass = descendants(of: hostingView).compactMap({ $0 as? NSGlassEffectView }).first else {
                XCTFail("Expected the shortcut hint to use native Liquid Glass")
                return
            }
            guard let contentView = glass.contentView,
                  let nestedHost = descendants(of: contentView)
                    .compactMap({ $0 as? NSHostingView<ShortcutHintSizingTestLabel> })
                    .first
            else {
                XCTFail("Expected the shortcut label hosting view inside the glass content view")
                return
            }

            XCTAssertGreaterThanOrEqual(glass.frame.width + 0.5, nestedHost.fittingSize.width)
            XCTAssertTrue(
                glass.bounds.insetBy(dx: -0.5, dy: -0.5).contains(nestedHost.frame),
                "The native glass bounds must contain the nested shortcut label host"
            )
        }
        #endif
    }
}

@MainActor
final class NativeTrafficLightLifecycleTests: XCTestCase {
    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                drained.fulfill()
            }
        }
        wait(for: [drained], timeout: 5.0)
    }

    func testSettingsWindowLifecycleLeavesAppKitTrafficLightsUntouched() throws {
        _ = NSApplication.shared
        _ = try XCTUnwrap(AppDelegate.shared)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("programa.settings")
        defer { window.orderOut(nil) }

        window.contentView?.superview?.layoutSubtreeIfNeeded()
        drainMainQueue()
        window.contentView?.superview?.layoutSubtreeIfNeeded()

        let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let buttonNames = ["close", "miniaturize", "zoom"]
        let nativeButtons = try buttonTypes.map { type in
            try XCTUnwrap(
                window.standardWindowButton(type),
                "The settings window should have every native traffic-light button"
            )
        }
        let nativeTargets = nativeButtons.map(\.target)
        let nativeActions = nativeButtons.map(\.action)
        let nativeEnabledStates = nativeButtons.map(\.isEnabled)
        let nativeHiddenStates = nativeButtons.map(\.isHidden)
        let nativeFrames = nativeButtons.map(\.frame)

        for (index, button) in nativeButtons.enumerated() {
            XCTAssertTrue(button.isEnabled, "The \(buttonNames[index]) button should be enabled")
            XCTAssertFalse(button.isHidden, "The \(buttonNames[index]) button should be visible")
            XCTAssertNotNil(button.action, "The \(buttonNames[index]) button should have its native action")
        }
        XCTAssertLessThan(nativeFrames[0].minX, nativeFrames[1].minX)
        XCTAssertLessThan(nativeFrames[1].minX, nativeFrames[2].minX)

        NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: window)
        drainMainQueue()

        let currentButtons = buttonTypes.compactMap { window.standardWindowButton($0) }
        XCTAssertEqual(currentButtons.count, nativeButtons.count, "The settings window should keep all three native buttons")
        guard currentButtons.count == nativeButtons.count else { return }

        for index in currentButtons.indices {
            let current = currentButtons[index]
            let baselineFrame = nativeFrames[index]
            let originDelta = NSPoint(
                x: current.frame.origin.x - baselineFrame.origin.x,
                y: current.frame.origin.y - baselineFrame.origin.y
            )

            XCTAssertTrue(current === nativeButtons[index], "The \(buttonNames[index]) button identity should remain native")
            XCTAssertTrue(current.target === nativeTargets[index], "The \(buttonNames[index]) button target should remain unchanged")
            XCTAssertEqual(current.action, nativeActions[index], "The \(buttonNames[index]) button action should remain unchanged")
            XCTAssertEqual(current.isEnabled, nativeEnabledStates[index], "The \(buttonNames[index]) button enabled state should remain unchanged")
            XCTAssertEqual(current.isHidden, nativeHiddenStates[index], "The \(buttonNames[index]) button visibility should remain unchanged")
            XCTAssertEqual(
                current.frame.origin.x,
                baselineFrame.origin.x,
                accuracy: 0.01,
                "The \(buttonNames[index]) button x origin changed by \(originDelta.x)"
            )
            XCTAssertEqual(
                current.frame.origin.y,
                baselineFrame.origin.y,
                accuracy: 0.01,
                "The \(buttonNames[index]) button y origin changed by \(originDelta.y)"
            )
            XCTAssertEqual(current.frame.size.width, baselineFrame.size.width, accuracy: 0.01)
            XCTAssertEqual(current.frame.size.height, baselineFrame.size.height, accuracy: 0.01)
        }

        XCTAssertLessThan(currentButtons[0].frame.minX, currentButtons[1].frame.minX)
        XCTAssertLessThan(currentButtons[1].frame.minX, currentButtons[2].frame.minX)
    }
}

@MainActor
final class AppDelegateWindowContextRoutingTests: XCTestCase {
    // Every test in this class constructs a throwaway `AppDelegate()`. `AppDelegate.init()`
    // unconditionally does `Self.shared = self`, so without saving/restoring here each test
    // permanently clobbers the process-wide `AppDelegate.shared` singleton with a stub instance
    // that never ran `applicationDidFinishLaunching()` (so `configuredShortcutChordActions` stays
    // empty forever). That broke unrelated chord-shortcut tests elsewhere in the full suite that
    // rely on `AppDelegate.shared` being the fully-initialized original instance.
    private var originalSharedAppDelegate: AppDelegate?

    override func setUp() {
        super.setUp()
        originalSharedAppDelegate = AppDelegate.shared
    }

    override func tearDown() {
        AppDelegate.shared = originalSharedAppDelegate
        super.tearDown()
    }

    private func makeMainWindow(id: UUID) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("programa.main.\(id.uuidString)")
        return window
    }

    func testSynchronizeActiveMainWindowContextPrefersProvidedWindowOverStaleActiveManager() {
        _ = NSApplication.shared
        let app = AppDelegate()

        let windowAId = UUID()
        let windowBId = UUID()
        let windowA = makeMainWindow(id: windowAId)
        let windowB = makeMainWindow(id: windowBId)
        defer {
            windowA.orderOut(nil)
            windowB.orderOut(nil)
        }

        let managerA = TabManager()
        let managerB = TabManager()
        app.registerMainWindow(
            windowA,
            windowId: windowAId,
            tabManager: managerA,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )
        app.registerMainWindow(
            windowB,
            windowId: windowBId,
            tabManager: managerB,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )

        windowB.makeKeyAndOrderFront(nil)
        _ = app.synchronizeActiveMainWindowContext(preferredWindow: windowB)
        XCTAssertTrue(app.tabManager === managerB)

        windowA.makeKeyAndOrderFront(nil)
        let resolved = app.synchronizeActiveMainWindowContext(preferredWindow: windowA)
        XCTAssertTrue(resolved === managerA, "Expected provided active window to win over stale active manager")
        XCTAssertTrue(app.tabManager === managerA)
    }

    func testSynchronizeActiveMainWindowContextFallsBackToActiveManagerWithoutFocusedWindow() {
        _ = NSApplication.shared
        let app = AppDelegate()

        let windowAId = UUID()
        let windowBId = UUID()
        let windowA = makeMainWindow(id: windowAId)
        let windowB = makeMainWindow(id: windowBId)
        defer {
            windowA.orderOut(nil)
            windowB.orderOut(nil)
        }

        let managerA = TabManager()
        let managerB = TabManager()
        app.registerMainWindow(
            windowA,
            windowId: windowAId,
            tabManager: managerA,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )
        app.registerMainWindow(
            windowB,
            windowId: windowBId,
            tabManager: managerB,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )

        // Seed active manager and clear focus windows to force fallback routing.
        windowA.makeKeyAndOrderFront(nil)
        _ = app.synchronizeActiveMainWindowContext(preferredWindow: windowA)
        XCTAssertTrue(app.tabManager === managerA)
        windowA.orderOut(nil)
        windowB.orderOut(nil)

        let resolved = app.synchronizeActiveMainWindowContext(preferredWindow: nil)
        XCTAssertTrue(resolved === managerA, "Expected fallback to preserve current active manager instead of arbitrary window")
        XCTAssertTrue(app.tabManager === managerA)
    }

    func testSynchronizeActiveMainWindowContextUsesRegisteredWindowEvenIfIdentifierMutates() {
        _ = NSApplication.shared
        let app = AppDelegate()

        let windowId = UUID()
        let window = makeMainWindow(id: windowId)
        defer { window.orderOut(nil) }

        let manager = TabManager()
        app.registerMainWindow(
            window,
            windowId: windowId,
            tabManager: manager,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )

        // SwiftUI can replace the NSWindow identifier string at runtime.
        window.identifier = NSUserInterfaceItemIdentifier("SwiftUI.AppWindow.IdentifierChanged")

        let resolved = app.synchronizeActiveMainWindowContext(preferredWindow: window)
        XCTAssertTrue(resolved === manager, "Expected registered window object identity to win even if identifier string changed")
        XCTAssertTrue(app.tabManager === manager)
    }

    func testAddWorkspaceWithoutBringToFrontPreservesActiveWindowAndSelection() {
        _ = NSApplication.shared
        let app = AppDelegate()

        let windowAId = UUID()
        let windowBId = UUID()
        let windowA = makeMainWindow(id: windowAId)
        let windowB = makeMainWindow(id: windowBId)
        defer {
            windowA.orderOut(nil)
            windowB.orderOut(nil)
        }

        let managerA = TabManager()
        let managerB = TabManager()
        app.registerMainWindow(
            windowA,
            windowId: windowAId,
            tabManager: managerA,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )
        app.registerMainWindow(
            windowB,
            windowId: windowBId,
            tabManager: managerB,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )

        windowA.makeKeyAndOrderFront(nil)
        _ = app.synchronizeActiveMainWindowContext(preferredWindow: windowA)
        XCTAssertTrue(app.tabManager === managerA)

        let originalSelectedA = managerA.selectedTabId
        let originalSelectedB = managerB.selectedTabId
        let originalTabCountB = managerB.tabs.count

        let createdWorkspaceId = app.addWorkspace(windowId: windowBId, bringToFront: false)

        XCTAssertNotNil(createdWorkspaceId)
        XCTAssertTrue(app.tabManager === managerA, "Expected non-focus workspace creation to preserve active window routing")
        XCTAssertEqual(managerA.selectedTabId, originalSelectedA)
        XCTAssertEqual(managerB.selectedTabId, originalSelectedB, "Expected background workspace creation to preserve selected tab")
        XCTAssertEqual(managerB.tabs.count, originalTabCountB + 1)
        XCTAssertTrue(managerB.tabs.contains(where: { $0.id == createdWorkspaceId }))
    }

    func testWorkspaceLinkBeforeStartupSelectsWorkspaceWhenWindowRegisters() throws {
        let app = AppDelegate()
        let manager = TabManager()
        let target = manager.addWorkspace(select: false)
        let url = try XCTUnwrap(URL(string: AppReference.workspace.string(for: target.referenceID)))
        app.application(.shared, open: [url])
        XCTAssertNotEqual(manager.selectedTabId, target.id)

        let id = UUID()
        let window = makeMainWindow(id: id)
        defer { window.orderOut(nil) }
        app.registerMainWindow(window, windowId: id, tabManager: manager, sidebarState: SidebarState(),
                               sidebarSelectionState: SidebarSelectionState())
        XCTAssertEqual(manager.selectedTabId, target.id)
        XCTAssertEqual(manager.tabs.count, 2)
    }

    func testWorkspaceLinkFocusesOwningWindowAndPreservesBothWorkspaces() throws {
        let app = AppDelegate()
        let firstID = UUID(), secondID = UUID()
        let firstWindow = makeMainWindow(id: firstID), secondWindow = makeMainWindow(id: secondID)
        defer { firstWindow.orderOut(nil); secondWindow.orderOut(nil) }
        let first = TabManager(), second = TabManager()
        app.registerMainWindow(firstWindow, windowId: firstID, tabManager: first, sidebarState: SidebarState(),
                               sidebarSelectionState: SidebarSelectionState())
        app.registerMainWindow(secondWindow, windowId: secondID, tabManager: second, sidebarState: SidebarState(),
                               sidebarSelectionState: SidebarSelectionState())
        let target = second.addWorkspace(select: false)
        XCTAssertTrue(app.focusMainWindow(windowId: firstID))
        let url = try XCTUnwrap(URL(string: AppReference.workspace.string(for: target.referenceID)))
        app.application(.shared, open: [url])
        XCTAssertEqual(second.selectedTabId, target.id)
        XCTAssertTrue(app.tabManager === second)
        XCTAssertEqual(first.tabs.count, 1)
        XCTAssertEqual(second.tabs.count, 2)
    }

    func testMissingWorkspaceLinkPreservesLiveWorkspacesAndSessionSnapshot() throws {
        let app = AppDelegate()
        let id = UUID()
        let window = makeMainWindow(id: id)
        let manager = TabManager()
        defer {
            window.orderOut(nil)
            manager.teardownForWindowClose(notifyOwner: false)
        }
        app.registerMainWindow(window, windowId: id, tabManager: manager, sidebarState: SidebarState(),
                               sidebarSelectionState: SidebarSelectionState())
        let selected = manager.addWorkspace(select: true)
        _ = manager.addWorkspace(select: false)
        window.orderFront(nil)
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(manager.tabs.count, 3)
        XCTAssertEqual(manager.selectedTabId, selected.id)
        let references = manager.tabs.map(\.referenceID)
        let panelIDs = manager.tabs.map { Set($0.panels.keys) }
        XCTAssertTrue(panelIDs.allSatisfy { !$0.isEmpty })

        let missing = try XCTUnwrap(URL(string: AppReference.workspace.string(for: UUID())))
        app.application(.shared, open: [missing])
        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet)

        XCTAssertTrue(app.tabManagerFor(windowId: id) === manager)
        XCTAssertFalse(manager.isStopped)
        XCTAssertEqual(manager.selectedTabId, selected.id)
        XCTAssertEqual(manager.tabs.map(\.referenceID), references)
        XCTAssertEqual(manager.tabs.map { Set($0.panels.keys) }, panelIDs)
        let snapshot = try XCTUnwrap(app.buildSessionSnapshot(includeScrollback: false))
        XCTAssertEqual(snapshot.windows.count, 1)
        let saved = try XCTUnwrap(snapshot.windows.first?.tabManager)
        XCTAssertEqual(saved.workspaces.compactMap(\.referenceID), references)
        XCTAssertEqual(saved.workspaces.map { Set($0.panels.map(\.id)) }, panelIDs)
        XCTAssertEqual(saved.selectedWorkspaceIndex, references.firstIndex(of: selected.referenceID))
    }

    func testApplicationOpenURLsAddsWorkspaceForDroppedFolderURL() throws {
        _ = NSApplication.shared
        let app = AppDelegate()

        let windowId = UUID()
        let window = makeMainWindow(id: windowId)
        defer { window.orderOut(nil) }

        let manager = TabManager()
        app.registerMainWindow(
            window,
            windowId: windowId,
            tabManager: manager,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )

        window.makeKeyAndOrderFront(nil)
        _ = app.synchronizeActiveMainWindowContext(preferredWindow: window)

        let defaults = UserDefaults.standard
        let previousWelcomeShown = defaults.object(forKey: WelcomeSettings.shownKey)
        defaults.set(true, forKey: WelcomeSettings.shownKey)
        defer {
            if let previousWelcomeShown {
                defaults.set(previousWelcomeShown, forKey: WelcomeSettings.shownKey)
            } else {
                defaults.removeObject(forKey: WelcomeSettings.shownKey)
            }
        }

        let rootDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let droppedDirectory = rootDirectory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: droppedDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDirectory) }

        let existingWorkspaceIds = Set(manager.tabs.map(\.id))

        app.application(
            NSApplication.shared,
            open: [URL(fileURLWithPath: droppedDirectory.path)]
        )

        let createdWorkspace = manager.tabs.first { !existingWorkspaceIds.contains($0.id) }
        XCTAssertNotNil(createdWorkspace)
        XCTAssertEqual(createdWorkspace?.currentDirectory, droppedDirectory.path)
    }

    func testApplicationOpenURLsIgnoresBundleSelfPaths() {
        _ = NSApplication.shared
        let app = AppDelegate()

        let windowId = UUID()
        let window = makeMainWindow(id: windowId)
        defer { window.orderOut(nil) }

        let manager = TabManager()
        app.registerMainWindow(
            window,
            windowId: windowId,
            tabManager: manager,
            sidebarState: SidebarState(),
            sidebarSelectionState: SidebarSelectionState()
        )

        window.makeKeyAndOrderFront(nil)
        _ = app.synchronizeActiveMainWindowContext(preferredWindow: window)

        let existingWorkspaceIds = Set(manager.tabs.map(\.id))
        let embeddedExecutableURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/programa", isDirectory: false)

        app.application(
            NSApplication.shared,
            open: [embeddedExecutableURL]
        )

        let createdWorkspace = manager.tabs.first { !existingWorkspaceIds.contains($0.id) }
        XCTAssertNil(createdWorkspace)
    }
}

@MainActor
final class AppDelegateLaunchServicesRegistrationTests: XCTestCase {
    // See the comment on AppDelegateWindowContextRoutingTests above: `AppDelegate()` overwrites
    // the shared singleton unconditionally, so this must be saved/restored per test.
    private var originalSharedAppDelegate: AppDelegate?

    override func setUp() {
        super.setUp()
        originalSharedAppDelegate = AppDelegate.shared
    }

    override func tearDown() {
        AppDelegate.shared = originalSharedAppDelegate
        super.tearDown()
    }

    func testScheduleLaunchServicesRegistrationDefersRegisterWork() {
        _ = NSApplication.shared
        let app = AppDelegate()

        var scheduledWork: (@Sendable () -> Void)?
        var registerCallCount = 0

        app.scheduleLaunchServicesBundleRegistrationForTesting(
            bundleURL: URL(fileURLWithPath: "/tmp/../tmp/programa-launch-services-test.app"),
            scheduler: { work in
                scheduledWork = work
            },
            register: { _ in
                registerCallCount += 1
                return noErr
            }
        )

        XCTAssertEqual(registerCallCount, 0, "Registration should not run inline on the startup call path")
        XCTAssertNotNil(scheduledWork, "Registration work should be handed to the scheduler")

        scheduledWork?()

        XCTAssertEqual(registerCallCount, 1)
    }
}

final class FocusFlashPatternTests: XCTestCase {
    func testFocusFlashPatternMatchesTerminalDoublePulseShape() {
        XCTAssertEqual(FocusFlashPattern.values, [0, 1, 0, 1, 0])
        XCTAssertEqual(FocusFlashPattern.keyTimes, [0, 0.25, 0.5, 0.75, 1])
        XCTAssertEqual(FocusFlashPattern.duration, 0.9, accuracy: 0.0001)
        XCTAssertEqual(FocusFlashPattern.curves, [.easeOut, .easeOut, .easeOut, .easeOut])
        XCTAssertEqual(FocusFlashPattern.ringInset, 2, accuracy: 0.0001)
        XCTAssertEqual(FocusFlashPattern.ringCornerRadius, 6, accuracy: 0.0001)
    }

    func testFocusFlashPatternSegmentsCoverFullDoublePulseTimeline() {
        let segments = FocusFlashPattern.segments
        XCTAssertEqual(segments.count, 4)

        XCTAssertEqual(segments[0].delay, 0.0, accuracy: 0.0001)
        XCTAssertEqual(segments[0].duration, 0.225, accuracy: 0.0001)
        XCTAssertEqual(segments[0].targetOpacity, 1, accuracy: 0.0001)
        XCTAssertEqual(segments[0].curve, .easeOut)

        XCTAssertEqual(segments[1].delay, 0.225, accuracy: 0.0001)
        XCTAssertEqual(segments[1].duration, 0.225, accuracy: 0.0001)
        XCTAssertEqual(segments[1].targetOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(segments[1].curve, .easeOut)

        XCTAssertEqual(segments[2].delay, 0.45, accuracy: 0.0001)
        XCTAssertEqual(segments[2].duration, 0.225, accuracy: 0.0001)
        XCTAssertEqual(segments[2].targetOpacity, 1, accuracy: 0.0001)
        XCTAssertEqual(segments[2].curve, .easeOut)

        XCTAssertEqual(segments[3].delay, 0.675, accuracy: 0.0001)
        XCTAssertEqual(segments[3].duration, 0.225, accuracy: 0.0001)
        XCTAssertEqual(segments[3].targetOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(segments[3].curve, .easeOut)
    }
}

@available(macOS 26.0, *)
private struct DragConfigurationOperationsSnapshot: Equatable {
    let allowCopy: Bool
    let allowMove: Bool
    let allowDelete: Bool
    let allowAlias: Bool
}

@available(macOS 26.0, *)
private enum DragConfigurationSnapshotError: Error {
    case missingBoolField(primary: String, fallback: String?)
}

@available(macOS 26.0, *)
private func dragConfigurationOperationsSnapshot<T>(from operations: T) throws -> DragConfigurationOperationsSnapshot {
    let mirror = Mirror(reflecting: operations)

    func readBool(_ primary: String, fallback: String? = nil) throws -> Bool {
        if let value = mirror.descendant(primary) as? Bool {
            return value
        }
        if let fallback, let value = mirror.descendant(fallback) as? Bool {
            return value
        }
        throw DragConfigurationSnapshotError.missingBoolField(primary: primary, fallback: fallback)
    }

    return try DragConfigurationOperationsSnapshot(
        allowCopy: readBool("allowCopy", fallback: "_allowCopy"),
        allowMove: readBool("allowMove", fallback: "_allowMove"),
        allowDelete: readBool("allowDelete", fallback: "_allowDelete"),
        allowAlias: readBool("allowAlias", fallback: "_allowAlias")
    )
}

#if compiler(>=6.2)
@MainActor
final class InternalTabDragConfigurationTests: XCTestCase {
    func testDisablesExternalOperationsForInternalTabDrags() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("Requires macOS 26 drag configuration APIs")
        }

        let configuration = InternalTabDragConfigurationProvider.value
        let withinApp = try dragConfigurationOperationsSnapshot(from: configuration.operationsWithinApp)
        let outsideApp = try dragConfigurationOperationsSnapshot(from: configuration.operationsOutsideApp)

        XCTAssertEqual(
            withinApp,
            DragConfigurationOperationsSnapshot(
                allowCopy: false,
                allowMove: true,
                allowDelete: false,
                allowAlias: false
            )
        )

        XCTAssertEqual(
            outsideApp,
            DragConfigurationOperationsSnapshot(
                allowCopy: false,
                allowMove: false,
                allowDelete: false,
                allowAlias: false
            )
        )
    }
}

@MainActor
final class InternalTabDragBundleDeclarationTests: XCTestCase {
    private func exportedTypeIdentifiers(bundle: Bundle) -> Set<String> {
        let declarations = (bundle.object(forInfoDictionaryKey: "UTExportedTypeDeclarations") as? [[String: Any]]) ?? []
        return Set(declarations.compactMap { $0["UTTypeIdentifier"] as? String })
    }

    func testAppBundleExportsInternalDragTypes() {
        let exported = exportedTypeIdentifiers(bundle: Bundle(for: AppDelegate.self))

        XCTAssertTrue(
            exported.contains("com.splittabbar.tabtransfer"),
            "Expected app bundle to export bonsplit tab-transfer type, got \(exported)"
        )
        XCTAssertTrue(
            exported.contains("com.darkroom.programa.sidebar-tab-reorder"),
            "Expected app bundle to export sidebar tab-reorder type, got \(exported)"
        )
    }
}
#endif

@MainActor
final class WindowDragHandleHitTests: XCTestCase {
    private final class CapturingView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            super.hitTest(point)
        }
    }

    private final class HostContainerView: NSView {}
    private final class BlockingTopHitContainerView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(point) ? self : nil
        }
    }
    private final class PassThroughProbeView: NSView {
        var onHitTest: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard bounds.contains(point) else { return nil }
            onHitTest?()
            return nil
        }
    }
    private final class PassiveHostContainerView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard bounds.contains(point) else { return nil }
            return super.hitTest(point) ?? self
        }
    }

    private final class MutatingSiblingView: NSView {
        weak var container: NSView?
        private var didMutate = false

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard bounds.contains(point) else { return nil }
            guard !didMutate, let container else { return nil }
            didMutate = true
            let transient = NSView(frame: .zero)
            container.addSubview(transient)
            transient.removeFromSuperview()
            return nil
        }
    }

    private final class ReentrantDragHandleView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? {
            let shouldCapture = windowDragHandleShouldCaptureHit(point, in: self, eventType: .leftMouseDown, eventWindow: self.window)
            return shouldCapture ? self : nil
        }
    }

    /// A sibling view whose hitTest re-enters windowDragHandleShouldCaptureHit,
    /// simulating the crash path where sibling.hitTest triggers a SwiftUI layout
    /// pass that calls back into the drag handle's hit resolution.
    private final class ReentrantSiblingView: NSView {
        weak var dragHandle: NSView?
        var reenteredResult: Bool?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard bounds.contains(point), let dragHandle else { return nil }
            // Simulate the re-entry: during sibling hit test, SwiftUI layout
            // calls windowDragHandleShouldCaptureHit on the drag handle again.
            reenteredResult = windowDragHandleShouldCaptureHit(
                point, in: dragHandle, eventType: .leftMouseDown, eventWindow: dragHandle.window
            )
            return nil
        }
    }

    func testDragHandleCapturesHitWhenNoSiblingClaimsPoint() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        XCTAssertTrue(
            windowDragHandleShouldCaptureHit(NSPoint(x: 180, y: 18), in: dragHandle, eventType: .leftMouseDown),
            "Empty titlebar space should drag the window"
        )
    }

    func testOffsetDragHandleYieldsToOffsetControlAndCapturesEmptySpace() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let container = NSView(frame: NSRect(x: 80, y: 120, width: 400, height: 80))
        root.addSubview(container)
        let dragHandle = NSView(frame: NSRect(x: 40, y: 20, width: 320, height: 30))
        container.addSubview(dragHandle)
        let control = NSButton(frame: NSRect(x: 180, y: 20, width: 40, height: 30))
        container.addSubview(control)

        XCTAssertFalse(windowDragHandleShouldCaptureHit(
            NSPoint(x: 160, y: 15), in: dragHandle, eventType: .leftMouseDown
        ))
        XCTAssertTrue(windowDragHandleShouldCaptureHit(
            NSPoint(x: 260, y: 15), in: dragHandle, eventType: .leftMouseDown
        ))
    }

    func testDragHandleYieldsWhenSiblingClaimsPoint() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        let folderIconHost = CapturingView(frame: NSRect(x: 10, y: 10, width: 16, height: 16))
        container.addSubview(folderIconHost)

        XCTAssertFalse(
            windowDragHandleShouldCaptureHit(NSPoint(x: 14, y: 14), in: dragHandle, eventType: .leftMouseDown),
            "Interactive titlebar controls should receive the mouse event"
        )
        XCTAssertTrue(windowDragHandleShouldCaptureHit(NSPoint(x: 180, y: 18), in: dragHandle, eventType: .leftMouseDown))
    }

    func testDragHandleIgnoresHiddenSiblingWhenResolvingHit() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        let hidden = CapturingView(frame: NSRect(x: 10, y: 10, width: 16, height: 16))
        hidden.isHidden = true
        container.addSubview(hidden)

        XCTAssertTrue(windowDragHandleShouldCaptureHit(NSPoint(x: 14, y: 14), in: dragHandle, eventType: .leftMouseDown))
    }

    func testDragHandleDoesNotCaptureOutsideBounds() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        XCTAssertFalse(windowDragHandleShouldCaptureHit(NSPoint(x: 240, y: 18), in: dragHandle, eventType: .leftMouseDown))
    }

    func testDragHandleSkipsCaptureForPassivePointerEvents() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        let point = NSPoint(x: 180, y: 18)
        XCTAssertFalse(windowDragHandleShouldCaptureHit(point, in: dragHandle, eventType: .mouseMoved))
        XCTAssertFalse(windowDragHandleShouldCaptureHit(point, in: dragHandle, eventType: .cursorUpdate))
        XCTAssertFalse(windowDragHandleShouldCaptureHit(point, in: dragHandle, eventType: nil))
        XCTAssertTrue(windowDragHandleShouldCaptureHit(point, in: dragHandle, eventType: .leftMouseDown))
    }

    func testDragHandleSkipsForeignLeftMouseDownDuringLaunch() {
        let point = NSPoint(x: 180, y: 18)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 36),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        guard let contentView = window.contentView else {
            XCTFail("Expected content view")
            return
        }

        let container = NSView(frame: contentView.bounds)
        container.autoresizingMask = [.width, .height]
        contentView.addSubview(container)

        let dragHandle = NSView(frame: container.bounds)
        dragHandle.autoresizingMask = [.width, .height]
        container.addSubview(dragHandle)

        let foreignWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 36),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        defer { foreignWindow.orderOut(nil) }

        XCTAssertFalse(
            windowDragHandleShouldCaptureHit(
                point,
                in: dragHandle,
                eventType: .leftMouseDown,
                eventWindow: nil
            ),
            "Launch activation events without a matching window should not trigger drag-handle hierarchy walk"
        )

        XCTAssertFalse(
            windowDragHandleShouldCaptureHit(
                point,
                in: dragHandle,
                eventType: .leftMouseDown,
                eventWindow: foreignWindow
            ),
            "Left mouse-down events for a different window should be treated as passive"
        )

        XCTAssertTrue(
            windowDragHandleShouldCaptureHit(
                point,
                in: dragHandle,
                eventType: .leftMouseDown,
                eventWindow: window
            ),
            "Left mouse-down events for this window should still capture empty titlebar space"
        )
    }

    func testPassiveHostingTopHitClassification() {
        XCTAssertTrue(windowDragHandleShouldTreatTopHitAsPassiveHost(HostContainerView(frame: .zero)))
        XCTAssertFalse(windowDragHandleShouldTreatTopHitAsPassiveHost(NSButton(frame: .zero)))
    }

    func testDragHandleIgnoresPassiveHostSiblingHit() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        let passiveHost = PassiveHostContainerView(frame: container.bounds)
        container.addSubview(passiveHost)

        XCTAssertTrue(
            windowDragHandleShouldCaptureHit(NSPoint(x: 180, y: 18), in: dragHandle, eventType: .leftMouseDown),
            "Passive host wrappers should not block titlebar drag capture"
        )
    }

    func testDragHandleRespectsInteractiveChildInsidePassiveHost() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        let passiveHost = PassiveHostContainerView(frame: container.bounds)
        let folderControl = CapturingView(frame: NSRect(x: 10, y: 10, width: 16, height: 16))
        passiveHost.addSubview(folderControl)
        container.addSubview(passiveHost)

        XCTAssertFalse(
            windowDragHandleShouldCaptureHit(NSPoint(x: 14, y: 14), in: dragHandle, eventType: .leftMouseDown),
            "Interactive controls inside passive host wrappers should still receive hits"
        )
    }

    func testTopHitResolutionStateIsScopedPerWindow() {
        let point = NSPoint(x: 100, y: 18)

        let outerWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 36),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { outerWindow.orderOut(nil) }
        guard let outerContentView = outerWindow.contentView else {
            XCTFail("Expected outer content view")
            return
        }
        let outerContainer = NSView(frame: outerContentView.bounds)
        outerContainer.autoresizingMask = [.width, .height]
        outerContentView.addSubview(outerContainer)
        let outerDragHandle = NSView(frame: outerContainer.bounds)
        outerDragHandle.autoresizingMask = [.width, .height]
        outerContainer.addSubview(outerDragHandle)

        let nestedWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 36),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { nestedWindow.orderOut(nil) }
        guard let nestedContentView = nestedWindow.contentView else {
            XCTFail("Expected nested content view")
            return
        }
        let nestedContainer = BlockingTopHitContainerView(frame: nestedContentView.bounds)
        nestedContainer.autoresizingMask = [.width, .height]
        nestedContentView.addSubview(nestedContainer)
        let nestedDragHandle = NSView(frame: nestedContainer.bounds)
        nestedDragHandle.autoresizingMask = [.width, .height]
        nestedContainer.addSubview(nestedDragHandle)

        XCTAssertFalse(
            windowDragHandleShouldCaptureHit(point, in: nestedDragHandle, eventType: .leftMouseDown, eventWindow: nestedWindow),
            "Nested window drag handle should be blocked by top-hit titlebar container"
        )

        var nestedCaptureResult: Bool?
        let probe = PassThroughProbeView(frame: outerContainer.bounds)
        probe.autoresizingMask = [.width, .height]
        probe.onHitTest = {
            nestedCaptureResult = windowDragHandleShouldCaptureHit(point, in: nestedDragHandle, eventType: .leftMouseDown, eventWindow: nestedWindow)
        }
        outerContainer.addSubview(probe)

        _ = windowDragHandleShouldCaptureHit(point, in: outerDragHandle, eventType: .leftMouseDown, eventWindow: outerWindow)

        XCTAssertEqual(
            nestedCaptureResult,
            false,
            "Top-hit recursion in one window must not disable top-hit resolution in another window"
        )
    }

    func testDragHandleRemainsStableWhenSiblingMutatesSubviewsDuringHitTest() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        let mutatingSibling = MutatingSiblingView(frame: container.bounds)
        mutatingSibling.container = container
        container.addSubview(mutatingSibling)

        XCTAssertTrue(
            windowDragHandleShouldCaptureHit(NSPoint(x: 180, y: 18), in: dragHandle, eventType: .leftMouseDown),
            "Subview mutations during hit testing should not crash or break drag-handle capture"
        )
    }

    func testDragHandleSiblingHitTestReentrancyDoesNotCrash() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 36))
        let dragHandle = NSView(frame: container.bounds)
        container.addSubview(dragHandle)

        let reentrantSibling = ReentrantSiblingView(frame: container.bounds)
        reentrantSibling.dragHandle = dragHandle
        container.addSubview(reentrantSibling)

        // The outer call enters the sibling walk, which calls
        // reentrantSibling.hitTest(), which re-enters
        // windowDragHandleShouldCaptureHit. Without the re-entrancy guard
        // this would trigger a Swift exclusive-access violation (SIGABRT).
        let outerResult = windowDragHandleShouldCaptureHit(
            NSPoint(x: 110, y: 18), in: dragHandle, eventType: .leftMouseDown
        )
        XCTAssertTrue(outerResult, "Outer call should still capture when sibling returns nil")
        XCTAssertEqual(
            reentrantSibling.reenteredResult, false,
            "Re-entrant call should bail out (return false) instead of crashing"
        )
    }

    func testDragHandleTopHitResolutionSurvivesSameWindowReentrancy() {
        let point = NSPoint(x: 180, y: 18)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 36),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        guard let contentView = window.contentView else {
            XCTFail("Expected content view")
            return
        }

        let container = NSView(frame: contentView.bounds)
        container.autoresizingMask = [.width, .height]
        contentView.addSubview(container)

        let dragHandle = ReentrantDragHandleView(frame: container.bounds)
        dragHandle.autoresizingMask = [.width, .height]
        container.addSubview(dragHandle)

        XCTAssertTrue(
            windowDragHandleShouldCaptureHit(point, in: dragHandle, eventType: .leftMouseDown, eventWindow: window),
            "Reentrant same-window top-hit resolution should not trigger exclusivity crashes"
        )
    }
}

#if DEBUG

@MainActor
final class DragOverlayRoutingPolicyPassiveMouseEventTests: XCTestCase {
    // Covers the WIN-1 perf fast path in WindowTerminalHostView.hitTest: passive
    // pointer notifications never satisfy isPortalDragEvent (only left/right/
    // otherMouseDragged do), so shouldPassThroughPortalHitTesting always
    // resolves to false for them regardless of pasteboard contents. This locks
    // that equivalence so the hitTest skip cannot silently diverge if either
    // policy function changes independently.
    func testPassiveEventTypesAreClassifiedAsPassive() {
        for eventType: NSEvent.EventType in [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate] {
            XCTAssertTrue(
                DragOverlayRoutingPolicy.isPassiveMouseEventType(eventType),
                "\(eventType) should be classified as a passive mouse event"
            )
        }
    }

    func testDragMotionEventTypesAreNotClassifiedAsPassive() {
        for eventType: NSEvent.EventType in [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            XCTAssertFalse(
                DragOverlayRoutingPolicy.isPassiveMouseEventType(eventType),
                "\(eventType) must not be classified as passive"
            )
        }
    }

    func testNilEventTypeIsNotClassifiedAsPassive() {
        XCTAssertFalse(DragOverlayRoutingPolicy.isPassiveMouseEventType(nil))
    }

    func testShouldPassThroughPortalHitTestingIsAlwaysFalseForPassiveEventTypesRegardlessOfPasteboardContents() {
        let relevantPasteboardTypes: [[NSPasteboard.PasteboardType]] = [
            [DragOverlayRoutingPolicy.bonsplitTabTransferType],
            [DragOverlayRoutingPolicy.sidebarTabReorderType],
        ]
        for eventType: NSEvent.EventType in [.mouseMoved, .mouseEntered, .mouseExited, .cursorUpdate] {
            for pasteboardTypes in relevantPasteboardTypes {
                XCTAssertFalse(
                    DragOverlayRoutingPolicy.shouldPassThroughPortalHitTesting(
                        pasteboardTypes: pasteboardTypes,
                        eventType: eventType
                    ),
                    "Passive event \(eventType) must never pass through portal hit-testing, " +
                    "even with relevant pasteboard types present -- this is what makes the " +
                    "pasteboard read skippable for these event types in WindowTerminalHostView.hitTest"
                )
            }
        }
    }
}

@MainActor
final class DraggableFolderHitTests: XCTestCase {
    func testFolderHitTestReturnsContainerWhenInsideBounds() {
        let folderView = DraggableFolderNSView(directory: "/tmp")
        folderView.frame = NSRect(x: 0, y: 0, width: 16, height: 16)

        guard let hit = folderView.hitTest(NSPoint(x: 8, y: 8)) else {
            XCTFail("Expected folder icon to capture inside hit")
            return
        }
        XCTAssertTrue(hit === folderView)
    }

    func testFolderHitTestReturnsNilOutsideBounds() {
        let folderView = DraggableFolderNSView(directory: "/tmp")
        folderView.frame = NSRect(x: 0, y: 0, width: 16, height: 16)

        XCTAssertNil(folderView.hitTest(NSPoint(x: 20, y: 8)))
    }

    func testFolderIconDisablesWindowMoveBehavior() {
        let folderView = DraggableFolderNSView(directory: "/tmp")
        XCTAssertFalse(folderView.mouseDownCanMoveWindow)
    }
}

@MainActor
final class TitlebarLeadingInsetPassthroughViewTests: XCTestCase {
    func testLeadingInsetViewDoesNotParticipateInHitTesting() {
        let view = TitlebarLeadingInsetPassthroughView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        XCTAssertNil(view.hitTest(NSPoint(x: 20, y: 10)))
    }

    func testLeadingInsetViewCannotMoveWindowViaMouseDown() {
        let view = TitlebarLeadingInsetPassthroughView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        XCTAssertFalse(view.mouseDownCanMoveWindow)
    }
}

@MainActor
final class FolderWindowMoveSuppressionTests: XCTestCase {
    private func makeWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
    }

    func testSuppressionDisablesMovableWindow() {
        let window = makeWindow()
        window.isMovable = true

        let previous = temporarilyDisableWindowDragging(window: window)

        XCTAssertEqual(previous, true)
        XCTAssertFalse(window.isMovable)
    }

    func testSuppressionPreservesAlreadyImmovableWindow() {
        let window = makeWindow()
        window.isMovable = false

        let previous = temporarilyDisableWindowDragging(window: window)

        XCTAssertEqual(previous, false)
        XCTAssertFalse(window.isMovable)
    }

    func testRestoreAppliesPreviousMovableState() {
        let window = makeWindow()
        window.isMovable = false

        restoreWindowDragging(window: window, previousMovableState: true)
        XCTAssertTrue(window.isMovable)

        restoreWindowDragging(window: window, previousMovableState: false)
        XCTAssertFalse(window.isMovable)
    }

    func testWindowDragSuppressionDepthLifecycle() {
        let window = makeWindow()
        XCTAssertEqual(windowDragSuppressionDepth(window: window), 0)
        XCTAssertFalse(isWindowDragSuppressed(window: window))

        XCTAssertEqual(beginWindowDragSuppression(window: window), 1)
        XCTAssertEqual(windowDragSuppressionDepth(window: window), 1)
        XCTAssertTrue(isWindowDragSuppressed(window: window))

        XCTAssertEqual(endWindowDragSuppression(window: window), 0)
        XCTAssertEqual(windowDragSuppressionDepth(window: window), 0)
        XCTAssertFalse(isWindowDragSuppressed(window: window))
    }

    func testWindowDragSuppressionIsReferenceCounted() {
        let window = makeWindow()
        XCTAssertEqual(beginWindowDragSuppression(window: window), 1)
        XCTAssertEqual(beginWindowDragSuppression(window: window), 2)
        XCTAssertEqual(windowDragSuppressionDepth(window: window), 2)
        XCTAssertTrue(isWindowDragSuppressed(window: window))

        XCTAssertEqual(endWindowDragSuppression(window: window), 1)
        XCTAssertEqual(windowDragSuppressionDepth(window: window), 1)
        XCTAssertTrue(isWindowDragSuppressed(window: window))

        XCTAssertEqual(endWindowDragSuppression(window: window), 0)
        XCTAssertEqual(windowDragSuppressionDepth(window: window), 0)
        XCTAssertFalse(isWindowDragSuppressed(window: window))
    }

    func testTemporaryWindowMovableEnableRestoresImmovableWindow() {
        let window = makeWindow()
        window.isMovable = false

        let previous = withTemporaryWindowMovableEnabled(window: window) {
            XCTAssertTrue(window.isMovable)
        }

        XCTAssertEqual(previous, false)
        XCTAssertFalse(window.isMovable)
    }

    func testTemporaryWindowMovableEnablePreservesMovableWindow() {
        let window = makeWindow()
        window.isMovable = true

        let previous = withTemporaryWindowMovableEnabled(window: window) {
            XCTAssertTrue(window.isMovable)
        }

        XCTAssertEqual(previous, true)
        XCTAssertTrue(window.isMovable)
    }
}

@MainActor
final class WindowMoveSuppressionHitPathTests: XCTestCase {
    private func makeWindowWithContentView() -> (NSWindow, NSView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = contentView
        return (window, contentView)
    }

    private func makeMouseEvent(type: NSEvent.EventType, location: NSPoint, window: NSWindow) -> NSEvent {
        guard let event = NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ) else {
            fatalError("Failed to create \(type) mouse event")
        }
        return event
    }

    func testSuppressionHitPathRecognizesFolderView() {
        let folderView = DraggableFolderNSView(directory: "/tmp")
        XCTAssertTrue(shouldSuppressWindowMoveForFolderDrag(hitView: folderView))
    }

    func testSuppressionHitPathRecognizesDescendantOfFolderView() {
        let folderView = DraggableFolderNSView(directory: "/tmp")
        let child = NSView(frame: .zero)
        folderView.addSubview(child)
        XCTAssertTrue(shouldSuppressWindowMoveForFolderDrag(hitView: child))
    }

    func testSuppressionHitPathIgnoresUnrelatedViews() {
        XCTAssertFalse(shouldSuppressWindowMoveForFolderDrag(hitView: NSView(frame: .zero)))
        XCTAssertFalse(shouldSuppressWindowMoveForFolderDrag(hitView: nil))
    }

    func testSuppressionEventPathRecognizesFolderHitInsideWindow() {
        let (window, contentView) = makeWindowWithContentView()
        window.isMovable = true
        let folderView = DraggableFolderNSView(directory: "/tmp")
        folderView.frame = NSRect(x: 10, y: 10, width: 16, height: 16)
        contentView.addSubview(folderView)

        let event = makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 14, y: 14), window: window)

        XCTAssertTrue(shouldSuppressWindowMoveForFolderDrag(window: window, event: event))
    }

    func testSuppressionEventPathRejectsNonFolderAndNonMouseDownEvents() {
        let (window, contentView) = makeWindowWithContentView()
        window.isMovable = true
        let plainView = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        contentView.addSubview(plainView)

        let down = makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 20, y: 20), window: window)
        XCTAssertFalse(shouldSuppressWindowMoveForFolderDrag(window: window, event: down))

        let dragged = makeMouseEvent(type: .leftMouseDragged, location: NSPoint(x: 20, y: 20), window: window)
        XCTAssertFalse(shouldSuppressWindowMoveForFolderDrag(window: window, event: dragged))
    }

    private final class MovabilityRecordingView: NSView {
        var movableDuringMouseDown: Bool?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            movableDuringMouseDown = window?.isMovable
        }
    }

    private struct MovabilityRecordingRepresentable: NSViewRepresentable {
        let view: MovabilityRecordingView
        func makeNSView(context: Context) -> MovabilityRecordingView { view }
        func updateNSView(_ nsView: MovabilityRecordingView, context: Context) {}
    }

    /// The click only reaches the recorder once the window is on screen and key;
    /// an unshown window drops it before hit-testing.
    private func movabilityDuringMouseDown(
        contentView: (MovabilityRecordingView) -> NSView
    ) -> (during: Bool?, after: Bool) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        let recorder = MovabilityRecordingView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        window.contentView = contentView(recorder)
        window.isMovable = true
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        window.sendEvent(makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 160, y: 90), window: window))
        return (recorder.movableDuringMouseDown, window.isMovable)
    }

    /// A movable main window must not let a plain click start a native window drag:
    /// the sidebar resizer band moved the window instead of resizing the sidebar.
    func testMainWindowMouseDownDispatchKeepsWindowImmovableThenRestoresMovable() {
        let result = movabilityDuringMouseDown { recorder in
            MainWindowHostingView(rootView: MovabilityRecordingRepresentable(view: recorder))
        }
        XCTAssertEqual(result.during, false)
        XCTAssertTrue(result.after)
    }

    /// Other windows (Settings, Debug windows) keep native window dragging.
    func testNonMainWindowMouseDownDispatchLeavesWindowMovable() {
        let result = movabilityDuringMouseDown { recorder in
            let container = NSView(frame: recorder.frame)
            container.addSubview(recorder)
            return container
        }
        XCTAssertEqual(result.during, true)
        XCTAssertTrue(result.after)
    }
}

@MainActor
final class MarkdownPanelPointerObserverViewTests: XCTestCase {
    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func makeMouseEvent(
        type: NSEvent.EventType,
        location: NSPoint,
        window: NSWindow,
        eventNumber: Int = 1
    ) -> NSEvent {
        guard let event = NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: 1,
            pressure: 1.0
        ) else {
            fatalError("Expected to create mouse event")
        }
        return event
    }

    func testObserverTriggersFocusForVisibleLeftClickInsideBounds() {
        let window = makeWindow()
        defer { window.orderOut(nil) }
        guard let contentView = window.contentView else {
            XCTFail("Expected content view")
            return
        }

        let overlay = MarkdownPanelPointerObserverView(frame: contentView.bounds)
        overlay.autoresizingMask = [.width, .height]
        let focusExpectation = expectation(description: "observer forwards focus callback")
        var pointerDownCount = 0
        overlay.onPointerDown = {
            pointerDownCount += 1
            focusExpectation.fulfill()
        }
        contentView.addSubview(overlay)

        _ = overlay.handleEventIfNeeded(
            makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 60, y: 60), window: window)
        )
        wait(for: [focusExpectation], timeout: 1.0)

        XCTAssertEqual(pointerDownCount, 1)
    }

    func testObserverIgnoresOutsideOrForeignWindowClicks() {
        let window = makeWindow()
        defer { window.orderOut(nil) }
        let otherWindow = makeWindow()
        defer { otherWindow.orderOut(nil) }
        guard let contentView = window.contentView else {
            XCTFail("Expected content view")
            return
        }

        let overlay = MarkdownPanelPointerObserverView(frame: contentView.bounds)
        overlay.autoresizingMask = [.width, .height]
        let noFocusExpectation = expectation(description: "observer ignores invalid clicks")
        noFocusExpectation.isInverted = true
        var pointerDownCount = 0
        overlay.onPointerDown = {
            pointerDownCount += 1
            noFocusExpectation.fulfill()
        }
        contentView.addSubview(overlay)

        _ = overlay.handleEventIfNeeded(
            makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 400, y: 400), window: window)
        )
        _ = overlay.handleEventIfNeeded(
            makeMouseEvent(type: .leftMouseDown, location: NSPoint(x: 60, y: 60), window: otherWindow, eventNumber: 2)
        )
        _ = overlay.handleEventIfNeeded(
            makeMouseEvent(type: .leftMouseDragged, location: NSPoint(x: 60, y: 60), window: window, eventNumber: 3)
        )
        wait(for: [noFocusExpectation], timeout: 0.1)

        XCTAssertEqual(pointerDownCount, 0)
    }

    func testObserverDoesNotParticipateInHitTesting() {
        let overlay = MarkdownPanelPointerObserverView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertNil(overlay.hitTest(NSPoint(x: 40, y: 30)))
    }
}

@MainActor
final class AppIconAndFlashStyleTests: XCTestCase {
    func testNavigationFlashUsesNonNotificationPresentation() {
        XCTAssertNotEqual(
            WorkspaceAttentionCoordinator.flashStyle(for: .navigation),
            WorkspaceAttentionCoordinator.flashStyle(for: .notificationArrival)
        )
    }

    func testNavigationFlashUsesNonNeutralAccent() {
        XCTAssertEqual(
            WorkspaceAttentionCoordinator.flashStyle(for: .navigation).accent,
            .navigationTeal
        )
    }
}
#endif

@MainActor
final class TitlebarChromeDragTargetTests: XCTestCase {
    /// Regression: the update pill's NSPopover hosts pure-SwiftUI content via
    /// NSHostingController, and AppKit installs that hosting view as the popover
    /// window's own contentView. SwiftUI buttons are not NSViews, so every click
    /// inside the popover hit-tests to exactly contentView — which the chrome-drag
    /// fallback in programa_sendEvent classified as unclaimed titlebar background,
    /// swallowing the click as a window drag. The "Install and Relaunch" button
    /// was unclickable in every release carrying that fallback (0.4.249+).
    func testPopoverHostedSwiftUIContentIsNotChromeDragTarget() throws {
        _ = NSApplication.shared

        let anchorWindow = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 200, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let anchor = NSView(frame: NSRect(x: 50, y: 40, width: 20, height: 20))
        anchorWindow.contentView?.addSubview(anchor)
        anchorWindow.orderFront(nil)

        let hosting = NSHostingController(rootView: AnyView(
            VStack(spacing: 8) {
                Text("Update Available")
                Button("Install and Relaunch") {}
            }
            .padding(16)
        ))
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.animates = false
        popover.contentViewController = hosting
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        defer {
            popover.performClose(nil)
            anchorWindow.orderOut(nil)
        }

        let popoverWindow = try XCTUnwrap(hosting.view.window)
        let contentView = try XCTUnwrap(popoverWindow.contentView)

        // Precondition of the bug: a click in the middle of the popover content
        // (where the button renders) bottoms out at the contentView itself.
        let mid = NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        let hit = try XCTUnwrap(
            contentView.hitTest(contentView.convert(mid, to: contentView.superview))
        )
        XCTAssertTrue(
            hit === contentView,
            "expected popover-hosted SwiftUI content to hit-test to the hosting contentView"
        )

        XCTAssertFalse(
            NSWindow.programaIsTitlebarBackgroundDragTarget(hit, in: popoverWindow),
            "clicks inside popover-hosted SwiftUI content must reach its buttons, not start a chrome drag"
        )
    }

    /// The fallback must keep serving the main window's dead chrome sliver.
    func testMainWindowContentViewRemainsChromeDragTarget() throws {
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        let hosting = MainWindowHostingView(rootView: AnyView(EmptyView()))
        window.contentView = hosting

        XCTAssertTrue(
            NSWindow.programaIsTitlebarBackgroundDragTarget(hosting, in: window),
            "main-window dead chrome must still qualify for the drag fallback"
        )
    }
}

// #307 regression: SwiftUI's safe-area observation in any NSHostingView recurses
// through invalidateSafeAreaInsets -> setNeedsUpdateConstraints on ambient display
// events until AppKit's layout-loop guard kills the app. #308 fixed
// MainWindowHostingView, and the bonsplit pane hosts needed the same explicit fix
// (51b2545d2e) — the opt-out does not cascade between hosting views. These assert
// the sibling hosts that live in the same window's safe-area chain stay opted out.
@MainActor
final class HostingViewSafeAreaRegionsTests: XCTestCase {

    func testNativeGlassContentHostOptsOutOfSafeAreaObservation() {
        let coordinator = ProgramaNativeGlassContentHost<Text>.Coordinator(content: Text("glass"))
        XCTAssertTrue(
            coordinator.hostingView.safeAreaRegions.isEmpty,
            "glass overlay hosts must not observe safe-area changes (#307)"
        )
    }
}
