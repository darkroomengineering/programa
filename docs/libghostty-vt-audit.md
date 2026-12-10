# `libghostty-vt 1.1.0` Parity & Security Audit

## 1. Current Terminal VT Architecture

| Platform | VT Engine | PTY / Transport | Current Pin / Version |
| --- | --- | --- | --- |
| macOS (`Sources/`) | `GhosttyKit.xcframework` (`darkroomengineering/ghostty` fork) | Native `openpty` + Ghostty IO thread | Submodule pin `7874946dd` (`franco/inc-2394-upstream-sync`, upstream base `c459db3f5`, pre-`vt-1.1.0`, Zig 0.17.0, 14 fork patch groups) |
| Windows (`windows/Programa/`, `core/crates/programa-terminal/`) | Vendored `alacritty_terminal` (`core/vendor/alacritty_terminal`) + raw PTY byte tap (`program_status.rs`, `vt_modes.rs`) | Bundled `Microsoft.Windows.Console.ConPTY` (`conpty.dll` / `OpenConsole.exe`) + `programa-host.exe` | `alacritty_terminal 0.26.0` |

On macOS, Ghostty owns VT parsing, grid state, hyperlinks, keyboard encoding, and Metal rendering inside `GhosttyKit.xcframework`. On Windows, `programa_terminal.dll` wraps vendored `alacritty_terminal 0.26.0`, exposes a C ABI (`core/TERMINAL_ABI.md`) consumed by WinUI 3 / Win2D (`windows/Programa/TerminalView.cs`), and taps raw PTY bytes before `vte` parsing to track protocols that `alacritty_terminal` drops or does not surface.

## 2. What `libghostty-vt 1.1.0` Adds (Dec 10, 2026)

1. **`win32-input-mode` (DEC private mode 9001):** Parses `CSI ? 9001 h` / `CSI ? 9001 l` and encodes Windows key press/release events as `CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`, preserving scan codes, `dwControlKeyState`, repeat counts, and key-up transitions for ConPTY-native TUIs and shells.
2. **Hyperlink HTML URI safety:** Restricts emitted hyperlink targets to safe navigable schemes (`http://`, `https://`, `mailto:`, `file://`), neutralizing `javascript:`, `vbscript:`, `data:`, and malformed URIs to `#`.
3. **Grapheme cluster & hyperlink resize/scroll fixes:** Fixes crash and cell-alignment bugs when rows containing multi-codepoint grapheme clusters, wide characters, or OSC 8 hyperlinks reflow during resize or scroll through scrollback.
4. **`XTSHIFTESCAPE` (`CSI > Ps s`):** Tracks mouse shift-capture state (`Ps = 1` forwards Shift+mouse events to the application instead of using Shift for local selection bypass; `Ps = 0` or omitted restores default).
5. **`modifyOtherKeys` state 2 (`CSI > 4 ; 2 m`):** Tracks xterm `modifyOtherKeys` level 2 and its reset forms (`CSI > 4 ; 0 m`, `CSI > 4 m`, `CSI > m`, `CSI > 4 n`).
6. **Parser and grid performance improvements:** Reduced per-byte VT parsing overhead and tighter grid allocation/scroll paths.

## 3. Immediate Parity & Security Upgrades Landed

### macOS (`Sources/GhosttyTerminalSupport.swift`)
- Added `isBlockedTerminalURLScheme(_:)` and wired it into `resolveTerminalOpenURLTarget(_:)`.
- Rejects `javascript`, `vbscript`, and `data` schemes (case-insensitive, stripping embedded ASCII control characters before inspection) prior to returning `.external(parsed)` or falling back to navigable URL normalization. Clicking a crafted OSC 8 script URI now returns `nil` without presenting an "Open in default app?" confirmation dialog.

### Rust Terminal Core (`core/crates/programa-terminal/`, `core/TERMINAL_ABI.md`)
- Added `src/vt_modes.rs` and wired zero-allocation private CSI parsing (`?`, `>`, `!` prefixes, up to 16 VT500 params, chunk-boundary safe) into `program_status.rs`'s existing raw PTY byte tap.
- Exposed three new stable bits on `programa_terminal_mode`:
  - `MODE_WIN32_INPUT = 1 << 5` (`32`) — DEC mode 9001 (`CSI ? 9001 h/l`, including multi-param DECSET/DECRST).
  - `MODE_MODIFY_OTHER_KEYS_2 = 1 << 6` (`64`) — `CSI > 4 ; 2 m` and reset sequences.
  - `MODE_MOUSE_SHIFT_CAPTURE = 1 << 7` (`128`) — `XTSHIFTESCAPE` (`CSI > 1 s` / `CSI > 0 s` / `CSI > s`).
