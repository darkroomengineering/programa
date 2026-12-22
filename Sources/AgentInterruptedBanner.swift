import AppKit
import Bonsplit
import Foundation
import SwiftUI

/// Why a panel shows the interrupted-agent banner.
enum InterruptedAgentState: Equatable, Sendable {
    /// The agent died without a clean SessionEnd; the shell in the pane is still running.
    case shellAlive
    /// Every process in the pane was killed (the pane's root exited) while an agent ran.
    case paneDead
}

enum AgentInterruptedBannerAction {
    case resume
    case dismiss
}

/// Turns a tracked agent's exit into an interrupted-agent banner when the exit was not clean.
@MainActor
enum AgentInterruptionTracker {
    static func install() {
        LeftoverProcessReaper.shared.onAgentExit = { pid in handleAgentExit(pid: pid) }
    }

    /// A clean SessionEnd hook clears the panel's agent presence before the process exits, so
    /// presence that still carries `pid` means the agent was killed.
    static func handleAgentExit(pid: pid_t) {
        var matched = false
        for workspace in allWorkspaces() {
            var panelIds = workspace.panelAgentPresence.filter { $0.value.sessionKey?.pid == pid }.map(\.key)
            // SessionEnd clears the workspace's agent pid, so a pid still registered there
            // died without it. Presence only learns the pid on a tool call, so fall back to the
            // single matching provider panel that has no pid yet. Program-source presence
            // (OSC 7501) carries no session key, so the panel's provider comes from its resume target.
            if panelIds.isEmpty,
               let (pidKey, providers) = Self.workspaceFallbackProviders(for: pid, in: workspace) {
                workspace.agentPIDs.removeValue(forKey: pidKey)
                let candidates = workspace.panelAgentPresence.filter {
                    $0.value.sessionKey?.pid == nil
                        && providers.contains(AgentResumeStore.shared.target(panelId: $0.key)?.provider ?? "")
                }.map(\.key)
                if candidates.count == 1 { panelIds = candidates }
            }
            for panelId in panelIds {
                guard let presence = workspace.panelAgentPresence[panelId] else { continue }
                matched = true
                if AgentReclamationController.shared.consumeIntentionalExit(panelId: panelId, pid: pid) {
                    dilog("agent", "exit pid=\(pid) panel=\(panelId.uuidString.prefix(8)) clean=reclaimed")
                } else {
                    dilog("agent", "exit pid=\(pid) panel=\(panelId.uuidString.prefix(8)) clean=false")
                    if workspace.interruptedAgentPanels[panelId] == nil, workspace.agentResumeLine(panelId: panelId) != nil {
                        workspace.interruptedAgentPanels[panelId] = .shellAlive
                    }
                }
                workspace.clearPanelAgentState(panelId: panelId, force: true)
                let sessionId = presence.sessionKey?.sessionId
                AgentSupervisionRegistry.shared.finishRunningHelpers(workspaceId: workspace.id) { record in
                    record.surfaceId == panelId || (sessionId != nil && record.session == sessionId)
                }
            }
        }
        if !matched {
            let wasReclaimed = AgentReclamationController.shared.consumeIntentionalExit(panelId: UUID(), pid: pid)
            dilog("agent", "exit pid=\(pid) panel=none clean=\(wasReclaimed ? "reclaimed" : "true")")
        }
    }

    private static func workspaceFallbackProviders(
        for pid: pid_t,
        in workspace: Workspace
    ) -> (pidKey: String, providers: [String])? {
        let mappings: [(String, [String])] = [
            ("claude_code", ["claude-code", "claude"]),
            ("codex", ["codex"]),
            ("opencode", ["opencode"]),
        ]
        for (key, providers) in mappings where workspace.agentPIDs[key] == pid {
            return (key, providers)
        }
        return nil
    }

    private static func allWorkspaces() -> [Workspace] {
        var managers: [TabManager] = []
        if let app = AppDelegate.shared {
            managers.append(contentsOf: app.mainWindowContexts.values.map(\.tabManager))
            if let manager = app.tabManager { managers.append(manager) }
        }
        if let manager = TerminalController.shared.tabManager { managers.append(manager) }
        var seen = Set<ObjectIdentifier>()
        return managers
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
            .flatMap(\.tabs)
    }
}

extension Workspace {
    /// The shell line that resumes the panel's last agent session, or nil when there is no
    /// session to resume (unsupported provider, unsafe id, or a Claude session that never got
    /// a first prompt).
    func agentResumeLine(panelId: UUID, paneDirectory: String? = nil) -> String? {
        guard let target = AgentResumeStore.shared.target(panelId: panelId),
              let line = AgentResumeCommand.line(
                for: target, paneDirectory: paneDirectory ?? panelDirectories[panelId]
              ),
              !AgentResumeCommand.claudeTranscriptIsMissing(for: target) else { return nil }
        return line
    }

