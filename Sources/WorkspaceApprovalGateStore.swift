import Darwin
import Foundation

/// A structured milestone approval gate backed by verification proof receipts and an explicit,
/// single-transition state machine. Settled gates are terminal and never reopen.
nonisolated struct WorkspaceApprovalGate: Codable, Equatable, Identifiable, Sendable {
    enum State: Equatable, Sendable {
        case pending
        case approved(note: String?)
        case changesRequested(feedback: String)
        case held
        case superseded

        var isPending: Bool {
            if case .pending = self { return true }
            return false
        }

        var isSettled: Bool {
            !isPending
        }

        var wireKind: String {
            switch self {
            case .pending: "pending"
            case .approved: "approved"
            case .changesRequested: "changes_requested"
            case .held: "held"
            case .superseded: "superseded"
            }
        }

        var note: String? {
            if case let .approved(note) = self { return note }
            return nil
        }

        var feedback: String? {
            if case let .changesRequested(feedback) = self { return feedback }
            return nil
        }

        /// Enforces the gate state machine in one place:
        /// - Only `.pending` may transition to a settled state (`.approved`, `.changesRequested`,
        ///   `.held`, `.superseded`).
        /// - Settled states never reopen or re-transition.
        /// - `.changesRequested` requires non-empty feedback after trimming whitespace.
        func transition(to next: State) -> State? {
            guard isPending else { return nil }
            switch next {
            case .pending:
                return nil
            case let .approved(rawNote):
                let trimmed = rawNote?.trimmingCharacters(in: .whitespacesAndNewlines)
                return .approved(note: (trimmed?.isEmpty == false) ? trimmed : nil)
            case let .changesRequested(rawFeedback):
                let trimmed = rawFeedback.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return .changesRequested(feedback: trimmed)
            case .held:
                return .held
            case .superseded:
                return .superseded
            }
        }

        func canTransition(to next: State) -> Bool {
            transition(to: next) != nil
        }
    }

    let id: UUID
    let workspaceID: UUID
    let surfaceID: UUID?
    let title: String
    let summary: String
    let receipts: [UltronProofReceipt]
    let diffSummary: String?
    let prLabel: String?
    var state: State
    let createdAt: Date
    var resolvedAt: Date?
    var resolvedBy: GlobalChatResolvedDecision.Resolver?
    let workspaceTitle: String?
    let surfaceTitle: String?

    /// Always computed fail-closed from `receipts`:
    /// - empty -> `.cannotTell`
    /// - any `.fail` -> `.fail`
    /// - any `.cannotTell` -> `.cannotTell`
    /// - all `.pass` -> `.pass`
    var proofVerdict: UltronProofVerdict {
        UltronProofReceipt.rollup(receipts)
    }

    init(
        id: UUID = UUID(),
        workspaceID: UUID,
        surfaceID: UUID? = nil,
        title: String,
        summary: String,
        receipts: [UltronProofReceipt] = [],
        diffSummary: String? = nil,
        prLabel: String? = nil,
        state: State = .pending,
        createdAt: Date = Date(),
        resolvedAt: Date? = nil,
        resolvedBy: GlobalChatResolvedDecision.Resolver? = nil,
        workspaceTitle: String? = nil,
        surfaceTitle: String? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.title = title
        self.summary = summary
        self.receipts = receipts
        self.diffSummary = diffSummary
        self.prLabel = prLabel
        self.state = state
        self.createdAt = createdAt
        self.resolvedAt = resolvedAt
        self.resolvedBy = resolvedBy
        self.workspaceTitle = workspaceTitle
        self.surfaceTitle = surfaceTitle
    }

    /// Returns a settled copy of this gate if `state.transition(to:)` allows it; otherwise nil.
    func transitioning(
        to next: State,
        resolvedBy: GlobalChatResolvedDecision.Resolver,
        at resolvedAt: Date = Date()
    ) -> WorkspaceApprovalGate? {
        guard let nextState = state.transition(to: next) else { return nil }
        var copy = self
        copy.state = nextState
        copy.resolvedAt = resolvedAt
        copy.resolvedBy = resolvedBy
        return copy
    }
}

