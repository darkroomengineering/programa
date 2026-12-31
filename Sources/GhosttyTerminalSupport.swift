import Foundation
import SwiftUI
import AppKit
import Darwin
import Bonsplit
import UniformTypeIdentifiers

// MARK: - GhosttyTerminalView Support

@_silgen_name("ghostty_surface_clear_selection")
func ghostty_surface_clear_selection_compat(_ surface: ghostty_surface_t) -> Bool

@_silgen_name("ghostty_surface_select_cursor_cell")
func ghostty_surface_select_cursor_cell_compat(_ surface: ghostty_surface_t) -> Bool

#if os(macOS)
/// The whole-window glass backdrop is opt-in on every macOS version. On macOS 26+ the
/// system sidebar split item draws its own floating glass over the opaque window.
func programaShouldApplyWindowGlass(
    bgGlassEnabled: Bool,
    performanceOverride: Bool? = nil
) -> Bool {
    performanceOverride ?? bgGlassEnabled
}

func programaShouldUseTransparentBackgroundWindow() -> Bool {
    let defaults = UserDefaults.standard
    let bgGlassEnabled = defaults.object(forKey: "bgGlassEnabled") as? Bool ?? false
    return programaShouldApplyWindowGlass(
        bgGlassEnabled: bgGlassEnabled,
        performanceOverride: ProgramaGlassSettings.startupOverride(for: .window)
    )
}

func programaShouldUseClearWindowBackground(for opacity: Double) -> Bool {
    // The glass backdrop samples BEHIND the window, which requires a
    // non-opaque window — same compositing the translucent-terminal mode has
    // always used (standard frame, no custom masks, so no corner artifacts).
    programaShouldUseTransparentBackgroundWindow() || opacity < 0.999
}

func programaTransparentWindowBaseColor() -> NSColor {
    // A tiny non-zero alpha matches Ghostty's window compositing behavior on macOS and
    // avoids visual artifacts that can happen with a fully clear window background.
    NSColor.white.withAlphaComponent(0.001)
}
#endif

#if DEBUG
private func programaChildExitProbePath() -> String? {
    let env = ProcessInfo.processInfo.environment
    guard env["PROGRAMA_UI_TEST_CHILD_EXIT_KEYBOARD_SETUP"] == "1",
          let path = env["PROGRAMA_UI_TEST_CHILD_EXIT_KEYBOARD_PATH"],
          !path.isEmpty else {
        return nil
    }
    return path
}

private func programaLoadChildExitProbe(at path: String) -> [String: String] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
        return [:]
    }
    return object
}

func programaWriteChildExitProbe(_ updates: [String: String], increments: [String: Int] = [:]) {
    guard let path = programaChildExitProbePath() else { return }
    var payload = programaLoadChildExitProbe(at: path)
    for (key, by) in increments {
        let current = Int(payload[key] ?? "") ?? 0
        payload[key] = String(current + by)
    }
    for (key, value) in updates {
        payload[key] = value
    }
    guard let out = try? JSONSerialization.data(withJSONObject: payload) else { return }
    try? out.write(to: URL(fileURLWithPath: path), options: .atomic)
}

func programaScalarHex(_ value: String?) -> String {
    guard let value else { return "" }
    return value.unicodeScalars
        .map { String(format: "%04X", $0.value) }
        .joined(separator: ",")
}
#endif

/// The part of an OSC 52 clipboard write the confirmation sheet shows: the first lines and
/// characters, plus the full size when something was cut.
struct ClipboardWritePreview: Equatable {
    static let maxLines = 8
    static let maxCharacters = 500

    let text: String
    let isTruncated: Bool
    let byteCount: Int
    let lineCount: Int

    init(_ contents: String) {
        var lines: [Substring] = []
        var count = 0
        contents.enumerateSubstrings(
            in: contents.startIndex..., options: [.byLines, .substringNotRequired]
        ) { _, range, enclosing, stop in
            count += 1
            if count <= Self.maxLines { lines.append(contents[range]) }
            if count == Self.maxLines, let remaining = Self.asciiLineCount(contents[enclosing.upperBound...]) {
                count += remaining
                stop = true
            }
        }
        byteCount = contents.utf8.count
        lineCount = count
        let shownLines = lines.joined(separator: "\n")
        let shown = String(shownLines.prefix(Self.maxCharacters))
        text = shown
        isTruncated = count > Self.maxLines || shown.count < shownLines.count
    }

    // Foundation handles Unicode boundaries. In an ASCII tail only CR, LF and CRLF end lines.
    private static func asciiLineCount(_ tail: Substring) -> Int? {
        let lf = UInt8(ascii: "\n")
        let cr = UInt8(ascii: "\r")
        var previous = lf
        var count = 0
        for byte in tail.utf8 {
            guard byte < 0x80 else { return nil }
            if byte == cr || (byte == lf && previous != cr) { count += 1 }
            previous = byte
        }
        return count + (previous == cr || previous == lf ? 0 : 1)
    }
}

