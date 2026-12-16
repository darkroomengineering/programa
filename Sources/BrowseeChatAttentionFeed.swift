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
        /// Asks Browsee to open the chat; false when Browsee is missing or cannot be asked.
        var openChat: @MainActor (UUID) -> Bool

        static let live = Environment(
            show: { TerminalNotificationStore.shared.showBrowseeChat($0) },
            clear: { TerminalNotificationStore.shared.clearBrowseeChat(chatID: $0) },
            dismiss: { TerminalNotificationStore.shared.clearBrowseeRequest($0) },
            requestSnapshot: {},
            openChat: { AppDelegate.shared?.openBrowseeChat(id: $0) == true }
        )
    }

    enum OpenOutcome: Equatable {
        case opened
        /// The request was answered, withdrawn or replaced, or Browsee is unavailable. Its item is gone.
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

    /// Opens the chat only if `request` is still its current waiting request. Otherwise removes that stale row only,
    /// so it can never act on, or bring back, the request that replaced it.
    @discardableResult
    func open(_ request: BrowseeChatAttention.Request) -> OpenOutcome {
        guard BrowseeChatAttention.isCurrent(request, in: state) else {
            environment.dismiss(request)
            return .stale
        }
        return environment.openChat(request.chatID) ? .opened : .failed
    }
}
