import SwiftUI

struct GlobalChatScreen: View {
    let isVisible: Bool
    let isFocused: Bool
    let request: @MainActor (GlobalChatRequest) async -> GlobalChatResponse
    let openWorkspace: ((UUID) -> Void)?
    let importHistory: (() -> Void)?
    let signIn: ((GlobalChatProvider) -> Void)?

    init(
        isVisible: Bool = true,
        isFocused: Bool = true,
        request: @escaping @MainActor (GlobalChatRequest) async -> GlobalChatResponse,
        openWorkspace: ((UUID) -> Void)? = nil,
        importHistory: (() -> Void)? = nil,
        signIn: ((GlobalChatProvider) -> Void)? = nil
    ) {
        self.isVisible = isVisible
        self.isFocused = isFocused
        self.request = request
        self.openWorkspace = openWorkspace
        self.importHistory = importHistory
        self.signIn = signIn
    }

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("globalChat.lastVisibleAt") private var lastVisibleAt: Double = 0
    @State private var state: LoadState = .loading
    @State private var draft = ""
    @State private var workspaceID: UUID?
    @State private var sheet: Sheet?
    @State private var handoff = ""
    @State private var requestState: RequestState = .ready(UUID())
    @State private var issue: GlobalChatIssue?
    @State private var activityContext: ActivityContext = .current
    @State private var history: HistoryPages = .available([])
    @State private var sendReceipt: SendReceipt?

    private enum LoadState {
        case loading, ready(GlobalChatSnapshot), failed(GlobalChatIssue)

        var isBusy: Bool {
            if case let .ready(snapshot) = self { return snapshot.busy }
            return false
        }
    }

    private enum ActivityContext {
        case current, returning, catchUp(through: Int64)
    }

    private enum RequestState {
        case ready(UUID), mutating(UUID)

        var isMutating: Bool {
            if case .mutating = self { return true }
            return false
        }
    }

    private struct SendReceipt {
        let id: UUID
        let text: String
        let workspaceID: UUID?
        let providerRevision: UUID

        func matches(_ text: String, workspaceID: UUID?, providerRevision: UUID) -> Bool {
            self.text == text && self.workspaceID == workspaceID && self.providerRevision == providerRevision
        }
    }

    private enum HistoryPages {
        case available([GlobalChatMessage]), exhausted([GlobalChatMessage])

        var messages: [GlobalChatMessage] {
            switch self {
            case let .available(messages), let .exhausted(messages): messages
            }
        }

        var canLoad: Bool {
            if case .exhausted = self { return false }
            return true
        }

        func keeping(_ additional: [GlobalChatMessage]) -> Self {
            let existing = Set(messages.map(\.id))
            let retained = messages + additional.filter { !existing.contains($0.id) }
            return canLoad ? .available(retained) : .exhausted(retained)
        }
    }

    private struct TerminalTarget: Identifiable {
        let workspaceID: UUID
        let id: UUID
    }

    private enum Sheet: Identifiable {
        case terminal(TerminalTarget), provider(GlobalChatProvider, revision: UUID)

        var id: String {
            switch self {
            case let .terminal(target): target.id.uuidString
            case let .provider(provider, _): provider.rawValue
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            switch state {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .failed(issue):
                ContentUnavailableView {
                    Label(issue.globalLabel, systemImage: "bubble.left.and.exclamationmark.bubble.right")
                } actions: {
                    Button(String(localized: "global.retry", defaultValue: "Try Again")) {
                        Task { await refresh() }
                    }
                }
            case let .ready(snapshot):
                header(snapshot)
                Divider()
                transcript(snapshot)
                composer(snapshot)
            }
        }
        .task(id: isVisible && isFocused && scenePhase == .active) {
            guard isVisible, isFocused, scenePhase == .active else { return }
            let now = Date.now.timeIntervalSince1970
            activityContext = lastVisibleAt > 0 && now - lastVisibleAt >= 3600 ? .returning : .current
            while !Task.isCancelled {
                await refresh()
                let interval: Duration
                if case let .ready(snapshot) = state, snapshot.busy { interval = .seconds(1) }
                else { interval = .seconds(4) }
                do { try await Task.sleep(for: interval) } catch { break }
            }
        }
        #if os(macOS)
        .task(id: isVisible) {
            if isVisible { await refresh(recordFocus: false) }
        }
        .task(id: isVisible && state.isBusy && (!isFocused || scenePhase != .active)) {
            while isVisible && state.isBusy && (!isFocused || scenePhase != .active) && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                await refresh(recordFocus: false)
            }
        }
        #endif
        .sheet(item: $sheet) { destination in
            switch destination {
            case let .terminal(target): TerminalPreview(
                target: target, isVisible: isVisible && scenePhase == .active, request: request,
                revoked: clearSharedContent, addToDraft: draft.isEmpty ? { terminal in
                    workspaceID = terminal.workspaceID
                    draft = terminal.text
                    sheet = nil
                } : nil
            )
            case let .provider(provider, revision): handoffView(provider, revision: revision)
            }
        }
        .onChange(of: draft) { _, _ in sendReceipt = nil }
        .onChange(of: workspaceID) { _, _ in sendReceipt = nil }
    }

