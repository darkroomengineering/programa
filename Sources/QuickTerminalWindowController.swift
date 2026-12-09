import AppKit
import Bonsplit
import Carbon.HIToolbox

private final class QuickTerminalPanel: NSPanel {
    var onEscapeKey: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.keyCode == 53,
           event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .function, .numericPad])
            .isEmpty,
           QuickTerminalWindowController.shared.shouldHideOnEscape() {
            onEscapeKey?()
            return
        }
        super.sendEvent(event)
    }
}

private final class QuickTerminalContainerView: NSView {
    private let borderLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 10
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        layer?.addSublayer(borderLayer)
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        let bg = GhosttyApp.shared.defaultBackgroundColor
        let opacity = GhosttyApp.shared.effectiveTerminalBackgroundOpacity
        layer?.backgroundColor = bg.withAlphaComponent(opacity).cgColor
        borderLayer.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
    }
}

@MainActor
private final class QuickTerminalGlobalHotkeyManager {
    nonisolated private static let hotKeySignature: OSType = 0x50524751 // "PRGQ"
    nonisolated private static let hotKeyIDValue: UInt32 = 1

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var shortcutObserver: NSObjectProtocol?
    private let onTrigger: @MainActor () -> Void

    init(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
    }

    func start() {
        installHandlerIfNeeded()
        if shortcutObserver == nil {
            shortcutObserver = NotificationCenter.default.addObserver(
                forName: KeyboardShortcutSettings.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reregister()
                }
            }
        }
        reregister()
    }

    func stop() {
        unregisterHotKey()
        if let shortcutObserver {
            NotificationCenter.default.removeObserver(shortcutObserver)
            self.shortcutObserver = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    func reregister() {
        unregisterHotKey()
        let shortcut = KeyboardShortcutSettings.shortcut(for: .toggleQuickTerminal)
        guard !shortcut.isUnbound, !shortcut.hasChord else { return }
        guard let (keyCode, modifiers) = Self.carbonKeyAndModifiers(for: shortcut.firstStroke) else {
            return
        }

        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyIDValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRef = ref
#if DEBUG
            dlog("quickTerminal.hotkey.registered key=\(shortcut.displayString)")
#endif
        } else {
#if DEBUG
            dlog("quickTerminal.hotkey.registerFailed status=\(status) key=\(shortcut.displayString)")
#endif
        }
    }

    private func unregisterHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr,
                  hotKeyID.signature == QuickTerminalGlobalHotkeyManager.hotKeySignature,
                  hotKeyID.id == QuickTerminalGlobalHotkeyManager.hotKeyIDValue else {
                return OSStatus(eventNotHandledErr)
            }
            let manager = Unmanaged<QuickTerminalGlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    manager.onTrigger()
                }
            }
            return noErr
        }
        InstallApplicationEventHandler(
            callback,
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )
    }

    private static func carbonKeyAndModifiers(for stroke: ShortcutStroke) -> (UInt32, UInt32)? {
        guard let keyCode = carbonKeyCode(for: stroke.key) else { return nil }
        var modifiers: UInt32 = 0
        if stroke.command { modifiers |= UInt32(cmdKey) }
        if stroke.shift { modifiers |= UInt32(shiftKey) }
        if stroke.option { modifiers |= UInt32(optionKey) }
        if stroke.control { modifiers |= UInt32(controlKey) }
        guard modifiers != 0 else { return nil }
        return (keyCode, modifiers)
    }

    private static func carbonKeyCode(for key: String) -> UInt32? {
        switch key.lowercased() {
        case "a": return UInt32(kVK_ANSI_A)
        case "b": return UInt32(kVK_ANSI_B)
        case "c": return UInt32(kVK_ANSI_C)
        case "d": return UInt32(kVK_ANSI_D)
        case "e": return UInt32(kVK_ANSI_E)
        case "f": return UInt32(kVK_ANSI_F)
        case "g": return UInt32(kVK_ANSI_G)
        case "h": return UInt32(kVK_ANSI_H)
        case "i": return UInt32(kVK_ANSI_I)
        case "j": return UInt32(kVK_ANSI_J)
        case "k": return UInt32(kVK_ANSI_K)
        case "l": return UInt32(kVK_ANSI_L)
        case "m": return UInt32(kVK_ANSI_M)
        case "n": return UInt32(kVK_ANSI_N)
        case "o": return UInt32(kVK_ANSI_O)
        case "p": return UInt32(kVK_ANSI_P)
        case "q": return UInt32(kVK_ANSI_Q)
        case "r": return UInt32(kVK_ANSI_R)
        case "s": return UInt32(kVK_ANSI_S)
        case "t": return UInt32(kVK_ANSI_T)
        case "u": return UInt32(kVK_ANSI_U)
        case "v": return UInt32(kVK_ANSI_V)
        case "w": return UInt32(kVK_ANSI_W)
        case "x": return UInt32(kVK_ANSI_X)
        case "y": return UInt32(kVK_ANSI_Y)
        case "z": return UInt32(kVK_ANSI_Z)
        case "0": return UInt32(kVK_ANSI_0)
        case "1": return UInt32(kVK_ANSI_1)
        case "2": return UInt32(kVK_ANSI_2)
        case "3": return UInt32(kVK_ANSI_3)
        case "4": return UInt32(kVK_ANSI_4)
        case "5": return UInt32(kVK_ANSI_5)
        case "6": return UInt32(kVK_ANSI_6)
        case "7": return UInt32(kVK_ANSI_7)
        case "8": return UInt32(kVK_ANSI_8)
        case "9": return UInt32(kVK_ANSI_9)
        case "`": return UInt32(kVK_ANSI_Grave)
        case "-": return UInt32(kVK_ANSI_Minus)
        case "=": return UInt32(kVK_ANSI_Equal)
        case "[": return UInt32(kVK_ANSI_LeftBracket)
        case "]": return UInt32(kVK_ANSI_RightBracket)
        case "\\": return UInt32(kVK_ANSI_Backslash)
        case ";": return UInt32(kVK_ANSI_Semicolon)
        case "'": return UInt32(kVK_ANSI_Quote)
        case ",": return UInt32(kVK_ANSI_Comma)
        case ".": return UInt32(kVK_ANSI_Period)
        case "/": return UInt32(kVK_ANSI_Slash)
        case " ": return UInt32(kVK_Space)
        case "\r": return UInt32(kVK_Return)
        case "\t": return UInt32(kVK_Tab)
        case "←": return UInt32(kVK_LeftArrow)
        case "→": return UInt32(kVK_RightArrow)
        case "↑": return UInt32(kVK_UpArrow)
        case "↓": return UInt32(kVK_DownArrow)
        default: return nil
        }
    }
}

