import Foundation

enum MobileChatWire {
    static let alpn = Data("programa/agent-companion/1".utf8)
    static let maximumRequestBytes = 40 * 1024
    static let maximumResponseBytes = 256 * 1024
    static let maximumPromptBytes = 16 * 1024
    static let maximumFrameBytes = maximumResponseBytes
    static let heartbeatSeconds = 10
    /// The code and reason the Mac closes a connection with when the phone on it isn't the paired one. It closes
    /// every other connection with code 0 and no reason, and the phone reads that as an ordinary lost connection.
    static let accessRemovedCode: Int64 = 1
    static let accessRemovedReason = "programa.access-removed"

    /// A pushed frame is its length as four big-endian bytes, then that many bytes of JSON.
    static func frame(_ body: Data) -> Data {
        var length = UInt32(body.count).bigEndian
        return Data(bytes: &length, count: 4) + body
    }

    static func frameLength(_ header: Data) -> Int {
        header.reduce(0) { $0 << 8 | Int($1) }
    }

    /// Whether the transport's description of an error or a closed connection says the Mac doesn't know this phone.
    /// A transport-level close never does, whatever its reason: it can be forged before the Mac is authenticated.
    static func saysAccessRemoved(_ transportText: String) -> Bool {
        guard !transportText.contains("aborted by peer"), !transportText.contains("ConnectionClosed(") else { return false }
        return transportText.contains(accessRemovedReason)
    }
}

nonisolated enum MobileChatRequest: Codable, Sendable {
    case pair(code: String, deviceName: String)
    case list
    case start(jobID: UUID, messageID: UUID, repositoryID: UUID?, prompt: String)
    case reply(jobID: UUID, messageID: UUID, prompt: String)
    case history(jobID: UUID, before: UUID?)
    case closeWorkspace(jobID: UUID, referenceID: UUID)
    case global(GlobalChatRequest)
    /// Opens a long-lived stream of `MobileChatPush` frames on this connection instead of one answer. `epoch` and
    /// `after` name the last frame a previous stream delivered; nil asks for everything. Sent only when the
    /// snapshot's `supportsPush` is set, so a Mac that cannot decode it is never asked.
    case subscribe(epoch: UUID?, after: Int64?)
    /// Gives the Mac the phone's APNs device token, so it can alert the phone while the app is closed. `sandbox`
    /// is true for a build signed for development, whose tokens only the sandbox APNs host accepts. Sent again
    /// whenever the token may have changed; the Mac keeps the latest. An empty token removes it. A Mac that predates it drops the connection.
    case registerPush(token: String, sandbox: Bool)
    /// Opens a long-lived stream of `LiveTerminalFrame`s for one terminal instead of one answer. A nil `surfaceID`
    /// names the workspace's focused terminal. Sent only when the snapshot's `supportsLiveTerminal` is set.
    case liveTerminal(workspaceID: UUID, surfaceID: UUID?)
    /// Opens a long-lived stream of one terminal's raw output, as binary `TerminalStreamFrame`s, instead of one
    /// answer. `resume` names what the phone already has; nil asks for a snapshot. Sent only when the Mac's latest
    /// `supportsTerminalStream` is true.
    case terminalStream(workspaceID: UUID, surfaceID: UUID, resume: TerminalStreamResume?)
    /// First-class workspace management requests, decoupled from Global Chat.
    case workspace(WorkspaceRequest)
}

nonisolated enum MobileChatResponse: Codable, Sendable {
    case paired
    case snapshot(MobileChatSnapshot)
    case job(MobileChatJob)
    case conversation(MobileChatConversation)
    case workspaceClosed
    case global(GlobalChatResponse)
    case failure(MobileChatFailure)
    case pushRegistered
    case workspace(WorkspaceResponse)
}

nonisolated enum MobileChatFailure: String, Codable, Sendable {
    case unauthorized, invalidRequest, notFound, busy, unavailable, storage
}

nonisolated enum MacAwakeStatus: String, Codable, Sendable {
    case keepingAwake, canSleep, off
}

