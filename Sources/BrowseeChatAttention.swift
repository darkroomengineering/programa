import Foundation

/// Decides which Browsee chats are waiting on the owner, from the read-only chat status that Browsee shares with
/// trusted apps. Events go in and list changes come out: no AppKit, no I/O, no transport.
///
/// Rules:
/// - A chat is identified by Browsee's opaque chat ID, and a waiting request by Browsee's opaque request ID, both
///   scoped to the source session that reported them. A display title never keys anything.
/// - A snapshot starts or refreshes a source session and replaces everything known. Updates must carry the live
///   session and the next sequence number. Anything older than what was applied, or from a session that ended, is
///   late and dropped, so a delayed snapshot or update cannot restore a cleared item.
/// - A sequence gap means an update was missed. Every item is cleared and the reader asks for a fresh snapshot, so
///   no card stays actionable on state Programa did not see.
/// - Losing the connection, a revoked access grant, or Browsee quitting ends the session and clears every item.
/// - A new request in the same chat replaces the old item. Opening an item rechecks it against current state, so a
///   stale or withdrawn request, including one kept from an earlier session, never opens on behalf of another.
nonisolated enum BrowseeChatAttention {
    /// The status of one chat, in the Program Status Protocol's states. Carries no prompt, URL, output or token.
    enum Phase: Equatable, Sendable {
        case idle
        case working
        case blocked(ProgramStatusKind, requestID: String)
        case done
        case error
    }

    struct ChatStatus: Equatable, Sendable {
        let chatID: UUID
        let phase: Phase
        /// Present only when Browsee authorizes this destination to show the chat's title.
        var title: String? = nil
    }

    /// One waiting request. Opening the chat is allowed only while this exact value is still current.
    struct Request: Hashable, Sendable {
        let session: String
        let chatID: UUID
        let requestID: String
        let kind: ProgramStatusKind
    }

    struct Item: Equatable, Sendable {
        let request: Request
        let title: String?
    }

    enum Event: Equatable, Sendable {
        case snapshot(session: String, sequence: UInt64, chats: [ChatStatus])
        case update(session: String, sequence: UInt64, chat: ChatStatus)
        /// Disconnected, access revoked, or Browsee quit. The live session ends; nothing it sent later counts.
        case unavailable
    }

    /// What each session seen in this run may still deliver.
    enum Floor: Equatable, Sendable {
        /// Only snapshots and updates newer than this sequence.
        case after(UInt64)
        /// Nothing: the session ended.
        case closed
    }

    struct SessionFloor: Equatable, Sendable {
        let session: String
        let floor: Floor
    }

    struct State: Equatable, Sendable {
        enum Connection: Equatable, Sendable {
            case offline
            case live(session: String, sequence: UInt64)
        }

        var connection: Connection = .offline
        var items: [UUID: Item] = [:]
        /// Oldest first, at most `maximumRememberedSessions`.
        var floors: [SessionFloor] = []

        static let offline = State()

        func floor(for session: String) -> Floor? {
            floors.last { $0.session == session }?.floor
        }

        mutating func setFloor(_ floor: Floor, for session: String) {
            floors.removeAll { $0.session == session }
            floors.append(SessionFloor(session: session, floor: floor))
            if floors.count > BrowseeChatAttention.maximumRememberedSessions {
                floors.removeFirst(floors.count - BrowseeChatAttention.maximumRememberedSessions)
            }
        }
    }

    enum Effect: Equatable, Sendable {
        /// Show this item, replacing any item for the same chat.
        case show(Item)
        case clear(chatID: UUID)
        /// Updates were missed: the reader should request a fresh snapshot.
        case resync
    }

    static let maximumTitleLength = 120
    static let maximumRequestIDLength = 128
    static let maximumRememberedSessions = 32

    static func reduce(_ state: State, _ event: Event) -> (state: State, effects: [Effect]) {
        var next = state
        switch event {
        case let .snapshot(session, sequence, chats):
            guard accepts(session: session, sequence: sequence, in: state) else { return (state, []) }
            if case let .live(current, _) = state.connection, current != session {
                next.setFloor(.closed, for: current)
            }
            next.setFloor(.after(sequence), for: session)
            next.connection = .live(session: session, sequence: sequence)
            next.items = [:]
            for chat in chats {
                if let item = item(for: chat, session: session) { next.items[chat.chatID] = item }
            }
            return (next, diff(from: state.items, to: next.items))

        case let .update(session, sequence, chat):
            guard case let .live(current, last) = state.connection, current == session, sequence > last else {
                return (state, [])
            }
            guard sequence == last &+ 1 else {
                // Keep the floor at what was applied: a fresh snapshot of this session at or after the gap is welcome.
                next.connection = .offline
                next.items = [:]
                return (next, clearing(state.items) + [.resync])
            }
            next.connection = .live(session: session, sequence: sequence)
            next.setFloor(.after(sequence), for: session)
            next.items[chat.chatID] = item(for: chat, session: session)
            return (next, diff(from: state.items, to: next.items))

        case .unavailable:
            if case let .live(current, _) = state.connection {
                next.setFloor(.closed, for: current)
            }
            next.connection = .offline
            next.items = [:]
            return (next, clearing(state.items))
        }
    }

    /// True while `request` is still the chat's current waiting request on the live session that reported it.
    static func isCurrent(_ request: Request, in state: State) -> Bool {
        guard case let .live(session, _) = state.connection, session == request.session else { return false }
        return state.items[request.chatID]?.request == request
    }

    /// A title safe to show: one line, no control or text-direction characters, at most `maximumTitleLength`.
    static func displayTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.map { scalar -> Unicode.Scalar in
            CharacterSet.newlines.contains(scalar) ? " " : scalar
        }.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && !isDirectionFormatting(scalar)
        }
        let collapsed = String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > maximumTitleLength ? String(collapsed.prefix(maximumTitleLength - 1)) + "…" : collapsed
    }

    private static func accepts(session: String, sequence: UInt64, in state: State) -> Bool {
        switch state.floor(for: session) {
        case nil: true
        case .closed: false
        case let .after(applied): sequence > applied
        }
    }

    private static func item(for chat: ChatStatus, session: String) -> Item? {
        guard case let .blocked(kind, requestID) = chat.phase,
              !requestID.isEmpty, requestID.utf8.count <= maximumRequestIDLength else { return nil }
        let request = Request(session: session, chatID: chat.chatID, requestID: requestID, kind: kind)
        return Item(request: request, title: displayTitle(chat.title))
    }

    /// A chat whose request is unchanged across sessions still gets a fresh item, so a click kept from the earlier
    /// session can never match it.
    private static func diff(from previous: [UUID: Item], to next: [UUID: Item]) -> [Effect] {
        let cleared = previous.keys.filter { next[$0] == nil }.sorted { $0.uuidString < $1.uuidString }
        let shown = next.filter { previous[$0.key] != $0.value }.sorted { $0.key.uuidString < $1.key.uuidString }
        return cleared.map { .clear(chatID: $0) } + shown.map { .show($0.value) }
    }

    private static func clearing(_ items: [UUID: Item]) -> [Effect] {
        items.keys.sorted { $0.uuidString < $1.uuidString }.map { .clear(chatID: $0) }
    }

    /// Bidirectional formatting characters can make a title read differently from what it is.
    private static func isDirectionFormatting(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }
}
