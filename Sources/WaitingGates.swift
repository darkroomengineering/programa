import AppKit
import Combine
import Foundation

/// One approval gate in the "Waiting for You" list.
struct WaitingGate: Identifiable, Equatable {
    enum Phase: Equatable {
        case waiting
        case composing(draft: String)
        /// The decision is being recorded, with the feedback being sent if there is any.
        case settling(feedback: String?)
        /// Kept on screen until dismissed, because the person needs to know how it ended.
        case ended(Ending, feedback: String?)
    }

    enum Ending: Equatable {
        /// The changes were recorded, but the agent's terminal did not get the feedback.
        case notDelivered(WorkspaceApprovalGateDeliveryStatus)
        case settledElsewhere(WorkspaceApprovalGate.State)
        case gone
    }

    enum FeedbackProblem: Equatable {
        case blank
        case tooLong
    }

    /// The gate's open workspace, with its terminal if that is still open too.
    struct Place: Equatable {
        let workspaceID: UUID
        let surfaceID: UUID?
        let workspaceTitle: String
    }

    let gate: WorkspaceApprovalGate
    let place: Place
    var phase: Phase = .waiting

    var id: UUID { gate.id }

    /// Why this feedback cannot be sent whole, or nil when it can.
    static func problem(with feedback: String) -> FeedbackProblem? {
        let limit = WorkspaceApprovalGateStore.maxDeliveredFeedbackBytes
        let typed = WorkspaceApprovalGateStore.sanitizeForSurfaceDelivery(feedback, maxBytes: .max)
        if typed.isEmpty { return .blank }
        return typed.utf8.count > limit ? .tooLong : nil
    }
}

/// The approval gates waiting for a person in an open workspace, newest first, and the decisions
/// made on them with the app's own buttons.
@MainActor
final class WaitingGates: ObservableObject {
    static let shared = WaitingGates()

    @Published private(set) var rows: [WaitingGate] = []

    private let store: WorkspaceApprovalGateStore
    private let locate: @MainActor (WorkspaceApprovalGate) -> WaitingGate.Place?
    private let announce: @MainActor (String) -> Void
    private var storeChanges: AnyCancellable?

    init(
        store: WorkspaceApprovalGateStore = .shared,
        locate: @escaping @MainActor (WorkspaceApprovalGate) -> WaitingGate.Place? = WaitingGates.openPlace,
        announce: @escaping @MainActor (String) -> Void = WaitingGates.postAnnouncement
    ) {
        self.store = store
        self.locate = locate
        self.announce = announce
        storeChanges = NotificationCenter.default
            .publisher(for: WorkspaceApprovalGateStore.didChangeNotification, object: store)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        refresh()
    }