    /// Whether a resume line may be typed into the panel: no agent runs there and shell
    /// integration reports the shell at its prompt, so the line cannot land in vim or ssh.
    func panelCanTypeAgentResume(panelId: UUID) -> Bool {
        panelAgentPresence[panelId] == nil && panelShellActivityStates[panelId] == .promptIdle
    }

    /// A process or screen match can be transient. Hide the banner while an agent is
    /// present without discarding the interruption.
    func interruptedAgentBannerState(panelId: UUID) -> InterruptedAgentState? {
        guard let state = interruptedAgentPanels[panelId], panelAgentPresence[panelId] == nil else { return nil }
        return state
    }

    func handleInterruptedAgentAction(_ action: AgentInterruptedBannerAction, panelId: UUID) {
        guard let state = interruptedAgentBannerState(panelId: panelId) else { return }
        switch (action, state) {
        case (.resume, .shellAlive):
            guard let terminalPanel = terminalPanel(for: panelId),
                  panelCanTypeAgentResume(panelId: panelId),
                  let line = agentResumeLine(panelId: panelId) else {
                NSSound.beep()
                return
            }
            interruptedAgentPanels.removeValue(forKey: panelId)
            terminalPanel.sendInput(line + "\r")
        case (.resume, .paneDead):
            // The new tab starts in the dead pane's directory, so the line is built for it.
            let directory = panelDirectories[panelId] ?? terminalPanel(for: panelId)?.requestedWorkingDirectory
            guard let paneId = paneId(forPanelId: panelId),
                  let line = agentResumeLine(panelId: panelId, paneDirectory: directory),
                  let resumed = newTerminalSurface(inPane: paneId, focus: true, workingDirectory: directory, initialInput: line + "\n")
            else {
                NSSound.beep()
                return
            }
            BrowseeTrustOrigins.shared.carry(fromDeadPanelId: panelId, toPanelId: resumed.id)
            closeDeadPanel(panelId)
        case (.dismiss, .shellAlive):
            interruptedAgentPanels.removeValue(forKey: panelId)
        case (.dismiss, .paneDead):
            closeDeadPanel(panelId)
        }
    }

    private func closeDeadPanel(_ panelId: UUID) {
        if let owningTabManager {
            owningTabManager.closePanelAfterChildExitedUnconditionally(tab: self, surfaceId: panelId)
        } else {
            interruptedAgentPanels.removeValue(forKey: panelId)
            _ = closePanel(panelId, force: true)
        }
    }
}

/// Top-of-pane bar shown over a terminal whose agent was interrupted. Mounted from
/// `GhosttySurfaceScrollView` (the portal layer), never from a SwiftUI panel container.
struct AgentInterruptedBanner: View {
    let state: InterruptedAgentState
    /// Brand name of the agent that ran in the pane, or nil when it is not known.
    var agentName: String? = nil
    let onAction: (AgentInterruptedBannerAction) -> Void

    /// Brand name for a resume provider id (`AgentResumeTarget.provider`).
    static func agentName(provider: String) -> String? {
        switch provider {
        case "claude-code", "claude": "Claude"
        case "codex": "Codex"
        case "opencode": "OpenCode"
        default: nil
        }
    }

    private var message: String {
        switch state {
        case .shellAlive:
            if let agentName {
                return String(
                    localized: "agentInterrupted.shellAlive.message.named",
                    defaultValue: "\(agentName) stopped unexpectedly."
                )
            }
            return String(localized: "agentInterrupted.shellAlive.message", defaultValue: "The agent stopped unexpectedly.")
        case .paneDead:
            return String(localized: "agentInterrupted.paneDead.message", defaultValue: "This pane's processes were killed.")
        }
    }

    private var dismissTitle: String {
        switch state {
        case .shellAlive:
            return String(localized: "agentInterrupted.dismiss", defaultValue: "Dismiss")
        case .paneDead:
            return String(localized: "agentInterrupted.close", defaultValue: "Close")
        }
    }

    private var dismissAccessibilityLabel: String {
        switch state {
        case .shellAlive:
            return String(localized: "agentInterrupted.dismiss.accessibility", defaultValue: "Dismiss this notice")
        case .paneDead:
            return String(localized: "agentInterrupted.close.accessibility", defaultValue: "Close this pane")
        }
    }

    private var resumeAccessibilityLabel: String {
        if let agentName {
            return String(
                localized: "agentInterrupted.resume.accessibility.named", defaultValue: "Resume the \(agentName) session"
            )
        }
        return String(localized: "agentInterrupted.resume.accessibility", defaultValue: "Resume the agent session")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Button(String(localized: "agentInterrupted.resume", defaultValue: "Resume")) {
                onAction(.resume)
            }
            .accessibilityLabel(resumeAccessibilityLabel)
            Button(dismissTitle) {
                onAction(.dismiss)
            }
            .accessibilityLabel(dismissAccessibilityLabel)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
    }
}
