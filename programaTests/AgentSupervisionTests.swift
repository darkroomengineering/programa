import Combine
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class AgentSupervisionRegistryTests: XCTestCase {
    func testSharedTaskKeepsItsFirstClaimAcrossWorkspaces() throws {
        let registry = AgentSupervisionRegistry(capacity: 1)
        let ownerWorkspace = UUID()
        let owner = UUID()
        let other = UUID()
        let task = try registry.start(
            host: "codex", placement: .runsWithParent, workspaceId: UUID(), dependsOn: []
        )
        XCTAssertNil(task.surfaceId)
        XCTAssertEqual(task.state, .idle)
        XCTAssertThrowsError(try registry.finish(id: task.id, ownerSurfaceId: owner))

        let claim = try registry.claim(id: task.id, workspaceId: ownerWorkspace, surfaceId: owner)
        let claimed = claim.record
        let token = try XCTUnwrap(claim.token)
        XCTAssertNil(claimed.payload()["claim_token"])
        XCTAssertThrowsError(try registry.finish(id: task.id, ownerSurfaceId: owner))
        XCTAssertThrowsError(try registry.finish(id: task.id, ownerSurfaceId: owner, claimToken: UUID()))
        XCTAssertThrowsError(try registry.finish(id: task.id, ownerSurfaceId: other, claimToken: token))
        XCTAssertThrowsError(try registry.update(id: task.id, state: .completed, surfaceId: owner))
        XCTAssertEqual(claimed.workspaceId, ownerWorkspace)
        XCTAssertEqual(claimed.state, .working)
        let retry = try registry.claim(id: task.id, workspaceId: ownerWorkspace, surfaceId: owner)
        XCTAssertEqual(retry.record, claimed)
        XCTAssertNil(retry.token)
        XCTAssertThrowsError(try registry.claim(id: task.id, workspaceId: UUID(), surfaceId: other)) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .claimConflict(task.id, owner: owner))
        }
        XCTAssertThrowsError(try registry.finish(id: task.id, ownerSurfaceId: other))
        XCTAssertTrue(try registry.finishActiveSurface(workspaceId: ownerWorkspace, surfaceId: owner).isEmpty)
        registry.retainWorkspaces([])
        XCTAssertEqual(registry.records(shared: true).map(\.surfaceId), [owner])
        XCTAssertEqual(try registry.finish(id: task.id, ownerSurfaceId: owner, claimToken: token).state, .completed)
        XCTAssertThrowsError(try registry.claim(id: task.id, workspaceId: UUID(), surfaceId: other))
    }

    func testClosingTerminalCancelsClaimsAndWakesDependent() throws {
        let registry = AgentSupervisionRegistry.shared
        let workspace = UUID()
        let panel = TerminalPanel(workspaceId: workspace)
        let first = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [])
        defer { registry.discard(id: first.id) }
        let second = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [])
        defer { registry.discard(id: second.id) }
        let dependent = try registry.start(
            host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [first.id, second.id]
        )
        defer { registry.discard(id: dependent.id) }
        for id in [first.id, second.id] {
            _ = try registry.claim(id: id, workspaceId: workspace, surfaceId: panel.id)
        }
        let signal = DispatchSemaphore(value: 0)
        let token = UUID()
        try registry.watchDependencies(of: dependent.id, token: token, signal: signal)
        defer { registry.cancelDependencyWait(token: token) }
        panel.close()
        XCTAssertEqual(signal.wait(timeout: .now()), .success)
        let outcomes = try registry.dependencies(for: dependent.id)
        XCTAssertEqual(outcomes.map(\.state), [.cancelled, .cancelled])
        XCTAssertTrue(outcomes.allSatisfy { $0.surfaceId == nil })
        XCTAssertEqual(registry.record(id: dependent.id)?.state, .idle)
    }

    func testBoardEvictsOnlyUnreferencedHistory() throws {
        let registry = AgentSupervisionRegistry(capacity: 3)
        let workspace = UUID()
        let surface = UUID()
        func start(_ dependencies: [UUID] = []) throws -> UUID {
            try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: dependencies).id
        }
        func finish(_ id: UUID) throws {
            let claim = try registry.claim(id: id, workspaceId: workspace, surfaceId: surface)
            _ = try registry.finish(id: id, ownerSurfaceId: surface, claimToken: claim.token)
        }
        let first = try start()
        try finish(first)
        let disposable = try start()
        try finish(disposable)
        let active = try start()
        let dependent = try start([first])
        XCTAssertNil(registry.record(id: disposable))
        XCTAssertThrowsError(try start())
        try finish(active)
        _ = try start()
        XCTAssertEqual(registry.records(shared: true).count, 3)
        XCTAssertEqual(try registry.dependencies(for: dependent).map(\.state), [.completed])
    }

    func testTaskDescriptionCannotInjectTerminalRowsOrControls() {
        let task = "日本語 👩‍💻\r\nfake\t\u{1B}[31m\u{7}\u{9B}\u{2028}\u{2029}\u{202E}"
        XCTAssertEqual(AgentTaskFormatter.description(task), #"日本語 👩‍💻\r\nfake\t\u{1B}[31m\u{7}\u{9B}\u{2028}\u{2029}\u{202E}"#)
    }

    func testSharedDependencyWaitSignalsAfterEveryDependencyFinishes() throws {
        let registry = AgentSupervisionRegistry()
        let workspace = UUID()
        let surface = UUID()
        let first = try registry.start(
            host: "codex", placement: .runsWithParent, workspaceId: workspace, dependsOn: []
        )
        let second = try registry.start(
            host: "codex", placement: .runsWithParent, workspaceId: workspace, dependsOn: []
        )
        let dependent = try registry.start(
            host: "codex", placement: .runsWithParent, workspaceId: workspace, dependsOn: [first.id, second.id]
        )
        let a = try registry.claim(id: first.id, workspaceId: workspace, surfaceId: surface)
        let b = try registry.claim(id: second.id, workspaceId: workspace, surfaceId: surface)
        XCTAssertThrowsError(try registry.finish(id: first.id, ownerSurfaceId: surface, claimToken: b.token))

        let signal = DispatchSemaphore(value: 0)
        try registry.watchDependencies(of: dependent.id, token: UUID(), signal: signal)
        XCTAssertEqual(signal.wait(timeout: .now()), .timedOut)
        _ = try registry.finish(id: second.id, state: .failed, ownerSurfaceId: surface, claimToken: b.token)
        XCTAssertEqual(signal.wait(timeout: .now()), .timedOut)
        _ = try registry.finish(id: first.id, ownerSurfaceId: surface, claimToken: a.token)
        XCTAssertEqual(signal.wait(timeout: .now()), .success)
        XCTAssertEqual(try registry.dependencies(for: dependent.id).map(\.state), [.completed, .failed])

        try registry.watchDependencies(of: dependent.id, token: UUID(), signal: signal)
        XCTAssertEqual(signal.wait(timeout: .now()), .success)
    }

    func testClaimIfReadyRejectsUntilEveryPrerequisiteCompletedAndGrantsNothing() throws {
        let registry = AgentSupervisionRegistry()
        let workspace = UUID()
        let owner = UUID()
        let worker = UUID()
        func start(_ dependencies: [UUID] = []) throws -> UUID {
            try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: dependencies).id
        }
        let pending = try start()
        let failing = try start()
        let cancelled = try start()
        let dependent = try start([pending, failing, cancelled])
        let failingClaim = try registry.claim(id: failing, workspaceId: workspace, surfaceId: owner)
        _ = try registry.finish(id: failing, state: .failed, ownerSurfaceId: owner, claimToken: failingClaim.token)
        let cancelledClaim = try registry.claim(id: cancelled, workspaceId: workspace, surfaceId: owner)
        _ = try registry.finish(id: cancelled, state: .cancelled, ownerSurfaceId: owner, claimToken: cancelledClaim.token)

        XCTAssertThrowsError(try registry.claimIfReady(id: dependent, workspaceId: workspace, surfaceId: worker)) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .notReady(dependent, blocking: [
                AgentTaskBlocker(id: pending, reason: .pending),
                AgentTaskBlocker(id: failing, reason: .failed),
                AgentTaskBlocker(id: cancelled, reason: .cancelled),
            ]))
        }
        let untouched = try XCTUnwrap(registry.record(id: dependent))
        XCTAssertEqual(untouched.state, .idle)
        XCTAssertNil(untouched.surfaceId)

        // The plain claim keeps its contract: it does not look at prerequisites.
        let plain = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [failing])
        XCTAssertNotNil(try registry.claim(id: plain.id, workspaceId: workspace, surfaceId: worker).token)
        // The wait keeps its contract: it returns once every prerequisite reached any final state.
        let signal = DispatchSemaphore(value: 0)
        let waitToken = UUID()
        try registry.watchDependencies(of: plain.id, token: waitToken, signal: signal)
        registry.cancelDependencyWait(token: waitToken)
        XCTAssertEqual(signal.wait(timeout: .now()), .success)
    }

    func testClaimIfReadyReportsMissingPrerequisiteAndRejectsNonBoardTasks() throws {
        let registry = AgentSupervisionRegistry()
        let workspace = UUID()
        let surface = UUID()
        let prerequisite = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [])
        let dependent = try registry.start(
            host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [prerequisite.id]
        )
        registry.discard(id: prerequisite.id)
        XCTAssertThrowsError(try registry.claimIfReady(id: dependent.id, workspaceId: workspace, surfaceId: surface)) { error in
            XCTAssertEqual(
                error as? AgentSupervisionRegistryError,
                .notReady(dependent.id, blocking: [AgentTaskBlocker(id: prerequisite.id, reason: .missing)])
            )
        }

        let helper = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace)
        XCTAssertThrowsError(try registry.claimIfReady(id: helper.id, workspaceId: workspace, surfaceId: surface)) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .notShared(helper.id))
        }
        let unknown = UUID()
        XCTAssertThrowsError(try registry.claimIfReady(id: unknown, workspaceId: workspace, surfaceId: surface)) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .missing(unknown))
        }
    }

    func testBoardCannotFormACycleForClaimIfReadyToDeadlockOn() throws {
        let registry = AgentSupervisionRegistry()
        let workspace = UUID()
        let future = UUID()
        // A dependency must already be published, so neither a forward edge nor a
        // self-edge can be created, and edges never change after creation.
        XCTAssertThrowsError(try registry.start(
            host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [future]
        )) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .dependencyMissing(future))
        }
        XCTAssertThrowsError(try registry.start(
            id: future, host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [future]
        )) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .dependencyMissing(future))
        }
        XCTAssertNil(registry.record(id: future))
    }

    func testClaimIfReadyHasExactlyOneWinnerAmongConcurrentClaimants() async throws {
        let registry = AgentSupervisionRegistry()
        let workspace = UUID()
        let owner = UUID()
        let prerequisite = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [])
        let dependent = try registry.start(
            host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [prerequisite.id]
        )
        let claim = try registry.claim(id: prerequisite.id, workspaceId: workspace, surfaceId: owner)
        _ = try registry.finish(id: prerequisite.id, ownerSurfaceId: owner, claimToken: claim.token)

        let claimants = (0..<16).map { _ in UUID() }
        let outcomes = await withTaskGroup(of: (surface: UUID, token: UUID?, error: AgentSupervisionRegistryError?).self) { group in
            for surface in claimants {
                group.addTask { @MainActor in
                    do {
                        let result = try registry.claimIfReady(id: dependent.id, workspaceId: workspace, surfaceId: surface)
                        return (surface, result.token, nil)
                    } catch {
                        return (surface, nil, error as? AgentSupervisionRegistryError)
                    }
                }
            }
            var collected: [(surface: UUID, token: UUID?, error: AgentSupervisionRegistryError?)] = []
            for await outcome in group { collected.append(outcome) }
            return collected
        }
        let winners = outcomes.filter { $0.token != nil }
        XCTAssertEqual(winners.count, 1)
        let winner = try XCTUnwrap(winners.first)
        XCTAssertEqual(registry.record(id: dependent.id)?.surfaceId, winner.surface)
        for loser in outcomes where loser.surface != winner.surface {
            XCTAssertEqual(loser.error, .claimConflict(dependent.id, owner: winner.surface))
        }
        // A same-surface retry returns the task without a second token, as for the plain claim.
        XCTAssertNil(try registry.claimIfReady(id: dependent.id, workspaceId: workspace, surfaceId: winner.surface).token)
    }

    func testClaimIfReadySucceedsOnRetryAndSeesAnOwnerThatDisappeared() throws {
        let registry = AgentSupervisionRegistry()
        let workspace = UUID()
        let owner = UUID()
        let worker = UUID()
        let first = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [])
        let second = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [])
        let dependent = try registry.start(
            host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [first.id, second.id]
        )
        let firstClaim = try registry.claim(id: first.id, workspaceId: workspace, surfaceId: owner)
        _ = try registry.claim(id: second.id, workspaceId: workspace, surfaceId: owner)
        XCTAssertThrowsError(try registry.claimIfReady(id: dependent.id, workspaceId: workspace, surfaceId: worker))

        _ = try registry.finish(id: first.id, ownerSurfaceId: owner, claimToken: firstClaim.token)
        // The owner of the second prerequisite closes its terminal before finishing.
        registry.cancelClaims(surfaceId: owner)
        XCTAssertThrowsError(try registry.claimIfReady(id: dependent.id, workspaceId: workspace, surfaceId: worker)) { error in
            XCTAssertEqual(
                error as? AgentSupervisionRegistryError,
                .notReady(dependent.id, blocking: [AgentTaskBlocker(id: second.id, reason: .cancelled)])
            )
        }

        // A replacement prerequisite that completes lets a retry on a new task succeed.
        let replacement = try registry.start(host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [])
        let retried = try registry.start(
            host: "test", placement: .runsWithParent, workspaceId: workspace, dependsOn: [first.id, replacement.id]
        )
        XCTAssertThrowsError(try registry.claimIfReady(id: retried.id, workspaceId: workspace, surfaceId: worker))
        let replacementClaim = try registry.claim(id: replacement.id, workspaceId: workspace, surfaceId: owner)
        _ = try registry.finish(id: replacement.id, ownerSurfaceId: owner, claimToken: replacementClaim.token)
        let claimed = try registry.claimIfReady(id: retried.id, workspaceId: workspace, surfaceId: worker)
        XCTAssertNotNil(claimed.token)
        XCTAssertEqual(claimed.record.state, .working)
        XCTAssertEqual(claimed.record.surfaceId, worker)
    }

    func testLifecycleKeepsTypedStateAndTimestamps() throws {
        let registry = AgentSupervisionRegistry(capacity: 4)
        let workspaceId = UUID()
        let startedAt = Date(timeIntervalSince1970: 100)
        let updatedAt = Date(timeIntervalSince1970: 110)
        let endedAt = Date(timeIntervalSince1970: 120)

        let started = try registry.start(
            host: "codex",
            task: "Review the API",
            role: "reviewer",
            placement: .nestedWorkspace,
            workspaceId: workspaceId,
            surfaceId: UUID(),
            now: startedAt
        )
        XCTAssertEqual(started.state, .working)
        XCTAssertTrue(started.hasIndependentOutput)

        let updated = try registry.update(id: started.id, state: .blocked, now: updatedAt)
        XCTAssertEqual(updated.state, .blocked)
        XCTAssertEqual(updated.startedAt, startedAt)
        XCTAssertEqual(updated.updatedAt, updatedAt)

        let finished = try registry.finish(id: started.id, state: .completed, now: endedAt)
        XCTAssertEqual(finished.state, .completed)
        XCTAssertEqual(finished.endedAt, endedAt)
    }

    func testFinishRecordsTheReportAndFinalTaskWithoutLosingTheRole() throws {
        let registry = AgentSupervisionRegistry(capacity: 4)
        let started = try registry.start(
            host: "claude",
            task: "planner",
            role: "planner",
            placement: .runsWithParent,
            workspaceId: UUID()
        )
        XCTAssertNil(started.summary)

        let finished = try registry.finish(id: started.id, task: "Plan the sidebar cut", summary: "Found 3 call sites.")
        XCTAssertEqual(finished.task, "Plan the sidebar cut")
        XCTAssertEqual(finished.role, "planner")
        XCTAssertEqual(finished.summary, "Found 3 call sites.")
        XCTAssertEqual(finished.payload()["summary"] as? String, "Found 3 call sites.")
    }

    func testDiscardFinishedHelpersClearsOnlyThatWorkspacesFinishedInProcessHelpers() throws {
        let registry = AgentSupervisionRegistry(capacity: 8)
        let workspaceId = UUID()
        let otherWorkspaceId = UUID()
        func start(_ state: AgentTaskState, in workspace: UUID, placement: AgentTaskPlacement = .runsWithParent) throws -> AgentTaskRecord {
            try registry.start(host: "claude", state: state, placement: placement, workspaceId: workspace)
        }
        let running = try start(.working, in: workspaceId)
        _ = try start(.failed, in: workspaceId)
        _ = try start(.completed, in: workspaceId)
        let spawned = try start(.completed, in: workspaceId, placement: .nestedWorkspace)
        let elsewhere = try start(.completed, in: otherWorkspaceId)
        XCTAssertEqual(registry.finishedHelperCounts, [workspaceId: 2, otherWorkspaceId: 1])

        XCTAssertEqual(registry.discardFinishedHelpers(workspaceId: workspaceId), 2)
        XCTAssertEqual(Set(registry.records().map(\.id)), [running.id, spawned.id, elsewhere.id])
        XCTAssertEqual(registry.finishedHelperCounts, [otherWorkspaceId: 1])
        XCTAssertEqual(registry.discardFinishedHelpers(workspaceId: workspaceId), 0)
    }

    func testRunsWithParentNeverClaimsIndependentOutput() throws {
        let registry = AgentSupervisionRegistry(capacity: 2)
        let record = try registry.start(
            host: "claude",
            placement: .runsWithParent,
            workspaceId: UUID(),
            surfaceId: UUID()
        )

        XCTAssertFalse(record.hasIndependentOutput)
        XCTAssertEqual(record.payload()["output_location"] as? String, "runs_with_parent")
    }

    func testCapacityEvictsFinishedRecordBeforeOlderRunningWork() throws {
        let registry = AgentSupervisionRegistry(capacity: 2)
        let workspaceId = UUID()
        let running = try registry.start(
            host: "codex",
            placement: .runsWithParent,
            workspaceId: workspaceId,
            now: Date(timeIntervalSince1970: 1)
        )
        let finished = try registry.start(
            host: "codex",
            state: .completed,
            placement: .runsWithParent,
            workspaceId: workspaceId,
            now: Date(timeIntervalSince1970: 2)
        )
        let newest = try registry.start(
            host: "codex",
            placement: .runsWithParent,
            workspaceId: workspaceId,
            now: Date(timeIntervalSince1970: 3)
        )

        XCTAssertNotNil(registry.record(id: running.id))
        XCTAssertNil(registry.record(id: finished.id))
        XCTAssertNotNil(registry.record(id: newest.id))
        XCTAssertEqual(registry.records().count, 2)
    }

    func testCapacityNeverEvictsActiveHelpers() throws {
        let registry = AgentSupervisionRegistry(capacity: 1)
        let active = try registry.start(
            host: "codex",
            placement: .runsWithParent,
            workspaceId: UUID()
        )

        XCTAssertThrowsError(try registry.start(
            host: "claude",
            placement: .runsWithParent,
            workspaceId: UUID()
        )) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .capacityReached)
        }
        XCTAssertEqual(registry.record(id: active.id)?.state, .working)
    }

    func testFullRegistryEvictsOldestUnfinishedRecordOfAClosedWorkspace() throws {
        let liveWorkspaceId = UUID()
        let registry = AgentSupervisionRegistry(capacity: 3, isWorkspaceLive: { $0 == liveWorkspaceId })
        let live = try registry.start(
            host: "codex",
            placement: .runsWithParent,
            workspaceId: liveWorkspaceId,
            now: Date(timeIntervalSince1970: 0)
        )
        let dead = try (1...2).map { second in
            try registry.start(
                host: "codex",
                placement: .runsWithParent,
                workspaceId: UUID(),
                now: Date(timeIntervalSince1970: TimeInterval(second))
            )
        }

        let newest = try registry.start(host: "claude", placement: .runsWithParent, workspaceId: liveWorkspaceId)
        _ = try registry.start(host: "claude", placement: .runsWithParent, workspaceId: liveWorkspaceId)

        XCTAssertNil(registry.record(id: dead[0].id))
        XCTAssertNil(registry.record(id: dead[1].id))
        XCTAssertEqual(registry.record(id: live.id)?.state, .working)
        XCTAssertNotNil(registry.record(id: newest.id))
        XCTAssertThrowsError(try registry.start(host: "claude", placement: .runsWithParent, workspaceId: liveWorkspaceId)) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .capacityReached)
        }
    }

    func testSweepPrunesRecordsOfAClosedWorkspace() throws {
        let manager = TabManager()
        guard let kept = manager.selectedWorkspace else {
            return XCTFail("Expected selected workspace")
        }
        let closed = manager.addWorkspace(select: true)
        let registry = AgentSupervisionRegistry.shared
        let keptHelper = try registry.start(host: "codex", placement: .runsWithParent, workspaceId: kept.id)
        let closedHelper = try registry.start(host: "codex", placement: .runsWithParent, workspaceId: closed.id)
        defer { [keptHelper, closedHelper].forEach { registry.discard(id: $0.id) } }

        manager.closeWorkspace(closed)
        manager.sweepStaleAgentPIDsForTesting()

        XCTAssertNil(registry.record(id: closedHelper.id))
        XCTAssertNil(registry.runningHelperCounts[closed.id])
        XCTAssertEqual(registry.record(id: keptHelper.id)?.state, .working)
    }

    func testMovingWorkspaceWithoutSurfaceClearsOldSurface() throws {
        let originalWorkspace = UUID()
        let nextWorkspace = UUID()
        let registry = AgentSupervisionRegistry(capacity: 2)
        let started = try registry.start(
            host: "codex",
            placement: .nestedWorkspace,
            workspaceId: originalWorkspace,
            surfaceId: UUID()
        )

        let moved = try registry.update(id: started.id, workspaceId: nextWorkspace)

        XCTAssertEqual(moved.workspaceId, nextWorkspace)
        XCTAssertNil(moved.surfaceId)
        XCTAssertFalse(moved.hasIndependentOutput)
    }

    func testSessionFinishCancelsOnlyMatchingActiveHelpers() throws {
        let registry = AgentSupervisionRegistry(capacity: 4)
        let workspaceId = UUID()
        let matching = try registry.start(
            host: "claude",
            session: "session-one",
            placement: .runsWithParent,
            workspaceId: workspaceId
        )
        let other = try registry.start(
            host: "claude",
            session: "session-two",
            placement: .runsWithParent,
            workspaceId: workspaceId
        )

        let finished = try registry.finishSession(host: "claude", session: "session-one")

        XCTAssertEqual(finished.map(\.id), [matching.id])
        XCTAssertEqual(registry.record(id: matching.id)?.state, .cancelled)
        XCTAssertEqual(registry.record(id: other.id)?.state, .working)
    }

    func testRunningHelperCountsTrackOnlyUnfinishedInProcessHelpers() throws {
        let registry = AgentSupervisionRegistry(capacity: 8)
        let workspaceId = UUID()
        let otherWorkspaceId = UUID()
        let first = try registry.start(host: "claude", session: "s1", placement: .runsWithParent, workspaceId: workspaceId)
        _ = try registry.start(host: "claude", session: "s1", placement: .runsWithParent, workspaceId: workspaceId)
        _ = try registry.start(host: "codex", placement: .nestedWorkspace, workspaceId: workspaceId)
        _ = try registry.start(host: "claude", session: "s2", placement: .runsWithParent, workspaceId: otherWorkspaceId)
        XCTAssertEqual(registry.runningHelperCounts, [workspaceId: 2, otherWorkspaceId: 1])

        try registry.finish(id: first.id)
        XCTAssertEqual(registry.runningHelperCounts[workspaceId], 1)

        _ = try registry.finishSession(host: "claude", session: "s1")
        XCTAssertNil(registry.runningHelperCounts[workspaceId])
        XCTAssertEqual(registry.runningHelperCounts, [otherWorkspaceId: 1])
    }

    func testCountPublishesOnlyWhenItChanges() throws {
        let registry = AgentSupervisionRegistry(capacity: 4)
        let workspaceId = UUID()
        var publishCount = 0
        let subscription = registry.objectWillChange.sink { publishCount += 1 }
        defer { subscription.cancel() }

        let helper = try registry.start(host: "claude", placement: .runsWithParent, workspaceId: workspaceId)
        XCTAssertEqual(publishCount, 1)
        _ = try registry.update(id: helper.id, state: .blocked)
        _ = try registry.update(id: helper.id, state: .working)
        XCTAssertEqual(publishCount, 1, "state changes that keep the helper running must not re-render the sidebar")
        try registry.finish(id: helper.id)
        XCTAssertEqual(publishCount, 2)
    }

    func testDeadParentPidFinishesItsHelpersAndClearsTheCount() throws {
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
        XCTAssertEqual(errno, ESRCH, "fixture precondition: deadPid must already be gone")

        let parentPanelId = UUID()
        workspace.updatePanelAgentState(
            panelId: parentPanelId,
            state: .idle,
            source: .hooks,
            sessionKey: AgentSessionKey(provider: "claude-code", sessionId: "parent-session", pid: deadPid)
        )
        let registry = AgentSupervisionRegistry.shared
        let helpers = try (0..<2).map { _ in
            try registry.start(
                host: "claude",
                session: "parent-session",
                placement: .runsWithParent,
                workspaceId: workspace.id,
                surfaceId: parentPanelId
            )
        }
        defer { helpers.forEach { registry.discard(id: $0.id) } }
        XCTAssertEqual(registry.runningHelperCounts[workspace.id], 2)

        manager.sweepStaleAgentPIDsForTesting()

        XCTAssertNil(registry.runningHelperCounts[workspace.id])
        XCTAssertEqual(helpers.map { registry.record(id: $0.id)?.state }, [.cancelled, .cancelled])
    }

    func testSurfaceTeardownFinishesSpawnedHelperButNotSharedHelper() throws {
        let registry = AgentSupervisionRegistry(capacity: 4)
        let workspaceId = UUID()
        let surfaceId = UUID()
        let spawned = try registry.start(
            host: "codex",
            placement: .nestedWorkspace,
            workspaceId: workspaceId,
            surfaceId: surfaceId
        )
        let shared = try registry.start(
            host: "claude",
            placement: .runsWithParent,
            workspaceId: workspaceId,
            surfaceId: surfaceId
        )

        let finished = try registry.finishActiveSurface(
            workspaceId: workspaceId,
            surfaceId: surfaceId
        )

        XCTAssertEqual(finished.map(\.id), [spawned.id])
        XCTAssertEqual(registry.record(id: spawned.id)?.state, .completed)
        XCTAssertEqual(registry.record(id: shared.id)?.state, .working)
    }

    func testConcreteHelperCanMoveFromIdleBackToWorking() throws {
        let registry = AgentSupervisionRegistry(capacity: 2)
        let workspaceId = UUID()
        let surfaceId = UUID()
        let helper = try registry.start(
            host: "codex",
            placement: .nestedWorkspace,
            workspaceId: workspaceId,
            surfaceId: surfaceId
        )

        _ = try registry.updateActiveSurface(
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            state: .idle
        )
        XCTAssertEqual(registry.record(id: helper.id)?.state, .idle)
        _ = try registry.updateActiveSurface(
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            state: .working
        )

        XCTAssertEqual(registry.record(id: helper.id)?.state, .working)
    }

    func testAggregateTaskStateUsesOneWorstFirstRule() throws {
        let registry = AgentSupervisionRegistry(capacity: 8)
        let workspace = Workspace()

        func aggregate() -> AgentTaskState? {
            AgentSupervisionMetadata.aggregateTaskState(
                for: workspace,
                records: registry.records(workspaceIds: [workspace.id])
            )
        }

        XCTAssertNil(aggregate())
        let statesInIncreasingPriority: [AgentTaskState] = [
            .completed, .idle, .cancelled, .failed, .working,
        ]
        for state in statesInIncreasingPriority {
            _ = try registry.start(
                host: "codex",
                state: state,
                placement: .runsWithParent,
                workspaceId: workspace.id
            )
            XCTAssertEqual(aggregate(), state)
            XCTAssertEqual(AgentSupervisionMetadata.aggregateState(
                for: workspace,
                records: registry.records(workspaceIds: [workspace.id])
            ), state.rawValue)
        }

        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        workspace.updatePanelAgentState(panelId: panelId, state: .blocked)
        XCTAssertEqual(aggregate(), .blocked)
    }

    /// Verifies `aggregateTaskState` reads agent activity state through the
    /// `ProgramaCore` seam (`docs/plans/core-seam.md`) rather than reading
    /// `Workspace.aggregateAgentState` directly: a fake core reports a state
    /// the real workspace does not have, and that fake's answer -- not the
    /// workspace's real (empty) state -- must be what wins the worst-first
    /// aggregation.
    func testAggregateTaskStateReadsAgentActivityThroughCoreSeam() throws {
        let registry = AgentSupervisionRegistry(capacity: 8)
        let workspace = Workspace()
        // The real workspace has no hook-managed agent state at all.
        XCTAssertNil(workspace.aggregateAgentState)

        let fakeAgentActivity = FakeAgentActivityReporting(stubbedState: .blocked)
        let fakeCore = FakeProgramaCore(agentActivity: fakeAgentActivity)
        let result = AgentSupervisionMetadata.aggregateTaskState(
            for: workspace,
            records: registry.records(workspaceIds: [workspace.id]),
            core: fakeCore
        )

        XCTAssertEqual(result, .blocked)
        XCTAssertEqual(fakeAgentActivity.recordedWorkspaceIds, [workspace.id])
    }
}

