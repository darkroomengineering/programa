import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Synthetic Browsee chat status only: no socket, no Browsee, no real chat.
final class BrowseeChatAttentionTests: XCTestCase {
    private typealias Attention = BrowseeChatAttention

    private let chatA = UUID(uuidString: "00000000-0000-4000-8000-00000000000a")!
    private let chatB = UUID(uuidString: "00000000-0000-4000-8000-00000000000b")!

    private func blocked(_ chat: UUID, _ request: String, kind: ProgramStatusKind = .permission, title: String? = nil)
        -> Attention.ChatStatus {
        Attention.ChatStatus(chatID: chat, phase: .blocked(kind, requestID: request), title: title)
    }

    private func request(
        _ chat: UUID, _ id: String, kind: ProgramStatusKind = .permission, session: String = "s1"
    ) -> Attention.Request {
        Attention.Request(session: session, chatID: chat, requestID: id, kind: kind)
    }

    private func run(_ events: [Attention.Event], from start: Attention.State = .offline)
        -> (state: Attention.State, effects: [[Attention.Effect]]) {
        var state = start
        var all: [[Attention.Effect]] = []
        for event in events {
            let result = Attention.reduce(state, event)
            state = result.state
            all.append(result.effects)
        }
        return (state, all)
    }

    // MARK: - One waiting chat

    func testSnapshotWithOneWaitingChatShowsOneItem() {
        let result = run([.snapshot(session: "s1", sequence: 1, chats: [
            blocked(chatA, "r1", title: "Deploy preview"),
            Attention.ChatStatus(chatID: chatB, phase: .working),
        ])])

        XCTAssertEqual(result.effects[0], [.show(Attention.Item(request: request(chatA, "r1"), title: "Deploy preview"))])
        XCTAssertTrue(Attention.isCurrent(request(chatA, "r1"), in: result.state))
    }

    func testUnauthorizedTitleStaysAbsent() {
        let result = run([.snapshot(session: "s1", sequence: 1, chats: [blocked(chatA, "r1")])])
        XCTAssertEqual(result.effects[0], [.show(Attention.Item(request: request(chatA, "r1"), title: nil))])
    }

    // MARK: - Duplicates and late delivery

    func testDuplicateUpdateAndRepeatedSnapshotChangeNothing() {
        let result = run([
            .snapshot(session: "s1", sequence: 1, chats: [blocked(chatA, "r1")]),
            .update(session: "s1", sequence: 1, chat: blocked(chatA, "r1")),
            .update(session: "s1", sequence: 2, chat: blocked(chatA, "r1")),
            .snapshot(session: "s1", sequence: 2, chats: [blocked(chatA, "r1")]),
        ])
        XCTAssertEqual(result.effects[1], [])
        XCTAssertEqual(result.effects[2], [])
        XCTAssertEqual(result.effects[3], [])
    }

    func testLateUpdateFromOlderSequenceOrSessionIsDropped() {
        let result = run([
            .snapshot(session: "s2", sequence: 5, chats: []),
            .update(session: "s2", sequence: 4, chat: blocked(chatA, "late")),
            .update(session: "s1", sequence: 6, chat: blocked(chatA, "old-session")),
        ])
        XCTAssertEqual(result.effects[1], [])
        XCTAssertEqual(result.effects[2], [])
        XCTAssertFalse(Attention.isCurrent(request(chatA, "late", session: "s2"), in: result.state))
        XCTAssertTrue(result.state.items.isEmpty)
    }

    func testUpdateWhileOfflineIsDropped() {
        let result = run([.update(session: "s1", sequence: 1, chat: blocked(chatA, "r1"))])
        XCTAssertEqual(result.state.connection, .offline)
        XCTAssertEqual(result.effects[0], [])
    }

    // MARK: - Resolution, replacement, missed updates

    func testResolutionElsewhereClearsItem() {
        for phase in [Attention.Phase.working, .idle, .done, .error] {
            let result = run([
                .snapshot(session: "s1", sequence: 1, chats: [blocked(chatA, "r1")]),
                .update(session: "s1", sequence: 2, chat: Attention.ChatStatus(chatID: chatA, phase: phase)),
            ])
            XCTAssertEqual(result.effects[1], [.clear(chatID: chatA)], "\(phase)")
            XCTAssertFalse(Attention.isCurrent(request(chatA, "r1"), in: result.state))
        }
    }

    func testNewRequestReplacesOldAndOldCannotOpen() {
        let result = run([
            .snapshot(session: "s1", sequence: 1, chats: [blocked(chatA, "r1")]),
            .update(session: "s1", sequence: 2, chat: blocked(chatA, "r2", kind: .question)),
        ])
        XCTAssertEqual(result.effects[1], [.show(Attention.Item(request: request(chatA, "r2", kind: .question), title: nil))])
        XCTAssertFalse(Attention.isCurrent(request(chatA, "r1"), in: result.state))
        XCTAssertTrue(Attention.isCurrent(request(chatA, "r2", kind: .question), in: result.state))
    }

