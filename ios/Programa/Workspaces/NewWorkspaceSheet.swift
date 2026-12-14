import SwiftUI

struct NewWorkspaceSheet: View {
    let store: CompanionStore
    let onCreated: (UUID) -> Void

    private enum Mode: Hashable, CaseIterable {
        case agent
        case terminal
        case cloneGitHub
    }

    private enum CloneLaunchKind: Hashable, CaseIterable {
        case agent
        case terminal
    }

    private enum TargetSelection: Hashable {
        case repository(RemoteRepository)
        case workspace(id: UUID, name: String, path: String)

        func hash(into hasher: inout Hasher) {
            switch self {
            case let .repository(repo):
                hasher.combine(0)
                hasher.combine(repo.id)
                hasher.combine(repo.source)
                hasher.combine(repo.displayPath)
            case let .workspace(id, name, path):
                hasher.combine(1)
                hasher.combine(id)
                hasher.combine(name)
                hasher.combine(path)
            }
        }

        var displayName: String {
            switch self {
            case let .repository(repo): repo.name
            case let .workspace(_, name, _): name
            }
        }

        var displayPath: String {
            switch self {
            case let .repository(repo): repo.displayPath
            case let .workspace(_, _, path): path
            }
        }

        var defaultBranch: String? {
            if case let .repository(repo) = self { return repo.defaultBranch }
            return nil
        }

        var wireTarget: WorkspaceTarget {
            switch self {
            case let .repository(repo):
                .repository(id: repo.id)
            case let .workspace(id, _, _):
                .workspaceRepo(workspaceID: id)
            }
        }
    }

    @Environment(\.dismiss) private var dismiss

    @State private var mode: Mode = .agent
    @State private var selectedTarget: TargetSelection?
    @State private var repoSearchQuery = ""
    @State private var searchResults: [RemoteRepository] = []
    @State private var isSearching = false

    @State private var useWorktree = true
    @State private var branchName = ""
    @State private var baseBranch = ""
    @State private var selectedLayout: String = ""
    @State private var title = ""
    @State private var provider: GlobalChatProvider = .claude
    @State private var prompt = ""
    @State private var initialCommand = ""

    @State private var githubSlug = ""
    @State private var isInspectingRepo = false
    @State private var githubPreview: GitHubRepoPreview?
    @State private var cloneLaunchKind: CloneLaunchKind = .agent

    @State private var isSubmitting = false
    @State private var errorMessage: String?

    private var openWorkspaceRepos: [TargetSelection] {
        let fromSnapshot = store.repositories
            .filter { $0.source == .openWorkspace }
            .map(TargetSelection.repository)
        if !fromSnapshot.isEmpty { return fromSnapshot }
        return store.workspaces.compactMap { workspace in
            guard let dir = workspace.directory, !dir.isEmpty else { return nil }
            return .workspace(id: workspace.id, name: workspace.title, path: dir)
        }
    }

    private var configuredRepos: [TargetSelection] {
        store.repositories
            .filter { $0.source == .configured }
            .map(TargetSelection.repository)
    }