/// Records every seam call it receives instead of touching real
/// subprocesses/sockets/AppKit state -- see `docs/plans/core-seam.md`.
private final class FakeProgramaCore: ProgramaCoreProviding {
    let git: ProgramaCore.GitMetadataProbing = FakeGitMetadataProbe()
    let ports: ProgramaCore.PortScanning = FakePortScanning()
    let sessionSnapshots: ProgramaCore.SessionSnapshotting = FakeSessionSnapshotting()
    let agentActivity: ProgramaCore.AgentActivityReporting

    init(agentActivity: ProgramaCore.AgentActivityReporting) {
        self.agentActivity = agentActivity
    }
}

private final class FakeAgentActivityReporting: ProgramaCore.AgentActivityReporting {
    let stubbedState: AgentActivityState?
    private(set) var recordedWorkspaceIds: [UUID] = []

    init(stubbedState: AgentActivityState?) {
        self.stubbedState = stubbedState
    }

    @MainActor
    func aggregateState(for workspace: Workspace) -> AgentActivityState? {
        recordedWorkspaceIds.append(workspace.id)
        return stubbedState
    }
}

private struct FakeGitMetadataProbe: ProgramaCore.GitMetadataProbing {
    func probeInitialWorkspaceGitMetadata(
        directory: String
    ) -> GitMetadataProber.InitialWorkspaceGitMetadataSnapshot {
        GitMetadataProber.InitialWorkspaceGitMetadataSnapshot(
            branch: nil,
            isDirty: false,
            pullRequest: .notFound
        )
    }
}

