import SwiftUI
import UIKit

private struct PromptDraft {
    enum Target: Equatable {
        case start(repositoryID: UUID?)
        case reply(jobID: UUID)
    }

    let messageID: UUID
    let jobID: UUID
    let target: Target
    let text: String

    var request: MobileChatRequest {
        switch target {
        case let .start(repositoryID):
            .start(jobID: jobID, messageID: messageID, repositoryID: repositoryID, prompt: text)
        case .reply:
            .reply(jobID: jobID, messageID: messageID, prompt: text)
        }
    }
}

private enum PromptSubmission {
    case editing
    case sending(PromptDraft)
    case failed(PromptDraft, CompanionIssue)

    var isSending: Bool {
        if case .sending = self { return true }
        return false
    }

    var issue: CompanionIssue? {
        if case let .failed(_, issue) = self { return issue }
        return nil
    }

    func draft(text: String, target: PromptDraft.Target) -> PromptDraft {
        if case let .failed(previous, _) = self,
           previous.text == text, previous.target == target {
            return previous
        }
        let jobID = switch target {
        case .start: UUID()
        case let .reply(jobID): jobID
        }
        return PromptDraft(messageID: UUID(), jobID: jobID, target: target, text: text)
    }
}

private extension String {
    var preparedPrompt: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canSubmitPrompt: Bool {
        !isEmpty && utf8.count <= MobileChatWire.maximumPromptBytes
    }
}

struct NewTaskView: View {
    let store: CompanionStore
    let onStart: (MobileChatJob) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var repositoryID: UUID?
    @State private var prompt = ""
    @State private var submission: PromptSubmission = .editing

    private var selectedRepository: UUID? {
        store.repositories.first { $0.id == repositoryID }?.id ?? store.repositories.first?.id
    }

    private var target: PromptDraft.Target? {
        if store.supportsWorkspaceTasks { return .start(repositoryID: nil) }
        return selectedRepository.map { .start(repositoryID: $0) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if !store.supportsWorkspaceTasks && store.repositories.count > 1 {
                        Picker(
                            String(localized: "task.repository", defaultValue: "Repository"),
                            selection: Binding(get: { selectedRepository }, set: { repositoryID = $0 })
                        ) {
                            ForEach(store.repositories) { repository in
                                Text(repository.name).tag(Optional(repository.id))
                            }
                        }
                    }
                    TextField(
                        String(localized: "task.prompt", defaultValue: "What should Programa do?"),
                        text: $prompt,
                        axis: .vertical
                    )
                    .lineLimit(3...8)
                }
                .disabled(submission.isSending)

                if let issue = submission.issue {
                    Text(issue.label).foregroundStyle(.secondary)
                } else if prompt.preparedPrompt.utf8.count > MobileChatWire.maximumPromptBytes {
                    Text(String(localized: "task.tooLong", defaultValue: "This message is too long. Shorten it and try again."))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(String(localized: "task.new", defaultValue: "New Task"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "common.cancel", defaultValue: "Cancel")) { dismiss() }
                        .disabled(submission.isSending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if submission.isSending {
                        ProgressView()
                            .accessibilityLabel(String(localized: "task.sending", defaultValue: "Sending"))
                    } else {
                        Button(String(localized: "task.start", defaultValue: "Start"), action: send)
                            .disabled(target == nil || !prompt.preparedPrompt.canSubmitPrompt)
                    }
                }
            }
        }
        .interactiveDismissDisabled(submission.isSending)
    }

    private func send() {
        let text = prompt.preparedPrompt
        guard text.canSubmitPrompt, let target, !submission.isSending else { return }
        let draft = submission.draft(text: text, target: target)
        submission = .sending(draft)
        Task {
            do {
                let job = try await store.submit(draft.request)
                onStart(job)
            } catch {
                submission = .failed(draft, CompanionIssue(error))
            }
        }
    }
}

struct ConversationView: View {
    let store: CompanionStore
    let jobID: UUID

    private enum EarlierHistory {
        case none
        case available
        case loading
        case failed(CompanionIssue)
    }

    private struct LoadedHistory {
        var messages: [MobileChatMessage]
        var earlier: EarlierHistory
        var includesEarlier: Bool
    }

    private enum History {
        case loading
        case failed(CompanionIssue)
        case loaded(LoadedHistory)
    }

    private struct RefreshActivity: Equatable {
        let scene: ScenePhase
        let newReplies: Int
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var history: History = .loading
    @State private var reply = ""
    @State private var submission: PromptSubmission = .editing
    @State private var newReplies = 0
    @State private var replySentCount = 0

    private var job: MobileChatJob? { store.job(jobID) }

    private var acknowledgedHistory: LoadedHistory? {
        guard job != nil else { return nil }
        let messages = store.acknowledgedMessage(for: jobID).map { [$0] } ?? []
        return LoadedHistory(messages: messages, earlier: .none, includesEarlier: false)
    }

