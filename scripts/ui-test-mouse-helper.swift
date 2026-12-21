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
// The job's directory receives ready.json after the permission self-test. While the
// button is down, the helper releases it if the requesting process exits or sends
// nothing for --idle-release-seconds. It exits when the directory holds a "stop"
// file, when the directory disappears, or after --max-seconds.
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
            accessibilityTrusted: accessibilityTrusted,
            selfTestAccepted: selfTestAccepted
        ),
        to: directory.appendingPathComponent("ready.json")
    )
} catch {
    log("cannot write ready.json: \(error)")
    exit(73)
}

let deadline = Date().addingTimeInterval(maxSeconds)
let stopFile = directory.appendingPathComponent("stop")
log("listening on 127.0.0.1:\(port)")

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
    if waitReadable(listener, milliseconds: 20) {
        let connection = accept(listener, nil, nil)
        if connection >= 0 {
            serve(connection)
        }
    }
}
close(listener)
