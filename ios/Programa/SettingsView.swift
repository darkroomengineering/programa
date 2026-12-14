import SwiftUI
import UIKit
import UserNotifications

struct SettingsView: View {
    let store: CompanionStore
    let mac: PairedMac
    let onForgotMac: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @State private var isReconnecting = false
    @State private var showForgetConfirmation = false
    @State private var forgetWarningTrigger = 0
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined

    private var computerName: String {
        store.hostName.isEmpty ? mac.name : store.hostName
    }

    private var platformInfo: (label: String, symbol: String) {
        switch store.hostPlatform {
        case .macos:
            (String(localized: "settings.platform.macos", defaultValue: "macOS"), "desktopcomputer")
        case .windows:
            (String(localized: "settings.platform.windows", defaultValue: "Windows"), "pc")
        }
    }

    private var connectionStatus: (label: String, color: Color) {
        if isReconnecting {
            return (String(localized: "settings.connection.reconnecting", defaultValue: "Reconnecting…"), .orange)
        }
        switch store.connection {
        case .online:
            if store.streaming {
                return (String(localized: "settings.connection.live", defaultValue: "Live"), .green)
            }
            return (String(localized: "settings.connection.online", defaultValue: "Online"), .green)
        case .offline:
            return (String(localized: "settings.connection.offline", defaultValue: "Offline"), .orange)
        case .loading, .pairing, .forgetting, .unpaired:
            return (String(localized: "settings.connection.reconnecting", defaultValue: "Reconnecting…"), .secondary)
        }
    }

    private var offlineIssue: CompanionIssue? {
        if case let .offline(_, issue) = store.connection {
            return issue
        }
        return nil
    }

    private var notificationStatusLabel: String {
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral:
            String(localized: "settings.notifications.authorized", defaultValue: "Authorized")
        case .denied:
            String(localized: "settings.notifications.denied", defaultValue: "Denied")
        case .notDetermined:
            String(localized: "settings.notifications.notDetermined", defaultValue: "Not Determined")
        @unknown default:
            String(localized: "settings.notifications.notDetermined", defaultValue: "Not Determined")
        }
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(String(localized: "settings.computerConnection", defaultValue: "Connected Computer")) {
                    LabeledContent {
                        badge(connectionStatus.label, color: connectionStatus.color)
                    } label: {
                        Label(computerName, systemImage: platformInfo.symbol)
                    }

                    LabeledContent(
                        String(localized: "settings.platform", defaultValue: "Platform"),
                        value: platformInfo.label
                    )

                    if let issue = offlineIssue {
                        Text(issue.label)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        retryConnection()
                    } label: {
                        HStack {
                            Label(
                                offlineIssue != nil
                                    ? String(localized: "common.retryShort", defaultValue: "Retry")
                                    : String(localized: "workspaces.refresh", defaultValue: "Refresh"),
                                systemImage: "arrow.clockwise"
                            )
                            if isReconnecting {
                                Spacer()
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(isReconnecting)

                    Button(role: .destructive) {
                        forgetWarningTrigger += 1
                        showForgetConfirmation = true
                    } label: {
                        Label(
                            String(localized: "devices.forgetComputerMenu", defaultValue: "Forget Computer…"),
                            systemImage: "link.badge.minus"
                        )
                    }
                }

                Section {
                    capabilityRow(
                        title: String(localized: "settings.capability.viewWorkspaces", defaultValue: "View Workspaces"),
                        symbol: "eye",
                        enabled: store.canViewWorkspaces,
                        offLabel: String(localized: "settings.capability.off", defaultValue: "Off"),
                        offColor: .red
                    )
                    capabilityRow(
                        title: String(localized: "settings.capability.controlWorkspaces", defaultValue: "Control Workspaces"),
                        symbol: "keyboard",
                        enabled: store.canControlWorkspaces,
                        offLabel: store.canViewWorkspaces
                            ? String(localized: "settings.capability.readOnly", defaultValue: "Read-Only")
                            : String(localized: "settings.capability.off", defaultValue: "Off"),
                        offColor: store.canViewWorkspaces ? .orange : .secondary
                    )
                    capabilityRow(
                        title: String(localized: "settings.capability.globalChat", defaultValue: "Global Chat (Ultron)"),
                        symbol: "sparkles",
                        enabled: store.canUseGlobalChat,
                        offLabel: String(localized: "settings.capability.off", defaultValue: "Off"),
                        offColor: .secondary
                    )
                } header: {
                    Text(String(localized: "settings.mobileAccess", defaultValue: "Mobile Access"))
                } footer: {
                    Text(String(
                        localized: "settings.mobileAccess.footer",
                        defaultValue: "Change these permissions on your computer in Programa Settings → Integrations → Mobile Access."
                    ))
                }

                Section(String(localized: "settings.notifications", defaultValue: "Notifications")) {
                    LabeledContent(
                        String(localized: "settings.notifications.status", defaultValue: "Status"),
                        value: notificationStatusLabel
                    )

                    Button {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            openURL(url)
                        }
                    } label: {
                        Label(
                            String(localized: "settings.notifications.openSettings", defaultValue: "Open Notification Settings"),
                            systemImage: "bell.badge"
                        )
                    }
                }

                Section(String(localized: "settings.about", defaultValue: "About")) {
                    LabeledContent(
                        String(localized: "settings.about.version", defaultValue: "Version"),
                        value: appVersion
                    )
                    LabeledContent(
                        String(localized: "settings.about.build", defaultValue: "Build"),
                        value: appBuild
                    )
                }
            }
            .navigationTitle(String(localized: "settings.title", defaultValue: "Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "common.done", defaultValue: "Done")) {
                        dismiss()
                    }
                }
            }
            .task {
                await refreshNotificationStatus()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await refreshNotificationStatus() }
                }
            }
            .sensoryFeedback(.warning, trigger: forgetWarningTrigger)
            .confirmationDialog(
                String(localized: "devices.forgetComputerTitle", defaultValue: "Forget this computer?"),
                isPresented: $showForgetConfirmation,
                titleVisibility: .visible
            ) {
                Button(String(localized: "devices.forgetComputer", defaultValue: "Forget Computer"), role: .destructive) {
                    Task {
                        await store.forgetMac()
                        onForgotMac()
                        dismiss()
                    }
                }
            } message: {
                Text(String(
                    localized: "devices.forgetComputerMessage",
                    defaultValue: "Workspaces stay on your computer. You can pair with it again any time."
                ))
            }
        }
    }

    private func capabilityRow(
        title: String,
        symbol: String,
        enabled: Bool,
        offLabel: String,
        offColor: Color
    ) -> some View {
        LabeledContent {
            badge(
                enabled ? String(localized: "settings.capability.on", defaultValue: "On") : offLabel,
                color: enabled ? .green : offColor
            )
        } label: {
            Label(title, systemImage: symbol)
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private func retryConnection() {
        guard !isReconnecting else { return }
        isReconnecting = true
        Task {
            await store.refreshAll()
            isReconnecting = false
        }
    }

    private func refreshNotificationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationStatus = settings.authorizationStatus
    }
}