extension WorkspaceApprovalGate.State: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case note
        case feedback
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "pending":
            self = .pending
        case "approved":
            let note = try container.decodeIfPresent(String.self, forKey: .note)
            self = .approved(note: note)
        case "changes_requested":
            let feedback = try container.decode(String.self, forKey: .feedback)
            let trimmed = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .feedback,
                    in: container,
                    debugDescription: "changes_requested state requires non-empty feedback"
                )
            }
            self = .changesRequested(feedback: trimmed)
        case "held":
            self = .held
        case "superseded":
            self = .superseded
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown WorkspaceApprovalGate.State kind: \(kind)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(wireKind, forKey: .kind)
        switch self {
        case .pending, .held, .superseded:
            break
        case let .approved(note):
            try container.encodeIfPresent(note, forKey: .note)
        case let .changesRequested(feedback):
            try container.encode(feedback, forKey: .feedback)
        }
    }
}

/// Branched outcome choices for resolving a pending `WorkspaceApprovalGate`.
nonisolated enum WorkspaceApprovalGateOutcome: Equatable, Sendable {
    /// Records approval and optionally delivers an approval confirmation to the waiting target surface.
    case approve(note: String? = nil, deliverConfirmation: Bool = false)
    /// Requires non-empty feedback and delivers feedback safely to the waiting target surface
    /// (never into auth prompts or busy turns).
    case changesRequested(feedback: String)
    /// Marks the gate held without sending any terminal input.
    case hold
}

nonisolated enum WorkspaceApprovalGateDeliveryStatus: String, Codable, Equatable, Sendable {
    case notRequested = "not_requested"
    case delivered = "delivered"
    case skippedNoSurface = "skipped_no_surface"
    case skippedPrivateWorkspace = "skipped_private_workspace"
    case skippedAuthPrompt = "skipped_auth_prompt"
    case skippedBusyOrNotWaiting = "skipped_busy_or_not_waiting"
    case skippedInvalidInput = "skipped_invalid_input"
    case skippedDeliveryFailed = "skipped_delivery_failed"
}

nonisolated struct WorkspaceApprovalGateResolution: Equatable, Sendable {
    let gate: WorkspaceApprovalGate
    let deliveryStatus: WorkspaceApprovalGateDeliveryStatus
    let deliveredMessage: String?
}

nonisolated enum WorkspaceApprovalGateError: Error, Equatable, Sendable {
    case notFound
    case alreadySettled(current: WorkspaceApprovalGate.State)
    case emptyFeedback
    case invalidTitle
    case invalidSummary
    case invalidTransition
}

/// Durable, thread-safe store of structured milestone approval gates.
/// Persists atomically with 0600 permissions (write-temp + fsync + rename), excludes private
/// workspaces from disk persistence and decision history, and records every non-private resolution
/// into `GlobalChatDecisionHistoryStore`.
final class WorkspaceApprovalGateStore: @unchecked Sendable {
    typealias PrivateWorkspaceChecker = @Sendable (UUID) -> Bool
    typealias SurfaceDeliverer = @Sendable (UUID, UUID, String) -> WorkspaceApprovalGateDeliveryStatus

    static let shared = WorkspaceApprovalGateStore()
    static let maxEntries = 200
    static let maxReceiptsPerGate = 32
    /// Feedback past this many UTF-8 bytes is cut before it is typed into the terminal.
    nonisolated static let maxDeliveredFeedbackBytes = 3400
    /// Posted by a store, on whichever thread changed it, after any gate opens or settles.
    nonisolated static let didChangeNotification = Notification.Name("WorkspaceApprovalGateStoreDidChange")

    private let lock = NSLock()
    private let ioLock = NSLock()
    private let fileURL: URL
    private let maxEntries: Int
    private let decisionHistory: GlobalChatDecisionHistoryStore
    private let isPrivateWorkspace: PrivateWorkspaceChecker
    private let surfaceDeliverer: SurfaceDeliverer
    private let onMutation: (@Sendable () -> Void)?

    private var gates: [WorkspaceApprovalGate] = []
    private var revision: UInt64 = 0
    private var persistedRevision: UInt64 = 0

