import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class ProviderUsageWarningTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func result(
        _ provider: ProviderUsageProvider = .claude,
        fiveHour: Int? = nil,
        fiveHourResets: TimeInterval = 3_600,
        sevenDay: Int? = nil,
        sevenDayResets: TimeInterval = 86_400
    ) -> ProviderUsageResult {
        var windows: [ProviderUsageWindow] = []
        if let fiveHour {
            windows.append(ProviderUsageWindow(
                id: "\(provider).5h", label: "5h", usedPercent: fiveHour,
                resetsAt: now.addingTimeInterval(fiveHourResets), durationMinutes: 300
            ))
        }
        if let sevenDay {
            windows.append(ProviderUsageWindow(
                id: "\(provider).7d", label: "7d", usedPercent: sevenDay,
                resetsAt: now.addingTimeInterval(sevenDayResets), durationMinutes: 10_080
            ))
        }
        return .available(ProviderUsageSnapshot(provider: provider, windows: windows))
    }

    func testCrossingWarnsOnceThenStaysQuietUntilTheWindowResets() {
        var ledger = ProviderUsageWarningLedger()
        XCTAssertTrue(ledger.claimWarnings(for: [result(fiveHour: 79)], now: now).isEmpty)

        let first = ledger.claimWarnings(for: [result(fiveHour: 80)], now: now)
        XCTAssertEqual(first.map(\.window), [.fiveHour])
        XCTAssertEqual(first.first?.usedPercent, 80)

        XCTAssertTrue(ledger.claimWarnings(for: [result(fiveHour: 95)], now: now.addingTimeInterval(600)).isEmpty)

        let later = now.addingTimeInterval(3_700)
        let next = ledger.claimWarnings(for: [result(fiveHour: 85, fiveHourResets: 3_600 + 18_000)], now: later)
        XCTAssertEqual(next.count, 1)
    }

    func testProvidersAndWindowsAreTrackedIndependently() {
        var ledger = ProviderUsageWarningLedger()
        let warnings = ledger.claimWarnings(
            for: [result(.claude, fiveHour: 90, sevenDay: 10), result(.codex, fiveHour: 10, sevenDay: 81)],
            now: now
        )
        XCTAssertEqual(warnings.map(\.provider), [.claude, .codex])
        XCTAssertEqual(warnings.map(\.window), [.fiveHour, .sevenDay])

        let again = ledger.claimWarnings(
            for: [result(.claude, fiveHour: 90, sevenDay: 85), result(.codex, fiveHour: 82, sevenDay: 81)],
            now: now
        )
        XCTAssertEqual(again.map { "\($0.provider)-\($0.window)" }, ["claude-sevenDay", "codex-fiveHour"])
    }

    func testDipInTheSameWindowDoesNotWarnAgain() {
        var ledger = ProviderUsageWarningLedger()
        _ = ledger.claimWarnings(for: [result(fiveHour: 81)], now: now)
        _ = ledger.claimWarnings(for: [result(fiveHour: 79)], now: now)
        XCTAssertTrue(ledger.claimWarnings(for: [result(fiveHour: 82)], now: now).isEmpty)
    }

    func testEarlyResetRearmsTheWindow() {
        var ledger = ProviderUsageWarningLedger()
        _ = ledger.claimWarnings(for: [result(fiveHour: 90)], now: now)
        _ = ledger.claimWarnings(for: [result(fiveHour: 5, fiveHourResets: 18_000)], now: now)
        XCTAssertEqual(ledger.claimWarnings(for: [result(fiveHour: 80, fiveHourResets: 18_000)], now: now).count, 1)
    }

    func testStaleWindowsFailedReadsAndOtherDurationsAreIgnored() {
        var ledger = ProviderUsageWarningLedger()
        XCTAssertTrue(ledger.claimWarnings(for: [result(fiveHour: 99, fiveHourResets: -10)], now: now).isEmpty)

        let odd = ProviderUsageResult.available(ProviderUsageSnapshot(provider: .codex, windows: [
            ProviderUsageWindow(id: "x", label: "x", usedPercent: 99, resetsAt: now.addingTimeInterval(60), durationMinutes: 60),
            ProviderUsageWindow(id: "y", label: "y", usedPercent: 99, resetsAt: now.addingTimeInterval(60)),
        ]))
        XCTAssertTrue(ledger.claimWarnings(for: [odd], now: now).isEmpty)

        _ = ledger.claimWarnings(for: [result(fiveHour: 90)], now: now)
        XCTAssertTrue(ledger.claimWarnings(for: [.failed(.claude, "boom"), .unavailable(.codex)], now: now).isEmpty)
        XCTAssertTrue(ledger.claimWarnings(for: [result(fiveHour: 90)], now: now).isEmpty)
    }

    func testWindowWithoutAResetTimeNeverWarns() {
        var ledger = ProviderUsageWarningLedger()
        let untouched = ProviderUsageResult.available(ProviderUsageSnapshot(provider: .codex, windows: [
            ProviderUsageWindow(id: "z", label: "z", usedPercent: 99, resetsAt: nil, durationMinutes: 300),
        ]))
        XCTAssertTrue(ledger.claimWarnings(for: [untouched], now: now).isEmpty)
    }

    func testSeveralGroupsWithTheSameDurationWarnOnceAndOnlyForTheMostUsed() {
        var ledger = ProviderUsageWarningLedger()
        func groups(gemini: Int, claude: Int, geminiResets: TimeInterval = 3_600) -> ProviderUsageResult {
            .available(ProviderUsageSnapshot(provider: .antigravity, windows: [
                ProviderUsageWindow(
                    id: "g", label: "g", usedPercent: gemini,
                    resetsAt: now.addingTimeInterval(geminiResets), durationMinutes: 300
                ),
                ProviderUsageWindow(
                    id: "c", label: "c", usedPercent: claude,
                    resetsAt: now.addingTimeInterval(7_200), durationMinutes: 300
                ),
            ]))
        }

        let first = ledger.claimWarnings(for: [groups(gemini: 90, claude: 10)], now: now)
        XCTAssertEqual(first.map(\.usedPercent), [90])
        XCTAssertTrue(ledger.claimWarnings(for: [groups(gemini: 90, claude: 10)], now: now).isEmpty)
        XCTAssertTrue(ledger.claimWarnings(for: [groups(gemini: 92, claude: 85)], now: now).isEmpty)
    }

    func testExpiredGroupDoesNotHideAWarningForALiveGroupOfTheSameDuration() {
        var ledger = ProviderUsageWarningLedger()
        let snapshot = ProviderUsageResult.available(ProviderUsageSnapshot(provider: .antigravity, windows: [
            ProviderUsageWindow(
                id: "expired", label: "expired", usedPercent: 95,
                resetsAt: now.addingTimeInterval(-60), durationMinutes: 300
            ),
            ProviderUsageWindow(
                id: "live", label: "live", usedPercent: 85,
                resetsAt: now.addingTimeInterval(3_600), durationMinutes: 300
            ),
        ]))

        XCTAssertEqual(ledger.claimWarnings(for: [snapshot], now: now).map(\.usedPercent), [85])
    }

    func testLedgerRoundTripsThroughStorage() {
        var ledger = ProviderUsageWarningLedger()
        _ = ledger.claimWarnings(for: [result(sevenDay: 90)], now: now)
        XCTAssertEqual(ProviderUsageWarningLedger(storage: ledger.storage), ledger)
    }

    private func makeMonitor(
        defaults: UserDefaults,
        canDeliver: Bool = true,
        posted: @escaping (String) -> Void
    ) -> ProviderUsageWarningMonitor {
        ProviderUsageWarningMonitor(
            store: ProviderUsageStore(fetchers: []),
            defaults: defaults,
            now: { self.now },
            post: { _, body in posted(body) },
            canDeliver: { canDeliver }
        )
    }

    private func makeDefaults() -> UserDefaults {
        let name = "ProviderUsageWarningTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testRelaunchDoesNotPostTheSameWarningTwice() {
        let defaults = makeDefaults()
        var bodies: [String] = []
        makeMonitor(defaults: defaults) { bodies.append($0) }.evaluate(results: [result(fiveHour: 85)])
        makeMonitor(defaults: defaults) { bodies.append($0) }.evaluate(results: [result(fiveHour: 86)])
        XCTAssertEqual(bodies.count, 1)
        XCTAssertTrue(bodies[0].contains("Claude"))
        XCTAssertTrue(bodies[0].contains("85%"))
    }

    func testDisabledSettingPostsNothingAndRecordsNothing() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: ProviderUsageWarningSettings.enabledKey)
        var bodies: [String] = []
        let monitor = makeMonitor(defaults: defaults) { bodies.append($0) }
        monitor.evaluate(results: [result(fiveHour: 99)])
        XCTAssertTrue(bodies.isEmpty)

        defaults.set(true, forKey: ProviderUsageWarningSettings.enabledKey)
        monitor.evaluate(results: [result(fiveHour: 99)])
        XCTAssertEqual(bodies.count, 1)
    }

    func testDeniedPermissionPostsNothingAndLeavesTheWindowUnwarned() {
        let defaults = makeDefaults()
        var bodies: [String] = []
        makeMonitor(defaults: defaults, canDeliver: false) { bodies.append($0) }.evaluate(results: [result(fiveHour: 90)])
        XCTAssertTrue(bodies.isEmpty)
        makeMonitor(defaults: defaults) { bodies.append($0) }.evaluate(results: [result(fiveHour: 90)])
        XCTAssertEqual(bodies.count, 1)
    }

    func testEnabledByDefault() {
        XCTAssertTrue(ProviderUsageWarningSettings.isEnabled(defaults: makeDefaults()))
    }
}
