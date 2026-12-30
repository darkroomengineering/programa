# Ghostty fork changes

This repo uses a fork of Ghostty for local patches that aren't upstream yet.
When we change the fork, update this document and the parent submodule SHA.

## Fork update checklist

1) In `ghostty/`, branch off the SHA the parent repo pins. The fork's `main` can contain unrelated changes.
2) Push the branch to `origin`. The Darkroom Engineering URL redirects to [the fork](https://github.com/arzafran/ghostty).
3) Merge the fork PR after its checks pass. Fetch `origin/main` and verify the pin with
   `git merge-base --is-ancestor HEAD origin/main` in the submodule.
4) Update the parent pin and the change summary and conflict notes here. Once Build GhosttyKit
   publishes the archive, verify its SHA-256 and add it to `scripts/ghosttykit-checksums.txt` in the same PR.

## Current fork changes

The pinned fork head is `963f79048` on `perf/share-default-link-regex`. Its base is
`854fc471b` on the fork branch `feat/pty-offsets-vt-snapshot`, three commits
on top of `919ce4bdd` (branch `feat/sync-vt-1.1.0`), which merges
upstream `ghostty-org/ghostty` tag `vt-1.1.0` (`58deb5fb9`) into the previous pin `7874946dd`
(branch `franco/inc-2394-upstream-sync`), which merged upstream `c459db3f5` into `5ea82415c` (branch
`inc-1731-merge-upstream`), which merged upstream `64a6fedfd` into `e5eb93b00`
(branch `inc-1723-merge-upstream`), which merged upstream into `60f5a29b7` (branch
`inc-1281-fork-patches`), which sits on `e4b6b6bc6` (branch `inc-1279-merge-upstream`). Never
delete these branches: the pins and their xcframework releases point at them. It builds with Zig
0.17.0 and carries eighteen patch groups: display-link restart, resize stale-frame mitigation, OSC 99
notification dispatch, color scheme mode 2031, keyboard copy mode selection API, layer-background
flag, occluded-surface throttle, offscreen renderer realization, session introspection and revival
APIs (which include the PTY tee), the OSC 7501 apprt action, the macOS responsibility disclaim,
embedder subprocess spawn hook, NFD Hangul font resolution, vendored libxev with its
write-backpressure patch, bounded app-mailbox drain, contiguous bracketed paste writes, output
offsets with a VT snapshot and a shared URL matcher.

### 1) macOS display link restart on display changes

- Commit: `05cf31b38` (macos: restart display link after display ID change)
- Files:
  - `src/renderer/generic.zig`
- Summary:
  - Restarts the CVDisplayLink when `setMacOSDisplayID` updates the current CGDisplay.
  - Prevents a rare state where vsync is "running" but no callbacks arrive, which can look like a frozen surface until focus/occlusion changes.

### 2) macOS resize stale-frame mitigation

The resize commits are grouped by feature because they touch the same stale-frame replay path and
tend to conflict together during rebases.

- Commits:
  - `a3588ac53` (macos: reduce transient blank/scaled frames during resize)
  - `9ba54a68c` (macos: keep top-left gravity for stale-frame replay)