nonisolated struct MobileChatSnapshot: Codable, Sendable {
    let repositories: [MobileChatRepository]
    let jobs: [MobileChatJob]
    let openWorkspaces: MobileChatOpenWorkspaces?
    let supportsWorkspaceTasks: Bool?
    let supportsClosingWorkspaces: Bool?
    let supportsGlobalChat: Bool?
    /// Whether this Mac answers `.subscribe`. Nil from older Macs.
    let supportsPush: Bool?
    /// Whether this Mac answers `.liveTerminal` and `.global(.terminalInput)`. Nil from older Macs.
    var supportsLiveTerminal: Bool? = nil
    /// Whether this phone may ask for `.terminalStream` now. Nil when it may not, and from older Macs.
    var supportsTerminalStream: Bool? = nil
    /// Whether this host answers `.workspace(...)` requests and `.workspaces` push frames. Nil from older hosts.
    var supportsWorkspaces: Bool? = nil
    /// Nil for older Macs and hosts without a Mac sleep assertion.
    let macAwakeStatus: MacAwakeStatus?

    init(
        repositories: [MobileChatRepository], jobs: [MobileChatJob], openWorkspaces: MobileChatOpenWorkspaces? = nil,
        supportsWorkspaceTasks: Bool? = nil, supportsClosingWorkspaces: Bool? = nil,
        supportsGlobalChat: Bool? = nil, supportsPush: Bool? = nil, supportsLiveTerminal: Bool? = nil,
        supportsTerminalStream: Bool? = nil, supportsWorkspaces: Bool? = nil, macAwakeStatus: MacAwakeStatus? = nil
    ) {
        self.repositories = repositories
        self.jobs = jobs
        self.openWorkspaces = openWorkspaces
        self.supportsWorkspaceTasks = supportsWorkspaceTasks
        self.supportsClosingWorkspaces = supportsClosingWorkspaces
        self.supportsGlobalChat = supportsGlobalChat
        self.supportsPush = supportsPush
        self.supportsLiveTerminal = supportsLiveTerminal
        self.supportsTerminalStream = supportsTerminalStream
        self.supportsWorkspaces = supportsWorkspaces
        self.macAwakeStatus = macAwakeStatus
    }
}

/// One frame of a `.subscribe` stream. `response` is the Mac's current answer for `topic`, the same value a
/// `.list`, `.workspace(.snapshot)`, or `.global(.snapshot)` request would return, so a phone applies it as it applies a poll.
/// A frame without a topic is a heartbeat: it proves the stream is up and says every change up to `sequence` was sent.
/// Sequences restart when the Mac relaunches, which `epoch` tells apart.
nonisolated struct MobileChatPush: Codable, Sendable {
    enum Topic: String, Codable, Sendable, CaseIterable { case list, global, workspaces }

    let epoch: UUID
    let sequence: Int64
    let topic: Topic?
    let response: MobileChatResponse?
}

/// A `.global` frame the phone received, handed to the chat screen to apply like a poll's answer.
nonisolated struct GlobalChatPushed: Identifiable, Sendable {
    let id = UUID()
    let response: GlobalChatResponse
}

