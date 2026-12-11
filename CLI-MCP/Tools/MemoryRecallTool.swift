import Darwin
import Foundation
import MCP

/// One ranked operational memory match returned by `MemoryRecallTool.recall(query:limit:bodyURL:)`.
struct MemoryRecallHit: Equatable, Codable, Sendable {
    let heading: String
    let snippet: String
    let score: Int
}

/// Result returned by `MemoryRecallTool.append(heading:note:timestamp:bodyURL:maxFileBytes:)`.
struct MemoryAppendResult: Equatable, Codable, Sendable {
    let path: String
    let heading: String
    let timestamp: String
    let bytesWritten: Int
    let compacted: Bool
}

/// Validation and safety errors thrown by `MemoryRecallTool.append(...)`.
enum MemoryAppendError: Error, Equatable, LocalizedError, Sendable {
    case emptyHeading
    case emptyNote
    case headingTooLong(maxChars: Int)
    case noteTooLarge(maxBytes: Int)
    case invalidTimestamp(String)
    case forbiddenTarget(String)
    case symlinkRejected(String)
    case invalidTargetType(String)
    case invalidExistingEncoding

    var errorDescription: String? {
        switch self {
        case .emptyHeading:
            return "heading must be a non-empty string."
        case .emptyNote:
            return "note must be a non-empty string."
        case .headingTooLong(let maxChars):
            return "heading exceeds the maximum length of \(maxChars) characters."
        case .noteTooLarge(let maxBytes):
            return "note exceeds the maximum size of \(maxBytes) UTF-8 bytes."
        case .invalidTimestamp(let raw):
            return "timestamp '\(raw)' is not a valid ISO-8601 date-time string."
        case .forbiddenTarget(let path):
            return "Refusing to modify read-only memory file: \(path)."
        case .symlinkRejected(let path):
            return "Refusing to write through symbolic link: \(path)."
        case .invalidTargetType(let path):
            return "Refusing to overwrite non-regular file at: \(path)."
        case .invalidExistingEncoding:
            return "Existing BODY.md is not valid UTF-8."
        }
    }
}

/// On-demand recall and atomic append over `~/.config/programa/BODY.md` (agent-owned living
/// operational memory). User-owned `SOUL.md` is strictly read-only and never modified.
enum MemoryRecallTool {
    static let defaultLimit = 6
    static let maximumLimit = 25
    static let maximumHeadingChars = 200
    static let maximumHeadingBytes = 512
    static let maximumNoteBytes = 4_096
    static let defaultMaxFileBytes = 32_768
    private static let snippetMaxChars = 420
    private static let identifierPunctuation = CharacterSet(charactersIn: "._-")
    private static let writeLock = NSLock()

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

    static let appendMCPTool = Tool(
        name: "memory_append",
        description: "Atomically append a dated operational note section to agent-owned ~/.config/programa/BODY.md (living memory). Creates parent directories if needed, compacts oldest sections past 32 KiB, rejects symlinks and oversized writes, and never modifies user-owned SOUL.md.",
        inputSchema: ProgramaToolSchema.object(properties: [
            "heading": [
                "type": "string",
                "minLength": 1,
                "maxLength": .int(maximumHeadingChars),
                "description": .string("Single-line heading for the operational note (max \(maximumHeadingChars) characters)."),
            ],
            "note": [
                "type": "string",
                "minLength": 1,
                "maxLength": .int(maximumNoteBytes),
                "description": .string("Operational note content to persist in BODY.md (max \(maximumNoteBytes) UTF-8 bytes)."),
            ],
            "timestamp": [
                "type": "string",
                "description": .string("Optional ISO-8601 timestamp string (defaults to current UTC time)."),
            ],
        ], required: ["heading", "note"])
    )

    static let appendDefinition = appendMCPTool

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

    /// MCP tool handler validating arguments and atomically appending a dated note to `BODY.md`.
    static func appendTool(_ arguments: [String: Value]) throws -> [String: Any] {
        guard case .some(.string(let heading)) = arguments["heading"] else {
            throw MCPError.invalidParams("heading must be a non-empty string.")
        }
        guard case .some(.string(let note)) = arguments["note"] else {
            throw MCPError.invalidParams("note must be a non-empty string.")
        }

        let timestamp: String?
        switch arguments["timestamp"] {
        case nil, .some(.null):
            timestamp = nil
        case .some(.string(let raw)):
            timestamp = raw
        default:
            throw MCPError.invalidParams("timestamp must be an ISO-8601 string.")
        }

        do {
            let result = try append(heading: heading, note: note, timestamp: timestamp)
            return [
                "ok": true,
                "path": result.path,
                "heading": result.heading,
                "timestamp": result.timestamp,
                "bytes": result.bytesWritten,
                "compacted": result.compacted,
            ]
        } catch let error as MemoryAppendError {
            switch error {
            case .emptyHeading, .emptyNote, .headingTooLong, .noteTooLarge, .invalidTimestamp:
                throw MCPError.invalidParams(error.localizedDescription)
            case .forbiddenTarget, .symlinkRejected, .invalidTargetType, .invalidExistingEncoding:
                throw error
            }
        }
    }

