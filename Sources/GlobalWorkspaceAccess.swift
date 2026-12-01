import Darwin
import Foundation

@MainActor
final class GlobalWorkspaceAccess {
    static let shared = GlobalWorkspaceAccess()

    private struct Target: Hashable {
        let workspaceID: UUID
        let surfaceID: UUID
    }

    private struct Prompt {
        let value: GlobalChatPrompt
        let session: AgentSessionKey
        let shownSince: TimeInterval
    }

    fileprivate struct ProcessIdentity: Equatable {
        let pid: pid_t
        let group: UInt32
        let terminal: UInt32
        let startedSeconds: UInt64
        let startedMicroseconds: UInt64
    }

    /// The agent running in a terminal: its hook session and its foreground process, start time
    /// included, so a restarted or different agent never matches.
    struct AgentBinding: Equatable {
        fileprivate let session: AgentSessionKey
        fileprivate let process: ProcessIdentity

        var provider: GlobalChatProvider? { session.provider == "codex" ? .codex : session.provider == "claude-code" ? .claude : nil }
    }

    private struct RunnableAgent: Equatable {
        let session: AgentSessionKey
        let process: ProcessIdentity
        let fingerprint: String
    }

    private struct Lease {
        let action: GlobalChatAction
        let agent: RunnableAgent
        let expiry: ContinuousClock.Instant
    }

    private static let maximumEvents = 64
    private static let privateWorkspaceKey = "globalChat.privateWorkspaceReferences"
    private var journal: [GlobalChatEvent] = []
    private var sequence = Int64(Date().timeIntervalSince1970 * 1_000_000)
    private var prompts: [Target: Prompt] = [:]
    private var hookSessions: [Target: AgentSessionKey] = [:]
    private var leases: [UUID: Lease] = [:]

    private init() {}

    func markPrivate(_ workspace: Workspace) {
        let references = UserDefaults.standard.stringArray(forKey: Self.privateWorkspaceKey) ?? []
        let reference = workspace.referenceID.uuidString
        guard !references.contains(reference) else { return }
        UserDefaults.standard.set(references + [reference], forKey: Self.privateWorkspaceKey)
    }

    private func isPrivate(_ workspace: Workspace) -> Bool {
        UserDefaults.standard.stringArray(forKey: Self.privateWorkspaceKey)?.contains(workspace.referenceID.uuidString) == true
    }

    func snapshot() -> [GlobalChatWorkspace] {
        guard let delegate = AppDelegate.shared else { return [] }
        let windows = delegate.listMainWindowSummaries().sorted {
            if $0.isKeyWindow != $1.isKeyWindow { return $0.isKeyWindow }
            if $0.isVisible != $1.isVisible { return $0.isVisible }
            return $0.windowId.uuidString < $1.windowId.uuidString
        }
        var livePrompts = Set<Target>()
        var liveTargets = Set<Target>()
        var seenWorkspaces = Set<UUID>()
        let workspaces = windows
            .compactMap { delegate.tabManagerFor(windowId: $0.windowId) }
            .flatMap(\.tabs)
            .filter { !$0.isWorktreeFolder && !isPrivate($0) && seenWorkspaces.insert($0.id).inserted }
            .map { workspace in
                let surfaces = TerminalController.shared.orderedPanels(in: workspace).compactMap { panel -> GlobalChatSurface? in
                    guard let terminal = panel as? TerminalPanel else { return nil }
                    let target = Target(workspaceID: workspace.id, surfaceID: terminal.id)
                    liveTargets.insert(target)
                    let presence = workspace.panelAgentPresence[terminal.id]
                    let prompt = activePrompt(for: target, panel: terminal, presence: presence)
                    if prompt != nil { livePrompts.insert(target) }
                    return GlobalChatSurface(
                        id: terminal.id,
                        title: title(terminal, in: workspace),
                        provider: provider(for: hookSession(for: target, presence: presence)?.provider ?? presence?.inferredAgent),
                        activity: activity(presence, prompt: prompt),
                        prompt: prompt
                    )
                }
                let ready = workspace.sidebarPullRequestsInDisplayOrder().first { $0.status == .open && $0.checks == .pass }
                return GlobalChatWorkspace(
                    id: workspace.id, title: bounded(workspace.title, bytes: 256), surfaces: surfaces,
                    readyPullRequest: ready.map { pullRequest in
                        GlobalChatPullRequest(
                            number: pullRequest.number, label: bounded(pullRequest.label, bytes: 64),
                            surfaceID: surfaces.first { workspace.panelPullRequests[$0.id] == pullRequest }?.id
                        )
                    }
                )
            }
        prompts = prompts.filter { livePrompts.contains($0.key) }
        hookSessions = hookSessions.filter { liveTargets.contains($0.key) }
        return workspaces
    }