nonisolated enum GlobalChatProvider: String, CaseIterable, Codable, Sendable {
    case codex, claude

    func canSelect(_ provider: Self, ownerChoice: Bool?) -> Bool {
        provider != self || ownerChoice != true
    }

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
    /// Marks every event up to `through` seen, plus each event in `ids`. A host that predates `ids` ignores them, so
    /// senders still advance `through` as far as the run of seen events allows.
    case markSeen(through: Int64, ids: [Int64]? = nil)
    /// `promptID` names the approval the preview is opened for; only a preview that names it can let the phone
    /// offer Allow. An older companion sends none, and the Mac reports its preview cut off.
    case terminal(workspaceID: UUID, surfaceID: UUID, promptID: UUID? = nil)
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
    /// Picks option `option` (an index, never text) on an agent's ask card.
    case choose(cardID: UUID, option: Int)
    /// Picks option `number` (1 to 9) in the question menu of prompt `promptID`. Sent only when the
    /// snapshot's `supportsPick` is set, so a Mac that cannot decode it is never asked.
    case pick(promptID: UUID, number: Int)
    /// Hides the conversation shown so far without ending it: Ultra keeps its provider session and every stored
    /// message. Sent only when the snapshot's `supportsClear` is set, so a Mac that cannot decode it is never asked.
    case clear(id: UUID)
    /// The uncommitted changes of one terminal's repository, read-only. Sent only when the snapshot's
    /// `supportsDiff` is set, so a Mac that cannot decode it is never asked.
    case diff(workspaceID: UUID, surfaceID: UUID)
    /// Adds a review comment on a line of the diff, the same comment the Review panel on the Mac holds. Answered
    /// with the refreshed `.diff`. The four actions below are sent only when the snapshot's `supportsDiffActions`
    /// is set, so a Mac that cannot decode them is never asked. Each returns the `worktree` of the diff it was chosen
    /// from, and the Mac refuses it as stale once the terminal is in another one. Nil from older phones.
    case reviewComment(workspaceID: UUID, surfaceID: UUID, filePath: String, startLine: Int, endLine: Int, text: String, worktree: String? = nil)
    case reviewRemoveComment(workspaceID: UUID, surfaceID: UUID, commentID: UUID, worktree: String? = nil)
    /// Sends every pending review comment to the agent as one message.
    case reviewSend(workspaceID: UUID, surfaceID: UUID, worktree: String? = nil)
    /// Sends the agent a message naming one changed file (and the owner's comments on it), asking it to fix it.
    case askToFix(workspaceID: UUID, surfaceID: UUID, filePath: String, worktree: String? = nil)
    /// Restores one tracked file to the last commit, only while the file still has the changes `revision` names. Never touches a path outside the terminal's repository.
    case revertFile(workspaceID: UUID, surfaceID: UUID, filePath: String, revision: String, worktree: String? = nil)
    /// Types `text` and/or presses `key` (`enter`, `escape` or `ctrl-c`) in a terminal whose agent waits for an
    /// answer. Sent only when the snapshot's `supportsInput` is set, so a Mac that cannot decode it is never asked.
    /// `promptID` binds the reply to the prompt the owner saw; the Mac refuses it once another prompt shows.
    case input(workspaceID: UUID, surfaceID: UUID, text: String? = nil, key: String? = nil, promptID: UUID? = nil)
    /// Types into one terminal from a live view. Sent only when the snapshot's `supportsLiveTerminal` is set, and
    /// answered only while the owner allows typing. The Mac delivers an `id` it has seen once, so a retried request
    /// never types twice.
    /// The answer is a snapshot when the Mac delivered it, `.stale` when the terminal is gone or showing a sign-in.
    case terminalInput(workspaceID: UUID, surfaceID: UUID, input: LiveTerminalInput, id: UUID)
    /// The current screen of a terminal for a live view, answered with `.liveTerminal`. A nil `surfaceID` names the
    /// workspace's focused terminal. Sent by the Mac host for each tick of a `.liveTerminal` stream, never by a phone.
    case liveScreen(workspaceID: UUID, surfaceID: UUID?)
    /// Launches a real Programa workspace on a new worktree for a granted repository directly from the phone,
    /// without going through an Ultron LLM turn.
    case launchTask(id: UUID, repositoryID: UUID, title: String, prompt: String, provider: GlobalChatProvider? = nil)
    /// Unified diff between versions of a published `.programa/recaps/<slug>` artifact. Sent only when the
    /// snapshot's `supportsArtifacts` is set, so a Mac that cannot decode it is never asked.
    case artifactDiff(workspaceID: UUID, surfaceID: UUID, slug: String, fromVersion: Int? = nil, toVersion: Int? = nil)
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
    case diff(GlobalChatDiff)
    /// Answers `.liveScreen` with a screen or an end, and `.terminalInput` with `.heartbeat`.
    case liveTerminal(LiveTerminalFrame)
    case failure(GlobalChatIssue)
}

