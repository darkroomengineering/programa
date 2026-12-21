import Darwin
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// `browsee.trust_key` with stand-ins for the terminal and for Browsee. No app window, no real
/// Browsee: Browsee's socket is a local Unix socket served by this test.
final class BrowseeTrustTests: XCTestCase {
    private let surface = UUID(uuidString: "0F6C7B52-3D4E-4A1B-9C2D-5E6F7A8B9C0D")!
    private let key = String(repeating: "a1", count: 32)

    private func pane(root: pid_t = getpid()) -> BrowseeTrustGrant.Pane {
        BrowseeTrustGrant.Pane(surfaceID: surface, root: root, label: "web · claude")
    }

    /// This test process as the socket peer, recorded as it was when it connected.
    private func me() throws -> TerminalController.SocketPeer {
        TerminalController.SocketPeer(pid: getpid(), started: try XCTUnwrap(TerminalController.processStart(getpid())))
    }

    private func errorCode(_ result: TerminalController.V2CallResult) -> String? {
        guard case let .err(code, _, _) = result else { return nil }
        return code
    }

    // MARK: Binding the caller to the terminal

    func testCallerInTheTerminalGetsBrowseesKeyForThatPane() throws {
        var asked: [BrowseeTrustGrant.Pane] = []
        let result = BrowseeTrustGrant.decide(caller: try me(), pane: { pane() }, issue: { pane in
            asked.append(pane)
            return .issued(key: key)
        })
        guard case let .ok(payload) = result, let fields = payload as? [String: Any] else {
            return XCTFail("expected a key, got \(result)")
        }
        XCTAssertEqual(fields["key"] as? String, key)
        XCTAssertEqual(fields["pane_id"] as? String, "programa-\(surface.uuidString)")
        XCTAssertEqual(asked, [pane()])
    }

    func testCallerOutsideTheTerminalIsRefusedBeforeBrowseeIsAsked() throws {
        let other = try startSleeper()
        let result = BrowseeTrustGrant.decide(caller: try me(), pane: { pane(root: other.processIdentifier) }, issue: { _ in
            XCTFail("Browsee must not be asked for a caller outside the terminal")
            return .issued(key: key)
        })
        XCTAssertEqual(errorCode(result), "permission_denied")
    }

    func testProcessTreeWalkFollowsParentsOnly() throws {
        let child = try startSleeper()
        XCTAssertTrue(TerminalController.process(child.processIdentifier, runsUnder: getpid()))
        XCTAssertTrue(TerminalController.process(getpid(), runsUnder: getpid()))
        XCTAssertFalse(TerminalController.process(getpid(), runsUnder: child.processIdentifier))
    }

    func testCallerPidReusedDuringTheWalkIsRefused() {
        var reads = 0
        let result = BrowseeTrustGrant.decide(
            caller: TerminalController.SocketPeer(pid: getpid(), started: TerminalController.ProcessStart(seconds: 1, microseconds: 0)),
            pane: { pane() },
            startOf: { _ in
                reads += 1
                return TerminalController.ProcessStart(seconds: UInt64(reads), microseconds: 0)
            },
            runsUnder: { _, _ in true },
            issue: { _ in .issued(key: key) }
        )
        XCTAssertEqual(errorCode(result), "permission_denied")
    }

    /// The process that connected exited while a child kept the socket open, and a process in the
    /// terminal now has its pid.
    func testCallerPidReusedSinceItConnectedIsRefused() {
        var lookedUp = false
        let result = BrowseeTrustGrant.decide(
            caller: TerminalController.SocketPeer(pid: getpid(), started: TerminalController.ProcessStart(seconds: 1, microseconds: 0)),
            pane: { lookedUp = true; return pane() },
            issue: { _ in
                XCTFail("Browsee must not be asked for a process that did not connect")
                return .issued(key: key)
            }
        )
        XCTAssertEqual(errorCode(result), "unavailable")
        XCTAssertFalse(lookedUp)
    }

    /// Each connection runs on its own thread, which records the process that connected.
    func testConnectionRecordsItsPeerOnItsOwnThread() throws {
        let recorded = RecordedPeer()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            TerminalController.v2SetCurrentSocketClientFD(-1, peerPid: getpid())
            recorded.peer = TerminalController.v2SocketPeerAtConnect()
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(recorded.peer, try me())
        XCTAssertNil(TerminalController.v2SocketPeerAtConnect(), "another thread has no peer")
    }

