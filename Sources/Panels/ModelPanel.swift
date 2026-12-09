import Foundation
import Bonsplit
import Combine

// MARK: - ModelFileFormat

enum ModelFileFormat: String, Codable, Sendable, CaseIterable {
    case glb
    case gltf
    case stl
    case obj
    case threemf = "3mf"
    case usdz

    static let supportedExtensions: Set<String> = ["glb", "gltf", "stl", "obj", "3mf", "usdz"]

    init?(filePath: String) {
        let ext = (filePath as NSString).pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else { return nil }
        self.init(rawValue: ext)
    }

    var mimeType: String {
        switch self {
        case .glb: return "model/gltf-binary"
        case .gltf: return "model/gltf+json"
        case .stl: return "model/stl"
        case .obj: return "text/plain"
        case .threemf: return "model/3mf"
        case .usdz: return "model/vnd.usdz+zip"
        }
    }

    var badgeLabel: String {
        rawValue.uppercased()
    }
}

// MARK: - ModelMetrics

struct ModelMetrics: Equatable, Sendable {
    let format: String
    let sizeX: Double
    let sizeY: Double
    let sizeZ: Double
    let unit: String
    let triangles: Int
    let volumeCm3: Double?
    let fileSizeBytes: Int64

    var formattedDimensions: String {
        let formatSpec = unit.lowercased() == "m" ? "%.2f" : "%.1f"
        let x = String(format: formatSpec, sizeX)
        let y = String(format: formatSpec, sizeY)
        let z = String(format: formatSpec, sizeZ)
        return "\(x) × \(y) × \(z) \(unit)"
    }

    var formattedTriangles: String {
        if triangles >= 1_000_000 {
            return String(format: "%.1fM", Double(triangles) / 1_000_000.0)
        }
        if triangles >= 1_000 {
            return String(format: "%.1fk", Double(triangles) / 1_000.0)
        }
        return "\(triangles)"
    }

    var formattedVolume: String? {
        guard let volumeCm3, volumeCm3.isFinite, volumeCm3 > 0 else { return nil }
        return String(format: "%.1f cm³", volumeCm3)
    }
}

// MARK: - ModelPanel

/// A panel that previews a 3D model file (`.glb`, `.gltf`, `.stl`, `.obj`, `.3mf`, `.usdz`)
/// with live file-watching. When the file changes on disk, the model reloads in place
/// without resetting the viewport camera.
@MainActor
final class ModelPanel: Panel, ObservableObject {
    let id: UUID
    let panelType: PanelType = .model

    /// Absolute path to the 3D model file being previewed.
    let filePath: String

    /// Parsed model format derived from `filePath`'s extension, if supported.
    let format: ModelFileFormat?

    private(set) var workspaceId: UUID

    /// Title shown in the tab bar (filename).
    @Published private(set) var displayTitle: String = ""

    /// SF Symbol icon for the tab bar.
    var displayIcon: String? { "cube.transparent" }

    var isDirty: Bool { false }

    /// Parsed native SceneKit model loaded off the main thread.
    @Published private(set) var loadedScene: LoadedModelScene?

    /// Incremented whenever a fresh parsed model lands so the viewport swaps geometry in place.
    @Published private(set) var reloadRevision: Int = 0

    /// Error message shown when the file cannot be read, exceeds the size cap, or fails to parse.
    @Published private(set) var loadError: String?

    /// Live geometry metrics computed during mesh loading.
    @Published private(set) var metrics: ModelMetrics?

    /// Modification timestamp of the last successfully read file on disk.
    @Published private(set) var lastModifiedAt: Date?

    /// Byte size of the last successfully read file on disk.
    @Published private(set) var fileSizeBytes: Int64 = 0

    /// Whether the build-plate grid is visible in the 3D viewport.
    @Published var showGrid: Bool = true

    /// Whether the 3D viewport renders in Metal wireframe mode.
    @Published var showWireframe: Bool = false

    /// One-shot camera preset request (`iso`, `top`, `front`, `side`, `reset`) consumed by the viewer.
    @Published var pendingCameraPreset: String? = nil

