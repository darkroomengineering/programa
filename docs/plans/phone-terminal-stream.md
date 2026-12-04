# Phone terminal stream (INC-2106 spike)

Question: can the iPhone companion show a live, real terminal instead of a text snapshot, without moving PTY ownership out of the Mac app?

Answer: yes, as a read-only view. Go for a phased build on SwiftTerm; revisit libghostty-vt once its iOS output is wired into the Xcode project and has a renderer.

## Functional DAG

```
prereq ── zig 0.17.x on PATH for any libghostty-vt build (PATH zig is 0.16)
prereq ── pin SwiftTerm to a tag whose manifest has no build-tool plugin (1.18.0), or approve its plugin in CI

Termio.zig:851 tee ───────────┐
                              ├── per-surface live ring + byte offsets ──┐
SessionWALStore.swift ────────┘                                          │
                                                                         ├── subscribe, seed, delta frames ──┐
fork: surface snapshot + offset ── seed at an exact byte offset ─────────┘                                   │
                                                                                                             │
CompanionWire.swift ── stream ALPN + frame codec ── per-peer auth and allow-list ───────────────────────────┤
                                                                                                             ├── phone view ──┐
SwiftTerm 1.18.0 ── read-only emulator view ── resize to the Mac grid ───────────────────────────────────────┘                │
                                                                                                                              │
priority + backpressure + resync on gap ──────────────────────────────────────────────────────────────────────────────────────┤
                                                                                                                              ├── Mac + iOS builds, hosted CI, device smoke test
latency and CPU measurement on the typing path (5 alternating A/B runs) ──────────────────────────────────────────────────────┘
```

The proof of concept in this branch covers the first two columns for one surface (DEBUG only). Everything right of it is plan.

## Verdict

**Go**, with a read-only phone view first. The tap already exists and runs before the VT parser on a thread that is not the typing path. The Mac can send raw bytes over the existing iroh connection, and a phone emulator can render them.

Open risks that decide how far to go are in the last section.

## 1. Can the VT core run on iOS?

**libghostty-vt: the pinned fork supports iOS targets, but the Mac toolchain on PATH cannot build it.**

- `ghostty/src/build/Config.zig` allows `os == .ios` only with `-Demit-lib-vt`. The full app build refuses iOS on purpose. `GhosttyLibVt.zig` has `ApplePlatform.ios` and `.ios_simulator` slices and an `xcframework(...)` step. `PACKAGING-LIBGHOSTTY.md:434` lists iOS 13+ as built and tested in upstream CI.
- `ghostty/build.zig.zon` requires Zig 0.17.0. The `zig` on PATH is 0.16.0 and fails at once with `invalid builtin function: '@backingInt'` (`src/build/Config.zig:160`) and the version gate in `src/build/zig.zig`. Zig 0.17.0 and 0.17.1 are installed under `~/.local/share/programa-zig/`. `zig build -Demit-lib-vt -Dtarget=aarch64-ios` with 0.17.1 is the right invocation.
- **Measured: it builds.** Run from the `ghostty/` checkout at the pinned SHA `5ea82415c` (clean afterwards; the build writes only to ignored `zig-pkg/` and `.zig-cache/`), with Zig 0.17.1:
  `zig build -Demit-lib-vt -Dtarget=aarch64-ios -Doptimize=ReleaseFast --prefix <dir>` and the same with `-Dtarget=aarch64-ios-simulator`. Both exited 0. Each produced `lib/libghostty-vt.a` (about 12 MB, arm64) and a `libghostty-vt.1.0.3.dylib`. `vtool` reports platform IOS with minos 13.0 for the device dylib and IOSSIMULATOR with minos 14.0 for the simulator dylib. The first cold build took several minutes on a loaded machine (load average near 300). The xcframework step was not run, and nothing was linked into an app.