    /// Atomically appends a dated operational note section to `BODY.md` (creating parent dirs if needed,
    /// rejecting symlinks, empty fields, oversized writes, and any attempt to target `SOUL.md`).
    static func append(
        heading: String,
        note: String,
        timestamp: String? = nil,
        bodyURL: URL? = nil,
        maxFileBytes: Int = defaultMaxFileBytes
    ) throws -> MemoryAppendResult {
        let cleanedHeading = heading
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !cleanedHeading.isEmpty else {
            throw MemoryAppendError.emptyHeading
        }
        guard cleanedHeading.count <= maximumHeadingChars,
              cleanedHeading.utf8.count <= maximumHeadingBytes else {
            throw MemoryAppendError.headingTooLong(maxChars: maximumHeadingChars)
        }

        let cleanedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedNote.isEmpty else {
            throw MemoryAppendError.emptyNote
        }
        guard cleanedNote.utf8.count <= maximumNoteBytes else {
            throw MemoryAppendError.noteTooLarge(maxBytes: maximumNoteBytes)
        }

        let resolvedTimestamp = try normalizeTimestamp(timestamp)

        let url = (bodyURL ?? defaultBodyURL()).standardizedFileURL
        if url.lastPathComponent.lowercased() == "soul.md" {
            throw MemoryAppendError.forbiddenTarget(url.path)
        }

        let parentDirectory = url.deletingLastPathComponent()

        writeLock.lock()
        defer { writeLock.unlock() }

        try rejectSymlinkIfPresent(at: parentDirectory)
        try rejectSymlinkOrNonRegularFileIfPresent(at: url)

        try FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
        try rejectSymlinkIfPresent(at: parentDirectory)
        try rejectSymlinkOrNonRegularFileIfPresent(at: url)

        let lockURL = parentDirectory.appendingPathComponent(".BODY.md.lock")
        try rejectSymlinkOrNonRegularFileIfPresent(at: lockURL)
        let lockFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var lockSpec = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        while Darwin.fcntl(lockFD, F_SETLKW, &lockSpec) != 0 {
            if errno == EINTR { continue }
            let code = Int(errno)
            Darwin.close(lockFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: code)
        }
        defer {
            var unlockSpec = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_UNLCK), l_whence: Int16(SEEK_SET))
            _ = Darwin.fcntl(lockFD, F_SETLK, &unlockSpec)
            Darwin.close(lockFD)
        }

        try rejectSymlinkOrNonRegularFileIfPresent(at: url)

        let existing: String
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            if data.isEmpty {
                existing = ""
            } else {
                guard let decoded = String(data: data, encoding: .utf8) else {
                    throw MemoryAppendError.invalidExistingEncoding
                }
                existing = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else {
            existing = ""
        }

        let entry = "## \(cleanedHeading) (\(resolvedTimestamp))\n\n\(cleanedNote)"
        let combined = existing.isEmpty ? entry : "\(existing)\n\n\(entry)"
        let effectiveMaxBytes = max(1, maxFileBytes)
        let compacted = compactSections(combined, maxFileBytes: effectiveMaxBytes)
        let wasCompacted = compacted != combined

        let payload = Data((compacted + "\n").utf8)
        try payload.write(to: url, options: [.atomic])

        return MemoryAppendResult(
            path: url.path,
            heading: cleanedHeading,
            timestamp: resolvedTimestamp,
            bytesWritten: payload.count,
            compacted: wasCompacted
        )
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

    // MARK: - Append Validation, Safety & Compaction

    private static func normalizeTimestamp(_ raw: String?) throws -> String {
        let outputFormatter = ISO8601DateFormatter()
        outputFormatter.formatOptions = [.withInternetDateTime]
        outputFormatter.timeZone = TimeZone(secondsFromGMT: 0)

        guard let raw else {
            return outputFormatter.string(from: Date())
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MemoryAppendError.invalidTimestamp(raw)
        }

        let fractionalParser = ISO8601DateFormatter()
        fractionalParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractionalParser.date(from: trimmed) ?? outputFormatter.date(from: trimmed) {
            return outputFormatter.string(from: parsed)
        }
        throw MemoryAppendError.invalidTimestamp(trimmed)
    }

    private static func rejectSymlinkIfPresent(at url: URL) throws {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw MemoryAppendError.symlinkRejected(url.path)
        }
    }

    private static func rejectSymlinkOrNonRegularFileIfPresent(at url: URL) throws {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw MemoryAppendError.symlinkRejected(url.path)
        }
        if fileType != S_IFREG {
            throw MemoryAppendError.invalidTargetType(url.path)
        }
    }

    private static func compactSections(_ text: String, maxFileBytes: Int) -> String {
        let budget = max(1, maxFileBytes - 1)
        if text.utf8.count <= budget { return text }

        var sections = splitRawSections(text)
        if sections.count <= 1 {
            sections = text
                .components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        while sections.count > 1 && sections.joined(separator: "\n\n").utf8.count > budget {
            sections.removeFirst()
        }

        let joined = sections.joined(separator: "\n\n")
        if joined.utf8.count <= budget {
            return joined
        }
        return utf8Prefix(joined, maxBytes: budget).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        while end > utf8.startIndex && end.samePosition(in: text) == nil {
            end = utf8.index(before: end)
        }
        guard let stringEnd = end.samePosition(in: text) else { return "" }
        return String(text[..<stringEnd])
    }
}

/// Companion namespace for the `memory_append` MCP tool.
enum MemoryAppendTool {
    static let mcpTool = MemoryRecallTool.appendMCPTool
    static let definition = MemoryRecallTool.appendDefinition

    static func append(_ arguments: [String: Value]) throws -> [String: Any] {
        try MemoryRecallTool.appendTool(arguments)
    }
}
