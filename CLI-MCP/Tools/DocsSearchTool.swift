import Foundation
import MCP

enum DocsSearchTool {
    private static let defaultLimit = 8
    private static let maximumLimit = 50
    private static let snippetWidth = 300
    private static let contractPath = "contracts/v2/methods.json"
    private static let identifierPunctuation = CharacterSet(charactersIn: "._")

    private static let appBundle: Bundle? = {
        if Bundle.main.bundleURL.pathExtension == "app" { return .main }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let app = executable.deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        guard app.pathExtension == "app" else { return nil }
        return Bundle(url: app)
    }()

    static let definition = Tool(
        name: "docs_search",
        description: String(
            localized: "mcp.docsSearch.description",
            defaultValue: "Search bundled Programa guides and the v2 socket contract. Returns ranked snippets with source paths and line numbers.",
            bundle: appBundle ?? .main
        ),
        inputSchema: ProgramaToolSchema.object(properties: [
            "query": ["type": "string", "minLength": 1],
            "limit": ["type": "integer", "minimum": 1, "maximum": .int(maximumLimit), "default": .int(defaultLimit)],
        ], required: ["query"])
    )

    private struct Document {
        let path: String
        let lines: [Substring]

        func sections() -> [Range<Int>] {
            var starts = [0]
            var fence: (marker: Character, length: Int)?
            for (index, line) in lines.enumerated() {
                if path == DocsSearchTool.contractPath {
                    if line.hasPrefix("    \""), line.hasSuffix(": {") { starts.append(index) }
                    continue
                }

                let trimmed = line.drop(while: { $0 == " " })
                guard line.count - trimmed.count <= 3 else { continue }
                if let marker = trimmed.first, marker == "`" || marker == "~" {
                    let length = trimmed.prefix(while: { $0 == marker }).count
                    if let open = fence {
                        if marker == open.marker, length >= open.length,
                           trimmed.dropFirst(length).allSatisfy(\.isWhitespace) {
                            fence = nil
                        }
                    } else if length >= 3 {
                        fence = (marker, length)
                    }
                    continue
                }
                guard fence == nil, index > 0 else { continue }
                let hashes = trimmed.prefix(while: { $0 == "#" }).count
                if (1...6).contains(hashes), trimmed.dropFirst(hashes).first?.isWhitespace == true {
                    starts.append(index)
                }
            }
            return zip(starts, starts.dropFirst() + [lines.count]).map { $0.0..<$0.1 }
        }
    }

    static func search(_ arguments: [String: Value], socketMethodsByToolName: [String: String]) throws -> [String: Any] {
        func canonicalTerm(_ token: Substring) -> String {
            let term = token.trimmingCharacters(in: identifierPunctuation).lowercased()
            return socketMethodsByToolName[term] ?? term
        }

        let query = arguments["query"]?.stringValue ?? ""
        let queryTerms = Set(tokens(in: query[...]).map(canonicalTerm).filter { !$0.isEmpty })
        guard !queryTerms.isEmpty else {
            throw MCPError.invalidParams(String(
                localized: "mcp.docsSearch.invalidQuery",
                defaultValue: "Enter at least one search term.",
                bundle: appBundle ?? .main
            ))
        }
        let limit: Int
        switch arguments["limit"] {
        case nil, .some(.null):
            limit = defaultLimit
        case .some(.int(let value)) where (1...maximumLimit).contains(value):
            limit = value
        default:
            throw MCPError.invalidParams(String(
                localized: "mcp.docsSearch.invalidLimit",
                defaultValue: "The limit must be an integer between 1 and \(maximumLimit).",
                bundle: appBundle ?? .main
            ))
        }

        var matches: [(score: Int, path: String, line: Int, snippet: String)] = []
        for document in try documents() {
            for section in document.sections() {
                var score = 0
                var bestLineScore = 0
                var bestLine = section.lowerBound
                var bestMatch: Substring?
                for index in section {
                    var firstMatch: Substring?
                    let frequency = tokens(in: document.lines[index]).count { token in
                        guard queryTerms.contains(canonicalTerm(token)) else { return false }
                        if firstMatch == nil { firstMatch = token }
                        return true
                    }
                    let lineScore = index == section.lowerBound ? frequency * 3 : frequency
                    score += lineScore
                    if lineScore > bestLineScore {
                        bestLineScore = lineScore
                        bestLine = index
                        bestMatch = firstMatch
                    }
                }
                guard let bestMatch else { continue }
                let start = max(section.lowerBound, bestLine - 1)
                let end = min(section.upperBound, bestLine + 4)
                let snippet = (start..<end).map { index in
                    snippetLine(document.lines[index], around: index == bestLine ? bestMatch : nil)
                }.joined(separator: "\n")
                matches.append((score, document.path, start + 1, snippet))
            }
        }
        matches.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return ($0.path, $0.line) < ($1.path, $1.line)
        }
        return ["results": matches.prefix(limit).map {
            ["path": $0.path, "line": $0.line, "snippet": $0.snippet] as [String: Any]
        }]
    }

    private static func documents() throws -> [Document] {
        do {
            guard let resources = appBundle?.resourceURL else { throw CocoaError(.fileReadNoSuchFile) }
            let docs = resources.appendingPathComponent("programa-docs", isDirectory: true)
            let guides = try FileManager.default.contentsOfDirectory(
                at: docs, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
            var sources = guides.filter { $0.pathExtension == "md" }.map { ($0, "docs/\($0.lastPathComponent)") }
            sources.append((docs.appendingPathComponent("methods.json"), contractPath))
            return try sources.map { url, path in
                let text = try String(contentsOf: url, encoding: .utf8)
                return Document(path: path, lines: text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline))
            }
        } catch {
            throw MCPError.internalError(String(
                localized: "mcp.docsSearch.unavailable",
                defaultValue: "Unable to read the bundled Programa documentation.",
                bundle: appBundle ?? .main
            ))
        }
    }

    private static func tokens(in text: Substring) -> [Substring] {
        text.split { !$0.isLetter && !$0.isNumber && $0 != "." && $0 != "_" }
    }

    private static func snippetLine(_ line: Substring, around match: Substring?) -> String {
        let prefix = line.prefix(snippetWidth)
        guard let match, match.endIndex > prefix.endIndex else { return String(prefix) }
        let context = max(0, snippetWidth - match.count) / 2
        let start = line.index(match.startIndex, offsetBy: -context, limitedBy: line.startIndex) ?? line.startIndex
        return String(line[start...].prefix(snippetWidth))
    }
}
