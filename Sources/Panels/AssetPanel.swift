import AppKit
import Foundation
import Bonsplit
import Combine
import ImageIO
import UniformTypeIdentifiers

// MARK: - ModelFileFormat

enum ModelFileFormat: String, Codable, Sendable, CaseIterable {
    case glb
    case gltf
    case stl
    case obj
    case threemf = "3mf"
    case usdz

    init?(filePath: String) {
        self.init(rawValue: (filePath as NSString).pathExtension.lowercased())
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

// MARK: - AssetFileFormat

/// What an asset panel shows, picked from the file extension.
enum AssetFileFormat: Equatable, Sendable {
    /// A raster image; carries the lowercased file extension.
    case image(String)
    case model(ModelFileFormat)

    init?(filePath: String) {
        switch PanelFileKind(path: filePath) {
        case .image:
            self = .image((filePath as NSString).pathExtension.lowercased())
        case .model:
            guard let format = ModelFileFormat(filePath: filePath) else { return nil }
            self = .model(format)
        case .markdown, nil:
            return nil
        }
    }

    var badgeLabel: String {
        switch self {
        case .image(let fileExtension): return fileExtension.uppercased()
        case .model(let format): return format.badgeLabel
        }
    }
}

// MARK: - Loaded content

/// A decoded raster image. `CGImage` is immutable, so handing one across threads is safe.
struct LoadedAssetImage: @unchecked Sendable {
    let cgImage: CGImage
    /// Upright pixel size of the file's image. `cgImage` is smaller when the decode was capped.
    let pixelWidth: Int
    let pixelHeight: Int
    /// Container format reported by ImageIO, e.g. `PNG` or `HEIC`.
    let typeName: String
    /// Frames in the file; animated GIF and WebP have more than one.
    let frameCount: Int

    var isDownsampled: Bool { cgImage.width < pixelWidth || cgImage.height < pixelHeight }
}

enum AssetContent: Sendable {
    case image(LoadedAssetImage)
    case model(LoadedModelScene)
}

struct LoadedAsset: Sendable {
    let content: AssetContent
    let fileSizeBytes: Int64
    /// Grows with every successful load, so viewers swap content in place when it changes.
    let revision: Int
}

/// The file's lifecycle in an asset panel. A failed reload keeps the last good content on screen
/// with the error beside it; a missing, oversized or unreadable file clears it.
enum AssetLoadState {
    case loading
    case loaded(LoadedAsset)
    case failed(String)
    case reloadFailed(LoadedAsset, String)
}

// MARK: - AssetPanel

/// A panel that previews an image (`.png`, `.jpg`, `.heic`, `.gif`, `.webp`, `.avif`, `.svg`, ...) or a
/// 3D model (`.glb`, `.gltf`, `.stl`, `.obj`, `.3mf`, `.usdz`) with live file watching. When the
/// file changes on disk it reloads in place, keeping the image zoom or the model camera.
@MainActor
final class AssetPanel: Panel, ObservableObject {
    let id: UUID
    let panelType: PanelType = .asset

    /// Absolute path to the file being previewed.
    let filePath: String

    /// Format derived from `filePath`'s extension; nil when the extension is not supported.
    let format: AssetFileFormat?

    private(set) var workspaceId: UUID

    /// Title shown in the tab bar (filename).
    @Published private(set) var displayTitle: String = ""

    /// SF Symbol icon for the tab bar.
    var displayIcon: String? {
        if case .image = format { return "photo" }
        return "cube.transparent"
    }

    var isDirty: Bool { false }

    @Published private(set) var loadState: AssetLoadState = .loading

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

    /// Maximum file size read into memory (50 MB).
    nonisolated static let maxFileBytes = 50 * 1024 * 1024

    /// Longest side of a decoded image. Larger images are downsampled to this size, which bounds
    /// a decode at 256 MB of pixels.
    nonisolated static let maxDecodedPixelSide = 8192

    // MARK: - Derived state

    /// The content on screen: the latest successful load, kept while a reload fails.
    var loadedAsset: LoadedAsset? {
        switch loadState {
        case .loaded(let asset), .reloadFailed(let asset, _): return asset
        case .loading, .failed: return nil
        }
    }

    /// Error message shown when the file cannot be read, exceeds the size cap, or fails to decode.
    var loadError: String? {
        switch loadState {
        case .failed(let message), .reloadFailed(_, let message): return message
        case .loading, .loaded: return nil
        }
    }

    var loadedScene: LoadedModelScene? {
        if case .model(let scene)? = loadedAsset?.content { return scene }
        return nil
    }

    var loadedImage: LoadedAssetImage? {
        if case .image(let image)? = loadedAsset?.content { return image }
        return nil
    }

    /// Geometry metrics of the loaded model.
    var metrics: ModelMetrics? { loadedScene?.metrics }

    /// Revision of the content on screen; 0 when nothing is loaded.
    var reloadRevision: Int { loadedAsset?.revision ?? 0 }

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
    private let watchQueue = DispatchQueue(label: "com.darkroom.programa.asset-file-watch", qos: .utility)

    /// Maximum number of reattach attempts after a file delete/rename event (atomic saves).
    private static let maxReattachAttempts = 6
    /// Delay between reattach attempts (total window: attempts * delay = 3s).
    private static let reattachDelay: TimeInterval = 0.5
    /// Content-change events inside this window collapse into one reload.
    private nonisolated static let reloadCoalesceDelay: TimeInterval = 0.15

    /// Reads run one at a time, so a burst of saves never holds several decoded copies of a
    /// large file in memory. A request made while one runs is queued as a single follow-up read.
    private enum LoadWork {
        case idle
        case reading
        case readingThenReload
    }

    private var loadWork: LoadWork = .idle
    /// Source of `LoadedAsset.revision`.
    private var contentRevision: Int = 0

    // MARK: - Init

    init(workspaceId: UUID, filePath: String) {
        self.id = UUID()
        self.workspaceId = workspaceId
        self.filePath = filePath
        self.format = AssetFileFormat(filePath: filePath)
        self.displayTitle = (filePath as NSString).lastPathComponent

        loadFileContent()
        startFileWatcher()
        if watchState.resource == nil {
            // Session restore or an in-flight export can create the panel before the file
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
        // Asset preview panel is non-text-editing; no first responder to manage.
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

    /// Manually re-reads the file from disk and reattaches the watcher if needed.
    func reloadNow() {
        guard !isClosed else { return }
        loadFileContent()
        if watchState.resource == nil {
            startFileWatcher()
        }
    }

    /// Sends a structured note (with an optional viewport snapshot PNG) to the active terminal
    /// panel in this workspace.
    @discardableResult
    func sendNoteToAgent(note: String, snapshotPNG: Data?) -> Bool {
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNote.isEmpty else { return false }

        let snapshotPath = snapshotPNG.flatMap { Self.writeSnapshotPNG($0) }
        let message = Self.composeAgentMessage(
            filename: displayTitle,
            filePath: filePath,
            content: loadedAsset?.content,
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
        content: AssetContent?,
        snapshotPath: String?,
        note: String
    ) -> String {
        var lines: [String] = []
        switch content {
        case .image(let image):
            lines.append("Image Note — \(filename)")
            lines.append("File: \(filePath)")
            lines.append("Image: \(image.pixelWidth) × \(image.pixelHeight) px \(image.typeName)")
        case .model(let scene):
            lines.append("3D Model Note — \(filename)")
            lines.append("File: \(filePath)")
            let metrics = scene.metrics
            var summary = "Geometry: \(metrics.formattedDimensions) (\(metrics.triangles) triangles"
            if let volume = metrics.formattedVolume {
                summary += ", \(volume)"
            }
            summary += ")"
            lines.append(summary)
        case nil:
            lines.append("Note — \(filename)")
            lines.append("File: \(filePath)")
        }
        if let snapshotPath {
            lines.append("Snapshot: \(snapshotPath)")
        }
        lines.append("Note: \(note)")
        return lines.joined(separator: "\n")
    }

    // MARK: - File I/O

    private enum LoadedFileResult: Sendable {
        case loaded(AssetContent, fileSizeBytes: Int64)
        case decodeFailed(String)
        case tooLarge
        case unavailable
    }

    /// Reads and decodes the file off the main thread and publishes the result when it lands.
    /// While a read runs, further requests collapse into one read after it, so the last
    /// result on screen always comes from a read that started after the latest change.
    private func loadFileContent() {
        guard !isClosed else { return }
        guard let format else {
            loadState = .failed(String(
                localized: "asset.error.unsupportedFormat",
                defaultValue: "Programa cannot preview this file format."
            ))
            return
        }

        switch loadWork {
        case .reading, .readingThenReload:
            loadWork = .readingThenReload
            return
        case .idle:
            loadWork = .reading
        }
        let path = filePath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.readAndDecodeFile(atPath: path, format: format, maxBytes: Self.maxFileBytes)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishRead(result)
                }
            }
        }
    }

    private func finishRead(_ result: LoadedFileResult) {
        guard !isClosed else { return }
        let reloadAgain: Bool
        if case .readingThenReload = loadWork { reloadAgain = true } else { reloadAgain = false }
        loadWork = .idle
        applyLoadedFile(result)
        if reloadAgain {
            loadFileContent()
        }
    }

    private func applyLoadedFile(_ result: LoadedFileResult) {
        switch result {
        case .loaded(let content, let sizeBytes):
            contentRevision += 1
            loadState = .loaded(LoadedAsset(content: content, fileSizeBytes: sizeBytes, revision: contentRevision))
        case .decodeFailed(let message):
            if let current = loadedAsset {
                loadState = .reloadFailed(current, message)
            } else {
                loadState = .failed(message)
            }
        case .tooLarge:
            loadState = .failed(tooLargeMessage)
        case .unavailable:
            loadState = .failed(unavailableMessage)
        }
    }

    private var tooLargeMessage: String {
        if case .image = format {
            return String(localized: "asset.image.error.fileTooLarge", defaultValue: "This image exceeds the 50 MB size limit.")
        }
        return String(localized: "model.error.fileTooLarge", defaultValue: "This 3D model exceeds the 50 MB size limit.")
    }

    private var unavailableMessage: String {
        if case .image = format {
            return String(
                localized: "asset.image.error.fileUnavailable",
                defaultValue: "The image file could not be read. It may have been moved or deleted."
            )
        }
        return String(
            localized: "model.error.fileUnavailable",
            defaultValue: "The model file could not be read. It may have been moved or deleted."
        )
    }

    /// Reads up to `maxBytes` from a regular file (symlinks followed) and decodes it off-main.
    /// Returns `.unavailable` for missing, unreadable, or non-regular files.
    private nonisolated static func readAndDecodeFile(
        atPath path: String,
        format: AssetFileFormat,
        maxBytes: Int
    ) -> LoadedFileResult {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return .unavailable
        }
        if info.st_size > Int64(maxBytes) {
            return .tooLarge
        }
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return .unavailable
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1) ?? Data() else {
            return .unavailable
        }
        if data.count > maxBytes {
            return .tooLarge
        }
        let sizeBytes = Int64(data.count)

        switch format {
        case .image(let fileExtension):
            let decoded = fileExtension == "svg"
                ? decodeSVG(data: data)
                : decodeImage(data: data, fileExtension: fileExtension)
            guard let image = decoded else {
#if DEBUG
                dlog("asset.image.decodeFailed path=\(path)")
#endif
                return .decodeFailed(String(
                    localized: "asset.image.error.undecodable",
                    defaultValue: "This file could not be decoded as an image. It may be damaged or use a variant macOS cannot read."
                ))
            }
            return .loaded(.image(image), fileSizeBytes: sizeBytes)
        case .model(let modelFormat):
            do {
                let fileURL = URL(fileURLWithPath: path)
                let scene = try ModelMeshLoader.load(data: data, fileURL: fileURL, format: modelFormat)
                return .loaded(.model(scene), fileSizeBytes: sizeBytes)
            } catch {
#if DEBUG
                dlog("model.loader.failed path=\(path) error=\(error.localizedDescription)")
#endif
                return .decodeFailed(error.localizedDescription)
            }
        }
    }

