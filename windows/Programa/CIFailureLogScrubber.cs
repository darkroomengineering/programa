using System.Text;
using System.Text.RegularExpressions;

namespace Programa;

/// <summary>Extracts a bounded failure tail from CI logs while stripping ANSI escapes, hidden characters, secrets, API
/// tokens, URLs and filesystem paths so sensitive data never reaches a notification, a phone or an agent (macOS
/// CIFailureLogScrubber). A CI log is written by whoever opened the pull request, so every pattern runs without
/// backtracking: the time is linear in the log, whatever the log holds.</summary>
internal static class CIFailureLogScrubber
{
    internal const int MaxLogExcerptBytes = 4 * 1024;
    internal const int MaxPromptBytes = 4 * 1024;
    internal const string RedactedPlaceholder = "[REDACTED]";

    private const string TruncationPrefix = "…\n";
    private const RegexOptions Options = RegexOptions.NonBacktracking | RegexOptions.CultureInvariant;

    private static readonly Regex AnsiEscape = new(@"\u001B(?:\[[0-9;?]*[ -/]*[@-~]|\][^\u0007\u001B]*(?:\u0007|\u001B\\))", Options);
    private static readonly Regex PemBlock = new(@"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----", Options);
    private static readonly Regex AuthHeader = new(@"(?i)\b((?:authorization\s*[:=]\s*)?(?:bearer|basic|token)\s+)([A-Za-z0-9._~+/=-]{8,})", Options);
    private static readonly Regex KeyValueSecret = new(
        @"(?i)(""?[A-Za-z0-9_.-]*(?:api[_-]?key|access[_-]?key|secret|token|password|passwd|private[_-]?key|credential|cookie|session[_-]?id|signing[_-]?key)[A-Za-z0-9_.-]*""?\s*[:=]\s*[""']?)([^\s"",;}\]']+)([""']?)",
        Options);
    private static readonly Regex KnownSecretToken = new(
        @"(?:\b(?:gh[pousr]_[A-Za-z0-9_]{12,}|github_pat_[A-Za-z0-9_]{16,}|sk-(?:ant-|proj-)?[A-Za-z0-9_-]{16,}|(?:pk|sk|rk)_(?:live|test)_[A-Za-z0-9]{12,}|(?:AKIA|ASIA)[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{20,}|npm_[A-Za-z0-9]{20,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,})\b)",
        Options);
    private static readonly Regex WindowsPath = new(@"[A-Za-z]:\\[^\s""'`<>|]+", Options);

    private const string LeadingWrappers = "([{\"'`<";
    private const string TrailingWrappers = ")]}\"'`>,;:";

    /// <summary>Scrubs ANSI escapes, control and hidden characters, secrets, tokens, URLs and paths from <paramref name="raw"/>.</summary>
    internal static string Scrub(string raw)
    {
        if (raw.Length == 0) return "";
        var text = raw.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
        text = AnsiEscape.Replace(text, "");
        text = StripControlAndHidden(text);
        text = PemBlock.Replace(text, RedactedPlaceholder);
        text = AuthHeader.Replace(text, "${1}" + RedactedPlaceholder);
        text = KeyValueSecret.Replace(text, "${1}" + RedactedPlaceholder + "${3}");
        text = KnownSecretToken.Replace(text, RedactedPlaceholder);
        text = WindowsPath.Replace(text, RedactedPlaceholder);
        return string.Join('\n', text.Split('\n').Select(ScrubWords));
    }

    /// <summary>A scrubbed tail of <paramref name="rawLog"/> capped strictly to <paramref name="maxBytes"/> UTF-8 bytes.</summary>
    internal static string ExtractTail(string rawLog, int maxBytes = MaxLogExcerptBytes)
    {
        var cap = Math.Max(0, maxBytes);
        if (cap == 0) return "";
        var trimmedRaw = rawLog.Trim();
        if (trimmedRaw.Length == 0) return "";

        // Bound the input before scrubbing so a huge log stays fast while plenty of tail is kept.
        var workingLimit = Math.Max(cap * 16, 64 * 1024);
        var preTruncated = Utf8Text.Bytes(trimmedRaw) > workingLimit;
        var workingSlice = preTruncated ? Utf8Text.Suffix(trimmedRaw, workingLimit) : trimmedRaw;

        var scrubbed = Scrub(workingSlice).Trim();
        if (scrubbed.Length == 0) return "";
        if (!preTruncated && Utf8Text.Bytes(scrubbed) <= cap) return scrubbed;

        var lines = scrubbed.Split('\n');
        var budget = Math.Max(0, cap - Utf8Text.Bytes(TruncationPrefix));
        var collected = new List<string>();
        var used = 0;
        for (var index = lines.Length - 1; index >= 0; index--)
        {
            var separator = collected.Count == 0 ? 0 : 1;
            var bytes = Utf8Text.Bytes(lines[index]);
            if (used + separator + bytes > budget) break;
            collected.Add(lines[index]);
            used += separator + bytes;
        }
        if (collected.Count > 0)
        {
            collected.Reverse();
            var result = TruncationPrefix + string.Join('\n', collected);
            return Utf8Text.Bytes(result) <= cap ? result : Utf8Text.Suffix(result, cap);
        }

        // A single line over the cap keeps its trailing characters behind an ellipsis.
        const string ellipsis = "…";
        var ellipsisBytes = Utf8Text.Bytes(ellipsis);
        return cap > ellipsisBytes ? ellipsis + Utf8Text.Suffix(scrubbed, cap - ellipsisBytes) : Utf8Text.Suffix(scrubbed, cap);
    }

