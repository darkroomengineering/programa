using System.Runtime.InteropServices;

namespace Programa;

/// <summary>What the paired phone shows under Connected Computer, as macOS's MacAwakeStatus. The wire names stay the
/// macOS ones (the snapshot field is macAwakeStatus) so phones read them from either host.</summary>
internal enum AwakeStatus { KeepingAwake, CanSleep, Off }

/// <summary>Where the keeper is, as macOS's MacAwakeKeeper.State: off (app.keepMacAwake is false), free to sleep, or
/// holding the power request, with when the last agent went idle while a release waits out <see cref="AwakeKeeper.ReleaseDelay"/>.</summary>
internal readonly record struct AwakeState(bool Enabled, bool Holding, DateTimeOffset? IdleSince)
{
    internal static readonly AwakeState Off = new(false, false, null);

    internal AwakeStatus Status => !Enabled ? AwakeStatus.Off : Holding ? AwakeStatus.KeepingAwake : AwakeStatus.CanSleep;

    /// <summary>The next state: held while an agent works for a paired phone, released two minutes after the agent stops
    /// (it often starts again within seconds), and at once when no phone is paired any more or the setting is turned
    /// off.</summary>
    internal AwakeState Next(bool enabled, bool paired, bool agentIsActive, DateTimeOffset now)
    {
        if (!enabled) return Off;
        if (paired && agentIsActive) return new(true, true, null);
        if (!paired || !Holding) return new(true, false, null);
        var since = IdleSince ?? now;
        return now - since >= AwakeKeeper.ReleaseDelay ? new(true, false, null) : new(true, true, since);
    }
}

/// <summary>Keeps this PC from idle-sleeping while an agent works (or waits on you) and a phone is paired, so the phone
/// can still reach it, as macOS's MacAwakeKeeper. It is a system-required power request: the display may still turn
/// off, and closing the lid or choosing Sleep still sleeps the PC. `powercfg /requests` lists it while held.</summary>
internal static class AwakeKeeper
{
    internal static readonly TimeSpan ReleaseDelay = TimeSpan.FromSeconds(120);
    private static readonly TimeSpan CheckInterval = TimeSpan.FromSeconds(5);

    private static AwakeState _state = AwakeState.Off;
    private static volatile AwakeStatus _status = AwakeStatus.Off;
    private static IntPtr _request;
    private static Microsoft.UI.Dispatching.DispatcherQueueTimer? _timer;
    private static Func<bool>? _agentIsActive;

    /// <summary>Safe from any thread: what the phone's list snapshot reports.</summary>
    internal static AwakeStatus Status => _status;

    /// <summary>Checks every five seconds on the UI thread. Without a paired phone a check reads only settings.json.</summary>
    internal static void Start(Microsoft.UI.Dispatching.DispatcherQueue dispatcher, Func<bool> agentIsActive)
    {
        if (_timer is not null) return;
        _agentIsActive = agentIsActive;
        _timer = dispatcher.CreateTimer();
        _timer.Interval = CheckInterval;
        _timer.Tick += (_, _) => Evaluate();
        _timer.Start();
        // Removing the phone lets the PC sleep then, not at the next check.
        Companion.Changed += Evaluate;
        Evaluate();
    }

    /// <summary>At quit: lets the PC sleep again (Windows also drops the request when the process ends).</summary>
    internal static void Stop()
    {
        _timer?.Stop();
        Companion.Changed -= Evaluate;
        Apply(_state with { Holding = false, IdleSince = null });
    }

    private static void Evaluate()
    {
        if (_agentIsActive is not { } agentIsActive) return;
        var enabled = AppSettings.Load().KeepMacAwake;
        // A blocked agent counts: the phone is how its question gets answered.
        var paired = enabled && Companion.HasPairedPhone;
        Apply(_state.Next(enabled, paired, paired && agentIsActive(), DateTimeOffset.UtcNow));
    }

    private static void Apply(AwakeState next)
    {
        if (next.Holding != _state.Holding)
        {
            if (next.Holding && !Hold()) next = next with { Holding = false, IdleSince = null };
            else if (!next.Holding) Release();
        }
        _state = next;
        // The push stream compares each list answer with the last one sent, so the phone sees a change within a second.
        _status = next.Status;
    }

    private static bool Hold()
    {
        if (_request == IntPtr.Zero)
        {
            var context = new ReasonContext
            {
                Version = 0,
                Flags = PowerRequestContextSimpleString,
                SimpleReasonString = "Programa is keeping this PC awake while agents work for a paired phone",
            };
            var request = PowerCreateRequest(ref context);
            if (request == InvalidHandle || request == IntPtr.Zero)
            {
                LaunchLog.Write($"keep awake: could not create the power request ({Marshal.GetLastWin32Error()})");
                return false;
            }
            _request = request;
        }
        if (PowerSetRequest(_request, PowerRequestSystemRequired)) return true;
        LaunchLog.Write($"keep awake: could not set the power request ({Marshal.GetLastWin32Error()})");
        return false;
    }

    private static void Release()
    {
        if (_request != IntPtr.Zero) PowerClearRequest(_request, PowerRequestSystemRequired);
    }

    private const uint PowerRequestContextSimpleString = 0x1;
    private const int PowerRequestSystemRequired = 1;
    private static readonly IntPtr InvalidHandle = new(-1);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ReasonContext
    {
        public uint Version;
        public uint Flags;
        [MarshalAs(UnmanagedType.LPWStr)] public string SimpleReasonString;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr PowerCreateRequest(ref ReasonContext context);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PowerSetRequest(IntPtr request, int type);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PowerClearRequest(IntPtr request, int type);
}
