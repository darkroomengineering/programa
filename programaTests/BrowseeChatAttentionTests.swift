import Darwin
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Synthetic Browsee chat status only. No running apps or actual chats.
final class BrowseeChatAttentionTests: XCTestCase {
    private typealias Attention = BrowseeChatAttention

    private let chatA = UUID(uuidString: "00000000-0000-4000-8000-00000000000a")!
    private let chatB = UUID(uuidString: "00000000-0000-4000-8000-00000000000b")!

    private func blocked(_ chat: UUID, _ request: String, kind: ProgramStatusKind = .permission, title: String? = nil)
        -> Attention.ChatStatus {
        Attention.ChatStatus(chatID: chat, phase: .blocked(kind, requestID: request), title: title)
    }

    private func request(
        _ chat: UUID, _ id: String, kind: ProgramStatusKind = .permission, connection: UInt64 = 1, session: String = "s1"
    ) -> Attention.Request {
        Attention.Request(connection: connection, session: session, chatID: chat, requestID: id, kind: kind)
    }

    private func item(_ request: Attention.Request, title: String? = nil) -> Attention.Item {
        Attention.Item(request: request, title: title)
    }

    private func snapshot(_ sequence: UInt64, _ chats: [Attention.ChatStatus], connection: UInt64 = 1, session: String = "s1")
        -> Attention.Event {
        .snapshot(connection: connection, session: session, sequence: sequence, chats: chats)
    }

    private func update(_ sequence: UInt64, _ chat: Attention.ChatStatus, connection: UInt64 = 1, session: String = "s1")
        -> Attention.Event {
        .update(connection: connection, session: session, sequence: sequence, chat: chat)
    }

    /// Applies events in order and returns each event's effects.
    private final class Run {
        var state = Attention.State.offline
        func callAsFunction(_ event: Attention.Event) -> [Attention.Effect] {
            let result = Attention.reduce(state, event)
            state = result.state
            return result.effects
        }
    }

    private func connected(_ connection: UInt64 = 1) -> Run {
        let run = Run()
        _ = run(.connected(connection: connection))
        return run
    }

    // MARK: - One waiting chat

    func testSnapshotWithOneWaitingChatShowsOneItem() {
        let run = connected()
        let effects = run(snapshot(1, [blocked(chatA, "r1", title: "Deploy preview"), .init(chatID: chatB, phase: .working)]))
        XCTAssertEqual(effects, [.show(item(request(chatA, "r1"), title: "Deploy preview"))])
        XCTAssertTrue(Attention.isCurrent(request(chatA, "r1"), in: run.state))
    }

    func testUnauthorizedTitleStaysAbsent() {
        XCTAssertEqual(connected()(snapshot(1, [blocked(chatA, "r1")])), [.show(item(request(chatA, "r1")))])
    }

    func testNothingCountsBeforeAConnection() {
        let run = Run()
        XCTAssertEqual(run(snapshot(1, [blocked(chatA, "r1")], connection: 0)), [])
        XCTAssertEqual(run(update(1, blocked(chatA, "r1"), connection: 0)), [])
        XCTAssertTrue(run.state.items.isEmpty)
    }

    // MARK: - Duplicates and late delivery

    func testDuplicateUpdateAndRepeatedSnapshotChangeNothing() {
        let run = connected()
        _ = run(snapshot(1, [blocked(chatA, "r1")]))
        XCTAssertEqual(run(update(1, blocked(chatA, "r1"))), [])
        XCTAssertEqual(run(update(2, blocked(chatA, "r1"))), [])
        XCTAssertEqual(run(snapshot(2, [blocked(chatA, "r1")])), [])
        XCTAssertEqual(run(snapshot(3, [blocked(chatA, "r1")])), [])
    }

