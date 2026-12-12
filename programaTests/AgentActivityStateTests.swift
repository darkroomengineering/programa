// Issue #164 (v1 hook tier): working/blocked/idle agent-state model tests.
//
// Verifies the runtime behavior fed exclusively by lifecycle hooks (Claude Code, Codex,
// OpenCode) — no screen-rule fallback exists yet, so this only exercises the explicit
// report/clear/aggregate state machine, not any heuristic classification.
import XCTest
import AppKit
import Bonsplit

private final class InferenceTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 0
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return Date(timeIntervalSince1970: seconds) }
    func advance(to value: TimeInterval) { lock.lock(); seconds = value; lock.unlock() }
}

private final class RouteEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RouteEvent] = []
    var events: [RouteEvent] { lock.lock(); defer { lock.unlock() }; return recorded }
    func append(_ event: RouteEvent) { lock.lock(); recorded.append(event); lock.unlock() }
}

@MainActor
final class InferredAgentCleanupTests: XCTestCase {
    private func manifest() throws -> AgentManifest {
        try JSONDecoder().decode(AgentManifest.self, from: Data("""
        {"version":1,"agent":"test","display_name":"Test","recognize":{"process_names":[],"screen_patterns":["WORK"]},
         "states":[{"bucket":"working","priority":50,"anchor_last_n_lines":6,"patterns":["WORK"],"confidence":"high","source_notes":"fixture"}]}
        """.utf8))
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func infer(_ engine: AgentScreenDetectionEngine, _ workspace: Workspace, _ panel: UUID, _ manifest: AgentManifest) {
        engine.promoteCandidate(surfaceId: panel, workspaceId: workspace.id, manifest: manifest)
        for _ in 0..<2 { engine.processSample(surfaceId: panel, workspaceId: workspace.id, manifest: manifest, text: "WORK") }
    }

    func testGraceExpiryClearsInferenceAndPreservesUnrelatedPanel() async throws {
        let workspace = Workspace()
        let panel = try XCTUnwrap(workspace.focusedPanelId)
        let other = try XCTUnwrap(workspace.newTerminalSurfaceInFocusedPane(focus: false)).id
        workspace.updatePanelAgentState(panelId: other, state: .blocked, source: .hooks)
        let clock = InferenceTestClock()
        let engine = AgentScreenDetectionEngine(now: { clock.now() }, resolveWorkspace: { _, _ in workspace })
        let rule = try manifest()
        infer(engine, workspace, panel, rule)
        await drainMainQueue()
        XCTAssertEqual(workspace.panelAgentStates[panel], .working)
        clock.advance(to: 29)
        engine.processSample(surfaceId: panel, workspaceId: workspace.id, manifest: rule, text: "ordinary shell")
        await drainMainQueue()
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .inferred)
        clock.advance(to: 31)
        engine.processSample(surfaceId: panel, workspaceId: workspace.id, manifest: rule, text: "ordinary shell")
        await drainMainQueue()
        XCTAssertNil(workspace.panelAgentStates[panel])
        XCTAssertNil(workspace.panelAgentStateSources[panel])
        XCTAssertEqual(workspace.panelAgentStates[other], .blocked)
        XCTAssertEqual(workspace.panelAgentStateSources[other], .hooks)
    }

    func testDisableClearsReportedInference() async throws {
        let workspace = Workspace()
        let panel = try XCTUnwrap(workspace.focusedPanelId)
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })
        infer(engine, workspace, panel, try manifest())
        await drainMainQueue()
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .inferred)
        engine.clearAllCandidates()
        await drainMainQueue()
        XCTAssertNil(workspace.panelAgentStates[panel])
        XCTAssertNil(workspace.panelAgentStateSources[panel])
    }

    func testHookReplacementBeforeQueuedCleanupRemainsAuthoritative() async throws {
        let workspace = Workspace()
        let panel = try XCTUnwrap(workspace.focusedPanelId)
        let clock = InferenceTestClock()
        let engine = AgentScreenDetectionEngine(now: { clock.now() }, resolveWorkspace: { _, _ in workspace })
        let rule = try manifest()
        infer(engine, workspace, panel, rule)
        await drainMainQueue()
        clock.advance(to: 31)
        engine.processSample(surfaceId: panel, workspaceId: workspace.id, manifest: rule, text: "ordinary shell")
        workspace.updatePanelAgentState(panelId: panel, state: .blocked, source: .hooks)
        await drainMainQueue()
        XCTAssertEqual(workspace.panelAgentStates[panel], .blocked)
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .hooks)
    }

    func testQueuedInferenceCannotReappearAfterDisable() async throws {
        let workspace = Workspace()
        let panel = try XCTUnwrap(workspace.focusedPanelId)
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })
        infer(engine, workspace, panel, try manifest())
        engine.clearAllCandidates()
        await drainMainQueue()
        XCTAssertNil(workspace.panelAgentStates[panel])
        XCTAssertNil(workspace.panelAgentStateSources[panel])
    }

    func testNewCandidateSurvivesCleanupQueuedForItsPredecessor() async throws {
        let workspace = Workspace()
        let panel = try XCTUnwrap(workspace.focusedPanelId)
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })
        let rule = try manifest()
        infer(engine, workspace, panel, rule)
        await drainMainQueue()
        engine.clearAllCandidates()
        DispatchQueue.main.async {
            XCTAssertEqual(workspace.panelAgentStates[panel], .working,
                           "Old cleanup must not clear the replacement candidate even before its next report is delivered")
        }
        infer(engine, workspace, panel, rule)
        await drainMainQueue()
        XCTAssertEqual(workspace.panelAgentStates[panel], .working)
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .inferred)
    }

    func testCleanupFindsMovedPanelThroughProductionWorkspaceResolver() async throws {
        let original = AppDelegate.shared
        let app = AppDelegate()
        AppDelegate.shared = app
        defer { AppDelegate.shared = original }
        let manager = TabManager()
        app.tabManager = manager
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        app.registerMainWindow(window, windowId: UUID(), tabManager: manager, sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState())
        defer { withExtendedLifetime(window) {} }
        let source = try XCTUnwrap(manager.selectedWorkspace)
        let destination = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        let panel = try XCTUnwrap(source.focusedPanelId)
        let engine = AgentScreenDetectionEngine()
        infer(engine, source, panel, try manifest())
        await drainMainQueue()
        XCTAssertEqual(source.panelAgentStateSources[panel], .inferred)
        let transfer = try XCTUnwrap(source.detachSurface(panelId: panel))
        let pane = try XCTUnwrap(destination.bonsplitController.allPaneIds.first)
        XCTAssertEqual(destination.attachDetachedSurface(transfer, inPane: pane, focus: false), panel)
        // Surface metadata is not transferred today; model the inferred state at its new owner
        // through the same public mutation API, then require cleanup to resolve the stable ID.
        destination.updatePanelAgentState(panelId: panel, state: .working, source: .inferred)
        engine.clearAllCandidates()
        await drainMainQueue()
        XCTAssertNil(destination.panelAgentStates[panel])
        XCTAssertNil(destination.panelAgentStateSources[panel])
    }
}

