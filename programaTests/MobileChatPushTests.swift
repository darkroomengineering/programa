import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// A phone that reconnects hears only about the topics that changed since the last frame it saw, and every topic
/// when the Mac cannot tell what it missed.
final class MobileChatPushTests: XCTestCase {
    private final class DroppingDefaults: UserDefaults {
        var dropWrites = false
        var failSync = false
        private var cached: Data?

        override func set(_ value: Any?, forKey key: String) {
            if dropWrites { cached = value as? Data; return }
            cached = nil
            super.set(value, forKey: key)
        }

        override func data(forKey key: String) -> Data? { cached ?? super.data(forKey: key) }
        override func synchronize() -> Bool { !failSync && super.synchronize() }
    }

    private func accessDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
        return directory
    }

    @MainActor
    func testInterruptedPhoneRequiresLocalReviewAndPreservesSavedPermissions() async throws {
        let suiteName = "com.darkroom.programa.tests.interrupted.\(UUID())"
        let suite = try XCTUnwrap(DroppingDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let directory = accessDirectory()
        let phone = MobileChatPairing(peerID: "peer", name: "Phone", enrollmentID: UUID())
        let host = StubMobileChatHost()
        let key = "mobileChatCompanion.configuration"
        let saved = """
        {"enabled":true,"repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"}}
        """
        suite.set(Data(saved.utf8), forKey: key)
        func launch() -> MobileChatCompanionModel {
            MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        }
        func interrupt() {
            let model = launch()
            model.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
            model.viewWorkspaces = true
            model.controlWorkspaces = true
            model.shareGlobalChat = true
            model.shareBrowserControl = true
            suite.dropWrites = true
            model.shareGlobalChat = false
            model.controlWorkspaces = false
            XCTAssertTrue(model.needsSaveRetry)
            XCTAssertFalse(model.shareBrowserControl)
            suite.dropWrites = false
            // Drop the entire model without the normal termination callback.
        }
        interrupt()
        let paused = launch()
        guard case .reviewRequired(let first) = paused.service else { return XCTFail("no review") }
        XCTAssertEqual(paused.savedPermissions.count, 4)
        XCTAssertEqual(paused.savedTaskPaths, ["/test/repo"])
        XCTAssertFalse(paused.canChangeTaskAccess)
        XCTAssertFalse(paused.viewWorkspaces)
        XCTAssertFalse(paused.controlWorkspaces)
        XCTAssertFalse(paused.shareGlobalChat)
        XCTAssertFalse(paused.shareBrowserControl)
        XCTAssertTrue(paused.taskRepositories.isEmpty)
        let checkout = try XCTUnwrap(paused.checkout)
        guard case .busy? = paused.taskGrantRefusal(checkout) else { return XCTFail("existing grant exposed") }
        guard case .refused(.busy) = await paused.grantTaskRepository(checkout) else { return XCTFail("grant not blocked") }
        paused.retrySave()
        paused.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertFalse(paused.hasPairedPhone)
        paused.simulateExitForTesting()

        let reviewed = launch()
        guard case .reviewRequired(let second) = reviewed.service else { return XCTFail("quit approved access") }
        XCTAssertFalse(reviewed.reviewAccess(first, choice: .resume))
        XCTAssertTrue(reviewed.reviewAccess(second, choice: .resume))
        XCTAssertFalse(reviewed.reviewAccess(second, choice: .resume))
        reviewed.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertTrue(reviewed.viewWorkspaces)
        XCTAssertTrue(reviewed.controlWorkspaces)
        XCTAssertTrue(reviewed.shareGlobalChat)
        XCTAssertTrue(reviewed.shareBrowserControl)
        reviewed.simulateExitForTesting()

        let clean = launch()
        clean.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertTrue(clean.viewWorkspaces)
        XCTAssertTrue(clean.controlWorkspaces)
        XCTAssertTrue(clean.shareGlobalChat)
        XCTAssertTrue(clean.shareBrowserControl)
    }

    @MainActor
    func testRawTerminalStreamIsOffUntilSwitchedOnForThisPhone() async throws {
        let suiteName = "com.darkroom.programa.tests.stream.\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let directory = accessDirectory()
        let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        let host = StubMobileChatHost()
        func pair() {
            model.attachRunningConnectionForTesting(
                host: host, enrollment: .paired(MobileChatPairing(peerID: "peer", name: "Phone", enrollmentID: UUID()))
            )
        }
        func waitForEnds(_ count: Int) async {
            for _ in 0..<200 {
                if await host.streamsEnded == count { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("the running stream was not cut off")
        }

        model.streamTerminals = true
        XCTAssertFalse(model.streamTerminals, "no phone")
        pair()
        XCTAssertFalse(model.streamTerminals, "a new pairing starts with it off")
        model.streamTerminals = true
        XCTAssertFalse(model.streamTerminals, "needs View Workspaces")
        model.viewWorkspaces = true
        XCTAssertFalse(model.streamTerminals)
        model.streamTerminals = true
        XCTAssertTrue(model.streamTerminals)

        model.shareGlobalChat = true
        XCTAssertTrue(model.streamTerminals)
        let untouched = await host.streamsEnded
        XCTAssertEqual(untouched, 0)
        model.streamTerminals = false
        XCTAssertFalse(model.streamTerminals)
        await waitForEnds(1)

        model.streamTerminals = true
        model.viewWorkspaces = false
        await waitForEnds(2)
        model.viewWorkspaces = true
        XCTAssertFalse(model.streamTerminals, "View Workspaces does not bring it back")

        model.streamTerminals = true
        pair()
        XCTAssertFalse(model.streamTerminals, "another pairing")
    }

    @MainActor
    func testPendingSaveAndFailedReviewDoNotApproveTheNextLaunch() throws {
        let suiteName = "com.darkroom.programa.tests.pending.\(UUID())"
        let suite = try XCTUnwrap(DroppingDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let directory = accessDirectory()
        func launch() -> MobileChatCompanionModel {
            MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        }
        let phone = MobileChatPairing(peerID: "peer", name: "Phone", enrollmentID: UUID())
        let host = StubMobileChatHost()
        let model = launch()
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        model.viewWorkspaces = true
        suite.dropWrites = true
        model.shareGlobalChat = true
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertTrue(model.needsSaveRetry)
        model.simulateExitForTesting()
        let paused = launch()
        guard case .reviewRequired(let first) = paused.service else { return XCTFail("pending write approved") }
        XCTAssertEqual(paused.savedPermissions.count, 1)
        XCTAssertFalse(paused.reviewAccess(first, choice: .resume))
        guard case .unavailable = paused.service else { return XCTFail("review write lost") }
        suite.dropWrites = false
        paused.loadSession()
        guard case .reviewRequired(let retry) = paused.service else { return XCTFail("retry approved access") }
        XCTAssertTrue(paused.reviewAccess(retry, choice: .clear))
        XCTAssertFalse(paused.isOptedIn)
        paused.simulateExitForTesting()
        let fresh = launch()
        fresh.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertFalse(fresh.viewWorkspaces)
        XCTAssertFalse(fresh.controlWorkspaces)
        XCTAssertFalse(fresh.shareGlobalChat)
    }

    @MainActor
    func testOnlyTheOwningSessionCanRestoreItsExactSavedSettings() throws {
        let suiteName = "com.darkroom.programa.tests.owner.\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let directory = accessDirectory()
        func launch() -> MobileChatCompanionModel {
            MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        }
        let phone = MobileChatPairing(peerID: "peer", name: "Phone", enrollmentID: UUID())
        let host = StubMobileChatHost()
        let key = "mobileChatCompanion.configuration"
        let owner = launch()
        owner.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        owner.shareGlobalChat = true
        let old = try XCTUnwrap(suite.data(forKey: key))
        let other = launch()
        guard case .unavailable = other.service else { return XCTFail("second owner") }
        other.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertFalse(other.hasPairedPhone)
        owner.shareGlobalChat = false
        owner.willTerminate()
        other.loadSession()
        guard case .unavailable = other.service else { return XCTFail("shutdown unlocked the host") }
        owner.simulateExitForTesting()
        suite.set(old, forKey: key)
        other.loadSession()
        guard case .reviewRequired(let id) = other.service else { return XCTFail("restored obsolete settings") }
        suite.set(Data("invalid".utf8), forKey: key)
        XCTAssertFalse(other.reviewAccess(id, choice: .resume))
        other.loadSession()
        guard case .unavailable = other.service else { return XCTFail("accepted corrupt defaults") }
        XCTAssertEqual(suite.data(forKey: key), Data("invalid".utf8))
        suite.set(old, forKey: key)
        let missing = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: nil)
        guard case .unavailable = missing.service else { return XCTFail("missing storage") }
        try FileManager.default.removeItem(at: directory.appendingPathComponent("session"))
        let lost = launch()
        guard case .reviewRequired = lost.service else { return XCTFail("missing receipt accepted") }
    }

    @MainActor
    func testDisabledOrMissingSettingsNeverMigrateLegacyPermissions() throws {
        for disabled in [true, false] {
            let suiteName = "com.darkroom.programa.tests.disabled.\(UUID())"
            let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { suite.removePersistentDomain(forName: suiteName) }
            let directory = accessDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let marker = directory.appendingPathComponent("session")
            XCTAssertTrue(FileManager.default.createFile(atPath: marker.path, contents: Data(),
                                                         attributes: [.posixPermissions: 0o600]))
            if disabled {
                let saved = """
                {"enabled":false,"repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"},
                 "shareGlobalChat":true,"shareOpenWorkspaces":true,"shareTerminalControl":true}
                """
                suite.set(Data(saved.utf8), forKey: "mobileChatCompanion.configuration")
            }
            let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
            let legacy = MobileChatPairing(peerID: "peer", name: "Phone", enrollmentID: nil)
            model.attachRunningConnectionForTesting(host: StubMobileChatHost(), enrollment: .paired(legacy))
            XCTAssertTrue(model.hasPairedPhone)
            XCTAssertFalse(model.viewWorkspaces)
            XCTAssertFalse(model.controlWorkspaces)
            XCTAssertFalse(model.shareGlobalChat)
        }
    }

    @MainActor
    func testLegacyConfigurationMigratesToThreeTierPermissions() throws {
        let key = "mobileChatCompanion.configuration"
        let host = StubMobileChatHost()

        // Case 1: shareOpenWorkspaces only -> viewWorkspaces = true, controlWorkspaces = false, shareGlobalChat = false.
        do {
            let suiteName = "com.darkroom.programa.tests.migrate1.\(UUID())"
            let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { suite.removePersistentDomain(forName: suiteName) }
            let directory = accessDirectory()
            let legacy = """
            {"enabled":true,"shareOpenWorkspaces":true,"shareGlobalChat":false,"shareTerminalControl":false}
            """
            suite.set(Data(legacy.utf8), forKey: key)
            let phone = MobileChatPairing(peerID: "key", name: "Phone", enrollmentID: nil)
            let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
            model.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
            XCTAssertTrue(model.viewWorkspaces)
            XCTAssertFalse(model.controlWorkspaces)
            XCTAssertFalse(model.shareGlobalChat)
        }

        // Case 2: shareGlobalChat + shareTerminalControl -> viewWorkspaces = true, controlWorkspaces = true, shareGlobalChat = true.
        do {
            let suiteName = "com.darkroom.programa.tests.migrate2.\(UUID())"
            let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { suite.removePersistentDomain(forName: suiteName) }
            let directory = accessDirectory()
            let legacy = """
            {"enabled":true,"shareOpenWorkspaces":false,"shareGlobalChat":true,"shareTerminalControl":true,"shareBrowserControl":true}
            """
            suite.set(Data(legacy.utf8), forKey: key)
            let phone = MobileChatPairing(peerID: "key", name: "Phone", enrollmentID: nil)
            let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
            model.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
            XCTAssertTrue(model.viewWorkspaces)
            XCTAssertTrue(model.controlWorkspaces)
            XCTAssertTrue(model.shareGlobalChat)
            XCTAssertFalse(model.shareBrowserControl)
        }

        // Case 3: fresh pairing (pairing.id != pairingID) resets ALL permissions to false.
        do {
            let suiteName = "com.darkroom.programa.tests.migrate3.\(UUID())"
            let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { suite.removePersistentDomain(forName: suiteName) }
            let directory = accessDirectory()
            let legacy = """
            {"enabled":true,"shareOpenWorkspaces":true,"shareGlobalChat":true,"shareTerminalControl":true}
            """
            suite.set(Data(legacy.utf8), forKey: key)
            let freshPairing = MobileChatPairing(peerID: "key", name: "New Phone", enrollmentID: UUID())
            let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
            model.attachRunningConnectionForTesting(host: host, enrollment: .paired(freshPairing))
            XCTAssertFalse(model.viewWorkspaces)
            XCTAssertFalse(model.controlWorkspaces)
            XCTAssertFalse(model.shareGlobalChat)
            XCTAssertFalse(model.shareBrowserControl)
        }
    }

    @MainActor
    func testReadFailureAndCleanQuitBeforeHostStartupPreserveSavedChoices() throws {
        let suiteName = "com.darkroom.programa.tests.late.\(UUID())"
        let suite = try XCTUnwrap(DroppingDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let directory = accessDirectory()
        func launch() -> MobileChatCompanionModel {
            MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        }
        let phone = MobileChatPairing(peerID: "peer", name: "Phone", enrollmentID: UUID())
        let host = StubMobileChatHost()
        let key = "mobileChatCompanion.configuration"
        let model = launch()
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        model.shareGlobalChat = true
        model.simulateExitForTesting()
        let saved = try XCTUnwrap(suite.data(forKey: key))

        suite.failSync = true
        let waiting = launch()
        guard case .unavailable = waiting.service else { return XCTFail("failed flush accepted") }
        suite.failSync = false
        waiting.loadSession()
        guard case .stopped = waiting.service else { return XCTFail("clean receipt lost") }
        waiting.simulateExitForTesting()
        let clean = launch()
        clean.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertTrue(clean.shareGlobalChat)
        clean.simulateExitForTesting()

        suite.removeObject(forKey: key)
        let empty = launch()
        suite.set(saved, forKey: key)
        empty.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        guard case .unavailable = empty.service else { return XCTFail("overwrote settings after a missed read") }
        XCTAssertFalse(empty.hasPairedPhone)
        XCTAssertEqual(suite.persistentDomain(forName: suiteName)?[key] as? Data, saved)
        empty.loadSession()
        guard case .reviewRequired = empty.service else { return XCTFail("mismatched settings resumed") }
    }

    @MainActor
    func testMacAwakeStatusTracksTheSettingAndHeldAssertion() {
        let releaseTask = Task<Void, Never> {}
        XCTAssertEqual(MacAwakeKeeper.State(enabled: false).status, .off)
        XCTAssertEqual(MacAwakeKeeper.State(enabled: true).status, .canSleep)
        XCTAssertEqual(MacAwakeKeeper.State.holding(1).status, .keepingAwake)
        XCTAssertEqual(MacAwakeKeeper.State.releasing(1, releaseTask).status, .keepingAwake)
    }

    func testMacAwakeStatusRoundTripsInListPushes() throws {
        for status in [MacAwakeStatus.keepingAwake, .canSleep, .off] {
            let snapshot = MobileChatSnapshot(repositories: [], jobs: [], macAwakeStatus: status)
            let push = MobileChatPush(epoch: UUID(), sequence: 1, topic: .list, response: .snapshot(snapshot))
            let data = try JSONEncoder().encode(push)
            let decoded = try JSONDecoder().decode(MobileChatPush.self, from: data)
            guard case let .snapshot(value)? = decoded.response else { return XCTFail("Missing list snapshot") }
            XCTAssertEqual(value.macAwakeStatus, status)
        }
    }

    func testListSnapshotWithoutMacAwakeStatusLeavesItUnknown() throws {
        let data = Data(#"{"snapshot":{"_0":{"repositories":[],"jobs":[],"supportsPush":true}}}"#.utf8)
        let response = try JSONDecoder().decode(MobileChatResponse.self, from: data)
        guard case let .snapshot(snapshot) = response else { return XCTFail("Missing list snapshot") }
        XCTAssertNil(snapshot.macAwakeStatus)
        XCTAssertEqual(snapshot.supportsPush, true)
    }

    func testOlderPhoneCanReadListSnapshotWithMacAwakeStatus() throws {
        struct LegacySnapshot: Decodable {
            let repositories: [MobileChatRepository]
            let jobs: [MobileChatJob]
            let supportsPush: Bool?
        }
        let snapshot = MobileChatSnapshot(repositories: [], jobs: [], supportsPush: true, macAwakeStatus: .off)
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(LegacySnapshot.self, from: data)
        XCTAssertEqual(decoded.supportsPush, true)
    }

    private func ring(recording batches: [Set<MobileChatPush.Topic>]) -> MobileChatChangeRing {
        var ring = MobileChatChangeRing()
        for batch in batches { _ = ring.record(batch) }
        return ring
    }

    func testRecordingStampsEachTopicWithTheNextSequence() {
        var ring = MobileChatChangeRing()
        XCTAssertEqual(ring.record([.list]), [.list: 1])
        XCTAssertEqual(ring.record([.global, .list, .workspaces]), [.global: 2, .list: 3, .workspaces: 4])
        XCTAssertEqual(ring.head, 4)
    }

    func testAPhoneThatSawEverythingHearsNothing() {
        let ring = ring(recording: [[.list], [.global], [.workspaces]])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: ring.head), [:])
    }

    func testAPhoneHearsOnlyTheTopicsThatChangedAfterItsSequence() {
        let ring = ring(recording: [[.list], [.global], [.workspaces]])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: 1), [.global: 2, .workspaces: 3])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: 0), [.list: 1, .global: 2, .workspaces: 3])
    }

    func testAPhoneFromAnotherEpochOrWithNoCursorGetsEveryTopic() {
        let ring = ring(recording: [[.list], [.global]])
        let everything: [MobileChatPush.Topic: Int64] = [.list: 2, .global: 2, .workspaces: 2]
        XCTAssertEqual(ring.changes(epoch: UUID(), after: 1), everything)
        XCTAssertEqual(ring.changes(epoch: nil, after: 1), everything)
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: nil), everything)
    }

    func testAPhoneAheadOfTheHeadGetsEveryTopic() {
        let ring = ring(recording: [[.list]])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: 9), [.list: 1, .global: 1, .workspaces: 1])
    }

    func testAPhoneBehindTheOldestKeptChangeGetsEveryTopic() {
        var ring = MobileChatChangeRing()
        for _ in 0..<(MobileChatChangeRing.capacity + 10) { _ = ring.record([.list]) }
        let head = ring.head
        let oldest = head - Int64(MobileChatChangeRing.capacity)
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: oldest), [.list: head])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: oldest - 1), [.list: head, .global: head, .workspaces: head])
    }

    func testANoteReachesTheAttachedSubscriptionOnceAfterCoalescing() async throws {
        let signal = MobileChatChangeSignal.shared
        let subscription = MobileChatSubscription()
        let attachment = signal.attach(epoch: nil, after: nil) { subscription.mark($0, head: $1) }
        defer { signal.detach(attachment.token) }
        _ = subscription.take()
        signal.note(.list)
        signal.note(.list)
        signal.note(.workspaces)
        signal.note(.global)
        var iterator = subscription.wake.makeAsyncIterator()
        _ = await iterator.next()
        let taken = subscription.take()
        XCTAssertEqual(Set(taken.changes.keys), [.list, .workspaces, .global])
        XCTAssertGreaterThan(taken.head, attachment.head)
    }

    @MainActor
    func testPairingStartsWithNoAccessAndIndependentChoicesEmitChangeSignals() async throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        var model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        let connectionID = UUID()
        let host = StubMobileChatHost()
        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .unpaired)

        XCTAssertFalse(model.hasPairedPhone)
        model.viewWorkspaces = true
        model.controlWorkspaces = true
        model.shareGlobalChat = true
        XCTAssertFalse(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)

        let signal = MobileChatChangeSignal.shared
        let subscription = MobileChatSubscription()
        let attachment = signal.attach(epoch: nil, after: nil) { subscription.mark($0, head: $1) }
        defer { signal.detach(attachment.token) }
        _ = subscription.take()

        let pairing = MobileChatPairing(peerID: "key", name: "Pixel 9", enrollmentID: UUID())
        model.deviceChanged(pairing, serviceID: connectionID)
        XCTAssertTrue(model.hasPairedPhone)
        XCTAssertFalse(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertTrue(model.taskRepositories.isEmpty)

        // Control requires View Workspaces.
        model.controlWorkspaces = true
        XCTAssertFalse(model.controlWorkspaces)
        // Global Chat is independent of View/Control Workspaces.
        model.shareGlobalChat = true
        XCTAssertTrue(model.shareGlobalChat)
        XCTAssertFalse(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)

        model.viewWorkspaces = true
        XCTAssertFalse(model.controlWorkspaces)
        model.controlWorkspaces = true
        model.deviceChanged(pairing, serviceID: connectionID)
        XCTAssertTrue(model.viewWorkspaces)
        XCTAssertTrue(model.controlWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)

        var iterator = subscription.wake.makeAsyncIterator()
        _ = await iterator.next()
        let taken = subscription.take()
        XCTAssertEqual(Set(taken.changes.keys), [.list, .workspaces, .global])
        XCTAssertGreaterThan(taken.head, attachment.head)

        // Persisted flags survive reload.
        model.simulateExitForTesting()
        model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .paired(pairing))
        XCTAssertTrue(model.viewWorkspaces)
        XCTAssertTrue(model.controlWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)

        // Turning off View Workspaces clears Control Workspaces without affecting Global Chat.
        model.viewWorkspaces = false
        XCTAssertFalse(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)
        model.viewWorkspaces = true
        XCTAssertFalse(model.controlWorkspaces)
        model.shareGlobalChat = false
        model.viewWorkspaces = false
        _ = await iterator.next()
        let afterDisable = subscription.take()
        XCTAssertEqual(Set(afterDisable.changes.keys), [.list, .workspaces, .global])

        model.deviceChanged(pairing, serviceID: connectionID)
        XCTAssertFalse(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
    }

    @MainActor
    func testBrowserControlNeedsItsOwnGrantAndExpiresWithThePairingOrPrerequisites() async throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.browser-grants.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let key = "mobileChatCompanion.configuration"
        let legacy = """
        {"enabled":true,"shareGlobalChat":true,"shareTerminalControl":true,
         "repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"}}
        """
        suite.set(Data(legacy.utf8), forKey: key)
        let phone = MobileChatPairing(peerID: "key", name: "Phone", enrollmentID: nil)
        let host = StubMobileChatHost()
        var model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertTrue(model.canShareBrowserControl)
        XCTAssertFalse(model.shareBrowserControl)
        model.shareBrowserControl = true
        XCTAssertTrue(model.shareBrowserControl)
        let saved = try XCTUnwrap(suite.data(forKey: key))
        model.simulateExitForTesting()
        model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertTrue(model.shareBrowserControl)
        model.shareBrowserControl = false
        XCTAssertTrue(model.controlWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)
        XCTAssertFalse(model.shareBrowserControl)
        for keyPath in [\MobileChatCompanionModel.viewWorkspaces, \.controlWorkspaces, \.shareGlobalChat] {
            model.shareBrowserControl = true
            XCTAssertTrue(model.shareBrowserControl)
            model[keyPath: keyPath] = false
            XCTAssertFalse(model.shareBrowserControl)
            model.shareBrowserControl = true
            model.viewWorkspaces = true
            model.controlWorkspaces = true
            model.shareGlobalChat = true
            XCTAssertTrue(model.canShareBrowserControl)
            XCTAssertFalse(model.shareBrowserControl)
        }
        model.shareBrowserControl = true
        await model.revoke()
        XCTAssertFalse(model.shareBrowserControl)
        model.simulateExitForTesting()
        suite.set(saved, forKey: key)
        let replacement = MobileChatPairing(peerID: "key", name: "Phone", enrollmentID: UUID())
        let stale = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        guard case .reviewRequired(let review) = stale.service else { return XCTFail("obsolete settings accepted") }
        XCTAssertTrue(stale.reviewAccess(review, choice: .resume))
        stale.attachRunningConnectionForTesting(host: host, enrollment: .paired(replacement))
        XCTAssertFalse(stale.shareBrowserControl)
        stale.viewWorkspaces = true
        stale.controlWorkspaces = true
        stale.shareGlobalChat = true
        XCTAssertFalse(stale.shareBrowserControl)
    }

    @MainActor
    func testExistingPhoneKeepsIndependentChoicesButReplacementCannotInheritThem() async throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion-grants.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let key = "mobileChatCompanion.configuration"
        let legacy = """
        {"enabled":true,"shareGlobalChat":true,"shareOpenWorkspaces":false,"shareTerminalControl":false,
         "repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"}}
        """
        suite.set(Data(legacy.utf8), forKey: key)
        let host = StubMobileChatHost()
        let existing = MobileChatPairing(peerID: "key", name: "Pixel 9", enrollmentID: nil)
        let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)
        let serviceID = UUID()
        model.attachRunningConnectionForTesting(id: serviceID, host: host, enrollment: .paired(existing))
        XCTAssertTrue(model.shareGlobalChat)
        XCTAssertTrue(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)
        let replacement = MobileChatPairing(peerID: "key", name: existing.name, enrollmentID: UUID())
        let saved = try XCTUnwrap(suite.data(forKey: key))
        await model.revoke()
        XCTAssertFalse(model.hasPairedPhone)
        XCTAssertEqual(model.taskRepositories.count, 1)
        model.deviceChanged(replacement, serviceID: serviceID)
        XCTAssertFalse(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        model.viewWorkspaces = true
        model.controlWorkspaces = true
        model.shareGlobalChat = true
        XCTAssertTrue(model.viewWorkspaces)
        XCTAssertTrue(model.controlWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)

        // Restoring obsolete defaults cannot confer access on the new Keychain enrollment.
        model.simulateExitForTesting()
        suite.set(saved, forKey: key)
        let stale = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        guard case .reviewRequired(let review) = stale.service else { return XCTFail("obsolete settings accepted") }
        XCTAssertTrue(stale.reviewAccess(review, choice: .resume))
        stale.attachRunningConnectionForTesting(host: host, enrollment: .paired(replacement))
        XCTAssertFalse(stale.viewWorkspaces)
        XCTAssertFalse(stale.controlWorkspaces)
        XCTAssertFalse(stale.shareGlobalChat)
    }

    @MainActor
    func testRemovingTheLastRepositoryAndWorkspaceScopePersistAcrossRestart() async throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion-last.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let host = StubMobileChatHost()
        let pairing = MobileChatPairing(peerID: "key", name: "iPhone", enrollmentID: UUID())
        let key = "mobileChatCompanion.configuration"
        let saved = """
        {"enabled":true,"repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"}}
        """
        suite.set(Data(saved.utf8), forKey: key)
        let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        XCTAssertEqual(model.workspaceScope, .allowedFolders)
        model.workspaceScope = .developerAndOpenWorkspaces
        model.shareGlobalChat = true
        model.simulateExitForTesting()

        let relaunched = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        relaunched.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        XCTAssertEqual(relaunched.workspaceScope, .developerAndOpenWorkspaces)
        XCTAssertTrue(relaunched.shareGlobalChat)
        XCTAssertFalse(relaunched.viewWorkspaces)
        await relaunched.removeAllRepositories()
        XCTAssertTrue(relaunched.shareGlobalChat)
        relaunched.simulateExitForTesting()

        let restarted = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        restarted.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        XCTAssertNil(restarted.checkout)
        XCTAssertTrue(restarted.taskRepositories.isEmpty)
        XCTAssertTrue(restarted.shareGlobalChat)
        XCTAssertEqual(restarted.workspaceScope, .developerAndOpenWorkspaces)
    }

    @MainActor
    func testGlobalProviderPermissionExpiresForAllPendingLaunches() async {
        let permission = GlobalProviderAuthorization()
        let primary = Task { @MainActor in XCTAssertTrue(Task.isCancelled) }
        permission.track(primary)
        permission.revoke()
        let fallback = Task { @MainActor in XCTAssertTrue(Task.isCancelled) }
        permission.track(fallback)
        let fresh = Task { @MainActor in XCTAssertFalse(Task.isCancelled) }
        GlobalProviderAuthorization().track(fresh)
        await primary.value
        await fallback.value
        await fresh.value
    }

    func testGlobalCacheKeepsOfflineContentButDropsItOnDenial() {
        var cache = GlobalChatCache()
        let snapshot = GlobalChatSnapshot(
            messages: [], hasEarlier: false, workspaces: [], events: [], seenThrough: 0, provider: .codex,
            providerRevision: UUID(), persona: nil, busy: false, pendingAction: nil, issue: nil,
            supportsLiveTerminal: true, supportsDirectTaskLaunch: true, allowsTerminalControl: true
        )
        cache.receive(.snapshot(snapshot))
        cache.receive(.failure(.unavailable))
        XCTAssertEqual(cache.snapshot?.providerRevision, snapshot.providerRevision)
        XCTAssertEqual(cache.issue, .unavailable)
        cache.receive(.failure(.disabled))
        XCTAssertNil(cache.snapshot)
        XCTAssertEqual(cache.issue, .disabled)
        cache.receive(.failure(.unavailable))
        XCTAssertNil(cache.snapshot)
        var readOnly = snapshot
        readOnly.allowsTerminalControl = false
        readOnly.supportsDirectTaskLaunch = false
        cache.receive(.snapshot(readOnly))
        XCTAssertNil(cache.issue)
        XCTAssertEqual(cache.snapshot?.allowsTerminalControl, false)
        XCTAssertEqual(cache.snapshot?.supportsDirectTaskLaunch, false)
    }

    func testPhoneWithoutTaskAccessReceivesNoTaskCardsOrLaunchAction() throws {
        let proposed = GlobalChatTaskProposal(
            id: UUID(), source: .checkout(path: "/test/repo"), repositoryName: "test", title: "Test", prompt: "Review"
        )
        let snapshot = GlobalChatSnapshot(
            messages: [], hasEarlier: false, workspaces: [], events: [], seenThrough: 0, provider: .codex,
            providerRevision: UUID(), persona: nil, busy: false, pendingAction: nil, issue: nil,
            pendingTask: proposed, cards: [GlobalChatCard(id: proposed.id, date: Date(), content: .task(proposed))],
            supportsDirectTaskLaunch: true
        )
        let reply = GlobalChatResponse.snapshot(snapshot)
        guard case .snapshot(let hidden) = reply.forPhone(sharingTasks: false),
              case .snapshot(let visible) = reply.forPhone(sharingTasks: true) else { return XCTFail("Missing snapshot") }
        XCTAssertNil(hidden.pendingTask)
        XCTAssertTrue(try XCTUnwrap(hidden.cards).isEmpty)
        XCTAssertEqual(hidden.supportsDirectTaskLaunch, false)
        XCTAssertEqual(visible.pendingTask?.id, proposed.id)
        XCTAssertEqual(visible.cards?.first?.id, proposed.id)
        XCTAssertEqual(visible.supportsDirectTaskLaunch, true)
    }

    func testPhoneReadsADesktopDecisionAsTerminal() throws {
        let decision = GlobalChatResolvedDecision(
            id: UUID(), kind: .ask, workspaceID: UUID(), surfaceID: nil, workspaceTitle: "Release", surfaceTitle: nil,
            summary: "Ship it?", outcome: "Approved", resolvedBy: .desktop, resolvedAt: Date(timeIntervalSince1970: 1)
        )
        var snapshot = GlobalChatSnapshot(
            messages: [], hasEarlier: false, workspaces: [], events: [], seenThrough: 0, provider: .codex,
            providerRevision: UUID(), persona: nil, busy: false, pendingAction: nil, issue: nil
        )
        snapshot.resolvedDecisions = [decision]
        for sharingTasks in [true, false] {
            guard case .snapshot(let sent) = GlobalChatResponse.snapshot(snapshot).forPhone(sharingTasks: sharingTasks)
            else { return XCTFail("Missing snapshot") }
            // Phone apps already installed reject the whole snapshot on a resolver they do not know.
            XCTAssertEqual(sent.resolvedDecisions?.map(\.resolvedBy), [.terminal])
            XCTAssertEqual(sent.resolvedDecisions?.map(\.id), [decision.id])
            XCTAssertEqual(sent.resolvedDecisions?.map(\.outcome), ["Approved"])
        }
    }

    @MainActor
    func testDroppedPermissionWriteKeepsRestrictionsAndRetryDoesNotGrantAccess() throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion-save.\(UUID().uuidString)"
        let suite = try XCTUnwrap(DroppingDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let key = "mobileChatCompanion.configuration"
        let saved = """
        {"enabled":true,"repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"}}
        """
        suite.set(Data(saved.utf8), forKey: key)
        let pairing = MobileChatPairing(peerID: "key", name: "Phone", enrollmentID: UUID())
        let host = StubMobileChatHost()
        var model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        model.viewWorkspaces = true
        model.controlWorkspaces = true
        model.shareGlobalChat = true
        suite.dropWrites = true
        model.shareBrowserControl = true
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertFalse(model.shareBrowserControl)
        suite.dropWrites = false
        model.retrySave()
        XCTAssertFalse(model.needsSaveRetry)
        XCTAssertFalse(model.shareBrowserControl)
        model.shareBrowserControl = true
        XCTAssertTrue(model.shareBrowserControl)
        suite.dropWrites = true
        model.shareBrowserControl = false
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertFalse(model.shareBrowserControl)
        suite.dropWrites = false
        model.retrySave()
        XCTAssertFalse(model.needsSaveRetry)
        model.simulateExitForTesting()
        model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        XCTAssertTrue(model.canShareBrowserControl)
        XCTAssertFalse(model.shareBrowserControl)
        struct SavedWrite: Decodable { let writeID: UUID }
        let snapshot = try XCTUnwrap(suite.persistentDomain(forName: suiteName)?[key] as? Data)
        model.controlWorkspaces = false
        model.controlWorkspaces = true
        let lastSaved = try XCTUnwrap(suite.persistentDomain(forName: suiteName)?[key] as? Data)
        XCTAssertNotEqual(
            try JSONDecoder().decode(SavedWrite.self, from: snapshot).writeID,
            try JSONDecoder().decode(SavedWrite.self, from: lastSaved).writeID
        )
        XCTAssertFalse(model.needsSaveRetry)

        suite.dropWrites = true
        model.controlWorkspaces = false
        model.controlWorkspaces = true
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertFalse(model.controlWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)
        model.shareGlobalChat = false
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertNotEqual(suite.data(forKey: key), lastSaved)
        XCTAssertEqual(suite.persistentDomain(forName: suiteName)?[key] as? Data, lastSaved)
        model.shareGlobalChat = true
        model.controlWorkspaces = true
        model.retrySave()
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertTrue(model.viewWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.controlWorkspaces)
        XCTAssertEqual(model.pairedDeviceID, pairing.id)

        suite.dropWrites = false
        suite.failSync = true
        model.shareGlobalChat = true
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertFalse(model.shareGlobalChat)
        suite.failSync = false
        model.retrySave()
        XCTAssertFalse(model.needsSaveRetry)
        model.simulateExitForTesting()
        let relaunched = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        relaunched.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        XCTAssertTrue(relaunched.viewWorkspaces)
        XCTAssertFalse(relaunched.shareGlobalChat)
        XCTAssertFalse(relaunched.controlWorkspaces)
        XCTAssertNotNil(relaunched.checkout)
    }

    @MainActor
    func testFailedRevocationLeavesEveryPermissionOff() async throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion-revoke.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let pairing = MobileChatPairing(peerID: "key", name: "Phone", enrollmentID: nil)
        let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(host: StubMobileChatHost(failRevoke: true), enrollment: .paired(pairing))
        model.viewWorkspaces = true
        model.controlWorkspaces = true
        model.shareGlobalChat = true
        await model.revoke()
        XCTAssertTrue(model.hasPairedPhone)
        XCTAssertNotNil(model.issue)
        XCTAssertFalse(model.viewWorkspaces)
        XCTAssertFalse(model.controlWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareBrowserControl)
    }

    @MainActor
    func testCanChooseRepositoryRemainsEnabledWhileRunningPairedOrUnpaired() throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion-repo.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        let host = StubMobileChatHost()
        let connectionID = UUID()

        XCTAssertTrue(model.canChooseRepository)

        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .unpaired)
        XCTAssertTrue(model.canChooseRepository)
        XCTAssertTrue(model.canChangeTaskAccess)

        let pairing = MobileChatPairing(peerID: "key", name: "iPhone 16", enrollmentID: UUID())
        model.deviceChanged(pairing, serviceID: connectionID)
        XCTAssertTrue(model.hasPairedPhone)
        XCTAssertTrue(model.canChooseRepository)
        XCTAssertTrue(model.canChangeTaskAccess)

        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .openingInvitation)
        XCTAssertFalse(model.canChooseRepository)

        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .cancellingInvitation)
        XCTAssertFalse(model.canChooseRepository)

        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .revoking(pairing))
        XCTAssertFalse(model.canChooseRepository)
    }
}

private actor StubMobileChatHost: MobileChatHosting {
    let failRevoke: Bool
    init(failRevoke: Bool = false) { self.failRevoke = failRevoke }
    func pairedDevice() -> MobileChatPairing? { nil }
    func newInvitation(macName: String) async throws -> MobileChatPairingCode {
        MobileChatPairingCode(ticket: "stub", token: "stub", macName: macName)
    }
    func cancelInvitation() {}
    func revoke() throws {
        if failRevoke { throw CocoaError(.fileWriteNoPermission) }
    }
    private(set) var streamsEnded = 0
    func endTerminalStream() { streamsEnded += 1 }
    func close() {}
}
