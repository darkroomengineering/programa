// Agent status badges (issue #164).
//
// Status authority is tiered (see `AgentStateSource`): OSC 7501 program status, then lifecycle
// hooks (Claude Code, Codex, OpenCode, installed via CLI+Hooks.swift), then screen-manifest
// inference (AgentScreenDetectionEngine.swift) as the fallback for surfaces no hook reports on.
//
// Strict-blocked rule for hooks: `.blocked` is only ever set by an explicit hook report of a
// permission/approval/question prompt (see CLI+Hooks.swift's summarizeAgentHookNotification /
// classifyAgentNotification, and OpenCode's permission.asked event, which is unconditionally
// a permission prompt). Anything ambiguous or unclassified defaults to `.idle` — a false
// "blocked" trains users to ignore the badge.
import Bonsplit
import Foundation

/// Per-surface agent activity state. A surface with no entry has no detected agent (or it
/// hasn't reported yet) and shows no badge at all — distinct from `.idle`, which means a
/// reporter explicitly reported rest.
enum AgentActivityState: String, Codable, CaseIterable, Sendable {
    case working
    case blocked
    case idle

    /// Worst-first ordering used to aggregate multiple surfaces into one workspace-level
    /// badge: a single blocked surface makes the whole workspace read as blocked, even if
    /// other surfaces are idle/working.
    fileprivate var severity: Int {
        switch self {
        case .blocked: return 2
        case .working: return 1
        case .idle: return 0
        }
    }

    /// Combines two states, keeping the higher-severity one (blocked > working > idle).
    func aggregating(with other: AgentActivityState) -> AgentActivityState {
        severity >= other.severity ? self : other
    }
}

/// Which tier reported a surface's current `AgentActivityState` (see
/// docs/plans/screen-manifest-detection.md). Additive sibling to `agent_state`
/// wherever it appears on the wire (`surface.list`/`surface.wait`/`subscribe`) — `agent_state`
/// itself never changes shape, per docs/socket-api.md's "never repurpose an existing
/// field" discipline and the exact-string-equality tests that already assert on it.
///
/// Hooks always win: `Workspace.updatePanelAgentState` (Workspace+SidebarTelemetry.swift)
/// silently drops an `.inferred` write when the surface's currently recorded source is
/// `.hooks` — a hook-managed surface's state is authoritative the instant a hook speaks, and
/// the screen-manifest engine should not even be sampling it (see
/// AgentScreenDetectionEngine.swift's Phase A demotion).
enum AgentStateSource: String, Codable, CaseIterable, Sendable {
    case hooks
    case inferred
    /// OSC 7501 program status reported by the program itself. Outranks hooks while the root
    /// record is active (see `Workspace.updatePanelAgentState`).
    case program

    /// Authority order: program 2, hooks 1, inferred 0.
    var rank: Int {
        switch self {
        case .program: return 2
        case .hooks: return 1
        case .inferred: return 0
        }
    }
}

/// Identifies the process/session behind a reported `AgentPresence`, when known. Hook reports
/// (source `.hooks`) may carry a session id and/or pid; screen-inferred reports (source
/// `.inferred`) never carry one, since there is no session to key on. Used for liveness
/// sweeping (`sweepStaleAgentPIDs`) and future per-session disambiguation.
struct AgentSessionKey: Equatable, Hashable, Sendable, Codable {
    let provider: String
    let sessionId: String?
    let pid: pid_t?
}

/// One surface's agent activity, with the provenance and timestamp that let every
/// "needs-input" signal share a single write path. `Workspace.panelAgentPresence` is the
/// stored source of truth; `panelAgentStates`/`panelAgentStateSources` are derived, read-only
/// mirrors for the wire shapes and call sites.
struct AgentPresence: Equatable, Sendable {
    var state: AgentActivityState
    var source: AgentStateSource
    var lastEventAt: Date
    var sessionKey: AgentSessionKey?
    /// Manifest id of the agent the screen-manifest engine recognized (`.inferred` source only;
    /// inferred reports carry no session key, so this is the only record of who the agent is).
    var inferredAgent: String?
    /// Pid of the foreground process that made `inferredAgent` known, when the process scan
    /// found one; the tab icon falls back to the app that process runs from.
    var inferredPid: pid_t?
    /// The root record's state when `source == .program`; `state` holds its legacy projection
    /// (done and error both read as `.idle`). Nil for every other source.
    var programState: ProgramStatusState?
    /// What event routes see of this agent, kept beside the displayed state above. Nil when no
    /// trusted reporter has spoken since the presence was created.
    var route: RouteAgentPresence?
    /// Whether a trusted reporter made this agent known, so its end may fire `run` and `review`
    /// routes. A signed program report always sets `route`, and socket reports are hooks reports.
    var hasTrustedOrigin: Bool { route != nil || source == .hooks }
    /// Set by the watchdog sweep once `isStale` first turns true, and reset by every write.
    /// Staleness itself is computed from `lastEventAt`; this stored flag only makes the
    /// transition a real value change, so the `removeDuplicates` sidebar publisher fires.
    var staleObserved: Bool = false

