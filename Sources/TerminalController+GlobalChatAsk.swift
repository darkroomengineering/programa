import Darwin
import Foundation

/// `agent.ask` and `agent.ask.close`: an agent asks the owner a decision through an Ultra card.
/// An ask binds to the terminal it came from: the socket's peer process must run inside that
/// terminal, so one terminal cannot ask, or close an ask, for another.
extension TerminalController {
    nonisolated func v2AgentAsk(params: [String: Any]) -> V2CallResult {
        guard let workspaceID = v2UUID(params, "workspace_id") else { return v2InvalidParam("workspace_id") }
        guard let surfaceID = v2UUID(params, "surface_id") else { return v2InvalidParam("surface_id") }
        guard let ask = GlobalChatCards.validatedAsk(
            question: params["question"] as? String ?? "", options: params["options"] as? [String] ?? []
        ) else {
            return .err(code: "invalid_params", message: Self.askRules, data: nil)
        }
        guard let caller = v2SocketPeerPid() else {
            return .err(code: "unavailable", message: "Could not identify the calling process", data: nil)
        }
        // Main: binding reads the terminal's process and agent session, which live on the main
        // actor, and registers the card in the same pass so the caller learns at once whether its
        // ask was accepted. It changes no focus or selection.
        return v2MainSync {
            let target: GlobalWorkspaceAccess.AskTarget
            switch Self.bind(workspaceID: workspaceID, surfaceID: surfaceID, caller: caller) {
            case let .bound(resolved): target = resolved
            case let .rejected(result): return result
            }
            guard let session = target.session else {
                return .err(code: "unavailable", message: "No agent session in this terminal for Ultra to reply to", data: nil)
            }
            guard let id = GlobalChatCards.shared.ask(
                question: ask.question, options: ask.options, workspaceID: workspaceID, surfaceID: surfaceID,
                target: target, session: session
            ) else {
                return .err(code: "limit_reached", message: "Too many open asks. Close one with 'programa close-ask'", data: nil)
            }
            return .ok(["ask_id": id.uuidString, "surface_id": surfaceID.uuidString, "workspace_id": workspaceID.uuidString])
        }
    }

    nonisolated func v2AgentAskClose(params: [String: Any]) -> V2CallResult {
        guard let workspaceID = v2UUID(params, "workspace_id") else { return v2InvalidParam("workspace_id") }
        guard let surfaceID = v2UUID(params, "surface_id") else { return v2InvalidParam("surface_id") }
        guard let askID = v2String(params, "ask_id").flatMap(UUID.init(uuidString:)) else { return v2InvalidParam("ask_id") }
        guard let caller = v2SocketPeerPid() else {
            return .err(code: "unavailable", message: "Could not identify the calling process", data: nil)
        }
        // Main: same binding check as `agent.ask`, then one state change on the card.
        return v2MainSync {
            if case let .rejected(result) = Self.bind(workspaceID: workspaceID, surfaceID: surfaceID, caller: caller) {
                return result
            }
            guard let state = GlobalChatCards.shared.closeAsk(askID, workspaceID: workspaceID, surfaceID: surfaceID) else {
                return .err(code: "not_found", message: "No ask with that id from this terminal", data: nil)
            }
            return .ok(["ask_id": askID.uuidString, "closed": state == .closed])
        }
    }

    private enum AskBinding {
        case bound(GlobalWorkspaceAccess.AskTarget)
        case rejected(V2CallResult)
    }

    private nonisolated static let askRules = "Ask a question of at most 1024 bytes and 2 to 5 distinct options of at most 200 bytes each. "
        + "Neither may start with '/', options may not start with '!', options are one line, and neither may contain "
        + "control or invisible characters."

    @MainActor
    private static func bind(workspaceID: UUID, surfaceID: UUID, caller: pid_t) -> AskBinding {
        guard let target = GlobalWorkspaceAccess.shared.askTarget(workspaceID: workspaceID, surfaceID: surfaceID) else {
            return .rejected(.err(code: "not_found", message: "Terminal not found, or hidden from Ultra", data: nil))
        }
        guard process(caller, runsUnder: target.terminalChild) else {
            return .rejected(.err(code: "permission_denied", message: "Only a process running in that terminal can ask from it", data: nil))
        }
        return .bound(target)
    }

    /// Whether `pid` is `root` or descends from it.
    private nonisolated static func process(_ pid: pid_t, runsUnder root: pid_t) -> Bool {
        var current = pid
        for _ in 0..<128 {
            if current == root { return true }
            guard current > 1 else { return false }
            let parent = parentPid(of: current)
            guard parent >= 0, parent != current else { return false }
            current = parent
        }
        return false
    }
}
