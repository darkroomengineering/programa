import AppKit
import Combine
import SwiftUI

extension DarkroomPeer {
    enum SettingsAction: Hashable {
        case open
        case sessions
        case settings(DarkroomPeer)

        var url: URL? {
            switch self {
            case .open: nil
            case .sessions: URL(string: "notetaker://sessions")
            case .settings(.notetaker): URL(string: "notetaker://settings/integrations")
            case .settings(.browsee): URL(string: "browsee://settings/access")
            case .settings(.mesinyer): URL(string: "mesinyer://settings/ai-tools")
            }
        }

        var title: String {
            switch self {
            case .open: String(localized: "settings.apps.launch", defaultValue: "Open")
            case .sessions: String(localized: "settings.apps.sessions", defaultValue: "Open Sessions")
            case .settings: String(localized: "settings.apps.manage", defaultValue: "Manage Access…")
            }
        }
    }

    func settingsActions(for status: Status?) -> [SettingsAction] {
        guard let status, status.present, status.verified,
              status.app == rawValue, status.bundleID == bundleID else { return [] }
        if status.state == .incompatible { return [.open] }
        return [self == .notetaker ? .sessions : .open, .settings(self)]
    }
}

struct SettingsDarkroomApps: View {
    private typealias Statuses = [DarkroomPeer: DarkroomPeer.Status]
    private enum Discovery {
        case checking(previous: Statuses, announce: Bool, id: UUID = UUID())
        case loaded(Statuses)

        var statuses: Statuses {
            switch self {
            case .checking(let previous, _, _): previous
            case .loaded(let statuses): statuses
            }
        }

        var request: UUID? {
            if case .checking(_, _, let id) = self { return id }
            return nil
        }
    }

    @AppStorage(ScopedAgentStatusPublisher.preferenceKey) private var shareAgentStatus = ScopedAgentStatusPublisher.defaultEnabled
    @State private var discovery = Discovery.checking(previous: [:], announce: false)
    @State private var openErrors: [DarkroomPeer: String] = [:]

    var body: some View {
        Section {
            ForEach(DarkroomPeer.allCases, id: \.self) { peer in
                appRow(peer, status: discovery.statuses[peer])
            }
            if ScopedAgentStatusPublisher.available {
                Toggle(isOn: $shareAgentStatus) {
                    Text(String(localized: "settings.apps.mesinyer.shareAgentStatus", defaultValue: "Share agent status with Mesinyer"))
                    Text(String(
                        localized: "settings.apps.mesinyer.shareAgentStatus.description",
                        defaultValue: "Show whether agents are working, blocked, or idle without sharing their messages."
                    ))
                }
                .onChange(of: shareAgentStatus) { _, _ in
                    ScopedAgentStatusPublisher.shared.applyPreference()
                }
            }
        } header: {
            HStack {
                Text(SettingsItem.discoveredApps.title())
                    .settingsRow(anchor: SettingsItem.discoveredApps.rawValue, managedKeys: [])
                Spacer()
                if discovery.request != nil {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
                Button {
                    discovery = .checking(previous: discovery.statuses, announce: true)
                } label: {
                    Label(String(localized: "settings.apps.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(discovery.request != nil)
                .accessibilityIdentifier("SettingsDarkroomAppsRefresh")
            }
        }
        .task(id: discovery.request) { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            discovery = .checking(previous: discovery.statuses, announce: false)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification))) { note in
            guard NSApp.isActive,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  DarkroomPeer.allCases.contains(where: { $0.bundleID == app.bundleIdentifier }) else { return }
            discovery = .checking(previous: discovery.statuses, announce: false)
        }
    }

    private func appRow(_ peer: DarkroomPeer, status: DarkroomPeer.Status?) -> some View {
        let actions = peer.settingsActions(for: status)
        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Text(verbatim: peer.title)
                    Spacer(minLength: 0)
                    buttons(actions, for: peer)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: peer.title)
                    buttons(actions, for: peer)
                }
            }
            Text(verbatim: detail(peer, status: status))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = openErrors[peer] {
                Text(error).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SettingsDarkroomApp.\(peer.rawValue)")
    }

