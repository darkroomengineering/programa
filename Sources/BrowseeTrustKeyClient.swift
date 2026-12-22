import Darwin
import Foundation

/// Asks the running Browsee for a single-use key that trusts one Programa pane, Browsee's
/// "Trust Programa panes" setting. Browsee issues a key only to a Programa signed by Darkroom,
/// and only while that setting and "Let other apps control my tabs" are on. A key is 64 hex
/// digits, works once and expires after 60 seconds. The buffers this client owns are zeroed
/// once read; the copies Foundation makes while parsing cannot be.
nonisolated struct BrowseeTrustKeyClient: Sendable {
    enum Outcome: Equatable, Sendable {
        case issued(key: String)
        /// Browsee answered and declined, for example `disabled` while the setting is off.
        case refused(reason: String)
        /// No genuine Browsee answered as expected.
        case unavailable(reason: String)
    }

    /// Browsee's MCP socket, or nil while Browsee does not run.
    var endpoint: @Sendable () -> String?
    /// Whether the process on the other end of a connected socket is Browsee, signed by Darkroom.
    var peerIsBrowsee: @Sendable (Int32) -> Bool
    /// The whole exchange, from connecting to Browsee's last byte.
    var timeout: Duration = .seconds(1)

    static let live = BrowseeTrustKeyClient(
        endpoint: { BrowseeSocket.endpoint(pids: nil) },
        peerIsBrowsee: { BrowseeStatusClient.peerIsBrowsee($0, uid: geteuid()) }
    )

    /// Browsee answers one line, `{"ok":true,"key":…,"pane_id":…}` or `{"ok":false,"error":…}`.
    private static let maxReplyBytes = 512

    func issue(paneID: String, originPaneID: String? = nil, label: String) -> Outcome {
        let deadline = ContinuousClock.now + timeout
        guard let path = endpoint() else { return .unavailable(reason: "not_running") }
        guard let request = Self.request(paneID: paneID, originPaneID: originPaneID, label: label) else {
            return .unavailable(reason: "invalid_request")
        }
        guard let fd = UnixDomainFDPassing.connect(to: path) else { return .unavailable(reason: "unreachable") }
        defer { Darwin.close(fd) }
        // Checked before writing, so a socket another process put in Browsee's place never learns the pane.
        guard peerIsBrowsee(fd) else { return .unavailable(reason: "not_browsee") }
        var reply = [UInt8]()
        reply.reserveCapacity(Self.maxReplyBytes + Self.chunkBytes)
        defer { BrowseeSocket.erase(&reply) }
        guard Self.write(request, to: fd, until: deadline),
              let end = Self.readLine(from: fd, into: &reply, until: deadline) else {
            return .unavailable(reason: "no_reply")
        }
        return Self.outcome(reply: reply[..<end], paneID: paneID)
    }

    /// `originPaneID` lets Browsee refuse a shell whose pane was revoked under an earlier id. A
    /// Browsee that does not know the field ignores it.
    static func request(paneID: String, originPaneID: String?, label: String) -> Data? {
        var fields = ["label": label, "pane_id": paneID]
        fields["origin_pane_id"] = originPaneID
        guard var line = try? JSONSerialization.data(withJSONObject: ["browsee_issue_trust_key": fields], options: [.sortedKeys]) else { return nil }
        line.append(0x0A)
        return line
    }

    /// What Browsee's reply means. Anything but a well-formed key for this pane counts as no key.
    static func outcome(reply: ArraySlice<UInt8>, paneID: String) -> Outcome {
        var data = Data(reply)
        defer { data.resetBytes(in: 0..<data.count) }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ok = object["ok"] as? Bool else { return .unavailable(reason: "malformed_reply") }
        if ok {
            guard let key = object["key"] as? String, BrowseeSocket.isTrustKey(key),
                  object["pane_id"] as? String == paneID else { return .unavailable(reason: "malformed_reply") }
            return .issued(key: key)
        }
        // Only a short lowercase token is echoed back, never text of Browsee's choosing.
        guard let reason = object["error"] as? String, (1...32).contains(reason.utf8.count),
              reason.utf8.allSatisfy({ (0x61...0x7A).contains($0) || $0 == 0x5F }) else {
            return .unavailable(reason: "malformed_reply")
        }
        return .refused(reason: reason)
    }

    private static let chunkBytes = 256

    private static func write(_ request: Data, to fd: Int32, until deadline: ContinuousClock.Instant) -> Bool {
        request.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            var sent = 0
            while sent < bytes.count {
                guard wait(fd, for: Int16(POLLOUT), until: deadline) else { return false }
                let count = Darwin.write(fd, base + sent, bytes.count - sent)
                if count < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    return false
                }
                sent += count
            }
            return true
        }
    }

    /// Reads into `reply` until its first newline, or until Browsee closes after an unterminated
    /// line, and returns where the line ends. Nil on timeout, an error or an oversized reply.
    private static func readLine(from fd: Int32, into reply: inout [UInt8], until deadline: ContinuousClock.Instant) -> Int? {
        var chunk = [UInt8](repeating: 0, count: chunkBytes)
        defer { BrowseeSocket.erase(&chunk) }
        while true {
            if let newline = reply.firstIndex(of: 0x0A) { return newline <= maxReplyBytes ? newline : nil }
            guard reply.count <= maxReplyBytes, wait(fd, for: Int16(POLLIN), until: deadline) else { return nil }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            if count == 0 { return reply.isEmpty ? nil : reply.count }
            reply.append(contentsOf: chunk[..<count])
        }
    }

    private static func wait(_ fd: Int32, for events: Int16, until deadline: ContinuousClock.Instant) -> Bool {
        while true {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { return false }
            let (seconds, attoseconds) = left.components
            let milliseconds = Int32(clamping: seconds * 1000 + attoseconds / 1_000_000_000_000_000 + 1)
            var poller = pollfd(fd: fd, events: events, revents: 0)
            let ready = poll(&poller, 1, milliseconds)
            if ready > 0 { return poller.revents & (events | Int16(POLLHUP)) != 0 }
            if ready == 0 || errno != EINTR { return false }
        }
    }
}
