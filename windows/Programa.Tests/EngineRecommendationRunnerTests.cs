using System.Text;
using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Runner = Programa.EngineRecommendationRunner;

namespace Programa.Tests;

[TestClass]
public sealed class EngineRecommendationRunnerTests
{
    private const long Now = 1_797_053_050_000;
    private const string Report = """
        {"version":1,"project":"demo","revision":"local-preview","profile":"approved-cloud",
        "asOf":1797053050000,"expiresAt":1797056650000,"performance":false,"outcome":"review",
        "options":[{"stage":"director","harness":"codex","model":"gpt-6.3-astra","account":"current","pool":"codex",
        "capacity":"fresh","remaining":45.5,"observedAt":1797052450000,"status":"selected"}],"blocked":[]}
        """;

    private static EngineRecommendation? Parse(string text, int exit = 0)
    {
        using var stream = new MemoryStream(Encoding.UTF8.GetBytes(text));
        return Runner.Parse(Runner.LocalRequest("demo", Now, name => name == "codex", null), stream, exit, Now);
    }

    [TestMethod]
    public void BuildsCurrentAccountPreviewFromInstalledHarnessesAndValidReadingsOnly()
    {
        var request = Runner.LocalRequest("  demo \u200B  title ", Now, name => name == "codex", """
            {"capacity":[{"pool":"codex","account":"current","observedAt":1,"remaining":42},
              {"pool":"claude","account":"other","observedAt":1,"remaining":30},
              {"pool":"agy-gemini","account":"current","observedAt":1797053050001,"remaining":30},
              {"pool":"agy-claude","account":"current","observedAt":1,"remaining":101}]}
            """u8.ToArray());
        Assert.AreEqual("demo-title", request.Project);
        Assert.IsNotNull(request.Input);
        using var doc = JsonDocument.Parse(request.Input);
        var root = doc.RootElement;
        Assert.AreEqual("codex", root.GetProperty("available").EnumerateArray().Single().GetProperty("harness").GetString());
        Assert.AreEqual(42, root.GetProperty("capacity").EnumerateArray().Single().GetProperty("remaining").GetInt32());
        Assert.AreEqual("local-preview", root.GetProperty("expectedRevision").GetString());
        Assert.AreEqual(Now + 3_600_000, root.GetProperty("policy").GetProperty("expiresAt").GetInt64());
        Assert.AreEqual("workspace", Runner.ProjectName("\u200B\t "));
        Assert.AreEqual(127, Runner.ProjectName(new string('a', 127) + "🦉").Length);
    }

    [TestMethod]
    public void OnlySafeProjectAndRevisionBecomeArguments()
    {
        var request = Runner.PublicRequest("""{"project":"demo","policy":{"revision":"rev-1"}}"""u8.ToArray());
        Assert.IsNotNull(request);
        Assert.IsNull(request.Input);
        Assert.AreEqual("demo", request.Project);
        Assert.AreEqual("rev-1", request.Revision);
        foreach (var bad in new[] { "", "--send", "two words", "r\u20601", new string('x', 257) })
        {
            Assert.IsNull(Runner.PublicRequest(JsonSerializer.SerializeToUtf8Bytes(new { project = bad, policy = new { revision = "ok" } })));
            Assert.IsNull(Runner.PublicRequest(JsonSerializer.SerializeToUtf8Bytes(new { project = "demo", policy = new { revision = bad } })));
        }
        Assert.IsNull(Runner.PublicRequest("""{"project":"demo","policy":null}"""u8.ToArray()));
        Assert.IsNull(Runner.PublicRequest("""{"project":"demo","project":"other","policy":{"revision":"rev"}}"""u8.ToArray()));
    }

    [TestMethod]
    public void LocalPreviewCannotBecomeAnExecutableHandoffEvenAfterReopening()
    {
        var live = Parse(Report)!;
        Assert.IsTrue(live.IsLocalPreview);
        Assert.AreEqual("EnginePreviewOnly", live.SummaryKey);
        Assert.IsNull(live.ConfirmSelection(Now));
        using var saved = new MemoryStream(Encoding.UTF8.GetBytes(Report));
        var reopened = EngineRecommendation.Read(saved, Now)!;
        Assert.IsTrue(reopened.IsLocalPreview);
        Assert.IsFalse(reopened.CanConfirm(Now));
        using var policy = new MemoryStream(Encoding.UTF8.GetBytes(Report.Replace("local-preview", "rev-1")));
        var approved = EngineRecommendation.Read(policy, Now)!;
        var handoff = approved.ConfirmSelection(Now);
        Assert.IsNotNull(handoff);
        Assert.IsFalse(live.IsHandoffValid(handoff, Now));
    }

    [TestMethod]
    public void RejectsWrongProjectRevisionOversizeAndExitMismatch()
    {
        Assert.IsNotNull(Parse(Report));
        Assert.IsNull(Parse(Report, 2));
        Assert.IsNull(Parse(Report, 1));
        Assert.IsNull(Parse(Report.Replace("demo", "other")));
        Assert.IsNull(Parse(Report.Replace("local-preview", "other")));
        Assert.IsNull(Parse(Report + new string(' ', EngineRecommendation.MaximumBytes)));
        Assert.IsNull(Parse(Report + "{}"));
        var manual = Report[..Report.IndexOf("\"outcome\"", StringComparison.Ordinal)]
            + "\"outcome\":\"manual\",\"options\":[],\"blocked\":[]}";
        Assert.IsNotNull(Parse(manual, 2));
        Assert.IsNull(Parse(manual));
    }

    [TestMethod]
    public async Task ManualAndFreshSavedReportsSkipTheProcessAndFailedPreviewKeepsExpiredEvidence()
    {
        var report = Parse(Report)!;
        var saved = new EngineRecommendation.Discovered("picked.json", report);
        const long stale = Now + 3_600_001;
        static Task<EngineRecommendation?> Unexpected() => throw new InvalidOperationException();
        Assert.AreSame(saved, await Runner.PreferSavedAsync(saved, saved.Path, stale, Unexpected));
        Assert.IsNull(await Runner.PreferSavedAsync(null, saved.Path, Now, Unexpected));
        Assert.AreSame(saved, await Runner.PreferSavedAsync(saved, null, Now, Unexpected));
        Assert.AreSame(saved, await Runner.PreferSavedAsync(saved, null, stale, () => Task.FromResult<EngineRecommendation?>(null)));
        var result = await Runner.PreferSavedAsync(null, null, Now, () => Task.FromResult<EngineRecommendation?>(report));
        Assert.IsNotNull(result);
        Assert.IsNull(result.Path);
        Assert.AreSame(report, result.Report);
    }
}