    var body: some View {
        Group {
            switch history {
            case .loading:
                if let acknowledgedHistory {
                    transcript(acknowledgedHistory)
                } else {
                    ProgressView()
                }
            case let .failed(issue):
                if let acknowledgedHistory {
                    transcript(acknowledgedHistory)
                        .safeAreaInset(edge: .top, spacing: 0) { connectionNotice(issue) }
                } else {
                    ContentUnavailableView {
                        Label(String(localized: "thread.unavailable", defaultValue: "Conversation Unavailable"), systemImage: "exclamationmark.bubble")
                    } description: {
                        Text(issue.label)
                    } actions: {
                        Button(String(localized: "common.retry", defaultValue: "Try Again")) { newReplies += 1 }
                    }
                }
            case let .loaded(page):
                if job != nil { transcript(page) }
            }
        }
        .navigationTitle(job?.title ?? String(localized: "thread.title", defaultValue: "Conversation"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let reference = job?.workspaceReference {
                ToolbarItem(placement: .topBarTrailing) {
                    MacWorkspaceShareLink(referenceID: reference)
                }
                if store.supportsLiveTerminal,
                   let workspace = store.workspaceSnapshot.details?.items.first(where: { $0.referenceID == reference }) {
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink {
                            LiveTerminalView(workspaceID: workspace.id, surfaceID: nil) {
                                store.liveTerminal(workspaceID: $0, surfaceID: $1)
                            }
                        } label: {
                            Label(String(localized: "live.open", defaultValue: "Live Terminal"), systemImage: "terminal")
                        }
                    }
                }
            }
        }
        .task(id: RefreshActivity(scene: scenePhase, newReplies: newReplies)) {
            if scenePhase == .active { await watch() }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { if job != nil { composer } }
        .sensoryFeedback(.success, trigger: replySentCount)
    }

    private func connectionNotice(_ issue: CompanionIssue) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(issue.label)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button(String(localized: "common.retry", defaultValue: "Try Again")) { newReplies += 1 }
                .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.top, 8)
        .background(.bar)
    }

