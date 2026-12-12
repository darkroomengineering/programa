import SwiftUI

struct MacWorkspaceShareLink: View {
    let referenceID: UUID

    var body: some View {
        if let url = URL(string: "programa://workspace/\(referenceID.uuidString.lowercased())") {
            ShareLink(item: url) {
                Label(String(localized: "thread.shareMac", defaultValue: "Share Mac Workspace Link"), systemImage: "square.and.arrow.up")
            }
        }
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
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("selectedTask") private var selectedTask: String?
    let store: CompanionStore
    @State private var selectedTab: AppTab = .missionControl
    @State private var path: [Route] = []
    @State private var showComposer = false
    @State private var showTaskLauncher = false
    @State private var showSettings = false
    @State private var showForget = false
    @State private var isRetryingConnection = false
    @State private var wasPairing = false
    @State private var pairingSuccessTrigger = 0
    @State private var taskDispatchSuccessTrigger = 0
    @State private var destructiveWarningTrigger = 0
    @State private var workspaceClosure: WorkspaceClosure = .idle
    @State private var restoredSelection = false
    @State private var pendingExternalPairPayload: String?
    private var notifications: NotificationBridge { store.notifications }

    private enum AppTab: Hashable {
        case missionControl
        case ultron
    }

    private enum Route: Hashable {
        case job(UUID)
        case workspace(WorkspaceSelection)
        case workspaceFocus(workspaceID: UUID, initialSurfaceID: UUID?)
        case liveTerminal(workspaceID: UUID, surfaceID: UUID?, title: String)
        case diff(workspaceID: UUID, surfaceID: UUID)
        case inbox

        var jobID: UUID? {
            guard case let .job(id) = self else { return nil }
            return id
        }
    }

    private struct WorkspaceSelection: Hashable {
        let id: UUID
        let referenceID: UUID?

        init(_ workspace: MobileChatWorkspace) {
            id = workspace.id
            referenceID = workspace.referenceID
        }
    }

    private struct WorkspaceDetail: View {
        let store: CompanionStore
        let selection: WorkspaceSelection
        @Environment(\.scenePhase) private var scenePhase

        private var workspace: MobileChatWorkspace? {
            store.workspaceSnapshot.details?.items.first { workspace in
                if let reference = selection.referenceID { return workspace.referenceID == reference }
                return workspace.id == selection.id
            }
        }

        private var isConnectionPairing: Bool {
        if case .pairing = store.connection { return true }
        return false
    }

    private var isConnectionOnline: Bool {
        if case .online = store.connection { return true }
        return false
    }

    var body: some View {
            List {
                if let workspace {
                    Section {
                        LabeledContent(
                            String(localized: "workspaces.activity", defaultValue: "Agent Activity"),
                            value: workspace.activity?.label ?? String(localized: "workspaces.noActivity", defaultValue: "No Reported Activity")
                        )
                        if let reference = workspace.referenceID {
                            MacWorkspaceShareLink(referenceID: reference)
                        }
                        if store.supportsLiveTerminal {
                            NavigationLink {
                                LiveTerminalView(workspaceID: workspace.id, surfaceID: nil) {
                                    store.liveTerminal(workspaceID: $0, surfaceID: $1)
                                }
                            } label: {
                                Label(String(localized: "live.open", defaultValue: "Live Terminal"), systemImage: "terminal")
                            }
                        }
                    } footer: {
                        if case .lastKnown = store.workspaceSnapshot {
                            Text(String(localized: "workspaces.lastKnown", defaultValue: "Showing the last known workspace details."))
                        }
                    }
                } else {
                    Section {
                        Label(
                            String(localized: "workspaces.unavailable", defaultValue: "Workspace Details Unavailable"),
                            systemImage: "rectangle.slash"
                        )
                    }
                }
            }
            .navigationTitle(workspace?.title ?? String(localized: "workspaces.detail", defaultValue: "Workspace"))
            .navigationBarTitleDisplayMode(.inline)
            .task(id: scenePhase) {
                if scenePhase == .active { await store.refreshInbox(whileShowingWorkspace: true) }
            }
            .refreshable { await store.refresh() }
        }
    }

    private struct InboxActivity: Equatable {
        let scene: ScenePhase
        let inboxVisible: Bool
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

    private struct WorkspaceCloseRequest {
        let jobID: UUID
        let referenceID: UUID
        let title: String
    }

    private enum WorkspaceClosure {
        case idle
        case confirming(WorkspaceCloseRequest)
        case closing(UUID)
        case failed(CompanionIssue)

        var confirmation: WorkspaceCloseRequest? {
            guard case let .confirming(request) = self else { return nil }
            return request
        }

        var issue: CompanionIssue? {
            guard case let .failed(issue) = self else { return nil }
            return issue
        }
    }

    private var requestedTerminal: GlobalChatTerminalRequest? {
        notifications.route.map {
            GlobalChatTerminalRequest(id: $0.id, workspaceID: $0.workspaceID, surfaceID: $0.surfaceID, promptID: $0.promptID)
        }
    }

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
            case .sample:
                OfflineSampleView(exit: store.exitSample)
            case .unpaired, .pairing:
                NavigationStack {
                    PairMacView(store: store)
                        .navigationTitle(String(localized: "thread.role.programa", defaultValue: "Programa"))
                }
            case let .online(mac), let .offline(mac, _):
                if store.supportsGlobalChat {
                    TabView(selection: $selectedTab) {
                        NavigationStack(path: $path) {
                            MissionControlView(
                                store: store,
                                mac: mac,
                                onOpenWorkspace: { workspaceID, surfaceID in
                                    path.append(.workspaceFocus(workspaceID: workspaceID, initialSurfaceID: surfaceID))
                                },
                                onNewTask: { showTaskLauncher = true },
                                onOpenSettings: { showSettings = true },
                                onOpenLegacyInbox: { path.append(.inbox) },
                                onForgetMac: {
                                    destructiveWarningTrigger += 1
                                    showForget = true
                                }
                            )
                            .navigationDestination(for: Route.self) { route in
                                destination(for: route, mac: mac)
                            }
                        }
                        .tabItem {
                            Label(
                                String(localized: "tab.missionControl", defaultValue: "Workspaces"),
                                systemImage: "square.stack.3d.up"
                            )
                        }
                        .tag(AppTab.missionControl)

                        NavigationStack {
                            GlobalChatScreen(
                                isVisible: selectedTab == .ultron,
                                request: store.global,
                                pushed: store.globalPush,
                                isLive: store.streaming,
                                requestedTerminal: requestedTerminal,
                                liveTerminal: store.supportsLiveTerminal ? { store.liveTerminal(workspaceID: $0, surfaceID: $1) } : nil
                            )
                            .navigationTitle(String(localized: "tab.ultron", defaultValue: "Ultron"))
                            .toolbar {
                                ToolbarItem(placement: .primaryAction) {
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
                        .tabItem {
                            Label(
                                String(localized: "tab.ultron", defaultValue: "Ultron"),
                                systemImage: "sparkles"
                            )
                        }
                        .tag(AppTab.ultron)
                    }
                    .sheet(isPresented: $showTaskLauncher) {
                        DirectTaskLauncherSheet(store: store) {
                            taskDispatchSuccessTrigger += 1
                        }
                    }
                } else {
                    NavigationStack(path: $path) {
                        inbox(mac)
                            .navigationTitle(String(localized: "thread.role.programa", defaultValue: "Programa"))
                            .navigationDestination(for: Route.self) { route in
                                destination(for: route, mac: mac)
                            }
                    }
                }
            }
        }
        .task(id: InboxActivity(scene: scenePhase, inboxVisible: path.isEmpty, paired: store.connection.mac != nil)) {
            if case .sample = store.connection { return }
            switch scenePhase {
            case .active:
                await store.launch()
                guard store.connection.mac != nil else { return }
                if !restoredSelection {
                    await store.refresh()
                    if case .online = store.connection {
                        restoredSelection = true
                    }
                    if !store.supportsGlobalChat, path.isEmpty, let selectedTask, let id = UUID(uuidString: selectedTask),
                       store.job(id) != nil {
                        path = [.job(id)]
                    }
                }
                if store.supportsGlobalChat {
                    await store.refreshGlobalSnapshot()
                }
                if path.isEmpty, !store.supportsGlobalChat { await store.refreshInbox() }
            case .background:
                await store.suspend()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .task(id: PushActivity(foreground: scenePhase != .background, paired: store.connection.mac != nil, supported: store.supportsPush)) {
            if scenePhase != .background { await store.streamPushes() }
        }
        .task(id: store.connection.mac != nil) {
            await notifications.enable(for: store)
        }
        .task(id: NotificationActivity(
            paired: store.connection.mac != nil, token: notifications.deviceToken, foreground: scenePhase == .active
        )) {
            if scenePhase == .active, store.connection.mac != nil, let token = notifications.deviceToken { await store.registerPushToken(token) }
        }
        .onChange(of: notifications.route, initial: true) { _, route in
            handleNotificationRoute(route)
        }
        .onChange(of: store.supportsGlobalChat) { _, _ in
            handleNotificationRoute(notifications.route)
        }
        .onChange(of: store.globalIssue) { _, issue in
            if issue == .disabled {
                path.removeAll { route in
                    switch route {
                    case .workspaceFocus, .liveTerminal, .diff: true
                    case .inbox, .workspace, .job: false
                    }
                }
            }
            handleNotificationRoute(notifications.route)
        }
        .onChange(of: store.canLaunchTask) { _, enabled in
            if !enabled { showTaskLauncher = false }
        }
        .onChange(of: store.canStartTask) { _, enabled in
            if !enabled { showComposer = false }
        }
        .onChange(of: store.inboxRevision) { _, _ in
            path.removeAll { route in
                if case .job(let id) = route { return store.job(id) == nil }
                return false
            }
        }
        .onChange(of: store.accessDenied) { _, denied in
            if denied {
                showComposer = false
                path.removeAll()
            }
        }
        .onChange(of: path) { _, path in
            selectedTask = path.last?.jobID?.uuidString
        }
        .onChange(of: isConnectionPairing) { _, pairing in
            if pairing {
                wasPairing = true
            }
        }
        .onChange(of: isConnectionOnline) { _, online in
            if online && wasPairing {
                wasPairing = false
                pairingSuccessTrigger += 1
            }
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
        .onChange(of: store.pairingGeneration) { _, _ in
            pendingExternalPairPayload = nil
        }
        .alert(
            String(localized: "pair.external.confirmTitle", defaultValue: "Pair with Mac?"),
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
                    guard generation == store.pairingGeneration, case .unpaired = store.connection else { return }
                    _ = await store.pair(payload, deviceName: UIDevice.current.name)
                }
            }
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel) {
                pendingExternalPairPayload = nil
            }
        } message: {
            Text(String(localized: "pair.external.confirmMessage", defaultValue: "Only connect if you initiated this pairing link from your own Mac."))
        }
        .sensoryFeedback(.success, trigger: pairingSuccessTrigger)
        .sensoryFeedback(.success, trigger: taskDispatchSuccessTrigger)
        .sensoryFeedback(.warning, trigger: destructiveWarningTrigger)
        .sheet(isPresented: $showSettings) {
            if let mac = store.connection.mac {
                SettingsView(store: store, mac: mac) {
                    selectedTask = nil
                    path.removeAll()
                }
            }
        }
        .sheet(isPresented: $showComposer) {
            NewTaskView(store: store) { job in
                taskDispatchSuccessTrigger += 1
                showComposer = false
                path.append(.job(job.id))
            }
        }
        .confirmationDialog(
            String(localized: "devices.forgetTitle", defaultValue: "Forget this Mac?"),
            isPresented: $showForget,
            titleVisibility: .visible
        ) {
            Button(String(localized: "devices.forget", defaultValue: "Forget Mac"), role: .destructive) {
                Task {
                    await store.forgetMac()
                    selectedTask = nil
                    path.removeAll()
                }
            }
        } message: {
            Text(String(localized: "devices.forgetMessage", defaultValue: "Tasks stay on the Mac. You can pair with it again any time."))
        }
        .confirmationDialog(
            String(localized: "workspaces.close.confirm", defaultValue: "Close Workspace on Your Mac?"),
            isPresented: Binding(
                get: { workspaceClosure.confirmation != nil },
                set: { if !$0 && workspaceClosure.confirmation != nil { workspaceClosure = .idle } }
            ),
            titleVisibility: .visible,
            presenting: workspaceClosure.confirmation
        ) { request in
            Button(String(localized: "workspaces.close", defaultValue: "Close Workspace"), role: .destructive) {
                closeWorkspace(request)
            }
        } message: { request in
            Text(verbatim: request.title)
        }
        .alert(
            String(localized: "workspaces.close.failed", defaultValue: "Couldn’t Close Workspace"),
            isPresented: Binding(
                get: { workspaceClosure.issue != nil },
                set: { if !$0 && workspaceClosure.issue != nil { workspaceClosure = .idle } }
            ),
            presenting: workspaceClosure.issue
        ) { _ in
            Button(String(localized: "common.ok", defaultValue: "OK"), role: .cancel) { workspaceClosure = .idle }
        } message: { issue in
            Text(issue.label)
        }
    }

    private func inbox(_ mac: PairedMac) -> some View {
        List {
            if case let .offline(_, issue) = store.connection {
                Section {
                    ConnectionBanner(
                        issue: issue,
                        isReconnecting: isRetryingConnection,
                        onRetry: retryConnection
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            if let workspaces = store.openWorkspaces { workspaceSection(workspaces) }
            if !store.jobs.isEmpty { tasksSection }
        }
        .overlay {
            if store.jobs.isEmpty, store.openWorkspaces == nil, case .online = store.connection {
                ContentUnavailableView(
                    String(localized: "inbox.empty.title", defaultValue: "No Tasks Yet"),
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text(emptyInboxDescription)
                )
                .allowsHitTesting(false)
            }
        }
        .refreshable { await store.refresh() }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    showSettings = true
                } label: {
                    Label(String(localized: "settings.title", defaultValue: "Settings"), systemImage: "gearshape")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showComposer = true } label: {
                    Label(String(localized: "task.new", defaultValue: "New Task"), systemImage: "square.and.pencil")
                }
                .disabled(!store.canStartTask)
            }
        }
    }

    private func retryConnection() {
        guard !isRetryingConnection else { return }
        isRetryingConnection = true
        Task {
            await store.refresh()
            if store.supportsGlobalChat {
                await store.refreshGlobalSnapshot()
            }
            isRetryingConnection = false
        }
    }

    private func handleNotificationRoute(_ route: NotificationRoute?) {
        guard let route, route == notifications.route, store.connection.mac != nil else { return }
        if store.globalIssue == .disabled {
            notifications.clearRoute()
        } else if store.supportsGlobalChat {
            selectedTab = .missionControl
            path = [.workspaceFocus(workspaceID: route.workspaceID, initialSurfaceID: route.surfaceID)]
            notifications.clearRoute()
        }
    }

    private func handleOpenURL(_ url: URL) {
        if case .sample = store.connection { return }
        guard url.scheme?.lowercased() == "programa" else { return }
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
                if store.supportsGlobalChat {
                    if store.globalSnapshot == nil {
                        await store.refreshGlobalSnapshot()
                        guard generation == store.pairingGeneration else { return }
                    }
                    if let workspace = store.globalSnapshot?.workspaces.first(where: { $0.id == uuid }) {
                        selectedTab = .missionControl
                        path = [.workspaceFocus(workspaceID: workspace.id, initialSurfaceID: nil)]
                        return
                    }
                    if store.workspaceSnapshot.details == nil {
                        await store.refresh()
                        guard generation == store.pairingGeneration else { return }
                    }
                    if let matched = store.workspaceSnapshot.details?.items.first(where: { $0.referenceID == uuid || $0.id == uuid }) {
                        selectedTab = .missionControl
                        path = [.workspaceFocus(workspaceID: matched.id, initialSurfaceID: nil)]
                    }
                } else {
                    if store.workspaceSnapshot.details == nil {
                        await store.refresh()
                        guard generation == store.pairingGeneration else { return }
                    }
                    if let job = store.jobs.first(where: { $0.workspaceReference == uuid }) {
                        path = [.job(job.id)]
                    } else if let workspace = store.workspaceSnapshot.details?.items.first(where: {
                        $0.referenceID == uuid || $0.id == uuid
                    }) {
                        path = [.workspace(WorkspaceSelection(workspace))]
                    }
                }
            }
        default:
            break
        }
    }

