import Darwin
import Foundation

/// Every Ultra card and what became of it: follow-ups, tasks, Ship cards and agents' asks. A card's
/// state changes only through `settle(_:as:)`, which applies `GlobalChatCardState.transition(to:)`.
/// Cards live in memory only, as the reply leases they depend on do, so a restart drops them.
@MainActor
final class GlobalChatCards {
    static let shared = GlobalChatCards()

    enum Choice {
        /// The option was typed into the agent's terminal.
        case sent(text: String, workspaceID: UUID, surfaceID: UUID)
        /// The card settled without typing, with the reason on the card.
        case settled
        case stale
    }

    private struct Entry {
        var card: GlobalChatCard
        /// The agent session an ask was made from. Its answer goes only to that session.
        var askedFrom: AgentSessionKey?
    }

    static let shipChoice = "ship"
    private static let maximumCards = 40
    /// Keeps the snapshot well under `MobileChatWire.maximumResponseBytes`.
    private static let maximumCardBytes = 64 * 1024
    private static let maximumOpenAsks = 8
    /// Ask cards kept per terminal: the open one and the latest settled ones.
    private static let maximumAsksPerTerminal = 3
    private nonisolated static let maximumQuestionBytes = 1024
    private nonisolated static let maximumOptionBytes = 200

    private let workspaces = GlobalWorkspaceAccess.shared
    private var entries: [Entry] = []

    private init() {}

    var all: [GlobalChatCard] { entries.map(\.card) }

    func card(_ id: UUID) -> GlobalChatCard? { entries.first { $0.card.id == id }?.card }

    /// The open follow-up, for companions that predate `GlobalChatSnapshot.cards`.
    var pendingFollowUp: GlobalChatAction? {
        for entry in entries.reversed() where entry.card.state.isPending {
            if case let .followUp(action) = entry.card.content { return action }
        }
        return nil
    }

    /// The open task proposal, for companions that predate `GlobalChatSnapshot.cards`.
    var pendingTask: GlobalChatTaskProposal? {
        for entry in entries.reversed() where entry.card.state.isPending {
            if case let .task(task) = entry.card.content { return task }
        }
        return nil
    }

    func add(_ content: GlobalChatCard.Content, id: UUID) {
        entries.append(Entry(card: GlobalChatCard(id: id, date: Date(), content: content)))
        trim()
    }

    @discardableResult
    func settle(_ id: UUID, as next: GlobalChatCardState) -> Bool {
        guard let index = entries.firstIndex(where: { $0.card.id == id }),
              let state = entries[index].card.state.transition(to: next) else { return false }
        entries[index].card.state = state
        return true
    }

    /// A new owner turn or provider switch replaces Ultra's open proposals. Ship cards and agents'
    /// asks belong to their workspace, so they stay.
    func supersedeProposals() {
        for entry in entries where entry.card.state.isPending {
            switch entry.card.content {
            case .followUp, .task: settle(entry.card.id, as: .superseded)
            case .ship, .ask, .unsupported: break
            }
        }
    }

    /// Brings the cards in line with what Ultra can see: settles cards whose terminal, workspace or
    /// pull request moved on, and offers Ship for each pull request that became ready.
    func reconcile(_ current: [GlobalChatWorkspace]) {
        let visible = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in entries {
            let card = entry.card
            if case let .ship(ship) = card.content {
                if let outcome = outcome(of: ship, state: card.state, visible: visible[ship.workspaceID] != nil) {
                    settle(card.id, as: outcome)
                }
            } else if card.state.isPending, let target = card.target,
                      visible[target.workspaceID]?.surfaces.contains(where: { $0.id == target.surfaceID }) != true {
                settle(card.id, as: .superseded)
            }
        }
        for workspace in current { offerShip(in: workspace) }
        trim()
    }

