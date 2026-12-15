import AppKit
import Foundation
import SwiftUI

/// Renderer-neutral presentation values supplied by the panel container.
struct MarkdownDocumentPresentation {
    let colorScheme: ColorScheme

    /// Follows the system text-surface color so the panel matches native
    /// app chrome in both light and dark mode instead of a fixed light
    /// background.
    var backgroundColor: Color {
        Color(nsColor: .textBackgroundColor)
    }
}

// MARK: - System text sizes

/// Point sizes resolved from macOS's Dynamic Type text styles, so headings
/// and body text track the user's system text-size preference.
private enum SystemTextSize {
    static func points(_ style: NSFont.TextStyle) -> CGFloat {
        NSFont.preferredFont(forTextStyle: style).pointSize
    }

    static var largeTitle: CGFloat { points(.largeTitle) }
    static var title: CGFloat { points(.title1) }
    static var title2: CGFloat { points(.title2) }
    static var title3: CGFloat { points(.title3) }
    static var headline: CGFloat { points(.headline) }
    static var subheadline: CGFloat { points(.subheadline) }
    static var body: CGFloat { points(.body) }
    static var callout: CGFloat { points(.callout) }
}

// MARK: - GitHub-style alerts

/// GitHub-style alert kinds recognized in blockquotes: `> [!NOTE]`, `> [!TIP]`,
/// `> [!IMPORTANT]`, `> [!WARNING]`, `> [!CAUTION]`.
enum MarkdownAlertKind: String, Equatable, Sendable {
    case note = "NOTE"
    case tip = "TIP"
    case important = "IMPORTANT"
    case warning = "WARNING"
    case caution = "CAUTION"

    var symbolName: String {
        switch self {
        case .note: return "info.circle.fill"
        case .tip: return "lightbulb.fill"
        case .important: return "exclamationmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .caution: return "exclamationmark.octagon.fill"
        }
    }

    /// The reserved GFM alert keyword, title-cased for display.
    var displayName: String {
        switch self {
        case .note: return "Note"
        case .tip: return "Tip"
        case .important: return "Important"
        case .warning: return "Warning"
        case .caution: return "Caution"
        }
    }

    /// Semantic macOS accent color per alert kind.
    var tintColor: Color {
        switch self {
        case .note: return Color(nsColor: .systemBlue)
        case .tip: return Color(nsColor: .systemGreen)
        case .important: return Color(nsColor: .systemPurple)
        case .warning: return Color(nsColor: .systemOrange)
        case .caution: return Color(nsColor: .systemRed)
        }
    }
}

/// A single top-level chunk of a document: plain Markdown, a recognized
/// GitHub-style alert blockquote, or a `:::compare` before/after code block.
enum MarkdownDocumentSegment {
    case markdown(String)
    case alert(kind: MarkdownAlertKind, body: String)
    case compare(language: String, before: String, after: String)
}

/// Immutable, pre-parsed Markdown document safe to compute off the main thread
/// and pass directly into SwiftUI without reparsing in `body`.
struct ParsedMarkdownDocument: Equatable, Sendable {
    enum ParsedSegment: Equatable, Sendable {
        case markdown([NativeMarkdownBlock])
        case alert(kind: MarkdownAlertKind, blocks: [NativeMarkdownBlock])
        case compare(language: String, before: String, after: String)
    }

    let segments: [ParsedSegment]
    let referenceLinks: [String: URL]
    let footnotes: [String: String]
    let footnoteOrder: [String]
    let searchText: String

    static let empty = ParsedMarkdownDocument(
        segments: [],
        referenceLinks: [:],
        footnotes: [:],
        footnoteOrder: [],
        searchText: ""
    )

    nonisolated static func parse(_ content: String, baseURL: URL?) -> ParsedMarkdownDocument {
        let extracted = NativeMarkdownParser.extractDefinitions(from: content, baseURL: baseURL)
        let rawSegments = MarkdownAlertParser.segments(from: extracted.cleanedContent)
        let footnoteIDs = Set(extracted.footnotes.keys)

        var parsedSegments: [ParsedSegment] = []
        var searchParts: [String] = []
        parsedSegments.reserveCapacity(rawSegments.count)
        searchParts.reserveCapacity(rawSegments.count + (extracted.footnoteOrder.isEmpty ? 0 : 1))

        for segment in rawSegments {
            switch segment {
            case .markdown(let markdown):
                let blocks = NativeMarkdownParser.parseBlocks(
                    markdown,
                    referenceLinks: extracted.referenceLinks
                )
                if !blocks.isEmpty {
                    parsedSegments.append(.markdown(blocks))
                    let plain = NativeMarkdownParser.plainText(of: blocks, footnoteIDs: footnoteIDs)
                    if !plain.isEmpty {
                        searchParts.append(plain)
                    }
                }

            case .alert(let kind, let body):
                let blocks = NativeMarkdownParser.parseBlocks(
                    body,
                    referenceLinks: extracted.referenceLinks
                )
                parsedSegments.append(.alert(kind: kind, blocks: blocks))
                let bodyText = NativeMarkdownParser.plainText(of: blocks, footnoteIDs: footnoteIDs)
                searchParts.append(kind.displayName + "\n" + bodyText)

            case .compare(let language, let before, let after):
                parsedSegments.append(.compare(language: language, before: before, after: after))
                let beforeTitle = String(localized: "markdown.compare.before", defaultValue: "Before")
                let afterTitle = String(localized: "markdown.compare.after", defaultValue: "After")
                let suffix = language.isEmpty ? "" : " (\(language))"
                searchParts.append([beforeTitle + suffix, before, afterTitle + suffix, after].joined(separator: "\n"))
            }
        }

        if !extracted.footnoteOrder.isEmpty {
            let footnoteLines = extracted.footnoteOrder.compactMap { id -> String? in
                guard let body = extracted.footnotes[id] else { return nil }
                let resolved = NativeMarkdownParser.resolveReferenceLinks(
                    in: body,
                    referenceLinks: extracted.referenceLinks
                )
                let plain = NativeMarkdownParser.inlinePlainText(resolved, footnoteIDs: footnoteIDs)
                return "[\(id)] \(plain)"
            }
            if !footnoteLines.isEmpty {
                searchParts.append(footnoteLines.joined(separator: "\n"))
            }
        }

        return ParsedMarkdownDocument(
            segments: parsedSegments,
            referenceLinks: extracted.referenceLinks,
            footnotes: extracted.footnotes,
            footnoteOrder: extracted.footnoteOrder,
            searchText: searchParts.joined(separator: "\n\n")
        )
    }
}

/// Plain-text Find presentation, using the same segments as the formatted view.
enum MarkdownDocumentSearch {
    nonisolated static func text(from content: String) -> String {
        ParsedMarkdownDocument.parse(content, baseURL: nil).searchText
    }
}

/// Splits raw Markdown source into segments, extracting GitHub-style alert
/// blockquotes (`> [!NOTE]` ...) and `:::compare` blocks while preserving
/// fenced code blocks verbatim.
enum MarkdownAlertParser {
    private static let markerPattern = try! NSRegularExpression(
        pattern: #"^\s{0,3}>\s?\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*$"#,
        options: [.caseInsensitive]
    )
    private static let quoteLinePattern = try! NSRegularExpression(
        pattern: #"^\s{0,3}>\s?(.*)$"#
    )
    private static let compareStartPattern = try! NSRegularExpression(
        pattern: #"^\s{0,3}:::compare\s*$"#,
        options: [.caseInsensitive]
    )
    private static let compareEndPattern = try! NSRegularExpression(
        pattern: #"^\s{0,3}:::\s*$"#
    )

