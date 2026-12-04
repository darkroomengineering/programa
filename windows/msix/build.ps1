# Shipit's Store build command, using the same locked Rust inputs and WinUI checks as the direct build.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:SHIP_STORE_ARCH -ne 'x64') { throw 'The Programa Store pilot targets x64.' }
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$output = Join-Path $env:SHIP_STORE_OUTPUT "Programa-$env:SHIP_STORE_VERSION-x64.msix"
$work = Join-Path ([System.IO.Path]::GetTempPath()) "programa-msix-$([Guid]::NewGuid())"
$payload = Join-Path $work 'payload'

Push-Location $root
try {
    $commit = (git rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Cannot identify the Programa checkout.' }
    $project = Get-Content -Raw -LiteralPath 'GhosttyTabs.xcodeproj/project.pbxproj'
    $marketing = [regex]::Match($project, '\bMARKETING_VERSION = ([0-9]+\.[0-9]+\.[0-9]+);')
    if (!$marketing.Success) { throw 'Cannot read the committed Programa marketing version.' }
    $version = [version] $env:SHIP_STORE_VERSION
    $build = ([long]$version.Major * 4294967296) + ([long]$version.Minor * 65536) + $version.Build
    New-Item -ItemType Directory -Path $work | Out-Null
    .\scripts\build-windows.ps1 -Version $marketing.Groups[1].Value -Build $build -Commit $commit `
        -OutputDirectory (Join-Path $work 'exe') -PublishDirectory $payload -StorePackage

    foreach ($file in @(
        'programa.exe', 'programa_core.dll', 'programa_companion.dll', 'programa_terminal.dll',
        'programa-host.exe', 'conpty.dll', 'OpenConsole.exe', 'resources.pri', 'coreclr.dll',
        'bin\programa.exe', 'bin\programa-mcp.exe'
    )) {
        if (!(Test-Path -LiteralPath (Join-Path $payload $file) -PathType Leaf)) { throw "Missing package payload: $file" }
    }
    if (Test-Path -LiteralPath (Join-Path $payload 'Velopack.dll')) { throw 'Store packages must exclude Velopack.' }
    & $env:SHIP_STORE_PACKER -Mode pack -Payload $payload -Manifest (Join-Path $PSScriptRoot 'AppxManifest.xml') `
        -Assets (Join-Path $PSScriptRoot 'Assets') -Package $output
} finally {
    Pop-Location
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