    /// Settles a Ship card on its pull request's observed state. Ship pressed waits for the merge.
    private func outcome(of ship: GlobalChatShip, state: GlobalChatCardState, visible: Bool) -> GlobalChatCardState? {
        switch state {
        case .pending, .answered: break
        default: return nil
        }
        guard visible else { return .superseded }
        guard let pullRequest = workspaces.pullRequest(workspaceID: ship.workspaceID, number: ship.number) else {
            return state.isPending ? .superseded : nil
        }
        switch pullRequest.status {
        case .merged: return .shipped
        case .closed: return .closed
        case .open:
            if let offered = ship.headSHA, let head = pullRequest.headSHA, offered != head { return .superseded }
            return state.isPending && pullRequest.checks != .pass ? .superseded : nil
        }
    }

    private func offerShip(in workspace: GlobalChatWorkspace) {
        guard let ready = workspace.readyPullRequest else { return }
        let agents = workspace.surfaces.filter { $0.provider != nil }
        guard let surfaceID = agents.first(where: { $0.id == ready.surfaceID })?.id ?? agents.first?.id else { return }
        let offered = entries.contains { entry in
            guard case let .ship(ship) = entry.card.content, entry.card.state != .superseded else { return false }
            return ship.workspaceID == workspace.id && ship.number == ready.number && ship.headSHA == ready.headSHA
        }
        guard !offered else { return }
        entries.append(Entry(card: GlobalChatCard(id: UUID(), date: Date(), content: .ship(GlobalChatShip(
            workspaceID: workspace.id, surfaceID: surfaceID, workspaceTitle: workspace.title,
            number: ready.number, label: ready.label, headSHA: ready.headSHA
        )))))
    }

    /// The owner pressed Ship. Types the fixed merge request only while the pull request is still
    /// open, passing and at the offered commit. False leaves the card for the owner to try again.
    func ship(_ id: UUID, current: [GlobalChatWorkspace]) -> Bool {
        guard let card = card(id), card.state.isPending, case let .ship(ship) = card.content else { return false }
        guard let ready = current.first(where: { $0.id == ship.workspaceID })?.readyPullRequest,
              ready.number == ship.number, ship.headSHA == nil || ready.headSHA == ship.headSHA else {
            reconcile(current)
            return false
        }
        let reply = String(localized: "global.ship.reply", defaultValue: "Pull request #\(ship.number) passed its checks. Merge it now.")
        guard let prepared = workspaces.prepare(workspaceID: ship.workspaceID, surfaceID: ship.surfaceID, text: reply),
              workspaces.deliver(prepared) else { return false }
        settle(id, as: .answered(choice: Self.shipChoice))
        return true
    }

    /// Question and options as an ask card may show them, or nil when they break a rule: the same
    /// invisible-character and leading-slash checks as task proposals, one line per option, and the
    /// leading `!` and length limits `GlobalWorkspaceAccess.prepare` applies to the typed reply.
    nonisolated static func validatedAsk(question: String, options: [String]) -> (question: String, options: [String])? {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = options.map { $0.trimmingCharacters(in: .whitespaces) }
        guard !question.isEmpty, question.utf8.count <= maximumQuestionBytes, question.unicodeScalars.first != "/",
              !question.unicodeScalars.contains(where: { GlobalChatController.hidesText($0) && $0 != "\n" && $0 != "\t" }),
              GlobalChatController.showsWhole(question),
              (2...GlobalChatAsk.maximumOptions).contains(options.count), Set(options).count == options.count,
              options.allSatisfy({ option in
                  !option.isEmpty && option.utf8.count <= maximumOptionBytes
                      && option.unicodeScalars.first != "/" && option.unicodeScalars.first != "!"
                      && !option.contains(where: \.isNewline)
                      && !option.unicodeScalars.contains(where: GlobalChatController.hidesText)
              }) else { return nil }
        return (question, options)
    }

