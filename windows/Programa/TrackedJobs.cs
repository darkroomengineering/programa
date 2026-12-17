namespace Programa;

/// <summary>A build, test or server shown in a workspace's sidebar row: one `programa run-job` reported
/// (<see cref="Pid"/> null, no ports), or a listening process the port scan found. A run-job keeps the
/// <see cref="ReporterPid"/> of its wrapper and when it started, so one whose wrapper died without its
/// final report still ends.</summary>
internal sealed record TrackedJob(string Id, string? SurfaceId, string Name, string State, uint? Pid, IReadOnlyList<int> Ports, int? ReporterPid = null, DateTimeOffset? StartedAt = null)
{
    internal static readonly string[] States = ["running", "succeeded", "failed", "exited"];

    /// <summary>How long a run-job that named no wrapper pid may stay running before it reads exited.</summary>
    internal static readonly TimeSpan UnownedRunningLease = TimeSpan.FromHours(12);

    /// <summary>Whether a running run-job lost its wrapper, so no final report can come (macOS
    /// TrackedJob.isAbandoned). Liveness is by pid alone: a reused pid keeps it running until that process exits.</summary>
    internal bool IsAbandoned(DateTimeOffset now, Func<int, bool> isProcessAlive)
    {
        if (State != "running" || Pid is not null) return false;
        if (ReporterPid is { } reporter) return !isProcessAlive(reporter);
        return StartedAt is { } started && now - started > UnownedRunningLease;
    }

    /// <summary>Whether a process with this id runs; one Windows will not let us open still counts as running.</summary>
    internal static bool IsProcessAlive(int pid)
    {
        if (pid <= 0) return false;
        try
        {
            using var process = System.Diagnostics.Process.GetProcessById(pid);
            return !process.HasExited;
        }
        catch (ArgumentException) { return false; }
        catch (InvalidOperationException) { return false; }
        catch (System.ComponentModel.Win32Exception) { return true; }
    }

    internal object Json() => new { id = Id, surface_id = SurfaceId, name = Name, state = State, pid = Pid, ports = Ports };

    // A record's list compares by reference; jobs compare by their ports' values.
    public bool Equals(TrackedJob? other) =>
        other is not null && (Id, SurfaceId, Name, State, Pid) == (other.Id, other.SurfaceId, other.Name, other.State, other.Pid) && Ports.SequenceEqual(other.Ports);

    public override int GetHashCode() => HashCode.Combine(Id, State, Pid);
}

/// <summary>Each workspace's tracked jobs, as macOS (Sources/TrackedJob.swift): live jobs newest first,
/// then the two most recent outcomes. Lives on the UI thread with the windows.</summary>
internal static class TrackedJobs
{
    private const int OutcomeLimit = 2;
    private static readonly Dictionary<string, List<TrackedJob>> Workspaces = new(StringComparer.OrdinalIgnoreCase);

    internal static IReadOnlyList<TrackedJob> Of(string workspaceId) => Workspaces.GetValueOrDefault(workspaceId) ?? [];

    /// <summary>`surface.report_job`: a new job starts as running with a name in <paramref name="workspaceId"/>;
    /// a running one then ends once, from the tab that started it, in whichever workspace that tab has moved
    /// to since. Anything else is ignored, so repeats are safe. True when it changed.</summary>
    internal static bool Report(string workspaceId, string jobId, string surfaceId, string? name, string state, int? reporterPid = null, DateTimeOffset? now = null)
    {
        static bool Same(TrackedJob job, string id) => string.Equals(job.Id, id, StringComparison.OrdinalIgnoreCase);
        var owner = Workspaces.FirstOrDefault(item => item.Value.Any(job => Same(job, jobId))).Key ?? workspaceId;
        var jobs = Of(owner).ToList();
        var index = jobs.FindIndex(job => Same(job, jobId));
        if (index >= 0)
        {
            var job = jobs[index];
            if (job.SurfaceId != surfaceId || job.State != "running" || state == "running") return false;
            jobs.RemoveAt(index);
            jobs.Insert(0, job with { State = state });
        }
        else
        {
            if (state != "running" || name is null) return false;
            jobs.Insert(0, new TrackedJob(jobId, surfaceId, name, state, null, [], reporterPid, now ?? DateTimeOffset.UtcNow));
        }
        return Store(owner, jobs);
    }