- Files:
  - `pkg/macos/animation.zig`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/renderer/Metal.zig`
  - `src/renderer/generic.zig`
  - `src/renderer/metal/IOSurfaceLayer.zig`
- Summary:
  - Replays the last rendered frame during resize and keeps its geometry anchored correctly.
  - Reduces transient blank or scaled frames while a macOS window is being resized.

### 3) OSC 99 (kitty) notification dispatch

- Files:
  - `src/terminal/osc.zig`, `src/terminal/osc/parsers.zig`
  - `src/terminal/osc/parsers/kitty_notification.zig`, `src/terminal/stream.zig`
- Summary:
  - Upstream parses OSC 99 into `kitty_desktop_notification`. The fork's `kitty_notification.assemble()`
    joins chunked payloads (`d=0`, optional base64), keeps its pending state on the OSC parser, and a
    `stream.zig` prong emits `show_desktop_notification`, the same command OSC 9 and OSC 777 produce.

### 4) Color scheme mode 2031 reporting

- Commits:
  - `2be58ee0e` (Fix DECRPM mode 2031 reporting wrong color scheme)
  - `74709c29b` (Send initial color scheme report when mode 2031 is enabled)
- Files:
  - `src/Surface.zig`
  - `src/termio/stream_handler.zig`
- Summary:
  - Keeps Ghostty's mode 2031 color-scheme response aligned with the surface's actual conditional state after config reloads.
  - Sends the initial DSR 997 report as soon as mode 2031 is enabled, which Programa relies on for immediate color-scheme awareness.

### 5) Keyboard copy mode selection C API

- Commit: `0b231db94` (Re-export Programa selection APIs removed from upstream)
- Files:
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
- Summary:
  - Restores `ghostty_surface_select_cursor_cell` and `ghostty_surface_clear_selection`.
  - Keeps Programa keyboard copy mode working against the refreshed Ghostty base after upstream removed those exports.
- Conflict notes:
  - Upstream's private `Surface.clearSelection` (renderer mutex held by the caller) shares the
    name the fork's public selection API used. The fork's version is
    `clearSelectionForEmbedder`, which takes the mutex itself, and `ghostty_surface_clear_selection`
    calls it.

### 6) macos-background-from-layer config flag

- Commit: `ae3cc5d29` (Restore macOS layer background hook)
- Files:
  - `src/config/Config.zig`
  - `src/renderer/generic.zig`
- Summary:
  - Adds a `macos-background-from-layer` bool config (default false).
  - When true, sets `bg_color[3] = 0` in the per-frame uniform update so the Metal renderer skips the full-screen background fill.
  - Allows the host app to provide the terminal background via `CALayer.backgroundColor` for instant coverage during view resizes, avoiding alpha double-stacking.
  - Replays the layer-background restore on top of the refreshed Ghostty base so Programa keeps the resize-coverage fix after the upstream sync.

### 7) Occluded-surface frame-generation throttle

- Commit: `08bac45e9` (perf(renderer): throttle instead of skip frame generation for occluded surfaces)
- Files:
  - `src/renderer/Thread.zig`
- Summary:
  - `renderCallback` calls `updateFrame` on every wakeup (every PTY output burst), even for surfaces the app has told us are fully occluded. That call locks the terminal mutex, consumes dirty tracking, and rebuilds render state, which is the dominant idle-CPU cost for hidden-but-busy surfaces such as background agent panes.
  - A hard skip of `updateFrame` while occluded is wrong: part of the scrollbar state machine lives inside `updateFrame` (`scrollbar_dirty` is set there in generic.zig but cleared only inside `drawFrame`), and `drawFrame` is also gated off while invisible. With every surface permanently occluded (as on CI's virtual display), `ghostty_surface_read_text` (locks `renderer_state.mutex`; used by the app's socket event-subscription polling) hangs indefinitely.
  - The implementation throttles instead of skipping: both upstream call sites, `renderCallback` and `renderNow`, run `updateFrame` on every wakeup while visible and at most once per `OCCLUDED_UPDATE_INTERVAL_MS` (250ms / 4Hz) while occluded. The monotonic timestamp resets on the visible-to-occluded transition so the first occluded update fires immediately. This keeps renderer and Kitty-animation state moving forward without restoring the hard-skip deadlock.
  - `drainMailbox`'s `.visible` false→true transition still calls `renderer.markDirty()` to force one full rebuild at un-occlude, unchanged from the original skip implementation. Terminal-side dirty tracking is level-triggered (bits accumulate until consumed; dimensions/viewport compared directly), so this remains correctness-optional but cheap insurance against renderer-side cache staleness.

### 8) Offscreen renderer realization API

- Commits:
  - `858e257f0` (add `ghostty_surface_set_renderer_realized`)
  - `d39ba5d84` (return the renderer-mailbox enqueue result)
  - `5697db813` (make the enqueue non-blocking)
- Files:
  - `include/ghostty.h`
  - `src/apprt/embedded.zig`
  - `src/renderer/Thread.zig`
  - `src/renderer/message.zig`
- Summary:
  - Lets the embedder release an occluded surface's Metal swap chain and IOSurfaces while leaving its PTY, terminal state, and scrollback alive.
  - Recreates the renderer before the surface is shown again.
  - Uses a non-blocking mailbox push and reports whether it was enqueued, so Programa never stalls the main actor or advances its mirror state after a dropped message.

### 9) Programa session introspection and revival APIs

- Commit: `96316fc50` (reconcile Programa session APIs on fork main)
- Files:
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/termio/Exec.zig`
- Summary:
  - Restores read-only child PID, PTY path, and PTY master-fd accessors used by Programa's durable session machinery.
  - Restores surface revival through an existing PTY master fd and running child PID without taking ownership of or signaling that process.
  - Programa uses the fork's `ghostty_surface_set_pty_tee_cb` callback for its session WAL. That callback runs before VT parsing. There is no separate output-tap API.