    private func transcript(_ page: LoadedHistory) -> some View {
        var messages = page.messages
        if let lastAccepted = store.acknowledgedMessage(for: jobID),
           !messages.contains(where: { $0.id == lastAccepted.id }) {
            messages.append(lastAccepted)
        }
        let active = job?.state.isActive == true
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    earlierControl(page.earlier)
                        .frame(maxWidth: .infinity)
                    ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                        let next = index + 1 < messages.count ? messages[index + 1] : nil
                        let startsRun = index == 0 || messages[index - 1].role != message.role
                        ConversationMessageRow(
                            message: message,
                            endsRun: next.map { $0.role != message.role } ?? !(active && message.role != .user),
                            onCopy: { UIPasteboard.general.string = message.text }
                        )
                            .padding(.top, startsRun && index > 0 ? 10 : 0)
                            .id(message.id)
                            .transition(arrival(outgoing: message.role == .user))
                    }
                    if active {
                        TypingDots()
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(.fill.tertiary, in: MessageBubble(fromOwner: false, tail: true))
                            .padding(.top, 10)
                            .transition(arrival(outgoing: false))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(job?.state.label ?? "")
                            .id("typing")
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await refresh() }
            .onChange(of: messages.last?.id) { oldID, newID in
                if oldID != nil, let newID {
                    withAnimation(bubbleSpring) {
                        if active { reader.scrollTo("typing", anchor: .bottom) } else { reader.scrollTo(newID, anchor: .bottom) }
                    }
                }
            }
        }
    }

    private var bubbleSpring: Animation? {
        reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.22)
    }

    private func arrival(outgoing: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .scale(scale: 0.5, anchor: outgoing ? .bottomTrailing : .bottomLeading)
                .combined(with: .opacity)
                .combined(with: .offset(y: 16)),
            removal: .opacity
        )
    }

    @ViewBuilder private func earlierControl(_ state: EarlierHistory) -> some View {
        switch state {
        case .none:
            EmptyView()
        case .available:
            Button(String(localized: "thread.older", defaultValue: "Load Earlier Messages"), action: loadEarlier)
        case .loading:
            ProgressView()
                .accessibilityLabel(String(localized: "thread.loadingOlder", defaultValue: "Loading Earlier Messages"))
        case let .failed(issue):
            VStack(alignment: .leading, spacing: 8) {
                Text(issue.label).foregroundStyle(.secondary)
                Button(String(localized: "common.retry", defaultValue: "Try Again"), action: loadEarlier)
            }
        }
    }

    private var hasNotice: Bool {
        if submission.issue != nil { return true }
        if case .offline = store.connection, case .loaded = history { return true }
        return reply.preparedPrompt.utf8.count > MobileChatWire.maximumPromptBytes
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let issue = submission.issue {
                Text(issue.label).font(.footnote).foregroundStyle(.secondary)
            } else if case let .offline(_, issue) = store.connection, case .loaded = history {
                Text(issue.label).font(.footnote).foregroundStyle(.secondary)
                Button(String(localized: "common.retry", defaultValue: "Try Again")) { newReplies += 1 }
                    .frame(minHeight: 44)
            } else if reply.preparedPrompt.utf8.count > MobileChatWire.maximumPromptBytes {
                Text(String(localized: "task.tooLong", defaultValue: "This message is too long. Shorten it and try again."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var composer: some View {
        let hasText = !reply.preparedPrompt.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            if hasNotice {
                notices
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            HStack(alignment: .bottom, spacing: 6) {
                TextField(String(localized: "thread.reply", defaultValue: "Message"), text: $reply, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.leading, 16)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44, alignment: .leading)
                    .disabled(submission.isSending)
                if submission.isSending {
                    ProgressView()
                        .frame(width: 44, height: 44)
                        .accessibilityLabel(String(localized: "task.sending", defaultValue: "Sending"))
                } else if hasText {
                    Button(action: send) {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Color.accentColor, in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "thread.send", defaultValue: "Send Message"))
                    .disabled(job == nil || !reply.preparedPrompt.canSubmitPrompt)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.3).combined(with: .opacity))
                }
            }
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.3), value: hasText)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24, style: .continuous))
        }
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private func watch() async {
        await refresh()
        while !Task.isCancelled, let job {
            let delay: Duration
            if case .offline = store.connection { delay = .seconds(8) }
            else if job.state.isActive { delay = .seconds(2) }
            else { delay = .seconds(store.streaming ? 30 : 10) }
            do { try await Task.sleep(for: delay) } catch { return }
            if job.state.isActive { await refresh() }
            else { await store.refresh() }
        }
    }

    private func refresh() async {
        do {
            let page = try await store.history(for: jobID)
            if case var .loaded(previous) = history, previous.includesEarlier {
                let incoming = Set(page.messages.map(\.id))
                let lastID = previous.messages.last?.id
                previous.messages = previous.messages.filter { !incoming.contains($0.id) } + page.messages
                withAnimation(lastID == previous.messages.last?.id ? nil : bubbleSpring) { history = .loaded(previous) }
            } else {
                let loaded = LoadedHistory(
                    messages: page.messages,
                    earlier: page.hasEarlier ? .available : .none,
                    includesEarlier: false
                )
                if case let .loaded(previous) = history, previous.messages.last?.id != loaded.messages.last?.id {
                    withAnimation(bubbleSpring) { history = .loaded(loaded) }
                } else {
                    history = .loaded(loaded)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if case CompanionIssue.refused(.unavailable) = error { await store.refresh() }
            if job != nil, case .loaded = history { return }
            history = .failed(CompanionIssue(error))
        }
    }

    private func loadEarlier() {
        guard case var .loaded(page) = history, let before = page.messages.first?.id else { return }
        if case .loading = page.earlier { return }
        page.earlier = .loading
        page.includesEarlier = true
        history = .loaded(page)
        Task {
            do {
                let older = try await store.history(for: jobID, before: before)
                guard case var .loaded(current) = history else { return }
                let present = Set(current.messages.map(\.id))
                current.messages = older.messages.filter { !present.contains($0.id) } + current.messages
                current.earlier = older.hasEarlier ? .available : .none
                history = .loaded(current)
            } catch {
                guard case var .loaded(current) = history else { return }
                current.earlier = .failed(CompanionIssue(error))
                history = .loaded(current)
            }
        }
    }

    private func send() {
        let text = reply.preparedPrompt
        guard text.canSubmitPrompt, !submission.isSending else { return }
        let draft = submission.draft(text: text, target: .reply(jobID: jobID))
        submission = .sending(draft)
        Task {
            do {
                _ = try await store.submit(draft.request)
                reply = ""
                submission = .editing
                newReplies += 1
                replySentCount += 1
            } catch {
                submission = .failed(draft, CompanionIssue(error))
            }
        }
    }
}

struct ConversationMessageRow: View {
    let message: MobileChatMessage
    let endsRun: Bool
    let onCopy: (() -> Void)?

    var body: some View {
        switch message.role {
        case .user:
            Text(verbatim: message.text)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.accentColor, in: MessageBubble(fromOwner: true, tail: endsRun))
                .contextMenu { copyButton }
                .padding(.leading, 56)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel(Text(verbatim: "\(message.role.label): \(message.text)"))
        case .assistant:
            Text(verbatim: message.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.fill.tertiary, in: MessageBubble(fromOwner: false, tail: endsRun))
                .contextMenu { copyButton }
                .padding(.trailing, 40)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(Text(verbatim: "\(message.role.label): \(message.text)"))
        case .system:
            Text(verbatim: message.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 32)
                .padding(.vertical, 6)
        }
    }

    @ViewBuilder private var copyButton: some View {
        if let onCopy {
            Button(action: onCopy) {
                Label(String(localized: "global.copy", defaultValue: "Copy"), systemImage: "doc.on.doc")
            }
        }
    }
}

private extension MobileChatRole {
    var label: String {
        switch self {
        case .user: String(localized: "thread.role.user", defaultValue: "You")
        case .assistant: String(localized: "thread.role.agent", defaultValue: "Agent")
        case .system: String(localized: "thread.role.programa", defaultValue: "Programa")
        }
    }
}
