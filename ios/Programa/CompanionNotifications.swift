import Observation
import SwiftUI
import UserNotifications

/// Where a tapped notification points: the agent terminal that needed the owner. The Mac puts these ids in the
/// push, so the phone can open the terminal without asking which one was meant.
struct NotificationRoute: Equatable, Identifiable, Sendable {
    let id = UUID()
    let workspaceID: UUID
    let surfaceID: UUID?
    let promptID: UUID?

    nonisolated init?(userInfo: [AnyHashable: Any]) {
        guard let raw = userInfo["workspaceID"] as? String, let workspaceID = UUID(uuidString: raw) else { return nil }
        self.workspaceID = workspaceID
        surfaceID = (userInfo["surfaceID"] as? String).flatMap(UUID.init(uuidString:))
        promptID = (userInfo["promptID"] as? String).flatMap(UUID.init(uuidString:))
    }
}

/// The phone's side of remote notifications: the permission, the APNs device token and the tapped notification.
@MainActor @Observable final class NotificationBridge {
    private(set) var deviceToken: String?
    private(set) var route: NotificationRoute?

    /// Development builds get tokens only the APNs sandbox accepts; TestFlight and App Store builds get production ones.
    nonisolated static var usesSandbox: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Asks for permission the first time it is called after pairing, then registers with APNs. A phone that
    /// declined stays quiet, and one that allowed registers again at each launch so the token stays current.
    func enable(for store: CompanionStore) async {
        guard store.connection.mac != nil else { return }
        let generation = store.pairingGeneration
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard !Task.isCancelled, generation == store.pairingGeneration else { return }
        switch settings.authorizationStatus {
        case .notDetermined:
            guard (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }
        case .authorized, .provisional, .ephemeral:
            break
        case .denied:
            return
        @unknown default:
            return
        }
        guard !Task.isCancelled, generation == store.pairingGeneration else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func receive(deviceToken data: Data) {
        deviceToken = data.map { String(format: "%02x", $0) }.joined()
    }

    func open(_ route: NotificationRoute) {
        self.route = route
    }

    func clearRoute() {
        route = nil
    }

    /// Alerts already on the phone name the Mac's workspaces.
    func clearDelivered() {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }
}

@MainActor final class ProgramaAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let store = CompanionStore()

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        guard store.connection.mac != nil else { return }
        store.notifications.receive(deviceToken: deviceToken)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let route = NotificationRoute(userInfo: response.notification.request.content.userInfo)
        Task { @MainActor in
            defer { completionHandler() }
            guard let route else { return }
            let generation = store.pairingGeneration
            if case .loading = store.connection { await store.launch() }
            guard generation == store.pairingGeneration, store.connection.mac != nil else { return }
            store.notifications.open(route)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        Task { @MainActor in
            completionHandler(store.connection.mac == nil ? [] : [.banner, .sound])
        }
    }
}
