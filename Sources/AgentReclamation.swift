import AppKit
import Bonsplit
import Darwin
import Foundation

nonisolated enum AgentReclamationMemoryPressure: Sendable, Equatable {
    case normal
    case warning
    case critical
}

nonisolated struct AgentReclamationCandidate: Equatable, Sendable {
    let panelId: UUID
    let workspaceId: UUID
    let pid: pid_t
    let provider: String
    let isVisible: Bool
    let isFocused: Bool
    let isIdle: Bool
    let idleSince: Date?
    let canResume: Bool
    let hasActiveHelpers: Bool
    let hasPendingDecision: Bool
}

nonisolated struct AgentReclamationPolicy: Equatable, Sendable {
    var enabled: Bool = true
    var idleGraceSeconds: TimeInterval = 15 * 60
    var warningGraceSeconds: TimeInterval = 2 * 60
    var criticalGraceSeconds: TimeInterval = 30
    var maxReclaimsPerSweep: Int = 4

    static let `default` = AgentReclamationPolicy()

    init(
        enabled: Bool = true,
        idleGraceSeconds: TimeInterval = 15 * 60,
        warningGraceSeconds: TimeInterval = 2 * 60,
        criticalGraceSeconds: TimeInterval = 30,
        maxReclaimsPerSweep: Int = 4
    ) {
        self.enabled = enabled
        self.idleGraceSeconds = idleGraceSeconds
        self.warningGraceSeconds = warningGraceSeconds
        self.criticalGraceSeconds = criticalGraceSeconds
        self.maxReclaimsPerSweep = maxReclaimsPerSweep
    }

    func graceSeconds(for pressure: AgentReclamationMemoryPressure) -> TimeInterval {
        switch pressure {
        case .normal: return idleGraceSeconds
        case .warning: return warningGraceSeconds
        case .critical: return criticalGraceSeconds
        }
    }
}

nonisolated enum AgentReclamationPlanner {
    static func selectReclaimable(
        candidates: [AgentReclamationCandidate],
        now: Date,
        pressure: AgentReclamationMemoryPressure,
        policy: AgentReclamationPolicy
    ) -> [AgentReclamationCandidate] {
        guard policy.enabled, policy.maxReclaimsPerSweep > 0 else { return [] }

        let effectiveGrace = max(0, policy.graceSeconds(for: pressure))

        let eligible = candidates.compactMap { candidate -> (candidate: AgentReclamationCandidate, idleSince: Date)? in
            guard candidate.isIdle,
                  !candidate.isFocused,
                  candidate.canResume,
                  !candidate.hasActiveHelpers,
                  !candidate.hasPendingDecision,
                  candidate.pid > 0,
                  let idleSince = candidate.idleSince else {
                return nil
            }
            if candidate.isVisible, pressure != .critical {
                return nil
            }
            guard now.timeIntervalSince(idleSince) >= effectiveGrace else {
                return nil
            }
            return (candidate, idleSince)
        }

        let sorted = eligible.sorted { lhs, rhs in
            if lhs.idleSince != rhs.idleSince {
                return lhs.idleSince < rhs.idleSince
            }
            return lhs.candidate.panelId.uuidString < rhs.candidate.panelId.uuidString
        }

        return Array(sorted.prefix(policy.maxReclaimsPerSweep).map(\.candidate))
    }
}

nonisolated struct ReclaimedAgentRecord: Equatable, Sendable {
    let panelId: UUID
    let workspaceId: UUID
    let provider: String
    let sessionId: String
    let cwd: String?
    let reclaimedAt: Date
}

/// Reclaims idle, resumable background agent processes to free RAM and transparently resumes
/// their session when the user returns to the panel.
@MainActor
final class AgentReclamationController {
    static let shared = AgentReclamationController()

    static let sweepIntervalSeconds: Int = 60
    static let sweepLeewaySeconds: Int = 10
    static let intentionalExitTTL: TimeInterval = 30

    var policy: AgentReclamationPolicy = .default
    private(set) var reclaimedPanels: [UUID: ReclaimedAgentRecord] = [:]

    private var intentionalExits: [UUID: Date] = [:]
    private var intentionalPIDs: [pid_t: Date] = [:]
    private var intentionalPIDByPanel: [UUID: pid_t] = [:]

    private final class WeakTabManagerBox {
        weak var value: TabManager?
        init(_ value: TabManager) { self.value = value }
    }