@MainActor
final class QuickTerminalWindowController: NSObject, NSWindowDelegate {
    static let shared = QuickTerminalWindowController()

    private static let animationDuration: TimeInterval = 0.18
    private static let heightFraction: CGFloat = 0.42
    private static let minimumHeight: CGFloat = 320

    private lazy var hotkeyManager = QuickTerminalGlobalHotkeyManager { [weak self] in
        self?.toggle()
    }

    private var panel: QuickTerminalPanel?
    private var containerView: QuickTerminalContainerView?
    private var terminalSurface: TerminalSurface?
    private var quickTabId = UUID()
    private var previouslyActiveApp: NSRunningApplication?
    private var isAnimatingHide = false

    var panelWindow: NSWindow? { panel }

    var isVisible: Bool {
        panel?.isVisible == true && !isAnimatingHide
    }

    func startGlobalHotkeyMonitoring() {
        hotkeyManager.start()
    }

    func stopGlobalHotkeyMonitoring() {
        hotkeyManager.stop()
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previouslyActiveApp = frontmost
        }

        let panel = ensurePanel()
        let surface = ensureTerminalSurface(in: panel)
        containerView?.updateAppearance()

        let targetFrame = dropdownFrame(for: preferredScreen())
        let startFrame = NSRect(
            x: targetFrame.minX,
            y: targetFrame.maxY,
            width: targetFrame.width,
            height: targetFrame.height
        )