/// A screen-detected agent stays `.blocked` across back-to-back approval boxes, so the engine
/// must re-report each new box to re-arm the socket-write refusal the person's answer lifted.
@MainActor
final class ScreenDetectedApprovalBoxTests: XCTestCase {
    private var workspace: Workspace!
    private var panelId: UUID!
    private var surface: TerminalSurface!
    private var engine: AgentScreenDetectionEngine!
    private var manifest: AgentManifest!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let workspace = Workspace()
        self.workspace = workspace
        panelId = try XCTUnwrap(workspace.focusedPanelId)
        surface = try XCTUnwrap(workspace.panels[panelId] as? TerminalPanel).surface
        engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })
        manifest = try JSONDecoder().decode(AgentManifest.self, from: Data("""
        {"version":1,"agent":"test","display_name":"Test","recognize":{"process_names":[],"screen_patterns":["WORK"]},
         "states":[
          {"bucket":"blocked","priority":100,"anchor_last_n_lines":12,"patterns":["Apply edit\\\\?","Do you want to .*\\\\?","\\\\(y/n\\\\)"],"confidence":"high","source_notes":"fixture"},
          {"bucket":"working","priority":50,"anchor_last_n_lines":6,"patterns":["WORK"],"confidence":"high","source_notes":"fixture"}]}
        """.utf8))
        engine.promoteCandidate(surfaceId: panelId, workspaceId: workspace.id, manifest: manifest)
    }

    override func tearDown() {
        workspace?.teardownAllPanels()
        workspace = nil
        surface = nil
        engine = nil
        super.tearDown()
    }

    private func show(_ text: String) async {
        engine.processSample(surfaceId: panelId, workspaceId: workspace.id, manifest: manifest, text: text)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private var refusesWrites: Bool { surface.activePromptHold() != nil }

    private func answer(file: StaticString = #filePath, line: UInt = #line) {
        surface.noteDraftEvent(.typed(at: ProcessInfo.processInfo.systemUptime))
        XCTAssertFalse(refusesWrites, "the person's key answers the box", file: file, line: line)
    }

    func testSecondBoxAfterAnsweredFirstReArmsTheRefusal() async {
        await show("Edit a.swift\nApply edit? (y/n)")
        XCTAssertEqual(workspace.panelAgentStates[panelId], .blocked)
        XCTAssertTrue(refusesWrites)
        answer()
        await show("Edit a.swift\nApply edit? (y/n) y\nEdit b.swift\nApply edit? (y/n)")
        XCTAssertTrue(refusesWrites, "a second box must refuse socket writes again")
    }

    func testTypingAfterTheBoxDoesNotReArm() async {
        await show("Edit a.swift\nApply edit? (y/n)")
        answer()
        await show("Edit a.swift\nApply edit? (y/n) y")
        XCTAssertFalse(refusesWrites, "the typed answer echo is not a new box")
    }

    func testTextTypedBelowTheQuestionDoesNotReArm() async {
        await show("Do you want to proceed?\n> ")
        XCTAssertTrue(refusesWrites)
        answer()
        await show("Do you want to proceed?\n> hello")
        await show("Do you want to proceed?\n> hello\n  there")
        XCTAssertFalse(refusesWrites, "text typed below the question is not a new box")
    }

    func testNewBoxBelowAStaleAnsweredBoxIsDetected() async {
        await show("Apply edit? (y/n)")
        answer()
        await show("Apply edit? (y/n) y\nApply edit? (y/n)")
        XCTAssertTrue(refusesWrites, "the bottom-most box is the one waiting")
    }

    func testIdenticalBoxAfterANonBlockedSampleIsReportedAgain() async {
        await show("Edit a.swift\nApply edit? (y/n)")
        answer()
        await show("ordinary output")
        XCTAssertEqual(workspace.panelAgentStates[panelId], .blocked, "one unmatched sample keeps the reported state")
        await show("Edit a.swift\nApply edit? (y/n)")
        XCTAssertTrue(refusesWrites, "a box that went away and came back must refuse again")
    }

    func testAnsweredBoxScrollingUpDoesNotReArm() async {
        let context = (1...10).map { "context \($0)" }
        await show((context + ["Apply edit? (y/n)"]).joined(separator: "\n"))
        answer()
        var lines = context + ["Apply edit? (y/n) y"]
        for step in 1...11 {
            lines.append("applying \(step)")
            await show(lines.suffix(20).joined(separator: "\n"))
            XCTAssertEqual(workspace.panelAgentStates[panelId], .blocked)
            XCTAssertFalse(refusesWrites, "output below an answered box is not a new box (step \(step))")
        }
    }
}

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class AgentActivityStateTests: XCTestCase {
    // MARK: - AgentActivityState.aggregating(with:)

    func testAggregatingKeepsWorstOfTwoStates() {
        XCTAssertEqual(AgentActivityState.idle.aggregating(with: .working), .working)
        XCTAssertEqual(AgentActivityState.working.aggregating(with: .blocked), .blocked)
        XCTAssertEqual(AgentActivityState.blocked.aggregating(with: .idle), .blocked)
        XCTAssertEqual(AgentActivityState.idle.aggregating(with: .idle), .idle)
    }

    // MARK: - Workspace-level state (panelAgentStates / aggregateAgentState)

    func testWorkspaceHasNoAggregateStateUntilAgentStateIsReported() {
        let workspace = Workspace(title: "Test")
        XCTAssertNil(workspace.aggregateAgentState)
        XCTAssertFalse(workspace.hasBlockedAgentSurface)
    }

    func testUpdatePanelAgentStateSetsAggregateState() {
        let workspace = Workspace(title: "Test")
        let panelId = UUID()

        workspace.updatePanelAgentState(panelId: panelId, state: .working)
        XCTAssertEqual(workspace.panelAgentStates[panelId], .working)
        XCTAssertEqual(workspace.aggregateAgentState, .working)
        XCTAssertFalse(workspace.hasBlockedAgentSurface)
    }

    func testAggregateAgentStateIsWorstAcrossPanels() {
        let workspace = Workspace(title: "Test")
        let idlePanelId = UUID()
        let blockedPanelId = UUID()

        workspace.updatePanelAgentState(panelId: idlePanelId, state: .idle)
        XCTAssertEqual(workspace.aggregateAgentState, .idle)

        workspace.updatePanelAgentState(panelId: blockedPanelId, state: .blocked)
        XCTAssertEqual(workspace.aggregateAgentState, .blocked)
        XCTAssertTrue(workspace.hasBlockedAgentSurface)

        // Idle panel resolving does not clear the still-blocked one.
        workspace.updatePanelAgentState(panelId: idlePanelId, state: .working)
        XCTAssertEqual(workspace.aggregateAgentState, .blocked)
    }

    func testClearPanelAgentStateRemovesEntry() {
        let workspace = Workspace(title: "Test")
        let panelId = UUID()

        workspace.updatePanelAgentState(panelId: panelId, state: .blocked)
        XCTAssertTrue(workspace.hasBlockedAgentSurface)

        workspace.clearPanelAgentState(panelId: panelId)
        XCTAssertNil(workspace.panelAgentStates[panelId])
        XCTAssertNil(workspace.aggregateAgentState)
    }

    func testPruneSurfaceMetadataDropsStaleAgentStates() {
        let workspace = Workspace(title: "Test")
        let keptPanelId = UUID()
        let staleePanelId = UUID()

        workspace.updatePanelAgentState(panelId: keptPanelId, state: .working)
        workspace.updatePanelAgentState(panelId: staleePanelId, state: .blocked)
        XCTAssertEqual(workspace.panelAgentStates.count, 2)

        workspace.pruneSurfaceMetadata(validSurfaceIds: [keptPanelId])

        XCTAssertEqual(workspace.panelAgentStates, [keptPanelId: .working])
        XCTAssertEqual(workspace.aggregateAgentState, .working)
    }

    func testResetSidebarContextClearsAgentStates() {
        let workspace = Workspace(title: "Test")
        workspace.updatePanelAgentState(panelId: UUID(), state: .blocked)
        XCTAssertTrue(workspace.hasBlockedAgentSurface)

        workspace.resetSidebarContext(reason: "test")

        XCTAssertTrue(workspace.panelAgentStates.isEmpty)
        XCTAssertNil(workspace.aggregateAgentState)
    }

    // MARK: - TabManager.updateSurfaceAgentState / clearSurfaceAgentState

    func testTabManagerUpdateSurfaceAgentStateAppliesToRealPanel() throws {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        let applied = manager.updateSurfaceAgentState(tabId: workspace.id, surfaceId: panelId, state: .working)
        XCTAssertTrue(applied)
        XCTAssertEqual(workspace.panelAgentStates[panelId], .working)

        manager.updateSurfaceAgentState(tabId: workspace.id, surfaceId: panelId, state: .blocked)
        XCTAssertEqual(workspace.panelAgentStates[panelId], .blocked)

        manager.clearSurfaceAgentState(tabId: workspace.id, surfaceId: panelId)
        XCTAssertNil(workspace.panelAgentStates[panelId])
    }

    func testTabManagerUpdateSurfaceAgentStateNoOpsForUnknownSurface() throws {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace else {
            XCTFail("Expected selected workspace")
            return
        }

        let applied = manager.updateSurfaceAgentState(tabId: workspace.id, surfaceId: UUID(), state: .working)
        XCTAssertFalse(applied)
        XCTAssertTrue(workspace.panelAgentStates.isEmpty)
    }

    func testTabManagerUpdateSurfaceAgentStateNoOpsForUnknownWorkspace() {
        let manager = TabManager()
        let applied = manager.updateSurfaceAgentState(tabId: UUID(), surfaceId: UUID(), state: .working)
        XCTAssertFalse(applied)
    }

    // MARK: - T8: AgentPresence / SidebarAgentIndicator (agent-state-unification)

    /// Fixture mirroring `testFocusPanelDismissesUnreadNotificationWithDismissFlash`
    /// (TabManagerUnitTests.swift): wires a fresh `TabManager` and `TerminalNotificationStore.shared`
    /// through `AppDelegate.shared` and marks the app focused, since
    /// `dismissNotificationOnDirectInteraction` requires both a selected workspace and an
    /// active app to do anything.
    private func makeNotificationFixture() throws -> (manager: TabManager, workspace: Workspace, panelId: UUID, cleanup: () -> Void) {
        let appDelegate = AppDelegate.shared ?? AppDelegate()
        let manager = TabManager()
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        let originalAppFocusOverride = AppFocusState.overrideIsFocused

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        AppFocusState.overrideIsFocused = true

        let cleanup = {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
            AppFocusState.overrideIsFocused = originalAppFocusOverride
        }

        // Notify the pane that is NOT focused: for the focused pane the store suppresses
        // external delivery and sets the focused-read indicator instead, which is a different
        // path from the "agent asks in a background pane" case these tests model.
        guard let workspace = manager.selectedWorkspace,
              let focusedPanelId = workspace.focusedPanelId,
              let rightPanel = workspace.newTerminalSplit(from: focusedPanelId, orientation: .horizontal) else {
            cleanup()
            XCTFail("Expected split terminal panels")
            throw XCTSkip("fixture setup failed")
        }
        workspace.focusPanel(rightPanel.id)
        return (manager, workspace, focusedPanelId, cleanup)
    }

    /// Models what `agent.needs_input` does in one hop (docs/plans/agent-state-unification.md
    /// T2/T8 item 1): write blocked presence with `.hooks` source and a session key, then post
    /// exactly one unread notification for the same surface. Exercised directly against the
    /// presence/notification seams since the socket handler itself has no unit-test harness.
    func testAgentNeedsInputWritesBlockedPresenceAndSingleNotification() throws {
        let fixture = try makeNotificationFixture()
        defer { fixture.cleanup() }
        let sessionKey = AgentSessionKey(provider: "claude-code", sessionId: "sess-1", pid: nil)

        fixture.workspace.updatePanelAgentState(panelId: fixture.panelId, state: .blocked, source: .hooks, sessionKey: sessionKey)
        TerminalNotificationStore.shared.addNotification(
            tabId: fixture.workspace.id,
            surfaceId: fixture.panelId,
            title: "Needs input",
            subtitle: "",
            body: "Approve this tool call?"
        )

        XCTAssertEqual(fixture.workspace.panelAgentPresence[fixture.panelId]?.state, .blocked)
        XCTAssertEqual(fixture.workspace.panelAgentPresence[fixture.panelId]?.source, .hooks)
        XCTAssertEqual(fixture.workspace.panelAgentPresence[fixture.panelId]?.sessionKey, sessionKey)
        XCTAssertEqual(TerminalNotificationStore.shared.unreadCount(forTabId: fixture.workspace.id), 1)
        XCTAssertTrue(TerminalNotificationStore.shared.hasUnreadNotification(forTabId: fixture.workspace.id, surfaceId: fixture.panelId))

        let indicator = SidebarAgentIndicator.make(for: fixture.workspace, now: Date())
        XCTAssertEqual(indicator?.systemImage, "exclamationmark.circle.fill")
        XCTAssertEqual(indicator?.tint, .blocked)
        XCTAssertEqual(indicator?.label, String(localized: "sidebar.agentIndicator.needsInput", defaultValue: "Needs input"))
        XCTAssertFalse(indicator?.isStale ?? true)

        XCTAssertNil(fixture.workspace.statusEntries["claude_code"])
    }

    /// TabItemView.swift's row-click path and `dismissNotificationOnDirectInteraction` both
    /// carry a comment saying focus must never clear `panelAgentPresence` -- verify the
    /// behavior the comment promises, not just its presence.
    func testDismissNotificationOnDirectInteractionClearsUnreadButKeepsBlockedPresence() throws {
        let fixture = try makeNotificationFixture()
        defer { fixture.cleanup() }
        let sessionKey = AgentSessionKey(provider: "claude-code", sessionId: "sess-1", pid: nil)
        fixture.workspace.updatePanelAgentState(panelId: fixture.panelId, state: .blocked, source: .hooks, sessionKey: sessionKey)
        TerminalNotificationStore.shared.addNotification(
            tabId: fixture.workspace.id,
            surfaceId: fixture.panelId,
            title: "Needs input",
            subtitle: "",
            body: "Approve this tool call?"
        )
        XCTAssertEqual(TerminalNotificationStore.shared.unreadCount(forTabId: fixture.workspace.id), 1)

        let dismissed = fixture.manager.dismissNotificationOnDirectInteraction(tabId: fixture.workspace.id, surfaceId: fixture.panelId)
        XCTAssertTrue(dismissed)
        XCTAssertEqual(TerminalNotificationStore.shared.unreadCount(forTabId: fixture.workspace.id), 0)

        XCTAssertEqual(fixture.workspace.panelAgentPresence[fixture.panelId]?.state, .blocked)
        XCTAssertEqual(fixture.workspace.panelAgentPresence[fixture.panelId]?.source, .hooks)
        let indicator = SidebarAgentIndicator.make(for: fixture.workspace, now: Date())
        XCTAssertEqual(indicator?.label, String(localized: "sidebar.agentIndicator.needsInput", defaultValue: "Needs input"))
    }

    /// A hook reporting `working` after `blocked` (the post-tool-use / prompt-submit resume
    /// path, with no `resumed: false`) must clear blocked while keeping the `.hooks` source, per the clearing
    /// rules in section 3 of the plan.
    func testWorkingReportAfterBlockedClearsBlockedKeepsHooksSource() {
        let workspace = Workspace(title: "Test")
        let panelId = UUID()
        let sessionKey = AgentSessionKey(provider: "claude-code", sessionId: "sess-2", pid: nil)

        workspace.updatePanelAgentState(panelId: panelId, state: .blocked, source: .hooks, sessionKey: sessionKey)
        workspace.updatePanelAgentState(panelId: panelId, state: .working, source: .hooks)

        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.state, .working)
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.source, .hooks)
        let indicator = SidebarAgentIndicator.make(for: workspace, now: Date())
        XCTAssertEqual(indicator?.tint, .working)
        XCTAssertEqual(indicator?.label, String(localized: "sidebar.agentIndicator.working", defaultValue: "Working"))
    }

    /// `agent.event` `session.exited` calls `clearPanelAgentState` -- the indicator must
    /// disappear entirely (no badge), not degrade to idle.
    func testClearPanelAgentStateRemovesIndicatorEntirely() {
        let workspace = Workspace(title: "Test")
        let panelId = UUID()

        workspace.updatePanelAgentState(panelId: panelId, state: .blocked, source: .hooks)
        XCTAssertNotNil(SidebarAgentIndicator.make(for: workspace, now: Date()))

        workspace.clearPanelAgentState(panelId: panelId)

        XCTAssertNil(workspace.panelAgentPresence[panelId])
        XCTAssertNil(SidebarAgentIndicator.make(for: workspace, now: Date()))
    }

    /// Staleness (plan section 1's `isStale`, threshold 600s): a presence untouched for 11
    /// minutes reads stale with a suffixed label for both non-idle states; idle never goes
    /// stale, since it's already the resting value.
    func testStalePresenceReportsStaleAndSuffixesLabelForNonIdleStates() {
        let workspace = Workspace(title: "Test")
        let blockedPanelId = UUID()
        let workingPanelId = UUID()
        let idlePanelId = UUID()
        let now = Date()
        let elevenMinutesAgo = now.addingTimeInterval(-660)

        workspace.updatePanelAgentState(panelId: blockedPanelId, state: .blocked, source: .hooks, at: elevenMinutesAgo)
        XCTAssertTrue(workspace.panelAgentPresence[blockedPanelId]!.isStale(now: now))
        let blockedIndicator = SidebarAgentIndicator.make(for: workspace, now: now)
        XCTAssertTrue(blockedIndicator?.isStale ?? false)
        XCTAssertEqual(
            blockedIndicator?.label,
            String(localized: "sidebar.agentIndicator.needsInputStale", defaultValue: "Needs input (stale)")
        )
        workspace.clearPanelAgentState(panelId: blockedPanelId)

        workspace.updatePanelAgentState(panelId: workingPanelId, state: .working, source: .hooks, at: elevenMinutesAgo)
        let workingIndicator = SidebarAgentIndicator.make(for: workspace, now: now)
        XCTAssertTrue(workingIndicator?.isStale ?? false)
        XCTAssertEqual(
            workingIndicator?.label,
            String(localized: "sidebar.agentIndicator.workingStale", defaultValue: "Working (stale)")
        )
        workspace.clearPanelAgentState(panelId: workingPanelId)

        workspace.updatePanelAgentState(panelId: idlePanelId, state: .idle, source: .hooks, at: elevenMinutesAgo)
        XCTAssertFalse(workspace.panelAgentPresence[idlePanelId]!.isStale(now: now))
        let idleIndicator = SidebarAgentIndicator.make(for: workspace, now: now)
        XCTAssertFalse(idleIndicator?.isStale ?? true)
        XCTAssertEqual(idleIndicator?.label, String(localized: "sidebar.agentIndicator.idle", defaultValue: "Idle"))
    }

    /// A repeated identical (state, source) write only refreshes `lastEventAt` (see the
    /// "same state from the same writer" branch in `updatePanelAgentState`) -- a long-running
    /// agent that keeps reporting the same state must not read as stale at the threshold.
    func testRepeatedIdenticalWriteRefreshesStalenessClock() {
        let workspace = Workspace(title: "Test")
        let panelId = UUID()
        let now = Date()
        let elevenMinutesAgo = now.addingTimeInterval(-660)

        workspace.updatePanelAgentState(panelId: panelId, state: .blocked, source: .hooks, at: elevenMinutesAgo)
        XCTAssertTrue(workspace.panelAgentPresence[panelId]!.isStale(now: now))

        workspace.updatePanelAgentState(panelId: panelId, state: .blocked, source: .hooks, at: now)
        XCTAssertFalse(workspace.panelAgentPresence[panelId]!.isStale(now: now))
    }

    /// Watchdog (plan section 4): `sweepStaleAgentPIDsForTesting` (test seam added to
    /// TabManager+GitMetadataPolling.swift) clears presence whose reported pid has exited,
    /// and leaves presence whose pid is still alive untouched.
    func testWatchdogClearsPresenceForDeadPidAndKeepsAlivePresence() throws {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace else {
            XCTFail("Expected selected workspace")
            return
        }

        let deadProcess = Process()
        deadProcess.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try deadProcess.run()
        deadProcess.waitUntilExit()
        let deadPid = deadProcess.processIdentifier
        errno = 0
        XCTAssertEqual(kill(deadPid, 0), -1)
        XCTAssertEqual(errno, ESRCH, "fixture precondition: deadPid must already be gone, or this test proves nothing")

        let deadPanelId = UUID()
        let alivePanelId = UUID()
        workspace.updatePanelAgentState(
            panelId: deadPanelId,
            state: .working,
            source: .hooks,
            sessionKey: AgentSessionKey(provider: "claude-code", sessionId: nil, pid: deadPid)
        )
        workspace.updatePanelAgentState(
            panelId: alivePanelId,
            state: .working,
            source: .hooks,
            sessionKey: AgentSessionKey(provider: "claude-code", sessionId: nil, pid: getpid())
        )

        manager.sweepStaleAgentPIDsForTesting()

        XCTAssertNil(workspace.panelAgentPresence[deadPanelId])
        XCTAssertEqual(workspace.panelAgentPresence[alivePanelId]?.state, .working)
        XCTAssertEqual(workspace.panelAgentPresence[alivePanelId]?.sessionKey?.pid, getpid())
    }

    /// Hooks-win guard: an `.inferred` write against a `.hooks`-owned surface is dropped
    /// outright, and critically does not even move `lastEventAt` -- the staleness clock keeps
    /// ticking from the last real hook event. `.inferred` writes also never carry a session key,
    /// even on a fresh (non-hooks) surface, since there is no session to key on.
    func testInferredWriteAgainstHooksPresenceIsDroppedAndNeverCarriesSessionKey() {
        let workspace = Workspace(title: "Test")
        let hooksPanelId = UUID()
        let now = Date()
        let sessionKey = AgentSessionKey(provider: "claude-code", sessionId: "sess-3", pid: nil)

        workspace.updatePanelAgentState(panelId: hooksPanelId, state: .working, source: .hooks, sessionKey: sessionKey, at: now)
        let originalLastEventAt = workspace.panelAgentPresence[hooksPanelId]!.lastEventAt

        workspace.updatePanelAgentState(panelId: hooksPanelId, state: .blocked, source: .inferred, at: now.addingTimeInterval(5))

        XCTAssertEqual(workspace.panelAgentPresence[hooksPanelId]?.state, .working)
        XCTAssertEqual(workspace.panelAgentPresence[hooksPanelId]?.source, .hooks)
        XCTAssertEqual(workspace.panelAgentPresence[hooksPanelId]?.lastEventAt, originalLastEventAt)
        XCTAssertEqual(workspace.panelAgentPresence[hooksPanelId]?.sessionKey, sessionKey)

        let freshPanelId = UUID()
        workspace.updatePanelAgentState(panelId: freshPanelId, state: .working, source: .inferred, sessionKey: sessionKey, at: now)
        XCTAssertNil(workspace.panelAgentPresence[freshPanelId]?.sessionKey)
    }

    /// Aggregation (worst-first): a blocked surface wins the workspace-level indicator over an
    /// idle one, and the stale flag reflects only the winning surface's own staleness, not any
    /// other surface's.
    func testAggregationPicksBlockedOverIdleAndStaleFlagFollowsWinnerOnly() {
        let workspace = Workspace(title: "Test")
        let idlePanelId = UUID()
        let blockedPanelId = UUID()
        let now = Date()
        let elevenMinutesAgo = now.addingTimeInterval(-660)

        workspace.updatePanelAgentState(panelId: idlePanelId, state: .idle, source: .hooks, at: now)
        workspace.updatePanelAgentState(panelId: blockedPanelId, state: .blocked, source: .hooks, at: elevenMinutesAgo)

        let staleIndicator = SidebarAgentIndicator.make(for: workspace, now: now)
        XCTAssertEqual(staleIndicator?.tint, .blocked)
        XCTAssertTrue(staleIndicator?.isStale ?? false)
        XCTAssertEqual(
            staleIndicator?.label,
            String(localized: "sidebar.agentIndicator.needsInputStale", defaultValue: "Needs input (stale)")
        )

        // Refresh the winning (blocked) surface only; the idle surface stays untouched (idle
        // never goes stale regardless). The indicator must flip back to non-stale.
        workspace.updatePanelAgentState(panelId: blockedPanelId, state: .blocked, source: .hooks, at: now)
        let freshIndicator = SidebarAgentIndicator.make(for: workspace, now: now)
        XCTAssertEqual(freshIndicator?.tint, .blocked)
        XCTAssertFalse(freshIndicator?.isStale ?? true)
    }

    // MARK: - OSC 7501 program authority (docs/program-status.md)

    func testProgramActiveBlocksHooksAndInferredWrites() {
        let workspace = Workspace(title: "Test")
        let panel = UUID()
        workspace.updatePanelAgentState(panelId: panel, state: .working, source: .program, programState: .working, programVerified: true)
        workspace.updatePanelAgentState(panelId: panel, state: .blocked, source: .hooks)
        workspace.updatePanelAgentState(panelId: panel, state: .idle, source: .hooks)
        workspace.updatePanelAgentState(panelId: panel, state: .blocked, source: .inferred)
        XCTAssertEqual(workspace.panelAgentStates[panel], .working)
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .program)
        XCTAssertEqual(workspace.panelAgentPresence[panel]?.programState, .working)
    }

    func testHookSessionIdRecordsResumeTargetWhileProgramOwnsPanel() {
        let workspace = Workspace(title: "Test")
        let panel = UUID()
        defer { AgentResumeStore.shared.forget(panelId: panel) }
        // Programa's own hook writes OSC 7501 `working` to the tty before its socket report,
        // so the program tier owns the panel by the time the session id arrives.
        workspace.updatePanelAgentState(panelId: panel, state: .working, source: .program, programState: .working, programVerified: true)
        workspace.updatePanelAgentState(
            panelId: panel,
            state: .working,
            source: .hooks,
            sessionKey: AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        )
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .program)
        XCTAssertEqual(
            AgentResumeStore.shared.target(panelId: panel),
            AgentResumeTarget(provider: "claude-code", sessionId: "session-1", cwd: nil)
        )
    }

    func testHookTranscriptPathIsKeptOnResumeTargetFromFirstReportCarryingIt() {
        let workspace = Workspace(title: "Test")
        let panel = UUID()
        defer { AgentResumeStore.shared.forget(panelId: panel) }
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        workspace.updatePanelAgentState(panelId: panel, state: .idle, source: .hooks, sessionKey: key)
        XCTAssertNil(AgentResumeStore.shared.target(panelId: panel)?.transcriptPath)
        workspace.updatePanelAgentState(
            panelId: panel, state: .working, source: .hooks, sessionKey: key, transcriptPath: "/tmp/a/session-1.jsonl"
        )
        workspace.updatePanelAgentState(
            panelId: panel, state: .idle, source: .hooks, sessionKey: key, transcriptPath: "/tmp/b/session-1.jsonl"
        )
        XCTAssertEqual(AgentResumeStore.shared.target(panelId: panel)?.transcriptPath, "/tmp/a/session-1.jsonl")
    }

    func testRestingProgramAcceptsOnlyActiveHookClaims() {
        let workspace = Workspace(title: "Test")
        let panel = UUID()
        workspace.updatePanelAgentState(panelId: panel, state: .idle, source: .program, programState: .done, programVerified: true)
        workspace.updatePanelAgentState(panelId: panel, state: .idle, source: .hooks)
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .program)
        XCTAssertEqual(workspace.panelAgentPresence[panel]?.programState, .done)

        workspace.updatePanelAgentState(panelId: panel, state: .working, source: .hooks)
        XCTAssertEqual(workspace.panelAgentStates[panel], .working)
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .hooks)
        XCTAssertNil(workspace.panelAgentPresence[panel]?.programState)
    }

    func testProgramWriteAlwaysAppliesOverHooks() {
        let workspace = Workspace(title: "Test")
        let panel = UUID()
        workspace.updatePanelAgentState(panelId: panel, state: .working, source: .hooks)
        workspace.updatePanelAgentState(panelId: panel, state: .blocked, source: .program, programState: .blocked, programVerified: true)
        XCTAssertEqual(workspace.panelAgentStates[panel], .blocked)
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .program)
    }

    func testHooksClearIgnoredWhileProgramOwnedAndProgramClearOnlyRemovesProgram() {
        let workspace = Workspace(title: "Test")
        let panel = UUID()
        workspace.updatePanelAgentState(panelId: panel, state: .working, source: .program, programState: .working, programVerified: true)
        workspace.clearPanelAgentState(panelId: panel)
        XCTAssertNotNil(workspace.panelAgentPresence[panel])

        workspace.clearPanelAgentState(panelId: panel, source: .program, programClear: .signed)
        XCTAssertNil(workspace.panelAgentPresence[panel])

        workspace.updatePanelAgentState(panelId: panel, state: .working, source: .hooks)
        workspace.clearPanelAgentState(panelId: panel, source: .program)
        XCTAssertNotNil(workspace.panelAgentPresence[panel])

        workspace.updatePanelAgentState(panelId: panel, state: .working, source: .program, programState: .working, programVerified: true)
        workspace.clearPanelAgentState(panelId: panel, force: true)
        XCTAssertNil(workspace.panelAgentPresence[panel])
    }

    func testDoneToErrorFiresPresenceChangeDespiteSameLegacyState() {
        let workspace = Workspace(title: "Test")
        let panel = UUID()
        workspace.updatePanelAgentState(panelId: panel, state: .idle, source: .program, programState: .done, programVerified: true)
        let before = workspace.panelAgentPresence[panel]
        workspace.updatePanelAgentState(
            panelId: panel, state: .idle, source: .program, programState: .error, programVerified: true, at: Date().addingTimeInterval(1)
        )
        XCTAssertEqual(workspace.panelAgentPresence[panel]?.programState, .error)
        XCTAssertNotEqual(workspace.panelAgentPresence[panel], before)
    }

    func testProgramPresenceIsNeverStale() {
        let workspace = Workspace(title: "Test")
        let panel = UUID()
        let longAgo = Date().addingTimeInterval(-3600)
        workspace.updatePanelAgentState(panelId: panel, state: .working, source: .program, programState: .working, programVerified: true, at: longAgo)
        XCTAssertEqual(workspace.panelAgentPresence[panel]?.isStale(now: Date()), false)
    }

    /// INC-1057: an OSC 7501 report without the surface's token (Claude Code's own status, or
    /// bytes anything in the terminal printed) drives the badge with the authority it always had,
    /// but never the route view: it names no writer and cannot end the work held route text waits
    /// on.
    func testUnsignedProgramReportsDriveTheBadgeButNeverTheRouteView() {
        let workspace = Workspace(title: "Test")
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        let hooksWorking = RouteAgentPresence(state: .working, source: .hooks, sessionKey: key)

        // Claude Code 2.1.295+: its own tokenless status interleaves with its hooks.
        let claude = UUID()
        workspace.updatePanelAgentState(panelId: claude, state: .working, source: .hooks, sessionKey: key)
        workspace.updatePanelAgentState(panelId: claude, state: .working, source: .program, programState: .working)
        XCTAssertEqual(workspace.panelAgentStateSources[claude], .program, "an unsigned report owns the badge as before")
        XCTAssertEqual(workspace.panelAgentPresence[claude]?.route, hooksWorking)
        XCTAssertTrue(workspace.agentWriterIdentified(panelId: claude), "routes still see the hooks session")

        // Esc: Claude reports idle itself and no Stop hook fires. The badge leaves Working, but no
        // idle reaches routes, so held text keeps waiting.
        workspace.updatePanelAgentState(panelId: claude, state: .idle, source: .program, programState: .idle)
        XCTAssertEqual(workspace.panelAgentStates[claude], .idle)
        XCTAssertEqual(workspace.panelAgentPresence[claude]?.route, hooksWorking, "an unsigned idle must not end the route turn")

        // The next turn's hooks reports move both; the Stop hook ends the route turn.
        workspace.updatePanelAgentState(panelId: claude, state: .working, source: .hooks, sessionKey: key)
        workspace.updatePanelAgentState(panelId: claude, state: .working, source: .program, programState: .working)
        workspace.updatePanelAgentState(panelId: claude, state: .idle, source: .hooks, sessionKey: key)
        XCTAssertEqual(workspace.panelAgentStates[claude], .working, "a hooks idle cannot end a program working badge")
        XCTAssertEqual(workspace.panelAgentPresence[claude]?.route?.state, .idle)

        // The SessionEnd hook's clear ends the route view; the badge stays with the program.
        workspace.clearPanelAgentState(panelId: claude)
        XCTAssertEqual(workspace.panelAgentStateSources[claude], .program)
        XCTAssertNil(workspace.panelAgentPresence[claude]?.route)
        XCTAssertFalse(workspace.agentWriterIdentified(panelId: claude))

        // Nothing trusted has reported: the unsigned report shows, without a writer.
        let bare = UUID()
        workspace.updatePanelAgentState(panelId: bare, state: .working, source: .program, programState: .working)
        XCTAssertEqual(workspace.panelAgentStateSources[bare], .program)
        XCTAssertNil(workspace.panelAgentPresence[bare]?.route)
        XCTAssertFalse(workspace.agentWriterIdentified(panelId: bare))

        // A signed report holds the route view the way a program holds the badge.
        let signed = UUID()
        workspace.updatePanelAgentState(
            panelId: signed, state: .working, source: .program, programState: .working, programVerified: true
        )
        workspace.updatePanelAgentState(panelId: signed, state: .idle, source: .program, programState: .done)
        workspace.updatePanelAgentState(panelId: signed, state: .idle, source: .hooks, sessionKey: key)
        XCTAssertEqual(workspace.panelAgentPresence[signed]?.programState, .done, "the unsigned done shows")
        XCTAssertEqual(workspace.panelAgentPresence[signed]?.route, RouteAgentPresence(state: .working, source: .program))
        XCTAssertTrue(workspace.agentWriterIdentified(panelId: signed))
    }

    /// INC-1057: a route-only report moves what routes see and never the badge (INC-413). It cannot
    /// end a stop for input unless it is marked as a resume, which only Claude Code's synchronous
    /// PostToolUse hook sends.
    func testRouteOnlyReportMovesTheRouteViewButNeverTheBadge() {
        let workspace = Workspace(title: "Test")
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        let panel = UUID()
        workspace.updatePanelRouteAgentState(panelId: panel, state: .working, source: .hooks, sessionKey: key)
        XCTAssertNil(workspace.panelAgentPresence[panel], "a route-only report never creates a badge")

        workspace.updatePanelAgentState(panelId: panel, state: .blocked, source: .hooks, sessionKey: key)
        workspace.updatePanelAgentState(panelId: panel, state: .blocked, source: .program, programState: .blocked)
        workspace.updatePanelRouteAgentState(panelId: panel, state: .working, source: .hooks, sessionKey: key)
        XCTAssertEqual(workspace.panelAgentPresence[panel]?.route?.state, .blocked, "only a resume ends a stop")
        workspace.updatePanelRouteAgentState(
            panelId: panel, state: .working, source: .hooks, sessionKey: key, resumesBlocked: true
        )
        XCTAssertEqual(workspace.panelAgentStates[panel], .blocked)
        XCTAssertEqual(workspace.panelAgentStateSources[panel], .program)
        XCTAssertEqual(workspace.panelAgentPresence[panel]?.programState, .blocked)
        XCTAssertEqual(workspace.panelAgentPresence[panel]?.route, RouteAgentPresence(state: .working, source: .hooks, sessionKey: key))
        XCTAssertEqual(workspace.routeAgentState(panelId: panel), .working)

        workspace.updatePanelRouteAgentState(panelId: panel, state: .idle, source: .program, resumesBlocked: true)
        workspace.updatePanelRouteAgentState(panelId: panel, state: .idle, source: .inferred, resumesBlocked: true)
        XCTAssertEqual(workspace.panelAgentPresence[panel]?.route?.state, .working, "only trusted reports move the route view")
    }

    /// INC-1057: the drain puts only a batch's last root record on the badge, so a signed root
    /// report earlier in the batch goes to the route view as it comes. An unsigned report that
    /// ends the batch cannot hide it from routes.
    func testASignedRootReportReachesTheRouteViewWhenAnUnsignedOneEndsTheBatch() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let panel = try XCTUnwrap(workspace.panels[panelId] as? TerminalPanel)
        let token = ProgramStatusToken.generate()
        panel.surface.setProgramStatusTokenDigestForTesting(ProgramStatusToken.digest(of: token))
        func report(_ state: ProgramStatusState, _ body: String) throws -> ProgramStatusDispatcher.Event {
            .report(try XCTUnwrap(ProgramStatusReport.parse(state: state, body: Data(body.utf8))))
        }
        let dispatcher = ProgramStatusDispatcher.shared

        dispatcher.apply([try report(.working, "programa_token=\(token)")], to: panel, in: workspace, manager: manager)
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.route, RouteAgentPresence(state: .working, source: .program))

        dispatcher.apply(
            [try report(.idle, "programa_token=\(token)"), try report(.working, "app=forged")],
            to: panel, in: workspace, manager: manager
        )
        XCTAssertEqual(workspace.panelAgentStates[panelId], .working, "the batch's last record owns the badge")
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.route?.state, .idle, "the signed idle still reached routes")
        XCTAssertTrue(workspace.agentWriterIdentified(panelId: panelId))

        dispatcher.apply(
            [try report(.working, "programa_token=ffffffffffffffffffffffffffffffff")],
            to: panel, in: workspace, manager: manager
        )
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.route?.state, .idle, "a wrong token is dropped")
    }

    // MARK: - INC-1124: unsigned reports arm the prompt gate but never close it

    @MainActor
    private struct PromptGateFixture {
        let manager: TabManager
        let workspace: Workspace
        let panelId: UUID
        let panel: TerminalPanel
        let token: String

        var hold: ProgramStatusKind? { panel.surface.activePromptHold()?.kind }

        func drain(_ events: [ProgramStatusDispatcher.Event]) {
            ProgramStatusDispatcher.shared.apply(events, to: panel, in: workspace, manager: manager)
        }
    }

    private func promptGateFixture() throws -> PromptGateFixture {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let panel = try XCTUnwrap(workspace.panels[panelId] as? TerminalPanel)
        let token = ProgramStatusToken.generate()
        panel.surface.setProgramStatusTokenDigestForTesting(ProgramStatusToken.digest(of: token))
        return PromptGateFixture(manager: manager, workspace: workspace, panelId: panelId, panel: panel, token: token)
    }

    private func osc(_ state: ProgramStatusState?, _ body: String) throws -> ProgramStatusDispatcher.Event {
        .report(try XCTUnwrap(ProgramStatusReport.parse(state: state, body: Data(body.utf8))))
    }

    /// Claude Code's own unsigned status owns the badge while it works, so the Notification hook's
    /// `blocked` never reaches the badge. It must still arm the prompt gate.
    func testHooksPermissionArmsTheGateWhileAnUnsignedProgramOwnsTheBadge() throws {
        let f = try promptGateFixture()
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .hooks, sessionKey: key)
        f.drain([try osc(.working, "app=claude")])
        XCTAssertEqual(f.workspace.panelAgentStateSources[f.panelId], .program)

        f.workspace.updatePanelAgentState(
            panelId: f.panelId, state: .blocked, source: .hooks, sessionKey: key, promptKind: .permission
        )
        XCTAssertEqual(f.workspace.panelAgentStates[f.panelId], .working, "the unsigned program keeps the badge")
        XCTAssertEqual(f.hold, .permission, "the hooks' permission prompt must refuse socket writes")
    }

    /// Printed bytes can move the badge off `blocked`; they must not lift the refusal or let a
    /// review comment's implicit Return reach the dialog. A signed report does lift it.
    func testUnsignedWorkingKeepsAPermissionPromptAndASignedOneLiftsIt() throws {
        let f = try promptGateFixture()
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        f.workspace.updatePanelAgentState(
            panelId: f.panelId, state: .blocked, source: .hooks, sessionKey: key, promptKind: .permission
        )
        XCTAssertEqual(f.hold, .permission)

        f.drain([try osc(.working, "app=forged")])
        XCTAssertEqual(f.workspace.panelAgentStates[f.panelId], .working, "the unsigned working still drives the badge")
        XCTAssertEqual(f.hold, .permission, "an unsigned working closed the permission prompt")
        XCTAssertFalse(f.workspace.canAutoSubmitToAgent(panelId: f.panelId), "an implicit Return would answer the prompt")

        f.drain([try osc(.working, "programa_token=\(f.token)")])
        XCTAssertNil(f.hold, "a signed working is the agent's own")
        XCTAssertTrue(f.workspace.canAutoSubmitToAgent(panelId: f.panelId))
    }

    /// A printed shell prompt mark and an unsigned `state=clear` drop the program's record, but
    /// neither proves the prompt is gone. `surface.clear_agent_state` still ends it.
    func testPromptMarkAndUnsignedClearKeepAPermissionPrompt() throws {
        let f = try promptGateFixture()
        f.drain([try osc(.blocked, "kind=permission")])
        XCTAssertEqual(f.hold, .permission, "an unsigned report may arm the prompt")

        f.drain([.prompt])
        XCTAssertNil(f.workspace.panelAgentPresence[f.panelId], "the prompt mark still drops the record")
        XCTAssertEqual(f.hold, .permission, "a printed prompt mark closed the permission prompt")

        f.drain([try osc(.blocked, "kind=permission")])
        f.drain([try osc(nil, "")])
        XCTAssertNil(f.workspace.panelAgentPresence[f.panelId], "the unsigned clear still drops the record")
        XCTAssertEqual(f.hold, .permission, "an unsigned clear closed the permission prompt")

        f.manager.clearSurfaceAgentState(tabId: f.workspace.id, surfaceId: f.panelId)
        XCTAssertNil(f.hold, "surface.clear_agent_state ends the prompt")
    }

    /// The hooks' SessionEnd writes a signed clear; outside tmux it is what removes the presence,
    /// so it must end the prompt.
    func testSignedClearLiftsAPermissionPrompt() throws {
        let f = try promptGateFixture()
        f.drain([try osc(.blocked, "kind=permission:programa_token=\(f.token)")])
        XCTAssertEqual(f.hold, .permission)

        f.drain([try osc(nil, "programa_token=\(f.token)")])
        XCTAssertNil(f.workspace.panelAgentPresence[f.panelId])
        XCTAssertNil(f.hold, "the agent's signed clear ends the prompt")
    }

    /// Printed bytes can arm the gate with an unsigned `blocked`, and that badge outranks hooks. It
    /// must not pin the gate: a trusted report or clear still ends it.
    func testAnUnsignedBlockedBadgeNeverPinsThePrompt() throws {
        let f = try promptGateFixture()
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        f.drain([try osc(.blocked, "kind=permission")])
        XCTAssertEqual(f.hold, .permission)
        f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .hooks, sessionKey: key)
        XCTAssertEqual(f.workspace.panelAgentStates[f.panelId], .blocked, "the unsigned program keeps the badge")
        XCTAssertNil(f.hold, "the hooks' working ends the prompt")

        f.drain([try osc(.blocked, "kind=permission")])
        XCTAssertEqual(f.hold, .permission)
        f.workspace.updatePanelRouteAgentState(
            panelId: f.panelId, state: .working, source: .hooks, sessionKey: key, resumesBlocked: true
        )
        XCTAssertNil(f.hold, "a resume ends the prompt")

        f.drain([try osc(.blocked, "kind=permission")])
        XCTAssertEqual(f.hold, .permission)
        f.manager.clearSurfaceAgentState(tabId: f.workspace.id, surfaceId: f.panelId)
        XCTAssertEqual(f.workspace.panelAgentStates[f.panelId], .blocked, "a hooks clear leaves the program's badge")
        XCTAssertNil(f.hold, "surface.clear_agent_state ends the prompt")
    }

    /// Claude Code under native status, killed at a permission prompt without its SessionEnd. The
    /// shell reports its prompt over the socket first (zsh precmd, bash PROMPT_COMMAND) while the
    /// hooks' route view is still `blocked`; the prompt mark printed after it then drops the
    /// program's record. That pair ends the prompt.
    func testShellPromptReportThenPromptMarkLiftsAPermissionPrompt() throws {
        let f = try armUnderNativeStatus()
        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .promptIdle)
        XCTAssertEqual(f.hold, .permission, "the hooks' route view is still blocked")
        f.drain([.prompt])
        XCTAssertNil(f.workspace.panelAgentPresence[f.panelId])
        XCTAssertNil(f.hold, "the shell's socket report and the mark after it end the prompt")
    }

    /// The mark is printable, so it counts only after the shell's own socket report, and only a
    /// report made after the prompt armed.
    func testPromptMarkWithoutAShellPromptReportSinceArmingKeepsThePrompt() throws {
        let f = try armUnderNativeStatus()
        f.drain([.prompt])
        XCTAssertEqual(f.workspace.panelAgentPresence[f.panelId]?.route?.state, .blocked, "the mark wiped the hooks' view")
        XCTAssertEqual(f.hold, .permission, "a printed mark while the shell runs the agent closed the prompt")

        let g = try promptGateFixture()
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        g.workspace.updatePanelShellActivityState(panelId: g.panelId, state: .promptIdle)
        g.workspace.updatePanelAgentState(panelId: g.panelId, state: .working, source: .hooks, sessionKey: key)
        g.drain([try osc(.working, "app=claude")])
        g.workspace.updatePanelAgentState(
            panelId: g.panelId, state: .blocked, source: .hooks, sessionKey: key, promptKind: .permission
        )
        g.drain([.prompt])
        XCTAssertEqual(g.hold, .permission, "a shell prompt report from before the prompt armed counted")
    }

    // MARK: - INC-1249: the shell's return is kept on the surface's prompt gate

    /// bash and fish send the shell's socket report in the background, so the prompt mark can land
    /// first. The mark alone keeps the prompt; the report that follows completes the pair.
    func testPromptMarkBeforeTheShellPromptReportLiftsAPermissionPrompt() throws {
        let f = try armUnderNativeStatus()
        f.drain([.prompt])
        XCTAssertEqual(f.hold, .permission, "a printed mark alone closed the prompt")

        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .promptIdle)
        XCTAssertNil(f.workspace.panelAgentPresence[f.panelId], "the hooks' blocked view outlived the agent")
        XCTAssertNil(f.hold, "the mark and the shell's report after it end the prompt")
    }

    /// A reporter repeating the prompt after the shell returned (a late hook, a screen sample) is
    /// still the same prompt: the shell's report keeps counting for the mark that follows.
    func testARepeatedPromptReportAfterTheShellReturnedKeepsItsReport() throws {
        let f = try armUnderNativeStatus()
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .promptIdle)
        f.workspace.updatePanelAgentState(
            panelId: f.panelId, state: .blocked, source: .hooks, sessionKey: key, promptKind: .permission
        )
        XCTAssertEqual(f.hold, .permission)
        f.drain([.prompt])
        XCTAssertNil(f.workspace.panelAgentPresence[f.panelId])
        XCTAssertNil(f.hold, "a repeated blocked report wiped the shell's return")
    }

    /// A command the shell starts after its report means the report no longer says the agent
    /// exited, so a mark after it keeps the prompt.
    func testACommandAfterTheShellPromptReportKeepsThePrompt() throws {
        let f = try armUnderNativeStatus()
        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .promptIdle)
        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .commandRunning)
        f.drain([.prompt])
        XCTAssertEqual(f.hold, .permission, "a report from before the shell's next command counted")
    }

    /// The shell's return belongs to the surface: moving the pane to another workspace (or window)
    /// between the report and the mark must not lose it.
    func testMovingThePaneBetweenTheShellPromptReportAndTheMarkKeepsTheReport() throws {
        let f = try armUnderNativeStatus()
        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .promptIdle)
        XCTAssertEqual(f.hold, .permission)

        let destination = f.manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        let transfer = try XCTUnwrap(f.workspace.detachSurface(panelId: f.panelId))
        let pane = try XCTUnwrap(destination.bonsplitController.allPaneIds.first)
        XCTAssertEqual(destination.attachDetachedSurface(transfer, inPane: pane, focus: false), f.panelId)
        XCTAssertEqual(f.hold, .permission, "the move itself closed the prompt")

        ProgramStatusDispatcher.shared.apply([.prompt], to: f.panel, in: destination, manager: f.manager)
        XCTAssertNil(destination.panelAgentPresence[f.panelId])
        XCTAssertNil(f.hold, "the shell's report was lost with the pane's old workspace")
    }

    /// Screen detection reads printed text, so it may end only a prompt it detected itself. Printed
    /// bytes that clear the program's record (a reset, an unsigned clear) and then paint a working
    /// agent must not end a prompt the hooks reported.
    func testScreenDetectionNeverEndsAPromptTheHooksReported() throws {
        let unsignedClear = try osc(nil, "")
        for clear: ProgramStatusDispatcher.Event in [.resetAll, unsignedClear] {
            let f = try armUnderNativeStatus()
            f.drain([clear])
            f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .inferred, inferredAgent: "claude-code")
            XCTAssertEqual(f.hold, .permission, "an inferred working after \(clear) ended the hooks' prompt")
        }

        let g = try armUnderNativeStatus()
        g.drain([.resetAll])
        g.workspace.clearPanelAgentState(panelId: g.panelId, source: .inferred)
        XCTAssertEqual(g.hold, .permission, "screen detection's clear ended the hooks' prompt")

        let h = try armUnderNativeStatus()
        h.drain([.resetAll])
        h.workspace.updatePanelAgentState(
            panelId: h.panelId, state: .blocked, source: .inferred, inferredAgent: "claude-code", promptKind: .permission
        )
        h.workspace.updatePanelAgentState(panelId: h.panelId, state: .working, source: .inferred, inferredAgent: "claude-code")
        XCTAssertEqual(h.hold, .permission, "screen detection re-reporting the prompt let it end the hooks' prompt")
    }

    func testScreenDetectionEndsAPromptItDetected() throws {
        let f = try promptGateFixture()
        f.workspace.updatePanelAgentState(
            panelId: f.panelId, state: .blocked, source: .inferred, inferredAgent: "aider", promptKind: .permission
        )
        XCTAssertEqual(f.hold, .permission)
        f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .inferred, inferredAgent: "aider")
        XCTAssertNil(f.hold)
    }

    /// A signed `blocked` early in a batch reaches only the route call; the unsigned report that
    /// ends the batch owns the badge. The signed prompt must still arm.
    func testASignedBlockedArmsThePromptWhenAnUnsignedReportEndsTheBatch() throws {
        let f = try promptGateFixture()
        f.drain([try osc(.blocked, "kind=permission:programa_token=\(f.token)"), try osc(.working, "app=forged")])
        XCTAssertEqual(f.workspace.panelAgentStates[f.panelId], .working)
        XCTAssertEqual(f.hold, .permission, "the signed permission prompt never armed")
    }

    /// Only a permission or sign-in prompt holds back the implicit Return; a kindless prompt the
    /// badge already left does not.
    func testAKindlessPromptDoesNotHoldBackTheImplicitReturn() throws {
        let f = try promptGateFixture()
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        f.workspace.updatePanelAgentState(panelId: f.panelId, state: .blocked, source: .hooks, sessionKey: key)
        f.drain([try osc(.working, "app=claude")])
        XCTAssertNotNil(f.panel.surface.promptReporter)
        XCTAssertTrue(f.workspace.canAutoSubmitToAgent(panelId: f.panelId))
    }

    /// INC-1125: a printed `idle` under a permission prompt moves the badge but must not release
    /// an idle wait, or an orchestrator sends its next prompt into the dialog. The person's
    /// answer (Esc here) releases it; it releases nothing else.
    func testAnIdleWaitHoldsWhileAPromptShowsUntilThePersonAnswers() throws {
        let original = AppDelegate.shared
        let app = AppDelegate()
        AppDelegate.shared = app
        defer { AppDelegate.shared = original }
        let f = try promptGateFixture()
        app.tabManager = f.manager
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        app.registerMainWindow(window, windowId: UUID(), tabManager: f.manager, sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState())
        defer { withExtendedLifetime(window) {} }

        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .hooks, sessionKey: key)
        f.workspace.updatePanelAgentState(
            panelId: f.panelId, state: .blocked, source: .hooks, sessionKey: key, promptKind: .permission
        )
        XCTAssertEqual(f.hold, .permission)

        var idleFired: [AgentActivityState?] = []
        let idleToken = AgentStateWaitRegistry.shared.addWaiter(surfaceId: f.panelId, condition: .idle) { state, _ in
            idleFired.append(state)
        }
        defer { AgentStateWaitRegistry.shared.removeWaiter(surfaceId: f.panelId, token: idleToken) }

        f.drain([try osc(.idle, "app=forged")])
        XCTAssertEqual(f.workspace.panelAgentStates[f.panelId], .idle, "the unsigned idle still drives the badge")
        XCTAssertEqual(f.hold, .permission, "an unsigned idle closed the permission prompt")
        XCTAssertTrue(idleFired.isEmpty, "a printed idle released an idle wait while the permission prompt shows")

        var anyChangeFired = false
        let anyChangeToken = AgentStateWaitRegistry.shared.addWaiter(surfaceId: f.panelId, condition: .anyChange) { _, _ in
            anyChangeFired = true
        }
        defer { AgentStateWaitRegistry.shared.removeWaiter(surfaceId: f.panelId, token: anyChangeToken) }

        f.panel.surface.noteDraftEvent(.dismissed)
        XCTAssertNil(f.hold)
        XCTAssertEqual(idleFired, [.idle], "the person's answer must release the held idle wait")
        XCTAssertFalse(anyChangeFired, "answering the prompt changed no agent state")
    }

    /// INC-1147: printed bytes that drop the program's record (a reset, an unsigned clear, a prompt
    /// mark the shell did not report) leave what the hooks said; the badge falls back to it.
    func testPrintedClearsKeepTheHooksView() throws {
        let unsignedClear = try osc(nil, "")
        for clear: ProgramStatusDispatcher.Event in [.resetAll, unsignedClear, .prompt] {
            let f = try armUnderNativeStatus()
            f.drain([clear])
            let presence = try XCTUnwrap(f.workspace.panelAgentPresence[f.panelId], "\(clear) wiped the hooks' view")
            XCTAssertEqual(presence.route?.state, .blocked, "\(clear)")
            XCTAssertEqual(presence.state, .blocked, "\(clear): the badge shows the hooks' view")
            XCTAssertEqual(presence.source, .hooks, "\(clear)")
            XCTAssertEqual(f.hold, .permission, "\(clear)")

            f.manager.clearSurfaceAgentState(tabId: f.workspace.id, surfaceId: f.panelId)
            XCTAssertNil(f.workspace.panelAgentPresence[f.panelId], "\(clear): the hooks' clear still ends it")
            XCTAssertNil(f.hold, "\(clear)")
        }
    }

    /// A signed route view outlives a printed reset too, and the agent's signed clear still ends it
    /// once its record is gone.
    func testASignedViewOutlivesAPrintedResetAndEndsOnASignedClear() throws {
        let f = try promptGateFixture()
        f.drain([try osc(.working, "programa_token=\(f.token)")])
        f.drain([.resetAll])
        XCTAssertEqual(f.workspace.panelAgentPresence[f.panelId]?.route, RouteAgentPresence(state: .working, source: .program))
        XCTAssertTrue(f.workspace.agentWriterIdentified(panelId: f.panelId))

        f.drain([try osc(nil, "programa_token=\(f.token)")])
        XCTAssertNil(f.workspace.panelAgentPresence[f.panelId], "the agent's signed clear ends it")
    }

    /// A signed agent killed mid-turn where the mark lands before the shell's socket report (fish,
    /// and bash's background report): the mark leaves the signed view, and the report then ends it.
    func testTheShellsPromptReportEndsASignedViewAMarkLeftBehind() throws {
        let f = try promptGateFixture()
        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .commandRunning)
        f.drain([try osc(.working, "programa_token=\(f.token)")])
        f.drain([.prompt])
        XCTAssertEqual(f.workspace.panelAgentPresence[f.panelId]?.route?.state, .working, "the mark alone keeps the view")

        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .promptIdle)
        XCTAssertNil(f.workspace.panelAgentPresence[f.panelId], "the shell's return ends an agent whose record is gone")
    }

    /// Screen detection reads printed text too: its clear drops its own badge but keeps what the
    /// hooks said.
    func testScreenDetectionsClearKeepsTheHooksView() throws {
        let f = try promptGateFixture()
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        f.workspace.updatePanelAgentState(
            panelId: f.panelId, state: .blocked, source: .hooks, sessionKey: key, promptKind: .permission
        )
        f.drain([try osc(.done, "app=forged")])
        f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .inferred, inferredAgent: "claude-code")
        XCTAssertEqual(f.workspace.panelAgentStateSources[f.panelId], .inferred)

        f.workspace.clearPanelAgentState(panelId: f.panelId, source: .inferred)
        XCTAssertEqual(f.workspace.panelAgentPresence[f.panelId]?.route?.state, .blocked, "screen detection's clear wiped the hooks' view")
        XCTAssertEqual(f.hold, .permission)
    }

    // MARK: - INC-1123: routes learn whether a trusted reporter made each frame

    /// What `SocketEventBroadcaster.shared` hands event routes while `body` runs.
    private func routeEvents(_ body: () throws -> Void) rethrows -> [RouteEvent] {
        let log = RouteEventLog()
        let tap = SocketEventBroadcaster.shared.routeTap
        tap.redirectForTesting { log.append($0) }
        defer { tap.redirectForTesting(nil) }
        try body()
        return log.events
    }

    private func states(_ events: [RouteEvent]) -> [String] {
        events.map { "\($0.topic.split(separator: "/").last ?? "") trusted=\($0.trusted)" }
    }

    func testASignedClearHandsRoutesATrustedNone() throws {
        let f = try promptGateFixture()
        let events = try routeEvents {
            f.drain([try osc(.working, "programa_token=\(f.token)")])
            f.drain([try osc(nil, "programa_token=\(f.token)")])
        }
        XCTAssertEqual(states(events), ["working trusted=true", "none trusted=true"])

        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        let hooks = routeEvents {
            f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .hooks, sessionKey: key)
            f.manager.clearSurfaceAgentState(tabId: f.workspace.id, surfaceId: f.panelId)
        }
        XCTAssertEqual(states(hooks), ["working trusted=true", "none trusted=true"], "a hooks clear stays trusted")
    }

    func testAnUnsignedClearHandsRoutesAnUntrustedNone() throws {
        let f = try promptGateFixture()
        let events = try routeEvents {
            f.drain([try osc(.working, "app=forged")])
            f.drain([try osc(nil, "")])
        }
        XCTAssertEqual(states(events), ["working trusted=false", "none trusted=false"])

        let reset = try routeEvents {
            f.drain([try osc(.working, "app=forged")])
            f.drain([.resetAll])
        }
        XCTAssertEqual(states(reset), ["working trusted=false", "none trusted=false"], "a reset is printed bytes too")
    }

    /// The shell's socket report makes a prompt mark's clear trusted, but not the presence it
    /// clears: an agent only printed bytes reported hands routes an untrusted `none`.
    func testAShellPromptClearOfAPrintedAgentHandsRoutesAnUntrustedNone() throws {
        for (body, trusted) in [("app=forged", false), ("programa_token=", true)] {
            let f = try promptGateFixture()
            let report = body == "programa_token=" ? body + f.token : body
            let events = try routeEvents {
                f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .commandRunning)
                f.drain([try osc(.working, report)])
                f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .promptIdle)
                f.drain([.prompt])
            }
            XCTAssertNil(f.workspace.panelAgentPresence[f.panelId], body)
            XCTAssertEqual(states(events), ["working trusted=\(trusted)", "none trusted=\(trusted)"], body)
        }
    }

    /// A sidebar reset ends every agent at once; each ending is as trusted as the agent it ends,
    /// and routes see the route view's state as the previous one.
    func testASidebarResetHandsRoutesTheTrustOfEachAgent() throws {
        let f = try promptGateFixture()
        let printed = try routeEvents {
            f.drain([try osc(.working, "app=forged")])
            f.workspace.resetSidebarContext()
        }
        XCTAssertEqual(states(printed), ["working trusted=false", "none trusted=false"])

        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        let hooks = try routeEvents {
            f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .hooks, sessionKey: key)
            f.drain([try osc(.idle, "app=claude")])
            f.workspace.resetSidebarContext()
        }
        XCTAssertEqual(states(hooks), ["working trusted=true", "none trusted=true"])
        XCTAssertEqual(hooks.last?.fields["previous_state"], "working", "routes saw the hooks' working, not the badge's idle")
    }

    /// Closing a terminal ends its agent the same way.
    func testFinalizingAClosedTerminalHandsRoutesTheTrustOfItsAgent() throws {
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        for hooked in [false, true] {
            let workspace = Workspace()
            defer { workspace.teardownAllPanels() }
            let first = try XCTUnwrap(workspace.focusedPanelId)
            let panel = try XCTUnwrap(workspace.newTerminalSplit(from: first, orientation: .horizontal, focus: false))
            if hooked {
                workspace.updatePanelAgentState(panelId: panel.id, state: .working, source: .hooks, sessionKey: key)
            }
            workspace.updatePanelAgentState(panelId: panel.id, state: .idle, source: .program, programState: .idle)
            let transfer = try XCTUnwrap(workspace.detachSurface(panelId: panel.id))
            let events = routeEvents { transfer.finalizePermanently() }
            XCTAssertEqual(states(events), ["none trusted=\(hooked)"], "hooked=\(hooked)")
            XCTAssertEqual(events.last?.fields["previous_state"], hooked ? "working" : "idle", "hooked=\(hooked)")
        }
    }

    func testScreenInferenceHandsRoutesUntrustedFrames() throws {
        let f = try promptGateFixture()
        let events = routeEvents {
            f.workspace.updatePanelAgentState(
                panelId: f.panelId, state: .idle, source: .inferred, inferredAgent: "claude-code"
            )
            f.workspace.clearPanelAgentState(panelId: f.panelId, source: .inferred)
        }
        XCTAssertEqual(states(events), ["idle trusted=false", "none trusted=false"])
    }

    /// The shell runs Claude Code, whose own unsigned status owns the badge, and its Notification
    /// hook arms a permission prompt.
    private func armUnderNativeStatus() throws -> PromptGateFixture {
        let f = try promptGateFixture()
        let key = AgentSessionKey(provider: "claude-code", sessionId: "session-1", pid: nil)
        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .promptIdle)
        f.workspace.updatePanelShellActivityState(panelId: f.panelId, state: .commandRunning)
        f.workspace.updatePanelAgentState(panelId: f.panelId, state: .working, source: .hooks, sessionKey: key)
        f.drain([try osc(.working, "app=claude")])
        f.workspace.updatePanelAgentState(
            panelId: f.panelId, state: .blocked, source: .hooks, sessionKey: key, promptKind: .permission
        )
        XCTAssertEqual(f.hold, .permission)
        return f
    }
}

