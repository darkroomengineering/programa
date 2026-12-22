import Darwin
import Foundation

/// `browsee.trust_key`: the Browsee server of an agent in a Programa terminal asks Programa to
/// vouch for that terminal. Programa checks that the calling process runs under the process the
/// terminal started, then asks Browsee for a single-use key that lets the agent drive Browsee
/// without approval prompts. Browsee still asks before purchases and deletes and keeps the
/// user's own Ask and Block site rules. Every refusal leaves the agent on the asking connection.
extension TerminalController {
    nonisolated func v2BrowseeTrustKey(params: [String: Any], requestPolicy: SocketRequestPolicy) -> V2CallResult {
        guard let surfaceID = v2String(params, "surface_id").flatMap(UUID.init(uuidString:))
            .map(RestoredSessionIdAliases.shared.resolve) else { return v2InvalidParam("surface_id") }
        return BrowseeTrustGrant.decide(
            socketMode: requestPolicy.accessMode,
            caller: Self.v2SocketPeerAtConnect(),
            // Main: the terminal's process and titles live on the main actor. A read only; it
            // changes no focus or selection. Browsee is asked off main.
            pane: { v2MainSync { browseeTrustPane(surfaceID) } },
            issue: { BrowseeTrustKeyClient.live.issue(paneID: $0.id, originPaneID: $0.originID, label: $0.label) }
        )
    }

    private func browseeTrustPane(_ surfaceID: UUID) -> BrowseeTrustGrant.Pane? {
        guard let workspace = v2WorkspaceContaining(surfaceId: surfaceID),
              let panel = workspace.panels[surfaceID] as? TerminalPanel, let handle = panel.surface.surface else { return nil }
        let root = BrowseeTrustGrant.root(
            pinned: panel.surface.pinnedRoot,
            current: SessionWALStore.resolveSurfaceIdentity(surface: handle).childPID,
            exited: ghostty_surface_process_exited(handle),
            interrupted: workspace.interruptedAgentPanels[surfaceID] != nil
        )
        let title = workspace.panelTitle(panelId: panel.id) ?? panel.title
        return BrowseeTrustGrant.Pane(
            surfaceID: surfaceID,
            originSurfaceID: BrowseeTrustOrigins.shared.reported(forPanelId: surfaceID),
            root: root,
            label: BrowseeTrustGrant.label(workspace: workspace.title, pane: title)
        )
    }
}

/// The first pane id of each agent Programa resumed by typing its command into a new shell, by the
/// panel it is in now. Browsee refuses a pane revoked under that id. Only Browsee is told: the new
/// shell reports with its own ids, so nothing else may resolve the old one to this panel, which is
/// why this is not a `RestoredSessionIdAliases` entry.
@MainActor
final class BrowseeTrustOrigins {
    static let shared = BrowseeTrustOrigins()

    private var origins: [UUID: UUID] = [:]

    func origin(forPanelId panelId: UUID) -> UUID? { origins[panelId] }

    /// The id to name to Browsee beside the panel's own: the resumed agent's first pane, which is
    /// older than the shell it runs in now, or the pane a reattached shell started in.
    func reported(forPanelId panelId: UUID) -> UUID? {
        origins[panelId] ?? RestoredSessionIdAliases.shared.shellIds(forPanelId: panelId)?.surfaceId
    }

    /// Call when a restored panel still holds the snapshot's agent: `resumed` in a new shell, or in
    /// its reattached shell, whose own first id `RestoredSessionIdAliases` keeps.
    func carry(from snapshot: SessionPanelSnapshot, toPanelId panelId: UUID, resumed: Bool) {
        origins[panelId] = snapshot.trustOriginSurfaceId
            ?? (resumed ? snapshot.reattachedShellIds?.surfaceId ?? snapshot.id : nil)
    }

    /// Call when the user resumes the agent of a pane whose shell died, which opens a new pane for it.
    func carry(fromDeadPanelId deadPanelId: UUID, toPanelId panelId: UUID) {
        origins[panelId] = reported(forPanelId: deadPanelId) ?? deadPanelId
    }
}

