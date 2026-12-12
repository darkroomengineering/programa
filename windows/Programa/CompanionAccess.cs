using System.ComponentModel;
using System.Diagnostics;
using System.Security;
using System.Security.Cryptography;
using Darkroom.AppLink.Windows;
using static Darkroom.AppLink.Windows.CompanionDiscovery;

namespace Programa;

/// Keep launch evidence local to the Settings scan, out of the public status report.
internal sealed class CompanionAccess(Platform platform, Func<string, CompanionAccess.Image> acquire,
    Func<ProcessStartInfo, bool> launch) : Platform
{
    internal sealed record ImageId(ulong Volume, Guid File, string Digest, string? Comments);
    internal interface Image : IDisposable { ImageId Id { get; } }
    private sealed record Selection(Identity App, Candidate Install, ImageId Image);
    private Selection? selected;

    internal CompanionAccess() : this(new WindowsCompanionPlatform(), path => new WindowsCompanionImage(path), Start) { }

    public IEnumerable<Candidate> Candidates(Identity app)
    {
        var installs = platform.Candidates(app).ToArray();
        if (app.App == "mesinyer") selected = Capture(app, installs);
        return installs;
    }

    public bool? Running(Candidate candidate) => platform.Running(candidate);

    // Status can rank multiple installs. A launch must have a single eligible destination.
    private static Candidate? OnlyDirect(IEnumerable<Candidate> installs) =>
        installs.Distinct().Take(2).ToArray() is [{ Distribution: "direct", Verified: true, PackageFullName: null } install]
            ? install : null;

    private Selection? Capture(Identity app, Candidate[] installs)
    {
        if (app.DirectSigners.Length == 0 || OnlyDirect(installs) is not { } install) return null;
        try
        {
            using var image = acquire(install.Executable);
            return image.Id.Comments == "DarkroomAppLinkSettings=1" && OnlyDirect(platform.Candidates(app)) == install
                ? new(app, install, image.Id) : null;
        }
        catch (Exception error) when (Unavailable(error)) { return null; }
    }

    internal Func<CancellationToken, bool>? Manage(Peer peer)
    {
        if (selected is not { } target || peer is not { App: "mesinyer", Present: true, Verified: true,
                Distribution: "direct", Running: not null } || peer.Version != target.Install.Version.ToString())
            return null;
        return cancellation => Open(target, cancellation);
    }

    private bool Open(Selection target, CancellationToken cancellation)
    {
        if (cancellation.IsCancellationRequested) return false;
        try
        {
            var path = target.Install.Executable;
            using var image = acquire(path);
            if (image.Id != target.Image || OnlyDirect(platform.Candidates(target.App)) != target.Install
                || platform.Running(target.Install) is null || cancellation.IsCancellationRequested)
                return false;
            return launch(new ProcessStartInfo(path)
            {
                UseShellExecute = false,
                WorkingDirectory = Path.GetDirectoryName(path),
                ArgumentList = { "--settings=ai-tools" },
            });
        }
        catch (Exception error) when (Unavailable(error)) { return false; }
    }

    private static bool Start(ProcessStartInfo request)
    {
        using var process = Process.Start(request);
        return process is not null;
    }

    private static bool Unavailable(Exception error) => error is IOException or UnauthorizedAccessException
        or Win32Exception or SecurityException or CryptographicException or InvalidOperationException
        or NotSupportedException or ArgumentException;
}