@MainActor
final class TerminalTabAgentIconTests: XCTestCase {
    func testResolverMapsEveryLogoAgentAndIgnoresCaseAndWhitespace() {
        let expected: [String: String] = [
            "claude-code": "AgentIconClaudeCode",
            "codex": "AgentIconCodex",
            "copilot-cli": "AgentIconCopilot",
            "cursor-agent": "AgentIconCursor",
            "gemini-cli": "AgentIconGeminiCLI",
            "opencode": "AgentIconOpenCode",
            "antigravity": "AgentIconAntigravity",
            "agy": "AgentIconAntigravity",
            "aider": "AgentIconAider",
            "amp": "AgentIconAmp",
            "cline": "AgentIconCline",
            "droid": "AgentIconDroid",
            "goose": "AgentIconGoose",
            "grok": "AgentIconGrok",
            "kiro": "AgentIconKiro",
            "kiro-cli": "AgentIconKiro",
            "letta": "AgentIconLetta",
            "pi": "AgentIconPi",
            "qwen-code": "AgentIconQwen",
            "qwen": "AgentIconQwen",
        ]
        for (identifier, asset) in expected {
            XCTAssertEqual(TerminalTabAgentIconResolver.assetName(forAgent: identifier), asset, identifier)
        }
        XCTAssertEqual(TerminalTabAgentIconResolver.assetName(forAgent: "  Claude-Code\n"), "AgentIconClaudeCode")
        XCTAssertEqual(TerminalTabAgentIconResolver.assetName(forAgent: "CODEX"), "AgentIconCodex")
    }