nonisolated enum GlobalChatIssue: String, Codable, Sendable {
    case disabled, invalid, busy, stale, unavailable, providerUnavailable, signInRequired, storage
}

/// A connection failure can leave last-known content visible. A denial must clear it immediately.
nonisolated enum GlobalChatCache: Sendable {
    case empty
    case shared(GlobalChatSnapshot)
    case unavailable(GlobalChatIssue, lastKnown: GlobalChatSnapshot?)

    init() { self = .empty }

    var snapshot: GlobalChatSnapshot? {
        switch self {
        case .empty: nil
        case .shared(let value): value
        case .unavailable(_, let lastKnown): lastKnown
        }
    }

    var issue: GlobalChatIssue? {
        guard case .unavailable(let issue, _) = self else { return nil }
        return issue
    }

    mutating func receive(_ response: GlobalChatResponse) {
        switch response {
        case .snapshot(let value): self = .shared(value)
        case .failure(.disabled): self = .unavailable(.disabled, lastKnown: nil)
        case .failure(let issue): self = .unavailable(issue, lastKnown: snapshot)
        default: break
        }
    }
}

nonisolated struct GlobalChatTerminal: Codable, Sendable {
    let workspaceID: UUID
    let surfaceID: UUID
    let title: String
    let text: String
    /// False only when the request named the approval on screen and the Mac lets Allow through for it,
    /// that is, its hook reported the whole command. True for a request that names no approval or
    /// another one. Nil from older Macs, which a companion treats as cut off: it never offers Allow on
    /// a preview it cannot vouch for.
    var cutOff: Bool? = nil

    /// The most recent rows of the screen a preview shows, without the blank rows a TUI pads below its prompt.
    static let visibleLines = 120

    static func recent(_ text: String) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
        return lines.suffix(visibleLines).map { line in
            // A padded column can be hundreds of spaces. Only the trailing scalars matter.
            let scalars = line.unicodeScalars
            guard let last = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { return "" }
            return String(scalars[...last])
        }.joined(separator: "\n")
    }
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
    var seatName: String? = nil
    var seatRole: String? = nil
}

/// The tool call an agent asks permission for, as its hook reported it: the tool, the command or path it names,
/// and its other arguments. The values are shown to the owner as data and never run.
nonisolated struct ApprovalRequest: Codable, Sendable, Hashable {
    struct Argument: Codable, Sendable, Hashable {
        let name: String
        let value: String
    }

    let tool: String
    var command: String? = nil
    var path: String? = nil
    var arguments: [Argument]? = nil
}

nonisolated struct GlobalChatPrompt: Codable, Identifiable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case question, permission }
    let id: UUID
    let kind: Kind
    let text: String
    /// When the Mac first saw the prompt, so it sits in the conversation where it arrived. Nil from older Macs.
    var date: Date? = nil
    /// How many numbered options a question has, when the Mac could tell. Nil when unknown.
    var optionCount: Int? = nil
    /// The first question's option labels, in menu order, when the Mac could tell. Nil from older Macs.
    var optionLabels: [String]? = nil
    /// What the agent's hook reported it wants to do. Nil from older Macs and for agents whose hook reports none.
    var request: ApprovalRequest? = nil

    static let runPrefix = "Permission to run: "

    /// The command of an approval that reports one, else nil.
    var command: String? {
        kind == .permission && text.hasPrefix(Self.runPrefix) ? String(text.dropFirst(Self.runPrefix.count)) : nil
    }

    /// Whether the hook reported the approval's whole command, which its card shows in full, so Allow may
    /// answer it from the card. A cut command carries "…"; one with a hidden character carries the Mac's
    /// visible marker for it ("⟨U+200B⟩"), so the card does not read as the command either.
    var reportsWholeCommand: Bool {
        command.map { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.contains("…") && !$0.contains("⟨U+") } ?? false
    }
}