    static func segments(from content: String) -> [MarkdownDocumentSegment] {
        let lines = content.components(separatedBy: "\n")
        guard let parsed = try? AttributedString(
            markdown: content,
            options: .init(appliesSourcePositionAttributes: true)
        ) else {
            return [.markdown(content)]
        }
        var codeLines = IndexSet()
        for run in parsed.runs {
            guard let position = run.markdownSourcePosition,
                  let intent = run.presentationIntent,
                  intent.components.contains(where: {
                      if case .codeBlock = $0.kind { return true }
                      return false
                  }) else { continue }
            let firstLine = max(0, position.startLine - 1)
            let lastLine = min(lines.count - 1, position.endLine - 1)
            if firstLine <= lastLine {
                codeLines.insert(integersIn: firstLine...lastLine)
            }
        }
        var result: [MarkdownDocumentSegment] = []
        var plainBuffer: [String] = []

        func flushPlain() {
            guard !plainBuffer.isEmpty else { return }
            result.append(.markdown(plainBuffer.joined(separator: "\n")))
            plainBuffer.removeAll()
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            if codeLines.contains(index) {
                plainBuffer.append(line)
                index += 1
            } else if let kind = alertKind(in: line) {
                var bodyLines: [String] = []
                var cursor = index + 1
                while cursor < lines.count, let stripped = quoteContent(of: lines[cursor]) {
                    bodyLines.append(stripped)
                    cursor += 1
                }
                flushPlain()
                result.append(.alert(kind: kind, body: bodyLines.joined(separator: "\n")))
                index = cursor
            } else if isCompareStart(line) {
                var bodyLines: [String] = []
                var cursor = index + 1
                var foundEnd = false
                while cursor < lines.count {
                    if !codeLines.contains(cursor), isCompareEnd(lines[cursor]) {
                        foundEnd = true
                        break
                    }
                    bodyLines.append(lines[cursor])
                    cursor += 1
                }
                if foundEnd, let segment = compareSegment(from: bodyLines) {
                    flushPlain()
                    result.append(segment)
                    index = cursor + 1
                } else {
                    plainBuffer.append(line)
                    index += 1
                }
            } else {
                plainBuffer.append(line)
                index += 1
            }
        }
        flushPlain()
        return result
    }

    private static func alertKind(in line: String) -> MarkdownAlertKind? {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = markerPattern.firstMatch(in: line, range: range),
              match.numberOfRanges > 1,
              let typeRange = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return MarkdownAlertKind(rawValue: line[typeRange].uppercased())
    }

    private static func quoteContent(of line: String) -> String? {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = quoteLinePattern.firstMatch(in: line, range: range),
              match.numberOfRanges > 1,
              let contentRange = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[contentRange])
    }

    private static func isCompareStart(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return compareStartPattern.firstMatch(in: line, range: range) != nil
    }

    private static func isCompareEnd(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return compareEndPattern.firstMatch(in: line, range: range) != nil
    }

    private static func compareSegment(from bodyLines: [String]) -> MarkdownDocumentSegment? {
        struct Fence {
            let language: String
            let label: String?
            let code: String
        }

        var fences: [Fence] = []
        var index = 0
        while index < bodyLines.count {
            let line = bodyLines[index]
            guard line.hasPrefix("```") else {
                index += 1
                continue
            }
            let info = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            let tokens = info.split(separator: " ").map(String.init)
            let language = tokens.first ?? ""
            let label = tokens.dropFirst().first.map { $0.lowercased() }

            var codeLines: [String] = []
            var cursor = index + 1
            while cursor < bodyLines.count, !bodyLines[cursor].hasPrefix("```") {
                codeLines.append(bodyLines[cursor])
                cursor += 1
            }
            guard cursor < bodyLines.count else {
                return nil
            }
            fences.append(Fence(language: language, label: label, code: codeLines.joined(separator: "\n")))
            index = cursor + 1
        }

        guard fences.count == 2 else { return nil }
        let before = fences.first(where: { $0.label == "before" }) ?? fences[0]
        let after = fences.first(where: { $0.label == "after" }) ?? fences[1]
        let language = !before.language.isEmpty ? before.language : after.language
        return .compare(language: language, before: before.code, after: after.code)
    }
}

// MARK: - Native Markdown Block Parser

enum NativeMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String?, code: String)
    case blockquote([NativeMarkdownBlock])
    case list([ListItem])
    case table(headers: [String], rows: [[String]])
    case image(alt: String, destination: String, title: String?)
    case thematicBreak

    struct ListItem: Equatable, Sendable {
        let marker: String
        let isTask: Bool
        let isChecked: Bool
        let text: String
        let indentLevel: Int
    }
}

enum NativeMarkdownParser {
    private static let maxBlockquoteDepth = 32
    private static let footnoteRefPattern = try! NSRegularExpression(
        pattern: #"\[\^([^\s\]]+)\]"#
    )

    struct ExtractedDefinitions: Equatable, Sendable {
        let cleanedContent: String
        let referenceLinks: [String: URL]
        let footnotes: [String: String]
        let footnoteOrder: [String]
    }

    nonisolated static func extractDefinitions(from content: String, baseURL: URL?) -> ExtractedDefinitions {
        let lines = content.components(separatedBy: "\n")
        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)
        var referenceLinks: [String: URL] = [:]
        var footnotes: [String: String] = [:]
        var footnoteOrder: [String] = []

        var activeFence: (character: Character, count: Int)? = nil
        var index = 0

        while index < lines.count {
            let line = lines[index]

            if let fence = activeFence {
                cleanedLines.append(line)
                if isFenceClose(line, character: fence.character, count: fence.count) {
                    activeFence = nil
                }
                index += 1
                continue
            }

            if let fence = parseFenceOpen(line) {
                activeFence = (fence.character, fence.count)
                cleanedLines.append(line)
                index += 1
                continue
            }

            if let footnote = parseFootnoteDefinitionStart(line) {
                var bodyParts: [String] = []
                if !footnote.firstLine.isEmpty {
                    bodyParts.append(footnote.firstLine)
                }
                index += 1
                while index < lines.count {
                    let nextLine = lines[index]
                    let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                    guard !nextTrimmed.isEmpty,
                          nextLine.hasPrefix("  ") || nextLine.hasPrefix("\t") else {
                        break
                    }
                    bodyParts.append(nextTrimmed)
                    index += 1
                }
                if footnotes[footnote.id] == nil {
                    footnoteOrder.append(footnote.id)
                }
                footnotes[footnote.id] = bodyParts.joined(separator: " ")
                continue
            }

            if let refDef = parseReferenceLinkDefinition(line, baseURL: baseURL) {
                if referenceLinks[refDef.label] == nil {
                    referenceLinks[refDef.label] = refDef.url
                }
                index += 1
                continue
            }

            cleanedLines.append(line)
            index += 1
        }

