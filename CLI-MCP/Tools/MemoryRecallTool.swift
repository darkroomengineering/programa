import Foundation
import MCP

/// One ranked operational memory match returned by `MemoryRecallTool.recall(query:limit:bodyURL:)`.
struct MemoryRecallHit: Equatable, Codable, Sendable {
    let heading: String
    let snippet: String
    let score: Int
}

/// Read-only on-demand recall over `~/.config/programa/BODY.md` (search-never-list), so Ultron
/// never needs the entire `BODY.md` file in its prompt prefix.
enum MemoryRecallTool {
    static let defaultLimit = 6
    static let maximumLimit = 25
    private static let snippetMaxChars = 420
    private static let identifierPunctuation = CharacterSet(charactersIn: "._-")

    static let mcpTool = Tool(
        name: "memory_recall",
        description: "Search ~/.config/programa/BODY.md living operational memory on demand by keyword (read-only). Returns ranked sections without loading the entire memory file into the prompt.",
        inputSchema: ProgramaToolSchema.object(properties: [
            "query": [
                "type": "string",
                "minLength": 1,
                "description": .string("Keywords to search across BODY.md headings and notes."),
            ],
            "limit": [
                "type": "integer",
                "minimum": 1,
                "maximum": .int(maximumLimit),
                "default": .int(defaultLimit),
                "description": .string("Maximum number of ranked sections to return (1-\(maximumLimit), default \(defaultLimit))."),
            ],
        ], required: ["query"])
    )

    static let definition = mcpTool

    static func defaultBodyURL() -> URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !xdg.isEmpty {
            let expanded = NSString(string: xdg).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
                .appendingPathComponent("programa", isDirectory: true)
                .appendingPathComponent("BODY.md")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("programa", isDirectory: true)
            .appendingPathComponent("BODY.md")
    }

    /// MCP tool handler validating arguments and returning ranked `BODY.md` sections.
    static func search(_ arguments: [String: Value]) throws -> [String: Any] {
        let query = arguments["query"]?.stringValue ?? ""
        let queryTerms = normalizedTerms(in: query)
        guard !queryTerms.isEmpty else {
            throw MCPError.invalidParams("Enter at least one search term.")
        }

        let limit: Int
        switch arguments["limit"] {
        case nil, .some(.null):
            limit = defaultLimit
        case .some(.int(let value)) where (1...maximumLimit).contains(value):
            limit = value
        default:
            throw MCPError.invalidParams("The limit must be an integer between 1 and \(maximumLimit).")
        }

        let hits = recall(query: query, limit: limit)
        return [
            "results": hits.map { hit in
                [
                    "heading": hit.heading,
                    "snippet": hit.snippet,
                    "score": hit.score,
                ] as [String: Any]
            },
        ]
    }

    /// Pure Foundation recall helper (testable without an MCP server runtime).
    static func recall(
        query: String,
        limit: Int = defaultLimit,
        bodyURL: URL? = nil
    ) -> [MemoryRecallHit] {
        let queryTerms = normalizedTerms(in: query)
        guard !queryTerms.isEmpty, limit > 0 else { return [] }
        let clampedLimit = min(max(1, limit), maximumLimit)

        let url = bodyURL ?? defaultBodyURL()
        guard let data = try? Data(contentsOf: url),
              !data.isEmpty,
              let raw = String(data: data, encoding: .utf8) else {
            return []
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let sections = parseSections(trimmed)
        var scored: [(hit: MemoryRecallHit, index: Int)] = []
        for (index, section) in sections.enumerated() {
            let headingScore = tokenList(in: section.heading).reduce(0) { acc, token in
                acc + (queryTerms.contains(token) ? 3 : 0)
            }
            var bodyScore = 0
            var bestLineIndex = 0
            var bestLineScore = 0
            let bodyLines = section.body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (lineIndex, line) in bodyLines.enumerated() {
                let lineMatches = tokenList(in: String(line)).reduce(0) { acc, token in
                    acc + (queryTerms.contains(token) ? 1 : 0)
                }
                bodyScore += lineMatches
                if lineMatches > bestLineScore {
                    bestLineScore = lineMatches
                    bestLineIndex = lineIndex
                }
            }
            let totalScore = headingScore + bodyScore
            guard totalScore > 0 else { continue }

            let snippet = makeSnippet(from: bodyLines, around: bestLineIndex, fallback: section.heading)
            scored.append((
                hit: MemoryRecallHit(heading: section.heading, snippet: snippet, score: totalScore),
                index: index
            ))
        }

        scored.sort { lhs, rhs in
            if lhs.hit.score != rhs.hit.score { return lhs.hit.score > rhs.hit.score }
            return lhs.index > rhs.index
        }
        return Array(scored.prefix(clampedLimit).map(\.hit))
    }

    // MARK: - Section Parsing & Tokenization

    private struct Section {
        let heading: String
        let body: String
    }

    private static func splitRawSections(_ text: String) -> [String] {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var sections: [String] = []
        var current: [Substring] = []

        for line in lines {
            if line.hasPrefix("## ") {
                let block = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !block.isEmpty { sections.append(block) }
                current = [line]
            } else {
                current.append(line)
            }
        }
        let trailing = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty { sections.append(trailing) }
        return sections
    }

    private static func parseSections(_ text: String) -> [Section] {
        let rawBlocks = splitRawSections(text)
        let hasMarkdownHeadings = rawBlocks.contains { $0.hasPrefix("## ") }

        if hasMarkdownHeadings {
            return rawBlocks.map { block in
                let lines = block.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                guard let first = lines.first else { return Section(heading: "Memory", body: block) }
                if first.hasPrefix("## ") {
                    let heading = first.dropFirst(3).trimmingCharacters(in: .whitespaces)
                    let body = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    return Section(heading: heading.isEmpty ? "Memory" : heading, body: body)
                }
                let heading = String(first.prefix(80)).trimmingCharacters(in: .whitespaces)
                return Section(heading: heading.isEmpty ? "Memory" : heading, body: block)
            }
        }

        return text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { paragraph in
                let firstLine = paragraph.split(whereSeparator: \.isNewline).first.map(String.init) ?? paragraph
                let heading = String(firstLine.prefix(80)).trimmingCharacters(in: .whitespaces)
                return Section(heading: heading.isEmpty ? "Memory" : heading, body: paragraph)
            }
    }

    private static func makeSnippet(from lines: [Substring], around focusLine: Int, fallback: String) -> String {
        guard !lines.isEmpty else { return String(fallback.prefix(snippetMaxChars)) }
        let start = max(0, focusLine - 1)
        let end = min(lines.count, focusLine + 4)
        let joined = lines[start..<end]
            .map(String.init)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = joined.isEmpty ? fallback : joined
        if candidate.count <= snippetMaxChars { return candidate }
        return String(candidate.prefix(snippetMaxChars - 1)) + "…"
    }

    private static func tokenList(in text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber && $0 != "." && $0 != "_" && $0 != "-" }
            .map { $0.trimmingCharacters(in: identifierPunctuation).lowercased() }
            .filter { !$0.isEmpty }
    }

    private static func normalizedTerms(in query: String) -> Set<String> {
        Set(tokenList(in: query))
    }
}
