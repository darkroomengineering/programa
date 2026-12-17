import Foundation

/// Applies Browsee chat status to the Notifications list. A status reader hands it events; it keeps the consumer
/// state, shows and clears items, and decides whether an item may still open its chat.
@MainActor
final class BrowseeChatAttentionFeed {
    static let shared = BrowseeChatAttentionFeed()
    private static let client = BrowseeStatusClient()
    typealias FocusResult = BrowseeStatusClient.FocusResult

    struct Environment {
        var show: @MainActor (BrowseeChatAttention.Item, Date) -> Void
        var clear: @MainActor (UUID) -> Void
        /// Removes the row for exactly this request, leaving any newer row for the chat alone.
        var dismiss: @MainActor (BrowseeChatAttention.Request) -> Void
        /// Asks the reader for a fresh snapshot after missed updates.
        var requestSnapshot: @MainActor () -> Void
        /// Ask the producer to check and focus this exact request in one operation.
        var focusChat: @MainActor (BrowseeChatAttention.Request) async -> FocusResult

        static let live = Environment(
            show: { TerminalNotificationStore.shared.showBrowseeChat($0, now: $1) },
            clear: { TerminalNotificationStore.shared.clearBrowseeChat(chatID: $0) },
            dismiss: { TerminalNotificationStore.shared.clearBrowseeRequest($0) },
            requestSnapshot: { client.refresh() },
            focusChat: { request in
                guard let session = UUID(uuidString: request.session),
                      let id = UUID(uuidString: request.requestID) else { return .unavailable }
                return await client.focus(sourceSessionId: session, chatId: request.chatID,
                                          requestId: id, kind: request.kind.rawValue)
            }
        )
    }

    static func start() {
        client.start { shared.receive($0) }
    }

    static func stop() {
        client.stop()
    }

    enum OpenOutcome: Equatable {
        case opened
        /// The request was answered, withdrawn or replaced. Its item is gone.
        case stale
        /// The request is current, but Browsee could not be asked to open it. The item stays.
        case failed
    }

    private let environment: Environment
    private(set) var state: BrowseeChatAttention.State = .offline
    private var firstSeen: [BrowseeChatAttention.Request: Date] = [:]

    init(environment: Environment = .live) {
        self.environment = environment
    }

    func receive(_ event: BrowseeStatusClient.Event) {
        switch event {
        case let .snapshot(session, sequence, chats):
            if case .offline = state.phase { ingest(.connected(connection: state.connection + 1)) }
            ingest(.snapshot(connection: state.connection, session: session.uuidString,
                             sequence: sequence, chats: chats.map(Self.project)))
        case let .update(session, sequence, chat):
            ingest(.update(connection: state.connection, session: session.uuidString,
                           sequence: sequence, chat: Self.project(chat)))
        case .disconnected:
            ingest(.unavailable(connection: state.connection))
        }
    }

    private static func project(_ chat: BrowseeStatusClient.Chat) -> BrowseeChatAttention.ChatStatus {
        let phase: BrowseeChatAttention.Phase
        switch chat.phase {
        case "blocked":
            if let kind = chat.kind.flatMap(ProgramStatusKind.init(rawValue:)), let id = chat.requestId {
                phase = .blocked(kind, requestID: id.uuidString)
            } else {
                phase = .error
            }
        case "working": phase = .working
        case "idle": phase = .idle
        case "done": phase = .done
        default: phase = .error
        }
        return .init(chatID: chat.chatId, phase: phase)
    }

    func ingest(_ event: BrowseeChatAttention.Event, now: Date = Date()) {
        let (next, effects) = BrowseeChatAttention.reduce(state, event)
        // A gap removes the rows but not the age of an interrupted wait.
        // Even before the recovery snapshot, a newer update can retire that wait.
        if case .resyncing = next.phase {
            if next.phase != state.phase, case let .update(_, _, _, chat) = event {
                firstSeen = firstSeen.filter { request, _ in
                    request.chatID != chat.chatID || chat.phase == .blocked(request.kind, requestID: request.requestID)
                }
            }
        } else if !firstSeen.isEmpty {
            firstSeen = firstSeen.filter { next.items[$0.key.chatID]?.request == $0.key }
        }
        state = next
        for effect in effects {
            switch effect {
            case let .show(item):
                let observed = firstSeen[item.request] ?? now
                firstSeen[item.request] = observed
                environment.show(item, observed)
            case let .clear(chatID): environment.clear(chatID)
            case .resync: environment.requestSnapshot()
            }
        }
    }

    /// Notification navigation must decide immediately whether to try the next row.
    /// Once a current click is accepted, wait for Browsee without blocking the UI.
    func beginOpening(_ request: BrowseeChatAttention.Request) -> Bool {
        guard BrowseeChatAttention.isCurrent(request, in: state) else {
            environment.dismiss(request)
            return false
        }
        Task { await open(request) }
        return true
    }

    /// Opens the chat only if `request` is still its current waiting request locally and the producer confirms the
    /// same full request in one focus check. A locally stale request removes that row only, without asking the
    /// producer, so it can never act on, or bring back, the request that replaced it. A denied or unavailable
    /// producer leaves the item and opens nothing.
    @discardableResult
    func open(_ request: BrowseeChatAttention.Request) async -> OpenOutcome {
        guard BrowseeChatAttention.isCurrent(request, in: state) else {
            environment.dismiss(request)
            return .stale
        }
        switch await environment.focusChat(request) {
        case .focused:
            return .opened
        case .stale:
            // The producer callback can deliver a replacement before it returns.
            firstSeen[request] = nil
            if BrowseeChatAttention.isCurrent(request, in: state) {
                state.items.removeValue(forKey: request.chatID)
            }
            environment.dismiss(request)
            return .stale
        case .denied, .unavailable:
            return .failed
        }
    }
}