    private var registeredTabManagers: [WeakTabManagerBox] = []
    private let timerQueue = DispatchQueue(label: "com.darkroom.programa.agent-reclamation", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var isStarted = false
    private let sendSignal: (pid_t, Int32) -> Int32

    init(sendSignal: @escaping (pid_t, Int32) -> Int32 = { Darwin.kill($0, $1) }) {
        self.sendSignal = sendSignal
    }

    func start(tabManager: TabManager) {
        guard !SessionMachineryGate.isUnitTesting else { return }
        registerTabManager(tabManager)
        guard !isStarted else { return }
        isStarted = true
        startSweepTimer()
        startMemoryPressureMonitoring()
    }

    private func registerTabManager(_ tabManager: TabManager) {
        registeredTabManagers.removeAll { $0.value == nil }
        guard !registeredTabManagers.contains(where: { $0.value === tabManager }) else { return }
        registeredTabManagers.append(WeakTabManagerBox(tabManager))
    }

    private func startSweepTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(
            deadline: .now() + .seconds(Self.sweepIntervalSeconds),
            repeating: .seconds(Self.sweepIntervalSeconds),
            leeway: .seconds(Self.sweepLeewaySeconds)
        )
        timer.setEventHandler { [weak self] in
            let now = Date()
            Task { @MainActor [weak self] in
                self?.sweep(now: now, pressure: .normal)
            }
        }
        timer.resume()
        self.timer = timer
    }

    private func startMemoryPressureMonitoring() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let event = self.memoryPressureSource?.data ?? .warning
                let pressure: AgentReclamationMemoryPressure = event.contains(.critical) ? .critical : .warning
                self.sweep(now: Date(), pressure: pressure)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    func sweep(now: Date = Date(), pressure: AgentReclamationMemoryPressure = .normal) {
        pruneIntentionalExits(now: now)
        guard policy.enabled else { return }

        var candidates: [AgentReclamationCandidate] = []
        var workspaceById: [UUID: Workspace] = [:]

        for tabManager in allTabManagers() where !tabManager.isStopped {
            for workspace in tabManager.tabs {
                workspaceById[workspace.id] = workspace
                let isWorkspaceSelected = tabManager.selectedTabId == workspace.id
                let visiblePanelIds = isWorkspaceSelected ? workspace.renderedVisiblePanelIdsForCurrentLayout() : []
                let focusedPanelId = isWorkspaceSelected ? workspace.focusedPanelId : nil

                for (panelId, presence) in workspace.panelAgentPresence {
                    guard reclaimedPanels[panelId] == nil,
                          let terminalPanel = workspace.terminalPanel(for: panelId) else { continue }

                    let provider = presence.sessionKey?.provider
                        ?? AgentResumeStore.shared.target(panelId: panelId)?.provider
                        ?? presence.inferredAgent
                        ?? ""
                    let pid = resolvedAgentPID(panelId: panelId, presence: presence, provider: provider, in: workspace)
                    let rootPid = terminalPanel.surface.surface.map { ghostty_surface_child_pid($0) } ?? -1
                    let safePid: pid_t = (pid > 0 && (rootPid <= 0 || pid != rootPid)) ? pid : 0

                    let effectiveState = presence.route?.state ?? presence.state
                    let isIdle = presence.state == .idle && effectiveState == .idle
                    let idleSince: Date? = isIdle ? presence.lastEventAt : nil
                    let isFocused = isWorkspaceSelected && focusedPanelId == panelId
                    let isVisible = (isWorkspaceSelected && visiblePanelIds.contains(panelId))
                        || terminalPanel.surface.isRendererPortalVisible
                    let canResume = terminalPanel.surface.hasLiveSurface
                        && workspace.agentResumeLine(panelId: panelId) != nil
                    let hasActiveHelpers = panelHasActiveHelpers(
                        panelId: panelId,
                        sessionId: presence.sessionKey?.sessionId,
                        in: workspace
                    )
                    let hasPendingDecision = panelHasPendingDecision(
                        panelId: panelId,
                        terminalPanel: terminalPanel,
                        presence: presence,
                        in: workspace
                    )

                    candidates.append(
                        AgentReclamationCandidate(
                            panelId: panelId,
                            workspaceId: workspace.id,
                            pid: safePid,
                            provider: provider,
                            isVisible: isVisible,
                            isFocused: isFocused,
                            isIdle: isIdle,
                            idleSince: idleSince,
                            canResume: canResume,
                            hasActiveHelpers: hasActiveHelpers,
                            hasPendingDecision: hasPendingDecision
                        )
                    )
                }
            }
        }

        let selected = AgentReclamationPlanner.selectReclaimable(
            candidates: candidates,
            now: now,
            pressure: pressure,
            policy: policy
        )
        for candidate in selected {
            guard let workspace = workspaceById[candidate.workspaceId] else { continue }
            _ = reclaim(candidate: candidate, in: workspace, now: now)
        }
    }

