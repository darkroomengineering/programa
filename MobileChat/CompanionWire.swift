import Foundation

enum MobileChatWire {
    static let alpn = Data("programa/agent-companion/1".utf8)
    static let maximumRequestBytes = 40 * 1024
    static let maximumResponseBytes = 256 * 1024
    static let maximumPromptBytes = 16 * 1024
}

nonisolated enum MobileChatRequest: Codable, Sendable {
    case pair(code: String, deviceName: String)
    case list
    case start(jobID: UUID, messageID: UUID, repositoryID: UUID?, prompt: String)
    case reply(jobID: UUID, messageID: UUID, prompt: String)
    case history(jobID: UUID, before: UUID?)
    case closeWorkspace(jobID: UUID, referenceID: UUID)
    case global(GlobalChatRequest)
}

nonisolated enum MobileChatResponse: Codable, Sendable {
    case paired
    case snapshot(MobileChatSnapshot)
    case job(MobileChatJob)
    case conversation(MobileChatConversation)
    case workspaceClosed
    case global(GlobalChatResponse)
    case failure(MobileChatFailure)
}

nonisolated enum MobileChatFailure: String, Codable, Sendable {
    case unauthorized, invalidRequest, notFound, busy, unavailable, storage
}

nonisolated struct MobileChatSnapshot: Codable, Sendable {
    let repositories: [MobileChatRepository]
    let jobs: [MobileChatJob]
    let openWorkspaces: MobileChatOpenWorkspaces?
    let supportsWorkspaceTasks: Bool?
    let supportsClosingWorkspaces: Bool?
    let supportsGlobalChat: Bool?

    init(
        repositories: [MobileChatRepository], jobs: [MobileChatJob], openWorkspaces: MobileChatOpenWorkspaces? = nil,
        supportsWorkspaceTasks: Bool? = nil, supportsClosingWorkspaces: Bool? = nil,
        supportsGlobalChat: Bool? = nil
    ) {
        self.repositories = repositories
        self.jobs = jobs
        self.openWorkspaces = openWorkspaces
        self.supportsWorkspaceTasks = supportsWorkspaceTasks
        self.supportsClosingWorkspaces = supportsClosingWorkspaces
        self.supportsGlobalChat = supportsGlobalChat
    }
}

nonisolated enum GlobalChatProvider: String, CaseIterable, Codable, Sendable {
    case codex, claude

    var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        }
    }
}

nonisolated enum GlobalChatPersona: String, CaseIterable, Codable, Sendable {
    case neutral, kawaii, overseer

    static let settingsKey = "globalChat.persona"

    var title: String {
        switch self {
        case .neutral: String(localized: "global.persona.neutral", defaultValue: "Neutral")
        case .kawaii: String(localized: "global.persona.kawaii", defaultValue: "Kawaii")
        case .overseer: String(localized: "global.persona.overseer", defaultValue: "Overseer")
        }
    }

    var composerPlaceholder: String {
        switch self {
        case .neutral: String(localized: "global.message", defaultValue: "Message Global")
        case .kawaii: String(localized: "global.persona.kawaii.message", defaultValue: "What shall we check?")
        case .overseer: String(localized: "global.persona.overseer.message", defaultValue: "State your objective")
        }
    }

    var emptyTitle: String {
        switch self {
        case .neutral: String(localized: "global.empty", defaultValue: "Ask About Your Workspaces")
        case .kawaii: String(localized: "global.persona.kawaii.empty", defaultValue: "Let’s Check Your Workspaces")
        case .overseer: String(localized: "global.persona.overseer.empty", defaultValue: "Awaiting Your Objective")
        }
    }
}

nonisolated enum GlobalChatRequest: Codable, Sendable {
    case snapshot
    case history(before: UUID)
    case send(id: UUID, text: String, workspaceID: UUID?, providerRevision: UUID)
    case switchProvider(id: UUID, provider: GlobalChatProvider, handoff: String, providerRevision: UUID)
    case markSeen(through: Int64)
    case terminal(workspaceID: UUID, surfaceID: UUID)
    case deliver(actionID: UUID)
    case dismiss(actionID: UUID)
}

nonisolated enum GlobalChatResponse: Codable, Sendable {
    case snapshot(GlobalChatSnapshot)
    case messages([GlobalChatMessage])
    case terminal(GlobalChatTerminal)
    case failure(GlobalChatIssue)
}

nonisolated enum GlobalChatIssue: String, Codable, Sendable {
    case disabled, invalid, busy, stale, unavailable, providerUnavailable, signInRequired, storage
}

nonisolated struct GlobalChatTerminal: Codable, Sendable {
    let workspaceID: UUID
    let surfaceID: UUID
    let title: String
    let text: String
}

