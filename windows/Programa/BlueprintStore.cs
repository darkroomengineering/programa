using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Programa;

internal enum BlueprintMode { Terminal, Agent, WorktreeTerminal, WorktreeAgent }

internal enum BlueprintProvider { Claude, Codex }

/// <summary>Where a blueprint was found. A repo-local blueprint overrides a user-global one with the same id.</summary>
internal enum BlueprintSource { Repo, User }

internal enum BlueprintDiagnosticCode
{
    FileTooLarge, EmptyFile, PathTraversal, NotRegularFile, UnreadableFile, MalformedJson, DuplicateKey,
    UnsupportedSchemaVersion, InvalidId, InvalidField, DuplicateId, LimitExceeded,
}

/// <summary>The names blueprint files and control replies use, which are macOS's.</summary>
internal static class BlueprintNames
{
    internal static string Wire(this BlueprintMode mode) => mode switch
    {
        BlueprintMode.Terminal => "terminal",
        BlueprintMode.Agent => "agent",
        BlueprintMode.WorktreeTerminal => "worktreeTerminal",
        _ => "worktreeAgent",
    };

    internal static BlueprintMode? ParseMode(string? name) => name switch
    {
        "terminal" => BlueprintMode.Terminal,
        "agent" => BlueprintMode.Agent,
        "worktreeTerminal" => BlueprintMode.WorktreeTerminal,
        "worktreeAgent" => BlueprintMode.WorktreeAgent,
        _ => null,
    };

    internal static bool UsesWorktree(this BlueprintMode mode) => mode is BlueprintMode.WorktreeTerminal or BlueprintMode.WorktreeAgent;

    internal static bool LaunchesAgent(this BlueprintMode mode) => mode is BlueprintMode.Agent or BlueprintMode.WorktreeAgent;

    internal static string Wire(this BlueprintProvider provider) => provider == BlueprintProvider.Codex ? "codex" : "claude";

    internal static BlueprintProvider? ParseProvider(string? name) => name switch
    {
        "claude" => BlueprintProvider.Claude,
        "codex" => BlueprintProvider.Codex,
        _ => null,
    };

    internal static string Wire(this BlueprintSource source) => source == BlueprintSource.Repo ? "repo" : "user";

    internal static string Wire(this BlueprintDiagnosticCode code) => code switch
    {
        BlueprintDiagnosticCode.FileTooLarge => "fileTooLarge",
        BlueprintDiagnosticCode.EmptyFile => "emptyFile",
        BlueprintDiagnosticCode.PathTraversal => "pathTraversal",
        BlueprintDiagnosticCode.NotRegularFile => "notRegularFile",
        BlueprintDiagnosticCode.UnreadableFile => "unreadableFile",
        BlueprintDiagnosticCode.MalformedJson => "malformedJSON",
        BlueprintDiagnosticCode.DuplicateKey => "duplicateKey",
        BlueprintDiagnosticCode.UnsupportedSchemaVersion => "unsupportedSchemaVersion",
        BlueprintDiagnosticCode.InvalidId => "invalidID",
        BlueprintDiagnosticCode.InvalidField => "invalidField",
        BlueprintDiagnosticCode.DuplicateId => "duplicateID",
        _ => "limitExceeded",
    };
}

/// <summary>A declarative workspace recipe (schema version 1): a mode, and the layout, agent, command and
/// branch it starts with. The wire form is <see cref="ToJson"/>.</summary>
internal sealed record Blueprint
{
    internal const int CurrentSchemaVersion = 1;

    public int SchemaVersion { get; init; } = CurrentSchemaVersion;
    public required string Id { get; init; }
    public required string Name { get; init; }
    public string? Description { get; init; }
    public string? Icon { get; init; }
    public required BlueprintMode Mode { get; init; }
    public string? Layout { get; init; }
    public BlueprintProvider? Provider { get; init; }
    public string? Command { get; init; }
    public string? PromptTemplate { get; init; }
    public string? BaseBranch { get; init; }
    public string? VerifyCommand { get; init; }
    public BlueprintSource Source { get; init; } = BlueprintSource.Repo;
    public string? SourcePath { get; init; }

    internal Dictionary<string, object?> ToJson()
    {
        var json = new Dictionary<string, object?>
        {
            ["schema_version"] = SchemaVersion, ["id"] = Id, ["name"] = Name, ["mode"] = Mode.Wire(), ["source"] = Source.Wire(),
        };
        if (Description is not null) json["description"] = Description;
        if (Icon is not null) json["icon"] = Icon;
        if (Layout is not null) json["layout"] = Layout;
        if (Provider is { } provider) json["provider"] = provider.Wire();
        if (Command is not null) json["command"] = Command;
        if (PromptTemplate is not null) json["prompt_template"] = PromptTemplate;
        if (BaseBranch is not null) json["base_branch"] = BaseBranch;
        if (VerifyCommand is not null) json["verify_command"] = VerifyCommand;
        if (SourcePath is not null) json["source_path"] = SourcePath;
        return json;
    }
}

