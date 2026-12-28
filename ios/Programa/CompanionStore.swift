import Foundation
import Observation

/// A connection failure can leave last-known workspaces visible. Explicit denial clears them immediately.
nonisolated enum WorkspaceCache: Sendable {
    case empty
    case shared(WorkspaceSnapshot)
    case unavailable(WorkspaceIssue, lastKnown: WorkspaceSnapshot?)

    init() { self = .empty }

    var snapshot: WorkspaceSnapshot? {
        switch self {
        case .empty: nil
        case let .shared(value): value
        case let .unavailable(_, lastKnown): lastKnown
        }
    }

    var issue: WorkspaceIssue? {
        guard case let .unavailable(issue, _) = self else { return nil }
        return issue
    }

    mutating func receive(_ response: WorkspaceResponse) {
        switch response {
        case let .snapshot(value), let .created(_, value):
            self = .shared(value)
        case .failure(.disabled):
            self = .unavailable(.disabled, lastKnown: nil)
        case let .failure(issue):
            self = .unavailable(issue, lastKnown: snapshot)
        case .githubPreview, .repositories, .terminal, .diff, .inputDelivered:
            break
        }
    }
}

@MainActor @Observable final class CompanionStore {
    enum Connection {
        case loading
        case unpaired(CompanionIssue?)
        case sample
        case pairing
        case forgetting
        case online(PairedMac)
        case offline(PairedMac, CompanionIssue)

        var mac: PairedMac? {
            switch self {
            case let .online(mac), let .offline(mac, _): mac
            case .loading, .unpaired, .sample, .pairing, .forgetting: nil
            }
        }
    }

    private static let globalChatKey = "companion.supportsGlobalChat"
    private static let workspacesKey = "companion.supportsWorkspaces"
    private static let terminalStreamKey = "companion.prefersTerminalStream"

    let notifications = NotificationBridge()
    private(set) var connection: Connection = .loading
    var accessDenied: Bool {
        if case .offline(_, .refused(.unauthorized)) = connection { return true }
        return false
    }

    private(set) var supportsWorkspaces = UserDefaults.standard.bool(forKey: CompanionStore.workspacesKey) {
        didSet { UserDefaults.standard.set(supportsWorkspaces, forKey: Self.workspacesKey) }
    }
    private(set) var supportsGlobalChat = UserDefaults.standard.bool(forKey: CompanionStore.globalChatKey) {
        didSet { UserDefaults.standard.set(supportsGlobalChat, forKey: Self.globalChatKey) }
    }
    /// The "Live stream (beta)" setting. Counts only while the Mac offers the stream.
    var prefersTerminalStream = UserDefaults.standard.bool(forKey: CompanionStore.terminalStreamKey) {
        didSet { UserDefaults.standard.set(prefersTerminalStream, forKey: Self.terminalStreamKey) }
    }
    private(set) var supportsPush = false
    private(set) var macAwakeStatus: MacAwakeStatus?
    private(set) var streaming = false
    private(set) var globalPush: GlobalChatPushed?

    private var workspaceCache = WorkspaceCache()
    private var globalCache = GlobalChatCache()
    private var legacyRepositories: [MobileChatRepository] = []
    private var listSupportsLiveTerminal = false
    private var listSupportsTerminalStream = false

    private var workspaceGeneration = 0
    private var workspaceRequestOrder = 0
    private var acceptedWorkspaceSnapshotOrder = 0
    private var workspaceSequence: Int64 = -1

    private var globalGeneration = 0
    private var globalRequestOrder = 0
    private var acceptedGlobalSnapshotOrder = 0
    private var globalSequence: Int64 = -1

    private var pushCursor: (epoch: UUID, sequence: Int64)?
    private var registeredToken: String?
    private let client = CompanionClient()
    private(set) var pairingGeneration = UUID()
    private var listGeneration = 0
    private var subscriptionID: UUID?

    var workspaceSnapshot: WorkspaceSnapshot? { workspaceCache.snapshot }
    var workspaceIssue: WorkspaceIssue? { workspaceCache.issue }
    var globalSnapshot: GlobalChatSnapshot? { globalCache.snapshot }
    var globalIssue: GlobalChatIssue? { globalCache.issue }

    var hostName: String {
        if let name = workspaceSnapshot?.hostName, !name.isEmpty { return name }
        return connection.mac?.name ?? ""
    }

