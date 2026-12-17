using System.Text.Json;

namespace Programa;

/// <summary>A launch checked and resolved, ready to open: the plan, and the git repository it uses (null outside one).</summary>
internal sealed record BlueprintLaunch(BlueprintLaunchPlan Plan, string? GitRoot, bool WaitForSetup);

/// <summary>`blueprint.list` and `blueprint.launch`, as on macOS (Sources/TerminalController+Blueprint.swift): the
/// parameter checks and the listing, which need no window. MainWindow.Blueprints.cs opens the workspace.</summary>
internal static class BlueprintControl
{
    internal static readonly string[] Methods = ["blueprint.list", "blueprint.launch"];

    /// <summary>The built-in layout presets by the id macOS gives them; here they are named for the palette.</summary>
    private static readonly Dictionary<string, string> PresetIds = new(StringComparer.Ordinal)
    {
        ["agent-shell"] = "Agent and Shell",
        ["three-agents"] = "Three Agents",
    };

    /// <summary>`blueprint.list`: what is found for the repository (any directory in it, else none), with why
    /// anything was skipped. Runs git and reads files, so callers stay off the UI thread.</summary>
    internal static object List(JsonElement p, BlueprintStore? store = null)
    {
        string? repo = null;
        if (Trimmed(p, "repo") is { } raw)
            repo = ExistingRepository(raw).Root;
        else if (HasNonNull(p, "repo")) throw Invalid("repo");
        var found = (store ?? BlueprintStore.Shared).Discover(repo);
        return new Dictionary<string, object?>
        {
            ["repo"] = repo,
            ["blueprints"] = found.Blueprints.Select(blueprint => blueprint.ToJson()).ToList(),
            ["diagnostics"] = found.Diagnostics.Select(diagnostic => diagnostic.ToJson()).ToList(),
        };
    }

    /// <summary>Checks a `blueprint.launch` request and resolves it. Nothing is created, so a refusal leaves nothing behind.
    /// Never selects the new workspace: the socket never asks for focus, as on macOS.</summary>
    internal static BlueprintLaunch PrepareLaunch(JsonElement p, BlueprintStore store, string worktreeBaseDirectory)
    {
        if (Trimmed(p, "id") is not { } id || !BlueprintStore.IsValidId(id)) throw Invalid("id");
        if (Trimmed(p, "repo") is not { } rawRepo) throw Invalid("repo");
        var (root, gitRoot) = ExistingRepository(rawRepo);

        BlueprintProvider? provider = null;
        if (Trimmed(p, "provider") is { } rawProvider)
            provider = BlueprintNames.ParseProvider(rawProvider) ?? throw Invalid("provider");
        else if (HasNonNull(p, "provider")) throw Invalid("provider");

        var blueprint = store.Find(id, root) ?? throw new ControlException("blueprint_not_found", $"No workspace blueprint with id '{id}'");
        if (blueprint.Mode.UsesWorktree() && gitRoot is null)
            throw new ControlException("not_a_git_repo", $"Blueprint '{id}' requires a git repository");

        var overrides = new BlueprintLaunchOverrides
        {
            Branch = Trimmed(p, "branch"), BaseBranch = Trimmed(p, "base_branch"), Input = Trimmed(p, "input"), Title = Trimmed(p, "title"),
            Layout = Trimmed(p, "layout"), Provider = provider, Select = false,
        };
        try
        {
            var plan = BlueprintLaunchPlan.Resolve(blueprint, root, overrides, blueprint.Mode.UsesWorktree() ? worktreeBaseDirectory : null);
            return new BlueprintLaunch(plan, gitRoot, p.TryGetProperty("wait_for_setup", out var wait) && wait.ValueKind == JsonValueKind.True);
        }
        catch (BlueprintLaunchException error)
        {
            throw new ControlException("invalid_params", error.Message);
        }
    }

    /// <summary>The layout a blueprint names: a saved one, else a built-in preset by its macOS id. Null when neither exists.</summary>
    internal static LayoutNode? FindLayout(string name)
    {
        if (Layouts.Find(name)?.Layout is { } saved) return saved;
        return PresetIds.TryGetValue(name, out var preset) ? Layouts.Presets.First(item => item.Name == preset).Layout : null;
    }

    /// <summary>The directory a request names, as the repository root git finds for it, else the directory itself.</summary>
    private static (string Root, string? GitRoot) ExistingRepository(string raw)
    {
        var directory = BlueprintStore.ExpandTilde(raw);
        if (!Directory.Exists(directory)) throw new ControlException("not_found", $"Repository directory not found: {raw}");
        string? gitRoot;
        try { gitRoot = Worktrees.RepoRoot(directory); }
        catch (Worktrees.GitException) { gitRoot = null; }
        return (gitRoot ?? Path.TrimEndingDirectorySeparator(Path.GetFullPath(directory)), gitRoot);
    }

    private static string? Trimmed(JsonElement p, string name) =>
        p.ValueKind == JsonValueKind.Object && p.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String && value.GetString()!.Trim() is { Length: > 0 } text ? text : null;

    private static bool HasNonNull(JsonElement p, string name) =>
        p.ValueKind == JsonValueKind.Object && p.TryGetProperty(name, out var value) && value.ValueKind != JsonValueKind.Null;

    private static ControlException Invalid(string what) => new("invalid_params", $"Missing or invalid {what}");
}
