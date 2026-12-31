import AppKit
import Bonsplit
import Foundation

private nonisolated enum WorkspaceOutcome<Value> {
    case success(Value)
    case failure(WorkspaceIssue)
}

extension WorkspaceOutcome: Sendable where Value: Sendable {}

@MainActor
final class CompanionWorkspaceService {
    static let shared = CompanionWorkspaceService()

    struct HostAdapter {
        var workspaceScope: @MainActor () -> WorkspaceScope
        var configuredRepositories: @MainActor () -> [MobileChatRepositoryConfiguration]
        var openWorkspacePaths: @MainActor () -> [URL]
        var workspaceDirectory: @MainActor (UUID) -> String?
        var workspaceExists: @MainActor (UUID) -> Bool
        var renameWorkspace: @MainActor (UUID, String) -> WorkspaceIssue?
        var closeWorkspace: @MainActor (UUID) -> WorkspaceIssue?
        var openWorkspace: @MainActor (
            _ path: String,
            _ branch: String?,
            _ repoRoot: String?,
            _ title: String?,
            _ layout: String?,
            _ initialInput: String?
        ) -> UUID?
        var createPane: @MainActor (
            _ workspaceID: UUID,
            _ direction: PaneSplitDirection,
            _ initialInput: String?
        ) -> WorkspaceIssue?
        var closePane: @MainActor (_ workspaceID: UUID, _ surfaceID: UUID) -> WorkspaceIssue?
        var stopPort: @MainActor (_ workspaceID: UUID, _ pid: Int) -> WorkspaceIssue?
        var hasLayout: @MainActor (String) -> Bool
        var addConfiguredRepository: @MainActor (URL) async -> Void
        var buildSnapshot: @MainActor (_ canControl: Bool, _ canUseGlobalChat: Bool) -> WorkspaceSnapshot?

        static let live = HostAdapter(
            workspaceScope: { MobileChatCompanionModel.shared.workspaceScope },
            configuredRepositories: { MobileChatCompanionModel.shared.taskRepositories },
            openWorkspacePaths: { CompanionWorkspaceService.liveOpenWorkspacePaths() },
            workspaceDirectory: { CompanionWorkspaceService.liveWorkspaceDirectory(for: $0) },
            workspaceExists: { CompanionWorkspaceService.liveWorkspace(for: $0) != nil },
            renameWorkspace: { CompanionWorkspaceService.liveRenameWorkspace(workspaceID: $0, title: $1) },
            closeWorkspace: { CompanionWorkspaceService.liveCloseWorkspace(workspaceID: $0) },
            openWorkspace: { path, branch, repoRoot, title, layout, initialInput in
                CompanionWorkspaceService.liveOpenWorkspace(
                    path: path, branch: branch, repoRoot: repoRoot, title: title, layout: layout, initialInput: initialInput
                )
            },
            createPane: { CompanionWorkspaceService.liveCreatePane(workspaceID: $0, direction: $1, initialInput: $2) },
            closePane: { CompanionWorkspaceService.liveClosePane(workspaceID: $0, surfaceID: $1) },
            stopPort: { CompanionWorkspaceService.liveStopPort(workspaceID: $0, pid: $1) },
            hasLayout: { CompanionWorkspaceService.liveLayoutExists($0) },
            addConfiguredRepository: { await MobileChatCompanionModel.shared.addConfiguredRepository($0) },
            buildSnapshot: { _, _ in nil }
        )
    }

    private static let maximumRecentOperations = 64
    private static let maximumSearchResults = 64
    private nonisolated static let maximumDiscoveryVisited = 256

    private let adapter: HostAdapter
    private let workspaces = GlobalWorkspaceAccess.shared
    private var createdWorkspaces: [(specID: UUID, workspaceID: UUID)] = []
    private var createdPanes: [UUID] = []
    private var inFlightCreates: Set<UUID> = []
    /// Stable IDs for non-configured repositories discovered from open workspaces or `~/Developer`.
    private var dynamicRepositoryIDs: [String: UUID] = [:]
    /// First-seen timestamps for usage-limit attention items so snapshot diffs stay deterministic.
    private var usageLimitDates: [UUID: Date] = [:]

    init(adapter: HostAdapter = .live) {
        self.adapter = adapter
    }

    // MARK: - Request Dispatch

    func handle(
        _ request: WorkspaceRequest,
        isAuthorized: @escaping GlobalChatAuthorization = { true },
        canView: @escaping @MainActor @Sendable () -> Bool,
        canControl: @escaping @MainActor @Sendable () -> Bool,
        canUseGlobalChat: @escaping @MainActor @Sendable () -> Bool
    ) async -> WorkspaceResponse {
        guard canView() else { return .failure(.disabled) }

        switch request {
        case .snapshot:
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))

        case let .terminal(workspaceID, surfaceID, promptID):
            if workspaces.isShowingAuthPrompt(workspaceID: workspaceID, surfaceID: surfaceID) {
                return .failure(.authPrompt)
            }
            guard let terminal = workspaces.terminal(workspaceID: workspaceID, surfaceID: surfaceID, promptID: promptID) else {
                return .failure(.notFound)
            }
            return .terminal(terminal)

        case let .diff(workspaceID, surfaceID):
            if workspaces.isShowingAuthPrompt(workspaceID: workspaceID, surfaceID: surfaceID) {
                return .failure(.authPrompt)
            }
            let reply = await GlobalChatDiffActions.diff(
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                workspaces: workspaces,
                isAuthorized: {
                    guard await isAuthorized() else { return false }
                    return await canView()
                }
            )
            return Self.mapDiffResponse(reply)

        case let .searchRepositories(query):
            return await searchRepositories(query: query, isAuthorized: isAuthorized, canView: canView)

        case let .create(spec):
            guard canControl() else { return .failure(.readOnly) }
            return await createWorkspace(spec, isAuthorized: isAuthorized, canControl: canControl, canUseGlobalChat: canUseGlobalChat)

        case let .inspectGitHubRepo(slug):
            guard canControl() else { return .failure(.readOnly) }
            return await inspectGitHubRepo(slug: slug, isAuthorized: isAuthorized, canControl: canControl)

        case let .cloneAndCreate(spec):
            guard canControl() else { return .failure(.readOnly) }
            return await cloneAndCreate(spec, isAuthorized: isAuthorized, canControl: canControl, canUseGlobalChat: canUseGlobalChat)