        return ExtractedDefinitions(
            cleanedContent: cleanedLines.joined(separator: "\n"),
            referenceLinks: referenceLinks,
            footnotes: footnotes,
            footnoteOrder: footnoteOrder
        )
    }

    nonisolated static func parseBlocks(
        _ markdown: String,
        referenceLinks: [String: URL] = [:]
    ) -> [NativeMarkdownBlock] {
        parseBlocks(markdown, referenceLinks: referenceLinks, depth: 0)
    }

    private nonisolated static func parseBlocks(
        _ markdown: String,
        referenceLinks: [String: URL],
        depth: Int
    ) -> [NativeMarkdownBlock] {
        let lines = markdown.components(separatedBy: "\n")
        var blocks: [NativeMarkdownBlock] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // Fenced code block (``` or ~~~)
            if let fence = parseFenceOpen(line) {
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    if isFenceClose(lines[index], character: fence.character, count: fence.count) {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak)
                index += 1
                continue
            }

            // ATX Heading (# ... ######)
            if let heading = parseHeading(trimmed) {
                let resolved = resolveReferenceLinks(in: heading.text, referenceLinks: referenceLinks)
                blocks.append(.heading(level: heading.level, text: resolved))
                index += 1
                continue
            }

            // Blockquote (recursively supports nested `> > ...`)
            if stripBlockquotePrefix(line) != nil {
                var quoteLines: [String] = []
                while index < lines.count, let stripped = stripBlockquotePrefix(lines[index]) {
                    quoteLines.append(stripped)
                    index += 1
                }
                let innerContent = quoteLines.joined(separator: "\n")
                let inner: [NativeMarkdownBlock]
                if depth < maxBlockquoteDepth {
                    inner = parseBlocks(innerContent, referenceLinks: referenceLinks, depth: depth + 1)
                } else {
                    let resolved = resolveReferenceLinks(in: innerContent, referenceLinks: referenceLinks)
                    inner = resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [.paragraph(resolved)]
                }
                blocks.append(.blockquote(inner))
                continue
            }

            // GFM Table (header row + separator row)
            if index + 1 < lines.count,
               let headers = parseTableRow(line),
               isTableSeparatorRow(lines[index + 1], columnCount: headers.count) {
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.isEmpty || !candidate.contains("|") { break }
                    if let row = parseTableRow(lines[index]) {
                        let normalized = normalizeTableRow(row, count: headers.count)
                            .map { resolveReferenceLinks(in: $0, referenceLinks: referenceLinks) }
                        rows.append(normalized)
                        index += 1
                    } else {
                        break
                    }
                }
                let resolvedHeaders = headers.map { resolveReferenceLinks(in: $0, referenceLinks: referenceLinks) }
                blocks.append(.table(headers: resolvedHeaders, rows: rows))
                continue
            }

            // Standalone image (`![alt](path)` or `![alt](path "title")`)
            if let image = parseStandaloneImage(trimmed, referenceLinks: referenceLinks) {
                blocks.append(.image(alt: image.alt, destination: image.destination, title: image.title))
                index += 1
                continue
            }

            // List (unordered, ordered, or task list with arbitrary nesting and continuations)
            if parseListLine(line) != nil {
                let (items, nextIndex) = parseList(lines: lines, startIndex: index, referenceLinks: referenceLinks)
                blocks.append(.list(items))
                index = nextIndex
                continue
            }

            // Paragraph (or Setext heading if followed by `===` / `---`)
            var paragraphLines: [String] = []
            var setextLevel: Int? = nil
            while index < lines.count {
                let candidate = lines[index]
                let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                if candidateTrimmed.isEmpty { break }
                if !paragraphLines.isEmpty {
                    if let level = parseSetextUnderline(candidate) {
                        setextLevel = level
                        index += 1
                        break
                    }
                    if parseFenceOpen(candidate) != nil
                        || isThematicBreak(candidateTrimmed)
                        || parseHeading(candidateTrimmed) != nil
                        || stripBlockquotePrefix(candidate) != nil
                        || parseStandaloneImage(candidateTrimmed, referenceLinks: referenceLinks) != nil
                        || parseListLine(candidate) != nil {
                        break
                    }
                    if index + 1 < lines.count,
                       let headers = parseTableRow(candidate),
                       isTableSeparatorRow(lines[index + 1], columnCount: headers.count) {
                        break
                    }
                }
                paragraphLines.append(candidate)
                index += 1
            }
            if !paragraphLines.isEmpty {
                if let level = setextLevel {
                    let headingText = paragraphLines
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .joined(separator: "\n")
                    let resolved = resolveReferenceLinks(in: headingText, referenceLinks: referenceLinks)
                    blocks.append(.heading(level: level, text: resolved))
                } else {
                    let resolved = resolveReferenceLinks(
                        in: paragraphLines.joined(separator: "\n"),
                        referenceLinks: referenceLinks
                    )
                    blocks.append(.paragraph(resolved))
                }
            }
        }

        return blocks
    }

    static func inlineAttributedString(
        _ source: String,
        baseURL: URL?,
        fontSize: CGFloat = SystemTextSize.body,
        weight: Font.Weight = .regular,
        textColor: Color = Color(nsColor: .labelColor),
        footnoteIDs: Set<String> = []
    ) -> AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        var attributed = (try? AttributedString(markdown: source, options: options, baseURL: baseURL))
            ?? AttributedString(source)

        attributed.foregroundColor = textColor
        attributed.font = .system(size: fontSize, weight: weight)

        for run in attributed.runs {
            let range = run.range
            if let inlineIntent = run.inlinePresentationIntent {
                if inlineIntent.contains(.code) {
                    attributed[range].font = .system(size: max(11, fontSize - 1), design: .monospaced)
                    attributed[range].foregroundColor = Color(nsColor: .systemPurple)
                    attributed[range].backgroundColor = Color(nsColor: .quaternaryLabelColor)
                } else {
                    var runFont: Font = .system(
                        size: fontSize,
                        weight: inlineIntent.contains(.stronglyEmphasized) ? .semibold : weight
                    )
                    if inlineIntent.contains(.emphasized) {
                        runFont = runFont.italic()
                    }
                    attributed[range].font = runFont
                }
                if inlineIntent.contains(.strikethrough) {
                    attributed[range].strikethroughStyle = .single
                }
            }
            if run.link != nil {
                attributed[range].foregroundColor = Color.accentColor
            }
        }

        if !footnoteIDs.isEmpty {
            let markerFont = Font.system(size: max(9, fontSize * 0.72), weight: .semibold)
            let markerBaselineOffset = fontSize * 0.3
            var replacements: [(Range<AttributedString.Index>, String)] = []

            for run in attributed.runs {
                if let inlineIntent = run.inlinePresentationIntent, inlineIntent.contains(.code) {
                    continue
                }
                let runText = String(attributed[run.range].characters)
                guard runText.contains("[^") else { continue }
                let nsRange = NSRange(runText.startIndex..<runText.endIndex, in: runText)
                for match in footnoteRefPattern.matches(in: runText, range: nsRange) {
                    guard match.numberOfRanges > 1,
                          let fullRange = Range(match.range(at: 0), in: runText),
                          let idRange = Range(match.range(at: 1), in: runText) else { continue }
                    let id = String(runText[idRange])
                    guard footnoteIDs.contains(id) else { continue }
                    let startOffset = runText.distance(from: runText.startIndex, to: fullRange.lowerBound)
                    let endOffset = runText.distance(from: runText.startIndex, to: fullRange.upperBound)
                    let attrStart = attributed.characters.index(run.range.lowerBound, offsetBy: startOffset)
                    let attrEnd = attributed.characters.index(run.range.lowerBound, offsetBy: endOffset)
                    replacements.append((attrStart..<attrEnd, "[\(id)]"))
                }
            }

            for (range, label) in replacements.reversed() {
                var replacement = AttributedString(label)
                replacement.font = markerFont
                replacement.swiftUI.baselineOffset = markerBaselineOffset
                replacement.foregroundColor = Color.accentColor
                attributed.replaceSubrange(range, with: replacement)
            }
        }

        return attributed
    }

    nonisolated static func renderPlainText(_ markdown: String) -> String {
        plainText(of: parseBlocks(markdown))
    }

    nonisolated static func plainText(
        of blocks: [NativeMarkdownBlock],
        footnoteIDs: Set<String> = []
    ) -> String {
        blocks
            .map { plainText(of: $0, footnoteIDs: footnoteIDs) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    private nonisolated static func plainText(
        of block: NativeMarkdownBlock,
        footnoteIDs: Set<String>
    ) -> String {
        switch block {
        case .heading(_, let text):
            return inlinePlainText(text, footnoteIDs: footnoteIDs)
        case .paragraph(let text):
            return inlinePlainText(text, footnoteIDs: footnoteIDs)
        case .codeBlock(_, let code):
            return code
        case .blockquote(let children):
            return children.map { plainText(of: $0, footnoteIDs: footnoteIDs) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        case .list(let items):
            return items.map { inlinePlainText($0.text, footnoteIDs: footnoteIDs) }.joined(separator: "\n")
        case .table(let headers, let rows):
            let headerLine = headers.map { inlinePlainText($0, footnoteIDs: footnoteIDs) }.joined(separator: "\t")
            let bodyLines = rows.map { row in
                row.map { inlinePlainText($0, footnoteIDs: footnoteIDs) }.joined(separator: "\t")
            }
            return ([headerLine] + bodyLines).joined(separator: "\n")
        case .image(let alt, _, let title):
            let parts = [alt, title ?? ""].filter { !$0.isEmpty }
            return parts.joined(separator: "\n")
        case .thematicBreak:
            return ""
        }
    }

    nonisolated static func inlinePlainText(_ source: String, footnoteIDs: Set<String> = []) -> String {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return formatFootnoteMarkersInPlainText(source, footnoteIDs: footnoteIDs)
        }
        guard !footnoteIDs.isEmpty else {
            return String(parsed.characters)
        }
        var output = ""
        for run in parsed.runs {
            let chunk = String(parsed[run.range].characters)
            if let inlineIntent = run.inlinePresentationIntent, inlineIntent.contains(.code) {
                output.append(chunk)
            } else {
                output.append(formatFootnoteMarkersInPlainText(chunk, footnoteIDs: footnoteIDs))
            }
        }
        return output
    }

    private nonisolated static func formatFootnoteMarkersInPlainText(
        _ text: String,
        footnoteIDs: Set<String>
    ) -> String {
        guard !footnoteIDs.isEmpty, text.contains("[^") else { return text }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = footnoteRefPattern.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        for match in matches {
            guard match.numberOfRanges > 1,
                  let fullRange = Range(match.range(at: 0), in: text),
                  let idRange = Range(match.range(at: 1), in: text) else { continue }
            let id = String(text[idRange])
            guard footnoteIDs.contains(id) else { continue }
            result.append(contentsOf: text[cursor..<fullRange.lowerBound])
            result.append("[\(id)]")
            cursor = fullRange.upperBound
        }
        result.append(contentsOf: text[cursor..<text.endIndex])
        return result
    }

    // MARK: - Reference link resolution

    nonisolated static func normalizeReferenceLabel(_ label: String) -> String {
        label
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
    }

    nonisolated static func resolveReferenceLinks(
        in source: String,
        referenceLinks: [String: URL]
    ) -> String {
        guard !referenceLinks.isEmpty, source.contains("[") else { return source }
        var output = ""
        output.reserveCapacity(source.count)
        var index = source.startIndex

        while index < source.endIndex {
            let ch = source[index]

            // Backslash escape
            if ch == "\\" {
                let next = source.index(after: index)
                if next < source.endIndex {
                    output.append(ch)
                    output.append(source[next])
                    index = source.index(after: next)
                    continue
                }
            }

            // Inline code span (`...`)
            if ch == "`" {
                var tickEnd = index
                while tickEnd < source.endIndex && source[tickEnd] == "`" {
                    tickEnd = source.index(after: tickEnd)
                }
                let tickCount = source.distance(from: index, to: tickEnd)
                if let closeEnd = findClosingBackticks(in: source, from: tickEnd, count: tickCount) {
                    output.append(contentsOf: source[index..<closeEnd])
                    index = closeEnd
                } else {
                    output.append(contentsOf: source[index..<tickEnd])
                    index = tickEnd
                }
                continue
            }

            if ch == "[" {
                if let closeBracket = findMatchingCloseBracket(in: source, openBracket: index) {
                    let innerStart = source.index(after: index)
                    let innerText = String(source[innerStart..<closeBracket])
                    let afterClose = source.index(after: closeBracket)

                    // Already an inline link `[text](dest)` — preserve verbatim
                    if afterClose < source.endIndex && source[afterClose] == "(" {
                        output.append(ch)
                        index = innerStart
                        continue
                    }

                    // Full `[text][label]` or collapsed `[label][]`
                    if afterClose < source.endIndex && source[afterClose] == "[",
                       let secondClose = findMatchingCloseBracket(in: source, openBracket: afterClose) {
                        let labelStart = source.index(after: afterClose)
                        let rawLabel = String(source[labelStart..<secondClose])
                        let lookupKey = normalizeReferenceLabel(rawLabel.isEmpty ? innerText : rawLabel)
                        if let url = referenceLinks[lookupKey] {
                            output.append("[\(innerText)](\(formatLinkDestination(url)))")
                            index = source.index(after: secondClose)
                            continue
                        }
                    }

                    // Shortcut `[label]` (skip footnote markers `[^id]`)
                    if !innerText.hasPrefix("^") {
                        let lookupKey = normalizeReferenceLabel(innerText)
                        if let url = referenceLinks[lookupKey] {
                            output.append("[\(innerText)](\(formatLinkDestination(url)))")
                            index = afterClose
                            continue
                        }
                    }
                }
            }

            output.append(ch)
            index = source.index(after: index)
        }

        return output
    }

    private nonisolated static func formatLinkDestination(_ url: URL) -> String {
        let raw = url.absoluteString
        if raw.contains("(") || raw.contains(")") || raw.contains(" ") {
            return "<\(raw)>"
        }
        return raw
    }

    private nonisolated static func findClosingBackticks(
        in source: String,
        from start: String.Index,
        count: Int
    ) -> String.Index? {
        var cursor = start
        while cursor < source.endIndex {
            if source[cursor] == "`" {
                var runEnd = cursor
                while runEnd < source.endIndex && source[runEnd] == "`" {
                    runEnd = source.index(after: runEnd)
                }
                if source.distance(from: cursor, to: runEnd) == count {
                    return runEnd
                }
                cursor = runEnd
            } else {
                cursor = source.index(after: cursor)
            }
        }
        return nil
    }

    private nonisolated static func findMatchingCloseBracket(
        in source: String,
        openBracket: String.Index
    ) -> String.Index? {
        var cursor = source.index(after: openBracket)
        var depth = 0
        while cursor < source.endIndex {
            let ch = source[cursor]
            if ch == "\\" {
                let next = source.index(after: cursor)
                if next < source.endIndex {
                    cursor = source.index(after: next)
                    continue
                }
            }
            if ch == "`" {
                var tickEnd = cursor
                while tickEnd < source.endIndex && source[tickEnd] == "`" {
                    tickEnd = source.index(after: tickEnd)
                }
                let tickCount = source.distance(from: cursor, to: tickEnd)
                if let closeEnd = findClosingBackticks(in: source, from: tickEnd, count: tickCount) {
                    cursor = closeEnd
                    continue
                }
                cursor = tickEnd
                continue
            }
            if ch == "[" {
                depth += 1
            } else if ch == "]" {
                if depth == 0 { return cursor }
                depth -= 1
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    // MARK: - Definition pre-pass parsers

    private nonisolated static func parseFootnoteDefinitionStart(_ line: String) -> (id: String, firstLine: String)? {
        let trimmedLeading = line.drop(while: { $0 == " " })
        let leadingSpaces = line.count - trimmedLeading.count
        guard leadingSpaces <= 3, trimmedLeading.hasPrefix("[^") else { return nil }
        let afterPrefix = trimmedLeading.dropFirst(2)
        guard let closeIdx = afterPrefix.firstIndex(of: "]") else { return nil }
        let id = String(afterPrefix[..<closeIdx])
        guard !id.isEmpty, !id.contains(where: { $0.isWhitespace }) else { return nil }
        let afterClose = afterPrefix.index(after: closeIdx)
        guard afterClose < afterPrefix.endIndex, afterPrefix[afterClose] == ":" else { return nil }
        let restStart = afterPrefix.index(after: afterClose)
        let firstLine = afterPrefix[restStart...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (id, firstLine)
    }

    private nonisolated static func parseReferenceLinkDefinition(
        _ line: String,
        baseURL: URL?
    ) -> (label: String, url: URL)? {
        let trimmedLeading = line.drop(while: { $0 == " " })
        let leadingSpaces = line.count - trimmedLeading.count
        guard leadingSpaces <= 3, trimmedLeading.first == "[" else { return nil }
        let str = String(trimmedLeading)
        let afterOpen = str.index(after: str.startIndex)
        guard afterOpen < str.endIndex, str[afterOpen] != "^" else { return nil }
        guard let closeIdx = findMatchingCloseBracket(
            in: str,
            openBracket: str.startIndex
        ) else { return nil }
        let rawLabel = String(str[afterOpen..<closeIdx])
        let normalized = normalizeReferenceLabel(rawLabel)
        guard !normalized.isEmpty else { return nil }
        let afterClose = str.index(after: closeIdx)
        guard afterClose < str.endIndex, str[afterClose] == ":" else { return nil }
        let remainder = str[str.index(after: afterClose)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = parseLinkDestinationAndTitle(remainder, allowUnquotedSpaces: false),
              let resolved = resolveReferenceURL(parsed.destination, baseURL: baseURL) else {
            return nil
        }
        return (normalized, resolved)
    }

    private nonisolated static func resolveReferenceURL(_ destination: String, baseURL: URL?) -> URL? {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed, relativeTo: baseURL) {
            return url.absoluteURL
        }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
           let url = URL(string: encoded, relativeTo: baseURL) {
            return url.absoluteURL
        }
        return nil
    }

    private nonisolated static func parseLinkDestinationAndTitle(
        _ raw: String,
        allowUnquotedSpaces: Bool
    ) -> (destination: String, title: String?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.first == "<" {
            var cursor = trimmed.index(after: trimmed.startIndex)
            while cursor < trimmed.endIndex {
                if trimmed[cursor] == "\\" {
                    let next = trimmed.index(after: cursor)
                    if next < trimmed.endIndex {
                        cursor = trimmed.index(after: next)
                        continue
                    }
                }
                if trimmed[cursor] == ">" {
                    let dest = String(trimmed[trimmed.index(after: trimmed.startIndex)..<cursor])
                    guard !dest.isEmpty else { return nil }
                    let rest = trimmed[trimmed.index(after: cursor)...].trimmingCharacters(in: .whitespaces)
                    if rest.isEmpty {
                        return (dest, nil)
                    }
                    guard let title = parseQuotedTitle(rest) else { return nil }
                    return (dest, title)
                }
                cursor = trimmed.index(after: cursor)
            }
            return nil
        }

        // Scan for first whitespace outside balanced parentheses
        var parenDepth = 0
        var firstWhitespace: String.Index? = nil
        var cursor = trimmed.startIndex
        while cursor < trimmed.endIndex {
            let ch = trimmed[cursor]
            if ch == "\\" {
                let next = trimmed.index(after: cursor)
                if next < trimmed.endIndex {
                    cursor = trimmed.index(after: next)
                    continue
                }
            }
            if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                if parenDepth == 0 { return nil }
                parenDepth -= 1
            } else if ch.isWhitespace && parenDepth == 0 {
                firstWhitespace = cursor
                break
            }
            cursor = trimmed.index(after: cursor)
        }
        guard parenDepth == 0 else { return nil }

        guard let wsIdx = firstWhitespace else {
            return (trimmed, nil)
        }

        let candidateDest = String(trimmed[..<wsIdx])
        let candidateRest = trimmed[wsIdx...].trimmingCharacters(in: .whitespaces)
        if let title = parseQuotedTitle(candidateRest) {
            return (candidateDest, title)
        }

        // Allow local image paths with spaces (`my folder/diagram.png`) when no title is present
        if allowUnquotedSpaces, !trimmed.contains("\""), !trimmed.contains("'") {
            return (trimmed, nil)
        }
        return nil
    }

    private nonisolated static func parseQuotedTitle(_ s: String) -> String? {
        guard s.count >= 2, let open = s.first, let close = s.last else { return nil }
        let expectedClose: Character
        switch open {
        case "\"": expectedClose = "\""
        case "'": expectedClose = "'"
        case "(": expectedClose = ")"
        default: return nil
        }
        guard close == expectedClose else { return nil }
        let inner = s.dropFirst().dropLast()
        var result = ""
        var cursor = inner.startIndex
        var parenDepth = 0
        while cursor < inner.endIndex {
            let ch = inner[cursor]
            if ch == "\\" {
                let next = inner.index(after: cursor)
                if next < inner.endIndex {
                    result.append(inner[next])
                    cursor = inner.index(after: next)
                    continue
                }
            }
            if open == "(" {
                if ch == "(" { parenDepth += 1 }
                else if ch == ")" {
                    if parenDepth == 0 { return nil }
                    parenDepth -= 1
                }
            } else if ch == expectedClose {
                return nil
            }
            result.append(ch)
            cursor = inner.index(after: cursor)
        }
        guard parenDepth == 0 else { return nil }
        return result
    }

    // MARK: - Block helpers

    private struct FenceOpen {
        let character: Character
        let count: Int
        let language: String?
    }

    private nonisolated static func parseFenceOpen(_ line: String) -> FenceOpen? {
        let trimmed = line.drop(while: { $0 == " " })
        let leadingSpaces = line.count - trimmed.count
        guard leadingSpaces <= 3, let first = trimmed.first, first == "`" || first == "~" else {
            return nil
        }
        let runCount = trimmed.prefix(while: { $0 == first }).count
        guard runCount >= 3 else { return nil }
        let info = trimmed.dropFirst(runCount).trimmingCharacters(in: .whitespaces)
        // Backtick fences cannot have backticks in the info string per CommonMark.
        if first == "`", info.contains("`") { return nil }
        let language = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        return FenceOpen(character: first, count: runCount, language: language)
    }

    private nonisolated static func isFenceClose(_ line: String, character: Character, count: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= count else { return false }
        return trimmed.allSatisfy { $0 == character }
    }

    private nonisolated static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { !$0.isWhitespace }
        guard stripped.count >= 3, let first = stripped.first,
              first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private nonisolated static func parseSetextUnderline(_ line: String) -> Int? {
        let withoutLeading = line.drop(while: { $0 == " " })
        let leadingSpaces = line.count - withoutLeading.count
        guard leadingSpaces <= 3 else { return nil }
        let core = withoutLeading.trimmingCharacters(in: .whitespacesAndNewlines)
        guard core.count >= 3, let first = core.first, first == "=" || first == "-" else {
            return nil
        }
        guard core.allSatisfy({ $0 == first }) else { return nil }
        return first == "=" ? 1 : 2
    }

    private nonisolated static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var title = rest.trimmingCharacters(in: .whitespaces)
        // Strip optional closing ATX hashes (`## Title ##`).
        while title.hasSuffix("#") {
            let withoutHash = title.dropLast()
            if withoutHash.last == " " || withoutHash.last == "#" || withoutHash.isEmpty {
                title = String(withoutHash)
            } else {
                break
            }
        }
        return (hashes, title.trimmingCharacters(in: .whitespaces))
    }

    private nonisolated static func stripBlockquotePrefix(_ line: String) -> String? {
        let withoutLeading = line.drop(while: { $0 == " " })
        let leadingSpaces = line.count - withoutLeading.count
        guard leadingSpaces <= 3, withoutLeading.first == ">" else { return nil }
        var rest = withoutLeading.dropFirst()
        if rest.first == " " || rest.first == "\t" {
            rest = rest.dropFirst()
        }
        return String(rest)
    }

    private nonisolated static func parseStandaloneImage(
        _ trimmed: String,
        referenceLinks: [String: URL]
    ) -> (alt: String, destination: String, title: String?)? {
        guard trimmed.hasPrefix("![") else { return nil }
        let openBracket = trimmed.index(after: trimmed.startIndex)
        guard let closeBracket = findMatchingCloseBracket(in: trimmed, openBracket: openBracket) else {
            return nil
        }
        let alt = String(trimmed[trimmed.index(after: openBracket)..<closeBracket])
        let afterClose = trimmed.index(after: closeBracket)

        // Inline image: `![alt](destination)` or `![alt](destination "title")`
        if afterClose < trimmed.endIndex, trimmed[afterClose] == "(" {
            guard let closeParen = findMatchingCloseParen(in: trimmed, openParen: afterClose),
                  trimmed.index(after: closeParen) == trimmed.endIndex else {
                return nil
            }
            let inner = String(trimmed[trimmed.index(after: afterClose)..<closeParen])
            guard let parsed = parseLinkDestinationAndTitle(inner, allowUnquotedSpaces: true) else {
                return nil
            }
            return (alt, parsed.destination, parsed.title)
        }

        // Full or collapsed reference image: `![alt][label]` or `![alt][]`
        if afterClose < trimmed.endIndex, trimmed[afterClose] == "[" {
            guard let secondClose = findMatchingCloseBracket(in: trimmed, openBracket: afterClose),
                  trimmed.index(after: secondClose) == trimmed.endIndex else {
                return nil
            }
            let rawLabel = String(trimmed[trimmed.index(after: afterClose)..<secondClose])
            let key = normalizeReferenceLabel(rawLabel.isEmpty ? alt : rawLabel)
            guard let url = referenceLinks[key] else { return nil }
            return (alt, url.absoluteString, nil)
        }

        // Shortcut reference image: `![alt]`
        if afterClose == trimmed.endIndex {
            let key = normalizeReferenceLabel(alt)
            guard let url = referenceLinks[key] else { return nil }
            return (alt, url.absoluteString, nil)
        }

        return nil
    }

    private nonisolated static func findMatchingCloseParen(
        in source: String,
        openParen: String.Index
    ) -> String.Index? {
        var cursor = source.index(after: openParen)
        var depth = 0
        var inAngle = false
        var activeQuote: Character? = nil

        while cursor < source.endIndex {
            let ch = source[cursor]
            if ch == "\\" {
                let next = source.index(after: cursor)
                if next < source.endIndex {
                    cursor = source.index(after: next)
                    continue
                }
            }
            if let quote = activeQuote {
                if ch == quote { activeQuote = nil }
                cursor = source.index(after: cursor)
                continue
            }
            if inAngle {
                if ch == ">" { inAngle = false }
                cursor = source.index(after: cursor)
                continue
            }
            if ch == "<" {
                inAngle = true
            } else if ch == "\"" || ch == "'" {
                activeQuote = ch
            } else if ch == "(" {
                depth += 1
            } else if ch == ")" {
                if depth == 0 { return cursor }
                depth -= 1
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    // MARK: - List parsing (nested + multi-line continuation)

    private struct ParsedListLine {
        let indentColumns: Int
        let marker: String
        let isTask: Bool
        let isChecked: Bool
        let text: String
        let rawLine: String
    }

    private nonisolated static func leadingIndentColumns(_ line: String) -> (columns: Int, contentStart: String.Index) {
        var columns = 0
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == " " {
                columns += 1
                idx = line.index(after: idx)
            } else if ch == "\t" {
                columns += 4 - (columns % 4)
                idx = line.index(after: idx)
            } else {
                break
            }
        }
        return (columns, idx)
    }

    private nonisolated static func parseListLine(_ line: String) -> ParsedListLine? {
        let (indentColumns, contentStart) = leadingIndentColumns(line)
        let trimmed = line[contentStart...]

        // Unordered: -, *, +
        if let first = trimmed.first, (first == "-" || first == "*" || first == "+") {
            let afterMarker = trimmed.dropFirst()
            guard afterMarker.first == " " || afterMarker.first == "\t" else { return nil }
            let body = afterMarker.dropFirst().trimmingCharacters(in: .whitespaces)
            return makeParsedListLine(
                indentColumns: indentColumns,
                marker: "•",
                body: body,
                rawLine: line
            )
        }

        // Ordered: 1. or 1)
        let digits = trimmed.prefix(while: { $0.isNumber })
        if !digits.isEmpty {
            let afterDigits = trimmed.dropFirst(digits.count)
            if let punct = afterDigits.first, punct == "." || punct == ")" {
                let afterPunct = afterDigits.dropFirst()
                if afterPunct.first == " " || afterPunct.first == "\t" {
                    let body = afterPunct.dropFirst().trimmingCharacters(in: .whitespaces)
                    return makeParsedListLine(
                        indentColumns: indentColumns,
                        marker: "\(digits).",
                        body: body,
                        rawLine: line
                    )
                }
            }
        }

        return nil
    }

    private nonisolated static func makeParsedListLine(
        indentColumns: Int,
        marker: String,
        body: String,
        rawLine: String
    ) -> ParsedListLine {
        if body.hasPrefix("[ ] ") {
            return ParsedListLine(
                indentColumns: indentColumns,
                marker: marker,
                isTask: true,
                isChecked: false,
                text: String(body.dropFirst(4)),
                rawLine: rawLine
            )
        }
        if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
            return ParsedListLine(
                indentColumns: indentColumns,
                marker: marker,
                isTask: true,
                isChecked: true,
                text: String(body.dropFirst(4)),
                rawLine: rawLine
            )
        }
        return ParsedListLine(
            indentColumns: indentColumns,
            marker: marker,
            isTask: false,
            isChecked: false,
            text: body,
            rawLine: rawLine
        )
    }

    private nonisolated static func parseList(
        lines: [String],
        startIndex: Int,
        referenceLinks: [String: URL]
    ) -> (items: [NativeMarkdownBlock.ListItem], nextIndex: Int) {
        var items: [NativeMarkdownBlock.ListItem] = []
        var indentStack: [Int] = []
        var lastItemIndentColumns = 0
        var lastRawLine = ""
        var index = startIndex

        while index < lines.count {
            let line = lines[index]

            if let parsed = parseListLine(line) {
                if indentStack.isEmpty {
                    indentStack.append(parsed.indentColumns)
                } else if parsed.indentColumns > indentStack[indentStack.count - 1] {
                    indentStack.append(parsed.indentColumns)
                } else {
                    while indentStack.count > 1 && indentStack[indentStack.count - 1] > parsed.indentColumns {
                        indentStack.removeLast()
                    }
                    if parsed.indentColumns > indentStack[indentStack.count - 1] {
                        indentStack.append(parsed.indentColumns)
                    }
                }
                let indentLevel = indentStack.count - 1
                lastItemIndentColumns = parsed.indentColumns
                lastRawLine = parsed.rawLine
                let resolvedText = resolveReferenceLinks(in: parsed.text, referenceLinks: referenceLinks)
                items.append(.init(
                    marker: parsed.marker,
                    isTask: parsed.isTask,
                    isChecked: parsed.isChecked,
                    text: resolvedText,
                    indentLevel: indentLevel
                ))
                index += 1
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                // Peek past blank lines to handle loose lists or blank-separated continuations
                var peek = index + 1
                while peek < lines.count && lines[peek].trimmingCharacters(in: .whitespaces).isEmpty {
                    peek += 1
                }
                guard peek < lines.count else { break }
                let peekLine = lines[peek]
                if parseListLine(peekLine) != nil {
                    index = peek
                    continue
                }
                let peekTrimmed = peekLine.trimmingCharacters(in: .whitespaces)
                let (peekIndent, _) = leadingIndentColumns(peekLine)
                if !items.isEmpty,
                   peekIndent > lastItemIndentColumns,
                   peekIndent >= 2,
                   !isListBreakingBlockOpener(peekLine, trimmed: peekTrimmed, referenceLinks: referenceLinks) {
                    let resolved = resolveReferenceLinks(in: peekTrimmed, referenceLinks: referenceLinks)
                    let prev = items[items.count - 1]
                    items[items.count - 1] = .init(
                        marker: prev.marker,
                        isTask: prev.isTask,
                        isChecked: prev.isChecked,
                        text: prev.text.isEmpty ? resolved : prev.text + "\n" + resolved,
                        indentLevel: prev.indentLevel
                    )
                    lastRawLine = peekLine
                    index = peek + 1
                    continue
                }
                break
            }

            // Indented continuation line directly following a list item
            let (indentCols, _) = leadingIndentColumns(line)
            if !items.isEmpty,
               indentCols > lastItemIndentColumns,
               indentCols >= 1,
               !isListBreakingBlockOpener(line, trimmed: trimmed, referenceLinks: referenceLinks) {
                let resolved = resolveReferenceLinks(in: trimmed, referenceLinks: referenceLinks)
                let prev = items[items.count - 1]
                let hardBreak = lastRawLine.hasSuffix("  ") || lastRawLine.hasSuffix("\\")
                let separator = hardBreak ? "\n" : " "
                let mergedText: String
                if prev.text.isEmpty {
                    mergedText = resolved
                } else if lastRawLine.hasSuffix("\\") && prev.text.hasSuffix("\\") {
                    mergedText = String(prev.text.dropLast()) + "\n" + resolved
                } else {
                    mergedText = prev.text + separator + resolved
                }
                items[items.count - 1] = .init(
                    marker: prev.marker,
                    isTask: prev.isTask,
                    isChecked: prev.isChecked,
                    text: mergedText,
                    indentLevel: prev.indentLevel
                )
                lastRawLine = line
                index += 1
                continue
            }

            break
        }

        return (items, index)
    }

    private nonisolated static func isListBreakingBlockOpener(
        _ line: String,
        trimmed: String,
        referenceLinks: [String: URL]
    ) -> Bool {
        parseFenceOpen(line) != nil
            || isThematicBreak(trimmed)
            || parseHeading(trimmed) != nil
            || stripBlockquotePrefix(line) != nil
            || parseStandaloneImage(trimmed, referenceLinks: referenceLinks) != nil
    }

    private nonisolated static func parseTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var inner = trimmed
        if inner.hasPrefix("|") { inner.removeFirst() }
        if inner.hasSuffix("|") { inner.removeLast() }
        let cells = inner.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.isEmpty ? nil : cells
    }

    private nonisolated static func isTableSeparatorRow(_ line: String, columnCount: Int) -> Bool {
        guard let cells = parseTableRow(line), cells.count == columnCount else { return false }
        return cells.allSatisfy { cell in
            let stripped = cell.trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty else { return false }
            let core = stripped.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return core.count >= 3 && core.allSatisfy { $0 == "-" }
        }
    }

    private nonisolated static func normalizeTableRow(_ row: [String], count: Int) -> [String] {
        if row.count == count { return row }
        if row.count > count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }
}

// MARK: - Local Image Rendering

/// Resolved target for a Markdown image destination. Local paths resolve strictly to
/// `file://` URLs; remote `http`/`https` URLs are never fetched automatically.
enum MarkdownImageTarget: Equatable, Sendable {
    case localFile(URL)
    case remote(URL)
    case invalid

    nonisolated static func resolve(destination: String, baseURL: URL?) -> MarkdownImageTarget {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalid }

        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "file":
                return .localFile(url.standardizedFileURL)
            case "http", "https":
                return .remote(url)
            default:
                return .invalid
            }
        }

        if trimmed.hasPrefix("/") {
            let pathOnly = stripQueryAndFragment(trimmed)
            return .localFile(URL(fileURLWithPath: pathOnly).standardizedFileURL)
        }

        guard let baseURL, baseURL.isFileURL else {
            return .invalid
        }

        if let resolved = URL(string: trimmed, relativeTo: baseURL), resolved.isFileURL {
            return .localFile(resolved.standardizedFileURL)
        }

        let pathOnly = stripQueryAndFragment(trimmed)
        let decoded = pathOnly.removingPercentEncoding ?? pathOnly
        return .localFile(URL(fileURLWithPath: decoded, relativeTo: baseURL).standardizedFileURL)
    }

    private nonisolated static func stripQueryAndFragment(_ path: String) -> String {
        var result = path
        if let hashIndex = result.firstIndex(of: "#") {
            result = String(result[..<hashIndex])
        }
        if let queryIndex = result.firstIndex(of: "?") {
            result = String(result[..<queryIndex])
        }
        return result
    }
}

