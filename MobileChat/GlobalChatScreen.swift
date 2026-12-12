import SwiftUI

/// Terminal text and quoted commands. Fixed-width body text fits too few columns on a phone.
#if os(iOS)
let globalChatMonoStyle: Font.TextStyle = .footnote
#else
let globalChatMonoStyle: Font.TextStyle = .callout
#endif
#if os(iOS)
import UIKit
#endif

/// A request to open one agent terminal, such as the one a tapped notification names. A new `id` is a new request.
struct GlobalChatTerminalRequest: Equatable, Identifiable {
    let id: UUID
    let workspaceID: UUID
    let surfaceID: UUID?
    let promptID: UUID?
}

struct GlobalChatScreen: View {
    let isVisible: Bool
    let isFocused: Bool
    let request: @MainActor (GlobalChatRequest) async -> GlobalChatResponse
    let pushed: GlobalChatPushed?
    let isLive: Bool
    let requestedTerminal: GlobalChatTerminalRequest?
    let openWorkspace: ((UUID) -> Void)?
    let importHistory: (() -> Void)?
    let signIn: ((GlobalChatProvider) -> Void)?
    /// Opens a live, typeable view of a terminal; nil on the Mac and for a Mac that predates it.
    let liveTerminal: ((UUID, UUID?) -> LiveTerminalSession?)?

    init(
        isVisible: Bool = true,
        isFocused: Bool = true,
        request: @escaping @MainActor (GlobalChatRequest) async -> GlobalChatResponse,
        pushed: GlobalChatPushed? = nil,
        isLive: Bool = false,
        requestedTerminal: GlobalChatTerminalRequest? = nil,
        openWorkspace: ((UUID) -> Void)? = nil,
        importHistory: (() -> Void)? = nil,
        signIn: ((GlobalChatProvider) -> Void)? = nil,
        liveTerminal: ((UUID, UUID?) -> LiveTerminalSession?)? = nil
    ) {
        self.isVisible = isVisible
        self.isFocused = isFocused
        self.request = request
        self.pushed = pushed
        self.isLive = isLive
        self.requestedTerminal = requestedTerminal
        self.openWorkspace = openWorkspace
        self.importHistory = importHistory
        self.signIn = signIn
        self.liveTerminal = liveTerminal
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("globalChat.lastVisibleAt") private var lastVisibleAt: Double = 0
    @State private var state: LoadState = .loading
    /// Whether the Mac's push stream is up, so the poll loop only backs it up.
    @State private var live = false
    /// A pushed frame arrived while the owner's action was in flight and was not applied.
    @State private var droppedPush = false
    @State private var draft = ""
    @State private var workspaceID: UUID?
    @State private var showingWorkspacePicker = false
    /// Terminal output added to the draft, sent with it as untrusted data.
    @State private var draftExcerpt: String?
    @State private var sheet: Sheet?
    @State private var openedRequest: UUID?
    @State private var confirmingClear = false
    @State private var handoff = ""
    @State private var requestState: RequestState = .ready(UUID())
    @State private var issue: BannerIssue?
    @State private var activityContext: ActivityContext = .returning(away: false, card: nil)
    @State private var history: HistoryPages = .available([])
    @State private var sendReceipt: SendReceipt?
    /// The message being sent, shown as a bubble right away and replaced in place by the
    /// stored message, which the Mac saves under the same id.
    @State private var outgoing: SendReceipt?
    @FocusState private var composerFocused: Bool
    /// Whether the transcript's end is in view. A new message pushes the transcript up from the
    /// bottom on its own then, so an extra scroll would fight that animation.
    @State private var atBottom = true
    /// A prompt card the bar above the transcript asked to bring into view.
    @State private var jumpTarget: TimelineKey?

    private enum LoadState {
        case loading, ready(GlobalChatSnapshot), failed(GlobalChatIssue)

        var isBusy: Bool {
            if case let .ready(snapshot) = self { return snapshot.busy }
            return false
        }

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }
    }

    /// Opens the terminal a notification named once the snapshot that lists it has arrived. A workspace that is
    /// gone by then leaves the chat as it is.
    private func openRequestedTerminal() {
        guard let requested = requestedTerminal, openedRequest != requested.id,
              case let .ready(snapshot) = state else { return }
        openedRequest = requested.id
        guard let workspace = snapshot.workspaces.first(where: { $0.id == requested.workspaceID }) else { return }
        let surface: GlobalChatSurface?
        if let id = requested.surfaceID {
            surface = workspace.surfaces.first { $0.id == id }
        } else {
            surface = workspace.surfaces.first { $0.prompt != nil } ?? workspace.surfaces.first
        }
        guard let surface else { return }
        // An answer applies only to the prompt the notification named, never to a later one in the same terminal.
        let prompt = surface.prompt.flatMap { $0.id == requested.promptID ? $0 : nil }
        sheet = .terminal(.init(workspaceID: workspace.id, id: surface.id, prompt: prompt))
    }

    /// `returning` waits for the first snapshot after focus comes back; `away` is an absence of an hour or more. `live`
    /// marks seen each event newer than `after`, which arrived while the chat was in view; older unseen events arrived
    /// while it was hidden and wait for a card. `card` is the newest event the catch-up card covers.
    private enum ActivityContext {
        case returning(away: Bool, card: Int64?), live(after: Int64, card: Int64?)

        var card: Int64? {
            switch self {
            case let .returning(_, card), let .live(_, card): card
            }
        }
    }

    typealias BannerIssue = GlobalChatScreenState.BannerIssue

    static func keepsLoadedPages(previousMark: UUID?, mark: UUID?, hasEarlier: Bool) -> Bool {
        GlobalChatScreenState.keepsLoadedPages(previousMark: previousMark, mark: mark, hasEarlier: hasEarlier)
    }

    static func banner(_ current: BannerIssue?, afterSuccessFrom origin: BannerIssue.Origin) -> BannerIssue? {
        GlobalChatScreenState.banner(current, afterSuccessFrom: origin)
    }

    static func banner(_ current: BannerIssue?, afterFailure issue: GlobalChatIssue, from origin: BannerIssue.Origin) -> BannerIssue {
        GlobalChatScreenState.banner(current, afterFailure: issue, from: origin)
    }

    static func keptWorkspace(_ workspaceID: UUID?, afterDraftChangedTo draft: String, excerpt: String?, sending: Bool) -> UUID? {
        GlobalChatScreenState.keptWorkspace(workspaceID, afterDraftChangedTo: draft, excerpt: excerpt, sending: sending)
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
        let excerpt: GlobalChatExcerpt?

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
        /// The prompt waiting in this terminal, answered from the preview where the whole of it is in view.
        var prompt: GlobalChatPrompt? = nil
    }

    private enum Sheet: Identifiable {
        case terminal(TerminalTarget), provider(GlobalChatProvider, revision: UUID), artifact(GlobalChatArtifactSummary)

        var id: String {
            switch self {
            case let .terminal(target): target.id.uuidString
            case let .provider(provider, _): provider.rawValue
            case let .artifact(artifact): "artifact-\(artifact.id)"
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
                #if os(macOS)
                header(snapshot)
                Divider()
                #endif
                #if os(iOS)
                // Bars registered with the scroll view, so messages pass under them behind the
                // system's edge blur instead of being cut off or read through the glass.
                transcript(snapshot)
                    .safeAreaBar(edge: .top, spacing: 0) { needsYou(snapshot) }
                    .safeAreaBar(edge: .bottom, spacing: 0) { composer(snapshot) }
                #else
                needsYou(snapshot)
                transcript(snapshot)
                    .safeAreaInset(edge: .bottom, spacing: 0) { composer(snapshot) }
                #endif
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case let .ready(snapshot) = state {
                ToolbarItem(placement: .principal) { titleMenu(snapshot) }
                if supportsClear { ToolbarItem(placement: .primaryAction) { clearButton(snapshot) } }
            }
        }
        #endif
        .task(id: isVisible && isFocused && scenePhase == .active) {
            guard isVisible, isFocused, scenePhase == .active else { return }
            let now = Date.now.timeIntervalSince1970
            // A card still up survives a short absence, such as opening a workspace from it.
            activityContext = .returning(away: lastVisibleAt > 0 && now - lastVisibleAt >= 3600, card: activityContext.card)
            while !Task.isCancelled {
                await refresh()
                let interval: Duration
                if live { interval = .seconds(30) }
                else if case let .ready(snapshot) = state, snapshot.busy { interval = .seconds(1) }
                else { interval = .seconds(4) }
                do { try await Task.sleep(for: interval) } catch { break }
            }
        }
        .onChange(of: isLive, initial: true) { _, isLive in live = isLive }
        .onChange(of: requestedTerminal?.id, initial: true) { openRequestedTerminal() }
        .onChange(of: state.isReady) { openRequestedTerminal() }
        .onChange(of: pushed?.id) {
            if let pushed { Task { await receive(pushed.response) } }
        }
        #if os(macOS)
        .task(id: isVisible) {
            // A hidden Ultra tab stays mounted, so it gives focus back instead of holding it.
            guard isVisible else { composerFocused = false; return }
            // Opening the tab puts the cursor in the composer, ahead of the terminal that had it.
            composerFocused = true
            await refresh(recordFocus: false)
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
                revoked: clearSharedContent,
                prompt: target.prompt,
                answer: { id, allow in await mutate(.answer(promptID: id, allow: allow)) },
                pick: supportsPick ? { id, number in await mutate(.pick(promptID: id, number: number)) } : nil,
                reply: supportsInput && isWaiting(target) ? { text, key in
                    await mutate(.input(
                        workspaceID: target.workspaceID, surfaceID: target.id, text: text, key: key,
                        promptID: target.prompt?.id ?? waitingPromptID(target)
                    ))
                } : nil,
                showsDiff: supportsDiff, showsDiffActions: supportsDiffActions,
                liveTerminal: liveTerminal,
                addToDraft: draft.isEmpty ? { terminal in
                    workspaceID = terminal.workspaceID
                    draft = terminal.text
                    draftExcerpt = terminal.text
                    sheet = nil
                } : nil
            )
            case let .provider(provider, revision): handoffView(provider, revision: revision)
            case let .artifact(artifact): artifactDiffSheet(artifact)
            }
        }
        .confirmationDialog(
            String(localized: "global.clear.title", defaultValue: "Clear Conversation?"),
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button(String(localized: "global.clear.confirm", defaultValue: "Clear")) {
                Task { await mutate(.clear(id: UUID())) }
            }
        } message: {
            Text(String(
                localized: "global.clear.message",
                defaultValue: "The conversation will be hidden on your Mac and iPhone. Ultra keeps its context, so it can still answer questions about earlier messages, and every message stays saved."
            ))
        }
        // A draft cleared for an in-flight send, or put back after it failed, keeps its receipt so a
        // retry reuses the id and the Mac does not store the message twice.
        .onChange(of: draft) { _, draft in
            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && outgoing == nil {
                workspaceID = nil
            } else {
                workspaceID = Self.keptWorkspace(
                    workspaceID, afterDraftChangedTo: draft, excerpt: draftExcerpt, sending: outgoing != nil
                )
            }
            if draft.isEmpty || (outgoing == nil && draftExcerpt.map({ GlobalChatExcerpt(locating: $0, in: draft) == nil }) == true) {
                draftExcerpt = nil
            }
            if outgoing == nil, sendReceipt?.text != draft.trimmingCharacters(in: .whitespacesAndNewlines) { sendReceipt = nil }
        }
        .onChange(of: workspaceID) { _, _ in if outgoing == nil { sendReceipt = nil } }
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
                providerOptions(snapshot)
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
            if supportsClear { clearButton(snapshot) }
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

    private func providerOptions(_ snapshot: GlobalChatSnapshot) -> some View {
        ForEach(GlobalChatProvider.allCases, id: \.self) { provider in
            Button {
                beginHandoff(to: provider, snapshot: snapshot)
            } label: {
                if snapshot.provider == provider { Label(provider.title, systemImage: "checkmark") }
                else { Text(verbatim: provider.title) }
            }
            .disabled(!snapshot.provider.canSelect(provider, ownerChoice: snapshot.providerChoice))
            .accessibilityAddTraits(snapshot.provider == provider ? .isSelected : [])
        }
    }

    /// Hides the conversation shown here; Ultra keeps its context and every stored message.
    private func clearButton(_ snapshot: GlobalChatSnapshot) -> some View {
        Button { confirmingClear = true } label: {
            Label(String(localized: "global.clear", defaultValue: "Clear Conversation"), systemImage: "eraser")
        }
        .labelStyle(.iconOnly)
        #if os(macOS)
        .buttonStyle(.borderless)
        #endif
        .help(String(localized: "global.clear", defaultValue: "Clear Conversation"))
        .disabled(
            (snapshot.messages.isEmpty && history.messages.isEmpty && Self.cards(snapshot).allSatisfy { $0.state.isPending })
                || requestState.isMutating
        )
    }

