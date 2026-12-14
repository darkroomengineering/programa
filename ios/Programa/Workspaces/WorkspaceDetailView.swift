import SwiftUI

struct WorkspaceDetailView: View {
    let store: CompanionStore
    let workspaceID: UUID
    let initialSurfaceID: UUID?

    private enum Segment: Hashable, CaseIterable {
        case terminal
        case changes
        case info
    }

    private enum TerminalStreamPhase: Equatable {
        case loading
        case live(text: String, surfaceID: UUID)
        case reconnecting(lastText: String?, surfaceID: UUID?)
        case authPrompt
        case unavailable(String)

        var text: String? {
            switch self {
            case let .live(text, _): text
            case let .reconnecting(lastText, _): lastText
            case .loading, .authPrompt, .unavailable: nil
            }
        }

        var resolvedSurfaceID: UUID? {
            switch self {
            case let .live(_, id): id
            case let .reconnecting(_, id): id
            case .loading, .authPrompt, .unavailable: nil
            }
        }
    }

    private struct TerminalStreamKey: Equatable {
        let surfaceID: UUID?
        let isActive: Bool
        let isTerminalVisible: Bool
        let supportsLive: Bool
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedSegment: Segment = .terminal
    @State private var selectedSurfaceID: UUID?
    @State private var streamPhase: TerminalStreamPhase = .loading
    @State private var liveSession: LiveTerminalSession?
    @State private var terminalCutOff = true

    @State private var draft = ""
    @State private var showKeyboardBar = false
    @State private var controlArmed = false
    @State private var sending = false
    @State private var actionFeedback: String?

    @State private var showRenameAlert = false
    @State private var renameDraft = ""
    @State private var showCloseConfirmation = false
    @State private var destructiveWarningTrigger = 0
    @State private var operationError: String?

    @FocusState private var composerFocused: Bool

    private var workspace: RemoteWorkspace? {
        store.workspace(id: workspaceID)
    }

    private var activeSurface: RemoteSurface? {
        guard let workspace else { return nil }
        if let selectedSurfaceID, let match = workspace.surfaces.first(where: { $0.id == selectedSurfaceID }) {
            return match
        }
        if let initialSurfaceID, let match = workspace.surfaces.first(where: { $0.id == initialSurfaceID }) {
            return match
        }
        return workspace.surfaces.first(where: { $0.prompt != nil })
            ?? workspace.surfaces.first(where: { $0.activity == .blocked })
            ?? workspace.surfaces.first(where: { $0.isFocused })
            ?? workspace.surfaces.first(where: { $0.provider != nil })
            ?? workspace.surfaces.first
    }

