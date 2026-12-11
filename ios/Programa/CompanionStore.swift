import Foundation
import Observation

@MainActor @Observable final class CompanionStore {
    enum Connection {
        case loading
        case unpaired(CompanionIssue?)
        case pairing
        case forgetting
        case online(PairedMac)
        case offline(PairedMac, CompanionIssue)

        var mac: PairedMac? {
            switch self {
            case let .online(mac), let .offline(mac, _): mac
            case .loading, .unpaired, .pairing, .forgetting: nil
            }
        }
    }

    enum WorkspaceSnapshot {
        case unavailable
        case current(MobileChatOpenWorkspaces)
        case lastKnown(MobileChatOpenWorkspaces)

        var details: MobileChatOpenWorkspaces? {
            switch self {
            case .unavailable: nil
            case let .current(workspaces), let .lastKnown(workspaces): workspaces
            }
        }
    }

    private(set) var connection: Connection = .loading
    private(set) var repositories: [MobileChatRepository] = []
    private(set) var jobs: [MobileChatJob] = []
    private(set) var workspaceSnapshot: WorkspaceSnapshot = .unavailable
    private(set) var supportsWorkspaceTasks = false
    private(set) var supportsClosingWorkspaces = false
    /// Remembered from the last snapshot, so a launch opens on the chat instead of the task inbox
    /// while the Mac answers.
    private(set) var supportsGlobalChat = UserDefaults.standard.bool(forKey: CompanionStore.globalChatKey) {
        didSet { UserDefaults.standard.set(supportsGlobalChat, forKey: Self.globalChatKey) }
    }
    private static let globalChatKey = "companion.supportsGlobalChat"
    /// Whether the Mac answers `.subscribe`, from the last snapshot.
    private(set) var supportsPush = false
    /// Whether the Mac answers `.liveTerminal`, from the last snapshot.
    private(set) var supportsLiveTerminal = false
    /// Whether the Mac accepts `.launchTask(...)` directly from Mission Control.
    private(set) var supportsDirectTaskLaunch = false
    /// Whether the paired iPhone is currently allowed to type into terminals on the Mac.
    private(set) var allowsTerminalControl: Bool? = nil
    /// Latest global snapshot (workspaces, surfaces, prompts, cards) for Mission Control.
    private(set) var globalSnapshot: GlobalChatSnapshot?
    /// Latest failure from fetching the global snapshot; cleared on a successful snapshot or when forgetting the Mac.
    private(set) var globalIssue: GlobalChatIssue?
    /// Whether the push stream is up. While it is, polling is only a fallback.
    private(set) var streaming = false
    /// The newest `.global` frame the stream delivered, for the chat to apply like a poll's answer.
    private(set) var globalPush: GlobalChatPushed?
    private var pushCursor: (epoch: UUID, sequence: Int64)?
    /// The device token the Mac accepted during this foreground, so it is sent again at the next one.
    private var registeredToken: String?
    private var globalSequence: Int64 = -1
    private var acknowledged: [UUID: MobileChatMessage] = [:]
    private let client = CompanionClient()
    private var pairingGeneration = UUID()
    private var jobsGeneration = 0
    private var snapshotGeneration = 0

    var canStartTask: Bool { supportsWorkspaceTasks || !repositories.isEmpty }

    var openWorkspaces: MobileChatOpenWorkspaces? {
        guard case let .current(workspaces) = workspaceSnapshot else { return nil }
        return workspaces
    }

    func launch() async {
        guard case .loading = connection else { return }
        do {
            if let mac = try await client.savedMac() {
                connection = .online(mac)
            } else {
                connection = .unpaired(nil)
            }
        } catch {
            connection = .unpaired(CompanionIssue(error))
        }
    }

    func pair(_ code: String, deviceName: String) async -> Bool {
        guard case .unpaired = connection else { return false }
        connection = .pairing
        do {
            let mac = try await client.pair(with: code, deviceName: deviceName)
            pairingGeneration = UUID()
            connection = .online(mac)
            await refresh()
            return true
        } catch {
            connection = .unpaired(CompanionIssue(error))
            return false
        }
    }

    func forgetMac() async {
        guard let mac = connection.mac else { return }
        _ = try? await client.request(.registerPush(token: "", sandbox: NotificationBridge.usesSandbox), on: mac)
        pairingGeneration = UUID()
        connection = .forgetting
        workspaceSnapshot = .unavailable
        do {
            try await client.forget()
            repositories = []
            supportsWorkspaceTasks = false
            supportsClosingWorkspaces = false
            supportsGlobalChat = false
            supportsPush = false
            supportsLiveTerminal = false
            supportsDirectTaskLaunch = false
            allowsTerminalControl = nil
            globalSnapshot = nil
            globalIssue = nil
            pushCursor = nil
            registeredToken = nil
            globalPush = nil
            jobs = []
            acknowledged = [:]
            connection = .unpaired(nil)
        } catch {
            connection = .offline(mac, CompanionIssue(error))
        }
    }

