import XCTest
import UserNotifications

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Models a wedged usernotificationsd: framework entry that blocks before any
/// callback is installed, and entry that returns but never calls back.
private final class StallableNotificationCenter: UserNotificationCenterCalling, @unchecked Sendable {
    enum Behavior {
        case healthy
        case blockOnEntry
        case neverCallBack
    }

    private let lock = NSLock()
    private var behavior: Behavior = .healthy
    private var entries: [String] = []
    private let entryGate = DispatchSemaphore(value: 0)
    private let releaseGate = DispatchSemaphore(value: 0)

    var enteredCalls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func setBehavior(_ newBehavior: Behavior) {
        lock.lock()
        behavior = newBehavior
        lock.unlock()
    }

    func waitForBlockedEntry() -> Bool {
        entryGate.wait(timeout: .now() + 5) == .success
    }

    func releaseBlockedEntry() {
        releaseGate.signal()
    }

    private func enter(_ name: String) -> Behavior {
        lock.lock()
        entries.append(name)
        let current = behavior
        lock.unlock()
        if current == .blockOnEntry {
            entryGate.signal()
            releaseGate.wait()
        }
        return current
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        _ = enter("setNotificationCategories")
    }

    func fetchAuthorizationStatus(completion: @escaping @Sendable (UNAuthorizationStatus) -> Void) {
        if enter("fetchAuthorizationStatus") != .neverCallBack {
            completion(.authorized)
        }
    }

    func requestAuthorization(
        options: UNAuthorizationOptions,
        completion: @escaping @Sendable (Bool, (any Error)?) -> Void
    ) {
        if enter("requestAuthorization") != .neverCallBack {
            completion(true, nil)
        }
    }

    func submit(_ request: UNNotificationRequest, completion: @escaping @Sendable ((any Error)?) -> Void) {
        if enter("submit") != .neverCallBack {
            completion(nil)
        }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        _ = enter("removeDelivered")
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        _ = enter("removePending")
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&stored)
        lock.unlock()
    }
}

private final class ManualDeadlines: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Int: @Sendable () -> Void] = [:]
    private var cancelled: [Int: @Sendable () -> Void] = [:]
    private var nextId = 0

    func schedule(_ delay: TimeInterval, _ fire: @escaping @Sendable () -> Void) -> () -> Void {
        lock.lock()
        let id = nextId
        nextId += 1
        pending[id] = fire
        lock.unlock()
        return { [self] in
            lock.lock()
            cancelled[id] = pending.removeValue(forKey: id)
            lock.unlock()
        }
    }

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    /// `includingCancelled` models a timer that already dispatched when its cancel arrived.
    func fireAll(includingCancelled: Bool = false) {
        lock.lock()
        let fires = Array(pending.values) + (includingCancelled ? Array(cancelled.values) : [])
        pending.removeAll()
        cancelled.removeAll()
        lock.unlock()
        fires.forEach { $0() }
    }
}

final class UserNotificationCenterServiceTests: XCTestCase {
    private func makeService(
        center: StallableNotificationCenter,
        deadlines: ManualDeadlines
    ) -> (UserNotificationCenterService, DispatchQueue) {
        let queue = DispatchQueue(label: "programa.tests.user-notification-center")
        let service = UserNotificationCenterService(
            center: center,
            operationQueue: queue,
            scheduleDeadline: { deadlines.schedule($0, $1) },
            deliver: { $0() }
        )
        return (service, queue)
    }

