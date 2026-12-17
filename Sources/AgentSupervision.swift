import Bonsplit
import Combine
import CryptoKit
import Foundation

enum AgentTaskState: String, Codable, Sendable {
    case idle
    case working
    case blocked
    case completed
    case failed
    case cancelled

    var isFinished: Bool {
        switch self {
        case .idle, .working, .blocked:
            return false
        case .completed, .failed, .cancelled:
            return true
        }
    }
}

extension AgentTaskState {
    init(_ state: AgentActivityState) {
        switch state {
        case .idle: self = .idle
        case .working: self = .working
        case .blocked: self = .blocked
        }
    }
}

enum AgentTaskPlacement: String, Codable, Sendable {
    case nestedWorkspace = "nested_workspace"
    case separateWorktree = "separate_worktree"
    case runsWithParent = "runs_with_parent"
}

struct AgentTaskRecord: Sendable, Equatable {
    let id: UUID
    let parentId: UUID?
    let host: String
    let session: String?
    let task: String?
    let role: String?
    /// The helper's final report, as handed back to its parent.
    let summary: String?
    let state: AgentTaskState
    let placement: AgentTaskPlacement
    let workspaceId: UUID
    let surfaceId: UUID?
    let startedAt: Date
    let updatedAt: Date
    let endedAt: Date?
    /// 0-100 from an OSC 7501 report; nil when the work is indeterminate.
    var progress: Int? = nil
    /// Non-nil for a board task, including tasks with no dependencies.
    var dependsOn: [UUID]? = nil
    /// The terminal that held this board task's claim when the app last stopped. The task
    /// came back unclaimed and waits for review until someone claims it.
    var interruptedOwner: UUID? = nil

    var isShared: Bool { dependsOn != nil }

    /// Process-less helpers share their parent's terminal and therefore never expose a
    /// separate output stream, even when a host reports a surface identifier.
    var hasIndependentOutput: Bool {
        (isShared || placement != .runsWithParent) && surfaceId != nil
    }

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    func payload() -> [String: Any] {
        let formatter = Self.timestampFormatter
        var result: [String: Any] = [
            "id": id.uuidString,
            "parent_id": Self.jsonValue(parentId?.uuidString),
            "host": host,
            "session": Self.jsonValue(session),
            "task": Self.jsonValue(task),
            "role": Self.jsonValue(role),
            "summary": Self.jsonValue(summary),
            "state": state.rawValue,
            "placement": placement.rawValue,
            "workspace_id": workspaceId.uuidString,
            "surface_id": Self.jsonValue(surfaceId?.uuidString),
            "has_independent_output": hasIndependentOutput,
            "output_location": outputLocation,
            "started_at": formatter.string(from: startedAt),
            "updated_at": formatter.string(from: updatedAt),
            "ended_at": Self.jsonValue(endedAt.map(formatter.string(from:))),
        ]
        if let dependsOn {
            result["shared"] = true
            result["depends_on"] = dependsOn.map(\.uuidString)
            result["interrupted"] = interruptedOwner != nil
            if let interruptedOwner { result["interrupted_surface_id"] = interruptedOwner.uuidString }
        }
        return result
    }

    private var outputLocation: String {
        if !isShared && placement == .runsWithParent { return "runs_with_parent" }
        return hasIndependentOutput ? "workspace_surface" : "unavailable"
    }

    private static func jsonValue(_ value: String?) -> Any {
        if let value { return value }
        return NSNull()
    }

}

/// A direct prerequisite that keeps a shared task from being claimed with `claimIfReady`.
struct AgentTaskBlocker: Sendable, Equatable {
    enum Reason: String, Sendable {
        case missing
        case pending
        case failed
        case cancelled
    }

    let id: UUID
    let reason: Reason
}

enum AgentSupervisionRegistryError: Error, Equatable {
    case duplicate(UUID)
    case missing(UUID)
    case parentMissing(UUID)
    case alreadyFinished(UUID)
    case finishStateRequired
    case capacityReached
    case notShared(UUID)
    case dependencyMissing(UUID)
    case claimConflict(UUID, owner: UUID?)
    case invalidClaimToken(UUID)
    case notReady(UUID, blocking: [AgentTaskBlocker])
}

@MainActor
final class AgentSupervisionRegistry: ObservableObject {
    static let shared = AgentSupervisionRegistry(
        isWorkspaceLive: { workspaceId in
            AppDelegate.shared == nil || liveWorkspaceIds().contains(workspaceId)
        },
        isSurfaceLive: { surfaceId in
            TerminalController.shared.v2WorkspaceContaining(surfaceId: surfaceId)?.panels[surfaceId] is TerminalPanel
        },
        workspaceReference: { AppDelegate.shared?.workspaceFor(tabId: $0)?.referenceID },
        isReferencePrivate: { GlobalWorkspaceAccess.shared.isPrivate(reference: $0) },
        onTaskTurnedPrivate: { AgentTaskBoardStore.purgePrivate($0) }
    )

