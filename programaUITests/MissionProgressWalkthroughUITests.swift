import XCTest

/// Mac walkthrough for Engine mission progress: the bundled CLI reports a mission snapshot to one
/// chosen workspace, whose sidebar row then reads verified stage progress, the recommendation, a
/// shared-slot wait or the decision Engine needs. Status never offers an approval control.
final class MissionProgressWalkthroughUITests: WalkthroughUITestCase {
    private let secret = "sk-mission-secret-77"

    func testMissionProgressInChosenWorkspace() throws {
        let cli = try XCTUnwrap(fixture.cliPath, "the app's bundled programa CLI was not found")
        let work = fixture.url("mission")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try launchApp()
        let chosen = try openWorkspace(work, title: "Mission chosen")
        let other = try openWorkspace(work, title: "Mission other")
        let chosenBefore = try settledText(chosen)
        let otherBefore = try settledText(other)
        let row = require(element("sidebarWorkspace.\(chosen.workspace)"), "chosen workspace row")

        let steps: [(name: String, snapshot: [String: Any], sidebar: String, next: String)] = [
            ("ready", mission("ready", total: 5, completed: 2, ready: 3, slots: 2, recommended: 2),
             "2/5 · Recommended workers: 2", "Ready. Recommended workers: 2."),
            ("running", mission("running", total: 5, completed: 2, running: 2, slots: 0),
             "2/5 · 2 running", "Work is running. Check again after the active stages finish."),
            ("shared-slot-wait", mission("capacity", total: 5, completed: 2, ready: 3, slots: 0),
             "2/5 · Waiting for a worker slot", "Waiting for a free worker slot."),
            ("approval", mission("approval", total: 5, completed: 3, slots: 2),
             "3/5 · Approval needed in Engine", "Decide in Engine whether to approve this step. This report grants no access."),
            ("blocked", mission("blocked", total: 5, completed: 3, slots: 2),
             "3/5 · Blocked in Engine", "Blocked. Check the run status in Engine to see why."),
        ]
        for step in steps {
            let json = try encode(step.snapshot)
            let summary = try fixture.run(cli, ["mission"], stdin: json)
            XCTAssertEqual(summary.status, 0, "mission \(step.name): \(summary.stderr)")
            XCTAssertTrue(summary.stdout.contains(step.next), "mission \(step.name) next step: \(summary.stdout)")

            let report = try fixture.run(cli, ["--socket", socketPath, "mission-status", "--workspace", chosen.workspace], stdin: json)
            XCTAssertEqual(report.status, 0, "mission-status \(step.name): \(report.stderr)")
            XCTAssertEqual(try missionStatus(chosen), step.sidebar)
            XCTAssertTrue(waitUntil(5) { element(containing: step.sidebar).exists }, "sidebar shows “\(step.sidebar)”")
            XCTAssertTrue(waitUntil(3) { spoken(row).contains(step.sidebar) },
                          "VoiceOver reads the chosen row without its mission status: \(spoken(row))")
            capture("mission-\(step.name)")
        }

        // Status and decisions stay apart: no control in the window approves anything.
        let approve = app.descendants(matching: .button)
            .matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "Approve", "Grant")).firstMatch
        XCTAssertFalse(approve.exists, "a status row offered an approval control: \(spoken(approve))")

        // Invalid input is refused, never echoed, and leaves the last good status in place.
        let invalid: [(String, String)] = [
            ("extra-field", try encode(mission("blocked", total: 5, completed: 3, slots: 2).merging(["token": secret]) { $1 })),
            ("inconsistent", try encode(mission("ready", total: 2, completed: 3, ready: 1, slots: 1, recommended: 1))),
            ("approval-as-ready", try encode(mission("approved", total: 5, completed: 3, slots: 2))),
            ("not-json", "approve \(secret)"),
        ]
        for (name, input) in invalid {
            let result = try fixture.run(cli, ["--socket", socketPath, "mission-status", "--workspace", chosen.workspace], stdin: input)
            XCTAssertNotEqual(result.status, 0, "\(name) was accepted")
            XCTAssertTrue(result.stderr.contains("Expected an Engine v1 mission snapshot. Use blueprints mission --json."),
                          "\(name): \(result.stderr)")
            XCTAssertFalse((result.stdout + result.stderr).contains(secret), "\(name) echoed its input")
        }
        let wrongTarget = try fixture.run(cli, ["--socket", socketPath, "mission-status", "--workspace", "Mission chosen"],
                                          stdin: try encode(steps[0].snapshot))
        XCTAssertNotEqual(wrongTarget.status, 0, "a workspace name must not stand in for a UUID or ref")
        XCTAssertEqual(try missionStatus(chosen), "3/5 · Blocked in Engine")
        requireAbsent(secret)

        // Only the chosen workspace changed, and no agent received input.
        XCTAssertNil(try missionStatus(other), "the other workspace gained a mission status")
        XCTAssertEqual(try settledText(chosen), chosenBefore)
        XCTAssertEqual(try settledText(other), otherBefore)
        try assertNoApprovalRecorded()
        capture("mission-final")
    }

    // MARK: Helpers

    private func mission(_ phase: String, total: Int, completed: Int, running: Int = 0, ready: Int = 0,
                         slots: Int, recommended: Int = 0) -> [String: Any] {
        ["version": 1, "phase": phase, "total": total, "completed": completed, "running": running,
         "ready": ready, "slots": slots, "recommended": recommended]
    }

    private func encode(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func missionStatus(_ terminal: Terminal) throws -> String? {
        let result = try socket.call("workspace.list_status", ["workspace_id": terminal.workspace])
        let entries = result["entries"] as? [[String: Any]] ?? []
        return entries.first { $0["key"] as? String == "engine.mission" }?["value"] as? String
    }
}
