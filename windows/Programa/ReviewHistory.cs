using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Programa;

internal sealed record ReviewHistory(
    int Version, string Project, string Revision, string DiffDigest, string Integrity,
    DateTimeOffset GeneratedAt, ReviewHistory.Finding[] Findings, int Truncated)
{
    internal sealed record Finding(
        string Id, string Status, bool Blocking, bool Regression, int Line, int Moves,
        string LastRevision, int Events);

    internal sealed record Event(
        string Kind, string Family, string Revision, string DiffDigest, DateTimeOffset At,
        string? Path, int? Line, string? Verdict, string? Reason, string? SupersededBy, string[] Refs,
        string? SourceRevision = null);

    internal sealed record Detail(
        int Version, string Project, string Revision, string DiffDigest, string Id,
        string Status, bool Blocking, Event[] History, int Truncated);

    internal static string? StatusKey(string status) => status switch
    {
        "open" => "ReviewHistoryOpen",
        "confirmed" => "ReviewHistoryConfirmed",
        "disputed" => "ReviewHistoryDisputed",
        "conflicted" => "ReviewHistoryConflicted",
        "fix-claimed" => "ReviewHistoryClaimed",
        "refuted" => "ReviewHistoryRefuted",
        "superseded" => "ReviewHistorySuperseded",
        "fix-verified" => "ReviewHistoryVerified",
        "stale-clearance" => "ReviewHistoryExpired",
        _ => null,
    };

    internal static bool Digest(string? value, int length = 64) =>
        value?.Length == length && value.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');
    internal static bool Commit(string? value) => Digest(value, 40) || Digest(value);
    internal static bool SafePath(string? value) => value is { Length: > 0 and <= 512 } &&
        !value.Any(c => char.IsControl(c) || c is '\\' or ':') &&
        value.Split('/').All(part => part is not ("" or "." or "..") &&
            !part.Equals(".git", StringComparison.OrdinalIgnoreCase));

    internal bool Valid => Version == 1 && Integrity == "ok" && Digest(Project) && Commit(Revision) &&
        Digest(DiffDigest) && GeneratedAt != default && Truncated >= 0 && Findings is {Length: <= 200} &&
        Findings.All(f => f != null && Digest(f.Id) && Commit(f.LastRevision) && f.Events > 0 &&
            f.Line > 0 && StatusKey(f.Status) != null) &&
        Findings.Select(f => f.Id).Distinct().Count() == Findings.Length;

    internal bool Accepts(Detail detail, Finding expected) =>
        Valid && detail.Version == Version && detail.Project == Project && detail.Revision == Revision &&
        detail.DiffDigest == DiffDigest && detail.Id == expected.Id && detail.Status == expected.Status &&
        detail.Blocking == expected.Blocking && detail.History is { Length: > 0 and <= 50 } &&
        detail.Truncated >= 0 && detail.Truncated == expected.Events - detail.History.Length &&
        detail.History.All(e => e != null && e.At != default && Commit(e.Revision) && Digest(e.DiffDigest) &&
            e.Family is "claude" or "codex" or "gemini" && e.Refs is { Length: <= 8 } &&
            e.Refs.All(r => r is { Length: <= 256 }) && e.Reason is null or { Length: <= 512 } &&
            (e.SupersededBy is null || Digest(e.SupersededBy)) &&
            (e.Kind switch {
                "observed" => SafePath(e.Path) && e.Line > 0 && e.Verdict == null &&
                    (e.SourceRevision == null || e.SourceRevision == e.Revision),
                "verdict" => e.Path == null && e.Verdict is "confirmed" or "refuted" or "disputed" or "superseded",
                "fix-claimed" or "fix-verified" => e.Path == null && e.Verdict == null,
                _ => false,
            })) && detail.History[^1].Revision == expected.LastRevision;
}

internal sealed class ReviewHistoryReader(string root, string? baseBranch, string author)
{
    private static readonly string Home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
    private static readonly string Git = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Git", "cmd", "git.exe");
    private static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };
#if PROGRAMA_WALKTHROUGHS

    /// <summary>The walkthrough build only (Walkthroughs/): answers Engine's `findings` query (root, author, detail id
    /// or null) with fixture JSON in place of running bun, so a scene reads synthetic history through the same checks.</summary>
    internal static Func<string, string, string?, string?>? EngineFixture { get; set; }
