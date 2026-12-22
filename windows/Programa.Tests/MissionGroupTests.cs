using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>`workspace.set_parent` on the real core: every refusal and success, what a group is not (a worktree folder or an
/// agent helper), closing the parent, and the session round trip.</summary>
[TestClass]
public sealed class MissionGroupTests
{
    /// <summary>A window's core and groups, wired as MainWindow wires them.</summary>
    private sealed class Window : IDisposable
    {
        private readonly CoreClient _core = new();
        internal readonly MissionGroups Groups = new();
        internal CoreSnapshot Snapshot;
        internal int Commands;

        internal Window(params string[] workspaces)
        {
            Snapshot = _core.Snapshot();
            foreach (var id in workspaces)
                Apply(new { command = "create_workspace", workspace_id = id, pane_id = "pane-" + id, surface_id = "surface-" + id, session_id = "session-" + id, placement = "end" });
            Commands = 0;
        }

        internal void Apply(object command)
        {
            Commands++;
            Snapshot = _core.Dispatch(command);
            Groups.Prune(Snapshot);
        }

        internal Dictionary<string, object?> Set(string json, string? elsewhere = null) =>
            Groups.FromControl(JsonSerializer.Deserialize<JsonElement>(json), Snapshot, Apply, id => id == elsewhere);

        internal Dictionary<string, object?> Group(string child, string? parent) =>
            Set(JsonSerializer.Serialize(new { workspace_id = child, parent_workspace_id = parent }));

        internal WorkspaceSnapshot this[string id] => Snapshot.Workspaces.Single(item => item.Id == id);
        internal bool IsGrouped(string id) => Groups.IsGrouped(this[id]);
        internal bool IsFolder(string id) => Groups.IsWorktreeFolder(Snapshot, this[id]);

        internal SavedSession Save() =>
            new(SessionStore.CurrentVersion, JsonSerializer.Deserialize<JsonElement>(_core.SnapshotJson()), true, 240, null, [], MissionGroups: Groups.Saved());

        internal static Window Open(SavedSession saved)
        {
            var window = new Window();
            window.Snapshot = window._core.Seed(saved.Core);
            window.Groups.Restore(saved.MissionGroups, window.Snapshot);
            return window;
        }

        public void Dispose() => _core.Dispose();
    }

    private static void Refuses(Window window, string json, string code, string? elsewhere = null, string? message = null)
    {
        var before = window.Snapshot;
        var error = Assert.ThrowsExactly<ControlException>(() => window.Set(json, elsewhere), json);
        Assert.AreEqual(code, error.Code, json);
        if (message is not null) Assert.AreEqual(message, error.Message, json);
        Assert.AreSame(before, window.Snapshot, $"{json} must change nothing");
    }

    [TestMethod]
    public void GroupingNestsTheWorkspaceAndKeepsTheSelection()
    {
        using var window = new Window("lead", "worker", "other");
        window.Apply(new { command = "select_workspace", workspace_id = "other" });
        var reply = window.Group("worker", "lead");
        CollectionAssert.AreEquivalent(new[] { "ok", "workspace_id", "parent_workspace_id" }, reply.Keys);
        Assert.AreEqual(true, reply["ok"]);
        Assert.AreEqual("worker", reply["workspace_id"]);
        Assert.AreEqual("lead", reply["parent_workspace_id"]);
        Assert.AreEqual("lead", window["worker"].ParentId);
        Assert.AreEqual("other", window.Snapshot.SelectedWorkspaceId);
        Assert.IsTrue(window.IsGrouped("worker"));
    }

    [TestMethod]
    public void NullUngroupsAndLeavesAnUngroupedWorkspaceAsItIs()
    {
        using var window = new Window("lead", "worker");
        window.Group("worker", "lead");
        var reply = window.Group("worker", null);
        Assert.IsTrue(reply.ContainsKey("parent_workspace_id"));
        Assert.IsNull(reply["parent_workspace_id"]);
        Assert.IsNull(window["worker"].ParentId);
        Assert.IsFalse(window.IsGrouped("worker"));
        var commands = window.Commands;
        Assert.AreEqual(true, window.Group("worker", null)["ok"]);
        Assert.AreEqual(commands, window.Commands);
    }

    [TestMethod]
    public void AGroupedWorkspaceMovesToAnotherParentAndMayRepeatItsOwn()
    {
        using var window = new Window("lead", "second", "worker");
        window.Group("worker", "lead");
        window.Group("worker", "lead");
        Assert.AreEqual("lead", window["worker"].ParentId);
        window.Group("worker", "second");
        Assert.AreEqual("second", window["worker"].ParentId);
        Assert.IsTrue(window.IsGrouped("worker"));
    }

    [TestMethod]
    public void MissingAndMalformedParamsAreRefused()
    {
        using var window = new Window("lead", "worker");
        // Never the selected workspace by default, and no parent key is not the same as null.
        Refuses(window, """{"parent_workspace_id":"lead"}""", "invalid_params");
        Refuses(window, """{"workspace_id":"  ","parent_workspace_id":"lead"}""", "invalid_params");
        Refuses(window, """{"workspace_id":3,"parent_workspace_id":"lead"}""", "invalid_params");
        Refuses(window, """{"workspace_id":"worker"}""", "invalid_params");
        Refuses(window, """{"workspace_id":"worker","parent_workspace_id":""}""", "invalid_params");
        Refuses(window, """{"workspace_id":"worker","parent_workspace_id":7}""", "invalid_params");
        Refuses(window, "null", "invalid_params");
    }

    [TestMethod]
    public void UnknownWorkspacesAreNotFound()
    {
        using var window = new Window("lead", "worker");
        Refuses(window, """{"workspace_id":"gone","parent_workspace_id":"lead"}""", "not_found");
        Refuses(window, """{"workspace_id":"gone","parent_workspace_id":null}""", "not_found");
        Refuses(window, """{"workspace_id":"worker","parent_workspace_id":"gone"}""", "not_found");
    }

    [TestMethod]
    public void WorkspacesOfDifferentWindowsAreRefusedAsOnMacOS()
    {
        using var window = new Window("lead", "worker");
        Refuses(window, """{"workspace_id":"worker","parent_workspace_id":"there"}""", "invalid_params", elsewhere: "there",
            message: "Both workspaces must be in the same window");
        Assert.IsNull(window["worker"].ParentId);
        Assert.IsNull(window.Groups.Saved());
    }

    [TestMethod]
    public void GroupsTheSidebarCannotShowAreRefused()
    {
        using var window = new Window("lead", "worker", "third");
        Refuses(window, """{"workspace_id":"lead","parent_workspace_id":"lead"}""", "invalid_params");
        window.Group("worker", "lead");
        Refuses(window, """{"workspace_id":"third","parent_workspace_id":"worker"}""", "invalid_params");
        Refuses(window, """{"workspace_id":"lead","parent_workspace_id":"third"}""", "invalid_params");
    }

    [TestMethod]
    public void AWorktreeOrHelperKeepsItsPlace()
    {
        using var window = new Window("repo", "worktree", "lead");
        window.Apply(new { command = "set_workspace_parent", workspace_id = "worktree", parent_id = "repo" });
        Refuses(window, """{"workspace_id":"worktree","parent_workspace_id":"lead"}""", "invalid_params");
        Refuses(window, """{"workspace_id":"worktree","parent_workspace_id":"repo"}""", "invalid_params");
        // Not grouped, so ungrouping leaves it nested.
        window.Group("worktree", null);
        Assert.AreEqual("repo", window["worktree"].ParentId);
        Assert.IsTrue(window.IsFolder("repo"));
        Assert.IsFalse(window.IsGrouped("worktree"));
    }

    [TestMethod]
    public void AGroupIsNotAWorktreeFolder()
    {
        using var window = new Window("lead", "worker", "folder");
        window.Group("worker", "lead");
        Assert.IsFalse(window.IsFolder("lead"));
        // Only children keep a workspace from being nested, as on macOS: a folder still without any can be.
        window.Apply(new { command = "set_workspace_worktree_folder", workspace_id = "folder", repo = @"C:\src\repo" });
        Assert.IsTrue(window.IsFolder("folder"));
        window.Group("folder", "lead");
        Assert.AreEqual("lead", window["folder"].ParentId);
    }

    [TestMethod]
    public void AParentOfAWorktreeStaysAFolderWhenAWorkspaceIsGroupedUnderIt()
    {
        using var window = new Window("repo", "worktree", "worker");
        window.Apply(new { command = "set_workspace_parent", workspace_id = "worktree", parent_id = "repo" });
        window.Group("worker", "repo");
        Assert.IsTrue(window.IsFolder("repo"));
        Assert.IsTrue(window.IsGrouped("worker"));
        Assert.IsFalse(window.IsGrouped("worktree"));
        // Only the group is left.
        window.Apply(new { command = "close_workspace", workspace_id = "worktree" });
        Assert.AreEqual("repo", window["worker"].ParentId);
        Assert.IsFalse(window.IsFolder("repo"));
    }

    [TestMethod]
    public void AGroupStaysAGroupWhenTheCoreRefusesToUngroupIt()
    {
        using var window = new Window("lead", "worker");
        window.Group("worker", "lead");
        var ungroup = JsonSerializer.SerializeToElement(new { workspace_id = "worker", parent_workspace_id = (string?)null });
        Assert.ThrowsExactly<InvalidOperationException>(() =>
            window.Groups.FromControl(ungroup, window.Snapshot, _ => throw new InvalidOperationException("refused"), _ => false));
        Assert.AreEqual("lead", window["worker"].ParentId);
        Assert.IsTrue(window.IsGrouped("worker"));
        Assert.IsFalse(window.IsFolder("lead"));
        window.Group("worker", null);
        Assert.IsNull(window["worker"].ParentId);
    }

    [TestMethod]
    public void StoppingAWorktreeFolderKeepsItsGroup()
    {
        using var window = new Window("lead", "worker", "worktree");
        window.Apply(new { command = "set_workspace_worktree_folder", workspace_id = "lead", repo = @"C:\src\repo" });
        window.Apply(new { command = "set_workspace_parent", workspace_id = "worktree", parent_id = "lead" });
        window.Group("worker", "lead");
        window.Groups.StopWorktreeFolder(window.Snapshot, "lead", window.Apply);
        Assert.IsNull(window["lead"].WorktreeRepo);
        Assert.IsNull(window["worktree"].ParentId);
        Assert.AreEqual("lead", window["worker"].ParentId);
        Assert.IsTrue(window.IsGrouped("worker"));
        Assert.IsFalse(window.IsFolder("lead"));
    }

    [TestMethod]
    public void ClosingTheParentReturnsItsGroupToTheTopLevel()
    {
        using var window = new Window("lead", "worker", "second");
        window.Group("worker", "lead");
        window.Group("second", "lead");
        window.Apply(new { command = "close_workspace", workspace_id = "lead" });
        CollectionAssert.AreEquivalent(new[] { "worker", "second" }, window.Snapshot.Workspaces.Select(item => item.Id).ToList());
        Assert.IsTrue(window.Snapshot.Workspaces.All(item => item.ParentId is null));
        Assert.IsNull(window.Groups.Saved());
    }

    [TestMethod]
    public void AWorktreeLinkAfterAGroupEndedIsNotTakenForTheGroup()
    {
        using var window = new Window("lead", "worker");
        window.Group("worker", "lead");
        window.Apply(new { command = "set_workspace_parent", workspace_id = "worker", parent_id = (string?)null });
        window.Apply(new { command = "set_workspace_parent", workspace_id = "worker", parent_id = "lead" });
        Assert.IsFalse(window.IsGrouped("worker"));
        Assert.IsTrue(window.IsFolder("lead"));
    }

    [TestMethod]
    public void AGroupedWorkspaceOnScreenIsNotHiddenByACollapsedParent()
    {
        using var window = new Window("lead", "first", "second", "third");
        window.Group("first", "lead");
        window.Apply(new { command = "select_workspace", workspace_id = "third" });
        window.Apply(new { command = "set_workspace_collapsed", workspace_id = "lead", collapsed = true });
        // A person's collapsed group stays collapsed for a workspace they are not looking at.
        window.Group("second", "lead");
        Assert.IsTrue(window["lead"].Collapsed);
        window.Group("third", "lead");
        Assert.IsFalse(window["lead"].Collapsed);
        Assert.AreEqual("third", window.Snapshot.SelectedWorkspaceId);
    }

    [TestMethod]
    public void AGroupComesBackWithTheSession()
    {
        var directory = Directory.CreateTempSubdirectory("programa-groups-").FullName;
        try
        {
            var path = Path.Combine(directory, "session.json");
            using (var window = new Window("lead", "worker", "repo", "worktree"))
            {
                window.Group("worker", "lead");
                window.Apply(new { command = "set_workspace_parent", workspace_id = "worktree", parent_id = "repo" });
                SessionStore.Save(window.Save(), path);
            }
            using var restored = Window.Open(SessionStore.Load(path)!);
            Assert.AreEqual("lead", restored["worker"].ParentId);
            Assert.IsTrue(restored.IsGrouped("worker"));
            Assert.IsFalse(restored.IsFolder("lead"));
            Assert.IsFalse(restored.IsGrouped("worktree"));
            Assert.IsTrue(restored.IsFolder("repo"));
        }
        finally { Directory.Delete(directory, recursive: true); }
    }

    [TestMethod]
    public void AnArchivedGroupFollowsItsWorkspacesToTheirNewIds()
    {
        string lead = $"workspace-{Guid.NewGuid():N}", worker = $"workspace-{Guid.NewGuid():N}";
        using var window = new Window(lead, worker);
        window.Group(worker, lead);
        var json = SessionHistory.FreshIds(JsonSerializer.Serialize(new { version = 1, core = window.Save().Core, sidebar_visible = true, sidebar_width = 240, terminals = new { }, mission_groups = window.Groups.Saved() }));
        using var restored = Window.Open(SessionStore.Parse(System.Text.Encoding.UTF8.GetBytes(json))!);
        Assert.IsFalse(restored.Snapshot.Workspaces.Any(item => item.Id == lead || item.Id == worker));
        Assert.AreEqual(1, restored.Snapshot.Workspaces.Count(restored.Groups.IsGrouped));
    }

    [TestMethod]
    public void ASessionWithoutGroupsRestoresItsNestingAsWorktrees()
    {
        using var window = new Window("repo", "worktree");
        window.Apply(new { command = "set_workspace_parent", workspace_id = "worktree", parent_id = "repo" });
        Assert.IsNull(window.Save().MissionGroups);
        using var restored = Window.Open(window.Save());
        Assert.IsTrue(restored.IsFolder("repo"));
    }
}
