import CoreGraphics
import Foundation
import XCTest

/// Presses, drags and releases the left mouse button with raw events, in Quartz
/// coordinates (top-left origin of the main display).
///
/// Posting raw events needs a permission the XCTest runner lacks on GitHub's hosted
/// runners, where macOS drops them behind a prompt. The ui-tests job starts
/// scripts/ui-test-mouse-helper.swift from its bash step, which holds the grant, and
/// names the helper's loopback port in `PROGRAMA_UI_MOUSE_HELPER_PORT` and the token every
/// request must carry in `PROGRAMA_UI_MOUSE_HELPER_TOKEN` (both set through xcodebuild's
/// `TEST_RUNNER_` prefix). The runner's sandbox allows outgoing connections but no file
/// writes outside its container, hence a socket. With the port set the events go through
/// the helper; without it the runner posts them itself, which works on a Mac that granted
/// it the permission.
final class UITestMouseDriver {
    private enum Route {
        case direct(CGEventSource)
        case helper(HelperEndpoint)
    }

    private struct HelperEndpoint {
        let port: UInt16
        let token: String
    }

    private struct HelperRequest: Encodable {
        let kind: String
        let x: Double
        let y: Double
        let steps: Int?
        let duration: Double?
        let pid: Int32
    }

    private struct HelperAck: Decodable {
        let ok: Bool
        let detail: String
    }

    private static let helperPortVariable = "PROGRAMA_UI_MOUSE_HELPER_PORT"
    private static let helperTokenVariable = "PROGRAMA_UI_MOUSE_HELPER_TOKEN"
    private let route: Route
    private var position: CGPoint = .zero
    private var isPressed = false

    private init(route: Route) {
        self.route = route
    }

    /// Returns nil, with a test failure, when no event route is available.
    static func make(file: StaticString = #filePath, line: UInt = #line) -> UITestMouseDriver? {
        if let value = ProcessInfo.processInfo.environment[helperPortVariable], !value.isEmpty {
            guard let port = UInt16(value) else {
                XCTFail("Expected a port number in \(helperPortVariable), got \(value)", file: file, line: line)
                return nil
            }
            guard let token = ProcessInfo.processInfo.environment[helperTokenVariable], !token.isEmpty else {
                XCTFail("Expected the mouse helper's token in \(helperTokenVariable)", file: file, line: line)
                return nil
            }
            return UITestMouseDriver(route: .helper(HelperEndpoint(port: port, token: token)))
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            XCTFail("Expected CGEventSource for raw mouse events", file: file, line: line)
            return nil
        }
        return UITestMouseDriver(route: .direct(source))
    }

    /// Moves to `point` and presses the left button, which stays down until `release`.
    func press(at point: CGPoint) {
        position = point
        isPressed = true
        switch route {
        case .direct(let source):
            post(.mouseMoved, at: point, source: source)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            post(.leftMouseDown, at: point, source: source)
        case .helper(let helper):
            send(HelperRequest(kind: "press", x: point.x, y: point.y, steps: nil, duration: nil, pid: getpid()), to: helper, timeout: 5)
        }
    }

    /// Drags the held button from its current position to `end` in `steps` even steps
    /// spread over `duration`, returning once the last step is posted.
    func move(to end: CGPoint, steps: Int, duration: TimeInterval) {
        let steps = max(2, steps)
        let start = position
        position = end
        switch route {
        case .direct(let source):
            for step in 1...steps {
                let progress = CGFloat(step) / CGFloat(steps)
                let point = CGPoint(
                    x: start.x + ((end.x - start.x) * progress),
                    y: start.y + ((end.y - start.y) * progress)
                )
                post(.leftMouseDragged, at: point, source: source)
                RunLoop.current.run(until: Date().addingTimeInterval(duration / Double(steps)))
            }
        case .helper(let helper):
            send(
                HelperRequest(kind: "move", x: end.x, y: end.y, steps: steps, duration: duration, pid: getpid()),
                to: helper,
                timeout: duration + 5
            )
        }
    }

    /// Releases the left button at `point`. A release that fails leaves the press
    /// outstanding, so `releaseIfPressed` tries again at teardown.
    func release(at point: CGPoint) {
        position = point
        let released: Bool
        switch route {
        case .direct(let source):
            released = post(.leftMouseUp, at: point, source: source)
        case .helper(let helper):
            released = send(HelperRequest(kind: "release", x: point.x, y: point.y, steps: nil, duration: nil, pid: getpid()), to: helper, timeout: 5)
        }
        if released {
            isPressed = false
        }
    }

    /// Releases the button where the last move ended if a press is still outstanding,
    /// so a test that stops early does not leave the button held into the next test.
    func releaseIfPressed() {
        guard isPressed else { return }
        release(at: position)
    }

    /// Returns whether the event was posted; a failure is also a test failure.
    @discardableResult
    private func post(_ type: CGEventType, at point: CGPoint, source: CGEventSource) -> Bool {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else {
            XCTFail("Expected CGEvent for mouse type \(type.rawValue) at \(point)")
            return false
        }
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.post(tap: .cghidEventTap)
        return true
    }

    /// Returns whether the helper acknowledged the request; a failure is also a test failure.
    @discardableResult
    private func send(_ request: HelperRequest, to helper: HelperEndpoint, timeout: TimeInterval) -> Bool {
        guard let body = try? JSONEncoder().encode(request) else {
            XCTFail("Expected to encode mouse helper request \(request.kind)")
            return false
        }
        let line = Data("\(helper.token) ".utf8) + body + Data("\n".utf8)

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            XCTFail("Expected a socket for the mouse helper: \(String(cString: strerror(errno)))")
            return false
        }
        defer { close(fd) }
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var receiveTimeout = timeval(tv_sec: Int(timeout.rounded(.up)), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = helper.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            XCTFail("Expected the mouse helper on 127.0.0.1:\(helper.port) for \(request.kind): \(String(cString: strerror(errno)))")
            return false
        }

        let sent = line.withUnsafeBytes { buffer in
            buffer.baseAddress.map { write(fd, $0, buffer.count) } ?? -1
        }
        guard sent == line.count else {
            XCTFail("Expected to send mouse helper request \(request.kind): \(String(cString: strerror(errno)))")
            return false
        }

        // The helper answers with one JSON line once the request's events are posted.
        var reply = Data()
        var byte: UInt8 = 0
        while read(fd, &byte, 1) == 1, byte != UInt8(ascii: "\n") {
            reply.append(byte)
        }
        guard let ack = try? JSONDecoder().decode(HelperAck.self, from: reply) else {
            XCTFail("Expected the mouse helper to acknowledge \(request.kind) within \(timeout)s. reply=\(String(decoding: reply, as: UTF8.self))")
            return false
        }
        XCTAssertTrue(ack.ok, "Mouse helper refused \(request.kind): \(ack.detail)")
        return ack.ok
    }
}
