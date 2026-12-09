using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;

namespace Programa;

/// <summary>One saved working tree under refs/programa/checkpoints/&lt;workspace&gt;/&lt;surface&gt;/&lt;seq&gt;.
/// <see cref="Kind"/> is "turn start" or "before revert". <see cref="ExpectedCommit"/> is the paired baseline: for a
/// turn start, the files as the turn left them; for a before revert, the files as the revert left them. A revert
/// undoes only what changed between the baseline and <see cref="Tree"/>, and needs one.</summary>
internal sealed record Checkpoint(string Ref, string Commit, string Tree, string Kind, string? ExpectedCommit = null);

/// <summary>Why a checkpoint could not be saved or restored, as macOS's ReviewCheckpointError.</summary>
internal enum CheckpointFailure { NotGitRepository, NotFound, TurnEndUnavailable, Conflicts, BlockedPaths, TooLarge, Git }

/// <summary>Turn checkpoints, as on macOS (Sources/ReviewCheckpointStore.swift). When an agent starts a turn, the
/// repository's files (tracked and untracked, .gitignore respected) are saved as a commit built in a temporary index,
/// so the real index, HEAD and branches are never touched. When the turn ends, what it changed is recorded: the
/// changes whose files were written during the turn. Reverting undoes only those, after saving the current files so
/// the revert can itself be undone, and stops at any file changed since unless you confirm it. Every call runs git
/// and blocks; callers hold <see cref="Gate"/>.</summary>
internal static class Checkpoints
{
    internal const string TurnStart = "turn start";
    internal const string BeforeRevert = "before revert";
    private const string RefRoot = "refs/programa/checkpoints";
    private const string SubjectPrefix = "programa checkpoint: ";
    private const string PairedSuffix = " (paired)";
    private const string BaselineSubject = "programa checkpoint baseline";
    private const string Gitlink = "160000";
    private const string Absent = "000000";
    private const int KeepCount = 20;
    private const int MaxChangedPaths = 500;
    private const long MaxUntrackedFileBytes = 10 * 1024 * 1024;
    private static readonly TimeSpan StaleAge = TimeSpan.FromDays(7);
    private static readonly TimeSpan TimestampMargin = TimeSpan.FromSeconds(1);
    /// <summary>Git work for checkpoints runs one call at a time, so two saves never race for a sequence number.</summary>
    internal static readonly SemaphoreSlim Gate = new(1, 1);

    internal sealed class CheckpointException(CheckpointFailure failure, string detail = "", IReadOnlyList<string>? paths = null) : Exception(detail)
    {
        internal CheckpointFailure Failure { get; } = failure;
        /// <summary>The conflicting or blocked paths, repository-relative with forward slashes.</summary>
        internal IReadOnlyList<string> Paths { get; } = paths ?? [];
    }

    private sealed record TreeChange(string Path, string OldMode, string NewMode, string OldObject, string NewObject)
    {
        internal bool DeletesPath => NewMode == Absent;
        internal bool IsGitlink => OldMode == Gitlink || NewMode == Gitlink;
    }

    internal static string Prefix(string workspaceId, string surfaceId) => $"{RefRoot}/{workspaceId}/{surfaceId}/";

    internal static string? RepoRoot(string directory)
    {
        if (!Directory.Exists(directory)) return null;
        var (code, output) = Git(directory, ["rev-parse", "--show-toplevel"]);
        return code == 0 ? Path.GetFullPath(output.Trim().Replace('/', '\\')) : null;
    }

    /// <summary>Saves the working tree, unless the newest checkpoint already holds it; null when the
    /// directory is not a repository. Throws when the files are over the limits.</summary>
    internal static Checkpoint? Save(string directory, string workspaceId, string surfaceId, string kind)
    {
        if (RepoRoot(directory) is not { } root) return null;
        return SaveStart(root, Prefix(workspaceId, surfaceId), workspaceId, kind);
    }

