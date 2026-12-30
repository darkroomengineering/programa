import XCTest
import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import ObjectiveC.runtime
import Bonsplit
import UserNotifications

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

let lastSurfaceCloseShortcutDefaultsKey = "closeWorkspaceOnLastSurfaceShortcut"

// GitHub Actions always sets CI=true, and shared macos-26 runners can be under enough
// scheduler/subprocess contention (see GitMetadataProber's git/gh probing) that fixed
// local-machine timeouts flake even when generously sized. Scale wait budgets up under
// CI only, so local runs stay fast.
let ciScale: Double = ProcessInfo.processInfo.environment["CI"] != nil ? 4.0 : 1.0

func drainMainQueue() {
    // A fixed 1s wait isn't reliable headroom for this main-queue turn under a full
    // serial suite run, where the queue can carry a real backlog from hundreds of prior
    // tests' pending async work.
    let expectation = XCTestExpectation(description: "drain main queue")
    DispatchQueue.main.async {
        expectation.fulfill()
    }
    XCTWaiter().wait(for: [expectation], timeout: 5.0)
}

@discardableResult
private func waitForCondition(
    timeout: TimeInterval = 3.0,
    pollInterval: TimeInterval = 0.05,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @escaping () -> Bool
) -> Bool {
    if condition() {
        return true
    }

    // Scale the caller's timeout (default or explicit) under CI — see `ciScale`.
    let scaledTimeout = timeout * ciScale
    let expectation = XCTestExpectation(description: "wait for condition")
    let deadline = Date().addingTimeInterval(scaledTimeout)

    func poll() {
        if condition() {
            expectation.fulfill()
            return
        }
        guard Date() < deadline else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            poll()
        }
    }

    DispatchQueue.main.async {
        poll()
    }

    let result = XCTWaiter().wait(for: [expectation], timeout: scaledTimeout + pollInterval + 0.1)
    if result != .completed {
        XCTFail("Timed out waiting for condition", file: file, line: line)
        return false
    }
    return true
}

private struct ProcessRunResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

private func splitNodes(in node: ExternalTreeNode) -> [ExternalSplitNode] {
    switch node {
    case .pane:
        return []
    case .split(let split):
        return [split] + splitNodes(in: split.first) + splitNodes(in: split.second)
    }
}

private func runProcess(
    executablePath: String,
    arguments: [String],
    environment: [String: String]? = nil,
    currentDirectoryURL: URL? = nil
) throws -> ProcessRunResult {
    let process = Process()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    process.environment = environment
    process.currentDirectoryURL = currentDirectoryURL
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    try process.run()
    process.waitUntilExit()
    return ProcessRunResult(
        status: process.terminationStatus,
        stdout: String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
        stderr: String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    )
}

private func runGit(
    _ arguments: [String],
    in directoryURL: URL,
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> String {
    let result = try runProcess(
        executablePath: "/usr/bin/env",
        arguments: ["git"] + arguments,
        currentDirectoryURL: directoryURL
    )
    XCTAssertEqual(
        result.status,
        0,
        "git \(arguments.joined(separator: " ")) failed: \(result.stderr)",
        file: file,
        line: line
    )
    return result.stdout
}

@MainActor
final class TabManagerChildExitCloseTests: XCTestCase {
    func testRestoredRunningAgentIsKeptOnChildExitBeforeAnyHook() throws {
        let transcriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-restored-agent-\(UUID().uuidString).jsonl")
        try Data("{}\n".utf8).write(to: transcriptURL)
        defer { try? FileManager.default.removeItem(at: transcriptURL) }

        let manager = TabManager()
        let workspace = manager.addWorkspace()
        var snapshot = workspace.sessionSnapshot(includeScrollback: false)
        let target = AgentResumeTarget(
            provider: "claude-code", sessionId: "restored-session", cwd: nil,
            transcriptPath: transcriptURL.path
        )
        let snapshotIndex = try XCTUnwrap(snapshot.panels.indices.first)
        snapshot.panels[snapshotIndex].agentWasRunning = true
        snapshot.panels[snapshotIndex].agentResume = target

        // With auto-resume on, the restore types the resume command and sets presence itself.
        let autoResumeWasEnabled = AgentAutoResumeSettings.isEnabled()
        AgentAutoResumeSettings.setEnabled(false)
        defer { AgentAutoResumeSettings.setEnabled(autoResumeWasEnabled) }

        workspace.restoreSessionSnapshot(snapshot)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        defer { AgentResumeStore.shared.forget(panelId: panelId) }
        XCTAssertEqual(AgentResumeStore.shared.target(panelId: panelId), target)
        // A fresh shell that was not handed a resume command has no live agent.
        XCTAssertNil(workspace.panelAgentPresence[panelId])

        // What the reattach path does for a shell whose agent is still alive.
        let restoredPanel = try XCTUnwrap(snapshot.panels.first)
        workspace.restoreRunningAgentPresence(restoredPanel, toPanelId: panelId)
        XCTAssertEqual(workspace.panelAgentPresence[panelId]?.state, .idle)
        XCTAssertNil(workspace.panelAgentPresence[panelId]?.sessionKey?.pid)

        manager.closePanelAfterChildExited(tabId: workspace.id, surfaceId: panelId)

        XCTAssertEqual(workspace.interruptedAgentPanels[panelId], .paneDead)
        XCTAssertNotNil(workspace.panels[panelId])
        XCTAssertTrue(manager.tabs.contains { $0.id == workspace.id })
    }

    func testChildExitOnLastPanelClosesSelectedWorkspaceAndKeepsIndexStable() {
        let manager = TabManager()
        let first = manager.tabs[0]
        let second = manager.addWorkspace()
        let third = manager.addWorkspace()

        manager.selectWorkspace(second)
        XCTAssertEqual(manager.selectedTabId, second.id)

        guard let secondPanelId = second.focusedPanelId else {
            XCTFail("Expected focused panel in selected workspace")
            return
        }

        manager.closePanelAfterChildExited(tabId: second.id, surfaceId: secondPanelId)

        XCTAssertEqual(manager.tabs.map(\.id), [first.id, third.id])
        XCTAssertEqual(
            manager.selectedTabId,
            third.id,
            "Expected selection to stay at the same index after deleting the selected workspace"
        )
    }

    func testChildExitOnLastPanelInLastWorkspaceSelectsPreviousWorkspace() {
        let manager = TabManager()
        let first = manager.tabs[0]
        let second = manager.addWorkspace()

        manager.selectWorkspace(second)
        XCTAssertEqual(manager.selectedTabId, second.id)

        guard let secondPanelId = second.focusedPanelId else {
            XCTFail("Expected focused panel in selected workspace")
            return
        }

        manager.closePanelAfterChildExited(tabId: second.id, surfaceId: secondPanelId)

        XCTAssertEqual(manager.tabs.map(\.id), [first.id])
        XCTAssertEqual(
            manager.selectedTabId,
            first.id,
            "Expected previous workspace to be selected after closing the last-index workspace"
        )
    }

    func testChildExitOnNonLastPanelClosesOnlyPanel() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let initialPanelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        guard let splitPanel = workspace.newTerminalSplit(from: initialPanelId, orientation: .horizontal) else {
            XCTFail("Expected split terminal panel to be created")
            return
        }

        let panelCountBefore = workspace.panels.count
        manager.closePanelAfterChildExited(tabId: workspace.id, surfaceId: splitPanel.id)

        XCTAssertEqual(manager.tabs.count, 1)
        XCTAssertEqual(manager.tabs.first?.id, workspace.id)
        XCTAssertEqual(workspace.panels.count, panelCountBefore - 1)
        XCTAssertNotNil(workspace.panels[initialPanelId], "Expected sibling panel to remain")
    }
}

@MainActor
final class InterruptedAgentBannerShellStateTests: XCTestCase {
    func testInterruptedBannerFollowsForegroundAgentWithoutHooks() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panel = try XCTUnwrap(workspace.focusedTerminalPanel)
        let engine = AgentScreenDetectionEngine(resolveWorkspace: { _, _ in workspace })
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 500),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        let content = WorkspaceContentView(
            workspace: workspace, isWorkspaceVisible: true, isWorkspaceInputActive: true,
            isFullScreen: false, workspacePortalPriority: 2, onThemeRefreshRequest: nil
        )
        window.contentView = NSHostingView(rootView: content.environmentObject(TerminalNotificationStore.shared))
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        func banner() -> AgentInterruptedBanner? {
            panel.hostedView.subviews.compactMap { ($0 as? NSHostingView<AgentInterruptedBanner>)?.rootView }.first
        }

        workspace.interruptedAgentPanels[panel.id] = .shellAlive
        waitForCondition { banner()?.state == .shellAlive }

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panel.id, commands: ["agy"])
        XCTAssertEqual(workspace.panelAgentPresence[panel.id]?.source, .inferred)
        waitForCondition { banner() == nil }

        engine.noteForegroundCommands(workspaceId: workspace.id, panelId: panel.id, commands: ["zsh"])
        XCTAssertNil(workspace.panelAgentPresence[panel.id])
        waitForCondition { banner()?.state == .shellAlive }
        try XCTUnwrap(banner()).onAction(.dismiss)
        waitForCondition { banner() == nil }
        XCTAssertNil(workspace.interruptedAgentPanels[panel.id])
    }

    func testScreenPresencePreventsALateDismissFromConsumingAnInterruption() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        workspace.interruptedAgentPanels[panelId] = .shellAlive

        workspace.updatePanelAgentState(panelId: panelId, state: .working, source: .inferred, inferredAgent: "antigravity")
        workspace.handleInterruptedAgentAction(.dismiss, panelId: panelId)
        XCTAssertEqual(workspace.interruptedAgentPanels[panelId], .shellAlive)

        workspace.clearPanelAgentState(panelId: panelId, source: .inferred)
        workspace.handleInterruptedAgentAction(.dismiss, panelId: panelId)
        XCTAssertNil(workspace.interruptedAgentPanels[panelId])
    }

    func testShellAliveBannerClearsWhenTheShellRunsACommand() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        // The killed agent was the shell's running command when the banner went up.
        workspace.updatePanelShellActivityState(panelId: panelId, state: .commandRunning)
        workspace.interruptedAgentPanels[panelId] = .shellAlive

        workspace.updatePanelShellActivityState(panelId: panelId, state: .promptIdle)
        XCTAssertEqual(
            workspace.interruptedAgentPanels[panelId], .shellAlive,
            "The shell returning to its prompt after the agent died must keep the banner"
        )

        workspace.updatePanelShellActivityState(panelId: panelId, state: .commandRunning)
        XCTAssertNil(
            workspace.interruptedAgentPanels[panelId],
            "Running a command at the prompt must clear the banner, whose Resume needs the prompt"
        )
    }

    func testPaneDeadBannerSurvivesShellStateReports() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        workspace.updatePanelShellActivityState(panelId: panelId, state: .promptIdle)
        workspace.interruptedAgentPanels[panelId] = .paneDead

        workspace.updatePanelShellActivityState(panelId: panelId, state: .commandRunning)
        XCTAssertEqual(workspace.interruptedAgentPanels[panelId], .paneDead)
    }
}

