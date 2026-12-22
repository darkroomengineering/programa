using System.Text.Json;

namespace Programa;

/// <summary>Which nested workspaces `workspace.set_parent` grouped, as opposed to git worktrees and agent helpers, which
/// nest through the same core link: a group is only a place in the sidebar, with no worktree labels or folder actions.
/// Each grouped workspace is kept with the parent it was given, and counts only while the core still nests it there, so a
/// closed parent or a move to another window ends the group by itself. Saved with the session. Runs on the UI thread.</summary>
internal sealed class MissionGroups
{
    internal const string Method = "workspace.set_parent";

    private readonly Dictionary<string, string> _parents = new(StringComparer.Ordinal);

    internal bool IsGrouped(WorkspaceSnapshot workspace) =>
        workspace.ParentId is { } parent && _parents.GetValueOrDefault(workspace.Id) == parent;

    /// <summary>Whether a workspace is its repository's worktree folder: made one, or a parent of worktrees or helpers.
    /// A parent with a grouped workspace is a folder only when it was made one.</summary>
    internal bool IsWorktreeFolder(CoreSnapshot snapshot, WorkspaceSnapshot workspace)
    {
        if (workspace.WorktreeRepo is not null) return true;
        var children = snapshot.Workspaces.Where(item => item.ParentId == workspace.Id).ToList();
        return children.Count > 0 && !children.Any(IsGrouped);
    }

    /// <summary>`workspace.set_parent`: groups a workspace under another, or ungroups it with a null parent.</summary>
    /// <param name="apply">Runs a core command and shows the result; throws when the core refuses it.</param>
    /// <param name="isOpenElsewhere">Whether another window holds a workspace.</param>
    internal Dictionary<string, object?> FromControl(JsonElement p, CoreSnapshot snapshot, Action<object> apply, Func<string, bool> isOpenElsewhere)
    {
        var workspaceId = Id(p, "workspace_id") ?? throw Invalid("Missing or invalid workspace_id");
        if (p.ValueKind != JsonValueKind.Object || !p.TryGetProperty("parent_workspace_id", out var raw))
            throw Invalid("Missing parent_workspace_id: name a workspace, or null to ungroup");
        var parentId = raw.ValueKind == JsonValueKind.Null ? null : Id(p, "parent_workspace_id") ?? throw Invalid("parent_workspace_id must be a workspace id or null");
        var child = Find(snapshot, workspaceId) ?? throw NotFound("Workspace not found", "workspace_id", workspaceId);
        if (parentId is null)
        {
            if (IsGrouped(child))
            {
                _parents.Remove(workspaceId);
                apply(new { command = "set_workspace_parent", workspace_id = workspaceId, parent_id = (string?)null });
            }
            return Reply(workspaceId, null);
        }
        if (parentId == workspaceId) throw Invalid("A workspace cannot be its own parent");
        var parent = Find(snapshot, parentId)
            ?? throw (isOpenElsewhere(parentId) ? Invalid("Both workspaces must be in the same window") : NotFound("Parent workspace not found", "parent_workspace_id", parentId));
        if (parent.ParentId is not null) throw Invalid("The parent workspace is itself nested");
        if (child.WorktreeRepo is not null || snapshot.Workspaces.Any(item => item.ParentId == workspaceId))
            throw Invalid("A workspace that holds nested workspaces cannot be nested");
        if (child.ParentId is not null && !IsGrouped(child)) throw Invalid("The workspace is already nested as a worktree or an agent helper");
        // The workspace on screen stays visible, and a parent that hid children it no longer has does not hide its first one.
        if (parent.Collapsed && (snapshot.SelectedWorkspaceId == workspaceId || !snapshot.Workspaces.Any(item => item.ParentId == parentId)))
            apply(new { command = "set_workspace_collapsed", workspace_id = parentId, collapsed = false });
        Nest(workspaceId, parentId, apply);
        return Reply(workspaceId, parentId);
    }

    /// <summary>Stops using a workspace as a worktree folder. The core lets every child go; the grouped ones come back.</summary>
    internal void StopWorktreeFolder(CoreSnapshot snapshot, string folderId, Action<object> apply)
    {
        var grouped = snapshot.Workspaces.Where(item => item.ParentId == folderId && IsGrouped(item)).Select(item => item.Id).ToList();
        apply(new { command = "set_workspace_worktree_folder", workspace_id = folderId, repo = (string?)null });
        foreach (var child in grouped) Nest(child, folderId, apply);
    }

    /// <summary>Forgets every group the core no longer has, so a later worktree link between the same two is not taken for one.</summary>
    internal void Prune(CoreSnapshot snapshot)
    {
        if (_parents.Count == 0) return;
        var grouped = snapshot.Workspaces.Where(IsGrouped).Select(item => item.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var id in _parents.Keys.Where(id => !grouped.Contains(id)).ToList()) _parents.Remove(id);
    }

    /// <summary>What the session keeps: each grouped workspace with its parent, or null when there is none.</summary>
    internal Dictionary<string, string>? Saved() => _parents.Count == 0 ? null : new(_parents, StringComparer.Ordinal);

    internal void Restore(Dictionary<string, string>? saved, CoreSnapshot snapshot)
    {
        _parents.Clear();
        foreach (var (child, parent) in saved ?? []) _parents[child] = parent;
        Prune(snapshot);
    }

    private void Nest(string workspaceId, string parentId, Action<object> apply)
    {
        var previous = _parents.GetValueOrDefault(workspaceId);
        // Before the command, so the sidebar it redraws already knows a group from a worktree.
        _parents[workspaceId] = parentId;
        try { apply(new { command = "set_workspace_parent", workspace_id = workspaceId, parent_id = parentId }); }
        catch
        {
            if (previous is null) _parents.Remove(workspaceId);
            else _parents[workspaceId] = previous;
            throw;
        }
    }

    private static WorkspaceSnapshot? Find(CoreSnapshot snapshot, string id) => snapshot.Workspaces.FirstOrDefault(item => item.Id == id);

    private static string? Id(JsonElement p, string name) =>
        p.ValueKind == JsonValueKind.Object && p.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String
            && value.GetString()!.Trim() is { Length: > 0 } id ? id : null;

    private static Dictionary<string, object?> Reply(string workspaceId, string? parentId) =>
        new() { ["ok"] = true, ["workspace_id"] = workspaceId, ["parent_workspace_id"] = parentId };

    private static ControlException Invalid(string message) => new("invalid_params", message);

    private static ControlException NotFound(string message, string name, string id) => new("not_found", message, new Dictionary<string, string> { [name] = id });
}
