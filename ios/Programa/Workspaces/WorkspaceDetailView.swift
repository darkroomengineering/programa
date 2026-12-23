import SwiftUI

struct WorkspaceDetailView: View {
    let store: CompanionStore
    let workspaceID: UUID
    let initialSurfaceID: UUID?

    private enum ActiveSheet: String, Identifiable {
        case changes
        case info
        var id: String { rawValue }
    }

    private enum TerminalStreamPhase: Equatable {
        case loading
        case live(text: String, styled: LiveTerminalStyledScreen?, columns: Int?, surfaceID: UUID)
        case reconnecting(lastText: String?, styled: LiveTerminalStyledScreen?, columns: Int?, surfaceID: UUID?)
        case authPrompt(since: ContinuousClock.Instant)
        case unavailable(String)

        var isLocked: Bool {
            if case .authPrompt = self { true } else { false }
        }

        var text: String? {
            switch self {
            case let .live(text, _, _, _): text
            case let .reconnecting(lastText, _, _, _): lastText
            case .loading, .authPrompt, .unavailable: nil
            }
        }

        var styled: LiveTerminalStyledScreen? {
            switch self {
            case let .live(_, styled, _, _): styled
            case let .reconnecting(_, styled, _, _): styled
            case .loading, .authPrompt, .unavailable: nil
            }
        }

        var columns: Int? {
            switch self {
            case let .live(_, _, columns, _): columns
            case let .reconnecting(_, _, columns, _): columns
            case .loading, .authPrompt, .unavailable: nil
            }
        }

        var resolvedSurfaceID: UUID? {
            switch self {
            case let .live(_, _, _, id): id
            case let .reconnecting(_, _, _, id): id
            case .loading, .authPrompt, .unavailable: nil
            }
        }
    }

    private struct TerminalStreamKey: Equatable {
        let surfaceID: UUID?
        let isActive: Bool
        let isTerminalVisible: Bool
        let supportsLive: Bool
        let usesStream: Bool
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("mobile.terminal.mode") private var storedTerminalModeRaw: String = MobileTerminalMode.reader.rawValue
    @AppStorage("mobile.terminal.fitWidthInRaw") private var fitWidthInRaw: Bool = true
    @AppStorage("mobile.terminal.fontSize") private var terminalFontSize: Double = 12.5

    @State private var activeSheet: ActiveSheet?
    @State private var selectedSurfaceID: UUID?
    @State private var streamPhase: TerminalStreamPhase = .loading
    @State private var liveSession: LiveTerminalSession?
    @State private var terminalCutOff = true
    @State private var userOverrodeModeForSurface = false

    @State private var draft = ""
    @State private var showKeyboardBar = false
    @State private var controlArmed = false
    @State private var sending = false
    @State private var actionFeedback: String?
    @State private var collapsedChoiceSignature: String?

    @State private var showRenameAlert = false
    @State private var renameDraft = ""
    @State private var showCloseConfirmation = false
    @State private var destructiveWarningTrigger = 0
    @State private var choiceTapTrigger = 0
    @State private var operationError: String?

    @FocusState private var composerFocused: Bool

    private var terminalModeBinding: Binding<MobileTerminalMode> {
        Binding(
            get: { MobileTerminalMode(rawValue: storedTerminalModeRaw) ?? .reader },
            set: { newValue in
                userOverrodeModeForSurface = true
                storedTerminalModeRaw = newValue.rawValue
            }
        )
    }

    private var terminalMode: MobileTerminalMode {
        if !userOverrodeModeForSurface, streamPhase.styled?.altScreen == true {
            return .raw
        }
        return MobileTerminalMode(rawValue: storedTerminalModeRaw) ?? .reader
    }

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

    private var detectedChoicePrompt: DetectedTerminalPrompt? {
        guard !streamPhase.isLocked else { return nil }
        return TerminalPromptParser.parse(screenText: streamPhase.text, explicitPrompt: activeSurface?.prompt)
    }

    private func choiceSignature(for prompt: DetectedTerminalPrompt) -> String {
        prompt.options.map(\.id).joined(separator: "|")
    }

