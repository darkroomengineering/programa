import AppKit
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class WaitingGatesTests: XCTestCase {
    private final class Deliveries: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []
        func add(_ message: String) { lock.withLock { messages.append(message) } }
        var all: [String] { lock.withLock { messages } }
    }

    private let workspace = UUID()
    private let surface = UUID()
    private var directory: URL!
    private var history: GlobalChatDecisionHistoryStore!
    private var store: WorkspaceApprovalGateStore!
    private var deliveries: Deliveries!
    private var openWorkspaces: Set<UUID> = []
    private var announcements: [String] = []
    private var opened = 0

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    private func makeGates(
        delivery: WorkspaceApprovalGateDeliveryStatus = .delivered,
        privateWorkspaces: Set<UUID> = []
    ) throws -> WaitingGates {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-waiting-gates-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        history = GlobalChatDecisionHistoryStore(fileURL: directory.appendingPathComponent("history.json"))
        let deliveries = Deliveries()
        self.deliveries = deliveries
        store = WorkspaceApprovalGateStore(
            fileURL: directory.appendingPathComponent("gates.json"),
            decisionHistory: history,
            isPrivateWorkspace: { privateWorkspaces.contains($0) },
            surfaceDeliverer: { _, _, message in
                deliveries.add(message)
                return delivery
            }
        )
        openWorkspaces = privateWorkspaces.union([workspace])
        return WaitingGates(
            store: store,
            locate: { [unowned self] gate in
                openWorkspaces.contains(gate.workspaceID)
                    ? .init(workspaceID: gate.workspaceID, surfaceID: gate.surfaceID, workspaceTitle: "Mission")
                    : nil
            },
            announce: { [unowned self] in announcements.append($0) }
        )
    }

    /// Each gate is a minute newer than the one opened before it.
    @discardableResult
    private func openGate(_ title: String, in workspaceID: UUID? = nil, supersede: Bool = false) throws -> UUID {
        opened += 1
        return try store.open(
            workspaceID: workspaceID ?? workspace,
            surfaceID: surface,
            title: title,
            summary: "Summary of \(title)",
            supersedePending: supersede,
            createdAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(opened) * 60)
        ).id
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool) async throws {
        for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), "timed out: \(what)", file: file, line: line)
    }

    private func titles(_ gates: WaitingGates) -> [String] { gates.rows.map(\.gate.title) }

    // MARK: - What is listed

    func testListsPendingGatesOfOpenWorkspacesNewestFirstAsTheyChange() async throws {
        let gates = try makeGates()
        XCTAssertEqual(titles(gates), [])
        try openGate("First")
        let second = try openGate("Second")
        try openGate("Elsewhere", in: UUID())
        try await wait("both gates") { titles(gates) == ["Second", "First"] }
        XCTAssertEqual(gates.rows.first?.place.workspaceTitle, "Mission")

        _ = try store.resolve(id: second, outcome: .hold, resolvedBy: .companion)
        try await wait("the settled gate leaves") { titles(gates) == ["First"] }
        try openGate("Third", supersede: true)
        try await wait("the superseded gate leaves") { titles(gates) == ["Third"] }

        openWorkspaces = []
        gates.refresh()
        XCTAssertEqual(titles(gates), [])
        XCTAssertEqual(announcements, [])
    }

    func testPrivateGateIsListedButItsDecisionIsNeverWrittenDown() async throws {
        let secret = UUID()
        let gates = try makeGates(privateWorkspaces: [secret])
        let id = try openGate("Private plan", in: secret)
        try openGate("Public plan")
        try await wait("both gates") { titles(gates) == ["Public plan", "Private plan"] }

        gates.approve(id)
        try await wait("the approved gate leaves") { titles(gates) == ["Public plan"] }
        XCTAssertEqual(store.gate(id: id)?.state, .approved(note: nil))
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("Private plan"), file.lastPathComponent)
        }
    }

    // MARK: - Decisions

    func testApproveAndHoldAreRecordedAsDesktopDecisionsAndTypeNothing() async throws {
        let gates = try makeGates()
        let approved = try openGate("Approve me")
        let held = try openGate("Hold me")
        try await wait("both gates") { gates.rows.count == 2 }

        gates.approve(approved)
        gates.approve(approved)
        gates.hold(held)
        try await wait("both leave") { gates.rows.isEmpty }
        XCTAssertEqual(store.gate(id: approved)?.state, .approved(note: nil))
        XCTAssertEqual(store.gate(id: approved)?.resolvedBy, .desktop)
        XCTAssertEqual(store.gate(id: held)?.state, .held)
        XCTAssertEqual(store.gate(id: held)?.resolvedBy, .desktop)
        XCTAssertEqual(deliveries.all, [])
        XCTAssertEqual(announcements, [])
    }

    func testRequestedChangesAreTypedToTheAgent() async throws {
        let gates = try makeGates()
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }

        gates.beginFeedback(id)
        gates.editFeedback(id, "Add a test")
        gates.sendFeedback(id)
        try await wait("the gate leaves") { gates.rows.isEmpty }
        XCTAssertEqual(store.gate(id: id)?.state, .changesRequested(feedback: "Add a test"))
        XCTAssertEqual(deliveries.all.count, 1)
        XCTAssertTrue(deliveries.all[0].contains("Add a test"))
    }

    func testFeedbackThatCannotBeSentWholeIsRefused() async throws {
        let gates = try makeGates()
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }

        gates.sendFeedback(id)
        XCTAssertEqual(gates.rows.first?.phase, .waiting)
        gates.beginFeedback(id)
        let limit = WorkspaceApprovalGateStore.maxDeliveredFeedbackBytes
        for refused in ["", " \n ", "\u{1B}\u{07}", String(repeating: "a", count: limit + 1), String(repeating: "あ", count: limit / 3 + 1)] {
            gates.editFeedback(id, refused)
            gates.sendFeedback(id)
            XCTAssertEqual(gates.rows.first?.phase, .composing(draft: refused))
        }
        XCTAssertNil(WaitingGate.problem(with: String(repeating: "a", count: limit)))
        XCTAssertEqual(store.gate(id: id)?.state, .pending)

        gates.cancelFeedback(id)
        XCTAssertEqual(gates.rows.first?.phase, .waiting)
    }

    func testFeedbackTheAgentDidNotGetStaysUntilDismissed() async throws {
        let gates = try makeGates(delivery: .skippedAuthPrompt)
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }
        gates.beginFeedback(id)
        gates.editFeedback(id, "Add a test")
        gates.sendFeedback(id)

        let ended = WaitingGate.Phase.ended(.notDelivered(.skippedAuthPrompt), feedback: "Add a test")
        try await wait("the outcome") { gates.rows.first?.phase == ended }
        XCTAssertEqual(announcements, [WaitingGates.message(for: .notDelivered(.skippedAuthPrompt))])
        gates.refresh()
        gates.approve(id)
        XCTAssertEqual(gates.rows.first?.phase, ended)
        gates.dismiss(id)
        XCTAssertTrue(gates.rows.isEmpty)
        gates.refresh()
        XCTAssertTrue(gates.rows.isEmpty)
    }

    func testOnlyAKeyHeldDownCountsAsARepeat() throws {
        func key(_ type: NSEvent.EventType, held: Bool) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: held, keyCode: 36
            ))
        }
        XCTAssertTrue(try key(.keyDown, held: true).isKeyRepeat)
        XCTAssertFalse(try key(.keyDown, held: false).isKeyRepeat)
        // AppKit raises when a mouse event is asked for `isARepeat`.
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        ))
        XCTAssertFalse(click.isKeyRepeat)
    }

    // MARK: - Someone else decides first

    func testLosingTheRaceShowsTheOtherDecision() async throws {
        let gates = try makeGates()
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }

        // Both land before the list hears of the first.
        _ = try store.resolve(id: id, outcome: .hold, resolvedBy: .companion)
        gates.approve(id)
        try await wait("the outcome") { gates.rows.first?.phase == .ended(.settledElsewhere(.held), feedback: nil) }
        XCTAssertEqual(store.gate(id: id)?.state, .held)
        XCTAssertEqual(store.gate(id: id)?.resolvedBy, .companion)
    }

    func testFeedbackBeingWrittenSurvivesNewGatesAndADecisionElsewhere() async throws {
        let gates = try makeGates()
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }
        gates.beginFeedback(id)
        gates.editFeedback(id, "Half a thought")

        try openGate("Newer")
        try await wait("the newer gate") { gates.rows.count == 2 }
        XCTAssertEqual(gates.rows.last?.phase, .composing(draft: "Half a thought"))

        _ = try store.resolve(id: id, outcome: .approve(), resolvedBy: .companion)
        try await wait("the outcome") {
            gates.rows.last?.phase == .ended(.settledElsewhere(.approved(note: nil)), feedback: "Half a thought")
        }
        XCTAssertEqual(deliveries.all, [])
    }
}
