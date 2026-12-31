import Bonsplit
import Darwin
import Foundation

@MainActor
final class GlobalWorkspaceAccess {
    static let shared = GlobalWorkspaceAccess()

    private struct Target: Hashable {
        let workspaceID: UUID
        let surfaceID: UUID
    }

    private struct PromptRecord {
        let value: GlobalChatPrompt
        let session: AgentSessionKey
        var shownSince: TimeInterval
        /// The hook's id for the request, nil when it sent none.
        var requestID: String? = nil
    }

    /// An agent's prompt from the report until it is answered. A resolved prompt is never shown or answered again,
    /// whichever side answered first.
    private enum Prompt {
        enum Resolution { case terminal, companion }

        case open(PromptRecord)
        case editing(PromptRecord)
        case resolved(PromptRecord, by: Resolution)

        init(value: GlobalChatPrompt, session: AgentSessionKey, shownSince: TimeInterval, requestID: String? = nil) {
            self = .open(PromptRecord(value: value, session: session, shownSince: shownSince, requestID: requestID))
        }

        var record: PromptRecord {
            switch self {
            case .open(let record), .editing(let record), .resolved(let record, _): record
            }
        }

        var value: GlobalChatPrompt { record.value }
        var session: AgentSessionKey { record.session }
        var shownSince: TimeInterval { record.shownSince }

        var isOpen: Bool {
            if case .resolved = self { return false }
            return true
        }

        var acceptsAnswer: Bool {
            if case .open = self { return true }
            return false
        }

        func resolving(by resolution: Resolution) -> Prompt {
            isOpen ? .resolved(record, by: resolution) : self
        }
    }

    struct ProcessIdentity: Equatable {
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

        var sessionKey: AgentSessionKey { session }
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
    /// Hook request ids of prompts already answered, per terminal, newest last. A delayed duplicate report of
    /// one of them is ignored instead of reopening the prompt.
    private var resolvedRequestIDs: [Target: [String]] = [:]
    private var hookSessions: [Target: AgentSessionKey] = [:]
    private var leases: [UUID: Lease] = [:]
    /// The last typed inputs delivered, so a request the phone retried after a lost reply types once.
    private var deliveredInputs: [UUID] = []
    private var shipProbeTimes: [Target: ContinuousClock.Instant] = [:]

    private init() {}

    func markPrivate(_ workspace: Workspace) {
        let references = UserDefaults.standard.stringArray(forKey: Self.privateWorkspaceKey) ?? []
        let reference = workspace.referenceID.uuidString
        if !references.contains(reference) {
            UserDefaults.standard.set(references + [reference], forKey: Self.privateWorkspaceKey)
        }
        GlobalChatCards.shared.purgePrivateWorkspace(workspace.id)
        GlobalChatUsageLimits.shared.purgePrivateWorkspace(workspace.id)
        // Take its tasks off disk now rather than at the next session save.
        AgentTaskBoardStore.purgePrivate(AgentSupervisionRegistry.shared)
    }

    /// Whether the owner made the workspace with this `referenceID` private, even if it has closed.
    func isPrivate(reference: UUID) -> Bool {
        UserDefaults.standard.stringArray(forKey: Self.privateWorkspaceKey)?.contains(reference.uuidString) == true
    }

    private func isPrivate(_ workspace: Workspace) -> Bool {
        isPrivate(reference: workspace.referenceID)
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
                    if activePrompt(for: target, panel: terminal, presence: presence) != nil { livePrompts.insert(target) }
                    let prompt = shownPrompt(for: target, panel: terminal, presence: presence)
                    let seat = ProgramaRigController.shared.seat(forSurfaceId: terminal.id)
                    return GlobalChatSurface(
                        id: terminal.id,
                        title: title(terminal, in: workspace),
                        provider: provider(for: hookSession(for: target, presence: presence)?.provider ?? presence?.inferredAgent),
                        activity: activity(presence, prompt: prompt),
                        prompt: prompt,
                        seatName: seat?.seatName,
                        seatRole: seat?.seatRole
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

    /// Whether the terminal is reachable and shows a sign-in or a password prompt, so the phone may neither see it nor
    /// type into it. One lock and one system call, cheap enough for every tick of a live view.
    func isShowingAuthPrompt(workspaceID: UUID, surfaceID: UUID) -> Bool {
        guard let (_, panel) = resolve(Target(workspaceID: workspaceID, surfaceID: surfaceID)) else { return false }
        return isLocked(panel)
    }

    private func isLocked(_ panel: TerminalPanel) -> Bool { TerminalStreamGate.evaluate(panel) != .open }

    /// `promptID` is the approval the phone opened the preview for; see `GlobalChatAllowGate.previewCutOff`.
    func terminal(workspaceID: UUID, surfaceID: UUID, promptID: UUID? = nil) -> GlobalChatTerminal? {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard let (workspace, panel) = resolve(target),
              !isLocked(panel),
              let text = TerminalController.shared.readTerminalText(terminalPanel: panel) else { return nil }
        // Revealed like a card, so hidden characters show as markers rather than vanish.
        let shown = Self.revealed(String(decoding: text.utf8.suffix(12 * 1024), as: UTF8.self), limit: 48 * 1024)
        let cutOff = GlobalChatAllowGate.previewCutOff(
            requested: promptID, shown: shownPrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id])
        )
        return GlobalChatTerminal(
            workspaceID: workspaceID, surfaceID: surfaceID, title: title(panel, in: workspace), text: shown, cutOff: cutOff
        )
    }

