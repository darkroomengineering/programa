namespace Programa;

/// <summary>The macOS long-running command notification: a shell command that ran 30 seconds or
/// more and finished in a terminal you are not looking at posts one (LastCommandOutcome.swift).</summary>
internal static class LongCommand
{
    internal static readonly TimeSpan Threshold = TimeSpan.FromSeconds(30);

    /// <summary>"42s" under a minute, else "2m 14s", as macOS writes it.</summary>
    internal static string FormatDuration(TimeSpan duration)
    {
        var total = (long)Math.Round(duration.TotalSeconds, MidpointRounding.AwayFromZero);
        return total < 60 ? $"{total}s" : $"{total / 60}m {total % 60}s";
    }

    /// <summary>Whether a finished command is worth a notification: long enough, and not in a
    /// workspace whose agent reports through hooks (it announces itself).</summary>
    internal static bool Notifies(TimeSpan duration, bool workspaceHasHookAgent) =>
        duration >= Threshold && !workspaceHasHookAgent;

    /// <summary>"Failed (exit 2) after 1m 3s" for a nonzero exit, else "Finished in 42s".</summary>
    internal static string Body(int? exitCode, TimeSpan duration) => exitCode is { } code && code != 0
        ? string.Format(Localizer.Get("LongCommandFailed"), code, FormatDuration(duration))
        : string.Format(Localizer.Get("LongCommandSucceeded"), FormatDuration(duration));
}