    func testEveryBundledManifestAgentHasALogoThatLoadsFromTheAppBundle() {
        for agent in AgentManifestLoader.bundledAgentIds {
            let asset = TerminalTabAgentIconResolver.assetName(forAgent: agent)
            XCTAssertNotNil(asset, "no logo mapped for bundled agent \(agent)")
            if let asset {
                XCTAssertNotNil(AgentIconImageResolver.image(for: .asset(asset)), "\(asset) missing from the asset catalog")
            }
        }
    }

    func testResolverReturnsNilForUnknownShellCommandsAndEmpty() {
        for identifier in ["unknown", "", "agent", "pip", "ping", "amplify", "git", "zsh", "node"] {
            XCTAssertNil(TerminalTabAgentIconResolver.assetName(forAgent: identifier), identifier)
        }
    }

    func testUnknownAgentWithoutAppFallsBackToNoIcon() {
        let lookup = TerminalTabAgentIconResolver.Lookup(
            executablePath: { _ in "/usr/local/bin/some-new-agent" },
            appExists: { _ in true },
            excludedAppPath: nil
        )
        XCTAssertNil(TerminalTabAgentIconResolver.icon(forAgents: ["some-new-agent"], pid: 42, lookup: lookup))
    }

    func testTabIconAssetFollowsHookPresenceAndClearsWhenAgentLeaves() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let tabId = try XCTUnwrap(workspace.surfaceIdFromPanelId(panelId))
        XCTAssertNil(workspace.bonsplitController.tab(tabId)?.agentIcon)

