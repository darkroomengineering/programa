namespace Programa;

/// <summary>The comments of one review: a Review panel's, or those the phone made on a diff no panel shows yet.</summary>
internal sealed class ReviewComments
{
    private static int _last;
    private readonly List<ReviewComment> _items = [];

    internal IReadOnlyList<ReviewComment> Items => _items;

    /// <summary>Adds a comment on new-file lines. Ids are unique in the app, so comments keep theirs when they
    /// move into a panel.</summary>
    internal ReviewComment Add(string file, int start, int end, string text)
    {
        if (start < 1 || end < start || string.IsNullOrWhiteSpace(file) || string.IsNullOrWhiteSpace(text) || text.Length > 65_536)
            throw new ControlException("invalid_params", Localizer.Get("ReviewCommentInvalid"));
        var comment = new ReviewComment($"comment-{Interlocked.Increment(ref _last)}", file, start, end, text.Trim(), DateTimeOffset.Now);
        _items.Add(comment);
        return comment;
    }

    internal void Add(IEnumerable<ReviewComment> comments) => _items.AddRange(comments);

    internal bool Remove(string id) => _items.RemoveAll(comment => comment.Id == id) > 0;

    internal void Clear() => _items.Clear();

    /// <summary>Flags the comments whose lines are not in <paramref name="files"/>.</summary>
    internal void Check(IReadOnlyList<ReviewFileDiff> files)
    {
        for (var index = 0; index < _items.Count; index++)
            _items[index] = _items[index] with { IsStale = !ReviewDiff.Anchored(_items[index], files) };
    }
}

/// <summary>Which worktree a Review panel acts on: the one its diff shows, wherever its terminal went since.</summary>
internal static class ReviewWorktree
{
    /// <summary>Whether comments on the diff of <paramref name="shown"/> may be pasted into a terminal in <paramref name="directory"/>.</summary>
    internal static bool CanSend(string? shown, string? directory) =>
        shown is not null && directory is not null && Same(shown, GlobalChatDiffs.WorktreeRoot(directory));

    /// <summary>Whether the panel must not follow its terminal from <paramref name="shown"/> to <paramref name="next"/>: a
    /// comment being typed belongs to the diff on screen, and a branch review's comments do not wait on the terminal
    /// as those on uncommitted changes do (<see cref="UnopenedReviews"/>).</summary>
    internal static bool Stays(string mode, string? shown, string? next, int comments, string draft) =>
        shown is not null && !Same(shown, next) && (!string.IsNullOrWhiteSpace(draft) || (mode == "branch" && comments > 0));

    internal static bool Same(string? first, string? second) => string.Equals(first, second, StringComparison.OrdinalIgnoreCase);
}

/// <summary>A terminal's comments that no Review panel shows, by the worktree they were made in (macOS
/// unopenedReviews). A panel takes them when it shows that worktree.</summary>
internal sealed class UnopenedReviews
{
    private readonly Dictionary<string, ReviewComments> _byRoot = new(StringComparer.OrdinalIgnoreCase);

    internal ReviewComments? Find(string root) => _byRoot.GetValueOrDefault(root);

    internal ReviewComments Open(string root)
    {
        if (!_byRoot.TryGetValue(root, out var comments)) _byRoot[root] = comments = new ReviewComments();
        return comments;
    }

    /// <summary>The comments made in <paramref name="root"/>, which the caller now holds.</summary>
    internal IReadOnlyList<ReviewComment> Take(string root) => _byRoot.Remove(root, out var comments) ? comments.Items : [];

    internal void Keep(string root, IReadOnlyList<ReviewComment> comments)
    {
        if (comments.Count > 0) Open(root).Add(comments);
    }

    internal void DropEmpty(string root)
    {
        if (Find(root) is { Items.Count: 0 }) _byRoot.Remove(root);
    }
}