    /// Token incremented to trigger focus flash animation.
    @Published private(set) var focusFlashToken: Int = 0

    /// Optional decoupled hook for delivering agent notes to a workspace's active terminal.
    /// Falls back to looking up the workspace's active `TerminalPanel` via `AppDelegate.shared`.
    var onSendToWorkspaceTerminal: ((UUID, String) -> Bool)?

    /// Maximum model file size read into memory (50 MB).
    nonisolated static let maxFileBytes = 50 * 1024 * 1024

    // MARK: - File watching

    private final class WatchResource {
        let source: DispatchSourceFileSystemObject

        init(source: DispatchSourceFileSystemObject) {
            self.source = source
        }

        deinit {
            source.cancel()
        }
    }

    private enum WatchState {
        case stopped
        case closed
        case watching(UUID, WatchResource)
        case debouncing(UUID, WatchResource, UUID, DispatchWorkItem)
        case reattaching(UUID, Int)

        var resource: WatchResource? {
            switch self {
            case .watching(_, let resource), .debouncing(_, let resource, _, _): return resource
            default: return nil
            }
        }

        var generation: UUID? {
            switch self {
            case .watching(let token, _), .debouncing(let token, _, _, _), .reattaching(let token, _): return token
            default: return nil
            }
        }
    }

    private var watchState: WatchState = .stopped
    private var isClosed: Bool {
        if case .closed = watchState { return true }
        return false
    }
    private let watchQueue = DispatchQueue(label: "com.darkroom.programa.model-file-watch", qos: .utility)

    /// Maximum number of reattach attempts after a file delete/rename event (atomic saves).
    private static let maxReattachAttempts = 6
    /// Delay between reattach attempts (total window: attempts * delay = 3s).
    private static let reattachDelay: TimeInterval = 0.5
    /// Content-change events inside this window collapse into one reload.
    private nonisolated static let reloadCoalesceDelay: TimeInterval = 0.15

    /// Bumped by every load request; a read that finishes after a newer request is dropped.
    private var loadGeneration: Int = 0

    // MARK: - Init

    init(workspaceId: UUID, filePath: String) {
        self.id = UUID()
        self.workspaceId = workspaceId
        self.filePath = filePath
        self.format = ModelFileFormat(filePath: filePath)
        self.displayTitle = (filePath as NSString).lastPathComponent

        loadFileContent()
        startFileWatcher()
        if watchState.resource == nil {
            // Session restore or an in-flight CAD export can create the panel before the file
            // is recreated; retry briefly so atomic-rename saves reconnect automatically.
            scheduleReattach(attempt: 1)
        }
    }

    /// Called when the panel is re-attached to a different workspace (detach/move transfer).
    func updateWorkspaceId(_ newWorkspaceId: UUID) {
        workspaceId = newWorkspaceId
    }

    // MARK: - Panel protocol

    func focus() {
        // Model preview panel is non-text-editing; no first responder to manage.
    }

    func unfocus() {
        // No-op for read-only panel.
    }

    func close() {
        stopFileWatcher()
        watchState = .closed
    }

    func triggerFlash(reason: WorkspaceAttentionFlashReason) {
        _ = reason
        focusFlashToken += 1
    }

    // MARK: - Public actions

    /// Manually re-reads the model file from disk and reattaches the watcher if needed.
    func reloadNow() {
        guard !isClosed else { return }
        loadFileContent()
        if watchState.resource == nil {
            startFileWatcher()
        }
    }

    /// Updates live geometry metrics reported by the embedded 3D viewer.
    func updateMetrics(_ metrics: ModelMetrics) {
        guard !isClosed else { return }
        self.metrics = metrics
        self.loadError = nil
    }

    /// Records a viewer-side parse or rendering error.
    func reportViewerError(_ message: String) {
        guard !isClosed else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        self.loadError = trimmed.isEmpty
            ? String(localized: "model.error.viewerGeneric", defaultValue: "Could not render this 3D model.")
            : trimmed
    }