    func testLateUpdateOrForeignSessionIsDropped() {
        let run = connected()
        _ = run(snapshot(5, []))
        XCTAssertEqual(run(update(4, blocked(chatA, "late"))), [])
        XCTAssertEqual(run(update(6, blocked(chatA, "other"), session: "s0")), [])
        XCTAssertEqual(run(snapshot(9, [blocked(chatA, "other")], session: "s0")), [])
        XCTAssertTrue(run.state.items.isEmpty)
    }

    // MARK: - Resolution, replacement, missed updates

    func testResolutionElsewhereClearsItem() {
        for phase in [Attention.Phase.working, .idle, .done, .error] {
            let run = connected()
            _ = run(snapshot(1, [blocked(chatA, "r1")]))
            XCTAssertEqual(run(update(2, .init(chatID: chatA, phase: phase))), [.clear(chatID: chatA)], "\(phase)")
            XCTAssertFalse(Attention.isCurrent(request(chatA, "r1"), in: run.state))
        }
    }

    func testNewRequestReplacesOldAndOldCannotOpen() {
        let run = connected()
        _ = run(snapshot(1, [blocked(chatA, "r1")]))
        XCTAssertEqual(run(update(2, blocked(chatA, "r2", kind: .question))),
                       [.show(item(request(chatA, "r2", kind: .question)))])
        XCTAssertFalse(Attention.isCurrent(request(chatA, "r1"), in: run.state))
        XCTAssertTrue(Attention.isCurrent(request(chatA, "r2", kind: .question), in: run.state))
    }

    func testSequenceGapClearsEverythingAndAsksForSnapshot() {
        let run = connected()
        _ = run(snapshot(1, [blocked(chatA, "r1"), blocked(chatB, "r9")]))
        XCTAssertEqual(run(update(3, blocked(chatB, "r9"))), [.clear(chatID: chatA), .clear(chatID: chatB), .resync])
        XCTAssertFalse(Attention.isCurrent(request(chatB, "r9"), in: run.state))
    }

    /// Review regression: a snapshot older than the update that revealed the gap cannot restore resolved state.
    func testSnapshotOlderThanGapIsRefused() {
        let run = connected()
        _ = run(snapshot(1, [blocked(chatA, "r1")]))
        _ = run(update(3, .init(chatID: chatA, phase: .done)))
        XCTAssertEqual(run(snapshot(2, [blocked(chatA, "r1")])), [.resync])
        XCTAssertTrue(run.state.items.isEmpty)
        XCTAssertEqual(run(snapshot(3, [])), [])
        XCTAssertEqual(run.state.phase, .live(session: "s1", sequence: 3))
    }

    /// Review regression: updates seen while resyncing raise the bar, so an earlier snapshot cannot restore a request
    /// they resolved, and the reader is asked again.
    func testUpdatesWhileResyncingRaiseTheSnapshotMinimum() {
        let run = connected()
        _ = run(snapshot(1, [blocked(chatA, "r1")]))
        _ = run(update(3, blocked(chatA, "r1")))
        XCTAssertEqual(run(update(4, .init(chatID: chatA, phase: .done))), [])
        XCTAssertEqual(run(snapshot(3, [blocked(chatA, "r1")])), [.resync])
        XCTAssertTrue(run.state.items.isEmpty)
        XCTAssertEqual(run(snapshot(4, [])), [])
        XCTAssertEqual(run.state.phase, .live(session: "s1", sequence: 4))
    }

    /// Review regression: revocation while resyncing ends the connection; its snapshots stop counting.
    func testUnavailableWhileResyncingEndsConnection() {
        let run = connected()
        _ = run(snapshot(1, [blocked(chatA, "r1")]))
        _ = run(update(3, blocked(chatA, "r1")))
        XCTAssertEqual(run(.unavailable(connection: 1)), [])
        XCTAssertEqual(run(snapshot(9, [blocked(chatA, "r1")])), [])
        XCTAssertEqual(run.state.phase, .offline)
    }

    // MARK: - Disconnect, restart, revoked access

