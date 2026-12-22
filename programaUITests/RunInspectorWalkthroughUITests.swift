import AppKit
import XCTest

/// Mac walkthrough for the Run Inspector in the Review panel's turn timeline: pasted Engine attempt
/// summaries in every state, an attempt comparison, the kept selection, and the copied diagnostics.
final class RunInspectorWalkthroughUITests: WalkthroughUITestCase {
    private let seeds = ["token": "sk-fake-123", "id": "raw-id-456", "summary": "private summary",
                         "path": "/private/example", "command": "echo sensitive"]
    private let allowedKeys: Set<String> = [
        "capturedAt", "stale", "statusAtCapture", "reason", "evidence", "retries", "durationMs", "inputTokens",
        "outputTokens", "cacheReadTokens", "cacheWriteTokens", "reasoningTokens", "totalTokens",
    ]
    private var savedPasteboard: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedPasteboard = NSPasteboard.general.string(forType: .string)
    }

    override func tearDown() {
        NSPasteboard.general.clearContents()
        if let savedPasteboard { NSPasteboard.general.setString(savedPasteboard, forType: .string) }
        super.tearDown()
    }

    /// Every state reads as recorded at capture time, an old snapshot is flagged as outdated, and
    /// missing counts stay unknown.
    func testEveryRunStateReadsAsACapturedRecord() throws {
        try openInspector()

        // Unavailable: a paste with extra private fields is refused and none of it is shown.
        var invalid = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(snapshot([attempt()]).utf8)) as? [String: Any])
        var row = try XCTUnwrap((invalid["attempts"] as? [[String: Any]])?.first)
        for (key, value) in seeds { row[key] = value }
        invalid["attempts"] = [row]
        paste(String(decoding: try JSONSerialization.data(withJSONObject: invalid), as: UTF8.self))
        requireText("Snapshot unavailable. Paste a valid Engine export with at least one attempt.")
        for value in seeds.values { requireAbsent(value) }
        capture("unavailable")

        let states: [(String, Int, String, String)] = [
            ("running", 0, "running", "Running at capture. Check the workspace."),
            ("approval", 0, "blocked-approval", "Waiting for approval. Review the request in its workspace."),
            ("policy", 0, "blocked-policy", "Blocked by policy. Check project permissions."),
            ("running", 1, "retrying", "Retrying at capture. Check the workspace."),
            ("cancelled", 0, "canceled", "Canceled. Check any partial work."),
            ("error", 0, "failed", "Failed. Inspect the error before retrying."),
            ("completed", 0, "finished", "Finished. Review the result."),
        ]
        for (reason, retry, name, status) in states {
            pasteAndConfirm(snapshot([attempt(retry: retry, reason: reason)]))
            requireText("Latest report · \(status)")
            requireAbsent("Outdated or clock mismatch")
            capture("state-\(name)")
        }

        // Stale: a running record from two hours ago is outdated, never a live worker.
        pasteAndConfirm(snapshot([attempt(reason: "running", usage: nil, duration: nil)], updated: Date().addingTimeInterval(-7200)))
        requireText("Outdated or clock mismatch. Get a fresh snapshot.")
        requireText("Latest report · Running at capture. Check the workspace.")
        XCTAssertTrue(labeled("Snapshot age (min)", "120") || labeled("Snapshot age (min)", "119"), "snapshot age")
        for label in ["Time (ms)", "Input tokens", "Output tokens", "Cache read", "Total tokens"] {
            XCTAssertTrue(labeled(label, "Unavailable"), "\(label) must stay unknown")
        }
        XCTAssertTrue(labeled("Last attempt with passing evidence", "Unavailable"))
        capture("stale-running-unknown-counts")
    }

    /// Two attempts show a cache hit, a context increase and a model switch as reported values; the
    /// attempt chosen by keyboard survives re-confirmation, and the copied diagnostics hold only
    /// allowlisted fields.
    func testAttemptComparisonSelectionAndPrivateDiagnostics() throws {
        let workspace = try openInspector()
        let comparison = twoAttempts()
        pasteAndConfirm(comparison)
        requireText("Previous → selected · #1 → #2")
        XCTAssertTrue(labeled("Model", "claude-opus-5-5 → gpt-6.3-astra"), "model switch")
        XCTAssertTrue(labeled("Input tokens", "10002 → 20000"), "context increase")
        XCTAssertTrue(labeled("Cache read", "9000 → 20"), "cache hit on the first attempt")
        requireText("Reported values only.")
        requireText("context size and routing reasons are unavailable")
        capture("comparison")

        let picker = chooseFirstAttempt()
        requireText("Timed out. Check what finished before retrying.")
        app.typeKey(.tab, modifierFlags: [])
        XCTAssertTrue(String(describing: picker.value ?? "").contains("#1"), "moving focus keeps the attempt")
        capture("attempt-1-selected")

        // Re-pasting and confirming the same snapshot restores the chosen attempt.
        pasteAndConfirm(comparison)
        XCTAssertTrue(waitUntil(3) { String(describing: element("review.inspector.attempt").value ?? "").contains("#1") },
                      "re-confirmed selection: \(spoken(element("review.inspector.attempt")))")

        // Copy diagnostics: only allowlisted fields reach the pasteboard.
        NSPasteboard.general.clearContents()
        click("review.inspector.copy")
        requireText("Diagnostics copied")
        let copied = try XCTUnwrap(NSPasteboard.general.string(forType: .string), "nothing was copied")
        attach(copied, named: "copied diagnostics")
        let keys = Set(copied.split(separator: "\n").map { String($0.prefix { $0 != "=" }) })
        XCTAssertTrue(keys.isSubset(of: allowedKeys), "unexpected fields: \(keys.subtracting(allowedKeys))")
        for expected in ["statusAtCapture=failed", "reason=timeout", "evidence=missing", "retries=0",
                         "inputTokens=10002", "cacheReadTokens=9000"] {
            XCTAssertTrue(copied.contains(expected), "missing \(expected)")
        }
        let forbidden = Array(seeds.values) + [workspace.workspace, workspace.surface, fixture.root.path, "claude", "codex",
                                               "gpt-6.3-astra", "opus", "alpha"]
        for value in forbidden {
            XCTAssertFalse(copied.localizedCaseInsensitiveContains(value), "diagnostics leaked \(value)")
        }
        capture("diagnostics-copied")
        try assertNoApprovalRecorded()
    }

    /// The panel says it cannot verify a snapshot or show live activity, "Copy diagnostics" has a
    /// spoken name, and an invalid paste leaves nothing of the record that was on screen.
    func testOfflineNoticeAndInvalidPasteClearsRecord() throws {
        try openInspector()
        let notice = "This offline view cannot verify the source or show live activity."
        requireText(notice)

        let valid = snapshot([
            attempt(order: 1, harness: "codex", model: "gpt-6.3-astra", reason: "completed"),
            attempt(order: 2, harness: "claude", reason: "running"),
        ])
        let record = ["Latest report", "Previous → selected", "Snapshot age (min)", "Last attempt with passing evidence",
                      "Reported values only.", "gpt-6.3-astra", "claude-opus-5-5"]
        let invalidPastes = [("text that is not a snapshot", "not a snapshot"),
                             ("an unknown schema version", valid.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2"))]
        for (what, invalid) in invalidPastes {
            XCTAssertNotEqual(invalid, valid)
            pasteAndConfirm(valid)
            // A running attempt still reads as a record from capture time, under the same notice.
            requireText("Latest report · Running at capture. Check the workspace.")
            requireText(notice)
            for text in record { requireText(text) }
            XCTAssertEqual(require(element("review.inspector.copy"), "copy button").label, "Copy diagnostics")

            paste(invalid)
            requireInvalidPaste(clears: record, what)
            requireText(notice)
        }
        capture("invalid-paste-cleared-the-record")

        // A snapshot still waiting for its project confirmation is dropped as well.
        paste(valid)
        _ = require(element("review.inspector.confirm"), "project confirmation")
        paste("not a snapshot")
        requireInvalidPaste(clears: record, "an unconfirmed snapshot")
    }

    /// Quitting and restoring the saved session brings the review panel back in a workspace with a
    /// new ID, and confirming the same snapshot there still shows the attempt chosen before the quit.
    func testChosenAttemptSurvivesRelaunch() throws {
        let quitAtOnce = ["-warnBeforeQuitShortcut", "NO"]
        let before = try openInspector(arguments: quitAtOnce)
        let comparison = twoAttempts()
        pasteAndConfirm(comparison)
        chooseFirstAttempt()
        capture("chosen-before-quit")

        socket.close()
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "Command-Q did not quit the app")
        // A test launch skips the automatic restore but still archives the session it found.
        try launchApp(arguments: quitAtOnce)
        let result = try socket.call("snapshot.restore", ["id": "latest"])
        XCTAssertNotNil(result["restored"], "snapshot.restore: \(result)")

        expandInspector()
        XCTAssertThrowsError(try socket.call("workspace.select", ["workspace_id": before.workspace]),
                             "the restored workspace kept its ID, so this proves nothing about a restart") { error in
            guard case WalkthroughSocketError.rpc = error else { return XCTFail("\(error)") }
        }
        pasteAndConfirm(comparison)
        let picker = element("review.inspector.attempt")
        XCTAssertTrue(waitUntil(3) { String(describing: picker.value ?? "").contains("#1") },
                      "the chosen attempt was forgotten: \(spoken(picker))")
        requireText("Timed out. Check what finished before retrying.")
        capture("chosen-after-relaunch")
    }

    // MARK: Steps

    /// Opens the attempt picker and chooses the first attempt with the arrow keys.
    @discardableResult
    private func chooseFirstAttempt() -> XCUIElement {
        let picker = require(element("review.inspector.attempt"), "attempt picker")
        XCTAssertEqual(picker.label, "Attempt")
        XCTAssertTrue(String(describing: picker.value ?? "").contains("#2"), "default is the latest: \(spoken(picker))")
        click("review.inspector.attempt")
        app.typeKey(.upArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitUntil(3) { String(describing: picker.value ?? "").contains("#1") }, "picker: \(spoken(picker))")
        return picker
    }

    private func requireInvalidPaste(clears record: [String], _ what: String) {
        requireText("Snapshot unavailable. Paste a valid Engine export with at least one attempt.")
        for text in record { requireAbsent(text) }
        for control in ["review.inspector.attempt", "review.inspector.copy", "review.inspector.confirm"] {
            XCTAssertFalse(element(control).exists, "\(control) is still on screen after \(what)")
        }
    }

    @discardableResult
    private func openInspector(arguments: [String] = []) throws -> Terminal {
        let repo = try fixture.makeRepository("alpha", marker: "alpha")
        try launchApp(arguments: arguments)
        let source = try openWorkspace(repo, title: "Run inspector")
        setMainWindowWidth(900) // the app's first-launch width, whatever size an earlier test left
        let opened = try socket.call("review.open", ["surface_id": source.surface, "mode": "branch", "base_branch": "main", "focus": true])
        XCTAssertEqual(opened["opened"] as? Bool, true, "review.open: \(opened)")
        expandInspector()
        XCTAssertEqual(element("review.inspector.paste").label, "Paste snapshot")
        capture("inspector-open")
        return source
    }

    private func expandInspector() {
        require(app.buttons["Toggle turn checkpoint timeline"], "timeline toggle").click()
        expandDisclosure("Run Inspector", revealing: element("review.inspector.paste"))
    }

    /// A row that reads `label` with `value`: one combined element, or two on the same line.
    private func labeled(_ label: String, _ value: String) -> Bool {
        let found = waitUntil(5) {
            let labels = elements(containing: label)
            if labels.contains(where: { spoken($0).contains(value) }) { return true }
            let values = elements(containing: value)
            return labels.contains { name in values.contains { abs($0.frame.midY - name.frame.midY) < 8 } }
        }
        if !found { attachHierarchy("\(label) = \(value)") }
        return found
    }

    private func click(_ identifier: String) {
        let target = require(element(identifier), identifier)
        // The inspector's own scroll view is the smallest one holding its controls.
        let scroller = app.scrollViews.containing(.any, identifier: "review.inspector.paste").allElementsBoundByIndex
            .min { $0.frame.height < $1.frame.height }
        if let scroller {
            reveal(target, within: scroller)
            if !scroller.frame.contains(target.frame) {
                attachHierarchy("not revealed \(identifier)")
                XCTFail("\(identifier) stays outside the inspector's visible area: \(target.frame) vs \(scroller.frame)")
            }
        }
        target.click()
    }

    private func paste(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        click("review.inspector.paste")
    }

    private func pasteAndConfirm(_ text: String) {
        paste(text)
        let confirm = require(element("review.inspector.confirm"), "project confirmation")
        XCTAssertEqual(confirm.label, "I confirm this snapshot is from this project")
        click("review.inspector.confirm")
        _ = require(element("review.inspector.attempt"), "attempt picker")
    }

    // MARK: Engine v1 attempt exports

    /// A timed-out attempt and its passing retry on another model.
    private func twoAttempts() -> String {
        snapshot([
            attempt(order: 1, harness: "claude", model: "claude-opus-5-5", reason: "timeout", evidence: "missing",
                    usage: ["inputTokens": 10002, "outputTokens": 100, "cacheReadTokens": 9000, "cacheWriteTokens": 1000,
                            "reasoningTokens": nil, "totalTokens": 10102], duration: 2100),
            attempt(order: 2, retry: 1, harness: "codex", model: "gpt-6.3-astra", reason: "completed", evidence: "pass",
                    usage: ["inputTokens": 20000, "outputTokens": 5, "cacheReadTokens": 20, "cacheWriteTokens": nil,
                            "reasoningTokens": 2, "totalTokens": 20005], duration: 412),
        ])
    }

    private func snapshot(_ attempts: [[String: Any]], updated: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var totals: [String: Any] = [:]
        for key in ["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens", "reasoningTokens", "totalTokens"] {
            let values = attempts.compactMap { ($0["usage"] as? [String: Any])?[key] as? Int }
            totals[key] = values.isEmpty ? NSNull() : values.reduce(0, +)
        }
        let object: [String: Any] = ["schemaVersion": 1, "updatedAt": formatter.string(from: updated),
                                     "attempts": attempts, "truncated": 0, "totals": totals]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func attempt(order: Int = 1, retry: Int = 0, harness: String = "claude", model: String? = "claude-opus-5-5",
                         reason: String = "running", evidence: String? = nil,
                         usage: [String: Int?]? = ["inputTokens": 900, "outputTokens": 30, "cacheReadTokens": 400,
                                                   "cacheWriteTokens": 0, "reasoningTokens": 10, "totalTokens": 930],
                         duration: Int? = 1500) -> [String: Any] {
        let outcomes = ["completed": "succeeded", "running": "in_progress", "cancelled": "cancelled",
                        "approval": "escalated", "policy": "escalated", "timeout": "failed", "error": "failed"]
        var counts: [String: Any] = [:]
        for key in ["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens", "reasoningTokens", "totalTokens"] {
            counts[key] = (usage?[key] ?? nil).map { $0 as Any } ?? NSNull()
        }
        return ["order": order, "retry": retry, "harness": harness, "model": model.map { $0 as Any } ?? NSNull(),
                "durationMs": duration.map { $0 as Any } ?? NSNull(), "outcome": outcomes[reason] ?? "failed",
                "evidence": evidence ?? (reason == "completed" ? "pass" : "missing"), "stopReason": reason, "usage": counts]
    }
}
