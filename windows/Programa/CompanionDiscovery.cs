using System.Text.Json;
using System.Text.Json.Serialization;

namespace Darkroom.AppLink.Windows;

internal static class CompanionDiscovery
{
    internal const string LaunchArgument = "--apps-status";
    private const int Contract = 1;
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
    };

    internal sealed record Identity(
        string App,
        string Title,
        string DirectInstallId,
        string DirectExecutable,
        string DirectProduct,
        DirectSigner[] DirectSigners,
        StorePackage[] StorePackages,
        string? DirectCurrentUserDirectory = null);

    internal sealed record StorePackage(string Family, string Executable);

    internal sealed record DirectSigner(string SubjectNameSha256, string IssuerPublicKeySha256);

    internal sealed record Candidate(string Distribution, string Executable, Version Version, bool Verified, string? PackageFullName = null);
    internal sealed record Peer(string App, string Title, bool Present, bool Verified, bool? Running, string State,
        string Access, string? Distribution, string? Version, string[] Capabilities);
    internal sealed record Report(int Contract, Peer[] Apps);
    internal enum OutsideAccess { Unknown, Enabled, Disabled }
    internal delegate OutsideAccess StatusProbe(Identity identity, Candidate candidate);

    internal interface Platform
    {
        IEnumerable<Candidate> Candidates(Identity app);
        bool? Running(Candidate candidate);
    }

    internal static Report Read(Platform platform, string hostApp, StatusProbe? probe = null)
    {
        using var stream = typeof(CompanionDiscovery).Assembly.GetManifestResourceStream("AppLink.WindowsApps.json")
            ?? throw new InvalidOperationException("Windows app identities are missing.");
        var catalog = JsonSerializer.Deserialize<Catalog>(stream, JsonOptions)
            ?? throw new InvalidDataException("Windows app identities are invalid.");
        if (catalog.Contract != Contract) throw new InvalidDataException("Unsupported Windows app identity contract.");
        return new Report(Contract, catalog.Apps.Where(app => app.App != hostApp)
            .Select(app => Discover(app, platform, probe)).ToArray());
    }

    internal static async Task<Report> ReadAsync(Platform platform, string hostApp, StatusProbe? probe = null) =>
        await Task.Run(() => Read(platform, hostApp, probe)).WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false);

    private sealed record Catalog(int Contract, Identity[] Apps);

    internal static Peer Discover(Identity identity, Platform platform, StatusProbe? probe = null)
    {
        // Prefer a verified running instance. Otherwise prefer the verified Store package,
        // which is OS managed, then the latest verified direct version. An unsigned hint
        // explicitly remains unverified, even if an executable with its name is running.
        var candidates = platform.Candidates(identity)
            .DistinctBy(candidate => (candidate.Executable.ToUpperInvariant(), candidate.PackageFullName))
            .Select(candidate => (Candidate: candidate, Running: candidate.Verified ? platform.Running(candidate) : null))
            .OrderByDescending(match => match.Candidate.Verified)
            .ThenByDescending(match => match.Running is true)
            .ThenByDescending(match => match.Candidate.Distribution == "store")
            .ThenByDescending(match => match.Candidate.Version)
            .ThenBy(match => match.Candidate.Executable, StringComparer.OrdinalIgnoreCase);
        var selected = candidates.FirstOrDefault();
        if (selected.Candidate is not { } app)
            return new Peer(identity.App, identity.Title, false, false, false, "not_installed", "unknown", null, null, []);

        var access = app.Verified && selected.Running is true && probe is not null
            ? probe(identity, app)
            : OutsideAccess.Unknown;
        var (state, accessState) = access switch
        {
            OutsideAccess.Enabled => ("ready", "enabled"),
            OutsideAccess.Disabled => ("disabled", "disabled"),
            _ => (!app.Verified ? "identity_unverified" : selected.Running is false ? "not_running" : "unavailable", "unknown"),
        };
        return new Peer(identity.App, identity.Title, true, app.Verified, selected.Running, state, accessState,
            app.Distribution, app.Verified ? app.Version.ToString() : null, []);
    }

    internal static int Run(string[] args, Func<Report> read, TextWriter output, TextWriter error)
    {
        if (args is not [] and not ["--json"])
        {
            error.WriteLine("Usage: programa apps status [--json]");
            return 2;
        }
        var report = read();
        if (args is ["--json"])
            output.WriteLine(JsonSerializer.Serialize(report, JsonOptions));
        else
            foreach (var app in report.Apps)
                output.WriteLine($"{app.Title}: {Describe(app)}. {DescribeAccess(app)}.");
        return 0;
    }

    internal static string Describe(Peer app) => app.State switch
    {
        "not_installed" => "Not found",
        "identity_unverified" when app.App == "notetaker" => "Installation found · Identity unverified",
        "identity_unverified" => "Registered · Identity unverified",
        "not_running" => "Installed · Closed",
        "ready" or "disabled" => "Running",
        _ => app.Running == true ? "Running · Integration status unavailable" : "Installed · Running status unknown",
    };
    internal static string DescribeAccess(Peer peer) => peer.Access switch
    {
        "enabled" => "Browsee outside access enabled",
        "disabled" => "Browsee outside access disabled",
        _ => "Access unknown",
    };

}