    /// Decodes the first frame upright (EXIF orientation applied), capped at `maxDecodedPixelSide`.
    /// `ShouldCacheImmediately` decodes the pixels here, off-main, instead of at first draw.
    nonisolated static func decodeImage(data: Data, fileExtension: String) -> LoadedAssetImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              rawWidth > 0, rawHeight > 0 else {
            return nil
        }
        // Orientations 5-8 rotate by 90 degrees, so the upright image swaps width and height.
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let width = swapsAxes ? rawHeight : rawWidth
        let height = swapsAxes ? rawWidth : rawHeight

        // SHORTCUT: animated GIF and WebP show their first frame. ceiling: no playback.
        // upgrade: drive frames with CGAnimateImageDataWithBlock when animation previews are wanted.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(width, height), maxDecodedPixelSide),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let typeName = (CGImageSourceGetType(source) as String?)
            .flatMap { UTType($0)?.preferredFilenameExtension }?
            .uppercased() ?? fileExtension.uppercased()
        return LoadedAssetImage(
            cgImage: cgImage,
            pixelWidth: width,
            pixelHeight: height,
            typeName: typeName,
            frameCount: CGImageSourceGetCount(source)
        )
    }

    /// Rasterizes an SVG through `NSImage`, which reads SVG with CoreSVG. The size readout keeps the
    /// SVG's own width and height; the bitmap is drawn at up to 4x that (at least 2048 px on the long
    /// side, at most `maxDecodedPixelSide`) so zooming in stays sharp.
    nonisolated static let maxSVGSide: CGFloat = 65536

    nonisolated static func decodeSVG(data: Data) -> LoadedAssetImage? {
        // SHORTCUT: one raster per load. ceiling: blurs past ~4x zoom on small SVGs.
        // upgrade: re-render at the visible zoom when users inspect fine SVG detail.
        guard let image = NSImage(data: data) else { return nil }
        guard image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0 else { return nil }
        // Scale absurd declared sizes down to 65536 on the long side so the layout size stays bounded.
        let fit = min(1, maxSVGSide / max(image.size.width, image.size.height))
        let size = NSSize(width: image.size.width * fit, height: image.size.height * fit)
        guard size.width >= 1, size.height >= 1 else { return nil }
        let longSide = max(size.width, size.height)
        let scale = min(CGFloat(maxDecodedPixelSide) / longSide, max(4, 2048 / longSide))
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        // The current graphics context is per thread, so drawing here does not touch the main thread's.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return nil }
        return LoadedAssetImage(
            cgImage: cgImage,
            pixelWidth: max(1, Int(size.width.rounded())),
            pixelHeight: max(1, Int(size.height.rounded())),
            typeName: "SVG",
            frameCount: 1
        )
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
    /// Handles atomic-rename saves from image editors, OpenSCAD, CadQuery, and Blender.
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