    /// Tells the paired Mac this phone's APNs token. A Mac that predates notifications drops the connection, so a
    /// failure is ignored here and neither marks the Mac offline nor retries before the next launch.
    func registerPushToken(_ token: String) async {
        guard let mac = connection.mac, registeredToken != token else { return }
        let generation = pairingGeneration
        let response = try? await client.request(
            .registerPush(token: token, sandbox: NotificationBridge.usesSandbox), on: mac
        )
        guard pairingGeneration == generation, case .pushRegistered? = response else { return }
        registeredToken = token
    }

    func suspend() async {
        registeredToken = nil
        snapshotGeneration += 1
        retainLastWorkspaceSnapshot()
        await client.disconnect()
    }

    func refreshInbox(whileShowingWorkspace: Bool = false) async {
        await launch()
        await refresh()
        while !Task.isCancelled {
            let hasActiveJobs = jobs.contains { $0.state.isActive }
            guard whileShowingWorkspace || hasActiveJobs || openWorkspaces != nil else { return }
            let delay: Duration = if case .offline = connection {
                .seconds(8)
            } else if streaming {
                .seconds(30)
            } else {
                hasActiveJobs ? .seconds(2) : .seconds(10)
            }
            do { try await Task.sleep(for: delay) } catch { return }
            await refresh()
        }
    }

    func refresh() async {
        snapshotGeneration += 1
        let generation = snapshotGeneration
        let revision = jobsGeneration
        do {
            let response = try await request(.list)
            guard generation == snapshotGeneration else { return }
            guard case let .snapshot(snapshot) = response else { throw CompanionIssue.unexpectedReply }
            apply(snapshot, jobsRevision: revision)
        } catch {
            guard generation == snapshotGeneration, !(error is CancellationError),
                  let mac = connection.mac else { return }
            retainLastWorkspaceSnapshot()
            connection = .offline(mac, CompanionIssue(error))
        }
    }

