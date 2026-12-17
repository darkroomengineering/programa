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

    func testCommittedEvidenceIsScopedToProjectAndRevision() throws {
        let files = FileManager.default
        let temp = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: temp) }

        func commit(_ root: URL, _ marker: String) throws -> String {
            let src = root.appendingPathComponent("src")
            try files.createDirectory(at: src, withIntermediateDirectories: true)
            let lines = (1...26).map { "// \(marker) \($0)" }.joined(separator: "\n")
            try lines.write(to: src.appendingPathComponent("example.swift"), atomically: true, encoding: .utf8)
            func git(_ args: String...) throws -> String {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                process.environment = ["HOME": temp.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
                process.currentDirectoryURL = root
                process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid"] + args
                let output = Pipe()
                let errOutput = Pipe()
                process.standardOutput = output
                process.standardError = errOutput
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                let errData = errOutput.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    let stderrText = String(decoding: errData, as: UTF8.self)
                    throw NSError(domain: "ReviewHistoryTests", code: Int(process.terminationStatus),
                                  userInfo: [NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")) failed (\(process.terminationStatus)): \(stderrText)"])
                }
                return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            _ = try git("init", "-q")
            _ = try git("add", "src/example.swift")
            _ = try git("commit", "-qm", marker)
            return try git("rev-parse", "HEAD")
        }

        let a = temp.appendingPathComponent("a")
        let b = temp.appendingPathComponent("b")
        let original = try commit(a, "first")
        let other = try commit(b, "second")
        let reader = ReviewHistoryReader(root: a.path, base: nil, author: .claude)
        let neighbor = ReviewHistoryReader(root: b.path, base: nil, author: .claude)
        let initial = try snapshot()
        func report(_ revision: String, project: String, patch: String, verified: Bool = false) -> ReviewHistory {
            let rows = initial.findings.map { row in
                ReviewHistory.Finding(id: row.id, status: verified ? .verified : .disputed, blocking: !verified,
                    regression: false, line: row.line, moves: 0, lastRevision: revision, events: 2)
            }
            return ReviewHistory(version: 1, project: project, revision: revision, diffDigest: patch,
                                 integrity: "ok", generatedAt: stamp, findings: rows, truncated: 0)
        }
        func evidence(_ history: ReviewHistory, _ row: ReviewHistory.Finding) -> ReviewHistory.Detail {
            let observation = ReviewHistory.Event(kind: "observed", family: .gemini, revision: history.revision,
                diffDigest: history.diffDigest, at: stamp, path: "src/example.swift", line: row.line,
                sourceRevision: history.revision, verdict: nil, reason: nil, supersededBy: nil, refs: [])
            let decision = ReviewHistory.Event(kind: row.blocking ? "verdict" : "fix-verified", family: .codex,
                revision: history.revision, diffDigest: history.diffDigest, at: stamp, path: nil, line: nil,
                sourceRevision: nil, verdict: row.blocking ? .disputed : nil, reason: nil, supersededBy: nil, refs: [])
            return ReviewHistory.Detail(version: 1, project: history.project, revision: history.revision,
                diffDigest: history.diffDigest, id: row.id, status: row.status, blocking: row.blocking,
                history: [observation, decision], truncated: 0)
        }

        let before = report(original, project: project, patch: digest)
        let adjacent = report(other, project: digest, patch: project)
        for row in before.findings {
            let detail = evidence(before, row)
            XCTAssertTrue(before.accepts(detail, for: row))
            let excerpt = try XCTUnwrap(reader.source(detail.history[0], in: detail))
            XCTAssertTrue(excerpt.contains("› \(row.line)  // first \(row.line)"))
            XCTAssertNil(neighbor.source(detail.history[0], in: detail))
            XCTAssertFalse(adjacent.accepts(detail, for: row))
        }
        let local = evidence(adjacent, adjacent.findings[0])
        XCTAssertTrue(try XCTUnwrap(neighbor.source(local.history[0], in: local)).contains("// second 14"))
        let changed = try commit(a, "fixed")
        let after = report(changed, project: project, patch: project, verified: true)
        let fix = evidence(after, after.findings[1])
        XCTAssertFalse(before.accepts(fix, for: before.findings[1]))
        XCTAssertTrue(before.findings[1].blocking)
        XCTAssertNil(reader.source(evidence(before, before.findings[1]).history[0], in: fix))
        XCTAssertTrue(after.accepts(fix, for: after.findings[1]))
        XCTAssertFalse(after.findings[1].blocking)
        XCTAssertTrue(try XCTUnwrap(reader.source(fix.history[0], in: fix)).contains("// fixed 22"))
    }

    func testFindingAccessibilityDistinguishesUnavailableEvidenceFromDecisions() throws {
        let states: [ReviewHistory.Status] = [.disputed, .confirmed, .superseded, .expired, .verified]
        let labels = try states.map { status in
            let row = try snapshot(status.rawValue).findings[0]
            let spoken = row.spokenLabel(stale: false)
            XCTAssertTrue(spoken.contains(status.label))
            return spoken
        }
        let stale = try snapshot().findings[1].spokenLabel(stale: true)
        XCTAssertTrue(stale.contains(ReviewHistoryView.staleMessage))
        XCTAssertFalse(stale.contains(ReviewHistory.Status.verified.label))
        XCTAssertEqual(Set(labels + [stale]).count, states.count + 1)
    }
}