nonisolated struct GlobalChatAction: Codable, Identifiable, Sendable {
    let id: UUID
    let workspaceID: UUID
    let surfaceID: UUID
    let workspaceTitle: String
    let surfaceTitle: String
    let text: String
    /// Set on an offer to resume an agent that stopped at its usage limit.
    var usageLimit: GlobalChatUsageLimit? = nil
}

nonisolated struct GlobalChatUsageLimit: Codable, Sendable {
    /// Nil when the agent's notice gave no reset time Programa could read.
    let resetsAt: Date?
    let provider: GlobalChatProvider
    /// The notice line as the agent printed it; untrusted terminal text.
    let notice: String
    /// Set once the owner chose to resume: when the continue message goes out.
    var resumeAt: Date? = nil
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
    /// How this message was routed to a workspace or agent. Nil for unrouted messages or older Macs.
    enum RoutingSource: String, Codable, Sendable { case mention, classifier, reroute, llm }
    let id: UUID
    let role: Role
    let text: String
    let date: Date
    var provider: GlobalChatProvider? = nil
    var workspaceID: UUID? = nil
    var surfaceID: UUID? = nil
    var routedBy: RoutingSource? = nil
    var reroutedFromWorkspaceID: UUID? = nil
    /// True when the user message carried attached terminal output (untrusted excerpt); nil otherwise or from older Macs.
    var hasAttachedOutput: Bool? = nil
}

nonisolated enum UltronProofVerdict: String, Codable, Equatable, Sendable {
    case pass
    case fail
    case cannotTell = "cannot_tell"
}

nonisolated enum UltronProofKind: String, Codable, Equatable, Sendable {
    case build
    case test
    case browsee
    case ax
    case ci
    case command
}

nonisolated struct UltronProofReceipt: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: UltronProofKind
    let verdict: UltronProofVerdict
    let summary: String
    var command: String? = nil
    var exitCode: Int? = nil
    var artifactPath: String? = nil
    let recordedAt: Date

    init(
        id: String = UUID().uuidString,
        kind: UltronProofKind,
        verdict: UltronProofVerdict,
        summary: String,
        command: String? = nil,
        exitCode: Int? = nil,
        artifactPath: String? = nil,
        recordedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.verdict = verdict
        self.summary = summary
        self.command = command
        self.exitCode = exitCode
        self.artifactPath = artifactPath
        self.recordedAt = recordedAt
    }

    static func fromExitCode(
        _ exitCode: Int?,
        kind: UltronProofKind,
        command: String? = nil,
        summary: String,
        artifactPath: String? = nil,
        recordedAt: Date = Date()
    ) -> UltronProofReceipt {
        let verdict: UltronProofVerdict = switch exitCode {
        case .some(0): .pass
        case .some: .fail
        case .none: .cannotTell
        }
        return UltronProofReceipt(
            kind: kind,
            verdict: verdict,
            summary: summary,
            command: command,
            exitCode: exitCode,
            artifactPath: artifactPath,
            recordedAt: recordedAt
        )
    }

    /// Deterministic fail-closed rollup:
    /// - empty -> .cannotTell
    /// - any .fail -> .fail
    /// - any .cannotTell -> .cannotTell
    /// - all .pass -> .pass
    static func rollup(_ receipts: [UltronProofReceipt]) -> UltronProofVerdict {
        guard !receipts.isEmpty else { return .cannotTell }
        if receipts.contains(where: { $0.verdict == .fail }) {
            return .fail
        }
        if receipts.contains(where: { $0.verdict == .cannotTell }) {
            return .cannotTell
        }
        return .pass
    }
}

/// Deep-linkable item inside a `GlobalChatDigest` bucket so companions can jump directly to a workspace or surface.
nonisolated struct GlobalChatDigestEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let workspaceID: UUID
    let surfaceID: UUID?
    let title: String
    let detail: String?
    let seatName: String?
    var proofVerdict: UltronProofVerdict? = nil
    var proofReceipts: [UltronProofReceipt]? = nil
}

