import Darwin
import Foundation

/// Asked again after an await, before anything is typed: whether the requester is still allowed,
/// for example the same paired iPhone that is still accepted.
typealias GlobalChatAuthorization = @Sendable () async -> Bool

/// Every Ultra card and what became of it: follow-ups, tasks, Ship cards and agents' asks. A card's
/// state changes only through `settle(_:as:)`, which applies `GlobalChatCard.transition(to:)`.
/// Non-private cards persist across restarts via `GlobalChatPendingStateStore` and reconcile
/// against live workspaces on load.
@MainActor
final class GlobalChatCards {
    static let shared = GlobalChatCards()

    enum Choice {
        /// The option was typed into the agent's terminal.
        case sent
        /// The card settled without typing, with the reason on the card.
        case settled
        case stale
        case storageFailed
    }

    enum AskResult {
        case opened(UUID)
        case tooManyOpen
        case tooSoon
    }

    /// What a Ship press learned from GitHub that the sidebar's probe may not show yet. A failed
    /// checks press can leave the probe showing the checks passing, so the commit is offered again
    /// only after the probe has seen them not passing too, and then passing. A press that found the
    /// pull request at another commit keeps the old commit from being offered while the probe still
    /// shows it.
    enum ShipRecheck: Equatable {
        case awaitingProbe
        case probeSawChecksFail
        case headMoved
        case temporarilyUnavailable(since: ContinuousClock.Instant)
    }

    private struct Terminal: Hashable {
        let workspaceID: UUID
        let surfaceID: UUID
    }

    /// A pull request as Ship cards name it: its number in one repository of one workspace.
    struct PullRequestKey: Hashable {
        let workspaceID: UUID
        let repoSlug: String
        let number: Int
    }

    private struct Entry {
        var card: GlobalChatCard
        /// The agent session a Ship card or an ask is bound to. Nothing is typed to any other.
        var boundSession: AgentSessionKey?
        /// The `owner/name` a Ship card was offered for. Its pull request is checked, merged and
        /// looked up only there.
        var repoSlug: String?
        var recheck: ShipRecheck?
    }

    static let shipChoice = "ship"
    private static let maximumCards = 40
    /// Keeps the snapshot well under `MobileChatWire.maximumResponseBytes`.
    private static let maximumCardBytes = 64 * 1024
    private static let maximumOpenAsks = 8
    /// Ask cards kept per terminal: the open one and the latest settled ones.
    private static let maximumAsksPerTerminal = 3
    private static let askInterval: Duration = .seconds(1)
    /// Least time between two refresh requests for one terminal behind an open Ship card.
    nonisolated static let shipRefreshInterval: Duration = .seconds(30)
    private nonisolated static let maximumQuestionBytes = 1024
    private nonisolated static let maximumOptionBytes = 200
    /// Labels of Ultra's own buttons, in English and Japanese. An agent's option may not mimic one.
    private nonisolated static let reservedLabels: Set<String> = [
        "ship", "hold", "allow", "deny", "send it", "start", "dismiss", "cancel", "don't send",
        "show me", "open workspace",
        "シップ", "保留", "許可", "拒否", "送信", "開始", "閉じる", "キャンセル", "送信しない",
        "見せて", "ワークスペースを開く",
    ]

    private let workspaces = GlobalWorkspaceAccess.shared
    private let store: GlobalChatPendingStateStore
    private let isPrivateWorkspace: @MainActor (UUID) -> Bool
    private let reconcileLiveRuntime: Bool
    private var suppressPersistence = false
    private var entries: [Entry] = [] {
        didSet { MobileChatChangeSignal.shared.note(.global) }
    }
    /// When each terminal last opened an ask, for the one-per-second limit.
    private var lastAsks: [UUID: ContinuousClock.Instant] = [:]
    /// Ship cards whose GitHub check is running. A second press meanwhile is refused.
    private var shipsInFlight: Set<UUID> = []
    /// When each terminal behind an open Ship card was last asked to refresh its git and pull request state.
    private var lastShipRefreshes: [Terminal: ContinuousClock.Instant] = [:]

