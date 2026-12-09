using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Programa;

/// <summary>The notice an agent prints when it stops at its usage limit, read from its terminal text (macOS
/// UsageLimitNotice). Claude Code: "You've hit your limit · resets 3pm (Europe/Lisbon)", "5-hour limit reached ∙ resets
/// 4am", "Claude AI usage limit reached|1764601200". Codex: "You’ve hit your usage limit. … try again at 4:12 PM.",
/// "… Try again in 2 hours 13 minutes." <see cref="Line"/> is the notice line with its leading decoration stripped; the
/// same line seen again is the same notice. <see cref="ResetsAt"/> is null when no reset time could be read.</summary>
internal sealed record UsageLimitNotice(string Line, DateTimeOffset? ResetsAt)
{
    /// <summary>The furthest ahead a reset may be. Claude Code's weekly limit is the longest window.</summary>
    internal static readonly TimeSpan MaximumWait = TimeSpan.FromDays(8);

    /// <summary>The last limit notice among the final <paramref name="lines"/> non-empty lines. Only a line that starts
    /// with a notice, after the glyphs the agents print before one, counts, so a reply that quotes one does not.</summary>
    internal static UsageLimitNotice? Find(string text, DateTimeOffset now, TimeZoneInfo timeZone, int lines = 12)
    {
        var tail = Tail(text, lines);
        for (var index = tail.Count - 1; index >= 0; index--)
        {
            var line = Stripped(tail[index]);
            if (!NoticeStart.IsMatch(line)) continue;
            // A narrow terminal wraps the notice, so its time can sit on the next line.
            var notice = string.Join(' ', new[] { line }.Concat(tail.Skip(index + 1).Take(2)));
            return new UsageLimitNotice(line, Parse(notice, now, timeZone));
        }
        return null;
    }

    /// <summary>When the limit in <paramref name="text"/> resets. A time without a date is its next occurrence after
    /// <paramref name="now"/>; a time zone in parentheses overrides <paramref name="timeZone"/>. Wording this does not
    /// recognise between the keyword and the time gives null rather than a guess.</summary>
    internal static DateTimeOffset? Parse(string text, DateTimeOffset now, TimeZoneInfo timeZone) =>
        UnboundedParse(text, now, timeZone) is { } date && date - now <= MaximumWait ? date : null;

    /// <summary>Whether Enter in this terminal could do something other than send a typed message: Claude Code's
    /// limit menu, where Enter picks the highlighted option, or its own automatic continue.</summary>
    internal static bool BlocksTyping(string text, int lines = 12)
    {
        var tail = Tail(text, lines).Select(Stripped).ToList();
        if (tail.Any(line => MenuMarkers.Any(marker => line.Contains(marker, StringComparison.OrdinalIgnoreCase)))) return true;
        if (tail.Any(line => CursorOption.IsMatch(line))) return true;
        // Numbered lines under the notice are menu options; above it they are the agent's reply.
        var notice = tail.FindLastIndex(line => NoticeStart.IsMatch(line));
        return notice >= 0 && tail.Skip(notice + 1).Any(line => NumberedOption.IsMatch(line));
    }

    private static List<string> Tail(string text, int limit)
    {
        var lines = text.Split(['\r', '\n']).Select(line => line.Trim(' ', '\t')).Where(line => line.Length > 0).ToList();
        return lines.Skip(Math.Max(0, lines.Count - limit)).ToList();
    }

    /// <summary>Drops only the glyphs Claude Code (⎿ ⏺ ● ⚠ │) and Codex (■ ⚠ │) print before a message.</summary>
    private static string Stripped(string line)
    {
        var index = 0;
        foreach (var rune in line.EnumerateRunes())
        {
            if (!LeadingGlyphs.Contains(rune.Value) && !Rune.IsWhiteSpace(rune)) break;
            index += rune.Utf16SequenceLength;
        }
        return line[index..];
    }

    private static readonly HashSet<int> LeadingGlyphs = [0x23BF, 0x23FA, 0x25CF, 0x25A0, 0x26A0, 0xFE0F, 0x2502];

    private static readonly string[] MenuMarkers =
    [
        "What do you want to do?", "Stop and wait for limit to reset", "Wait for limit to reset",
        "continue automatically", "Upgrade your plan", "Ask your admin for more usage", "Add funds to continue",
        "Continuing shortly", "Continuing automatically", "· limit resets", "Press enter to continue", "continuing now",
        "is continuing your task",
    ];

    private static DateTimeOffset? UnboundedParse(string text, DateTimeOffset now, TimeZoneInfo timeZone)
    {
        if (EpochNotice.Match(text) is { Success: true } epoch && long.TryParse(epoch.Groups[1].Value, out var seconds))
            return DateTimeOffset.FromUnixTimeSeconds(seconds);
        if (Keyword.Match(text) is not { Success: true } keyword) return null;
        var rest = keyword.Groups[2].Value;
        return keyword.Groups[1].Success ? ParseDuration(rest) is { } wait ? now + wait : null : ParseTime(rest, now, timeZone);
    }

