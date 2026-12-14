import Foundation

/// Offers to resume an agent that stopped at its usage limit. When a turn ends with a limit
/// notice on screen, Ultra shows a card for that terminal; if the owner picks Resume, a minute
/// after the reset Programa types a short continue message into it and says so in the chat.
/// Scheduled resumes for non-private workspaces persist across restarts via
/// `GlobalChatPendingStateStore`; on load, future resumes for live terminals are re-scheduled
/// while expired or missing-target resumes are pruned.
@MainActor
final class GlobalChatUsageLimits {
    static let shared = GlobalChatUsageLimits()

    struct ReconcileResult: Equatable {
        var rescheduledIDs: [UUID] = []
        var expiredIDs: [UUID] = []
        var missingTargetIDs: [UUID] = []
        var privateRemovedIDs: [UUID] = []
    }

    private struct Card {
        var action: GlobalChatAction
        /// The live agent process that hit the limit; non-nil during the same app session.
        let agent: GlobalWorkspaceAccess.AgentBinding?
        /// The hook session persisted across restarts so restored resumes still target the same agent.
        let boundSession: AgentSessionKey?
        /// The notice line as found; the resume needs it still on screen.
        let notice: String
        var timer: Task<Void, Never>?
        /// The agent reported work after the card appeared, so it is no longer stopped at the limit.
        var workedSince = false
    }

    private struct Target: Hashable {
        let workspaceID: UUID
        let surfaceID: UUID
    }

    private static let continueText = "continue"
    private static let maximumCards = 16
    private static let maximumSeen = 64
    private let workspaces = GlobalWorkspaceAccess.shared
    private let store: GlobalChatPendingStateStore
    private let isPrivateWorkspace: @MainActor (UUID) -> Bool
    private let now: @Sendable () -> Date
    private let onOutcome: @MainActor (String, UUID, UUID) -> Void
    private var cards: [Card] = [] {
        didSet { MobileChatChangeSignal.shared.note(.global) }
    }
    /// Terminals waiting to be read, and whether a hook reported a usage-limit stop for each.
    private var pendingScans: [Target: Bool] = [:]
    /// Notices already offered, by terminal and line, with when they stop counting: a stale
    /// notice still on screen after the resume must not come back as a new card.
    private var seen: [String: Date] = [:]

    init(
        store: GlobalChatPendingStateStore = .shared,
        isPrivateWorkspace: (@MainActor (UUID) -> Bool)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        onOutcome: (@MainActor (String, UUID, UUID) -> Void)? = nil
    ) {
        self.store = store
        self.isPrivateWorkspace = isPrivateWorkspace ?? { GlobalWorkspaceAccess.shared.isPrivate(workspaceID: $0) }
        self.now = now
        self.onOutcome = onOutcome ?? { text, workspaceID, surfaceID in
            GlobalChatController.shared.noteUsageLimitOutcome(text, workspaceID: workspaceID, surfaceID: surfaceID)
        }
        let persisted = store.loadUsageLimits()
        var droppedPrivate = false
        let currentTime = now()
        self.cards = persisted.compactMap { entry in
            if self.isPrivateWorkspace(entry.workspaceID) {
                droppedPrivate = true
                return nil
            }
            var action = entry.action
            action.usageLimit = GlobalChatUsageLimit(
                resetsAt: action.usageLimit?.resetsAt,
                provider: entry.provider,
                notice: action.usageLimit?.notice ?? entry.notice,
                resumeAt: entry.resumeAt
            )
            let key = "\(entry.surfaceID.uuidString)\n\(entry.notice)"
            self.seen[key] = max(entry.resumeAt, currentTime).addingTimeInterval(6 * 3_600)
            return Card(
                action: action,
                agent: nil,
                boundSession: entry.boundSession,
                notice: entry.notice,
                timer: nil,
                workedSince: false
            )
        }
        if droppedPrivate {
            persistResumes()
        }
    }

    var actions: [GlobalChatAction] { cards.map(\.action) }

    func hasActiveTimer(for id: UUID) -> Bool {
        cards.first(where: { $0.action.id == id })?.timer != nil
    }

    func cancelAllTimers() {
        for index in cards.indices {
            cards[index].timer?.cancel()
            cards[index].timer = nil
        }
    }

