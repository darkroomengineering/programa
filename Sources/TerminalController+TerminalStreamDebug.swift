// debug.terminal_stream.* handlers: attach, read and detach a terminal's raw output journal
// (`TerminalStreamHub`), open, receive, allow, input and close a stream that has this process
// for a phone (`TerminalStreamLoopback`), and view a terminal the way a phone without a stream does.
// DEBUG-only; nothing reaches them in release builds.
import Foundation

extension TerminalController {
#if DEBUG
    nonisolated private static let terminalStreamDebugDefaultReadBytes = 64 * 1024
    nonisolated private static let terminalStreamDebugHolder = UUID()

    /// Runs on the main actor: resolving the surface reads `TabManager` and `Workspace` state, and
    /// `TerminalStreamHub` installs the ring on the main actor so only one thread ever installs.
    nonisolated func v2DebugTerminalStreamAttach(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            let surfaceId: UUID
            switch v2DebugTerminalStreamTarget(params: params) {
            case .failed(let error): return error
            case .resolved(let id): surfaceId = id
            }
            guard let journal = TerminalStreamHub.shared.attach(surfaceID: surfaceId, holder: Self.terminalStreamDebugHolder) else {
                return .err(code: "unavailable", message: "Terminal output tap is not registered", data: ["surface_id": surfaceId.uuidString])
            }
            let window = journal.window()
            return .ok([
                "surface_id": surfaceId.uuidString,
                "epoch": journal.epoch.uuidString,
                "start": journal.startOffset,
                "oldest": window.oldest,
                "end": window.end,
            ])
        }
    }

    /// Off the main actor: the journal is a lock-free ring and the hub's lookup takes its own lock.
    nonisolated func v2DebugTerminalStreamRead(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2CachedUUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }
        guard let offset = v2Int(params, "offset"), offset >= 0 else {
            return .err(code: "invalid_params", message: "offset must be a non-negative integer", data: nil)
        }
        let maxBytes = v2Int(params, "max") ?? Self.terminalStreamDebugDefaultReadBytes
        guard (1...TerminalStreamHub.ringCapacityBytes).contains(maxBytes) else {
            return .err(code: "invalid_params", message: "max must be between 1 and \(TerminalStreamHub.ringCapacityBytes)", data: nil)
        }
        guard let journal = TerminalStreamHub.shared.journal(for: surfaceId) else {
            return .err(code: "not_found", message: "No terminal stream attached", data: ["surface_id": surfaceId.uuidString])
        }
        let result = journal.read(from: UInt64(offset), max: maxBytes)
        // Sampled after the read, so `end` is never behind `next`.
        let window = journal.window()
        var payload: [String: Any] = [
            "epoch": journal.epoch.uuidString,
            "base64": "",
            "next": offset,
            "oldest": window.oldest,
            "end": window.end,
            "overrun": false,
        ]
        switch result {
        case .bytes(let data, let next):
            payload["base64"] = data.base64EncodedString()
            payload["next"] = next
        case .caughtUp:
            break
        case .overrun(let oldest, let end):
            payload["overrun"] = true
            payload["oldest"] = oldest
            payload["end"] = end
        }
        return .ok(payload)
    }

    /// Runs on the main actor for the same reason as attach.
    nonisolated func v2DebugTerminalStreamDetach(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            let surfaceId: UUID
            switch v2DebugTerminalStreamTarget(params: params) {
            case .failed(let error): return error
            case .resolved(let id): surfaceId = id
            }
            let journal = TerminalStreamHub.shared.journal(for: surfaceId)
            TerminalStreamHub.shared.detach(surfaceID: surfaceId, holder: Self.terminalStreamDebugHolder)
            let end = journal?.window().end
            return .ok(["surface_id": surfaceId.uuidString, "end": v2OrNull(end)])
        }
    }

    /// Runs on the main actor: resolving the surface reads `TabManager` and `Workspace` state.
    nonisolated func v2DebugTerminalStreamOpen(params: [String: Any]) -> V2CallResult {
        var resume: TerminalStreamResume?
        if params["resume_epoch"] != nil || params["resume_offset"] != nil {
            guard let epoch = v2String(params, "resume_epoch").flatMap(UUID.init(uuidString:)),
                  let offset = v2Int(params, "resume_offset"), offset >= 0 else {
                return .err(code: "invalid_params", message: "resume needs a resume_epoch UUID and a non-negative resume_offset", data: nil)
            }
            resume = TerminalStreamResume(epoch: epoch, offset: UInt64(offset))
        }
        return v2MainSync {
            switch v2DebugTerminalStreamPanel(params: params) {
            case .failed(let error): return error
            case .resolved(let (workspace, surfaceId)):
                let stream = TerminalStreamLoopback(workspaceID: workspace.id, surfaceID: surfaceId, resume: resume)
                return .ok(["stream_id": stream.id.uuidString, "surface_id": surfaceId.uuidString])
            }
        }
    }

    /// Takes the bytes off the main actor. Only the snapshot timings are read on it.
    nonisolated func v2DebugTerminalStreamReceive(params: [String: Any]) -> V2CallResult {
        let maxBytes = v2Int(params, "max") ?? Self.terminalStreamDebugDefaultReadBytes
        guard (1...TerminalStreamHub.ringCapacityBytes).contains(maxBytes) else {
            return .err(code: "invalid_params", message: "max must be between 1 and \(TerminalStreamHub.ringCapacityBytes)", data: nil)
        }
        return v2DebugWithTerminalStream(params: params) { stream in
            let (bytes, status) = stream.read(max: maxBytes)
            let snapshots = v2MainSync { stream.snapshots }
            return .ok([
                "base64": bytes.base64EncodedString(),
                "status": status.rawValue,
                "snapshot_ms": snapshots.milliseconds,
                "snapshot_bytes": snapshots.bytes,
            ])
        }
    }

    /// Runs on the main actor, where the send loop reads the permission.
    nonisolated func v2DebugTerminalStreamAllow(params: [String: Any]) -> V2CallResult {
        guard let allowed = v2Bool(params, "allowed") else {
            return .err(code: "invalid_params", message: "Missing or invalid allowed", data: nil)
        }
        return v2DebugWithTerminalStream(params: params) { stream in
            v2MainSync { stream.setAllowed(allowed) }
            return .ok(["allowed": allowed])
        }
    }

    /// Types text the way a phone's request does. Runs on the main actor, like every terminal input.
    nonisolated func v2DebugTerminalStreamInput(params: [String: Any]) -> V2CallResult {
        guard let text = v2RawString(params, "text"), !text.isEmpty else {
            return .err(code: "invalid_params", message: "Missing text", data: nil)
        }
        return v2MainSync {
            switch v2DebugTerminalStreamPanel(params: params) {
            case .failed(let error): return error
            case .resolved(let (workspace, surfaceId)):
                let delivered = GlobalWorkspaceAccess.shared.deliver(
                    .text(text), id: UUID(), workspaceID: workspace.id, surfaceID: surfaceId
                )
                return .ok(["delivered": delivered])
            }
        }
    }

    /// What the phone's live view and preview get for a terminal. Runs on the main actor, like both.
    nonisolated func v2DebugTerminalStreamView(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            switch v2DebugTerminalStreamPanel(params: params) {
            case .failed(let error): return error
            case .resolved(let (workspace, surfaceId)):
                let access = GlobalWorkspaceAccess.shared
                let live: (state: String, text: String?) = switch access.liveScreen(workspaceID: workspace.id, surfaceID: surfaceId) {
                case let .screen(screen): ("screen", screen.text)
                case .heartbeat: ("heartbeat", nil)
                case let .end(reason): (reason.rawValue, nil)
                }
                let preview = access.terminal(workspaceID: workspace.id, surfaceID: surfaceId)?.text
                return .ok([
                    "live": live.state,
                    "live_text": v2OrNull(live.text),
                    "preview_text": v2OrNull(preview),
                    "locked": access.isShowingAuthPrompt(workspaceID: workspace.id, surfaceID: surfaceId),
                ])
            }
        }
    }

    nonisolated func v2DebugTerminalStreamClose(params: [String: Any]) -> V2CallResult {
        v2DebugWithTerminalStream(params: params) { stream in
            Task { await stream.close() }
            return .ok(["stream_id": stream.id.uuidString])
        }
    }

    nonisolated private func v2DebugWithTerminalStream(
        params: [String: Any], _ body: (TerminalStreamLoopback) -> V2CallResult
    ) -> V2CallResult {
        guard let id = v2String(params, "stream_id").flatMap(UUID.init(uuidString:)) else {
            return .err(code: "invalid_params", message: "Missing or invalid stream_id", data: nil)
        }
        guard let stream = TerminalStreamLoopback.find(id) else {
            return .err(code: "not_found", message: "No such terminal stream", data: ["stream_id": id.uuidString])
        }
        return body(stream)
    }

    private func v2DebugTerminalStreamTarget(params: [String: Any]) -> V2Resolution<UUID> {
        switch v2DebugTerminalStreamPanel(params: params) {
        case .failed(let error): return .failed(error)
        case .resolved(let target): return .resolved(target.1)
        }
    }

    private func v2DebugTerminalStreamPanel(params: [String: Any]) -> V2Resolution<(Workspace, UUID)> {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .failed(.err(code: "unavailable", message: "TabManager not available", data: nil))
        }
        switch v2ResolveTerminalTarget(params: params, tabManager: tabManager) {
        case .failed(let error): return .failed(error)
        case .resolved(let target): return .resolved((target.0, target.1))
        }
    }
#endif
}
