# Codebase, Footprint & Companion Audit — 2026-12-08 (`main @ be05f1f1`)

**Verdict:** **NEEDS TARGETED CLEANUP** — Core typing, resize coalescing, Metal renderer reclamation, and port scanning are well-engineered and clean. The highest-leverage wins are: (1) eliminating permanent idle timers/wakeups and main-thread JSON serialization loops, (2) deleting ~1.6 MB of dead bundle assets + an obsolete Xcode Dock tile plugin target (~8 MB runtime CGImage), and (3) fixing 5 concrete reliability/latency bottlenecks in the iPhone companion app before expanding its functionality.

---

## Summary Table

| ID | Severity | Area | One-line issue | Location | Status |
|---|---|---|---|---|---|
| H1 | HIGH | Runtime / Idle CPU | `AgentScreenDetectionEngine` runs a permanent 750ms `Thread.sleep` loop with zero leeway and periodic `DispatchQueue.main.sync` reads across hidden workspaces | [AgentScreenDetectionEngine.swift:34](file:///Users/frz/Developer/@darkroom/programa/Sources/AgentScreenDetectionEngine.swift#L34-L126) | CONFIRMED |
| H2 | HIGH | Runtime / Main Thread | `SessionAutosaveCoordinator` fires every 8s on `.main` while idle, building the full snapshot, JSON-encoding (`.sortedKeys`), and SHA-256 hashing on the main thread | [SessionAutosaveCoordinator.swift:104](file:///Users/frz/Developer/@darkroom/programa/Sources/SessionAutosaveCoordinator.swift#L104-L225) | CONFIRMED |
| H3 | HIGH | Runtime / Companion | `GlobalChatController` never prunes `history.messages` (hits unrecoverable 32 MiB cliff) and JSON-encodes + atomically replaces `history.json` synchronously on `@MainActor` | [GlobalChatController.swift:39](file:///Users/frz/Developer/@darkroom/programa/Sources/GlobalChatController.swift#L39-L40), [:1229](file:///Users/frz/Developer/@darkroom/programa/Sources/GlobalChatController.swift#L1229-L1308) | CONFIRMED |
| H4 | HIGH | Companion / Latency | 1-QUIC-connection-per-RPC serializes every Live Terminal keystroke through a full relay QUIC handshake (up to 40.4s head-of-line stall on one lost packet) | [CompanionClient.swift:92](file:///Users/frz/Developer/@darkroom/programa/ios/Programa/CompanionClient.swift#L92-L168), [MobileChatHost.swift:220](file:///Users/frz/Developer/@darkroom/programa/Sources/MobileChatHost.swift#L220-L248) | CONFIRMED |
| H5 | HIGH | Companion / Reliability | Cold-launch `.list` failure permanently strands push streaming (`supportsPush`) and Live Terminal (`supportsLiveTerminal`) for the entire iOS session | [CompanionStore.swift:42](file:///Users/frz/Developer/@darkroom/programa/ios/Programa/CompanionStore.swift#L42-L49), [ProgramaApp.swift:216](file:///Users/frz/Developer/@darkroom/programa/ios/Programa/ProgramaApp.swift#L216-L223) | CONFIRMED |
| M1 | MEDIUM | Bundle / Runtime RAM | Dead `ProgramaDockTilePlugin` target + byte-identical `AppIconLight`/`AppIconDark` (528 KB) + no-op `AppIconAppearanceObserver` (~8 MB CGImage + Release Login Item) | [AppIconDockTilePlugin.swift:1](file:///Users/frz/Developer/@darkroom/programa/Sources/AppIconDockTilePlugin.swift#L1-L100), [ProgramaApp.swift:1721](file:///Users/frz/Developer/@darkroom/programa/Sources/ProgramaApp.swift#L1721-L1745) | CONFIRMED |
| M2 | MEDIUM | Bundle Footprint | 1.03 MB (22%) of dead JS/WASM chunks shipped in `Resources/review-diff-viewer/` (`pierre-highlights.mjs` 756 KB + 8 unused `@pierre/theme` chunks 273 KB) | [vite.config.mjs:81](file:///Users/frz/Developer/@darkroom/programa/webviews/review-diff/vite.config.mjs#L81-L99) | CONFIRMED |
| M3 | MEDIUM | Bundle / Correctness | `Resources/ghostty/themes/` duplicates 452 upstream Ghostty themes (~1.85 MB on disk) and silently overwrites 11 newer upstream themes with stale snapshots | [project.pbxproj:1229](file:///Users/frz/Developer/@darkroom/programa/GhosttyTabs.xcodeproj/project.pbxproj#L1229) | CONFIRMED |
| M4 | MEDIUM | Hot Path / Scroll | `WindowPaneChromePortalRegistry` registers app-global `object: nil` `boundsDidChange`/`frameDidChange` observers per window, scanning descriptors on every 120Hz scroll frame | [WindowPaneChromePortal.swift:165](file:///Users/frz/Developer/@darkroom/programa/Sources/WindowPaneChromePortal.swift#L165-L176) | CONFIRMED |
| M5 | MEDIUM | Hot Path / Ghostty IO | `GhosttyApp` uses `DispatchQueue.main.sync` (`performOnMain`) for terminal-output-driven `RING_BELL` and `DESKTOP_NOTIFICATION`, stalling Ghostty's IO thread | [GhosttyApp.swift:1929](file:///Users/frz/Developer/@darkroom/programa/Sources/GhosttyApp.swift#L1929-L1936), [:2047](file:///Users/frz/Developer/@darkroom/programa/Sources/GhosttyApp.swift#L2047-L2084) | CONFIRMED |
| M6 | MEDIUM | Companion / Network | `TerminalPreview` keeps polling `.terminal` (new QUIC conn every 2s) while `LiveTerminalView` or `GlobalChatDiffView` is pushed on top | [GlobalChatScreen.swift:2013](file:///Users/frz/Developer/@darkroom/programa/MobileChat/GlobalChatScreen.swift#L2013-L2022) | CONFIRMED |
| M7 | MEDIUM | Companion / Main Thread | `MobileChatPush` 5s sweep builds & `.sortedKeys`-encodes both `.list` and `.global(.snapshot)` on `@MainActor`, then discards and re-encodes on change | [MobileChatPush.swift:191](file:///Users/frz/Developer/@darkroom/programa/Sources/MobileChatPush.swift#L191-L241) | CONFIRMED |
| M8 | MEDIUM | Runtime / Idle Wakeups | `TabManager` per-window 5s/30s git timers and 30s agent PID sweep wake `.main` even while app is inactive; `RendererRealizationController` (20s) and `SessionWALStore` (5s) run forever when idle | [TabManager+GitMetadataPolling.swift:14](file:///Users/frz/Developer/@darkroom/programa/Sources/TabManager+GitMetadataPolling.swift#L14-L65), [RendererRealization.swift:71](file:///Users/frz/Developer/@darkroom/programa/Sources/RendererRealization.swift#L71-L84), [SessionWALStore.swift:1635](file:///Users/frz/Developer/@darkroom/programa/Sources/SessionWALStore.swift#L1635-L1651) | CONFIRMED |
| M9 | MEDIUM | Runtime / Idle Wakeups | `LeftoverProcessReaper` runs a 10s full-system PID scan (`proc_listallpids` + `responsibility_get_pid_responsible_for_pid`) whenever any agent is alive (`SHORTCUT:`) | [LeftoverProcessReaper.swift:75](file:///Users/frz/Developer/@darkroom/programa/Sources/LeftoverProcessReaper.swift#L75-L191) | CONFIRMED |
| M10 | MEDIUM | Companion / Windows Rust | `core/crates/programa-companion` leaks `shared.pending` entry when `CONNECTION_DEADLINE` (20s) fires during `receiver.await` | [lib.rs:229](file:///Users/frz/Developer/@darkroom/programa/core/crates/programa-companion/src/lib.rs#L229-L248) | CONFIRMED |
| L1 | LOW | Runtime / Memory | `TerminalNotificationStore.lastNotificationDateByCooldownKey` stores per-surface UUID keys and is never pruned on close or `clearAll()` | [TerminalNotificationStore.swift:173](file:///Users/frz/Developer/@darkroom/programa/Sources/TerminalNotificationStore.swift#L173) | CONFIRMED |
| L2 | LOW | Runtime / Subprocess | `ProviderUsageWarningMonitor` polls `claude`/`codex`/Antigravity CLIs every 5m while idle, using 10ms `Task.sleep` loops to await process exit | [ProviderUsageWarning.swift:120](file:///Users/frz/Developer/@darkroom/programa/Sources/ProviderUsageWarning.swift#L120-L176), [ClaudeQuotaMonitor.swift:224](file:///Users/frz/Developer/@darkroom/programa/Sources/ClaudeQuotaMonitor.swift#L224-L280) | CONFIRMED |
| L3 | LOW | Codebase Lean / SHORTCUT | `GhosttyNSView+ResizeCoalescing` waits 120ms on Bonsplit divider release even though `vendor/bonsplit` already has `onGeometryChange` drag-end edge | [GhosttyNSView+ResizeCoalescing.swift:15](file:///Users/frz/Developer/@darkroom/programa/Sources/GhosttyNSView+ResizeCoalescing.swift#L15-L20), [BonsplitView.swift:47](file:///Users/frz/Developer/@darkroom/programa/vendor/bonsplit/Sources/Bonsplit/Public/BonsplitView.swift#L47-L50) | CONFIRMED |
| L4 | LOW | Codebase Lean | Fragmented `AgentRPCDispatcher.swift` (splits 15 `agent.*` methods across two files), unused `import TOML` in `CLI+Hooks.swift:4`, stale comments in `MermaidDiagramView.swift:24` and `TerminalController.swift:1734` | [AgentRPCDispatcher.swift:1](file:///Users/frz/Developer/@darkroom/programa/Sources/AgentRPCDispatcher.swift#L1-L32), [CLI+Hooks.swift:4](file:///Users/frz/Developer/@darkroom/programa/CLI/CLI+Hooks.swift#L4) | CONFIRMED |

---

## Code-Judo Opportunities (Delete Complexity, Don't Rearrange It)

1. **Delete `ProgramaDockTilePlugin` + `AppIconAppearanceObserver` + `AppIconLight`/`AppIconDark` (M1):** Manual icon override was already removed (`AppDelegate.swift:4939-4945`). Removing the entire dead plugin target, `NSDockTilePlugIn` plist entry, Debug strip script, KVO observer, and duplicate PNGs deletes ~160 LOC, 528 KB of assets, a Login Item registration, and an ~8 MB runtime CGImage allocation.
2. **Event-driven idle timers (H1, H2, M8):** Replace the permanent polling loops in `AgentScreenDetectionEngine` (750ms `Thread.sleep`), `SessionAutosaveCoordinator` (8s main-thread encode/hash), `RendererRealizationController` (20s), and `SessionWALStore` (5s) with dirty-flag / demand-armed `DispatchSourceTimer`s that disarm completely when idle.
3. **Stub dead chunks in `review-diff-viewer` & drop 463 redundant Ghostty themes (M2, M3):** Removes **~1.25 MB raw / ~2.88 MB on-disk** from the app bundle and stops overwriting 11 newer upstream Ghostty themes.
4. **Multiplex Companion RPCs & carry capabilities on `GlobalChatSnapshot` (H4, H5, M6):** Keeping one authenticated QUIC connection (or bidirectional Live Terminal stream) eliminates 40s keystroke stalls and relay handshakes; putting `supportsPush`, `supportsLiveTerminal`, and `allowsTerminalControl` directly on `GlobalChatSnapshot` fixes cold-launch stranded polling and unlocks honest read-only Live Terminal UI in ~15 lines.

---

## Companion App — Functional Gaps & Improvement Roadmap

After the reliability/transport fixes (H3, H4, H5, M6, M7), the highest-value functional improvements for the iPhone companion are:

1. **Workspace & Surface Browser in Global Chat:** `GlobalChatSnapshot.workspaces` already sends every workspace and terminal surface, yet the UI only surfaces waiting prompts / ready PRs in `GlobalChatNeedsYou`. Adding a compact Workspaces drawer/sheet lets users jump into any running/idle terminal, inspect its diff, or open its Live Terminal directly.
2. **Honest Read-Only Live Terminal (`allowsTerminalControl`):** `MobileChatCompanionView.swift:154-161` advertises `supportsLiveTerminal = true` even when "Allow Typing in Terminals" is off (default), so every keypress fails with a generic error. Expose `allowsTerminalControl` so `LiveTerminalView` shows a clean read-only banner + hint to toggle the Mac setting.
3. **Live Terminal Ergonomics:** `columns`/`rows` are sent over the wire (`LiveTerminalWire.swift:17-20`) but unused; output is plain uncolored text with no cursor indicator or phone-width wrapping. Adding ANSI color/cursor rendering and optional soft-wrap makes the phone terminal genuinely usable.
4. **Actionable APNs Push & Error UX:** Wire lock-screen Allow/Deny notification actions (`APNsAlert.category` is already plumbed in `APNsClient.swift:19,58-61`), document/expose push relay or settings, and stop collapsing `.refused(.unauthorized)` (revoked phone) into `.failure(.disabled)` in `CompanionStore.swift:270-280` (show an inline "Pair Again" action).
5. **Retire or Unify Legacy `ConversationView.swift`:** 530 LOC in `ios/Programa/ConversationView.swift` duplicates bubbles, typing indicator, composer, and polling loops from `GlobalChatScreen.swift`.

---

## Unmeasured Performance Hypotheses (Not Graded — Need Live Profiling)

1. **SwiftUI `@Published` fan-out across hidden `WorkspaceContentView`s:** `Workspace.swift` has 33 `@Published` properties and inactive workspaces stay mounted in a `ZStack` (`WorkspaceContentView.swift:49`). Measure with Instruments SwiftUI View Body profiler during active telemetry + 5s git polling across 10+ workspaces.
2. **Per-call `ISO8601DateFormatter()` allocations:** Present in `GlobalChatController.swift:774,1504`, `TerminalController+Snapshot.swift:13`, `TerminalController+Layout.swift:109`, `TerminalController+Ports.swift:30`, `TerminalController+Surface.swift:766`, `GhosttyApp.swift:667`. Measure under sustained v2 socket polling before optimizing.

---

## Considered & Rejected (Verified Sound)

- **Typing hot path:** `GhosttyTerminalView+Keyboard.swift:928-962` uses `requestRedrawAfterInput()`; `WindowSwizzles.swift:105-107` skips hit-test on keyboard events; `WindowTerminalHostView` caches divider rects.
- **Metal/IOSurface reclamation:** `RendererRealization.swift:11-55` and `TerminalSurface.swift:2525-2558` release hidden Metal swap chains after 30s (0s on memory pressure) keeping at most 1 warm.
- **`PortScanner` (`PortScanner.swift:193-260`):** Coalesces kicks (200ms), cancels timer when empty, skips scans when occluded.
- **Socket telemetry & output subscriptions:** Off-main parse/coalesce in `TerminalController+Telemetry.swift`; 100ms output poll loop starts lazily and cancels on last disconnect.
- **Companion wire caps:** `GlobalChatController.visibleMessages` (100 msgs / 56 KiB), `GlobalChatCards` (40 / 64 KiB), `GlobalChatDiffBuilder.fit` (200 KiB), and `liveScreen` (48 KiB) all stay safely under the 256 KiB wire cap.
- **`swift-markdown-ui`, `swift-toml`, `Resources/mermaid.min.js`, `ThemeThumbnail*`:** All actively used with justified roles (`mermaid.min.js` at 3.34 MB is the largest single asset, worth subsetting only if bundle size becomes a target).
- **Orphaned Swift files / dead code:** 0 orphaned Swift files across `Sources/` (280), `CLI/` (46), `CLI-MCP/` (21); 0 single-occurrence private functions in the 11 largest Swift files; all 6 UITest harness files (3,692 lines) are `#if DEBUG`-only.
