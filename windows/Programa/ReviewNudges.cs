using System.Diagnostics;
using System.Text;

namespace Programa;

/// <summary>Uncommitted changes at one moment, as macOS's ReviewChangeFingerprint: which paths differ from HEAD
/// (untracked files included) and, up to 500 paths, what each holds, so a second edit to a dirty file counts.</summary>
internal sealed record ChangeFingerprint(IReadOnlySet<string> Paths, IReadOnlyDictionary<string, string>? Hashes)
{
    internal const int HashPathLimit = 500;

    /// <summary>Paths always compare; contents only when both sides were hashed.</summary>
    internal bool Differs(ChangeFingerprint baseline)
    {
        if (!Paths.SetEquals(baseline.Paths)) return true;
        if (Hashes is null || baseline.Hashes is null) return false;
        return Hashes.Count != baseline.Hashes.Count || Hashes.Any(pair => baseline.Hashes.GetValueOrDefault(pair.Key) != pair.Value);
    }

    /// <summary>The fingerprint of <paramref name="directory"/>'s repository, or null when it is not one or git
    /// failed, so a failed probe never reads as "no changes".</summary>
    internal static ChangeFingerprint? Of(string directory)
    {
        if (!Directory.Exists(directory)) return null;
        var (rootCode, root) = Git(directory, ["rev-parse", "--show-toplevel"]);
        if (rootCode != 0 || root.Trim().Length == 0) return null;
        var repo = root.Trim();
        var (statusCode, status) = Git(repo, ["status", "--porcelain", "-z", "--untracked-files=all"]);
        if (statusCode != 0) return null;
        var paths = StatusPaths(status);
        if (paths.Count > HashPathLimit) return new ChangeFingerprint(paths, null);
        var hashes = new Dictionary<string, string>(StringComparer.Ordinal);
        var hashable = new List<string>();
        foreach (var path in paths.Order(StringComparer.Ordinal))
        {
            // Deleted paths and folders (submodules) have nothing to hash.
            if (File.Exists(Path.Combine(repo, path.Replace('/', '\\')))) hashable.Add(path);
            else hashes[path] = string.Empty;
        }
        if (hashable.Count > 0)
        {
            // --no-filters hashes the bytes on disk without running clean or LFS filters.
            var (hashCode, output) = Git(repo, ["hash-object", "--no-filters", "--stdin-paths"], string.Join('\n', hashable) + "\n");
            var ids = output.Split('\n', StringSplitOptions.RemoveEmptyEntries);
            if (hashCode != 0 || ids.Length != hashable.Count) return new ChangeFingerprint(paths, null);
            for (var index = 0; index < ids.Length; index++) hashes[hashable[index]] = ids[index].Trim();
        }
        return new ChangeFingerprint(paths, hashes);
    }

    /// <summary>The paths of `git status --porcelain -z`: each record is "XY path", and a rename or copy is followed
    /// by its source path, which is not a change of its own.</summary>
    internal static HashSet<string> StatusPaths(string status)
    {
        var paths = new HashSet<string>(StringComparer.Ordinal);
        var records = status.Split('\0');
        for (var index = 0; index < records.Length; index++)
        {
            var record = records[index];
            if (record.Length < 4) continue;
            paths.Add(record[3..]);
            if (record[0] is 'R' or 'C' || record[1] is 'R' or 'C') index++;
        }
        return paths;
    }

    private static (int Code, string Output) Git(string directory, string[] arguments, string? input = null)
    {
        var start = new ProcessStartInfo("git")
        {
            WorkingDirectory = directory, CreateNoWindow = true, UseShellExecute = false,
            RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = input is not null, StandardOutputEncoding = Encoding.UTF8,
        };
        if (input is not null) start.StandardInputEncoding = new UTF8Encoding(false);
        foreach (var argument in new[] { "-c", "core.quotePath=false" }.Concat(arguments)) start.ArgumentList.Add(argument);
        try
        {
            using var process = Process.Start(start)!;
            var error = process.StandardError.ReadToEndAsync();
            var output = process.StandardOutput.ReadToEndAsync();
            Task? stdin = null;
            if (input is not null)
            {
                var inputStream = process.StandardInput;
                stdin = Task.Run(() =>
                {
                    inputStream.Write(input);
                    inputStream.Close();
                });
            }
            Task[] drains = stdin is null ? [output, error] : [stdin, output, error];
            if (!process.WaitForExit(10_000) || !Task.WaitAll(drains, 5_000))
            {
                try { process.Kill(entireProcessTree: true); } catch (InvalidOperationException) { }
                foreach (var drain in drains) _ = drain.ContinueWith(static t => _ = t.Exception, TaskContinuationOptions.OnlyOnFaulted);
                return (-1, string.Empty);
            }
            return (process.ExitCode, output.Result);
        }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or AggregateException or IOException or InvalidOperationException)
        {
            return (-1, string.Empty);
        }
    }
}

