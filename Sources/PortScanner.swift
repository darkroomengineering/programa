import AppKit
import Darwin
import Foundation
import os

/// Batched port scanner: one coalesced in-process libproc pass instead of per-shell scanning.
///
/// Each shell sends a lightweight `report_tty` + `ports_kick` over the socket.
/// PortScanner coalesces kicks across all panels, then runs a single pass over the
/// kernel process table (`sysctl`) and the listening TCP sockets of the matching pids
/// (`PROC_PIDLISTFDS` + `PROC_PIDFDSOCKETINFO`), covering every panel that needs
/// scanning. No subprocess is spawned.
///
/// Kick → coalesce → burst flow:
/// 1. `kick()` adds panel to `pendingKicks` set
/// 2. If no burst is active, starts a 200ms coalesce timer
/// 3. Coalesce fires → snapshots pending set → starts burst of 6 scans
/// 4. New kicks during burst merge into the active burst
/// 5. After last scan, if new kicks arrived, start a new coalesce cycle
final class PortScanner: @unchecked Sendable {
    static let shared = PortScanner()

    typealias AgentScanOverride = @Sendable (
        _ workspaceIds: Set<UUID>,
        _ agentPIDsByWorkspace: [UUID: Set<Int>]
    ) -> [UUID: Set<Int>]
    typealias AgentResultsValidatedHook = @Sendable (_ results: [(UUID, [Int])]) async -> Void
    typealias AgentResultsApplyCompletedHook = @Sendable (_ results: [(UUID, [Int])]) -> Void

    /// Callback delivers `(workspaceId, panelId, ports)` on the main actor.
    var onPortsUpdated: (@MainActor (_ workspaceId: UUID, _ panelId: UUID, _ ports: [Int]) -> Void)?
    /// Callback delivers workspace-scoped ports owned by tracked agents.
    var onAgentPortsUpdated: (@MainActor (_ workspaceId: UUID, _ ports: [Int]) -> Void)?
    /// Same scan results as `onPortsUpdated`, with the owning process of each port.
    var onPanelProcessesUpdated: (@MainActor (
        _ workspaceId: UUID, _ panelId: UUID, _ processes: [ListeningProcess]
    ) -> Void)?
    /// The commands of each panel's foreground job (`p_comm`), delivered for every scanned panel
    /// on every scan, an empty list when nothing runs. `processIDs` maps each lowercased command
    /// to its pid.
    var onPanelForegroundCommandsUpdated: (@MainActor (
        _ workspaceId: UUID, _ panelId: UUID, _ commands: [String], _ processIDs: [String: pid_t]
    ) -> Void)?
    /// Same scan results as `onAgentPortsUpdated`, with the owning process of each port.
    var onAgentProcessesUpdated: (@MainActor (_ workspaceId: UUID, _ processes: [ListeningProcess]) -> Void)?
    /// Provider returns tracked agent root PIDs for the given workspaces.
    var agentPIDsProvider: (@MainActor (_ workspaceIds: Set<UUID>) -> [UUID: Set<Int>])?

    // MARK: - State (guarded by `queue` unless noted)

    private let queue = DispatchQueue(label: "com.darkroom.programa.port-scanner", qos: .utility)

    /// TTY name per (workspace, panel).
    private var ttyNames: [PanelKey: String] = [:]

    /// Monotonic revision per workspace for tracked agent PID changes, guarded by this lock.
    private let agentRevisionByWorkspace = OSAllocatedUnfairLock(initialState: [UUID: UInt64]())

    /// Workspaces with active agent PID tracking that need background rescans.
    private var trackedAgentWorkspaces: Set<UUID> = []
    /// Keep known listeners fresh after the command-triggered burst ends.
    private var listeningPanels: Set<PanelKey> = []

    /// Panels whose shell reported a command start and has not yet reported its prompt. They keep
    /// the slow rescan alive, so a program a running command starts after the burst (`sleep 12;
    /// agy`) is still seen, and one that exits is noticed even without a prompt report.
    private var runningPanels: Set<PanelKey> = []

    /// Panels that requested a scan since the last coalesce snapshot.
    private var pendingKicks: Set<PanelKey> = []

    private var burstActive = false

