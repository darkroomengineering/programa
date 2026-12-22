import XCTest

/// Mac walkthrough for review findings in the Review panel's "Review history" section: one diff
/// with several findings, the same file name in two projects, a stale answer, and a fix that an
/// independent reviewer verified on a later revision.
final class ReviewFindingsWalkthroughUITests: WalkthroughUITestCase {
    private let stamp = "2026-12-17T12:00:00.000Z"
    private let blocker = String(repeating: "1", count: 64)
    private let confirmed = String(repeating: "2", count: 64)
    private let superseded = String(repeating: "3", count: 64)
    private let staleOne = String(repeating: "4", count: 64)
    private let betaBlocker = String(repeating: "5", count: 64)
    private let alphaProject = String(repeating: "a", count: 64)
    private let betaProject = String(repeating: "b", count: 64)
    private let firstDigest = String(repeating: "c", count: 64)
    private let fixDigest = String(repeating: "d", count: 64)
    private let betaDigest = String(repeating: "e", count: 64)

    private var engine: WalkthroughEngine!
    private var alpha: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        engine = try WalkthroughEngine(fixture: fixture)
        alpha = try fixture.makeRepository("alpha", marker: "alpha")
        try writeFirstRevision()
    }

    // MARK: Walkthrough

    /// Open a blocker by keyboard and inspect its evidence; stale and inaccessible evidence are
    /// labelled, every decision reads differently, and nothing reaches the terminal or Engine.
    func testBlockerEvidenceByKeyboard() throws {
        try launchApp(environment: engine.environment)
        let source = try openWorkspace(alpha, title: "Alpha review")
        try installEngine(through: source)
        let refsBefore = try fixture.refState(alpha)
        let review = try openReview(source)
        // Opening the review narrows the terminal and the shell redraws its prompt, so the text
        // the read-only check compares against is captured once the review is open.
        let before = try settledText(source)
        let codex = loadHistory(byKeyboard: true)
        capture("history-loaded")

        let rows = [blocker, confirmed, superseded, staleOne].map { finding($0) }
        XCTAssertEqual(rows[0].label, "Blocks review · Disputed · #11111111 · Line 14")
        XCTAssertEqual(rows[1].label, "Confirmed · #22222222 · Line 22")
        XCTAssertEqual(rows[2].label, "Replaced by another finding · #33333333 · Line 5")
        XCTAssertEqual(rows[3].label, "Blocks review · Open · #44444444 · Line 8")
        XCTAssertEqual(Set(rows.map(\.label)).count, rows.count, "each decision must read differently")
        requireText("An independent reviewer must check the fix.")

        // Keyboard: from the author button, Tab reaches the blocker; Space opens its evidence.
        expectFocus(codex, "the chosen author keeps keyboard focus")
        let byKeyboard = requireKeyboardReach(rows[0], "the blocker finding")
        if byKeyboard { app.typeKey(" ", modifierFlags: []) } else { revealAndClick(rows[0]) }
        let excerpt = require(element(containing: "› 14  // alpha 14"), "committed excerpt for line 14")
        if byKeyboard { expectFocus(rows[0], "focus stays on the finding while its evidence loads") }
        XCTAssertEqual(rows[0].value as? String, "Expanded")
        requireText("src/example.swift:14")
        requireText("Committed source")
        requireText("Recheck the fixture")
        requireText("smoke test")
        XCTAssertFalse(excerpt.label.contains("beta"))
        capture("blocker-evidence")

        // Inaccessible evidence: the recorded file is not in the reviewed commit.
        revealAndClick(rows[1])
        requireText("Committed source unavailable. Local edits may differ from this revision.")
        XCTAssertEqual(rows[1].value as? String, "Expanded")
        capture("inaccessible-evidence")

        // Stale evidence: Engine answers for another revision, claiming a verified fix.
        revealAndClick(rows[3])
        XCTAssertTrue(waitUntil(5) { rows[3].label.contains("This review changed or the evidence is unavailable") },
                      "stale label: \(spoken(rows[3]))")
        XCTAssertEqual(rows[3].label, "#44444444 · This review changed or the evidence is unavailable. Reload the history.")
        XCTAssertFalse(rows[3].label.contains("Fix independently verified"))
        capture("stale-evidence")
        // The stale answer cannot clear the blocker: reading the history again still lists it.
        revealAndClick(codex)
        XCTAssertTrue(waitUntil(8) { finding(staleOne).label == "Blocks review · Open · #44444444 · Line 8" },
                      "after reload: \(spoken(finding(staleOne)))")

        try assertReadOnly(source: source, review: review, before: before)
        XCTAssertEqual(try fixture.refState(alpha), refsBefore, "the walkthrough must not commit, merge or stage")
    }

    /// Two projects with the same file name keep their own evidence across a workspace change, and a
    /// revised fix shows as independently verified only after the review is refreshed.
    func testIdenticalFilenamesAcrossWorkspacesAndRevisedFix() throws {
        let beta = try fixture.makeRepository("beta", marker: "beta")
        let betaHead = try fixture.head(beta)
        try engine.respond(repo: "beta", author: "codex", summary(betaProject, betaHead, betaDigest, [
            row(betaBlocker, "disputed", blocking: true, line: 14, revision: betaHead, events: 2),
        ]))
        try engine.respond(repo: "beta", author: "codex", detail: betaBlocker, detail(betaProject, betaHead, betaDigest, betaBlocker, "disputed", blocking: true, [
            observed(betaHead, betaDigest, line: 14), verdict(betaHead, betaDigest, "disputed"),
        ]))

        try launchApp(environment: engine.environment)
        let alphaSource = try openWorkspace(alpha, title: "Alpha review")
        try installEngine(through: alphaSource)
        let alphaReview = try openReview(alphaSource)
        let alphaBefore = try settledText(alphaSource)
        loadHistory()
        revealAndClick(finding(blocker))
        let alphaExcerpt = require(element(containing: "› 14  // alpha 14"), "alpha excerpt")
        XCTAssertFalse(alphaExcerpt.label.contains("beta"))
        capture("alpha-evidence")

        // Workspace change: the second project shows its own src/example.swift.
        let betaSource = try openWorkspace(beta, title: "Beta review")
        let betaReview = try openReview(betaSource)
        let betaBefore = try settledText(betaSource)
        loadHistory()
        XCTAssertEqual(finding(betaBlocker).label, "Blocks review · Disputed · #55555555 · Line 14")
        revealAndClick(finding(betaBlocker))
        let betaExcerpt = require(element(containing: "› 14  // beta 14"), "beta excerpt")
        XCTAssertFalse(betaExcerpt.label.contains("alpha"), "beta must not show alpha's source: \(betaExcerpt.label)")
        capture("beta-evidence-same-filename")

        // Back to the first workspace: reopening selects alpha's source again.
        try selectWorkspace(alphaSource)
        loadHistory()
        revealAndClick(finding(blocker))
        let reopened = require(element(containing: "› 14  // alpha 14"), "alpha excerpt after the workspace change")
        XCTAssertFalse(reopened.label.contains("beta"))
        capture("alpha-reopened")

        // Change revision: commit the fix and let Engine report it. The open list is now stale.
        let firstHead = try fixture.head(alpha)
        var lines = (1...26).map { "// alpha \($0)" }
        lines[13] = "// fixed 14"
        try lines.joined(separator: "\n").write(to: alpha.appendingPathComponent("src/example.swift"), atomically: true, encoding: .utf8)
        try fixture.git(alpha, "commit", "-qam", "alpha: fix line 14")
        let fixedHead = try fixture.head(alpha)
        try writeFixedRevision(first: firstHead, fixed: fixedHead)
        let refsAfterFix = try fixture.refState(alpha)

        revealAndClick(finding(confirmed))
        XCTAssertTrue(waitUntil(6) { finding(confirmed).label.contains("This review changed or the evidence is unavailable") },
                      "selecting a finding after the revision moved: \(spoken(finding(confirmed)))")
        capture("revision-changed-prompts-reload")

        // Refresh the review, read the history again and see the verified fix.
        require(app.buttons["Refresh diff"], "Refresh diff button").click()
        loadHistory()
        XCTAssertTrue(waitUntil(8) { finding(blocker).label == "Fix independently verified · #11111111 · Line 14" },
                      "verified label: \(spoken(finding(blocker)))")
        revealAndClick(finding(blocker))
        requireText("› 14  // fixed 14")
        requireText("Earlier revision")
        requireText("Fix independently verified · Codex · \(fixedHead.prefix(10))")
        requireText("Disputed · Codex · \(firstHead.prefix(10))")
        capture("verified-fix")

        let labels = [
            "Blocks review · Disputed · #11111111 · Line 14", finding(confirmed).label,
            finding(superseded).label, finding(blocker).label,
        ]
        XCTAssertEqual(Set(labels).count, 4, "disputed, confirmed, superseded and verified read differently: \(labels)")

        try assertReadOnly(source: alphaSource, review: alphaReview, before: alphaBefore)
        try assertReadOnly(source: betaSource, review: betaReview, before: betaBefore)
        XCTAssertEqual(try fixture.refState(alpha), refsAfterFix, "the panel must not commit, merge or stage")
    }

    // MARK: Steps

    /// Writes the synthetic Engine's executable from the workspace shell, before the terminal
    /// text the read-only checks compare against is captured.
    private func installEngine(through terminal: Terminal) throws {
        _ = try settledText(terminal)
        _ = try socket.call("surface.send_text", ["surface_id": terminal.surface, "text": engine.installCommand + "\n"])
        XCTAssertTrue(waitUntil(10) { engine.isInstalled }, "synthetic Engine not installed: \(engine.report)")
    }

    private func openReview(_ source: Terminal) throws -> String {
        let result = try socket.call("review.open", [
            "surface_id": source.surface, "mode": "branch", "base_branch": "main", "focus": true,
        ])
        XCTAssertEqual(result["opened"] as? Bool, true, "review.open: \(result)")
        return try XCTUnwrap(result["surface_id"] as? String)
    }

    /// Expands "Review history" and reads it as Codex, the synthetic author. `byKeyboard` reaches
    /// the author button from the terminal with Focus Pane Right (Cmd-Option-Right) and Tab.
    @discardableResult
    private func loadHistory(byKeyboard: Bool = false) -> XCUIElement {
        let codex = element("review.history.author.codex")
        expandDisclosure("Review history", revealing: codex)
        _ = require(codex, "Codex author button")
        if byKeyboard, reachReviewPanelFromTerminal(codex) {
            app.typeKey(" ", modifierFlags: [])
        } else {
            codex.click()
        }
        let anyFinding = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "review.history.finding.")).firstMatch
        if !anyFinding.waitForExistence(timeout: 12) {
            attach(engine.report, named: "synthetic Engine: bun attributes and calls")
        }
        _ = require(anyFinding, "a finding", timeout: 1)
        return codex
    }

    /// Focus Pane Left puts keyboard focus in the terminal; Focus Pane Right must move it into the
    /// review panel before any Tab, or the Tab presses would type into the terminal.
    private func reachReviewPanelFromTerminal(_ target: XCUIElement) -> Bool {
        app.typeKey(.leftArrow, modifierFlags: [.command, .option])
        app.typeKey(.rightArrow, modifierFlags: [.command, .option])
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true"))
            .allElementsBoundByIndex
        guard !focused.contains(where: { $0.elementType == .textView }) else {
            attachHierarchy("focus after Focus Pane Right")
            let keepGoing = continueAfterFailure
            continueAfterFailure = true
            XCTFail("Focus Pane Right left keyboard focus in the terminal: \(focused.map(spoken))")
            continueAfterFailure = keepGoing
            return false
        }
        return requireKeyboardReach(target, "the review panel's Codex author from the terminal")
    }

    private func finding(_ id: String) -> XCUIElement {
        element("review.history.finding.\(id)")
    }

    /// The panel read history only: no terminal input, comments, approvals or Engine writes.
    private func assertReadOnly(source: Terminal, review: String, before: String) throws {
        XCTAssertEqual(try settledText(source), before, "the source terminal received input")
        let comments = try socket.call("review.comment.list", ["workspace_id": source.workspace, "surface_id": review])
        XCTAssertTrue((comments["comments"] as? [Any] ?? []).isEmpty, "comments: \(comments)")
        try assertNoApprovalRecorded()
        let calls = engine.calls
        attach(calls.joined(separator: "\n"), named: "engine calls")
        XCTAssertFalse(calls.isEmpty)
        let read = try NSRegularExpression(pattern: #" findings --author codex( --detail [0-9a-f]{64})? --base main$"#)
        for call in calls {
            XCTAssertNotNil(read.firstMatch(in: call, range: NSRange(call.startIndex..., in: call)),
                            "Engine was asked for more than a read: \(call)")
        }
    }

    // MARK: Engine fixtures

    private func writeFirstRevision() throws {
        let head = try fixture.head(alpha)
        let main = try fixture.git(alpha, "rev-parse", "main")
        try engine.respond(repo: "alpha", author: "codex", summary(alphaProject, head, firstDigest, [
            row(blocker, "disputed", blocking: true, line: 14, revision: head, events: 2),
            row(confirmed, "confirmed", blocking: false, line: 22, revision: head, events: 2),
            row(superseded, "superseded", blocking: false, line: 5, revision: head, events: 2),
            row(staleOne, "open", blocking: true, line: 8, revision: head, events: 2),
        ]))
        try engine.respond(repo: "alpha", author: "codex", detail: blocker, detail(alphaProject, head, firstDigest, blocker, "disputed", blocking: true, [
            observed(head, firstDigest, line: 14), verdict(head, firstDigest, "disputed"),
        ]))
        try engine.respond(repo: "alpha", author: "codex", detail: confirmed, detail(alphaProject, head, firstDigest, confirmed, "confirmed", blocking: false, [
            observed(head, firstDigest, line: 22, path: "src/missing.swift"), verdict(head, firstDigest, "confirmed"),
        ]))
        try engine.respond(repo: "alpha", author: "codex", detail: superseded, detail(alphaProject, head, firstDigest, superseded, "superseded", blocking: false, [
            observed(head, firstDigest, line: 5), verdict(head, firstDigest, "superseded", supersededBy: blocker),
        ]))
        // Evidence recorded for another revision that claims the blocker is fixed.
        try engine.respond(repo: "alpha", author: "codex", detail: staleOne, detail(alphaProject, main, firstDigest, staleOne, "fix-verified", blocking: false, [
            observed(main, firstDigest, line: 8), ["kind": "fix-verified", "family": "codex", "revision": main, "diffDigest": firstDigest, "at": stamp, "refs": []],
        ]))
    }

    private func writeFixedRevision(first: String, fixed: String) throws {
        try engine.respond(repo: "alpha", author: "codex", summary(alphaProject, fixed, fixDigest, [
            row(blocker, "fix-verified", blocking: false, line: 14, revision: fixed, events: 4),
            row(confirmed, "confirmed", blocking: false, line: 22, revision: fixed, events: 2),
            row(superseded, "superseded", blocking: false, line: 5, revision: fixed, events: 2),
        ]))
        try engine.respond(repo: "alpha", author: "codex", detail: blocker, detail(alphaProject, fixed, fixDigest, blocker, "fix-verified", blocking: false, [
            observed(first, firstDigest, line: 14), verdict(first, firstDigest, "disputed"),
            observed(fixed, fixDigest, line: 14),
            ["kind": "fix-verified", "family": "codex", "revision": fixed, "diffDigest": fixDigest, "at": stamp, "refs": ["regression test"]],
        ]))
        try engine.respond(repo: "alpha", author: "codex", detail: confirmed, detail(alphaProject, fixed, fixDigest, confirmed, "confirmed", blocking: false, [
            observed(fixed, fixDigest, line: 22, path: "src/missing.swift"), verdict(fixed, fixDigest, "confirmed"),
        ]))
    }

    private func summary(_ project: String, _ revision: String, _ digest: String, _ findings: [[String: Any]]) -> [String: Any] {
        ["version": 1, "project": project, "revision": revision, "diffDigest": digest, "generatedAt": stamp,
         "integrity": "ok", "truncated": 0, "findings": findings]
    }

    private func row(_ id: String, _ status: String, blocking: Bool, line: Int, revision: String, events: Int) -> [String: Any] {
        ["id": id, "status": status, "blocking": blocking, "regression": false, "moves": 0, "line": line,
         "lastRevision": revision, "events": events]
    }

    private func detail(_ project: String, _ revision: String, _ digest: String, _ id: String, _ status: String,
                        blocking: Bool, _ history: [[String: Any]]) -> [String: Any] {
        ["version": 1, "project": project, "revision": revision, "diffDigest": digest, "id": id, "status": status,
         "blocking": blocking, "history": history, "truncated": 0]
    }

    private func observed(_ revision: String, _ digest: String, line: Int, path: String = "src/example.swift") -> [String: Any] {
        ["kind": "observed", "family": "gemini", "revision": revision, "diffDigest": digest, "at": stamp, "path": path,
         "line": line, "sourceRevision": revision, "refs": ["source:\(line)"]]
    }

    private func verdict(_ revision: String, _ digest: String, _ verdict: String, supersededBy: String? = nil) -> [String: Any] {
        var event: [String: Any] = ["kind": "verdict", "family": "codex", "revision": revision, "diffDigest": digest,
                                    "at": stamp, "verdict": verdict, "reason": "Recheck the fixture", "refs": ["smoke test"]]
        if let supersededBy { event["supersededBy"] = supersededBy }
        return event
    }
}
