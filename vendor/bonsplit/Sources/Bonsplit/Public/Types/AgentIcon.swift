import AppKit

/// The image a tab or sidebar row shows for the agent running in it.
public enum AgentIcon: Hashable, Sendable {
    /// Asset-catalog image name, resolved in the host app's main bundle.
    case asset(String)
    /// A macOS app's icon, named by bundle identifier or by an absolute `.app` path.
    case appBundle(String)
}

/// Plain strings are `.asset`; `.appBundle` is a keyed object.
extension AgentIcon: Codable {
    private enum CodingKeys: String, CodingKey {
        case appBundle
    }

    public init(from decoder: Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            self = .asset(name)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self = .appBundle(try container.decode(String.self, forKey: .appBundle))
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .asset(let name):
            var container = encoder.singleValueContainer()
            try container.encode(name)
        case .appBundle(let target):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(target, forKey: .appBundle)
        }
    }
}

extension AgentIcon {
    /// The app a `.appBundle` value names: an absolute `.app` path that exists, or the
    /// installed application for a bundle identifier. Nil for `.asset` and for apps not found.
    public var appURL: URL? {
        guard case .appBundle(let target) = self else { return nil }
        if target.hasPrefix("/") {
            var isDirectory: ObjCBool = false
            guard target.hasSuffix(".app"),
                  FileManager.default.fileExists(atPath: target, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return URL(fileURLWithPath: target, isDirectory: true)
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: target)
    }
}

/// Turns an `AgentIcon` into an `NSImage` for the AppKit renderers. App icons are cached by
/// target so repeated renders do not hit LaunchServices.
public enum AgentIconImageResolver {
    private static let appIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 32
        return cache
    }()

    public static func image(for icon: AgentIcon) -> NSImage? {
        switch icon {
        case .asset(let name):
            return NSImage(named: name)
        case .appBundle(let target):
            let key = target as NSString
            if let cached = appIconCache.object(forKey: key) { return cached }
            guard let url = icon.appURL else { return nil }
            let image = NSWorkspace.shared.icon(forFile: url.path)
            appIconCache.setObject(image, forKey: key)
            return image
        }
    }
}