### 10) OSC 7501 program status apprt action

- Files: `include/ghostty.h`, `src/apprt/action.zig`, `src/apprt/surface.zig`, `src/Surface.zig`,
  `src/termio/stream_handler.zig`
- Summary:
  - Upstream owns the OSC 7501 parser and its libghostty-vt C API (`GHOSTTY_OSC_COMMAND_PROGRAM_STATUS`
    is upstream's value). The fork forwards each validated report body to the embedder as
    `GHOSTTY_ACTION_PROGRAM_STATUS`. Programa keeps the records.
  - Sends `RESET_ALL` on a full reset (RIS) and `PROMPT` on OSC 133;A, both only after the
    terminal has seen a report.
  - Answers the support query with upstream's revision 0.4 `query_reply` body.
- Conflict notes:
  - `GHOSTTY_ACTION_PROGRAM_STATUS` sits after upstream's last action. Its numeric value moves when
    upstream adds actions, so Swift must use the symbol, never a number.

### 11) macOS responsibility disclaim for spawned commands

- Commit: `7e4b75eef` (macos: disclaim responsibility for spawned commands)
- Files:
  - `src/Command.zig`
- Summary:
  - macOS treats every process a terminal spawns, and every app launched from those processes,
    as part of the terminal app (its "responsible process"). Force quitting one of those apps from
    the Dock killed Programa and every pane with it.
  - The child now replaces its image with `posix_spawn(POSIX_SPAWN_SETEXEC)` and
    `responsibility_spawnattrs_setdisclaim`, so each spawned command is its own responsible
    process. The attribute is built in the parent, because `dlsym` and allocation are unsafe
    between `fork` and `exec`. If the symbol or `posix_spawn` fails, it falls back to `execve`.
  - Side effect: panes no longer inherit Programa's privacy grants. macOS prompts again the first
    time a pane reads a protected folder such as `~/Desktop` or `~/Documents`.
- Conflict notes:
  - Keep both `execve` call sites in `startPosix` routed through `ExecAttr.exec`, and keep
    `ExecAttr.init` before `fork`.

### 12) Embedder subprocess spawn hook

- Files: `include/ghostty.h`, `src/Command.zig`, `src/Surface.zig`, `src/apprt/embedded.zig`,
  `src/termio/Exec.zig`, `src/pty.zig`, `src/pty.c`
- Summary:
  - Surface configuration accepts `spawn_cb` and `spawn_userdata`. On macOS, the callback runs
    on the IO thread after PTY creation and cwd resolution, with the complete command argv,
    environment, cwd and slave tty path. Strings and arrays are borrowed for the call.
  - A positive PID attaches the existing non-child process watcher to the returned process.
    Returning `-1` leaves spawning to Ghostty's normal fork/exec path. The successful-start
    cleanup closes the slave descriptor and frees the environment in either case.
  - The macOS PTY allocator opens the slave with `O_NOCTTY`, allowing an external session
    leader to claim it with `TIOCSCTTY` without making it the host app's controlling terminal.
- Conflict notes:
  - Keep the C surface configuration layout aligned with the embedded Zig options.
  - Preserve the callback on the IO thread and the non-owned `attached` process semantics.
  - Keep the macOS slave open explicit: libc `openpty` does not supply `O_NOCTTY`.

### 13) NFD Hangul clusters resolve through the composed syllable

- Commits: `740d7f209` (regression test), `8a6b6d15b` (fix). Ported from manaflow-ai/ghostty
  `0316a8de8` and `3fbdd078d` (cmux `1066f9b914`).
- Files: `src/font/hangul.zig`, `src/font/main.zig`, `src/font/shaper/run.zig`,
  `src/font/shaper/coretext.zig` (test).
- Summary:
  - `RunIterator.indexForCell` composes a decomposed L+V, L+V+T or LV+T jamo cluster into its
    precomposed syllable (Unicode 3.12, no tables) and resolves the face through that codepoint
    first, so NFC and NFD Korean text select the same face and honor the same
    `font-codepoint-map` entries. Cell contents are unchanged, so copy and paste still return the
    original codepoints.
- Conflict notes:
  - Keep the composed lookup before the primary-codepoint lookup in `indexForCell`. If upstream
    restructures grapheme font selection, re-run
    `zig build test -Dtest-filter="canonically equivalent NFC and NFD Hangul"`.

### 14) Vendored libxev: ordered writes survive transient backpressure

- Commits: `21dcac3f7` (pristine import), `ed3d6c1be` (regression tests), `60f5a29b7` (fix).
  Ported by behavior from manaflow-ai/ghostty `2f6ee7b3d` and `982a723ff` (cmux `8d6221348b`).
- Files: `build.zig.zon`, `vendor/libxev/` (see `vendor/libxev/VENDORED.md`).
- Summary:
  - libxev is vendored from the same `819ffa180` tarball upstream pins and wired in as a path
    dependency, because the fix lives inside libxev and upstream libxev does not have it.
  - The kqueue backend now reports EAGAIN from writes as `WouldBlock` instead of `Unexpected`,
    and the ordered write queue (`queueWrite`) keeps the head request and resubmits the same
    buffer on `WouldBlock`. Before this, a full pty during a large paste dropped one buffer and
    let later ones through, so the pasted text lost a chunk from the middle.
  - Tests run from `vendor/libxev` with `zig build test`; Ghostty's own `zig build test` does not
    run dependency tests.
- Conflict notes:
  - When upstream bumps libxev in `build.zig.zon`, re-import the new tarball into
    `vendor/libxev`, keep the path dependency, and re-apply the patch. Only a complete write or a
    terminal error may pop the head request.
  - `deps/packages.*` and `flatpak/zig-packages.json` are generated from `build.zig.zon` by
    `nix/build-support/check-zig-cache.sh --update`, which needs Nix. They still list the
    libxev tarball; regenerate them on a machine with Nix. Programa's GhosttyKit build does not
    read them.

### 15) Bounded app-mailbox drain

- Commit: `7874946dd` (fix(app): bound the mailbox drain per tick)
- Files: `src/App.zig`, `src/apprt/embedded.zig`
- Summary:
  - Renderer and termio producer threads refill the 64-slot app mailbox while the main thread
    drains it, so a drain that ran until `pop()` saw an empty queue could stay inside one
    `ghostty_app_tick` for as long as output stayed saturated. AppKit never got the main thread
    back and input starved. Idea ported from manaflow-ai/cmux#9117.
  - `App.tickBounded` handles at most `max_mailbox_messages_per_tick` (the queue depth, 64)
    messages and returns true when the cap was reached. `ghostty_app_tick` then calls the
    runtime's wakeup callback, so the host schedules another tick. Programa's `scheduleTick`
    clears its pending flag before calling `ghostty_app_tick`, so the wakeup from inside a tick
    queues one more.
  - `App.tick` still loops `tickBounded` until the mailbox is empty, for the GTK run loop.
  - The cap can report true when the mailbox held exactly the cap; the next tick then finds it
    empty. That costs one cheap tick and avoids reading the queue length.
  - Test: `zig build test -Dtest-filter="bounded drain"`.
- Conflict notes:
  - Keep the embedded `ghostty_app_tick` on `tickBounded` and keep the cap finite. Do not restore a
    drain-until-empty loop on the main thread. Any new mailbox consumer on a host's main thread
    needs the same cap and a continuation.

### 16) Contiguous bracketed paste writes

- Commit: `919ce4bdd` (fix(paste): coalesce bracketed paste fragments into one contiguous PTY write)
- Files: `src/Surface.zig`
- Summary:
  - Upstream `completeClipboardPaste` queues the opening marker (`\x1b[200~`), payload, and closing
    marker (`\x1b[201~`) as three separate `termio.Message.writeReq` messages. TUIs with short read
    or escape timeouts (such as Antigravity `agy`) can observe the markers and payload across
    separate reads and treat newlines inside the paste as early Enter submits.
  - When more than one non-empty fragment is present, `completeClipboardPaste` concatenates them
    into one contiguous buffer and queues a single `termio.Message.writeReq`, while keeping the
    zero-copy single-fragment path for non-bracketed pastes.
- Conflict notes:
  - Keep the single-`writeReq` coalescing in `completeClipboardPaste` if upstream refactors paste
    encoding or `pasteEncode`.

### 17) Output offsets and VT snapshot

- Commits:
  - `e9f8e949f` (feat(termio): report output offsets and export a VT snapshot)
  - `9c0d29fbf` (test(termio): refuse a VT snapshot while an earlier chunk is not parsed)
  - `854fc471b` (fix(termio): refuse a VT snapshot whose parsed output has a hole)
- Files: `include/ghostty.h`, `src/apprt/embedded.zig`, `src/termio/Termio.zig`
- Summary:
  - The PTY tee callback takes a fourth argument, the offset of the chunk's first byte in the
    surface's output. The count covers every byte given to `Termio.processOutput`: output from
    before the tee was installed, and scrollback replayed with `ghostty_surface_process_output`.
    It starts at 0 with each surface. A revived PTY gets a new surface, so it starts at 0 again;
    Programa registers a new tap context then, which gives the journal a new epoch.
  - `ghostty_surface_snapshot_vt` returns the active screen and a bounded number of history rows as
    VT bytes, with the grid size and the count of bytes the terminal had parsed. A new terminal of
    that size that parses the bytes, and then the output from that offset on, shows the same
    screen. The caller frees the string with `ghostty_string_free`.
  - Output can end inside an escape sequence or a UTF-8 codepoint. The stream keeps those bytes
    (upstream's continuation tracker, up to 64 KiB) and the snapshot ends with them.
  - The export returns an empty string when no offset describes the screen: while a chunk is
    partly parsed (the parser releases the renderer mutex when a mailbox is full), while a chunk
    waits that a later one overtook (seeding a revived surface runs beside the read thread), or
    inside a sequence longer than 64 KiB. It never waits for the parser, which can be waiting for
    the main thread to drain the app mailbox.
  - `TerminalFormatter` does not carry these, so a snapshot loses them: the primary screen while
    the alternate one is active, the saved cursor (DECSC), the cursor shape and color, the title,
    images, all but the current Kitty keyboard flags, OSC 133 prompt marks, and character sets
    other than ASCII, British and DEC special. A consumer can take a new snapshot when a program
    leaves the alternate screen, which brings the primary screen back.
  - Test: `zig build test -Dtest-filter="vt snapshot"`. The Build GhosttyKit workflow runs it
    before it packages the framework.
- Conflict notes:
  - The callback signature is shared with `sessionWALPTYTeeCallback` in
    `Sources/SessionWALStore.swift`. Change both, and the pinned framework, together.
  - Keep the tee before the renderer mutex, and count parsed bytes under it. Any new caller of
    `processOutputLocked` must keep `output_parsed`, `output_parsed_end` and `output_parsing` in
    step.

### 18) Share the built-in URL matcher

Surface hit testing and renderer highlighting use the same compiled Oniguruma pattern.
The last configuration to release it frees the pattern. Each search owns its results and
retry settings. Link actions, hover rules and other patterns stay with each configuration.

The fork checks concurrent searches, custom patterns and hover behavior after teardown in
`src/renderer/link.zig`. Run the embedded links workflow when updating Oniguruma or link matching.

When resolving conflicts, keep acquisition and release paired in `src/input/Link.zig`,
`src/Surface.zig` and `src/renderer/link.zig`. After a mailbox transfer the renderer thread
owns the message. The swap in `src/renderer/generic.zig` leaves the displaced configuration
in that message. Preserve message cleanup on errors and shutdown in `src/renderer/Thread.zig`.

## Upstreamed fork changes

### cursor-click-to-move respects OSC 133 click-to-move

- Was local in the fork as `10a585754`.
- Landed upstream as `bb646926f`, so the fork does not carry it as a separate patch.

### Screen export temp-directory handle leak

- `TempDir.close(.retain)` closes both directory handles after a screen, scrollback or selection
  export. The fork carried this as `6772a8884`; upstream landed it as #13644 (`0dcb41168`), so
  cmux's port of the same fix (`ef4f1570d`) needs no separate patch.

### zsh prompt redraw follow-ups

- Were local in the fork as `8ade43ce5`, `0cf559581`, `312c7b23a`, and `404a3f175`.
- Not carried: newer Ghostty prompt-marking changes on the current base supersede these fork-only zsh redraw patches (dropped in the March 30, 2026 rebase).

### initial focus seeding and DECSET 1004 startup behavior

- The older Programa-only surface-config plumbing was local as `c19c82bfd` and
  was dropped when Programa returned to post-create focus synchronization.
- The reconciled tree preserves the current core behavior: surfaces start with
  Ghostty's default focused state, a later host focus callback reports real
  transitions, and enabling DECSET 1004 immediately reports the terminal's
  current focus state before subsequent transition reports.

### Theme picker helper hooks and idle display link parking

- The theme picker hooks and `cli-helper` build step were unused and were dropped in the
  vt-1.0.0 merge.
- Idle display link parking was dropped in the same merge: upstream's reworked `syncDisplayLink`
  runs the link only while the surface is visible and has cell or image changes or an animation.

## Merge conflict notes

When syncing with upstream, re-check these areas.

These files change frequently upstream; be careful when rebasing the fork:

- `src/terminal/osc.zig`
  - OSC dispatch logic moves often. Re-check the integration points for the OSC 99 parser (the `99`
    state, `kitty_notification_pending`, the `end` prong) and keep the `capture`/`captureTrailing()`
    API usage intact. A sync that drops them leaves `kitty_notification.zig` compiled but unreachable.

- `src/config/url.zig`
  - The fork's spaced-path branches replace upstream's simpler path branch, so upstream changes to
    path matching never apply cleanly. Port each one into every fork branch it affects, and keep
    both test tables.

- `src/terminal/osc/parsers.zig`
  - Ensure `kitty_notification` stays imported after upstream parser reorganizations.

- `include/ghostty.h`, `src/Surface.zig`, `src/apprt/embedded.zig`, `src/termio/Exec.zig`
  - Upstream removed Programa-used selection exports. Preserve the re-exported
    `ghostty_surface_select_cursor_cell` and `ghostty_surface_clear_selection` functions.
  - Preserve the child/PTY accessors and revival configuration described in section 9.
    If upstream changes subprocess ownership or watcher semantics, revived processes must
    remain non-owned: Programa may observe their exit but Ghostty must never signal them.
  - Preserve the spawn callback and macOS `O_NOCTTY` slave allocation in section 12.
  - Prefer the current PTY tee callback over reintroducing the retired output-tap API.

- `src/renderer/generic.zig`
  - The `macos-background-from-layer` check sits next to the glass-style check in `updateFrame`.
  - The iOS bounded frame acquire is built on upstream's swap chain; `nextFrame` returns
    `error{Timeout}`.
    If upstream refactors the bg_color uniform update or the glass conditional, re-check that both
    paths still zero out `bg_color[3]` correctly.

- `src/Surface.zig`, `src/apprt/embedded.zig`, `macos/Sources/Ghostty/Surface View/SurfaceView.swift`
  - Keep host focus callbacks aligned with the core surface state. If upstream
    refactors surface creation or focus synchronization, re-check the initial
    DECSET 1004 report and later transition reports together.

- `src/renderer/Thread.zig`
  - The occluded-render throttle guards both current `updateFrame` call sites,
    `renderCallback` and `renderNow`. On future syncs, apply the same throttle to
    every new caller. Do not go back to a hard `flags.visible` skip; see section
    7 for why that broke `ghostty_surface_read_text` polling on CI's
    permanently occluded virtual display. Keep the `markDirty()` force on the
    occluded-to-visible transition in `drainMailbox`.

- `src/termio/stream_handler.zig`
  - Keep DECSET 1004 aligned with the terminal's current focus flag. Enabling
    the mode reports the current state immediately; later `CSI I` / `CSI O`
    reports follow actual focus transitions.

If you resolve a conflict, update this doc with what changed.

## Fork history

Notes for maintainers who need the chronology behind the current state.

- The fork's `main` once lacked the accessor and revival changes that older Programa commits carried
  on a temporary feature branch, because those commits reached `main` only through
  retain-ancestry merges. `96316fc50` reconciled those required APIs onto the actual fork `main`
  tree.
- `bccfc8333` reconciled the fork with `ghostty-org/ghostty` `main` (August 21, 2026), moved it to
  Zig 0.16.0, and brought in upstream's complete Kitty graphics implementation (validation and
  deletion fixes, relative placements, margin clipping, animation parsing, storage and playback,
  and renderer-driven frame scheduling).
- The occluded-render hard skip (`c25020f99`) was pinned and reverted on August 4, 2026 because
  of the `ghostty_surface_read_text` hang described in section 7. The throttle (`08bac45e9`)
  landed on August 5, 2026. Its merge gate was three consecutive green CI runs, because the
  failure mode was probabilistic and one green run is not enough evidence. A separate use-after-free through
  stale surface userdata in the `.scrollbar` mailbox path was found and fixed app-side during
  that investigation.

### August 21, 2026 upstream sync

The August 21, 2026 upstream reconciliation had literal conflicts in:

- `src/Surface.zig`
- `src/cli/list_themes.zig`
- `src/cli/toggle_quick_terminal.zig`
- `src/config/url.zig`
- `src/crash/dir.zig`
- `src/font/shaper/coretext.zig`
- `src/os/TempDir.zig`
- `src/renderer/generic.zig`
- `src/termio/Termio.zig`

Semantic reconciliation was also required in `src/App.zig`,
`src/apprt/embedded.zig`, `src/config/CApi.zig`, and
`src/renderer/Thread.zig`. The important resolutions were:

- Migrate fork APIs to Zig 0.16's explicit `std.Io` mutex, event, environment,
  file, mailbox, resize, and allocator interfaces without removing exports.
- Preserve manual IO, mobile render-grid and tmux hooks, PTY tee and revival,
  selection and process accessors, layer-background alpha behavior, renderer
  realization, display-link restart, and resize fixes.
- Export render-grid rows through `pagePreservingState` so compressed
  scrollback is decoded at most once per page without changing PageList storage.
- Apply the 4 Hz occlusion throttle to every upstream `updateFrame` caller and
  retain `markDirty()` when a surface becomes visible.
- Keep the upstream Kitty graphics animation scheduler active through the
  throttle rather than restoring upstream's hard invisible skip.

### November 6, 2026 vt-1.0.0 merge

Merged upstream tag `vt-1.0.0` into the fork (merge commit, not a rebase, so the old pin stays an
ancestor). Literal conflicts were in `include/ghostty.h`, `include/ghostty/vt/{grid_ref,osc}.h`,
`src/App.zig`, `src/Surface.zig`, `src/apprt/{action,embedded}.zig`, `src/build/Config.zig`,
`src/cli/list_themes.zig`, `src/font/face.zig`, `src/renderer/{Thread,generic,message}.zig`,
`src/terminal/osc.zig`, `src/terminal/osc/parsers.zig`, `src/terminal/osc/parsers/program_status.zig`,
`src/terminal/stream.zig`, `src/terminal/tmux/{control,layout,viewer}.zig` and
`src/termio/stream_handler.zig`. The important resolutions were:

- Move to Zig 0.17.0 (`dupeSentinel`, `printSentinel`, `field_values`/`field_names`).
- Upstream's header now uses `assume_nonnull`; fork pointers that may be NULL (`io_write`,
  `tmux_control_cb`, the PTY tee callback and userdata) are marked `GHOSTTY_NULLABLE`.
