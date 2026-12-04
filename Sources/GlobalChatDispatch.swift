import Foundation

/// What happens to a follow-up Ultra routes to an agent. Ultra reads untrusted text (titles, agent output), so text
/// steering it must not pick where the owner's words go: a message is typed at once only into a terminal the owner
/// pinned, and only the owner's own words are typed. Anything else becomes a Send It card the owner reads first.
nonisolated enum GlobalChatForward {
    struct Target: Hashable {
        let workspaceID: UUID
        let surfaceID: UUID
    }

    enum Decision: Equatable {
        /// Typed into the agent at once.
        case send(String)
        /// Offered as a Send It card naming the target, which the owner reads before anything is typed.
        case card(String, reason: Reason)
        case refuse(Reason)
    }

    enum Reason: Equatable {
        /// The target is not a terminal in the catalog the turn saw, or is outside the attached workspace.
        case unknownTarget
        /// The owner's message carries terminal output, which is never typed into an agent unread.
        case attachedOutput
        /// The owner's message is not something a follow-up may type, such as a slash command.
        case ownerTextUnsendable
        /// Ultra picked the terminal, but the owner neither attached its workspace nor named it.
        case targetNotPinned
    }

    static func decide(
        ownerText: String, hasAttachedOutput: Bool, proposedText: String, targetKnown: Bool, targetPinned: Bool
    ) -> Decision {
        guard targetKnown else { return .refuse(.unknownTarget) }
        if hasAttachedOutput { return .card(proposedText, reason: .attachedOutput) }
        let sendable = GlobalWorkspaceAccess.acceptsFollowUp(ownerText)
        guard targetPinned else { return .card(sendable ? ownerText : proposedText, reason: .targetNotPinned) }
        guard sendable else { return .card(proposedText, reason: .ownerTextUnsendable) }
        return .send(ownerText)
    }

    /// The one agent terminal the owner chose, or nil: the attached workspace when it holds exactly one agent, or
    /// else the single agent terminal the owner's words name, by its workspace's title (when that workspace holds one
    /// agent, or the words also name the terminal) or its own title. `catalog` is the snapshot the turn was sent with.
    static func pinnedTarget(ownerText: String, selectedWorkspace: UUID?, catalog: [GlobalChatWorkspace]) -> Target? {
        func agents(_ workspace: GlobalChatWorkspace) -> [Target] {
            workspace.surfaces.filter { $0.provider != nil }.map { Target(workspaceID: workspace.id, surfaceID: $0.id) }
        }
        if let selectedWorkspace {
            let found = catalog.first { $0.id == selectedWorkspace }.map(agents) ?? []
            return found.count == 1 ? found[0] : nil
        }
        var named = Set<Target>()
        var crowded: [UUID] = []
        for workspace in catalog {
            let terminals = agents(workspace)
            if names(ownerText, workspace.title) {
                if terminals.count == 1 { named.insert(terminals[0]) } else if terminals.count > 1 { crowded.append(workspace.id) }
            }
            for surface in workspace.surfaces where surface.provider != nil && names(ownerText, surface.title) {
                named.insert(Target(workspaceID: workspace.id, surfaceID: surface.id))
            }
        }
        // A named workspace with several agents pins nothing unless the words also name one of its terminals.
        guard named.count == 1, crowded.allSatisfy({ id in named.contains { $0.workspaceID == id } }) else { return nil }
        return named.first
    }

    /// Whether `text` contains `title` as whole words, ignoring case. Titles under 3 characters never count.
    static func names(_ text: String, _ title: String) -> Bool {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title.count >= 3 else { return false }
        var start = text.startIndex
        while let range = text.range(of: title, options: .caseInsensitive, range: start..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            if !(before?.isLetter ?? false) && !(before?.isNumber ?? false)
                && !(after?.isLetter ?? false) && !(after?.isNumber ?? false) { return true }
            start = text.index(after: range.lowerBound)
        }
        return false
    }
}

