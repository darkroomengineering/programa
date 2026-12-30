// surface.* command handlers.
import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import Bonsplit

extension TerminalController {
    func v2MarkdownOpen(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let rawPath = v2String(params, "path") else {
            return .err(code: "invalid_params", message: "Missing 'path' parameter", data: nil)
        }

        // Resolve the path (expand ~ and standardize)
        let expandedPath = NSString(string: rawPath).expandingTildeInPath
        let filePath = NSString(string: expandedPath).standardizingPath

        // Reject paths that aren't absolute after resolution
        guard filePath.hasPrefix("/") else {
            return .err(code: "invalid_params", message: "Path must be absolute: \(filePath)", data: ["path": filePath])
        }

        // Validate the file exists and is a regular file (not a directory)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: filePath, isDirectory: &isDir) else {
            return .err(code: "not_found", message: "File not found: \(filePath)", data: ["path": filePath])
        }
        guard !isDir.boolValue else {
            return .err(code: "invalid_params", message: "Path is a directory, not a file: \(filePath)", data: ["path": filePath])
        }
        // Devices and FIFOs (/dev/zero, a named pipe) would block or never end the read.
        let resolvedURL = URL(fileURLWithPath: filePath).resolvingSymlinksInPath()
        guard (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
            return .err(code: "invalid_params", message: "Path is not a regular file: \(filePath)", data: ["path": filePath])
        }
        guard FileManager.default.isReadableFile(atPath: filePath) else {
            return .err(code: "permission_denied", message: "File not readable: \(filePath)", data: ["path": filePath])
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to create markdown panel", data: nil)
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            v2MaybeFocusWindow(for: tabManager)
            v2MaybeSelectWorkspace(tabManager, workspace: ws)

            let sourceTarget = v2TargetSurfaceId(params, fallback: ws.focusedPanelId)
            if case .failed(let error) = sourceTarget {
                result = error
                return
            }
            guard case .resolved(let sourceSurfaceId?) = sourceTarget else {
                result = .err(code: "not_found", message: "No focused surface to split", data: nil)
                return
            }
            guard ws.panels[sourceSurfaceId] != nil else {
                result = .err(code: "not_found", message: "Source surface not found", data: ["surface_id": sourceSurfaceId.uuidString])
                return
            }

            let sourcePaneUUID = ws.paneId(forPanelId: sourceSurfaceId)?.id

            let directionStr = v2String(params, "direction") ?? "right"
            guard let direction = parseSplitDirection(directionStr) else {
                result = .err(code: "invalid_params", message: "Invalid direction '\(directionStr)' (left|right|up|down)", data: nil)
                return
            }
            let orientation: SplitOrientation = direction.isHorizontal ? .horizontal : .vertical
            let insertFirst = (direction == .left || direction == .up)

            let createdPanel = ws.newMarkdownSplit(
                from: sourceSurfaceId,
                orientation: orientation,
                insertFirst: insertFirst,
                filePath: filePath,
                focus: v2FocusAllowed()
            )

            guard let markdownPanelId = createdPanel?.id else {
                result = .err(code: "internal_error", message: "Failed to create markdown panel", data: nil)
                return
            }

            let targetPaneUUID = ws.paneId(forPanelId: markdownPanelId)?.id
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": v2OrNull(targetPaneUUID?.uuidString),
                "pane_ref": v2Ref(kind: .pane, uuid: targetPaneUUID),
                "surface_id": markdownPanelId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: markdownPanelId),
                "source_surface_id": sourceSurfaceId.uuidString,
                "source_surface_ref": v2Ref(kind: .surface, uuid: sourceSurfaceId),
                "source_pane_id": v2OrNull(sourcePaneUUID?.uuidString),
                "source_pane_ref": v2Ref(kind: .pane, uuid: sourcePaneUUID),
                "target_pane_id": v2OrNull(targetPaneUUID?.uuidString),
                "target_pane_ref": v2Ref(kind: .pane, uuid: targetPaneUUID),
                "path": filePath
            ])
        }
        return result
    }

    /// `asset.open` and its alias `model.open`: an image or 3D model in an asset panel split
    /// beside the source surface.
    func v2AssetOpen(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let rawPath = v2String(params, "path") else {
            return .err(code: "invalid_params", message: "Missing 'path' parameter", data: nil)
        }

        let expandedPath = NSString(string: rawPath).expandingTildeInPath
        let filePath = NSString(string: expandedPath).standardizingPath

        guard filePath.hasPrefix("/") else {
            return .err(code: "invalid_params", message: "Path must be absolute: \(filePath)", data: ["path": filePath])
        }
        guard AssetFileFormat(filePath: filePath) != nil else {
            let supported = PanelFileKind.dottedList(PanelFileKind.imageExtensions.union(PanelFileKind.modelExtensions))
            return .err(
                code: "invalid_params",
                message: "Unsupported asset format (use \(supported)): \(filePath)",
                data: ["path": filePath]
            )
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: filePath, isDirectory: &isDir) else {
            return .err(code: "not_found", message: "File not found: \(filePath)", data: ["path": filePath])
        }
        guard !isDir.boolValue else {
            return .err(code: "invalid_params", message: "Path is a directory, not a file: \(filePath)", data: ["path": filePath])
        }
        let resolvedURL = URL(fileURLWithPath: filePath).resolvingSymlinksInPath()
        guard (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
            return .err(code: "invalid_params", message: "Path is not a regular file: \(filePath)", data: ["path": filePath])
        }
        guard FileManager.default.isReadableFile(atPath: filePath) else {
            return .err(code: "permission_denied", message: "File not readable: \(filePath)", data: ["path": filePath])
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to create asset panel", data: nil)
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            v2MaybeFocusWindow(for: tabManager)
            v2MaybeSelectWorkspace(tabManager, workspace: ws)

            let sourceTarget = v2TargetSurfaceId(params, fallback: ws.focusedPanelId)
            if case .failed(let error) = sourceTarget {
                result = error
                return
            }
            guard case .resolved(let sourceSurfaceId?) = sourceTarget else {
                result = .err(code: "not_found", message: "No focused surface to split", data: nil)
                return
            }
            guard ws.panels[sourceSurfaceId] != nil else {
                result = .err(code: "not_found", message: "Source surface not found", data: ["surface_id": sourceSurfaceId.uuidString])
                return
            }

            let sourcePaneUUID = ws.paneId(forPanelId: sourceSurfaceId)?.id

            let directionStr = v2String(params, "direction") ?? "right"
            guard let direction = parseSplitDirection(directionStr) else {
                result = .err(code: "invalid_params", message: "Invalid direction '\(directionStr)' (left|right|up|down)", data: nil)
                return
            }
            let orientation: SplitOrientation = direction.isHorizontal ? .horizontal : .vertical
            let insertFirst = (direction == .left || direction == .up)

            let createdPanel = ws.newAssetSplit(
                from: sourceSurfaceId,
                orientation: orientation,
                insertFirst: insertFirst,
                filePath: filePath,
                focus: v2FocusAllowed()
            )

            guard let assetPanelId = createdPanel?.id else {
                result = .err(code: "internal_error", message: "Failed to create asset panel", data: nil)
                return
            }

            let targetPaneUUID = ws.paneId(forPanelId: assetPanelId)?.id
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": v2OrNull(targetPaneUUID?.uuidString),
                "pane_ref": v2Ref(kind: .pane, uuid: targetPaneUUID),
                "surface_id": assetPanelId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: assetPanelId),
                "source_surface_id": sourceSurfaceId.uuidString,
                "source_surface_ref": v2Ref(kind: .surface, uuid: sourceSurfaceId),
                "source_pane_id": v2OrNull(sourcePaneUUID?.uuidString),
                "source_pane_ref": v2Ref(kind: .pane, uuid: sourcePaneUUID),
                "target_pane_id": v2OrNull(targetPaneUUID?.uuidString),
                "target_pane_ref": v2Ref(kind: .pane, uuid: targetPaneUUID),
                "path": filePath
            ])
        }
        return result
    }

    nonisolated func v2SurfaceList(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }

            // Map panel_id -> pane_id and index/selection within that pane.
            var paneByPanelId: [UUID: UUID] = [:]
            var indexInPaneByPanelId: [UUID: Int] = [:]
            var selectedInPaneByPanelId: [UUID: Bool] = [:]
            for paneId in ws.bonsplitController.allPaneIds {
                let tabs = ws.bonsplitController.tabs(inPane: paneId)
                let selected = ws.bonsplitController.selectedTab(inPane: paneId)
                for (idx, tab) in tabs.enumerated() {
                    guard let panelId = ws.panelIdFromSurfaceId(tab.id) else { continue }
                    paneByPanelId[panelId] = paneId.id
                    indexInPaneByPanelId[panelId] = idx
                    selectedInPaneByPanelId[panelId] = (tab.id == selected?.id)
                }
            }

            let focusedSurfaceId = ws.focusedPanelId
            let panels = orderedPanels(in: ws)
            let surfaces: [[String: Any]] = panels.enumerated().map { index, panel in
                let paneUUID = paneByPanelId[panel.id]
                let item: [String: Any] = [
                    "id": panel.id.uuidString,
                    "ref": v2Ref(kind: .surface, uuid: panel.id),
                    "index": index,
                    "type": panel.panelType.rawValue,
                    "title": ws.panelTitle(panelId: panel.id) ?? panel.displayTitle,
                    "focused": panel.id == focusedSurfaceId,
                    "pane_id": v2OrNull(paneUUID?.uuidString),
                    "pane_ref": v2Ref(kind: .pane, uuid: paneUUID),
                    "index_in_pane": v2OrNull(indexInPaneByPanelId[panel.id]),
                    "selected_in_pane": v2OrNull(selectedInPaneByPanelId[panel.id]),
                    "agent_state": v2OrNull(ws.panelAgentStates[panel.id]?.rawValue),
                    "agent_state_source": v2OrNull(ws.panelAgentStateSources[panel.id]?.rawValue),
                    "program_status": ws.programStatusWire(panelId: panel.id)
                ]
                return item
            }

            var payload: [String: Any] = [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surfaces": surfaces
            ]
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            payload["window_id"] = v2OrNull(windowId?.uuidString)
            payload["window_ref"] = v2Ref(kind: .window, uuid: windowId)
            return .ok(payload)
        }
    }

    nonisolated func v2SurfaceCurrent(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }

            // Focus can be transiently nil during startup/reparenting; fall back to first
            // ordered panel so callers always get a usable current surface.
            let surfaceId = ws.focusedPanelId ?? orderedPanels(in: ws).first?.id
            let paneId = surfaceId.flatMap { ws.paneId(forPanelId: $0)?.id }
            let windowId = v2ResolveWindowId(tabManager: tabManager)

            return .ok([
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": v2OrNull(paneId?.uuidString),
                "pane_ref": v2Ref(kind: .pane, uuid: paneId),
                "surface_id": v2OrNull(surfaceId?.uuidString),
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "surface_type": v2OrNull(surfaceId.flatMap { ws.panels[$0]?.panelType.rawValue })
            ])
        }
    }

    nonisolated func v2SurfaceFocus(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let surfaceId = v2UUID(params, "surface_id") else {
                return v2InvalidParam("surface_id")
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }
            // Validate before raising the window or switching workspace (no side effects on error).
            guard ws.panels[surfaceId] != nil else {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
            }

            if let windowId = v2ResolveWindowId(tabManager: tabManager) {
                _ = AppDelegate.shared?.focusMainWindow(windowId: windowId)
                setActiveTabManager(tabManager)
            }

            // Make sure the workspace is selected so focus effects apply to the visible UI.
            if tabManager.selectedTabId != ws.id {
                tabManager.selectWorkspace(ws)
            }

            ws.focusPanel(surfaceId)
            return .ok(["workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: surfaceId), "window_id": v2OrNull(v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(tabManager: tabManager))])
        }
    }

    nonisolated func v2SurfaceSplit(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let directionStr = v2String(params, "direction"),
                  let direction = parseSplitDirection(directionStr) else {
                return v2InvalidParam("direction (left|right|up|down)")
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }
            let requestedSurfaceId: UUID? = v2UUID(params, "surface_id")
            // An explicit surface_id that no longer resolves (e.g. a closed teammate pane) is an
            // error: splitting whatever the user has focused instead would land in the wrong place.
            if v2HasNonNullParam(params, "surface_id"), requestedSurfaceId.map({ ws.panels[$0] == nil }) ?? true {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": v2OrNull(v2String(params, "surface_id"))])
            }
            // No surface_id (e.g. a CLI call outside a Programa terminal): split the focused surface.
            guard let targetSurfaceId = requestedSurfaceId ?? ws.focusedPanelId, ws.panels[targetSurfaceId] != nil else {
                return .err(code: "not_found", message: "No focused surface", data: nil)
            }
            if let limitError = v2PaneLimitError(for: ws) {
                return limitError
            }

            v2MaybeFocusWindow(for: tabManager)
            v2MaybeSelectWorkspace(tabManager, workspace: ws)

            let focus = v2FocusAllowed(requested: v2Bool(params, "focus") ?? true)
            if let newId = tabManager.newSplit(tabId: ws.id, surfaceId: targetSurfaceId, direction: direction, focus: focus) {
                let paneUUID = ws.paneId(forPanelId: newId)?.id
                let windowId = v2ResolveWindowId(tabManager: tabManager)
                return .ok([
                    "window_id": v2OrNull(windowId?.uuidString),
                    "window_ref": v2Ref(kind: .window, uuid: windowId),
                    "workspace_id": ws.id.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                    "pane_id": v2OrNull(paneUUID?.uuidString),
                    "pane_ref": v2Ref(kind: .pane, uuid: paneUUID),
                    "surface_id": newId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: newId),
                    "type": v2OrNull(ws.panels[newId]?.panelType.rawValue)
                ])
            } else {
                return .err(code: "internal_error", message: "Failed to create split", data: nil)
            }
        }
    }
    nonisolated func v2SurfaceCreate(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }

            if params["type"] != nil && v2PanelType(params, "type") == nil {
                return v2InvalidParam("type")
            }

            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }
            v2MaybeFocusWindow(for: tabManager)
            v2MaybeSelectWorkspace(tabManager, workspace: ws)

            let paneUUID = v2UUID(params, "pane_id")
            let paneId: PaneID? = {
                if let paneUUID {
                    return ws.bonsplitController.allPaneIds.first(where: { $0.id == paneUUID })
                }
                return ws.bonsplitController.focusedPaneId
            }()

            guard let paneId else {
                return .err(code: "not_found", message: "Pane not found", data: nil)
            }

            let newPanelId: UUID?
            let terminalPanel = ws.newTerminalSurface(inPane: paneId, focus: v2FocusAllowed())
            // A terminal created without focus is never attached to a visible view, so start
            // its shell explicitly or it would sit idle until the user selects it.
            terminalPanel?.surface.requestBackgroundSurfaceStartIfNeeded()
            newPanelId = terminalPanel?.id

            guard let newPanelId else {
                return .err(code: "internal_error", message: "Failed to create surface", data: nil)
            }

            let windowId = v2ResolveWindowId(tabManager: tabManager)
            return .ok([
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": paneId.id.uuidString,
                "pane_ref": v2Ref(kind: .pane, uuid: paneId.id),
                "surface_id": newPanelId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: newPanelId),
                "type": PanelType.terminal.rawValue
            ])
        }
    }

    nonisolated func v2SurfaceClose(params: [String: Any]) -> V2CallResult {
        let requestedSurfaceId: UUID?
        switch v2TargetSurfaceId(params, fallback: nil) {
        case .failed(let error): return error
        case .resolved(let id): requestedSurfaceId = id
        }
        return v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }

            let surfaceId = requestedSurfaceId ?? ws.focusedPanelId
            guard let surfaceId else {
                return .err(code: "not_found", message: "No focused surface", data: nil)
            }

            guard ws.panels[surfaceId] != nil else {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
            }

            if ws.panels.count <= 1 {
                return .err(code: "invalid_state", message: "Cannot close the last surface", data: nil)
            }

            // Socket API must be non-interactive: bypass close-confirmation gating. Terminal
            // panels get a 5s undo window (Cmd+Shift+T) same as any other terminal close, so an
            // agent closing a pane doesn't destroy it outright.
            if ws.terminalPanel(for: surfaceId) != nil {
                if !tabManager.stageTerminalPanelCloseForUndo(in: ws, panelId: surfaceId) {
                    _ = ws.closePanel(surfaceId, force: true)
                }
            } else {
                _ = ws.closePanel(surfaceId, force: true)
            }
            return .ok(["workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: surfaceId), "window_id": v2OrNull(v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(tabManager: tabManager))])
        }
    }

    nonisolated func v2SurfaceDragToSplit(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let surfaceId = v2UUID(params, "surface_id") else {
                return v2InvalidParam("surface_id")
            }
            guard let directionStr = v2String(params, "direction"),
                  let direction = parseSplitDirection(directionStr) else {
                return v2InvalidParam("direction (left|right|up|down)")
            }

            let orientation: SplitOrientation = direction.isHorizontal ? .horizontal : .vertical
            let insertFirst = (direction == .left || direction == .up)

            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }
            guard let bonsplitTabId = ws.surfaceIdFromPanelId(surfaceId) else {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
            }
            guard let newPaneId = ws.bonsplitController.splitPane(
                orientation: orientation,
                movingTab: bonsplitTabId,
                insertFirst: insertFirst
            ) else {
                return .err(code: "internal_error", message: "Failed to split pane", data: nil)
            }
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            return .ok([
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "pane_id": newPaneId.id.uuidString,
                "pane_ref": v2Ref(kind: .pane, uuid: newPaneId.id)
            ])
        }
    }

    nonisolated func v2SurfaceMove(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let surfaceId = v2UUID(params, "surface_id") else {
                return v2InvalidParam("surface_id")
            }

            let requestedPaneUUID = v2UUID(params, "pane_id")
            let requestedWorkspaceUUID = v2UUID(params, "workspace_id")
            let requestedWindowUUID = v2UUID(params, "window_id")
            let beforeSurfaceId = v2UUID(params, "before_surface_id")
            let afterSurfaceId = v2UUID(params, "after_surface_id")
            let explicitIndex = v2Int(params, "index")
            let focus = v2FocusAllowed(requested: v2Bool(params, "focus") ?? false)

            let anchorCount = (beforeSurfaceId != nil ? 1 : 0) + (afterSurfaceId != nil ? 1 : 0)
            if anchorCount > 1 {
                return .err(code: "invalid_params", message: "Specify at most one of before_surface_id or after_surface_id", data: nil)
            }

            guard let app = AppDelegate.shared else {
                return .err(code: "unavailable", message: "AppDelegate not available", data: nil)
            }

            guard let source = app.locateSurface(surfaceId: surfaceId),
                  let sourceWorkspace = source.tabManager.tabs.first(where: { $0.id == source.workspaceId }) else {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
            }

            let sourcePane = sourceWorkspace.paneId(forPanelId: surfaceId)
            let sourceIndex = sourceWorkspace.indexInPane(forPanelId: surfaceId)

            var targetWindowId = source.windowId
            var targetTabManager = source.tabManager
            var targetWorkspace = sourceWorkspace
            var targetPane = sourcePane ?? sourceWorkspace.bonsplitController.focusedPaneId ?? sourceWorkspace.bonsplitController.allPaneIds.first
            var targetIndex = explicitIndex

            if let anchorSurfaceId = beforeSurfaceId ?? afterSurfaceId {
                guard let anchor = app.locateSurface(surfaceId: anchorSurfaceId),
                      let anchorWorkspace = anchor.tabManager.tabs.first(where: { $0.id == anchor.workspaceId }),
                      let anchorPane = anchorWorkspace.paneId(forPanelId: anchorSurfaceId),
                      let anchorIndex = anchorWorkspace.indexInPane(forPanelId: anchorSurfaceId) else {
                    return .err(code: "not_found", message: "Anchor surface not found", data: ["surface_id": anchorSurfaceId.uuidString])
                }
                targetWindowId = anchor.windowId
                targetTabManager = anchor.tabManager
                targetWorkspace = anchorWorkspace
                targetPane = anchorPane
                targetIndex = (beforeSurfaceId != nil) ? anchorIndex : (anchorIndex + 1)
            } else if let paneUUID = requestedPaneUUID {
                guard let located = v2LocatePane(paneUUID) else {
                    return .err(code: "not_found", message: "Pane not found", data: ["pane_id": paneUUID.uuidString])
                }
                targetWindowId = located.windowId
                targetTabManager = located.tabManager
                targetWorkspace = located.workspace
                targetPane = located.paneId
            } else if let workspaceUUID = requestedWorkspaceUUID {
                guard let tm = app.tabManagerFor(tabId: workspaceUUID),
                      let ws = tm.tabs.first(where: { $0.id == workspaceUUID }) else {
                    return .err(code: "not_found", message: "Workspace not found", data: ["workspace_id": workspaceUUID.uuidString])
                }
                targetTabManager = tm
                targetWorkspace = ws
                targetWindowId = app.windowId(for: tm) ?? targetWindowId
                targetPane = ws.bonsplitController.focusedPaneId ?? ws.bonsplitController.allPaneIds.first
            } else if let windowUUID = requestedWindowUUID {
                guard let tm = app.tabManagerFor(windowId: windowUUID) else {
                    return .err(code: "not_found", message: "Window not found", data: ["window_id": windowUUID.uuidString])
                }
                targetWindowId = windowUUID
                targetTabManager = tm
                guard let selectedWorkspaceId = tm.selectedTabId,
                      let ws = tm.tabs.first(where: { $0.id == selectedWorkspaceId }) else {
                    return .err(code: "not_found", message: "Target window has no selected workspace", data: ["window_id": windowUUID.uuidString])
                }
                targetWorkspace = ws
                targetPane = ws.bonsplitController.focusedPaneId ?? ws.bonsplitController.allPaneIds.first
            }

            guard let destinationPane = targetPane else {
                return .err(code: "not_found", message: "No destination pane", data: nil)
            }

            if targetWorkspace.id == sourceWorkspace.id {
                guard sourceWorkspace.moveSurface(panelId: surfaceId, toPane: destinationPane, atIndex: targetIndex, focus: focus) else {
                    return .err(code: "internal_error", message: "Failed to move surface", data: nil)
                }
                return .ok([
                    "window_id": targetWindowId.uuidString,
                    "window_ref": v2Ref(kind: .window, uuid: targetWindowId),
                    "workspace_id": targetWorkspace.id.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: targetWorkspace.id),
                    "pane_id": destinationPane.id.uuidString,
                    "pane_ref": v2Ref(kind: .pane, uuid: destinationPane.id),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
                ])
            }

            guard let transfer = sourceWorkspace.detachSurface(panelId: surfaceId) else {
                return .err(code: "internal_error", message: "Failed to detach surface", data: nil)
            }

            let rollbackPane = sourcePane.flatMap { sp in sourceWorkspace.bonsplitController.allPaneIds.first(where: { $0 == sp }) }
                ?? sourceWorkspace.bonsplitController.focusedPaneId
                ?? sourceWorkspace.bonsplitController.allPaneIds.first
            let rollbackTarget = rollbackPane.map {
                Workspace.DetachedSurfaceAttachmentTarget(
                    workspace: sourceWorkspace,
                    paneId: $0,
                    index: sourceIndex,
                    focus: focus
                )
            }
            let attachmentResult = transfer.resolve(
                primary: Workspace.DetachedSurfaceAttachmentTarget(
                    workspace: targetWorkspace,
                    paneId: destinationPane,
                    index: targetIndex,
                    focus: focus
                ),
                rollback: rollbackTarget
            )
            guard case .attachedPrimary = attachmentResult else {
                return .err(code: "internal_error", message: "Failed to attach surface to destination", data: nil)
            }

            if focus {
                _ = app.focusMainWindow(windowId: targetWindowId)
                setActiveTabManager(targetTabManager)
                targetTabManager.selectWorkspace(targetWorkspace)
            }

            return .ok([
                "window_id": targetWindowId.uuidString,
                "window_ref": v2Ref(kind: .window, uuid: targetWindowId),
                "workspace_id": targetWorkspace.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: targetWorkspace.id),
                "pane_id": destinationPane.id.uuidString,
                "pane_ref": v2Ref(kind: .pane, uuid: destinationPane.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
            ])
        }
    }

    nonisolated func v2SurfaceReorder(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let surfaceId = v2UUID(params, "surface_id") else {
                return v2InvalidParam("surface_id")
            }

            let index = v2Int(params, "index")
            let beforeSurfaceId = v2UUID(params, "before_surface_id")
            let afterSurfaceId = v2UUID(params, "after_surface_id")
            let targetCount = (index != nil ? 1 : 0) + (beforeSurfaceId != nil ? 1 : 0) + (afterSurfaceId != nil ? 1 : 0)
            if targetCount != 1 {
                return .err(code: "invalid_params", message: "Specify exactly one of index, before_surface_id, or after_surface_id", data: nil)
            }

            guard let app = AppDelegate.shared,
                  let located = app.locateSurface(surfaceId: surfaceId),
                  let ws = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                  let sourcePane = ws.paneId(forPanelId: surfaceId) else {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
            }

            let targetIndex: Int
            if let index {
                targetIndex = index
            } else if let beforeSurfaceId {
                guard let anchorPane = ws.paneId(forPanelId: beforeSurfaceId),
                      anchorPane == sourcePane,
                      let anchorIndex = ws.indexInPane(forPanelId: beforeSurfaceId) else {
                    return .err(code: "invalid_params", message: "Anchor surface must be in the same pane", data: nil)
                }
                targetIndex = anchorIndex
            } else if let afterSurfaceId {
                guard let anchorPane = ws.paneId(forPanelId: afterSurfaceId),
                      anchorPane == sourcePane,
                      let anchorIndex = ws.indexInPane(forPanelId: afterSurfaceId) else {
                    return .err(code: "invalid_params", message: "Anchor surface must be in the same pane", data: nil)
                }
                targetIndex = anchorIndex + 1
            } else {
                return .err(code: "invalid_params", message: "Missing reorder target", data: nil)
            }

            guard ws.reorderSurface(panelId: surfaceId, toIndex: targetIndex) else {
                return .err(code: "internal_error", message: "Failed to reorder surface", data: nil)
            }

            return .ok([
                "window_id": located.windowId.uuidString,
                "window_ref": v2Ref(kind: .window, uuid: located.windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": sourcePane.id.uuidString,
                "pane_ref": v2Ref(kind: .pane, uuid: sourcePane.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
            ])
        }
    }
    nonisolated func v2SurfaceRefresh(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }
            var refreshedCount = 0
            for panel in ws.panels.values {
                if let terminalPanel = panel as? TerminalPanel {
                    terminalPanel.surface.forceRefresh(reason: "terminalController.v2SurfaceRefresh")
                    refreshedCount += 1
                }
            }
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            return .ok(["window_id": v2OrNull(windowId?.uuidString), "window_ref": v2Ref(kind: .window, uuid: windowId), "workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "refreshed": refreshedCount])
        }
    }

    nonisolated func v2SurfaceHealth(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }
            let panels = orderedPanels(in: ws)
            let items: [[String: Any]] = panels.enumerated().map { index, panel in
                var inWindow: Any = NSNull()
                if let tp = panel as? TerminalPanel {
                    inWindow = tp.surface.isViewInWindow
                }
                return [
                    "index": index,
                    "id": panel.id.uuidString,
                    "ref": v2Ref(kind: .surface, uuid: panel.id),
                    "type": panel.panelType.rawValue,
                    "in_window": inWindow
                ]
            }
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            return .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surfaces": items,
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ])
        }
    }

    /// Same rule as the CLI's `normalizedTTYName` (CLI/CLI+Hooks.swift): trimmed, "not a tty"
    /// is no name, and only the last path component counts ("/dev/ttys004" == "ttys004").
    nonisolated static func v2NormalizedTTYName(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed != "not a tty" else { return nil }
        if let last = trimmed.split(separator: "/").last, !last.isEmpty { return String(last) }
        return trimmed
    }

    /// `surface.resolve_tty`: the one terminal surface whose tty matches `tty`, for CLI hooks
    /// that bind their caller by TTY. Returns only that surface's ids, never the terminal list.
    /// Runs on main: `surfaceTTYNames` and the window/workspace model are main-actor state and
    /// this is a one-shot lookup per hook invocation, not telemetry. Never changes selection.
    nonisolated func v2SurfaceResolveTTY(params: [String: Any]) -> V2CallResult {
        guard let ttyName = Self.v2NormalizedTTYName(v2RawString(params, "tty")) else {
            return v2InvalidParam("tty")
        }
        return v2MainSync {
            var tabManagers: [TabManager] = []
            if let app = AppDelegate.shared {
                tabManagers = app.listMainWindowSummaries().compactMap { app.tabManagerFor(windowId: $0.windowId) }
            }
            if let tabManager, !tabManagers.contains(where: { $0 === tabManager }) {
                tabManagers.append(tabManager)
            }
            for workspace in tabManagers.flatMap(\.tabs) {
                for (surfaceId, rawTTY) in workspace.surfaceTTYNames
                where Self.v2NormalizedTTYName(rawTTY) == ttyName && workspace.panels[surfaceId] is TerminalPanel {
                    return .ok([
                        "workspace_id": workspace.id.uuidString,
                        "workspace_ref": v2Ref(kind: .workspace, uuid: workspace.id),
                        "surface_id": surfaceId.uuidString,
                        "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                    ])
                }
            }
            return .err(code: "not_found", message: "No terminal surface has that tty", data: ["tty": ttyName])
        }
    }

    nonisolated func v2DebugTerminals(params _: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let app = AppDelegate.shared else {
                return .err(code: "unavailable", message: "AppDelegate not available", data: nil)
            }

            struct MappedTerminalLocation {
                let windowIndex: Int
                let windowId: UUID
                let window: NSWindow?
                let workspaceIndex: Int
                let workspaceSelected: Bool
                let workspace: Workspace
                let terminalPanel: TerminalPanel
                let paneId: PaneID?
                let paneIndex: Int?
                let surfaceIndex: Int
                let selectedInPane: Bool?
                let bonsplitTabId: TabID?
            }

            func nonEmpty(_ raw: String?) -> String? {
                guard let raw else { return nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }

            func rectPayload(_ rect: CGRect) -> [String: Double] {
                [
                    "x": Double(rect.origin.x),
                    "y": Double(rect.origin.y),
                    "width": Double(rect.size.width),
                    "height": Double(rect.size.height)
                ]
            }

            func objectPointerString(_ object: AnyObject?) -> String {
                guard let object else { return "nil" }
                return String(describing: Unmanaged.passUnretained(object).toOpaque())
            }

            func ghosttyPointerString(_ surface: ghostty_surface_t?) -> String {
                guard let surface else { return "nil" }
                return String(describing: surface)
            }

            func className(_ object: AnyObject?) -> String? {
                guard let object else { return nil }
                return String(describing: type(of: object))
            }

            let iso8601Formatter = ISO8601DateFormatter()
            let now = Date()

            func iso8601String(_ date: Date?) -> String? {
                guard let date else { return nil }
                return iso8601Formatter.string(from: date)
            }

            func ageSeconds(since date: Date?) -> Double? {
                guard let date else { return nil }
                return (now.timeIntervalSince(date) * 1000).rounded() / 1000
            }

            @MainActor
            func superviewClassChain(for view: NSView, limit: Int = 8) -> [String] {
                var chain: [String] = [String(describing: type(of: view))]
                var currentSuperview = view.superview
                while chain.count < limit, let nextSuperview = currentSuperview {
                    chain.append(String(describing: type(of: nextSuperview)))
                    currentSuperview = nextSuperview.superview
                }
                if currentSuperview != nil {
                    chain.append("…")
                }
                return chain
            }

            let windows = app.scriptableMainWindows()
            let windowIndexById = Dictionary(
                uniqueKeysWithValues: windows.enumerated().map { ($0.element.windowId, $0.offset) }
            )

            @MainActor
            func resolvedWindowMetadata(for window: NSWindow?) -> (windowId: UUID?, windowIndex: Int?) {
                guard let window else { return (nil, nil) }

                if let match = windows.enumerated().first(where: { _, state in
                    guard let stateWindow = state.window else { return false }
                    return stateWindow === window || stateWindow.windowNumber == window.windowNumber
                }) {
                    return (match.element.windowId, match.offset)
                }

                guard let raw = window.identifier?.rawValue else { return (nil, nil) }
                let prefix = "programa.main."
                guard raw.hasPrefix(prefix),
                      let parsedWindowId = UUID(uuidString: String(raw.dropFirst(prefix.count))) else {
                    return (nil, nil)
                }
                return (parsedWindowId, windowIndexById[parsedWindowId])
            }

            var mappedLocations: [ObjectIdentifier: MappedTerminalLocation] = [:]
            for (windowIndex, state) in windows.enumerated() {
                let tabManager = state.tabManager
                for (workspaceIndex, workspace) in tabManager.tabs.enumerated() {
                    let paneIndexById = Dictionary(
                        uniqueKeysWithValues: workspace.bonsplitController.allPaneIds.enumerated().map {
                            ($0.element.id, $0.offset)
                        }
                    )
                    var selectedInPaneByPanelId: [UUID: Bool] = [:]
                    for paneId in workspace.bonsplitController.allPaneIds {
                        let selectedTab = workspace.bonsplitController.selectedTab(inPane: paneId)
                        for tab in workspace.bonsplitController.tabs(inPane: paneId) {
                            guard let panelId = workspace.panelIdFromSurfaceId(tab.id) else { continue }
                            selectedInPaneByPanelId[panelId] = (tab.id == selectedTab?.id)
                        }
                    }

                    for (surfaceIndex, panel) in orderedPanels(in: workspace).enumerated() {
                        guard let terminalPanel = panel as? TerminalPanel else { continue }
                        mappedLocations[ObjectIdentifier(terminalPanel.surface)] = MappedTerminalLocation(
                            windowIndex: windowIndex,
                            windowId: state.windowId,
                            window: state.window,
                            workspaceIndex: workspaceIndex,
                            workspaceSelected: workspace.id == tabManager.selectedTabId,
                            workspace: workspace,
                            terminalPanel: terminalPanel,
                            paneId: workspace.paneId(forPanelId: terminalPanel.id),
                            paneIndex: workspace.paneId(forPanelId: terminalPanel.id).flatMap { paneIndexById[$0.id] },
                            surfaceIndex: surfaceIndex,
                            selectedInPane: selectedInPaneByPanelId[terminalPanel.id],
                            bonsplitTabId: workspace.surfaceIdFromPanelId(terminalPanel.id)
                        )
                    }
                }
            }

            let surfaces = TerminalSurfaceRegistry.shared.allSurfaces()
            let terminals: [[String: Any]] = surfaces.enumerated().map { index, terminalSurface in
                let mapped = mappedLocations[ObjectIdentifier(terminalSurface)]
                let hostedView = terminalSurface.hostedView
                let hostedWindow = mapped?.window ?? hostedView.window
                let fallbackWindowMetadata = resolvedWindowMetadata(for: hostedWindow)
                let resolvedWindowId = mapped?.windowId ?? fallbackWindowMetadata.windowId
                let resolvedWindowIndex = mapped?.windowIndex ?? fallbackWindowMetadata.windowIndex
                let workspace = mapped?.workspace
                let panelId = mapped?.terminalPanel.id ?? terminalSurface.id
                let portalState = hostedView.portalBindingGuardState()
                let portalHostLease = terminalSurface.debugPortalHostLease()
                let gitBranchState = workspace?.panelGitBranches[panelId]
                let listeningPorts = (workspace?.surfaceListeningPorts[panelId] ?? []).sorted()
                let title = workspace?.panelTitle(panelId: panelId)
                let paneId = mapped?.paneId
                let treeVisible = mapped?.bonsplitTabId != nil && paneId != nil
                let ttyName = workspace?.surfaceTTYNames[panelId]
                let currentDirectory = nonEmpty(workspace?.panelDirectories[panelId] ?? mapped?.terminalPanel.directory)
                let teardownRequest = terminalSurface.debugTeardownRequest()
                let lastKnownWorkspaceId = terminalSurface.debugLastKnownWorkspaceId()

                var item: [String: Any] = [
                    "index": index,
                    "mapped": mapped != nil,
                    "tree_visible": treeVisible,
                    "window_index": v2OrNull(resolvedWindowIndex),
                    "window_id": v2OrNull(resolvedWindowId?.uuidString),
                    "window_ref": v2Ref(kind: .window, uuid: resolvedWindowId),
                    "window_number": v2OrNull(hostedWindow?.windowNumber),
                    "window_key": hostedWindow?.isKeyWindow ?? false,
                    "window_main": hostedWindow?.isMainWindow ?? false,
                    "window_visible": hostedWindow?.isVisible ?? false,
                    "window_occluded": hostedWindow.map { !$0.occlusionState.contains(.visible) } ?? false,
                    "window_identifier": v2OrNull(hostedWindow?.identifier?.rawValue),
                    "window_title": v2OrNull(nonEmpty(hostedWindow?.title)),
                    "window_class": v2OrNull(className(hostedWindow)),
                    "window_delegate_class": v2OrNull(className(hostedWindow?.delegate as AnyObject?)),
                    "window_controller_class": v2OrNull(className(hostedWindow?.windowController)),
                    "window_level": v2OrNull(hostedWindow?.level.rawValue),
                    "window_frame": hostedWindow.map { rectPayload($0.frame) } ?? NSNull(),
                    "workspace_index": v2OrNull(mapped?.workspaceIndex),
                    "workspace_id": v2OrNull(workspace?.id.uuidString),
                    "workspace_ref": v2Ref(kind: .workspace, uuid: workspace?.id),
                    "workspace_title": v2OrNull(workspace?.title),
                    "workspace_selected": v2OrNull(mapped?.workspaceSelected),
                    "pane_index": v2OrNull(mapped?.paneIndex),
                    "pane_id": v2OrNull(paneId?.id.uuidString),
                    "pane_ref": v2Ref(kind: .pane, uuid: paneId?.id),
                    "surface_index": v2OrNull(mapped?.surfaceIndex),
                    "surface_index_in_pane": v2OrNull(workspace?.indexInPane(forPanelId: panelId)),
                    "surface_id": panelId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: panelId),
                    "surface_title": v2OrNull(title),
                    "surface_focused": v2OrNull(workspace.map { panelId == $0.focusedPanelId }),
                    "surface_selected_in_pane": v2OrNull(mapped?.selectedInPane),
                    "surface_pinned": v2OrNull(workspace.map { $0.isPanelPinned(panelId) }),
                    "surface_context": terminalSurface.debugSurfaceContextLabel(),
                    "surface_created_at": v2OrNull(iso8601String(terminalSurface.debugCreatedAt())),
                    "surface_age_seconds": v2OrNull(ageSeconds(since: terminalSurface.debugCreatedAt())),
                    "runtime_surface_created_at": v2OrNull(iso8601String(terminalSurface.debugRuntimeSurfaceCreatedAt())),
                    "runtime_surface_age_seconds": v2OrNull(ageSeconds(since: terminalSurface.debugRuntimeSurfaceCreatedAt())),
                    "bonsplit_tab_id": v2OrNull(mapped?.bonsplitTabId?.uuid.uuidString),
                    "terminal_object_ptr": objectPointerString(terminalSurface),
                    "ghostty_surface_ptr": ghosttyPointerString(terminalSurface.surface),
                    "runtime_surface_ready": terminalSurface.surface != nil,
                    "child_pid": terminalSurface.surface.map { ghostty_surface_child_pid($0) } ?? -1,
                    "hosted_view_ptr": objectPointerString(hostedView),
                    "hosted_view_class": className(hostedView) ?? "nil",
                    "hosted_view_in_window": hostedView.window != nil,
                    "hosted_view_has_superview": hostedView.superview != nil,
                    "hosted_view_hidden": hostedView.isHidden,
                    "hosted_view_hidden_or_ancestor_hidden": hostedView.isHiddenOrHasHiddenAncestor,
                    "hosted_view_alpha": hostedView.alphaValue,
                    "hosted_view_visible_in_ui": hostedView.debugPortalVisibleInUI,
                    "hosted_view_superview_chain": superviewClassChain(for: hostedView),
                    "surface_view_first_responder": hostedView.isSurfaceViewFirstResponder(),
                    "hosted_view_frame": rectPayload(hostedView.frame),
                    "hosted_view_bounds": rectPayload(hostedView.bounds),
                    "hosted_view_frame_in_window": rectPayload(hostedView.debugPortalFrameInWindow),
                    "portal_binding_state": portalState.state,
                    "portal_binding_generation": v2OrNull(portalState.generation),
                    "portal_host_id": v2OrNull(portalHostLease.hostId),
                    "portal_host_in_window": v2OrNull(portalHostLease.inWindow),
                    "portal_host_area": v2OrNull(portalHostLease.area.map(Double.init)),
                    "tty": v2OrNull(ttyName),
                    "current_directory": v2OrNull(currentDirectory),
                    "requested_working_directory": v2OrNull(nonEmpty(terminalSurface.requestedWorkingDirectory)),
                    "initial_command": v2OrNull(nonEmpty(terminalSurface.debugInitialCommand())),
                    "git_branch": v2OrNull(nonEmpty(gitBranchState?.branch)),
                    "git_dirty": v2OrNull(gitBranchState?.isDirty),
                    "listening_ports": listeningPorts,
                    "key_state_indicator": v2OrNull(nonEmpty(terminalSurface.currentKeyStateIndicatorText)),
                    "last_known_workspace_id": lastKnownWorkspaceId.uuidString,
                    "last_known_workspace_ref": v2Ref(kind: .workspace, uuid: lastKnownWorkspaceId),
                    "teardown_requested": teardownRequest.requestedAt != nil,
                    "teardown_requested_at": v2OrNull(iso8601String(teardownRequest.requestedAt)),
                    "teardown_requested_age_seconds": v2OrNull(ageSeconds(since: teardownRequest.requestedAt)),
                    "teardown_requested_reason": v2OrNull(nonEmpty(teardownRequest.reason))
                ]

                if title == nil, let fallbackTitle = mapped?.terminalPanel.displayTitle, !fallbackTitle.isEmpty {
                    item["surface_title"] = fallbackTitle
                }
                return item
            }

            return .ok([
                "count": terminals.count,
                "terminals": terminals
            ])
        }
    }

    /// Check the actual panel on the same main-actor turn as the access. Detached input would
    /// be queued until attachment, when a password prompt may already be waiting.
    func v2TerminalLockRejection(params: [String: Any], panel: TerminalPanel?) -> V2CallResult? {
        guard v2Bool(params, "protect_password_prompt") == true else { return nil }
        guard let panel, panel.surface.hasLiveSurface else {
            return .err(code: "unavailable", message: "The terminal is not attached.", data: nil)
        }
        guard let gate = TerminalStreamGate.evaluateIfAvailable(panel) else {
            return .err(code: "unavailable", message: "Cannot read the terminal input mode.", data: nil)
        }
        guard gate == .open else {
            return .err(code: "terminal_locked", message: "Type the password or finish signing in on the Mac.", data: nil)
        }
        return nil
    }

    /// Resolves a surface command's workspace and terminal panel: the explicit `surface_id`,
    /// or the workspace's focused surface when none is given.
    func v2ResolveTerminalTarget(
        params: [String: Any],
        tabManager: TabManager
    ) -> V2Resolution<(Workspace, UUID, TerminalPanel)> {
        guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
            return .failed(.err(code: "not_found", message: "Workspace not found", data: nil))
        }
        let target = v2TargetSurfaceId(params, fallback: ws.focusedPanelId)
        if case .failed(let error) = target { return .failed(error) }
        guard case .resolved(let surfaceId?) = target else {
            return .failed(.err(code: "not_found", message: "No focused surface", data: nil))
        }
        guard let panel = ws.panels[surfaceId] else {
            return .failed(.err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString]))
        }
        guard let terminalPanel = panel as? TerminalPanel else {
            return .failed(.err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString]))
        }
        if let rejection = v2TerminalLockRejection(params: params, panel: terminalPanel) {
            return .failed(rejection)
        }
        return .resolved((ws, surfaceId, terminalPanel))
    }

    nonisolated func v2SurfaceSendText(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let text = params["text"] as? String else {
                return .err(code: "invalid_params", message: "Missing text", data: nil)
            }

            let ws: Workspace
            let surfaceId: UUID
            let terminalPanel: TerminalPanel
            switch v2ResolveTerminalTarget(params: params, tabManager: tabManager) {
            case .failed(let error):
                return error
            case .resolved(let target):
                (ws, surfaceId, terminalPanel) = target
            }
            if let rejection = v2SocketWriteRejection(params: params, surfaceId: surfaceId, terminalPanel: terminalPanel, workspace: ws) {
                return rejection
            }
            #if DEBUG
            let sendStart = ProcessInfo.processInfo.systemUptime
            #endif
            let queued = v2DeliverSocketText(text, to: terminalPanel, reason: "terminalController.v2SurfaceSendText")
            v2NoteSocketSubmit(text: text, terminalPanel: terminalPanel)
#if DEBUG
            let sendMs = (ProcessInfo.processInfo.systemUptime - sendStart) * 1000.0
            dlog(
                "socket.surface.send_text workspace=\(ws.id.uuidString.prefix(8)) surface=\(surfaceId.uuidString.prefix(8)) queued=\(queued ? 1 : 0) chars=\(text.count) ms=\(String(format: "%.2f", sendMs))"
            )
#endif
            var payload: [String: Any] = ["workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: surfaceId), "window_id": v2OrNull(v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(tabManager: tabManager))]
            // The surface was not attached: the text waits in the panel's pending queue.
            if queued { payload["queued"] = true }
            return .ok(payload)
        }
    }

    nonisolated func v2SurfaceSendKey(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }
            guard let key = v2String(params, "key") else {
                return .err(code: "invalid_params", message: "Missing key", data: nil)
            }

            let ws: Workspace
            let surfaceId: UUID
            let terminalPanel: TerminalPanel
            switch v2ResolveTerminalTarget(params: params, tabManager: tabManager) {
            case .failed(let error):
                return error
            case .resolved(let target):
                (ws, surfaceId, terminalPanel) = target
            }
            guard terminalPanel.surface.isKnownNamedKey(key) else {
                return .err(code: "invalid_params", message: "Unknown key", data: ["key": key])
            }
            if let rejection = v2SocketWriteRejection(params: params, surfaceId: surfaceId, terminalPanel: terminalPanel, workspace: ws) {
                return rejection
            }
            guard v2DeliverNamedKey(key, to: terminalPanel, reason: "terminalController.v2SurfaceSendKey") else {
                return .err(code: "invalid_params", message: "Unknown key", data: ["key": key])
            }
            v2NoteSocketSubmit(text: "", keys: [key], terminalPanel: terminalPanel)
            return .ok(["workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: surfaceId), "window_id": v2OrNull(v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(tabManager: tabManager))])
        }
    }

    nonisolated func v2SurfaceClearHistory(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }

            let ws: Workspace
            let surfaceId: UUID
            let terminalPanel: TerminalPanel
            switch v2ResolveTerminalTarget(params: params, tabManager: tabManager) {
            case .failed(let error):
                return error
            case .resolved(let target):
                (ws, surfaceId, terminalPanel) = target
            }

            guard terminalPanel.performBindingAction("clear_screen") else {
                return .err(code: "not_supported", message: "clear_screen binding action is unavailable", data: nil)
            }

            terminalPanel.surface.forceRefresh(reason: "terminalController.v2SurfaceClearHistory")
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            return .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ])
        }
    }

    nonisolated func v2SurfaceReadText(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }

            guard let readOptions = v2ReadTextOptions(params) else {
                return .err(code: "invalid_params", message: "lines must be greater than 0", data: nil)
            }

            let ws: Workspace
            let surfaceId: UUID
            let terminalPanel: TerminalPanel
            switch v2ResolveTerminalTarget(params: params, tabManager: tabManager) {
            case .failed(let error):
                return error
            case .resolved(let target):
                (ws, surfaceId, terminalPanel) = target
            }

            let text: String
            let base64: String
            switch v2ReadSurfaceText(terminalPanel: terminalPanel, options: readOptions) {
            case .success(let read):
                (text, base64) = read
            case .failure(let failure):
                return .err(code: "internal_error", message: failure.message, data: nil)
            }

            // The process can disable echo while Ghostty formats scrollback.
            if let rejection = v2TerminalLockRejection(params: params, panel: terminalPanel) {
                return rejection
            }
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            return .ok([
                "text": text,
                "base64": base64,
                "fingerprint": Self.v2TextFingerprint(text),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ])
        }
    }
    nonisolated func v2SurfaceTriggerFlash(params: [String: Any]) -> V2CallResult {
        v2MainSync {
            guard let tabManager = v2ResolveTabManager(params: params) else {
                return .err(code: "unavailable", message: "TabManager not available", data: nil)
            }

            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                return .err(code: "not_found", message: "Workspace not found", data: nil)
            }

            let target = v2TargetSurfaceId(params, fallback: ws.focusedPanelId)
            if case .failed(let error) = target { return error }
            guard case .resolved(let surfaceId?) = target else {
                return .err(code: "not_found", message: "No focused surface", data: nil)
            }
            guard ws.panels[surfaceId] != nil else {
                return .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
            }

            v2MaybeFocusWindow(for: tabManager)
            v2MaybeSelectWorkspace(tabManager, workspace: ws)

            ws.triggerFocusFlash(panelId: surfaceId)
            return .ok(["workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: surfaceId), "window_id": v2OrNull(v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(tabManager: tabManager))])
        }
    }
    private func sendKeyEvent(
        surface: ghostty_surface_t,
        keycode: UInt32,
        mods: ghostty_input_mods_e = GHOSTTY_MODS_NONE,
        text: String? = nil
    ) {
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = GHOSTTY_ACTION_PRESS
        keyEvent.keycode = keycode
        keyEvent.mods = mods
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.unshifted_codepoint = 0
        keyEvent.composing = false
        if let text {
            text.withCString { ptr in
                keyEvent.text = ptr
                _ = ghostty_surface_key(surface, keyEvent)
            }
        } else {
            keyEvent.text = nil
            _ = ghostty_surface_key(surface, keyEvent)
        }
    }

    private func sendTextEvent(surface: ghostty_surface_t, text: String) {
        sendKeyEvent(surface: surface, keycode: 0, text: text)
    }

    enum SocketTextChunk: Equatable {
        case text(String)
        case control(UnicodeScalar)
    }

    nonisolated static func socketTextChunks(_ text: String) -> [SocketTextChunk] {
        guard !text.isEmpty else { return [] }

        var chunks: [SocketTextChunk] = []
        chunks.reserveCapacity(8)
        var bufferedText = ""
        bufferedText.reserveCapacity(text.count)

        func flushBufferedText() {
            guard !bufferedText.isEmpty else { return }
            chunks.append(.text(bufferedText))
            bufferedText.removeAll(keepingCapacity: true)
        }

        for scalar in text.unicodeScalars {
            if isSocketControlScalar(scalar) {
                flushBufferedText()
                chunks.append(.control(scalar))
            } else {
                bufferedText.unicodeScalars.append(scalar)
            }
        }
        flushBufferedText()
        return chunks
    }

    /// Chunks as keys are pressed: a CR immediately followed by LF is one Return, matching
    /// `TerminalSurface.sendInput`'s previous-was-CR rule ("ls\r\n" must not press Return twice).
    nonisolated static func socketKeyChunks(_ text: String) -> [SocketTextChunk] {
        var previousWasCR = false
        return socketTextChunks(text).filter { chunk in
            defer { previousWasCR = chunk == .control("\r") }
            return !(previousWasCR && chunk == .control("\n"))
        }
    }

    private nonisolated static func isSocketControlScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x0A, 0x0D, 0x09, 0x1B, 0x7F:
            return true
        default:
            return false
        }
    }

    private func handleControlScalar(_ scalar: UnicodeScalar, surface: ghostty_surface_t) -> Bool {
        switch scalar.value {
        case 0x0A, 0x0D:
            sendKeyEvent(surface: surface, keycode: UInt32(kVK_Return))
            return true
        case 0x09:
            sendKeyEvent(surface: surface, keycode: UInt32(kVK_Tab))
            return true
        case 0x1B:
            sendKeyEvent(surface: surface, keycode: UInt32(kVK_Escape))
            return true
        case 0x7F:
            sendKeyEvent(surface: surface, keycode: UInt32(kVK_Delete))
            return true
        default:
            return false
        }
    }

    // Not `private`: also called directly by `TerminalController+AgentPrompt.swift`'s
    // `v2AgentPrompt` (#166 task 3), which needs to send text and register its "did the agent
    // start working" watcher inside the same main-thread hop -- reusing `v2SurfaceSendText`
    // (a separate v2MainSync call) would reopen the exact race window surface.wait's atomic
    // check+register pattern exists to close.
    func sendSocketText(_ text: String, surface: ghostty_surface_t) {
        let chunks = Self.socketKeyChunks(text)
#if DEBUG
        let startedAt = ProcessInfo.processInfo.systemUptime
#endif
        for chunk in chunks {
            switch chunk {
            case .text(let value):
                sendTextEvent(surface: surface, text: value)
            case .control(let scalar):
                _ = handleControlScalar(scalar, surface: surface)
            }
        }
#if DEBUG
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0
        if elapsedMs >= 8 || chunks.count > 1 {
            dlog(
                "socket.send_text.inject chars=\(text.count) chunks=\(chunks.count) ms=\(String(format: "%.2f", elapsedMs))"
            )
        }
#endif
    }

    struct V2SurfaceReadFailure: Error {
        let message: String
    }

    /// `surface.read_text`'s `scrollback`/`lines` params; nil when `lines` is not positive.
    func v2ReadTextOptions(_ params: [String: Any]) -> (includeScrollback: Bool, lineLimit: Int?)? {
        let lineLimit = v2Int(params, "lines")
        if let lineLimit, lineLimit <= 0 { return nil }
        return (lineLimit != nil || (v2Bool(params, "scrollback") ?? false), lineLimit)
    }

    /// The text `surface.read_text` returns. `surface.send_if_unchanged` hashes the same read, so
    /// its fingerprint matches the one `surface.read_text` reports for the same params.
    func v2ReadSurfaceText(
        terminalPanel: TerminalPanel,
        options: (includeScrollback: Bool, lineLimit: Int?)
    ) -> Result<(text: String, base64: String), V2SurfaceReadFailure> {
        let response = readTerminalTextBase64(
            terminalPanel: terminalPanel,
            includeScrollback: options.includeScrollback,
            lineLimit: options.lineLimit
        )
        guard response.hasPrefix("OK ") else {
            return .failure(V2SurfaceReadFailure(message: response))
        }
        let base64 = String(response.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        let decoded = Data(base64Encoded: base64).flatMap { String(data: $0, encoding: .utf8) }
        guard let text = decoded ?? (base64.isEmpty ? "" : nil) else {
            return .failure(V2SurfaceReadFailure(message: "Failed to decode terminal text"))
        }
        return .success((text, base64))
    }

    /// Lowercase hex SHA-256 of the UTF-8 bytes of `text`.
    static func v2TextFingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// `surface.send_text`'s delivery. Returns true when the surface was not attached and the text
    /// went to the panel's pending queue.
    func v2DeliverSocketText(_ text: String, to terminalPanel: TerminalPanel, reason: String) -> Bool {
        if let surface = terminalPanel.surface.surface {
            sendSocketText(text, surface: surface)
            // Ensure we present a new frame after injecting input so snapshot-based tests (and
            // socket-driven agents) can observe the updated terminal without requiring a focus
            // change to trigger a draw.
            terminalPanel.surface.forceRefresh(reason: reason)
            return false
        }
        // Avoid blocking the main actor waiting for view/surface attachment.
        terminalPanel.sendText(text)
        terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
        return true
    }

    /// `surface.send_key`'s delivery. Returns false for an unknown key name.
    func v2DeliverNamedKey(_ key: String, to terminalPanel: TerminalPanel, reason: String) -> Bool {
        let surfaceWasReady = terminalPanel.surface.surface != nil
        guard terminalPanel.surface.sendNamedKey(key) else { return false }
        if surfaceWasReady {
            terminalPanel.surface.forceRefresh(reason: reason)
        }
        return true
    }

    /// The error that refuses a socket write into a terminal, or nil when the write may go ahead.
    /// An approval prompt is checked before a draft, so a write that meets both needs both
    /// `answer_prompt` and `force`. Call it in the same main hop as the write it guards, so no
    /// keystroke or agent-state report lands between them.
    func v2SocketWriteRejection(params: [String: Any], surfaceId: UUID, terminalPanel: TerminalPanel, workspace: Workspace) -> V2CallResult? {
        v2ApprovalGuardRejection(params: params, surfaceId: surfaceId, terminalPanel: terminalPanel, workspace: workspace)
            ?? v2DraftGuardRejection(params: params, surfaceId: surfaceId, terminalPanel: terminalPanel)
    }

    /// The `agent_awaiting_approval` error for a socket write into a terminal whose agent waits on
    /// a permission or sign-in prompt, or nil when the write may go ahead: `answer_prompt: true`,
    /// the `automation.protectApprovalPrompts` setting is off, or no such prompt shows.
    func v2ApprovalGuardRejection(params: [String: Any], surfaceId: UUID, terminalPanel: TerminalPanel, workspace: Workspace) -> V2CallResult? {
        guard v2Bool(params, "answer_prompt") != true, ApprovalGuardSettings.isEnabled(),
              let hold = terminalPanel.surface.activePromptHold() else { return nil }
        let surfaceRef = (v2Ref(kind: .surface, uuid: surfaceId) as? String) ?? surfaceId.uuidString
        let presence = workspace.panelAgentPresence[surfaceId]
        return .err(
            code: "agent_awaiting_approval",
            message: "\(surfaceRef) is waiting on an approval prompt; nothing was sent",
            data: [
                "surface_id": surfaceId.uuidString,
                "surface_ref": surfaceRef,
                "prompt_kind": hold.kind.rawValue,
                "prompt_age_ms": hold.ageMs,
                "agent_state_source": v2OrNull(presence?.source.rawValue),
                "stale": presence?.isStale(now: Date()) ?? false
            ]
        )
    }

    /// The `draft_in_progress` error for a socket write into a terminal where a person has unsent
    /// typed input, or nil when the write may go ahead: `force: true`, the
    /// `automation.holdAgentTextWhileTyping` setting is off, or no draft holds the surface. Call it
    /// in the same main hop as the write it guards, so no keystroke lands between them.
    func v2DraftGuardRejection(params: [String: Any], surfaceId: UUID, terminalPanel: TerminalPanel) -> V2CallResult? {
        guard v2Bool(params, "force") != true, DraftGuardSettings.isEnabled(),
              let hold = terminalPanel.surface.activeDraftHold() else { return nil }
        let surfaceRef = (v2Ref(kind: .surface, uuid: surfaceId) as? String) ?? surfaceId.uuidString
        return .err(
            code: "draft_in_progress",
            message: "\(surfaceRef) has unsent typed input; nothing was sent",
            data: [
                "surface_id": surfaceId.uuidString,
                "surface_ref": surfaceRef,
                "draft_age_ms": hold.ageMs,
                "expires_in_ms": hold.expiresInMs
            ]
        )
    }

    /// Call after every delivered socket write except a paste, which posts only
    /// `.socketWriteDelivered`. CR/LF or Enter submits the person's draft; Ctrl+C or Ctrl+U
    /// clears it. Any delivered write answers an open prompt. Submit and clear go first, so a
    /// write that answers a prompt with Enter leaves the draft typed before the prompt in place.
    func v2NoteSocketSubmit(text: String, keys: [String] = [], terminalPanel: TerminalPanel) {
        defer { terminalPanel.surface.noteDraftEvent(.socketWriteDelivered) }
        let submits = text.unicodeScalars.contains { $0 == "\r" || $0 == "\n" }
            || keys.contains { $0.lowercased() == "enter" || $0.lowercased() == "return" }
        if submits {
            terminalPanel.surface.noteDraftEvent(.submitted)
        }
        let clears = text.unicodeScalars.contains { $0 == "\u{03}" || $0 == "\u{15}" }
            || keys.contains {
                switch $0.lowercased() {
                case "ctrl+c", "ctrl-c", "control+c", "control-c", "sigint",
                     "ctrl+u", "ctrl-u", "control+u", "control-u":
                    return true
                default:
                    return false
                }
            }
        if clears {
            terminalPanel.surface.noteDraftEvent(.cleared)
        }
    }
}

