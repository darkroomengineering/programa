import XCTest
#if canImport(Programa_DEV)
@testable import Programa_DEV
#else
@testable import Programa
#endif

final class UltronPhase4ArtifactsTests: XCTestCase {
    private func makeTempRepo() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ultron-artifacts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testPublishCreatesVersionedFilesManifestLatestMirrorAndGitIgnore() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        let v1 = try UltronArtifactStore.publish(
            repoRoot: repo,
            slug: "phase-4-recap",
            title: "Phase 4 Recap",
            content: "# Phase 4\n\nInitial version.\n",
            author: "claude",
            seatName: "lead",
            summary: "Initial draft",
            now: t1
        )
        let v2 = try UltronArtifactStore.publish(
            repoRoot: repo,
            slug: "phase-4-recap",
            title: nil,
            content: "# Phase 4\n\nUpdated version with metrics.\n",
            author: "codex",
            seatName: "builder",
            summary: "Added metrics",
            now: t2
        )
        let v3 = try UltronArtifactStore.publish(
            repoRoot: repo,
            slug: "phase-4-recap",
            title: "Phase 4 Final Recap",
            content: "# Phase 4\n\nFinal shipped version.\n",
            author: "claude",
            seatName: "reviewer",
            summary: "Final pass",
            now: t3
        )

        XCTAssertEqual(v1.version, 1)
        XCTAssertEqual(v1.filename, "v1.md")
        XCTAssertEqual(v2.version, 2)
        XCTAssertEqual(v2.filename, "v2.md")
        XCTAssertEqual(v3.version, 3)
        XCTAssertEqual(v3.filename, "v3.md")

        let fm = FileManager.default
        let recapsDir = repo.appendingPathComponent(".programa/recaps", isDirectory: true)
        let artifactDir = recapsDir.appendingPathComponent("phase-4-recap", isDirectory: true)

        XCTAssertTrue(fm.fileExists(atPath: artifactDir.appendingPathComponent("v1.md").path))
        XCTAssertTrue(fm.fileExists(atPath: artifactDir.appendingPathComponent("v2.md").path))
        XCTAssertTrue(fm.fileExists(atPath: artifactDir.appendingPathComponent("v3.md").path))
        XCTAssertTrue(fm.fileExists(atPath: artifactDir.appendingPathComponent("manifest.json").path))

        // Latest mirror `<slug>.md` matches v3 so `programa recap open <slug>` keeps working.
        let latestMirror = try String(contentsOf: recapsDir.appendingPathComponent("phase-4-recap.md"), encoding: .utf8)
        XCTAssertEqual(latestMirror, "# Phase 4\n\nFinal shipped version.\n")

        // `.programa/.gitignore` contains `*`.
        let gitignore = try String(contentsOf: repo.appendingPathComponent(".programa/.gitignore"), encoding: .utf8)
        XCTAssertTrue(
            gitignore.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.contains("*"),
            ".programa/.gitignore must ignore all contents with *"
        )

        let readLatest = try UltronArtifactStore.read(repoRoot: repo, slug: "phase-4-recap")
        XCTAssertEqual(readLatest.manifest.latestVersion, 3)
        XCTAssertEqual(readLatest.manifest.title, "Phase 4 Final Recap")
        XCTAssertEqual(readLatest.manifest.versions.count, 3)
        XCTAssertEqual(readLatest.version, v3)
        XCTAssertEqual(readLatest.content, "# Phase 4\n\nFinal shipped version.\n")