    /// Invalidates burst callbacks and panel results queued before the final
    /// registered panel was removed. This state is owned by `queue`.
    private var burstGeneration: UInt64 = 0
    private var scheduledBurstTimers: [UUID: DispatchSourceTimer] = [:]

    /// Coalesce timer (200ms after first kick).
    private var coalesceTimer: DispatchSourceTimer?

    /// Periodic timer for tracked agents and terminals with known listeners.
    private var listenerScanTimer: DispatchSourceTimer?

    /// Whether the app has any visible (non-occluded) window. Guarded by `queue`.
    /// Starts `true` so the first tick before the observer reports in isn't skipped.
    private var appVisible = true

    /// Token for the occlusion-state observer registered in `init`.
    private var occlusionObserver: NSObjectProtocol?

    /// Test seams for deterministic agent-port scans and delivery ordering.
    private let agentScanOverride: AgentScanOverride?
    private let agentResultsValidatedHook: AgentResultsValidatedHook?
    private let agentResultsApplyCompletedHook: AgentResultsApplyCompletedHook?

    /// Burst scan offsets in seconds from the start of the burst.
    /// Each scan fires at this absolute offset; the recursive scheduler
    /// converts to relative delays between consecutive scans.
    private static let burstOffsets: [Double] = [0.5, 1.5, 3, 5, 7.5, 10]
    /// The burst covers interactive changes. The slower refresh catches agent
    /// listeners opened mid-command and known listeners that stop in the background.
    private static let listenerRescanInterval: TimeInterval = 10

    init(
        observesAppVisibility: Bool = true,
        agentScanOverride: AgentScanOverride? = nil,
        agentResultsValidatedHook: AgentResultsValidatedHook? = nil,
        agentResultsApplyCompletedHook: AgentResultsApplyCompletedHook? = nil
    ) {
        self.agentScanOverride = agentScanOverride
        self.agentResultsValidatedHook = agentResultsValidatedHook
        self.agentResultsApplyCompletedHook = agentResultsApplyCompletedHook
        if observesAppVisibility {
            registerOcclusionObserver()
        }
    }

    // MARK: - Public API

    struct PanelKey: Hashable, Sendable {
        let workspaceId: UUID
        let panelId: UUID
    }

    func registerTTY(workspaceId: UUID, panelId: UUID, ttyName: String) {
        queue.async { [self] in
            let key = PanelKey(workspaceId: workspaceId, panelId: panelId)
            guard ttyNames[key] != ttyName else { return }
            ttyNames[key] = ttyName
        }
    }

    func unregisterPanel(workspaceId: UUID, panelId: UUID) {
        queue.async { [self] in
            let key = PanelKey(workspaceId: workspaceId, panelId: panelId)
            ttyNames.removeValue(forKey: key)
            listeningPanels.remove(key)
            runningPanels.remove(key)
            updateListenerScanTimerLocked()
            pendingKicks.remove(key)
            if ttyNames.isEmpty {
                burstGeneration &+= 1
                scheduledBurstTimers.values.forEach { $0.cancel() }
                scheduledBurstTimers.removeAll()
                burstActive = false
                coalesceTimer?.cancel()
                coalesceTimer = nil
            } else if !pendingKicks.isEmpty, !burstActive {
                startCoalesce()
            }
        }
    }

    /// Records whether a panel's shell is running a command (shell integration's `command` and
    /// `refresh` kicks). Only a running panel is rescanned on the slow timer.
    func noteCommandState(workspaceId: UUID, panelId: UUID, running: Bool) {
        queue.async { [self] in
            let key = PanelKey(workspaceId: workspaceId, panelId: panelId)
            guard ttyNames[key] != nil else { return }
            if running { runningPanels.insert(key) } else { runningPanels.remove(key) }
            updateListenerScanTimerLocked()
        }
    }

    /// Whether the slow rescan still covers this panel once its startup burst ends.
    func rescansAfterBurst(workspaceId: UUID, panelId: UUID) -> Bool {
        let key = PanelKey(workspaceId: workspaceId, panelId: panelId)
        return queue.sync { runningPanels.contains(key) || listeningPanels.contains(key) }
    }