@MainActor
final class TabManagerWorkspaceOwnershipTests: XCTestCase {
    func testCloseWorkspaceIgnoresWorkspaceNotOwnedByManager() {
        let manager = TabManager()
        _ = manager.addWorkspace()
        let initialTabIds = manager.tabs.map(\.id)
        let initialSelectedTabId = manager.selectedTabId

        let externalWorkspace = Workspace(title: "External workspace")
        let externalPanelCountBefore = externalWorkspace.panels.count
        let externalPanelTitlesBefore = externalWorkspace.panelTitles

        manager.closeWorkspace(externalWorkspace)

        XCTAssertEqual(manager.tabs.map(\.id), initialTabIds)
        XCTAssertEqual(manager.selectedTabId, initialSelectedTabId)
        XCTAssertEqual(externalWorkspace.panels.count, externalPanelCountBefore)
        XCTAssertEqual(externalWorkspace.panelTitles, externalPanelTitlesBefore)
    }
}

@MainActor
final class TabManagerPullRequestProbeTests: XCTestCase {
    // GitMetadataProber shells out to the ambient `gh` CLI to resolve pull-request
    // metadata for any TabManager-created workspace whose directory resolves to a real
    // git repo on a non-main/master branch (see
    // GitMetadataProber.workspacePullRequestSnapshot). On CI that directory can be this
    // very checkout (a real repo, checked out to a non-main PR branch), so a
    // `TabManager()`'s default workspace can trigger a real, unauthenticated `gh pr
    // list`/`gh pr checks` call that blocks for up to its 5s timeout per repo remote —
    // on the same per-instance serial probe queue these tests are themselves waiting
    // on. Stub `gh` on PATH for the duration of each test so these fixtures never
    // depend on a real `gh` binary or network access, mirroring the PATH-stub pattern
    // already used for shell-integration tests (e.g. GhosttyConfigTests' fake
    // `tmux`/`programa` binaries).
    private var originalPATHForGHStub: String?
    private var ghStubBinDirectory: URL?

    override func setUp() {
        super.setUp()
        let fileManager = FileManager.default
        let currentPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        originalPATHForGHStub = currentPath

        let binDir = fileManager.temporaryDirectory.appendingPathComponent(
            "programa-gh-stub-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(at: binDir, withIntermediateDirectories: true)
            let ghStub = binDir.appendingPathComponent("gh", isDirectory: false)
            // Deterministic, network-free stand-in for the two `gh` invocations
            // GitMetadataProber makes (`pr list`, `pr checks`). Both fast-exit with an
            // empty JSON array, which the prober decodes as "no pull request found" —
            // exactly right for these branch/metadata-focused tests, none of which
            // assert on actual PR data.
            let script = """
            #!/bin/sh
            case "$1 $2" in
              "pr list")
                echo '[]'
                exit 0
                ;;
              "pr checks")
                echo '[]'
                exit 0
                ;;
              *)
                exit 1
                ;;
            esac
            """
            try script.write(to: ghStub, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ghStub.path)
            ghStubBinDirectory = binDir
            setenv("PATH", "\(binDir.path):\(currentPath)", 1)
        } catch {
            XCTFail("Failed to install gh stub: \(error)")
        }
    }

    override func tearDown() {
        if let originalPATHForGHStub {
            setenv("PATH", originalPATHForGHStub, 1)
        }
        if let ghStubBinDirectory {
            try? FileManager.default.removeItem(at: ghStubBinDirectory)
        }
        originalPATHForGHStub = nil
        ghStubBinDirectory = nil
        super.tearDown()
    }

    func testGitHubRepositorySlugsPrioritizeUpstreamThenOriginAndDeduplicate() {
        let output = """
        origin https://github.com/austinwang/cmux.git (fetch)
        origin https://github.com/austinwang/cmux.git (push)
        upstream git@github.com:manaflow-ai/cmux.git (fetch)
        upstream git@github.com:manaflow-ai/cmux.git (push)
        backup ssh://git@github.com/manaflow-ai/cmux.git (fetch)
        mirror https://gitlab.com/manaflow-ai/cmux.git (fetch)
        """

        XCTAssertEqual(
            GitMetadataProber.githubRepositorySlugs(fromGitRemoteVOutput: output),
            ["manaflow-ai/cmux", "austinwang/cmux"]
        )
    }

    func testPreferredPullRequestPrefersOpenOverMergedAndClosed() {
        let candidates = [
            GitMetadataProber.GitHubPullRequestProbeItem(
                number: 1889,
                state: "MERGED",
                url: "https://github.com/manaflow-ai/cmux/pull/1889",
                updatedAt: "2026-03-20T18:00:00Z"
            ),
            GitMetadataProber.GitHubPullRequestProbeItem(
                number: 1891,
                state: "OPEN",
                url: "https://github.com/manaflow-ai/cmux/pull/1891",
                updatedAt: "2026-03-19T18:00:00Z"
            ),
            GitMetadataProber.GitHubPullRequestProbeItem(
                number: 1800,
                state: "CLOSED",
                url: "https://github.com/manaflow-ai/cmux/pull/1800",
                updatedAt: "2026-03-21T18:00:00Z"
            ),
        ]

        XCTAssertEqual(
            GitMetadataProber.preferredPullRequest(from: candidates),
            candidates[1]
        )
    }

    func testPreferredPullRequestPrefersMostRecentlyUpdatedWithinSameStatus() {
        let olderOpen = GitMetadataProber.GitHubPullRequestProbeItem(
            number: 1880,
            state: "OPEN",
            url: "https://github.com/manaflow-ai/cmux/pull/1880",
            updatedAt: "2026-03-18T18:00:00Z"
        )
        let newerOpen = GitMetadataProber.GitHubPullRequestProbeItem(
            number: 1890,
            state: "OPEN",
            url: "https://github.com/manaflow-ai/cmux/pull/1890",
            updatedAt: "2026-03-20T18:00:00Z"
        )

        XCTAssertEqual(
            GitMetadataProber.preferredPullRequest(from: [olderOpen, newerOpen]),
            newerOpen
        )
    }

    func testPreferredPullRequestIgnoresMalformedCandidates() {
        let valid = GitMetadataProber.GitHubPullRequestProbeItem(
            number: 1888,
            state: "OPEN",
            url: "https://github.com/manaflow-ai/cmux/pull/1888",
            updatedAt: "2026-03-20T18:00:00Z"
        )

        XCTAssertEqual(
            GitMetadataProber.preferredPullRequest(from: [
                GitMetadataProber.GitHubPullRequestProbeItem(
                    number: 9999,
                    state: "WHATEVER",
                    url: "https://github.com/manaflow-ai/cmux/pull/9999",
                    updatedAt: "2026-03-21T18:00:00Z"
                ),
                GitMetadataProber.GitHubPullRequestProbeItem(
                    number: 10000,
                    state: "OPEN",
                    url: "not a url",
                    updatedAt: "2026-03-21T18:00:00Z"
                ),
                valid,
            ]),
            valid
        )
    }

    func testShouldSkipWorkspacePullRequestLookupOnlyForExactMainAndMaster() {
        XCTAssertTrue(GitMetadataProber.shouldSkipWorkspacePullRequestLookup(branch: "main"))
        XCTAssertTrue(GitMetadataProber.shouldSkipWorkspacePullRequestLookup(branch: "master"))
        XCTAssertTrue(GitMetadataProber.shouldSkipWorkspacePullRequestLookup(branch: " master \n"))

        XCTAssertFalse(GitMetadataProber.shouldSkipWorkspacePullRequestLookup(branch: "Main"))
        XCTAssertFalse(GitMetadataProber.shouldSkipWorkspacePullRequestLookup(branch: "mainline"))
        XCTAssertFalse(GitMetadataProber.shouldSkipWorkspacePullRequestLookup(branch: "feature/main"))
        XCTAssertFalse(GitMetadataProber.shouldSkipWorkspacePullRequestLookup(branch: "release/master-fix"))
    }

    // Covers the WIN-2 perf tier decision in TabManager+GitMetadataPolling.swift:
    // refreshTrackedWorkspaceGitMetadata() skips non-selected (hidden) workspaces
    // that were refreshed recently, but must never skip the selected workspace and
    // must never let a hidden workspace go stale beyond hiddenRefreshInterval.
    func testShouldSkipHiddenWorkspaceGitMetadataSweepSelectedWorkspaceNeverSkipped() {
        let now = Date()
        XCTAssertFalse(
            TabManager.shouldSkipHiddenWorkspaceGitMetadataSweep(
                isSelected: true,
                lastRefreshedAt: now,
                now: now,
                hiddenRefreshInterval: 300
            ),
            "Selected workspace must always be swept regardless of recency"
        )
        XCTAssertFalse(
            TabManager.shouldSkipHiddenWorkspaceGitMetadataSweep(
                isSelected: true,
                lastRefreshedAt: nil,
                now: now,
                hiddenRefreshInterval: 300
            )
        )
    }

