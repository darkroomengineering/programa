import Darwin
import Foundation
import MCP

/// One ranked skill match returned by `SkillsSearchTool.search(query:limit:searchRoots:)`.
struct SkillSearchHit: Equatable, Codable, Sendable {
    let name: String
    let path: String
    let description: String
    let snippet: String
    let score: Int
}

/// Offline ranked search over installed and repository `SKILL.md` files (search-never-list).
enum SkillsSearchTool {
    static let defaultLimit = 8
    static let maximumLimit = 25
    private static let snippetWidth = 300
    private static let maximumSkillFileBytes = 256 * 1024
    private static let maximumWalkDepth = 3
    private static let identifierPunctuation = CharacterSet(charactersIn: "._-")

    static let mcpTool = Tool(
        name: "skills_search",
        description: "Search installed and repository SKILL.md workflows by keyword without listing all skills. Returns ranked matches with name, path, description, and snippet.",
        inputSchema: ProgramaToolSchema.object(properties: [
            "query": [
                "type": "string",
                "minLength": 1,
                "description": .string("Keywords describing the workflow or skill to find."),
            ],
            "limit": [
                "type": "integer",
                "minimum": 1,
                "maximum": .int(maximumLimit),
                "default": .int(defaultLimit),
                "description": .string("Maximum number of ranked skill matches to return (1-\(maximumLimit), default \(defaultLimit))."),
            ],
        ], required: ["query"])
    )

    static let definition = mcpTool

