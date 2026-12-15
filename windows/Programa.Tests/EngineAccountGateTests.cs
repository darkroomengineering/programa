using System.Text;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class EngineAccountGateTests
{
    private const long Now = 1_797_053_050_000;
    private const string ClaudePath = @"C:\Users\mock\AppData\Roaming\npm\claude.cmd";
    private const string CodexPath = @"C:\Users\mock\AppData\Roaming\npm\codex.cmd";
    private const string AgyPath = @"C:\Users\mock\AppData\Local\Programs\agy\agy.exe";
    private static readonly byte[] Key = Enumerable.Repeat((byte)7, 32).ToArray();
    private static readonly byte[] SessionKey = Enumerable.Repeat((byte)9, 32).ToArray();

    private static EngineRecommendation Report(bool performance = false, string account = "current", string outcome = "review")
    {
        var options = new JsonArray(Seat("director", "codex", "gpt-6.3-astra", "codex", account));
        if (performance) options.Add(Seat("performance", "agy", "gemini-4-neon-high", "agy-gemini", account));
        var root = new JsonObject
        {
            ["version"] = 1, ["project"] = "synthetic-project", ["revision"] = "rev-synth", ["profile"] = "approved-cloud",
            ["asOf"] = Now - 1_000, ["expiresAt"] = Now + 3_600_000, ["performance"] = performance, ["outcome"] = outcome,
            ["options"] = options, ["blocked"] = new JsonArray(),
        };
        using var stream = new MemoryStream(Encoding.UTF8.GetBytes(root.ToJsonString()));
        var report = EngineRecommendation.Read(stream, Now);
        Assert.IsNotNull(report);
        return report;
    }

    private static JsonObject Seat(string stage, string harness, string model, string pool, string account) => new()
    {
        ["stage"] = stage, ["harness"] = harness, ["model"] = model, ["account"] = account, ["pool"] = pool,
        ["status"] = "selected", ["capacity"] = "fresh", ["observedAt"] = Now - 2_000, ["remaining"] = 50.0,
    };

    /// <summary>A synthetic CLI per harness: the account it reports and where it lives. Mock accounts only.</summary>
    private sealed class FakeAccounts(Func<long> clock)
    {
        internal Dictionary<string, (string? User, string Path)> Signed { get; } = new()
        {
            ["claude"] = ("mock-a@example.invalid", ClaudePath),
            ["codex"] = ("mock-a@example.invalid", CodexPath),
            ["agy"] = ("mock-a@example.invalid", AgyPath),
        };
        internal int Probes { get; private set; }

        internal EngineAccountEvidence Probe(string harness)
        {
            Probes++;
            if (!Signed.TryGetValue(harness, out var signed)) return new EngineAccountEvidence.NotInstalled(harness);
            if (signed.User is null) return new EngineAccountEvidence.Unauthenticated(harness);
            var fields = new Dictionary<string, string> { ["email"] = signed.User };
            return new EngineAccountEvidence.Verified(harness, EngineAccountGate.Fingerprint(harness, fields, SessionKey)!,
                clock(), signed.Path);
        }
    }

    private static (EngineRecommendation.LaunchHandoff Handoff, Dictionary<string, EngineAccountBinding> Bindings)
        Confirm(EngineRecommendation report, FakeAccounts accounts, Func<long> clock)
    {
        var handoff = report.ConfirmSelection(clock());
        Assert.IsNotNull(handoff);
        Assert.IsNull(EngineAccountGate.Bind(report, handoff, accounts.Probe, clock, out var bindings));
        return (handoff, bindings);
    }

    private static EngineLaunchRefusal Refused(EngineLaunchDecision decision) =>
        decision is EngineLaunchDecision.Refused refused ? refused.Refusal : throw new AssertFailedException($"expected refusal, got {decision}");

    [TestMethod]
    public void FingerprintsMatchEngineForTheSameKey()
    {
        // Produced by Engine's probeProviderAccount (src/lib/audit-account.ts) with a 32-byte 0x07 key.
        static void Same(EngineAccountEvidence evidence, string expected) =>
            Assert.AreEqual(expected, ((EngineAccountEvidence.Verified)evidence).Fingerprint);
        Same(EngineAccountGate.ParseClaudeStatus(
            """{"loggedIn":true,"email":"mock-a@example.invalid","accountId":"acct-a","orgId":"org-a"}""", 0, Key, Now, ClaudePath),
            "0831a866becf949d9c15ba89ad65e92fb9d7fea37e4c13848dd31d438f9a13e6");
        Same(EngineAccountGate.ParseClaudeStatus(
            """{"loggedIn":true,"account":{"email":"mock+tag@exämple.invalid","userId":"u<1>&'\""}}""", 0, Key, Now, ClaudePath),
            "a8a14dd9b76f82521a449a9d73cea1311fc670491e8b2edc573633fe59a19610");
        Same(EngineAccountGate.ParseCodexAccountResponse(
            """{"jsonrpc":"2.0","id":1,"result":{"account":{"email":"mock-a@example.invalid","accountId":"acct-a","planType":"pro","type":"chatgpt"}}}""",
            Key, Now, CodexPath),
            "387f25d5734e6dd1ee403bfa1038a5f16f3ca0cdf2f035883c39c0eca76f5d31");
        Same(EngineAccountGate.ParseAgyStatus("Status: logged_in\nEmail: mock-a@example.invalid\nProject ID: p-a\n", "", 0, Key, Now, AgyPath),
            "dc1453bb6a239899373cf85582f44513b70ca83585d09792c28a8a46d94de752");
    }

    [TestMethod]
    public void TellsSignedOutFromUnprovableOutput()
    {
        static void Is<T>(EngineAccountEvidence evidence) => Assert.IsInstanceOfType<T>(evidence, evidence.ToString());
        Is<EngineAccountEvidence.Unauthenticated>(EngineAccountGate.ParseClaudeStatus("""{"loggedIn":false}""", 1, Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseClaudeStatus("""{"loggedIn":true,"email":"a@b.c"}""", 1, Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseClaudeStatus("""{"loggedIn":true,"orgId":"org"}""", 0, Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseClaudeStatus("""{"loggedIn":"true","email":"a@b.c"}""", 0, Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseClaudeStatus("Logged in as a@b.c", 0, Key, Now, null));
        Is<EngineAccountEvidence.Unauthenticated>(EngineAccountGate.ParseCodexAccountResponse("""{"id":1,"result":{"account":null}}""", Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseCodexAccountResponse("""{"id":1,"result":{}}""", Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseCodexAccountResponse("""{"id":1,"result":{"account":{"planType":"pro"}}}""", Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseCodexAccountResponse("""{"id":1,"error":{"code":1},"result":{"account":{"email":"a@b.c"}}}""", Key, Now, null));
        Is<EngineAccountEvidence.Unauthenticated>(EngineAccountGate.ParseAgyStatus("You are not yet logged in.", "", 0, Key, Now, null));
        Is<EngineAccountEvidence.Unauthenticated>(EngineAccountGate.ParseAgyStatus("Email: a@b.c\nStatus: logged_in", "Not logged in", 0, Key, Now, null));
        Is<EngineAccountEvidence.Unauthenticated>(EngineAccountGate.ParseAgyStatus("""{"authenticated":false}""", "", 0, Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseAgyStatus("Logged in", "", 0, Key, Now, null));
        Is<EngineAccountEvidence.Unverifiable>(EngineAccountGate.ParseAgyStatus("Signed in with Google\nEmail: a@b.c", "", 0, Key, Now, null));
        Is<EngineAccountEvidence.Verified>(EngineAccountGate.ParseAgyStatus("Logged in as: a@b.c", "", 0, Key, Now, null));
    }

    [TestMethod]
    public void DispatchChecksForExpiredEvidenceAndReorderedStages()
    {
        static long Clock() => Now;
        var accounts = new FakeAccounts(Clock);
        var report = Report(performance: true);
        var (handoff, bindings) = Confirm(report, accounts, Clock);
        var ready = (EngineLaunchDecision.Ready)EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock);
        Assert.IsNull(EngineAccountGate.ValidateDispatch(report, handoff, ready, Now));
        Assert.AreEqual(EngineLaunchRefusalKind.StaleAccountEvidence,
            EngineAccountGate.ValidateDispatch(report, handoff, ready, Now + 10_001)?.Kind);
        Assert.AreEqual(EngineLaunchRefusalKind.InvalidHandoff,
            EngineAccountGate.ValidateDispatch(report, handoff, new([.. ready.Seats.Reverse()]), Now)?.Kind);
    }

    [TestMethod]
    public void LaunchesOnlyTheConfirmedAccountThroughTheConfirmedExecutable()
    {
        var now = Now;
        long Clock() => now;
        var report = Report();
        var accounts = new FakeAccounts(Clock);
        var (handoff, bindings) = Confirm(report, accounts, Clock);

        now += 3_000;
        var ready = (EngineLaunchDecision.Ready)EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock);
        Assert.AreEqual(CodexPath, ready.Seats.Single().ExecutablePath);
        Assert.AreEqual("gpt-6.3-astra", ready.Seats.Single().Seat.Model);

        accounts.Signed["codex"] = ("mock-b@example.invalid", CodexPath);
        Assert.AreEqual(new EngineLaunchRefusal(EngineLaunchRefusalKind.AccountIdentityMismatch, "codex"),
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock)));

        accounts.Signed["codex"] = ("mock-a@example.invalid", @"C:\Users\mock\Downloads\codex.exe");
        Assert.AreEqual(new EngineLaunchRefusal(EngineLaunchRefusalKind.AccountIdentityMismatch, "codex"),
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock)));

        accounts.Signed["codex"] = (null, CodexPath);
        Assert.AreEqual(EngineLaunchRefusalKind.Unauthenticated,
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock)).Kind);

        accounts.Signed.Remove("codex");
        Assert.AreEqual(EngineLaunchRefusalKind.NotInstalled,
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock)).Kind);

        Assert.AreEqual(EngineLaunchRefusalKind.UnverifiableAccount,
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, new Dictionary<string, EngineAccountBinding>(), accounts.Probe, Clock)).Kind);
    }

    [TestMethod]
    public void RefusesStaleOrFutureAccountEvidenceAtEngineBounds()
    {
        EngineLaunchRefusalKind? At(long observedAt) => EngineAccountGate.VerifyEvidence("codex",
            new EngineAccountEvidence.Verified("codex", "ab", observedAt, CodexPath), Now, out _)?.Kind;
        Assert.IsNull(At(Now - 10_000));
        Assert.AreEqual(EngineLaunchRefusalKind.StaleAccountEvidence, At(Now - 10_001));
        Assert.IsNull(At(Now + 5_000));
        Assert.AreEqual(EngineLaunchRefusalKind.StaleAccountEvidence, At(Now + 5_001));
        Assert.AreEqual(EngineLaunchRefusalKind.StaleAccountEvidence, At(-1));
    }

    [TestMethod]
    public void RefusesPolicyDriftTamperingAndPreviewOnlySeats()
    {
        var now = Now;
        long Clock() => now;
        var report = Report();
        var accounts = new FakeAccounts(Clock);
        var (handoff, bindings) = Confirm(report, accounts, Clock);

        Assert.AreEqual(EngineLaunchRefusalKind.SilentFallbackForbidden, Refused(EngineAccountGate.VerifyBeforeLaunch(
            report, handoff with { AllowSilentFallback = true }, bindings, accounts.Probe, Clock)).Kind);
        var swapped = handoff with { Seats = [handoff.Seats[0] with { Model = "gpt-6.2-sol" }] };
        Assert.AreEqual(EngineLaunchRefusalKind.InvalidHandoff,
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, swapped, bindings, accounts.Probe, Clock)).Kind);
        Assert.AreEqual(1, accounts.Probes, "a refused handoff must not probe");

        now = Now + 600_000;
        Assert.AreEqual(EngineLaunchRefusalKind.StalePolicyOrReading,
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock)).Kind);
        now = Now + 3_600_000;
        Assert.AreEqual(EngineLaunchRefusalKind.ExpiredPolicy,
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock)).Kind);

        now = Now;
        var preview = Report(account: "work", outcome: "preview-only");
        var previewHandoff = preview.ConfirmSelection(now);
        Assert.IsNotNull(previewHandoff);
        Assert.AreEqual(EngineLaunchRefusalKind.PreviewOnlySeatBlocked,
            EngineAccountGate.Bind(preview, previewHandoff, accounts.Probe, Clock, out var none)?.Kind);
        Assert.AreEqual(0, none.Count);
    }

    [TestMethod]
    public void ExpiredPolicyDuringSecondProbeLeavesNoBindings()
    {
        var now = Now;
        long Clock() => now;
        var report = Report(performance: true);
        var handoff = report.ConfirmSelection(now)!;
        var accounts = new FakeAccounts(Clock);
        EngineAccountEvidence Slow(string harness)
        {
            if (harness == "agy") now += 3_600_001;
            return accounts.Probe(harness);
        }
        Assert.AreEqual(EngineLaunchRefusalKind.ExpiredPolicy, EngineAccountGate.Bind(
            report, handoff, Slow, Clock, out var bindings)?.Kind);
        Assert.AreEqual(2, accounts.Probes);
        Assert.AreEqual(0, bindings.Count);
    }

    [TestMethod]
    public void LaunchesNoSeatWhenAnyStageFails()
    {
        var now = Now;
        long Clock() => now;
        var report = Report(performance: true);
        var accounts = new FakeAccounts(Clock);
        var (handoff, bindings) = Confirm(report, accounts, Clock);
        Assert.AreEqual(2, bindings.Count);

        var ready = (EngineLaunchDecision.Ready)EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock);
        CollectionAssert.AreEqual(new[] { CodexPath, AgyPath }, ready.Seats.Select(seat => seat.ExecutablePath).ToArray());

        accounts.Signed["agy"] = (null, AgyPath);
        Assert.AreEqual(new EngineLaunchRefusal(EngineLaunchRefusalKind.Unauthenticated, "agy"),
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, accounts.Probe, Clock)));
    }

    [TestMethod]
    public void RechecksEveryStageAfterSlowProbes()
    {
        var now = Now;
        long Clock() => now;
        var report = Report(performance: true);
        var accounts = new FakeAccounts(Clock);
        var (handoff, bindings) = Confirm(report, accounts, Clock);
        EngineAccountEvidence Slow(string harness)
        {
            var evidence = accounts.Probe(harness);
            now += 6_000;
            return evidence;
        }
        // Each probe is fresh when read (6 s), but the first is 12 s old once the second finishes.
        Assert.AreEqual(EngineLaunchRefusalKind.StaleAccountEvidence,
            Refused(EngineAccountGate.VerifyBeforeLaunch(report, handoff, bindings, Slow, Clock)).Kind);
    }

    [TestMethod]
    public void AcceptsOnlyAbsoluteExpectedExecutables()
    {
        Assert.IsTrue(EngineAccountGate.IsSafeExecutablePath(ClaudePath, "claude"));
        Assert.IsTrue(EngineAccountGate.IsSafeExecutablePath(@"D:\tools\CLAUDE.EXE", "claude"));
        Assert.IsFalse(EngineAccountGate.IsSafeExecutablePath(@"claude.exe", "claude"));
        Assert.IsFalse(EngineAccountGate.IsSafeExecutablePath(@"\\server\share\claude.exe", "claude"));
        Assert.IsFalse(EngineAccountGate.IsSafeExecutablePath(@"C:\tools\claude.ps1", "claude"));
        Assert.IsFalse(EngineAccountGate.IsSafeExecutablePath(@"C:\tools\claude-wrapper.exe", "claude"));
        Assert.IsFalse(EngineAccountGate.IsSafeExecutablePath(@"C:\tools\..\claude.exe", "claude"));
        Assert.IsFalse(EngineAccountGate.IsSafeExecutablePath("C:\\tools\\claude\n.exe", "claude"));
        Assert.IsFalse(EngineAccountGate.IsSafeExecutablePath(@"C:\tools\codex.exe", "claude"));
    }
}
