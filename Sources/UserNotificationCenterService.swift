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
        perform("setNotificationCategories") { completion in
            self.center.setNotificationCategories(categories)
            completion(.success(()))
        } completion: { _ in }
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
        perform("requestAuthorization") { completion in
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
        perform("removeDeliveredNotifications") { completion in
            self.center.removeDeliveredNotifications(withIdentifiers: identifiers)
            completion(.success(()))
        } completion: { _ in }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        perform("removePendingNotificationRequests") { completion in
            self.center.removePendingNotificationRequests(withIdentifiers: identifiers)
            completion(.success(()))
        } completion: { _ in }
    }

    private func perform<Value>(
        _ name: String,
        _ operation: @escaping (@escaping @Sendable (Result<Value, UserNotificationCenterFailure>) -> Void) -> Void,
        completion: @escaping (Result<Value, UserNotificationCenterFailure>) -> Void
    ) {
        operationQueue.async {
            operation { result in
                self.deliver { completion(result) }
            }
        }
    }
}