    func testUnknownCallerOrClosedTerminalGetsNoKey() throws {
        var lookedUp = false
        let unknown = BrowseeTrustGrant.decide(caller: nil, pane: { lookedUp = true; return pane() }, issue: { _ in .issued(key: key) })
        XCTAssertEqual(errorCode(unknown), "unavailable")
        XCTAssertFalse(lookedUp)

        let closed = BrowseeTrustGrant.decide(caller: try me(), pane: { nil }, issue: { _ in
            XCTFail("no terminal, no request")
            return .issued(key: key)
        })
        XCTAssertEqual(errorCode(closed), "not_found")
    }

    func testBrowseeRefusalOrSilenceIsReportedWithItsReason() throws {
        for outcome in [BrowseeTrustKeyClient.Outcome.refused(reason: "disabled"), .unavailable(reason: "not_running")] {
            let result = BrowseeTrustGrant.decide(caller: try me(), pane: { pane() }, issue: { _ in outcome })
            guard case let .err(code, _, data) = result else { return XCTFail("expected an error for \(outcome)") }
            XCTAssertEqual(code, "unavailable")
            let reason: String
            switch outcome {
            case let .refused(text), let .unavailable(text): reason = text
            case .issued: reason = ""
            }
            XCTAssertEqual((data as? [String: Any])?["reason"] as? String, reason)
        }
    }

    func testLabelShowsVisibleTitlesWithinBrowseesLimit() {
        XCTAssertEqual(BrowseeTrustGrant.label(workspace: "web", pane: "claude"), "web · claude")
        XCTAssertEqual(BrowseeTrustGrant.label(workspace: "web", pane: "web"), "web")
        XCTAssertEqual(BrowseeTrustGrant.label(workspace: "we\u{202E}b\n", pane: " "), "web")
        XCTAssertEqual(BrowseeTrustGrant.label(workspace: "", pane: ""), "Programa")
        XCTAssertEqual(BrowseeTrustGrant.label(workspace: String(repeating: "x", count: 300), pane: "").unicodeScalars.count, 128)
    }

    // MARK: Browsee's reply

    private func outcome(_ reply: String, pane paneID: String = "programa-p") -> BrowseeTrustKeyClient.Outcome {
        BrowseeTrustKeyClient.outcome(reply: Array(reply.utf8)[...], paneID: paneID)
    }

