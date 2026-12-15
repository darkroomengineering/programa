using System.Text.Json;

namespace Programa;

internal enum CIProcessOutcome { Exited, TimedOut, LaunchFailed, StdoutLimitExceeded }

/// <summary>How a bounded subprocess ended (macOS CanonicalSubprocessResult): stdout and the exit status exist only for
/// <see cref="CIProcessOutcome.Exited"/>.</summary>
internal sealed record CIProcessResult(string? Stdout, int? ExitStatus, CIProcessOutcome Outcome);

/// <summary>Structured CI failure for a workspace's attention list and its one-tap delivery to the agent.</summary>
internal sealed record CIFailurePacket(string WorkspaceId, string SurfaceId, int PrNumber, string HeadSha, IReadOnlyList<string> FailingChecks,
    string LogExcerpt, string PromptText);

/// <summary>Fetches the failing checks and a scrubbed log excerpt with `gh`, under timeouts and output caps (macOS CIFailureFetcher).</summary>
internal static class CIFailureFetcher
{
    internal delegate CIProcessResult Runner(string[] arguments, string directory, TimeSpan timeout, int stdoutLimit);

    internal static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(10);
    internal const int DefaultStdoutLimit = 2 * 1024 * 1024;

    /// <summary>`gh` through the same bounded process runner the pull request lookup uses; a missing `gh` is a launch failure.</summary>
    internal static readonly Runner LiveRunner = (arguments, directory, timeout, stdoutLimit) =>
        PullRequests.GhExecutable is { } gh
            ? PullRequests.Capture(gh, directory, arguments, timeout, stdoutLimit)
            : new CIProcessResult(null, null, CIProcessOutcome.LaunchFailed);

    /// <summary>The failing check names and a scrubbed, capped failure log. Blocks; call it off the UI thread.</summary>
    internal static CIFailurePacket FetchPacket(string workspaceId, string surfaceId, int prNumber, string repoSlug, string headSha, string directory,
        int maxLogBytes = CIFailureLogScrubber.MaxLogExcerptBytes, Runner? runner = null)
    {
        runner ??= LiveRunner;
        IReadOnlyList<string> failingChecks = [];
        IReadOnlyList<string> runIds = [];
        var number = prNumber.ToString(System.Globalization.CultureInfo.InvariantCulture);

        if (IsRepositorySlug(repoSlug))
        {
            var checks = runner(["pr", "checks", number, "--repo", repoSlug, "--json", "name,bucket,state,link"], directory, DefaultTimeout, DefaultStdoutLimit);
            // gh pr checks exits 8 while checks are pending and 1 when one failed (macOS reads 0 and 8); the JSON reads either way.
            if (checks is { Outcome: CIProcessOutcome.Exited, ExitStatus: 0 or 1 or 8, Stdout: { } json })
                (failingChecks, runIds) = ParseFailingChecks(json);
        }

        var rawLog = "";
        if (IsRepositorySlug(repoSlug) && runIds.Count > 0)
        {
            var log = runner(["run", "view", runIds[0], "--repo", repoSlug, "--log-failed"], directory, DefaultTimeout, DefaultStdoutLimit);
            if (log is { Outcome: CIProcessOutcome.Exited, ExitStatus: 0, Stdout: { } stdout }) rawLog = stdout;
        }

        var excerpt = CIFailureLogScrubber.ExtractTail(rawLog, maxLogBytes);
        if (excerpt.Length == 0)
            excerpt = failingChecks.Count > 0
                ? CIFailureLogScrubber.ExtractTail($"Failing checks: {string.Join(", ", failingChecks)}. Failed run log unavailable.", maxLogBytes)
                : CIFailureLogScrubber.ExtractTail($"CI checks reported failing on PR #{prNumber}. Failed run log unavailable.", maxLogBytes);

        var prompt = CIFailureLogScrubber.BuildPromptText(prNumber, headSha, failingChecks, excerpt);
        return new CIFailurePacket(workspaceId, surfaceId, prNumber, headSha, failingChecks, excerpt, prompt);
    }

    /// <summary>`gh pr checks --json name,bucket,state,link` as the unique failing check names and the Actions run ids of their links.</summary>
    internal static (IReadOnlyList<string> Names, IReadOnlyList<string> RunIds) ParseFailingChecks(string json)
    {
        var names = new List<string>();
        var runIds = new List<string>();
        try
        {
            using var document = JsonDocument.Parse(json);
            if (document.RootElement.ValueKind != JsonValueKind.Array) return ([], []);
            foreach (var entry in document.RootElement.EnumerateArray())
            {
                if (entry.ValueKind != JsonValueKind.Object) continue;
                string? Field(string name) => entry.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
                var bucket = Field("bucket")?.Trim().ToLowerInvariant();
                var state = Field("state")?.Trim().ToLowerInvariant();
                if (!IsFailingCheck(bucket ?? state ?? "")) continue;
                var raw = Field("name")?.Trim() ?? "";
                var name = raw.Length == 0 ? "Unnamed check" : raw;
                if (!names.Contains(name)) names.Add(name);
                if (Field("link") is { } link && ExtractRunId(link) is { } runId && !runIds.Contains(runId)) runIds.Add(runId);
            }
        }
        catch (JsonException) { return ([], []); }
        return (names, runIds);
    }

    /// <summary>A strictly numeric GitHub Actions run id from a check's link, so it can never be read as an option.</summary>
    internal static string? ExtractRunId(string link)
    {
        if (!Uri.TryCreate(link.Trim(), UriKind.Absolute, out var uri) || uri.Scheme is not ("https" or "http") || uri.Host.Length == 0) return null;
        var parts = uri.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
        for (var index = 0; index + 2 < parts.Length; index++)
        {
            if (parts[index] != "actions" || parts[index + 1] != "runs") continue;
            var candidate = parts[index + 2];
            return candidate.Length is >= 1 and <= 20 && candidate.All(char.IsAsciiDigit) ? candidate : null;
        }
        return null;
    }

    /// <summary>`owner/name` as GitHub spells it, so it is safe after `--repo`.</summary>
    internal static bool IsRepositorySlug(string slug)
    {
        var parts = slug.Split('/');
        static bool Allowed(string part, string extra) => part.Length > 0 && part.All(c => char.IsAsciiLetterOrDigit(c) || extra.Contains(c));
        return parts.Length == 2 && Allowed(parts[0], "-") && Allowed(parts[1], "._-");
    }

    private static bool IsFailingCheck(string state) => state is "fail" or "failure" or "failed" or "error" or "timed_out" or "timedout"
        or "cancel" or "cancelled" or "canceled" or "action_required" or "startup_failure";
}
