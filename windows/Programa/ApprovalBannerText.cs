using System.Text.RegularExpressions;

namespace Programa;

/// <summary>What an approval says in a toast (macOS ApprovalBannerText). The cards and the notifications panel show the
/// whole command; a toast can be read by anyone near the PC, on the lock screen too, so it names no path.</summary>
internal static partial class ApprovalBannerText
{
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
            return Hide(text[..operand], Word()) + (HoldsPath(text[operand..]) ? "<path>" : text[operand..]);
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

    private static bool HoldsPath(string word) => word.IndexOfAny(['/', '\\']) >= 0 || word.TrimStart('"', '\'', '(', '<', '>').StartsWith('~');

    [GeneratedRegex(@"\S+")]
    private static partial Regex Word();

    [GeneratedRegex(@"Permission to use \S+ on ")]
    private static partial Regex FileUse();

    /// <summary>One word of a command, quotes and escapes included.</summary>
    [GeneratedRegex("""(?:"(?:[^"\\]|\\[\s\S])*(?:"|\z)|'[^']*(?:'|\z)|\\[\s\S]|[^\s"'\\])+""")]
    private static partial Regex ShellWord();
}
