import Foundation

/// Decides which Browsee chats are waiting on the owner, from the read-only chat status that Browsee shares with
/// trusted apps. Events go in and list changes come out: no AppKit, no I/O, no transport.
///
/// Rules:
/// - A chat is identified by Browsee's opaque chat ID, and a waiting request by Browsee's opaque request ID, both
///   scoped to the reader connection and source session that reported them. A display title never keys anything.
/// - Programa's reader numbers its connections. Each event carries the number of the connection it arrived on, and
///   only the current connection counts, so nothing late from an earlier connection can open or restore anything.
/// - On a connection, a snapshot starts the source session and replaces everything known. After that, updates must
///   carry the same session and the next sequence number; a later snapshot of the same session must be newer.
///   Anything older is late and dropped, so a delayed snapshot or update cannot restore a cleared item.
/// - A sequence gap means an update was missed. Every item is cleared and the reader asks for a fresh snapshot; only
///   one at or after the update that revealed the gap is accepted.
/// - Losing the connection, a revoked access grant, or Browsee quitting clears every item until the next connection.
/// - A new request in the same chat replaces the old item. Opening an item rechecks it against current state, so a
///   stale or withdrawn request, including one kept from an earlier connection or session, never opens.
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
        let connection: UInt64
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
        /// The reader opened connection `connection`, numbered above every earlier one.
        case connected(connection: UInt64)
        case snapshot(connection: UInt64, session: String, sequence: UInt64, chats: [ChatStatus])
        case update(connection: UInt64, session: String, sequence: UInt64, chat: ChatStatus)
        /// Disconnected, access revoked, or Browsee quit.
        case unavailable(connection: UInt64)
    }

    struct State: Equatable, Sendable {
        enum Phase: Equatable, Sendable {
            case offline
            /// Connected; the first snapshot sets the session.
            case awaitingSnapshot
            case live(session: String, sequence: UInt64)
            /// Updates were missed; only a snapshot of `session` at or after `minimum`, the newest update seen since,
            /// is accepted.
            case resyncing(session: String, minimum: UInt64)
        }

        var connection: UInt64 = 0
        var phase: Phase = .offline
        var items: [UUID: Item] = [:]

        static let offline = State()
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

    static func reduce(_ state: State, _ event: Event) -> (state: State, effects: [Effect]) {
        var next = state
        switch event {
        case let .connected(connection):
            guard connection > state.connection else { return (state, []) }
            next = State(connection: connection, phase: .awaitingSnapshot, items: [:])
            return (next, clearing(state.items))

        case let .snapshot(connection, session, sequence, chats):
            guard connection == state.connection else { return (state, []) }
            guard acceptsSnapshot(session: session, sequence: sequence, in: state.phase) else {
                // A snapshot taken before the newest update seen while resyncing is stale: ask again.
                if case let .resyncing(current, _) = state.phase, current == session { return (state, [.resync]) }
                return (state, [])
            }
            next.phase = .live(session: session, sequence: sequence)
            next.items = [:]
            for chat in chats {
                if let item = item(for: chat, connection: connection, session: session) { next.items[chat.chatID] = item }
            }
            return (next, diff(from: state.items, to: next.items))

        case let .update(connection, session, sequence, chat):
            guard connection == state.connection else { return (state, []) }
            if case let .resyncing(current, minimum) = state.phase {
                // Raise the bar so the awaited snapshot reflects this update too.
                if current == session, sequence > minimum { next.phase = .resyncing(session: session, minimum: sequence) }
                return (next, [])
            }
            guard case let .live(current, last) = state.phase, current == session, sequence > last else {
                return (state, [])
            }
            guard sequence == last &+ 1 else {
                next.phase = .resyncing(session: session, minimum: sequence)
                next.items = [:]
                return (next, clearing(state.items) + [.resync])
            }
            next.phase = .live(session: session, sequence: sequence)
            next.items[chat.chatID] = item(for: chat, connection: connection, session: session)
            return (next, diff(from: state.items, to: next.items))

        case let .unavailable(connection):
            guard connection == state.connection else { return (state, []) }
            next.phase = .offline
            next.items = [:]
            return (next, clearing(state.items))
        }
    }

    /// True while `request` is still the chat's current waiting request on the connection and session that
    /// reported it.
    static func isCurrent(_ request: Request, in state: State) -> Bool {
        guard request.connection == state.connection, case let .live(session, _) = state.phase,
              session == request.session else { return false }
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

    private static func acceptsSnapshot(session: String, sequence: UInt64, in phase: State.Phase) -> Bool {
        switch phase {
        case .offline: false
        case .awaitingSnapshot: true
        case let .live(current, last): current == session && sequence > last
        case let .resyncing(current, minimum): current == session && sequence >= minimum
        }
    }

    private static func item(for chat: ChatStatus, connection: UInt64, session: String) -> Item? {
        guard case let .blocked(kind, requestID) = chat.phase,
              !requestID.isEmpty, requestID.utf8.count <= maximumRequestIDLength else { return nil }
        let request = Request(connection: connection, session: session, chatID: chat.chatID, requestID: requestID, kind: kind)
        return Item(request: request, title: displayTitle(chat.title))
    }

    /// A chat whose request IDs recur on a new connection or session still gets a fresh item, so a click kept from
    /// before can never match it.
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