/// <summary>Why a blueprint file or entry was skipped. Discovery never fails on one.</summary>
internal sealed record BlueprintDiagnostic(BlueprintDiagnosticCode Code, BlueprintSource Source, string FilePath, string? BlueprintId, string Message)
{
    internal Dictionary<string, object?> ToJson()
    {
        var json = new Dictionary<string, object?>
        {
            ["code"] = Code.Wire(), ["source"] = Source.Wire(), ["path"] = FilePath, ["message"] = Message,
        };
        if (BlueprintId is not null) json["blueprint_id"] = BlueprintId;
        return json;
    }
}

internal sealed record BlueprintDiscovery(IReadOnlyList<Blueprint> Blueprints, IReadOnlyList<BlueprintDiagnostic> Diagnostics)
{
    internal Blueprint? Find(string id) => Blueprints.FirstOrDefault(blueprint => blueprint.Id == id);
}

/// <summary>What the caller of a launch can change. <see cref="Select"/> stays false for remote, mobile and
/// socket callers, so a launch never takes the desktop's focus.</summary>
internal sealed record BlueprintLaunchOverrides
{
    public string? Branch { get; init; }
    public string? BaseBranch { get; init; }
    public string? Input { get; init; }
    public string? Title { get; init; }
    public string? Layout { get; init; }
    public BlueprintProvider? Provider { get; init; }
    public bool Select { get; init; }
}

internal enum BlueprintLaunchProblem { InvalidRepoRoot, InvalidBlueprint, InvalidBranch, InvalidBaseBranch, InvalidLayout, InvalidTitle, InvalidInput }

/// <summary>A launch the caller's values or the blueprint do not allow; the control reply is `invalid_params`.</summary>
internal sealed class BlueprintLaunchException(BlueprintLaunchProblem problem, string detail) : Exception(Describe(problem, detail))
{
    internal BlueprintLaunchProblem Problem { get; } = problem;

    private static string Describe(BlueprintLaunchProblem problem, string detail) => problem switch
    {
        BlueprintLaunchProblem.InvalidRepoRoot => $"Invalid repository root: {detail}",
        BlueprintLaunchProblem.InvalidBlueprint => $"Invalid blueprint: {detail}",
        BlueprintLaunchProblem.InvalidBranch => $"Invalid branch name: {detail}",
        BlueprintLaunchProblem.InvalidBaseBranch => $"Invalid base branch name: {detail}",
        BlueprintLaunchProblem.InvalidLayout => $"Invalid layout name: {detail}",
        BlueprintLaunchProblem.InvalidTitle => $"Invalid workspace title: {detail}",
        _ => $"Invalid launch input: {detail}",
    };
}

/// <summary>The concrete workspace a blueprint, a repository and the caller's overrides add up to.</summary>
internal sealed record BlueprintLaunchPlan
{
    public required string BlueprintId { get; init; }
    public required string BlueprintName { get; init; }
    public required BlueprintSource Source { get; init; }
    public required BlueprintMode Mode { get; init; }
    public required string RepoRoot { get; init; }
    public required string RepoName { get; init; }
    public required string WorkingDirectory { get; init; }
    public required bool UsesWorktree { get; init; }
    public string? WorktreeBranch { get; init; }
    public string? BaseBranch { get; init; }
    public string? Layout { get; init; }
    public required string WorkspaceTitle { get; init; }
    public BlueprintProvider? Provider { get; init; }
    public string? InitialCommand { get; init; }
    public string? AgentPrompt { get; init; }
    public string? VerifyCommand { get; init; }
    public required bool Select { get; init; }

    private static readonly Regex Placeholder = new(@"\{\{\s*([a-zA-Z0-9_]+)\s*\}\}", RegexOptions.CultureInvariant);

