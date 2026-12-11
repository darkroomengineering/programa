import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// A phone that reconnects hears only about the topics that changed since the last frame it saw, and every topic
/// when the Mac cannot tell what it missed.
final class MobileChatPushTests: XCTestCase {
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
    func testNewlyPairedDeviceAutoEnablesRemoteControlAndEmitsChangeSignal() async throws {
        let suiteName = "com.darkroom.programa.tests.companion.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let model = MobileChatCompanionModel(defaults: suite)
        let connectionID = UUID()
        let host = StubMobileChatHost()
        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .unpaired)

        XCTAssertFalse(model.hasPairedPhone)
        XCTAssertFalse(model.remoteControlEnabled)
        XCTAssertFalse(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareTerminalControl)

        let signal = MobileChatChangeSignal.shared
        let subscription = MobileChatSubscription()
        let attachment = signal.attach(epoch: nil, after: nil) { subscription.mark($0, head: $1) }
        defer { signal.detach(attachment.token) }
        _ = subscription.take()

        model.deviceChanged("Pixel 9", serviceID: connectionID)

        XCTAssertTrue(model.hasPairedPhone)
        XCTAssertTrue(model.shareOpenWorkspaces)
        XCTAssertTrue(model.shareGlobalChat)
        XCTAssertTrue(model.shareTerminalControl)
        XCTAssertTrue(model.remoteControlEnabled)

        var iterator = subscription.wake.makeAsyncIterator()
        _ = await iterator.next()
        let taken = subscription.take()
        XCTAssertEqual(Set(taken.changes.keys), [.list, .global])
        XCTAssertGreaterThan(taken.head, attachment.head)

        // Persisted flags survive reload.
        let reloaded = MobileChatCompanionModel(defaults: suite)
        reloaded.attachRunningConnectionForTesting(id: UUID(), host: host, enrollment: .paired("Pixel 9"))
        XCTAssertTrue(reloaded.remoteControlEnabled)
        XCTAssertTrue(reloaded.shareOpenWorkspaces)
        XCTAssertTrue(reloaded.shareGlobalChat)
        XCTAssertTrue(reloaded.shareTerminalControl)

        // Turning off remote control emits change signal and is not re-enabled on a duplicate callback.
        model.remoteControlEnabled = false
        XCTAssertFalse(model.remoteControlEnabled)
        _ = await iterator.next()
        let afterDisable = subscription.take()
        XCTAssertEqual(Set(afterDisable.changes.keys), [.list, .global])

        model.deviceChanged("Pixel 9", serviceID: connectionID)
        XCTAssertFalse(model.remoteControlEnabled)
        XCTAssertFalse(model.shareGlobalChat)
        XCTAssertFalse(model.shareOpenWorkspaces)
        XCTAssertFalse(model.shareTerminalControl)
    }

    @MainActor
    func testCanChooseRepositoryRemainsEnabledWhileRunningPairedOrUnpaired() throws {
        let suiteName = "com.darkroom.programa.tests.companion-repo.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let model = MobileChatCompanionModel(defaults: suite)
        let host = StubMobileChatHost()
        let connectionID = UUID()

        XCTAssertTrue(model.canChooseRepository)

        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .unpaired)
        XCTAssertTrue(model.canChooseRepository)
        XCTAssertTrue(model.canChangeTaskAccess)

        model.deviceChanged("iPhone 16", serviceID: connectionID)
        XCTAssertTrue(model.hasPairedPhone)
        XCTAssertTrue(model.canChooseRepository)
        XCTAssertTrue(model.canChangeTaskAccess)

        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .openingInvitation)
        XCTAssertFalse(model.canChooseRepository)

        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .cancellingInvitation)
        XCTAssertFalse(model.canChooseRepository)

        model.attachRunningConnectionForTesting(id: connectionID, host: host, enrollment: .revoking("iPhone 16"))
        XCTAssertFalse(model.canChooseRepository)
    }
}

private actor StubMobileChatHost: MobileChatHosting {
    func setJobs(_ jobs: MobileChatJobs) {}
    func pairedDeviceName() -> String? { nil }
    func newInvitation(macName: String) async throws -> MobileChatPairingCode {
        MobileChatPairingCode(ticket: "stub", token: "stub", macName: macName)
    }
    func cancelInvitation() {}
    func revoke() throws {}
    func close() {}
}
