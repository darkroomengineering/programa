// debug.terminal_stream.* handlers: attach, read and detach a terminal's raw output journal
// (`TerminalStreamHub`). DEBUG-only; nothing reaches them in release builds.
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

    private func v2DebugTerminalStreamTarget(params: [String: Any]) -> V2Resolution<UUID> {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .failed(.err(code: "unavailable", message: "TabManager not available", data: nil))
        }
        switch v2ResolveTerminalTarget(params: params, tabManager: tabManager) {
        case .failed(let error): return .failed(error)
        case .resolved(let target): return .resolved(target.1)
        }
    }
#endif
}