    func testShouldSkipHiddenWorkspaceGitMetadataSweepHiddenAndFreshIsSkipped() {
        let now = Date()
        let lastRefreshedAt = now.addingTimeInterval(-60) // 1 minute ago, within the 5-minute tier
        XCTAssertTrue(
            TabManager.shouldSkipHiddenWorkspaceGitMetadataSweep(
                isSelected: false,
                lastRefreshedAt: lastRefreshedAt,
                now: now,
                hiddenRefreshInterval: 300
            ),
            "Hidden workspace refreshed recently should be skipped this tick"
        )
    }

    func testShouldSkipHiddenWorkspaceGitMetadataSweepHiddenAndStaleIsNotSkipped() {
        let now = Date()
        let lastRefreshedAt = now.addingTimeInterval(-301) // just past the 5-minute tier
        XCTAssertFalse(
            TabManager.shouldSkipHiddenWorkspaceGitMetadataSweep(
                isSelected: false,
                lastRefreshedAt: lastRefreshedAt,
                now: now,
                hiddenRefreshInterval: 300
            ),
            "Hidden workspace stale beyond the tier interval must not go stale forever"
        )
    }

    func testShouldSkipHiddenWorkspaceGitMetadataSweepHiddenAndNeverRefreshedIsNotSkipped() {
        XCTAssertFalse(
            TabManager.shouldSkipHiddenWorkspaceGitMetadataSweep(
                isSelected: false,
                lastRefreshedAt: nil,
                now: Date(),
                hiddenRefreshInterval: 300
            ),
            "A hidden workspace with no recorded refresh yet must not be starved"
        )
    }

    func testPausePeriodicTimersForInactiveAppUpdatesScheduleStateSoResumeRearmsWithoutOcclusion() {
        let manager = TabManager()
        defer {
            manager.setGitMetadataTimerScheduleObserverForTesting(nil)
            manager.teardownForWindowClose(notifyOwner: false)
        }

        manager.startWorkspaceGitMetadataPollTimer()
        manager.startSelectedWorkspaceGitMetadataPollTimer()

        var scheduledEvents: [(String, Bool)] = []
        manager.setGitMetadataTimerScheduleObserverForTesting { kind, isEligible in
            scheduledEvents.append((kind, isEligible))
        }

        XCTAssertTrue(
            manager.applyPeriodicTimerScheduleState(
                isAsleep: false,
                isActiveAndUnhidden: true,
                canPollGit: true
            ),
            "Initial active visible state should arm periodic timers"
        )
        XCTAssertEqual(manager.lastGitPollingScheduleCanPollForTesting, true)
        XCTAssertEqual(scheduledEvents.map(\.0), ["workspace", "selected"])
        XCTAssertEqual(scheduledEvents.map(\.1), [true, true])

        scheduledEvents.removeAll()

        // Simulates clicking a window on a second monitor: resign active without occlusion change.
        manager.pausePeriodicTimersForInactiveApp()
        XCTAssertEqual(
            manager.lastGitPollingScheduleCanPollForTesting,
            false,
            "Pausing for inactive app must record canPollGit=false so becomeActive does not early-return"
        )
        XCTAssertEqual(scheduledEvents.map(\.0), ["workspace", "selected"])
        XCTAssertEqual(scheduledEvents.map(\.1), [false, false])

        scheduledEvents.removeAll()

        // Clicking back on Programa without any occlusion change must transition and re-arm both git timers.
        XCTAssertTrue(
            manager.applyPeriodicTimerScheduleState(
                isAsleep: false,
                isActiveAndUnhidden: true,
                canPollGit: true
            ),
            "Returning to active state without occlusion must re-arm periodic git polling"
        )
        XCTAssertEqual(manager.lastGitPollingScheduleCanPollForTesting, true)
        XCTAssertEqual(scheduledEvents.map(\.0), ["workspace", "selected"])
        XCTAssertEqual(scheduledEvents.map(\.1), [true, true])

        scheduledEvents.removeAll()

        // Redundant sync with unchanged state remains a no-op and does not reschedule timers.
        XCTAssertFalse(
            manager.applyPeriodicTimerScheduleState(
                isAsleep: false,
                isActiveAndUnhidden: true,
                canPollGit: true
            )
        )
        XCTAssertTrue(scheduledEvents.isEmpty)
    }

    func testTrackedWorkspaceGitMetadataPollCandidatesIncludeMainAndMasterPanels() throws {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let mainPanelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        guard let masterPanel = workspace.newTerminalSplit(from: mainPanelId, orientation: .horizontal),
              let featurePanel = workspace.newTerminalSplit(from: mainPanelId, orientation: .vertical),
              let mainlinePanel = workspace.newTerminalSplit(from: mainPanelId, orientation: .horizontal) else {
            XCTFail("Expected split panels to be created")
            return
        }

        let staleURL = try XCTUnwrap(URL(string: "https://github.com/manaflow-ai/cmux/pull/371"))
        workspace.updatePanelGitBranch(panelId: mainPanelId, branch: "main", isDirty: false)
        workspace.updatePanelPullRequest(
            panelId: mainPanelId,
            number: 371,
            label: "PR",
            url: staleURL,
            status: .open,
            branch: "main"
        )
        workspace.updatePanelGitBranch(panelId: masterPanel.id, branch: "master", isDirty: false)
        workspace.updatePanelGitBranch(panelId: featurePanel.id, branch: "feature/sidebar-pr", isDirty: false)
        workspace.updatePanelGitBranch(panelId: mainlinePanel.id, branch: "mainline", isDirty: false)

        XCTAssertEqual(
            manager.trackedWorkspaceGitMetadataPollCandidatePanelIdsForTesting(workspaceId: workspace.id),
            Set([mainPanelId, masterPanel.id, featurePanel.id, mainlinePanel.id])
        )
    }

    func testTrackedWorkspaceGitMetadataPollCandidatesIncludeFocusedFallbackOnMain() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        workspace.gitBranch = SidebarGitBranchState(branch: "main", isDirty: false)
        XCTAssertEqual(
            manager.trackedWorkspaceGitMetadataPollCandidatePanelIdsForTesting(workspaceId: workspace.id),
            Set([panelId])
        )

