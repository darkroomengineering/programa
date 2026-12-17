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
}