/// Renders a standalone Markdown image natively: loads local file images off-main
/// and presents remote `http`/`https` images as safe tappable links without network I/O.
private struct MarkdownLocalImageView: View {
    let alt: String
    let destination: String
    let title: String?
    let baseURL: URL?

    private enum LoadState {
        case loading
        case loaded(NSImage)
        case unavailable
    }

    private struct LoadedImagePayload: @unchecked Sendable {
        let image: NSImage
    }

    private nonisolated static let maxImageBytes: Int64 = 50 * 1024 * 1024

    @State private var loadState: LoadState = .loading

    private var target: MarkdownImageTarget {
        MarkdownImageTarget.resolve(destination: destination, baseURL: baseURL)
    }

    private var accessibleLabel: String {
        if !alt.isEmpty { return alt }
        if let title, !title.isEmpty { return title }
        return destination
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch target {
            case .localFile(let fileURL):
                localImageContent(fileURL: fileURL)
            case .remote(let remoteURL):
                remoteImageLink(url: remoteURL)
            case .invalid:
                unavailableView
            }

            if let title, !title.isEmpty {
                Text(title)
                    .font(.system(size: SystemTextSize.subheadline))
                    .foregroundColor(Color(nsColor: .secondaryLabelColor))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func localImageContent(fileURL: URL) -> some View {
        Group {
            switch loadState {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    if !alt.isEmpty {
                        Text(alt)
                            .font(.system(size: SystemTextSize.subheadline))
                            .foregroundColor(Color(nsColor: .secondaryLabelColor))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(nsColor: .underPageBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))

            case .loaded(let nsImage):
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(
                        maxWidth: max(nsImage.size.width, 1),
                        maxHeight: 540,
                        alignment: .leading
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                    )
                    .accessibilityLabel(accessibleLabel)

            case .unavailable:
                unavailableView
            }
        }
        .task(id: fileURL) {
            loadState = .loading
            let payload: LoadedImagePayload? = await Task.detached(priority: .userInitiated) {
                var info = stat()
                guard stat(fileURL.path, &info) == 0,
                      (info.st_mode & S_IFMT) == S_IFREG,
                      info.st_size > 0,
                      info.st_size <= Self.maxImageBytes,
                      let data = try? Data(contentsOf: fileURL),
                      let image = NSImage(data: data),
                      image.size.width > 0,
                      image.size.height > 0 else {
                    return nil
                }
                return LoadedImagePayload(image: image)
            }.value
            guard !Task.isCancelled else { return }
            if let payload {
                loadState = .loaded(payload.image)
            } else {
                loadState = .unavailable
            }
        }
    }

    private func remoteImageLink(url: URL) -> some View {
        let displayLabel = alt.isEmpty
            ? String(localized: "markdown.image.remoteLink", defaultValue: "Open remote image")
            : alt
        return Link(destination: url) {
            HStack(spacing: 6) {
                Image(systemName: "photo")
                    .font(.system(size: SystemTextSize.callout))
                Text(displayLabel)
                    .font(.system(size: SystemTextSize.body))
                    .lineLimit(2)
            }
            .foregroundColor(Color.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )
        }
        .accessibilityLabel(accessibleLabel)
        .safeHelp(url.absoluteString)
    }

    private var unavailableView: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: SystemTextSize.callout))
                .foregroundColor(Color(nsColor: .secondaryLabelColor))
            Text(
                alt.isEmpty
                    ? String(localized: "markdown.image.unavailable", defaultValue: "Image unavailable")
                    : alt
            )
            .font(.system(size: SystemTextSize.subheadline))
            .foregroundColor(Color(nsColor: .secondaryLabelColor))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .underPageBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
        .accessibilityLabel(accessibleLabel)
    }
}