    private func apply(_ snapshot: MobileChatSnapshot, jobsRevision: Int) {
        repositories = snapshot.repositories
        supportsWorkspaceTasks = snapshot.supportsWorkspaceTasks == true
        supportsClosingWorkspaces = snapshot.supportsClosingWorkspaces == true
        supportsGlobalChat = snapshot.supportsGlobalChat == true
        supportsPush = snapshot.supportsPush == true
        supportsLiveTerminal = snapshot.supportsLiveTerminal == true
        workspaceSnapshot = snapshot.openWorkspaces.map(WorkspaceSnapshot.current) ?? .unavailable
        if jobsRevision == jobsGeneration {
            jobs = snapshot.jobs.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    /// Holds the push stream open while the app is active and the Mac supports it, and reconnects with a growing
    /// pause when it drops. A Mac without the stream, or a failing one, leaves polling at its usual pace.
    func streamPushes() async {
        var pause = Duration.seconds(1)
        defer { streaming = false }
        while !Task.isCancelled, supportsPush, let mac = connection.mac {
            do {
                for try await push in client.pushes(resuming: pushCursor, on: mac) {
                    streaming = true
                    pause = .seconds(1)
                    receive(push)
                }
            } catch {}
            streaming = false
            do { try await Task.sleep(for: pause) } catch { return }
            pause = min(pause * 2, .seconds(30))
        }
    }

    private func receive(_ push: MobileChatPush) {
        let known = pushCursor?.epoch == push.epoch ? pushCursor?.sequence ?? 0 : 0
        if pushCursor?.epoch != push.epoch { globalSequence = -1 }
        pushCursor = (push.epoch, max(known, push.sequence))
        switch (push.topic, push.response) {
        case let (.list?, .snapshot(snapshot)?):
            snapshotGeneration += 1
            apply(snapshot, jobsRevision: jobsGeneration)
            if case let .offline(mac, _) = connection { connection = .online(mac) }
        case let (.global?, .global(response)?):
            guard push.sequence >= globalSequence else { return }
            globalSequence = push.sequence
            applyGlobalCapabilities(from: response)
            if case let .failure(issue) = response {
                globalIssue = issue
            }
            globalPush = GlobalChatPushed(response: response)
        default:
            break
        }
    }

    private func retainLastWorkspaceSnapshot() {
        if case let .current(workspaces) = workspaceSnapshot {
            workspaceSnapshot = .lastKnown(workspaces)
        }
    }

    func submit(_ request: MobileChatRequest) async throws -> MobileChatJob {
        guard case let .job(job) = try await self.request(request) else { throw CompanionIssue.unexpectedReply }
        switch request {
        case let .start(jobID, messageID, _, prompt), let .reply(jobID, messageID, prompt):
            guard jobID == job.id else { throw CompanionIssue.unexpectedReply }
            acknowledged[jobID] = MobileChatMessage(id: messageID, role: .user, text: prompt, createdAt: job.updatedAt)
        default:
            break
        }
        merge(job)
        return job
    }

    func history(for jobID: UUID, before: UUID? = nil) async throws -> MobileChatConversation {
        guard case let .conversation(page) = try await request(.history(jobID: jobID, before: before)),
              page.job.id == jobID else { throw CompanionIssue.unexpectedReply }
        merge(page.job)
        if let message = acknowledged[jobID], page.messages.contains(where: { $0.id == message.id }) {
            acknowledged[jobID] = nil
        }
        return page
    }

    func closeWorkspace(for jobID: UUID, referenceID: UUID) async throws {
        guard case .workspaceClosed = try await request(.closeWorkspace(jobID: jobID, referenceID: referenceID)) else {
            throw CompanionIssue.unexpectedReply
        }
        if let openWorkspaces {
            workspaceSnapshot = .current(MobileChatOpenWorkspaces(
                items: openWorkspaces.items.filter { $0.referenceID != referenceID },
                hasMore: openWorkspaces.hasMore
            ))
        }
        await refresh()
    }

    private func applyGlobalCapabilities(from response: GlobalChatResponse) {
        guard case let .snapshot(snapshot) = response else { return }
        globalSnapshot = snapshot
        globalIssue = nil
        if snapshot.supportsPush == true { supportsPush = true }
        if snapshot.supportsLiveTerminal == true { supportsLiveTerminal = true }
        if snapshot.supportsDirectTaskLaunch == true { supportsDirectTaskLaunch = true }
        if let allows = snapshot.allowsTerminalControl { allowsTerminalControl = allows }
    }

    func refreshGlobalSnapshot() async {
        guard supportsGlobalChat else { return }
        _ = await global(.snapshot)
    }

    func launchTask(
        repositoryID: UUID,
        title: String,
        prompt: String,
        provider: GlobalChatProvider?
    ) async -> GlobalChatResponse {
        await global(.launchTask(
            id: UUID(),
            repositoryID: repositoryID,
            title: title,
            prompt: prompt,
            provider: provider
        ))
    }

    func global(_ command: GlobalChatRequest) async -> GlobalChatResponse {
        let isSnapshotRequest: Bool = if case .snapshot = command { true } else { false }
        guard supportsGlobalChat else {
            if isSnapshotRequest { globalIssue = .disabled }
            return .failure(.disabled)
        }
        do {
            guard case let .global(response) = try await request(.global(command)) else {
                if isSnapshotRequest { globalIssue = .unavailable }
                return .failure(.unavailable)
            }
            applyGlobalCapabilities(from: response)
            if isSnapshotRequest, case let .failure(issue) = response {
                globalIssue = issue
            }
            return response
        } catch CompanionIssue.refused(.unauthorized) {
            if isSnapshotRequest { globalIssue = .disabled }
            return .failure(.disabled)
        } catch {
            if isSnapshotRequest { globalIssue = .unavailable }
            return .failure(.unavailable)
        }
    }

    /// A live, typeable view of one terminal, or nil when no Mac is paired or it predates live terminals. Typed input
    /// is delivered one request at a time, in the order it was sent.
    func liveTerminal(workspaceID: UUID, surfaceID: UUID?) -> LiveTerminalSession? {
        guard supportsLiveTerminal, let mac = connection.mac else { return nil }
        let queue = LiveTerminalInputQueue { [weak self] surface, input in
            guard let self else { return false }
            let request = GlobalChatRequest.terminalInput(workspaceID: workspaceID, surfaceID: surface, input: input, id: UUID())
            if case .liveTerminal = await self.global(request) {
                return true
            }
            return false
        }
        return LiveTerminalSession(
            frames: client.liveTerminal(workspaceID: workspaceID, surfaceID: surfaceID, on: mac),
            send: { surface, input in await queue.send(surface, input) }
        )
    }

    func acknowledgedMessage(for jobID: UUID) -> MobileChatMessage? {
        acknowledged[jobID]
    }

    func job(_ id: UUID) -> MobileChatJob? {
        jobs.first { $0.id == id }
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
                snapshotGeneration += 1
                workspaceSnapshot = .unavailable
                connection = .offline(mac, issue)
            case .unreachable, .unexpectedReply:
                snapshotGeneration += 1
                retainLastWorkspaceSnapshot()
                connection = .offline(mac, issue)
            case .refused, .malformedCode, .pairingRefused, .credential:
                break
            }
            throw issue
        }
    }

    private func merge(_ job: MobileChatJob) {
        if let existing = jobs.firstIndex(where: { $0.id == job.id }) {
            guard jobs[existing].updatedAt <= job.updatedAt else { return }
            jobs[existing] = job
        } else {
            jobs.append(job)
        }
        jobs.sort { $0.updatedAt > $1.updatedAt }
        jobsGeneration += 1
    }
}

extension MobileChatJobState {
    var isActive: Bool {
        switch self {
        case .queued, .running: true
        case .ready, .interrupted, .failed: false
        }
    }

    var label: String {
        switch self {
        case .queued: String(localized: "job.queued", defaultValue: "Queued")
        case .running: String(localized: "job.running", defaultValue: "Working")
        case .ready: String(localized: "job.ready", defaultValue: "Ready")
        case .interrupted: String(localized: "job.interrupted", defaultValue: "Interrupted")
        case .failed: String(localized: "job.failed", defaultValue: "Failed")
        }
    }
}
