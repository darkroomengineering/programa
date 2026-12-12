using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Principal;
using Darkroom.AppLink.Windows;
using Microsoft.Win32.SafeHandles;
using static Darkroom.AppLink.Windows.CompanionDiscovery;

namespace Programa;

internal static class BrowseeWindowsStatus
{
    private static readonly TimeSpan Deadline = TimeSpan.FromMilliseconds(650);
    private const uint QueryLimitedInformation = 0x1000;
    private const uint TokenQuery = 0x0008;

    internal static Task<Report> ReadAsync(CompanionAccess? settings = null)
    {
        var platform = new WindowsCompanionPlatform();
        return CompanionDiscovery.ReadAsync(settings is null ? platform : settings, "programa", (identity, candidate) =>
            ReadBrowsee(platform, identity, candidate).GetAwaiter().GetResult());
    }

    private static async Task<OutsideAccess> ReadBrowsee(WindowsCompanionPlatform platform, Identity identity, Candidate candidate)
    {
        if (identity.App != "browsee" || !candidate.Verified) return OutsideAccess.Unknown;
        try
        {
            using var currentUser = WindowsIdentity.GetCurrent();
            if (currentUser.User is not { } sid ||
                !BrowseeStatusProtocol.SupportsProbe(FileVersionInfo.GetVersionInfo(candidate.Executable).Comments))
                return OutsideAccess.Unknown;

            using var executable = candidate.PackageFullName is null
                ? File.Open(candidate.Executable, FileMode.Open, FileAccess.Read, FileShare.Read)
                : null;
            using var deadline = new CancellationTokenSource(Deadline);
            using var pipe = new NamedPipeClientStream(".", $"browsee-mcp-{sid.Value}", PipeDirection.InOut,
                PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly, TokenImpersonationLevel.Identification);
            await pipe.ConnectAsync(150, deadline.Token).ConfigureAwait(false);
            return await BrowseeStatusProtocol.ReadVerified(pipe,
                () => MatchesSelectedServer(pipe, sid, platform, identity, candidate, executable),
                deadline.Token).ConfigureAwait(false);
        }
        catch (Exception error) when (error is IOException or TimeoutException or OperationCanceledException or
            UnauthorizedAccessException or SecurityException or Win32Exception or InvalidOperationException or ArgumentException)
        {
            return OutsideAccess.Unknown;
        }
    }

    private static bool MatchesSelectedServer(NamedPipeClientStream pipe, SecurityIdentifier sid,
        WindowsCompanionPlatform platform, Identity identity, Candidate candidate, FileStream? executable)
    {
        // This is the same connected handle that will send the request. Keep the process handle
        // open while checking the executable, Windows package identity and account.
        if (!GetNamedPipeServerProcessId(pipe.SafePipeHandle, out var pid) || pid == 0) return false;
        using var process = OpenProcess(QueryLimitedInformation, false, pid);
        if (process.IsInvalid || WindowsCompanionPlatform.MatchesPackage(process, candidate.PackageFullName) is not true)
            return false;
        var path = new char[32768];
        uint length = (uint)path.Length;
        if (!QueryFullProcessImageNameW(process, 0, path, ref length)
            || length >= path.Length
            || !string.Equals(new string(path, 0, (int)length), candidate.Executable, StringComparison.OrdinalIgnoreCase)
            || !OpenProcessToken(process, TokenQuery, out var token))
            return false;
        using (token)
        using (var server = new WindowsIdentity(token.DangerousGetHandle()))
        {
            if (server.User is not { } serverSid || !sid.Equals(serverSid)) return false;
        }

        // Keep the direct file open without write or delete sharing throughout the request.
        // If the executable changed after this process started, its marker cannot apply.
        if (executable is not null &&
            (!GetProcessTimes(process, out var created, out _, out _, out _) ||
             File.GetLastWriteTimeUtc(executable.SafeFileHandle) > DateTime.FromFileTimeUtc(created)))
            return false;

        // Refresh the signature or registered Store identity after establishing the pipe's owner.
        // An install that changed during the query must pass identification and the marker again.
        return platform.Candidates(identity).Any(current => current.Verified &&
                string.Equals(current.Executable, candidate.Executable, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(current.PackageFullName, candidate.PackageFullName, StringComparison.OrdinalIgnoreCase) &&
                current.Version == candidate.Version)
            && BrowseeStatusProtocol.SupportsProbe(FileVersionInfo.GetVersionInfo(candidate.Executable).Comments)
            && GetNamedPipeServerProcessId(pipe.SafePipeHandle, out var confirmedPid) && confirmedPid == pid;
    }

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint serverProcessId);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern SafeProcessHandle OpenProcess(uint desiredAccess, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint pid);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryFullProcessImageNameW(SafeProcessHandle process, uint flags, [Out] char[] path, ref uint pathLength);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetProcessTimes(SafeProcessHandle process, out long creation, out long exit, out long kernel, out long user);

    [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenProcessToken(SafeProcessHandle process, uint access, out SafeAccessTokenHandle token);
}
