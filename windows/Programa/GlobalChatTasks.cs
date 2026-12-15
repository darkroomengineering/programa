using System.Globalization;
using System.Text;
using System.Text.Json.Serialization;

namespace Programa;

/// <summary>Where a proposed task runs (macOS GlobalChatTaskProposal.Source). The card shows it, and Start runs only
/// the source the card showed. Windows does not clone, so there is no clone case. The kind names each case where a card
/// is kept on disk.</summary>
[JsonPolymorphic(TypeDiscriminatorPropertyName = "kind")]
[JsonDerivedType(typeof(GlobalChatTaskSource.Granted), "granted")]
[JsonDerivedType(typeof(GlobalChatTaskSource.GrantedCheckout), "grantedCheckout")]
[JsonDerivedType(typeof(GlobalChatTaskSource.Checkout), "checkout")]
internal abstract record GlobalChatTaskSource
{
    /// <summary>A repository in Task Access.</summary>
    internal sealed record Granted(Guid RepositoryId) : GlobalChatTaskSource;
    /// <summary>A repository in Task Access whose card shows its path: Ultra added it, or another has the same name.</summary>
    internal sealed record GrantedCheckout(Guid RepositoryId, string Path) : GlobalChatTaskSource;
    /// <summary>A Git checkout on this PC; Start adds it to Task Access.</summary>
    internal sealed record Checkout(string Path) : GlobalChatTaskSource;
}

/// <summary>A task Ultra proposes. Nothing runs until the owner presses Start.</summary>
internal sealed record GlobalChatTaskProposal(Guid Id, GlobalChatTaskSource Source, string RepositoryName, string Title, string Prompt)
{
    /// <summary>The path the card shows, when it shows one.</summary>
    internal string? ShownPath => Source switch
    {
        GlobalChatTaskSource.GrantedCheckout granted => granted.Path,
        GlobalChatTaskSource.Checkout checkout => checkout.Path,
        _ => null,
    };
}

/// <summary>The task as the provider's answer gives it, before any of it is checked.</summary>
internal sealed record GlobalChatProposedTask(Guid? RepositoryId, string? Repository, string? Title, string? Prompt);

/// <summary>How a started task went (macOS GlobalChatController.run).</summary>
internal abstract record GlobalTaskOutcome
{
    /// <summary>The agent reported running in its new workspace and has the prompt.</summary>
    internal sealed record Started(Guid WorkspaceId, Guid? SurfaceId) : GlobalTaskOutcome;
    /// <summary>The agent never reported running, so the workspace and worktree were removed.</summary>
    internal sealed record Removed : GlobalTaskOutcome;
    /// <summary>The agent never reported running, and something still runs in the workspace, so it stays.</summary>
    internal sealed record LeftOpen(Guid WorkspaceId, Guid? SurfaceId) : GlobalTaskOutcome;
    /// <summary>The worktree or workspace could not be made; nothing is left.</summary>
    internal sealed record Failed : GlobalTaskOutcome;
}

/// <summary>Task Access and the workspaces a started task opens, as the Global chat uses them.</summary>
internal interface IGlobalChatTasks
{
    IReadOnlyList<TaskRepository> Repositories();
    /// <summary>The top folder of the Git work tree holding <paramref name="path"/>, or null. Runs git: off the UI thread.</summary>
    string? TopLevel(string path);
    (TaskRepository? Granted, TaskGrantRefusal? Refused) Grant(string checkout);
    /// <summary>Opens a workspace on a new worktree of <paramref name="repository"/> on <paramref name="branch"/>, named
    /// <paramref name="title"/>, starts <paramref name="provider"/> in it and, once its hooks report it running, gives it
    /// <paramref name="prompt"/>. Called on the UI thread.</summary>
    Task<GlobalTaskOutcome> StartAsync(TaskRepository repository, string branch, string title, string prompt, GlobalChatProvider provider, Func<bool> allowsTasks);
}

/// <summary>The checks a task passes before its card is shown, as macOS's GlobalChatController.proposal.</summary>
internal static class GlobalChatTasks
{
    internal const int MaximumTitleBytes = 240, MaximumPromptBytes = 4 * 1024;

    /// <summary>The worktree branch a task starts on, as macOS names it.</summary>
    internal static string Branch(Guid id) => $"programa-mobile/{id.ToString("D").ToLowerInvariant()}";

    /// <summary>The task card is the owner's only view of what will run, so text must not be able to hide part of
    /// itself: control, format and other invisible characters (variation selectors, fillers), and line or paragraph
    /// separators (macOS hidesText).</summary>
    internal static bool HidesText(Rune rune)
    {
        var category = Rune.GetUnicodeCategory(rune);
        return category is UnicodeCategory.Control or UnicodeCategory.Format || DefaultIgnorable(rune.Value)
            || rune.Value is 0x2028 or 0x2029 or 0x2800 or 0x1D159 or 0xFFFC;
    }

    internal static bool HidesAny(string text) => text.EnumerateRunes().Any(HidesText);

