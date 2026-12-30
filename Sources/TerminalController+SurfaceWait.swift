// surface.wait (#166 task 1): server-owned, event-driven waits on a terminal surface.
//
// Without it, an agent orchestrating a sibling surface has to poll `surface.read_text` in a
// loop and guess when the other side was done -- racy (state can flip between two polls) and
// wastes tokens. `surface.wait` blocks the calling socket connection (with a timeout) until
// the surface hits a condition and answers in a single request/response round trip.
//
// Threading: each socket connection is handled on its own detached thread (see
// `TerminalController.handleClient`, started via `Thread.detachNewThread` in the accept loop).
// There is no shared/serial command queue across connections, and each request carries its own
// focus allowance. So blocking *this* connection's thread for the wait's duration is safe: it
// does not stall the main thread, does not stall other connections, and does not steal focus
// (surface.wait never mutates in-app focus/selection, matching the "read-only" socket focus
// policy).
import Foundation

/// Registry of pending `exit`-condition waiters for `surface.wait`, keyed by terminal surface id.
///
/// This is the event-driven half of `surface.wait` with `exit: true` -- there is no polling
/// involved. Ghostty reports child-process exit via the `GHOSTTY_ACTION_SHOW_CHILD_EXITED`
/// action (handled in `GhosttyApp.swift`), which always runs its follow-up work via
/// `DispatchQueue.main.async`. `fire(surfaceId:)` is called from that same main-thread block.
///
/// No-missed-events guarantee: `TerminalController.v2SurfaceWait` checks whether the surface has
/// *already* exited (i.e. its panel is already gone) and, if not, calls `addWaiter` with the
/// real completion callback -- both inside the same `v2MainSync` hop. Because the main dispatch
/// queue is FIFO/serial, and both the "did it already exit" check and the eventual
/// `fire(surfaceId:)` call run as main-queue work items, there is no window in which a
/// child-exit racing the wait call can be missed: either the exit's main-queue block ran first
/// (so the panel is already gone and the check short-circuits to "already satisfied"), or it
/// runs after (so the waiter registered moments earlier is still in the registry when `fire`
/// executes).
final class SurfaceExitWaitRegistry: @unchecked Sendable {
    static let shared = SurfaceExitWaitRegistry()

    private struct Entry {
        let token: UUID
        let callback: () -> Void
    }

    private let lock = NSLock()
    private var waiters: [UUID: [Entry]] = [:]

    /// Registers `callback` to run exactly once when `surfaceId`'s child process exits.
    /// Must be called on the main thread (see type doc for why that matters for correctness).
    /// Returns a token that can be passed to `removeWaiter` to cancel (e.g. on timeout).
    @discardableResult
    func addWaiter(surfaceId: UUID, callback: @escaping () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        waiters[surfaceId, default: []].append(Entry(token: token, callback: callback))
        lock.unlock()
        return token
    }

    /// Cancels a previously-registered waiter (e.g. after `surface.wait` times out) so it is
    /// never invoked and the registry does not grow unbounded across many short-lived waits.
    func removeWaiter(surfaceId: UUID, token: UUID) {
        lock.lock()
        waiters[surfaceId]?.removeAll { $0.token == token }
        if waiters[surfaceId]?.isEmpty == true {
            waiters.removeValue(forKey: surfaceId)
        }
        lock.unlock()
    }

    /// Fires and clears all waiters registered for `surfaceId`. Must be called on the main
    /// thread from the same code path that observes the child-exit action, so it is ordered
    /// consistently with `addWaiter` (see type doc).
    func fire(surfaceId: UUID) {
        lock.lock()
        let entries = waiters.removeValue(forKey: surfaceId) ?? []
        lock.unlock()
        for entry in entries {
            entry.callback()
        }
    }
}

/// The `agent_state` condition accepted by `surface.wait` and (internally) by `agent.prompt`
/// (#166 task 3). Values line up with `AgentActivityState` (AgentActivityState.swift) plus
/// `any_change`, which has no state-value equivalent.
enum AgentStateWaitCondition: String {
    case idle
    case working
    case blocked
    case anyChange = "any_change"