    /// Workspaces of every main window (hidden ones included), of the primary and active
    /// managers even before they own a window, plus `extra`. Each window's
    /// sweep prunes against this set, so it must never be scoped to one window.
    static func liveWorkspaceIds(including extra: [Workspace] = []) -> Set<UUID> {
        var ids = Set(extra.map(\.id))
        if let contexts = AppDelegate.shared?.mainWindowContexts.values {
            for context in contexts { ids.formUnion(context.tabManager.tabs.map(\.id)) }
        }
        ids.formUnion(AppDelegate.shared?.tabManager?.tabs.map(\.id) ?? [])
        ids.formUnion(TerminalController.shared.tabManager?.tabs.map(\.id) ?? [])
        return ids
    }

    let capacity: Int
    /// Lets a full registry evict unfinished records whose workspace closed. Nil treats every
    /// workspace as live.
    private let isWorkspaceLive: (@MainActor (UUID) -> Bool)?
    /// Whether a terminal surface is open now. An interrupted task's previous owner may have
    /// reattached to its still-running session after a restart. Nil treats every surface as gone.
    private let isSurfaceLive: (@MainActor (UUID) -> Bool)?
    /// An open workspace's `referenceID`, which survives a restart while its id does not. Nil, or
    /// nil for the id, uses the id itself, as a new workspace's reference is its id.
    private let workspaceReference: (@MainActor (UUID) -> UUID?)?
    /// Whether the owner made the workspace with this reference private. Privacy is never lifted
    /// and is known after the workspace closes. Nil treats every workspace as not private.
    private let isReferencePrivate: (@MainActor (UUID) -> Bool)?
    /// The references of every workspace each board task belonged to. A claim moves a task but
    /// not what it says, so a task stays private once any of them is private.
    private var workspaceReferences: [UUID: Set<UUID>] = [:]
    /// Runs when a claim moves a board task into a private workspace, to take it off disk now.
    private let onTaskTurnedPrivate: (@MainActor (AgentSupervisionRegistry) -> Void)?
    /// The previous launch's board is restored at most once per registry.
    private(set) var boardRestore: AgentTaskBoardRestore = .pending
    /// Unfinished `runs_with_parent` helpers per workspace, shown on the sidebar row.
    /// Both counts publish together, once, and only when one changes: `updateActiveSurface`
    /// runs on every agent state report, and finishing a helper moves it between the two
    /// counts. Either extra publish re-renders the whole sidebar.
    private(set) var runningHelperCounts: [UUID: Int] = [:]
    /// Finished `runs_with_parent` helpers per workspace, kept so their reports stay
    /// reachable from the sidebar until cleared.
    private(set) var finishedHelperCounts: [UUID: Int] = [:]
    private var recordsById: [UUID: AgentTaskRecord] = [:] {
        didSet { refreshHelperCounts() }
    }
    /// Helpers that programs report as OSC 7501 child records, per terminal surface. They
    /// stay out of `recordsById`: the UI shows their text, but the protocol forbids handing
    /// a record's id, title or message back to programs, and every `recordsById` reader
    /// answers the socket.
    private var terminalHelpersBySurface: [UUID: TerminalHelpers] = [:] {
        didSet { refreshHelperCounts() }
    }
    private var claimTokens: [UUID: UUID] = [:]
    private var dependencyWaiters: [UUID: (taskId: UUID, signal: DispatchSemaphore?)] = [:]

    private struct TerminalHelpers: Equatable {
        var workspaceId: UUID
        var records: [AgentTaskRecord]
    }

    init(
        capacity: Int = 256,
        isWorkspaceLive: (@MainActor (UUID) -> Bool)? = nil,
        isSurfaceLive: (@MainActor (UUID) -> Bool)? = nil,
        workspaceReference: (@MainActor (UUID) -> UUID?)? = nil,
        isReferencePrivate: (@MainActor (UUID) -> Bool)? = nil,
        onTaskTurnedPrivate: (@MainActor (AgentSupervisionRegistry) -> Void)? = nil
    ) {
        self.capacity = max(1, capacity)
        self.isWorkspaceLive = isWorkspaceLive
        self.isSurfaceLive = isSurfaceLive
        self.workspaceReference = workspaceReference
        self.isReferencePrivate = isReferencePrivate
        self.onTaskTurnedPrivate = onTaskTurnedPrivate
    }

    private func noteWorkspace(of record: AgentTaskRecord) {
        guard record.isShared else { return }
        workspaceReferences[record.id, default: []].insert(workspaceReference?(record.workspaceId) ?? record.workspaceId)
    }

    /// Whether the board task belonged to a workspace that is private now.
    func isPrivateTask(_ id: UUID) -> Bool {
        guard let isReferencePrivate else { return false }
        return workspaceReferences[id, default: []].contains { isReferencePrivate($0) }
    }