        workspace.updatePanelAgentState(
            panelId: panelId,
            state: .working,
            source: .hooks,
            sessionKey: AgentSessionKey(provider: "codex", sessionId: "s1", pid: nil)
        )
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconCodex"))

        workspace.clearPanelAgentState(panelId: panelId)
        XCTAssertNil(workspace.bonsplitController.tab(tabId)?.agentIcon)
    }

    func testRunningAgentProcessShowsItsLogoUntilItExits() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let tabId = try XCTUnwrap(workspace.surfaceIdFromPanelId(panelId))
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["zsh"])
        XCTAssertNil(workspace.panelAgentPresence[panelId])

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["agy"])
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.source, .inferred)
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconAntigravity"))

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["agy"])
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconAntigravity"))

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["zsh"])
        XCTAssertNil(workspace.panelAgentPresence[panelId])
        XCTAssertNil(workspace.bonsplitController.tab(tabId)?.agentIcon)
    }

    func testRunningAgentProcessKeepsItsPIDAcrossScreenSamples() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["agy"], processIDs: ["agy": 4242])
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.inferredPid, 4242)

        workspace.updatePanelAgentState(panelId: panelId, state: .working, source: .inferred, inferredAgent: "antigravity")
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.inferredPid, 4242)

        workspace.updatePanelAgentState(panelId: panelId, state: .working, source: .inferred, inferredAgent: "claude-code")
        XCTAssertNil(workspace.panelAgentPresence[panelId]?.inferredPid)
    }

    func testPIDArrivingAfterScreenRecognitionReachesThePresence() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })
        let antigravity = try XCTUnwrap(AgentManifestLoader.shared.manifest(forAgent: "antigravity"))
        engine.promoteCandidate(surfaceId: panelId, workspaceId: workspace.id, manifest: antigravity)
        workspace.updatePanelAgentState(panelId: panelId, state: .working, source: .inferred, inferredAgent: "antigravity")
        XCTAssertNil(workspace.panelAgentPresence[panelId]?.inferredPid)

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["agy"], processIDs: ["agy": 77])
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.inferredPid, 77)
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.state, .working)
    }

    func testHeartbeatKeepsTheIconSourceAndAChangedAgentDoesNot() {
        let key = AgentSessionKey(provider: "codex", sessionId: "s", pid: 9)
        let first = AgentPresence(state: .working, source: .hooks, lastEventAt: Date(timeIntervalSince1970: 1), sessionKey: key)
        var heartbeat = first
        heartbeat.lastEventAt = Date(timeIntervalSince1970: 50)
        XCTAssertEqual(first.iconSource, heartbeat.iconSource)

        var otherPid = first
        otherPid.sessionKey = AgentSessionKey(provider: "codex", sessionId: "s", pid: 10)
        XCTAssertNotEqual(first.iconSource, otherPid.iconSource)
    }

    func testForegroundSwitchToAnotherAgentReplacesTheLogo() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let tabId = try XCTUnwrap(workspace.surfaceIdFromPanelId(panelId))
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["agy"])
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconAntigravity"))

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["claude"])
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.inferredAgent, "claude-code")
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconClaudeCode"))

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["zsh"])
        XCTAssertNil(workspace.panelAgentPresence[panelId])
    }

    func testProcessBackedCandidateSurvivesTheScreenDemotionGrace() async throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let clock = InferenceTestClock()
        let engine = AgentScreenDetectionEngine(now: { clock.now() }, resolveWorkspace: { _, _ in workspace })
        let antigravity = try XCTUnwrap(AgentManifestLoader.shared.manifest(forAgent: "antigravity"))
        engine.promoteCandidate(surfaceId: panelId, workspaceId: workspace.id, manifest: antigravity)
        workspace.updatePanelAgentState(panelId: panelId, state: .idle, source: .inferred, inferredAgent: "antigravity")

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["agy"])
        clock.advance(to: 31)
        engine.processSample(surfaceId: panelId, workspaceId: workspace.id, manifest: antigravity, text: "ordinary shell")
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.source, .inferred)

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: [])
        XCTAssertNil(workspace.panelAgentPresence[panelId])
    }

    func testRunningAgentProcessDoesNotReplaceHookReportedAgent() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let tabId = try XCTUnwrap(workspace.surfaceIdFromPanelId(panelId))
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })
        workspace.updatePanelAgentState(
            panelId: panelId,
            state: .working,
            source: .hooks,
            sessionKey: AgentSessionKey(provider: "codex", sessionId: "s1", pid: nil)
        )

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: ["agy"])
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.source, .hooks)
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconCodex"))

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panelId, commands: [])
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconCodex"))
    }

    func testTabIconAssetFollowsInferredAgentAndSkipsAgentsWithoutLogo() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let tabId = try XCTUnwrap(workspace.surfaceIdFromPanelId(panelId))

        workspace.updatePanelAgentState(panelId: panelId, state: .working, source: .inferred, inferredAgent: "gemini-cli")
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconGeminiCLI"))

        workspace.clearPanelAgentState(panelId: panelId)
        workspace.clearPanelAgentState(panelId: panelId)
        workspace.updatePanelAgentState(panelId: panelId, state: .working, source: .inferred, inferredAgent: "aider")
        XCTAssertEqual(workspace.bonsplitController.tab(tabId)?.agentIcon, .asset("AgentIconAider"))

        workspace.clearPanelAgentState(panelId: panelId)
        workspace.updatePanelAgentState(panelId: panelId, state: .working, source: .inferred, inferredAgent: "agent-without-logo")
        XCTAssertNil(workspace.bonsplitController.tab(tabId)?.agentIcon)
    }

    private func makeIconLookup(
        paths: [pid_t: String] = [:],
        installed: Set<AgentIcon> = [],
        excluded: String? = nil
    ) -> TerminalTabAgentIconResolver.Lookup {
        TerminalTabAgentIconResolver.Lookup(
            executablePath: { paths[$0] },
            appExists: { installed.contains($0) },
            excludedAppPath: excluded
        )
    }

    func testIconChainPrefersBundledAssetOverProcessApp() {
        let lookup = makeIconLookup(
            paths: [42: "/Applications/Cursor.app/Contents/MacOS/Cursor"],
            installed: [.appBundle("/Applications/Cursor.app")]
        )
        XCTAssertEqual(
            TerminalTabAgentIconResolver.icon(forAgents: ["codex"], pid: 42, lookup: lookup),
            .asset("AgentIconCodex")
        )
    }

    func testIconChainUsesEnclosingAppOfAgentProcessBeforeIdentifierMap() {
        let appPath = "/Applications/Fancy Agent.app"
        let lookup = makeIconLookup(
            paths: [7: "\(appPath)/Contents/Frameworks/Helper.app/Contents/MacOS/helper"],
            installed: [.appBundle(appPath), .appBundle("com.example.mapped")]
        )
        XCTAssertEqual(
            TerminalTabAgentIconResolver.icon(
                forAgents: ["fancy"],
                pid: 7,
                lookup: lookup,
                appBundleIdentifiers: ["fancy": "com.example.mapped"]
            ),
            .appBundle(appPath)
        )
    }

    func testIconChainFallsBackToIdentifierMapWhenProcessHasNoApp() {
        let mapped = ["fancy": "com.example.mapped"]
        let installed = makeIconLookup(
            paths: [7: "/usr/local/bin/fancy"],
            installed: [.appBundle("com.example.mapped")]
        )
        XCTAssertEqual(
            TerminalTabAgentIconResolver.icon(forAgents: ["Fancy "], pid: 7, lookup: installed, appBundleIdentifiers: mapped),
            .appBundle("com.example.mapped")
        )
        XCTAssertEqual(
            TerminalTabAgentIconResolver.icon(forAgents: ["fancy"], pid: nil, lookup: installed, appBundleIdentifiers: mapped),
            .appBundle("com.example.mapped")
        )
    }

    func testIconChainIsNilWhenNothingResolvesOrAppIsMissing() {
        let mapped = ["fancy": "com.example.mapped"]
        let nothingInstalled = makeIconLookup(paths: [7: "/Applications/Gone.app/Contents/MacOS/gone"])
        XCTAssertNil(TerminalTabAgentIconResolver.icon(forAgents: ["fancy"], pid: 7, lookup: nothingInstalled, appBundleIdentifiers: mapped))
        XCTAssertNil(TerminalTabAgentIconResolver.icon(forAgents: ["agent-without-logo"], pid: 99, lookup: nothingInstalled, appBundleIdentifiers: [:]))
        XCTAssertNil(TerminalTabAgentIconResolver.icon(forAgents: [], pid: nil, lookup: nothingInstalled, appBundleIdentifiers: mapped))
    }

    func testIconChainNeverOffersProgramasOwnApp() {
        let own = "/Applications/Programa.app"
        let lookup = makeIconLookup(
            paths: [5: "\(own)/Contents/Resources/bin/programa"],
            installed: [.appBundle(own)],
            excluded: own
        )
        XCTAssertNil(TerminalTabAgentIconResolver.icon(forAgents: ["unknown"], pid: 5, lookup: lookup, appBundleIdentifiers: [:]))
    }

    func testEnclosingAppPathTakesOutermostApp() {
        XCTAssertEqual(
            TerminalTabAgentIconResolver.enclosingAppPath(of: "/Applications/Zed.app/Contents/MacOS/zed"),
            "/Applications/Zed.app"
        )
        XCTAssertEqual(
            TerminalTabAgentIconResolver.enclosingAppPath(of: "/Applications/A.app/Contents/Frameworks/B.app/Contents/MacOS/b"),
            "/Applications/A.app"
        )
        XCTAssertNil(TerminalTabAgentIconResolver.enclosingAppPath(of: "/usr/local/bin/claude"))
    }
}
