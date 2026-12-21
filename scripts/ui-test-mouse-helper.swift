// Posts raw mouse events on behalf of a UI test runner that may not post them itself.
//
// GitHub's hosted macOS runners grant event posting to /bin/bash but not to the
// XCTest runner app, whose raw CGEvents are dropped behind a permission prompt.
// The ui-tests job compiles this file with swiftc and starts it from its bash step;
// the test sends requests through files in a shared directory (see
// programaUITests/UITestMouseDriver.swift for the client side).
//
// Protocol, one request in flight at a time:
//   <id>.request.json  written by the test: {"kind": "press"|"move"|"release",
//                      "x", "y", "steps", "duration", "pid"} in Quartz coordinates
//   <id>.ack.json      written here once the request's events are posted:
//                      {"ok", "detail"}
// While the button is down, the helper releases it if the requesting process exits
// or sends nothing for --idle-release-seconds. It exits when the directory holds a
// "stop" file, when the directory disappears, or after --max-seconds.
//
// Usage: ui-test-mouse-helper --dir <path> [--max-seconds 7200] [--idle-release-seconds 20]

import ApplicationServices
import CoreGraphics
import Foundation

struct Request: Decodable {
    enum Kind: String, Decodable {
        case press
        case move
        case release
    }

    let kind: Kind
    let x: Double
    let y: Double
    let steps: Int?
    let duration: Double?
    let pid: Int32
}

struct Ack: Encodable {
    let ok: Bool
    let detail: String
}

struct Ready: Encodable {
    let pid: Int32
    let postEventAccess: Bool
    let accessibilityTrusted: Bool
    let selfTestAccepted: Bool
}

struct HeldButton {
    var point: CGPoint
    let ownerPID: Int32
    var lastRequest: Date
}

func log(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardOutput.write(Data("[\(stamp)] mouse-helper: \(message)\n".utf8))
}

func describe(_ point: CGPoint) -> String {
    String(format: "(%.1f, %.1f)", point.x, point.y)
}

func cursorLocation() -> CGPoint {
    CGEvent(source: nil)?.location ?? .zero
}

func leftButtonIsDown() -> Bool {
    CGEventSource.buttonState(.hidSystemState, button: .left)
}

func post(_ type: CGEventType, at point: CGPoint, source: CGEventSource) -> Bool {
    guard let event = CGEvent(
        mouseEventSource: source,
        mouseType: type,
        mouseCursorPosition: point,
        mouseButton: .left
    ) else {
        log("could not create event type=\(type.rawValue) at \(describe(point))")
        return false
    }
    event.setIntegerValueField(.mouseEventClickState, value: 1)
    event.post(tap: .cghidEventTap)
    return true
}

func pause(_ seconds: TimeInterval) {
    guard seconds > 0 else { return }
    Thread.sleep(forTimeInterval: seconds)
}

func processIsAlive(_ pid: Int32) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}

func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
    try JSONEncoder().encode(value).write(to: url, options: .atomic)
}

// MARK: - Arguments

var directoryPath: String?
var maxSeconds: TimeInterval = 7200
var idleReleaseSeconds: TimeInterval = 20
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--dir":
        directoryPath = arguments.next()
    case "--max-seconds":
        maxSeconds = arguments.next().flatMap(TimeInterval.init) ?? maxSeconds
    case "--idle-release-seconds":
        idleReleaseSeconds = arguments.next().flatMap(TimeInterval.init) ?? idleReleaseSeconds
    default:
        log("unknown argument \(argument)")
        exit(64)
    }
}
guard let directoryPath else {
    log("usage: ui-test-mouse-helper --dir <path> [--max-seconds N] [--idle-release-seconds N]")
    exit(64)
}

let directory = URL(fileURLWithPath: directoryPath, isDirectory: true)
let fileManager = FileManager.default
do {
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
} catch {
    log("cannot create \(directory.path): \(error)")
    exit(73)
}

guard let source = CGEventSource(stateID: .hidSystemState) else {
    log("cannot create a HID system event source")
    exit(70)
}

// MARK: - Permission check

// Moving the cursor with a posted event shows whether macOS accepts this process's
// events: without the grant the event is dropped and the cursor stays put.
let postEventAccess = CGPreflightPostEventAccess()
let accessibilityTrusted = AXIsProcessTrusted()
let origin = cursorLocation()
let probe = CGPoint(x: origin.x + 9, y: origin.y + 9)
_ = post(.mouseMoved, at: probe, source: source)
pause(0.2)
let afterProbe = cursorLocation()
let selfTestAccepted = hypot(afterProbe.x - probe.x, afterProbe.y - probe.y) < 1.5
_ = post(.mouseMoved, at: origin, source: source)
log(
    "pid=\(getpid()) ppid=\(getppid()) CGPreflightPostEventAccess=\(postEventAccess) "
        + "AXIsProcessTrusted=\(accessibilityTrusted) self-test moved \(describe(origin)) -> \(describe(probe)), "
        + "cursor now \(describe(afterProbe)), accepted=\(selfTestAccepted)"
)
do {
    try writeJSON(
        Ready(
            pid: getpid(),
            postEventAccess: postEventAccess,
            accessibilityTrusted: accessibilityTrusted,
            selfTestAccepted: selfTestAccepted
        ),
        to: directory.appendingPathComponent("ready.json")
    )
} catch {
    log("cannot write ready.json: \(error)")
    exit(73)
}

