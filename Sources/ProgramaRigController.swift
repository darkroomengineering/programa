import Bonsplit
import Combine
import Foundation

struct ProgramaActiveSeat: Identifiable, Equatable, Sendable {
    var id: UUID { surfaceId }
    let rigName: String
    let seatName: String
    let seatRole: String
    let provider: ProgramaRigProvider
    let workspaceId: UUID
    let surfaceId: UUID
}

@MainActor
private final class PendingRigInputState {
    var resolved = false
    var observer: NSObjectProtocol?
}

@MainActor
final class ProgramaRigController: ObservableObject {
    static let shared = ProgramaRigController()

    @Published private(set) var activeSeats: [UUID: ProgramaActiveSeat] = [:]

    private init() {}

    func seat(forSurfaceId surfaceId: UUID) -> ProgramaActiveSeat? {
        activeSeats[surfaceId]
    }

    func seats(forRig rigName: String) -> [ProgramaActiveSeat] {
        activeSeats.values.filter { $0.rigName == rigName }
    }

    func unregisterSurface(_ surfaceId: UUID) {
        let removed = activeSeats.removeValue(forKey: surfaceId)
        _ = UltronTaskQueueStore.shared.removeSeat(surfaceId: surfaceId.uuidString, finalState: .done)
        if let seatName = removed?.seatName {
            SeatScopeRegistry.shared.reap(seatId: seatName, reason: "seat.unregistered")
        }
    }

    func bootRig(
        name: String,
        config: ProgramaRigConfig,
        repoRoot: String,
        tabManager: TabManager
    ) {
        guard !config.seats.isEmpty else { return }

        let sharedSeats = config.seats.filter { $0.worktree != true }
        let worktreeSeats = config.seats.filter { $0.worktree == true }

        if !sharedSeats.isEmpty {
            bootSharedWorkspaceSeats(
                rigName: name,
                seats: sharedSeats,
                repoRoot: repoRoot,
                tabManager: tabManager
            )
        }

        if !worktreeSeats.isEmpty {
            let shouldSelectFirstWorktree = sharedSeats.isEmpty
            bootWorktreeSeats(
                rigName: name,
                seats: worktreeSeats,
                repoRoot: repoRoot,
                tabManager: tabManager,
                selectFirst: shouldSelectFirstWorktree
            )
        }
    }

    @discardableResult
    func sendToSeat(
        seatName: String,
        text: String,
        tabManager: TabManager
    ) -> Bool {
        let trimmedTarget = seatName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else { return false }

        let targetLower = trimmedTarget.lowercased()
        let matchingSeats = activeSeats.values.filter { seat in
            seat.seatName.lowercased() == targetLower
                || "\(seat.rigName)/\(seat.seatName)".lowercased() == targetLower
        }

        for seat in matchingSeats {
            guard let workspace = tabManager.tabs.first(where: { $0.id == seat.workspaceId }),
                  let terminalPanel = workspace.terminalPanel(for: seat.surfaceId) else {
                continue
            }
            let sanitized = ProgramaConfigExecutor.sanitizeForExecution(text)
            let payload = (sanitized.hasSuffix("\n") || sanitized.hasSuffix("\r"))
                ? sanitized
                : sanitized + "\n"
            sendInputWhenReady(payload, to: terminalPanel)
            return true
        }

        return false
    }

    // MARK: - Shared Workspace Boot

    private func bootSharedWorkspaceSeats(
        rigName: String,
        seats: [ProgramaRigSeatConfig],
        repoRoot: String,
        tabManager: TabManager
    ) {
        let workspace = tabManager.addWorkspace(
            title: rigName,
            workingDirectory: repoRoot,
            select: true,
            eagerLoadTerminal: true
        )

        var previousPanelId: UUID?
        var firstPanelId: UUID?

        for (index, seat) in seats.enumerated() {
            let panel: TerminalPanel?
            if index == 0 {
                panel = workspace.focusedTerminalPanel
                    ?? workspace.panels.values.compactMap { $0 as? TerminalPanel }.first
            } else if let anchorId = previousPanelId {
                panel = workspace.newTerminalSplit(
                    from: anchorId,
                    orientation: .horizontal,
                    insertFirst: false,
                    focus: false
                )
            } else {
                panel = nil
            }

            guard let panel else {
                NSLog("[ProgramaRig] could not create pane for seat '%@' in rig '%@'", seat.name, rigName)
                continue
            }

            if firstPanelId == nil {
                firstPanelId = panel.id
            }
            previousPanelId = panel.id

            bindAndLaunchSeat(
                rigName: rigName,
                seat: seat,
                workspace: workspace,
                panel: panel
            )
        }

        if let firstPanelId {
            workspace.focusPanel(firstPanelId)
        }
    }

    // MARK: - Worktree Seats Boot