// MARK: - Alert Callout, Code Block & Footnotes Views

private struct MarkdownAlertCalloutView: View {
    let kind: MarkdownAlertKind
    let blocks: [NativeMarkdownBlock]
    let baseURL: URL?
    let isDark: Bool
    let footnoteIDs: Set<String>

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: kind.symbolName)
                .foregroundColor(kind.tintColor)
                .font(.system(size: SystemTextSize.callout, weight: .semibold))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.displayName)
                    .font(.system(size: SystemTextSize.callout, weight: .semibold))
                    .foregroundColor(kind.tintColor)
                NativeMarkdownBlocksView(
                    blocks: blocks,
                    baseURL: baseURL,
                    isDark: isDark,
                    footnoteIDs: footnoteIDs
                )
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(kind.tintColor.opacity(isDark ? 0.12 : 0.08))
        )
        .overlay(
            HStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(kind.tintColor)
                    .frame(width: 3)
                Spacer()
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .padding(.vertical, 8)
    }
}

/// Native code block presentation used for non-Mermaid fenced code blocks.
struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    let isDark: Bool

    private enum CopyFeedbackState {
        case idle
        case copied(Task<Void, Never>)

        var isCopied: Bool {
            if case .copied = self { return true }
            return false
        }
    }

    @State private var copyState: CopyFeedbackState = .idle

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: true) {
                codeTextView
                    .padding(.vertical, 12)
                    .padding(.leading, 12)
                    .padding(.trailing, 40)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            copyButton
                .padding(6)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onDisappear {
            if case .copied(let pending) = copyState {
                pending.cancel()
                copyState = .idle
            }
        }
    }

    private var codeTextView: some View {
        Text(highlightedCode)
            .font(.system(size: SystemTextSize.body, design: .monospaced))
    }

    private var highlightedCode: AttributedString {
        let detected = NativeCodeLanguage.detect(fenceTag: language)
        guard detected != .plain, code.utf8.count <= 65_536 else {
            var plain = AttributedString(code)
            plain.foregroundColor = Color(nsColor: .labelColor)
            return plain
        }
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        var combined = AttributedString()
        for (idx, line) in lines.enumerated() {
            if idx > 0 { combined.append(AttributedString("\n")) }
            combined.append(NativeCodeHighlighter.highlight(String(line), language: detected))
        }
        return combined
    }

    private var copyButton: some View {
        let label = copyState.isCopied
            ? String(localized: "markdown.code.copied", defaultValue: "Copied")
            : String(localized: "markdown.code.copy", defaultValue: "Copy code")
        return Button(action: copyCode) {
            Image(systemName: copyState.isCopied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(
                    copyState.isCopied
                        ? Color(nsColor: .systemGreen)
                        : Color(nsColor: .secondaryLabelColor)
                )
                .frame(width: 24, height: 24)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .safeHelp(label)
    }

    private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        if case .copied(let pending) = copyState {
            pending.cancel()
        }
        let reset = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            copyState = .idle
        }
        copyState = .copied(reset)
    }
}

