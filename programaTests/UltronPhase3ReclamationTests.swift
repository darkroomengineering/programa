import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#else
@testable import Programa
#endif

final class UltronPhase3ReclamationTests: XCTestCase {
    private let baseNow = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeCandidate(
        panelId: UUID = UUID(),
        workspaceId: UUID = UUID(),
        pid: pid_t = 4242,
        provider: String = "claude-code",
        isVisible: Bool = false,
        isFocused: Bool = false,
        isIdle: Bool = true,
        idleSecondsAgo: TimeInterval? = 20 * 60,
        canResume: Bool = true,
        hasActiveHelpers: Bool = false,
        hasPendingDecision: Bool = false
    ) -> AgentReclamationCandidate {
        AgentReclamationCandidate(
            panelId: panelId,
            workspaceId: workspaceId,
            pid: pid,
            provider: provider,
            isVisible: isVisible,
            isFocused: isFocused,
            isIdle: isIdle,
            idleSince: idleSecondsAgo.map { baseNow.addingTimeInterval(-$0) },
            canResume: canResume,
            hasActiveHelpers: hasActiveHelpers,
            hasPendingDecision: hasPendingDecision
        )
    }

    func testDisabledPolicySelectsNothing() {
        let policy = AgentReclamationPolicy(enabled: false)
        let candidate = makeCandidate(idleSecondsAgo: 60 * 60)

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: [candidate],
            now: baseNow,
            pressure: .critical,
            policy: policy
        )

