// notification.* command handlers.
import AppKit
import Carbon.HIToolbox
import Foundation
import Bonsplit

extension TerminalController {
    // MARK: - V2 Notification Methods

    /// Appends the panel's custom title (if set) to a hook-supplied notification title, e.g.
    /// "Waiting for input" -> "Waiting for input — my custom title". Falls back to the plain
    /// title when there's no surface to resolve or no custom title is set.
    static func v2ResolveNotificationTitle(title: String, workspace: Workspace, surfaceId: UUID?) -> String {
        guard let surfaceId,
              let custom = workspace.panelCustomTitles[surfaceId]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !custom.isEmpty else {
            return title
        }
        return "\(title) — \(custom)"
    }

    nonisolated func v2NotificationCreate(params: [String: Any]) -> V2CallResult {
        let explicitSurfaceId: UUID?
        switch v2TargetSurfaceId(params, fallback: nil) {
        case .failed(let error): return error
        case .resolved(let id): explicitSurfaceId = id
        }
        if let limitError = v2TextLimitError(params, Self.v2NotificationTextLimits) { return limitError }
        let title = (params["title"] as? String) ?? Self.v2DefaultNotificationTitle
        let subtitle = (params["subtitle"] as? String) ?? ""
        let body = (params["body"] as? String) ?? ""

        return v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }
            // A surface_id that was passed but does not resolve must not retarget the focused surface.
            if let explicitSurfaceId, ws.panels[explicitSurfaceId] == nil {
                return .err(
                    code: "not_found",
                    message: "Surface not found",
                    data: ["surface_id": v2OrNull(v2String(params, "surface_id"))]
                )
            }
            let surfaceId = explicitSurfaceId ?? ws.focusedPanelId
            let resolvedTitle = TerminalController.v2ResolveNotificationTitle(title: title, workspace: ws, surfaceId: surfaceId)
            TerminalNotificationStore.shared.addNotification(
                tabId: ws.id,
                surfaceId: surfaceId,
                title: resolvedTitle,
                subtitle: subtitle,
                body: body
            )
            return .ok(["workspace_id": ws.id.uuidString, "surface_id": v2OrNull(surfaceId?.uuidString)])
        }
    }

    nonisolated func v2NotificationCreateForSurface(params: [String: Any]) -> V2CallResult {
        let surfaceId = v2UUID(params, "surface_id")
        if let limitError = v2TextLimitError(params, Self.v2NotificationTextLimits) { return limitError }
        let title = (params["title"] as? String) ?? Self.v2DefaultNotificationTitle
        let subtitle = (params["subtitle"] as? String) ?? ""
        let body = (params["body"] as? String) ?? ""

        return v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let surfaceId else {
                return v2InvalidParam("surface_id")
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }
            guard ws.panels[surfaceId] != nil else {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
            }
            let resolvedTitle = TerminalController.v2ResolveNotificationTitle(title: title, workspace: ws, surfaceId: surfaceId)
            TerminalNotificationStore.shared.addNotification(
                tabId: ws.id,
                surfaceId: surfaceId,
                title: resolvedTitle,
                subtitle: subtitle,
                body: body
            )
            return .ok(["workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: surfaceId), "window_id": v2OrNull(v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(tabManager: tabManager))])
        }
    }

    nonisolated func v2NotificationCreateForTarget(params: [String: Any]) -> V2CallResult {
        let wsId = v2UUID(params, "workspace_id")
        let surfaceId = v2UUID(params, "surface_id")
        if let limitError = v2TextLimitError(params, Self.v2NotificationTextLimits) { return limitError }
        let title = (params["title"] as? String) ?? Self.v2DefaultNotificationTitle
        let subtitle = (params["subtitle"] as? String) ?? ""
        let body = (params["body"] as? String) ?? ""

        return v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let wsId else {
                return v2InvalidParam("workspace_id")
            }
            guard let surfaceId else {
                return v2InvalidParam("surface_id")
            }
            guard let ws = tabManager.tabs.first(where: { $0.id == wsId }) else {
                return .err(code: "not_found", message: "Workspace not found", data: ["workspace_id": wsId.uuidString])
            }
            guard ws.panels[surfaceId] != nil else {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
            }
            let resolvedTitle = TerminalController.v2ResolveNotificationTitle(title: title, workspace: ws, surfaceId: surfaceId)
            TerminalNotificationStore.shared.addNotification(
                tabId: ws.id,
                surfaceId: surfaceId,
                title: resolvedTitle,
                subtitle: subtitle,
                body: body
            )
            return .ok(["workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: surfaceId), "window_id": v2OrNull(v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(tabManager: tabManager))])
        }
    }

    nonisolated func v2NotificationList() -> [String: Any] {
        let items: [[String: Any]] = v2MainSync {
            // Browsee authorizes its chat titles for Programa's own list, not for every socket client (agents in
            // Programa terminals can call this), so only terminal notifications are listed.
            TerminalNotificationStore.shared.notifications.compactMap { n -> [String: Any]? in
                guard let tabId = n.tabId else { return nil }
                return [
                    "id": n.id.uuidString,
                    "workspace_id": tabId.uuidString,
                    "surface_id": v2OrNull(n.surfaceId?.uuidString),
                    "is_read": n.isRead,
                    "title": n.title,
                    "subtitle": n.subtitle,
                    "body": n.body
                ]
            }
        }
        return ["notifications": items]
    }

    /// With a `workspace_id`, scopes the clear to that workspace's notifications only;
    /// without one, clears all notifications globally.
    nonisolated func v2NotificationClear(params: [String: Any]) -> V2CallResult {
        let workspaceId = v2UUID(params, "workspace_id")
        if v2HasNonNullParam(params, "workspace_id"), workspaceId == nil {
            return v2InvalidParam("workspace_id")
        }
        if let workspaceId {
            v2MainSync {
                TerminalNotificationStore.shared.clearNotifications(forTabId: workspaceId)
            }
            return .ok(["workspace_id": workspaceId.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId)])
        }
        v2MainSync {
            TerminalNotificationStore.shared.clearAll()
        }
        return .ok([:])
    }
}
