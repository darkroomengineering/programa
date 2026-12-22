import Darwin
import XCTest

/// Mission groups and approval gates in the real app: a grouped workspace sits under its parent in
/// the sidebar, and a person approves, sends back and holds gates from the notifications popover
/// with the keyboard alone.
final class WaitingGateWalkthroughUITests: XCTestCase {
    private var app: XCUIApplication!
    private var socket: GateSocket!
    private var socketPath = ""

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        // The runner is sandboxed and cannot connect to a socket in /tmp, but the app can use the
        // runner's own temporary directory.
        socketPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("g-\(UUID().uuidString.prefix(8)).sock")
        app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleKeyboardUIMode", "2", "-socketControlMode", "allowAll"]
        app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1"
        app.launchEnvironment["PROGRAMA_TAG"] = "ui-walkthrough-\(UUID().uuidString.prefix(8))"
        app.launchEnvironment["PROGRAMA_SOCKET_PATH"] = socketPath
        app.launchEnvironment["PROGRAMA_ALLOW_SOCKET_OVERRIDE"] = "1"
        app.launchEnvironment["PROGRAMA_DISABLE_SESSION_RESTORE"] = "1"
        app.launch()
        if !app.wait(for: .runningForeground, timeout: 12) {
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6), "the app did not reach the foreground")
        }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "no main window")
        socket = try GateSocket(path: socketPath)
    }

    override func tearDown() {
        socket?.close()
        app?.terminate()
        try? FileManager.default.removeItem(atPath: socketPath)
        super.tearDown()
    }

    func testGroupedWorkspaceSitsUnderItsParentUntilTheParentCloses() throws {
        let lead = try openWorkspace("Mission lead").workspace
        let other = try openWorkspace("Unrelated").workspace
        let step = try openWorkspace("Mission step").workspace
        XCTAssertTrue(waitUntil { sidebarOrder([lead, other, step]) == [lead, other, step] })

        _ = try socket.call("workspace.set_parent", ["workspace_id": step, "parent_workspace_id": lead])
        XCTAssertTrue(waitUntil { sidebarOrder([lead, other, step]) == [lead, step, other] }, "the step did not move under its lead")
        XCTAssertEqual(try missionParent(of: step), lead)
        capture("grouped")

        _ = try socket.call("workspace.close", ["workspace_id": lead])
        XCTAssertTrue(waitUntil { !row(lead).exists }, "the lead stayed in the sidebar")
        XCTAssertTrue(row(step).exists, "closing the lead closed its step")
        XCTAssertNil(try missionParent(of: step))
        capture("ungrouped")
    }

    func testDecidingGatesWithTheKeyboard() throws {
        let place = try openWorkspace("Mission lead")
        let toApprove = try openGate("Merge the branch", in: place)
        let toChange = try openGate("Review the plan", in: place)
        let toHold = try openGate("Hold the release", in: place)
        let before = try terminalText(place)

        app.typeKey("i", modifierFlags: .command)
        XCTAssertTrue(control("Open", toApprove).waitForExistence(timeout: 10), "the popover does not list the gate")
        XCTAssertTrue(control("Open", toApprove).label.contains("Reported proof: can’t tell"), control("Open", toApprove).label)
        XCTAssertLessThan(control("Open", toApprove).frame.minY, control("Open", toHold).frame.minY, "the longest wait is not first")
        capture("waiting-for-you")

        press("Approve", toApprove)
        try expect(toApprove, state: "approved")
        XCTAssertTrue(waitUntil { !control("Open", toApprove).exists }, "the approved gate stayed")
        XCTAssertTrue(waitUntil { hasFocus(control("Open", toChange)) }, "focus did not move to the next gate")

        press("RequestChanges", toChange)
        let field = control("Feedback", toChange)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no feedback field")
        XCTAssertTrue(waitUntil { hasFocus(field) }, "the feedback field did not take focus; \(whereFocusIs())")
        XCTAssertFalse(control("Send", toChange).isEnabled, "blank feedback can be sent")
        capture("writing-feedback")
        app.typeText("Add a test\r")
        try expect(toChange, state: "changes_requested")
        // No agent runs in this terminal, so the row must say the feedback did not arrive.
        XCTAssertTrue(control("Outcome", toChange).waitForExistence(timeout: 5), "the undelivered feedback vanished")
        capture("feedback-not-delivered")
        press("Dismiss", toChange)
        XCTAssertTrue(waitUntil { !control("Open", toChange).exists }, "the dismissed gate stayed")
        XCTAssertTrue(waitUntil { hasFocus(control("Open", toHold)) }, "focus did not move to the next gate; \(whereFocusIs())")
        capture("after-dismiss")

        focus("Hold", toHold)
        capture("hold-focused")
        press("Hold", toHold)
        try expect(toHold, state: "held")
        XCTAssertTrue(waitUntil { !control("Open", toHold).exists }, "the held gate stayed")
        capture("after-hold")
        XCTAssertEqual(try terminalText(place), before, "a key press reached the terminal behind the popover")
    }

    /// A gate decided on the phone or in a terminal while its button has focus hands the keyboard to
    /// the next gate's row, and the key pressed next decides nothing.
    func testGateSettledElsewhereHandsTheKeyboardToTheNextGate() throws {
        let place = try openWorkspace("Mission lead")
        let settled = try openGate("Merge the branch", in: place)
        let next = try openGate("Review the plan", in: place)
        let before = try terminalText(place)

        app.typeKey("i", modifierFlags: .command)
        focus("Approve", settled)
        _ = try socket.call("gate.resolve", ["gate_id": settled, "outcome": "hold", "resolved_by": "companion"])
        XCTAssertTrue(waitUntil { !control("Open", settled).exists }, "the settled gate stayed")
        XCTAssertTrue(waitUntil { hasFocus(control("Open", next)) }, "focus did not move to the next gate; \(whereFocusIs())")
        capture("settled-elsewhere")
        try expect(next, state: "pending", resolvedBy: nil)

        press("Hold", next)
        try expect(next, state: "held")
        XCTAssertEqual(try terminalText(place), before, "a key press reached the terminal behind the popover")
    }

    /// A focused row answers Space and Return itself, and keeps everything else typed away from the
    /// terminal behind the popover.
    func testFocusedGateGoesToItsWorkspaceAndKeepsTypingToItself() throws {
        let lead = try openWorkspace("Mission lead")
        let leadBefore = try terminalText(lead)
        let gate = try openGate("Merge the branch", in: lead, summary: """
        All three steps finished.
        The second step moved the settings to their new file, and the old file stays in place until the next release.
        Two tests were skipped. Approve to merge.
        """)
        let other = try openWorkspace("Unrelated")
        let otherBefore = try terminalText(other)

        for (name, key) in [("return", XCUIKeyboardKey.return), ("space", .space)] {
            _ = try socket.call("workspace.select", ["workspace_id": other.workspace])
            XCTAssertTrue(try waitUntil { try currentWorkspace() == other.workspace })
            app.typeKey("i", modifierFlags: .command)
            focus("Open", gate)
            capture("cut-gate-focused-\(name)")
            app.typeText("x")
            XCTAssertTrue(hasFocus(control("Open", gate)), "typing moved focus off the row")
            if name == "return" {
                press("More", gate)
                XCTAssertTrue(waitUntil { control("More", gate).label == "Show less" }, control("More", gate).label)
                capture("whole-gate-text")
                focus("Open", gate, backwards: true)
            }
            app.typeKey(key, modifierFlags: [])
            XCTAssertTrue(waitUntil { !control("Open", gate).exists }, "\(name) left the popover open")
            XCTAssertTrue(try waitUntil { try currentWorkspace() == lead.workspace }, "\(name) did not go to the gate's workspace")
            capture("workspace-after-\(name)")
        }
        try expect(gate, state: "pending", resolvedBy: nil)
        XCTAssertEqual(try terminalText(other), otherBefore, "a key press reached the terminal behind the popover")
        XCTAssertEqual(try terminalText(lead), leadBefore, "a key press reached the gate's terminal")
    }

    // MARK: - Helpers

    private struct Place {
        let workspace: String
        let surface: String
    }

    private func openWorkspace(_ title: String) throws -> Place {
        let result = try socket.call("workspace.create", ["title": title])
        let place = Place(
            workspace: try XCTUnwrap(result["workspace_id"] as? String, "workspace.create: \(result)"),
            surface: try XCTUnwrap(result["surface_id"] as? String, "workspace.create: \(result)")
        )
        _ = try socket.call("workspace.select", ["workspace_id": place.workspace])
        return place
    }

    private func currentWorkspace() throws -> String? {
        try socket.call("workspace.current")["workspace_id"] as? String
    }

    private func openGate(
        _ title: String, in place: Place, summary: String = "Step finished. A person decides what happens next."
    ) throws -> String {
        let result = try socket.call("gate.open", [
            "workspace_id": place.workspace, "surface_id": place.surface,
            "title": title, "summary": summary,
        ])
        return try XCTUnwrap(result["gate_id"] as? String, "gate.open: \(result)")
    }

    private func expect(_ gate: String, state: String, resolvedBy: String? = "desktop", line: UInt = #line) throws {
        var found: [String: Any]?
        XCTAssertTrue(try waitUntil {
            let gates = try socket.call("gate.list", ["limit": 200])["gates"] as? [[String: Any]] ?? []
            found = gates.first { $0["id"] as? String == gate }
            return found?["state"] as? String == state
        }, "expected \(state), got \(found ?? [:])", line: line)
        XCTAssertEqual(found?["resolved_by"] as? String, resolvedBy, line: line)
    }

    private func missionParent(of workspace: String) throws -> String? {
        let workspaces = try socket.call("workspace.list")["workspaces"] as? [[String: Any]] ?? []
        let found = try XCTUnwrap(workspaces.first { $0["id"] as? String == workspace }, "\(workspaces)")
        return found["mission_parent_workspace_id"] as? String
    }

    /// The terminal's text once it has stopped changing. Empty text proves nothing, so it waits for some.
    private func terminalText(_ place: Place) throws -> String {
        let deadline = Date().addingTimeInterval(20)
        var last = "", stable = 0
        while stable < 5 {
            guard Date() < deadline else {
                throw GateSocket.Failure(description: "the terminal had no settled text for 20 seconds, latest text:\n\(last)")
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            let next = try socket.call("surface.read_text", ["surface_id": place.surface])["text"] as? String ?? ""
            stable = next == last && !next.allSatisfy(\.isWhitespace) ? stable + 1 : 0
            last = next
        }
        return last
    }

    private func row(_ workspace: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "sidebarWorkspace.\(workspace)").firstMatch
    }

    private func sidebarOrder(_ workspaces: [String]) -> [String] {
        workspaces.filter { row($0).exists }.sorted { row($0).frame.minY < row($1).frame.minY }
    }

    private func control(_ name: String, _ gate: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "WaitingGate\(name).\(gate)").firstMatch
    }

    private func hasFocus(_ element: XCUIElement) -> Bool {
        element.exists && (element.value(forKey: "hasKeyboardFocus") as? Bool) == true
    }

    /// Every element that says it has the keyboard, with its role, for a failure message. Also keeps
    /// the window's picture and the whole element tree, which marks the focused element itself.
    private func whereFocusIs() -> String {
        capture("focus-elsewhere")
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "focus-elsewhere-elements"
        tree.lifetime = .keepAlways
        add(tree)
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true"))
            .allElementsBoundByIndex.map { element in
                let role = switch element.elementType {
                case .button: "button"
                case .textField: "text field"
                case .textView: "text view"
                case .group: "group"
                case .window: "window"
                default: "element type \(element.elementType.rawValue)"
                }
                return "\(role) “\(element.label)” (\(element.identifier), \(element.isEnabled ? "enabled" : "disabled"))"
            }
        return focused.isEmpty ? "no element has it" : "it is on " + focused.joined(separator: ", ")
    }

    /// Tabs to the control and presses Space.
    private func press(_ name: String, _ gate: String, line: UInt = #line) {
        focus(name, gate, line: line)
        app.typeKey(.space, modifierFlags: [])
    }

    private func focus(_ name: String, _ gate: String, backwards: Bool = false, line: UInt = #line) {
        let target = control(name, gate)
        XCTAssertTrue(target.waitForExistence(timeout: 5), "no \(name) control", line: line)
        for _ in 0..<24 where !hasFocus(target) {
            app.typeKey(.tab, modifierFlags: backwards ? .shift : [])
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        XCTAssertTrue(hasFocus(target), "Tab never reached \(name); \(whereFocusIs())", line: line)
    }

    private func waitUntil(_ condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if try condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return try condition()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Line-delimited JSON over the app's control socket.
private final class GateSocket {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private var descriptor: Int32 = -1
    private var buffer = Data()
    private var nextID = 1

    init(path: String, timeout: TimeInterval = 20) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure(description: "socket path too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let candidate = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(candidate, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if connected == 0 {
                var on: Int32 = 1
                var limit = timeval(tv_sec: 20, tv_usec: 0)
                setsockopt(candidate, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(candidate, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
                descriptor = candidate
                return
            }
            Darwin.close(candidate)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        throw Failure(description: "could not connect to \(path): errno \(errno)")
    }

    func close() {
        if descriptor >= 0 { Darwin.close(descriptor) }
        descriptor = -1
    }

    @discardableResult
    func call(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        var line = try JSONSerialization.data(withJSONObject: ["id": nextID, "method": method, "params": params])
        nextID += 1
        line.append(0x0A)
        try line.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                guard sent > 0 else { throw Failure(description: "send failed: errno \(errno)") }
                offset += sent
            }
        }
        while !buffer.contains(0x0A) {
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = recv(descriptor, &chunk, chunk.count, 0)
            guard count > 0 else { throw Failure(description: "\(method): no reply, errno \(errno)") }
            buffer.append(contentsOf: chunk[0..<count])
        }
        let end = buffer.firstIndex(of: 0x0A)!
        let reply = Data(buffer[buffer.startIndex..<end])
        buffer.removeSubrange(buffer.startIndex...end)
        let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any] ?? [:]
        guard object["ok"] as? Bool == true else { throw Failure(description: "\(method): \(object)") }
        return object["result"] as? [String: Any] ?? [:]
    }
}
