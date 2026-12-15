using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Programa;

/// <summary>What a provider CLI proved about its signed-in account. Holds only a per-session HMAC fingerprint,
/// never the raw account identifiers (Engine OSS-393 contract, macOS EngineAccountEvidence).</summary>
internal abstract record EngineAccountEvidence(string Harness)
{
    internal sealed record Verified(string Harness, string Fingerprint, long ObservedAt, string? ExecutablePath)
        : EngineAccountEvidence(Harness);
    internal sealed record Unauthenticated(string Harness) : EngineAccountEvidence(Harness);
    internal sealed record NotInstalled(string Harness) : EngineAccountEvidence(Harness);
    internal sealed record Unverifiable(string Harness) : EngineAccountEvidence(Harness);
}

internal enum EngineLaunchRefusalKind
{
    ExpiredPolicy,
    StalePolicyOrReading,
    InvalidHandoff,
    SilentFallbackForbidden,
    PreviewOnlySeatBlocked,
    UnsupportedSeat,
    NotInstalled,
    Unauthenticated,
    UnverifiableAccount,
    StaleAccountEvidence,
    AccountIdentityMismatch,
}

internal sealed record EngineLaunchRefusal(EngineLaunchRefusalKind Kind, string? Harness = null);

/// <summary>Captured at confirmation, kept in memory only. Never written to the handoff JSON or the log.</summary>
internal sealed record EngineAccountBinding(string Harness, string Fingerprint, long ObservedAt, string ExecutablePath);

internal sealed record EngineVerifiedSeat(EngineRecommendation.SeatHandoff Seat, string ExecutablePath,
    EngineAccountBinding Binding);

/// <summary>The gate's answer for a whole handoff: every seat is ready, or nothing launches.</summary>
internal abstract record EngineLaunchDecision
{
    internal sealed record Ready(EngineVerifiedSeat[] Seats) : EngineLaunchDecision;
    internal sealed record Refused(EngineLaunchRefusal Refusal) : EngineLaunchDecision;
}

/// <summary>Account-bound launch checks shared by confirmation and launch. Pure: the caller supplies the probe,
/// the clock and the session key, so no provider CLI runs here.</summary>
internal static partial class EngineAccountGate
{
    internal const long EvidenceFreshnessMs = 10_000;
    internal const long EvidenceMaxFutureSkewMs = 5_000;
    private const string FingerprintDomain = "engine-audit-account-v1";

    private static readonly string[] ClaudeUserKeys = ["accountId", "email", "userId"];
    private static readonly string[] ClaudeContextKeys = ["orgId", "organizationId"];
    private static readonly string[] CodexUserKeys = ["accountId", "email", "subject", "userId"];
    private static readonly string[] CodexContextKeys = ["orgId", "organizationId", "planType", "type"];
    private static readonly string[] AgyUserKeys = ["accountId", "email", "userId"];
    private static readonly string[] AgyContextKeys = ["orgId", "organizationId", "projectId"];
    private static readonly HashSet<string> AgySignedOut =
        ["logged_out", "not_logged_in", "signed_out", "not_signed_in", "not_authenticated", "unauthenticated"];
    private static readonly HashSet<string> AgySignedIn = ["logged_in", "signed_in", "authenticated"];
    private static readonly Dictionary<string, string> AgyKvUserKeys =
        new() { ["email"] = "email", ["accountid"] = "accountId", ["userid"] = "userId" };
    private static readonly Dictionary<string, string> AgyKvContextKeys =
        new() { ["orgid"] = "orgId", ["organizationid"] = "organizationId", ["projectid"] = "projectId" };

    /// <summary>The v1 launch allowlist. A harness outside it is never launched.</summary>
    internal static string? LaunchCommand(string harness) => harness is "claude" or "codex" or "agy" ? harness : null;

    private static string? Family(string harness) => harness switch
    {
        "claude" => "claude",
        "codex" => "codex",
        "agy" => "gemini",
        _ => null,
    };