- The library is a parser plus terminal state: `terminal.h`, `render.h` (render state, no drawing) and `snapshot.h`. A phone using it must write its own cell renderer (CoreText or Metal) and a Swift binding. That is real work and unmeasured here. The snapshot format is "versioned separately from the library and isn't covered by the ABI promise" (`include/ghostty/vt/snapshot.h`), so Mac and phone releases would have to negotiate versions.

**SwiftTerm is the fallback and the proof-of-concept engine.**

- License MIT. Very active: v1.99.5 was released 2026-12-01 (GitHub API). It ships a UIKit `TerminalView`, so it draws and scrolls and selects on its own.
- Builds for the iOS simulator here. Versions 1.19 and later declare a build-tool plugin (`SwiftTermBuildInfoPlugin`). With the mandated command, `xcodebuild` stops at "Validate plug-in", so the branch pins 1.18.0, whose only plugin is on a benchmark target that is not built. CI could instead pass `-skipPackagePluginValidation`; that is a decision for the owner, not a spike default.
- Fidelity is below Ghostty's (different parser, no shared Ghostty feature set). That matters little for a read-only agent view and matters more if the phone ever becomes interactive.

Recommendation: ship phase 1 on SwiftTerm. Keep libghostty-vt as the phase 4 swap, because a Ghostty engine on the phone would render exactly what the Mac does.

## 2. Where the Mac taps raw PTY output

- **The live tap is the PTY tee, not the WAL files.** `ghostty/src/termio/Termio.zig:851` calls `pty_tee_cb` at the top of `processOutput`, on the read thread, before the renderer mutex and before the VT parser. It fires for every byte. `ghostty_surface_set_pty_tee_cb` is exported at `ghostty/src/apprt/embedded.zig:3052`. Programa registers it for each surface at `Sources/TerminalSurface.swift:1733` and `:2280`.
- **The slot is single.** The session WAL already owns it (`Sources/SessionWALStore.swift`, `sessionWALPTYTeeCallback`). A second consumer must fan out inside that one callback; registering another would remove the WAL.
- **The WAL itself is a poor stream source.**
  - Its ring starts disabled and is only enabled by the scrollback policy.
  - `append` drops a chunk when the lock is contended, and overwrites the oldest bytes on overflow. A terminal fed a stream with silent holes corrupts.
  - Disk writes are batched on a timer.
