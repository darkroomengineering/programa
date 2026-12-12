using System.Diagnostics;
using System.Text.Json;
using Darkroom.AppLink.Windows;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using static Darkroom.AppLink.Windows.CompanionDiscovery;

namespace Programa.Tests;

[TestClass]
public sealed class CompanionDiscoveryTests
{
    private static readonly Identity Browsee = new("browsee", "Browsee", "browsee-app", "browsee.exe", "browsee", [], []);
    private static readonly Candidate Direct = new("direct", @"D:\Apps\Browsee\current\browsee.exe", new Version(3, 1), true);
    private static readonly Candidate Store = new("store", @"C:\WindowsApps\browsee.exe", new Version(2, 0), true, "fixture-package");

    [TestMethod]
    public void RechecksRunningAfterRestartAndKeepsAccessSeparate()
    {
        var platform = new Fixture();
        Assert.AreEqual("not_installed", Discover(Browsee, platform).State);
        platform.Installs = [Direct, Store];
        Assert.AreEqual("store", Discover(Browsee, platform).Distribution);
        platform.RunningApp = Direct;
        var running = Discover(Browsee, platform);
        Assert.AreEqual("direct", running.Distribution);
        Assert.IsTrue(running.Verified);
        Assert.AreEqual(true, running.Running);
        Assert.AreEqual("unavailable", running.State);
        Assert.AreEqual("unknown", running.Access);
        Assert.AreEqual(0, running.Capabilities.Length);

        platform.RunningApp = null;
        Assert.AreEqual("not_running", Discover(Browsee, platform).State);
        platform.RunningApp = Store;
        Assert.AreEqual(true, Discover(Browsee, platform).Running);
        Assert.AreEqual("store", Discover(Browsee, platform).Distribution);
    }

    [TestMethod]
    public void AnUnverifiedRegistrationIsNeverCheckedForRunningOrPreferredOverAVerifiedInstall()
    {
        var unsigned = Direct with { Verified = false };
        var platform = new Fixture { Installs = [unsigned], RunningApp = unsigned };
        var unverified = Discover(Browsee, platform);
        Assert.AreEqual("identity_unverified", unverified.State);
        Assert.IsTrue(unverified.Present);
        Assert.AreEqual(false, unverified.Verified);
        Assert.IsNull(unverified.Running);
        Assert.IsNull(unverified.Version);
        Assert.AreEqual(0, platform.RunningChecks);

        platform.Installs = [unsigned, Store];
        Assert.AreEqual("store", Discover(Browsee, platform).Distribution);
        Assert.AreEqual(1, platform.RunningChecks);
    }

    [TestMethod]
    public void ProbesOnlyTheSelectedVerifiedRunningInstallAndReportsPolicyWithoutCapabilities()
    {
        var fixture = new Fixture { Installs = [Direct, Store] };
        Assert.AreEqual("not_running", Discover(Browsee, fixture, FailOnProbe).State);
        var unsigned = Direct with { Verified = false };
        fixture.Installs = [unsigned];
        fixture.RunningApp = unsigned;
        Assert.AreEqual("identity_unverified", Discover(Browsee, fixture, FailOnProbe).State);

        fixture.Installs = [Direct, Store];
        fixture.RunningApp = Direct;
        var ready = Discover(Browsee, fixture, (identity, candidate) =>
        {
            Assert.AreEqual(Browsee, identity);
            Assert.AreEqual(Direct, candidate);
            return OutsideAccess.Enabled;
        });
        Assert.AreEqual("ready", ready.State);
        Assert.AreEqual("enabled", ready.Access);
        Assert.AreEqual(0, ready.Capabilities.Length);
        var disabled = Discover(Browsee, fixture, (_, _) => OutsideAccess.Disabled);
        Assert.AreEqual("disabled", disabled.State);
        Assert.AreEqual("disabled", disabled.Access);
        Assert.AreEqual(0, disabled.Capabilities.Length);
        Assert.AreEqual("unknown", Discover(Browsee, fixture, (_, _) => OutsideAccess.Unknown).Access);
    }

    private static OutsideAccess FailOnProbe(Identity identity, Candidate candidate) =>
        throw new InvalidOperationException("Status probe must require a selected, verified running peer.");

    [TestMethod]
    public void JsonIncludesSeparatePresenceAccessAndContract()
    {
        using var output = new StringWriter();
        using var error = new StringWriter();
        var platform = new Fixture { Installs = [Store], UnknownRunningState = true };
        Assert.AreEqual(0, Run(["--json"], () => new Report(1, [Discover(Browsee, platform)]), output, error));
        using var json = JsonDocument.Parse(output.ToString());
        Assert.AreEqual(1, json.RootElement.GetProperty("contract").GetInt32());
        var peer = json.RootElement.GetProperty("apps")[0];
        Assert.IsTrue(peer.GetProperty("present").GetBoolean());
        Assert.AreEqual(JsonValueKind.Null, peer.GetProperty("running").ValueKind);
        Assert.AreEqual("unknown", peer.GetProperty("access").GetString());
        Assert.AreEqual("store", peer.GetProperty("distribution").GetString());
        Assert.AreEqual(2, Run(["unexpected"], () => throw new Exception("Invalid flags must skip discovery"),
            TextWriter.Null, error));
    }

