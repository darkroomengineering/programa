import AppKit
import Bonsplit
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// A comment the phone adds to a diff while no Review panel is open for the terminal. It is kept and nothing opens;
/// the panel the person opens later holds the same comments.
@MainActor
final class PhoneReviewCommentTests: XCTestCase {
    /// One terminal the phone can reach, in a repository whose a.txt and b.txt each gained a second line.
    @MainActor
    private struct Fixture {
        let manager: TabManager
        let workspace: Workspace
        let surfaceID: UUID
        let repository: URL

        func perform(
            _ action: GlobalChatDiffActions.Action, in other: Workspace? = nil, surfaceID otherID: UUID? = nil
        ) async -> GlobalChatResponse {
            await GlobalChatDiffActions.perform(
                action, workspaceID: (other ?? workspace).id, surfaceID: otherID ?? surfaceID, workspaces: .shared,
                isAuthorized: { true }, allowsTyping: { true }
            )
        }

        func comment(_ path: String, _ text: String) async -> GlobalChatResponse {
            await perform(.comment(path: path, startLine: 2, endLine: 2, text: text))
        }

        /// The comments the phone shows beside the terminal's diff.
        func shown(in other: Workspace? = nil, surfaceID otherID: UUID? = nil) async -> [GlobalChatDiff.Comment] {
            let response = await GlobalChatDiffActions.diff(
                workspaceID: (other ?? workspace).id, surfaceID: otherID ?? surfaceID, workspaces: .shared,
                isAuthorized: { true }
            )
            guard case .diff(let diff) = response else {
                XCTFail("no diff: \(response)")
                return []
            }
            return diff.comments ?? []
        }

        /// What `cd` in the terminal does.
        func move(to folder: URL) {
            workspace.updatePanelDirectory(panelId: surfaceID, directory: folder.path)
        }

        /// Another repository, and a linked worktree of this one: both hold an a.txt with a second line.
        func otherRoots() throws -> [URL] {
            let root = repository.deletingLastPathComponent()
            let other = root.appendingPathComponent("\(repository.lastPathComponent)-other", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try configFixtureGit(["init", "-q", "-b", "main"], in: other)
            try "base\n".write(to: other.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            try configFixtureGit(["add", "-A"], in: other)
            try configFixtureGit(["commit", "-q", "-m", "base"], in: other)
            let linked = root.appendingPathComponent("\(repository.lastPathComponent)-linked", isDirectory: true)
            try configFixtureGit(["worktree", "add", "-q", "-b", "linked", linked.path], in: repository)
            for folder in [other, linked] {
                try "base\nadded\n".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            }
            return [other, linked]
        }

        var openReviews: Int { workspace.panels.values.filter { $0 is ReviewPanel }.count }
    }

    private func withFixture(
        opens: ReviewPanelSettings.Opens = .onDemand, _ body: (Fixture) async throws -> Void
    ) async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: ReviewPanelSettings.key)
        defaults.set(opens.rawValue, forKey: ReviewPanelSettings.key)
        defer {
            if let previous { defaults.set(previous, forKey: ReviewPanelSettings.key) }
            else { defaults.removeObject(forKey: ReviewPanelSettings.key) }
        }

        let repository = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("programa-phone-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer {
            for suffix in ["", "-other", "-linked"] {
                try? FileManager.default.removeItem(atPath: repository.path + suffix)
            }
        }
        try configFixtureGit(["init", "-q", "-b", "main"], in: repository)
        for name in ["a", "b"] {
            try "base\n".write(to: repository.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
        }
        try configFixtureGit(["add", "-A"], in: repository)
        try configFixtureGit(["commit", "-q", "-m", "base"], in: repository)
        for name in ["a", "b"] {
            try "base\nadded\n".write(to: repository.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
        }

        let original = AppDelegate.shared
        let app = AppDelegate()
        AppDelegate.shared = app
        defer { AppDelegate.shared = original }
        let manager = TabManager()
        app.tabManager = manager
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false
        )
        app.registerMainWindow(
            window, windowId: UUID(), tabManager: manager, sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState()
        )
        defer { withExtendedLifetime(window) {} }

        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let surfaceID = try XCTUnwrap(workspace.focusedPanelId)
        workspace.updatePanelDirectory(panelId: surfaceID, directory: repository.path)
        try await body(Fixture(manager: manager, workspace: workspace, surfaceID: surfaceID, repository: repository))
    }