    /// 10 minutes: a hook-managed agent is expected to report at least once in this window
    /// while non-idle (tool calls, turn boundaries). Idle is the resting value and never
    /// goes stale -- there is nothing pending to time out.
    static let staleThreshold: TimeInterval = 600

    /// True when this presence is non-idle and hasn't been refreshed within `threshold`.
    /// Staleness never clears presence on its own; it only dims/suffixes the indicator.
    /// Program presence is never stale: OSC 7501 has no heartbeat, so a long build that reported
    /// `working` once is still working.
    func isStale(now: Date, threshold: TimeInterval = AgentPresence.staleThreshold) -> Bool {
        source != .program && state != .idle && now.timeIntervalSince(lastEventAt) > threshold
    }
}

/// The agent as event routes see it: only reports from a reporter that cannot be faked by
/// terminal output, hooks over the socket or OSC 7501 carrying the surface's token
/// (`ProgramStatusToken`). An unsigned OSC 7501 report (Claude Code's own status, or bytes
/// anything in the terminal printed) can own the displayed state but never this one, so it can
/// never name a writer for a route or end the work a held `send` or `prompt` waits on.
struct RouteAgentPresence: Equatable, Sendable {
    var state: AgentActivityState
    /// `.hooks` or `.program`; a `.program` route presence is always a signed one.
    var source: AgentStateSource
    /// Hooks only, resolved like `AgentPresence.sessionKey`.
    var sessionKey: AgentSessionKey?

    /// Whether its reporter names itself: a signed program, or hooks with a session id.
    var writerIdentified: Bool {
        source == .program || !(sessionKey?.sessionId ?? "").isEmpty
    }
}

extension AgentPresence {
    /// Worst-first ordering for the sidebar badge: blocked > working > error > done > idle.
    /// Error and done rank inside the idle tier, so a blocked or working sibling still wins.
    fileprivate var indicatorSeverity: Int {
        let tierBonus: Int
        switch programState {
        case .error: tierBonus = 2
        case .done: tierBonus = 1
        default: tierBonus = 0
        }
        return state.severity * 10 + (state == .idle ? tierBonus : 0)
    }
}

/// The single derived glyph/label/tint for a workspace's aggregate agent state, derived once from
/// `panelAgentStates`, `statusEntries["claude_code"]`, and the notification subtitle
/// so no consumer renders them independently. `TabItemView` is the only consumer.
struct SidebarAgentIndicator: Equatable {
    enum Tint: Equatable {
        case blocked
        case working
        case idle
        case done
        case error
    }

    let systemImage: String
    let label: String
    let tint: Tint
    let isStale: Bool
    /// Last report from the winning presence. Same-state heartbeats refresh it, so it reads as
    /// "time since the agent last reported", not "time in this state".
    let lastEventAt: Date
    /// Logo of the winning presence's agent, nil when unknown. Read from the terminal tab, where
    /// presence writes resolve it once.
    let agentIcon: AgentIcon?

    /// Aggregates every surface's presence worst-first (blocked > working > idle), exactly as
    /// `Workspace.aggregateAgentState` does, and returns `nil` when the workspace has no
    /// presence at all (no badge should render). The stale flag reflects only the presence that
    /// won the aggregation, not every surface.
    @MainActor
    static func make(for workspace: Workspace, now: Date = Date()) -> SidebarAgentIndicator? {
        let winnerEntry = workspace.panelAgentPresence.reduce(nil as (key: UUID, value: AgentPresence)?) { partial, entry in
            guard let partial else { return entry }
            let presence = entry.value
            if presence.indicatorSeverity != partial.value.indicatorSeverity {
                return presence.indicatorSeverity > partial.value.indicatorSeverity ? entry : partial
            }
            // Equal severity: the freshest report wins, so dictionary order never decides the
            // stale flag.
            return presence.lastEventAt > partial.value.lastEventAt ? entry : partial
        }
        guard let winnerEntry else { return nil }
        let winner = winnerEntry.value
        let lastEventAt = winner.lastEventAt
        let agentIcon = workspace.syncedTerminalTabAgentIcon(forPanelId: winnerEntry.key)

        let isStale = winner.isStale(now: now)
        switch winner.state {
        case .blocked:
            return SidebarAgentIndicator(
                systemImage: "exclamationmark.circle.fill",
                label: isStale
                    ? String(localized: "sidebar.agentIndicator.needsInputStale", defaultValue: "Needs input (stale)")
                    : String(localized: "sidebar.agentIndicator.needsInput", defaultValue: "Needs input"),
                tint: .blocked,
                isStale: isStale,
                lastEventAt: lastEventAt,
                agentIcon: agentIcon
            )
        case .working:
            return SidebarAgentIndicator(
                systemImage: "bolt.fill",
                label: isStale
                    ? String(localized: "sidebar.agentIndicator.workingStale", defaultValue: "Working (stale)")
                    : String(localized: "sidebar.agentIndicator.working", defaultValue: "Working"),
                tint: .working,
                isStale: isStale,
                lastEventAt: lastEventAt,
                agentIcon: agentIcon
            )
        case .idle where winner.programState == .done:
            return SidebarAgentIndicator(
                systemImage: "checkmark.circle.fill",
                label: String(localized: "sidebar.agentIndicator.done", defaultValue: "Done"),
                tint: .done,
                isStale: false,
                lastEventAt: lastEventAt,
                agentIcon: agentIcon
            )
        case .idle where winner.programState == .error:
            return SidebarAgentIndicator(
                systemImage: "xmark.octagon.fill",
                label: String(localized: "sidebar.agentIndicator.error", defaultValue: "Error"),
                tint: .error,
                isStale: false,
                lastEventAt: lastEventAt,
                agentIcon: agentIcon
            )
        case .idle:
            return SidebarAgentIndicator(
                systemImage: "moon.fill",
                label: String(localized: "sidebar.agentIndicator.idle", defaultValue: "Idle"),
                tint: .idle,
                isStale: false,
                lastEventAt: lastEventAt,
                agentIcon: agentIcon
            )
        }
    }
}

