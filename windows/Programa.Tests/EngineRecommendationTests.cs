using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class EngineRecommendationTests
{
    private const long Now = 1_797_053_050_000;
    private const string Example = """
        {"version":1,"project":"public-demo","revision":"demo-7","profile":"approved-cloud",
        "asOf":1797053050000,"expiresAt":1797056650000,"performance":false,"outcome":"review",
        "options":[{"stage":"director","harness":"codex","model":"gpt-6.3-astra","account":"current","pool":"codex",
        "capacity":"fresh","remaining":45.5,"observedAt":1797052450000,"status":"selected"}],"blocked":[]}
        """;

    private static EngineRecommendation? Read(string json)
    {
        using var stream = new MemoryStream(Encoding.UTF8.GetBytes(json));
        return EngineRecommendation.Read(stream, Now);
    }

    private static EngineRecommendation? Change(Action<JsonNode, JsonNode> edit)
    {
        var root = JsonNode.Parse(Example)!;
        edit(root, root["options"]![0]!);
        return Read(root.ToJsonString());
    }

    [TestMethod]
    public void PreservesTheSavedOutcomeAndPartialRecommendations()
    {
        var report = Read(Example);
        Assert.IsNotNull(report);
        Assert.AreEqual("review", report.Outcome);
        Assert.AreEqual("EngineReview", report.SummaryKey);
        Assert.IsNull(report.WarningKey(Now));
        Assert.AreEqual("EngineStaleReading", report.WarningKey(Now + 600_000));
        Assert.AreEqual("EngineOld", report.WarningKey(Now + 600_001));
        Assert.AreEqual("EngineExpired", report.WarningKey(Now + 3_600_000));
        Assert.AreEqual(45.5, report.Options.Single().Remaining);
        var partial = Change((root, _) =>
        {
            root["performance"] = true;
            root["outcome"] = "manual";
            root["blocked"] = new JsonArray(new JsonObject { ["stage"] = "performance", ["model"] = "unsupported", ["reason"] = "unsupported" });
        });
        Assert.IsNotNull(partial);
        Assert.AreEqual("manual", partial.Outcome);
        Assert.AreEqual("EngineManual", partial.SummaryKey);
        Assert.AreEqual("director", partial.Options.Single().Stage);
        Assert.AreEqual("unsupported", partial.Blocked.Single().Reason);
        Assert.IsNotNull(Change((root, _) => root["expiresAt"] = EngineRecommendation.NoExpiry));
    }

    [TestMethod]
    public void RejectsHiddenCharactersInDisplayIdentifiers()
    {
        foreach (var hidden in new[] { "\u2800", "\U0001D159", "\uFFFC", " " })
        {
            Assert.IsNull(Change((root, _) => root["project"] = hidden));
            Assert.IsNull(Change((root, _) => root["revision"] = "r" + hidden + "1"));
            Assert.IsNull(Change((root, seat) => { root["outcome"] = "preview-only"; seat["account"] = hidden; }));
        }
    }

    [TestMethod]
    public void AnUnsupportedRequestIsTheOnlyResultForItsStage()
    {
        var unsupported = new JsonObject { ["stage"] = "director", ["model"] = "unsupported", ["reason"] = "unsupported" };
        Assert.IsNull(Change((root, _) => root["blocked"] = new JsonArray(unsupported.DeepClone())));
        Assert.IsNull(Change((root, _) =>
        {
            root["performance"] = true;
            root["outcome"] = "manual";
            unsupported["stage"] = "performance";
            var denied = new JsonObject { ["stage"] = "performance", ["model"] = "gpt-6.2-sol", ["reason"] = "denied" };
            root["blocked"] = new JsonArray(denied, unsupported);
        }));
    }

    [TestMethod]
    public void ZeroIsAnInstantAndStillObeysTheTimestampRules()
    {
        var epoch = Change((root, seat) => { root["asOf"] = 0; seat["observedAt"] = 0; });
        Assert.IsNotNull(epoch);
        Assert.IsTrue(epoch.ShowsChoice(0));
        Assert.IsFalse(epoch.ShowsChoice(Now));
        var expired = Change((root, _) =>
        {
            root["expiresAt"] = 0;
            root["options"] = new JsonArray();
            root["outcome"] = "manual";
        });
        Assert.IsNotNull(expired);
        Assert.AreEqual("EngineExpired", expired.WarningKey(Now));
        Assert.IsNull(Change((root, _) => root["expiresAt"] = 0));
        Assert.IsNull(Change((root, _) =>
        {
            root["expiresAt"] = -1;
            root["options"] = new JsonArray();
            root["outcome"] = "manual";
        }));
        Assert.IsNull(Change((root, _) => root["expiresAt"] = DateTimeOffset.MaxValue.ToUnixTimeMilliseconds() + 1));
        Assert.IsNull(Change((root, _) => { root["asOf"] = -1; root["options"] = new JsonArray(); root["outcome"] = "manual"; }));
        Assert.IsNull(Change((root, seat) => { root["asOf"] = 0; seat["observedAt"] = -1; }));
        Assert.IsNull(Change((root, seat) => { root["asOf"] = 0; seat["observedAt"] = 1; }));
        foreach (var key in new[] { "asOf", "expiresAt" })
            Assert.IsNull(Change((root, _) => root.AsObject().Remove(key)));
        Assert.IsNull(Change((_, seat) => seat.AsObject().Remove("observedAt")));
    }

    [TestMethod]
    public void TheSavedChoiceTracksItsReadingEvenWhenTheClockMovesBack()
    {
        var report = Read(Example)!;
        var choice = report.Options.Single();
        Assert.IsTrue(report.ShowsChoice(Now));
        Assert.AreEqual(TimeSpan.FromMilliseconds(1), report.RefreshDelay(Now));
        Assert.IsFalse(choice.IsStale(Now));
        Assert.IsTrue(choice.IsStale(Now + 1));
        Assert.IsFalse(report.ShowsChoice(Now + 1));
        Assert.AreEqual("EngineStaleReading", report.WarningKey(Now + 1), "Stale selected seat surfaces top-level Old reading warning.");
        Assert.AreEqual("EngineExpired", report.WarningKey(Now + 3_600_000));
        Assert.IsFalse(report.ShowsChoice(Now + 3_600_000));
        Assert.AreEqual("EngineInvalid", report.WarningKey(Now - 1));
        Assert.IsFalse(report.ShowsChoice(Now - 1));
        Assert.AreEqual(TimeSpan.FromMilliseconds(1), report.RefreshDelay(Now - 1));
        Assert.IsTrue(report.ShowsChoice(Now));
        Assert.AreEqual("EngineReview", report.SummaryKey, "The saved outcome stays intact.");
    }

    [TestMethod]
    public void AnOldAlternativeKeepsTheChoiceUntilThePolicyOrReportExpires()
    {
        var report = Change((root, seat) =>
        {
            var alternative = seat.DeepClone();
            alternative["account"] = "other";
            alternative["status"] = "eligible";
            root["options"]!.AsArray().Add(alternative);
            seat["observedAt"] = Now;
            root["expiresAt"] = Now + 12;
        })!;
        Assert.AreEqual(TimeSpan.FromMilliseconds(1), report.RefreshDelay(Now));
        Assert.IsTrue(report.Options.Last().IsStale(Now + 1));
        Assert.IsTrue(report.ShowsChoice(Now + 1));
        Assert.AreEqual(TimeSpan.FromMilliseconds(11), report.RefreshDelay(Now + 1));
        Assert.IsTrue(report.ShowsChoice(Now + 11));
        Assert.IsFalse(report.ShowsChoice(Now + 12));
        Assert.AreEqual("EngineExpired", report.WarningKey(Now + 12));
        Assert.IsTrue(report.ShowsChoice(Now + 11));

        var unknown = Change((root, seat) =>
        {
            root["expiresAt"] = EngineRecommendation.NoExpiry;
            seat["observedAt"] = seat["remaining"] = null;
            seat["capacity"] = "unknown";
        })!;
        Assert.IsTrue(unknown.ShowsChoice(Now + 600_000));
        Assert.AreEqual(TimeSpan.FromMilliseconds(1), unknown.RefreshDelay(Now + 600_000));
        Assert.IsFalse(unknown.ShowsChoice(Now + 600_001));
        Assert.AreEqual("EngineOld", unknown.WarningKey(Now + 600_001));
        Assert.IsTrue(unknown.RefreshDelay(Now + 600_001) > TimeSpan.Zero);
    }

    [TestMethod]
    public void OneAgingAccountRetiresItsModelBlockerWithoutChangingTheSelection()
    {
        var report = Change((root, director) =>
        {
            director["observedAt"] = Now;
            root["expiresAt"] = Now + 10;
            foreach (var account in new[] { "first", "second" })
            {
                var seat = director.DeepClone();
                seat["harness"] = "claude";
                seat["pool"] = "claude";
                seat["model"] = "claude-opus-5-5";
                seat["account"] = account;
                seat["status"] = "exhausted";
                seat["capacity"] = "exhausted";
                seat["remaining"] = 0;
                seat["observedAt"] = account == "first" ? Now - 600_000 : Now;
                root["options"]!.AsArray().Add(seat);
            }
            root["blocked"] = new JsonArray(new JsonObject { ["stage"] = "director", ["model"] = "claude-opus-5-5", ["reason"] = "exhausted" });
        })!;
        var limit = report.Blocked.Single();
        Assert.IsTrue(report.ShowsBlock(limit, Now));
        Assert.IsFalse(report.ShowsBlock(limit, Now + 1));
        Assert.IsTrue(report.ShowsChoice(Now + 1));
        Assert.IsTrue(report.Options[1].IsStale(Now + 1));
        Assert.IsFalse(report.Options[2].IsStale(Now + 1));
        Assert.IsFalse(report.IsCurrent(Now + 10));
        Assert.IsFalse(report.ShowsBlock(limit, Now - 1));
        Assert.IsTrue(report.ShowsBlock(limit, Now));
        Assert.AreEqual("gpt-6.3-astra", report.Options.Single(seat => seat.Status == "selected").Model);
    }

    [TestMethod]
    public void ThePerformanceReadingCanInvalidateAnOtherwiseFreshChoice()
    {
        var report = Change((root, director) =>
        {
            var performance = director.DeepClone();
            performance["stage"] = "performance";
            performance["harness"] = "agy";
            performance["model"] = "gemini-4-neon-high";
            performance["pool"] = "agy-gemini";
            root["options"]!.AsArray().Add(performance);
            root["performance"] = true;
            director["observedAt"] = Now;
        })!;
        Assert.IsTrue(report.ShowsChoice(Now));
        Assert.IsFalse(report.Options.First().IsStale(Now + 1));
        Assert.IsFalse(report.ShowsChoice(Now + 1));
        Assert.IsTrue(report.ShowsChoice(Now));

        var manual = Change((root, _) =>
        {
            root["options"] = new JsonArray();
            root["outcome"] = "manual";
        })!;
        Assert.IsFalse(manual.ShowsChoice(Now));
    }

    [TestMethod]
    public void OnlyCurrentAccountsWithAnApprovedCloudProfileCanShowReview()
    {
        Action<JsonNode, JsonNode>[] previewOnly =
        [
            (root, _) => root["profile"] = "restricted",
            (_, seat) => seat["account"] = "second",
            (_, seat) => { seat["harness"] = "agy"; seat["pool"] = "agy-claude"; seat["model"] = "claude-opus-5-5-medium"; },
        ];
        foreach (var edit in previewOnly)
        {
            Assert.IsNull(Change(edit));
            var report = Change((root, seat) => { edit(root, seat); root["outcome"] = "preview-only"; });
            Assert.IsNotNull(report);
            Assert.AreEqual("EnginePreviewOnly", report.SummaryKey);
        }
        Assert.IsNull(Change((root, _) => root["performance"] = true));
        Assert.IsNull(Change((root, _) => root["profile"] = "disabled"));
        Assert.IsNull(Change((root, _) => root["expiresAt"] = Now));
        Assert.IsNull(Change((root, _) => root["revision"] = null));
        Assert.IsNull(Change((root, seat) =>
        {
            var second = seat.DeepClone();
            second["account"] = "another";
            root["options"]!.AsArray().Add(second);
        }));
    }

    [TestMethod]
    public void DistinguishesUnknownAndStaleZeroFromFreshExhaustion()
    {
        Assert.IsNotNull(Change((_, seat) =>
        {
            seat["observedAt"] = null;
            seat["remaining"] = null;
            seat["capacity"] = "unknown";
        }));
        Assert.IsNotNull(Change((_, seat) =>
        {
            seat["observedAt"] = Now - 600_001;
            seat["remaining"] = 0;
            seat["capacity"] = "stale";
        }));
        Assert.IsNull(Change((_, seat) => seat["remaining"] = 0));
        Assert.IsNull(Change((_, seat) => seat["observedAt"] = Now - 600_001));
        Assert.IsNull(Change((_, seat) => seat["observedAt"] = Now + 1));
        Assert.IsNull(Change((_, seat) => seat["capacity"] = "unknown"));
        Assert.IsNull(Change((_, seat) => seat["status"] = "unavailable"));
    }

    [TestMethod]
    public void ExhaustedAccountsMustAgreeWithTheModelBlocker()
    {
        static void Exhaust(JsonNode root, JsonNode seat)
        {
            root["outcome"] = "manual";
            seat["status"] = "exhausted";
            seat["capacity"] = "exhausted";
            seat["remaining"] = 0;
        }
        Assert.IsNull(Change(Exhaust));
        Assert.IsNotNull(Change((root, seat) =>
        {
            Exhaust(root, seat);
            root["blocked"] = new JsonArray(new JsonObject { ["stage"] = "director", ["model"] = "gpt-6.3-astra", ["reason"] = "exhausted" });
        }));
        Assert.IsNotNull(Change((root, seat) =>
        {
            var other = seat.DeepClone();
            Exhaust(root, other);
            root["outcome"] = "review";
            other["account"] = "second";
            root["options"]!.AsArray().Add(other);
        }));
    }

    [TestMethod]
    public void RejectsAmbiguousMissingUnknownOrUnsafeFields()
    {
        foreach (var json in new[]
        {
            "", "null", "{", Example.Replace("\"version\":1", "\"version\":1,\"version\":1"),
            Example.Replace("\"blocked\":[]", "\"blocked\":[null]"), Example.Replace("\"options\":[", "\"options\":[null,"),
            Example.Replace("\"version\":1", "\"version\":2"), Example.Replace("\"asOf\":", "\"asof\":"),
            Example.Replace("\"status\":", "\"unknown\":1,\"status\":"), Example.Replace("\"pool\":\"codex\",", ""),
            Example.Replace("\"account\":\"current\"", "\"account\":null"), Example.Replace("public-demo", "public\\u202edemo"),
            Example.Replace("1797053050000", "1797053050001"), Example.Replace("1797053050000", "true"),
            Example.Replace("45.5", "100.01"), Example.Replace("45.5", "-0.1"), Example.Replace("45.5", "\"45.5\""),
            Example.Replace("\"pool\":\"codex\"", "\"pool\":\"claude\""), Example.Replace("director", "performance"),
            Example.Replace("selected", "chosen"), Example.Replace("demo-7", new string('a', 257)),
        })
            Assert.IsNull(Read(json));
    }

    [TestMethod]
    public void SharedPoolReadingsAgreeAcrossStagesExceptWhenTheModelIsUnavailable()
    {
        static EngineRecommendation? Pair(Action<JsonNode, JsonNode> edit) => Change((root, director) =>
        {
            root["performance"] = true;
            var performance = director.DeepClone();
            performance["stage"] = "performance";
            performance["model"] = "gpt-6.2-sol";
            root["options"]!.AsArray().Add(performance);
            edit(root, performance);
        });

        Assert.IsNotNull(Pair((_, _) => { }));
        Assert.IsNull(Pair((_, option) => option["remaining"] = 42));
        Assert.IsNull(Pair((_, option) => option["observedAt"] = Now));
        Assert.IsNull(Pair((_, option) =>
        {
            option["capacity"] = "unknown";
            option["observedAt"] = null;
            option["remaining"] = null;
        }));
        Assert.IsNotNull(Pair((root, option) =>
        {
            root["outcome"] = "preview-only";
            option["account"] = "second";
            option["remaining"] = 42;
        }));
        Assert.IsNotNull(Pair((root, option) =>
        {
            root["outcome"] = "manual";
            option["status"] = "unavailable";
            option["capacity"] = "unknown";
            option["observedAt"] = null;
            option["remaining"] = null;
            root["blocked"] = new JsonArray(new JsonObject { ["stage"] = "performance", ["model"] = "gpt-6.2-sol", ["reason"] = "unavailable" });
        }));
    }

    [TestMethod]
    public void RejectsReassignedModelsAndInventedDestinations()
    {
        Assert.IsNull(Change((_, seat) => seat["model"] = "gpt-6.2-sol"));
        Assert.IsNull(Change((_, seat) => seat["model"] = "unknown-model"));
        Assert.IsNull(Change((_, seat) => { seat["harness"] = "claude"; seat["pool"] = "claude"; }));
        Assert.IsNull(Change((_, seat) =>
        {
            seat["model"] = "gemini-4-neon-high";
            seat["harness"] = "agy";
            seat["pool"] = "agy-gemini";
        }));
        Assert.IsNull(Change((root, _) =>
            root["blocked"] = new JsonArray(new JsonObject { ["stage"] = "director", ["model"] = "gemini-4-neon-high", ["reason"] = "denied" })));
    }

    [TestMethod]
    public void ExpiredCloudProfileRemainsManualAndFormattedTimeKeepsTheInstant()
    {
        var expired = Change((root, _) =>
        {
            root["expiresAt"] = Now;
            root["options"] = new JsonArray();
            root["outcome"] = "manual";
            root["blocked"] = new JsonArray(new JsonObject { ["stage"] = "director", ["model"] = "gpt-6.3-astra", ["reason"] = "expired-policy" });
        });
        Assert.IsNotNull(expired);
        Assert.AreEqual("EngineManual", expired.SummaryKey);
        Assert.AreEqual("EngineExpired", expired.WarningKey(Now));

        var east = TimeZoneInfo.CreateCustomTimeZone("Test+14", TimeSpan.FromHours(14), "Test+14", "Test+14");
        var expected = DateTimeOffset.FromUnixTimeMilliseconds(Now).ToOffset(east.BaseUtcOffset);
        Assert.AreEqual(expected.ToString("G", CultureInfo.InvariantCulture),
            EngineRecommendation.FormatTime(Now, east, CultureInfo.InvariantCulture));
        var last = DateTimeOffset.MaxValue.ToUnixTimeMilliseconds();
        Assert.AreEqual("9999-12-31 23:59:59.999 UTC", EngineRecommendation.FormatTime(last, east, CultureInfo.InvariantCulture));
        Assert.IsFalse(string.IsNullOrEmpty(EngineRecommendation.FormatTime(last, TimeZoneInfo.Utc, CultureInfo.GetCultureInfo("ar-SA"))));
    }

    [TestMethod]
    public void RejectsCloudPlaceholderAndLinkAttributesBeforeReading()
    {
        Assert.IsTrue(EngineRecommendation.Resident(FileAttributes.Archive));
        foreach (var attribute in new[] { FileAttributes.Offline, FileAttributes.ReparsePoint, FileAttributes.Device,
            (FileAttributes)0x00040000, (FileAttributes)0x00100000, (FileAttributes)0x00400000 })
            Assert.IsFalse(EngineRecommendation.Resident(FileAttributes.Archive | attribute));
    }

    [TestMethod]
    public void OpensOnlyTheSelectedUnlockedLocalWindowsFile()
    {
        var directory = Directory.CreateTempSubdirectory("programa-engine-preview-");
        try
        {
            var path = Path.Combine(directory.FullName, "preview.json");
            File.WriteAllText(path, Example.Replace("1797053050000", "1000000").Replace("1797052450000", "400000"));
            Assert.AreEqual("public-demo", EngineRecommendation.Open(path)?.Project);
            using (File.Open(path, FileMode.Open, FileAccess.Write, FileShare.None))
                Assert.IsNull(EngineRecommendation.Open(path));
            Assert.AreEqual("public-demo", EngineRecommendation.Open(path)?.Project);
        }
        finally { directory.Delete(recursive: true); }
    }

    [TestMethod]
    public void CapsInputBeforeDecodingAndRejectsNonlocalOrAlternateStreams()
    {
        Assert.IsNotNull(Read(Example.PadRight(EngineRecommendation.MaximumBytes)));
        Assert.IsNull(Read(Example.PadRight(EngineRecommendation.MaximumBytes + 1)));
        foreach (var path in new[] { "relative.json", @"\\host\share\test.json", @"\\.\pipe\test.json", @"C:\file:report.json", @"C:\report.cmd" })
            Assert.IsNull(EngineRecommendation.Open(path));
    }

    [TestMethod]
    public void DiscoverLatestPicksNewestValidReportAndIgnoresReservedFiles()
    {
        var directory = Directory.CreateTempSubdirectory("programa-engine-discover-");
        try
        {
            var olderJson = Example.Replace("1797053050000", "1000000").Replace("1797052450000", "400000");
            var newerJson = Example.Replace("1797053050000", "2000000").Replace("1797052450000", "1400000")
                .Replace("\"public-demo\"", "\"newer-demo\"");
            File.WriteAllText(Path.Combine(directory.FullName, "older.json"), olderJson);
            File.WriteAllText(Path.Combine(directory.FullName, "newer.json"), newerJson);
            File.WriteAllText(Path.Combine(directory.FullName, "broken.json"), "{invalid");
            File.WriteAllText(Path.Combine(directory.FullName, "programa-capacity.json"), "{\"capacity\":[]}");

            var discovered = EngineRecommendation.DiscoverLatest(directory.FullName);
            Assert.IsNotNull(discovered);
            Assert.AreEqual("newer.json", Path.GetFileName(discovered.Path));
            Assert.AreEqual("newer-demo", discovered.Report.Project);
        }
        finally { directory.Delete(recursive: true); }
    }

    private static string SharedFixturesDirectory()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            var candidate = Path.Combine(dir.FullName, "tests", "fixtures", "engine-recommendations");
            if (Directory.Exists(candidate)) return candidate;
        }
        throw new DirectoryNotFoundException("Could not locate tests/fixtures/engine-recommendations from " + AppContext.BaseDirectory);
    }

    [TestMethod]
    public void SharedFixturesParseAndEvaluateIdentically()
    {
        var fixturesDir = SharedFixturesDirectory();
        EngineRecommendation LoadFixture(string name)
        {
            var path = Path.Combine(fixturesDir, name);
            using var stream = File.OpenRead(path);
            var report = EngineRecommendation.Read(stream, Now);
            Assert.IsNotNull(report, $"Failed to parse fixture {name}");
            return report;
        }

        // 1. Fresh review (director + performance)
        var fresh = LoadFixture("fresh-review.json");
        Assert.IsNull(fresh.WarningKey(Now));
        Assert.IsTrue(fresh.IsCurrent(Now));
        Assert.IsTrue(fresh.ShowsChoice(Now));
        Assert.AreEqual("review", fresh.Outcome);
        Assert.IsTrue(fresh.CanConfirm(Now));
        var freshHandoff = fresh.ConfirmSelection(Now);
        Assert.IsNotNull(freshHandoff);
        Assert.AreEqual("public-demo", freshHandoff.Project);
        Assert.AreEqual("approved-cloud", freshHandoff.PolicyProfile);
        Assert.AreEqual("rev-2026-01", freshHandoff.RecommendationRevision);
        Assert.AreEqual("review", freshHandoff.Outcome);
        Assert.IsFalse(freshHandoff.AllowSilentFallback);
        Assert.AreEqual(2, freshHandoff.Seats.Length);
        Assert.AreEqual(("director", "gpt-6.3-astra", "codex", "current", "fresh", "rev-2026-01"),
            (freshHandoff.Seats[0].Stage, freshHandoff.Seats[0].Model, freshHandoff.Seats[0].Harness,
                freshHandoff.Seats[0].ExpectedAccount, freshHandoff.Seats[0].Freshness, freshHandoff.Seats[0].RecommendationRevision));
        Assert.AreEqual(("performance", "gemini-4-neon-high", "agy", "current", "fresh"),
            (freshHandoff.Seats[1].Stage, freshHandoff.Seats[1].Model, freshHandoff.Seats[1].Harness,
                freshHandoff.Seats[1].ExpectedAccount, freshHandoff.Seats[1].Freshness));
        Assert.IsTrue(fresh.IsHandoffValid(freshHandoff, Now));
        Assert.IsFalse(fresh.IsHandoffValid(freshHandoff, Now + 600_001));

        using (var handoffDoc = JsonDocument.Parse(freshHandoff.ToJson()))
        {
            var root = handoffDoc.RootElement;
            Assert.AreEqual("rev-2026-01", root.GetProperty("recommendationRevision").GetString());
            Assert.IsFalse(root.GetProperty("allowSilentFallback").GetBoolean());
            Assert.AreEqual("current", root.GetProperty("seats")[0].GetProperty("expectedAccount").GetString());
        }

        // 2. Stale reading
        var stale = LoadFixture("stale-reading.json");
        Assert.AreEqual("EngineStaleReading", stale.WarningKey(Now));
        Assert.IsFalse(stale.IsCurrent(Now));
        Assert.IsFalse(stale.ShowsChoice(Now));
        Assert.IsFalse(stale.CanConfirm(Now));
        Assert.IsNull(stale.ConfirmSelection(Now));

        // 3. Exhausted pool fallback
        var fallback = LoadFixture("exhausted-pool-fallback.json");
        Assert.IsNull(fallback.WarningKey(Now));
        Assert.IsTrue(fallback.IsCurrent(Now));
        Assert.IsTrue(fallback.ShowsChoice(Now));
        var visibleFallbackBlocks = fallback.Blocked.Where(block => fallback.ShowsBlock(block, Now)).ToArray();
        Assert.AreEqual(1, visibleFallbackBlocks.Length);
        Assert.AreEqual(("claude-opus-5-5", "exhausted"), (visibleFallbackBlocks[0].Model, visibleFallbackBlocks[0].Reason));
        Assert.IsTrue(fallback.CanConfirm(Now));
        var fallbackHandoff = fallback.ConfirmSelection(Now);
        Assert.IsNotNull(fallbackHandoff);
        Assert.AreEqual(1, fallbackHandoff.Seats.Length);
        Assert.AreEqual(("gpt-6.3-astra", "codex", "current", "rev-2026-03"),
            (fallbackHandoff.Seats[0].Model, fallbackHandoff.Seats[0].Harness,
                fallbackHandoff.Seats[0].ExpectedAccount, fallbackHandoff.RecommendationRevision));

        // 4. Manual-only / no subscriptions
        var manualOnly = LoadFixture("manual-only-no-subscriptions.json");
        Assert.IsNull(manualOnly.WarningKey(Now));
        Assert.IsTrue(manualOnly.IsCurrent(Now));
        Assert.AreEqual("manual", manualOnly.Outcome);
        Assert.IsFalse(manualOnly.ShowsChoice(Now));
        Assert.AreEqual(2, manualOnly.Blocked.Count(block => manualOnly.ShowsBlock(block, Now)));
        Assert.IsFalse(manualOnly.CanConfirm(Now));
        Assert.IsNull(manualOnly.ConfirmSelection(Now));

        // 5. Expired policy
        var expired = LoadFixture("expired-policy.json");
        Assert.AreEqual("EngineExpired", expired.WarningKey(Now));
        Assert.IsFalse(expired.IsCurrent(Now));
        Assert.IsFalse(expired.ShowsChoice(Now));
        Assert.IsFalse(expired.CanConfirm(Now));
        Assert.IsNull(expired.ConfirmSelection(Now));
    }

    [TestMethod]
    public void PersistsLastPickedPathAndResolvesLatestMatchingMacOSPrecedence()
    {
        var root = Directory.CreateTempSubdirectory("programa-engine-persist-");
        try
        {
            var engineDir = Directory.CreateDirectory(Path.Combine(root.FullName, ".engine")).FullName;
            var pickedDir = Directory.CreateDirectory(Path.Combine(root.FullName, "picked")).FullName;
            var stateFile = Path.Combine(root.FullName, "state", "engine-recommendation.json");

            var pickedPath = Path.Combine(pickedDir, "manual.json");
            var pickedJson = Example.Replace("1797053050000", "2000000").Replace("1797052450000", "1900000")
                .Replace("\"public-demo\"", "\"picked-demo\"");
            File.WriteAllText(pickedPath, pickedJson);

            EngineRecommendation.SaveLastPath(pickedPath, stateFile);
            Assert.AreEqual(pickedPath, EngineRecommendation.LoadLastPath(stateFile));

            // With no file in .engine, falls back to persisted last picked path.
            var fromSaved = EngineRecommendation.ResolveLatest(null, EngineRecommendation.LoadLastPath(stateFile), engineDir);
            Assert.IsNotNull(fromSaved);
            Assert.AreEqual("picked-demo", fromSaved.Report.Project);

            // An explicit pick this session wins over an older .engine file, but yields to a newer .engine file.
            var olderAuto = Path.Combine(engineDir, "older.json");
            File.WriteAllText(olderAuto, Example.Replace("1797053050000", "1000000").Replace("1797052450000", "900000")
                .Replace("\"public-demo\"", "\"older-auto\""));
            var explicitWins = EngineRecommendation.ResolveLatest(pickedPath, pickedPath, engineDir);
            Assert.AreEqual("picked-demo", explicitWins?.Report.Project);

            var newerAuto = Path.Combine(engineDir, "newer.json");
            File.WriteAllText(newerAuto, Example.Replace("1797053050000", "3000000").Replace("1797052450000", "2900000")
                .Replace("\"public-demo\"", "\"newer-auto\""));
            var newerAutoWins = EngineRecommendation.ResolveLatest(pickedPath, pickedPath, engineDir);
            Assert.AreEqual("newer-auto", newerAutoWins?.Report.Project);
        }
        finally { root.Delete(recursive: true); }
    }

    [TestMethod]
    public void EngineCapacityExportSkipsUnconfiguredPublishesAtomicallyAndOmitsInvalidReadings()
    {
        var home = Directory.CreateTempSubdirectory("programa-capacity-export-");
        try
        {
            var now = DateTimeOffset.FromUnixTimeSeconds(1_785_170_000);
            var claudeParsed = ProviderUsage.ParseClaude(
                """{"five_hour":{"used_percentage":17,"resets_at":"1785171600"},"seven_day":{"used_percentage":3,"resets_at":"1785664800"},"updated_at":1785168986314}""");
            Assert.IsNotNull(claudeParsed);

            var clampedParsed = ProviderUsage.ParseClaude(
                """{"five_hour":{"used_percentage":145,"resets_at":"1785171600"},"updated_at":1785168986314}""");
            Assert.IsNotNull(clampedParsed);
            Assert.IsFalse(clampedParsed.Value.Result.PercentagesInRange);

            var export = new EngineCapacityExport([claudeParsed.Value.Result, clampedParsed.Value.Result], now);
            Assert.AreEqual(1, export.Capacity.Count);
            Assert.AreEqual(("current", "claude", 1_785_168_986_314L, 83),
                (export.Capacity[0].Account, export.Capacity[0].Pool, export.Capacity[0].ObservedAt, export.Capacity[0].Remaining));

            // Skips cleanly when .engine does not exist and never creates it.
            Assert.IsFalse(EngineCapacityExport.IsConfigured(home.FullName));
            Assert.AreEqual(EngineCapacityExport.SyncOutcome.Skipped, export.SaveIfConfigured(home.FullName));
            Assert.IsFalse(Directory.Exists(EngineCapacityExport.DirectoryPath(home.FullName)));

            // Syncs cleanly once .engine exists.
            Directory.CreateDirectory(EngineCapacityExport.DirectoryPath(home.FullName));
            Assert.IsTrue(EngineCapacityExport.IsConfigured(home.FullName));
            Assert.AreEqual(EngineCapacityExport.SyncOutcome.Synced, export.SaveIfConfigured(home.FullName));
            var outputPath = Path.Combine(EngineCapacityExport.DirectoryPath(home.FullName), "programa-capacity.json");
            Assert.IsTrue(File.Exists(outputPath));
            var jsonText = File.ReadAllText(outputPath);
            Assert.IsFalse(jsonText.Contains('@'), "Capacity export must never include emails or PII.");
            using (var doc = JsonDocument.Parse(jsonText))
            {
                var entry = doc.RootElement.GetProperty("capacity")[0];
                Assert.AreEqual("current", entry.GetProperty("account").GetString());
                Assert.AreEqual("claude", entry.GetProperty("pool").GetString());
                Assert.AreEqual(1_785_168_986_314L, entry.GetProperty("observedAt").GetInt64());
                Assert.AreEqual(83, entry.GetProperty("remaining").GetInt32());
            }

            // After 5h window resets, weekly window remaining (97) replaces atomically.
            var afterReset = new EngineCapacityExport([claudeParsed.Value.Result], now.AddSeconds(2_000));
            Assert.AreEqual(97, afterReset.Capacity.Single().Remaining);
            Assert.AreEqual(EngineCapacityExport.SyncOutcome.Synced, afterReset.SaveIfConfigured(home.FullName));
            using (var doc = JsonDocument.Parse(File.ReadAllText(outputPath)))
                Assert.AreEqual(97, doc.RootElement.GetProperty("capacity")[0].GetProperty("remaining").GetInt32());

            // Non-directory .engine fails safely.
            var badHome = Directory.CreateTempSubdirectory("programa-capacity-bad-");
            try
            {
                File.WriteAllText(EngineCapacityExport.DirectoryPath(badHome.FullName), "not a dir");
                Assert.IsFalse(EngineCapacityExport.IsConfigured(badHome.FullName));
                Assert.AreEqual(EngineCapacityExport.SyncOutcome.Failed, export.SaveIfConfigured(badHome.FullName));
            }
            finally { badHome.Delete(recursive: true); }
        }
        finally { home.Delete(recursive: true); }
    }
}