    func testUnavailableClearsEverythingAndLaterEventsFromThatConnectionAreIgnored() {
        // Disconnect, revoked access and Browsee quitting all arrive as `.unavailable`.
        let run = connected()
        _ = run(snapshot(1, [blocked(chatA, "r1")]))
        XCTAssertEqual(run(.unavailable(connection: 1)), [.clear(chatID: chatA)])
        XCTAssertEqual(run(update(2, blocked(chatA, "r1"))), [])
        XCTAssertEqual(run(snapshot(5, [blocked(chatA, "r1")])), [])
        XCTAssertTrue(run.state.items.isEmpty)
    }

    /// Review regression: however many reconnects happen, a late snapshot from an old connection is refused.
    func testLateSnapshotFromAnyEarlierConnectionIsRefused() {
        let run = Run()
        for connection in UInt64(1)...40 {
            _ = run(.connected(connection: connection))
            _ = run(snapshot(1, [], connection: connection, session: "s\(connection)"))
            _ = run(.unavailable(connection: connection))
        }
        _ = run(.connected(connection: 41))
        XCTAssertEqual(run(snapshot(99, [blocked(chatA, "r1")], connection: 1, session: "s1")), [])
        XCTAssertEqual(run(.connected(connection: 2)), [], "connection numbers only move forward")
        XCTAssertEqual(run.state.connection, 41)
    }

    func testReconnectReplacesPreviousConnection() {
        let run = connected()
        _ = run(snapshot(40, [blocked(chatA, "r1")]))
        XCTAssertEqual(run(.connected(connection: 2)), [.clear(chatID: chatA)])
        XCTAssertEqual(run(snapshot(1, [blocked(chatB, "r7")], connection: 2, session: "s2")),
                       [.show(item(request(chatB, "r7", connection: 2, session: "s2")))])
        XCTAssertEqual(run(update(2, blocked(chatA, "r8"), connection: 2, session: "s2")),
                       [.show(item(request(chatA, "r8", connection: 2, session: "s2")))])
    }

    // MARK: - Shared synthetic acceptance sequence (INC-1367)

    /// Steps 1 to 4 of the consumer checks shared with Mesinyer. Session A starts at snapshot 10 on connection 1;
    /// session B is a reconnect on connection 2.
    func testSharedAcceptanceSequence() {
        let chat = chatA
        let run = connected(1)
        let r1 = request(chat, "R1", session: "A")
        let r2 = request(chat, "R2", session: "A")

        // 1. One waiting chat shows one item; an identical update adds nothing.
        XCTAssertEqual(run(snapshot(10, [blocked(chat, "R1")], session: "A")), [.show(item(r1))])
        XCTAssertEqual(run(update(10, blocked(chat, "R1"), session: "A")), [])

        // 2. R2 replaces R1; the earlier item cannot open R2. Resolution clears; late 11 and delayed 10 cannot restore.
        XCTAssertEqual(run(update(11, blocked(chat, "R2"), session: "A")), [.show(item(r2))])
        XCTAssertFalse(Attention.isCurrent(r1, in: run.state))
        XCTAssertEqual(run(update(12, .init(chatID: chat, phase: .working), session: "A")), [.clear(chatID: chat)])
        XCTAssertEqual(run(update(11, blocked(chat, "R2"), session: "A")), [])
        XCTAssertEqual(run(snapshot(10, [blocked(chat, "R1")], session: "A")), [])
        XCTAssertTrue(run.state.items.isEmpty)

        // 3. Skip 13 and deliver 14: nothing is actionable and current state is requested. The delayed snapshot 10
        //    is still refused, and a fresh empty snapshot leaves no item.
        XCTAssertEqual(run(update(14, blocked(chat, "R3"), session: "A")), [.resync])
        XCTAssertFalse(Attention.isCurrent(request(chat, "R3", session: "A"), in: run.state))
        XCTAssertEqual(run(snapshot(10, [blocked(chat, "R1")], session: "A")), [.resync], "a delayed snapshot is refused and current state requested again")
        XCTAssertEqual(run(snapshot(14, [], session: "A")), [])
        XCTAssertTrue(run.state.items.isEmpty)

        // 4. Disconnect or revoke with R1 waiting. Nothing late from connection 1 counts. Reconnect as B with C and
        //    R1 again: a fresh item, and a click kept from A stays invalid.
        XCTAssertEqual(run(update(15, blocked(chat, "R1"), session: "A")), [.show(item(request(chat, "R1", session: "A")))])
        let keptFromA = request(chat, "R1", session: "A")
        XCTAssertEqual(run(.unavailable(connection: 1)), [.clear(chatID: chat)])
        XCTAssertEqual(run(update(16, blocked(chat, "R1"), session: "A")), [])
        XCTAssertEqual(run(snapshot(17, [blocked(chat, "R1")], session: "A")), [])
        XCTAssertFalse(Attention.isCurrent(keptFromA, in: run.state))
        _ = run(.connected(connection: 2))
        XCTAssertEqual(run(snapshot(18, [blocked(chat, "R1")], connection: 1, session: "A")), [])
        let fromB = request(chat, "R1", connection: 2, session: "B")
        XCTAssertEqual(run(snapshot(1, [blocked(chat, "R1")], connection: 2, session: "B")), [.show(item(fromB))])
        XCTAssertFalse(Attention.isCurrent(keptFromA, in: run.state), "a click kept from A stays invalid")
        XCTAssertTrue(Attention.isCurrent(fromB, in: run.state))
    }