    /// <summary>One agent turn in one terminal: <see cref="Begin"/> saves its start, <see cref="Finish"/> records
    /// what it changed, which the revert needs.</summary>
    internal sealed class Turn(string directory, string workspaceId, string surfaceId, DateTimeOffset startedAt)
    {
        private (string Root, Checkpoint Checkpoint)? _start;

        internal Checkpoint? Begin()
        {
            if (RepoRoot(directory) is not { } root) return null;
            var checkpoint = SaveStart(root, Prefix(workspaceId, surfaceId), workspaceId, TurnStart);
            _start = (root, checkpoint);
            return checkpoint;
        }

        internal bool Finish(DateTimeOffset endedAt)
        {
            if (_start is not { } start) return false;
            _start = null;
            try { return RecordTurnEnd(start.Root, start.Checkpoint, startedAt, endedAt); }
            catch (CheckpointException) { return false; }
        }
    }

    /// <summary>The changes since the turn started whose files were written during it (the agent's, not yours
    /// before or after), saved as the turn start's paired baseline.</summary>
    private static bool RecordTurnEnd(string root, Checkpoint checkpoint, DateTimeOffset startedAt, DateTimeOffset endedAt)
    {
        if (checkpoint.Kind != TurnStart || checkpoint.ExpectedCommit is not null || startedAt > endedAt) return false;
        var captured = SnapshotTree(root, HeadCommit(root) is not null);
        var changes = TreeChanges(root, checkpoint.Tree, captured);
        // NTFS stamps a write with the coarse system clock, so a write just after the turn started can read as a
        // little before it. Anything earlier is in the start's tree already, so the margin takes nothing of yours.
        var from = startedAt - TimestampMargin;
        var turnChanges = changes.Where(change => !change.IsGitlink && ChangeTimestamp(change, root) is { } time && from <= time && time <= endedAt).ToList();
        string tree;
        if (turnChanges.Count == changes.Count) tree = captured;
        else if (turnChanges.Count == 0) tree = checkpoint.Tree;
        else
        {
            tree = ProjectedTree(root, checkpoint.Tree, turnChanges);
            if (!TreeChanges(root, checkpoint.Tree, tree).Select(change => change.Path).ToHashSet(StringComparer.Ordinal).SetEquals(turnChanges.Select(change => change.Path))) return false;
        }
        var end = MakeCommit(root, tree, BaselineSubject, null);
        var paired = MakeCommit(root, checkpoint.Tree, SubjectPrefix + checkpoint.Kind + PairedSuffix, end);
        return Git(root, ["update-ref", checkpoint.Ref, paired, checkpoint.Commit]).Code == 0;
    }

    /// <summary>The newest checkpoint of a surface, or null.</summary>
    internal static Checkpoint? Newest(string directory, string workspaceId, string surfaceId) =>
        RepoRoot(directory) is { } root ? List(root, Prefix(workspaceId, surfaceId)).FirstOrDefault() : null;

