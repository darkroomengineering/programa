import SwiftUI
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class ReviewPanelRowPlannerTests: XCTestCase {
    func testCommentAdmissionRejectsInvalidAndOversizedDraftsWithoutMutation() throws {
        let panel = ReviewPanel(workspaceId: UUID(), sourceSurfaceId: UUID(), directory: "/tmp", mode: .uncommitted, baseBranch: "main")
        let valid = try panel.addComment(filePath: "App.swift", startLine: 0, text: "Deletion anchor")
        XCTAssertThrowsError(try panel.addComment(filePath: "", startLine: 1, text: "Draft"))
        XCTAssertThrowsError(try panel.addComment(filePath: "App.swift", startLine: -1, text: "Draft"))
        XCTAssertThrowsError(try panel.addComment(filePath: "App.swift", startLine: 3, endLine: 2, text: "Draft"))
        XCTAssertThrowsError(try panel.addComment(filePath: "App.swift", startLine: 1, text: "  "))
        XCTAssertThrowsError(try panel.addComment(filePath: String(repeating: "a", count: SessionPersistencePolicy.maxPathStringBytes + 1), startLine: 1, text: "Draft"))
        XCTAssertThrowsError(try panel.addComment(filePath: "App.swift", startLine: 1, text: String(repeating: "é", count: SessionPersistencePolicy.maxMetadataStringBytes / 2 + 1)))
        XCTAssertEqual(panel.comments, [valid])
        let boundary = try panel.addComment(filePath: "App.swift", startLine: 1, text: String(repeating: "a", count: SessionPersistencePolicy.maxMetadataStringBytes))
        XCTAssertTrue(boundary.isValidForPersistence)
    }

    func testCommentAdmissionRejectsAtCountLimitAndAllowsRetryAfterRemoval() throws {
        let panel = ReviewPanel(workspaceId: UUID(), sourceSurfaceId: UUID(), directory: "/tmp", mode: .uncommitted, baseBranch: "main")
        for _ in 0..<SessionPersistencePolicy.maxReviewCommentsPerPanel {
            try panel.addComment(filePath: "App.swift", startLine: 1, text: "Draft")
        }
        XCTAssertThrowsError(try panel.addComment(filePath: "App.swift", startLine: 1, text: "Retry later"))
        XCTAssertEqual(panel.comments.count, SessionPersistencePolicy.maxReviewCommentsPerPanel)
        panel.removeComment(id: try XCTUnwrap(panel.comments.first).id)
        XCTAssertNoThrow(try panel.addComment(filePath: "App.swift", startLine: 1, text: "Retry later"))
    }

    func testFailedCommentDispatchRetainsDraftsAndCanBeRetried() throws {
        let panel = ReviewPanel(workspaceId: UUID(), sourceSurfaceId: UUID(), directory: "/tmp", mode: .uncommitted, baseBranch: "main")
        let comment = try panel.addComment(filePath: "App.swift", startLine: 1, text: "Please fix this")

        XCTAssertEqual(panel.sendPendingComments(), .failure(.sourceUnavailable), "A missing callback must not discard comments")
        XCTAssertEqual(panel.comments, [comment])
        XCTAssertEqual(panel.commentDeliveryFailure, .sourceUnavailable)
        panel.sendToSourceSurface = { _ in .failed(.sourceUnavailable) }
        XCTAssertEqual(panel.sendPendingComments(), .failure(.sourceUnavailable))
        XCTAssertEqual(panel.comments, [comment])
        let hold = PersonPromptHold(kind: .permission, ageMs: 1_200)
        panel.sendToSourceSurface = { _ in .failed(.awaitingApproval(hold)) }
        XCTAssertEqual(panel.sendPendingComments(), .failure(.awaitingApproval(hold)))
        XCTAssertEqual(panel.comments, [comment])
        XCTAssertEqual(panel.commentDeliveryFailure, .awaitingApproval(hold))

        var dispatchedText = ""
        panel.sendToSourceSurface = { text in
            dispatchedText = text
            return .sent
        }
        XCTAssertEqual(panel.sendPendingComments(), .success(1))
        XCTAssertTrue(dispatchedText.contains(comment.text))
        XCTAssertTrue(panel.comments.isEmpty)
        XCTAssertNil(panel.commentDeliveryFailure)
        panel.sendToSourceSurface = nil
        XCTAssertEqual(panel.sendPendingComments(), .success(0), "Empty review remains a successful no-op")
    }

    func testCommentsStayPendingWhileTheSourceAgentWaitsOnAnApprovalPrompt() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: ApprovalGuardSettings.enabledKey)
        defer {
            if let previous { defaults.set(previous, forKey: ApprovalGuardSettings.enabledKey) }
            else { defaults.removeObject(forKey: ApprovalGuardSettings.enabledKey) }
        }
        defaults.set(true, forKey: ApprovalGuardSettings.enabledKey)

        let workspace = Workspace()
        defer { workspace.teardownAllPanels() }
        let source = try XCTUnwrap(workspace.focusedPanelId)
        let root = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }
        workspace.updatePanelDirectory(panelId: source, directory: root)
        let panel = ReviewPanel(workspaceId: workspace.id, sourceSurfaceId: source, directory: root, mode: .uncommitted, baseBranch: "main")
        panel.sendToSourceSurface = workspace.makeReviewSendClosure(for: panel)
        let comment = try panel.addComment(filePath: "App.swift", startLine: 1, text: "Please fix this")
        try XCTUnwrap(workspace.terminalPanel(for: source)).surface.noteAgentPrompt(.permission, isBlocked: true)

        guard case .failure(.awaitingApproval(let hold)) = panel.sendPendingComments() else {
            return XCTFail("Comments must not be pasted into an approval prompt")
        }
        XCTAssertEqual(hold.kind, .permission)
        XCTAssertEqual(panel.comments, [comment])
        XCTAssertEqual(panel.commentDeliveryFailure, .awaitingApproval(hold))

        defaults.set(false, forKey: ApprovalGuardSettings.enabledKey)
        XCTAssertEqual(panel.sendPendingComments(), .success(1), "With the protection off, delivery proceeds as before")
        XCTAssertNil(panel.commentDeliveryFailure)
        XCTAssertTrue(panel.comments.isEmpty)
    }

    func testRestoredCommentsSurviveFreshDiffAndRevalidateAnchors() throws {
        let comment = ReviewComment(filePath: "App.swift", startLine: 1, text: "Keep this draft")
        let snapshot = SessionReviewPanelSnapshot(sourceSurfaceId: UUID(), mode: "uncommitted", baseBranch: "main", comments: [comment])
        let restored = try JSONDecoder().decode(SessionReviewPanelSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(restored.comments, [comment])
        let root = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let panel = ReviewPanel(workspaceId: UUID(), sourceSurfaceId: restored.sourceSurfaceId, directory: root, mode: .uncommitted, baseBranch: restored.baseBranch)
        panel.restoreComments(try XCTUnwrap(restored.comments), from: nil)
        XCTAssertNil(panel.reviewedWorktree)
        XCTAssertThrowsError(try panel.addComment(filePath: "App.swift", startLine: 1, text: "Another checkout"))
        XCTAssertTrue(try XCTUnwrap(panel.comments.first).isStale)
        panel.apply(snapshot: ReviewDiffSnapshot(files: [makeFile(path: "App.swift", lineText: "changed")], generatedAt: Date()))
        XCTAssertEqual(panel.comments, [comment])
        panel.apply(snapshot: ReviewDiffSnapshot(files: [], generatedAt: Date()))
        XCTAssertEqual(panel.comments.first?.text, comment.text)
        XCTAssertTrue(try XCTUnwrap(panel.comments.first).isStale)
    }

    func testLegacyReviewSnapshotRestoresWithoutComments() throws {
        let data = Data("{\"sourceSurfaceId\":\"00000000-0000-0000-0000-000000000001\",\"mode\":\"uncommitted\",\"baseBranch\":\"main\"}".utf8)
        let snapshot = try JSONDecoder().decode(SessionReviewPanelSnapshot.self, from: data)
        XCTAssertNil(snapshot.comments)
    }

    func testRepeatedIdenticalInputReusesRowsWithoutRebuilding() {
        let planner = ReviewPanelRowPlanner()
        let panelID = UUID()
        let files = [makeFile(path: "Sources/App.swift", lineText: "first")]

        let first = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: nil,
            files: files
        )
        let second = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: nil,
            files: files
        )

        XCTAssertEqual(first, second)
        XCTAssertEqual(planner.rebuildCount, 1, "An unchanged review should reuse its existing row topology")
    }

    func testSnapshotRevisionInvalidatesCacheAndReflectsChangedRows() {
        let planner = ReviewPanelRowPlanner()
        let panelID = UUID()
        let initialFiles = [makeFile(path: "Sources/App.swift", lineText: "before")]
        let changedFiles = [makeFile(path: "Sources/App.swift", lineText: "after")]

        let initialRows = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: nil,
            files: initialFiles
        )
        let changedRows = planner.rows(
            panelID: panelID,
            filesRevision: 2,
            collapsedFilePaths: [],
            composer: nil,
            files: changedFiles
        )

        XCTAssertEqual(lineTexts(in: initialRows), ["before"])
        XCTAssertEqual(lineTexts(in: changedRows), ["after"])
        XCTAssertEqual(planner.rebuildCount, 2, "A new snapshot revision must invalidate cached review rows")
    }

    func testCollapseHidesDiffAndComposerRowsAndExpandRestoresThem() {
        let planner = ReviewPanelRowPlanner()
        let panelID = UUID()
        let path = "Sources/App.swift"
        let files = [makeFile(path: path, lineText: "changed", newLineNumber: 12)]
        let composer = makeComposer(path: path, endLine: 12)

        let expanded = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: composer,
            files: files
        )
        let collapsed = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [path],
            composer: composer,
            files: files
        )
        let restored = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: composer,
            files: files
        )

        XCTAssertEqual(rowKinds(in: expanded), ["file", "hunk", "line", "composer", "spacing"])
        XCTAssertEqual(rowKinds(in: collapsed), ["file", "spacing"])
        XCTAssertEqual(restored.map(\.id), expanded.map(\.id), "Expanding should restore the same stable row identities")
    }

    func testComposerPlacementFollowsAnchorWhileTextAndRangeStartReuseTopology() {
        let planner = ReviewPanelRowPlanner()
        let panelID = UUID()
        let path = "Sources/App.swift"
        let file = ReviewFileDiff(
            oldPath: path,
            newPath: path,
            status: .modified,
            hunks: [
                ReviewHunk(
                    header: "@@ -9,2 +9,2 @@",
                    lines: [
                        ReviewDiffLine(kind: .context, oldLineNumber: 9, newLineNumber: 9, text: "before"),
                        ReviewDiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 10, text: "target"),
                    ]
                )
            ],
            notDiffableReason: nil
        )

        let initial = makeComposer(path: path, anchorLine: 10, startLine: 10, endLine: 10, text: "draft")
        let initialRows = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: initial,
            files: [file]
        )
        let edited = makeComposer(path: path, anchorLine: 10, startLine: 9, endLine: 10, text: "edited draft")
        let editedRows = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: edited,
            files: [file]
        )

        XCTAssertEqual(rowKinds(in: initialRows), ["file", "hunk", "line", "line", "composer", "spacing"])
        XCTAssertEqual(initialRows.map(\.id), editedRows.map(\.id))
        XCTAssertEqual(planner.rebuildCount, 1, "Composer text and range-start edits should not rebuild row topology")
    }

    func testDuplicateFilePathsProduceDistinctStableRowIDs() {
        let planner = ReviewPanelRowPlanner()
        let panelID = UUID()
        let duplicateFiles = [
            makeFile(path: "Sources/App.swift", lineText: "first"),
            makeFile(path: "Sources/App.swift", lineText: "second"),
        ]

        let firstRevision = planner.rows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: nil,
            files: duplicateFiles
        )
        let secondRevision = planner.rows(
            panelID: panelID,
            filesRevision: 2,
            collapsedFilePaths: [],
            composer: nil,
            files: duplicateFiles
        )
        let firstIDs = firstRevision.map(\.id)

        XCTAssertEqual(Set(firstIDs).count, firstIDs.count, "Duplicate paths must not collide in SwiftUI row identity")
        XCTAssertEqual(secondRevision.map(\.id), firstIDs, "Snapshot refreshes should preserve row identity for unchanged files")
    }

    // MARK: - M12: stale probe generations / unborn HEAD

    func testUncommittedProbeSeesStagedFileBeforeFirstCommit() throws {
        let repoRoot = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }
        let filePath = (repoRoot as NSString).appendingPathComponent("staged.txt")
        try "hello".write(toFile: filePath, atomically: true, encoding: .utf8)
        try runGit(["add", "staged.txt"], in: repoRoot)

        let snapshot = ReviewDiffProber.diffSnapshot(directory: repoRoot, mode: .uncommitted, baseBranch: "main")

        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.files.count, 1)
        XCTAssertEqual(snapshot.files.first?.newPath, "staged.txt")
        XCTAssertEqual(snapshot.files.first?.status, .added)
    }

    func testNonGitDirectoryReportsNotGitRepository() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let snapshot = ReviewDiffProber.diffSnapshot(directory: directory, mode: .uncommitted, baseBranch: "main")

        XCTAssertEqual(snapshot.error, .notGitRepository)
    }

    func testUncommittedFileCountMatchesTrackedAndUntrackedChanges() throws {
        let repoRoot = try makeCommittedTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }

        XCTAssertEqual(ReviewDiffProber.uncommittedFileCount(directory: repoRoot), 0)

        try "changed".write(toFile: (repoRoot as NSString).appendingPathComponent("committed.txt"), atomically: true, encoding: .utf8)
        try "new".write(toFile: (repoRoot as NSString).appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)

        XCTAssertEqual(ReviewDiffProber.uncommittedFileCount(directory: repoRoot), 2)
        XCTAssertEqual(
            ReviewDiffProber.uncommittedFileCount(directory: repoRoot),
            ReviewDiffProber.diffSnapshot(directory: repoRoot, mode: .uncommitted, baseBranch: "main").files.count
        )
    }

    func testChangeFingerprintSeesContentEditsToAlreadyDirtyFiles() throws {
        let repoRoot = try makeCommittedTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }
        let committedPath = (repoRoot as NSString).appendingPathComponent("committed.txt")
        try "changed".write(toFile: committedPath, atomically: true, encoding: .utf8)
        try "new".write(toFile: (repoRoot as NSString).appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)

        let before = try XCTUnwrap(ReviewDiffProber.uncommittedChangeFingerprint(directory: repoRoot))
        XCTAssertEqual(before.paths, ["committed.txt", "untracked.txt"])
        XCTAssertEqual(before.contentHashes?.count, 2)
        let unchanged = try XCTUnwrap(ReviewDiffProber.uncommittedChangeFingerprint(directory: repoRoot))
        XCTAssertFalse(unchanged.differs(from: before))

        try "changed again".write(toFile: committedPath, atomically: true, encoding: .utf8)
        let after = try XCTUnwrap(ReviewDiffProber.uncommittedChangeFingerprint(directory: repoRoot))
        XCTAssertEqual(after.paths, before.paths)
        XCTAssertTrue(after.differs(from: before))

        // A deleted tracked file still fingerprints instead of failing the hash call.
        try FileManager.default.removeItem(atPath: committedPath)
        let deleted = try XCTUnwrap(ReviewDiffProber.uncommittedChangeFingerprint(directory: repoRoot))
        XCTAssertEqual(deleted.contentHashes?["committed.txt"], "")
        XCTAssertTrue(deleted.differs(from: after))
    }

    func testUncommittedFileCountIsNilOutsideGitRepository() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        XCTAssertNil(ReviewDiffProber.uncommittedFileCount(directory: directory))
    }

    func testAgentTurnEndWithChangesShowsReviewNudgeAndNewTurnClearsIt() throws {
        let repoRoot = try makeCommittedTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }
        let workspace = Workspace()
        let agentId = try XCTUnwrap(workspace.focusedPanelId)
        workspace.updatePanelDirectory(panelId: agentId, directory: repoRoot)

        // An idle report with no turn before it (session start) does not probe.
        workspace.updatePanelAgentState(panelId: agentId, state: .idle)
        XCTAssertTrue(workspace.panelReviewNudges.isEmpty)

        // Turn 1 on a clean tree edits two files.
        workspace.updatePanelAgentState(panelId: agentId, state: .working)
        XCTAssertTrue(pollMainRunLoop { workspace.reviewNudgeBaselines[agentId]?.paths == [] })
        try "changed".write(toFile: (repoRoot as NSString).appendingPathComponent("committed.txt"), atomically: true, encoding: .utf8)
        try "new".write(toFile: (repoRoot as NSString).appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)
        workspace.updatePanelAgentState(panelId: agentId, state: .idle)
        XCTAssertTrue(pollMainRunLoop { workspace.panelReviewNudges[agentId] == 2 })
        XCTAssertEqual(workspace.reviewNudgeTarget?.panelId, agentId)
        XCTAssertEqual(workspace.reviewNudgeTarget?.fileCount, 2)
        XCTAssertEqual(workspace.focusedPanelId, agentId, "The nudge must never move focus")
        XCTAssertFalse(workspace.panels.values.contains { $0 is ReviewPanel }, "The nudge must never open the review panel itself")

        // Turn 2 on the now-dirty tree changes nothing.
        workspace.updatePanelAgentState(panelId: agentId, state: .working)
        XCTAssertNil(workspace.panelReviewNudges[agentId], "A new turn clears the nudge")
        XCTAssertTrue(pollMainRunLoop { workspace.reviewNudgeBaselines[agentId]?.paths.count == 2 })
        let settledBeforeQuietTurn = workspace.reviewNudgeTurnEndsSettled
        workspace.updatePanelAgentState(panelId: agentId, state: .idle)
        XCTAssertTrue(pollMainRunLoop { workspace.reviewNudgeTurnEndsSettled > settledBeforeQuietTurn })
        XCTAssertNil(workspace.panelReviewNudges[agentId], "A turn that changed nothing in a dirty repo shows no nudge")

        // Turn 3 adds one file, across a permission prompt that must keep the turn's baseline.
        workspace.updatePanelAgentState(panelId: agentId, state: .working)
        XCTAssertTrue(pollMainRunLoop { workspace.reviewNudgeBaselines[agentId]?.paths.count == 2 })
        workspace.updatePanelAgentState(panelId: agentId, state: .blocked)
        try "added".write(toFile: (repoRoot as NSString).appendingPathComponent("during-turn.txt"), atomically: true, encoding: .utf8)
        workspace.updatePanelAgentState(panelId: agentId, state: .working)
        XCTAssertEqual(workspace.reviewNudgeBaselines[agentId]?.paths.count, 2, "Resuming after a prompt keeps the turn-start baseline")
        workspace.updatePanelAgentState(panelId: agentId, state: .idle)
        XCTAssertTrue(pollMainRunLoop { workspace.panelReviewNudges[agentId] == 3 })

        // Turn 4 edits a file that was already dirty: same paths, new content.
        workspace.updatePanelAgentState(panelId: agentId, state: .working)
        XCTAssertNil(workspace.panelReviewNudges[agentId])
        XCTAssertTrue(pollMainRunLoop { workspace.reviewNudgeBaselines[agentId]?.paths.count == 3 })
        try "changed again".write(toFile: (repoRoot as NSString).appendingPathComponent("committed.txt"), atomically: true, encoding: .utf8)
        workspace.updatePanelAgentState(panelId: agentId, state: .idle)
        XCTAssertTrue(pollMainRunLoop { workspace.panelReviewNudges[agentId] == 3 }, "Re-editing a dirty file is a change")

        // A blocked -> idle turn end on a now-clean tree removes the nudge.
        try runGit(["add", "-A"], in: repoRoot)
        try runGit(["-c", "user.email=test@example.com", "-c", "user.name=Test", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "agent"], in: repoRoot)
        workspace.updatePanelAgentState(panelId: agentId, state: .blocked)
        XCTAssertEqual(workspace.panelReviewNudges[agentId], 3, "Blocking keeps the nudge")
        workspace.updatePanelAgentState(panelId: agentId, state: .idle)
        XCTAssertTrue(pollMainRunLoop { workspace.panelReviewNudges[agentId] == nil }, "An empty diff shows no nudge")
    }

    func testOpeningReviewPanelClearsReviewNudge() throws {
        let repoRoot = try makeCommittedTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }
        try "new".write(toFile: (repoRoot as NSString).appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)
        let workspace = Workspace()
        let agentId = try XCTUnwrap(workspace.focusedPanelId)
        workspace.updatePanelDirectory(panelId: agentId, directory: repoRoot)

        // Idle lands before the turn-start probe returns, so there is no baseline and any
        // non-empty diff nudges.
        workspace.updatePanelAgentState(panelId: agentId, state: .working)
        workspace.updatePanelAgentState(panelId: agentId, state: .idle)
        XCTAssertTrue(pollMainRunLoop { workspace.panelReviewNudges[agentId] == 1 })

        let reviewPanel = try XCTUnwrap(workspace.openReviewFromNudge(panelId: agentId))
        XCTAssertEqual(reviewPanel.sourceSurfaceId, agentId)
        XCTAssertTrue(workspace.panelReviewNudges.isEmpty)
        XCTAssertNil(workspace.reviewNudgeTarget)

        // While a review panel is open it refreshes itself, so turn ends add no nudge on top.
        workspace.updatePanelAgentState(panelId: agentId, state: .working)
        workspace.updatePanelAgentState(panelId: agentId, state: .idle)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(workspace.panelReviewNudges.isEmpty)
    }

    func testUnresolvableBaseBranchReportsUnknownBaseBranch() throws {
        let repoRoot = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }
        let filePath = (repoRoot as NSString).appendingPathComponent("committed.txt")
        try "hello".write(toFile: filePath, atomically: true, encoding: .utf8)
        try runGit(["add", "committed.txt"], in: repoRoot)
        try runGit(["-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-m", "initial"], in: repoRoot)

        let snapshot = ReviewDiffProber.diffSnapshot(directory: repoRoot, mode: .branch, baseBranch: "no-such-branch-zzz")

        XCTAssertEqual(snapshot.error, .unknownBaseBranch("no-such-branch-zzz"))
    }

    func testOutOfOrderRefreshCompletionsDoNotOverwriteNewerState() throws {
        let repoRoot = try makeTempGitRepo()
        defer { try? FileManager.default.removeItem(atPath: repoRoot) }
        let panel = ReviewPanel(workspaceId: UUID(), sourceSurfaceId: UUID(), directory: repoRoot, mode: .uncommitted, baseBranch: "main")

        panel.refresh()
        panel.refresh()

        let deadline = Date().addingTimeInterval(10)
        while panel.isRefreshing, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        XCTAssertFalse(panel.isRefreshing)
        XCTAssertEqual(panel.refreshGeneration, 2)
    }

    func testStaleGenerationApplyIsDiscardedWithoutMutatingState() throws {
        let panel = ReviewPanel(workspaceId: UUID(), sourceSurfaceId: UUID(), directory: "/tmp", mode: .uncommitted, baseBranch: "main")
        let currentFile = makeFile(path: "Sources/Current.swift", lineText: "current")
        let staleFile = makeFile(path: "Sources/Stale.swift", lineText: "stale")

        // Bumps refreshGeneration to 1 and applies.
        panel.apply(snapshot: ReviewDiffSnapshot(files: [currentFile], generatedAt: Date()))
        XCTAssertEqual(panel.refreshGeneration, 1)
        XCTAssertEqual(panel.files, [currentFile])
        let revisionAfterCurrent = panel.filesRevision

        // A completion issued under a stale (already-superseded) generation must be dropped.
        panel.apply(snapshot: ReviewDiffSnapshot(files: [staleFile], generatedAt: Date()), generation: 0)

        XCTAssertEqual(panel.files, [currentFile])
        XCTAssertEqual(panel.filesRevision, revisionAfterCurrent)
    }

    private func makeTempDirectory() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("review-panel-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func makeTempGitRepo() throws -> String {
        let directory = try makeTempDirectory()
        // A unique initial branch so the base-branch fallback chain (main, master) has nothing
        // to resolve against unless a test creates those refs explicitly.
        try runGit(["init", "-q", "-b", "review-test-initial"], in: directory)
        return directory
    }

    private func makeCommittedTempGitRepo() throws -> String {
        let directory = try makeTempGitRepo()
        try "hello".write(toFile: (directory as NSString).appendingPathComponent("committed.txt"), atomically: true, encoding: .utf8)
        try runGit(["add", "committed.txt"], in: directory)
        try runGit(["-c", "user.email=test@example.com", "-c", "user.name=Test", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "initial"], in: directory)
        return directory
    }

    /// Spins the main run loop so the off-main probe's main-queue completion can land.
    private func pollMainRunLoop(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    @discardableResult
    private func runGit(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            let message = String(data: stderrData, encoding: .utf8) ?? "unknown error"
            throw NSError(domain: "ReviewPanelViewTests", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")) failed: \(message)"])
        }
        return String(data: stdoutData, encoding: .utf8) ?? ""
    }

    func testApplyingSnapshotsAdvancesFilesRevision() {
        let panel = ReviewPanel(
            workspaceId: UUID(),
            sourceSurfaceId: UUID(),
            directory: "/tmp",
            mode: .uncommitted,
            baseBranch: "origin/main"
        )
        let firstFile = makeFile(path: "Sources/App.swift", lineText: "first")
        let secondFile = makeFile(path: "Sources/App.swift", lineText: "second")

        panel.apply(snapshot: ReviewDiffSnapshot(files: [firstFile], generatedAt: Date(timeIntervalSince1970: 1)))
        XCTAssertEqual(panel.filesRevision, 1)
        XCTAssertEqual(panel.files, [firstFile])

        panel.apply(snapshot: ReviewDiffSnapshot(files: [secondFile], generatedAt: Date(timeIntervalSince1970: 2)))
        XCTAssertEqual(panel.filesRevision, 2)
        XCTAssertEqual(panel.files, [secondFile])
    }

    private func makeFile(
        path: String,
        lineText: String,
        newLineNumber: Int = 1
    ) -> ReviewFileDiff {
        ReviewFileDiff(
            oldPath: path,
            newPath: path,
            status: .modified,
            hunks: [
                ReviewHunk(
                    header: "@@ -1 +1 @@",
                    lines: [
                        ReviewDiffLine(
                            kind: .addition,
                            oldLineNumber: nil,
                            newLineNumber: newLineNumber,
                            text: lineText
                        )
                    ]
                )
            ],
            notDiffableReason: nil
        )
    }

    private func makeComposer(
        path: String,
        anchorLine: Int = 1,
        startLine: Int = 1,
        endLine: Int,
        text: String = "comment"
    ) -> ReviewPanelComposerTopology {
        ReviewPanelComposerTopology(
            filePath: path,
            anchorLine: anchorLine,
            startLine: startLine,
            endLine: endLine,
            text: text
        )
    }

    private func lineTexts(in rows: [ReviewPanelRow]) -> [String] {
        rows.compactMap { row in
            guard case .line(_, _, _, let annotated, _) = row else { return nil }
            return annotated.line.text
        }
    }

    private func rowKinds(in rows: [ReviewPanelRow]) -> [String] {
        rows.map { row in
            switch row {
            case .fileHeader: return "file"
            case .notDiffable: return "notDiffable"
            case .hunkHeader: return "hunk"
            case .line: return "line"
            case .composer: return "composer"
            case .fileSpacing: return "spacing"
            }
        }
    }

    // MARK: - NativeCodeLanguage / NativeCodeHighlighter / NativeWordDiff / Split planner

    func testNativeCodeLanguageDetectsFilePathsAndFenceTags() {
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "Sources/Panels/ReviewPanelView.swift"), .swift)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "web/components/App.tsx"), .typescript)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "scripts/check.mjs"), .javascript)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "core/src/lib.rs"), .rust)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "cmd/server/main.go"), .go)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "scripts/check-structural-budgets.py"), .python)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "include/ghostty.h"), .c)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "src/renderer.cpp"), .cpp)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "contracts/v2/methods.json"), .json)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: ".github/workflows/ci.yml"), .yaml)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "core/Cargo.toml"), .toml)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "docs/nulla.md"), .markdown)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "scripts/reload.sh"), .shell)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: ".zshrc"), .shell)
        XCTAssertEqual(NativeCodeLanguage.detect(filePath: "NOTES.txt"), .plain)

        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "swift"), .swift)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "  swift title=demo  "), .swift)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "TypeScript"), .typescript)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "jsx"), .javascript)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "rs"), .rust)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "golang"), .go)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "python3"), .python)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "c"), .c)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "c++"), .cpp)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "jsonc"), .json)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "yml"), .yaml)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "toml"), .toml)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "markdown"), .markdown)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "bash"), .shell)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: nil), .plain)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: ""), .plain)
        XCTAssertEqual(NativeCodeLanguage.detect(fenceTag: "unknown-lang"), .plain)
    }

    func testNativeCodeHighlighterProducesDistinctTokenColorsAndPreservesText() throws {
        let line = #"@MainActor func count(panel: ReviewPanel) -> Int { let label = "items"; return 42 } // done"#
        let highlighted = NativeCodeHighlighter.highlight(line, language: .swift)

        XCTAssertEqual(String(highlighted.characters), line)

        let annotationColor = try XCTUnwrap(foregroundColor(of: "@MainActor", in: highlighted))
        let keywordColor = try XCTUnwrap(foregroundColor(of: "func", in: highlighted))
        let typeColor = try XCTUnwrap(foregroundColor(of: "ReviewPanel", in: highlighted))
        let stringColor = try XCTUnwrap(foregroundColor(of: "\"items\"", in: highlighted))
        let numberColor = try XCTUnwrap(foregroundColor(of: "42", in: highlighted))
        let commentColor = try XCTUnwrap(foregroundColor(of: "// done", in: highlighted))
        let defaultColor = try XCTUnwrap(foregroundColor(of: "label", in: highlighted))

        let distinctColors: [Color] = [
            annotationColor,
            keywordColor,
            typeColor,
            stringColor,
            numberColor,
            commentColor,
            defaultColor,
        ]
        XCTAssertEqual(Set(distinctColors).count, distinctColors.count)
    }

    func testNativeCodeHighlighterAppliesWordDiffBackgroundTintsWithoutAlteringText() throws {
        let oldLine = "let count = 1"
        let newLine = "let total = 2"
        let diff = NativeWordDiff.changedRanges(old: oldLine, new: newLine)

        let oldHighlighted = NativeCodeHighlighter.highlight(
            oldLine,
            language: .swift,
            wordDiffRanges: diff.oldRanges,
            diffKind: .deletion
        )
        let newHighlighted = NativeCodeHighlighter.highlight(
            newLine,
            language: .swift,
            wordDiffRanges: diff.newRanges,
            diffKind: .addition
        )

        XCTAssertEqual(String(oldHighlighted.characters), oldLine)
        XCTAssertEqual(String(newHighlighted.characters), newLine)

        let deletionTint = try XCTUnwrap(backgroundColor(of: "count", in: oldHighlighted))
        let additionTint = try XCTUnwrap(backgroundColor(of: "total", in: newHighlighted))
        XCTAssertNotEqual(deletionTint, additionTint)
        XCTAssertNil(backgroundColor(of: "let", in: oldHighlighted))
        XCTAssertNil(backgroundColor(of: "let", in: newHighlighted))
    }

    func testNativeWordDiffIdentifiesChangedWordsIdenticalLinesAndLongLines() {
        let identical = NativeWordDiff.changedRanges(old: "let value = 42", new: "let value = 42")
        XCTAssertTrue(identical.oldRanges.isEmpty)
        XCTAssertTrue(identical.newRanges.isEmpty)

        let oldLine = "let count = compute(alpha, beta)"
        let newLine = "let total = compute(alpha, gamma)"
        let diff = NativeWordDiff.changedRanges(old: oldLine, new: newLine)
        XCTAssertEqual(diff.oldRanges.map { String(oldLine[$0]) }, ["count", "beta"])
        XCTAssertEqual(diff.newRanges.map { String(newLine[$0]) }, ["total", "gamma"])

        let addedOnly = NativeWordDiff.changedRanges(old: "", new: "inserted")
        XCTAssertTrue(addedOnly.oldRanges.isEmpty)
        XCTAssertEqual(addedOnly.newRanges.map { String("inserted"[$0]) }, ["inserted"])

        // Long minified lines (> 512 tokens) must complete rapidly via bounded fallback.
        let prefix = Array(repeating: "a", count: 400).joined(separator: ",")
        let oldBody = Array(repeating: "oldTok", count: 600).joined(separator: "+")
        let newBody = Array(repeating: "newTok", count: 600).joined(separator: "-")
        let suffix = Array(repeating: "z", count: 400).joined(separator: ",")
        let longOld = "\(prefix),\(oldBody),\(suffix)"
        let longNew = "\(prefix),\(newBody),\(suffix)"

        let start = CFAbsoluteTimeGetCurrent()
        let longDiff = NativeWordDiff.changedRanges(old: longOld, new: longNew)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertLessThan(elapsed, 0.5, "Long minified lines must stay fast via bounded fallback")
        XCTAssertEqual(longDiff.oldRanges.map { String(longOld[$0]) }, [oldBody])
        XCTAssertEqual(longDiff.newRanges.map { String(longNew[$0]) }, [newBody])
    }

    func testSplitRowPlannerPairsContiguousDeletionsAndAdditionsAndPreservesContext() throws {
        let planner = ReviewPanelRowPlanner()
        let panelID = UUID()
        let path = "Sources/Sample.swift"
        let file = ReviewFileDiff(
            oldPath: path,
            newPath: path,
            status: .modified,
            hunks: [
                ReviewHunk(
                    header: "@@ -1,5 +1,4 @@",
                    lines: [
                        ReviewDiffLine(kind: .context, oldLineNumber: 1, newLineNumber: 1, text: "func run() {"),
                        ReviewDiffLine(kind: .deletion, oldLineNumber: 2, newLineNumber: nil, text: "    let count = 1"),
                        ReviewDiffLine(kind: .deletion, oldLineNumber: 3, newLineNumber: nil, text: "    print(count)"),
                        ReviewDiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 2, text: "    let total = 2"),
                        ReviewDiffLine(kind: .context, oldLineNumber: 4, newLineNumber: 3, text: "}"),
                        ReviewDiffLine(kind: .addition, oldLineNumber: nil, newLineNumber: 4, text: "// trailing"),
                    ]
                )
            ],
            notDiffableReason: nil
        )

        let splitRows = planner.splitRows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: nil,
            files: [file]
        )

        let pairs: [ReviewPanelSplitPair] = splitRows.compactMap { row in
            guard case .pair(_, _, _, let pair, _) = row else { return nil }
            return pair
        }

        XCTAssertEqual(pairs.count, 5)

        // Pair 0: context line appears on both left and right.
        XCTAssertEqual(pairs[0].left?.line.text, "func run() {")
        XCTAssertEqual(pairs[0].right?.line.text, "func run() {")
        XCTAssertEqual(pairs[0].left, pairs[0].right)

        // Pair 1: first deletion paired with first addition, with word-level diff tinting.
        XCTAssertEqual(pairs[1].left?.line.text, "    let count = 1")
        XCTAssertEqual(pairs[1].right?.line.text, "    let total = 2")
        XCTAssertNotNil(backgroundColor(of: "count", in: try XCTUnwrap(pairs[1].leftAttributed)))
        XCTAssertNotNil(backgroundColor(of: "total", in: try XCTUnwrap(pairs[1].rightAttributed)))

        // Pair 2: extra deletion has nil right side.
        XCTAssertEqual(pairs[2].left?.line.text, "    print(count)")
        XCTAssertNil(pairs[2].right)
        XCTAssertNil(pairs[2].rightAttributed)

        // Pair 3: context line on both sides.
        XCTAssertEqual(pairs[3].left?.line.text, "}")
        XCTAssertEqual(pairs[3].right?.line.text, "}")

        // Pair 4: standalone addition has nil left side.
        XCTAssertNil(pairs[4].left)
        XCTAssertEqual(pairs[4].right?.line.text, "// trailing")

        // Repeated identical call reuses cached split rows and highlight cache.
        let cachedRows = planner.splitRows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: nil,
            files: [file]
        )
        XCTAssertEqual(cachedRows, splitRows)
        XCTAssertEqual(planner.splitRebuildCount, 1)
        XCTAssertEqual(planner.highlightBuildCount, 1)

        // Composer placement in split mode places one composer after line 2 and reuses cache on text edit.
        let composer = makeComposer(path: path, anchorLine: 2, startLine: 2, endLine: 2, text: "draft")
        let withComposer = planner.splitRows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: composer,
            files: [file]
        )
        let composerRows = withComposer.filter {
            if case .composer = $0 { return true }
            return false
        }
        XCTAssertEqual(composerRows.count, 1)
        XCTAssertEqual(planner.highlightBuildCount, 1, "Opening composer must not re-tokenize highlights")

        let editedComposer = makeComposer(path: path, anchorLine: 2, startLine: 1, endLine: 2, text: "longer draft")
        _ = planner.splitRows(
            panelID: panelID,
            filesRevision: 1,
            collapsedFilePaths: [],
            composer: editedComposer,
            files: [file]
        )
        XCTAssertEqual(planner.splitRebuildCount, 2, "Editing composer text or startLine must reuse split topology")
    }

    private func foregroundColor(of needle: String, in attributed: AttributedString) -> Color? {
        guard let range = attributed.range(of: needle) else { return nil }
        return attributed[range].swiftUI.foregroundColor
    }

    private func backgroundColor(of needle: String, in attributed: AttributedString) -> Color? {
        guard let range = attributed.range(of: needle) else { return nil }
        return attributed[range].swiftUI.backgroundColor
    }
}