    // MARK: - Boundary input

    func testOversizedOrEmptyRequestIDIsNotShown() {
        let long = String(repeating: "x", count: Attention.maximumRequestIDLength + 1)
        XCTAssertEqual(connected()(snapshot(1, [blocked(chatA, ""), blocked(chatB, long)])), [])
    }

    func testDisplayTitleIsOneSafeBoundedLine() {
        XCTAssertEqual(Attention.displayTitle("Fix\nlogin\u{202E}txt.exe\u{0007}"), "Fix logintxt.exe")
        XCTAssertNil(Attention.displayTitle(" \n\t "))
        XCTAssertNil(Attention.displayTitle(nil))
        let long = Attention.displayTitle(String(repeating: "a", count: 500))
        XCTAssertEqual(long?.count, Attention.maximumTitleLength)
        XCTAssertEqual(long?.last, "…")
    }

    // MARK: - Feed: recheck before open

    @MainActor
    private func assertOpen(_ feed: BrowseeChatAttentionFeed, _ request: Attention.Request,
                            _ expected: BrowseeChatAttentionFeed.OpenOutcome, _ message: String = "",
                            file: StaticString = #filePath, line: UInt = #line) async {
        let result = await feed.open(request)
        XCTAssertEqual(result, expected, message, file: file, line: line)
    }

    @MainActor
    func testFeedOpensOnlyCurrentRequest() async {
        var shown: [Attention.Item] = []
        var cleared: [UUID] = []
        var dismissed: [Attention.Request] = []
        var opened: [Attention.Request] = []
        var resyncs = 0
        var answer = BrowseeChatAttentionFeed.FocusResult.focused
        let feed = BrowseeChatAttentionFeed(environment: .init(
            show: { item, _ in shown.append(item) },
            clear: { cleared.append($0) },
            dismiss: { dismissed.append($0) },
            requestSnapshot: { resyncs += 1 },
            focusChat: { opened.append($0); return answer }
        ))

        feed.ingest(.connected(connection: 1))
        feed.ingest(snapshot(1, [blocked(chatA, "r1")]))
        await assertOpen(feed, request(chatA, "r1"), .opened)
        XCTAssertEqual(opened, [request(chatA, "r1")])

        answer = .unavailable
        await assertOpen(feed, request(chatA, "r1"), .failed)
        answer = .focused

        feed.ingest(update(2, blocked(chatA, "r2")))
        await assertOpen(feed, request(chatA, "r1"), .stale)
        XCTAssertEqual(opened.count, 2, "a replaced request must not open the chat for its replacement")
        XCTAssertEqual(dismissed, [request(chatA, "r1")], "only the stale row goes")
        let shownBeforeStaleClick = shown.count
        await assertOpen(feed, request(chatA, "r1"), .stale)
        XCTAssertEqual(shown.count, shownBeforeStaleClick, "a stale click never brings the replacement back")

        feed.ingest(.unavailable(connection: 1))
        XCTAssertEqual(cleared.last, chatA)
        await assertOpen(feed, request(chatA, "r2"), .stale)

        feed.ingest(.connected(connection: 2))
        feed.ingest(snapshot(1, [blocked(chatA, "r2")], connection: 2))
        await assertOpen(feed, request(chatA, "r2"), .stale, "a click kept from connection 1 stays invalid")
        await assertOpen(feed, request(chatA, "r2", connection: 2), .opened)
        XCTAssertEqual(opened.count, 3)

        feed.ingest(update(5, blocked(chatA, "r3"), connection: 2))
        XCTAssertEqual(resyncs, 1)
    }

