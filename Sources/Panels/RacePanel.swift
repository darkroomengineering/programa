import Foundation
import Bonsplit

/// A panel that displays a structured side-by-side comparison for a `programa race` session,
/// probing git diff/commit counts and `UltronUsageLedger` turn/token totals per attempt.
@MainActor
final class RacePanel: Panel, ObservableObject {
    private enum RefreshState {
        case settled(generation: UInt64)
        case running(generation: UInt64)

        var generation: UInt64 {
            switch self {
            case .settled(let generation), .running(let generation):
                return generation
            }
        }

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    let id: UUID
    let panelType: PanelType = .race

    private(set) var workspaceId: UUID
    private(set) var sessionID: UUID?

    @Published private(set) var sessions: [RaceSession] = []
    @Published private(set) var session: RaceSession?
    @Published private(set) var attemptMetrics: [RaceAttemptMetrics] = []
    @Published private var refreshState: RefreshState = .settled(generation: 0)
    @Published private(set) var lastRefreshedAt: Date?
    @Published private(set) var displayTitle: String
    @Published private(set) var focusFlashToken: Int = 0

    var isRefreshing: Bool { refreshState.isRunning }
    var displayIcon: String? { "flag.checkered" }
    var isDirty: Bool { false }

    /// Optional decoupled hooks for tests or custom wiring.
    var onFocusWorkspace: ((RaceAttempt) -> Void)?
    var onOpenReview: ((RaceAttempt, String) -> Void)?

    private let store: RaceSessionStore
    private let ledger: UltronUsageLedger

    init(
        workspaceId: UUID,
        sessionID: UUID? = nil,
        store: RaceSessionStore = .shared,
        ledger: UltronUsageLedger = .shared
    ) {
        self.id = UUID()
        self.workspaceId = workspaceId
        self.sessionID = sessionID
        self.store = store
        self.ledger = ledger
        self.displayTitle = Self.title(for: nil)
    }

    func updateWorkspaceId(_ newWorkspaceId: UUID) {
        workspaceId = newWorkspaceId
    }

    private static func title(for session: RaceSession?) -> String {
        guard let session else {
            return String(localized: "race.panel.title.default", defaultValue: "Race Comparison")
        }
        let trimmed = session.prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return String(localized: "race.panel.title.default", defaultValue: "Race Comparison")
        }
        return String(localized: "race.panel.title.prefix", defaultValue: "Race: \(trimmed)")
    }

    // MARK: - Panel protocol

    func focus() {}

    func unfocus() {}

    func close() {}

    func triggerFlash(reason: WorkspaceAttentionFlashReason) {
        _ = reason
        focusFlashToken += 1
    }

    // MARK: - Refresh & Selection

    func selectSession(_ newSessionID: UUID) {
        sessionID = newSessionID
        refresh()
    }

    func refresh() {
        let generation = refreshState.generation &+ 1
        refreshState = .running(generation: generation)
        let targetSessionID = sessionID
        let store = store
        let ledger = ledger

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let allSessions = store.allSessions()
            let activeSession = targetSessionID.flatMap { id in
                allSessions.first(where: { $0.id == id })
            } ?? allSessions.first

            let metrics: [RaceAttemptMetrics]
            if let activeSession {
                metrics = activeSession.attempts.map { attempt in
                    RaceSessionStore.probeAttemptMetrics(
                        attempt,
                        baseRef: activeSession.baseRef,
                        ledger: ledger
                    )
                }
            } else {
                metrics = []
            }

            let refreshedAt = Date()
            DispatchQueue.main.async {
                guard let self, self.refreshState.generation == generation else { return }
                self.sessions = allSessions
                self.session = activeSession
                if self.sessionID == nil, let activeSession {
                    self.sessionID = activeSession.id
                }
                self.attemptMetrics = metrics
                self.displayTitle = Self.title(for: activeSession)
                self.lastRefreshedAt = refreshedAt
                self.refreshState = .settled(generation: generation)
            }
        }
    }

    // MARK: - Attempt Actions

    func focusAttemptWorkspace(_ attempt: RaceAttempt) {
        if let onFocusWorkspace {
            onFocusWorkspace(attempt)
            return
        }
        guard let workspaceUUID = attempt.workspaceID.flatMap(UUID.init(uuidString:)),
              let contexts = AppDelegate.shared?.mainWindowContexts.values else {
            return
        }
        for context in contexts {
            if let workspace = context.tabManager.tabs.first(where: { $0.id == workspaceUUID }) {
                context.tabManager.selectWorkspace(workspace)
                context.window?.makeKeyAndOrderFront(nil)
                if let surfaceUUID = attempt.surfaceID.flatMap(UUID.init(uuidString:)),
                   workspace.panels[surfaceUUID] != nil {
                    workspace.focusPanel(surfaceUUID)
                }
                return
            }
        }
    }

    func openAttemptReview(_ attempt: RaceAttempt) {
        let baseRef = session?.baseRef ?? "origin/main"
        if let onOpenReview {
            onOpenReview(attempt, baseRef)
            return
        }
        guard let workspaceUUID = attempt.workspaceID.flatMap(UUID.init(uuidString:)),
              let contexts = AppDelegate.shared?.mainWindowContexts.values else {
            return
        }
        for context in contexts {
            if let workspace = context.tabManager.tabs.first(where: { $0.id == workspaceUUID }) {
                context.tabManager.selectWorkspace(workspace)
                context.window?.makeKeyAndOrderFront(nil)
                let targetPanelID: UUID? = {
                    if let surfaceUUID = attempt.surfaceID.flatMap(UUID.init(uuidString:)),
                       workspace.panels[surfaceUUID] != nil {
                        return surfaceUUID
                    }
                    return workspace.focusedPanelId ?? workspace.panels.keys.first
                }()
                if let targetPanelID {
                    _ = workspace.newReviewSplit(
                        from: targetPanelID,
                        orientation: .horizontal,
                        mode: .branch,
                        baseBranch: baseRef,
                        focus: true
                    )
                }
                return
            }
        }
    }

    func pickWinner(_ attempt: RaceAttempt) {
        guard var current = session else { return }
        store.markWinner(sessionID: current.id, branch: attempt.branch)
        current.winnerBranch = attempt.branch
        session = current
        if let index = sessions.firstIndex(where: { $0.id == current.id }) {
            sessions[index].winnerBranch = attempt.branch
        }
    }
}