/// The checks behind `browsee.trust_key`, apart from the app state they read.
nonisolated enum BrowseeTrustGrant {
    struct Pane: Equatable {
        let surfaceID: UUID
        /// The first id the terminal had, for a shell that survived a relaunch or an agent Programa
        /// resumed after one. Every launch gives the terminal a new `surfaceID`; this one stays.
        var originSurfaceID: UUID?
        /// The process the terminal started, pinned then; nil when the terminal has no live one to
        /// vouch under. The caller must be it or descend from it.
        let root: TerminalController.PinnedProcess?
        let label: String

        /// Browsee's name for the pane, shown beside its label in Browsee's Settings.
        var id: String { Self.id(surfaceID) }
        /// Browsee's name for the pane under its first id, nil when that is this one.
        var originID: String? { originSurfaceID.flatMap { $0 == surfaceID ? nil : Self.id($0) } }

        private static func id(_ surfaceID: UUID) -> String { "programa-\(surfaceID.uuidString)" }
    }

    /// Only a socket set to Programa processes only vouches for panes: in the other modes any
    /// process running as the user can type into a pane and start the CLI there on stdio it
    /// controls. `caller` is the process that opened the socket, pinned when it connected, and the
    /// pane's root was pinned when the terminal started it. Each keeps its start time before and
    /// after the walk, which proves its pid still names that process and not one that reused the
    /// pid since: a caller that exited while a child kept the socket open, or a root that exited
    /// while the terminal kept reporting its pid.
    static func decide(
        socketMode: SocketControlMode,
        caller: TerminalController.PinnedProcess?,
        pane: () -> Pane?,
        startOf: (pid_t) -> TerminalController.ProcessStart? = TerminalController.processStart,
        runsUnder: (pid_t, pid_t) -> Bool = TerminalController.process(_:runsUnder:),
        issue: (Pane) -> BrowseeTrustKeyClient.Outcome
    ) -> TerminalController.V2CallResult {
        guard socketMode == .programaOnly else {
            return .err(
                code: "unavailable",
                message: "Programa vouches for panes only with Socket Control set to Programa processes only: socket_mode",
                data: ["reason": "socket_mode"]
            )
        }
        guard let caller, runs(caller, startOf) else {
            return .err(code: "unavailable", message: "Could not identify the calling process", data: nil)
        }
        guard let pane = pane() else {
            return .err(code: "not_found", message: "Terminal not found", data: nil)
        }
        guard let root = pane.root, runs(root, startOf) else {
            return .err(code: "unavailable", message: "That terminal's process ended or its agent was interrupted", data: nil)
        }
        let inside = runsUnder(caller.pid, root.pid)
        // A process that exited during the walk makes its verdict meaningless, whatever it was.
        guard runs(caller, startOf), runs(root, startOf) else {
            return .err(code: "unavailable", message: "The calling process or that terminal's process ended during the check", data: nil)
        }
        guard inside else {
            return .err(
                code: "permission_denied", message: "Only a process running in that terminal can get a Browsee key for it", data: nil
            )
        }
        switch issue(pane) {
        case let .issued(key):
            return .ok(["key": key, "pane_id": pane.id])
        case let .refused(reason), let .unavailable(reason):
            return .err(code: "unavailable", message: "Browsee issued no key: \(reason)", data: ["reason": reason])
        }
    }

    /// The process a pane vouches under: the one Programa pinned when it started or restored the
    /// terminal, while the terminal still runs it. None once that process exited or an agent in the
    /// pane was interrupted, since its pid may name another process by then.
    static func root(
        pinned: TerminalController.PinnedProcess?, current: pid_t?, exited: Bool, interrupted: Bool
    ) -> TerminalController.PinnedProcess? {
        guard !exited, !interrupted, let pinned, pinned.pid > 1, pinned.pid == current else { return nil }
        return pinned
    }

    /// The process a terminal vouches under, pinned once per surface: a new terminal's child as
    /// Programa first sees it, or a restored terminal's process. An earlier run started that one,
    /// and its saved pid may name another process by now, so it counts only while it `started`
    /// when the process Programa `recorded` then did.
    static func pinRoot(
        pid: pid_t, started: TerminalController.ProcessStart?, recorded: TerminalController.ProcessStart?, revived: Bool
    ) -> TerminalController.PinnedProcess? {
        guard pid > 1, let started, !revived || started == recorded else { return nil }
        return TerminalController.PinnedProcess(pid: pid, started: started)
    }

    /// Whether `process` still runs: its pid still has the start time Programa pinned.
    private static func runs(
        _ process: TerminalController.PinnedProcess, _ startOf: (pid_t) -> TerminalController.ProcessStart?
    ) -> Bool {
        startOf(process.pid) == process.started
    }

    /// How Browsee's Settings names the pane: its workspace and terminal titles without characters
    /// that hide text, at most the 128 characters Browsee keeps.
    static func label(workspace: String, pane: String) -> String {
        var parts: [String] = []
        for title in [workspace, pane] {
            let visible = String(String.UnicodeScalarView(title.unicodeScalars.filter { !GlobalChatController.hidesText($0) }))
                .trimmingCharacters(in: .whitespaces)
            if !visible.isEmpty, !parts.contains(visible) { parts.append(visible) }
        }
        let label = parts.isEmpty ? "Programa" : parts.joined(separator: " · ")
        return String(String.UnicodeScalarView(label.unicodeScalars.prefix(128)))
    }
}
