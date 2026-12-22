import Foundation

extension TerminalController {
    /// Main: reads and changes the sidebar's nesting on the live workspaces. Changes no focus or selection.
    nonisolated func v2WorkspaceSetParent(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let workspaceId = v2UUID(params, "workspace_id") else { return v2InvalidParam("workspace_id") }
            let parentId: UUID?
            if params["parent_workspace_id"] is NSNull {
                parentId = nil
            } else {
                guard let requested = v2UUID(params, "parent_workspace_id") else {
                    return v2InvalidParam("parent_workspace_id")
                }
                parentId = requested
            }
            guard let tabManager = v2ResolveTabManager(params: ["workspace_id": workspaceId.uuidString]) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }

            func refused(_ message: String) -> V2CallResult { .err(code: "invalid_params", message: message, data: nil) }
            do throws(MissionGroupError) {
                try tabManager.setMissionParent(of: workspaceId, to: parentId)
            } catch {
                switch error {
                case .workspaceNotFound:
                    return .err(code: "not_found", message: "Workspace not found", data: [
                        "workspace_id": workspaceId.uuidString,
                    ])
                case .parentNotFound:
                    if let parentId, AppDelegate.shared?.tabManagerFor(tabId: parentId) != nil {
                        return refused("Both workspaces must be in the same window")
                    }
                    return .err(code: "not_found", message: "Parent workspace not found", data: [
                        "parent_workspace_id": v2OrNull(parentId?.uuidString),
                    ])
                case .ownParent: return refused("A workspace cannot be its own parent")
                case .parentIsNested: return refused("The parent workspace is itself nested under another workspace")
                case .hasChildren: return refused("The workspace has nested workspaces of its own")
                case .nestedAsWorktree: return refused("The workspace is already nested as a worktree")
                case .nestedAsHelper: return refused("The workspace is already nested as an agent helper")
                }
            }
            return .ok([
                "ok": true,
                "workspace_id": workspaceId.uuidString,
                "parent_workspace_id": v2OrNull(parentId?.uuidString),
            ])
        }
    }
}
