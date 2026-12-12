using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;

namespace Programa;

/// The catalog revalidates Authenticode by path. Hold that path through validation and process creation.
internal sealed class WindowsCompanionImage : CompanionAccess.Image
{
    private readonly List<IDisposable> held = [];
    public CompanionAccess.ImageId Id { get; }

    internal WindowsCompanionImage(string path)
    {
        if (Path.GetPathRoot(path) is not { Length: 3 } root || Path.GetFullPath(path) != path
            || new DriveInfo(root).DriveType != DriveType.Fixed)
            throw new IOException("Expected a local installation.");
        try
        {
            // Walk from the volume down without following links. A file-only lock would
            // leave its parent free to move between the publisher check and launch.
            var folder = root;
            Hold(folder, directory: true);
            var parts = path[root.Length..].Split('\\');
            foreach (var part in parts[..^1])
            {
                folder = Path.Join(folder, part);
                Hold(folder, directory: true);
            }
            var file = Hold(path, directory: false);
            var final = new char[32768];
            var length = GetFinalPathNameByHandleW(file, final, (uint)final.Length, 0);
            if (length == 0 || length >= final.Length
                || !string.Equals(new string(final, 0, (int)length), @"\\?\" + path, StringComparison.OrdinalIgnoreCase)
                || !GetFileInformationByHandleEx(file, FileIdInfo, out var id, (uint)Marshal.SizeOf<FileIdentity>())
                || id.File == Guid.Empty)
                throw new IOException("Could not confirm the installed executable.");

            var stream = new FileStream(file, FileAccess.Read);
            held[^1] = stream; // The stream owns the executable handle.
            Id = new(id.Volume, id.File, Convert.ToHexString(SHA256.HashData(stream)), FileVersionInfo.GetVersionInfo(path).Comments);
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    private SafeFileHandle Hold(string path, bool directory)
    {
        var handle = CreateFileW(path, GenericRead, FileShare.Read, 0, OpenExisting,
            OpenReparsePoint | (directory ? BackupSemantics : 0), 0);
        held.Add(handle);
        if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        var attributes = File.GetAttributes(handle);
        if ((attributes & FileAttributes.ReparsePoint) != 0 || attributes.HasFlag(FileAttributes.Directory) != directory)
            throw new IOException("The installation path changed.");
        return handle;
    }

    public void Dispose()
    {
        for (var index = held.Count - 1; index >= 0; index--) held[index].Dispose();
        held.Clear();
    }

    private const uint GenericRead = 0x80000000, OpenExisting = 3, OpenReparsePoint = 0x00200000, BackupSemantics = 0x02000000;
    private const int FileIdInfo = 18;

    [StructLayout(LayoutKind.Sequential)]
    private struct FileIdentity
    {
        internal ulong Volume;
        internal Guid File;
    }

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, FileShare share, nint security,
        uint disposition, uint flags, nint template);

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern uint GetFinalPathNameByHandleW(SafeFileHandle file, [Out] char[] path, uint capacity, uint flags);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int kind, out FileIdentity identity, uint size);
}
