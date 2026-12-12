import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class AntigravityUsageTests: XCTestCase {
    private static let report = #"""
    {"conversation_id":"","status":"SUCCESS","response":"ignored text\t1%","duration_seconds":0,"num_turns":0,
     "command":{"name":"usage","data":{"description":"x","groups":[
       {"name":"Gemini Models","description":"d","buckets":[
         {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.876259446144104,"reset_time":"2026-12-15T13:45:20Z"},
         {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.51356440782547,"reset_time":"2026-12-08T18:45:20Z"}]},
       {"name":"Claude and GPT models","buckets":[
         {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
         {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """#

    private func parse(_ json: String) -> ProviderUsageResult {
        AntigravityUsageParser.parse(data: Data(json.utf8))
    }

    private func snapshot(_ json: String, file: StaticString = #filePath, line: UInt = #line) throws -> ProviderUsageSnapshot {
        guard case let .available(snapshot) = parse(json) else {
            XCTFail("Expected an available Antigravity snapshot", file: file, line: line)
            throw CancellationError()
        }
        return snapshot
    }

    func testEngineSeparatesSharedThirdPartyAndGeminiQuotaPools() throws {
        let started = Date()
        let snapshot = try snapshot(Self.report.replacingOccurrences(of: "2026-", with: "2099-"))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(snapshot.observedAt), started)
        let readings = EngineCapacityExport(snapshots: [snapshot], now: Date()).capacity
        XCTAssertEqual(readings.map(\.pool), ["agy-claude", "agy-gemini"])
        XCTAssertEqual(readings.map(\.remaining), [100, 51])
        XCTAssertEqual(readings.map(\.account), ["current", "current"])
    }

    func testEngineRequiresMatchingAntigravityWindowIDsAndDurations() throws {
        for (id, sibling) in [("5h", "weekly"), ("weekly", "5h")] {
            for reported in ["daily", sibling] {
                let json = #"""
                {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
                  {"name":"Gemini Models","buckets":[
                    {"id":"gemini-\#(id)","name":"Other","window":"\#(reported)","remaining_fraction":0.1,"reset_time":"2099-12-15T13:45:20Z"},
                    {"id":"gemini-\#(sibling)","window":"\#(sibling)","remaining_fraction":0.8,"reset_time":"2099-12-15T13:45:20Z"}]},
                  {"name":"Claude and GPT models","buckets":[
                    {"id":"3p-\#(id)","name":"Other","window":"\#(reported)","remaining_fraction":0.2,"reset_time":"2099-12-15T13:45:20Z"},
                    {"id":"3p-\#(sibling)","window":"\#(sibling)","remaining_fraction":0.6,"reset_time":"2099-12-15T13:45:20Z"}]}
                ]}}}
                """#
                let snapshot = try snapshot(json)
                XCTAssertEqual(snapshot.windows.count, 4)
                let readings = EngineCapacityExport(snapshots: [snapshot], now: Date()).capacity
                XCTAssertEqual(readings.map(\.pool), ["agy-claude", "agy-gemini"])
                XCTAssertEqual(readings.map(\.remaining), [60, 80], "\(id) reported as \(reported)")
            }
        }
    }

    func testEngineOmitsMalformedResetTimesWithoutHidingDisplayedUsage() throws {
        let live = Self.report.replacingOccurrences(of: "2026-", with: "2099-")
        for report in [
            live.replacingOccurrences(of: "2099-12-08T18:45:20Z", with: "malformed"),
            live.replacingOccurrences(of: "1970-01-01T00:00:00Z", with: "malformed"),
            live.replacingOccurrences(of: "2099-12-08T18:45:20Z", with: "1970-01-01T00:00:00Z"),
            live.replacingOccurrences(of: "18:45:20Z", with: "18:45:20Zjunk"),
            live.replacingOccurrences(of: "0.51356440782547", with: "1.4"),
            live.replacingOccurrences(of: "0.51356440782547", with: "-0.2"),
        ] {
            let snapshot = try snapshot(report)
            XCTAssertEqual(snapshot.windows.count, 4)
            XCTAssertNil(snapshot.observedAt)
            XCTAssertTrue(EngineCapacityExport(snapshots: [snapshot], now: Date()).capacity.isEmpty)
        }
    }

    func testTwoGroupsBecomeFourWindowsWithTheGroupInTheLabel() throws {
        let snapshot = try snapshot(Self.report)

        XCTAssertEqual(snapshot.provider, .antigravity)
        XCTAssertEqual(
            snapshot.windows.map(\.id),
            ["antigravity.gemini-weekly", "antigravity.gemini-5h", "antigravity.3p-weekly", "antigravity.3p-5h"]
        )
        XCTAssertEqual(
            snapshot.windows.map(\.label),
            ["Gemini · Weekly", "Gemini · 5h", "Claude and GPT · Weekly", "Claude and GPT · 5h"]
        )
        XCTAssertEqual(snapshot.windows.map(\.durationMinutes), [10_080, 300, 10_080, 300])
    }

    func testUsedPercentIsTheRoundedComplementOfTheRemainingFraction() throws {
        let snapshot = try snapshot(Self.report)
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [12, 49, 0, 0])
    }

    func testEpochResetMeansNoResetDate() throws {
        let snapshot = try snapshot(Self.report)
        XCTAssertEqual(snapshot.windows[0].resetsAt?.timeIntervalSince1970, 1_797_342_320)
        XCTAssertEqual(snapshot.windows[1].resetsAt?.timeIntervalSince1970, 1_796_755_520)
        XCTAssertNil(snapshot.windows[2].resetsAt)
        XCTAssertNil(snapshot.windows[3].resetsAt)
    }

    func testRemainingFractionOutsideTheUnitRangeIsClamped() throws {
        let json = #"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"A","buckets":[
          {"id":"a","window":"5h","remaining_fraction":1.4,"reset_time":"2026-12-08T18:45:20Z"},
          {"id":"b","window":"weekly","remaining_fraction":-0.2,"reset_time":"2026-12-08T18:45:20Z"}]}]}}}
        """#
        XCTAssertEqual(try snapshot(json).windows.map(\.usedPercent), [0, 100])
    }

    func testUnknownWindowKindKeepsTheBucketNameAndNoDuration() throws {
        let json = #"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"A Models","buckets":[
          {"id":"a","name":"Daily Limit","window":"daily","remaining_fraction":0.5,"reset_time":"2026-12-08T18:45:20Z"}]}]}}}
        """#
        let window = try XCTUnwrap(snapshot(json).windows.first)
        XCTAssertEqual(window.label, "A · Daily Limit")
        XCTAssertNil(window.durationMinutes)
    }

    func testGroupLabelDropsATrailingModels() {
        XCTAssertEqual(AntigravityUsageParser.shortGroupLabel("Gemini Models"), "Gemini")
        XCTAssertEqual(AntigravityUsageParser.shortGroupLabel("Claude and GPT models"), "Claude and GPT")
        XCTAssertEqual(AntigravityUsageParser.shortGroupLabel("Models"), "Models")
        XCTAssertEqual(AntigravityUsageParser.shortGroupLabel("Premium"), "Premium")
    }

    func testReportsThatAreNotASuccessfulUsageReportAreUnavailable() {
        let bucket = #"{"id":"a","window":"5h","remaining_fraction":0.5,"reset_time":"2026-12-08T18:45:20Z"}"#
        let cases = [
            "not json",
            "[]",
            #"{"status":"ERROR","command":{"name":"usage","data":{"groups":[{"name":"A","buckets":[\#(bucket)]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"help","data":{"groups":[{"name":"A","buckets":[\#(bucket)]}]}}}"#,
            #"{"status":"SUCCESS","response":"Gemini\t88%"}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"A","buckets":[]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[\#(bucket)]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"A","buckets":[{"id":"a","window":"5h"}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"A","buckets":[\#(bucket),\#(bucket)]}]}}}"#,
        ]
        for json in cases {
            XCTAssertEqual(parse(json), .unavailable(.antigravity), json)
        }
    }

    func testFetcherRunsAgyInPrintModeWithAGuardedEnvironment() async throws {
        let fake = try FakeAgy.make(body: """
        case "$(command -v open)" in */programa-agy-usage-*/bin/open) ;; *) echo '{}'; exit 0 ;; esac
        case "$(command -v xdg-open)" in */programa-agy-usage-*/bin/xdg-open) ;; *) echo '{}'; exit 0 ;; esac
        "$BROWSER" && { echo '{}'; exit 0; }
        [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = "true" ] || { echo '{}'; exit 0; }
        [ "$*" = "-p /usage --output-format json" ] || { echo '{}'; exit 0; }
        print_working_directory
        cat <<'JSON'
        \(Self.report)
        JSON
        """)
        addTeardownBlock { try? FileManager.default.removeItem(at: fake.directoryURL) }

        let result = await AntigravityProviderUsageFetcher.fetchForTesting(executableURL: fake.executableURL, timeout: 5)

        guard case let .available(snapshot) = result else {
            return XCTFail("A guarded run of the report command must produce usage, got \(result)")
        }
        XCTAssertEqual(snapshot.windows.count, 4)
        let workingDirectory = try String(contentsOf: fake.workingDirectoryLogURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(workingDirectory.isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: workingDirectory),
            "The private working directory must be removed after the run"
        )
    }

    func testFetcherReportsAHungCommandAsAFailureAfterTheTimeout() async throws {
        let fake = try FakeAgy.make(body: "exec sleep 30")
        addTeardownBlock { try? FileManager.default.removeItem(at: fake.directoryURL) }
        let clock = ContinuousClock()
        let startedAt = clock.now

        let result = await AntigravityProviderUsageFetcher.fetchForTesting(executableURL: fake.executableURL, timeout: 0.5)

        guard case .failed(.antigravity, let message) = result else {
            return XCTFail("A command that never answers must fail, got \(result)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertLessThan(startedAt.duration(to: clock.now), .seconds(3))
    }

    func testFetcherTreatsANonSuccessReportAsUnavailable() async throws {
        let fake = try FakeAgy.make(body: #"echo '{"status":"ERROR","response":"please sign in"}'; exit 1"#)
        addTeardownBlock { try? FileManager.default.removeItem(at: fake.directoryURL) }

        let result = await AntigravityProviderUsageFetcher.fetchForTesting(executableURL: fake.executableURL, timeout: 5)

        XCTAssertEqual(result, .unavailable(.antigravity))
    }
}

private struct FakeAgy {
    let directoryURL: URL
    let executableURL: URL
    let workingDirectoryLogURL: URL

    static func make(body: String) throws -> Self {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-fake-agy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)
        let executableURL = directoryURL.appendingPathComponent("agy")
        let logURL = directoryURL.appendingPathComponent("cwd.log")
        let script = """
        #!/bin/sh
        print_working_directory() { pwd -P > '\(logURL.path)'; }
        \(body)
        """
        try Data(script.utf8).write(to: executableURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executableURL.path)
        return Self(directoryURL: directoryURL, executableURL: executableURL, workingDirectoryLogURL: logURL)
    }
}
