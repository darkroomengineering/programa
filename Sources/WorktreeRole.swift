import Foundation

/// A workspace's place in a worktree folder. One value, so a workspace can never be half a
/// folder and half a child.
enum WorktreeRole: Codable, Equatable, Sendable {
    case none
    /// A folder groups the worktrees of `repoRoot`. `id` is the stable identity its children
    /// persist, because workspace instance IDs change on restore. `repoRoot` is nil only for a
    /// restored folder whose saved root was missing or invalid; it keeps its id and children.
    case folder(id: UUID, repoRoot: String?, collapsed: Bool)
    case child(folderId: UUID)

    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }

    var isCollapsedFolder: Bool {
        if case .folder(_, _, let collapsed) = self { return collapsed }
        return false
    }

    /// The folder identity this workspace belongs to: its own as a folder, its parent's as a child.
    var folderId: UUID? {
        switch self {
        case .none: return nil
        case .folder(let id, _, _): return id
        case .child(let folderId): return folderId
        }
    }

    var folderRepoRoot: String? {
        if case .folder(_, let repoRoot?, _) = self { return repoRoot }
        return nil
    }

    /// The role a direct child of a workspace with this role gets.
    var roleForChild: WorktreeRole {
        if case .folder(let id, _, _) = self { return .child(folderId: id) }
        return .none
    }

    /// This role with its collapsed state set; roles other than `.folder` are unchanged.
    func settingCollapsed(_ collapsed: Bool) -> WorktreeRole {
        guard case .folder(let id, let repoRoot, _) = self else { return self }
        return .folder(id: id, repoRoot: repoRoot, collapsed: collapsed)
    }

    /// Builds a role from the four fields snapshots saved before `worktreeRole` existed. Those
    /// fields could disagree; every combination maps to one valid role:
    /// - a folder flag with an id is a folder, and the repo root and collapsed flag count only there;
    /// - a folder flag without an id is not a folder;
    /// - otherwise an id alone is membership in that folder.
    init(legacyFolderId: UUID?, repoRoot: String?, isFolder: Bool?, isCollapsed: Bool?) {
        if isFolder == true {
            self = legacyFolderId.map { .folder(id: $0, repoRoot: repoRoot, collapsed: isCollapsed == true) } ?? .none
        } else if let legacyFolderId {
            self = .child(folderId: legacyFolderId)
        } else {
            self = .none
        }
    }
}