        let readV1 = try UltronArtifactStore.read(repoRoot: repo, slug: "phase-4-recap", version: 1)
        XCTAssertEqual(readV1.version, v1)
        XCTAssertEqual(readV1.content, "# Phase 4\n\nInitial version.\n")
    }

    func testLegacyUnversionedRecapAutoMigratesToV1OnPublish() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let recapsDir = repo.appendingPathComponent(".programa/recaps", isDirectory: true)
        try FileManager.default.createDirectory(at: recapsDir, withIntermediateDirectories: true)
        let legacyContent = "# Legacy Summary\n\nWritten before versioning.\n"
        try Data(legacyContent.utf8).write(to: recapsDir.appendingPathComponent("legacy-demo.md"))

        // Before publishing, list() still exposes a synthesized v1 manifest for legacy files.
        let listedBefore = UltronArtifactStore.list(repoRoot: repo)
        XCTAssertEqual(listedBefore.count, 1)
        XCTAssertEqual(listedBefore[0].slug, "legacy-demo")
        XCTAssertEqual(listedBefore[0].title, "Legacy Summary")
        XCTAssertEqual(listedBefore[0].latestVersion, 1)

        // Publishing new content snapshots legacy file as v1.md and writes update as v2.md.
        let newContent = "# Legacy Summary\n\nUpdated with versioned history.\n"
        let published = try UltronArtifactStore.publish(
            repoRoot: repo,
            slug: "legacy-demo",
            title: nil,
            content: newContent,
            author: "agent",
            seatName: nil,
            summary: "Migrated and updated",
            now: Date(timeIntervalSince1970: 1_700_001_000)
        )

        XCTAssertEqual(published.version, 2)
        XCTAssertEqual(published.filename, "v2.md")

        let readV1 = try UltronArtifactStore.read(repoRoot: repo, slug: "legacy-demo", version: 1)
        let readV2 = try UltronArtifactStore.read(repoRoot: repo, slug: "legacy-demo", version: 2)
        XCTAssertEqual(readV1.content, legacyContent)
        XCTAssertEqual(readV1.version.filename, "v1.md")
        XCTAssertEqual(readV2.content, newContent)
        XCTAssertEqual(readV2.manifest.versions.count, 2)

        let mirror = try String(contentsOf: recapsDir.appendingPathComponent("legacy-demo.md"), encoding: .utf8)
        XCTAssertEqual(mirror, newContent)
    }

    func testDuplicatePublishWithMatchingSHA256IsIdempotent() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let body = "# Idempotent\n\nSame content.\n"
        let t1 = Date(timeIntervalSince1970: 1_700_002_000)
        let t2 = Date(timeIntervalSince1970: 1_700_002_500)

        let first = try UltronArtifactStore.publish(repoRoot: repo, slug: "same", content: body, now: t1)
        let second = try UltronArtifactStore.publish(repoRoot: repo, slug: "same", content: body, now: t2)

        XCTAssertEqual(first, second)
        let loaded = try UltronArtifactStore.read(repoRoot: repo, slug: "same")
        XCTAssertEqual(loaded.manifest.latestVersion, 1)
        XCTAssertEqual(loaded.manifest.versions.count, 1)

        // Explicit `allowDuplicate: true` mints v2 when forced.
        let forced = try UltronArtifactStore.publish(repoRoot: repo, slug: "same", content: body, allowDuplicate: true, now: t2)
        XCTAssertEqual(forced.version, 2)
        XCTAssertEqual(forced.sha256, first.sha256)
    }

    func testPathTraversalAndInvalidSlugsAreRejected() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let invalidSlugs = ["../evil", "a/b", "..", ".", ".hidden", "foo\\bar", "space slug", ""]
        for bad in invalidSlugs {
            XCTAssertThrowsError(
                try UltronArtifactStore.publish(repoRoot: repo, slug: bad, content: "nope"),
                "Slug '\(bad)' must be rejected"
            ) { error in
                XCTAssertEqual(error as? UltronArtifactStoreError, .invalidSlug(bad))
            }
        }
    }

    func testVerifiedCheckpointReturnsOnlyPinnedBytesAndRejectsStaleEvidence() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let body = "verified ✓\r\n"
        let pin = try UltronArtifactStore.publish(repoRoot: repo, slug: "plan", content: body)
        let manifest = UltronArtifactStore.manifestURL(repoRoot: repo, slug: "plan")
        let oldHash = UltronArtifactStore.sha256Hex(of: try String(contentsOf: manifest, encoding: .utf8))
        try UltronArtifactStore.publish(repoRoot: repo, slug: "plan", content: "newer draft")
        let hash = UltronArtifactStore.sha256Hex(of: try String(contentsOf: manifest, encoding: .utf8))

        func read(_ manifestHash: String, version: Int = 1, count: Int? = nil, digest: String? = nil) throws -> String {
            try UltronArtifactStore.readVerifiedCheckpoint(
                repoRoot: repo, slug: "plan", version: version, byteCount: count ?? pin.byteCount,
                sha256: digest ?? pin.sha256, manifestSHA256: manifestHash
            )
        }
        XCTAssertEqual(Data(try read(hash).utf8), Data(body.utf8))
        XCTAssertThrowsError(try read(oldHash))
        for version in [Int.min, 0, 2, Int.max] {
            XCTAssertThrowsError(try read(hash, version: version))
        }
        for count in [-1, body.count, Int.max] {
            XCTAssertThrowsError(try read(hash, count: count))
        }
        for bad in ["", String(hash.dropLast()), String(repeating: "g", count: 64), String(repeating: "0", count: 64)] {
            XCTAssertThrowsError(try read(bad))
            XCTAssertThrowsError(try read(hash, digest: bad))
        }
        let file = UltronArtifactStore.versionURL(repoRoot: repo, slug: "plan", version: 1)
        try Data("modified ✓\r\n".utf8).write(to: file)
        XCTAssertThrowsError(try read(hash))
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try read(hash))
        XCTAssertEqual(try UltronArtifactStore.read(repoRoot: repo, slug: "plan").content, "newer draft")
    }

    func testVerifiedCheckpointRejectsAmbiguousOrMalformedPinnedManifest() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let pin = try UltronArtifactStore.publish(repoRoot: repo, slug: "plan", content: "body")
        let manifest = UltronArtifactStore.manifestURL(repoRoot: repo, slug: "plan")
        let original = try String(contentsOf: manifest, encoding: .utf8)
        var ambiguous = try UltronArtifactStore.read(repoRoot: repo, slug: "plan").manifest
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        ambiguous.latestVersion = 2
        ambiguous.versions.append(pin)
        for text in [
            "{",
            String(decoding: try encoder.encode(ambiguous), as: UTF8.self),
            "{\"slug\":\"plan\"," + original.dropFirst(),
            original.replacingOccurrences(of: "\"plan\"", with: "\"other\""),
            original.replacingOccurrences(of: "\"v1.md\"", with: "\"../plan.md\""),
            original.replacingOccurrences(of: pin.sha256, with: String(repeating: "0", count: 64)),
            original + String(repeating: " ", count: 2 * 1024 * 1024),
        ] {
            XCTAssertNotEqual(text, original)
            try Data(text.utf8).write(to: manifest)
            XCTAssertThrowsError(try UltronArtifactStore.readVerifiedCheckpoint(
                repoRoot: repo, slug: "plan", version: 1, byteCount: pin.byteCount,
                sha256: pin.sha256, manifestSHA256: UltronArtifactStore.sha256Hex(of: text)
            ))
        }
    }

    func testVerifiedCheckpointRefusesSymlinksAndLegacyFallbackEvenForMatchingBytes() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let pin = try UltronArtifactStore.publish(repoRoot: repo, slug: "plan", content: "body")
        let manifest = UltronArtifactStore.manifestURL(repoRoot: repo, slug: "plan")
        let hash = UltronArtifactStore.sha256Hex(of: try String(contentsOf: manifest, encoding: .utf8))
        func read() throws -> String {
            try UltronArtifactStore.readVerifiedCheckpoint(
                repoRoot: repo, slug: "plan", version: 1, byteCount: pin.byteCount,
                sha256: pin.sha256, manifestSHA256: hash
            )
        }
        let fm = FileManager.default
        let file = UltronArtifactStore.versionURL(repoRoot: repo, slug: "plan", version: 1)
        for url in [file, manifest, UltronArtifactStore.programaDirectory(repoRoot: repo)] {
            let moved = repo.appendingPathComponent("moved")
            try fm.moveItem(at: url, to: moved)
            try fm.createSymbolicLink(at: url, withDestinationURL: moved)
            XCTAssertThrowsError(try read())
            try fm.removeItem(at: url)
            try fm.moveItem(at: moved, to: url)
        }
        try fm.removeItem(at: manifest)
        XCTAssertThrowsError(try read())
        XCTAssertEqual(try UltronArtifactStore.read(repoRoot: repo, slug: "plan").content, "body")
    }

    func testDiffReportsLinesAndConvertsToGlobalChatDiff() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let v1Content = """
        # Release Notes
        - Item A
        - Item B
        - Item C
        """
        let v2Content = """
        # Release Notes
        - Item A
        - Item B (updated)
        - Item C
        - Item D
        """

        try UltronArtifactStore.publish(repoRoot: repo, slug: "release-notes", content: v1Content, now: Date(timeIntervalSince1970: 1_700_003_000))
        try UltronArtifactStore.publish(repoRoot: repo, slug: "release-notes", content: v2Content, now: Date(timeIntervalSince1970: 1_700_003_100))

        let diff = try UltronArtifactStore.diff(repoRoot: repo, slug: "release-notes", fromVersion: 1, toVersion: 2)
        XCTAssertEqual(diff.fromVersion, 1)
        XCTAssertEqual(diff.toVersion, 2)
        XCTAssertEqual(diff.addedLines, 2)
        XCTAssertEqual(diff.removedLines, 1)

        XCTAssertTrue(diff.lines.contains(UltronArtifactDiffLine(kind: .context, oldLine: 1, newLine: 1, text: "# Release Notes")))
        XCTAssertTrue(diff.lines.contains(UltronArtifactDiffLine(kind: .removed, oldLine: 3, newLine: nil, text: "- Item B")))
        XCTAssertTrue(diff.lines.contains(UltronArtifactDiffLine(kind: .added, oldLine: nil, newLine: 3, text: "- Item B (updated)")))
        XCTAssertTrue(diff.lines.contains(UltronArtifactDiffLine(kind: .added, oldLine: nil, newLine: 5, text: "- Item D")))

        let unified = diff.unifiedDiffString()
        XCTAssertTrue(unified.contains("--- a/.programa/recaps/release-notes/v1.md"))
        XCTAssertTrue(unified.contains("+++ b/.programa/recaps/release-notes/v2.md"))
        XCTAssertTrue(unified.contains("-- Item B"))
        XCTAssertTrue(unified.contains("+- Item B (updated)"))
        XCTAssertTrue(unified.contains("+- Item D"))

        let workspaceID = UUID()
        let surfaceID = UUID()
        let mobileDiff = diff.toGlobalChatDiff(workspaceID: workspaceID, surfaceID: surfaceID)
        XCTAssertEqual(mobileDiff.workspaceID, workspaceID)
        XCTAssertEqual(mobileDiff.surfaceID, surfaceID)
        XCTAssertEqual(mobileDiff.files.count, 1)
        XCTAssertEqual(mobileDiff.files[0].path, ".programa/recaps/release-notes/v2.md")
        XCTAssertEqual(mobileDiff.files[0].oldPath, ".programa/recaps/release-notes/v1.md")
        XCTAssertEqual(mobileDiff.files[0].status, .modified)
        XCTAssertEqual(mobileDiff.files[0].additions, 2)
        XCTAssertEqual(mobileDiff.files[0].deletions, 1)
        XCTAssertFalse(mobileDiff.files[0].hunks.isEmpty)
        XCTAssertEqual(mobileDiff.files[0].hunks[0].newLineNumbers.count, mobileDiff.files[0].hunks[0].lines.count)
        XCTAssertNotNil(mobileDiff.files[0].revision)

        // Bridge helper on GlobalChatDiffActions returns the same GlobalChatDiff.
        let bridged = GlobalChatDiffActions.artifactDiff(
            repoRoot: repo,
            slug: "release-notes",
            fromVersion: 1,
            toVersion: 2,
            workspaceID: workspaceID,
            surfaceID: surfaceID
        )
        XCTAssertEqual(bridged, mobileDiff)
    }

    func testDiffRejectsIntMinAndOutOfRangeVersionsWithoutTrapping() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try UltronArtifactStore.publish(
            repoRoot: repo,
            slug: "bounds-check",
            content: "# Bounds\n\nVersion 1.\n",
            now: Date(timeIntervalSince1970: 1_700_004_000)
        )

        XCTAssertThrowsError(
            try UltronArtifactStore.diff(repoRoot: repo, slug: "bounds-check", fromVersion: nil, toVersion: Int.min)
        ) { error in
            XCTAssertEqual(error as? UltronArtifactStoreError, .invalidVersionRange(from: 0, to: Int.min))
        }

        XCTAssertThrowsError(
            try UltronArtifactStore.diff(repoRoot: repo, slug: "bounds-check", fromVersion: Int.min, toVersion: 1)
        ) { error in
            XCTAssertEqual(error as? UltronArtifactStoreError, .invalidVersionRange(from: Int.min, to: 1))
        }

        XCTAssertThrowsError(
            try UltronArtifactStore.diff(repoRoot: repo, slug: "bounds-check", fromVersion: nil, toVersion: 0)
        ) { error in
            XCTAssertEqual(error as? UltronArtifactStoreError, .invalidVersionRange(from: 0, to: 0))
        }

        XCTAssertThrowsError(
            try UltronArtifactStore.diff(repoRoot: repo, slug: "bounds-check", fromVersion: 1, toVersion: 99)
        ) { error in
            XCTAssertEqual(error as? UltronArtifactStoreError, .invalidVersionRange(from: 1, to: 99))
        }
    }

    func testSymlinkedVersionAndSpoofedManifestFilenameAreRejected() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let outsideDir = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let secretFile = outsideDir.appendingPathComponent("secret.txt")
        try Data("OUTSIDE_SECRET_TOKEN\n".utf8).write(to: secretFile)

        let fm = FileManager.default

        // 1. Symlinked v1.md pointing outside `.programa/recaps` must be rejected.
        try UltronArtifactStore.publish(
            repoRoot: repo,
            slug: "symlink-slug",
            content: "# Clean\n\nOriginal body.\n",
            now: Date(timeIntervalSince1970: 1_700_005_000)
        )
        let v1URL = UltronArtifactStore.versionURL(repoRoot: repo, slug: "symlink-slug", version: 1)
        try fm.removeItem(at: v1URL)
        try fm.createSymbolicLink(at: v1URL, withDestinationURL: secretFile)

        XCTAssertThrowsError(
            try UltronArtifactStore.read(repoRoot: repo, slug: "symlink-slug", version: 1),
            "Symlinked v1.md must be rejected"
        ) { error in
            if case .unreadableContent = error as? UltronArtifactStoreError {
                // Expected.
            } else {
                XCTFail("Expected .unreadableContent for symlinked v1.md, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try UltronArtifactStore.diff(repoRoot: repo, slug: "symlink-slug", fromVersion: 0, toVersion: 1)
        )

        // 2. Spoofed `manifest.json` filename pointing outside `.programa/recaps` must be rejected.
        try UltronArtifactStore.publish(
            repoRoot: repo,
            slug: "spoof-slug",
            content: "# Spoof\n\nSafe body.\n",
            now: Date(timeIntervalSince1970: 1_700_005_100)
        )
        let manifestURL = UltronArtifactStore.manifestURL(repoRoot: repo, slug: "spoof-slug")
        let manifestText = try String(contentsOf: manifestURL, encoding: .utf8)
        let spoofedText = manifestText.replacingOccurrences(
            of: "\"v1.md\"",
            with: "\"../../../../\(outsideDir.lastPathComponent)/secret.txt\""
        )
        XCTAssertNotEqual(spoofedText, manifestText, "Sanity check that manifest.json was mutated")
        try Data(spoofedText.utf8).write(to: manifestURL, options: .atomic)

        XCTAssertThrowsError(
            try UltronArtifactStore.read(repoRoot: repo, slug: "spoof-slug", version: 1),
            "Spoofed manifest.json filename must be rejected"
        ) { error in
            if case .unreadableContent = error as? UltronArtifactStoreError {
                // Expected.
            } else {
                XCTFail("Expected .unreadableContent for spoofed manifest filename, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try UltronArtifactStore.diff(repoRoot: repo, slug: "spoof-slug", fromVersion: 0, toVersion: 1)
        )
    }

    func testDuplicatePublishRepairsStaleOrMissingLatestMirror() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let body = "# Mirror\n\nAuthoritative content.\n"
        let t1 = Date(timeIntervalSince1970: 1_700_006_000)
        let t2 = Date(timeIntervalSince1970: 1_700_006_100)

        let first = try UltronArtifactStore.publish(repoRoot: repo, slug: "mirror-check", content: body, now: t1)
        let mirrorURL = UltronArtifactStore.latestRecapURL(repoRoot: repo, slug: "mirror-check")

        // Corrupt/stale mirror content; duplicate publish must keep v1 and repair `<slug>.md`.
        try Data("# Stale\n\nOutdated mirror.\n".utf8).write(to: mirrorURL, options: .atomic)
        let afterStale = try UltronArtifactStore.publish(repoRoot: repo, slug: "mirror-check", content: body, now: t2)
        XCTAssertEqual(afterStale, first)
        XCTAssertEqual(try String(contentsOf: mirrorURL, encoding: .utf8), body)

        // Missing mirror; duplicate publish must also recreate `<slug>.md`.
        try FileManager.default.removeItem(at: mirrorURL)
        let afterMissing = try UltronArtifactStore.publish(repoRoot: repo, slug: "mirror-check", content: body, now: t2)
        XCTAssertEqual(afterMissing, first)
        XCTAssertEqual(try String(contentsOf: mirrorURL, encoding: .utf8), body)
    }
}