    private func makeRequest() -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "t"
        return UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    }

    func testHealthyCallCompletesAndCancelsItsDeadline() {
        let center = StallableNotificationCenter()
        let deadlines = ManualDeadlines()
        let (service, _) = makeService(center: center, deadlines: deadlines)

        let done = expectation(description: "completion")
        service.authorizationStatus { result in
            XCTAssertEqual(result, .success(.authorized))
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(deadlines.pendingCount, 0)
    }

    func testBlockedFrameworkEntryTimesOutWithoutWaitingForTheFramework() {
        let center = StallableNotificationCenter()
        center.setBehavior(.blockOnEntry)
        let deadlines = ManualDeadlines()
        let (service, _) = makeService(center: center, deadlines: deadlines)

        let done = expectation(description: "completion")
        service.add(makeRequest()) { result in
            guard case .failure(.timedOut) = result else { return XCTFail("expected timeout, got \(result)") }
            done.fulfill()
        }
        XCTAssertTrue(center.waitForBlockedEntry())
        deadlines.fireAll()
        wait(for: [done], timeout: 5)
        center.releaseBlockedEntry()
    }

    func testCallbackThatNeverArrivesTimesOut() {
        let center = StallableNotificationCenter()
        center.setBehavior(.neverCallBack)
        let deadlines = ManualDeadlines()
        let (service, queue) = makeService(center: center, deadlines: deadlines)

        let done = expectation(description: "completion")
        service.authorizationStatus { result in
            XCTAssertEqual(result, .failure(.timedOut))
            done.fulfill()
        }
        queue.sync {}
        XCTAssertEqual(center.enteredCalls, ["fetchAuthorizationStatus"], "the call must have entered the framework")
        deadlines.fireAll()
        wait(for: [done], timeout: 5)
    }

    func testCallQueuedBehindWedgedCallTimesOutAndNeverEntersTheFramework() {
        let center = StallableNotificationCenter()
        center.setBehavior(.blockOnEntry)
        let deadlines = ManualDeadlines()
        let (service, queue) = makeService(center: center, deadlines: deadlines)

        service.add(makeRequest()) { _ in }
        XCTAssertTrue(center.waitForBlockedEntry())

        let done = expectation(description: "queued completion")
        service.authorizationStatus { result in
            XCTAssertEqual(result, .failure(.timedOut))
            done.fulfill()
        }
        deadlines.fireAll()
        wait(for: [done], timeout: 5)

        center.setBehavior(.healthy)
        center.releaseBlockedEntry()
        queue.sync {}
        XCTAssertEqual(center.enteredCalls, ["submit"])
    }

    func testCompletionSettlesOnceWhenDeadlineFiresAfterSuccess() {
        let center = StallableNotificationCenter()
        let deadlines = ManualDeadlines()
        let (service, queue) = makeService(center: center, deadlines: deadlines)

        let completions = LockedBox(0)
        service.add(makeRequest()) { _ in completions.mutate { $0 += 1 } }
        queue.sync {}
        deadlines.fireAll(includingCancelled: true)
        XCTAssertEqual(completions.value, 1)
    }

    func testRequestAuthorizationDeadlineBoundsEntryButNotTheUserPrompt() {
        let center = StallableNotificationCenter()
        center.setBehavior(.neverCallBack)
        let deadlines = ManualDeadlines()
        let (service, queue) = makeService(center: center, deadlines: deadlines)

        let results = LockedBox<[Result<Bool, UserNotificationCenterFailure>]>([])
        service.requestAuthorization(options: [.alert]) { result in results.mutate { $0.append(result) } }
        queue.sync {}
        XCTAssertEqual(deadlines.pendingCount, 0, "entry returned, so only the user can answer now")
        deadlines.fireAll()
        XCTAssertTrue(results.value.isEmpty)
    }

    func testRemovalsReturnImmediatelyWhileTheFrameworkIsWedged() {
        let center = StallableNotificationCenter()
        center.setBehavior(.blockOnEntry)
        let deadlines = ManualDeadlines()
        let (service, _) = makeService(center: center, deadlines: deadlines)

        service.removeDeliveredNotifications(withIdentifiers: ["a"])
        service.removePendingNotificationRequests(withIdentifiers: ["a"])
        service.setNotificationCategories([])
        XCTAssertTrue(center.waitForBlockedEntry())
        deadlines.fireAll()
        center.setBehavior(.healthy)
        center.releaseBlockedEntry()
    }

    func testRemovalsAndCategoriesQueuedBehindWedgedCallStillRunOnceItRecovers() {
        let center = StallableNotificationCenter()
        center.setBehavior(.blockOnEntry)
        let deadlines = ManualDeadlines()
        let (service, queue) = makeService(center: center, deadlines: deadlines)

        service.add(makeRequest()) { _ in }
        XCTAssertTrue(center.waitForBlockedEntry())

        service.removeDeliveredNotifications(withIdentifiers: ["a"])
        service.removeDeliveredNotifications(withIdentifiers: ["b"])
        service.removePendingNotificationRequests(withIdentifiers: ["a"])
        service.setNotificationCategories([])
        deadlines.fireAll()

        center.setBehavior(.healthy)
        center.releaseBlockedEntry()
        queue.sync {}
        XCTAssertEqual(
            center.enteredCalls,
            ["submit", "setNotificationCategories", "removeDelivered", "removePending"]
        )
    }
}