    @discardableResult
    func reclaim(candidate: AgentReclamationCandidate, in workspace: Workspace, now: Date = Date()) -> Bool {
        pruneIntentionalExits(now: now)
        guard candidate.pid > 0,
              let target = AgentResumeStore.shared.target(panelId: candidate.panelId),
              let line = AgentResumeCommand.line(for: target, paneDirectory: workspace.panelDirectories[candidate.panelId]),
              !line.isEmpty,
              !AgentResumeCommand.claudeTranscriptIsMissing(for: target) else {
            return false
        }

        // Never signal the pane's root shell process, and fail closed unless live process identity
        // confirms the target PID is still an expected agent/runtime descendant of this pane.
        guard let terminalPanel = workspace.terminalPanel(for: candidate.panelId),
              let surfaceHandle = terminalPanel.surface.surface else {
            dilog(
                "reclamation",
                "skipped panel=\(candidate.panelId.uuidString.prefix(8)) pid=\(candidate.pid) reason=missing_surface"
            )
            return false
        }
        let rawRootPid = ghostty_surface_child_pid(surfaceHandle)
        let rootPid: pid_t = rawRootPid > 0 && rawRootPid <= Int64(pid_t.max) ? pid_t(rawRootPid) : -1
        let effectiveProvider = candidate.provider.isEmpty ? target.provider : candidate.provider
        guard rootPid > 0,
              rootPid != candidate.pid,
              Self.verifyLiveAgentProcess(pid: candidate.pid, rootPid: rootPid, provider: effectiveProvider) else {
            dilog(
                "reclamation",
                "skipped panel=\(candidate.panelId.uuidString.prefix(8)) pid=\(candidate.pid) rootPid=\(rootPid) provider=\(effectiveProvider) reason=pid_identity_mismatch"
            )
            return false
        }

        // Mark intentional exit BEFORE signaling so AgentInterruptionTracker suppresses the
        // unexpected-exit banner even if the exit notification arrives immediately.
        markIntentionalExit(panelId: candidate.panelId, pid: candidate.pid, now: now)

        // Ensure leftover child processes (e.g. MCP servers) are reaped after the agent exits.
        LeftoverProcessReaper.shared.trackAgent(pid: candidate.pid)

        guard sendSignal(candidate.pid, SIGTERM) == 0 else {
            _ = consumeIntentionalExit(panelId: candidate.panelId, pid: candidate.pid, now: now)
            return false
        }

        reclaimedPanels[candidate.panelId] = ReclaimedAgentRecord(
            panelId: candidate.panelId,
            workspaceId: candidate.workspaceId,
            provider: target.provider,
            sessionId: target.sessionId,
            cwd: target.cwd ?? workspace.panelDirectories[candidate.panelId],
            reclaimedAt: now
        )
        SeatScopeRegistry.shared.reap(panelId: candidate.panelId, reason: "agent.reclaimed")
        SeatScopeRegistry.shared.reap(seatId: candidate.panelId.uuidString, reason: "agent.reclaimed")
        dilog(
            "reclamation",
            "reclaimed panel=\(candidate.panelId.uuidString.prefix(8)) pid=\(candidate.pid) provider=\(target.provider)"
        )
#if DEBUG
        dlog(
            "agent.reclaim panel=\(candidate.panelId.uuidString.prefix(5)) " +
            "pid=\(candidate.pid) provider=\(target.provider)"
        )
#endif
        return true
    }

    func markIntentionalExit(panelId: UUID, pid: pid_t?, now: Date = Date()) {
        pruneIntentionalExits(now: now)
        intentionalExits[panelId] = now
        if let pid, pid > 0 {
            intentionalPIDs[pid] = now
            intentionalPIDByPanel[panelId] = pid
        }
    }

