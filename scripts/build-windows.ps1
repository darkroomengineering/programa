[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][string]$Build,
    [Parameter(Mandatory = $true)][string]$Commit,
    [Parameter(Mandatory = $true)][string]$OutputDirectory,
    # Path to a script or executable that Authenticode-signs one file passed as its only
    # argument (for example a wrapper around `dotnet sign code artifact-signing`). Optional:
    # falls back to $env:PROGRAMA_WINDOWS_SIGN_SCRIPT, and the build ships unsigned when
    # neither is set. See docs/windows-signing.md.
    [string]$SignScript = $env:PROGRAMA_WINDOWS_SIGN_SCRIPT,
    # Optional fresh or empty folder that receives the whole published app, for packers such
    # as Velopack (ship.json windows.publish) that need the folder rather than the exe copies.
    [string]$PublishDirectory = '',
    # Best-effort evidence for the release's isolated Shipit shadow job.
    [string]$PreviewPublishDirectory = '',
    # Prepare the self-contained, multi-file MSIX payload and skip the standalone executable copies.
    [switch]$StorePackage,
    # Optional fresh or empty folder that receives programa-walkthroughs.exe: the same app built with
    # ProgramaWalkthroughs=true for CI's keyboard walkthroughs (windows/walkthroughs.ps1). Never shipped.
    [string]$WalkthroughDirectory = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
    throw 'build-windows.ps1 must run on Windows with the MSVC toolchain and .NET 10 SDK.'
}
if ($Version -cnotmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$') {
    throw "Version must be a canonical semantic version, got '$Version'."
}
if ($StorePackage -and [string]::IsNullOrWhiteSpace($PublishDirectory)) { throw 'A Store build needs PublishDirectory.' }
if ($StorePackage -and -not [string]::IsNullOrWhiteSpace($WalkthroughDirectory)) { throw 'A Store build cannot also build the walkthrough executable.' }
if ($Build -cnotmatch '^[1-9][0-9]*$') { throw "Build must be a positive canonical decimal integer, got '$Build'." }
if ($Commit -cnotmatch '^[0-9a-f]{40}$') { throw "Commit must be a 40-character lowercase hexadecimal SHA, got '$Commit'." }

$RepositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$ResolvedOutput = [System.IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $ResolvedOutput) {
    if ((Get-ChildItem -LiteralPath $ResolvedOutput -Force | Measure-Object).Count -ne 0) { throw "OutputDirectory must be fresh and empty: $ResolvedOutput" }
} else { New-Item -ItemType Directory -Path $ResolvedOutput | Out-Null }
$ResolvedPublish = ''
if (-not [string]::IsNullOrWhiteSpace($PublishDirectory)) {
    $ResolvedPublish = [System.IO.Path]::GetFullPath($PublishDirectory)
    if ($ResolvedPublish -eq $ResolvedOutput) { throw 'PublishDirectory must differ from OutputDirectory.' }
    if (Test-Path -LiteralPath $ResolvedPublish) {
        if ((Get-ChildItem -LiteralPath $ResolvedPublish -Force | Measure-Object).Count -ne 0) { throw "PublishDirectory must be fresh and empty: $ResolvedPublish" }
    } else { New-Item -ItemType Directory -Path $ResolvedPublish | Out-Null }
}

$ResolvedWalkthrough = ''
if (-not [string]::IsNullOrWhiteSpace($WalkthroughDirectory)) {
    $ResolvedWalkthrough = [System.IO.Path]::GetFullPath($WalkthroughDirectory)
    if ($ResolvedWalkthrough -in @($ResolvedOutput, $ResolvedPublish)) { throw 'WalkthroughDirectory must differ from OutputDirectory and PublishDirectory.' }
    if (Test-Path -LiteralPath $ResolvedWalkthrough) {
        if ((Get-ChildItem -LiteralPath $ResolvedWalkthrough -Force | Measure-Object).Count -ne 0) { throw "WalkthroughDirectory must be fresh and empty: $ResolvedWalkthrough" }
    } else { New-Item -ItemType Directory -Path $ResolvedWalkthrough | Out-Null }
}

$BuildRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("programa-windows-build-" + [Guid]::NewGuid().ToString('N'))
$NativeRoot = Join-Path $BuildRoot 'native'
$CoreTarget = Join-Path $BuildRoot 'core-target'
$TerminalTarget = Join-Path $BuildRoot 'terminal-target'
$PublishRoot = Join-Path $BuildRoot 'publish'
New-Item -ItemType Directory -Path $NativeRoot | Out-Null
$PreviousRustFlags = $env:RUSTFLAGS
$env:RUSTFLAGS = if ([string]::IsNullOrWhiteSpace($PreviousRustFlags)) { '-C target-feature=+crt-static' } else { "$PreviousRustFlags -C target-feature=+crt-static" }

# Names only the walkthrough build compiles (windows/Programa/Walkthroughs and its PROGRAMA_WALKTHROUGHS hooks): type,
# method and property names from the metadata string heap (UTF-8) and the flag from the user-string heap (UTF-16).
# Single-file bundles store programa.dll uncompressed, so the bytes are searchable in the published exe.
$WalkthroughMarkers = @(
    [pscustomobject]@{ Name = 'WalkthroughRun'; Bytes = [System.Text.Encoding]::UTF8.GetBytes('WalkthroughRun') },
    [pscustomobject]@{ Name = 'RunWalkthroughAsync'; Bytes = [System.Text.Encoding]::UTF8.GetBytes('RunWalkthroughAsync') },
    [pscustomobject]@{ Name = 'WalkthroughRestarted'; Bytes = [System.Text.Encoding]::UTF8.GetBytes('WalkthroughRestarted') },
    [pscustomobject]@{ Name = '--walkthrough'; Bytes = [System.Text.Encoding]::Unicode.GetBytes('--walkthrough') }
)

# Each "<file>: <marker>" found in the files under Root, read as raw bytes.
function Find-WalkthroughMarkers([string]$Root) {
    $Latin1 = [System.Text.Encoding]::Latin1
    foreach ($File in Get-ChildItem -LiteralPath $Root -Recurse -File) {
        $Content = $Latin1.GetString([System.IO.File]::ReadAllBytes($File.FullName))
        foreach ($Marker in $WalkthroughMarkers) {
            if ($Content.IndexOf($Latin1.GetString($Marker.Bytes), [System.StringComparison]::Ordinal) -ge 0) {
                "$($File.FullName.Substring($Root.Length + 1)): $($Marker.Name)"
            }
        }
    }
}

function Invoke-Checked([string]$Description, [scriptblock]$Command) {
    & $Command
    if ($LASTEXITCODE -ne 0) { throw "$Description failed with exit code $LASTEXITCODE." }
}

# Signs $ExecutablePath in place when $SignScript is set, and otherwise prints an unsigned-build
# notice and returns $false. Must run on the single published exe before any byte-identical copy
# of it is made: Authenticode signing embeds a certificate and timestamp fetched fresh per
# signing call, so signing two already-duplicated files separately would make them diverge.
function Invoke-ProgramaWindowsSigning([string]$ExecutablePath, [string]$SignScript) {
    if ([string]::IsNullOrWhiteSpace($SignScript)) {
        # Write-Host, not Write-Output: anything written to the success stream inside a
        # PowerShell function is appended to its return value, which would make the caller's
        # `$SigningPerformed = Invoke-ProgramaWindowsSigning ...` capture an array containing
        # this message alongside $false — and a non-empty array is truthy in an `if`.
        Write-Host "Unsigned build: no signing script configured (pass -SignScript or set PROGRAMA_WINDOWS_SIGN_SCRIPT). Shipping $([System.IO.Path]::GetFileName($ExecutablePath)) unsigned."
        return $false
    }

    Invoke-Checked 'Windows executable signing' { & $SignScript $ExecutablePath }

    $Signature = Get-AuthenticodeSignature -LiteralPath $ExecutablePath
    if ($Signature.Status -ne 'Valid') {
        throw "Signing was requested via -SignScript but Get-AuthenticodeSignature reports '$($Signature.Status)' for $ExecutablePath, not Valid: $($Signature.StatusMessage)"
    }
    Write-Host "Signed $([System.IO.Path]::GetFileName($ExecutablePath)): Authenticode signature Valid (signer: $($Signature.SignerCertificate.Subject))."
    return $true
}

