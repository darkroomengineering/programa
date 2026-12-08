import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// When the owner is alerted: the reducer's batching and the outbox's limits, both on an injected clock.
final class GlobalChatAttentionTests: XCTestCase {
    private typealias Attention = GlobalChatAttention
    private let start = Date(timeIntervalSince1970: 2_000_000)
    private let settings = Attention.Settings(batchWindow: 5)

    private func prompt(_ body: String = "Question?", workspace: UUID = UUID(), surface: UUID = UUID()) -> Attention.Prompt {
        Attention.Prompt(
            promptID: UUID(), workspaceID: workspace, surfaceID: surface, workspaceTitle: "Site", agent: "Claude", body: body
        )
    }

    private func reduce(
        _ state: Attention.State, _ signal: Attention.Signal, at offset: TimeInterval = 0
    ) -> (state: Attention.State, effects: [Attention.Effect]) {
        Attention.reduce(state, signal, now: start.addingTimeInterval(offset), settings: settings)
    }

    func testAPromptWaitsOneWindowThenGoesOutAlone() {
        let first = prompt()
        let opened = reduce(.idle, .promptOpened(first))
        XCTAssertEqual(opened.effects, [.wake(at: start.addingTimeInterval(5))])
        XCTAssertEqual(reduce(opened.state, .tick, at: 4).effects, [])
        let due = reduce(opened.state, .tick, at: 5)
        XCTAssertEqual(due.effects, [.deliver(.prompt(first))])
        XCTAssertEqual(due.state, .idle)
    }

    func testThreePromptsInOneWindowBecomeOneBatch() {
        let prompts = (0..<3).map { _ in prompt() }
        var state = Attention.State.idle
        var wakes = 0
        for (index, item) in prompts.enumerated() {
            let step = reduce(state, .promptOpened(item), at: TimeInterval(index))
            wakes += step.effects.filter { if case .wake = $0 { true } else { false } }.count
            XCTAssertFalse(step.effects.contains { if case .deliver = $0 { true } else { false } })
            state = step.state
        }
        XCTAssertEqual(wakes, 1)
        XCTAssertEqual(reduce(state, .tick, at: 5).effects, [.deliver(.waiting(prompts))])
    }

    func testAPromptThatClosesBeforeTheBatchGoesOutIsLeftOut() {
        let kept = prompt()
        let answered = prompt()
        var state = reduce(.idle, .promptOpened(kept)).state
        state = reduce(state, .promptOpened(answered), at: 1).state
        state = reduce(state, .promptClosed(answered.promptID), at: 2).state
        XCTAssertEqual(reduce(state, .tick, at: 5).effects, [.deliver(.prompt(kept))])
    }

    func testEveryPromptClosedSendsNothing() {
        let only = prompt()
        let opened = reduce(.idle, .promptOpened(only))
        let closed = reduce(opened.state, .promptClosed(only.promptID), at: 1)
        XCTAssertEqual(closed.state, .idle)
        XCTAssertEqual(reduce(closed.state, .tick, at: 5).effects, [])
    }

    func testANewPromptOnTheSameTerminalReplacesTheOldOne() {
        let workspace = UUID(), surface = UUID()
        let old = prompt("Old?", workspace: workspace, surface: surface)
        let new = prompt("New?", workspace: workspace, surface: surface)
        var state = reduce(.idle, .promptOpened(old)).state
        state = reduce(state, .promptOpened(new), at: 1).state
        XCTAssertEqual(reduce(state, .tick, at: 5).effects, [.deliver(.prompt(new))])
    }

    func testAPromptArrivingAfterTheDeadlineFlushesTheOldBatchFirst() {
        let early = prompt()
        let late = prompt()
        let state = reduce(.idle, .promptOpened(early)).state
        let step = reduce(state, .promptOpened(late), at: 7)
        XCTAssertEqual(step.effects, [.deliver(.prompt(early)), .wake(at: start.addingTimeInterval(12))])
        XCTAssertEqual(step.state, .collecting(deadline: start.addingTimeInterval(12), prompts: [late]))
    }

    func testACloseStampedBeforeTheDeadlineCancelsEvenWhenTheTickRunsLater() {
        var core = GlobalChatOutboxCore()
        let only = prompt()
        _ = core.ingest(.promptOpened(only), now: start)
        XCTAssertEqual(core.ingest(.promptClosed(only.promptID), now: start.addingTimeInterval(4)), [])
        XCTAssertEqual(core.ingest(.tick, now: start.addingTimeInterval(6)), [])
        XCTAssertEqual(core.attention, .idle)
    }