    /// The visible screen of one terminal for a phone's live view, or why there is none. A nil `surfaceID` names the
    /// workspace's focused terminal. Refuses the terminals `terminal` refuses: private, gone, or showing a sign-in or a
    /// password prompt.
    func liveScreen(workspaceID: UUID, surfaceID: UUID?) -> LiveTerminalFrame {
        guard let (workspace, panel) = liveTarget(workspaceID: workspaceID, surfaceID: surfaceID),
              let handle = panel.surface.surface else { return .end(.unavailable) }
        guard !isLocked(panel) else { return .end(.authPrompt) }
        guard let text = TerminalController.shared.readTerminalText(terminalPanel: panel) else { return .end(.unavailable) }
        let size = ghostty_surface_size(handle)
        let styled = exportStyledScreen(handle: handle, surfaceID: panel.id)
        return .screen(LiveTerminalScreen(
            surfaceID: panel.id, title: title(panel, in: workspace),
            text: Self.revealed(text, limit: 48 * 1024), columns: Int(size.columns), rows: Int(size.rows),
            styled: styled
        ))
    }

    private func exportStyledScreen(handle: ghostty_surface_t, surfaceID: UUID) -> LiveTerminalStyledScreen? {
        let idString = surfaceID.uuidString
        let exported = idString.withCString {
            ghostty_surface_render_grid_json(handle, $0, UInt(strlen($0)), 0, 60)
        }
        defer { ghostty_string_free(exported) }
        guard let ptr = exported.ptr, exported.len > 0 else { return nil }
        let data = Data(bytes: ptr, count: Int(exported.len))
        return LiveTerminalStyledScreen.fromGhosttyRenderGrid(data) { span in
            Self.revealed(span, limit: 2048)
        }
    }

    private func liveTarget(workspaceID: UUID, surfaceID: UUID?) -> (Workspace, TerminalPanel)? {
        if let surfaceID { return resolve(Target(workspaceID: workspaceID, surfaceID: surfaceID)) }
        guard let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID), !workspace.isWorktreeFolder, !isPrivate(workspace),
              let panel = workspace.focusedTerminalPanel
                ?? TerminalController.shared.orderedPanels(in: workspace).lazy.compactMap({ $0 as? TerminalPanel }).first else { return nil }
        return (workspace, panel)
    }

    /// The terminal a raw stream reads. Nil for a gone or private one.
    func streamPanel(workspaceID: UUID, surfaceID: UUID) -> TerminalPanel? {
        resolve(Target(workspaceID: workspaceID, surfaceID: surfaceID))?.1
    }

