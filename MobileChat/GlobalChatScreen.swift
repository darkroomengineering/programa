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
                Divider()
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

    private func header(_ snapshot: GlobalChatSnapshot) -> some View {
        HStack {
            Text(String(localized: "global.title", defaultValue: "Global")).font(.headline)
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
                Label(snapshot.provider.title, systemImage: "chevron.up.chevron.down")
            }
            .disabled(snapshot.busy || requestState.isMutating)
            .accessibilityLabel(String(localized: "global.provider", defaultValue: "Chat Provider"))
            .accessibilityValue(snapshot.provider.title)
            if let importHistory {
                Button(action: importHistory) {
                    Label(String(localized: "global.import", defaultValue: "Import History"), systemImage: "square.and.arrow.down")
                }
                .labelStyle(.iconOnly)
                .disabled(snapshot.busy || requestState.isMutating)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func transcript(_ snapshot: GlobalChatSnapshot) -> some View {
        let earlierIDs = Set(history.messages.map(\.id))
        let messages = history.messages + snapshot.messages.filter { !earlierIDs.contains($0.id) }
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if messages.isEmpty {
                        ContentUnavailableView(
                            (snapshot.persona ?? .neutral).emptyTitle,
                            systemImage: "bubble.left.and.bubble.right"
                        )
                    }
                    if history.canLoad, (snapshot.hasEarlier || !history.messages.isEmpty), let first = messages.first?.id {
                        Button(String(localized: "global.loadEarlier", defaultValue: "Load Earlier Messages")) {
                            Task { await loadEarlier(before: first) }
                        }
                        .disabled(requestState.isMutating)
                    }
                    ForEach(messages) { message in messageRow(message, snapshot: snapshot).id(message.id) }
                    if let action = snapshot.pendingAction { pendingAction(action) }
                    catchUp(snapshot)
                    pendingQuestions(snapshot)
                    if snapshot.busy { ProgressView().accessibilityLabel(String(localized: "global.working", defaultValue: "Working")) }
                    if let issue = issue ?? snapshot.issue {
                        Text(issue.globalLabel).font(.callout).foregroundStyle(.secondary)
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

    private func pendingAction(_ action: GlobalChatAction) -> some View {
        section(String(localized: "global.reviewAction", defaultValue: "Review Terminal Action")) {
            workspaceLink(action.workspaceTitle, id: action.workspaceID, surfaceID: action.surfaceID)
            Text(verbatim: action.surfaceTitle).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: action.text).textSelection(.enabled)
            HStack {
                Button(String(localized: "global.sendToTerminal", defaultValue: "Send to Terminal")) {
                    Task { await mutate(.deliver(actionID: action.id)) }
                }
                .buttonStyle(.borderedProminent)
                Button(String(localized: "global.cancel", defaultValue: "Cancel")) {
                    Task { await mutate(.dismiss(actionID: action.id)) }
                }
            }
            .disabled(requestState.isMutating)
        }
    }

    private func messageRow(_ message: GlobalChatMessage, snapshot: GlobalChatSnapshot) -> some View {
        HStack {
            if message.role == .user { Spacer(minLength: 24) }
            VStack(alignment: .leading, spacing: 6) {
                if let provider = message.provider, message.role == .assistant {
                    Text(verbatim: provider.title).font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: message.text)
                    .textSelection(.enabled)
                if let id = message.workspaceID,
                   let workspace = snapshot.workspaces.first(where: { $0.id == id }) {
                    workspaceLink(workspace.title, id: id, surfaceID: message.surfaceID)
                        .font(.caption)
                }
            }
            .padding(message.role == .user ? 10 : 0)
            .background(message.role == .user ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
            if message.role != .user { Spacer(minLength: 24) }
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
            section(cutoff != nil
                ? String(localized: "global.catchUp", defaultValue: "While You Were Away")
                : String(localized: "global.activity", defaultValue: "Workspace Activity")) {
                ForEach(recent) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        workspaceLink(event.workspaceTitle, id: event.workspaceID, surfaceID: event.surfaceID)
                        Text(eventLabel(event, snapshot: snapshot)).font(.caption).foregroundStyle(.secondary)
                        if let text = event.text { Text(verbatim: text).lineLimit(3) }
                    }
                }
                Button(String(localized: "global.caughtUp", defaultValue: "Mark as Seen")) {
                    Task {
                        if await mutate(.markSeen(through: through)) { activityContext = .current }
                    }
                }
                .disabled(requestState.isMutating)
            }
        }
    }

    private func catchUpCutoff(after seenThrough: Int64) -> Int64? {
        guard case let .catchUp(through) = activityContext, through > seenThrough else { return nil }
        return through
    }

    private func eventLabel(_ event: GlobalChatEvent, snapshot: GlobalChatSnapshot) -> String {
        if event.kind == .needsInput,
           snapshot.workspaces.first(where: { $0.id == event.workspaceID })?.surfaces.first(where: { $0.id == event.surfaceID })?.prompt == nil {
            return String(localized: "global.resolved", defaultValue: "Resolved")
        }
        return event.kind.globalLabel
    }

    @ViewBuilder
    private func pendingQuestions(_ snapshot: GlobalChatSnapshot) -> some View {
        ForEach(snapshot.workspaces) { workspace in
            ForEach(workspace.surfaces.filter { $0.prompt != nil }) { surface in
                if let prompt = surface.prompt {
                    section(prompt.kind == .permission
                        ? String(localized: "global.approval", defaultValue: "Needs Approval")
                        : String(localized: "global.question", defaultValue: "Needs Input")) {
                        workspaceLink(workspace.title, id: workspace.id, surfaceID: surface.id)
                        if let provider = surface.provider { Text(verbatim: provider.title).font(.caption).foregroundStyle(.secondary) }
                        Text(verbatim: prompt.text).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8, content: content).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(verbatim: title).font(.headline)
        }
    }

    @ViewBuilder
    private func workspaceLink(_ title: String, id: UUID, surfaceID: UUID?) -> some View {
        if let openWorkspace {
            HStack {
                Button { openWorkspace(id) } label: { Label(title, systemImage: "macwindow") }
                    .buttonStyle(.borderless)
                if let surfaceID {
                    Button { sheet = .terminal(.init(workspaceID: id, id: surfaceID)) } label: {
                        Label(String(localized: "global.preview", defaultValue: "Terminal Preview"), systemImage: "terminal")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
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
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu {
                    Button(String(localized: "global.all", defaultValue: "All Workspaces")) { workspaceID = nil }
                    ForEach(snapshot.workspaces) { workspace in
                        Button(workspace.title) { workspaceID = workspace.id }
                    }
                } label: {
                    Label(workspace?.title ?? (targetAvailable
                        ? String(localized: "global.all", defaultValue: "All Workspaces")
                        : String(localized: "global.workspaceUnavailable", defaultValue: "Workspace Unavailable")), systemImage: "at")
                }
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
                .disabled(snapshot.workspaces.isEmpty)
            }
            .font(.callout)
            HStack(alignment: .bottom) {
                TextField((snapshot.persona ?? .neutral).composerPlaceholder, text: $draft, axis: .vertical)
                    .accessibilityLabel(String(localized: "global.message", defaultValue: "Message Global"))
                    .lineLimit(1...6)
                    .accessibilityIdentifier("GlobalChatComposer")
                    .padding(8)
                Button {
                    send(using: snapshot.providerRevision)
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2).frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(String(localized: "global.send", defaultValue: "Send Message"))
                .disabled(!targetAvailable || snapshot.busy || requestState.isMutating || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.utf8.count > MobileChatWire.maximumPromptBytes)
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .frame(maxWidth: 720)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func send(using providerRevision: UUID) {
        guard !requestState.isMutating else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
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
            if await mutate(command), sendReceipt?.id == receipt.id, draft.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                sendReceipt = nil
                draft = ""
            }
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
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "global.handoffInfo", defaultValue: "Review what the next provider receives. Add only the context you want to share."))
                TextEditor(text: $handoff)
                    .accessibilityLabel(String(localized: "global.handoff", defaultValue: "Provider Handoff"))
                    .frame(minHeight: 100)
                if let issue {
                    Text(issue.globalLabel).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding()
            .navigationTitle(String(localized: "global.handoff", defaultValue: "Provider Handoff"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "global.cancel", defaultValue: "Cancel")) { sheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "global.switch", defaultValue: "Switch Provider")) {
                        let text = handoff.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            if await mutate(.switchProvider(id: UUID(), provider: provider, handoff: text, providerRevision: revision)) { sheet = nil }
                        }
                    }
                    .disabled(requestState.isMutating || handoff.utf8.count > 2_000)
                }
            }
        }
        #if os(macOS)
        .frame(idealWidth: 520, idealHeight: 260)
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
        case .busy: String(localized: "global.busy", defaultValue: "Global is still working.")
        case .stale: String(localized: "global.stale", defaultValue: "The terminal changed. Review the current state and try again.")
        case .unavailable: String(localized: "global.unavailable", defaultValue: "Global is unavailable. Try again.")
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
}