enum GhosttyPasteboardHelper {
    private static let selectionPasteboard = NSPasteboard(
        name: NSPasteboard.Name("com.mitchellh.ghostty.selection")
    )
    private static let utf8PlainTextType = NSPasteboard.PasteboardType("public.utf8-plain-text")
    private static let shellEscapeCharacters = "\\ ()[]{}<>\"'`!#$&;|*?~\t"
    private static let temporaryImageFilenamePrefix = "clipboard-"
    private static let objectReplacementCharacter = Character(UnicodeScalar(0xFFFC)!)

    static func pasteboard(for location: ghostty_clipboard_e) -> NSPasteboard? {
        switch location {
        case GHOSTTY_CLIPBOARD_STANDARD:
            return .general
        case GHOSTTY_CLIPBOARD_SELECTION:
            return selectionPasteboard
        default:
            return nil
        }
    }

    static func normalizeLineEndings(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\u{2028}" || $0 == "\u{2029}" }) else {
            return text
        }
        // Keep Foundation's matching rules for Unicode, including variation selectors after CR.
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            let cr = UInt8(ascii: "\r")
            let lf = UInt8(ascii: "\n")
            var bytes = Array(text.utf8)
            var write = 0
            var previousWasCR = false
            for read in bytes.indices {
                let byte = bytes[read]
                if !(previousWasCR && byte == lf) {
                    bytes[write] = byte == cr ? lf : byte
                    write += 1
                }
                previousWasCR = byte == cr
            }
            return String(decoding: bytes[..<write], as: UTF8.self)
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
    }

    static func stringContents(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
           !urls.isEmpty {
            return urls
                .map { $0.isFileURL ? escapeForShell($0.path) : $0.absoluteString }
                .joined(separator: " ")
        }

        if hasImageData(in: pasteboard) {
            if let html = pasteboard.string(forType: .html),
               htmlHasNoVisibleText(html) {
                return nil
            }
            if let richText = richTextContents(from: pasteboard) {
                return normalizeLineEndings(richText)
            }
            return nil
        }

        if let value = plainTextContents(from: pasteboard) {
            return normalizeLineEndings(value)
        }

        if let richText = richTextContents(from: pasteboard) {
            return normalizeLineEndings(richText)
        }
        return nil
    }

    static func isImageOnlyPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        guard hasImageData(in: pasteboard) else { return false }
        if !fileURLs(from: pasteboard).isEmpty {
            return false
        }
        return stringContents(from: pasteboard) == nil
    }

    static func pasteboardType(forMime mime: String) -> NSPasteboard.PasteboardType? {
        guard !mime.isEmpty else { return nil }
        if mime == "text/plain" {
            return .string
        }
        if let utType = UTType(mimeType: mime), !utType.isDynamic {
            return NSPasteboard.PasteboardType(utType.identifier)
        }
        return NSPasteboard.PasteboardType(mime)
    }

    private static func normalizedMime(for type: NSPasteboard.PasteboardType) -> String? {
        if let mime = UTType(type.rawValue)?.preferredMIMEType {
            return mime == "text/plain;charset=utf-8" ? "text/plain" : mime
        }
        // Preserve custom literal MIME types written directly as PasteboardType rawValues
        // (e.g. "application/x-programa-custom"), matching `pasteboardType(forMime:)`.
        let raw = type.rawValue
        if raw.contains("/"),
           !raw.hasPrefix("/"),
           !raw.hasSuffix("/"),
           !raw.contains(where: \.isWhitespace) {
            return raw
        }
        return nil
    }

    private static func availableMimeEntries(
        in pasteboard: NSPasteboard
    ) -> [(mime: String, concreteType: NSPasteboard.PasteboardType?)] {
        var result: [(mime: String, concreteType: NSPasteboard.PasteboardType?)] = []
        var seen = Set<String>()
        let availableTypes = pasteboard.types ?? []

        let hasFileURL = availableTypes.contains(.fileURL)
        let hasTextSource = hasFileURL || availableTypes.contains { type in
            isPlainTextType(type)
                || type == .html
                || type == .rtf
                || type == .rtfd
                || normalizedMime(for: type) == "text/plain"
        }
        if hasTextSource {
            result.append((mime: "text/plain", concreteType: nil))
            seen.insert("text/plain")
        }

        if hasFileURL {
            result.append((mime: "text/uri-list", concreteType: nil))
            seen.insert("text/uri-list")
        }

        for type in availableTypes {
            guard let mime = normalizedMime(for: type),
                  seen.insert(mime).inserted else { continue }
            result.append((mime: mime, concreteType: type))
        }

        return result
    }

    static func availableMimes(in pasteboard: NSPasteboard) -> [String] {
        availableMimeEntries(in: pasteboard).map(\.mime)
    }

    static func clipboardData(
        forMime mime: String,
        from pasteboard: NSPasteboard,
        allowTempImagePathFallback: Bool = false
    ) -> Data? {
        let concreteType = availableMimeEntries(in: pasteboard)
            .first(where: { $0.mime == mime })?
            .concreteType
        return clipboardData(
            forMime: mime,
            from: pasteboard,
            concreteType: concreteType,
            allowTempImagePathFallback: allowTempImagePathFallback
        )
    }

    private static func clipboardData(
        forMime mime: String,
        from pasteboard: NSPasteboard,
        concreteType: NSPasteboard.PasteboardType?,
        allowTempImagePathFallback: Bool
    ) -> Data? {
        switch mime {
        case "text/plain":
            if allowTempImagePathFallback {
                switch TerminalPasteboardPlanner.plan(pasteboard: pasteboard, mode: .paste) {
                case .insertText(let text):
                    return Data(text.utf8)
                case .reject:
                    return nil
                }
            }
            if let text = stringContents(from: pasteboard), !text.isEmpty {
                return Data(text.utf8)
            }
            if let rawURL = pasteboard.string(forType: .URL), !rawURL.isEmpty {
                return Data(escapeForShell(rawURL).utf8)
            }
            return nil
        case "text/uri-list":
            let urls = fileURLs(from: pasteboard)
            guard !urls.isEmpty else { return nil }
            return Data(urls.map { $0.absoluteString + "\r\n" }.joined().utf8)
        default:
            if let concreteType, let data = pasteboard.data(forType: concreteType) {
                return data
            }
            guard let type = pasteboardType(forMime: mime) else { return nil }
            return pasteboard.data(forType: type)
        }
    }

    static func readClipboardRepresentations(
        from pasteboard: NSPasteboard,
        requestedMimes: [String],
        list: Bool
    ) -> (contents: [(mime: String, data: Data)], available: [String]) {
        // Only synthesize a temporary PNG path when handling a plain single-MIME
        // text paste (e.g. Cmd+V in a shell/editor). Multi-MIME and DEC mode 5522
        // reads expect raw representations (like image/png) without creating temp files.
        let allowTempImagePathFallback = !list
            && requestedMimes.count == 1
            && requestedMimes.first == "text/plain"
        let mimeEntries = availableMimeEntries(in: pasteboard)
        let concreteTypeByMime = Dictionary(
            mimeEntries.compactMap { entry in
                entry.concreteType.map { (entry.mime, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        var contents: [(mime: String, data: Data)] = []
        var seen = Set<String>()
        for mime in requestedMimes {
            guard seen.insert(mime).inserted else { continue }
            guard let data = clipboardData(
                forMime: mime,
                from: pasteboard,
                concreteType: concreteTypeByMime[mime],
                allowTempImagePathFallback: allowTempImagePathFallback
            ) else { continue }
            contents.append((mime: mime, data: data))
        }
        let available = list ? mimeEntries.map(\.mime) : []
        return (contents: contents, available: available)
    }

    private static func richTextContents(from pasteboard: NSPasteboard) -> String? {
        if let htmlText = attributedStringContents(from: pasteboard, type: .html, documentType: .html) {
            return htmlText
        }
        if let rtfText = attributedStringContents(from: pasteboard, type: .rtf, documentType: .rtf) {
            return rtfText
        }
        return attributedStringContents(from: pasteboard, type: .rtfd, documentType: .rtfd)
    }

    private static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let itemURLs = (pasteboard.pasteboardItems ?? []).compactMap { item -> URL? in
            guard let plist = item.propertyList(forType: .fileURL),
                  let url = NSURL(pasteboardPropertyList: plist, ofType: .fileURL) as URL?,
                  url.isFileURL else {
                return nil
            }
            return url
        }
        if !itemURLs.isEmpty {
            return itemURLs
        }
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] else {
            return []
        }
        return urls.filter(\.isFileURL)
    }

    static func hasString(for location: ghostty_clipboard_e) -> Bool {
        guard let pasteboard = pasteboard(for: location) else { return false }
        return hasPasteableContents(in: pasteboard)
    }

    static func writeString(_ string: String, to location: ghostty_clipboard_e) {
        // An empty OSC 52 write (`ESC ] 52 ; c ; BEL`) carries nothing to paste; writing it would only wipe what the user copied.
        guard !string.isEmpty, let pasteboard = pasteboard(for: location) else { return }
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    static func escapeForShell(_ value: String) -> String {
        if value.contains(where: { $0 == "\n" || $0 == "\r" }) {
            return shellSingleQuoted(value)
        }
        var result = value
        for char in shellEscapeCharacters {
            result = result.replacingOccurrences(of: String(char), with: "\\\(char)")
        }
        return result
    }

    static func shellSingleQuoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    private static func attributedStringContents(
        from pasteboard: NSPasteboard,
        type: NSPasteboard.PasteboardType,
        documentType: NSAttributedString.DocumentType
    ) -> String? {
        let attributed = attributedString(
            from: pasteboard,
            type: type,
            documentType: documentType
        )

        let sanitized = attributed?.string
            .split(separator: objectReplacementCharacter, omittingEmptySubsequences: false)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let sanitized, !sanitized.isEmpty else { return nil }
        return sanitized
    }

    private static func plainTextContents(from pasteboard: NSPasteboard) -> String? {
        for type in pasteboard.types ?? [] {
            guard isPlainTextType(type) else { continue }
            guard let value = pasteboard.string(forType: type), !value.isEmpty else { continue }
            return value
        }

        return nil
    }

    private static func hasPasteableContents(in pasteboard: NSPasteboard) -> Bool {
        let types = pasteboard.types ?? []
        if types.contains(.fileURL) || types.contains(.html) || types.contains(.rtf) || types.contains(.rtfd) {
            return true
        }
        if types.contains(where: isPlainTextType) {
            return true
        }
        return hasImageData(in: pasteboard)
    }

    private static func isPlainTextType(_ type: NSPasteboard.PasteboardType) -> Bool {
        if type == .string || type == utf8PlainTextType {
            return true
        }

        guard type != .html,
              type != .rtf,
              type != .rtfd,
              type != .fileURL,
              let utType = UTType(type.rawValue) else { return false }

        return utType.conforms(to: .plainText)
    }

    private static func attributedString(
        from pasteboard: NSPasteboard,
        type: NSPasteboard.PasteboardType,
        documentType: NSAttributedString.DocumentType
    ) -> NSAttributedString? {
        let data =
            pasteboard.data(forType: type)
            ?? pasteboard.string(forType: type)?.data(using: .utf8)
        guard let data else { return nil }

        return try? NSAttributedString(
            data: data,
            options: [
                .documentType: documentType,
                .characterEncoding: String.Encoding.utf8.rawValue
            ],
            documentAttributes: nil
        )
    }

    private static func rtfdAttachmentImageRepresentation(
        in pasteboard: NSPasteboard
    ) -> (data: Data, fileExtension: String)? {
        guard let attributed = attributedString(
            from: pasteboard,
            type: .rtfd,
            documentType: .rtfd
        ) else { return nil }

        var result: (data: Data, fileExtension: String)?
        attributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, _, stop in
            guard let attachment = value as? NSTextAttachment else { return }

            if let fileWrapper = attachment.fileWrapper,
               let data = fileWrapper.regularFileContents,
               let imageRepresentation = imageAttachmentRepresentation(
                data: data,
                preferredFilename: fileWrapper.preferredFilename
               ) {
                result = imageRepresentation
                stop.pointee = true
            }
        }

        return result
    }

    private static func imageAttachmentRepresentation(
        data: Data,
        preferredFilename: String?
    ) -> (data: Data, fileExtension: String)? {
        let pathExtension =
            (preferredFilename as NSString?)?.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        if let type = !pathExtension.isEmpty ? UTType(filenameExtension: pathExtension) : nil,
           type.conforms(to: .image),
           let fileExtension = type.preferredFilenameExtension ?? nonEmpty(pathExtension) {
            return (data, fileExtension)
        }

        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              let typeIdentifier = CGImageSourceGetType(imageSource) as String?,
              let type = UTType(typeIdentifier),
              type.conforms(to: .image),
              let fileExtension = type.preferredFilenameExtension else { return nil }
        return (data, fileExtension)
    }

    private static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func hasImageData(in pasteboard: NSPasteboard) -> Bool {
        let types = pasteboard.types ?? []
        if types.contains(.tiff) || types.contains(.png) {
            return true
        }

        return types.contains { type in
            guard let utType = UTType(type.rawValue) else { return false }
            return utType.conforms(to: .image)
        }
    }

    private static func directImageRepresentation(
        in pasteboard: NSPasteboard
    ) -> (data: Data, fileExtension: String)? {
        if let pngData = pasteboard.data(forType: .png) {
            return (pngData, "png")
        }

        for type in pasteboard.types ?? [] {
            guard type != .png,
                  type != .tiff,
                  let utType = UTType(type.rawValue),
                  utType.conforms(to: .image),
                  let imageData = pasteboard.data(forType: type),
                  let fileExtension = utType.preferredFilenameExtension,
                  !fileExtension.isEmpty else { continue }
            return (imageData, fileExtension)
        }

        return nil
    }

    private static func htmlHasNoVisibleText(_ html: String) -> Bool {
        let withoutComments = html.replacingOccurrences(
            of: "<!--[\\s\\S]*?-->",
            with: " ",
            options: .regularExpression
        )
        let withoutTags = withoutComments.replacingOccurrences(
            of: "<[^>]+>",
            with: " ",
            options: .regularExpression
        )
        let normalized = withoutTags
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#160;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty
    }

    /// When the clipboard contains only image data (or rich text that resolves to
    /// an attachment-only image), saves it as a temporary image file and returns the
    /// file URL. Returns nil if the clipboard contains text or no image.
    static func saveImageFileURLIfNeeded(
        from pasteboard: NSPasteboard = .general,
        assumeNoText: Bool = false
    ) -> URL? {
        if !assumeNoText && stringContents(from: pasteboard) != nil { return nil }

        let imageData: Data
        let fileExtension: String
        if let directImage = directImageRepresentation(in: pasteboard) {
            imageData = directImage.data
            fileExtension = directImage.fileExtension
        } else if let rtfdAttachment = rtfdAttachmentImageRepresentation(in: pasteboard) {
            imageData = rtfdAttachment.data
            fileExtension = rtfdAttachment.fileExtension
        } else {
            guard hasImageData(in: pasteboard),
                  let image = NSImage(pasteboard: pasteboard),
                  let tiffData = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiffData),
                  let pngData = bitmap.representation(using: .png, properties: [:]) else { return nil }
            imageData = pngData
            fileExtension = "png"
        }

        let maxClipboardImageSize = 10 * 1024 * 1024  // 10 MB
        guard imageData.count <= maxClipboardImageSize else {
#if DEBUG
            dlog("terminal.paste.image.rejected reason=tooLarge bytes=\(imageData.count)")
#endif
            return nil
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let timestamp = formatter.string(from: Date())
        let filename = "\(temporaryImageFilenamePrefix)\(timestamp)-\(UUID().uuidString.prefix(8)).\(fileExtension)"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)

        do {
            try imageData.write(to: fileURL)
        } catch {
#if DEBUG
            dlog("terminal.paste.image.writeFailed error=\(error.localizedDescription)")
#endif
            return nil
        }

        return fileURL
    }

    /// When the clipboard contains only image data (or rich text that resolves to
    /// an attachment-only image), saves it as a temporary image file and returns the
    /// shell-escaped file path. Returns nil if the clipboard contains text or no image.
    static func saveClipboardImageIfNeeded(
        from pasteboard: NSPasteboard = .general,
        assumeNoText: Bool = false
    ) -> String? {
        saveImageFileURLIfNeeded(from: pasteboard, assumeNoText: assumeNoText)
            .map { escapeForShell($0.path) }
    }

    /// Exactly the names `saveImageFileURLIfNeeded` writes:
    /// `clipboard-<yyyy-MM-dd-HHmmss>-<8 hex>.<ext>`. A user's own
    /// `clipboard-report.png` in the same directory never matches.
    private static let temporaryImageFilenamePattern = try? NSRegularExpression(
        pattern: "^clipboard-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}-[0-9A-Fa-f]{8}\\.[A-Za-z0-9]{1,5}$"
    )

    static func isAppWrittenTemporaryImageFilename(_ name: String) -> Bool {
        guard let temporaryImageFilenamePattern else { return false }
        let range = NSRange(name.startIndex..., in: name)
        return temporaryImageFilenamePattern.firstMatch(in: name, range: range) != nil
    }

    /// Pasted clipboard images are written to the temporary directory and
    /// handed to the shell as a path, so nothing deletes them at paste time.
    /// Removes the ones this app wrote more than `maxAge` ago. Returns the
    /// number of files removed. Run off-main at launch.
    @discardableResult
    static func removeStaleTemporaryImageFiles(
        in directory: URL = FileManager.default.temporaryDirectory,
        olderThan maxAge: TimeInterval = 24 * 60 * 60,
        now: Date = Date()
    ) -> Int {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return 0 }
        var removed = 0
        for entry in entries where isAppWrittenTemporaryImageFilename(entry.lastPathComponent) {
            guard let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modifiedAt = values.contentModificationDate,
                  now.timeIntervalSince(modifiedAt) > maxAge else { continue }
            if (try? FileManager.default.removeItem(at: entry)) != nil {
                removed += 1
            }
        }
        return removed
    }
}

