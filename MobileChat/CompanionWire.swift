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
    static let defaultValue = GlobalChatPersona.overseer

    var title: String {
        switch self {
        case .neutral: String(localized: "global.persona.neutral", defaultValue: "Neutral")
        case .kawaii: String(localized: "global.persona.kawaii", defaultValue: "Kawaii")
        case .overseer: String(localized: "global.persona.overseer", defaultValue: "Overseer")
        }
    }

    func composerPlaceholder(name: String) -> String {
        switch self {
        case .neutral: String(localized: "global.persona.neutral.message.named", defaultValue: "Message \(name)")
        case .kawaii: String(localized: "global.persona.kawaii.message", defaultValue: "What shall we check?")
        case .overseer: String(localized: "global.persona.overseer.message", defaultValue: "State your objective")
        }
    }

    func emptyTitle(name: String) -> String {
        switch self {
        case .neutral: String(localized: "global.persona.neutral.empty.named", defaultValue: "Hi, I’m \(name)")
        case .kawaii: String(localized: "global.persona.kawaii.empty.named", defaultValue: "\(name) Is Here!")
        case .overseer: String(localized: "global.persona.overseer.empty.named", defaultValue: "\(name) Is Watching")
        }
    }

    var emptySubtitle: String {
        switch self {
        case .neutral: String(localized: "global.persona.neutral.subtitle", defaultValue: "Ask about any workspace, agent, or terminal.")
        case .kawaii: String(localized: "global.persona.kawaii.subtitle", defaultValue: "Let’s check on your workspaces together.")
        case .overseer: String(localized: "global.persona.overseer.subtitle", defaultValue: "Every workspace. Every agent. Nothing escapes notice.")
        }
    }
}

/// The name and emoji the owner gives the Global chat. The Mac owns them; the iPhone reads them from the snapshot.
nonisolated struct GlobalChatIdentity: Codable, Equatable, Sendable {
    static let nameKey = "globalChat.name"
    static let emojiKey = "globalChat.emoji"
    static let defaultName = "Ultra"
    /// Empty: show Ultra's built-in mark instead of an emoji.
    static let defaultEmoji = ""
    static let maximumNameLength = 24
    static let standard = GlobalChatIdentity(name: nil, emoji: nil)

    let name: String
    let emoji: String

    init(name: String?, emoji: String?) {
        let words = (name ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.name = words.isEmpty ? Self.defaultName : String(words.prefix(Self.maximumNameLength))
        self.emoji = (emoji ?? "").trimmingCharacters(in: .whitespacesAndNewlines).first.map(String.init) ?? Self.defaultEmoji
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try container.decodeIfPresent(String.self, forKey: .name),
            emoji: try container.decodeIfPresent(String.self, forKey: .emoji)
        )
    }

    static func stored(in defaults: UserDefaults = .standard) -> GlobalChatIdentity {
        GlobalChatIdentity(name: defaults.string(forKey: nameKey), emoji: defaults.string(forKey: emojiKey))
    }
}

nonisolated enum GlobalChatRequest: Codable, Sendable {
    case snapshot
    case history(before: UUID)
    /// `excerpt` marks the terminal output the owner added to the draft; a Mac without it ignores the field.
    case send(id: UUID, text: String, workspaceID: UUID?, providerRevision: UUID, excerpt: GlobalChatExcerpt? = nil)
    case switchProvider(id: UUID, provider: GlobalChatProvider, handoff: String, providerRevision: UUID)
    case markSeen(through: Int64)
    case terminal(workspaceID: UUID, surfaceID: UUID)
    /// Starts a granted task, or delivers a follow-up. An older companion sends it for every task, so the Mac
    /// starts only granted tasks this way.
    case deliver(actionID: UUID)
    /// Starts the pending task when `source` equals the source the Mac proposed. Sent only for a source an older
    /// Mac never proposes, so such a Mac is never asked.
    case startTask(actionID: UUID, source: GlobalChatTaskProposal.Source)
    case dismiss(actionID: UUID)
    case answer(promptID: UUID, allow: Bool)
    /// Sent only when the snapshot's `runningTurn` is set, so a Mac that cannot decode it is never asked.
    case stop(turnID: UUID)
}

/// Where terminal output sits inside a message, in UTF-8 bytes, so the Mac can give it to the provider as
/// untrusted data instead of as the owner's words.
nonisolated struct GlobalChatExcerpt: Codable, Sendable, Equatable {
    let offset: Int
    let length: Int

    init?(locating excerpt: String, in text: String) {
        let needle = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, let range = text.range(of: needle, options: .literal) else { return nil }
        offset = text.utf8.distance(from: text.utf8.startIndex, to: range.lowerBound)
        length = text.utf8.distance(from: range.lowerBound, to: range.upperBound)
    }

    /// The excerpt and the text before and after it, or nil when the range is not whole characters of `text`.
    func split(_ text: String) -> (before: String, excerpt: String, after: String)? {
        let utf8 = text.utf8
        guard offset >= 0, length > 0, offset <= utf8.count - length else { return nil }
        let start = utf8.index(utf8.startIndex, offsetBy: offset)
        let end = utf8.index(start, offsetBy: length)
        guard let before = String(utf8[..<start]), let excerpt = String(utf8[start..<end]),
              let after = String(utf8[end...]) else { return nil }
        return (before, excerpt, after)
    }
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
    var readyPullRequest: GlobalChatPullRequest? = nil
}