    // MARK: - Feed: producer-side focus check

    /// A feed with one current request (connection 1, session s1, chat A, r1, permission) and a scripted producer.
    @MainActor
    private final class FocusHarness {
        var asked: [Attention.Request] = []
        var dismissed: [Attention.Request] = []
        var answer = BrowseeChatAttentionFeed.FocusResult.focused
        lazy var feed: BrowseeChatAttentionFeed = BrowseeChatAttentionFeed(environment: .init(
            show: { _, _ in },
            clear: { _ in },
            dismiss: { [unowned self] in dismissed.append($0) },
            requestSnapshot: {},
            focusChat: { [unowned self] in
                asked.append($0)
                if let eventDuringFocus { feed.ingest(eventDuringFocus) }
                return answer
            }
        ))
        var eventDuringFocus: Attention.Event?
    }

    @MainActor
    private func focusHarness(_ chats: [Attention.ChatStatus]) -> FocusHarness {
        let harness = FocusHarness()
        harness.feed.ingest(.connected(connection: 1))
        harness.feed.ingest(snapshot(1, chats))
        return harness
    }

    @MainActor
    func testFocusCheckCarriesTheCompleteRequestIdentity() async {
        let harness = focusHarness([blocked(chatA, "r1", kind: .question)])
        let exact = request(chatA, "r1", kind: .question)
        await assertOpen(harness.feed, exact, .opened)
        XCTAssertEqual(harness.asked.count, 1, "exactly one producer check")
        XCTAssertEqual(harness.asked.first, exact)
        XCTAssertTrue(harness.dismissed.isEmpty)
    }

    @MainActor
    func testReplacedOrMismatchedRequestNeverReachesTheProducer() async {
        let harness = focusHarness([blocked(chatA, "r1")])
        harness.feed.ingest(update(2, blocked(chatA, "r2")))
        // Replaced request, and the right ID with the wrong kind or session, are all stale locally.
        await assertOpen(harness.feed, request(chatA, "r1"), .stale)
        await assertOpen(harness.feed, request(chatA, "r2", kind: .question), .stale)
        await assertOpen(harness.feed, request(chatA, "r2", session: "s0"), .stale)
        XCTAssertTrue(harness.asked.isEmpty, "a stale request must not be sent to the producer")
        XCTAssertEqual(harness.dismissed.count, 3)
        await assertOpen(harness.feed, request(chatA, "r2"), .opened)
        XCTAssertEqual(harness.asked, [request(chatA, "r2")])
    }

    @MainActor
    func testProducerSayingStaleDismissesOnlyThatRequest() async {
        let harness = focusHarness([blocked(chatA, "r1")])
        harness.answer = .stale
        await assertOpen(harness.feed, request(chatA, "r1"), .stale)
        XCTAssertEqual(harness.dismissed, [request(chatA, "r1")])
        await assertOpen(harness.feed, request(chatA, "r1"), .stale)
        XCTAssertEqual(harness.asked, [request(chatA, "r1")])
    }