/// <summary>The sidebar's review nudge, as macOS's: when an agent's turn ends with its repository's uncommitted
/// changes different from when the turn started, the workspace row offers "N files changed · Review". A new turn in
/// that terminal drops its nudge; opening a review panel drops every nudge in the workspace. It never opens anything
/// itself. Probes run off the UI thread and land through <c>post</c>; a probe a newer edge superseded is dropped.</summary>
internal sealed class ReviewNudges(Func<string, ChangeFingerprint?> probe, Action<Action> post, Func<Func<ChangeFingerprint?>, Task<ChangeFingerprint?>> offThread)
{
    private sealed class TurnState
    {
        internal int Token;
        internal string? Directory;
        internal ChangeFingerprint? Baseline;
        internal int? Nudge;
    }

    private readonly Dictionary<string, TurnState> _turns = new(StringComparer.Ordinal);
    private int _tokens;

    /// <summary>A terminal's nudge changed.</summary>
    internal event Action<string>? Changed;

    /// <summary>A new turn (to Working, not from Needs input): the terminal's nudge goes and its baseline is probed.</summary>
    internal void TurnStarted(string surfaceId, string directory)
    {
        var hadNudge = _turns.GetValueOrDefault(surfaceId)?.Nudge is not null;
        var turn = _turns[surfaceId] = new TurnState { Token = ++_tokens, Directory = directory };
        if (hadNudge) Changed?.Invoke(surfaceId);
        Probe(surfaceId, turn, fingerprint => turn.Baseline = fingerprint);
    }

    /// <summary>The turn ended: the terminal is nudged when its changes moved since the baseline (any non-empty diff
    /// when the baseline is unknown).</summary>
    internal void TurnEnded(string surfaceId, string directory)
    {
        var previous = _turns.GetValueOrDefault(surfaceId);
        var turn = _turns[surfaceId] = new TurnState { Token = ++_tokens, Directory = directory, Baseline = previous?.Directory == directory ? previous.Baseline : null, Nudge = previous?.Nudge };
        Probe(surfaceId, turn, fingerprint =>
        {
            if (fingerprint is null) return;
            var changed = turn.Baseline is not { } baseline || fingerprint.Differs(baseline);
            var count = changed ? fingerprint.Paths.Count : 0;
            var nudge = count > 0 ? count : (int?)null;
            if (turn.Nudge == nudge) return;
            turn.Nudge = nudge;
            Changed?.Invoke(surfaceId);
        });
    }

    /// <summary>The terminal's nudge and turn are forgotten (it closed, or a review opened beside it).</summary>
    internal void Clear(string surfaceId)
    {
        if (_turns.Remove(surfaceId, out var turn) && turn.Nudge is not null) Changed?.Invoke(surfaceId);
    }

    /// <summary>The changed-file count the sidebar shows for a terminal, or null.</summary>
    internal int? Nudge(string surfaceId) => _turns.GetValueOrDefault(surfaceId)?.Nudge;

    /// <summary>The terminal a workspace's nudge opens: the largest diff, ties broken by id so the row does not flip.</summary>
    internal (string SurfaceId, int Files)? Target(IEnumerable<string> surfaceIds) =>
        surfaceIds.Select(id => (Id: id, Files: Nudge(id))).Where(item => item.Files is not null)
            .OrderByDescending(item => item.Files).ThenBy(item => item.Id, StringComparer.Ordinal)
            .Select(item => ((string, int)?)(item.Id, item.Files!.Value)).FirstOrDefault();

    private void Probe(string surfaceId, TurnState turn, Action<ChangeFingerprint?> settle)
    {
        var directory = turn.Directory!;
        _ = offThread(() => probe(directory)).ContinueWith(task =>
        {
            var fingerprint = task.IsCompletedSuccessfully ? task.Result : null;
            post(() =>
            {
                if (_turns.GetValueOrDefault(surfaceId) != turn) return;
                settle(fingerprint);
            });
        }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
    }
}
