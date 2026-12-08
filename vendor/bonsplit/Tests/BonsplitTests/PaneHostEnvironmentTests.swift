import AppKit
import SwiftUI
import XCTest
@testable import Bonsplit

/// A new split defers its initial divider position to the next run loop turn.
/// If the window closes first, that deferred work used to lay out the split's
/// pane hosts after they had left `BonsplitView`, and their views trapped on
/// `@Environment(BonsplitController.self)` (macOS 27 crash upstream).
@MainActor
final class PaneHostEnvironmentTests: XCTestCase {
    func testSplitTornDownBeforeDeferredDividerApply() throws {
        _ = NSApplication.shared
        let controller = BonsplitController()
        controller.createTab(title: "First")
        let hostingView = NSHostingView(rootView:
            BonsplitView(controller: controller) { _, _ in Color.clear } emptyPane: { _ in Color.clear }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }
        let contentView = try XCTUnwrap(window.contentView)
        hostingView.frame = contentView.bounds
        hostingView.autoresizingMask = [.width, .height]
        contentView.addSubview(hostingView)
        window.makeKeyAndOrderFront(nil)
        contentView.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let firstPane = try XCTUnwrap(controller.focusedPaneId)
        _ = try XCTUnwrap(controller.splitPane(firstPane, orientation: .horizontal))
        // Mount the split; makeSplitView queues its initial divider apply for
        // a later turn. Step the run loop one source at a time and stop as
        // soon as the split view exists.
        window.displayIfNeeded()
        contentView.layoutSubtreeIfNeeded()
        var mounted = Self.firstSplitView(in: hostingView)
        for _ in 0..<200 where mounted == nil {
            CFRunLoopRunInMode(.defaultMode, 0.005, true)
            contentView.layoutSubtreeIfNeeded()
            mounted = Self.firstSplitView(in: hostingView)
        }
        let splitView = try XCTUnwrap(mounted)

        // Tear the window down before that turn, the way a window closes
        // right after a split.
        hostingView.removeFromSuperview()
        window.close()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        XCTAssertNil(splitView.window)
    }

    /// Pane hosts must stay siblings however deep the split chain is. SwiftUI
    /// walks every nested host when it rebuilds the key view loop, so one host
    /// per split level froze the main thread on a deep restored layout.
    func testDeepSplitChainNeverNestsPaneHosts() throws {
        _ = NSApplication.shared
        let controller = BonsplitController()
        controller.createTab(title: "Base")
        var target = try XCTUnwrap(controller.focusedPaneId)
        let depth = 16
        for _ in 1..<depth {
            target = try XCTUnwrap(controller.splitPane(target, orientation: .vertical))
        }

        let hostingView = NSHostingView(rootView:
            BonsplitView(controller: controller) { _, _ in Color.clear } emptyPane: { _ in Color.clear }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 1200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }
        let contentView = try XCTUnwrap(window.contentView)
        hostingView.frame = contentView.bounds
        hostingView.autoresizingMask = [.width, .height]
        contentView.addSubview(hostingView)
        window.makeKeyAndOrderFront(nil)
        contentView.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        contentView.layoutSubtreeIfNeeded()

        var splitViews = 0
        var deepestHostNesting = 0
        Self.walk(hostingView, hostAncestors: 0) { view, hostAncestors in
            if view is NSSplitView { splitViews += 1 }
            if Self.isHostingView(view) {
                deepestHostNesting = max(deepestHostNesting, hostAncestors + 1)
            }
        }
        XCTAssertEqual(splitViews, depth - 1)
        // The root host and the pane hosts under it: no pane host sits inside another.
        XCTAssertLessThanOrEqual(deepestHostNesting, 2)
    }

    private static func isHostingView(_ view: NSView) -> Bool {
        String(describing: type(of: view)).contains("NSHostingView")
    }

    private static func firstSplitView(in root: NSView) -> NSSplitView? {
        if let split = root as? NSSplitView { return split }
        for subview in root.subviews {
            if let match = firstSplitView(in: subview) { return match }
        }
        return nil
    }

    private static func walk(_ view: NSView, hostAncestors: Int, visit: (NSView, Int) -> Void) {
        visit(view, hostAncestors)
        let nested = hostAncestors + (isHostingView(view) ? 1 : 0)
        for subview in view.subviews {
            walk(subview, hostAncestors: nested, visit: visit)
        }
    }
}
