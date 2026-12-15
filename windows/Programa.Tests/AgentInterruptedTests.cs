using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class AgentInterruptedTests
{
    [TestMethod]
    public void TheBannerNamesTheAgentAsMacOSDoes()
    {
        Assert.AreEqual("Claude", TerminalView.AgentBrand("claude"));
        Assert.AreEqual("Claude", TerminalView.AgentBrand("claude-code"));
        Assert.AreEqual("Codex", TerminalView.AgentBrand("codex"));
        Assert.AreEqual("OpenCode", TerminalView.AgentBrand("opencode"));
        Assert.IsNull(TerminalView.AgentBrand("aider"));
    }

    [TestMethod]
    public void AReturningAgentHidesTheBannerWithoutForgettingTheInterruption()
    {
        var banner = new InterruptedBannerState();
        Assert.IsFalse(banner.Visible(agentPresent: false), "nothing was interrupted");
        banner.Interrupt();
        Assert.IsTrue(banner.Visible(agentPresent: false));
        // The agent is back without its hooks (screen, process or its own report): hidden while it runs.
        Assert.IsFalse(banner.Visible(agentPresent: true));
        // A transient match ends: the interruption still stands.
        Assert.IsTrue(banner.Visible(agentPresent: false));
        banner.Resolve();
        Assert.IsFalse(banner.Visible(agentPresent: false), "resumed, dismissed or a new hook session");
    }

    [TestMethod]
    public void OnlyAProgramReportAfterTheInterruptionCountsAsTheAgentsReturn()
    {
        var banner = new InterruptedBannerState();
        banner.NoteProgramReport();
        banner.Interrupt();
        Assert.IsFalse(banner.ProgramReportedSince, "the dead agent's last report is stale");
        banner.NoteProgramReport();
        Assert.IsTrue(banner.ProgramReportedSince);
        banner.Interrupt();
        Assert.IsFalse(banner.ProgramReportedSince, "each interruption starts over");
    }
}
