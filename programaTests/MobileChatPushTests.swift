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
}