    /// <summary>HMAC-SHA256 over Engine's canonical form, so a fingerprint matches Engine's for the same key.</summary>
    internal static string? Fingerprint(string harness, IReadOnlyDictionary<string, string> fields, byte[] key)
    {
        if (Family(harness) is not { } family || fields.Count == 0) return null;
        var canonical = new StringBuilder("[");
        foreach (var (name, value) in fields.OrderBy(pair => pair.Key, StringComparer.Ordinal))
        {
            if (canonical.Length > 1) canonical.Append(',');
            canonical.Append('[');
            AppendJsonString(canonical, name);
            canonical.Append(',');
            AppendJsonString(canonical, value);
            canonical.Append(']');
        }
        canonical.Append(']');
        var mac = HMACSHA256.HashData(key, Encoding.UTF8.GetBytes($"{FingerprintDomain}\0{family}\0{canonical}"));
        return Convert.ToHexStringLower(mac);
    }

    // JSON.stringify's string escaping. System.Text.Json escapes '+', '<' and non-ASCII, which would change the digest.
    private static void AppendJsonString(StringBuilder output, string text)
    {
        output.Append('"');
        for (var index = 0; index < text.Length; index++)
        {
            var c = text[index];
            switch (c)
            {
                case '"': output.Append("\\\""); break;
                case '\\': output.Append("\\\\"); break;
                case '\b': output.Append("\\b"); break;
                case '\f': output.Append("\\f"); break;
                case '\n': output.Append("\\n"); break;
                case '\r': output.Append("\\r"); break;
                case '\t': output.Append("\\t"); break;
                default:
                    var pairedHigh = char.IsHighSurrogate(c) && index + 1 < text.Length && char.IsLowSurrogate(text[index + 1]);
                    if (pairedHigh)
                    {
                        output.Append(c).Append(text[++index]);
                    }
                    else if (c < 0x20 || char.IsSurrogate(c))
                    {
                        output.Append("\\u").Append(((int)c).ToString("x4"));
                    }
                    else
                    {
                        output.Append(c);
                    }
                    break;
            }
        }
        output.Append('"');
    }