#if DEBUG
func programaPasteboardStringContentsForTesting(_ pasteboard: NSPasteboard) -> String? {
    GhosttyPasteboardHelper.stringContents(from: pasteboard)
}

func programaPasteboardImageFileURLForTesting(_ pasteboard: NSPasteboard) -> URL? {
    GhosttyPasteboardHelper.saveImageFileURLIfNeeded(from: pasteboard)
}

func programaPasteboardImagePathForTesting(_ pasteboard: NSPasteboard) -> String? {
    GhosttyPasteboardHelper.saveClipboardImageIfNeeded(from: pasteboard)
}

#endif

func programaResolveQuicklookPath(
    _ rawText: String,
    cwd: String?,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
) -> String? {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    var seenPaths: Set<String> = []
    for token in programaQuicklookPathCandidates(from: trimmed) {
        let normalizedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedToken.isEmpty else { continue }

        let expandedToken = (normalizedToken as NSString).expandingTildeInPath
        let candidatePath: String
        if expandedToken.hasPrefix("/") {
            candidatePath = expandedToken
        } else {
            guard let cwd, !cwd.isEmpty else { continue }
            candidatePath = (cwd as NSString).appendingPathComponent(expandedToken)
        }

        let standardizedPath = (candidatePath as NSString).standardizingPath
        guard seenPaths.insert(standardizedPath).inserted else { continue }
        if fileExists(standardizedPath) {
            return standardizedPath
        }
    }

    return nil
}

