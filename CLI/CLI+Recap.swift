import CryptoKit
import Darwin
import Foundation

extension ProgramaCLI {
    // MARK: - Recap Commands
    //
    // Recaps are versioned markdown artifacts stored under
    // `<repo-root>/.programa/recaps/<slug>/vN.md` with `<slug>/manifest.json`,
    // mirrored to `<repo-root>/.programa/recaps/<slug>.md` so `recap open` and
    // MarkdownPanel keep working seamlessly. Repo root is resolved via
    // `git rev-parse --show-toplevel` from the caller's cwd.

    func runRecapCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        let (workspaceOpt, argsAfterWorkspace) = parseOption(commandArgs, name: "--workspace")
        let (windowOpt, argsAfterWindow) = parseOption(argsAfterWorkspace, name: "--window")
        let (titleOpt, argsAfterTitle) = parseOption(argsAfterWindow, name: "--title")
        let (fileOpt, argsAfterFile) = parseOption(argsAfterTitle, name: "--file")
        let (summaryOpt, argsAfterSummary) = parseOption(argsAfterFile, name: "--summary")
        let (authorOpt, argsAfterAuthor) = parseOption(argsAfterSummary, name: "--author")
        let (openFlag, argsAfterOpen) = extractFlag(argsAfterAuthor, name: "--open")
        let (localJSONFlag, args) = extractFlag(argsAfterOpen, name: "--json")
        let emitJSON = jsonOutput || localJSONFlag

        guard let subcommand = args.first?.lowercased() else {
            throw CLIError(message: recapSubcommandUsage("recap") ?? "Usage: programa recap open|list|publish|versions|diff ...")
        }
        let rest = Array(args.dropFirst())