    @MainActor
    func testProducerStaleResponsePreservesReplacementDuringFocus() async {
        let harness = focusHarness([blocked(chatA, "r1")])
        harness.answer = .stale
        harness.eventDuringFocus = update(2, blocked(chatA, "r2"))
        await assertOpen(harness.feed, request(chatA, "r1"), .stale)
        XCTAssertEqual(harness.dismissed, [request(chatA, "r1")])
        XCTAssertEqual(harness.feed.state.items[chatA]?.request, request(chatA, "r2"))
    }

    @MainActor
    func testDeniedOrDisconnectedProducerFailsClosedAndKeepsTheItem() async {
        let harness = focusHarness([blocked(chatA, "r1")])
        for answer in [BrowseeChatAttentionFeed.FocusResult.denied, .unavailable] {
            harness.answer = answer
            await assertOpen(harness.feed, request(chatA, "r1"), .failed, "\(answer)")
        }
        XCTAssertTrue(harness.dismissed.isEmpty, "a refusal is not staleness: the row stays")
        harness.answer = .focused
        await assertOpen(harness.feed, request(chatA, "r1"), .opened, "the request is still current")

        harness.feed.ingest(.unavailable(connection: 1))
        harness.asked.removeAll()
        await assertOpen(harness.feed, request(chatA, "r1"), .stale)
        XCTAssertTrue(harness.asked.isEmpty, "a disconnected feed never reaches the producer")
    }

    /// The test host does not connect to other apps.
    @MainActor
    func testLiveEnvironmentFailsClosedWithoutAProducer() async {
        let live = BrowseeChatAttentionFeed.Environment.live
        let result = await live.focusChat(request(chatA, "r1"))
        XCTAssertEqual(result, .unavailable)
    }

    // MARK: - Local stream and replay

