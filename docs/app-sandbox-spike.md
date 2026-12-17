# Programa Mac App Store sandbox spike

[INC-989](https://linear.app/darkroomengineering/issue/INC-989/programa-can-a-sandboxed-build-work-spike-before-the-mac-app-store) informs [INC-992](https://linear.app/darkroomengineering/issue/INC-992/programa-ship-to-the-mac-app-store-with-shipit).

**The Mac App Store edition will connect to remote sessions.** Franco selected this scope on December 4, 2026. The direct edition continues to provide the full local terminal. Apple App Sandbox limits access to external executables and files. The native fixture confirmed that this matters for Programa’s local shell. [Apple file access](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox) · [Apple helper inheritance](https://developer.apple.com/library/archive/documentation/Miscellaneous/Reference/EntitlementKeyReference/Chapters/EnablingAppSandbox.html)

## Evidence

The source was installed Programa **0.7.692**, build **47340327464001001**, commit **ee797d9b0**, on macOS **27.2.1**, build **26B131**, Apple silicon. The source main executable SHA-256 was `5c22271efb1c5f1261be481d954bf4b69a12e4a0cc66ad8d559622552aa4d540`. This was an installed-build feasibility fixture. Run the same experiment against the exact candidate revision on the studio runner before treating it as release evidence.

Two disposable app bundles from that binary verified with `codesign --verify --deep --strict`. The spike had App Sandbox, selected read/write files, and app-scoped bookmarks. Its two executables carried only sandbox and inherit entitlements. The control used a different bundle identifier and had no sandbox entitlements. The first ad hoc attempt used Hardened Runtime and both copies failed at dyld's team-identity check on Sparkle. The repeat signed both ad hoc without that runtime mode, retaining App Sandbox on the spike. This distinguishes release-signing requirements from sandbox entitlements. A team-signed run keeps Hardened Runtime.

| Fixture | Observation | What it establishes |
| --- | --- | --- |
| Startup control | Exit via `SIGABRT` before its tagged socket existed. The crash backtrace reached AppKit's `RegisterApplication`. | The agent session did not provide a working desktop control. |
| Startup with App Sandbox | Exit via `SIGABRT` before its tagged socket existed. | Shell, selected folder, worktree, and restore behavior were blocked at startup in this environment. |
| Tiny App Sandbox boundary program | The control reached `main`, read a synthetic file and spawned `/bin/sh`. The sandbox-signed copy aborted before `main`. | A second launch with no Programa or AppKit dependency also failed under the agent's managed environment. It does not distinguish which shell or file operation a usable sandbox would deny. |
| Bundled CLI and MCP, started externally | The control CLI printed its version and its MCP binary started with stdin closed. The sandbox-inherit versions aborted. | Direct execution from this environment failed. Shell-to-CLI, socket commands, and actual stdio MCP calls remain unverified. |
| Selected repo in `~/Developer` and worktrees | The app did not reach folder selection. The current Open Folder action passes a path string to workspace creation. There is no bookmark handling at that entry point. | Opening a folder in the app, using the same path in a child shell, and reopening it after restart require separate verification. |
| Detached panes, escrow and restore | Startup did not reach terminal pane creation. Current panes use a `launchctl bootstrap` path with a direct Ghostty fallback. Escrow starts a second copy of Programa and passes its PTY over a Unix socket. | Neither path demonstrated App Store-compatible behavior. |

The native repeat used the same ad hoc bundles on macOS 27.2.1 with working desktop access. Both Programa fixtures stayed running. The control created its tagged socket in `/tmp`. App Sandbox denied that bind with `EPERM`. With a unique short path inside the app’s container, the sandboxed copy bound the socket and answered a read-only `system.ping` from the observer. This proves startup and the diagnostic socket path. In-pane tools, app-to-app authorization, and restore still need separate checks.

The headless boundary fixture also reached `main` once packaged as a signed app bundle. Its system shell started successfully. The app and child shell both failed to read the same synthetic unselected file, and the app could not spawn the synthetic executable in that external directory. The control read the file, its child shell read it, and the executable returned success. Selected-folder grants and team-signed release packaging remain separate tests.

A store comparator exposes the distinction to users. Shell Pilot documents a sandboxed local shell with limits on installed tools, git, and job control, and a separate SSH mode. This documents a shipped product's scope. It does not establish review approval for Programa's process, tools or architecture. [Shell Pilot listing](https://apps.apple.com/us/app/shell-pilot-terminal/id6816260816?mt=12)

## Reproduce without publishing

Use a disposable macOS desktop session or VM account. Use the private Shipit Darky Body route for the team-signed run. The public Programa repo's hosted Actions lane cannot use the restricted studio runner group. The existing no-publish rolling smoke run [47351804421](https://github.com/darkroomengineering/shipit/actions/runs/47351804421) is evidence for the direct-build path. It emitted no app artifact and did not exercise App Sandbox. Supply a fresh, exact-revision built app from the private no-publish route rather than changing the release workflow to distribute the spike.

```bash
scripts/app-sandbox-spike/package.sh /path/to/Programa.app
python3 scripts/app-sandbox-spike/observe-startup.py /tmp/programa-mas-spike.XXXXXXXX
python3 scripts/app-sandbox-spike/observe-startup.py /tmp/programa-mas-spike.XXXXXXXX --container-socket
```

The package script creates both app bundles in the printed scratch directory. The startup observer uses direct Ghostty spawning and disables session restore to isolate initial startup. It disables Sparkle checks and removes handler declarations in the copies. It reads the signed entitlements back and checks the sandbox entitlement values. Set `PROGRAMA_SANDBOX_SPIKE_SIGN_IDENTITY` to the keychain identity on the private runner to use a common signing team and retain Hardened Runtime. This is a diagnostic fixture with separate bundle identifiers. It has no upload or submission path.

Use Activity Monitor's Sandbox column to confirm the app and its shell actually run with App Sandbox. Run these comparisons with the sandbox fixture and control after they both start:

1. At a fresh prompt, run `pwd` and a built-in `printf` and check the pane accepts input. Try `git --version`, `bun --version` and `claude --version` with the same user tools on both variants. Check the actual pane process in Activity Monitor. A process outside App Sandbox does not qualify as a pass.
2. Make a disposable Git repo in `~/Developer` and a sentinel outside it. Test direct path opening, then choose the repo with File → Open Folder. Confirm the chosen repo can be listed and edited through the shell while the unselected sentinel stays inaccessible. Restart and repeat after moving the repo.
3. From the pane run `programa ping` against the tagged fixture. Exercise the bundled `programa-mcp` over stdio with an initialize exchange and a read-only workspace-list call. Repeat from a separate terminal and record the transport/access outcome separately. Exercise worktree creation within the disposable repo, and check what changes when the destination is outside the selected folder.
4. Exercise the normal pane spawn path and the direct Ghostty fallback in separate runs. Confirm whether launchd created a job. Test persistence with the existing scrollback journey, then independently confirm process survival with a shell PID and a marker printed while Programa is quit. Ordinary scrollback restoration does not establish live PTY recovery.

To isolate the launch environment without AppKit, run `bash scripts/app-sandbox-spike/probe-boundary.sh` from a writable, non-container directory. It signs two headless app bundles and observes parent and child reads, system shell startup and the external executable. The probe creates its own synthetic file and tool and removes them at exit.

## Programa Remote for the Mac App Store

Programa Remote (`com.darkroom.programa.store`) opens one SSH terminal on Apple silicon running macOS 15 or later. The user supplies a host, account and trusted OpenSSH SHA256 host-key fingerprint. SwiftNIO SSH verifies the fingerprint, then authenticates with a password or one unencrypted OpenSSH Ed25519 private key. App Sandbox allows outgoing connections and read-only access to the selected key file. Ghostty handles the display and keyboard through manual I/O. The direct Programa download provides local shells, command-line tools, agents, phone pairing and Sparkle updates.

Use `ship.macstore-preview.json` with a Shipit version that signs nested Mac App Store libraries. The `ProgramaStorePreview` scheme in `MacStore/ProgramaStorePreview.xcodeproj` uses the pinned GhosttyKit. The unsigned archive includes the app icon, English and Japanese strings, privacy manifest and third-party notices. Keep the provisioning profile outside the checkout at `~/.appstoreconnect/programa/com.darkroom.programa.store.provisionprofile`.

Before submitting a signed build, run the following checks.

1. Connect to a disposable SSH server with a verified key, run a remote command, and inspect its output. Try the wrong key before entering an authenticated session.
2. Exercise keyboard navigation, text input and terminal resizing. Verify that the server receives the selected grid size and the window renders the result.
3. Drop the transport, cancel a pending connection, and close the window. Confirm the remote session closes and a later connection starts cleanly.
4. On a real Mac, verify the signed package has App Sandbox, outgoing network access and read-only access to a selected key. Confirm the bundle contains no local shell entry point, helper or Sparkle linkage.
5. Validate an independent SSH session for App Review on a disposable host. Install both editions side by side and verify the direct edition still updates through its existing Sparkle feed.

App Review guidance requires sandboxing and consent for processes that continue after quit. Do not assume a successful local build establishes eligibility. [App Review Guideline 2.4.5](https://developer.apple.com/app-store/review/guidelines/#hardware-compatibility)