    /// <summary>Marks running run-jobs whose wrapper is gone (killed, or its pipe lost) as exited, so they never
    /// stay running forever. True when anything changed.</summary>
    internal static bool ReapAbandoned(string workspaceId, DateTimeOffset now, Func<int, bool> isProcessAlive)
    {
        var jobs = Of(workspaceId);
        if (!jobs.Any(job => job.IsAbandoned(now, isProcessAlive))) return false;
        return Store(workspaceId, jobs.Select(job => job.IsAbandoned(now, isProcessAlive) ? job with { State = "exited" } : job).ToList());
    }

    /// <summary>Moves each run-job whose tab now lives in another workspace (a tab dragged to another workspace or
    /// window) to that workspace, so the tab's row keeps showing it and its final report still lands.
    /// <paramref name="surfaceWorkspaces"/> maps open tabs to their workspace. True when anything moved.</summary>
    internal static bool FollowSurfaces(IReadOnlyDictionary<string, string> surfaceWorkspaces)
    {
        var moved = Workspaces.SelectMany(item => item.Value.Select(job => (From: item.Key, Job: job)))
            .Where(item => item.Job.Pid is null && item.Job.SurfaceId is { } surface
                && surfaceWorkspaces.TryGetValue(surface, out var to) && !string.Equals(to, item.From, StringComparison.OrdinalIgnoreCase))
            .ToList();
        foreach (var (from, job) in moved)
        {
            var to = surfaceWorkspaces[job.SurfaceId!];
            Store(from, Of(from).Where(other => other.Id != job.Id).ToList());
            Store(to, [job, .. Of(to).Where(other => other.Id != job.Id)]);
        }
        return moved.Count > 0;
    }

    /// <summary>After a port scan: each listening process in the workspace is a running job (the same
    /// program under the same pid keeps its job), a server that stopped listening goes, and a run-job
    /// whose tab closed goes. True when anything changed.</summary>
    internal static bool UpdateServers(string workspaceId, IEnumerable<(string? SurfaceId, uint Pid, string Command, IReadOnlyList<int> Ports)> listeners, IReadOnlySet<string> openSurfaces)
    {
        var remaining = listeners.GroupBy(listener => listener.Pid)
            .ToDictionary(group => group.Key, group => (group.First().SurfaceId, group.First().Command, Ports: (IReadOnlyList<int>)group.SelectMany(item => item.Ports).Distinct().Order().ToList()));
        var kept = new List<TrackedJob>();
        foreach (var job in Of(workspaceId))
        {
            if (job.Pid is not { } pid || job.State != "running")
            {
                if (job.Pid is not null || job.SurfaceId is null || openSurfaces.Contains(job.SurfaceId)) kept.Add(job);
                continue;
            }
            if (remaining.TryGetValue(pid, out var listener) && listener.Command == job.Name)
            {
                remaining.Remove(pid);
                kept.Add(job with { SurfaceId = listener.SurfaceId, Ports = listener.Ports });
            }
        }
        var added = remaining.OrderBy(item => item.Key)
            .Select(item => new TrackedJob(Guid.NewGuid().ToString().ToUpperInvariant(), item.Value.SurfaceId, item.Value.Command, "running", item.Key, item.Value.Ports));
        return Store(workspaceId, [.. added, .. kept]);
    }

    private static bool Store(string workspaceId, List<TrackedJob> jobs)
    {
        var outcomes = OutcomeLimit;
        var next = jobs.Where(job => job.State == "running" || outcomes-- > 0).ToList();
        if (next.SequenceEqual(Of(workspaceId))) return false;
        if (next.Count == 0) Workspaces.Remove(workspaceId);
        else Workspaces[workspaceId] = next;
        return true;
    }

    /// <summary>The ports to show of <paramref name="ports"/>, at most three, and how many more there are.</summary>
    internal static (IReadOnlyList<int> Shown, int More) Capped(IReadOnlyList<int> ports) =>
        (ports.Take(VisiblePortLimit).ToList(), Math.Max(0, ports.Count - VisiblePortLimit));

    internal const int VisiblePortLimit = 3;
}