extension Workspace {
    /// Worst-of aggregate agent state across every surface in this workspace, or `nil` if
    /// no surface has a hook-managed agent state at all (no badge should render).
    var aggregateAgentState: AgentActivityState? {
        panelAgentStates.values.reduce(nil) { partial, state in
            guard let partial else { return state }
            return partial.aggregating(with: state)
        }
    }

    var hasBlockedAgentSurface: Bool {
        panelAgentStates.values.contains(.blocked)
    }

    /// Counts the working and blocked agents among `panelIds`, read the way routes see them.
    func closeAgentSummary(panelIds: some Sequence<UUID>) -> CloseAgentSummary {
        panelIds.reduce(into: CloseAgentSummary()) { summary, panelId in
            switch routeAgentState(panelId: panelId) {
            case .working?: summary.working += 1
            case .blocked?: summary.blocked += 1
            case .idle?, nil: break
            }
        }
    }

    var closeAgentSummary: CloseAgentSummary { closeAgentSummary(panelIds: panels.keys) }
}

/// What a close would stop: the working and blocked agents among the panels being closed.
/// Every close-confirmation dialog words its agent text through this type. It only words the
/// dialog; whether a dialog shows at all stays with `Workspace.panelNeedsConfirmClose`.
struct CloseAgentSummary {
    var working = 0
    var blocked = 0

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(working: lhs.working + rhs.working, blocked: lhs.blocked + rhs.blocked)
    }

    /// The tab dialog's message for one panel, or nil when its agent is idle or absent.
    static func panelMessage(_ state: AgentActivityState?, panelName: String?) -> String? {
        switch (state, panelName) {
        case (.working?, let name?):
            return String(
                localized: "dialog.closeTab.agentWorkingNamed",
                defaultValue: "An agent in \"\(name)\" is still working. Closing it stops the agent."
            )
        case (.working?, nil):
            return String(
                localized: "dialog.closeTab.agentWorking",
                defaultValue: "An agent in this tab is still working. Closing it stops the agent."
            )
        case (.blocked?, let name?):
            return String(
                localized: "dialog.closeTab.agentBlockedNamed",
                defaultValue: "An agent in \"\(name)\" is waiting for input. Closing it stops the agent."
            )
        case (.blocked?, nil):
            return String(
                localized: "dialog.closeTab.agentBlocked",
                defaultValue: "An agent in this tab is waiting for input. Closing it stops the agent."
            )
        case (.idle?, _), (nil, _):
            return nil
        }
    }

    /// Puts the agent count sentence ahead of a multi-panel dialog's message; returns the message
    /// unchanged when no agent is working or blocked.
    func prefixing(_ message: String) -> String {
        var sentences: [String] = []
        if working > 0 {
            sentences.append(working == 1
                ? String(localized: "dialog.close.agentsWorking.one", defaultValue: "1 agent is still working.")
                : String(
                    format: String(localized: "dialog.close.agentsWorking.other", defaultValue: "%lld agents are still working."),
                    locale: .current,
                    Int64(working)
                ))
        }
        if blocked > 0 {
            sentences.append(blocked == 1
                ? String(localized: "dialog.close.agentsBlocked.one", defaultValue: "1 agent is waiting for input.")
                : String(
                    format: String(localized: "dialog.close.agentsBlocked.other", defaultValue: "%lld agents are waiting for input."),
                    locale: .current,
                    Int64(blocked)
                ))
        }
        guard !sentences.isEmpty else { return message }
        return sentences.joined(separator: " ") + "\n\n" + message
    }
}
