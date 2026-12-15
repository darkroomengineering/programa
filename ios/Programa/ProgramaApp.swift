import SwiftUI

struct MacWorkspaceShareLink: View {
    let referenceID: UUID

    var body: some View {
        if let url = URL(string: "programa://workspace/\(referenceID.uuidString.lowercased())") {
            ShareLink(item: url) {
                Label(
                    String(localized: "thread.shareMac", defaultValue: "Share Workspace Link"),
                    systemImage: "square.and.arrow.up"
                )
            }
        }
    }
}

struct ConnectionBanner: View {
    let issue: CompanionIssue
    let isReconnecting: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isReconnecting ? "arrow.triangle.2.circlepath" : "wifi.slash")
                .font(.body.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(
                    isReconnecting
                        ? String(localized: "settings.connection.reconnecting", defaultValue: "Reconnecting…")
                        : String(localized: "settings.connection.offline", defaultValue: "Offline")
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

                Text(issue.label)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button(action: onRetry) {
                if isReconnecting {
                    ProgressView()
                        .controlSize(.small)
                        .frame(minWidth: 44, minHeight: 44)
                } else {
                    Text(String(localized: "common.retryShort", defaultValue: "Retry"))
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isReconnecting)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.orange.opacity(0.25), lineWidth: 0.5)
        )
    }
}

@main struct ProgramaApp: App {
    @UIApplicationDelegateAdaptor(ProgramaAppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            ProgramaHome(store: delegate.store)
        }
    }
}

private struct ProgramaHome: View {
    private enum AppTab: Hashable {
        case workspaces
        case ultron
    }

    private enum Route: Hashable {
        case workspace(workspaceID: UUID, initialSurfaceID: UUID?)
    }

    private struct ForegroundActivity: Equatable {
        let scene: ScenePhase
        let paired: Bool
    }

    private struct PushActivity: Equatable {
        let foreground: Bool
        let paired: Bool
        let supported: Bool
    }

    private struct NotificationActivity: Equatable {
        let paired: Bool
        let token: String?
        let foreground: Bool
    }

    @Environment(\.scenePhase) private var scenePhase
    let store: CompanionStore
    @State private var selectedTab: AppTab = .workspaces
    @State private var path: [Route] = []
    @State private var showNewWorkspace = false
    @State private var showSettings = false
    @State private var showForget = false
    @State private var wasPairing = false
    @State private var pairingSuccessTrigger = 0
    @State private var workspaceCreatedTrigger = 0
    @State private var destructiveWarningTrigger = 0
    @State private var pendingExternalPairPayload: String?
    private var notifications: NotificationBridge { store.notifications }

    private var isConnectionPairing: Bool {
        if case .pairing = store.connection { return true }
        return false
    }

    private var isConnectionOnline: Bool {
        if case .online = store.connection { return true }
        return false
    }