private func programaQuicklookPathCandidates(from rawText: String) -> [String] {
    var candidates: [String] = []

    func append(_ candidate: String?) {
        guard let candidate else { return }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !candidates.contains(trimmed) else { return }
        candidates.append(trimmed)
    }

    append(rawText)

    let unescaped = programaUnescapeShellToken(rawText)
    if unescaped != rawText {
        append(unescaped)
    }

    if let unquoted = programaUnquoteShellToken(rawText) {
        append(unquoted)
        let unescapedUnquoted = programaUnescapeShellToken(unquoted)
        if unescapedUnquoted != unquoted {
            append(unescapedUnquoted)
        }
    }

    return candidates
}

private func programaUnquoteShellToken(_ token: String) -> String? {
    guard token.count >= 2,
          let first = token.first,
          let last = token.last,
          first == last,
          first == "'" || first == "\"" else {
        return nil
    }
    return String(token.dropFirst().dropLast())
}

private func programaUnescapeShellToken(_ token: String) -> String {
    var output = String.UnicodeScalarView()
    output.reserveCapacity(token.unicodeScalars.count)
    var escaping = false

    for scalar in token.unicodeScalars {
        if escaping {
            output.append(scalar)
            escaping = false
            continue
        }

        if scalar == "\\" {
            escaping = true
            continue
        }

        output.append(scalar)
    }

    if escaping {
        output.append(UnicodeScalar(0x5C)!)
    }

    return String(output)
}

