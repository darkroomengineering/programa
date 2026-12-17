using System.Text.Json;

namespace Programa;

/// <summary>A Git checkout Ultra may start tasks in (macOS MobileChatRepositoryConfiguration).</summary>
internal sealed record TaskRepository(Guid Id, string Name, string Checkout, bool GrantedByUltra = false);

/// <summary>Why a checkout could not be added to Task Access.</summary>
internal enum TaskGrantRefusal { Full, Invalid }

/// <summary>Settings › Task Access, as macOS's: the repositories Ultra may start tasks in, each a Git checkout's
/// top folder. The owner adds and removes them in Settings; a task Ultra proposes in a checkout outside it adds that
/// checkout when the owner presses Start, and it stays after the task ends. Kept in task-access.json beside the
/// app's other data. Everything here runs on the UI thread.</summary>
internal sealed class TaskAccess(string file)
{
    /// <summary>A generous bound that keeps task-access.json and the phone's repository list small; the file format
    /// is unchanged, so a list saved under a lower bound reads as it was.</summary>
    internal const int MaximumRepositories = 64;

    internal static readonly TaskAccess Shared = new(Path.Combine(BuildIdentity.DataDirectory, $"task-access{BuildIdentity.DevSuffix}.json"));

    private List<TaskRepository>? _repositories;

    /// <summary>Raised after a change, so Settings and the chat show it.</summary>
    internal event Action? Changed;
    internal event Action? Removed;

    internal bool Contains(TaskRepository repository) =>
        Repositories.Any(item => item.Id == repository.Id && Worktrees.SamePath(item.Checkout, repository.Checkout));

    internal IReadOnlyList<TaskRepository> Repositories => _repositories ??= Load();

    /// <summary>The grant for <paramref name="checkout"/>, a checkout's top folder: the one already there, or a new one.</summary>
    internal (TaskRepository? Granted, TaskGrantRefusal? Refused) Grant(string checkout, bool byUltra)
    {
        checkout = checkout.TrimEnd('\\', '/');
        var current = Repositories;
        if (current.FirstOrDefault(item => Worktrees.SamePath(item.Checkout, checkout)) is { } existing) return (existing, null);
        var name = Path.GetFileName(checkout.TrimEnd('\\', '/'));
        if (!Path.IsPathFullyQualified(checkout) || name.Length == 0 || GlobalChatTasks.HidesAny(checkout)) return (null, TaskGrantRefusal.Invalid);
        if (current.Count >= MaximumRepositories) return (null, TaskGrantRefusal.Full);
        var granted = new TaskRepository(Guid.NewGuid(), name, checkout, byUltra);
        if (!Save([.. current, granted])) return (null, TaskGrantRefusal.Invalid);
        return (granted, null);
    }

    internal void Remove(Guid id)
    {
        var kept = Repositories.Where(item => item.Id != id).ToList();
        if (kept.Count != Repositories.Count && Save(kept)) Removed?.Invoke();
    }

    private List<TaskRepository> Load()
    {
        try
        {
            if (!File.Exists(file) || new FileInfo(file).Length > 256 * 1024) return [];
            var loaded = JsonSerializer.Deserialize<List<TaskRepository>>(File.ReadAllBytes(file), GlobalChatJson.Options) ?? [];
            return loaded.Where(item => Path.IsPathFullyQualified(item.Checkout) && item.Name.Length > 0)
                .DistinctBy(item => item.Checkout.TrimEnd('\\').ToUpperInvariant()).Take(MaximumRepositories).ToList();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or NotSupportedException) { return []; }
    }

    private bool Save(List<TaskRepository> repositories)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            var staged = file + ".tmp";
            File.WriteAllBytes(staged, JsonSerializer.SerializeToUtf8Bytes(repositories, GlobalChatJson.Options));
            File.Move(staged, file, overwrite: true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
        _repositories = repositories;
        Changed?.Invoke();
        return true;
    }
}
