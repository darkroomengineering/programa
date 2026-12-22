import Foundation

/// First-class workspace management wire contract shared across macOS, Windows, iOS, and Android.
/// All enum encodings use Swift's standard synthesized `Codable` JSON layout over `MobileChatWire`.
nonisolated enum RemoteHostPlatform: String, Codable, Sendable, Equatable {
    case macos
    case windows
}

nonisolated struct WorkspaceCapabilities: Codable, Sendable, Equatable {
    let canView: Bool
    let canControl: Bool
    let canCreate: Bool
    let canCloneGitHub: Bool
    let canUseGlobalChat: Bool
    let canDiff: Bool
    let canDiffActions: Bool
    let canManagePanes: Bool
    let canManagePorts: Bool
    let supportsPush: Bool
    let supportsLiveTerminal: Bool
    /// Whether this phone may ask for `MobileChatRequest.terminalStream` now. Nil when it may not, and from older hosts.
    var supportsTerminalStream: Bool? = nil

    static let none = WorkspaceCapabilities(
        canView: false,
        canControl: false,
        canCreate: false,
        canCloneGitHub: false,
        canUseGlobalChat: false,
        canDiff: false,
        canDiffActions: false,
        canManagePanes: false,
        canManagePorts: false,
        supportsPush: false,
        supportsLiveTerminal: false
    )
}

nonisolated struct RemotePort: Codable, Sendable, Equatable, Identifiable {
    var id: String { "\(port):\(pid)" }
    let port: Int
    let pid: Int
    let process: String
}

nonisolated struct RemotePullRequest: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable, Equatable {
        case open, draft, merged, closed
    }

    enum Checks: String, Codable, Sendable, Equatable {
        case pending, pass, fail, unknown
    }

    let number: Int
    let label: String
    let status: Status
    let checks: Checks
    var headSHA: String? = nil
    var url: String? = nil
    var surfaceID: UUID? = nil
    var canShip: Bool = false
}

nonisolated struct RemoteSurface: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    var paneID: UUID? = nil
    let title: String
    var provider: GlobalChatProvider? = nil
    var activity: MobileChatWorkspace.Activity? = nil
    var prompt: GlobalChatPrompt? = nil
    var seatName: String? = nil
    var seatRole: String? = nil
    var isFocused: Bool = false
}

nonisolated struct RemoteWorkspace: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    var referenceID: UUID? = nil
    let title: String
    var directory: String? = nil
    var repoRoot: String? = nil
    var gitBranch: String? = nil
    var isWorktree: Bool = false
    var isPinned: Bool = false
    var unreadCount: Int = 0
    var pullRequest: RemotePullRequest? = nil
    var ports: [RemotePort] = []
    let surfaces: [RemoteSurface]
}

nonisolated struct RemoteRepository: Codable, Identifiable, Sendable, Equatable {
    enum Source: String, Codable, Sendable, Equatable {
        case configured
        case openWorkspace
        case discovered
    }

    let id: UUID
    let name: String
    let displayPath: String
    let source: Source
    var defaultBranch: String? = nil
}

nonisolated struct WorkspaceAttentionItem: Codable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable, Equatable {
        case prompt
        case ask
        case usageLimit
        case readyPR
    }

    let id: UUID
    let kind: Kind
    let workspaceID: UUID
    var surfaceID: UUID? = nil
    let workspaceTitle: String
    var surfaceTitle: String? = nil
    let date: Date
    var prompt: GlobalChatPrompt? = nil
    var ask: GlobalChatAsk? = nil
    var usageLimit: GlobalChatUsageLimit? = nil
    var pullRequest: RemotePullRequest? = nil
}

nonisolated struct WorkspaceSnapshot: Codable, Sendable {
    let hostName: String
    let hostPlatform: RemoteHostPlatform
    let capabilities: WorkspaceCapabilities
    let workspaces: [RemoteWorkspace]
    let repositories: [RemoteRepository]
    let layouts: [String]
    let attention: [WorkspaceAttentionItem]
    var artifacts: [GlobalChatArtifactSummary] = []
}

nonisolated enum WorkspaceCreateMode: String, Codable, Sendable, CaseIterable, Equatable {
    case terminal
    case agent
    case worktreeTerminal
    case worktreeAgent

    var usesWorktree: Bool {
        switch self {
        case .worktreeTerminal, .worktreeAgent: true
        case .terminal, .agent: false
        }
    }

    var launchesAgent: Bool {
        switch self {
        case .agent, .worktreeAgent: true
        case .terminal, .worktreeTerminal: false
        }
    }
}