    func kick(workspaceId: UUID, panelId: UUID) {
        queue.async { [self] in
            let key = PanelKey(workspaceId: workspaceId, panelId: panelId)
            guard ttyNames[key] != nil else { return }
            pendingKicks.insert(key)

            if !burstActive {
                startCoalesce()
            }
            // If burst is active, the next scan iteration will pick up the new kick.
        }
    }

    @MainActor
    func refreshAgentPorts(workspaceId: UUID, agentPIDs: Set<Int>) {
        let agentRevision = nextAgentRevision(for: workspaceId)
        queue.async { [self] in
            refreshAgentPortsLocked(
                workspaceId: workspaceId,
                agentPIDs: agentPIDs,
                agentRevision: agentRevision
            )
        }
    }

    // MARK: - Coalesce + Burst

    private func startCoalesce() {
        // Already on `queue`.
        coalesceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.2)
        timer.setEventHandler { [weak self] in
            self?.coalesceTimerFired()
        }
        coalesceTimer = timer
        timer.resume()
    }

    private func coalesceTimerFired() {
        // Already on `queue`.
        coalesceTimer?.cancel()
        coalesceTimer = nil

        guard !pendingKicks.isEmpty else { return }
        burstActive = true
        runBurst(index: 0, generation: burstGeneration)
    }

    private func runBurst(index: Int, burstStart: DispatchTime? = nil, generation: UInt64) {
        // Already on `queue`.
        guard generation == burstGeneration else { return }
        guard index < Self.burstOffsets.count else {
            burstActive = false
            // If new kicks arrived during the burst, start a new coalesce cycle.
            if !pendingKicks.isEmpty {
                startCoalesce()
            }
            return
        }

        let start = burstStart ?? .now()
        let deadline = start + Self.burstOffsets[index]
        let timerID = UUID()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: deadline)
        timer.setEventHandler { [weak self, weak timer] in
            guard let self else { return }
            guard generation == self.burstGeneration else { return }
            self.scheduledBurstTimers.removeValue(forKey: timerID)
            timer?.cancel()
            self.runScan(generation: generation)
            self.runBurst(index: index + 1, burstStart: start, generation: generation)
        }
        scheduledBurstTimers[timerID] = timer
        timer.resume()
    }

    // MARK: - Scan

    private func runScan(generation requestedGeneration: UInt64? = nil) {
        // Already on `queue`. Snapshot which panels to scan and their TTYs.
        let generation = requestedGeneration ?? burstGeneration
        // We scan all registered panels, not just pending ones, since ports can
        // appear/disappear on any panel.
        let panelSnapshot = ttyNames

        guard !panelSnapshot.isEmpty else {
            pendingKicks.removeAll()
            return
        }

        // Clear pending kicks — they're accounted for in this scan.
        pendingKicks.removeAll()

        let workspaceIds = Set(panelSnapshot.keys.map(\.workspaceId))
        let agentRevisions = agentRevisionSnapshot(for: workspaceIds)
        guard let agentPIDsProvider, !workspaceIds.isEmpty else {
            finishScan(
                generation: generation,
                panelSnapshot: panelSnapshot,
                agentPIDsByWorkspace: [:],
                agentRevisions: agentRevisions
            )
            return
        }

        Task { [weak self] in
            guard let self else { return }
            let agentPIDsByWorkspace = await MainActor.run {
                agentPIDsProvider(workspaceIds)
            }
            self.queue.async { [weak self] in
                self?.finishScan(
                    generation: generation,
                    panelSnapshot: panelSnapshot,
                    agentPIDsByWorkspace: agentPIDsByWorkspace,
                    agentRevisions: agentRevisions
                )
            }
        }
    }

    private func finishScan(
        generation: UInt64,
        panelSnapshot: [PanelKey: String],
        agentPIDsByWorkspace: [UUID: Set<Int>],
        agentRevisions: [UUID: UInt64]
    ) {
        // A panel can close or change TTY while the agent PID snapshot is being fetched.
        let panelSnapshot = panelSnapshot.filter { ttyNames[$0.key] == $0.value }
        let workspaceIds = Set(agentRevisions.keys)

        let uniqueTTYs = Set(panelSnapshot.values)

        // 1. Kernel process table → pid→tty for the panel TTYs.
        // A failed read skips the cycle rather than publish "no ports" for every panel.
        guard let processTable = Self.processTable() else { return }
        let pidToTTY = Self.pidsByTTY(processTable: processTable, ttyNames: uniqueTTYs)
        let agentPidToWorkspaces = expandAgentProcessTree(
            agentPIDsByWorkspace: agentPIDsByWorkspace,
            processTable: processTable
        )

        let commandsByTTY = AgentProcessRecognition.foregroundCommands(processTable: processTable, pidToTTY: pidToTTY)
        let pidsByTTY = AgentProcessRecognition.foregroundPIDs(processTable: processTable, pidToTTY: pidToTTY)
        let panelCommands = panelSnapshot.map { ($0.key, commandsByTTY[$0.value] ?? [], pidsByTTY[$0.value] ?? [:]) }

        let allPids = Set(pidToTTY.keys).union(agentPidToWorkspaces.keys)
        guard !allPids.isEmpty else {
            let panelResults = panelSnapshot.map { ($0.key, [Int]()) }
            deliverResults(
                panelResults,
                panelProcesses: panelSnapshot.map { ($0.key, [ListeningProcess]()) },
                panelForegroundCommands: panelCommands,
                workspaceIds: workspaceIds,
                agentPortsByWorkspace: [:],
                agentRevisions: agentRevisions,
                applyPanelResults: generation == burstGeneration
            )
            return
        }

        // 2. Listening TCP sockets of every candidate pid.
        let listeners = Self.listeners(pids: allPids)
        let pidToPorts = listeners.mapValues(\.ports)

        // 3. Join: PID→TTY + PID→ports → TTY→ports
        var portsByTTY: [String: Set<Int>] = [:]
        for (pid, ports) in pidToPorts {
            guard let tty = pidToTTY[pid] else { continue }
            portsByTTY[tty, default: []].formUnion(ports)
        }

        var agentPortsByWorkspace: [UUID: Set<Int>] = [:]
        for (pid, ports) in pidToPorts {
            guard let workspaceIdsForPid = agentPidToWorkspaces[pid] else { continue }
            for workspaceId in workspaceIdsForPid {
                agentPortsByWorkspace[workspaceId, default: []].formUnion(ports)
            }
        }

        var processesByTTY: [String: [ListeningProcess]] = [:]
        for (pid, listener) in listeners {
            guard let tty = pidToTTY[pid] else { continue }
            processesByTTY[tty, default: []].append(listener.process(pid: pid))
        }
        let panelProcesses = panelSnapshot.map { key, tty in
            (key, (processesByTTY[tty] ?? []).sorted { $0.pid < $1.pid })
        }
        let agentProcessesByWorkspace = Self.agentProcesses(
            listeners: listeners,
            agentPidToWorkspaces: agentPidToWorkspaces
        )

        // 4. Map to per-panel port lists.
        var results: [(PanelKey, [Int])] = []
        for (key, tty) in panelSnapshot {
            let ports = portsByTTY[tty].map { Array($0).sorted() } ?? []
            results.append((key, ports))
        }

        deliverResults(
            results,
            panelProcesses: panelProcesses,
            panelForegroundCommands: panelCommands,
            workspaceIds: workspaceIds,
            agentPortsByWorkspace: agentPortsByWorkspace,
            agentProcessesByWorkspace: agentProcessesByWorkspace,
            agentRevisions: agentRevisions,
            applyPanelResults: generation == burstGeneration
        )
    }

    private func refreshAgentPortsLocked(
        workspaceId: UUID,
        agentPIDs: Set<Int>,
        agentRevision: UInt64
    ) {
        guard isCurrentAgentRevision(
            workspaceId: workspaceId,
            expected: agentRevision
        ) else { return }
        let normalizedPIDs = Set(agentPIDs.filter { $0 > 0 })
        if normalizedPIDs.isEmpty {
            trackedAgentWorkspaces.remove(workspaceId)
        } else {
            trackedAgentWorkspaces.insert(workspaceId)
        }
        updateListenerScanTimerLocked()

        scanAgentPorts(
            workspaceIds: [workspaceId],
            agentPIDsByWorkspace: normalizedPIDs.isEmpty ? [:] : [workspaceId: normalizedPIDs],
            agentRevisions: [workspaceId: agentRevision]
        )
    }

    private func updateListenerScanTimerLocked() {
        guard !trackedAgentWorkspaces.isEmpty || !listeningPanels.isEmpty || !runningPanels.isEmpty else {
            listenerScanTimer?.cancel()
            listenerScanTimer = nil
            return
        }
        guard listenerScanTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + Self.listenerRescanInterval,
            repeating: Self.listenerRescanInterval,
            leeway: .seconds(2)
        )
        timer.setEventHandler { [weak self] in
            self?.refreshTrackedListeners()
        }
        listenerScanTimer = timer
        timer.resume()
    }

    /// Registers an observer for app-wide occlusion changes so the recurring
    /// agent scan can skip ticks while no window is visible (fully occluded,
    /// minimized, or hidden). The kick/burst path is unaffected.
    private func registerOcclusionObserver() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let initiallyVisible = NSApp?.occlusionState.contains(.visible) ?? true
            self.queue.async { self.appVisible = initiallyVisible }
            self.occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeOcclusionStateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                let visible = NSApp?.occlusionState.contains(.visible) ?? true
                self.queue.async { self.updateAppVisibilityLocked(visible) }
            }
        }
    }

    private func updateAppVisibilityLocked(_ visible: Bool) {
        // Already on `queue`.
        let wasVisible = appVisible
        appVisible = visible
        guard visible, !wasVisible else { return }
        refreshTrackedListeners()
    }

    private func refreshTrackedListeners() {
        guard appVisible else { return }
        if !burstActive, !listeningPanels.isEmpty || !runningPanels.isEmpty {
            let panelSnapshot = ttyNames.filter { listeningPanels.contains($0.key) || runningPanels.contains($0.key) }
            finishScan(
                generation: burstGeneration,
                panelSnapshot: panelSnapshot,
                agentPIDsByWorkspace: [:],
                agentRevisions: [:]
            )
        }
        if !trackedAgentWorkspaces.isEmpty { runTrackedAgentScan() }
    }

    private func runTrackedAgentScan() {
        // Already on `queue`.
        guard appVisible else { return }
        let workspaceIds = trackedAgentWorkspaces
        guard !workspaceIds.isEmpty else {
            updateListenerScanTimerLocked()
            return
        }

        let agentRevisions = agentRevisionSnapshot(for: workspaceIds)
        guard let agentPIDsProvider else {
            trackedAgentWorkspaces.removeAll()
            updateListenerScanTimerLocked()
            deliverAgentResults(
                workspaceIds: workspaceIds,
                agentPortsByWorkspace: [:],
                agentRevisions: agentRevisions
            )
            return
        }

        Task { [weak self] in
            guard let self else { return }
            let agentPIDsByWorkspace = await MainActor.run {
                agentPIDsProvider(workspaceIds)
            }
            self.queue.async { [weak self] in
                self?.finishTrackedAgentScan(
                    workspaceIds: workspaceIds,
                    agentPIDsByWorkspace: agentPIDsByWorkspace,
                    agentRevisions: agentRevisions
                )
            }
        }
    }

    private func finishTrackedAgentScan(
        workspaceIds: Set<UUID>,
        agentPIDsByWorkspace: [UUID: Set<Int>],
        agentRevisions: [UUID: UInt64]
    ) {
        let normalizedPIDsByWorkspace = agentPIDsByWorkspace.reduce(into: [UUID: Set<Int>]()) { partial, item in
            let valid = Set(item.value.filter { $0 > 0 })
            guard !valid.isEmpty else { return }
            partial[item.key] = valid
        }
        let inactiveWorkspaceIds = workspaceIds
            .subtracting(normalizedPIDsByWorkspace.keys)
            .filter { workspaceId in
                guard let expectedRevision = agentRevisions[workspaceId] else { return false }
                return isCurrentAgentRevision(
                    workspaceId: workspaceId,
                    expected: expectedRevision
                )
            }
        if !inactiveWorkspaceIds.isEmpty {
            trackedAgentWorkspaces.subtract(inactiveWorkspaceIds)
            updateListenerScanTimerLocked()
        }

        scanAgentPorts(
            workspaceIds: workspaceIds,
            agentPIDsByWorkspace: normalizedPIDsByWorkspace,
            agentRevisions: agentRevisions
        )
    }

    private func scanAgentPorts(
        workspaceIds: Set<UUID>,
        agentPIDsByWorkspace: [UUID: Set<Int>],
        agentRevisions: [UUID: UInt64]
    ) {
        guard !workspaceIds.isEmpty else { return }

        if let agentScanOverride {
            deliverAgentResults(
                workspaceIds: workspaceIds,
                agentPortsByWorkspace: agentScanOverride(workspaceIds, agentPIDsByWorkspace),
                agentRevisions: agentRevisions
            )
            return
        }

        guard let processTable = Self.processTable() else { return }
        let agentPidToWorkspaces = expandAgentProcessTree(
            agentPIDsByWorkspace: agentPIDsByWorkspace,
            processTable: processTable
        )
        guard !agentPidToWorkspaces.isEmpty else {
            deliverAgentResults(
                workspaceIds: workspaceIds,
                agentPortsByWorkspace: [:],
                agentRevisions: agentRevisions
            )
            return
        }

        let listeners = Self.listeners(pids: agentPidToWorkspaces.keys)
        var agentPortsByWorkspace: [UUID: Set<Int>] = [:]
        for (pid, listener) in listeners {
            guard let workspaceIdsForPid = agentPidToWorkspaces[pid] else { continue }
            for targetWorkspaceId in workspaceIdsForPid {
                agentPortsByWorkspace[targetWorkspaceId, default: []].formUnion(listener.ports)
            }
        }

        deliverAgentResults(
            workspaceIds: workspaceIds,
            agentPortsByWorkspace: agentPortsByWorkspace,
            agentProcessesByWorkspace: Self.agentProcesses(
                listeners: listeners,
                agentPidToWorkspaces: agentPidToWorkspaces
            ),
            agentRevisions: agentRevisions
        )
    }

    private func deliverResults(
        _ panelResults: [(PanelKey, [Int])],
        panelProcesses: [(PanelKey, [ListeningProcess])] = [],
        panelForegroundCommands: [(PanelKey, [String], [String: pid_t])] = [],
        workspaceIds: Set<UUID>,
        agentPortsByWorkspace: [UUID: Set<Int>],
        agentProcessesByWorkspace: [UUID: [ListeningProcess]] = [:],
        agentRevisions: [UUID: UInt64],
        applyPanelResults: Bool
    ) {
        let panelCallback = applyPanelResults ? onPortsUpdated : nil
        let processCallback = applyPanelResults ? onPanelProcessesUpdated : nil
        let commandsCallback = applyPanelResults ? onPanelForegroundCommandsUpdated : nil
        if applyPanelResults {
            for (key, ports) in panelResults {
                if ports.isEmpty { listeningPanels.remove(key) }
                else { listeningPanels.insert(key) }
            }
            updateListenerScanTimerLocked()
        }
        if panelCallback != nil || processCallback != nil || commandsCallback != nil {
            Task { @MainActor in
                for (key, ports) in panelResults {
                    panelCallback?(key.workspaceId, key.panelId, ports)
                }
                for (key, processes) in panelProcesses {
                    processCallback?(key.workspaceId, key.panelId, processes)
                }
                for (key, commands, processIDs) in panelForegroundCommands {
                    commandsCallback?(key.workspaceId, key.panelId, commands, processIDs)
                }
            }
        }
        deliverAgentResults(
            workspaceIds: workspaceIds,
            agentPortsByWorkspace: agentPortsByWorkspace,
            agentProcessesByWorkspace: agentProcessesByWorkspace,
            agentRevisions: agentRevisions
        )
    }

    private func deliverAgentResults(
        workspaceIds: Set<UUID>,
        agentPortsByWorkspace: [UUID: Set<Int>],
        agentProcessesByWorkspace: [UUID: [ListeningProcess]] = [:],
        agentRevisions: [UUID: UInt64]
    ) {
        let agentCallback = onAgentPortsUpdated
        let processCallback = onAgentProcessesUpdated
        guard agentCallback != nil || processCallback != nil else { return }
        Task { [weak self] in
            guard let self else { return }
            let validatedResults = await self.validatedAgentResults(
                workspaceIds: workspaceIds,
                agentPortsByWorkspace: agentPortsByWorkspace,
                agentRevisions: agentRevisions
            )
            guard !validatedResults.isEmpty else { return }
            if let agentResultsValidatedHook {
                await agentResultsValidatedHook(validatedResults.map { ($0.workspaceId, $0.ports) })
            }
            await MainActor.run {
                for result in validatedResults {
                    guard self.isCurrentAgentRevision(
                        workspaceId: result.workspaceId,
                        expected: result.revision
                    ) else { continue }
                    agentCallback?(result.workspaceId, result.ports)
                    processCallback?(result.workspaceId, agentProcessesByWorkspace[result.workspaceId] ?? [])
                }
            }
            agentResultsApplyCompletedHook?(validatedResults.map { ($0.workspaceId, $0.ports) })
        }
    }

    private func validatedAgentResults(
        workspaceIds: Set<UUID>,
        agentPortsByWorkspace: [UUID: Set<Int>],
        agentRevisions: [UUID: UInt64]
    ) async -> [(workspaceId: UUID, ports: [Int], revision: UInt64)] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                var results: [(workspaceId: UUID, ports: [Int], revision: UInt64)] = []
                for workspaceId in workspaceIds.sorted(by: { $0.uuidString < $1.uuidString }) {
                    let expectedRevision = agentRevisions[workspaceId, default: 0]
                    guard isCurrentAgentRevision(
                        workspaceId: workspaceId,
                        expected: expectedRevision
                    ) else { continue }
                    let ports = Array(agentPortsByWorkspace[workspaceId] ?? []).sorted()
                    results.append((workspaceId, ports, expectedRevision))
                }
                continuation.resume(returning: results)
            }
        }
    }

    private func agentRevisionSnapshot(for workspaceIds: Set<UUID>) -> [UUID: UInt64] {
        agentRevisionByWorkspace.withLock { revisions in
            workspaceIds.reduce(into: [UUID: UInt64]()) { partial, workspaceId in
                partial[workspaceId] = revisions[workspaceId, default: 0]
            }
        }
    }

    private func nextAgentRevision(for workspaceId: UUID) -> UInt64 {
        agentRevisionByWorkspace.withLock { revisions in
            let nextRevision = revisions[workspaceId, default: 0] &+ 1
            revisions[workspaceId] = nextRevision
            return nextRevision
        }
    }

    private func isCurrentAgentRevision(workspaceId: UUID, expected: UInt64) -> Bool {
        agentRevisionByWorkspace.withLock { revisions in
            revisions[workspaceId, default: 0] == expected
        }
    }

    // MARK: - Process helpers

    private func expandAgentProcessTree(
        agentPIDsByWorkspace: [UUID: Set<Int>],
        processTable table: [Int: ProcessEntry]
    ) -> [Int: Set<UUID>] {
        let normalizedRoots = agentPIDsByWorkspace.reduce(into: [UUID: Set<Int>]()) { partial, item in
            let valid = Set(item.value.filter { $0 > 0 })
            guard !valid.isEmpty else { return }
            partial[item.key] = valid
        }
        guard !normalizedRoots.isEmpty else { return [:] }

        var pidToWorkspaces: [Int: Set<UUID>] = [:]
        var queue: [(pid: Int, workspaceId: UUID)] = []
        for (workspaceId, roots) in normalizedRoots {
            for pid in roots {
                if pidToWorkspaces[pid, default: []].insert(workspaceId).inserted {
                    queue.append((pid, workspaceId))
                }
            }
        }

        guard !table.isEmpty else { return pidToWorkspaces }

        var childrenByParent: [Int: [Int]] = [:]
        for (pid, entry) in table {
            childrenByParent[entry.parentPid, default: []].append(pid)
        }

        var index = 0
        while index < queue.count {
            let (pid, workspaceId) = queue[index]
            index += 1

            for childPid in childrenByParent[pid] ?? [] {
                if pidToWorkspaces[childPid, default: []].insert(workspaceId).inserted {
                    queue.append((childPid, workspaceId))
                }
            }
        }

        return pidToWorkspaces
    }

    struct ProcessEntry: Sendable, Equatable {
        let parentPid: Int
        /// Controlling terminal device (`e_tdev`); `NODEV` (all ones) when the process has none.
        let ttyDevice: UInt32
        /// `p_comm`, at most `MAXCOMLEN` characters. Read only for processes with a controlling
        /// terminal; empty otherwise.
        let command: String
        let processGroup: Int
        /// The foreground process group of the controlling terminal (`e_tpgid`).
        let foregroundGroup: Int

        init(parentPid: Int, ttyDevice: UInt32, command: String = "", processGroup: Int = 0, foregroundGroup: Int = 0) {
            self.parentPid = parentPid
            self.ttyDevice = ttyDevice
            self.command = command
            self.processGroup = processGroup
            self.foregroundGroup = foregroundGroup
        }
    }

    /// Every process in the kernel table, keyed by pid, including other users' and zombies.
    ///
    /// Uses `sysctl(KERN_PROC_ALL)`, the table `ps` reads, in one call. `proc_pidinfo` would
    /// need a call per pid and refuses root-owned processes such as `login`, which `ps -t`
    /// lists and which sit between a shell and its descendants.
    static func processTable() -> [Int: ProcessEntry]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var buffer: [kinfo_proc] = []
        // The table can grow between sizing and reading (ENOMEM); retry with headroom.
        for _ in 0..<4 {
            var size = 0
            guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
            let stride = MemoryLayout<kinfo_proc>.stride
            buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
            size = buffer.count * stride
            if sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 {
                buffer.removeSubrange((size / stride)...)
                break
            }
            guard errno == ENOMEM else { return nil }
            buffer = []
        }
        guard !buffer.isEmpty else { return nil }

        var table: [Int: ProcessEntry] = [:]
        table.reserveCapacity(buffer.count)
        for process in buffer where process.kp_proc.p_pid > 0 {
            let ttyDevice = UInt32(bitPattern: process.kp_eproc.e_tdev)
            var comm = process.kp_proc.p_comm
            let command = ttyDevice == UInt32.max ? "" : withUnsafeBytes(of: &comm) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            table[Int(process.kp_proc.p_pid)] = ProcessEntry(
                parentPid: Int(process.kp_eproc.e_ppid),
                ttyDevice: ttyDevice,
                command: command,
                processGroup: Int(process.kp_eproc.e_pgid),
                foregroundGroup: Int(process.kp_eproc.e_tpgid)
            )
        }
        return table
    }

    /// pid → tty name for the processes whose controlling terminal is one of `ttyNames`
    /// (the `ps -t` selection). Only canonical pty names (`ttysNNN` or `/dev/ttysNNN`) are
    /// resolved, with `lstat` under `/dev`: the names come from shell telemetry, and an
    /// arbitrary path could stall this serial queue on a dead mount. Anything else matches nothing.
    static func pidsByTTY(processTable: [Int: ProcessEntry], ttyNames: Set<String>) -> [Int: String] {
        var nameByDevice: [UInt32: String] = [:]
        for name in ttyNames {
            let base = name.hasPrefix("/dev/") ? String(name.dropFirst(5)) : name
            guard base.hasPrefix("ttys"), base.count > 4, base.count <= 12,
                  base.dropFirst(4).allSatisfy({ $0.isASCII && $0.isNumber }) else { continue }
            var status = stat()
            guard lstat("/dev/" + base, &status) == 0, status.st_mode & S_IFMT == S_IFCHR else { continue }
            nameByDevice[UInt32(bitPattern: status.st_rdev)] = name
        }
        guard !nameByDevice.isEmpty else { return [:] }

        var result: [Int: String] = [:]
        for (pid, entry) in processTable {
            if let name = nameByDevice[entry.ttyDevice] { result[pid] = name }
        }
        return result
    }

    /// Listening TCP sockets (IPv4 and IPv6) per pid. Pids that exited, have no listener, or
    /// whose descriptors cannot be read are absent.
    static func listeners<Pids: Sequence>(pids: Pids) -> [Int: ProcessListener] where Pids.Element == Int {
        var result: [Int: ProcessListener] = [:]
        var nameBuffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        for pid in pids where pid > 0 {
            guard let ports = ProcessInspector.listeningTCPPorts(pid: pid), !ports.isEmpty else { continue }
            let length = proc_name(Int32(pid), &nameBuffer, UInt32(nameBuffer.count))
            let command = length > 0 ? String(cString: nameBuffer) : ""
            result[pid] = ProcessListener(command: command, ports: Set(ports))
        }
        return result
    }
}