    /// Types `input` into a terminal the way `surface.send_text`, `send_key` and `send_paste` do: no app activation and
    /// no focus change. Refused for a gone or private terminal, and while a sign-in or a password prompt is up.
    /// A terminal waiting to reconnect to a program that kept running is started and the input refused: it would
    /// reach that program unchecked.
    /// Input that answers `promptID` is refused once that prompt is gone and while the person types at it
    /// (`GlobalChatAnswerGate`).
    func deliver(_ input: LiveTerminalInput, id: UUID, workspaceID: UUID, surfaceID: UUID, promptID: UUID? = nil) -> Bool {
        if deliveredInputs.contains(id) { return true }
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard input.isAcceptable, let (workspace, panel) = resolve(target),
              !isLocked(panel) else { return false }
        guard !panel.surface.isAwaitingReattach else {
            panel.surface.requestBackgroundSurfaceStartIfNeeded()
            return false
        }
        if let promptID {
            guard let prompt = prompts[target], prompt.acceptsAnswer,
                  shownPrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id])?.id == promptID,
                  GlobalChatAnswerGate.accepts(input, for: prompt.value, provider: prompt.session.provider),
                  !GlobalChatAnswerGate.refuses(panel.surface.draftGate) else { return false }
        }
        deliveredInputs.append(id)
        if deliveredInputs.count > 64 { deliveredInputs.removeFirst(deliveredInputs.count - 64) }
        let controller = TerminalController.shared
        switch input {
        case let .text(text):
            _ = controller.v2DeliverSocketText(text, to: panel, reason: "phone.terminalInput")
            controller.v2NoteSocketSubmit(text: text, terminalPanel: panel)
        case let .paste(text):
            let attached = panel.surface.surface != nil
            panel.surface.sendPaste(text)
            panel.surface.noteDraftEvent(.socketWriteDelivered)
            if attached { panel.surface.forceRefresh(reason: "phone.terminalInput") }
        case let .key(key):
            guard controller.v2DeliverNamedKey(key.name, to: panel, reason: "phone.terminalInput") else { return false }
            controller.v2NoteSocketSubmit(text: "", keys: [key.name], terminalPanel: panel)
        case let .control(letter):
            let name = "ctrl+\(letter)"
            guard controller.v2DeliverNamedKey(name, to: panel, reason: "phone.terminalInput") else { return false }
            controller.v2NoteSocketSubmit(text: "", keys: [name], terminalPanel: panel)
        }
        return true
    }

    /// Where a terminal's repository diff is read from, for a terminal the preview would show; nil for a
    /// private or gone terminal, while a sign-in or password prompt is up, and when the terminal has reported no
    /// directory (the workspace directory follows the focused pane, so it could belong to another terminal).
    func diffDirectory(workspaceID: UUID, surfaceID: UUID) -> String? {
        guard let (workspace, panel) = resolve(Target(workspaceID: workspaceID, surfaceID: surfaceID)),
              !isLocked(panel) else { return nil }
        return workspace.panelDirectories[panel.id]
    }

    /// The workspace of a terminal the phone may read the diff of, for the same terminals `diffDirectory` answers.
    func reviewWorkspace(workspaceID: UUID, surfaceID: UUID) -> Workspace? {
        guard diffDirectory(workspaceID: workspaceID, surfaceID: surfaceID) != nil else { return nil }
        return resolve(Target(workspaceID: workspaceID, surfaceID: surfaceID))?.0
    }

    /// The end of what a terminal shows, at most `bytes` long, with hidden characters made visible. Nil for a
    /// private or gone terminal and while a sign-in or password prompt is up, the same terminals the preview refuses.
    func outputTail(workspaceID: UUID, surfaceID: UUID, bytes: Int) -> String? {
        guard let (_, panel) = resolve(Target(workspaceID: workspaceID, surfaceID: surfaceID)),
              !isLocked(panel),
              let text = TerminalController.shared.readTerminalText(terminalPanel: panel) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Self.revealed(String(decoding: trimmed.utf8.suffix(bytes), as: UTF8.self), limit: bytes * 2)
    }

    /// Told of each new event after the hook that caused it has been handled.
    var onEvent: (@MainActor (GlobalChatEvent) -> Void)?

    /// The id the next event will be above.
    var lastEventID: Int64 { sequence }

    /// Whether the terminal shows a question, approval or sign-in, whose screen text Ultra never relays.
    func hasPromptUp(workspaceID: UUID, surfaceID: UUID) -> Bool {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard let (_, panel) = resolve(target) else { return false }
        if prompts[target]?.isOpen == true || panel.surface.activePromptHold() != nil || isLocked(panel) { return true }
        if case .promptShowing = panel.surface.draftGate { return true }
        return false
    }

    /// The terminal showing prompt `promptID`.
    func surface(promptID: UUID) -> (workspaceID: UUID, surfaceID: UUID)? {
        prompts.first { $0.value.value.id == promptID }.map { ($0.key.workspaceID, $0.key.surfaceID) }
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
              let process = Self.foregroundAgent(
                  pid: pid, terminal: SessionWALStore.resolveSurfaceIdentity(surface: handle), provider: provider
              ) else { return nil }
        return AgentBinding(session: session, process: process)
    }

    /// Text a follow-up may type: up to 4 KiB, no slash command or shell escape, no control character but a line break.
    nonisolated static func acceptsFollowUp(_ text: String) -> Bool {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !input.isEmpty && input.utf8.count <= 4 * 1024
            && !input.hasPrefix("/") && !input.hasPrefix("!")
            && !input.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" })
    }

    func prepare(workspaceID: UUID, surfaceID: UUID, text: String) -> GlobalChatAction? {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.acceptsFollowUp(input),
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
    /// declines in both. Other agents are answered in their terminal. Allow goes through only for
    /// an approval `GlobalChatAllowGate` lets through. Neither key is sent while the person types
    /// at the prompt (`GlobalChatAnswerGate`).
    func answer(promptID: UUID, allow: Bool) -> Bool {
        guard let (target, stored) = prompts.first(where: { $0.value.value.id == promptID }).map({ ($0.key, $0.value) }),
              stored.acceptsAnswer,
              let (workspace, panel) = resolve(target),
              let prompt = shownPrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id]),
              prompt.kind == .permission, !isLocked(panel),
              !GlobalChatAnswerGate.refuses(panel.surface.draftGate) else { return false }
        if allow, !GlobalChatAllowGate.allows(prompt) { return false }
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
        prompts[target] = stored.resolving(by: .companion)
        noteResolved(target)
        TerminalController.shared.v2NoteSocketSubmit(text: "", keys: keys, terminalPanel: panel)
        panel.surface.forceRefresh(reason: "globalChat.answer")
        return true
    }

    /// Picks option `number` in an agent's question menu by pressing that digit, the way the owner
    /// would at the Mac. It is one key with no Enter, sent only while the question is on screen, its
    /// agent (Claude Code or Codex) is still the terminal's foreground process, and no sign-in or
    /// password prompt is up, so it can't reach a shell, an approval menu or a login prompt. The
    /// press closes the prompt gate, so each question takes one pick. A digit past the question's
    /// option count is refused, since the agent would ignore it and keep waiting, and so is any
    /// digit while the person types at the question (`GlobalChatAnswerGate`).
    func pick(promptID: UUID, number: Int) -> Bool {
        guard (1...9).contains(number),
              let (target, stored) = prompts.first(where: { $0.value.value.id == promptID }).map({ ($0.key, $0.value) }),
              number <= stored.value.optionCount ?? 9,
              let (workspace, panel) = resolve(target) else { return false }
        if let refusal = pickRefusal(of: stored, target: target, workspace: workspace, panel: panel) {
#if DEBUG
            dlog("globalChat.pick.refused surface=\(panel.id.uuidString.prefix(5)) reason=\(refusal)")
#endif
            return false
        }
        let digit = String(number)
        guard panel.surface.sendInput(digit) else { return false }
        TerminalController.shared.v2NoteSocketSubmit(text: digit, keys: [], terminalPanel: panel)
        panel.surface.forceRefresh(reason: "globalChat.pick")
        return true
    }

    private enum PickRefusal { case promptNotShown, draft, agentNotInForeground, otherAgent, locked }

    /// Why a digit for `stored` may not be typed now; nil when it may.
    private func pickRefusal(
        of stored: Prompt, target: Target, workspace: Workspace, panel: TerminalPanel
    ) -> PickRefusal? {
        guard shownPrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id])?.kind == .question
        else { return .promptNotShown }
        guard stored.acceptsAnswer, !GlobalChatAnswerGate.refuses(panel.surface.draftGate) else { return .draft }
        guard let agent = agentBinding(workspaceID: target.workspaceID, surfaceID: target.surfaceID)
        else { return .agentNotInForeground }
        guard agent.session == stored.session else { return .otherAgent }
        guard !isLocked(panel) else { return .locked }
        return nil
    }

    /// The quick keys the phone may press in a terminal that waits for an answer, by their `sendNamedKey` names.
    nonisolated static let inputKeys: Set<String> = ["enter", "escape", "ctrl-c"]

    /// Text a reply may type: up to 1 KiB, no control character but a line break.
    nonisolated static func acceptsReply(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 1024
            && !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" })
    }

    /// Types `text`, or presses one of `inputKeys`, in a terminal whose agent waits for an answer the card could
    /// not name: an approval or question with no structured request, or a prompt only the screen shows. It
    /// refuses a terminal that is not waiting, a sign-in or password prompt, and one where the owner has typed a
    /// draft, so it never lands in a shell, a login or half-written text. `text` and `key` go in that order; a key
    /// is the answer's Enter, Esc or Ctrl-C. With `promptID`, the reply is for that prompt only and is refused once another one
    /// shows. It does not close the prompt: a menu may need several keys, and the agent's next report ends it.
    func sendReply(workspaceID: UUID, surfaceID: UUID, text: String?, key: String?, promptID: UUID? = nil) -> Bool {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard text != nil || key != nil, text.map(Self.acceptsReply) ?? true, key.map(Self.inputKeys.contains) ?? true,
              let (workspace, panel) = resolve(target),
              let presence = workspace.panelAgentPresence[panel.id],
              (presence.route?.state ?? presence.state) == .blocked,
              agentBinding(workspaceID: workspaceID, surfaceID: surfaceID) != nil,
              !isLocked(panel),
              panel.surface.draftGate.draft == nil else { return false }
        if let promptID {
            guard let prompt = prompts[target], prompt.acceptsAnswer,
                  shownPrompt(for: target, panel: panel, presence: presence)?.id == promptID else { return false }
            if prompt.value.kind == .permission, prompt.session.provider == "codex" {
                guard text == nil, key == "escape" || key == "ctrl-c" else { return false }
            }
        }
        if let text, !panel.surface.sendInput(text) { return false }
        if let key {
            guard panel.surface.isKnownNamedKey(key), panel.surface.sendNamedKey(key) else { return false }
        }
        panel.surface.forceRefresh(reason: "globalChat.reply")
        return true
    }

    /// Whether this exact prompt is still the one showing in its terminal.
    func isLive(promptID: UUID) -> Bool {
        guard let target = prompts.first(where: { $0.value.value.id == promptID })?.key,
              let (workspace, panel) = resolve(target) else { return false }
        return shownPrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id])?.id == promptID
    }

    /// A terminal an agent's ask can bind to. `session` is the agent Ultra would reply to, nil when
    /// no hook-reported agent runs there; `terminalChild` is the process the terminal started.
    struct AskTarget {
        let workspaceTitle: String
        let surfaceTitle: String
        let session: AgentSessionKey?
        let provider: GlobalChatProvider?
        let terminalChild: pid_t
    }

    /// Nil when the terminal is gone, private, or has no process.
    func askTarget(workspaceID: UUID, surfaceID: UUID) -> AskTarget? {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard let (workspace, panel) = resolve(target), let handle = panel.surface.surface,
              let child = SessionWALStore.resolveSurfaceIdentity(surface: handle).childPID, child > 1 else { return nil }
        let session = hookSession(for: target, presence: workspace.panelAgentPresence[panel.id]).flatMap {
            provider(for: $0.provider) != nil && $0.sessionId?.isEmpty == false ? $0 : nil
        }
        return AskTarget(
            workspaceTitle: bounded(workspace.title, bytes: 256), surfaceTitle: title(panel, in: workspace),
            session: session, provider: provider(for: session?.provider), terminalChild: child
        )
    }

    /// What Ship needs from the terminal that reported a pull request: the probe's word that it is
    /// open and passing at a full head commit, where to ask GitHub again, and the agent to tell.
    struct ShipBinding: Equatable {
        let number: Int
        let label: String
        let headSHA: String
        let isReady: Bool
        let repoSlug: String
        let directory: String
        let session: AgentSessionKey
    }

    /// Nil unless the terminal is reachable, runs a hook-reported agent, and its pull request came
    /// from the probe with a full head commit.
    func shipBinding(workspaceID: UUID, surfaceID: UUID) -> ShipBinding? {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard let (workspace, panel) = resolve(target),
              let pullRequest = workspace.panelPullRequests[panel.id],
              case let .probe(repoSlug, directory) = pullRequest.source, Self.isRepositorySlug(repoSlug),
              let headSHA = pullRequest.headSHA,
              let session = hookSession(for: target, presence: workspace.panelAgentPresence[panel.id]),
              provider(for: session.provider) != nil, session.sessionId?.isEmpty == false else { return nil }
        return ShipBinding(
            number: pullRequest.number, label: bounded(pullRequest.label, bytes: 64), headSHA: headSHA,
            isReady: pullRequest.status == .open && pullRequest.checks == .pass,
            repoSlug: repoSlug, directory: directory, session: session
        )
    }

    /// Each open, passing pull request in sidebar order with the first terminal that could ship it.
    /// One no terminal can ship, such as a fork's or one in a pane with no agent, is left out rather
    /// than hiding the rest.
    func shipCandidates(workspaceID: UUID) -> [(surfaceID: UUID, binding: ShipBinding, probedAt: ContinuousClock.Instant?)] {
        guard let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID),
              !workspace.isWorktreeFolder, !isPrivate(workspace) else { return [] }
        let panels = TerminalController.shared.orderedPanels(in: workspace).map(\.id)
        return workspace.sidebarPullRequestsInDisplayOrder().compactMap { pullRequest in
            guard pullRequest.status == .open, pullRequest.checks == .pass else { return nil }
            for surfaceID in panels where workspace.panelPullRequests[surfaceID] == pullRequest {
                if let binding = shipBinding(workspaceID: workspaceID, surfaceID: surfaceID), binding.isReady {
                    let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
                    return (surfaceID, binding, shipProbeTimes[target])
                }
            }
            return nil
        }
    }

    func noteShipProbe(workspaceID: UUID, surfaceID: UUID, probedAt: ContinuousClock.Instant?) {
        shipProbeTimes[Target(workspaceID: workspaceID, surfaceID: surfaceID)] = probedAt
    }

    /// `owner/name` as `^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$`, since Ship types it after `--repo`.
    private static func isRepositorySlug(_ slug: String) -> Bool {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false)
        func allowed(_ part: Substring, extra: String) -> Bool {
            !part.isEmpty && part.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || extra.unicodeScalars.contains(scalar))
            }
        }
        return parts.count == 2 && allowed(parts[0], extra: "-") && allowed(parts[1], extra: "._-")
    }

    /// Whether the workspace still exists but its owner made it private.
    func isPrivate(workspaceID: UUID) -> Bool {
        AppDelegate.shared?.workspaceFor(tabId: workspaceID).map { isPrivate($0) } ?? false
    }

    /// The workspace's pull request with this number in `repoSlug`, as the probe last reported it,
    /// whatever its state; nil once it is gone. A socket report names no repository, so it never matches.
    func pullRequest(workspaceID: UUID, repoSlug: String, number: Int) -> SidebarPullRequestState? {
        guard let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID),
              !workspace.isWorktreeFolder, !isPrivate(workspace) else { return nil }
        return workspace.sidebarPullRequestsInDisplayOrder().first { pullRequest in
            guard case let .probe(slug, _) = pullRequest.source else { return false }
            return slug == repoSlug && pullRequest.number == number
        }
    }

    /// Asks the terminal's window to re-probe git and pull request state now, even while the app is in
    /// the background. The probe's `gh` lookups stay throttled by `GitMetadataProber`. False when
    /// nothing was scheduled: the terminal is gone, private, or has no directory.
    @discardableResult
    func refreshPullRequest(workspaceID: UUID, surfaceID: UUID) -> Bool {
        guard let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID),
              !workspace.isWorktreeFolder, !isPrivate(workspace),
              let manager = AppDelegate.shared?.tabManagerFor(tabId: workspaceID) else { return false }
        return manager.scheduleWorkspaceGitMetadataRefreshIfPossible(
            workspaceId: workspaceID, panelId: surfaceID, reason: "globalChatShip"
        )
    }

    /// Whether `promptID` is still the open prompt of that terminal, so an alert queued for it can go out.
    func isShowing(promptID: UUID, workspaceID: UUID, surfaceID: UUID) -> Bool {
        reportedPromptID(workspaceID: workspaceID, surfaceID: surfaceID) == promptID
    }

    func reportedPromptID(workspaceID: UUID, surfaceID: UUID) -> UUID? {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        guard let (workspace, panel) = resolve(target) else { return nil }
        return activePrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id])?.id
    }

    func events() -> [GlobalChatEvent] {
        journal.filter { event in
            guard event.kind == .needsInput else { return true }
            let target = Target(workspaceID: event.workspaceID, surfaceID: event.surfaceID)
            guard let (workspace, panel) = resolve(target) else { return false }
            return activePrompt(for: target, panel: panel, presence: workspace.panelAgentPresence[panel.id]) != nil
        }
    }

    /// Whether the report's request is one the app already has, open or answered, so the report must change nothing.
    func isKnownRequest(workspaceID: UUID, surfaceID: UUID, requestID: String?) -> Bool {
        guard let requestID else { return false }
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        return resolvedRequestIDs[target]?.contains(requestID) == true || prompts[target]?.record.requestID == requestID
    }

    private func noteResolved(_ target: Target) {
        guard let id = prompts[target]?.record.requestID else { return }
        var ids = resolvedRequestIDs[target] ?? []
        if !ids.contains(id) { ids.append(id) }
        resolvedRequestIDs[target] = Array(ids.suffix(8))
    }

    func notePrompt(
        workspace: Workspace, surfaceID: UUID, kind: String?, session: AgentSessionKey, text: String, optionCount: Int? = nil,
        optionLabels: [String]? = nil, request: ApprovalRequest? = nil, requestID: String? = nil
    ) {
        guard !isPrivate(workspace) else { return }
        let target = Target(workspaceID: workspace.id, surfaceID: surfaceID)
        guard !isKnownRequest(workspaceID: workspace.id, surfaceID: surfaceID, requestID: requestID) else { return }
        remember(session, for: target)
        guard let kind, let valueKind = GlobalChatPrompt.Kind(rawValue: kind),
              let panel = workspace.panels[surfaceID] as? TerminalPanel,
              case .promptShowing(let showing, let since, _, .agent, _) = panel.surface.draftGate,
              showing?.rawValue == kind,
              let currentSession = hookSession(for: target, presence: workspace.panelAgentPresence[surfaceID]),
              currentSession.provider == session.provider, currentSession.sessionId == session.sessionId else { return }
        // Autopilot judges the raw text, so its printable-ASCII check still sees hidden characters;
        // the owner's card shows them as visible markers.
        let raw = String(decoding: text.utf8.prefix(4096), as: UTF8.self)
        let normalized = Self.revealed(text)
        let options = valueKind == .question ? optionCount : nil
        // Labels get the prompt text's hidden-character markers and a byte cap, since every open prompt rides in each companion snapshot.
        let labels = valueKind == .question ? optionLabels?.map { Self.revealed($0, limit: 256) } : nil
        let shownRequest = valueKind == .permission ? request.map(Self.revealed) : nil
        // A repeat report changes nothing. A corrected option count or labels replace the prompt.
        if let current = prompts[target], current.isOpen, current.session == currentSession,
           current.value.kind == valueKind, current.value.text == normalized, current.value.optionCount == options,
           current.value.optionLabels == labels, current.value.request == shownRequest {
            // A repeated hook can rearm the socket gate while the first key is still in the menu.
            if case .editing(var record) = current, requestID == nil {
                record.shownSince = since
                prompts[target] = .editing(record)
                return
            }
            if current.shownSince == since, current.record.requestID == requestID { return }
        }
        let replacedOpenPrompt = prompts[target].map { $0.isOpen && $0.shownSince == since && $0.session == currentSession } ?? false
        prompts[target] = Prompt(
            value: GlobalChatPrompt(
                id: UUID(), kind: valueKind, text: normalized, date: .now,
                optionCount: options, optionLabels: labels, request: shownRequest
            ),
            session: currentSession, shownSince: since, requestID: requestID
        )
        MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
        journal.removeAll { $0.kind == .needsInput && $0.workspaceID == workspace.id && $0.surfaceID == surfaceID }
        append(.needsInput, workspace: workspace, panel: panel)
        // A second permission report while the first menu is still up would leave the judged text
        // and the menu on screen out of step, so only a prompt that opened fresh is considered.
        if valueKind == .permission, !replacedOpenPrompt, let stored = prompts[target] {
            GlobalChatAutopilot.shared.consider(
                promptID: stored.value.id, text: raw, agent: currentSession.provider,
                workspaceID: workspace.id, surfaceID: surfaceID
            )
        }
        if let stored = prompts[target] {
            GlobalChatOutbox.shared.promptOpened(
                workspaceID: workspace.id, surfaceID: surfaceID, workspaceTitle: bounded(workspace.title, bytes: 256),
                agent: GlobalChatProvider(rawValue: currentSession.provider)?.title, prompt: stored.value
            )
        }
        if prompts.count > Self.maximumEvents {
            let retained = Set(journal.lazy.filter { $0.kind == .needsInput }.map {
                Target(workspaceID: $0.workspaceID, surfaceID: $0.surfaceID)
            })
            prompts = prompts.filter { retained.contains($0.key) }
        }
    }

    /// A single key can leave the socket gate open while the approval menu still owns the text.
    @discardableResult
    func notePromptEdit(workspaceID: UUID, surfaceID: UUID, event: PersonDraftEvent) -> Bool {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        switch event {
        case .typed:
            if case .open(let record) = prompts[target], record.value.kind == .permission {
                prompts[target] = .editing(record)
            }
        case .cleared:
            guard case .editing(let record) = prompts[target] else { return false }
            prompts[target] = .open(record)
        case .submitted, .dismissed:
            guard case .editing = prompts[target] else { return false }
            promptClosed(workspaceID: workspaceID, surfaceID: surfaceID)
        default: return false
        }
        return true
    }

    /// The terminal's prompt gate closed: someone answered it at the Mac, or the agent moved on. An answer the phone
    /// sent is already resolved, so only the first of the two sides to answer counts. Both sides then see it gone.
    func promptClosed(workspaceID: UUID, surfaceID: UUID) {
        let target = Target(workspaceID: workspaceID, surfaceID: surfaceID)
        if let prompt = prompts[target] {
            prompts[target] = prompt.resolving(by: .terminal)
            noteResolved(target)
            GlobalChatOutbox.shared.promptClosed(promptID: prompt.value.id)
        }
        AppDelegate.shared?.notificationStore?.clearPromptNotifications(forTabId: workspaceID, surfaceId: surfaceID)
        MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
    }

    func noteHookChange(
        workspace: Workspace, surfaceID: UUID, previous: AgentActivityState?, session: AgentSessionKey?, eventType: String? = nil,
        stopReason: AgentStopReason? = nil
    ) {
        guard !isPrivate(workspace) else { return }
        defer { MobileChatChangeSignal.shared.note(.list, .workspaces, .global) }
        let target = Target(workspaceID: workspace.id, surfaceID: surfaceID)
        guard let panel = workspace.panels[surfaceID] as? TerminalPanel else { return }
        if eventType == "session.exited" {
            hookSessions.removeValue(forKey: target)
            GlobalChatCards.shared.supersedeAsk(workspaceID: workspace.id, surfaceID: surfaceID, endedSession: session)
        } else if let session {
            remember(session, for: target)
        }
        let presence = workspace.panelAgentPresence[surfaceID]
        if activePrompt(for: target, panel: panel, presence: presence) == nil,
           let dropped = prompts.removeValue(forKey: target) {
            GlobalChatOutbox.shared.promptClosed(promptID: dropped.value.id)
        }
        // A new turn means the agent got its next message some other way, so its open ask is moot.
        if eventType == "turn.started" || (previous == .idle && (presence?.route?.state ?? presence?.state) == .working) {
            GlobalChatCards.shared.supersedeAsk(workspaceID: workspace.id, surfaceID: surfaceID)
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
        if let onEvent, let event = journal.last { Task { onEvent(event) } }
        if kind == .completed {
            GlobalChatOutbox.shared.turnCompleted(
                workspaceID: workspace.id, surfaceID: panel.id, workspaceTitle: bounded(workspace.title, bytes: 256),
                agent: hookSessions[Target(workspaceID: workspace.id, surfaceID: panel.id)]
                    .flatMap { GlobalChatProvider(rawValue: $0.provider)?.title }
            )
        }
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
        guard let prompt = prompts[target], prompt.isOpen,
              hookSession(for: target, presence: presence) == prompt.session else { return nil }
        if case .promptShowing(let showing, let since, _, .agent, _) = panel.surface.draftGate {
            guard showing?.rawValue == prompt.value.kind.rawValue, since == prompt.shownSince else { return nil }
        } else if presence?.state != .blocked {
            // A typed key closes the gate without answering; the prompt stays up while the agent still waits.
            return nil
        }
        return prompt.value
    }

    /// `activePrompt`, minus a Codex approval whose menu is not on screen. With automatic approval
    /// review on, Codex reports the request, approves it itself and runs the command, and its
    /// PostToolUse hook does not fire for code-mode tool calls, so the gate stays armed until the
    /// turn ends. Only the screen tells a person is being asked. Pruning keeps using `activePrompt`:
    /// the hook arrives before Codex draws the menu.
    private func shownPrompt(for target: Target, panel: TerminalPanel, presence: AgentPresence?) -> GlobalChatPrompt? {
        guard let prompt = activePrompt(for: target, panel: panel, presence: presence) else { return nil }
        guard prompt.kind == .permission, prompts[target]?.session.provider == "codex" else { return prompt }
        guard let viewport = TerminalController.shared.readTerminalText(terminalPanel: panel),
              Self.showsCodexApprovalMenu(viewport) else { return nil }
        return prompt
    }

    /// Lines of Codex's approval menu, as Codex 0.172 and 0.173 draw them. Recheck them when
    /// Codex changes its approval UI: a miss hides a real approval from Ultra (the terminal and
    /// the sidebar badge still show it).
    private static let codexApprovalMenuLines = [
        "Would you like to run the following command?",
        "Would you like to grant these permissions?",
        "Would you like to make the following edits?",
        "Would you like to send input to",
        "No, and tell Codex what to do differently",
    ]

    static func showsCodexApprovalMenu(_ viewport: String) -> Bool {
        codexApprovalMenuLines.contains { viewport.contains($0) }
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
              panel.surface.promptReporter == nil, panel.surface.activePromptHold() == nil, !isLocked(panel),
              panel.surface.draftGate.draft == nil,
              let session = hookSession(for: target, presence: presence), let provider = provider(for: session.provider),
              let sessionID = session.sessionId, !sessionID.isEmpty,
              let pid = session.pid, pid > 1,
              let handle = panel.surface.surface,
              let process = Self.foregroundAgent(
                  pid: pid, terminal: SessionWALStore.resolveSurfaceIdentity(surface: handle), provider: provider
              ),
              let viewport = TerminalController.shared.readTerminalText(terminalPanel: panel) else { return nil }
        return RunnableAgent(session: session, process: process, fingerprint: TerminalController.v2TextFingerprint(viewport))
    }

    private static func foregroundAgent(
        pid: pid_t, terminal: (childPID: Int32?, ptyPath: String?), provider: GlobalChatProvider
    ) -> ProcessIdentity? {
        guard let process = foregroundProcess(pid: pid, terminal: terminal) else { return nil }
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
        return matches ? process : nil
    }

    /// The process `pid` when it is in the foreground group of `terminal`, the one that reads what is typed there.
    /// The pane's own process says nothing about that: it is a launchd job without a terminal, or root's `login`,
    /// which this app may not inspect.
    nonisolated static func foregroundProcess(
        pid: pid_t, terminal: (childPID: Int32?, ptyPath: String?)
    ) -> ProcessIdentity? {
        var agent = proc_bsdinfo()
        var device = stat()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard let ptyPath = terminal.ptyPath, stat(ptyPath, &device) == 0,
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &agent, size) == size,
              agent.pbi_pgid > 1, agent.pbi_pgid == agent.e_tpgid,
              agent.e_tdev == UInt32(bitPattern: device.st_rdev),
              agent.e_tdev != UInt32.max, agent.pbi_uid == getuid() else { return nil }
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

    /// For titles, which are only shown: drops characters that could hide part of the text on a
    /// card, line breaks included. Never use it for text that is judged or typed.
    private func bounded(_ text: String, bytes: Int) -> String {
        let visible = text.unicodeScalars.filter { !GlobalChatController.hidesText($0) }
        return String(decoding: String(String.UnicodeScalarView(visible)).utf8.prefix(bytes), as: UTF8.self)
    }

    /// Prompt text as the owner's card shows it: each hidden character becomes a visible marker
    /// such as ⟨U+200B⟩ instead of vanishing, so the card never reads as a different command than
    /// the terminal holds. Line breaks and tabs stay as they are. Capped at 4096 bytes, since a
    /// marker is up to 12 bytes and every open prompt rides in each companion snapshot; text past
    /// the cap ends in "…", so a card never passes a cut command off as whole.
    nonisolated static func revealed(_ request: ApprovalRequest) -> ApprovalRequest {
        ApprovalRequest(
            tool: revealed(request.tool, limit: 128), command: request.command.map { revealed($0) },
            path: request.path.map { revealed($0, limit: 512) },
            arguments: request.arguments?.map { .init(name: revealed($0.name, limit: 64), value: revealed($0.value, limit: 512)) }
        )
    }

    nonisolated static func revealed(_ text: String, limit: Int = 4096) -> String {
        func plainASCII(_ value: UInt32) -> Bool {
            (0x20...0x7E).contains(value) || value == 0x09 || value == 0x0A
        }

        // One border or localized word should not force a whole screen to be rebuilt.
        let unchanged = text.utf8.withContiguousStorageIfAvailable { bytes in
            guard bytes.count <= limit else { return false }
            if bytes.allSatisfy({ plainASCII(UInt32($0)) }) { return true }
            return text.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII ? plainASCII(scalar.value) : !GlobalChatController.hidesText(scalar)
            }
        }
        if unchanged == true { return text }

        var shown = String.UnicodeScalarView()
        var bytes = 0
        for scalar in text.unicodeScalars {
            let piece = GlobalChatController.hidesText(scalar) && scalar != "\n" && scalar != "\t"
                ? String(format: "⟨U+%04X⟩", scalar.value) : String(scalar)
            bytes += piece.utf8.count
            guard bytes <= limit else {
                shown.append("…")
                break
            }
            shown.append(contentsOf: piece.unicodeScalars)
        }
        return String(shown)
    }
}

