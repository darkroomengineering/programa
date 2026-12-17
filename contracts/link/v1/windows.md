# Windows companion discovery

In a Programa terminal, run `programa apps status --json`, or open **Settings → Integrations → Apps**.
Programa lists Browsee, Mesinyer and NoteTaker. Choose **Refresh** to check after an update,
move or restart. **Website** opens the product page for a missing app. Each app excludes itself
before checking its peers. The CLI can run while Programa’s main window is closed.

- Direct installers use their exact Velopack IDs and main executable paths from [windows-apps.json](windows-apps.json). Velopack records the install root under the ID's Windows uninstall key, including custom install directories. Programa reads the root and checks the expected executable under `current`. The registry entry alone provides an unverified installation hint. A verified direct install requires matching signed PE product metadata, Windows Authenticode validation and an enrolled SHA-256 pair containing the validating publisher’s DER subject name and its issuing CA’s DER SubjectPublicKeyInfo. [Velopack 1.2.161 registration source](https://raw.githubusercontent.com/velopack/velopack/1.2.161/src/bins/src/windows/registry.rs)
- Store installs require an exact enrolled package family and relative executable path, an active registration for the current Windows user, and Windows' Store signature classification. A running process must match the selected executable and, for a Store package, its full package name. [PackageManager](https://learn.microsoft.com/en-us/uwp/api/windows.management.deployment.packagemanager) · [Package identity APIs](https://learn.microsoft.com/en-us/windows/win32/appxpkg/functions)
- A verified running install takes priority over closed installs. With no verified running install, a verified Store registration wins, then the latest verified direct install. An unsigned or unverifiable registration can surface as `identity_unverified`. Programa can also read the running Browsee instance’s outside-access setting. Installation and policy are reported independently.

## Manage access

Programa can offer **Manage Access…** for one verified direct Mesinyer installation with a known running or closed state. Its signed executable must have the exact version-resource Comments value `DarkroomAppLinkSettings=1`. The single argument `--settings=ai-tools` asks that copy to reveal workspace permissions. Mesinyer must refuse a redirect to a different installation. Opening Settings leaves access choices unchanged.

Settings retains the selected path, file identity and digest in memory. When clicked, Programa locks the path against replacement, checks the same file and marker, and repeats discovery and publisher validation before starting the executable without a shell. If the installation moved or changed, select **Refresh**. Website links for missing apps work independently.

No publisher is enrolled. Before enrollment, verify the signed launcher, the integrity of the code it loads and same-installation activation on Windows. Browsee’s `DarkroomAppLinkVersion=1` only describes its status probe. Store activation, NoteTaker, Browsee and ordinary **Open** lack a verified Windows destination contract.

## NoteTaker installation

Programa looks for the per-user NSIS installation at `%LOCALAPPDATA%\NoteTaker\NoteTaker.exe`.
The expected layout is an installation hint. With no enrolled Authenticode identity, Programa
reports it as unverified and leaves running status and access unknown. The Windows helper at
`mcp\notetaker-mcp.exe` is not executed by discovery. A future metadata probe requires the signed
launcher and helper to match enrolled identities and the helper's signed App Link protocol marker
before it can check the response against the installed release version. App Link does not grant
recording, transcript, or tool access.

## Browsee outside access

The signed Browsee executable must carry the exact version-resource description `DarkroomAppLinkVersion=1`. Programa connects to the current user’s existing `browsee-mcp-<SID>` on the local machine. Before sending bytes, it uses that same pipe handle to identify the server process, verifies the account SID and exact selected executable and package identity, and rechecks the current install and its marker. Installing the app or enabling discovery does not change its access settings.

The request is the exact UTF-8 line `{"browsee_app_link_status":1}` followed by LF. A response is exactly `ready` or `disabled` followed by LF and EOF. Programa caps the response and applies a 650 ms deadline. A missing marker, refused identity, slow response or old server leaves access `unknown`. The CLI and Settings report the outside-access switch itself. It grants no permission, starts no helper, enumerates no browser state and does not test a tab or site.

## Current release gaps

| App | Direct install | Windows integration |
| --- | --- | --- |
| Browsee | Velopack `browsee-app`, `current/browsee.exe` | Ships `browsee-mcp.exe` over the existing per-user named pipe. Programa probes Browsee’s existing Windows pipe only after verifying the process. Browsee’s own browser approvals and per-operation policy still govern all agent operations. |
| Mesinyer | Velopack `Mesinyer`, `current/Mesinyer.Windows.exe` | No Windows companion readiness endpoint or MCP helper is packaged. |
| NoteTaker | NSIS per user, `%LOCALAPPDATA%\NoteTaker\NoteTaker.exe` | Presence hint pending Authenticode enrollment. |
| Programa | Velopack `Programa` and the standalone executable | Ships its own MCP and control pipe. Windows discovery currently checks local installation and process identity only. |

The release sources contain no enrolled production Store package families or direct signing identities for these peers. Populate these from verified release artifacts when those lanes are available. Existing registrations can appear as unverified while enrollment is pending. Signed direct installs, signed Store installs, mixed installations, restart recovery and Settings accessibility still require execution on Windows.

## Sync the native consumers

Programa owns the canonical C# resolver and identity catalog. Browsee and Mesinyer compile copies and embed the same catalog, so each can discover peers independently. From the Programa checkout run:

```sh
python3 scripts/sync-windows-app-link.py /path/to/browsee/windows/browsee.Windows /path/to/mesinyer/windows/Mesinyer.Windows
```

Repeat with `--check` to verify byte-for-byte parity. Update all three apps when enrolling an identity or changing resolver behavior. Local discovery owns neither access grants nor third-party registrations.
