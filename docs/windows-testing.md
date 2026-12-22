# Testing Programa on Windows

Test the actual Windows release executable on Windows. A successful macOS
build or cross-compile does not verify Windows keyboard input, rendering,
accessibility, or window behavior.

## Local testing from an Apple Silicon Mac

Use Windows 11 Arm in Parallels Desktop, with a Parallels version that supports
your host macOS. Parallels provides a Windows installation assistant and
virtualized graphics. Windows licensing is separate.

Windows 11 Arm can run x64 applications through emulation, so you can test the
same x64 executable distributed by Programa. This is useful for local
iteration; also verify releases on an x64 Windows PC before claiming native
x64 hardware coverage.

Sources: [Parallels Windows 11 guide](https://www.parallels.com/products/desktop/microsoft-authorized-solution-windows-11-arm/),
[Microsoft x64 emulation documentation](https://learn.microsoft.com/en-us/windows/arm/apps-on-arm-x86-emulation).

UTM is another VM option, but validate its Windows graphics support before
using it as a UI test environment. Its newer Triton graphics work is evolving;
a VM without a working accelerated graphics stack is a poor reference for
terminal rendering or latency. See the [UTM graphics development notes](https://blog.getutm.app/2026/introducing-triton-directx-11-driver-for-qemu/).

## Test the release artifact

1. For unreleased changes, download the Windows artifact from the relevant
   GitHub Actions run. Use the build from the commit under review.
2. For a published release, download `programa-windows.exe` from the
   [rolling release](https://github.com/darkroomengineering/programa/releases/tag/rolling).
3. Copy it into the Windows VM and run it there. Record the release version,
   build number, commit, Windows version, CPU architecture, graphics driver,
   and display scaling with the test results.
4. Keep a Windows terminal open to capture diagnostic output when a launch or
   shell session fails. Use the same executable for every comparison.

The WinUI build bundles the Windows App SDK, .NET runtime, and Rust libraries.
Test the single downloaded EXE in a fresh folder on a clean Windows VM, with
no developer runtime or adjacent DLLs. Check first-launch extraction, a second
launch, and `--version`/`--verify-native-libraries` before testing the UI.
Also run `programa-windows.exe --smoke`, which drives the real WinUI startup
(window creation, resource loading, one terminal spawn) the same way CI's
`windows-build` job does and exits non-zero on failure -- this is the
closest automated proxy to "does a window actually appear," and it is worth
running on a clean machine even though CI already runs it on windows-latest.
The smoke test opens a fresh workspace and records its outcome in
`%LOCALAPPDATA%\Programa\launch-smoke.log`. For an ordinary launch, read
`%LOCALAPPDATA%\Programa\launch.log`.

With a terminal running, launch the same executable again. The second process
should exit and leave the first process and its terminal running.

The rolling aliases are `programa-macos.dmg` and `programa-windows.exe`.
Retained candidate releases contain the build-specific filenames, allowing
the exact tested bytes to be recovered after rolling advances.

## Required interaction checks

| Area | Check |
| --- | --- |
| Window frame | Alt+Space system menu, minimize/maximize/restore/close, caption double-click, resize borders, Windows 11 snap layouts, taskbar and Alt+Tab |
| Displays | 100%, 125%, 150%, and 200% scaling; move between monitors with different scaling; reconnect a display |
| Tabs | Create, select, close, reorder first/middle/last, cancel a drag, reject another workspace's drop, preserve the terminal session and split layout |
| Splits | Create both orientations, resize, focus each pane, preserve terminal dimensions and input routing |
| Keyboard | Windows shortcuts, terminal Ctrl+C/D/W, navigation keys, function keys, US and AltGr layouts; no interception of Windows-reserved shortcuts |
| Text input | Japanese/Chinese/Korean IME composition, candidate placement, committed text, dead keys, accents, emoji, wide and combining characters |
| Clipboard | Selection, copy, paste, multiline paste, bracketed paste, context menu, clipboard sharing with the Mac |
| Appearance | Windows light/dark mode, contrast themes, readable selection/cursor, font fallback, theme changes while running |
| Accessibility | Keyboard-only navigation, visible focus, Narrator labels and terminal text, selection/cursor announcements, usable control sizes |
| Lifecycle | Shell startup failure, normal shell exit, app close with live sessions, repeated tab open/close, no orphaned child processes |

Use [Accessibility Insights for Windows](https://accessibilityinsights.io/docs/windows/overview/)
and Narrator alongside manual input checks. Microsoft's
[accessibility testing guidance](https://learn.microsoft.com/en-us/windows/apps/design/accessibility/accessibility-testing)
describes the relevant tools and test methods.

## What automation proves

GitHub Actions should build the executable and run Windows unit/integration
tests. Release tests must reject missing platform assets, mismatched versions
or commits, and aliases whose bytes differ from their build-specific payloads.
Interactive checks above need a Windows desktop session; passing a headless
build does not establish UI parity or accessibility compliance.

Record actual results and unresolved failures. Do not mark a check as passed
because the underlying UI framework supports it: Programa must connect and
exercise that behavior itself.

## Current verification status

Windows CI (the `windows-build` job) builds the executable and runs the Rust tests, including a
real ConPTY lifecycle and the focused terminal read regression, the managed tests, WinUI
compilation and single-file publishing, the exact version check, `--smoke`, and extraction and
loading of both native libraries. The stable and build-numbered EXEs in a build are byte-identical.
The EXE is unsigned; no Windows publisher-signing certificate is configured.

The same job then runs the keyboard walkthroughs (`windows/walkthroughs.ps1`, described in
`windows/README.md`) on a CI-only build of the app that the release never includes: the real window on synthetic fixtures, driven with `SendInput` keys, with
accessible names, visible text and focus order checked from the live XAML tree and a PNG per step in
the `windows-walkthroughs` artifact. Two scenes launch the app twice: it quits, saving its session
to a folder beside the report, and the second launch opens that session through the normal restore
code. They check that each Review panel comes back on its own terminal and repository, and that the
Run Inspector selects the attempt chosen before the restart once the same snapshot is pasted again.
The scenes also cover a commit made while a review is open, decisions from an earlier revision, an
invalid snapshot pasted over a valid one, a refused request followed by a draft, and resuming or
dismissing the notice over a stopped agent. Walkthroughs do not start the terminal host, so shells
that keep running across a quit are not covered.

The walkthroughs read accessibility names through the app's own automation
peers, not through Narrator, so GPU rendering, drag behavior, IME, Narrator speech, and clean-machine
deployment still need the interactive checks above. Full macOS feature parity remains incomplete; the
macOS app does not use the shared core.
