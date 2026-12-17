using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class RunSnapshotTests
{
    private const string Fixture = """{"schemaVersion":1,"updatedAt":"2026-12-17T12:00:00.000Z","attempts":[{"order":1,"retry":0,"harness":"claude","model":"claude-opus-5-5","durationMs":2100,"outcome":"failed","evidence":"missing","stopReason":"timeout","usage":{"inputTokens":10002,"outputTokens":100,"cacheReadTokens":9000,"cacheWriteTokens":1000,"reasoningTokens":null,"totalTokens":10102}},{"order":2,"retry":1,"harness":"codex","model":"gpt-6.3-astra","durationMs":412,"outcome":"succeeded","evidence":"pass","stopReason":"completed","usage":{"inputTokens":80,"outputTokens":5,"cacheReadTokens":20,"cacheWriteTokens":null,"reasoningTokens":2,"totalTokens":85}}],"truncated":0,"totals":{"inputTokens":10082,"outputTokens":105,"cacheReadTokens":9020,"cacheWriteTokens":1000,"reasoningTokens":2,"totalTokens":10187}}""";

    [TestMethod]
    public void CountsOnlyReportedValuesAndSeparatesSelections()
    {
        var run = RunSnapshot.Parse(Fixture, "a");
        Assert.IsNotNull(run);
        Assert.AreEqual(1797508800L, run.Updated.ToUnixTimeSeconds());
        Assert.AreEqual(run.Updated, RunSnapshot.Parse(Fixture.Replace("12:00:00.000Z", "13:00:00+01:00"), "a")?.Updated);
        Assert.AreEqual("claude-opus-5-5", run.Attempts[0].Model);
        Assert.AreEqual("gpt-6.3-astra", run.Attempts[1].Model);
        Assert.AreEqual("capturedAt=2026-12-17T12:00:00.000Z\nstale=false\nstatusAtCapture=succeeded\nreason=completed\nevidence=pass\nretries=1\ndurationMs=412\ninputTokens=80\noutputTokens=5\ncacheReadTokens=20\nreasoningTokens=2\ntotalTokens=85", run.Diagnostics(1, run.Updated));
        StringAssert.Contains(run.Diagnostics(1, run.Updated.AddMinutes(5)), "stale=true");
        StringAssert.Contains(run.Diagnostics(1, run.Updated.AddSeconds(-1)), "stale=true");
        Assert.AreNotEqual(run.SelectionKey, RunSnapshot.Parse(Fixture + " ", "a")?.SelectionKey);
        Assert.IsTrue(run.IsStale(run.Updated.AddMinutes(5)));
        Assert.IsTrue(run.IsStale(run.Updated.AddSeconds(-1)));
        Assert.IsFalse(run.IsStale(run.Updated));
        Assert.AreEqual(run.SelectionKey, RunSnapshot.Parse(Fixture, "a")?.SelectionKey);
        Assert.AreNotEqual(run.SelectionKey, RunSnapshot.Parse(Fixture, "b")?.SelectionKey);
    }

    [TestMethod]
    public void ReportsEachStopWithoutGuessingMissingCounts()
    {
        foreach (var (reason, outcome) in new[] { ("running", "in_progress"), ("approval", "escalated"),
            ("cancelled", "cancelled"), ("policy", "escalated"), ("error", "failed"), ("unknown", "in_progress") })
        {
            var text = Fixture.Replace("timeout", reason).Replace("failed", outcome)
                .Replace("\"retry\":0", "\"retry\":2").Replace("\"durationMs\":2100", "\"durationMs\":null");
            var run = RunSnapshot.Parse(text, "a");
            Assert.IsNotNull(run);
            var row = run.Attempts[0];
            Assert.IsNull(row.Duration);
            Assert.AreEqual(reason == "running" ? "retrying" : reason, row.Status);
            var report = run.Diagnostics(0, run.Updated.AddSeconds(301));
            Assert.IsFalse(report.Contains("durationMs"));
            StringAssert.Contains(report, $"stale=true\nstatusAtCapture={outcome}");
        }
    }

    [TestMethod]
    public void RejectsExtraFieldsAndInconsistentReports()
    {
        foreach (string key in new[] { "path", "command", "summary", "token", "id", "explanation" })
            Assert.IsNull(RunSnapshot.Parse(Fixture.Replace("\"retry\":0", $"\"retry\":0,\"{key}\":\"private\""), "a"));
        foreach (var (from, to) in new[] { ("gpt-6.3-astra", "/private/name"), ("\"order\":2", "\"order\":1"),
                     ("\"retry\":0", "\"retry\":false"), ("\"pass\"", "\"missing\""), ("\"totalTokens\":85", "\"totalTokens\":87") })
            Assert.IsNull(RunSnapshot.Parse(Fixture.Replace(from, to), "a"));
    }
}
