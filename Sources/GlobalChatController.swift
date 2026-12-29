import AppKit
import Foundation
import os
import UniformTypeIdentifiers

/// Global runs one turn at a time. Revoking a phone's access also stops its in-flight provider and tools.
@MainActor
final class GlobalProviderAuthorization {
    private enum State {
        case current(Task<Void, Never>?, browserGrant: UUID?)
        case revoked
    }
    private var state: State

    init(browserAccess: Bool = false) {
        state = .current(nil, browserGrant: browserAccess ? UUID() : nil)
    }

    func browserScope(revision: UUID, workspace: UUID?) -> GlobalChatProviderRunner.BrowserScope? {
        guard case .current(_, let grant?) = state else { return nil }
        return .init(grant: grant, revision: revision, workspace: workspace)
    }

    func track(_ worker: Task<Void, Never>) {
        guard case .current(_, let grant) = state else { worker.cancel(); return }
        state = .current(worker, browserGrant: grant)
    }

    func revoke() {
        guard case .current(let worker, _) = state else { return }
        state = .revoked
        worker?.cancel()
    }
}

@MainActor
final class GlobalChatController {
    static let shared = GlobalChatController()

    struct History: Codable {
        var provider: GlobalChatProvider = .codex
        /// True once the user switches providers, false once a fallback answered, nil before either; until the user
        /// chooses, a turn falls back to whichever provider is installed and signed in.
        var providerChosen: Bool?
        var providerRevision = UUID()
        var sessionID: String?
        var handoff = ""
        var messages: [GlobalChatMessage] = []
        /// The last message Clear hid; the chat shows only what follows it. Nil until the owner clears.
        var clearedThrough: UUID?
        /// When Clear last ran. Settled cards dated up to then are hidden with the messages.
        var clearedAt: Date?
        var operations: [UUID] = []
        var events: [GlobalChatEvent] = []
        var seenThrough: Int64 = 0
        /// Seen events above `seenThrough`, kept only while they are in the snapshot's event window.
        var seenIDs: [Int64]?
        var imported = false
        var interruptedTurn: UUID?
        var deliveries: [UUID: Delivery] = [:]
        /// Which dispatch rules the stored provider session was started under; nil before Ultra became read-only.
        var dispatchVersion: Int? = GlobalChatController.dispatchVersion
        /// Immutable session system prompt prefix pinned at session start for prompt-cache stability.
        var frozenPrefix: String? = nil
        var frozenPrefixHash: String? = nil
    }

    enum Delivery: String, Codable { case started, sent, stale }
    /// Raise when the provider must not resume a session started under older rules.
    nonisolated static let dispatchVersion = 1
    nonisolated enum StorageError: Error { case unsafe, archiveRequired }
    private enum TaskError: Error { case unavailable, reported }
    nonisolated static let maximumHistoryBytes = 32 * 1024 * 1024
    private static let maximumRetainedMessages = 1_000
    /// The events a snapshot carries, and so the only ones a client can mark seen one by one.
    private static let eventWindow = 50

    private struct ProviderAnswer: Decodable {
        struct Target: Codable {
            let workspaceID: UUID
            let surfaceID: UUID
        }

        struct FollowUp: Decodable {
            let target: Target
            let text: String
        }

        /// Decoding never throws, so a malformed task cannot discard the rest of the answer.
        struct ProposedTask: Decodable {
            private enum CodingKeys: String, CodingKey { case repositoryID, repository, title, prompt }
            let repositoryID: UUID?
            /// An absolute checkout path or a GitHub `owner/name`, for a repository outside the catalog.
            let repository: String?
            let title: String?
            let prompt: String?

            init(from decoder: Decoder) {
                let fields = try? decoder.container(keyedBy: CodingKeys.self)
                repositoryID = try? fields?.decode(UUID.self, forKey: .repositoryID)
                repository = try? fields?.decode(String.self, forKey: .repository)
                title = try? fields?.decode(String.self, forKey: .title)
                prompt = try? fields?.decode(String.self, forKey: .prompt)
            }
        }

        let reply: String
        let followUp: FollowUp?
        let preview: Target?
        let task: ProposedTask?
    }

    private enum Turn {
        case idle(GlobalChatIssue?)
        /// `stop` is the provider turn the owner can end; an import has none.
        case running(UUID, stop: Task<Void, Never>?)
        /// Stop was pressed; the provider and its tools are still being ended. Idle follows, with a storage issue
        /// when the stop could not be `saved`.
        case stopping(UUID, saved: Bool)
    }

    /// Writes history on one serial queue, so an older state can never replace a newer one. Queued states coalesce
    /// to the latest, and every result is the result of the disk write itself.
    nonisolated final class HistoryWriter: Sendable {
        /// The messages left out to fit the file's byte budget, or nil when the write failed.
        typealias Completion = @Sendable (_ generation: UInt64, _ dropped: Set<UUID>?) -> Void

        private struct Write: Sendable {
            let generation: UInt64
            let history: History
            let protectedTurn: UUID?
            let completion: Completion
        }

        private struct State: Sendable {
            var pending: Write?
            var scheduled = false
            /// The latest queued state that failed to save, for `flush` to try again.
            var unsaved: Write?
        }

        private let directory: URL
        private let historyFile: URL
        private let queue = DispatchQueue(label: "com.darkroom.programa.global-chat.history", qos: .utility)
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(directory: URL, historyFile: URL) {
            self.directory = directory
            self.historyFile = historyFile
        }

        func enqueue(
            _ history: History, generation: UInt64, protecting turn: UUID? = nil, completion: @escaping Completion
        ) {
            let shouldSchedule = state.withLock { state -> Bool in
                state.pending = Write(generation: generation, history: history, protectedTurn: turn, completion: completion)
                guard !state.scheduled else { return false }
                state.scheduled = true
                return true
            }
            guard shouldSchedule else { return }
            queue.async { self.drain() }
        }

        /// Saves `history` after everything queued before it, and returns once it is on disk.
        func writeSynchronously(_ history: History, protecting turn: UUID? = nil) throws -> Set<UUID> {
            try queue.sync { try write(history, protecting: turn) }
        }

        /// Waits for queued writes, then retries the latest one if it failed.
        func flush() {
            queue.sync {
                guard let unsaved = state.withLock({ $0.unsaved }) else { return }
                _ = try? write(unsaved.history, protecting: unsaved.protectedTurn)
            }
        }

        private func drain() {
            while true {
                let next = state.withLock { state -> Write? in
                    guard let pending = state.pending else {
                        state.scheduled = false
                        return nil
                    }
                    state.pending = nil
                    return pending
                }
                guard let next else { return }
                do {
                    next.completion(next.generation, try write(next.history, protecting: next.protectedTurn))
                } catch {
                    state.withLock { $0.unsaved = next }
                    next.completion(next.generation, nil)
                }
            }
        }

        private func write(_ history: History, protecting turn: UUID?) throws -> Set<UUID> {
            let dropped = try GlobalChatController.writeHistoryToDisk(
                history, directory: directory, historyFile: historyFile, protecting: turn
            )
            state.withLock { $0.unsaved = nil }
            return dropped
        }
    }

    private let directory: URL
    private let historyWriter: HistoryWriter
    /// Numbers each save, so only the result of the latest one changes the storage health.
    private var writeGeneration: UInt64 = 0
    /// A coalesced save must include every reply since the last confirmed write.
    private var firstUnconfirmedTurn: UUID?
    private let workspaces = GlobalWorkspaceAccess.shared
    private var history: History {
        didSet { MobileChatChangeSignal.shared.note(.global) }
    }
    private var turn: Turn {
        didSet { MobileChatChangeSignal.shared.note(.global) }
    }
    private var storage = GlobalChatStorageHealth() {
        didSet { MobileChatChangeSignal.shared.note(.global) }
    }
    private var lastRuntimeEvent: Int64 = 0
    private let cards = GlobalChatCards.shared
    /// The GitHub repository each pending clone card showed, kept on the Mac only, so Start can refuse a repository
    /// that changed since (renamed, transferred, recreated, or its visibility or fork status changed).
    private var cloneIdentities: [UUID: GlobalChatTaskRepositories.GitHubRepository] = [:]
    private var relays = GlobalChatRelays<GlobalWorkspaceAccess.AgentBinding>()
    /// What a read-only turn sees of each agent's terminal, and how many agents it sees.
    private static let outputTailBytes = 1_500
    private static let outputTailSurfaces = 3