- **programad sees nothing live.** `docs/plans/detached-sessions.md:24-28`: escrow dups the PTY master fd, and the daemon drains output only after it detects app death. It is the wrong place to tap a running app.
- **Typing latency.** The tee runs on the read thread, ahead of parsing, so any work added there sits on the echo path. The proof of concept adds one `trylock` and a bounded memcpy per chunk, and only when a phone is subscribed (a disabled ring rejects bytes inside `append`). This was not measured. Before release, compare typing round-trip with and without a subscription using the macOS churn check in `docs/nulla.md`, 5 alternating runs per side, median and range.
- **Seeding.** A new subscriber needs the current screen. Today the only seed source is the VT export (`write_screen_file:copy,vt`, used by the WAL's periodic frame capture). It works through the pasteboard and has no byte offset, so a seed and the live ring overlap or leave a gap by a few milliseconds. The exact fix is a fork change: `ghostty_surface_snapshot(surface, &offset)` that encodes the terminal under the renderer mutex and returns the number of tee bytes consumed so far. That is a small Zig change in `src/apprt/embedded.zig` and `Termio.zig`; this spike does not touch the submodule pointer.

## 3. Wire design over iroh

Current transport: one connection, one bi-stream, one JSON request, one response (cap 256 KiB), a 20 s admission deadline, and `setMaxConcurrentBiStreams(1)` (`Sources/MobileChatHost.swift`). A subscription needs a long-lived stream.

**Recommended:** a second ALPN, `programa/terminal-stream/1`, on the same endpoint and the same pinned peer key. It keeps the request/response protocol untouched and gets its own limits. The proof of concept instead reuses the existing ALPN with a DEBUG-only request that exempts itself from the deadline, because that needed no endpoint change.

Frames (length-prefixed, `TerminalStreamFrame` in `MobileChat/CompanionWire.swift`):

| Frame | Direction | Purpose |
| --- | --- | --- |
| `subscribe(surface, cols, rows hint, resume offset?)` | phone to Mac | Open one surface. A resume offset asks for a delta only. |
| `hello(cols, rows, offset)` | Mac to phone | The Mac's grid and the byte offset the seed ends at. |
| `seed(bytes)` | Mac to phone | VT bytes that rebuild the screen, then scrollback. |
| `data(offset, bytes)` | Mac to phone | Live PTY bytes with their running offset. |
| `resize(cols, rows, offset)` | Mac to phone | Applied exactly at that offset, so it orders against the bytes. |
| `resync` | either | Phone saw a gap or the Mac dropped data: discard and take a fresh seed. |
| `end(reason)` | Mac to phone | Surface closed, auth prompt appeared, pairing revoked. |

- **Grid.** The bytes are laid out for the Mac's columns and rows. The phone emulator runs at that grid inside a scroll view, not at the screen's natural grid. A phone-sized grid would need the Mac to resize the PTY, which affects the user's terminal, so it is out of scope.
- **Backpressure.** The Mac keeps a bounded ring per subscription (256 KiB in the proof of concept). If the phone falls behind and the ring overflows, send `resync` with a fresh seed instead of stalling the read thread. QUIC flow control already blocks `writeAll`; the ring absorbs the burst and the offset gap reveals loss.
- **Focused terminal first.** One QUIC stream per subscribed surface, with `SendStream.setPriority` higher for the surface the Mac has focused (and for the one the phone has open). Background surfaces get lower priority and can be paused entirely when the phone is not showing them. iroh-ffi exposes `setPriority` (`IrohLib.swift` `SendStreamProtocol`).
- **Independent scroll.** The phone holds the full emulator, so scrolling and selection are local. Nothing about the phone's scroll position goes to the Mac.
- **Read-only.** No frame carries keystrokes. Input stays limited to the existing prompt answers (`GlobalChatRequest.answer` and `.pick`).

## 4. Security

The stream carries everything on screen, secrets included, and raw bytes cannot be redacted the way `Self.revealed` redacts the text snapshot.

- **Pairing.** Only the single paired peer key may subscribe. The existing check (`identity.peer?.id == peerID`) is applied to the stream request on its own, with no invitation path. Revoking the pairing ends every stream: the proof of concept re-checks `isAuthorized` every tick.
- **Opt-in per surface, off by default.** The Mac lists which surfaces are streamable. The proof of concept uses an environment variable on the Mac (`PROGRAMA_PHONE_STREAM=1`) and DEBUG builds only. A release needs a setting visible in Settings and in `~/.config/programa/settings.json` (see the repo's shortcut and settings policy).
- **Refusals carried over from the text snapshot.** No stream while an auth prompt hold is active or the program status is auth (`GlobalWorkspaceAccess.terminal`). The stream is cut with `end(authPrompt)` the moment either appears. Password prompts that do not set those flags (`sudo`, `ssh`) would still leak what is echoed; the plan accepts this only because the phone is a paired device of the same owner, and it should be stated in the setting's description. Echo is off at a password prompt, so typed characters are not in the stream; output is.
- **Allow-list.** Only terminal surfaces in workspaces the app already exposes to the companion. No browser panels, no other windows. The surface id must resolve in the live workspace tree on every tick; a closed surface ends the stream.
- **Limits.** One subscription per surface per peer, at most 2 surfaces at once, a 10 minute lease the phone renews, a per-frame cap of 64 KiB, and no on-disk copy on the phone (the emulator buffer lives in memory and is dropped when the view closes).
- **Transport.** Same iroh QUIC encryption and pinned key as today. Nothing is logged: no bytes, no titles, no peer identifiers (matches the existing comment in `MobileChatHost.receive`).
- **Review.** `security-reviewer` must sign off before the setting ships, because this is a new path from terminal contents to a remote device.

## 5. Proof of concept in this branch

DEBUG builds only; the Mac needs `PROGRAMA_PHONE_STREAM=1`.

- Mac: `SessionWALStore.Context.phoneStreamTap` is filled by the existing tee callback. `GlobalWorkspaceAccess.liveStream` applies the text snapshot's refusals, enables the ring, and takes a VT seed. `MobileChatHost.serveTerminalStream` writes `hello`, the seed, then drained bytes every 33 ms, and re-checks authorization each tick.
- Phone: the terminal preview shows a "Live (debug)" toolbar item that opens a SwiftTerm `TerminalView` fed by `CompanionClient.streamTerminal`. Keystrokes are dropped.
- What it does not do: exact seed offset, resize frames, gap detection and resync, priorities, a second ALPN, or reconnect.
- Not exercised: neither app was run end to end on a device or simulator against a live Mac in this spike. Both builds compile (see the results below); the behavior above is untested at runtime.

Build status: the iOS command from the task (`xcodebuild -project Programa.xcodeproj -scheme Programa -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/programa-stream-spike-ios build`, after `xcodegen generate`) ended with BUILD SUCCEEDED. The Mac Debug build command from the task also ended with BUILD SUCCEEDED. Environment note: the shared `GhosttyKit.xcframework` cache (`/private/tmp/programa-slack-bot-ghostty/cache/<sha>/`) has no `Info.plist`, so the symlinked xcframework fails with "There is no Info.plist found". Building here needed a local directory holding a real copy of the slice plus an `Info.plist` copied from `ghostty/macos/GhosttyKit.xcframework/` with its extended attributes stripped (`xattr -c`). That directory is git-ignored and not part of this branch.

## 6. Phases and effort (estimates)

All numbers are estimates in engineer-days, not measurements.

| Phase | Scope | Est. |
| --- | --- | --- |
| 0 | Fork change: `ghostty_surface_snapshot` returning an exact tee offset; zig 0.17 on PATH or in `scripts/`; decide SwiftTerm plugin policy | 2 to 3 |
| 1 | Mac: per-subscription ring with offsets, gap detection, resync, second ALPN, setting and allow-list, auth-cut. Phone: SwiftTerm view with grid fit, reconnect | 8 to 10 |
| 2 | Priority and pause for non-focused surfaces; several surfaces; lease renewal; battery checks on a device | 4 to 5 |
| 3 | Measurement and hardening: typing-latency A/B on the Mac, CPU and radio cost on the phone, slow-network tests, security review, tests that run in CI | 4 to 5 |
| 4 | Optional: swap SwiftTerm for libghostty-vt (xcframework slices, Swift binding, cell renderer, snapshot version negotiation) | 15 to 25 |

Phases 0 to 3 total roughly 18 to 23 days. Phase 4 is the large, uncertain one.

## 7. Top risks

1. **Typing latency.** The tee sits on the echo path. Unmeasured here; phase 3 must prove no regression before the setting ships.
2. **Seed and live join.** Without the fork's offset, the phone can show a duplicated or missing chunk after seeding. Fix in phase 0.
3. **Secrets on the wire.** Raw bytes include anything on screen. Opt-in, auth cut, security review, and honest setting text are required.
4. **Grid mismatch.** A 200-column Mac pane is awkward on a phone. Horizontal scroll works; it is not a good reading experience.
5. **SwiftTerm fidelity and manifest.** Versions after 1.18 add a plugin that breaks the plain CLI build; pinning an old tag trades away fixes.
6. **Gaps from a lossy ring.** Any dropped chunk corrupts the emulator until resync. The design depends on offsets and resync from day one.
7. **libghostty-vt cost.** No drawing layer and an unstable snapshot format make phase 4 large.