    /// <summary>Unicode's Default_Ignorable_Code_Point property, which .NET does not expose.</summary>
    private static bool DefaultIgnorable(int value) => value is 0x00AD or 0x034F or 0x061C or 0x115F or 0x1160 or 0x17B4 or 0x17B5
        or >= 0x180B and <= 0x180F or >= 0x200B and <= 0x200F or >= 0x202A and <= 0x202E or >= 0x2060 and <= 0x206F
        or 0x3164 or >= 0xFE00 and <= 0xFE0F or 0xFEFF or 0xFFA0 or >= 0xFFF0 and <= 0xFFF8 or >= 0x1BCA0 and <= 0x1BCA3
        or >= 0x1D173 and <= 0x1D17A or >= 0xE0000 and <= 0xE0FFF;

    /// <summary>Rejects padding that would push part of the prompt out of view on the card: more than 80 lines, more
    /// than two blank lines in a row, or runs of more than 24 whitespace characters.</summary>
    internal static bool ShowsWhole(string prompt)
    {
        var lines = prompt.Split('\n');
        if (lines.Length > 80) return false;
        var blanks = 0;
        foreach (var line in lines)
        {
            blanks = line.All(char.IsWhiteSpace) ? blanks + 1 : 0;
            if (blanks > 2) return false;
            var run = 0;
            foreach (var character in line)
            {
                run = char.IsWhiteSpace(character) ? run + 1 : 0;
                if (run > 24) return false;
            }
        }
        return true;
    }

    /// <summary>The card for <paramref name="task"/>, or null when any part of it fails a check or names no repository
    /// this PC has. <paramref name="topLevel"/> runs git, so callers stay off the UI thread.</summary>
    internal static GlobalChatTaskProposal? Proposal(GlobalChatProposedTask task, IReadOnlyList<TaskRepository> repositories, Func<string, string?> topLevel)
    {
        var title = task.Title?.Trim();
        var prompt = task.Prompt?.Trim();
        if (string.IsNullOrEmpty(title) || Utf8Text.Bytes(title) > MaximumTitleBytes || title.StartsWith('/') || HidesAny(title)) return null;
        if (string.IsNullOrEmpty(prompt) || Utf8Text.Bytes(prompt) > MaximumPromptBytes || prompt.StartsWith('/')
            || prompt.EnumerateRunes().Any(rune => HidesText(rune) && rune.Value is not ('\n' or '\t')) || !ShowsWhole(prompt)) return null;
        if (Source(task, repositories, topLevel) is not (var source, var name)) return null;
        var proposal = new GlobalChatTaskProposal(Guid.NewGuid(), source, name, title, prompt);
        // The card shows the name and any path verbatim, so neither may hide part of itself either.
        return name.Length == 0 || HidesAny(name) || (proposal.ShownPath is { } path && HidesAny(path)) ? null : proposal;
    }

    /// <summary>A catalog id wins over a path. A path must be a checkout's top folder; one already in Task Access is
    /// that grant.</summary>
    private static (GlobalChatTaskSource Source, string Name)? Source(GlobalChatProposedTask task, IReadOnlyList<TaskRepository> repositories, Func<string, string?> topLevel)
    {
        if (task.RepositoryId is { } id)
            return repositories.FirstOrDefault(item => item.Id == id) is { } granted ? (GrantedSource(granted, repositories), granted.Name) : null;
        var raw = task.Repository?.Trim();
        if (string.IsNullOrEmpty(raw) || Utf8Text.Bytes(raw) > 1_024 || HidesAny(raw) || !Path.IsPathFullyQualified(raw)) return null;
        string full;
        try { full = Path.GetFullPath(raw).TrimEnd('\\'); }
        catch (Exception error) when (error is ArgumentException or NotSupportedException or PathTooLongException) { return null; }
        // The owner gave the top of the work tree, so a folder inside one is not taken for it.
        if (topLevel(full) is not { } top || !Worktrees.SamePath(top, full)) return null;
        if (repositories.FirstOrDefault(item => Worktrees.SamePath(item.Checkout, top)) is { } existing)
            return (GrantedSource(existing, repositories), existing.Name);
        var name = Path.GetFileName(top.TrimEnd('\\'));
        return name.Length == 0 ? null : (new GlobalChatTaskSource.Checkout(top), name);
    }

    /// <summary>The card shows a granted repository's path when its name alone could mislead: Ultra added it rather
    /// than the owner, or another granted repository has the same name.</summary>
    internal static GlobalChatTaskSource GrantedSource(TaskRepository repository, IReadOnlyList<TaskRepository> repositories) =>
        repository.GrantedByUltra || repositories.Any(item => item.Id != repository.Id && item.Name == repository.Name)
            ? new GlobalChatTaskSource.GrantedCheckout(repository.Id, repository.Checkout)
            : new GlobalChatTaskSource.Granted(repository.Id);

    /// <summary>Whether the source still names a repository in Task Access, at the same path when it shows one.</summary>
    internal static TaskRepository? Resolve(GlobalChatTaskSource source, IReadOnlyList<TaskRepository> repositories) => source switch
    {
        GlobalChatTaskSource.Granted granted => repositories.FirstOrDefault(item => item.Id == granted.RepositoryId),
        GlobalChatTaskSource.GrantedCheckout shown => repositories.FirstOrDefault(item => item.Id == shown.RepositoryId && Worktrees.SamePath(item.Checkout, shown.Path)),
        _ => null,
    };
}
