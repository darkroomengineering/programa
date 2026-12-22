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

    /// A pane whose terminal started this test process, pinned as it is now.
    private func pane(root: TerminalController.PinnedProcess? = TerminalController.PinnedProcess(pid: getpid())) -> BrowseeTrustGrant.Pane {
        BrowseeTrustGrant.Pane(surfaceID: surface, root: root, label: "web · claude")
    }

    /// This test process as the socket peer, recorded as it was when it connected.
    private func me() throws -> TerminalController.PinnedProcess {
        try XCTUnwrap(TerminalController.PinnedProcess(pid: getpid()))
    }

    /// `pid` with a start time no live process has.
    private func pinned(_ pid: pid_t, startedAt seconds: UInt64) -> TerminalController.PinnedProcess {
        TerminalController.PinnedProcess(pid: pid, started: TerminalController.ProcessStart(seconds: seconds, microseconds: 0))
    }

    /// `decide` on a socket set to Programa processes only, the one mode that vouches for panes.
    private func decide(
        caller: TerminalController.PinnedProcess?,
        pane: () -> BrowseeTrustGrant.Pane?,
        startOf: (pid_t) -> TerminalController.ProcessStart? = TerminalController.processStart,
        runsUnder: (pid_t, pid_t) -> Bool = TerminalController.process(_:runsUnder:),
        issue: (BrowseeTrustGrant.Pane) -> BrowseeTrustKeyClient.Outcome
    ) -> TerminalController.V2CallResult {
        BrowseeTrustGrant.decide(
            socketMode: .programaOnly, caller: caller, pane: pane, startOf: startOf, runsUnder: runsUnder, issue: issue
        )
    }

    private func errorCode(_ result: TerminalController.V2CallResult) -> String? {
        guard case let .err(code, _, _) = result else { return nil }
        return code
    }

    // MARK: Binding the caller to the terminal

    func testCallerInTheTerminalGetsBrowseesKeyForThatPane() throws {
        var asked: [BrowseeTrustGrant.Pane] = []
        let result = decide(caller: try me(), pane: { pane() }, issue: { pane in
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
        let result = decide(caller: try me(), pane: { pane(root: .init(pid: other.processIdentifier)) }, issue: { _ in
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

    /// The caller exited during the walk, so whatever the walk found, it followed a process that
    /// no longer runs: the caller is gone, not outside the terminal.
    func testCallerPidReusedDuringTheWalkIsRefused() {
        for inside in [true, false] {
            let root = pinned(getpid() + 1, startedAt: 7)
            var reads = 0
            let result = decide(
                caller: pinned(getpid(), startedAt: 1),
                pane: { pane(root: root) },
                startOf: { pid in
                    guard pid == getpid() else { return root.started }
                    reads += 1
                    return TerminalController.ProcessStart(seconds: UInt64(reads), microseconds: 0)
                },
                runsUnder: { _, _ in inside },
                issue: { _ in .issued(key: key) }
            )
            XCTAssertEqual(errorCode(result), "unavailable", "the walk found the caller inside: \(inside)")
        }
    }

    /// The process that connected exited while a child kept the socket open, and a process in the
    /// terminal now has its pid.
    func testCallerPidReusedSinceItConnectedIsRefused() {
        var lookedUp = false
        let result = decide(
            caller: pinned(getpid(), startedAt: 1),
            pane: { lookedUp = true; return pane() },
            issue: { _ in
                XCTFail("Browsee must not be asked for a process that did not connect")
                return .issued(key: key)
            }
        )
        XCTAssertEqual(errorCode(result), "unavailable")
        XCTAssertFalse(lookedUp)
    }

    // MARK: The terminal's own process

    /// The terminal's process exited and another process got its pid, perhaps one the caller runs
    /// under, while the terminal still reports the old pid.
    func testPaneRootReplacedSinceTheTerminalStartedItIsRefusedBeforeBrowseeIsAsked() throws {
        let result = decide(caller: try me(), pane: { pane(root: pinned(getpid(), startedAt: 1)) }, issue: { _ in
            XCTFail("Browsee must not be asked for a terminal whose process ended")
            return .issued(key: key)
        })
        XCTAssertEqual(errorCode(result), "unavailable")
    }

    func testPaneRootReplacedDuringTheWalkIsRefused() throws {
        let caller = try me()
        for inside in [true, false] {
            let root = pinned(getpid() + 1, startedAt: 7)
            var rootReads = 0
            let result = decide(
                caller: caller,
                pane: { pane(root: root) },
                startOf: { pid in
                    guard pid == root.pid else { return caller.started }
                    rootReads += 1
                    return rootReads == 1 ? root.started : TerminalController.ProcessStart(seconds: 8, microseconds: 0)
                },
                runsUnder: { _, _ in inside },
                issue: { _ in
                    XCTFail("Browsee must not be asked when the terminal's process changed during the walk")
                    return .issued(key: key)
                }
            )
            XCTAssertEqual(errorCode(result), "unavailable", "the walk found the caller inside: \(inside)")
        }
    }

    func testPaneWithoutALiveRootGetsNoKey() throws {
        let result = decide(caller: try me(), pane: { pane(root: nil) }, issue: { _ in
            XCTFail("a terminal with no process to vouch under gets no key")
            return .issued(key: key)
        })
        XCTAssertEqual(errorCode(result), "unavailable")
    }

    /// A terminal vouches only under the process Programa pinned when it started or restored it,
    /// and only while the terminal still runs that process.
    func testPaneRootIsThePinnedProcessWhileTheTerminalRunsIt() {
        let root = pinned(4242, startedAt: 7)
        XCTAssertEqual(BrowseeTrustGrant.root(pinned: root, current: 4242, exited: false, interrupted: false), root)
        XCTAssertNil(BrowseeTrustGrant.root(pinned: root, current: 4242, exited: true, interrupted: false), "its process exited")
        XCTAssertNil(BrowseeTrustGrant.root(pinned: root, current: 4242, exited: false, interrupted: true), "its agent was interrupted")
        XCTAssertNil(BrowseeTrustGrant.root(pinned: root, current: 4343, exited: false, interrupted: false), "it runs another process")
        XCTAssertNil(BrowseeTrustGrant.root(pinned: root, current: nil, exited: false, interrupted: false), "it reports no process")
        XCTAssertNil(BrowseeTrustGrant.root(pinned: nil, current: 4242, exited: false, interrupted: false), "never pinned")
        XCTAssertNil(BrowseeTrustGrant.root(pinned: pinned(1, startedAt: 7), current: 1, exited: false, interrupted: false), "launchd")
    }

    /// A new terminal vouches under the child Programa just started, as Programa first sees it.
    func testNewTerminalPinsTheChildProgramaJustStarted() {
        let started = TerminalController.ProcessStart(seconds: 9, microseconds: 1)
        XCTAssertEqual(
            BrowseeTrustGrant.pinRoot(pid: 4242, started: started, recorded: nil, revived: false),
            TerminalController.PinnedProcess(pid: 4242, started: started)
        )
        XCTAssertNil(BrowseeTrustGrant.pinRoot(pid: 4242, started: nil, recorded: nil, revived: false), "the child is already gone")
        XCTAssertNil(BrowseeTrustGrant.pinRoot(pid: 1, started: started, recorded: nil, revived: false), "launchd")
    }

    /// A restored terminal's process was started by an earlier run of Programa and reparented
    /// since, so its saved pid may name another process by now. Programa vouches under it only
    /// while the process under that pid started when the one it recorded did: not under a process
    /// that took the pid while Programa was closed, nor for a terminal saved with no start time.
    func testRestoredTerminalPinsOnlyTheProcessProgramaRecorded() {
        let started = TerminalController.ProcessStart(seconds: 9, microseconds: 1)
        let other = TerminalController.ProcessStart(seconds: 11, microseconds: 0)
        XCTAssertEqual(
            BrowseeTrustGrant.pinRoot(pid: 4242, started: started, recorded: started, revived: true),
            TerminalController.PinnedProcess(pid: 4242, started: started)
        )
        XCTAssertNil(BrowseeTrustGrant.pinRoot(pid: 4242, started: other, recorded: started, revived: true), "another process has the pid")
        XCTAssertNil(BrowseeTrustGrant.pinRoot(pid: 4242, started: started, recorded: nil, revived: true), "no start time was recorded")
        XCTAssertNil(BrowseeTrustGrant.pinRoot(pid: 4242, started: nil, recorded: started, revived: true), "no process has the pid")
    }

    // MARK: The socket

    /// In the socket's other modes any process running as the user can connect, type into a pane
    /// and start `programa browsee mcp` there on stdio it controls, so no pane gets a key.
    func testOnlyASocketForProgramaProcessesGetsAKey() throws {
        for mode in SocketControlMode.allCases where mode != .programaOnly {
            var lookedUp = false
            let result = BrowseeTrustGrant.decide(
                socketMode: mode, caller: try me(), pane: { lookedUp = true; return pane() }, issue: { _ in
                    XCTFail("Browsee must not be asked on a \(mode.rawValue) socket")
                    return .issued(key: key)
                }
            )
            guard case let .err(code, _, data) = result else { return XCTFail("expected an error for \(mode.rawValue)") }
            XCTAssertEqual(code, "unavailable", mode.rawValue)
            XCTAssertEqual((data as? [String: Any])?["reason"] as? String, "socket_mode", mode.rawValue)
            XCTAssertFalse(lookedUp, "no terminal is looked up on a \(mode.rawValue) socket")
        }
        let result = BrowseeTrustGrant.decide(
            socketMode: .programaOnly, caller: try me(), pane: { pane() }, issue: { _ in .issued(key: key) }
        )
        guard case .ok = result else { return XCTFail("expected a key on a socket for Programa processes, got \(result)") }
    }

    // MARK: The connection

    /// Each connection runs on its own thread, which records the process that connected.
    func testConnectionRecordsItsPeerOnItsOwnThread() throws {
        let recorded = RecordedPeer()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            TerminalController.v2SetCurrentSocketClientFD(-1, peer: TerminalController.PinnedProcess(pid: getpid()))
            recorded.peer = TerminalController.v2SocketPeerAtConnect()
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(recorded.peer, try me())
        XCTAssertNil(TerminalController.v2SocketPeerAtConnect(), "another thread has no peer")
    }

    func testUnknownCallerOrClosedTerminalGetsNoKey() throws {
        var lookedUp = false
        let unknown = decide(caller: nil, pane: { lookedUp = true; return pane() }, issue: { _ in .issued(key: key) })
        XCTAssertEqual(errorCode(unknown), "unavailable")
        XCTAssertFalse(lookedUp)

        let closed = decide(caller: try me(), pane: { nil }, issue: { _ in
            XCTFail("no terminal, no request")
            return .issued(key: key)
        })
        XCTAssertEqual(errorCode(closed), "not_found")
    }

    func testBrowseeRefusalOrSilenceIsReportedWithItsReason() throws {
        for outcome in [BrowseeTrustKeyClient.Outcome.refused(reason: "disabled"), .unavailable(reason: "not_running")] {
            let result = decide(caller: try me(), pane: { pane() }, issue: { _ in outcome })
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

    /// A shell that survived a relaunch is in a pane with a new id. Browsee is told both, so a pane
    /// revoked there stays revoked. A shell this launch started has one id, sent alone.
    func testRequestNamesThePaneTheShellStartedInWhenItDiffers() throws {
        let origin = UUID(uuidString: "7A1D2C3B-4E5F-4061-8273-94A5B6C7D8E9")!
        for (started, expected) in [(origin, "programa-\(origin.uuidString)"), (surface, nil), (nil, nil)] as [(UUID?, String?)] {
            let pane = BrowseeTrustGrant.Pane(surfaceID: surface, originSurfaceID: started, root: nil, label: "web")
            let line = try XCTUnwrap(
                BrowseeTrustKeyClient.request(paneID: pane.id, originPaneID: pane.originID, label: pane.label)
            )
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
            var fields = ["pane_id": "programa-\(surface.uuidString)", "label": "web"]
            fields["origin_pane_id"] = expected
            XCTAssertEqual(request["browsee_issue_trust_key"] as? [String: String], fields)
        }
    }

    // MARK: Agents Programa resumes

    /// A new shell in which Programa typed the agent's resume command is a pane Browsee has never
    /// seen, but the agent in it is the one the user may have revoked. Browsee is told the first
    /// pane id through every relaunch, whether the next one resumes the agent or reattaches it.
    @MainActor
    func testResumedAgentKeepsItsFirstPaneIDAcrossRelaunches() throws {
        try withAutoResume(true) { target in
            let first = Workspace(), second = Workspace(), third = Workspace()
            defer { [first, second, third].forEach { $0.teardownAllPanels() } }
            let origin = try XCTUnwrap(first.focusedPanelId)
            XCTAssertNil(BrowseeTrustOrigins.shared.reported(forPanelId: origin), "a pane the user opened has one id")

            for (from, to) in [(first, second), (second, third)] {
                to.restoreSessionSnapshot(try savedAndLoaded(from, running: target))
                let panelID = try XCTUnwrap(to.focusedPanelId)
                addTeardownBlock { @MainActor in AgentResumeStore.shared.forget(panelId: panelID) }
                XCTAssertNotEqual(panelID, origin)
                XCTAssertEqual(BrowseeTrustOrigins.shared.reported(forPanelId: panelID), origin)
            }

            // The next relaunch finds the shell alive. The shell started in the pane resumed last.
            let panel = try XCTUnwrap(savedAndLoaded(third, running: target).panels.first)
            let reattached = UUID()
            RestoredSessionIdAliases.shared.registerReattach(
                .init(surfaceId: panel.id, workspaceId: nil), panelId: reattached, workspaceId: nil
            )
            BrowseeTrustOrigins.shared.carry(from: panel, toPanelId: reattached, resumed: false)
            XCTAssertEqual(BrowseeTrustOrigins.shared.reported(forPanelId: reattached), origin)
        }
    }

    /// Reattached first, resumed after: the shell's first id is the agent's oldest one.
    @MainActor
    func testAgentResumedAfterItsShellWasReattachedKeepsTheShellsFirstPaneID() throws {
        try withAutoResume(true) { target in
            let source = Workspace(), restored = Workspace()
            defer { [source, restored].forEach { $0.teardownAllPanels() } }
            let shell = RestoredSessionIdAliases.ShellIds(surfaceId: UUID(), workspaceId: nil)
            var snapshot = try savedAndLoaded(source, running: target)
            snapshot.panels[0].reattachedShellIds = shell

            restored.restoreSessionSnapshot(snapshot)
            let panelID = try XCTUnwrap(restored.focusedPanelId)
            addTeardownBlock { @MainActor in AgentResumeStore.shared.forget(panelId: panelID) }
            XCTAssertEqual(BrowseeTrustOrigins.shared.reported(forPanelId: panelID), shell.surfaceId)
            XCTAssertEqual(RestoredSessionIdAliases.shared.resolve(shell.surfaceId), shell.surfaceId, "the new shell has its own id")
        }
    }

    /// A new shell without the agent is a new pane, whatever ran in the old one.
    @MainActor
    func testPaneRestoredWithoutItsAgentHasNoOrigin() throws {
        try withAutoResume(false) { target in
            let source = Workspace(), restored = Workspace()
            defer { [source, restored].forEach { $0.teardownAllPanels() } }
            var snapshot = try savedAndLoaded(source, running: target)
            snapshot.panels[0].trustOriginSurfaceId = UUID()

            restored.restoreSessionSnapshot(snapshot)
            let panelID = try XCTUnwrap(restored.focusedPanelId)
            addTeardownBlock { @MainActor in AgentResumeStore.shared.forget(panelId: panelID) }
            XCTAssertNil(BrowseeTrustOrigins.shared.reported(forPanelId: panelID))
        }
    }

    /// Resume on a pane whose shell died opens a new pane for the same agent. The user asked to
    /// resume it, not to trust it, so Browsee is still told the agent's first pane.
    @MainActor
    func testAgentResumedFromADeadPaneKeepsItsFirstPaneID() throws {
        try withAutoResume(false) { target in
            let manager = TabManager()
            let workspace = try XCTUnwrap(manager.selectedWorkspace)
            defer { workspace.teardownAllPanels() }
            let origin = try XCTUnwrap(workspace.focusedPanelId)

            var dead = origin
            for _ in 0..<2 {
                AgentResumeStore.shared.restore(target, panelId: dead)
                workspace.interruptedAgentPanels[dead] = .paneDead
                workspace.handleInterruptedAgentAction(.resume, panelId: dead)

                let resumed = try XCTUnwrap(workspace.focusedPanelId)
                addTeardownBlock { @MainActor in AgentResumeStore.shared.forget(panelId: resumed) }
                XCTAssertNotEqual(resumed, dead)
                XCTAssertEqual(BrowseeTrustOrigins.shared.reported(forPanelId: resumed), origin)
                dead = resumed
            }
        }
    }

    /// The workspace's session snapshot with an agent running in its terminal, as the next launch
    /// reads it from disk.
    @MainActor
    private func savedAndLoaded(_ workspace: Workspace, running target: AgentResumeTarget) throws -> SessionWorkspaceSnapshot {
        var snapshot = workspace.sessionSnapshot(includeScrollback: false)
        XCTAssertEqual(snapshot.panels.count, 1)
        snapshot.panels[0].agentWasRunning = true
        snapshot.panels[0].agentResume = target
        return try JSONDecoder().decode(SessionWorkspaceSnapshot.self, from: JSONEncoder().encode(snapshot))
    }

    /// Runs `body` with auto-resume on or off and an agent session that can be resumed.
    @MainActor
    private func withAutoResume(_ enabled: Bool, _ body: (AgentResumeTarget) throws -> Void) throws {
        let transcript = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString).jsonl")
        try Data("{}\n".utf8).write(to: transcript)
        let wasEnabled = AgentAutoResumeSettings.isEnabled()
        AgentAutoResumeSettings.setEnabled(enabled)
        defer {
            AgentAutoResumeSettings.setEnabled(wasEnabled)
            try? FileManager.default.removeItem(at: transcript)
        }
        try body(AgentResumeTarget(
            provider: "claude-code", sessionId: UUID().uuidString.lowercased(), cwd: nil, transcriptPath: transcript.path
        ))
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
    private var value: TerminalController.PinnedProcess?

    var peer: TerminalController.PinnedProcess? {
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
