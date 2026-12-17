namespace Programa;

internal enum UltronProofVerdict { Pass, Fail, CannotTell }

internal enum UltronProofKind { Build, Test, Browsee, Ax, Ci, Command }

/// <summary>The wire names of proof verdicts and kinds (macOS's raw values): pass, fail, cannot_tell; build, test, browsee, ax, ci, command.</summary>
internal static class UltronProofNames
{
    internal static string Raw(this UltronProofVerdict verdict) => verdict switch
    {
        UltronProofVerdict.Pass => "pass",
        UltronProofVerdict.Fail => "fail",
        _ => "cannot_tell",
    };

    internal static UltronProofVerdict? ParseVerdict(string? raw) => raw switch
    {
        "pass" => UltronProofVerdict.Pass,
        "fail" => UltronProofVerdict.Fail,
        "cannot_tell" => UltronProofVerdict.CannotTell,
        _ => null,
    };

    internal static string Raw(this UltronProofKind kind) => kind switch
    {
        UltronProofKind.Build => "build",
        UltronProofKind.Test => "test",
        UltronProofKind.Browsee => "browsee",
        UltronProofKind.Ax => "ax",
        UltronProofKind.Ci => "ci",
        _ => "command",
    };

    internal static UltronProofKind? ParseKind(string? raw) => raw switch
    {
        "build" => UltronProofKind.Build,
        "test" => UltronProofKind.Test,
        "browsee" => UltronProofKind.Browsee,
        "ax" => UltronProofKind.Ax,
        "ci" => UltronProofKind.Ci,
        "command" => UltronProofKind.Command,
        _ => null,
    };
}

/// <summary>One verification result behind a claim of done, as macOS's UltronProofReceipt (MobileChat/CompanionWire.swift).</summary>
internal sealed record UltronProofReceipt(string Id, UltronProofKind Kind, UltronProofVerdict Verdict, string Summary,
    string? Command, int? ExitCode, string? ArtifactPath, DateTimeOffset RecordedAt)
{
    internal static string NewId() => Guid.NewGuid().ToString("D").ToUpperInvariant();

    /// <summary>Exit code 0 passes, any other code fails, and no exit code cannot tell.</summary>
    internal static UltronProofReceipt FromExitCode(int? exitCode, UltronProofKind kind, string summary, DateTimeOffset recordedAt,
        string? command = null, string? artifactPath = null, string? id = null) =>
        new(id ?? NewId(), kind, exitCode switch { 0 => UltronProofVerdict.Pass, null => UltronProofVerdict.CannotTell, _ => UltronProofVerdict.Fail },
            summary, command, exitCode, artifactPath, recordedAt);

    /// <summary>The deterministic fail-closed rollup: none cannot tell, any fail fails, else any cannot-tell cannot tell, else pass.</summary>
    internal static UltronProofVerdict Rollup(IReadOnlyCollection<UltronProofReceipt> receipts)
    {
        if (receipts.Count == 0) return UltronProofVerdict.CannotTell;
        if (receipts.Any(receipt => receipt.Verdict == UltronProofVerdict.Fail)) return UltronProofVerdict.Fail;
        return receipts.Any(receipt => receipt.Verdict == UltronProofVerdict.CannotTell) ? UltronProofVerdict.CannotTell : UltronProofVerdict.Pass;
    }
}
