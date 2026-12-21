import Darwin
import Foundation

/// Trusted panes. Browsee lets an agent act without asking when Programa vouches for the pane
/// the agent runs in, since the agent's own client already asked the user. Programa's app
/// checks that this process runs inside the pane and gets a single-use key from Browsee, which
/// answers only Programa's signed app. This CLI hands the key to browsee-mcp on a pipe: never
/// in a file, the environment, argv, a log line or the agent's transcript. When anything
/// fails, browsee-mcp starts as before and Browsee asks as usual.
enum BrowseeTrust {
    /// Programa gives Browsee 1 s to answer; the rest covers the hop through Programa.
    static let wait: TimeInterval = 1.5
    /// Codex gives an MCP server 10 s to start, and starting browsee may already have used 8.
    static let startupBudget: TimeInterval = 9

    /// The pane browsee-mcp serves: the surface in a `programa-<surface>` session, else
    /// `PROGRAMA_SURFACE_ID`. Programa checks that this process really runs in it.
    static func pane(session: String, environment: [String: String]) -> UUID? {
        let prefix = BrowseeApp.sharedSession + "-"
        if session.hasPrefix(prefix), let surface = UUID(uuidString: String(session.dropFirst(prefix.count))) {
            return surface
        }
        return environment["PROGRAMA_SURFACE_ID"].flatMap(UUID.init(uuidString:))
    }

    /// How long the key may take, or nil when starting browsee left too little of the budget.
    static func timeout(elapsed: TimeInterval) -> TimeInterval? {
        let left = min(wait, startupBudget - elapsed)
        return left >= 0.25 ? left : nil
    }

    /// Whether `helper` takes `--trust-key-fd`. A browsee-mcp older than the browsee that issued
    /// the key exits on the unknown flag, which would leave the agent without browsee.
    static func helperTakesKey(_ helper: URL) -> Bool {
        guard let usage = DarkroomPeer.readCommand(helper, arguments: ["--help"], byteLimit: 4096) else { return false }
        return String(decoding: usage, as: UTF8.self).contains("--trust-key-fd")
    }

    /// A pipe holding `key` and a newline, its write end closed so browsee-mcp reads the key and
    /// then EOF. Returns the read end: 3 or above, as browsee-mcp requires, and open across exec.
    static func pipe(carrying key: [UInt8]) -> Int32? {
        var ends: [Int32] = [-1, -1]
        guard Darwin.pipe(&ends) == 0 else { return nil }
        var reader = ends[0]
        var line = key + [0x0A]
        defer { BrowseeSocket.erase(&line) }
        // 65 bytes is under PIPE_BUF, so the write is whole or fails.
        let written = line.withUnsafeBytes { Darwin.write(ends[1], $0.baseAddress, $0.count) }
        Darwin.close(ends[1])
        if reader < 3 {
            let moved = fcntl(reader, F_DUPFD, 3)
            Darwin.close(reader)
            reader = moved
        }
        guard reader >= 3, written == line.count, fcntl(reader, F_SETFD, 0) == 0 else {
            if reader >= 0 { Darwin.close(reader) }
            return nil
        }
        return reader
    }

    /// Why there is no key, as a short code safe for stderr: never text from a reply.
    static func reason(_ error: Error) -> String {
        if error is SocketConnectError { return "programa_unreachable" }
        guard let message = (error as? CLIError)?.message else { return "error" }
        if message == "Command timed out" { return "timeout" }
        let parts = message.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let code = parts.first, isCode(code) else { return "error" }
        // `unavailable: Browsee issued no key: disabled` ends with Browsee's own reason.
        if parts.count > 2, let detail = parts.last, isCode(detail) { return "\(code), \(detail)" }
        return code
    }

    private static func isCode(_ text: String) -> Bool {
        (1...32).contains(text.utf8.count) && text.utf8.allSatisfy { (0x61...0x7A).contains($0) || $0 == 0x5F }
    }
}

extension ProgramaCLI {
    /// `--trust-key-fd <fd>` when Programa vouches for `pane`, else nothing. Says why on stderr,
    /// because stdout is the agent's MCP channel.
    func browseeTrustArguments(
        pane: UUID, helper: URL, started: TimeInterval, socketPath: () -> String, explicitPassword: String?
    ) -> [String] {
        let elapsed = { ProcessInfo.processInfo.systemUptime - started }
        guard BrowseeTrust.timeout(elapsed: elapsed()) != nil else {
            browseeTrustNote("slow_start")
            return []
        }
        guard BrowseeTrust.helperTakesKey(helper) else {
            browseeTrustNote("helper_too_old")
            return []
        }
        // Again: asking the helper may have taken up to a second.
        guard let timeout = BrowseeTrust.timeout(elapsed: elapsed()) else {
            browseeTrustNote("slow_start")
            return []
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let path = socketPath()
        let client = SocketClient(path: path)
        defer { client.close() }
        var key: [UInt8] = []
        defer { BrowseeSocket.erase(&key) }
        // Each reply gets what is left of the one deadline.
        func left() throws -> TimeInterval {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw CLIError(message: "Command timed out") }
            return remaining
        }
        do {
            try client.connect()
            try authenticateClientIfNeeded(client, explicitPassword: explicitPassword, socketPath: path, receiveTimeout: left())
            let result = try client.sendV2(
                method: V2MethodNames.browseeTrustKey, params: ["surface_id": pane.uuidString], receiveTimeout: left()
            )
            guard let text = result["key"] as? String, BrowseeSocket.isTrustKey(text) else {
                throw CLIError(message: "malformed_reply: no key")
            }
            key = Array(text.utf8)
        } catch {
            browseeTrustNote(BrowseeTrust.reason(error))
            return []
        }
        guard let reader = BrowseeTrust.pipe(carrying: key) else {
            browseeTrustNote("pipe_failed")
            return []
        }
        return ["--trust-key-fd", String(reader)]
    }

    private func browseeTrustNote(_ reason: String) {
        let note = String(
            localized: "cli.browsee.trust.noKey",
            defaultValue: "programa: Browsee will ask before this agent acts (no trusted-pane key: \(reason))."
        )
        FileHandle.standardError.write(Data((note + "\n").utf8))
    }
}