    init(
        store: GlobalChatPendingStateStore = .shared,
        isPrivateWorkspace: (@MainActor (UUID) -> Bool)? = nil,
        reconcileLiveRuntime: Bool = true
    ) {
        self.store = store
        self.isPrivateWorkspace = isPrivateWorkspace ?? { GlobalWorkspaceAccess.shared.isPrivate(workspaceID: $0) }
        self.reconcileLiveRuntime = reconcileLiveRuntime
        let persisted = store.loadCards()
        var droppedPrivate = false
        self.entries = persisted.compactMap { item in
            if let workspaceID = item.card.target?.workspaceID, self.isPrivateWorkspace(workspaceID) {
                droppedPrivate = true
                return nil
            }
            return Entry(card: item.card, boundSession: item.boundSession, repoSlug: item.repoSlug)
        }
        if droppedPrivate {
            persistEntries()
        }
    }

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

    func add(
        _ content: GlobalChatCard.Content,
        id: UUID,
        date: Date = Date(),
        boundSession: AgentSessionKey? = nil,
        repoSlug: String? = nil
    ) {
        let card = GlobalChatCard(id: id, date: date, content: content)
        if let workspaceID = card.target?.workspaceID, isPrivateWorkspace(workspaceID) {
            return
        }
        entries.append(Entry(card: card, boundSession: boundSession, repoSlug: repoSlug))
        trim()
        persistEntries()
    }

    @discardableResult
    func settle(_ id: UUID, as next: GlobalChatCardState) -> Bool {
        guard let index = entries.firstIndex(where: { $0.card.id == id }),
              let state = entries[index].card.transition(to: next) else { return false }
        entries[index].card.state = state
        if !suppressPersistence {
            persistEntries()
        }
        return true
    }

    /// Removes all cards belonging to a workspace marked private from memory and disk.
    func purgePrivateWorkspace(_ workspaceID: UUID) {
        let hadMatching = entries.contains { $0.card.target?.workspaceID == workspaceID }
        if hadMatching {
            entries.removeAll { $0.card.target?.workspaceID == workspaceID }
        }
        store.purgeWorkspace(workspaceID)
        persistEntries()
    }

    /// A new owner turn or provider switch replaces Ultra's open proposals. Ship cards and agents'
    /// asks belong to their workspace, so they stay.
    func supersedeProposals() {
        withDeferredPersistence {
            for entry in entries where entry.card.state.isPending {
                switch entry.card.content {
                case .followUp, .task: settle(entry.card.id, as: .superseded)
                case .ship, .ask, .unsupported: break
                }
            }
        }
    }

    /// Settles the terminal's open ask once it no longer applies: the agent started a new turn, so
    /// it got its next message some other way, or `endedSession` exited. An ended session without
    /// an id covers every ask from the terminal.
    func supersedeAsk(workspaceID: UUID, surfaceID: UUID, endedSession: AgentSessionKey? = nil) {
        withDeferredPersistence {
            for entry in entries where entry.card.state.isPending {
                guard case let .ask(ask) = entry.card.content, ask.workspaceID == workspaceID, ask.surfaceID == surfaceID else { continue }
                if let ended = endedSession, ended.sessionId != nil, let bound = entry.boundSession, !Self.isSameAgent(bound, ended) {
                    continue
                }
                settle(entry.card.id, as: .superseded)
            }
        }
    }

    /// Settles open asks whose agent is gone: the terminal closed or turned private, another
    /// session runs there now, or the asking agent's process exited. `reconcile` runs only while
    /// Ultra is open, so `ask` runs this too before it counts open asks.
    private func supersedeOrphanedAsks() {
        for entry in entries where entry.card.state.isPending {
            guard case let .ask(ask) = entry.card.content else { continue }
            if let current = workspaces.askTarget(workspaceID: ask.workspaceID, surfaceID: ask.surfaceID)?.session,
               let bound = entry.boundSession, Self.isSameAgent(current, bound), !Self.hasExited(current.pid ?? bound.pid) {
                continue
            }
            settle(entry.card.id, as: .superseded)
        }
    }