    /// Opens an ask card for an agent's terminal, replacing that terminal's open ask. Nil when too
    /// many asks are open elsewhere.
    func ask(
        question: String, options: [String], workspaceID: UUID, surfaceID: UUID,
        target: GlobalWorkspaceAccess.AskTarget, session: AgentSessionKey
    ) -> UUID? {
        func fromTerminal(_ card: GlobalChatCard) -> Bool {
            guard case let .ask(ask) = card.content else { return false }
            return ask.workspaceID == workspaceID && ask.surfaceID == surfaceID
        }
        let openElsewhere = entries.filter { entry in
            guard case .ask = entry.card.content else { return false }
            return entry.card.state.isPending && !fromTerminal(entry.card)
        }
        guard openElsewhere.count < Self.maximumOpenAsks else { return nil }
        for entry in entries where entry.card.state.isPending && fromTerminal(entry.card) {
            settle(entry.card.id, as: .replaced)
        }
        let earlier = entries.indices.filter { fromTerminal(entries[$0].card) }
        for index in earlier.dropLast(Self.maximumAsksPerTerminal - 1).reversed() { entries.remove(at: index) }
        let id = UUID()
        let ask = GlobalChatAsk(
            workspaceID: workspaceID, surfaceID: surfaceID, workspaceTitle: target.workspaceTitle,
            surfaceTitle: target.surfaceTitle, question: question, options: options
        )
        entries.append(Entry(card: GlobalChatCard(id: id, date: Date(), content: .ask(ask)), askedFrom: session))
        trim()
        return id
    }

    /// The agent withdrew its question. Only the terminal that asked can close it. Returns the
    /// card's state afterwards, or nil when no such ask came from that terminal.
    func closeAsk(_ id: UUID, workspaceID: UUID, surfaceID: UUID) -> GlobalChatCardState? {
        guard let card = card(id), case let .ask(ask) = card.content,
              ask.workspaceID == workspaceID, ask.surfaceID == surfaceID else { return nil }
        settle(id, as: .closed)
        return self.card(id)?.state
    }

    /// The owner picked an option. It is typed only into the same terminal, to the same agent
    /// session, while that agent waits at its prompt; otherwise the card says why it was not sent.
    func choose(_ id: UUID, option: Int) -> Choice {
        guard let entry = entries.first(where: { $0.card.id == id }), entry.card.state.isPending,
              case let .ask(ask) = entry.card.content, ask.options.indices.contains(option) else { return .stale }
        let choice = ask.options[option]
        let failure: GlobalChatCardFailure? = {
            guard let target = workspaces.askTarget(workspaceID: ask.workspaceID, surfaceID: ask.surfaceID) else {
                return .terminalClosed
            }
            guard let current = target.session, let asked = entry.askedFrom,
                  current.provider == asked.provider, current.sessionId == asked.sessionId else { return .agentChanged }
            guard let prepared = workspaces.prepare(workspaceID: ask.workspaceID, surfaceID: ask.surfaceID, text: choice),
                  workspaces.deliver(prepared) else { return .notWaiting }
            return nil
        }()
        settle(id, as: failure.map { .failed($0) } ?? .answered(choice: choice))
        return failure == nil ? .sent(text: choice, workspaceID: ask.workspaceID, surfaceID: ask.surfaceID) : .settled
    }

    /// Drops the oldest settled cards past the count and size limits. Open cards are never dropped.
    private func trim() {
        var bytes = entries.reduce(0) { $0 + Self.weight($1.card) }
        while entries.count > Self.maximumCards || bytes > Self.maximumCardBytes,
              let index = entries.firstIndex(where: { !$0.card.state.isPending }) {
            bytes -= Self.weight(entries.remove(at: index).card)
        }
    }

    private static func weight(_ card: GlobalChatCard) -> Int {
        let text = switch card.content {
        case let .followUp(action): action.text.utf8.count + action.workspaceTitle.utf8.count + action.surfaceTitle.utf8.count
        case let .task(task): task.title.utf8.count + task.prompt.utf8.count + task.repositoryName.utf8.count
        case let .ship(ship): ship.workspaceTitle.utf8.count + ship.label.utf8.count
        case let .ask(ask):
            ask.question.utf8.count + ask.options.reduce(0) { $0 + $1.utf8.count }
                + ask.workspaceTitle.utf8.count + ask.surfaceTitle.utf8.count
        case .unsupported: 0
        }
        return text + 256
    }
}
