using System.ComponentModel;
using System.Diagnostics;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Programa;

/// <summary>A GitHub repository the phone named by its <c>owner/name</c> slug, as macOS's clone flow: GitHub CLI says
/// whether it exists and how it is shared, an existing checkout is found among the known roots and the developer
/// folder, and a clone goes into a folder that was free when the phone was shown it. The slug only ever reaches gh as
/// one argument; no shell parses it.</summary>
internal static partial class GitHubClone
{
    internal sealed record Inspection(GitHubRepoPreview? Preview, WorkspaceIssue? Issue);

    internal sealed record Cloned(string? Path, WorkspaceIssue? Issue);

    /// <summary>Runs a program with its arguments as an argument list; the seam the tests replace.</summary>
    internal delegate Task<(int Code, string Output, string Error)> Runner(string file, IReadOnlyList<string> arguments, CancellationToken cancellation);

    private const int MaximumSlugLength = 200;
    private const int MaximumScanDepth = 3;
    private const int MaximumScannedFolders = 4000;
    private static readonly TimeSpan InspectTimeout = TimeSpan.FromSeconds(30);
    private static readonly TimeSpan CloneTimeout = TimeSpan.FromMinutes(10);

    // \z, not $: .NET's $ also matches before a trailing newline.
    [GeneratedRegex(@"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z", RegexOptions.CultureInvariant)]
    private static partial Regex SlugPattern();

    /// <summary>An <c>owner/name</c> slug GitHub could hold: ASCII letters, digits, <c>-</c>, <c>_</c> and <c>.</c>, and
    /// neither part <c>.</c> or <c>..</c> (no folder outside the developer folder) or starting with <c>-</c> (never read
    /// by gh as an option).</summary>
    internal static bool IsValidSlug(string slug) =>
        slug.Length <= MaximumSlugLength && SlugPattern().IsMatch(slug) && slug.Split('/').All(part => part is not ("." or "..") && !part.StartsWith('-'));

    /// <summary>Where clones go: %USERPROFILE%\Developer, else %USERPROFILE%\source\repos when only that exists.</summary>
    internal static string DeveloperRoot(string home)
    {
        var developer = Path.Combine(home, "Developer");
        var visualStudio = Path.Combine(home, "source", "repos");
        return !Directory.Exists(developer) && Directory.Exists(visualStudio) ? visualStudio : developer;
    }

    internal static string Home => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    /// <summary>The two folders a clone may use, in order: <c>&lt;root&gt;\&lt;name&gt;</c>, then <c>&lt;root&gt;\&lt;name&gt;-&lt;owner&gt;</c>.</summary>
    internal static IReadOnlyList<string> Destinations(string slug, string root)
    {
        var (owner, name) = Split(slug);
        return [Path.Combine(root, name), Path.Combine(root, $"{name}-{owner}")];
    }

    private static (string Owner, string Name) Split(string slug)
    {
        var slash = slug.IndexOf('/');
        return (slug[..slash], slug[(slash + 1)..]);
    }

    internal static Task<Inspection> InspectGitHubRepoAsync(string slug, IReadOnlyList<string> knownRoots, CancellationToken ct) =>
        !IsValidSlug(slug) ? Task.FromResult(new Inspection(null, WorkspaceIssue.Invalid))
            : PullRequests.GhExecutable is { } gh ? InspectAsync(slug, knownRoots, Home, gh, RunAsync, ct)
            : Task.FromResult(new Inspection(null, WorkspaceIssue.GhUnavailable));

    internal static async Task<Inspection> InspectAsync(string slug, IReadOnlyList<string> knownRoots, string home, string gh, Runner run, CancellationToken ct)
    {
        if (!IsValidSlug(slug)) return new Inspection(null, WorkspaceIssue.Invalid);
        (int Code, string Output, string Error) result;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(InspectTimeout);
        try
        {
            result = await run(gh, ["repo", "view", $"github.com/{slug}", "--json", "id,nameWithOwner,visibility,isFork"], timeout.Token);
        }
        catch (OperationCanceledException) { return new Inspection(null, WorkspaceIssue.Unavailable); }
        catch (Exception error) when (error is Win32Exception or IOException or InvalidOperationException) { return new Inspection(null, WorkspaceIssue.GhUnavailable); }
        if (result.Code != 0) return new Inspection(null, WorkspaceIssue.NotFound);
        if (ParseView(result.Output) is not ({ } canonical, var visibility, var isFork) || !string.Equals(canonical, slug, StringComparison.OrdinalIgnoreCase))
            return new Inspection(null, WorkspaceIssue.NotFound);
        var root = DeveloperRoot(home);
        var existing = await Task.Run(() => FindCheckout(canonical, knownRoots, root), ct);
        var free = Destinations(canonical, root).FirstOrDefault(path => !Directory.Exists(path) && !File.Exists(path));
        if (free is null && existing is null) return new Inspection(null, WorkspaceIssue.DestinationTaken);
        return new Inspection(new GitHubRepoPreview(canonical, visibility, isFork, existing, free ?? Destinations(canonical, root)[0]), null);
    }