- Upstream's clipboard API takes `ghostty_clipboard_complete_s` and adds
  `ghostty_surface_deny_clipboard_request`; Programa's Swift side was updated with the merge.
- Offscreen renderer realization now calls upstream's `displayRealized`/`displayUnrealized` and
  `releaseGpuResources`.
- `config.url.test.url regex` fails both before and after the merge; it is not a merge regression.

### November 15, 2026 upstream sync (INC-1279)

Merged upstream `main` (`7fa26e8b6`) into `957dbd797` with no conflicts and no change to the fork
patches or the C API (`include/ghostty.h`). The merge moves the minimum Zig version to 0.17.1;
`scripts/zig-macos-aarch64.sha256` carries its checksum.

Upstream changed `copy-on-select` to default to the selection clipboard on macOS. Programa loads
`copy-on-select = false` before the user's config files (`loadDefaultConfigFilesWithLegacyFallback`
in `Sources/GhosttyApp.swift`), so selecting text still does not copy it unless the user opts in.

### November 24, 2026 upstream sync (INC-1723)

Merged upstream `main` (`77c2f8b9f`, 67 commits) into `60f5a29b7`. Upstream did not change the C
API (`include/ghostty.h`), `src/config/Config.zig`, `src/apprt/embedded.zig`, the minimum Zig
version or the libxev pin. Two files conflicted:

