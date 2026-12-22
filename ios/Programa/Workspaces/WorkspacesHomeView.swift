import SwiftUI

struct WorkspacesHomeView: View {
    let store: CompanionStore
    let mac: PairedMac
    let onOpenWorkspace: (UUID, UUID?) -> Void
    let onNewWorkspace: () -> Void
    let onOpenSettings: () -> Void
    let onForgetMac: () -> Void

    private enum Filter: Hashable, CaseIterable {
        case all
        case needsYou
        case working
        case ready
    }

    private struct RenameTarget: Identifiable {
        let id: UUID
        let currentTitle: String
    }

    private struct CloseTarget: Identifiable {
        let id: UUID
        let title: String
    }

    @Environment(\.openURL) private var openURL
    @State private var activeFilter: Filter = .all
    @State private var searchText = ""
    @State private var busyItemIDs: Set<UUID> = []
    @State private var isRetryingConnection = false
    @State private var renameTarget: RenameTarget?
    @State private var renameDraft = ""
    @State private var closeTarget: CloseTarget?
    @State private var actionError: String?
    @State private var destructiveWarningTrigger = 0

    private var sortedWorkspaces: [RemoteWorkspace] {
        store.workspaces.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            let lRank = urgencyRank(for: lhs)
            let rRank = urgencyRank(for: rhs)
            if lRank != rRank { return lRank < rRank }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    private var filteredWorkspaces: [RemoteWorkspace] {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return sortedWorkspaces.filter { workspace in
            guard matchesFilter(workspace, filter: activeFilter) else { return false }
            guard !trimmedQuery.isEmpty else { return true }
            return matchesQuery(workspace, query: trimmedQuery)
        }
    }

    private var isDisabled: Bool {
        if store.workspaceIssue == .disabled { return true }
        if !store.supportsWorkspaces && store.globalIssue == .disabled { return true }
        if let caps = store.workspaceSnapshot?.capabilities, !caps.canView { return true }
        return false
    }

    private var isReadOnly: Bool {
        store.canViewWorkspaces && !store.canControlWorkspaces && (store.workspaceSnapshot != nil || store.globalSnapshot != nil)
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

            if isReadOnly {
                Section {
                    readOnlyBanner
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }

            if store.accessDenied {
                // The banner says the phone has to pair again; no setting on the Mac brings it back.
                EmptyView()
            } else if isDisabled {
                Section {
                    disabledStateView
                }
            } else if sortedWorkspaces.isEmpty && store.attention.isEmpty {
                Section {
                    emptyStateView
                }
            } else {
                if !store.attention.isEmpty && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        ForEach(store.attention) { item in
                            attentionCard(item)
                        }
                    } header: {
                        Label(
                            String(localized: "workspaces.attention.title", defaultValue: "Needs Attention"),
                            systemImage: "bell.badge.fill"
                        )
                        .foregroundStyle(.orange)
                    }
                }

                Section {
                    filterBar
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                }

                Section {
                    if filteredWorkspaces.isEmpty {
                        ContentUnavailableView {
                            Label(
                                String(localized: "workspaces.filter.empty.title", defaultValue: "No Matching Workspaces"),
                                systemImage: "line.3.horizontal.decrease.circle"
                            )
                        } actions: {
                            Button(String(localized: "workspaces.filter.showAll", defaultValue: "Show All")) {
                                withAnimation(.snappy(duration: 0.2)) {
                                    activeFilter = .all
                                    searchText = ""
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        ForEach(filteredWorkspaces) { workspace in
                            workspaceCard(workspace)
                        }
                    }
                } header: {
                    Text(String(localized: "workspaces.section.title", defaultValue: "Open Workspaces"))
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(String(localized: "tab.workspaces", defaultValue: "Workspaces"))
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: String(localized: "workspaces.search.prompt", defaultValue: "Search workspaces, branches, or agents")
        )
        .refreshable {
            await store.refreshAll()
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: onOpenSettings) {
                    Label(String(localized: "settings.title", defaultValue: "Settings"), systemImage: "gearshape")
                }
            }
            if store.canCreateWorkspaces {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: onNewWorkspace) {
                        Label(String(localized: "workspaces.new", defaultValue: "New Workspace"), systemImage: "plus")
                    }
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Menu {
                    Section(store.hostName.isEmpty ? mac.name : store.hostName) {
                        Button {
                            Task { await store.refreshAll() }
                        } label: {
                            Label(String(localized: "workspaces.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise")
                        }
                        Button(role: .destructive, action: onForgetMac) {
                            Label(String(localized: "devices.forgetComputerMenu", defaultValue: "Forget Computer…"), systemImage: "link.badge.minus")
                        }
                    }
                } label: {
                    Label(store.hostName.isEmpty ? mac.name : store.hostName, systemImage: "ellipsis")
                }
            }
        }
        .alert(
            String(localized: "workspaces.rename.title", defaultValue: "Rename Workspace"),
            isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            ),
            presenting: renameTarget
        ) { target in
            TextField(String(localized: "workspaces.rename.placeholder", defaultValue: "Workspace title"), text: $renameDraft)
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel) {
                renameTarget = nil
            }
            Button(String(localized: "workspaces.rename.save", defaultValue: "Save")) {
                let newTitle = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                renameTarget = nil
                guard !newTitle.isEmpty else { return }
                performMutation(id: target.id) {
                    await store.renameWorkspace(id: target.id, title: newTitle)
                }
            }
        }
        .confirmationDialog(
            String(localized: "workspaces.close.confirm", defaultValue: "Close Workspace?"),
            isPresented: Binding(
                get: { closeTarget != nil },
                set: { if !$0 { closeTarget = nil } }
            ),
            titleVisibility: .visible,
            presenting: closeTarget
        ) { target in
            Button(String(localized: "workspaces.close", defaultValue: "Close Workspace"), role: .destructive) {
                closeTarget = nil
                performMutation(id: target.id) {
                    await store.closeWorkspace(id: target.id)
                }
            }
        } message: { target in
            Text(verbatim: target.title)
        }
        .alert(
            String(localized: "workspaces.action.errorTitle", defaultValue: "Action Failed"),
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button(String(localized: "common.ok", defaultValue: "OK"), role: .cancel) { actionError = nil }
        } message: {
            if let actionError {
                Text(actionError)
            }
        }
        .sensoryFeedback(.warning, trigger: destructiveWarningTrigger)
    }