/// The replies owed for forwarded messages: one per forward, bound to the agent that took it and to events after it.
/// It is posted on that agent's next stop, question or failure, or a note once `limit` passes without one. A newer
/// forward to the same terminal replaces an older one, and a different agent in the pane drops it. While a forwarded
/// turn runs, its terminal is guarded: autopilot leaves its approvals to the owner. Kept in memory only, so quitting
/// Programa drops them.
nonisolated struct GlobalChatRelays<Agent: Equatable> {
    struct Relay: Equatable {
        let id: UUID
        let workspaceID: UUID
        let surfaceID: UUID
        let agent: Agent
        /// The last event before the forward; only later events count.
        let after: Int64
        /// Set once the agent starts working on the message, so an idle report from before that is not its reply.
        var started = false
    }

    static var limit: Duration { .seconds(30 * 60) }
    private(set) var pending: [Relay] = []
    private var guards: [Relay] = []

    mutating func add(id: UUID, workspaceID: UUID, surfaceID: UUID, agent: Agent, after: Int64) {
        let relay = Relay(id: id, workspaceID: workspaceID, surfaceID: surfaceID, agent: agent, after: after)
        pending.removeAll { $0.workspaceID == workspaceID && $0.surfaceID == surfaceID }
        guards.removeAll { $0.workspaceID == workspaceID && $0.surfaceID == surfaceID }
        pending.append(relay)
        guards.append(relay)
    }

    /// The relay event `eventID` answers, removed so it is answered once. `agent` is the agent in the pane now.
    mutating func take(_ kind: GlobalChatEvent.Kind, eventID: Int64, workspaceID: UUID, surfaceID: UUID, agent: Agent?) -> Relay? {
        // A question keeps the guard: that is exactly when autopilot would answer for the owner.
        Self.advance(&guards, kind, eventID: eventID, workspaceID: workspaceID, surfaceID: surfaceID, agent: agent) { relay in
            kind == .failed || (relay.started && kind != .needsInput)
        }
        var answered: Relay?
        Self.advance(&pending, kind, eventID: eventID, workspaceID: workspaceID, surfaceID: surfaceID, agent: agent) { relay in
            guard relay.started || kind == .needsInput || kind == .failed else { return false }
            answered = relay
            return true
        }
        return answered
    }

    /// Applies one event to the entry for its terminal: drops one whose agent is no longer there, marks one started
    /// on `.working`, and removes one `finishes` accepts on any other event.
    private static func advance(
        _ entries: inout [Relay], _ kind: GlobalChatEvent.Kind, eventID: Int64, workspaceID: UUID, surfaceID: UUID,
        agent: Agent?, finishes: (Relay) -> Bool
    ) {
        guard let index = entries.firstIndex(where: { $0.workspaceID == workspaceID && $0.surfaceID == surfaceID }),
              eventID > entries[index].after else { return }
        if kind == .working {
            // A working agent can briefly hide behind a tool it runs, so only a different agent drops it then.
            if let agent, agent != entries[index].agent { entries.remove(at: index) } else { entries[index].started = true }
        } else if agent != entries[index].agent {
            entries.remove(at: index)
        } else if finishes(entries[index]) {
            entries.remove(at: index)
        }
    }

    /// The relay `id` when it is still waiting, removed. Its guard stays, since a lost start report can hide a
    /// running turn, but counts as started so the agent's next finished turn removes it instead of nothing ever.
    mutating func expire(_ id: UUID) -> Relay? {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        if let guarded = guards.firstIndex(where: { $0.id == id }) { guards[guarded].started = true }
        return pending.remove(at: index)
    }

    func isGuarded(workspaceID: UUID, surfaceID: UUID) -> Bool {
        guards.contains { $0.workspaceID == workspaceID && $0.surfaceID == surfaceID }
    }

    /// The owner answered the terminal themselves, so its approvals may go back to autopilot.
    mutating func release(workspaceID: UUID, surfaceID: UUID) {
        guards.removeAll { $0.workspaceID == workspaceID && $0.surfaceID == surfaceID }
    }
}

/// Whether Ultra can trust its history file. History that could not be read or upgraded at launch refuses every
/// request until Programa restarts: answering from it would overwrite the stored conversation or resume a provider
/// session started under older rules. A save that fails later is reported, without refusing anything, until a later
/// save succeeds.
nonisolated struct GlobalChatStorageHealth {
    struct PendingTurn {
        let id: UUID
        let messages: [GlobalChatMessage]
        let previousSessionID: String?
        let previousProviderRevision: UUID
        let sessionID: String?
        let provider: GlobalChatProvider
    }

    private enum State { case healthy, failedAtLaunch, saveFailed([PendingTurn]) }
    private var state: State

    init(failedAtLaunch: Bool = false) {
        state = failedAtLaunch ? .failedAtLaunch : .healthy
    }

    mutating func saveFailed(retaining turn: PendingTurn? = nil) {
        guard !gatesRequests else { return }
        var pending = pendingTurns
        if let turn { pending.append(turn) }
        state = .saveFailed(pending)
    }

    mutating func saveSucceeded() {
        if case .saveFailed = state { state = .healthy }
    }

    var pendingTurns: [PendingTurn] {
        if case let .saveFailed(turns) = state { return turns }
        return []
    }

    var pendingReplies: [GlobalChatMessage] { pendingTurns.flatMap(\.messages) }

    var gatesRequests: Bool {
        if case .failedAtLaunch = state { return true }
        return false
    }

    var issue: GlobalChatIssue? {
        if case .healthy = state { return nil }
        return .storage
    }
}

/// Starts a task's agent in its new workspace's shell.
nonisolated enum GlobalChatTaskLaunch {
    /// The line typed into the shell. The prompt stays in `promptFile`: the shell reads it through a command
    /// substitution inside double quotes, which never parses the text, and deletes the file once read. `--` keeps
    /// a prompt that starts with `-` from reading as an option. Nil for a path the quoting can't hold in every shell.
    static func line(provider: GlobalChatProvider, promptFile: URL) -> String? {
        let path = promptFile.path
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: {
            $0.value < 0x20 || $0.value == 0x7F || "'\\\"$`!".unicodeScalars.contains($0)
        }) else { return nil }
        let quoted = "'\(path)'"
        return "\(provider.rawValue) -- \"$(cat \(quoted) && rm -f \(quoted))\"\n"
    }
}