    /// Whether `state` (the surface's *current* reported agent state, `nil` meaning "no hook
    /// has ever reported one") already satisfies this condition -- used both for the
    /// already-satisfied check at registration time and for filtering registry notifications.
    ///
    /// No-state rule (documented in docs/socket-api.md): a surface with no agent state
    /// at all is treated as idle-equivalent for an `idle` wait -- most bare terminals never
    /// report anything, and a caller waiting for "idle" almost always means "not currently
    /// busy", which is true of a surface with no agent hook installed. `working`/`blocked`
    /// require an actual explicit report; no-state never satisfies those (there is nothing to
    /// observe). `any_change` never counts as "already satisfied" -- by definition it resolves
    /// on the *next* transition after registration, not the state at registration time.
    ///
    /// `promptShowing` is the surface's prompt gate (`PersonDraftGate.isPromptShowing`). No state
    /// satisfies `idle` while it is true (INC-1125): printed bytes can move the badge to `idle`
    /// during a permission prompt, and a caller that trusted it would type into the dialog.
    func isSatisfied(by state: AgentActivityState?, promptShowing: Bool) -> Bool {
        switch self {
        case .idle: return !promptShowing && (state == .idle || state == nil)
        case .working: return state == .working
        case .blocked: return state == .blocked
        case .anyChange: return false
        }
    }

    /// Whether a *transition* to `newState` should fire a registered waiter. Differs from
    /// `isSatisfied(by:promptShowing:)` in exactly one case: `any_change` is never satisfied by the state at
    /// registration time, but every subsequent transition fires it. Do not use `isSatisfied`
    /// in `AgentStateWaitRegistry.notify`: `any_change` waiters would never fire
    /// (tests_v2/test_agent_state_wait_and_prompt.py covers this).
    func firesOn(transitionTo newState: AgentActivityState?, promptShowing: Bool) -> Bool {
        if self == .anyChange { return true }
        return isSatisfied(by: newState, promptShowing: promptShowing)
    }
}

/// Registry of pending `agent_state`-condition waiters for `surface.wait` (#166 task 2) and for
/// `agent.prompt`'s internal working/idle watch (#166 task 3), keyed by surface id.
///
/// Event-driven from the single main-thread mutation point for `Workspace.panelAgentStates`:
/// `Workspace.updatePanelAgentState`/`clearPanelAgentState` in Workspace+SidebarTelemetry.swift,
/// which are only ever called from `TabManager.updateSurfaceAgentState`/`clearSurfaceAgentState`,
/// which are only ever called from `TerminalController+Telemetry.swift`'s
/// `v2SurfaceReportAgentState`/`v2SurfaceClearAgentState` inside `v2ScheduleSurfaceTelemetryMutation`
/// (always `DispatchQueue.main.async`). `Workspace.resetSidebarContext()` also clears
/// `panelAgentStates` directly and notifies this registry for the same reason. The one other
/// caller is `TerminalSurface.noteDraftEvent` on main, when the surface's prompt gate stops
/// showing a prompt: an `idle` wait the prompt held resolves then (`notifyPromptClosed`).
///
/// Unlike `SurfaceExitWaitRegistry` (a one-shot terminal event), agent state can transition many
/// times and different waiters on the same surface can be watching for different conditions, so
/// `notify` only fires (and removes) the entries whose condition the new state actually
/// satisfies -- everything else stays registered for a later transition.
final class AgentStateWaitRegistry: @unchecked Sendable {
    static let shared = AgentStateWaitRegistry()

    private struct Entry {
        let token: UUID
        let condition: AgentStateWaitCondition
        let callback: (AgentActivityState?, AgentStateSource?) -> Void
    }

    private let lock = NSLock()
    private var waiters: [UUID: [Entry]] = [:]

    /// Registers `callback` to run when `surfaceId`'s agent state next satisfies `condition`.
    /// Must be called on the main thread in the same hop that checked whether the condition is
    /// already true (see `TerminalController.v2SurfaceWait` / `v2AgentPrompt`), for the same
    /// no-missed-events reasoning as `SurfaceExitWaitRegistry`.
    @discardableResult
    func addWaiter(
        surfaceId: UUID,
        condition: AgentStateWaitCondition,
        callback: @escaping (AgentActivityState?, AgentStateSource?) -> Void
    ) -> UUID {
        let token = UUID()
        lock.lock()
        waiters[surfaceId, default: []].append(Entry(token: token, condition: condition, callback: callback))
        lock.unlock()
        return token
    }

