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
        Assert.AreEqual("claude-opus-5-5", run.Attempts[0].Model);
        Assert.AreEqual("gpt-6.3-astra", run.Attempts[1].Model);
        Assert.AreEqual("status=succeeded\nreason=completed\nevidence=pass\nretries=1\ndurationMs=412\ninputTokens=80\noutputTokens=5\ncacheReadTokens=20\nreasoningTokens=2\ntotalTokens=85", run.Attempts[1].Diagnostics());
        Assert.IsTrue(run.IsStale(run.Updated.AddMinutes(5)));
        Assert.IsTrue(run.IsStale(run.Updated.AddSeconds(-1)));
        Assert.IsFalse(run.IsStale(run.Updated));
        Assert.AreEqual(run.SelectionKey, RunSnapshot.Parse(Fixture, "a")?.SelectionKey);
        Assert.AreNotEqual(run.SelectionKey, RunSnapshot.Parse(Fixture, "b")?.SelectionKey);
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