        workspace.gitBranch = SidebarGitBranchState(branch: "feature/sidebar-pr", isDirty: false)
        XCTAssertEqual(
            manager.trackedWorkspaceGitMetadataPollCandidatePanelIdsForTesting(workspaceId: workspace.id),
            Set([panelId])
        )
    }

    func testTrackedWorkspaceGitMetadataPollCandidatesExcludeDirectoriesWithoutResolvedGitMetadata() throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory.appendingPathComponent(
            "programa-git-nonrepo-candidate-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directoryURL) }

        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        manager.updateSurfaceDirectory(tabId: workspace.id, surfaceId: panelId, directory: directoryURL.path)

        XCTAssertTrue(
            waitForCondition {
                manager.activeWorkspaceGitProbePanelIdsForTesting(workspaceId: workspace.id).isEmpty &&
                    manager.trackedWorkspaceGitMetadataPollCandidatePanelIdsForTesting(workspaceId: workspace.id)
                    .isEmpty &&
                    workspace.panelGitBranches[panelId] == nil
            }
        )
    }

    func testInheritedBackgroundWorkspaceFetchesGitBranchWithoutSelection() throws {
        let fileManager = FileManager.default
        let repoURL = fileManager.temporaryDirectory.appendingPathComponent(
            "programa-git-inherited-background-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: repoURL) }

        try runGit(["init", "-b", "main"], in: repoURL)
        try runGit(["config", "user.name", "programa tests"], in: repoURL)
        try runGit(["config", "user.email", "programa@example.invalid"], in: repoURL)
        try "seed\n".write(
            to: repoURL.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try runGit(["add", "README.md"], in: repoURL)
        try runGit(["commit", "-m", "Initial commit"], in: repoURL)

        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace else {
            XCTFail("Expected selected workspace")
            return
        }
        workspace.currentDirectory = repoURL.path

        let backgroundWorkspace = manager.addWorkspace(select: false)
        guard let backgroundPanelId = backgroundWorkspace.focusedPanelId else {
            XCTFail("Expected background workspace with focused panel")
            return
        }

        XCTAssertNotEqual(manager.selectedTabId, backgroundWorkspace.id)
        // Real git subprocess + GitMetadataProber round trip, not a fixed dispatch
        // delay — needs headroom under a full serial suite run's CPU contention.
        let branchArrived = waitForCondition(timeout: 12.0) {
            backgroundWorkspace.panelGitBranches[backgroundPanelId]?.branch == "main"
        }
        if !branchArrived {
            // CI diagnostic: distinguish subprocess/env failure from async-apply failure.
            let gitPath = GitMetadataProber.resolvedCommandPathForTesting(
                executable: "git",
                environment: ProcessInfo.processInfo.environment,
                fallbackDirectories: ["/usr/bin", "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
            ) ?? "UNRESOLVED"
            let inlineSnapshot = GitMetadataProber.initialWorkspaceGitMetadataSnapshot(for: repoURL.path)
            let probePanels = manager.activeWorkspaceGitProbePanelIdsForTesting(workspaceId: backgroundWorkspace.id)
            // Mirror the prober's exact invocation and surface status + stderr.
            let mirror = Process()
            mirror.executableURL = URL(fileURLWithPath: gitPath)
            mirror.arguments = ["branch", "--show-current"]
            mirror.currentDirectoryURL = repoURL
            let mirrorOut = Pipe(); let mirrorErr = Pipe()
            mirror.standardOutput = mirrorOut; mirror.standardError = mirrorErr
            var mirrorSummary = "spawn-failed"
            do {
                try mirror.run(); mirror.waitUntilExit()
                let out = String(data: mirrorOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let err = String(data: mirrorErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                mirrorSummary = "status=\(mirror.terminationStatus) stdout=\(out.trimmingCharacters(in: .whitespacesAndNewlines)) stderr=\(err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))"
            } catch {
                mirrorSummary = "spawn error: \(error)"
            }
            XCTFail(
                "branch never arrived. gitPath=\(gitPath) " +
                "inlineSnapshot(branch=\(inlineSnapshot.branch ?? "nil"), dirty=\(inlineSnapshot.isDirty)) " +
                "modelBranch=\(backgroundWorkspace.panelGitBranches[backgroundPanelId]?.branch ?? "nil") " +
                "activeProbes=\(probePanels.count) " +
                "mirror[\(mirrorSummary)] " +
                "bgWorkspaceDir=\(backgroundWorkspace.currentDirectory ?? "nil") repo=\(repoURL.path)"
            )
        }
        XCTAssertEqual(backgroundWorkspace.sidebarGitBranchesInDisplayOrder().map(\.branch), ["main"])
    }

    func testPeriodicWorkspaceGitMetadataRefreshUpdatesMainWorkspaceAfterCheckoutToFeatureBranch() throws {
        let fileManager = FileManager.default
        let repoURL = fileManager.temporaryDirectory.appendingPathComponent("programa-git-main-refresh-\(UUID().uuidString)")
        try fileManager.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: repoURL) }

        try runGit(["init", "-b", "main"], in: repoURL)
        try runGit(["config", "user.name", "programa tests"], in: repoURL)
        try runGit(["config", "user.email", "programa@example.invalid"], in: repoURL)
        try "seed\n".write(
            to: repoURL.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try runGit(["add", "README.md"], in: repoURL)
        try runGit(["commit", "-m", "Initial commit"], in: repoURL)

        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        manager.updateSurfaceDirectory(tabId: workspace.id, surfaceId: panelId, directory: repoURL.path)
        manager.updateSurfaceGitBranch(tabId: workspace.id, surfaceId: panelId, branch: "main", isDirty: false)

        XCTAssertEqual(
            manager.trackedWorkspaceGitMetadataPollCandidatePanelIdsForTesting(workspaceId: workspace.id),
            Set([panelId])
        )

        try runGit(["checkout", "-b", "feature/sidebar-live-refresh"], in: repoURL)

        manager.refreshTrackedWorkspaceGitMetadataForTesting()

        XCTAssertTrue(
            // See timeout comment on testInheritedBackgroundWorkspaceFetchesGitBranchWithoutSelection
            // above: real git subprocess + probe round trip needs headroom under CI load.
            waitForCondition(timeout: 12.0) {
                workspace.panelGitBranches[panelId]?.branch == "feature/sidebar-live-refresh"
            }
        )
        XCTAssertEqual(workspace.gitBranch?.branch, "feature/sidebar-live-refresh")
    }

    func testPeriodicWorkspaceGitMetadataRefreshRestoresClearedBranchForStaleTerminal() throws {
        let fileManager = FileManager.default
        let repoURL = fileManager.temporaryDirectory.appendingPathComponent(
            "programa-git-stale-branch-refresh-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: repoURL) }

        try runGit(["init", "-b", "main"], in: repoURL)
        try runGit(["config", "user.name", "programa tests"], in: repoURL)
        try runGit(["config", "user.email", "programa@example.invalid"], in: repoURL)
        try "seed\n".write(
            to: repoURL.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try runGit(["add", "README.md"], in: repoURL)
        try runGit(["commit", "-m", "Initial commit"], in: repoURL)

        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        manager.updateSurfaceDirectory(tabId: workspace.id, surfaceId: panelId, directory: repoURL.path)
        manager.updateSurfaceGitBranch(tabId: workspace.id, surfaceId: panelId, branch: "main", isDirty: false)
        manager.clearSurfaceGitBranch(tabId: workspace.id, surfaceId: panelId)

        XCTAssertNil(workspace.panelGitBranches[panelId])

        manager.refreshTrackedWorkspaceGitMetadataForTesting()

        XCTAssertTrue(
            // See timeout comment on testInheritedBackgroundWorkspaceFetchesGitBranchWithoutSelection
            // above: real git subprocess + probe round trip needs headroom under CI load.
            waitForCondition(timeout: 12.0) {
                workspace.panelGitBranches[panelId]?.branch == "main"
            }
        )
        XCTAssertEqual(workspace.sidebarGitBranchesInDisplayOrder().map(\.branch), ["main"])
    }

    func testResolvedCommandPathFallsBackOutsideAppPATH() throws {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent(
            "programa-command-path-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempDir) }

        let executableName = "programa-gh-test-\(UUID().uuidString)"
        let executableURL = tempDir.appendingPathComponent(executableName)
        try """
        #!/bin/sh
        exit 0
        """.write(to: executableURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        XCTAssertEqual(
            GitMetadataProber.resolvedCommandPathForTesting(
                executable: executableName,
                environment: ["PATH": "/usr/bin:/bin"],
                fallbackDirectories: [tempDir.path]
            ),
            executableURL.path
        )
    }

    func testPeriodicWorkspaceGitMetadataRefreshClearsStalePullRequestAfterBranchReset() throws {
        let fileManager = FileManager.default
        let repoURL = fileManager.temporaryDirectory.appendingPathComponent("programa-git-refresh-\(UUID().uuidString)")
        try fileManager.createDirectory(at: repoURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: repoURL) }

        try runGit(["init", "-b", "main"], in: repoURL)
        try runGit(["config", "user.name", "programa tests"], in: repoURL)
        try runGit(["config", "user.email", "programa@example.invalid"], in: repoURL)
        try "seed\n".write(
            to: repoURL.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try runGit(["add", "README.md"], in: repoURL)
        try runGit(["commit", "-m", "Initial commit"], in: repoURL)
        try runGit(["checkout", "-b", "feature/sidebar-pr"], in: repoURL)

        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        manager.updateSurfaceDirectory(tabId: workspace.id, surfaceId: panelId, directory: repoURL.path)
        manager.updateSurfaceGitBranch(tabId: workspace.id, surfaceId: panelId, branch: "feature/sidebar-pr", isDirty: false)
        workspace.updatePanelPullRequest(
            panelId: panelId,
            number: 1052,
            label: "PR",
            url: try XCTUnwrap(URL(string: "https://github.com/manaflow-ai/cmux/pull/1052")),
            status: .open,
            branch: "feature/sidebar-pr"
        )

        XCTAssertEqual(workspace.panelGitBranches[panelId]?.branch, "feature/sidebar-pr")
        XCTAssertEqual(workspace.panelPullRequests[panelId]?.number, 1052)
        XCTAssertEqual(workspace.sidebarPullRequestsInDisplayOrder().map(\.number), [1052])

        try runGit(["checkout", "main"], in: repoURL)

        manager.refreshTrackedWorkspaceGitMetadataForTesting()

        XCTAssertTrue(
            // See timeout comment on testInheritedBackgroundWorkspaceFetchesGitBranchWithoutSelection
            // above: real git subprocess + probe round trip needs headroom under CI load.
            waitForCondition(timeout: 12.0) {
                workspace.panelGitBranches[panelId]?.branch == "main"
                    && workspace.panelPullRequests[panelId] == nil
            }
        )
        XCTAssertEqual(workspace.gitBranch?.branch, "main")
        XCTAssertNil(workspace.pullRequest)
        XCTAssertTrue(workspace.sidebarPullRequestsInDisplayOrder().isEmpty)
    }
}

@MainActor
final class TabManagerCloseWorkspacesWithConfirmationTests: XCTestCase {
    func testCloseWorkspacesWithConfirmationPromptsOnceAndClosesAcceptedWorkspaces() {
        let manager = TabManager()
        let second = manager.addWorkspace()
        let third = manager.addWorkspace()
        manager.setCustomTitle(tabId: manager.tabs[0].id, title: "Alpha")
        manager.setCustomTitle(tabId: second.id, title: "Beta")
        manager.setCustomTitle(tabId: third.id, title: "Gamma")

        var prompts: [(title: String, message: String, acceptCmdD: Bool)] = []
        manager.confirmCloseHandler = { title, message, acceptCmdD in
            prompts.append((title, message, acceptCmdD))
            return true
        }

        manager.closeWorkspacesWithConfirmation([manager.tabs[0].id, second.id], allowPinned: true)

        let expectedMessage = String(
            format: String(
                localized: "dialog.closeWorkspaces.message",
                defaultValue: "This will close %1$lld workspaces and all of their panels:\n%2$@"
            ),
            locale: .current,
            Int64(2),
            "• Alpha\n• Beta"
        )
        XCTAssertEqual(prompts.count, 1, "Expected a single confirmation prompt for multi-close")
        XCTAssertEqual(
            prompts.first?.title,
            String(localized: "dialog.closeWorkspaces.title", defaultValue: "Close workspaces?")
        )
        XCTAssertEqual(prompts.first?.message, expectedMessage)
        XCTAssertEqual(prompts.first?.acceptCmdD, false)
        XCTAssertEqual(manager.tabs.map(\.title), ["Gamma"])
    }

    func testCloseWorkspacesWithConfirmationKeepsWorkspacesWhenCancelled() {
        let manager = TabManager()
        let second = manager.addWorkspace()
        manager.setCustomTitle(tabId: manager.tabs[0].id, title: "Alpha")
        manager.setCustomTitle(tabId: second.id, title: "Beta")

        var prompts: [(title: String, message: String, acceptCmdD: Bool)] = []
        manager.confirmCloseHandler = { title, message, acceptCmdD in
            prompts.append((title, message, acceptCmdD))
            return false
        }

        manager.closeWorkspacesWithConfirmation([manager.tabs[0].id, second.id], allowPinned: true)

        let expectedMessage = String(
            format: String(
                localized: "dialog.closeWorkspacesWindow.message",
                defaultValue: "This will close the current window, its %1$lld workspaces, and all of their panels:\n%2$@"
            ),
            locale: .current,
            Int64(2),
            "• Alpha\n• Beta"
        )
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(
            prompts.first?.title,
            String(localized: "dialog.closeWindow.title", defaultValue: "Close window?")
        )
        XCTAssertEqual(prompts.first?.message, expectedMessage)
        XCTAssertEqual(prompts.first?.acceptCmdD, true)
        XCTAssertEqual(manager.tabs.map(\.title), ["Alpha", "Beta"])
    }

    func testCloseCurrentWorkspaceWithConfirmationUsesSidebarMultiSelection() {
        let manager = TabManager()
        let second = manager.addWorkspace()
        let third = manager.addWorkspace()
        manager.setCustomTitle(tabId: manager.tabs[0].id, title: "Alpha")
        manager.setCustomTitle(tabId: second.id, title: "Beta")
        manager.setCustomTitle(tabId: third.id, title: "Gamma")
        manager.selectWorkspace(second)
        manager.setSidebarSelectedWorkspaceIds([manager.tabs[0].id, second.id])

        var prompts: [(title: String, message: String, acceptCmdD: Bool)] = []
        manager.confirmCloseHandler = { title, message, acceptCmdD in
            prompts.append((title, message, acceptCmdD))
            return false
        }

        manager.closeCurrentWorkspaceWithConfirmation()

        let expectedMessage = String(
            format: String(
                localized: "dialog.closeWorkspaces.message",
                defaultValue: "This will close %1$lld workspaces and all of their panels:\n%2$@"
            ),
            locale: .current,
            Int64(2),
            "• Alpha\n• Beta"
        )
        XCTAssertEqual(prompts.count, 1, "Expected Cmd+Shift+W path to reuse the multi-close summary dialog")
        XCTAssertEqual(
            prompts.first?.title,
            String(localized: "dialog.closeWorkspaces.title", defaultValue: "Close workspaces?")
        )
        XCTAssertEqual(prompts.first?.message, expectedMessage)
        XCTAssertEqual(prompts.first?.acceptCmdD, false)
        XCTAssertEqual(manager.tabs.map(\.title), ["Alpha", "Beta", "Gamma"])
    }
}

@MainActor
final class TabManagerCloseCurrentPanelTests: XCTestCase {
    func testRuntimeCloseSkipsConfirmationWhenShellReportsPromptIdle() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId,
              let terminalPanel = workspace.terminalPanel(for: panelId) else {
            XCTFail("Expected selected workspace and focused terminal panel")
            return
        }

        terminalPanel.surface.setNeedsConfirmCloseOverrideForTesting(true)
        workspace.updatePanelShellActivityState(panelId: panelId, state: .promptIdle)

        var promptCount = 0
        manager.confirmCloseHandler = { _, _, _ in
            promptCount += 1
            return false
        }

        manager.closeRuntimeSurfaceWithConfirmation(tabId: workspace.id, surfaceId: panelId)
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(promptCount, 0, "Runtime closes should honor prompt-idle shell state")
        XCTAssertNil(workspace.panels[panelId], "Expected the original panel to close")
        XCTAssertEqual(workspace.panels.count, 1, "Expected a replacement surface after closing the last panel")
    }

    func testRuntimeClosePromptsWhenShellReportsRunningCommand() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId,
              let terminalPanel = workspace.terminalPanel(for: panelId) else {
            XCTFail("Expected selected workspace and focused terminal panel")
            return
        }

        terminalPanel.surface.setNeedsConfirmCloseOverrideForTesting(false)
        workspace.updatePanelShellActivityState(panelId: panelId, state: .commandRunning)

        var promptCount = 0
        manager.confirmCloseHandler = { _, _, _ in
            promptCount += 1
            return false
        }

        manager.closeRuntimeSurfaceWithConfirmation(tabId: workspace.id, surfaceId: panelId)

        XCTAssertEqual(promptCount, 1, "Running commands should still require confirmation")
        XCTAssertNotNil(workspace.panels[panelId], "Prompt rejection should keep the original panel open")
    }

    func testCloseCurrentPanelClosesWorkspaceWhenItOwnsTheLastSurface() {
        let manager = TabManager()
        let firstWorkspace = manager.tabs[0]
        let secondWorkspace = manager.addWorkspace()
        manager.selectWorkspace(secondWorkspace)

        guard let secondPanelId = secondWorkspace.focusedPanelId else {
            XCTFail("Expected focused panel in selected workspace")
            return
        }

        XCTAssertEqual(manager.selectedTabId, secondWorkspace.id)
        XCTAssertEqual(secondWorkspace.panels.count, 1)

        manager.confirmCloseHandler = { _, _, _ in true }
        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(manager.tabs.map(\.id), [firstWorkspace.id])
        XCTAssertEqual(manager.selectedTabId, firstWorkspace.id)
        XCTAssertNil(secondWorkspace.panels[secondPanelId])
        XCTAssertTrue(secondWorkspace.panels.isEmpty)
    }

    // Mirrors testCloseCurrentPanelClosesWorkspaceWhenItOwnsTheLastSurface, with the
    // removed preference key written first. Cmd+W closing the workspace along with
    // its last surface is no longer configurable, and a stale settings.json entry
    // must not quietly bring the old behaviour back.
    func testCloseCurrentPanelClosesWorkspaceEvenWhenRemovedKeepOpenKeyIsSet() {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: lastSurfaceCloseShortcutDefaultsKey)
        defaults.set(false, forKey: lastSurfaceCloseShortcutDefaultsKey)
        defer {
            if let original {
                defaults.set(original, forKey: lastSurfaceCloseShortcutDefaultsKey)
            } else {
                defaults.removeObject(forKey: lastSurfaceCloseShortcutDefaultsKey)
            }
        }

        let manager = TabManager()
        let firstWorkspace = manager.tabs[0]
        let secondWorkspace = manager.addWorkspace()
        manager.selectWorkspace(secondWorkspace)

        guard let secondPanelId = secondWorkspace.focusedPanelId else {
            XCTFail("Expected focused panel in selected workspace")
            return
        }

        manager.confirmCloseHandler = { _, _, _ in true }
        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(manager.tabs.map(\.id), [firstWorkspace.id])
        XCTAssertEqual(manager.selectedTabId, firstWorkspace.id)
        XCTAssertNil(secondWorkspace.panels[secondPanelId])
        XCTAssertTrue(secondWorkspace.panels.isEmpty)
    }

    func testCloseCurrentPanelPromptsBeforeClosingPinnedWorkspaceLastSurface() {
        let manager = TabManager()
        _ = manager.tabs[0]
        let pinnedWorkspace = manager.addWorkspace()
        manager.setPinned(pinnedWorkspace, pinned: true)
        manager.selectWorkspace(pinnedWorkspace)

        guard let pinnedPanelId = pinnedWorkspace.focusedPanelId else {
            XCTFail("Expected focused panel in pinned workspace")
            return
        }

        XCTAssertEqual(manager.selectedTabId, pinnedWorkspace.id)
        XCTAssertEqual(pinnedWorkspace.panels.count, 1)

        var prompts: [(title: String, message: String, acceptCmdD: Bool)] = []
        manager.confirmCloseHandler = { title, message, acceptCmdD in
            prompts.append((title, message, acceptCmdD))
            return false
        }

        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(
            prompts.first?.title,
            String(localized: "dialog.closePinnedWorkspace.title", defaultValue: "Close pinned workspace?")
        )
        XCTAssertEqual(
            prompts.first?.message,
            String(
                localized: "dialog.closePinnedWorkspace.message",
                defaultValue: "This workspace is pinned. Closing it will close the workspace and all of its panels."
            )
        )
        XCTAssertEqual(prompts.first?.acceptCmdD, false)
        XCTAssertEqual(manager.tabs.count, 2)
        XCTAssertTrue(manager.tabs.contains(where: { $0.id == pinnedWorkspace.id }))
        XCTAssertEqual(manager.selectedTabId, pinnedWorkspace.id)
        XCTAssertNotNil(pinnedWorkspace.panels[pinnedPanelId])
        XCTAssertEqual(pinnedWorkspace.panels.count, 1)
    }

    func testCloseCurrentPanelClosesPinnedWorkspaceAfterConfirmation() {
        let manager = TabManager()
        let firstWorkspace = manager.tabs[0]
        let pinnedWorkspace = manager.addWorkspace()
        manager.setPinned(pinnedWorkspace, pinned: true)
        manager.selectWorkspace(pinnedWorkspace)

        guard let pinnedPanelId = pinnedWorkspace.focusedPanelId else {
            XCTFail("Expected focused panel in pinned workspace")
            return
        }

        manager.confirmCloseHandler = { _, _, _ in true }

        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(manager.tabs.map(\.id), [firstWorkspace.id])
        XCTAssertEqual(manager.selectedTabId, firstWorkspace.id)
        XCTAssertNil(pinnedWorkspace.panels[pinnedPanelId])
        XCTAssertTrue(pinnedWorkspace.panels.isEmpty)
    }

    func testClosePanelButtonClosesWorkspaceWhenItOwnsTheLastSurface() {
        let manager = TabManager()
        let firstWorkspace = manager.tabs[0]
        let secondWorkspace = manager.addWorkspace()
        manager.selectWorkspace(secondWorkspace)

        guard let secondPanelId = secondWorkspace.focusedPanelId else {
            XCTFail("Expected focused panel in selected workspace")
            return
        }

        XCTAssertEqual(manager.selectedTabId, secondWorkspace.id)
        XCTAssertEqual(secondWorkspace.panels.count, 1)

        guard let secondSurfaceId = secondWorkspace.surfaceIdFromPanelId(secondPanelId) else {
            XCTFail("Expected bonsplit surface ID for focused panel")
            return
        }

        manager.confirmCloseHandler = { _, _, _ in true }
        secondWorkspace.markExplicitClose(surfaceId: secondSurfaceId)
        XCTAssertFalse(secondWorkspace.closePanel(secondPanelId))
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(manager.tabs.map(\.id), [firstWorkspace.id])
        XCTAssertEqual(manager.selectedTabId, firstWorkspace.id)
        XCTAssertNil(secondWorkspace.panels[secondPanelId])
        XCTAssertTrue(secondWorkspace.panels.isEmpty)
    }

    func testGenericClosePanelKeepsWorkspaceOpenWithoutExplicitCloseMarker() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let initialPanelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace and focused panel")
            return
        }

        let initialWorkspaceId = workspace.id
        XCTAssertEqual(manager.tabs.count, 1)
        XCTAssertEqual(workspace.panels.count, 1)

        XCTAssertTrue(workspace.closePanel(initialPanelId))
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(manager.tabs.count, 1)
        XCTAssertEqual(manager.selectedTabId, initialWorkspaceId)
        XCTAssertEqual(manager.tabs.first?.id, initialWorkspaceId)
        XCTAssertNil(workspace.panels[initialPanelId])
        XCTAssertEqual(workspace.panels.count, 1)
        XCTAssertNotEqual(workspace.focusedPanelId, initialPanelId)
    }

    func testCloseCurrentPanelIgnoresStaleSurfaceId() {
        let manager = TabManager()
        let firstWorkspace = manager.tabs[0]
        let secondWorkspace = manager.addWorkspace()

        manager.closePanelWithConfirmation(tabId: secondWorkspace.id, surfaceId: UUID())

        XCTAssertEqual(manager.tabs.map(\.id), [firstWorkspace.id, secondWorkspace.id])
    }

    func testCloseCurrentPanelClearsNotificationsForClosedSurface() {
        let appDelegate = AppDelegate.shared ?? AppDelegate()
        let manager = TabManager()
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
        }

        guard let workspace = manager.selectedWorkspace,
              let initialPanelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace and focused panel")
            return
        }

        store.addNotification(
            tabId: workspace.id,
            surfaceId: initialPanelId,
            title: "Unread",
            subtitle: "",
            body: ""
        )
        XCTAssertTrue(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: initialPanelId))

        manager.confirmCloseHandler = { _, _, _ in true }
        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertFalse(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: initialPanelId))
    }
}