    /// Sends a structured tweak note (with optional viewport snapshot PNG) to the active
    /// terminal panel in this workspace.
    @discardableResult
    func sendNoteToAgent(note: String, snapshotPNG: Data?) -> Bool {
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNote.isEmpty else { return false }

        let snapshotPath = snapshotPNG.flatMap { Self.writeSnapshotPNG($0) }
        let message = Self.composeAgentMessage(
            filename: displayTitle,
            filePath: filePath,
            metrics: metrics,
            snapshotPath: snapshotPath,
            note: trimmedNote
        )

        if let onSendToWorkspaceTerminal {
            return onSendToWorkspaceTerminal(workspaceId, message)
        }

        let tabManager = AppDelegate.shared?.tabManagerFor(tabId: workspaceId)
            ?? AppDelegate.shared?.tabManager
        guard let workspace = tabManager?.tabs.first(where: { $0.id == workspaceId }) else {
            return false
        }

        let targetTerminal: TerminalPanel? = workspace.focusedTerminalPanel
            ?? workspace.panels.values
                .compactMap { $0 as? TerminalPanel }
                .sorted(by: { $0.id.uuidString < $1.id.uuidString })
                .first
        guard let targetTerminal else { return false }

        workspace.deliverTextToAgent(message, terminalPanel: targetTerminal)
        return true
    }

    private static func writeSnapshotPNG(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let directory = URL(fileURLWithPath: "/tmp/programa-model-snapshots", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fileURL = directory.appendingPathComponent("\(UUID().uuidString.lowercased()).png")
            try data.write(to: fileURL, options: .atomic)
            return fileURL.path
        } catch {
#if DEBUG
            dlog("model.snapshot.writeFailed error=\(error.localizedDescription)")
#endif
            return nil
        }
    }

    private static func composeAgentMessage(
        filename: String,
        filePath: String,
        metrics: ModelMetrics?,
        snapshotPath: String?,
        note: String
    ) -> String {
        var lines: [String] = [
            "3D Model Note — \(filename)",
            "File: \(filePath)",
        ]
        if let metrics {
            var summary = "Geometry: \(metrics.formattedDimensions) (\(metrics.triangles) triangles"
            if let volume = metrics.formattedVolume {
                summary += ", \(volume)"
            }
            summary += ")"
            lines.append(summary)
        }
        if let snapshotPath {
            lines.append("Snapshot: \(snapshotPath)")
        }
        lines.append("Note: \(note)")
        return lines.joined(separator: "\n")
    }

    // MARK: - File I/O

    private enum LoadedFileResult: Sendable {
        case loaded(scene: LoadedModelScene, fileSizeBytes: Int64, modifiedAt: Date)
        case parseFailed(String)
        case tooLarge(Int64)
        case unavailable
    }

