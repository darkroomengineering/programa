import SwiftUI
import UIKit
import UserNotifications

struct CompanionHelpSection: View {
    var body: some View {
        Section(String(localized: "help.title", defaultValue: "Help")) {
            if let support = URL(string: "https://programa.sh/support") {
                Link(destination: support) {
                    Label(String(localized: "help.support", defaultValue: "Support"), systemImage: "questionmark.circle")
                        .frame(minHeight: 44)
                }
            }
            if let privacy = URL(string: "https://programa.sh/privacy") {
                Link(destination: privacy) {
                    Label(String(localized: "help.privacy", defaultValue: "Privacy Policy"), systemImage: "hand.raised")
                        .frame(minHeight: 44)
                }
            }
        }
    }
}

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
        case .offline, .sample:
            return (String(localized: "settings.connection.offline", defaultValue: "Offline"), .orange)
        case .loading, .pairing, .forgetting, .unpaired:
            return (String(localized: "settings.connection.reconnecting", defaultValue: "Reconnecting…"), .secondary)
        }
    }

    private func awakeStatusLabel(_ status: MacAwakeStatus) -> String {
        switch status {
        case .keepingAwake:
            String(localized: "settings.connection.macAwake.keepingAwake", defaultValue: "Programa is keeping your Mac awake")
        case .canSleep:
            String(localized: "settings.connection.macAwake.canSleep", defaultValue: "Your Mac can sleep")
        case .off:
            String(localized: "settings.connection.macAwake.off", defaultValue: "Keep Mac Awake While Agents Run is off on your Mac")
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
                    statusRow(
                        title: computerName,
                        symbol: platformInfo.symbol,
                        value: connectionStatus.label,
                        color: connectionStatus.color
                    )

                    LabeledContent(
                        String(localized: "settings.platform", defaultValue: "Platform"),
                        value: platformInfo.label
                    )

                    if case .online = store.connection, !isReconnecting, let status = store.macAwakeStatus {
                        Text(awakeStatusLabel(status))
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let issue = offlineIssue {
                        Label(issue.label, systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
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
                        offLabel: String(localized: "settings.capability.off", defaultValue: "Off")
                    )
                    capabilityRow(
                        title: String(localized: "settings.capability.controlWorkspaces", defaultValue: "Control Workspaces"),
                        symbol: "keyboard",
                        enabled: store.canControlWorkspaces,
                        offLabel: store.canViewWorkspaces
                            ? String(localized: "settings.capability.readOnly", defaultValue: "Read-Only")
                            : String(localized: "settings.capability.off", defaultValue: "Off")
                    )
                    capabilityRow(
                        title: String(localized: "settings.capability.globalChat", defaultValue: "Global Chat (Ultron)"),
                        symbol: "sparkles",
                        enabled: store.canUseGlobalChat,
                        offLabel: String(localized: "settings.capability.off", defaultValue: "Off")
                    )
                } header: {
                    Text(String(localized: "settings.mobileAccess", defaultValue: "Mobile Access"))
                } footer: {
                    Text(String(
                        localized: "settings.mobileAccess.footer",
                        defaultValue: "Change these permissions on your computer in Programa Settings → Integrations → Mobile Access."
                    ))
                }

                if store.supportsTerminalStream {
                    Section {
                        Toggle(isOn: Binding(
                            get: { store.prefersTerminalStream }, set: { store.prefersTerminalStream = $0 }
                        )) {
                            Label(
                                String(localized: "settings.liveStream", defaultValue: "Live stream (beta)"),
                                systemImage: "terminal"
                            )
                        }
                    } footer: {
                        Text(String(
                            localized: "settings.liveStream.footer",
                            defaultValue: "Terminals update as they run, up to ten times a second. If one looks wrong, turn this off."
                        ))
                    }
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

                CompanionHelpSection()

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
        offLabel: String
    ) -> some View {
        statusRow(
            title: title,
            symbol: symbol,
            value: enabled ? String(localized: "settings.capability.on", defaultValue: "On") : offLabel,
            color: enabled ? .green : .secondary
        )
    }

    private func statusRow(title: String, symbol: String, value: String, color: Color) -> some View {
        let status = HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(value).font(.subheadline.weight(.medium))
        }
        return Label {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(title)
                    Spacer(minLength: 12)
                    status
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                    status
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value))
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