@MainActor
final class TabManagerLastPaneCloseConfirmationTests: XCTestCase {
    private var settingWasEnabled = LastPaneCloseWarningSettings.defaultConfirmCloseLastPane

    override func setUp() {
        super.setUp()
        settingWasEnabled = LastPaneCloseWarningSettings.isEnabled()
    }

    override func tearDown() {
        LastPaneCloseWarningSettings.setEnabled(settingWasEnabled)
        super.tearDown()
    }

    private func makeIdleSecondWorkspace(
        _ manager: TabManager
    ) throws -> (first: Workspace, second: Workspace, panelId: UUID) {
        let first = manager.tabs[0]
        let second = manager.addWorkspace()
        manager.selectWorkspace(second)
        let panelId = try XCTUnwrap(second.focusedPanelId)
        second.updatePanelShellActivityState(panelId: panelId, state: .promptIdle)
        XCTAssertEqual(second.panels.count, 1)
        return (first, second, panelId)
    }

    func testCancellingLastPanePromptKeepsSurfaceNotifications() throws {
        LastPaneCloseWarningSettings.setEnabled(true)
        let appDelegate = AppDelegate.shared ?? AppDelegate()
        let manager = TabManager()
        let store = TerminalNotificationStore.shared
        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
        }

        let (_, second, panelId) = try makeIdleSecondWorkspace(manager)
        store.addNotification(tabId: second.id, surfaceId: panelId, title: "Unread", subtitle: "", body: "")

