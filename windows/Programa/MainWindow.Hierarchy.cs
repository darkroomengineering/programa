using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Programa;

/// <summary>Worktree workspaces nested under their repository's workspace, as on macOS: the core
/// keeps each child right after its parent (one level deep), the parent's sidebar row shows a folder
/// with a collapse arrow, and its children sit indented below it. A workspace made its repository's
/// worktree folder (Use as Worktree Folder) is a folder even before it has children. Workspaces grouped
/// with `workspace.set_parent` nest the same way, without the folder: the parent keeps its own icon
/// beside the arrow, and neither side gets worktree labels or actions (<see cref="MissionGroups"/>).</summary>
public sealed partial class MainWindow
{
    private readonly MissionGroups _missionGroups = new();

    private bool HasChildren(WorkspaceSnapshot workspace) =>
        _snapshot.Workspaces.Any(item => item.ParentId == workspace.Id);

    private bool IsWorktreeFolder(WorkspaceSnapshot workspace) => _missionGroups.IsWorktreeFolder(_snapshot, workspace);

    private bool IsHiddenChild(WorkspaceSnapshot workspace) =>
        workspace.ParentId is { } parentId && _snapshot.Workspaces.FirstOrDefault(item => item.Id == parentId) is { Collapsed: true };

    /// <summary>`workspace.set_parent`: only where the sidebar nests the workspace changes, never the selection.</summary>
    private object SetParentFromControl(JsonElement p) =>
        _missionGroups.FromControl(p, _snapshot, ApplyOrThrow, id => WindowRegistry.OwnerOfWorkspace(id) is { } owner && owner != this);

    /// <summary>The folder row's icon: a folder, with an arrow that collapses or expands its children when it has some.</summary>
    private FrameworkElement FolderIcon(WorkspaceSnapshot workspace)
    {
        var folder = new FontIcon { Glyph = char.ConvertFromUtf32(0xE8B7), FontSize = 13 };
        var tooltip = Localizer.Get("SidebarWorktreeFolder");
        if (HasChildren(workspace)) return ChildrenToggle(workspace, folder, Localizer.Get(workspace.Collapsed ? "ExpandWorktrees" : "CollapseWorktrees"), tooltip);
        ToolTipService.SetToolTip(folder, tooltip);
        AutomationProperties.SetName(folder, tooltip);
        return folder;
    }

    /// <summary>The icon of a workspace others are grouped under: its own, with the arrow.</summary>
    private Button GroupIcon(WorkspaceSnapshot workspace, FrameworkElement own) =>
        ChildrenToggle(workspace, own, GroupToggleLabel(workspace), GroupToggleLabel(workspace));

    private static string GroupToggleLabel(WorkspaceSnapshot workspace) => Localizer.Get(workspace.Collapsed ? "ExpandWorkspaceGroup" : "CollapseWorkspaceGroup");

    /// <summary>An icon with an arrow that collapses or expands the workspace's children.</summary>
    private Button ChildrenToggle(WorkspaceSnapshot workspace, FrameworkElement icon, string name, string tooltip)
    {
        var id = workspace.Id;
        var collapse = !workspace.Collapsed;
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 3 };
        content.Children.Add(new FontIcon { Glyph = char.ConvertFromUtf32(workspace.Collapsed ? 0xE76C : 0xE70D), FontSize = 9 });
        content.Children.Add(icon);
        var button = new Button
        {
            Content = content,
            Height = 16,
            Padding = new Thickness(0),
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = new Thickness(0),
        };
        AutomationProperties.SetName(button, name);
        ToolTipService.SetToolTip(button, tooltip);
        button.Click += (_, _) => Apply(new { command = "set_workspace_collapsed", workspace_id = id, collapsed = collapse });
        return button;
    }

    /// <summary>Nests a worktree's workspace under its repository's worktree folder, else under the
    /// workspace open on the repository's main checkout, when there is one in this window and it is top level.</summary>
    private void NestUnderRepository(string workspaceId, string mainCheckout)
    {
        var folderId = _snapshot.Workspaces.FirstOrDefault(item => item.WorktreeRepo is { } repo && Worktrees.SamePath(repo, mainCheckout))?.Id;
        if ((folderId ?? WorkspaceOn(mainCheckout)) is not { } parentId || parentId == workspaceId) return;
        var parent = _snapshot.Workspaces.FirstOrDefault(item => item.Id == parentId);
        var child = _snapshot.Workspaces.FirstOrDefault(item => item.Id == workspaceId);
        if (parent is null || child is null || parent.ParentId is not null || child.ParentId is not null || HasChildren(child)) return;
        Apply(new { command = "set_workspace_parent", workspace_id = workspaceId, parent_id = parentId });
    }
}
