import XCTest
import AppKit
import SwiftUI

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class DetailTitlebarBackdropTests: XCTestCase {
    // MARK: - DetailTitlebarBackdropPolicy

    func testEffectiveTerminalColorPrefersOverrideThenResolvedDefaultThenFallbackDark() {
        let overrideColor = NSColor(srgbRed: 0.08, green: 0.10, blue: 0.12, alpha: 1.0)
        let defaultLight = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
        let fallbackDark = NSColor(srgbRed: 0.153, green: 0.157, blue: 0.133, alpha: 1.0)

        XCTAssertEqual(
            DetailTitlebarBackdropPolicy.effectiveTerminalColor(
                surfaceOverride: overrideColor,
                defaultBackground: defaultLight,
                fallbackDark: fallbackDark
            ),
            overrideColor
        )
        XCTAssertEqual(
            DetailTitlebarBackdropPolicy.effectiveTerminalColor(
                surfaceOverride: nil,
                defaultBackground: defaultLight,
                fallbackDark: fallbackDark
            ),
            defaultLight
        )
        XCTAssertEqual(
            DetailTitlebarBackdropPolicy.effectiveTerminalColor(
                surfaceOverride: nil,
                defaultBackground: .windowBackgroundColor,
                fallbackDark: fallbackDark
            ),
            fallbackDark
        )
    }

    func testResolveDarkTerminalInLightModeUsesDarkAquaAndOpaqueBaseFill() throws {
        let darkTerminal = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.12, alpha: 1.0)
        let spec = DetailTitlebarBackdropPolicy.resolve(
            terminalColor: darkTerminal,
            terminalOpacity: 1.0,
            isWholeWindowGlass: false,
            isFullScreen: false
        )

        XCTAssertTrue(spec.isDark)
        XCTAssertEqual(spec.appearanceName, .darkAqua)
        let baseFill = try XCTUnwrap(spec.baseFillColor)
        XCTAssertEqual(baseFill.alphaComponent, 1.0, accuracy: 0.001)
        XCTAssertEqual(spec.hoverMaterial, .hudWindow)
        XCTAssertGreaterThan(spec.hoverTintColor.alphaComponent, 0.0)
    }

    func testResolveLightTerminalUsesAquaAndHeaderMaterial() throws {
        let lightTerminal = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.94, alpha: 1.0)
        let spec = DetailTitlebarBackdropPolicy.resolve(
            terminalColor: lightTerminal,
            terminalOpacity: 1.0,
            isWholeWindowGlass: false,
            isFullScreen: false
        )

        XCTAssertFalse(spec.isDark)
        XCTAssertEqual(spec.appearanceName, .aqua)
        let baseFill = try XCTUnwrap(spec.baseFillColor)
        XCTAssertEqual(baseFill.alphaComponent, 1.0, accuracy: 0.001)
        XCTAssertEqual(spec.hoverMaterial, .headerView)
        XCTAssertGreaterThan(spec.hoverTintColor.alphaComponent, 0.0)
    }

    func testResolveTranslucentTerminalPreservesConfiguredAlpha() throws {
        let darkTerminal = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1.0)
        let spec = DetailTitlebarBackdropPolicy.resolve(
            terminalColor: darkTerminal,
            terminalOpacity: 0.72,
            isWholeWindowGlass: false,
            isFullScreen: false
        )

        let baseFill = try XCTUnwrap(spec.baseFillColor)
        XCTAssertEqual(baseFill.alphaComponent, 0.72, accuracy: 0.001)
    }

    func testResolveWholeWindowGlassAndFullScreenOmitBaseFill() {
        let darkTerminal = NSColor(srgbRed: 0.05, green: 0.05, blue: 0.06, alpha: 1.0)

        let glassSpec = DetailTitlebarBackdropPolicy.resolve(
            terminalColor: darkTerminal,
            terminalOpacity: 1.0,
            isWholeWindowGlass: true,
            isFullScreen: false
        )
        XCTAssertNil(glassSpec.baseFillColor)
        XCTAssertEqual(glassSpec.appearanceName, .darkAqua)

        let fullScreenSpec = DetailTitlebarBackdropPolicy.resolve(
            terminalColor: darkTerminal,
            terminalOpacity: 1.0,
            isWholeWindowGlass: false,
            isFullScreen: true
        )
        XCTAssertNil(fullScreenSpec.baseFillColor)
    }

    // MARK: - DetailTitlebarHoverState

    func testHoverStateTransitions() {
        var state = DetailTitlebarHoverState()
        XCTAssertFalse(state.showsHoverBlur)
        XCTAssertEqual(state.targetHoverAlpha, 0.0)

        // Focused window, pointer away
        state.isWindowKey = true
        state.isPointerInsideHeader = false
        XCTAssertFalse(state.showsHoverBlur)
        XCTAssertEqual(state.targetHoverAlpha, 0.0)

        // Focused window, pointer hovering header
        state.isPointerInsideHeader = true
        XCTAssertTrue(state.showsHoverBlur)
        XCTAssertEqual(state.targetHoverAlpha, 1.0)

        // Mouse exit
        state.isPointerInsideHeader = false
        XCTAssertFalse(state.showsHoverBlur)
        XCTAssertEqual(state.targetHoverAlpha, 0.0)

        // Resign key while pointer inside
        state.isPointerInsideHeader = true
        state.isWindowKey = false
        XCTAssertFalse(state.showsHoverBlur)
        XCTAssertEqual(state.targetHoverAlpha, 0.0)

        // Fullscreen suppresses hover blur even while focused + hovering
        state.isWindowKey = true
        state.isFullScreen = true
        XCTAssertFalse(state.showsHoverBlur)
        XCTAssertEqual(state.targetHoverAlpha, 0.0)
    }

    // MARK: - DetailTitlebarBackdropView

    func testBackdropViewPassesThroughHitTestsAndTracksAppearanceAndHover() {
        _ = NSApplication.shared
        let savedAppAppearance = NSApp.appearance
        NSApp.appearance = nil
        defer { NSApp.appearance = savedAppAppearance }

        let backdrop = DetailTitlebarBackdropView(frame: NSRect(x: 0, y: 0, width: 640, height: 40))
        backdrop.layoutSubtreeIfNeeded()

        XCTAssertNil(backdrop.hitTest(NSPoint(x: 120, y: 20)))
        XCTAssertEqual(backdrop.hoverContainerAlphaForTesting, 0.0, accuracy: 0.001)

        backdrop.updateAppearance(
            terminalColor: NSColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0),
            terminalOpacity: 1.0,
            isWholeWindowGlass: false
        )
        XCTAssertEqual(backdrop.appearance?.name, .darkAqua)
        XCTAssertEqual(backdrop.hoverVisualEffectAppearanceNameForTesting, .darkAqua)
        XCTAssertEqual(backdrop.hoverContainerAlphaForTesting, 0.0, accuracy: 0.001)

        backdrop.setHoverStateForTesting(isWindowKey: true, isPointerInsideHeader: true, animated: false)
        XCTAssertEqual(backdrop.hoverContainerAlphaForTesting, 1.0, accuracy: 0.001)

        backdrop.setHoverStateForTesting(isWindowKey: true, isPointerInsideHeader: false, animated: false)
        XCTAssertEqual(backdrop.hoverContainerAlphaForTesting, 0.0, accuracy: 0.001)

        backdrop.setHoverStateForTesting(isWindowKey: false, isPointerInsideHeader: true, animated: false)
        XCTAssertEqual(backdrop.hoverContainerAlphaForTesting, 0.0, accuracy: 0.001)
    }

    // MARK: - MainSidebarSplitViewController & MainWindowToolbar Integration

    func testSplitViewControllerAndToolbarKeepTransparentBorderlessTitlebarWithoutAccessories() throws {
        _ = NSApplication.shared
        let controller = MainSidebarSplitViewController(
            sidebar: AnyView(Color.clear),
            content: AnyView(Color.clear)
        )

        XCTAssertEqual(controller.sidebarItem.titlebarSeparatorStyle, .none)
        XCTAssertEqual(controller.contentItem.titlebarSeparatorStyle, .none)

        let contentSuperview = try XCTUnwrap(controller.contentHost.superview)
        let backdropIndex = try XCTUnwrap(contentSuperview.subviews.firstIndex(of: controller.detailTitlebarBackdropView))
        let contentIndex = try XCTUnwrap(contentSuperview.subviews.firstIndex(of: controller.contentHost))
        XCTAssertLessThan(backdropIndex, contentIndex)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            window.toolbar = nil
            window.orderOut(nil)
            window.close()
        }

        let root = NSView(frame: window.contentRect(forFrameRect: window.frame))
        controller.view.frame = root.bounds
        controller.view.autoresizingMask = [.width, .height]
        root.addSubview(controller.view)
        window.contentView = root
        window.titlebarAppearsTransparent = false

        MainWindowToolbar.installIfNeeded(on: window)

        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titlebarSeparatorStyle, .none)
        XCTAssertTrue(window.titlebarAccessoryViewControllers.isEmpty)
        XCTAssertTrue(DetailTitlebarBackdropView.backdrop(for: window) === controller.detailTitlebarBackdropView)
    }
}
