import Foundation

/// Offers to resume an agent that stopped at its usage limit. When a turn ends with a limit
/// notice on screen, Ultra shows a card for that terminal; if the owner picks Resume, a minute
/// after the reset Programa types a short continue message into it and says so in the chat.
/// Cards and schedules live in memory only: a restart drops them rather than resuming late.
@MainActor
final class GlobalChatUsageLimits {
    static let shared = GlobalChatUsageLimits()

    private struct Card {
        var action: GlobalChatAction
        /// The agent that hit the limit; the resume goes only to that same session and process.
        let agent: GlobalWorkspaceAccess.AgentBinding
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
    private var cards: [Card] = [] {
        didSet { MobileChatChangeSignal.shared.note(.global) }
    }
    /// Terminals waiting to be read, and whether a hook reported a usage-limit stop for each.
    private var pendingScans: [Target: Bool] = [:]
    /// Notices already offered, by terminal and line, with when they stop counting: a stale
    /// notice still on screen after the resume must not come back as a new card.
    private var seen: [String: Date] = [:]

    private init() {}

    var actions: [GlobalChatAction] { cards.map(\.action) }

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
        guard let limit = cards[index].action.usageLimit, let resetsAt = limit.resetsAt else { return false }
        if limit.resumeAt != nil { return true }
        let deadline = max(resetsAt.addingTimeInterval(60), Date().addingTimeInterval(5))
        cards[index].action.usageLimit?.resumeAt = deadline
        cards[index].timer = Task { [weak self] in
            // Wall-clock deadline in short naps, so a Mac that slept past it resumes on wake.
            while deadline.timeIntervalSinceNow > 0 {
                do { try await Task.sleep(for: .seconds(min(max(deadline.timeIntervalSinceNow, 1), 60))) } catch { return }
            }
            self?.fire(id)
        }
        return true
    }

    func dismiss(_ id: UUID) {
        guard let index = cards.firstIndex(where: { $0.action.id == id }) else { return }
        cards.remove(at: index).timer?.cancel()
    }

    private func scan(_ target: Target) {
        let reportedUsageLimit = pendingScans.removeValue(forKey: target) ?? false
        let now = Date()
        guard let place = workspaces.agentTerminal(workspaceID: target.workspaceID, surfaceID: target.surfaceID), !place.working,
              let agent = workspaces.agentBinding(workspaceID: target.workspaceID, surfaceID: target.surfaceID),
              let provider = agent.provider,
              // Claude Code reports a limit through its StopFailure hook (`error: rate_limit`), so its
              // screen counts only then; Codex has no such hook, so any of its turn ends does.
              provider != .claude || reportedUsageLimit,
              let terminal = workspaces.terminal(workspaceID: target.workspaceID, surfaceID: target.surfaceID),
              let notice = UsageLimitNotice.find(in: terminal.text, now: now, timeZone: .current) else { return }
        seen = seen.filter { $0.value > now }
        let key = "\(target.surfaceID.uuidString)\n\(notice.line)"
        guard seen[key] == nil else { return }
        // A dated reset long past is old scrollback, not a new stop.
        if let resetsAt = notice.resetsAt, resetsAt < now.addingTimeInterval(-600) { return }
        let existing = cards.firstIndex { $0.action.workspaceID == target.workspaceID && $0.action.surfaceID == target.surfaceID }
        if let existing {
            guard cards[existing].action.usageLimit?.resumeAt == nil else { return }
            cards.remove(at: existing)
        }
        if cards.count >= Self.maximumCards { evictOne() }
        seen[key] = max(notice.resetsAt ?? now, now).addingTimeInterval(6 * 3_600)
        if seen.count > Self.maximumSeen, let oldest = seen.min(by: { $0.value < $1.value })?.key {
            seen.removeValue(forKey: oldest)
        }
        cards.append(Card(action: GlobalChatAction(
            id: UUID(), workspaceID: target.workspaceID, surfaceID: target.surfaceID,
            workspaceTitle: place.workspaceTitle, surfaceTitle: place.surfaceTitle, text: Self.continueText,
            usageLimit: GlobalChatUsageLimit(
                resetsAt: notice.resetsAt, provider: provider, notice: String(decoding: notice.line.utf8.prefix(300), as: UTF8.self)
            )
        ), agent: agent, notice: notice.line))
    }

    /// Drops the oldest offer; a scheduled resume goes only when every card is scheduled, and the
    /// chat says it was cancelled.
    private func evictOne() {
        let index = cards.firstIndex { $0.action.usageLimit?.resumeAt == nil } ?? cards.startIndex
        let card = cards.remove(at: index)
        guard let timer = card.timer else { return }
        timer.cancel()
        let action = card.action
        GlobalChatController.shared.noteUsageLimitOutcome(
            String(localized: "global.limit.evicted", defaultValue: "I cancelled the resume for \(action.surfaceTitle) in \(action.workspaceTitle): too many agents are waiting on usage limits."),
            workspaceID: action.workspaceID, surfaceID: action.surfaceID
        )
    }

    private func fire(_ id: UUID) {
        guard let index = cards.firstIndex(where: { $0.action.id == id }) else { return }
        let card = cards.remove(at: index)
        let action = card.action
        let text: String
        if let place = workspaces.agentTerminal(workspaceID: action.workspaceID, surfaceID: action.surfaceID) {
            // The owner approved this hours ago, so everything is checked again now: the same agent
            // process, its limit notice still the last thing it printed, and nothing on screen that
            // Enter would choose instead of sending the message.
            let screen = workspaces.terminal(workspaceID: action.workspaceID, surfaceID: action.surfaceID)?.text
            if card.workedSince || place.working {
                text = String(localized: "global.limit.skipped.working", defaultValue: "\(place.surfaceTitle) in \(place.workspaceTitle) was already working again, so I didn’t resume it.")
            } else if workspaces.agentBinding(workspaceID: action.workspaceID, surfaceID: action.surfaceID) != card.agent {
                text = String(localized: "global.limit.skipped.agent", defaultValue: "I didn’t resume \(place.surfaceTitle) in \(place.workspaceTitle): a different agent is running there now.")
            } else if let screen, UsageLimitNotice.find(in: screen, now: Date(), timeZone: .current)?.line != card.notice {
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
        GlobalChatController.shared.noteUsageLimitOutcome(text, workspaceID: action.workspaceID, surfaceID: action.surfaceID)
    }
}
