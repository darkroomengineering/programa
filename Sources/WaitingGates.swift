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
    /// The agent's words with every hidden character visible. The row offers to show all of them
    /// whenever the width it is drawn at cuts them short.
    let title: String
    let summary: String
    let prLabel: String?
    fileprivate(set) var place: Place
    fileprivate(set) var phase: Phase = .waiting
    /// Whether the row shows its summary, and its title, past their first three lines.
    fileprivate(set) var showsWholeSummary = false
    /// The list change that put this row where it is, until a double-click could no longer carry
    /// over from what was there before. Nil once the row's buttons take the pointer.
    fileprivate var move: Int?

    fileprivate init(gate: WorkspaceApprovalGate, place: Place) {
        self.gate = gate
        self.place = place
        title = Self.oneLine(gate.title)
        summary = Self.revealed(gate.summary)
        prLabel = gate.prLabel.map(Self.oneLine)
    }

    var id: UUID { gate.id }
    var workspaceTitle: String { Self.oneLine(place.workspaceTitle) }
    var takesPointer: Bool { move == nil }

    /// Every kind of line break becomes a plain one first, so none is shown as a hidden character.
    private static func revealed(_ text: String, lineBreak: Character = "\n") -> String {
        GlobalWorkspaceAccess.revealed(String(text.map { $0.isNewline ? lineBreak : $0 }), limit: .max)
    }

    private static func oneLine(_ text: String) -> String { revealed(text, lineBreak: " ") }

    /// Two rows laid out alike put their buttons in the same place, as far as the list can tell.
    /// `rowChangedHeight` covers what only drawing them shows.
    fileprivate func isLaidOutLike(_ other: WaitingGate) -> Bool {
        guard id == other.id, showsWholeSummary == other.showsWholeSummary else { return false }
        return switch (phase, other.phase) {
        case (.waiting, .waiting), (.waiting, .settling), (.settling, .waiting), (.settling, .settling),
             (.composing, .composing), (.ended, .ended):
            true
        default:
            false
        }
    }

    /// Why this feedback cannot be sent whole, or nil when it can.
    static func problem(with feedback: String) -> FeedbackProblem? {
        let limit = WorkspaceApprovalGateStore.maxDeliveredFeedbackBytes
        let typed = WorkspaceApprovalGateStore.sanitizeForSurfaceDelivery(feedback, maxBytes: .max)
        if typed.isEmpty { return .blank }
        return typed.utf8.count > limit ? .tooLong : nil
    }
}

/// The approval gates waiting for a person in an open workspace, and the decisions made on them
/// with the app's own buttons. The gate that has waited longest is first, so a new one goes to the
/// end and never moves a row someone is reading.
@MainActor
final class WaitingGates: ObservableObject {
    static let shared = WaitingGates()

    /// How a button was pressed. The pointer acts on whatever is under it, so it waits for a row
    /// that just moved. The keyboard and VoiceOver act on the focused row, which stays the same
    /// gate wherever it moves, so they never have to.
    enum Press {
        case pointer
        case focused
    }

    @Published private(set) var rows: [WaitingGate] = []

    private let store: WorkspaceApprovalGateStore
    private let locate: @MainActor (WorkspaceApprovalGate) -> WaitingGate.Place?
    private let announce: @MainActor (String) -> Void
    private let afterDoubleClick: @MainActor (@escaping @MainActor () -> Void) -> Void
    private var moves = 0
    private var storeChanges: AnyCancellable?

