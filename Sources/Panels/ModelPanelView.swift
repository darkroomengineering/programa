import AppKit
import Bonsplit
import SwiftUI
import WebKit

// MARK: - ModelPanelView

/// SwiftUI view that presents a `ModelPanel` with a compact toolbar, live geometry metrics,
/// an embedded 3D WebKit viewport, and a "Send to Agent" note popover.
struct ModelPanelView: View {
    @ObservedObject var panel: ModelPanel
    let isFocused: Bool
    let isVisibleInUI: Bool
    let portalPriority: Int
    let onRequestPanelFocus: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @StateObject private var snapshotter = ModelViewportSnapshotter()
    @State private var isSendPopoverPresented: Bool = false
    @State private var agentNoteText: String = ""
    @State private var includeSnapshot: Bool = true
    @State private var sendErrorMessage: String? = nil
    @State private var isSendingNote: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            viewportContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundColor)
        .overlay {
            let flash = FocusFlashPattern.timeline(reduceMotion: reduceMotion)
            PhaseAnimator(flash.values.indices, trigger: panel.focusFlashToken) { phaseIndex in
                RoundedRectangle(cornerRadius: FocusFlashPattern.ringCornerRadius)
                    .stroke(programaAccentColor().opacity(flash.opacity(atPhase: phaseIndex)), lineWidth: 3)
                    .shadow(color: programaAccentColor().opacity(flash.opacity(atPhase: phaseIndex) * 0.35), radius: 10)
                    .padding(FocusFlashPattern.ringInset)
                    .allowsHitTesting(false)
            } animation: { phaseIndex in
                flash.phaseAnimation(at: phaseIndex)
            }
        }
        .overlay {
            if isVisibleInUI {
                ModelPointerObserver(onPointerDown: onRequestPanelFocus)
            }
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)

            Text(panel.displayTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            if let format = panel.format {
                Text(format.badgeLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            if let metrics = panel.metrics {
                metricsPill(metrics)
            }

            Spacer(minLength: 8)

            cameraPresetMenu
            gridToggleButton
            reloadButton
            sendToAgentButton
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(toolbarBackgroundColor)
    }

    private func metricsPill(_ metrics: ModelMetrics) -> some View {
        HStack(spacing: 5) {
            Text(metrics.formattedDimensions)
            Text("·")
                .foregroundColor(.secondary.opacity(0.6))
            Text(
                String(
                    localized: "model.metrics.triangles",
                    defaultValue: "\(metrics.formattedTriangles) tris"
                )
            )
            if let volume = metrics.formattedVolume {
                Text("·")
                    .foregroundColor(.secondary.opacity(0.6))
                Text(volume)
            }
        }
        .font(.system(size: 10.5, design: .monospaced))
        .foregroundColor(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.primary.opacity(0.05))
        .clipShape(Capsule())
    }

    private var cameraPresetMenu: some View {
        Menu {
            Button(String(localized: "model.camera.iso", defaultValue: "Iso")) {
                panel.pendingCameraPreset = "iso"
            }
            Button(String(localized: "model.camera.top", defaultValue: "Top")) {
                panel.pendingCameraPreset = "top"
            }
            Button(String(localized: "model.camera.front", defaultValue: "Front")) {
                panel.pendingCameraPreset = "front"
            }
            Button(String(localized: "model.camera.side", defaultValue: "Side")) {
                panel.pendingCameraPreset = "side"
            }
            Divider()
            Button(String(localized: "model.camera.reset", defaultValue: "Reset")) {
                panel.pendingCameraPreset = "reset"
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 11, weight: .medium))
                Text(String(localized: "model.camera.menu", defaultValue: "Camera"))
                    .font(.system(size: 11))
            }
            .foregroundColor(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .safeHelp(String(localized: "model.camera.help", defaultValue: "Switch camera view"))
        .accessibilityLabel(String(localized: "model.camera.help", defaultValue: "Switch camera view"))
    }

    private var gridToggleButton: some View {
        Button {
            panel.showGrid.toggle()
        } label: {
            Image(systemName: "grid")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(panel.showGrid ? programaAccentColor() : .secondary)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(panel.showGrid ? programaAccentColor().opacity(0.14) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeHelp(String(localized: "model.grid.help", defaultValue: "Toggle build-plate grid"))
        .accessibilityLabel(String(localized: "model.grid.help", defaultValue: "Toggle build-plate grid"))
    }

    private var reloadButton: some View {
        Button {
            panel.reloadNow()
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeHelp(String(localized: "model.reload.help", defaultValue: "Reload model from disk"))
        .accessibilityLabel(String(localized: "model.reload.help", defaultValue: "Reload model from disk"))
    }

    private var sendToAgentButton: some View {
        Button {
            sendErrorMessage = nil
            isSendPopoverPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "paperplane")
                    .font(.system(size: 10.5, weight: .medium))
                Text(String(localized: "model.sendToAgent.button", defaultValue: "Send to Agent"))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color.primary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeHelp(String(localized: "model.sendToAgent.help", defaultValue: "Send a note and viewport snapshot to the workspace agent"))
        .accessibilityLabel(String(localized: "model.sendToAgent.button", defaultValue: "Send to Agent"))
        .popover(isPresented: $isSendPopoverPresented, arrowEdge: .bottom) {
            sendToAgentPopover
        }
    }

    private var sendToAgentPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "model.sendToAgent.title", defaultValue: "Send note to agent"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.primary)

            ZStack(alignment: .topLeading) {
                TextEditor(text: $agentNoteText)
                    .font(.system(size: 12))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 72, maxHeight: 120)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                    )

                if agentNoteText.isEmpty {
                    Text(
                        String(
                            localized: "model.sendToAgent.placeholder",
                            defaultValue: "Describe the tweak (e.g. increase wall thickness to 2.4mm)"
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundColor(.secondary.opacity(0.75))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .allowsHitTesting(false)
                }
            }

            Toggle(
                String(localized: "model.sendToAgent.attachSnapshot", defaultValue: "Attach viewport snapshot"),
                isOn: $includeSnapshot
            )
            .toggleStyle(.checkbox)
            .font(.system(size: 11.5))

            if let sendErrorMessage {
                Text(sendErrorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(String(localized: "model.sendToAgent.cancel", defaultValue: "Cancel")) {
                    isSendPopoverPresented = false
                }
                .keyboardShortcut(.cancelAction)

                Button(String(localized: "model.sendToAgent.send", defaultValue: "Send")) {
                    submitNoteToAgent()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isSendingNote || agentNoteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func submitNoteToAgent() {
        let note = agentNoteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty, !isSendingNote else { return }
        sendErrorMessage = nil
        isSendingNote = true

        let deliver: (Data?) -> Void = { pngData in
            isSendingNote = false
            if panel.sendNoteToAgent(note: note, snapshotPNG: pngData) {
                agentNoteText = ""
                sendErrorMessage = nil
                isSendPopoverPresented = false
            } else {
                sendErrorMessage = String(
                    localized: "model.sendToAgent.noTerminal",
                    defaultValue: "No active terminal was found in this workspace."
                )
            }
        }

        if includeSnapshot {
            snapshotter.capturePNG { pngData in
                deliver(pngData)
            }
        } else {
            deliver(nil)
        }
    }

    // MARK: - Viewport

    @ViewBuilder
    private var viewportContent: some View {
        if let bundleDirectory = ModelPreviewWebView.bundleDirectory {
            if let error = panel.loadError, panel.modelData == nil {
                errorStateView(message: error)
            } else {
                ZStack(alignment: .top) {
                    ModelPreviewWebView(
                        panel: panel,
                        isVisibleInUI: isVisibleInUI,
                        bundleDirectory: bundleDirectory,
                        snapshotter: snapshotter
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if let error = panel.loadError {
                        viewerErrorBanner(message: error)
                            .padding(12)
                    }
                }
            }
        } else {
            errorStateView(
                message: String(
                    localized: "model.error.viewerMissing",
                    defaultValue: "The embedded 3D viewer assets are missing from the app bundle."
                )
            )
        }
    }

    private func viewerErrorBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundColor(.orange)
            Text(message)
                .font(.caption)
                .foregroundColor(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(String(localized: "model.reload.button", defaultValue: "Reload")) {
                panel.reloadNow()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .shadow(color: Color.black.opacity(0.16), radius: 6, y: 2)
    }

    private func errorStateView(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 36))
                .foregroundColor(.secondary)
            Text(String(localized: "model.error.title", defaultValue: "3D Model Unavailable"))
                .font(.headline)
                .foregroundColor(.primary)
            Text(panel.filePath)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button(String(localized: "model.reload.button", defaultValue: "Reload")) {
                panel.reloadNow()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var backgroundColor: Color {
        colorScheme == .dark ? Color(nsColor: NSColor(white: 0.11, alpha: 1)) : Color(nsColor: .windowBackgroundColor)
    }

    private var toolbarBackgroundColor: Color {
        colorScheme == .dark ? Color(nsColor: NSColor(white: 0.14, alpha: 1)) : Color(nsColor: .controlBackgroundColor)
    }
}

// MARK: - ModelViewportSnapshotter

@MainActor
private final class ModelViewportSnapshotter: ObservableObject {
    weak var webView: WKWebView?

    func capturePNG(completion: @escaping (Data?) -> Void) {
        guard let webView else {
            completion(nil)
            return
        }
        let config = WKSnapshotConfiguration()
        webView.takeSnapshot(with: config) { image, _ in
            guard let image,
                  let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }
            DispatchQueue.main.async {
                completion(png)
            }
        }
    }
}

// MARK: - ModelPreviewWebView

private struct ModelPreviewWebView: NSViewRepresentable {
    static let scheme = "programa-model"
    static let host = "preview"
    fileprivate static let messageHandlerName = "programaModel"
    private static let allowedCameraPresets: Set<String> = ["iso", "top", "front", "side", "reset"]

    static var bundleDirectory: URL? {
        guard let directory = Bundle.main.resourceURL?.appendingPathComponent("ModelViewer", isDirectory: true),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent("index.html").path) else {
            return nil
        }
        return directory
    }

    @ObservedObject var panel: ModelPanel
    let isVisibleInUI: Bool
    let bundleDirectory: URL
    let snapshotter: ModelViewportSnapshotter

    func makeCoordinator() -> Coordinator {
        Coordinator(
            panel: panel,
            schemeHandler: ModelPreviewSchemeHandler(rootDirectory: bundleDirectory)
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        coordinator.panel = panel
        coordinator.schemeHandler.setModel(data: panel.modelData, format: panel.format)
        coordinator.lastReloadRevision = panel.reloadRevision
        coordinator.lastShowGrid = panel.showGrid

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(coordinator.schemeHandler, forURLScheme: Self.scheme)
        configuration.userContentController.add(
            WeakModelScriptMessageHandler(target: coordinator),
            name: Self.messageHandlerName
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
        webView.navigationDelegate = coordinator
        webView.isHidden = !isVisibleInUI
        coordinator.webView = webView
        snapshotter.webView = webView

        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        components.path = "/index.html"
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "grid", value: panel.showGrid ? "1" : "0"),
            URLQueryItem(name: "rev", value: String(panel.reloadRevision)),
        ]
        if let format = panel.format {
            queryItems.append(URLQueryItem(name: "format", value: format.rawValue))
        }
        components.queryItems = queryItems
        if let url = components.url {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.panel = panel
        snapshotter.webView = webView
        webView.isHidden = !isVisibleInUI

        coordinator.schemeHandler.setModel(data: panel.modelData, format: panel.format)

        if coordinator.lastReloadRevision != panel.reloadRevision {
            coordinator.lastReloadRevision = panel.reloadRevision
            webView.evaluateJavaScript("window.programaModel?.reload(\(panel.reloadRevision))", completionHandler: nil)
        }

        if coordinator.lastShowGrid != panel.showGrid {
            coordinator.lastShowGrid = panel.showGrid
            let gridLiteral = panel.showGrid ? "true" : "false"
            webView.evaluateJavaScript("window.programaModel?.setGrid(\(gridLiteral))", completionHandler: nil)
        }

        if let preset = panel.pendingCameraPreset {
            DispatchQueue.main.async {
                if panel.pendingCameraPreset == preset {
                    panel.pendingCameraPreset = nil
                }
            }
            if Self.allowedCameraPresets.contains(preset) {
                webView.evaluateJavaScript("window.programaModel?.setCameraPreset('\(preset)')", completionHandler: nil)
            }
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: messageHandlerName)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
        coordinator.webView = nil
        coordinator.panel = nil
        coordinator.schemeHandler.setModel(data: nil, format: nil)
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let schemeHandler: ModelPreviewSchemeHandler
        weak var panel: ModelPanel?
        weak var webView: WKWebView?
        var lastReloadRevision: Int = 0
        var lastShowGrid: Bool = true
        private var webContentTerminations = 0

        init(panel: ModelPanel, schemeHandler: ModelPreviewSchemeHandler) {
            self.panel = panel
            self.schemeHandler = schemeHandler
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            let origin = message.frameInfo.securityOrigin
            guard message.frameInfo.isMainFrame,
                  origin.protocol == ModelPreviewWebView.scheme,
                  origin.host == ModelPreviewWebView.host,
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else {
                return
            }

            switch type {
            case "loaded":
                guard let panel else { return }
                let format = (body["format"] as? String) ?? panel.format?.rawValue ?? ""
                let sizeX = (body["sizeX"] as? NSNumber)?.doubleValue ?? 0
                let sizeY = (body["sizeY"] as? NSNumber)?.doubleValue ?? 0
                let sizeZ = (body["sizeZ"] as? NSNumber)?.doubleValue ?? 0
                let unit = (body["unit"] as? String) ?? "mm"
                let triangles = (body["triangles"] as? NSNumber)?.intValue ?? 0
                let volumeCm3 = (body["volumeCm3"] as? NSNumber)?.doubleValue
                let fileSizeBytes = (body["fileSizeBytes"] as? NSNumber)?.int64Value ?? panel.fileSizeBytes
                let metrics = ModelMetrics(
                    format: format,
                    sizeX: sizeX,
                    sizeY: sizeY,
                    sizeZ: sizeZ,
                    unit: unit,
                    triangles: triangles,
                    volumeCm3: volumeCm3,
                    fileSizeBytes: fileSizeBytes
                )
                MainActor.assumeIsolated {
                    panel.updateMetrics(metrics)
                }

            case "error":
                let errorMessage = (body["message"] as? String) ?? ""
#if DEBUG
                dlog("model.viewer.error \(errorMessage.prefix(500))")
#endif
                guard let panel else { return }
                MainActor.assumeIsolated {
                    panel.reportViewerError(errorMessage)
                }

            default:
                break
            }
        }

        /// Strict navigation policy: only `programa-model://preview/index.html` is allowed.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            let url = navigationAction.request.url
            let allowed = url?.scheme == ModelPreviewWebView.scheme
                && url?.host == ModelPreviewWebView.host
                && url?.path == "/index.html"
            decisionHandler(allowed ? .allow : .cancel)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webContentTerminations += 1
#if DEBUG
            dlog("model.viewer.webContentTerminated count=\(webContentTerminations)")
#endif
            if webContentTerminations == 1 {
                webView.reload()
            }
        }
    }
}

// MARK: - WeakModelScriptMessageHandler

/// Breaks the retain cycle between `WKUserContentController` and `ModelPreviewWebView.Coordinator`.
private final class WeakModelScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - ModelPreviewSchemeHandler

/// Serves bundled viewer assets (`/index.html`, `/model-viewer.min.js`, `/viewer.js`) from
/// `ModelViewer/` in the app bundle and the in-memory model bytes at `/model.<format>`.
private final class ModelPreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    let rootDirectory: URL
    private var modelData: Data?
    private var modelFormat: ModelFileFormat?

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory.standardizedFileURL
    }

    func setModel(data: Data?, format: ModelFileFormat?) {
        self.modelData = data
        self.modelFormat = format
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, url.host == ModelPreviewWebView.host else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }

        if let modelFormat, url.path == "/model.\(modelFormat.rawValue)" {
            guard let modelData else {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            respond(urlSchemeTask, url: url, data: modelData, contentType: modelFormat.mimeType)
            return
        }

        let relativePath = String(url.path.dropFirst())
        let fileURL = rootDirectory.appendingPathComponent(relativePath).standardizedFileURL
        guard fileURL.path.hasPrefix(rootDirectory.path + "/"),
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        respond(urlSchemeTask, url: url, data: data, contentType: Self.contentType(forExtension: fileURL.pathExtension))
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private static let origin = "\(ModelPreviewWebView.scheme)://\(ModelPreviewWebView.host)"

    private static let contentSecurityPolicy = [
        "default-src 'none'",
        "script-src 'self' \(origin) 'wasm-unsafe-eval'",
        "worker-src 'self' \(origin) blob:",
        "connect-src 'self' \(origin) blob: data:",
        "style-src 'self' \(origin) 'unsafe-inline'",
        "img-src 'self' \(origin) blob: data:",
        "base-uri 'none'",
        "form-action 'none'",
        "frame-src 'none'",
    ].joined(separator: "; ")

    private func respond(_ task: WKURLSchemeTask, url: URL, data: Data, contentType: String) {
        var headers = [
            "Content-Type": contentType,
            "Content-Length": String(data.count),
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
        ]
        if contentType.hasPrefix("text/html") {
            headers["Content-Security-Policy"] = Self.contentSecurityPolicy
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            task.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    private static func contentType(forExtension pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "mjs", "js": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json"
        case "wasm": return "application/wasm"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - ModelPointerObserver

private struct ModelPointerObserver: NSViewRepresentable {
    let onPointerDown: () -> Void

    func makeNSView(context: Context) -> ModelPanelPointerObserverView {
        let view = ModelPanelPointerObserverView()
        view.onPointerDown = onPointerDown
        return view
    }

    func updateNSView(_ nsView: ModelPanelPointerObserverView, context: Context) {
        nsView.onPointerDown = onPointerDown
    }
}

private final class ModelPanelPointerObserverView: NSView {
    var onPointerDown: (() -> Void)?
    private var eventMonitor: Any?

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installEventMonitorIfNeeded()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func shouldHandle(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown,
              let window,
              event.window === window,
              !isHiddenOrHasHiddenAncestor else { return false }
        let point = convert(event.locationInWindow, from: nil)
        return bounds.contains(point)
    }

    private func handleEventIfNeeded(_ event: NSEvent) -> NSEvent {
        guard shouldHandle(event) else { return event }
        DispatchQueue.main.async { [weak self] in
            self?.onPointerDown?()
        }
        return event
    }

    private func installEventMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            self?.handleEventIfNeeded(event) ?? event
        }
    }
}
