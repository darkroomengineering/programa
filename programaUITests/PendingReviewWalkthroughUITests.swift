import XCTest

/// Mac walkthrough for pending reviews in the notifications popover: a large and a small review,
/// identical mirrors that collapse only within one project and revision, a changed HEAD and a
/// source that closes, all by keyboard and without sending, approving or merging anything.
final class PendingReviewWalkthroughUITests: WalkthroughUITestCase {
    func testPendingReviewsByKeyboard() throws {
        let large = try repository("large", files: 12)
        let small = try repository("small", files: 1)
        let clone = fixture.url("repos/large-clone")
        try fixture.git(fixture.url("repos"), "clone", "-q", large.path, clone.path)
        try launchApp()

        // Each workspace runs one agent turn that edits files. Mirror one and two share a project.
        let mirrorOne = try openWorkspace(large, title: "Large mirror one")
        let mirrorTwo = try openWorkspace(large, title: "Large mirror two")
        let cloned = try openWorkspace(clone, title: "Large clone")
        let smallWork = try openWorkspace(small, title: "Small review")
        let all = [mirrorOne, mirrorTwo, cloned, smallWork]
        for terminal in all { try report(terminal, "working") }
        // The baseline probe runs off-main; give it time to record the clean tree.
        Thread.sleep(forTimeInterval: 2.5)
        try edit(large, files: 12)
        try edit(clone, files: 12)
        try edit(small, files: 1)
        let before = try Dictionary(uniqueKeysWithValues: all.map { ($0.surface, try settledText($0)) })
        let refs = try [large, small, clone].map(fixture.refState)
        for terminal in all { try report(terminal, "idle") }

        let largeHead = String(try fixture.head(large).prefix(7))
        let smallHead = String(try fixture.head(small).prefix(7))
        app.typeKey("i", modifierFlags: .command)
        XCTAssertTrue(waitUntil(15) { pendingRows().count == 3 }, "rows: \(pendingRows().map(spoken))")
        let labels = pendingRows().map(\.label)
        attach(labels.joined(separator: "\n"), named: "pending review rows as read")
        capture("pending-reviews")

        // Mirrors in the same project and revision collapse and keep both sources; the clone,
        // a separate project with identical content, does not join them.
        let mirrored = try XCTUnwrap(pendingRows().first { $0.label.contains("2 identical sources") }, "\(labels)")
        XCTAssertTrue(mirrored.label.contains("12 files changed"), mirrored.label)
        XCTAssertTrue(mirrored.label.contains("HEAD \(largeHead)"), mirrored.label)
        XCTAssertTrue(mirrored.label.contains("Threads unknown (no PR)"), mirrored.label)
        let sources = sourceButtons()
        XCTAssertEqual(sources.count, 2, "both mirror sources stay choosable: \(sources.map(\.label))")
        XCTAssertTrue(sources.contains { $0.label.hasPrefix("Large mirror one · ") })
        XCTAssertTrue(sources.contains { $0.label.hasPrefix("Large mirror two · ") })
        let cloneRow = try XCTUnwrap(pendingRows().first { $0.label.hasPrefix("Large clone · ") }, "\(labels)")
        XCTAssertFalse(cloneRow.label.contains("identical sources"), cloneRow.label)
        let smallRow = try XCTUnwrap(pendingRows().first { $0.label.hasPrefix("Small review · ") }, "\(labels)")
        XCTAssertTrue(smallRow.label.contains("1 file changed, HEAD \(smallHead)"), smallRow.label)
        for row in pendingRows() {
            XCTAssertFalse(row.label.contains("CI passing"), "no CI result exists, so none may be claimed: \(row.label)")
        }
        requireText("Pending Reviews")

        // Focus order: Tab walks the rows and each mirror source, reading each full label.
        let mirrorTwoSource = try XCTUnwrap(sources.first { $0.label.hasPrefix("Large mirror two · ") })
        guard let order = tab(to: mirrorTwoSource, maxPresses: 14) else {
            attachHierarchy("pending focus")
            return XCTFail("Tab never reached the second mirror's source")
        }
        attach(order.joined(separator: "\n"), named: "focus order")
        XCTAssertFalse(order.contains { $0.isEmpty }, "a focus stop had nothing to read: \(order)")
        XCTAssertTrue(mirrorTwoSource.label.contains("12 files changed, HEAD \(largeHead)"), mirrorTwoSource.label)
        capture("mirror-source-focused")

        // A source closing during navigation: focus is on mirror two when its workspace closes.
        _ = try socket.call("workspace.close", ["workspace_id": mirrorTwo.workspace])
        XCTAssertTrue(waitUntil(10) { !pendingRows().contains { $0.label.contains("identical sources") } },
                      "closing a source must drop it: \(pendingRows().map(\.label))")
        let remaining = try XCTUnwrap(pendingRows().first { $0.label.hasPrefix("Large mirror one · ") },
                                      "the other mirror's source is kept: \(pendingRows().map(\.label))")
        XCTAssertTrue(remaining.label.contains("12 files changed"))
        XCTAssertFalse(pendingRows().contains { $0.label.contains("Large mirror two") })
        capture("source-closed")

        // A changed HEAD: commit in the clone, then open its review by keyboard.
        try fixture.git(clone, "commit", "-qam", "clone: land the edits")
        let cloneHead = String(try fixture.head(clone).prefix(7))
        let cloneNow = try XCTUnwrap(pendingRows().first { $0.label.hasPrefix("Large clone · ") })
        if tab(to: cloneNow, maxPresses: 14) == nil {
            attachHierarchy("clone focus")
            XCTFail("Tab never reached the clone's review")
        }
        app.typeKey(.space, modifierFlags: [])
        let notice = require(element("PendingReviewNotice"), "pending review notice")
        XCTAssertTrue(waitUntil(5) { element(containing: "HEAD changed (\(largeHead) → \(cloneHead)); pending reviews were refreshed.").exists },
                      "notice: \(spoken(notice))")
        capture("head-changed")

        // Nothing was sent, approved or merged.
        for terminal in [mirrorOne, cloned, smallWork] {
            XCTAssertEqual(try settledText(terminal), before[terminal.surface], "a terminal received input")
        }
        XCTAssertEqual(try fixture.refState(large), refs[0])
        XCTAssertEqual(try fixture.refState(small), refs[1])
        try assertNoApprovalRecorded()
    }

    // MARK: Fixtures

    private func repository(_ name: String, files: Int) throws -> URL {
        let repo = fixture.url("repos/\(name)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try fixture.git(repo, "init", "-q")
        for index in 1...files {
            try fixture.write("\(name) file \(index)\n", to: "repos/\(name)/file\(index).txt")
        }
        try fixture.git(repo, "add", ".")
        try fixture.git(repo, "commit", "-qm", "\(name): base")
        return repo
    }

    /// The same edit in every repository, so a mirror and a clone carry identical content.
    private func edit(_ repo: URL, files: Int) throws {
        for index in 1...files {
            try "edited file \(index)\n".write(to: repo.appendingPathComponent("file\(index).txt"), atomically: true, encoding: .utf8)
        }
    }

    private func report(_ terminal: Terminal, _ state: String) throws {
        _ = try socket.call("surface.report_agent_state", [
            "workspace_id": terminal.workspace, "surface_id": terminal.surface, "state": state,
            "provider": "claude", "session_id": "pending-\(terminal.surface.prefix(8))",
        ])
    }

    private func pendingRows() -> [XCUIElement] {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "PendingReviewRow.")).allElementsBoundByIndex
    }

    private func sourceButtons() -> [XCUIElement] {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "PendingReviewSource.")).allElementsBoundByIndex
    }
}
