// Posts raw mouse events on behalf of a UI test runner that may not post them itself.
//
// GitHub's hosted macOS runners grant event posting to /bin/bash but not to the
// XCTest runner app, whose raw CGEvents are dropped behind a permission prompt.
// The ui-tests job compiles this file with swiftc and starts it from its bash step.
// The runner's sandbox allows outgoing network connections but no file writes
// outside its container, so the test reaches the helper on a loopback TCP port
// (see programaUITests/UITestMouseDriver.swift for the client side).
//
// Protocol: one connection per request. The test sends one line, the run's token, a
// space and a JSON object,
//   {"kind": "press"|"move"|"release", "x", "y", "steps", "duration", "pid"}
// in Quartz coordinates, and the helper answers with one JSON line, {"ok", "detail"},
// once the request's events are posted. Any local process can connect, so a line
// without the token is refused before its JSON is read. While the button is down, only
// the pid that pressed it may move, release or press again.
// The job's directory receives ready.json once the permission self-test passes; when it
// fails, the helper exits with status 77 and writes nothing. While the button is down,
// the helper releases it if the requesting process exits or sends nothing for
// --idle-release-seconds. It exits when the directory holds a "stop" file, when the
// directory disappears, or after --max-seconds. Both checks also run during a move,
// which stops early and releases the button when one applies.
//
// Usage: PROGRAMA_UI_MOUSE_HELPER_TOKEN=<random token> \
//        ui-test-mouse-helper --dir <path> --port <port>
//        [--max-seconds 7200] [--idle-release-seconds 20]
// The token comes from the environment because arguments show up in every user's `ps`.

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
}

struct HeldButton {
    var point: CGPoint
    let ownerPID: Int32
    var lastRequest: Date
}

/// Limits for one move. The tests use about 30 steps over half a second.
let maxMoveSteps = 500
let maxMoveDuration: TimeInterval = 5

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

func displayBounds(containing point: CGPoint) -> CGRect {
    var display = CGMainDisplayID()
    var count: UInt32 = 0
    CGGetDisplaysWithPoint(point, 1, &display, &count)
    return CGDisplayBounds(count > 0 ? display : CGMainDisplayID())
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
var port: UInt16?
var maxSeconds: TimeInterval = 7200
var idleReleaseSeconds: TimeInterval = 20
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--dir":
        directoryPath = arguments.next()
    case "--port":
        port = arguments.next().flatMap(UInt16.init)
    case "--max-seconds":
        maxSeconds = arguments.next().flatMap(TimeInterval.init) ?? maxSeconds
    case "--idle-release-seconds":
        idleReleaseSeconds = arguments.next().flatMap(TimeInterval.init) ?? idleReleaseSeconds
    default:
        log("unknown argument \(argument)")
        exit(64)
    }
}
guard let directoryPath, let port else {
    log("usage: ui-test-mouse-helper --dir <path> --port <port> [--max-seconds N] [--idle-release-seconds N]")
    exit(64)
}

let tokenVariable = "PROGRAMA_UI_MOUSE_HELPER_TOKEN"
let token = Data((ProcessInfo.processInfo.environment[tokenVariable] ?? "").utf8)
guard token.count >= 32 else {
    log("\(tokenVariable) must hold a random token of at least 32 characters")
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
// events: without the grant the event is dropped and the cursor stays put. The probe
// point heads for the middle of the cursor's display, so a screen edge cannot stop it.
let postEventAccess = CGPreflightPostEventAccess()
let accessibilityTrusted = AXIsProcessTrusted()
let origin = cursorLocation()
let screen = displayBounds(containing: origin)
let probe = CGPoint(
    x: origin.x + (origin.x < screen.midX ? 9 : -9),
    y: origin.y + (origin.y < screen.midY ? 9 : -9)
)
_ = post(.mouseMoved, at: probe, source: source)
var afterProbe = cursorLocation()
var selfTestAccepted = false
for _ in 0..<20 where !selfTestAccepted {
    pause(0.1)
    afterProbe = cursorLocation()
    selfTestAccepted = hypot(afterProbe.x - probe.x, afterProbe.y - probe.y) < 1.5
}
_ = post(.mouseMoved, at: origin, source: source)
log(
    "pid=\(getpid()) ppid=\(getppid()) CGPreflightPostEventAccess=\(postEventAccess) "
        + "AXIsProcessTrusted=\(accessibilityTrusted) self-test moved \(describe(origin)) -> \(describe(probe)), "
        + "cursor now \(describe(afterProbe)), accepted=\(selfTestAccepted)"
)
guard selfTestAccepted else {
    log("macOS dropped the self-test event: this process may not post mouse events")
    exit(77)
}

// MARK: - Request loop

let deadline = Date().addingTimeInterval(maxSeconds)
let stopFile = directory.appendingPathComponent("stop")
var held: HeldButton?

func shutdownReason() -> String? {
    if fileManager.fileExists(atPath: stopFile.path) { return "stop file found" }
    if !fileManager.fileExists(atPath: directory.path) { return "directory removed" }
    if Date() >= deadline { return "max lifetime of \(Int(maxSeconds))s reached" }
    return nil
}

func abandonedReason(_ button: HeldButton) -> String? {
    if !processIsAlive(button.ownerPID) { return "requesting process \(button.ownerPID) exited" }
    if Date().timeIntervalSince(button.lastRequest) > idleReleaseSeconds {
        return "no request for \(Int(idleReleaseSeconds))s"
    }
    return nil
}

/// Waits between two steps of a move. Returns why the move must stop, if it must.
func pauseMove(_ seconds: TimeInterval, holding button: HeldButton) -> String? {
    let end = Date().addingTimeInterval(seconds)
    while true {
        if let reason = shutdownReason() ?? abandonedReason(button) { return reason }
        let remaining = end.timeIntervalSinceNow
        if remaining <= 0 { return nil }
        pause(min(remaining, 0.05))
    }
}

/// Returns false, with the button still held, when the event could not be created.
@discardableResult
func release(reason: String) -> Bool {
    guard let button = held else { return true }
    guard post(.leftMouseUp, at: button.point, source: source) else { return false }
    pause(0.05)
    log("released at \(describe(button.point)) (\(reason)); leftButtonDown=\(leftButtonIsDown())")
    held = nil
    return true
}

func perform(_ request: Request) -> Ack {
    if let button = held, button.ownerPID != request.pid {
        return Ack(ok: false, detail: "\(request.kind.rawValue) from pid \(request.pid) while pid \(button.ownerPID) holds the button")
    }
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
        let duration = max(0, request.duration ?? 0.3)
        guard steps <= maxMoveSteps, duration <= maxMoveDuration else {
            return Ack(ok: false, detail: "move of \(steps) steps over \(duration)s exceeds \(maxMoveSteps) steps or \(maxMoveDuration)s")
        }
        let stepPause = duration / Double(steps)
        let start = button.point
        button.lastRequest = Date()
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
            held = button
            if let reason = pauseMove(stepPause, holding: button) {
                release(reason: reason)
                return Ack(ok: false, detail: "move stopped at \(describe(point)): \(reason)")
            }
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
        guard release(reason: "requested") else {
            return Ack(ok: false, detail: "could not create leftMouseUp")
        }
        let detail = "release at \(describe(target)): cursor \(describe(cursorLocation())), leftButtonDown=\(leftButtonIsDown())"
        return Ack(ok: true, detail: detail)
    }
}