    private func bootWorktreeSeats(
        rigName: String,
        seats: [ProgramaRigSeatConfig],
        repoRoot: String,
        tabManager: TabManager,
        selectFirst: Bool
    ) {
        let baseDirectory = StorageSettings.read().directory
        let parentWorkspaceId = tabManager.selectedWorkspace?.id

        Task.detached(priority: .userInitiated) { [weak tabManager] in
            let resolvedGitRoot = GitWorktreeManager.resolveRepoRoot(from: repoRoot)

            for (index, seat) in seats.enumerated() {
                let selectWorkspace = selectFirst && index == 0

                guard let gitRoot = resolvedGitRoot else {
                    await MainActor.run { [weak tabManager] in
                        guard let tabManager else { return }
                        self.openFallbackSeatWorkspace(
                            rigName: rigName,
                            seat: seat,
                            directory: repoRoot,
                            tabManager: tabManager,
                            select: selectWorkspace
                        )
                    }
                    continue
                }

                let branchName = "rig/\(GitWorktreeManager.branchSlug(rigName))/\(GitWorktreeManager.branchSlug(seat.name))"
                let repoName = GitWorktreeManager.repoName(forRepoRoot: gitRoot)
                let branchSlug = GitWorktreeManager.branchSlug(branchName)
                let worktreePath = (baseDirectory as NSString)
                    .appendingPathComponent(repoName)
                    .appending("/" + branchSlug)

                let targetPath: String?
                let targetBranch: String?

                switch GitWorktreeManager.create(
                    repoRoot: gitRoot,
                    branch: branchName,
                    base: nil,
                    path: worktreePath
                ) {
                case .success(let entry, _):
                    targetPath = entry.path
                    targetBranch = entry.branch ?? branchName
                case .branchCheckedOut(let existingPath):
                    targetPath = existingPath
                    targetBranch = branchName
                case .worktreePathExists:
                    targetPath = worktreePath
                    targetBranch = branchName
                case .gitCommandFailed(let message):
                    NSLog("[ProgramaRig] git worktree create failed for %@/%@: %@", rigName, seat.name, message)
                    targetPath = nil
                    targetBranch = nil
                }

                await MainActor.run { [weak tabManager] in
                    guard let tabManager else { return }
                    if let targetPath {
                        let workspace = tabManager.addWorktreeWorkspace(
                            path: targetPath,
                            branch: targetBranch,
                            repoRoot: gitRoot,
                            parentWorkspaceId: parentWorkspaceId,
                            select: selectWorkspace,
                            eagerLoadTerminal: true
                        )
                        workspace.setCustomTitle(Self.paneTitle(rigName: rigName, seatName: seat.name))
                        if let panel = workspace.focusedTerminalPanel
                            ?? workspace.panels.values.compactMap({ $0 as? TerminalPanel }).first {
                            self.bindAndLaunchSeat(
                                rigName: rigName,
                                seat: seat,
                                workspace: workspace,
                                panel: panel
                            )
                        }
                    } else {
                        self.openFallbackSeatWorkspace(
                            rigName: rigName,
                            seat: seat,
                            directory: repoRoot,
                            tabManager: tabManager,
                            select: selectWorkspace
                        )
                    }
                }
            }
        }
    }

    private func openFallbackSeatWorkspace(
        rigName: String,
        seat: ProgramaRigSeatConfig,
        directory: String,
        tabManager: TabManager,
        select: Bool
    ) {
        let workspace = tabManager.addWorkspace(
            title: Self.paneTitle(rigName: rigName, seatName: seat.name),
            workingDirectory: directory,
            select: select,
            eagerLoadTerminal: true
        )
        if let panel = workspace.focusedTerminalPanel
            ?? workspace.panels.values.compactMap({ $0 as? TerminalPanel }).first {
            bindAndLaunchSeat(
                rigName: rigName,
                seat: seat,
                workspace: workspace,
                panel: panel
            )
        }
    }

    // MARK: - Binding & Terminal Launch

    private func bindAndLaunchSeat(
        rigName: String,
        seat: ProgramaRigSeatConfig,
        workspace: Workspace,
        panel: TerminalPanel
    ) {
        let title = Self.paneTitle(rigName: rigName, seatName: seat.name)
        workspace.setPanelCustomTitle(panelId: panel.id, title: title)

        let trimmedRole = seat.role?.trimmingCharacters(in: .whitespacesAndNewlines)
        let seatRole = (trimmedRole?.isEmpty == false) ? trimmedRole! : seat.name

        activeSeats[panel.id] = ProgramaActiveSeat(
            rigName: rigName,
            seatName: seat.name,
            seatRole: seatRole,
            provider: seat.provider,
            workspaceId: workspace.id,
            surfaceId: panel.id
        )
        _ = UltronTaskQueueStore.shared.upsertSeatState(
            surfaceId: panel.id.uuidString,
            rigName: rigName,
            seatName: seat.name,
            seatRole: seatRole,
            provider: seat.provider.rawValue,
            workspaceId: workspace.id.uuidString,
            state: .working,
            detail: "Seat booted in \(rigName)",
            source: "programa.rig"
        )

        if let command = seat.launchCommand() {
            let sanitized = ProgramaConfigExecutor.sanitizeForExecution(command)
            sendInputWhenReady(sanitized + "\n", to: panel)
        }
    }

    private static func paneTitle(rigName: String, seatName: String) -> String {
        let trimmedRig = rigName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRig.isEmpty else { return seatName }
        return "\(trimmedRig)/\(seatName)"
    }

    private func sendInputWhenReady(_ text: String, to panel: TerminalPanel) {
        if panel.surface.surface != nil {
            panel.sendInput(text)
            return
        }

        let state = PendingRigInputState()

        state.observer = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: panel.surface,
            queue: .main
        ) { [weak panel, state] _ in
            MainActor.assumeIsolated {
                guard !state.resolved, let panel else { return }
                state.resolved = true
                if let observer = state.observer { NotificationCenter.default.removeObserver(observer) }
                state.observer = nil
                panel.sendInput(text)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { @MainActor [state] in
            guard !state.resolved else { return }
            state.resolved = true
            if let observer = state.observer { NotificationCenter.default.removeObserver(observer) }
            state.observer = nil
            NSLog("[ProgramaRig] surface not ready after 5s, dropping launch command (%d chars)", text.count)
        }
    }
}
