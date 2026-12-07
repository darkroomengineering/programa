import Foundation
import XCTest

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
}
