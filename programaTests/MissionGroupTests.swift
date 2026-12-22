import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// `workspace.set_parent`: what may be grouped, what the sidebar order becomes, and that a group
/// never behaves like a worktree.
@MainActor
final class MissionGroupTests: XCTestCase {
    private var manager: TabManager!
    private var lead: Workspace!
    private var first: Workspace!
    private var second: Workspace!
    private var originalManager: TabManager?

    override func setUp() async throws {
        manager = TabManager()
        lead = manager.tabs[0]
        first = manager.addWorkspace(select: false)
        second = manager.addWorkspace(select: false)
        manager.tabs = [lead, first, second]
        originalManager = TerminalController.shared.tabManager
        TerminalController.shared.setActiveTabManager(manager)
    }

    override func tearDown() async throws {
        TerminalController.shared.setActiveTabManager(originalManager)
        manager = nil
    }

    private func setParent(_ params: [String: Any]) -> TerminalController.V2CallResult {
        TerminalController.shared.v2WorkspaceSetParent(params: params)
    }

    private func setParent(_ workspace: Workspace, _ parent: Workspace?) -> TerminalController.V2CallResult {
        setParent([
            "workspace_id": workspace.id.uuidString,
            "parent_workspace_id": parent.map { $0.id.uuidString as Any } ?? NSNull(),
        ])
    }

    private func errorCode(_ result: TerminalController.V2CallResult) -> String? {
        guard case .err(let code, _, _) = result else { return nil }
        return code
    }

    private func payload(_ result: TerminalController.V2CallResult) throws -> [String: Any] {
        guard case .ok(let raw) = result else {
            XCTFail("Expected success, got \(result)")
            return [:]
        }
        return try XCTUnwrap(raw as? [String: Any])
    }

    private func relaunched(_ manager: TabManager) throws -> TabManager {
        let data = try JSONEncoder().encode(manager.sessionSnapshot(includeScrollback: false))
        let restored = TabManager()
        restored.restoreSessionSnapshot(try JSONDecoder().decode(SessionTabManagerSnapshot.self, from: data))
        return restored
    }

    func testGroupingNestsTheRowAndLeavesSelectionAlone() throws {
        let selected = manager.selectedTabId
        let grouped = try payload(setParent(second, lead))
        XCTAssertEqual(grouped["ok"] as? Bool, true)
        XCTAssertEqual(grouped["workspace_id"] as? String, second.id.uuidString)
        XCTAssertEqual(grouped["parent_workspace_id"] as? String, lead.id.uuidString)
        XCTAssertEqual(manager.tabs.map(\.id), [lead.id, second.id, first.id])
        XCTAssertEqual(second.sidebarParentWorkspaceId, lead.id)
        XCTAssertEqual(manager.selectedTabId, selected)

        // Asking again changes nothing; naming another parent moves it.
        XCTAssertNil(errorCode(setParent(second, lead)))
        XCTAssertNil(errorCode(setParent(second, first)))
        XCTAssertEqual(second.sidebarParentWorkspaceId, first.id)

        let ungrouped = try payload(setParent(second, nil))
        XCTAssertTrue(ungrouped["parent_workspace_id"] is NSNull)
        XCTAssertNil(second.sidebarParentWorkspaceId)
        XCTAssertNil(errorCode(setParent(second, nil)), "Ungrouping a top-level workspace is a no-op")
        XCTAssertEqual(manager.selectedTabId, selected)
    }

    func testUnknownWorkspacesAreNotFound() {
        let unknown = UUID().uuidString
        XCTAssertEqual(errorCode(setParent(["workspace_id": unknown, "parent_workspace_id": lead.id.uuidString])), "not_found")
        XCTAssertEqual(errorCode(setParent(["workspace_id": first.id.uuidString, "parent_workspace_id": unknown])), "not_found")
        XCTAssertNil(first.sidebarParentWorkspaceId)
    }

    func testMissingAndImpossibleParentsAreRefusedWithoutAChange() throws {
        XCTAssertEqual(errorCode(setParent(["workspace_id": first.id.uuidString])), "invalid_params", "The key is required")
        XCTAssertEqual(errorCode(setParent(["parent_workspace_id": lead.id.uuidString])), "invalid_params")
        XCTAssertEqual(errorCode(setParent(["workspace_id": first.id.uuidString, "parent_workspace_id": 4])), "invalid_params")
        XCTAssertEqual(errorCode(setParent(first, first)), "invalid_params")

        XCTAssertNil(errorCode(setParent(first, lead)))
        XCTAssertEqual(errorCode(setParent(second, first)), "invalid_params", "The parent is itself nested")
        XCTAssertEqual(errorCode(setParent(lead, second)), "invalid_params", "The workspace has children")
        XCTAssertNil(second.sidebarParentWorkspaceId)
        XCTAssertNil(lead.sidebarParentWorkspaceId)
        XCTAssertEqual(first.sidebarParentWorkspaceId, lead.id)
    }

    func testWorktreeAndHelperRowsKeepTheirOwnNesting() {
        first.worktreeParentWorkspaceId = lead.id
        XCTAssertEqual(errorCode(setParent(first, second)), "invalid_params")
        XCTAssertNil(errorCode(setParent(first, nil)))
        XCTAssertEqual(first.sidebarParentWorkspaceId, lead.id, "null only leaves a mission group")

        first.worktreeParentWorkspaceId = nil
        first.agentParentWorkspaceId = lead.id
        XCTAssertEqual(errorCode(setParent(first, second)), "invalid_params")
        XCTAssertEqual(first.sidebarParentWorkspaceId, lead.id)
    }

