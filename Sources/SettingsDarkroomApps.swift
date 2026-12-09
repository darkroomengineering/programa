import AppKit
import SwiftUI

struct SettingsDarkroomApps: View {
    @AppStorage(ScopedAgentStatusPublisher.preferenceKey) private var shareAgentStatus = ScopedAgentStatusPublisher.defaultEnabled
    @State private var statuses: [DarkroomPeer: DarkroomPeer.Status] = [:]
    @State private var openErrors: [DarkroomPeer: String] = [:]
    @State private var refreshing = false

    var body: some View {
        Section {
            ForEach(DarkroomPeer.allCases, id: \.self) { peer in
                appRow(peer, status: statuses[peer])
            }
            if ScopedAgentStatusPublisher.available {
                Toggle(
                    String(localized: "settings.apps.mesinyer.shareAgentStatus", defaultValue: "Share Programa agent status with Mesinyer"),
                    isOn: $shareAgentStatus
                )
                .onChange(of: shareAgentStatus) { _, _ in
                    ScopedAgentStatusPublisher.shared.applyPreference()
                }
                Text(String(
                    localized: "settings.apps.mesinyer.shareAgentStatus.description",
                    defaultValue: "Lets Mesinyer see whether agents in your Programa workspaces are working, blocked, or idle."
                ))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button(String(localized: "settings.apps.refresh", defaultValue: "Refresh")) {
                    Task { await refresh(announce: true) }
                }
                .accessibilityIdentifier("SettingsDarkroomAppsRefresh")
                if refreshing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
            }
        } header: {
            Text(SettingsItem.discoveredApps.title())
                .settingsRow(anchor: SettingsItem.discoveredApps.rawValue, managedKeys: [])
        }
        .task { await refresh(announce: false) }
    }

    @ViewBuilder
    private func appRow(_ peer: DarkroomPeer, status: DarkroomPeer.Status?) -> some View {
        let title = peer.title
        let detail = status.map { [presence($0), access($0)] } ?? [
            String(localized: "settings.apps.checking", defaultValue: "Checking availability…")
        ]
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    statusLabel(title, lines: detail)
                    Spacer(minLength: 0)
                    openButton(peer, title: title, status: status)
                }
                VStack(alignment: .leading, spacing: 10) {
                    statusLabel(title, lines: detail)
                    openButton(peer, title: title, status: status)
                }
            }
            .accessibilityIdentifier("SettingsDarkroomApp.\(peer.rawValue)")
            if let note = guidance(peer, status: status) {
                Text(note).font(.subheadline).foregroundStyle(.secondary)
            }
            if let error = openErrors[peer] {
                Text(error).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private func statusLabel(_ title: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
            Text(verbatim: lines.joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func openButton(_ peer: DarkroomPeer, title: String, status: DarkroomPeer.Status?) -> some View {
        if status?.verified == true {
            Button(String(localized: "settings.apps.open", defaultValue: "Open \(title)")) { open(peer) }
                .fixedSize()
        }
    }

    private func presence(_ status: DarkroomPeer.Status) -> String {
        if !status.present {
            return String(localized: "settings.apps.notFound", defaultValue: "Not found")
        }
        if !status.verified {
            return String(localized: "settings.apps.unverifiedPresence", defaultValue: "Unverified installation")
        }
        if status.state == .incompatible {
            return String(localized: "settings.apps.incompatible", defaultValue: "Incompatible version")
        }
        if !status.running {
            return String(localized: "settings.apps.closed", defaultValue: "Installed · Closed")
        }
        if status.state == .ready {
            return String(localized: "settings.apps.ready", defaultValue: "Ready")
        }
        return String(localized: "settings.apps.running", defaultValue: "Running")
    }

    private func access(_ status: DarkroomPeer.Status) -> String {
        switch status.access {
        case .allowed:
            return status.app == DarkroomPeer.browsee.rawValue
                ? String(localized: "settings.apps.browsee.allowed", defaultValue: "Available to Programa panes")
                : String(localized: "settings.apps.mesinyer.allowed", defaultValue: "Access follows workspace permissions")
        case .denied:
            return String(localized: "settings.apps.accessDenied", defaultValue: "Access denied")
        case .disabled:
            return String(localized: "settings.apps.accessDisabled", defaultValue: "Access disabled")
        case .unknown:
            return String(localized: "settings.apps.accessUnknown", defaultValue: "Access unknown")
        }
    }

    private func guidance(_ peer: DarkroomPeer, status: DarkroomPeer.Status?) -> String? {
        guard let status else { return nil }
        if !status.verified {
            return status.present
                ? String(localized: "settings.apps.unverified", defaultValue: "Install a signed release, then refresh.")
                : String(localized: "settings.apps.install", defaultValue: "Refresh after installing the app.")
        }
        if status.state == .unavailable || (status.state == .notRunning && status.running) {
            return String(localized: "settings.apps.tryAgain", defaultValue: "The app did not confirm readiness. Refresh to check again.")
        }
        switch status.state {
        case .incompatible:
            return String(localized: "settings.apps.update", defaultValue: "Update the app to a release that supports Darkroom app discovery.")
        case .denied, .disabled:
            switch peer {
            case .browsee:
                return String(localized: "settings.apps.browsee.reviewAccess", defaultValue: "In Browsee Settings, open Access and review “Let other apps control my tabs”.")
            case .mesinyer:
                return String(localized: "settings.apps.mesinyer.reviewAccess", defaultValue: "In Mesinyer, open Settings → AI Tools and review access for the workspace.")
            case .notetaker:
                return nil
            }
        default:
            return nil
        }
    }

    @MainActor
    private func refresh(announce: Bool) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let results = await Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: DarkroomPeer.allCases.map { ($0, $0.status()) })
        }.value
        guard !Task.isCancelled else { return }
        statuses = results
        openErrors.removeAll()
        if announce {
            announceStatus(String(localized: "settings.apps.refreshed", defaultValue: "App status updated."))
        }
    }

    private func open(_ peer: DarkroomPeer) {
        openErrors.removeValue(forKey: peer)
        Task { @MainActor in
            let install = await Task.detached(priority: .utility) { peer.installation() }.value
            guard let install, install.verified else {
                let detail = String(localized: "settings.apps.openFailed", defaultValue: "The app couldn’t be opened. Refresh and try again.")
                openErrors[peer] = detail
                announceStatus(detail)
                return
            }
            NSWorkspace.shared.openApplication(at: install.url, configuration: .init()) { _, error in
                guard error != nil else { return }
                Task { @MainActor in
                    let detail = String(localized: "settings.apps.openFailed", defaultValue: "The app couldn’t be opened. Refresh and try again.")
                    openErrors[peer] = detail
                    announceStatus(detail)
                }
            }
        }
    }

    @MainActor
    private func announceStatus(_ message: String) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: message,
            .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }
}
