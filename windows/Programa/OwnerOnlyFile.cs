using System.Security.AccessControl;
using System.Security.Principal;

namespace Programa;

/// <summary>Files only the current Windows user can open (macOS writes them 0600). The bytes go to a staged file made
/// with a protected ACL that grants the current user alone, which then replaces the destination, so a crash mid-write
/// keeps the earlier file and no other account, Administrators included, ever sees the contents.</summary>
internal static class OwnerOnlyFile
{
    /// <summary>Writes <paramref name="bytes"/> to <paramref name="path"/> through a staged file in the same folder.
    /// Throws <see cref="IOException"/> or <see cref="UnauthorizedAccessException"/> when it cannot.</summary>
    internal static void WriteAtomically(string path, byte[] bytes)
    {
        var directory = Path.GetDirectoryName(Path.GetFullPath(path))!;
        Directory.CreateDirectory(directory);
        var staged = Path.Combine(directory, $".{Path.GetFileName(path)}.{Guid.NewGuid():N}.tmp");
        var moved = false;
        try
        {
            using (var file = CreateStaged(staged))
            {
                file.Write(bytes);
                file.Flush(flushToDisk: true);
            }
            File.Move(staged, path, overwrite: true);
            moved = true;
        }
        finally
        {
            if (!moved)
                try { File.Delete(staged); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    private static FileStream CreateStaged(string path)
    {
        if (!OperatingSystem.IsWindows())
            return new FileStream(path, new FileStreamOptions
            {
                Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.None,
                UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite,
            });
        using var user = WindowsIdentity.GetCurrent();
        var security = new FileSecurity();
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.AddAccessRule(new FileSystemAccessRule(user.User!, FileSystemRights.FullControl, AccessControlType.Allow));
        return new FileInfo(path).Create(FileMode.CreateNew, FileSystemRights.Write, FileShare.None, 4096, FileOptions.None, security);
    }
}
