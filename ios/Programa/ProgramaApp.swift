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
    @State private var selectedTab: AppTab = .missionControl
    @State private var path: [Route] = []
    @State private var showComposer = false
    @State private var showTaskLauncher = false
    @State private var showForget = false
    @State private var workspaceClosure: WorkspaceClosure = .idle
    @State private var restoredSelection = false
    private let notifications = NotificationBridge.shared

    private enum AppTab: Hashable {
        case missionControl
        case ultron
    }

    private enum Route: Hashable {
        case job(UUID)
        case workspace(WorkspaceSelection)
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
        Group {
            switch store.connection {
            case .loading, .forgetting:
                ProgressView()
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
                                onOpenLiveTerminal: { workspaceID, surfaceID, title in
                                    path.append(.liveTerminal(workspaceID: workspaceID, surfaceID: surfaceID, title: title))
                                },
                                onOpenDiff: { workspaceID, surfaceID in
                                    path.append(.diff(workspaceID: workspaceID, surfaceID: surfaceID))
                                },
                                onNewTask: { showTaskLauncher = true },
                                onOpenLegacyInbox: { path.append(.inbox) },
                                onForgetMac: { showForget = true }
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
                                    Menu {
                                        Section(mac.name) {
                                            Button(role: .destructive) { showForget = true } label: {
                                                Label(String(localized: "devices.forget", defaultValue: "Forget Mac"), systemImage: "link.badge.minus")
                                            }
                                        }
                                    } label: {
                                        Label(mac.name, systemImage: "ellipsis")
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
                        DirectTaskLauncherSheet(store: store)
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
            switch scenePhase {
            case .active:
                await store.launch()
                if !restoredSelection, store.connection.mac != nil {
                    await store.refresh()
                    if case .online = store.connection {
                        restoredSelection = true
                    }
                    if !store.supportsGlobalChat, path.isEmpty, let selectedTask, let id = UUID(uuidString: selectedTask) {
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

    @ViewBuilder
    private func destination(for route: Route, mac: PairedMac) -> some View {
        switch route {
        case let .job(id):
            ConversationView(store: store, jobID: id)
        case let .workspace(selection):
            WorkspaceDetail(store: store, selection: selection)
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

private struct MissionControlView: View {
    let store: CompanionStore
    let mac: PairedMac
    let onOpenLiveTerminal: (UUID, UUID?, String) -> Void
    let onOpenDiff: (UUID, UUID) -> Void
    let onNewTask: () -> Void
    let onOpenLegacyInbox: () -> Void
    let onForgetMac: () -> Void

    @State private var busyPromptIDs: Set<UUID> = []

    private var workspaces: [GlobalChatWorkspace] {
        store.globalSnapshot?.workspaces ?? []
    }

    private var pendingPrompts: [(workspace: GlobalChatWorkspace, surface: GlobalChatSurface, prompt: GlobalChatPrompt)] {
        workspaces.flatMap { workspace in
            workspace.surfaces.compactMap { surface in
                surface.prompt.map { (workspace, surface, $0) }
            }
        }
    }

    private var readyPRWorkspaces: [GlobalChatWorkspace] {
        workspaces.filter { $0.readyPullRequest != nil }
    }

    var body: some View {
        List {
            if case let .offline(_, issue) = store.connection {
                Section {
                    Label(issue.label, systemImage: "wifi.slash")
                        .foregroundStyle(.secondary)
                }
            }

            if store.allowsTerminalControl == false {
                Section {
                    Label(
                        String(
                            localized: "mission.readOnlyHint",
                            defaultValue: "Remote Control is off on your Mac. Enable iPhone Remote Control in Settings > Integrations to type and launch tasks."
                        ),
                        systemImage: "lock"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }

            if !pendingPrompts.isEmpty || !readyPRWorkspaces.isEmpty {
                Section(String(localized: "mission.needsYou", defaultValue: "Needs You")) {
                    ForEach(pendingPrompts, id: \.prompt.id) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(item.workspace.title)
                                    .font(.headline)
                                Spacer()
                                Text(item.surface.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.prompt.text)
                                .font(.subheadline)
                                .lineLimit(4)
                            HStack(spacing: 10) {
                                if item.prompt.kind == .permission {
                                    Button(String(localized: "global.ask.deny", defaultValue: "Deny")) {
                                        answer(item.prompt.id, allow: false)
                                    }
                                    .buttonStyle(.bordered)
                                    if item.prompt.reportsWholeCommand {
                                        Button(String(localized: "global.ask.allow", defaultValue: "Allow")) {
                                            answer(item.prompt.id, allow: true)
                                        }
                                        .buttonStyle(.borderedProminent)
                                    }
                                } else if item.prompt.kind == .question, let labels = item.prompt.optionLabels, !labels.isEmpty {
                                    ForEach(Array(labels.prefix(3).enumerated()), id: \.offset) { idx, label in
                                        Button(label) {
                                            pick(item.prompt.id, number: idx + 1)
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                                Spacer()
                                Button {
                                    onOpenLiveTerminal(item.workspace.id, item.surface.id, item.surface.title)
                                } label: {
                                    Image(systemName: "terminal")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(String(localized: "live.open", defaultValue: "Live Terminal"))
                            }
                            .disabled(busyPromptIDs.contains(item.prompt.id))
                        }
                        .padding(.vertical, 4)
                    }

                    ForEach(readyPRWorkspaces) { workspace in
                        if let pr = workspace.readyPullRequest {
                            Button {
                                onOpenLiveTerminal(workspace.id, pr.surfaceID, workspace.title)
                            } label: {
                                HStack {
                                    Label(workspace.title, systemImage: "checkmark.seal.fill")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(pr.label)
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }
                }
            }

            Section(String(localized: "mission.workspaces", defaultValue: "Workspaces")) {
                if workspaces.isEmpty {
                    if store.globalSnapshot == nil {
                        ProgressView()
                    } else {
                        ContentUnavailableView(
                            String(localized: "mission.empty.title", defaultValue: "No Open Workspaces"),
                            systemImage: "terminal",
                            description: Text(String(localized: "mission.empty.detail", defaultValue: "Tap + to launch a new agent workspace on your Mac."))
                        )
                    }
                } else {
                    ForEach(workspaces) { workspace in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(workspace.title)
                                    .font(.headline)
                                Spacer()
                                if let pr = workspace.readyPullRequest {
                                    Text(pr.label)
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.green.opacity(0.16), in: Capsule())
                                        .foregroundStyle(.green)
                                }
                            }
                            ForEach(workspace.surfaces) { surface in
                                HStack(spacing: 8) {
                                    Button {
                                        onOpenLiveTerminal(workspace.id, surface.id, surface.title)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(statusColor(for: surface))
                                                .frame(width: 8, height: 8)
                                            Text(surface.title)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if let provider = surface.provider {
                                                Text(provider.title)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            if let activity = surface.activity {
                                                Text(activity.label)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .buttonStyle(.plain)

                                    if store.globalSnapshot?.supportsDiff == true {
                                        Button {
                                            onOpenDiff(workspace.id, surface.id)
                                        } label: {
                                            Image(systemName: "doc.text.magnifyingglass")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                        .accessibilityLabel(String(localized: "global.diff.open", defaultValue: "Changes"))
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .navigationTitle(mac.name)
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
            ToolbarItem(placement: .primaryAction) {
                Button(action: onNewTask) {
                    Label(String(localized: "mission.newTask", defaultValue: "New Task"), systemImage: "plus")
                }
                .disabled(store.repositories.isEmpty)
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
                        if !store.jobs.isEmpty {
                            Button(action: onOpenLegacyInbox) {
                                Label(String(localized: "global.inbox", defaultValue: "Companion Inbox"), systemImage: "tray")
                            }
                        }
                        Button(role: .destructive, action: onForgetMac) {
                            Label(String(localized: "devices.forget", defaultValue: "Forget Mac"), systemImage: "link.badge.minus")
                        }
                    }
                } label: {
                    Label(mac.name, systemImage: "ellipsis")
                }
            }
        }
    }

    private func statusColor(for surface: GlobalChatSurface) -> Color {
        if surface.prompt != nil || surface.activity == .blocked { return .orange }
        if surface.activity == .working { return .green }
        return .secondary.opacity(0.5)
    }

    private func answer(_ promptID: UUID, allow: Bool) {
        busyPromptIDs.insert(promptID)
        Task {
            _ = await store.global(.answer(promptID: promptID, allow: allow))
            await store.refreshGlobalSnapshot()
            busyPromptIDs.remove(promptID)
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

private struct DirectTaskLauncherSheet: View {
    let store: CompanionStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedRepositoryID: UUID?
    @State private var provider: GlobalChatProvider = .claude
    @State private var title = ""
    @State private var prompt = ""
    @State private var isLaunching = false
    @State private var errorMessage: String?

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
                    .disabled(isLaunching || selectedRepositoryID == nil || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                dismiss()
            case let .failure(issue):
                errorMessage = switch issue {
                case .disabled:
                    String(localized: "mission.task.error.disabled", defaultValue: "Enable iPhone Remote Control on your Mac to launch tasks.")
                case .invalid:
                    String(localized: "mission.task.error.invalid", defaultValue: "Select a valid repository and enter a task prompt.")
                case .busy:
                    String(localized: "mission.task.error.busy", defaultValue: "Your Mac is busy. Try again in a moment.")
                default:
                    String(localized: "mission.task.error.failed", defaultValue: "Could not launch the task on your Mac.")
                }
            default:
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