    // MARK: - Banners & Empty States

    private var readOnlyBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "eye")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(String(
                localized: "workspaces.readOnly.banner",
                defaultValue: "View-only mode. Turn on Control Workspaces in Programa Settings → Integrations → Mobile Access on your computer to reply or manage workspaces."
            ))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var disabledStateView: some View {
        ContentUnavailableView {
            Label(
                String(localized: "workspaces.disabled.title", defaultValue: "Workspaces Sharing Is Off"),
                systemImage: "iphone.slash"
            )
        } description: {
            Text(String(
                localized: "workspaces.disabled.description",
                defaultValue: "On your computer, open Programa Settings → Integrations → Mobile Access and turn on View Workspaces. Turn on Control Workspaces to type, approve prompts, and create workspaces."
            ))
        } actions: {
            Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) {
                retryConnection()
            }
            .buttonStyle(.borderedProminent)
            .disabled(isRetryingConnection)
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if store.workspaceSnapshot == nil && store.globalSnapshot == nil {
            if let issue = store.workspaceIssue {
                ContentUnavailableView {
                    Label(issue.label, systemImage: "exclamationmark.triangle")
                } actions: {
                    Button(String(localized: "common.tryAgain", defaultValue: "Try Again")) {
                        retryConnection()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isRetryingConnection)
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
            ContentUnavailableView {
                Label(
                    String(localized: "workspaces.empty.title", defaultValue: "No Open Workspaces"),
                    systemImage: "terminal"
                )
            } description: {
                Text(
                    store.canCreateWorkspaces
                        ? String(localized: "workspaces.empty.createHint", defaultValue: "Tap + to open a new agent, terminal, or cloned GitHub workspace.")
                        : String(localized: "workspaces.empty.readOnlyHint", defaultValue: "Open a workspace on your computer, or turn on Control Workspaces under Mobile Access to create one from your phone.")
                )
            } actions: {
                if store.canCreateWorkspaces {
                    Button(String(localized: "workspaces.new", defaultValue: "New Workspace"), action: onNewWorkspace)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    // MARK: - Filter Bar

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterPill(.all, label: String(localized: "workspaces.filter.all", defaultValue: "All"), count: sortedWorkspaces.count, tint: .accentColor)
                filterPill(.needsYou, label: String(localized: "workspaces.filter.needsYou", defaultValue: "Needs You"), count: count(for: .needsYou), tint: .orange)
                filterPill(.working, label: String(localized: "workspaces.filter.working", defaultValue: "Working"), count: count(for: .working), tint: .blue)
                filterPill(.ready, label: String(localized: "workspaces.filter.ready", defaultValue: "Ready"), count: count(for: .ready), tint: .green)
            }
            .padding(.horizontal, 4)
        }
    }

    private func filterPill(_ filter: Filter, label: String, count: Int, tint: Color) -> some View {
        let isSelected = activeFilter == filter
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                activeFilter = filter
            }
        } label: {
            HStack(spacing: 5) {
                if filter != .all {
                    Circle()
                        .fill(isSelected ? Color.white : tint)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                Text(verbatim: label)
                    .font(.caption.weight(.semibold))
                Text(verbatim: "\(count)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .opacity(0.85)
            }
            .foregroundStyle(isSelected ? Color.white : (filter == .all ? Color.primary : tint))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                isSelected ? tint : (filter == .all ? Color.secondary.opacity(0.14) : tint.opacity(count > 0 ? 0.14 : 0.07)),
                in: Capsule()
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    // MARK: - Needs Attention Section

    private func attentionCard(_ item: WorkspaceAttentionItem) -> some View {
        let isBusy = busyItemIDs.contains(item.id)
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                onOpenWorkspace(item.workspaceID, item.surfaceID)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: attentionIcon(for: item.kind))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(attentionTint(for: item.kind))
                            .accessibilityHidden(true)
                        Text(verbatim: item.workspaceTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let surfaceTitle = item.surfaceTitle, !surfaceTitle.isEmpty {
                            Text(verbatim: "· \(surfaceTitle)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    if let bodyText = attentionBody(for: item) {
                        Text(verbatim: bodyText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            // Allow never sits beside a cut-off command; the list scrolls to the buttons.
                            .lineLimit(item.prompt?.reportsWholeCommand == true ? nil : 3)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            attentionActions(for: item)
                .disabled(isBusy)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func attentionActions(for item: WorkspaceAttentionItem) -> some View {
        switch item.kind {
        case .prompt:
            if let prompt = item.prompt {
                if prompt.kind == .permission {
                    HStack(spacing: 8) {
                        if store.canControlWorkspaces {
                            Button(String(localized: "global.ask.deny", defaultValue: "Deny")) {
                                performMutation(id: item.id) {
                                    await store.answerPrompt(promptID: prompt.id, allow: false)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if prompt.reportsWholeCommand {
                                Button(String(localized: "global.ask.allow", defaultValue: "Allow")) {
                                    performMutation(id: item.id) {
                                        await store.answerPrompt(promptID: prompt.id, allow: true)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else {
                                Button(String(localized: "workspaces.attention.review", defaultValue: "Review")) {
                                    onOpenWorkspace(item.workspaceID, item.surfaceID)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        } else {
                            Button(String(localized: "workspaces.attention.inspect", defaultValue: "View Terminal")) {
                                onOpenWorkspace(item.workspaceID, item.surfaceID)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                } else if prompt.kind == .question && store.canControlWorkspaces {
                    if let labels = prompt.optionLabels, !labels.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(labels.prefix(6).enumerated()), id: \.offset) { index, label in
                                    Button("\(index + 1). \(label)") {
                                        performMutation(id: item.id) {
                                            await store.pickPrompt(promptID: prompt.id, number: index + 1)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                    } else if let optionCount = prompt.optionCount, optionCount > 0 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(1...min(optionCount, 9), id: \.self) { number in
                                    Button("\(number)") {
                                        performMutation(id: item.id) {
                                            await store.pickPrompt(promptID: prompt.id, number: number)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .accessibilityLabel(String(localized: "global.pick.option", defaultValue: "Option \(number)"))
                                }
                            }
                        }
                    }
                }
            }
        case .ask:
            if let ask = item.ask, store.canControlWorkspaces {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(ask.options.enumerated()), id: \.offset) { index, option in
                            Button(option) {
                                performMutation(id: item.id) {
                                    await store.chooseAsk(cardID: item.id, option: index)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        Button(String(localized: "global.agentAsk.dismiss", defaultValue: "Dismiss")) {
                            performMutation(id: item.id) {
                                await store.dismissAttention(id: item.id)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        case .usageLimit:
            if let limit = item.usageLimit, store.canControlWorkspaces {
                HStack(spacing: 8) {
                    if limit.resumeAt == nil, let resetsAt = limit.resetsAt {
                        let resumeTime = max(resetsAt.addingTimeInterval(60), .now)
                        Button(String(
                            localized: "workspaces.limit.resume",
                            defaultValue: "Resume at \(Self.shortTime(resumeTime))"
                        )) {
                            performMutation(id: item.id) {
                                await store.scheduleUsageLimitResume(actionID: item.id)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Button(
                        limit.resumeAt == nil
                            ? String(localized: "global.limit.dismiss", defaultValue: "Dismiss")
                            : String(localized: "global.limit.cancel", defaultValue: "Don’t Resume")
                    ) {
                        performMutation(id: item.id) {
                            await store.dismissAttention(id: item.id)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        case .readyPR:
            if let pr = item.pullRequest {
                HStack(spacing: 8) {
                    if pr.canShip, let headSHA = pr.headSHA, store.canControlWorkspaces {
                        Button(String(localized: "workspaces.pr.ship", defaultValue: "Ship PR")) {
                            performMutation(id: item.id) {
                                await store.shipPR(workspaceID: item.workspaceID, headSHA: headSHA)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if let urlString = pr.url, let url = URL(string: urlString) {
                        Button(String(localized: "workspaces.pr.open", defaultValue: "Open PR")) {
                            openURL(url)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button(String(localized: "workspaces.open", defaultValue: "Open")) {
                            onOpenWorkspace(item.workspaceID, pr.surfaceID ?? item.surfaceID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func attentionIcon(for kind: WorkspaceAttentionItem.Kind) -> String {
        switch kind {
        case .prompt: "exclamationmark.bubble.fill"
        case .ask: "questionmark.bubble.fill"
        case .usageLimit: "clock.badge.exclamationmark"
        case .readyPR: "checkmark.seal.fill"
        }
    }

    private func attentionTint(for kind: WorkspaceAttentionItem.Kind) -> Color {
        switch kind {
        case .prompt, .ask, .usageLimit: .orange
        case .readyPR: .green
        }
    }

    private func attentionBody(for item: WorkspaceAttentionItem) -> String? {
        switch item.kind {
        case .prompt:
            return item.prompt?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .ask:
            return item.ask?.question.trimmingCharacters(in: .whitespacesAndNewlines)
        case .usageLimit:
            if let limit = item.usageLimit {
                if let resumeAt = limit.resumeAt {
                    return String(
                        localized: "workspaces.limit.scheduled",
                        defaultValue: "Scheduled to continue at \(Self.shortTime(resumeAt))."
                    )
                }
                if let resetsAt = limit.resetsAt {
                    return String(
                        localized: "workspaces.limit.resetsAt",
                        defaultValue: "\(limit.provider.title) hit its usage limit. Resets at \(Self.shortTime(resetsAt))."
                    )
                }
                return limit.notice
            }
            return nil
        case .readyPR:
            if let pr = item.pullRequest {
                return String(
                    localized: "workspaces.pr.readySummary",
                    defaultValue: "\(pr.label) #\(pr.number) passed its checks."
                )
            }
            return nil
        }
    }

    // MARK: - Workspace Cards

    @ViewBuilder
    private func workspaceCard(_ workspace: RemoteWorkspace) -> some View {
        let primary = primarySurface(in: workspace)
        let status = statusBadge(for: workspace, primary: primary)

        let card = Button {
            onOpenWorkspace(workspace.id, primary?.id)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 6) {
                    if workspace.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "workspaces.pinned", defaultValue: "Pinned"))
                    }
                    Text(verbatim: workspace.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(status.label)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(status.color.opacity(0.16), in: Capsule())
                        .foregroundStyle(status.color)
                }

                if workspace.directory != nil || workspace.gitBranch != nil {
                    HStack(spacing: 8) {
                        if let dir = shortDirectory(workspace) {
                            Label(dir, systemImage: "folder")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let branch = workspace.gitBranch, !branch.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: workspace.isWorktree ? "square.split.2x2" : "arrow.triangle.branch")
                                    .font(.caption2)
                                Text(verbatim: branch)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                if workspace.pullRequest != nil || !workspace.ports.isEmpty {
                    HStack(spacing: 8) {
                        if let pr = workspace.pullRequest {
                            prBadge(pr)
                        }
                        if !workspace.ports.isEmpty {
                            portsBadge(workspace.ports)
                        }
                    }
                }

                if !workspace.surfaces.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(workspace.surfaces) { surface in
                                surfacePill(surface)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if store.canControlWorkspaces {
            card
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !workspace.isPinned {
                        Button(role: .destructive) {
                            destructiveWarningTrigger += 1
                            closeTarget = CloseTarget(id: workspace.id, title: workspace.title)
                        } label: {
                            Label(String(localized: "workspaces.close", defaultValue: "Close"), systemImage: "xmark")
                        }
                    }
                    Button {
                        renameDraft = workspace.title
                        renameTarget = RenameTarget(id: workspace.id, currentTitle: workspace.title)
                    } label: {
                        Label(String(localized: "workspaces.rename", defaultValue: "Rename"), systemImage: "pencil")
                    }
                    .tint(.blue)
                }
                .contextMenu {
                    Button {
                        renameDraft = workspace.title
                        renameTarget = RenameTarget(id: workspace.id, currentTitle: workspace.title)
                    } label: {
                        Label(String(localized: "workspaces.renameMenu", defaultValue: "Rename…"), systemImage: "pencil")
                    }
                    if store.canManagePanes {
                        Menu {
                            Button {
                                createQuickPane(workspaceID: workspace.id, direction: .right)
                            } label: {
                                Label(String(localized: "workspaces.pane.splitRight", defaultValue: "Split Right"), systemImage: "rectangle.split.2x1")
                            }
                            Button {
                                createQuickPane(workspaceID: workspace.id, direction: .down)
                            } label: {
                                Label(String(localized: "workspaces.pane.splitDown", defaultValue: "Split Down"), systemImage: "rectangle.split.1x2")
                            }
                            Button {
                                createQuickPane(workspaceID: workspace.id, direction: .tab)
                            } label: {
                                Label(String(localized: "workspaces.pane.newTab", defaultValue: "New Tab"), systemImage: "plus.rectangle.on.rectangle")
                            }
                        } label: {
                            Label(String(localized: "workspaces.pane.new", defaultValue: "New Pane"), systemImage: "plus.rectangle")
                        }
                    }
                    if !workspace.isPinned {
                        Divider()
                        Button(role: .destructive) {
                            destructiveWarningTrigger += 1
                            closeTarget = CloseTarget(id: workspace.id, title: workspace.title)
                        } label: {
                            Label(String(localized: "workspaces.closeMenu", defaultValue: "Close Workspace…"), systemImage: "xmark")
                        }
                    }
                }
        } else {
            card
        }
    }

    private func prBadge(_ pr: RemotePullRequest) -> some View {
        let tint: Color = switch pr.checks {
        case .pass: .green
        case .fail: .red
        case .pending: .orange
        case .unknown: .secondary
        }
        let symbol: String = switch pr.checks {
        case .pass: "checkmark.circle.fill"
        case .fail: "xmark.circle.fill"
        case .pending: "clock.fill"
        case .unknown: "arrow.triangle.pull"
        }
        return HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption2)
            Text(verbatim: "#\(pr.number)")
                .font(.caption2.weight(.semibold).monospacedDigit())
            Text(pr.statusLabel)
                .font(.caption2)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.14), in: Capsule())
    }

    private func portsBadge(_ ports: [RemotePort]) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "network")
                .font(.caption2)
            Text(
                ports.count == 1
                    ? String(localized: "workspaces.ports.one", defaultValue: ":\(ports[0].port)")
                    : String(localized: "workspaces.ports.many", defaultValue: "\(ports.count) ports")
            )
            .font(.caption2.weight(.medium).monospacedDigit())
        }
        .foregroundStyle(.teal)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Color.teal.opacity(0.14), in: Capsule())
    }

    private func surfacePill(_ surface: RemoteSurface) -> some View {
        let seat = surface.seatName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (seat?.isEmpty == false ? "@\(seat!)" : nil) ?? surface.provider?.title ?? surface.title
        return HStack(spacing: 5) {
            Circle()
                .fill(surfaceDotColor(for: surface))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(verbatim: label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.1), in: Capsule())
    }

    // MARK: - Helpers & Actions

    private func shortDirectory(_ workspace: RemoteWorkspace) -> String? {
        guard let dir = workspace.directory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: dir).lastPathComponent
    }

    private func primarySurface(in workspace: RemoteWorkspace) -> RemoteSurface? {
        workspace.surfaces.first(where: { $0.prompt != nil })
            ?? workspace.surfaces.first(where: { $0.activity == .blocked })
            ?? workspace.surfaces.first(where: { $0.activity == .working })
            ?? workspace.surfaces.first(where: { $0.isFocused })
            ?? workspace.surfaces.first(where: { $0.provider != nil })
            ?? workspace.surfaces.first
    }

    private func urgencyRank(for workspace: RemoteWorkspace) -> Int {
        if workspace.surfaces.contains(where: { $0.prompt != nil || $0.activity == .blocked }) { return 0 }
        if workspace.surfaces.contains(where: { $0.activity == .working }) { return 1 }
        if workspace.pullRequest?.checks == .pass && workspace.pullRequest?.status == .open { return 2 }
        return 3
    }

    private func statusBadge(for workspace: RemoteWorkspace, primary: RemoteSurface?) -> (label: String, color: Color) {
        if workspace.surfaces.contains(where: { $0.prompt != nil || $0.activity == .blocked }) {
            return (String(localized: "workspaces.status.needsYou", defaultValue: "Needs You"), .orange)
        }
        if workspace.surfaces.contains(where: { $0.activity == .working }) {
            return (String(localized: "workspaces.status.working", defaultValue: "Working"), .blue)
        }
        if let pr = workspace.pullRequest, pr.status == .open && pr.checks == .pass {
            return (String(localized: "workspaces.status.ready", defaultValue: "Ready"), .green)
        }
        return (String(localized: "workspaces.status.idle", defaultValue: "Idle"), .secondary)
    }

    private func surfaceDotColor(for surface: RemoteSurface) -> Color {
        if surface.prompt != nil || surface.activity == .blocked { return .orange }
        if surface.activity == .working { return .blue }
        return .secondary.opacity(0.5)
    }

    private func matchesFilter(_ workspace: RemoteWorkspace, filter: Filter) -> Bool {
        switch filter {
        case .all:
            return true
        case .needsYou:
            return workspace.surfaces.contains(where: { $0.prompt != nil || $0.activity == .blocked })
                || store.attention.contains(where: { $0.workspaceID == workspace.id && $0.kind != .readyPR })
        case .working:
            return workspace.surfaces.contains(where: { $0.activity == .working })
        case .ready:
            let busy = workspace.surfaces.contains(where: { $0.prompt != nil || $0.activity == .blocked || $0.activity == .working })
            return !busy && (workspace.pullRequest?.checks == .pass || workspace.surfaces.allSatisfy { $0.activity == .idle || $0.activity == nil })
        }
    }

    private func matchesQuery(_ workspace: RemoteWorkspace, query: String) -> Bool {
        if workspace.title.localizedCaseInsensitiveContains(query) { return true }
        if workspace.gitBranch?.localizedCaseInsensitiveContains(query) == true { return true }
        if workspace.directory?.localizedCaseInsensitiveContains(query) == true { return true }
        if workspace.surfaces.contains(where: {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.seatName?.localizedCaseInsensitiveContains(query) == true
                || $0.provider?.title.localizedCaseInsensitiveContains(query) == true
        }) {
            return true
        }
        return false
    }

    private func count(for filter: Filter) -> Int {
        sortedWorkspaces.filter { matchesFilter($0, filter: filter) }.count
    }

    private func createQuickPane(workspaceID: UUID, direction: PaneSplitDirection) {
        let spec = WorkspacePaneCreateSpec(id: UUID(), workspaceID: workspaceID, direction: direction)
        performMutation(id: workspaceID) {
            await store.createPane(spec)
        }
    }

    private func performMutation(id: UUID, action: @escaping () async -> WorkspaceResponse) {
        busyItemIDs.insert(id)
        Task {
            let response = await action()
            if case let .failure(issue) = response {
                actionError = issue.label
            }
            busyItemIDs.remove(id)
        }
    }

    private func retryConnection() {
        guard !isRetryingConnection else { return }
        isRetryingConnection = true
        Task {
            await store.refreshAll()
            isRetryingConnection = false
        }
    }

    private static func shortTime(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }
}

extension RemotePullRequest {
    var statusLabel: String {
        switch status {
        case .open: String(localized: "workspaces.pr.status.open", defaultValue: "Open")
        case .draft: String(localized: "workspaces.pr.status.draft", defaultValue: "Draft")
        case .merged: String(localized: "workspaces.pr.status.merged", defaultValue: "Merged")
        case .closed: String(localized: "workspaces.pr.status.closed", defaultValue: "Closed")
        }
    }

    var checksLabel: String {
        switch checks {
        case .pass: String(localized: "workspaces.pr.checks.pass", defaultValue: "Checks Passed")
        case .fail: String(localized: "workspaces.pr.checks.fail", defaultValue: "Checks Failed")
        case .pending: String(localized: "workspaces.pr.checks.pending", defaultValue: "Checks Pending")
        case .unknown: String(localized: "workspaces.pr.checks.unknown", defaultValue: "Checks Unknown")
        }
    }
}
