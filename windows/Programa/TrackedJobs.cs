namespace Programa;

/// <summary>A build, test or server shown in a workspace's sidebar row: one `programa run-job` reported
/// (<see cref="Pid"/> null, no ports), or a listening process the port scan found.</summary>
internal sealed record TrackedJob(string Id, string? SurfaceId, string Name, string State, uint? Pid, IReadOnlyList<int> Ports)
{
    internal static readonly string[] States = ["running", "succeeded", "failed", "exited"];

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

    /// <summary>`surface.report_job`: a new job starts as running with a name; a running one then ends once,
    /// from the tab that started it. Anything else is ignored, so repeats are safe. True when it changed.</summary>
    internal static bool Report(string workspaceId, string jobId, string surfaceId, string? name, string state)
    {
        var jobs = Of(workspaceId).ToList();
        var index = jobs.FindIndex(job => string.Equals(job.Id, jobId, StringComparison.OrdinalIgnoreCase));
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
            jobs.Insert(0, new TrackedJob(jobId, surfaceId, name, state, null, []));
        }
        return Store(workspaceId, jobs);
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
