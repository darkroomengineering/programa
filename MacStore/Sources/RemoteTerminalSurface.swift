import AppKit
import GhosttyKit

/// Ghostty owns the grid and key encoding. The remote session owns both byte streams.
@MainActor
final class RemoteTerminalSurface: NSView, NSUserInterfaceValidations {
    var allowsPaste = false
    var onInput: (Data) -> Void = { _ in }
    var onResize: (Int, Int) -> Void = { _, _ in } {
        didSet { reportGridSize(force: true) }
    }
    var isReady: Bool { surface != nil }

    private static let initialized = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) == GHOSTTY_SUCCESS
    private var app: ghostty_app_t?
    private var config: ghostty_config_t?
    private var surface: ghostty_surface_t?
    private var columns = 0
    private var rows = 0
    private let callbacks = Callbacks()

    /// C may wake the host or write borrowed bytes on the I/O thread.
    private final class Callbacks: Sendable {
        let wake = DispatchSource.makeUserDataAddSource(queue: .main)
        @MainActor weak var view: RemoteTerminalSurface?

        func input(_ data: Data) {
            DispatchQueue.main.async { [weak self] in
                guard let view = self?.view, view.isReady else { return }
                view.onInput(data)
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        callbacks.view = self
        callbacks.wake.setEventHandler { [weak self] in
            guard let self, let app = self.app else { return }
            ghostty_app_tick(app)
        }
        callbacks.wake.resume()
        createSurface()
        updateBackingSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func createSurface() {
        guard Self.initialized, let config = ghostty_config_new() else { return }
        self.config = config
        // The remote renderer has no host key bindings or local config files.
        let settings = "keybind = clear\n"
        settings.withCString { ghostty_config_load_string(config, $0, UInt(settings.utf8.count), "remote-terminal") }
        ghostty_config_finalize(config)

        let context = Unmanaged.passUnretained(callbacks).toOpaque()
        var runtime = ghostty_runtime_config_s(
            userdata: context,
            supports_selection_clipboard: false,
            wakeup_cb: { @Sendable pointer in
                guard let pointer else { return }
                Unmanaged<Callbacks>.fromOpaque(pointer).takeUnretainedValue().wake.add(data: 1)
            },
            action_cb: { @Sendable _, _, _ in false },
            read_clipboard_cb: { @Sendable _, _, _, _, _, _ in GHOSTTY_CLIPBOARD_READ_UNSUPPORTED },
            confirm_read_clipboard_cb: { @Sendable _, _, _, _ in },
            write_clipboard_cb: { @Sendable _, _, _, _, _ in },
            close_surface_cb: nil,
            tmux_control_cb: nil
        )
        guard let app = ghostty_app_new(&runtime, config) else { return }
        self.app = app
        var options = ghostty_surface_config_new()
        options.platform_tag = GHOSTTY_PLATFORM_MACOS
        options.platform = ghostty_platform_u(macos: .init(nsview: Unmanaged.passUnretained(self).toOpaque()))
        options.scale_factor = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1)
        options.io_mode = GHOSTTY_SURFACE_IO_MANUAL
        options.io_write_userdata = context
        options.io_write_cb = { @Sendable pointer, bytes, length in
            guard let pointer, length > 0 else { return }
            let callbacks = Unmanaged<Callbacks>.fromOpaque(pointer).takeUnretainedValue()
            callbacks.input(Data(bytes: bytes, count: Int(length)))
        }
        surface = ghostty_surface_new(app, &options)
    }

    /// Surface creation is synchronous in init. Callers can fail the session if initialization failed.
    @discardableResult
    func processOutput(_ data: Data) -> Bool {
        guard let surface else { return false }
        guard !data.isEmpty else { return true }
        data.withUnsafeBytes { buffer in
            guard let bytes = buffer.bindMemory(to: CChar.self).baseAddress else { return }
            ghostty_surface_process_output(surface, bytes, UInt(buffer.count))
        }
        return true
    }

    func close() {
        callbacks.view = nil
        callbacks.wake.cancel()
        if let surface {
            self.surface = nil
            ghostty_surface_free(surface)
        }
        if let app {
            self.app = nil
            ghostty_app_free(app)
        }
        if let config {
            self.config = nil
            ghostty_config_free(config)
        }
    }

    isolated deinit { close() }

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if let surface { ghostty_surface_set_focus(surface, true) }
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        if let surface { ghostty_surface_set_focus(surface, false) }
        return true
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard item.action == #selector(paste(_:)) else { return true }
        return allowsPaste && isReady && NSPasteboard.general.availableType(from: [.string]) != nil
    }

    @IBAction func paste(_ sender: Any?) {
        guard allowsPaste, isReady, let window, window.attachedSheet == nil,
              let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        if Self.pasteRequiresConfirmation(text) {
            let alert = NSAlert()
            alert.messageText = String(localized: "remote.confirmPaste", defaultValue: "Paste text into the remote terminal?")
            alert.informativeText = String(localized: "remote.pasteWarning", defaultValue: "This text could run commands on the connected host.")
            alert.addButton(withTitle: String(localized: "remote.cancel", defaultValue: "Cancel"))
            alert.addButton(withTitle: String(localized: "remote.paste", defaultValue: "Paste"))
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertSecondButtonReturn { self?.sendPaste(text) }
            }
        } else {
            sendPaste(text)
        }
    }

    static func pasteRequiresConfirmation(_ text: String) -> Bool {
        // CR/LF can submit commands and ESC can terminate bracketed paste.
        text.utf8.contains { $0 == 0x0D || $0 == 0x0A || $0 == 0x1B }
    }

    private func sendPaste(_ text: String) {
        guard allowsPaste, let surface else { return }
        text.withCString { ghostty_surface_text(surface, $0, UInt(text.utf8.count)) }
    }

    override func keyDown(with event: NSEvent) {
        send(event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS)
    }

    override func keyUp(with event: NSEvent) {
        send(event, action: GHOSTTY_ACTION_RELEASE)
    }

    private func send(_ event: NSEvent, action: ghostty_input_action_e) {
        guard let surface else { return }
        var key = ghostty_input_key_s()
        key.action = action
        key.keycode = UInt32(event.keyCode)
        let flags = event.modifierFlags
        var mods = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { mods |= GHOSTTY_MODS_CAPS.rawValue }
        key.mods = ghostty_input_mods_e(rawValue: mods)
        key.unshifted_codepoint = event.characters(byApplyingModifiers: [])?.unicodeScalars.first?.value ?? 0
        let text = event.characters ?? ""
        if action != GHOSTTY_ACTION_RELEASE, !text.isEmpty,
           text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) }) {
            key.consumed_mods = ghostty_input_mods_e(rawValue: mods & (GHOSTTY_MODS_SHIFT.rawValue | GHOSTTY_MODS_ALT.rawValue))
            text.withCString {
                key.text = $0
                _ = ghostty_surface_key(surface, key)
            }
        } else {
            _ = ghostty_surface_key(surface, key)
        }
    }

    override func layout() {
        super.layout()
        updateBackingSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingSize()
    }

    private func updateBackingSize() {
        guard let surface, let window, bounds.width > 0, bounds.height > 0 else { return }
        let pixels = convertToBacking(bounds).size
        let scale = window.backingScaleFactor
        if layer?.contentsScale != scale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = scale
            CATransaction.commit()
        }
        ghostty_surface_set_content_scale(surface, scale, scale)
        ghostty_surface_set_size(surface, UInt32(max(1, pixels.width.rounded())), UInt32(max(1, pixels.height.rounded())))
        reportGridSize(force: false)
    }

    private func reportGridSize(force: Bool) {
        guard let surface, window != nil, bounds.width > 0, bounds.height > 0 else { return }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0 else { return }
        guard force || columns != Int(size.columns) || rows != Int(size.rows) else { return }
        columns = Int(size.columns)
        rows = Int(size.rows)
        onResize(columns, rows)
    }
}
