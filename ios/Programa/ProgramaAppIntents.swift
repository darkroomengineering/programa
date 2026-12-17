import AppIntents
import Foundation

extension Notification.Name {
    static let programaOpenDestination = Notification.Name("com.darkroom.programa.iphone.openDestination")
}

enum ProgramaIOSDestination: String, Sendable {
    case missionControl
    case ultron
}

struct OpenMissionControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Mission Control"
    static let description = IntentDescription("Opens Programa on the Mission Control workspace overview.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(
            name: .programaOpenDestination,
            object: ProgramaIOSDestination.missionControl.rawValue
        )
        return .result()
    }
}

struct OpenUltronIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Ultron Chat"
    static let description = IntentDescription("Opens Programa directly to Ultron global chat.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(
            name: .programaOpenDestination,
            object: ProgramaIOSDestination.ultron.rawValue
        )
        return .result()
    }
}

struct ProgramaIOSAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenMissionControlIntent(),
            phrases: [
                "Open Mission Control in \(.applicationName)",
                "Check workspaces in \(.applicationName)",
            ],
            shortTitle: "Mission Control",
            systemImageName: "rectangle.grid.2x2"
        )
        AppShortcut(
            intent: OpenUltronIntent(),
            phrases: [
                "Open Ultron in \(.applicationName)",
                "Talk to agents in \(.applicationName)",
            ],
            shortTitle: "Ultron Chat",
            systemImageName: "sparkles"
        )
    }
}
