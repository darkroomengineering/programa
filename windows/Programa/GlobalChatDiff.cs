using System.Security.Cryptography;
using System.Text;

namespace Programa;

/// <summary>A terminal's uncommitted changes for the phone, read-only, as macOS's GlobalChatDiff: files and lines
/// past the caps are left out or noted, never sent.</summary>
internal sealed record GlobalChatDiff(Guid WorkspaceId, Guid SurfaceId, IReadOnlyList<GlobalChatDiff.File> Files, int OmittedFiles,
    GlobalChatDiff.DiffNote? Note, IReadOnlyList<GlobalChatDiff.Comment>? Comments = null, string? Worktree = null)
{
    internal enum DiffNote { NotRepository, Failed }

    /// <summary>Why a file shows no hunks, or a cut one only some.</summary>
    internal enum Skip { Binary, TooLarge, Untracked, Truncated }

    /// <summary>One string per line: a space, "+" or "-", then the line's text.</summary>
    internal sealed record Hunk(string Header, IReadOnlyList<string> Lines);

    /// <summary><see cref="Revision"/> names the changes the file had; Revert sends it back.</summary>
    internal sealed record File(string Path, string? OldPath, string Status, int Additions, int Deletions, IReadOnlyList<Hunk> Hunks, Skip? Skipped, string Revision);

    /// <summary>A pending review comment on the new-file lines of a file.</summary>
    internal sealed record Comment(Guid Id, string FilePath, int StartLine, int EndLine, string Text, bool IsStale);
}

/// <summary>Builds the phone's diff from a review snapshot, and checks what the phone sends back (macOS
/// GlobalChatDiffBuilder and GlobalChatDiffActions).</summary>
internal static class GlobalChatDiffs
{
    internal const int MaximumFiles = 40, MaximumLineBytes = 300, MaximumFileBytes = 16 * 1024, MaximumTotalBytes = 120 * 1024;
    /// <summary>The encoded diff stays under this, with room in the 256 KB response for JSON escaping.</summary>
    internal const int MaximumEncodedBytes = 200 * 1024;
    internal const int MaximumComments = 40, MaximumCommentBytes = 400, MaximumCommentPathBytes = 400, MaximumPathBytes = 1024, MaximumLine = 10_000_000;

    /// <summary>The diff of <paramref name="snapshot"/>, or one with only a note when git could not read it.</summary>
    internal static GlobalChatDiff Build(Guid workspaceId, Guid surfaceId, ReviewSnapshot? snapshot, bool notRepository = false)
    {
        if (snapshot is null) return new GlobalChatDiff(workspaceId, surfaceId, [], 0, notRepository ? GlobalChatDiff.DiffNote.NotRepository : GlobalChatDiff.DiffNote.Failed);
        var files = new List<GlobalChatDiff.File>();
        var omitted = 0;
        var total = 0;
        for (var index = 0; index < snapshot.Files.Count; index++)
        {
            if (index >= MaximumFiles || total >= MaximumTotalBytes)
            {
                omitted = snapshot.Files.Count - index;
                break;
            }
            var (file, bytes) = ConvertFile(snapshot.Files[index], Math.Min(MaximumFileBytes, MaximumTotalBytes - total));
            total += bytes;
            files.Add(file);
        }
        return Fit(new GlobalChatDiff(workspaceId, surfaceId, files, omitted, null));
    }

    /// <summary>Drops hunks from the last files until the encoded diff fits, so escaping never pushes it past the cap.</summary>
    private static GlobalChatDiff Fit(GlobalChatDiff diff)
    {
        var files = diff.Files.ToList();
        while (CompanionWire.Encode(CompanionWire.DiffNode(diff with { Files = files })).Length > MaximumEncodedBytes)
        {
            var index = files.FindLastIndex(file => file.Hunks.Count > 0);
            if (index < 0) break;
            files[index] = files[index] with { Hunks = [], Skipped = GlobalChatDiff.Skip.Truncated };
        }
        return diff with { Files = files };
    }

    private static (GlobalChatDiff.File File, int Bytes) ConvertFile(ReviewFileDiff file, int budget)
    {
        GlobalChatDiff.Skip? skip = file.Untracked ? GlobalChatDiff.Skip.Untracked : file.Note switch
        {
            "binary" => GlobalChatDiff.Skip.Binary,
            "too_large" => GlobalChatDiff.Skip.TooLarge,
            null => null,
            _ => GlobalChatDiff.Skip.Untracked,
        };
        int additions = 0, deletions = 0, bytes = 0;
        var hunks = new List<GlobalChatDiff.Hunk>();
        foreach (var hunk in file.Hunks)
        {
            if (skip is not (null or GlobalChatDiff.Skip.Truncated)) break;
            var lines = new List<string>();
            foreach (var line in hunk.Lines)
            {
                if (line.Kind == '+') additions++;
                else if (line.Kind == '-') deletions++;
                if (skip is not null) continue;
                var text = (line.Kind is '+' or '-' ? line.Kind : ' ') + Revealed(line.Text, MaximumLineBytes);
                var size = Encoding.UTF8.GetByteCount(text);
                if (bytes + size > budget)
                {
                    skip = GlobalChatDiff.Skip.Truncated;
                    continue;
                }
                bytes += size;
                lines.Add(text);
            }
            if (lines.Count > 0) hunks.Add(new GlobalChatDiff.Hunk(Revealed(hunk.Header, MaximumLineBytes), lines));
        }
        return (new GlobalChatDiff.File(Revealed(file.Path, 1024), file.OldPath is { } old ? Revealed(old, 1024) : null, file.Status,
            additions, deletions, hunks, skip, Revision(file)), bytes);
    }

