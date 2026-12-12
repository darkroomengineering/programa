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
    func testInterruptedPhoneRequiresLocalReviewAndANewTaskGrant() async throws {
        let suiteName = "com.darkroom.programa.tests.interrupted.\(UUID())"
        let suite = try XCTUnwrap(DroppingDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let directory = accessDirectory()
        let phone = MobileChatPairing(peerID: "peer", name: "Phone", enrollmentID: UUID())
        let host = StubMobileChatHost()
        let key = "mobileChatCompanion.configuration"
        let saved = """
        {"enabled":true,"repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"},
         "executable":"file:///test/not-installed"}
        """
        suite.set(Data(saved.utf8), forKey: key)
        func launch() -> MobileChatCompanionModel {
            MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        }
        func interrupt() throws -> UUID {
            let model = launch()
            model.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
            model.shareOpenWorkspaces = true
            model.shareGlobalChat = true
            model.shareTerminalControl = true
            model.shareTaskRepositories = true
            model.shareBrowserControl = true
            let old = try XCTUnwrap(model.taskAccess?.grantID)
            suite.dropWrites = true
            model.shareGlobalChat = false
            model.shareTaskRepositories = false
            XCTAssertTrue(model.needsSaveRetry)
            XCTAssertNil(model.taskAccess)
            XCTAssertFalse(model.shareBrowserControl)
            suite.dropWrites = false
            // Drop the entire model without the normal termination callback.
            return old
        }
        let old = try interrupt()
        let paused = launch()
        guard case .reviewRequired(let first) = paused.service else { return XCTFail("no review") }
        XCTAssertEqual(paused.savedPermissions.count, 5)
        XCTAssertFalse(paused.canChooseExecutable)
        XCTAssertFalse(paused.canChangeTaskAccess)
        XCTAssertFalse(paused.shareGlobalChat)
        XCTAssertFalse(paused.shareOpenWorkspaces)
        XCTAssertFalse(paused.shareTerminalControl)
        XCTAssertFalse(paused.shareBrowserControl)
        XCTAssertTrue(paused.taskRepositories.isEmpty)
        XCTAssertNil(paused.taskAccess)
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
        let renewed = try XCTUnwrap(reviewed.taskAccess?.grantID)
        XCTAssertNotEqual(old, renewed)
        XCTAssertTrue(reviewed.shareBrowserControl)
        XCTAssertTrue(reviewed.shareOpenWorkspaces)
        let access = try XCTUnwrap(reviewed.taskAccess)
        reviewed.simulateExitForTesting()
        XCTAssertFalse(access.permits(phone.id))
        let clean = launch()
        clean.attachRunningConnectionForTesting(host: host, enrollment: .paired(phone))
        XCTAssertEqual(clean.taskAccess?.grantID, renewed)
        XCTAssertTrue(clean.shareBrowserControl)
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
        model.shareOpenWorkspaces = true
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
        XCTAssertFalse(fresh.shareGlobalChat)
        XCTAssertFalse(fresh.shareOpenWorkspaces)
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
    func testDisabledOrMissingSettingsNeverMigrateLegacyTaskAccess() throws {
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
                 "executable":"file:///test/not-installed","shareGlobalChat":true,"shareOpenWorkspaces":true}
                """
                suite.set(Data(saved.utf8), forKey: "mobileChatCompanion.configuration")
            }
            let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
            let legacy = MobileChatPairing(peerID: "peer", name: "Phone", enrollmentID: nil)
            model.attachRunningConnectionForTesting(host: StubMobileChatHost(), enrollment: .paired(legacy))
            XCTAssertTrue(model.hasPairedPhone)
            XCTAssertNil(model.taskAccess)
            XCTAssertFalse(model.shareOpenWorkspaces)
            XCTAssertFalse(model.shareGlobalChat)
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

    private func ring(recording batches: [Set<MobileChatPush.Topic>]) -> MobileChatChangeRing {
        var ring = MobileChatChangeRing()
        for batch in batches { _ = ring.record(batch) }
        return ring
    }

    func testRecordingStampsEachTopicWithTheNextSequence() {
        var ring = MobileChatChangeRing()
        XCTAssertEqual(ring.record([.list]), [.list: 1])
        XCTAssertEqual(ring.record([.global, .list]), [.global: 2, .list: 3])
        XCTAssertEqual(ring.head, 3)
    }

    func testAPhoneThatSawEverythingHearsNothing() {
        let ring = ring(recording: [[.list], [.global]])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: ring.head), [:])
    }

    func testAPhoneHearsOnlyTheTopicsThatChangedAfterItsSequence() {
        let ring = ring(recording: [[.list], [.global], [.global]])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: 1), [.global: 3])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: 0), [.list: 1, .global: 3])
    }

    func testAPhoneFromAnotherEpochOrWithNoCursorGetsEveryTopic() {
        let ring = ring(recording: [[.list], [.global]])
        let everything: [MobileChatPush.Topic: Int64] = [.list: 2, .global: 2]
        XCTAssertEqual(ring.changes(epoch: UUID(), after: 1), everything)
        XCTAssertEqual(ring.changes(epoch: nil, after: 1), everything)
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: nil), everything)
    }

    func testAPhoneAheadOfTheHeadGetsEveryTopic() {
        let ring = ring(recording: [[.list]])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: 9), [.list: 1, .global: 1])
    }

    func testAPhoneBehindTheOldestKeptChangeGetsEveryTopic() {
        var ring = MobileChatChangeRing()
        for _ in 0..<(MobileChatChangeRing.capacity + 10) { _ = ring.record([.list]) }
        let head = ring.head
        let oldest = head - Int64(MobileChatChangeRing.capacity)
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: oldest), [.list: head])
        XCTAssertEqual(ring.changes(epoch: ring.epoch, after: oldest - 1), [.list: head, .global: head])
    }

    func testANoteReachesTheAttachedSubscriptionOnceAfterCoalescing() async throws {
        let signal = MobileChatChangeSignal.shared
        let subscription = MobileChatSubscription()
        let attachment = signal.attach(epoch: nil, after: nil) { subscription.mark($0, head: $1) }
        defer { signal.detach(attachment.token) }
        _ = subscription.take()
        signal.note(.list)
        signal.note(.list)
        signal.note(.global)
        var iterator = subscription.wake.makeAsyncIterator()
        _ = await iterator.next()
        let taken = subscription.take()
        XCTAssertEqual(Set(taken.changes.keys), [.list, .global])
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
        model.shareOpenWorkspaces = true
        model.shareGlobalChat = true
        model.shareTerminalControl = true
        XCTAssertFalse(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareTerminalControl)
        XCTAssertFalse(model.shareTaskRepositories)

        let signal = MobileChatChangeSignal.shared
        let subscription = MobileChatSubscription()
        let attachment = signal.attach(epoch: nil, after: nil) { subscription.mark($0, head: $1) }
        defer { signal.detach(attachment.token) }
        _ = subscription.take()

        let pairing = MobileChatPairing(peerID: "key", name: "Pixel 9", enrollmentID: UUID())
        model.deviceChanged(pairing, serviceID: connectionID)
        XCTAssertTrue(model.hasPairedPhone)
        XCTAssertFalse(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareTerminalControl)
        XCTAssertFalse(model.shareTaskRepositories)
        XCTAssertTrue(model.taskRepositories.isEmpty)
        model.shareTaskRepositories = true
        XCTAssertFalse(model.shareTaskRepositories)

        model.shareTerminalControl = true
        XCTAssertFalse(model.shareTerminalControl)
        XCTAssertFalse(model.shareGlobalChat)
        model.shareOpenWorkspaces = true
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareTerminalControl)
        model.shareGlobalChat = true
        XCTAssertFalse(model.shareTerminalControl)
        model.shareTerminalControl = true
        model.deviceChanged(pairing, serviceID: connectionID)
        XCTAssertFalse(model.shareTaskRepositories)
        XCTAssertTrue(model.shareOpenWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)
        XCTAssertTrue(model.shareTerminalControl)

        var iterator = subscription.wake.makeAsyncIterator()
        _ = await iterator.next()
        let taken = subscription.take()
        XCTAssertEqual(Set(taken.changes.keys), [.list, .global])
        XCTAssertGreaterThan(taken.head, attachment.head)

        // Persisted flags survive reload.
        model.simulateExitForTesting()
        model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .paired(pairing))
        XCTAssertFalse(model.shareTaskRepositories)
        XCTAssertTrue(model.shareOpenWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)
        XCTAssertTrue(model.shareTerminalControl)

        // Turning off Global removes typing permission without changing the workspace list.
        model.shareGlobalChat = false
        XCTAssertTrue(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareTerminalControl)
        model.shareGlobalChat = true
        XCTAssertFalse(model.shareTerminalControl)
        model.shareGlobalChat = false
        model.shareOpenWorkspaces = false
        _ = await iterator.next()
        let afterDisable = subscription.take()
        XCTAssertEqual(Set(afterDisable.changes.keys), [.list, .global])

        model.deviceChanged(pairing, serviceID: connectionID)
        XCTAssertFalse(model.shareTaskRepositories)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareTerminalControl)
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
         "repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"},
         "executable":"file:///test/not-installed"}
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
        XCTAssertTrue(model.shareTerminalControl)
        XCTAssertTrue(model.shareTaskRepositories)
        XCTAssertFalse(model.shareBrowserControl)
        for keyPath in [\MobileChatCompanionModel.shareTaskRepositories, \.shareTerminalControl, \.shareGlobalChat] {
            model.shareBrowserControl = true
            XCTAssertTrue(model.shareBrowserControl)
            model[keyPath: keyPath] = false
            XCTAssertFalse(model.shareBrowserControl)
            model.shareBrowserControl = true
            model[keyPath: keyPath] = true
            model.shareTerminalControl = true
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
        stale.shareGlobalChat = true
        stale.shareTaskRepositories = true
        stale.shareTerminalControl = true
        XCTAssertFalse(stale.shareBrowserControl)
    }

    @MainActor
    func testExistingPhoneKeepsIndependentChoicesButReplacementCannotInheritThem() async throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion-grants.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let key = "mobileChatCompanion.configuration"
        // An existing paired profile has an inbox and Global, without workspace sharing or shell access.
        let legacy = """
        {"enabled":true,"shareGlobalChat":true,"shareOpenWorkspaces":false,"shareTerminalControl":false,
         "repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"},
         "executable":"file:///test/not-installed"}
        """
        suite.set(Data(legacy.utf8), forKey: key)
        let host = StubMobileChatHost()
        let existing = MobileChatPairing(peerID: "key", name: "Pixel 9", enrollmentID: nil)
        let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareTaskRepositories)
        let serviceID = UUID()
        model.attachRunningConnectionForTesting(id: serviceID, host: host, enrollment: .paired(existing))
        XCTAssertTrue(model.shareGlobalChat)
        XCTAssertFalse(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareTerminalControl)
        XCTAssertTrue(model.shareTaskRepositories)
        let grant = try XCTUnwrap(model.taskAccess)
        XCTAssertTrue(grant.permits(existing.id))
        XCTAssertFalse(grant.permits("another-key"))
        model.deviceChanged(existing, serviceID: serviceID)
        XCTAssertTrue(grant.permits(existing.id))
        let replacement = MobileChatPairing(peerID: "key", name: existing.name, enrollmentID: UUID())
        let saved = try XCTUnwrap(suite.data(forKey: key))
        await model.revoke()
        XCTAssertFalse(model.hasPairedPhone)
        XCTAssertFalse(grant.permits(existing.id))
        XCTAssertNil(model.taskAccess)
        XCTAssertEqual(model.taskRepositories.count, 1)
        model.deviceChanged(replacement, serviceID: serviceID)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareTaskRepositories)
        model.shareGlobalChat = true
        model.shareOpenWorkspaces = true
        model.shareTerminalControl = true
        XCTAssertFalse(model.shareTaskRepositories)
        XCTAssertNil(model.taskAccess)
        model.shareTaskRepositories = true
        let next = try XCTUnwrap(model.taskAccess)
        XCTAssertTrue(next.permits(replacement.id))
        XCTAssertFalse(next.permits(existing.id))
        model.deviceChanged(existing, serviceID: UUID())
        XCTAssertTrue(next.permits(replacement.id))

        // Restoring obsolete defaults cannot confer access on the new Keychain enrollment.
        model.simulateExitForTesting()
        suite.set(saved, forKey: key)
        let stale = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        guard case .reviewRequired(let review) = stale.service else { return XCTFail("obsolete settings accepted") }
        XCTAssertTrue(stale.reviewAccess(review, choice: .resume))
        stale.attachRunningConnectionForTesting(host: host, enrollment: .paired(replacement))
        XCTAssertFalse(stale.shareGlobalChat)
        XCTAssertFalse(stale.shareOpenWorkspaces)
        XCTAssertFalse(stale.shareTerminalControl)
        XCTAssertFalse(stale.shareTaskRepositories)
        XCTAssertNil(stale.taskAccess)
    }

    @MainActor
    func testRemovingTheLastRepositoryCancelsPendingAccessAndStaysEmptyAcrossRestart() async throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion-last.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let host = StubMobileChatHost()
        let pairing = MobileChatPairing(peerID: "key", name: "iPhone", enrollmentID: UUID())
        let key = "mobileChatCompanion.configuration"
        let saved = """
        {"enabled":true,"repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"},
         "executable":"file:///test/not-installed"}
        """
        suite.set(Data(saved.utf8), forKey: key)
        let model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        XCTAssertFalse(model.shareTaskRepositories)
        model.shareTaskRepositories = true
        model.shareGlobalChat = true
        let originalGrant = try XCTUnwrap(model.taskAccess?.grantID)
        model.simulateExitForTesting()
        let relaunched = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        relaunched.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        XCTAssertTrue(relaunched.shareTaskRepositories)
        XCTAssertTrue(relaunched.shareGlobalChat)
        XCTAssertFalse(relaunched.shareTerminalControl)
        XCTAssertFalse(relaunched.shareOpenWorkspaces)
        let pending = try XCTUnwrap(relaunched.taskAccess)
        XCTAssertEqual(originalGrant, pending.grantID)
        relaunched.shareTaskRepositories = false
        XCTAssertFalse(pending.permits(pairing.id))
        relaunched.shareTaskRepositories = true
        let active = try XCTUnwrap(relaunched.taskAccess)
        XCTAssertNotEqual(originalGrant, active.grantID)
        XCTAssertFalse(pending.permits(pairing.id))
        await relaunched.removeAllRepositories()
        XCTAssertFalse(active.permits(pairing.id))
        XCTAssertNil(relaunched.taskAccess)
        XCTAssertTrue(relaunched.shareGlobalChat)
        relaunched.simulateExitForTesting()
        let restarted = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        restarted.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        XCTAssertNil(restarted.checkout)
        XCTAssertTrue(restarted.taskRepositories.isEmpty)
        XCTAssertFalse(restarted.shareTaskRepositories)
        XCTAssertTrue(restarted.shareGlobalChat)
        XCTAssertNil(restarted.taskAccess)
    }

    func testRegrantCannotRestartAQueuedPromptForTheSameEnrollment() async throws {
        struct Fixture: Codable {
            let job: MobileChatJob
            let peerID: String
            let checkout: URL
            let pendingGrantID: UUID
            var sessionID = UUID()
            var attemptedClaude = false
            let messages: [MobileChatMessage]
        }

        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let executable = root.appendingPathComponent("unused")
        XCTAssertTrue(files.createFile(atPath: executable.path, contents: Data(), attributes: [.posixPermissions: 0o700]))
        let repo = MobileChatRepositoryConfiguration(id: UUID(), name: "repo", checkout: root)
        let queued = MobileChatJob(
            id: UUID(), repositoryID: repo.id, title: "Queued", state: .queued, updatedAt: .now, workspaceReference: nil
        )
        let message = MobileChatMessage(id: UUID(), role: .user, text: "Check", createdAt: .now)
        let file = root.appendingPathComponent(queued.id.uuidString).appendingPathExtension("json")
        let grant = MobileChatTaskAccess(owner: "same")
        let saved = try JSONEncoder().encode(Fixture(
            job: queued, peerID: grant.owner, checkout: root, pendingGrantID: UUID(), messages: [message]
        ))
        try saved.write(to: file)
        let retry = MobileChatRequest.start(jobID: queued.id, messageID: message.id, repositoryID: repo.id, prompt: message.text)
        for _ in 0..<2 {
            let jobs = try MobileChatJobs(directory: root, repositories: [repo], claudeExecutable: executable)
            try await jobs.activate(grant, repositories: [repo], executable: executable)
            guard case .job(let original) = await jobs.handle(retry, access: grant) else { return XCTFail("Missing retry") }
            XCTAssertEqual(original.state, .failed)
            let persisted = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
            XCTAssertEqual(persisted.job.state, .failed)
            XCTAssertEqual(persisted.messages.map(\.id), [message.id])
        }
    }

    func testInboxNeverSchedulesOrReturnsAnotherEnrollmentsJobs() async throws {
        struct Fixture: Codable {
            let job: MobileChatJob
            let peerID: String
            let checkout: URL
            var sessionID = UUID()
            var attemptedClaude = false
            var messages = [MobileChatMessage]()
        }

        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let executable = root.appendingPathComponent("unused")
        XCTAssertTrue(files.createFile(atPath: executable.path, contents: Data(), attributes: [.posixPermissions: 0o700]))
        let repo = MobileChatRepositoryConfiguration(id: UUID(), name: "repo", checkout: root)
        let queued = MobileChatJob(
            id: UUID(), repositoryID: repo.id, title: "Old job", state: .queued, updatedAt: .now, workspaceReference: nil
        )
        let file = root.appendingPathComponent(queued.id.uuidString).appendingPathExtension("json")
        let saved = try JSONEncoder().encode(Fixture(job: queued, peerID: "old", checkout: root))
        try saved.write(to: file)
        let jobs = try MobileChatJobs(directory: root, repositories: [repo], claudeExecutable: executable)
        let grant = MobileChatTaskAccess(owner: "new")
        guard case .failure(.unauthorized) = await jobs.handle(.list, access: grant) else {
            return XCTFail("An unactivated runner answered")
        }
        try await jobs.activate(grant, repositories: [repo], executable: executable)
        guard case .snapshot(let snapshot) = await jobs.handle(.list, access: grant) else { return XCTFail("Missing list") }
        XCTAssertEqual(snapshot.repositories.map(\.id), [repo.id])
        XCTAssertTrue(snapshot.jobs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        guard case .failure(.notFound) = await jobs.handle(.history(jobID: queued.id, before: nil), access: grant) else {
            return XCTFail("Another enrollment read an old conversation")
        }
        grant.revoke()
        let request = MobileChatRequest.start(jobID: UUID(), messageID: UUID(), repositoryID: repo.id, prompt: "Test")
        guard case .failure(.unauthorized) = await jobs.handle(request, access: grant) else {
            return XCTFail("A revoked grant could submit work")
        }
        XCTAssertEqual(try Data(contentsOf: file), saved)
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

    func testTaskDenialKeepsThePairingAndIndependentWorkspaceList() {
        let workspaces = MobileChatOpenWorkspaces(items: [], hasMore: false)
        let listing = MobileChatResponse.snapshot(MobileChatSnapshot(
            repositories: [MobileChatRepository(id: UUID(), name: "Old")], jobs: [], supportsWorkspaceTasks: true
        ))
        for response in [listing, .failure(.unauthorized)] {
            guard case .snapshot(let current) = response.forPairedPhone(.list, sharingTasks: false, workspaces: workspaces) else {
                return XCTFail("A task restriction revoked the whole pairing")
            }
            XCTAssertTrue(current.repositories.isEmpty)
            XCTAssertTrue(current.jobs.isEmpty)
            XCTAssertNil(current.supportsWorkspaceTasks)
            XCTAssertNotNil(current.openWorkspaces)
            XCTAssertEqual(current.supportsGlobalChat, true)
        }
        let request = MobileChatRequest.history(jobID: UUID(), before: nil)
        let refusal = MobileChatResponse.failure(.unauthorized)
        guard case .failure(.unavailable) = refusal.forPairedPhone(request, sharingTasks: true, workspaces: nil) else {
            return XCTFail("An expired task runner revoked the whole pairing")
        }
        guard case .failure(.unavailable) = MobileChatResponse.workspaceClosed.forPairedPhone(
            request, sharingTasks: false, workspaces: nil
        ) else { return XCTFail("A late reply escaped after Task Access was withdrawn") }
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

    @MainActor
    func testDroppedPermissionWriteKeepsRestrictionsAndRetryDoesNotGrantAccess() throws {
        let directory = accessDirectory()
        let suiteName = "com.darkroom.programa.tests.companion-save.\(UUID().uuidString)"
        let suite = try XCTUnwrap(DroppingDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let key = "mobileChatCompanion.configuration"
        let saved = """
        {"enabled":true,"repositoryIDs":{},"repository":{"id":"\(UUID())","checkout":"file:///test/repo"},
         "executable":"file:///test/not-installed"}
        """
        suite.set(Data(saved.utf8), forKey: key)
        let pairing = MobileChatPairing(peerID: "key", name: "Phone", enrollmentID: UUID())
        let host = StubMobileChatHost()
        var model = MobileChatCompanionModel(defaults: suite, domain: suiteName, sessionDirectory: directory)
        model.attachRunningConnectionForTesting(host: host, enrollment: .paired(pairing))
        model.shareOpenWorkspaces = true
        model.shareGlobalChat = true
        model.shareTerminalControl = true
        model.shareTaskRepositories = true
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
        let taskGrant = try XCTUnwrap(model.taskAccess)
        struct SavedWrite: Decodable { let writeID: UUID }
        let snapshot = try XCTUnwrap(suite.persistentDomain(forName: suiteName)?[key] as? Data)
        model.shareTerminalControl = false
        model.shareTerminalControl = true
        let lastSaved = try XCTUnwrap(suite.persistentDomain(forName: suiteName)?[key] as? Data)
        XCTAssertNotEqual(
            try JSONDecoder().decode(SavedWrite.self, from: snapshot).writeID,
            try JSONDecoder().decode(SavedWrite.self, from: lastSaved).writeID
        )
        XCTAssertFalse(model.needsSaveRetry)

        suite.dropWrites = true
        model.shareTerminalControl = false
        model.shareTerminalControl = true
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertFalse(model.shareTerminalControl)
        XCTAssertTrue(model.shareGlobalChat)
        model.shareGlobalChat = false
        model.shareTaskRepositories = false
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertNotEqual(suite.data(forKey: key), lastSaved)
        XCTAssertEqual(suite.persistentDomain(forName: suiteName)?[key] as? Data, lastSaved)
        XCTAssertFalse(taskGrant.permits(pairing.id))
        model.shareGlobalChat = true
        model.shareTerminalControl = true
        model.shareTaskRepositories = true
        model.retrySave()
        XCTAssertTrue(model.needsSaveRetry)
        XCTAssertTrue(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareTerminalControl)
        XCTAssertFalse(model.shareTaskRepositories)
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
        XCTAssertTrue(relaunched.shareOpenWorkspaces)
        XCTAssertFalse(relaunched.shareGlobalChat)
        XCTAssertFalse(relaunched.shareTerminalControl)
        XCTAssertFalse(relaunched.shareTaskRepositories)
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
        model.shareGlobalChat = true
        model.shareOpenWorkspaces = true
        model.shareTerminalControl = true
        await model.revoke()
        XCTAssertTrue(model.hasPairedPhone)
        XCTAssertNotNil(model.issue)
        XCTAssertFalse(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareTerminalControl)
        XCTAssertFalse(model.shareTaskRepositories)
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
    func close() {}
}