        manager.confirmCloseHandler = { _, _, _ in false }
        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertTrue(manager.tabs.contains { $0.id == second.id })
        // Refocusing the surface after the cancel may mark it read; the notification must still exist.
        XCTAssertTrue(store.notifications.contains { $0.tabId == second.id && $0.surfaceId == panelId })
    }

    func testIdleLastPanePromptsAndCancelKeepsWorkspace() throws {
        LastPaneCloseWarningSettings.setEnabled(true)
        let manager = TabManager()
        let (_, second, panelId) = try makeIdleSecondWorkspace(manager)

        var prompts: [(title: String, message: String, acceptCmdD: Bool)] = []
        manager.confirmCloseHandler = { title, message, acceptCmdD in
            prompts.append((title, message, acceptCmdD))
            return false
        }

        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(
            prompts.first?.title,
            String(localized: "dialog.closeLastPane.workspace.title", defaultValue: "Close workspace?")
        )
        XCTAssertEqual(
            prompts.first?.message,
            String(
                localized: "dialog.closeLastPane.workspace.message",
                defaultValue: "This is the last tab in this workspace. Closing it will close the workspace."
            )
        )
        XCTAssertEqual(prompts.first?.acceptCmdD, false)
        XCTAssertEqual(manager.tabs.count, 2)
        XCTAssertEqual(manager.selectedTabId, second.id)
        XCTAssertNotNil(second.panels[panelId], "Cancel must keep the last tab open")
    }

    func testIdleLastPaneClosesWorkspaceAfterConfirmation() throws {
        LastPaneCloseWarningSettings.setEnabled(true)
        let manager = TabManager()
        let (first, second, panelId) = try makeIdleSecondWorkspace(manager)

        var promptCount = 0
        manager.confirmCloseHandler = { _, _, _ in
            promptCount += 1
            return true
        }

        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(promptCount, 1)
        XCTAssertEqual(manager.tabs.map(\.id), [first.id])
        XCTAssertNil(second.panels[panelId])
    }

    func testIdleLastPaneOfLastWorkspaceAsksAboutTheWindow() throws {
        LastPaneCloseWarningSettings.setEnabled(true)
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        workspace.updatePanelShellActivityState(panelId: panelId, state: .promptIdle)

        var prompts: [(title: String, message: String, acceptCmdD: Bool)] = []
        manager.confirmCloseHandler = { title, message, acceptCmdD in
            prompts.append((title, message, acceptCmdD))
            return false
        }

        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(
            prompts.first?.title,
            String(localized: "dialog.closeLastPane.window.title", defaultValue: "Close window?")
        )
        XCTAssertEqual(
            prompts.first?.message,
            String(
                localized: "dialog.closeLastPane.window.message",
                defaultValue: "This is the last tab in this window. Closing it will close the window."
            )
        )
        XCTAssertEqual(prompts.first?.acceptCmdD, true)
        XCTAssertEqual(manager.tabs.map(\.id), [workspace.id])
        XCTAssertNotNil(workspace.panels[panelId])
    }

    func testIdleLastPaneClosesWithoutPromptWhenSettingIsOff() throws {
        LastPaneCloseWarningSettings.setEnabled(false)
        let manager = TabManager()
        let (first, second, panelId) = try makeIdleSecondWorkspace(manager)

        var promptCount = 0
        manager.confirmCloseHandler = { _, _, _ in
            promptCount += 1
            return false
        }

        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(promptCount, 0)
        XCTAssertEqual(manager.tabs.map(\.id), [first.id])
        XCTAssertNil(second.panels[panelId])
    }

    func testRunningLastPaneShowsOnlyTheRunningProcessPrompt() throws {
        LastPaneCloseWarningSettings.setEnabled(true)
        let manager = TabManager()
        let (_, second, panelId) = try makeIdleSecondWorkspace(manager)
        let terminal = try XCTUnwrap(second.terminalPanel(for: panelId))
        terminal.surface.setNeedsConfirmCloseOverrideForTesting(false)
        second.updatePanelShellActivityState(panelId: panelId, state: .commandRunning)

        var titles: [String] = []
        var messages: [String] = []
        manager.confirmCloseHandler = { title, message, _ in
            titles.append(title)
            messages.append(message)
            return false
        }

        manager.closeCurrentPanelWithConfirmation()
        drainMainQueue()
        drainMainQueue()

        XCTAssertEqual(
            titles,
            [String(localized: "dialog.closeWorkspace.title", defaultValue: "Close workspace?")]
        )
        XCTAssertEqual(
            messages,
            [String(localized: "dialog.closeWorkspace.message", defaultValue: "This will close the workspace and all of its panels.")]
        )
        XCTAssertEqual(manager.tabs.count, 2)
        XCTAssertNotNil(second.panels[panelId])
    }

    func testExplicitCloseWorkspaceOfIdleWorkspaceDoesNotAsk() throws {
        LastPaneCloseWarningSettings.setEnabled(true)
        let manager = TabManager()
        let (first, second, _) = try makeIdleSecondWorkspace(manager)

        var promptCount = 0
        manager.confirmCloseHandler = { _, _, _ in
            promptCount += 1
            return false
        }

        XCTAssertTrue(manager.closeWorkspaceWithConfirmation(second))

        XCTAssertEqual(promptCount, 0, "Close Workspace is already an explicit request to close the workspace")
        XCTAssertEqual(manager.tabs.map(\.id), [first.id])
    }
}