    private var trimmedSearchQuery: String {
        repoSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        guard !isSubmitting, store.canCreateWorkspaces else { return false }
        switch mode {
        case .agent, .terminal:
            return selectedTarget != nil
        case .cloneGitHub:
            return store.canCloneGitHub && githubPreview != nil
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(String(localized: "workspaces.new.mode", defaultValue: "Mode"), selection: $mode) {
                        Text(String(localized: "workspaces.new.mode.agent", defaultValue: "Agent"))
                            .tag(Mode.agent)
                        Text(String(localized: "workspaces.new.mode.terminal", defaultValue: "Terminal"))
                            .tag(Mode.terminal)
                        Text(String(localized: "workspaces.new.mode.clone", defaultValue: "Clone GitHub"))
                            .tag(Mode.cloneGitHub)
                    }
                    .pickerStyle(.segmented)
                }

                switch mode {
                case .agent, .terminal:
                    repositoryPickerSection
                    isolationSection
                    optionsSection
                    if mode == .agent {
                        agentDetailsSection
                    } else {
                        terminalDetailsSection
                    }
                case .cloneGitHub:
                    cloneGitHubSection
                    if githubPreview != nil {
                        cloneLaunchOptionsSection
                        optionsSection
                        if cloneLaunchKind == .agent {
                            agentDetailsSection
                        } else {
                            terminalDetailsSection
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(String(localized: "workspaces.new", defaultValue: "New Workspace"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "common.cancel", defaultValue: "Cancel")) {
                        dismiss()
                    }
                    .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        submit()
                    } label: {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(submitLabel)
                        }
                    }
                    .disabled(!canSubmit)
                }
            }
            .onAppear {
                if selectedTarget == nil {
                    selectedTarget = openWorkspaceRepos.first ?? configuredRepos.first
                }
                if let currentProvider = store.globalSnapshot?.provider {
                    provider = currentProvider
                }
            }
            .task(id: trimmedSearchQuery) {
                await searchRepositories(query: trimmedSearchQuery)
            }
        }
    }

    private var submitLabel: String {
        switch mode {
        case .agent, .terminal:
            String(localized: "workspaces.new.create", defaultValue: "Create")
        case .cloneGitHub:
            githubPreview?.existingPath != nil
                ? String(localized: "workspaces.new.openExisting", defaultValue: "Open")
                : String(localized: "workspaces.new.cloneAndOpen", defaultValue: "Clone & Open")
        }
    }

    // MARK: - Repository Picker

    private var repositoryPickerSection: some View {
        Section(String(localized: "workspaces.new.repository", defaultValue: "Repository or Folder")) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(
                    String(localized: "workspaces.new.searchPlaceholder", defaultValue: "Search repositories on computer…"),
                    text: $repoSearchQuery
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                if isSearching {
                    ProgressView()
                        .controlSize(.small)
                } else if !repoSearchQuery.isEmpty {
                    Button {
                        repoSearchQuery = ""
                        searchResults = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "common.clear", defaultValue: "Clear"))
                }
            }

            if !trimmedSearchQuery.isEmpty {
                if searchResults.isEmpty && !isSearching {
                    Text(String(localized: "workspaces.new.searchEmpty", defaultValue: "No matching repositories found."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(searchResults) { repo in
                        targetRow(.repository(repo))
                    }
                }
            } else {
                if !openWorkspaceRepos.isEmpty {
                    Text(String(localized: "workspaces.new.group.openWorkspaces", defaultValue: "Open Workspaces"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(openWorkspaceRepos, id: \.self) { target in
                        targetRow(target)
                    }
                }

                if !configuredRepos.isEmpty {
                    Text(String(localized: "workspaces.new.group.configured", defaultValue: "Configured Folders"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(configuredRepos, id: \.self) { target in
                        targetRow(target)
                    }
                }

                if openWorkspaceRepos.isEmpty && configuredRepos.isEmpty {
                    Text(String(
                        localized: "workspaces.new.noRepos",
                        defaultValue: "No configured repositories yet. Search above or switch to Clone GitHub."
                    ))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func targetRow(_ target: TargetSelection) -> some View {
        let isSelected = selectedTarget == target
        return Button {
            selectedTarget = target
            errorMessage = nil
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: target.displayName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(verbatim: target.displayPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Isolation & Options

    private var isolationSection: some View {
        Section(String(localized: "workspaces.new.isolation", defaultValue: "Isolation")) {
            Picker(String(localized: "workspaces.new.isolation", defaultValue: "Isolation"), selection: $useWorktree) {
                Text(String(localized: "workspaces.new.isolation.worktree", defaultValue: "New Worktree"))
                    .tag(true)
                Text(String(localized: "workspaces.new.isolation.existing", defaultValue: "Existing Folder"))
                    .tag(false)
            }
            .pickerStyle(.segmented)

            if useWorktree {
                TextField(
                    String(localized: "workspaces.new.branchPlaceholder", defaultValue: "New branch name (optional)"),
                    text: $branchName
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                TextField(
                    selectedTarget?.defaultBranch.map {
                        String(localized: "workspaces.new.baseBranchDefault", defaultValue: "Base branch (default: \($0))")
                    } ?? String(localized: "workspaces.new.baseBranchPlaceholder", defaultValue: "Base branch (optional)"),
                    text: $baseBranch
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
        }
    }

    private var optionsSection: some View {
        Section(String(localized: "workspaces.new.options", defaultValue: "Workspace")) {
            TextField(
                String(localized: "workspaces.new.titlePlaceholder", defaultValue: "Title (optional)"),
                text: $title
            )
            if !store.layouts.isEmpty {
                Picker(String(localized: "workspaces.new.layout", defaultValue: "Saved Layout"), selection: $selectedLayout) {
                    Text(String(localized: "workspaces.new.layout.default", defaultValue: "Default"))
                        .tag("")
                    ForEach(store.layouts, id: \.self) { layout in
                        Text(verbatim: layout).tag(layout)
                    }
                }
            }
        }
    }

    private var agentDetailsSection: some View {
        Section(String(localized: "workspaces.new.agentSection", defaultValue: "Agent")) {
            Picker(String(localized: "workspaces.new.provider", defaultValue: "Agent"), selection: $provider) {
                Text(GlobalChatProvider.claude.title).tag(GlobalChatProvider.claude)
                Text(GlobalChatProvider.codex.title).tag(GlobalChatProvider.codex)
            }
            .pickerStyle(.segmented)

            TextField(
                String(localized: "workspaces.new.promptPlaceholder", defaultValue: "What should the agent work on? (optional)"),
                text: $prompt,
                axis: .vertical
            )
            .lineLimit(4...10)
        }
    }

    private var terminalDetailsSection: some View {
        Section(String(localized: "workspaces.new.terminalSection", defaultValue: "Terminal")) {
            TextField(
                String(localized: "workspaces.new.commandPlaceholder", defaultValue: "Initial command (optional)"),
                text: $initialCommand
            )
            .font(.system(.body, design: .monospaced))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }
    }

    // MARK: - Clone GitHub Mode

    private var cloneGitHubSection: some View {
        Section(String(localized: "workspaces.clone.section", defaultValue: "GitHub Repository")) {
            if !store.canCloneGitHub {
                Text(String(
                    localized: "workspaces.clone.unavailable",
                    defaultValue: "GitHub cloning requires GitHub CLI (gh) and Control Workspaces enabled on your computer."
                ))
                .font(.footnote)
                .foregroundStyle(.secondary)
            } else {
                TextField(
                    String(localized: "workspaces.clone.slugPlaceholder", defaultValue: "owner/repository"),
                    text: $githubSlug
                )
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: githubSlug) { _, _ in
                    githubPreview = nil
                    errorMessage = nil
                }

                Button {
                    inspectGitHub()
                } label: {
                    HStack {
                        Label(
                            String(localized: "workspaces.clone.check", defaultValue: "Check Repository"),
                            systemImage: "magnifyingglass.circle"
                        )
                        if isInspectingRepo {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(isInspectingRepo || githubSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let preview = githubPreview {
                    githubPreviewCard(preview)
                }
            }
        }
    }

    private func githubPreviewCard(_ preview: GitHubRepoPreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: preview.slug)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(visibilityLabel(preview.visibility))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.16), in: Capsule())
                if preview.isFork {
                    Text(String(localized: "workspaces.clone.fork", defaultValue: "Fork"))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }
            }

            if let existingPath = preview.existingPath, !existingPath.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "workspaces.clone.existingLabel", defaultValue: "Already on computer:"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: existingPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "workspaces.clone.destinationLabel", defaultValue: "Clone destination:"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: preview.cloneDestination)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var cloneLaunchOptionsSection: some View {
        Section(String(localized: "workspaces.clone.openAs", defaultValue: "Open As")) {
            Picker(String(localized: "workspaces.clone.openAs", defaultValue: "Open As"), selection: $cloneLaunchKind) {
                Text(String(localized: "workspaces.new.mode.agent", defaultValue: "Agent"))
                    .tag(CloneLaunchKind.agent)
                Text(String(localized: "workspaces.new.mode.terminal", defaultValue: "Terminal"))
                    .tag(CloneLaunchKind.terminal)
            }
            .pickerStyle(.segmented)
        }
    }

    // MARK: - Networking

    private func searchRepositories(query: String) async {
        guard !query.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }
        isSearching = true
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard !Task.isCancelled else { return }
        let response = await store.searchRepositories(query: query)
        guard !Task.isCancelled else { return }
        isSearching = false
        switch response {
        case let .repositories(repos):
            searchResults = repos
        case let .failure(issue):
            errorMessage = issue.label
        default:
            break
        }
    }

    private func inspectGitHub() {
        let slug = githubSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slug.isEmpty, !isInspectingRepo else { return }
        isInspectingRepo = true
        errorMessage = nil
        githubPreview = nil
        Task {
            let response = await store.inspectGitHubRepo(slug: slug)
            isInspectingRepo = false
            switch response {
            case let .githubPreview(preview):
                githubPreview = preview
            case let .failure(issue):
                errorMessage = issue.label
            default:
                errorMessage = WorkspaceIssue.unavailable.label
            }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        isSubmitting = true
        errorMessage = nil

        let trimmedTitle = nonEmpty(title)
        let trimmedLayout = nonEmpty(selectedLayout)
        let trimmedPrompt = nonEmpty(prompt)
        let trimmedCommand = nonEmpty(initialCommand)

        Task {
            let response: WorkspaceResponse
            switch mode {
            case .agent, .terminal:
                guard let selectedTarget else {
                    isSubmitting = false
                    return
                }
                let createMode: WorkspaceCreateMode = switch (mode, useWorktree) {
                case (.agent, true): .worktreeAgent
                case (.agent, false): .agent
                case (.terminal, true): .worktreeTerminal
                case (.terminal, false): .terminal
                case (.cloneGitHub, _): .agent
                }
                let spec = WorkspaceCreateSpec(
                    id: UUID(),
                    mode: createMode,
                    target: selectedTarget.wireTarget,
                    title: trimmedTitle,
                    branch: useWorktree ? nonEmpty(branchName) : nil,
                    baseBranch: useWorktree ? nonEmpty(baseBranch) : nil,
                    layout: trimmedLayout,
                    command: mode == .terminal ? trimmedCommand : nil,
                    provider: mode == .agent ? provider : nil,
                    prompt: mode == .agent ? trimmedPrompt : nil
                )
                response = await store.createWorkspace(spec)

            case .cloneGitHub:
                guard let preview = githubPreview else {
                    isSubmitting = false
                    return
                }
                let createMode: WorkspaceCreateMode = cloneLaunchKind == .agent ? .agent : .terminal
                if let existingPath = preview.existingPath, !existingPath.isEmpty {
                    let spec = WorkspaceCreateSpec(
                        id: UUID(),
                        mode: createMode,
                        target: .path(existingPath),
                        title: trimmedTitle,
                        layout: trimmedLayout,
                        command: cloneLaunchKind == .terminal ? trimmedCommand : nil,
                        provider: cloneLaunchKind == .agent ? provider : nil,
                        prompt: cloneLaunchKind == .agent ? trimmedPrompt : nil
                    )
                    response = await store.createWorkspace(spec)
                } else {
                    let spec = WorkspaceCloneSpec(
                        id: UUID(),
                        slug: preview.slug,
                        destination: preview.cloneDestination,
                        mode: createMode,
                        title: trimmedTitle,
                        layout: trimmedLayout,
                        command: cloneLaunchKind == .terminal ? trimmedCommand : nil,
                        provider: cloneLaunchKind == .agent ? provider : nil,
                        prompt: cloneLaunchKind == .agent ? trimmedPrompt : nil
                    )
                    response = await store.cloneAndCreate(spec)
                }
            }

            isSubmitting = false
            switch response {
            case let .created(workspaceID, _):
                onCreated(workspaceID)
                dismiss()
            case let .failure(issue):
                errorMessage = issue.label
            default:
                errorMessage = WorkspaceIssue.unavailable.label
            }
        }
    }

    private func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func visibilityLabel(_ visibility: GlobalChatTaskProposal.Visibility) -> String {
        switch visibility {
        case .public: String(localized: "workspaces.clone.visibility.public", defaultValue: "Public")
        case .private: String(localized: "workspaces.clone.visibility.private", defaultValue: "Private")
        case .internal: String(localized: "workspaces.clone.visibility.internal", defaultValue: "Internal")
        }
    }
}