try {
    $CoreManifest = Join-Path $RepositoryRoot 'core\Cargo.toml'
    Invoke-Checked 'core formatting' { cargo fmt --manifest-path $CoreManifest --all -- --check }
    Invoke-Checked 'core tests' { cargo test --manifest-path $CoreManifest --workspace --locked --target x86_64-pc-windows-msvc --target-dir $CoreTarget }
    Invoke-Checked 'core release build' { cargo build --manifest-path $CoreManifest --package programa-ffi --release --locked --target x86_64-pc-windows-msvc --target-dir $CoreTarget }
    Invoke-Checked 'companion release build' { cargo build --manifest-path $CoreManifest --package programa-companion --release --locked --target x86_64-pc-windows-msvc --target-dir $CoreTarget }
    Invoke-Checked 'CLI release build' { cargo build --manifest-path $CoreManifest --package programa-cli --release --locked --target x86_64-pc-windows-msvc --target-dir $CoreTarget }

    $TerminalManifest = Join-Path $RepositoryRoot 'core\crates\programa-terminal\Cargo.toml'
    Invoke-Checked 'terminal formatting' { cargo fmt --manifest-path $TerminalManifest -- --check }
    Invoke-Checked 'terminal tests' { cargo test --manifest-path $TerminalManifest --locked --target x86_64-pc-windows-msvc --target-dir $TerminalTarget }
    $TerminalVendorManifest = Join-Path $RepositoryRoot 'core\vendor\alacritty_terminal\Cargo.toml'
    Invoke-Checked 'terminal read regression' { cargo test --manifest-path $TerminalVendorManifest --locked --lib event_loop::tests --target x86_64-pc-windows-msvc --target-dir $TerminalTarget }
    Invoke-Checked 'terminal release build' { cargo build --manifest-path $TerminalManifest --release --locked --target x86_64-pc-windows-msvc --target-dir $TerminalTarget }

    Copy-Item -LiteralPath (Join-Path $CoreTarget 'x86_64-pc-windows-msvc\release\programa_core.dll') -Destination $NativeRoot
    Copy-Item -LiteralPath (Join-Path $TerminalTarget 'x86_64-pc-windows-msvc\release\programa_terminal.dll') -Destination $NativeRoot
    # The iPhone companion transport (core/crates/programa-companion).
    Copy-Item -LiteralPath (Join-Path $CoreTarget 'x86_64-pc-windows-msvc\release\programa_companion.dll') -Destination $NativeRoot
    # The terminal host, which keeps shells running across a quit (src/host.rs).
    Copy-Item -LiteralPath (Join-Path $TerminalTarget 'x86_64-pc-windows-msvc\release\programa-host.exe') -Destination $NativeRoot
    # The `programa` CLI; the app ships it as bin\programa.exe and puts it on PATH in its terminals.
    Copy-Item -LiteralPath (Join-Path $CoreTarget 'x86_64-pc-windows-msvc\release\programa.exe') -Destination (Join-Path $NativeRoot 'programa-cli.exe')
    # The MCP server agents in Programa terminals get (docs/mcp-server.md), built with the CLI.
    Copy-Item -LiteralPath (Join-Path $CoreTarget 'x86_64-pc-windows-msvc\release\programa-mcp.exe') -Destination (Join-Path $NativeRoot 'programa-mcp.exe')

    # Stage upstream Ghostty themes (matching ghostty/build.zig.zon) + Programa custom overlays.
    $ThemesRoot = Join-Path $BuildRoot 'themes'
    New-Item -ItemType Directory -Path $ThemesRoot | Out-Null
    $ThemesArchive = Join-Path $BuildRoot 'ghostty-themes.tgz'
    $ThemesUrl = 'https://deps.files.ghostty.org/ghostty-themes-release-20261116-150709-494b809.tgz'
    Invoke-WebRequest -Uri $ThemesUrl -OutFile $ThemesArchive -UseBasicParsing
    Invoke-Checked 'extract Ghostty themes' { tar -xzf $ThemesArchive --strip-components=1 -C $ThemesRoot }
    Copy-Item -Path (Join-Path $RepositoryRoot 'Resources\ghostty\themes\*') -Destination $ThemesRoot -Force

    $TestProject = Join-Path $RepositoryRoot 'windows\Programa.Tests\Programa.Tests.csproj'
    Invoke-Checked 'managed tests' { dotnet test $TestProject --configuration Release --runtime win-x64 --property:PublishSingleFile=false --property:ProgramaNativeDirectory=$NativeRoot --property:ProgramaThemesDirectory=$ThemesRoot }

    $AppProject = Join-Path $RepositoryRoot 'windows\Programa\Programa.csproj'
    Invoke-Checked 'WinUI publish' {
        dotnet publish $AppProject --configuration Release --runtime win-x64 --self-contained true --output $PublishRoot `
            --property:ProgramaNativeDirectory=$NativeRoot --property:ProgramaThemesDirectory=$ThemesRoot --property:ProgramaVersion=$Version `
            --property:ProgramaBuild=$Build --property:ProgramaCommit=$Commit --property:ProgramaMsix=$($StorePackage.IsPresent)
    }

    $BuiltExecutable = Join-Path $PublishRoot 'programa.exe'
    if (-not (Test-Path -LiteralPath $BuiltExecutable -PathType Leaf)) { throw "dotnet publish did not produce $BuiltExecutable" }

    # Single-file publish emits directly into $PublishRoot -- there is no separate
    # pre-bundle output to diff against. Listing it here still catches a missing
    # resources.pri, a native DLL that didn't get copied in, or an unexpectedly large
    # loose file riding along next to the bundled exe.
    Write-Output "Publish directory ($PublishRoot):"
    Get-ChildItem -LiteralPath $PublishRoot -Recurse -File | ForEach-Object {
        Write-Output "  $($_.FullName.Substring($PublishRoot.Length + 1)) ($($_.Length) bytes)"
    }

    $Found = @(Find-WalkthroughMarkers $PublishRoot)
    if ($Found.Count -ne 0) { throw "The release build contains walkthrough code: $($Found -join '; ')" }
    Write-Output "Release artifact check: no walkthrough code in $PublishRoot ($($WalkthroughMarkers.Name -join ', '))."

    $ActualVersion = (& $BuiltExecutable --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'The published executable could not report its version.' }
    $ExpectedVersion = "programa $Version (build $Build, commit $Commit)"
    if ($ActualVersion -cne $ExpectedVersion) { throw "Version mismatch. Expected '$ExpectedVersion', got '$ActualVersion'." }
    $NativeProbe = (& $BuiltExecutable --verify-native-libraries | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $NativeProbe -cne 'ok') { throw "The published executable could not load its native libraries or ConPTY. Output: '$NativeProbe'." }

    if ($StorePackage) {
        Copy-Item -Path (Join-Path $PublishRoot '*') -Destination $ResolvedPublish -Recurse
        Write-Output "Published Store payload: $ResolvedPublish"
        return
    }

    # .NET single-file apps extract their bundled payload to a per-app, per-build-hash
    # temp directory on first launch (DOTNET_BUNDLE_EXTRACT_BASE_DIR, default %TEMP%\.net).
    # The --version and --verify-native-libraries calls above already triggered that
    # extraction once; list it so a missing WinUI/XAML resource shows up here instead of
    # only as a silent launch failure later.
    $ExtractionRoot = Join-Path $env:TEMP '.net\programa'
    if (Test-Path -LiteralPath $ExtractionRoot) {
        Write-Output "Single-file extraction directory ($ExtractionRoot):"
        Get-ChildItem -LiteralPath $ExtractionRoot -Recurse | ForEach-Object { Write-Output "  $($_.FullName)" }
    } else {
        Write-Output "No single-file extraction directory found at $ExtractionRoot."
    }

    $Stream = [System.IO.File]::OpenRead($BuiltExecutable)
    $Reader = [System.IO.BinaryReader]::new($Stream)
    try {
        if ($Reader.ReadUInt16() -ne 0x5A4D) { throw 'The built artifact has no DOS MZ header.' }
        $Stream.Seek(0x3C, [System.IO.SeekOrigin]::Begin) | Out-Null
        $PeOffset = $Reader.ReadInt32()
        if ($PeOffset -lt 0x40 -or $PeOffset -gt ($Stream.Length - 6)) { throw 'The built artifact has an invalid PE header offset.' }
        $Stream.Seek($PeOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
        if ($Reader.ReadUInt32() -ne 0x00004550) { throw 'The built artifact has no PE signature.' }
        if ($Reader.ReadUInt16() -ne 0x8664) { throw 'The built artifact is not an x86-64 Windows executable.' }
    } finally { $Reader.Dispose(); $Stream.Dispose() }

    # Must run before the two byte-identical copies below are written; see
    # Invoke-ProgramaWindowsSigning for why.
    $SigningPerformed = Invoke-ProgramaWindowsSigning -ExecutablePath $BuiltExecutable -SignScript $SignScript

    $RollingExecutable = Join-Path $ResolvedOutput 'programa-windows.exe'
    $ArchivedExecutable = Join-Path $ResolvedOutput "programa-windows-$Build.exe"
    Copy-Item -LiteralPath $BuiltExecutable -Destination $RollingExecutable
    Copy-Item -LiteralPath $BuiltExecutable -Destination $ArchivedExecutable
    $RollingHash = (Get-FileHash -LiteralPath $RollingExecutable -Algorithm SHA256).Hash
    $ArchivedHash = (Get-FileHash -LiteralPath $ArchivedExecutable -Algorithm SHA256).Hash
    if ($RollingHash -cne $ArchivedHash) { throw 'The rolling and build-numbered executables are not byte-identical.' }
    if ((Get-ChildItem -LiteralPath $ResolvedOutput -File | Measure-Object).Count -ne 2) { throw 'The output directory must contain exactly two files.' }

    if ($SigningPerformed) {
        foreach ($SignedExecutable in @($RollingExecutable, $ArchivedExecutable)) {
            $CopySignature = Get-AuthenticodeSignature -LiteralPath $SignedExecutable
            if ($CopySignature.Status -ne 'Valid') { throw "Post-copy signature check failed for ${SignedExecutable}: $($CopySignature.Status)." }
        }
        Write-Output 'Authenticode signature verified on both release artifacts.'
    } else {
        Write-Output 'Unsigned build: skipping Authenticode verification.'
    }

    Write-Output "Windows executable: $RollingExecutable"
    Write-Output "Archived executable: $ArchivedExecutable"
    Write-Output "SHA-256: $RollingHash"

    if ($ResolvedWalkthrough) {
        $WalkthroughPublishRoot = Join-Path $BuildRoot 'walkthrough-publish'
        Invoke-Checked 'WinUI walkthrough publish' {
            dotnet publish $AppProject --configuration Release --runtime win-x64 --self-contained true --output $WalkthroughPublishRoot `
                --property:ProgramaNativeDirectory=$NativeRoot --property:ProgramaThemesDirectory=$ThemesRoot --property:ProgramaVersion=$Version `
                --property:ProgramaBuild=$Build --property:ProgramaCommit=$Commit --property:ProgramaWalkthroughs=true
        }
        $WalkthroughExecutable = Join-Path $WalkthroughPublishRoot 'programa.exe'
        if (-not (Test-Path -LiteralPath $WalkthroughExecutable -PathType Leaf)) { throw "dotnet publish did not produce $WalkthroughExecutable" }
        # The control for the release check above: the same scan must find every marker in the walkthrough build.
        $Found = @(Find-WalkthroughMarkers $WalkthroughPublishRoot | Where-Object { $_ -like 'programa.exe: *' })
        if ($Found.Count -ne $WalkthroughMarkers.Count) { throw "The walkthrough scan found $($Found.Count) of $($WalkthroughMarkers.Count) markers in the walkthrough build: $($Found -join '; ')" }
        Write-Output "Walkthrough artifact check: $($Found -join '; ')."
        Copy-Item -LiteralPath $WalkthroughExecutable -Destination (Join-Path $ResolvedWalkthrough 'programa-walkthroughs.exe')
        Write-Output "Walkthrough executable (CI only): $(Join-Path $ResolvedWalkthrough 'programa-walkthroughs.exe')"
    }

    if ($PreviewPublishDirectory) {
        $StagedPreview = ''
        try {
            $Preview = [System.IO.Path]::GetFullPath($PreviewPublishDirectory)
            if (Test-Path -LiteralPath $Preview) { throw "Preview directory already exists: $Preview" }
            $StagedPreview = "$Preview.partial-$([Guid]::NewGuid().ToString('N'))"
            Copy-Item -LiteralPath $PublishRoot -Destination $StagedPreview -Recurse
            Move-Item -LiteralPath $StagedPreview -Destination $Preview
        } catch {
            Write-Warning "Could not retain optional Windows preview input: $_"
        } finally {
            if ($StagedPreview -and (Test-Path -LiteralPath $StagedPreview)) {
                Remove-Item -LiteralPath $StagedPreview -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($ResolvedPublish) {
        Copy-Item -Path (Join-Path $PublishRoot '*') -Destination $ResolvedPublish -Recurse
        Write-Output "Published app folder: $ResolvedPublish"
    }
} finally {
    $env:RUSTFLAGS = $PreviousRustFlags
    if (Test-Path -LiteralPath $BuildRoot) { Remove-Item -LiteralPath $BuildRoot -Recurse -Force }
}