    /// Trusted built-in search roots: `~/.claude/skills`, `~/.agents/skills`,
    /// `~/.gemini/config/plugins/darkroom/skills`, and `<process cwd>/.agents/skills`.
    static func defaultSearchRoots() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let processCwd = fm.currentDirectoryPath
        var candidates: [URL] = [
            home.appendingPathComponent(".claude/skills", isDirectory: true),
            home.appendingPathComponent(".agents/skills", isDirectory: true),
            home.appendingPathComponent(".gemini/config/plugins/darkroom/skills", isDirectory: true),
        ]
        if !processCwd.isEmpty {
            candidates.append(
                URL(fileURLWithPath: processCwd, isDirectory: true)
                    .appendingPathComponent(".agents/skills", isDirectory: true)
            )
        }
        var seen: Set<String> = []
        return candidates.filter { url in
            seen.insert(url.standardizedFileURL.path).inserted
        }
    }

    /// MCP tool handler validating arguments and returning JSON-serializable search results.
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

        // Never accept caller-supplied filesystem roots from an observe-tier MCP client.
        let roots = defaultSearchRoots()
        let hits = search(query: query, limit: limit, searchRoots: roots)
        return [
            "results": hits.map { hit in
                [
                    "name": hit.name,
                    "path": hit.path,
                    "description": hit.description,
                    "snippet": hit.snippet,
                    "score": hit.score,
                ] as [String: Any]
            },
        ]
    }

    /// Pure Foundation search helper (testable without an MCP server runtime).
    static func search(
        query: String,
        limit: Int = defaultLimit,
        searchRoots: [URL]? = nil
    ) -> [SkillSearchHit] {
        let queryTerms = normalizedTerms(in: query)
        guard !queryTerms.isEmpty, limit > 0 else { return [] }
        let clampedLimit = min(max(1, limit), maximumLimit)

        let roots = searchRoots ?? defaultSearchRoots()
        let skillFiles = discoverSkillFiles(under: roots)

        var hits: [SkillSearchHit] = []
        for candidate in skillFiles {
            guard let text = readBoundedUTF8(
                at: candidate.fileURL,
                inside: candidate.root,
                maxBytes: maximumSkillFileBytes
            ) else { continue }
            guard let hit = scoreSkillFile(url: candidate.fileURL, text: text, queryTerms: queryTerms) else { continue }
            hits.append(hit)
        }

        hits.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return (lhs.name, lhs.path) < (rhs.name, rhs.path)
        }
        return Array(hits.prefix(clampedLimit))
    }

    // MARK: - Discovery & Parsing

    private static func discoverSkillFiles(under roots: [URL]) -> [(fileURL: URL, root: URL)] {
        let fm = FileManager.default
        var results: [(fileURL: URL, root: URL)] = []
        var seenCanonicalFiles: Set<String> = []
        var visitedDirs: Set<String> = []

        for root in roots {
            let standardizedRoot = root.standardizedFileURL
            var rootStat = stat()
            guard lstat(standardizedRoot.path, &rootStat) == 0,
                  (rootStat.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            let canonicalRoot = standardizedRoot.resolvingSymlinksInPath().standardizedFileURL.path
            let canonicalRootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

            func walk(_ directory: URL, depth: Int) {
                guard depth <= maximumWalkDepth else { return }
                var dirStat = stat()
                guard lstat(directory.path, &dirStat) == 0,
                      (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                    return
                }
                let canonicalDir = directory.resolvingSymlinksInPath().standardizedFileURL.path
                guard canonicalDir == canonicalRoot || canonicalDir.hasPrefix(canonicalRootPrefix) else {
                    return
                }
                guard visitedDirs.insert(canonicalDir).inserted else { return }

                guard let children = try? fm.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                    options: []
                ) else {
                    return
                }

                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    let name = child.lastPathComponent
                    if name == ".git" || name == "node_modules" || name == ".DS_Store" { continue }

                    let values = try? child.resourceValues(forKeys: [.isSymbolicLinkKey])
                    if values?.isSymbolicLink == true { continue }

                    var childStat = stat()
                    guard lstat(child.path, &childStat) == 0 else { continue }
                    let fileType = childStat.st_mode & S_IFMT
                    if fileType == S_IFLNK { continue }

                    if name == "SKILL.md" {
                        guard fileType == S_IFREG else { continue }
                        let canonicalChild = child.resolvingSymlinksInPath().standardizedFileURL.path
                        guard canonicalChild.hasPrefix(canonicalRootPrefix) else { continue }
                        if seenCanonicalFiles.insert(canonicalChild).inserted {
                            results.append((fileURL: child.standardizedFileURL, root: standardizedRoot))
                        }
                        continue
                    }

                    if fileType == S_IFDIR {
                        walk(child.standardizedFileURL, depth: depth + 1)
                    }
                }
            }

            walk(standardizedRoot, depth: 0)
        }
        return results
    }

    private static func readBoundedUTF8(at url: URL, inside rootDir: URL, maxBytes: Int) -> String? {
        guard maxBytes >= 0 else { return nil }
        let rootURL = rootDir.standardizedFileURL
        let targetURL = url.standardizedFileURL
        let rootPath = rootURL.path
        let targetPath = targetURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard targetPath.hasPrefix(rootPrefix) else { return nil }

        let relativePath = String(targetPath.dropFirst(rootPrefix.count))
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }

        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }

        var dirFD = Darwin.open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return nil }

        for component in components.dropLast() {
            let nextFD = Darwin.openat(dirFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(dirFD)
            guard nextFD >= 0 else { return nil }
            dirFD = nextFD
        }

        let fileName = components[components.count - 1]
        let fileFD = Darwin.openat(dirFD, fileName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        Darwin.close(dirFD)
        guard fileFD >= 0 else { return nil }
        defer { Darwin.close(fileFD) }

        var fileStat = stat()
        guard fstat(fileFD, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_size >= 0,
              fileStat.st_size <= off_t(maxBytes) else {
            return nil
        }

        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalTarget = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard canonicalTarget.hasPrefix(canonicalPrefix) else { return nil }

        var data = Data()
        data.reserveCapacity(min(Int(fileStat.st_size), maxBytes))
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let remainingPlusOne = (maxBytes - data.count) + 1
            let toRead = min(buffer.count, remainingPlusOne)
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(fileFD, rawBuffer.baseAddress, toRead)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if bytesRead == 0 { break }
            if data.count + bytesRead > maxBytes { return nil }
            data.append(buffer, count: bytesRead)
        }

        return String(data: data, encoding: .utf8)
    }

    private struct ParsedSkill {
        let name: String
        let description: String
        let bodyLines: [Substring]
    }

    private static func parseSkill(url: URL, text: String) -> ParsedSkill {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var frontmatterName: String?
        var frontmatterDescription: String?
        var bodyStart = 0

        if let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" {
            var index = 1
            while index < lines.count {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                if trimmed == "---" {
                    bodyStart = index + 1
                    break
                }
                if let colon = lines[index].firstIndex(of: ":") {
                    let key = lines[index][..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    var value = lines[index][lines[index].index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if value == "|" || value == ">" || value == "|-" || value == ">-" {
                        var blockLines: [String] = []
                        var nextIndex = index + 1
                        while nextIndex < lines.count {
                            let nextLine = lines[nextIndex]
                            if nextLine.hasPrefix(" ") || nextLine.hasPrefix("\t") || nextLine.trimmingCharacters(in: .whitespaces).isEmpty {
                                let cleaned = nextLine.trimmingCharacters(in: .whitespaces)
                                if !cleaned.isEmpty { blockLines.append(cleaned) }
                                nextIndex += 1
                            } else {
                                break
                            }
                        }
                        value = blockLines.joined(separator: " ")
                        index = nextIndex - 1
                    } else {
                        value = unquoteYAML(value)
                    }
                    if key == "name", !value.isEmpty { frontmatterName = value }
                    if key == "description", !value.isEmpty { frontmatterDescription = value }
                }
                index += 1
            }
        }

        let bodyLines = Array(lines[bodyStart...])
        let fallbackName = url.deletingLastPathComponent().lastPathComponent
        let resolvedName = frontmatterName ?? (fallbackName.isEmpty ? "skill" : fallbackName)
        let resolvedDescription = frontmatterDescription ?? firstProseSummary(in: bodyLines)
        return ParsedSkill(name: resolvedName, description: resolvedDescription, bodyLines: bodyLines)
    }

    private static func unquoteYAML(_ raw: String) -> String {
        if raw.count >= 2,
           (raw.hasPrefix("\"") && raw.hasSuffix("\"")) || (raw.hasPrefix("'") && raw.hasSuffix("'")) {
            return String(raw.dropFirst().dropLast())
        }
        return raw
    }

    private static func firstProseSummary(in lines: [Substring]) -> String {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("```") { continue }
            return String(trimmed.prefix(240))
        }
        return ""
    }

    // MARK: - Scoring & Snippets

    private static func scoreSkillFile(url: URL, text: String, queryTerms: Set<String>) -> SkillSearchHit? {
        let parsed = parseSkill(url: url, text: text)

        var score = 0
        score += tokens(in: parsed.name[...]).reduce(0) { acc, token in
            acc + (queryTerms.contains(canonicalTerm(token)) ? 5 : 0)
        }
        score += tokens(in: parsed.description[...]).reduce(0) { acc, token in
            acc + (queryTerms.contains(canonicalTerm(token)) ? 3 : 0)
        }

        var bestLineScore = 0
        var bestLineIndex = 0
        var bestMatch: Substring?

        for (index, line) in parsed.bodyLines.enumerated() {
            var firstMatch: Substring?
            let matches = tokens(in: line).reduce(0) { acc, token in
                guard queryTerms.contains(canonicalTerm(token)) else { return acc }
                if firstMatch == nil { firstMatch = token }
                return acc + 1
            }
            guard matches > 0 else { continue }
            let trimmed = line.drop(while: { $0 == " " })
            let isHeading = trimmed.first == "#"
            let lineScore = isHeading ? matches * 3 : matches
            score += lineScore
            if lineScore > bestLineScore {
                bestLineScore = lineScore
                bestLineIndex = index
                bestMatch = firstMatch
            }
        }

        guard score > 0 else { return nil }

        let snippet: String
        if let bestMatch, !parsed.bodyLines.isEmpty {
            let start = max(0, bestLineIndex - 1)
            let end = min(parsed.bodyLines.count, bestLineIndex + 4)
            snippet = (start..<end).map { idx in
                snippetLine(parsed.bodyLines[idx], around: idx == bestLineIndex ? bestMatch : nil)
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            snippet = String(parsed.description.prefix(snippetWidth))
        }

        return SkillSearchHit(
            name: parsed.name,
            path: url.path,
            description: parsed.description,
            snippet: snippet,
            score: score
        )
    }

    private static func canonicalTerm(_ token: Substring) -> String {
        token.trimmingCharacters(in: identifierPunctuation).lowercased()
    }

    private static func tokens(in text: Substring) -> [Substring] {
        text.split { !$0.isLetter && !$0.isNumber && $0 != "." && $0 != "_" && $0 != "-" }
    }

    private static func normalizedTerms(in query: String) -> Set<String> {
        Set(tokens(in: query[...]).map(canonicalTerm).filter { !$0.isEmpty })
    }

    private static func snippetLine(_ line: Substring, around match: Substring?) -> String {
        let prefix = line.prefix(snippetWidth)
        guard let match, match.endIndex > prefix.endIndex else { return String(prefix) }
        let context = max(0, snippetWidth - match.count) / 2
        let start = line.index(match.startIndex, offsetBy: -context, limitedBy: line.startIndex) ?? line.startIndex
        return String(line[start...].prefix(snippetWidth))
    }
}
