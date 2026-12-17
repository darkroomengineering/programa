using System.Net;
using System.Text;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class FleetStatusTests
{
    private const string Active = """
        {
          "boxes": [
            { "id": "rp-1", "provider": "runpod", "slots": 4, "busy": ["req-1", "req-2", "req-3"],
              "models": ["qwen-coder"], "hour": { "tok_per_sec": 84.5 }, "usd_per_hour": 1.64 }
          ],
          "stopped": [ { "id": "vast-9", "provider": "vast", "remaining_secs": 2100, "storage_usd_per_hour": 0.015, "gpu": "H100" } ],
          "queue": { "waiting": 2, "refused": [{ "calls": 1 }, { "calls": 2 }], "next": [{ "waited_secs": 4 }, { "waited_secs": 17 }] },
          "in_flight": [{}, {}],
          "advice": {
            "security-min": { "action": "none", "metrics": { "boxes": 1, "total_slots": 4, "busy_slots": 3 } },
            "security-max": { "action": "start", "metrics": { "boxes": 0, "total_slots": 0, "busy_slots": 0 } }
          }
        }
        """;

    private static readonly Dictionary<string, string> English = new()
    {
        ["UsageFleetOneBox"] = "1 box", ["UsageFleetManyBoxes"] = "{0} boxes", ["UsageFleetSlots"] = "{0}/{1} slots",
        ["UsageFleetOneWarm"] = "1 warm", ["UsageFleetManyWarm"] = "{0} warm", ["UsageFleetNoBoxes"] = "No boxes running",
        ["UsageFleetQueueWaiting"] = "{0} waiting", ["UsageFleetQueueWaitingWithMax"] = "{0} waiting ({1} max)",
        ["UsageFleetQueueRefused"] = "{0} refused", ["UsageFleetSeconds"] = "{0}s", ["UsageResetMinutes"] = "{0}m", ["UsageResetHours"] = "{0}h",
    };

    private static string Text(string key) => English[key];

    private static FleetSnapshot Snapshot(string json) => FleetStatus.Parse(Encoding.UTF8.GetBytes(json))!;

    private static string TempEnvFile(string contents)
    {
        var path = Path.Combine(Path.GetTempPath(), $"fleet-{Guid.NewGuid():N}.env");
        File.WriteAllText(path, contents);
        return path;
    }

    private static readonly Dictionary<string, string?> NoEnvironment = [];

    [TestMethod]
    public void TheEnvFileReadsExportsQuotesAndComments()
    {
        var parsed = FleetStatus.ParseEnvFile("""
            # comment
            export FLEET_INSTALL_URL="https://fleet.example.test/" # trailing comment
            FLEET_KEY='secret-key-123'
            ESCAPED="a\"b\\c"
            PLAIN=value # inline comment
            INVALID-KEY=ignored
            """.Replace("\n", "\r\n"));
        Assert.AreEqual("https://fleet.example.test/", parsed["FLEET_INSTALL_URL"]);
        Assert.AreEqual("secret-key-123", parsed["FLEET_KEY"]);
        Assert.AreEqual("a\"b\\c", parsed["ESCAPED"]);
        Assert.AreEqual("value", parsed["PLAIN"]);
        Assert.IsFalse(parsed.ContainsKey("INVALID-KEY"));
    }

    [TestMethod]
    public void OnlyHttpsOrLoopbackHttpWithoutCredentialsIsAllowed()
    {
        Assert.IsTrue(FleetStatus.IsAllowedUrl(new Uri("https://fleet.darkroom.engineering")));
        Assert.IsTrue(FleetStatus.IsAllowedUrl(new Uri("http://127.0.0.1:4000")));
        Assert.IsFalse(FleetStatus.IsAllowedUrl(new Uri("http://fleet.darkroom.engineering")));
        Assert.IsFalse(FleetStatus.IsAllowedUrl(new Uri("https://user:pass@fleet.darkroom.engineering")));
        Assert.IsFalse(FleetStatus.IsAllowedUrl(new Uri("https://fleet.darkroom.engineering?a=1")));
        Assert.IsFalse(FleetStatus.IsAllowedUrl(new Uri("https://fleet.darkroom.engineering#frag")));
        Assert.IsFalse(FleetStatus.IsAllowedUrl(new Uri("file:///C:/fleet")));
    }

    [TestMethod]
    public void TheFileGivesTheUrlAndKeyWithTheTrailingSlashDropped()
    {
        var file = TempEnvFile("FLEET_INSTALL_URL=https://fleet.darkroom.engineering/\nFLEET_KEY=test-key\n");
        try
        {
            var config = FleetStatus.LoadConfiguration(file, NoEnvironment)!;
            Assert.AreEqual("https://fleet.darkroom.engineering/boxes", config.BoxesUrl.AbsoluteUri);
            Assert.AreEqual("test-key", config.ApiKey);
        }
        finally { File.Delete(file); }
    }

    [TestMethod]
    public void AKeyInTheFileIsNeverSentToAHostFromTheEnvironment()
    {
        var file = TempEnvFile("FLEET_KEY=file-key\n");
        try
        {
            Assert.IsNull(FleetStatus.LoadConfiguration(file, new Dictionary<string, string?> { ["FLEET_INSTALL_URL"] = "https://elsewhere.example" }));
            var config = FleetStatus.LoadConfiguration(file, new Dictionary<string, string?>
            {
                ["FLEET_INSTALL_URL"] = "https://elsewhere.example", ["DELEGATE_KEY"] = "env-key", ["FLEET_KEY"] = "other",
            })!;
            Assert.AreEqual("https://elsewhere.example/boxes", config.BoxesUrl.AbsoluteUri);
            Assert.AreEqual("env-key", config.ApiKey);
        }
        finally { File.Delete(file); }
    }

    [TestMethod]
    public void NoFileAndNoEnvironmentMeansFleetIsNotSetUp()
    {
        var missing = Path.Combine(Path.GetTempPath(), $"missing-{Guid.NewGuid():N}.env");
        Assert.IsNull(FleetStatus.LoadConfiguration(missing, NoEnvironment));
        Assert.IsNull(FleetStatus.LoadConfiguration(missing, new Dictionary<string, string?>
        {
            ["FLEET_INSTALL_URL"] = "http://fleet.example", ["FLEET_KEY"] = "key",
        }));
    }

    [TestMethod]
    public void AColdFleetHasScopesButNoBoxes()
    {
        var snapshot = Snapshot("""
            {"configured":true,"boxes":[],"stopped":[],"queue":{"waiting":0,"refused":[],"errors":0,"next":[]},"in_flight":[],
             "advice":{"security-min":{"action":"start","metrics":{"boxes":0,"total_slots":0,"busy_slots":0,"tok_per_sec":null}},
                       "security-max":{"action":"start","metrics":{"boxes":0,"total_slots":0,"busy_slots":0}}}}
            """);
        Assert.AreEqual(0, snapshot.Boxes.Count);
        Assert.AreEqual(new FleetSnapshot.QueueSummary(0, 0, 0), snapshot.Queue);
        CollectionAssert.AreEqual(new[] { "security-min", "security-max" }, snapshot.Scopes.Select(scope => scope.Scope).ToArray());
        CollectionAssert.AreEqual(new[] { "cold", "cold" }, snapshot.Scopes.Select(FleetStatus.ScopeReadiness).ToArray());
        Assert.IsNull(snapshot.TotalUsdPerHour);
        Assert.AreEqual("No boxes running", FleetStatus.SummaryText(snapshot, Text));
        Assert.IsNull(FleetStatus.QueueText(snapshot.Queue, Text));
    }

    [TestMethod]
    public void ActiveBoxesWarmBoxesAndTheQueueAreRead()
    {
        var snapshot = Snapshot(Active);
        var box = snapshot.Boxes.Single();
        Assert.AreEqual("rp-1", box.Id);
        Assert.AreEqual(3, box.BusySlots);
        Assert.AreEqual(4, box.Slots);
        Assert.AreEqual(75, box.UsedPercent);
        Assert.AreEqual(84.5, box.TokensPerSecond);
        Assert.AreEqual(1.64, snapshot.TotalUsdPerHour);
        Assert.AreEqual(2100, snapshot.Stopped.Single().RemainingSeconds);
        Assert.AreEqual(new FleetSnapshot.QueueSummary(2, 17, 3), snapshot.Queue);
        Assert.AreEqual(2, snapshot.InFlightCount);
        CollectionAssert.AreEqual(new[] { "ready", "cold" }, snapshot.Scopes.Select(FleetStatus.ScopeReadiness).ToArray());

        Assert.AreEqual("1 box · 3/4 slots · $1.64/hr", FleetStatus.SummaryText(snapshot, Text));
        Assert.AreEqual("84.5 tok/s · $1.64/hr · qwen-coder", FleetStatus.BoxDetailText(box));
        Assert.AreEqual("2 waiting (17s max) · 3 refused", FleetStatus.QueueText(snapshot.Queue, Text));
    }

    [TestMethod]
    public void WithoutAQueueTheSecurityMinMetricsStandIn()
    {
        var snapshot = Snapshot("""
            {"boxes":[],"stopped":[{"id":"v","provider":"vast","remaining_secs":30}],
             "advice":{"security-min":{"action":"start","metrics":{"waiting":5,"longest_wait_secs":7200,"refused":0}}}}
            """);
        Assert.AreEqual(new FleetSnapshot.QueueSummary(5, 7200, 0), snapshot.Queue);
        Assert.AreEqual("5 waiting (2h max)", FleetStatus.QueueText(snapshot.Queue, Text));
        Assert.AreEqual("1 warm", FleetStatus.SummaryText(snapshot, Text));
        Assert.AreEqual("2m", FleetStatus.DurationText(150, Text));
    }

    [TestMethod]
    public void HugeCountsSaturateInsteadOfOverflowing()
    {
        var snapshot = Snapshot("""
            {"boxes":[{"id":"a","provider":"p","slots":9223372036854775807,"busy":9223372036854775807},
                      {"id":"b","provider":"p","slots":2147483647,"busy":5}]}
            """);
        Assert.AreEqual(100, snapshot.Boxes[0].UsedPercent);
        Assert.AreEqual(int.MaxValue, snapshot.TotalSlots);
        Assert.AreEqual(int.MaxValue, snapshot.BusySlots);
    }

    [TestMethod]
    public void AnythingButABoxesObjectIsRejected()
    {
        Assert.IsNull(FleetStatus.Parse("{}"u8));
        Assert.IsNull(FleetStatus.Parse("not-json"u8));
        Assert.IsNull(FleetStatus.Parse("[]"u8));
        Assert.IsNull(FleetStatus.Parse(new byte[FleetStatus.MaxResponseBytes + 1]));
    }

    private sealed class Responder(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        internal HttpRequestMessage? Request { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Request = request;
            return Task.FromResult(respond(request));
        }
    }

    private static async Task<(FleetResult Result, HttpRequestMessage? Request)> Fetch(HttpResponseMessage response)
    {
        var responder = new Responder(_ => response);
        var environment = new Dictionary<string, string?> { ["FLEET_INSTALL_URL"] = "https://fleet.example/api/", ["FLEET_KEY"] = "k-1" };
        var missing = Path.Combine(Path.GetTempPath(), $"missing-{Guid.NewGuid():N}.env");
        var result = await FleetStatus.FetchAsync(CancellationToken.None, missing, environment, responder);
        return (result, responder.Request);
    }

    [TestMethod]
    public async Task AReadSendsTheKeyToTheBoxesEndpoint()
    {
        var (result, request) = await Fetch(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(Active) });
        Assert.AreEqual(1, result.Snapshot!.Boxes.Count);
        Assert.IsNull(result.Error);
        Assert.AreEqual("https://fleet.example/api/boxes", request!.RequestUri!.AbsoluteUri);
        Assert.AreEqual("Bearer k-1", request.Headers.Authorization!.ToString());
    }

    [TestMethod]
    public async Task ARejectedKeyAServerErrorAndAnOversizedAnswerFailDistinctly()
    {
        Assert.AreEqual(FleetError.Unauthorized, (await Fetch(new HttpResponseMessage(HttpStatusCode.Forbidden))).Result.Error);
        Assert.AreEqual(FleetError.Unreachable, (await Fetch(new HttpResponseMessage(HttpStatusCode.BadGateway))).Result.Error);
        Assert.AreEqual(FleetError.Unreachable, (await Fetch(new HttpResponseMessage(HttpStatusCode.Found))).Result.Error);
        var huge = "{\"boxes\":[],\"pad\":\"" + new string('x', FleetStatus.MaxResponseBytes) + "\"}";
        Assert.AreEqual(FleetError.Invalid, (await Fetch(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(huge) })).Result.Error);
        Assert.AreEqual(FleetError.Invalid, (await Fetch(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("{}") })).Result.Error);
    }

    [TestMethod]
    public async Task AnUnconfiguredFleetMakesNoRequest()
    {
        var responder = new Responder(_ => throw new AssertFailedException("no request expected"));
        var missing = Path.Combine(Path.GetTempPath(), $"missing-{Guid.NewGuid():N}.env");
        var result = await FleetStatus.FetchAsync(CancellationToken.None, missing, NoEnvironment, responder);
        Assert.AreEqual(FleetResult.Unconfigured, result);
        Assert.IsNull(responder.Request);
    }

    [TestMethod]
    public void ThePanelKeepsTheLastSnapshotWhileARefreshRunsOrFails()
    {
        var cache = new ProviderUsageCache();
        var snapshot = Snapshot(Active);

        var first = cache.BeginRefresh();
        cache.BeginFleet(first);
        Assert.IsFalse(cache.Fleet.IsVisible, "an unknown Fleet stays hidden while it loads");
        Assert.IsTrue(cache.MergeFleet(first, new FleetResult(snapshot, null)));
        Assert.AreEqual(snapshot, cache.Fleet.Snapshot);

        var second = cache.BeginRefresh();
        cache.BeginFleet(second);
        Assert.IsTrue(cache.Fleet.IsLoading);
        Assert.AreEqual(snapshot, cache.Fleet.Snapshot);
        Assert.IsFalse(cache.MergeFleet(first, FleetResult.Unconfigured), "an older read never lands");
        Assert.IsTrue(cache.MergeFleet(second, new FleetResult(null, FleetError.Unreachable)));
        Assert.IsInstanceOfType<FleetState.Failed>(cache.Fleet);
        Assert.AreEqual(snapshot, cache.Fleet.Snapshot);

        var third = cache.BeginRefresh();
        cache.BeginFleet(third);
        Assert.IsTrue(cache.MergeFleet(third, FleetResult.Unconfigured));
        Assert.IsFalse(cache.Fleet.IsVisible, "removing the configuration hides the section");
    }

    [TestMethod]
    public void ClosingThePanelMidReadRestoresTheLastSnapshot()
    {
        var cache = new ProviderUsageCache();
        var snapshot = Snapshot(Active);
        var first = cache.BeginRefresh();
        cache.BeginFleet(first);
        cache.MergeFleet(first, new FleetResult(snapshot, null));

        var second = cache.BeginRefresh();
        cache.BeginFleet(second);
        second.Cancel();
        cache.CancelFleet(second);
        Assert.IsInstanceOfType<FleetState.Loaded>(cache.Fleet);
        Assert.IsFalse(cache.MergeFleet(second, new FleetResult(null, FleetError.Invalid)), "a closed panel's read is dropped");
        Assert.AreEqual(snapshot, cache.Fleet.Snapshot);
    }
}