@MainActor
final class TabManagerNotificationFocusTests: XCTestCase {
    func testFocusTabFromNotificationClearsSplitZoomBeforeFocusingTargetPanel() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              let rightPanel = workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal) else {
            XCTFail("Expected split setup to succeed")
            return
        }

        workspace.focusPanel(leftPanelId)
        XCTAssertTrue(workspace.toggleSplitZoom(panelId: leftPanelId), "Expected split zoom to enable")
        XCTAssertTrue(workspace.bonsplitController.isSplitZoomed, "Expected workspace to start zoomed")

        XCTAssertTrue(manager.focusTabFromNotification(workspace.id, surfaceId: rightPanel.id))
        drainMainQueue()
        drainMainQueue()

        XCTAssertFalse(
            workspace.bonsplitController.isSplitZoomed,
            "Expected notification focus to exit split zoom so the target pane becomes visible"
        )
        XCTAssertEqual(workspace.focusedPanelId, rightPanel.id, "Expected notification target panel to be focused")
    }

    func testFocusTabFromNotificationReturnsFalseForMissingPanel() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace else {
            XCTFail("Expected selected workspace")
            return
        }

        XCTAssertFalse(manager.focusTabFromNotification(workspace.id, surfaceId: UUID()))
    }

    func testFocusTabFromNotificationDismissesUnreadWithDismissFlash() {
        let appDelegate = AppDelegate.shared ?? AppDelegate()
        let manager = TabManager()
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        let originalAppFocusOverride = AppFocusState.overrideIsFocused

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        AppFocusState.overrideIsFocused = true

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
            AppFocusState.overrideIsFocused = originalAppFocusOverride
        }

        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              let rightPanel = workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal) else {
            XCTFail("Expected split terminal panels")
            return
        }

        workspace.focusPanel(leftPanelId)
        store.addNotification(
            tabId: workspace.id,
            surfaceId: rightPanel.id,
            title: "Unread",
            subtitle: "",
            body: "Right pane should dismiss attention when focused from a notification"
        )

        XCTAssertTrue(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: rightPanel.id))
        XCTAssertTrue(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: rightPanel.id))

        XCTAssertTrue(manager.focusTabFromNotification(workspace.id, surfaceId: rightPanel.id))

        let expectation = XCTestExpectation(description: "notification focus flash")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            expectation.fulfill()
        }
        // Give this real headroom over the 0.1s scheduled delay: under a full serial
        // suite run the main queue can carry a genuine backlog from other tests'
        // pending async work.
        wait(for: [expectation], timeout: 5)

        XCTAssertEqual(workspace.focusedPanelId, rightPanel.id)
        XCTAssertFalse(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: rightPanel.id))
        XCTAssertFalse(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: rightPanel.id))
    }
}

@MainActor
final class TabManagerPendingUnfocusPolicyTests: XCTestCase {
    func testLateDividerResizeCannotReactivateARetiredWorkspace() throws {
        let manager = TabManager()
        let outgoing = try XCTUnwrap(manager.selectedWorkspace)
        let terminal = try XCTUnwrap(outgoing.focusedTerminalPanel)
        let incoming = manager.addWorkspace()
        outgoing.hideAllTerminalPortalViews()
        defer { outgoing.clearLayoutFollowUp() }

        outgoing.splitTabBarDidChangeGeometry(outgoing.bonsplitController)
        XCTAssertNil(outgoing.layoutFollowUpState.request)
        drainMainQueue()

        XCTAssertFalse(terminal.hostedView.debugPortalVisibleInUI)
        XCTAssertEqual(manager.selectedTabId, incoming.id)
        manager.selectWorkspace(outgoing)
        outgoing.splitTabBarDidChangeGeometry(outgoing.bonsplitController)
        XCTAssertEqual(outgoing.layoutFollowUpState.request?.needsGeometryPass, true)
    }

    func testRepeatedGeometryNotificationsShareTheQueuedPassAndPreserveFocus() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelID = try XCTUnwrap(workspace.focusedPanelId)
        workspace.beginEventDrivenLayoutFollowUp(reason: "test.resize", terminalFocusPanelId: panelID)
        defer { workspace.clearLayoutFollowUp() }
        let request = try XCTUnwrap(workspace.layoutFollowUpState.request)

        workspace.scheduleTerminalGeometryReconcile()
        workspace.scheduleTerminalGeometryReconcile()

        XCTAssertTrue(workspace.layoutFollowUpState.request === request)
        XCTAssertTrue(request.needsGeometryPass)
        XCTAssertEqual(request.terminalFocusPanelId, panelID)
    }

    func testRetiringWorkspaceStaysHiddenAfterPendingLayout() throws {
        let manager = TabManager()
        let outgoing = try XCTUnwrap(manager.selectedWorkspace)
        let terminal = try XCTUnwrap(outgoing.focusedTerminalPanel)
        let incoming = manager.addWorkspace()
        manager.selectWorkspace(incoming)
        terminal.hostedView.setVisibleInUI(true)
        outgoing.beginEventDrivenLayoutFollowUp(reason: "test.handoff")
        outgoing.hideAllTerminalPortalViews()

        drainMainQueue()

        XCTAssertFalse(terminal.hostedView.debugPortalVisibleInUI)
        XCTAssertEqual(manager.selectedTabId, incoming.id)
    }

    func testReselectingCurrentWorkspaceDoesNotPublishAnotherSelection() throws {
        let manager = TabManager()
        let first = try XCTUnwrap(manager.selectedWorkspace)
        let second = manager.addWorkspace()
        manager.selectWorkspace(second)
        var selections: [UUID?] = []
        let observation = manager.$selectedTabId.dropFirst().sink { selections.append($0) }
        defer { observation.cancel() }

        manager.selectWorkspace(second)
        manager.selectWorkspace(first)

        XCTAssertEqual(selections, [first.id])
    }

    func testDoesNotUnfocusWhenPendingTabIsCurrentlySelected() {
        let tabId = UUID()

        XCTAssertFalse(
            TabManager.shouldUnfocusPendingWorkspace(
                pendingTabId: tabId,
                selectedTabId: tabId
            )
        )
    }

    func testUnfocusesWhenPendingTabIsNotSelected() {
        XCTAssertTrue(
            TabManager.shouldUnfocusPendingWorkspace(
                pendingTabId: UUID(),
                selectedTabId: UUID()
            )
        )
        XCTAssertTrue(
            TabManager.shouldUnfocusPendingWorkspace(
                pendingTabId: UUID(),
                selectedTabId: nil
            )
        )
    }
}

@MainActor
final class TabManagerSurfaceCreationTests: XCTestCase {
    func testNewSurfaceFocusesCreatedSurface() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace else {
            XCTFail("Expected a selected workspace")
            return
        }

        let beforePanels = Set(workspace.panels.keys)
        manager.newSurface()
        let afterPanels = Set(workspace.panels.keys)

        let createdPanels = afterPanels.subtracting(beforePanels)
        XCTAssertEqual(createdPanels.count, 1, "Expected one new surface for Cmd+T path")
        guard let createdPanelId = createdPanels.first else { return }

        XCTAssertEqual(
            workspace.focusedPanelId,
            createdPanelId,
            "Expected newly created surface to be focused"
        )
    }

}

@MainActor
final class TabManagerEqualizeSplitsTests: XCTestCase {
    func testEqualizeSplitsSetsEverySplitDividerToHalf() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              let rightPanel = workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal),
              workspace.newTerminalSplit(from: rightPanel.id, orientation: .vertical) != nil else {
            XCTFail("Expected nested split setup to succeed")
            return
        }

        let initialSplits = splitNodes(in: workspace.bonsplitController.treeSnapshot())
        XCTAssertGreaterThanOrEqual(initialSplits.count, 2, "Expected at least two split nodes in nested layout")

        for (index, split) in initialSplits.enumerated() {
            guard let splitId = UUID(uuidString: split.id) else {
                XCTFail("Expected split ID to be a UUID")
                return
            }
            let targetPosition: CGFloat = index.isMultiple(of: 2) ? 0.2 : 0.8
            XCTAssertTrue(
                workspace.bonsplitController.setDividerPosition(targetPosition, forSplit: splitId),
                "Expected to seed divider position for split \(splitId)"
            )
        }

        XCTAssertTrue(manager.equalizeSplits(tabId: workspace.id), "Expected equalize splits command to succeed")

        let equalizedSplits = splitNodes(in: workspace.bonsplitController.treeSnapshot())
        XCTAssertEqual(equalizedSplits.count, initialSplits.count)
        for split in equalizedSplits {
            XCTAssertEqual(split.dividerPosition, 0.5, accuracy: 0.000_1)
        }
    }
}

