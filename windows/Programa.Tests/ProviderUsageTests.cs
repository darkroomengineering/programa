using System.Diagnostics;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class ProviderUsageTests
{
    private static string Claude(string fiveHour = "17", string fiveReset = "\"1785171600\"", string sevenDay = "3", string updated = "1785168986314") =>
        $$"""{"five_hour":{"used_percentage":{{fiveHour}},"resets_at":{{fiveReset}}},"seven_day":{"used_percentage":{{sevenDay}},"resets_at":"1785664800"},"updated_at":{{updated}}}""";

    [TestMethod]
    public void TheClaudeCacheParsesWithItsMixedUnits()
    {
        var (result, updated) = ProviderUsage.ParseClaude(Claude())!.Value;
        CollectionAssert.AreEqual(new[] { "session", "weekly" }, result.Windows.Select(window => window.Kind).ToArray());
        Assert.AreEqual(17, result.Windows[0].UsedPercent);
        // resets_at is epoch seconds in a string, updated_at epoch milliseconds in a number.
        Assert.AreEqual(1_785_171_600, result.Windows[0].ResetsAt!.Value.ToUnixTimeSeconds());
        Assert.AreEqual(1_785_168_986, updated.ToUnixTimeSeconds());
        Assert.AreEqual(100, ProviderUsage.ParseClaude(Claude(fiveHour: "140"))!.Value.Result.Windows[0].UsedPercent);
        Assert.AreEqual("claude.seven_day", ProviderUsage.ParseClaude("""{"seven_day":{"used_percentage":3,"resets_at":"1785664800"},"updated_at":1}""")!.Value.Result.Windows.Single().Id);

        foreach (var broken in new[] { "{not json", "", """{"updated_at":1}""", Claude(fiveHour: "\"17\""), Claude(fiveReset: "\"soon\""), Claude(fiveReset: "1785171600"), Claude(fiveReset: "\"1e300\""), Claude(updated: "\"x\"") })
            Assert.IsNull(ProviderUsage.ParseClaude(broken), broken);
    }

    private string _root = string.Empty;
    private int _files;

    [TestInitialize]
    public void Setup() => _root = Directory.CreateTempSubdirectory("programa-usage-").FullName;

    [TestCleanup]
    public void Cleanup() => Directory.Delete(_root, recursive: true);

    /// <summary>A stand-in `claude` whose `auth status --json` prints <paramref name="body"/>.</summary>
    private string FakeClaude(string body)
    {
        var path = Path.Combine(_root, $"claude-{++_files}.cmd");
        File.WriteAllText(path, "@echo off\r\n" + body + "\r\n");
        return path;
    }

    private string Cache(string text)
    {
        var path = Path.Combine(_root, $"rate-limits-{++_files}.json");
        File.WriteAllText(path, text);
        return path;
    }

    [TestMethod]
    public async Task ClaudeKeepsItsSectionWhileInstalled()
    {
        var now = DateTimeOffset.FromUnixTimeMilliseconds(1_785_168_986_314 + 60_000);
        var fresh = Cache(Claude());
        var timeout = TimeSpan.FromSeconds(10);
        var signedIn = FakeClaude("""echo {"loggedIn": true, "email": "a@b.c", "subscriptionType": "max"}""");
        var available = await ProviderUsage.FetchClaudeAsync(signedIn, fresh, timeout, now, default);
        Assert.AreEqual("available", available.State);
        Assert.AreEqual("max", available.Summary?.Plan, "the plan heads the section");
        Assert.IsNull((await ProviderUsage.FetchClaudeAsync(FakeClaude("""echo {"loggedIn": true, "subscriptionType": " "}"""), fresh, timeout, now, default)).Summary);

        // Signed out exits non-zero but still answers: Claude says so instead of disappearing.
        var signedOut = await ProviderUsage.FetchClaudeAsync(FakeClaude("echo {\"loggedIn\": false}\r\nexit /b 1"), fresh, timeout, now, default);
        Assert.AreEqual(("failed", "claudeSignedOut"), (signedOut.State, signedOut.Error));
        var garbage = await ProviderUsage.FetchClaudeAsync(FakeClaude("echo nope"), fresh, timeout, now, default);
        Assert.AreEqual(("failed", "claudeRead"), (garbage.State, garbage.Error));
        var missing = await ProviderUsage.FetchClaudeAsync(signedIn, Path.Combine(_root, "none.json"), timeout, now, default);
        Assert.AreEqual(("failed", "claudeNoActiveWindow"), (missing.State, missing.Error));
        Assert.AreEqual("unavailable", (await ProviderUsage.FetchClaudeAsync(null, fresh, timeout, now, default)).State, "not installed");
        Assert.AreEqual("unavailable", (await ProviderUsage.FetchClaudeAsync(signedIn, _root, timeout, now, default)).State, "a folder is never read");
        var invalid = await ProviderUsage.FetchClaudeAsync(signedIn, Cache("{not json"), timeout, now, default);
        Assert.AreEqual(("failed", "claudeInvalid"), (invalid.State, invalid.Error));
        Assert.AreEqual("claudeInvalid", (await ProviderUsage.FetchClaudeAsync(signedIn, Cache(Claude()), timeout, now.AddMinutes(-5), default)).Error, "written in the future");
    }

    [TestMethod]
    public async Task AnIdleClaudeCacheKeepsItsActiveWindows()
    {
        var updated = DateTimeOffset.FromUnixTimeMilliseconds(1_785_168_986_314);
        var cache = Cache(Claude());
        var signedIn = FakeClaude("""echo {"loggedIn": true}""");
        var timeout = TimeSpan.FromSeconds(10);
        // Two hours idle: the 5 hour window (reset 1785171600) has passed, the weekly one (1785664800) has not.
        var idle = await ProviderUsage.FetchClaudeAsync(signedIn, cache, timeout, updated.AddHours(2), default);
        Assert.AreEqual("available", idle.State);
        Assert.AreEqual("claude.seven_day", idle.Windows.Single().Id);
        // Every window reset, or the cache is older than a week: signed in, waiting for a turn.
        var reset = await ProviderUsage.FetchClaudeAsync(signedIn, cache, timeout, DateTimeOffset.FromUnixTimeSeconds(1_785_664_800), default);
        Assert.AreEqual(("failed", "claudeNoActiveWindow"), (reset.State, reset.Error));
        var later = Cache($$"""{"seven_day":{"used_percentage":3,"resets_at":"1795664800"},"updated_at":1785168986314}""");
        var old = await ProviderUsage.FetchClaudeAsync(signedIn, later, timeout, updated.AddDays(8), default);
        Assert.AreEqual(("failed", "claudeNoActiveWindow"), (old.State, old.Error));
        Assert.AreEqual("available", (await ProviderUsage.FetchClaudeAsync(signedIn, later, timeout, updated.AddDays(6), default)).State);
    }

    [TestMethod]
    public async Task AHungClaudeAuthCheckHoldsItsTimeLimit()
    {
        var now = DateTimeOffset.FromUnixTimeMilliseconds(1_785_168_986_314 + 60_000);
        var fresh = Cache(Claude());
        var clock = Stopwatch.StartNew();
        var hung = await ProviderUsage.FetchClaudeAsync(FakeClaude("ping -n 30 127.0.0.1 >nul"), fresh, TimeSpan.FromSeconds(1), now, default);
        Assert.AreEqual("failed", hung.State);
        Assert.IsLessThan(10, clock.Elapsed.TotalSeconds, "the time limit holds");
    }

    private const string Account = """{"id":1,"result":{"account":{"type":"chatgpt","email":"person@example.com","planType":"pro"},"requiresOpenaiAuth":true}}""";

    private static string Rate(string result) => $$"""{"id":2,"result":{{result}}}""";

    [TestMethod]
    public void CodexUsesTheUnifiedWindowsAndItsPlan()
    {
        var result = ProviderUsage.ParseCodex(Account, Rate("""
            {"rateLimits":{"limitId":"codex","planType":"pro","primary":{"usedPercent":-4,"windowDurationMins":300,"resetsAt":1785171600},
              "secondary":{"usedPercent":124,"windowDurationMins":10080,"resetsAt":1785664800},"credits":{"hasCredits":true,"balance":"12.50","unlimited":false}},
             "rateLimitsByLimitId":{"codex_bengalfox":{"primary":{"usedPercent":77,"windowDurationMins":300,"resetsAt":1785175200}}},
             "rateLimitResetCredits":{"availableCount":3,"credits":[]}}
            """));
        Assert.AreEqual("available", result.State);
        Assert.AreEqual(("window", 0, "weekly", 100), (result.Windows[0].Kind, result.Windows[0].UsedPercent, result.Windows[1].Kind, result.Windows[1].UsedPercent));
        Assert.AreEqual(new UsageSummary("pro", false, "12.50", 3), result.Summary);
        Assert.AreEqual(("duration", 43_200), (ProviderUsage.ParseCodex(Account, Rate("""{"rateLimits":{"primary":{"usedPercent":1,"windowDurationMins":43200,"resetsAt":1}}}""")).Windows[0].Kind, 43_200));

        // With no unified aggregate, the "codex" bucket is used, never a model-specific one.
        var bucket = """{"primary":{"usedPercent":11,"windowDurationMins":300,"resetsAt":1785171600}}""";
        Assert.AreEqual(11, ProviderUsage.ParseCodex(Account, Rate("""{"rateLimits":null,"rateLimitsByLimitId":{"codex":""" + bucket + ""","other":{"primary":{"usedPercent":77,"windowDurationMins":300,"resetsAt":1}}}}""")).Windows.Single().UsedPercent);
        Assert.AreEqual(11, ProviderUsage.ParseCodex(Account, Rate("""{"rateLimitsByLimitId":{"codex":""" + bucket + "}}")).Windows.Single().UsedPercent);

        Assert.AreEqual("unavailable", ProviderUsage.ParseCodex("""{"id":1,"result":{"account":null}}""", Rate("""{"rateLimits":null,"rateLimitsByLimitId":{}}""")).State, "signed out");
        Assert.AreEqual("unavailable", ProviderUsage.ParseCodex(Account, Rate("""{"rateLimits":{"primary":null,"secondary":null}}""")).State, "no windows");
        foreach (var broken in new[]
        {
            ("{not json", Rate("""{"rateLimits":null}""")),
            (Account, Rate("""{"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300}}}""")),
            (Account, Rate("""{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":1e100}}}""")),
            (Account, """{"id":2,"error":{"message":"x"}}"""),
        })
            Assert.AreEqual(("failed", "codexInvalid"), (ProviderUsage.ParseCodex(broken.Item1, broken.Item2).State, ProviderUsage.ParseCodex(broken.Item1, broken.Item2).Error), broken.Item2);
    }

    private static string PowerShell => Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");

    [TestMethod]
    public async Task TheAppServerIsAskedForUsageOnlyAfterItInitializes()
    {
        // Windows Stopwatch uses the same performance counter across processes. Persist
        // each phase separately because the reader can kill the server at any point.
        string TracePath(string name) => Path.Combine(_root, name + ".ticks");
        string Prologue(string name) => $"""
            $entered = [Diagnostics.Stopwatch]::GetTimestamp()
            $trace = '{TracePath(name).Replace("'", "''")}'
            [IO.File]::WriteAllText("$trace.entered", "$entered")
            $first = [Console]::In.ReadLine()
            [IO.File]::WriteAllText("$trace.received", "$([Diagnostics.Stopwatch]::GetTimestamp())")
            """ + "\n";
        string Timing(string name, long start, long returned)
        {
            string Milliseconds(long ticks) => $"{Stopwatch.GetElapsedTime(start, ticks).TotalMilliseconds:F0}ms";
            string At(string phase)
            {
                try
                {
                    if (long.TryParse(File.ReadAllText($"{TracePath(name)}.{phase}"), out var ticks) &&
                        ticks >= start && ticks <= returned) return Milliseconds(ticks);
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
                return "unavailable";
            }
            return $" PowerShell entered at {At("entered")}, initialize received at {At("received")}, final reply ready at {At("ready")}. FetchCodexAsync returned at {Milliseconds(returned)}.";
        }

        // Answers initialize, then expects exactly initialized, account/read and account/rateLimits/read.
        var server = Prologue("success") + """
            if ($first -notmatch '"method":"initialize"') { exit 3 }
            [Console]::Out.WriteLine('{"id":0,"result":{"userAgent":"x"}}'); [Console]::Out.Flush()
            $methods = 1..3 | ForEach-Object { ([Console]::In.ReadLine() | ConvertFrom-Json).method }
            if (($methods -join ',') -ne 'initialized,account/read,account/rateLimits/read') { exit 4 }
            [Console]::Out.WriteLine('{"jsonrpc":"2.0","method":"note","params":{}}')
            [Console]::Out.WriteLine('{"id":1,"result":{"account":{"type":"chatgpt","email":"person@example.com"}}}')
            [IO.File]::WriteAllText("$trace.ready", "$([Diagnostics.Stopwatch]::GetTimestamp())")
            [Console]::Out.WriteLine('{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":24,"windowDurationMins":300,"resetsAt":1785171600},"secondary":{"usedPercent":31,"windowDurationMins":10080,"resetsAt":1785664800}}}}')
            [Console]::Out.Flush()
            Start-Sleep -Seconds 30
            """;
        var start = Stopwatch.GetTimestamp();
        var clock = Stopwatch.StartNew();
        var result = await ProviderUsage.FetchCodexAsync(PowerShell, ["-NoProfile", "-NonInteractive", "-Command", server], TimeSpan.FromSeconds(20), default);
        var returned = Stopwatch.GetTimestamp();
        Assert.AreEqual("available", result.State, $"{result.Error}{Timing("success", start, returned)}");
        CollectionAssert.AreEqual(new[] { 76, 69 }, result.Windows.Select(window => 100 - window.UsedPercent).ToArray());
        Assert.IsLessThan(15, clock.Elapsed.TotalSeconds, "a server that stays up is stopped once both answers arrive." + Timing("success", start, returned));

        var refusal = Prologue("refusal") + """
            [IO.File]::WriteAllText("$trace.ready", "$([Diagnostics.Stopwatch]::GetTimestamp())")
            [Console]::Out.WriteLine('{"id":0,"error":{"message":"no"}}'); [Console]::Out.Flush()
            Start-Sleep -Seconds 30
            """;
        start = Stopwatch.GetTimestamp();
        clock.Restart();
        var refused = await ProviderUsage.FetchCodexAsync(PowerShell, ["-NoProfile", "-NonInteractive", "-Command", refusal], TimeSpan.FromSeconds(20), default);
        returned = Stopwatch.GetTimestamp();
        Assert.AreEqual(("failed", "codexRead"), (refused.State, refused.Error), $"{Timing("refusal", start, returned)}");
        Assert.IsLessThan(15, clock.Elapsed.TotalSeconds, "an initialize error ends the read without waiting out the limit." + Timing("refusal", start, returned));
    }

    [TestMethod]
    public async Task AHungCodexAppServerHoldsItsTimeLimit()
    {
        var server = Path.Combine(_root, $"codex-{++_files}.cmd");
        File.WriteAllText(server, "@echo off\r\nping -n 30 127.0.0.1 >nul\r\n");
        var clock = Stopwatch.StartNew();
        var hung = await ProviderUsage.FetchCodexAsync(server, ["app-server"], TimeSpan.FromSeconds(1), default);
        Assert.AreEqual(("failed", "codexRead"), (hung.State, hung.Error));
        Assert.IsTrue(clock.Elapsed >= TimeSpan.FromMilliseconds(500), "the child held stdout open until the deadline");
        Assert.IsLessThan(10, clock.Elapsed.TotalSeconds, "a server that keeps stdout open is stopped at the time limit");
    }

    private static string Antigravity(string buckets = """{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.25,"reset_time":"2026-07-27T18:00:00Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}""", string status = "SUCCESS") =>
        $$$$"""{"status":"{{{{status}}}}","response":"ignored","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{{{{buckets}}}}]},{"name":"Claude","buckets":[{"id":"claude-flex","name":"Flex","remaining_fraction":0.904}]}]}}}""";

    [TestMethod]
    public void AntigravityUsageParsesItsGroupsAndBuckets()
    {
        var result = ProviderUsage.ParseAntigravity(Antigravity());
        Assert.AreEqual(("antigravity", "available"), (result.Provider, result.State));
        CollectionAssert.AreEqual(new[] { "antigravity.gemini-weekly", "antigravity.gemini-5h", "antigravity.claude-flex" }, result.Windows.Select(window => window.Id).ToArray());
        var weekly = result.Windows[0];
        Assert.AreEqual(("weekly", 10_080, 75, "Gemini"), (weekly.Kind, weekly.Minutes, weekly.UsedPercent, weekly.Group));
        Assert.AreEqual(DateTimeOffset.Parse("2026-07-27T18:00:00Z"), weekly.ResetsAt);
        // An unused bucket reports the epoch: no reset time.
        Assert.AreEqual(("duration", 300, 0, (DateTimeOffset?)null), (result.Windows[1].Kind, result.Windows[1].Minutes, result.Windows[1].UsedPercent, result.Windows[1].ResetsAt));
        Assert.AreEqual(("named", 0, 10, "Flex", "Claude"), (result.Windows[2].Kind, result.Windows[2].Minutes, result.Windows[2].UsedPercent, result.Windows[2].Name, result.Windows[2].Group));
        Assert.AreEqual(100, ProviderUsage.ParseAntigravity(Antigravity("""{"id":"x","window":"weekly","remaining_fraction":-3}""")).Windows[0].UsedPercent);
        Assert.AreEqual("Gemini", ProviderUsage.ShortGroupLabel("  Gemini MODELS "));
        Assert.AreEqual("Models", ProviderUsage.ShortGroupLabel("Models"));

        // Anything else hides Antigravity instead of guessing.
        foreach (var broken in new[]
        {
            "{not json", "[]", Antigravity(status: "ERROR"),
            Antigravity("""{"id":"x","window":"weekly","remaining_fraction":"0.5"}"""),
            Antigravity("""{"id":"x","window":"weekly","remaining_fraction":true}"""),
            Antigravity("""{"id":"","window":"weekly","remaining_fraction":0.5}"""),
            Antigravity("""{"id":"x","window":"daily","remaining_fraction":0.5}"""),
            Antigravity("""{"id":"claude-flex","window":"weekly","remaining_fraction":0.5}"""),
            """{"status":"SUCCESS","command":{"name":"status","data":{"groups":[]}}}""",
            """{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}""",
            """{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[]}]}}}""",
        })
            Assert.AreEqual("unavailable", ProviderUsage.ParseAntigravity(broken).State, broken);
    }

    [TestMethod]
    public async Task TheAntigravityCommandRunsSandboxedAndBounded()
    {
        var output = Path.Combine(_root, "usage.json");
        File.WriteAllText(output, Antigravity());
        // Fails unless auto-update is off and BROWSER is a stub that cannot open anything.
        var agy = Path.Combine(_root, "agy.cmd");
        File.WriteAllText(agy, $"@echo off\r\nif not \"%AGY_CLI_DISABLE_AUTO_UPDATE%\"==\"true\" exit /b 3\r\ncall \"%BROWSER%\" https://example.com && exit /b 4\r\nif not \"%~1 %~2\"==\"-p /usage\" exit /b 5\r\ntype \"{output}\"\r\n");
        var result = await ProviderUsage.FetchAntigravityAsync(agy, ["-p", "/usage", "--output-format", "json"], TimeSpan.FromSeconds(20), default);
        Assert.AreEqual("available", result.State, result.Error);
        Assert.AreEqual(3, result.Windows.Count);

        var clock = Stopwatch.StartNew();
        var stuck = await ProviderUsage.FetchAntigravityAsync(PowerShell, ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep -Seconds 30"], TimeSpan.FromSeconds(2), default);
        Assert.AreEqual(("failed", "antigravityRead"), (stuck.State, stuck.Error));
        Assert.IsLessThan(15, clock.Elapsed.TotalSeconds, "a command that does not answer is stopped at the limit");

        var flood = await ProviderUsage.FetchAntigravityAsync(PowerShell, ["-NoProfile", "-NonInteractive", "-Command", "[Console]::Out.Write('x' * 1100000)"], TimeSpan.FromSeconds(20), default);
        Assert.AreEqual(("failed", "antigravityRead"), (flood.State, flood.Error));
    }

    [TestMethod]
    public void EachAnswerTakesItsProvidersPlace()
    {
        var claude = new UsageResult("claude", "available", []);
        var merged = ProviderUsage.Merge(null, UsageResult.Unavailable("antigravity"));
        merged = ProviderUsage.Merge(merged, claude);
        merged = ProviderUsage.Merge(merged, UsageResult.Failed("codex", "codexRead"));
        CollectionAssert.AreEqual(new[] { "claude", "codex", "antigravity" }, merged.Select(result => result.Provider).ToArray());
        merged = ProviderUsage.Merge(merged, new UsageResult("antigravity", "available", []));
        Assert.AreEqual(3, merged.Count);
        Assert.AreEqual("available", merged[2].State);
    }

    [TestMethod]
    public void LateAnswersCannotUndoSignOutOrReplaceANewerError()
    {
        var cache = new ProviderUsageCache();
        var first = cache.BeginRefresh();
        var second = cache.BeginRefresh();
        Assert.IsTrue(cache.Merge(second, UsageResult.Unavailable("codex")));
        cache.Merge(second, UsageResult.Failed("claude", "claudeRead"));
        Assert.IsFalse(cache.Merge(first, new UsageResult("codex", "available", [])));
        cache.Merge(first, new UsageResult("claude", "available", []));
        // The newer panel is still waiting on Antigravity.
        cache.Merge(first, new UsageResult("antigravity", "available", []));

        var rows = cache.Results!;
        CollectionAssert.AreEqual(new[] { "claude", "codex", "antigravity" }, rows.Select(row => row.Provider).ToArray());
        CollectionAssert.AreEqual(new[] { "failed", "unavailable", "available" }, rows.Select(row => row.State).ToArray());
        cache.Merge(second, UsageResult.Failed("antigravity", "antigravityRead"));
        Assert.AreEqual("antigravityRead", cache.Results![2].Error);
    }

    [TestMethod]
    public void ClosingARefreshLeavesOtherWindowsFreeToFillUnansweredProviders()
    {
        var cache = new ProviderUsageCache();
        var first = cache.BeginRefresh();
        var second = cache.BeginRefresh();
        var current = new UsageResult("codex", "available", [new UsageWindow("codex.primary", "window", 300, 31, null)]);
        cache.Merge(second, current);
        second.Cancel();
        Assert.IsFalse(cache.Merge(second, UsageResult.Unavailable("claude")));
        cache.Merge(first, new UsageResult("claude", "available", []));
        cache.Merge(first, UsageResult.Failed("codex", "codexRead"));

        Assert.AreEqual("available", cache.Results![0].State);
        Assert.AreEqual(current, cache.Results[1]);
        var intervening = cache.BeginRefresh();
        var next = cache.BeginRefresh();
        cache.Merge(next, current);
        cache.Merge(intervening, UsageResult.Unavailable("codex"));
        cache.Merge(first, UsageResult.Unavailable("codex"));
        Assert.AreEqual(current, cache.Results![1]);
    }
}
