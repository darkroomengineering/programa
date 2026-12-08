import Foundation
import UserNotifications

enum UserNotificationCenterFailure: Error, Equatable {
    case timedOut
    case system(String)
}

/// The framework surface Programa uses, isolated so tests can stall it.
protocol UserNotificationCenterCalling: AnyObject {
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>)
    func fetchAuthorizationStatus(completion: @escaping @Sendable (UNAuthorizationStatus) -> Void)
    func requestAuthorization(
        options: UNAuthorizationOptions,
        completion: @escaping @Sendable (Bool, (any Error)?) -> Void
    )
    func submit(_ request: UNNotificationRequest, completion: @escaping @Sendable ((any Error)?) -> Void)
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: UserNotificationCenterCalling {
    func fetchAuthorizationStatus(completion: @escaping @Sendable (UNAuthorizationStatus) -> Void) {
        getNotificationSettings { completion($0.authorizationStatus) }
    }

    func requestAuthorization(
        options: UNAuthorizationOptions,
        completion: @escaping @Sendable (Bool, (any Error)?) -> Void
    ) {
        requestAuthorization(options: options, completionHandler: completion)
    }

    func submit(_ request: UNNotificationRequest, completion: @escaping @Sendable ((any Error)?) -> Void) {
        add(request, withCompletionHandler: completion)
    }
}

/// Every daemon-backed `UNUserNotificationCenter` call goes through here.
final class UserNotificationCenterService: @unchecked Sendable {
    static let shared = UserNotificationCenterService(center: UNUserNotificationCenter.current())

    private let center: any UserNotificationCenterCalling
    private let operationQueue: DispatchQueue
    private let timeout: TimeInterval
    private let scheduleDeadline: DeadlineScheduler
    private let deliver: Deliverer
    private let idempotentLock = NSLock()
    private var idempotent = IdempotentOperations()

    typealias DeadlineScheduler = @Sendable (_ delay: TimeInterval, _ fire: @escaping @Sendable () -> Void) -> () -> Void
    typealias Deliverer = @Sendable (_ work: @escaping @Sendable () -> Void) -> Void

    init(
        center: any UserNotificationCenterCalling,
        operationQueue: DispatchQueue = DispatchQueue(label: "com.darkroom.programa.user-notification-center", qos: .utility),
        timeout: TimeInterval = 2,
        scheduleDeadline: @escaping DeadlineScheduler = { UserNotificationCenterService.dispatchDeadline($0, $1) },
        deliver: @escaping Deliverer = { DispatchQueue.main.async(execute: $0) }
    ) {
        self.center = center
        self.operationQueue = operationQueue
        self.timeout = timeout
        self.scheduleDeadline = scheduleDeadline
        self.deliver = deliver
    }

    private static let deadlineQueue = DispatchQueue(label: "com.darkroom.programa.user-notification-center.deadline", qos: .utility)

    private static func dispatchDeadline(_ delay: TimeInterval, _ fire: @escaping @Sendable () -> Void) -> () -> Void {
        let item = DispatchWorkItem(block: fire)
        deadlineQueue.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        withIdempotent { $0.categories = categories }
        drainIdempotentOperations()
    }

    func authorizationStatus(
        completion: @escaping (Result<UNAuthorizationStatus, UserNotificationCenterFailure>) -> Void
    ) {
        perform("authorizationStatus") { completion in
            self.center.fetchAuthorizationStatus { completion(.success($0)) }
        } completion: { completion($0) }
    }

    func requestAuthorization(
        options: UNAuthorizationOptions,
        completion: @escaping (Result<Bool, UserNotificationCenterFailure>) -> Void
    ) {
        perform("requestAuthorization", boundsCompletion: false) { completion in
            self.center.requestAuthorization(options: options) { granted, error in
                if let error {
                    completion(.failure(.system(error.localizedDescription)))
                } else {
                    completion(.success(granted))
                }
            }
        } completion: { completion($0) }
    }