        isAnimatingHide = false
        panel.setFrame(startFrame, display: false)
        panel.alphaValue = 0

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        surface.hostedView.setVisibleInUI(true)
        surface.hostedView.setActive(true)
        surface.setFocus(true)
        panel.makeFirstResponder(surface.hostedView.surfaceView)
        surface.hostedView.ensureFocus(for: quickTabId, surfaceId: surface.id)

#if DEBUG
        dlog("quickTerminal.show frame=\(NSStringFromRect(targetFrame))")
#endif

        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.animationDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1
        }
    }

    func hide(restorePreviousApp: Bool = true) {
        guard let panel, panel.isVisible, !isAnimatingHide else { return }
        isAnimatingHide = true

        terminalSurface?.setFocus(false)
        terminalSurface?.hostedView.setActive(false)

        let endFrame = NSRect(
            x: panel.frame.minX,
            y: panel.frame.maxY,
            width: panel.frame.width,
            height: panel.frame.height
        )

#if DEBUG
        dlog("quickTerminal.hide")
#endif

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.animationDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isAnimatingHide else { return }
                self.isAnimatingHide = false
                self.panel?.orderOut(nil)
                self.terminalSurface?.hostedView.setVisibleInUI(false)
                if restorePreviousApp {
                    let appToRestore = self.previouslyActiveApp
                    self.previouslyActiveApp = nil
                    if let appToRestore, !appToRestore.isTerminated {
                        appToRestore.activate()
                    }
                }
            }
        })
    }

    func shouldHideOnEscape() -> Bool {
        terminalSurface?.searchState == nil
    }

    func surface(matching surfaceId: UUID) -> TerminalSurface? {
        guard let terminalSurface, terminalSurface.id == surfaceId else { return nil }
        return terminalSurface
    }

    func handleSurfaceClose(surfaceId: UUID) -> Bool {
        guard let terminalSurface, terminalSurface.id == surfaceId else { return false }
        terminalSurface.setFocus(false)
        terminalSurface.hostedView.setActive(false)
        terminalSurface.hostedView.setVisibleInUI(false)
        terminalSurface.hostedView.removeFromSuperview()
        self.terminalSurface = nil
        quickTabId = UUID()
        if let panel, panel.isVisible {
            isAnimatingHide = false
            panel.orderOut(nil)
        }
        if let appToRestore = previouslyActiveApp, !appToRestore.isTerminated {
            previouslyActiveApp = nil
            appToRestore.activate()
        }
        return true
    }

    func shutdown() {
        stopGlobalHotkeyMonitoring()
        if let terminalSurface {
            terminalSurface.setFocus(false)
            terminalSurface.hostedView.setActive(false)
            terminalSurface.hostedView.setVisibleInUI(false)
            terminalSurface.hostedView.removeFromSuperview()
            self.terminalSurface = nil
        }
        panel?.orderOut(nil)
        panel = nil
        containerView = nil
        previouslyActiveApp = nil
        isAnimatingHide = false
    }

    private func ensurePanel() -> QuickTerminalPanel {
        if let panel { return panel }

        let initialFrame = dropdownFrame(for: preferredScreen())
        let panel = QuickTerminalPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = String(localized: "quickTerminal.windowTitle", defaultValue: "Quick Terminal")
        panel.identifier = NSUserInterfaceItemIdentifier("programa.quickTerminal")
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onEscapeKey = { [weak self] in
            self?.hide()
        }

        let container = QuickTerminalContainerView(frame: NSRect(origin: .zero, size: initialFrame.size))
        container.autoresizingMask = [.width, .height]
        panel.contentView = container

        self.panel = panel
        self.containerView = container
        return panel
    }

    private func ensureTerminalSurface(in panel: QuickTerminalPanel) -> TerminalSurface {
        if let terminalSurface {
            if terminalSurface.hostedView.superview !== containerView, let containerView {
                mountHostedView(terminalSurface.hostedView, in: containerView)
            }
            return terminalSurface
        }

        let surface = TerminalSurface(
            tabId: quickTabId,
            context: GHOSTTY_SURFACE_CONTEXT_WINDOW,
            configTemplate: nil,
            workingDirectory: NSHomeDirectory()
        )
        if let containerView {
            mountHostedView(surface.hostedView, in: containerView)
        }
        self.terminalSurface = surface
        return surface
    }

    private func mountHostedView(_ hostedView: NSView, in container: NSView) {
        hostedView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hostedView)
        NSLayoutConstraint.activate([
            hostedView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hostedView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            hostedView.topAnchor.constraint(equalTo: container.topAnchor),
            hostedView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    private func preferredScreen() -> NSScreen {
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    private func dropdownFrame(for screen: NSScreen) -> NSRect {
        let visibleFrame = screen.visibleFrame
        let desiredHeight = round(visibleFrame.height * Self.heightFraction)
        let height = min(max(Self.minimumHeight, desiredHeight), visibleFrame.height)
        return NSRect(
            x: visibleFrame.minX,
            y: visibleFrame.maxY - height,
            width: visibleFrame.width,
            height: height
        )
    }
}
