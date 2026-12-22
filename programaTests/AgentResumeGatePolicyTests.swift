import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The decision behind holding agent resumes at launch until the session restore settles. Times
/// are seconds on one fake timeline; the first resume is held at 1.
final class AgentResumeGatePolicyTests: XCTestCase {
    private func inputs(
        restoreCompletedAt: TimeInterval? = nil,
        restoredSurfacesPending: Bool = false,
        lastStallAt: TimeInterval? = nil
    ) -> AgentResumeGateInputs {
        var inputs = AgentResumeGateInputs(heldAt: 1)
        inputs.restoreCompletedAt = restoreCompletedAt
        inputs.restoredSurfacesPending = restoredSurfacesPending
        inputs.lastStallAt = lastStallAt
        return inputs
    }

    private func decision(_ inputs: AgentResumeGateInputs, at now: TimeInterval) -> AgentResumeGateDecision {
        AgentResumeGatePolicy.decision(for: inputs, now: now)
    }

    func testWaitsUntilTheRestoreCompletesEvenWhenTheMainThreadIsQuiet() {
        XCTAssertEqual(decision(inputs(), at: 6), .wait)
    }

    func testWaitsWhileRestoredTerminalsAreStillQueued() {
        XCTAssertEqual(decision(inputs(restoreCompletedAt: 3, restoredSurfacesPending: true), at: 6), .wait)
    }

    func testOpensAfterAQuietPeriodFollowingTheRestore() {
        let settled = inputs(restoreCompletedAt: 3)
        XCTAssertEqual(decision(settled, at: 3 + AgentResumeGatePolicy.quietPeriod - 0.01), .wait)
        XCTAssertEqual(decision(settled, at: 3 + AgentResumeGatePolicy.quietPeriod), .open(.restoreSettled))
    }

    func testAStallAfterTheRestoreRestartsTheQuietPeriod() {
        let stalled = inputs(restoreCompletedAt: 3, lastStallAt: 4)
        XCTAssertEqual(decision(stalled, at: 4 + AgentResumeGatePolicy.quietPeriod - 0.01), .wait)
        XCTAssertEqual(decision(stalled, at: 4 + AgentResumeGatePolicy.quietPeriod), .open(.restoreSettled))
    }

    func testAStallBeforeTheRestoreCompletesDoesNotDelayTheOpening() {
        let earlyStall = inputs(restoreCompletedAt: 3, lastStallAt: 2)
        XCTAssertEqual(decision(earlyStall, at: 3 + AgentResumeGatePolicy.quietPeriod), .open(.restoreSettled))
    }

    func testOpensAtTheMaximumWaitWhateverTheRestoreState() {
        let busy = inputs(restoredSurfacesPending: true, lastStallAt: 10.9)
        XCTAssertEqual(decision(busy, at: 1 + AgentResumeGatePolicy.maximumWait - 0.01), .wait)
        XCTAssertEqual(decision(busy, at: 1 + AgentResumeGatePolicy.maximumWait), .open(.maximumWait))
    }

    func testAnOnTimeHeartbeatRecordsNoStall() {
        let beat = AgentResumeGatePolicy.heartbeatInterval + AgentResumeGatePolicy.stallTolerance / 2
        let next = AgentResumeGatePolicy.recordingBeat(inputs(restoreCompletedAt: 3), previousBeat: 5, now: 5 + beat)
        XCTAssertNil(next.lastStallAt)
    }

    func testALateHeartbeatRecordsAStallAtItsArrival() {
        let late = 5 + AgentResumeGatePolicy.heartbeatInterval + AgentResumeGatePolicy.stallTolerance + 0.01
        let next = AgentResumeGatePolicy.recordingBeat(inputs(restoreCompletedAt: 3), previousBeat: 5, now: late)
        XCTAssertEqual(next.lastStallAt, late)
    }
}
