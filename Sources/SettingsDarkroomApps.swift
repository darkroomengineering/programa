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
            case .open, .sessions: String(localized: "settings.apps.launch", defaultValue: "Open")
            case .settings: String(localized: "settings.apps.manage", defaultValue: "Manage Access…")
            }
        }

        func accessibilityLabel(for peer: DarkroomPeer) -> String {
            switch self {
            case .open: String(localized: "settings.apps.openLabel", defaultValue: "Open \(peer.title)")
            case .sessions: String(localized: "settings.apps.sessions", defaultValue: "Open NoteTaker sessions")
            case .settings: String(localized: "settings.apps.accessLabel", defaultValue: "Manage access in \(peer.title)")
            }
        }
    }

    func settingsActions(for status: Status?) -> [SettingsAction] {
        guard let status, status.present, status.verified, status.state != .notInstalled,
              status.path?.isEmpty == false, status.version?.isEmpty == false,
              status.app == rawValue, status.bundleID == bundleID else { return [] }
        if status.state == .incompatible { return [.open] }
        return [self == .notetaker ? .sessions : .open, .settings(self)]
    }

    func website(for status: Status?) -> URL? {
        guard let status, status.app == rawValue, status.bundleID == bundleID,
              status.state == .notInstalled, !status.present, !status.verified, !status.running,
              status.path == nil, status.version == nil, status.access == .unknown,
              status.capabilities.isEmpty else { return nil }
        return switch self {
        case .browsee: URL(string: "https://browsee.app/")
        case .mesinyer: URL(string: "https://mesinyer.darkroom.engineering/")
        case .notetaker: URL(string: "https://notetaker.darkroom.engineering/")
        }
    }

    func allowsSettingsAction(
        _ action: SettingsAction, displayed: Status?, verifiedURL: URL, version: String,
        advertisesStatus: Bool, hasVerifiedHelper: Bool
    ) -> Bool {
        // Discovery can select a different signed copy between rendering a row and clicking it.
        guard let displayed, displayed.path == verifiedURL.path, !version.isEmpty, displayed.version == version,
              settingsActions(for: displayed).contains(action) else { return false }
        return action == .open || (advertisesStatus && hasVerifiedHelper)
    }
}

struct SettingsDarkroomApps: View {
    typealias Statuses = [DarkroomPeer: DarkroomPeer.Status]
    enum Discovery {
        enum Origin {
            case automatic, manual

            var announcement: String? {
                self == .manual ? String(localized: "settings.apps.refreshed", defaultValue: "App check complete.") : nil
            }
        }

        case checking(previous: Statuses, origin: Origin, id: UUID = UUID())
        case loaded(Statuses, origin: Origin = .automatic)

        var confirmation: String? {
            guard case .loaded(_, let origin) = self else { return nil }
            return origin.announcement
        }

        var statuses: Statuses {
            switch self {
            case .checking(let previous, _, _): previous
            case .loaded(let statuses, _): statuses
            }
        }

        var request: UUID? {
            if case .checking(_, _, let id) = self { return id }
            return nil
        }

        mutating func start(_ origin: Origin) {
            // Activation and launch events can restart a check while the user waits for its announcement.
            if case .checking(_, .manual, _) = self {
                self = .checking(previous: statuses, origin: .manual)
            } else {
                self = .checking(previous: statuses, origin: origin)
            }
        }

        mutating func finish(_ results: Statuses, for id: UUID) -> Origin? {
            guard case .checking(_, let origin, id) = self, results.count == DarkroomPeer.allCases.count else { return nil }
            self = .loaded(results, origin: origin)
            return origin
        }
    }

    @AppStorage(ScopedAgentStatusPublisher.preferenceKey) private var shareAgentStatus = ScopedAgentStatusPublisher.defaultEnabled
    @State private var discovery = Discovery.checking(previous: [:], origin: .automatic)
    @State private var openErrors: [DarkroomPeer: String] = [:]

