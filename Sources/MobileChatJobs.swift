import Darwin
import Foundation
import os

nonisolated struct MobileChatRepositoryConfiguration: Sendable {
    let id: UUID
    let name: String
    let checkout: URL
    /// A repository Ultra granted: a workspace-wide task from the iPhone leaves it out, and Ultra's task cards show
    /// its path.
    var grantedByUltra = false
}

/// Captured by queued work. A new grant never reactivates a request from a revoked enrollment.
nonisolated final class MobileChatTaskAccess: Sendable {
    let owner: String
    let grantID: UUID?
    private let active = OSAllocatedUnfairLock(initialState: true)

    init(owner: String, grantID: UUID? = UUID()) {
        self.owner = owner
        self.grantID = grantID
    }

    func permits(_ id: String) -> Bool {
        id == owner && active.withLock { $0 }
    }

    func revoke() { active.withLock { $0 = false } }
}

actor MobileChatJobs {
    private struct Record: Codable, Sendable {
        var job: MobileChatJob
        var messages: [MobileChatMessage]
        let peerID: String
        let checkout: URL
        let sessionID: UUID
        var worktree: URL?
        var attemptedClaude = false
        var workspaceGrants: [Grant]?
        var pendingGrantID: UUID?
    }

    private struct Grant: Codable, Equatable, Sendable {
        let id: UUID
        let checkout: URL
    }

    private enum JobError: Error {
        case invalidConfiguration, worktreeUnavailable, workerDidNotLaunch, workerFailed
    }

    private let directory: URL
    private var repositories: [MobileChatRepositoryConfiguration]
    private var claudeExecutable: URL
    private let worktreesDirectory: String
    private var records: [UUID: Record] = [:] {
        didSet { MobileChatChangeSignal.shared.note(.list) }
    }
    private var active: Set<UUID> = []
    private var access: MobileChatTaskAccess?

    private static let simultaneousJobs = 4
    static let maximumWorkspaceRepositories = 8
    private static let jobLimit = 64
    private static let messageLimit = 512
    private static let pageLimit = 24
    private static let outputLimit = 8 * 1024 * 1024
    private static let workerTimeout: TimeInterval = 10 * 60

    init(directory: URL, repositories: [MobileChatRepositoryConfiguration], claudeExecutable: URL) throws {
        guard directory.isFileURL else { throw JobError.invalidConfiguration }
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        self.repositories = try Self.validatedRepositories(repositories)
        self.claudeExecutable = try Self.validatedClaudeExecutable(claudeExecutable)
        worktreesDirectory = StorageSettings.read().directory
        try Self.prepareStorage(self.directory)
        let files = try FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 32 * 1024 * 1024 else {
                throw JobError.invalidConfiguration
            }
            var record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
            guard id == record.job.id, records.updateValue(record, forKey: id) == nil else {
                throw JobError.invalidConfiguration
            }
            if record.job.state == .running {
                record.job = Self.update(record.job, state: .interrupted)
                try Self.write(record, to: file)
                records[id] = record
            }
        }
    }

    func activate(_ grant: MobileChatTaskAccess, repositories: [MobileChatRepositoryConfiguration], executable: URL) throws {
        guard grant.permits(grant.owner) else { return }
        let checked = try Self.validatedRepositories(repositories)
        claudeExecutable = try Self.validatedClaudeExecutable(executable)
        // A same-phone regrant must not revive a prompt waiting for a worker slot.
        for var record in records.values where record.peerID == grant.owner && record.job.state == .queued &&
            record.pendingGrantID != grant.grantID {
            guard grant.permits(grant.owner) else { return }
            record.job = Self.update(record.job, state: .failed)
            try persist(record)
        }
        guard grant.permits(grant.owner) else { return }
        self.repositories = checked
        access = grant
        schedule()
    }

    /// The rules a repository list must meet for the runner. Task Access checks a list with this before saving it, so
    /// a saved list never stops the runner from opening.
    static func validatedRepositories(
        _ repositories: [MobileChatRepositoryConfiguration]
    ) throws -> [MobileChatRepositoryConfiguration] {
        guard !repositories.isEmpty, repositories.count <= maximumWorkspaceRepositories,
              Set(repositories.map(\.id)).count == repositories.count,
              repositories.allSatisfy({ $0.checkout.isFileURL && !$0.name.isEmpty && $0.name.utf8.count <= 160 }) else {
            throw JobError.invalidConfiguration
        }
        guard Set(repositories.map { $0.checkout.path }).count == repositories.count,
              repositories.allSatisfy({ $0.checkout.standardizedFileURL.resolvingSymlinksInPath().path == $0.checkout.path }) else {
            throw JobError.invalidConfiguration
        }
        return repositories
    }

    private func grants(for record: Record) -> [Grant]? {
        let grants = record.workspaceGrants ?? [Grant(id: record.job.repositoryID, checkout: record.checkout)]
        guard let first = grants.first, first.id == record.job.repositoryID, first.checkout.path == record.checkout.path,
              grants.count <= Self.maximumWorkspaceRepositories,
              Set(grants.map(\.id)).count == grants.count,
              grants.allSatisfy({ grant in
                  repositories.contains { $0.id == grant.id && $0.checkout.path == grant.checkout.path }
              }) else { return nil }
        return grants
    }

    func handle(_ request: MobileChatRequest, access grant: MobileChatTaskAccess) async -> MobileChatResponse {
        let peerID = grant.owner
        guard grant === access, grant.permits(peerID), !peerID.isEmpty, peerID.utf8.count <= 256 else {
            return .failure(.unauthorized)
        }
        switch request {
        case .pair, .global, .subscribe, .registerPush, .liveTerminal:
            return .failure(.invalidRequest)
        case .list:
            return .snapshot(MobileChatSnapshot(
                repositories: repositories.map { MobileChatRepository(id: $0.id, name: $0.name) },
                jobs: records.values.filter { $0.peerID == peerID && grants(for: $0) != nil }.map(\.job).sorted {
                    if $0.updatedAt == $1.updatedAt { return $0.id.uuidString < $1.id.uuidString }
                    return $0.updatedAt > $1.updatedAt
                },
                supportsWorkspaceTasks: true, supportsClosingWorkspaces: true
            ))
        case let .start(jobID, messageID, repositoryID, prompt):
            return start(jobID: jobID, messageID: messageID, repositoryID: repositoryID, prompt: prompt, peerID: peerID)
        case let .reply(jobID, messageID, prompt):
            return reply(jobID: jobID, messageID: messageID, prompt: prompt, peerID: peerID)
        case let .history(jobID, before):
            return history(jobID: jobID, before: before, peerID: peerID)
        case let .closeWorkspace(jobID, referenceID):
            return await closeWorkspace(jobID: jobID, referenceID: referenceID, peerID: peerID)
        }
    }

    private func start(jobID: UUID, messageID: UUID, repositoryID: UUID?, prompt: String, peerID: String) -> MobileChatResponse {
        guard let text = Self.promptText(prompt) else { return .failure(.invalidRequest) }
        if let record = records[jobID] {
            guard record.peerID == peerID, grants(for: record) != nil else { return .failure(.notFound) }
            let originalRepository = record.workspaceGrants == nil ? record.job.repositoryID : nil
            guard originalRepository == repositoryID,
                  let first = record.messages.first, first.id == messageID, first.text == text else {
                return .failure(.invalidRequest)
            }
            return .job(record.job)
        }
        let scope = repositoryID.map { id in repositories.filter { $0.id == id } } ?? repositories.filter { !$0.grantedByUltra }
        guard let repository = scope.first else {
            return .failure(.notFound)
        }
        guard records.count < Self.jobLimit else { return .failure(.storage) }
        let firstLine = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        let now = Date()
        let record = Record(
            job: MobileChatJob(
                id: jobID, repositoryID: repository.id, title: Self.bounded(firstLine, bytes: 160),
                state: .queued, updatedAt: now, workspaceReference: nil, workspaceScoped: repositoryID == nil ? true : nil
            ),
            messages: [MobileChatMessage(id: messageID, role: .user, text: text, createdAt: now)],
            peerID: peerID,
            checkout: repository.checkout,
            sessionID: UUID(),
            workspaceGrants: repositoryID == nil ? scope.map { Grant(id: $0.id, checkout: $0.checkout) } : nil
        )
        return accept(record)
    }

    private func reply(jobID: UUID, messageID: UUID, prompt: String, peerID: String) -> MobileChatResponse {
        guard let text = Self.promptText(prompt) else { return .failure(.invalidRequest) }
        guard var record = records[jobID], record.peerID == peerID, grants(for: record) != nil else { return .failure(.notFound) }
        if let existing = record.messages.first(where: { $0.id == messageID }) {
            return existing.role == .user && existing.text == text ? .job(record.job) : .failure(.invalidRequest)
        }
        // An interrupted worker can still be running after an unclean app exit.
        guard record.job.state != .interrupted else { return .failure(.unavailable) }
        guard record.job.state != .queued, !active.contains(jobID) else { return .failure(.busy) }
        guard record.messages.count + 2 <= Self.messageLimit else { return .failure(.storage) }
        record.job = Self.update(record.job, state: .queued)
        record.messages.append(MobileChatMessage(id: messageID, role: .user, text: text, createdAt: Date()))
        return accept(record)
    }

    private func accept(_ submitted: Record) -> MobileChatResponse {
        guard let access, access.permits(submitted.peerID) else { return .failure(.unauthorized) }
        var record = submitted
        record.pendingGrantID = access.grantID
        do {
            try persist(record)
            schedule()
            return .job(records[record.job.id]?.job ?? record.job)
        } catch {
            return .failure(.storage)
        }
    }

    private func closeWorkspace(jobID: UUID, referenceID: UUID, peerID: String) async -> MobileChatResponse {
        guard let access, access.permits(peerID), let record = records[jobID], record.peerID == peerID,
              grants(for: record) != nil, record.job.workspaceReference == referenceID, let worktree = record.worktree else {
            return .failure(.notFound)
        }
        guard record.job.state != .queued, record.job.state != .interrupted,
              active.insert(jobID).inserted else { return .failure(.busy) }
        defer {
            active.remove(jobID)
            schedule()
        }
        let branch = Self.branch(for: record, grantID: record.job.repositoryID)
        return await Self.closeWorkspace(reference: referenceID, worktree: worktree, branch: branch, access: access)
    }

    private func history(jobID: UUID, before: UUID?, peerID: String) -> MobileChatResponse {
        guard let record = records[jobID], record.peerID == peerID, grants(for: record) != nil else { return .failure(.notFound) }
        let end: Int
        if let before {
            guard let index = record.messages.firstIndex(where: { $0.id == before }) else { return .failure(.notFound) }
            end = index
        } else {
            end = record.messages.count
        }
        let encoder = JSONEncoder()
        var bytes = 4_096
        var start = end
        while start > 0, end - start < Self.pageLimit {
            guard let length = try? encoder.encode(record.messages[start - 1]).count else {
                return .failure(.storage)
            }
            if bytes + length + 1 > MobileChatWire.maximumResponseBytes { break }
            bytes += length + 1
            start -= 1
        }
        return .conversation(MobileChatConversation(
            job: record.job, messages: Array(record.messages[start..<end]), hasEarlier: start > 0
        ))
    }

    private func schedule() {
        guard let access, active.count < Self.simultaneousJobs else { return }
        let awaiting = records.values.filter {
            $0.job.state == .queued && $0.pendingGrantID == access.grantID &&
                access.permits($0.peerID) && grants(for: $0) != nil
        }.sorted { $0.job.updatedAt < $1.job.updatedAt }
        for var record in awaiting.prefix(Self.simultaneousJobs - active.count) {
            let id = record.job.id
            record.job = Self.update(record.job, state: .running)
            do {
                try persist(record)
            } catch {
                records[id]?.job = Self.update(record.job, state: .failed)
                continue
            }
            active.insert(id)
            Task { await self.run(jobID: id, access: access) }
        }
    }

    private func run(jobID: UUID, access: MobileChatTaskAccess) async {
        defer {
            active.remove(jobID)
            schedule()
        }
        guard var record = records[jobID], let prompt = record.messages.last?.text else { return }
        let resume = record.attemptedClaude
        do {
            guard access.permits(record.peerID), let scope = grants(for: record), let primary = scope.first else { throw JobError.invalidConfiguration }
            let sessionID = record.sessionID
            let branch = Self.branch(for: record)
            let worktrees = worktreesDirectory
            let directory = directory
            let expected = record.worktree
            let workspaceScoped = record.workspaceGrants != nil
            let owner = record.peerID
            let trees = try await Self.blocking {
                guard access.permits(owner) else { throw JobError.invalidConfiguration }
                if workspaceScoped && scope.count > 1 {
                    return try Self.prepareWorkspaceTrees(scope, branch: branch, directory: directory, expected: expected)
                }
                return [try Self.prepareWorktree(checkout: primary.checkout, branch: branch, baseDirectory: worktrees, expected: expected)]
            }
            guard access.permits(owner), let tree = trees.first, grants(for: record) == scope else { throw JobError.invalidConfiguration }
            let reference = await Self.openWorkspace(tree, reference: record.job.workspaceReference, title: record.job.title, access: access)
            guard access.permits(owner), grants(for: record) == scope else { throw JobError.invalidConfiguration }
            record.worktree = tree.url
            record.job = Self.update(record.job, state: .running, workspaceReference: reference)
            record.attemptedClaude = true
            try persist(record)
            let executable = claudeExecutable
            let additionalDirectories = trees.dropFirst().map(\.url)
            let result = try await Self.blocking {
                guard access.permits(owner) else { throw JobError.invalidConfiguration }
                return try Self.runClaude(
                    executable: executable, worktree: tree.url, additionalDirectories: additionalDirectories, inputDirectory: directory,
                    sessionID: sessionID, resume: resume, prompt: prompt, access: access
                )
            }
            // A worker already launched can finish. Its result stays with the original enrollment.
            record.job = Self.update(record.job, state: .ready)
            record.messages.append(MobileChatMessage(id: UUID(), role: .assistant, text: result, createdAt: Date()))
            try persist(record)
        } catch {
            if case .workerDidNotLaunch? = error as? JobError {
                record.attemptedClaude = resume
            }
            record.job = Self.update(record.job, state: .failed)
            do {
                try persist(record)
            } catch {
                records[jobID]?.job = Self.update(record.job, state: .interrupted)
            }
        }
    }

    private func persist(_ record: Record) throws {
        let file = directory.appendingPathComponent(record.job.id.uuidString).appendingPathExtension("json")
        try Self.write(record, to: file)
        records[record.job.id] = record
    }

    private static func write(_ record: Record, to file: URL) throws {
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private static func prepareStorage(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else {
            throw JobError.invalidConfiguration
        }
    }

    private static func validatedClaudeExecutable(_ executable: URL) throws -> URL {
        guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path),
              (try executable.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw JobError.invalidConfiguration
        }
        return executable
    }

    private static func update(
        _ job: MobileChatJob, state: MobileChatJobState, workspaceReference: UUID? = nil
    ) -> MobileChatJob {
        MobileChatJob(
            id: job.id, repositoryID: job.repositoryID, title: job.title, state: state, updatedAt: Date(),
            workspaceReference: workspaceReference ?? job.workspaceReference, workspaceScoped: job.workspaceScoped
        )
    }

    private static func promptText(_ prompt: String) -> String? {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= MobileChatWire.maximumPromptBytes,
              text.unicodeScalars.allSatisfy({ $0.value == 9 || $0.value == 10 || $0.value == 13 || $0.value >= 32 }) else {
            return nil
        }
        return text
    }

    private static func bounded(_ text: String, bytes: Int) -> String {
        String(decoding: text.utf8.prefix(bytes), as: UTF8.self)
    }

    struct Worktree: Sendable {
        let url: URL
        let root: String
        let branch: String
    }

    private static func branch(for record: Record, grantID: UUID? = nil) -> String {
        let branch = "programa-mobile/\(record.sessionID.uuidString.lowercased())"
        guard let grantID, record.workspaceGrants?.count ?? 0 > 1 else { return branch }
        return branch + "-" + grantID.uuidString.lowercased()
    }

    private static func prepareWorkspaceTrees(
        _ grants: [Grant], branch: String, directory: URL, expected: URL?
    ) throws -> [Worktree] {
        let session = directory.appendingPathComponent(GitWorktreeManager.branchSlug(branch), isDirectory: true)
        guard session.resolvingSymlinksInPath().path == session.path else { throw JobError.worktreeUnavailable }
        try prepareStorage(session)
        return try grants.enumerated().map { index, grant in
            let name = String(decoding: grant.checkout.lastPathComponent.utf8.prefix(100), as: UTF8.self)
            let child = session.appendingPathComponent("\(index + 1)-\(name)", isDirectory: true)
            let targetBranch = branch + "-" + grant.id.uuidString.lowercased()
            if index == 0, let expected, expected.path != child.path { throw JobError.worktreeUnavailable }
            return try prepareWorktree(
                checkout: grant.checkout, branch: targetBranch, baseDirectory: session.path,
                expected: expected == nil ? nil : child, destination: child
            )
        }
    }

    /// A worktree of `checkout` on `branch`, reused when the branch already has one at the expected path.
    static func prepareWorktree(
        checkout: URL, branch: String, baseDirectory: String, expected: URL?, destination: URL? = nil
    ) throws -> Worktree {
        guard let root = GitWorktreeManager.resolveRepoRoot(from: checkout.path),
              URL(fileURLWithPath: root).resolvingSymlinksInPath().path == checkout.path else {
            throw JobError.worktreeUnavailable
        }
        let candidate = destination ?? URL(fileURLWithPath: baseDirectory)
            .appendingPathComponent(GitWorktreeManager.repoName(forRepoRoot: root))
            .appendingPathComponent(GitWorktreeManager.branchSlug(branch))
            .standardizedFileURL.resolvingSymlinksInPath()
        guard candidate.resolvingSymlinksInPath().path == candidate.path else { throw JobError.worktreeUnavailable }
        if let existing = GitWorktreeManager.worktreeEntry(forBranch: branch, repoRoot: root) {
            let url = URL(fileURLWithPath: existing.path).standardizedFileURL.resolvingSymlinksInPath()
            guard url.path == (expected ?? candidate).path, FileManager.default.fileExists(atPath: url.path) else {
                throw JobError.worktreeUnavailable
            }
            return Worktree(url: url, root: root, branch: branch)
        }
        guard expected == nil else { throw JobError.worktreeUnavailable }
        switch GitWorktreeManager.add(repoRoot: root, branch: branch, base: nil, path: candidate.path, runCheckoutHooks: false) {
        case .success(let entry):
            let url = URL(fileURLWithPath: entry.path).standardizedFileURL.resolvingSymlinksInPath()
            guard url.path == candidate.path else { throw JobError.worktreeUnavailable }
            return Worktree(url: url, root: root, branch: branch)
        case .worktreePathExists, .gitCommandFailed:
            throw JobError.worktreeUnavailable
        }
    }

    @MainActor
    private static func openWorkspace(_ tree: Worktree, reference: UUID?, title: String, access: MobileChatTaskAccess) -> UUID? {
        guard access.permits(access.owner), let delegate = AppDelegate.shared else { return nil }
        let managers = delegate.listMainWindowSummaries().sorted { first, second in
            if first.isKeyWindow != second.isKeyWindow { return first.isKeyWindow }
            if first.isVisible != second.isVisible { return first.isVisible }
            return first.windowId.uuidString < second.windowId.uuidString
        }.compactMap { delegate.tabManagerFor(windowId: $0.windowId) }
        for manager in managers {
            if let workspace = manager.tabs.first(where: {
                $0.referenceID == reference && $0.worktreeBranch == tree.branch
            }) {
                return workspace.referenceID
            }
        }
        let workspace = managers.first?.addWorktreeWorkspace(
            path: tree.url.path, branch: tree.branch, repoRoot: tree.root, select: false, eagerLoadTerminal: false
        )
        workspace?.setCustomTitle(title)
        return workspace?.referenceID
    }

    @MainActor
    private static func closeWorkspace(reference: UUID, worktree: URL, branch: String, access: MobileChatTaskAccess) -> MobileChatResponse {
        let companion = MobileChatCompanionModel.shared
        guard companion.taskAccess === access, access.permits(access.owner), companion.shareOpenWorkspaces,
              let delegate = AppDelegate.shared else { return .failure(.unavailable) }
        for summary in delegate.listMainWindowSummaries() {
            guard let manager = delegate.tabManagerFor(windowId: summary.windowId),
                  let workspace = manager.tabs.first(where: { $0.referenceID == reference }) else { continue }
            guard workspace.worktreeBranch == branch, isInsideWorktree(workspace.currentDirectory, worktree),
                  manager.tabs.count > 1,
                  manager.canCloseWorkspace(workspace), !workspace.needsConfirmClose() else {
                return .failure(.unavailable)
            }
            manager.closeWorkspace(workspace)
            return manager.tabs.contains(where: { $0.id == workspace.id }) ? .failure(.unavailable) : .workspaceClosed
        }
        return .workspaceClosed
    }

    private static func isInsideWorktree(_ directory: String, _ worktree: URL) -> Bool {
        let path = URL(fileURLWithPath: directory).standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return path.starts(with: worktree.pathComponents)
    }

    private static func blocking<Value: Sendable>(_ action: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result(catching: action))
            }
        }
    }

    private struct ClaudeResult: Decodable {
        let type: String
        let is_error: Bool
        let session_id: UUID
        let result: String
    }

    private static func runClaude(
        executable: URL, worktree: URL, additionalDirectories: [URL], inputDirectory: URL, sessionID: UUID, resume: Bool,
        prompt: String, access: MobileChatTaskAccess
    ) throws -> String {
        let inputURL = inputDirectory.appendingPathComponent(".prompt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: inputURL) }
        try Data(prompt.utf8).write(to: inputURL, options: .withoutOverwriting)
        let input = try FileHandle(forReadingFrom: inputURL)
        defer { try? input.close() }
        // The child inherits this open descriptor. Unlink the temporary pathname before launching.
        try FileManager.default.removeItem(at: inputURL)

        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.currentDirectoryURL = worktree
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var arguments = [
            "--print", "--output-format", "json", "--safe-mode", "--restricted",
            "--permission-mode", "acceptEdits", "--permission-prompts", "none",
            "--tools", "Read,Glob,Grep,Edit,Write", "--disallowedTools", "mcp__*",
            "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}",
            "--append-system-prompt",
            "Reply with a brief result or ask one specific follow-up question. This reply goes to the owner's phone. Keep it under 2,000 characters. Never include secrets, raw tool output or large diffs. Report any checks you could not run.",
            resume ? "--resume" : "--session-id", sessionID.uuidString.lowercased(),
        ]
        if !additionalDirectories.isEmpty {
            arguments += ["--add-dir"] + additionalDirectories.map(\.path)
        }
        process.arguments = arguments
        let allowed = Set(["HOME", "USER", "LOGNAME", "TMPDIR", "PATH", "LANG", "LC_ALL"])
        process.environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        guard access.permits(access.owner) else { throw JobError.workerDidNotLaunch }
        do {
            try process.run()
        } catch {
            throw JobError.workerDidNotLaunch
        }
        try? output.fileHandleForWriting.close()
        let timeout = DispatchWorkItem {
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + workerTimeout, execute: timeout)
        defer {
            timeout.cancel()
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }

        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard data.count + chunk.count <= outputLimit else { throw JobError.workerFailed }
            data.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let reply = try? JSONDecoder().decode(ClaudeResult.self, from: data),
              reply.type == "result", !reply.is_error, reply.session_id == sessionID else {
            throw JobError.workerFailed
        }
        let result = reply.result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw JobError.workerFailed }
        return bounded(result, bytes: 8_192)
    }
}