func programaVisibleTerminalLines(from text: String, rows: Int) -> [String] {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    if lines.count > rows {
        return Array(lines.suffix(rows))
    }
    return lines
}

private func programaShellEscapedTokenContainingColumn(
    in line: String,
    column: Int
) -> String? {
    let characters = Array(line)
    guard !characters.isEmpty, column >= 0, column < characters.count else { return nil }

    var index = 0
    while index < characters.count {
        while index < characters.count, characters[index].isWhitespace {
            index += 1
        }
        let start = index

        while index < characters.count {
            let character = characters[index]
            guard character.isWhitespace else {
                index += 1
                continue
            }

            var backslashCount = 0
            var lookbehind = index - 1
            while lookbehind >= start, characters[lookbehind] == "\\" {
                backslashCount += 1
                lookbehind -= 1
            }

            if backslashCount % 2 == 1 {
                index += 1
                continue
            }

            break
        }

        if start < index, column >= start, column < index {
            return String(characters[start..<index])
        }
    }

    return nil
}

private func programaIsHardPathDelimiter(
    in characters: [Character],
    at index: Int
) -> Bool {
    let character = characters[index]
    if character == "\t" || character == "\n" || character == "\r" {
        return true
    }

    guard character.isWhitespace else { return false }
    let previousIsWhitespace = index > 0 && characters[index - 1].isWhitespace
    let nextIsWhitespace = (index + 1) < characters.count && characters[index + 1].isWhitespace
    return previousIsWhitespace || nextIsWhitespace
}

