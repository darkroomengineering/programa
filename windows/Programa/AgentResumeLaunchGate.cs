using Microsoft.UI.Dispatching;

namespace Programa;

/// <summary>When the resumes held at launch may start, as macOS's AgentResumeGatePolicy: once the restored windows are
/// loaded and the UI thread has stayed responsive for a moment, and never later than <see cref="MaximumWait"/>.
/// Times are on one monotonic timeline.</summary>
/// <param name="HeldAt">When the first resume was held.</param>
/// <param name="QuietSince">The last sign of the launch still working: the restore finishing, a window not loaded yet,
/// or a heartbeat that came late because the UI thread was busy.</param>
internal readonly record struct ResumeGateClock(TimeSpan HeldAt, TimeSpan QuietSince)
{
    internal static readonly TimeSpan MaximumWait = TimeSpan.FromSeconds(10);
    internal static readonly TimeSpan QuietPeriod = TimeSpan.FromMilliseconds(500);
    internal static readonly TimeSpan HeartbeatInterval = TimeSpan.FromMilliseconds(100);
    /// <summary>How late a heartbeat may come before it counts as a stall.</summary>
    internal static readonly TimeSpan StallTolerance = TimeSpan.FromMilliseconds(50);

    internal bool MayOpen(TimeSpan now) => now - HeldAt >= MaximumWait || now - QuietSince >= QuietPeriod;

    internal ResumeGateClock AfterBeat(TimeSpan previousBeat, TimeSpan now, bool windowsLoading) =>
        windowsLoading || now - previousBeat > HeartbeatInterval + StallTolerance ? this with { QuietSince = now } : this;
}

/// <summary>Holds the resume lines of agents restored at launch until the restored windows have loaded
/// (app.resumeAgentsAfterRestore), as macOS's AgentResumeLaunchGate, so their start-up does not compete with the restore.
/// It exists only while a resume is held, and lives on the UI thread.
///
/// A held terminal starts its shell as usual; when the shell reaches its first prompt, the terminal leaves the write here
/// (<see cref="Defer"/>) instead of typing it. Releasing a terminal types the line, or, when its shell is not there yet,
/// lets the terminal type it at the prompt itself. The focused terminal is released at once, and any other input to a held
/// terminal releases it first, so nothing joins the resume line or runs before it.</summary>
internal sealed class AgentResumeLaunchGate(TimeSpan now)
{
    private sealed class Hold(string surfaceId)
    {
        internal string SurfaceId { get; } = surfaceId;
        /// <summary>Types the line; null until the shell can take it.</summary>
        internal Action? Write { get; set; }
    }

    /// <summary>The launch's gate while it holds a resume.</summary>
    internal static AgentResumeLaunchGate? Current { get; private set; }
    private static bool _restoring;
    private static DispatcherQueueTimer? _heartbeat;

    /// <summary>In the order the terminals were restored.</summary>
    private readonly List<Hold> _holds = [];
    private ResumeGateClock _clock = new(now, now);
    private TimeSpan _lastBeat = now;

    private static TimeSpan Now => TimeSpan.FromMilliseconds(Environment.TickCount64);

    // The launch

    /// <summary>The saved windows are about to open: resumes of terminals created until <see cref="RestoreCompleted"/> are held.</summary>
    internal static void RestoreStarted() => _restoring = true;

    /// <summary>Holds the terminal's resume line while the launch restores its windows; later ones start at their prompt.</summary>
    internal static void HoldAtLaunch(string surfaceId)
    {
        if (_restoring) (Current ??= new AgentResumeLaunchGate(Now)).Add(surfaceId);
    }

    /// <summary>Every saved window is open. The heartbeat starts here, and only when a resume is held.</summary>
    internal static void RestoreCompleted(DispatcherQueue dispatcher, Func<bool> windowsLoading, Func<string?> focusedSurface)
    {
        _restoring = false;
        if (Current is not { } gate) return;
        gate.Settle(Now);
        _heartbeat = dispatcher.CreateTimer();
        _heartbeat.Interval = ResumeGateClock.HeartbeatInterval;
        _heartbeat.Tick += (_, _) =>
        {
            if (gate.Beat(Now, windowsLoading(), focusedSurface())) End();
        };
        _heartbeat.Start();
    }

    /// <summary>At quit: types what is still held, so an agent whose shell the terminal host keeps is running at the next launch.</summary>
    internal static void Quit()
    {
        var gate = Current;
        End();
        gate?.Open();
    }

    private static void End()
    {
        _heartbeat?.Stop();
        _heartbeat = null;
        Current = null;
    }

    // One gate

    internal void Add(string surfaceId) => _holds.Add(new Hold(surfaceId));

    internal bool Holds(string surfaceId) => _holds.Any(hold => hold.SurfaceId == surfaceId);

    /// <summary>The restore finished: the quiet period counts from here.</summary>
    internal void Settle(TimeSpan now)
    {
        _clock = _clock with { QuietSince = now };
        _lastBeat = now;
    }

    /// <summary>The terminal's shell can take its line. True when the line is held, and <paramref name="write"/> kept for its release.</summary>
    internal bool Defer(string surfaceId, Action write)
    {
        if (_holds.Find(hold => hold.SurfaceId == surfaceId) is not { } held) return false;
        held.Write = write;
        return true;
    }

    /// <summary>Lets the terminal's line go now; false when it was not held.</summary>
    internal bool Release(string surfaceId)
    {
        if (_holds.Find(hold => hold.SurfaceId == surfaceId) is not { } held) return false;
        // Out of the list first: the write asks Defer again.
        _holds.Remove(held);
        held.Write?.Invoke();
        return true;
    }

    /// <summary>Forgets a terminal that closed, or whose shell was still running from before the launch.</summary>
    internal void Cancel(string surfaceId) => _holds.RemoveAll(hold => hold.SurfaceId == surfaceId);

    /// <summary>One heartbeat: releases the focused terminal, then everything once the launch has settled. True when
    /// nothing is held any more.</summary>
    internal bool Beat(TimeSpan now, bool windowsLoading, string? focusedSurface)
    {
        _clock = _clock.AfterBeat(_lastBeat, now, windowsLoading);
        _lastBeat = now;
        if (focusedSurface is not null) Release(focusedSurface);
        if (_clock.MayOpen(now)) Open();
        return _holds.Count == 0;
    }

    internal void Open()
    {
        foreach (var held in _holds.ToList()) Release(held.SurfaceId);
    }
}