#endif

    private async Task<string?> Read(string executable, string[] arguments, bool allowBlocked = false)
    {
        if (!Path.IsPathFullyQualified(executable) || !File.Exists(executable)) return null;
        var start = new ProcessStartInfo(executable)
        {
            WorkingDirectory = root, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true,
        };
        foreach (var arg in arguments) start.ArgumentList.Add(arg);
        start.Environment.Clear();
        foreach (var key in new[] { "SystemRoot", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "TEMP", "TMP" })
            start.Environment[key] = Environment.GetEnvironmentVariable(key);
        start.Environment["HOME"] = Home;
        start.Environment["PATH"] = Path.GetDirectoryName(Git) + ";" + Environment.SystemDirectory;
        start.Environment["GIT_NO_LAZY_FETCH"] = "1";
        start.Environment["GIT_NO_REPLACE_OBJECTS"] = "1";
        start.Environment["GIT_OPTIONAL_LOCKS"] = "0";
        start.Environment["GIT_CONFIG_COUNT"] = "3";
        start.Environment["GIT_CONFIG_KEY_0"] = "core.fsmonitor";
        start.Environment["GIT_CONFIG_VALUE_0"] = "false";
        start.Environment["GIT_CONFIG_KEY_1"] = "safe.bareRepository";
        start.Environment["GIT_CONFIG_VALUE_1"] = "explicit";
        start.Environment["GIT_CONFIG_KEY_2"] = "core.untrackedCache";
        start.Environment["GIT_CONFIG_VALUE_2"] = "false";
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(8));
        using var process = Process.Start(start);
        if (process == null) return null;
        try
        {
            process.StandardInput.Close();
            var errors = process.StandardError.BaseStream.CopyToAsync(Stream.Null, timeout.Token);
            var bytes = new byte[512 * 1024 + 1];
            var count = await process.StandardOutput.BaseStream.ReadAtLeastAsync(bytes, bytes.Length, false, timeout.Token);
            if (count == bytes.Length) return null;
            await Task.WhenAll(errors, process.WaitForExitAsync(timeout.Token));
            if (process.ExitCode != 0 && !(allowBlocked && process.ExitCode == 1)) return null;
            return new UTF8Encoding(false, true).GetString(bytes, 0, count);
        }
        catch (DecoderFallbackException)
        {
            return null;
        }
        finally
        {
            if (!process.HasExited) process.Kill(entireProcessTree: true);
        }
    }

    private async Task<T?> Query<T>(string? detail = null) where T : class
    {
        if (author is not ("claude" or "codex" or "gemini") || !File.Exists(Git)) return null;
        if (baseBranch == null)
        {
            var config = await Read(Git, ["config", "--show-scope", "--name-only", "-z", "--list"]);
            if (!AllowsWorktreeDiff(config)) return null;
        }
#if PROGRAMA_WALKTHROUGHS
        if (EngineFixture is { } fixture)
            return detail != null && !ReviewHistory.Digest(detail) ? null
                : fixture(root, author, detail) is { } answer ? JsonSerializer.Deserialize<T>(answer, Json) : null;
#endif
        var source = new[] { ".claude", ".codex/darkroom/source", ".gemini/config/plugins/darkroom" }
            .Select(path => Path.Combine(Home, path, "src")).FirstOrDefault(path =>
                File.Exists(Path.Combine(path, "scripts", "independent-review.ts")) && File.Exists(Path.Combine(path, "bunfig.toml")));
        if (source == null) return null;
        var args = new List<string> { "--no-install", "--no-env-file", "--config=" + Path.Combine(source, "bunfig.toml"),
            Path.Combine(source, "scripts", "independent-review.ts"), "findings", "--author", author };
        if (detail != null)
        {
            if (!ReviewHistory.Digest(detail)) return null;
            args.AddRange(["--detail", detail]);
        }
        if (baseBranch != null)
        {
            if (baseBranch.Length is 0 or > 256 || baseBranch.StartsWith('-')) return null;
            args.AddRange(["--base", baseBranch]);
        }
        var text = await Read(Path.Combine(Home, ".bun", "bin", "bun.exe"), [.. args], detail == null);
        return text == null ? null : JsonSerializer.Deserialize<T>(text, Json);
    }

    // Computing an uncommitted patch can run repository-specified clean filters.
    internal static bool AllowsWorktreeDiff(string? keys)
    {
        if (keys == null) return false;
        var fields = keys.Split('\0');
        if (fields.Length % 2 != 1 || fields[^1] != "") return false;
        for (var i = 0; i + 1 < fields.Length; i += 2)
        {
            if (fields[i] is "global" or "system" or "command") continue;
            if (fields[i] is not ("local" or "worktree")) return false;
            if (fields[i+1].StartsWith("filter.", StringComparison.OrdinalIgnoreCase) ||
                fields[i+1].StartsWith("lfs.extension.", StringComparison.OrdinalIgnoreCase)) return false;
        }
        return true;
    }

    internal async Task<ReviewHistory?> Summary()
    {
        var summary = await Query<ReviewHistory>();
        return summary?.Valid == true ? summary : null;
    }

    internal async Task<ReviewHistory.Detail?> Details(ReviewHistory summary, ReviewHistory.Finding finding)
    {
        var detail = await Query<ReviewHistory.Detail>(finding.Id);
        return detail != null && summary.Accepts(detail, finding) ? detail : null;
    }

    // A literal Git tree lookup avoids opening worktree paths, symlinks or submodules.
    internal async Task<string?> Source(ReviewHistory.Event item, ReviewHistory.Detail detail)
    {
        if (item.Kind != "observed" || !ReviewHistory.SafePath(item.Path) || !ReviewHistory.Commit(item.Revision) ||
            item.SourceRevision != item.Revision || item.Revision != detail.Revision || item.DiffDigest != detail.DiffDigest ||
            item.Line is not int line || line <= 0) return null;
        if ((await Read(Git, ["cat-file", "-t", item.Revision]))?.Trim() != "commit") return null;
        var entry = await Read(Git, ["ls-tree", "--full-tree", "-z", item.Revision, "--", ":(literal)" + item.Path]);
        var parts = entry?.Split('\t', 2);
        if (parts?.Length != 2 || parts[1] != item.Path + "\0") return null;
        var fields = parts[0].Split(' ');
        if (fields.Length != 3 || fields[0] is not ("100644" or "100755") || fields[1] != "blob" ||
            !ReviewHistory.Commit(fields[2])) return null;
        var text = await Read(Git, ["cat-file", "blob", fields[2]]);
        if (text == null || text.Contains('\0') || text.Length > ReviewDiff.MaxBytesPerFile) return null;
        var lines = text.Split('\n');
        if (line > lines.Length) return null;
        return string.Join("\n", Enumerable.Range(Math.Max(1, line - 3), Math.Min(lines.Length, line + 3) - Math.Max(1, line - 3) + 1)
            .Select(i => $"{(i == line ? "›" : " ")} {i}  {lines[i - 1][..Math.Min(lines[i - 1].Length, 300)]}"));
    }
}