private struct FakePortScanning: ProgramaCore.PortScanning {
    func registerTTY(workspaceId: UUID, panelId: UUID, ttyName: String) {}
    func unregisterPanel(workspaceId: UUID, panelId: UUID) {}
    func kick(workspaceId: UUID, panelId: UUID) {}
    @MainActor func refreshAgentPorts(workspaceId: UUID, agentPIDs: Set<Int>) {}
}

private struct FakeSessionSnapshotting: ProgramaCore.SessionSnapshotting {
    func loadWithHistoryFallback(data: Data?) -> AppSessionSnapshot? { nil }
    func save(_ snapshot: AppSessionSnapshot) -> Bool { true }
}

@MainActor
final class AgentSupervisionCommandTests: XCTestCase {
    override func tearDown() {
        AgentSupervisionRegistry.shared.removeAll()
        super.tearDown()
    }

    func testSpawnCreatesUnfocusedNestedWorkspaceWithAutomaticTitle() {
        let controller = TerminalController.shared
        let originalManager = controller.tabManager
        let manager = TabManager(initialWorkingDirectory: "/tmp/programa-agent-parent")
        controller.tabManager = manager
        defer { controller.tabManager = originalManager }

        guard let parent = manager.selectedWorkspace else {
            return XCTFail("Expected the initial workspace")
        }
        let selectedBeforeSpawn = manager.selectedTabId
        let result = controller.v2AgentSpawn(params: [
            "parent_workspace_id": parent.id.uuidString,
            "host": "codex",
            "task": "Review ticket 42",
        ])

        guard case .ok(let rawPayload) = result,
              let payload = rawPayload as? [String: Any],
              let workspaceIdRaw = payload["workspace_id"] as? String,
              let workspaceId = UUID(uuidString: workspaceIdRaw),
              let child = manager.tabs.first(where: { $0.id == workspaceId }) else {
            return XCTFail("Expected a spawned child workspace")
        }
        XCTAssertEqual(manager.selectedTabId, selectedBeforeSpawn)
        XCTAssertEqual(child.agentParentWorkspaceId, parent.id)
        XCTAssertEqual(child.currentDirectory, parent.currentDirectory)
        XCTAssertEqual(child.title, "Review ticket 42")
        XCTAssertEqual(child.automaticAgentTitle, "Review ticket 42")
        XCTAssertNil(child.customTitle)
        XCTAssertNil(child.worktreeParentWorkspaceId)

        child.applyProcessTitle("codex shell")
        XCTAssertEqual(child.title, "Review ticket 42")
        child.setCustomTitle("Manual review")
        XCTAssertEqual(child.title, "Manual review")
        child.setCustomTitle(nil)
        XCTAssertEqual(child.title, "Review ticket 42")
    }