    func terminal(workspaceID: UUID, surfaceID: UUID) -> GlobalChatTerminal? {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard let (workspace, panel) = resolve(target),
              panel.surface.activePromptHold()?.kind != .auth,
              panel.programStatus.root?.kind != .auth,
              let text = TerminalController.shared.readTerminalText(terminalPanel: panel) else { return nil }
        return GlobalChatTerminal(
            workspaceID: workspaceID, surfaceID: surfaceID,
            title: title(panel, in: workspace), text: String(decoding: text.utf8.suffix(12 * 1024), as: UTF8.self)
        )
    }

    /// A terminal Ultra may act on, named, and whether its agent is working; nil once it is gone.
    func agentTerminal(workspaceID: UUID, surfaceID: UUID) -> (workspaceTitle: String, surfaceTitle: String, working: Bool)? {
        guard let (workspace, panel) = resolve(Target(workspaceID: workspaceID, surfaceID: surfaceID)) else { return nil }
        let presence = workspace.panelAgentPresence[panel.id]
        return (bounded(workspace.title, bytes: 256), title(panel, in: workspace), (presence?.route?.state ?? presence?.state) == .working)
    }

    func agentBinding(workspaceID: UUID, surfaceID: UUID) -> AgentBinding? {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard let (workspace, panel) = resolve(target),
              let session = hookSession(for: target, presence: workspace.panelAgentPresence[panel.id]),
              let provider = provider(for: session.provider), session.sessionId?.isEmpty == false,
              let pid = session.pid, pid > 1, let handle = panel.surface.surface,
              let childPID = SessionWALStore.resolveSurfaceIdentity(surface: handle).childPID,
              let process = foregroundProcess(pid: pid, terminalChild: childPID, provider: provider) else { return nil }
        return AgentBinding(session: session, process: process)
    }

