import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class UltronPhase5TraceAndRaceTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - UltronTurnTraceStore + UltronUsageLedger

    func testTurnTraceStorePersistsFiltersAndUpdatesUsageLedger() throws {
        let dir = try makeTempDirectory(prefix: "ultron-traces")
        let traceURL = dir.appendingPathComponent("ultron-turn-traces.json")
        let ledgerURL = dir.appendingPathComponent("ultron-usage-ledger.json")

        let ledger = UltronUsageLedger(fileURL: ledgerURL)
        let store = UltronTurnTraceStore(fileURL: traceURL, maxEntries: 5)

        let workspaceA = UUID()
        let workspaceB = UUID()
        let surfaceA1 = UUID()
        let surfaceA2 = UUID()
        let surfaceB1 = UUID()

        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let trace1 = UltronTurnTrace(
            workspaceID: workspaceA,
            surfaceID: surfaceA1,
            provider: "anthropic",
            model: "claude-sonnet-4-6",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(3.2),
            durationMs: 3_200,
            inputTokens: 1_200,
            outputTokens: 450,
            cachedTokens: 800,
            checkpointRef: "refs/programa/checkpoints/\(workspaceA.uuidString)/\(surfaceA1.uuidString)/000001",
            changedFiles: 2,
            insertions: 18,
            deletions: 4,
            summary: "Added trace store",
            status: "completed"
        )
        let trace2 = UltronTurnTrace(
            workspaceID: workspaceA,
            surfaceID: surfaceA2,
            provider: "anthropic",
            model: "claude-sonnet-4-6",
            startedAt: t0.addingTimeInterval(10),
            endedAt: t0.addingTimeInterval(15),
            durationMs: 5_000,
            inputTokens: 800,
            outputTokens: 250,
            cachedTokens: 200,
            summary: "Updated review view",
            status: "completed"
        )
        let trace3 = UltronTurnTrace(
            workspaceID: workspaceB,
            surfaceID: surfaceB1,
            provider: "openai",
            model: "gpt-5.4",
            startedAt: t0.addingTimeInterval(20),
            endedAt: t0.addingTimeInterval(22),
            durationMs: 2_000,
            inputTokens: 500,
            outputTokens: 100,
            status: "blocked"
        )

        store.record(trace1, ledger: ledger)
        store.record(trace2, ledger: ledger)
        store.record(trace3, ledger: ledger)

        // Verify workspace & surface filtering (newest first).
        let wsATraces = store.traces(workspaceID: workspaceA)
        XCTAssertEqual(wsATraces.map(\.id), [trace2.id, trace1.id])

        let surfaceA1Traces = store.traces(workspaceID: workspaceA, surfaceID: surfaceA1)
        XCTAssertEqual(surfaceA1Traces, [trace1])

        let recent = store.recent(limit: 2)
        XCTAssertEqual(recent.map(\.id), [trace3.id, trace2.id])

        // Verify persistence across reload.
        let reloadedStore = UltronTurnTraceStore(fileURL: traceURL, maxEntries: 5)
        XCTAssertEqual(reloadedStore.traces(workspaceID: workspaceA).map(\.id), [trace2.id, trace1.id])
        XCTAssertEqual(reloadedStore.traces(workspaceID: workspaceB).first?.status, "blocked")

        // Verify UltronUsageLedger was populated on every recorded trace and persisted.
        let reloadedLedger = UltronUsageLedger(fileURL: ledgerURL)
        let usageA = reloadedLedger.summary(forWorkspaceID: workspaceA.uuidString)
        XCTAssertEqual(usageA.count, 1)
        XCTAssertEqual(usageA[0].turns, 2)
        XCTAssertEqual(usageA[0].inputTokens, 2_000)
        XCTAssertEqual(usageA[0].outputTokens, 700)
        XCTAssertEqual(usageA[0].cachedTokens, 1_000)
        XCTAssertEqual(usageA[0].durationMs, 8_200)

        let usageB = reloadedLedger.summary(forWorkspaceID: workspaceB.uuidString)
        XCTAssertEqual(usageB.count, 1)
        XCTAssertEqual(usageB[0].provider, "openai")
        XCTAssertEqual(usageB[0].totalTokens, 600)
    }

    // MARK: - ReviewCheckpointStore enriched metadata & diffSummary

    func testReviewCheckpointCreatedAtAndDiffSummary() throws {
        let repo = try makeCommittedGitRepo(files: [
            "alpha.txt": "line1\nline2\nline3\n",
            "beta.txt": "keep\n"
        ])
        let workspaceID = UUID()
        let surfaceID = UUID()

        let startedAt = Date().addingTimeInterval(-1)
        let turn = ReviewCheckpointStore.Turn(
            directory: repo.path,
            workspaceId: workspaceID,
            surfaceId: surfaceID,
            startedAt: startedAt
        )
        let ref = ReviewCheckpointStore.queue.sync { turn.begin() }
        XCTAssertNotNil(ref)

        // Modify alpha.txt (+2/-1) and add gamma.txt (+3).
        try writeFile("line1\nchanged\nadded\nline3\n", relativePath: "alpha.txt", in: repo)
        try writeFile("one\ntwo\nthree\n", relativePath: "gamma.txt", in: repo)

        let finished = ReviewCheckpointStore.queue.sync { turn.finish(at: Date().addingTimeInterval(1)) }
        XCTAssertTrue(finished)

        let checkpoints = ReviewCheckpointStore.list(in: repo, workspaceId: workspaceID, surfaceId: surfaceID)
        XCTAssertEqual(checkpoints.count, 1)
        let checkpoint = try XCTUnwrap(checkpoints.first)
        XCTAssertNotNil(checkpoint.createdAt)
        XCTAssertNotNil(checkpoint.expectedCommit)

        let summary = try XCTUnwrap(ReviewCheckpointStore.diffSummary(in: repo, checkpoint: checkpoint))
        XCTAssertEqual(summary.files, 2)
        XCTAssertEqual(summary.insertions, 5)
        XCTAssertEqual(summary.deletions, 1)
    }

    // MARK: - RaceSessionStore persistence & git worktree metrics probing

    func testRaceSessionStorePersistenceAndProbeAttemptMetrics() throws {
        let dir = try makeTempDirectory(prefix: "race-session-store")
        let sessionsURL = dir.appendingPathComponent("race-sessions.json")
        let ledgerURL = dir.appendingPathComponent("ultron-usage-ledger.json")

        let repo = try makeCommittedGitRepo(files: [
            "README.md": "hello\n",
            "app.swift": "let x = 1\n"
        ])

        // Create a real git worktree on branch `race/1` and commit edits.
        let worktreeURL = dir.appendingPathComponent("wt-race-1")
        try runGit(["worktree", "add", "-b", "race/1", worktreeURL.path, "main"], in: repo)
        try writeFile("let x = 2\nlet y = 3\n", relativePath: "app.swift", in: worktreeURL)
        try writeFile("print(x + y)\n", relativePath: "runner.swift", in: worktreeURL)
        try runGit(["add", "-A"], in: worktreeURL)
        try runGit(
            ["-c", "user.email=test@example.com", "-c", "user.name=Test", "-c", "commit.gpgsign=false",
             "commit", "-q", "-m", "race attempt 1"],
            in: worktreeURL
        )

        let workspace1 = UUID()
        let ledger = UltronUsageLedger(fileURL: ledgerURL)
        ledger.record(
            workspaceID: workspace1.uuidString,
            provider: "anthropic",
            model: "claude-opus-4-6",
            inputTokens: 3_000,
            outputTokens: 1_200,
            cachedTokens: 500,
            durationMs: 7_500
        )

        let attempt1 = RaceAttempt(
            index: 1,
            branch: "race/1",
            agent: "claude",
            workspaceID: workspace1.uuidString,
            surfaceID: UUID().uuidString,
            worktreePath: worktreeURL.path
        )
        let attemptMissing = RaceAttempt(
            index: 2,
            branch: "race/2",
            agent: "codex",
            workspaceID: UUID().uuidString,
            surfaceID: nil,
            worktreePath: dir.appendingPathComponent("does-not-exist").path
        )

        let session = RaceSession(
            prompt: "Optimize the parser",
            baseRef: "main",
            prefix: "race",
            attempts: [attempt1, attemptMissing]
        )

        let store = RaceSessionStore(fileURL: sessionsURL)
        store.save(session)

        // Reload and verify persistence + markWinner.
        let reloadedStore = RaceSessionStore(fileURL: sessionsURL)
        XCTAssertEqual(reloadedStore.latestSession()?.id, session.id)
        XCTAssertEqual(reloadedStore.session(id: session.id)?.attempts.count, 2)
        XCTAssertNil(reloadedStore.session(id: session.id)?.winnerBranch)

        reloadedStore.markWinner(sessionID: session.id, branch: "race/1")
        XCTAssertEqual(store.session(id: session.id)?.winnerBranch, "race/1")

        // Probe real worktree metrics + joined UltronUsageLedger stats.
        let metrics1 = RaceSessionStore.probeAttemptMetrics(attempt1, baseRef: "main", ledger: ledger)
        XCTAssertEqual(metrics1.status, "committed")
        XCTAssertEqual(metrics1.commitCount, 1)
        XCTAssertEqual(metrics1.changedFiles, 2)
        XCTAssertEqual(metrics1.insertions, 3)
        XCTAssertEqual(metrics1.deletions, 1)
        XCTAssertEqual(metrics1.turns, 1)
        XCTAssertEqual(metrics1.totalTokens, 4_200)
        XCTAssertEqual(metrics1.durationMs, 7_500)

        // Missing worktree degrades gracefully to zeros and "missing" status.
        let metricsMissing = RaceSessionStore.probeAttemptMetrics(attemptMissing, baseRef: "main", ledger: ledger)
        XCTAssertEqual(metricsMissing.status, "missing")
        XCTAssertEqual(metricsMissing.commitCount, 0)
        XCTAssertEqual(metricsMissing.changedFiles, 0)
        XCTAssertEqual(metricsMissing.turns, 0)

        reloadedStore.remove(sessionID: session.id)
        XCTAssertTrue(store.allSessions().isEmpty)
    }

    // MARK: - Workspace.newRaceSplit & v2 race.open resolution

    @MainActor
    func testWorkspaceNewRaceSplitAttachesSessionAndPreservesFocusWhenUnfocused() throws {
        let workspace = Workspace()
        defer { workspace.teardownAllPanels() }

        let initialFocusedPanelId = try XCTUnwrap(workspace.focusedPanelId)
        let sessionID = UUID()

        let panel = try XCTUnwrap(
            workspace.newRaceSplit(
                orientation: .horizontal,
                insertFirst: false,
                sessionID: sessionID,
                focus: false
            )
        )
        XCTAssertEqual(panel.sessionID, sessionID)
        XCTAssertTrue(workspace.racePanel(for: panel.id) === panel)
        XCTAssertEqual(
            workspace.focusedPanelId,
            initialFocusedPanelId,
            "newRaceSplit(focus: false) must preserve the previously focused panel"
        )
    }

    @MainActor
    func testRaceOpenOpensPanelReusesExistingAndRespectsSessionSelection() throws {
        let dir = try makeTempDirectory(prefix: "race-open")
        let sessionsURL = dir.appendingPathComponent("race-sessions.json")
        let store = RaceSessionStore(fileURL: sessionsURL)

        let t0 = Date(timeIntervalSince1970: 1_750_100_000)
        let olderSession = RaceSession(
            id: UUID(),
            prompt: "Older race prompt",
            baseRef: "main",
            prefix: "race-old",
            createdAt: t0,
            attempts: [RaceAttempt(index: 1, branch: "race-old/1", agent: "claude")]
        )
        let latestSession = RaceSession(
            id: UUID(),
            prompt: "Latest race prompt",
            baseRef: "main",
            prefix: "race",
            createdAt: t0.addingTimeInterval(60),
            attempts: [
                RaceAttempt(index: 1, branch: "race/1", agent: "claude"),
                RaceAttempt(index: 2, branch: "race/2", agent: "codex"),
            ]
        )
        store.save(olderSession)
        store.save(latestSession)

        let tabManager = TabManager()
        let workspace = tabManager.addWorkspace(
            select: true,
            eagerLoadTerminal: false,
            autoWelcomeIfNeeded: false
        )
        defer { tabManager.closeWorkspace(workspace) }

        let initialFocusedPanelId = try XCTUnwrap(workspace.focusedPanelId)

        // 1. Default open resolves the latest race session and creates a RacePanel without stealing focus.
        let firstResult = TerminalController.shared.v2RaceOpen(
            params: ["workspace_id": workspace.id.uuidString],
            store: store,
            tabManagerOverride: tabManager
        )
        guard case .ok(let rawFirstPayload) = firstResult,
              let firstPayload = rawFirstPayload as? [String: Any] else {
            return XCTFail("Expected ok payload from race.open, got: \(firstResult)")
        }
        let firstPanelID = try XCTUnwrap(firstPayload["panel_id"] as? String)
        let firstPanelUUID = try XCTUnwrap(UUID(uuidString: firstPanelID))
        XCTAssertEqual(firstPayload["surface_id"] as? String, firstPanelID)
        XCTAssertEqual(firstPayload["workspace_id"] as? String, workspace.id.uuidString)
        XCTAssertEqual(firstPayload["session_id"] as? String, latestSession.id.uuidString)
        XCTAssertEqual(firstPayload["reused"] as? Bool, false)
        XCTAssertEqual(workspace.racePanel(for: firstPanelUUID)?.sessionID, latestSession.id)
        XCTAssertEqual(workspace.focusedPanelId, initialFocusedPanelId)

        // 2. Re-opening the same session (via short prefix) reuses the existing RacePanel.
        let shortPrefix = String(latestSession.id.uuidString.prefix(8)).lowercased()
        let secondResult = TerminalController.shared.v2RaceOpen(
            params: [
                "workspace_id": workspace.id.uuidString,
                "session_id": shortPrefix,
            ],
            store: store,
            tabManagerOverride: tabManager
        )
        guard case .ok(let rawSecondPayload) = secondResult,
              let secondPayload = rawSecondPayload as? [String: Any] else {
            return XCTFail("Expected ok payload when reusing RacePanel, got: \(secondResult)")
        }
        XCTAssertEqual(secondPayload["panel_id"] as? String, firstPanelID)
        XCTAssertEqual(secondPayload["surface_id"] as? String, firstPanelID)
        XCTAssertEqual(secondPayload["session_id"] as? String, latestSession.id.uuidString)
        XCTAssertEqual(secondPayload["reused"] as? Bool, true)
        let matchingRacePanels = workspace.panels.values
            .compactMap { $0 as? RacePanel }
            .filter { $0.sessionID == latestSession.id }
        XCTAssertEqual(matchingRacePanels.count, 1)

        // 3. Opening a different explicit session creates a separate RacePanel in the requested direction.
        let olderResult = TerminalController.shared.v2RaceOpen(
            params: [
                "workspace_id": workspace.id.uuidString,
                "session_id": olderSession.id.uuidString,
                "direction": "down",
            ],
            store: store,
            tabManagerOverride: tabManager
        )
        guard case .ok(let rawOlderPayload) = olderResult,
              let olderPayload = rawOlderPayload as? [String: Any] else {
            return XCTFail("Expected ok payload for explicit older session, got: \(olderResult)")
        }
        let olderPanelID = try XCTUnwrap(olderPayload["panel_id"] as? String)
        let olderPanelUUID = try XCTUnwrap(UUID(uuidString: olderPanelID))
        XCTAssertNotEqual(olderPanelID, firstPanelID)
        XCTAssertEqual(olderPayload["session_id"] as? String, olderSession.id.uuidString)
        XCTAssertEqual(olderPayload["reused"] as? Bool, false)
        XCTAssertEqual(workspace.racePanel(for: olderPanelUUID)?.sessionID, olderSession.id)
    }

    @MainActor
    func testRaceOpenErrorsOnEmptyStoreUnknownSessionAndInvalidDirection() throws {
        let dir = try makeTempDirectory(prefix: "race-open-errors")
        let sessionsURL = dir.appendingPathComponent("race-sessions.json")
        let store = RaceSessionStore(fileURL: sessionsURL)

        let tabManager = TabManager()
        let workspace = tabManager.addWorkspace(
            select: true,
            eagerLoadTerminal: false,
            autoWelcomeIfNeeded: false
        )
        defer { tabManager.closeWorkspace(workspace) }

        // Empty store returns a clear actionable not_found error.
        let emptyResult = TerminalController.shared.v2RaceOpen(
            params: ["workspace_id": workspace.id.uuidString],
            store: store,
            tabManagerOverride: tabManager
        )
        guard case .err(let emptyCode, let emptyMessage, _) = emptyResult else {
            return XCTFail("Expected not_found error when no race sessions exist, got: \(emptyResult)")
        }
        XCTAssertEqual(emptyCode, "not_found")
        XCTAssertEqual(emptyMessage, "No race session found. Start one with `programa race`.")

        // Unknown explicit session returns not_found even when another session exists.
        store.save(RaceSession(
            prompt: "Known session",
            baseRef: "main",
            prefix: "race",
            attempts: [RaceAttempt(index: 1, branch: "race/1", agent: "claude")]
        ))
        let unknownResult = TerminalController.shared.v2RaceOpen(
            params: [
                "workspace_id": workspace.id.uuidString,
                "session_id": "00000000-0000-0000-0000-000000000000",
            ],
            store: store,
            tabManagerOverride: tabManager
        )
        guard case .err(let unknownCode, _, _) = unknownResult else {
            return XCTFail("Expected not_found error for unknown session, got: \(unknownResult)")
        }
        XCTAssertEqual(unknownCode, "not_found")

        // Invalid split direction returns invalid_params.
        let invalidDirectionResult = TerminalController.shared.v2RaceOpen(
            params: [
                "workspace_id": workspace.id.uuidString,
                "direction": "diagonal",
            ],
            store: store,
            tabManagerOverride: tabManager
        )
        guard case .err(let dirCode, _, _) = invalidDirectionResult else {
            return XCTFail("Expected invalid_params error for invalid direction, got: \(invalidDirectionResult)")
        }
        XCTAssertEqual(dirCode, "invalid_params")
    }

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirectories.append(url)
        return url
    }

    private func makeCommittedGitRepo(files: [String: String]) throws -> URL {
        let repo = try makeTempDirectory(prefix: "ultron-git-repo")
        try runGit(["init", "-q", "-b", "main"], in: repo)
        for (name, content) in files {
            try writeFile(content, relativePath: name, in: repo)
        }
        try runGit(["add", "-A"], in: repo)
        try runGit(
            ["-c", "user.email=test@example.com", "-c", "user.name=Test", "-c", "commit.gpgsign=false",
             "commit", "-q", "-m", "initial"],
            in: repo
        )
        return repo
    }

    private func writeFile(_ content: String, relativePath: String, in directory: URL) throws {
        let target = directory.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: target, atomically: true, encoding: .utf8)
    }

    @discardableResult
    private func runGit(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = directory
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let err = String(data: errData, encoding: .utf8) ?? "git error"
            throw NSError(
                domain: "UltronPhase5TraceAndRaceTests",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")) failed: \(err)"]
            )
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }
}
