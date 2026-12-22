import AppKit
import SwiftUI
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
    /// The double-click intervals under way while `holdsIntervals` is set. Otherwise each is over at once.
    private var intervals: [@MainActor () -> Void] = []
    private var holdsIntervals = false

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    private func makeGates(
        delivery: WorkspaceApprovalGateDeliveryStatus = .delivered,
        privateWorkspaces: Set<UUID> = [],
        realIntervals: Bool = false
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
        let locate: @MainActor (WorkspaceApprovalGate) -> WaitingGate.Place? = { [unowned self] gate in
            openWorkspaces.contains(gate.workspaceID)
                ? .init(workspaceID: gate.workspaceID, surfaceID: gate.surfaceID, workspaceTitle: "Mission")
                : nil
        }
        let announce: @MainActor (String) -> Void = { [unowned self] in announcements.append($0) }
        if realIntervals { return WaitingGates(store: store, locate: locate, announce: announce) }
        return WaitingGates(
            store: store,
            locate: locate,
            announce: announce,
            afterDoubleClick: { [unowned self] done in
                if holdsIntervals { intervals.append(done) } else { done() }
            }
        )
    }

    private func finishIntervals() {
        let due = intervals
        intervals = []
        for done in due { done() }
    }

    /// Each gate is a minute newer than the one opened before it.
    @discardableResult
    private func openGate(
        _ title: String, summary: String = "Step finished", prLabel: String? = nil,
        in workspaceID: UUID? = nil, supersede: Bool = false
    ) throws -> UUID {
        opened += 1
        return try store.open(
            workspaceID: workspaceID ?? workspace,
            surfaceID: surface,
            title: title,
            summary: summary,
            prLabel: prLabel,
            supersedePending: supersede,
            createdAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(opened) * 60)
        ).id
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool) async throws {
        for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), "timed out: \(what)", file: file, line: line)
    }

    private func titles(_ gates: WaitingGates) -> [String] { gates.rows.map(\.gate.title) }

    /// Draws the section in a window that never goes on screen, at its own height as the scroll
    /// views around it do. Keep the window while it is measured.
    private func draw(_ gates: WaitingGates, width: CGFloat, compact: Bool) -> NSWindow {
        let host = NSHostingView(
            rootView: WaitingGateSection(gates: gates, compact: compact)
                .frame(width: width)
                .fixedSize(horizontal: false, vertical: true)
        )
        host.safeAreaRegions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 900), styleMask: .borderless, backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    /// The section's height once drawing it no longer changes it.
    private func settledHeight(_ window: NSWindow, file: StaticString = #filePath, line: UInt = #line) async throws -> CGFloat {
        let host = try XCTUnwrap(window.contentView, file: file, line: line)
        var last: CGFloat = -1, stable = 0
        for _ in 0..<100 where stable < 3 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            let next = host.fittingSize.height
            stable = next == last ? stable + 1 : 0
            last = next
        }
        XCTAssertEqual(stable, 3, "the section never settled", file: file, line: line)
        return last
    }

    private func rowHeight(
        _ title: String = "Gate", summary: String, width: CGFloat, compact: Bool, in gates: WaitingGates
    ) async throws -> CGFloat {
        let id = try openGate(title, summary: summary)
        try await wait("the gate") { gates.rows.map(\.id) == [id] }
        let height = try await settledHeight(draw(gates, width: width, compact: compact))
        _ = try store.resolve(id: id, outcome: .hold, resolvedBy: .companion)
        try await wait("the gate leaves") { gates.rows.isEmpty }
        return height
    }

    /// Whether the row offers the rest of its summary, which makes it taller than a row with three
    /// lines and nothing more to show.
    private func offersMore(_ summary: String, width: CGFloat, compact: Bool, in gates: WaitingGates) async throws -> Bool {
        let nothingMore = try await rowHeight(summary: "a\nb\nc", width: width, compact: compact, in: gates)
        return try await rowHeight(summary: summary, width: width, compact: compact, in: gates) > nothingMore + 8
    }

    /// Draws the section the way the popover does, in a window that takes the keyboard without going
    /// on screen: far outside every display and fully transparent.
    private func drawForKeyboard(_ gates: WaitingGates) async throws -> NSWindow {
        let host = NSHostingView(
            rootView: ScrollView {
                LazyVStack(alignment: .leading) { WaitingGateSection(gates: gates, compact: true) }.padding(12)
            }
            .frame(width: 440, height: 480)
        )
        host.safeAreaRegions = []
        let window = KeyboardWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 440, height: 480),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        window.makeFirstResponder(host)
        try await Task.sleep(for: .milliseconds(300))
        return window
    }

    private func tab(_ window: NSWindow, times: Int = 1) async throws {
        for _ in 0..<times {
            window.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func type(_ text: String, in window: NSWindow) async throws {
        for character in text.map(String.init) {
            for kind in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: kind, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: character,
                    charactersIgnoringModifiers: character, isARepeat: false,
                    keyCode: [" ": 49, "\r": 36, "h": 4, "i": 34][character] ?? 0
                )))
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Whether something in the drawn list has the keyboard. The popover ignores plain keys otherwise.
    private func listHasKeyboard(_ window: NSWindow) -> Bool {
        let responders = sequence(first: window.firstResponder, next: { $0?.nextResponder }).prefix { $0 != nil }
        return responders.contains { $0 === window.contentView }
    }

    private func picture(_ window: NSWindow) throws -> Data {
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return try XCTUnwrap(image.tiffRepresentation)
    }

    // MARK: - Keyboard

    func testRequestChangesFromTheKeyboardPutsTheKeyboardInTheFeedbackField() async throws {
        let gates = try makeGates(delivery: .skippedBusyOrNotWaiting)
        let first = try openGate("First")
        let second = try openGate("Second")
        let third = try openGate("Third")
        try await wait("the gates") { gates.rows.count == 3 }
        let window = try await drawForKeyboard(gates)
        defer { window.orderOut(nil) }

        // The row, then Approve.
        try await tab(window, times: 2)
        try await type(" ", in: window)
        try await wait("the first gate is approved") { gates.rows.map(\.id) == [second, third] }
        try await Task.sleep(for: .milliseconds(300))

        // Focus is on the second row; then Approve, then Request Changes.
        try await tab(window, times: 2)
        try await type(" ", in: window)
        XCTAssertEqual(gates.rows.first?.phase, .composing(draft: ""))
        try await wait("the field takes the keyboard, not \(String(describing: window.firstResponder))") {
            window.firstResponder is NSTextView
        }
        try await type("hi", in: window)
        XCTAssertEqual(gates.rows.first?.phase, .composing(draft: "hi"))

        try await type("\r", in: window)
        try await wait("the feedback is sent") {
            gates.rows.first?.phase == .ended(.notDelivered(.skippedBusyOrNotWaiting), feedback: "hi")
        }
        try await Task.sleep(for: .milliseconds(300))
        // Focus is back on the second row; then Dismiss.
        try await tab(window)
        try await type(" ", in: window)
        try await wait("the second gate is dismissed") { gates.rows.map(\.id) == [third] }
        XCTAssertEqual(store.gate(id: first)?.state, .approved(note: nil))
        XCTAssertEqual(store.gate(id: second)?.state, .changesRequested(feedback: "hi"))
        XCTAssertEqual(store.gate(id: third)?.state, .pending, "a key reached another gate")

        try await wait("the third row takes the keyboard, not \(String(describing: window.firstResponder))") { listHasKeyboard(window) }
        // Then Approve, Request Changes and Hold.
        try await tab(window, times: 3)
        try await type(" ", in: window)
        try await wait("the third gate is held") { gates.rows.isEmpty }
        XCTAssertEqual(store.gate(id: third)?.state, .held)
    }

    /// The gate was decided on the phone or in a terminal while one of its own controls had focus.
    func testGateSettledElsewhereLeavesTheKeyboardInTheList() async throws {
        let gates = try makeGates()
        let first = try openGate("First")
        let second = try openGate("Second")
        let third = try openGate("Third")
        try await wait("the gates") { gates.rows.count == 3 }
        let window = try await drawForKeyboard(gates)
        defer { window.orderOut(nil) }

        // On the first row's Approve button when that row leaves.
        try await tab(window, times: 2)
        _ = try store.resolve(id: first, outcome: .hold, resolvedBy: .companion)
        try await wait("the first gate leaves") { gates.rows.map(\.id) == [second, third] }
        try await wait("the second row takes the keyboard, not \(String(describing: window.firstResponder))") { listHasKeyboard(window) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.gate(id: second)?.state, .pending)

        // From the second row: Approve, then Request Changes. Then in its field when it is settled.
        try await tab(window, times: 2)
        try await type(" ", in: window)
        try await wait("the field takes the keyboard") { window.firstResponder is NSTextView }
        try await type("hi", in: window)
        _ = try store.resolve(id: second, outcome: .approve(), resolvedBy: .companion)
        try await wait("the second gate shows how it ended") {
            gates.rows.first?.phase == .ended(.settledElsewhere(.approved(note: nil)), feedback: "hi")
        }
        try await wait("the second row keeps the keyboard, not \(String(describing: window.firstResponder))") {
            listHasKeyboard(window) && !(window.firstResponder is NSTextView)
        }
        try await Task.sleep(for: .milliseconds(300))
        try await tab(window)
        try await type(" ", in: window)
        try await wait("Dismiss is the next stop") { gates.rows.map(\.id) == [third] }
        XCTAssertEqual(store.gate(id: third)?.state, .pending, "a key reached another gate")
    }

    /// With the real wait and the list on screen throughout: the row below the opened field is
    /// drawn with working buttons again once a double-click could no longer reach it.
    func testButtonsBelowAnOpenedFieldWorkAgainAfterADoubleClickInterval() async throws {
        let gates = try makeGates(realIntervals: true)
        let first = try openGate("First")
        try openGate("Second")
        try await wait("both gates") { gates.rows.map(\.takesPointer) == [true, true] }
        let window = try await drawForKeyboard(gates)
        defer { window.orderOut(nil) }
        try await wait("the drawn list settles") { gates.rows.map(\.takesPointer) == [true, true] }

        let pressed = Date()
        gates.beginFeedback(first, by: .pointer)
        XCTAssertEqual(gates.rows.map(\.takesPointer), [false, false])
        try await Task.sleep(for: .milliseconds(150))
        let waiting = try picture(window)
        try await wait("the buttons work again") { gates.rows.map(\.takesPointer) == [true, true] }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(pressed), NSEvent.doubleClickInterval)

        // The same list drawn afresh has nothing left over from the wait.
        let fresh = try await drawForKeyboard(gates)
        defer { fresh.orderOut(nil) }
        try await wait("both lists settle") { gates.rows.map(\.takesPointer) == [true, true] }
        try await Task.sleep(for: .milliseconds(200))
        let working = try picture(window)
        XCTAssertNotEqual(waiting, working, "the buttons never looked disabled")
        XCTAssertEqual(try picture(fresh), working, "the buttons still look disabled")
    }

    // MARK: - What is listed

    func testListsPendingGatesOfOpenWorkspacesLongestWaitingFirstAsTheyChange() async throws {
        let gates = try makeGates()
        XCTAssertEqual(titles(gates), [])
        try openGate("First")
        let second = try openGate("Second")
        try openGate("Elsewhere", in: UUID())
        try await wait("both gates") { titles(gates) == ["First", "Second"] }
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
        try await wait("both gates") { titles(gates) == ["Private plan", "Public plan"] }

        gates.approve(id, by: .pointer)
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

        gates.approve(approved, by: .pointer)
        gates.approve(approved, by: .pointer)
        gates.hold(held, by: .pointer)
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

        gates.beginFeedback(id, by: .pointer)
        gates.editFeedback(id, "Add a test")
        gates.sendFeedback(id, by: .pointer)
        try await wait("the gate leaves") { gates.rows.isEmpty }
        XCTAssertEqual(store.gate(id: id)?.state, .changesRequested(feedback: "Add a test"))
        XCTAssertEqual(deliveries.all.count, 1)
        XCTAssertTrue(deliveries.all[0].contains("Add a test"))
    }

    func testFeedbackThatCannotBeSentWholeIsRefused() async throws {
        let gates = try makeGates()
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }

        gates.sendFeedback(id, by: .pointer)
        XCTAssertEqual(gates.rows.first?.phase, .waiting)
        gates.beginFeedback(id, by: .pointer)
        let limit = WorkspaceApprovalGateStore.maxDeliveredFeedbackBytes
        for refused in ["", " \n ", "\u{1B}\u{07}", String(repeating: "a", count: limit + 1), String(repeating: "あ", count: limit / 3 + 1)] {
            gates.editFeedback(id, refused)
            gates.sendFeedback(id, by: .pointer)
            XCTAssertEqual(gates.rows.first?.phase, .composing(draft: refused))
        }
        XCTAssertNil(WaitingGate.problem(with: String(repeating: "a", count: limit)))
        XCTAssertEqual(store.gate(id: id)?.state, .pending)

        gates.cancelFeedback(id, by: .pointer)
        XCTAssertEqual(gates.rows.first?.phase, .waiting)
    }

    func testFeedbackTheAgentDidNotGetStaysUntilDismissed() async throws {
        let gates = try makeGates(delivery: .skippedAuthPrompt)
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }
        gates.beginFeedback(id, by: .pointer)
        gates.editFeedback(id, "Add a test")
        gates.sendFeedback(id, by: .pointer)

        let ended = WaitingGate.Phase.ended(.notDelivered(.skippedAuthPrompt), feedback: "Add a test")
        try await wait("the outcome") { gates.rows.first?.phase == ended }
        XCTAssertEqual(announcements, [WaitingGates.message(for: .notDelivered(.skippedAuthPrompt))])
        gates.refresh()
        gates.approve(id, by: .pointer)
        XCTAssertEqual(gates.rows.first?.phase, ended)
        gates.dismiss(id, by: .pointer)
        XCTAssertTrue(gates.rows.isEmpty)
        gates.refresh()
        XCTAssertTrue(gates.rows.isEmpty)
    }

    // MARK: - A click meant for another row

    func testSecondClickOfADoubleClickDoesNotDecideTheNextGate() async throws {
        let gates = try makeGates()
        let first = try openGate("First")
        let second = try openGate("Second")
        try await wait("both gates") { titles(gates) == ["First", "Second"] }

        holdsIntervals = true
        gates.approve(first, by: .pointer)
        try await wait("the second gate moves up") { titles(gates) == ["Second"] }
        XCTAssertEqual(gates.rows.first?.takesPointer, false)
        gates.approve(second, by: .pointer)
        gates.hold(second, by: .pointer)
        gates.beginFeedback(second, by: .pointer)
        XCTAssertEqual(gates.rows.first?.phase, .waiting)
        XCTAssertEqual(store.gate(id: second)?.state, .pending)

        finishIntervals()
        XCTAssertEqual(gates.rows.first?.takesPointer, true)
        gates.hold(second, by: .pointer)
        try await wait("the held gate leaves") { gates.rows.isEmpty }
        XCTAssertEqual(store.gate(id: second)?.state, .held)
    }

    func testNewGateGoesLastAndLeavesTheOthersClickable() async throws {
        let gates = try makeGates()
        try openGate("First")
        try await wait("the first gate") { gates.rows.count == 1 }
        holdsIntervals = true
        try openGate("Second")
        try await wait("the second gate") { titles(gates) == ["First", "Second"] }
        XCTAssertEqual(gates.rows.map(\.takesPointer), [true, false])
    }

    func testReplacementGateDoesNotTakeAClickMeantForTheOneItReplaced() async throws {
        let gates = try makeGates()
        try openGate("Plan")
        try await wait("the plan") { titles(gates) == ["Plan"] }
        holdsIntervals = true
        let replacement = try openGate("Other plan", supersede: true)
        try await wait("the replacement") { titles(gates) == ["Other plan"] }
        gates.approve(replacement, by: .pointer)
        XCTAssertEqual(store.gate(id: replacement)?.state, .pending)
    }

    func testRowThatMovesAgainWaitsAWholeIntervalAgain() async throws {
        let gates = try makeGates()
        let first = try openGate("First")
        let second = try openGate("Second")
        try openGate("Third")
        try await wait("three gates") { gates.rows.count == 3 }
        holdsIntervals = true
        _ = try store.resolve(id: first, outcome: .hold, resolvedBy: .companion)
        try await wait("the first leaves") { gates.rows.count == 2 }
        let earlier = intervals.removeFirst()
        _ = try store.resolve(id: second, outcome: .hold, resolvedBy: .companion)
        try await wait("the second leaves") { gates.rows.count == 1 }

        earlier()
        XCTAssertEqual(gates.rows.first?.takesPointer, false)
        finishIntervals()
        XCTAssertEqual(gates.rows.first?.takesPointer, true)
    }

    func testMovedRowKeepsItsDraftAndTakesTheKeyboard() async throws {
        let gates = try makeGates()
        let first = try openGate("First")
        let second = try openGate("Second")
        try await wait("both gates") { gates.rows.count == 2 }
        gates.beginFeedback(second, by: .pointer)
        gates.editFeedback(second, "Add a test")

        holdsIntervals = true
        _ = try store.resolve(id: first, outcome: .hold, resolvedBy: .companion)
        try await wait("the first leaves") { titles(gates) == ["Second"] }
        gates.sendFeedback(second, by: .pointer)
        gates.cancelFeedback(second, by: .pointer)
        XCTAssertEqual(gates.rows.first?.phase, .composing(draft: "Add a test"))
        gates.editFeedback(second, "Add two tests")
        gates.sendFeedback(second, by: .focused)
        try await wait("the feedback is sent") { gates.rows.isEmpty }
        XCTAssertEqual(store.gate(id: second)?.state, .changesRequested(feedback: "Add two tests"))
    }

    func testRowsPushedByTheRowAboveWaitToo() async throws {
        let gates = try makeGates()
        let first = try openGate("First")
        try openGate("Second")
        try await wait("both gates") { gates.rows.count == 2 }
        holdsIntervals = true
        gates.beginFeedback(first, by: .pointer)
        XCTAssertEqual(gates.rows.map(\.takesPointer), [false, false], "the field pushed the second row down")
        finishIntervals()
        XCTAssertEqual(gates.rows.map(\.takesPointer), [true, true])
        gates.toggleWholeSummary(first)
        XCTAssertEqual(gates.rows.map(\.takesPointer), [false, false], "the summary moved the second row")
    }

    func testRowsAboveWaitWhenAShorterListCanScrollBack() async throws {
        let gates = try makeGates()
        try openGate("First")
        let second = try openGate("Second")
        try await wait("both gates") { gates.rows.count == 2 }
        gates.beginFeedback(second, by: .pointer)
        holdsIntervals = true
        gates.cancelFeedback(second, by: .pointer)
        XCTAssertEqual(gates.rows.map(\.takesPointer), [false, false], "closing the field shortened the list")
        finishIntervals()
        _ = try store.resolve(id: second, outcome: .hold, resolvedBy: .companion)
        try await wait("the second leaves") { titles(gates) == ["First"] }
        XCTAssertEqual(gates.rows.first?.takesPointer, false, "losing the last row shortened the list")
        finishIntervals()
        XCTAssertEqual(gates.rows.first?.takesPointer, true)
    }

    func testRowsBelowWaitWhenTheFeedbackAboveChangesHeight() async throws {
        let gates = try makeGates()
        let first = try openGate("First")
        try openGate("Second")
        try await wait("both gates") { gates.rows.count == 2 }
        let window = draw(gates, width: 420, compact: true)
        gates.beginFeedback(first, by: .pointer)
        var height = try await settledHeight(window)

        holdsIntervals = true
        let wrapping = String(repeating: "Add a test for it. ", count: 9)
        let tooLong = String(repeating: "x", count: WorkspaceApprovalGateStore.maxDeliveredFeedbackBytes + 1)
        for (what, draft, moves) in [
            ("the first letter", "A", false), ("the rest of the line", "Add a test", false),
            ("a third line", wrapping, true), ("one more letter on it", wrapping + "x", false),
            ("back to one line", "Add a test", true), ("the length warning", tooLong, true),
            ("one more letter over the limit", tooLong + "x", false), ("under the limit again", "Add a test", true),
        ] {
            gates.editFeedback(first, draft)
            let next = try await settledHeight(window)
            XCTAssertEqual(next != height, moves, what)
            XCTAssertEqual(gates.rows.last?.takesPointer, !moves, what)
            XCTAssertEqual(intervals.isEmpty, !moves, "\(what) started a wait")
            XCTAssertEqual(gates.rows.first?.phase, .composing(draft: draft), what)
            finishIntervals()
            XCTAssertEqual(gates.rows.map(\.takesPointer), [true, true], what)
            height = next
        }
    }

    func testNewGateWithCutTextLeavesTheOthersClickable() async throws {
        let gates = try makeGates()
        try openGate("First")
        try await wait("the first gate") { gates.rows.count == 1 }
        let window = draw(gates, width: 420, compact: true)
        _ = try await settledHeight(window)
        holdsIntervals = true
        try openGate("Second", summary: "a\nb\nc\nd")
        try await wait("the second gate") { titles(gates) == ["First", "Second"] }
        _ = try await settledHeight(window)
        XCTAssertEqual(gates.rows.map(\.takesPointer), [true, false])
        finishIntervals()
        XCTAssertEqual(gates.rows.map(\.takesPointer), [true, true])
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

    // MARK: - What a row says

    func testEveryKindOfLineBreakOffersTheWholeSummary() async throws {
        let gates = try makeGates()
        let summaries = ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{0085}"]
            .map { ["a", "b", "c", "d"].joined(separator: $0) } + ["a\r\nb\r\nc"]
        for (compact, width) in [(true, 420), (false, 760)] as [(Bool, CGFloat)] {
            var offers: [Bool] = []
            for summary in summaries {
                offers.append(try await offersMore(summary, width: width, compact: compact, in: gates))
            }
            XCTAssertEqual(offers, [true, true, true, true, true, true, false], "at \(width)")
        }
        for summary in summaries { try openGate("Lines", summary: summary) }
        try await wait("every gate") { gates.rows.count == 7 }
        XCTAssertEqual(Set(gates.rows.prefix(6).map(\.summary)), ["a\nb\nc\nd"])
    }

    func testTextCutAtTheDrawnWidthAlwaysOffersTheRest() async throws {
        let gates = try makeGates()
        let summary = "Done.\nThe second step dropped the old table before the backup of the new one had finished on the server.\nApprove?"
        XCTAssertLessThan(summary.utf8.count, 160)
        let popover = try await offersMore(summary, width: 420, compact: true, in: gates)
        XCTAssertTrue(popover, "the last line is cut")
        let page = try await offersMore(summary, width: 760, compact: false, in: gates)
        XCTAssertFalse(page, "everything fits")
    }

    func testCutTitleOffersTheRest() async throws {
        let gates = try makeGates()
        let title = String(repeating: "Merge the branch and publish it. ", count: 20)
        for (compact, width) in [(true, 420), (false, 760)] as [(Bool, CGFloat)] {
            let cutTitle = try await rowHeight(title, summary: "a\nb\nc", width: width, compact: compact, in: gates)
            let bothCut = try await rowHeight(title, summary: "a\nb\nc\nd", width: width, compact: compact, in: gates)
            // Less than the control is tall, not equal: macOS 26 draws a cut line 1 point shorter.
            XCTAssertLessThan(abs(cutTitle - bothCut), 8, "both offer the rest at \(width): \(cutTitle), \(bothCut)")
        }
    }

    func testWholeTextIsShownAndCanBeClosedAgain() async throws {
        let gates = try makeGates()
        let id = try openGate(String(repeating: "Merge the branch and publish it. ", count: 20), summary: "a\nb\nc\nd\ne\nf")
        try await wait("the gate") { gates.rows.count == 1 }
        let window = draw(gates, width: 420, compact: true)
        let cut = try await settledHeight(window)
        gates.toggleWholeSummary(id)
        let whole = try await settledHeight(window)
        XCTAssertGreaterThan(whole, cut + 60, "three more lines of the summary and at least as many of the title")
        gates.toggleWholeSummary(id)
        let closed = try await settledHeight(window)
        XCTAssertEqual(closed, cut)
    }

    func testHiddenCharactersAreShownAndHeadingsStayOnOneLine() async throws {
        let gates = try makeGates()
        try openGate("Merge\r\n\n\u{202E}evil", summary: "Zero\u{200B}width\nline", prLabel: "PR\u{2028}#1\u{2066}")
        try await wait("the gate") { gates.rows.count == 1 }
        let row = try XCTUnwrap(gates.rows.first)
        XCTAssertEqual(row.title, "Merge  ⟨U+202E⟩evil")
        XCTAssertEqual(row.summary, "Zero⟨U+200B⟩width\nline")
        XCTAssertEqual(row.prLabel, "PR #1⟨U+2066⟩")
    }

    func testProofIsWordedAsTheAgentsReport() {
        XCTAssertEqual(WaitingGates.verdict(.pass), String(localized: "waitingGate.proof.pass", defaultValue: "Reported proof: passed"))
        XCTAssertEqual(Set([UltronProofVerdict.pass, .fail, .cannotTell].map(WaitingGates.verdict)).count, 3)
    }

    // MARK: - Someone else decides first

    func testLosingTheRaceShowsTheOtherDecision() async throws {
        let gates = try makeGates()
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }

        // Both land before the list hears of the first.
        _ = try store.resolve(id: id, outcome: .hold, resolvedBy: .companion)
        gates.approve(id, by: .pointer)
        try await wait("the outcome") { gates.rows.first?.phase == .ended(.settledElsewhere(.held), feedback: nil) }
        XCTAssertEqual(store.gate(id: id)?.state, .held)
        XCTAssertEqual(store.gate(id: id)?.resolvedBy, .companion)
    }

    func testFeedbackBeingWrittenSurvivesNewGatesAndADecisionElsewhere() async throws {
        let gates = try makeGates()
        let id = try openGate("Plan")
        try await wait("the gate") { gates.rows.count == 1 }
        gates.beginFeedback(id, by: .pointer)
        gates.editFeedback(id, "Half a thought")

        try openGate("Newer")
        try await wait("the newer gate") { gates.rows.count == 2 }
        XCTAssertEqual(gates.rows.first?.phase, .composing(draft: "Half a thought"))

        _ = try store.resolve(id: id, outcome: .approve(), resolvedBy: .companion)
        try await wait("the outcome") {
            gates.rows.first?.phase == .ended(.settledElsewhere(.approved(note: nil)), feedback: "Half a thought")
        }
        XCTAssertEqual(deliveries.all, [])
    }
}

/// Takes the keyboard as a key window does, without ever being one on screen.
private final class KeyboardWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}