    func prepare(workspaceID: UUID, surfaceID: UUID, text: String) -> GlobalChatAction? {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.utf8.count <= 4 * 1024,
              !input.hasPrefix("/"), !input.hasPrefix("!"),
              !input.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }),
              let (workspace, panel) = resolve(target),
              let agent = runnableAgent(in: workspace, panel: panel) else { return nil }
        let action = GlobalChatAction(
            id: UUID(), workspaceID: workspaceID, surfaceID: surfaceID,
            workspaceTitle: bounded(workspace.title, bytes: 256), surfaceTitle: title(panel, in: workspace), text: input
        )
        let now = ContinuousClock.now
        leases = leases.filter { $0.value.expiry > now }
        if leases.count >= 16, let oldest = leases.min(by: { $0.value.expiry < $1.value.expiry })?.key {
            leases.removeValue(forKey: oldest)
        }
        leases[action.id] = Lease(action: action, agent: agent, expiry: now + .seconds(90))
        return action
    }

    func deliver(_ action: GlobalChatAction) -> Bool {
        guard let lease = leases.removeValue(forKey: action.id), lease.expiry > .now,
              lease.action.workspaceID == action.workspaceID, lease.action.surfaceID == action.surfaceID,
              lease.action.text == action.text else { return false }
        let target = Target(workspaceID: action.workspaceID, surfaceID: action.surfaceID)
        guard let (workspace, panel) = resolve(target),
              runnableAgent(in: workspace, panel: panel) == lease.agent,
              panel.surface.isKnownNamedKey("enter") else { return false }

        panel.surface.sendPaste(lease.action.text)
        guard let current = runnableAgent(in: workspace, panel: panel),
              current.session == lease.agent.session, current.process == lease.agent.process else { return false }
        let submitted = panel.surface.sendNamedKey("enter")
        if submitted {
            TerminalController.shared.v2NoteSocketSubmit(text: "", keys: ["enter"], terminalPanel: panel)
            panel.surface.forceRefresh(reason: "globalChat.followUp")
        }
        return submitted
    }

    /// Answers an agent's approval prompt with the menu's own allow-once shortcut, so the answer
    /// does not depend on where the highlight sits: `y` in Codex, `1` in Claude Code. Escape
    /// declines in both. Other agents are answered in their terminal.
    func answer(promptID: UUID, allow: Bool) -> Bool {
        guard let (target, stored) = prompts.first(where: { $0.value.value.id == promptID }).map({ ($0.key, $0.value) }),
              let (workspace, panel) = resolve(target),
              let prompt = activePrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id]),
              prompt.kind == .permission else { return false }
        let sent: Bool
        let keys: [String]
        if allow {
            let shortcut: String
            switch stored.session.provider {
            case "codex": shortcut = "y"
            case "claude-code": shortcut = "1"
            default: return false
            }
            sent = panel.surface.sendInput(shortcut)
            keys = [shortcut]
        } else {
            sent = panel.surface.isKnownNamedKey("escape") && panel.surface.sendNamedKey("escape")
            keys = ["escape"]
        }
        guard sent else { return false }
        TerminalController.shared.v2NoteSocketSubmit(text: "", keys: keys, terminalPanel: panel)
        panel.surface.forceRefresh(reason: "globalChat.answer")
        return true
    }

    /// Whether this exact prompt is still the one showing in its terminal.
    func isLive(promptID: UUID) -> Bool {
        guard let target = prompts.first(where: { $0.value.value.id == promptID })?.key,
              let (workspace, panel) = resolve(target) else { return false }
        return activePrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id])?.id == promptID
    }

    func events() -> [GlobalChatEvent] {
        journal.filter { event in
            guard event.kind == .needsInput else { return true }
            let target = Target(workspaceID: event.workspaceID, surfaceID: event.surfaceID)
            guard let (workspace, panel) = resolve(target) else { return false }
            return activePrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id]) != nil
        }
    }

    func notePrompt(workspace: Workspace, surfaceID: UUID, kind: String?, session: AgentSessionKey, text: String) {
        guard !isPrivate(workspace) else { return }
        let target = Target(workspaceID: workspace.id, surfaceID: surfaceID)
        remember(session, for: target)
        guard let kind, let valueKind = GlobalChatPrompt.Kind(rawValue: kind),
              let panel = workspace.panels[surfaceID] as? TerminalPanel,
              case .promptShowing(let showing, let since, _, .agent) = panel.surface.draftGate,
              showing?.rawValue == kind,
              let currentSession = hookSession(for: target, presence: workspace.panelAgentPresence[surfaceID]),
              currentSession.provider == session.provider, currentSession.sessionId == session.sessionId else { return }
        let normalized = bounded(text, bytes: 4096)
        if let current = prompts[target], current.session == currentSession, current.shownSince == since,
           current.value.kind == valueKind, current.value.text == normalized { return }
        let replacedOpenPrompt = prompts[target].map { $0.shownSince == since && $0.session == currentSession } ?? false
        prompts[target] = Prompt(
            value: GlobalChatPrompt(id: UUID(), kind: valueKind, text: normalized), session: currentSession, shownSince: since
        )
        journal.removeAll { $0.kind == .needsInput && $0.workspaceID == workspace.id && $0.surfaceID == surfaceID }
        append(.needsInput, workspace: workspace, panel: panel)
        // A second permission report while the first menu is still up would leave the judged text
        // and the menu on screen out of step, so only a prompt that opened fresh is considered.
        if valueKind == .permission, !replacedOpenPrompt, let stored = prompts[target] {
            GlobalChatAutopilot.shared.consider(
                promptID: stored.value.id, text: normalized, agent: currentSession.provider,
                workspaceID: workspace.id, surfaceID: surfaceID
            )
        }
        if prompts.count > Self.maximumEvents {
            let retained = Set(journal.lazy.filter { $0.kind == .needsInput }.map {
                Target(workspaceID: $0.workspaceID, surfaceID: $0.surfaceID)
            })
            prompts = prompts.filter { retained.contains($0.key) }
        }
    }

    func noteHookChange(
        workspace: Workspace, surfaceID: UUID, previous: AgentActivityState?, session: AgentSessionKey?, eventType: String? = nil,
        stopReason: AgentStopReason? = nil
    ) {
        guard !isPrivate(workspace) else { return }
        let target = Target(workspaceID: workspace.id, surfaceID: surfaceID)
        guard let panel = workspace.panels[surfaceID] as? TerminalPanel else { return }
        if eventType == "session.exited" { hookSessions.removeValue(forKey: target) }
        else if let session { remember(session, for: target) }
        let presence = workspace.panelAgentPresence[surfaceID]
        if activePrompt(for: target, panel: panel, presence: presence) == nil {
            prompts.removeValue(forKey: target)
        }
        GlobalChatUsageLimits.shared.noteHook(
            workspaceID: workspace.id, surfaceID: surfaceID,
            eventType: eventType, stopReason: stopReason, state: presence?.route?.state ?? presence?.state, previous: previous
        )
        switch eventType {
        case "turn.completed": append(.completed, workspace: workspace, panel: panel)
        case "turn.aborted": append(.failed, workspace: workspace, panel: panel)
        default:
            guard let state = presence?.route?.state ?? presence?.state, state != previous else { return }
            switch state {
            case .working: append(.working, workspace: workspace, panel: panel)
            case .idle: append(previous == .working ? .completed : .idle, workspace: workspace, panel: panel)
            case .blocked: break
            }
        }
    }

    private func append(_ kind: GlobalChatEvent.Kind, workspace: Workspace, panel: TerminalPanel) {
        if journal.last(where: { $0.workspaceID == workspace.id && $0.surfaceID == panel.id })?.kind == kind { return }
        sequence += 1
        journal.append(GlobalChatEvent(
            id: sequence, kind: kind, date: Date(), workspaceID: workspace.id, surfaceID: panel.id,
            workspaceTitle: bounded(workspace.title, bytes: 256), surfaceTitle: title(panel, in: workspace), text: nil
        ))
        if journal.count > Self.maximumEvents { journal.removeFirst(journal.count - Self.maximumEvents) }
    }

    private func resolve(_ target: Target) -> (Workspace, TerminalPanel)? {
        guard let workspace = AppDelegate.shared?.workspaceFor(tabId: target.workspaceID), !workspace.isWorktreeFolder, !isPrivate(workspace),
              let panel = workspace.panels[target.surfaceID] as? TerminalPanel,
              panel.workspaceId == target.workspaceID else { return nil }
        return (workspace, panel)
    }

    /// What Ultra may say about a terminal. A hook's "blocked" alone can come from a background
    /// subagent, an idle reminder or a run that already ended, so it counts only while a verified
    /// prompt is up (or the program itself reports it). An agent whose process is gone, or a
    /// non-idle report silent for ten minutes, says nothing rather than something stale.
    private func activity(_ presence: AgentPresence?, prompt: GlobalChatPrompt?) -> MobileChatWorkspace.Activity? {
        guard let presence else { return nil }
        if let pid = presence.sessionKey?.pid, pid > 0, kill(pid, 0) != 0, errno == ESRCH { return nil }
        if presence.isStale(now: .now) { return nil }
        if presence.state == .blocked, prompt == nil, presence.source != .program { return nil }
        return MobileChatWorkspace.Activity(rawValue: presence.state.rawValue)
    }

    private func activePrompt(for target: Target, panel: TerminalPanel, presence: AgentPresence?) -> GlobalChatPrompt? {
        guard let prompt = prompts[target],
              case .promptShowing(let showing, let since, _, .agent) = panel.surface.draftGate,
              showing?.rawValue == prompt.value.kind.rawValue, since == prompt.shownSince,
              hookSession(for: target, presence: presence) == prompt.session else { return nil }
        return prompt.value
    }

    private func remember(_ session: AgentSessionKey, for target: Target) {
        guard provider(for: session.provider) != nil, let sessionID = session.sessionId else { return }
        let previous = hookSessions[target]
        if previous?.sessionId == sessionID, previous?.provider == session.provider, session.pid == nil { return }
        hookSessions[target] = session
    }

    private func hookSession(for target: Target, presence: AgentPresence?) -> AgentSessionKey? {
        guard let presence, let resumed = AgentResumeStore.shared.target(panelId: target.surfaceID) else { return nil }
        let route = presence.route.flatMap { $0.source == .hooks ? $0.sessionKey : nil }
        let hook = presence.source == .hooks ? presence.sessionKey : nil
        return [hookSessions[target], route, hook].compactMap { $0 }.first {
            $0.provider == resumed.provider && $0.sessionId == resumed.sessionId
        }
    }

    private func runnableAgent(in workspace: Workspace, panel: TerminalPanel) -> RunnableAgent? {
        let presence = workspace.panelAgentPresence[panel.id]
        let target = Target(workspaceID: workspace.id, surfaceID: panel.id)
        guard (presence?.route?.state ?? presence?.state) == .idle,
              workspace.panelShellActivityStates[panel.id] != .promptIdle,
              panel.surface.promptReporter == nil, panel.surface.activePromptHold() == nil,
              panel.surface.draftGate.draft == nil,
              let session = hookSession(for: target, presence: presence), let provider = provider(for: session.provider),
              let sessionID = session.sessionId, !sessionID.isEmpty,
              let pid = session.pid, pid > 1,
              let handle = panel.surface.surface,
              let childPID = SessionWALStore.resolveSurfaceIdentity(surface: handle).childPID,
              let process = foregroundProcess(pid: pid, terminalChild: childPID, provider: provider),
              let viewport = TerminalController.shared.readTerminalText(terminalPanel: panel) else { return nil }
        return RunnableAgent(session: session, process: process, fingerprint: TerminalController.v2TextFingerprint(viewport))
    }

    private func foregroundProcess(pid: pid_t, terminalChild: pid_t, provider: GlobalChatProvider) -> ProcessIdentity? {
        var agent = proc_bsdinfo()
        var child = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &agent, size) == size,
              proc_pidinfo(terminalChild, PROC_PIDTBSDINFO, 0, &child, size) == size,
              agent.pbi_pgid > 1, agent.pbi_pgid == agent.e_tpgid,
              agent.pbi_pgid == child.e_tpgid, agent.e_tdev == child.e_tdev,
              agent.e_tdev != UInt32.max, agent.pbi_uid == getuid() else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = path.withUnsafeMutableBytes {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard count > 0 else { return nil }
        let executable = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        let url = URL(fileURLWithPath: executable)
        let name = url.lastPathComponent
        let matches = switch provider {
        case .codex: name == "codex" || name.hasPrefix("codex-")
        case .claude:
            name == "claude" || (url.deletingLastPathComponent().path.hasSuffix("/claude/versions") &&
                name.split(separator: ".").count == 3 && name.split(separator: ".").allSatisfy { Int($0) != nil })
        }
        guard matches else { return nil }
        return ProcessIdentity(
            pid: pid, group: agent.pbi_pgid, terminal: agent.e_tdev,
            startedSeconds: agent.pbi_start_tvsec, startedMicroseconds: agent.pbi_start_tvusec
        )
    }

    private func provider(for name: String?) -> GlobalChatProvider? {
        switch name {
        case "codex": .codex
        case "claude-code", "claude": .claude
        default: nil
        }
    }

    private func title(_ panel: TerminalPanel, in workspace: Workspace) -> String {
        bounded(workspace.panelTitle(panelId: panel.id) ?? panel.title, bytes: 256)
    }

    private func bounded(_ text: String, bytes: Int) -> String {
        String(decoding: text.utf8.prefix(bytes), as: UTF8.self)
    }
}
