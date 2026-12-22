import AppKit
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
        defer { try? FileManager.default.removeItem(at: repository) }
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