    var body: some View {
        Section {
            ForEach(DarkroomPeer.allCases, id: \.self) { peer in
                appRow(peer, status: discovery.statuses[peer])
            }
            if let confirmation = discovery.confirmation {
                Text(confirmation).font(.callout).foregroundStyle(.secondary)
            }
            if ScopedAgentStatusPublisher.available {
                Toggle(isOn: $shareAgentStatus) {
                    Text(String(localized: "settings.apps.mesinyer.shareAgentStatus", defaultValue: "Share agent status with Mesinyer"))
                    Text(String(
                        localized: "settings.apps.mesinyer.shareAgentStatus.description",
                        defaultValue: "Mesinyer uses workspace and pane IDs to count working, blocked, and idle agents on this Mac. Messages stay private."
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
                Button(String(localized: "settings.apps.refresh", defaultValue: "Refresh")) {
                    recheck(.manual)
                }
                .buttonStyle(.borderless)
                .disabled(discovery.request != nil)
                .accessibilityLabel(String(localized: "settings.apps.refreshLabel", defaultValue: "Refresh apps"))
                .accessibilityIdentifier("SettingsDarkroomAppsRefresh")
            }
        }
        .task(id: discovery.request) { [request = discovery.request] in
            if let request { await refresh(for: request) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recheck(.automatic)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification))) { note in
            guard NSApp.isActive,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  DarkroomPeer.allCases.contains(where: { $0.bundleID == app.bundleIdentifier }) else { return }
            recheck(.automatic)
        }
    }

    private func appRow(_ peer: DarkroomPeer, status: DarkroomPeer.Status?) -> some View {
        let actions = peer.settingsActions(for: status)
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Text(verbatim: peer.title).fontWeight(.medium)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    buttons(actions, for: peer, displayed: status)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: peer.title).fontWeight(.medium)
                    buttons(actions, for: peer, displayed: status)
                }
            }
            Text(verbatim: detail(peer, status: status, actions: actions))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if actions.contains(.sessions) {
                Text(String(localized: "settings.apps.sessionsOnly", defaultValue: "Opens sessions without sharing notes."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = openErrors[peer] {
                SettingsStatusLabel(error, severity: .error)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SettingsDarkroomApp.\(peer.rawValue)")
    }

    private func buttons(
        _ actions: [DarkroomPeer.SettingsAction], for peer: DarkroomPeer, displayed: DarkroomPeer.Status?
    ) -> some View {
        HStack(spacing: 8) {
            if let website = peer.website(for: displayed) {
                let title = String(localized: "settings.apps.website", defaultValue: "Website")
                Link(destination: website) {
                    Label(title, systemImage: "arrow.up.right.square")
                }
                .accessibilityLabel(String(localized: "settings.apps.websiteLabel", defaultValue: "Open \(peer.title) website in browser"))
            }
            ForEach(actions, id: \.self) { action in
                Button(action.title) { open(peer, action: action, displayed: displayed) }
                    .accessibilityLabel(Text(verbatim: action.accessibilityLabel(for: peer)))
            }
        }
        .fixedSize()
    }

    private func detail(_ peer: DarkroomPeer, status: DarkroomPeer.Status?, actions: [DarkroomPeer.SettingsAction]) -> String {
        guard let status else {
            return String(localized: "settings.apps.checking", defaultValue: "Checking…")
        }
        guard status.present else {
            return String(localized: "settings.apps.notFound", defaultValue: "Not installed")
        }
        guard status.verified else {
            return String(localized: "settings.apps.unverified", defaultValue: "Couldn’t verify this app. Install an official release, then refresh.")
        }
        let presence = status.running
            ? String(localized: "settings.apps.running", defaultValue: "Running")
            : String(localized: "settings.apps.closed", defaultValue: "Installed")
        if actions.isEmpty || status.state == .incompatible {
            return presence + " · " + String(localized: "settings.apps.update", defaultValue: "Update the app to connect it to Programa.")
        }
        if status.state == .unavailable || (status.state == .notRunning && status.running) {
            return presence + " · " + String(localized: "settings.apps.tryAgain", defaultValue: "Couldn’t check the connection. Select Refresh to try again.")
        }
        switch status.state {
        case .disabled, .denied:
            switch peer {
            case .browsee:
                return presence + " · " + String(localized: "settings.apps.browsee.reviewAccess", defaultValue: "Tab access is off. Review Permissions in Browsee.")
            case .mesinyer:
                return presence + " · " + String(localized: "settings.apps.mesinyer.reviewAccess", defaultValue: "Review workspace access in Mesinyer’s AI Tools settings.")
            case .notetaker:
                return presence + " · " + String(localized: "settings.apps.accessDisabled", defaultValue: "Access disabled")
            }
        default:
            break
        }

        guard peer != .notetaker, status.access == .allowed else { return presence }
        let capability = peer == .browsee
            ? String(localized: "settings.apps.browsee.allowed", defaultValue: "Available to Programa panes")
            : String(localized: "settings.apps.mesinyer.allowed", defaultValue: "Access follows workspace permissions")
        return presence + " · " + capability
    }

    private func recheck(_ origin: Discovery.Origin) {
        openErrors.removeAll()
        discovery.start(origin)
    }

    @MainActor
    private func refresh(for request: UUID) async {
        let results = await withTaskGroup(of: (DarkroomPeer, DarkroomPeer.Status).self) { group in
            for peer in DarkroomPeer.allCases {
                group.addTask(priority: .utility) { (peer, peer.status()) }
            }
            var statuses: Statuses = [:]
            for await (peer, status) in group { statuses[peer] = status }
            return statuses
        }
        guard !Task.isCancelled, let completion = discovery.finish(results, for: request) else { return }
        if let message = completion.announcement { announceStatus(message) }
    }

    private func open(
        _ peer: DarkroomPeer, action: DarkroomPeer.SettingsAction, displayed: DarkroomPeer.Status?
    ) {
        openErrors.removeValue(forKey: peer)
        Task { @MainActor in
            let install = await Task.detached(priority: .userInitiated) { peer.installation() }.value
            guard let install, install.verified,
                  peer.allowsSettingsAction(
                    action, displayed: displayed, verifiedURL: install.url, version: install.version,
                    advertisesStatus: install.advertisesStatus, hasVerifiedHelper: install.entryPoint != nil
                  ) else {
                // The check caused by this failure must leave its explanation visible.
                discovery.start(.automatic)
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