    func record(id: UUID) -> AgentTaskRecord? {
        recordsById[id]
    }

    func records(
        workspaceIds: Set<UUID>? = nil,
        parentId: UUID? = nil,
        includeFinished: Bool = true,
        shared: Bool? = nil
    ) -> [AgentTaskRecord] {
        recordsById.values
            .filter { record in
                (workspaceIds == nil || workspaceIds?.contains(record.workspaceId) == true)
                    && (parentId == nil || record.parentId == parentId)
                    && (includeFinished || !record.state.isFinished)
                    && (shared == nil || record.isShared == shared)
            }
            .sorted {
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    @discardableResult
    func start(
        id: UUID = UUID(),
        parentId: UUID? = nil,
        host: String,
        session: String? = nil,
        task: String? = nil,
        role: String? = nil,
        summary: String? = nil,
        state: AgentTaskState = .working,
        placement: AgentTaskPlacement,
        workspaceId: UUID,
        surfaceId: UUID? = nil,
        dependsOn: [UUID]? = nil,
        now: Date = Date()
    ) throws -> AgentTaskRecord {
        // An id a board task still names as a prerequisite stays taken: reusing it could close a
        // cycle, or make a dependent ready through a task that is not its original prerequisite.
        guard recordsById[id] == nil, !recordsById.values.contains(where: { $0.dependsOn?.contains(id) == true }) else {
            throw AgentSupervisionRegistryError.duplicate(id)
        }
        if let parentId, recordsById[parentId] == nil {
            throw AgentSupervisionRegistryError.parentMissing(parentId)
        }
        if let dependsOn {
            // Edges only refer to existing, retained board tasks. With immutable edges,
            // neither a self-dependency nor a cycle can be introduced.
            for dependency in dependsOn where recordsById[dependency]?.isShared != true {
                throw AgentSupervisionRegistryError.dependencyMissing(dependency)
            }
            try makeRoomForBoardTask(dependingOn: dependsOn)
        } else {
            try makeRoomForNewRecord()
        }

        let record = AgentTaskRecord(
            id: id,
            parentId: parentId,
            host: host,
            session: session,
            task: task,
            role: role,
            summary: summary,
            state: dependsOn == nil ? state : .idle,
            placement: placement,
            workspaceId: workspaceId,
            surfaceId: dependsOn == nil ? surfaceId : nil,
            startedAt: now,
            updatedAt: now,
            endedAt: dependsOn == nil && state.isFinished ? now : nil,
            dependsOn: dependsOn
        )
        recordsById[id] = record
        noteWorkspace(of: record)
        return record
    }

    @discardableResult
    func update(
        id: UUID,
        state: AgentTaskState? = nil,
        session: String? = nil,
        task: String? = nil,
        role: String? = nil,
        summary: String? = nil,
        workspaceId: UUID? = nil,
        surfaceId: UUID? = nil,
        progress: Int?? = .none,
        claiming: Bool = false,
        claimToken: UUID? = nil,
        now: Date = Date()
    ) throws -> AgentTaskRecord {
        guard let existing = recordsById[id] else {
            throw AgentSupervisionRegistryError.missing(id)
        }
        guard !existing.state.isFinished else {
            throw AgentSupervisionRegistryError.alreadyFinished(id)
        }
        if claiming {
            guard existing.isShared else { throw AgentSupervisionRegistryError.notShared(id) }
            if let owner = existing.surfaceId {
                guard owner == surfaceId else {
                    throw AgentSupervisionRegistryError.claimConflict(id, owner: owner)
                }
                return existing
            }
            // Another terminal cannot take over an interrupted task while its previous owner
            // is open again; that owner reclaims it, or the task waits until it closes.
            if let previous = existing.interruptedOwner, previous != surfaceId, isSurfaceLive?(previous) == true {
                throw AgentSupervisionRegistryError.claimConflict(id, owner: previous)
            }
        } else if existing.isShared {
            guard let owner = existing.surfaceId, owner == surfaceId,
                  workspaceId == nil || workspaceId == existing.workspaceId else {
                throw AgentSupervisionRegistryError.claimConflict(id, owner: existing.surfaceId)
            }
        }
        let nextState = state ?? existing.state
        if existing.isShared && nextState.isFinished {
            guard let claimToken, claimTokens[id] == claimToken else {
                throw AgentSupervisionRegistryError.invalidClaimToken(id)
            }
            claimTokens.removeValue(forKey: id)
        }
        let nextSurfaceId: UUID?
        if existing.isShared && nextState == .cancelled {
            nextSurfaceId = nil
        } else if let surfaceId {
            nextSurfaceId = surfaceId
        } else if workspaceId == nil {
            nextSurfaceId = existing.surfaceId
        } else {
            // A surface belongs to its workspace. Moving a helper without naming a new
            // surface must not retain a stale terminal from the previous workspace.
            nextSurfaceId = nil
        }
        let record = AgentTaskRecord(
            id: existing.id,
            parentId: existing.parentId,
            host: existing.host,
            session: session ?? existing.session,
            task: task ?? existing.task,
            role: role ?? existing.role,
            summary: summary ?? existing.summary,
            state: nextState,
            placement: existing.placement,
            workspaceId: workspaceId ?? existing.workspaceId,
            surfaceId: nextSurfaceId,
            startedAt: existing.startedAt,
            updatedAt: now,
            endedAt: nextState.isFinished ? now : nil,
            progress: nextState.isFinished ? nil : (progress ?? existing.progress),
            dependsOn: existing.dependsOn,
            interruptedOwner: claiming ? nil : existing.interruptedOwner
        )
        recordsById[id] = record
        if record.isShared && record.workspaceId != existing.workspaceId {
            let wasPrivate = isPrivateTask(id)
            noteWorkspace(of: record)
            if !wasPrivate && isPrivateTask(id) { onTaskTurnedPrivate?(self) }
        }
        if record.isShared && nextState.isFinished { signalReadyDependencyWaiters() }
        return record
    }

    func claim(id: UUID, workspaceId: UUID, surfaceId: UUID) throws -> (record: AgentTaskRecord, token: UUID?) {
        let record = try update(id: id, state: .working, workspaceId: workspaceId, surfaceId: surfaceId, claiming: true)
        // A retry can name the original surface without proving ownership.
        guard claimTokens[id] == nil else { return (record, nil) }
        let token = UUID()
        claimTokens[id] = token
        return (record, token)
    }

    /// Claims a shared task only when every direct prerequisite completed. The check and the
    /// claim run in one actor turn, so no prerequisite can change between them and concurrent
    /// callers serialize: one surface receives the token, the others get `claimConflict`.
    /// A rejection changes nothing and grants nothing.
    func claimIfReady(id: UUID, workspaceId: UUID, surfaceId: UUID) throws -> (record: AgentTaskRecord, token: UUID?) {
        let blocking = try blockers(of: id)
        guard blocking.isEmpty else { throw AgentSupervisionRegistryError.notReady(id, blocking: blocking) }
        return try claim(id: id, workspaceId: workspaceId, surfaceId: surfaceId)
    }

    /// Direct prerequisites that did not complete, in `dependsOn` order.
    func blockers(of taskId: UUID) throws -> [AgentTaskBlocker] {
        guard let record = recordsById[taskId] else { throw AgentSupervisionRegistryError.missing(taskId) }
        guard let ids = record.dependsOn else { throw AgentSupervisionRegistryError.notShared(taskId) }
        return ids.compactMap { id in
            guard let dependency = recordsById[id] else { return AgentTaskBlocker(id: id, reason: .missing) }
            switch dependency.state {
            case .completed: return nil
            case .failed: return AgentTaskBlocker(id: id, reason: .failed)
            case .cancelled: return AgentTaskBlocker(id: id, reason: .cancelled)
            case .idle, .working, .blocked: return AgentTaskBlocker(id: id, reason: .pending)
            }
        }
    }

    func cancelClaims(surfaceId: UUID) {
        let claims = claimTokens.filter { recordsById[$0.key]?.surfaceId == surfaceId }
        for (id, token) in claims {
            _ = logFailure("cancel", id: id) {
                try finish(id: id, state: .cancelled, ownerSurfaceId: surfaceId, claimToken: token)
            }
        }
    }

    func dependencies(for taskId: UUID) throws -> [AgentTaskRecord] {
        guard let record = recordsById[taskId] else { throw AgentSupervisionRegistryError.missing(taskId) }
        guard let ids = record.dependsOn else { throw AgentSupervisionRegistryError.notShared(taskId) }
        return try ids.map { id in
            guard let dependency = recordsById[id] else {
                throw AgentSupervisionRegistryError.dependencyMissing(id)
            }
            return dependency
        }
    }

    /// Check and register on the registry's actor so a finish cannot slip between the two.
    func watchDependencies(of taskId: UUID, token: UUID, signal: DispatchSemaphore) throws {
        let ready = try dependencies(for: taskId).allSatisfy(\.state.isFinished)
        // Pin the task until the connection thread reads the result, even on immediate success.
        dependencyWaiters[token] = (taskId, ready ? nil : signal)
        if ready { signal.signal() }
    }

    func cancelDependencyWait(token: UUID) {
        dependencyWaiters.removeValue(forKey: token)
    }

    private func signalReadyDependencyWaiters() {
        for (token, waiter) in dependencyWaiters {
            guard let signal = waiter.signal,
                  (try? dependencies(for: waiter.taskId).allSatisfy(\.state.isFinished)) != false else { continue }
            dependencyWaiters[token]?.signal = nil
            signal.signal()
        }
    }

    @discardableResult
    func finish(
        id: UUID,
        state: AgentTaskState = .completed,
        task: String? = nil,
        summary: String? = nil,
        ownerSurfaceId: UUID? = nil,
        claimToken: UUID? = nil,
        now: Date = Date()
    ) throws -> AgentTaskRecord {
        guard state.isFinished else {
            throw AgentSupervisionRegistryError.finishStateRequired
        }
        return try update(
            id: id, state: state, task: task, summary: summary, surfaceId: ownerSurfaceId, claimToken: claimToken, now: now
        )
    }

    func finishSession(
        host: String,
        session: String,
        state: AgentTaskState = .cancelled,
        now: Date = Date()
    ) throws -> [AgentTaskRecord] {
        guard state.isFinished else {
            throw AgentSupervisionRegistryError.finishStateRequired
        }
        let ids = recordsById.values.compactMap { record in
            !record.isShared && record.host == host && record.session == session && !record.state.isFinished ? record.id : nil
        }
        return ids.compactMap { id in logFailure("finish", id: id) { try finish(id: id, state: state, now: now) } }
    }

    func finishActiveSurface(
        workspaceId: UUID,
        surfaceId: UUID,
        state: AgentTaskState = .completed,
        now: Date = Date()
    ) throws -> [AgentTaskRecord] {
        guard state.isFinished else {
            throw AgentSupervisionRegistryError.finishStateRequired
        }
        let ids = activeSurfaceRecordIds(workspaceId: workspaceId, surfaceId: surfaceId)
        return ids.compactMap { id in logFailure("finish", id: id) { try finish(id: id, state: state, now: now) } }
    }

    func updateActiveSurface(
        workspaceId: UUID,
        surfaceId: UUID,
        state: AgentTaskState,
        now: Date = Date()
    ) throws -> [AgentTaskRecord] {
        guard !state.isFinished else {
            throw AgentSupervisionRegistryError.finishStateRequired
        }
        let ids = activeSurfaceRecordIds(workspaceId: workspaceId, surfaceId: surfaceId)
        return ids.compactMap { id in logFailure("update", id: id) { try update(id: id, state: state, now: now) } }
    }

    /// Finishes the workspace's in-process helpers whose parent agent exited without a
    /// SessionEnd hook (crash, kill), so `runningHelperCounts` cannot stick.
    @discardableResult
    func finishRunningHelpers(
        workspaceId: UUID,
        state: AgentTaskState = .cancelled,
        now: Date = Date(),
        where matches: (AgentTaskRecord) -> Bool
    ) -> [AgentTaskRecord] {
        let ids = recordsById.values.compactMap { record in
            record.workspaceId == workspaceId
                && !record.isShared
                && record.placement == .runsWithParent
                && !record.state.isFinished
                && matches(record)
                ? record.id
                : nil
        }
        return ids.compactMap { id in logFailure("finish", id: id) { try finish(id: id, state: state, now: now) } }
    }

    /// Runs one step of a multi-record loop: a failure is logged and skipped so the rest still run.
    private func logFailure(
        _ operation: String,
        id: UUID,
        _ body: () throws -> AgentTaskRecord
    ) -> AgentTaskRecord? {
        do {
            return try body()
        } catch {
#if DEBUG
            dlog("agent.supervision \(operation) id=\(id.uuidString.prefix(8)) error=\(error)")
#endif
            dilog("agent", "supervision \(operation) id=\(id.uuidString.prefix(8)) error=\(error)")
            return nil
        }
    }

    /// The board as written to disk: ids, edges, outcomes and published descriptions. Helpers,
    /// claim tokens, waiters, reports and host sessions stay in memory, and so does every task of
    /// a private workspace. A task that depends on one keeps the edge, so after a restart it
    /// reports the prerequisite `missing` and is never ready.
    func boardSnapshot() -> AgentTaskBoardSnapshot {
        let tasks = records(shared: true).filter { !isPrivateTask($0.id) }
        return AgentTaskBoardSnapshot(tasks: tasks.map { record in
            AgentTaskBoardSnapshot.Task(
                id: record.id,
                workspaceId: record.workspaceId,
                host: record.host,
                task: record.task,
                role: record.role,
                state: record.state,
                placement: record.placement,
                dependsOn: record.dependsOn ?? [],
                workspaceReferences: workspaceReferences[record.id, default: []].sorted { $0.uuidString < $1.uuidString },
                startedAt: record.startedAt,
                updatedAt: record.updatedAt,
                endedAt: record.endedAt,
                owner: record.state.isFinished ? nil : (record.surfaceId ?? record.interruptedOwner)
            )
        })
    }

    /// Adds the previous launch's board, once per registry; nil records that a saved board exists
    /// but could not be read. Finished tasks keep their outcome. Unfinished tasks come back `idle`
    /// and unclaimed; one that had an owner is marked interrupted. Nothing starts, no claim token
    /// comes back and no waiter wakes. A task enters after every prerequisite listed in the
    /// snapshot, so a duplicate id, a self-edge or a cycle in a damaged file is dropped. An edge to a
    /// task absent from the snapshot is kept and reports `missing`, as on the live board.
    /// Returns the restored tasks.
    @discardableResult
    func restoreBoard(_ snapshot: AgentTaskBoardSnapshot?) -> [AgentTaskRecord] {
        guard boardRestore == .pending else { return [] }
        guard let snapshot else {
            boardRestore = .keptUnreadable
            return []
        }
        boardRestore = .restored
        // A task of a workspace that is private now is not restored, and is treated as absent so
        // its dependents restore with a `missing` prerequisite instead of being dropped.
        let tasks = snapshot.tasks.filter { task in
            !task.workspaceReferences.contains { isReferencePrivate?($0) == true }
        }
        let listed = Set(tasks.map(\.id))
        var next = recordsById
        var restored: [AgentTaskRecord] = []
        // Oldest first; file order breaks ties, so the first copy of a duplicate id wins.
        var pending = tasks.enumerated()
            .sorted { ($0.element.startedAt, $0.offset) < ($1.element.startedAt, $1.offset) }
            .map(\.element)
        var admitted = true
        while admitted {
            admitted = false
            pending.removeAll { task in
                guard next[task.id] == nil, next.count < capacity else { return true }
                guard task.dependsOn.allSatisfy({ next[$0]?.isShared == true || !listed.contains($0) }) else { return false }
                let finished = task.state.isFinished
                let record = AgentTaskRecord(
                    id: task.id,
                    parentId: nil,
                    host: task.host,
                    session: nil,
                    task: task.task,
                    role: task.role,
                    summary: nil,
                    state: finished ? task.state : .idle,
                    placement: task.placement,
                    workspaceId: task.workspaceId,
                    surfaceId: nil,
                    startedAt: task.startedAt,
                    updatedAt: task.updatedAt,
                    endedAt: finished ? (task.endedAt ?? task.updatedAt) : nil,
                    dependsOn: task.dependsOn,
                    interruptedOwner: finished ? nil : task.owner
                )
                next[task.id] = record
                workspaceReferences[task.id] = Set(task.workspaceReferences)
                restored.append(record)
                admitted = true
                return true
            }
        }
        if !restored.isEmpty { recordsById = next }
        return restored
    }

    func removeAll() {
        claimTokens.removeAll()
        workspaceReferences.removeAll()
        recordsById.removeAll(keepingCapacity: true)
        signalReadyDependencyWaiters()
    }

    func discard(id: UUID) {
        claimTokens.removeValue(forKey: id)
        workspaceReferences.removeValue(forKey: id)
        recordsById.removeValue(forKey: id)
    }

    /// Removes the workspace's finished in-process helpers.
    @discardableResult
    func discardFinishedHelpers(workspaceId: UUID) -> Int {
        let ids = recordsById.values.compactMap { record in
            record.workspaceId == workspaceId
                && !record.isShared
                && record.placement == .runsWithParent
                && record.state.isFinished
                ? record.id
                : nil
        }
        let terminalCount = discardFinishedTerminalHelpers(workspaceId: workspaceId)
        guard !ids.isEmpty else { return terminalCount }
        recordsById = recordsById.filter { !ids.contains($0.key) }
        return ids.count + terminalCount
    }

    func retainWorkspaces(_ liveWorkspaceIds: Set<UUID>) {
        if recordsById.values.contains(where: { !$0.isShared && !liveWorkspaceIds.contains($0.workspaceId) }) {
            recordsById = recordsById.filter { $0.value.isShared || liveWorkspaceIds.contains($0.value.workspaceId) }
        }
        if terminalHelpersBySurface.values.contains(where: { !liveWorkspaceIds.contains($0.workspaceId) }) {
            terminalHelpersBySurface = terminalHelpersBySurface.filter { liveWorkspaceIds.contains($0.value.workspaceId) }
        }
    }

    private func activeSurfaceRecordIds(workspaceId: UUID, surfaceId: UUID) -> [UUID] {
        recordsById.values.compactMap { record in
            record.workspaceId == workspaceId
                && !record.isShared
                && record.surfaceId == surfaceId
                && record.placement != .runsWithParent
                && !record.state.isFinished
                ? record.id
                : nil
        }
    }

    private func refreshHelperCounts() {
        var running: [UUID: Int] = [:]
        var finished: [UUID: Int] = [:]
        let terminalRecords = terminalHelpersBySurface.values.flatMap(\.records)
        for record in Array(recordsById.values) + terminalRecords where !record.isShared && record.placement == .runsWithParent {
            if record.state.isFinished {
                finished[record.workspaceId, default: 0] += 1
            } else {
                running[record.workspaceId, default: 0] += 1
            }
        }
        guard running != runningHelperCounts || finished != finishedHelperCounts else { return }
        objectWillChange.send()
        runningHelperCounts = running
        finishedHelperCounts = finished
    }

    private func makeRoomForBoardTask(dependingOn dependencies: [UUID]) throws {
        guard recordsById.count >= capacity else { return }
        let board = recordsById.values.filter(\.isShared)
        guard board.count >= capacity else { return }
        var pinned = Set(dependencies)
        pinned.formUnion(dependencyWaiters.values.map(\.taskId))
        for task in board { pinned.formUnion(task.dependsOn ?? []) }
        guard let oldest = board.filter({ $0.state.isFinished && !pinned.contains($0.id) })
            .min(by: { $0.updatedAt < $1.updatedAt }) else {
            throw AgentSupervisionRegistryError.capacityReached
        }
        workspaceReferences.removeValue(forKey: oldest.id)
        recordsById.removeValue(forKey: oldest.id)
    }

    private func makeRoomForNewRecord() throws {
        guard recordsById.count >= capacity else { return }
        let helpers = recordsById.values.filter { !$0.isShared }
        guard helpers.count >= capacity else { return }
        let oldestFirst: (AgentTaskRecord, AgentTaskRecord) -> Bool = {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt < $1.updatedAt }
            return $0.startedAt < $1.startedAt
        }
        let evicted = helpers.filter(\.state.isFinished).min(by: oldestFirst)
            ?? isWorkspaceLive.flatMap { isLive in
                helpers.filter { !isLive($0.workspaceId) }.min(by: oldestFirst)
            }
        guard let evicted else {
            throw AgentSupervisionRegistryError.capacityReached
        }
        recordsById.removeValue(forKey: evicted.id)
    }
}

@MainActor
enum AgentSupervisionMetadata {
    static func relatedRecords(for workspace: Workspace) -> [AgentTaskRecord] {
        let childWorkspaceIds = Set(workspace.owningTabManager?.tabs.compactMap {
            $0.agentParentWorkspaceId == workspace.id ? $0.id : nil
        } ?? [])
        return AgentSupervisionRegistry.shared.records(
            workspaceIds: childWorkspaceIds.union([workspace.id]), shared: false
        )
    }