    /// <summary>Undoes what <paramref name="expected"/> recorded, as the newest checkpoint: a turn's changes, or a
    /// revert's. A file changed since then fails with <see cref="CheckpointFailure.Conflicts"/> unless it is in
    /// <paramref name="confirmed"/>. The current files are saved first, so the revert can be undone; a failure
    /// before that changes nothing. Only working-tree files change.</summary>
    internal static void Restore(string directory, string workspaceId, string surfaceId, Checkpoint expected, IReadOnlySet<string>? confirmed = null)
    {
        var root = RepoRoot(directory) ?? throw new CheckpointException(CheckpointFailure.NotGitRepository);
        var prefix = Prefix(workspaceId, surfaceId);
        var existing = List(root, prefix);
        var target = existing.FirstOrDefault(item => item.Ref == expected.Ref);
        if (target is null || target.Commit != expected.Commit) throw new CheckpointException(CheckpointFailure.NotFound);
        if (target.ExpectedCommit is not { } baseline) throw new CheckpointException(CheckpointFailure.TurnEndUnavailable);

        var scope = TreeChanges(root, baseline, target.Tree).Where(change => !change.IsGitlink).Select(change => change.Path).ToHashSet(StringComparer.Ordinal);
        if (scope.Count == 0) return;
        var current = SnapshotTree(root, HeadCommit(root) is not null);
        var changes = TreeChanges(root, current, target.Tree).Where(change => scope.Contains(change.Path)).ToList();
        if (changes.Count == 0) return;

        // A path changed since the baseline, or under or above one that did, is yours: it is overwritten only when confirmed.
        var later = TreeChanges(root, baseline, current);
        var laterPaths = later.Select(change => change.Path).ToHashSet(StringComparer.Ordinal);
        var laterParents = later.SelectMany(change => ParentPaths(change.Path)).ToHashSet(StringComparer.Ordinal);
        var conflicts = changes.Select(change => change.Path)
            .Where(path => laterPaths.Contains(path) || laterParents.Contains(path) || ParentPaths(path).Any(laterPaths.Contains))
            .Order(StringComparer.Ordinal).ToList();
        if (!conflicts.All(path => confirmed?.Contains(path) == true)) throw new CheckpointException(CheckpointFailure.Conflicts, "", conflicts);

        var deletes = changes.Where(change => change.DeletesPath).Select(change => change.Path).ToHashSet(StringComparer.Ordinal);
        var blocked = changes.Where(change => change.IsGitlink || !CanApply(change, root, deletes)).Select(change => change.Path).Order(StringComparer.Ordinal).ToList();
        if (blocked.Count > 0) throw new CheckpointException(CheckpointFailure.BlockedPaths, "", blocked);

        var projected = ProjectedTree(root, current, changes);
        if (!TreeChanges(root, current, projected).Select(change => change.Path).ToHashSet(StringComparer.Ordinal).SetEquals(changes.Select(change => change.Path)))
            throw new CheckpointException(CheckpointFailure.BlockedPaths, "", [.. changes.Select(change => change.Path).Order(StringComparer.Ordinal)]);
        var projectedCommit = MakeCommit(root, projected, BaselineSubject, null);
        // Undoing a revert offers the revert again, and the other way round.
        SaveCheckpoint(root, prefix, workspaceId, existing, current, target.Kind == BeforeRevert ? TurnStart : BeforeRevert, projectedCommit, paired: true);

        var lateConflicts = new List<string>();
        var undeleted = new List<string>();
        // Attribute files go last: restoring one earlier would change how the remaining files are hashed.
        static bool IsAttributes(TreeChange change) => change.Path == ".gitattributes" || change.Path.EndsWith("/.gitattributes", StringComparison.Ordinal);
        var order = changes.Where(change => !IsAttributes(change)).Concat(changes.Where(IsAttributes)).ToList();
        foreach (var change in order.Where(change => change.DeletesPath))
        {
            if (!MatchesSnapshot(change, root)) lateConflicts.Add(change.Path);
            else if (!RemoveFile(root, change.Path)) undeleted.Add(change.Path);
        }
        var writes = new List<string>();
        foreach (var change in order.Where(change => !change.DeletesPath))
        {
            if (MatchesSnapshot(change, root)) writes.Add(change.Path);
            else lateConflicts.Add(change.Path);
        }
        if (writes.Count > 0) Checkout(root, target.Tree, writes);
        if (lateConflicts.Count > 0) throw new CheckpointException(CheckpointFailure.Conflicts, "", [.. lateConflicts.Order(StringComparer.Ordinal)]);
        if (undeleted.Count > 0) throw new CheckpointException(CheckpointFailure.Git, $"could not remove {string.Join(", ", undeleted)}");
    }

    /// <summary>Deletes every checkpoint of a closed workspace in this directory's repository.</summary>
    internal static void DeleteWorkspace(string directory, string workspaceId)
    {
        if (RepoRoot(directory) is not { } root) return;
        var (code, refs) = Git(root, ["for-each-ref", "--format=%(refname)", $"{RefRoot}/{workspaceId}/"]);
        if (code != 0) return;
        foreach (var reference in refs.Split('\n', StringSplitOptions.RemoveEmptyEntries)) Git(root, ["update-ref", "-d", reference.Trim()]);
    }

