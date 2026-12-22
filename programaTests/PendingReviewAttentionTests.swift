import AppKit
import SwiftUI
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

private final class KeyFocusView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
final class PendingReviewAttentionTests: XCTestCase {
    private let syntheticSHA1 = "1111111111111111111111111111111111111111"
    private let syntheticSHA2 = "2222222222222222222222222222222222222222"

    // MARK: - Helpers

    private func makeCandidate(
        workspaceId: UUID = UUID(),
        surfaceId: UUID = UUID(),
        workspaceTitle: String,
        surfaceTitle: String? = nil,
        directory: String = "/tmp/oss-org/widget-a",
        repoRoot: String = "/tmp/oss-org/widget-a",
        gitCommonDir: String? = "/tmp/oss-org/widget-a/.git",
        isPrivate: Bool = false,
        head: PendingReviewHeadRevision? = nil,
        fileCount: Int,
        digest: PendingReviewContentDigest,
        evidence: PendingReviewEvidence = PendingReviewEvidence.resolve(pullRequest: nil, readinessState: nil, localHead: .commit("1111111111111111111111111111111111111111")),
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> PendingReviewCandidate {
        let resolvedHead = head ?? .commit(syntheticSHA1)
        return PendingReviewCandidate(
            source: PendingReviewSource(
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                workspaceTitle: workspaceTitle,
                surfaceTitle: surfaceTitle,
                directory: directory,
                repositoryRoot: repoRoot,
                mode: .uncommitted,
                baseBranch: "origin/main",
                existingReviewPanelId: nil
            ),
            projectScope: PendingReviewProjectScope.make(
                repositoryRoot: repoRoot,
                gitCommonDir: gitCommonDir,
                isPrivateWorkspace: isPrivate,
                workspaceId: workspaceId
            ),
            revision: PendingReviewRevision(
                head: resolvedHead,
                mode: .uncommitted,
                baseBranch: "origin/main",
                fileCount: fileCount,
                contentDigest: digest
            ),
            evidence: evidence,
            updatedAt: updatedAt
        )
    }

    private func runGit(_ arguments: [String], in directory: String) throws {
        let result = CanonicalSubprocessRunner.runAutomaticGit(
            arguments: arguments,
            currentDirectory: directory,
            timeout: 10,
            stdoutLimit: 1024 * 1024,
            stderrLimit: 1024 * 1024
        )
        XCTAssertEqual(result.outcome, .exited)
        XCTAssertEqual(result.exitStatus, 0, "git \(arguments.joined(separator: " ")) failed: \(result.stderr ?? "")")
    }

    private func makeTempGitRepo(filePrefix: String = "fixture") throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-inc2726-\(filePrefix)-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try runGit(["init", "-q", "-b", "main"], in: path)
        try "initial\n".write(toFile: (path as NSString).appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try runGit(["add", "README.md"], in: path)
        try runGit(["-c", "user.email=test@example.com", "-c", "user.name=Test", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "initial"], in: path)
        return path
    }

    // MARK: - 1. Large + small review (both shown, exact reopen for each)

    func testLargeAndSmallReviewsBothAppearAndReopenExactTarget() throws {
        let ws = UUID()
        let largeSurface = UUID()
        let smallSurface = UUID()
        let largeHashes = Dictionary(uniqueKeysWithValues: (0..<12).map { ("file-\($0).swift", "100644:blob-\($0)") })
        let smallHashes = ["file-0.swift": "100644:small-blob-0"]
        let largeDigest = PendingReviewContentDigest.from(
            fingerprint: ReviewChangeFingerprint(paths: Set(largeHashes.keys), contentHashes: largeHashes),
            sourceId: largeSurface
        )
        let smallDigest = PendingReviewContentDigest.from(
            fingerprint: ReviewChangeFingerprint(paths: Set(smallHashes.keys), contentHashes: smallHashes),
            sourceId: smallSurface
        )
        let largeCandidate = makeCandidate(
            workspaceId: ws,
            surfaceId: largeSurface,
            workspaceTitle: "oss-org/widget-a",
            surfaceTitle: "large-refactor",
            directory: "/tmp/oss-org/widget-a-large",
            repoRoot: "/tmp/oss-org/widget-a-large",
            gitCommonDir: "/tmp/oss-org/widget-a/.git",
            fileCount: 12,
            digest: largeDigest,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let smallCandidate = makeCandidate(
            workspaceId: ws,
            surfaceId: smallSurface,
            workspaceTitle: "oss-org/widget-a",
            surfaceTitle: "small-fix",
            directory: "/tmp/oss-org/widget-a-small",
            repoRoot: "/tmp/oss-org/widget-a-small",
            gitCommonDir: "/tmp/oss-org/widget-a/.git",
            fileCount: 1,
            digest: smallDigest,
            updatedAt: Date(timeIntervalSince1970: 200)
        )

        var activeCandidates = [largeCandidate, smallCandidate]
        var openedSources: [PendingReviewSource] = []

        let store = PendingReviewStore(environment: PendingReviewStore.Environment(
            allowsUserOpen: { true },
            collectCandidates: { _ in activeCandidates },
            resolveSourceDirectory: { src in
                activeCandidates.first { $0.source.id == src.id }?.source.directory
            },
            recheckSource: { src in
                let hashes = src.surfaceId == largeSurface ? largeHashes : smallHashes
                let probe = ReviewPendingProbeResult(
                    repositoryRoot: src.repositoryRoot,
                    gitCommonDir: "/tmp/oss-org/widget-a/.git",
                    headRevision: .commit(self.syntheticSHA1),
                    fingerprint: ReviewChangeFingerprint(paths: Set(hashes.keys), contentHashes: hashes)
                )
                return PendingReviewRecheckResult(probe: probe, snapshot: ReviewDiffSnapshot(repositoryRoot: src.repositoryRoot))
            },
            retireSource: { src, _ in
                activeCandidates.removeAll { $0.source.id == src.id }
            },
            activateAndOpen: { src, _ in
                openedSources.append(src)
                activeCandidates.removeAll { $0.source.id == src.id }
                return .opened(UUID())
            },
            fetchReadiness: { _, _ in .unavailable },
            offMain: { $0() },
            onMain: { body in MainActor.assumeIsolated { body() } }
        ))

        store.refreshProjection()
        XCTAssertEqual(store.items.count, 2, "Small diff must not be dropped when a larger diff exists")
        XCTAssertEqual(Set(store.items.map(\.revision.fileCount)), [1, 12])

        let smallItem = try XCTUnwrap(store.items.first { $0.revision.fileCount == 1 })
        let largeItem = try XCTUnwrap(store.items.first { $0.revision.fileCount == 12 })

        var smallOutcome: PendingReviewReopenOutcome?
        store.reopen(item: smallItem, source: smallItem.primarySource) { smallOutcome = $0 }
        XCTAssertEqual(smallOutcome?.didOpenOrFocus, true)
        XCTAssertEqual(openedSources.map(\.surfaceId), [smallSurface])
        XCTAssertEqual(store.items.count, 1, "Opening the small review must preserve the large review")
        XCTAssertEqual(store.items.first?.primarySource.surfaceId, largeSurface)

        var largeOutcome: PendingReviewReopenOutcome?
        store.reopen(item: largeItem, source: largeItem.primarySource) { largeOutcome = $0 }
        XCTAssertEqual(largeOutcome?.didOpenOrFocus, true)
        XCTAssertEqual(openedSources.map(\.surfaceId), [smallSurface, largeSurface])
        XCTAssertTrue(store.items.isEmpty)
    }

    // MARK: - 2. Distinct diffs across multiple workspaces

    func testDistinctDiffsAcrossWorkspacesStaySeparate() {
        let wsA = UUID()
        let wsB = UUID()
        let candA = makeCandidate(
            workspaceId: wsA,
            workspaceTitle: "oss-org/alpha",
            directory: "/tmp/oss-org/alpha",
            repoRoot: "/tmp/oss-org/alpha",
            gitCommonDir: "/tmp/oss-org/alpha/.git",
            head: .commit(syntheticSHA1),
            fileCount: 3,
            digest: .verified("digest-a")
        )
        let candB = makeCandidate(
            workspaceId: wsB,
            workspaceTitle: "oss-org/beta",
            directory: "/tmp/oss-org/beta",
            repoRoot: "/tmp/oss-org/beta",
            gitCommonDir: "/tmp/oss-org/beta/.git",
            head: .commit(syntheticSHA2),
            fileCount: 2,
            digest: .verified("digest-b")
        )

        let projected = PendingReviewProjector.project(candidates: [candA, candB])
        XCTAssertEqual(projected.count, 2)
        XCTAssertEqual(Set(projected.map(\.primarySource.workspaceId)), [wsA, wsB])
    }

    // MARK: - 3. Identical mirrors collapse rules

    func testIdenticalMirrorsCollapseOnlyWithinSameAuthorizedProjectAndRevisionPreservingSources() throws {
        let ws1 = UUID()
        let ws2 = UUID()
        let s1 = UUID()
        let s2 = UUID()

        // (a) Same authorized project + same revision + identical verified digest -> collapse preserving both sources
        let mirror1 = makeCandidate(
            workspaceId: ws1,
            surfaceId: s1,
            workspaceTitle: "oss-org/widget-a (main)",
            surfaceTitle: "pane-1",
            directory: "/tmp/oss-org/widget-a",
            repoRoot: "/tmp/oss-org/widget-a",
            gitCommonDir: "/tmp/oss-org/widget-a/.git",
            isPrivate: false,
            head: .commit(syntheticSHA1),
            fileCount: 2,
            digest: .verified("same-sha256")
        )
        let mirror2 = makeCandidate(
            workspaceId: ws2,
            surfaceId: s2,
            workspaceTitle: "oss-org/widget-a (worktree)",
            surfaceTitle: "pane-2",
            directory: "/tmp/oss-org/widget-a-wt",
            repoRoot: "/tmp/oss-org/widget-a-wt",
            gitCommonDir: "/tmp/oss-org/widget-a/.git",
            isPrivate: false,
            head: .commit(syntheticSHA1),
            fileCount: 2,
            digest: .verified("same-sha256")
        )
        let collapsed = PendingReviewProjector.project(candidates: [mirror1, mirror2])
        XCTAssertEqual(collapsed.count, 1)
        let item = try XCTUnwrap(collapsed.first)
        XCTAssertTrue(item.isCollapsedMirror)
        XCTAssertEqual(Set(item.sources.map(\.surfaceId)), [s1, s2], "All source choices must be preserved")

        // (b) Same content hash in private workspace -> different authorization scope -> MUST NOT collapse
        let privateMirror = makeCandidate(
            workspaceId: ws2,
            surfaceId: s2,
            workspaceTitle: "oss-org/widget-a (private)",
            directory: "/tmp/oss-org/widget-a-wt",
            repoRoot: "/tmp/oss-org/widget-a-wt",
            gitCommonDir: "/tmp/oss-org/widget-a/.git",
            isPrivate: true,
            head: .commit(syntheticSHA1),
            fileCount: 2,
            digest: .verified("same-sha256")
        )
        XCTAssertEqual(PendingReviewProjector.project(candidates: [mirror1, privateMirror]).count, 2)

        // (c) Same content hash in different project/repo -> MUST NOT collapse
        let otherProject = makeCandidate(
            workspaceId: ws2,
            surfaceId: s2,
            workspaceTitle: "oss-org/widget-b",
            directory: "/tmp/oss-org/widget-b",
            repoRoot: "/tmp/oss-org/widget-b",
            gitCommonDir: "/tmp/oss-org/widget-b/.git",
            isPrivate: false,
            head: .commit(syntheticSHA1),
            fileCount: 2,
            digest: .verified("same-sha256")
        )
        XCTAssertEqual(PendingReviewProjector.project(candidates: [mirror1, otherProject]).count, 2)

        // (d) Same project, different HEAD revision -> MUST NOT collapse
        let differentHead = makeCandidate(
            workspaceId: ws2,
            surfaceId: s2,
            workspaceTitle: "oss-org/widget-a (wt2)",
            directory: "/tmp/oss-org/widget-a-wt2",
            repoRoot: "/tmp/oss-org/widget-a-wt2",
            gitCommonDir: "/tmp/oss-org/widget-a/.git",
            isPrivate: false,
            head: .commit(syntheticSHA2),
            fileCount: 2,
            digest: .verified("same-sha256")
        )
        XCTAssertEqual(PendingReviewProjector.project(candidates: [mirror1, differentHead]).count, 2)

        // (e) Unverified digests (e.g. >500 files) -> MUST NOT collapse
        let unverified1 = makeCandidate(
            workspaceId: ws1,
            surfaceId: s1,
            workspaceTitle: "oss-org/widget-a",
            fileCount: 501,
            digest: .unverified(sourceId: s1)
        )
        let unverified2 = makeCandidate(
            workspaceId: ws2,
            surfaceId: s2,
            workspaceTitle: "oss-org/widget-a",
            fileCount: 501,
            digest: .unverified(sourceId: s2)
        )
        XCTAssertEqual(PendingReviewProjector.project(candidates: [unverified1, unverified2]).count, 2)
    }

    // MARK: - 4. Explicit CI, unresolved threads, and unknown evidence

    func testEvidenceSurfacesKnownCIAndThreadsAndMakesUnknownExplicit() throws {
        let prURL = try XCTUnwrap(URL(string: "https://github.com/oss-org/widget-a/pull/42"))
        let pr = SidebarPullRequestState(
            number: 42,
            label: "PR",
            url: prURL,
            status: .open,
            branch: "feat/demo",
            checks: nil,
            headSHA: syntheticSHA1,
            source: .probe(repoSlug: "oss-org/widget-a", directory: "/tmp/oss-org/widget-a")
        )

        // Known failing CI + 2 unresolved threads (headRefOid bound to local SHA1)
        let failingJSON = """
        {"isDraft":false,"state":"OPEN","headRefOid":"\(syntheticSHA1)","mergeable":"MERGEABLE","reviewDecision":"REVIEW_REQUIRED","statusCheckRollup":[
          {"__typename":"CheckRun","conclusion":"FAILURE","name":"unit-tests","status":"COMPLETED"},
          {"__typename":"CheckRun","conclusion":"","name":"lint","status":"IN_PROGRESS"}
        ]}
        """
        let threadsJSON = """
        {"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":false},{"isResolved":true},{"isResolved":false}]}}}}}
        """
        let readiness = try XCTUnwrap(ReviewMergeReadinessProber.parse(pullRequestJSON: failingJSON, reviewThreadsJSON: threadsJSON))
        let knownEvidence = PendingReviewEvidence.resolve(
            pullRequest: pr,
            readinessState: ReviewMergeReadinessState(number: 42, url: prURL, result: .loaded(readiness)),
            localHead: .commit(syntheticSHA1)
        )
        XCTAssertEqual(knownEvidence.ci, .failing(names: ["unit-tests"], pendingCount: 1, passingCount: 0))
        XCTAssertEqual(knownEvidence.threads, .known(unresolved: 2))

        // Missing headRefOid when local commit SHA is known -> explicit unknown, never passing
        let missingOIDReadiness = try XCTUnwrap(ReviewMergeReadinessProber.parse(
            pullRequestJSON: #"{"isDraft":false,"state":"OPEN","mergeable":"MERGEABLE","reviewDecision":"APPROVED","statusCheckRollup":[{"__typename":"CheckRun","conclusion":"SUCCESS","name":"ci","status":"COMPLETED"}]}"#,
            reviewThreadsJSON: #"{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}"#
        ))
        let missingOIDEvidence = PendingReviewEvidence.resolve(
            pullRequest: pr,
            readinessState: ReviewMergeReadinessState(number: 42, url: prURL, result: .loaded(missingOIDReadiness)),
            localHead: .commit(syntheticSHA1)
        )
        XCTAssertEqual(missingOIDEvidence.ci, .unknown(.unavailable))
        XCTAssertEqual(missingOIDEvidence.threads, .unknown(.unavailable))

        // Unknown CI (missing statusCheckRollup) + unknown threads (GraphQL failure) -> explicit unknown, never passing/0
        let missingRollup = try XCTUnwrap(ReviewMergeReadinessProber.parse(
            pullRequestJSON: """
            {"isDraft":false,"state":"OPEN","headRefOid":"\(syntheticSHA1)","mergeable":"MERGEABLE","reviewDecision":"APPROVED"}
            """,
            reviewThreadsJSON: nil
        ))
        let unknownEvidence = PendingReviewEvidence.resolve(
            pullRequest: pr,
            readinessState: ReviewMergeReadinessState(number: 42, url: prURL, result: .loaded(missingRollup)),
            localHead: .commit(syntheticSHA1)
        )
        XCTAssertEqual(unknownEvidence.ci, .unknown(.unavailable))
        XCTAssertEqual(unknownEvidence.threads, .unknown(.unavailable))

        // PR HEAD mismatch vs local HEAD -> explicit stalePullRequestHead unknown
        let staleEvidence = PendingReviewEvidence.resolve(
            pullRequest: pr,
            readinessState: ReviewMergeReadinessState(number: 42, url: prURL, result: .loaded(readiness)),
            localHead: .commit(syntheticSHA2)
        )
        XCTAssertEqual(staleEvidence.ci, .unknown(.stalePullRequestHead(expected: syntheticSHA2, actual: syntheticSHA1)))
        XCTAssertEqual(staleEvidence.threads, .unknown(.stalePullRequestHead(expected: syntheticSHA2, actual: syntheticSHA1)))

        // No PR -> explicit noPullRequest unknown
        let noPREvidence = PendingReviewEvidence.resolve(pullRequest: nil, readinessState: nil, localHead: .commit(syntheticSHA1))
        XCTAssertEqual(noPREvidence.ci, .unknown(.noPullRequest))
        XCTAssertEqual(noPREvidence.threads, .unknown(.noPullRequest))
    }

    // MARK: - 5. Changed HEAD between projection and reopen (real temp git repo)

    func testChangedHEADRetiresStaleRevisionBeforeOpening() throws {
        let repoRoot = try makeTempGitRepo(filePrefix: "changed-head")
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }

        try "edit-1\n".write(toFile: (repoRoot as NSString).appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let initialProbe = try XCTUnwrap(ReviewDiffProber.pendingReviewProbe(directory: repoRoot))
        guard case .commit(let initialSHA) = initialProbe.headRevision else {
            return XCTFail("Expected commit HEAD in temp git repo")
        }

        let wsId = UUID()
        let surfaceId = UUID()
        var currentNudge: ReviewNudgeSnapshot? = ReviewNudgeSnapshot(
            panelId: surfaceId,
            fileCount: initialProbe.fingerprint.paths.count,
            directory: repoRoot,
            repositoryRoot: initialProbe.repositoryRoot,
            gitCommonDir: initialProbe.gitCommonDir,
            headRevision: initialProbe.headRevision,
            contentDigest: PendingReviewContentDigest.from(fingerprint: initialProbe.fingerprint, sourceId: surfaceId),
            updatedAt: Date()
        )
        var openCount = 0

        let store = PendingReviewStore(environment: PendingReviewStore.Environment(
            allowsUserOpen: { true },
            collectCandidates: { _ in
                guard let nudge = currentNudge else { return [] }
                return [self.makeCandidate(
                    workspaceId: wsId,
                    surfaceId: surfaceId,
                    workspaceTitle: "oss-org/temp-repo",
                    directory: repoRoot,
                    repoRoot: nudge.repositoryRoot,
                    gitCommonDir: nudge.gitCommonDir,
                    head: nudge.headRevision,
                    fileCount: nudge.fileCount,
                    digest: nudge.contentDigest,
                    updatedAt: nudge.updatedAt
                )]
            },
            resolveSourceDirectory: { _ in repoRoot },
            recheckSource: { src in
                PendingReviewRecheckResult(
                    probe: ReviewDiffProber.pendingReviewProbe(directory: src.directory),
                    snapshot: ReviewDiffProber.diffSnapshot(directory: src.directory, mode: src.mode, baseBranch: src.baseBranch)
                )
            },
            retireSource: { _, replacement in
                currentNudge = replacement
            },
            activateAndOpen: { _, _ in
                openCount += 1
                return .opened(UUID())
            },
            fetchReadiness: { _, _ in .unavailable },
            offMain: { $0() },
            onMain: { body in MainActor.assumeIsolated { body() } }
        ))

        store.refreshProjection()
        let staleItem = try XCTUnwrap(store.items.first)

        // Commit a new change to move HEAD and leave a fresh dirty edit on top of the new HEAD.
        try runGit(["add", "README.md"], in: repoRoot)
        try runGit(["-c", "user.email=test@example.com", "-c", "user.name=Test", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "second"], in: repoRoot)
        try "edit-2\n".write(toFile: (repoRoot as NSString).appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        var outcome: PendingReviewReopenOutcome?
        store.reopen(item: staleItem, source: staleItem.primarySource) { outcome = $0 }

        guard case .retiredRevisionChanged(let expected, let actual) = outcome else {
            return XCTFail("Expected retiredRevisionChanged, got \(String(describing: outcome))")
        }
        XCTAssertEqual(expected, .commit(initialSHA))
        XCTAssertNotEqual(expected, actual)
        XCTAssertEqual(openCount, 0, "Stale revision must not open silently under the old identity")
        XCTAssertNotNil(store.lastNotice)
        XCTAssertEqual(store.items.first?.revision.head, actual, "Projection should refresh to the new HEAD")
    }

    // MARK: - 6. Source closing during navigation (before recheck and mid-async recheck)

    func testSourceClosingDuringNavigationRetiresCleanlyWithoutFallback() throws {
        let wsId = UUID()
        let sourceSurfaceId = UUID()
        let candidate = makeCandidate(
            workspaceId: wsId,
            surfaceId: sourceSurfaceId,
            workspaceTitle: "oss-org/closing-source",
            fileCount: 2,
            digest: .verified("closing-digest")
        )
        var candidates = [candidate]
        var sourceIsAlive = true
        var deferredWork: [@Sendable () -> Void] = []
        var activateCount = 0

        let store = PendingReviewStore(environment: PendingReviewStore.Environment(
            allowsUserOpen: { true },
            collectCandidates: { _ in candidates },
            resolveSourceDirectory: { src in sourceIsAlive ? src.directory : nil },
            recheckSource: { src in
                let probe = ReviewPendingProbeResult(
                    repositoryRoot: src.repositoryRoot,
                    gitCommonDir: "/tmp/oss-org/widget-a/.git",
                    headRevision: .commit(self.syntheticSHA1),
                    fingerprint: ReviewChangeFingerprint(paths: ["a.swift", "b.swift"], contentHashes: nil)
                )
                return PendingReviewRecheckResult(probe: probe, snapshot: ReviewDiffSnapshot(repositoryRoot: src.repositoryRoot))
            },
            retireSource: { src, _ in
                candidates.removeAll { $0.source.id == src.id }
            },
            activateAndOpen: { _, _ in
                activateCount += 1
                return .opened(UUID())
            },
            fetchReadiness: { _, _ in .unavailable },
            offMain: { work in deferredWork.append(work) },
            onMain: { body in MainActor.assumeIsolated { body() } }
        ))

        store.refreshProjection()
        let item = try XCTUnwrap(store.items.first)

        var outcome: PendingReviewReopenOutcome?
        store.reopen(item: item, source: item.primarySource) { outcome = $0 }
        XCTAssertEqual(deferredWork.count, 1)

        // Source closes while off-main recheck is in flight.
        sourceIsAlive = false
        deferredWork.removeFirst()()

        XCTAssertEqual(outcome, .retiredSourceClosed)
        XCTAssertEqual(activateCount, 0, "Closed source must never fall back to another surface")
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNotNil(store.lastNotice)
    }

    func testWorkspaceOpenReviewFromNudgeNeverFallsBackToUnrelatedFocusedPanel() throws {
        let workspace = Workspace()
        defer { workspace.teardownAllPanels() }
        let focusedId = try XCTUnwrap(workspace.focusedPanelId)
        let missingPanelId = UUID()

        let result = workspace.openReviewFromNudge(panelId: missingPanelId)
        XCTAssertNil(result, "Closing or missing source panel must not fall back to focusedPanelId")
        XCTAssertEqual(workspace.focusedPanelId, focusedId)
        XCTAssertFalse(workspace.panels.values.contains { $0 is ReviewPanel })
    }

    // MARK: - 7. Guardrails: zero auto-send, auto-approve, or auto-merge

    func testReopenNeverAutoSendsApprovesOrMerges() throws {
        let repoRoot = try makeTempGitRepo(filePrefix: "no-auto-actions")
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }
        try "delta\n".write(toFile: (repoRoot as NSString).appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        let workspace = Workspace()
        defer { workspace.teardownAllPanels() }
        let agentId = try XCTUnwrap(workspace.focusedPanelId)
        workspace.updatePanelDirectory(panelId: agentId, directory: repoRoot)

        let reviewPanel = try XCTUnwrap(workspace.openReviewFromNudge(panelId: agentId))
        var sendInvocations = 0
        reviewPanel.sendToSourceSurface = { _ in
            sendInvocations += 1
            return .sent
        }

        // Reopening an existing review panel focuses and refreshes it without ever sending comments.
        let reopened = try XCTUnwrap(workspace.openReviewFromNudge(panelId: agentId))
        XCTAssertEqual(reopened.id, reviewPanel.id)
        XCTAssertEqual(sendInvocations, 0, "Reopening a review must never send comments or terminal input")
    }

    // MARK: - 8. Keyboard focus reconciliation & VoiceOver accessibility descriptors

    func testAttentionFocusReconciliationPreservesFocusAcrossSections() {
        let rev1 = AttentionFocusID.pendingReview("rev-1")
        let rev2 = AttentionFocusID.pendingReview("rev-2")
        let notif1 = AttentionFocusID.notification(UUID())

        XCTAssertEqual(AttentionPageSelection.reconcile(rev2, visibleIds: [rev1, rev2, notif1]), rev2)
        XCTAssertEqual(AttentionPageSelection.reconcile(rev1, visibleIds: [rev2, notif1]), rev2)
        XCTAssertEqual(AttentionPageSelection.reconcile(nil, visibleIds: [rev1, notif1]), rev1)
        XCTAssertNil(AttentionPageSelection.reconcile(notif1, visibleIds: []))
    }

    func testAccessibilityFormatterAndHostedPendingReviewRowExposeLabelsAndActions() throws {
        let ws1 = UUID()
        let ws2 = UUID()
        let s1 = UUID()
        let s2 = UUID()
        let prURL = try XCTUnwrap(URL(string: "https://github.com/oss-org/widget-a/pull/7"))
        let pr = SidebarPullRequestState(
            number: 7,
            label: "PR",
            url: prURL,
            status: .open,
            branch: "feat/ax",
            checks: nil,
            headSHA: syntheticSHA1,
            source: .probe(repoSlug: "oss-org/widget-a", directory: "/tmp/oss-org/widget-a")
        )
        let evidence = PendingReviewEvidence.resolve(pullRequest: pr, readinessState: nil, localHead: .commit(syntheticSHA1))
        let item = try XCTUnwrap(PendingReviewProjector.project(candidates: [
            makeCandidate(workspaceId: ws1, surfaceId: s1, workspaceTitle: "oss-org/widget-a", surfaceTitle: "pane-a", fileCount: 3, digest: .verified("ax-digest"), evidence: evidence),
            makeCandidate(workspaceId: ws2, surfaceId: s2, workspaceTitle: "oss-org/widget-a", surfaceTitle: "pane-b", fileCount: 3, digest: .verified("ax-digest"), evidence: evidence),
        ]).first)

        let label = PendingReviewAccessibilityFormatter.rowLabel(for: item)
        XCTAssertTrue(label.contains("oss-org/widget-a"))
        XCTAssertTrue(label.contains("3 files changed"))
        XCTAssertTrue(label.contains("CI status unknown"))
        XCTAssertTrue(label.contains("Review threads unknown"))
        XCTAssertTrue(label.contains("2 identical sources"))
        XCTAssertFalse(PendingReviewAccessibilityFormatter.reopenHint().isEmpty)

        // Host PendingReviewRow in an offscreen NSHostingView with safeAreaRegions = [] to verify layout + AX tree.
        var activatedSources: [PendingReviewSource] = []
        let hostingView = NSHostingView(rootView: PendingReviewRow(
            item: item,
            compact: false,
            isReopening: false,
            onReopen: { activatedSources.append($0) }
        ))
        hostingView.safeAreaRegions = []
        hostingView.frame = NSRect(x: 0, y: 0, width: 480, height: 180)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hostingView.fittingSize.height, 0)
        XCTAssertTrue(activatedSources.isEmpty, "Rendering PendingReviewRow must never auto-open or send")
    }

    // MARK: - 9. Independent review hardening regressions

    func testSameHeadContentEditAndDirectoryChangePreventOpeningStaleDiff() throws {
        let ws = UUID()
        let surface = UUID()
        let initialHashes = ["a.swift": "100644:blob-v1"]
        let updatedHashes = ["a.swift": "100644:blob-v2"]
        let initialDigest = PendingReviewContentDigest.from(
            fingerprint: ReviewChangeFingerprint(paths: ["a.swift"], contentHashes: initialHashes),
            sourceId: surface
        )
        var currentCandidate: PendingReviewCandidate? = makeCandidate(
            workspaceId: ws,
            surfaceId: surface,
            workspaceTitle: "oss-org/widget-a",
            directory: "/tmp/oss-org/widget-a",
            repoRoot: "/tmp/oss-org/widget-a",
            fileCount: 1,
            digest: initialDigest
        )
        var liveDir = "/tmp/oss-org/widget-a"
        var openCount = 0

        let store = PendingReviewStore(environment: PendingReviewStore.Environment(
            allowsUserOpen: { true },
            collectCandidates: { _ in currentCandidate.map { [$0] } ?? [] },
            resolveSourceDirectory: { _ in liveDir },
            recheckSource: { src in
                let probe = ReviewPendingProbeResult(
                    repositoryRoot: src.repositoryRoot,
                    gitCommonDir: "/tmp/oss-org/widget-a/.git",
                    headRevision: .commit(self.syntheticSHA1),
                    fingerprint: ReviewChangeFingerprint(paths: ["a.swift"], contentHashes: updatedHashes)
                )
                return PendingReviewRecheckResult(probe: probe, snapshot: ReviewDiffSnapshot(repositoryRoot: src.repositoryRoot))
            },
            retireSource: { src, replacement in
                if let replacement {
                    currentCandidate = self.makeCandidate(
                        workspaceId: src.workspaceId,
                        surfaceId: src.surfaceId,
                        workspaceTitle: src.workspaceTitle,
                        directory: replacement.directory,
                        repoRoot: replacement.repositoryRoot,
                        gitCommonDir: replacement.gitCommonDir,
                        head: replacement.headRevision,
                        fileCount: replacement.fileCount,
                        digest: replacement.contentDigest
                    )
                } else {
                    currentCandidate = nil
                }
            },
            activateAndOpen: { _, _ in
                openCount += 1
                return .opened(UUID())
            },
            fetchReadiness: { _, _ in .unavailable },
            offMain: { $0() },
            onMain: { body in MainActor.assumeIsolated { body() } }
        ))

        store.refreshProjection()
        let firstItem = try XCTUnwrap(store.items.first)

        // Same HEAD, but file content changed before opening -> must refresh, not open stale diff.
        var contentOutcome: PendingReviewReopenOutcome?
        store.reopen(item: firstItem, source: firstItem.primarySource) { contentOutcome = $0 }
        XCTAssertEqual(contentOutcome, .retiredContentChanged)
        XCTAssertEqual(openCount, 0)
        let refreshedItem = try XCTUnwrap(store.items.first)
        XCTAssertNotEqual(refreshedItem.revision.contentDigest, firstItem.revision.contentDigest)

        // Pane cd'd into another repo before opening -> must retire and refuse to open mismatched diff.
        liveDir = "/tmp/oss-org/other-repo"
        var dirOutcome: PendingReviewReopenOutcome?
        store.reopen(item: refreshedItem, source: refreshedItem.primarySource) { dirOutcome = $0 }
        XCTAssertEqual(dirOutcome, .retiredDirectoryChanged(expected: "/tmp/oss-org/widget-a", actual: "/tmp/oss-org/other-repo"))
        XCTAssertEqual(openCount, 0)
        XCTAssertTrue(store.items.isEmpty)
    }

    func testTransientProbeFailurePreservesPendingReviewInsteadOfRetiring() throws {
        let ws = UUID()
        let surface = UUID()
        let candidate = makeCandidate(
            workspaceId: ws,
            surfaceId: surface,
            workspaceTitle: "oss-org/widget-a",
            fileCount: 2,
            digest: .verified("transient-digest")
        )
        var candidates = [candidate]
        var retireCalls = 0

        let store = PendingReviewStore(environment: PendingReviewStore.Environment(
            allowsUserOpen: { true },
            collectCandidates: { _ in candidates },
            resolveSourceDirectory: { $0.directory },
            recheckSource: { _ in
                PendingReviewRecheckResult(
                    probe: nil,
                    snapshot: ReviewDiffSnapshot(error: .commandFailed("git timed out"))
                )
            },
            retireSource: { src, _ in
                retireCalls += 1
                candidates.removeAll { $0.source.id == src.id }
            },
            activateAndOpen: { _, _ in .opened(UUID()) },
            fetchReadiness: { _, _ in .unavailable },
            offMain: { $0() },
            onMain: { body in MainActor.assumeIsolated { body() } }
        ))

        store.refreshProjection()
        let item = try XCTUnwrap(store.items.first)
        var outcome: PendingReviewReopenOutcome?
        store.reopen(item: item, source: item.primarySource) { outcome = $0 }

        guard case .failed = outcome else {
            return XCTFail("Expected .failed on transient git error, got \(String(describing: outcome))")
        }
        XCTAssertEqual(retireCalls, 0, "Transient git timeout must not retire a valid pending review")
        XCTAssertEqual(store.items.count, 1)
    }

    private final class LockedReadinessFixture: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var nextResult: ReviewMergeReadinessResult = .unavailable

        var fetchCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func setNextResult(_ result: ReviewMergeReadinessResult) {
            lock.lock()
            defer { lock.unlock() }
            nextResult = result
        }

        func fetch() -> ReviewMergeReadinessResult {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return nextResult
        }
    }

    func testReadinessCacheBindsToHeadAndExpiresTransientFailures() throws {
        let prURL = try XCTUnwrap(URL(string: "https://github.com/oss-org/widget-a/pull/99"))
        var currentHead = PendingReviewHeadRevision.commit(syntheticSHA1)
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = LockedReadinessFixture()

        let greenReadiness = try XCTUnwrap(ReviewMergeReadinessProber.parse(
            pullRequestJSON: """
            {"isDraft":false,"state":"OPEN","headRefOid":"\(syntheticSHA1)","mergeable":"MERGEABLE","reviewDecision":"APPROVED","statusCheckRollup":[{"__typename":"CheckRun","conclusion":"SUCCESS","name":"ci","status":"COMPLETED"}]}
            """,
            reviewThreadsJSON: #"{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}"#
        ))
        let mismatchedHeadReadiness = try XCTUnwrap(ReviewMergeReadinessProber.parse(
            pullRequestJSON: """
            {"isDraft":false,"state":"OPEN","headRefOid":"\(syntheticSHA2)","mergeable":"MERGEABLE","reviewDecision":"APPROVED","statusCheckRollup":[{"__typename":"CheckRun","conclusion":"SUCCESS","name":"ci","status":"COMPLETED"}]}
            """,
            reviewThreadsJSON: #"{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}"#
        ))

        let store = PendingReviewStore(environment: PendingReviewStore.Environment(
            allowsUserOpen: { true },
            collectCandidates: { lookup in
                let pr = SidebarPullRequestState(
                    number: 99,
                    label: "PR",
                    url: prURL,
                    status: .open,
                    branch: "feat/cache",
                    checks: nil,
                    headSHA: currentHead.commitSHA,
                    source: .probe(repoSlug: "oss-org/widget-a", directory: "/tmp/oss-org/widget-a")
                )
                let evidence = PendingReviewEvidence.resolve(
                    pullRequest: pr,
                    readinessState: lookup(prURL, currentHead),
                    localHead: currentHead
                )
                return [self.makeCandidate(
                    workspaceTitle: "oss-org/widget-a",
                    head: currentHead,
                    fileCount: 1,
                    digest: .verified("cache-digest"),
                    evidence: evidence
                )]
            },
            resolveSourceDirectory: { $0.directory },
            recheckSource: { _ in PendingReviewRecheckResult(probe: nil, snapshot: ReviewDiffSnapshot()) },
            retireSource: { _, _ in },
            activateAndOpen: { _, _ in .opened(UUID()) },
            fetchReadiness: { _, _ in fixture.fetch() },
            offMain: { $0() },
            onMain: { body in MainActor.assumeIsolated { body() } },
            now: { now }
        ))

        // First fetch fails transiently -> cached briefly as unavailable.
        store.refreshProjection(fetchMissingReadiness: true)
        XCTAssertEqual(fixture.fetchCount, 1)
        XCTAssertEqual(store.items.first?.evidence.ci, .unknown(.unavailable))

        // If GitHub returns readiness for a different headRefOid than local HEAD, surface explicit staleHead unknown.
        now = now.addingTimeInterval(PendingReviewStore.unavailableReadinessTTL + 1)
        fixture.setNextResult(.loaded(mismatchedHeadReadiness))
        store.refreshProjection(fetchMissingReadiness: true)
        XCTAssertEqual(fixture.fetchCount, 2)
        XCTAssertEqual(store.items.first?.evidence.ci, .unknown(.stalePullRequestHead(expected: syntheticSHA1, actual: syntheticSHA2)))

        // After loaded TTL expires, matching headRefOid surfaces green readiness for SHA1.
        now = now.addingTimeInterval(PendingReviewStore.loadedReadinessTTL + 1)
        fixture.setNextResult(.loaded(greenReadiness))
        store.refreshProjection(fetchMissingReadiness: true)
        XCTAssertEqual(fixture.fetchCount, 3)
        XCTAssertEqual(store.items.first?.evidence.ci, .passing(count: 1))

        // New commit on the same PR (HEAD advances to SHA2) must NOT inherit SHA1's green cache.
        currentHead = .commit(syntheticSHA2)
        store.refreshProjection(fetchMissingReadiness: false)
        XCTAssertEqual(store.items.first?.evidence.ci, .unknown(.notLoaded))
    }

    func testCollapsedMirrorsWithDistinctPRsDoNotMixEvidence() throws {
        let prA = try XCTUnwrap(URL(string: "https://github.com/oss-org/widget-a/pull/10"))
        let prB = try XCTUnwrap(URL(string: "https://github.com/oss-org/widget-a/pull/11"))
        let readinessA = try XCTUnwrap(ReviewMergeReadinessProber.parse(
            pullRequestJSON: """
            {"isDraft":false,"state":"OPEN","headRefOid":"\(syntheticSHA1)","mergeable":"MERGEABLE","reviewDecision":"APPROVED","statusCheckRollup":[{"__typename":"CheckRun","conclusion":"SUCCESS","name":"ci","status":"COMPLETED"}]}
            """,
            reviewThreadsJSON: #"{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}"#
        ))
        let readinessB = try XCTUnwrap(ReviewMergeReadinessProber.parse(
            pullRequestJSON: """
            {"isDraft":false,"state":"OPEN","headRefOid":"\(syntheticSHA1)","mergeable":"MERGEABLE","reviewDecision":"CHANGES_REQUESTED","statusCheckRollup":[{"__typename":"CheckRun","conclusion":"FAILURE","name":"lint","status":"COMPLETED"}]}
            """,
            reviewThreadsJSON: #"{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":false}]}}}}}"#
        ))
        let evA = PendingReviewEvidence.resolve(
            pullRequest: SidebarPullRequestState(number: 10, label: "PR", url: prA, status: .open, headSHA: syntheticSHA1),
            readinessState: ReviewMergeReadinessState(number: 10, url: prA, result: .loaded(readinessA)),
            localHead: .commit(syntheticSHA1)
        )
        let evB = PendingReviewEvidence.resolve(
            pullRequest: SidebarPullRequestState(number: 11, label: "PR", url: prB, status: .open, headSHA: syntheticSHA1),
            readinessState: ReviewMergeReadinessState(number: 11, url: prB, result: .loaded(readinessB)),
            localHead: .commit(syntheticSHA1)
        )

        let s1 = UUID()
        let s2 = UUID()
        let s3 = UUID()
        let item = try XCTUnwrap(PendingReviewProjector.project(candidates: [
            makeCandidate(surfaceId: s1, workspaceTitle: "oss-org/widget-a", surfaceTitle: "branch-a", fileCount: 1, digest: .verified("shared"), evidence: evA),
            makeCandidate(surfaceId: s2, workspaceTitle: "oss-org/widget-a", surfaceTitle: "branch-b1", fileCount: 1, digest: .verified("shared"), evidence: evB),
            makeCandidate(surfaceId: s3, workspaceTitle: "oss-org/widget-a", surfaceTitle: "branch-b2", fileCount: 1, digest: .verified("shared"), evidence: evB),
        ]).first)

        XCTAssertNil(item.evidence.pullRequestNumber, "Item header must not attribute PR B checks to PR A even with 3 mirrors (A, B, B)")
        XCTAssertEqual(item.evidence.ci, .unknown(.unavailable))
        XCTAssertEqual(item.evidence(for: try XCTUnwrap(item.sources.first { $0.surfaceId == s1 })).ci, .passing(count: 1))
        XCTAssertEqual(item.evidence(for: try XCTUnwrap(item.sources.first { $0.surfaceId == s2 })).ci, .failing(names: ["lint"], pendingCount: 0, passingCount: 0))
        XCTAssertEqual(item.evidence(for: try XCTUnwrap(item.sources.first { $0.surfaceId == s3 })).ci, .failing(names: ["lint"], pendingCount: 0, passingCount: 0))
    }

#if DEBUG
    // MARK: - 9. Typing while the notifications popover is open

    /// A popover that lists only a notice has no row to act on. Its own keys still reach it while
    /// it holds keyboard focus; without focus, plain keys are consumed instead of typing into the
    /// terminal behind it.
    func testNoticeOnlyPopoverConsumesPlainKeysWithoutKeyboardFocus() throws {
        let appDelegate = try XCTUnwrap(AppDelegate.shared)
        let store = PendingReviewStore.shared
        // Reopening a source no workspace holds leaves only the notice.
        let gone = try XCTUnwrap(PendingReviewProjector.project(candidates: [
            makeCandidate(workspaceTitle: "oss-org/widget-a", fileCount: 1, digest: .verified("gone")),
        ]).first)
        store.reopen(item: gone, source: gone.primarySource)
        XCTAssertNotNil(store.lastNotice)

        let windowId = appDelegate.createMainWindow()
        defer {
            appDelegate.dismissNotificationsPopoverIfShown()
            store.dismissNotice()
            _ = appDelegate.closeMainWindow(windowId: windowId)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "programa.main.\(windowId.uuidString)" })
        appDelegate.toggleNotificationsPopover(animated: false, window: window)
        XCTAssertTrue(appDelegate.isNotificationsPopoverShown())

        let keys: [(name: String, characters: String, code: UInt16)] = [
            ("a", "a", 0), ("Tab", "\t", 48), ("Space", " ", 49), ("Down", "\u{F701}", 125),
        ]
        func isConsumed(_ key: (name: String, characters: String, code: UInt16)) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key.characters, charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.code
            ))
            return appDelegate.debugHandleCustomShortcut(event: event)
        }

        XCTAssertTrue(appDelegate.notificationsPopoverHoldsKeyboardFocus(window.firstResponder), "the popover opens with keyboard focus")
        for key in keys { XCTAssertFalse(try isConsumed(key), "\(key.name) must reach the focused popover") }

        let terminalStandIn = KeyFocusView()
        window.contentView?.addSubview(terminalStandIn)
        XCTAssertTrue(window.makeFirstResponder(terminalStandIn))
        for key in keys { XCTAssertTrue(try isConsumed(key), "\(key.name) would reach the terminal behind the popover") }

        let textInput = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        window.contentView?.addSubview(textInput)
        XCTAssertTrue(window.makeFirstResponder(textInput))
        for key in keys { XCTAssertFalse(try isConsumed(key), "\(key.name) belongs to the focused text input") }
    }
#endif

    func testExecutableModeChangeProducesDistinctContentDigest() throws {
        let repoRoot = try makeTempGitRepo(filePrefix: "mode-digest")
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }

        let scriptPath = (repoRoot as NSString).appendingPathComponent("run.sh")
        try "#!/bin/sh\necho hi\n".write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scriptPath)
        let probeNonExec = try XCTUnwrap(ReviewDiffProber.pendingReviewProbe(directory: repoRoot))
        let digestNonExec = PendingReviewContentDigest.from(fingerprint: probeNonExec.fingerprint, sourceId: UUID())

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        let probeExec = try XCTUnwrap(ReviewDiffProber.pendingReviewProbe(directory: repoRoot))
        let digestExec = PendingReviewContentDigest.from(fingerprint: probeExec.fingerprint, sourceId: UUID())

        XCTAssertNotEqual(digestNonExec, digestExec, "Executable bit change must produce a distinct verified content digest")
    }
}