    var hostPlatform: RemoteHostPlatform {
        workspaceSnapshot?.hostPlatform ?? .macos
    }

    // MARK: - Derived Capabilities

    var canViewWorkspaces: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canView
        }
        if workspaceIssue == .disabled { return false }
        return supportsGlobalChat && globalIssue != .disabled
    }

    var canControlWorkspaces: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canControl
        }
        return globalSnapshot?.allowsTerminalControl == true
    }

    var canCreateWorkspaces: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canCreate
        }
        return false
    }

    var canCloneGitHub: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canCloneGitHub
        }
        return false
    }

    var canUseGlobalChat: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canUseGlobalChat
        }
        return supportsGlobalChat && globalIssue != .disabled
    }

    var canDiff: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canDiff
        }
        return globalSnapshot?.supportsDiff == true
    }

    var canDiffActions: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canDiffActions
        }
        return globalSnapshot?.supportsDiffActions == true
    }

    var canManagePanes: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canManagePanes
        }
        return false
    }

    var canManagePorts: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.canManagePorts
        }
        return false
    }

    var supportsLiveTerminal: Bool {
        if let caps = workspaceSnapshot?.capabilities {
            return caps.supportsLiveTerminal
        }
        if let globalSnapshot {
            return globalSnapshot.supportsLiveTerminal ?? listSupportsLiveTerminal
        }
        return listSupportsLiveTerminal
    }

    var supportsTerminalStream: Bool {
        guard supportsLiveTerminal else { return false }
        if let caps = workspaceSnapshot?.capabilities {
            return caps.supportsTerminalStream == true
        }
        return listSupportsTerminalStream
    }

    /// Whether live terminals come as a stream of output. Otherwise the Mac sends whole screens.
    var usesTerminalStream: Bool { prefersTerminalStream && supportsTerminalStream }

    // MARK: - Unified Workspace Accessors (with Legacy Host Fallback)

    var workspaces: [RemoteWorkspace] {
        if let snapshot = workspaceSnapshot {
            return snapshot.workspaces
        }
        if !supportsWorkspaces, let global = globalSnapshot {
            return global.workspaces.map { workspace in
                RemoteWorkspace(
                    id: workspace.id,
                    referenceID: nil,
                    title: workspace.title,
                    directory: nil,
                    repoRoot: nil,
                    gitBranch: nil,
                    isWorktree: false,
                    isPinned: false,
                    unreadCount: 0,
                    pullRequest: workspace.readyPullRequest.map { pr in
                        RemotePullRequest(
                            number: pr.number,
                            label: pr.label,
                            status: .open,
                            checks: .pass,
                            headSHA: nil,
                            url: nil,
                            surfaceID: pr.surfaceID,
                            canShip: false
                        )
                    },
                    ports: [],
                    surfaces: workspace.surfaces.map { surface in
                        RemoteSurface(
                            id: surface.id,
                            paneID: nil,
                            title: surface.title,
                            provider: surface.provider,
                            activity: surface.activity,
                            prompt: surface.prompt,
                            seatName: surface.seatName,
                            seatRole: surface.seatRole,
                            isFocused: false
                        )
                    }
                )
            }
        }
        return []
    }

    var attention: [WorkspaceAttentionItem] {
        if let snapshot = workspaceSnapshot {
            return snapshot.attention
        }
        if !supportsWorkspaces, let global = globalSnapshot {
            return global.workspaces.flatMap { workspace in
                workspace.surfaces.compactMap { surface -> WorkspaceAttentionItem? in
                    guard let prompt = surface.prompt else { return nil }
                    return WorkspaceAttentionItem(
                        id: prompt.id,
                        kind: .prompt,
                        workspaceID: workspace.id,
                        surfaceID: surface.id,
                        workspaceTitle: workspace.title,
                        surfaceTitle: surface.title,
                        date: prompt.date ?? .now,
                        prompt: prompt
                    )
                }
            }
        }
        return []
    }

    var attentionCount: Int { attention.count }

    var repositories: [RemoteRepository] {
        if let snapshot = workspaceSnapshot {
            return snapshot.repositories
        }
        return legacyRepositories.map { repo in
            RemoteRepository(id: repo.id, name: repo.name, displayPath: repo.name, source: .configured)
        }
    }

    var layouts: [String] {
        workspaceSnapshot?.layouts ?? []
    }

    func workspace(id: UUID) -> RemoteWorkspace? {
        workspaces.first { $0.id == id }
    }

    func workspace(matchingLinkID id: UUID) -> RemoteWorkspace? {
        workspaces.first { $0.id == id || $0.referenceID == id }
    }

    func artifacts(for workspaceID: UUID) -> [GlobalChatArtifactSummary] {
        let all = workspaceSnapshot?.artifacts ?? globalSnapshot?.artifacts ?? []
        return all.filter { $0.workspaceID == workspaceID }
    }

    // MARK: - Lifecycle & Pairing

    func launch() async {
        guard case .loading = connection else { return }
        let restored: Connection
        do {
            let saved = try await client.savedMac()
            restored = saved.map(Connection.online) ?? .unpaired(nil)
        } catch {
            restored = .unpaired(CompanionIssue(error))
        }
        // A notification or a link can start restoration alongside the first scene.
        guard case .loading = connection else { return }
        connection = restored
    }

    func startSample() {
        guard case .unpaired = connection else { return }
        pairingGeneration = UUID()
        notifications.clearRoute()
        connection = .sample
    }

    func exitSample() {
        guard case .sample = connection else { return }
        connection = .unpaired(nil)
    }

    func pair(_ code: String, deviceName: String) async -> Bool {
        guard case .unpaired = connection else { return false }
        connection = .pairing
        do {
            let mac = try await client.pair(with: code, deviceName: deviceName)
            pairingGeneration = UUID()
            connection = .online(mac)
            await refreshAll()
            return true
        } catch {
            connection = .unpaired(CompanionIssue(error))
            return false
        }
    }

    func forgetMac() async {
        guard let mac = connection.mac else { return }
        pairingGeneration = UUID()
        connection = .forgetting
        notifications.clearRoute()
        _ = try? await client.request(.registerPush(token: "", sandbox: NotificationBridge.usesSandbox), on: mac)
        do {
            try await client.forget()
            clearSharedContent()
            supportsWorkspaces = false
            supportsGlobalChat = false
            prefersTerminalStream = false
            connection = .unpaired(nil)
        } catch {
            connection = .offline(mac, CompanionIssue(error))
        }
    }

    /// Hosts without notification support can drop the connection. Only explicit denial affects shared content.
    func registerPushToken(_ token: String) async {
        guard let mac = connection.mac, registeredToken != token else { return }
        let generation = pairingGeneration
        do {
            let response = try await client.request(
                .registerPush(token: token, sandbox: NotificationBridge.usesSandbox), on: mac
            )
            guard pairingGeneration == generation, case .pushRegistered = response else { return }
            registeredToken = token
        } catch CompanionIssue.refused(.unauthorized) {
            if pairingGeneration == generation { denyAccess(on: mac) }
        } catch {}
    }

    func suspend() async {
        registeredToken = nil
        listGeneration += 1
        await client.disconnect()
    }

    // MARK: - Polling & Push Streaming

    func refreshAll() async {
        await refresh()
        guard !accessDenied else { return }
        if supportsWorkspaces {
            await refreshWorkspaces()
        }
        if canUseGlobalChat || (!supportsWorkspaces && supportsGlobalChat) {
            await refreshGlobalSnapshot()
        }
    }

    func refresh() async {
        listGeneration += 1
        let generation = listGeneration
        do {
            let response = try await request(.list)
            guard generation == listGeneration else { return }
            guard case let .snapshot(snapshot) = response else { throw CompanionIssue.unexpectedReply }
            applyListSnapshot(snapshot)
        } catch {
            guard generation == listGeneration, !(error is CancellationError),
                  let mac = connection.mac else { return }
            connection = .offline(mac, CompanionIssue(error))
        }
    }

    private func applyListSnapshot(_ snapshot: MobileChatSnapshot) {
        legacyRepositories = snapshot.repositories
        macAwakeStatus = snapshot.macAwakeStatus
        supportsGlobalChat = snapshot.supportsGlobalChat == true
        supportsPush = snapshot.supportsPush == true
        listSupportsLiveTerminal = snapshot.supportsLiveTerminal == true
        listSupportsTerminalStream = snapshot.supportsTerminalStream == true
        if let supportsWS = snapshot.supportsWorkspaces {
            supportsWorkspaces = supportsWS
        } else {
            supportsWorkspaces = false
        }
        if !supportsGlobalChat {
            receiveGlobal(.failure(.disabled))
        }
    }

    /// Periodic fallback polling while foregrounded. Runs fast only while offline or when push streaming is down.
    func pollWhileActive() async {
        await launch()
        guard connection.mac != nil else { return }
        await refreshAll()
        while !Task.isCancelled, connection.mac != nil {
            let delay: Duration = if accessDenied {
                .seconds(30)
            } else if case .offline = connection {
                .seconds(8)
            } else if streaming {
                .seconds(30)
            } else {
                .seconds(4)
            }
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, connection.mac != nil else { return }
            if supportsWorkspaces {
                if !streaming, macAwakeStatus != nil { await refresh() }
                await refreshWorkspaces()
            } else {
                await refresh()
                if supportsGlobalChat {
                    await refreshGlobalSnapshot()
                }
            }
        }
    }

    /// Holds the push stream open while the app is active and the host supports it, reconnecting with backoff.
    func streamPushes() async {
        var pause = Duration.seconds(1)
        let subscription = UUID()
        subscriptionID = subscription
        defer {
            if subscriptionID == subscription {
                subscriptionID = nil
                streaming = false
            }
        }
        let generation = pairingGeneration
        while !Task.isCancelled, subscriptionID == subscription, generation == pairingGeneration,
              supportsPush, let mac = connection.mac {
            do {
                for try await push in client.pushes(resuming: pushCursor, on: mac) {
                    guard !Task.isCancelled, subscriptionID == subscription, generation == pairingGeneration else { return }
                    streaming = true
                    pause = .seconds(1)
                    receivePush(push)
                }
            } catch CompanionIssue.refused(.unauthorized) {
                accessRemoved(since: generation)
                return
            } catch {}
            guard subscriptionID == subscription else { return }
            streaming = false
            do { try await Task.sleep(for: pause) } catch { return }
            pause = min(pause * 2, .seconds(30))
        }
    }

    private func receivePush(_ push: MobileChatPush) {
        let known = pushCursor?.epoch == push.epoch ? pushCursor?.sequence ?? 0 : 0
        if pushCursor?.epoch != push.epoch {
            globalSequence = -1
            workspaceSequence = -1
        }
        pushCursor = (push.epoch, max(known, push.sequence))
        switch (push.topic, push.response) {
        case let (.workspaces?, .workspace(response)?):
            guard push.sequence >= workspaceSequence else { return }
            workspaceSequence = push.sequence
            supportsWorkspaces = true
            receiveWorkspace(response, pushed: true)
            if case let .offline(mac, _) = connection { connection = .online(mac) }
        case let (.list?, .snapshot(snapshot)?):
            listGeneration += 1
            applyListSnapshot(snapshot)
            if case let .offline(mac, _) = connection { connection = .online(mac) }
        case let (.global?, .global(response)?):
            guard push.sequence >= globalSequence else { return }
            globalSequence = push.sequence
            receiveGlobal(response, pushed: true)
            if case let .offline(mac, _) = connection { connection = .online(mac) }
        case (_, .failure(.unauthorized)?):
            if let mac = connection.mac { denyAccess(on: mac) }
        default:
            break
        }
    }

    // MARK: - Workspaces API

    private func receiveWorkspace(_ response: WorkspaceResponse, pushed: Bool = false) {
        workspaceCache.receive(response)
        switch response {
        case let .snapshot(snapshot), let .created(_, snapshot):
            supportsWorkspaces = true
            if snapshot.capabilities.supportsPush { supportsPush = true }
            if !snapshot.capabilities.canUseGlobalChat && globalIssue != .disabled {
                receiveGlobal(.failure(.disabled))
            }
        case .failure(.disabled):
            workspaceGeneration += 1
        default:
            break
        }
        if pushed {
            workspaceGeneration += 1
        }
    }

    func refreshWorkspaces() async {
        guard supportsWorkspaces else { return }
        _ = await workspace(.snapshot)
    }

    func workspace(_ command: WorkspaceRequest) async -> WorkspaceResponse {
        let isSnapshotRequest: Bool = if case .snapshot = command { true } else { false }
        guard supportsWorkspaces else {
            return .failure(.unavailable)
        }
        let generation = workspaceGeneration
        workspaceRequestOrder += 1
        let order = workspaceRequestOrder
        func superseded() -> Bool { generation != workspaceGeneration || order < acceptedWorkspaceSnapshotOrder }
        do {
            guard case let .workspace(response) = try await request(.workspace(command)) else {
                throw CompanionIssue.unexpectedReply
            }
            if superseded() {
                guard let workspaceSnapshot else { return .failure(workspaceIssue ?? .stale) }
                if isSnapshotRequest { return .snapshot(workspaceSnapshot) }
                switch response {
                case .snapshot: return .snapshot(workspaceSnapshot)
                case let .created(workspaceID, _): return .created(workspaceID: workspaceID, snapshot: workspaceSnapshot)
                case .failure(.disabled): return .failure(.stale)
                default: return response
                }
            }
            switch response {
            case .snapshot, .created:
                acceptedWorkspaceSnapshotOrder = order
                receiveWorkspace(response)
            case .failure(.disabled):
                receiveWorkspace(response)
            case .failure where isSnapshotRequest:
                receiveWorkspace(response)
            default:
                break
            }
            return response
        } catch CompanionIssue.refused(.unauthorized) {
            return .failure(.disabled)
        } catch {
            if isSnapshotRequest, !superseded() {
                receiveWorkspace(.failure(.unavailable))
            }
            return .failure(.unavailable)
        }
    }

    func createWorkspace(_ spec: WorkspaceCreateSpec) async -> WorkspaceResponse {
        await workspace(.create(spec))
    }

    func inspectGitHubRepo(slug: String) async -> WorkspaceResponse {
        await workspace(.inspectGitHubRepo(slug: slug))
    }

    func cloneAndCreate(_ spec: WorkspaceCloneSpec) async -> WorkspaceResponse {
        await workspace(.cloneAndCreate(spec))
    }

    func renameWorkspace(id: UUID, title: String) async -> WorkspaceResponse {
        await workspace(.rename(workspaceID: id, title: title))
    }

    func closeWorkspace(id: UUID) async -> WorkspaceResponse {
        await workspace(.close(workspaceID: id))
    }

    func createPane(_ spec: WorkspacePaneCreateSpec) async -> WorkspaceResponse {
        await workspace(.createPane(spec))
    }

    func closePane(workspaceID: UUID, surfaceID: UUID) async -> WorkspaceResponse {
        await workspace(.closePane(workspaceID: workspaceID, surfaceID: surfaceID))
    }

    func sendWorkspaceInput(
        workspaceID: UUID,
        surfaceID: UUID,
        input: LiveTerminalInput,
        id: UUID = UUID(),
        promptID: UUID? = nil
    ) async -> WorkspaceResponse {
        if supportsWorkspaces {
            return await workspace(.input(
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                input: input,
                id: id,
                promptID: promptID
            ))
        }
        let response = await global(.terminalInput(
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            input: input,
            id: id
        ))
        switch response {
        case .liveTerminal, .snapshot: return .inputDelivered
        case let .failure(issue): return .failure(issue.asWorkspaceIssue)
        default: return .failure(.unavailable)
        }
    }

    func terminalSnapshot(workspaceID: UUID, surfaceID: UUID, promptID: UUID? = nil) async -> WorkspaceResponse {
        if supportsWorkspaces {
            return await workspace(.terminal(workspaceID: workspaceID, surfaceID: surfaceID, promptID: promptID))
        }
        let response = await global(.terminal(workspaceID: workspaceID, surfaceID: surfaceID, promptID: promptID))
        switch response {
        case let .terminal(terminal): return .terminal(terminal)
        case let .failure(issue): return .failure(issue.asWorkspaceIssue)
        default: return .failure(.unavailable)
        }
    }

    func answerPrompt(promptID: UUID, allow: Bool) async -> WorkspaceResponse {
        if supportsWorkspaces {
            return await workspace(.answerPrompt(promptID: promptID, allow: allow))
        }
        let response = await global(.answer(promptID: promptID, allow: allow))
        switch response {
        case .snapshot: return .inputDelivered
        case let .failure(issue): return .failure(issue.asWorkspaceIssue)
        default: return .failure(.unavailable)
        }
    }

    func pickPrompt(promptID: UUID, number: Int) async -> WorkspaceResponse {
        if supportsWorkspaces {
            return await workspace(.pickPrompt(promptID: promptID, number: number))
        }
        let response = await global(.pick(promptID: promptID, number: number))
        switch response {
        case .snapshot: return .inputDelivered
        case let .failure(issue): return .failure(issue.asWorkspaceIssue)
        default: return .failure(.unavailable)
        }
    }

    func chooseAsk(cardID: UUID, option: Int) async -> WorkspaceResponse {
        if supportsWorkspaces {
            return await workspace(.chooseAsk(cardID: cardID, option: option))
        }
        let response = await global(.choose(cardID: cardID, option: option))
        switch response {
        case .snapshot: return .inputDelivered
        case let .failure(issue): return .failure(issue.asWorkspaceIssue)
        default: return .failure(.unavailable)
        }
    }

    func shipPR(workspaceID: UUID, headSHA: String) async -> WorkspaceResponse {
        await workspace(.shipPR(workspaceID: workspaceID, headSHA: headSHA))
    }

    func scheduleUsageLimitResume(actionID: UUID) async -> WorkspaceResponse {
        if supportsWorkspaces {
            return await workspace(.scheduleUsageLimitResume(actionID: actionID))
        }
        let response = await global(.deliver(actionID: actionID))
        switch response {
        case .snapshot: return .inputDelivered
        case let .failure(issue): return .failure(issue.asWorkspaceIssue)
        default: return .failure(.unavailable)
        }
    }

    func dismissAttention(id: UUID) async -> WorkspaceResponse {
        if supportsWorkspaces {
            return await workspace(.dismissAttention(id: id))
        }
        let response = await global(.dismiss(actionID: id))
        switch response {
        case .snapshot: return .inputDelivered
        case let .failure(issue): return .failure(issue.asWorkspaceIssue)
        default: return .failure(.unavailable)
        }
    }

    func stopPort(workspaceID: UUID, pid: Int) async -> WorkspaceResponse {
        await workspace(.stopPort(workspaceID: workspaceID, pid: pid))
    }

    func searchRepositories(query: String) async -> WorkspaceResponse {
        await workspace(.searchRepositories(query: query))
    }

    /// Bridges `GlobalChatDiffView` requests over `WorkspaceRequest` on modern hosts,
    /// falling back to `GlobalChatRequest` on older hosts without touching `GlobalChatDiff.swift`.
    func diffAdapter(_ command: GlobalChatRequest) async -> GlobalChatResponse {
        guard supportsWorkspaces else {
            return await global(command)
        }
        let mapped: WorkspaceRequest? = switch command {
        case let .diff(workspaceID, surfaceID):
            .diff(workspaceID: workspaceID, surfaceID: surfaceID)
        case let .reviewComment(workspaceID, surfaceID, filePath, startLine, endLine, text, worktree):
            .reviewComment(
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                filePath: filePath,
                startLine: startLine,
                endLine: endLine,
                text: text,
                worktree: worktree
            )
        case let .reviewRemoveComment(workspaceID, surfaceID, commentID, worktree):
            .reviewRemoveComment(workspaceID: workspaceID, surfaceID: surfaceID, commentID: commentID, worktree: worktree)
        case let .reviewSend(workspaceID, surfaceID, worktree):
            .reviewSend(workspaceID: workspaceID, surfaceID: surfaceID, worktree: worktree)
        case let .askToFix(workspaceID, surfaceID, filePath, worktree):
            .askToFix(workspaceID: workspaceID, surfaceID: surfaceID, filePath: filePath, worktree: worktree)
        case let .revertFile(workspaceID, surfaceID, filePath, revision, worktree):
            .revertFile(
                workspaceID: workspaceID, surfaceID: surfaceID, filePath: filePath, revision: revision, worktree: worktree
            )
        default:
            nil
        }
        guard let mapped else {
            return await global(command)
        }
        let response = await workspace(mapped)
        switch response {
        case let .diff(diff):
            return .diff(diff)
        case let .failure(issue):
            return .failure(issue.asGlobalChatIssue)
        default:
            return .failure(.unavailable)
        }
    }

    // MARK: - Global Chat (Ultron) API

    private func receiveGlobal(_ response: GlobalChatResponse, pushed: Bool = false) {
        globalCache.receive(response)
        if case let .snapshot(snapshot) = response, snapshot.supportsPush == true {
            supportsPush = true
        }
        if pushed || globalIssue == .disabled {
            globalGeneration += 1
            globalPush = GlobalChatPushed(response: response)
        }
    }

    func refreshGlobalSnapshot() async {
        guard canUseGlobalChat || (!supportsWorkspaces && supportsGlobalChat) else { return }
        _ = await global(.snapshot)
    }

    func global(_ command: GlobalChatRequest) async -> GlobalChatResponse {
        let isSnapshotRequest: Bool = if case .snapshot = command { true } else { false }
        guard supportsGlobalChat || workspaceSnapshot?.capabilities.canUseGlobalChat == true else {
            if isSnapshotRequest { receiveGlobal(.failure(.disabled)) }
            return .failure(.disabled)
        }
        let generation = globalGeneration
        globalRequestOrder += 1
        let order = globalRequestOrder
        func superseded() -> Bool { generation != globalGeneration || order < acceptedGlobalSnapshotOrder }
        do {
            guard case let .global(response) = try await request(.global(command)) else {
                throw CompanionIssue.unexpectedReply
            }
            if superseded() {
                guard let globalSnapshot else { return .failure(globalIssue ?? .stale) }
                if isSnapshotRequest { return .snapshot(globalSnapshot) }
                switch response {
                case .snapshot: return .snapshot(globalSnapshot)
                case .failure(.disabled): return .failure(.stale)
                default: return response
                }
            }
            switch response {
            case .snapshot:
                acceptedGlobalSnapshotOrder = order
                receiveGlobal(response)
            case .failure(.disabled):
                receiveGlobal(response)
            case .failure where isSnapshotRequest:
                receiveGlobal(response)
            default:
                break
            }
            return response
        } catch CompanionIssue.refused(.unauthorized) {
            return .failure(.disabled)
        } catch {
            if isSnapshotRequest, !superseded() { receiveGlobal(.failure(.unavailable)) }
            return .failure(.unavailable)
        }
    }

    // MARK: - Live Terminal

    /// A live, typeable view of one terminal, or nil when no computer is paired or live terminals aren't supported.
    /// Typed input routes through `WorkspaceRequest.input` when `supportsWorkspaces` is true, falling back to
    /// `GlobalChatRequest.terminalInput` for older hosts.
    func liveTerminal(workspaceID: UUID, surfaceID: UUID?) -> LiveTerminalSession? {
        guard supportsLiveTerminal, let mac = connection.mac else { return nil }
        let queue = LiveTerminalInputQueue { [weak self] surface, input in
            guard let self else { return false }
            if await MainActor.run(body: { self.supportsWorkspaces }) {
                let response = await self.sendWorkspaceInput(
                    workspaceID: workspaceID,
                    surfaceID: surface,
                    input: input
                )
                switch response {
                case .inputDelivered, .snapshot: return true
                default: return false
                }
            }
            let request = GlobalChatRequest.terminalInput(
                workspaceID: workspaceID,
                surfaceID: surface,
                input: input,
                id: UUID()
            )
            if case .liveTerminal = await self.global(request) {
                return true
            }
            return false
        }
        let generation = pairingGeneration
        let onAccessRemoved: @Sendable () async -> Void = { [weak self] in await self?.accessRemoved(since: generation) }
        // A stream needs to know its terminal. Whole screens can find the focused one, and then name it.
        let updates = if usesTerminalStream, let surfaceID {
            client.terminalStream(
                workspaceID: workspaceID, surfaceID: surfaceID,
                title: workspace(id: workspaceID)?.surfaces.first { $0.id == surfaceID }?.title ?? "", on: mac,
                onRefused: { [weak self] in await self?.refreshAll() }, onAccessRemoved: onAccessRemoved
            )
        } else {
            client.liveTerminal(
                workspaceID: workspaceID, surfaceID: surfaceID, on: mac, onAccessRemoved: onAccessRemoved
            )
        }
        return LiveTerminalSession(
            updates: updates,
            send: { surface, input in await queue.send(surface, input) }
        )
    }

    // MARK: - Transport & Revocation

    private func clearSharedContent() {
        subscriptionID = nil
        listGeneration += 1
        workspaceGeneration += 1
        globalGeneration += 1
        legacyRepositories = []
        macAwakeStatus = nil
        supportsPush = false
        listSupportsLiveTerminal = false
        listSupportsTerminalStream = false
        workspaceCache = WorkspaceCache()
        globalCache = GlobalChatCache()
        globalPush = nil
        workspaceSequence = -1
        globalSequence = -1
        pushCursor = nil
        registeredToken = nil
        streaming = false
    }

    /// A stream the pairing of `generation` opened ended because the Mac removed this phone.
    private func accessRemoved(since generation: UUID) {
        guard generation == pairingGeneration, let mac = connection.mac else { return }
        denyAccess(on: mac)
    }

    /// Runs once per removal: nothing is shared again until the phone pairs again.
    private func denyAccess(on mac: PairedMac) {
        guard !accessDenied else { return }
        pairingGeneration = UUID()
        clearSharedContent()
        notifications.clearDelivered()
        receiveWorkspace(.failure(.disabled))
        receiveGlobal(.failure(.disabled))
        connection = .offline(mac, .refused(.unauthorized))
    }

    private func request(_ request: MobileChatRequest) async throws -> MobileChatResponse {
        guard let mac = connection.mac else { throw CompanionIssue.refused(.unauthorized) }
        let generation = pairingGeneration
        do {
            let response = try await client.request(request, on: mac)
            try Task.checkCancellation()
            guard pairingGeneration == generation else { throw CancellationError() }
            connection = .online(mac)
            return response
        } catch {
            if Task.isCancelled || pairingGeneration != generation { throw CancellationError() }
            let issue = CompanionIssue(error)
            switch issue {
            case .refused(.unauthorized):
                denyAccess(on: mac)
            case .unreachable, .unexpectedReply:
                listGeneration += 1
                connection = .offline(mac, issue)
            case .refused, .malformedCode, .pairingRefused, .credential:
                break
            }
            throw issue
        }
    }
}

