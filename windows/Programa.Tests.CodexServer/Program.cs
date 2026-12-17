using System.Diagnostics;
using System.Text;
using System.Text.Json;

// Usage: Programa.Tests.CodexServer <success|refusal> <trace path>
// Writes <trace path>.entered, .received and .ready as Stopwatch timestamps as each phase finishes,
// because the reader can kill this process at any point.
var trace = args[1];
void Mark(string phase) => File.WriteAllText($"{trace}.{phase}", $"{Stopwatch.GetTimestamp()}");

Mark("entered");
using var input = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false));
using var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { NewLine = "\n" };
var first = input.ReadLine();
Mark("received");

if (args[0] == "refusal")
{
    Mark("ready");
    output.WriteLine("""{"id":0,"error":{"message":"no"}}""");
    output.Flush();
    Thread.Sleep(TimeSpan.FromSeconds(30));
    return 0;
}

// Answers initialize, then expects exactly initialized, account/read and account/rateLimits/read.
if (first is null || !first.Contains("\"method\":\"initialize\"")) return 3;
output.WriteLine("""{"id":0,"result":{"userAgent":"x"}}""");
output.Flush();
var methods = Enumerable.Range(0, 3).Select(_ =>
{
    var line = input.ReadLine();
    if (line is null) return null;
    using var message = JsonDocument.Parse(line);
    return message.RootElement.TryGetProperty("method", out var method) ? method.GetString() : null;
}).ToArray();
if (string.Join(',', methods) != "initialized,account/read,account/rateLimits/read") return 4;
output.WriteLine("""{"jsonrpc":"2.0","method":"note","params":{}}""");
output.WriteLine("""{"id":1,"result":{"account":{"type":"chatgpt","email":"person@example.com"}}}""");
Mark("ready");
output.WriteLine("""{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":24,"windowDurationMins":300,"resetsAt":1785171600},"secondary":{"usedPercent":31,"windowDurationMins":10080,"resetsAt":1785664800}}}}""");
output.Flush();
Thread.Sleep(TimeSpan.FromSeconds(30));
return 0;