    private static bool FingerprintsEqual(string left, string right) =>
        left.Length > 0 && CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(left), Encoding.UTF8.GetBytes(right));

    /// <summary>An absolute local path whose file is the expected CLI (claude.exe, codex.cmd and so on). Checked with
    /// Windows path rules on every OS so the result does not depend on where the tests run.</summary>
    internal static bool IsSafeExecutablePath(string path, string expectedCommand)
    {
        if (path.Length is < 4 or > 1024 || !char.IsAsciiLetter(path[0]) || path[1] != ':' || path[2] != '\\'
            || path.Any(char.IsControl) || path.AsSpan(2).Contains(':') || path.IndexOfAny(['/', '"', '%', '<', '>', '|', '?', '*']) >= 0
            || path[3..].Split('\\').Any(part => part.Length == 0 || part.EndsWith('.') || part.EndsWith(' ')))
            return false;
        var name = path[(path.LastIndexOf('\\') + 1)..];
        var dot = name.LastIndexOf('.');
        if (dot <= 0) return false;
        var extension = name[dot..];
        return name[..dot].Equals(expectedCommand, StringComparison.OrdinalIgnoreCase)
            && (extension.Equals(".exe", StringComparison.OrdinalIgnoreCase) || extension.Equals(".cmd", StringComparison.OrdinalIgnoreCase));
    }

    internal static EngineLaunchRefusal? VerifyEvidence(string harness, EngineAccountEvidence evidence, long now,
        out EngineAccountBinding? binding, string? expectedFingerprint = null, string? expectedExecutablePath = null)
    {
        binding = null;
        if (evidence.Harness != harness) return new(EngineLaunchRefusalKind.UnverifiableAccount, harness);
        switch (evidence)
        {
            case EngineAccountEvidence.NotInstalled:
                return new(EngineLaunchRefusalKind.NotInstalled, harness);
            case EngineAccountEvidence.Unauthenticated:
                return new(EngineLaunchRefusalKind.Unauthenticated, harness);
            case EngineAccountEvidence.Verified verified:
                var fingerprint = verified.Fingerprint.Trim();
                if (fingerprint.Length == 0 || LaunchCommand(harness) is not { } command
                    || verified.ExecutablePath is not { } path || !IsSafeExecutablePath(path, command))
                    return new(EngineLaunchRefusalKind.UnverifiableAccount, harness);
                if (verified.ObservedAt < 0 || now - verified.ObservedAt > EvidenceFreshnessMs
                    || verified.ObservedAt > now + EvidenceMaxFutureSkewMs)
                    return new(EngineLaunchRefusalKind.StaleAccountEvidence, harness);
                if ((expectedFingerprint is not null && !FingerprintsEqual(fingerprint, expectedFingerprint))
                    || (expectedExecutablePath is not null && !expectedExecutablePath.Equals(path, StringComparison.OrdinalIgnoreCase)))
                    return new(EngineLaunchRefusalKind.AccountIdentityMismatch, harness);
                binding = new EngineAccountBinding(harness, fingerprint, verified.ObservedAt, path);
                return null;
            default:
                return new(EngineLaunchRefusalKind.UnverifiableAccount, harness);
        }
    }

    private static EngineLaunchRefusal? PolicyRefusal(EngineRecommendation report, long now) => report.WarningKey(now) switch
    {
        "EngineExpired" => new(EngineLaunchRefusalKind.ExpiredPolicy),
        not null => new(EngineLaunchRefusalKind.StalePolicyOrReading),
        null when report.Outcome == "manual" => new(EngineLaunchRefusalKind.InvalidHandoff),
        null => null,
    };

    private static EngineLaunchRefusal? HandoffRefusal(EngineRecommendation report,
        EngineRecommendation.LaunchHandoff handoff, long now)
    {
        if (handoff.AllowSilentFallback) return new(EngineLaunchRefusalKind.SilentFallbackForbidden);
        if (PolicyRefusal(report, now) is { } policy) return policy;
        if (!report.IsHandoffValid(handoff, now) || handoff.Seats.Length == 0)
            return new(EngineLaunchRefusalKind.InvalidHandoff);
        if (handoff.Outcome != "review" || handoff.Seats.Any(seat => seat.ExpectedAccount != "current"))
            return new(EngineLaunchRefusalKind.PreviewOnlySeatBlocked);
        return handoff.Seats.FirstOrDefault(seat => LaunchCommand(seat.Harness) is null) is { } unsupported
            ? new(EngineLaunchRefusalKind.UnsupportedSeat, unsupported.Harness)
            : null;
    }

    /// <summary>At confirmation: binds each harness in the handoff to the account its CLI proves right now. One probe
    /// per harness; a refusal blocks launch but leaves the non-executing handoff copy available.</summary>
    internal static EngineLaunchRefusal? Bind(EngineRecommendation report, EngineRecommendation.LaunchHandoff handoff,
        Func<string, EngineAccountEvidence> probe, Func<long> clock, out Dictionary<string, EngineAccountBinding> bindings)
    {
        bindings = [];
        if (HandoffRefusal(report, handoff, clock()) is { } refusal) return refusal;
        foreach (var harness in handoff.Seats.Select(seat => seat.Harness).Distinct())
        {
            var evidence = probe(harness);
            var now = clock();
            if (PolicyRefusal(report, now) is { } policy)
            {
                bindings = [];
                return policy;
            }
            if (VerifyEvidence(harness, evidence, now, out var binding) is { } evidenceRefusal)
            {
                bindings = [];
                return evidenceRefusal;
            }
            bindings[harness] = binding!;
        }
        return null;
    }

    /// <summary>Immediately before launch: re-probes every harness and requires the same account and the same
    /// executable as confirmation, with fresh evidence and a still-valid handoff. All seats pass or none launch.</summary>
    internal static EngineLaunchDecision VerifyBeforeLaunch(EngineRecommendation report,
        EngineRecommendation.LaunchHandoff handoff, IReadOnlyDictionary<string, EngineAccountBinding> confirmed,
        Func<string, EngineAccountEvidence> probe, Func<long> clock)
    {
        if (HandoffRefusal(report, handoff, clock()) is { } refusal) return new EngineLaunchDecision.Refused(refusal);
        var live = new Dictionary<string, EngineAccountBinding>();
        foreach (var harness in handoff.Seats.Select(seat => seat.Harness).Distinct())
        {
            if (!confirmed.TryGetValue(harness, out var expected) || expected.Harness != harness)
                return new EngineLaunchDecision.Refused(new(EngineLaunchRefusalKind.UnverifiableAccount, harness));
            var evidence = probe(harness);
            var now = clock();
            if (HandoffRefusal(report, handoff, now) is { } late) return new EngineLaunchDecision.Refused(late);
            if (VerifyEvidence(harness, evidence, now, out var binding, expected.Fingerprint, expected.ExecutablePath)
                is { } evidenceRefusal)
                return new EngineLaunchDecision.Refused(evidenceRefusal);
            live[harness] = binding!;
        }
        // Evidence for the first harness can age while later ones are probed; recheck all at one instant.
        var dispatchNow = clock();
        if (HandoffRefusal(report, handoff, dispatchNow) is { } atDispatch)
            return new EngineLaunchDecision.Refused(atDispatch);
        if (live.Values.FirstOrDefault(binding => dispatchNow - binding.ObservedAt > EvidenceFreshnessMs
            || binding.ObservedAt > dispatchNow + EvidenceMaxFutureSkewMs) is { } aged)
            return new EngineLaunchDecision.Refused(new(EngineLaunchRefusalKind.StaleAccountEvidence, aged.Harness));
        return new EngineLaunchDecision.Ready([.. handoff.Seats.Select(seat =>
            new EngineVerifiedSeat(seat, live[seat.Harness].ExecutablePath, live[seat.Harness]))]);
    }

    // Check the clock again on the UI thread. A dispatcher queue can stall after the probe.
    internal static EngineLaunchRefusal? ValidateDispatch(EngineRecommendation report,
        EngineRecommendation.LaunchHandoff handoff, EngineLaunchDecision.Ready ready, long now)
    {
        if (HandoffRefusal(report, handoff, now) is { } refusal) return refusal;
        if (!ready.Seats.Select(item => item.Seat).SequenceEqual(handoff.Seats))
            return new(EngineLaunchRefusalKind.InvalidHandoff);
        foreach (var verified in ready.Seats)
        {
            var binding = verified.Binding;
            if (binding.Harness != verified.Seat.Harness || binding.ExecutablePath != verified.ExecutablePath
                || !IsSafeExecutablePath(verified.ExecutablePath, verified.Seat.Harness))
                return new(EngineLaunchRefusalKind.UnverifiableAccount, verified.Seat.Harness);
            if (now - binding.ObservedAt > EvidenceFreshnessMs || binding.ObservedAt > now + EvidenceMaxFutureSkewMs)
                return new(EngineLaunchRefusalKind.StaleAccountEvidence, verified.Seat.Harness);
        }
        return null;
    }

    // Parsers for each CLI's status output, matching Engine's src/lib/audit-account.ts and macOS EngineAccountProbe.

    internal static EngineAccountEvidence ParseClaudeStatus(string stdout, int? exitCode, byte[] key, long now,
        string? executablePath)
    {
        if (!TryParseObject(stdout.Trim(), out var root) || Bool(root, "loggedIn") is not { } loggedIn)
            return new EngineAccountEvidence.Unverifiable("claude");
        if (!loggedIn) return new EngineAccountEvidence.Unauthenticated("claude");
        if (exitCode != 0) return new EngineAccountEvidence.Unverifiable("claude");
        var nested = Object(root, "account");
        return Verified("claude", root, nested, ClaudeUserKeys, ClaudeContextKeys, key, now, executablePath);
    }

    /// <summary>Parses the JSON-RPC response to codex app-server's account/read request.</summary>
    internal static EngineAccountEvidence ParseCodexAccountResponse(string responseLine, byte[] key, long now,
        string? executablePath)
    {
        if (!TryParseObject(responseLine.Trim(), out var message) || message.TryGetProperty("error", out _)
            || Object(message, "result") is not { } result)
            return new EngineAccountEvidence.Unverifiable("codex");
        if (!result.TryGetProperty("account", out var account) || account.ValueKind is not (JsonValueKind.Object or JsonValueKind.Null))
            return new EngineAccountEvidence.Unverifiable("codex");
        if (account.ValueKind == JsonValueKind.Null) return new EngineAccountEvidence.Unauthenticated("codex");
        return Verified("codex", account, null, CodexUserKeys, CodexContextKeys, key, now, executablePath);
    }

    internal static EngineAccountEvidence ParseAgyStatus(string stdout, string stderr, int? exitCode, byte[] key,
        long now, string? executablePath)
    {
        var trimmed = stdout.Trim();
        if (!trimmed.StartsWith('{')) return ParseAgyKeyValue(stdout, stderr, exitCode, key, now, executablePath);
        if (!TryParseObject(trimmed, out var root)) return new EngineAccountEvidence.Unverifiable("agy");
        var status = root.TryGetProperty("status", out var raw) && raw.ValueKind == JsonValueKind.String
            ? NormalizeStatus(raw.GetString()!) : null;
        if (Bool(root, "loggedIn") == false || Bool(root, "authenticated") == false
            || (status is not null && AgySignedOut.Contains(status)))
            return new EngineAccountEvidence.Unauthenticated("agy");
        if (exitCode != 0) return new EngineAccountEvidence.Unverifiable("agy");
        var signedIn = Bool(root, "loggedIn") == true || Bool(root, "authenticated") == true
            || (status is not null && AgySignedIn.Contains(status));
        if (!signedIn) return new EngineAccountEvidence.Unverifiable("agy");
        return Verified("agy", root, Object(root, "account"), AgyUserKeys, AgyContextKeys, key, now, executablePath);
    }

    // Follows macOS: a bare signed-in line must be anchored, so prose such as "Signed in previously" proves nothing.
    private static EngineAccountEvidence ParseAgyKeyValue(string stdout, string stderr, int? exitCode, byte[] key,
        long now, string? executablePath)
    {
        var sawSignedOut = SignedOutPhrase().IsMatch($"{stdout}\n{stderr}");
        var sawSignedIn = false;
        var user = new Dictionary<string, string>();
        var context = new Dictionary<string, string>();
        foreach (var rawLine in stdout.Split('\n'))
        {
            var line = rawLine.Trim();
            if (line.Length == 0) continue;
            if (SignedOutPhrase().IsMatch(line))
            {
                sawSignedOut = true;
                continue;
            }
            var pair = KeyValueLine().Match(line);
            if (!pair.Success)
            {
                if (AnchoredSignedInLine().IsMatch(line)) sawSignedIn = true;
                continue;
            }
            var name = string.Concat(pair.Groups[1].Value.Where(char.IsAsciiLetterOrDigit)).ToLowerInvariant();
            var value = pair.Groups[2].Value.Trim();
            if (name is "loggedin" or "authenticated")
            {
                if (value.Equals("false", StringComparison.OrdinalIgnoreCase)) sawSignedOut = true;
                else if (value.Equals("true", StringComparison.OrdinalIgnoreCase)) sawSignedIn = true;
            }
            else if (name == "status")
            {
                var normalized = NormalizeStatus(value);
                if (AgySignedOut.Contains(normalized) || SignedOutPhrase().IsMatch(value)) sawSignedOut = true;
                else if (AgySignedIn.Contains(normalized)) sawSignedIn = true;
            }
            else if (name is "loggedinas" or "signedinas")
            {
                if (SimpleEmail().IsMatch(value) && user.TryAdd("email", value)) sawSignedIn = true;
            }
            else if (AgyKvUserKeys.TryGetValue(name, out var userKey))
            {
                user.TryAdd(userKey, value);
            }
            else if (AgyKvContextKeys.TryGetValue(name, out var contextKey))
            {
                context.TryAdd(contextKey, value);
            }
        }
        if (sawSignedOut) return new EngineAccountEvidence.Unauthenticated("agy");
        if (exitCode != 0 || !sawSignedIn || user.Count == 0) return new EngineAccountEvidence.Unverifiable("agy");
        foreach (var (name, value) in context) user[name] = value;
        return Fingerprint("agy", user, key) is { } digest
            ? new EngineAccountEvidence.Verified("agy", digest, now, executablePath)
            : new EngineAccountEvidence.Unverifiable("agy");
    }

    private static EngineAccountEvidence Verified(string harness, JsonElement source, JsonElement? fallback,
        string[] userKeys, string[] contextKeys, byte[] key, long now, string? executablePath)
    {
        var fields = Fields(source, fallback, userKeys);
        if (fields.Count == 0) return new EngineAccountEvidence.Unverifiable(harness);
        foreach (var (name, value) in Fields(source, fallback, contextKeys)) fields[name] = value;
        return Fingerprint(harness, fields, key) is { } digest
            ? new EngineAccountEvidence.Verified(harness, digest, now, executablePath)
            : new EngineAccountEvidence.Unverifiable(harness);
    }

    private static Dictionary<string, string> Fields(JsonElement source, JsonElement? fallback, string[] keys)
    {
        var fields = new Dictionary<string, string>();
        foreach (var name in keys)
            if ((Text(source, name) ?? (fallback is { } nested ? Text(nested, name) : null)) is { } value)
                fields[name] = value;
        return fields;
    }

    private static bool TryParseObject(string text, out JsonElement root)
    {
        root = default;
        try
        {
            using var document = JsonDocument.Parse(text, new JsonDocumentOptions { AllowDuplicateProperties = false });
            if (document.RootElement.ValueKind != JsonValueKind.Object) return false;
            root = document.RootElement.Clone();
            return true;
        }
        catch (JsonException) { return false; }
    }

    private static bool? Bool(JsonElement source, string name) =>
        source.TryGetProperty(name, out var value) && value.ValueKind is JsonValueKind.True or JsonValueKind.False
            ? value.GetBoolean() : null;

    private static JsonElement? Object(JsonElement source, string name) =>
        source.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Object ? value : null;

    private static string? Text(JsonElement source, string name) =>
        source.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String
            && value.GetString()!.Trim() is { Length: > 0 } trimmed ? trimmed : null;

    private static string NormalizeStatus(string raw) => StatusSeparators().Replace(raw.Trim().ToLowerInvariant(), "_");

    [GeneratedRegex(@"\b(?:not(?:\s+yet)?\s+(?:logged[ -]?in|signed[ -]?in|authenticated)|logged[ -]?out|signed[ -]?out|unauthenticated)\b", RegexOptions.IgnoreCase)]
    private static partial Regex SignedOutPhrase();

    [GeneratedRegex(@"^(?:logged[ -]?in|signed[ -]?in|authenticated)(?:\s+as\s+\S+)?$", RegexOptions.IgnoreCase)]
    private static partial Regex AnchoredSignedInLine();

    [GeneratedRegex(@"^([A-Za-z][A-Za-z0-9 _-]{0,40})\s*[:=]\s*(.+)$")]
    private static partial Regex KeyValueLine();

    [GeneratedRegex(@"^[^\s@]+@[^\s@]+\.[^\s@]+$")]
    private static partial Regex SimpleEmail();

    [GeneratedRegex(@"[\s-]+")]
    private static partial Regex StatusSeparators();
}