        XCTAssertTrue(selected.isEmpty)
    }

    func testNonIdleWorkingOrBlockedExcluded() {
        let nonIdle = makeCandidate(isIdle: false, idleSecondsAgo: 60 * 60)
        let missingTimestamp = makeCandidate(isIdle: true, idleSecondsAgo: nil)

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: [nonIdle, missingTimestamp],
            now: baseNow,
            pressure: .critical,
            policy: .default
        )

        XCTAssertTrue(selected.isEmpty)
    }

    func testFocusedPanelNeverReclaimedEvenUnderCriticalPressure() {
        let focusedHidden = makeCandidate(isVisible: false, isFocused: true, idleSecondsAgo: 60 * 60)
        let focusedVisible = makeCandidate(isVisible: true, isFocused: true, idleSecondsAgo: 60 * 60)

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: [focusedHidden, focusedVisible],
            now: baseNow,
            pressure: .critical,
            policy: .default
        )

        XCTAssertTrue(selected.isEmpty)
    }

    func testVisibleUnfocusedExcludedUnderNormalAndWarning() {
        let visibleUnfocused = makeCandidate(isVisible: true, isFocused: false, idleSecondsAgo: 60 * 60)

        let normalSelected = AgentReclamationPlanner.selectReclaimable(
            candidates: [visibleUnfocused],
            now: baseNow,
            pressure: .normal,
            policy: .default
        )
        let warningSelected = AgentReclamationPlanner.selectReclaimable(
            candidates: [visibleUnfocused],
            now: baseNow,
            pressure: .warning,
            policy: .default
        )

        XCTAssertTrue(normalSelected.isEmpty)
        XCTAssertTrue(warningSelected.isEmpty)
    }

    func testVisibleUnfocusedAllowedUnderCriticalPressurePastGrace() {
        let policy = AgentReclamationPolicy(criticalGraceSeconds: 30)
        let tooFresh = makeCandidate(isVisible: true, isFocused: false, idleSecondsAgo: 29)
        let eligible = makeCandidate(isVisible: true, isFocused: false, idleSecondsAgo: 30)

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: [tooFresh, eligible],
            now: baseNow,
            pressure: .critical,
            policy: policy
        )

        XCTAssertEqual(selected.map(\.panelId), [eligible.panelId])
    }

    func testActiveHelpersExcluded() {
        let withHelpers = makeCandidate(idleSecondsAgo: 60 * 60, hasActiveHelpers: true)

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: [withHelpers],
            now: baseNow,
            pressure: .critical,
            policy: .default
        )

        XCTAssertTrue(selected.isEmpty)
    }

    func testPendingDecisionExcluded() {
        let pendingPrompt = makeCandidate(idleSecondsAgo: 60 * 60, hasPendingDecision: true)

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: [pendingPrompt],
            now: baseNow,
            pressure: .critical,
            policy: .default
        )

        XCTAssertTrue(selected.isEmpty)
    }

    func testNonResumableAndInvalidPIDExcluded() {
        let nonResumable = makeCandidate(idleSecondsAgo: 60 * 60, canResume: false)
        let zeroPid = makeCandidate(pid: 0, idleSecondsAgo: 60 * 60)
        let negativePid = makeCandidate(pid: -1, idleSecondsAgo: 60 * 60)

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: [nonResumable, zeroPid, negativePid],
            now: baseNow,
            pressure: .critical,
            policy: .default
        )

        XCTAssertTrue(selected.isEmpty)
    }

    func testGracePeriodBoundariesAcrossPressures() {
        let policy = AgentReclamationPolicy(
            idleGraceSeconds: 900,
            warningGraceSeconds: 120,
            criticalGraceSeconds: 30
        )

        let at899 = makeCandidate(idleSecondsAgo: 899)
        let at900 = makeCandidate(idleSecondsAgo: 900)
        XCTAssertEqual(
            AgentReclamationPlanner.selectReclaimable(
                candidates: [at899, at900],
                now: baseNow,
                pressure: .normal,
                policy: policy
            ).map(\.panelId),
            [at900.panelId]
        )

        let at119 = makeCandidate(idleSecondsAgo: 119)
        let at120 = makeCandidate(idleSecondsAgo: 120)
        XCTAssertEqual(
            AgentReclamationPlanner.selectReclaimable(
                candidates: [at119, at120],
                now: baseNow,
                pressure: .warning,
                policy: policy
            ).map(\.panelId),
            [at120.panelId]
        )

        let at29 = makeCandidate(idleSecondsAgo: 29)
        let at30 = makeCandidate(idleSecondsAgo: 30)
        XCTAssertEqual(
            AgentReclamationPlanner.selectReclaimable(
                candidates: [at29, at30],
                now: baseNow,
                pressure: .critical,
                policy: policy
            ).map(\.panelId),
            [at30.panelId]
        )
    }

    func testOrdersOldestIdleFirstAndCapsAtMaxReclaimsPerSweep() {
        let policy = AgentReclamationPolicy(idleGraceSeconds: 900, maxReclaimsPerSweep: 2)
        let newestEligible = makeCandidate(idleSecondsAgo: 950)
        let oldest = makeCandidate(idleSecondsAgo: 3_600)
        let middle = makeCandidate(idleSecondsAgo: 1_800)
        let ineligible = makeCandidate(idleSecondsAgo: 100)

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: [newestEligible, ineligible, middle, oldest],
            now: baseNow,
            pressure: .normal,
            policy: policy
        )

        XCTAssertEqual(selected.map(\.panelId), [oldest.panelId, middle.panelId])
    }

    @MainActor
    func testConsumeIntentionalExitIsOneShotAndExpiresAfterTTL() {
        let controller = AgentReclamationController(sendSignal: { _, _ in 0 })
        let panelA = UUID()
        let panelB = UUID()
        let panelC = UUID()

        controller.markIntentionalExit(panelId: panelA, pid: 1001, now: baseNow)
        XCTAssertTrue(controller.consumeIntentionalExit(panelId: panelA, pid: 1001, now: baseNow.addingTimeInterval(5)))
        XCTAssertFalse(controller.consumeIntentionalExit(panelId: panelA, pid: 1001, now: baseNow.addingTimeInterval(6)))
        XCTAssertFalse(controller.consumeIntentionalExit(panelId: panelA, pid: nil, now: baseNow.addingTimeInterval(6)))
        XCTAssertFalse(controller.consumeIntentionalExit(panelId: UUID(), pid: 1001, now: baseNow.addingTimeInterval(6)))

        // Consuming by pid alone also clears the paired panel entry.
        controller.markIntentionalExit(panelId: panelB, pid: 2002, now: baseNow)
        XCTAssertTrue(controller.consumeIntentionalExit(panelId: UUID(), pid: 2002, now: baseNow.addingTimeInterval(1)))
        XCTAssertFalse(controller.consumeIntentionalExit(panelId: panelB, pid: nil, now: baseNow.addingTimeInterval(2)))

        // Entries expire after intentionalExitTTL (30s).
        controller.markIntentionalExit(panelId: panelC, pid: 3003, now: baseNow)
        XCTAssertFalse(
            controller.consumeIntentionalExit(
                panelId: panelC,
                pid: 3003,
                now: baseNow.addingTimeInterval(AgentReclamationController.intentionalExitTTL)
            )
        )
    }
}