- `src/Surface.zig`: upstream landed the same binding-mods comparison the fork carried in
  `modsChanged` and the key-event link highlight check. The merge takes upstream's version.
- `src/config/url.zig`: the fork keeps its spaced-path matching, and the merge applies upstream's
  `ff61ef60d` on top of it. A path no longer ends in `:`, `.`, `;`, `!` or `?`, except for the dots of
  a `.` or `..` segment, and a space after `;`, `!` or `?` ends it. A bare relative path needs a dot
  before its last character. The fork's `trailing_spaces_at_eol`, which upstream removed in
  `9fc2a3085`, is gone too, so a path never includes the blank cells after it. The fork's and
  upstream's test cases both pass.

### November 24, 2026 second upstream sync (INC-1731)

Merged upstream `main` (`64a6fedfd`, 6 commits) into `e5eb93b00` with no conflicts. Emoji followed
by a skin tone modifier now shape as emoji in both the CoreText and HarfBuzz shapers. Upstream
lowered the minimum Zig version to 0.17.0 and released libghostty-vt 1.0.2; the pinned commit
declares the next development version, `1.0.3-dev`. The C API
(`include/ghostty.h`), `src/config/Config.zig`, `src/apprt/embedded.zig` and the libxev pin are
unchanged.

### December 8, 2026 upstream sync (INC-2394)