    var body: some View {
        Group {
            if let workspace {
                VStack(spacing: 0) {
                    surfaceStrip(workspace)

                    Picker(
                        String(localized: "workspaces.detail.segment", defaultValue: "Workspace View"),
                        selection: $selectedSegment
                    ) {
                        Text(String(localized: "workspaces.detail.terminal", defaultValue: "Terminal"))
                            .tag(Segment.terminal)
                        Text(String(localized: "workspaces.detail.changes", defaultValue: "Changes"))
                            .tag(Segment.changes)
                        Text(String(localized: "workspaces.detail.info", defaultValue: "Info"))
                            .tag(Segment.info)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(.bar)

                    Divider()

                    switch selectedSegment {
                    case .terminal:
                        terminalSegment(workspace: workspace)
                    case .changes:
                        changesSegment(workspace: workspace)
                    case .info:
                        WorkspaceInfoTab(
                            store: store,
                            workspace: workspace,
                            onRename: {
                                renameDraft = workspace.title
                                showRenameAlert = true
                            },
                            onClose: {
                                destructiveWarningTrigger += 1
                                showCloseConfirmation = true
                            }
                        )
                    }
                }
            } else {
                ContentUnavailableView(
                    String(localized: "workspaces.unavailable", defaultValue: "Workspace Unavailable"),
                    systemImage: "rectangle.slash",
                    description: Text(String(
                        localized: "workspaces.unavailable.detail",
                        defaultValue: "This workspace may have been closed on your computer."
                    ))
                )
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                titleHeader
            }
            if let workspace {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        if store.canManagePanes && store.canControlWorkspaces {
                            Section(String(localized: "workspaces.pane.section", defaultValue: "Panes")) {
                                Button {
                                    createPane(.right)
                                } label: {
                                    Label(String(localized: "workspaces.pane.newSplitRight", defaultValue: "New Split Right"), systemImage: "rectangle.split.2x1")
                                }
                                Button {
                                    createPane(.down)
                                } label: {
                                    Label(String(localized: "workspaces.pane.newSplitDown", defaultValue: "New Split Down"), systemImage: "rectangle.split.1x2")
                                }
                                Button {
                                    createPane(.tab)
                                } label: {
                                    Label(String(localized: "workspaces.pane.newTab", defaultValue: "New Tab"), systemImage: "plus.rectangle.on.rectangle")
                                }
                            }
                        }

                        Section {
                            Button {
                                Task {
                                    await store.refreshWorkspaces()
                                    if selectedSegment == .terminal {
                                        await refreshTerminalSnapshot()
                                    }
                                }
                            } label: {
                                Label(String(localized: "workspaces.refresh", defaultValue: "Refresh"), systemImage: "arrow.clockwise")
                            }

                            if store.canControlWorkspaces {
                                Button {
                                    renameDraft = workspace.title
                                    showRenameAlert = true
                                } label: {
                                    Label(String(localized: "workspaces.renameMenu", defaultValue: "Rename…"), systemImage: "pencil")
                                }
                            }
                        }

                        if store.canControlWorkspaces && !workspace.isPinned {
                            Section {
                                Button(role: .destructive) {
                                    destructiveWarningTrigger += 1
                                    showCloseConfirmation = true
                                } label: {
                                    Label(String(localized: "workspaces.closeMenu", defaultValue: "Close Workspace…"), systemImage: "xmark.circle")
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .accessibilityLabel(String(localized: "workspaces.detail.actions", defaultValue: "Workspace Actions"))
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
            guard scenePhase == .active, selectedSegment == .terminal else { return }
            Task { await refreshTerminalSnapshot() }
        }
        .task(id: TerminalStreamKey(
            surfaceID: activeSurface?.id,
            isActive: scenePhase == .active,
            isTerminalVisible: selectedSegment == .terminal,
            supportsLive: store.supportsLiveTerminal
        )) {
            guard scenePhase == .active, selectedSegment == .terminal, let surface = activeSurface else {
                liveSession = nil
                return
            }
            await runTerminalStream(surface: surface)
        }
        .alert(
            String(localized: "workspaces.rename.title", defaultValue: "Rename Workspace"),
            isPresented: $showRenameAlert
        ) {
            TextField(String(localized: "workspaces.rename.placeholder", defaultValue: "Workspace title"), text: $renameDraft)
            Button(String(localized: "common.cancel", defaultValue: "Cancel"), role: .cancel) {}
            Button(String(localized: "workspaces.rename.save", defaultValue: "Save")) {
                let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                Task {
                    let response = await store.renameWorkspace(id: workspaceID, title: trimmed)
                    if case let .failure(issue) = response {
                        operationError = issue.label
                    }
                }
            }
        }
        .confirmationDialog(
            String(localized: "workspaces.close.confirm", defaultValue: "Close Workspace?"),
            isPresented: $showCloseConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "workspaces.close", defaultValue: "Close Workspace"), role: .destructive) {
                Task {
                    let response = await store.closeWorkspace(id: workspaceID)
                    switch response {
                    case .snapshot:
                        dismiss()
                    case let .failure(issue):
                        operationError = issue.label
                    default:
                        dismiss()
                    }
                }
            }
        } message: {
            if let title = workspace?.title {
                Text(verbatim: title)
            }
        }
        .alert(
            String(localized: "workspaces.action.errorTitle", defaultValue: "Action Failed"),
            isPresented: Binding(
                get: { operationError != nil },
                set: { if !$0 { operationError = nil } }
            )
        ) {
            Button(String(localized: "common.ok", defaultValue: "OK"), role: .cancel) { operationError = nil }
        } message: {
            if let operationError {
                Text(operationError)
            }
        }
        .sensoryFeedback(.warning, trigger: destructiveWarningTrigger)
    }

    // MARK: - Title Header & Surface Strip

    private var titleHeader: some View {
        VStack(spacing: 1) {
            Text(verbatim: workspace?.title ?? String(localized: "workspaces.detail", defaultValue: "Workspace"))
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            if let branch = workspace?.gitBranch, !branch.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: workspace?.isWorktree == true ? "square.split.2x2" : "arrow.triangle.branch")
                        .font(.caption2)
                    Text(verbatim: branch)
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
            } else if let dir = workspace?.directory, !dir.isEmpty {
                Text(verbatim: URL(fileURLWithPath: dir).lastPathComponent)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func surfaceStrip(_ workspace: RemoteWorkspace) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(workspace.surfaces) { surface in
                    let isSelected = surface.id == activeSurface?.id
                    let chip = Button {
                        selectSurface(surface.id)
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(dotColor(for: surface))
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(verbatim: surfaceLabel(surface))
                                    .font(.caption.weight(isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                if let role = surface.seatRole?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
                                    Text(verbatim: role)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .frame(minHeight: 36)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)

                    if store.canManagePanes && store.canControlWorkspaces && workspace.surfaces.count > 1 {
                        chip.contextMenu {
                            Button(role: .destructive) {
                                closePane(surfaceID: surface.id)
                            } label: {
                                Label(String(localized: "workspaces.pane.close", defaultValue: "Close Pane"), systemImage: "xmark")
                            }
                        }
                    } else {
                        chip
                    }
                }

                if store.canManagePanes && store.canControlWorkspaces {
                    Menu {
                        Button {
                            createPane(.right)
                        } label: {
                            Label(String(localized: "workspaces.pane.newSplitRight", defaultValue: "New Split Right"), systemImage: "rectangle.split.2x1")
                        }
                        Button {
                            createPane(.down)
                        } label: {
                            Label(String(localized: "workspaces.pane.newSplitDown", defaultValue: "New Split Down"), systemImage: "rectangle.split.1x2")
                        }
                        Button {
                            createPane(.tab)
                        } label: {
                            Label(String(localized: "workspaces.pane.newTab", defaultValue: "New Tab"), systemImage: "plus.rectangle.on.rectangle")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .frame(minWidth: 36, minHeight: 36)
                            .background(Color.secondary.opacity(0.12), in: Circle())
                            .foregroundStyle(.primary)
                    }
                    .accessibilityLabel(String(localized: "workspaces.pane.add", defaultValue: "Add Pane"))
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
        .background(.bar)
    }

    // MARK: - Terminal Segment

    @ViewBuilder
    private func terminalSegment(workspace: RemoteWorkspace) -> some View {
        VStack(spacing: 0) {
            if !store.canControlWorkspaces {
                HStack(spacing: 8) {
                    Image(systemName: "eye")
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                    Text(String(
                        localized: "workspaces.terminal.readOnly",
                        defaultValue: "Read-only. Enable Control Workspaces on your computer to type or approve."
                    ))
                    .font(.caption)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.1))
            }

            if let surface = activeSurface {
                surfaceStatusBanner(surface)
            }

            terminalOutputBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let surface = activeSurface, streamPhase != .authPrompt {
                adaptiveDock(for: surface)
            }
        }
    }

    @ViewBuilder
    private func surfaceStatusBanner(_ surface: RemoteSurface) -> some View {
        if let prompt = surface.prompt {
            VStack(alignment: .leading, spacing: 4) {
                Label(
                    prompt.kind == .permission
                        ? String(localized: "workspaces.banner.permission", defaultValue: "Waiting for permission")
                        : String(localized: "workspaces.banner.question", defaultValue: "Waiting for your answer"),
                    systemImage: "exclamationmark.bubble.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)

                Text(verbatim: prompt.text)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12))
        } else if surface.activity == .working {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(String(
                    localized: "workspaces.banner.working",
                    defaultValue: "\(surfaceLabel(surface)) is working"
                ))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
            .background(Color.blue.opacity(0.08))
        }
    }

    @ViewBuilder
    private var terminalOutputBody: some View {
        switch streamPhase {
        case .authPrompt:
            ContentUnavailableView(
                String(localized: "live.authPrompt", defaultValue: "Sign in on your computer"),
                systemImage: "lock",
                description: Text(String(
                    localized: "live.authPrompt.detail",
                    defaultValue: "A sign-in is open in this terminal. Your phone doesn’t show or type into it."
                ))
            )
        case let .unavailable(message):
            ContentUnavailableView(
                message,
                systemImage: "terminal",
                description: Text(String(
                    localized: "workspaces.terminal.retryHint",
                    defaultValue: "Use the menu above to refresh and try again."
                ))
            )
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .live(text, _), let .reconnecting(text?, _):
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: GlobalChatTerminal.recent(text))
                    .font(.system(globalChatMonoStyle, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .defaultScrollAnchor(.bottom)
            .overlay(alignment: .top) {
                if case .reconnecting = streamPhase {
                    Text(String(localized: "live.reconnecting", defaultValue: "Reconnecting…"))
                        .font(.footnote)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8)
                }
            }
        case .reconnecting(nil, _):
            ProgressView(String(localized: "live.reconnecting", defaultValue: "Reconnecting…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Adaptive Dock & Inline Keyboard Bar

    private func adaptiveDock(for surface: RemoteSurface) -> some View {
        let canInteract = store.canControlWorkspaces
        return VStack(spacing: 8) {
            if let actionFeedback {
                Text(actionFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }

            if let prompt = surface.prompt, canInteract {
                promptDockActions(prompt: prompt, surface: surface)
            }

            if showKeyboardBar && canInteract {
                keyboardBar(for: surface)
            }

            HStack(spacing: 8) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        showKeyboardBar.toggle()
                    }
                } label: {
                    Image(systemName: showKeyboardBar ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.body.weight(.medium))
                        .foregroundStyle(showKeyboardBar ? Color.accentColor : Color.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(
                            showKeyboardBar ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.12),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canInteract)
                .accessibilityLabel(
                    showKeyboardBar
                        ? String(localized: "workspaces.keyboard.hide", defaultValue: "Hide Terminal Keys")
                        : String(localized: "workspaces.keyboard.show", defaultValue: "Show Terminal Keys")
                )

                TextField(
                    controlArmed
                        ? String(localized: "workspaces.composer.ctrlPlaceholder", defaultValue: "Type a letter for Ctrl+…")
                        : String(localized: "workspaces.composer.placeholder", defaultValue: "Reply or type to terminal…"),
                    text: $draft,
                    axis: .vertical
                )
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .focused($composerFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.send)
                .disabled(!canInteract)
                .onSubmit {
                    submitComposer(enter: true, surface: surface)
                }

                Button {
                    submitComposer(enter: true, surface: surface)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .disabled(!canInteract || sending || (draft.isEmpty && !controlArmed))
                .accessibilityLabel(String(localized: "workspaces.composer.send", defaultValue: "Send"))
            }
            .padding(.horizontal)
        }
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder
    private func promptDockActions(prompt: GlobalChatPrompt, surface: RemoteSurface) -> some View {
        if prompt.kind == .permission {
            HStack(spacing: 10) {
                Button {
                    sendPermission(prompt: prompt, allow: false, surface: surface)
                } label: {
                    Text(String(localized: "global.ask.deny", defaultValue: "Deny"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Button {
                    sendPermission(prompt: prompt, allow: true, surface: surface)
                } label: {
                    Text(
                        (!terminalCutOff && prompt.reportsWholeCommand)
                            ? String(localized: "global.ask.allow", defaultValue: "Allow")
                            : String(localized: "workspaces.allowEnter", defaultValue: "Allow (Enter)")
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }
            .padding(.horizontal)
            .disabled(sending)
        } else if prompt.kind == .question {
            if let labels = prompt.optionLabels, !labels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                            Button("\(index + 1). \(label)") {
                                sendPick(promptID: prompt.id, number: index + 1)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal)
                }
                .disabled(sending)
            } else if let optionCount = prompt.optionCount, optionCount > 0 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(1...min(optionCount, 9), id: \.self) { number in
                            Button("\(number)") {
                                sendPick(promptID: prompt.id, number: number)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .accessibilityLabel(String(localized: "global.pick.option", defaultValue: "Option \(number)"))
                        }
                    }
                    .padding(.horizontal)
                }
                .disabled(sending)
            }
        }
    }

    private func keyboardBar(for surface: RemoteSurface) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                keyButton(String(localized: "live.key.escape", defaultValue: "Esc"), .key(.escape), surface: surface)
                keyButton(String(localized: "live.key.tab", defaultValue: "Tab"), .key(.tab), surface: surface)
                Button {
                    controlArmed.toggle()
                } label: {
                    Text(String(localized: "live.key.ctrl", defaultValue: "Ctrl"))
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .tint(controlArmed ? .accentColor : .gray)
                .accessibilityAddTraits(controlArmed ? .isSelected : [])
                keyButton("←", .key(.left), label: String(localized: "live.key.left", defaultValue: "Left Arrow"), surface: surface)
                keyButton("↓", .key(.down), label: String(localized: "live.key.down", defaultValue: "Down Arrow"), surface: surface)
                keyButton("↑", .key(.up), label: String(localized: "live.key.up", defaultValue: "Up Arrow"), surface: surface)
                keyButton("→", .key(.right), label: String(localized: "live.key.right", defaultValue: "Right Arrow"), surface: surface)
                keyButton(String(localized: "live.key.interrupt", defaultValue: "Ctrl-C"), .key(.ctrlC), surface: surface)
                keyButton("⌫", .key(.backspace), label: String(localized: "live.key.backspace", defaultValue: "Backspace"), surface: surface)
                keyButton("⏎", .key(.enter), label: String(localized: "live.key.enter", defaultValue: "Enter"), surface: surface)

                PasteButton(payloadType: String.self) { strings in
                    guard let text = strings.first, !text.isEmpty else { return }
                    deliverInput(.paste(text), to: surface)
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 40)

                Button {
                    submitComposer(enter: false, surface: surface)
                } label: {
                    Image(systemName: "text.insert")
                        .frame(minWidth: 44, minHeight: 40)
                }
                .buttonStyle(.bordered)
                .disabled(draft.isEmpty)
                .accessibilityLabel(String(localized: "live.sendWithoutEnter", defaultValue: "Send Without Enter"))
            }
            .buttonBorderShape(.capsule)
            .padding(.horizontal)
        }
        .disabled(sending)
    }

    private func keyButton(
        _ title: String,
        _ input: LiveTerminalInput,
        label: String? = nil,
        surface: RemoteSurface
    ) -> some View {
        Button {
            deliverInput(input, to: surface)
        } label: {
            Text(verbatim: title)
                .font(.caption.weight(.medium))
                .frame(minWidth: 44, minHeight: 40)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(label ?? title)
    }

    // MARK: - Changes Segment

    @ViewBuilder
    private func changesSegment(workspace: RemoteWorkspace) -> some View {
        if !store.canDiff {
            ContentUnavailableView(
                String(localized: "workspaces.diff.unavailable", defaultValue: "Changes Unavailable"),
                systemImage: "doc.plaintext",
                description: Text(String(
                    localized: "workspaces.diff.unavailable.detail",
                    defaultValue: "Your computer does not currently share uncommitted diffs."
                ))
            )
        } else if let surface = activeSurface {
            GlobalChatDiffView(
                isVisible: scenePhase == .active && selectedSegment == .changes,
                actions: store.canDiffActions && store.canControlWorkspaces,
                workspaceID: workspace.id,
                surfaceID: surface.id,
                request: store.diffAdapter
            )
            .id(surface.id)
        } else {
            ContentUnavailableView(
                String(localized: "workspaces.diff.noSurface", defaultValue: "No Active Terminal"),
                systemImage: "doc.plaintext"
            )
        }
    }

    // MARK: - Streaming & Actions

    private func selectSurface(_ surfaceID: UUID) {
        guard selectedSurfaceID != surfaceID else { return }
        selectedSurfaceID = surfaceID
        streamPhase = .loading
        liveSession = nil
        terminalCutOff = true
        controlArmed = false
        actionFeedback = nil
    }

    private func runTerminalStream(surface: RemoteSurface) async {
        await refreshTerminalSnapshot()
        guard !Task.isCancelled else { return }

        if store.supportsLiveTerminal {
            var failures = 0
            while !Task.isCancelled {
                guard let session = store.liveTerminal(workspaceID: workspaceID, surfaceID: surface.id) else {
                    break
                }
                liveSession = session
                do {
                    for try await frame in session.frames {
                        guard !Task.isCancelled else { return }
                        failures = 0
                        switch frame {
                        case let .screen(screen):
                            streamPhase = .live(text: screen.text, surfaceID: screen.surfaceID)
                        case .heartbeat:
                            break
                        case let .end(reason):
                            liveSession = nil
                            switch reason {
                            case .authPrompt:
                                streamPhase = .authPrompt
                                return
                            case .unavailable:
                                streamPhase = .unavailable(String(
                                    localized: "live.unavailable",
                                    defaultValue: "Terminal Unavailable"
                                ))
                                return
                            }
                        }
                    }
                } catch {
                    if Task.isCancelled { return }
                }
                liveSession = nil
                streamPhase = .reconnecting(lastText: streamPhase.text, surfaceID: streamPhase.resolvedSurfaceID)
                failures += 1
                await refreshTerminalSnapshot()
                do { try await Task.sleep(for: .seconds(min(2 * failures, 10))) } catch { return }
            }
        }

        // Fallback polling when live streaming is unavailable.
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled else { return }
            await refreshTerminalSnapshot()
        }
    }

    private func refreshTerminalSnapshot() async {
        guard let surface = activeSurface else { return }
        let response = await store.terminalSnapshot(
            workspaceID: workspaceID,
            surfaceID: surface.id,
            promptID: surface.prompt?.id
        )
        switch response {
        case let .terminal(terminal):
            terminalCutOff = terminal.cutOff ?? true
            if case .reconnecting = streamPhase {
                streamPhase = .reconnecting(lastText: terminal.text, surfaceID: terminal.surfaceID)
            } else if streamPhase != .authPrompt {
                streamPhase = .live(text: terminal.text, surfaceID: terminal.surfaceID)
            }
        case let .failure(issue):
            if issue == .authPrompt {
                streamPhase = .authPrompt
            } else if streamPhase.text == nil {
                streamPhase = .unavailable(issue.label)
            }
        default:
            break
        }
    }

    private func submitComposer(enter: Bool, surface: RemoteSurface) {
        let text = draft
        if controlArmed {
            controlArmed = false
            draft = ""
            if let letter = text.lowercased().first(where: { $0.isASCII && $0.isLetter }) {
                deliverInput(.control(String(letter)), to: surface)
            }
            return
        }
        guard !text.isEmpty else {
            if enter { deliverInput(.key(.enter), to: surface) }
            return
        }
        draft = ""
        deliverInput(.text(enter ? text + "\r" : text), to: surface) {
            if draft.isEmpty { draft = text }
        }
    }

    private func deliverInput(
        _ input: LiveTerminalInput,
        to surface: RemoteSurface,
        onFailure: @escaping () -> Void = {}
    ) {
        guard store.canControlWorkspaces else { return }
        if case .key = input { controlArmed = false }
        let targetSurfaceID = streamPhase.resolvedSurfaceID ?? surface.id
        actionFeedback = nil

        if let liveSession {
            Task {
                let sent = input.isAcceptable ? await liveSession.send(targetSurfaceID, input) : false
                if !sent {
                    actionFeedback = String(
                        localized: "workspaces.input.failed",
                        defaultValue: "Your computer didn’t accept that input. Try again."
                    )
                    onFailure()
                }
            }
            return
        }

        sending = true
        Task {
            let response = await store.sendWorkspaceInput(
                workspaceID: workspaceID,
                surfaceID: targetSurfaceID,
                input: input,
                promptID: surface.prompt?.id
            )
            sending = false
            switch response {
            case .inputDelivered, .snapshot:
                await refreshTerminalSnapshot()
            case let .failure(issue):
                actionFeedback = issue.label
                onFailure()
            default:
                actionFeedback = WorkspaceIssue.unavailable.label
                onFailure()
            }
        }
    }

    private func sendPermission(prompt: GlobalChatPrompt, allow: Bool, surface: RemoteSurface) {
        guard store.canControlWorkspaces else { return }
        sending = true
        actionFeedback = nil
        Task {
            let response: WorkspaceResponse
            if !allow || (!terminalCutOff && prompt.reportsWholeCommand) {
                response = await store.answerPrompt(promptID: prompt.id, allow: allow)
            } else {
                response = await store.sendWorkspaceInput(
                    workspaceID: workspaceID,
                    surfaceID: surface.id,
                    input: .key(.enter),
                    promptID: prompt.id
                )
            }
            if case let .failure(issue) = response {
                actionFeedback = issue.label
            }
            await store.refreshWorkspaces()
            await refreshTerminalSnapshot()
            sending = false
        }
    }

    private func sendPick(promptID: UUID, number: Int) {
        guard store.canControlWorkspaces else { return }
        sending = true
        actionFeedback = nil
        Task {
            let response = await store.pickPrompt(promptID: promptID, number: number)
            if case let .failure(issue) = response {
                actionFeedback = issue.label
            }
            await store.refreshWorkspaces()
            await refreshTerminalSnapshot()
            sending = false
        }
    }

    private func createPane(_ direction: PaneSplitDirection) {
        let spec = WorkspacePaneCreateSpec(id: UUID(), workspaceID: workspaceID, direction: direction)
        Task {
            let response = await store.createPane(spec)
            if case let .failure(issue) = response {
                operationError = issue.label
            }
        }
    }

    private func closePane(surfaceID: UUID) {
        Task {
            let response = await store.closePane(workspaceID: workspaceID, surfaceID: surfaceID)
            switch response {
            case .snapshot:
                if selectedSurfaceID == surfaceID {
                    selectedSurfaceID = nil
                }
            case let .failure(issue):
                operationError = issue.label
            default:
                break
            }
        }
    }

    private func surfaceLabel(_ surface: RemoteSurface) -> String {
        if let seat = surface.seatName?.trimmingCharacters(in: .whitespacesAndNewlines), !seat.isEmpty {
            return "@\(seat)"
        }
        return surface.provider?.title ?? surface.title
    }

    private func dotColor(for surface: RemoteSurface) -> Color {
        if surface.prompt != nil || surface.activity == .blocked { return .orange }
        if surface.activity == .working { return .blue }
        return .secondary.opacity(0.5)
    }
}