    #if os(iOS)
    /// Ultra's face and name in the navigation bar, like a contact in Messages. Tapping it
    /// switches the provider.
    private func titleMenu(_ snapshot: GlobalChatSnapshot) -> some View {
        let identity = identity(snapshot)
        return Menu {
            providerOptions(snapshot)
        } label: {
            HStack(spacing: 8) {
                GlobalChatAvatar(emoji: identity.emoji, size: 28, isActive: snapshot.busy)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: identity.name).font(.subheadline.weight(.semibold))
                    Text(snapshot.busy
                        ? String(localized: "global.status.thinking", defaultValue: "Thinking…")
                        : snapshot.provider.title)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                        .animation(.smooth, value: snapshot.busy)
                }
            }
            .foregroundStyle(.primary)
        }
        .disabled(snapshot.busy || requestState.isMutating)
        .accessibilityLabel(String(localized: "global.provider", defaultValue: "Chat Provider"))
        .accessibilityValue(snapshot.provider.title)
    }
    #endif

    /// Ultra's messages sit on the left with no avatar on iPhone, like a one-to-one thread in
    /// Messages; the Mac keeps the avatar beside each run.
    #if os(iOS)
    private static let showsAvatars = false
    #else
    private static let showsAvatars = true
    #endif

    private var bubbleSpring: Animation { .spring(duration: 0.4, bounce: 0.22) }

    /// New bubbles grow out of the corner nearest their sender, as in Messages. With Reduce
    /// Motion they fade in.
    private func arrival(outgoing: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .scale(scale: 0.5, anchor: outgoing ? .bottomTrailing : .bottomLeading)
                .combined(with: .opacity)
                .combined(with: .offset(y: 16)),
            removal: .opacity
        )
    }

    private var supportsClear: Bool {
        if case let .ready(snapshot) = state { return snapshot.supportsClear == true }
        return false
    }

    private var supportsDiffActions: Bool {
        if case let .ready(snapshot) = state { return snapshot.supportsDiffActions == true }
        return false
    }

    private var supportsDiff: Bool {
        if case let .ready(snapshot) = state { return snapshot.supportsDiff == true }
        return false
    }

    private var supportsInput: Bool {
        if case let .ready(snapshot) = state { return snapshot.supportsInput == true }
        return false
    }

    private func waitingPromptID(_ target: TerminalTarget) -> UUID? {
        guard case let .ready(snapshot) = state else { return nil }
        return snapshot.workspaces.first(where: { $0.id == target.workspaceID })?.surfaces.first(where: { $0.id == target.id })?.prompt?.id
    }

    /// Whether the terminal's agent waits for an answer, so the preview offers a reply.
    private func isWaiting(_ target: TerminalTarget) -> Bool {
        guard case let .ready(snapshot) = state,
              let surface = snapshot.workspaces.first(where: { $0.id == target.workspaceID })?.surfaces.first(where: { $0.id == target.id })
        else { return false }
        return surface.prompt != nil || surface.activity == .blocked
    }

    private var supportsPick: Bool {
        if case let .ready(snapshot) = state { return snapshot.supportsPick == true }
        return false
    }

    /// Every auto-scroll goes through here so a bottom scroll cannot win over a waiting card in the
    /// same update. Scrolling a card's top to the top of the view stops at the end of the
    /// transcript, so when everything below the card fits, the newest items show too; when it does
    /// not, the card's title and the start of its text stay in view rather than only its end beside
    /// its buttons.
    private func scrollToLatest(_ anchor: UUID?, _ scroll: ScrollViewProxy) {
        if let anchor { scroll.scrollTo(TimelineKey.card(anchor), anchor: .top) }
        else { scroll.scrollTo("bottom", anchor: .bottom) }
    }

    /// A new message or the typing indicator. At the bottom, the scroll view keeps its end in place
    /// while the new row grows in, so the history moves up with the row's own spring; scrolling too
    /// would start a second animation toward a target that is still moving.
    private func followLatest(_ anchor: UUID?, _ scroll: ScrollViewProxy) {
        if anchor == nil, atBottom { return }
        withAnimation(bubbleSpring) { scrollToLatest(anchor, scroll) }
    }

    /// The oldest card still waiting on the owner that arrived after their latest message. Cards
    /// from before it were already in front of them, so they no longer hold the view.
    private static func anchorCard(_ cards: [GlobalChatCard], messages: [GlobalChatMessage]) -> UUID? {
        let lastOwnerMessage = messages.last { $0.role == .user }?.date ?? .distantPast
        return cards.filter { $0.state.isPending && $0.date > lastOwnerMessage }.min { $0.date < $1.date }?.id
    }

    private enum TimelineKey: Hashable {
        case message(UUID), card(UUID), prompt(UUID)
    }

    private struct WaitingPrompt {
        let prompt: GlobalChatPrompt
        let workspace: GlobalChatWorkspace
        let surface: GlobalChatSurface
        let date: Date
    }

    private enum TimelineItem {
        case message(GlobalChatMessage), card(GlobalChatCard), prompt(WaitingPrompt)

        var key: TimelineKey {
            switch self {
            case let .message(message): .message(message.id)
            case let .card(card): .card(card.id)
            case let .prompt(waiting): .prompt(waiting.prompt.id)
            }
        }

        var date: Date {
            switch self {
            case let .message(message): message.date
            case let .card(card): card.date
            case let .prompt(waiting): waiting.date
            }
        }
    }

    /// Agents' questions and approvals the Mac dated, so each sits in the conversation where it arrived.
    /// An older Mac sends no date, and its prompts stay after the transcript.
    private static func datedPrompts(_ snapshot: GlobalChatSnapshot) -> [WaitingPrompt] {
        snapshot.workspaces.flatMap { workspace in
            workspace.surfaces.compactMap { surface in
                guard let prompt = surface.prompt, let date = prompt.date else { return nil }
                return WaitingPrompt(prompt: prompt, workspace: workspace, surface: surface, date: date)
            }
        }
    }

    /// Cards from the Mac, or, from a Mac that predates them, its open follow-up and task.
    private static func cards(_ snapshot: GlobalChatSnapshot) -> [GlobalChatCard] {
        if let cards = snapshot.cards {
            return cards.filter { if case .unsupported = $0.content { false } else { true } }
        }
        var legacy: [GlobalChatCard] = []
        if let action = snapshot.pendingAction { legacy.append(GlobalChatCard(id: action.id, date: .distantFuture, content: .followUp(action))) }
        if let task = snapshot.pendingTask { legacy.append(GlobalChatCard(id: task.id, date: .distantFuture, content: .task(task))) }
        return legacy
    }

    /// Messages, cards and waiting prompts in the order they arrived, so a settled card scrolls up with
    /// its conversation and a message sent after a card appears below it.
    private static func timeline(_ messages: [GlobalChatMessage], cards: [GlobalChatCard], prompts: [WaitingPrompt]) -> [TimelineItem] {
        var remaining = (cards.map(TimelineItem.card) + prompts.map(TimelineItem.prompt)).sorted { $0.date < $1.date }[...]
        var items: [TimelineItem] = []
        for message in messages {
            while let item = remaining.first, item.date < message.date {
                items.append(item)
                remaining = remaining.dropFirst()
            }
            items.append(.message(message))
        }
        return items + remaining
    }

    private func transcript(_ snapshot: GlobalChatSnapshot) -> some View {
        let earlierIDs = Set(history.messages.map(\.id))
        var messages = history.messages + snapshot.messages.filter { !earlierIDs.contains($0.id) }
        if let outgoing, !messages.contains(where: { $0.id == outgoing.id }) {
            messages.append(GlobalChatMessage(id: outgoing.id, role: .user, text: outgoing.text, date: .now, workspaceID: outgoing.workspaceID))
        }
        let cards = Self.cards(snapshot)
        let timeline = Self.timeline(messages, cards: cards, prompts: Self.datedPrompts(snapshot))
        let anchor = Self.anchorCard(cards, messages: messages)
        let pendingCards = cards.filter { $0.state.isPending }.map(\.id)
        return ScrollViewReader { scroll in
            ScrollView {
                // Not lazy: a lazy stack guesses the height of rows it has not built, and correcting that
                // guess mid-scroll is what made the history jump when a message arrived.
                // SHORTCUT: every loaded row is built. ceiling: a few hundred messages after several Load Earlier taps.
                // upgrade: return to LazyVStack with the visible message ID and offset pinned if scrolling long histories stutters.
                VStack(alignment: .leading, spacing: 3) {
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
                    ForEach(Array(timeline.enumerated()), id: \.element.key) { index, item in
                        switch item {
                        case let .message(message):
                            let startsRun = index == 0 || Self.breaksRun(timeline[index - 1], item)
                            let endsRun = index == timeline.count - 1 ? !trailsUltra(snapshot) : Self.breaksRun(item, timeline[index + 1])
                            if index == 0 || message.date.timeIntervalSince(timeline[index - 1].date) > Self.timestampGap {
                                timestamp(message.date)
                            }
                            messageRow(message, snapshot: snapshot, endsRun: endsRun)
                                .padding(.top, startsRun ? 8 : 0)
                                .id(item.key)
                                .transition(arrival(outgoing: message.role == .user))
                        case let .card(card):
                            cardView(card, snapshot: snapshot)
                                .padding(.top, 8)
                                .id(item.key)
                                .transition(arrival(outgoing: false))
                        case let .prompt(waiting):
                            promptCard(waiting.prompt, workspace: waiting.workspace, surface: waiting.surface, snapshot: snapshot)
                                .padding(.top, 8)
                                .id(item.key)
                                .transition(arrival(outgoing: false))
                        }
                    }
                    Group {
                        ForEach(snapshot.usageLimits ?? []) { action in
                            if let limit = action.usageLimit { usageLimit(action, limit: limit, snapshot: snapshot) }
                        }
                        catchUp(snapshot)
                        pendingQuestions(snapshot)
                        if snapshot.busy { typingIndicator(snapshot) }
                    }
                    .padding(.top, 8)
                    .transition(arrival(outgoing: false))
                    if let issue = issue?.issue ?? snapshot.issue {
                        fromUltra(snapshot, attention: true) {
                            Text(issue.globalLabel)
                        } replies: {
                            if issue == .signInRequired, let signIn {
                                Button(String(localized: "global.signIn", defaultValue: "Sign In")) { signIn(snapshot.provider) }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(.top, 8)
                    }
                    Color.clear.frame(height: 1).id("bottom").accessibilityHidden(true)
                }
                .frame(maxWidth: 720)
                .padding()
                .frame(maxWidth: .infinity)
            }
            // Messages-style: the newest message sits just above the composer and older ones
            // move up; a short conversation hugs the bottom instead of the top.
            .defaultScrollAnchor(.bottom)
            .modifier(BottomPinned(atBottom: $atBottom))
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .onAppear { scrollToLatest(anchor, scroll) }
            .onChange(of: messages.last?.id) { _, _ in
                followLatest(anchor, scroll)
            }
            .onChange(of: snapshot.busy) { _, _ in
                followLatest(anchor, scroll)
            }
            .onChange(of: pendingCards) { _, _ in
                withAnimation(bubbleSpring) { scrollToLatest(anchor, scroll) }
            }
            .onChange(of: snapshot.usageLimits?.count) { _, _ in
                withAnimation(bubbleSpring) { scrollToLatest(anchor, scroll) }
            }
            .onChange(of: catchUpEvents(snapshot).map(\.id).max()) { _, through in
                if through != nil { withAnimation(bubbleSpring) { scrollToLatest(anchor, scroll) } }
            }
            .onChange(of: jumpTarget) { _, target in
                guard let target else { return }
                withAnimation(bubbleSpring) { scroll.scrollTo(target, anchor: .center) }
                jumpTarget = nil
            }
            .onChange(of: history.messages.first?.id) { _, _ in
                if let newBoundary = history.messages.last?.id { scroll.scrollTo(TimelineKey.message(newBoundary), anchor: .top) }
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

    private static let timestampGap: TimeInterval = 15 * 60

    /// Consecutive messages from the same side group into one run, like Messages: only the
    /// last bubble of a run gets a tail and Ultra's avatar.
    /// A card stands on its own, so it ends the run before it and starts a new one after it.
    private static func breaksRun(_ earlier: TimelineItem, _ later: TimelineItem) -> Bool {
        guard case let .message(earlier) = earlier, case let .message(later) = later else { return true }
        let side = { (message: GlobalChatMessage) in message.role == .user ? 0 : message.role == .assistant ? 1 : 2 }
        return side(earlier) != side(later) || side(later) == 2 || later.date.timeIntervalSince(earlier.date) > timestampGap
    }

    /// Whether one of Ultra's live messages (a question, catch-up, typing dots) follows the transcript.
    private func trailsUltra(_ snapshot: GlobalChatSnapshot) -> Bool {
        snapshot.usageLimits?.isEmpty == false || snapshot.busy || issue != nil || snapshot.issue != nil
            || snapshot.workspaces.contains { $0.surfaces.contains { $0.prompt != nil && $0.prompt?.date == nil } }
            || !catchUpEvents(snapshot).isEmpty
    }

    private func timestamp(_ date: Date) -> some View {
        Text(date, format: .dateTime.weekday(.abbreviated).hour().minute())
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, 8)
    }

    /// A message from Ultra: its avatar beside a grey bubble, with reply options as capsule
    /// buttons under the bubble. Status updates and questions all arrive through this, so
    /// the transcript reads as one conversation instead of a dashboard.
    private func fromUltra<Content: View, Replies: View>(
        _ snapshot: GlobalChatSnapshot,
        attention: Bool = false,
        endsRun: Bool = true,
        @ViewBuilder content: () -> Content,
        @ViewBuilder replies: () -> Replies
    ) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            if Self.showsAvatars {
                if endsRun {
                    GlobalChatAvatar(emoji: identity(snapshot).emoji, size: 28)
                } else {
                    Color.clear.frame(width: 28, height: 1).accessibilityHidden(true)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 8, content: content)
                    #if os(macOS)
                    .textSelection(.enabled)
                    #endif
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.fill.tertiary, in: MessageBubble(fromOwner: false, tail: endsRun))
                    .overlay {
                        if attention { MessageBubble(fromOwner: false, tail: endsRun).stroke(Color.orange.opacity(0.5), lineWidth: 1) }
                    }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { replies() }
                    VStack(alignment: .leading, spacing: 6) { replies() }
                }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(requestState.isMutating)
            }
            Spacer(minLength: 40)
        }
    }

    private func codeBlock(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(globalChatMonoStyle, design: .monospaced))
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func typingIndicator(_ snapshot: GlobalChatSnapshot) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            if Self.showsAvatars { GlobalChatAvatar(emoji: identity(snapshot).emoji, size: 28, isActive: true) }
            TypingDots()
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(.fill.tertiary, in: MessageBubble(fromOwner: false, tail: true))
            Spacer()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "global.thinking.named", defaultValue: "\(identity(snapshot).name) is thinking…"))
    }

    /// A card keeps what it offered after it settles; only its buttons give way to the outcome.
    @ViewBuilder
    private func cardView(_ card: GlobalChatCard, snapshot: GlobalChatSnapshot) -> some View {
        switch card.content {
        case let .followUp(action): followUpCard(action, state: card.state, snapshot: snapshot)
        case let .task(task): taskCard(task, state: card.state, snapshot: snapshot)
        case let .ship(ship): shipCard(ship, id: card.id, state: card.state, snapshot: snapshot)
        case let .ask(ask): askCard(ask, id: card.id, state: card.state, snapshot: snapshot)
        case .unsupported: EmptyView()
        }
    }

    private func followUpCard(_ action: GlobalChatAction, state: GlobalChatCardState, snapshot: GlobalChatSnapshot) -> some View {
        fromUltra(snapshot) {
            Text(String(localized: "global.action.ask", defaultValue: "I can type this into \(action.surfaceTitle) in \(action.workspaceTitle). Should I send it?"))
            codeBlock(action.text)
        } replies: {
            if state.isPending {
                Button(String(localized: "global.action.send", defaultValue: "Send It")) {
                    Task { await mutate(.deliver(actionID: action.id)) }
                }
                .buttonStyle(.borderedProminent)
                Button(String(localized: "global.action.skip", defaultValue: "Don’t Send")) {
                    Task { await mutate(.dismiss(actionID: action.id)) }
                }
                terminalReply(workspaceID: action.workspaceID, surfaceID: action.surfaceID)
            } else {
                outcome(Self.followUpOutcome(state))
            }
        }
    }

    /// An agent stopped at its usage limit: offer to resume it a minute after the reset, or,
    /// once scheduled, to cancel. Without a known reset time only Dismiss is offered.
    private func usageLimit(_ action: GlobalChatAction, limit: GlobalChatUsageLimit, snapshot: GlobalChatSnapshot) -> some View {
        let resetsAt = limit.resetsAt
        let resumeAt = limit.resumeAt
        return fromUltra(snapshot, attention: resumeAt == nil) {
            if let resumeAt {
                Text(String(localized: "global.limit.scheduled", defaultValue: "I’ll tell \(action.surfaceTitle) in \(action.workspaceTitle) to continue at \(Self.limitTime(resumeAt))."))
            } else if let resetsAt {
                Text(String(localized: "global.limit.hit", defaultValue: "\(limit.provider.title) hit its usage limit in \(action.surfaceTitle) in \(action.workspaceTitle). It resets at \(Self.limitTime(resetsAt))."))
            } else {
                Text(String(localized: "global.limit.hit.unknown", defaultValue: "\(limit.provider.title) hit its usage limit in \(action.surfaceTitle) in \(action.workspaceTitle). I couldn’t tell when it resets."))
            }
            // The agent's own words, so the owner can judge the notice; never rendered as markup.
            Text(verbatim: limit.notice)
                .font(.system(globalChatMonoStyle, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
        } replies: {
            if resumeAt == nil, let resetsAt {
                Button(String(localized: "global.limit.resume", defaultValue: "Resume at \(Self.limitTime(max(resetsAt.addingTimeInterval(60), .now)))")) {
                    Task { await mutate(.deliver(actionID: action.id)) }
                }
                .buttonStyle(.borderedProminent)
            }
            Button(resumeAt == nil
                ? String(localized: "global.limit.dismiss", defaultValue: "Dismiss")
                : String(localized: "global.limit.cancel", defaultValue: "Don’t Resume")) {
                Task { await mutate(.dismiss(actionID: action.id)) }
            }
            terminalReply(workspaceID: action.workspaceID, surfaceID: action.surfaceID)
        }
    }

    private static func limitTime(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }

    /// Ultra's proposed task, shown exactly as the Mac stored it. Nothing runs until the owner taps Start.
    private func taskCard(_ task: GlobalChatTaskProposal, state: GlobalChatCardState, snapshot: GlobalChatSnapshot) -> some View {
        let name = task.repositoryName
        return fromUltra(snapshot) {
            switch task.source {
            case .granted:
                Text(String(localized: "global.task.ask", defaultValue: "I can start this task in \(name) on a new worktree. Should I start it?"))
            case let .grantedCheckout(_, path):
                Text(String(localized: "global.task.ask", defaultValue: "I can start this task in \(name) on a new worktree. Should I start it?"))
                Text(verbatim: path)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            case let .checkout(path):
                Text(String(localized: "global.task.ask.checkout", defaultValue: "I can start this task in \(name) on a new worktree. Starting also adds it to Task Access, where it stays after the task ends. Should I start it?"))
                Text(verbatim: path)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            case let .clone(_, destination, isFork, visibility):
                Text(String(localized: "global.task.ask.clone", defaultValue: "\(name) isn’t on this Mac yet. Starting clones it into the folder below, adds it to Task Access, where it stays after the task ends, and starts this task on a new worktree. Should I start it?"))
                Text(verbatim: destination)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text(Self.describe(visibility, isFork: isFork))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .unsupported:
                Text(String(localized: "global.task.ask.unsupported", defaultValue: "Update Programa on this device to see where this task would run and to start it."))
            }
            Text(verbatim: task.title).font(.headline)
            codeBlock(task.prompt)
        } replies: {
            if state.isPending {
                if let label = startLabel(task) {
                    Button(label) {
                        // A granted task starts the way older Macs expect; any other source is echoed so the Mac
                        // starts only what this card showed.
                        let request: GlobalChatRequest = if case .granted = task.source {
                            .deliver(actionID: task.id)
                        } else {
                            .startTask(actionID: task.id, source: task.source)
                        }
                        Task { await mutate(request) }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel(startLabel(task, spoken: true) ?? label)
                }
                Button(String(localized: "global.task.cancel", defaultValue: "Cancel")) {
                    Task { await mutate(.dismiss(actionID: task.id)) }
                }
                .accessibilityLabel(String(localized: "global.task.cancel.label", defaultValue: "Cancel \(task.title)"))
            } else {
                outcome(Self.taskOutcome(state))
            }
        }
    }

    /// A workspace's pull request passed its checks. Ship types a fixed merge request into its agent.
    private func shipCard(_ ship: GlobalChatShip, id: UUID, state: GlobalChatCardState, snapshot: GlobalChatSnapshot) -> some View {
        fromUltra(snapshot) {
            Text(String(localized: "global.ship.ask", defaultValue: "\(ship.label) #\(ship.number) in \(ship.workspaceTitle) passed its checks. Should I tell its agent to merge it?"))
        } replies: {
            if state.isPending {
                Button(String(localized: "global.ship.ship", defaultValue: "Ship")) {
                    Task { await mutate(.deliver(actionID: id)) }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(String(localized: "global.ship.ship.label", defaultValue: "Ship \(ship.label) #\(ship.number)"))
                Button(String(localized: "global.ship.hold", defaultValue: "Hold")) {
                    Task { await mutate(.dismiss(actionID: id)) }
                }
                .accessibilityLabel(String(localized: "global.ship.hold.label", defaultValue: "Hold \(ship.label) #\(ship.number)"))
                terminalReply(workspaceID: ship.workspaceID, surfaceID: ship.surfaceID)
            } else {
                outcome(Self.shipOutcome(state))
            }
        }
    }

    /// A decision an agent asked through `programa ask`, shown as the agent's message, not Ultra's:
    /// its mark beside the card and its question verbatim in a code block. The chosen option is
    /// typed into its terminal.
    private func askCard(_ ask: GlobalChatAsk, id: UUID, state: GlobalChatCardState, snapshot: GlobalChatSnapshot) -> some View {
        let agent = ask.provider?.title ?? ask.surfaceTitle
        return HStack(alignment: .top, spacing: 8) {
            agentMark(ask.provider)
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "global.ask.question", defaultValue: "\(agent) in \(ask.workspaceTitle) asked:"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                codeBlock(ask.question)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { askReplies(ask, id: id, state: state) }
                    VStack(alignment: .leading, spacing: 6) { askReplies(ask, id: id, state: state) }
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(requestState.isMutating)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(state.isPending ? Color.orange.opacity(0.5) : Color.primary.opacity(0.12))
            }
            Spacer(minLength: 40)
        }
    }

    @ViewBuilder
    private func askReplies(_ ask: GlobalChatAsk, id: UUID, state: GlobalChatCardState) -> some View {
        if state.isPending {
            ForEach(Array(ask.options.enumerated()), id: \.offset) { index, option in
                Button(option) {
                    Task { await mutate(.choose(cardID: id, option: index)) }
                }
            }
            Button(String(localized: "global.agentAsk.dismiss", defaultValue: "Dismiss")) {
                Task { await mutate(.dismiss(actionID: id)) }
            }
            terminalReply(workspaceID: ask.workspaceID, surfaceID: ask.surfaceID)
        } else {
            outcome(Self.askOutcome(state))
        }
    }

    /// The asking agent's logo, or a terminal symbol for an agent Programa has no logo for.
    private func agentMark(_ provider: GlobalChatProvider?) -> some View {
        Group {
            switch provider {
            case .codex: Image("AgentIconCodex").resizable().scaledToFit()
            case .claude: Image("AgentIconClaudeCode").resizable().scaledToFit()
            case nil: Image(systemName: "terminal").resizable().scaledToFit().padding(5).foregroundStyle(.secondary)
            }
        }
        .frame(width: 28, height: 28)
        .accessibilityLabel(provider?.title ?? String(localized: "global.ask.agent", defaultValue: "An agent"))
    }

    private func outcome(_ outcome: (text: String, symbol: String)) -> some View {
        Label(outcome.text, systemImage: outcome.symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func followUpOutcome(_ state: GlobalChatCardState) -> (text: String, symbol: String) {
        switch state {
        case .answered: (String(localized: "global.card.sent", defaultValue: "Sent."), "paperplane")
        case .dismissed: (String(localized: "global.card.notSent", defaultValue: "Not sent."), "xmark")
        case let .failed(reason): failedOutcome(reason)
        default: settledOutcome(state)
        }
    }

    private static func taskOutcome(_ state: GlobalChatCardState) -> (text: String, symbol: String) {
        switch state {
        case .answered: (String(localized: "global.card.started", defaultValue: "Started."), "play")
        case .dismissed: (String(localized: "global.card.cancelled", defaultValue: "Cancelled."), "xmark")
        default: settledOutcome(state)
        }
    }

    private static func shipOutcome(_ state: GlobalChatCardState) -> (text: String, symbol: String) {
        switch state {
        case .answered: (String(localized: "global.card.mergeRequested", defaultValue: "Asked its agent to merge. Waiting for the merge."), "arrow.triangle.merge")
        case .shipped: (String(localized: "global.card.shipped", defaultValue: "Merged."), "checkmark.seal")
        case .closed: (String(localized: "global.card.prClosed", defaultValue: "Closed without merging."), "xmark.circle")
        case .superseded: (String(localized: "global.card.prChanged", defaultValue: "This pull request is no longer ready to ship."), "clock.arrow.circlepath")
        case .dismissed: (String(localized: "global.card.held", defaultValue: "Held."), "pause")
        default: settledOutcome(state)
        }
    }

    private static func askOutcome(_ state: GlobalChatCardState) -> (text: String, symbol: String) {
        switch state {
        case let .answered(choice): (String(localized: "global.card.answered", defaultValue: "You answered “\(choice)”."), "checkmark")
        case .replaced: (String(localized: "global.card.replaced", defaultValue: "The agent asked again below."), "arrow.down")
        case .closed: (String(localized: "global.card.askClosed", defaultValue: "The agent closed this question."), "xmark.circle")
        case .superseded: (String(localized: "global.card.askSuperseded", defaultValue: "This question no longer applies: the agent moved on or its terminal closed."), "clock.arrow.circlepath")
        case .dismissed: (String(localized: "global.card.dismissed", defaultValue: "Dismissed."), "xmark")
        case let .failed(reason): failedOutcome(reason)
        default: settledOutcome(state)
        }
    }

    private static func failedOutcome(_ reason: GlobalChatCardFailure) -> (text: String, symbol: String) {
        let text = switch reason {
        case .terminalClosed: String(localized: "global.card.failed.terminalClosed", defaultValue: "Not sent: the terminal closed.")
        case .agentChanged: String(localized: "global.card.failed.agentChanged", defaultValue: "Not sent: a different agent runs in that terminal now.")
        case .notWaiting: String(localized: "global.card.failed.notWaiting", defaultValue: "Not sent: the agent wasn’t waiting at its prompt.")
        case .pullRequestChanged: String(localized: "global.card.failed.pullRequestChanged", defaultValue: "Not sent: GitHub shows the pull request changed since its checks passed.")
        case .checksNotPassing: String(localized: "global.card.failed.checksNotPassing", defaultValue: "Not sent: GitHub shows a check pending or failing.")
        case .unverified: String(localized: "global.card.failed.unverified", defaultValue: "Not sent: Programa couldn’t confirm the pull request with GitHub.")
        }
        return (text, "exclamationmark.triangle")
    }

    /// Outcomes a card kind has no wording of its own for.
    private static func settledOutcome(_ state: GlobalChatCardState) -> (text: String, symbol: String) {
        switch state {
        case let .failed(reason): failedOutcome(reason)
        case .shipped: (String(localized: "global.card.shipped", defaultValue: "Merged."), "checkmark.seal")
        case .dismissed: (String(localized: "global.card.dismissed", defaultValue: "Dismissed."), "xmark")
        case .pending, .answered, .replaced, .superseded, .closed:
            (String(localized: "global.card.superseded", defaultValue: "No longer current."), "clock.arrow.circlepath")
        }
    }

    private static func describe(_ visibility: GlobalChatTaskProposal.Visibility, isFork: Bool) -> String {
        let kind = switch visibility {
        case .public: String(localized: "global.task.repo.public", defaultValue: "Public GitHub repository.")
        case .private: String(localized: "global.task.repo.private", defaultValue: "Private GitHub repository.")
        case .internal: String(localized: "global.task.repo.internal", defaultValue: "Internal GitHub repository.")
        }
        let fork = isFork
            ? String(localized: "global.task.repo.fork", defaultValue: "It is a fork of another repository.")
            : String(localized: "global.task.repo.notFork", defaultValue: "It is not a fork.")
        return "\(kind) \(fork)"
    }

    /// The spoken label names the task only for a granted repository; elsewhere it keeps what Start will do.
    private func startLabel(_ task: GlobalChatTaskProposal, spoken: Bool = false) -> String? {
        let name = task.repositoryName
        return switch task.source {
        case .granted where spoken, .grantedCheckout where spoken:
            String(localized: "global.task.start.label", defaultValue: "Start \(task.title)")
        case .granted, .grantedCheckout: String(localized: "global.task.start", defaultValue: "Start")
        case .checkout: String(localized: "global.task.start.checkout", defaultValue: "Start in \(name)")
        case .clone: String(localized: "global.task.start.clone", defaultValue: "Clone \(name) and start")
        case .unsupported: nil
        }
    }

    @ViewBuilder
    private func terminalReply(workspaceID: UUID, surfaceID: UUID?, prompt: GlobalChatPrompt? = nil) -> some View {
        if let surfaceID {
            Button(String(localized: "global.reply.show", defaultValue: "Show Me")) {
                sheet = .terminal(.init(workspaceID: workspaceID, id: surfaceID, prompt: prompt))
            }
        }
        if let openWorkspace {
            Button(String(localized: "global.ask.open", defaultValue: "Open Workspace")) { openWorkspace(workspaceID) }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: GlobalChatMessage, snapshot: GlobalChatSnapshot, endsRun: Bool) -> some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 56)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(verbatim: message.text)
                        #if os(macOS)
                        .textSelection(.enabled)
                        #endif
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.accentColor, in: MessageBubble(fromOwner: true, tail: endsRun))
                        .contextMenu { messageMenu(message, snapshot: snapshot) }
                    if message.routedBy != nil {
                        routingProvenanceTag(message, snapshot: snapshot)
                    }
                    #if os(macOS)
                    if endsRun { messageWorkspace(message, snapshot: snapshot) }
                    #endif
                }
            }
        case .activity:
            Label {
                Text(verbatim: message.text).textSelection(.enabled)
            } icon: {
                Image(systemName: "terminal")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 32)
        case .assistant:
            #if os(iOS)
            fromUltra(snapshot, endsRun: endsRun) {
                Text(verbatim: message.text)
            } replies: {
                routingProvenanceTag(message, snapshot: snapshot)
            }
            .contextMenu { messageMenu(message, snapshot: snapshot) }
            #else
            fromUltra(snapshot, endsRun: endsRun) {
                Text(verbatim: message.text)
            } replies: {
                routingProvenanceTag(message, snapshot: snapshot)
                if let id = message.workspaceID, snapshot.workspaces.contains(where: { $0.id == id }) {
                    terminalReply(workspaceID: id, surfaceID: message.surfaceID)
                }
            }
            .contextMenu { messageMenu(message, snapshot: snapshot) }
            #endif
        }
    }

    @ViewBuilder
    private func routingProvenanceTag(_ message: GlobalChatMessage, snapshot: GlobalChatSnapshot) -> some View {
        if let routedBy = message.routedBy {
            let workspaceTitle = message.workspaceID.flatMap { id in
                snapshot.workspaces.first(where: { $0.id == id })?.title
            }
            let fromTitle = message.reroutedFromWorkspaceID.flatMap { id in
                snapshot.workspaces.first(where: { $0.id == id })?.title
            }
            let tag = Self.routingLabel(routedBy, workspaceTitle: workspaceTitle, fromTitle: fromTitle)
            Label(tag.text, systemImage: tag.symbol)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .lineLimit(1)
        }
    }

    private static func routingLabel(
        _ source: GlobalChatMessage.RoutingSource,
        workspaceTitle: String?,
        fromTitle: String?
    ) -> (text: String, symbol: String) {
        switch source {
        case .mention:
            if let workspaceTitle {
                return ("@\(workspaceTitle)", "at")
            }
            return (String(localized: "global.routing.badge.mention", defaultValue: "Mentioned"), "at")
        case .reroute:
            if let fromTitle, let workspaceTitle {
                return (
                    String(localized: "global.routing.badge.reroutedFromTo", defaultValue: "Rerouted \(fromTitle) → \(workspaceTitle)"),
                    "arrow.triangle.branch"
                )
            }
            if let workspaceTitle {
                return (
                    String(localized: "global.routing.badge.reroutedTo", defaultValue: "Rerouted to \(workspaceTitle)"),
                    "arrow.triangle.branch"
                )
            }
            return (String(localized: "global.routing.badge.rerouted", defaultValue: "Rerouted"), "arrow.triangle.branch")
        case .classifier:
            if let workspaceTitle {
                return (
                    String(localized: "global.routing.badge.routedTo", defaultValue: "Routed to \(workspaceTitle)"),
                    "arrow.turn.down.right"
                )
            }
            return (String(localized: "global.routing.badge.classified", defaultValue: "Auto-routed"), "arrow.turn.down.right")
        case .llm:
            if let workspaceTitle {
                return (
                    String(localized: "global.routing.badge.routedTo", defaultValue: "Routed to \(workspaceTitle)"),
                    "sparkles"
                )
            }
            return (String(localized: "global.routing.badge.llm", defaultValue: "Routed"), "sparkles")
        }
    }

    /// Context menu actions on a bubble: copy it, open the terminal it is about, or start a quick `/reroute`.
    @ViewBuilder
    private func messageMenu(_ message: GlobalChatMessage, snapshot: GlobalChatSnapshot) -> some View {
        #if os(iOS)
        Button {
            UIPasteboard.general.string = message.text
        } label: {
            Label(String(localized: "global.copy", defaultValue: "Copy"), systemImage: "doc.on.doc")
        }
        #endif
        if let id = message.workspaceID, let surfaceID = message.surfaceID,
           let workspace = snapshot.workspaces.first(where: { $0.id == id }) {
            Button {
                sheet = .terminal(.init(workspaceID: id, id: surfaceID))
            } label: {
                Label(String(localized: "global.showTerminal", defaultValue: "Show Terminal in \(workspace.title)"), systemImage: "terminal")
            }
        }
        if !snapshot.workspaces.isEmpty,
           message.role == .user,
           snapshot.messages.last(where: { $0.role == .user })?.id == message.id {
            Button {
                startReroute()
            } label: {
                Label(String(localized: "global.reroute", defaultValue: "Reroute…"), systemImage: "arrow.triangle.branch")
            }
        }
    }

    private func startReroute() {
        workspaceID = nil
        draft = "/reroute @"
        showingWorkspacePicker = true
        composerFocused = true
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
        let unseen = catchUpEvents(snapshot)
        if !unseen.isEmpty {
            fromUltra(snapshot) {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(localized: "global.away.opening", defaultValue: "While you were away:"))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    Button {
                        Task { await mutate(Self.receipt(for: unseen.map(\.id), in: snapshot)) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle().inset(by: -14))
                    }
                    .buttonStyle(.plain)
                    .disabled(requestState.isMutating)
                    .accessibilityLabel(String(localized: "global.caughtUp.dismiss", defaultValue: "Dismiss"))
                }
                Text(awaySummary(unseen, snapshot: snapshot))
                    .lineSpacing(3)
                    .environment(\.openURL, OpenURLAction { url in
                        guard url.scheme == Self.workspaceLinkScheme,
                              let target = unseen.last(where: { $0.workspaceID.uuidString == url.host() }) else { return .systemAction }
                        if let openWorkspace { openWorkspace(target.workspaceID) }
                        else { sheet = .terminal(.init(workspaceID: target.workspaceID, id: target.surfaceID)) }
                        return .handled
                    })
            } replies: {
                EmptyView()
            }
        }
    }

    /// The events the catch-up card summarizes. Only a returning owner gets the card: events that arrive while the
    /// chat is open are marked seen as they come in (see `refresh`), so the card never trails a live conversation.
    private func catchUpEvents(_ snapshot: GlobalChatSnapshot) -> [GlobalChatEvent] {
        guard let card = activityContext.card else { return [] }
        return unseen(snapshot, through: card)
    }

    private func unseen(_ snapshot: GlobalChatSnapshot, through: Int64) -> [GlobalChatEvent] {
        snapshot.events.filter { $0.id <= through && !Self.isSeen($0, in: snapshot) }
    }

    private static func isSeen(_ event: GlobalChatEvent, in snapshot: GlobalChatSnapshot) -> Bool {
        event.id <= snapshot.seenThrough || snapshot.seenIDs?.contains(event.id) == true
    }

    /// Marks `ids` seen. `through` also advances over the oldest events in the snapshot that are seen or in `ids`, so a
    /// host that only keeps the cursor records what it can; events older than the snapshot can no longer be shown.
    private static func receipt(for ids: [Int64], in snapshot: GlobalChatSnapshot) -> GlobalChatRequest {
        let acked = Set(ids)
        var through = snapshot.seenThrough
        for event in snapshot.events.sorted(by: { $0.id < $1.id }) {
            guard acked.contains(event.id) || isSeen(event, in: snapshot) else { break }
            through = max(through, event.id)
        }
        return .markSeen(through: through, ids: ids)
    }

    /// A read receipt stays off the user-action lock, so it never blocks or drops a send. Its snapshot is applied only
    /// if no user action started or finished meanwhile; a failed receipt stays silent and the next poll retries it.
    private func acknowledge(_ ids: [Int64], in snapshot: GlobalChatSnapshot) async {
        let receipt = Self.receipt(for: ids, in: snapshot)
        // A host without `seenIDs` drops the ids, so a receipt that cannot move its cursor would only repeat every poll.
        if snapshot.seenIDs == nil, case .markSeen(snapshot.seenThrough, _) = receipt { return }
        let revision: UUID? = if case let .ready(id) = requestState { id } else { nil }
        let response = await request(receipt)
        guard case .snapshot = response, let revision, !Task.isCancelled, case .ready(revision) = requestState else { return }
        accept(response, from: .poll)
    }

    private static let workspaceLinkScheme = "programa-workspace"
    private static let awaySummaryLimit = 6

    /// One sentence per workspace, busiest and blocked first, so a night of events reads as a paragraph.
    private func awaySummary(_ events: [GlobalChatEvent], snapshot: GlobalChatSnapshot) -> AttributedString {
        struct Tally { var title = ""; var finished = 0; var failed = 0; var answered = 0; var waiting = false; var working = false; var lastID: Int64 = 0 }
        var tallies: [UUID: Tally] = [:]
        for event in events.sorted(by: { $0.id < $1.id }) {
            var tally = tallies[event.workspaceID] ?? Tally()
            tally.title = event.workspaceTitle
            tally.lastID = event.id
            switch event.kind {
            case .completed: tally.finished += 1
            case .failed: tally.failed += 1
            case .needsInput:
                if isResolved(event, snapshot: snapshot) { tally.answered += 1 } else { tally.waiting = true }
            case .working, .idle: break
            }
            tally.working = event.kind == .working
            tallies[event.workspaceID] = tally
        }
        let ranked = tallies.sorted { lhs, rhs in
            let l = (lhs.value.waiting, lhs.value.failed > 0, lhs.value.finished + lhs.value.answered, lhs.value.lastID)
            let r = (rhs.value.waiting, rhs.value.failed > 0, rhs.value.finished + rhs.value.answered, rhs.value.lastID)
            if l.0 != r.0 { return l.0 }
            if l.1 != r.1 { return l.1 }
            if l.2 != r.2 { return l.2 > r.2 }
            return l.3 > r.3
        }
        var result = AttributedString()
        for (id, tally) in ranked.prefix(Self.awaySummaryLimit) {
            var clauses: [String] = []
            if tally.finished == 1 { clauses.append(String(localized: "global.away.finishedOne", defaultValue: "finished a run")) }
            if tally.finished > 1 { clauses.append(String(localized: "global.away.finished", defaultValue: "finished \(tally.finished) runs")) }
            if tally.failed == 1 { clauses.append(String(localized: "global.away.failedOne", defaultValue: "hit a failure")) }
            if tally.failed > 1 { clauses.append(String(localized: "global.away.failed", defaultValue: "hit \(tally.failed) failures")) }
            if tally.answered == 1 { clauses.append(String(localized: "global.away.answeredOne", defaultValue: "got past a question")) }
            if tally.answered > 1 { clauses.append(String(localized: "global.away.answered", defaultValue: "got past \(tally.answered) questions")) }
            if tally.waiting { clauses.append(String(localized: "global.away.waiting", defaultValue: "is waiting on you")) }
            else if tally.working { clauses.append(String(localized: "global.away.working", defaultValue: "is working right now")) }
            if clauses.isEmpty { clauses.append(String(localized: "global.away.quiet", defaultValue: "went quiet")) }
            if !result.characters.isEmpty { result += AttributedString(" ") }
            var name = AttributedString(tally.title)
            name.link = URL(string: "\(Self.workspaceLinkScheme)://\(id.uuidString)")
            name.inlinePresentationIntent = .stronglyEmphasized
            result += name
            result += AttributedString(String(localized: "global.away.sentence", defaultValue: " \(clauses.formatted(.list(type: .and)))."))
        }
        let hidden = ranked.count - Self.awaySummaryLimit
        if hidden == 1 { result += AttributedString(String(localized: "global.away.moreOne", defaultValue: " One more workspace had smaller updates.")) }
        if hidden > 1 { result += AttributedString(String(localized: "global.away.more", defaultValue: " \(hidden) more workspaces had smaller updates.")) }
        return result
    }

    private func isResolved(_ event: GlobalChatEvent, snapshot: GlobalChatSnapshot) -> Bool {
        event.kind == .needsInput
            && snapshot.workspaces.first(where: { $0.id == event.workspaceID })?.surfaces.first(where: { $0.id == event.surfaceID })?.prompt == nil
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
            ForEach(workspace.surfaces.filter { $0.prompt != nil && $0.prompt?.date == nil }) { surface in
                if let prompt = surface.prompt {
                    promptCard(prompt, workspace: workspace, surface: surface, snapshot: snapshot)
                        .id(TimelineKey.prompt(prompt.id))
                }
            }
        }
    }

    private func promptCard(_ prompt: GlobalChatPrompt, workspace: GlobalChatWorkspace, surface: GlobalChatSurface, snapshot: GlobalChatSnapshot) -> some View {
        let agent = surface.provider?.title ?? String(localized: "global.ask.agent", defaultValue: "An agent")
        let place = workspace.title
        let request = Self.permissionRequest(prompt.text)
        let sentence: String
        var detail: String?
        // The structured request shows what the hook reported; its command stands in for the text's only when both read alike.
        let reported = prompt.kind == .permission ? prompt.request : nil
        let reportedCommand = reported?.command == prompt.command ? reported?.command : nil
        // The Mac lets Allow through from a card only for a command the card shows whole.
        let canAllow = prompt.reportsWholeCommand
        switch (prompt.kind, request) {
        case let (.permission, .run(command)) where !canAllow:
            sentence = String(localized: "global.ask.runLongPreview", defaultValue: "\(agent) in \(place) wants to run a command this card can’t show exactly. Tap Show Me to read it in the terminal and answer there, or deny it here.")
            detail = command
        case let (.permission, .run(command)):
            sentence = String(localized: "global.ask.run", defaultValue: "\(agent) in \(place) wants to run this command. Allow it?")
            detail = command
        case let (.permission, .use(tool)):
            sentence = String(localized: "global.ask.usePhone", defaultValue: "\(agent) in \(place) wants permission to use \(reported?.tool ?? tool). Tap Show Me to see the terminal and answer, or deny it here.")
            detail = reported.flatMap(Self.requestDetail)
        case (.permission, nil) where reported != nil:
            sentence = String(localized: "global.ask.usePhone", defaultValue: "\(agent) in \(place) wants permission to use \(reported?.tool ?? ""). Tap Show Me to see the terminal and answer, or deny it here.")
            detail = reported.flatMap { Self.requestDetail($0) ?? reportedCommand }
        case (.permission, nil):
            sentence = String(localized: "global.ask.approvePhone", defaultValue: "\(agent) in \(place) is waiting for your approval. Tap Show Me to see what it wants, then answer from the terminal view or deny it here.")
        case (.question, _):
            let generic = Self.isGenericPrompt(prompt.text)
            sentence = switch (generic, snapshot.supportsPick == true) {
            case (true, true): String(localized: "global.ask.waitingPick", defaultValue: "\(agent) in \(place) is waiting for your answer. Tap Show Me to see its options and pick one.")
            case (true, false): String(localized: "global.ask.waiting", defaultValue: "\(agent) in \(place) is waiting for your answer. Open the terminal to reply.")
            case (false, _): String(localized: "global.ask.question", defaultValue: "\(agent) in \(place) asked:")
            }
            detail = generic ? nil : prompt.text
        }
        return fromUltra(snapshot, attention: true) {
            Text(verbatim: sentence)
            if let detail { codeBlock(detail) }
            if let reported, reportedCommand != nil, let extra = Self.requestDetail(reported) { codeBlock(extra) }
        } replies: {
            if prompt.kind == .permission {
                if canAllow {
                    Button(String(localized: "global.ask.allow", defaultValue: "Allow")) {
                        Task { await mutate(.answer(promptID: prompt.id, allow: true)) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button(String(localized: "global.ask.deny", defaultValue: "Deny")) {
                    Task { await mutate(.answer(promptID: prompt.id, allow: false)) }
                }
            }
            terminalReply(workspaceID: workspace.id, surfaceID: surface.id, prompt: prompt)
        }
    }

    /// The path and other arguments of a reported request, one per line; nil when it reports none.
    private static func requestDetail(_ request: ApprovalRequest) -> String? {
        let lines = [request.path].compactMap { $0 } + (request.arguments ?? []).map { "\($0.name): \($0.value)" }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private enum PermissionRequest { case run(String), use(String) }

    /// Reads the text `programa` hooks write for a PermissionRequest ("Permission to run: …",
    /// "Permission to use …"); anything else is the generic notification.
    private static func permissionRequest(_ text: String) -> PermissionRequest? {
        if text.hasPrefix("Permission to run: ") { return .run(String(text.dropFirst("Permission to run: ".count))) }
        if text.hasPrefix("Permission to use ") { return .use(String(text.dropFirst("Permission to use ".count))) }
        return nil
    }

    private static func isGenericPrompt(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasSuffix("needs your input") || lower.hasSuffix("needs your attention")
            || lower.hasSuffix("is waiting for your input") || lower == "waiting for input" || lower == "approval needed"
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

    private func needsYou(_ snapshot: GlobalChatSnapshot) -> some View {
        GlobalChatNeedsYou(
            workspaces: snapshot.workspaces,
            digest: snapshot.digest,
            cards: Self.cards(snapshot),
            usageLimits: snapshot.usageLimits ?? [],
            resolvedDecisions: snapshot.resolvedDecisions ?? [],
            onAnswerPrompt: { promptID, allow in
                Task { await mutate(.answer(promptID: promptID, allow: allow)) }
            },
            onPickPrompt: supportsPick ? { promptID, number in
                Task { await mutate(.pick(promptID: promptID, number: number)) }
            } : nil,
            onDeliverCard: { actionID in
                Task { await mutate(.deliver(actionID: actionID)) }
            },
            onDismissCard: { actionID in
                Task { await mutate(.dismiss(actionID: actionID)) }
            },
            onChooseAsk: { cardID, option in
                Task { await mutate(.choose(cardID: cardID, option: option)) }
            },
            onStartTask: { actionID, source in
                let command: GlobalChatRequest = if case .granted = source {
                    .deliver(actionID: actionID)
                } else {
                    .startTask(actionID: actionID, source: source)
                }
                Task { await mutate(command) }
            }
        ) { item in
            // A pending card or waiting prompt jumps to its card in the transcript; a blocked
            // terminal with no prompt to show opens its preview, where the screen says what it wants.
            if let cardID = item.cardID {
                jumpTarget = .card(cardID)
            } else if item.kind == .waiting, let promptID = item.promptID {
                jumpTarget = .prompt(promptID)
            } else if item.kind == .waiting, let surfaceID = item.surfaceID {
                sheet = .terminal(.init(workspaceID: item.workspaceID, id: surfaceID))
            } else if let openWorkspace {
                openWorkspace(item.workspaceID)
            } else if let surfaceID = item.surfaceID {
                sheet = .terminal(.init(workspaceID: item.workspaceID, id: surfaceID))
            }
        }
    }

    private struct ActiveMention {
        let range: Range<String.Index>
        let query: String
    }

    /// Detects an unfinished `@query` or `@"query` token at the end of the draft.
    private static func activeMention(in text: String) -> ActiveMention? {
        guard let atIndex = text.lastIndex(of: "@") else { return nil }
        if atIndex != text.startIndex {
            let before = text[text.index(before: atIndex)]
            guard before.isWhitespace else { return nil }
        }
        let afterAt = text[text.index(after: atIndex)...]
        guard !afterAt.contains(where: \.isNewline) else { return nil }
        if afterAt.hasPrefix("\"") {
            let inner = afterAt.dropFirst()
            guard !inner.contains("\"") else { return nil }
            return ActiveMention(range: atIndex..<text.endIndex, query: String(inner))
        }
        guard !afterAt.contains(where: \.isWhitespace) else { return nil }
        return ActiveMention(range: atIndex..<text.endIndex, query: String(afterAt))
    }

    private static func matchingWorkspaces(for query: String, in workspaces: [GlobalChatWorkspace]) -> [GlobalChatWorkspace] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return workspaces }
        let lower = trimmed.lowercased()
        let filtered = workspaces.filter { workspace in
            workspace.title.localizedCaseInsensitiveContains(trimmed)
                || workspace.surfaces.contains { $0.seatName?.localizedCaseInsensitiveContains(trimmed) == true }
        }
        return filtered.sorted { lhs, rhs in
            let lPrefix = lhs.title.lowercased().hasPrefix(lower)
            let rPrefix = rhs.title.lowercased().hasPrefix(lower)
            if lPrefix != rPrefix { return lPrefix }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    private static func workspaceActivityColor(_ workspace: GlobalChatWorkspace) -> Color {
        if workspace.surfaces.contains(where: { $0.prompt != nil || $0.activity == .blocked }) {
            return .orange
        }
        if workspace.surfaces.contains(where: { $0.activity == .working }) {
            return .blue
        }
        if workspace.readyPullRequest != nil {
            return .green
        }
        return .secondary
    }

    private func insertWorkspaceMention(_ workspace: GlobalChatWorkspace) {
        let token = workspace.title.contains(where: \.isWhitespace)
            ? "@\"\(workspace.title)\" "
            : "@\(workspace.title) "
        if let mention = Self.activeMention(in: draft) {
            draft.replaceSubrange(mention.range, with: token)
        } else if draft.isEmpty || draft.last?.isWhitespace == true {
            draft += token
        } else {
            draft += " " + token
        }
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("/reroute") {
            workspaceID = workspace.id
        } else {
            workspaceID = nil
        }
        showingWorkspacePicker = false
        composerFocused = true
    }

    private func artifactsStrip(_ artifacts: [GlobalChatArtifactSummary]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(artifacts) { artifact in
                    Button {
                        sheet = .artifact(artifact)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.text")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(verbatim: "\(artifact.title) v\(artifact.latestVersion)")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        #if os(iOS)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        #else
                        .background(.fill.tertiary, in: Capsule())
                        #endif
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "global.artifact.open", defaultValue: "View \(artifact.title) version \(artifact.latestVersion) diff"))
                }
            }
            .padding(.horizontal, 4)
        }
        .transition(.opacity)
    }

    @ViewBuilder
    private func artifactDiffSheet(_ artifact: GlobalChatArtifactSummary) -> some View {
        #if os(iOS)
        ArtifactReaderSheet(
            artifact: artifact,
            isVisible: isVisible && scenePhase == .active,
            request: request,
            onClose: { sheet = nil }
        )
        #else
        EmptyView()
        #endif
    }

    private func mentionAutocompleteBar(_ workspaces: [GlobalChatWorkspace]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(workspaces) { workspace in
                    let dotColor = Self.workspaceActivityColor(workspace)
                    Button {
                        insertWorkspaceMention(workspace)
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                            Text(verbatim: "@\(workspace.title)")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        #if os(iOS)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        #else
                        .background(.fill.tertiary, in: Capsule())
                        #endif
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "global.mention.workspace", defaultValue: "Mention \(workspace.title)"))
                }
            }
            .padding(.horizontal, 4)
        }
        .transition(.opacity)
    }

    private func composer(_ snapshot: GlobalChatSnapshot) -> some View {
        let hasText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canSend = !snapshot.busy && !requestState.isMutating
            && hasText && draft.utf8.count <= MobileChatWire.maximumPromptBytes
        let name = identity(snapshot).name
        let activeMention = Self.activeMention(in: draft)
        let mentionMatches: [GlobalChatWorkspace] = if !snapshot.workspaces.isEmpty, activeMention != nil || showingWorkspacePicker {
            Self.matchingWorkspaces(for: activeMention?.query ?? "", in: snapshot.workspaces)
        } else {
            []
        }
        let artifacts = snapshot.supportsArtifacts == true ? (snapshot.artifacts ?? []) : []
        return VStack(spacing: 4) {
            if !artifacts.isEmpty && mentionMatches.isEmpty {
                artifactsStrip(artifacts)
            }
            if !mentionMatches.isEmpty {
                mentionAutocompleteBar(mentionMatches)
            }
            HStack(alignment: .bottom, spacing: 6) {
                if !snapshot.workspaces.isEmpty {
                    let pickerActive = showingWorkspacePicker || activeMention != nil
                    Button {
                        showingWorkspacePicker.toggle()
                        if showingWorkspacePicker { composerFocused = true }
                    } label: {
                        Image(systemName: "at")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(pickerActive ? Color.accentColor : Color.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "global.mention.pick", defaultValue: "Mention Workspace"))
                    .help(String(localized: "global.mention.pick", defaultValue: "Mention Workspace"))
                }
                TextField((snapshot.persona ?? .neutral).composerPlaceholder(name: name), text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .accessibilityLabel(String(localized: "global.message.named", defaultValue: "Message \(name)"))
                    .lineLimit(1...6)
                    .accessibilityIdentifier("GlobalChatComposer")
                    .focused($composerFocused)
                    #if os(macOS)
                    // The tab's first snapshot can arrive after it opens, so the composer takes focus when it appears too.
                    .onAppear { if isVisible { composerFocused = true } }
                    #endif
                    .padding(.leading, snapshot.workspaces.isEmpty ? 16 : 2)
                    .padding(.vertical, 10)
                    // One line is as tall as the send button, so the placeholder and the button
                    // share a centre line; longer drafts grow upward with the button at the bottom.
                    .frame(minHeight: 44)
                    #if os(macOS)
                    .onSubmit { send(using: snapshot.providerRevision) }
                    #endif
                #if os(iOS)
                // As in Messages, the send arrow appears once there is something to send.
                if let turnID = snapshot.runningTurn {
                    stopButton(turnID)
                } else if hasText {
                    sendButton(canSend: canSend, revision: snapshot.providerRevision)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.3).combined(with: .opacity))
                }
                #else
                if let turnID = snapshot.runningTurn {
                    stopButton(turnID)
                } else {
                    sendButton(canSend: canSend, revision: snapshot.providerRevision)
                }
                #endif
            }
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .animation(.spring(duration: 0.3, bounce: 0.3), value: hasText)
            #if os(iOS)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24, style: .continuous))
            #else
            .background(.background, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
            #endif
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .snappy, value: !mentionMatches.isEmpty)
        .frame(maxWidth: 720)
        .padding(.horizontal)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    private func sendButton(canSend: Bool, revision: UUID) -> some View {
        Button {
            send(using: revision)
        } label: {
            Image(systemName: "arrow.up")
                .font(.body.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(canSend ? Color.accentColor : Color.secondary.opacity(0.25), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "global.send", defaultValue: "Send Message"))
        .disabled(!canSend)
        .animation(.smooth(duration: 0.15), value: canSend)
    }

    private func stopButton(_ turnID: UUID) -> some View {
        Button {
            Task { await mutate(.stop(turnID: turnID)) }
        } label: {
            Image(systemName: "stop.fill")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Color.accentColor, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "global.stop", defaultValue: "Stop Responding"))
        .help(String(localized: "global.stop", defaultValue: "Stop Responding"))
        .disabled(requestState.isMutating)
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
            let excerpt = fromDraft ? draftExcerpt.flatMap { GlobalChatExcerpt(locating: $0, in: text) } : nil
            receipt = SendReceipt(
                id: UUID(), text: text, workspaceID: workspaceID, providerRevision: providerRevision, excerpt: excerpt
            )
            sendReceipt = receipt
        }
        // Like Messages: the bubble leaves the composer at once instead of after the Mac answers.
        showingWorkspacePicker = false
        withAnimation(bubbleSpring) { outgoing = receipt }
        if fromDraft { draft = "" }
        Task {
            let command = GlobalChatRequest.send(
                id: receipt.id, text: receipt.text, workspaceID: receipt.workspaceID,
                providerRevision: receipt.providerRevision, excerpt: receipt.excerpt
            )
            let sent = await mutate(command)
            if outgoing?.id == receipt.id { outgoing = nil }
            guard sent, sendReceipt?.id == receipt.id else {
                // Put an unsent message back, unless the user has started a new one. Its terminal output comes
                // back marked too, so editing the draft before a retry still sends that output as untrusted data.
                if fromDraft, draft.isEmpty {
                    draft = receipt.text
                    draftExcerpt = receipt.excerpt?.split(receipt.text)?.excerpt
                }
                return
            }
            sendReceipt = nil
            if fromDraft, draft.isEmpty { workspaceID = nil }
            // Writing to Ultra means the owner is looking, so the card stops trailing the conversation.
            if case let .ready(snapshot) = state, case let card = catchUpEvents(snapshot).map(\.id), !card.isEmpty {
                await acknowledge(card, in: snapshot)
            }
        }
    }

    private func beginHandoff(to provider: GlobalChatProvider, snapshot: GlobalChatSnapshot) {
        if provider == snapshot.provider {
            Task {
                await mutate(.switchProvider(id: UUID(), provider: provider, handoff: "", providerRevision: snapshot.providerRevision))
            }
            return
        }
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
                    Label(issue.issue.globalLabel, systemImage: "exclamationmark.triangle.fill")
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
        await take(response, recordFocus: recordFocus)
    }

    /// A frame the Mac pushed, applied like a poll's answer and only while no action of the owner is in flight, so a
    /// frame built before the action never replaces its result. The Mac does not repeat a frame, so a dropped one is
    /// refetched when the action ends, and a poll already in flight is discarded for the newer frame.
    private func receive(_ response: GlobalChatResponse) async {
        guard case .ready = requestState else { droppedPush = true; return }
        requestState = .ready(UUID())
        await take(response, recordFocus: isVisible && isFocused && scenePhase == .active)
    }

    private func refreshIfPushWasDropped() async {
        guard droppedPush else { return }
        droppedPush = false
        await refresh(recordFocus: false)
    }

    private func take(_ response: GlobalChatResponse, recordFocus: Bool) async {
        accept(response, from: .poll)
        if recordFocus, case let .snapshot(snapshot) = response {
            lastVisibleAt = Date.now.timeIntervalSince1970
            let latest = snapshot.events.map(\.id).max() ?? 0
            if case let .returning(away, card) = activityContext {
                let missed = away && !unseen(snapshot, through: latest).isEmpty
                activityContext = .live(after: latest, card: missed ? latest : card)
            }
            guard case let .live(after, card) = activityContext else { return }
            // Dismissed here or on another device, or newer events pushed its events out of the snapshot.
            if card != nil, catchUpEvents(snapshot).isEmpty { activityContext = .live(after: after, card: nil) }
            let arrived = snapshot.events.filter { $0.id > after && !Self.isSeen($0, in: snapshot) }.map(\.id)
            if !arrived.isEmpty { await acknowledge(arrived, in: snapshot) }
        }
    }

    @discardableResult private func mutate(_ command: GlobalChatRequest) async -> Bool {
        guard let response = await performMutation(command) else { return false }
        accept(response, from: .action)
        await refreshIfPushWasDropped()
        if case .snapshot = response { return true }
        return false
    }

    private func loadEarlier(before boundary: UUID) async {
        guard history.canLoad, let response = await performMutation(.history(before: boundary)) else { return }
        if case let .messages(messages) = response {
            let existing = Set(history.messages.map(\.id)).union([boundary])
            let older = messages.filter { !existing.contains($0.id) }
            history = older.isEmpty ? .exhausted(history.messages) : .available(older + history.messages)
        } else {
            accept(response, from: .action)
        }
        await refreshIfPushWasDropped()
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

    private func accept(_ response: GlobalChatResponse, from origin: BannerIssue.Origin) {
        switch response {
        case let .snapshot(snapshot):
            issue = Self.banner(issue, afterSuccessFrom: origin)
            // Pages loaded before a Clear, here or on another device, no longer sit above this snapshot.
            let previousMark: UUID? = if case let .ready(previous) = state { previous.clearedThrough } else { nil }
            if !history.messages.isEmpty,
               !Self.keepsLoadedPages(previousMark: previousMark, mark: snapshot.clearedThrough, hasEarlier: snapshot.hasEarlier) {
                history = .available([])
            }
            if !history.messages.isEmpty,
               case let .ready(previous) = state,
               let first = snapshot.messages.first,
               let boundary = previous.messages.firstIndex(where: { $0.id == first.id }) {
                history = history.keeping(Array(previous.messages.prefix(upTo: boundary)))
            }
            if case let .ready(previous) = state,
               previous.messages.last?.id != snapshot.messages.last?.id
                || previous.busy != snapshot.busy
                || Self.cards(previous).map(\.id) != Self.cards(snapshot).map(\.id)
                || Self.cards(previous).map(\.state) != Self.cards(snapshot).map(\.state) {
                withAnimation(bubbleSpring) { state = .ready(snapshot) }
            } else {
                state = .ready(snapshot)
            }
        case .failure(.disabled): clearSharedContent()
        case let .failure(issue):
            if case .ready = state { self.issue = Self.banner(self.issue, afterFailure: issue, from: origin) }
            else { state = .failed(issue) }
        case .terminal, .messages, .diff, .liveTerminal:
            break
        }
    }

    private func clearSharedContent() {
        requestState = .ready(UUID())
        issue = nil
        workspaceID = nil
        showingWorkspacePicker = false
        sheet = nil
        draft = ""
        handoff = ""
        history = .available([])
        sendReceipt = nil
        outgoing = nil
        state = .failed(.disabled)
    }

    private struct TerminalPreview: View {
        let target: TerminalTarget
        let isVisible: Bool
        let request: @MainActor (GlobalChatRequest) async -> GlobalChatResponse
        let revoked: () -> Void
        /// The prompt the preview was opened for. An approval gets Allow and Deny; with `pick`, a question gets number buttons.
        let prompt: GlobalChatPrompt?
        let answer: (UUID, Bool) async -> Bool
        let pick: ((UUID, Int) async -> Bool)?
        /// Types text and/or presses a key in the terminal; nil unless the Mac accepts it and the agent is waiting.
        let reply: ((String?, String?) async -> Bool)?
        let showsDiff: Bool
        let showsDiffActions: Bool
        let liveTerminal: ((UUID, UUID?) -> LiveTerminalSession?)?
        let addToDraft: ((GlobalChatTerminal) -> Void)?
        @Environment(\.dismiss) private var dismiss
        @State private var answering = false
        @State private var replyText = ""
        @State private var replyFailed = false
        @State private var response: GlobalChatResponse?
        @State private var isRootVisible = false

        var body: some View {
            NavigationStack {
                Group {
                    switch response {
                    case let .terminal(terminal):
                        // Wrapped and pinned to the bottom, so the preview opens on what the agent
                        // is showing now (an approval menu, the last output), not old scrollback.
                        ScrollView(.vertical) {
                            Text(verbatim: GlobalChatTerminal.recent(terminal.text))
                                .font(.system(globalChatMonoStyle, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .defaultScrollAnchor(.bottom)
                        .navigationTitle(terminal.title)
                    case let .failure(issue):
                        ContentUnavailableView(issue.globalLabel, systemImage: "terminal")
                    case .none, .snapshot, .messages, .diff, .liveTerminal:
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { isRootVisible = true }
                .onDisappear { isRootVisible = false }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "global.closePreview", defaultValue: "Close Preview")) { dismiss() }
                    }
                    if showsDiff {
                        ToolbarItem(placement: .primaryAction) {
                            NavigationLink {
                                GlobalChatDiffView(
                                    isVisible: isVisible, actions: showsDiffActions,
                                    workspaceID: target.workspaceID, surfaceID: target.id, request: request
                                )
                            } label: {
                                Text(String(localized: "global.diff.open", defaultValue: "Changes"))
                            }
                        }
                    }
                    if let liveTerminal {
                        ToolbarItem(placement: .primaryAction) {
                            NavigationLink {
                                LiveTerminalView(workspaceID: target.workspaceID, surfaceID: target.id, open: liveTerminal)
                            } label: {
                                Text(String(localized: "live.open", defaultValue: "Live Terminal"))
                            }
                        }
                    }
                    if case let .terminal(terminal) = response, let addToDraft, !terminal.text.isEmpty {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(String(localized: "global.previewDraft", defaultValue: "Add Output to Draft")) { addToDraft(terminal) }
                        }
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                    if let prompt, case let .terminal(terminal) = response {
                        VStack(spacing: 10) {
                            // The Mac allows only a whole reported command, the card's rule. A Mac from
                            // before previews named their prompt can report `false` for any preview, so
                            // the rule is checked here too.
                            let canAllow = terminal.cutOff == false && prompt.reportsWholeCommand
                            if prompt.kind == .permission {
                                if !canAllow {
                                    Text(reply != nil
                                        ? String(localized: "global.ask.cutOff", defaultValue: "Part of this is out of view here. Check the terminal above and answer with the keys below.")
                                        : String(localized: "global.ask.cutOffUpdate", defaultValue: "Part of this is out of view here. Update Programa on your Mac to answer it from here."))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                }
                                HStack(spacing: 12) {
                                    Button(String(localized: "global.ask.deny", defaultValue: "Deny")) { respond(prompt.id, allow: false) }
                                        .buttonStyle(.bordered)
                                    if canAllow {
                                        Button(String(localized: "global.ask.allow", defaultValue: "Allow")) { respond(prompt.id, allow: true) }
                                            .buttonStyle(.borderedProminent)
                                    }
                                }
                                .controlSize(.large)
                            }
                            if prompt.kind == .question, let pick { numbers(prompt, pick: pick) }
                        }
                        .buttonBorderShape(.capsule)
                        .disabled(answering)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(.bar)
                    }
                    if let reply, case .terminal = response { replyBar(reply) }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 560, idealWidth: 820, minHeight: 320, idealHeight: 540)
            #endif
            .task(id: isVisible && isRootVisible) {
                guard isVisible else { response = nil; return }
                guard isRootVisible else { return }
                while !Task.isCancelled {
                    let next = await request(.terminal(workspaceID: target.workspaceID, surfaceID: target.id, promptID: prompt?.id))
                    guard !Task.isCancelled else { return }
                    if case .failure(.disabled) = next { revoked(); return }
                    response = next
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }

        /// A free-text reply and quick keys, typed into the terminal itself. The sheet stays open so a menu that
        /// needs several keys can be answered in turn; the next refresh shows what the terminal did with each.
        private func replyBar(_ reply: @escaping (String?, String?) async -> Bool) -> some View {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    TextField(String(localized: "global.reply.placeholder", defaultValue: "Reply to the terminal"), text: $replyText)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.send)
                        .onSubmit { sendText(reply) }
                    Button(String(localized: "global.reply.send", defaultValue: "Send")) { sendText(reply) }
                        .buttonStyle(.borderedProminent)
                        .disabled(replyText.isEmpty || replyText.utf8.count > 1024)
                }
                if replyFailed {
                    Text(String(localized: "global.reply.failed", defaultValue: "Programa couldn’t send that. The terminal may have moved on, so check it above."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        quickKey(String(localized: "global.reply.enter", defaultValue: "Enter"), reply: reply, key: "enter")
                        ForEach(["y", "n", "1", "2", "3"], id: \.self) { text in
                            quickKey(text, reply: reply, text: text)
                        }
                        quickKey(String(localized: "global.reply.escape", defaultValue: "Esc"), reply: reply, key: "escape")
                        quickKey(String(localized: "global.reply.ctrlC", defaultValue: "Ctrl-C"), reply: reply, key: "ctrl-c")
                    }
                }
            }
            .buttonBorderShape(.capsule)
            .disabled(answering)
            .padding()
            .frame(maxWidth: .infinity)
            .background(.bar)
        }

        private func quickKey(
            _ label: String, reply: @escaping (String?, String?) async -> Bool, text: String? = nil, key: String? = nil
        ) -> some View {
            Button {
                answering = true
                Task {
                    replyFailed = !(await reply(text, key))
                    answering = false
                }
            } label: {
                Text(verbatim: label).frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.bordered)
        }

        private func sendText(_ reply: @escaping (String?, String?) async -> Bool) {
            let text = replyText
            guard !text.isEmpty else { return }
            answering = true
            Task {
                let sent = await reply(text, "enter")
                if sent { replyText = "" }
                replyFailed = !sent
                answering = false
            }
        }

        private func respond(_ promptID: UUID, allow: Bool) {
            answering = true
            Task {
                if await answer(promptID, allow) { dismiss() }
                answering = false
            }
        }

        /// Numbered labels when available, or digits 1 to the question's option count (9 when unknown).
        /// Each button sends a single digit to pick an option in the agent's menu. The sheet closes
        /// only once the Mac reports the pick sent.
        private func numbers(_ prompt: GlobalChatPrompt, pick: @escaping (UUID, Int) async -> Bool) -> some View {
            VStack(spacing: 8) {
                Text(String(localized: "global.pick.hint", defaultValue: "Pick an option by its number"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let labels = prompt.optionLabels, !labels.isEmpty {
                    // Never make this ScrollView fixedSize: it then draws past its frame over the terminal preview.
                    ViewThatFits(in: .vertical) {
                        labeledOptions(labels, prompt: prompt, pick: pick)
                        ScrollView { labeledOptions(labels, prompt: prompt, pick: pick) }
                    }
                    .frame(maxHeight: 320)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                        ForEach(1...max(1, min(9, prompt.optionCount ?? 9)), id: \.self) { number in
                            Button {
                                sendPick(prompt.id, number: number, pick: pick)
                            } label: {
                                Text(verbatim: "\(number)").font(.title3.monospacedDigit()).frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel(String(localized: "global.pick.option", defaultValue: "Option \(number)"))
                        }
                    }
                }
            }
        }

        private func labeledOptions(
            _ labels: [String], prompt: GlobalChatPrompt, pick: @escaping (UUID, Int) async -> Bool
        ) -> some View {
            VStack(spacing: 8) {
                ForEach(Array(labels.prefix(9).enumerated()), id: \.offset) { offset, label in
                    let number = offset + 1
                    Button {
                        sendPick(prompt.id, number: number, pick: pick)
                    } label: {
                        // The number is its own Text so a label with right-to-left text cannot reorder it.
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: "\(number).").monospacedDigit()
                            Text(verbatim: label).multilineTextAlignment(.leading)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(label.isEmpty ? String(localized: "global.pick.option", defaultValue: "Option \(number)") : label)
                }
            }
        }

        private func sendPick(_ promptID: UUID, number: Int, pick: @escaping (UUID, Int) async -> Bool) {
            answering = true
            Task {
                if await pick(promptID, number) { dismiss() }
                answering = false
            }
        }
    }
}

extension GlobalChatIssue {
    var globalLabel: String {
        switch self {
        case .disabled: String(localized: "global.disabled", defaultValue: "On your computer, open Programa Settings → Integrations → Mobile Access and turn on Share Global Chat.")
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

#if os(iOS)
private struct ArtifactReaderSheet: View {
    private enum Mode: String, CaseIterable, Hashable {
        case document
        case diff
    }

    private struct DocumentLoadKey: Equatable {
        let isVisible: Bool
        let mode: Mode
        let version: Int
    }

    private enum DocumentBlock: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)
        case code(id: Int, text: String)

        var id: Int {
            switch self {
            case let .heading(id, _, _), let .paragraph(id, _), let .code(id, _): id
            }
        }
    }

    let artifact: GlobalChatArtifactSummary
    let isVisible: Bool
    let request: @MainActor (GlobalChatRequest) async -> GlobalChatResponse
    let onClose: () -> Void

    @State private var mode: Mode = .document
    @State private var toVersion: Int
    @State private var fromVersion: Int
    @State private var documentResponse: GlobalChatResponse?

    private let availableVersions: [Int]

    init(
        artifact: GlobalChatArtifactSummary,
        isVisible: Bool,
        request: @escaping @MainActor (GlobalChatRequest) async -> GlobalChatResponse,
        onClose: @escaping () -> Void
    ) {
        self.artifact = artifact
        self.isVisible = isVisible
        self.request = request
        self.onClose = onClose
        let versions = Array(Set(artifact.versions + [artifact.latestVersion])).sorted()
        let normalized = versions.isEmpty ? [artifact.latestVersion] : versions
        self.availableVersions = normalized
        let initialTo = artifact.latestVersion
        let initialFrom = normalized.last(where: { $0 < initialTo }) ?? 0
        _toVersion = State(initialValue: initialTo)
        _fromVersion = State(initialValue: initialFrom)
    }

    private var fromVersionOptions: [Int] {
        let earlier = availableVersions.filter { $0 < toVersion }
        return earlier.reversed() + [0]
    }

    private var navigationTitleText: String {
        if mode == .diff, fromVersion > 0 {
            return "\(artifact.title) v\(fromVersion)→v\(toVersion)"
        }
        return "\(artifact.title) v\(toVersion)"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                controlsBar
                Divider()
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "global.closePreview", defaultValue: "Close Preview")) {
                        onClose()
                    }
                }
            }
            .onChange(of: toVersion) { _, newTo in
                if fromVersion >= newTo {
                    fromVersion = availableVersions.last(where: { $0 < newTo }) ?? 0
                }
            }
            .task(id: DocumentLoadKey(isVisible: isVisible, mode: mode, version: toVersion)) {
                guard isVisible, mode == .document else { return }
                let requestedVersion = toVersion
                documentResponse = nil
                // Passing `fromVersion: 0` diffs from empty on the Mac, returning the full document for `toVersion`.
                let response = await request(.artifactDiff(
                    workspaceID: artifact.workspaceID,
                    surfaceID: artifact.surfaceID,
                    slug: artifact.slug,
                    fromVersion: 0,
                    toVersion: requestedVersion
                ))
                guard !Task.isCancelled, mode == .document, toVersion == requestedVersion else { return }
                documentResponse = response
            }
        }
    }

    private var controlsBar: some View {
        VStack(spacing: 8) {
            Picker(
                String(localized: "global.artifact.mode", defaultValue: "View Mode"),
                selection: $mode
            ) {
                Text(String(localized: "global.artifact.mode.document", defaultValue: "Document"))
                    .tag(Mode.document)
                Text(String(localized: "global.artifact.mode.diff", defaultValue: "Diff"))
                    .tag(Mode.diff)
            }
            .pickerStyle(.segmented)

            if availableVersions.count > 1 {
                HStack(spacing: 12) {
                    if mode == .document {
                        Text(String(localized: "global.artifact.version", defaultValue: "Version"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Picker(
                            String(localized: "global.artifact.version", defaultValue: "Version"),
                            selection: $toVersion
                        ) {
                            ForEach(availableVersions.reversed(), id: \.self) { version in
                                Text(verbatim: "v\(version)").tag(version)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    } else {
                        HStack(spacing: 6) {
                            Text(String(localized: "global.artifact.fromVersion", defaultValue: "From"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Picker(
                                String(localized: "global.artifact.fromVersion", defaultValue: "From"),
                                selection: $fromVersion
                            ) {
                                ForEach(fromVersionOptions, id: \.self) { version in
                                    Text(
                                        version == 0
                                            ? String(localized: "global.artifact.version.empty", defaultValue: "Empty")
                                            : "v\(version)"
                                    )
                                    .tag(version)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }

                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)

                        HStack(spacing: 6) {
                            Text(String(localized: "global.artifact.toVersion", defaultValue: "To"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Picker(
                                String(localized: "global.artifact.toVersion", defaultValue: "To"),
                                selection: $toVersion
                            ) {
                                ForEach(availableVersions.reversed(), id: \.self) { version in
                                    Text(verbatim: "v\(version)").tag(version)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }

                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .document:
            documentBody
        case .diff:
            GlobalChatDiffView(
                isVisible: isVisible,
                actions: false,
                workspaceID: artifact.workspaceID,
                surfaceID: artifact.surfaceID,
                request: { req in
                    if case .diff = req {
                        return await request(.artifactDiff(
                            workspaceID: artifact.workspaceID,
                            surfaceID: artifact.surfaceID,
                            slug: artifact.slug,
                            fromVersion: fromVersion,
                            toVersion: toVersion
                        ))
                    }
                    return await request(req)
                }
            )
            .id("artifact-diff-\(fromVersion)-\(toVersion)")
        }
    }

    @ViewBuilder
    private var documentBody: some View {
        switch documentResponse {
        case let .diff(diff):
            let text = Self.documentText(from: diff)
            let isTruncated = diff.files.contains(where: { $0.skip == .truncated })
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(
                    String(localized: "global.artifact.empty", defaultValue: "This version has no content."),
                    systemImage: "doc.text"
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Self.parseDocumentBlocks(text)) { block in
                            switch block {
                            case let .heading(_, level, headingText):
                                markdownText(headingText)
                                    .font(headingFont(for: level))
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            case let .paragraph(_, paragraphText):
                                markdownText(paragraphText)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            case let .code(_, codeText):
                                ScrollView(.horizontal, showsIndicators: false) {
                                    Text(verbatim: codeText)
                                        .font(.system(globalChatMonoStyle, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .padding(10)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                        }

                        if isTruncated {
                            Text(String(
                                localized: "global.diff.truncated",
                                defaultValue: "The rest of this file’s changes are cut off to keep this short."
                            ))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
            }
        case let .failure(issue):
            ContentUnavailableView(issue.globalLabel, systemImage: "doc.text")
        case .none, .snapshot, .messages, .terminal, .liveTerminal:
            ProgressView()
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: .title3.weight(.bold)
        case 2: .headline
        default: .subheadline.weight(.semibold)
        }
    }

    private func markdownText(_ text: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(verbatim: text)
    }

    private static func documentText(from diff: GlobalChatDiff) -> String {
        var lines: [String] = []
        for file in diff.files {
            for hunk in file.hunks {
                for line in hunk.lines {
                    if line.hasPrefix("+") || line.hasPrefix(" ") {
                        lines.append(String(line.dropFirst()))
                    } else if !line.hasPrefix("-") {
                        lines.append(line)
                    }
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func parseDocumentBlocks(_ text: String) -> [DocumentBlock] {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [DocumentBlock] = []
        var paragraphBuffer: [String] = []
        var codeBuffer: [String] = []
        var inCodeBlock = false
        var nextID = 0

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            blocks.append(.paragraph(id: nextID, text: paragraphBuffer.joined(separator: "\n")))
            nextID += 1
            paragraphBuffer.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            blocks.append(.code(id: nextID, text: codeBuffer.joined(separator: "\n")))
            nextID += 1
            codeBuffer.removeAll(keepingCapacity: true)
        }

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCodeBlock {
                    flushCode()
                    inCodeBlock = false
                } else {
                    flushParagraph()
                    inCodeBlock = true
                }
                continue
            }

            if inCodeBlock {
                codeBuffer.append(line)
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(id: nextID, level: heading.level, text: heading.text))
                nextID += 1
            } else {
                paragraphBuffer.append(line)
            }
        }

        if inCodeBlock {
            flushCode()
        } else {
            flushParagraph()
        }
        return blocks
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        let hashes = line.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return nil }
        let remainder = line.dropFirst(hashes.count)
        guard remainder.first == " " else { return nil }
        let text = remainder.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return (hashes.count, text)
    }
}
#endif

/// Three dots that rise in turn, like a Messages typing bubble; still under Reduce Motion.
struct TypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                if reduceMotion {
                    Circle().fill(.secondary).frame(width: 7, height: 7)
                } else {
                    Circle()
                        .fill(.secondary)
                        .frame(width: 7, height: 7)
                        .phaseAnimator([false, true]) { dot, raised in
                            dot.offset(y: raised ? -3 : 0).opacity(raised ? 1 : 0.45)
                        } animation: { _ in
                            .easeInOut(duration: 0.45).delay(Double(index) * 0.15)
                        }
                }
            }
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
        face
            .frame(width: size, height: size)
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

    @ViewBuilder private var face: some View {
        if emoji.isEmpty {
            UltraMark(isActive: isActive)
        } else {
            Text(verbatim: emoji)
                .font(.system(size: size * 0.55))
                .frame(width: size, height: size)
                .background(Circle().fill(Color.red.opacity(0.1)))
                .overlay(Circle().strokeBorder(Color.red.opacity(isActive ? 0.75 : 0.3), lineWidth: max(1, size / 28)))
        }
    }
}

/// A Messages-style bubble: a continuous rounded rectangle with a small curled tail at the
/// bottom corner nearest its sender.
struct MessageBubble: Shape {
    var fromOwner: Bool
    var tail: Bool

    func path(in rect: CGRect) -> Path {
        let body = Path(roundedRect: rect, cornerRadius: min(18, rect.height / 2), style: .continuous)
        guard tail, rect.height >= 24 else { return body }
        let edge = fromOwner ? rect.maxX : rect.minX
        let out: CGFloat = fromOwner ? 1 : -1
        var hook = Path()
        hook.move(to: CGPoint(x: edge - out * 12, y: rect.maxY - 18))
        hook.addQuadCurve(to: CGPoint(x: edge + out * 5, y: rect.maxY), control: CGPoint(x: edge, y: rect.maxY - 3))
        hook.addQuadCurve(to: CGPoint(x: edge - out * 16, y: rect.maxY - 2), control: CGPoint(x: edge - out * 5, y: rect.maxY + 1))
        hook.closeSubpath()
        return body.union(hook)
    }
}

/// Ultra's built-in avatar: an angular machine face with glowing eyes, drawn as vectors so it
/// stays sharp from the 16 pt sidebar slot to the 88 pt welcome screen.
struct UltraMark: View {
    var isActive: Bool = false

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let unit = side / 100
            var face = context
            face.translateBy(x: (size.width - side) / 2, y: (size.height - side) / 2)
            face.scaleBy(x: unit, y: unit)

            face.fill(
                polygon([(24, 5), (76, 5), (97, 24), (94, 53), (87, 60),
                         (83, 77), (65, 95), (35, 95), (17, 77), (13, 60), (6, 53), (3, 24)]),
                with: steel(0.61, 0.28, from: 5, to: 95)
            )
            face.fill(
                polygon([(26, 11), (74, 11), (91, 27), (87, 52), (81, 57),
                         (77, 74), (63, 89), (37, 89), (23, 74), (19, 57), (13, 52), (9, 27)]),
                with: steel(0.32, 0.11, from: 11, to: 89)
            )
            face.fill(
                polygon([(27, 12), (73, 12), (88, 26), (85, 36),
                         (62, 42), (50, 51), (38, 42), (15, 36), (12, 26)]),
                with: steel(0.45, 0.22, from: 12, to: 51)
            )

            for reflected in [false, true] {
                var half = face
                if reflected {
                    half.translateBy(x: 100, y: 0)
                    half.scaleBy(x: -1, y: 1)
                }
                half.fill(
                    polygon([(13, 44), (41, 53), (46, 61), (25, 73), (19, 56)]),
                    with: steel(0.13, 0.42, from: 44, to: 73)
                )
                let eye = polygon([(14, 35), (41, 43), (45, 51), (22, 47)])
                var glow = half
                glow.addFilter(.blur(radius: 4))
                glow.fill(eye, with: .color(.red.opacity(isActive ? 0.66 : 0.44)))
                half.fill(
                    eye,
                    with: .color(Color(red: 1, green: isActive ? 0.43 : 0.27, blue: isActive ? 0.36 : 0.23))
                )
            }

            face.fill(
                polygon([(29, 70), (38, 65), (62, 65), (71, 70), (64, 80), (36, 80)]),
                with: .color(Color(white: 0.09))
            )
            face.fill(
                polygon([(35, 70), (65, 70), (65, 72), (61, 76), (39, 76), (35, 72)]),
                with: steel(0.48, 0.26, from: 70, to: 76)
            )
            for x: CGFloat in [43, 54] {
                face.fill(Path(CGRect(x: x, y: 70, width: 3, height: 6)), with: .color(Color(white: 0.09)))
            }
        }
    }

    private func polygon(_ vertices: [(CGFloat, CGFloat)]) -> Path {
        Path { path in
            path.addLines(vertices.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
        }
    }

    private func steel(_ top: Double, _ bottom: Double, from start: CGFloat, to end: CGFloat)
        -> GraphicsContext.Shading
    {
        .linearGradient(
            Gradient(colors: [Color(white: top), Color(white: bottom)]),
            startPoint: CGPoint(x: 50, y: start),
            endPoint: CGPoint(x: 50, y: end)
        )
    }
}

/// Keeps the transcript's end in place when its content grows, and reports whether the end is in
/// view. Before macOS 15 neither is available, so the transcript scrolls to each new message instead.
private struct BottomPinned: ViewModifier {
    @Binding var atBottom: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, iOS 18.0, *) {
            content
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY >= geometry.contentSize.height - 24
                } action: { _, isAtBottom in
                    atBottom = isAtBottom
                }
        } else {
            content.onAppear { atBottom = false }
        }
    }
}
