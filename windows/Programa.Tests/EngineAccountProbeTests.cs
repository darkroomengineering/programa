using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class EngineAccountProbeTests
{
    private const string Init = "{\"id\":0,\"result\":{}}\n";
    private const string Reply = "{\"id\":1,\"result\":{\"account\":{\"email\":\"mock@example.invalid\"}}}";

    // The provider keeps the pipe open after the reply. A read past it must time out.
    private sealed class OpenPipe(params string[] chunks) : TextReader
    {
        private int _index;
        internal TaskCompletionSource Pending { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public override async ValueTask<int> ReadAsync(Memory<char> buffer, CancellationToken cancellationToken = default)
        {
            if (_index == chunks.Length)
            {
                Pending.SetResult();
                await Task.Delay(Timeout.Infinite, cancellationToken);
            }
            var chunk = chunks[_index++];
            chunk.AsMemory().CopyTo(buffer);
            return chunk.Length;
        }
    }

    [TestMethod]
    public async Task CodexReadsShortResponsesWithoutWaitingForEof()
    {
        using var source = new CancellationTokenSource(TimeSpan.FromSeconds(2));
        using var pipe = new OpenPipe(Init, "{\"method\":\"notice\"}\n", Reply[..21], Reply[21..] + "\r\n");
        using var requests = new StringWriter();
        Assert.AreEqual(Reply, (await EngineAccountProbe.ReadCodexAsync(pipe, requests, source.Token)).Trim());
        StringAssert.Contains(requests.ToString(), "\"method\":\"account/read\"");
        StringAssert.Contains(requests.ToString(), "\"refreshToken\":false");
        Assert.IsFalse(pipe.Pending.Task.IsCompleted);
    }

    [TestMethod]
    public async Task CodexStopsWhenServerNeverReplies()
    {
        using var source = new CancellationTokenSource(TimeSpan.FromSeconds(3));
        using var pipe = new OpenPipe(Init);
        var read = EngineAccountProbe.ReadCodexAsync(pipe, TextWriter.Null, source.Token);
        await pipe.Pending.Task.WaitAsync(source.Token);
        await source.CancelAsync();
        await Assert.ThrowsAsync<OperationCanceledException>(() => read);
    }

    [TestMethod]
    public async Task CodexRejectsMismatchedRepliesAndOversizedUnterminatedOutput()
    {
        foreach (var text in new[] { Reply + "\n", Init + "{\"id\":2,\"result\":{}}\n", Init + new string('X', 65_537) })
        {
            using var input = new StringReader(text);
            await Assert.ThrowsAsync<InvalidDataException>(() =>
                EngineAccountProbe.ReadCodexAsync(input, TextWriter.Null, CancellationToken.None));
        }
    }

    [TestMethod]
    public void UsesExactBinaryAndStripsProviderOverrides()
    {
        const string path = @"C:\Program Files\tools\codex.exe";
        var start = EngineAccountProbe.StartInfo(path, "codex");
        Assert.AreEqual(path, start.FileName);
        CollectionAssert.AreEqual(new[] { "app-server" }, start.ArgumentList.ToArray());
        Assert.IsFalse(start.UseShellExecute);
        var environment = new Dictionary<string, string> { ["OPENAI_API_KEY"] = "synthetic", ["OTHER"] = "ok" };
        EngineAccountProbe.ClearOverrides(environment);
        Assert.AreEqual("ok", environment["OTHER"]);
        foreach (var key in new[] { "OPENAI_API_KEY", "CLAUDE_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY", "CODEX_API_KEY" })
        {
            Assert.IsFalse(start.Environment.ContainsKey(key));
            Assert.AreEqual(string.Empty, environment[key]);
        }
    }

    [TestMethod]
    public void VerifiedSplitIsConsumedEvenIfStartupFails()
    {
        var command = EngineAccountProbe.Command(@"C:\Tools\codex.exe", "--model", "gpt-6.3-astra");
        var split = new EngineAccountProbe.SplitLaunch(command, 100);
        Assert.AreSame(command, split.Take(101, false, @"C:\Work"));
        Assert.IsNull(split.Take(102, false, @"C:\Work"));
        var missingDirectory = new EngineAccountProbe.SplitLaunch(command, 100);
        Assert.IsNull(missingDirectory.Take(101, false, null));
        Assert.IsNull(missingDirectory.Take(102, false, @"C:\Work"));
        Assert.IsNull(new EngineAccountProbe.SplitLaunch(command, 100).Take(101, true, @"C:\Work"));
        Assert.IsNull(new EngineAccountProbe.SplitLaunch(command, 100).Take(10_101, false, @"C:\Work"));
    }

    [TestMethod]
    public void NpmShimUsesFixedArgumentsAndRejectsUnsafePaths()
    {
        const string path = @"C:\Tools Here\codex.cmd";
        var start = EngineAccountProbe.StartInfo(path, "codex");
        Assert.AreEqual("/d /v:off /s /c \"\"C:\\Tools Here\\codex.cmd\" app-server\"", start.Arguments);
        var program = EngineAccountProbe.Command(path, "--model", "gpt-6.3-astra");
        Assert.AreEqual(start.FileName, program.Program);
        Assert.AreEqual("\"\"C:\\Tools Here\\codex.cmd\" --model gpt-6.3-astra\"", program.Arguments[^1]);
        Assert.Throws<ArgumentException>(() => EngineAccountProbe.StartInfo(@"C:\%USER%\codex.cmd", "codex"));
        Assert.Throws<ArgumentException>(() => EngineAccountProbe.StartInfo(path, "agy"));
        Assert.Throws<ArgumentException>(() => EngineAccountProbe.Command(path, "--model", "a&b"));
        Assert.Throws<ArgumentException>(() => EngineAccountProbe.Command(@"C:\Tools & Setup\codex.cmd", "--model", "gpt-6.3-astra"));
        Assert.Throws<ArgumentException>(() => EngineAccountProbe.Command(@"C:\%APPDATA%\codex.cmd", "--model", "gpt-6.3-astra"));
        Assert.Throws<ArgumentException>(() => EngineAccountProbe.Command(@"C:\Tools\other.cmd", "--model", "gpt-6.3-astra"));
    }
}
