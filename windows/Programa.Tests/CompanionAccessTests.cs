using System.Diagnostics;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using static Darkroom.AppLink.Windows.CompanionDiscovery;

namespace Programa.Tests;

[TestClass]
public sealed class CompanionAccessTests
{
    private static readonly Identity Mesinyer = new("mesinyer", "Mesinyer", "Mesinyer", "Mesinyer.Windows.exe",
        "Mesinyer.Windows", [new("fixture-publisher", "fixture-issuer")], []);
    private static readonly Candidate Direct = new("direct", @"D:\Apps\Mesinyer\current\Mesinyer.Windows.exe", new Version(1, 0), true);
    private static readonly Candidate Moved = Direct with { Executable = @"C:\Other\current\Mesinyer.Windows.exe" };
    private static readonly Candidate Store = new("store", @"C:\WindowsApps\Mesinyer.Windows.exe", new Version(1, 0), true, "fixture-package");
    private static readonly CompanionAccess.ImageId Image = new(1, Guid.NewGuid(), "fixture-digest", "DarkroomAppLinkSettings=1");

    [TestMethod]
    public void ManageAccessRechecksUnderLockAndUsesOnlyTheSupportedArgument()
    {
        foreach (var running in new[] { false, true })
        {
            var app = new Fixture { RunningState = running, Installs = [Direct, Direct] };
            var manage = app.Action(Mesinyer);
            Assert.IsNotNull(manage);
            Assert.AreEqual(0, app.Launches);
            Assert.IsFalse(app.Held);
            Assert.IsTrue(manage(default));
            Assert.AreEqual(1, app.Launches);
            Assert.IsFalse(app.Held);
        }
    }

    [TestMethod]
    public void ASelectionRequiresEnrollmentOneDirectCopyAndTheExactSettingsMarker()
    {
        foreach (var identity in new[] { Mesinyer with { DirectSigners = [] },
                     Mesinyer with { App = "browsee" }, Mesinyer with { App = "notetaker" }, Mesinyer with { App = "unknown" } })
            Assert.IsNull(new Fixture().Action(identity));
        foreach (var installs in new Candidate[][] { [], [Direct with { Verified = false }], [Direct, Moved], [Direct, Store], [Store],
                     [Direct with { PackageFullName = "fixture-package" }], [Direct with { Distribution = "unsupported" }] })
            Assert.IsNull(new Fixture { Installs = installs }.Action(Mesinyer));
        foreach (var marker in new[] { null, "", "DarkroomAppLinkVersion=1", "DarkroomAppLinkSettings=0",
                     "DarkroomAppLinkSettings=2", "DarkroomAppLinkSettings=1 ", "darkroomapplinksettings=1" })
            Assert.IsNull(new Fixture { Current = Image with { Comments = marker } }.Action(Mesinyer));
        Assert.IsNull(new Fixture { RunningState = null }.Action(Mesinyer));
        Assert.IsNull(new Fixture { RefuseLock = true }.Action(Mesinyer));
        Assert.IsNull(new Fixture { MoveDuringCheck = true }.Action(Mesinyer));
    }

    [TestMethod]
    public void AVerifiedHintCannotOverrideAnEmptyPublisherCatalog()
    {
        var app = new Fixture();
        var access = app.Access();
        foreach (var peer in Read(access, "programa").Apps)
            Assert.IsNull(access.Manage(peer));
        Assert.AreEqual(0, app.Locks);
    }

    [TestMethod]
    public void CancellationAndLaunchDenialReleaseTheSelectionWithoutFallback()
    {
        var app = new Fixture { RefuseLaunch = true };
        var manage = app.Action(Mesinyer);
        Assert.IsNotNull(manage);
        Assert.IsFalse(manage(new CancellationToken(canceled: true)));
        Assert.AreEqual(1, app.Locks);
        Assert.AreEqual(0, app.Launches);
        Assert.IsFalse(manage(default));
        Assert.AreEqual(1, app.Launches);
        Assert.AreEqual(2, app.Locks);
        Assert.IsFalse(app.Held);
    }

    [TestMethod]
    public void AChangedSelectionNeverLaunchesOrFallsBack()
    {
        foreach (var change in new Action<Fixture>[]
        {
            app => app.Installs = [],
            app => app.Installs = [Moved],
            app => app.Installs = [Direct, Moved],
            app => app.Installs = [Direct with { Verified = false }],
            app => app.Installs = [Direct with { Version = new Version(1, 1) }],
            app => app.Installs = [Store],
            app => app.Current = Image with { Volume = 2 },
            app => app.Current = Image with { File = Guid.NewGuid() },
            app => app.Current = Image with { Digest = "replacement" },
            app => app.Current = Image with { Comments = null },
            app => app.Current = Image with { Comments = "DarkroomAppLinkVersion=1" },
            app => app.RunningState = null,
            app => app.RefuseLock = true,
            app => app.CancelOnCheck = true,
        })
        {
            var app = new Fixture();
            var manage = app.Action(Mesinyer);
            Assert.IsNotNull(manage);
            change(app);
            Assert.IsFalse(manage(app.Cancel.Token));
            Assert.AreEqual(0, app.Launches);
            Assert.IsFalse(app.Held);
        }
    }

    private sealed class Fixture : Platform
    {
        internal Candidate[] Installs = [Direct];
        internal CompanionAccess.ImageId Current = Image;
        internal bool? RunningState = false;
        internal readonly CancellationTokenSource Cancel = new();
        internal bool CancelOnCheck, RefuseLock, MoveDuringCheck, RefuseLaunch, Held;
        internal int Launches, Locks;
        private int checks;

        internal CompanionAccess Access() => new(this, Acquire, Launch);

        internal Func<CancellationToken, bool>? Action(Identity identity)
        {
            var access = Access();
            var peer = Discover(identity, access);
            return access.Manage(peer);
        }

        public IEnumerable<Candidate> Candidates(Identity app)
        {
            if (Held) checks++;
            if (CancelOnCheck) Cancel.Cancel();
            return Held && MoveDuringCheck ? [Moved] : Installs;
        }

        public bool? Running(Candidate candidate) => RunningState;

        private CompanionAccess.Image Acquire(string path)
        {
            Assert.AreEqual(Direct.Executable, path);
            Assert.IsFalse(Held);
            if (RefuseLock) throw new UnauthorizedAccessException();
            Locks++;
            Held = true;
            checks = 0;
            return new Lease(this);
        }

        private bool Launch(ProcessStartInfo request)
        {
            Assert.IsTrue(Held);
            Assert.IsTrue(checks > 0);
            Assert.AreEqual(Direct.Executable, request.FileName);
            Assert.IsFalse(request.UseShellExecute);
            Assert.AreEqual("", request.Arguments);
            CollectionAssert.AreEqual(new[] { "--settings=ai-tools" }, request.ArgumentList.ToArray());
            Launches++;
            if (RefuseLaunch) throw new System.ComponentModel.Win32Exception(5);
            return true;
        }

        private sealed class Lease(Fixture fixture) : CompanionAccess.Image
        {
            public CompanionAccess.ImageId Id { get; } = fixture.Current;
            public void Dispose() => fixture.Held = false;
        }
    }
}