        switch subcommand {
        case "open":
            guard let rawSlug = rest.first, !rawSlug.isEmpty else {
                throw CLIError(message: "recap open requires <slug>. Usage: programa recap open <slug> [--workspace <id|ref|index>] [--window <id|ref|index>]")
            }
            if rest.count > 1 {
                throw CLIError(message: "recap open: unexpected argument '\(rest[1])'. Usage: programa recap open <slug>")
            }
            let slug = try RecapArtifactStore.validateSlug(rawSlug)
            let repoRoot = try recapRepoRoot()
            let recapsDir = try recapsDirectory(repoRoot: repoRoot)
            let latestPath = recapsDir.appendingPathComponent("\(slug).md")
            let targetPath: URL
            if (try? RecapArtifactStore.readRegularFileConfined(at: latestPath, inside: recapsDir)) != nil {
                targetPath = latestPath
            } else if let resolved = try? RecapArtifactStore.read(repoRoot: repoRoot, slug: slug, version: nil) {
                targetPath = resolved.fileURL
            } else {
                throw CLIError(message: "recap open: no recap found for '\(slug)' (looked at \(latestPath.path)). Run 'programa recap list' to see available recaps.")
            }

            let payload = try openRecapInMarkdownPanel(
                path: targetPath.path,
                workspaceOpt: workspaceOpt,
                windowOpt: windowOpt,
                client: client
            )
            if emitJSON {
                print(jsonString(formatIDs(payload, mode: idFormat)))
            } else {
                let surfaceText = formatHandle(payload, kind: "surface", idFormat: idFormat) ?? "unknown"
                let paneText = formatHandle(payload, kind: "pane", idFormat: idFormat) ?? "unknown"
                print("OK surface=\(surfaceText) pane=\(paneText) path=\(targetPath.path)")
            }

        case "list":
            guard rest.isEmpty else {
                throw CLIError(message: "recap list: unexpected argument '\(rest[0])'. Usage: programa recap list")
            }
            let repoRoot = try recapRepoRoot()
            let recapsDir = try recapsDirectory(repoRoot: repoRoot)
            let slugs = recapSlugs(in: recapsDir)
            if emitJSON {
                print(jsonString(["recaps": slugs]))
            } else if slugs.isEmpty {
                print("No recaps found in \(recapsDir.path)")
            } else {
                for slug in slugs {
                    print(slug)
                }
            }

        case "publish":
            guard let rawSlug = rest.first, !rawSlug.isEmpty else {
                throw CLIError(message: "recap publish requires <slug>. Usage: programa recap publish <slug> [--title <title>] [--file <path>] [--summary <text>] [--author <name>] [--open]")
            }
            if rest.count > 1 {
                throw CLIError(message: "recap publish: unexpected argument '\(rest[1])'")
            }
            let slug = try RecapArtifactStore.validateSlug(rawSlug)
            let content = try readRecapPublishContent(filePath: fileOpt)
            let repoRoot = try recapRepoRoot()

            let published = try RecapArtifactStore.publish(
                repoRoot: repoRoot,
                slug: slug,
                title: titleOpt,
                content: content,
                author: authorOpt,
                summary: summaryOpt
            )

            var openPayload: [String: Any]?
            if openFlag {
                openPayload = try openRecapInMarkdownPanel(
                    path: published.latestPath.path,
                    workspaceOpt: workspaceOpt,
                    windowOpt: windowOpt,
                    client: client
                )
            }

            if emitJSON {
                let iso = ISO8601DateFormatter()
                var dict: [String: Any] = [
                    "slug": published.manifest.slug,
                    "title": published.manifest.title,
                    "version": published.version.version,
                    "filename": published.version.filename,
                    "sha256": published.version.sha256,
                    "byteCount": published.version.byteCount,
                    "publishedAt": iso.string(from: published.version.publishedAt),
                    "path": published.latestPath.path,
                    "versionPath": published.versionPath.path,
                    "manifestPath": published.manifestPath.path,
                    "deduplicated": published.deduplicated,
                ]
                if let author = published.version.author { dict["author"] = author }
                if let summary = published.version.summary { dict["summary"] = summary }
                if let openPayload {
                    dict["open"] = formatIDs(openPayload, mode: idFormat)
                }
                print(jsonString(dict))
            } else {
                let dedupSuffix = published.deduplicated ? " (unchanged)" : ""
                var message = "OK slug=\(published.manifest.slug) version=v\(published.version.version)\(dedupSuffix) path=\(published.latestPath.path) version_path=\(published.versionPath.path)"
                if let openPayload {
                    let surfaceText = formatHandle(openPayload, kind: "surface", idFormat: idFormat) ?? "unknown"
                    let paneText = formatHandle(openPayload, kind: "pane", idFormat: idFormat) ?? "unknown"
                    message += " surface=\(surfaceText) pane=\(paneText)"
                }
                print(message)
            }

        case "versions":
            guard let rawSlug = rest.first, !rawSlug.isEmpty else {
                throw CLIError(message: "recap versions requires <slug>. Usage: programa recap versions <slug> [--json]")
            }
            if rest.count > 1 {
                throw CLIError(message: "recap versions: unexpected argument '\(rest[1])'")
            }
            let slug = try RecapArtifactStore.validateSlug(rawSlug)
            let repoRoot = try recapRepoRoot()
            let loaded = try RecapArtifactStore.read(repoRoot: repoRoot, slug: slug, version: nil)
            let manifest = loaded.manifest

            if emitJSON {
                print(try RecapArtifactStore.encodeJSON(manifest))
            } else {
                let iso = ISO8601DateFormatter()
                print("\(manifest.slug) — \(manifest.title) (latest: v\(manifest.latestVersion))")
                for ver in manifest.versions {
                    var parts: [String] = [
                        "v\(ver.version)",
                        iso.string(from: ver.publishedAt),
                        "\(ver.byteCount)B",
                    ]
                    if let author = ver.author, !author.isEmpty {
                        parts.append("@\(author)")
                    }
                    if let summary = ver.summary, !summary.isEmpty {
                        parts.append(summary)
                    }
                    print("  " + parts.joined(separator: "  "))
                }
            }

        case "diff":
            guard let rawSlug = rest.first, !rawSlug.isEmpty else {
                throw CLIError(message: "recap diff requires <slug>. Usage: programa recap diff <slug> [from_version] [to_version]")
            }
            if rest.count > 3 {
                throw CLIError(message: "recap diff: unexpected argument '\(rest[3])'")
            }
            let slug = try RecapArtifactStore.validateSlug(rawSlug)
            let fromVersion = try rest.count >= 2 ? parseRecapVersionArg(rest[1]) : nil
            let toVersion = try rest.count >= 3 ? parseRecapVersionArg(rest[2]) : nil

            let repoRoot = try recapRepoRoot()
            let diff = try RecapArtifactStore.diff(
                repoRoot: repoRoot,
                slug: slug,
                fromVersion: fromVersion,
                toVersion: toVersion
            )
            let unified = diff.unifiedDiffString()

            if emitJSON {
                struct RecapDiffJSON: Encodable {
                    let slug: String
                    let title: String
                    let fromVersion: Int
                    let toVersion: Int
                    let addedLines: Int
                    let removedLines: Int
                    let unifiedDiff: String
                    let lines: [RecapArtifactDiffLine]
                }
                let payload = RecapDiffJSON(
                    slug: diff.slug,
                    title: diff.title,
                    fromVersion: diff.fromVersion,
                    toVersion: diff.toVersion,
                    addedLines: diff.addedLines,
                    removedLines: diff.removedLines,
                    unifiedDiff: unified,
                    lines: diff.lines
                )
                print(try RecapArtifactStore.encodeJSON(payload))
            } else if unified.isEmpty {
                print("No differences between v\(diff.fromVersion) and v\(diff.toVersion).")
            } else {
                print(unified, terminator: "")
            }

        default:
            throw CLIError(message: "Unknown recap subcommand: \(subcommand). Usage: programa recap open|list|publish|versions|diff")
        }
    }

    private func openRecapInMarkdownPanel(
        path: String,
        workspaceOpt: String?,
        windowOpt: String?,
        client: SocketClient
    ) throws -> [String: Any] {
        var params: [String: Any] = ["path": path, "direction": "right"]
        let workspaceRaw = workspaceOpt ?? (windowOpt == nil ? ProcessInfo.processInfo.environment["PROGRAMA_WORKSPACE_ID"] : nil)
        if let workspaceRaw, let workspace = try normalizeWorkspaceHandle(workspaceRaw, client: client) {
            params["workspace_id"] = workspace
        }
        if let windowRaw = windowOpt, let window = try normalizeWindowHandle(windowRaw, client: client) {
            params["window_id"] = window
        }
        return try client.sendV2(method: V2MethodNames.markdownOpen, params: params)
    }

    private func readRecapPublishContent(filePath: String?) throws -> String {
        if let filePath {
            let expanded = (filePath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw CLIError(message: "recap publish: file not found at \(url.path)")
            }
            guard let data = try? Data(contentsOf: url),
                  let content = String(data: data, encoding: .utf8) else {
                throw CLIError(message: "recap publish: could not read UTF-8 text from \(url.path)")
            }
            return content
        }
        if isatty(STDIN_FILENO) != 0 {
            throw CLIError(message: "recap publish: pass --file <path> or pipe markdown on stdin")
        }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let content = String(data: data, encoding: .utf8) else {
            throw CLIError(message: "recap publish: stdin is not valid UTF-8")
        }
        return content
    }

    private func parseRecapVersionArg(_ raw: String) throws -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V")) ? String(trimmed.dropFirst()) : trimmed
        guard let value = Int(stripped), value >= 0 else {
            throw CLIError(message: "recap diff: invalid version '\(raw)' (expected a non-negative integer like 1 or v1)")
        }
        return value
    }

    /// Resolves `<repo-root>` via `git rev-parse --show-toplevel` from the caller's cwd.
    private func recapRepoRoot() throws -> URL {
        let cwd = FileManager.default.currentDirectoryPath
        guard let root = recapGitTopLevelDirectory(at: cwd) else {
            throw CLIError(message: "recap: '\(cwd)' is not inside a git repository")
        }
        return URL(fileURLWithPath: root)
    }

    /// Resolves `<repo-root>/.programa/recaps`, healing `.programa/.gitignore` if the directory exists.
    private func recapsDirectory(repoRoot: URL) throws -> URL {
        let programaDirectory = repoRoot.appendingPathComponent(".programa")
        ProgramaCLI.ensureDirectoryIsSelfIgnoring(programaDirectory)
        return programaDirectory.appendingPathComponent("recaps")
    }

    /// `.programa/` lives in the *user's own* repository, so it must not surface as untracked
    /// noise that a broad `git add -A` sweeps into their commit. A `.gitignore` of `*` placed inside
    /// the directory makes it self-ignoring for every user with no per-repo `.gitignore` entry
    /// and no per-machine global excludes. A recap genuinely worth keeping can still be
    /// committed deliberately with `git add -f`.
    ///
    /// Best effort by design for read commands (`recap open`/`list`); failing to write the ignore
    /// file (read-only checkout, permissions, a `.gitignore` the user wrote themselves) must
    /// never stop someone opening a recap they already have.
    static func ensureDirectoryIsSelfIgnoring(_ directory: URL) {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return }

        let ignoreFile = directory.appendingPathComponent(".gitignore")
        guard !fileManager.fileExists(atPath: ignoreFile.path) else { return }
        try? Data("*\n".utf8).write(to: ignoreFile)
    }

    private func recapGitTopLevelDirectory(at directory: String) -> String? {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", directory, "rev-parse", "--show-toplevel"]
        process.standardOutput = stdout
        process.standardError = Pipe()

        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func recapSlugs(in directory: URL) -> [String] {
        var dirStat = stat()
        guard lstat(directory.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            return []
        }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var slugs = Set<String>()
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true else { continue }
            if values?.isDirectory == true {
                let manifestFile = entry.appendingPathComponent("manifest.json")
                if (try? RecapArtifactStore.readRegularFileConfined(at: manifestFile, inside: directory)) != nil {
                    slugs.insert(entry.lastPathComponent)
                }
            } else if entry.pathExtension == "md" {
                if (try? RecapArtifactStore.readRegularFileConfined(at: entry, inside: directory)) != nil {
                    slugs.insert(entry.deletingPathExtension().lastPathComponent)
                }
            }
        }
        return slugs.sorted()
    }

    func recapSubcommandUsage(_ command: String) -> String? {
        switch command {
        case "recap":
            return """
            Usage: programa recap open <slug> [options]
                   programa recap list
                   programa recap publish <slug> [--title <title>] [--file <path>] [--summary <text>] [--author <name>] [--open]
                   programa recap versions <slug> [--json]
                   programa recap diff <slug> [from_version] [to_version] [--json]

            Manage versioned markdown recaps under <repo-root>/.programa/recaps/.
            Each published recap writes <slug>/vN.md and <slug>/manifest.json while
            mirroring the latest version to <slug>.md for 'recap open' and the
            markdown viewer panel. Repo root is resolved via 'git rev-parse --show-toplevel'.

            Options (recap open / publish --open):
              --workspace <id|ref>         Target workspace (default: $PROGRAMA_WORKSPACE_ID)
              --window <id|ref>            Target window

            Options (recap publish):
              --title <title>              Human-readable artifact title
              --file <path>                Read markdown content from a file (default: stdin)
              --summary <text>             Short summary of changes in this version
              --author <name>              Author or agent name
              --open                       Open the published recap in the markdown viewer panel

            Options (recap versions / diff / publish / list / open):
              --json                       Structured JSON output

            Examples:
              programa recap open demo --workspace workspace:2
              programa recap list
              programa recap publish demo --file ./summary.md --summary "Added benchmarks" --open
              cat recap.md | programa recap publish demo --title "Phase 4 Recap"
              programa recap versions demo --json
              programa recap diff demo 1 2
            """
        default:
            return nil
        }
    }
}