/// Structured live digest rolled up across workspaces and pinned compactly above the
/// Ultron composer on macOS, iOS, and Android.
nonisolated struct GlobalChatDigest: Codable, Equatable, Sendable {
    let headline: String
    let needsYou: Int
    let inProgress: Int
    let done: Int
    let needsYouItems: [String]
    let inProgressItems: [String]
    var needsYouEntries: [GlobalChatDigestEntry]? = nil
    var inProgressEntries: [GlobalChatDigestEntry]? = nil
    var doneEntries: [GlobalChatDigestEntry]? = nil
    var unverifiedDone: Int? = nil
    var failedProofs: Int? = nil
}

/// Durable record of a resolved decision across prompts, cards, and usage limits for the Needs-You history view.
nonisolated struct GlobalChatResolvedDecision: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case prompt, ask, followUp, task, ship, usageLimit
    }
    enum Resolver: String, Codable, Sendable {
        case companion, terminal, autopilot, system
        /// The desktop app's own approval buttons. `gate.resolve` refuses it from a client.
        case desktop
    }

    let id: UUID
    let kind: Kind
    let workspaceID: UUID?
    let surfaceID: UUID?
    let workspaceTitle: String
    let surfaceTitle: String?
    let summary: String
    let outcome: String
    let resolvedBy: Resolver
    let resolvedAt: Date
}

/// Summary of a versioned published artifact under `.programa/recaps/` for mobile browsing and version diffs.
nonisolated struct GlobalChatArtifactSummary: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(workspaceID.uuidString):\(slug)" }
    let workspaceID: UUID
    let surfaceID: UUID
    let workspaceTitle: String
    let slug: String
    let title: String
    let latestVersion: Int
    let versions: [Int]
    let summary: String?
    let updatedAt: Date
}

nonisolated struct GlobalChatSnapshot: Codable, Sendable {
    let messages: [GlobalChatMessage]
    let hasEarlier: Bool
    let workspaces: [GlobalChatWorkspace]
    let events: [GlobalChatEvent]
    let seenThrough: Int64
    /// Events above `seenThrough` that are already seen. Nil from a host that only keeps the cursor.
    var seenIDs: [Int64]? = nil
    let provider: GlobalChatProvider
    var providerChoice: Bool? = nil
    let providerRevision: UUID
    let persona: GlobalChatPersona?
    var identity: GlobalChatIdentity? = nil
    let busy: Bool
    let pendingAction: GlobalChatAction?
    let issue: GlobalChatIssue?
    /// Agents stopped at their usage limit, each offered or scheduled to resume.
    var usageLimits: [GlobalChatAction]? = nil
    /// Answered with `.deliver(actionID:)` or `.startTask(actionID:source:)` (Start) or `.dismiss(actionID:)` (Cancel), using its id.
    var pendingTask: GlobalChatTaskProposal? = nil
    /// The owner message whose turn `.stop(turnID:)` can end. Nil while idle, during an import, and from older Macs.
    var runningTurn: UUID? = nil
    /// Every card, live and settled. `pendingAction` and `pendingTask` repeat the live follow-up and
    /// task cards for companions that predate this field; a companion that reads `cards` ignores them.
    var cards: [GlobalChatCard]? = nil
    /// Whether this Mac accepts `.pick(promptID:number:)`. Nil from older Macs.
    var supportsPick: Bool? = nil
    /// Whether this Mac accepts `.clear(id:)`. Nil from older Macs.
    var supportsClear: Bool? = nil
    /// Whether this Mac accepts `.diff(workspaceID:surfaceID:)`. Nil from older Macs.
    var supportsDiff: Bool? = nil
    /// Whether this Mac accepts the review actions on `.diff`: comments, send, ask to fix and revert. Nil from older Macs.
    var supportsDiffActions: Bool? = nil
    /// Whether this Mac accepts `.input(workspaceID:surfaceID:text:key:)`. Nil from older Macs.
    var supportsInput: Bool? = nil
    /// Whether this Mac accepts `.subscribe(epoch:after:)` push streams. Nil from older Macs.
    var supportsPush: Bool? = nil
    /// Whether this Mac accepts `.liveTerminal(workspaceID:surfaceID:)` streams. Nil from older Macs.
    var supportsLiveTerminal: Bool? = nil
    /// Whether this Mac accepts `.launchTask(...)` directly from Mission Control. Nil from older Macs.
    var supportsDirectTaskLaunch: Bool? = nil
    /// Whether the paired iPhone is currently allowed to type into terminals on this Mac. Nil from older Macs.
    var allowsTerminalControl: Bool? = nil
    /// The last message Clear hid. A companion that sees it change drops the earlier pages it loaded. Nil before
    /// the first Clear and from older Macs.
    var clearedThrough: UUID? = nil
    /// Compact structured live digest (`{headline, needsYou, inProgress, done}`). Nil from older Macs.
    var digest: GlobalChatDigest? = nil
    /// Recent durable resolved decisions (prompts, cards, usage limits) for the Needs-You history view. Nil from older Macs.
    var resolvedDecisions: [GlobalChatResolvedDecision]? = nil
    /// Whether this Mac accepts `.artifactDiff(workspaceID:surfaceID:slug:fromVersion:toVersion:)`. Nil from older Macs.
    var supportsArtifacts: Bool? = nil
    /// Recent versioned published artifacts (`.programa/recaps/`) across open workspaces. Nil from older Macs.
    var artifacts: [GlobalChatArtifactSummary]? = nil
}

