import XCTest
#if canImport(Programa_DEV)
@testable import Programa_DEV
#else
@testable import Programa
#endif

final class UltronPhase1FoundationTests: XCTestCase {
    func testDigestAndSnapshotBuildRollUpNeedsYouWorkingAndDone() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ultron-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let waitingSurface = GlobalChatSurface(
            id: UUID(),
            title: "Claude",
            provider: .claude,
            activity: .blocked,
            prompt: GlobalChatPrompt(id: UUID(), kind: .permission, text: "Approve deploy?", optionCount: 2, optionLabels: ["Yes", "No"])
        )
        let workingSurface = GlobalChatSurface(
            id: UUID(),
            title: "Codex",
            provider: .codex,
            activity: .working,
            prompt: nil
        )
        let idleSurface = GlobalChatSurface(
            id: UUID(),
            title: "Shell",
            provider: nil,
            activity: .idle,
            prompt: nil
        )

        let workspaces = [
            GlobalChatWorkspace(id: UUID(), title: "payments", surfaces: [waitingSurface]),
            GlobalChatWorkspace(id: UUID(), title: "ios-app", surfaces: [workingSurface]),
            GlobalChatWorkspace(
                id: UUID(),
                title: "docs",
                surfaces: [idleSurface],
                readyPullRequest: GlobalChatPullRequest(number: 42, label: "PR", surfaceID: idleSurface.id)
            ),
        ]

        let snapshot = UltronStateSnapshotBuilder.build(from: workspaces, now: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(snapshot.version, UltronStateSnapshot.currentVersion)
        XCTAssertEqual(snapshot.digest.needsYou, 1)
        XCTAssertEqual(snapshot.digest.inProgress, 1)
        XCTAssertEqual(snapshot.digest.done, 1)
        XCTAssertEqual(snapshot.digest.headline, "1 need you · 1 working · 1 ready")
        XCTAssertEqual(snapshot.digest.needsYouItems, ["payments"])
        XCTAssertEqual(snapshot.digest.inProgressItems, ["ios-app"])

        let store = UltronStateSnapshotStore(fileURL: dir.appendingPathComponent("ultron-state.json"))
        XCTAssertTrue(store.persistIfChanged(snapshot))
        XCTAssertFalse(store.persistIfChanged(snapshot), "Identical snapshot should skip redundant disk write")
        XCTAssertEqual(store.readSnapshot(), snapshot)
    }

    func testUsageLedgerRecordsAggregatesAndPersistsAcrossReload() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ultron-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("ledger.json")
        let ledger = UltronUsageLedger(fileURL: url)
        ledger.record(
            workspaceID: "ws-1",
            provider: "Claude",
            model: "claude-opus-4-6",
            inputTokens: 1_000,
            outputTokens: 400,
            cachedTokens: 3_000,
            durationMs: 2_500
        )
        ledger.record(
            workspaceID: "ws-1",
            provider: "claude",
            model: "claude-opus-4-6",
            inputTokens: 500,
            outputTokens: 200,
            cachedTokens: 1_500,
            durationMs: 1_200
        )
        ledger.record(
            workspaceID: "ws-2",
            provider: "codex",
            model: "gpt-5.3-codex",
            inputTokens: 800,
            outputTokens: 300,
            cachedTokens: 200,
            durationMs: 900
        )

        let reloaded = UltronUsageLedger(fileURL: url)
        let ws1 = reloaded.summary(forWorkspaceID: "ws-1")
        XCTAssertEqual(ws1.count, 1)
        XCTAssertEqual(ws1[0].turns, 2)
        XCTAssertEqual(ws1[0].inputTokens, 1_500)
        XCTAssertEqual(ws1[0].outputTokens, 600)
        XCTAssertEqual(ws1[0].cachedTokens, 4_500)
        XCTAssertEqual(ws1[0].durationMs, 3_700)
        XCTAssertEqual(ws1[0].cacheHitRatio, 0.75, accuracy: 0.0001)
        XCTAssertEqual(reloaded.allSummaries().count, 2)
    }

    func testSnapshotPinStoreEnforcesLRUEvictionPathBindingAndTTLExpiry() {
        let store = SnapshotPinStore(maxEntries: 2, ttl: 60)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let id1 = store.pin(worktreePaths: ["/tmp/wt1"], cacheItemPaths: ["packages.npm": "/tmp/npm-a"], now: t0)
        let id2 = store.pin(worktreePaths: ["/tmp/wt2"], cacheItemPaths: ["packages.npm": "/tmp/npm-b"], now: t0.addingTimeInterval(10))
        let resolved1 = store.resolve(id1, now: t0.addingTimeInterval(20))
        XCTAssertEqual(resolved1?.worktreePaths, ["/tmp/wt1"])
        XCTAssertTrue(resolved1?.matchesCacheItem(id: "packages.npm", path: "/tmp/npm-a") == true)
        XCTAssertFalse(resolved1?.matchesCacheItem(id: "packages.npm", path: "/tmp/npm-shifted") == true)

        // Adding a third entry evicts id1 (maxEntries == 2).
        let id3 = store.pin(worktreePaths: ["/tmp/wt3"], cacheItemPaths: ["c3": nil], now: t0.addingTimeInterval(20))
        XCTAssertNil(store.resolve(id1, now: t0.addingTimeInterval(21)))
        XCTAssertNotNil(store.resolve(id2, now: t0.addingTimeInterval(21)))
        XCTAssertNotNil(store.resolve(id3, now: t0.addingTimeInterval(21)))

        // Past TTL, remaining entries expire cleanly.
        XCTAssertNil(store.resolve(id2, now: t0.addingTimeInterval(120)))
        XCTAssertNil(store.resolve(id3, now: t0.addingTimeInterval(120)))
    }
}
