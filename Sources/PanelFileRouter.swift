import AppKit
import Bonsplit

/// Opens Markdown, image and 3D model files in a Programa panel instead of another app.
/// Terminal cmd-click and links in Markdown panels go through here; drag-and-drop and paste
/// insert the path into the terminal and never come here.
@MainActor
enum PanelFileRouter {
    enum Origin: Equatable, Sendable {
        /// Cmd-click on a path in a terminal: the panel splits beside the focused surface.
        case terminal
        /// A link in a Markdown panel: the panel opens as a tab in the focused pane.
        case markdownLink
    }

    /// The panel kind `url` opens in, or nil when it goes to another app. With panels turned off,
    /// Markdown links still open Markdown files in a panel, as they always do.
    nonisolated static func destination(for url: URL, origin: Origin, panelsEnabled: Bool) -> PanelFileKind? {
        guard url.isFileURL, let kind = PanelFileKind(path: url.path) else { return nil }
        if panelsEnabled { return kind }
        return origin == .markdownLink && kind == .markdown ? .markdown : nil
    }

    /// Opens `url` in a panel, or focuses the panel already showing it, in the workspace of the
    /// surface that asked (`workspaceId`/`sourcePanelId`, when the caller knows them) or else the
    /// selected workspace. Returns false when the file belongs to another app, so the caller
    /// opens it as before.
    @discardableResult
    static func open(
        _ url: URL,
        origin: Origin,
        workspaceId: UUID? = nil,
        sourcePanelId: UUID? = nil,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let panelsEnabled = FilePanelRoutingSettings.isEnabled(defaults: defaults)
        guard let kind = destination(for: url, origin: origin, panelsEnabled: panelsEnabled),
              let workspace = workspace(id: workspaceId) else {
            return false
        }
        let path = url.standardizedFileURL.path
        if let existingPanelId = panelId(showing: path, kind: kind, in: workspace) {
            workspace.focusPanel(existingPanelId)
            return true
        }
#if DEBUG
        dlog("link.panelRoute kind=\(kind) origin=\(origin) path=\(path)")
#endif
        let sourcePanelId = sourcePanelId.flatMap { workspace.panels[$0] != nil ? $0 : nil } ?? workspace.focusedPanelId
        return openPanel(kind: kind, path: path, origin: origin, sourcePanelId: sourcePanelId, in: workspace)
    }

    private static func workspace(id: UUID?) -> Workspace? {
        guard let app = AppDelegate.shared else { return nil }
        if let id,
           let workspace = (app.tabManagerFor(tabId: id) ?? app.tabManager)?.tabs.first(where: { $0.id == id }) {
            return workspace
        }
        return app.tabManager?.selectedWorkspace
    }

    private static func panelId(showing path: String, kind: PanelFileKind, in workspace: Workspace) -> UUID? {
        workspace.panels.values.first { panel in
            switch panel {
            case let markdown as MarkdownPanel:
                return kind == .markdown && (markdown.filePath as NSString).standardizingPath == path
            case let asset as AssetPanel:
                return kind.opensInAssetPanel && (asset.filePath as NSString).standardizingPath == path
            default:
                return false
            }
        }?.id
    }

    private static func openPanel(
        kind: PanelFileKind,
        path: String,
        origin: Origin,
        sourcePanelId: UUID?,
        in workspace: Workspace
    ) -> Bool {
        if origin == .terminal, let sourcePanelId {
            let split: UUID? = kind == .markdown
                ? workspace.newMarkdownSplit(from: sourcePanelId, orientation: .horizontal, filePath: path, focus: true)?.id
                : workspace.newAssetSplit(from: sourcePanelId, orientation: .horizontal, filePath: path, focus: true)?.id
            if split != nil { return true }
        }
        // A Markdown link, or a workspace at its pane limit: open as a tab in the source's pane.
        guard let paneId = sourcePanelId.flatMap({ workspace.paneId(forPanelId: $0) })
            ?? workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first else {
            return false
        }
        let tab: UUID? = kind == .markdown
            ? workspace.newMarkdownSurface(inPane: paneId, filePath: path, focus: true)?.id
            : workspace.newAssetSurface(inPane: paneId, filePath: path, focus: true)?.id
        return tab != nil
    }
}
