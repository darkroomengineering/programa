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

    private var connectionStatus: (label: String, color: Color) {
        if isReconnecting {
            return (String(localized: "settings.connection.reconnecting", defaultValue: "Reconnecting…"), .orange)
        }
        switch store.connection {
        case .online:
            return (String(localized: "settings.connection.online", defaultValue: "Online"), .green)
        case .offline, .sample:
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

    private var remoteControlStatus: (label: String, color: Color) {
        if store.globalIssue == .disabled || !store.supportsGlobalChat {
            return (String(localized: "settings.remoteControl.off", defaultValue: "Off"), .red)
        }
        switch store.allowsTerminalControl {
        case true:
            return (String(localized: "settings.remoteControl.enabled", defaultValue: "Enabled"), .green)
        case false:
            return (String(localized: "settings.remoteControl.readOnly", defaultValue: "Read-only"), .orange)
        case nil:
            return (String(localized: "settings.remoteControl.unknown", defaultValue: "Unknown"), .secondary)
        }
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
                Section(String(localized: "settings.macConnection", defaultValue: "Mac Connection")) {
                    LabeledContent {
                        Text(connectionStatus.label)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(connectionStatus.color.opacity(0.16), in: Capsule())
                            .foregroundStyle(connectionStatus.color)
                    } label: {
                        Label(mac.name, systemImage: "desktopcomputer")
                    }

                    if let issue = offlineIssue {
                        Text(issue.label)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    LabeledContent {
                        Text(remoteControlStatus.label)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(remoteControlStatus.color.opacity(0.16), in: Capsule())
                            .foregroundStyle(remoteControlStatus.color)
                    } label: {
                        Label(
                            String(localized: "settings.remoteControl", defaultValue: "Terminal Access"),
                            systemImage: "iphone.radiowaves.left.and.right"
                        )
                    }

                    if store.globalIssue == .disabled {
                        Text(String(
                            localized: "settings.remoteControl.offHint",
                            defaultValue: "On your computer, open Programa Settings → Integrations → Mobile Access and turn on Share Global Chat."
                        ))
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
                                    : String(localized: "mission.refresh", defaultValue: "Refresh"),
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
                            String(localized: "devices.forgetMenu", defaultValue: "Forget Mac…"),
                            systemImage: "link.badge.minus"
                        )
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
                String(localized: "devices.forgetTitle", defaultValue: "Forget this Mac?"),
                isPresented: $showForgetConfirmation,
                titleVisibility: .visible
            ) {
                Button(String(localized: "devices.forget", defaultValue: "Forget Mac"), role: .destructive) {
                    Task {
                        await store.forgetMac()
                        onForgotMac()
                        dismiss()
                    }
                }
            } message: {
                Text(String(localized: "devices.forgetMessage", defaultValue: "Tasks stay on the Mac. You can pair with it again any time."))
            }
        }
    }

    private func retryConnection() {
        guard !isReconnecting else { return }
        isReconnecting = true
        Task {
            await store.refresh()
            if store.supportsGlobalChat {
                await store.refreshGlobalSnapshot()
            }
            isReconnecting = false
        }
    }

    private func refreshNotificationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationStatus = settings.authorizationStatus
    }
}