    init(
        fileURL: URL? = nil,
        maxEntries: Int = WorkspaceApprovalGateStore.maxEntries,
        decisionHistory: GlobalChatDecisionHistoryStore = .shared,
        isPrivateWorkspace: PrivateWorkspaceChecker? = nil,
        surfaceDeliverer: SurfaceDeliverer? = nil,
        onMutation: (@Sendable () -> Void)? = nil
    ) {
        self.maxEntries = max(1, maxEntries)
        self.decisionHistory = decisionHistory
        self.isPrivateWorkspace = isPrivateWorkspace ?? { Self.defaultIsPrivateWorkspace($0) }
        self.surfaceDeliverer = surfaceDeliverer ?? { Self.defaultDeliverToWaitingSurface(workspaceID: $0, surfaceID: $1, message: $2) }
        self.onMutation = onMutation
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                    "Library/Application Support",
                    isDirectory: true
                )
            self.fileURL = appSupport
                .appendingPathComponent(Self.bundleScopedDirectoryName(), isDirectory: true)
                .appendingPathComponent("approval-gates.json")
        }
        lock.lock()
        loadLocked()
        lock.unlock()
    }

    private static func bundleScopedDirectoryName() -> String {
        guard let bundleID = Bundle.main.bundleIdentifier,
              !bundleID.isEmpty,
              bundleID != "com.darkroom.programa" else {
            return "programa"
        }
        return "programa-\(bundleID)"
    }

    // MARK: - Open & Query

    /// Opens a new `.pending` milestone approval gate. Optionally supersedes existing pending gates
    /// for the same workspace (and matching surface when `surfaceID` is provided).
    func open(
        id: UUID = UUID(),
        workspaceID: UUID,
        surfaceID: UUID? = nil,
        title: String,
        summary: String,
        receipts: [UltronProofReceipt] = [],
        diffSummary: String? = nil,
        prLabel: String? = nil,
        workspaceTitle: String? = nil,
        surfaceTitle: String? = nil,
        supersedePending: Bool = false,
        createdAt: Date = Date()
    ) throws -> WorkspaceApprovalGate {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { throw WorkspaceApprovalGateError.invalidTitle }
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSummary.isEmpty else { throw WorkspaceApprovalGateError.invalidSummary }

        let normalizedDiff = diffSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPR = prLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedReceipts = receipts.count > Self.maxReceiptsPerGate
            ? Array(receipts.suffix(Self.maxReceiptsPerGate))
            : receipts

        let gate = WorkspaceApprovalGate(
            id: id,
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            title: trimmedTitle,
            summary: trimmedSummary,
            receipts: boundedReceipts,
            diffSummary: (normalizedDiff?.isEmpty == false) ? normalizedDiff : nil,
            prLabel: (normalizedPR?.isEmpty == false) ? normalizedPR : nil,
            state: .pending,
            createdAt: createdAt,
            resolvedAt: nil,
            resolvedBy: nil,
            workspaceTitle: workspaceTitle,
            surfaceTitle: surfaceTitle
        )

        var supersededGates: [WorkspaceApprovalGate] = []
        lock.lock()
        if supersedePending {
            for index in gates.indices {
                let candidate = gates[index]
                guard candidate.state.isPending,
                      candidate.workspaceID == workspaceID,
                      (surfaceID == nil || candidate.surfaceID == surfaceID),
                      let settled = candidate.transitioning(to: .superseded, resolvedBy: .system, at: createdAt) else {
                    continue
                }
                gates[index] = settled
                supersededGates.append(settled)
            }
        }
        gates.removeAll { $0.id == gate.id }
        gates.insert(gate, at: 0)
        trimLocked()
        revision &+= 1
        lock.unlock()

        for superseded in supersededGates {
            recordDecisionIfAllowed(for: superseded, resolvedBy: .system, resolvedAt: createdAt)
        }
        persistCurrentState()
        notifyMutation()
        return gate
    }

    func gate(id: UUID) -> WorkspaceApprovalGate? {
        lock.lock()
        defer { lock.unlock() }
        return gates.first { $0.id == id }
    }

    /// Lists gates newest-first, optionally filtered by workspace, surface, state kind, and privacy.
    func list(
        workspaceID: UUID? = nil,
        surfaceID: UUID? = nil,
        stateKind: String? = nil,
        includePrivate: Bool = false,
        limit: Int = 50
    ) -> [WorkspaceApprovalGate] {
        guard limit > 0 else { return [] }
        lock.lock()
        let snapshot = gates
        lock.unlock()

        var privacyCache: [UUID: Bool] = [:]
        var filtered: [WorkspaceApprovalGate] = []
        filtered.reserveCapacity(min(limit, snapshot.count))

        for gate in snapshot {
            if let workspaceID, gate.workspaceID != workspaceID { continue }
            if let surfaceID, gate.surfaceID != surfaceID { continue }
            if let stateKind, gate.state.wireKind != stateKind { continue }
            if !includePrivate {
                let isPrivate: Bool
                if let cached = privacyCache[gate.workspaceID] {
                    isPrivate = cached
                } else {
                    let computed = isPrivateWorkspace(gate.workspaceID)
                    privacyCache[gate.workspaceID] = computed
                    isPrivate = computed
                }
                if isPrivate { continue }
            }
            filtered.append(gate)
            if filtered.count >= limit { break }
        }
        return filtered
    }

    // MARK: - Branched Outcome Resolution & State Transitions

    /// Resolves a pending gate with one of the three branched outcomes:
    /// - `.approve`: records approval and optionally delivers confirmation to a waiting surface.
    /// - `.changesRequested(feedback)`: requires non-empty feedback and delivers it safely to a
    ///   waiting target surface (never into auth prompts or busy turns).
    /// - `.hold`: marks the gate held without sending any terminal input.
    func resolve(
        id: UUID,
        outcome: WorkspaceApprovalGateOutcome,
        resolvedBy: GlobalChatResolvedDecision.Resolver,
        now: Date = Date()
    ) throws -> WorkspaceApprovalGateResolution {
        let targetState: WorkspaceApprovalGate.State
        let shouldDeliver: Bool
        switch outcome {
        case let .approve(note, deliverConfirmation):
            let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            targetState = .approved(note: (trimmedNote?.isEmpty == false) ? trimmedNote : nil)
            shouldDeliver = deliverConfirmation
        case let .changesRequested(feedback):
            let trimmedFeedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedFeedback.isEmpty else {
                throw WorkspaceApprovalGateError.emptyFeedback
            }
            targetState = .changesRequested(feedback: trimmedFeedback)
            shouldDeliver = true
        case .hold:
            targetState = .held
            shouldDeliver = false
        }

        let updatedGate = try transitionGate(id: id, to: targetState, resolvedBy: resolvedBy, now: now)

        let deliveryStatus: WorkspaceApprovalGateDeliveryStatus
        let deliveredMessage: String?

        if !shouldDeliver {
            deliveryStatus = .notRequested
            deliveredMessage = nil
        } else if let surfaceID = updatedGate.surfaceID {
            if isPrivateWorkspace(updatedGate.workspaceID) {
                deliveryStatus = .skippedPrivateWorkspace
                deliveredMessage = nil
            } else {
                let message: String
                switch updatedGate.state {
                case let .approved(note):
                    message = Self.formatApprovalConfirmation(title: updatedGate.title, note: note)
                case let .changesRequested(feedback):
                    message = Self.formatChangesRequestedMessage(title: updatedGate.title, feedback: feedback)
                case .pending, .held, .superseded:
                    message = ""
                }

                if message.isEmpty {
                    deliveryStatus = .skippedInvalidInput
                    deliveredMessage = nil
                } else {
                    // A gate opened before a relaunch names the ids its terminal had then.
                    let liveIds = RestoredSessionIdAliases.shared
                    deliveryStatus = surfaceDeliverer(
                        liveIds.resolve(updatedGate.workspaceID), liveIds.resolve(surfaceID), message
                    )
                    deliveredMessage = (deliveryStatus == .delivered) ? message : nil
                }
            }
        } else {
            deliveryStatus = .skippedNoSurface
            deliveredMessage = nil
        }

        return WorkspaceApprovalGateResolution(
            gate: updatedGate,
            deliveryStatus: deliveryStatus,
            deliveredMessage: deliveredMessage
        )
    }

    /// Marks a pending gate as `.superseded` without sending any terminal input.
    @discardableResult
    func supersede(
        id: UUID,
        resolvedBy: GlobalChatResolvedDecision.Resolver = .system,
        now: Date = Date()
    ) throws -> WorkspaceApprovalGate {
        try transitionGate(id: id, to: .superseded, resolvedBy: resolvedBy, now: now)
    }

    private func transitionGate(
        id: UUID,
        to nextState: WorkspaceApprovalGate.State,
        resolvedBy: GlobalChatResolvedDecision.Resolver,
        now: Date
    ) throws -> WorkspaceApprovalGate {
        let settled: WorkspaceApprovalGate
        lock.lock()
        guard let index = gates.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            throw WorkspaceApprovalGateError.notFound
        }
        let existing = gates[index]
        guard existing.state.isPending else {
            lock.unlock()
            throw WorkspaceApprovalGateError.alreadySettled(current: existing.state)
        }
        guard let transitioned = existing.transitioning(to: nextState, resolvedBy: resolvedBy, at: now) else {
            lock.unlock()
            throw WorkspaceApprovalGateError.invalidTransition
        }
        gates[index] = transitioned
        settled = transitioned
        revision &+= 1
        lock.unlock()

        recordDecisionIfAllowed(for: settled, resolvedBy: resolvedBy, resolvedAt: now)
        persistCurrentState()
        notifyMutation()
        return settled
    }

    // MARK: - Decision History

    private func recordDecisionIfAllowed(
        for gate: WorkspaceApprovalGate,
        resolvedBy: GlobalChatResolvedDecision.Resolver,
        resolvedAt: Date
    ) {
        // Never leak private workspace gate details to persistent decision history.
        guard !isPrivateWorkspace(gate.workspaceID) else { return }

        let outcomeText: String
        switch gate.state {
        case .pending:
            return
        case let .approved(note):
            if let note, !note.isEmpty {
                outcomeText = "Approved: \(note)"
            } else {
                outcomeText = "Approved"
            }
        case let .changesRequested(feedback):
            outcomeText = "Changes requested: \(feedback)"
        case .held:
            outcomeText = "Held"
        case .superseded:
            outcomeText = "Superseded"
        }

        let summaryText: String
        if let prLabel = gate.prLabel, !prLabel.isEmpty {
            summaryText = "\(gate.title) (\(prLabel)) — \(gate.summary)"
        } else {
            summaryText = "\(gate.title) — \(gate.summary)"
        }

        let decision = GlobalChatResolvedDecision(
            id: gate.id,
            kind: .ask,
            workspaceID: gate.workspaceID,
            surfaceID: gate.surfaceID,
            workspaceTitle: gate.workspaceTitle ?? gate.workspaceID.uuidString,
            surfaceTitle: gate.surfaceTitle,
            summary: Self.boundedSummary(summaryText),
            outcome: Self.boundedSummary(outcomeText),
            resolvedBy: resolvedBy,
            resolvedAt: resolvedAt
        )
        decisionHistory.record(decision)
    }

    private static func boundedSummary(_ raw: String) -> String {
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count <= 200 { return collapsed }
        return String(collapsed.prefix(199)) + "…"
    }

    // MARK: - Safe Surface Delivery Helpers

    nonisolated static func sanitizeForSurfaceDelivery(_ text: String, maxBytes: Int = 3800) -> String {
        let allowed = text.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) || scalar == "\n"
        }
        let cleaned = String(String.UnicodeScalarView(allowed))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(decoding: cleaned.utf8.prefix(maxBytes), as: UTF8.self)
    }

    nonisolated static func formatApprovalConfirmation(title: String, note: String?) -> String {
        let cleanTitle = sanitizeForSurfaceDelivery(title, maxBytes: 256)
        if let note {
            let cleanNote = sanitizeForSurfaceDelivery(note, maxBytes: 3400)
            if !cleanNote.isEmpty {
                return "Approval gate \"\(cleanTitle)\" approved: \(cleanNote)"
            }
        }
        return "Approval gate \"\(cleanTitle)\" approved. Proceed with the next step."
    }

    nonisolated static func formatChangesRequestedMessage(title: String, feedback: String) -> String {
        let cleanTitle = sanitizeForSurfaceDelivery(title, maxBytes: 256)
        let cleanFeedback = sanitizeForSurfaceDelivery(feedback, maxBytes: maxDeliveredFeedbackBytes)
        return "Changes requested on approval gate \"\(cleanTitle)\": \(cleanFeedback)"
    }

    private nonisolated static func defaultIsPrivateWorkspace(_ gateWorkspaceID: UUID) -> Bool {
        let workspaceID = RestoredSessionIdAliases.shared.resolve(gateWorkspaceID)
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                GlobalWorkspaceAccess.shared.isPrivate(workspaceID: workspaceID)
            }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                GlobalWorkspaceAccess.shared.isPrivate(workspaceID: workspaceID)
            }
        }
    }

    private nonisolated static func defaultDeliverToWaitingSurface(
        workspaceID: UUID,
        surfaceID: UUID,
        message: String
    ) -> WorkspaceApprovalGateDeliveryStatus {
        let deliverBlock: @MainActor () -> WorkspaceApprovalGateDeliveryStatus = {
            let access = GlobalWorkspaceAccess.shared
            guard !access.isPrivate(workspaceID: workspaceID) else {
                return .skippedPrivateWorkspace
            }
            guard !access.isShowingAuthPrompt(workspaceID: workspaceID, surfaceID: surfaceID) else {
                return .skippedAuthPrompt
            }
            guard !access.hasPromptUp(workspaceID: workspaceID, surfaceID: surfaceID) else {
                return .skippedBusyOrNotWaiting
            }
            guard let terminal = access.agentTerminal(workspaceID: workspaceID, surfaceID: surfaceID),
                  !terminal.working else {
                return .skippedBusyOrNotWaiting
            }
            guard GlobalWorkspaceAccess.acceptsFollowUp(message) else {
                return .skippedInvalidInput
            }
            guard let prepared = access.prepare(workspaceID: workspaceID, surfaceID: surfaceID, text: message) else {
                return .skippedBusyOrNotWaiting
            }
            return access.deliver(prepared) ? .delivered : .skippedDeliveryFailed
        }

        if Thread.isMainThread {
            return MainActor.assumeIsolated { deliverBlock() }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { deliverBlock() }
        }
    }

    // MARK: - Atomic 0600 Persistence

    private func trimLocked() {
        guard gates.count > maxEntries else { return }
        // Prefer dropping oldest settled gates first so open pending gates survive trimming.
        while gates.count > maxEntries {
            if let oldestSettled = gates.lastIndex(where: { $0.state.isSettled }) {
                gates.remove(at: oldestSettled)
            } else {
                gates.removeLast()
            }
        }
    }

    private func loadLocked() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([WorkspaceApprovalGate].self, from: data) else { return }
        var seen = Set<UUID>()
        var unique: [WorkspaceApprovalGate] = []
        for gate in decoded where seen.insert(gate.id).inserted {
            unique.append(gate)
        }
        unique.sort { $0.createdAt > $1.createdAt }
        gates = unique
        trimLocked()
    }

    private func persistCurrentState() {
        ioLock.lock()
        defer { ioLock.unlock() }

        var privacyCache: [UUID: Bool] = [:]
        while true {
            lock.lock()
            let currentRevision = revision
            if persistedRevision == currentRevision && currentRevision != 0 {
                lock.unlock()
                return
            }
            let snapshot = gates
            lock.unlock()

            // Evaluate privacy checks outside `lock` so MainActor privacy lookups never deadlock.
            let uncheckedWorkspaceIDs = Set(snapshot.map(\.workspaceID)).subtracting(privacyCache.keys)
            for workspaceID in uncheckedWorkspaceIDs {
                privacyCache[workspaceID] = isPrivateWorkspace(workspaceID)
            }

            let persistable = snapshot.filter { privacyCache[$0.workspaceID] != true }

            lock.lock()
            let stillCurrent = (revision == currentRevision)
            lock.unlock()

            if stillCurrent {
                writeAtomically(persistable)
                persistedRevision = currentRevision
                return
            }
        }
    }

    private func writeAtomically(_ snapshot: [WorkspaceApprovalGate]) {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)

            let tempName = ".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp"
            let tempURL = dir.appendingPathComponent(tempName)

            let fd = Darwin.open(
                tempURL.path,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                0o600
            )
            guard fd >= 0 else { return }

            var shouldUnlink = true
            defer {
                if shouldUnlink {
                    _ = Darwin.unlink(tempURL.path)
                }
            }

            guard Darwin.fchmod(fd, 0o600) == 0 else {
                _ = Darwin.close(fd)
                return
            }

            let wroteAll = data.withUnsafeBytes { rawBuffer -> Bool in
                guard let base = rawBuffer.baseAddress else { return true }
                var remaining = rawBuffer.count
                var offset = 0
                while remaining > 0 {
                    let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    remaining -= written
                    offset += written
                }
                return true
            }

            let synced = wroteAll && (Darwin.fsync(fd) == 0)
            let closed = Darwin.close(fd) == 0
            guard synced, closed else { return }

            guard Darwin.rename(tempURL.path, fileURL.path) == 0 else { return }
            shouldUnlink = false
        } catch {
            // Non-fatal: gate persistence failures must never disrupt interactive workflows.
        }
    }

    private func notifyMutation() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        if let onMutation {
            onMutation()
        } else if self === Self.shared {
            MobileChatChangeSignal.shared.note(.global)
        }
    }
}