    /// Matches the list to the store and the open workspaces, keeping what the person is doing in
    /// each row. A gate settled elsewhere leaves unless that would lose feedback being written.
    func refresh() {
        // The list only drives this Mac's own screen, which also shows private workspaces'
        // notifications. The store keeps private gates off disk and out of the history.
        let gates = store.list(includePrivate: true, limit: WorkspaceApprovalGateStore.maxEntries)
        let states = Dictionary(gates.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        let phases = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.phase) })

        var next = gates.filter(\.state.isPending).compactMap { gate in
            locate(gate).map { WaitingGate(gate: gate, place: $0, phase: phases[gate.id] ?? .waiting) }
        }
        for row in rows where states[row.id]?.isPending != true {
            guard let place = locate(row.gate) else { continue }
            var kept = WaitingGate(gate: row.gate, place: place, phase: row.phase)
            switch row.phase {
            case .settling, .ended:
                break
            case .composing(let draft) where WaitingGate.problem(with: draft) != .blank:
                kept.phase = .ended(Self.ending(for: states[row.id]), feedback: draft)
                announce(Self.message(for: Self.ending(for: states[row.id])))
            case .waiting, .composing:
                continue
            }
            next.append(kept)
        }
        next.sort { $0.gate.createdAt > $1.gate.createdAt }
        if next != rows { rows = next }
    }

    // MARK: - Decisions

    func approve(_ id: UUID) {
        guard phase(of: id) == .waiting else { return }
        settle(id, .approve())
    }

    func hold(_ id: UUID) {
        guard phase(of: id) == .waiting else { return }
        settle(id, .hold)
    }

    func beginFeedback(_ id: UUID) {
        guard phase(of: id) == .waiting else { return }
        setPhase(.composing(draft: ""), of: id)
    }

    func editFeedback(_ id: UUID, _ draft: String) {
        guard case .composing = phase(of: id) else { return }
        setPhase(.composing(draft: draft), of: id)
    }

    func cancelFeedback(_ id: UUID) {
        guard case .composing = phase(of: id) else { return }
        setPhase(.waiting, of: id)
    }

    func sendFeedback(_ id: UUID) {
        guard case .composing(let draft) = phase(of: id), WaitingGate.problem(with: draft) == nil else { return }
        settle(id, .changesRequested(feedback: draft), feedback: draft)
    }

    func dismiss(_ id: UUID) {
        guard case .ended = phase(of: id) else { return }
        rows.removeAll { $0.id == id }
    }

    private func settle(_ id: UUID, _ outcome: WorkspaceApprovalGateOutcome, feedback: String? = nil) {
        setPhase(.settling(feedback: feedback), of: id)
        let store = store
        // Off the main thread: the store writes to disk under a lock that a socket thread can hold
        // while it waits for the main thread to answer its privacy check.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try store.resolve(id: id, outcome: outcome, resolvedBy: .desktop) }
            DispatchQueue.main.async { self?.finish(id, result) }
        }
    }

    private func finish(_ id: UUID, _ result: Result<WorkspaceApprovalGateResolution, Error>) {
        guard case .settling(let feedback) = phase(of: id) else { return }
        let ending: WaitingGate.Ending
        switch result {
        case .success(let resolution):
            switch resolution.deliveryStatus {
            case .delivered, .notRequested:
                rows.removeAll { $0.id == id }
                return
            default:
                ending = .notDelivered(resolution.deliveryStatus)
            }
        case .failure(WorkspaceApprovalGateError.alreadySettled(let state)):
            ending = .settledElsewhere(state)
        case .failure(WorkspaceApprovalGateError.notFound):
            ending = .gone
        case .failure:
            // Refused without settling, so the gate still waits for a decision.
            setPhase(feedback.map { .composing(draft: $0) } ?? .waiting, of: id)
            return
        }
        setPhase(.ended(ending, feedback: feedback), of: id)
        announce(Self.message(for: ending))
    }

    private func phase(of id: UUID) -> WaitingGate.Phase? {
        rows.first { $0.id == id }?.phase
    }

    private func setPhase(_ phase: WaitingGate.Phase, of id: UUID) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].phase = phase
    }

    private static func ending(for state: WorkspaceApprovalGate.State?) -> WaitingGate.Ending {
        state.map { .settledElsewhere($0) } ?? .gone
    }

    // MARK: - The app around the list

    /// A gate opened before a relaunch names ids from that session: its shell's ids are aliased
    /// when it is reattached, and the workspace itself keeps its `referenceID`.
    private static func openPlace(for gate: WorkspaceApprovalGate) -> WaitingGate.Place? {
        guard let app = AppDelegate.shared else { return nil }
        let liveIds = RestoredSessionIdAliases.shared
        let workspace = app.workspaceFor(tabId: liveIds.resolve(gate.workspaceID))
            ?? app.listMainWindowSummaries().lazy
                .compactMap { app.tabManagerFor(windowId: $0.windowId) }
                .flatMap(\.tabs)
                .first { $0.referenceID == gate.workspaceID }
        guard let workspace else { return nil }
        let surfaceID = gate.surfaceID.map(liveIds.resolve)
        return WaitingGate.Place(
            workspaceID: workspace.id,
            surfaceID: surfaceID.flatMap { workspace.panels[$0] == nil ? nil : $0 },
            workspaceTitle: workspace.title
        )
    }

    private static func postAnnouncement(_ message: String) {
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: message,
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }

    // MARK: - Wording

    /// The agent reports its own receipts, so the words say whose claim this is.
    static func verdict(_ verdict: UltronProofVerdict) -> String {
        switch verdict {
        case .pass: String(localized: "waitingGate.proof.pass", defaultValue: "Reported proof: passed")
        case .fail: String(localized: "waitingGate.proof.fail", defaultValue: "Reported proof: failed")
        case .cannotTell: String(localized: "waitingGate.proof.cannotTell", defaultValue: "Reported proof: can’t tell")
        }
    }

    static func message(for ending: WaitingGate.Ending) -> String {
        switch ending {
        case .gone:
            String(localized: "waitingGate.ended.gone", defaultValue: "This request is no longer open.")
        case .settledElsewhere(let state):
            switch state {
            case .approved:
                String(localized: "waitingGate.ended.approved", defaultValue: "Already approved somewhere else.")
            case .changesRequested:
                String(localized: "waitingGate.ended.changesRequested", defaultValue: "Changes were already requested somewhere else.")
            case .held:
                String(localized: "waitingGate.ended.held", defaultValue: "Already put on hold somewhere else.")
            case .pending, .superseded:
                String(localized: "waitingGate.ended.superseded", defaultValue: "Replaced by a newer request.")
            }
        case .notDelivered(let status):
            switch status {
            case .skippedNoSurface:
                String(localized: "waitingGate.notDelivered.noTerminal", defaultValue: "Changes recorded, but the agent did not get your feedback: this request has no terminal.")
            case .skippedPrivateWorkspace:
                String(localized: "waitingGate.notDelivered.private", defaultValue: "Changes recorded, but the agent did not get your feedback: its workspace is private.")
            case .skippedAuthPrompt:
                String(localized: "waitingGate.notDelivered.auth", defaultValue: "Changes recorded, but the agent did not get your feedback: its terminal is asking for a password or sign-in.")
            case .skippedBusyOrNotWaiting:
                String(localized: "waitingGate.notDelivered.busy", defaultValue: "Changes recorded, but the agent did not get your feedback: it is busy or not waiting for input.")
            case .notRequested, .delivered, .skippedInvalidInput, .skippedDeliveryFailed:
                String(localized: "waitingGate.notDelivered.failed", defaultValue: "Changes recorded, but the agent did not get your feedback: typing it into the terminal failed.")
            }
        }
    }
}

extension NSEvent {
    /// A key still held down from an earlier press. Only key events may be asked for `isARepeat`.
    var isKeyRepeat: Bool { type == .keyDown && isARepeat }
}
