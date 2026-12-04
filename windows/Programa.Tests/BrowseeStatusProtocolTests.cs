using System.Text;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using static Darkroom.AppLink.Windows.CompanionDiscovery;

namespace Programa.Tests;

[TestClass]
public sealed class BrowseeStatusProtocolTests
{
    [DataRow("ready\n", "enabled")]
    [DataRow("disabled\n", "disabled")]
    [DataRow("ready", "unknown")]
    [DataRow("ready\nextra", "unknown")]
    [DataRow("ready\r\n", "unknown")]
    [DataRow("READY\n", "unknown")]
    [DataRow("", "unknown")]
    [TestMethod]
    public async Task ReadsOnlyExactStatusWithEndOfStream(string response, string expected)
    {
        using var pipe = new FixturePipe(response);
        var access = await BrowseeStatusProtocol.ReadVerified(pipe, () => true, CancellationToken.None);
        Assert.AreEqual(expected, access.ToString().ToLowerInvariant());
        Assert.AreEqual("{\"browsee_app_link_status\":1}\n", pipe.Request);
    }

    [TestMethod]
    public async Task NeverWritesWithoutVerificationOrAfterDeadline()
    {
        using var pipe = new FixturePipe("ready\n");
        Assert.AreEqual(OutsideAccess.Unknown,
            await BrowseeStatusProtocol.ReadVerified(pipe, () => false, CancellationToken.None));
        using var deadline = new CancellationTokenSource();
        Assert.AreEqual(OutsideAccess.Unknown, await BrowseeStatusProtocol.ReadVerified(pipe, () =>
        {
            deadline.Cancel();
            return true;
        }, deadline.Token));
        Assert.AreEqual("", pipe.Request);
    }

    [TestMethod]
    public void RequiresExactVersionMarker()
    {
        Assert.IsTrue(BrowseeStatusProtocol.SupportsProbe("DarkroomAppLinkVersion=1"));
        Assert.IsFalse(BrowseeStatusProtocol.SupportsProbe(null));
        Assert.IsFalse(BrowseeStatusProtocol.SupportsProbe("DarkroomAppLinkVersion=2"));
        Assert.IsFalse(BrowseeStatusProtocol.SupportsProbe("DarkroomAppLinkVersion=1 "));
    }

    private sealed class FixturePipe(string response) : MemoryStream
    {
        private readonly byte[] reply = Encoding.UTF8.GetBytes(response);
        private int offset;

        internal string Request => Encoding.UTF8.GetString(ToArray());

        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (offset == reply.Length) return ValueTask.FromResult(0);
            buffer.Span[0] = reply[offset++];
            return ValueTask.FromResult(1);
        }
    }
}
