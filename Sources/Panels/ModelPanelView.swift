import AppKit
import Bonsplit
import SceneKit
import SwiftUI

// MARK: - ModelPanelView

/// SwiftUI view that presents a 3D model `AssetPanel` with a compact toolbar, live geometry metrics,
/// a native Metal SceneKit 3D viewport, and a "Send to Agent" note popover.
struct ModelPanelView: View {
    @ObservedObject var panel: AssetPanel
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
    @State private var isWarningsPopoverPresented: Bool = false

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

            if let warnings = panel.loadedScene?.warnings, !warnings.isEmpty {
                warningsButton(warnings)
            }

            Spacer(minLength: 8)

            cameraPresetMenu
            wireframeToggleButton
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

    /// Lists the parts of the file the viewer skipped, so a partial render is never silent.
    private func warningsButton(_ warnings: [String]) -> some View {
        let label = String(
            localized: "model.warnings.help",
            defaultValue: "Some parts of this model were not rendered"
        )
        return Button {
            isWarningsPopoverPresented.toggle()
        } label: {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.orange)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeHelp(label)
        .accessibilityLabel(label)
        .popover(isPresented: $isWarningsPopoverPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text(label)
                    .font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 240)
            }
            .padding(12)
            .frame(width: 300, alignment: .leading)
        }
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

    private var wireframeToggleButton: some View {
        Button {
            panel.showWireframe.toggle()
        } label: {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(panel.showWireframe ? programaAccentColor() : .secondary)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(panel.showWireframe ? programaAccentColor().opacity(0.14) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .safeHelp(String(localized: "model.wireframe.help", defaultValue: "Toggle wireframe"))
        .accessibilityLabel(String(localized: "model.wireframe.help", defaultValue: "Toggle wireframe"))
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

        let pngData = includeSnapshot ? snapshotter.capturePNG() : nil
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

    // MARK: - Viewport

    @ViewBuilder
    private var viewportContent: some View {
        if let error = panel.loadError, panel.loadedScene == nil {
            errorStateView(message: error)
        } else {
            ZStack(alignment: .top) {
                ModelSceneKitView(
                    panel: panel,
                    isVisibleInUI: isVisibleInUI,
                    colorScheme: colorScheme,
                    reduceMotion: reduceMotion,
                    snapshotter: snapshotter
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let error = panel.loadError {
                    viewerErrorBanner(message: error)
                        .padding(12)
                }
            }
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
    weak var scnView: SCNView?

    func capturePNG() -> Data? {
        guard let scnView else { return nil }
        let image = scnView.snapshot()
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - ModelSceneKitView

private struct ModelSceneKitView: NSViewRepresentable {
    @ObservedObject var panel: AssetPanel
    let isVisibleInUI: Bool
    let colorScheme: ColorScheme
    let reduceMotion: Bool
    let snapshotter: ModelViewportSnapshotter

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> SCNView {
        let options: [String: Any] = [
            SCNView.Option.preferredRenderingAPI.rawValue: NSNumber(value: SCNRenderingAPI.metal.rawValue)
        ]
        let scnView = SCNView(frame: .zero, options: options)
        scnView.allowsCameraControl = true
        scnView.autoenablesDefaultLighting = false
        scnView.antialiasingMode = .multisampling4X
        scnView.backgroundColor = Self.viewportBackgroundColor(for: colorScheme)
        scnView.isHidden = !isVisibleInUI

        scnView.defaultCameraController.interactionMode = .orbitTurntable
        scnView.defaultCameraController.inertiaEnabled = true
        scnView.defaultCameraController.maximumVerticalAngle = 89.0
        scnView.defaultCameraController.minimumVerticalAngle = -89.0

        let scene = SCNScene()
        let coordinator = context.coordinator

        // Image-based environment light plus a dimmed 3-point studio rig
        Self.installEnvironmentLighting(on: scene)
        Self.installStudioLighting(on: scene.rootNode)

        // Camera node. Placement comes from the model's bounds (see Coordinator.applyCameraPreset);
        // SceneKit keeps near/far planes fitted to the scene, which the grid sizes to the model.
        let camera = SCNCamera()
        camera.automaticallyAdjustsZRange = true
        camera.fieldOfView = Coordinator.fieldOfViewDegrees
        let cameraNode = SCNNode()
        cameraNode.name = "camera"
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)
        scnView.pointOfView = cameraNode

        // Toggleable build-plate grid at y = 0, sized to the model once it loads
        let gridNode = Self.makeBuildPlateGridNode(isDark: colorScheme == .dark, spec: .printBed)
        gridNode.name = "buildPlateGrid"
        gridNode.isHidden = !panel.showGrid
        scene.rootNode.addChildNode(gridNode)

        // Dedicated modelRoot container for camera-preserving hot-reload
        let modelRoot = SCNNode()
        modelRoot.name = "modelRoot"
        scene.rootNode.addChildNode(modelRoot)

        scnView.scene = scene
        scnView.debugOptions = panel.showWireframe ? [.renderAsWireframe] : []

        coordinator.scnView = scnView
        coordinator.cameraNode = cameraNode
        coordinator.modelRoot = modelRoot
        coordinator.gridNode = gridNode
        coordinator.lastShowGrid = panel.showGrid
        coordinator.lastShowWireframe = panel.showWireframe
        coordinator.lastIsDark = (colorScheme == .dark)
        snapshotter.scnView = scnView

        if let loaded = panel.loadedScene {
            coordinator.applyLoadedScene(loaded, revision: panel.reloadRevision, reduceMotion: true)
        } else {
            coordinator.applyCameraPreset("iso", reduceMotion: true)
        }

        return scnView
    }

    func updateNSView(_ scnView: SCNView, context: Context) {
        let coordinator = context.coordinator
        coordinator.scnView = scnView
        snapshotter.scnView = scnView
        scnView.isHidden = !isVisibleInUI

        let isDark = (colorScheme == .dark)
        if coordinator.lastIsDark != isDark {
            coordinator.lastIsDark = isDark
            scnView.backgroundColor = Self.viewportBackgroundColor(for: colorScheme)
            coordinator.rebuildGridAppearance(isDark: isDark, visible: panel.showGrid)
        }

        if coordinator.lastShowGrid != panel.showGrid {
            coordinator.lastShowGrid = panel.showGrid
            coordinator.gridNode?.isHidden = !panel.showGrid
        }

        if coordinator.lastShowWireframe != panel.showWireframe {
            coordinator.lastShowWireframe = panel.showWireframe
            scnView.debugOptions = panel.showWireframe ? [.renderAsWireframe] : []
        }

        if let loaded = panel.loadedScene, coordinator.lastReloadRevision != panel.reloadRevision {
            coordinator.applyLoadedScene(loaded, revision: panel.reloadRevision, reduceMotion: reduceMotion)
        }

        if let preset = panel.pendingCameraPreset {
            DispatchQueue.main.async {
                if panel.pendingCameraPreset == preset {
                    panel.pendingCameraPreset = nil
                }
            }
            coordinator.applyCameraPreset(preset, reduceMotion: reduceMotion)
        }
    }

    static func dismantleNSView(_ scnView: SCNView, coordinator: Coordinator) {
        scnView.scene = nil
        coordinator.scnView = nil
        coordinator.cameraNode = nil
        coordinator.modelRoot = nil
        coordinator.gridNode = nil
    }

    // MARK: - Appearance & Studio Lighting

    private static func viewportBackgroundColor(for colorScheme: ColorScheme) -> NSColor {
        colorScheme == .dark
            ? NSColor(srgbRed: 0.11, green: 0.115, blue: 0.125, alpha: 1.0)
            : NSColor(srgbRed: 0.94, green: 0.945, blue: 0.955, alpha: 1.0)
    }

    /// Procedural studio environment: a bright overhead sky, a darker floor and two soft boxes, so
    /// metals and glossy materials have something to reflect. Generated once and shared.
    private static let studioEnvironmentImage: CGImage? = makeStudioEnvironmentImage()

    private static func installEnvironmentLighting(on scene: SCNScene) {
        guard let image = studioEnvironmentImage else { return }
        scene.lightingEnvironment.contents = image
        scene.lightingEnvironment.intensity = 1.1
    }

    /// Equirectangular (2:1) image: row 0 looks straight up, the middle row is the horizon.
    private static func makeStudioEnvironmentImage() -> CGImage? {
        let width = 256
        let height = 128
        var pixels = [UInt8](repeating: 255, count: width * height * 4)

        // Soft boxes as (azimuth, elevation, angular radius, brightness), in radians.
        let softBoxes: [(azimuth: Double, elevation: Double, radius: Double, gain: Double)] = [
            (0.80, 0.55, 0.35, 1.6),
            (3.90, 0.35, 0.45, 0.9),
        ]

        for row in 0..<height {
            let elevation = Double.pi / 2 - (Double(row) + 0.5) / Double(height) * Double.pi
            let sky = max(0, sin(elevation))
            let ground = max(0, -sin(elevation))
            for column in 0..<width {
                let azimuth = (Double(column) + 0.5) / Double(width) * 2 * Double.pi
                // Neutral studio gradient: 0.55 at the horizon, 0.85 overhead, 0.22 underneath.
                var value = 0.55 + 0.30 * sky - 0.33 * ground
                for box in softBoxes {
                    var dAzimuth = abs(azimuth - box.azimuth)
                    dAzimuth = min(dAzimuth, 2 * Double.pi - dAzimuth) * cos(elevation)
                    let dElevation = elevation - box.elevation
                    let distanceSquared = dAzimuth * dAzimuth + dElevation * dElevation
                    value += box.gain * exp(-distanceSquared / (box.radius * box.radius))
                }
                let encoded = UInt8(clamping: Int((min(value, 1) * 255).rounded()))
                let index = (row * width + column) * 4
                pixels[index] = encoded
                pixels[index + 1] = encoded
                pixels[index + 2] = encoded
            }
        }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData) else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Directional rig on top of the environment light: the key keeps shadows and shape, while fill,
    /// rim and ambient are dimmed because the environment already lights shadowed sides.
    private static func installStudioLighting(on rootNode: SCNNode) {
        // Key directional light with soft shadows
        let keyLight = SCNLight()
        keyLight.type = .directional
        keyLight.color = NSColor(srgbRed: 1.0, green: 0.99, blue: 0.97, alpha: 1.0)
        keyLight.intensity = 700
        keyLight.castsShadow = true
        keyLight.shadowMode = .deferred
        keyLight.shadowRadius = 4.0
        keyLight.shadowSampleCount = 8
        keyLight.shadowColor = NSColor(white: 0.0, alpha: 0.28)
        let keyNode = SCNNode()
        keyNode.name = "keyLight"
        keyNode.light = keyLight
        keyNode.position = SCNVector3(120, 180, 140)
        keyNode.look(at: SCNVector3Zero)
        rootNode.addChildNode(keyNode)

        // Cool fill directional light
        let fillLight = SCNLight()
        fillLight.type = .directional
        fillLight.color = NSColor(srgbRed: 0.86, green: 0.92, blue: 1.0, alpha: 1.0)
        fillLight.intensity = 220
        fillLight.castsShadow = false
        let fillNode = SCNNode()
        fillNode.name = "fillLight"
        fillNode.light = fillLight
        fillNode.position = SCNVector3(-150, 90, 80)
        fillNode.look(at: SCNVector3Zero)
        rootNode.addChildNode(fillNode)

        // Crisp rim directional light to separate overhangs and bevels
        let rimLight = SCNLight()
        rimLight.type = .directional
        rimLight.color = NSColor(srgbRed: 0.92, green: 0.95, blue: 1.0, alpha: 1.0)
        rimLight.intensity = 260
        rimLight.castsShadow = false
        let rimNode = SCNNode()
        rimNode.name = "rimLight"
        rimNode.light = rimLight
        rimNode.position = SCNVector3(-60, 140, -160)
        rimNode.look(at: SCNVector3Zero)
        rootNode.addChildNode(rimNode)

        // Soft ambient base
        let ambientLight = SCNLight()
        ambientLight.type = .ambient
        ambientLight.color = NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1.0)
        ambientLight.intensity = 80
        let ambientNode = SCNNode()
        ambientNode.name = "ambientLight"
        ambientNode.light = ambientLight
        rootNode.addChildNode(ambientNode)
    }

    // MARK: - Build-Plate Grid

    /// Grid extent and line spacing in model units. Millimetre models that fit keep the 256 x 256 mm
    /// print bed; anything else gets a 1-2-5 spacing sized to its footprint, so metre-scale glTF
    /// scenes and large prints both get a readable grid.
    struct BuildPlateGridSpec: Equatable {
        let halfExtent: Float
        let minorStep: Float
        let majorEvery: Int

        static let printBed = BuildPlateGridSpec(halfExtent: 128, minorStep: 10, majorEvery: 5)

        static func fitting(boundingRadius: CGFloat, unit: String) -> BuildPlateGridSpec {
            let radius = Float(max(boundingRadius, 1e-6))
            let isMillimetres = unit.lowercased() == "mm"
            if isMillimetres, radius * 1.4 <= printBed.halfExtent {
                return .printBed
            }
            let target = radius * (isMillimetres ? 1.4 : 1.8)
            let step = niceStep(target / 10)
            let majorSpan = step * 5
            let halfExtent = (target / majorSpan).rounded(.up) * majorSpan
            // Loaders reject non-finite bounds; this keeps the grid safe for any other caller.
            guard target.isFinite, step.isFinite, step > 0, halfExtent.isFinite, halfExtent > 0 else {
                return .printBed
            }
            return BuildPlateGridSpec(halfExtent: halfExtent, minorStep: step, majorEvery: 5)
        }

        /// Smallest 1, 2 or 5 times a power of ten that is at least `raw`.
        private static func niceStep(_ raw: Float) -> Float {
            let magnitude = pow(10, (log10(raw)).rounded(.down))
            let fraction = raw / magnitude
            let multiplier: Float = fraction <= 1 ? 1 : fraction <= 2 ? 2 : fraction <= 5 ? 5 : 10
            return multiplier * magnitude
        }
    }

    fileprivate static func makeBuildPlateGridNode(isDark: Bool, spec: BuildPlateGridSpec) -> SCNNode {
        let container = SCNNode()
        let halfExtent = spec.halfExtent

        var minorVertices: [SIMD3<Float>] = []
        var majorVertices: [SIMD3<Float>] = []

        // Minor lines every step and major lines every `majorEvery` steps strictly inside the
        // border, plus the outer border as major lines.
        // Validate the ratio before converting: Int(_:) traps on NaN, infinity or out-of-range values.
        let ratio = (halfExtent / spec.minorStep) - 1e-3
        let lineCount = ratio.isFinite && ratio >= 0 && ratio <= 1_000 ? Int(ratio.rounded(.down)) : 0
        for k in -lineCount...lineCount {
            if k == 0 { continue } // Axis markers draw x = 0 and z = 0
            let coord = Float(k) * spec.minorStep
            let isMajor = (k % spec.majorEvery == 0)
            if isMajor {
                majorVertices.append(SIMD3<Float>(coord, 0, -halfExtent))
                majorVertices.append(SIMD3<Float>(coord, 0, halfExtent))
                majorVertices.append(SIMD3<Float>(-halfExtent, 0, coord))
                majorVertices.append(SIMD3<Float>(halfExtent, 0, coord))
            } else {
                minorVertices.append(SIMD3<Float>(coord, 0, -halfExtent))
                minorVertices.append(SIMD3<Float>(coord, 0, halfExtent))
                minorVertices.append(SIMD3<Float>(-halfExtent, 0, coord))
                minorVertices.append(SIMD3<Float>(halfExtent, 0, coord))
            }
        }

        // Outer border as major lines
        for edge in [-halfExtent, halfExtent] {
            majorVertices.append(SIMD3<Float>(edge, 0, -halfExtent))
            majorVertices.append(SIMD3<Float>(edge, 0, halfExtent))
            majorVertices.append(SIMD3<Float>(-halfExtent, 0, edge))
            majorVertices.append(SIMD3<Float>(halfExtent, 0, edge))
        }

        let minorColor = isDark
            ? NSColor(white: 1.0, alpha: 0.08)
            : NSColor(white: 0.0, alpha: 0.08)
        let majorColor = isDark
            ? NSColor(white: 1.0, alpha: 0.18)
            : NSColor(white: 0.0, alpha: 0.18)
        let xAxisColor = isDark
            ? NSColor(srgbRed: 0.92, green: 0.36, blue: 0.36, alpha: 0.55)
            : NSColor(srgbRed: 0.80, green: 0.22, blue: 0.22, alpha: 0.50)
        let zAxisColor = isDark
            ? NSColor(srgbRed: 0.36, green: 0.58, blue: 0.95, alpha: 0.55)
            : NSColor(srgbRed: 0.20, green: 0.44, blue: 0.85, alpha: 0.50)

        if let minorNode = makeLineSegmentNode(vertices: minorVertices, color: minorColor) {
            container.addChildNode(minorNode)
        }
        if let majorNode = makeLineSegmentNode(vertices: majorVertices, color: majorColor) {
            container.addChildNode(majorNode)
        }

        // Subtle X and Z center axis markers, lifted slightly (0.002 mm on the print bed) above the grid
        let axisLift = halfExtent / 64_000
        let xAxisVerts = [
            SIMD3<Float>(-halfExtent, axisLift, 0),
            SIMD3<Float>(halfExtent, axisLift, 0),
        ]
        if let xNode = makeLineSegmentNode(vertices: xAxisVerts, color: xAxisColor) {
            container.addChildNode(xNode)
        }

        let zAxisVerts = [
            SIMD3<Float>(0, axisLift, -halfExtent),
            SIMD3<Float>(0, axisLift, halfExtent),
        ]
        if let zNode = makeLineSegmentNode(vertices: zAxisVerts, color: zAxisColor) {
            container.addChildNode(zNode)
        }

        return container
    }

    private static func makeLineSegmentNode(vertices: [SIMD3<Float>], color: NSColor) -> SCNNode? {
        guard vertices.count >= 2 else { return nil }
        struct PackedLineVec { var x, y, z: Float }
        let packed = vertices.map { PackedLineVec(x: $0.x, y: $0.y, z: $0.z) }
        let vertexData = packed.withUnsafeBytes { Data($0) }

        let source = SCNGeometrySource(
            data: vertexData,
            semantic: .vertex,
            vectorCount: packed.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<PackedLineVec>.stride
        )

        var indices = [UInt32](repeating: 0, count: packed.count)
        for i in 0..<packed.count {
            indices[i] = UInt32(i)
        }
        let indexData = indices.withUnsafeBytes { Data($0) }
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .line,
            primitiveCount: packed.count / 2,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: [source], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = color
        material.readsFromDepthBuffer = true
        material.writesToDepthBuffer = false
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        node.castsShadow = false
        return node
    }

    // MARK: - Coordinator

    final class Coordinator {
        weak var scnView: SCNView?
        weak var cameraNode: SCNNode?
        weak var modelRoot: SCNNode?
        weak var gridNode: SCNNode?

        var lastReloadRevision: Int = -1
        var lastShowGrid: Bool = true
        var lastShowWireframe: Bool = false
        var lastIsDark: Bool = true
        private var hasFramedInitialModel: Bool = false
        static let fieldOfViewDegrees: CGFloat = 38.0

        private var currentBoundingRadius: CGFloat = 50.0
        private var currentCenterY: CGFloat = 20.0
        private var currentGridSpec: BuildPlateGridSpec = .printBed

        func applyLoadedScene(_ loaded: LoadedModelScene, revision: Int, reduceMotion: Bool) {
            lastReloadRevision = revision
            currentBoundingRadius = loaded.boundingRadius
            currentCenterY = loaded.centerY

            // Swap ONLY modelRoot's children so pointOfView is preserved across hot-reloads.
            if let modelRoot {
                for existing in modelRoot.childNodes {
                    existing.removeFromParentNode()
                }
                modelRoot.addChildNode(loaded.rootNode)
            }

            // Rebuild the grid around the model's footprint in its own units.
            let gridSpec = BuildPlateGridSpec.fitting(boundingRadius: loaded.boundingRadius, unit: loaded.metrics.unit)
            if gridSpec != currentGridSpec {
                currentGridSpec = gridSpec
                rebuildGridAppearance(isDark: lastIsDark, visible: lastShowGrid)
            }

            if !hasFramedInitialModel {
                hasFramedInitialModel = true
                applyCameraPreset("iso", reduceMotion: true)
            }
        }

        func rebuildGridAppearance(isDark: Bool, visible: Bool) {
            guard let sceneRoot = scnView?.scene?.rootNode else { return }
            gridNode?.removeFromParentNode()
            let newGrid = ModelSceneKitView.makeBuildPlateGridNode(isDark: isDark, spec: currentGridSpec)
            newGrid.name = "buildPlateGrid"
            newGrid.isHidden = !visible
            sceneRoot.addChildNode(newGrid)
            gridNode = newGrid
        }

        func applyCameraPreset(_ preset: String, reduceMotion: Bool) {
            guard let scnView, let cameraNode else { return }

            // Distance that fits the bounding sphere in the view cone with some margin, at any scale.
            let halfFovRad = Double(Self.fieldOfViewDegrees) * Double.pi / 360.0
            let distance = max(Double(currentBoundingRadius) / sin(halfFovRad) * 1.35, 1e-4)
            let target = SCNVector3(0, currentCenterY, 0)

            let rawDir: SIMD3<Double>
            switch preset {
            case "top":
                rawDir = SIMD3<Double>(0.0, 1.0, 0.001)
            case "front":
                rawDir = SIMD3<Double>(0.0, 0.08, 1.0)
            case "side":
                rawDir = SIMD3<Double>(1.0, 0.08, 0.0)
            case "iso", "reset":
                rawDir = SIMD3<Double>(1.0, 0.78, 1.0)
            default:
                return
            }

            let dir = simd_normalize(rawDir)
            let camPos = SCNVector3(
                CGFloat(dir.x * distance),
                currentCenterY + CGFloat(dir.y * distance),
                CGFloat(dir.z * distance)
            )

            scnView.pointOfView = cameraNode
            SCNTransaction.begin()
            SCNTransaction.animationDuration = reduceMotion ? 0.0 : 0.22
            SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            cameraNode.position = camPos
            cameraNode.look(at: target, up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 0, -1))
            scnView.defaultCameraController.target = target
            SCNTransaction.commit()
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
