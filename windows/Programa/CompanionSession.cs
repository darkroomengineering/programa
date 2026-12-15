using System.Security.Cryptography;

namespace Programa;

/// <summary>Whether the last run ended cleanly, as macOS's MobileAccessSession: a receipt file this
/// process holds open, unshared, for as long as it runs, so a second copy of Programa cannot take it.
/// Opening it reads what the last run left and clears it at once; a clean quit writes back a digest of
/// the exact Mobile Access settings saved. A crash, or a quit that could not vouch for its settings,
/// leaves it cleared, so the next launch asks the owner to review access before the phone reconnects.</summary>
internal sealed class CompanionSession : IDisposable
{
    private const int DigestLength = 32;
    private enum Previous { FirstLaunch, Interrupted, Clean }

    private readonly FileStream _file;
    private readonly Previous _previous;
    private readonly byte[]? _digest;

    internal Guid Id { get; } = Guid.NewGuid();

    private CompanionSession(FileStream file, Previous previous, byte[]? digest)
    {
        _file = file;
        _previous = previous;
        _digest = digest;
    }

    /// <summary>Null when the receipt cannot be taken: another copy of Programa holds it, or the folder
    /// is not writable.</summary>
    internal static CompanionSession? Open(string directory)
    {
        FileStream? file = null;
        try
        {
            System.IO.Directory.CreateDirectory(directory);
            var path = Path.Combine(directory, "session");
            var first = false;
            try
            {
                file = new FileStream(path, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None);
                first = true;
            }
            catch (IOException) when (File.Exists(path))
            {
                file = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
            }
            var previous = Previous.Interrupted;
            byte[]? digest = null;
            if (first && file.Length == 0) previous = Previous.FirstLaunch;
            else if (file.Length == DigestLength + 1)
            {
                var bytes = new byte[DigestLength + 1];
                file.ReadExactly(bytes);
                if (bytes[0] == 1)
                {
                    previous = Previous.Clean;
                    digest = bytes[1..];
                }
            }
            // A crash from here on must not leave yesterday's clean exit valid.
            file.SetLength(0);
            file.Flush(flushToDisk: true);
            var session = new CompanionSession(file, previous, digest);
            file = null;
            return session;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return null;
        }
        finally
        {
            file?.Dispose();
        }
    }

    /// <summary>Whether <paramref name="saved"/> (the settings file's bytes) may be restored without a
    /// review. With no receipt yet, only settings an older Programa wrote (<paramref name="enrolled"/>
    /// false) restore, so the upgrade itself does not pause access.</summary>
    internal bool CanRestore(byte[] saved, bool enrolled) => _previous switch
    {
        Previous.FirstLaunch => !enrolled,
        Previous.Clean => _digest is { } digest && SHA256.HashData(saved).AsSpan().SequenceEqual(digest),
        _ => false,
    };

    /// <summary>A clean quit: vouches for exactly <paramref name="saved"/>. The leading byte is written
    /// only once the digest is on disk.</summary>
    internal void Finish(byte[] saved)
    {
        try
        {
            _file.Position = 1;
            _file.Write(SHA256.HashData(saved));
            _file.Flush(flushToDisk: true);
            _file.Position = 0;
            _file.WriteByte(1);
            _file.Flush(flushToDisk: true);
        }
        catch (IOException)
        {
            try { _file.SetLength(0); } catch (IOException) { }
        }
    }

    public void Dispose() => _file.Dispose();
}