// MARK: - Self-Contained CLI Artifact Storage (matches Sources/UltronArtifactStore.swift)

private struct RecapArtifactVersion: Codable, Equatable {
    let version: Int
    let filename: String
    let sha256: String
    let byteCount: Int
    let author: String?
    let seatName: String?
    let summary: String?
    let publishedAt: Date
}

private struct RecapArtifactManifest: Codable, Equatable {
    let slug: String
    var title: String
    var latestVersion: Int
    var updatedAt: Date
    var versions: [RecapArtifactVersion]
}

private struct RecapArtifactDiffLine: Codable, Equatable {
    enum Kind: String, Codable, Equatable {
        case context
        case added
        case removed
    }

    let kind: Kind
    let oldLine: Int?
    let newLine: Int?
    let text: String
}

private struct RecapArtifactDiff {
    let slug: String
    let title: String
    let fromVersion: Int
    let toVersion: Int
    let addedLines: Int
    let removedLines: Int
    let lines: [RecapArtifactDiffLine]

    func unifiedDiffString(contextLines: Int = 3) -> String {
        let radius = max(0, contextLines)
        var changedIndices: [Int] = []
        for (index, line) in lines.enumerated() where line.kind != .context {
            changedIndices.append(index)
        }
        guard !changedIndices.isEmpty else { return "" }

        var ranges: [ClosedRange<Int>] = []
        for index in changedIndices {
            let lower = max(0, index - radius)
            let upper = min(lines.count - 1, index + radius)
            if let last = ranges.last, lower <= last.upperBound + 1 {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, upper)
            } else {
                ranges.append(lower...upper)
            }
        }