    func removeWaiter(surfaceId: UUID, token: UUID) {
        lock.lock()
        waiters[surfaceId]?.removeAll { $0.token == token }
        if waiters[surfaceId]?.isEmpty == true {
            waiters.removeValue(forKey: surfaceId)
        }
        lock.unlock()
    }

#if DEBUG
    func hasPendingWaiterForTesting(
        surfaceId: UUID,
        condition: AgentStateWaitCondition
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return waiters[surfaceId]?.contains {
            $0.condition.rawValue == condition.rawValue
        } ?? false
    }
#endif

    /// Called from the single main-thread mutation point whenever `surfaceId`'s agent state
    /// changes (including transitioning to `nil` on clear/reset), through
    /// `Workspace.notifyAgentStateWaiters`. Fires every waiter whose condition `newState` satisfies
    /// and leaves the rest registered; `idle` waiters stay registered while `promptShowing`.
    /// `source` is the additive screen-manifest-detection sibling
    /// (docs/plans/screen-manifest-detection.md) -- `nil` iff `newState` is `nil`.
    func notify(surfaceId: UUID, newState: AgentActivityState?, source: AgentStateSource?, promptShowing: Bool) {
        fire(surfaceId: surfaceId, newState: newState, source: source) {
            $0.firesOn(transitionTo: newState, promptShowing: promptShowing)
        }
    }

    /// Called when `surfaceId`'s prompt gate stops showing a prompt (`Workspace.panelPromptClosed`),
    /// with the unchanged agent state. Fires only the `idle` waiters the prompt held: no state
    /// changed, so `any_change` waiters stay registered.
    func notifyPromptClosed(surfaceId: UUID, state: AgentActivityState?, source: AgentStateSource?) {
        fire(surfaceId: surfaceId, newState: state, source: source) {
            $0 == .idle && $0.isSatisfied(by: state, promptShowing: false)
        }
    }

    private func fire(
        surfaceId: UUID,
        newState: AgentActivityState?,
        source: AgentStateSource?,
        when fires: (AgentStateWaitCondition) -> Bool
    ) {
        lock.lock()
        let current = waiters[surfaceId] ?? []
        var fired: [Entry] = []
        var remaining: [Entry] = []
        for entry in current {
            if fires(entry.condition) {
                fired.append(entry)
            } else {
                remaining.append(entry)
            }
        }
        if remaining.isEmpty {
            waiters.removeValue(forKey: surfaceId)
        } else {
            waiters[surfaceId] = remaining
        }
        lock.unlock()
        for entry in fired {
            entry.callback(newState, source)
        }
    }
}

extension TerminalController {
    /// Poll interval used while waiting on a `pattern` condition. Ghostty does not expose a
    /// push-based "surface content changed" callback to the app layer (unlike child-exit, which
    /// has a dedicated action) -- `ghostty_surface_read_text` only supports point-in-time reads.
    /// So the pattern branch re-reads the surface's current text on a short timer instead of a
    /// true content-changed event. This still satisfies the "single call, no caller-side polling"
    /// goal of #166: the polling happens once, inside the app, on the connection's own thread,
    /// and the caller gets exactly one request/response round trip.
    private nonisolated static let surfaceWaitPollInterval: TimeInterval = 0.1