/// <summary>Which finding the review history shows, as macOS's ReviewHistoryView.Selection: the findings list stays
/// on screen in every state, so the finding just activated keeps keyboard focus while its details load.</summary>
internal abstract record ReviewHistorySelection
{
    internal sealed record None : ReviewHistorySelection;
    internal sealed record Loading(string Id, int Request) : ReviewHistorySelection;
    /// <summary>The finding's details no longer match the review; only that finding says so.</summary>
    internal sealed record Stale(string Id) : ReviewHistorySelection;
    internal sealed record Loaded(ReviewHistory.Detail Detail, string? Snippet) : ReviewHistorySelection;

    /// <summary>The selection once request <paramref name="request"/> for <paramref name="id"/> finished, or null when
    /// another request replaced it and its result must be dropped.</summary>
    internal static ReviewHistorySelection? Settle(ReviewHistorySelection current, string id, int request,
        ReviewHistory.Detail? detail, string? snippet) =>
        current is Loading loading && loading.Id == id && loading.Request == request
            ? detail is null ? new Stale(id) : new Loaded(detail, snippet)
            : null;

    /// <summary>What a finding's button reads: its status, id, line and flags, or, when its details are stale, its id
    /// and the stale message in place of a decision that may no longer hold (macOS's spokenLabel).</summary>
    internal static string Label(ReviewHistory.Finding item, bool stale, Func<string, string> text)
    {
        if (stale) return $"#{item.Id[..8]} · {text("ReviewHistoryStale")}";
        var parts = new List<string> { text(ReviewHistory.StatusKey(item.Status)!), "#" + item.Id[..8], $"{text("ReviewHistoryLine")} {item.Line}" };
        if (item.Blocking) parts.Insert(0, text("ReviewHistoryBlocker"));
        if (item.Regression) parts.Add(text("ReviewHistoryRegression"));
        if (item.Moves > 0) parts.Add(text("ReviewHistoryMoved"));
        return string.Join(" · ", parts);
    }
}