        case let .rename(workspaceID, title):
            guard canControl() else { return .failure(.readOnly) }
            guard let trimmed = Self.validatedTitle(title) else { return .failure(.invalid) }
            if let issue = adapter.renameWorkspace(workspaceID, trimmed) { return .failure(issue) }
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))

        case let .close(workspaceID):
            guard canControl() else { return .failure(.readOnly) }
            if let issue = adapter.closeWorkspace(workspaceID) { return .failure(issue) }
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))

        case let .createPane(spec):
            guard canControl() else { return .failure(.readOnly) }
            return createPane(spec, canControl: canControl(), canUseGlobalChat: canUseGlobalChat())

        case let .closePane(workspaceID, surfaceID):
            guard canControl() else { return .failure(.readOnly) }
            if let issue = adapter.closePane(workspaceID, surfaceID) { return .failure(issue) }
            MobileChatChangeSignal.shared.note(.workspaces, .global)
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))

        case let .input(workspaceID, surfaceID, input, id, promptID):
            guard canControl() else { return .failure(.readOnly) }
            guard input.isAcceptable else { return .failure(.invalid) }
            if workspaces.isShowingAuthPrompt(workspaceID: workspaceID, surfaceID: surfaceID) {
                return .failure(.authPrompt)
            }
            guard workspaces.deliver(input, id: id, workspaceID: workspaceID, surfaceID: surfaceID, promptID: promptID) else {
                return .failure(.stale)
            }
            return .inputDelivered

        case let .answerPrompt(promptID, allow):
            guard canControl() else { return .failure(.readOnly) }
            guard workspaces.answer(promptID: promptID, allow: allow) else { return .failure(.stale) }
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))

        case let .pickPrompt(promptID, number):
            guard canControl() else { return .failure(.readOnly) }
            guard workspaces.pick(promptID: promptID, number: number) else { return .failure(.stale) }
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))

        case let .chooseAsk(cardID, option):
            guard canControl() else { return .failure(.readOnly) }
            if WorkspaceCIFailureTrigger.shared.hasPendingItem(cardID) {
                switch WorkspaceCIFailureTrigger.shared.handleAskOption(itemID: cardID, option: option) {
                case .delivered:
                    MobileChatChangeSignal.shared.note(.workspaces, .global)
                    return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))
                case .refused(.authPromptShowing):
                    return .failure(.authPrompt)
                case .refused(.agentBusy), .refused(.draftInProgress), .refused(.promptHoldShowing):
                    return .failure(.busy)
                case .refused(.privateWorkspace), .refused(.surfaceUnavailable), .refused(.agentNotReady):
                    return .failure(.stale)
                case .refused(.invalidPrompt):
                    return .failure(.invalid)
                }
            }
            let choice = GlobalChatCards.shared.choose(cardID, option: option, record: { _ in true }, unrecord: { _ in })
            switch choice {
            case .stale: return .failure(.stale)
            case .storageFailed: return .failure(.storage)
            case .sent, .settled:
                MobileChatChangeSignal.shared.note(.workspaces, .global)
                return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))
            }

        case let .shipPR(workspaceID, headSHA):
            guard canControl() else { return .failure(.readOnly) }
            GlobalChatCards.shared.reconcile(workspaces.snapshot())
            guard let card = GlobalChatCards.shared.all.first(where: { card in
                guard card.state.isPending, case let .ship(ship) = card.content else { return false }
                return ship.workspaceID == workspaceID && ship.headSHA == headSHA
            }) else {
                return .failure(.stale)
            }
            let choice = await GlobalChatCards.shared.ship(
                card.id,
                isAuthorized: {
                    guard await isAuthorized() else { return false }
                    return await canControl()
                },
                allowsTyping: canControl,
                record: { _ in true },
                unrecord: { _ in }
            )
            switch choice {
            case .stale: return .failure(.stale)
            case .storageFailed: return .failure(.storage)
            case .sent, .settled:
                MobileChatChangeSignal.shared.note(.workspaces, .global)
                return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))
            }

        case let .scheduleUsageLimitResume(actionID):
            guard canControl() else { return .failure(.readOnly) }
            guard GlobalChatUsageLimits.shared.resume(actionID) == true else { return .failure(.stale) }
            MobileChatChangeSignal.shared.note(.workspaces, .global)
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))

        case let .dismissAttention(id):
            guard canControl() else { return .failure(.readOnly) }
            _ = GlobalChatCards.shared.settle(id, as: .dismissed)
            GlobalChatUsageLimits.shared.dismiss(id)
            WorkspaceCIFailureTrigger.shared.dismiss(id)
            MobileChatChangeSignal.shared.note(.workspaces, .global)
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))

        case let .reviewComment(workspaceID, surfaceID, filePath, startLine, endLine, text, worktree):
            guard canControl() else { return .failure(.readOnly) }
            return await performDiffAction(
                .comment(path: filePath, startLine: startLine, endLine: endLine, text: text),
                worktree: worktree, workspaceID: workspaceID, surfaceID: surfaceID, isAuthorized: isAuthorized, canControl: canControl
            )

        case let .reviewRemoveComment(workspaceID, surfaceID, commentID, worktree):
            guard canControl() else { return .failure(.readOnly) }
            return await performDiffAction(
                .removeComment(commentID),
                worktree: worktree, workspaceID: workspaceID, surfaceID: surfaceID, isAuthorized: isAuthorized, canControl: canControl
            )

        case let .reviewSend(workspaceID, surfaceID, worktree):
            guard canControl() else { return .failure(.readOnly) }
            return await performDiffAction(
                .send,
                worktree: worktree, workspaceID: workspaceID, surfaceID: surfaceID, isAuthorized: isAuthorized, canControl: canControl
            )

        case let .askToFix(workspaceID, surfaceID, filePath, worktree):
            guard canControl() else { return .failure(.readOnly) }
            return await performDiffAction(
                .askToFix(path: filePath),
                worktree: worktree, workspaceID: workspaceID, surfaceID: surfaceID, isAuthorized: isAuthorized, canControl: canControl
            )

        case let .revertFile(workspaceID, surfaceID, filePath, revision, worktree):
            guard canControl() else { return .failure(.readOnly) }
            return await performDiffAction(
                .revert(path: filePath, revision: revision),
                worktree: worktree, workspaceID: workspaceID, surfaceID: surfaceID, isAuthorized: isAuthorized, canControl: canControl
            )

        case let .stopPort(workspaceID, pid):
            guard canControl() else { return .failure(.readOnly) }
            if let issue = adapter.stopPort(workspaceID, pid) { return .failure(issue) }
            MobileChatChangeSignal.shared.note(.workspaces)
            return .snapshot(snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat()))
        }
    }

    // MARK: - Snapshot

    func snapshot(canControl: Bool, canUseGlobalChat: Bool) -> WorkspaceSnapshot {
        if let custom = adapter.buildSnapshot(canControl, canUseGlobalChat) {
            return custom
        }
        let capabilities = WorkspaceCapabilities(
            canView: true,
            canControl: canControl,
            canCreate: canControl,
            canCloneGitHub: canControl,
            canUseGlobalChat: canUseGlobalChat,
            canDiff: true,
            canDiffActions: canControl,
            canManagePanes: canControl,
            canManagePorts: canControl,
            supportsPush: true,
            supportsLiveTerminal: true,
            supportsTerminalStream: MobileChatCompanionModel.shared.streamTerminals ? true : nil
        )

        let globalWorkspaces = workspaces.snapshot()
        GlobalChatCards.shared.reconcile(globalWorkspaces)
        let globalByID = Dictionary(globalWorkspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let portsByWorkspace = Dictionary(
            PortsHubStore.shared.workspaceSnapshot().map { ($0.workspaceId, $0.rows) },
            uniquingKeysWith: { first, _ in first }
        )
        // Resolve each checkout once for this snapshot. A later request may see a relinked checkout.
        let configuredRepos = adapter.configuredRepositories().map(ConfiguredRepository.init)
        lazy var worktreesDirectory = Self.worktreesDirectoryURL()

        let liveWorkspaces = Self.orderedVisibleWorkspaces(excludingPrivate: workspaces)
        var remoteWorkspaces: [RemoteWorkspace] = []
        var openRepoPaths: [URL] = []

        for workspace in liveWorkspaces {
            let globalWorkspace = globalByID[workspace.id]
            let globalSurfaces = Dictionary(
                (globalWorkspace?.surfaces ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let orderedPanels = TerminalController.shared.orderedPanels(in: workspace).compactMap { $0 as? TerminalPanel }
            let remoteSurfaces = orderedPanels.map { terminal -> RemoteSurface in
                let info = globalSurfaces[terminal.id]
                let surfaceTitle = info?.title ?? Self.bounded(workspace.panelTitle(panelId: terminal.id) ?? terminal.title, bytes: 256)
                return RemoteSurface(
                    id: terminal.id,
                    paneID: workspace.paneId(forPanelId: terminal.id)?.id,
                    title: surfaceTitle,
                    provider: info?.provider,
                    activity: info?.activity,
                    prompt: info?.prompt,
                    seatName: info?.seatName,
                    seatRole: info?.seatRole,
                    isFocused: workspace.focusedPanelId == terminal.id
                )
            }

            let rawDirectory = workspace.currentDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayDirectory = rawDirectory.isEmpty ? nil : (rawDirectory as NSString).abbreviatingWithTildeInPath
            let repoRootPath = Self.fastRepoRoot(for: workspace, configured: configuredRepos)
            if let repoRootPath,
               let validRoot = Self.validateBaseCandidate(
                   URL(fileURLWithPath: repoRootPath, isDirectory: true),
                   worktreesDirectory: worktreesDirectory
               ) {
                openRepoPaths.append(validRoot)
            }

            let shipCandidates = workspaces.shipCandidates(workspaceID: workspace.id)
            let pullRequest = Self.remotePullRequest(
                for: workspace,
                orderedSurfaceIDs: remoteSurfaces.map(\.id),
                shipCandidates: shipCandidates
            )
            let ports = (portsByWorkspace[workspace.id] ?? []).map {
                RemotePort(port: $0.port, pid: $0.pid, process: $0.command)
            }

            remoteWorkspaces.append(RemoteWorkspace(
                id: workspace.id,
                referenceID: workspace.referenceID,
                title: Self.bounded(workspace.title, bytes: 256),
                directory: displayDirectory,
                repoRoot: repoRootPath.map { ($0 as NSString).abbreviatingWithTildeInPath },
                gitBranch: workspace.worktreeBranch ?? workspace.gitBranch?.branch,
                isWorktree: workspace.worktreeBranch != nil,
                isPinned: workspace.isPinned,
                unreadCount: TerminalNotificationStore.shared.unreadCount(forTabId: workspace.id),
                pullRequest: pullRequest,
                ports: ports,
                surfaces: remoteSurfaces
            ))
        }

        let repositories = buildRepositoryList(configured: configuredRepos, openRepoPaths: openRepoPaths)
        let layouts = ProgramaLayoutStore.shared.list().map(\.name)
        let attention = buildAttentionItems(remoteWorkspaces: remoteWorkspaces)
        let artifacts = GlobalChatController.shared.publishedArtifacts(for: globalWorkspaces)

        return WorkspaceSnapshot(
            hostName: Self.hostDisplayName(),
            hostPlatform: .macos,
            capabilities: capabilities,
            workspaces: remoteWorkspaces,
            repositories: repositories,
            layouts: layouts,
            attention: attention,
            artifacts: artifacts
        )
    }

    private struct ConfiguredRepository {
        let configuration: MobileChatRepositoryConfiguration
        let path: String
        let prefix: String

        init(_ configuration: MobileChatRepositoryConfiguration) {
            self.configuration = configuration
            path = configuration.checkout.standardizedFileURL.resolvingSymlinksInPath().path
            prefix = path + "/"
        }
    }

    private func buildRepositoryList(
        configured: [ConfiguredRepository],
        openRepoPaths: [URL]
    ) -> [RemoteRepository] {
        var result: [RemoteRepository] = []
        var seenPaths = Set<String>()
        for repo in configured {
            let path = repo.path
            guard seenPaths.insert(path).inserted else { continue }
            result.append(RemoteRepository(
                id: repo.configuration.id,
                name: repo.configuration.name,
                displayPath: (path as NSString).abbreviatingWithTildeInPath,
                source: .configured,
                defaultBranch: nil
            ))
        }
        for url in openRepoPaths {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard seenPaths.insert(path).inserted else { continue }
            result.append(RemoteRepository(
                id: repositoryID(forPath: path),
                name: url.lastPathComponent,
                displayPath: (path as NSString).abbreviatingWithTildeInPath,
                source: .openWorkspace,
                defaultBranch: nil
            ))
        }
        return result
    }

    private func buildAttentionItems(remoteWorkspaces: [RemoteWorkspace]) -> [WorkspaceAttentionItem] {
        var items: [WorkspaceAttentionItem] = []

        for workspace in remoteWorkspaces {
            for surface in workspace.surfaces {
                guard let prompt = surface.prompt else { continue }
                items.append(WorkspaceAttentionItem(
                    id: prompt.id,
                    kind: .prompt,
                    workspaceID: workspace.id,
                    surfaceID: surface.id,
                    workspaceTitle: workspace.title,
                    surfaceTitle: surface.title,
                    date: prompt.date ?? .distantPast,
                    prompt: prompt
                ))
            }
        }

        let workspacesByID = Dictionary(remoteWorkspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for card in GlobalChatCards.shared.all where card.state.isPending {
            switch card.content {
            case let .ask(ask):
                items.append(WorkspaceAttentionItem(
                    id: card.id,
                    kind: .ask,
                    workspaceID: ask.workspaceID,
                    surfaceID: ask.surfaceID,
                    workspaceTitle: ask.workspaceTitle,
                    surfaceTitle: ask.surfaceTitle,
                    date: card.date,
                    ask: ask
                ))
            case let .ship(ship):
                let wsPR = workspacesByID[ship.workspaceID]?.pullRequest
                let pr = RemotePullRequest(
                    number: ship.number,
                    label: ship.label,
                    status: .open,
                    checks: .pass,
                    headSHA: ship.headSHA,
                    url: wsPR?.number == ship.number ? wsPR?.url : nil,
                    surfaceID: ship.surfaceID,
                    canShip: true
                )
                items.append(WorkspaceAttentionItem(
                    id: card.id,
                    kind: .readyPR,
                    workspaceID: ship.workspaceID,
                    surfaceID: ship.surfaceID,
                    workspaceTitle: ship.workspaceTitle,
                    surfaceTitle: nil,
                    date: card.date,
                    pullRequest: pr
                ))
            case .followUp, .task, .unsupported:
                break
            }
        }

        let activeUsageLimitIDs = Set(GlobalChatUsageLimits.shared.actions.map(\.id))
        usageLimitDates = usageLimitDates.filter { activeUsageLimitIDs.contains($0.key) }
        for action in GlobalChatUsageLimits.shared.actions {
            guard let limit = action.usageLimit else { continue }
            let seenAt = usageLimitDates[action.id] ?? {
                let now = Date()
                usageLimitDates[action.id] = now
                return now
            }()
            items.append(WorkspaceAttentionItem(
                id: action.id,
                kind: .usageLimit,
                workspaceID: action.workspaceID,
                surfaceID: action.surfaceID,
                workspaceTitle: action.workspaceTitle,
                surfaceTitle: action.surfaceTitle,
                date: seenAt,
                usageLimit: limit
            ))
        }

        let visibleWorkspaceIDs = Set(remoteWorkspaces.map(\.id))
        let fallbackSurfaceIDs = Dictionary(
            remoteWorkspaces.compactMap { workspace -> (UUID, UUID)? in
                guard let surfaceID = workspace.surfaces.first(where: \.isFocused)?.id ?? workspace.surfaces.first?.id else {
                    return nil
                }
                return (workspace.id, surfaceID)
            },
            uniquingKeysWith: { first, _ in first }
        )
        items.append(contentsOf: WorkspaceCIFailureTrigger.shared.attentionItems(
            visibleWorkspaceIDs: visibleWorkspaceIDs,
            fallbackSurfaceIDs: fallbackSurfaceIDs
        ))

        return items.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    // MARK: - Create & Clone

    private func createWorkspace(
        _ spec: WorkspaceCreateSpec,
        isAuthorized: @escaping GlobalChatAuthorization,
        canControl: @escaping @MainActor () -> Bool,
        canUseGlobalChat: @escaping @MainActor () -> Bool
    ) async -> WorkspaceResponse {
        if let existing = createdWorkspaces.first(where: { $0.specID == spec.id }) {
            return .created(
                workspaceID: existing.workspaceID,
                snapshot: snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat())
            )
        }
        guard inFlightCreates.insert(spec.id).inserted else { return .failure(.busy) }
        defer { inFlightCreates.remove(spec.id) }

        let customTitle: String?
        if let rawTitle = spec.title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
            guard let validated = Self.validatedTitle(rawTitle) else { return .failure(.invalid) }
            customTitle = validated
        } else {
            customTitle = nil
        }

        if let layout = spec.layout, !layout.isEmpty {
            guard ProgramaLayoutStore.isValidName(layout), adapter.hasLayout(layout) else { return .failure(.invalid) }
        }

        if let branch = spec.branch, !branch.isEmpty, !Self.isValidBranchName(branch) {
            return .failure(.invalid)
        }
        if let baseBranch = spec.baseBranch, !baseBranch.isEmpty, !Self.isValidBranchName(baseBranch) {
            return .failure(.invalid)
        }

        let scope = adapter.workspaceScope()
        let allowedRoots = adapter.configuredRepositories().map(\.checkout)
        let openRoots = adapter.openWorkspacePaths()

        let resolvedTarget: URL
        switch resolveTarget(spec.target, scope: scope, allowedRoots: allowedRoots, openRoots: openRoots) {
        case let .success(url): resolvedTarget = url
        case let .failure(issue): return .failure(issue)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedTarget.path, isDirectory: &isDir), isDir.boolValue else {
            return .failure(.notFound)
        }

        let initialInput: String?
        let promptFile: URL?
        switch buildInitialInput(mode: spec.mode, command: spec.command, provider: spec.provider, prompt: spec.prompt) {
        case let .success((input, file)):
            initialInput = input
            promptFile = file
        case let .failure(issue):
            return .failure(issue)
        }
        var consumedPromptFile = false
        defer {
            if !consumedPromptFile, let promptFile {
                try? FileManager.default.removeItem(at: promptFile)
            }
        }

        let workspaceID: UUID?
        if spec.mode.usesWorktree {
            let branch = (spec.branch?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? "programa-mobile/\(spec.id.uuidString.lowercased())"
            let baseBranch = spec.baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
            let worktreesDir = StorageSettings.read().directory
            let treeResult: WorkspaceOutcome<CompanionWorktree> = await Task.detached(priority: .userInitiated) {
                guard let repoRoot = GitWorktreeManager.resolveRepoRoot(from: resolvedTarget.path) else {
                    return .failure(.invalid)
                }
                let rootURL = URL(fileURLWithPath: repoRoot, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
                guard Self.validateDirectoryPath(
                    rootURL.path,
                    scope: scope,
                    allowedRoots: allowedRoots,
                    openWorkspaceRoots: openRoots
                ) != nil else {
                    return .failure(.invalid)
                }
                do {
                    let tree = try CompanionTaskAccess.prepareWorktree(
                        checkout: rootURL,
                        branch: branch,
                        base: (baseBranch?.isEmpty == false) ? baseBranch : nil,
                        baseDirectory: worktreesDir,
                        expected: nil
                    )
                    return .success(tree)
                } catch {
                    return .failure(.unavailable)
                }
            }.value

            guard await isAuthorized() else { return .failure(.disabled) }
            guard canControl() else {
                if case let .success(tree) = treeResult {
                    await Task.detached(priority: .utility) {
                        _ = GitWorktreeManager.remove(repoRoot: tree.root, path: tree.url.path, force: false)
                    }.value
                }
                return .failure(.readOnly)
            }
            let tree: CompanionWorktree
            switch treeResult {
            case let .success(prepared): tree = prepared
            case let .failure(issue): return .failure(issue)
            }

            workspaceID = adapter.openWorkspace(
                tree.url.path, tree.branch, tree.root, customTitle, spec.layout, initialInput
            )
            if workspaceID == nil {
                await Task.detached(priority: .utility) {
                    _ = GitWorktreeManager.remove(repoRoot: tree.root, path: tree.url.path, force: false)
                }.value
            }
        } else {
            workspaceID = adapter.openWorkspace(
                resolvedTarget.path, nil, nil, customTitle, spec.layout, initialInput
            )
        }

        guard let workspaceID else { return .failure(.unavailable) }
        consumedPromptFile = true
        recordCreatedWorkspace(specID: spec.id, workspaceID: workspaceID)
        MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
        return .created(
            workspaceID: workspaceID,
            snapshot: snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat())
        )
    }

    private func inspectGitHubRepo(
        slug rawSlug: String,
        isAuthorized: @escaping GlobalChatAuthorization,
        canControl: @escaping @MainActor () -> Bool
    ) async -> WorkspaceResponse {
        let slug = rawSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GlobalChatTaskRepositories.isSlug(slug) else { return .failure(.invalid) }
        let candidates = adapter.configuredRepositories().map(\.checkout) + adapter.openWorkspacePaths()

        let result: WorkspaceOutcome<GitHubRepoPreview> = await Task.detached(priority: .userInitiated) {
            let deadline = GlobalChatTaskRepositories.Deadline.after(GlobalChatTaskRepositories.discoveryLimit)
            guard let repo = GlobalChatTaskRepositories.githubRepository(slug, deadline: deadline) else {
                let probe = CanonicalSubprocessRunner.run(
                    executable: "gh",
                    arguments: ["auth", "status"],
                    currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
                    timeout: 5,
                    stdoutLimit: 8 * 1024,
                    stderrLimit: 8 * 1024,
                    environmentOverrides: CanonicalSubprocessRunner.automaticGitEnvironment
                )
                if probe.outcome != .exited || probe.exitStatus != 0 {
                    return .failure(.ghUnavailable)
                }
                return .failure(.notFound)
            }
            guard let visibility = GlobalChatTaskProposal.Visibility(rawValue: repo.visibility) else {
                return .failure(.unavailable)
            }
            let existing: URL?
            switch GlobalChatTaskRepositories.checkout(forSlug: repo.nameWithOwner, candidates: candidates, deadline: deadline) {
            case let .found(url): existing = url
            case .notFound, .incomplete: existing = nil
            }
            let destination = GlobalChatTaskRepositories.cloneDestination(for: repo.nameWithOwner)
            if existing == nil, destination == nil {
                return .failure(.destinationTaken)
            }
            return .success(GitHubRepoPreview(
                slug: repo.nameWithOwner,
                visibility: visibility,
                isFork: repo.isFork,
                existingPath: existing.map { ($0.path as NSString).abbreviatingWithTildeInPath },
                cloneDestination: (destination?.path ?? existing?.path ?? "")
            ))
        }.value

        guard await isAuthorized() else { return .failure(.disabled) }
        guard canControl() else { return .failure(.readOnly) }
        switch result {
        case let .success(preview): return .githubPreview(preview)
        case let .failure(issue): return .failure(issue)
        }
    }

    private func cloneAndCreate(
        _ spec: WorkspaceCloneSpec,
        isAuthorized: @escaping GlobalChatAuthorization,
        canControl: @escaping @MainActor () -> Bool,
        canUseGlobalChat: @escaping @MainActor () -> Bool
    ) async -> WorkspaceResponse {
        if let existing = createdWorkspaces.first(where: { $0.specID == spec.id }) {
            return .created(
                workspaceID: existing.workspaceID,
                snapshot: snapshot(canControl: canControl(), canUseGlobalChat: canUseGlobalChat())
            )
        }
        guard inFlightCreates.insert(spec.id).inserted else { return .failure(.busy) }
        defer { inFlightCreates.remove(spec.id) }

        let slug = spec.slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GlobalChatTaskRepositories.isSlug(slug) else { return .failure(.invalid) }
        guard let destinationURL = Self.validateCloneDestination(spec.destination) else { return .failure(.invalid) }

        if let layout = spec.layout, !layout.isEmpty {
            guard ProgramaLayoutStore.isValidName(layout), adapter.hasLayout(layout) else { return .failure(.invalid) }
        }
        if let rawTitle = spec.title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty,
           Self.validatedTitle(rawTitle) == nil {
            return .failure(.invalid)
        }

        let cloneResult: WorkspaceOutcome<GlobalChatTaskRepositories.ClonedCheckout> = await Task.detached(priority: .userInitiated) {
            guard let repo = GlobalChatTaskRepositories.githubRepository(slug) else {
                return .failure(.ghUnavailable)
            }
            switch GlobalChatTaskRepositories.clone(repo.nameWithOwner, to: destinationURL) {
            case let .success(cloned):
                return .success(cloned)
            case .failure(.destinationTaken):
                return .failure(.destinationTaken)
            case .failure(.failed):
                return .failure(.cloneFailed)
            }
        }.value

        let cloned: GlobalChatTaskRepositories.ClonedCheckout
        switch cloneResult {
        case let .success(value): cloned = value
        case let .failure(issue): return .failure(issue)
        }

        guard await isAuthorized() else {
            await Task.detached(priority: .utility) { cloned.remove() }.value
            return .failure(.disabled)
        }
        guard canControl() else {
            await Task.detached(priority: .utility) { cloned.remove() }.value
            return .failure(.readOnly)
        }

        if adapter.workspaceScope() == .allowedFolders {
            await adapter.addConfiguredRepository(cloned.url)
        }

        inFlightCreates.remove(spec.id)
        let createSpec = WorkspaceCreateSpec(
            id: spec.id,
            mode: spec.mode,
            target: .path(cloned.url.path),
            title: spec.title,
            branch: nil,
            baseBranch: nil,
            layout: spec.layout,
            command: spec.command,
            provider: spec.provider,
            prompt: spec.prompt
        )
        return await createWorkspace(createSpec, isAuthorized: isAuthorized, canControl: canControl, canUseGlobalChat: canUseGlobalChat)
    }

    // MARK: - Pane Management

    private func createPane(
        _ spec: WorkspacePaneCreateSpec,
        canControl: Bool,
        canUseGlobalChat: Bool
    ) -> WorkspaceResponse {
        if createdPanes.contains(spec.id) {
            return .snapshot(snapshot(canControl: canControl, canUseGlobalChat: canUseGlobalChat))
        }
        let mode: WorkspaceCreateMode = spec.provider != nil ? .agent : .terminal
        let initialInput: String?
        let promptFile: URL?
        switch buildInitialInput(mode: mode, command: spec.command, provider: spec.provider, prompt: spec.prompt) {
        case let .success((input, file)):
            initialInput = input
            promptFile = file
        case let .failure(issue):
            return .failure(issue)
        }
        if let issue = adapter.createPane(spec.workspaceID, spec.direction, initialInput) {
            if let promptFile { try? FileManager.default.removeItem(at: promptFile) }
            return .failure(issue)
        }
        createdPanes.append(spec.id)
        if createdPanes.count > Self.maximumRecentOperations {
            createdPanes.removeFirst(createdPanes.count - Self.maximumRecentOperations)
        }
        MobileChatChangeSignal.shared.note(.workspaces, .global)
        return .snapshot(snapshot(canControl: canControl, canUseGlobalChat: canUseGlobalChat))
    }

    // MARK: - Search Repositories

    private func searchRepositories(
        query rawQuery: String,
        isAuthorized: @escaping GlobalChatAuthorization,
        canView: @escaping @MainActor () -> Bool
    ) async -> WorkspaceResponse {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.utf8.count <= 256 else { return .failure(.invalid) }

        let scope = adapter.workspaceScope()
        let configured = adapter.configuredRepositories()
        let openPaths = adapter.openWorkspacePaths()

        var entries: [(path: String, repo: RemoteRepository)] = []
        var seen = Set<String>()

        for repo in configured {
            let path = repo.checkout.standardizedFileURL.resolvingSymlinksInPath().path
            guard seen.insert(path).inserted else { continue }
            entries.append((path, RemoteRepository(
                id: repo.id,
                name: repo.name,
                displayPath: (path as NSString).abbreviatingWithTildeInPath,
                source: .configured,
                defaultBranch: nil
            )))
        }

        for url in openPaths {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard seen.insert(path).inserted else { continue }
            entries.append((path, RemoteRepository(
                id: repositoryID(forPath: path),
                name: url.lastPathComponent,
                displayPath: (path as NSString).abbreviatingWithTildeInPath,
                source: .openWorkspace,
                defaultBranch: nil
            )))
        }

        if scope == .developerAndOpenWorkspaces {
            let discovered = await Task.detached(priority: .utility) {
                Self.discoverDeveloperRepositories()
            }.value
            guard await isAuthorized(), canView() else { return .failure(.disabled) }
            for url in discovered {
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard seen.insert(path).inserted else { continue }
                entries.append((path, RemoteRepository(
                    id: repositoryID(forPath: path),
                    name: url.lastPathComponent,
                    displayPath: (path as NSString).abbreviatingWithTildeInPath,
                    source: .discovered,
                    defaultBranch: nil
                )))
            }
        }

        let filtered = entries.map(\.repo).filter { repo in
            guard !query.isEmpty else { return true }
            return repo.name.localizedCaseInsensitiveContains(query)
                || repo.displayPath.localizedCaseInsensitiveContains(query)
        }
        return .repositories(Array(filtered.prefix(Self.maximumSearchResults)))
    }

    // MARK: - Diff Actions Helper

    private func performDiffAction(
        _ action: GlobalChatDiffActions.Action,
        worktree: String?,
        workspaceID: UUID,
        surfaceID: UUID,
        isAuthorized: @escaping GlobalChatAuthorization,
        canControl: @escaping @MainActor @Sendable () -> Bool
    ) async -> WorkspaceResponse {
        let reply = await GlobalChatDiffActions.perform(
            action,
            worktree: worktree,
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            workspaces: workspaces,
            isAuthorized: {
                guard await isAuthorized() else { return false }
                return await canControl()
            },
            allowsTyping: canControl
        )
        return Self.mapDiffResponse(reply)
    }

    // MARK: - Validation & Scope Helpers

    /// Resolves and validates a directory path against `WorkspaceScope`.
    /// Always rejects paths outside `homeDirectory`, `$HOME` itself, hidden directories (e.g. `~/.ssh`, `~/.claude`),
    /// symlinks resolving to rejected locations, and Programa's internal worktrees directory.
    nonisolated static func validateDirectoryPath(
        _ rawPath: String,
        scope: WorkspaceScope,
        allowedRoots: [URL],
        openWorkspaceRoots: [URL],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        worktreesDirectory: URL? = nil
    ) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 1_024,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        let home = homeDirectory.resolvingSymlinksInPath().standardizedFileURL
        let expanded: String
        if trimmed == "~" {
            return nil
        } else if trimmed.hasPrefix("~/") {
            expanded = home.path + "/" + trimmed.dropFirst(2)
        } else if trimmed.hasPrefix("/") {
            expanded = trimmed
        } else {
            return nil
        }

        let resolved = URL(fileURLWithPath: expanded, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        guard isSafeHomeSubpath(resolved, home: home, worktreesDirectory: worktreesDirectory) else {
            return nil
        }

        let canonicalAllowed = allowedRoots.map { $0.resolvingSymlinksInPath().standardizedFileURL }
        if canonicalAllowed.contains(where: { isSameOrDescendant(resolved, of: $0) }) {
            return resolved
        }

        switch scope {
        case .allowedFolders:
            return nil
        case .developerAndOpenWorkspaces:
            let developer = home.appendingPathComponent("Developer", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            if isSafeHomeSubpath(developer, home: home, worktreesDirectory: worktreesDirectory),
               isSameOrDescendant(resolved, of: developer) {
                return resolved
            }
            let canonicalOpen = openWorkspaceRoots.map { $0.resolvingSymlinksInPath().standardizedFileURL }
            if canonicalOpen.contains(where: {
                isSafeHomeSubpath($0, home: home, worktreesDirectory: worktreesDirectory) && isSameOrDescendant(resolved, of: $0)
            }) {
                return resolved
            }
            return nil
        }
    }

    nonisolated static func validateCloneDestination(
        _ rawPath: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        worktreesDirectory: URL? = nil
    ) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 1_024,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        let home = homeDirectory.resolvingSymlinksInPath().standardizedFileURL
        let expanded: String
        if trimmed.hasPrefix("~/") {
            expanded = home.path + "/" + trimmed.dropFirst(2)
        } else if trimmed.hasPrefix("/") {
            expanded = trimmed
        } else {
            return nil
        }
        let rawURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        let folderName = rawURL.lastPathComponent
        guard !folderName.isEmpty, !folderName.hasPrefix("."), folderName != ".", folderName != ".." else { return nil }
        let parent = rawURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let developer = home.appendingPathComponent("Developer", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        guard parent.path == developer.path else { return nil }
        let candidate = parent.appendingPathComponent(folderName, isDirectory: true).standardizedFileURL
        guard isSafeHomeSubpath(candidate, home: home, worktreesDirectory: worktreesDirectory) else { return nil }
        return candidate
    }

    nonisolated static func isSafeHomeSubpath(_ url: URL, home: URL, worktreesDirectory: URL? = nil) -> Bool {
        let homePrefix = home.path.hasSuffix("/") ? home.path : home.path + "/"
        guard url.path.hasPrefix(homePrefix) else { return false }
        let relative = url.path.dropFirst(homePrefix.count)
        let components = relative.split(separator: "/")
        guard !components.isEmpty, !components.contains(where: { $0.hasPrefix(".") }) else { return false }
        if let worktreesDirectory {
            let wt = worktreesDirectory.resolvingSymlinksInPath().standardizedFileURL.path
            if url.path == wt || url.path.hasPrefix(wt + "/") { return false }
        }
        return true
    }

    private nonisolated static func isSameOrDescendant(_ url: URL, of root: URL) -> Bool {
        if url.path == root.path { return true }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(prefix)
    }

    private nonisolated static func worktreesDirectoryURL() -> URL {
        let path = (StorageSettings.read().directory as NSString).expandingTildeInPath
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private nonisolated static func validateBaseCandidate(
        _ url: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        worktreesDirectory: URL
    ) -> URL? {
        let home = homeDirectory.resolvingSymlinksInPath().standardizedFileURL
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        return isSafeHomeSubpath(resolved, home: home, worktreesDirectory: worktreesDirectory) ? resolved : nil
    }

    nonisolated static func validatedTitle(_ rawTitle: String) -> String? {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 240,
              !trimmed.contains(where: \.isNewline),
              !trimmed.unicodeScalars.contains(where: GlobalChatController.hidesText) else {
            return nil
        }
        return trimmed
    }

    nonisolated static func isValidBranchName(_ branch: String) -> Bool {
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == branch, !trimmed.isEmpty, trimmed.utf8.count <= 200,
              !trimmed.hasPrefix("-"), !trimmed.hasPrefix("/"), !trimmed.hasSuffix("/"),
              !trimmed.hasSuffix("."), !trimmed.hasSuffix(".lock"),
              !trimmed.contains(".."), !trimmed.contains("//"), !trimmed.contains("@{"),
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
                      || "~^:?*[\\".unicodeScalars.contains($0)
              }) else {
            return false
        }
        return true
    }

    nonisolated static func closeRefusal(isPinned: Bool, workspaceCount: Int, canClose: Bool) -> WorkspaceIssue? {
        if isPinned || !canClose { return .pinned }
        if workspaceCount <= 1 { return .lastWorkspace }
        return nil
    }

    private func resolveTarget(
        _ target: WorkspaceTarget,
        scope: WorkspaceScope,
        allowedRoots: [URL],
        openRoots: [URL]
    ) -> WorkspaceOutcome<URL> {
        let wtPath = (StorageSettings.read().directory as NSString).expandingTildeInPath
        let wtURL = URL(fileURLWithPath: wtPath, isDirectory: true)
        switch target {
        case let .repository(id):
            if let configured = adapter.configuredRepositories().first(where: { $0.id == id }) {
                guard let valid = Self.validateDirectoryPath(
                    configured.checkout.path, scope: scope, allowedRoots: allowedRoots,
                    openWorkspaceRoots: openRoots, worktreesDirectory: wtURL
                ) else { return .failure(.invalid) }
                return .success(valid)
            }
            if let path = dynamicRepositoryIDs.first(where: { $0.value == id })?.key {
                guard let valid = Self.validateDirectoryPath(
                    path, scope: scope, allowedRoots: allowedRoots,
                    openWorkspaceRoots: openRoots, worktreesDirectory: wtURL
                ) else { return .failure(.invalid) }
                return .success(valid)
            }
            return .failure(.notFound)

        case let .workspaceRepo(workspaceID):
            guard let dir = adapter.workspaceDirectory(workspaceID) else { return .failure(.notFound) }
            guard let valid = Self.validateDirectoryPath(
                dir, scope: scope, allowedRoots: allowedRoots,
                openWorkspaceRoots: openRoots, worktreesDirectory: wtURL
            ) else { return .failure(.invalid) }
            return .success(valid)

        case let .path(rawPath):
            guard let valid = Self.validateDirectoryPath(
                rawPath, scope: scope, allowedRoots: allowedRoots,
                openWorkspaceRoots: openRoots, worktreesDirectory: wtURL
            ) else { return .failure(.invalid) }
            return .success(valid)
        }
    }

    private func buildInitialInput(
        mode: WorkspaceCreateMode,
        command: String?,
        provider: GlobalChatProvider?,
        prompt: String?
    ) -> WorkspaceOutcome<(input: String?, promptFile: URL?)> {
        if mode.launchesAgent {
            let chosenProvider = provider ?? .claude
            if let rawPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPrompt.isEmpty {
                guard rawPrompt.utf8.count <= MobileChatWire.maximumPromptBytes,
                      !rawPrompt.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }) else {
                    return .failure(.invalid)
                }
                guard let promptFile = try? GlobalChatController.shared.writeTaskPrompt(rawPrompt),
                      let line = GlobalChatTaskLaunch.line(provider: chosenProvider, promptFile: promptFile) else {
                    return .failure(.storage)
                }
                return .success((line, promptFile))
            }
            return .success(("\(chosenProvider.rawValue)\n", nil))
        }

        if let rawCommand = command?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCommand.isEmpty {
            guard rawCommand.utf8.count <= LiveTerminalInput.maximumTextBytes,
                  !rawCommand.contains("\0") else {
                return .failure(.invalid)
            }
            let sanitized = ProgramaConfigExecutor.sanitizeForExecution(rawCommand)
            guard !sanitized.isEmpty else { return .failure(.invalid) }
            return .success((sanitized + "\n", nil))
        }
        return .success((nil, nil))
    }

    private func recordCreatedWorkspace(specID: UUID, workspaceID: UUID) {
        createdWorkspaces.append((specID, workspaceID))
        if createdWorkspaces.count > Self.maximumRecentOperations {
            createdWorkspaces.removeFirst(createdWorkspaces.count - Self.maximumRecentOperations)
        }
    }

    private func repositoryID(forPath path: String) -> UUID {
        if let existing = dynamicRepositoryIDs[path] { return existing }
        let id = UUID()
        dynamicRepositoryIDs[path] = id
        return id
    }

    private static func mapDiffResponse(_ reply: GlobalChatResponse) -> WorkspaceResponse {
        switch reply {
        case let .diff(diff): return .diff(diff)
        case let .failure(issue):
            switch issue {
            case .disabled: return .failure(.disabled)
            case .invalid: return .failure(.invalid)
            case .busy: return .failure(.busy)
            case .stale: return .failure(.stale)
            case .storage: return .failure(.storage)
            case .unavailable, .providerUnavailable, .signInRequired: return .failure(.unavailable)
            }
        default:
            return .failure(.unavailable)
        }
    }

    // MARK: - Live AppKit / Workspace Bridges

    private static func hostDisplayName() -> String {
        let hostName = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if hostName.isEmpty {
            return String(localized: "mobileChat.macName", defaultValue: "Mac")
        }
        return String(decoding: hostName.utf8.prefix(240), as: UTF8.self)
    }

    private static func orderedVisibleWorkspaces(excludingPrivate access: GlobalWorkspaceAccess) -> [Workspace] {
        guard let delegate = AppDelegate.shared else { return [] }
        let windows = delegate.listMainWindowSummaries().sorted {
            if $0.isKeyWindow != $1.isKeyWindow { return $0.isKeyWindow }
            if $0.isVisible != $1.isVisible { return $0.isVisible }
            return $0.windowId.uuidString < $1.windowId.uuidString
        }
        var seen = Set<UUID>()
        return windows
            .compactMap { delegate.tabManagerFor(windowId: $0.windowId) }
            .flatMap(\.tabs)
            .filter { !$0.isWorktreeFolder && !access.isPrivate(workspaceID: $0.id) && seen.insert($0.id).inserted }
    }

    private static func preferredTabManager() -> TabManager? {
        guard let delegate = AppDelegate.shared else { return nil }
        return delegate.listMainWindowSummaries().sorted {
            if $0.isKeyWindow != $1.isKeyWindow { return $0.isKeyWindow }
            if $0.isVisible != $1.isVisible { return $0.isVisible }
            return $0.windowId.uuidString < $1.windowId.uuidString
        }.lazy.compactMap { delegate.tabManagerFor(windowId: $0.windowId) }.first
    }

    private static func liveWorkspace(for workspaceID: UUID) -> (Workspace, TabManager)? {
        guard let delegate = AppDelegate.shared,
              let workspace = delegate.workspaceFor(tabId: workspaceID),
              !workspace.isWorktreeFolder,
              !GlobalWorkspaceAccess.shared.isPrivate(workspaceID: workspaceID),
              let manager = delegate.tabManagerFor(tabId: workspaceID) else { return nil }
        return (workspace, manager)
    }

    private static func liveOpenWorkspacePaths() -> [URL] {
        let workspaces = orderedVisibleWorkspaces(excludingPrivate: GlobalWorkspaceAccess.shared)
        guard !workspaces.isEmpty else { return [] }
        return openWorkspacePaths(
            for: workspaces,
            repositories: MobileChatCompanionModel.shared.taskRepositories,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            worktreesDirectory: worktreesDirectoryURL()
        )
    }

    static func openWorkspacePaths(
        for workspaces: [Workspace],
        repositories: [MobileChatRepositoryConfiguration],
        homeDirectory: URL,
        worktreesDirectory: URL
    ) -> [URL] {
        // Resolve each checkout only when reached, once for this request. Keep validation live.
        var resolved = [ConfiguredRepository?](repeating: nil, count: repositories.count)
        let configured = repositories.indices.lazy.map { index -> ConfiguredRepository in
            if let repo = resolved[index] { return repo }
            let repo = ConfiguredRepository(repositories[index])
            resolved[index] = repo
            return repo
        }
        return workspaces.compactMap { workspace in
            guard let path = fastRepoRoot(for: workspace, configured: configured)
                ?? (workspace.currentDirectory.hasPrefix("/") ? workspace.currentDirectory : nil) else { return nil }
            return validateBaseCandidate(
                URL(fileURLWithPath: path, isDirectory: true),
                homeDirectory: homeDirectory, worktreesDirectory: worktreesDirectory
            )
        }
    }

    private static func liveWorkspaceDirectory(for workspaceID: UUID) -> String? {
        guard let (workspace, _) = liveWorkspace(for: workspaceID) else { return nil }
        let configured = MobileChatCompanionModel.shared.taskRepositories.lazy.map(ConfiguredRepository.init)
        if let root = fastRepoRoot(for: workspace, configured: configured) {
            return root
        }
        return workspace.currentDirectory.hasPrefix("/") ? workspace.currentDirectory : nil
    }

    private static func liveRenameWorkspace(workspaceID: UUID, title: String) -> WorkspaceIssue? {
        guard let (_, manager) = liveWorkspace(for: workspaceID) else { return .notFound }
        manager.setCustomTitle(tabId: workspaceID, title: title)
        return nil
    }

    private static func liveCloseWorkspace(workspaceID: UUID) -> WorkspaceIssue? {
        guard let (workspace, manager) = liveWorkspace(for: workspaceID) else { return .notFound }
        let nonFolderCount = manager.tabs.filter { !$0.isWorktreeFolder }.count
        if let refusal = closeRefusal(
            isPinned: workspace.isPinned,
            workspaceCount: min(manager.tabs.count, nonFolderCount),
            canClose: manager.canCloseWorkspace(workspace)
        ) {
            return refusal
        }
        manager.closeWorkspace(workspace)
        return manager.tabs.contains(where: { $0.id == workspace.id }) ? .busy : nil
    }

    private static func liveOpenWorkspace(
        path: String,
        branch: String?,
        repoRoot: String?,
        title: String?,
        layout: String?,
        initialInput: String?
    ) -> UUID? {
        guard let manager = preferredTabManager() else { return nil }
        let workspace: Workspace
        if let repoRoot {
            workspace = manager.addWorktreeWorkspace(
                path: path,
                branch: branch,
                repoRoot: repoRoot,
                layoutName: nil,
                select: false,
                eagerLoadTerminal: true,
                initialTerminalInput: initialInput
            )
        } else {
            workspace = manager.addWorkspace(
                workingDirectory: path,
                initialTerminalInput: initialInput,
                select: false,
                eagerLoadTerminal: true
            )
        }
        if let title, !title.isEmpty {
            manager.setCustomTitle(tabId: workspace.id, title: title)
        }
        if let layout, !layout.isEmpty {
            if !workspace.applyNamedLayout(name: layout, baseCwd: path, store: ProgramaLayoutStore.shared),
               let preset = ProgramaLayoutPreset.all.first(where: { $0.id == layout }) {
                workspace.applyCustomLayout(preset.layout, baseCwd: path)
            }
        }
        return workspace.id
    }

    private static func liveLayoutExists(_ name: String) -> Bool {
        ProgramaLayoutStore.shared.load(name: name) != nil
            || ProgramaLayoutPreset.all.contains(where: { $0.id == name })
    }

    private static func liveCreatePane(
        workspaceID: UUID,
        direction: PaneSplitDirection,
        initialInput: String?
    ) -> WorkspaceIssue? {
        guard let (workspace, _) = liveWorkspace(for: workspaceID) else { return .notFound }
        switch direction {
        case .tab:
            guard let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
                return .unavailable
            }
            guard workspace.newTerminalSurface(
                inPane: paneId,
                focus: false,
                workingDirectory: workspace.currentDirectory.hasPrefix("/") ? workspace.currentDirectory : nil,
                initialInput: initialInput,
                selectInPane: false
            ) != nil else { return .unavailable }
            return nil

        case .right, .down:
            guard workspace.canAddSplitPane else { return .busy }
            guard let anchorPanelId = workspace.focusedPanelId
                ?? TerminalController.shared.orderedPanels(in: workspace).first?.id else {
                return .unavailable
            }
            let orientation: SplitOrientation = direction == .right ? .horizontal : .vertical
            guard let newPanel = workspace.newTerminalSplit(
                from: anchorPanelId,
                orientation: orientation,
                insertFirst: false,
                focus: false
            ) else {
                return .unavailable
            }
            if let initialInput, !initialInput.isEmpty {
                deliverInputWhenReady(initialInput, to: newPanel)
            }
            return nil
        }
    }

    private static func deliverInputWhenReady(_ text: String, to panel: TerminalPanel) {
        if panel.surface.surface != nil {
            panel.sendInput(text)
            return
        }
        final class ObserverBox: @unchecked Sendable {
            var resolved = false
            var observer: NSObjectProtocol?
        }
        let box = ObserverBox()
        box.observer = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: panel.surface,
            queue: .main
        ) { [weak panel, box] _ in
            MainActor.assumeIsolated {
                guard !box.resolved, let panel else { return }
                box.resolved = true
                if let observer = box.observer { NotificationCenter.default.removeObserver(observer) }
                box.observer = nil
                panel.sendInput(text)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { @MainActor [box] in
            guard !box.resolved else { return }
            box.resolved = true
            if let observer = box.observer { NotificationCenter.default.removeObserver(observer) }
            box.observer = nil
        }
    }

    private static func liveClosePane(workspaceID: UUID, surfaceID: UUID) -> WorkspaceIssue? {
        guard let (workspace, _) = liveWorkspace(for: workspaceID) else { return .notFound }
        guard workspace.panels[surfaceID] != nil else { return .notFound }
        guard workspace.panels.count > 1 else { return .lastWorkspace }
        guard workspace.closePanel(surfaceID, force: true) else { return .unavailable }
        return nil
    }

    private static func liveStopPort(workspaceID: UUID, pid: Int) -> WorkspaceIssue? {
        guard liveWorkspace(for: workspaceID) != nil else { return .notFound }
        guard let hubWorkspace = PortsHubStore.shared.workspaceSnapshot().first(where: { $0.workspaceId == workspaceID }),
              hubWorkspace.rows.contains(where: { $0.pid == pid }) else {
            return .notFound
        }
        switch PortsHubStore.shared.stop(pid: pid) {
        case .signaled: return nil
        case .refused(.invalidPID): return .invalid
        case .refused(.notTracked): return .notFound
        case .refused(.processChanged), .refused(.alreadyExited): return .stale
        case .refused(.signalFailed): return .unavailable
        }
    }

    private static func fastRepoRoot(
        for workspace: Workspace,
        configured: some Sequence<ConfiguredRepository>
    ) -> String? {
        if let folderRoot = workspace.worktreeRole.folderRepoRoot, !folderRoot.isEmpty {
            return folderRoot
        }
        if let parentID = workspace.worktreeParentWorkspaceId,
           let parent = AppDelegate.shared?.workspaceFor(tabId: parentID),
           let parentRoot = parent.worktreeRole.folderRepoRoot, !parentRoot.isEmpty {
            return parentRoot
        }
        let dir = workspace.currentDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard dir.hasPrefix("/") else { return nil }
        let resolved = URL(fileURLWithPath: dir, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path
        if let match = configured.first(where: { path == $0.path || path.hasPrefix($0.prefix) }) {
            return match.configuration.checkout.path
        }
        var current = resolved
        for _ in 0..<6 {
            let gitEntry = current.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: gitEntry.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    return current.path
                }
                if let text = try? String(contentsOf: gitEntry, encoding: .utf8),
                   text.hasPrefix("gitdir:") {
                    let rawGitDir = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    let gitDirURL = rawGitDir.hasPrefix("/")
                        ? URL(fileURLWithPath: rawGitDir, isDirectory: true)
                        : current.appendingPathComponent(rawGitDir, isDirectory: true)
                    let standardized = gitDirURL.standardizedFileURL.path
                    if let range = standardized.range(of: "/.git/worktrees/") {
                        return String(standardized[..<range.lowerBound])
                    }
                }
                return current.path
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    private static func remotePullRequest(
        for workspace: Workspace,
        orderedSurfaceIDs: [UUID],
        shipCandidates: [(surfaceID: UUID, binding: GlobalWorkspaceAccess.ShipBinding, probedAt: ContinuousClock.Instant?)]
    ) -> RemotePullRequest? {
        let prs = workspace.sidebarPullRequestsInDisplayOrder()
        guard let pr = prs.first(where: { $0.status == .open && $0.checks == .pass }) ?? prs.first else {
            return nil
        }
        let status: RemotePullRequest.Status = switch pr.status {
        case .open: .open
        case .merged: .merged
        case .closed: .closed
        }
        let checks: RemotePullRequest.Checks = switch pr.checks {
        case .pass: .pass
        case .fail: .fail
        case .pending: .pending
        case nil: .unknown
        }
        let surfaceID = orderedSurfaceIDs.first { workspace.panelPullRequests[$0] == pr }
        let canShip = shipCandidates.contains {
            $0.binding.number == pr.number && $0.binding.headSHA == pr.headSHA && $0.binding.isReady
        }
        return RemotePullRequest(
            number: pr.number,
            label: bounded(pr.label, bytes: 64),
            status: status,
            checks: checks,
            headSHA: pr.headSHA,
            url: pr.url.absoluteString,
            surfaceID: surfaceID,
            canShip: canShip
        )
    }

    private nonisolated static func discoverDeveloperRepositories() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
        let developer = home.appendingPathComponent("Developer", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let wtPath = (StorageSettings.read().directory as NSString).expandingTildeInPath
        let wtURL = URL(fileURLWithPath: wtPath, isDirectory: true)
        guard isSafeHomeSubpath(developer, home: home, worktreesDirectory: wtURL) else { return [] }

        var found: [URL] = []
        var level = [developer]
        var visited = 0
        for _ in 0..<2 {
            var next: [URL] = []
            for folder in level {
                let children = (try? FileManager.default.contentsOfDirectory(
                    at: folder,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                for child in children {
                    visited += 1
                    guard visited <= maximumDiscoveryVisited else { return found }
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
                    let resolved = child.resolvingSymlinksInPath().standardizedFileURL
                    guard isSafeHomeSubpath(resolved, home: home, worktreesDirectory: wtURL) else { continue }
                    if FileManager.default.fileExists(atPath: resolved.appendingPathComponent(".git").path) {
                        found.append(resolved)
                    } else {
                        next.append(resolved)
                    }
                }
            }
            level = next
        }
        return found
    }

    private static func bounded(_ text: String, bytes: Int) -> String {
        let visible = text.unicodeScalars.filter { !GlobalChatController.hidesText($0) }
        return String(decoding: String(String.UnicodeScalarView(visible)).utf8.prefix(bytes), as: UTF8.self)
    }
}
