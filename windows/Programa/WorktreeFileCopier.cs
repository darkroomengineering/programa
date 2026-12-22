namespace Programa;

/// <summary>Copies the paths a repository lists in `worktreeSetup.copyIgnored` from its main checkout into
/// a new worktree, as macOS (Sources/WorktreeIgnoredFileCopier.swift), so ignored files such as `.env`
/// exist before an agent starts.
///
/// Every listed path is untrusted text. A path is copied only when it is relative, has no `..`
/// component and does not enter `.git`; its real location (symlinks and junctions resolved) is inside
/// the real source root; and its destination, with every folder created on the way, stays inside the
/// real destination root. Nothing in the destination is ever overwritten. Links found while walking a
/// listed folder are skipped, never followed. Only files the new worktree's branch git-ignores are
/// copied, so none shows up as untracked.</summary>
internal static class WorktreeFileCopier
{
    internal sealed record Problem(string Path, string Reason);

    internal sealed class Report
    {
        /// <summary>Worktree-relative paths (with `/`) of the files written into the worktree.</summary>
        internal List<string> CopiedPaths { get; } = [];
        /// <summary>Listed entries that produced at least one copied file.</summary>
        internal List<string> CopiedEntries { get; } = [];
        /// <summary>Files left alone because the worktree already had something at that path.</summary>
        internal int SkippedExistingCount { get; set; }
        /// <summary>Listed entries that do not exist in the main checkout.</summary>
        internal List<string> Missing { get; } = [];
        internal List<Problem> Problems { get; } = [];
        /// <summary>Set when the listed entries exceed the limits; nothing is copied then.</summary>
        internal string? LimitExceeded { get; set; }
        /// <summary>Set when git could not say which files it ignores; nothing is copied then.</summary>
        internal bool IgnoreCheckFailed { get; set; }

        internal bool IsEmpty => CopiedPaths.Count == 0 && SkippedExistingCount == 0 && Missing.Count == 0 && Problems.Count == 0
            && LimitExceeded is null && !IgnoreCheckFailed;

        internal Dictionary<string, object?> Payload() => new()
        {
            ["copied_files"] = CopiedPaths.Count,
            ["copied_entries"] = CopiedEntries,
            ["skipped_existing_files"] = SkippedExistingCount,
            ["missing"] = Missing,
            ["problems"] = Problems.Select(problem => new Dictionary<string, string> { ["path"] = problem.Path, ["reason"] = problem.Reason }).ToList(),
        };
    }

    /// <summary>What git said about the listed files: the ones it ignores, and the ones inside a submodule, which
    /// it cannot answer for.</summary>
    internal sealed record IgnoreCheck(HashSet<string> Ignored, HashSet<string> InsideSubmodule);

    internal sealed record Limits(int Files = 10_000, long Bytes = 1L << 30);

    /// <summary>The listed path as clean `a/b/c` components, or why it is refused.</summary>
    internal static (string? Path, string? Error) NormalizedRelativePath(string raw)
    {
        var trimmed = raw.Trim(' ', '\t');
        if (trimmed.Length == 0) return (null, "the path is empty");
        if (HasControlCharacter(trimmed)) return (null, "the path contains a control character");
        if (trimmed[0] is '/' or '~' or '\\' || trimmed.Length > 1 && trimmed[1] == ':') return (null, "the path must be relative to the repository");
        // A colon would name an alternate data stream or a device.
        if (trimmed.Contains(':')) return (null, "the path contains a control character");
        var components = trimmed.Split(['/', '\\'], StringSplitOptions.RemoveEmptyEntries).Where(part => part != ".").ToList();
        if (components.Count == 0) return (null, "the path is empty");
        if (components.Contains("..")) return (null, "the path must not contain \"..\"");
        if (components.Any(part => string.Equals(part, ".git", StringComparison.OrdinalIgnoreCase))) return (null, "the path must not be inside .git");
        return (string.Join('/', components), null);
    }

