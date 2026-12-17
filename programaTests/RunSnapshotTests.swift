import SwiftUI
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class RunSnapshotTests: XCTestCase {
    private let fixture = #"{"schemaVersion":1,"updatedAt":"2026-12-17T12:00:00.000Z","attempts":[{"order":1,"retry":0,"harness":"claude","model":"claude-opus-5-5","durationMs":2100,"outcome":"failed","evidence":"missing","stopReason":"timeout","usage":{"inputTokens":10002,"outputTokens":100,"cacheReadTokens":9000,"cacheWriteTokens":1000,"reasoningTokens":null,"totalTokens":10102}},{"order":2,"retry":1,"harness":"codex","model":"gpt-6.3-astra","durationMs":412,"outcome":"succeeded","evidence":"pass","stopReason":"completed","usage":{"inputTokens":80,"outputTokens":5,"cacheReadTokens":20,"cacheWriteTokens":null,"reasoningTokens":2,"totalTokens":85}}],"truncated":0,"totals":{"inputTokens":10082,"outputTokens":105,"cacheReadTokens":9020,"cacheWriteTokens":1000,"reasoningTokens":2,"totalTokens":10187}}"#

    func testKeepsCacheAndReasoningInsideProviderTotals() throws {
        let run = try XCTUnwrap(RunSnapshot(fixture, scope: "a"))
        XCTAssertEqual(run.updated.timeIntervalSince1970, 1_797_508_800)
        let offset = fixture.replacingOccurrences(of: "12:00:00.000Z", with: "13:00:00+01:00")
        XCTAssertEqual(RunSnapshot(offset, scope: "a")?.updated, run.updated)
        XCTAssertEqual(run.attempts.map(\.model), ["claude-opus-5-5", "gpt-6.3-astra"])
        XCTAssertEqual(run.attempts[1].metrics, [412, 80, 5, 20, nil, 2, 85])
        XCTAssertEqual(run.diagnostics(index: 1, at: run.updated), "capturedAt=2026-12-17T12:00:00.000Z\nstale=false\nstatusAtCapture=succeeded\nreason=completed\nevidence=pass\nretries=1\ndurationMs=412\ninputTokens=80\noutputTokens=5\ncacheReadTokens=20\nreasoningTokens=2\ntotalTokens=85")
        XCTAssertTrue(run.diagnostics(index: 1, at: run.updated.addingTimeInterval(300)).contains("stale=true"))
        XCTAssertTrue(run.diagnostics(index: 1, at: run.updated.addingTimeInterval(-1)).contains("stale=true"))
        XCTAssertNotEqual(run.selectionKey, RunSnapshot(offset, scope: "a")?.selectionKey)
        XCTAssertTrue(run.isStale(at: run.updated.addingTimeInterval(300)))
        XCTAssertTrue(run.isStale(at: run.updated.addingTimeInterval(-1)))
        XCTAssertFalse(run.isStale(at: run.updated))
        XCTAssertEqual(run.selectionKey, RunSnapshot(fixture, scope: "a")?.selectionKey)
        XCTAssertNotEqual(run.selectionKey, RunSnapshot(fixture, scope: "b")?.selectionKey)
    }

    func testReportsEachStopWithoutGuessingMissingCounts() throws {
        let states = [("running", "in_progress"), ("approval", "escalated"), ("cancelled", "cancelled"),
                      ("policy", "escalated"), ("error", "failed"), ("unknown", "in_progress")]
        for (reason, outcome) in states {
            let text = fixture.replacingOccurrences(of: "timeout", with: reason)
                .replacingOccurrences(of: "failed", with: outcome)
                .replacingOccurrences(of: "\"retry\":0", with: "\"retry\":2")
                .replacingOccurrences(of: "\"durationMs\":2100", with: "\"durationMs\":null")
            let run = try XCTUnwrap(RunSnapshot(text, scope: "a"))
            let row = try XCTUnwrap(run.attempts.first)
            XCTAssertNil(row.duration)
            XCTAssertEqual(row.status, reason == "running" ? "retrying" : reason)
            let report = run.diagnostics(index: 0, at: run.updated.addingTimeInterval(301))
            XCTAssertFalse(report.contains("durationMs"))
            XCTAssertTrue(report.contains("stale=true\nstatusAtCapture=\(outcome)"))
        }
    }

    func testRejectsExtraTextAndInconsistentReports() {
        for key in ["path", "command", "summary", "token", "id", "explanation"] {
            let input = fixture.replacingOccurrences(of: "\"retry\":0", with: "\"retry\":0,\"\(key)\":\"private\"")
            XCTAssertNil(RunSnapshot(input, scope: "a"))
        }
        for (from, to) in [("gpt-6.3-astra", "/private/name"), ("\"order\":2", "\"order\":1"),
                           ("\"retry\":0", "\"retry\":false"), ("\"pass\"", "\"missing\""),
                           ("\"totalTokens\":85", "\"totalTokens\":87")] {
            XCTAssertNil(RunSnapshot(fixture.replacingOccurrences(of: from, with: to), scope: "a"))
        }
    }

    @MainActor
    func testRunStatesAndFreshness() throws {
        let inspector = RunInspector(scope: "fixture")
        var labels = Set<String>()
        for (reason, outcome, retry, expected) in [
            ("running", "in_progress", 0, "running"), ("policy", "escalated", 0, "policy"),
            ("running", "in_progress", 1, "retrying"), ("cancelled", "cancelled", 0, "cancelled"),
            ("error", "failed", 0, "error"), ("completed", "succeeded", 0, "completed")
        ] {
            let input = fixture.replacingOccurrences(of: "timeout", with: reason)
                .replacingOccurrences(of: "failed", with: outcome)
                .replacingOccurrences(of: "missing", with: "pass")
                .replacingOccurrences(of: "\"retry\":0", with: "\"retry\":\(retry)")
            let run = try XCTUnwrap(RunSnapshot(input, scope: "fixture"))
            XCTAssertEqual(run.attempts[0].status, expected)
            XCTAssertTrue(labels.insert(inspector.status(run.attempts[0])).inserted)
            XCTAssertFalse(run.isStale(at: run.updated.addingTimeInterval(299)))
            XCTAssertTrue(run.isStale(at: run.updated.addingTimeInterval(300)))
        }
        XCTAssertNil(RunSnapshot("unavailable", scope: "fixture"))
    }

    @MainActor
    func testAttemptComparisonAndReconfirmation() throws {
        let suite = "RunSnapshotTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // The export reports input volume, including cache hits. Context capacity is unknown.
        let input = fixture.replacingOccurrences(of: "\"inputTokens\":80", with: "\"inputTokens\":20000")
            .replacingOccurrences(of: "\"totalTokens\":85", with: "\"totalTokens\":20005")
            .replacingOccurrences(of: "10082", with: "30002").replacingOccurrences(of: "10187", with: "30107")
        let run = try XCTUnwrap(RunSnapshot(input, scope: "a"))
        XCTAssertEqual(run.attempts.map { $0.counts["inputTokens"] }, [10002, 20000])
        XCTAssertEqual(run.attempts.map { $0.counts["cacheReadTokens"] }, [9000, 20])
        XCTAssertEqual(run.attempts.map(\.model), ["claude-opus-5-5", "gpt-6.3-astra"])
        let inspector = RunInspector(scope: "a", store: defaults)
        XCTAssertEqual(inspector.confirmedIndex(run), 1)
        inspector.remember(run, index: 0)
        XCTAssertEqual(defaults.string(forKey: "review.lastRunSelection"), "\(run.selectionKey):1")
        let reopened = RunInspector(scope: "a", store: defaults)
        XCTAssertEqual(reopened.confirmedIndex(try XCTUnwrap(RunSnapshot(input, scope: "a"))), 0)
        XCTAssertEqual(reopened.confirmedIndex(try XCTUnwrap(RunSnapshot(fixture, scope: "a"))), 1)
        XCTAssertEqual(RunInspector(scope: "b", store: defaults).confirmedIndex(
            try XCTUnwrap(RunSnapshot(input, scope: "b"))), 1)
    }

    @MainActor
    func testPrivateClipboardContainsOnlyDiagnosticFields() throws {
        let seeds = ["token": "sk-fake-123", "id": "raw-id-456", "summary": "private summary",
                     "path": "/private/example", "command": "echo sensitive"]
        for (key, value) in seeds {
            let invalid = fixture.replacingOccurrences(of: "\"retry\":0", with: "\"retry\":0,\"\(key)\":\"\(value)\"")
            XCTAssertNil(RunSnapshot(invalid, scope: "a"))
        }
        let scope = seeds.values.joined(separator: " ")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString(scope, forType: .string))
        let run = try XCTUnwrap(RunSnapshot(fixture, scope: scope))
        for index in run.attempts.indices {
            XCTAssertTrue(RunInspector(scope: scope).copyDiagnostics(run, index: index, to: board))
            let text = try XCTUnwrap(board.string(forType: .string))
            XCTAssertEqual(text, run.diagnostics(index: index, at: .now))
            let keys = text.split(separator: "\n").map { String($0.prefix { $0 != "=" }) }
            let allowed = Set(["capturedAt", "stale", "statusAtCapture", "reason", "evidence", "retries",
                               "durationMs", "inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens",
                               "reasoningTokens", "totalTokens"])
            XCTAssertTrue(Set(keys).isSubset(of: allowed))
            for seed in Array(seeds.values) + [run.selectionKey, "claude", "codex", "gpt-6.3-astra"] {
                XCTAssertFalse(text.contains(seed))
            }
        }
    }

    func testBundledFirstRunErrorAndApprovalTranslations() throws {
        let actions = [
            "setupAssistant.continue": ["Continue", "続ける"], "setupAssistant.done": ["Done", "完了"],
            "setupAssistant.back": ["Back", "戻る"], "setupAssistant.skipSetup": ["Skip Setup", "セットアップをスキップ"],
            "setupAssistant.skipStep": ["Skip", "スキップ"], "global.ask.allow": ["Allow", "許可"],
            "global.ask.deny": ["Deny", "拒否"], "review.inspector.Paste": ["Paste snapshot", "スナップショットを貼り付け"],
            "review.inspector.Confirm": ["I confirm this snapshot is from this project", "このプロジェクトのスナップショットであることを確認しました"],
            "review.inspector.Attempt": ["Attempt", "試行"], "review.inspector.Copy": ["Copy diagnostics", "診断情報をコピー"]
        ]
        let formats = [
            "setupAssistant.stepCounter": ["%lld", "%lld"], "setupAssistant.agents.installAccessibility": ["%@"],
            "review.error.commandFailed.message": ["%@"], "review.error.unknownBaseBranch.message": ["%@"],
            "global.ask.approvePhone": ["%1$@", "%2$@"], "review.history.stale": [],
            "review.inspector.Error": [], "review.inspector.Approval": [], "review.delivery.awaitingApproval": []
        ]
        for (index, language) in ["en", "ja"].enumerated() {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for (key, labels) in actions {
                XCTAssertEqual(bundle.localizedString(forKey: key, value: nil, table: nil), labels[index], key)
            }
            for (key, placeholders) in formats {
                let value = bundle.localizedString(forKey: key, value: nil, table: nil)
                XCTAssertFalse(value.isEmpty || value == key, key)
                let matches = value.matches(of: #/%(?:\d+\$)?(?:lld|@)/#).map { String($0.output) }
                XCTAssertEqual(matches.sorted(), placeholders, key)
            }
        }
    }

    @MainActor
    func testOffscreenLayoutAtNarrowAndEnlargedSizes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let panel = ReviewPanel(workspaceId: UUID(), sourceSurfaceId: UUID(), directory: root,
                                mode: .branch, baseBranch: "main")
        func render<V: View>(_ view: V, width: CGFloat, size: DynamicTypeSize) throws {
            let host = NSHostingView(rootView: view.dynamicTypeSize(size).frame(width: width))
            host.safeAreaRegions = []
            let fitting = host.fittingSize
            XCTAssertGreaterThan(fitting.height, 0)
            host.setFrameSize(fitting)
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(host.frame.isEmpty)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertGreaterThan(bitmap.pixelsWide, 0)
            XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
        }
        for size in [DynamicTypeSize.large, .accessibility3] {
            try render(SetupAssistantView(), width: 320, size: size)
            try render(RunInspector(scope: root, expanded: true), width: 320, size: size)
            try render(ReviewHistoryView(panel: panel, root: root, expanded: true), width: 320, size: size)
        }
    }
}