    func testFormerHelperWhoseParentClosedCanBeGrouped() {
        first.agentParentWorkspaceId = UUID()
        XCTAssertNil(errorCode(setParent(first, lead)))
        XCTAssertEqual(first.sidebarParentWorkspaceId, lead.id)
    }

    func testClosingTheParentReturnsItsGroupToTheTopLevel() {
        XCTAssertNil(errorCode(setParent(first, lead)))
        XCTAssertNil(errorCode(setParent(second, lead)))
        manager.closeWorkspace(lead)

        XCTAssertEqual(manager.tabs.map(\.id), [first.id, second.id])
        XCTAssertNil(first.sidebarParentWorkspaceId)
        XCTAssertNil(second.sidebarParentWorkspaceId)
        XCTAssertNil(errorCode(setParent(second, first)), "Both are ordinary top-level workspaces again")
    }

    func testMovingAWorkspaceOutOfTheWindowLeavesItsGroup() throws {
        XCTAssertNil(errorCode(setParent(first, lead)))
        XCTAssertNil(errorCode(setParent(second, lead)))
        let departed = try XCTUnwrap(manager.detachWorkspace(tabId: first.id))
        XCTAssertNil(departed.sidebarParentWorkspaceId)
        XCTAssertEqual(second.sidebarParentWorkspaceId, lead.id)

        _ = manager.detachWorkspace(tabId: lead.id)
        XCTAssertNil(second.sidebarParentWorkspaceId)
    }

    func testGroupSurvivesARelaunch() throws {
        lead.setCustomTitle("Lead")
        first.setCustomTitle("First")
        second.setCustomTitle("Second")
        XCTAssertNil(errorCode(setParent(second, lead)))

        // Twice: workspace ids change on every restore, so the saved link must be rewritten too.
        let restored = try relaunched(relaunched(manager))
        let byTitle = Dictionary(uniqueKeysWithValues: restored.tabs.compactMap { tab in tab.customTitle.map { ($0, tab) } })
        XCTAssertEqual(byTitle["Second"]?.sidebarParentWorkspaceId, byTitle["Lead"]?.id)
        XCTAssertNil(byTitle["First"]?.sidebarParentWorkspaceId)
        XCTAssertNil(byTitle["Second"]?.worktreeParentWorkspaceId)
        XCTAssertEqual(restored.tabs.map(\.customTitle), ["Lead", "Second", "First"])
    }

    func testUnusableSavedGroupsRestoreAtTheTopLevel() throws {
        XCTAssertNil(errorCode(setParent(second, lead)))
        var snapshot = manager.sessionSnapshot(includeScrollback: false)
        let ids = snapshot.workspaces.map(\.id)
        // The lead and its member name each other, and the third names a workspace that is gone.
        snapshot.workspaces[0].missionParentWorkspaceId = ids[1]
        snapshot.workspaces[2].missionParentWorkspaceId = UUID()
        let restored = TabManager()
        restored.restoreSessionSnapshot(snapshot)

        XCTAssertEqual(restored.tabs.count, 3)
        XCTAssertEqual(restored.tabs.filter { $0.sidebarParentWorkspaceId != nil }.count, 1, "The loop is cut once")
        XCTAssertTrue(restored.tabs.contains { $0.sidebarParentWorkspaceId == nil })
    }

    func testGroupGetsNoWorktreeBehavior() {
        manager.enableWorktreeFolder(lead, repoRoot: "/tmp/project")
        XCTAssertNil(errorCode(setParent(first, lead)))

        XCTAssertTrue(manager.worktreeChildren(of: lead).isEmpty)
        XCTAssertEqual(first.worktreeRole, .none)
        XCTAssertNil(first.worktreeParentWorkspaceId)

        manager.disableWorktreeFolder(lead)
        XCTAssertEqual(first.sidebarParentWorkspaceId, lead.id, "Folder actions leave the group alone")
    }

    func testGroupingUnderACollapsedFolderKeepsTheSelectedRowVisible() {
        manager.enableWorktreeFolder(lead, repoRoot: "/tmp/project")
        manager.setWorktreeFolderCollapsed(lead, collapsed: true)
        XCTAssertNil(errorCode(setParent(first, lead)))
        XCTAssertFalse(lead.worktreeRole.isCollapsedFolder, "a folder with no rows opens for its first one")

        manager.selectWorkspace(second)
        manager.setWorktreeFolderCollapsed(lead, collapsed: true)
        XCTAssertTrue(lead.worktreeRole.isCollapsedFolder)
        XCTAssertNil(errorCode(setParent(second, lead)))
        XCTAssertFalse(lead.worktreeRole.isCollapsedFolder)
        XCTAssertEqual(manager.selectedTabId, second.id)
    }

    func testGroupingAnotherWorkspaceLeavesACollapsedFolderCollapsed() {
        manager.enableWorktreeFolder(lead, repoRoot: "/tmp/project")
        XCTAssertNil(errorCode(setParent(first, lead)))
        manager.selectWorkspace(lead)
        manager.setWorktreeFolderCollapsed(lead, collapsed: true)
        XCTAssertNil(errorCode(setParent(second, lead)))
        XCTAssertTrue(lead.worktreeRole.isCollapsedFolder)
    }

    func testCollapsedFolderNeverHidesTheSelectedGroupMember() {
        manager.enableWorktreeFolder(lead, repoRoot: "/tmp/project")
        XCTAssertNil(errorCode(setParent(first, lead)))
        manager.selectWorkspace(first)

        manager.setWorktreeFolderCollapsed(lead, collapsed: true)
        XCTAssertEqual(manager.selectedTabId, lead.id)

        manager.selectWorkspace(first)
        XCTAssertFalse(lead.worktreeRole.isCollapsedFolder)
    }
}