    func testStalePromptsAreDroppedFromAnAlertAndABatchOfOneBecomesASinglePrompt() {
        let open = prompt(), gone = prompt(), alsoGone = prompt()
        XCTAssertEqual(
            Attention.Alert.waiting([open, gone]).keepingPrompts { $0.promptID == open.promptID }, .prompt(open)
        )
        XCTAssertEqual(
            Attention.Alert.waiting([open, gone, alsoGone]).keepingPrompts { $0.promptID != gone.promptID },
            .waiting([open, alsoGone])
        )
        XCTAssertNil(Attention.Alert.waiting([gone, alsoGone]).keepingPrompts { _ in false })
        XCTAssertNil(Attention.Alert.prompt(gone).keepingPrompts { _ in false })
    }

    func testACompletedTurnIsNotBatched() {
        let done = Attention.Terminal(workspaceID: UUID(), surfaceID: UUID(), workspaceTitle: "Site", agent: nil)
        let step = reduce(.idle, .turnCompleted(done))
        XCTAssertEqual(step.effects, [.deliver(.completed(done))])
        XCTAssertEqual(step.state, .idle)
    }

    func testABatchGoesOutAsOneAlertThatCountsTheAgents() throws {
        var core = GlobalChatOutboxCore()
        let prompts = (0..<3).map { _ in prompt() }
        for (index, item) in prompts.enumerated() {
            _ = core.ingest(.promptOpened(item), now: start.addingTimeInterval(TimeInterval(index)))
        }
        let effects = core.ingest(.tick, now: start.addingTimeInterval(5))
        guard case let .deliver(alert)? = effects.first else { return XCTFail("no alert") }
        let sent = try XCTUnwrap(core.admit(alert, now: start.addingTimeInterval(5)))
        XCTAssertTrue(sent.body.contains("3"))
        XCTAssertEqual(sent.collapseID, "waiting-\(prompts[0].promptID.uuidString)")
        XCTAssertNil(sent.category)
    }

    func testTwoBatchesDoNotShareACollapseID() throws {
        var core = GlobalChatOutboxCore()
        let first = try XCTUnwrap(core.admit(.waiting([prompt(), prompt()]), now: start))
        let second = try XCTUnwrap(core.admit(.waiting([prompt(), prompt()]), now: start.addingTimeInterval(30)))
        XCTAssertEqual(first.threadID, second.threadID)
        XCTAssertNotEqual(first.collapseID, second.collapseID)
    }

    func testASingleAlertKeepsTheShapeThePhoneOpens() throws {
        var core = GlobalChatOutboxCore()
        let only = prompt("Which branch?")
        let sent = try XCTUnwrap(core.admit(.prompt(only), now: start))
        XCTAssertEqual(sent.body, "Which branch?")
        XCTAssertEqual(sent.collapseID, "prompt-\(only.promptID.uuidString)")
        XCTAssertEqual(sent.threadID, only.workspaceID.uuidString)
        XCTAssertEqual(sent.userInfo["promptID"], only.promptID.uuidString)
        XCTAssertEqual(sent.userInfo["surfaceID"], only.surfaceID.uuidString)
    }

    func testAPromptAlertsOnlyOnce() {
        var core = GlobalChatOutboxCore()
        let only = prompt()
        XCTAssertNotNil(core.admit(.prompt(only), now: start))
        XCTAssertNil(core.admit(.prompt(only), now: start.addingTimeInterval(PhonePushLimiter.promptInterval + 1)))
    }

    func testABatchDropsPromptsTheLimiterAlreadyAdmitted() throws {
        var core = GlobalChatOutboxCore()
        let sent = prompt()
        let fresh = prompt()
        XCTAssertNotNil(core.admit(.prompt(sent), now: start))
        let batch = try XCTUnwrap(core.admit(.waiting([sent, fresh]), now: start.addingTimeInterval(1)))
        XCTAssertEqual(batch.collapseID, "prompt-\(fresh.promptID.uuidString)")
    }

    func testABatchCountsEveryAgentButUsesOneSlotOfTheCap() throws {
        var core = GlobalChatOutboxCore()
        let prompts = (0..<(PhonePushLimiter.windowLimit + 4)).map { _ in prompt() }
        let sent = try XCTUnwrap(core.admit(.waiting(prompts), now: start))
        XCTAssertTrue(sent.body.contains("\(prompts.count)"))
    }

    func testAlertsStayUnderTheWholeMacCap() {
        var core = GlobalChatOutboxCore()
        for _ in 0..<PhonePushLimiter.windowLimit {
            XCTAssertNotNil(core.admit(.waiting([prompt(), prompt()]), now: start))
        }
        XCTAssertNil(core.admit(.waiting([prompt(), prompt()]), now: start.addingTimeInterval(1)))
        XCTAssertNil(core.admit(.prompt(prompt()), now: start.addingTimeInterval(1)))
        XCTAssertNotNil(core.admit(.waiting([prompt(), prompt()]), now: start.addingTimeInterval(PhonePushLimiter.window)))
    }
}