nonisolated struct GlobalChatWorkspace: Codable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let surfaces: [GlobalChatSurface]
}

nonisolated struct GlobalChatSurface: Codable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let provider: GlobalChatProvider?
    let activity: MobileChatWorkspace.Activity?
    let prompt: GlobalChatPrompt?
}

nonisolated struct GlobalChatPrompt: Codable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case question, permission }
    let id: UUID
    let kind: Kind
    let text: String
}

nonisolated struct GlobalChatAction: Codable, Identifiable, Sendable {
    let id: UUID
    let workspaceID: UUID
    let surfaceID: UUID
    let workspaceTitle: String
    let surfaceTitle: String
    let text: String
}

nonisolated struct GlobalChatEvent: Codable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case needsInput, working, idle, completed, failed }
    let id: Int64
    let kind: Kind
    let date: Date
    let workspaceID: UUID
    let surfaceID: UUID
    let workspaceTitle: String
    let surfaceTitle: String
    let text: String?
}

nonisolated struct GlobalChatMessage: Codable, Identifiable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant, activity }
    let id: UUID
    let role: Role
    let text: String
    let date: Date
    var provider: GlobalChatProvider? = nil
    var workspaceID: UUID? = nil
    var surfaceID: UUID? = nil
}

nonisolated struct GlobalChatSnapshot: Codable, Sendable {
    let messages: [GlobalChatMessage]
    let hasEarlier: Bool
    let workspaces: [GlobalChatWorkspace]
    let events: [GlobalChatEvent]
    let seenThrough: Int64
    let provider: GlobalChatProvider
    let providerRevision: UUID
    let persona: GlobalChatPersona?
    let busy: Bool
    let pendingAction: GlobalChatAction?
    let issue: GlobalChatIssue?
}

nonisolated struct MobileChatOpenWorkspaces: Codable, Sendable {
    let items: [MobileChatWorkspace]
    let hasMore: Bool
}

nonisolated struct MobileChatWorkspace: Codable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let activity: Activity?
    var referenceID: UUID? = nil

    enum Activity: String, Codable, Sendable {
        case working, blocked, idle
    }
}

nonisolated struct MobileChatRepository: Codable, Identifiable, Sendable {
    let id: UUID
    let name: String
}

nonisolated struct MobileChatJob: Codable, Identifiable, Sendable {
    let id: UUID
    let repositoryID: UUID
    let title: String
    let state: MobileChatJobState
    let updatedAt: Date
    let workspaceReference: UUID?
    let workspaceScoped: Bool?

    init(
        id: UUID, repositoryID: UUID, title: String, state: MobileChatJobState, updatedAt: Date,
        workspaceReference: UUID?, workspaceScoped: Bool? = nil
    ) {
        self.id = id
        self.repositoryID = repositoryID
        self.title = title
        self.state = state
        self.updatedAt = updatedAt
        self.workspaceReference = workspaceReference
        self.workspaceScoped = workspaceScoped
    }
}

nonisolated enum MobileChatJobState: String, Codable, Sendable {
    case queued, running, ready, interrupted, failed
}

nonisolated struct MobileChatConversation: Codable, Sendable {
    let job: MobileChatJob
    let messages: [MobileChatMessage]
    let hasEarlier: Bool
}

nonisolated struct MobileChatMessage: Codable, Identifiable, Sendable {
    let id: UUID
    let role: MobileChatRole
    let text: String
    let createdAt: Date
}

nonisolated enum MobileChatRole: String, Codable, Sendable {
    case user, assistant, system
}

nonisolated struct MobileChatPairingCode: Sendable {
    let ticket: String
    let token: String
    let macName: String

    var url: URL? {
        var components = URLComponents()
        components.scheme = "programa-pair"
        components.host = "pair"
        components.queryItems = [
            .init(name: "v", value: "1"),
            .init(name: "t", value: ticket),
            .init(name: "k", value: token),
            .init(name: "n", value: macName),
        ]
        return components.url
    }

    static func parse(_ text: String) -> Self? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 4096,
              let components = URLComponents(string: text),
              components.scheme == "programa-pair",
              components.host == "pair",
              components.path.isEmpty,
              components.user == nil, components.password == nil,
              components.port == nil, components.fragment == nil,
              let items = components.queryItems,
              items.count == 4 else { return nil }
        var values: [String: String] = [:]
        for item in items {
            guard let value = item.value, !value.isEmpty,
                  values.updateValue(value, forKey: item.name) == nil else { return nil }
        }
        guard values["v"] == "1", let ticket = values["t"],
              let token = values["k"], token.utf8.count == 64,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let macName = values["n"], macName.utf8.count <= 256 else { return nil }
        return Self(ticket: ticket, token: token, macName: macName)
    }
}