private struct MarkdownFootnotesView: View {
    let footnoteOrder: [String]
    let footnotes: [String: String]
    let referenceLinks: [String: URL]
    let baseURL: URL?

    var body: some View {
        let footnoteIDs = Set(footnotes.keys)
        VStack(alignment: .leading, spacing: 6) {
            Divider()
                .padding(.top, 16)
                .padding(.bottom, 6)
            Text(String(localized: "markdown.footnotes.heading", defaultValue: "Footnotes"))
                .font(.system(size: SystemTextSize.subheadline, weight: .semibold))
                .foregroundColor(Color(nsColor: .secondaryLabelColor))
                .padding(.bottom, 2)
            ForEach(footnoteOrder, id: \.self) { id in
                if let noteBody = footnotes[id] {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: "[\(id)]")
                            .font(.system(size: SystemTextSize.subheadline, weight: .medium, design: .monospaced))
                            .foregroundColor(Color(nsColor: .secondaryLabelColor))
                        Text(NativeMarkdownParser.inlineAttributedString(
                            NativeMarkdownParser.resolveReferenceLinks(in: noteBody, referenceLinks: referenceLinks),
                            baseURL: baseURL,
                            fontSize: SystemTextSize.subheadline,
                            textColor: Color(nsColor: .secondaryLabelColor),
                            footnoteIDs: footnoteIDs
                        ))
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .textSelection(.enabled)
    }
}

// MARK: - Native Markdown Blocks Renderer

private struct NativeMarkdownBlocksView: View {
    let blocks: [NativeMarkdownBlock]
    let baseURL: URL?
    let isDark: Bool
    let footnoteIDs: Set<String>

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: NativeMarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            headingView(level: level, text: text)

        case .paragraph(let text):
            Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, footnoteIDs: footnoteIDs))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
                .padding(.bottom, 8)

