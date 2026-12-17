using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Programa;

internal sealed record RunSnapshot(DateTimeOffset Updated, RunAttempt[] Attempts, long Truncated, string SelectionKey)
{
    internal static readonly string[] Keys = ["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens", "reasoningTokens", "totalTokens"];
    private static readonly HashSet<string> Models =
    [
        "claude-opus-5-5",
        "claude-sonnet-5-5",
        "claude-fable-5-2",
        "claude-haiku-5-5",
        "gpt-6.3-astra",
        "gpt-6.2-sol",
        "gemini-4-hydrogen-medium",
        "gemini-4-neon-high",
        "claude-opus-5-5-medium",
        "claude-sonnet-5-5-medium",
    ];

    internal bool IsStale(DateTimeOffset now) => (now - Updated).TotalSeconds is < 0 or >= 300;

    internal string Diagnostics(int index, DateTimeOffset now)
    {
        var row = Attempts[index];
        var timestamp = Updated.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", System.Globalization.CultureInfo.InvariantCulture);
        var fields = new List<string>
        {
            $"capturedAt={timestamp}", IsStale(now) ? "stale=true" : "stale=false",
            $"statusAtCapture={row.Outcome}", $"reason={row.Reason}",
            $"evidence={row.Evidence}", $"retries={row.Retry}",
        };
        if (row.Duration is long ms) fields.Add($"durationMs={ms}");
        for (int i = 0; i < row.Counts.Length; i++)
            if (row.Counts[i] is long value) fields.Add($"{Keys[i]}={value}");
        return string.Join("\n", fields);
    }

    private static void Require(bool valid)
    {
        if (!valid) throw new JsonException();
    }

    private static void Fields(JsonElement row, params string[] names)
    {
        var required = new HashSet<string>(names, StringComparer.Ordinal);
        foreach (var item in row.EnumerateObject()) Require(required.Remove(item.Name));
        Require(required.Count == 0);
    }

    private static long Count(JsonElement value)
    {
        long number = value.GetInt64();
        Require(number is >= 0 and <= 9007199254740991);
        return number;
    }

    private static long? Optional(JsonElement value) => value.ValueKind == JsonValueKind.Null ? null : Count(value);

    private static long?[] Usage(JsonElement value)
    {
        Fields(value, Keys);
        return Keys.Select(key => Optional(value.GetProperty(key))).ToArray();
    }

    internal static RunSnapshot? Parse(string? text, string scope)
    {
        if (string.IsNullOrEmpty(scope) || string.IsNullOrEmpty(text) || Encoding.UTF8.GetByteCount(text) > 65536) return null;
        try
        {
            using var doc = JsonDocument.Parse(text);
            var root = doc.RootElement;
            Fields(root, "schemaVersion", "updatedAt", "attempts", "truncated", "totals");
            Require(Count(root.GetProperty("schemaVersion")) == 1);
            var timestamp = root.GetProperty("updatedAt");
            Require(timestamp.GetString() is { } iso && iso.Length >= 17 && iso.Contains('T') && (iso.EndsWith('Z') || iso[^6] is '+' or '-'));
            var updated = timestamp.GetDateTimeOffset();
            long truncated = Count(root.GetProperty("truncated"));
            _ = Usage(root.GetProperty("totals"));
            var rows = root.GetProperty("attempts");
            Require(rows.GetArrayLength() is >= 1 and <= 50);
            var attempts = new List<RunAttempt>();
            foreach (var row in rows.EnumerateArray())
            {
                Fields(row, "order", "retry", "harness", "model", "durationMs", "outcome", "evidence", "stopReason", "usage");
                var order = Count(row.GetProperty("order"));
                Require(order > (attempts.LastOrDefault()?.Order ?? 0));
                var harness = row.GetProperty("harness").GetString();
                var model = row.GetProperty("model").GetString();
                var reason = row.GetProperty("stopReason").GetString();
                var evidence = row.GetProperty("evidence").GetString();
                Require(harness is "claude" or "agy" or "codex");
                Require(model == null || Models.Contains(model));
                Require(evidence is "pass" or "fail" or "cannot_tell" or "missing");
                string outcome = reason switch
                {
                    "completed" => "succeeded",
                    "running" => "in_progress",
                    "cancelled" => "cancelled",
                    "approval" => "escalated",
                    "policy" => "escalated",
                    "quota" => "escalated",
                    "timeout" => "failed",
                    "error" => "failed",
                    "interrupted" => "failed",
                    "unknown" => "in_progress",
                    _ => throw new JsonException(),
                };
                Require(row.GetProperty("outcome").GetString() == outcome);
                var counts = Usage(row.GetProperty("usage"));
                Require(counts[0] == null || (counts[2] ?? 0) + (counts[3] ?? 0) <= counts[0]);
                Require(counts[1] == null || (counts[4] ?? 0) <= counts[1]);
                Require(counts[0] + counts[1] == counts[5]);
                Require(reason != "completed" || (counts[5] != null && evidence == "pass"));
                attempts.Add(new RunAttempt(order, Count(row.GetProperty("retry")), harness!, model, outcome,
                    evidence!, reason!, Optional(row.GetProperty("durationMs")), counts));
            }
            var key = Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(scope + "\0" + text)));
            return new RunSnapshot(updated, attempts.ToArray(), truncated, key);
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException or ArgumentException)
        {
            return null;
        }
    }
}

internal sealed record RunAttempt(long Order, long Retry, string Harness, string? Model, string Outcome,
    string Evidence, string Reason, long? Duration, long?[] Counts)
{
    internal string Status => Reason == "running" && Retry > 0 ? "retrying" : Reason;
    internal long?[] Metrics => [Duration, .. Counts];
}
