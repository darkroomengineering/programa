import Foundation

/// The Programa panel that shows a file, chosen by its extension. The app (cmd-click, Markdown
/// links, `asset.open`) and the `programa open` CLI share this file so they classify a path the
/// same way.
enum PanelFileKind: Equatable, Sendable {
    case markdown
    case image
    case model

    static let markdownExtensions: Set<String> = ["md", "markdown"]
    /// Raster formats ImageIO decodes, plus SVG, which `AssetPanel` rasterizes. PDF is not an image here.
    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "avif", "jxl", "tiff", "tif", "bmp", "ico", "svg",
    ]
    static let modelExtensions: Set<String> = ["glb", "gltf", "stl", "obj", "3mf", "usdz"]

    init?(path: String) {
        let ext = (path as NSString).pathExtension.lowercased()
        if Self.markdownExtensions.contains(ext) {
            self = .markdown
        } else if Self.imageExtensions.contains(ext) {
            self = .image
        } else if Self.modelExtensions.contains(ext) {
            self = .model
        } else {
            return nil
        }
    }

    /// Images and 3D models share the asset panel; Markdown has its own.
    var opensInAssetPanel: Bool { self != .markdown }

    /// `.ext` list for error messages and help text, sorted for stable output.
    static func dottedList(_ extensions: Set<String>) -> String {
        extensions.sorted().map { ".\($0)" }.joined(separator: ", ")
    }
}
