#Requires -Version 7.0
# Runs every `programa.exe --walkthrough` scene on this desktop and fails when any check misses.
# A <scene>-restarted scene is that scene's second launch, on the session the first one saved when it quit,
# so it comes right after it.
# Each scene writes report.json and its PNGs to <OutputDirectory>/<scene>; first-run-approvals runs a
# second time at 200% text scale (HKCU Accessibility TextScaleFactor) into <scene>-enlarged.
param(
    [Parameter(Mandatory)] [string] $Executable,
    [Parameter(Mandatory)] [string] $OutputDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scenes = @('review-findings', 'review-findings-restarted', 'run-inspector', 'run-inspector-restarted', 'first-run-approvals', 'mission-progress', 'waiting-for-you')
$enlargedScenes = @('first-run-approvals')
$exe = (Resolve-Path -LiteralPath $Executable).Path
# A fresh folder, so an old report or capture cannot stand in for a missing one.
if (Test-Path -LiteralPath $OutputDirectory) { throw "Output directory $OutputDirectory already exists." }
$out = (New-Item -ItemType Directory -Path $OutputDirectory).FullName

if (-not [Environment]::UserInteractive) {
    $reason = "Desktop walkthroughs blocked: no interactive Windows desktop. 0/$($scenes.Count) scenes ran."
    Set-Content -LiteralPath (Join-Path $out 'desktop-blocked.txt') -Value $reason
    throw $reason
}

Add-Type -Namespace Walkthrough -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public static extern System.IntPtr SendMessageTimeout(System.IntPtr window, uint message, System.UIntPtr wParam, string lParam, uint flags, uint timeout, out System.UIntPtr result);
'@

$accessibilityKey = 'HKCU:\Software\Microsoft\Accessibility'

# Sets the text size in percent, or removes the setting when Percent is null.
function Set-TextScale([Nullable[int]] $Percent) {
    if ($null -eq $Percent) {
        $key = if (Test-Path -LiteralPath $accessibilityKey) { Get-Item -LiteralPath $accessibilityKey -ErrorAction Stop } else { $null }
        if ($key -and $null -ne $key.GetValue('TextScaleFactor')) { Remove-ItemProperty -LiteralPath $accessibilityKey -Name TextScaleFactor -ErrorAction Stop }
    } else {
        if (-not (Test-Path -LiteralPath $accessibilityKey)) { $null = New-Item -Path $accessibilityKey -Force }
        Set-ItemProperty -LiteralPath $accessibilityKey -Name TextScaleFactor -Value $Percent -Type DWord
    }
    $ignored = [UIntPtr]::Zero
    # WM_SETTINGCHANGE to every top-level window, as Settings does after changing text size.
    $null = [Walkthrough.Native]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Accessibility', 2, 5000, [ref] $ignored)
}

function Invoke-Scene([string] $Scene, [string] $Variant) {
    $name = if ($Variant -eq 'enlarged') { "$Scene-enlarged" } else { $Scene }
    $process = Start-Process -FilePath $exe -ArgumentList @('--walkthrough', $Scene, "`"$out`"", $Variant) -PassThru `
        -RedirectStandardOutput (Join-Path $out "$name.out.log") -RedirectStandardError (Join-Path $out "$name.err.log")
    $null = $process.Handle
    if (-not $process.WaitForExit(300000)) {
        try { $process.Kill($true) } catch [System.InvalidOperationException] { if (-not $process.HasExited) { throw } }
        return [pscustomobject]@{ Name = $name; Problem = 'timed out after 300 s'; Report = $null }
    }
    $reportPath = Join-Path $out $name 'report.json'
    $report = if (Test-Path -LiteralPath $reportPath) { Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json } else { $null }
    $problem = if ($process.ExitCode -ne 0) { "exited with code $($process.ExitCode)" } elseif (-not $report) { 'wrote no report' } else { $null }
    return [pscustomobject]@{ Name = $name; Problem = $problem; Report = $report }
}

$results = @()
foreach ($scene in $scenes) {
    Write-Host "Walkthrough $scene"
    $results += Invoke-Scene $scene 'normal'
}
# The person's own text size (or its absence) comes back afterwards, whatever happens.
# A missing key or value reads as null; a key that cannot be read stops the run before anything changes.
$scaleKey = if (Test-Path -LiteralPath $accessibilityKey) { Get-Item -LiteralPath $accessibilityKey -ErrorAction Stop } else { $null }
$originalScale = if ($scaleKey -and $null -ne $scaleKey.GetValue('TextScaleFactor')) { [int] $scaleKey.GetValue('TextScaleFactor') } else { $null }
foreach ($scene in $enlargedScenes) {
    Write-Host "Walkthrough $scene at 200% text"
    try {
        Set-TextScale 200
        $results += Invoke-Scene $scene 'enlarged'
    }
    finally { Set-TextScale $originalScale }
}

$summary = @('### Windows walkthroughs', '', '| Scene | Result | Checks | Missed | Captures | Platform gaps |', '| --- | --- | --- | --- | --- | --- |')
foreach ($result in $results) {
    $report = $result.Report
    $checks = @(if ($report) { $report.steps | ForEach-Object { $_.checks } })
    $missed = @($checks | Where-Object { -not $_.passed })
    $captures = if ($report) { @($report.steps | ForEach-Object { $_.captures }).Count } else { 0 }
    $gaps = if ($report) { @($report.platform_gaps).Count } else { 0 }
    $status = if ($result.Problem) { "FAILED ($($result.Problem))" } else { 'passed' }
    $summary += "| $($result.Name) | $status | $($checks.Count) | $($missed.Count) | $captures | $gaps |"
    Write-Host "$($result.Name): $status, $($checks.Count) checks, $($missed.Count) missed, $captures captures, $gaps platform gaps"
    if ($report) {
        Write-Host "  keyboard: $($report.keyboard); text scale: $($report.text_scale_factor)"
        foreach ($check in $missed) { Write-Host "  MISS: $($check.name)`n    expected: $($check.expected)`n    actual:   $($check.actual)" }
        if ($report.crash) { Write-Host "  CRASH: $($report.crash)" }
    } else {
        # Both launches of a scene keep their files in the first one's folder.
        $log = Join-Path $out ($result.Name -replace '-restarted$', '') 'data' 'launch-smoke.log'
        if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log | Select-Object -Last 30 | ForEach-Object { Write-Host "  log: $_" } }
    }
}
if ($env:GITHUB_STEP_SUMMARY) { $summary | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY }

$failed = @($results | Where-Object { $_.Problem })
if ($failed.Count -gt 0) { throw "Walkthroughs failed: $(($failed | ForEach-Object { "$($_.Name) ($($_.Problem))" }) -join ', ')" }
Write-Host "All $($results.Count) walkthrough runs passed. Output: $out"