/// Which approvals Allow may answer from the phone: only one whose hook reported its whole command,
/// which the card shows in full (`GlobalChatPrompt.reportsWholeCommand`). The screen is not read: a
/// match of the command somewhere on it does not show it is the approval the agent is asking about.
enum GlobalChatAllowGate {
    static func allows(_ prompt: GlobalChatPrompt) -> Bool {
        guard prompt.reportsWholeCommand, let command = prompt.command,
              !ApprovalRedactor.canReadAsAnotherCommand(command) else { return false }
        guard let request = prompt.request else { return true }
        // The hook escapes pipes in the notification text only. A literal broken bar is ambiguous.
        guard ApprovalRedactor.isCommandTool(request.tool), let reported = request.command,
              !reported.contains("¦") else { return false }
        return reported.replacingOccurrences(of: "|", with: "¦").utf8.elementsEqual(command.utf8)
    }

    /// The preview's verdict for the phone: cut off unless the phone asked about the approval `shown`
    /// on screen and Allow may answer it. A request that names no approval, from an older companion
    /// or the Mac's own screen reads, is cut off.
    static func previewCutOff(requested: UUID?, shown: GlobalChatPrompt?) -> Bool {
        guard let requested, let shown, shown.id == requested else { return true }
        return !allows(shown)
    }
}

/// Whether the phone's answer must wait because the person at the Mac is typing at the prompt. Allow, Deny, a pick
/// and the terminal's Allow (Enter) are keys, so they would land in that text (a menu's own text row takes any
/// character) and close the card while the agent still waits. A draft under a showing prompt was typed before it
/// and the menu is drawn over it, so it takes no keys and does not hold the answer.
enum GlobalChatAnswerGate {
    /// The keyboard and Allow (Enter) send the same key. Only an explicit approval can choose
    /// Allow once in Codex, regardless of the highlighted option.
    static func accepts(_ input: LiveTerminalInput, for prompt: GlobalChatPrompt, provider: String) -> Bool {
        guard prompt.kind == .permission, provider == "codex" else { return true }
        return input == .key(.escape) || input == .key(.ctrlC) || input == .control("c")
    }

    static func refuses(_ gate: PersonDraftGate) -> Bool {
        if case .drafting = gate { return true }
        return false
    }
}
