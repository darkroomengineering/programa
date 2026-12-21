import CoreGraphics
import Foundation
import XCTest

/// Presses, drags and releases the left mouse button with raw events, in Quartz
/// coordinates (top-left origin of the main display).
///
/// Posting raw events needs a permission the XCTest runner lacks on GitHub's hosted
/// runners, where macOS drops them behind a prompt. The ui-tests job starts
/// scripts/ui-test-mouse-helper.swift from its bash step, which holds the grant, and
/// names the helper's request directory in `PROGRAMA_UI_MOUSE_HELPER_DIR` (set through
/// xcodebuild's `TEST_RUNNER_` prefix). With that variable set the events go through
/// the helper; without it the runner posts them itself, which works on a Mac that
/// granted it the permission.
final class UITestMouseDriver {
    private enum Route {
        case direct(CGEventSource)
        case helper(URL)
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

    private static let helperDirectoryVariable = "PROGRAMA_UI_MOUSE_HELPER_DIR"
    private let route: Route
    private var position: CGPoint = .zero

    private init(route: Route) {
        self.route = route
    }

    /// Returns nil, with a test failure, when no event route is available.
    static func make(file: StaticString = #filePath, line: UInt = #line) -> UITestMouseDriver? {
        if let path = ProcessInfo.processInfo.environment[helperDirectoryVariable], !path.isEmpty {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            // The helper writes ready.json after its permission self-test, which it logs.
            let readyURL = directory.appendingPathComponent("ready.json")
            guard FileManager.default.fileExists(atPath: readyURL.path) else {
                XCTFail("Expected the mouse helper to report ready at \(readyURL.path)", file: file, line: line)
                return nil
            }
            return UITestMouseDriver(route: .helper(directory))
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
        switch route {
        case .direct(let source):
            post(.mouseMoved, at: point, source: source)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            post(.leftMouseDown, at: point, source: source)
        case .helper(let directory):
            send(HelperRequest(kind: "press", x: point.x, y: point.y, steps: nil, duration: nil, pid: getpid()), to: directory, timeout: 5)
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
        case .helper(let directory):
            send(
                HelperRequest(kind: "move", x: end.x, y: end.y, steps: steps, duration: duration, pid: getpid()),
                to: directory,
                timeout: duration + 5
            )
        }
    }

    /// Releases the left button at `point`.
    func release(at point: CGPoint) {
        position = point
        switch route {
        case .direct(let source):
            post(.leftMouseUp, at: point, source: source)
        case .helper(let directory):
            send(HelperRequest(kind: "release", x: point.x, y: point.y, steps: nil, duration: nil, pid: getpid()), to: directory, timeout: 5)
        }
    }

    private func post(_ type: CGEventType, at point: CGPoint, source: CGEventSource) {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else {
            XCTFail("Expected CGEvent for mouse type \(type.rawValue) at \(point)")
            return
        }
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.post(tap: .cghidEventTap)
    }

    private func send(_ request: HelperRequest, to directory: URL, timeout: TimeInterval) {
        let id = "\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString)"
        let requestURL = directory.appendingPathComponent("\(id).request.json")
        let ackURL = directory.appendingPathComponent("\(id).ack.json")
        do {
            // The helper polls the directory, so the request appears in one rename.
            try JSONEncoder().encode(request).write(to: requestURL, options: .atomic)
        } catch {
            XCTFail("Expected to write mouse helper request \(request.kind) to \(requestURL.path): \(error)")
            return
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: ackURL), let ack = try? JSONDecoder().decode(HelperAck.self, from: data) {
                try? FileManager.default.removeItem(at: ackURL)
                XCTAssertTrue(ack.ok, "Mouse helper refused \(request.kind): \(ack.detail)")
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("Timed out after \(timeout)s waiting for the mouse helper to acknowledge \(request.kind) in \(directory.path)")
    }
}