    private func buttons(_ actions: [DarkroomPeer.SettingsAction], for peer: DarkroomPeer) -> some View {
        HStack(spacing: 8) {
            ForEach(actions, id: \.self) { action in
                Button(action.title) { open(peer, action: action) }
                    .accessibilityLabel(Text(verbatim: "\(peer.title), \(action.title)"))
            }
        }
        .fixedSize()
    }

    private func detail(_ peer: DarkroomPeer, status: DarkroomPeer.Status?) -> String {
        guard let status else {
            return String(localized: "settings.apps.checking", defaultValue: "Checking availability…")
        }
        guard status.present else {
            return String(localized: "settings.apps.notFound", defaultValue: "Not installed")
        }
        guard status.verified else {
            return String(localized: "settings.apps.unverified", defaultValue: "Install a signed release, then refresh.")
        }
        if status.state == .unavailable || (status.state == .notRunning && status.running) {
            return String(localized: "settings.apps.tryAgain", defaultValue: "The app did not confirm readiness. Refresh to check again.")
        }
        switch status.state {
        case .incompatible:
            return String(localized: "settings.apps.update", defaultValue: "Update the app to connect it to Programa.")
        case .disabled, .denied:
            switch peer {
            case .browsee:
                return String(localized: "settings.apps.browsee.reviewAccess", defaultValue: "Tab access is off. Review Permissions in Browsee.")
            case .mesinyer:
                return String(localized: "settings.apps.mesinyer.reviewAccess", defaultValue: "Review workspace access in Mesinyer’s AI Tools settings.")
            case .notetaker:
                return String(localized: "settings.apps.accessDisabled", defaultValue: "Access disabled")
            }
        default:
            break
        }

        let presence = status.running
            ? String(localized: "settings.apps.running", defaultValue: "Running")
            : String(localized: "settings.apps.closed", defaultValue: "Installed · Closed")
        if peer == .notetaker {
            return presence + " · " + String(localized: "settings.apps.sessionsOnly", defaultValue: "Opens sessions without sharing notes")
        }
        guard status.access == .allowed else { return presence }
        let ready = status.running ? String(localized: "settings.apps.ready", defaultValue: "Ready") : presence
        let capability = peer == .browsee
            ? String(localized: "settings.apps.browsee.allowed", defaultValue: "Available to Programa panes")
            : String(localized: "settings.apps.mesinyer.allowed", defaultValue: "Access follows workspace permissions")
        return ready + " · " + capability
    }

    @MainActor
    private func refresh() async {
        guard case .checking(_, let announce, let request) = discovery else { return }
        let results = await withTaskGroup(of: (DarkroomPeer, DarkroomPeer.Status).self) { group in
            for peer in DarkroomPeer.allCases {
                group.addTask(priority: .utility) { (peer, peer.status()) }
            }
            var statuses: Statuses = [:]
            for await (peer, status) in group { statuses[peer] = status }
            return statuses
        }
        guard !Task.isCancelled, discovery.request == request else { return }
        discovery = .loaded(results)
        openErrors.removeAll()
        if announce {
            announceStatus(String(localized: "settings.apps.refreshed", defaultValue: "App status updated."))
        }
    }

    private func open(_ peer: DarkroomPeer, action: DarkroomPeer.SettingsAction) {
        openErrors.removeValue(forKey: peer)
        Task { @MainActor in
            let install = await Task.detached(priority: .userInitiated) { peer.installation() }.value
            guard let install, install.verified, action == .open || install.advertisesStatus else {
                showOpenError(peer)
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.allowsRunningApplicationSubstitution = false
            do {
                if let link = action.url {
                    try await NSWorkspace.shared.open([link], withApplicationAt: install.url, configuration: configuration)
                } else {
                    try await NSWorkspace.shared.openApplication(at: install.url, configuration: configuration)
                }
            } catch {
                showOpenError(peer)
            }
        }
    }

    private func showOpenError(_ peer: DarkroomPeer) {
        let detail = String(localized: "settings.apps.openFailed", defaultValue: "The app couldn’t be opened. Refresh and try again.")
        openErrors[peer] = detail
        announceStatus(detail)
    }

    @MainActor
    private func announceStatus(_ message: String) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: message,
            .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }
}