    private var tasksSection: some View {
        Section(String(localized: "inbox.tasks", defaultValue: "Tasks")) {
            ForEach(store.jobs) { job in
                NavigationLink(value: Route.job(job.id)) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(job.title).font(.headline).lineLimit(2)
                        HStack {
                            if job.workspaceScoped == true {
                                Text(String(localized: "job.sharedWorkspace", defaultValue: "Shared Workspace")).lineLimit(1)
                            } else if let repo = store.repositories.first(where: { $0.id == job.repositoryID }) {
                                Text(repo.name).lineLimit(1)
                            }
                            Spacer()
                            Text(job.state.label)
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var emptyInboxDescription: String {
        if store.canStartTask {
            String(localized: "inbox.empty.description", defaultValue: "Start a task to work with Programa on your Mac.")
        } else {
            String(localized: "inbox.empty.setup", defaultValue: "On your Mac, open Programa Settings → Integrations → Mobile Access and turn on Share Task Repositories.")
        }
    }

    private func workspaceSection(_ workspaces: MobileChatOpenWorkspaces) -> some View {
        Section(String(localized: "workspaces.title", defaultValue: "Open Workspaces")) {
            if workspaces.items.isEmpty {
                Text(String(localized: "workspaces.empty", defaultValue: "There are no open workspaces on your Mac."))
                    .foregroundStyle(.secondary)
            }
            ForEach(workspaces.items) { workspace in
                if let reference = workspace.referenceID,
                   let job = store.jobs.first(where: { $0.workspaceReference == reference }) {
                    workspaceLink(workspace, job: job)
                } else {
                    NavigationLink(value: Route.workspace(WorkspaceSelection(workspace))) {
                        workspaceLabel(workspace)
                    }
                }
            }
            if workspaces.hasMore {
                Text(String(localized: "workspaces.truncated", defaultValue: "Showing the first 64 open workspaces."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func workspaceLink(_ workspace: MobileChatWorkspace, job: MobileChatJob) -> some View {
        let row = NavigationLink(value: Route.job(job.id)) {
            HStack {
                workspaceLabel(workspace)
                if case let .closing(jobID) = workspaceClosure, jobID == job.id {
                    Spacer()
                    ProgressView()
                        .accessibilityLabel(String(localized: "workspaces.closing", defaultValue: "Closing Workspace"))
                }
            }
        }
        if store.supportsClosingWorkspaces, job.state == .ready || job.state == .failed,
           let referenceID = workspace.referenceID, case .idle = workspaceClosure {
            let request = WorkspaceCloseRequest(jobID: job.id, referenceID: referenceID, title: workspace.title)
            row
                .swipeActions(edge: .trailing, allowsFullSwipe: false) { closeButton(request) }
                .contextMenu { closeButton(request) }
        } else {
            row
        }
    }

    private func closeButton(_ request: WorkspaceCloseRequest) -> some View {
        Button(role: .destructive) {
            destructiveWarningTrigger += 1
            workspaceClosure = .confirming(request)
        } label: {
            Label(String(localized: "workspaces.closeMenu", defaultValue: "Close Workspace…"), systemImage: "xmark")
        }
    }

    private func closeWorkspace(_ request: WorkspaceCloseRequest) {
        workspaceClosure = .closing(request.jobID)
        Task {
            do {
                try await store.closeWorkspace(for: request.jobID, referenceID: request.referenceID)
                workspaceClosure = .idle
            } catch is CancellationError {
                workspaceClosure = .idle
            } catch {
                workspaceClosure = .failed(CompanionIssue(error))
            }
        }
    }

    @ViewBuilder
    private func destination(for route: Route, mac: PairedMac) -> some View {
        switch route {
        case let .job(id):
            if store.job(id) != nil { ConversationView(store: store, jobID: id) }
        case let .workspace(selection):
            WorkspaceDetail(store: store, selection: selection)
        case let .workspaceFocus(workspaceID, initialSurfaceID):
            WorkspaceFocusView(
                store: store,
                workspaceID: workspaceID,
                initialSurfaceID: initialSurfaceID,
                onOpenDiff: { surfaceID in
                    path.append(.diff(workspaceID: workspaceID, surfaceID: surfaceID))
                },
                onOpenRawTerminal: { surfaceID, title in
                    path.append(.liveTerminal(workspaceID: workspaceID, surfaceID: surfaceID, title: title))
                }
            )
        case let .liveTerminal(workspaceID, surfaceID, title):
            LiveTerminalView(workspaceID: workspaceID, surfaceID: surfaceID) {
                store.liveTerminal(workspaceID: $0, surfaceID: $1)
            }
            .navigationTitle(title)
            .toolbar {
                if let surfaceID {
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink {
                            GlobalChatDiffView(
                                isVisible: true,
                                actions: store.globalSnapshot?.supportsDiffActions == true,
                                workspaceID: workspaceID,
                                surfaceID: surfaceID,
                                request: store.global
                            )
                        } label: {
                            Text(String(localized: "global.diff.open", defaultValue: "Changes"))
                        }
                    }
                }
            }
        case let .diff(workspaceID, surfaceID):
            GlobalChatDiffView(
                isVisible: true,
                actions: store.globalSnapshot?.supportsDiffActions == true,
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                request: store.global
            )
        case .inbox:
            inbox(mac)
                .navigationTitle(String(localized: "global.inbox", defaultValue: "Companion Inbox"))
                .task { await store.refresh() }
        }
    }

    private func workspaceLabel(_ workspace: MobileChatWorkspace) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(workspace.title)
            if let activity = workspace.activity {
                Text(activity.label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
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

private struct MissionControlView: View {
    let store: CompanionStore
    let mac: PairedMac
    let onOpenWorkspace: (UUID, UUID?) -> Void
    let onNewTask: () -> Void
    let onOpenSettings: () -> Void
    let onOpenLegacyInbox: () -> Void
    let onForgetMac: () -> Void

    private enum DigestFilter: Hashable {
        case needsYou
        case working
        case ready
        case unverified
        case failed
    }

    @State private var busyPromptIDs: Set<UUID> = []
    @State private var isRetryingConnection = false
    @State private var activeFilter: DigestFilter?

    private var sortedWorkspaces: [GlobalChatWorkspace] {
        (store.globalSnapshot?.workspaces ?? []).sorted { lhs, rhs in
            let lRank = urgencyRank(for: lhs)
            let rRank = urgencyRank(for: rhs)
            if lRank != rRank { return lRank < rRank }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    private var filteredWorkspaces: [GlobalChatWorkspace] {
        guard let activeFilter else { return sortedWorkspaces }
        return sortedWorkspaces.filter { matchesFilter($0, filter: activeFilter) }
    }

    private var isConnectionPairing: Bool {
        if case .pairing = store.connection { return true }
        return false
    }

    private var isConnectionOnline: Bool {
        if case .online = store.connection { return true }
        return false
    }

    var body: some View {
        List {
            if case let .offline(_, issue) = store.connection {
                Section {
                    ConnectionBanner(
                        issue: issue,
                        isReconnecting: isRetryingConnection,
                        onRetry: retryConnection
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }

            if sortedWorkspaces.isEmpty {
                Section {
                    if store.globalSnapshot == nil {
                        if let issue = store.globalIssue {
                            if issue == .disabled {
                                ContentUnavailableView {
                                    Label(
                                        String(localized: "mission.remoteOff.title", defaultValue: "Global Chat Sharing Is Off"),
                                        systemImage: "iphone.slash"
                                    )
                                } description: {
                                    Text(String(
                                        localized: "mission.remoteOff.description",
                                        defaultValue: "On your computer, open Programa Settings → Integrations → Mobile Access and turn on Share Global Chat."
                                    ))
                                } actions: {
                                    Button(String(localized: "global.retry", defaultValue: "Try Again")) {
                                        retryConnection()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(isRetryingConnection)
                                }
                            } else {
                                ContentUnavailableView {
                                    Label(issue.globalLabel, systemImage: "exclamationmark.triangle")
                                } actions: {
                                    Button(String(localized: "global.retry", defaultValue: "Try Again")) {
                                        retryConnection()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(isRetryingConnection)
                                }
                            }
                        } else {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                            .padding(.vertical, 24)
                        }
                    } else {
                        ContentUnavailableView(
                            String(localized: "mission.empty.title", defaultValue: "No Open Workspaces"),
                            systemImage: "terminal",
                            description: Text(
                                !store.canLaunchTask
                                    ? String(localized: "mission.task.error.disabled", defaultValue: "On your computer, check Share Task Repositories and Allow Typing in Terminals under Mobile Access.")
                                    : String(
                                        localized: "mission.empty.detail",
                                        defaultValue: "Tap + to launch a new agent workspace on your Mac."
                                    )
                            )
                        )
                    }
                }
            } else {
                if let digest = store.globalSnapshot?.digest {
                    Section {
                        liveDigestSummary(digest)
                    }
                }
                Section {
                    if filteredWorkspaces.isEmpty {
                        ContentUnavailableView {
                            Label(
                                String(localized: "mission.filter.empty.title", defaultValue: "No Matching Workspaces"),
                                systemImage: "line.3.horizontal.decrease.circle"
                            )
                        } actions: {
                            Button(String(localized: "mission.filter.showAll", defaultValue: "Show All")) {
                                withAnimation(.snappy(duration: 0.2)) {
                                    activeFilter = nil
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        ForEach(filteredWorkspaces) { workspace in
                            workspaceCard(workspace)
                        }
                    }
                } footer: {
                    if !store.canLaunchTask {
                        Text(String(localized: "mission.task.error.disabled", defaultValue: "On your computer, check Share Task Repositories and Allow Typing in Terminals under Mobile Access."))
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "tab.missionControl", defaultValue: "Workspaces"))
        .refreshable {
            await store.refresh()
            await store.refreshGlobalSnapshot()
        }
        .task {
            if store.globalSnapshot == nil {
                await store.refreshGlobalSnapshot()
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: onOpenSettings) {
                    Label(String(localized: "settings.title", defaultValue: "Settings"), systemImage: "gearshape")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if store.canLaunchTask {
                    Button(action: onNewTask) {
                        Label(String(localized: "mission.newTask", defaultValue: "New Task"), systemImage: "plus")
                    }
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Menu {
                    Section(mac.name) {
                        Button {
                            Task {
                                await store.refresh()
                                await store.refreshGlobalSnapshot()
                            }
                        } label: {
                            Label(String(localized: "mission.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise")
                        }
                        if store.canOpenInbox {
                            Button(action: onOpenLegacyInbox) {
                                Label(String(localized: "global.inbox", defaultValue: "Companion Inbox"), systemImage: "tray")
                            }
                        }
                        Button(role: .destructive, action: onForgetMac) {
                            Label(String(localized: "devices.forgetMenu", defaultValue: "Forget Mac…"), systemImage: "link.badge.minus")
                        }
                    }
                } label: {
                    Label(mac.name, systemImage: "ellipsis")
                }
            }
        }
    }

    @ViewBuilder
    private func liveDigestSummary(_ digest: GlobalChatDigest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: digest.headline)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    digestCountPill(
                        filter: .needsYou,
                        count: digest.needsYou,
                        label: String(localized: "mission.digest.needsYou", defaultValue: "Needs You"),
                        tint: .orange
                    )
                    digestCountPill(
                        filter: .working,
                        count: digest.inProgress,
                        label: String(localized: "mission.digest.working", defaultValue: "Working"),
                        tint: .blue
                    )
                    digestCountPill(
                        filter: .ready,
                        count: digest.done,
                        label: String(localized: "mission.digest.ready", defaultValue: "Ready"),
                        tint: .green
                    )
                    let unverified = digest.unverifiedDone ?? 0
                    if unverified > 0 || activeFilter == .unverified {
                        digestCountPill(
                            filter: .unverified,
                            count: unverified,
                            label: String(localized: "mission.digest.unverified", defaultValue: "Unverified"),
                            tint: .orange
                        )
                    }
                    let failed = digest.failedProofs ?? 0
                    if failed > 0 || activeFilter == .failed {
                        digestCountPill(
                            filter: .failed,
                            count: failed,
                            label: String(localized: "mission.digest.failed", defaultValue: "Failed"),
                            tint: .red
                        )
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "mission.digest.label", defaultValue: "Live Digest"))
    }

    private func digestCountPill(filter: DigestFilter, count: Int, label: String, tint: Color) -> some View {
        let isSelected = activeFilter == filter
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                activeFilter = isSelected ? nil : filter
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(isSelected ? Color.white : tint)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(verbatim: "\(count)")
                    .font(.caption.weight(.bold).monospacedDigit())
                Text(verbatim: label)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(isSelected ? Color.white : tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? tint : tint.opacity(count > 0 ? 0.16 : 0.08), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(tint.opacity(isSelected ? 0 : 0.28), lineWidth: 0.5)
            )
            .opacity(isSelected || count > 0 ? 1 : 0.65)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(count) \(label)"))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(
            isSelected
                ? String(localized: "mission.digest.clearFilterHint", defaultValue: "Clears the workspace filter.")
                : String(localized: "mission.digest.filterHint", defaultValue: "Filters workspaces to this category.")
        )
    }

    private func matchesFilter(_ workspace: GlobalChatWorkspace, filter: DigestFilter) -> Bool {
        let digest = store.globalSnapshot?.digest
        switch filter {
        case .needsYou:
            return workspace.surfaces.contains(where: { $0.prompt != nil || $0.activity == .blocked })
                || (digest?.needsYouEntries?.contains(where: { $0.workspaceID == workspace.id }) == true)
        case .working:
            return workspace.surfaces.contains(where: { $0.activity == .working })
                || (digest?.inProgressEntries?.contains(where: { $0.workspaceID == workspace.id }) == true)
        case .ready:
            let busy = workspace.surfaces.contains(where: { $0.prompt != nil || $0.activity == .blocked || $0.activity == .working })
            return (!busy && workspace.readyPullRequest != nil)
                || (digest?.doneEntries?.contains(where: { $0.workspaceID == workspace.id }) == true)
        case .unverified:
            return (digest?.doneEntries?.contains(where: { $0.workspaceID == workspace.id && $0.proofVerdict == .cannotTell }) == true)
                || (digest?.needsYouEntries?.contains(where: { $0.workspaceID == workspace.id && $0.proofVerdict == .cannotTell }) == true)
        case .failed:
            return (digest?.doneEntries?.contains(where: { $0.workspaceID == workspace.id && $0.proofVerdict == .fail }) == true)
                || (digest?.needsYouEntries?.contains(where: { $0.workspaceID == workspace.id && $0.proofVerdict == .fail }) == true)
        }
    }

    @ViewBuilder
    private func workspaceCard(_ workspace: GlobalChatWorkspace) -> some View {
        let primary = primarySurface(in: workspace)
        let status = statusBadge(for: workspace, primary: primary)

        VStack(alignment: .leading, spacing: 10) {
            Button {
                onOpenWorkspace(workspace.id, primary?.id)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(workspace.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                        if let seatName = trimmedSeatName(for: primary) {
                            Text(verbatim: "@\(seatName)")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(status.label)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(status.color.opacity(0.16), in: Capsule())
                            .foregroundStyle(status.color)
                    }

                    Text(summaryText(for: workspace, primary: primary))
                        .font(.subheadline)
                        .foregroundStyle(primary?.prompt != nil ? .primary : .secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let prompt = primary?.prompt {
                inlinePromptActions(prompt: prompt, workspaceID: workspace.id, surfaceID: primary?.id)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func inlinePromptActions(prompt: GlobalChatPrompt, workspaceID: UUID, surfaceID: UUID?) -> some View {
        let isBusy = busyPromptIDs.contains(prompt.id)
        HStack(spacing: 10) {
            if prompt.kind == .permission {
                Button(String(localized: "global.ask.deny", defaultValue: "Deny")) {
                    answer(prompt.id, allow: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if prompt.reportsWholeCommand {
                    Button(String(localized: "global.ask.allow", defaultValue: "Allow")) {
                        answer(prompt.id, allow: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button(String(localized: "mission.reviewAndUnblock", defaultValue: "Review & Unblock")) {
                        onOpenWorkspace(workspaceID, surfaceID)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else if prompt.kind == .question, let labels = prompt.optionLabels, !labels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(labels.prefix(4).enumerated()), id: \.offset) { idx, label in
                            Button("\(idx + 1). \(label)") {
                                pick(prompt.id, number: idx + 1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            } else {
                Button(String(localized: "mission.unblock", defaultValue: "Open to Unblock")) {
                    onOpenWorkspace(workspaceID, surfaceID)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .disabled(isBusy)
    }

    private func primarySurface(in workspace: GlobalChatWorkspace) -> GlobalChatSurface? {
        workspace.surfaces.first(where: { $0.prompt != nil })
            ?? workspace.surfaces.first(where: { $0.activity == .blocked })
            ?? workspace.surfaces.first(where: { $0.activity == .working })
            ?? workspace.surfaces.first(where: { $0.provider != nil })
            ?? workspace.surfaces.first
    }

    private func urgencyRank(for workspace: GlobalChatWorkspace) -> Int {
        if workspace.surfaces.contains(where: { $0.prompt != nil || $0.activity == .blocked }) { return 0 }
        if workspace.surfaces.contains(where: { $0.activity == .working }) { return 1 }
        if workspace.readyPullRequest != nil { return 2 }
        return 3
    }

    private func statusBadge(for workspace: GlobalChatWorkspace, primary: GlobalChatSurface?) -> (label: String, color: Color) {
        if primary?.prompt != nil || primary?.activity == .blocked {
            return (String(localized: "mission.status.needsYou", defaultValue: "Needs You"), .orange)
        }
        if primary?.activity == .working {
            return (String(localized: "mission.status.working", defaultValue: "Working"), .green)
        }
        if let pr = workspace.readyPullRequest {
            return (pr.label, .blue)
        }
        return (String(localized: "mission.status.idle", defaultValue: "Idle"), .secondary)
    }

    private func trimmedSeatName(for surface: GlobalChatSurface?) -> String? {
        guard let raw = surface?.seatName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private func seatDisplayLabel(for surface: GlobalChatSurface) -> String? {
        if let seatName = trimmedSeatName(for: surface) {
            if let provider = surface.provider {
                return "\(seatName) · \(provider.title)"
            }
            return seatName
        }
        return surface.provider?.title
    }

    private func summaryText(for workspace: GlobalChatWorkspace, primary: GlobalChatSurface?) -> String {
        if let prompt = primary?.prompt {
            let trimmed = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            return String(localized: "mission.summary.waiting", defaultValue: "Waiting for your approval or reply")
        }
        if let pr = workspace.readyPullRequest {
            return String(localized: "mission.summary.prReady", defaultValue: "\(pr.label) checks passed — ready to review or ship")
        }
        if let primary {
            let agentName = seatDisplayLabel(for: primary)
            if primary.activity == .working {
                return agentName.map { String(localized: "mission.summary.agentWorking", defaultValue: "\($0) is working") }
                    ?? String(localized: "mission.summary.working", defaultValue: "Agent is working")
            }
            let seatNames = workspace.surfaces.compactMap { trimmedSeatName(for: $0) }
            if seatNames.count > 1 {
                return seatNames.map { "@\($0)" }.joined(separator: " · ")
            }
            if let agentName {
                return String(localized: "mission.summary.agentIdle", defaultValue: "\(agentName) · Ready for instructions")
            }
        }
        if workspace.surfaces.count > 1 {
            return String(localized: "mission.summary.terminals", defaultValue: "\(workspace.surfaces.count) terminals")
        }
        return String(localized: "mission.summary.ready", defaultValue: "Ready")
    }

    private func answer(_ promptID: UUID, allow: Bool) {
        busyPromptIDs.insert(promptID)
        Task {
            _ = await store.global(.answer(promptID: promptID, allow: allow))
            await store.refreshGlobalSnapshot()
            busyPromptIDs.remove(promptID)
        }
    }

    private func retryConnection() {
        guard !isRetryingConnection else { return }
        isRetryingConnection = true
        Task {
            await store.refresh()
            await store.refreshGlobalSnapshot()
            isRetryingConnection = false
        }
    }

    private func pick(_ promptID: UUID, number: Int) {
        busyPromptIDs.insert(promptID)
        Task {
            _ = await store.global(.pick(promptID: promptID, number: number))
            await store.refreshGlobalSnapshot()
            busyPromptIDs.remove(promptID)
        }
    }
}

private struct WorkspaceFocusView: View {
    let store: CompanionStore
    let workspaceID: UUID
    let initialSurfaceID: UUID?
    let onOpenDiff: (UUID) -> Void
    let onOpenRawTerminal: (UUID?, String) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedSurfaceID: UUID?
    @State private var terminalText: String?
    @State private var terminalCutOff = true
    @State private var loadError: String?
    @State private var draft = ""
    @State private var sending = false
    @State private var actionFeedback: String?

    private struct TerminalStreamKey: Equatable {
        let surfaceID: UUID?
        let isActive: Bool
        let supportsLive: Bool
    }

    private var workspace: GlobalChatWorkspace? {
        store.globalSnapshot?.workspaces.first(where: { $0.id == workspaceID })
    }

    private var activeSurface: GlobalChatSurface? {
        guard let workspace else { return nil }
        if let selectedSurfaceID, let match = workspace.surfaces.first(where: { $0.id == selectedSurfaceID }) {
            return match
        }
        if let initialSurfaceID, let match = workspace.surfaces.first(where: { $0.id == initialSurfaceID }) {
            return match
        }
        return workspace.surfaces.first(where: { $0.prompt != nil })
            ?? workspace.surfaces.first(where: { $0.activity == .blocked })
            ?? workspace.surfaces.first(where: { $0.provider != nil })
            ?? workspace.surfaces.first
    }

    private var isConnectionPairing: Bool {
        if case .pairing = store.connection { return true }
        return false
    }

    private var isConnectionOnline: Bool {
        if case .online = store.connection { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            if let workspace, workspace.surfaces.count > 1 {
                surfaceSwitcher(workspace)
            }

            if let surface = activeSurface {
                statusBanner(for: surface)
            }

            outputBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let surface = activeSurface {
                unblockDock(for: surface)
            }
        }
        .navigationTitle(workspace?.title ?? String(localized: "workspaces.detail", defaultValue: "Workspace"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let surface = activeSurface {
                if store.globalSnapshot?.supportsDiff == true {
                    ToolbarItem(placement: .primaryAction) {
                        Button(String(localized: "global.diff.open", defaultValue: "Changes")) {
                            onOpenDiff(surface.id)
                        }
                    }
                }
                if store.supportsLiveTerminal {
                    ToolbarItem(placement: .secondaryAction) {
                        Menu {
                            Button {
                                onOpenRawTerminal(surface.id, surface.title)
                            } label: {
                                Label(String(localized: "mission.rawTerminal", defaultValue: "Full Keyboard Terminal"), systemImage: "keyboard")
                            }
                            Button {
                                Task { await refreshOutput() }
                            } label: {
                                Label(String(localized: "mission.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
        .onAppear {
            if selectedSurfaceID == nil {
                selectedSurfaceID = activeSurface?.id
            }
        }
        .onChange(of: activeSurface?.prompt?.id) { _, _ in
            guard scenePhase == .active else { return }
            Task { await refreshOutput() }
        }
        .task(id: TerminalStreamKey(
            surfaceID: activeSurface?.id,
            isActive: scenePhase == .active,
            supportsLive: store.supportsLiveTerminal
        )) {
            guard scenePhase == .active, let surface = activeSurface else { return }
            await refreshOutput()
            guard !Task.isCancelled else { return }

            if store.supportsLiveTerminal,
               let session = store.liveTerminal(workspaceID: workspaceID, surfaceID: surface.id) {
                do {
                    for try await frame in session.frames {
                        guard !Task.isCancelled else { return }
                        switch frame {
                        case let .screen(screen):
                            terminalText = screen.text
                            loadError = nil
                        case .heartbeat:
                            break
                        case let .end(reason):
                            if reason == .authPrompt {
                                terminalText = nil
                                loadError = String(localized: "live.authPrompt", defaultValue: "Sign in on your Mac")
                            }
                        }
                        if case .end = frame { break }
                    }
                } catch {
                    if Task.isCancelled { return }
                }
            }

            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard !Task.isCancelled else { return }
                await refreshOutput()
            }
        }
    }

    private func surfaceSwitcher(_ workspace: GlobalChatWorkspace) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(workspace.surfaces) { surface in
                    let isSelected = surface.id == activeSurface?.id
                    let seatName = surface.seatName?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let seatRole = surface.seatRole?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = (seatName?.isEmpty == false ? seatName : nil) ?? surface.provider?.title ?? surface.title
                    Button {
                        selectedSurfaceID = surface.id
                        terminalText = nil
                        loadError = nil
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(dotColor(for: surface))
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(label)
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                                if let seatRole, !seatRole.isEmpty {
                                    Text(seatRole)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    @ViewBuilder
    private func statusBanner(for surface: GlobalChatSurface) -> some View {
        if let prompt = surface.prompt {
            VStack(alignment: .leading, spacing: 4) {
                Label(
                    prompt.kind == .permission
                        ? String(localized: "mission.banner.permission", defaultValue: "Waiting for permission")
                        : String(localized: "mission.banner.question", defaultValue: "Waiting for your answer"),
                    systemImage: "exclamationmark.bubble.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                Text(prompt.text)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(Color.orange.opacity(0.12))
        } else if surface.activity == .working {
            let trimmedSeat = surface.seatName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let activeLabel: String? = if let trimmedSeat, !trimmedSeat.isEmpty {
                surface.provider.map { "\(trimmedSeat) · \($0.title)" } ?? trimmedSeat
            } else {
                surface.provider?.title
            }
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(
                    activeLabel.map { String(localized: "mission.summary.agentWorking", defaultValue: "\($0) is working") }
                        ?? String(localized: "mission.summary.working", defaultValue: "Agent is working")
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color.green.opacity(0.08))
        }
    }

    @ViewBuilder
    private var outputBody: some View {
        if let terminalText {
            ScrollView(.vertical) {
                Text(verbatim: GlobalChatTerminal.recent(terminalText))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .defaultScrollAnchor(.bottom)
        } else if let loadError {
            ContentUnavailableView(
                loadError,
                systemImage: "terminal",
                description: Text(String(localized: "mission.output.retryHint", defaultValue: "Pull or tap Refresh to try again."))
            )
        } else {
            ProgressView()
        }
    }

    private func unblockDock(for surface: GlobalChatSurface) -> some View {
        VStack(spacing: 8) {
            if let actionFeedback {
                Text(actionFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }

            if let prompt = surface.prompt {
                if prompt.kind == .permission {
                    HStack(spacing: 10) {
                        Button {
                            sendPermission(prompt: prompt, allow: false, surface: surface)
                        } label: {
                            Text(String(localized: "global.ask.deny", defaultValue: "Deny"))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        Button {
                            sendPermission(prompt: prompt, allow: true, surface: surface)
                        } label: {
                            Text(
                                (!terminalCutOff && prompt.reportsWholeCommand)
                                    ? String(localized: "global.ask.allow", defaultValue: "Allow")
                                    : String(localized: "mission.allowEnter", defaultValue: "Allow (Enter)")
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                    .padding(.horizontal)
                    .disabled(sending)
                } else if prompt.kind == .question, let labels = prompt.optionLabels, !labels.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(labels.enumerated()), id: \.offset) { idx, label in
                                Button("\(idx + 1). \(label)") {
                                    sendPick(prompt: prompt, number: idx + 1)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.regular)
                            }
                        }
                        .padding(.horizontal)
                    }
                    .disabled(sending)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    quickKeyChip(String(localized: "mission.key.enter", defaultValue: "Enter ⏎"), key: "enter", liveKey: .enter, surface: surface)
                    quickKeyChip(String(localized: "mission.key.yes", defaultValue: "Yes"), text: "y", surface: surface)
                    quickKeyChip(String(localized: "mission.key.no", defaultValue: "No"), text: "n", surface: surface)
                    quickKeyChip(String(localized: "live.key.escape", defaultValue: "Esc"), key: "escape", liveKey: .escape, surface: surface)
                    quickKeyChip(String(localized: "live.key.interrupt", defaultValue: "Ctrl-C"), key: "ctrl-c", liveKey: .ctrlC, surface: surface)
                }
                .padding(.horizontal)
            }
            .disabled(sending)

            HStack(spacing: 8) {
                TextField(
                    String(localized: "mission.reply.placeholder", defaultValue: "Reply or tell agent what to do…"),
                    text: $draft,
                    axis: .vertical
                )
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.send)
                .onSubmit { sendDraft(to: surface) }

                Button {
                    sendDraft(to: surface)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel(String(localized: "mission.reply.send", defaultValue: "Send"))
            }
            .padding(.horizontal)
        }
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func quickKeyChip(_ label: String, key: String, liveKey: LiveTerminalKey, surface: GlobalChatSurface) -> some View {
        Button(label) {
            sendQuickKey(key: key, liveKey: liveKey, surface: surface)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func quickKeyChip(_ label: String, text: String, surface: GlobalChatSurface) -> some View {
        Button(label) {
            sendText(text, to: surface)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func dotColor(for surface: GlobalChatSurface) -> Color {
        if surface.prompt != nil || surface.activity == .blocked { return .orange }
        if surface.activity == .working { return .green }
        return .secondary.opacity(0.5)
    }

    private func refreshOutput() async {
        guard let surface = activeSurface else { return }
        let response = await store.global(.terminal(workspaceID: workspaceID, surfaceID: surface.id, promptID: surface.prompt?.id))
        switch response {
        case let .terminal(terminal):
            terminalText = terminal.text
            terminalCutOff = terminal.cutOff ?? true
            loadError = nil
        case let .failure(issue):
            if terminalText == nil {
                loadError = issue == .disabled
                    ? String(localized: "mission.output.disabled", defaultValue: "Turn on Share Global Chat under Mobile Access on your computer.")
                    : String(localized: "mission.output.unavailable", defaultValue: "Terminal output unavailable.")
            }
        default:
            break
        }
    }

    private func sendPermission(prompt: GlobalChatPrompt, allow: Bool, surface: GlobalChatSurface) {
        sending = true
        actionFeedback = nil
        Task {
            let response: GlobalChatResponse
            if !allow || (!terminalCutOff && prompt.reportsWholeCommand) {
                response = await store.global(.answer(promptID: prompt.id, allow: allow))
            } else {
                let inputResp = await store.global(.input(workspaceID: workspaceID, surfaceID: surface.id, text: nil, key: "enter", promptID: prompt.id))
                if case .failure = inputResp {
                    response = await store.global(.terminalInput(workspaceID: workspaceID, surfaceID: surface.id, input: .key(.enter), id: UUID()))
                } else {
                    response = inputResp
                }
            }
            if case .failure = response {
                actionFeedback = String(localized: "mission.action.failed", defaultValue: "Couldn’t deliver the action. Check Mobile Access in Programa Settings → Integrations on your computer.")
            }
            await store.refreshGlobalSnapshot()
            await refreshOutput()
            sending = false
        }
    }

    private func sendPick(prompt: GlobalChatPrompt, number: Int) {
        sending = true
        actionFeedback = nil
        Task {
            let response = await store.global(.pick(promptID: prompt.id, number: number))
            if case .failure = response {
                actionFeedback = String(localized: "mission.action.failed", defaultValue: "Couldn’t deliver the action. Check Mobile Access in Programa Settings → Integrations on your computer.")
            }
            await store.refreshGlobalSnapshot()
            await refreshOutput()
            sending = false
        }
    }

    private func sendQuickKey(key: String, liveKey: LiveTerminalKey, surface: GlobalChatSurface) {
        sending = true
        actionFeedback = nil
        Task {
            var delivered = false
            if surface.prompt != nil || surface.activity == .blocked {
                let resp = await store.global(.input(workspaceID: workspaceID, surfaceID: surface.id, text: nil, key: key, promptID: surface.prompt?.id))
                if case .failure = resp { delivered = false } else { delivered = true }
            }
            if !delivered {
                let resp = await store.global(.terminalInput(workspaceID: workspaceID, surfaceID: surface.id, input: .key(liveKey), id: UUID()))
                if case .liveTerminal = resp { delivered = true }
            }
            if !delivered {
                actionFeedback = String(localized: "mission.action.failed", defaultValue: "Couldn’t deliver the action. Check Mobile Access in Programa Settings → Integrations on your computer.")
            }
            await store.refreshGlobalSnapshot()
            await refreshOutput()
            sending = false
        }
    }

    private func sendDraft(to surface: GlobalChatSurface) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        sendText(text, to: surface)
    }

    private func sendText(_ text: String, to surface: GlobalChatSurface) {
        sending = true
        actionFeedback = nil
        Task {
            var delivered = false
            if surface.prompt != nil || surface.activity == .blocked {
                let resp = await store.global(.input(workspaceID: workspaceID, surfaceID: surface.id, text: text, key: "enter", promptID: surface.prompt?.id))
                if case .failure = resp { delivered = false } else { delivered = true }
            }
            if !delivered {
                let resp = await store.global(.terminalInput(workspaceID: workspaceID, surfaceID: surface.id, input: .text(text + "\n"), id: UUID()))
                if case .liveTerminal = resp { delivered = true }
            }
            if !delivered, let revision = store.globalSnapshot?.providerRevision {
                let resp = await store.global(.send(id: UUID(), text: text, workspaceID: workspaceID, providerRevision: revision))
                if case .snapshot = resp { delivered = true }
            }
            if !delivered {
                actionFeedback = String(localized: "mission.action.failed", defaultValue: "Couldn’t deliver the action. Check Mobile Access in Programa Settings → Integrations on your computer.")
            }
            await store.refreshGlobalSnapshot()
            await refreshOutput()
            sending = false
        }
    }
}

private struct DirectTaskLauncherSheet: View {
    let store: CompanionStore
    let onLaunched: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedRepositoryID: UUID?
    @State private var provider: GlobalChatProvider = .claude
    @State private var title = ""
    @State private var prompt = ""
    @State private var isLaunching = false
    @State private var errorMessage: String?

    private var isConnectionPairing: Bool {
        if case .pairing = store.connection { return true }
        return false
    }

    private var isConnectionOnline: Bool {
        if case .online = store.connection { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(String(localized: "mission.task.target", defaultValue: "Workspace")) {
                    Picker(String(localized: "mission.task.repo", defaultValue: "Repository"), selection: $selectedRepositoryID) {
                        ForEach(store.repositories) { repo in
                            Text(repo.name).tag(Optional(repo.id))
                        }
                    }
                    Picker(String(localized: "mission.task.agent", defaultValue: "Agent"), selection: $provider) {
                        Text(GlobalChatProvider.claude.title).tag(GlobalChatProvider.claude)
                        Text(GlobalChatProvider.codex.title).tag(GlobalChatProvider.codex)
                    }
                    .pickerStyle(.segmented)
                }

                Section(String(localized: "mission.task.details", defaultValue: "Task")) {
                    TextField(
                        String(localized: "mission.task.titlePlaceholder", defaultValue: "Short title (optional)"),
                        text: $title
                    )
                    TextField(
                        String(localized: "mission.task.promptPlaceholder", defaultValue: "What should the agent work on?"),
                        text: $prompt,
                        axis: .vertical
                    )
                    .lineLimit(4...10)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(String(localized: "mission.newTask", defaultValue: "New Task"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "common.cancel", defaultValue: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "mission.task.launch", defaultValue: "Launch")) {
                        launch()
                    }
                    .disabled(isLaunching || !store.canLaunchTask || !store.repositories.contains(where: { $0.id == selectedRepositoryID }) ||
                        prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if selectedRepositoryID == nil {
                    selectedRepositoryID = store.repositories.first?.id
                }
                if let currentProvider = store.globalSnapshot?.provider {
                    provider = currentProvider
                }
            }
        }
    }

    private func launch() {
        guard let repoID = selectedRepositoryID else { return }
        isLaunching = true
        errorMessage = nil
        Task {
            let response = await store.launchTask(
                repositoryID: repoID,
                title: title,
                prompt: prompt,
                provider: provider
            )
            isLaunching = false
            switch response {
            case .snapshot:
                onLaunched()
                dismiss()
            case let .failure(issue):
                errorMessage = switch issue {
                case .disabled:
                    String(localized: "mission.task.error.disabled", defaultValue: "On your computer, check Share Task Repositories and Allow Typing in Terminals under Mobile Access.")
                case .invalid:
                    String(localized: "mission.task.error.invalid", defaultValue: "Select a valid repository and enter a task prompt.")
                case .busy:
                    String(localized: "mission.task.error.busy", defaultValue: "Your Mac is busy. Try again in a moment.")
                default:
                    String(localized: "mission.task.error.failed", defaultValue: "Could not launch the task on your Mac.")
                }
            default:
                onLaunched()
                dismiss()
            }
        }
    }
}

private extension MobileChatWorkspace.Activity {
    var label: String {
        switch self {
        case .working: MobileChatJobState.running.label
        case .blocked: String(localized: "workspaces.needsInput", defaultValue: "Needs Input")
        case .idle: String(localized: "workspaces.idle", defaultValue: "Idle")
        }
    }
}
