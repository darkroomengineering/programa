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
enum MarkdownAlertKind: String {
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

/// Plain-text Find presentation, using the same segments as the formatted view.
enum MarkdownDocumentSearch {
    static func text(from content: String) -> String {
        MarkdownAlertParser.segments(from: content).map { segment in
            switch segment {
            case .markdown(let markdown):
                return NativeMarkdownParser.renderPlainText(markdown)
            case .alert(let kind, let body):
                return kind.displayName + "\n" + NativeMarkdownParser.renderPlainText(body)
            case .compare(let language, let before, let after):
                let beforeTitle = String(localized: "markdown.compare.before", defaultValue: "Before")
                let afterTitle = String(localized: "markdown.compare.after", defaultValue: "After")
                let suffix = language.isEmpty ? "" : " (\(language))"
                return [beforeTitle + suffix, before, afterTitle + suffix, after].joined(separator: "\n")
            }
        }.joined(separator: "\n\n")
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

private enum NativeMarkdownBlock {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String?, code: String)
    case blockquote([NativeMarkdownBlock])
    case list([ListItem])
    case table(headers: [String], rows: [[String]])
    case thematicBreak

    struct ListItem {
        let marker: String
        let isTask: Bool
        let isChecked: Bool
        let text: String
        let indentLevel: Int
    }
}

private enum NativeMarkdownParser {
    static func parseBlocks(_ markdown: String) -> [NativeMarkdownBlock] {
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
                blocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix(">") {
                        var rest = candidate.dropFirst()
                        if rest.first == " " { rest = rest.dropFirst() }
                        quoteLines.append(String(rest))
                        index += 1
                    } else if candidate.isEmpty {
                        break
                    } else {
                        break
                    }
                }
                let inner = parseBlocks(quoteLines.joined(separator: "\n"))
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
                        rows.append(normalizeTableRow(row, count: headers.count))
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // List (unordered, ordered, or task list)
            if parseListItem(line) != nil {
                var items: [NativeMarkdownBlock.ListItem] = []
                while index < lines.count {
                    if let item = parseListItem(lines[index]) {
                        items.append(item)
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.list(items))
                continue
            }

            // Paragraph (until blank line or next block opener)
            var paragraphLines: [String] = []
            while index < lines.count {
                let candidate = lines[index]
                let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                if candidateTrimmed.isEmpty { break }
                if !paragraphLines.isEmpty {
                    if parseFenceOpen(candidate) != nil
                        || isThematicBreak(candidateTrimmed)
                        || parseHeading(candidateTrimmed) != nil
                        || candidateTrimmed.hasPrefix(">")
                        || parseListItem(candidate) != nil {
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
                blocks.append(.paragraph(paragraphLines.joined(separator: "\n")))
            }
        }

        return blocks
    }

    static func inlineAttributedString(
        _ source: String,
        baseURL: URL?,
        fontSize: CGFloat = SystemTextSize.body,
        weight: Font.Weight = .regular,
        textColor: Color = Color(nsColor: .labelColor)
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

        return attributed
    }

    static func renderPlainText(_ markdown: String) -> String {
        parseBlocks(markdown).map(plainText(of:)).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private static func plainText(of block: NativeMarkdownBlock) -> String {
        switch block {
        case .heading(_, let text):
            return inlinePlainText(text)
        case .paragraph(let text):
            return inlinePlainText(text)
        case .codeBlock(_, let code):
            return code
        case .blockquote(let children):
            return children.map(plainText(of:)).joined(separator: "\n")
        case .list(let items):
            return items.map { inlinePlainText($0.text) }.joined(separator: "\n")
        case .table(let headers, let rows):
            let headerLine = headers.map(inlinePlainText).joined(separator: "\t")
            let bodyLines = rows.map { $0.map(inlinePlainText).joined(separator: "\t") }
            return ([headerLine] + bodyLines).joined(separator: "\n")
        case .thematicBreak:
            return ""
        }
    }

    private static func inlinePlainText(_ source: String) -> String {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        if let parsed = try? AttributedString(markdown: source, options: options) {
            return String(parsed.characters)
        }
        return source
    }

    private struct FenceOpen {
        let character: Character
        let count: Int
        let language: String?
    }

    private static func parseFenceOpen(_ line: String) -> FenceOpen? {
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

    private static func isFenceClose(_ line: String, character: Character, count: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= count else { return false }
        return trimmed.allSatisfy { $0 == character }
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { !$0.isWhitespace }
        guard stripped.count >= 3, let first = stripped.first,
              first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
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

    private static func parseListItem(_ line: String) -> NativeMarkdownBlock.ListItem? {
        let leadingSpaces = line.prefix(while: { $0 == " " }).count
        let indentLevel = leadingSpaces / 2
        let trimmed = line.dropFirst(leadingSpaces)

        // Unordered: -, *, +
        if let first = trimmed.first, (first == "-" || first == "*" || first == "+") {
            let afterMarker = trimmed.dropFirst()
            guard afterMarker.first == " " || afterMarker.first == "\t" else { return nil }
            let body = afterMarker.dropFirst().trimmingCharacters(in: .whitespaces)
            return parseTaskOrPlainItem(marker: "•", body: body, indentLevel: indentLevel)
        }

        // Ordered: 1. or 1)
        let digits = trimmed.prefix(while: { $0.isNumber })
        if !digits.isEmpty {
            let afterDigits = trimmed.dropFirst(digits.count)
            if let punct = afterDigits.first, punct == "." || punct == ")" {
                let afterPunct = afterDigits.dropFirst()
                if afterPunct.first == " " || afterPunct.first == "\t" {
                    let body = afterPunct.dropFirst().trimmingCharacters(in: .whitespaces)
                    return parseTaskOrPlainItem(marker: "\(digits).", body: body, indentLevel: indentLevel)
                }
            }
        }

        return nil
    }

    private static func parseTaskOrPlainItem(
        marker: String,
        body: String,
        indentLevel: Int
    ) -> NativeMarkdownBlock.ListItem {
        if body.hasPrefix("[ ] ") {
            return .init(marker: marker, isTask: true, isChecked: false, text: String(body.dropFirst(4)), indentLevel: indentLevel)
        }
        if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
            return .init(marker: marker, isTask: true, isChecked: true, text: String(body.dropFirst(4)), indentLevel: indentLevel)
        }
        return .init(marker: marker, isTask: false, isChecked: false, text: body, indentLevel: indentLevel)
    }

    private static func parseTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var inner = trimmed
        if inner.hasPrefix("|") { inner.removeFirst() }
        if inner.hasSuffix("|") { inner.removeLast() }
        let cells = inner.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.isEmpty ? nil : cells
    }

    private static func isTableSeparatorRow(_ line: String, columnCount: Int) -> Bool {
        guard let cells = parseTableRow(line), cells.count == columnCount else { return false }
        return cells.allSatisfy { cell in
            let stripped = cell.trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty else { return false }
            let core = stripped.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return core.count >= 3 && core.allSatisfy { $0 == "-" }
        }
    }

    private static func normalizeTableRow(_ row: [String], count: Int) -> [String] {
        if row.count == count { return row }
        if row.count > count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }
}

// MARK: - Alert Callout & Code Block Views

private struct MarkdownAlertCalloutView: View {
    let kind: MarkdownAlertKind
    let text: String
    let baseURL: URL?
    let isDark: Bool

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
                    blocks: NativeMarkdownParser.parseBlocks(text),
                    baseURL: baseURL,
                    isDark: isDark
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

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Text(verbatim: code)
                .font(.system(size: SystemTextSize.body, design: .monospaced))
                .foregroundColor(Color(nsColor: .labelColor))
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Native Markdown Blocks Renderer

private struct NativeMarkdownBlocksView: View {
    let blocks: [NativeMarkdownBlock]
    let baseURL: URL?
    let isDark: Bool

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
            Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL))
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
            HStack(alignment: .top, spacing: 0) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        if case .paragraph(let text) = child {
                            Text(NativeMarkdownParser.inlineAttributedString(
                                text,
                                baseURL: baseURL,
                                textColor: Color(nsColor: .secondaryLabelColor)
                            ))
                            .fixedSize(horizontal: false, vertical: true)
                        } else {
                            AnyView(blockView(child))
                        }
                    }
                }
                .padding(.leading, 12)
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
                        Text(NativeMarkdownParser.inlineAttributedString(item.text, baseURL: baseURL))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.indentLevel) * 16)
                }
            }
            .padding(.vertical, 4)

        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows)
                .padding(.vertical, 8)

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
                Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.largeTitle, weight: .bold))
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            .padding(.top, 24)
            .padding(.bottom, 16)
        case 2:
            VStack(alignment: .leading, spacing: 6) {
                Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.title, weight: .bold))
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            .padding(.top, 20)
            .padding(.bottom, 12)
        case 3:
            Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.title2, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)
                .padding(.bottom, 8)
        case 4:
            Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.title3, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
                .padding(.bottom, 6)
        case 5:
            Text(NativeMarkdownParser.inlineAttributedString(text, baseURL: baseURL, fontSize: SystemTextSize.headline, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
                .padding(.bottom, 4)
        default:
            Text(NativeMarkdownParser.inlineAttributedString(
                text,
                baseURL: baseURL,
                fontSize: SystemTextSize.subheadline,
                weight: .medium,
                textColor: Color(nsColor: .secondaryLabelColor)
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
                        Text(NativeMarkdownParser.inlineAttributedString(header, baseURL: baseURL, weight: .semibold))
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
                            Text(NativeMarkdownParser.inlineAttributedString(cell, baseURL: baseURL))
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
    let content: String
    let baseURL: URL?
    let presentation: MarkdownDocumentPresentation

    private var segments: [MarkdownDocumentSegment] {
        MarkdownAlertParser.segments(from: content)
    }

    var body: some View {
        let isDark = presentation.colorScheme == .dark
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .markdown(let text):
                    NativeMarkdownBlocksView(
                        blocks: NativeMarkdownParser.parseBlocks(text),
                        baseURL: baseURL,
                        isDark: isDark
                    )
                    .textSelection(.enabled)
                case .alert(let kind, let text):
                    MarkdownAlertCalloutView(
                        kind: kind,
                        text: text,
                        baseURL: baseURL,
                        isDark: isDark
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
        }
        .environment(\.openURL, OpenURLAction { MarkdownLinkRouter.open($0) })
    }
}