/// What became of a card. Only `GlobalChatCard.transition(to:)` moves a card from one state to
/// another, so a settled card can never show live buttons again.
nonisolated enum GlobalChatCardState: Codable, Equatable, Sendable {
    case pending
    /// The owner picked a reply; `choice` is the option, or the action taken (`send`, `start`, `ship`).
    case answered(choice: String)
    /// The same agent asked again; the newer card holds the question.
    case replaced
    /// What the card offered no longer holds: a new turn, a closed terminal, or a pull request that changed.
    case superseded
    /// Its source withdrew it: the agent closed its question, or the pull request closed unmerged.
    case closed
    /// The pull request merged.
    case shipped
    /// The owner declined: Don’t Send, Cancel, Hold or Dismiss.
    case dismissed
    /// The owner answered, but Programa did not type the reply.
    case failed(GlobalChatCardFailure)

    var isPending: Bool { self == .pending }
}

nonisolated enum GlobalChatCardFailure: String, Codable, Sendable {
    /// The terminal closed, or moved somewhere Ultra cannot reach.
    case terminalClosed
    /// The agent that asked is no longer the one running in that terminal.
    case agentChanged
    /// The agent was busy or not at its prompt, so typing would not have reached it as a reply.
    case notWaiting
    /// GitHub says the pull request is no longer open at the offered commit, or the checkout moved.
    case pullRequestChanged
    /// GitHub reports a check pending or failing.
    case checksNotPassing
    /// GitHub could not be asked, so nothing was typed.
    case unverified
}

