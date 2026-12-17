import XCTest
#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class ReviewHistoryTests: XCTestCase {
    private let project = String(repeating: "a", count: 64)
    private let revision = String(repeating: "b", count: 40)
    private let digest = String(repeating: "c", count: 64)
    private let stamp = "2026-12-17T12:00:00.000Z"

    private func snapshot(_ state: String = "disputed", integrity: String = "ok") throws -> ReviewHistory {
        let json = """
        {"version":1,"project":"\(project)","revision":"\(revision)","diffDigest":"\(digest)",
         "generatedAt":"\(stamp)","integrity":"\(integrity)","truncated":0,
         "findings":[{"id":"\(String(repeating: "1", count: 64))","status":"\(state)","blocking":true,
           "regression":true,"moves":1,"line":14,"lastRevision":"\(revision)","events":2},
          {"id":"\(String(repeating: "2", count: 64))","status":"fix-verified","blocking":false,
           "regression":false,"moves":0,"line":22,"lastRevision":"\(revision)","events":2}]}
        """
        return try JSONDecoder().decode(ReviewHistory.self, from: Data(json.utf8))
    }

    private func detail(_ finding: ReviewHistory.Finding, project otherProject: String? = nil,
                        revision otherRevision: String? = nil, digest otherDigest: String? = nil,
                        path: String = "src/example.swift") -> ReviewHistory.Detail {
        let observed = ReviewHistory.Event(kind: "observed", family: .gemini, revision: String(repeating: "e", count: 40),
            diffDigest: digest, at: stamp, path: path, line: 14, sourceRevision: nil, verdict: nil, reason: nil,
            supersededBy: nil, refs: ["source:14"])
        let decision = ReviewHistory.Event(kind: finding.status == .verified ? "fix-verified" : "verdict",
            family: .codex, revision: revision, diffDigest: digest, at: stamp, path: nil, line: nil, sourceRevision: nil,
            verdict: finding.status == .verified ? nil : .disputed, reason: "Recheck the fixture",
            supersededBy: nil, refs: ["smoke test"])
        return ReviewHistory.Detail(version: 1, project: otherProject ?? project, revision: otherRevision ?? revision,
            diffDigest: otherDigest ?? digest, id: finding.id, status: finding.status, blocking: finding.blocking,
            history: [observed, decision], truncated: 0)
    }

    func testReopenRequiresTheSameProjectFindingRevisionAndPatch() throws {
        let history = try snapshot()
        let first = history.findings[0]
        let second = history.findings[1]
        let reopened = try snapshot()
        XCTAssertTrue(reopened.accepts(detail(first), for: reopened.findings[0]))
        XCTAssertTrue(reopened.accepts(detail(second), for: reopened.findings[1]))
        XCTAssertFalse(reopened.accepts(detail(first), for: second))
        XCTAssertFalse(reopened.accepts(detail(first, project: digest), for: first))
        XCTAssertFalse(reopened.accepts(detail(first, revision: project), for: first))
        XCTAssertFalse(reopened.accepts(detail(first, digest: project), for: first))
        XCTAssertFalse(try snapshot(integrity: "damaged").accepts(detail(first), for: first))
        XCTAssertNotEqual(first.label, second.label)
    }

    func testEvidenceCannotEscapeTheSelectedCommit() throws {
        let history = try snapshot()
        let first = history.findings[0]
        for path in ["", "/absolute", "../outside", "src/../outside", ".Git/config", "C:\\outside", "a//b", "a\nb"] {
            XCTAssertFalse(history.accepts(detail(first, path: path), for: first), path)
        }
        XCTAssertFalse(ReviewHistory.commit("HEAD"))
        XCTAssertFalse(ReviewHistory.commit("deadbee"))
        let uncommitted = detail(first)
        let reader = ReviewHistoryReader(root: "/nonexistent", base: nil, author: .claude)
        XCTAssertNil(reader.source(uncommitted.history[0], in: uncommitted))
        XCTAssertThrowsError(try snapshot("future-resolution"))
    }

    func testResolutionsHaveDistinctSpokenLabels() {
        let statuses: [ReviewHistory.Status] = [.disputed, .confirmed, .expired, .refuted, .superseded, .verified, .claimed]
        XCTAssertEqual(Set(statuses.map(\.label)).count, statuses.count)
    }
}