    func testSpawnRequiresExplicitWorktreeInputsForIsolation() {
        let controller = TerminalController.shared
        let result = controller.v2AgentSpawn(params: [
            "parent_workspace_id": UUID().uuidString,
            "needs_isolation": true,
        ])

        guard case .err(let code, let message, let data) = result else {
            return XCTFail("Expected isolation validation to fail")
        }
        XCTAssertEqual(code, "invalid_params")
        XCTAssertTrue(message.contains("repository_path and branch"))
        XCTAssertEqual((data as? [String: String])?["use_method"], "worktree.create")

        let originalManager = controller.tabManager
        let manager = TabManager(initialWorkingDirectory: "/tmp/programa-agent-isolation-parent")
        controller.tabManager = manager
        defer { controller.tabManager = originalManager }
        guard let parent = manager.selectedWorkspace else {
            return XCTFail("Expected the initial workspace")
        }
        let explicitResult = controller.v2AgentSpawn(params: [
            "parent_workspace_id": parent.id.uuidString,
            "needs_isolation": true,
            "repository_path": "/tmp/programa-agent-not-a-repository-\(UUID().uuidString)",
            "branch": "helper/review",
        ])
        guard case .err(let explicitCode, _, _) = explicitResult else {
            return XCTFail("Expected invalid repository validation")
        }
        XCTAssertEqual(explicitCode, "not_a_git_repo")
    }