    private static TimeSpan? ParseDuration(string text)
    {
        if (Duration.Match(text) is not { Success: true } match) return null;
        var seconds = 0.0;
        var parts = DurationPart.Matches(match.Value);
        foreach (Match part in parts)
        {
            if (!double.TryParse(part.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var amount)) return null;
            seconds += amount * char.ToLowerInvariant(part.Groups[2].Value[0]) switch { 'd' => 86_400, 'h' => 3_600, 'm' => 60, _ => 1 };
        }
        return parts.Count == 0 || seconds <= 0 ? null : TimeSpan.FromSeconds(seconds);
    }

    private static DateTimeOffset? ParseTime(string text, DateTimeOffset now, TimeZoneInfo timeZone)
    {
        if (Clock.Match(text) is not { Success: true } match || !int.TryParse(match.Groups[4].Value, out var hour)) return null;
        var minute = match.Groups[5].Success ? int.Parse(match.Groups[5].Value, CultureInfo.InvariantCulture) : 0;
        if (minute >= 60) return null;
        if (match.Groups[6].Success)
        {
            if (hour is < 1 or > 12) return null;
            hour = hour % 12 + (char.ToLowerInvariant(match.Groups[6].Value[0]) == 'p' ? 12 : 0);
        }
        // "resets 3" with neither a minute nor am/pm is not a time.
        else if (!match.Groups[5].Success || hour >= 24) return null;
        var zone = match.Groups[7].Success && Zone(match.Groups[7].Value) is { } named ? named : timeZone;
        var local = TimeZoneInfo.ConvertTime(now, zone).DateTime;
        try
        {
            if (!match.Groups[1].Success)
            {
                var today = new DateTime(local.Year, local.Month, local.Day, hour, minute, 0, DateTimeKind.Unspecified);
                var next = At(today, zone);
                return next > now ? next : At(today.AddDays(1), zone);
            }
            var month = Array.FindIndex(Months, name => match.Groups[1].Value.StartsWith(name, StringComparison.OrdinalIgnoreCase)) + 1;
            var day = int.Parse(match.Groups[2].Value, CultureInfo.InvariantCulture);
            if (month == 0 || day is < 1 or > 31) return null;
            if (match.Groups[3].Success) return At(new DateTime(int.Parse(match.Groups[3].Value, CultureInfo.InvariantCulture), month, day, hour, minute, 0), zone);
            // A reset that passed moments ago stays in the past instead of moving to next year.
            var earliest = now - TimeSpan.FromDays(1);
            var year = TimeZoneInfo.ConvertTime(earliest, zone).Year;
            for (var attempt = 0; attempt < 5; attempt++, year++)
            {
                if (day > DateTime.DaysInMonth(year, month)) continue;
                var candidate = At(new DateTime(year, month, day, hour, minute, 0), zone);
                if (candidate > earliest) return candidate;
            }
            return null;
        }
        catch (ArgumentException) { return null; }
    }

    private static DateTimeOffset At(DateTime local, TimeZoneInfo zone) =>
        new(TimeZoneInfo.ConvertTimeToUtc(DateTime.SpecifyKind(local, DateTimeKind.Unspecified), zone), TimeSpan.Zero);

    /// <summary>A time zone named in a notice: an IANA id such as Europe/Lisbon, or UTC.</summary>
    private static TimeZoneInfo? Zone(string name) =>
        name.Equals("UTC", StringComparison.OrdinalIgnoreCase) || name.Equals("GMT", StringComparison.OrdinalIgnoreCase) ? TimeZoneInfo.Utc
        : TimeZoneInfo.TryFindSystemTimeZoneById(name, out var zone) ? zone : null;

    private static readonly string[] Months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"];

    private static Regex Expression(string pattern) => new(pattern, RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    private static readonly Regex NoticeStart = Expression(
        @"^(?:you['’]ve (?:hit|reached) your\b[^.·∙]*\blimit|claude(?: ai)? usage limit reached|(?:\d{1,3}[- ]hours?|weekly|daily|session|usage|opus|sonnet) limit reached\b)");
    private static readonly Regex EpochNotice = Expression(@"usage limit reached\|(\d{10})\b");
    /// <summary>Group 1 is set for a relative reset ("in 2 hours"); group 2 is the text after the keyword.</summary>
    private static readonly Regex Keyword = Expression(
        @"\b(?:(?:resets?|try again|available again)\s+(in)\b|(?:resets?|will reset|try again|available again)(?:\s+(?:at|on))?\b)\s*(.*)$");
    private static readonly Regex Duration = Expression(
        @"^(?:\d{1,4}\s*(?:days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)\b[\s,]*(?:and\s+)?)+");
    private static readonly Regex CursorOption = Expression(@"^[❯›>▶]\s*\d{1,2}[.)]\s");
    private static readonly Regex NumberedOption = Expression(@"^\d{1,2}[.)]\s+\S");
    private static readonly Regex DurationPart = Expression(@"(\d{1,4})\s*(days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)\b");
    /// <summary>Groups: 1 month, 2 day, 3 year, 4 hour, 5 minute, 6 am/pm, 7 time zone.</summary>
    private static readonly Regex Clock = Expression(
        @"^(?:(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(?:(\d{4}),?\s+)?(?:at\s+)?)?(\d{1,2})(?::(\d{2}))?\s*(?:([ap])\.?\s?m\b\.?)?(?=$|[\s.,·∙)(])(?:\s*\(([^)\s]+)\))?");
}