    /// `surface.wait`: block (with timeout) until a surface hits a condition -- new output
    /// matching a regex `pattern`, the surface's child process exiting (`exit: true`), or its
    /// reported agent activity state satisfying `agent_state` (#166 task 2: `idle`, `working`,
    /// `blocked`, or `any_change`). Exactly one of `pattern` / `exit` / `agent_state` must be
    /// provided.
    nonisolated func v2SurfaceWait(params: [String: Any]) -> V2CallResult {
        let requestedTimeoutMs = v2Int(params, "timeout_ms") ?? v2Int(params, "timeout") ?? 30_000
        let timeoutMs = min(Self.watchedWaitMaxTimeoutMs, max(1, requestedTimeoutMs))
        let timeout = Double(timeoutMs) / 1000.0
        let deadline = Date().addingTimeInterval(timeout)

        // Raw (untrimmed): leading/trailing whitespace can be part of the regex.
        let patternRaw = v2RawString(params, "pattern").flatMap { $0.isEmpty ? nil : $0 }
        let waitForExit = v2Bool(params, "exit") ?? false
        let agentStateRaw = v2String(params, "agent_state")
        let programStateRaw = v2String(params, "program_state")

        let conditionsProvided = [patternRaw != nil, waitForExit, agentStateRaw != nil, programStateRaw != nil]
            .filter { $0 }.count
        guard conditionsProvided == 1 else {
            return .err(
                code: "invalid_params",
                message: "Provide exactly one of 'pattern' (regex string), 'exit' (true), 'agent_state' (idle|working|blocked|any_change), or 'program_state' (idle|working|done|blocked|error|cleared|any_change)",
                data: nil
            )
        }
        if let programStateRaw {
            guard let condition = ProgramStateWaitCondition(rawValue: programStateRaw) else {
                return .err(
                    code: "invalid_params",
                    message: "Invalid program_state -- use: idle, working, done, blocked, error, cleared, any_change",
                    data: nil
                )
            }
            return v2SurfaceWaitProgramState(params: params, condition: condition, timeoutMs: timeoutMs, deadline: deadline)
        }

        var agentStateCondition: AgentStateWaitCondition?
        if let agentStateRaw {
            guard let condition = AgentStateWaitCondition(rawValue: agentStateRaw) else {
                return .err(
                    code: "invalid_params",
                    message: "Invalid agent_state -- use: idle, working, blocked, any_change",
                    data: nil
                )
            }
            agentStateCondition = condition
        }

        let regex: NSRegularExpression?
        if let patternRaw {
            do {
                regex = try NSRegularExpression(pattern: patternRaw)
            } catch {
                return .err(
                    code: "invalid_params",
                    message: "Invalid regex in 'pattern': \(error.localizedDescription)",
                    data: ["pattern": patternRaw]
                )
            }
        } else {
            regex = nil
        }

        let lineLimit = v2Int(params, "lines")
        if let lineLimit, lineLimit <= 0 {
            return .err(code: "invalid_params", message: "lines must be greater than 0", data: nil)
        }

        // Declared up front (not inside the v2MainSync closure below) so the exit/agent_state
        // branches can register the *real* completion callback in the very same main-thread hop
        // that checks whether the surface has already exited / already satisfies the condition --
        // no separate "install the watcher" step that could race a concurrent state change.
        let exitSemaphore = DispatchSemaphore(value: 0)
        let agentStateSemaphore = DispatchSemaphore(value: 0)

        var setupError: V2CallResult?
        var workspaceId: UUID?
        var surfaceIdOut: UUID?
        var windowId: UUID?
        var alreadySatisfied = false
        var matchedText: String?
        var exitWaiterToken: UUID?
        var agentStateWaiterToken: UUID?
        // Written once, either synchronously inside the v2MainSync hop below (already-satisfied
        // case) or from `AgentStateWaitRegistry`'s callback (later, from the main thread) before
        // it signals `agentStateSemaphore` -- safe to read after `semaphore.wait` returns
        // `.success` without an extra lock, same reasoning as the exit branch's signal-only use.
        var resolvedAgentState: AgentActivityState?
        // Additive sibling to `resolvedAgentState` (screen-manifest detection v2) -- `nil` iff
        // `resolvedAgentState` is `nil`.
        var resolvedAgentStateSource: AgentStateSource?

        // Single main-thread hop: resolve the target, and atomically (a) check whether the
        // condition is *already* true right now, and (b) if not, install the watcher (exit
        // registry entry / agent-state registry entry with the real signal callback, or nothing
        // extra for pattern -- the poll loop below re-reads fresh state on every tick so there is
        // no separate "install" step to race against there). This is what guarantees a marker
        // printed between call-arrival and "watcher install" -- or a child-exit or agent-state
        // change racing the call -- is never missed.
        v2MainSync {
            guard let tabManager = self.v2ResolveTabManager(params: params) else {
                setupError = .err(code: "unavailable", message: "TabManager not available", data: nil)
                return
            }
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                setupError = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let target = self.v2TargetSurfaceId(params, fallback: ws.focusedPanelId)
            if case .failed(let error) = target {
                setupError = error
                return
            }
            guard case .resolved(let surfaceId?) = target else {
                setupError = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }

            workspaceId = ws.id
            surfaceIdOut = surfaceId
            windowId = self.v2ResolveWindowId(tabManager: tabManager)

            guard let panel = ws.panels[surfaceId] else {
                // Surface is already gone. For `exit` that means the condition is already
                // satisfied (this is exactly the "a parallel state change can't be missed" case
                // for exit waits). For `pattern`/`agent_state` there is nothing left to read.
                if waitForExit {
                    alreadySatisfied = true
                } else {
                    setupError = .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
                }
                return
            }

            if waitForExit {
                // Only terminals have a child process.
                guard panel is TerminalPanel else {
                    setupError = .err(code: "invalid_params", message: "exit waits need a terminal surface", data: ["surface_id": surfaceId.uuidString])
                    return
                }
                exitWaiterToken = SurfaceExitWaitRegistry.shared.addWaiter(surfaceId: surfaceId) {
                    exitSemaphore.signal()
                }
                return
            }

            if let agentStateCondition {
                let currentState = ws.panelAgentStates[surfaceId]
                if agentStateCondition.isSatisfied(by: currentState, promptShowing: ws.panelPromptShowing(surfaceId)) {
                    alreadySatisfied = true
                    resolvedAgentState = currentState
                    resolvedAgentStateSource = ws.panelAgentStateSources[surfaceId]
                } else {
                    agentStateWaiterToken = AgentStateWaitRegistry.shared.addWaiter(
                        surfaceId: surfaceId,
                        condition: agentStateCondition
                    ) { newState, newSource in
                        resolvedAgentState = newState
                        resolvedAgentStateSource = newSource
                        agentStateSemaphore.signal()
                    }
                }
                return
            }

            guard let terminalPanel = panel as? TerminalPanel else {
                setupError = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }

            if let rejection = self.v2TerminalLockRejection(params: params, panel: terminalPanel) {
                setupError = rejection
                return
            }
            if let regex, let text = self.v2SurfaceWaitReadText(terminalPanel: terminalPanel, lineLimit: lineLimit) {
                if let match = self.v2SurfaceWaitFirstMatch(regex: regex, in: text) {
                    setupError = self.v2TerminalLockRejection(params: params, panel: terminalPanel)
                    guard setupError == nil else { return }
                    alreadySatisfied = true
                    matchedText = match
                }
            }
        }

        if let setupError { return setupError }
        guard let workspaceId, let surfaceIdOut else {
            return .err(code: "internal_error", message: "Failed to resolve surface", data: nil)
        }

        func result(
            waited: Bool,
            closed: Bool = false,
            matched: String? = nil,
            agentState: AgentActivityState?? = nil,
            agentStateSource: AgentStateSource?? = nil
        ) -> V2CallResult {
            let condition: String
            if waitForExit {
                condition = "exit"
            } else if agentStateCondition != nil {
                condition = "agent_state"
            } else {
                condition = "pattern"
            }
            var payload: [String: Any] = [
                "workspace_id": workspaceId.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: workspaceId),
                "surface_id": surfaceIdOut.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceIdOut),
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                "condition": condition,
                "waited": waited
            ]
            if closed {
                payload["outcome"] = "closed"
            }
            if let matched {
                payload["match"] = matched
            }
            if let agentState {
                payload["state"] = self.v2OrNull(agentState?.rawValue)
            }
            if let agentStateSource {
                payload["source"] = self.v2OrNull(agentStateSource?.rawValue)
            }
            return .ok(payload)
        }

        if alreadySatisfied {
            if agentStateCondition != nil {
                return result(waited: false, agentState: resolvedAgentState, agentStateSource: resolvedAgentStateSource)
            }
            return result(waited: false, matched: matchedText)
        }

        if waitForExit {
            guard let exitWaiterToken else {
                return .err(code: "internal_error", message: "Failed to register exit watcher", data: nil)
            }
            let outcome = v2WatchedWait(exitSemaphore, until: deadline, surfaceId: surfaceIdOut)
            if case .signaled = outcome { return result(waited: true) }
            SurfaceExitWaitRegistry.shared.removeWaiter(surfaceId: surfaceIdOut, token: exitWaiterToken)
            switch outcome {
            case .surfaceClosed: return result(waited: true, closed: true)
            case .clientGone: return v2ClientGoneError
            case .signaled, .timedOut:
                return .err(code: "timeout", message: "Surface did not exit before timeout", data: ["timeout_ms": timeoutMs])
            }
        }

        if let agentStateCondition {
            guard let agentStateWaiterToken else {
                return .err(code: "internal_error", message: "Failed to register agent_state watcher", data: nil)
            }
            let outcome = v2WatchedWait(agentStateSemaphore, until: deadline, surfaceId: surfaceIdOut)
            if case .signaled = outcome {
                return result(waited: true, agentState: resolvedAgentState, agentStateSource: resolvedAgentStateSource)
            }
            AgentStateWaitRegistry.shared.removeWaiter(surfaceId: surfaceIdOut, token: agentStateWaiterToken)
            if case .surfaceClosed = outcome { return result(waited: true, closed: true) }
            if case .clientGone = outcome { return v2ClientGoneError }
            return .err(
                code: "timeout",
                message: "Surface's agent_state did not reach '\(agentStateCondition.rawValue)' before timeout",
                data: ["timeout_ms": timeoutMs]
            )
        }

        // Pattern condition: poll on this connection's own thread (not main, not a shared
        // command queue -- see file header) until the regex matches new state or the deadline
        // passes. Each tick re-locates the surface by id in every window (not via the request's
        // workspace selector, which may now point at another selected workspace), so a surface
        // closed mid-wait resolves as `outcome: closed` instead of hanging until timeout.
        guard let regex else {
            return .err(code: "internal_error", message: "Missing compiled pattern", data: nil)
        }
        while Date() < deadline {
            Thread.sleep(forTimeInterval: Self.surfaceWaitPollInterval)
            if v2SocketClientDisconnected() { return v2ClientGoneError }

            var tickError: V2CallResult?
            var tickMatch: String?
            var surfaceClosed = false
            v2MainSync {
                guard let panel = self.v2WorkspaceContaining(surfaceId: surfaceIdOut)?.panels[surfaceIdOut] else {
                    surfaceClosed = true
                    return
                }
                guard let terminalPanel = panel as? TerminalPanel else {
                    tickError = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceIdOut.uuidString])
                    return
                }
                if let rejection = self.v2TerminalLockRejection(params: params, panel: terminalPanel) {
                    tickError = rejection
                    return
                }
                guard let text = self.v2SurfaceWaitReadText(terminalPanel: terminalPanel, lineLimit: lineLimit) else {
                    return
                }
                tickMatch = self.v2SurfaceWaitFirstMatch(regex: regex, in: text)
                if tickMatch != nil {
                    tickError = self.v2TerminalLockRejection(params: params, panel: terminalPanel)
                }
            }
            if surfaceClosed { return result(waited: true, closed: true) }
            if let tickError { return tickError }
            if let tickMatch { return result(waited: true, matched: tickMatch) }
        }

        return .err(code: "timeout", message: "Pattern did not match before timeout", data: ["timeout_ms": timeoutMs])
    }

    /// Reads the surface's current text (screen + scrollback) for pattern matching. Always
    /// includes scrollback so a marker that has already scrolled off-screen by the time we poll
    /// is still found. `lineLimit` bounds the read cost for very long-lived waits.
    ///
    /// Not `private`: also used by `TerminalController+Subscriptions.swift`'s output-event
    /// polling (#167), which reads the same point-in-time text for a different purpose (diffing
    /// against last-seen length rather than regex matching).
    func v2SurfaceWaitReadText(terminalPanel: TerminalPanel, lineLimit: Int?) -> String? {
        readTerminalText(
            terminalPanel: terminalPanel,
            includeScrollback: true,
            lineLimit: lineLimit ?? 2000
        )
    }

    private func v2SurfaceWaitFirstMatch(regex: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let matchRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[matchRange])
    }
}