    private func identity(_ snapshot: GlobalChatSnapshot) -> GlobalChatIdentity {
        snapshot.identity ?? .standard
    }

    private func header(_ snapshot: GlobalChatSnapshot) -> some View {
        let identity = identity(snapshot)
        return HStack(spacing: 10) {
            GlobalChatAvatar(emoji: identity.emoji, size: 34, isActive: snapshot.busy)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: identity.name).font(.headline)
                Text(snapshot.busy
                    ? String(localized: "global.status.thinking", defaultValue: "Thinking…")
                    : String(localized: "global.status.watching", defaultValue: "Watching \(snapshot.workspaces.count) workspaces"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            Spacer()
            Menu {
                ForEach(GlobalChatProvider.allCases, id: \.self) { provider in
                    Button {
                        beginHandoff(to: provider, snapshot: snapshot)
                    } label: {
                        if snapshot.provider == provider { Label(provider.title, systemImage: "checkmark") }
                        else { Text(verbatim: provider.title) }
                    }
                    .disabled(snapshot.provider == provider)
                }
            } label: {
                Label(snapshot.provider.title, systemImage: "cpu")
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .fixedSize()
            .disabled(snapshot.busy || requestState.isMutating)
            .accessibilityLabel(String(localized: "global.provider", defaultValue: "Chat Provider"))
            .accessibilityValue(snapshot.provider.title)
            if let importHistory {
                Button(action: importHistory) {
                    Label(String(localized: "global.import", defaultValue: "Import History"), systemImage: "square.and.arrow.down")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(String(localized: "global.import", defaultValue: "Import History"))
                .disabled(snapshot.busy || requestState.isMutating)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private func transcript(_ snapshot: GlobalChatSnapshot) -> some View {
        let earlierIDs = Set(history.messages.map(\.id))
        let messages = history.messages + snapshot.messages.filter { !earlierIDs.contains($0.id) }
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if messages.isEmpty { welcome(snapshot) }
                    if history.canLoad, (snapshot.hasEarlier || !history.messages.isEmpty), let first = messages.first?.id {
                        Button(String(localized: "global.loadEarlier", defaultValue: "Load Earlier Messages")) {
                            Task { await loadEarlier(before: first) }
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .disabled(requestState.isMutating)
                    }
                    ForEach(messages) { message in messageRow(message, snapshot: snapshot).id(message.id) }
                    if let action = snapshot.pendingAction { pendingAction(action) }
                    catchUp(snapshot)
                    pendingQuestions(snapshot)
                    if snapshot.busy { thinking(snapshot) }
                    if let issue = issue ?? snapshot.issue {
                        Label(issue.globalLabel, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                        if issue == .signInRequired, let signIn {
                            Button(String(localized: "global.signIn", defaultValue: "Sign In")) { signIn(snapshot.provider) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom").accessibilityHidden(true)
                }
                .frame(maxWidth: 720)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .onAppear { scroll.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: snapshot.messages.last?.id) { _, _ in scroll.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: snapshot.pendingAction?.id) { _, _ in scroll.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: catchUpCutoff(after: snapshot.seenThrough)) { _, cutoff in
                if cutoff != nil { scroll.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: history.messages.first?.id) { _, _ in
                if let newBoundary = history.messages.last?.id { scroll.scrollTo(newBoundary, anchor: .top) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .refreshable { await refresh() }
    }

    private func welcome(_ snapshot: GlobalChatSnapshot) -> some View {
        let identity = identity(snapshot)
        let persona = snapshot.persona ?? .neutral
        let suggestions = [
            String(localized: "global.suggestion.attention", defaultValue: "What needs my attention?"),
            String(localized: "global.suggestion.summary", defaultValue: "Summarize every workspace"),
            String(localized: "global.suggestion.stuck", defaultValue: "Which agents are stuck?"),
        ]
        let chips = ForEach(suggestions, id: \.self) { suggestion in
            Button(suggestion) { submit(suggestion, fromDraft: false, using: snapshot.providerRevision) }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(snapshot.busy || requestState.isMutating)
        }
        return VStack(spacing: 12) {
            GlobalChatAvatar(emoji: identity.emoji, size: 88, isActive: snapshot.busy)
                .padding(.bottom, 6)
            Text(verbatim: persona.emptyTitle(name: identity.name))
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(verbatim: persona.emptySubtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            ViewThatFits {
                HStack(spacing: 8) { chips }
                VStack(spacing: 8) { chips }
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func thinking(_ snapshot: GlobalChatSnapshot) -> some View {
        let identity = identity(snapshot)
        return HStack(spacing: 10) {
            GlobalChatAvatar(emoji: identity.emoji, size: 26, isActive: true)
            Text(String(localized: "global.thinking.named", defaultValue: "\(identity.name) is thinking…"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "global.working", defaultValue: "Working"))
    }

    private func pendingAction(_ action: GlobalChatAction) -> some View {
        card(String(localized: "global.reviewAction", defaultValue: "Review Terminal Action"), systemImage: "terminal.fill", tint: .accentColor) {
            workspaceLink(action.workspaceTitle, id: action.workspaceID, surfaceID: action.surfaceID)
            Text(verbatim: action.surfaceTitle).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: action.text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack {
                Button(String(localized: "global.sendToTerminal", defaultValue: "Send to Terminal")) {
                    Task { await mutate(.deliver(actionID: action.id)) }
                }
                .buttonStyle(.borderedProminent)
                Button(String(localized: "global.cancel", defaultValue: "Cancel")) {
                    Task { await mutate(.dismiss(actionID: action.id)) }
                }
                .buttonStyle(.bordered)
            }
            .disabled(requestState.isMutating)
        }
    }

    @ViewBuilder
    private func messageRow(_ message: GlobalChatMessage, snapshot: GlobalChatSnapshot) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 6) {
                    Text(verbatim: message.text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    messageWorkspace(message, snapshot: snapshot)
                }
            }
        } else if message.role == .activity {
            Label {
                Text(verbatim: message.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } icon: {
                Image(systemName: "terminal")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.leading, 36)
        } else {
            let identity = identity(snapshot)
            HStack(alignment: .top, spacing: 10) {
                GlobalChatAvatar(emoji: identity.emoji, size: 26)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(verbatim: identity.name).fontWeight(.semibold)
                        if let provider = message.provider {
                            Text(verbatim: "· \(provider.title)").foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    Text(verbatim: message.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    messageWorkspace(message, snapshot: snapshot)
                }
                Spacer(minLength: 24)
            }
        }
    }

    @ViewBuilder
    private func messageWorkspace(_ message: GlobalChatMessage, snapshot: GlobalChatSnapshot) -> some View {
        if let id = message.workspaceID,
           let workspace = snapshot.workspaces.first(where: { $0.id == id }) {
            workspaceLink(workspace.title, id: id, surfaceID: message.surfaceID)
                .font(.caption)
        }
    }

    @ViewBuilder
    private func catchUp(_ snapshot: GlobalChatSnapshot) -> some View {
        let cutoff = catchUpCutoff(after: snapshot.seenThrough)
        let unseen = snapshot.events.filter { $0.id > snapshot.seenThrough && $0.id <= (cutoff ?? .max) }
        if let through = unseen.map(\.id).max() {
            let recent = unseen.sorted {
                if ($0.kind == .needsInput) != ($1.kind == .needsInput) { return $0.kind == .needsInput }
                return $0.id > $1.id
            }
            card(cutoff != nil
                ? String(localized: "global.catchUp", defaultValue: "While You Were Away")
                : String(localized: "global.activity", defaultValue: "Workspace Activity"),
                systemImage: cutoff != nil ? "clock.arrow.circlepath" : "waveform.path.ecg",
                tint: .blue) {
                ForEach(recent) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            workspaceLink(event.workspaceTitle, id: event.workspaceID, surfaceID: event.surfaceID)
                            Spacer(minLength: 0)
                            let status = eventStatus(event, snapshot: snapshot)
                            statusPill(status.label, tint: status.tint)
                        }
                        if let text = event.text { Text(verbatim: text).font(.callout).lineLimit(3) }
                    }
                    if event.id != recent.last?.id { Divider() }
                }
                Button(String(localized: "global.caughtUp", defaultValue: "Mark as Seen")) {
                    Task {
                        if await mutate(.markSeen(through: through)) { activityContext = .current }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(requestState.isMutating)
            }
        }
    }

    private func catchUpCutoff(after seenThrough: Int64) -> Int64? {
        guard case let .catchUp(through) = activityContext, through > seenThrough else { return nil }
        return through
    }

    private func eventStatus(_ event: GlobalChatEvent, snapshot: GlobalChatSnapshot) -> (label: String, tint: Color) {
        if event.kind == .needsInput,
           snapshot.workspaces.first(where: { $0.id == event.workspaceID })?.surfaces.first(where: { $0.id == event.surfaceID })?.prompt == nil {
            return (String(localized: "global.resolved", defaultValue: "Resolved"), .green)
        }
        return (event.kind.globalLabel, event.kind.tint)
    }

    private func statusPill(_ label: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(tint).frame(width: 6, height: 6)
            Text(verbatim: label)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.12), in: Capsule())
        .fixedSize()
    }

    @ViewBuilder
    private func pendingQuestions(_ snapshot: GlobalChatSnapshot) -> some View {
        ForEach(snapshot.workspaces) { workspace in
            ForEach(workspace.surfaces.filter { $0.prompt != nil }) { surface in
                if let prompt = surface.prompt {
                    card(prompt.kind == .permission
                        ? String(localized: "global.approval", defaultValue: "Needs Approval")
                        : String(localized: "global.question", defaultValue: "Needs Input"),
                        systemImage: prompt.kind == .permission ? "hand.raised.fill" : "questionmark.bubble.fill",
                        tint: .orange) {
                        HStack(spacing: 8) {
                            workspaceLink(workspace.title, id: workspace.id, surfaceID: surface.id)
                            Spacer(minLength: 0)
                            if let provider = surface.provider { statusPill(provider.title, tint: .secondary) }
                        }
                        Text(verbatim: prompt.text).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func card<Content: View>(
        _ title: String, systemImage: String, tint: Color, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 8, content: content)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(tint.opacity(0.22)))
    }

    @ViewBuilder
    private func workspaceLink(_ title: String, id: UUID, surfaceID: UUID?) -> some View {
        if let openWorkspace {
            HStack(spacing: 6) {
                Button { openWorkspace(id) } label: { Label(title, systemImage: "macwindow") }
                    .buttonStyle(.borderless)
                if let surfaceID {
                    Button { sheet = .terminal(.init(workspaceID: id, id: surfaceID)) } label: {
                        Label(String(localized: "global.preview", defaultValue: "Terminal Preview"), systemImage: "terminal")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(String(localized: "global.preview", defaultValue: "Terminal Preview"))
                }
            }
        } else if let surfaceID {
            Button {
                sheet = .terminal(.init(workspaceID: id, id: surfaceID))
            } label: {
                Label(title, systemImage: "terminal")
            }
            .buttonStyle(.borderless)
        } else {
            Text(verbatim: title)
        }
    }

    private func composer(_ snapshot: GlobalChatSnapshot) -> some View {
        let workspace = snapshot.workspaces.first { $0.id == workspaceID }
        let targetAvailable = workspaceID == nil || workspace != nil
        let canSend = targetAvailable && !snapshot.busy && !requestState.isMutating
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.utf8.count <= MobileChatWire.maximumPromptBytes
        let name = identity(snapshot).name
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Menu {
                    Button(String(localized: "global.all", defaultValue: "All Workspaces")) { workspaceID = nil }
                    ForEach(snapshot.workspaces) { workspace in
                        Button(workspace.title) { workspaceID = workspace.id }
                    }
                } label: {
                    Label(workspace?.title ?? (targetAvailable
                        ? String(localized: "global.all", defaultValue: "All Workspaces")
                        : String(localized: "global.workspaceUnavailable", defaultValue: "Workspace Unavailable")), systemImage: "scope")
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                .frame(maxWidth: 260, alignment: .leading)
                Spacer()
                Menu {
                    ForEach(snapshot.workspaces) { workspace in
                        Menu(workspace.title) {
                            if let openWorkspace {
                                Button(String(localized: "global.openMac", defaultValue: "Open Workspace")) { openWorkspace(workspace.id) }
                            }
                            ForEach(workspace.surfaces) { surface in
                                Button {
                                    sheet = .terminal(.init(workspaceID: workspace.id, id: surface.id))
                                } label: {
                                    Label(surface.title, systemImage: "terminal")
                                }
                            }
                        }
                    }
                } label: {
                    Label(String(localized: "global.workspaces", defaultValue: "Workspaces"), systemImage: "macwindow.on.rectangle")
                }
                .fixedSize()
                .disabled(snapshot.workspaces.isEmpty)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .font(.callout)
            .foregroundStyle(.secondary)
            HStack(alignment: .bottom, spacing: 6) {
                TextField((snapshot.persona ?? .neutral).composerPlaceholder(name: name), text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .accessibilityLabel(String(localized: "global.message.named", defaultValue: "Message \(name)"))
                    .lineLimit(1...6)
                    .accessibilityIdentifier("GlobalChatComposer")
                    .padding(.leading, 16)
                    .padding(.vertical, 12)
                    #if os(macOS)
                    .onSubmit { send(using: snapshot.providerRevision) }
                    #endif
                Button {
                    send(using: snapshot.providerRevision)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.body.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(canSend ? Color.accentColor : Color.secondary.opacity(0.35), in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "global.send", defaultValue: "Send Message"))
                .disabled(!canSend)
                .animation(.smooth(duration: 0.15), value: canSend)
            }
            .padding(.trailing, 2)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        }
        .frame(maxWidth: 720)
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    private func send(using providerRevision: UUID) {
        submit(draft, fromDraft: true, using: providerRevision)
    }

    /// A suggestion is sent as is and never written into the draft: the draft's onChange would
    /// drop the receipt this call creates, and the user's own typing would be lost.
    private func submit(_ input: String, fromDraft: Bool, using providerRevision: UUID) {
        guard !requestState.isMutating else { return }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= MobileChatWire.maximumPromptBytes else { return }
        let receipt: SendReceipt
        if let current = sendReceipt, current.matches(text, workspaceID: workspaceID, providerRevision: providerRevision) {
            receipt = current
        } else {
            receipt = SendReceipt(id: UUID(), text: text, workspaceID: workspaceID, providerRevision: providerRevision)
            sendReceipt = receipt
        }
        Task {
            let command = GlobalChatRequest.send(id: receipt.id, text: receipt.text, workspaceID: receipt.workspaceID, providerRevision: receipt.providerRevision)
            guard await mutate(command), sendReceipt?.id == receipt.id else { return }
            sendReceipt = nil
            if fromDraft, draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
        }
    }

    private func beginHandoff(to provider: GlobalChatProvider, snapshot: GlobalChatSnapshot) {
        issue = nil
        let recent = [
            (GlobalChatMessage.Role.user, String(localized: "global.lastRequest", defaultValue: "Latest request")),
            (GlobalChatMessage.Role.assistant, String(localized: "global.lastReply", defaultValue: "Latest reply")),
        ]
        handoff = recent.compactMap { role, label in
            snapshot.messages.last(where: { $0.role == role }).map { "\(label): \($0.text.prefix(180))" }
        }.joined(separator: "\n\n")
        sheet = .provider(provider, revision: snapshot.providerRevision)
    }

    private func handoffView(_ provider: GlobalChatProvider, revision: UUID) -> some View {
        let snapshot: GlobalChatSnapshot? = if case let .ready(snapshot) = state { snapshot } else { nil }
        let identity = snapshot?.identity ?? .standard
        let limit = 2_000
        let bytes = handoff.utf8.count
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                GlobalChatAvatar(emoji: identity.emoji, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "global.handoff.title", defaultValue: "Hand Off to \(provider.title)"))
                        .font(.title3.weight(.semibold))
                    Text(String(localized: "global.handoff.info.named", defaultValue: "\(identity.name) starts a fresh \(provider.title) session. Only the notes below carry over."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let current = snapshot?.provider {
                HStack(spacing: 8) {
                    statusPill(current.title, tint: .secondary)
                    Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    statusPill(provider.title, tint: .accentColor)
                }
                .accessibilityElement(children: .combine)
            }
            ZStack(alignment: .topLeading) {
                TextEditor(text: $handoff)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel(String(localized: "global.handoff", defaultValue: "Provider Handoff"))
                    .padding(8)
                if handoff.isEmpty {
                    Text(String(localized: "global.handoff.placeholder", defaultValue: "Nothing carries over yet. Add notes for the next provider, or leave this empty for a clean start."))
                        .foregroundStyle(.tertiary)
                        #if os(macOS)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        #else
                        .padding(.horizontal, 13)
                        .padding(.vertical, 16)
                        #endif
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 140)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            HStack(alignment: .firstTextBaseline) {
                if let issue {
                    Label(issue.globalLabel, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Text(String(localized: "global.handoff.count", defaultValue: "\(bytes) of \(limit) bytes"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(bytes > limit ? Color.red : Color.secondary)
            }
            HStack {
                Spacer()
                Button(String(localized: "global.cancel", defaultValue: "Cancel")) { sheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "global.handoff.switch", defaultValue: "Switch to \(provider.title)")) {
                    let text = handoff.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        if await mutate(.switchProvider(id: UUID(), provider: provider, handoff: text, providerRevision: revision)) { sheet = nil }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(requestState.isMutating || bytes > limit)
            }
            .controlSize(.large)
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 520)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func refresh(recordFocus: Bool = true) async {
        guard case let .ready(revision) = requestState else { return }
        let response = await request(.snapshot)
        guard !Task.isCancelled, case .ready(revision) = requestState else { return }
        accept(response)
        if recordFocus, case let .snapshot(snapshot) = response {
            lastVisibleAt = Date.now.timeIntervalSince1970
            if case .returning = activityContext {
                if let latest = snapshot.events.map(\.id).max(), latest > snapshot.seenThrough {
                    activityContext = .catchUp(through: latest)
                } else {
                    activityContext = .current
                }
            }
        }
    }

    @discardableResult private func mutate(_ command: GlobalChatRequest) async -> Bool {
        guard let response = await performMutation(command) else { return false }
        accept(response)
        if case .snapshot = response { return true }
        return false
    }

    private func loadEarlier(before boundary: UUID) async {
        guard history.canLoad, let response = await performMutation(.history(before: boundary)) else { return }
        guard case let .messages(messages) = response else { accept(response); return }
        let existing = Set(history.messages.map(\.id)).union([boundary])
        let older = messages.filter { !existing.contains($0.id) }
        history = older.isEmpty ? .exhausted(history.messages) : .available(older + history.messages)
    }

    private func performMutation(_ command: GlobalChatRequest) async -> GlobalChatResponse? {
        guard case .ready = requestState else { return nil }
        let id = UUID()
        requestState = .mutating(id)
        issue = nil
        let response = await request(command)
        guard case .mutating(id) = requestState else { return nil }
        requestState = .ready(id)
        return Task.isCancelled ? nil : response
    }

    private func accept(_ response: GlobalChatResponse) {
        switch response {
        case let .snapshot(snapshot):
            if !history.messages.isEmpty,
               case let .ready(previous) = state,
               let first = snapshot.messages.first,
               let boundary = previous.messages.firstIndex(where: { $0.id == first.id }) {
                history = history.keeping(Array(previous.messages.prefix(upTo: boundary)))
            }
            state = .ready(snapshot)
        case .failure(.disabled): clearSharedContent()
        case let .failure(issue):
            if case .ready = state { self.issue = issue }
            else { state = .failed(issue) }
        case .terminal, .messages:
            break
        }
    }

    private func clearSharedContent() {
        requestState = .ready(UUID())
        issue = nil
        workspaceID = nil
        sheet = nil
        draft = ""
        handoff = ""
        history = .available([])
        sendReceipt = nil
        state = .failed(.disabled)
    }

    private struct TerminalPreview: View {
        let target: TerminalTarget
        let isVisible: Bool
        let request: @MainActor (GlobalChatRequest) async -> GlobalChatResponse
        let revoked: () -> Void
        let addToDraft: ((GlobalChatTerminal) -> Void)?
        @Environment(\.dismiss) private var dismiss
        @State private var response: GlobalChatResponse?

        var body: some View {
            NavigationStack {
                Group {
                    switch response {
                    case let .terminal(terminal):
                        ScrollView([.horizontal, .vertical]) {
                            Text(verbatim: terminal.text)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .padding()
                        }
                        .navigationTitle(terminal.title)
                    case let .failure(issue):
                        ContentUnavailableView(issue.globalLabel, systemImage: "terminal")
                    case .none, .snapshot, .messages:
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "global.closePreview", defaultValue: "Close Preview")) { dismiss() }
                    }
                    if case let .terminal(terminal) = response, let addToDraft, !terminal.text.isEmpty {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(String(localized: "global.previewDraft", defaultValue: "Add Output to Draft")) { addToDraft(terminal) }
                        }
                    }
                }
            }
            #if os(macOS)
            .frame(idealWidth: 640, idealHeight: 360)
            #endif
            .task(id: isVisible) {
                guard isVisible else { response = nil; return }
                while !Task.isCancelled {
                    let next = await request(.terminal(workspaceID: target.workspaceID, surfaceID: target.id))
                    guard !Task.isCancelled else { return }
                    if case .failure(.disabled) = next { revoked(); return }
                    response = next
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }
    }
}

private extension GlobalChatIssue {
    var globalLabel: String {
        switch self {
        case .disabled: String(localized: "global.disabled", defaultValue: "Enable Global Chat access in Programa on your Mac.")
        case .invalid: String(localized: "global.invalid", defaultValue: "Programa couldn’t use that request.")
        case .busy: String(localized: "global.busy", defaultValue: "Still working on the last request.")
        case .stale: String(localized: "global.stale", defaultValue: "The terminal changed. Review the current state and try again.")
        case .unavailable: String(localized: "global.unavailable", defaultValue: "The global chat is unavailable. Try again.")
        case .providerUnavailable: String(localized: "global.providerUnavailable", defaultValue: "Check the selected provider’s installation and sign-in on your Mac.")
        case .signInRequired: String(localized: "global.signInRequired", defaultValue: "Sign in to the selected provider on your Mac.")
        case .storage: String(localized: "global.storage", defaultValue: "Programa couldn’t save the conversation.")
        }
    }
}

private extension GlobalChatEvent.Kind {
    var globalLabel: String {
        switch self {
        case .needsInput: String(localized: "global.question", defaultValue: "Needs Input")
        case .working: String(localized: "global.working", defaultValue: "Working")
        case .idle: String(localized: "global.idle", defaultValue: "Idle")
        case .completed: String(localized: "global.completed", defaultValue: "Finished")
        case .failed: String(localized: "global.failed", defaultValue: "Failed")
        }
    }

    var tint: Color {
        switch self {
        case .needsInput: .orange
        case .working: .blue
        case .idle: .secondary
        case .completed: .green
        case .failed: .red
        }
    }
}

/// The Global chat's face: the owner's emoji in a red-rimmed disc that glows while a turn runs.
struct GlobalChatAvatar: View {
    let emoji: String
    let size: CGFloat
    var isActive = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Text(verbatim: emoji)
            .font(.system(size: size * 0.55))
            .frame(width: size, height: size)
            .background(Circle().fill(Color.red.opacity(0.1)))
            .overlay(Circle().strokeBorder(Color.red.opacity(isActive ? 0.75 : 0.3), lineWidth: max(1, size / 28)))
            .background {
                Circle()
                    .fill(Color.red.opacity(0.45))
                    .blur(radius: size / 5)
                    .scaleEffect(pulsing ? 1.2 : 0.8)
                    .opacity(isActive ? (pulsing ? 0.9 : 0.4) : 0.18)
            }
            .animation(pulsing ? .easeInOut(duration: 1).repeatForever(autoreverses: true) : .smooth, value: pulsing)
            .onAppear { pulsing = isActive && !reduceMotion }
            .onChange(of: isActive) { _, active in pulsing = active && !reduceMotion }
            .onChange(of: reduceMotion) { _, reduced in pulsing = isActive && !reduced }
            .accessibilityHidden(true)
    }
}