        case .codeBlock(let language, let code):
            Group {
                if MermaidBlockView.isMermaidLanguage(language) {
                    MermaidBlockView(source: code, isDark: isDark)
                } else {
                    MarkdownCodeBlockView(language: language, code: code, isDark: isDark)
                }
            }
            .padding(.vertical, 8)

        case .blockquote(let children):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                    if case .paragraph(let text) = child {
                        Text(NativeMarkdownParser.inlineAttributedString(
                            text,
                            baseURL: baseURL,
                            textColor: Color(nsColor: .secondaryLabelColor),
                            footnoteIDs: footnoteIDs
                        ))
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        AnyView(blockView(child))
                    }
                }
            }
            .padding(.leading, 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 3)
            }
            .padding(.vertical, 8)

        case .list(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 6) {
                        if item.isTask {
                            Image(systemName: item.isChecked ? "checkmark.square.fill" : "square")
                                .foregroundColor(item.isChecked ? Color.accentColor : Color(nsColor: .secondaryLabelColor))
                                .font(.system(size: SystemTextSize.callout))
                                .padding(.top, 2)
                        } else {
                            Text(verbatim: item.marker)
                                .font(.system(size: SystemTextSize.body))
                                .foregroundColor(Color(nsColor: .secondaryLabelColor))
                                .frame(minWidth: 14, alignment: .trailing)
                        }
                        Text(NativeMarkdownParser.inlineAttributedString(item.text, baseURL: baseURL, footnoteIDs: footnoteIDs))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.indentLevel) * 16)
                }
            }
            .padding(.vertical, 4)

        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows)
                .padding(.vertical, 8)

        case .image(let alt, let destination, let title):
            MarkdownLocalImageView(
                alt: alt,
                destination: destination,
                title: title,
                baseURL: baseURL
            )

        case .thematicBreak:
            Divider()
                .padding(.vertical, 16)
        }
    }

    @ViewBuilder
    private func headingView(level: Int, text: String) -> some View {
        switch level {
        case 1:
            VStack(alignment: .leading, spacing: 8) {
                Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.largeTitle, weight: .bold, footnoteIDs: footnoteIDs))
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            .padding(.top, 24)
            .padding(.bottom, 16)
        case 2:
            VStack(alignment: .leading, spacing: 6) {
                Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.title, weight: .bold, footnoteIDs: footnoteIDs))
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            .padding(.top, 20)
            .padding(.bottom, 12)
        case 3:
            Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.title2, weight: .semibold, footnoteIDs: footnoteIDs))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)
                .padding(.bottom, 8)
        case 4:
            Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.title3, weight: .semibold, footnoteIDs: footnoteIDs))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
                .padding(.bottom, 6)
        case 5:
            Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.headline, weight: .medium, footnoteIDs: footnoteIDs))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
                .padding(.bottom, 4)
        default:
            Text(NativeMarkdownParser.inlineAttributedString(
                text,
                baseURL: baseURL,
                fontSize: SystemTextSize.subheadline,
                weight: .medium,
                textColor: Color(nsColor: .secondaryLabelColor),
                footnoteIDs: footnoteIDs
            ))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
            .padding(.bottom, 4)
        }
    }

    private func tableView(headers: [String], rows: [[String]]) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                        Text(NativeMarkdownParser.inlineAttributedString(header, baseURL: baseURL, weight: .semibold, footnoteIDs: footnoteIDs))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.8))

                Divider()

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(NativeMarkdownParser.inlineAttributedString(cell, baseURL: baseURL, footnoteIDs: footnoteIDs))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .background(rowIndex.isMultiple(of: 2) ? Color.clear : Color(nsColor: .controlBackgroundColor).opacity(0.45))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }
}