    func testWorkspaceListIncludesHierarchyAndHelperMetadata() throws {
        let controller = TerminalController.shared
        let originalManager = controller.tabManager
        let manager = TabManager(initialWorkingDirectory: "/tmp/programa-agent-metadata")
        controller.tabManager = manager
        defer { controller.tabManager = originalManager }
        guard let workspace = manager.selectedWorkspace else {
            return XCTFail("Expected the initial workspace")
        }
        workspace.agentParentWorkspaceId = UUID()
        _ = try AgentSupervisionRegistry.shared.start(
            host: "codex",
            task: "Check metadata",
            placement: .runsWithParent,
            workspaceId: workspace.id
        )

        let result = controller.v2WorkspaceList(params: [:])
        guard case .ok(let rawPayload) = result,
              let payload = rawPayload as? [String: Any],
              let workspaces = payload["workspaces"] as? [[String: Any]],
              let summary = workspaces.first(where: { $0["id"] as? String == workspace.id.uuidString }) else {
            return XCTFail("Expected workspace metadata")
        }
        XCTAssertEqual(summary["current_directory"] as? String, workspace.currentDirectory)
        XCTAssertEqual(summary["agent_parent_workspace_id"] as? String, workspace.agentParentWorkspaceId?.uuidString)
        XCTAssertEqual(summary["agent_state"] as? String, AgentTaskState.working.rawValue)
        XCTAssertEqual(summary["agent_state_source"] as? String, "helpers")
        XCTAssertEqual(summary["helper_count"] as? Int, 1)
    }
}

@MainActor
final class AgentTaskBoardRestoreTests: XCTestCase {
    private var profile: URL!
    private var boardURL: URL!
    /// The store is off in test hosts unless a test passes an environment without those markers.
    private let enabled: [String: String] = [:]