    /// <summary>gh's answer: the canonical slug, visibility and fork flag; null when it is not that shape.</summary>
    internal static (string Slug, GitHubVisibility Visibility, bool IsFork)? ParseView(string output)
    {
        try
        {
            using var document = JsonDocument.Parse(output);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("nameWithOwner", out var name) || name.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("visibility", out var shared) || shared.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("isFork", out var fork) || fork.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) return null;
            GitHubVisibility? visibility = shared.GetString() switch
            {
                "PUBLIC" => GitHubVisibility.Public,
                "PRIVATE" => GitHubVisibility.Private,
                "INTERNAL" => GitHubVisibility.Internal,
                _ => null,
            };
            var slug = name.GetString() ?? "";
            return visibility is { } known && IsValidSlug(slug) ? (slug, known, fork.GetBoolean()) : null;
        }
        catch (JsonException) { return null; }
    }

    /// <summary>A checkout whose origin is the repository: one of <paramref name="knownRoots"/>, else a folder up to three
    /// levels under the developer folder. Hidden folders are never entered.</summary>
    internal static string? FindCheckout(string slug, IReadOnlyList<string> knownRoots, string developerRoot)
    {
        foreach (var root in knownRoots)
            if (IsCheckoutOf(root, slug)) return root;
        if (!Directory.Exists(developerRoot)) return null;
        var visited = 0;
        var level = new List<string> { developerRoot };
        for (var depth = 0; depth < MaximumScanDepth && level.Count > 0; depth++)
        {
            var next = new List<string>();
            foreach (var folder in level)
            {
                IEnumerable<string> children;
                try { children = Directory.EnumerateDirectories(folder).ToList(); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { continue; }
                foreach (var child in children)
                {
                    if (++visited > MaximumScannedFolders) return null;
                    var leaf = Path.GetFileName(child);
                    if (leaf.StartsWith('.') || leaf.Equals("node_modules", StringComparison.OrdinalIgnoreCase)) continue;
                    if (Directory.Exists(Path.Combine(child, ".git")))
                    {
                        if (IsCheckoutOf(child, slug)) return child;
                        continue;
                    }
                    next.Add(child);
                }
            }
            level = next;
        }
        return null;
    }

    private static bool IsCheckoutOf(string folder, string slug) =>
        OriginUrl(folder) is { } url && SlugFromRemote(url) is { } found && string.Equals(found, slug, StringComparison.OrdinalIgnoreCase);

    /// <summary>The origin remote's URL from the checkout's <c>.git\config</c>, read without running git.</summary>
    internal static string? OriginUrl(string folder)
    {
        var config = Path.Combine(folder, ".git", "config");
        try
        {
            if (!File.Exists(config) || new FileInfo(config).Length > 256 * 1024) return null;
            var inOrigin = false;
            foreach (var raw in File.ReadLines(config))
            {
                var line = raw.Trim();
                if (line.StartsWith('[')) inOrigin = line.Replace(" ", "").Equals("[remote\"origin\"]", StringComparison.Ordinal);
                else if (inOrigin)
                {
                    var equals = line.IndexOf('=');
                    if (equals > 0 && line[..equals].Trim() == "url") return line[(equals + 1)..].Trim();
                }
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        return null;
    }

    /// <summary>The <c>owner/name</c> a GitHub remote URL names (https, ssh or scp form), or null for another host.</summary>
    internal static string? SlugFromRemote(string url)
    {
        var text = url.Trim();
        string? path = null;
        foreach (var prefix in new[] { "https://github.com/", "http://github.com/", "ssh://git@github.com/", "git://github.com/", "git@github.com:" })
            if (text.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) { path = text[prefix.Length..]; break; }
        if (path is null) return null;
        path = path.TrimEnd('/');
        if (path.EndsWith(".git", StringComparison.OrdinalIgnoreCase)) path = path[..^4];
        return IsValidSlug(path) ? path : null;
    }

    internal static Task<Cloned> CloneAsync(string slug, string expectedDestination, CancellationToken ct) =>
        PullRequests.GhExecutable is { } gh ? CloneAsync(slug, expectedDestination, Home, gh, RunAsync, ct)
            : Task.FromResult(new Cloned(null, IsValidSlug(slug) ? WorkspaceIssue.GhUnavailable : WorkspaceIssue.Invalid));

    /// <summary>Clones into <paramref name="expectedDestination"/> only when it is one of the folders the preview could
    /// offer and still free, then checks origin is the repository. Any failure removes the folder it made.</summary>
    internal static async Task<Cloned> CloneAsync(string slug, string expectedDestination, string home, string gh, Runner run, CancellationToken ct)
    {
        if (!IsValidSlug(slug) || !Path.IsPathFullyQualified(expectedDestination)) return new Cloned(null, WorkspaceIssue.Invalid);
        var destination = Path.GetFullPath(expectedDestination).TrimEnd('\\', '/');
        if (!Destinations(slug, DeveloperRoot(home)).Any(path => string.Equals(Path.GetFullPath(path), destination, StringComparison.OrdinalIgnoreCase)))
            return new Cloned(null, WorkspaceIssue.Invalid);
        try
        {
            if (Directory.Exists(destination) || File.Exists(destination)) return new Cloned(null, WorkspaceIssue.DestinationTaken);
            // CreateDirectory makes the developer folder too when it does not exist yet.
            Directory.CreateDirectory(destination);
            // Something else may have made it between the check and the create: an empty folder is ours.
            if (Directory.EnumerateFileSystemEntries(destination).Any()) return new Cloned(null, WorkspaceIssue.DestinationTaken);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return new Cloned(null, WorkspaceIssue.Storage); }
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(CloneTimeout);
        WorkspaceIssue? issue = null;
        try
        {
            var result = await run(gh, ["repo", "clone", slug, destination], timeout.Token);
            if (result.Code != 0) issue = WorkspaceIssue.CloneFailed;
            else if (OriginUrl(destination) is not { } origin || !string.Equals(SlugFromRemote(origin), slug, StringComparison.OrdinalIgnoreCase))
                issue = WorkspaceIssue.CloneFailed;
        }
        catch (OperationCanceledException) { issue = WorkspaceIssue.CloneFailed; }
        catch (Exception error) when (error is Win32Exception or IOException or InvalidOperationException) { issue = WorkspaceIssue.GhUnavailable; }
        if (issue is null) return new Cloned(destination, null);
        DeleteTree(destination);
        return new Cloned(null, issue);
    }

    /// <summary>Removes a folder git wrote, clearing the read-only flag git puts on its object files first.</summary>
    internal static void DeleteTree(string folder)
    {
        try
        {
            if (!Directory.Exists(folder)) return;
            foreach (var file in Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories))
                File.SetAttributes(file, FileAttributes.Normal);
            Directory.Delete(folder, recursive: true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            LaunchLog.Write($"Could not remove a failed clone: {error.GetType().Name}");
        }
    }

    private static async Task<(int Code, string Output, string Error)> RunAsync(string file, IReadOnlyList<string> arguments, CancellationToken cancellation)
    {
        var start = new ProcessStartInfo(file)
        {
            CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        // Never wait on a prompt nobody can see.
        start.Environment["GH_PROMPT_DISABLED"] = "1";
        start.Environment["GIT_TERMINAL_PROMPT"] = "0";
        using var process = Process.Start(start) ?? throw new InvalidOperationException("gh did not start.");
        var output = process.StandardOutput.ReadToEndAsync(cancellation);
        var error = process.StandardError.ReadToEndAsync(cancellation);
        try { await process.WaitForExitAsync(cancellation); }
        catch (OperationCanceledException)
        {
            try { process.Kill(entireProcessTree: true); }
            catch (InvalidOperationException) { }
            throw;
        }
        return (process.ExitCode, await output, await error);
    }
}