    // ---- save

    private static string? HeadCommit(string root)
    {
        var (code, head) = Git(root, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]);
        return code == 0 && head.Trim().Length > 0 ? head.Trim() : null;
    }

    private static Checkpoint SaveStart(string root, string prefix, string workspaceId, string kind)
    {
        var existing = List(root, prefix);
        var head = HeadCommit(root);
        var tree = SnapshotTree(root, head is not null);
        if (existing.FirstOrDefault() is { } newest && newest.Tree == tree && newest.Kind == kind && newest.ExpectedCommit is null) return newest;
        return SaveCheckpoint(root, prefix, workspaceId, existing, tree, kind, head, paired: false);
    }

    private static string MakeCommit(string root, string tree, string subject, string? parent)
    {
        var arguments = new List<string> { "commit-tree", tree, "-m", subject };
        if (parent is not null) arguments.AddRange(["-p", parent]);
        var (code, commit) = Git(root, [.. arguments], new Dictionary<string, string>
        {
            // A repository without a git identity can still record checkpoints.
            ["GIT_AUTHOR_NAME"] = "Programa", ["GIT_AUTHOR_EMAIL"] = "checkpoints@programa.invalid",
            ["GIT_COMMITTER_NAME"] = "Programa", ["GIT_COMMITTER_EMAIL"] = "checkpoints@programa.invalid",
        });
        if (code != 0 || commit.Trim().Length == 0) throw new CheckpointException(CheckpointFailure.Git, "git commit-tree failed");
        return commit.Trim();
    }

    private static Checkpoint SaveCheckpoint(string root, string prefix, string workspaceId, List<Checkpoint> existing, string tree, string kind, string? parent, bool paired)
    {
        var commit = MakeCommit(root, tree, SubjectPrefix + kind + (paired ? PairedSuffix : ""), parent);
        var sequence = existing.Select(item => Sequence(item.Ref)).DefaultIfEmpty(0).Max() + 1;
        var reference = prefix + sequence.ToString("D6");
        // The empty old value makes update-ref refuse to overwrite an existing ref.
        if (Git(root, ["update-ref", reference, commit, ""]).Code != 0) throw new CheckpointException(CheckpointFailure.Git, "git update-ref failed");
        foreach (var old in List(root, prefix).Skip(KeepCount)) Git(root, ["update-ref", "-d", old.Ref]);
        PruneStale(root, workspaceId);
        return new Checkpoint(reference, commit, tree, kind, paired ? parent : null);
    }

    private static List<Checkpoint> List(string root, string prefix)
    {
        var (code, records) = Git(root, ["for-each-ref", "--sort=-refname", "--format=%(refname)%00%(objectname)%00%(tree)%00%(contents:subject)%00%(parent)", prefix]);
        if (code != 0) throw new CheckpointException(CheckpointFailure.Git, $"git for-each-ref {prefix} failed");
        var checkpoints = new List<Checkpoint>();
        foreach (var fields in records.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(line => line.Split('\0')))
        {
            if (fields.Length != 5 || Sequence(fields[0]) == 0) continue;
            var subject = fields[3];
            var paired = subject.EndsWith(PairedSuffix, StringComparison.Ordinal);
            var name = paired ? subject[..^PairedSuffix.Length] : subject;
            var kind = name.StartsWith(SubjectPrefix, StringComparison.Ordinal) && name[SubjectPrefix.Length..] is BeforeRevert ? BeforeRevert : TurnStart;
            checkpoints.Add(new Checkpoint(fields[0], fields[1], fields[2], kind, paired && fields[4].Trim().Length > 0 ? fields[4].Trim() : null));
        }
        return checkpoints;
    }

    private static int Sequence(string reference) =>
        reference.Split('/')[^1] is { Length: 6 } last && int.TryParse(last, out var number) ? number : 0;

    /// <summary>Other workspaces' checkpoints older than a week: a workspace closed while Programa
    /// was not running never deletes its own.</summary>
    private static void PruneStale(string root, string workspaceId)
    {
        var (code, records) = Git(root, ["for-each-ref", "--format=%(refname)%00%(committerdate:unix)", $"{RefRoot}/"]);
        if (code != 0) return;
        var cutoff = DateTimeOffset.UtcNow.Subtract(StaleAge).ToUnixTimeSeconds();
        foreach (var fields in records.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(line => line.Split('\0')))
            if (fields.Length == 2 && !fields[0].StartsWith($"{RefRoot}/{workspaceId}/", StringComparison.Ordinal) && long.TryParse(fields[1], out var time) && time < cutoff)
                Git(root, ["update-ref", "-d", fields[0]]);
    }

    /// <summary>The working tree as a tree object, through a temporary index seeded from the real one.</summary>
    private static string SnapshotTree(string root, bool hasHead)
    {
        var (statusCode, status) = Git(root, ["status", "--porcelain", "-z", "--untracked-files=all"]);
        if (statusCode != 0) throw new CheckpointException(CheckpointFailure.Git, "git status failed");
        if (status.Split('\0', StringSplitOptions.RemoveEmptyEntries).Length > MaxChangedPaths) throw new CheckpointException(CheckpointFailure.TooLarge);
        var (_, untracked) = Git(root, ["ls-files", "-z", "--others", "--exclude-standard"]);
        foreach (var path in untracked.Split('\0', StringSplitOptions.RemoveEmptyEntries))
        {
            var info = new FileInfo(Full(root, path));
            if (info.Exists && info.Length > MaxUntrackedFileBytes) throw new CheckpointException(CheckpointFailure.TooLarge);
        }
        return WithScratchIndex(root, environment =>
        {
            var (_, realIndex) = Git(root, ["rev-parse", "--git-path", "index"]);
            var realPath = Path.IsPathRooted(realIndex.Trim()) ? realIndex.Trim() : Path.Combine(root, realIndex.Trim());
            var seeded = false;
            try { if (File.Exists(realPath)) { File.Copy(realPath, environment["GIT_INDEX_FILE"]); seeded = true; } } catch (IOException) { }
            if (!seeded && hasHead && Git(root, ["read-tree", "HEAD"], environment).Code != 0) throw new CheckpointException(CheckpointFailure.Git, "git read-tree failed");
            if (Git(root, ["add", "-A"], environment).Code != 0) throw new CheckpointException(CheckpointFailure.Git, "git add failed");
            return WriteTree(root, environment);
        });
    }

    // ---- restore

    private static List<TreeChange> TreeChanges(string root, string from, string to)
    {
        var (code, raw) = Git(root, ["diff-tree", "-r", "-z", "--raw", "--no-renames", "--no-ext-diff", "--no-abbrev", from + "^{tree}", to + "^{tree}"]);
        if (code != 0) throw new CheckpointException(CheckpointFailure.Git, "git diff-tree failed");
        // Records are `:<old mode> <new mode> <old id> <new id> <status>` NUL `<path>` NUL.
        var fields = raw.Split('\0');
        var changes = new List<TreeChange>();
        for (var index = 0; index + 1 < fields.Length; index += 2)
        {
            var header = fields[index].Split(' ');
            if (header.Length != 5 || !header[0].StartsWith(':')) continue;
            changes.Add(new TreeChange(fields[index + 1], header[0][1..], header[1], header[2], header[3]));
        }
        return changes;
    }

    private static IEnumerable<string> ParentPaths(string path)
    {
        for (var index = path.IndexOf('/'); index >= 0; index = path.IndexOf('/', index + 1)) yield return path[..index];
    }

    private static string Full(string root, string path) => Path.Combine(root, path.Replace('/', '\\'));

    /// <summary>When a change was made: its file's last write (or creation, which a replaced file gets). A removed
    /// entry has none, so its nearest surviving folder, whose last write the removal set, dates it (or a later edit
    /// there, in which case the deletion is conservatively left out).</summary>
    private static DateTimeOffset? ChangeTimestamp(TreeChange change, string root)
    {
        FileSystemInfo info = new DirectoryInfo(root);
        if (!info.Exists) return null;
        foreach (var path in ParentPaths(change.Path).Append(change.Path))
        {
            var full = Full(root, path);
            FileSystemInfo entry = Directory.Exists(full) ? new DirectoryInfo(full) : new FileInfo(full);
            if (!entry.Exists)
            {
                if (!change.DeletesPath) return null;
                break;
            }
            info = entry;
            if (entry is FileInfo && path != change.Path)
            {
                if (!change.DeletesPath) return null;
                break;
            }
        }
        var latest = info.LastWriteTimeUtc > info.CreationTimeUtc ? info.LastWriteTimeUtc : info.CreationTimeUtc;
        return new DateTimeOffset(latest, TimeSpan.Zero);
    }

    /// <summary>Whether a change can be written without touching anything it does not name: no file stands where it
    /// needs a folder (unless that file goes too), and a folder in its way holds only what goes.</summary>
    private static bool CanApply(TreeChange change, string root, HashSet<string> deletes)
    {
        foreach (var parent in ParentPaths(change.Path))
            if (File.Exists(Full(root, parent))) return deletes.Contains(parent);
        var full = Full(root, change.Path);
        if (File.Exists(full)) return change.OldMode != Absent;
        if (!Directory.Exists(full)) return true;
        if (change.DeletesPath) return false;
        var entries = Directory.EnumerateFileSystemEntries(full, "*", SearchOption.AllDirectories)
            .Select(entry => change.Path + "/" + Path.GetRelativePath(full, entry).Replace('\\', '/')).ToList();
        return entries.Count > 0 && entries.All(path => deletes.Contains(path)
            || (Directory.Exists(Full(root, path)) && deletes.Any(deleted => deleted.StartsWith(path + "/", StringComparison.Ordinal))));
    }

    /// <summary><paramref name="current"/> with <paramref name="changes"/> applied, built in a scratch index.</summary>
    private static string ProjectedTree(string root, string current, List<TreeChange> changes)
    {
        var entries = new StringBuilder();
        foreach (var change in changes.Where(change => change.DeletesPath).Concat(changes.Where(change => !change.DeletesPath)))
            entries.Append(change.NewMode).Append(' ').Append(change.NewObject).Append('\t').Append(change.Path).Append('\0');
        return WithScratchIndex(root, environment =>
        {
            if (Git(root, ["read-tree", current], environment).Code != 0) throw new CheckpointException(CheckpointFailure.Git, "git read-tree failed");
            if (Git(root, ["update-index", "-z", "--index-info"], environment, entries.ToString()).Code != 0) throw new CheckpointException(CheckpointFailure.Git, "git update-index failed");
            return WriteTree(root, environment);
        });
    }

    /// <summary>Whether the file on disk is still what <paramref name="change"/> replaces: a later write makes it yours.</summary>
    private static bool MatchesSnapshot(TreeChange change, string root)
    {
        foreach (var parent in ParentPaths(change.Path))
        {
            var folder = Full(root, parent);
            if (Directory.Exists(folder)) continue;
            return !File.Exists(folder) && change.OldMode == Absent;
        }
        var full = Full(root, change.Path);
        if (Directory.Exists(full)) return false;
        var before = new FileInfo(full);
        if (!before.Exists) return change.OldMode == Absent;
        if (change.OldMode == Absent) return false;
        var (written, length) = (before.LastWriteTimeUtc, before.Length);
        string? id;
        if (change.OldMode == "120000" && before.LinkTarget is { } target)
        {
            var link = Encoding.UTF8.GetBytes(target.Replace('\\', '/'));
            var blob = Encoding.UTF8.GetBytes($"blob {link.Length}\0").Concat(link).ToArray();
            id = Convert.ToHexStringLower(change.OldObject.Length == 64 ? SHA256.HashData(blob) : SHA1.HashData(blob));
        }
        else if (change.OldMode.StartsWith("100", StringComparison.Ordinal) || change.OldMode == "120000")
        {
            // A link checked out without symlink support is a file holding its target, hashed as one.
            var (code, output) = Git(root, ["hash-object", "--path=" + change.Path, "--", change.Path]);
            id = code == 0 ? output.Trim() : null;
        }
        else return false;
        // A write while the hash was computed makes it a conflict too.
        var after = new FileInfo(full);
        return id == change.OldObject && after.Exists && after.LastWriteTimeUtc == written && after.Length == length;
    }

    /// <summary>`git checkout &lt;tree&gt; -- paths` through a throwaway index, so files are written with
    /// the repository's checkout rules while the real index stays as it is.</summary>
    private static void Checkout(string root, string tree, List<string> paths)
    {
        WithScratchIndex(root, environment =>
        {
            var list = environment["GIT_INDEX_FILE"] + ".paths";
            File.WriteAllText(list, string.Join('\0', paths), new UTF8Encoding(false));
            if (Git(root, ["--literal-pathspecs", "checkout", tree, $"--pathspec-from-file={list}", "--pathspec-file-nul"], environment).Code != 0)
                throw new CheckpointException(CheckpointFailure.Git, "git checkout failed");
            return string.Empty;
        });
    }

    /// <summary>Removes a file the checkpoint does not have, then the parent folders it leaves empty.
    /// False when it is still there; a missing file is success. Folders are never removed recursively.</summary>
    private static bool RemoveFile(string root, string path)
    {
        var full = Full(root, path);
        if (Directory.Exists(full)) return false;
        if (!File.Exists(full)) return true;
        try { File.Delete(full); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
        for (var parent = Path.GetDirectoryName(full); parent is not null && parent.Length > root.Length && !Directory.EnumerateFileSystemEntries(parent).Any(); parent = Path.GetDirectoryName(parent))
            Directory.Delete(parent);
        return true;
    }

    // ---- git

    private static T WithScratchIndex<T>(string root, Func<Dictionary<string, string>, T> work)
    {
        var scratch = Directory.CreateTempSubdirectory("programa-checkpoint-").FullName;
        try { return work(new Dictionary<string, string> { ["GIT_INDEX_FILE"] = Path.Combine(scratch, "index") }); }
        finally
        {
            try { Directory.Delete(scratch, recursive: true); } catch (IOException) { }
        }
    }

    private static string WriteTree(string root, Dictionary<string, string> environment)
    {
        var (code, tree) = Git(root, ["write-tree"], environment);
        if (code != 0 || tree.Trim().Length == 0) throw new CheckpointException(CheckpointFailure.Git, "git write-tree failed");
        return tree.Trim();
    }

    private static (int Code, string Output) Git(string directory, string[] arguments, Dictionary<string, string>? environment = null, string? input = null)
    {
        // Hooks never run for checkpoint work (checkout would run post-checkout).
        var start = new ProcessStartInfo("git")
        {
            WorkingDirectory = directory, CreateNoWindow = true, UseShellExecute = false,
            RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = input is not null, StandardOutputEncoding = Encoding.UTF8,
        };
        if (input is not null) start.StandardInputEncoding = new UTF8Encoding(false);
        foreach (var argument in new[] { "-c", "core.hooksPath=" + Path.Combine(Path.GetTempPath(), "programa-no-hooks"), "-c", "core.quotePath=false" }.Concat(arguments))
            start.ArgumentList.Add(argument);
        foreach (var (key, value) in environment ?? []) start.Environment[key] = value;
        try
        {
            using var process = Process.Start(start)!;
            if (input is not null)
            {
                process.StandardInput.Write(input);
                process.StandardInput.Close();
            }
            var error = process.StandardError.ReadToEndAsync();
            var output = process.StandardOutput.ReadToEnd();
            process.WaitForExit();
            _ = error.Result;
            return (process.ExitCode, output);
        }
        catch (System.ComponentModel.Win32Exception)
        {
            throw new CheckpointException(CheckpointFailure.Git, "git is not on PATH.");
        }
    }
}