    override func setUpWithError() throws {
        profile = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-task-board-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        boardURL = try XCTUnwrap(AgentTaskBoardStore.defaultFileURL(
            bundleIdentifier: "com.example.programa.board-tests", appSupportDirectory: profile
        ))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: boardURL.deletingLastPathComponent().path)
        try? FileManager.default.removeItem(at: profile)
    }

    private struct Board {
        let registry: AgentSupervisionRegistry
        let workspace = UUID()
        let owner = UUID()
        var done = UUID(), failed = UUID(), claimed = UUID(), dependent = UUID()
        var claimToken: UUID?
    }

    /// A launch that found no file, then published work: one completed with a report, one
    /// failed, one claimed and running, and one waiting on two of them.
    private func launchWithWork() throws -> Board {
        let registry = AgentSupervisionRegistry()
        XCTAssertEqual(AgentTaskBoardStore.restore(into: registry, fileURL: boardURL, environment: enabled), [])
        var board = Board(registry: registry)
        let workspace = board.workspace
        func publish(_ name: String, _ dependencies: [UUID] = []) throws -> UUID {
            try registry.start(
                host: "codex", task: name, placement: .runsWithParent, workspaceId: workspace, dependsOn: dependencies
            ).id
        }
        board.done = try publish("Prepare fixtures")
        board.failed = try publish("Lint fixtures")
        board.claimed = try publish("Build fixtures")
        board.dependent = try publish("Check fixtures", [board.done, board.claimed])
        let doneClaim = try registry.claim(id: board.done, workspaceId: board.workspace, surfaceId: board.owner)
        _ = try registry.finish(
            id: board.done, summary: "private report", ownerSurfaceId: board.owner, claimToken: doneClaim.token
        )
        let failedClaim = try registry.claim(id: board.failed, workspaceId: board.workspace, surfaceId: board.owner)
        _ = try registry.finish(id: board.failed, state: .failed, ownerSurfaceId: board.owner, claimToken: failedClaim.token)
        board.claimToken = try registry.claim(id: board.claimed, workspaceId: board.workspace, surfaceId: board.owner).token
        return board
    }

    func testCleanShutdownRestoresOutcomesAndEdgesOnceWithoutOwnershipOrSecrets() throws {
        let board = try launchWithWork()
        XCTAssertTrue(AgentTaskBoardStore.save(board.registry, fileURL: boardURL, environment: enabled))
        let written = try String(contentsOf: boardURL, encoding: .utf8)
        XCTAssertFalse(written.contains(try XCTUnwrap(board.claimToken).uuidString))
        XCTAssertFalse(written.contains("private report"))

        let next = AgentSupervisionRegistry()
        let restored = AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: enabled)
        XCTAssertEqual(Set(restored.map(\.id)), [board.done, board.failed, board.claimed, board.dependent])
        XCTAssertEqual(next.record(id: board.done)?.state, .completed)
        XCTAssertNil(next.record(id: board.done)?.summary)
        XCTAssertEqual(next.record(id: board.failed)?.state, .failed)
        XCTAssertEqual(next.record(id: board.dependent)?.dependsOn, [board.done, board.claimed])
        XCTAssertEqual(next.record(id: board.dependent)?.state, .idle)

        let interrupted = try XCTUnwrap(next.record(id: board.claimed))
        XCTAssertEqual(interrupted.state, .idle)
        XCTAssertNil(interrupted.surfaceId)
        XCTAssertEqual(interrupted.interruptedOwner, board.owner)
        XCTAssertEqual(interrupted.payload()["interrupted"] as? Bool, true)
        XCTAssertEqual(next.record(id: board.dependent)?.payload()["interrupted"] as? Bool, false)
        // The previous launch's claim grants nothing now.
        XCTAssertThrowsError(try next.finish(
            id: board.claimed, ownerSurfaceId: board.owner, claimToken: board.claimToken
        )) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .claimConflict(board.claimed, owner: nil))
        }
        XCTAssertThrowsError(try next.claimIfReady(id: board.dependent, workspaceId: board.workspace, surfaceId: UUID())) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .notReady(board.dependent, blocking: [
                AgentTaskBlocker(id: board.claimed, reason: .pending),
            ]))
        }

        XCTAssertEqual(AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: enabled), [])
        guard case .loaded(let again) = AgentTaskBoardStore.read(fileURL: boardURL) else { return XCTFail("Expected the saved board") }
        XCTAssertEqual(next.restoreBoard(again), [])
        XCTAssertEqual(next.records(shared: true).count, 4)
    }

    func testAbruptShutdownRestoresTheLastSavedBoard() throws {
        let board = try launchWithWork()
        XCTAssertTrue(AgentTaskBoardStore.save(board.registry, fileURL: boardURL, environment: enabled))
        // The claimed task finishes, and the app is killed before the next save.
        _ = try board.registry.finish(id: board.claimed, ownerSurfaceId: board.owner, claimToken: board.claimToken)

        let next = AgentSupervisionRegistry()
        AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: enabled)
        XCTAssertEqual(next.record(id: board.claimed)?.state, .idle)
        XCTAssertEqual(next.record(id: board.claimed)?.interruptedOwner, board.owner)
    }

    func testInterruptedTaskWaitsForItsLiveOwnerAndOpensOnceOwnershipExpired() throws {
        let board = try launchWithWork()
        XCTAssertTrue(AgentTaskBoardStore.save(board.registry, fileURL: boardURL, environment: enabled))
        let other = UUID()

        var live: Set<UUID> = [board.owner]
        let next = AgentSupervisionRegistry(isSurfaceLive: { live.contains($0) })
        AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: enabled)
        XCTAssertThrowsError(try next.claim(id: board.claimed, workspaceId: board.workspace, surfaceId: other)) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .claimConflict(board.claimed, owner: board.owner))
        }
        XCTAssertEqual(next.record(id: board.claimed)?.interruptedOwner, board.owner)
        let reclaimed = try next.claim(id: board.claimed, workspaceId: board.workspace, surfaceId: board.owner)
        XCTAssertNotNil(reclaimed.token)
        XCTAssertNotEqual(reclaimed.token, board.claimToken)
        XCTAssertNil(reclaimed.record.interruptedOwner)

        // The previous owner's terminal did not come back: the claim has expired.
        live = []
        let later = AgentSupervisionRegistry(isSurfaceLive: { live.contains($0) })
        AgentTaskBoardStore.restore(into: later, fileURL: boardURL, environment: enabled)
        let reassigned = try later.claim(id: board.claimed, workspaceId: board.workspace, surfaceId: other)
        XCTAssertNotNil(reassigned.token)
        XCTAssertEqual(reassigned.record.surfaceId, other)
        XCTAssertNil(reassigned.record.interruptedOwner)
    }

    func testTasksOfADeletedWorkspaceStayOnTheAppWideBoard() throws {
        let board = try launchWithWork()
        XCTAssertTrue(AgentTaskBoardStore.save(board.registry, fileURL: boardURL, environment: enabled))
        let next = AgentSupervisionRegistry(isWorkspaceLive: { _ in false })
        AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: enabled)
        next.retainWorkspaces([])
        XCTAssertEqual(next.records(shared: true).count, 4)
        let claim = try next.claim(id: board.claimed, workspaceId: UUID(), surfaceId: UUID())
        XCTAssertNotNil(claim.token)
    }

    func testDisabledPersistenceNeitherRestoresNorSaves() throws {
        let disabled = ["PROGRAMA_DISABLE_SESSION_RESTORE": "1"]
        let board = try launchWithWork()
        XCTAssertTrue(AgentTaskBoardStore.save(board.registry, fileURL: boardURL, environment: enabled))
        let saved = try Data(contentsOf: boardURL)

        let next = AgentSupervisionRegistry()
        XCTAssertEqual(AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: disabled), [])
        XCTAssertEqual(next.boardRestore, .pending)
        _ = try next.start(host: "codex", placement: .runsWithParent, workspaceId: UUID(), dependsOn: [])
        XCTAssertFalse(AgentTaskBoardStore.save(next, fileURL: boardURL, environment: disabled))
        // Persistence on, but this launch never read the file: the file is not replaced.
        XCTAssertFalse(AgentTaskBoardStore.save(next, fileURL: boardURL, environment: enabled))
        XCTAssertEqual(try Data(contentsOf: boardURL), saved)
        XCTAssertFalse(AgentTaskBoardStore.isEnabled(environment: ["XCTestConfigurationFilePath": "/tmp/x"]))
    }

    func testMalformedOlderOrDamagedStateRestoresOnlyWhatIsConsistent() throws {
        try FileManager.default.createDirectory(at: boardURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let unreadable = Data("{not json".utf8)
        try unreadable.write(to: boardURL)
        let garbled = AgentSupervisionRegistry()
        XCTAssertEqual(AgentTaskBoardStore.restore(into: garbled, fileURL: boardURL, environment: enabled), [])
        XCTAssertEqual(garbled.boardRestore, .keptUnreadable)
        // A file this launch could not read, such as one from a newer build, is never replaced.
        _ = try garbled.start(host: "codex", placement: .runsWithParent, workspaceId: UUID(), dependsOn: [])
        XCTAssertFalse(AgentTaskBoardStore.save(garbled, fileURL: boardURL, environment: enabled))
        XCTAssertEqual(try Data(contentsOf: boardURL), unreadable)

        let now = Date(timeIntervalSince1970: 1_000)
        func task(_ id: UUID, _ dependsOn: [UUID] = [], state: AgentTaskState = .idle) -> AgentTaskBoardSnapshot.Task {
            AgentTaskBoardSnapshot.Task(
                id: id, workspaceId: UUID(), host: "codex", task: nil, role: nil, state: state,
                placement: .runsWithParent, dependsOn: dependsOn, workspaceReferences: [UUID()],
                startedAt: now, updatedAt: now, endedAt: nil, owner: nil
            )
        }
        var older = AgentTaskBoardSnapshot(tasks: [task(UUID())])
        older.version = 0
        XCTAssertTrue(AgentTaskBoardStore.save(older, fileURL: boardURL))
        XCTAssertEqual(AgentTaskBoardStore.read(fileURL: boardURL), .unreadable)
        let unknownState = try String(contentsOf: boardURL, encoding: .utf8)
            .replacingOccurrences(of: "\"version\":0", with: "\"version\":1")
            .replacingOccurrences(of: "\"idle\"", with: "\"paused\"")
        try Data(unknownState.utf8).write(to: boardURL)
        XCTAssertEqual(AgentTaskBoardStore.read(fileURL: boardURL), .unreadable)
        // Without workspace references a task's privacy cannot be checked, so the file is not restored.
        var unreferenced = task(UUID())
        unreferenced.workspaceReferences = []
        XCTAssertTrue(AgentTaskBoardStore.save(AgentTaskBoardSnapshot(tasks: [unreferenced]), fileURL: boardURL))
        XCTAssertEqual(AgentTaskBoardStore.read(fileURL: boardURL), .unreadable)
        let omitted = try String(contentsOf: boardURL, encoding: .utf8)
            .replacingOccurrences(of: ",\"workspaceReferences\":[]", with: "")
        XCTAssertFalse(omitted.contains("workspaceReferences"))
        try Data(omitted.utf8).write(to: boardURL)
        XCTAssertEqual(AgentTaskBoardStore.read(fileURL: boardURL), .unreadable)
        XCTAssertEqual(AgentTaskBoardStore.read(fileURL: profile.appendingPathComponent("absent.json")), .missing)
        // A path that cannot be examined is not proof that no board was saved.
        let locked = profile.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: locked.appendingPathComponent("board.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        XCTAssertEqual(AgentTaskBoardStore.read(fileURL: locked.appendingPathComponent("board.json")), .unreadable)

        let (a, b, selfLoop, orphan, base, dependent) = (UUID(), UUID(), UUID(), UUID(), UUID(), UUID())
        let damaged = AgentTaskBoardSnapshot(tasks: [
            task(a, [b]), task(b, [a]), task(selfLoop, [selfLoop]), task(orphan, [UUID()]),
            task(dependent, [base]), task(base, state: .completed), task(base, state: .failed),
        ])
        let registry = AgentSupervisionRegistry(capacity: 3)
        XCTAssertEqual(Set(registry.restoreBoard(damaged).map(\.id)), [orphan, base, dependent])
        XCTAssertEqual(registry.record(id: base)?.state, .completed)
        XCTAssertEqual(try registry.dependencies(for: dependent).map(\.id), [base])
        // A prerequisite that had already left the board stays reported, as before the restart.
        let missing = try XCTUnwrap(registry.record(id: orphan)?.dependsOn?.first)
        XCTAssertThrowsError(try registry.claimIfReady(id: orphan, workspaceId: UUID(), surfaceId: UUID())) { error in
            XCTAssertEqual(
                error as? AgentSupervisionRegistryError,
                .notReady(orphan, blocking: [AgentTaskBlocker(id: missing, reason: .missing)])
            )
        }
    }

    func testFailedSaveReportsFalseAndKeepsTheLastGoodFile() throws {
        let board = try launchWithWork()
        XCTAssertTrue(AgentTaskBoardStore.save(board.registry, fileURL: boardURL, environment: enabled))
        let saved = try Data(contentsOf: boardURL)
        _ = try board.registry.finish(id: board.claimed, ownerSurfaceId: board.owner, claimToken: board.claimToken)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: boardURL.deletingLastPathComponent().path
        )
        XCTAssertFalse(AgentTaskBoardStore.save(board.registry, fileURL: boardURL, environment: enabled))
        XCTAssertEqual(try Data(contentsOf: boardURL), saved)
        XCTAssertEqual(board.registry.record(id: board.claimed)?.state, .completed)

        let blocker = profile.appendingPathComponent("not-a-directory")
        try Data().write(to: blocker)
        XCTAssertFalse(AgentTaskBoardStore.save(board.registry.boardSnapshot(), fileURL: blocker.appendingPathComponent("board.json")))
    }

    private func complete(_ id: UUID, in registry: AgentSupervisionRegistry, workspace: UUID) throws {
        let owner = UUID()
        let claim = try registry.claim(id: id, workspaceId: workspace, surfaceId: owner)
        _ = try registry.finish(id: id, ownerSurfaceId: owner, claimToken: claim.token)
    }

    private func boardText() throws -> String {
        try String(contentsOf: boardURL, encoding: .utf8)
    }

    func testPrivateWorkspaceTasksNeverReachDiskAndTheirDependentsStayBlocked() throws {
        let open = UUID(), hidden = UUID()
        let registry = AgentSupervisionRegistry(isReferencePrivate: { $0 == hidden })
        AgentTaskBoardStore.restore(into: registry, fileURL: boardURL, environment: enabled)
        let prep = try registry.start(host: "codex", task: "Prepare fixtures", placement: .runsWithParent, workspaceId: open, dependsOn: []).id
        let secret = try registry.start(
            host: "hidden-host", task: "hidden plan text", role: "hidden-role",
            placement: .runsWithParent, workspaceId: hidden, dependsOn: []
        ).id
        let followUp = try registry.start(
            host: "codex", task: "hidden follow-up", placement: .runsWithParent, workspaceId: hidden, dependsOn: [prep]
        ).id
        let check = try registry.start(
            host: "codex", task: "Check fixtures", placement: .runsWithParent, workspaceId: open, dependsOn: [prep, secret]
        ).id
        try complete(prep, in: registry, workspace: open)
        try complete(secret, in: registry, workspace: hidden)
        // Live, the public task is ready: both prerequisites completed.
        XCTAssertEqual(try registry.blockers(of: check), [])

        XCTAssertTrue(AgentTaskBoardStore.save(registry, fileURL: boardURL, environment: enabled))
        let written = try boardText()
        for text in ["hidden", hidden.uuidString, followUp.uuidString] {
            XCTAssertFalse(written.contains(text), "\(text) reached the board file")
        }
        guard case .loaded(let saved) = AgentTaskBoardStore.read(fileURL: boardURL) else { return XCTFail("Expected the saved board") }
        XCTAssertEqual(Set(saved.tasks.map(\.id)), [prep, check])

        let next = AgentSupervisionRegistry()
        AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: enabled)
        XCTAssertNil(next.record(id: secret))
        XCTAssertNil(next.record(id: followUp))
        XCTAssertEqual(next.record(id: check)?.dependsOn, [prep, secret])
        XCTAssertThrowsError(try next.claimIfReady(id: check, workspaceId: open, surfaceId: UUID())) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .notReady(check, blocking: [
                AgentTaskBlocker(id: secret, reason: .missing),
            ]))
        }
    }

    func testTasksLeaveDiskWhenAnyWorkspaceTheyBelongedToTurnsPrivate() throws {
        var privateNow: Set<UUID> = []
        let marked = UUID(), closing = UUID(), source = UUID(), open = UUID()
        let registry = AgentSupervisionRegistry(isReferencePrivate: { privateNow.contains($0) })
        AgentTaskBoardStore.restore(into: registry, fileURL: boardURL, environment: enabled)
        func publish(_ name: String, in workspace: UUID) throws -> UUID {
            try registry.start(host: "codex", task: name, placement: .runsWithParent, workspaceId: workspace, dependsOn: []).id
        }
        let early = try publish("hidden before marking", in: marked)
        let kept = try publish("Prepare fixtures", in: open)
        let closed = try publish("hidden then closed", in: closing)
        let moved = try publish("hidden then claimed away", in: source)
        // Claimed from a terminal of another workspace before its own workspace turns private.
        _ = try registry.claim(id: moved, workspaceId: open, surfaceId: UUID())
        XCTAssertTrue(AgentTaskBoardStore.save(registry, fileURL: boardURL, environment: enabled))
        XCTAssertTrue(try boardText().contains("hidden then claimed away"))

        // The privacy list keeps a reference after its workspace closes.
        privateNow = [marked, closing, source]
        let later = try publish("hidden published later", in: marked)
        XCTAssertTrue(AgentTaskBoardStore.purgePrivate(
            registry, fileURL: boardURL, environment: enabled, isReferencePrivate: { privateNow.contains($0) }
        ))

        XCTAssertFalse(try boardText().contains("hidden"))
        guard case .loaded(let saved) = AgentTaskBoardStore.read(fileURL: boardURL) else { return XCTFail("Expected the saved board") }
        XCTAssertEqual(saved.tasks.map(\.id), [kept])
        XCTAssertTrue(Set([early, closed, moved, later]).isDisjoint(with: saved.tasks.map(\.id)))
    }

    func testAWorkspaceMadePrivateAfterARestartKeepsItsRestoredTasksOffDisk() throws {
        // Restored workspaces get new ids; the reference stays.
        let reference = UUID(), firstId = UUID(), secondId = UUID(), open = UUID()
        var privateNow: Set<UUID> = []
        let before = AgentSupervisionRegistry(
            workspaceReference: { $0 == firstId ? reference : nil },
            isReferencePrivate: { privateNow.contains($0) }
        )
        AgentTaskBoardStore.restore(into: before, fileURL: boardURL, environment: enabled)
        let secret = try before.start(host: "codex", task: "hidden plan text", placement: .runsWithParent, workspaceId: firstId, dependsOn: []).id
        try complete(secret, in: before, workspace: firstId)
        let check = try before.start(
            host: "codex", task: "Check fixtures", placement: .runsWithParent, workspaceId: open, dependsOn: [secret]
        ).id
        XCTAssertTrue(AgentTaskBoardStore.save(before, fileURL: boardURL, environment: enabled))

        let next = AgentSupervisionRegistry(
            workspaceReference: { $0 == secondId ? reference : nil },
            isReferencePrivate: { privateNow.contains($0) }
        )
        XCTAssertEqual(Set(AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: enabled).map(\.id)), [secret, check])
        privateNow = [reference]
        XCTAssertTrue(AgentTaskBoardStore.purgePrivate(
            next, fileURL: boardURL, environment: enabled, isReferencePrivate: { privateNow.contains($0) }
        ))
        XCTAssertFalse(try boardText().contains("hidden"))

        // A file written before the workspace turned private restores without its tasks.
        privateNow = []
        let stale = try XCTUnwrap(before.boardSnapshot().tasks.first { $0.id == secret })
        XCTAssertTrue(AgentTaskBoardStore.save(AgentTaskBoardSnapshot(tasks: [stale] + before.boardSnapshot().tasks.filter { $0.id == check }), fileURL: boardURL))
        privateNow = [reference]
        let third = AgentSupervisionRegistry(isReferencePrivate: { privateNow.contains($0) })
        XCTAssertEqual(AgentTaskBoardStore.restore(into: third, fileURL: boardURL, environment: enabled).map(\.id), [check])
        XCTAssertThrowsError(try third.claimIfReady(id: check, workspaceId: open, surfaceId: UUID())) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .notReady(check, blocking: [
                AgentTaskBlocker(id: secret, reason: .missing),
            ]))
        }
        XCTAssertTrue(AgentTaskBoardStore.save(third, fileURL: boardURL, environment: enabled))
        XCTAssertFalse(try boardText().contains("hidden"))
    }

    func testARestoredMissingPrerequisiteCannotBeRepublished() throws {
        let workspace = UUID(), hidden = UUID()
        let writer = AgentSupervisionRegistry()
        AgentTaskBoardStore.restore(into: writer, fileURL: boardURL, environment: enabled)
        let prerequisite = try writer.start(host: "codex", task: "private step", placement: .runsWithParent, workspaceId: hidden, dependsOn: [])
        let dependent = try writer.start(host: "codex", task: "public step", placement: .runsWithParent, workspaceId: workspace, dependsOn: [prerequisite.id])
        XCTAssertTrue(AgentTaskBoardStore.save(writer, fileURL: boardURL, environment: enabled))

        let reader = AgentSupervisionRegistry(isReferencePrivate: { $0 == hidden })
        AgentTaskBoardStore.restore(into: reader, fileURL: boardURL, environment: enabled)
        XCTAssertNil(reader.record(id: prerequisite.id))
        // Reusing the dropped id would close a cycle or make the dependent ready through a stand-in.
        XCTAssertThrowsError(try reader.start(
            id: prerequisite.id, host: "codex", placement: .runsWithParent, workspaceId: workspace, dependsOn: [dependent.id]
        )) { XCTAssertEqual($0 as? AgentSupervisionRegistryError, .duplicate(prerequisite.id)) }
        XCTAssertThrowsError(try reader.start(
            id: prerequisite.id, host: "codex", placement: .runsWithParent, workspaceId: workspace, dependsOn: []
        ))
    }

    func testAFailedPurgeOfARegularBoardFileNeverRestoresTheNewlyPrivateTasks() throws {
        var privateNow: Set<UUID> = []
        let open = UUID(), hidden = UUID()
        let registry = AgentSupervisionRegistry(isReferencePrivate: { privateNow.contains($0) })
        AgentTaskBoardStore.restore(into: registry, fileURL: boardURL, environment: enabled)
        let secret = try registry.start(host: "codex", task: "hidden plan text", placement: .runsWithParent, workspaceId: hidden, dependsOn: [])
        let visible = try registry.start(host: "codex", task: "Draft notes", placement: .runsWithParent, workspaceId: open, dependsOn: [secret.id])
        XCTAssertTrue(AgentTaskBoardStore.save(registry, fileURL: boardURL, environment: enabled))
        // A read-only folder: the rewrite cannot create its temporary file and the file cannot be
        // unlinked, so both cleanup steps fail every time. tearDown makes it writable again.
        let folder = boardURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)

        privateNow = [hidden]
        XCTAssertFalse(AgentTaskBoardStore.purgePrivate(
            registry, fileURL: boardURL, environment: enabled, isReferencePrivate: { privateNow.contains($0) }
        ))
        // The stale file is still there, still a regular file, and still names the task.
        let attributes = try FileManager.default.attributesOfItem(atPath: boardURL.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular)
        XCTAssertTrue(try boardText().contains("hidden plan text"))

        // The next launch reads that file and still keeps the private task out of the board.
        let next = AgentSupervisionRegistry(isReferencePrivate: { privateNow.contains($0) })
        let restored = AgentTaskBoardStore.restore(into: next, fileURL: boardURL, environment: enabled)
        XCTAssertEqual(restored.map(\.id), [visible.id])
        XCTAssertNil(next.record(id: secret.id))
        XCTAssertFalse(next.records(shared: true).contains { $0.task?.contains("hidden") == true })
        // Its dependent is not newly eligible: the prerequisite reads as missing.
        XCTAssertThrowsError(try next.claimIfReady(id: visible.id, workspaceId: open, surfaceId: UUID())) { error in
            XCTAssertEqual(error as? AgentSupervisionRegistryError, .notReady(visible.id, blocking: [
                AgentTaskBlocker(id: secret.id, reason: .missing),
            ]))
        }
    }

    func testAPurgeThroughALinkedBoardPathLeavesTheLinkTargetUnchanged() throws {
        var privateNow: Set<UUID> = []
        let hidden = UUID()
        let registry = AgentSupervisionRegistry(isReferencePrivate: { privateNow.contains($0) })
        AgentTaskBoardStore.restore(into: registry, fileURL: boardURL, environment: enabled)
        _ = try registry.start(host: "codex", task: "hidden plan text", placement: .runsWithParent, workspaceId: hidden, dependsOn: [])
        XCTAssertTrue(AgentTaskBoardStore.save(registry, fileURL: boardURL, environment: enabled))
        // The board path is a link to a file the board does not own.
        let target = profile.appendingPathComponent("linked-target.json")
        let targetBytes = Data("unrelated content".utf8)
        try targetBytes.write(to: target)
        try FileManager.default.removeItem(at: boardURL)
        try FileManager.default.createSymbolicLink(at: boardURL, withDestinationURL: target)

        privateNow = [hidden]
        XCTAssertTrue(AgentTaskBoardStore.purgePrivate(
            registry, fileURL: boardURL, environment: enabled, isReferencePrivate: { privateNow.contains($0) }
        ))
        XCTAssertEqual(try Data(contentsOf: target), targetBytes)
        // The rewrite replaced the link itself with a board file that has no private task.
        let attributes = try FileManager.default.attributesOfItem(atPath: boardURL.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular)
        XCTAssertFalse(try boardText().contains("hidden"))
    }

    func testAPurgeNeverDeletesAFolderAtTheBoardPath() throws {
        var privateNow: Set<UUID> = []
        let hidden = UUID()
        let registry = AgentSupervisionRegistry(isReferencePrivate: { privateNow.contains($0) })
        AgentTaskBoardStore.restore(into: registry, fileURL: boardURL, environment: enabled)
        _ = try registry.start(host: "codex", task: "hidden plan text", placement: .runsWithParent, workspaceId: hidden, dependsOn: [])
        // A path the write cannot replace: a folder holding unrelated content.
        try FileManager.default.createDirectory(at: boardURL, withIntermediateDirectories: true)
        try Data("hidden plan text".utf8).write(to: boardURL.appendingPathComponent("old"))

        privateNow = [hidden]
        // The folder is not the board file: the purge reports failure and deletes nothing in it.
        XCTAssertFalse(AgentTaskBoardStore.purgePrivate(
            registry, fileURL: boardURL, environment: enabled, isReferencePrivate: { privateNow.contains($0) }
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: boardURL.appendingPathComponent("old").path))
    }

    func testClaimingASavedTaskIntoAPrivateWorkspaceTakesItOffDiskAtOnce() throws {
        let open = UUID(), hidden = UUID()
        let isPrivate: (UUID) -> Bool = { $0 == hidden }
        let registry = AgentSupervisionRegistry(isReferencePrivate: isPrivate, onTaskTurnedPrivate: { [boardURL, enabled] in
            AgentTaskBoardStore.purgePrivate($0, fileURL: boardURL, environment: enabled, isReferencePrivate: isPrivate)
        })
        AgentTaskBoardStore.restore(into: registry, fileURL: boardURL, environment: enabled)
        let task = try registry.start(host: "codex", task: "Draft notes", placement: .runsWithParent, workspaceId: open, dependsOn: []).id
        XCTAssertTrue(AgentTaskBoardStore.save(registry, fileURL: boardURL, environment: enabled))
        XCTAssertTrue(try boardText().contains("Draft notes"))

        _ = try registry.claim(id: task, workspaceId: hidden, surfaceId: UUID())
        guard case .loaded(let saved) = AgentTaskBoardStore.read(fileURL: boardURL) else { return XCTFail("Expected the saved board") }
        XCTAssertTrue(saved.tasks.isEmpty)
    }

    func testALaunchThatDidNotReadTheFileStillFiltersItWhenAWorkspaceTurnsPrivate() throws {
        let open = UUID(), hidden = UUID()
        let writer = AgentSupervisionRegistry()
        AgentTaskBoardStore.restore(into: writer, fileURL: boardURL, environment: enabled)
        let kept = try writer.start(host: "codex", task: "Prepare fixtures", placement: .runsWithParent, workspaceId: open, dependsOn: []).id
        _ = try writer.start(host: "codex", task: "hidden plan text", placement: .runsWithParent, workspaceId: hidden, dependsOn: [])
        XCTAssertTrue(AgentTaskBoardStore.save(writer, fileURL: boardURL, environment: enabled))

        // Restore never ran in this launch, as when a path opens before session restore.
        let unread = AgentSupervisionRegistry(isReferencePrivate: { $0 == hidden })
        XCTAssertEqual(unread.boardRestore, .pending)
        XCTAssertTrue(AgentTaskBoardStore.purgePrivate(
            unread, fileURL: boardURL, environment: enabled, isReferencePrivate: { $0 == hidden }
        ))
        XCTAssertFalse(try boardText().contains("hidden"))
        guard case .loaded(let saved) = AgentTaskBoardStore.read(fileURL: boardURL) else { return XCTFail("Expected the saved board") }
        XCTAssertEqual(saved.tasks.map(\.id), [kept])

        // A saved task this launch republished and claimed into a private workspace leaves too.
        let republished = try unread.start(
            id: kept, host: "codex", task: "Prepare fixtures", placement: .runsWithParent, workspaceId: open, dependsOn: []
        ).id
        _ = try unread.claim(id: republished, workspaceId: hidden, surfaceId: UUID())
        XCTAssertTrue(AgentTaskBoardStore.purgePrivate(
            unread, fileURL: boardURL, environment: enabled, isReferencePrivate: { $0 == hidden }
        ))
        XCTAssertFalse(try boardText().contains(kept.uuidString))

        // A file it cannot read may hold the workspace's tasks: it is removed.
        try Data("{hidden plan text".utf8).write(to: boardURL)
        XCTAssertTrue(AgentTaskBoardStore.purgePrivate(
            unread, fileURL: boardURL, environment: enabled, isReferencePrivate: { $0 == hidden }
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: boardURL.path))
    }

    func testEachBuildInATemporaryProfileKeepsItsOwnBoardFile() throws {
        let other = try XCTUnwrap(AgentTaskBoardStore.defaultFileURL(
            bundleIdentifier: "com.example.programa.other", appSupportDirectory: profile
        ))
        XCTAssertNotEqual(other, boardURL)
        XCTAssertEqual(boardURL.deletingLastPathComponent(), profile.appendingPathComponent("programa", isDirectory: true))
        XCTAssertTrue(boardURL.lastPathComponent.hasPrefix("task-board-"))

        let board = try launchWithWork()
        XCTAssertTrue(AgentTaskBoardStore.save(board.registry, fileURL: boardURL, environment: enabled))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        let next = AgentSupervisionRegistry()
        XCTAssertEqual(AgentTaskBoardStore.restore(into: next, fileURL: other, environment: enabled), [])
        XCTAssertTrue(next.records(shared: true).isEmpty)
    }
}