    var body: some View {
        Group {
            if let workspace {
                VStack(spacing: 0) {
                    if workspace.surfaces.count > 1 && !composerFocused {
                        compactSurfaceStrip(workspace)
                    }

                    if !store.canControlWorkspaces {
                        readOnlyStrip
                    }

                    terminalOutputBody
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if let surface = activeSurface, !streamPhase.isLocked {
                        adaptiveDock(for: surface)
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
                ToolbarItemGroup(placement: .primaryAction) {
                    if store.canDiff {
                        Button {
                            activeSheet = .changes
                        } label: {
                            Image(systemName: "plus.forwardslash.minus")
                                .accessibilityLabel(String(localized: "workspaces.detail.changes", defaultValue: "Changes"))
                        }
                    }

                    Button {
                        activeSheet = .info
                    } label: {
                        Image(systemName: "info.circle")
                            .accessibilityLabel(String(localized: "workspaces.detail.info", defaultValue: "Info"))
                    }

                    moreMenu(for: workspace)
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            if let workspace {
                NavigationStack {
                    switch sheet {
                    case .changes:
                        changesSheetContent(workspace: workspace)
                            .navigationTitle(String(localized: "workspaces.detail.changes", defaultValue: "Changes"))
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button(String(localized: "common.done", defaultValue: "Done")) {
                                        activeSheet = nil
                                    }
                                }
                            }
                    case .info:
                        WorkspaceInfoTab(
                            store: store,
                            workspace: workspace,
                            onRename: {
                                activeSheet = nil
                                renameDraft = workspace.title
                                showRenameAlert = true
                            },
                            onClose: {
                                activeSheet = nil
                                destructiveWarningTrigger += 1
                                showCloseConfirmation = true
                            }
                        )
                        .navigationTitle(String(localized: "workspaces.detail.info", defaultValue: "Workspace Info"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button(String(localized: "common.done", defaultValue: "Done")) {
                                    activeSheet = nil
                                }
                            }
                        }
                    }
                }
                .presentationDetents(sheet == .info ? [.medium, .large] : [.large])
            }
        }
        .onAppear {
            if selectedSurfaceID == nil {
                selectedSurfaceID = activeSurface?.id
            }
        }
        .onChange(of: activeSurface?.prompt?.id) { _, _ in
            guard scenePhase == .active, activeSheet == nil else { return }
            Task { await refreshTerminalSnapshot() }
        }
        .task(id: TerminalStreamKey(
            surfaceID: activeSurface?.id,
            isActive: scenePhase == .active,
            isTerminalVisible: activeSheet == nil,
            supportsLive: store.supportsLiveTerminal,
            usesStream: store.usesTerminalStream
        )) {
            guard scenePhase == .active, activeSheet == nil, let surface = activeSurface else {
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
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: choiceTapTrigger)
    }

    // MARK: - Compact Nav Header & Pane Switcher

    @ViewBuilder
    private var titleHeader: some View {
        if let workspace, workspace.surfaces.count > 1 || (store.canManagePanes && store.canControlWorkspaces) {
            Menu {
                Section(String(localized: "workspaces.pane.section", defaultValue: "Panes")) {
                    ForEach(workspace.surfaces) { surface in
                        Button {
                            selectSurface(surface.id)
                        } label: {
                            if surface.id == activeSurface?.id {
                                Label(surfaceLabel(surface), systemImage: "checkmark")
                            } else {
                                Text(verbatim: surfaceLabel(surface))
                            }
                        }
                    }
                }

                if store.canManagePanes && store.canControlWorkspaces {
                    Section {
                        Button { createPane(.right) } label: {
                            Label(String(localized: "workspaces.pane.newSplitRight", defaultValue: "New Split Right"), systemImage: "rectangle.split.2x1")
                        }
                        Button { createPane(.down) } label: {
                            Label(String(localized: "workspaces.pane.newSplitDown", defaultValue: "New Split Down"), systemImage: "rectangle.split.1x2")
                        }
                        Button { createPane(.tab) } label: {
                            Label(String(localized: "workspaces.pane.newTab", defaultValue: "New Tab"), systemImage: "plus.rectangle.on.rectangle")
                        }
                    }
                }
            } label: {
                titleHeaderLabel(showChevron: workspace.surfaces.count > 1)
            }
        } else {
            titleHeaderLabel(showChevron: false)
        }
    }

    private func titleHeaderLabel(showChevron: Bool) -> some View {
        VStack(spacing: 1) {
            HStack(spacing: 4) {
                Text(verbatim: workspace?.title ?? String(localized: "workspaces.detail", defaultValue: "Workspace"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if showChevron {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            headerSubtitle
        }
    }

    @ViewBuilder
    private var headerSubtitle: some View {
        if let surface = activeSurface, surface.prompt != nil || detectedChoicePrompt != nil {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
                Text(String(localized: "workspaces.subtitle.waiting", defaultValue: "Needs input"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
        } else if let surface = activeSurface, surface.activity == .working {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.blue)
                    .frame(width: 6, height: 6)
                Text(String(localized: "workspaces.subtitle.working", defaultValue: "\(surfaceLabel(surface)) · Working"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.blue)
                    .lineLimit(1)
            }
        } else if let branch = workspace?.gitBranch, !branch.isEmpty {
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

    private func moreMenu(for workspace: RemoteWorkspace) -> some View {
        Menu {
            Section(String(localized: "workspaces.terminal.displaySection", defaultValue: "Terminal Display")) {
                Picker(
                    String(localized: "workspaces.terminal.mode", defaultValue: "View Mode"),
                    selection: terminalModeBinding
                ) {
                    ForEach(MobileTerminalMode.allCases) { mode in
                        Label(mode.label, systemImage: mode.systemImage).tag(mode)
                    }
                }

                if terminalMode == .raw {
                    Toggle(
                        String(localized: "workspaces.terminal.fitWidth", defaultValue: "Fit Width"),
                        isOn: $fitWidthInRaw
                    )
                }

                Button {
                    terminalFontSize = max(8.5, terminalFontSize - 1.5)
                } label: {
                    Label(String(localized: "workspaces.terminal.textSmaller", defaultValue: "Smaller Text"), systemImage: "textformat.size.smaller")
                }

                Button {
                    terminalFontSize = min(20.0, terminalFontSize + 1.5)
                } label: {
                    Label(String(localized: "workspaces.terminal.textLarger", defaultValue: "Larger Text"), systemImage: "textformat.size.larger")
                }

                if abs(terminalFontSize - 12.5) > 0.25 {
                    Button {
                        terminalFontSize = 12.5
                    } label: {
                        Label(String(localized: "workspaces.terminal.textReset", defaultValue: "Reset Text Size"), systemImage: "arrow.counterclockwise")
                    }
                }
            }

            if store.canManagePanes && store.canControlWorkspaces {
                Section(String(localized: "workspaces.pane.section", defaultValue: "Panes")) {
                    Button { createPane(.right) } label: {
                        Label(String(localized: "workspaces.pane.newSplitRight", defaultValue: "New Split Right"), systemImage: "rectangle.split.2x1")
                    }
                    Button { createPane(.down) } label: {
                        Label(String(localized: "workspaces.pane.newSplitDown", defaultValue: "New Split Down"), systemImage: "rectangle.split.1x2")
                    }
                    Button { createPane(.tab) } label: {
                        Label(String(localized: "workspaces.pane.newTab", defaultValue: "New Tab"), systemImage: "plus.rectangle.on.rectangle")
                    }
                }
            }

            Section {
                Button {
                    Task {
                        await store.refreshWorkspaces()
                        await refreshTerminalSnapshot()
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

    private func compactSurfaceStrip(_ workspace: RemoteWorkspace) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(workspace.surfaces) { surface in
                    let isSelected = surface.id == activeSurface?.id
                    let chip = Button {
                        selectSurface(surface.id)
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(dotColor(for: surface))
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                            Text(verbatim: surfaceLabel(surface))
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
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
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
        }
        .background(.bar)
    }

    private var readOnlyStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye")
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text(String(
                localized: "workspaces.terminal.readOnly",
                defaultValue: "Read-only. Enable Control Workspaces on your computer to type or approve."
            ))
            .font(.caption2)
            .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.1))
    }

    // MARK: - Terminal Canvas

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
            ZStack {
                Color(red: 0.059, green: 0.067, blue: 0.090)
                ProgressView()
                    .tint(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .live(text, styled, columns, _):
            MobileTerminalView(
                text: text,
                styled: styled,
                columns: columns,
                isReconnecting: false,
                mode: Binding(
                    get: { terminalMode },
                    set: { newValue in
                        userOverrodeModeForSurface = true
                        storedTerminalModeRaw = newValue.rawValue
                    }
                ),
                fitWidthInRaw: $fitWidthInRaw,
                fontSize: $terminalFontSize
            )
        case let .reconnecting(text?, styled, columns, _):
            MobileTerminalView(
                text: text,
                styled: styled,
                columns: columns,
                isReconnecting: true,
                mode: Binding(
                    get: { terminalMode },
                    set: { newValue in
                        userOverrodeModeForSurface = true
                        storedTerminalModeRaw = newValue.rawValue
                    }
                ),
                fitWidthInRaw: $fitWidthInRaw,
                fontSize: $terminalFontSize
            )
        case .reconnecting(nil, _, _, _):
            ZStack {
                Color(red: 0.059, green: 0.067, blue: 0.090)
                ProgressView(String(localized: "live.reconnecting", defaultValue: "Reconnecting…"))
                    .tint(.white)
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Adaptive Dock (Smart Choice Cards + Compact Composer)

    private func adaptiveDock(for surface: RemoteSurface) -> some View {
        let canInteract = store.canControlWorkspaces
        let choicePrompt = canInteract ? detectedChoicePrompt : nil
        let signature = choicePrompt.map(choiceSignature(for:))
        let showingChoices = choicePrompt != nil && collapsedChoiceSignature != signature

        return VStack(spacing: 8) {
            if let actionFeedback {
                Text(actionFeedback)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
            }

            if let prompt = surface.prompt, prompt.kind == .permission, canInteract {
                // A command too long for the dock scrolls with its buttons after it, so Allow follows all of it.
                ViewThatFits(in: .vertical) {
                    permissionCard(prompt: prompt, surface: surface)
                    ScrollView { permissionCard(prompt: prompt, surface: surface) }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(minHeight: 160)
                }
                .id(prompt.id)
            } else if let choicePrompt, showingChoices {
                choicePickerCard(choicePrompt, signature: signature!, surface: surface)
            } else if let choicePrompt, !showingChoices {
                collapsedChoiceBar(choicePrompt)
            }

            if showKeyboardBar && canInteract {
                keyboardBar(for: surface)
            }

            composerRow(for: surface, canInteract: canInteract, compactForChoices: showingChoices)
        }
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private func permissionCard(prompt: GlobalChatPrompt, surface: RemoteSurface) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(String(localized: "workspaces.banner.permission", defaultValue: "Waiting for permission"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Spacer()
            }

            Text(verbatim: prompt.command ?? prompt.text)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    sendPermission(prompt: prompt, allow: false, surface: surface)
                } label: {
                    Text(String(localized: "global.ask.deny", defaultValue: "Deny"))
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)

                Button {
                    sendPermission(prompt: prompt, allow: true, surface: surface)
                } label: {
                    Text(
                        (!terminalCutOff && prompt.reportsWholeCommand)
                            ? String(localized: "global.ask.allow", defaultValue: "Allow")
                            : String(localized: "workspaces.allowEnter", defaultValue: "Allow (Enter)")
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(sending)
        }
        .padding(12)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75)
        )
        .padding(.horizontal, 12)
    }

    private func choicePickerCard(
        _ prompt: DetectedTerminalPrompt,
        signature: String,
        surface: RemoteSurface
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: prompt.source == .screenConfirmation ? "questionmark.circle.fill" : "list.bullet.rectangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(verbatim: prompt.question ?? String(localized: "workspaces.choices.title", defaultValue: "Choose an option"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if prompt.supportsEscapeCancel {
                    Button {
                        choiceTapTrigger += 1
                        deliverInput(.key(.escape), to: surface)
                    } label: {
                        Text(String(localized: "live.key.escape", defaultValue: "Esc"))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(sending)
                }
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        collapsedChoiceSignature = signature
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, minHeight: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "workspaces.choices.collapse", defaultValue: "Hide Options"))
            }

            if prompt.source == .screenConfirmation && prompt.options.count == 2 {
                HStack(spacing: 10) {
                    ForEach(prompt.options) { option in
                        choiceButton(option, compactHorizontal: true, surface: surface)
                    }
                }
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 6) {
                        ForEach(prompt.options) { option in
                            choiceButton(option, compactHorizontal: false, surface: surface)
                        }
                    }
                }
                .frame(maxHeight: prompt.options.count > 4 ? 210 : nil)
            }
        }
        .padding(11)
        .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.75)
        )
        .padding(.horizontal, 12)
        .disabled(sending)
    }

    private func choiceButton(
        _ option: DetectedTerminalPrompt.Option,
        compactHorizontal: Bool,
        surface: RemoteSurface
    ) -> some View {
        Button {
            choiceTapTrigger += 1
            executeChoice(option, surface: surface)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                if let badge = option.badge {
                    Text(verbatim: badge)
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(option.isHighlighted ? Color.white : Color.accentColor)
                        .frame(minWidth: 24, minHeight: 24)
                        .background(
                            option.isHighlighted ? Color.accentColor : Color.accentColor.opacity(0.15),
                            in: Circle()
                        )
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.title)
                        .font(.subheadline.weight(option.isHighlighted ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                    if let detail = option.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                    }
                }

                if !compactHorizontal {
                    Spacer(minLength: 4)
                    Image(systemName: option.isCustomReply ? "keyboard" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: compactHorizontal ? .center : .leading)
            .background(
                option.isHighlighted ? Color.accentColor.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        option.isHighlighted ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.16),
                        lineWidth: option.isHighlighted ? 1.25 : 0.75
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func collapsedChoiceBar(_ prompt: DetectedTerminalPrompt) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) {
                collapsedChoiceSignature = nil
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(String(
                    localized: "workspaces.choices.show",
                    defaultValue: "Show \(prompt.options.count) detected options"
                ))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.up")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.11), in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
    }

    private func composerRow(
        for surface: RemoteSurface,
        canInteract: Bool,
        compactForChoices: Bool
    ) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    showKeyboardBar.toggle()
                }
            } label: {
                Image(systemName: showKeyboardBar ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(showKeyboardBar ? Color.accentColor : Color.secondary)
                    .frame(width: 38, height: 38)
                    .background(
                        showKeyboardBar ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12),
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

            Button {
                withAnimation(.snappy(duration: 0.18)) {
                    let next: MobileTerminalMode = terminalMode == .reader ? .raw : .reader
                    userOverrodeModeForSurface = true
                    storedTerminalModeRaw = next.rawValue
                }
            } label: {
                Image(systemName: terminalMode.systemImage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(terminalMode == .raw ? Color.accentColor : Color.secondary)
                    .frame(width: 38, height: 38)
                    .background(
                        terminalMode == .raw ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                terminalMode == .reader
                    ? String(localized: "workspaces.terminal.switchToRaw", defaultValue: "Switch to Raw Terminal")
                    : String(localized: "workspaces.terminal.switchToReader", defaultValue: "Switch to Reader View")
            )

            TextField(
                controlArmed
                    ? String(localized: "workspaces.composer.ctrlPlaceholder", defaultValue: "Type a letter for Ctrl+…")
                    : (compactForChoices
                        ? String(localized: "workspaces.composer.orReply", defaultValue: "Or type a custom reply…")
                        : String(localized: "workspaces.composer.placeholder", defaultValue: "Reply or type to terminal…")),
                text: $draft,
                axis: .vertical
            )
            .lineLimit(compactForChoices && !composerFocused ? 1...2 : 1...4)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 0.75)
            )
            .focused($composerFocused)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.send)
            .disabled(!canInteract)
            .onChange(of: draft) { before, after in
                switch SendKeyEdit(before: before, after: after) {
                case .text: break
                case let .ignored(text): draft = text
                case let .send(text):
                    draft = text
                    // The same refusals as the button beside the field.
                    if canInteract, !sending { submitComposer(enter: true, surface: surface) }
                }
            }

            Button {
                submitComposer(enter: true, surface: surface)
            } label: {
                Image(systemName: draft.isEmpty && !controlArmed ? "return" : "arrow.up")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(
                        (!canInteract || sending)
                            ? Color.secondary.opacity(0.35)
                            : (draft.isEmpty && !controlArmed ? Color.secondary.opacity(0.55) : Color.accentColor),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canInteract || sending)
            .accessibilityIdentifier("WorkspaceReplySend")
            .accessibilityLabel(
                draft.isEmpty && !controlArmed
                    ? String(localized: "live.key.enter", defaultValue: "Enter")
                    : String(localized: "workspaces.composer.send", defaultValue: "Send")
            )
        }
        .padding(.horizontal, 12)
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
                        .frame(minWidth: 42, minHeight: 36)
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
                .frame(minWidth: 42, minHeight: 36)

                Button {
                    submitComposer(enter: false, surface: surface)
                } label: {
                    Image(systemName: "text.insert")
                        .frame(minWidth: 42, minHeight: 36)
                }
                .buttonStyle(.bordered)
                .disabled(draft.isEmpty)
                .accessibilityLabel(String(localized: "live.sendWithoutEnter", defaultValue: "Send Without Enter"))
            }
            .buttonBorderShape(.capsule)
            .padding(.horizontal, 12)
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
                .frame(minWidth: 42, minHeight: 36)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(label ?? title)
    }

    // MARK: - Changes Sheet

    @ViewBuilder
    private func changesSheetContent(workspace: RemoteWorkspace) -> some View {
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
                isVisible: scenePhase == .active && activeSheet == .changes,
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
        userOverrodeModeForSurface = false
        controlArmed = false
        actionFeedback = nil
        collapsedChoiceSignature = nil
    }

    private func runTerminalStream(surface: RemoteSurface) async {
        await refreshTerminalSnapshot()
        guard !Task.isCancelled else { return }

        if store.supportsLiveTerminal {
            var failures = 0
            connecting: while !Task.isCancelled {
                guard let session = store.liveTerminal(workspaceID: workspaceID, surfaceID: surface.id) else {
                    break
                }
                liveSession = session
                do {
                    for try await update in session.updates {
                        guard !Task.isCancelled else { return }
                        failures = 0
                        switch update {
                        case let .screen(screen):
                            streamPhase = .live(
                                text: screen.text,
                                styled: screen.styled,
                                columns: screen.columns,
                                surfaceID: screen.surfaceID
                            )
                        case .locked:
                            // The session stays open: a stream shows the terminal again once the prompt is done.
                            streamPhase = .authPrompt(since: .now)
                        case let .end(reason):
                            liveSession = nil
                            switch reason {
                            case .authPrompt:
                                streamPhase = .authPrompt(since: .now)
                                await waitForUnlock()
                                continue connecting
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
                streamPhase = .reconnecting(
                    lastText: streamPhase.text,
                    styled: streamPhase.styled,
                    columns: streamPhase.columns,
                    surfaceID: streamPhase.resolvedSurfaceID
                )
                failures += 1
                await refreshTerminalSnapshot()
                do { try await Task.sleep(for: .seconds(min(2 * failures, 10))) } catch { return }
            }
        }

        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled else { return }
            await refreshTerminalSnapshot()
        }
    }

    /// The prompt is finished on the computer, so nothing here says when. Asks until the terminal may be shown again.
    private func waitForUnlock() async {
        while streamPhase.isLocked {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            await refreshTerminalSnapshot()
        }
    }

    private func refreshTerminalSnapshot() async {
        guard let surface = activeSurface else { return }
        let asked = ContinuousClock.now
        let response = await store.terminalSnapshot(
            workspaceID: workspaceID,
            surfaceID: surface.id,
            promptID: surface.prompt?.id
        )
        // A stream alone says what its terminal shows, and when it locks.
        if store.usesTerminalStream {
            if case let .terminal(terminal) = response { terminalCutOff = terminal.cutOff ?? true }
            return
        }
        // An answer from before the lock can hold the screen the lock hides.
        if case let .authPrompt(since) = streamPhase, asked < since { return }
        switch response {
        case let .terminal(terminal):
            terminalCutOff = terminal.cutOff ?? true
            // Clear any older styled frame when plain-text snapshot polling updates text so the
            // visible canvas never lags behind newly detected prompts.
            let keepStyled = streamPhase.text == terminal.text ? streamPhase.styled : nil
            if case .reconnecting = streamPhase {
                streamPhase = .reconnecting(
                    lastText: terminal.text,
                    styled: keepStyled,
                    columns: streamPhase.columns,
                    surfaceID: terminal.surfaceID
                )
            } else {
                streamPhase = .live(
                    text: terminal.text,
                    styled: keepStyled,
                    columns: streamPhase.columns,
                    surfaceID: terminal.surfaceID
                )
            }
        case let .failure(issue):
            if issue == .authPrompt {
                streamPhase = .authPrompt(since: .now)
            } else if streamPhase.text == nil {
                streamPhase = .unavailable(issue.label)
            }
        default:
            break
        }
    }

    private func executeChoice(_ option: DetectedTerminalPrompt.Option, surface: RemoteSurface) {
        guard store.canControlWorkspaces else { return }
        switch option.action {
        case let .hookPick(promptID, number):
            sendPick(promptID: promptID, number: number)
        case let .cursorDelta(delta):
            var keys: [LiveTerminalInput] = []
            if delta > 0 {
                keys.append(contentsOf: Array(repeating: .key(.down), count: delta))
            } else if delta < 0 {
                keys.append(contentsOf: Array(repeating: .key(.up), count: abs(delta)))
            }
            keys.append(.key(.enter))
            deliverSequence(keys, to: surface)
        case let .text(value):
            deliverInput(.text(value), to: surface)
        case let .focusReply(cursorDelta):
            if let delta = cursorDelta, delta != 0 {
                let step: LiveTerminalInput = delta > 0 ? .key(.down) : .key(.up)
                deliverSequence(Array(repeating: step, count: abs(delta)), to: surface)
            }
            composerFocused = true
        }
    }

    private func deliverSequence(_ inputs: [LiveTerminalInput], to surface: RemoteSurface) {
        guard store.canControlWorkspaces, !inputs.isEmpty else { return }
        let targetSurfaceID = streamPhase.resolvedSurfaceID ?? surface.id
        actionFeedback = nil
        sending = true
        Task {
            for (index, input) in inputs.enumerated() {
                let ok: Bool
                if let liveSession {
                    ok = input.isAcceptable ? await liveSession.send(targetSurfaceID, input) : false
                } else {
                    let response = await store.sendWorkspaceInput(
                        workspaceID: workspaceID,
                        surfaceID: targetSurfaceID,
                        input: input,
                        promptID: surface.prompt?.id
                    )
                    if case .inputDelivered = response { ok = true }
                    else if case .snapshot = response { ok = true }
                    else { ok = false }
                }
                if !ok {
                    actionFeedback = String(
                        localized: "workspaces.input.failed",
                        defaultValue: "Your computer didn’t accept that input. Try again."
                    )
                    break
                }
                if index + 1 < inputs.count {
                    try? await Task.sleep(for: .milliseconds(35))
                }
            }
            if liveSession == nil {
                await refreshTerminalSnapshot()
            }
            sending = false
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