// MARK: - Request loop

var held: HeldButton?

func release(reason: String) {
    guard let button = held else { return }
    _ = post(.leftMouseUp, at: button.point, source: source)
    pause(0.05)
    log("released at \(describe(button.point)) (\(reason)); leftButtonDown=\(leftButtonIsDown())")
    held = nil
}

func perform(_ request: Request) -> Ack {
    let target = CGPoint(x: request.x, y: request.y)
    switch request.kind {
    case .press:
        if held != nil {
            release(reason: "new press before release")
        }
        guard post(.mouseMoved, at: target, source: source) else {
            return Ack(ok: false, detail: "could not create mouseMoved")
        }
        pause(0.05)
        guard post(.leftMouseDown, at: target, source: source) else {
            return Ack(ok: false, detail: "could not create leftMouseDown")
        }
        pause(0.05)
        held = HeldButton(point: target, ownerPID: request.pid, lastRequest: Date())
        let detail = "press at \(describe(target)): cursor \(describe(cursorLocation())), leftButtonDown=\(leftButtonIsDown())"
        log(detail)
        return Ack(ok: true, detail: detail)
    case .move:
        guard var button = held else {
            return Ack(ok: false, detail: "move without a press")
        }
        let steps = max(2, request.steps ?? 20)
        let stepPause = max(0, request.duration ?? 0.3) / Double(steps)
        let start = button.point
        for step in 1...steps {
            let progress = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(
                x: start.x + (target.x - start.x) * progress,
                y: start.y + (target.y - start.y) * progress
            )
            guard post(.leftMouseDragged, at: point, source: source) else {
                return Ack(ok: false, detail: "could not create leftMouseDragged")
            }
            button.point = point
            pause(stepPause)
        }
        button.lastRequest = Date()
        held = button
        let detail = "move \(describe(start)) -> \(describe(target)) in \(steps) steps: cursor \(describe(cursorLocation())), leftButtonDown=\(leftButtonIsDown())"
        log(detail)
        return Ack(ok: true, detail: detail)
    case .release:
        guard held != nil else {
            return Ack(ok: false, detail: "release without a press")
        }
        held?.point = target
        release(reason: "requested")
        let detail = "release at \(describe(target)): cursor \(describe(cursorLocation())), leftButtonDown=\(leftButtonIsDown())"
        return Ack(ok: true, detail: detail)
    }
}

func pendingRequests() -> [URL] {
    let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
    return names
        .filter { $0.hasSuffix(".request.json") }
        .sorted()
        .map { directory.appendingPathComponent($0) }
}

let deadline = Date().addingTimeInterval(maxSeconds)
let stopFile = directory.appendingPathComponent("stop")
log("waiting for requests in \(directory.path)")

while true {
    if fileManager.fileExists(atPath: stopFile.path) {
        release(reason: "stop file")
        log("stop file found, exiting")
        break
    }
    if !fileManager.fileExists(atPath: directory.path) {
        release(reason: "directory removed")
        log("directory removed, exiting")
        break
    }
    if Date() >= deadline {
        release(reason: "max lifetime")
        log("max lifetime of \(Int(maxSeconds))s reached, exiting")
        break
    }
    if let button = held {
        if !processIsAlive(button.ownerPID) {
            release(reason: "requesting process \(button.ownerPID) exited")
        } else if Date().timeIntervalSince(button.lastRequest) > idleReleaseSeconds {
            release(reason: "no request for \(Int(idleReleaseSeconds))s")
        }
    }

    for requestURL in pendingRequests() {
        let id = requestURL.lastPathComponent.replacingOccurrences(of: ".request.json", with: "")
        let ackURL = directory.appendingPathComponent("\(id).ack.json")
        let ack: Ack
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: requestURL))
            ack = perform(request)
        } catch {
            ack = Ack(ok: false, detail: "unreadable request: \(error)")
        }
        try? fileManager.removeItem(at: requestURL)
        do {
            try writeJSON(ack, to: ackURL)
        } catch {
            log("cannot write \(ackURL.lastPathComponent): \(error)")
        }
        if !ack.ok {
            log("request \(id) failed: \(ack.detail)")
        }
    }
    pause(0.01)
}