        let oldHeader = fromVersion == 0
            ? "--- /dev/null"
            : "--- a/.programa/recaps/\(slug)/v\(fromVersion).md"
        let newHeader = toVersion == 0
            ? "+++ /dev/null"
            : "+++ b/.programa/recaps/\(slug)/v\(toVersion).md"

        var output: [String] = [oldHeader, newHeader]
        for range in ranges {
            let slice = lines[range]
            var oldCount = 0
            var newCount = 0
            var firstOld: Int?
            var firstNew: Int?
            var rawLines: [String] = []

            for line in slice {
                switch line.kind {
                case .context:
                    oldCount += 1
                    newCount += 1
                    if firstOld == nil { firstOld = line.oldLine }
                    if firstNew == nil { firstNew = line.newLine }
                    rawLines.append(" " + line.text)
                case .removed:
                    oldCount += 1
                    if firstOld == nil { firstOld = line.oldLine }
                    rawLines.append("-" + line.text)
                case .added:
                    newCount += 1
                    if firstNew == nil { firstNew = line.newLine }
                    rawLines.append("+" + line.text)
                }
            }

            let oldStart = oldCount == 0 ? 0 : (firstOld ?? 1)
            let newStart = newCount == 0 ? 0 : (firstNew ?? 1)
            output.append("@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@")
            output.append(contentsOf: rawLines)
        }

        return output.joined(separator: "\n") + "\n"
    }
}

private enum RecapArtifactStore {
    struct PublishResult {
        let manifest: RecapArtifactManifest
        let version: RecapArtifactVersion
        let latestPath: URL
        let versionPath: URL
        let manifestPath: URL
        let deduplicated: Bool
    }