    func testACommentIsKeptAndRemovedWithoutOpeningAPane() async throws {
        for opens in [ReviewPanelSettings.Opens.onDemand, .never] {
            try await withFixture(opens: opens) { fixture in
                let panes = fixture.workspace.bonsplitController.allPaneIds.count
                guard case .diff(let diff) = await fixture.comment("a.txt", "check this line") else {
                    return XCTFail("\(opens): the comment was refused")
                }
                let comment = try XCTUnwrap(diff.comments?.first, "\(opens)")
                XCTAssertEqual(comment.text, "check this line")
                XCTAssertFalse(comment.isStale, "the line is in the diff the phone shows")
                let shown = await fixture.shown()
                XCTAssertEqual(shown, [comment], "\(opens): the next look at the diff shows it too")
                XCTAssertEqual(fixture.workspace.bonsplitController.allPaneIds.count, panes, "\(opens): a pane opened")
                XCTAssertEqual(fixture.openReviews, 0, "\(opens): a Review panel opened")

                guard case .diff(let after) = await fixture.perform(.removeComment(comment.id)) else {
                    return XCTFail("\(opens): the comment could not be removed")
                }
                XCTAssertEqual(after.comments, [])
            }
        }
    }

    func testAKeptCommentGoesStaleWhenItsLineLeavesTheDiff() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "check this line")
            try configFixtureGit(["restore", "a.txt"], in: fixture.repository)
            let shown = await fixture.shown()
            XCTAssertEqual(shown.map(\.isStale), [true])
        }
    }

    func testSendAndAskToFixUseTheKeptComments() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "first")
            _ = await fixture.comment("b.txt", "second")
            guard case .diff(let asked) = await fixture.perform(.askToFix(path: "a.txt")) else {
                return XCTFail("Ask to Fix was refused")
            }
            XCTAssertEqual(asked.comments?.map(\.text), ["second"], "the request takes the file's comments with it")
            guard case .diff(let sent) = await fixture.perform(.send) else { return XCTFail("Send Review was refused") }
            XCTAssertEqual(sent.comments, [])
            XCTAssertEqual(fixture.openReviews, 0)
        }
    }

    func testTheReviewPanelThePersonOpensHoldsTheKeptComments() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "from the phone")
            let panel = try XCTUnwrap(fixture.workspace.newReviewSplit(from: fixture.surfaceID, orientation: .horizontal))
            XCTAssertEqual(panel.comments.map(\.text), ["from the phone"])

            // One owner: what either side does next, both see.
            try panel.addComment(filePath: "b.txt", startLine: 2, text: "from the Mac")
            let shown = await fixture.shown()
            XCTAssertEqual(shown.map(\.text), ["from the phone", "from the Mac"])
            _ = await fixture.perform(.removeComment(try XCTUnwrap(shown.first).id))
            XCTAssertEqual(panel.comments.map(\.text), ["from the Mac"])
        }
    }

    /// The terminal moved to another folder since the comment. The panel shows that folder's diff, as a new one would.
    func testTheOpenedPanelReviewsTheTerminalsCurrentFolder() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "from the phone")
            let folder = fixture.repository.appendingPathComponent("nested", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            fixture.workspace.updatePanelDirectory(panelId: fixture.surfaceID, directory: folder.path)
            let panel = try XCTUnwrap(fixture.workspace.newReviewSplit(from: fixture.surfaceID, orientation: .horizontal))
            XCTAssertEqual(panel.directory, folder.path)
            XCTAssertEqual(panel.comments.map(\.text), ["from the phone"])
        }
    }

    /// The phone's view of the diff, held between git's answer and the moment it is used.
    private func whileADiffWaits(_ fixture: Fixture, _ body: () async throws -> Void) async throws {
        let (answered, answer) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let workspaceID = fixture.workspace.id
        let surfaceID = fixture.surfaceID
        let waiting = Task { @MainActor in
            await GlobalChatDiffActions.diff(
                workspaceID: workspaceID, surfaceID: surfaceID, workspaces: .shared,
                isAuthorized: {
                    answer.finish()
                    for await _ in released {}
                    return true
                }
            )
        }
        for await _ in answered {}
        do { try await body() } catch {
            release.finish()
            throw error
        }
        release.finish()
        guard case .diff = await waiting.value else { return XCTFail("the diff that waited was refused") }
    }

    func testAnOlderDiffDoesNotReplaceANewerOne() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "check this line")
            try await whileADiffWaits(fixture) {
                try configFixtureGit(["restore", "a.txt"], in: fixture.repository)
                let newer = await fixture.shown()
                XCTAssertEqual(newer.map(\.isStale), [true])
            }
            // The panel opens with what the kept review knows, before its own diff arrives.
            let panel = try XCTUnwrap(fixture.workspace.newReviewSplit(from: fixture.surfaceID, orientation: .horizontal))
            XCTAssertEqual(panel.comments.map(\.isStale), [true], "the older diff still had the line")
            XCTAssertFalse(panel.files.contains { $0.displayPath == "a.txt" }, "the older diff still had the file")
        }
    }

    func testADiffOfTheFolderTheTerminalLeftMarksNothing() async throws {
        try await withFixture { fixture in
            let other = try XCTUnwrap(fixture.otherRoots().first)
            _ = await fixture.comment("a.txt", "check this line")
            try configFixtureGit(["restore", "a.txt"], in: fixture.repository)
            try await whileADiffWaits(fixture) { fixture.move(to: other) }
            fixture.move(to: fixture.repository)
            let panel = try XCTUnwrap(fixture.workspace.newReviewSplit(from: fixture.surfaceID, orientation: .horizontal))
            XCTAssertEqual(panel.comments.map(\.isStale), [false], "marked while the terminal was in another worktree")
        }
    }

    /// A comment belongs to the worktree it was made in. While the terminal is in another one it is not shown, sent
    /// or marked there, and it is back when the terminal is.
    func testAKeptCommentStaysWithItsWorktree() async throws {
        try await withFixture { fixture in
            for other in try fixture.otherRoots() {
                let name = other.lastPathComponent
                fixture.move(to: fixture.repository)
                _ = await fixture.comment("a.txt", "made in the first")
                let kept = await fixture.shown()
                XCTAssertEqual(kept.map(\.text), ["made in the first"], name)

                fixture.move(to: other)
                let elsewhere = await fixture.shown()
                XCTAssertEqual(elsewhere, [], "\(name): the phone shows it in another worktree")
                guard case .failure(.stale) = await fixture.perform(.send) else {
                    return XCTFail("\(name): there is nothing to send here")
                }
                guard case .failure(.stale) = await fixture.perform(.removeComment(try XCTUnwrap(kept.first).id)) else {
                    return XCTFail("\(name): there is nothing to remove here")
                }
                guard case .diff = await fixture.perform(.askToFix(path: "a.txt")) else {
                    return XCTFail("\(name): Ask to Fix was refused")
                }
                let panel = try XCTUnwrap(fixture.workspace.newReviewSplit(from: fixture.surfaceID, orientation: .horizontal))
                XCTAssertEqual(panel.comments, [], "\(name): the Review panel shows it in another worktree")
                _ = await fixture.comment("a.txt", "made in the second")
                XCTAssertEqual(panel.comments.map(\.text), ["made in the second"], name)

                // The panel still shows the second worktree; the phone is back to the first one's diff.
                fixture.move(to: fixture.repository)
                let back = await fixture.shown()
                XCTAssertEqual(back, kept, "\(name): the comment is there again, unchanged")
                guard case .diff = await fixture.perform(.send) else { return XCTFail("\(name): Send Review was refused") }
                XCTAssertEqual(panel.comments.map(\.text), ["made in the second"], "\(name): sent with the other's")
                XCTAssertTrue(fixture.workspace.closePanel(panel.id, force: true))
            }
        }
    }

    func testKeptCommentsAreSavedWithTheirWorktree() async throws {
        try await withFixture { fixture in
            let other = try XCTUnwrap(fixture.otherRoots().first)
            _ = await fixture.comment("a.txt", "made in the first")
            fixture.move(to: other)
            _ = await fixture.comment("a.txt", "made in the second")
            let data = try JSONEncoder().encode(fixture.workspace.sessionSnapshot(includeScrollback: false))

            let restored = Workspace()
            restored.restoreSessionSnapshot(try JSONDecoder().decode(SessionWorkspaceSnapshot.self, from: data))
            fixture.manager.tabs.append(restored)
            let surfaceID = try XCTUnwrap(restored.focusedPanelId)
            let here = await fixture.shown(in: restored, surfaceID: surfaceID)
            XCTAssertEqual(here.map(\.text), ["made in the second"])
            restored.updatePanelDirectory(panelId: surfaceID, directory: fixture.repository.path)
            let there = await fixture.shown(in: restored, surfaceID: surfaceID)
            XCTAssertEqual(there.map(\.text), ["made in the first"])
        }
    }

    func testASavedCommentWithoutAWorktreeBelongsToNoFolder() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "from nowhere")
            func withoutRoots(_ value: Any) -> Any {
                if let list = value as? [Any] { return list.map(withoutRoots) }
                guard let object = value as? [String: Any] else { return value }
                return object.filter { $0.key != "root" }.mapValues(withoutRoots)
            }
            let saved = try JSONEncoder().encode(fixture.workspace.sessionSnapshot(includeScrollback: false))
            let data = try JSONSerialization.data(withJSONObject: withoutRoots(try JSONSerialization.jsonObject(with: saved)))
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("from nowhere"))

            let restored = Workspace()
            restored.restoreSessionSnapshot(try JSONDecoder().decode(SessionWorkspaceSnapshot.self, from: data))
            fixture.manager.tabs.append(restored)
            let shown = await fixture.shown(in: restored, surfaceID: try XCTUnwrap(restored.focusedPanelId))
            XCTAssertEqual(shown, [])
        }
    }

    /// Refuses every split, after `newReviewSplit` has already taken the review out for its pane.
    private final class NoSplits: BonsplitDelegate {
        func splitTabBar(_ controller: BonsplitController, shouldSplitPane pane: PaneID, orientation: SplitOrientation) -> Bool {
            false
        }
    }

    func testASplitThatFailsLeavesTheKeptReviewAsItWas() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "from the phone")
            let terminal = try XCTUnwrap(fixture.workspace.terminalPanel(for: fixture.surfaceID))
            let kept = try XCTUnwrap(terminal.unopenedReviews.values.first)
            let folder = fixture.repository.appendingPathComponent("nested", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            fixture.move(to: folder)

            let controller = fixture.workspace.bonsplitController
            let delegate = controller.delegate
            let refusing = NoSplits()
            controller.delegate = refusing
            let failed = fixture.workspace.newReviewSplit(from: fixture.surfaceID, orientation: .horizontal)
            controller.delegate = delegate
            withExtendedLifetime(refusing) {}
            XCTAssertNil(failed)
            XCTAssertEqual(kept.directory, fixture.repository.path, "it was prepared for a pane that never came")
            XCTAssertNil(fixture.workspace.panels[kept.id])

            let shown = await fixture.shown()
            XCTAssertEqual(shown.map(\.text), ["from the phone"])
            let opened = try XCTUnwrap(fixture.workspace.newReviewSplit(from: fixture.surfaceID, orientation: .horizontal))
            XCTAssertTrue(opened === kept)
            XCTAssertEqual(opened.directory, folder.path)
        }
    }

    func testClosingTheTerminalDropsTheKeptComment() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "goes with its terminal")
            @MainActor func saved() throws -> String {
                let snapshot = fixture.workspace.sessionSnapshot(includeScrollback: false)
                return String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
            }
            XCTAssertTrue(try saved().contains("goes with its terminal"))
            XCTAssertTrue(fixture.workspace.closePanel(fixture.surfaceID, force: true))
            XCTAssertNil(fixture.workspace.panels[fixture.surfaceID])
            XCTAssertFalse(try saved().contains("goes with its terminal"))
        }
    }

    func testAKeptCommentSurvivesARestart() async throws {
        try await withFixture { fixture in
            _ = await fixture.comment("a.txt", "still here")
            let kept = await fixture.shown()
            let data = try JSONEncoder().encode(fixture.workspace.sessionSnapshot(includeScrollback: false))

            let restored = Workspace()
            restored.restoreSessionSnapshot(try JSONDecoder().decode(SessionWorkspaceSnapshot.self, from: data))
            fixture.manager.tabs.append(restored)
            let surfaceID = try XCTUnwrap(restored.focusedPanelId)
            let shown = await fixture.shown(in: restored, surfaceID: surfaceID)
            XCTAssertEqual(shown, kept, "same comment, checked against the diff as it is now")
            XCTAssertFalse(shown.isEmpty)
            XCTAssertTrue(restored.panels.values.allSatisfy { !($0 is ReviewPanel) })
        }
    }
}