    var body: some View {
        Group {
            switch store.connection {
            case .loading, .forgetting:
                ProgressView()
            case .unpaired, .pairing:
                NavigationStack {
                    PairMacView(store: store)
                        .navigationTitle(String(localized: "thread.role.programa", defaultValue: "Programa"))
                }
            case .sample:
                OfflineSampleView(exit: store.exitSample)
            case let .online(mac), let .offline(mac, _):
                if store.canUseGlobalChat {
                    TabView(selection: $selectedTab) {
                        workspacesStack(mac: mac)
                            .tabItem {
                                Label(
                                    String(localized: "tab.workspaces", defaultValue: "Workspaces"),
                                    systemImage: "square.stack.3d.up"
                                )
                            }
                            .tag(AppTab.workspaces)

                        ultronStack
                            .tabItem {
                                Label(
                                    String(localized: "tab.ultron", defaultValue: "Ultron"),
                                    systemImage: "sparkles"
                                )
                            }
                            .tag(AppTab.ultron)
                    }
                } else {
                    workspacesStack(mac: mac)
                }
            }
        }
        .task(id: ForegroundActivity(scene: scenePhase, paired: store.connection.mac != nil)) {
            switch scenePhase {
            case .active:
                await store.pollWhileActive()
            case .background:
                await store.suspend()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .task(id: PushActivity(foreground: scenePhase != .background, paired: store.connection.mac != nil, supported: store.supportsPush)) {
            if scenePhase != .background {
                await store.streamPushes()
            }
        }
        .task(id: store.connection.mac != nil) {
            if store.connection.mac != nil {
                await notifications.enable(for: store)
            }
        }
        .task(id: NotificationActivity(
            paired: store.connection.mac != nil,
            token: notifications.deviceToken,
            foreground: scenePhase == .active
        )) {
            if scenePhase == .active, store.connection.mac != nil, let token = notifications.deviceToken {
                await store.registerPushToken(token)
            }
        }
        .onChange(of: store.pairingGeneration) { _, _ in
            pendingExternalPairPayload = nil
        }
        .onChange(of: notifications.route, initial: true) { _, route in
            handleNotificationRoute(route)
        }
        .onChange(of: store.canViewWorkspaces) { _, _ in
            handleNotificationRoute(notifications.route)
        }
        .onChange(of: store.workspaceIssue) { _, issue in
            if issue == .disabled {
                path.removeAll()
                showNewWorkspace = false
            }
            handleNotificationRoute(notifications.route)
        }
        .onChange(of: store.canUseGlobalChat) { _, enabled in
            if !enabled && selectedTab == .ultron {
                selectedTab = .workspaces
            }
        }
        .onChange(of: store.canCreateWorkspaces) { _, enabled in
            if !enabled { showNewWorkspace = false }
        }
        .onChange(of: store.accessDenied) { _, denied in
            if denied {
                showNewWorkspace = false
                path.removeAll()
            }
        }
        .onChange(of: isConnectionPairing) { _, pairing in
            if pairing { wasPairing = true }
        }
        .onChange(of: isConnectionOnline) { _, online in
            if online && wasPairing {
                wasPairing = false
                pairingSuccessTrigger += 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .programaOpenDestination)) { notification in
            guard let raw = notification.object as? String,
                  let destination = ProgramaIOSDestination(rawValue: raw) else { return }
            switch destination {
            case .missionControl:
                selectedTab = .workspaces
                path.removeAll()
            case .ultron:
                selectedTab = store.canUseGlobalChat ? .ultron : .workspaces
                path.removeAll()
            }
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
        .alert(
            String(localized: "pair.external.confirmTitle", defaultValue: "Pair with Computer?"),
            isPresented: Binding(
                get: { pendingExternalPairPayload != nil },
                set: { if !$0 { pendingExternalPairPayload = nil } }
            )
        ) {
            Button(String(localized: "pair.external.connect", defaultValue: "Connect")) {
                guard let payload = pendingExternalPairPayload else { return }
                pendingExternalPairPayload = nil
                let generation = store.pairingGeneration
                Task {
                    await store.launch()
                    guard generation == store.pairingGeneration, case .unpaired = store.connection else { return }
                    _ = await store.pair(payload, deviceName: UIDevice.current.name)
                }
            }
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel) {
                pendingExternalPairPayload = nil
            }
        } message: {
            Text(String(
                localized: "pair.external.confirmMessage",
                defaultValue: "Only connect if you initiated this pairing link from your own computer."
            ))
        }
        .sheet(isPresented: $showSettings) {
            if let mac = store.connection.mac {
                SettingsView(store: store, mac: mac) {
                    path.removeAll()
                }
            }
        }
        .sheet(isPresented: $showNewWorkspace) {
            NewWorkspaceSheet(store: store) { workspaceID in
                workspaceCreatedTrigger += 1
                selectedTab = .workspaces
                path = [.workspace(workspaceID: workspaceID, initialSurfaceID: nil)]
            }
        }
        .confirmationDialog(
            String(localized: "devices.forgetComputerTitle", defaultValue: "Forget this computer?"),
            isPresented: $showForget,
            titleVisibility: .visible
        ) {
            Button(String(localized: "devices.forgetComputer", defaultValue: "Forget Computer"), role: .destructive) {
                Task {
                    await store.forgetMac()
                    path.removeAll()
                }
            }
        } message: {
            Text(String(
                localized: "devices.forgetComputerMessage",
                defaultValue: "Workspaces stay on your computer. You can pair with it again any time."
            ))
        }
        .sensoryFeedback(.success, trigger: pairingSuccessTrigger)
        .sensoryFeedback(.success, trigger: workspaceCreatedTrigger)
        .sensoryFeedback(.warning, trigger: destructiveWarningTrigger)
    }

    // MARK: - Root Stacks

    private func workspacesStack(mac: PairedMac) -> some View {
        NavigationStack(path: $path) {
            WorkspacesHomeView(
                store: store,
                mac: mac,
                onOpenWorkspace: { workspaceID, surfaceID in
                    path.append(.workspace(workspaceID: workspaceID, initialSurfaceID: surfaceID))
                },
                onNewWorkspace: { showNewWorkspace = true },
                onOpenSettings: { showSettings = true },
                onForgetMac: {
                    destructiveWarningTrigger += 1
                    showForget = true
                }
            )
            .navigationDestination(for: Route.self) { route in
                switch route {
                case let .workspace(workspaceID, initialSurfaceID):
                    WorkspaceDetailView(
                        store: store,
                        workspaceID: workspaceID,
                        initialSurfaceID: initialSurfaceID
                    )
                }
            }
        }
    }

    private var ultronStack: some View {
        NavigationStack {
            GlobalChatScreen(
                isVisible: selectedTab == .ultron,
                request: store.global,
                pushed: store.globalPush,
                isLive: store.streaming,
                openWorkspace: { workspaceID in
                    selectedTab = .workspaces
                    path = [.workspace(workspaceID: workspaceID, initialSurfaceID: nil)]
                },
                liveTerminal: store.supportsLiveTerminal ? { store.liveTerminal(workspaceID: $0, surfaceID: $1) } : nil,
                waitingCount: store.attentionCount,
                onOpenWorkspaces: {
                    selectedTab = .workspaces
                    path.removeAll()
                }
            )
            .navigationTitle(String(localized: "tab.ultron", defaultValue: "Ultron"))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Label(
                            String(localized: "settings.title", defaultValue: "Settings"),
                            systemImage: "gearshape"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Routing

    private func handleNotificationRoute(_ route: NotificationRoute?) {
        guard let route, route == notifications.route else { return }
        if store.workspaceIssue == .disabled || (!store.supportsWorkspaces && store.globalIssue == .disabled) {
            notifications.clearRoute()
            return
        }
        guard store.connection.mac != nil else { return }
        if store.canViewWorkspaces || store.workspace(id: route.workspaceID) != nil {
            selectedTab = .workspaces
            path = [.workspace(workspaceID: route.workspaceID, initialSurfaceID: route.surfaceID)]
            notifications.clearRoute()
        }
    }

    private func handleOpenURL(_ url: URL) {
        guard url.scheme?.lowercased() == "programa" else { return }
        if case .sample = store.connection { return }
        let generation = store.pairingGeneration
        switch url.host?.lowercased() {
        case "pair":
            let payload = url.absoluteString
            Task {
                await store.launch()
                guard generation == store.pairingGeneration, case .unpaired = store.connection else { return }
                pendingExternalPairPayload = payload
            }
        case "workspace":
            let components = url.pathComponents.dropFirst()
            guard let rawID = components.first, let uuid = UUID(uuidString: rawID) else { return }
            Task {
                await store.launch()
                guard generation == store.pairingGeneration, store.connection.mac != nil else { return }
                if store.workspaces.isEmpty {
                    await store.refreshAll()
                    guard generation == store.pairingGeneration else { return }
                }
                if let matched = store.workspace(matchingLinkID: uuid) {
                    selectedTab = .workspaces
                    path = [.workspace(workspaceID: matched.id, initialSurfaceID: nil)]
                }
            }
        default:
            break
        }
    }
}