// MARK: - Link routing

/// Links in rendered Markdown: web and mail links open as usual, Markdown files open in a
/// Markdown panel, and every other target goes through `ExternalOpenPolicy`'s prompt, so a
/// README cannot launch `x.command` with one click.
@MainActor
enum MarkdownLinkRouter {
    static func open(_ url: URL) -> OpenURLAction.Result {
        if ExternalOpenPolicy.opensWithoutPrompt(url) { return .systemAction }
        if url.isFileURL,
           ["md", "markdown"].contains(url.pathExtension.lowercased()),
           let workspace = AppDelegate.shared?.tabManager?.selectedWorkspace,
           let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first,
           workspace.newMarkdownSurface(inPane: paneId, filePath: url.path, focus: true) != nil {
            return .handled
        }
        ExternalOpenPolicy.confirmAndOpen(url)
        return .handled
    }
}

// MARK: - MarkdownDocumentView

/// The full-document native Markdown rendering boundary.
struct MarkdownDocumentView: View {
    let document: ParsedMarkdownDocument
    let baseURL: URL?
    let presentation: MarkdownDocumentPresentation

    init(
        document: ParsedMarkdownDocument,
        baseURL: URL?,
        presentation: MarkdownDocumentPresentation
    ) {
        self.document = document
        self.baseURL = baseURL
        self.presentation = presentation
    }

    init(
        content: String,
        baseURL: URL?,
        presentation: MarkdownDocumentPresentation
    ) {
        self.init(
            document: ParsedMarkdownDocument.parse(content, baseURL: baseURL),
            baseURL: baseURL,
            presentation: presentation
        )
    }

    var body: some View {
        let isDark = presentation.colorScheme == .dark
        let footnoteIDs = Set(document.footnotes.keys)
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(document.segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .markdown(let blocks):
                    NativeMarkdownBlocksView(
                        blocks: blocks,
                        baseURL: baseURL,
                        isDark: isDark,
                        footnoteIDs: footnoteIDs
                    )
                    .textSelection(.enabled)
                case .alert(let kind, let blocks):
                    MarkdownAlertCalloutView(
                        kind: kind,
                        blocks: blocks,
                        baseURL: baseURL,
                        isDark: isDark,
                        footnoteIDs: footnoteIDs
                    )
                case .compare(let language, let before, let after):
                    MarkdownCompareView(
                        language: language,
                        beforeCode: before,
                        afterCode: after,
                        isDark: isDark
                    )
                }
            }

            if !document.footnoteOrder.isEmpty {
                MarkdownFootnotesView(
                    footnoteOrder: document.footnoteOrder,
                    footnotes: document.footnotes,
                    referenceLinks: document.referenceLinks,
                    baseURL: baseURL
                )
            }
        }
        .environment(\.openURL, OpenURLAction { MarkdownLinkRouter.open($0) })
    }
}
