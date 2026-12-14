import Darwin
import SwiftUI
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class EngineRecommendationTests: XCTestCase {
    private let example = """
    {"version":1,"project":"demo","revision":"r1","profile":"approved-cloud",
     "asOf":1000000,"expiresAt":9007199254740991,"performance":false,"outcome":"review",
     "options":[{"stage":"director","harness":"codex","model":"gpt-6.3-astra","account":"current",
       "pool":"codex","status":"selected","capacity":"fresh","observedAt":999999,"remaining":8.5}],
     "blocked":[]}
    """

    private func parse(_ value: String) -> EngineRecommendation? {
        EngineRecommendation.parse(Data(value.utf8), now: 1_000_000)
    }

    func testRejectsAmbiguousOrMisleadingReports() {
        for (original, altered) in [
            (#""version":1"#, #""version":1,"version":1"#),
            (#""revision""#, #""revison""#),
            (#""remaining""#, #""remainder""#),
            ("demo", "de\u{202E}mo"),
            ("gpt-6.3-astra", "gpt-6.2-sol"),
            ("codex", "claude"),
            ("current", "other"),
            ("approved-cloud", "restricted"),
            ("8.5", "100.1"),
            ("999999", "1000001"),
            ("999999", "1"),
            ("selected", "eligible"),
            ("9007199254740991", "999999"),
        ] {
            XCTAssertNil(parse(example.replacingOccurrences(of: original, with: altered)), original)
        }
        let named = example.replacingOccurrences(of: "current", with: "work")
            .replacingOccurrences(of: "review", with: "preview-only")
        XCTAssertEqual(parse(named)?.outcome, .previewOnly)
    }

    func testRejectsHiddenCharactersInDisplayIdentifiers() {
        let preview = example.replacingOccurrences(of: "review", with: "preview-only")
        for hidden in ["\u{2800}", "\u{1D159}", "\u{FFFC}", " "] {
            XCTAssertNil(parse(example.replacingOccurrences(of: "demo", with: hidden)))
            XCTAssertNil(parse(example.replacingOccurrences(of: "r1", with: "r" + hidden + "1")))
            XCTAssertNil(parse(preview.replacingOccurrences(of: "current", with: hidden)))
        }
    }

    func testAnUnsupportedRequestIsTheOnlyResultForItsStage() {
        let unsupported = #"{"stage":"director","model":"unsupported","reason":"unsupported"}"#
        XCTAssertNil(parse(example.replacingOccurrences(of: "[]", with: "[\(unsupported)]")))

        let missing = unsupported.replacingOccurrences(of: "director", with: "performance")
        let partial = example.replacingOccurrences(of: "false", with: "true")
            .replacingOccurrences(of: "review", with: "manual")
            .replacingOccurrences(of: "[]", with: "[\(missing)]")
        XCTAssertEqual(parse(partial)?.options.first?.stage, .director)
        let denied = #"{"stage":"performance","model":"gpt-6.2-sol","reason":"denied"}"#
        XCTAssertNil(parse(partial.replacingOccurrences(of: missing, with: "\(denied),\(missing)")))
    }

    func testSharedReadingsAndBlockersMustAgreeAcrossStagesAndAccounts() {
        let extra = """
        ,{"stage":"performance","harness":"codex","model":"gpt-6.2-sol","account":"current",
        "pool":"codex","status":"selected","capacity":"fresh","observedAt":999999,"remaining":8.5}
        """
        let both = example.replacingOccurrences(of: "false", with: "true")
            .replacingOccurrences(of: "}],", with: "}" + extra + "],")
        XCTAssertEqual(parse(both)?.options.count, 2)
        XCTAssertNil(parse(both.replacingOccurrences(of: extra, with: extra.replacingOccurrences(of: "8.5", with: "9"))))

        let exhausted = example.replacingOccurrences(of: "review", with: "manual")
            .replacingOccurrences(of: "selected", with: "exhausted")
            .replacingOccurrences(of: "fresh", with: "exhausted")
            .replacingOccurrences(of: "8.5", with: "0")
        XCTAssertNil(parse(exhausted))
        let block = #"[{"stage":"director","model":"gpt-6.3-astra","reason":"exhausted"}]"#
        XCTAssertEqual(parse(exhausted.replacingOccurrences(of: "[]", with: block))?.outcome, .manual)
        let eligible = extra.replacingOccurrences(of: "performance", with: "director")
            .replacingOccurrences(of: "gpt-6.2-sol", with: "gpt-6.3-astra")
            .replacingOccurrences(of: "current", with: "work")
            .replacingOccurrences(of: "selected", with: "eligible")
        let twoSeats = example.replacingOccurrences(of: "}],", with: "}" + eligible + "],")
        XCTAssertEqual(parse(twoSeats)?.options.count, 2)
        XCTAssertNil(parse(twoSeats.replacingOccurrences(of: "[]", with: block.replacingOccurrences(of: "exhausted", with: "denied"))))
    }

    func testOldZeroIsNotEvidenceOfExhaustion() throws {
        let seat = try XCTUnwrap(parse(example)?.options.first)
        XCTAssertFalse(seat.stale(at: 1_599_999))
        XCTAssertTrue(seat.stale(at: 1_600_000))
        let old = example.replacingOccurrences(of: "fresh", with: "stale")
            .replacingOccurrences(of: "999999", with: "1")
            .replacingOccurrences(of: "8.5", with: "0")
        XCTAssertEqual(parse(old)?.options.first?.status, .selected)
        XCTAssertEqual(parse(old)?.display(at: 1_000_000), .staleCapacity)
    }

    func testZeroTimestampsAreValidWithoutRelaxingBounds() throws {
        let first = example.replacingOccurrences(of: "1000000", with: "0")
            .replacingOccurrences(of: "999999", with: "0")
        let report = try XCTUnwrap(EngineRecommendation.parse(Data(first.utf8), now: 0))
        XCTAssertEqual(report.asOf, 0)
        XCTAssertEqual(report.options.first?.observedAt, 0)
        XCTAssertEqual(report.nextChange(after: 0), 600_001)
        let expired = """
        {"version":1,"project":"demo","revision":"r1","profile":"approved-cloud","asOf":0,
         "expiresAt":0,"performance":false,"outcome":"manual","options":[],
         "blocked":[{"stage":"director","model":"gpt-6.3-astra","reason":"expired-policy"}]}
        """
        XCTAssertEqual(parse(expired)?.display(at: 0), .expired)
        XCTAssertNil(parse(expired.replacingOccurrences(of: #""expiresAt":0"#, with: #""expiresAt":-1"#)))
        XCTAssertNil(parse(expired.replacingOccurrences(of: #""asOf":0"#, with: #""asOf":-1"#)))
        XCTAssertNil(parse(first.replacingOccurrences(of: #""observedAt":0"#, with: #""observedAt":-1"#)))
        XCTAssertNil(parse(first.replacingOccurrences(of: #""observedAt":0,"#, with: "")))
        XCTAssertNil(parse(first.replacingOccurrences(of: #""observedAt":0"#, with: #""observedAt":1"#)))
        XCTAssertNil(parse(example.replacingOccurrences(of: "1000000", with: "1000001")))
        XCTAssertNil(parse(example.replacingOccurrences(of: "9007199254740991", with: "253402300800000")))
    }

    func testOnlyFreshSnapshotsDisplayTheirSavedChoice() throws {
        let report = try XCTUnwrap(parse(example))
        XCTAssertEqual(report.display(at: 999_999), .future)
        XCTAssertEqual(report.nextChange(after: 999_999), 1_000_000)
        XCTAssertEqual(report.display(at: 1_599_999), .current(.review))
        XCTAssertEqual(report.nextChange(after: 1_599_999), 1_600_000)
        XCTAssertEqual(report.display(at: 1_600_000), .staleCapacity)
        XCTAssertEqual(report.nextChange(after: 1_600_000), 1_600_001)
        XCTAssertEqual(report.display(at: 1_600_001), .old)
        XCTAssertNil(report.nextChange(after: 1_600_001))
        let unknown = try XCTUnwrap(parse(example.replacingOccurrences(of: "fresh", with: "unknown")
            .replacingOccurrences(of: "999999", with: "null").replacingOccurrences(of: "8.5", with: "null")))
        XCTAssertEqual(unknown.display(at: 1_600_000), .current(.review))
        XCTAssertEqual(unknown.nextChange(after: 1_000_000), 1_600_001)
        let expiring = try XCTUnwrap(parse(example.replacingOccurrences(of: "9007199254740991", with: "1000001")))
        XCTAssertEqual(expiring.display(at: 1_000_000), .current(.review))
        XCTAssertEqual(expiring.nextChange(after: 1_000_000), 1_000_001)
        XCTAssertEqual(expiring.display(at: 1_000_001), .expired)
        for state in [EngineRecommendation.Display.future, .expired, .old, .staleCapacity] {
            XCTAssertEqual(state.outcome, .manual)
            XCTAssertFalse(state.showsChoices)
        }
        XCTAssertEqual(expiring.outcome, .review)
    }

    func testAnAlternativeReadingAgesIndependently() throws {
        let alternative = """
        ,{"stage":"director","harness":"codex","model":"gpt-6.3-astra","account":"work",
        "pool":"codex","status":"eligible","capacity":"fresh","observedAt":500000,"remaining":12}
        """
        let report = try XCTUnwrap(parse(example.replacingOccurrences(of: "}],", with: "}" + alternative + "],")))
        XCTAssertEqual(report.nextChange(after: report.asOf), 1_100_001)
        XCTAssertTrue(report.options[1].stale(at: 1_100_001))
        XCTAssertEqual(report.display(at: 1_100_001), .current(.review))
        XCTAssertEqual(report.nextChange(after: 1_100_001), 1_600_000)
    }

    func testStaleZeroRetiresTheModelBlockWithoutSelectingAnotherAccount() throws {
        let zero = """
        ,{"stage":"director","harness":"claude","model":"claude-opus-5-5","account":"current",
        "pool":"claude","status":"exhausted","capacity":"exhausted","observedAt":400000,"remaining":0}
        """
        let other = zero.replacingOccurrences(of: "current", with: "work").replacingOccurrences(of: "400000", with: "500000")
        let block = #"[{"stage":"director","model":"claude-opus-5-5","reason":"exhausted"}]"#
        let text = example.replacingOccurrences(of: "}],", with: "}" + zero + other + "],")
            .replacingOccurrences(of: "[]", with: block)
        let report = try XCTUnwrap(parse(text))
        XCTAssertEqual(report.visibleBlocks(for: .director, at: 1_000_000), report.blocked)
        XCTAssertEqual(report.nextChange(after: 1_000_000), 1_000_001)
        let current = report.display(at: 1_000_001)
        XCTAssertEqual(current, .current(.review))
        XCTAssertEqual(current.status(of: report.options[0], at: 1_000_001), .selected)
        XCTAssertNil(current.status(of: report.options[1], at: 1_000_001))
        XCTAssertEqual(current.status(of: report.options[2], at: 1_000_001), .exhausted)
        XCTAssertTrue(report.visibleBlocks(for: .director, at: 1_000_001).isEmpty)
        XCTAssertEqual(report.blocked.first?.reason, "exhausted")
        let expired = try XCTUnwrap(parse(text.replacingOccurrences(of: "9007199254740991", with: "1000001")
            .replacingOccurrences(of: "400000", with: "500000")))
        for time: Int64 in [999_999, 1_000_001, 1_600_001] {
            let snapshot = time == 1_000_001 ? expired : report
            XCTAssertTrue(snapshot.visibleBlocks(for: .director, at: time).isEmpty)
            XCTAssertTrue(snapshot.options.allSatisfy { snapshot.display(at: time).status(of: $0, at: time) == nil })
        }
    }

    @MainActor
    func testRefreshAfterSleepClockChangeReplacementAndClose() throws {
        let report = try XCTUnwrap(parse(example))
        let shorter = try XCTUnwrap(parse(example.replacingOccurrences(of: "9007199254740991", with: "1000500")))
        var now: Int64 = 1_000_000
        var timers: [Timer] = []
        let clock = EngineRecommendationClock(readTime: { now }, schedule: { timers.append($0) })
        clock.start(report)
        let original = try XCTUnwrap(timers.last)
        clock.start(shorter)
        XCTAssertFalse(original.isValid)
        let expiry = try XCTUnwrap(timers.last)
        XCTAssertEqual(expiry.fireDate.timeIntervalSince1970, 1000.5, accuracy: 0.0001)
        now = 1_000_499
        expiry.fire()
        XCTAssertEqual(shorter.display(at: clock.now), .current(.review))
        now = 1_000_500
        timers.last?.fire()
        XCTAssertEqual(shorter.display(at: clock.now), .expired)
        now = 999_999
        clock.refresh()
        XCTAssertEqual(shorter.display(at: clock.now), .future)
        now = 1_000_000
        timers.last?.fire()
        XCTAssertEqual(shorter.display(at: clock.now), .current(.review))
        now = 2_000_000
        clock.refresh()
        XCTAssertEqual(shorter.display(at: clock.now), .expired)
        now = 1_000_000
        clock.refresh()
        let pending = try XCTUnwrap(timers.last)
        clock.stop()
        XCTAssertFalse(pending.isValid)
        now = 2_000_000
        pending.fire()
        clock.refresh()
        XCTAssertEqual(clock.now, 1_000_000)
    }

    func testImportOnlyReadsSmallRegularJSONFiles() throws {
        // Foundation can return /var even after resolving symlinks. The reader rejects links in any component.
        let physicalRoot = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physicalRoot) }
        let folder = URL(fileURLWithPath: String(cString: physicalRoot)).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "sample.json")
        let link = folder.appending(path: "link.json")
        try Data(example.utf8).write(to: file)
        XCTAssertEqual(EngineRecommendation.read(file)?.outcome, .review)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(EngineRecommendation.read(link))
        let directoryLink = folder.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: folder)
        XCTAssertNil(EngineRecommendation.read(directoryLink.appending(path: "sample.json")))
        try Data((example + String(repeating: " ", count: 65536)).utf8).write(to: file)
        XCTAssertNil(EngineRecommendation.read(file))
    }

    func testDiscoverLatestPicksNewestValidReportAndRejectsUnsafeDirectories() throws {
        let physicalRoot = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physicalRoot) }
        let folder = URL(fileURLWithPath: String(cString: physicalRoot)).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: folder) }

        let older = folder.appending(path: "older.json")
        let newer = folder.appending(path: "newer.json")
        let invalid = folder.appending(path: "broken.json")
        let reserved = folder.appending(path: "programa-capacity.json")
        let linked = folder.appending(path: "link.json")

        let newerJSON = example
            .replacingOccurrences(of: "1000000", with: "2000000")
            .replacingOccurrences(of: "999999", with: "1999999")
            .replacingOccurrences(of: #""project":"demo""#, with: #""project":"newer-demo""#)

        try Data(example.utf8).write(to: older)
        try Data(newerJSON.utf8).write(to: newer)
        try Data("{not valid json".utf8).write(to: invalid)
        try Data(#"{"capacity":[]}"#.utf8).write(to: reserved)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: newer)

        let discovered = try XCTUnwrap(EngineRecommendation.discoverLatest(in: folder))
        XCTAssertEqual(discovered.url.lastPathComponent, "newer.json")
        XCTAssertEqual(discovered.report.project, "newer-demo")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertNil(EngineRecommendation.discoverLatest(in: folder))
    }

    @MainActor
    func testExpiredManualReportRendersWithoutAnyAccounts() throws {
        let expired = """
        {"version":1,"project":"demo","revision":"r1","profile":"approved-cloud","asOf":1000000,
         "expiresAt":1000000,"performance":false,"outcome":"manual","options":[],
         "blocked":[{"stage":"director","model":"gpt-6.3-astra","reason":"expired-policy"}]}
        """
        let report = try XCTUnwrap(parse(expired))
        XCTAssertEqual(report.outcome, .manual)
        let host = NSHostingController(rootView: EngineRecommendationDetails(report: report).frame(width: 470))
        host.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.view.fittingSize.width, 470, accuracy: 1)
        XCTAssertGreaterThan(host.view.fittingSize.height, 0)
    }

    func testSharedFixturesParseAndEvaluateIdentically() throws {
        let now: Int64 = 1_797_053_050_000
        let fixturesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("tests/fixtures/engine-recommendations", isDirectory: true)

        func loadFixture(_ name: String) throws -> EngineRecommendation {
            let url = fixturesDir.appendingPathComponent(name)
            let data = try Data(contentsOf: url)
            return try XCTUnwrap(EngineRecommendation.parse(data, now: now), "Failed to parse fixture \(name)")
        }

        // 1. Fresh review (director + performance)
        let fresh = try loadFixture("fresh-review.json")
        XCTAssertEqual(fresh.display(at: now), .current(.review))
        XCTAssertTrue(fresh.canConfirm(at: now))
        let freshHandoff = try XCTUnwrap(fresh.confirmSelection(at: now))
        XCTAssertEqual(freshHandoff.project, "public-demo")
        XCTAssertEqual(freshHandoff.policyProfile, "approved-cloud")
        XCTAssertEqual(freshHandoff.recommendationRevision, "rev-2026-01")
        XCTAssertEqual(freshHandoff.outcome, .review)
        XCTAssertFalse(freshHandoff.allowSilentFallback)
        XCTAssertEqual(freshHandoff.seats.count, 2)
        XCTAssertEqual(freshHandoff.seats[0].stage, .director)
        XCTAssertEqual(freshHandoff.seats[0].model, "gpt-6.3-astra")
        XCTAssertEqual(freshHandoff.seats[0].harness, "codex")
        XCTAssertEqual(freshHandoff.seats[0].expectedAccount, "current")
        XCTAssertEqual(freshHandoff.seats[0].freshness, "fresh")
        XCTAssertEqual(freshHandoff.seats[0].recommendationRevision, "rev-2026-01")
        XCTAssertEqual(freshHandoff.seats[1].stage, .performance)
        XCTAssertEqual(freshHandoff.seats[1].model, "gemini-4-neon-high")
        XCTAssertEqual(freshHandoff.seats[1].harness, "agy")
        XCTAssertEqual(freshHandoff.seats[1].expectedAccount, "current")
        XCTAssertEqual(freshHandoff.seats[1].freshness, "fresh")
        XCTAssertTrue(fresh.isHandoffValid(freshHandoff, at: now))
        XCTAssertFalse(fresh.isHandoffValid(freshHandoff, at: now + 600_001))

        let encodedJSON = try XCTUnwrap(freshHandoff.formattedJSON())
        let decodedHandoff = try JSONDecoder().decode(EngineRecommendation.LaunchHandoff.self, from: Data(encodedJSON.utf8))
        XCTAssertEqual(decodedHandoff, freshHandoff)

        // 2. Stale reading
        let stale = try loadFixture("stale-reading.json")
        XCTAssertEqual(stale.display(at: now), .staleCapacity)
        XCTAssertEqual(stale.display(at: now).outcome, .manual)
        XCTAssertFalse(stale.display(at: now).showsChoices)
        XCTAssertFalse(stale.canConfirm(at: now))
        XCTAssertNil(stale.confirmSelection(at: now))

        // 3. Exhausted pool fallback
        let fallback = try loadFixture("exhausted-pool-fallback.json")
        XCTAssertEqual(fallback.display(at: now), .current(.review))
        XCTAssertEqual(fallback.visibleBlocks(for: .director, at: now).map(\.model), ["claude-opus-5-5"])
        XCTAssertEqual(fallback.visibleBlocks(for: .director, at: now).map(\.reason), ["exhausted"])
        XCTAssertTrue(fallback.canConfirm(at: now))
        let fallbackHandoff = try XCTUnwrap(fallback.confirmSelection(at: now))
        XCTAssertEqual(fallbackHandoff.seats.count, 1)
        XCTAssertEqual(fallbackHandoff.seats[0].model, "gpt-6.3-astra")
        XCTAssertEqual(fallbackHandoff.seats[0].harness, "codex")
        XCTAssertEqual(fallbackHandoff.seats[0].expectedAccount, "current")
        XCTAssertEqual(fallbackHandoff.recommendationRevision, "rev-2026-03")

        // 4. Manual-only / no subscriptions
        let manualOnly = try loadFixture("manual-only-no-subscriptions.json")
        XCTAssertEqual(manualOnly.display(at: now), .current(.manual))
        XCTAssertEqual(manualOnly.visibleBlocks(for: .director, at: now).count, 2)
        XCTAssertFalse(manualOnly.canConfirm(at: now))
        XCTAssertNil(manualOnly.confirmSelection(at: now))

        // 5. Expired policy
        let expired = try loadFixture("expired-policy.json")
        XCTAssertEqual(expired.display(at: now), .expired)
        XCTAssertEqual(expired.display(at: now).outcome, .manual)
        XCTAssertFalse(expired.display(at: now).showsChoices)
        XCTAssertFalse(expired.canConfirm(at: now))
        XCTAssertNil(expired.confirmSelection(at: now))
    }

    func testRunnerSanitizesWorkspaceNamesForEngineIds() {
        XCTAssertEqual(EngineRecommendationRunner.sanitizeProjectName("Programa App"), "Programa-App")
        XCTAssertEqual(EngineRecommendationRunner.sanitizeProjectName("  my   repo\tname  "), "my-repo-name")
        XCTAssertEqual(EngineRecommendationRunner.sanitizeProjectName("de\u{202E}mo\u{2800}app"), "demoapp")
        XCTAssertEqual(EngineRecommendationRunner.sanitizeProjectName("   "), "workspace")
        XCTAssertEqual(EngineRecommendationRunner.sanitizeProjectName(nil), "workspace")
        let long = String(repeating: "a", count: 300)
        XCTAssertEqual(EngineRecommendationRunner.sanitizeProjectName(long).utf16.count, 128)
    }

    func testRunnerHarnessCatalogAndLaunchCommandAllowlist() {
        XCTAssertEqual(EngineRecommendationRunner.standardModels(for: "codex"), ["gpt-6.3-astra", "gpt-6.2-sol"])
        XCTAssertEqual(EngineRecommendationRunner.standardModels(for: "claude"), ["claude-opus-5-5", "claude-sonnet-5-5"])
        XCTAssertEqual(
            EngineRecommendationRunner.standardModels(for: "agy"),
            ["gemini-4-hydrogen-medium", "gemini-4-neon-high", "claude-opus-5-5-medium", "claude-sonnet-5-5-medium"]
        )
        XCTAssertEqual(EngineRecommendationRunner.standardModels(for: "unknown"), [])
        XCTAssertEqual(
            EngineRecommendationRunner.standardDestinations(for: ["claude", "claude", "unknown"]).map(\.harness),
            ["claude"]
        )
        XCTAssertEqual(EngineRecommendationRunner.launchCommand(for: "claude"), "claude")
        XCTAssertEqual(EngineRecommendationRunner.launchCommand(for: "codex"), "codex")
        XCTAssertEqual(EngineRecommendationRunner.launchCommand(for: "agy"), "agy")
        XCTAssertNil(EngineRecommendationRunner.launchCommand(for: "claude; rm -rf /"))
        XCTAssertNil(EngineRecommendationRunner.launchCommand(for: "bash"))
        XCTAssertNil(EngineRecommendationRunner.launchCommand(for: ""))
    }

    func testRunnerBuildsLocalPreviewInputAndFiltersInvalidCapacity() throws {
        let now: Int64 = 1_797_053_050_000
        let readings: [EngineRecommendationRunner.CapacityReading] = [
            .init(pool: "claude", account: "current", observedAt: now - 5_000, remaining: 97),
            .init(pool: "codex", account: "current", observedAt: now - 4_000, remaining: 0),
            .init(pool: "unknown-pool", account: "current", observedAt: now - 1_000, remaining: 50),
            .init(pool: "claude", account: "other", observedAt: now - 1_000, remaining: 50),
            .init(pool: "claude", account: "current", observedAt: now + 1_000, remaining: 50),
            .init(pool: "claude", account: "current", observedAt: now - 1_000, remaining: 105),
        ]

        let input = EngineRecommendationRunner.buildLocalPreviewInput(
            workspaceName: "Programa Workspace",
            now: now,
            installedHarnesses: ["claude", "codex"],
            capacityReadings: readings
        )
        XCTAssertEqual(input.project, "Programa-Workspace")
        XCTAssertEqual(input.now, now)
        XCTAssertFalse(input.performance)
        XCTAssertEqual(input.expectedRevision, "local-preview")
        XCTAssertEqual(input.available.map(\.harness), ["claude", "codex"])
        XCTAssertEqual(input.policy.profile, "approved-cloud")
        XCTAssertEqual(input.policy.revision, "local-preview")
        XCTAssertEqual(input.policy.expiresAt, now + 3_600_000)
        XCTAssertTrue(input.policy.fallback)
        XCTAssertEqual(input.policy.allowed.map(\.harness), ["codex", "claude", "agy"])
        XCTAssertEqual(input.capacity?.count, 2)

        let data = try XCTUnwrap(EngineRecommendationRunner.encodeLocalPreviewInput(input))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["project"] as? String, "Programa-Workspace")
        XCTAssertEqual(json["expectedRevision"] as? String, "local-preview")
        XCTAssertEqual((json["capacity"] as? [[String: Any]])?.count, 2)
    }

    func testRunnerParsesCLIOutputIncludingExitCodeTwoManualOutcome() throws {
        let now: Int64 = 1_000_000
        let reviewStdout = Data((example + "\n").utf8)
        let parsedReview = try XCTUnwrap(EngineRecommendationRunner.parseCLIOutput(stdout: reviewStdout, exitCode: 0, now: now))
        XCTAssertEqual(parsedReview.outcome, .review)

        let manualJSON = """
        {"version":1,"project":"demo","revision":"local-preview","profile":"approved-cloud",
         "asOf":1000000,"expiresAt":4600000,"performance":false,"outcome":"manual",
         "options":[{"stage":"director","harness":"codex","model":"gpt-6.3-astra","account":"current",
           "pool":"codex","status":"exhausted","capacity":"exhausted","observedAt":999999,"remaining":0}],
         "blocked":[{"stage":"director","model":"gpt-6.3-astra","reason":"exhausted"}]}
        """
        let parsedManual = try XCTUnwrap(
            EngineRecommendationRunner.parseCLIOutput(stdout: Data((manualJSON + "\n").utf8), exitCode: 2, now: now)
        )
        XCTAssertEqual(parsedManual.outcome, .manual)
        XCTAssertFalse(parsedManual.canConfirm(at: now))

        XCTAssertNil(EngineRecommendationRunner.parseCLIOutput(stdout: reviewStdout, exitCode: 1, now: now))
        XCTAssertNil(EngineRecommendationRunner.parseCLIOutput(stdout: Data("   \n".utf8), exitCode: 0, now: now))
    }

    func testRunnerDiscoversRuntimeAndValidatesPublicAuditHeader() throws {
        let physicalRoot = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physicalRoot) }
        let tempHome = URL(fileURLWithPath: String(cString: physicalRoot)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        XCTAssertNil(EngineRecommendationRunner.discoverRuntime(home: tempHome, environment: [:]))

        let scriptDir = tempHome.appendingPathComponent(".claude/src/scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)
        try Data("// stub".utf8).write(to: scriptDir.appendingPathComponent("audit-route.ts"))
        try Data("telemetry = false\n".utf8).write(to: tempHome.appendingPathComponent(".claude/src/bunfig.toml"))

        let runtime = try XCTUnwrap(EngineRecommendationRunner.discoverRuntime(home: tempHome, environment: [:]))
        XCTAssertEqual(runtime.scriptURL.lastPathComponent, "audit-route.ts")
        XCTAssertEqual(runtime.bunfigURL?.lastPathComponent, "bunfig.toml")

        let engineDir = tempHome.appendingPathComponent(".engine", isDirectory: true)
        try FileManager.default.createDirectory(at: engineDir, withIntermediateDirectories: true)
        let publicAudit = engineDir.appendingPathComponent("public-audit.json")
        try Data(#"{"project":"demo","policy":{"revision":"rev-1"}}"#.utf8).write(to: publicAudit)
        let header = try XCTUnwrap(EngineRecommendationRunner.readPublicAuditHeader(in: engineDir))
        XCTAssertEqual(header, .init(project: "demo", revision: "rev-1"))

        // Rejects dash-prefixed CLI argument injection
        try Data(#"{"project":"--run-public","policy":{"revision":"rev-1"}}"#.utf8).write(to: publicAudit)
        XCTAssertNil(EngineRecommendationRunner.readPublicAuditHeader(in: engineDir))
    }
}
