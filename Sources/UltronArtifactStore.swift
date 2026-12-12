import CryptoKit
import Darwin
import Foundation

/// One published version of a recap/artifact stored under `.programa/recaps/<slug>/vN.md`.
nonisolated struct UltronArtifactVersion: Codable, Equatable, Sendable {
    let version: Int
    let filename: String
    let sha256: String
    let byteCount: Int
    let author: String?
    let seatName: String?
    let summary: String?
    let publishedAt: Date
}

/// Version manifest stored at `.programa/recaps/<slug>/manifest.json`.
nonisolated struct UltronArtifactManifest: Codable, Equatable, Sendable {
    let slug: String
    var title: String
    var latestVersion: Int
    var updatedAt: Date
    var versions: [UltronArtifactVersion]
}

/// One line in a unified diff between two versions of a published artifact.
nonisolated struct UltronArtifactDiffLine: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case context
        case added
        case removed
    }

    let kind: Kind
    let oldLine: Int?
    let newLine: Int?
    let text: String
}

/// Structured line diff between two versions of a published artifact.
nonisolated struct UltronArtifactDiff: Codable, Equatable, Sendable {
    let slug: String
    let title: String
    let fromVersion: Int
    let toVersion: Int
    let addedLines: Int
    let removedLines: Int
    let lines: [UltronArtifactDiffLine]

    /// Renders a standard unified diff with surrounding context lines.
    func unifiedDiffString(contextLines: Int = 3) -> String {
        let hunks = buildHunks(contextLines: contextLines)
        guard !hunks.isEmpty else { return "" }

        let oldHeader = fromVersion == 0
            ? "--- /dev/null"
            : "--- a/.programa/recaps/\(slug)/v\(fromVersion).md"
        let newHeader = toVersion == 0
            ? "+++ /dev/null"
            : "+++ b/.programa/recaps/\(slug)/v\(toVersion).md"

        var output: [String] = [oldHeader, newHeader]
        for hunk in hunks {
            output.append(hunk.header)
            output.append(contentsOf: hunk.rawLines)
        }
        return output.joined(separator: "\n") + "\n"
    }

    /// Converts this artifact diff into the capped `GlobalChatDiff` model rendered by iOS
    /// `GlobalChatDiffView` and Android `DiffScreen`.
    func toGlobalChatDiff(workspaceID: UUID, surfaceID: UUID) -> GlobalChatDiff {
        guard addedLines > 0 || removedLines > 0 else {
            return GlobalChatDiff(
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                files: [],
                omittedFiles: 0,
                note: nil
            )
        }

        let maxLineBytes = 300
        let maxFileBytes = 16 * 1024
        let builtHunks = buildHunks(contextLines: 3)

        var chatHunks: [GlobalChatDiff.Hunk] = []
        var usedBytes = 0
        var skip: GlobalChatDiff.Skip?

        for hunk in builtHunks {
            guard skip == nil else { break }
            var renderedLines: [String] = []
            for rawLine in hunk.rawLines {
                let prefix = String(rawLine.prefix(1))
                let body = Self.sanitizedLineText(String(rawLine.dropFirst()), maxUTF8Bytes: maxLineBytes)
                let line = prefix + body
                if usedBytes + line.utf8.count > maxFileBytes {
                    skip = .truncated
                    break
                }
                usedBytes += line.utf8.count
                renderedLines.append(line)
            }
            if !renderedLines.isEmpty {
                chatHunks.append(GlobalChatDiff.Hunk(header: hunk.header, lines: renderedLines))
            }
        }

        let status: GlobalChatDiff.Status
        if fromVersion == 0 {
            status = .added
        } else if toVersion == 0 {
            status = .deleted
        } else {
            status = .modified
        }

        let path = ".programa/recaps/\(slug)/v\(toVersion).md"
        let oldPath = fromVersion > 0 ? ".programa/recaps/\(slug)/v\(fromVersion).md" : nil

        let file = GlobalChatDiff.File(
            path: path,
            oldPath: oldPath,
            status: status,
            additions: addedLines,
            deletions: removedLines,
            hunks: chatHunks,
            skip: skip,
            revision: revisionDigest()
        )

        return GlobalChatDiff(
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            files: [file],
            omittedFiles: 0,
            note: nil
        )
    }

    private struct BuiltHunk {
        let header: String
        let rawLines: [String]
    }

    private func buildHunks(contextLines: Int) -> [BuiltHunk] {
        let radius = max(0, contextLines)
        var changedIndices: [Int] = []
        changedIndices.reserveCapacity(lines.count)
        for (index, line) in lines.enumerated() where line.kind != .context {
            changedIndices.append(index)
        }
        guard !changedIndices.isEmpty else { return [] }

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

        return ranges.map { range in
            let slice = lines[range]
            var oldCount = 0
            var newCount = 0
            var firstOld: Int?
            var firstNew: Int?
            var rawLines: [String] = []
            rawLines.reserveCapacity(slice.count)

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
            let header = "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@"
            return BuiltHunk(header: header, rawLines: rawLines)
        }
    }

    private func revisionDigest() -> String {
        var hasher = SHA256()
        func add(_ text: String) {
            hasher.update(data: Data(text.utf8))
            hasher.update(data: Data([0]))
        }
        add(slug)
        add("\(fromVersion)")
        add("\(toVersion)")
        for line in lines {
            add(line.kind.rawValue)
            add(line.text)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sanitizedLineText(_ text: String, maxUTF8Bytes: Int) -> String {
        let cleaned = String(text.unicodeScalars.filter { scalar in
            scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar)
        })
        guard cleaned.utf8.count > maxUTF8Bytes else { return cleaned }
        var result = ""
        var count = 0
        for character in cleaned {
            let charBytes = String(character).utf8.count
            if count + charBytes > maxUTF8Bytes { break }
            result.append(character)
            count += charBytes
        }
        return result
    }
}

nonisolated enum UltronArtifactStoreError: Error, Equatable, Sendable, LocalizedError {
    case invalidSlug(String)
    case notFound(slug: String, version: Int?)
    case invalidVersionRange(from: Int, to: Int)
    case unreadableContent(path: String)

    var errorDescription: String? {
        switch self {
        case .invalidSlug(let slug):
            return "Invalid artifact slug '\(slug)': must match [a-zA-Z0-9._-] without path traversal"
        case .notFound(let slug, let version):
            if let version {
                return "Artifact '\(slug)' version v\(version) not found"
            }
            return "Artifact '\(slug)' not found"
        case .invalidVersionRange(let from, let to):
            return "Invalid version range: v\(from) to v\(to)"
        case .unreadableContent(let path):
            return "Could not read UTF-8 content at \(path)"
        }
    }
}

/// Manages versioned markdown artifacts under `<repoRoot>/.programa/recaps/<slug>/vN.md`,
/// maintaining `<slug>/manifest.json`, `<slug>.md` (latest mirror for `programa recap open`),
/// and `.programa/.gitignore`.
nonisolated enum UltronArtifactStore {
    static let maxSlugLength = 128
    private static let maxFileBytes = 2 * 1024 * 1024

    /// Validates a slug strictly against `[a-zA-Z0-9._-]`, rejecting path traversal (`..`, `/`, `\`)
    /// and hidden dotfile prefixes.
    @discardableResult
    static func validateSlug(_ raw: String) throws -> String {
        guard !raw.isEmpty, raw.utf8.count <= maxSlugLength else {
            throw UltronArtifactStoreError.invalidSlug(raw)
        }
        guard raw != ".", raw != "..", !raw.contains(".."), !raw.hasPrefix(".") else {
            throw UltronArtifactStoreError.invalidSlug(raw)
        }
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            let isLower = value >= 0x61 && value <= 0x7A
            let isUpper = value >= 0x41 && value <= 0x5A
            let isDigit = value >= 0x30 && value <= 0x39
            let isAllowedPunct = value == 0x2E || value == 0x5F || value == 0x2D // . _ -
            guard isLower || isUpper || isDigit || isAllowedPunct else {
                throw UltronArtifactStoreError.invalidSlug(raw)
            }
        }
        return raw
    }

    static func programaDirectory(repoRoot: URL) -> URL {
        repoRoot.appendingPathComponent(".programa", isDirectory: true)
    }

    static func recapsDirectory(repoRoot: URL) -> URL {
        programaDirectory(repoRoot: repoRoot).appendingPathComponent("recaps", isDirectory: true)
    }

    static func artifactDirectory(repoRoot: URL, slug: String) -> URL {
        recapsDirectory(repoRoot: repoRoot).appendingPathComponent(slug, isDirectory: true)
    }

    static func manifestURL(repoRoot: URL, slug: String) -> URL {
        artifactDirectory(repoRoot: repoRoot, slug: slug).appendingPathComponent("manifest.json")
    }

    static func latestRecapURL(repoRoot: URL, slug: String) -> URL {
        recapsDirectory(repoRoot: repoRoot).appendingPathComponent("\(slug).md")
    }

    static func versionURL(repoRoot: URL, slug: String, version: Int) -> URL {
        artifactDirectory(repoRoot: repoRoot, slug: slug).appendingPathComponent("v\(version).md")
    }

    static func sha256Hex(of content: String) -> String {
        let digest = SHA256.hash(data: Data(content.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Publishes markdown `content` under `<repoRoot>/.programa/recaps/<slug>/vN.md`,
    /// updates `manifest.json` atomically, mirrors the latest content to `<slug>.md`,
    /// and ensures `<repoRoot>/.programa/.gitignore` contains `*`.
    ///
    /// - If a legacy unversioned `<slug>.md` exists before `manifest.json` and differs from
    ///   `content`, snapshots the legacy file as `v1.md` and writes the new content as `v2.md`.
    /// - If the latest version's SHA-256 matches `content` and `allowDuplicate == false`,
    ///   returns the latest version idempotently without minting a duplicate version.
    @discardableResult
    static func publish(
        repoRoot: URL,
        slug rawSlug: String,
        title: String? = nil,
        content: String,
        author: String? = nil,
        seatName: String? = nil,
        summary: String? = nil,
        allowDuplicate: Bool = false,
        now: Date = Date()
    ) throws -> UltronArtifactVersion {
        let slug = try validateSlug(rawSlug)
        let fm = FileManager.default
        let timestamp = wholeSecondDate(now)

        let programaDir = programaDirectory(repoRoot: repoRoot)
        let recapsDir = recapsDirectory(repoRoot: repoRoot)
        let artifactDir = artifactDirectory(repoRoot: repoRoot, slug: slug)
        if try verifyConfinedDirectoryIfPresent(programaDir) {
            if try verifyConfinedDirectoryIfPresent(recapsDir) {
                _ = try verifyConfinedDirectoryIfPresent(artifactDir)
            }
        }
        try fm.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        guard try verifyConfinedDirectoryIfPresent(programaDir),
              try verifyConfinedDirectoryIfPresent(recapsDir),
              try verifyConfinedDirectoryIfPresent(artifactDir) else {
            throw UltronArtifactStoreError.unreadableContent(path: artifactDir.path)
        }
        try ensureGitIgnore(in: programaDir)

        return try withPublishLock(in: artifactDir) {
            let manifestFile = manifestURL(repoRoot: repoRoot, slug: slug)
            let latestFile = latestRecapURL(repoRoot: repoRoot, slug: slug)

            let contentData = Data(content.utf8)
            let contentHash = sha256Hex(of: content)
            let cleanedTitle = normalizedOptional(title)
            let cleanedAuthor = normalizedOptional(author)
            let cleanedSeat = normalizedOptional(seatName)
            let cleanedSummary = normalizedOptional(summary)

            var manifestStat = stat()
            if lstat(manifestFile.path, &manifestStat) == 0 {
                var manifest = try decodeManifest(at: manifestFile, inside: recapsDir)
                if !allowDuplicate,
                   let latest = manifest.versions.first(where: { $0.version == manifest.latestVersion }) ?? manifest.versions.last,
                   latest.sha256 == contentHash {
                    try repairMirrorIfNeeded(
                        at: latestFile,
                        expectedData: contentData,
                        expectedHash: contentHash,
                        inside: recapsDir
                    )
                    return latest
                }

                let nextNumber = max(manifest.latestVersion, manifest.versions.map(\.version).max() ?? 0) + 1
                let filename = "v\(nextNumber).md"
                let nextVersion = UltronArtifactVersion(
                    version: nextNumber,
                    filename: filename,
                    sha256: contentHash,
                    byteCount: contentData.count,
                    author: cleanedAuthor,
                    seatName: cleanedSeat,
                    summary: cleanedSummary,
                    publishedAt: timestamp
                )

                try safeAtomicWrite(contentData, to: artifactDir.appendingPathComponent(filename))
                manifest.versions.append(nextVersion)
                manifest.latestVersion = nextNumber
                manifest.updatedAt = timestamp
                if let cleanedTitle {
                    manifest.title = cleanedTitle
                }
                try writeManifest(manifest, to: manifestFile)
                try safeAtomicWrite(contentData, to: latestFile)
                return nextVersion
            }

            // No manifest yet: check for an unversioned legacy `<slug>.md` to preserve history.
            var legacyStat = stat()
            if lstat(latestFile.path, &legacyStat) == 0 {
                let legacyContent = try readRegularFileConfined(at: latestFile, inside: recapsDir)
                let legacyData = Data(legacyContent.utf8)
                let legacyHash = sha256Hex(of: legacyContent)
                let legacyDate = wholeSecondDate(fileModificationDate(at: latestFile) ?? timestamp)

                if legacyHash != contentHash {
                    let v1 = UltronArtifactVersion(
                        version: 1,
                        filename: "v1.md",
                        sha256: legacyHash,
                        byteCount: legacyData.count,
                        author: nil,
                        seatName: nil,
                        summary: "Imported legacy recap",
                        publishedAt: legacyDate
                    )
                    let v2 = UltronArtifactVersion(
                        version: 2,
                        filename: "v2.md",
                        sha256: contentHash,
                        byteCount: contentData.count,
                        author: cleanedAuthor,
                        seatName: cleanedSeat,
                        summary: cleanedSummary,
                        publishedAt: timestamp
                    )
                    try safeAtomicWrite(legacyData, to: artifactDir.appendingPathComponent("v1.md"))
                    try safeAtomicWrite(contentData, to: artifactDir.appendingPathComponent("v2.md"))

                    let resolvedTitle = cleanedTitle
                        ?? firstMarkdownHeading(in: content)
                        ?? firstMarkdownHeading(in: legacyContent)
                        ?? slug
                    let manifest = UltronArtifactManifest(
                        slug: slug,
                        title: resolvedTitle,
                        latestVersion: 2,
                        updatedAt: timestamp,
                        versions: [v1, v2]
                    )
                    try writeManifest(manifest, to: manifestFile)
                    try safeAtomicWrite(contentData, to: latestFile)
                    return v2
                }

                // Legacy content matches the new content.
                if !allowDuplicate {
                    let v1 = UltronArtifactVersion(
                        version: 1,
                        filename: "v1.md",
                        sha256: contentHash,
                        byteCount: contentData.count,
                        author: cleanedAuthor,
                        seatName: cleanedSeat,
                        summary: cleanedSummary,
                        publishedAt: timestamp
                    )
                    try safeAtomicWrite(contentData, to: artifactDir.appendingPathComponent("v1.md"))
                    let resolvedTitle = cleanedTitle ?? firstMarkdownHeading(in: content) ?? slug
                    let manifest = UltronArtifactManifest(
                        slug: slug,
                        title: resolvedTitle,
                        latestVersion: 1,
                        updatedAt: timestamp,
                        versions: [v1]
                    )
                    try writeManifest(manifest, to: manifestFile)
                    return v1
                } else {
                    let v1 = UltronArtifactVersion(
                        version: 1,
                        filename: "v1.md",
                        sha256: legacyHash,
                        byteCount: legacyData.count,
                        author: nil,
                        seatName: nil,
                        summary: "Imported legacy recap",
                        publishedAt: legacyDate
                    )
                    let v2 = UltronArtifactVersion(
                        version: 2,
                        filename: "v2.md",
                        sha256: contentHash,
                        byteCount: contentData.count,
                        author: cleanedAuthor,
                        seatName: cleanedSeat,
                        summary: cleanedSummary,
                        publishedAt: timestamp
                    )
                    try safeAtomicWrite(legacyData, to: artifactDir.appendingPathComponent("v1.md"))
                    try safeAtomicWrite(contentData, to: artifactDir.appendingPathComponent("v2.md"))
                    let resolvedTitle = cleanedTitle ?? firstMarkdownHeading(in: content) ?? slug
                    let manifest = UltronArtifactManifest(
                        slug: slug,
                        title: resolvedTitle,
                        latestVersion: 2,
                        updatedAt: timestamp,
                        versions: [v1, v2]
                    )
                    try writeManifest(manifest, to: manifestFile)
                    try safeAtomicWrite(contentData, to: latestFile)
                    return v2
                }
            }

            // Fresh publish -> v1.md
            let v1 = UltronArtifactVersion(
                version: 1,
                filename: "v1.md",
                sha256: contentHash,
                byteCount: contentData.count,
                author: cleanedAuthor,
                seatName: cleanedSeat,
                summary: cleanedSummary,
                publishedAt: timestamp
            )
            try safeAtomicWrite(contentData, to: artifactDir.appendingPathComponent("v1.md"))
            let resolvedTitle = cleanedTitle ?? firstMarkdownHeading(in: content) ?? slug
            let manifest = UltronArtifactManifest(
                slug: slug,
                title: resolvedTitle,
                latestVersion: 1,
                updatedAt: timestamp,
                versions: [v1]
            )
            try writeManifest(manifest, to: manifestFile)
            try safeAtomicWrite(contentData, to: latestFile)
            return v1
        }
    }

    /// Lists both versioned `<slug>/manifest.json` artifacts and legacy unversioned `<slug>.md`
    /// files (synthesizing a v1 manifest view), sorted deterministically by slug.
    static func list(repoRoot: URL) -> [UltronArtifactManifest] {
        let programaDir = programaDirectory(repoRoot: repoRoot)
        let recapsDir = recapsDirectory(repoRoot: repoRoot)
        guard (try? verifyConfinedDirectoryIfPresent(programaDir)) == true,
              (try? verifyConfinedDirectoryIfPresent(recapsDir)) == true else {
            return []
        }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: recapsDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var manifestsBySlug: [String: UltronArtifactManifest] = [:]

        // First pass: versioned `<slug>/manifest.json` directories.
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true, values?.isDirectory == true else { continue }
            let slug = entry.lastPathComponent
            guard (try? validateSlug(slug)) != nil else { continue }
            let manifestFile = entry.appendingPathComponent("manifest.json")
            guard let manifest = try? decodeManifest(at: manifestFile, inside: recapsDir) else { continue }
            manifestsBySlug[slug] = manifest
        }

        // Second pass: legacy unversioned `<slug>.md` files without a versioned manifest.
        for entry in entries where entry.pathExtension == "md" {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true, values?.isDirectory != true else { continue }
            let slug = entry.deletingPathExtension().lastPathComponent
            guard manifestsBySlug[slug] == nil,
                  (try? validateSlug(slug)) != nil,
                  let synthesized = synthesizeLegacyManifest(slug: slug, fileURL: entry, inside: recapsDir) else {
                continue
            }
            manifestsBySlug[slug] = synthesized.manifest
        }

        return manifestsBySlug.values.sorted { $0.slug < $1.slug }
    }

    enum CheckpointError: Error {
        case invalidPin
        case manifestMismatch
        case contentMismatch
    }

    /// The caller must authorize the read and supply the pins independently of the workspace.
    /// A checkpoint always names one version, never the latest mirror or a legacy recap.
    static func readVerifiedCheckpoint(
        repoRoot: URL,
        slug rawSlug: String,
        version: Int,
        byteCount: Int,
        sha256: String,
        manifestSHA256: String
    ) throws -> String {
        func validDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        let slug = try validateSlug(rawSlug)
        guard repoRoot.isFileURL, version > 0, (0...maxFileBytes).contains(byteCount),
              validDigest(sha256), validDigest(manifestSHA256) else {
            throw CheckpointError.invalidPin
        }
        let manifestText = try readRegularFileConfined(at: manifestURL(repoRoot: repoRoot, slug: slug), inside: repoRoot)
        guard sha256Hex(of: manifestText) == manifestSHA256 else { throw CheckpointError.manifestMismatch }
        let data = Data(manifestText.utf8)
        // Require the store's exact encoding so duplicate JSON keys cannot select different entries.
        guard let manifest = try? makeDecoder().decode(UltronArtifactManifest.self, from: data),
              manifest.slug.utf8.elementsEqual(slug.utf8),
              manifest.latestVersion == manifest.versions.count, version <= manifest.latestVersion,
              try makeEncoder().encode(manifest) == data else {
            throw CheckpointError.manifestMismatch
        }
        for (index, entry) in manifest.versions.enumerated() {
            guard entry.version == index + 1, entry.filename == "v\(entry.version).md",
                  entry.byteCount >= 0, validDigest(entry.sha256) else {
                throw CheckpointError.manifestMismatch
            }
        }
        let entry = manifest.versions[version - 1]
        guard entry.byteCount == byteCount, entry.sha256 == sha256 else { throw CheckpointError.contentMismatch }
        let file = versionURL(repoRoot: repoRoot, slug: slug, version: version)
        let content = try readRegularFileConfined(at: file, inside: repoRoot, maxBytes: byteCount)
        guard content.utf8.count == byteCount, sha256Hex(of: content) == sha256 else {
            throw CheckpointError.contentMismatch
        }
        return content
    }

    /// Reads an artifact's manifest, selected version metadata (latest when `version == nil`),
    /// and markdown content. Supports both versioned and legacy unversioned recaps.
    static func read(
        repoRoot: URL,
        slug rawSlug: String,
        version: Int? = nil
    ) throws -> (manifest: UltronArtifactManifest, version: UltronArtifactVersion, content: String) {
        let slug = try validateSlug(rawSlug)
        let programaDir = programaDirectory(repoRoot: repoRoot)
        let recapsDir = recapsDirectory(repoRoot: repoRoot)
        guard try verifyConfinedDirectoryIfPresent(programaDir),
              try verifyConfinedDirectoryIfPresent(recapsDir) else {
            throw UltronArtifactStoreError.notFound(slug: slug, version: version)
        }

        let artifactDir = artifactDirectory(repoRoot: repoRoot, slug: slug)
        let manifestFile = manifestURL(repoRoot: repoRoot, slug: slug)

        var artifactStat = stat()
        if lstat(artifactDir.path, &artifactStat) == 0 {
            guard (artifactStat.st_mode & S_IFMT) == S_IFDIR else {
                throw UltronArtifactStoreError.unreadableContent(path: artifactDir.path)
            }
            var manifestStat = stat()
            if lstat(manifestFile.path, &manifestStat) == 0 {
                let manifest = try decodeManifest(at: manifestFile, inside: recapsDir)
                let targetVersion = version ?? manifest.latestVersion
                guard targetVersion >= 1 else {
                    throw UltronArtifactStoreError.notFound(slug: slug, version: targetVersion)
                }
                guard let entry = manifest.versions.first(where: { $0.version == targetVersion }) else {
                    throw UltronArtifactStoreError.notFound(slug: slug, version: targetVersion)
                }
                let expectedFilename = "v\(targetVersion).md"
                guard entry.filename == expectedFilename else {
                    throw UltronArtifactStoreError.unreadableContent(path: manifestFile.path)
                }
                let fileURL = artifactDir.appendingPathComponent(expectedFilename)
                var fileStat = stat()
                if lstat(fileURL.path, &fileStat) != 0, errno == ENOENT {
                    throw UltronArtifactStoreError.notFound(slug: slug, version: targetVersion)
                }
                let content = try readRegularFileConfined(at: fileURL, inside: recapsDir)
                return (manifest, entry, content)
            }
        }

        let legacyFile = latestRecapURL(repoRoot: repoRoot, slug: slug)
        var legacyStat = stat()
        if lstat(legacyFile.path, &legacyStat) != 0 {
            if errno == ENOENT {
                throw UltronArtifactStoreError.notFound(slug: slug, version: version)
            }
            throw UltronArtifactStoreError.unreadableContent(path: legacyFile.path)
        }
        if let version, version != 1 {
            throw UltronArtifactStoreError.notFound(slug: slug, version: version)
        }
        let content = try readRegularFileConfined(at: legacyFile, inside: recapsDir)
        let legacy = buildLegacyManifest(slug: slug, fileURL: legacyFile, content: content)
        guard let v1 = legacy.versions.first else {
            throw UltronArtifactStoreError.unreadableContent(path: legacyFile.path)
        }
        return (legacy, v1, content)
    }

    /// Computes a unified line diff between `fromVersion` (default `max(0, toVersion - 1)`)
    /// and `toVersion` (default `latestVersion`). Passing `fromVersion == 0` diffs from empty.
    static func diff(
        repoRoot: URL,
        slug rawSlug: String,
        fromVersion: Int? = nil,
        toVersion: Int? = nil
    ) throws -> UltronArtifactDiff {
        let slug = try validateSlug(rawSlug)
        let latest = try read(repoRoot: repoRoot, slug: slug, version: nil)
        let manifest = latest.manifest

        guard manifest.latestVersion >= 1 else {
            throw UltronArtifactStoreError.invalidVersionRange(
                from: fromVersion ?? 0,
                to: toVersion ?? manifest.latestVersion
            )
        }

        let resolvedTo = toVersion ?? manifest.latestVersion
        guard resolvedTo >= 1, resolvedTo <= manifest.latestVersion else {
            throw UltronArtifactStoreError.invalidVersionRange(
                from: fromVersion ?? 0,
                to: resolvedTo
            )
        }

        let resolvedFrom = fromVersion ?? (resolvedTo - 1)
        guard resolvedFrom >= 0, resolvedFrom <= manifest.latestVersion else {
            throw UltronArtifactStoreError.invalidVersionRange(from: resolvedFrom, to: resolvedTo)
        }

        let oldContent: String
        if resolvedFrom == 0 {
            oldContent = ""
        } else {
            oldContent = try read(repoRoot: repoRoot, slug: slug, version: resolvedFrom).content
        }

        let newContent = try read(repoRoot: repoRoot, slug: slug, version: resolvedTo).content

        let oldLines = splitLines(oldContent)
        let newLines = splitLines(newContent)
        let diffLines = computeDiffLines(oldLines: oldLines, newLines: newLines)

        var added = 0
        var removed = 0
        for line in diffLines {
            switch line.kind {
            case .added: added += 1
            case .removed: removed += 1
            case .context: break
            }
        }

        return UltronArtifactDiff(
            slug: slug,
            title: manifest.title,
            fromVersion: resolvedFrom,
            toVersion: resolvedTo,
            addedLines: added,
            removedLines: removed,
            lines: diffLines
        )
    }

    // MARK: - Line Diff Engine (Prefix/Suffix Trim + LCS/Myers)

    static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        if normalized.hasSuffix("\n") {
            normalized.removeLast()
        }
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    static func computeDiffLines(oldLines: [String], newLines: [String]) -> [UltronArtifactDiffLine] {
        let oldCount = oldLines.count
        let newCount = newLines.count

        // Trim identical prefix.
        var prefix = 0
        while prefix < oldCount, prefix < newCount, oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }

        // Trim identical suffix (without overlapping prefix).
        var suffix = 0
        while suffix < (oldCount - prefix),
              suffix < (newCount - prefix),
              oldLines[oldCount - 1 - suffix] == newLines[newCount - 1 - suffix] {
            suffix += 1
        }

        var result: [UltronArtifactDiffLine] = []
        result.reserveCapacity(max(oldCount, newCount))

        for i in 0..<prefix {
            result.append(UltronArtifactDiffLine(kind: .context, oldLine: i + 1, newLine: i + 1, text: oldLines[i]))
        }

        let oldMid = Array(oldLines[prefix..<(oldCount - suffix)])
        let newMid = Array(newLines[prefix..<(newCount - suffix)])

        if oldMid.isEmpty {
            for (offset, text) in newMid.enumerated() {
                result.append(UltronArtifactDiffLine(kind: .added, oldLine: nil, newLine: prefix + offset + 1, text: text))
            }
        } else if newMid.isEmpty {
            for (offset, text) in oldMid.enumerated() {
                result.append(UltronArtifactDiffLine(kind: .removed, oldLine: prefix + offset + 1, newLine: nil, text: text))
            }
        } else if oldMid.count * newMid.count <= 250_000 {
            result.append(contentsOf: lcsDiff(oldMid: oldMid, newMid: newMid, oldBase: prefix + 1, newBase: prefix + 1))
        } else {
            result.append(contentsOf: myersDiff(oldMid: oldMid, newMid: newMid, oldBase: prefix + 1, newBase: prefix + 1))
        }

        let oldSuffixStart = oldCount - suffix
        let newSuffixStart = newCount - suffix
        for s in 0..<suffix {
            result.append(UltronArtifactDiffLine(
                kind: .context,
                oldLine: oldSuffixStart + s + 1,
                newLine: newSuffixStart + s + 1,
                text: oldLines[oldSuffixStart + s]
            ))
        }

        return result
    }

    private static func lcsDiff(
        oldMid: [String],
        newMid: [String],
        oldBase: Int,
        newBase: Int
    ) -> [UltronArtifactDiffLine] {
        let n = oldMid.count
        let m = newMid.count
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

        var lines: [UltronArtifactDiffLine] = []
        var i = 0
        var j = 0
        while i < n, j < m {
            if oldMid[i] == newMid[j] {
                lines.append(UltronArtifactDiffLine(kind: .context, oldLine: oldBase + i, newLine: newBase + j, text: oldMid[i]))
                i += 1
                j += 1
            } else if table[(i + 1) * rowWidth + j] >= table[i * rowWidth + (j + 1)] {
                lines.append(UltronArtifactDiffLine(kind: .removed, oldLine: oldBase + i, newLine: nil, text: oldMid[i]))
                i += 1
            } else {
                lines.append(UltronArtifactDiffLine(kind: .added, oldLine: nil, newLine: newBase + j, text: newMid[j]))
                j += 1
            }
        }
        while i < n {
            lines.append(UltronArtifactDiffLine(kind: .removed, oldLine: oldBase + i, newLine: nil, text: oldMid[i]))
            i += 1
        }
        while j < m {
            lines.append(UltronArtifactDiffLine(kind: .added, oldLine: nil, newLine: newBase + j, text: newMid[j]))
            j += 1
        }
        return lines
    }

    private static func myersDiff(
        oldMid: [String],
        newMid: [String],
        oldBase: Int,
        newBase: Int
    ) -> [UltronArtifactDiffLine] {
        let n = oldMid.count
        let m = newMid.count
        let maxEdit = min(n + m, 2048)
        let offset = maxEdit
        var v = [Int](repeating: 0, count: 2 * maxEdit + 1)
        var trace: [[Int]] = []

        var foundD: Int?
        outer: for d in 0...maxEdit {
            trace.append(v)
            var k = -d
            while k <= d {
                let x: Int
                if k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1]) {
                    x = v[offset + k + 1]
                } else {
                    x = v[offset + k - 1] + 1
                }
                var cx = x
                var cy = cx - k
                while cx < n, cy < m, oldMid[cx] == newMid[cy] {
                    cx += 1
                    cy += 1
                }
                v[offset + k] = cx
                if cx >= n && cy >= m {
                    foundD = d
                    break outer
                }
                k += 2
            }
        }

        guard let finalD = foundD else {
            // Bounded fallback for extremely divergent huge files: emit removals then additions.
            var fallback: [UltronArtifactDiffLine] = []
            for i in 0..<n {
                fallback.append(UltronArtifactDiffLine(kind: .removed, oldLine: oldBase + i, newLine: nil, text: oldMid[i]))
            }
            for j in 0..<m {
                fallback.append(UltronArtifactDiffLine(kind: .added, oldLine: nil, newLine: newBase + j, text: newMid[j]))
            }
            return fallback
        }

        var reversed: [UltronArtifactDiffLine] = []
        var x = n
        var y = m
        for d in stride(from: finalD, through: 1, by: -1) {
            let prev = trace[d]
            let k = x - y
            let prevK: Int
            if k == -d || (k != d && prev[offset + k - 1] < prev[offset + k + 1]) {
                prevK = k + 1
            } else {
                prevK = k - 1
            }
            let prevX = prev[offset + prevK]
            let prevY = prevX - prevK

            while x > prevX && y > prevY {
                x -= 1
                y -= 1
                reversed.append(UltronArtifactDiffLine(kind: .context, oldLine: oldBase + x, newLine: newBase + y, text: oldMid[x]))
            }
            if x == prevX {
                y -= 1
                reversed.append(UltronArtifactDiffLine(kind: .added, oldLine: nil, newLine: newBase + y, text: newMid[y]))
            } else {
                x -= 1
                reversed.append(UltronArtifactDiffLine(kind: .removed, oldLine: oldBase + x, newLine: nil, text: oldMid[x]))
            }
        }
        while x > 0 && y > 0 {
            x -= 1
            y -= 1
            reversed.append(UltronArtifactDiffLine(kind: .context, oldLine: oldBase + x, newLine: newBase + y, text: oldMid[x]))
        }
        return reversed.reversed()
    }

    // MARK: - Confined File I/O & Locking

    /// Reads a UTF-8 regular file strictly confined inside `rootDir`, verifying that no path
    /// component from `rootDir` down to `url` is a symlink (`O_NOFOLLOW` / `lstat`), that the
    /// canonical path remains inside `rootDir.resolvingSymlinksInPath()`, that the target is a
    /// regular file (`S_IFREG`), and that its size does not exceed `maxBytes`.
    static func readRegularFileConfined(
        at url: URL,
        inside rootDir: URL,
        maxBytes: Int = maxFileBytes
    ) throws -> String {
        guard maxBytes >= 0 else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }
        let rootURL = rootDir.standardizedFileURL
        let targetURL = url.standardizedFileURL
        let rootPath = rootURL.path
        let targetPath = targetURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard targetPath.hasPrefix(rootPrefix) else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }

        let relativePath = String(targetPath.dropFirst(rootPrefix.count))
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }

        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }

        var dirFD = Darwin.open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }

        for component in components.dropLast() {
            let nextFD = Darwin.openat(dirFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(dirFD)
            guard nextFD >= 0 else {
                throw UltronArtifactStoreError.unreadableContent(path: url.path)
            }
            dirFD = nextFD
        }

        let fileName = components[components.count - 1]
        let fileFD = Darwin.openat(dirFD, fileName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        Darwin.close(dirFD)
        guard fileFD >= 0 else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }
        defer { Darwin.close(fileFD) }

        var fileStat = stat()
        guard fstat(fileFD, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_size >= 0,
              fileStat.st_size <= off_t(maxBytes) else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }

        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalTarget = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard canonicalTarget.hasPrefix(canonicalPrefix) else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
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
                throw UltronArtifactStoreError.unreadableContent(path: url.path)
            }
            if bytesRead == 0 { break }
            if data.count + bytesRead > maxBytes {
                throw UltronArtifactStoreError.unreadableContent(path: url.path)
            }
            data.append(buffer, count: bytesRead)
        }

        guard let content = String(data: data, encoding: .utf8) else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }
        return content
    }

    private static func verifyConfinedDirectoryIfPresent(_ url: URL) throws -> Bool {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return false }
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }
        return true
    }

    private static func withPublishLock<T>(in artifactDir: URL, _ body: () throws -> T) throws -> T {
        let lockURL = artifactDir.appendingPathComponent(".publish.lock")
        let lockFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw UltronArtifactStoreError.unreadableContent(path: lockURL.path)
        }
        defer { Darwin.close(lockFD) }
        while flock(lockFD, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw UltronArtifactStoreError.unreadableContent(path: lockURL.path)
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

    // MARK: - Private I/O Helpers

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func decodeManifest(at url: URL, inside recapsDir: URL) throws -> UltronArtifactManifest {
        let text = try readRegularFileConfined(at: url, inside: recapsDir)
        let manifest = try makeDecoder().decode(UltronArtifactManifest.self, from: Data(text.utf8))
        guard manifest.latestVersion >= 1, !manifest.versions.isEmpty else {
            throw UltronArtifactStoreError.unreadableContent(path: url.path)
        }
        for entry in manifest.versions {
            guard entry.version >= 1, entry.filename == "v\(entry.version).md" else {
                throw UltronArtifactStoreError.unreadableContent(path: url.path)
            }
        }
        return manifest
    }

    private static func writeManifest(_ manifest: UltronArtifactManifest, to url: URL) throws {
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
            let updated = existing + separator + "*\n"
            try safeAtomicWrite(Data(updated.utf8), to: ignoreURL)
        }
    }

    private static func buildLegacyManifest(
        slug: String,
        fileURL: URL,
        content: String
    ) -> UltronArtifactManifest {
        let data = Data(content.utf8)
        let modDate = wholeSecondDate(fileModificationDate(at: fileURL) ?? Date(timeIntervalSince1970: 0))
        let v1 = UltronArtifactVersion(
            version: 1,
            filename: "\(slug).md",
            sha256: sha256Hex(of: content),
            byteCount: data.count,
            author: nil,
            seatName: nil,
            summary: nil,
            publishedAt: modDate
        )
        let title = firstMarkdownHeading(in: content) ?? slug
        return UltronArtifactManifest(
            slug: slug,
            title: title,
            latestVersion: 1,
            updatedAt: modDate,
            versions: [v1]
        )
    }

    private static func synthesizeLegacyManifest(
        slug: String,
        fileURL: URL,
        inside recapsDir: URL
    ) -> (manifest: UltronArtifactManifest, content: String)? {
        guard let content = try? readRegularFileConfined(at: fileURL, inside: recapsDir) else {
            return nil
        }
        return (buildLegacyManifest(slug: slug, fileURL: fileURL, content: content), content)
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
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    private static func wholeSecondDate(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }
}