/// A v2 handler's resolved target, or the error response to return instead.
enum V2Resolution<Value> {
    case resolved(Value)
    case failed(TerminalController.V2CallResult)
}

extension TerminalController {
    /// The surface named by the first of `keys` present in `params`, else `fallback` (usually the
    /// focused surface; nil when there is none). A present id that does not resolve fails with
    /// `not_found` instead of retargeting the command onto `fallback`.
    nonisolated func v2TargetSurfaceId(
        _ params: [String: Any],
        keys: [String] = ["surface_id"],
        fallback: UUID?
    ) -> V2Resolution<UUID?> {
        v2TargetId(params, keys: keys, noun: "Surface", fallback: fallback)
    }

    /// `v2TargetSurfaceId` for `pane_id`.
    nonisolated func v2TargetPaneId(_ params: [String: Any], fallback: UUID?) -> V2Resolution<UUID?> {
        v2TargetId(params, keys: ["pane_id"], noun: "Pane", fallback: fallback)
    }

    private nonisolated func v2TargetId(
        _ params: [String: Any],
        keys: [String],
        noun: String,
        fallback: UUID?
    ) -> V2Resolution<UUID?> {
        guard let key = keys.first(where: { v2HasNonNullParam(params, $0) }) else {
            return .resolved(fallback)
        }
        guard let raw = v2String(params, key), UUID(uuidString: raw) != nil || v2IsHandleRefShaped(raw) else {
            return .failed(v2InvalidParam(key))
        }
        guard let id = v2UUID(params, key) else {
            return .failed(.err(code: "not_found", message: "\(noun) not found for the given \(key)", data: [key: raw]))
        }
        return .resolved(id)
    }

    private nonisolated func v2IsHandleRefShaped(_ raw: String) -> Bool {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && Int(parts[1]) != nil
    }
}