    func consumeIntentionalExit(panelId: UUID, pid: pid_t?, now: Date = Date()) -> Bool {
        pruneIntentionalExits(now: now)
        let matchedPanel = intentionalExits.removeValue(forKey: panelId) != nil
        let linkedPid = intentionalPIDByPanel.removeValue(forKey: panelId)
        var matchedPID = false
        if let pid, pid > 0 {
            matchedPID = intentionalPIDs.removeValue(forKey: pid) != nil
            if !matchedPanel,
               let owningPanel = intentionalPIDByPanel.first(where: { $0.value == pid })?.key {
                intentionalPIDByPanel.removeValue(forKey: owningPanel)
                intentionalExits.removeValue(forKey: owningPanel)
            }
        }
        if let linkedPid, linkedPid != pid {
            intentionalPIDs.removeValue(forKey: linkedPid)
        }
        return matchedPanel || matchedPID
    }

    func isReclaimed(panelId: UUID) -> Bool {
        reclaimedPanels[panelId] != nil
    }

    func clearReclaimed(panelId: UUID) {
        reclaimedPanels.removeValue(forKey: panelId)
    }

    @discardableResult
    func resumeIfReclaimed(panelId: UUID, in workspace: Workspace) -> Bool {
        guard reclaimedPanels[panelId] != nil else { return false }
        guard let terminalPanel = workspace.terminalPanel(for: panelId),
              terminalPanel.surface.hasLiveSurface else {
            return false
        }
        // Wait for the reclaimed agent to finish exiting if the shell still reports an active
        // command or live agent presence; never type a resume command into a running process.
        guard workspace.panelAgentPresence[panelId] == nil,
              workspace.panelShellActivityStates[panelId] != .commandRunning else {
            return false
        }
        guard let target = AgentResumeStore.shared.target(panelId: panelId),
              let line = AgentResumeCommand.line(for: target, paneDirectory: workspace.panelDirectories[panelId]),
              !AgentResumeCommand.claudeTranscriptIsMissing(for: target) else {
            reclaimedPanels.removeValue(forKey: panelId)
            return false
        }
        reclaimedPanels.removeValue(forKey: panelId)
        if workspace.interruptedAgentPanels[panelId] != nil {
            workspace.interruptedAgentPanels.removeValue(forKey: panelId)
        }
        terminalPanel.sendInput(line + "\r")
        dilog("reclamation", "resumed panel=\(panelId.uuidString.prefix(8)) provider=\(target.provider)")
#if DEBUG
        dlog("agent.reclaim.resume panel=\(panelId.uuidString.prefix(5)) provider=\(target.provider)")
#endif
        return true
    }