@MainActor
final class TabManagerResizeSplitsTests: XCTestCase {
    func testResizeSplitMovesHorizontalDividerRightForFirstChildPane() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal) != nil else {
            XCTFail("Expected split setup to succeed")
            return
        }

        guard let split = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first,
              let splitId = UUID(uuidString: split.id) else {
            XCTFail("Expected a split node in tree snapshot")
            return
        }

        XCTAssertTrue(
            workspace.bonsplitController.setDividerPosition(0.5, forSplit: splitId),
            "Expected to seed divider position"
        )

        XCTAssertTrue(
            manager.resizeSplit(tabId: workspace.id, surfaceId: leftPanelId, direction: .right, amount: 120),
            "Expected resizeSplit to succeed for the right edge of the left pane"
        )

        guard let updatedSplit = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first else {
            XCTFail("Expected updated split node in tree snapshot")
            return
        }

        XCTAssertGreaterThan(
            updatedSplit.dividerPosition,
            0.5,
            "Expected resizing the left pane to the right to move the divider toward the second child"
        )
    }

    func testResizeSplitMovesHorizontalDividerLeftForSecondChildPane() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              let rightPanel = workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal) else {
            XCTFail("Expected split setup to succeed")
            return
        }

        guard let split = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first,
              let splitId = UUID(uuidString: split.id) else {
            XCTFail("Expected a split node in tree snapshot")
            return
        }

        XCTAssertTrue(
            workspace.bonsplitController.setDividerPosition(0.5, forSplit: splitId),
            "Expected to seed divider position"
        )

        XCTAssertTrue(
            manager.resizeSplit(tabId: workspace.id, surfaceId: rightPanel.id, direction: .left, amount: 120),
            "Expected resizeSplit to succeed for the left edge of the right pane"
        )

        guard let updatedSplit = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first else {
            XCTFail("Expected updated split node in tree snapshot")
            return
        }

        XCTAssertLessThan(
            updatedSplit.dividerPosition,
            0.5,
            "Expected resizing the right pane to the left to move the divider toward the first child"
        )
    }

    func testResizeSplitMovesVerticalDividerDownForFirstChildPane() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let topPanelId = workspace.focusedPanelId,
              workspace.newTerminalSplit(from: topPanelId, orientation: .vertical) != nil else {
            XCTFail("Expected split setup to succeed")
            return
        }

        guard let split = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first,
              let splitId = UUID(uuidString: split.id) else {
            XCTFail("Expected a split node in tree snapshot")
            return
        }

        XCTAssertTrue(
            workspace.bonsplitController.setDividerPosition(0.5, forSplit: splitId),
            "Expected to seed divider position"
        )

        XCTAssertTrue(
            manager.resizeSplit(tabId: workspace.id, surfaceId: topPanelId, direction: .down, amount: 120),
            "Expected resizeSplit to succeed for the bottom edge of the top pane"
        )

        guard let updatedSplit = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first else {
            XCTFail("Expected updated split node in tree snapshot")
            return
        }

        XCTAssertGreaterThan(
            updatedSplit.dividerPosition,
            0.5,
            "Expected resizing the top pane downward to move the divider toward the second child"
        )
    }

    func testResizeSplitMovesVerticalDividerUpForSecondChildPane() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let topPanelId = workspace.focusedPanelId,
              let bottomPanel = workspace.newTerminalSplit(from: topPanelId, orientation: .vertical) else {
            XCTFail("Expected split setup to succeed")
            return
        }

        guard let split = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first,
              let splitId = UUID(uuidString: split.id) else {
            XCTFail("Expected a split node in tree snapshot")
            return
        }

        XCTAssertTrue(
            workspace.bonsplitController.setDividerPosition(0.5, forSplit: splitId),
            "Expected to seed divider position"
        )

        XCTAssertTrue(
            manager.resizeSplit(tabId: workspace.id, surfaceId: bottomPanel.id, direction: .up, amount: 120),
            "Expected resizeSplit to succeed for the top edge of the bottom pane"
        )

        guard let updatedSplit = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first else {
            XCTFail("Expected updated split node in tree snapshot")
            return
        }

        XCTAssertLessThan(
            updatedSplit.dividerPosition,
            0.5,
            "Expected resizing the bottom pane upward to move the divider toward the first child"
        )
    }

    func testResizeSplitReturnsFalseWhenPaneHasNoBorderInDirection() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal) != nil else {
            XCTFail("Expected split setup to succeed")
            return
        }

        guard let split = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first else {
            XCTFail("Expected a split node in tree snapshot")
            return
        }

        XCTAssertFalse(
            manager.resizeSplit(tabId: workspace.id, surfaceId: leftPanelId, direction: .left, amount: 120),
            "Expected resizeSplit to fail when the pane has no adjacent border in that direction"
        )

        guard let updatedSplit = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first else {
            XCTFail("Expected updated split node in tree snapshot")
            return
        }
        XCTAssertEqual(updatedSplit.dividerPosition, split.dividerPosition, accuracy: 0.000_1)
    }

    func testResizeSplitClampsDividerPositionAtUpperBound() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal) != nil else {
            XCTFail("Expected split setup to succeed")
            return
        }

        guard let split = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first,
              let splitId = UUID(uuidString: split.id) else {
            XCTFail("Expected a split node in tree snapshot")
            return
        }

        XCTAssertTrue(
            workspace.bonsplitController.setDividerPosition(0.89, forSplit: splitId),
            "Expected to seed divider position near upper bound"
        )

        XCTAssertTrue(
            manager.resizeSplit(tabId: workspace.id, surfaceId: leftPanelId, direction: .right, amount: 10_000),
            "Expected resizeSplit to clamp instead of failing"
        )

        guard let updatedSplit = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first else {
            XCTFail("Expected updated split node in tree snapshot")
            return
        }

        XCTAssertEqual(updatedSplit.dividerPosition, 0.9, accuracy: 0.000_1)
    }

    func testResizeSplitClampsDividerPositionAtLowerBound() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let topPanelId = workspace.focusedPanelId,
              let bottomPanel = workspace.newTerminalSplit(from: topPanelId, orientation: .vertical) else {
            XCTFail("Expected split setup to succeed")
            return
        }

        guard let split = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first,
              let splitId = UUID(uuidString: split.id) else {
            XCTFail("Expected a split node in tree snapshot")
            return
        }

        XCTAssertTrue(
            workspace.bonsplitController.setDividerPosition(0.11, forSplit: splitId),
            "Expected to seed divider position near lower bound"
        )

        XCTAssertTrue(
            manager.resizeSplit(tabId: workspace.id, surfaceId: bottomPanel.id, direction: .up, amount: 10_000),
            "Expected resizeSplit to clamp instead of failing"
        )

        guard let updatedSplit = splitNodes(in: workspace.bonsplitController.treeSnapshot()).first else {
            XCTFail("Expected updated split node in tree snapshot")
            return
        }

        XCTAssertEqual(updatedSplit.dividerPosition, 0.1, accuracy: 0.000_1)
    }
}

@MainActor
final class TabManagerWorkspaceConfigInheritanceSourceTests: XCTestCase {
    func testUsesFocusedTerminalWhenTerminalIsFocused() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let terminalPanelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused terminal")
            return
        }

        let sourcePanel = manager.terminalPanelForWorkspaceConfigInheritanceSource()
        XCTAssertEqual(sourcePanel?.id, terminalPanelId)
    }

    func testFallsBackToTerminalWhenMarkdownIsFocused() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let terminalPanelId = workspace.focusedPanelId,
              let paneId = workspace.paneId(forPanelId: terminalPanelId),
              let markdownPanel = workspace.newMarkdownSurface(inPane: paneId, filePath: "/tmp/inheritance.md", focus: true) else {
            XCTFail("Expected selected workspace setup to succeed")
            return
        }

        XCTAssertEqual(workspace.focusedPanelId, markdownPanel.id)

        let sourcePanel = manager.terminalPanelForWorkspaceConfigInheritanceSource()
        XCTAssertEqual(
            sourcePanel?.id,
            terminalPanelId,
            "Expected new workspace inheritance source to resolve to the pane terminal when markdown is focused"
        )
    }

    func testPrefersLastFocusedTerminalAcrossPanesWhenMarkdownIsFocused() {
        let manager = TabManager()
        guard let workspace = manager.selectedWorkspace,
              let leftTerminalPanelId = workspace.focusedPanelId,
              let rightTerminalPanel = workspace.newTerminalSplit(from: leftTerminalPanelId, orientation: .horizontal),
              let rightPaneId = workspace.paneId(forPanelId: rightTerminalPanel.id) else {
            XCTFail("Expected split setup to succeed")
            return
        }

        workspace.focusPanel(leftTerminalPanelId)
        _ = workspace.newMarkdownSurface(inPane: rightPaneId, filePath: "/tmp/inheritance.md", focus: true)
        XCTAssertNotEqual(workspace.focusedPanelId, leftTerminalPanelId)

        let sourcePanel = manager.terminalPanelForWorkspaceConfigInheritanceSource()
        XCTAssertEqual(
            sourcePanel?.id,
            leftTerminalPanelId,
            "Expected workspace inheritance source to use last focused terminal across panes"
        )
    }
}

@MainActor
final class TabManagerFocusedNotificationIndicatorTests: XCTestCase {
    func testFocusPanelDismissesUnreadNotificationWithDismissFlash() {
        let appDelegate = AppDelegate.shared ?? AppDelegate()
        let manager = TabManager()
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        let originalAppFocusOverride = AppFocusState.overrideIsFocused

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        AppFocusState.overrideIsFocused = true

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
            AppFocusState.overrideIsFocused = originalAppFocusOverride
        }

        guard let workspace = manager.selectedWorkspace,
              let leftPanelId = workspace.focusedPanelId,
              let rightPanel = workspace.newTerminalSplit(from: leftPanelId, orientation: .horizontal) else {
            XCTFail("Expected split terminal panels")
            return
        }

        store.addNotification(
            tabId: workspace.id,
            surfaceId: leftPanelId,
            title: "Unread",
            subtitle: "",
            body: "Left pane should dismiss attention when focused"
        )

        XCTAssertTrue(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: leftPanelId))
        XCTAssertTrue(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: leftPanelId))
        XCTAssertEqual(workspace.focusedPanelId, rightPanel.id)

        workspace.focusPanel(leftPanelId)

        XCTAssertEqual(workspace.focusedPanelId, leftPanelId)
        XCTAssertFalse(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: leftPanelId))
        XCTAssertFalse(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: leftPanelId))
    }

    func testDismissNotificationOnDirectInteractionClearsFocusedNotificationIndicator() {
        let appDelegate = AppDelegate.shared ?? AppDelegate()
        let manager = TabManager()
        let store = TerminalNotificationStore.shared

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore
        let originalAppFocusOverride = AppFocusState.overrideIsFocused

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store
        AppFocusState.overrideIsFocused = true

        defer {
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
            AppFocusState.overrideIsFocused = originalAppFocusOverride
        }

        guard let workspace = manager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with focused panel")
            return
        }

        store.setFocusedReadIndicator(forTabId: workspace.id, surfaceId: panelId)
        XCTAssertTrue(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: panelId))

        XCTAssertTrue(
            manager.dismissNotificationOnDirectInteraction(tabId: workspace.id, surfaceId: panelId)
        )
        XCTAssertFalse(store.hasVisibleNotificationIndicator(forTabId: workspace.id, surfaceId: panelId))
    }

}