extension WorkspaceIssue {
    var label: String {
        switch self {
        case .disabled:
            String(
                localized: "workspaces.issue.disabled",
                defaultValue: "On your computer, open Programa Settings → Integrations → Mobile Access and turn on View Workspaces."
            )
        case .readOnly:
            String(
                localized: "workspaces.issue.readOnly",
                defaultValue: "Workspaces are currently read-only. Turn on Control Workspaces in Programa Settings → Integrations → Mobile Access on your computer."
            )
        case .invalid:
            String(localized: "workspaces.issue.invalid", defaultValue: "Programa couldn’t use that request.")
        case .notFound:
            String(localized: "workspaces.issue.notFound", defaultValue: "That workspace or pane is no longer open on your computer.")
        case .pinned:
            String(localized: "workspaces.issue.pinned", defaultValue: "Pinned workspaces can’t be closed from your phone. Unpin it on your computer first.")
        case .lastWorkspace:
            String(localized: "workspaces.issue.lastWorkspace", defaultValue: "The last open workspace can’t be closed.")
        case .busy:
            String(localized: "workspaces.issue.busy", defaultValue: "Your computer is busy right now. Try again in a moment.")
        case .stale:
            String(localized: "workspaces.issue.stale", defaultValue: "This changed on your computer. Review the current state and try again.")
        case .authPrompt:
            String(localized: "workspaces.issue.authPrompt", defaultValue: "A sign-in prompt is open in this terminal. Complete it on your computer.")
        case .destinationTaken:
            String(localized: "workspaces.issue.destinationTaken", defaultValue: "That destination folder already exists on your computer.")
        case .ghUnavailable:
            String(localized: "workspaces.issue.ghUnavailable", defaultValue: "GitHub CLI (gh) isn’t installed or signed in on your computer.")
        case .cloneFailed:
            String(localized: "workspaces.issue.cloneFailed", defaultValue: "Programa couldn’t clone that repository on your computer.")
        case .unavailable:
            String(localized: "workspaces.issue.unavailable", defaultValue: "Workspaces are currently unavailable. Check that Programa is running on your computer.")
        case .storage:
            String(localized: "workspaces.issue.storage", defaultValue: "Programa couldn’t save that change on your computer.")
        }
    }

    var asGlobalChatIssue: GlobalChatIssue {
        switch self {
        case .disabled, .readOnly: .disabled
        case .invalid, .notFound, .pinned, .lastWorkspace, .destinationTaken, .ghUnavailable, .cloneFailed: .invalid
        case .busy: .busy
        case .stale, .authPrompt: .stale
        case .unavailable: .unavailable
        case .storage: .storage
        }
    }
}

private extension GlobalChatIssue {
    var asWorkspaceIssue: WorkspaceIssue {
        switch self {
        case .disabled: .disabled
        case .invalid: .invalid
        case .busy: .busy
        case .stale: .stale
        case .unavailable, .providerUnavailable, .signInRequired: .unavailable
        case .storage: .storage
        }
    }
}