/// An open pull request whose checks passed. The Mac sends a verdict rather than the raw status,
/// so a new status on the Mac never breaks an older companion's decoding.
nonisolated struct GlobalChatPullRequest: Codable, Sendable {
    let number: Int
    let label: String
    let surfaceID: UUID?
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
    var identity: GlobalChatIdentity? = nil
    let busy: Bool
    let pendingAction: GlobalChatAction?
    let issue: GlobalChatIssue?
    /// Answered with `.deliver(actionID:)` or `.startTask(actionID:source:)` (Start) or `.dismiss(actionID:)` (Cancel), using its id.
    var pendingTask: GlobalChatTaskProposal? = nil
    /// The owner message whose turn `.stop(turnID:)` can end. Nil while idle, during an import, and from older Macs.
    var runningTurn: UUID? = nil
}

/// A task Ultra proposes. Nothing runs until the owner starts it.
nonisolated struct GlobalChatTaskProposal: Codable, Identifiable, Sendable {
    /// Where the task runs. The Mac checks the source before showing the card and again on Start, and starts
    /// only when the Start request echoes the source the card showed.
    ///
    /// Put any new fact the owner must see before Start (a path, a warning) in a new case, never in a new field on
    /// an existing case. An older build decodes a new case as `.unsupported` and offers no Start, but it would
    /// silently drop a new field and show the card without it.
    nonisolated enum Source: Codable, Equatable, Sendable {
        /// A repository the owner granted under Task Access.
        case granted(repositoryID: UUID)
        /// A granted repository whose card shows its path: Ultra granted it, or another granted repository has the
        /// same name.
        case grantedCheckout(repositoryID: UUID, path: String)
        /// A Git checkout on the Mac; Start adds it to Task Access.
        case checkout(path: String)
        /// A GitHub repository (`owner/name`) with no checkout on the Mac; Start clones it into `destination`, which
        /// was free when the card was built, and adds it to Task Access. Fork and visibility come from GitHub.
        case clone(slug: String, destination: String, isFork: Bool, visibility: Visibility)
        /// A source this build can't read. Its card asks the owner to update the app and has no Start button.
        case unsupported

        private enum Known: Codable {
            case granted(repositoryID: UUID)
            case grantedCheckout(repositoryID: UUID, path: String)
            case checkout(path: String)
            case clone(slug: String, destination: String, isFork: Bool, visibility: Visibility)
        }

        init(from decoder: Decoder) throws {
            self = switch try? Known(from: decoder) {
            case let .granted(repositoryID): .granted(repositoryID: repositoryID)
            case let .grantedCheckout(repositoryID, path): .grantedCheckout(repositoryID: repositoryID, path: path)
            case let .checkout(path): .checkout(path: path)
            case let .clone(slug, destination, isFork, visibility):
                .clone(slug: slug, destination: destination, isFork: isFork, visibility: visibility)
            case nil: .unsupported
            }
        }

        func encode(to encoder: Encoder) throws {
            let known: Known? = switch self {
            case let .granted(repositoryID): .granted(repositoryID: repositoryID)
            case let .grantedCheckout(repositoryID, path): .grantedCheckout(repositoryID: repositoryID, path: path)
            case let .checkout(path): .checkout(path: path)
            case let .clone(slug, destination, isFork, visibility):
                .clone(slug: slug, destination: destination, isFork: isFork, visibility: visibility)
            case .unsupported: nil
            }
            if let known {
                try known.encode(to: encoder)
            } else {
                var value = encoder.singleValueContainer()
                try value.encode([String: String]())
            }
        }
    }

    /// GitHub's `visibility` values.
    nonisolated enum Visibility: String, Codable, Sendable {
        case `public` = "PUBLIC", `private` = "PRIVATE", `internal` = "INTERNAL"
    }

    let id: UUID
    let source: Source
    /// The checkout's folder name, or the `owner/name` slug for a clone.
    let repositoryName: String
    let title: String
    let prompt: String

    private enum CodingKeys: String, CodingKey { case id, source, repositoryID, repositoryName, title, prompt }

    init(id: UUID, source: Source, repositoryName: String, title: String, prompt: String) {
        self.id = id
        self.source = source
        self.repositoryName = repositoryName
        self.title = title
        self.prompt = prompt
    }

    /// An older Mac sends no `source`; its tasks are always in the granted repository `repositoryID`.
    /// A source this build doesn't know decodes as `.unsupported`, never as granted.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        let repositoryID = try fields.decode(UUID.self, forKey: .repositoryID)
        source = fields.contains(.source)
            ? (try? fields.decode(Source.self, forKey: .source)) ?? .unsupported : .granted(repositoryID: repositoryID)
        repositoryName = try fields.decode(String.self, forKey: .repositoryName)
        title = try fields.decode(String.self, forKey: .title)
        prompt = try fields.decode(String.self, forKey: .prompt)
    }

    /// Older companions require `repositoryID` and show `repositoryName` on the card, so both are always sent.
    /// An ungranted source has no repository id yet; the proposal's own id stands in and is never looked up.
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(source, forKey: .source)
        if case let .granted(repositoryID) = source {
            try fields.encode(repositoryID, forKey: .repositoryID)
        } else {
            try fields.encode(id, forKey: .repositoryID)
        }
        try fields.encode(repositoryName, forKey: .repositoryName)
        try fields.encode(title, forKey: .title)
        try fields.encode(prompt, forKey: .prompt)
    }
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