    [TestMethod]
    public void ExcludesTheCurrentAppBeforeProbingPeers()
    {
        foreach (var host in new[] { "browsee", "mesinyer", "programa" })
        {
            var fixture = new Fixture();
            var expected = new[] { "browsee", "mesinyer", "notetaker", "programa" }.Where(app => app != host).ToArray();
            var report = Read(fixture, host);
            CollectionAssert.AreEqual(expected, report.Apps.Select(app => app.App).ToArray());
            CollectionAssert.AreEqual(expected, fixture.ProbedApps);
        }
    }

    [TestMethod]
    public void UnenrolledNoteTakerReportsOnlyAnUnverifiedPresenceHint()
    {
        var platform = new Fixture
        {
            InstallFor = app =>
            {
                if (app.App != "notetaker") return [];
                Assert.AreEqual("NoteTaker", app.DirectCurrentUserDirectory);
                Assert.AreEqual("NoteTaker.exe", app.DirectExecutable);
                Assert.AreEqual(0, app.DirectSigners.Length);
                return [new("direct", @"C:\Users\test\AppData\Local\NoteTaker\NoteTaker.exe", new Version(), false)];
            }
        };
        var peer = Read(platform, "programa", FailOnProbe).Apps.Single(app => app.App == "notetaker");
        Assert.IsTrue(peer.Present);
        Assert.AreEqual(false, peer.Verified);
        Assert.IsNull(peer.Running);
        Assert.IsNull(peer.Version);
        Assert.AreEqual("identity_unverified", peer.State);
        Assert.AreEqual("unknown", peer.Access);
        Assert.AreEqual(0, peer.Capabilities.Length);
        Assert.AreEqual(0, platform.RunningChecks);
    }

    [TestMethod]
    public void InvalidInstallHintsAreLocalMisses()
    {
        foreach (var hint in new[] { "", "relative", @"C:relative", @"\\server\share", @"\\?\C:\Apps", "C:\\Apps\0bad" })
            Assert.IsNull(WindowsCompanionPlatform.ExecutableUnder(hint, direct: true, "current", "app.exe"));
    }

    [TestMethod]
    public void DirectInstallsRejectJunctionsAtTheRootOrInsideIt()
    {
        var directory = Directory.CreateTempSubdirectory("programa-link-");
        var linked = Path.Combine(directory.FullName, "current");
        try
        {
            var root = directory.FullName;
            var app = Directory.CreateDirectory(Path.Combine(root, "App")).FullName;
            var file = Path.Combine(app, "app.exe");
            File.WriteAllText(file, "fixture");
            File.WriteAllText(Path.Combine(root, "elsewhere.exe"), "fixture");
            Assert.AreEqual(file, WindowsCompanionPlatform.ExecutableUnder(root, direct: true, "App", "app.exe"));
            Assert.IsNull(WindowsCompanionPlatform.ExecutableUnder(app, direct: true, "..", "elsewhere.exe"));
            Assert.IsNull(WindowsCompanionPlatform.ExecutableUnder(root, direct: true, "missing", "app.exe"));

            // A local directory junction works without Developer Mode. No paths are interpolated.
            using var junction = Process.Start(new ProcessStartInfo(
                Path.Combine(Environment.SystemDirectory, "cmd.exe"), "/d /c mklink /j current App")
            {
                WorkingDirectory = root, UseShellExecute = false, CreateNoWindow = true,
            })!;
            Assert.IsTrue(junction.WaitForExit(10_000));
            Assert.AreEqual(0, junction.ExitCode);
            Assert.IsTrue(File.Exists(Path.Combine(linked, "app.exe")));
            Assert.IsNull(WindowsCompanionPlatform.ExecutableUnder(root, direct: true, "current", "app.exe"));
            Assert.IsNull(WindowsCompanionPlatform.ExecutableUnder(linked, direct: true, "app.exe"));
        }
        finally
        {
            // Recursive removal treats an NTFS junction as a volume mount point.
            if (Directory.Exists(linked)) Directory.Delete(linked);
            directory.Delete(recursive: true);
        }
    }

    private sealed class Fixture : Platform
    {
        internal Candidate[] Installs { get; set; } = [];
        internal Func<Identity, Candidate[]>? InstallFor { get; init; }
        internal Candidate? RunningApp { get; set; }
        internal bool UnknownRunningState { get; set; }
        internal int RunningChecks { get; private set; }

        internal List<string> ProbedApps { get; } = [];

        public IEnumerable<Candidate> Candidates(Identity app)
        {
            ProbedApps.Add(app.App);
            return InstallFor?.Invoke(app) ?? Installs;
        }

        public bool? Running(Candidate candidate)
        {
            RunningChecks++;
            return UnknownRunningState ? null : candidate == RunningApp;
        }
    }
}
