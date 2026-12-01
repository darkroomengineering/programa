namespace Programa;

/// <summary>What a drop or a paste types into a terminal, as macOS's TerminalPasteboardPlanner:
/// files become their paths, quoted for the shell and separated by spaces.</summary>
internal static class TerminalTransfer
{
    /// <summary>A pasted image larger than this is not saved (macOS's limit).</summary>
    internal const long MaxImageBytes = 10 * 1024 * 1024;

    /// <summary>Characters that make a path need quotes in PowerShell, cmd.exe or bash.</summary>
    private const string Special = " \t&()[]{}^=;!'+,`~$@#%<>|*?\"";

    /// <summary>A path as a shell reads it: bare when nothing in it is special, else in double
    /// quotes, which PowerShell, cmd.exe and bash all take. A path with <c>$</c> or a backtick, which
    /// PowerShell and bash expand inside double quotes, goes in single quotes instead.</summary>
    internal static string Quote(string path)
    {
        if (path.Length > 0 && path.IndexOfAny(Special.ToCharArray()) < 0) return path;
        if (path.Contains('$') || path.Contains('`')) return "'" + path.Replace("'", "''", StringComparison.Ordinal) + "'";
        return "\"" + path + "\"";
    }

    /// <summary>The text a drop or paste of these files types: each path quoted, then a space
    /// between them, as macOS joins them.</summary>
    internal static string? PathsText(IEnumerable<string> paths)
    {
        var quoted = paths.Where(path => !string.IsNullOrEmpty(path)).Select(Quote).ToList();
        return quoted.Count == 0 ? null : string.Join(' ', quoted);
    }

    /// <summary>Where a pasted image is saved: the temporary folder, named as macOS names it
    /// (<c>clipboard-yyyy-MM-dd-HHmmss-xxxxxxxx.png</c>).</summary>
    internal static string ImagePath(DateTimeOffset now, Guid id, string? directory = null) =>
        Path.Combine(directory ?? Path.GetTempPath(), $"clipboard-{now:yyyy-MM-dd-HHmmss}-{id.ToString("N")[..8].ToUpperInvariant()}.png");
}
