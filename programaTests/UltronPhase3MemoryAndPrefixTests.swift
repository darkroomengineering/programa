import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class UltronPhase3MemoryAndPrefixTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ultron-phase3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - UltronMemoryStore

    func testReadSoulLoadsUserRulesReadOnlyAndCapsCleanlyAtUTF8Boundary() throws {
        let store = UltronMemoryStore(directory: tempDir)
        XCTAssertNil(store.readSoul())

        try "   \n\t  ".write(to: store.soulURL, atomically: true, encoding: .utf8)
        XCTAssertNil(store.readSoul())

        let soulText = "# Identity\nNever push to main directly.\nAlways keep replies crisp. 🚀✨"
        try soulText.write(to: store.soulURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.readSoul(), soulText)

        // Cap right through a 4-byte emoji sequence and verify valid UTF-8 <= cap.
        let capped = try XCTUnwrap(store.readSoul(maxBytes: soulText.utf8.count - 2))
        XCTAssertLessThanOrEqual(capped.utf8.count, soulText.utf8.count - 2)
        XCTAssertTrue(capped.hasPrefix("# Identity"))
        XCTAssertFalse(capped.contains("✨"))
    }

    func testBodyAppendPrefixCappingAndOldestSectionCompaction() throws {
        let store = UltronMemoryStore(directory: tempDir)
        XCTAssertNil(store.readBodyPrefix())

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_003_600)
        let t3 = Date(timeIntervalSince1970: 1_700_007_200)

        try store.appendBodyNote(
            heading: "Release Pipeline",
            content: "Always run check-structural-budgets before pushing changes.",
            now: t1,
            maxFileBytes: 4_096
        )
        try store.appendBodyNote(
            heading: "Auth Debugging",
            content: "Refresh token rotation happens every 15 minutes on staging.",
            now: t2,
            maxFileBytes: 4_096
        )

        let full = try XCTUnwrap(store.readBodyPrefix(maxBytes: 4_096))
        XCTAssertTrue(full.contains("## Release Pipeline"))
        XCTAssertTrue(full.contains("## Auth Debugging"))
        XCTAssertFalse(full.contains(UltronMemoryStore.bodyTruncationFooter))

        let capped = try XCTUnwrap(store.readBodyPrefix(maxBytes: 120))
        XCTAssertLessThanOrEqual(capped.utf8.count, 120)
        XCTAssertTrue(capped.contains("… (use memory_recall for older entries)"))

        // Force compaction at a tight maxFileBytes so the oldest section is evicted.
        try store.appendBodyNote(
            heading: "Latest Incident",
            content: "Ghostty scrollback memory stabilized after Metal buffer fix.",
            now: t3,
            maxFileBytes: 220
        )

        let rawOnDisk = try String(contentsOf: store.bodyURL, encoding: .utf8)
        XCTAssertLessThanOrEqual(rawOnDisk.utf8.count, 220)
        XCTAssertTrue(rawOnDisk.contains("Latest Incident"))
        XCTAssertFalse(rawOnDisk.contains("Release Pipeline"))
    }

    func testRecallBodyRanksHeadingMatchesHigherThanBodyMatchesAndRespectsLimit() throws {
        let store = UltronMemoryStore(directory: tempDir)
        let body = """
        ## Database Migration Notes (2026-01-01T00:00:00Z)

        Mentions sparkline caching once in the body.

        ## Sparkline Rendering Cache (2026-01-02T00:00:00Z)

        Sparkline GPU atlas invalidated on DPI change.

        ## Sidebar Performance (2026-01-03T00:00:00Z)

        Keep TabItemView equatable to avoid typing lag.
        """
        try body.write(to: store.bodyURL, atomically: true, encoding: .utf8)

        let hits = store.recallBody(query: "sparkline", limit: 2)
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits[0].heading, "Sparkline Rendering Cache (2026-01-02T00:00:00Z)")
        XCTAssertEqual(hits[1].heading, "Database Migration Notes (2026-01-01T00:00:00Z)")
        XCTAssertGreaterThan(hits[0].score, hits[1].score)

        XCTAssertEqual(store.recallBody(query: "sparkline", limit: 1).count, 1)
        XCTAssertTrue(store.recallBody(query: "nonexistent_term_xyz").isEmpty)
        XCTAssertTrue(store.recallBody(query: "   ").isEmpty)
    }

    func testRecallBodyFallsBackToParagraphsWithoutMarkdownHeadings() throws {
        let store = UltronMemoryStore(directory: tempDir)
        let body = """
        Staging deploy requires notarization certificate check.

        Worktree cleanup removes stale programa-mobile branches safely.
        """
        try body.write(to: store.bodyURL, atomically: true, encoding: .utf8)

        let hits = store.recallBody(query: "worktree cleanup")
        XCTAssertEqual(hits.count, 1)
        XCTAssertTrue(hits[0].snippet.contains("programa-mobile"))
    }

    // MARK: - UltronSessionPromptBuilder

    func testBuildFrozenPrefixIsDeterministicAndIncludesSearchNeverListTools() {
        let identity = GlobalChatIdentity(name: "Ultron", emoji: nil)
        let soul = "Always lead with concrete status. Never fabricate test counts."

        let first = UltronSessionPromptBuilder.buildFrozenPrefix(
            persona: .overseer,
            identity: identity,
            access: .operatorMode,
            soulMarkdown: soul
        )
        let second = UltronSessionPromptBuilder.buildFrozenPrefix(
            persona: .overseer,
            identity: identity,
            access: .operatorMode,
            soulMarkdown: soul
        )

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.text, second.text)
        XCTAssertEqual(first.sha256, second.sha256)
        XCTAssertEqual(first.sha256.count, 64)
        XCTAssertNotNil(first.soulSHA256)

        XCTAssertTrue(first.text.contains("docs_search"))
        XCTAssertTrue(first.text.contains("skills_search"))
        XCTAssertTrue(first.text.contains("memory_recall"))
        XCTAssertTrue(first.text.contains("memory_append"))
        XCTAssertTrue(first.text.contains("SOUL.md"))
        XCTAssertTrue(first.text.contains("BODY.md"))
        XCTAssertTrue(first.text.contains(soul))

        // Changing SOUL.md updates text, sha256, and soulSHA256.
        let modified = UltronSessionPromptBuilder.buildFrozenPrefix(
            persona: .overseer,
            identity: identity,
            access: .operatorMode,
            soulMarkdown: soul + "\nPrefer short tables."
        )
        XCTAssertNotEqual(first.sha256, modified.sha256)
        XCTAssertNotEqual(first.soulSHA256, modified.soulSHA256)

        // Missing or blank SOUL.md yields nil soulSHA256 while preserving search-never-list instructions by default.
        let withoutSoul = UltronSessionPromptBuilder.buildFrozenPrefix(
            persona: .neutral,
            identity: identity,
            access: .readOnly,
            soulMarkdown: "   \n "
        )
        XCTAssertNil(withoutSoul.soulSHA256)
        XCTAssertTrue(withoutSoul.text.contains("docs_search"))
        XCTAssertTrue(withoutSoul.text.contains("skills_search"))
        XCTAssertTrue(withoutSoul.text.contains("memory_recall"))
        XCTAssertTrue(withoutSoul.text.contains("memory_append"))
    }

    func testBuildFrozenPrefixOmitsMCPToolInstructionsWhenMCPUnavailable() {
        let identity = GlobalChatIdentity(name: "Ultron", emoji: nil)
        let soul = "Keep reports concise."

        for access in [GlobalProviderAccess.readOnly, GlobalProviderAccess.toolless] {
            let prefix = UltronSessionPromptBuilder.buildFrozenPrefix(
                persona: .neutral,
                identity: identity,
                access: access,
                soulMarkdown: soul,
                mcpAvailable: false
            )
            XCTAssertFalse(prefix.text.contains("docs_search"))
            XCTAssertFalse(prefix.text.contains("skills_search"))
            XCTAssertFalse(prefix.text.contains("memory_recall"))
            XCTAssertFalse(prefix.text.contains("memory_append"))
            XCTAssertFalse(prefix.text.contains("On-Demand Context Retrieval"))
            XCTAssertTrue(prefix.text.contains(soul))
            XCTAssertNotNil(prefix.soulSHA256)

            let withMCP = UltronSessionPromptBuilder.buildFrozenPrefix(
                persona: .neutral,
                identity: identity,
                access: access,
                soulMarkdown: soul,
                mcpAvailable: true
            )
            XCTAssertNotEqual(prefix.sha256, withMCP.sha256)
            XCTAssertEqual(prefix.soulSHA256, withMCP.soulSHA256)
        }
    }

    func testBodyAppendAndRecallRoundTripLeavesSoulUntouched() throws {
        let store = UltronMemoryStore(directory: tempDir)
        let soulContent = "# User Rules\nNever touch SOUL.md from tools.\n"
        try soulContent.write(to: store.soulURL, atomically: true, encoding: .utf8)

        let timestamp = Date(timeIntervalSince1970: 1_750_000_000)
        try store.appendBodyNote(
            heading: "MCP Capability Tier",
            content: "Ultron defaults to collaborate tier so focus tools stay blocked.",
            now: timestamp
        )

        XCTAssertEqual(try String(contentsOf: store.soulURL, encoding: .utf8), soulContent)
        let hits = store.recallBody(query: "collaborate focus", limit: 3)
        XCTAssertEqual(hits.count, 1)
        XCTAssertTrue(hits[0].heading.contains("MCP Capability Tier"))
        XCTAssertTrue(hits[0].snippet.contains("collaborate tier"))
    }

    func testBuildVolatileTurnPromptExcludesSoulAndIncludesDigestAndBodyPrefix() {
        let soulSecret = "UNIQUE_SOUL_INVARIANT_DO_NOT_REPEAT"
        let frozen = UltronSessionPromptBuilder.buildFrozenPrefix(
            persona: .overseer,
            identity: GlobalChatIdentity(name: "Ultron", emoji: nil),
            access: .operatorMode,
            soulMarkdown: soulSecret
        )
        XCTAssertTrue(frozen.text.contains(soulSecret))

        let workspaceID = UUID()
        let surfaceID = UUID()
        let workspaces = [
            GlobalChatWorkspace(
                id: workspaceID,
                title: "Auth Refactor",
                surfaces: [
                    GlobalChatSurface(
                        id: surfaceID,
                        title: "Claude",
                        provider: .claude,
                        activity: .working,
                        prompt: nil
                    ),
                ]
            ),
        ]
        let digest = UltronStateSnapshotBuilder.digest(from: workspaces)
        let bodyPrefix = "## Operational Note\nKeep build tags isolated.\n… (use memory_recall for older entries)"

        let volatilePrompt = UltronSessionPromptBuilder.buildVolatileTurnPrompt(
            ownerText: "What is Auth Refactor doing?",
            excerptParts: nil,
            digest: digest,
            bodyPrefix: bodyPrefix,
            workspaces: workspaces,
            selectedWorkspaceID: workspaceID,
            activityJSON: "[]",
            recentTails: [(workspaceID: workspaceID, surfaceID: surfaceID, text: "Running swift test...")],
            handoff: "",
            browseeSummary: nil
        )

        XCTAssertFalse(volatilePrompt.contains(soulSecret))
        XCTAssertFalse(volatilePrompt.contains("On-Demand Context Retrieval"))
        XCTAssertTrue(volatilePrompt.contains(digest.headline))
        XCTAssertTrue(volatilePrompt.contains("Keep build tags isolated."))
        XCTAssertTrue(volatilePrompt.contains("Auth Refactor"))
        XCTAssertTrue(volatilePrompt.contains("Running swift test..."))
        XCTAssertTrue(volatilePrompt.contains("Owner message: What is Auth Refactor doing?"))
        XCTAssertFalse(volatilePrompt.contains("Shared Brain Context Packs"))
    }

    // MARK: - GlobalChatController.History Backwards Compatibility

    @MainActor
    func testHistoryDecodesLegacyJSONWithoutFrozenPrefixFieldsAndResetsOnProviderSwitch() throws {
        let legacyJSON = """
        {
          "provider": "claude",
          "providerRevision": "00000000-0000-0000-0000-000000000001",
          "sessionID": "8d9f0c1e-0000-4000-8000-000000000000",
          "handoff": "",
          "messages": [],
          "operations": [],
          "events": [],
          "seenThrough": 0,
          "imported": false,
          "deliveries": [],
          "dispatchVersion": 1
        }
        """
        let decoded = try GlobalChatController.decodeHistory(Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.provider, .claude)
        XCTAssertEqual(decoded.sessionID, "8d9f0c1e-0000-4000-8000-000000000000")
        XCTAssertNil(decoded.frozenPrefix)
        XCTAssertNil(decoded.frozenPrefixHash)

        var pinned = decoded
        pinned.frozenPrefix = "FROZEN_PREFIX_BODY"
        pinned.frozenPrefixHash = UltronSessionPromptBuilder.sha256Hex("FROZEN_PREFIX_BODY")

        let roundTripped = try GlobalChatController.decodeHistory(try JSONEncoder().encode(pinned))
        XCTAssertEqual(roundTripped.frozenPrefix, pinned.frozenPrefix)
        XCTAssertEqual(roundTripped.frozenPrefixHash, pinned.frozenPrefixHash)

        let switched = try XCTUnwrap(GlobalChatController.selectingProvider(.codex, handoff: "Carry over", in: roundTripped))
        XCTAssertEqual(switched.provider, .codex)
        XCTAssertNil(switched.sessionID)
        XCTAssertNil(switched.frozenPrefix)
        XCTAssertNil(switched.frozenPrefixHash)
    }
}