    /// Registers a usage-limit offer or pre-scheduled resume for a non-private workspace.
    /// Returns false when the workspace is private or the terminal already has a scheduled resume.
    @discardableResult
    func registerOffer(
        action: GlobalChatAction,
        notice: String,
        agent: GlobalWorkspaceAccess.AgentBinding? = nil,
        boundSession: AgentSessionKey? = nil
    ) -> Bool {
        guard !isPrivateWorkspace(action.workspaceID) else { return false }
        if let existing = cards.firstIndex(where: { $0.action.workspaceID == action.workspaceID && $0.action.surfaceID == action.surfaceID }) {
            guard cards[existing].action.usageLimit?.resumeAt == nil else { return false }
            cards.remove(at: existing)
        }
        if cards.count >= Self.maximumCards { evictOne() }
        var card = Card(
            action: action,
            agent: agent,
            boundSession: boundSession ?? agent?.sessionKey,
            notice: notice
        )
        if let resumeAt = action.usageLimit?.resumeAt, resumeAt > now() {
            card.timer = scheduleTimer(for: action.id, deadline: resumeAt)
        }
        cards.append(card)
        if action.usageLimit?.resumeAt != nil {
            persistResumes()
        }
        return true
    }

    /// Reconciles loaded and active usage-limit resumes against live workspaces and surfaces:
    /// - Removes entries belonging to private workspaces or vanished terminals.
    /// - Prunes restored resumes whose `resumeAt` has already passed.
    /// - Re-schedules timers for restored resumes whose `resumeAt` is still in the future.
    @discardableResult
    func reconcile(_ current: [GlobalChatWorkspace], now overrideNow: Date? = nil) -> ReconcileResult {
        let currentTime = overrideNow ?? now()
        let liveSurfaces = Dictionary(
            current.map { ($0.id, Set($0.surfaces.map(\.id))) },
            uniquingKeysWith: { first, _ in first }
        )
        var result = ReconcileResult()
        var surviving: [Card] = []
        var mutated = false
        for var card in cards {
            let workspaceID = card.action.workspaceID
            let surfaceID = card.action.surfaceID
            if isPrivateWorkspace(workspaceID) {
                card.timer?.cancel()
                result.privateRemovedIDs.append(card.action.id)
                mutated = true
                continue
            }
            guard liveSurfaces[workspaceID]?.contains(surfaceID) == true else {
                card.timer?.cancel()
                result.missingTargetIDs.append(card.action.id)
                mutated = true
                continue
            }
            if let resumeAt = card.action.usageLimit?.resumeAt, card.timer == nil {
                if resumeAt <= currentTime {
                    result.expiredIDs.append(card.action.id)
                    mutated = true
                    continue
                }
                card.timer = scheduleTimer(for: card.action.id, deadline: resumeAt)
                result.rescheduledIDs.append(card.action.id)
                mutated = true
            }
            surviving.append(card)
        }
        if mutated {
            cards = surviving
        }
        persistResumes()
        return result
    }

    /// Removes all usage-limit offers and scheduled resumes belonging to a private workspace.
    func purgePrivateWorkspace(_ workspaceID: UUID) {
        let hadMatching = cards.contains { $0.action.workspaceID == workspaceID }
        if hadMatching {
            for card in cards where card.action.workspaceID == workspaceID {
                card.timer?.cancel()
            }
            cards.removeAll { $0.action.workspaceID == workspaceID }
        }
        store.purgeWorkspace(workspaceID)
        persistResumes()
    }