    func testSequenceGapClearsEverythingAndAsksForSnapshot() {
        let result = run([
            .snapshot(session: "s1", sequence: 1, chats: [blocked(chatA, "r1"), blocked(chatB, "r9")]),
            .update(session: "s1", sequence: 3, chat: blocked(chatB, "r9")),
        ])
        XCTAssertEqual(result.state.connection, .offline)
        let effects = result.effects[1]
        XCTAssertEqual(Set(effects.compactMap { if case let .clear(id) = $0 { id } else { nil } }), [chatA, chatB])
        XCTAssertEqual(effects.last, .resync)
    }

    // MARK: - Disconnect, restart, revoked access

    func testUnavailableClearsEverythingAndLaterUpdatesAreIgnored() {
        // Disconnect, revoked access and Browsee quitting all arrive as `.unavailable`.
        let result = run([
            .snapshot(session: "s1", sequence: 1, chats: [blocked(chatA, "r1")]),
            .unavailable,
            .update(session: "s1", sequence: 2, chat: blocked(chatA, "r1")),
        ])
        XCTAssertEqual(result.effects[1], [.clear(chatID: chatA)])
        XCTAssertEqual(result.effects[2], [])
        XCTAssertEqual(result.state.connection, .offline)
    }

    func testRestartSnapshotReplacesPreviousSession() {
        let result = run([
            .snapshot(session: "s1", sequence: 40, chats: [blocked(chatA, "r1")]),
            .snapshot(session: "s2", sequence: 1, chats: [blocked(chatB, "r7")]),
            .update(session: "s2", sequence: 2, chat: blocked(chatA, "r8")),
        ])
        XCTAssertEqual(result.effects[1], [
            .clear(chatID: chatA),
            .show(Attention.Item(request: request(chatB, "r7", session: "s2"), title: nil)),
        ])
        XCTAssertEqual(result.effects[2], [.show(Attention.Item(request: request(chatA, "r8", session: "s2"), title: nil))])
    }

    // MARK: - Boundary input

    func testOversizedOrEmptyRequestIDIsNotShown() {
        let long = String(repeating: "x", count: Attention.maximumRequestIDLength + 1)
        let result = run([.snapshot(session: "s1", sequence: 1, chats: [blocked(chatA, ""), blocked(chatB, long)])])
        XCTAssertEqual(result.effects[0], [])
    }

    func testDisplayTitleIsOneSafeBoundedLine() {
        XCTAssertEqual(Attention.displayTitle("Fix\nlogin\u{202E}txt.exe\u{0007}"), "Fix logintxt.exe")
        XCTAssertNil(Attention.displayTitle(" \n\t "))
        XCTAssertNil(Attention.displayTitle(nil))
        let long = Attention.displayTitle(String(repeating: "a", count: 500))
        XCTAssertEqual(long?.count, Attention.maximumTitleLength)
        XCTAssertEqual(long?.last, "…")
    }

    // MARK: - Shared synthetic acceptance sequence (INC-1367)

