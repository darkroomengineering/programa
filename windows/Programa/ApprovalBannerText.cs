using System.Text.RegularExpressions;

namespace Programa;

/// <summary>The lock screen gets a scrubbed copy. Cards and the notifications panel keep the original text.</summary>
internal static partial class ApprovalBannerText
{
    internal static string Display(string text)
    {
        // A missing suffix can contain a credential reader. Never show the prefix by itself.
        if (text.Length > 4096 || text.Contains('…') || SecretReader.IsMatch(text)) return "…";
        var safe = CIFailureLogScrubber.Scrub(HidingPaths(text));
        return safe.Contains(CIFailureLogScrubber.RedactedPlaceholder, StringComparison.Ordinal) ? "…" : safe;
    }

    private static readonly Regex SecretReader = new(
        @"[\\`^]\r?\n|\b(?:bearer|basic|chpasswd)\b|--(?:with-token|(?:password|passwd|token|secret)-stdin)\b"
        + @"|\b(?:sudo|passwd)\b[\s\S]*\s(?:(?-i:-[A-Za-z]*S[A-Za-z]*)|--stdin)\b",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.NonBacktracking);

    /// <summary><paramref name="text"/> with every word that holds a path hidden. In a command, a quoted or escaped word is
    /// hidden whole, so a path with spaces leaves no part behind, and an open quote (a cut-off command) runs to the end.</summary>
    internal static string HidingPaths(string text)
    {
        if (text.IndexOf(CompanionWorkspaceService.RunPrefix, StringComparison.Ordinal) is >= 0 and var run)
        {
            var command = run + CompanionWorkspaceService.RunPrefix.Length;
            return Hide(text[..command], Word()) + Hide(text[command..], ShellWord());
        }
        // A file approval's operand is one path, spaces included.
        if (FileUse().Match(text) is { Success: true } use)
        {
            var operand = use.Index + use.Length;
            return Hide(text[..operand], Word()) + "<path>";
        }
        return Hide(text, Word());
    }

    /// <summary>A command's output, line by line, with quoted paths hidden whole.</summary>
    internal static string HidingPathsInOutput(string output) =>
        string.Join('\n', output.Split('\n').Select(line => Hide(line, ShellWord())));

    /// <summary>The event's fields for a text a toast shows: an approval's name no path there.</summary>
    internal static IReadOnlyDictionary<string, string> RouteFields(RouteEvent routeEvent) =>
        !IsApproval(routeEvent) ? routeEvent.Fields
            : routeEvent.Fields.ToDictionary(field => field.Key, field => field.Key is "title" or "subtitle" or "body" ? HidingPaths(field.Value) : field.Value);

    internal static bool IsApproval(RouteEvent routeEvent) => routeEvent.Topic.EndsWith("/needs_input/permission", StringComparison.Ordinal);

    private static string Hide(string text, Regex word) => word.Replace(text, match => HoldsPath(match.Value) ? "<path>" : match.Value);

    private static bool HoldsPath(string word) => word.IndexOfAny(['/', '\\']) >= 0
        || word.TrimStart('"', '\'', '(', '<', '>').StartsWith('~') || FileName().IsMatch(word);

    [GeneratedRegex(@"\.[\p{L}_]|(?<!\p{N})\.\p{N}")]
    private static partial Regex FileName();

    // Apostrophes inside words such as "Bob's" do not start quoted paths.
    [GeneratedRegex("""(?:"(?:[^"\\]|\\[\s\S])*(?:"|\z)|(?<!\p{L})'[^']*(?:'|\z)|(?<=\p{L})'|\\[\s\S]|[^\s"'\\])+""")]
    private static partial Regex Word();

    [GeneratedRegex(@"Permission to use \S+ on ")]
    private static partial Regex FileUse();

    /// <summary>One word of a command, quotes and escapes included.</summary>
    [GeneratedRegex("""(?:"(?:[^"\\]|\\[\s\S])*(?:"|\z)|'[^']*(?:'|\z)|\\[\s\S]|[^\s"'\\])+""")]
    private static partial Regex ShellWord();
}