    func add(
        _ request: UNNotificationRequest,
        completion: @escaping (Result<Void, UserNotificationCenterFailure>) -> Void
    ) {
        perform("add") { completion in
            self.center.submit(request) { error in
                if let error {
                    completion(.failure(.system(error.localizedDescription)))
                } else {
                    completion(.success(()))
                }
            }
        } completion: { completion($0) }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        withIdempotent { $0.deliveredIDs.formUnion(identifiers) }
        drainIdempotentOperations()
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        withIdempotent { $0.pendingIDs.formUnion(identifiers) }
        drainIdempotentOperations()
    }

    private func withIdempotent<R>(_ body: (inout IdempotentOperations) -> R) -> R {
        idempotentLock.lock()
        defer { idempotentLock.unlock() }
        return body(&idempotent)
    }

    /// Category registration and removals have no result to wait for and the caller has already
    /// forgotten them, so they are never dropped on a deadline: they stay recorded, coalesced,
    /// until the operation queue gets to run them.
    private func drainIdempotentOperations() {
        let needsDrain = withIdempotent { state -> Bool in
            guard !state.drainQueued else { return false }
            state.drainQueued = true
            return true
        }
        guard needsDrain else { return }
        operationQueue.async {
            let work = self.withIdempotent { state -> IdempotentOperations in
                let taken = state
                state = IdempotentOperations()
                return taken
            }
            if let categories = work.categories {
                self.center.setNotificationCategories(categories)
            }
            if !work.deliveredIDs.isEmpty {
                self.center.removeDeliveredNotifications(withIdentifiers: Array(work.deliveredIDs))
            }
            if !work.pendingIDs.isEmpty {
                self.center.removePendingNotificationRequests(withIdentifiers: Array(work.pendingIDs))
            }
        }
    }

    /// Every call is bounded: the deadline starts before queue admission and runs on its own
    /// queue, so a wedged operation queue cannot stop it from firing. A call that times out while
    /// still queued never enters the framework. With `boundsCompletion` false the deadline covers
    /// only the framework entry; the callback then waits as long as a user prompt needs.
    private func perform<Value>(
        _ name: String,
        boundsCompletion: Bool = true,
        _ operation: @escaping (@escaping @Sendable (Result<Value, UserNotificationCenterFailure>) -> Void) -> Void,
        completion: @escaping (Result<Value, UserNotificationCenterFailure>) -> Void
    ) {
        let deliver = self.deliver
        let gate = CallGate<Value> { result in deliver { completion(result) } }
        let timeout = self.timeout
        gate.installDeadline(scheduleDeadline(timeout) {
            if gate.resolve(.failure(.timedOut)) {
                NSLog("UNUserNotificationCenter.\(name) timed out after \(timeout)s; the notification daemon may be unresponsive")
            }
        })
        operationQueue.async {
            guard gate.shouldStart else { return }
            operation { gate.resolve($0) }
            if !boundsCompletion { gate.cancelDeadline() }
        }
    }
}

private struct IdempotentOperations {
    var categories: Set<UNNotificationCategory>?
    var deliveredIDs: Set<String> = []
    var pendingIDs: Set<String> = []
    var drainQueued = false
}

/// Settles one call exactly once, whichever of the callback and the deadline arrives first.
private final class CallGate<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var settle: ((Result<Value, UserNotificationCenterFailure>) -> Void)?
    private var cancelPendingDeadline: (() -> Void)?

    init(settle: @escaping (Result<Value, UserNotificationCenterFailure>) -> Void) {
        self.settle = settle
    }

    var shouldStart: Bool {
        lock.lock()
        defer { lock.unlock() }
        return settle != nil
    }

    func installDeadline(_ cancel: @escaping () -> Void) {
        lock.lock()
        let alreadySettled = settle == nil
        if !alreadySettled { cancelPendingDeadline = cancel }
        lock.unlock()
        if alreadySettled { cancel() }
    }

    func cancelDeadline() {
        lock.lock()
        let cancel = cancelPendingDeadline
        cancelPendingDeadline = nil
        lock.unlock()
        cancel?()
    }

    @discardableResult
    func resolve(_ result: Result<Value, UserNotificationCenterFailure>) -> Bool {
        lock.lock()
        let settle = self.settle
        self.settle = nil
        let cancel = cancelPendingDeadline
        cancelPendingDeadline = nil
        lock.unlock()
        guard let settle else { return false }
        cancel?()
        settle(result)
        return true
    }
}