    /// <summary>A bounded, agent-safe prompt from the failing checks and the scrubbed log excerpt. It always passes
    /// <see cref="GlobalChatFollowUp.Accepts"/> and fits <paramref name="maxBytes"/>.</summary>
    internal static string BuildPromptText(int prNumber, string headSha, IReadOnlyList<string> failingChecks, string logExcerpt, int maxBytes = MaxPromptBytes)
    {
        var cap = Math.Max(64, maxBytes);
        var shortSha = headSha.Length > 8 ? headSha[..8] : headSha;
        var checks = failingChecks.Select(name => CIFailureText.Summary(Scrub(name), 80)).Where(name => name.Length > 0).ToList();
        var checksLine = checks.Count == 0 ? "Failing checks: unknown" : $"Failing checks: {string.Join(", ", checks.Take(12))}";

        var header = $"CI checks failed on PR #{prNumber} ({shortSha}).\n{checksLine}";
        const string footer = "Please diagnose the CI failure and fix the root cause.";
        var withoutLog = Utf8Text.Bounded($"{header}\n{footer}", cap);

        var excerpt = Scrub(logExcerpt).Trim();
        if (excerpt.Length == 0) return withoutLog;

        const string logHeader = "\n\nFailure log tail:\n";
        var logFooter = $"\n\n{footer}";
        var overhead = Utf8Text.Bytes(header) + Utf8Text.Bytes(logHeader) + Utf8Text.Bytes(logFooter);
        if (overhead >= cap) return withoutLog;

        var allowed = cap - overhead;
        var bounded = Utf8Text.Bytes(excerpt) <= allowed ? excerpt : ExtractTail(excerpt, allowed);
        var prompt = $"{header}{logHeader}{bounded}{logFooter}";
        return Utf8Text.Bytes(prompt) <= cap ? prompt : Utf8Text.Bounded(prompt, cap);
    }

    /// <summary>Whether a word looks like a path, a URL or an opaque token (the heuristics every phone-bound text uses).</summary>
    internal static bool IsSensitiveWord(string word)
    {
        if (word.Contains("://", StringComparison.Ordinal) || word.StartsWith('~') || word.StartsWith('/') || (word.StartsWith('.') && word.Contains('/'))) return true;
        if (word.Count(c => c == '/') >= 2) return true;
        return word.Length >= 24 && word.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_' or '+' or '=' or '.');
    }

    private static string ScrubWords(string line)
    {
        var output = new List<string>();
        foreach (var token in line.Split([' ', '\t'], StringSplitOptions.RemoveEmptyEntries))
        {
            var scrubbed = ScrubToken(token);
            if (scrubbed == RedactedPlaceholder && output.Count > 0 && output[^1] == RedactedPlaceholder) continue;
            output.Add(scrubbed);
        }
        return string.Join(' ', output);
    }

    private static string ScrubToken(string token)
    {
        if (token == RedactedPlaceholder) return token;
        var start = 0;
        var end = token.Length;
        while (start < end && LeadingWrappers.Contains(token[start])) start++;
        while (end > start && TrailingWrappers.Contains(token[end - 1])) end--;
        if (start == end) return token;
        var core = token[start..end];
        return core != RedactedPlaceholder && IsSensitiveWord(core) ? token[..start] + RedactedPlaceholder + token[end..] : token;
    }

    private static string StripControlAndHidden(string text)
    {
        var builder = new StringBuilder(text.Length);
        foreach (var rune in text.EnumerateRunes())
        {
            if (rune.Value == '\n') builder.Append('\n');
            else if (rune.Value == '\t') builder.Append(' ');
            else if (!GlobalChatTasks.HidesText(rune)) builder.Append(rune.ToString());
        }
        return builder.ToString();
    }
}

/// <summary>One-line, bounded text for notifications (macOS PhonePushText.summary): words that look like paths, URLs or
/// tokens become an ellipsis, so only a short scrubbed summary leaves a terminal.</summary>
internal static class CIFailureText
{
    internal static string Summary(string text, int limit)
    {
        var words = new List<string>();
        foreach (var word in text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries))
        {
            var shown = CIFailureLogScrubber.IsSensitiveWord(word) ? "…" : word;
            if (shown == "…" && words.Count > 0 && words[^1] == "…") continue;
            words.Add(shown);
        }
        var line = string.Join(' ', words);
        var runes = line.EnumerateRunes().ToList();
        if (runes.Count <= limit) return line;
        return string.Concat(runes.Take(limit - 1).Select(rune => rune.ToString())).Trim(' ', '\t') + "…";
    }
}