    static func aggregateTaskState(
        for workspace: Workspace,
        records: [AgentTaskRecord],
        core: ProgramaCoreProviding = InProcessCore.shared
    ) -> AgentTaskState? {
        var states = records.map(\.state)
        switch core.agentActivity.aggregateState(for: workspace) {
        case .blocked: states.append(.blocked)
        case .working: states.append(.working)
        case .idle: states.append(.idle)
        case nil: break
        }
        return [.blocked, .working, .failed, .cancelled, .idle, .completed]
            .first(where: states.contains)
    }

    static func aggregateState(
        for workspace: Workspace,
        records: [AgentTaskRecord]
    ) -> String? {
        aggregateTaskState(for: workspace, records: records)?.rawValue
    }

    /// Socket `agent_state` (DECISION D3): what the workspace is doing now. Only unfinished
    /// helpers count, so one failed helper does not pin the workspace to `failed` forever;
    /// finished helpers are reported separately by `helperOutcomes`. Values: idle|working|blocked.
    static func currentActivityState(
        for workspace: Workspace,
        records: [AgentTaskRecord]
    ) -> String? {
        aggregateTaskState(for: workspace, records: records.filter { !$0.state.isFinished })?.rawValue
    }

    /// Finished-helper counts for `workspace.list` / `system.tree` (`helper_outcomes`).
    static func helperOutcomes(records: [AgentTaskRecord]) -> [String: Int] {
        var outcomes: [String: Int] = ["failed": 0, "completed": 0, "cancelled": 0]
        for record in records where record.state.isFinished {
            outcomes[record.state.rawValue, default: 0] += 1
        }
        return outcomes
    }