    private func pruneIntentionalExits(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.intentionalExitTTL)
        intentionalExits = intentionalExits.filter { $0.value > cutoff }
        intentionalPIDs = intentionalPIDs.filter { $0.value > cutoff }
        intentionalPIDByPanel = intentionalPIDByPanel.filter {
            intentionalExits[$0.key] != nil || intentionalPIDs[$0.value] != nil
        }
    }

    private func allTabManagers() -> [TabManager] {
        registeredTabManagers.removeAll { $0.value == nil }
        var managers: [TabManager] = registeredTabManagers.compactMap(\.value)
        if let app = AppDelegate.shared {
            managers.append(contentsOf: app.mainWindowContexts.values.map(\.tabManager))
            if let manager = app.tabManager { managers.append(manager) }
        }
        if let manager = TerminalController.shared.tabManager { managers.append(manager) }
        var seen = Set<ObjectIdentifier>()
        return managers.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    private func resolvedAgentPID(
        panelId: UUID,
        presence: AgentPresence,
        provider: String,
        in workspace: Workspace
    ) -> pid_t {
        if let pid = presence.sessionKey?.pid, pid > 0 {
            return pid
        }
        if let pid = presence.inferredPid, pid > 0 {
            return pid
        }
        guard let pidKey = Self.agentPIDKey(forProvider: provider),
              let pid = workspace.agentPIDs[pidKey], pid > 0 else {
            return 0
        }
        let matchingPanels = workspace.panelAgentPresence.filter { key, value in
            value.sessionKey?.pid == nil
                && Self.agentPIDKey(
                    forProvider: value.sessionKey?.provider
                        ?? AgentResumeStore.shared.target(panelId: key)?.provider
                        ?? value.inferredAgent
                        ?? ""
                ) == pidKey
        }
        return matchingPanels.count == 1 ? pid : 0
    }

    private func panelHasActiveHelpers(panelId: UUID, sessionId: String?, in workspace: Workspace) -> Bool {
        let socketRecords = AgentSupervisionRegistry.shared.records(
            workspaceIds: [workspace.id],
            includeFinished: false,
            shared: false
        )
        if socketRecords.contains(where: { record in
            record.surfaceId == panelId
                || (sessionId != nil && record.session == sessionId)
                || (record.surfaceId == nil && record.placement == .runsWithParent)
        }) {
            return true
        }
        let surfaceHelpers = AgentSupervisionRegistry.shared.helperRecords(
            workspaceId: workspace.id,
            surfaceIds: [panelId]
        )
        return surfaceHelpers.contains { !$0.state.isFinished && ($0.surfaceId == panelId || $0.surfaceId == nil) }
    }

    private func panelHasPendingDecision(
        panelId: UUID,
        terminalPanel: TerminalPanel,
        presence: AgentPresence,
        in workspace: Workspace
    ) -> Bool {
        if presence.state == .blocked || presence.route?.state == .blocked {
            return true
        }
        if terminalPanel.surface.draftGate.isPromptShowing
            || terminalPanel.surface.activePromptHold() != nil
            || terminalPanel.programStatus.root?.kind == .auth {
            return true
        }
        if GlobalWorkspaceAccess.shared.hasPromptUp(workspaceID: workspace.id, surfaceID: panelId) {
            return true
        }
        if TerminalNotificationStore.shared.notifications.contains(where: { notification in
            notification.tabId == workspace.id
                && notification.surfaceId == panelId
                && !notification.isRead
                && (notification.promptKind != nil || notification.request != nil)
        }) {
            return true
        }
        return false
    }

    private nonisolated static func agentPIDKey(forProvider provider: String) -> String? {
        switch provider {
        case "claude-code", "claude": return "claude_code"
        case "codex": return "codex"
        case "opencode": return "opencode"
        default: return nil
        }
    }

    nonisolated static func verifyLiveAgentProcess(pid: pid_t, rootPid: pid_t, provider: String) -> Bool {
        guard pid > 0, rootPid > 0, pid != rootPid else { return false }
        guard let targetInfo = bsdProcessInfo(pid: pid), targetInfo.pbi_uid == getuid() else {
            return false
        }

        // 1. Walk up to 16 parent hops to confirm `pid` is a descendant of `rootPid`.
        var isDescendant = false
        var currentPid = pid_t(targetInfo.pbi_ppid)
        for _ in 0..<16 {
            if currentPid == rootPid {
                isDescendant = true
                break
            }
            guard currentPid > 1 else { break }
            guard let parentInfo = bsdProcessInfo(pid: currentPid) else { break }
            let nextParent = pid_t(parentInfo.pbi_ppid)
            guard nextParent > 0, nextParent != currentPid else { break }
            currentPid = nextParent
        }
        guard isDescendant else { return false }

        // 2. Verify live process name (`pbi_name` / `pbi_comm`) matches an expected agent/runtime executable.
        let expectedTokens = expectedExecutableTokens(forProvider: provider)
        guard !expectedTokens.isEmpty else { return false }

        let names = processNames(from: targetInfo)
        let candidates = [names.name.lowercased(), names.comm.lowercased()].filter { !$0.isEmpty }
        if candidates.contains(where: { candidateName in
            expectedTokens.contains { token in
                candidateName.hasPrefix(token) || candidateName.contains(token)
            }
        }) {
            return true
        }

        // Native Claude installs may execute a versioned binary under `.../claude/versions/<semver>`.
        let normalizedProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedProvider == "claude" || normalizedProvider == "claude-code",
           let executablePath = processExecutablePath(pid: pid)?.lowercased(),
           executablePath.contains("/claude/versions/") {
            return true
        }

        return false
    }

    private nonisolated static func bsdProcessInfo(pid: pid_t) -> proc_bsdinfo? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return info
    }

    private nonisolated static func processNames(from info: proc_bsdinfo) -> (name: String, comm: String) {
        let name: String = withUnsafeBytes(of: info.pbi_name) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let comm: String = withUnsafeBytes(of: info.pbi_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return (name, comm)
    }

    private nonisolated static func processExecutablePath(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = buffer.withUnsafeMutableBytes {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard count > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private nonisolated static func expectedExecutableTokens(forProvider provider: String) -> [String] {
        switch provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude-code", "claude":
            return ["claude", "node", "bun", "deno"]
        case "codex":
            return ["codex", "node", "bun", "deno"]
        case "opencode":
            return ["opencode", "node", "bun", "deno"]
        default:
            return []
        }
    }
}