    /// Reads and parses the model file off the main thread and publishes the result when it lands.
    /// Only the newest request applies, so an older slow parse never overwrites newer geometry.
    private func loadFileContent() {
        guard !isClosed else { return }
        guard let format else {
            loadedScene = nil
            metrics = nil
            loadError = String(
                localized: "model.error.unsupportedFormat",
                defaultValue: "Unsupported 3D model format."
            )
            return
        }

        loadGeneration &+= 1
        let generation = loadGeneration
        let path = filePath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.readAndParseModelFile(atPath: path, format: format, maxBytes: Self.maxFileBytes)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.applyLoadedFile(result, generation: generation)
                }
            }
        }
    }

    private func applyLoadedFile(_ result: LoadedFileResult, generation: Int) {
        guard !isClosed, generation == loadGeneration else { return }
        switch result {
        case .loaded(let scene, let sizeBytes, let modifiedAt):
            loadedScene = scene
            metrics = scene.metrics
            fileSizeBytes = sizeBytes
            lastModifiedAt = modifiedAt
            loadError = nil
            reloadRevision += 1
        case .parseFailed(let message):
            loadError = message
        case .tooLarge:
            loadedScene = nil
            metrics = nil
            loadError = String(
                localized: "model.error.fileTooLarge",
                defaultValue: "This 3D model exceeds the 50 MB size limit."
            )
        case .unavailable:
            loadedScene = nil
            metrics = nil
            loadError = String(
                localized: "model.error.fileUnavailable",
                defaultValue: "The model file could not be read. It may have been moved or deleted."
            )
        }
    }

    /// Reads up to `maxBytes` from a regular file (symlinks followed) and parses it into a
    /// `LoadedModelScene` off-main. Returns `.unavailable` for missing, unreadable, or non-regular files.
    private nonisolated static func readAndParseModelFile(
        atPath path: String,
        format: ModelFileFormat,
        maxBytes: Int
    ) -> LoadedFileResult {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return .unavailable
        }
        if info.st_size > Int64(maxBytes) {
            return .tooLarge(Int64(info.st_size))
        }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return .unavailable
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1) ?? Data() else {
            return .unavailable
        }
        if data.count > maxBytes {
            return .tooLarge(Int64(data.count))
        }
        let modifiedAt = Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000.0
        )

        do {
            let fileURL = URL(fileURLWithPath: path)
            let scene = try ModelMeshLoader.load(data: data, fileURL: fileURL, format: format)
            return .loaded(scene: scene, fileSizeBytes: Int64(data.count), modifiedAt: modifiedAt)
        } catch {
#if DEBUG
            dlog("model.loader.failed path=\(path) error=\(error.localizedDescription)")
#endif
            return .parseFailed(error.localizedDescription)
        }
    }

    // MARK: - File watcher via DispatchSource

    private func startFileWatcher() {
        guard !isClosed else { return }
        stopFileWatcher()
        let fd = open(filePath, O_EVTONLY)
        guard fd >= 0 else { return }
        let generation = UUID()

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend],
            queue: watchQueue
        )

        source.setEventHandler { [weak self] in
            let flags = source.data
            DispatchQueue.main.async {
                guard let self, self.watchState.generation == generation else { return }
                if flags.contains(.delete) || flags.contains(.rename) {
                    self.stopFileWatcher()
                    self.loadFileContent()
                    if FileManager.default.fileExists(atPath: self.filePath) {
                        self.startFileWatcher()
                    }
                    if self.watchState.resource == nil {
                        self.scheduleReattach(attempt: 1)
                    }
                } else {
                    if case .debouncing(_, _, _, let pending) = self.watchState {
                        pending.cancel()
                    }
                    let reloadToken = UUID()
                    let reload = DispatchWorkItem { [weak self] in
                        guard let self,
                              case .debouncing(let currentGeneration, let currentSource, let currentReload, _) = self.watchState,
                              currentGeneration == generation, currentReload == reloadToken else { return }
                        self.watchState = .watching(generation, currentSource)
                        self.loadFileContent()
                    }
                    guard let resource = self.watchState.resource else { return }
                    self.watchState = .debouncing(generation, resource, reloadToken, reload)
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.reloadCoalesceDelay, execute: reload)
                }
            }
        }

        source.setCancelHandler {
            Darwin.close(fd)
        }

        watchState = .watching(generation, WatchResource(source: source))
        source.resume()
    }

    /// Retry reattaching the file watcher up to `maxReattachAttempts` times.
    /// Handles atomic-rename saves from OpenSCAD, CadQuery, and Blender.
    private func scheduleReattach(attempt: Int) {
        guard !isClosed, attempt <= Self.maxReattachAttempts else { return }
        let generation = UUID()
        watchState = .reattaching(generation, attempt)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reattachDelay) { [weak self] in
            guard let self,
                  case .reattaching(let currentGeneration, let currentAttempt) = self.watchState,
                  currentGeneration == generation, currentAttempt == attempt else { return }
            self.watchState = .stopped
            if FileManager.default.fileExists(atPath: self.filePath) {
                self.loadFileContent()
                self.startFileWatcher()
            } else {
                self.scheduleReattach(attempt: attempt + 1)
            }
        }
    }

    private func stopFileWatcher() {
        if case .debouncing(_, _, _, let pending) = watchState {
            pending.cancel()
        }
        watchState.resource?.source.cancel()
        if !isClosed { watchState = .stopped }
    }
}