    private static func hasExited(_ pid: pid_t?) -> Bool {
        guard let pid, pid > 0 else { return false }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    /// Brings the cards in line with what Ultra can see: drops cards from workspaces made private,
    /// settles cards whose terminal, workspace or pull request moved on, and offers Ship for each
    /// pull request that became ready.
    func reconcile(_ current: [GlobalChatWorkspace]) {
        withDeferredPersistence {
            let isHidden = { (entry: Entry) in entry.card.target.map { self.isPrivateWorkspace($0.workspaceID) } ?? false }
            // Building a snapshot calls this, and every write to `entries` tells the phone, so it writes only on a change.
            if entries.contains(where: isHidden) { entries.removeAll(where: isHidden) }
            let visible = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for entry in entries {
                let card = entry.card
                if card.state.isPending, !shipsInFlight.contains(card.id), let target = card.target,
                   visible[target.workspaceID]?.surfaces.contains(where: { $0.id == target.surfaceID }) != true {
                    settle(card.id, as: .superseded)
                    continue
                }
                if reconcileLiveRuntime, case let .ship(ship) = card.content {
                    if let outcome = outcome(of: entry, ship: ship, visible: visible[ship.workspaceID] != nil) {
                        settle(card.id, as: outcome.state)
                        if let recheck = outcome.recheck, let index = entries.firstIndex(where: { $0.card.id == card.id }) {
                            entries[index].recheck = recheck
                        }
                    } else if card.state == .superseded, Self.wantsShipRefresh(state: card.state, recheck: entry.recheck),
                              let repoSlug = entry.repoSlug,
                              Self.endsShipRefresh(status: workspaces.pullRequest(workspaceID: ship.workspaceID, repoSlug: repoSlug, number: ship.number)?.status),
                              let index = entries.firstIndex(where: { $0.card.id == card.id }) {
                        entries[index].recheck = nil
                    }
                }
            }
            if reconcileLiveRuntime {
                supersedeOrphanedAsks()
                noteProbedChecksFailing()
                refreshOpenShipTerminals()
                for workspace in current { offerShip(in: workspace) }
            }
            trim()
        }
    }

    /// Whether a terminal behind an open Ship card is due another refresh request, given when it
    /// last had one.
    nonisolated static func isShipRefreshDue(lastRequest: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Bool {
        lastRequest.map { now - $0 >= shipRefreshInterval } ?? true
    }

    /// The ids of the earlier Ship cards for `offered` that a card at a new commit replaces: those
    /// that ended without the owner's answer. Cards the owner answered, held, or whose pull
    /// request merged or closed record what happened, so they stay.
    nonisolated static func droppedShipIDs(
        replacedBy offered: PullRequestKey, among cards: [(card: GlobalChatCard, repoSlug: String?)]
    ) -> Set<UUID> {
        Set(cards.compactMap { entry in
            guard case let .ship(ship) = entry.card.content, ship.workspaceID == offered.workspaceID,
                  entry.repoSlug == offered.repoSlug, ship.number == offered.number else { return nil }
            switch entry.card.state {
            case .superseded, .failed: return entry.card.id
            case .pending, .answered, .replaced, .closed, .shipped, .dismissed: return nil
            }
        })
    }

    /// Whether a Ship card keeps its commit from being offered again. A card that ended because the
    /// terminal moved on, because GitHub could not be asked, or on checks the probe has since seen
    /// fail, does not. One GitHub found at another commit does, since the probe may still show the
    /// old commit until its next lookup.
    nonisolated static func holdsShipOffer(
        state: GlobalChatCardState, recheck: ShipRecheck?, probedAt: ContinuousClock.Instant? = nil
    ) -> Bool {
        if case let .temporarilyUnavailable(since: press) = recheck {
            return probedAt.map { $0 <= press } ?? true
        }
        return (state != .superseded || recheck == .headMoved) && state != .failed(.unverified) && recheck != .probeSawChecksFail
    }

    /// Whether a Ship card keeps its terminal's pull request state refreshed while the app is in the
    /// background: while it waits for the owner, for the merge they asked for, or for the commit
    /// that replaced the one GitHub found moved, so the next card or the merge shows without the Mac.
    nonisolated static func wantsShipRefresh(state: GlobalChatCardState, recheck: ShipRecheck?) -> Bool {
        switch state {
        case .pending, .answered: true
        case .superseded:
            switch recheck {
            case .headMoved, .temporarilyUnavailable: true
            default: false
            }
        case .replaced, .closed, .shipped, .dismissed, .failed: false
        }
    }

    /// What a Ship card becomes when its pull request is still open but at another commit, or nil
    /// when it stays as it is. A card waiting for the owner ends but keeps its terminal refreshed,
    /// so the next commit's card shows once its checks pass. One the owner pressed Ship on keeps
    /// waiting for the merge, so its record survives the next commit's card.
    nonisolated static func settleOnMovedHead(state: GlobalChatCardState) -> (state: GlobalChatCardState, recheck: ShipRecheck?)? {
        state.isPending ? (.superseded, .headMoved) : nil
    }

    nonisolated static func endsShipRefresh(status: SidebarPullRequestStatus?) -> Bool {
        status == .merged || status == .closed
    }

    /// Asks each terminal behind a Ship card still waiting on its pull request to re-probe it, which the sidebar's
    /// polls do not do while the app is in the background. A card that GitHub found temporarily unavailable
    /// holds the offer for every terminal showing that commit, so those terminals are asked too: otherwise
    /// closing the card's own terminal would leave the others' older probes holding it.
    private func refreshOpenShipTerminals() {
        let now = ContinuousClock.now
        lastShipRefreshes = lastShipRefreshes.filter { now - $0.value < Self.shipRefreshInterval }
        for entry in entries where Self.wantsShipRefresh(state: entry.card.state, recheck: entry.recheck) {
            guard case let .ship(ship) = entry.card.content else { continue }
            var surfaceIDs = [ship.surfaceID]
            if case .temporarilyUnavailable = entry.recheck {
                surfaceIDs += workspaces.shipCandidates(workspaceID: ship.workspaceID).compactMap { candidate in
                    candidate.binding.repoSlug == entry.repoSlug && candidate.binding.number == ship.number
                        && candidate.binding.headSHA == ship.headSHA && candidate.surfaceID != ship.surfaceID ? candidate.surfaceID : nil
                }
            }
            for surfaceID in surfaceIDs {
                let terminal = Terminal(workspaceID: ship.workspaceID, surfaceID: surfaceID)
                guard Self.isShipRefreshDue(lastRequest: lastShipRefreshes[terminal], now: now),
                      workspaces.refreshPullRequest(workspaceID: ship.workspaceID, surfaceID: surfaceID) else { continue }
                lastShipRefreshes[terminal] = now
            }
        }
    }

    private func noteProbedChecksFailing() {
        for index in entries.indices where entries[index].recheck == .awaitingProbe {
            guard case let .ship(ship) = entries[index].card.content, let repoSlug = entries[index].repoSlug,
                  let pullRequest = workspaces.pullRequest(workspaceID: ship.workspaceID, repoSlug: repoSlug, number: ship.number),
                  pullRequest.status == .open, pullRequest.headSHA == ship.headSHA, pullRequest.checks != .pass else { continue }
            entries[index].recheck = .probeSawChecksFail
        }
    }

    /// Settles a Ship card on its pull request's observed state. Ship pressed waits for the merge;
    /// an open card stays only while its terminal still offers the same commit to the same agent.
    private func outcome(of entry: Entry, ship: GlobalChatShip, visible: Bool) -> (state: GlobalChatCardState, recheck: ShipRecheck?)? {
        let state = entry.card.state
        switch state {
        case .pending, .answered: break
        default: return nil
        }
        guard visible, let repoSlug = entry.repoSlug else { return (.superseded, nil) }
        let canSupersede = state.isPending && !shipsInFlight.contains(entry.card.id)
        guard let pullRequest = workspaces.pullRequest(workspaceID: ship.workspaceID, repoSlug: repoSlug, number: ship.number) else {
            return canSupersede ? (.superseded, nil) : nil
        }
        switch pullRequest.status {
        case .merged: return (.shipped, nil)
        case .closed: return (.closed, nil)
        case .open:
            guard let probedHead = pullRequest.headSHA else {
                return canSupersede ? (.superseded, .temporarilyUnavailable(since: .now)) : nil
            }
            if probedHead != ship.headSHA { return Self.settleOnMovedHead(state: state) }
            return canSupersede && binding(for: entry, ship: ship) == nil ? (.superseded, nil) : nil
        }
    }

    /// The terminal's current Ship binding, while it still matches the card: open and passing,
    /// the same pull request in the same repository at the same commit, and the same agent session.
    private func binding(for entry: Entry, ship: GlobalChatShip) -> GlobalWorkspaceAccess.ShipBinding? {
        guard let binding = workspaces.shipBinding(workspaceID: ship.workspaceID, surfaceID: ship.surfaceID),
              binding.isReady, binding.number == ship.number, binding.headSHA == ship.headSHA,
              binding.repoSlug == entry.repoSlug, let bound = entry.boundSession, Self.isSameAgent(binding.session, bound) else { return nil }
        return binding
    }

    /// Offered only for a terminal that reported the pull request, and only while an agent runs there.
    private func offerShip(in workspace: GlobalChatWorkspace) {
        for (surfaceID, binding, probedAt) in workspaces.shipCandidates(workspaceID: workspace.id) {
            let offered = entries.contains { entry in
                guard case let .ship(ship) = entry.card.content,
                      Self.holdsShipOffer(state: entry.card.state, recheck: entry.recheck, probedAt: probedAt) else { return false }
                return ship.workspaceID == workspace.id && entry.repoSlug == binding.repoSlug
                    && ship.number == binding.number && ship.headSHA == binding.headSHA
            }
            if offered { continue }
            let dropped = Self.droppedShipIDs(
                replacedBy: PullRequestKey(workspaceID: workspace.id, repoSlug: binding.repoSlug, number: binding.number),
                among: entries.map { ($0.card, $0.repoSlug) }
            )
            entries.removeAll { dropped.contains($0.card.id) }
            let ship = GlobalChatShip(
                workspaceID: workspace.id, surfaceID: surfaceID, workspaceTitle: workspace.title,
                number: binding.number, label: binding.label, headSHA: binding.headSHA
            )
            entries.append(Entry(card: GlobalChatCard(id: UUID(), date: Date(), content: .ship(ship)), boundSession: binding.session, repoSlug: binding.repoSlug))
        }
    }

    /// The owner pressed Ship. Asks GitHub again off the main thread, then types the merge
    /// request, pinned to the offered repository and commit, only if the pull request is still open
    /// at that commit with every check passed, the terminal still runs the same agent,
    /// `isAuthorized` still holds for whoever pressed it, and `allowsTyping` holds right before
    /// the keystrokes, with nothing awaited in between.
    func ship(
        _ id: UUID, isAuthorized: GlobalChatAuthorization, allowsTyping: @MainActor () -> Bool,
        record: (GlobalChatAction) -> Bool, unrecord: (GlobalChatAction) -> Void
    ) async -> Choice {
        guard !shipsInFlight.contains(id), let entry = entries.first(where: { $0.card.id == id }), entry.card.state.isPending,
              case let .ship(ship) = entry.card.content else { return .stale }
        guard let binding = self.binding(for: entry, ship: ship), let repoSlug = entry.repoSlug else {
            settle(id, as: .superseded)
            return .settled
        }
        shipsInFlight.insert(id)
        defer { shipsInFlight.remove(id) }
        let number = ship.number, headSHA = ship.headSHA, directory = binding.directory
        let verdict = await Task.detached(priority: .userInitiated) {
            GitMetadataProber.shipVerdict(number: number, repoSlug: repoSlug, directory: directory, headSHA: headSHA)
        }.value
        // Only a probe that starts after GitHub answered can be newer than this answer.
        let answeredAt = ContinuousClock.now
        guard await isAuthorized() else { return .stale }
        // Nothing awaits from here to the keystrokes. The card or the terminal may have moved while
        // GitHub answered.
        guard let current = entries.first(where: { $0.card.id == id }), current.card.state.isPending else { return .stale }
        guard verdict == .temporarilyUnavailable || verdict == .headMoved || self.binding(for: current, ship: ship) == binding else {
            // A probe during the press may have seen a draft or another checkout, which reconcile
            // leaves to the press. Hold the offer until a later probe, and keep it refreshed.
            settle(id, as: .superseded)
            if let index = entries.firstIndex(where: { $0.card.id == id }) {
                entries[index].recheck = .temporarilyUnavailable(since: answeredAt)
            }
            workspaces.refreshPullRequest(workspaceID: ship.workspaceID, surfaceID: ship.surfaceID)
            return .settled
        }
        switch verdict {
        case .ready: break
        case .merged, .closed, .temporarilyUnavailable, .headMoved:
            settle(id, as: .superseded)
            if let index = entries.firstIndex(where: { $0.card.id == id }) {
                entries[index].recheck = verdict == .temporarilyUnavailable ? .temporarilyUnavailable(since: answeredAt) : .headMoved
            }
            workspaces.refreshPullRequest(workspaceID: ship.workspaceID, surfaceID: ship.surfaceID)
            return .settled
        case .checksNotPassing:
            settle(id, as: .failed(.checksNotPassing))
            if let index = entries.firstIndex(where: { $0.card.id == id }) { entries[index].recheck = .awaitingProbe }
            return .settled
        case .unverified: settle(id, as: .failed(.unverified)); return .settled
        }
        let reply = String(localized: "global.ship.reply", defaultValue: "Pull request #\(number) passed its checks. Merge it now with: gh pr merge \(number) --repo \(repoSlug) --match-head-commit \(headSHA)")
        guard allowsTyping() else { return .stale }
        guard let prepared = workspaces.prepare(workspaceID: ship.workspaceID, surfaceID: ship.surfaceID, text: reply) else { return .stale }
        let result = Self.submit(prepared, record: record, deliver: workspaces.deliver, unrecord: unrecord)
        if case .sent = result { settle(id, as: .answered(choice: Self.shipChoice)) }
        return result
    }

    private static func isSameAgent(_ lhs: AgentSessionKey, _ rhs: AgentSessionKey) -> Bool {
        lhs.provider == rhs.provider && lhs.sessionId == rhs.sessionId
    }

    /// Question and options as an ask card may show them, or nil when they break a rule: the same
    /// invisible-character, leading-slash and layout checks as task proposals; options that are one
    /// line, start with a letter or digit (so never `/` or `!`, which `prepare` refuses to type),
    /// have no long runs of spaces, and do not mimic one of Ultra's own buttons.
    nonisolated static func validatedAsk(question: String, options: [String]) -> (question: String, options: [String])? {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = options.map { $0.trimmingCharacters(in: .whitespaces) }
        guard !question.isEmpty, question.utf8.count <= maximumQuestionBytes, question.unicodeScalars.first != "/",
              !question.unicodeScalars.contains(where: { GlobalChatController.hidesText($0) && $0 != "\n" && $0 != "\t" }),
              GlobalChatController.showsWhole(question),
              (2...GlobalChatAsk.maximumOptions).contains(options.count), Set(options).count == options.count,
              options.allSatisfy({ option in
                  option.utf8.count <= maximumOptionBytes
                      && option.unicodeScalars.first.map({ $0.properties.isAlphabetic || $0.properties.numericType != nil }) == true
                      && !option.contains(where: \.isNewline)
                      && !option.unicodeScalars.contains(where: GlobalChatController.hidesText)
                      && !hasSpaceRun(option) && GlobalChatController.showsWhole(option)
                      && !isReservedLabel(option)
              }) else { return nil }
        return (question, options)
    }

    private nonisolated static func hasSpaceRun(_ text: String) -> Bool {
        var run = 0
        for character in text {
            run = character.isWhitespace ? run + 1 : 0
            if run > 3 { return true }
        }
        return false
    }

    private nonisolated static func isReservedLabel(_ option: String) -> Bool {
        let key = option.replacingOccurrences(of: "’", with: "'").lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        return reservedLabels.contains(key)
    }

    /// Opens an ask card for an agent's terminal, replacing that terminal's open ask. Refused when
    /// the terminal asked less than a second ago or too many asks are open elsewhere.
    func ask(
        question: String, options: [String], workspaceID: UUID, surfaceID: UUID,
        target: GlobalWorkspaceAccess.AskTarget, session: AgentSessionKey
    ) -> AskResult {
        let now = ContinuousClock.now
        lastAsks = lastAsks.filter { now - $0.value < Self.askInterval }
        guard lastAsks[surfaceID] == nil else { return .tooSoon }
        return withDeferredPersistence {
            supersedeOrphanedAsks()
            func fromTerminal(_ card: GlobalChatCard) -> Bool {
                guard case let .ask(ask) = card.content else { return false }
                return ask.workspaceID == workspaceID && ask.surfaceID == surfaceID
            }
            let openElsewhere = entries.filter { entry in
                guard case .ask = entry.card.content else { return false }
                return entry.card.state.isPending && !fromTerminal(entry.card)
            }
            guard openElsewhere.count < Self.maximumOpenAsks else { return .tooManyOpen }
            lastAsks[surfaceID] = now
            for entry in entries where entry.card.state.isPending && fromTerminal(entry.card) {
                settle(entry.card.id, as: .replaced)
            }
            let earlier = entries.indices.filter { fromTerminal(entries[$0].card) }
            for index in earlier.dropLast(Self.maximumAsksPerTerminal - 1).reversed() { entries.remove(at: index) }
            let id = UUID()
            let ask = GlobalChatAsk(
                workspaceID: workspaceID, surfaceID: surfaceID, workspaceTitle: target.workspaceTitle,
                surfaceTitle: target.surfaceTitle, provider: target.provider, question: question, options: options
            )
            entries.append(Entry(card: GlobalChatCard(id: id, date: Date(), content: .ask(ask)), boundSession: session))
            trim()
            return .opened(id)
        }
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
    func choose(
        _ id: UUID, option: Int, record: (GlobalChatAction) -> Bool, unrecord: (GlobalChatAction) -> Void
    ) -> Choice {
        guard let entry = entries.first(where: { $0.card.id == id }), entry.card.state.isPending,
              case let .ask(ask) = entry.card.content, ask.options.indices.contains(option) else { return .stale }
        let choice = ask.options[option]
        func reject(_ failure: GlobalChatCardFailure) -> Choice {
            settle(id, as: .failed(failure))
            return .settled
        }
        guard let target = workspaces.askTarget(workspaceID: ask.workspaceID, surfaceID: ask.surfaceID) else {
            return reject(.terminalClosed)
        }
        guard let current = target.session, let asked = entry.boundSession, Self.isSameAgent(current, asked) else {
            return reject(.agentChanged)
        }
        guard let prepared = workspaces.prepare(workspaceID: ask.workspaceID, surfaceID: ask.surfaceID, text: choice) else {
            return reject(.notWaiting)
        }
        switch Self.submit(prepared, record: record, deliver: workspaces.deliver, unrecord: unrecord) {
        case .stale: return reject(.notWaiting)
        case .sent:
            settle(id, as: .answered(choice: choice))
            return .sent
        case .storageFailed: return .storageFailed
        case .settled: return .settled
        }
    }

    nonisolated static func submit(
        _ action: GlobalChatAction, record: (GlobalChatAction) -> Bool, deliver: (GlobalChatAction) -> Bool,
        unrecord: (GlobalChatAction) -> Void
    ) -> Choice {
        guard record(action) else { return .storageFailed }
        guard deliver(action) else {
            unrecord(action)
            return .stale
        }
        return .sent
    }

    private func withDeferredPersistence<T>(_ body: () -> T) -> T {
        let wasSuppressed = suppressPersistence
        suppressPersistence = true
        defer {
            suppressPersistence = wasSuppressed
            if !wasSuppressed {
                persistEntries()
            }
        }
        return body()
    }

    private func persistEntries() {
        let persisted = entries.compactMap { entry -> GlobalChatPersistedCard? in
            if let workspaceID = entry.card.target?.workspaceID, isPrivateWorkspace(workspaceID) {
                return nil
            }
            return GlobalChatPersistedCard(
                card: entry.card,
                boundSession: entry.boundSession,
                repoSlug: entry.repoSlug
            )
        }
        store.saveCards(persisted)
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
        case let .ship(ship): ship.workspaceTitle.utf8.count + ship.label.utf8.count + ship.headSHA.utf8.count
        case let .ask(ask):
            ask.question.utf8.count + ask.options.reduce(0) { $0 + $1.utf8.count }
                + ask.workspaceTitle.utf8.count + ask.surfaceTitle.utf8.count
        case .unsupported: 0
        }
        return text + 256
    }
}
