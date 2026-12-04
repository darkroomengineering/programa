# Windows companion discovery

In a Programa terminal, run `programa apps status --json`, or open Settings → Integrations. Browsee and Mesinyer also expose the same inventory for their two peers in Settings → Integrations. Each app excludes itself before probing. Each check resolves the current installation again, including after updates, moves or restarts. The CLI can run while Programa’s main window is closed.

- Direct installers use their exact Velopack IDs and main executable paths from [windows-apps.json](windows-apps.json). Velopack records the install root under the ID's Windows uninstall key, including custom install directories. Programa reads the root and checks the expected executable under `current`. The registry entry alone provides an unverified installation hint. A verified direct install requires matching signed PE product metadata, Windows Authenticode validation and an enrolled SHA-256 pair containing the validating publisher’s DER subject name and its issuing CA’s DER SubjectPublicKeyInfo. [Velopack 1.2.161 registration source](https://raw.githubusercontent.com/velopack/velopack/1.2.161/src/bins/src/windows/registry.rs)
- Store installs require an exact enrolled package family and relative executable path, an active registration for the current Windows user, and Windows' Store signature classification. A running process must match the selected executable and, for a Store package, its full package name. [PackageManager](https://learn.microsoft.com/en-us/uwp/api/windows.management.deployment.packagemanager) · [Package identity APIs](https://learn.microsoft.com/en-us/windows/win32/appxpkg/functions)
- A verified running install takes priority over closed installs. With no verified running install, a verified Store registration wins, then the latest verified direct install. An unsigned or unverifiable registration can surface as `identity_unverified`. Discovery only reports presence. It leaves access at `unknown` until an app provides an authenticated status endpoint.

## Current release gaps

| App | Direct install | Windows integration |
| --- | --- | --- |
| Browsee | Velopack `browsee-app`, `current/browsee.exe` | Ships `browsee-mcp.exe` over the existing per-user named pipe. Windows does not implement the macOS discovery probe. Existing outside-access and browser approvals own the decision to admit an agent. |
| Mesinyer | Velopack `Mesinyer`, `current/Mesinyer.Windows.exe` | No Windows companion readiness endpoint or MCP helper is packaged. |
| Programa | Velopack `Programa` and the standalone executable | Ships its own MCP and control pipe. Windows discovery currently checks local installation and process identity only. |

The release sources contain no enrolled production Store package families or direct signing identities for either peer. Populate these from verified release artifacts when those lanes are available. Existing registrations can appear as unverified while enrollment is pending. Signed direct installs, signed Store installs, mixed installations, restart recovery and Settings accessibility still require execution on Windows.

## Sync the native consumers

Programa owns the canonical C# resolver and identity catalog. Browsee and Mesinyer compile copies and embed the same catalog, so each can discover peers independently. From the Programa checkout run:

```sh
python3 scripts/sync-windows-app-link.py /path/to/browsee/windows/browsee.Windows /path/to/mesinyer/windows/Mesinyer.Windows
```

Repeat with `--check` to verify byte-for-byte parity. Update all three apps when enrolling an identity or changing resolver behavior. Local discovery owns neither access grants nor third-party registrations.