    static func validateSlug(_ raw: String) throws -> String {
        guard !raw.isEmpty, raw.utf8.count <= 128,
              raw != ".", raw != "..", !raw.contains(".."), !raw.hasPrefix(".") else {
            throw CLIError(message: "recap: invalid slug '\(raw)' (must match [a-zA-Z0-9._-] without path traversal)")
        }
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let valid = (v >= 0x61 && v <= 0x7A)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x30 && v <= 0x39)
                || v == 0x2E || v == 0x5F || v == 0x2D
            guard valid else {
                throw CLIError(message: "recap: invalid slug '\(raw)' (must match [a-zA-Z0-9._-] without path traversal)")
            }
        }
        return raw
    }

    static func publish(
        repoRoot: URL,
        slug rawSlug: String,
        title: String?,
        content: String,
        author: String?,
        summary: String?,
        now: Date = Date()
    ) throws -> PublishResult {
        let slug = try validateSlug(rawSlug)
        let fm = FileManager.default
        let timestamp = wholeSecondDate(now)

        let programaDir = repoRoot.appendingPathComponent(".programa", isDirectory: true)
        let recapsDir = programaDir.appendingPathComponent("recaps", isDirectory: true)
        let artifactDir = recapsDir.appendingPathComponent(slug, isDirectory: true)
        if try verifyConfinedDirectoryIfPresent(programaDir) {
            if try verifyConfinedDirectoryIfPresent(recapsDir) {
                _ = try verifyConfinedDirectoryIfPresent(artifactDir)
            }
        }
        try fm.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        guard try verifyConfinedDirectoryIfPresent(programaDir),
              try verifyConfinedDirectoryIfPresent(recapsDir),
              try verifyConfinedDirectoryIfPresent(artifactDir) else {
            throw CLIError(message: "recap publish: unsafe or non-directory path at '\(artifactDir.path)'")
        }
        try ensureGitIgnore(in: programaDir)

        return try withPublishLock(in: artifactDir) {
            let manifestFile = artifactDir.appendingPathComponent("manifest.json")
            let latestFile = recapsDir.appendingPathComponent("\(slug).md")

            let contentData = Data(content.utf8)
            let contentHash = sha256Hex(of: content)
            let cleanedTitle = normalizedOptional(title)
            let cleanedAuthor = normalizedOptional(author)
            let cleanedSummary = normalizedOptional(summary)

            var manifestStat = stat()
            if lstat(manifestFile.path, &manifestStat) == 0 {
                var manifest = try decodeManifest(at: manifestFile, inside: recapsDir)
                if let latest = manifest.versions.first(where: { $0.version == manifest.latestVersion }) ?? manifest.versions.last,
                   latest.sha256 == contentHash {
                    try repairMirrorIfNeeded(
                        at: latestFile,
                        expectedData: contentData,
                        expectedHash: contentHash,
                        inside: recapsDir
                    )
                    return PublishResult(
                        manifest: manifest,
                        version: latest,
                        latestPath: latestFile,
                        versionPath: artifactDir.appendingPathComponent("v\(latest.version).md"),
                        manifestPath: manifestFile,
                        deduplicated: true
                    )
                }

                let nextNumber = max(manifest.latestVersion, manifest.versions.map(\.version).max() ?? 0) + 1
                let filename = "v\(nextNumber).md"
                let versionPath = artifactDir.appendingPathComponent(filename)
                let nextVersion = RecapArtifactVersion(
                    version: nextNumber,
                    filename: filename,
                    sha256: contentHash,
                    byteCount: contentData.count,
                    author: cleanedAuthor,
                    seatName: nil,
                    summary: cleanedSummary,
                    publishedAt: timestamp
                )
                try safeAtomicWrite(contentData, to: versionPath)
                manifest.versions.append(nextVersion)
                manifest.latestVersion = nextNumber
                manifest.updatedAt = timestamp
                if let cleanedTitle { manifest.title = cleanedTitle }
                try writeManifest(manifest, to: manifestFile)
                try safeAtomicWrite(contentData, to: latestFile)
                return PublishResult(
                    manifest: manifest,
                    version: nextVersion,
                    latestPath: latestFile,
                    versionPath: versionPath,
                    manifestPath: manifestFile,
                    deduplicated: false
                )
            }

            var legacyStat = stat()
            if lstat(latestFile.path, &legacyStat) == 0 {
                let legacyContent = try readRegularFileConfined(at: latestFile, inside: recapsDir)
                let legacyData = Data(legacyContent.utf8)
                let legacyHash = sha256Hex(of: legacyContent)
                let legacyDate = wholeSecondDate(fileModificationDate(at: latestFile) ?? timestamp)
                if legacyHash != contentHash {
                    let v1 = RecapArtifactVersion(
                        version: 1,
                        filename: "v1.md",
                        sha256: legacyHash,
                        byteCount: legacyData.count,
                        author: nil,
                        seatName: nil,
                        summary: "Imported legacy recap",
                        publishedAt: legacyDate
                    )
                    let v2 = RecapArtifactVersion(
                        version: 2,
                        filename: "v2.md",
                        sha256: contentHash,
                        byteCount: contentData.count,
                        author: cleanedAuthor,
                        seatName: nil,
                        summary: cleanedSummary,
                        publishedAt: timestamp
                    )
                    let v2Path = artifactDir.appendingPathComponent("v2.md")
                    try safeAtomicWrite(legacyData, to: artifactDir.appendingPathComponent("v1.md"))
                    try safeAtomicWrite(contentData, to: v2Path)
                    let resolvedTitle = cleanedTitle
                        ?? firstMarkdownHeading(in: content)
                        ?? firstMarkdownHeading(in: legacyContent)
                        ?? slug
                    let manifest = RecapArtifactManifest(
                        slug: slug,
                        title: resolvedTitle,
                        latestVersion: 2,
                        updatedAt: timestamp,
                        versions: [v1, v2]
                    )
                    try writeManifest(manifest, to: manifestFile)
                    try safeAtomicWrite(contentData, to: latestFile)
                    return PublishResult(
                        manifest: manifest,
                        version: v2,
                        latestPath: latestFile,
                        versionPath: v2Path,
                        manifestPath: manifestFile,
                        deduplicated: false
                    )
                }

                let v1Path = artifactDir.appendingPathComponent("v1.md")
                let v1 = RecapArtifactVersion(
                    version: 1,
                    filename: "v1.md",
                    sha256: contentHash,
                    byteCount: contentData.count,
                    author: cleanedAuthor,
                    seatName: nil,
                    summary: cleanedSummary,
                    publishedAt: timestamp
                )
                try safeAtomicWrite(contentData, to: v1Path)
                let resolvedTitle = cleanedTitle ?? firstMarkdownHeading(in: content) ?? slug
                let manifest = RecapArtifactManifest(
                    slug: slug,
                    title: resolvedTitle,
                    latestVersion: 1,
                    updatedAt: timestamp,
                    versions: [v1]
                )
                try writeManifest(manifest, to: manifestFile)
                return PublishResult(
                    manifest: manifest,
                    version: v1,
                    latestPath: latestFile,
                    versionPath: v1Path,
                    manifestPath: manifestFile,
                    deduplicated: true
                )
            }

            let v1Path = artifactDir.appendingPathComponent("v1.md")
            let v1 = RecapArtifactVersion(
                version: 1,
                filename: "v1.md",
                sha256: contentHash,
                byteCount: contentData.count,
                author: cleanedAuthor,
                seatName: nil,
                summary: cleanedSummary,
                publishedAt: timestamp
            )
            try safeAtomicWrite(contentData, to: v1Path)
            let resolvedTitle = cleanedTitle ?? firstMarkdownHeading(in: content) ?? slug
            let manifest = RecapArtifactManifest(
                slug: slug,
                title: resolvedTitle,
                latestVersion: 1,
                updatedAt: timestamp,
                versions: [v1]
            )
            try writeManifest(manifest, to: manifestFile)
            try safeAtomicWrite(contentData, to: latestFile)
            return PublishResult(
                manifest: manifest,
                version: v1,
                latestPath: latestFile,
                versionPath: v1Path,
                manifestPath: manifestFile,
                deduplicated: false
            )
        }
    }

    static func read(
        repoRoot: URL,
        slug rawSlug: String,
        version: Int?
    ) throws -> (manifest: RecapArtifactManifest, version: RecapArtifactVersion, content: String, fileURL: URL) {
        let slug = try validateSlug(rawSlug)
        let programaDir = repoRoot.appendingPathComponent(".programa", isDirectory: true)
        let recapsDir = programaDir.appendingPathComponent("recaps", isDirectory: true)
        guard try verifyConfinedDirectoryIfPresent(programaDir),
              try verifyConfinedDirectoryIfPresent(recapsDir) else {
            let legacyFile = recapsDir.appendingPathComponent("\(slug).md")
            throw CLIError(message: "recap: no recap found for '\(slug)' (looked at \(legacyFile.path)). Run 'programa recap list' to see available recaps.")
        }

        let artifactDir = recapsDir.appendingPathComponent(slug, isDirectory: true)
        let manifestFile = artifactDir.appendingPathComponent("manifest.json")

        var artifactStat = stat()
        if lstat(artifactDir.path, &artifactStat) == 0 {
            guard (artifactStat.st_mode & S_IFMT) == S_IFDIR else {
                throw CLIError(message: "recap: unsafe artifact directory '\(artifactDir.path)'")
            }
            var manifestStat = stat()
            if lstat(manifestFile.path, &manifestStat) == 0 {
                let manifest = try decodeManifest(at: manifestFile, inside: recapsDir)
                let targetVersion = version ?? manifest.latestVersion
                guard targetVersion >= 1 else {
                    throw CLIError(message: "recap: invalid version v\(targetVersion) for '\(slug)'")
                }
                guard let entry = manifest.versions.first(where: { $0.version == targetVersion }) else {
                    throw CLIError(message: "recap: no version v\(targetVersion) found for '\(slug)'")
                }
                let expectedFilename = "v\(targetVersion).md"
                guard entry.filename == expectedFilename else {
                    throw CLIError(message: "recap: manifest entry filename mismatch for '\(slug)' v\(targetVersion)")
                }
                let fileURL = artifactDir.appendingPathComponent(expectedFilename)
                var fileStat = stat()
                if lstat(fileURL.path, &fileStat) != 0, errno == ENOENT {
                    throw CLIError(message: "recap: no version v\(targetVersion) found for '\(slug)'")
                }
                let content = try readRegularFileConfined(at: fileURL, inside: recapsDir)
                return (manifest, entry, content, fileURL)
            }
        }

        let legacyFile = recapsDir.appendingPathComponent("\(slug).md")
        var legacyStat = stat()
        if lstat(legacyFile.path, &legacyStat) != 0 {
            if errno == ENOENT {
                throw CLIError(message: "recap: no recap found for '\(slug)' (looked at \(legacyFile.path)). Run 'programa recap list' to see available recaps.")
            }
            throw CLIError(message: "recap: could not read '\(legacyFile.path)'")
        }
        if let version, version != 1 {
            throw CLIError(message: "recap: no version v\(version) found for '\(slug)'")
        }
        let content = try readRegularFileConfined(at: legacyFile, inside: recapsDir)
        let data = Data(content.utf8)
        let modDate = wholeSecondDate(fileModificationDate(at: legacyFile) ?? Date(timeIntervalSince1970: 0))
        let v1 = RecapArtifactVersion(
            version: 1,
            filename: "\(slug).md",
            sha256: sha256Hex(of: content),
            byteCount: data.count,
            author: nil,
            seatName: nil,
            summary: nil,
            publishedAt: modDate
        )
        let manifest = RecapArtifactManifest(
            slug: slug,
            title: firstMarkdownHeading(in: content) ?? slug,
            latestVersion: 1,
            updatedAt: modDate,
            versions: [v1]
        )
        return (manifest, v1, content, legacyFile)
    }

    static func diff(
        repoRoot: URL,
        slug rawSlug: String,
        fromVersion: Int?,
        toVersion: Int?
    ) throws -> RecapArtifactDiff {
        let slug = try validateSlug(rawSlug)
        let latest = try read(repoRoot: repoRoot, slug: slug, version: nil)
        let manifest = latest.manifest

        guard manifest.latestVersion >= 1 else {
            throw CLIError(message: "recap diff: invalid latest version v\(manifest.latestVersion) for '\(slug)'")
        }

        let resolvedTo = toVersion ?? manifest.latestVersion
        guard resolvedTo >= 1, resolvedTo <= manifest.latestVersion else {
            throw CLIError(message: "recap diff: invalid target version v\(resolvedTo) for '\(slug)' (expected 1...\(manifest.latestVersion))")
        }

        let resolvedFrom = fromVersion ?? (resolvedTo - 1)
        guard resolvedFrom >= 0, resolvedFrom <= manifest.latestVersion else {
            throw CLIError(message: "recap diff: invalid source version v\(resolvedFrom) for '\(slug)' (expected 0...\(manifest.latestVersion))")
        }

        let oldContent = resolvedFrom == 0 ? "" : try read(repoRoot: repoRoot, slug: slug, version: resolvedFrom).content
        let newContent = try read(repoRoot: repoRoot, slug: slug, version: resolvedTo).content

        let diffLines = computeDiffLines(oldLines: splitLines(oldContent), newLines: splitLines(newContent))
        var added = 0
        var removed = 0
        for line in diffLines {
            switch line.kind {
            case .added: added += 1
            case .removed: removed += 1
            case .context: break
            }
        }
        return RecapArtifactDiff(
            slug: slug,
            title: manifest.title,
            fromVersion: resolvedFrom,
            toVersion: resolvedTo,
            addedLines: added,
            removedLines: removed,
            lines: diffLines
        )
    }

    static func readRegularFileConfined(
        at url: URL,
        inside rootDir: URL,
        maxBytes: Int = 2 * 1024 * 1024
    ) throws -> String {
        guard maxBytes >= 0 else {
            throw CLIError(message: "recap: could not read '\(url.path)'")
        }
        let rootURL = rootDir.standardizedFileURL
        let targetURL = url.standardizedFileURL
        let rootPath = rootURL.path
        let targetPath = targetURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard targetPath.hasPrefix(rootPrefix) else {
            throw CLIError(message: "recap: path '\(url.path)' escapes '\(rootDir.path)'")
        }

        let relativePath = String(targetPath.dropFirst(rootPrefix.count))
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw CLIError(message: "recap: invalid relative path '\(url.path)'")
        }

        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw CLIError(message: "recap: unsafe root directory '\(rootDir.path)'")
        }

        var dirFD = Darwin.open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw CLIError(message: "recap: could not open '\(rootDir.path)'")
        }

        for component in components.dropLast() {
            let nextFD = Darwin.openat(dirFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(dirFD)
            guard nextFD >= 0 else {
                throw CLIError(message: "recap: refusing to traverse unsafe path '\(url.path)'")
            }
            dirFD = nextFD
        }

        let fileName = components[components.count - 1]
        let fileFD = Darwin.openat(dirFD, fileName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        Darwin.close(dirFD)
        guard fileFD >= 0 else {
            throw CLIError(message: "recap: could not open regular file '\(url.path)'")
        }
        defer { Darwin.close(fileFD) }

        var fileStat = stat()
        guard fstat(fileFD, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_size >= 0,
              fileStat.st_size <= off_t(maxBytes) else {
            throw CLIError(message: "recap: refusing to read non-regular or oversized file '\(url.path)'")
        }

        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalTarget = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard canonicalTarget.hasPrefix(canonicalPrefix) else {
            throw CLIError(message: "recap: path '\(url.path)' escapes '\(rootDir.path)'")
        }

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
                throw CLIError(message: "recap: failed reading '\(url.path)'")
            }
            if bytesRead == 0 { break }
            if data.count + bytesRead > maxBytes {
                throw CLIError(message: "recap: file '\(url.path)' exceeds \(maxBytes) byte limit")
            }
            data.append(buffer, count: bytesRead)
        }

        guard let content = String(data: data, encoding: .utf8) else {
            throw CLIError(message: "recap: '\(url.path)' is not valid UTF-8")
        }
        return content
    }

    private static func verifyConfinedDirectoryIfPresent(_ url: URL) throws -> Bool {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return false }
            throw CLIError(message: "recap: could not inspect '\(url.path)'")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw CLIError(message: "recap: unsafe non-directory or symlink at '\(url.path)'")
        }
        return true
    }

    private static func withPublishLock<T>(in artifactDir: URL, _ body: () throws -> T) throws -> T {
        let lockURL = artifactDir.appendingPathComponent(".publish.lock")
        let lockFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw CLIError(message: "recap publish: could not open lock file '\(lockURL.path)'")
        }
        defer { Darwin.close(lockFD) }
        while flock(lockFD, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw CLIError(message: "recap publish: could not acquire lock '\(lockURL.path)'")
        }
        defer { _ = flock(lockFD, LOCK_UN) }
        return try body()
    }

    private static func safeAtomicWrite(_ data: Data, to url: URL) throws {
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            _ = Darwin.unlink(url.path)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func repairMirrorIfNeeded(
        at latestFile: URL,
        expectedData: Data,
        expectedHash: String,
        inside recapsDir: URL
    ) throws {
        let existing = try? readRegularFileConfined(at: latestFile, inside: recapsDir)
        if existing.map(sha256Hex(of:)) != expectedHash {
            try safeAtomicWrite(expectedData, to: latestFile)
        }
    }

    static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try makeEncoder().encode(value)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func decodeManifest(at url: URL, inside recapsDir: URL) throws -> RecapArtifactManifest {
        let text = try readRegularFileConfined(at: url, inside: recapsDir)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(RecapArtifactManifest.self, from: Data(text.utf8))
        guard manifest.latestVersion >= 1, !manifest.versions.isEmpty else {
            throw CLIError(message: "recap: invalid manifest at '\(url.path)'")
        }
        for entry in manifest.versions {
            guard entry.version >= 1, entry.filename == "v\(entry.version).md" else {
                throw CLIError(message: "recap: invalid manifest version entry in '\(url.path)'")
            }
        }
        return manifest
    }

    private static func writeManifest(_ manifest: RecapArtifactManifest, to url: URL) throws {
        let data = try makeEncoder().encode(manifest)
        try safeAtomicWrite(data, to: url)
    }

    private static func ensureGitIgnore(in programaDir: URL) throws {
        let ignoreURL = programaDir.appendingPathComponent(".gitignore")
        let fm = FileManager.default
        if !fm.fileExists(atPath: ignoreURL.path) {
            try safeAtomicWrite(Data("*\n".utf8), to: ignoreURL)
            return
        }
        guard let existing = try? readRegularFileConfined(at: ignoreURL, inside: programaDir) else { return }
        let lines = existing.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !lines.contains("*") {
            let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
            try safeAtomicWrite(Data((existing + separator + "*\n").utf8), to: ignoreURL)
        }
    }

    private static func sha256Hex(of content: String) -> String {
        SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        if normalized.hasSuffix("\n") { normalized.removeLast() }
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func computeDiffLines(oldLines: [String], newLines: [String]) -> [RecapArtifactDiffLine] {
        let oldCount = oldLines.count
        let newCount = newLines.count
        var prefix = 0
        while prefix < oldCount, prefix < newCount, oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (oldCount - prefix),
              suffix < (newCount - prefix),
              oldLines[oldCount - 1 - suffix] == newLines[newCount - 1 - suffix] {
            suffix += 1
        }

        var result: [RecapArtifactDiffLine] = []
        for i in 0..<prefix {
            result.append(RecapArtifactDiffLine(kind: .context, oldLine: i + 1, newLine: i + 1, text: oldLines[i]))
        }

        let oldMid = Array(oldLines[prefix..<(oldCount - suffix)])
        let newMid = Array(newLines[prefix..<(newCount - suffix)])
        let n = oldMid.count
        let m = newMid.count

        if n == 0 {
            for (offset, text) in newMid.enumerated() {
                result.append(RecapArtifactDiffLine(kind: .added, oldLine: nil, newLine: prefix + offset + 1, text: text))
            }
        } else if m == 0 {
            for (offset, text) in oldMid.enumerated() {
                result.append(RecapArtifactDiffLine(kind: .removed, oldLine: prefix + offset + 1, newLine: nil, text: text))
            }
        } else if n * m <= 250_000 {
            let rowWidth = m + 1
            var table = [Int](repeating: 0, count: (n + 1) * rowWidth)
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if oldMid[i] == newMid[j] {
                        table[i * rowWidth + j] = table[(i + 1) * rowWidth + (j + 1)] + 1
                    } else {
                        table[i * rowWidth + j] = max(table[(i + 1) * rowWidth + j], table[i * rowWidth + (j + 1)])
                    }
                }
            }
            var i = 0
            var j = 0
            while i < n, j < m {
                if oldMid[i] == newMid[j] {
                    result.append(RecapArtifactDiffLine(kind: .context, oldLine: prefix + i + 1, newLine: prefix + j + 1, text: oldMid[i]))
                    i += 1
                    j += 1
                } else if table[(i + 1) * rowWidth + j] >= table[i * rowWidth + (j + 1)] {
                    result.append(RecapArtifactDiffLine(kind: .removed, oldLine: prefix + i + 1, newLine: nil, text: oldMid[i]))
                    i += 1
                } else {
                    result.append(RecapArtifactDiffLine(kind: .added, oldLine: nil, newLine: prefix + j + 1, text: newMid[j]))
                    j += 1
                }
            }
            while i < n {
                result.append(RecapArtifactDiffLine(kind: .removed, oldLine: prefix + i + 1, newLine: nil, text: oldMid[i]))
                i += 1
            }
            while j < m {
                result.append(RecapArtifactDiffLine(kind: .added, oldLine: nil, newLine: prefix + j + 1, text: newMid[j]))
                j += 1
            }
        } else {
            for (offset, text) in oldMid.enumerated() {
                result.append(RecapArtifactDiffLine(kind: .removed, oldLine: prefix + offset + 1, newLine: nil, text: text))
            }
            for (offset, text) in newMid.enumerated() {
                result.append(RecapArtifactDiffLine(kind: .added, oldLine: nil, newLine: prefix + offset + 1, text: text))
            }
        }

        let oldSuffixStart = oldCount - suffix
        let newSuffixStart = newCount - suffix
        for s in 0..<suffix {
            result.append(RecapArtifactDiffLine(
                kind: .context,
                oldLine: oldSuffixStart + s + 1,
                newLine: newSuffixStart + s + 1,
                text: oldLines[oldSuffixStart + s]
            ))
        }
        return result
    }

    private static func firstMarkdownHeading(in content: String) -> String? {
        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#") {
                let title = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { return title }
            }
        }
        return nil
    }

    private static func normalizedOptional(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func fileModificationDate(at url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func wholeSecondDate(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }
}