    init(
        store: WorkspaceApprovalGateStore = .shared,
        locate: @escaping @MainActor (WorkspaceApprovalGate) -> WaitingGate.Place? = WaitingGates.openPlace,
        announce: @escaping @MainActor (String) -> Void = WaitingGates.postAnnouncement,
        afterDoubleClick: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = WaitingGates.waitOutADoubleClick
    ) {
        self.store = store
        self.locate = locate
        self.announce = announce
        self.afterDoubleClick = afterDoubleClick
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
        let shown = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })

        var next = gates.filter(\.state.isPending).compactMap { gate -> WaitingGate? in
            guard let place = locate(gate) else { return nil }
            var row = shown[gate.id] ?? WaitingGate(gate: gate, place: place)
            row.place = place
            return row
        }
        for row in rows where states[row.id]?.isPending != true {
            guard let place = locate(row.gate) else { continue }
            var kept = row
            kept.place = place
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
        // Saved times have whole seconds, so the id keeps gates from the same second in one order.
        next.sort { ($0.gate.createdAt, $0.id.uuidString) < ($1.gate.createdAt, $1.id.uuidString) }
        show(next)
    }

    /// Everything from the first row that is new, gone or laid out differently has moved, and does
    /// not take the pointer until a second click aimed at the old list can no longer arrive. Only a
    /// new row leaves the ones above it in place: a list that got shorter while scrolled to its end
    /// scrolls back, which moves them too.
    private func show(_ list: [WaitingGate]) {
        guard list != rows else { return }
        let alike = zip(rows, list).prefix { $0.isLaidOutLike($1) }.count
        guard alike < max(rows.count, list.count), !list.isEmpty else {
            rows = list
            return
        }
        move(list, from: list.count > rows.count ? alike : 0)
    }

    /// The row was drawn taller or shorter without the list changing, which only its view can see:
    /// feedback wrapped, the length warning came or went, or the width changed. A row that grew
    /// leaves the ones above it in place, unless it grew because someone is typing: the field can
    /// scroll itself into view.
    func rowChangedHeight(_ id: UUID, by change: CGFloat) {
        guard abs(change) >= 1, let index = rows.firstIndex(where: { $0.id == id }) else { return }
        var isComposing = false
        if case .composing = rows[index].phase { isComposing = true }
        move(rows, from: change > 0 && !isComposing ? index : 0)
    }

    private func move(_ list: [WaitingGate], from first: Int) {
        var list = list
        moves += 1
        let move = moves
        for index in list.indices.dropFirst(first) { list[index].move = move }
        rows = list
        afterDoubleClick { [weak self] in
            guard let self else { return }
            // A row that moved again since then waits for its own turn.
            rows = rows.map { row in
                var row = row
                if row.move == move { row.move = nil }
                return row
            }
        }
    }

    /// Lives here because opening or closing a summary moves the rows below it.
    func toggleWholeSummary(_ id: UUID) {
        change(id) { $0.showsWholeSummary.toggle() }
    }

    // MARK: - Decisions

    func approve(_ id: UUID, by press: Press) {
        guard takes(press, id), phase(of: id) == .waiting else { return }
        settle(id, .approve())
    }

    func hold(_ id: UUID, by press: Press) {
        guard takes(press, id), phase(of: id) == .waiting else { return }
        settle(id, .hold)
    }

    func beginFeedback(_ id: UUID, by press: Press) {
        guard takes(press, id), phase(of: id) == .waiting else { return }
        setPhase(.composing(draft: ""), of: id)
    }

    func editFeedback(_ id: UUID, _ draft: String) {
        guard case .composing = phase(of: id) else { return }
        setPhase(.composing(draft: draft), of: id)
    }

    func cancelFeedback(_ id: UUID, by press: Press) {
        guard takes(press, id), case .composing = phase(of: id) else { return }
        setPhase(.waiting, of: id)
    }

    func sendFeedback(_ id: UUID, by press: Press) {
        guard takes(press, id), case .composing(let draft) = phase(of: id), WaitingGate.problem(with: draft) == nil else { return }
        settle(id, .changesRequested(feedback: draft), feedback: draft)
    }

    func dismiss(_ id: UUID, by press: Press) {
        guard takes(press, id), case .ended = phase(of: id) else { return }
        show(rows.filter { $0.id != id })
    }

    private func takes(_ press: Press, _ id: UUID) -> Bool {
        press == .focused || rows.first { $0.id == id }?.takesPointer == true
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
                show(rows.filter { $0.id != id })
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
        change(id) { $0.phase = phase }
    }

    private func change(_ id: UUID, _ edit: (inout WaitingGate) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        var next = rows
        edit(&next[index])
        show(next)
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

    private static func waitOutADoubleClick(_ done: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval) {
            MainActor.assumeIsolated(done)
        }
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
