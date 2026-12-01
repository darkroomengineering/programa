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
}