private func programaRawPathSegmentRange(
    in characters: [Character],
    column: Int
) -> ClosedRange<Int>? {
    guard !characters.isEmpty, column >= 0, column < characters.count else { return nil }
    guard !programaIsHardPathDelimiter(in: characters, at: column) else { return nil }

    var start = column
    while start > 0, !programaIsHardPathDelimiter(in: characters, at: start - 1) {
        start -= 1
    }

    var end = column
    while (end + 1) < characters.count, !programaIsHardPathDelimiter(in: characters, at: end + 1) {
        end += 1
    }

    return start...end
}

/// The path candidates for a clicked cell, longest first: the whole raw segment,
/// then the segment with leading words dropped one at a time, then the
/// shell-escaped token. The leading-word candidates resolve log lines such as
/// `- <file>` where a bullet or timestamp precedes the path, and must outrank the
/// single-word escaped token or a short file name would shadow the full one.
/// Dropped words always end before `column`, so the clicked cell stays inside
/// every candidate.
private func programaPathCandidatesContainingColumn(
    in line: String,
    column: Int
) -> [String] {
    var candidates: [String] = []

    func append(_ candidate: String?) {
        guard let candidate else { return }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !candidates.contains(trimmed) else { return }
        candidates.append(trimmed)
    }

    let characters = Array(line)
    let segmentRange = programaRawPathSegmentRange(in: characters, column: column)
    append(segmentRange.map { String(characters[$0]) })

    if let segmentRange {
        for index in segmentRange.lowerBound..<column where characters[index].isWhitespace {
            append(String(characters[(index + 1)...segmentRange.upperBound]))
        }
    }

    append(programaShellEscapedTokenContainingColumn(in: line, column: column))

    return candidates
}