    private var persona: GlobalChatPersona {
        UserDefaults.standard.string(forKey: GlobalChatPersona.settingsKey)
            .flatMap(GlobalChatPersona.init(rawValue:)) ?? .defaultValue
    }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.darkroom.programa")
            .appendingPathComponent("Global Chat", isDirectory: true)
        let historyFile = directory.appendingPathComponent("history.json")
        historyWriter = HistoryWriter(directory: directory, historyFile: historyFile)
        // Judge folders left by a check that never finished, such as before a crash; no check runs yet.
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("Judge", isDirectory: true))
        Self.removeStalePrompts(in: directory.appendingPathComponent("Tasks", isDirectory: true))
        do {
            try Self.prepareStorage(directory)
            if FileManager.default.fileExists(atPath: historyFile.path) {
                try Self.validateHistoryFile(historyFile)
                let data = try Data(contentsOf: historyFile)
                history = try Self.decodeHistory(data)
                turn = .idle(history.interruptedTurn == nil ? nil : .unavailable)
            } else {
                history = History()
                turn = .idle(nil)
            }
        } catch {
            history = History()
            turn = .idle(nil)
            storage = GlobalChatStorageHealth(failedAtLaunch: true)
        }
        if !storage.gatesRequests, let upgraded = Self.upgraded(history) {
            // The provider's own folder holds what the older sessions wrote there; the next turn starts it afresh.
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("Agent", isDirectory: true))
            if !store(upgraded, durable: true) { storage = GlobalChatStorageHealth(failedAtLaunch: true) }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushHistory() }
        }
        workspaces.onEvent = { [weak self] event in self?.noteEvent(event) }
        let liveWorkspaces = workspaces.snapshot()
        if !liveWorkspaces.isEmpty {
            cards.reconcile(liveWorkspaces)
            GlobalChatUsageLimits.shared.reconcile(liveWorkspaces)
        }
    }

    /// Prompt files a task's shell never read, such as when the workspace closed before its shell started.
    private static func removeStalePrompts(in folder: URL) {
        let cutoff = Date(timeIntervalSinceNow: -10 * 60)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]
        )) ?? []
        for file in files {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true, let date = values?.contentModificationDate, date < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The history with its provider session dropped when it was started under older dispatch rules, which let Ultra
    /// act on its own; resuming it would carry those turns over. Messages stay. Nil when nothing changes.
    static func upgraded(_ history: History) -> History? {
        guard history.dispatchVersion != dispatchVersion else { return nil }
        var updated = history
        updated.sessionID = nil
        updated.frozenPrefix = nil
        updated.frozenPrefixHash = nil
        updated.dispatchVersion = dispatchVersion
        return updated
    }

    /// Whether a turn may run the other provider when the stored one is signed out or missing.
    nonisolated static func canFallBack(_ history: History) -> Bool {
        history.providerChosen != true
    }

    nonisolated static func decodeHistory(_ data: Data) throws -> History {
        try JSONDecoder().decode(History.self, from: data)
    }

    /// The history's provider fields once `used` answered a turn. A fallback is marked as not chosen, so a later turn
    /// may still fall back.
    nonisolated static func answered(_ history: History, by used: GlobalChatProvider) -> History {
        guard used != history.provider else { return history }
        var updated = history
        updated.provider = used
        updated.providerChosen = false
        updated.providerRevision = UUID()
        return updated
    }

    nonisolated static func selectingProvider(
        _ provider: GlobalChatProvider, handoff: String, in history: History
    ) -> History? {
        guard history.provider.canSelect(provider, ownerChoice: history.providerChosen) else { return nil }
        var updated = history
        updated.providerChosen = true
        updated.providerRevision = UUID()
        if provider != history.provider {
            updated.provider = provider
            updated.sessionID = nil
            updated.frozenPrefix = nil
            updated.frozenPrefixHash = nil
            updated.handoff = handoff.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if updated.sessionID == nil {
            updated.frozenPrefix = nil
            updated.frozenPrefixHash = nil
        }
        return updated
    }

    private func diffAction(
        _ action: GlobalChatDiffActions.Action, _ worktree: String?, _ workspaceID: UUID, _ surfaceID: UUID,
        _ isAuthorized: @escaping GlobalChatAuthorization, _ allowsTyping: @escaping @MainActor () -> Bool
    ) async -> GlobalChatResponse {
        await GlobalChatDiffActions.perform(
            action, worktree: worktree, workspaceID: workspaceID, surfaceID: surfaceID, workspaces: workspaces,
            isAuthorized: isAuthorized, allowsTyping: allowsTyping
        )
    }

    /// Async only for Ship, which asks GitHub before typing; every other request answers at once.
    /// `isAuthorized` is asked again after Ship's GitHub check, and `allowsTyping` after that, on
    /// the main actor with nothing awaited before the keystrokes. A message's turn asks both again
    /// before it forwards the message to an agent.
    func handle(
        _ request: GlobalChatRequest, isAuthorized: @escaping GlobalChatAuthorization = { true },
        allowsTyping: @escaping @MainActor () -> Bool = { true },
        allowsTasks: @escaping @MainActor () -> Bool = { true },
        globalAccess: GlobalProviderAuthorization? = nil
    ) async -> GlobalChatResponse {
        if storage.gatesRequests { return .failure(.storage) }
        switch request {
        case .snapshot:
            updateEvents()
            return .snapshot(snapshot())
        case let .history(before):
            guard let page = Self.earlier(than: before, in: history.messages, after: history.clearedThrough) else {
                return .failure(.stale)
            }
            return .messages(page)
        case let .terminal(workspaceID, surfaceID, promptID):
            guard let terminal = workspaces.terminal(workspaceID: workspaceID, surfaceID: surfaceID, promptID: promptID) else {
                return .failure(.unavailable)
            }
            return .terminal(terminal)
        case let .liveScreen(workspaceID, surfaceID):
            return .liveTerminal(workspaces.liveScreen(workspaceID: workspaceID, surfaceID: surfaceID))
        case let .launchTask(id, repositoryID, title, prompt, provider):
            guard await isAuthorized(), allowsTyping(), allowsTasks() else { return .failure(.unavailable) }
            return launchDirectTask(id: id, repositoryID: repositoryID, title: title, prompt: prompt, provider: provider, allowsTasks: allowsTasks)
        case let .terminalInput(workspaceID, surfaceID, input, id):
            // Checked on the main actor right before the keystrokes, like Ship's.
            guard await isAuthorized(), allowsTyping(),
                  workspaces.deliver(input, id: id, workspaceID: workspaceID, surfaceID: surfaceID) else { return .failure(.stale) }
            return .liveTerminal(.heartbeat)
        case let .diff(workspaceID, surfaceID):
            return await GlobalChatDiffActions.diff(
                workspaceID: workspaceID, surfaceID: surfaceID, workspaces: workspaces, isAuthorized: isAuthorized
            )
        case let .artifactDiff(workspaceID, surfaceID, slug, fromVersion, toVersion):
            guard let directory = workspaces.diffDirectory(workspaceID: workspaceID, surfaceID: surfaceID) else {
                return .failure(.unavailable)
            }
            let diff = await Task.detached(priority: .userInitiated) {
                let rootPath = ReviewDiffProber.repositoryRoot(directory: directory) ?? directory
                return GlobalChatDiffActions.artifactDiff(
                    repoRoot: URL(fileURLWithPath: rootPath, isDirectory: true),
                    slug: slug,
                    fromVersion: fromVersion,
                    toVersion: toVersion,
                    workspaceID: workspaceID,
                    surfaceID: surfaceID
                )
            }.value
            guard await isAuthorized(), let diff else { return .failure(.unavailable) }
            return .diff(diff)
        case let .reviewComment(workspaceID, surfaceID, filePath, startLine, endLine, text, worktree):
            return await diffAction(
                .comment(path: filePath, startLine: startLine, endLine: endLine, text: text),
                worktree, workspaceID, surfaceID, isAuthorized, allowsTyping
            )
        case let .reviewRemoveComment(workspaceID, surfaceID, commentID, worktree):
            return await diffAction(.removeComment(commentID), worktree, workspaceID, surfaceID, isAuthorized, allowsTyping)
        case let .reviewSend(workspaceID, surfaceID, worktree):
            return await diffAction(.send, worktree, workspaceID, surfaceID, isAuthorized, allowsTyping)
        case let .askToFix(workspaceID, surfaceID, filePath, worktree):
            return await diffAction(.askToFix(path: filePath), worktree, workspaceID, surfaceID, isAuthorized, allowsTyping)
        case let .revertFile(workspaceID, surfaceID, filePath, revision, worktree):
            return await diffAction(.revert(path: filePath, revision: revision), worktree, workspaceID, surfaceID, isAuthorized, allowsTyping)
        case let .markSeen(through, ids):
            let last = history.events.last?.id ?? 0
            guard through >= 0, through <= last,
                  ids.map({ $0.count <= Self.eventWindow && $0.allSatisfy { $0 > 0 && $0 <= last } }) ?? true
            else { return .failure(.invalid) }
            var updated = history
            updated.seenThrough = max(history.seenThrough, through)
            let seen = Set(history.seenIDs ?? []).union(ids ?? [])
            while seen.contains(updated.seenThrough + 1) { updated.seenThrough += 1 }
            let window = Set(history.events.suffix(Self.eventWindow).map(\.id))
            updated.seenIDs = seen.filter { $0 > updated.seenThrough && window.contains($0) }.sorted()
            if updated.seenThrough != history.seenThrough || updated.seenIDs != (history.seenIDs ?? []) {
                guard store(updated) else { return .failure(.storage) }
            }
        case let .switchProvider(id, provider, handoff, providerRevision):
            if history.operations.contains(id) { return .snapshot(snapshot()) }
            guard providerRevision == history.providerRevision else { return .failure(.stale) }
            guard case .idle = turn else { return .failure(.busy) }
            guard handoff.utf8.count <= 4_000 else { return .failure(.invalid) }
            guard var updated = Self.selectingProvider(provider, handoff: handoff, in: history) else { return .snapshot(snapshot()) }
            let previousProvider = history.provider
            remember(id, in: &updated)
            guard store(updated) else { return .failure(.storage) }
            if provider != previousProvider { cards.supersedeProposals() }
            turn = .idle(nil)
        case let .clear(id):
            let current = Self.mergingReplies(storage.pendingReplies, into: history)
            guard var updated = Self.cleared(current, id: id, at: Date()) else { return .snapshot(snapshot()) }
            updated.messages = history.messages
            guard store(updated) else { return .failure(.storage) }
        case let .send(id, text, workspaceID, providerRevision, excerpt):
            return send(
                id: id, text: text, workspaceID: workspaceID, providerRevision: providerRevision, excerpt: excerpt,
                isAuthorized: isAuthorized, allowsTyping: allowsTyping, allowsTasks: allowsTasks, globalAccess: globalAccess
            )
        case let .dismiss(actionID):
            let priorCard = cards.card(actionID)
            if case .task = priorCard?.content, !allowsTasks() { return .failure(.unavailable) }
            let priorLimit = GlobalChatUsageLimits.shared.actions.first { $0.id == actionID }
            let settledCard = cards.settle(actionID, as: .dismissed)
            GlobalChatUsageLimits.shared.dismiss(actionID)
            if settledCard, let priorCard {
                recordDismissedCardDecision(priorCard)
            } else if let priorLimit {
                recordDecision(
                    id: actionID,
                    kind: .usageLimit,
                    workspaceID: priorLimit.workspaceID,
                    surfaceID: priorLimit.surfaceID,
                    workspaceTitle: priorLimit.workspaceTitle,
                    surfaceTitle: priorLimit.surfaceTitle,
                    summary: priorLimit.usageLimit?.notice ?? priorLimit.text,
                    outcome: String(localized: "global.decision.dismissed", defaultValue: "Dismissed"),
                    resolvedBy: .companion
                )
            }
        case let .answer(promptID, allow):
            let surface = workspaces.surface(promptID: promptID)
            let context = promptContext(promptID: promptID)
            guard workspaces.answer(promptID: promptID, allow: allow) else { return .failure(.stale) }
            if let surface { relays.release(workspaceID: surface.workspaceID, surfaceID: surface.surfaceID) }
            recordDecision(
                id: promptID,
                kind: .prompt,
                workspaceID: context?.workspaceID ?? surface?.workspaceID,
                surfaceID: context?.surfaceID ?? surface?.surfaceID,
                workspaceTitle: context?.workspaceTitle ?? "",
                surfaceTitle: context?.surfaceTitle,
                summary: context?.summary ?? String(localized: "global.decision.promptFallback", defaultValue: "Permission prompt"),
                outcome: allow
                    ? String(localized: "global.decision.allowed", defaultValue: "Allowed")
                    : String(localized: "global.decision.denied", defaultValue: "Denied"),
                resolvedBy: .companion
            )
        case let .pick(promptID, number):
            let surface = workspaces.surface(promptID: promptID)
            let context = promptContext(promptID: promptID)
            guard workspaces.pick(promptID: promptID, number: number) else { return .failure(.stale) }
            if let surface { relays.release(workspaceID: surface.workspaceID, surfaceID: surface.surfaceID) }
            let pickedLabel: String
            if let labels = context?.optionLabels, number >= 1, number <= labels.count {
                pickedLabel = labels[number - 1]
            } else {
                pickedLabel = String(localized: "global.decision.optionNumber", defaultValue: "Option \(number)")
            }
            recordDecision(
                id: promptID,
                kind: .prompt,
                workspaceID: context?.workspaceID ?? surface?.workspaceID,
                surfaceID: context?.surfaceID ?? surface?.surfaceID,
                workspaceTitle: context?.workspaceTitle ?? "",
                surfaceTitle: context?.surfaceTitle,
                summary: context?.summary ?? String(localized: "global.decision.questionFallback", defaultValue: "Agent question"),
                outcome: pickedLabel,
                resolvedBy: .companion
            )
        case let .input(workspaceID, surfaceID, text, key, promptID):
            let context = surfaceContext(workspaceID: workspaceID, surfaceID: surfaceID)
            guard workspaces.sendReply(workspaceID: workspaceID, surfaceID: surfaceID, text: text, key: key, promptID: promptID) else {
                return .failure(.stale)
            }
            relays.release(workspaceID: workspaceID, surfaceID: surfaceID)
            let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            let outcome: String
            if let trimmedText, !trimmedText.isEmpty, let key, !key.isEmpty {
                outcome = "\(trimmedText) (\(key))"
            } else if let trimmedText, !trimmedText.isEmpty {
                outcome = trimmedText
            } else if let key, !key.isEmpty {
                outcome = key
            } else {
                outcome = String(localized: "global.decision.replied", defaultValue: "Replied")
            }
            recordDecision(
                id: promptID ?? UUID(),
                kind: .prompt,
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                workspaceTitle: context?.workspaceTitle ?? "",
                surfaceTitle: context?.surfaceTitle,
                summary: context?.promptText ?? String(localized: "global.decision.inputFallback", defaultValue: "Prompt reply"),
                outcome: outcome,
                resolvedBy: .companion
            )
        case let .stop(turnID):
            // A turn that already ended needs nothing, so a retried Stop still gets a snapshot.
            if case let .running(id, stop?) = turn, id == turnID {
                stop.cancel()
                var updated = history
                updated.interruptedTurn = nil
                turn = .stopping(id, saved: store(updated))
            }
        case let .choose(cardID, option):
            let priorCard = cards.card(cardID)
            let choice = cards.choose(cardID, option: option, record: recordActivity, unrecord: unrecordActivity)
            if case .sent = choice, case let .ask(ask) = priorCard?.content, ask.options.indices.contains(option) {
                recordDecision(
                    id: cardID,
                    kind: .ask,
                    workspaceID: ask.workspaceID,
                    surfaceID: ask.surfaceID,
                    workspaceTitle: ask.workspaceTitle,
                    surfaceTitle: ask.surfaceTitle,
                    summary: ask.question,
                    outcome: ask.options[option],
                    resolvedBy: .companion
                )
            }
            return respond(to: choice)
        case let .deliver(actionID):
            let limitAction = GlobalChatUsageLimits.shared.actions.first { $0.id == actionID }
            if let scheduled = GlobalChatUsageLimits.shared.resume(actionID) {
                if scheduled, let limitAction {
                    recordDecision(
                        id: actionID,
                        kind: .usageLimit,
                        workspaceID: limitAction.workspaceID,
                        surfaceID: limitAction.surfaceID,
                        workspaceTitle: limitAction.workspaceTitle,
                        surfaceTitle: limitAction.surfaceTitle,
                        summary: limitAction.usageLimit?.notice ?? limitAction.text,
                        outcome: String(localized: "global.decision.resumeScheduled", defaultValue: "Resume scheduled"),
                        resolvedBy: .companion
                    )
                }
                return scheduled ? .snapshot(snapshot()) : .failure(.stale)
            }
            if let delivery = history.deliveries[actionID] {
                return delivery == .sent ? .snapshot(snapshot()) : .failure(.stale)
            }
            if history.operations.contains(actionID) { return .failure(.stale) }
            guard let card = cards.card(actionID), card.state.isPending else { return .failure(.stale) }
            switch card.content {
            case let .task(task):
                guard allowsTasks() else { return .failure(.unavailable) }
                guard case .granted = task.source else { return updateRequired(task) }
                return start(task, allowsTasks: allowsTasks)
            case let .ship(ship):
                let result = await cards.ship(
                    actionID, isAuthorized: isAuthorized, allowsTyping: allowsTyping,
                    record: recordActivity, unrecord: unrecordActivity
                )
                if case .sent = result {
                    recordDecision(
                        id: actionID,
                        kind: .ship,
                        workspaceID: ship.workspaceID,
                        surfaceID: ship.surfaceID,
                        workspaceTitle: ship.workspaceTitle,
                        surfaceTitle: nil,
                        summary: "\(ship.label) #\(ship.number)",
                        outcome: String(localized: "global.decision.shipped", defaultValue: "Ship requested"),
                        resolvedBy: .companion
                    )
                }
                return respond(to: result)
            case let .followUp(action): return deliver(action)
            case .ask, .unsupported: return .failure(.stale)
            }
        case let .startTask(actionID, source):
            guard allowsTasks() else { return .failure(.unavailable) }
            if let delivery = history.deliveries[actionID] {
                return delivery == .sent ? .snapshot(snapshot()) : .failure(.stale)
            }
            guard !history.operations.contains(actionID), let card = cards.card(actionID), card.state.isPending,
                  case let .task(task) = card.content, task.source == source else { return .failure(.stale) }
            return start(task, allowsTasks: allowsTasks)
        }
        return .snapshot(snapshot())
    }

    /// An older companion's Start can't say which repository its card showed, so it starts only granted tasks.
    /// The card stays, so the owner can start the task from the Mac or an updated iPhone.
    private func updateRequired(_ task: GlobalChatTaskProposal) -> GlobalChatResponse {
        postTaskMessage(String(localized: "global.task.updateRequired", defaultValue: "To start “\(task.title)” from your iPhone, update Programa there first: this version can’t show which repository the task would use. You can also start it here on the Mac."), reference: nil)
        return .snapshot(snapshot())
    }

    /// The owner pressed Send It. The lease taken when the card was offered must still hold.
    private func deliver(_ action: GlobalChatAction) -> GlobalChatResponse {
        var updated = history
        remember(action.id, in: &updated)
        updated.deliveries[action.id] = .started
        guard store(updated, durable: true) else { return .failure(.storage) }
        let delivered = workspaces.deliver(action)
        cards.settle(action.id, as: delivered ? .answered(choice: "send") : .failed(.notWaiting))
        updated = history
        updated.deliveries[action.id] = delivered ? .sent : .stale
        guard delivered else { return .failure(store(updated, durable: true) ? .stale : .storage) }
        updated.messages.append(Self.activity(action.text, workspaceID: action.workspaceID, surfaceID: action.surfaceID))
        guard store(updated, durable: true) else { return .failure(.storage) }
        recordDecision(
            id: action.id,
            kind: .followUp,
            workspaceID: action.workspaceID,
            surfaceID: action.surfaceID,
            workspaceTitle: action.workspaceTitle,
            surfaceTitle: action.surfaceTitle,
            summary: action.text,
            outcome: String(localized: "global.decision.sent", defaultValue: "Sent"),
            resolvedBy: .companion
        )
        return .snapshot(snapshot())
    }

    private func respond(to choice: GlobalChatCards.Choice) -> GlobalChatResponse {
        switch choice {
        case .stale: return .failure(.stale)
        case .settled, .sent: return .snapshot(snapshot())
        case .storageFailed: return .failure(.storage)
        }
    }

    private func recordActivity(_ action: GlobalChatAction) -> Bool {
        var updated = history
        updated.messages.append(Self.activity(action.text, workspaceID: action.workspaceID, surfaceID: action.surfaceID, id: action.id))
        guard store(updated, durable: true) else {
            storage.saveFailed()
            return false
        }
        return true
    }

    private func unrecordActivity(_ action: GlobalChatAction) {
        var updated = history
        updated.messages.removeAll { $0.id == action.id }
        if !store(updated, durable: true) {
            history = updated
            storage.saveFailed()
        }
    }

    private static func activity(_ text: String, workspaceID: UUID, surfaceID: UUID, id: UUID = UUID()) -> GlobalChatMessage {
        GlobalChatMessage(id: id, role: .activity, text: text, date: Date(), workspaceID: workspaceID, surfaceID: surfaceID)
    }

    func importHistory() {
        guard !history.imported, case .idle = turn else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "jsonl") ?? .plainText]
        panel.message = String(localized: "global.import.description", defaultValue: "Choose an exported Global conversation from your Mac. Programa keeps the original workspace.")
        panel.prompt = String(localized: "global.import.button", defaultValue: "Import History")
        let nativeGlobal = workspaces.snapshot().first { $0.title.caseInsensitiveCompare("Global") == .orderedSame }
        if let path = nativeGlobal?.surfaces.compactMap({ AgentResumeStore.shared.target(panelId: $0.id)?.transcriptPath }).first,
           path.hasPrefix("/"), URL(fileURLWithPath: path).pathExtension == "jsonl" {
            panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        panel.begin { [weak self] result in
            MainActor.assumeIsolated {
                guard result == .OK, let url = panel.url else { return }
                self?.importFile(url)
            }
        }
    }

    private func importFile(_ url: URL) {
        guard !history.imported, case .idle = turn else { return }
        let operation = UUID()
        turn = .running(operation, stop: nil)
        Task { [weak self] in
            let imported = await Task.detached(priority: .utility) { Self.readImport(url) }.value
            guard let self, self.isRunning(operation) else { return }
            guard !imported.isEmpty else { self.turn = .idle(.invalid); return }
            var updated = self.history
            updated.imported = true
            updated.messages = Self.importing(imported, into: updated.messages, after: updated.clearedThrough)
            if !self.store(updated) { self.storage.saveFailed() }
            self.turn = .idle(nil)
        }
    }

    private func send(
        id: UUID, text: String, workspaceID: UUID?, providerRevision: UUID, excerpt: GlobalChatExcerpt?,
        isAuthorized: @escaping GlobalChatAuthorization, allowsTyping: @escaping @MainActor () -> Bool,
        allowsTasks: @escaping @MainActor () -> Bool, globalAccess: GlobalProviderAuthorization?
    ) -> GlobalChatResponse {
        let parts = excerpt.flatMap { $0.split(text) }
        if excerpt != nil, parts == nil { return .failure(.invalid) }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= MobileChatWire.maximumPromptBytes else { return .failure(.invalid) }
        if let previous = history.messages.first(where: { $0.id == id }) {
            let workspaceMatches = previous.workspaceID == workspaceID
                || previous.routedBy == .mention
                || previous.routedBy == .reroute
            guard previous.role == .user, previous.text == text, workspaceMatches else {
                return .failure(.invalid)
            }
            return .snapshot(snapshot())
        }
        if history.operations.contains(id) { return .failure(.invalid) }
        guard providerRevision == history.providerRevision else { return .failure(.stale) }
        guard case .idle = turn else { return .failure(.busy) }
        let current = workspaces.snapshot()
        if let workspaceID, !current.contains(where: { $0.id == workspaceID }) { return .failure(.stale) }
        let priorMessages = history.messages
        var updated = history
        updated.messages.append(GlobalChatMessage(
            id: id,
            role: .user,
            text: text,
            date: Date(),
            workspaceID: workspaceID,
            hasAttachedOutput: parts != nil ? true : nil
        ))
        updated.interruptedTurn = id
        remember(id, in: &updated)
        guard store(updated) else { return .failure(.storage) }
        cards.supersedeProposals()

        let routeDecision: GlobalChatRoutingClassifier.RouteDecision = parts == nil
            ? GlobalChatRoutingClassifier.classify(
                text: text,
                selectedWorkspace: workspaceID,
                catalog: current,
                history: priorMessages
            )
            : .llmTurn(hintedTarget: nil)

        var hintedTarget: GlobalChatRoutingClassifier.Target?
        switch routeDecision {
        case .digestQuery:
            let stateSnapshot = UltronStateSnapshotBuilder.build(from: current, turnTraces: Self.recentTurnTraces())
            UltronStateSnapshotStore.shared.persistIfChanged(stateSnapshot)
            var resolved = history
            if let index = resolved.messages.lastIndex(where: { $0.id == id }) {
                resolved.messages[index].routedBy = .classifier
            }
            resolved.messages.append(GlobalChatMessage(
                id: UUID(),
                role: .assistant,
                text: UltronStateSnapshotBuilder.formattedSummary(from: stateSnapshot.digest),
                date: Date(),
                provider: history.provider,
                routedBy: .classifier
            ))
            resolved.interruptedTurn = nil
            guard store(resolved) else { return .failure(.storage) }
            return .snapshot(snapshot())

        case let .mentionError(message), let .rerouteError(message):
            var resolved = history
            resolved.messages.append(GlobalChatMessage(
                id: UUID(),
                role: .assistant,
                text: message,
                date: Date(),
                provider: history.provider,
                routedBy: .classifier
            ))
            resolved.interruptedTurn = nil
            guard store(resolved) else { return .failure(.storage) }
            return .snapshot(snapshot())

        case let .directMention(target, body):
            return handleDirectRoute(
                messageID: id,
                target: target,
                body: body,
                source: .mention,
                previousWorkspaceID: nil,
                allowsTyping: allowsTyping
            )

        case let .reroute(target, body, previousWorkspaceID):
            return handleDirectRoute(
                messageID: id,
                target: target,
                body: body,
                source: .reroute,
                previousWorkspaceID: previousWorkspaceID,
                allowsTyping: allowsTyping
            )

        case let .llmTurn(hinted):
            hintedTarget = hinted
            if hinted != nil {
                var tagged = history
                if let index = tagged.messages.lastIndex(where: { $0.id == id }) {
                    tagged.messages[index].routedBy = .classifier
                    _ = store(tagged)
                }
            }
        }

        let repositories = allowsTasks() ? MobileChatCompanionModel.shared.taskRepositories : []
        let provider = history.provider
        let canFallBack = Self.canFallBack(history)
        let sessionID = history.sessionID
        let existingFrozenPrefix = history.frozenPrefix
        let existingFrozenPrefixHash = history.frozenPrefixHash
        let handoff = history.handoff
        let persona = self.persona
        let identity = GlobalChatIdentity.stored()
        let activity = agentActivity(current)
        let output = workspaceID.map { attachedOutput(current, workspaceID: $0) } ?? activeOutput(current)
        let pinned = GlobalChatForward.pinnedTarget(
            ownerText: parts.map { "\($0.before)\n\($0.after)" } ?? text,
            selectedWorkspace: workspaceID,
            catalog: current
        ) ?? hintedTarget?.forwardTarget
        let readable = repositories.map(\.checkout)
        let access: GlobalProviderAccess = allowsTyping() && allowsTasks() ? .operatorMode : .readOnly
        let mcpAvailable = access == .operatorMode && GlobalChatProviderRunner.programaMCPExecutable() != nil
        let memoryAppendAvailable = mcpAvailable && GlobalChatProviderRunner.ultronMCPTier() != "observe"
        let promptAccess: GlobalProviderAccess = mcpAvailable ? .operatorMode : .readOnly
        let directory = self.directory.appendingPathComponent("Agent", isDirectory: true)
        let worker = Task { [weak self] in
            guard let self else { return }
            // The runner returns only after the provider and its tools have exited.
            defer {
                if case let .stopping(stopped, saved) = self.turn, stopped == id {
                    if !saved { self.storage.saveFailed() }
                    self.turn = .idle(nil)
                }
            }
            @MainActor func checkAccess() async throws {
                guard await isAuthorized(), self.isRunning(id), !Task.isCancelled else { throw CancellationError() }
            }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let activePrefix: UltronFrozenPrefix
                if sessionID != nil, let existingFrozenPrefix, !existingFrozenPrefix.isEmpty {
                    let hash = existingFrozenPrefixHash ?? UltronSessionPromptBuilder.sha256Hex(existingFrozenPrefix)
                    activePrefix = UltronFrozenPrefix(text: existingFrozenPrefix, sha256: hash, soulSHA256: nil)
                } else {
                    let soulMarkdown = UltronMemoryStore.shared.readSoul()
                    activePrefix = UltronSessionPromptBuilder.buildFrozenPrefix(
                        persona: persona,
                        identity: identity,
                        access: promptAccess,
                        soulMarkdown: soulMarkdown,
                        mcpAvailable: mcpAvailable,
                        memoryAppendAvailable: memoryAppendAvailable
                    )
                }
                let digest = UltronStateSnapshotBuilder.digest(from: current, turnTraces: Self.recentTurnTraces())
                let bodyPrefix = UltronMemoryStore.shared.readBodyPrefix()
                let browserScope = mcpAvailable
                    ? globalAccess?.browserScope(revision: providerRevision, workspace: workspaceID)
                    : nil
                let activityJSON = (try? JSONEncoder().encode(activity)).map { String(decoding: $0, as: UTF8.self) }
                let repositoryCatalog = repositories.map { MobileChatRepository(id: $0.id, name: $0.name) }
                let prompt = UltronSessionPromptBuilder.buildVolatileTurnPrompt(
                    ownerText: text,
                    excerptParts: parts,
                    digest: digest,
                    bodyPrefix: bodyPrefix,
                    workspaces: current,
                    selectedWorkspaceID: workspaceID,
                    activityJSON: activityJSON,
                    recentTails: output,
                    handoff: handoff,
                    browseeSummary: nil,
                    repositories: repositoryCatalog
                )
                var used = provider
                var usedPrefix = activePrefix
                let reply: GlobalProviderReply
                do {
                    try await checkAccess()
                    reply = try await GlobalChatProviderRunner.run(
                        provider: provider, access: access, prompt: prompt, sessionID: sessionID, directory: directory,
                        readable: readable, systemPrompt: activePrefix.text, browserScope: browserScope
                    )
                } catch let error as GlobalProviderRunError
                    where canFallBack && (error == .authenticationRequired || error == .executableUnavailable) {
                    used = provider == .codex ? .claude : .codex
                    if sessionID != nil {
                        let soulMarkdown = UltronMemoryStore.shared.readSoul()
                        usedPrefix = UltronSessionPromptBuilder.buildFrozenPrefix(
                            persona: persona,
                            identity: identity,
                            access: promptAccess,
                            soulMarkdown: soulMarkdown,
                            mcpAvailable: mcpAvailable,
                            memoryAppendAvailable: memoryAppendAvailable
                        )
                    }
                    // When the other provider can't run either, report the first failure, so a
                    // signed-out primary still offers its Sign In action. A fallback that ran out of time or
                    // was stopped reports that instead.
                    // A successful fallback receives its own provider revision on the next turn.
                    // Keep the previous provider's browser session out of this attempt.
                    let primary = error
                    do {
                        try await checkAccess()
                        reply = try await GlobalChatProviderRunner.run(
                            provider: used, access: access, prompt: prompt, sessionID: nil, directory: directory,
                            readable: readable, systemPrompt: usedPrefix.text, browserScope: nil
                        )
                    } catch let error where error is CancellationError || (error as? GlobalProviderRunError) == .timedOut {
                        throw error
                    } catch {
                        throw primary
                    }
                }
                try await checkAccess()
                let answer = Self.parseAnswer(reply.text)
                // Checking a repository outside Task Access runs git and gh, so it stays off the main actor. Stop
                // cancels it, and it gives up at its deadline, so it never holds the turn open for long.
                let proposed = allowsTasks() ? answer?.task : nil
                let ownerWords = parts.map { "\($0.before)\n\($0.after)" } ?? text
                let discovery = Task.detached(priority: .userInitiated) {
                    let deadline = GlobalChatTaskRepositories.Deadline.after(GlobalChatTaskRepositories.discoveryLimit)
                    return proposed.flatMap {
                        Self.proposal($0, repositories: repositories, ownerWords: ownerWords, deadline: deadline)
                    }
                }
                let task = await withTaskCancellationHandler { await discovery.value } onCancel: { discovery.cancel() }
                try await checkAccess()
                self.complete(
                    id, provider: used, reply: reply, frozenPrefix: usedPrefix, answer: answer, task: allowsTasks() ? task?.proposal : nil,
                    github: allowsTasks() ? task?.github : nil, current: current, selectedWorkspace: workspaceID, ownerText: text,
                    attachedOutput: parts != nil, pinned: pinned, mayType: { allowsTyping() }
                )
            } catch is CancellationError {
                self.fail(id, issue: nil)
            } catch GlobalProviderRunError.timedOut {
                self.fail(id, issue: nil, notice: String(localized: "global.timedOut", defaultValue: "That took longer than 5 minutes, so I stopped it. Ask again, or ask a workspace’s agent to look into it."))
            } catch {
                self.fail(id, issue: (error as? GlobalProviderRunError) == .authenticationRequired ? .signInRequired : .providerUnavailable)
            }
        }
        globalAccess?.track(worker)
        turn = .running(id, stop: worker)
        return .snapshot(snapshot())
    }

    var autopilotProvider: GlobalChatProvider { history.provider }

    /// Each judge check starts in its own new, empty private folder, so nothing left there can configure its CLI and
    /// checks running at once never share one. The caller removes it when the check ends.
    func freshJudgeDirectory() throws -> URL {
        let judges = directory.appendingPathComponent("Judge", isDirectory: true)
        try Self.prepareStorage(judges)
        let judge = judges.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: judge, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Self.validateStorage(judge, type: .typeDirectory)
        return judge
    }

    /// Records the decision before the key is sent, so a decision is never made silently.
    func recordAutopilotDecision(
        command: String, reason: String, workspaceID: UUID, surfaceID: UUID, provider: GlobalChatProvider
    ) -> UUID? {
        var updated = history
        let id = UUID()
        let lead = String(localized: "global.autopilot.allowed", defaultValue: "I allowed this once so the agent could keep going:")
        let why = reason.isEmpty ? "" : "\n\(reason)"
        updated.messages.append(GlobalChatMessage(
            id: id, role: .assistant, text: "\(lead)\n\(command)\(why)", date: Date(),
            provider: provider, workspaceID: workspaceID, surfaceID: surfaceID
        ))
        guard store(updated, durable: true) else { return nil }
        let place = workspaces.agentTerminal(workspaceID: workspaceID, surfaceID: surfaceID)
        recordDecision(
            id: id,
            kind: .prompt,
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            workspaceTitle: place?.workspaceTitle ?? "",
            surfaceTitle: place?.surfaceTitle,
            summary: command,
            outcome: reason.isEmpty
                ? String(localized: "global.decision.autopilotAllowed", defaultValue: "Allowed by autopilot")
                : reason,
            resolvedBy: .autopilot
        )
        return id
    }

    /// Records what became of a scheduled resume after a usage limit.
    func noteUsageLimitOutcome(_ text: String, workspaceID: UUID, surfaceID: UUID) {
        var updated = history
        updated.messages.append(GlobalChatMessage(
            id: UUID(), role: .assistant, text: text, date: Date(), provider: history.provider, workspaceID: workspaceID, surfaceID: surfaceID
        ))
        _ = store(updated)
    }

    /// Removes a recorded decision whose key could not be sent.
    func retractAutopilotDecision(_ id: UUID) {
        var updated = history
        updated.messages.removeAll { $0.id == id }
        _ = store(updated)
        GlobalChatDecisionHistoryStore.shared.remove(id: id)
    }

    private func handleDirectRoute(
        messageID: UUID,
        target: GlobalChatMentionParser.Target,
        body: String,
        source: GlobalChatMessage.RoutingSource,
        previousWorkspaceID: UUID?,
        allowsTyping: @MainActor () -> Bool
    ) -> GlobalChatResponse {
        var updated = history
        if let index = updated.messages.lastIndex(where: { $0.id == messageID }) {
            updated.messages[index].workspaceID = target.workspaceID
            updated.messages[index].surfaceID = target.surfaceID
            updated.messages[index].routedBy = source
            updated.messages[index].reroutedFromWorkspaceID = previousWorkspaceID
        }
        let names = target.displayLabel
        let after = workspaces.lastEventID
        if allowsTyping(),
           GlobalWorkspaceAccess.acceptsFollowUp(body),
           let action = workspaces.prepare(workspaceID: target.workspaceID, surfaceID: target.surfaceID, text: body),
           let agent = workspaces.agentBinding(workspaceID: target.workspaceID, surfaceID: target.surfaceID),
           workspaces.deliver(action) {
            let confirmation = source == .reroute
                ? String(localized: "global.routing.rerouted", defaultValue: "Rerouted to \(names). I’ll post its reply here.")
                : String(localized: "global.routing.sent", defaultValue: "Sent to \(names). I’ll post its reply here.")
            updated.messages.append(GlobalChatMessage(
                id: UUID(),
                role: .assistant,
                text: confirmation,
                date: Date(),
                provider: history.provider,
                workspaceID: target.workspaceID,
                surfaceID: target.surfaceID,
                routedBy: source,
                reroutedFromWorkspaceID: previousWorkspaceID
            ))
            updated.interruptedTurn = nil
            guard store(updated) else { return .failure(.storage) }
            relay(action, agent: agent, after: after)
            return .snapshot(snapshot())
        }

        var cardAction: GlobalChatAction?
        let note: String
        if !GlobalWorkspaceAccess.acceptsFollowUp(body) {
            note = String(
                localized: "global.routing.unsendable",
                defaultValue: "I didn’t send that to \(names): messages starting with / or ! or containing control characters can’t be typed directly."
            )
        } else if let action = workspaces.prepare(workspaceID: target.workspaceID, surfaceID: target.surfaceID, text: body) {
            cardAction = action
            note = allowsTyping()
                ? String(localized: "global.routing.cardRetry", defaultValue: "I couldn’t send directly to \(names). Review and press Send It to send it.")
                : String(localized: "global.routing.cardTypingDisabled", defaultValue: "Terminal typing is off, so I prepared this for \(names). Review and press Send It to send it.")
        } else {
            note = String(
                localized: "global.routing.notReady",
                defaultValue: "I didn’t send it: \(names) isn’t waiting at its prompt right now. Ask again once it’s idle."
            )
        }
        updated.messages.append(GlobalChatMessage(
            id: UUID(),
            role: .assistant,
            text: note,
            date: Date(),
            provider: history.provider,
            workspaceID: target.workspaceID,
            surfaceID: target.surfaceID,
            routedBy: source,
            reroutedFromWorkspaceID: previousWorkspaceID
        ))
        updated.interruptedTurn = nil
        guard store(updated) else { return .failure(.storage) }
        if let cardAction { cards.add(.followUp(cardAction), id: cardAction.id) }
        return .snapshot(snapshot())
    }

    private func promptContext(promptID: UUID) -> (
        workspaceID: UUID, surfaceID: UUID, workspaceTitle: String, surfaceTitle: String, summary: String?, optionLabels: [String]?
    )? {
        for workspace in workspaces.snapshot() {
            for surface in workspace.surfaces where surface.prompt?.id == promptID {
                let text = surface.prompt?.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return (
                    workspace.id,
                    surface.id,
                    workspace.title,
                    surface.title,
                    text?.isEmpty == false ? text : nil,
                    surface.prompt?.optionLabels
                )
            }
        }
        return nil
    }

    private func surfaceContext(workspaceID: UUID, surfaceID: UUID) -> (
        workspaceTitle: String, surfaceTitle: String, promptText: String?
    )? {
        for workspace in workspaces.snapshot() where workspace.id == workspaceID {
            for surface in workspace.surfaces where surface.id == surfaceID {
                let text = surface.prompt?.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return (workspace.title, surface.title, text?.isEmpty == false ? text : nil)
            }
        }
        return nil
    }

    private func recordDismissedCardDecision(_ card: GlobalChatCard) {
        let outcome = String(localized: "global.decision.dismissed", defaultValue: "Dismissed")
        switch card.content {
        case let .followUp(action):
            recordDecision(
                id: card.id,
                kind: .followUp,
                workspaceID: action.workspaceID,
                surfaceID: action.surfaceID,
                workspaceTitle: action.workspaceTitle,
                surfaceTitle: action.surfaceTitle,
                summary: action.text,
                outcome: outcome,
                resolvedBy: .companion
            )
        case let .task(task):
            recordDecision(
                id: card.id,
                kind: .task,
                workspaceID: nil,
                surfaceID: nil,
                workspaceTitle: task.repositoryName,
                surfaceTitle: nil,
                summary: task.title,
                outcome: outcome,
                resolvedBy: .companion
            )
        case let .ship(ship):
            recordDecision(
                id: card.id,
                kind: .ship,
                workspaceID: ship.workspaceID,
                surfaceID: ship.surfaceID,
                workspaceTitle: ship.workspaceTitle,
                surfaceTitle: nil,
                summary: "\(ship.label) #\(ship.number)",
                outcome: outcome,
                resolvedBy: .companion
            )
        case let .ask(ask):
            recordDecision(
                id: card.id,
                kind: .ask,
                workspaceID: ask.workspaceID,
                surfaceID: ask.surfaceID,
                workspaceTitle: ask.workspaceTitle,
                surfaceTitle: ask.surfaceTitle,
                summary: ask.question,
                outcome: outcome,
                resolvedBy: .companion
            )
        case .unsupported:
            break
        }
    }

    private func recordDecision(
        id: UUID,
        kind: GlobalChatResolvedDecision.Kind,
        workspaceID: UUID?,
        surfaceID: UUID?,
        workspaceTitle: String,
        surfaceTitle: String?,
        summary: String,
        outcome: String,
        resolvedBy: GlobalChatResolvedDecision.Resolver
    ) {
        let decision = GlobalChatResolvedDecision(
            id: id,
            kind: kind,
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            workspaceTitle: workspaceTitle,
            surfaceTitle: surfaceTitle,
            summary: Self.decisionSummary(summary),
            outcome: Self.decisionSummary(outcome),
            resolvedBy: resolvedBy,
            resolvedAt: Date()
        )
        GlobalChatDecisionHistoryStore.shared.record(decision)
    }

    private nonisolated static func decisionSummary(_ raw: String) -> String {
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count <= 200 { return collapsed }
        return String(collapsed.prefix(199)) + "…"
    }

    private func isRunning(_ id: UUID) -> Bool {
        if case .running(id, _) = turn { return true }
        return false
    }

    private func complete(
        _ id: UUID, provider: GlobalChatProvider, reply: GlobalProviderReply, frozenPrefix: UltronFrozenPrefix,
        answer: ProviderAnswer?, task: GlobalChatTaskProposal?, github: GlobalChatTaskRepositories.GitHubRepository?,
        current: [GlobalChatWorkspace], selectedWorkspace: UUID?, ownerText: String, attachedOutput: Bool,
        pinned: GlobalChatForward.Target?, mayType: () -> Bool
    ) {
        guard isRunning(id) else { return }
        let pendingTask = task
        func includes(_ target: ProviderAnswer.Target) -> Bool {
            (selectedWorkspace == nil || selectedWorkspace == target.workspaceID) &&
                current.contains { $0.id == target.workspaceID && $0.surfaces.contains { $0.id == target.surfaceID } }
        }
        let routed = answer?.followUp.map { followUp in
            forward(
                followUp, ownerText: ownerText, attachedOutput: attachedOutput, targetKnown: includes(followUp.target),
                targetPinned: pinned == GlobalChatForward.Target(workspaceID: followUp.target.workspaceID, surfaceID: followUp.target.surfaceID),
                current: current, mayType: mayType
            )
        }
        var updated = Self.answered(history, by: provider)
        updated.interruptedTurn = nil
        updated.sessionID = reply.sessionID
        if reply.sessionID != nil {
            updated.frozenPrefix = frozenPrefix.text
            updated.frozenPrefixHash = frozenPrefix.sha256
        } else {
            updated.frozenPrefix = nil
            updated.frozenPrefixHash = nil
        }
        updated.handoff = ""
        let preview = answer?.preview.flatMap { includes($0) ? $0 : nil }
        let linked = routed?.target ?? preview
        updated.messages.append(GlobalChatMessage(
            id: UUID(), role: .assistant, text: Self.bounded(answer?.reply ?? reply.text, bytes: 8_000), date: Date(),
            provider: provider, workspaceID: linked?.workspaceID, surfaceID: linked?.surfaceID
        ))
        if let note = routed?.note, let target = routed?.target {
            updated.messages.append(GlobalChatMessage(
                id: UUID(), role: .assistant, text: note, date: Date(), workspaceID: target.workspaceID, surfaceID: target.surfaceID
            ))
        }
        let issue: GlobalChatIssue? = answer?.followUp != nil && routed?.note == nil ? .stale
            : answer?.task != nil && pendingTask == nil ? .invalid : nil
        _ = store(updated, completing: history)
        // Added after the reply so the cards sort below the message that offers them.
        if let card = routed?.card { cards.add(.followUp(card), id: card.id) }
        if let pendingTask { cards.add(.task(pendingTask), id: pendingTask.id) }
        cloneIdentities = cloneIdentities.filter { cards.card($0.key)?.state.isPending == true }
        if let pendingTask, let github { cloneIdentities[pendingTask.id] = github }
        if let sent = routed?.sent { relay(sent.action, agent: sent.agent, after: sent.after) }
        turn = .idle(issue)
    }

    /// One agent as the turn sees it by default. Prompt-only, so it never changes what the phone decodes.
    private struct PromptActivity: Encodable {
        let workspaceID: UUID
        let surfaceID: UUID
        let workspace: String
        let terminal: String
        let agent: String?
        let state: String?
        let lastEvent: String?
        let lastEventAt: String?
    }

    private struct Routed {
        /// Nil when the target is not a terminal the turn saw; the turn then reports a stale target.
        var target: ProviderAnswer.Target?
        var note: String?
        var sent: (action: GlobalChatAction, agent: GlobalWorkspaceAccess.AgentBinding, after: Int64)?
        var card: GlobalChatAction?
    }

    /// Whether the agent in this terminal is working on a turn Ultra forwarded, which autopilot leaves to the owner.
    func isForwardedTurn(workspaceID: UUID, surfaceID: UUID) -> Bool {
        relays.isGuarded(workspaceID: workspaceID, surfaceID: surfaceID)
    }

    /// Sends the owner's message to the terminal the owner pinned, through the same checks as Send It. Otherwise, or
    /// when the requester may no longer type or the send fails, the text is offered as a Send It card naming the
    /// target, with the reason. `mayType` is asked right before the keystrokes.
    private func forward(
        _ followUp: ProviderAnswer.FollowUp, ownerText: String, attachedOutput: Bool, targetKnown: Bool,
        targetPinned: Bool, current: [GlobalChatWorkspace], mayType: () -> Bool
    ) -> Routed {
        let target = followUp.target
        let decision = GlobalChatForward.decide(
            ownerText: ownerText, hasAttachedOutput: attachedOutput, proposedText: followUp.text, targetKnown: targetKnown,
            targetPinned: targetPinned
        )
        let workspace = current.first { $0.id == target.workspaceID }
        let names = "\(workspace?.title ?? "") › \(workspace?.surfaces.first { $0.id == target.surfaceID }?.title ?? "")"
        func card(_ text: String, _ reason: String) -> Routed {
            guard text.utf8.count <= MobileChatWire.maximumPromptBytes,
                  let action = workspaces.prepare(workspaceID: target.workspaceID, surfaceID: target.surfaceID, text: text)
            else {
                return Routed(target: target, note: String(localized: "global.forward.notReady", defaultValue: "I didn’t send it: \(names) isn’t waiting at its prompt right now. Ask me again once it’s idle."))
            }
            return Routed(target: target, note: reason, card: action)
        }
        switch decision {
        case .refuse:
            return Routed()
        case let .card(text, .attachedOutput):
            return card(text, String(localized: "global.forward.cardAttached", defaultValue: "Your message includes terminal output, so I didn’t send it on my own. Check the text below and press Send It to send it."))
        case let .card(text, .targetNotPinned):
            return card(text, String(localized: "global.forward.cardTarget", defaultValue: "I think this is for \(names). Check the target and text below and press Send It to send it there."))
        case let .card(text, _):
            return card(text, String(localized: "global.forward.cardUnsendable", defaultValue: "Your message can’t be typed into the agent as it is. Check the text below and press Send It to send it."))
        case let .send(text):
            let after = workspaces.lastEventID
            if let action = workspaces.prepare(workspaceID: target.workspaceID, surfaceID: target.surfaceID, text: text),
               let agent = workspaces.agentBinding(workspaceID: target.workspaceID, surfaceID: target.surfaceID),
               mayType(), workspaces.deliver(action) {
                return Routed(target: target, note: String(localized: "global.forward.sent", defaultValue: "Sent to \(names). I’ll post its reply here."), sent: (action, agent, after))
            }
            return card(followUp.text, String(localized: "global.forward.cardRetry", defaultValue: "I couldn’t send your message to \(names) directly. Check the text below and press Send It to send it."))
        }
    }

    /// Waits for the agent's reply to a forwarded message, and says so if none comes in time.
    private func relay(_ action: GlobalChatAction, agent: GlobalWorkspaceAccess.AgentBinding, after: Int64) {
        relays.add(id: action.id, workspaceID: action.workspaceID, surfaceID: action.surfaceID, agent: agent, after: after)
        Task { [weak self] in
            try? await Task.sleep(for: GlobalChatRelays<GlobalWorkspaceAccess.AgentBinding>.limit)
            guard let self, self.relays.expire(action.id) != nil else { return }
            self.postRelay(String(localized: "global.relay.timedOut", defaultValue: "No reply from \(action.workspaceTitle) › \(action.surfaceTitle) after 30 minutes. Open it to check on it."), workspaceID: action.workspaceID, surfaceID: action.surfaceID)
        }
    }

    private func noteEvent(_ event: GlobalChatEvent) {
        let stateSnapshot = UltronStateSnapshotBuilder.build(from: workspaces.snapshot(), turnTraces: Self.recentTurnTraces())
        UltronStateSnapshotStore.shared.persistIfChanged(stateSnapshot)
        guard relays.isGuarded(workspaceID: event.workspaceID, surfaceID: event.surfaceID)
            || relays.pending.contains(where: { $0.workspaceID == event.workspaceID && $0.surfaceID == event.surfaceID })
        else { return }
        let agent = workspaces.agentBinding(workspaceID: event.workspaceID, surfaceID: event.surfaceID)
        guard let relay = relays.take(
            event.kind, eventID: event.id, workspaceID: event.workspaceID, surfaceID: event.surfaceID, agent: agent
        ) else { return }
        let kind = event.kind
        let workspace = event.workspaceTitle, terminal = event.surfaceTitle
        Task { [weak self] in
            // A stop report can arrive before the agent's last lines are drawn.
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            // A question or approval on screen is the agent's own text, shown on its card; it is never relayed as
            // Ultra's message.
            let waiting = kind == .needsInput
                || (kind == .failed && self.workspaces.hasPromptUp(workspaceID: relay.workspaceID, surfaceID: relay.surfaceID))
            let text: String
            if waiting {
                text = String(localized: "global.relay.waiting", defaultValue: "\(workspace) is waiting for you.")
            } else {
                let lead = kind == .failed
                    ? String(localized: "global.relay.fromStopped", defaultValue: "From \(workspace) / \(terminal), which stopped before finishing:")
                    : String(localized: "global.relay.from", defaultValue: "From \(workspace) / \(terminal):")
                let tail = self.workspaces.outputTail(workspaceID: relay.workspaceID, surfaceID: relay.surfaceID, bytes: 2_000)
                text = tail.map { "\(lead)\n\(Self.fenced($0))" }
                    ?? "\(lead)\n" + String(localized: "global.relay.noOutput", defaultValue: "Open it to see the reply.")
            }
            self.postRelay(text, workspaceID: relay.workspaceID, surfaceID: relay.surfaceID)
        }
    }

    private func postRelay(_ text: String, workspaceID: UUID, surfaceID: UUID) {
        var updated = history
        updated.messages.append(GlobalChatMessage(
            id: UUID(), role: .assistant, text: Self.bounded(text, bytes: 8_000), date: Date(),
            workspaceID: workspaceID, surfaceID: surfaceID
        ))
        if !store(updated), case .idle = turn { storage.saveFailed() }
    }

    /// What the turn knows about each agent by default: names, kind, state and its last event, but none of its output.
    private func agentActivity(_ current: [GlobalChatWorkspace]) -> [PromptActivity] {
        let latest = Dictionary(workspaces.events().map { ("\($0.workspaceID)/\($0.surfaceID)", $0) }) { $0.id > $1.id ? $0 : $1 }
        return current.flatMap { workspace in
            workspace.surfaces.filter { $0.provider != nil }.map { surface in
                let event = latest["\(workspace.id)/\(surface.id)"]
                return PromptActivity(
                    workspaceID: workspace.id, surfaceID: surface.id, workspace: workspace.title, terminal: surface.title,
                    agent: surface.provider?.rawValue, state: surface.activity?.rawValue, lastEvent: event?.kind.rawValue,
                    lastEventAt: event.map { ISO8601DateFormatter().string(from: $0.date) }
                )
            }
        }
    }

    /// The end of each agent terminal in the workspace the owner attached, for the turn to read.
    private func attachedOutput(_ current: [GlobalChatWorkspace], workspaceID: UUID) -> [(workspaceID: UUID, surfaceID: UUID, text: String)] {
        (current.first { $0.id == workspaceID }?.surfaces ?? [])
            .filter { $0.provider != nil }
            .prefix(Self.outputTailSurfaces)
            .compactMap { surface in
                workspaces.outputTail(workspaceID: workspaceID, surfaceID: surface.id, bytes: Self.outputTailBytes)
                    .map { (workspaceID, surface.id, $0) }
            }
    }

    /// Compact live output tails from up to 3 active or waiting agent terminals when the owner did not attach a
    /// specific workspace, so Ultron can answer status questions directly.
    private func activeOutput(_ current: [GlobalChatWorkspace]) -> [(workspaceID: UUID, surfaceID: UUID, text: String)] {
        let ranked = current.flatMap { workspace in
            workspace.surfaces.filter { $0.provider != nil }.map { surface -> (priority: Int, workspaceID: UUID, surfaceID: UUID) in
                let priority = if surface.prompt != nil { 0 }
                    else if surface.activity == .working { 1 }
                    else { 2 }
                return (priority, workspace.id, surface.id)
            }
        }.sorted { $0.priority < $1.priority }
        return ranked.prefix(Self.outputTailSurfaces).compactMap { entry in
            workspaces.outputTail(workspaceID: entry.workspaceID, surfaceID: entry.surfaceID, bytes: 600)
                .map { (entry.workspaceID, entry.surfaceID, $0) }
        }
    }

    /// Launches a real Programa workspace directly from Mission Control without an LLM proposal turn.
    private func launchDirectTask(
        id: UUID, repositoryID: UUID, title: String, prompt: String, provider: GlobalChatProvider?,
        allowsTasks: @escaping @MainActor () -> Bool
    ) -> GlobalChatResponse {
        if history.operations.contains(id) { return .snapshot(snapshot()) }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty,
              trimmedPrompt.utf8.count <= MobileChatWire.maximumPromptBytes,
              let repo = MobileChatCompanionModel.shared.taskRepositories.first(where: { $0.id == repositoryID }) else {
            return .failure(.invalid)
        }
        let resolvedTitle = trimmedTitle.isEmpty ? String(trimmedPrompt.prefix(48)) : trimmedTitle
        let task = GlobalChatTaskProposal(
            id: id,
            source: .granted(repositoryID: repo.id),
            repositoryName: repo.name,
            title: resolvedTitle,
            prompt: trimmedPrompt
        )
        var updated = history
        remember(id, in: &updated)
        updated.deliveries[id] = .sent
        guard store(updated, durable: true) else { return .failure(.storage) }
        Task { await self.run(task, github: nil, providerOverride: provider, allowsTasks: allowsTasks) }
        return .snapshot(snapshot())
    }

    /// The owner pressed Start. The workspace opens in the background; what happens arrives as messages.
    private func start(_ task: GlobalChatTaskProposal, allowsTasks: @escaping @MainActor () -> Bool) -> GlobalChatResponse {
        let granted = MobileChatCompanionModel.shared.taskRepositories
        let missing = switch task.source {
        case let .granted(repositoryID): !granted.contains { $0.id == repositoryID }
        case let .grantedCheckout(repositoryID, path): !granted.contains { $0.id == repositoryID && $0.checkout.path == path }
        case .clone: cloneIdentities[task.id] == nil
        case .checkout, .unsupported: false
        }
        if missing {
            cards.settle(task.id, as: .superseded)
            return .failure(.stale)
        }
        var updated = history
        remember(task.id, in: &updated)
        updated.deliveries[task.id] = .sent
        guard store(updated, durable: true) else { return .failure(.storage) }
        cards.settle(task.id, as: .answered(choice: "start"))
        recordDecision(
            id: task.id,
            kind: .task,
            workspaceID: nil,
            surfaceID: nil,
            workspaceTitle: task.repositoryName,
            surfaceTitle: nil,
            summary: task.title,
            outcome: String(localized: "global.decision.started", defaultValue: "Started"),
            resolvedBy: .companion
        )
        let github = cloneIdentities.removeValue(forKey: task.id)
        Task { await self.run(task, github: github, allowsTasks: allowsTasks) }
        return .snapshot(snapshot())
    }

    /// Opens a workspace on a new worktree, named for the task, and starts the provider Ultra uses there as a visible
    /// agent with the task prompt, under the owner's own settings. Its approvals reach the owner like any agent's. It
    /// reports starting, then success once the agent's hooks report it running, or failure with a card to try again.
    private func run(
        _ task: GlobalChatTaskProposal,
        github: GlobalChatTaskRepositories.GitHubRepository?,
        providerOverride: GlobalChatProvider? = nil,
        allowsTasks: @MainActor () -> Bool
    ) async {
        guard allowsTasks() else { return }
        let title = task.title
        let provider = providerOverride ?? history.provider
        postTaskMessage(String(localized: "global.task.starting", defaultValue: "Starting “\(title)”…"), reference: nil)
        var repository: MobileChatRepositoryConfiguration?
        var tree: CompanionWorktree?
        do {
            let granted = try await grantedRepository(for: task, github: github, allowsTasks: allowsTasks)
            guard allowsTasks() else { return }
            repository = granted
            let checkout = granted.checkout
            let branch = "programa-mobile/\(task.id.uuidString.lowercased())"
            let worktrees = StorageSettings.read().directory
            let prepared = try await Task.detached(priority: .userInitiated) {
                try CompanionTaskAccess.prepareWorktree(checkout: checkout, branch: branch, baseDirectory: worktrees, expected: nil)
            }.value
            tree = prepared
            // Task Access can change while git runs.
            guard allowsTasks(), MobileChatCompanionModel.shared.taskRepositories.contains(where: { $0.id == granted.id && $0.checkout.path == checkout.path }),
                  let promptFile = try? writeTaskPrompt("\(title)\n\n\(task.prompt)") else { throw TaskError.unavailable }
            defer { try? FileManager.default.removeItem(at: promptFile) }
            guard let line = GlobalChatTaskLaunch.line(provider: provider, promptFile: promptFile),
                  let opened = openTaskWorkspace(prepared, title: title, input: line) else { throw TaskError.unavailable }
            _ = UltronTaskQueueStore.shared.enqueueTask(
                id: task.id.uuidString,
                title: title,
                repository: granted.name,
                prompt: task.prompt,
                provider: provider.rawValue,
                workspaceId: opened.workspaceID.uuidString,
                surfaceId: opened.surfaceID?.uuidString,
                initialState: .working,
                statusDetail: "Started on \(granted.name)",
                links: ["workspaceId": opened.workspaceID.uuidString]
            )
            if await agentStarted(provider, workspaceID: opened.workspaceID, surfaceID: opened.surfaceID) {
                postTaskMessage(String(localized: "global.task.started", defaultValue: "Started “\(title)” in a new workspace on \(granted.name), with \(provider.title) working on it there. Its questions and approvals come to you like any other agent’s."), reference: opened.reference)
                return
            }
            _ = UltronTaskQueueStore.shared.transitionTask(
                id: task.id.uuidString,
                to: .failed,
                detail: "\(provider.title) did not report running within 60 seconds",
                source: "programa.ultron"
            )
            if await discardTaskWorkspace(opened.reference, tree: prepared) {
                postTaskMessage(String(localized: "global.task.timedOut", defaultValue: "“\(title)” didn’t start: \(provider.title) hadn’t reported running in its new workspace after 60 seconds, so I removed the workspace and its worktree. Press Start below to try again."), reference: nil)
            } else {
                postTaskMessage(String(localized: "global.task.timedOutOpen", defaultValue: "\(provider.title) hasn’t reported running in the workspace for “\(title)” after 60 seconds. Something is still running there, so I left it open for you to check. Press Start below to try again in a new workspace."), reference: opened.reference)
            }
            if allowsTasks() { offerRetry(task, repository: granted, github: github) }
        } catch TaskError.reported {
            return
        } catch {
            if let tree { _ = await discardTaskWorkspace(nil, tree: tree) }
            guard allowsTasks() else { return }
            postTaskMessage(String(localized: "global.task.openFailed", defaultValue: "I couldn’t start “\(title)”. Check Task Access in Settings > Integrations, then press Start below to try again."), reference: nil)
            offerRetry(task, repository: repository, github: github)
        }
    }

    /// Whether the new terminal's hooks report `provider`'s process running there within 60 seconds.
    private func agentStarted(_ provider: GlobalChatProvider, workspaceID: UUID, surfaceID: UUID?) async -> Bool {
        guard let surfaceID else { return false }
        for _ in 0..<60 {
            if workspaces.agentBinding(workspaceID: workspaceID, surfaceID: surfaceID)?.provider == provider { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return workspaces.agentBinding(workspaceID: workspaceID, surfaceID: surfaceID)?.provider == provider
    }

    /// Closes the task's workspace when nothing runs in it, then removes its worktree. False, leaving both, when the
    /// workspace can't close quietly or git keeps the worktree (for example, it holds changes).
    private func discardTaskWorkspace(_ reference: UUID?, tree: CompanionWorktree) async -> Bool {
        if let reference, let delegate = AppDelegate.shared {
            for summary in delegate.listMainWindowSummaries() {
                guard let manager = delegate.tabManagerFor(windowId: summary.windowId),
                      let workspace = manager.tabs.first(where: { $0.referenceID == reference }) else { continue }
                guard manager.tabs.count > 1, manager.canCloseWorkspace(workspace), !workspace.needsConfirmClose() else { return false }
                manager.closeWorkspace(workspace)
                guard !manager.tabs.contains(where: { $0.id == workspace.id }) else { return false }
            }
        }
        let outcome = await Task.detached(priority: .utility) {
            GitWorktreeManager.remove(repoRoot: tree.root, path: tree.url.path, force: false)
        }.value
        switch outcome {
        case .success, .worktreeNotFound: return true
        case .worktreeDirty, .gitCommandFailed: return false
        }
    }

    /// A new card with the same title and prompt. A repository granted on the way is offered as that grant, so pressing
    /// Start doesn't clone it again.
    private func offerRetry(
        _ task: GlobalChatTaskProposal, repository: MobileChatRepositoryConfiguration?,
        github: GlobalChatTaskRepositories.GitHubRepository?
    ) {
        let source = repository.map { Self.grantedSource($0, among: MobileChatCompanionModel.shared.taskRepositories) } ?? task.source
        let retry = GlobalChatTaskProposal(
            id: UUID(), source: source, repositoryName: repository?.name ?? task.repositoryName, title: task.title, prompt: task.prompt
        )
        if case .clone = source, let github { cloneIdentities[retry.id] = github }
        cards.add(.task(retry), id: retry.id)
    }

    /// The prompt goes in a private file the agent's shell reads, so the shell never parses it.
    func writeTaskPrompt(_ prompt: String) throws -> URL {
        let folder = directory.appendingPathComponent("Tasks", isDirectory: true)
        try Self.prepareStorage(folder)
        let file = folder.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: Data(prompt.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw StorageError.unsafe
        }
        return file
    }

    /// Opened in the background like a socket-created workspace: not selected, so it takes no focus, with its terminal
    /// started at once so the agent launches.
    private func openTaskWorkspace(
        _ tree: CompanionWorktree, title: String, input: String
    ) -> (workspaceID: UUID, surfaceID: UUID?, reference: UUID)? {
        guard let delegate = AppDelegate.shared else { return nil }
        let manager = delegate.listMainWindowSummaries().sorted { first, second in
            if first.isKeyWindow != second.isKeyWindow { return first.isKeyWindow }
            if first.isVisible != second.isVisible { return first.isVisible }
            return first.windowId.uuidString < second.windowId.uuidString
        }.lazy.compactMap { delegate.tabManagerFor(windowId: $0.windowId) }.first
        guard let workspace = manager?.addWorktreeWorkspace(
            path: tree.url.path, branch: tree.branch, repoRoot: tree.root, select: false, eagerLoadTerminal: true,
            initialTerminalInput: input
        ) else { return nil }
        workspace.setCustomTitle(title)
        return (workspace.id, workspace.focusedTerminalPanel?.id, workspace.referenceID)
    }

    /// The Task Access grant the task starts in. An ungranted checkout is found or cloned first, then granted the way
    /// Settings grants one. Throws `TaskError.reported` after posting why it couldn't.
    private func grantedRepository(
        for task: GlobalChatTaskProposal, github: GlobalChatTaskRepositories.GitHubRepository?,
        allowsTasks: @MainActor () -> Bool
    ) async throws -> MobileChatRepositoryConfiguration {
        let model = MobileChatCompanionModel.shared
        let title = task.title
        let checkout: URL
        var cloned: GlobalChatTaskRepositories.ClonedCheckout?
        switch task.source {
        case let .granted(repositoryID):
            guard let repository = model.taskRepositories.first(where: { $0.id == repositoryID }) else {
                throw TaskError.unavailable
            }
            return repository
        case let .grantedCheckout(repositoryID, path):
            guard let repository = model.taskRepositories.first(where: { $0.id == repositoryID && $0.checkout.path == path }) else {
                throw TaskError.unavailable
            }
            return repository
        case let .checkout(path):
            // The checkout must still resolve to the exact folder the card showed.
            guard let found = await Task.detached(priority: .userInitiated, operation: {
                GlobalChatTaskRepositories.checkout(atPath: path)
            }).value, found.path == path else {
                postTaskMessage(String(localized: "global.task.checkoutMissing", defaultValue: "I couldn’t find a Git checkout at \(path), so “\(title)” didn’t start."), reference: nil)
                throw TaskError.reported
            }
            checkout = found
        case .unsupported:
            throw TaskError.unavailable
        case let .clone(slug, destination, _, _):
            // Clones only into the folder the card showed; a checkout that appeared elsewhere since is not used.
            let target = URL(fileURLWithPath: destination, isDirectory: true)
            let shown = (destination as NSString).abbreviatingWithTildeInPath
            // The repository must still be the one the card showed, on github.com.
            let current = await Task.detached(priority: .userInitiated, operation: {
                GlobalChatTaskRepositories.githubRepository(slug)
            }).value
            guard allowsTasks() else { throw TaskError.reported }
            guard let github, let current, current == github else {
                postTaskMessage(String(localized: "global.task.cloneChanged", defaultValue: "\(slug) changed on GitHub after I showed its card, or I couldn’t check it, so “\(title)” didn’t start. Ask me again to see it as it is now."), reference: nil)
                throw TaskError.reported
            }
            if let refusal = model.taskGrantRefusal(target) {
                reportGrantRefusal(refusal, name: target.lastPathComponent, title: title)
                throw TaskError.reported
            }
            postTaskMessage(String(localized: "global.task.cloning", defaultValue: "Cloning \(slug) into \(shown) for “\(title)”…"), reference: nil)
            let result = await Task.detached(priority: .userInitiated, operation: {
                GlobalChatTaskRepositories.clone(slug, to: target)
            }).value
            switch result {
            case let .success(clone):
                checkout = clone.url
                cloned = clone
            case .failure(.destinationTaken):
                postTaskMessage(String(localized: "global.task.cloneTaken", defaultValue: "I didn’t clone \(slug) because \(shown) is no longer free, so “\(title)” didn’t start. Ask me again for a new folder."), reference: nil)
                throw TaskError.reported
            case let .failure(.failed(detail)):
                let lead = String(localized: "global.task.cloneFailed", defaultValue: "I couldn’t clone \(slug) into \(shown), so “\(title)” didn’t start.")
                postTaskMessage(detail.isEmpty ? lead : "\(lead)\n\n\(detail)", reference: nil)
                throw TaskError.reported
            }
        }
        guard allowsTasks() else {
            if let cloned { await Task.detached(priority: .userInitiated) { cloned.remove() }.value }
            throw TaskError.reported
        }
        let grant = await model.grantTaskRepository(checkout)
        if case let .granted(repository) = grant { return repository }
        // A clone made for this task is removed when it can't be granted, so nothing is left behind.
        if let cloned { await Task.detached(priority: .userInitiated) { cloned.remove() }.value }
        guard case let .refused(refusal) = grant else { throw TaskError.unavailable }
        reportGrantRefusal(refusal, name: checkout.lastPathComponent, title: title)
        throw TaskError.reported
    }

    private func reportGrantRefusal(_ refusal: MobileChatCompanionModel.TaskGrantRefusal, name: String, title: String) {
        switch refusal {
        case .busy:
            postTaskMessage(String(localized: "global.task.grantBusy", defaultValue: "I couldn’t add \(name) to Task Access while it’s being changed, so “\(title)” didn’t start. Ask me again in a moment."), reference: nil)
        case .full:
            let limit = CompanionTaskAccess.maximumWorkspaceRepositories
            postTaskMessage(String(localized: "global.task.grantFull", defaultValue: "Task Access already has \(limit) repositories, so I couldn’t add \(name) and “\(title)” didn’t start. Remove repositories under Settings > Integrations > Task Access, then ask me again."), reference: nil)
        case .noPrimary:
            postTaskMessage(String(localized: "global.task.grantNoPrimary", defaultValue: "I couldn’t add \(name) to Task Access because it has no primary repository yet, so “\(title)” didn’t start. Choose one under Settings > Integrations > Task Access, then ask me again."), reference: nil)
        case .invalid:
            postTaskMessage(String(localized: "global.task.unavailable", defaultValue: "I couldn’t start “\(title)”. Check Task Access in Settings > Integrations."), reference: nil)
        }
    }

    private func postTaskMessage(_ text: String, reference: UUID?) {
        let target = reference.flatMap(Self.taskTarget)
        var updated = history
        updated.messages.append(GlobalChatMessage(
            id: UUID(), role: .assistant, text: Self.bounded(text, bytes: 8_000), date: Date(),
            workspaceID: target?.workspaceID, surfaceID: target?.surfaceID
        ))
        if !store(updated), case .idle = turn { storage.saveFailed() }
    }

    /// Jobs name their workspace by `referenceID`; chat messages link by `Workspace.id`.
    private static func taskTarget(_ reference: UUID) -> (workspaceID: UUID, surfaceID: UUID?)? {
        guard let delegate = AppDelegate.shared else { return nil }
        for summary in delegate.listMainWindowSummaries() {
            guard let workspace = delegate.tabManagerFor(windowId: summary.windowId)?.tabs
                .first(where: { $0.referenceID == reference }) else { continue }
            let surface = TerminalController.shared.orderedPanels(in: workspace).first { $0 is TerminalPanel }
            return (workspace.id, surface?.id)
        }
        return nil
    }

    /// The task card is the owner's only view of what will run, so provider text must not be able to
    /// hide part of itself. Agents' ask cards use the same check.
    nonisolated static func hidesText(_ scalar: Unicode.Scalar) -> Bool { scalar.hidesText }

    /// Rejects padding that would push part of the prompt out of view on the card: more than 80 lines,
    /// more than two blank lines in a row, or long runs of horizontal whitespace.
    nonisolated static func showsWhole(_ prompt: String) -> Bool {
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count <= 80 else { return false }
        var blanks = 0
        for line in lines {
            if line.allSatisfy(\.isWhitespace) { blanks += 1 } else { blanks = 0 }
            if blanks > 2 { return false }
            var run = 0
            for character in line {
                run = character.isWhitespace ? run + 1 : 0
                if run > 24 { return false }
            }
        }
        return true
    }

    /// Runs git and gh for a repository outside Task Access, so callers keep it off the main actor.
    /// `ownerWords` is the owner's message for this turn without any attached terminal output.
    private nonisolated static func proposal(
        _ task: ProviderAnswer.ProposedTask, repositories: [MobileChatRepositoryConfiguration], ownerWords: String,
        deadline: GlobalChatTaskRepositories.Deadline
    ) -> (proposal: GlobalChatTaskProposal, github: GlobalChatTaskRepositories.GitHubRepository?)? {
        guard let title = task.title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title.utf8.count <= 240, title.unicodeScalars.first != "/",
              !title.unicodeScalars.contains(where: hidesText), !title.contains("\n"),
              let prompt = task.prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty, prompt.utf8.count <= 4 * 1024, prompt.unicodeScalars.first != "/",
              !prompt.unicodeScalars.contains(where: { hidesText($0) && $0 != "\n" && $0 != "\t" }),
              showsWhole(prompt),
              let repository = source(of: task, repositories: repositories, ownerWords: ownerWords, deadline: deadline)
        else { return nil }
        // The card shows the name and any path verbatim, so neither may hide part of itself either.
        let shownPath: String = switch repository.source {
        case let .checkout(path), let .grantedCheckout(_, path): path
        case let .clone(_, destination, _, _): destination
        case .granted, .unsupported: ""
        }
        guard !repository.name.isEmpty, !repository.name.unicodeScalars.contains(where: hidesText),
              !shownPath.unicodeScalars.contains(where: hidesText) else { return nil }
        let proposal = GlobalChatTaskProposal(id: UUID(), source: repository.source, repositoryName: repository.name, title: title, prompt: prompt)
        return (proposal, repository.github)
    }

    /// A catalog id wins over `repository`. A path or slug that turns out to be a granted checkout becomes that grant;
    /// a slug with a checkout on the Mac becomes the checkout, so the card names the folder that will be used.
    private nonisolated static func source(
        of task: ProviderAnswer.ProposedTask, repositories: [MobileChatRepositoryConfiguration], ownerWords: String,
        deadline: GlobalChatTaskRepositories.Deadline
    ) -> (source: GlobalChatTaskProposal.Source, name: String, github: GlobalChatTaskRepositories.GitHubRepository?)? {
        if let id = task.repositoryID {
            return repositories.first { $0.id == id }.map { (grantedSource($0, among: repositories), $0.name, nil) }
        }
        guard let raw = task.repository?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.utf8.count <= 1_024, !raw.unicodeScalars.contains(where: hidesText) else { return nil }
        let checkout: URL
        if raw.hasPrefix("/") {
            guard let found = GlobalChatTaskRepositories.checkout(atPath: raw, deadline: deadline) else { return nil }
            checkout = found
        } else {
            guard let github = GlobalChatTaskRepositories.githubRepository(raw, deadline: deadline) else { return nil }
            let slug = github.nameWithOwner
            switch GlobalChatTaskRepositories.checkout(forSlug: slug, candidates: repositories.map(\.checkout), deadline: deadline) {
            case let .found(found):
                checkout = found
            case .incomplete:
                // The search stopped early, so a checkout may exist; proposing a clone could duplicate it.
                return nil
            case .notFound:
                // A clone must be of a repository the owner named this turn, so text the provider read can't pick one.
                guard ownerNamed(raw, in: ownerWords) || ownerNamed(slug, in: ownerWords),
                      let visibility = GlobalChatTaskProposal.Visibility(rawValue: github.visibility),
                      let destination = GlobalChatTaskRepositories.cloneDestination(for: slug),
                      runnerAccepts(destination) else { return nil }
                return (.clone(slug: slug, destination: destination.path, isFork: github.isFork, visibility: visibility), slug, github)
            }
        }
        if let granted = repositories.first(where: { $0.checkout.path == checkout.path }) {
            return (grantedSource(granted, among: repositories), granted.name, nil)
        }
        guard runnerAccepts(checkout) else { return nil }
        return (.checkout(path: checkout.path), checkout.lastPathComponent, nil)
    }

    /// Whether the jobs runner would accept `checkout` as a repository (its folder name, for one), so a card never
    /// offers a checkout that Task Access would then refuse.
    private nonisolated static func runnerAccepts(_ checkout: URL) -> Bool {
        let repository = MobileChatRepositoryConfiguration(id: UUID(), name: checkout.lastPathComponent, checkout: checkout)
        return (try? CompanionTaskAccess.validatedRepositories([repository])) != nil
    }

    /// The card shows a granted repository's path when its name alone could mislead: Ultra granted it rather than
    /// the owner, or another granted repository has the same name.
    private nonisolated static func grantedSource(
        _ repository: MobileChatRepositoryConfiguration, among repositories: [MobileChatRepositoryConfiguration]
    ) -> GlobalChatTaskProposal.Source {
        let sharesName = repositories.contains { $0.id != repository.id && $0.name == repository.name }
        return repository.grantedByUltra || sharesName
            ? .grantedCheckout(repositoryID: repository.id, path: repository.checkout.path)
            : .granted(repositoryID: repository.id)
    }

    /// Whether `words` names `slug`, ignoring case: as a standalone `owner/name` token, or as a URL whose host is
    /// exactly `github.com` or `www.github.com` and whose path starts with it. A path or a URL on another host never
    /// counts.
    private nonisolated static func ownerNamed(_ slug: String, in words: String) -> Bool {
        let needle = slug.lowercased()
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;\"'`()[]{}<>"))
        for raw in words.lowercased().components(separatedBy: separators) {
            var token = Substring(raw)
            while let last = token.last, ".:!?".contains(last) { token = token.dropLast() }
            if token.hasSuffix(".git") { token = token.dropLast(4) }
            if token == needle { return true }
            let link = token.contains("://") ? String(token) : "https://\(token)"
            guard let url = URL(string: link), url.scheme == "https" || url.scheme == "http",
                  let host = url.host, host == "github.com" || host == "www.github.com" else { continue }
            let path = url.path.split(separator: "/")
            guard path.count >= 2 else { continue }
            var name = path[1]
            if name.hasSuffix(".git") { name = name.dropLast(4) }
            if "\(path[0])/\(name)" == needle { return true }
        }
        return false
    }

    /// A notice is posted as Ultra's reply; a new issue case would break older iPhones decoding the snapshot.
    private func fail(_ id: UUID, issue: GlobalChatIssue?, notice: String? = nil) {
        guard isRunning(id) else { return }
        var updated = history
        updated.interruptedTurn = nil
        if let notice {
            updated.messages.append(GlobalChatMessage(id: UUID(), role: .assistant, text: notice, date: Date(), provider: history.provider))
        }
        if !store(updated) { storage.saveFailed() }
        turn = .idle(issue)
    }

    private func updateEvents() {
        let fresh = workspaces.events().filter { $0.id > lastRuntimeEvent }
        guard let last = fresh.last else { return }
        var updated = history
        var sequence = updated.events.last?.id ?? updated.seenThrough
        for event in fresh {
            sequence += 1
            updated.events.append(GlobalChatEvent(
                id: sequence, kind: event.kind, date: event.date, workspaceID: event.workspaceID,
                surfaceID: event.surfaceID, workspaceTitle: event.workspaceTitle,
                surfaceTitle: event.surfaceTitle, text: event.text
            ))
        }
        if store(updated) { lastRuntimeEvent = last.id }
    }

    private func snapshot() -> GlobalChatSnapshot {
        let busy: Bool
        let issue: GlobalChatIssue?
        let runningTurn: UUID?
        switch turn {
        case .idle(let current): busy = false; issue = storage.issue ?? current; runningTurn = nil
        case let .running(id, stop): busy = true; issue = storage.issue; runningTurn = stop == nil ? nil : id
        case .stopping: busy = true; issue = storage.issue; runningTurn = nil
        }
        let current = workspaces.snapshot()
        let stateSnapshot = UltronStateSnapshotBuilder.build(from: current, turnTraces: Self.recentTurnTraces())
        UltronStateSnapshotStore.shared.persistIfChanged(stateSnapshot)
        cards.reconcile(current)
        GlobalChatUsageLimits.shared.reconcile(current)
        let transcript = Self.transcript(Self.mergingReplies(storage.pendingReplies, into: history).messages, after: history.clearedThrough)
        return GlobalChatSnapshot(
            messages: transcript.messages, hasEarlier: transcript.hasEarlier,
            workspaces: current, events: Array(history.events.suffix(Self.eventWindow)),
            seenThrough: history.seenThrough, seenIDs: history.seenIDs ?? [], provider: history.provider,
            providerChoice: history.providerChosen, providerRevision: history.providerRevision,
            persona: persona, identity: .stored(),
            busy: busy, pendingAction: cards.pendingFollowUp, issue: issue, usageLimits: GlobalChatUsageLimits.shared.actions,
            pendingTask: cards.pendingTask, runningTurn: runningTurn, cards: Self.cards(cards.all, clearedAt: history.clearedAt),
            supportsPick: true, supportsClear: true, supportsDiff: true, supportsDiffActions: true, supportsInput: true,
            supportsPush: true, supportsLiveTerminal: true, supportsDirectTaskLaunch: true,
            allowsTerminalControl: MobileChatCompanionModel.shared.controlWorkspaces,
            clearedThrough: history.clearedThrough,
            digest: stateSnapshot.digest,
            resolvedDecisions: GlobalChatDecisionHistoryStore.shared.recent(limit: 30),
            supportsArtifacts: true,
            artifacts: publishedArtifacts(for: current)
        )
    }

    private static func recentTurnTraces() -> [UltronTurnTrace] {
        guard !SessionMachineryGate.isUnitTesting else { return [] }
        return UltronTurnTraceStore.shared.recent(limit: 50)
    }

    /// Scans `.programa/recaps/` across open workspace directories for versioned published artifacts.
    /// Skips directories without `.programa/recaps/` to keep snapshot generation lightweight.
    func publishedArtifacts(for current: [GlobalChatWorkspace]) -> [GlobalChatArtifactSummary] {
        var seenRoots = Set<String>()
        var results: [GlobalChatArtifactSummary] = []
        let fm = FileManager.default
        for workspace in current {
            guard let surface = workspace.surfaces.first(where: { $0.provider != nil }) ?? workspace.surfaces.first,
                  let directory = workspaces.diffDirectory(workspaceID: workspace.id, surfaceID: surface.id) else {
                continue
            }
            let repoRootPath = ReviewDiffProber.repositoryRoot(directory: directory) ?? directory
            guard seenRoots.insert(repoRootPath).inserted else { continue }
            let repoRootURL = URL(fileURLWithPath: repoRootPath, isDirectory: true)
            let recapsDir = repoRootURL
                .appendingPathComponent(".programa", isDirectory: true)
                .appendingPathComponent("recaps", isDirectory: true)
            guard fm.fileExists(atPath: recapsDir.path) else { continue }
            let manifests = UltronArtifactStore.list(repoRoot: repoRootURL)
            for manifest in manifests {
                results.append(GlobalChatArtifactSummary(
                    workspaceID: workspace.id,
                    surfaceID: surface.id,
                    workspaceTitle: workspace.title,
                    slug: manifest.slug,
                    title: manifest.title,
                    latestVersion: manifest.latestVersion,
                    versions: manifest.versions.map(\.version),
                    summary: manifest.versions.last?.summary,
                    updatedAt: manifest.updatedAt
                ))
            }
            if results.count >= 16 { break }
        }
        return Array(results.sorted { $0.updatedAt > $1.updatedAt }.prefix(16))
    }

    /// Callers about to send keys or launch work require proof of the write before the side effect.
    /// A completed reply is already in memory and can wait for the serial writer without blocking the UI.
    private func store(_ state: History, completing previous: History? = nil, durable: Bool = false) -> Bool {
        // History unreadable at launch is still on disk; any save would replace it with an empty conversation.
        guard !storage.gatesRequests else { return false }
        var updated = state
        if firstUnconfirmedTurn == nil { firstUnconfirmedTurn = previous?.interruptedTurn }
        let protectedTurn = firstUnconfirmedTurn ?? updated.interruptedTurn
        if updated.messages.count > Self.maximumRetainedMessages {
            let cut = updated.messages.count - Self.maximumRetainedMessages
            let protected = updated.messages.firstIndex { $0.id == protectedTurn } ?? cut
            // If disk writes stall, refuse new messages before they displace an unsaved reply.
            // A provider already in progress may still finish its reply and accompanying note.
            if cut > protected, previous == nil, updated.messages.count > history.messages.count {
                storage.saveFailed()
                enqueueSnapshot(history, protecting: firstUnconfirmedTurn)
                return false
            }
            updated.messages.removeFirst(min(cut, protected))
            if let mark = updated.clearedThrough, !updated.messages.contains(where: { $0.id == mark }) {
                updated.clearedThrough = nil
            }
        }
        updated.events = Array(updated.events.suffix(200))
        updated.operations = Array(updated.operations.suffix(1_024))
        let retained = Set(updated.operations)
        updated.deliveries = updated.deliveries.filter { retained.contains($0.key) }
        if durable {
            writeGeneration &+= 1
            var dropped = Set<UUID>()
            guard let saved = Self.persist(updated, completing: previous, storage: &storage, write: {
                dropped = try historyWriter.writeSynchronously($0, protecting: protectedTurn)
            }) else {
                storage.saveFailed()
                return false
            }
            firstUnconfirmedTurn = nil
            history = Self.dropping(dropped, from: saved)
            return true
        }
        // Unsaved replies stay in memory, so every later save carries them until one reaches disk.
        let merged = Self.mergingPending(storage.pendingTurns, into: updated)
        history = merged
        enqueueSnapshot(merged, protecting: protectedTurn)
        return true
    }

    private func enqueueSnapshot(_ snapshot: History, protecting turn: UUID?) {
        writeGeneration &+= 1
        historyWriter.enqueue(snapshot, generation: writeGeneration, protecting: turn) { [weak self] generation, dropped in
            Task { @MainActor [weak self] in self?.finishWrite(generation, dropped: dropped) }
        }
    }

    private func finishWrite(_ generation: UInt64, dropped: Set<UUID>?) {
        guard generation == writeGeneration else { return }
        guard let dropped else {
            storage.saveFailed()
            return
        }
        firstUnconfirmedTurn = nil
        if !dropped.isEmpty { history = Self.dropping(dropped, from: history) }
        storage.saveSucceeded()
    }

    /// Finishes queued writes before the app quits, giving unsaved replies one more attempt.
    private func flushHistory() {
        if !storage.pendingTurns.isEmpty { _ = store(history, durable: true) }
        historyWriter.flush()
    }

    nonisolated static func persist(
        _ history: History, completing previous: History? = nil,
        storage: inout GlobalChatStorageHealth, write: (History) throws -> Void
    ) -> History? {
        let pending = storage.pendingTurns
        let updated = mergingPending(pending, into: history)
        do {
            do {
                try write(updated)
                storage.saveSucceeded()
                return updated
            } catch StorageError.archiveRequired where !pending.isEmpty {
                var withoutPending = history
                if let mark = history.clearedThrough, !history.messages.contains(where: { $0.id == mark }),
                   updated.messages.contains(where: { $0.id == mark }) {
                    withoutPending.clearedThrough = history.messages.last?.id
                }
                try write(withoutPending)
                return withoutPending
            }
        } catch {
            if let previous, let id = previous.interruptedTurn {
                storage.saveFailed(retaining: .init(
                    id: id, messages: Array(history.messages.dropFirst(previous.messages.count)),
                    previousSessionID: previous.sessionID, previousProviderRevision: previous.providerRevision,
                    sessionID: history.sessionID, provider: history.provider
                ))
            }
            return nil
        }
    }

    /// `history` with the unsaved replies, and the completion of their turn while that turn still owns the session.
    private nonisolated static func mergingPending(
        _ pending: [GlobalChatStorageHealth.PendingTurn], into history: History
    ) -> History {
        var updated = mergingReplies(pending.flatMap(\.messages), into: history)
        if let completed = pending.first(where: { $0.id == history.interruptedTurn }),
           history.sessionID == completed.previousSessionID,
           history.providerRevision == completed.previousProviderRevision {
            updated = answered(updated, by: completed.provider)
            updated.sessionID = completed.sessionID
            if updated.sessionID == nil {
                updated.frozenPrefix = nil
                updated.frozenPrefixHash = nil
            }
            updated.interruptedTurn = nil
            updated.handoff = ""
        }
        return updated
    }

    private nonisolated static func mergingReplies(_ replies: [GlobalChatMessage], into history: History) -> History {
        guard !replies.isEmpty else { return history }
        var updated = history
        var ids = Set(updated.messages.map(\.id))
        for reply in replies where ids.insert(reply.id).inserted {
            let index = updated.messages.lastIndex { $0.date <= reply.date }.map { $0 + 1 } ?? 0
            updated.messages.insert(reply, at: index)
        }
        return updated
    }

    private nonisolated static func dropping(_ ids: Set<UUID>, from history: History) -> History {
        var updated = history
        updated.messages.removeAll { ids.contains($0.id) }
        if let mark = updated.clearedThrough, ids.contains(mark) { updated.clearedThrough = nil }
        return updated
    }

    /// The newest history that encodes within `limit` bytes, leaving out the oldest messages first. The latest
    /// message, and everything from an unanswered turn on, is never left out: when those don't fit, the save fails.
    nonisolated static func encodedHistory(
        _ history: History, limit: Int = maximumHistoryBytes, protecting turn: UUID? = nil
    ) throws -> (data: Data, dropped: Set<UUID>) {
        let encoder = JSONEncoder()
        var kept = history
        var dropped = Set<UUID>()
        var data = try encoder.encode(kept)
        while data.count > limit {
            let protected = kept.messages.firstIndex { $0.id == turn || $0.id == kept.interruptedTurn } ?? kept.messages.count - 1
            var excess = data.count - limit
            var cut = 0
            while cut < protected, excess > 0 {
                excess -= try encoder.encode(kept.messages[cut]).count + 1
                cut += 1
            }
            guard cut > 0 else { throw StorageError.archiveRequired }
            let ids = Set(kept.messages.prefix(cut).map(\.id))
            dropped.formUnion(ids)
            kept = dropping(ids, from: kept)
            data = try encoder.encode(kept)
        }
        return (data, dropped)
    }

    private nonisolated static func writeHistoryToDisk(
        _ updated: History, directory: URL, historyFile: URL, protecting turn: UUID?
    ) throws -> Set<UUID> {
        try prepareStorage(directory)
        let (encoded, dropped) = try encodedHistory(updated, protecting: turn)
        let staged = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        guard FileManager.default.createFile(atPath: staged.path, contents: encoded, attributes: [.posixPermissions: 0o600]) else {
            throw StorageError.unsafe
        }
        if FileManager.default.fileExists(atPath: historyFile.path) {
            try validateHistoryFile(historyFile)
            _ = try FileManager.default.replaceItemAt(historyFile, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: historyFile)
        }
        return dropped
    }

    private nonisolated static func prepareStorage(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try validateStorage(directory, type: .typeDirectory)
    }

    private nonisolated static func validateHistoryFile(_ file: URL) throws {
        let attributes = try validateStorage(file, type: .typeRegular)
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= maximumHistoryBytes else {
            throw StorageError.archiveRequired
        }
    }

    @discardableResult
    private nonisolated static func validateStorage(_ url: URL, type: FileAttributeType) throws -> [FileAttributeKey: Any] {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == type,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else {
            throw StorageError.unsafe
        }
        return attributes
    }

    private func remember(_ id: UUID, in state: inout History) { state.operations.append(id) }

    /// The messages the owner can still see: those after `mark`, the last message Clear hid. A mark that is not in
    /// `messages` hides nothing.
    nonisolated static func shown(_ messages: [GlobalChatMessage], after mark: UUID?) -> ArraySlice<GlobalChatMessage> {
        guard let mark, let cut = messages.firstIndex(where: { $0.id == mark }) else { return messages[...] }
        return messages[(cut + 1)...]
    }

    nonisolated static func importing(
        _ imported: [GlobalChatMessage], into messages: [GlobalChatMessage], after mark: UUID?
    ) -> [GlobalChatMessage] {
        var insertionIndex = 0
        if let mark, let cut = messages.firstIndex(where: { $0.id == mark }) {
            insertionIndex = cut + 1
        }
        var updated = messages
        updated.insert(contentsOf: imported, at: insertionIndex)
        return updated
    }

    /// The history after Clear `id` ran at `now`, or nil when that Clear already ran. Messages, session and
    /// everything else stay as they are.
    nonisolated static func cleared(_ history: History, id: UUID, at now: Date) -> History? {
        guard !history.operations.contains(id) else { return nil }
        var updated = history
        updated.clearedThrough = history.messages.last?.id ?? history.clearedThrough
        updated.clearedAt = now
        updated.operations.append(id)
        return updated
    }

    /// The cards the owner can still see: every pending card, and each settled card newer than `clearedAt`.
    nonisolated static func cards(_ cards: [GlobalChatCard], clearedAt: Date?) -> [GlobalChatCard] {
        guard let clearedAt else { return cards }
        return cards.filter { $0.state.isPending || $0.date > clearedAt }
    }

    /// The newest page of what is shown, and whether shown messages remain above it.
    nonisolated static func transcript(
        _ messages: [GlobalChatMessage], after mark: UUID?
    ) -> (messages: [GlobalChatMessage], hasEarlier: Bool) {
        let visible = shown(messages, after: mark)
        let page = visibleMessages(visible)
        return (page, page.count < visible.count)
    }

    /// The page of shown messages before `id`, or nil when `id` is not in the conversation. A boundary at or before
    /// the mark has nothing earlier to show, which is an empty page rather than a failure.
    nonisolated static func earlier(than id: UUID, in messages: [GlobalChatMessage], after mark: UUID?) -> [GlobalChatMessage]? {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return nil }
        let visible = shown(messages, after: mark)
        return visibleMessages(visible[..<max(index, visible.startIndex)])
    }

    private nonisolated static func visibleMessages(_ messages: ArraySlice<GlobalChatMessage>) -> [GlobalChatMessage] {
        var bytes = 0
        return Array(messages.reversed().prefix(100).prefix { message in
            bytes += message.text.utf8.count
            return bytes <= 56_000
        }.reversed())
    }

    private static func parseAnswer(_ reply: String) -> ProviderAnswer? {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let unfenced = text.hasPrefix("```") ? String(text.split(separator: "\n").dropFirst().dropLast().joined(separator: "\n")) : text
        return try? JSONDecoder().decode(ProviderAnswer.self, from: Data(unfenced.utf8))
    }

    /// `text` in a code fence longer than any backtick run in it, so the text cannot close the fence.
    private static func fenced(_ text: String) -> String {
        UltronSessionPromptBuilder.fenced(text)
    }

    private nonisolated static func readImport(_ url: URL) -> [GlobalChatMessage] {
        let fileExtension = url.pathExtension.lowercased()
        let limit = fileExtension == "jsonl" ? 16_000_000 : 2_000_000
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize,
              size <= limit || fileExtension == "jsonl",
              let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let offset = max(0, size - limit)
        do {
            try handle.seek(toOffset: UInt64(offset))
            guard let bytes = try handle.read(upToCount: limit + 1), bytes.count <= limit else { return [] }
            let aligned = offset > 0 ? bytes.drop(while: { $0 != 10 }).dropFirst() : bytes[...]
            guard let text = String(data: aligned, encoding: .utf8) else { return [] }
            return importMessages(text, extension: fileExtension)
        } catch {
            return []
        }
    }

    private nonisolated static func importMessages(_ text: String, extension fileExtension: String) -> [GlobalChatMessage] {
        if fileExtension == "jsonl" {
            return text.split(separator: "\n").suffix(1_000).compactMap { line in
                guard let envelope = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
                let message = envelope["message"] as? [String: Any] ?? envelope["payload"] as? [String: Any] ?? [:]
                let name = message["role"] as? String ?? envelope["type"] as? String ?? ""
                guard let role = GlobalChatMessage.Role(rawValue: name), role != .activity else { return nil }
                let body = message["content"] as? String ?? (message["content"] as? [[String: Any]] ?? []).compactMap { item in
                    guard ["text", "input_text", "output_text"].contains(item["type"] as? String ?? "") else { return nil }
                    return item["text"] as? String
                }.joined(separator: "\n")
                guard !body.isEmpty else { return nil }
                let date = (envelope["timestamp"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
                return GlobalChatMessage(id: UUID(), role: role, text: bounded(body, bytes: 16_000), date: date)
            }
        }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return [] }
        let chunks = stride(from: 0, to: body.utf8.count, by: 12_000).map { index in
            String(decoding: body.utf8.dropFirst(index).prefix(12_000), as: UTF8.self)
        }
        return chunks.map { GlobalChatMessage(id: UUID(), role: .activity, text: $0, date: Date()) }
    }

    private nonisolated static func bounded(_ text: String, bytes: Int) -> String {
        String(decoding: text.utf8.prefix(bytes), as: UTF8.self)
    }
}