nonisolated enum WorkspaceTarget: Codable, Sendable, Equatable {
    case repository(id: UUID)
    case workspaceRepo(workspaceID: UUID)
    case path(String)
}

nonisolated struct WorkspaceCreateSpec: Codable, Sendable, Equatable {
    let id: UUID
    let mode: WorkspaceCreateMode
    let target: WorkspaceTarget
    var title: String? = nil
    var branch: String? = nil
    var baseBranch: String? = nil
    var layout: String? = nil
    var command: String? = nil
    var provider: GlobalChatProvider? = nil
    var prompt: String? = nil
}

nonisolated struct GitHubRepoPreview: Codable, Sendable, Equatable {
    let slug: String
    let visibility: GlobalChatTaskProposal.Visibility
    let isFork: Bool
    var existingPath: String? = nil
    let cloneDestination: String
}

nonisolated struct WorkspaceCloneSpec: Codable, Sendable, Equatable {
    let id: UUID
    let slug: String
    let destination: String
    let mode: WorkspaceCreateMode
    var title: String? = nil
    var layout: String? = nil
    var command: String? = nil
    var provider: GlobalChatProvider? = nil
    var prompt: String? = nil
}

nonisolated enum PaneSplitDirection: String, Codable, Sendable, CaseIterable, Equatable {
    case tab
    case right
    case down
}

nonisolated struct WorkspacePaneCreateSpec: Codable, Sendable, Equatable {
    let id: UUID
    let workspaceID: UUID
    let direction: PaneSplitDirection
    var command: String? = nil
    var provider: GlobalChatProvider? = nil
    var prompt: String? = nil
}

nonisolated enum WorkspaceRequest: Codable, Sendable {
    case snapshot
    case create(WorkspaceCreateSpec)
    case inspectGitHubRepo(slug: String)
    case cloneAndCreate(WorkspaceCloneSpec)
    case rename(workspaceID: UUID, title: String)
    case close(workspaceID: UUID)
    case createPane(WorkspacePaneCreateSpec)
    case closePane(workspaceID: UUID, surfaceID: UUID)
    case terminal(workspaceID: UUID, surfaceID: UUID, promptID: UUID? = nil)
    case input(workspaceID: UUID, surfaceID: UUID, input: LiveTerminalInput, id: UUID, promptID: UUID? = nil)
    case answerPrompt(promptID: UUID, allow: Bool)
    case pickPrompt(promptID: UUID, number: Int)
    case chooseAsk(cardID: UUID, option: Int)
    case shipPR(workspaceID: UUID, headSHA: String)
    case scheduleUsageLimitResume(actionID: UUID)
    case dismissAttention(id: UUID)
    case diff(workspaceID: UUID, surfaceID: UUID)
    case reviewComment(workspaceID: UUID, surfaceID: UUID, filePath: String, startLine: Int, endLine: Int, text: String, worktree: String? = nil)
    case reviewRemoveComment(workspaceID: UUID, surfaceID: UUID, commentID: UUID, worktree: String? = nil)
    case reviewSend(workspaceID: UUID, surfaceID: UUID, worktree: String? = nil)
    case askToFix(workspaceID: UUID, surfaceID: UUID, filePath: String, worktree: String? = nil)
    case revertFile(workspaceID: UUID, surfaceID: UUID, filePath: String, revision: String, worktree: String? = nil)
    case stopPort(workspaceID: UUID, pid: Int)
    case searchRepositories(query: String)
}

nonisolated enum WorkspaceIssue: String, Codable, Sendable, Equatable {
    case disabled
    case readOnly
    case invalid
    case notFound
    case pinned
    case lastWorkspace
    case busy
    case stale
    case authPrompt
    case destinationTaken
    case ghUnavailable
    case cloneFailed
    case unavailable
    case storage
}

nonisolated enum WorkspaceResponse: Codable, Sendable {
    case snapshot(WorkspaceSnapshot)
    case created(workspaceID: UUID, snapshot: WorkspaceSnapshot)
    case githubPreview(GitHubRepoPreview)
    case repositories([RemoteRepository])
    case terminal(GlobalChatTerminal)
    case diff(GlobalChatDiff)
    case inputDelivered
    case failure(WorkspaceIssue)
}