    func testOnlyAWellFormedKeyForThisPaneCounts() {
        XCTAssertEqual(outcome(#"{"ok":true,"key":"\#(key)","pane_id":"programa-p"}"#), .issued(key: key))
        for reply in [
            #"{"ok":true,"key":"\#(key.dropLast())","pane_id":"programa-p"}"#,
            #"{"ok":true,"key":"\#(key.dropLast())g","pane_id":"programa-p"}"#,
            #"{"ok":true,"key":"\#(key)","pane_id":"programa-other"}"#,
            #"{"ok":true,"pane_id":"programa-p"}"#,
            #"{"key":"\#(key)","pane_id":"programa-p"}"#,
            "not json",
        ] {
            XCTAssertEqual(outcome(reply), .unavailable(reason: "malformed_reply"), reply)
        }
    }

    func testBrowseesRefusalReasonIsKeptOnlyWhenItIsAToken() {
        for reason in ["disabled", "untrusted", "capacity", "invalid_pane_id"] {
            XCTAssertEqual(outcome(#"{"ok":false,"error":"\#(reason)"}"#), .refused(reason: reason))
        }
        for reply in [#"{"ok":false,"error":"Turn it on"}"#, #"{"ok":false}"#, #"{"ok":false,"error":""}"#] {
            XCTAssertEqual(outcome(reply), .unavailable(reason: "malformed_reply"), reply)
        }
    }

    // MARK: Talking to Browsee's socket

    func testIssueSendsThePaneAndReadsTheKey() throws {
        let browsee = try FakeBrowseeSocket(reply: #"{"ok":true,"key":"\#(key)","pane_id":"programa-p"}"# + "\n")
        let client = BrowseeTrustKeyClient(endpoint: { browsee.path }, peerIsBrowsee: { _ in true })
        XCTAssertEqual(client.issue(paneID: "programa-p", label: "web · claude"), .issued(key: key))
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: browsee.receivedRequest()) as? [String: Any])
        let issue = try XCTUnwrap(request["browsee_issue_trust_key"] as? [String: Any])
        XCTAssertEqual(issue["pane_id"] as? String, "programa-p")
        XCTAssertEqual(issue["label"] as? String, "web · claude")
    }

    func testIssueTellsAnImpostorNothing() throws {
        let impostor = try FakeBrowseeSocket(reply: #"{"ok":true,"key":"\#(key)","pane_id":"programa-p"}"# + "\n")
        let client = BrowseeTrustKeyClient(endpoint: { impostor.path }, peerIsBrowsee: { _ in false })
        XCTAssertEqual(client.issue(paneID: "programa-p", label: "web"), .unavailable(reason: "not_browsee"))
        XCTAssertTrue(impostor.receivedRequest().isEmpty)
    }

    func testIssueGivesUpOnASilentOrMissingBrowsee() throws {
        let silent = try FakeBrowseeSocket(reply: nil)
        let started = ContinuousClock.now
        let client = BrowseeTrustKeyClient(endpoint: { silent.path }, peerIsBrowsee: { _ in true }, timeout: .milliseconds(300))
        XCTAssertEqual(client.issue(paneID: "programa-p", label: "web"), .unavailable(reason: "no_reply"))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))

        let rambling = try FakeBrowseeSocket(reply: String(repeating: "x", count: 2048))
        let chatty = BrowseeTrustKeyClient(endpoint: { rambling.path }, peerIsBrowsee: { _ in true })
        XCTAssertEqual(chatty.issue(paneID: "programa-p", label: "web"), .unavailable(reason: "no_reply"))

        // A line that ends just past Browsee's 512-byte reply is still too long.
        let longLine = try FakeBrowseeSocket(reply: String(repeating: "x", count: 600) + "\n")
        let long = BrowseeTrustKeyClient(endpoint: { longLine.path }, peerIsBrowsee: { _ in true })
        XCTAssertEqual(long.issue(paneID: "programa-p", label: "web"), .unavailable(reason: "no_reply"))

        let closed = BrowseeTrustKeyClient(endpoint: { nil }, peerIsBrowsee: { _ in true })
        XCTAssertEqual(closed.issue(paneID: "programa-p", label: "web"), .unavailable(reason: "not_running"))
    }

    private func startSleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        addTeardownBlock { process.terminate() }
        return process
    }
}

/// What a connection thread recorded, handed to the test thread under a lock.
private final class RecordedPeer: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TerminalController.SocketPeer?

    var peer: TerminalController.SocketPeer? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// One connection on a Unix socket standing in for Browsee's: records the request line, then
/// writes `reply` and closes, or with no reply holds the connection open until the test ends.
private final class FakeBrowseeSocket: @unchecked Sendable {
    let path = "/tmp/pbt-\(UUID().uuidString.prefix(8)).sock"
    private let listener: Int32
    private let finished = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private var request = Data()

    init(reply: String?) throws {
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let name = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard listener >= 0, bound == 0, listen(listener, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        DispatchQueue.global().async { [self] in serve(reply) }
    }

    deinit {
        release.signal()
        close(listener)
        unlink(path)
    }

    /// What the client sent before it hung up or got its reply.
    func receivedRequest() -> Data {
        _ = finished.wait(timeout: .now() + 5)
        return request
    }

    private func serve(_ reply: String?) {
        let connection = accept(listener, nil, nil)
        guard connection >= 0 else {
            finished.signal()
            return
        }
        var enabled: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var buffer = [UInt8](repeating: 0, count: 512)
        while !request.contains(0x0A) {
            let count = read(connection, &buffer, buffer.count)
            guard count > 0 else { break }
            request.append(contentsOf: buffer[..<count])
        }
        if let reply {
            _ = reply.utf8CString.withUnsafeBytes { write(connection, $0.baseAddress, $0.count - 1) }
        } else {
            _ = release.wait(timeout: .now() + 2)
        }
        close(connection)
        finished.signal()
    }
}