    @MainActor
    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private func nextLine(_ fd: Int32) async throws -> [String: Any] {
        var bytes = Data()
        try await waitFor {
            var byte: UInt8 = 0
            while recv(fd, &byte, 1, MSG_DONTWAIT) == 1 {
                if byte == 10 { return true }
                bytes.append(byte)
            }
            return false
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    @MainActor
    func testLocalStreamRefreshFocusAndWithdrawal() async throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            return XCTFail("Cannot make isolated socket pair")
        }
        let reader = descriptors[0], writer = descriptors[1]
        defer { close(reader); close(writer) }
        func sendLine(_ text: String) {
            let bytes = Data(text.utf8)
            XCTAssertEqual(bytes.withUnsafeBytes { write(writer, $0.baseAddress, $0.count) }, bytes.count)
        }
        let client = BrowseeStatusClient(connect: { dup(reader) })
        defer { client.stop() }
        let session = UUID(), requestID = UUID()
        var shown: [Attention.Item] = []
        var cleared: [UUID] = []
        let feed = BrowseeChatAttentionFeed(environment: .init(
            show: { item, _ in shown.append(item) }, clear: { cleared.append($0) }, dismiss: { _ in },
            requestSnapshot: { client.refresh() },
            focusChat: { request in
                await client.focus(sourceSessionId: session, chatId: request.chatID,
                                   requestId: requestID, kind: request.kind.rawValue)
            }
        ))
        client.start { feed.receive($0) }
        let chat = #"{"chatId":"\#(chatA)","phase":"blocked","kind":"permission","requestId":"\#(requestID)"}"#
        let snapshot = #"{"v":1,"type":"snapshot","sourceSessionId":"\#(session)","sequence":1,"chats":[\#(chat)]}"#
        sendLine(String(snapshot.prefix(10)))
        sendLine(String(snapshot.dropFirst(10)) + "\n" + snapshot + "\n")
        try await waitFor { !shown.isEmpty }
        let exact = request(chatA, requestID.uuidString, session: session.uuidString)
        XCTAssertEqual(shown, [item(exact)])

        sendLine(#"{"v":1,"type":"update","sourceSessionId":"\#(session)","sequence":3,"chat":\#(chat)}"# + "\n")
        let refresh = try await nextLine(writer)
        XCTAssertEqual(refresh["type"] as? String, "refresh")
        XCTAssertEqual(cleared, [chatA])
        XCTAssertFalse(feed.beginOpening(exact))
        sendLine(snapshot.replacingOccurrences(of: #""sequence":1"#, with: #""sequence":3"#) + "\n")
        try await waitFor { shown.count == 2 }

        let focus = Task { await feed.open(exact) }
        let frame = try await nextLine(writer)
        XCTAssertEqual(Set(frame.keys), ["v", "type", "sourceSessionId", "chatId", "requestId", "kind", "callId"])
        XCTAssertEqual(frame["type"] as? String, "focus")
        XCTAssertEqual(frame["sourceSessionId"] as? String, session.uuidString)
        XCTAssertEqual(frame["chatId"] as? String, chatA.uuidString)
        XCTAssertEqual(frame["requestId"] as? String, requestID.uuidString)
        XCTAssertEqual(frame["kind"] as? String, "permission")
        let call = try XCTUnwrap(frame["callId"] as? String)
        sendLine(#"{"v":1,"type":"focusResult","callId":"\#(UUID())","result":"stale"}"# + "\n")
        sendLine(#"{"v":1,"type":"focusResult","callId":"\#(call)","result":"focused"}"# + "\n")
        let result = await focus.value
        XCTAssertEqual(result, .opened)

        let pending = Task { await feed.open(exact) }
        _ = try await nextLine(writer)
        shutdown(writer, SHUT_RDWR)
        let outcome = await pending.value
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(feed.state.items.isEmpty)
        XCTAssertEqual(cleared, [chatA, chatA])
        XCTAssertFalse(feed.beginOpening(exact))
    }

    @MainActor
    func testOnlyPendingFocusDenialWithdrawsTheStream() async throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            return XCTFail("Cannot make isolated socket pair")
        }
        let reader = descriptors[0], writer = descriptors[1]
        defer { close(reader); close(writer) }
        func send(_ line: String) {
            let bytes = Data((line + "\n").utf8)
            XCTAssertEqual(bytes.withUnsafeBytes { write(writer, $0.baseAddress, $0.count) }, bytes.count)
        }
        let client = BrowseeStatusClient(connect: { dup(reader) })
        defer { client.stop() }
        let session = UUID(), requestID = UUID()
        let chat = chatA
        var events: [BrowseeStatusClient.Event] = []
        client.start { events.append($0) }
        send(#"{"v":1,"type":"snapshot","sourceSessionId":"\#(session)","sequence":1,"chats":[]}"#)
        try await waitFor { events.count == 1 }

        func focus() -> Task<BrowseeStatusClient.FocusResult, Never> {
            Task { await client.focus(sourceSessionId: session, chatId: chat, requestId: requestID, kind: "permission") }
        }
        let first = focus()
        let firstFrame = try await nextLine(writer)
        let old = try XCTUnwrap(firstFrame["callId"] as? String)
        send(#"{"v":1,"type":"focusResult","callId":"\#(old)","result":"focused"}"#)
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome, .focused)

        let second = focus()
        let secondFrame = try await nextLine(writer)
        let current = try XCTUnwrap(secondFrame["callId"] as? String)
        let other = focus()
        _ = try await nextLine(writer)
        for late in [old, UUID().uuidString] {
            send(#"{"v":1,"type":"focusResult","callId":"\#(late)","result":"denied"}"#)
        }
        send(#"{"v":1,"type":"focusResult","callId":"\#(current)","result":"denied"}"#)
        let denied = await second.value
        let cancelled = await other.value
        XCTAssertEqual(denied, .denied)
        XCTAssertEqual(cancelled, .unavailable)
        XCTAssertEqual(events, [.snapshot(sourceSessionId: session, sequence: 1, chats: []), .disconnected])
    }

    func testInvalidWireFramesAreRejected() {
        let valid = #"{"v":1,"type":"update","sourceSessionId":"\#(UUID())","sequence":2,"chat":{"chatId":"\#(chatA)","phase":"blocked","kind":"auth","requestId":"\#(UUID())"}}"#
        for (match, replacement) in [
            (#""v":1"#, #""v":2"#), (#""sequence":2"#, #""sequence":0"#),
            ("blocked", "working"), ("blocked", "unknown"), ("auth", "invalid"), ("requestId", "missing")
        ] {
            let bytes = Data(valid.replacingOccurrences(of: match, with: replacement).utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(BrowseeStatusClient.Frame.self, from: bytes))
        }
    }

    // MARK: - Notifications list

    @MainActor
    func testConfirmedInterruptedWaitRetainsItsOriginalTimeOnlyForThatEpisode() {
        let store = TerminalNotificationStore.shared
        store.replaceNotificationsForTesting([])
        defer { store.replaceNotificationsForTesting([]) }
        let feed = BrowseeChatAttentionFeed()
        let start = Date(timeIntervalSince1970: 1_000)
        let same = blocked(chatA, "r1")
        let other = blocked(chatB, "r2")
        feed.ingest(.connected(connection: 1))
        feed.ingest(snapshot(1, [same, other]), now: start)
        feed.ingest(update(3, blocked(chatB, "replacement")))
        XCTAssertTrue(store.notifications.isEmpty)
        feed.ingest(snapshot(3, [same, blocked(chatB, "replacement")]), now: start + 5)
        XCTAssertEqual(store.notifications.first { $0.browseeRequest?.chatID == chatA }?.createdAt, start)
        XCTAssertEqual(store.notifications.first { $0.browseeRequest?.chatID == chatB }?.createdAt, start + 5)

        feed.ingest(update(5, same))
        feed.ingest(snapshot(5, []))
        feed.ingest(update(6, same), now: start + 10)
        XCTAssertEqual(store.notifications.first?.createdAt, start + 10, "an omission discards previous timing")

        feed.ingest(update(8, same))
        feed.ingest(.unavailable(connection: 1))
        feed.ingest(.connected(connection: 2))
        feed.ingest(snapshot(1, [same], connection: 2), now: start + 15)
        XCTAssertEqual(store.notifications.first?.createdAt, start + 15, "connection lifetimes are independent")
    }

    @MainActor
    func testStoreShowsOneItemPerChatOutsideWorkspaceCounts() {
        let store = TerminalNotificationStore.shared
        store.replaceNotificationsForTesting([])
        defer { store.replaceNotificationsForTesting([]) }
        let workspace = UUID()

        store.showBrowseeChat(item(request(chatA, "r1"), title: "Checkout flow"))
        store.showBrowseeChat(item(request(chatA, "r1"), title: "Checkout flow"))
        XCTAssertEqual(store.notifications.count, 1, "a duplicate does not add a second item")
        let first = store.notifications[0]
        XCTAssertNil(first.tabId)
        XCTAssertEqual(first.title, "Checkout flow")
        XCTAssertEqual(first.promptKind, .permission)
        XCTAssertEqual(store.unreadCount(forTabId: workspace), 0)

        store.showBrowseeChat(item(request(chatA, "r2", kind: .auth)))
        XCTAssertEqual(store.notifications.count, 1, "a new request replaces the chat's item")
        XCTAssertEqual(store.notifications[0].browseeRequest, request(chatA, "r2", kind: .auth))
        XCTAssertNotEqual(store.notifications[0].id, first.id)

        store.clearBrowseeRequest(request(chatA, "r1"))
        XCTAssertEqual(store.notifications.count, 1, "clearing a stale request keeps the newer row")
        store.clearBrowseeChat(chatID: chatA)
        XCTAssertTrue(store.notifications.isEmpty)
    }
}
