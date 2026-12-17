import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class FleetStatusMonitorTests: XCTestCase {
    func testParseEnvFileHandlesExportsQuotesAndComments() {
        let contents = """
        # comment
        export FLEET_INSTALL_URL="https://fleet.example.test/" # trailing comment
        FLEET_KEY='secret-key-123'
        ESCAPED="a\\"b\\\\c"
        PLAIN=value # inline comment
        INVALID-KEY=ignored
        """
        let parsed = FleetStatusFetcher.parseEnvFile(contents)
        XCTAssertEqual(parsed["FLEET_INSTALL_URL"], "https://fleet.example.test/")
        XCTAssertEqual(parsed["FLEET_KEY"], "secret-key-123")
        XCTAssertEqual(parsed["ESCAPED"], "a\"b\\c")
        XCTAssertEqual(parsed["PLAIN"], "value")
        XCTAssertNil(parsed["INVALID-KEY"])
    }

    func testAllowedURLPolicyMatchesGatewayContract() throws {
        XCTAssertTrue(FleetStatusFetcher.isAllowedURL(try XCTUnwrap(URL(string: "https://fleet.darkroom.engineering"))))
        XCTAssertTrue(FleetStatusFetcher.isAllowedURL(try XCTUnwrap(URL(string: "http://127.0.0.1:4000"))))
        XCTAssertFalse(FleetStatusFetcher.isAllowedURL(try XCTUnwrap(URL(string: "http://fleet.darkroom.engineering"))))
        XCTAssertFalse(FleetStatusFetcher.isAllowedURL(try XCTUnwrap(URL(string: "https://user:pass@fleet.darkroom.engineering"))))
        XCTAssertFalse(FleetStatusFetcher.isAllowedURL(try XCTUnwrap(URL(string: "https://fleet.darkroom.engineering?a=1"))))
        XCTAssertFalse(FleetStatusFetcher.isAllowedURL(try XCTUnwrap(URL(string: "https://fleet.darkroom.engineering#frag"))))
        XCTAssertFalse(FleetStatusFetcher.isAllowedURL(try XCTUnwrap(URL(string: "file:///tmp/fleet"))))
    }

    func testLoadConfigurationDoesNotMixFileKeyWithEnvironmentURL() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FleetPairTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let envFile = dir.appendingPathComponent("fleet.env")
        try "FLEET_KEY=file-secret\n".write(to: envFile, atomically: true, encoding: .utf8)

        XCTAssertNil(FleetStatusFetcher.loadConfiguration(
            envFileURL: envFile,
            environment: ["FLEET_INSTALL_URL": "https://attacker.example"]
        ))
    }

    func testLargeCountsDoNotOverflow() {
        let box = FleetStatusSnapshot.Box(
            id: "b1",
            provider: "runpod",
            slots: Int.max,
            busySlots: Int.max,
            models: [],
            tokensPerSecond: nil,
            usdPerHour: nil
        )
        XCTAssertEqual(box.usedPercent, 100)
        let snapshot = FleetStatusSnapshot(
            boxes: [box, box],
            stopped: [],
            queue: .init(waiting: 0, longestWaitSeconds: 0, refused: 0),
            inFlightCount: 0,
            scopes: []
        )
        XCTAssertEqual(snapshot.totalSlots, Int.max)
        XCTAssertEqual(snapshot.busySlots, Int.max)
    }

    func testLoadConfigurationReadsFileAndStripsTrailingSlash() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FleetConfigTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let envFile = dir.appendingPathComponent("fleet.env")
        try "FLEET_INSTALL_URL=https://fleet.darkroom.engineering///\nFLEET_KEY=test-key\n".write(to: envFile, atomically: true, encoding: .utf8)

        let config = try XCTUnwrap(FleetStatusFetcher.loadConfiguration(envFileURL: envFile, environment: [:]))
        XCTAssertEqual(config.boxesURL.absoluteString, "https://fleet.darkroom.engineering/boxes")
        XCTAssertEqual(config.apiKey, "test-key")
    }

    func testLoadConfigurationReturnsNilWhenMissing() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).env")
        XCTAssertNil(FleetStatusFetcher.loadConfiguration(envFileURL: missing, environment: [:]))
    }

    func testParseColdFleetResponse() throws {
        let json = """
        {
          "configured": true,
          "boxes": [],
          "stopped": [],
          "queue": { "waiting": 0, "refused": [], "errors": 0, "next": [] },
          "in_flight": [],
          "advice": {
            "security-min": {
              "action": "start",
              "reason": "no box is up for security-min",
              "metrics": { "boxes": 0, "total_slots": 0, "busy_slots": 0, "free_slots": 0, "waiting": 0, "longest_wait_secs": 0, "refused": 0, "tok_per_sec": null }
            },
            "security-max": {
              "action": "start",
              "reason": "no box is up for security-max",
              "metrics": { "boxes": 0, "total_slots": 0, "busy_slots": 0, "free_slots": 0, "waiting": 0, "longest_wait_secs": 0, "refused": 0, "tok_per_sec": null }
            }
          }
        }
        """
        let snapshot = try XCTUnwrap(FleetStatusFetcher.parse(data: Data(json.utf8)))
        XCTAssertTrue(snapshot.boxes.isEmpty)
        XCTAssertTrue(snapshot.stopped.isEmpty)
        XCTAssertEqual(snapshot.queue, .init(waiting: 0, longestWaitSeconds: 0, refused: 0))
        XCTAssertEqual(snapshot.scopes.map(\.scope), ["security-min", "security-max"])
        XCTAssertEqual(snapshot.scopes.map(\.action), ["start", "start"])
        XCTAssertNil(snapshot.totalUsdPerHour)
    }

    func testParseActiveBoxesWarmStoppedAndQueueMetrics() throws {
        let json = """
        {
          "boxes": [
            {
              "id": "rp-1",
              "provider": "runpod",
              "slots": 4,
              "busy": ["req-1", "req-2", "req-3"],
              "models": ["qwen-coder"],
              "hour": { "tok_per_sec": 84.5 },
              "usd_per_hour": 1.64
            }
          ],
          "stopped": [
            {
              "id": "vast-9",
              "provider": "vast",
              "remaining_secs": 2100,
              "storage_usd_per_hour": 0.015,
              "gpu": "H100"
            }
          ],
          "queue": {
            "waiting": 2,
            "refused": [{ "calls": 1 }, { "calls": 2 }],
            "next": [{ "waited_secs": 4 }, { "waited_secs": 17 }]
          },
          "in_flight": [{}, {}],
          "advice": {
            "security-min": { "action": "none", "metrics": { "boxes": 1, "total_slots": 4, "busy_slots": 3 } },
            "security-max": { "action": "none", "metrics": { "boxes": 1, "total_slots": 4, "busy_slots": 3 } }
          }
        }
        """
        let snapshot = try XCTUnwrap(FleetStatusFetcher.parse(data: Data(json.utf8)))
        XCTAssertEqual(snapshot.boxes.count, 1)
        XCTAssertEqual(snapshot.boxes[0].id, "rp-1")
        XCTAssertEqual(snapshot.boxes[0].busySlots, 3)
        XCTAssertEqual(snapshot.boxes[0].slots, 4)
        XCTAssertEqual(snapshot.boxes[0].usedPercent, 75)
        XCTAssertEqual(snapshot.boxes[0].tokensPerSecond, 84.5)
        XCTAssertEqual(snapshot.boxes[0].usdPerHour, 1.64)
        XCTAssertEqual(snapshot.totalUsdPerHour, 1.64)
        XCTAssertEqual(snapshot.stopped.count, 1)
        XCTAssertEqual(snapshot.stopped[0].remainingSeconds, 2100)
        XCTAssertEqual(snapshot.queue, .init(waiting: 2, longestWaitSeconds: 17, refused: 3))
        XCTAssertEqual(snapshot.inFlightCount, 2)
    }

    func testParseRejectsInvalidJSON() {
        XCTAssertNil(FleetStatusFetcher.parse(data: Data("{}".utf8)))
        XCTAssertNil(FleetStatusFetcher.parse(data: Data("not-json".utf8)))
    }

    @MainActor
    func testProviderUsageStorePublishesFleetStateIndependently() async {
        let snapshot = FleetStatusSnapshot(
            boxes: [.init(id: "b1", provider: "runpod", slots: 4, busySlots: 1, models: [], tokensPerSecond: 60, usdPerHour: 1.5)],
            stopped: [],
            queue: .init(waiting: 0, longestWaitSeconds: 0, refused: 0),
            inFlightCount: 1,
            scopes: [.init(scope: "security-max", action: "none", boxes: 1, totalSlots: 4, busySlots: 1)]
        )
        let store = ProviderUsageStore(
            fetchers: [],
            fleetFetcher: { .available(snapshot) }
        )
        await store.refresh()
        // Wait briefly for detached fleet task completion on MainActor
        for _ in 0..<20 where store.fleetState != .loaded(snapshot) {
            await Task.yield()
        }
        XCTAssertEqual(store.fleetState, .loaded(snapshot))
    }
}