nonisolated struct GlobalChatCard: Codable, Identifiable, Sendable {
    nonisolated enum Content: Codable, Sendable {
        case followUp(GlobalChatAction)
        case task(GlobalChatTaskProposal)
        case ship(GlobalChatShip)
        case ask(GlobalChatAsk)
        /// A card kind this build does not know. Never sent; the companion skips it.
        case unsupported
    }

    let id: UUID
    let date: Date
    var state: GlobalChatCardState
    let content: Content

    init(id: UUID, date: Date, state: GlobalChatCardState = .pending, content: Content) {
        self.id = id
        self.date = date
        self.state = state
        self.content = content
    }

    /// The state after `next`, or nil when the move is not allowed. A pending card can settle any
    /// way. A Ship card's answer is the one settled state that moves again, to the pull request's
    /// outcome; every other settled card stays as it is.
    func transition(to next: GlobalChatCardState) -> GlobalChatCardState? {
        switch (state, next, content) {
        case (.pending, .pending, _): nil
        case (.pending, _, _): next
        case (.answered, .shipped, .ship), (.answered, .closed, .ship), (.answered, .superseded, .ship): next
        default: nil
        }
    }

    /// A card kind or state added by a newer Mac decodes as an unsupported, settled card instead of
    /// failing the whole snapshot.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        date = try container.decode(Date.self, forKey: .date)
        let content = (try? container.decode(Content.self, forKey: .content)) ?? .unsupported
        self.content = content
        let state = try? container.decode(GlobalChatCardState.self, forKey: .state)
        if case .unsupported = content { self.state = .superseded } else { self.state = state ?? .superseded }
    }

    /// The terminal the card is about, if any.
    var target: (workspaceID: UUID, surfaceID: UUID)? {
        switch content {
        case let .followUp(action): (action.workspaceID, action.surfaceID)
        case let .ship(ship): (ship.workspaceID, ship.surfaceID)
        case let .ask(ask): (ask.workspaceID, ask.surfaceID)
        case .task, .unsupported: nil
        }
    }
}

/// A workspace's pull request is open and its checks passed. Ship types a fixed merge request,
/// pinned to `headSHA`, into the agent's terminal; Hold settles the card.
nonisolated struct GlobalChatShip: Codable, Sendable {
    let workspaceID: UUID
    let surfaceID: UUID
    let workspaceTitle: String
    let number: Int
    let label: String
    /// The 40-digit commit the checks passed on.
    let headSHA: String
}

/// A decision an agent asked the owner through `programa ask`. The chosen option is typed into the
/// agent's terminal as its reply.
nonisolated struct GlobalChatAsk: Codable, Sendable {
    static let maximumOptions = 5
    let workspaceID: UUID
    let surfaceID: UUID
    let workspaceTitle: String
    let surfaceTitle: String
    /// The agent that asked, shown beside the card so it never reads as Ultra's own question.
    let provider: GlobalChatProvider?
    let question: String
    let options: [String]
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

/// Pure state transitions shared between the iOS Global Chat view and macOS unit tests.
enum GlobalChatScreenState {
    /// A request's failure, shown until a later request clears it, and whether a poll or the owner's action hit it.
    struct BannerIssue: Equatable {
        enum Origin { case poll, action }

        let issue: GlobalChatIssue
        let origin: Origin
    }

    /// Whether earlier pages loaded under `previousMark` still belong above a snapshot cleared through `mark`.
    static func keepsLoadedPages(previousMark: UUID?, mark: UUID?, hasEarlier: Bool) -> Bool {
        hasEarlier && previousMark == mark
    }

    /// The banner once a request from `origin` succeeds. A poll clears only what a poll reported, so the background
    /// poll never hides why the owner's own action failed.
    static func banner(_ current: BannerIssue?, afterSuccessFrom origin: BannerIssue.Origin) -> BannerIssue? {
        origin == .poll && current?.origin == .action ? current : nil
    }

    /// The banner once a request from `origin` fails with `issue`. A failing poll leaves the owner's failed action
    /// showing, since the next good poll would clear the poll's banner and hide both.
    static func banner(_ current: BannerIssue?, afterFailure issue: GlobalChatIssue, from origin: BannerIssue.Origin) -> BannerIssue {
        if origin == .poll, let current, current.origin == .action { return current }
        return BannerIssue(issue: issue, origin: origin)
    }

    /// The attached workspace once the draft changes to `draft`. `excerpt` is the terminal output the draft carried,
    /// and `sending` whether a send emptied it. Adding output attaches its workspace, which pins that workspace's
    /// agent, so deleting or typing over the output detaches it; a workspace the owner picked stays. The output
    /// counts as present on the terms the send uses to find it.
    static func keptWorkspace(_ workspaceID: UUID?, afterDraftChangedTo draft: String, excerpt: String?, sending: Bool) -> UUID? {
        guard let excerpt, !sending, GlobalChatExcerpt(locating: excerpt, in: draft) == nil else { return workspaceID }
        return nil
    }
}