func programaResolveVisibleLinePath(
    _ line: String,
    column: Int,
    cwd: String,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
) -> (rawToken: String, path: String)? {
    for rawToken in programaPathCandidatesContainingColumn(in: line, column: column) {
        if let resolvedPath = programaResolveQuicklookPath(rawToken, cwd: cwd, fileExists: fileExists) {
            return (rawToken, resolvedPath)
        }
    }
    return nil
}

enum TerminalOpenURLTarget: Equatable {
    case external(URL)

    var url: URL {
        switch self {
        case let .external(url):
            return url
        }
    }
}

enum GhosttyDefaultBackgroundUpdateScope: Int {
    case unscoped = 0
    case app = 1
    case surface = 2

    var logLabel: String {
        switch self {
        case .unscoped: return "unscoped"
        case .app: return "app"
        case .surface: return "surface"
        }
    }
}

/// Coalesces Ghostty background notifications so consumers only observe
/// the latest runtime background for a burst of updates.
final class GhosttyDefaultBackgroundNotificationDispatcher {
    private let coalescer: NotificationBurstCoalescer
    private let postNotification: ([AnyHashable: Any]) -> Void
    private var pendingUserInfo: [AnyHashable: Any]?
    private var pendingEventId: UInt64 = 0
    private var pendingSource: String = "unspecified"
    private let logEvent: ((String) -> Void)?

    init(
        delay: TimeInterval = 1.0 / 30.0,
        logEvent: ((String) -> Void)? = nil,
        postNotification: @escaping ([AnyHashable: Any]) -> Void = { userInfo in
            NotificationCenter.default.post(
                name: .ghosttyDefaultBackgroundDidChange,
                object: nil,
                userInfo: userInfo
            )
        }
    ) {
        coalescer = NotificationBurstCoalescer(delay: delay)
        self.logEvent = logEvent
        self.postNotification = postNotification
    }

    func signal(backgroundColor: NSColor, opacity: Double, eventId: UInt64, source: String) {
        let signalOnMain = { [self] in
            pendingEventId = eventId
            pendingSource = source
            pendingUserInfo = [
                GhosttyNotificationKey.backgroundColor: backgroundColor,
                GhosttyNotificationKey.backgroundOpacity: opacity,
                GhosttyNotificationKey.backgroundEventId: NSNumber(value: eventId),
                GhosttyNotificationKey.backgroundSource: source
            ]
            logEvent?(
                "bg notify queued id=\(eventId) source=\(source) color=\(backgroundColor.hexString()) opacity=\(String(format: "%.3f", opacity))"
            )
            coalescer.signal { [self] in
                guard let userInfo = pendingUserInfo else { return }
                let eventId = pendingEventId
                let source = pendingSource
                pendingUserInfo = nil
                logEvent?("bg notify flushed id=\(eventId) source=\(source)")
                logEvent?("bg notify posting id=\(eventId) source=\(source)")
                postNotification(userInfo)
                logEvent?("bg notify posted id=\(eventId) source=\(source)")
            }
        }

        if Thread.isMainThread {
            signalOnMain()
        } else {
            DispatchQueue.main.async(execute: signalOnMain)
        }
    }
}

private let blockedTerminalURLSchemes: Set<String> = ["javascript", "vbscript", "data"]

func isBlockedTerminalURLScheme(_ rawValue: String) -> Bool {
    // Strip ASCII control characters and surrounding whitespace before inspecting the scheme
    // so obfuscated OSC 8 script URIs (e.g. "Java\tScript:...") are rejected before URL launch.
    let cleaned = rawValue
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .filter { character in
            guard let ascii = character.asciiValue else { return true }
            return ascii >= 0x20 && ascii != 0x7F
        }
    if let parsedScheme = URL(string: cleaned)?.scheme?.lowercased(),
       blockedTerminalURLSchemes.contains(parsedScheme) {
        return true
    }
    if let colon = cleaned.firstIndex(of: ":") {
        let prefix = cleaned[..<colon].lowercased()
        if blockedTerminalURLSchemes.contains(prefix) {
            return true
        }
    }
    return false
}