    /// <summary>Resolves the blueprint into launch parameters, filling <c>{{branch}}</c>, <c>{{repo}}</c> and
    /// <c>{{input}}</c> in one pass. <paramref name="worktreeBaseDirectory"/> is the worktrees folder a worktree
    /// mode's directory goes under; without it the plan stays in the repository.</summary>
    internal static BlueprintLaunchPlan Resolve(Blueprint blueprint, string repoRoot, BlueprintLaunchOverrides? overrides = null, string? worktreeBaseDirectory = null)
    {
        overrides ??= new BlueprintLaunchOverrides();
        if (!BlueprintStore.IsValidId(blueprint.Id))
            throw new BlueprintLaunchException(BlueprintLaunchProblem.InvalidBlueprint, $"invalid blueprint id '{blueprint.Id}'");
        var blueprintName = blueprint.Name.Trim();
        if (blueprintName.Length == 0 || Encoding.UTF8.GetByteCount(blueprintName) > BlueprintStore.MaxNameLength || BlueprintStore.ContainsDisallowedCharacters(blueprintName, allowNewlines: false))
            throw new BlueprintLaunchException(BlueprintLaunchProblem.InvalidBlueprint, "invalid blueprint name");

        var expandedRepoRoot = BlueprintStore.ExpandTilde(repoRoot.Trim());
        if (expandedRepoRoot.Length == 0 || !Path.IsPathFullyQualified(expandedRepoRoot) || BlueprintStore.ContainsDisallowedCharacters(expandedRepoRoot, allowNewlines: false))
            throw new BlueprintLaunchException(BlueprintLaunchProblem.InvalidRepoRoot, "must be a non-empty absolute path");
        var normalizedRepoRoot = Path.TrimEndingDirectorySeparator(Path.GetFullPath(expandedRepoRoot));
        var repoName = Path.GetFileName(normalizedRepoRoot);

        var overrideBranch = OptionalBranch(overrides.Branch, isBase: false);
        var baseBranch = OptionalBranch(overrides.BaseBranch, isBase: true) ?? OptionalBranch(blueprint.BaseBranch, isBase: true);
        var layout = OptionalLayout(overrides.Layout) ?? OptionalLayout(blueprint.Layout);

        var title = blueprintName;
        if (overrides.Title?.Trim() is { Length: > 0 } rawTitle)
        {
            if (Encoding.UTF8.GetByteCount(rawTitle) > BlueprintStore.MaxNameLength || BlueprintStore.ContainsDisallowedCharacters(rawTitle, allowNewlines: false))
                throw new BlueprintLaunchException(BlueprintLaunchProblem.InvalidTitle, "title exceeds length limit or contains disallowed characters");
            title = rawTitle;
        }

        string? input = null;
        if (overrides.Input?.Trim() is { Length: > 0 } rawInput)
        {
            if (Encoding.UTF8.GetByteCount(rawInput) > BlueprintStore.MaxInputLength || BlueprintStore.ContainsDisallowedCharacters(rawInput, allowNewlines: true))
                throw new BlueprintLaunchException(BlueprintLaunchProblem.InvalidInput, "input exceeds length limit or contains disallowed characters");
            input = rawInput;
        }

        var worktreeBranch = blueprint.Mode.UsesWorktree() ? overrideBranch ?? DefaultWorktreeBranch(blueprint.Id) : null;
        var variables = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["branch"] = worktreeBranch ?? overrideBranch ?? baseBranch ?? "",
            ["repo"] = repoName,
            ["input"] = input ?? "",
        };

        BlueprintProvider? provider = null;
        string? initialCommand = null, agentPrompt = null;
        if (blueprint.Mode.LaunchesAgent())
        {
            provider = overrides.Provider ?? blueprint.Provider ?? BlueprintProvider.Claude;
            if (blueprint.PromptTemplate?.Trim() is { Length: > 0 } template)
            {
                var prompt = Substitute(template, variables).Trim();
                agentPrompt = prompt.Length == 0 ? null : prompt;
            }
            else agentPrompt = input;
        }
        else if (blueprint.Command?.Trim() is { Length: > 0 } command)
        {
            var cleaned = BlueprintStore.SanitizeForExecution(Substitute(command, variables));
            initialCommand = cleaned.Length == 0 ? null : cleaned;
        }

        string? verifyCommand = null;
        if (blueprint.VerifyCommand?.Trim() is { Length: > 0 } verify)
        {
            var cleaned = BlueprintStore.SanitizeForExecution(Substitute(verify, variables));
            verifyCommand = cleaned.Length == 0 ? null : cleaned;
        }

        var workingDirectory = worktreeBranch is not null && worktreeBaseDirectory is { } baseDirectory && baseDirectory.Trim().Length > 0
            ? Path.Combine(BlueprintStore.ExpandTilde(baseDirectory), repoName, Worktrees.BranchSlug(worktreeBranch))
            : normalizedRepoRoot;

