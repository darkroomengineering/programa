import Foundation
import os

nonisolated enum WorkspaceScope: String, Codable, Sendable, CaseIterable, Equatable {
    case allowedFolders
    case developerAndOpenWorkspaces
}

nonisolated struct MobileChatRepositoryConfiguration: Sendable {
    let id: UUID
    let name: String
    let checkout: URL
    /// A repository Ultra granted: Ultra's task cards show its path.
    var grantedByUltra = false
}

/// Captured by in-flight work. A new grant never reactivates a request from a revoked enrollment.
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

nonisolated struct CompanionWorktree: Sendable {
    let url: URL
    let root: String
    let branch: String
}

typealias MobileChatWorktree = CompanionWorktree

nonisolated enum CompanionTaskAccess {
    enum AccessError: Error {
        case invalidConfiguration
        case worktreeUnavailable
    }

    static let maximumWorkspaceRepositories = 64

    /// Validates a configured repository list before saving or using it.
    static func validatedRepositories(
        _ repositories: [MobileChatRepositoryConfiguration]
    ) throws -> [MobileChatRepositoryConfiguration] {
        guard !repositories.isEmpty, repositories.count <= maximumWorkspaceRepositories,
              Set(repositories.map(\.id)).count == repositories.count,
              repositories.allSatisfy({ $0.checkout.isFileURL && !$0.name.isEmpty && $0.name.utf8.count <= 160 }) else {
            throw AccessError.invalidConfiguration
        }
        guard Set(repositories.map { $0.checkout.path }).count == repositories.count,
              repositories.allSatisfy({ $0.checkout.standardizedFileURL.resolvingSymlinksInPath().path == $0.checkout.path }) else {
            throw AccessError.invalidConfiguration
        }
        return repositories
    }

    /// Creates or reuses a Git worktree of `checkout` on `branch` at the expected path.
    static func prepareWorktree(
        checkout: URL,
        branch: String,
        base: String? = nil,
        baseDirectory: String,
        expected: URL? = nil,
        destination: URL? = nil
    ) throws -> CompanionWorktree {
        guard let root = GitWorktreeManager.resolveRepoRoot(from: checkout.path),
              URL(fileURLWithPath: root).resolvingSymlinksInPath().path == checkout.path else {
            throw AccessError.worktreeUnavailable
        }
        let expandedBase = (baseDirectory as NSString).expandingTildeInPath
        let candidate = destination ?? URL(fileURLWithPath: expandedBase)
            .appendingPathComponent(GitWorktreeManager.repoName(forRepoRoot: root))
            .appendingPathComponent(GitWorktreeManager.branchSlug(branch))
            .standardizedFileURL.resolvingSymlinksInPath()
        guard candidate.resolvingSymlinksInPath().path == candidate.path else { throw AccessError.worktreeUnavailable }
        if let existing = GitWorktreeManager.worktreeEntry(forBranch: branch, repoRoot: root) {
            let url = URL(fileURLWithPath: existing.path).standardizedFileURL.resolvingSymlinksInPath()
            guard url.path == (expected ?? candidate).path, FileManager.default.fileExists(atPath: url.path) else {
                throw AccessError.worktreeUnavailable
            }
            return CompanionWorktree(url: url, root: root, branch: branch)
        }
        guard expected == nil else { throw AccessError.worktreeUnavailable }
        switch GitWorktreeManager.add(repoRoot: root, branch: branch, base: base, path: candidate.path, runCheckoutHooks: false) {
        case .success(let entry):
            let url = URL(fileURLWithPath: entry.path).standardizedFileURL.resolvingSymlinksInPath()
            guard url.path == candidate.path else { throw AccessError.worktreeUnavailable }
            return CompanionWorktree(url: url, root: root, branch: branch)
        case .worktreePathExists, .gitCommandFailed:
            throw AccessError.worktreeUnavailable
        }
    }
}
