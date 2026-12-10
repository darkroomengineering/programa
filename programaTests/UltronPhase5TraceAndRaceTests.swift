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
