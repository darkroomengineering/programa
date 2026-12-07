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
            ProgramaHome()
        }
    }
}

private struct ProgramaHome: View {
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("selectedTask") private var selectedTask: String?
    @State private var store = CompanionStore()
    @State private var path: [Route] = []
    @State private var showComposer = false
    @State private var showForget = false
    @State private var workspaceClosure: WorkspaceClosure = .idle
    @State private var restoredSelection = false
    private let notifications = NotificationBridge.shared

    private enum Route: Hashable {
        case job(UUID)
        case workspace(WorkspaceSelection)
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

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                switch store.connection {
                case .loading, .forgetting:
                    ProgressView()
                case .unpaired, .pairing:
                    PairMacView(store: store)
                case let .online(mac), let .offline(mac, _):
                    if store.supportsGlobalChat {
                        GlobalChatScreen(
                            isVisible: path.isEmpty, request: store.global,
                            pushed: store.globalPush, isLive: store.streaming,
                            requestedTerminal: requestedTerminal,
                            liveTerminal: store.supportsLiveTerminal ? { store.liveTerminal(workspaceID: $0, surfaceID: $1) } : nil
                        )
                            .toolbar {
                                ToolbarItem(placement: .primaryAction) {
                                    Menu {
                                        Section(mac.name) {
                                            Button { path.append(.inbox) } label: {
                                                Label(String(localized: "global.inbox", defaultValue: "Companion Inbox"), systemImage: "tray")
                                            }
                                            Button(role: .destructive) { showForget = true } label: {
                                                Label(String(localized: "devices.forget", defaultValue: "Forget Mac"), systemImage: "link.badge.minus")
                                            }
                                        }
                                    } label: {
                                        Label(mac.name, systemImage: "ellipsis")
                                    }
                                }
                            }
                    } else {
                        inbox(mac)
                    }
                }
            }
            .navigationTitle(String(localized: "thread.role.programa", defaultValue: "Programa"))
            .navigationDestination(for: Route.self) { route in
                switch route {
                case let .job(id):
                    ConversationView(store: store, jobID: id)
                case let .workspace(selection):
                    WorkspaceDetail(store: store, selection: selection)
                case .inbox:
                    if let mac = store.connection.mac {
                        inbox(mac)
                            .navigationTitle(String(localized: "global.inbox", defaultValue: "Companion Inbox"))
                            .task { await store.refresh() }
                    }
                }
            }
        }
        .task(id: InboxActivity(scene: scenePhase, inboxVisible: path.isEmpty, paired: store.connection.mac != nil)) {
            switch scenePhase {
            case .active:
                await store.launch()
                if !restoredSelection, store.connection.mac != nil {
                    await store.refresh()
                    restoredSelection = true
                    if !store.supportsGlobalChat, path.isEmpty, let selectedTask, let id = UUID(uuidString: selectedTask) {
                        path = [.job(id)]
                    }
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
            if store.connection.mac != nil { await notifications.enable() }
        }
        .task(id: NotificationActivity(
            paired: store.connection.mac != nil, token: notifications.deviceToken, foreground: scenePhase == .active
        )) {
            if scenePhase == .active, store.connection.mac != nil, let token = notifications.deviceToken { await store.registerPushToken(token) }
        }
        .onChange(of: notifications.route, initial: true) { _, route in
            if route != nil { path.removeAll() }
        }
        .onChange(of: path) { _, path in
            selectedTask = path.last?.jobID?.uuidString
        }
        .sheet(isPresented: $showComposer) {
            NewTaskView(store: store) { job in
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
                    Text(issue.label).foregroundStyle(.secondary)
                    Button(String(localized: "common.retry", defaultValue: "Try Again")) {
                        Task { await store.refresh() }
                    }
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
                Menu {
                    Button(role: .destructive) { showForget = true } label: {
                        Label(String(localized: "devices.forget", defaultValue: "Forget Mac"), systemImage: "link.badge.minus")
                    }
                } label: {
                    Label(mac.name, systemImage: "desktopcomputer")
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
            String(localized: "inbox.empty.setup", defaultValue: "Set up iPhone access in Programa on your Mac to start a task.")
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
            workspaceClosure = .confirming(request)
        } label: {
            Label(String(localized: "workspaces.close", defaultValue: "Close Workspace"), systemImage: "xmark")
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

private extension MobileChatWorkspace.Activity {
    var label: String {
        switch self {
        case .working: MobileChatJobState.running.label
        case .blocked: String(localized: "workspaces.needsInput", defaultValue: "Needs Input")
        case .idle: String(localized: "workspaces.idle", defaultValue: "Idle")
        }
    }
}