Merged upstream `main` (`c459db3f5`, 189 commits) into `5ea82415c`. Upstream did not change the C
API (`include/ghostty.h`), the minimum Zig version (0.17.0) or the libxev pin. Upstream moved the
app mailbox to surface-id addressing, dropped its `open_config`, `new_window`, `close` and `quit`
messages and the `rt_app` argument of `App.tick`, and made producer waits on a full queue retry
until there is room. The fork's non-blocking renderer enqueue (section 8) passes `.instant`, so
it never waits. One file conflicted:

- `src/apprt/embedded.zig`: upstream added `validateWorkingDirectory` and `searchPermission` (and
  their tests) at the spot where the fork defines `IoMode`, `IoWriteCallback` and `SpawnCallback`.
  The merge keeps both. The cwd check runs on `opts.working_directory` before the surface is
  built; the spawn hook still runs later on the IO thread, after PTY creation.

Semantic reconciliation:

- `src/Surface.zig`: upstream's private `clearSelection` collided with the fork's public one;
  see section 5.
- `src/App.zig`: the bounded drain (section 15) sits on upstream's reduced mailbox.
- `src/config/url.zig` merged without conflict: upstream's IPv6 bracket pattern change and its new
  no-match case apply, and the fork's spaced-path branches are unchanged.

### December 10, 2026 vt-1.1.0 sync

Merged upstream tag `vt-1.1.0` (`58deb5fb9`, 50 commits) into `7874946dd` on branch
`feat/sync-vt-1.1.0` (`3778782b1`) with zero merge conflicts, then added contiguous bracketed paste
coalescing (`919ce4bdd`; section 16). Upstream did not change the macOS C API (`include/ghostty.h`),
`src/config/Config.zig`, `src/apprt/embedded.zig`, the minimum Zig version (0.17.0), or the
vendored `libxev` pin; `build.zig.zon` makes `aro` eager for Zig 0.17 fetch reliability. Upstream
highlights brought in include `libghostty-vt 1.1.0` (`win32-input-mode` key encoding, HTML
`javascript:` URI filtering, grapheme/hyperlink scroll and resize crash fixes, and `cloneRow`
unmanaged memory safety). `zig build test-lib-vt` passes all 20 shards.