    /// Steps 1 to 4 of the consumer checks shared with Mesinyer. Session A starts at snapshot 10; B is a reconnect.
    func testSharedAcceptanceSequence() {
        let chat = chatA
        var state = Attention.State.offline
        func step(_ event: Attention.Event) -> [Attention.Effect] {
            let result = Attention.reduce(state, event)
            state = result.state
            return result.effects
        }
        let r1 = request(chat, "R1", session: "A")
        let r2 = request(chat, "R2", session: "A")

        // 1. One waiting chat shows one item; an identical update adds nothing.
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 10, chats: [blocked(chat, "R1")])),
                       [.show(Attention.Item(request: r1, title: nil))])
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 10, chats: [blocked(chat, "R1")])), [])

        // 2. R2 replaces R1; the earlier item cannot open R2. Resolution clears; late 11 and delayed 10 cannot restore.
        XCTAssertEqual(step(.update(session: "A", sequence: 11, chat: blocked(chat, "R2"))),
                       [.show(Attention.Item(request: r2, title: nil))])
        XCTAssertFalse(Attention.isCurrent(r1, in: state))
        XCTAssertEqual(step(.update(session: "A", sequence: 12, chat: .init(chatID: chat, phase: .working))),
                       [.clear(chatID: chat)])
        XCTAssertEqual(step(.update(session: "A", sequence: 11, chat: blocked(chat, "R2"))), [])
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 10, chats: [blocked(chat, "R1")])), [])
        XCTAssertTrue(state.items.isEmpty)

        // 3. A missed update (here 14 skipped, 15 delivered, after a refresh at 13 so an item is pending) leaves nothing
        //    actionable and requests a resync. A fresh empty snapshot leaves nothing; the delayed 10 is still refused.
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 13, chats: [blocked(chat, "R3")])),
                       [.show(Attention.Item(request: request(chat, "R3", session: "A"), title: nil))])
        XCTAssertEqual(step(.update(session: "A", sequence: 15, chat: blocked(chat, "R3"))),
                       [.clear(chatID: chat), .resync])
        XCTAssertFalse(Attention.isCurrent(request(chat, "R3", session: "A"), in: state))
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 10, chats: [blocked(chat, "R1")])), [])
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 15, chats: [])), [])
        XCTAssertTrue(state.items.isEmpty)

        // 4. Disconnect or revoke with R1 waiting. Nothing late from A counts; reconnect as B with C and R1 again.
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 16, chats: [blocked(chat, "R1")])).count, 1)
        let keptFromA = request(chat, "R1", session: "A")
        XCTAssertEqual(step(.unavailable), [.clear(chatID: chat)])
        XCTAssertEqual(step(.update(session: "A", sequence: 17, chat: blocked(chat, "R1"))), [])
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 18, chats: [blocked(chat, "R1")])), [])
        XCTAssertFalse(Attention.isCurrent(keptFromA, in: state))
        let fromB = request(chat, "R1", session: "B")
        XCTAssertEqual(step(.snapshot(session: "B", sequence: 1, chats: [blocked(chat, "R1")])),
                       [.show(Attention.Item(request: fromB, title: nil))])
        XCTAssertFalse(Attention.isCurrent(keptFromA, in: state), "a click kept from A stays invalid")
        XCTAssertTrue(Attention.isCurrent(fromB, in: state))
        XCTAssertEqual(step(.snapshot(session: "A", sequence: 99, chats: [])), [], "A cannot clear B's items either")
    }

    func testRememberedSessionsAreBounded() {
        var state = Attention.State.offline
        for index in 0...(Attention.maximumRememberedSessions + 5) {
            state = Attention.reduce(state, .snapshot(session: "s\(index)", sequence: 1, chats: [])).state
        }
        XCTAssertEqual(state.floors.count, Attention.maximumRememberedSessions)
    }

    // MARK: - Feed: recheck before open

    @MainActor
    func testFeedOpensOnlyCurrentRequest() {
        var shown: [Attention.Item] = []
        var cleared: [UUID] = []
        var opened: [UUID] = []
        var resyncs = 0
        let feed = BrowseeChatAttentionFeed(environment: .init(
            show: { shown.append($0) },
            clear: { cleared.append($0) },
            requestSnapshot: { resyncs += 1 },
            openChat: { opened.append($0) }
        ))

        feed.ingest(.snapshot(session: "s1", sequence: 1, chats: [blocked(chatA, "r1")]))
        XCTAssertEqual(feed.open(request(chatA, "r1")), .opened)
        XCTAssertEqual(opened, [chatA])

        feed.ingest(.update(session: "s1", sequence: 2, chat: blocked(chatA, "r2")))
        XCTAssertEqual(feed.open(request(chatA, "r1")), .stale)
        XCTAssertEqual(opened, [chatA], "a replaced request must not open the chat for its replacement")
        XCTAssertEqual(shown.last?.request, request(chatA, "r2"))

        feed.ingest(.unavailable)
        XCTAssertEqual(feed.open(request(chatA, "r2")), .stale)
        XCTAssertEqual(cleared.last, chatA)
        XCTAssertEqual(opened, [chatA])

        feed.ingest(.snapshot(session: "s2", sequence: 1, chats: [blocked(chatA, "r2")]))
        XCTAssertEqual(feed.open(request(chatA, "r2")), .stale, "a click kept from session s1 stays invalid in s2")
        XCTAssertEqual(feed.open(request(chatA, "r2", session: "s2")), .opened)
        XCTAssertEqual(opened, [chatA, chatA])

        feed.ingest(.update(session: "s2", sequence: 5, chat: blocked(chatA, "r3")))
        XCTAssertEqual(resyncs, 1)
    }

    // MARK: - Notifications list

    @MainActor
    func testStoreShowsOneItemPerChatOutsideWorkspaceCounts() {
        let store = TerminalNotificationStore.shared
        store.replaceNotificationsForTesting([])
        defer { store.replaceNotificationsForTesting([]) }
        let workspace = UUID()

        store.showBrowseeChat(Attention.Item(request: request(chatA, "r1"), title: "Checkout flow"))
        store.showBrowseeChat(Attention.Item(request: request(chatA, "r1"), title: "Checkout flow"))
        XCTAssertEqual(store.notifications.count, 1, "a duplicate does not add a second item")
        let first = store.notifications[0]
        XCTAssertNil(first.tabId)
        XCTAssertEqual(first.title, "Checkout flow")
        XCTAssertEqual(first.promptKind, .permission)
        XCTAssertEqual(store.unreadCount(forTabId: workspace), 0)

        store.showBrowseeChat(Attention.Item(request: request(chatA, "r2", kind: .auth), title: nil))
        XCTAssertEqual(store.notifications.count, 1, "a new request replaces the chat's item")
        XCTAssertEqual(store.notifications[0].browseeRequest, request(chatA, "r2", kind: .auth))
        XCTAssertNotEqual(store.notifications[0].id, first.id)

        store.clearBrowseeChat(chatID: chatA)
        XCTAssertTrue(store.notifications.isEmpty)
    }
}
