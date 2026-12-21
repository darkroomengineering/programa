import Darwin
import Foundation

/// `browsee.trust_key`: the Browsee server of an agent in a Programa terminal asks Programa to
/// vouch for that terminal. Programa checks that the calling process runs in it, the same check
/// as `agent.ask`, then asks Browsee for a single-use key that lets the agent drive Browsee
/// without approval prompts. Browsee still asks before purchases and deletes and keeps the
/// user's own Ask and Block site rules. Every refusal leaves the agent on the asking connection.
extension TerminalController {
    nonisolated func v2BrowseeTrustKey(params: [String: Any]) -> V2CallResult {
        guard let surfaceID = v2String(params, "surface_id").flatMap(UUID.init(uuidString:))
            .map(RestoredSessionIdAliases.shared.resolve) else { return v2InvalidParam("surface_id") }
        return BrowseeTrustGrant.decide(
            caller: Self.v2SocketPeerAtConnect(),
            // Main: the terminal's process and titles live on the main actor. A read only; it
            // changes no focus or selection. Browsee is asked off main.
            pane: { v2MainSync { browseeTrustPane(surfaceID) } },
            issue: { BrowseeTrustKeyClient.live.issue(paneID: $0.id, label: $0.label) }
        )
    }

    private func browseeTrustPane(_ surfaceID: UUID) -> BrowseeTrustGrant.Pane? {
        guard let workspace = v2WorkspaceContaining(surfaceId: surfaceID),
              let panel = workspace.panels[surfaceID] as? TerminalPanel, let handle = panel.surface.surface,
              let root = SessionWALStore.resolveSurfaceIdentity(surface: handle).childPID, root > 1 else { return nil }
        let title = workspace.panelTitle(panelId: panel.id) ?? panel.title
        return BrowseeTrustGrant.Pane(
            surfaceID: surfaceID, root: root, label: BrowseeTrustGrant.label(workspace: workspace.title, pane: title)
        )
    }
}

/// The checks behind `browsee.trust_key`, apart from the app state they read.
nonisolated enum BrowseeTrustGrant {
    struct Pane: Equatable {
        let surfaceID: UUID
        /// The process the terminal started. The caller must be it or descend from it.
        let root: pid_t
        let label: String

        /// Browsee's name for the pane, shown beside its label in Browsee's Settings.
        var id: String { "programa-\(surfaceID.uuidString)" }
    }

    /// `caller` is the process that opened the socket, with its start time when it connected. The
    /// same start time before and after the walk proves its pid still names that process, not one
    /// that reused the pid since, perhaps in the pane, while a child kept the socket open.
    static func decide(
        caller: TerminalController.SocketPeer?,
        pane: () -> Pane?,
        startOf: (pid_t) -> TerminalController.ProcessStart? = TerminalController.processStart,
        runsUnder: (pid_t, pid_t) -> Bool = TerminalController.process(_:runsUnder:),
        issue: (Pane) -> BrowseeTrustKeyClient.Outcome
    ) -> TerminalController.V2CallResult {
        guard let caller, startOf(caller.pid) == caller.started else {
            return .err(code: "unavailable", message: "Could not identify the calling process", data: nil)
        }
        guard let pane = pane() else {
            return .err(code: "not_found", message: "Terminal not found", data: nil)
        }
        guard runsUnder(caller.pid, pane.root), startOf(caller.pid) == caller.started else {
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