/// Finds, checks and clones repositories Ultra proposes outside Task Access. Every call runs git or gh
/// with a timeout, so callers stay off the main actor.
nonisolated enum GlobalChatTaskRepositories {
    enum CloneFailure: Error {
        /// The folder the card showed is no longer free, or the clone folder moved outside the home folder.
        case destinationTaken
        /// The end of gh's error output, so the owner sees why (a missing login, a network error).
        case failed(detail: String)
    }

    /// A checkout `clone` created. `remove()` deletes it only while the path is still that same directory.
    struct ClonedCheckout: Sendable {
        let url: URL
        fileprivate let device: dev_t
        fileprivate let inode: ino_t

        func remove() {
            var current = stat()
            guard lstat(url.path, &current) == 0, current.st_mode & S_IFMT == S_IFDIR,
                  current.st_dev == device, current.st_ino == inode else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// What `gh repo view` reports about a repository on github.com. `id` never changes for the life of a repository.
    struct GitHubRepository: Decodable, Equatable, Sendable {
        let id: String
        let nameWithOwner: String
        let isFork: Bool
        let visibility: String
    }

    /// When a search stops: at `date`, or once its task is cancelled (Stop).
    struct Deadline: Sendable {
        let date: Date
        static let none = Deadline(date: .distantFuture)
        static func after(_ seconds: TimeInterval) -> Deadline { Deadline(date: Date(timeIntervalSinceNow: seconds)) }
        var passed: Bool { Task.isCancelled || Date() >= date }
        /// `limit`, cut to the time left, so a process started near the deadline ends with it.
        func timeout(_ limit: TimeInterval) -> TimeInterval { min(limit, max(0.1, date.timeIntervalSinceNow)) }
    }

    enum SearchResult {
        case found(URL)
        case notFound
        /// The search hit its deadline, was cancelled or reached `searchLimit` before it finished.
        case incomplete
    }

    /// The whole check before a card appears: gh, then the checkout search.
    static let discoveryLimit: TimeInterval = 10
    private static let probeTimeout: TimeInterval = 20
    private static let cloneTimeout: TimeInterval = 15 * 60
    private static let outputLimit = 256 * 1024
    /// Bounds the search under the clone folder; each checkout it reaches costs one git process.
    private static let searchLimit = 2_000

    private static var home: URL {
        FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
    }

    // SHORTCUT: clones always go to ~/Developer, which is also the only folder searched for an existing checkout.
    // ceiling: an owner who keeps repositories elsewhere gets a second clone there. upgrade: add a clone folder
    // setting under Task Access when an owner asks for one.
    /// `~/Developer` with symlinks resolved, or nil when it resolves somewhere `isCandidate` rejects.
    private static func cloneFolder() -> URL? {
        let folder = home.appendingPathComponent("Developer", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        return isCandidate(folder) ? folder : nil
    }

    /// Under the home folder, outside any hidden folder (such as `~/.claude`, `~/.config` or an agent's
    /// `.claude/worktrees`) and outside Programa's worktrees folder. `url` has its symlinks resolved.
    private static func isCandidate(_ url: URL) -> Bool {
        let worktrees = URL(fileURLWithPath: (StorageSettings.read().directory as NSString).expandingTildeInPath, isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path
        return url.path.hasPrefix(home.path + "/")
            && !url.path.dropFirst(home.path.count + 1).split(separator: "/").contains(where: { $0.hasPrefix(".") })
            && url.path != worktrees && !url.path.hasPrefix(worktrees + "/")
    }

    /// The checkout at `path` when it is a directory under the home folder and the top of its own Git work tree.
    /// Like Settings' Use Open Workspaces, it leaves out Programa's worktrees: the configured worktrees folder and
    /// `programa-mobile/` branches. It also leaves out anything under a hidden folder, such as `~/.claude`,
    /// `~/.config` or an agent's `.claude/worktrees`.
    static func checkout(atPath path: String, deadline: Deadline = .none) -> URL? {
        guard path.hasPrefix("/"), !deadline.passed else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard isCandidate(url),
              FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let top = GitWorktreeManager.resolveRepoRoot(from: url.path),
              URL(fileURLWithPath: top, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path == url.path,
              let entry = GitWorktreeManager.worktreeEntry(atPath: url.path, repoRoot: url.path),
              entry.branch?.hasPrefix("programa-mobile/") != true
        else { return nil }
        return url
    }

    /// The repository github.com names `slug`, when the owner's gh login can see it. Its `nameWithOwner` is
    /// canonical. The host is explicit, so a gh default host or `GH_HOST` can't point it at another server.
    static func githubRepository(_ slug: String, deadline: Deadline = .none) -> GitHubRepository? {
        guard isSlug(slug), !deadline.passed else { return nil }
        let result = run(
            "gh", ["repo", "view", "github.com/\(slug)", "--json", "id,nameWithOwner,visibility,isFork"],
            in: home, timeout: deadline.timeout(probeTimeout)
        )
        guard result.outcome == .exited, result.exitStatus == 0, let stdout = result.stdout,
              let repository = try? JSONDecoder().decode(GitHubRepository.self, from: Data(stdout.utf8)),
              isSlug(repository.nameWithOwner) else { return nil }
        return repository
    }

    /// A checkout whose `origin` is `slug`: one of `candidates` first, then one under the clone folder up to
    /// three levels deep. The search skips hidden folders and does not descend into checkouts.
    static func checkout(forSlug slug: String, candidates: [URL], deadline: Deadline) -> SearchResult {
        for candidate in candidates {
            guard !deadline.passed else { return .incomplete }
            if originMatches(candidate, slug, deadline: deadline) { return .found(candidate) }
        }
        guard let cloneFolder = cloneFolder() else { return .notFound }
        var level = [cloneFolder]
        var visited = 0
        for _ in 0..<3 {
            var next: [URL] = []
            for folder in level {
                guard !deadline.passed else { return .incomplete }
                let children = (try? FileManager.default.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
                )) ?? []
                for child in children {
                    visited += 1
                    guard visited <= searchLimit, !deadline.passed else { return .incomplete }
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
                    guard FileManager.default.fileExists(atPath: child.appendingPathComponent(".git").path) else {
                        next.append(child)
                        continue
                    }
                    if originMatches(child, slug, deadline: deadline), let checkout = checkout(atPath: child.path, deadline: deadline) {
                        return .found(checkout)
                    }
                }
            }
            level = next
        }
        return .notFound
    }

    /// `~/Developer/<name>`, or `~/Developer/<name>-<owner>` when that is taken; nil when both are.
    static func cloneDestination(for slug: String) -> URL? {
        guard isSlug(slug), let cloneFolder = cloneFolder() else { return nil }
        let parts = slug.split(separator: "/").map(String.init)
        return [parts[1], "\(parts[1])-\(parts[0])"]
            .map { cloneFolder.appendingPathComponent($0, isDirectory: true) }
            .first { (try? FileManager.default.attributesOfItem(atPath: $0.path)) == nil }
    }

    /// Clones into `destination`, the folder the card showed. The folder is created exclusively first, so a
    /// folder or link that appeared since the card was built is never cloned into or replaced.
    static func clone(_ slug: String, to destination: URL) -> Result<ClonedCheckout, CloneFailure> {
        let parent = destination.deletingLastPathComponent().standardizedFileURL
        guard isSlug(slug) else { return .failure(.failed(detail: "")) }
        if !FileManager.default.fileExists(atPath: parent.path) {
            do {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            } catch {
                return .failure(.failed(detail: error.localizedDescription))
            }
        }
        guard cloneFolder()?.path == parent.path else { return .failure(.destinationTaken) }
        var created = stat()
        guard mkdir(destination.path, 0o700) == 0 else {
            return .failure(errno == EEXIST ? .destinationTaken : .failed(detail: String(cString: strerror(errno))))
        }
        guard lstat(destination.path, &created) == 0 else { return .failure(.failed(detail: String(cString: strerror(errno)))) }
        let made = ClonedCheckout(url: destination, device: created.st_dev, inode: created.st_ino)
        let result = run("gh", ["repo", "clone", cloneURL(slug), destination.path], in: parent, timeout: cloneTimeout)
        guard !result.timedOut, result.exitStatus == 0, let checkout = checkout(atPath: destination.path),
              checkout.path == destination.path, originMatches(checkout, slug) else {
            made.remove()
            let output = (result.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = output.isEmpty ? (result.executionError ?? "") : output
            return .failure(.failed(detail: String(decoding: detail.utf8.suffix(600), as: UTF8.self)))
        }
        return .success(made)
    }

    /// A github.com URL for `slug` in the owner's gh `git_protocol`. A URL with a scheme pins the host, which a bare
    /// `owner/name` would leave to gh's default host.
    private static func cloneURL(_ slug: String) -> String {
        let result = run("gh", ["config", "get", "git_protocol", "-h", "github.com"], in: home, timeout: probeTimeout)
        let ssh = result.exitStatus == 0 && result.stdout?.trimmingCharacters(in: .whitespacesAndNewlines) == "ssh"
        return ssh ? "git@github.com:\(slug).git" : "https://github.com/\(slug).git"
    }

    /// `owner/name` with GitHub's characters. A leading `-` would read as a gh flag, and a name starting with `.`
    /// would escape the clone folder (`..`) or hide in it.
    static func isSlug(_ slug: String) -> Bool {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false)
        let owner = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        let name = owner.union(CharacterSet(charactersIn: "._"))
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, !slug.hasPrefix("-"),
              !parts[1].hasPrefix("."),
              parts[0].unicodeScalars.allSatisfy(owner.contains), parts[1].unicodeScalars.allSatisfy(name.contains) else {
            return false
        }
        return true
    }

    /// `get-url` applies `url.<base>.insteadOf` rewrites, so a checkout cloned through one still matches.
    private static func originMatches(_ checkout: URL, _ slug: String, deadline: Deadline = .none) -> Bool {
        let result = run(
            "git", CanonicalSubprocessRunner.automaticGitArguments(["remote", "get-url", "origin"]),
            in: checkout, timeout: deadline.timeout(probeTimeout)
        )
        guard result.outcome == .exited, result.exitStatus == 0,
              let url = result.stdout?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty,
              let origin = GitMetadataProber.githubRepositorySlugs(fromGitRemoteVOutput: "origin \(url) (fetch)").first
        else { return false }
        return origin.caseInsensitiveCompare(slug) == .orderedSame
    }

    private static func run(_ executable: String, _ arguments: [String], in directory: URL, timeout: TimeInterval) -> CanonicalSubprocessResult {
        CanonicalSubprocessRunner.run(
            executable: executable, arguments: arguments, currentDirectory: directory.path, timeout: timeout,
            stdoutLimit: outputLimit, stderrLimit: outputLimit,
            environmentOverrides: CanonicalSubprocessRunner.automaticGitEnvironment
        )
    }
}