func resolveTerminalOpenURLTarget(_ rawValue: String) -> TerminalOpenURLTarget? {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    #if DEBUG
    dlog("link.resolve input=\(trimmed)")
    #endif
    guard !trimmed.isEmpty else {
        #if DEBUG
        dlog("link.resolve result=nil (empty)")
        #endif
        return nil
    }

    if NSString(string: trimmed).isAbsolutePath {
        #if DEBUG
        dlog("link.resolve result=external(absolutePath) url=\(trimmed)")
        #endif
        return .external(URL(fileURLWithPath: trimmed))
    }

    if isBlockedTerminalURLScheme(trimmed) {
        #if DEBUG
        dlog("link.resolve result=nil (blocked scheme)")
        #endif
        return nil
    }

    if let parsed = URL(string: trimmed),
       let scheme = parsed.scheme?.lowercased() {
        guard !blockedTerminalURLSchemes.contains(scheme) else {
            #if DEBUG
            dlog("link.resolve result=nil (blocked scheme=\(scheme))")
            #endif
            return nil
        }
        #if DEBUG
        dlog("link.resolve result=external(scheme=\(scheme)) url=\(parsed)")
        #endif
        return .external(parsed)
    }

    if let webURL = resolveTerminalNavigableURL(trimmed) {
        return .external(webURL)
    }

    guard let fallback = URL(string: trimmed) else {
        #if DEBUG
        dlog("link.resolve result=nil (unparseable)")
        #endif
        return nil
    }
    #if DEBUG
    dlog("link.resolve result=external(fallback) url=\(fallback)")
    #endif
    return .external(fallback)
}

func resolveTerminalNavigableURL(_ input: String) -> URL? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard !trimmed.contains(" ") else { return nil }

    let lower = trimmed.lowercased()
    if lower == "about:blank" {
        return URL(string: "about:blank")
    }
    if trimmed.hasPrefix("/") {
        return URL(fileURLWithPath: trimmed)
    }
    // host:port must be matched before generic URL parsing, which reads the host as a
    // scheme ("my-nas:8080", "example.com:8080", "localhost:3777").
    if trimmed.range(of: #"^[^/?#:\s]+:\d{1,5}([/?#].*)?$"#, options: .regularExpression) != nil {
        return URL(string: "http://\(trimmed)")
    }
    if terminalInputIsLoopbackHost(lower) {
        return URL(string: "http://\(trimmed)")
    }

    if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
        if scheme == "http" || scheme == "https" {
            return url
        }
        if scheme == "file", url.isFileURL, url.path.hasPrefix("/") {
            return url
        }
        return nil
    }

    if trimmed.contains(":") || trimmed.contains("/") {
        return URL(string: "https://\(trimmed)")
    }

    if trimmed.contains(".") {
        return URL(string: "https://\(trimmed)")
    }

    return nil
}

/// Exact loopback host match on the input's host part ("localhostile.com" is not loopback).
private func terminalInputIsLoopbackHost(_ lowercasedInput: String) -> Bool {
    let hostEnd = lowercasedInput.firstIndex(where: { "/?#".contains($0) }) ?? lowercasedInput.endIndex
    let hostAndPort = lowercasedInput[..<hostEnd]
    let host: Substring
    if hostAndPort.hasPrefix("["), let close = hostAndPort.firstIndex(of: "]") {
        host = hostAndPort[...close]
    } else {
        host = hostAndPort.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? hostAndPort
    }
    return host == "localhost" || host == "127.0.0.1" || host == "[::1]"
}

struct GhosttyScrollbar {
    let total: UInt64
    let offset: UInt64
    let len: UInt64

    init(c: ghostty_action_scrollbar_s) {
        total = c.total
        offset = c.offset
        len = c.len
    }
}

enum GhosttyNotificationKey {
    static let scrollbar = "ghostty.scrollbar"
    static let cellSize = "ghostty.cellSize"
    static let tabId = "ghostty.tabId"
    static let surfaceId = "ghostty.surfaceId"
    static let title = "ghostty.title"
    static let backgroundColor = "ghostty.backgroundColor"
    static let backgroundOpacity = "ghostty.backgroundOpacity"
    static let backgroundEventId = "ghostty.backgroundEventId"
    static let backgroundSource = "ghostty.backgroundSource"
}

extension Notification.Name {
    static let ghosttyDidUpdateScrollbar = Notification.Name("ghosttyDidUpdateScrollbar")
    static let ghosttyDidUpdateCellSize = Notification.Name("ghosttyDidUpdateCellSize")
    static let ghosttyDidReceiveWheelScroll = Notification.Name("ghosttyDidReceiveWheelScroll")
    static let ghosttySearchFocus = Notification.Name("ghosttySearchFocus")
    static let ghosttyConfigDidReload = Notification.Name("ghosttyConfigDidReload")
    static let ghosttyDefaultBackgroundDidChange = Notification.Name("ghosttyDefaultBackgroundDidChange")
}