    static func aggregateSource(
        for workspace: Workspace,
        records: [AgentTaskRecord]
    ) -> String? {
        let hasHelpers = !records.isEmpty
        if !workspace.panelAgentStateSources.isEmpty, hasHelpers {
            return "mixed"
        }
        if !workspace.panelAgentStateSources.isEmpty {
            let sources = Set(workspace.panelAgentStateSources.values.map(\.rawValue))
            return sources.count == 1 ? sources.first : "mixed"
        }
        return hasHelpers ? "helpers" : nil
    }
}

extension AgentSupervisionRegistry {
    /// One workspace's helpers for the popover: in-process helpers reported over the socket,
    /// then child records from the workspace's terminals.
    func helperRecords(workspaceId: UUID, surfaceIds: some Sequence<UUID>) -> [AgentTaskRecord] {
        records(workspaceIds: [workspaceId], shared: false).filter { $0.placement == .runsWithParent }
            + surfaceIds.flatMap { terminalHelpersBySurface[$0]?.records ?? [] }
    }

    /// Mirrors one terminal's OSC 7501 child records. A child whose last id segment is the
    /// UUID of a socket-reported helper updates that helper's live state instead, since the
    /// Claude Code hooks report each subagent both ways. Returns the terminal-only helpers
    /// that just entered `blocked`.
    @discardableResult
    func syncTerminalHelpers(
        workspaceId: UUID,
        surfaceId: UUID,
        children: [ProgramStatusRecord],
        now: Date = Date()
    ) -> [AgentTaskRecord] {
        let previous = Dictionary(
            (terminalHelpersBySurface[surfaceId]?.records ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var next: [AgentTaskRecord] = []
        var newlyBlocked: [AgentTaskRecord] = []
        for child in children {
            let lastSegment = child.id.split(separator: "/").last.map(String.init) ?? child.id
            let namedId = Self.uuid(fromSegment: lastSegment)
            if let namedId, let socketRecord = record(id: namedId), socketRecord.workspaceId == workspaceId {
                applyLiveState(child, to: socketRecord, now: now)
                continue
            }
            let id = namedId ?? Self.terminalHelperId(surfaceId: surfaceId, recordId: child.id)
            let state = Self.taskState(child.state)
            let existing = previous[id]
            let helper = AgentTaskRecord(
                id: id,
                parentId: nil,
                host: child.app ?? "program",
                session: nil,
                task: child.title ?? lastSegment,
                role: child.app,
                summary: child.msg,
                state: state,
                placement: .runsWithParent,
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                startedAt: existing?.startedAt ?? child.updatedAt,
                updatedAt: child.updatedAt,
                endedAt: state.isFinished ? (existing?.endedAt ?? child.updatedAt) : nil,
                progress: state.isFinished ? nil : child.progress
            )
            if state == .blocked, existing?.state != .blocked { newlyBlocked.append(helper) }
            next.append(helper)
        }
        if next.isEmpty {
            if terminalHelpersBySurface[surfaceId] != nil { terminalHelpersBySurface.removeValue(forKey: surfaceId) }
        } else {
            let helpers = TerminalHelpers(workspaceId: workspaceId, records: next)
            if terminalHelpersBySurface[surfaceId] != helpers { terminalHelpersBySurface[surfaceId] = helpers }
        }
        return newlyBlocked
    }

    func hasTerminalHelpers(surfaceId: UUID) -> Bool {
        terminalHelpersBySurface[surfaceId] != nil
    }

    /// Drops terminal helpers of `workspaces` whose surface closed or moved to another
    /// workspace; the next report from a moved surface re-adds them under its new workspace.
    func retainTerminalSurfaces(of workspaces: [Workspace]) {
        let workspaceIdBySurface = Dictionary(
            workspaces.flatMap { workspace in workspace.panels.keys.map { ($0, workspace.id) } },
            uniquingKeysWith: { first, _ in first }
        )
        let workspaceIds = Set(workspaces.map(\.id))
        let stale = terminalHelpersBySurface.filter {
            workspaceIds.contains($0.value.workspaceId) && workspaceIdBySurface[$0.key] != $0.value.workspaceId
        }
        guard !stale.isEmpty else { return }
        terminalHelpersBySurface = terminalHelpersBySurface.filter { stale[$0.key] == nil }
    }

    private func discardFinishedTerminalHelpers(workspaceId: UUID) -> Int {
        var removed = 0
        var next = terminalHelpersBySurface
        for (surfaceId, var helpers) in next where helpers.workspaceId == workspaceId {
            let kept = helpers.records.filter { !$0.state.isFinished }
            removed += helpers.records.count - kept.count
            helpers.records = kept
            next[surfaceId] = kept.isEmpty ? nil : helpers
        }
        if removed > 0 { terminalHelpersBySurface = next }
        return removed
    }

    private func applyLiveState(_ child: ProgramStatusRecord, to record: AgentTaskRecord, now: Date) {
        guard child.state.isActive, !record.state.isFinished else { return }
        let state: AgentTaskState = child.state == .blocked ? .blocked : .working
        guard state != record.state || child.progress != record.progress else { return }
        _ = try? update(id: record.id, state: state, progress: .some(child.progress), now: now)
    }

    private static func taskState(_ state: ProgramStatusState) -> AgentTaskState {
        switch state {
        case .idle: return .idle
        case .working: return .working
        case .blocked: return .blocked
        case .done: return .completed
        case .error: return .failed
        }
    }

    /// An id segment holds at most 32 characters, so a UUID arrives as 32 hex digits.
    private static func uuid(fromSegment segment: String) -> UUID? {
        guard segment.utf8.count == 32, segment.allSatisfy(\.isHexDigit) else { return UUID(uuidString: segment) }
        var text = segment
        for offset in [8, 13, 18, 23] {
            text.insert("-", at: text.index(text.startIndex, offsetBy: offset))
        }
        return UUID(uuidString: text)
    }

    private static func terminalHelperId(surfaceId: UUID, recordId: String) -> UUID {
        let digest = SHA256.hash(data: Data("\(surfaceId.uuidString)/\(recordId)".utf8))
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
