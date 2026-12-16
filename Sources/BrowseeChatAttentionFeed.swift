import Foundation

/// Applies Browsee chat status to the Notifications list. A status reader hands it events; it keeps the consumer
/// state, shows and clears items, and decides whether an item may still open its chat.
///
/// No reader is wired yet: Browsee's signed chat status link (INC-1367) is not published. Until it is, nothing
/// calls `ingest` outside tests, and Programa behaves as if Browsee were absent.
@MainActor
final class BrowseeChatAttentionFeed {
    static let shared = BrowseeChatAttentionFeed()

    struct Environment {
        var show: @MainActor (BrowseeChatAttention.Item) -> Void
        var clear: @MainActor (UUID) -> Void
        /// Removes the row for exactly this request, leaving any newer row for the chat alone.
        var dismiss: @MainActor (BrowseeChatAttention.Request) -> Void
        /// Asks the reader for a fresh snapshot after missed updates.
        var requestSnapshot: @MainActor () -> Void
        /// Ask the producer to check and focus this exact request in one operation.
        var focusChat: @MainActor (BrowseeChatAttention.Request) -> FocusResult

        static let live = Environment(
            show: { TerminalNotificationStore.shared.showBrowseeChat($0) },
            clear: { TerminalNotificationStore.shared.clearBrowseeChat(chatID: $0) },
            dismiss: { TerminalNotificationStore.shared.clearBrowseeRequest($0) },
            requestSnapshot: {},
            focusChat: { _ in .unavailable }
        )
    }

    /// The producer's answer to a focus check.
    enum FocusResult: Equatable {
        /// The producer confirmed this exact request is current and focused its chat.
        case focused
        /// The producer says this request is no longer current (answered, withdrawn or replaced).
        case stale
        /// The producer refused to focus the chat.
        case denied
        /// No producer, or it is disconnected.
        case unavailable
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

    init(environment: Environment = .live) {
        self.environment = environment
    }

    func ingest(_ event: BrowseeChatAttention.Event) {
        let (next, effects) = BrowseeChatAttention.reduce(state, event)
        state = next
        for effect in effects {
            switch effect {
            case let .show(item): environment.show(item)
            case let .clear(chatID): environment.clear(chatID)
            case .resync: environment.requestSnapshot()
            }
        }
    }

    /// Opens the chat only if `request` is still its current waiting request locally and the producer confirms the
    /// same full request in one focus check. A locally stale request removes that row only, without asking the
    /// producer, so it can never act on, or bring back, the request that replaced it. A denied or unavailable
    /// producer leaves the item and opens nothing.
    @discardableResult
    func open(_ request: BrowseeChatAttention.Request) -> OpenOutcome {
        guard BrowseeChatAttention.isCurrent(request, in: state) else {
            environment.dismiss(request)
            return .stale
        }
        switch environment.focusChat(request) {
        case .focused:
            return .opened
        case .stale:
            // The producer callback can deliver a replacement before it returns.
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