    /// <summary>A digest of the file's whole change, capped lines included, so a revert can tell the file changed again.</summary>
    internal static string Revision(ReviewFileDiff file)
    {
        var text = new StringBuilder();
        void Add(string value) => text.Append(value).Append('\0');
        Add(file.Status);
        Add(file.OldPath ?? "");
        Add(file.Path);
        foreach (var hunk in file.Hunks)
        {
            Add(hunk.Header);
            foreach (var line in hunk.Lines)
            {
                Add(line.Kind.ToString());
                Add(line.Text);
            }
        }
        return Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text.ToString())));
    }

    /// <summary>Text with every hidden character shown as ⟨U+XXXX⟩ (line breaks and tabs stay), cut to
    /// <paramref name="limit"/> UTF-8 bytes with "…", as macOS's GlobalWorkspaceAccess.revealed.</summary>
    internal static string Revealed(string text, int limit = 4096)
    {
        var shown = new StringBuilder();
        var bytes = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            var piece = GlobalChatTasks.HidesText(rune) && rune.Value is not ('\n' or '\t') ? $"⟨U+{rune.Value:X4}⟩" : rune.ToString();
            bytes += Encoding.UTF8.GetByteCount(piece);
            if (bytes > limit)
            {
                shown.Append('…');
                break;
            }
            shown.Append(piece);
        }
        return shown.ToString();
    }

    /// <summary>The checkout holding <paramref name="directory"/>; null outside Git.</summary>
    internal static string? WorktreeRoot(string directory) => MainWindow.CompanionWorkspaceHost.RepositoryRoot(directory)?.Path;

    /// <summary>What the phone calls a worktree: a digest, so its path stays on the PC.</summary>
    internal static string WorktreeId(string root) =>
        Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(root.ToUpperInvariant())).AsSpan(0, 16));

    /// <summary>Whether a request made on the diff of <paramref name="worktree"/> may act on <paramref name="root"/>; an
    /// older phone names no worktree and acts on the terminal's.</summary>
    internal static bool ActsOn(string? worktree, string? root) => worktree is null || (root is not null && WorktreeId(root) == worktree);

    /// <summary>A repository-relative path: no root, no "." or ".." segment, no empty segment, no control character.</summary>
    internal static bool IsValidPath(string path) =>
        path.Length > 0 && Encoding.UTF8.GetByteCount(path) <= MaximumPathBytes && !path.StartsWith('/') && !path.Contains('\\')
        && !path.Any(char.IsControl) && !path.Split('/').Any(segment => segment is "" or "." or "..") && !(path.Length >= 2 && path[1] == ':');

    /// <summary>A comment's text: not blank, at most 400 bytes, no control character but a line break or tab.</summary>
    internal static bool IsValidText(string text) =>
        !string.IsNullOrWhiteSpace(text) && Encoding.UTF8.GetByteCount(text) <= MaximumCommentBytes
        && !text.Any(c => char.IsControl(c) && c is not ('\n' or '\t'));

    /// <summary>The id the phone knows a review comment by.</summary>
    internal static Guid CommentId(string reviewedSurfaceId, string commentId) => GlobalIds.For($"review-comment:{reviewedSurfaceId}:{commentId}");

    /// <summary>The pending comments the phone sees: at most 40, paths up to 400 bytes, text cut to 400 bytes.</summary>
    internal static IReadOnlyList<GlobalChatDiff.Comment> Comments(string reviewedSurfaceId, IEnumerable<ReviewComment> comments) =>
        comments.Where(comment => Encoding.UTF8.GetByteCount(comment.FilePath) <= MaximumCommentPathBytes).Take(MaximumComments)
            .Select(comment => new GlobalChatDiff.Comment(CommentId(reviewedSurfaceId, comment.Id), comment.FilePath, comment.Start, comment.End,
                Revealed(comment.Text, MaximumCommentBytes), comment.IsStale)).ToList();

    /// <summary>The message Ask to Fix sends: the owner's comments on that file, else a plain request.</summary>
    internal static string AskToFixMessage(string path, IReadOnlyList<ReviewComment> comments) =>
        comments.Count == 0 ? $"Please review and fix your changes in {path}." : ReviewDiff.Serialize(comments, $"Please fix your changes in {path}. Review comments");
}