- All three bits clear on `ESC c` (RIS), `CSI ! p` (DECSTR), and `programa_terminal_reset`.
- Added pure Rust `encode_win32_input_key(vk, sc, uc, key_down, control_state, repeat_count)` (clamping `repeat_count >= 1`) and C ABI export `programa_terminal_encode_win32_key(...)`.
- Added `sanitize_hyperlink_uri(uri: &str) -> &str` allowing only `http://`, `https://`, `mailto:`, and `file://` (ASCII case-insensitive, rejecting ASCII control characters and other schemes with `"#"`), and applied it in `programa_terminal_link_at` so dangerous OSC 8 URIs are never surfaced to the Windows frontend.

### Windows Frontend (`windows/Programa/TerminalView.cs`, `windows/Programa/TerminalView.Links.cs`)
- Added `NativeTerminal.ModeWin32Input` (`32`), `ModeModifyOtherKeys2` (`64`), and `ModeMouseShiftCapture` (`128`).
- Implemented `win32-input-mode` encoding for both `KeyDown` and `KeyUp` (`_input.KeyUp += InputKeyUp`) plus `SendNamedKey`, mapping WinUI `VirtualKey`, hardware scan codes, `dwControlKeyState` (`LEFT_ALT=0x0002`, `LEFT_CTRL=0x0008`, `SHIFT=0x0010`, `ENHANCED_KEY=0x0100`), non-mutating `ToUnicode` (`wFlags=0x04`) character translation, and IME/AltGr/dead-key synthetic Unicode pairs via `CommitInput`. Falls back cleanly to existing xterm/Kitty encoding whenever mode 9001 is off.
- Wired `ModeMouseShiftCapture` (`XTSHIFTESCAPE`) into `PointerPressed` so Shift+click forwards to mouse-tracking TUIs when requested and preserves local selection bypass otherwise.
- Fixed plain-URL hit-testing in `TerminalView.Links.cs` (`UrlInRow` + `UrlAt` with `charToStartColumn` / `charToEndColumn`): row reconstruction appends complete cell text, skips wide-character spacers (`Width == 0`), and maps every UTF-16 code unit back to its cell's start and end terminal columns so surrogate pairs, combining marks, ZWJ sequences, and wide glyphs no longer misalign or truncate URLs.

## 4. Next Steps

### Phase 1: Full Upstream `ghostty` Fork Sync (`7874946dd` -> `vt-1.1.0`)
1. In `ghostty/`, branch off the currently pinned commit `7874946dd` (not off fork `main`, per `AGENTS.md` and `docs/ghostty-fork.md`).
2. Merge or rebase onto upstream `ghostty-org/ghostty` `vt-1.1.0`, re-verifying all 14 fork patch groups (display link restart, resize stale-frame replay, OSC 99 assembly, mode 2031, copy-mode selection C API, `macos-background-from-layer`, occluded-surface throttle, offscreen renderer realization, session introspection/revival + PTY tee, OSC 7501 apprt action, responsibility disclaim, embedder spawn hook, NFD Hangul, libxev write backpressure).
3. Rebuild `GhosttyKit.xcframework` with `-Doptimize=ReleaseFast`, update `docs/ghostty-fork.md` with the new base SHA and conflict notes, and push the fork branch to `origin` **before** committing the updated `ghostty` submodule pointer in the parent repo.

### Phase 2: Phased Migration of `core/crates/programa-terminal/` to `ghostty-vt-static.lib`
1. **Artifact pipeline:** Add a Windows x64 Zig build step in CI to emit `ghostty-vt-static.lib` + C headers from the synced `ghostty` fork alongside existing macOS `GhosttyKit.xcframework` builds.
2. **ABI-preserving adapter:** Implement a `ghostty-vt` backend behind the existing `programa_terminal_*` C ABI (`core/TERMINAL_ABI.md`) so WinUI 3 (`TerminalView.cs`) keeps its snapshot/event/input contract unchanged during cutover.
3. **Parity validation:** Verify ConPTY throughput, grapheme/hyperlink resize and scrollback behavior, copy mode, OSC 7501/133/22/52/777, `win32-input-mode`, `modifyOtherKeys` state 2, and `XTSHIFTESCAPE` across Windows CI tests.
4. **Cleanup:** Retire `core/vendor/alacritty_terminal` and remove the redundant CSI/OSC side-scanner in `program_status.rs` / `vt_modes.rs` once `libghostty-vt` owns those states natively on both macOS and Windows.