        return new BlueprintLaunchPlan
        {
            BlueprintId = blueprint.Id,
            BlueprintName = blueprintName,
            Source = blueprint.Source,
            Mode = blueprint.Mode,
            RepoRoot = normalizedRepoRoot,
            RepoName = repoName,
            WorkingDirectory = workingDirectory,
            UsesWorktree = blueprint.Mode.UsesWorktree(),
            WorktreeBranch = worktreeBranch,
            BaseBranch = baseBranch,
            Layout = layout,
            WorkspaceTitle = title,
            Provider = provider,
            InitialCommand = initialCommand,
            AgentPrompt = agentPrompt,
            VerifyCommand = verifyCommand,
            Select = overrides.Select,
        };
    }

    /// <summary>Single-pass substitution: a value put in for one placeholder is never scanned for more, and a
    /// placeholder with no value stays as written.</summary>
    internal static string Substitute(string template, IReadOnlyDictionary<string, string> variables) =>
        variables.Count == 0 || !template.Contains("{{", StringComparison.Ordinal)
            ? template
            : Placeholder.Replace(template, match => variables.TryGetValue(match.Groups[1].Value, out var value) ? value : match.Value);

    internal static string DefaultWorktreeBranch(string blueprintId)
    {
        var slug = blueprintId.Trim('.');
        while (slug.EndsWith(".lock", StringComparison.Ordinal)) slug = slug[..^".lock".Length];
        if (slug.Length == 0) slug = "workspace";
        var candidate = $"blueprint/{slug}";
        return BlueprintStore.IsValidBranchName(candidate) ? candidate : "blueprint/workspace";
    }

    private static string? OptionalBranch(string? raw, bool isBase)
    {
        if (raw?.Trim() is not { Length: > 0 } trimmed) return null;
        return BlueprintStore.IsValidBranchName(trimmed) ? trimmed
            : throw new BlueprintLaunchException(isBase ? BlueprintLaunchProblem.InvalidBaseBranch : BlueprintLaunchProblem.InvalidBranch, trimmed);
    }

    private static string? OptionalLayout(string? raw)
    {
        if (raw?.Trim() is not { Length: > 0 } trimmed) return null;
        return BlueprintStore.IsValidLayoutName(trimmed) ? trimmed : throw new BlueprintLaunchException(BlueprintLaunchProblem.InvalidLayout, trimmed);
    }
}

/// <summary>Finds and checks workspace blueprints, as macOS's WorkspaceBlueprintStore (Sources/WorkspaceBlueprintStore.swift):
/// <c>&lt;repo&gt;\.programa\blueprints\*.json</c>, then the <c>blueprints</c> array of <c>&lt;repo&gt;\programa.json</c>, then
/// <c>%USERPROFILE%\.config\programa\blueprints\*.json</c>; the first definition of an id wins, so a repository
/// overrides the user's. A file that is oversized, escapes its folder through a link, is not valid or does not
/// pass the checks is skipped with a diagnostic and never fails the rest.</summary>
internal sealed class BlueprintStore(string userDirectory)
{
    internal const int MaxFileSizeBytes = 64 * 1024, MaxBlueprintsPerSource = 128, MaxIdLength = 64, MaxNameLength = 120,
        MaxDescriptionLength = 500, MaxIconLength = 64, MaxLayoutLength = 128, MaxBranchLength = 256, MaxCommandLength = 4_096,
        MaxPromptTemplateLength = 16_384, MaxInputLength = 16_384;

    private const int MaxLinkHops = 40;

    internal static string DefaultUserDirectory { get; } =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config", "programa", "blueprints");

    internal static BlueprintStore Shared { get; } = new(DefaultUserDirectory);

    private static readonly JsonDocumentOptions JsonOptions = new() { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true };
    private static readonly StringComparison PathComparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

    internal BlueprintDiscovery Discover(string? repoRoot)
    {
        var found = new Collector();
        if (repoRoot?.Trim() is { Length: > 0 } raw)
        {
            var repo = Path.GetFullPath(ExpandTilde(raw));
            LoadDirectory(Path.Combine(repo, ".programa", "blueprints"), repo, BlueprintSource.Repo, found);
            LoadEmbedded(Path.Combine(repo, "programa.json"), repo, found);
        }
        LoadDirectory(userDirectory, null, BlueprintSource.User, found);

        var collation = CultureInfo.CurrentCulture.CompareInfo;
        const CompareOptions options = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace | CompareOptions.IgnoreWidth | CompareOptions.NumericOrdering;
        found.Resolved.Sort((left, right) =>
        {
            var byName = collation.Compare(left.Name, right.Name, options);
            return byName != 0 ? byName : string.CompareOrdinal(left.Id, right.Id);
        });
        return new BlueprintDiscovery(found.Resolved, found.Diagnostics);
    }

    internal Blueprint? Find(string id, string? repoRoot) => IsValidId(id) ? Discover(repoRoot).Find(id) : null;

    private sealed class Collector
    {
        internal List<Blueprint> Resolved { get; } = [];
        internal Dictionary<string, BlueprintSource> SeenById { get; } = new(StringComparer.Ordinal);
        internal List<BlueprintDiagnostic> Diagnostics { get; } = [];

