using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security;
using Microsoft.Win32;
using Windows.ApplicationModel;
using Windows.Management.Deployment;

namespace Darkroom.AppLink.Windows;

internal sealed class WindowsCompanionPlatform : CompanionDiscovery.Platform
{
    private const string UninstallKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall";

    public IEnumerable<CompanionDiscovery.Candidate> Candidates(CompanionDiscovery.Identity app)
    {
        var candidates = new List<CompanionDiscovery.Candidate>();
        foreach (var store in app.StorePackages)
        {
            try
            {
                foreach (var package in new PackageManager().FindPackagesForUser(string.Empty, store.Family))
                {
                    if (package.Id.FamilyName != store.Family || !package.Status.VerifyIsOK()
                        || package.IsFramework || package.IsResourcePackage || package.SignatureKind != PackageSignatureKind.Store)
                        continue;
                    var path = ExecutableUnder(package.InstalledLocation.Path, direct: false, store.Executable);
                    if (path is null) continue;
                    var version = package.Id.Version;
                    candidates.Add(new("store", path, new Version(version.Major, version.Minor, version.Build, version.Revision),
                        true, package.Id.FullName));
                }
            }
            catch (Exception error) when (error is COMException or UnauthorizedAccessException) { }
        }

        if (app.DirectCurrentUserDirectory is { } directDirectory)
        {
            // NSIS current-user installs use their configured folder under LocalAppData,
            // independently of the Velopack registry roots below.
            try
            {
                var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                var folder = Path.Combine(local, directDirectory);
                if (ExecutableUnder(folder, direct: true, app.DirectExecutable) is { } path)
                {
                    candidates.Add(app.DirectSigners.Length == 0
                        ? new("direct", path, new Version(), false)
                        : DirectCandidate(app, path));
                }
            }
            catch (Exception error) when (error is IOException or SecurityException or UnauthorizedAccessException or Win32Exception) { }
            return candidates;
        }

        foreach (var hive in new[] { RegistryHive.CurrentUser, RegistryHive.LocalMachine })
        foreach (var view in new[] { RegistryView.Registry64, RegistryView.Registry32 })
        {
            try
            {
                using var root = RegistryKey.OpenBaseKey(hive, view);
                using var install = root.OpenSubKey($@"{UninstallKey}\{app.DirectInstallId}");
                if (install?.GetValue("InstallLocation", null, RegistryValueOptions.DoNotExpandEnvironmentNames) is not string folder)
                    continue;
                var path = ExecutableUnder(folder, direct: true, "current", app.DirectExecutable);
                if (path is null) continue;
                candidates.Add(DirectCandidate(app, path));
            }
            catch (Exception error) when (error is IOException or SecurityException or UnauthorizedAccessException or Win32Exception) { }
        }
        return candidates;
    }

    private static CompanionDiscovery.Candidate DirectCandidate(CompanionDiscovery.Identity identity, string path)
    {
        var info = FileVersionInfo.GetVersionInfo(path);
        var version = new Version(info.FileMajorPart, info.FileMinorPart, info.FileBuildPart, info.FilePrivatePart);
        var verified = string.Equals(identity.DirectProduct, info.ProductName, StringComparison.Ordinal)
            && WindowsCompanionTrust.HasPinnedSignature(path, identity.DirectSigners);
        return new("direct", path, version, verified);
    }

    public bool? Running(CompanionDiscovery.Candidate candidate)
    {
        var unknown = false;
        var processes = Process.GetProcessesByName(Path.GetFileNameWithoutExtension(candidate.Executable));
        try
        {
            foreach (var process in processes)
            {
                try
                {
                    var path = process.MainModule?.FileName;
                    if (!string.Equals(path, candidate.Executable, StringComparison.OrdinalIgnoreCase)) continue;

                    // An OS package process has a full package name. A direct process
                    // must explicitly have no package. An unreadable process proves neither.
                    var matches = MatchesPackage(process.SafeHandle, candidate.PackageFullName);
                    if (matches is true) return true;
                    unknown |= matches is null;
                }
                catch (Exception error) when (error is Win32Exception or InvalidOperationException or NotSupportedException)
                {
                    unknown = true;
                }
            }
            return unknown ? null : false;
        }
        finally
        {
            foreach (var process in processes) process.Dispose();
        }
    }

    internal static bool? MatchesPackage(Microsoft.Win32.SafeHandles.SafeProcessHandle process, string? expected)
    {
        var name = new char[256];
        uint length = (uint)name.Length;
        return GetPackageFullName(process, ref length, name) switch
        {
            0 when length > 0 && length <= name.Length => string.Equals(expected, new string(name, 0, (int)length - 1),
                StringComparison.OrdinalIgnoreCase),
            15700 => expected is null, // APPMODEL_ERROR_NO_PACKAGE
            _ => null,
        };
    }

    // Registry roots are hints only. Read a known file on a local drive; never
    // parse display strings, execute an uninstall command or open a remote path.
    internal static string? ExecutableUnder(string directory, bool direct, params string[] relative)
    {
        try
        {
            if (TryGetFixedDirectory(directory) is not { } full) return null;
            var executable = Path.GetFullPath(Path.Combine([full, .. relative]));
            var prefix = Path.EndsInDirectorySeparator(full) ? full : full + Path.DirectorySeparatorChar;
            if (!executable.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return null;

            // Inspect each component from the volume down before following a direct install hint.
            // The Store supplies its own registered package location.
            if (direct)
            {
                var path = Path.GetPathRoot(executable)!;
                foreach (var part in executable[path.Length..].Split(Path.DirectorySeparatorChar))
                {
                    path = Path.Join(path, part);
                    if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) return null;
                }
            }
            return File.Exists(executable) ? executable : null;
        }
        catch (Exception error) when (error is ArgumentException or NotSupportedException or IOException
            or SecurityException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    private static string? TryGetFixedDirectory(string directory)
    {
        if (directory.Length < 3 || !char.IsAsciiLetter(directory[0]) || directory[1] != ':' || directory[2] is not ('\\' or '/') ||
            !Path.IsPathFullyQualified(directory))
            return null;
        var full = Path.GetFullPath(directory);
        return new DriveInfo(Path.GetPathRoot(full)!).DriveType == DriveType.Fixed ? full : null;
    }

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern int GetPackageFullName(Microsoft.Win32.SafeHandles.SafeProcessHandle process, ref uint length, [Out] char[] packageFullName);
}