    /// Called for every hook report on a terminal. A turn end schedules a read of its screen.
    func noteHook(
        workspaceID: UUID, surfaceID: UUID, eventType: String?, stopReason: AgentStopReason?,
        state: AgentActivityState?, previous: AgentActivityState?
    ) {
        if state == .working {
            for index in cards.indices where cards[index].action.workspaceID == workspaceID && cards[index].action.surfaceID == surfaceID {
                cards[index].workedSince = true
            }
        }
        let ended = switch eventType {
        case "turn.aborted", "turn.completed": true
        case nil: state == .idle && previous == .working
        default: false
        }
        guard ended else { return }
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        let usageLimit = eventType == "turn.aborted" && stopReason == .usageLimit
        let pending = pendingScans[target]
        pendingScans[target] = (pending ?? false) || usageLimit
        guard pending == nil else { return }
        // The hook can run before the agent has drawn its notice.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_500))
            self?.scan(target)
        }
    }

    /// Schedules the resume. Nil when `id` is not a usage-limit card; false when it cannot be resumed.
    func resume(_ id: UUID) -> Bool? {
        guard let index = cards.firstIndex(where: { $0.action.id == id }) else { return nil }
        guard !isPrivateWorkspace(cards[index].action.workspaceID) else {
            dismiss(id)
            return false
        }
        guard let limit = cards[index].action.usageLimit, let resetsAt = limit.resetsAt else { return false }
        if limit.resumeAt != nil {
            if cards[index].timer == nil, let resumeAt = limit.resumeAt, resumeAt > now() {
                cards[index].timer = scheduleTimer(for: id, deadline: resumeAt)
            }
            return true
        }
        let deadline = max(resetsAt.addingTimeInterval(60), now().addingTimeInterval(5))
        cards[index].action.usageLimit?.resumeAt = deadline
        cards[index].timer = scheduleTimer(for: id, deadline: deadline)
        persistResumes()
        return true
    }

    func dismiss(_ id: UUID) {
        guard let index = cards.firstIndex(where: { $0.action.id == id }) else { return }
        cards.remove(at: index).timer?.cancel()
        persistResumes()
    }

    private func scheduleTimer(for id: UUID, deadline: Date) -> Task<Void, Never> {
        let nowProvider = self.now
        return Task { [weak self] in
            // Wall-clock deadline in short naps, so a Mac that slept past it resumes on wake.
            while deadline.timeIntervalSince(nowProvider()) > 0 {
                let remaining = deadline.timeIntervalSince(nowProvider())
                do { try await Task.sleep(for: .seconds(min(max(remaining, 1), 60))) } catch { return }
            }
            self?.fire(id)
        }
    }

    private func persistResumes() {
        let resumes: [GlobalChatPersistedUsageLimitResume] = cards.compactMap { card in
            guard !isPrivateWorkspace(card.action.workspaceID),
                  let limit = card.action.usageLimit,
                  let resumeAt = limit.resumeAt else { return nil }
            return GlobalChatPersistedUsageLimitResume(
                workspaceID: card.action.workspaceID,
                surfaceID: card.action.surfaceID,
                action: card.action,
                resumeAt: resumeAt,
                provider: limit.provider,
                notice: card.notice,
                boundSession: card.boundSession
            )
        }
        store.saveUsageLimits(resumes)
    }

    private func scan(_ target: Target) {
        let reportedUsageLimit = pendingScans.removeValue(forKey: target) ?? false
        guard !isPrivateWorkspace(target.workspaceID) else { return }
        let currentTime = now()
        guard let place = workspaces.agentTerminal(workspaceID: target.workspaceID, surfaceID: target.surfaceID), !place.working,
              let agent = workspaces.agentBinding(workspaceID: target.workspaceID, surfaceID: target.surfaceID),
              let provider = agent.provider,
              // Claude Code reports a limit through its StopFailure hook (`error: rate_limit`), so its
              // screen counts only then; Codex has no such hook, so any of its turn ends does.
              provider != .claude || reportedUsageLimit,
              let terminal = workspaces.terminal(workspaceID: target.workspaceID, surfaceID: target.surfaceID),
              let notice = UsageLimitNotice.find(in: terminal.text, now: currentTime, timeZone: .current) else { return }
        seen = seen.filter { $0.value > currentTime }
        let key = "\(target.surfaceID.uuidString)\n\(notice.line)"
        guard seen[key] == nil else { return }
        // A dated reset long past is old scrollback, not a new stop.
        if let resetsAt = notice.resetsAt, resetsAt < currentTime.addingTimeInterval(-600) { return }
        let existing = cards.firstIndex { $0.action.workspaceID == target.workspaceID && $0.action.surfaceID == target.surfaceID }
        if let existing {
            guard cards[existing].action.usageLimit?.resumeAt == nil else { return }
            cards.remove(at: existing)
        }
        if cards.count >= Self.maximumCards { evictOne() }
        seen[key] = max(notice.resetsAt ?? currentTime, currentTime).addingTimeInterval(6 * 3_600)
        if seen.count > Self.maximumSeen, let oldest = seen.min(by: { $0.value < $1.value })?.key {
            seen.removeValue(forKey: oldest)
        }
        cards.append(Card(action: GlobalChatAction(
            id: UUID(), workspaceID: target.workspaceID, surfaceID: target.surfaceID,
            workspaceTitle: place.workspaceTitle, surfaceTitle: place.surfaceTitle, text: Self.continueText,
            usageLimit: GlobalChatUsageLimit(
                resetsAt: notice.resetsAt, provider: provider, notice: String(decoding: notice.line.utf8.prefix(300), as: UTF8.self)
            )
        ), agent: agent, boundSession: agent.sessionKey, notice: notice.line))
    }

    /// Drops the oldest offer; a scheduled resume goes only when every card is scheduled, and the
    /// chat says it was cancelled.
    private func evictOne() {
        let index = cards.firstIndex { $0.action.usageLimit?.resumeAt == nil } ?? cards.startIndex
        let card = cards.remove(at: index)
        persistResumes()
        guard let timer = card.timer else { return }
        timer.cancel()
        let action = card.action
        onOutcome(
            String(localized: "global.limit.evicted", defaultValue: "I cancelled the resume for \(action.surfaceTitle) in \(action.workspaceTitle): too many agents are waiting on usage limits."),
            action.workspaceID,
            action.surfaceID
        )
    }

    private func matchesExpectedAgent(_ card: Card, current: GlobalWorkspaceAccess.AgentBinding?) -> Bool {
        if let expectedAgent = card.agent {
            return current == expectedAgent
        }
        guard let current, current.provider == card.action.usageLimit?.provider else {
            return false
        }
        if let expectedSessionID = card.boundSession?.sessionId, !expectedSessionID.isEmpty {
            return current.sessionKey.sessionId == expectedSessionID
        }
        return true
    }

    private func fire(_ id: UUID) {
        guard let index = cards.firstIndex(where: { $0.action.id == id }) else { return }
        let card = cards.remove(at: index)
        persistResumes()
        let action = card.action
        let text: String
        if let place = workspaces.agentTerminal(workspaceID: action.workspaceID, surfaceID: action.surfaceID) {
            // The owner approved this hours ago, so everything is checked again now: the same agent
            // process/session, its limit notice still the last thing it printed, and nothing on screen
            // that Enter would choose instead of sending the message.
            let screen = workspaces.terminal(workspaceID: action.workspaceID, surfaceID: action.surfaceID)?.text
            let currentAgent = workspaces.agentBinding(workspaceID: action.workspaceID, surfaceID: action.surfaceID)
            if card.workedSince || place.working {
                text = String(localized: "global.limit.skipped.working", defaultValue: "\(place.surfaceTitle) in \(place.workspaceTitle) was already working again, so I didn’t resume it.")
            } else if !matchesExpectedAgent(card, current: currentAgent) {
                text = String(localized: "global.limit.skipped.agent", defaultValue: "I didn’t resume \(place.surfaceTitle) in \(place.workspaceTitle): a different agent is running there now.")
            } else if let screen, UsageLimitNotice.find(in: screen, now: now(), timeZone: .current)?.line != card.notice {
                text = String(localized: "global.limit.skipped.notice", defaultValue: "I didn’t resume \(place.surfaceTitle) in \(place.workspaceTitle): its limit notice is gone.")
            } else if let screen, !UsageLimitNotice.blocksTyping(screen),
                      let prepared = workspaces.prepare(workspaceID: action.workspaceID, surfaceID: action.surfaceID, text: Self.continueText),
                      workspaces.deliver(prepared) {
                text = String(localized: "global.limit.resumed", defaultValue: "Its usage limit reset, so I told \(place.surfaceTitle) in \(place.workspaceTitle) to continue.")
            } else {
                text = String(localized: "global.limit.skipped.busy", defaultValue: "I didn’t resume \(place.surfaceTitle) in \(place.workspaceTitle): it wasn’t waiting for a message.")
            }
        } else {
            text = String(localized: "global.limit.skipped.closed", defaultValue: "I didn’t resume \(action.surfaceTitle) in \(action.workspaceTitle): its terminal is closed.")
        }
        onOutcome(text, action.workspaceID, action.surfaceID)
    }
}