        internal void Skip(BlueprintDiagnosticCode code, BlueprintSource source, string path, string message, string? id = null) =>
            Diagnostics.Add(new BlueprintDiagnostic(code, source, path, id, message));

        internal void AddUnique(Blueprint blueprint)
        {
            if (SeenById.TryGetValue(blueprint.Id, out var existing))
            {
                // A repository's blueprint overrides the user's without a diagnostic.
                if (existing == BlueprintSource.Repo && blueprint.Source == BlueprintSource.User) return;
                Skip(BlueprintDiagnosticCode.DuplicateId, blueprint.Source, blueprint.SourcePath ?? "",
                    $"Duplicate blueprint id '{blueprint.Id}' in {blueprint.Source.Wire()} blueprints; keeping earlier definition", blueprint.Id);
                return;
            }
            SeenById[blueprint.Id] = blueprint.Source;
            Resolved.Add(blueprint);
        }
    }

    // Validation

    /// <summary>A safe id: ASCII letters, digits and <c>. _ -</c>, at most 64 bytes, no leading dot and no <c>..</c>.</summary>
    internal static bool IsValidId(string id) =>
        id.Length > 0 && id.Length <= MaxIdLength && id != "." && id != ".." && !id.StartsWith('.') && !id.Contains("..", StringComparison.Ordinal)
        && id.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or '_' or '-');

    internal static bool IsValidLayoutName(string layout) =>
        layout.Trim() == layout && layout.Length > 0 && Encoding.UTF8.GetByteCount(layout) <= MaxLayoutLength && layout is not ("." or "..")
        && layout.IndexOfAny(['/', '\\']) < 0 && !layout.Contains("..", StringComparison.Ordinal) && !ContainsDisallowedCharacters(layout, allowNewlines: false);

    /// <summary>A branch git would take, and none that could pass for an option, a path or a revision expression.</summary>
    internal static bool IsValidBranchName(string branch)
    {
        if (branch.Length == 0 || branch.Trim() != branch || Encoding.UTF8.GetByteCount(branch) > MaxBranchLength) return false;
        if (branch.StartsWith('-') || branch.StartsWith('/') || branch.StartsWith('.') || branch.EndsWith('/') || branch.EndsWith('.') || branch.EndsWith(".lock", StringComparison.Ordinal)) return false;
        if (branch.Contains("..", StringComparison.Ordinal) || branch.Contains("//", StringComparison.Ordinal) || branch.Contains("@{", StringComparison.Ordinal) || branch.Contains('\\')) return false;
        if (ContainsDisallowedCharacters(branch, allowNewlines: false) || branch.IndexOfAny([' ', '\t', '~', '^', ':', '?', '*', '[']) >= 0) return false;
        return branch.Split('/').All(part => part.Length > 0 && !part.StartsWith('.') && !part.EndsWith(".lock", StringComparison.Ordinal));
    }

    /// <summary>NUL, control characters (but line breaks and tabs where <paramref name="allowNewlines"/>), and the
    /// invisible format and tag characters that can make text read as something other than what it runs.</summary>
    internal static bool ContainsDisallowedCharacters(string text, bool allowNewlines)
    {
        foreach (var rune in text.EnumerateRunes())
        {
            if (rune.Value == 0) return true;
            var category = Rune.GetUnicodeCategory(rune);
            if (category == UnicodeCategory.Format || rune.Value is >= 0xE0000 and <= 0xE007F) return true;
            if (category == UnicodeCategory.Control && !(allowNewlines && rune.Value is '\n' or '\t' or '\r')) return true;
        }
        return false;
    }

    /// <summary>Drops invisible format characters and trims, before a command is typed into a shell.</summary>
    internal static string SanitizeForExecution(string text)
    {
        var kept = new StringBuilder(text.Length);
        foreach (var rune in text.EnumerateRunes())
            if (Rune.GetUnicodeCategory(rune) != UnicodeCategory.Format && rune.Value is not (>= 0xE0000 and <= 0xE007F)) kept.Append(rune.ToString());
        return kept.ToString().Trim();
    }

    /// <summary>"~" and "~\x" or "~/x" are the user's profile folder.</summary>
    internal static string ExpandTilde(string path)
    {
        if (path != "~" && !path.StartsWith("~/", StringComparison.Ordinal) && !path.StartsWith(@"~\", StringComparison.Ordinal)) return path;
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), path[1..].TrimStart('/', '\\'));
    }

    /// <summary>The path with every link in it followed, as far as it exists.</summary>
    internal static string ResolveLinks(string path)
    {
        var full = Path.GetFullPath(path);
        var current = Path.GetPathRoot(full) ?? "";
        var pending = new LinkedList<string>(Parts(full[current.Length..]));
        for (var hops = 0; pending.First is { } first;)
        {
            pending.RemoveFirst();
            if (first.Value == ".") continue;
            if (first.Value == "..")
            {
                current = Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(current)) ?? current;
                continue;
            }
            var next = Path.Combine(current, first.Value);
            FileSystemInfo info = Directory.Exists(next) ? new DirectoryInfo(next) : new FileInfo(next);
            if (info.LinkTarget is not { } target)
            {
                current = next;
                continue;
            }
            if (++hops > MaxLinkHops) throw new IOException($"Too many levels of links in {path}");
            var destination = Path.GetFullPath(Path.IsPathRooted(target) ? target : Path.Combine(current, target));
            current = Path.GetPathRoot(destination) ?? "";
            foreach (var part in Parts(destination[current.Length..]).Reverse()) pending.AddFirst(part);
        }
        return current;

        static IEnumerable<string> Parts(string relative) => relative.Split([Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar], StringSplitOptions.RemoveEmptyEntries);
    }

    /// <summary>Whether <paramref name="candidate"/> is, once links are followed, strictly inside <paramref name="directory"/>.</summary>
    internal static bool IsContained(string candidate, string directory)
    {
        try
        {
            var resolvedDirectory = Path.TrimEndingDirectorySeparator(ResolveLinks(directory));
            var resolvedCandidate = Path.TrimEndingDirectorySeparator(ResolveLinks(candidate));
            if (string.Equals(resolvedCandidate, resolvedDirectory, PathComparison)) return false;
            var prefix = Path.EndsInDirectorySeparator(resolvedDirectory) ? resolvedDirectory : resolvedDirectory + Path.DirectorySeparatorChar;
            return resolvedCandidate.StartsWith(prefix, PathComparison);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
        {
            return false;
        }
    }

    // Loading

    private void LoadDirectory(string directory, string? containingRoot, BlueprintSource source, Collector found)
    {
        if (!Directory.Exists(directory)) return;
        // A repository's blueprints folder may not be a link out of the repository.
        if (containingRoot is not null && !IsContained(directory, containingRoot))
        {
            found.Skip(BlueprintDiagnosticCode.PathTraversal, source, directory, "Blueprints directory resolves outside repository root");
            return;
        }
        List<string> names;
        try
        {
            names = Directory.EnumerateFileSystemEntries(directory).Select(entry => Path.GetFileName(entry)).Where(name => name.EndsWith(".json", StringComparison.Ordinal)).ToList();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            found.Skip(BlueprintDiagnosticCode.UnreadableFile, source, directory, "Could not list blueprints directory");
            return;
        }
        names.Sort(StringComparer.Ordinal);

        var processed = 0;
        foreach (var name in names)
        {
            if (processed >= MaxBlueprintsPerSource)
            {
                found.Skip(BlueprintDiagnosticCode.LimitExceeded, source, directory, $"Exceeded maximum of {MaxBlueprintsPerSource} blueprints in directory");
                break;
            }
            processed++;
            var file = Path.Combine(directory, name);
            if (name.Contains("..", StringComparison.Ordinal) || name.AsSpan().IndexOfAny('/', '\\', '\0') >= 0)
            {
                found.Skip(BlueprintDiagnosticCode.PathTraversal, source, file, $"Rejected unsafe blueprint filename '{name}'");
                continue;
            }
            if (!IsContained(file, directory))
            {
                found.Skip(BlueprintDiagnosticCode.PathTraversal, source, file, "Blueprint file resolves outside blueprints directory");
                continue;
            }
            if (ReadFile(file, source, found) is not { } data || ParseDocument(data, file, source, found) is not { } document) continue;
            using (document)
            {
                var stem = name[..^".json".Length];
                Validate(document.RootElement, IsValidId(stem) ? stem : null, source, file, "Malformed blueprint JSON", found);
            }
        }
    }

    private void LoadEmbedded(string config, string repo, Collector found)
    {
        if (!File.Exists(config)) return;
        if (!IsContained(config, repo))
        {
            found.Skip(BlueprintDiagnosticCode.PathTraversal, BlueprintSource.Repo, config, "programa.json resolves outside repository root");
            return;
        }
        if (ReadFile(config, BlueprintSource.Repo, found) is not { } data || ParseDocument(data, config, BlueprintSource.Repo, found) is not { } document) return;
        using (document)
        {
            if (document.RootElement.ValueKind != JsonValueKind.Object || !document.RootElement.TryGetProperty("blueprints", out var blueprints) || blueprints.ValueKind == JsonValueKind.Null) return;
            if (blueprints.ValueKind != JsonValueKind.Array)
            {
                found.Skip(BlueprintDiagnosticCode.InvalidField, BlueprintSource.Repo, config, "'blueprints' in programa.json must be an array");
                return;
            }
            var index = 0;
            foreach (var item in blueprints.EnumerateArray())
            {
                if (index >= MaxBlueprintsPerSource)
                {
                    found.Skip(BlueprintDiagnosticCode.LimitExceeded, BlueprintSource.Repo, config, $"Exceeded maximum of {MaxBlueprintsPerSource} blueprints in programa.json");
                    break;
                }
                Validate(item, null, BlueprintSource.Repo, config, $"Malformed blueprint entry at blueprints[{index}] in programa.json", found);
                index++;
            }
        }
    }

    /// <summary>The file's bytes, if it is a regular file of 1 to 64 KB, reading no more than that.</summary>
    private static byte[]? ReadFile(string file, BlueprintSource source, Collector found)
    {
        try
        {
            var resolved = ResolveLinks(file);
            if (Directory.Exists(resolved))
            {
                found.Skip(BlueprintDiagnosticCode.NotRegularFile, source, file, "Blueprint entry is not a regular file");
                return null;
            }
            if (!File.Exists(resolved))
            {
                found.Skip(BlueprintDiagnosticCode.UnreadableFile, source, file, "Could not inspect blueprint file: it does not exist");
                return null;
            }
            using var stream = new FileStream(resolved, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            var buffer = new byte[MaxFileSizeBytes + 1];
            var count = 0;
            for (int read; count < buffer.Length && (read = stream.Read(buffer, count, buffer.Length - count)) > 0;) count += read;
            if (count > MaxFileSizeBytes)
            {
                found.Skip(BlueprintDiagnosticCode.FileTooLarge, source, file, $"Blueprint file exceeds maximum size of {MaxFileSizeBytes} bytes");
                return null;
            }
            if (count == 0)
            {
                found.Skip(BlueprintDiagnosticCode.EmptyFile, source, file, "Blueprint file is empty");
                return null;
            }
            return buffer[..count];
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or NotSupportedException)
        {
            found.Skip(BlueprintDiagnosticCode.UnreadableFile, source, file, $"Could not read blueprint file: {error.Message}");
            return null;
        }
    }

    /// <summary>The file as JSON with comments and trailing commas allowed; a file that repeats an object key is
    /// refused, since two readers could disagree about which value is real.</summary>
    private static JsonDocument? ParseDocument(byte[] data, string file, BlueprintSource source, Collector found)
    {
        JsonDocument document;
        // Windows editors often save UTF-8 with a byte order mark, which the JSON reader does not skip.
        var bom = data.AsSpan().StartsWith(Encoding.UTF8.Preamble) ? Encoding.UTF8.Preamble.Length : 0;
        try { document = JsonDocument.Parse(data.AsMemory(bom), JsonOptions); }
        catch (JsonException error)
        {
            found.Skip(BlueprintDiagnosticCode.MalformedJson, source, file, $"Invalid JSON syntax: {error.Message}");
            return null;
        }
        if (!HasDuplicateKey(document.RootElement)) return document;
        document.Dispose();
        found.Skip(BlueprintDiagnosticCode.DuplicateKey, source, file, "Blueprint JSON contains duplicate object keys");
        return null;
    }

    private static bool HasDuplicateKey(JsonElement element) => element.ValueKind switch
    {
        JsonValueKind.Object => element.EnumerateObject().GroupBy(property => property.Name, StringComparer.Ordinal).Any(group => group.Count() > 1)
            || element.EnumerateObject().Any(property => HasDuplicateKey(property.Value)),
        JsonValueKind.Array => element.EnumerateArray().Any(HasDuplicateKey),
        _ => false,
    };

    private sealed record Raw(int? SchemaVersion, string? Id, string? Name, string? Description, string? Icon, string? Mode, string? Layout,
        string? Provider, string? Command, string? PromptTemplate, string? BaseBranch, string? VerifyCommand);

    /// <summary>Every field is optional but must be the right type when present; unknown keys are ignored.</summary>
    private static Raw ReadRaw(JsonElement element)
    {
        if (element.ValueKind != JsonValueKind.Object) throw new FormatException("expected an object");
        string? Text(string key) =>
            !element.TryGetProperty(key, out var value) || value.ValueKind == JsonValueKind.Null ? null
            : value.ValueKind == JsonValueKind.String ? value.GetString() : throw new FormatException($"'{key}' must be a string");
        int? version = null;
        if (element.TryGetProperty("schemaVersion", out var number) && number.ValueKind != JsonValueKind.Null)
            version = number.ValueKind == JsonValueKind.Number && number.TryGetInt32(out var parsed) ? parsed : throw new FormatException("'schemaVersion' must be an integer");
        return new Raw(version, Text("id"), Text("name"), Text("description"), Text("icon"), Text("mode"), Text("layout"), Text("provider"),
            Text("command"), Text("promptTemplate"), Text("baseBranch"), Text("verifyCommand"));
    }

    private static void Validate(JsonElement element, string? fallbackId, BlueprintSource source, string path, string malformed, Collector found)
    {
        Raw raw;
        try { raw = ReadRaw(element); }
        catch (FormatException error)
        {
            found.Skip(BlueprintDiagnosticCode.MalformedJson, source, path, $"{malformed}: {error.Message}");
            return;
        }
        var (blueprint, failure) = Check(raw, fallbackId, source, path);
        if (blueprint is not null) found.AddUnique(blueprint);
        else found.Diagnostics.Add(failure!);
    }

    private static (Blueprint? Blueprint, BlueprintDiagnostic? Failure) Check(Raw raw, string? fallbackId, BlueprintSource source, string path)
    {
        (Blueprint?, BlueprintDiagnostic?) Fail(BlueprintDiagnosticCode code, string? id, string message) => (null, new BlueprintDiagnostic(code, source, path, id, message));

        var schemaVersion = raw.SchemaVersion ?? Blueprint.CurrentSchemaVersion;
        if (schemaVersion != Blueprint.CurrentSchemaVersion)
            return Fail(BlueprintDiagnosticCode.UnsupportedSchemaVersion, raw.Id, $"Unsupported blueprint schemaVersion {schemaVersion}");
        var id = raw.Id ?? fallbackId ?? "";
        if (!IsValidId(id))
            return Fail(BlueprintDiagnosticCode.InvalidId, raw.Id, $"Invalid blueprint id '{id}'; expected [a-zA-Z0-9._-] without traversal");
        var name = raw.Name?.Trim() ?? "";
        if (name.Length == 0 || Encoding.UTF8.GetByteCount(name) > MaxNameLength || ContainsDisallowedCharacters(name, allowNewlines: false))
            return Fail(BlueprintDiagnosticCode.InvalidField, id, $"Blueprint 'name' must be non-empty and at most {MaxNameLength} bytes");
        if (BlueprintNames.ParseMode(raw.Mode) is not { } mode)
            return Fail(BlueprintDiagnosticCode.InvalidField, id, "Invalid or missing blueprint 'mode'");

        // A text field is trimmed, empty means absent, and a present one must be within its limit and free of hidden characters.
        bool Text(string? value, int maxBytes, bool allowNewlines, out string? text)
        {
            text = value?.Trim() is { Length: > 0 } trimmed ? trimmed : null;
            return text is null || (Encoding.UTF8.GetByteCount(text) <= maxBytes && !ContainsDisallowedCharacters(text, allowNewlines));
        }
        (Blueprint?, BlueprintDiagnostic?) TooLong(string key) =>
            Fail(BlueprintDiagnosticCode.InvalidField, id, $"Blueprint '{key}' exceeds length limit or contains disallowed characters");

        if (!Text(raw.Description, MaxDescriptionLength, false, out var description)) return TooLong("description");
        if (!Text(raw.Icon, MaxIconLength, false, out var icon)) return TooLong("icon");

        string? layout = null;
        if (raw.Layout?.Trim() is { Length: > 0 } rawLayout)
        {
            if (!IsValidLayoutName(rawLayout)) return Fail(BlueprintDiagnosticCode.InvalidField, id, $"Blueprint 'layout' is invalid: '{rawLayout}'");
            layout = rawLayout;
        }

        BlueprintProvider? provider = null;
        if (raw.Provider?.Trim() is { Length: > 0 } rawProvider)
        {
            provider = BlueprintNames.ParseProvider(rawProvider);
            if (provider is null) return Fail(BlueprintDiagnosticCode.InvalidField, id, $"Unsupported blueprint 'provider': '{rawProvider}'");
        }

        if (!Text(raw.Command, MaxCommandLength, true, out var command)) return TooLong("command");
        if (!Text(raw.PromptTemplate, MaxPromptTemplateLength, true, out var promptTemplate)) return TooLong("promptTemplate");

        string? baseBranch = null;
        if (raw.BaseBranch?.Trim() is { Length: > 0 } rawBase)
        {
            if (!IsValidBranchName(rawBase)) return Fail(BlueprintDiagnosticCode.InvalidField, id, "Blueprint 'baseBranch' is not a valid git branch name");
            baseBranch = rawBase;
        }

        if (!Text(raw.VerifyCommand, MaxCommandLength, true, out var verifyCommand)) return TooLong("verifyCommand");

        return (new Blueprint
        {
            SchemaVersion = schemaVersion, Id = id, Name = name, Description = description, Icon = icon, Mode = mode, Layout = layout,
            Provider = provider, Command = command, PromptTemplate = promptTemplate, BaseBranch = baseBranch, VerifyCommand = verifyCommand,
            Source = source, SourcePath = path,
        }, null);
    }
}
