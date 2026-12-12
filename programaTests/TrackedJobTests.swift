import Foundation
import XCTest
import Bonsplit

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class TrackedJobTests: XCTestCase {
    func testVanishedListenerIsDroppedInsteadOfMarkedExited() {
        let workspace = Workspace()
        let surface = UUID()
        workspace.updateServerJobs(
            panelProcesses: [(surface, [ListeningProcess(pid: 10, command: "node", ports: [3000])])],
            agentProcesses: []
        )
        XCTAssertEqual(workspace.trackedJobs.map(\.name), ["node"])
        XCTAssertEqual(workspace.trackedJobs.first?.state, .running)

        workspace.updateServerJobs(panelProcesses: [(surface, [])], agentProcesses: [])
        XCTAssertTrue(workspace.trackedJobs.isEmpty)
    }

    func testOnlyTheLiveListenerSurvivesWhenAnotherVanishes() {
        let workspace = Workspace()
        let surface = UUID()
        workspace.updateServerJobs(
            panelProcesses: [(surface, [
                ListeningProcess(pid: 10, command: "node", ports: [3000]),
                ListeningProcess(pid: 11, command: "python3", ports: [8000]),
            ])],
            agentProcesses: []
        )
        workspace.updateServerJobs(
            panelProcesses: [(surface, [ListeningProcess(pid: 11, command: "python3", ports: [8000])])],
            agentProcesses: []
        )
        XCTAssertEqual(workspace.trackedJobs.map(\.pid), [11])
    }

    func testExplicitJobOutcomesAreCappedAtTwo() {
        let workspace = Workspace()
        let surface = UUID()
        let ids = (0..<4).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            workspace.reportTrackedJob(id: id, surfaceId: surface, name: "job\(index)", state: .running)
        }
        for id in ids {
            workspace.reportTrackedJob(id: id, surfaceId: surface, name: nil, state: .succeeded)
        }
        XCTAssertEqual(workspace.trackedJobs.count, 2)
        XCTAssertTrue(workspace.trackedJobs.allSatisfy { $0.state == .succeeded })
    }

    func testRunningJobsAreNeverEvictedByTheOutcomeCap() {
        let workspace = Workspace()
        let surface = UUID()
        let finished = (0..<3).map { _ in UUID() }
        for (index, id) in finished.enumerated() {
            workspace.reportTrackedJob(id: id, surfaceId: surface, name: "done\(index)", state: .running)
        }
        workspace.reportTrackedJob(id: UUID(), surfaceId: surface, name: "live", state: .running)
        for id in finished {
            workspace.reportTrackedJob(id: id, surfaceId: surface, name: nil, state: .failed)
        }
        XCTAssertEqual(workspace.trackedJobs.filter { $0.state == .running }.map(\.name), ["live"])
        XCTAssertEqual(workspace.trackedJobs.filter { $0.state == .failed }.count, 2)
    }

    func testAgentProcessNamedByVersionShowsTheAgentName() {
        let workspace = Workspace()
        workspace.updateServerJobs(
            panelProcesses: [],
            agentProcesses: [ListeningProcess(pid: 42, command: "2.1.337", ports: [49875])],
            agentNames: [42: TrackedJob.agentName(forStatusKey: "claude_code")]
        )
        XCTAssertEqual(workspace.trackedJobs.map(\.name), ["claude"])

        workspace.updateServerJobs(
            panelProcesses: [],
            agentProcesses: [ListeningProcess(pid: 42, command: "2.1.337", ports: [49875])],
            agentNames: [42: "claude"]
        )
        XCTAssertEqual(workspace.trackedJobs.count, 1, "the renamed job keeps matching its listener")
    }

    func testDisplayNameOnlyReplacesBareVersionStringsOfKnownAgents() {
        let names = [42: "claude"]
        XCTAssertEqual(TrackedJob.displayName(command: "2.1.337", pid: 42, agentNames: names), "claude")
        XCTAssertEqual(TrackedJob.displayName(command: "2.1.337", pid: 43, agentNames: names), "2.1.337")
        XCTAssertEqual(TrackedJob.displayName(command: "node", pid: 42, agentNames: names), "node")
        XCTAssertEqual(TrackedJob.displayName(command: "2", pid: 42, agentNames: names), "2")
        XCTAssertEqual(TrackedJob.displayName(command: "v2.1", pid: 42, agentNames: names), "v2.1")
        XCTAssertEqual(TrackedJob.agentName(forStatusKey: "codex"), "codex")
        XCTAssertEqual(TrackedJob.agentName(forStatusKey: "codex.session-1"), "codex")
        XCTAssertEqual(TrackedJob.agentName(forStatusKey: "claude_code"), "claude")
    }

    // MARK: - Liveness

    func testRunningJobWhoseReporterDiedIsMarkedExited() {
        let workspace = Workspace()
        let surface = UUID()
        let live = UUID(), dead = UUID()
        workspace.reportTrackedJob(id: live, surfaceId: surface, name: "live", state: .running, reporterPid: 100)
        workspace.reportTrackedJob(id: dead, surfaceId: surface, name: "dead", state: .running, reporterPid: 200)

        workspace.reapAbandonedTrackedJobs(isProcessAlive: { $0 == 100 })

        XCTAssertEqual(workspace.trackedJobs.first { $0.name == "live" }?.state, .running)
        XCTAssertEqual(workspace.trackedJobs.first { $0.name == "dead" }?.state, .exited)
    }

    func testRunningJobWithoutAReporterExpiresWhenItsLeaseRunsOut() {
        let workspace = Workspace()
        let start = Date(timeIntervalSince1970: 1_000_000)
        workspace.reportTrackedJob(id: UUID(), surfaceId: UUID(), name: "old-cli", state: .running, now: start)

        workspace.reapAbandonedTrackedJobs(now: start + TrackedJob.unownedRunningLease - 1, isProcessAlive: { _ in false })
        XCTAssertEqual(workspace.trackedJobs.first?.state, .running)

        workspace.reapAbandonedTrackedJobs(now: start + TrackedJob.unownedRunningLease + 1, isProcessAlive: { _ in false })
        XCTAssertEqual(workspace.trackedJobs.first?.state, .exited)
    }

    func testReapingLeavesAutoDetectedServersToThePortScan() {
        let workspace = Workspace()
        workspace.updateServerJobs(
            panelProcesses: [(UUID(), [ListeningProcess(pid: 10, command: "node", ports: [3000])])],
            agentProcesses: []
        )
        workspace.reapAbandonedTrackedJobs(isProcessAlive: { _ in false })
        XCTAssertEqual(workspace.trackedJobs.first?.state, .running)
    }

    func testProcessLivenessSeesALiveAndAnExitedProcess() throws {
        XCTAssertTrue(TrackedJob.isProcessAlive(Int(getpid())))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        XCTAssertFalse(TrackedJob.isProcessAlive(Int(process.processIdentifier)))
    }

    // MARK: - Move and undo-close

    func testMovedTerminalKeepsItsTrackedJobForTheFinalReport() throws {
        let source = Workspace(), destination = Workspace()
        defer { source.teardownAllPanels(); destination.teardownAllPanels() }
        _ = try XCTUnwrap(source.focusedPanelId)
        let moving = try XCTUnwrap(source.newTerminalSurfaceInFocusedPane(focus: false)).id
        let job = UUID()
        source.reportTrackedJob(id: job, surfaceId: moving, name: "build", state: .running, reporterPid: 100)

        let detached = try XCTUnwrap(source.detachSurface(panelId: moving))
        let pane = try XCTUnwrap(destination.bonsplitController.allPaneIds.first)
        XCTAssertEqual(destination.attachDetachedSurface(detached, inPane: pane, focus: false), moving)

        XCTAssertTrue(source.trackedJobs.isEmpty)
        XCTAssertEqual(destination.trackedJobs.map(\.name), ["build"])
        destination.reportTrackedJob(id: job, surfaceId: moving, name: nil, state: .succeeded)
        XCTAssertEqual(destination.trackedJobs.first?.state, .succeeded)
    }

    func testUndoneCloseKeepsTheTerminalsTrackedJob() throws {
        let workspace = Workspace()
        defer { workspace.teardownAllPanels() }
        _ = try XCTUnwrap(workspace.focusedPanelId)
        let closing = try XCTUnwrap(workspace.newTerminalSurfaceInFocusedPane(focus: false)).id
        let job = UUID()
        workspace.reportTrackedJob(id: job, surfaceId: closing, name: "test", state: .running, reporterPid: 100)

        var staged: (transfer: Workspace.DetachedSurfaceTransfer, pane: PaneID, index: Int)?
        workspace.onTerminalCloseStagedForUndo = { staged = ($0, $1, $2) }
        let tabId = try XCTUnwrap(workspace.surfaceIdFromPanelId(closing))
        let pane = try XCTUnwrap(workspace.paneId(forPanelId: closing))
        XCTAssertTrue(workspace.markTerminalCloseForUndoStagingIfEligible(tabId: tabId, panelId: closing, paneId: pane))
        XCTAssertTrue(workspace.bonsplitController.closeTab(tabId))
        let undo = try XCTUnwrap(staged)
        XCTAssertTrue(workspace.trackedJobs.isEmpty, "a staged close hides the job with its terminal")

        XCTAssertEqual(workspace.attachDetachedSurface(undo.transfer, inPane: undo.pane, atIndex: undo.index, focus: false), closing)
        XCTAssertEqual(workspace.trackedJobs.map(\.name), ["test"])
        workspace.reportTrackedJob(id: job, surfaceId: closing, name: nil, state: .failed)
        XCTAssertEqual(workspace.trackedJobs.first?.state, .failed)
    }

    // MARK: - Ports after the startup burst

    func testMovedTerminalRunningACommandKeepsItsSlowPortRescan() throws {
        let source = Workspace(), destination = Workspace()
        defer { source.teardownAllPanels(); destination.teardownAllPanels() }
        _ = try XCTUnwrap(source.focusedPanelId)
        let moving = try XCTUnwrap(source.newTerminalSurfaceInFocusedPane(focus: false)).id
        let tty = "ttys-inc2287-\(UUID().uuidString.prefix(8))"
        XCTAssertTrue(source.setSidebarTTYName(panelId: moving, ttyName: tty))
        XCTAssertTrue(source.updatePanelShellActivityState(panelId: moving, state: .commandRunning))
        PortScanner.shared.registerTTY(workspaceId: source.id, panelId: moving, ttyName: tty)
        PortScanner.shared.noteCommandState(workspaceId: source.id, panelId: moving, running: true)
        XCTAssertTrue(PortScanner.shared.rescansAfterBurst(workspaceId: source.id, panelId: moving))

        let detached = try XCTUnwrap(source.detachSurface(panelId: moving))
        let pane = try XCTUnwrap(destination.bonsplitController.allPaneIds.first)
        XCTAssertEqual(destination.attachDetachedSurface(detached, inPane: pane, focus: false), moving)
        defer { PortScanner.shared.unregisterPanel(workspaceId: destination.id, panelId: moving) }

        XCTAssertFalse(PortScanner.shared.rescansAfterBurst(workspaceId: source.id, panelId: moving))
        XCTAssertTrue(
            PortScanner.shared.rescansAfterBurst(workspaceId: destination.id, panelId: moving),
            "a dev server that binds after the moved terminal's burst must still be scanned"
        )
        XCTAssertEqual(destination.panelShellActivityStates[moving], .commandRunning)
    }
}