func makeListener(port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var enabled: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, listen(fd, 4) == 0 else {
        close(fd)
        return nil
    }
    return fd
}

func waitReadable(_ fd: Int32, milliseconds: Int32) -> Bool {
    var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    return poll(&descriptor, 1, milliseconds) > 0
}

/// Reads one newline-terminated line, or nil when the peer closes or stalls first.
func readLine(from fd: Int32, timeout: TimeInterval) -> Data? {
    var line = Data()
    var byte: UInt8 = 0
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        guard waitReadable(fd, milliseconds: 100) else { continue }
        guard read(fd, &byte, 1) == 1 else { return nil }
        if byte == UInt8(ascii: "\n") { return line }
        line.append(byte)
    }
    return nil
}

func writeAll(_ data: Data, to fd: Int32) {
    data.withUnsafeBytes { buffer in
        guard let base = buffer.baseAddress else { return }
        var offset = 0
        while offset < buffer.count {
            let written = write(fd, base.advanced(by: offset), buffer.count - offset)
            if written <= 0 { return }
            offset += written
        }
    }
}

/// The JSON part of a request line, or nil when the line does not start with the token.
/// Compares every byte so the time taken says nothing about how much matched.
func authorizedPayload(of line: Data) -> Data? {
    let prefix = token + Data(" ".utf8)
    guard line.count > prefix.count else { return nil }
    let difference = zip(line, prefix).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) }
    return difference == 0 ? Data(line.dropFirst(prefix.count)) : nil
}

func serve(_ connection: Int32) {
    defer { close(connection) }
    var enabled: Int32 = 1
    setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    let ack: Ack
    if let line = readLine(from: connection, timeout: 2) {
        if let payload = authorizedPayload(of: line) {
            do {
                ack = perform(try JSONDecoder().decode(Request.self, from: payload))
            } catch {
                ack = Ack(ok: false, detail: "unreadable request: \(error)")
            }
        } else {
            ack = Ack(ok: false, detail: "missing or wrong token")
        }
    } else {
        ack = Ack(ok: false, detail: "no request line within 2s")
    }
    if !ack.ok {
        log("request failed: \(ack.detail)")
    }
    guard var reply = try? JSONEncoder().encode(ack) else { return }
    reply.append(UInt8(ascii: "\n"))
    writeAll(reply, to: connection)
}

guard let listener = makeListener(port: port) else {
    log("cannot listen on 127.0.0.1:\(port): \(String(cString: strerror(errno)))")
    exit(71)
}

do {
    try writeJSON(
        Ready(
            pid: getpid(),
            postEventAccess: postEventAccess,
            accessibilityTrusted: accessibilityTrusted
        ),
        to: directory.appendingPathComponent("ready.json")
    )
} catch {
    log("cannot write ready.json: \(error)")
    exit(73)
}

log("listening on 127.0.0.1:\(port)")

while true {
    if let reason = shutdownReason() {
        release(reason: reason)
        log("\(reason), exiting")
        break
    }
    if let button = held, let reason = abandonedReason(button) {
        release(reason: reason)
    }
    if waitReadable(listener, milliseconds: 20) {
        let connection = accept(listener, nil, nil)
        if connection >= 0 {
            serve(connection)
        }
    }
}
close(listener)