    /// <summary>Collects every file first, refuses the whole copy past <paramref name="limits"/>, drops files
    /// whose destination is unsafe or taken, asks <paramref name="ignoredPaths"/> once with the rest, then
    /// copies. <paramref name="ignoredPaths"/> returning null (git could not answer) copies nothing.</summary>
    internal static Report Copy(IReadOnlyList<string> entries, string sourceRoot, string destinationRoot, Limits? limits = null,
        Func<IReadOnlyList<string>, IgnoreCheck?>? ignoredPaths = null)
    {
        limits ??= new Limits();
        var report = new Report();
        if (RealPath(sourceRoot) is not { } realSource || RealPath(destinationRoot) is not { } realDestination)
        {
            foreach (var entry in entries) report.Problems.Add(new Problem(entry, "the source or destination folder is missing"));
            return report;
        }
        var walk = new Walk(limits);
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var entry in entries)
        {
            var (relative, error) = NormalizedRelativePath(entry);
            if (relative is null) report.Problems.Add(new Problem(entry, error!));
            else if (seen.Add(relative)) CollectListed(relative, realSource, walk, report);
            if (walk.OverLimit) break;
        }
        if (walk.OverLimit)
        {
            report.LimitExceeded = $"the listed files exceed {limits.Files} files or {limits.Bytes / (1024 * 1024)} MB, so nothing was copied";
            return report;
        }
        // Unsafe destinations go first: git refuses a whole check-ignore batch holding a path through a link.
        var candidates = new List<Walk.File>();
        foreach (var file in walk.Files)
        {
            var refusal = CheckDestination(file.Relative, realDestination);
            if (refusal is null) candidates.Add(file);
            else if (refusal.Length == 0) report.SkippedExistingCount++;
            else report.Problems.Add(new Problem(file.Relative, refusal));
        }
        if (ignoredPaths is not null && candidates.Count > 0)
        {
            if (ignoredPaths(candidates.Select(file => file.Relative).ToList()) is not { } check)
            {
                report.IgnoreCheckFailed = true;
                return report;
            }
            candidates.RemoveAll(file =>
            {
                if (check.InsideSubmodule.Contains(file.Relative))
                {
                    report.Problems.Add(new Problem(file.Relative, "the path is inside a submodule"));
                    return true;
                }
                if (check.Ignored.Contains(file.Relative)) return false;
                report.Problems.Add(new Problem(file.Relative, "the new worktree's branch does not git-ignore it"));
                return true;
            });
        }
        var withCopies = new HashSet<string>(StringComparer.Ordinal);
        foreach (var file in candidates)
            if (CopyFile(file.Source, file.Relative, realDestination, report)) withCopies.Add(file.Entry);
        report.CopiedEntries.AddRange(walk.EntryOrder.Where(withCopies.Contains));
        return report;
    }

    private sealed class Walk(Limits limits)
    {
        internal sealed record File(string Source, string Relative, string Entry);

        internal List<File> Files { get; } = [];
        internal List<string> EntryOrder { get; } = [];
        private long _bytes;
        internal bool OverLimit { get; private set; }

        internal void Add(File file, long size)
        {
            Files.Add(file);
            _bytes += size;
            OverLimit = Files.Count > limits.Files || _bytes > limits.Bytes;
        }
    }

    private static void CollectListed(string relative, string realSource, Walk walk, Report report)
    {
        var listed = Path.Combine(realSource, relative.Replace('/', '\\'));
        // A listed link is followed once, and only when it lands inside the repository.
        if (!Present(listed) || RealPath(listed) is not { } resolved)
        {
            report.Missing.Add(relative);
            return;
        }
        if (!IsInside(resolved, realSource) || IsInside(resolved, Path.Combine(realSource, ".git")) || SamePath(resolved, Path.Combine(realSource, ".git")))
        {
            report.Problems.Add(new Problem(relative, "the path resolves outside the repository"));
            return;
        }
        walk.EntryOrder.Add(relative);
        CollectResolved(resolved, relative, relative, walk, report);
    }

    private static void CollectResolved(string source, string relative, string entry, Walk walk, Report report)
    {
        if (walk.OverLimit) return;
        if (File.Exists(source))
        {
            walk.Add(new Walk.File(source, relative, entry), new FileInfo(source).Length);
            return;
        }
        if (!Directory.Exists(source))
        {
            report.Missing.Add(relative);
            return;
        }
        List<string> children;
        try { children = Directory.EnumerateFileSystemEntries(source).Select(Path.GetFileName).OfType<string>().Order(StringComparer.Ordinal).ToList(); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            report.Problems.Add(new Problem(relative, error.Message));
            return;
        }
        foreach (var child in children.Where(child => !string.Equals(child, ".git", StringComparison.OrdinalIgnoreCase)))
        {
            var childSource = Path.Combine(source, child);
            var childRelative = relative + "/" + child;
            // A name with a newline would forge lines in info/exclude and the dialog.
            if (HasControlCharacter(child))
            {
                report.Problems.Add(new Problem(relative, "the path contains a control character"));
                continue;
            }
            if (IsLink(childSource))
            {
                report.Problems.Add(new Problem(childRelative, "symlinks inside a folder are skipped"));
                continue;
            }
            CollectResolved(childSource, childRelative, entry, walk, report);
            if (walk.OverLimit) return;
        }
    }

    /// <summary>null when clear, "" when something is already there, else why it is refused. Creates nothing.</summary>
    private static string? CheckDestination(string relative, string realDestination)
    {
        var parts = relative.Split('/');
        var directory = realDestination;
        foreach (var part in parts[..^1])
        {
            directory = Path.Combine(directory, part);
            if (!Present(directory)) return null;
            if (FolderProblem(directory, realDestination) is { } reason) return reason;
        }
        return Present(Path.Combine(realDestination, relative.Replace('/', '\\'))) ? "" : null;
    }

    private static string? FolderProblem(string directory, string realDestination) =>
        IsLink(directory) ? $"the worktree has a symlink at {Path.GetRelativePath(realDestination, directory).Replace('\\', '/')}"
        : !Directory.Exists(directory) ? "the worktree has a file where a folder is needed"
        : null;

    /// <summary>Copies one file; true when it was written.</summary>
    private static bool CopyFile(string source, string relative, string realDestination, Report report)
    {
        var destination = Path.Combine(realDestination, relative.Replace('/', '\\'));
        var directory = realDestination;
        foreach (var part in relative.Split('/')[..^1])
        {
            directory = Path.Combine(directory, part);
            if (Present(directory))
            {
                if (FolderProblem(directory, realDestination) is { } reason)
                {
                    report.Problems.Add(new Problem(relative, reason));
                    return false;
                }
            }
            else
            {
                try { Directory.CreateDirectory(directory); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                {
                    report.Problems.Add(new Problem(relative, error.Message));
                    return false;
                }
            }
        }
        // SHORTCUT: path-based checks, then a path-based copy, as on macOS. ceiling: a process that swaps a
        // checked folder for a junction between the check below and File.Copy can redirect the write.
        // upgrade: open each folder with FILE_FLAG_OPEN_REPARSE_POINT handles when worktrees live in folders
        // other users or untrusted processes can write.
        var parent = Path.GetDirectoryName(destination)!;
        if (RealPath(parent) is not { } realParent || !(SamePath(realParent, realDestination) || IsInside(realParent, realDestination)))
        {
            report.Problems.Add(new Problem(relative, "the destination resolves outside the worktree"));
            return false;
        }
        if (Present(destination))
        {
            report.SkippedExistingCount++;
            return false;
        }
        try
        {
            // Fails when the destination appeared in the meantime, so nothing is ever replaced.
            File.Copy(source, destination, overwrite: false);
            report.CopiedPaths.Add(relative);
            return true;
        }
        catch (IOException) when (Present(destination))
        {
            report.SkippedExistingCount++;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            report.Problems.Add(new Problem(relative, error.Message));
        }
        return false;
    }

    private static bool HasControlCharacter(string text) => text.Any(c => c < '\x20' || c is >= '\x7F' and <= '\x9F');

    // Paths

    /// <summary>Whether anything, a broken link included, is at <paramref name="path"/>.</summary>
    private static bool Present(string path) => File.Exists(path) || Directory.Exists(path) || IsLink(path);

    /// <summary>A symbolic link or junction (not any reparse point: cloud placeholders are ordinary files).</summary>
    private static bool IsLink(string path)
    {
        try { return (Directory.Exists(path) ? new DirectoryInfo(path) : (FileSystemInfo)new FileInfo(path)).LinkTarget is not null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException) { return false; }
    }

    private static readonly char[] InvalidNameCharacters = Path.GetInvalidFileNameChars();

    /// <summary>The path with every link and junction on the way resolved and each name as the folder spells
    /// it (long names, not 8.3 ones such as RUNNER~1), or null when part of it is missing.</summary>
    internal static string? RealPath(string path, int depth = 0)
    {
        if (depth > 32) return null;
        try
        {
            var full = Path.GetFullPath(path);
            var root = Path.GetPathRoot(full)!;
            var current = root;
            foreach (var part in full[root.Length..].Split('\\', StringSplitOptions.RemoveEmptyEntries))
            {
                // The name is used as a search pattern, so a wildcard must not reach it.
                if (part.IndexOfAny(InvalidNameCharacters) >= 0) return null;
                if (new DirectoryInfo(current).EnumerateFileSystemInfos(part).FirstOrDefault() is not { } info) return null;
                var next = info.FullName;
                if (info.LinkTarget is not null)
                {
                    if (info.ResolveLinkTarget(returnFinalTarget: true) is not { } target || RealPath(target.FullName, depth + 1) is not { } resolved) return null;
                    next = resolved;
                }
                current = next;
            }
            return current.Length > root.Length ? current.TrimEnd('\\') : current;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { return null; }
    }

    private static bool IsInside(string path, string root) =>
        path.StartsWith(root.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase);

    private static bool SamePath(string a, string b) => string.Equals(a.TrimEnd('\\'), b.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);
}
