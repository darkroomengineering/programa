# Changelog

All notable changes to Programa are documented here. Each entry says what people using Programa will notice: what they can do now, or what stopped going wrong. How it works inside goes in the pull request.

Programa is a fork of [cmux](https://github.com/manaflow-ai/cmux); for history prior to the fork, see the upstream changelog.

## [Unreleased]

### Fixed
- **Editing an agent's approval on your PC keeps the phone out of it (Windows).** When the agent reports the same approval again while you are typing at it, the phone still waits for you. Once you answer with Return or Escape, the phone stops offering it. At a Codex approval, use Allow on the phone's card; Enter no longer accepts whichever option is highlighted.
- **Ultra pauses at password prompts on the Mac.** When a terminal asks for a password or reports a sign-in, Ultra's terminal tools stop reading and typing there. Finish the prompt on your Mac, then ask Ultra to continue.
- **Long phone chats keep working on Windows.** When the conversation with your PC reaches the storage limit, Programa drops the oldest messages instead of refusing every new one. A reply that could not be saved stays in the chat and is saved as soon as the disk allows it.

## [0.18.0] - 2026-12-29

### Added
- **Waiting for You:** When an agent stops for your approval, Notifications lists what it wants to do, with Approve, Request Changes and Hold right there. The one that has waited longest is first. If your feedback could not reach the agent, the row tells you instead of disappearing.
- **Keep a mission's workspaces together in the sidebar:** Workspaces can sit indented under the one that leads the mission. Closing the lead workspace leaves the others open, and groups come back after a relaunch. To group one yourself, run `programa workspace-parent --workspace <id> --parent <id>`; `--clear` takes it out again.
- **See why a mission is waiting:** The mission line in the sidebar has an icon and a color when it waits for a worker slot, waits for you, or is blocked.
- **Watch a terminal live on your iPhone (beta, off by default):** Turn on "Live stream (beta)" in the iPhone app's Settings and a terminal updates while it runs instead of a screen at a time, in both Reader and Raw. While a password prompt is open on your Mac, the phone still shows the lock. The switch appears only when your Mac offers the stream, which no released Mac version does yet.
- **Answer a stopped agent's notice from the keyboard (macOS):** When an agent stops unexpectedly, "Dismiss Stopped Agent Notice" in the command palette closes the notice over its terminal without typing anything. "Resume Agent Session" now works from the notice too, and opens a new terminal if the whole pane was killed.

### Changed
- **Long terminal sessions use less memory on Windows.** Reconnecting to a busy shell keeps the same amount of recent output.
- **Failed checks show as failed in approval requests:** When an agent says a check passed but its command failed, the request shows the check as failed. An agent can no longer send you a request with a title or summary too long to read.
- **Approve commands that name a file from your phone (iPhone, Android, Mac and Windows):** A Claude Code approval now shows the whole command, paths and long names included, so you can tap Allow, and the card no longer cuts off a command you can allow. Emails and most keys stay hidden, now for Codex too, and a command with something hidden has no Allow. Approval notifications show `<path>` in place of paths. On Windows, the phone never offered Allow before. Update both apps to get this.
- **Comment on a diff from the phone without opening Review (macOS and Windows):** A comment you add on the phone is now kept when the Review panel isn't open on your computer, and nothing opens. Send Review and Ask to Fix use it, and the panel shows it when you open Review for that terminal. Comments survive a restart on a Mac and go away when you close the terminal. They stay with the repository or worktree they were made in: if the terminal moves to another one they wait there until it comes back. If Review is set to open When Agents Ask Too, a phone comment still opens it.

### Fixed
- **Large chats reopen on your Mac.** When a conversation reaches the storage limit, Programa keeps the newest messages and protects unanswered turns and unsaved replies.
- **Removing a worktree on Windows ends its discarded shells.** A terminal waiting in Reopen Tab could keep the folder in use after its workspace closed.
- **Password prompts stay on your Mac (iPhone, Android and Mac):** While a terminal on your Mac waits for a password, such as the one `sudo` asks for, your phone no longer shows that terminal or types into it. Type the password on your Mac: the iPhone then shows the terminal again by itself, and on Android you tap Check Again. There is no lock inside an `ssh` session, `tmux` or a container, or when a program draws its own password field. Update the Mac and iPhone apps to get this.
- **The Provider Usage popover shows its whole list (macOS):** It grows to fit your providers and Fleet instead of cutting off the last lines, and scrolls when the list is taller than your screen.
- **The keyboard's Send key sends your reply (iPhone):** Tapping Send on the keyboard in a workspace's reply field now sends the text to the terminal. It used to add an empty line and send nothing.
- **Acting on a diff from the phone stays in its folder (iPhone, Mac and Windows):** If a terminal moves to another repository or worktree while its diff is open on your iPhone, commenting, sending the review, asking for a fix and reverting now say the diff changed and do nothing. They used to act on the folder the terminal had moved to.
- **Removing a phone clears it right away (iPhone, Mac and Windows):** When you choose Remove Access or Turn Off on your computer, the iPhone now clears the workspaces, prompts, diffs and alerts it was showing and says it no longer has access. It used to keep showing them as if the computer were out of reach. The computer also stops staying awake for that phone at once. Update both apps to get this.
- **Allow (Enter) on the phone waits while you type at the computer (macOS and Windows):** When the phone answers an approval from the terminal view, it no longer sends Return into text someone is typing at that prompt. On Windows, Allow, Deny and picking an option now wait too. The phone says the prompt changed, nothing is sent, and the prompt stays open.
- **Picking an option on the phone answers the agent (macOS):** Choosing a numbered option for a question an agent asked now reaches the agent; the Mac refused it in every pane because it did not recognize the agent's own terminal. The same check stood in the way of phone replies to a waiting agent, follow-ups Ultra sends to an agent, and resuming an agent after a usage limit.
- **Reviews remember the run attempt you chose (macOS):** Load the same run in a review's Run Inspector after restarting Programa and it still shows the attempt you picked.
- **Settings keeps a usable size (macOS):** The Settings window no longer shrinks until its content is unreadable.
- **Screen readers read a workspace's status lines (Windows):** Narrator now reads a sidebar row's description and its status lines, such as a mission's progress, not only the title and the agent's state.
- **The command palette fits short windows (macOS):** The last results are no longer cut off below the window's edge, and VoiceOver finds the rows under the pointer.
- **Trusted folders work from the keyboard (macOS):** Pressing Tab to the trusted folders list in Settings > Automation scrolls it into view and shows it has focus. Control-Tab now leaves the list instead of switching tabs in the window behind.
- **Color buttons show keyboard focus (macOS):** The color buttons in Settings > Appearance now show a ring when you reach them with Tab.
- **Choose a theme from the keyboard (macOS):** Each theme in Settings and first-run setup is one Tab stop, and the selected theme shows when it has focus.

## [0.17.0] - 2026-12-17

### Added
- **Fleet status in the Usage popover (macOS):** When Fleet is configured on your Mac, opening Provider Usage also shows live GPU boxes, slot utilization, throughput, hourly rate, warm stopped boxes, queue activity, and scope readiness on demand.

### Changed
- **Automatic Engine quota sync without the separate modal (macOS):** Removed the standalone Engine recommendation sidebar button and sheet so provider usage keeps syncing automatically in the background without extra chrome.

### Fixed
- **Settings expandable rows work across the whole label (macOS):** Clicking anywhere on an expandable Settings header (such as Advanced Setup or Fallback Tint) now opens and closes it, and expanded items no longer clip or crowd the row header.

## [0.16.0] - 2026-12-16

### Added
- **AVIF, JPEG XL, ICO and SVG files open in the asset panel on macOS and Windows:** Cmd-click (Ctrl-click on Windows), `programa open` and the `asset_open` MCP tool now open them beside the terminal instead of handing them to another app. SVGs show at their own size and stay sharp when you zoom in. On Windows, if AVIF or JPEG XL won't decode, the panel names the Microsoft Store extension to install.
- **See what a 3D model left out:** When the viewer skips part of a model, such as textures it can't decode or point and line shapes, an orange button in the model toolbar lists what was skipped.
- **Waiting Browsee chats from the signed status feed (macOS):** Programa reads chat status from Browsee's signed local feed, so chats you shared with Programa that are waiting on you show in Notifications. Clicking one focuses that exact request in Browsee without answering or approving it, and the row clears when the chat is withdrawn or Browsee disconnects.

### Changed
- **3D viewer in Japanese:** The model viewer's buttons and error messages are translated, and corrupt 3MF files get a specific error message for each kind of damage.
- **Agents know about `programa open`:** The agent skill docs tell agents to open images, models and Markdown files for you with `programa open` or the `asset_open` MCP tool.

## [0.15.0] - 2026-12-16

### Added
- **Images and 3D models open inside Programa on macOS and Windows:** Cmd-click (Ctrl-click on Windows) a png, jpg, heic, heif, gif, webp, tiff or bmp path in the terminal, follow a link to one in a Markdown panel, or run `programa open <file>`, and it opens in an asset panel beside the terminal instead of the system's default app. Images fit the panel by default, with a 1:1 mode, pinch and ⌘-scroll zoom, and panning. Markdown paths open the Markdown panel, and a new General setting sends these files back to the default app. Agents can open files with the `asset_open` MCP tool.
- **Better glTF and GLB models:** The 3D view now loads textures and PBR materials, lights models with a studio environment and frames them by size. Broken or oversized files fail with a clear error instead of hanging the panel.
- **Engine mission progress from the CLI:** `programa mission` shows an Engine mission's progress, worker capacity and next step from a local snapshot, and `programa mission-status --workspace <id>` shows it in one chosen workspace's sidebar on macOS and Windows.
- **Account-checked Engine launches:** Confirming an Engine recommendation now rechecks the selected accounts and the target workspace on macOS and Windows before the director starts.
- **Every pending review in one place:** Notifications list every review waiting on you and reopen the exact diff it was about.
- **Waiting Browsee chats in Notifications:** A Browsee chat waiting on your approval, answer or sign-in can show as a single Notifications item that opens the chat.
- **Shared task board survives restarts:** Agents can claim a task only once everything it depends on has succeeded. After a restart, finished tasks keep their result and in-progress tasks come back unclaimed and marked interrupted.

### Changed
- **Settings and access review polish:** Clearer settings headings and search results on macOS, stale and expired recommendations told apart, and Windows navigation that fits compact windows.

### Fixed
- **Catppuccin themes in prebuilt Mac builds:** The four Catppuccin themes stay available when the prebuilt framework lacks Ghostty's generated theme files.
- **Command palette rows match their commands:** Filtered results no longer show labels from the wrong command.
- **Structured mission errors on Windows:** `programa mission --json` returns a JSON error when a snapshot can't be read.

## [0.14.0] - 2026-12-14

### Added
- **Workspaces-first companion app on iPhone, Android, macOS, and Windows:** Manage both open workspaces and brand-new ones from your phone. Browse workspaces with live status, branch, pull request, and port badges, stream live terminals with an inline expandable keyboard bar, inspect and revert changes, stop listening ports, ship pull requests, start new agent or terminal workspaces, or clone a GitHub repository straight into a new workspace. Phone access settings are now simplified into three clear levels — View Workspaces, Control Workspaces, and optional Global Chat.
- **Live Engine recommendations and one-click split launch:** Opening Engine recommendations from Usage on macOS now checks your active workspace directly against your local Engine setup instead of asking you to browse for a saved file, shows why models and accounts are selected or blocked, and lets you confirm a seat and open it in a split with one click. Windows now matches macOS recommendation warnings and confirmation behavior.
- **Git-backed Workspace Blueprints:** Save repeatable workspace recipes — layout, worktree, branch, initial command, or coding agent — in your repository or personal config and launch them with one tap from desktop, the CLI, or your phone.
- **Automatic CI failure alerts in Workspace Attention:** Failing pull request checks now surface concise, scrubbed failure summaries in Workspace Attention with a one-tap action to send the failure straight to a waiting coding agent when it is safe to do so.
- **Structured milestone approval gates:** Coding agents can pause at a milestone with attached verification results and diff summaries so you can approve and proceed, request changes with a note, or hold from desktop or your phone.
- **Shared agent board integration with offline fallback:** Connect shared multi-agent tasks to Darky's board while keeping standalone local tasks working offline.

### Fixed
- **Pending attention cards and scheduled resumes survive restarts:** Unresolved companion cards and scheduled usage-limit resumes are now restored automatically after restarts or app updates while keeping private workspaces off disk.
- **No more hung provider usage checks on Windows:** Timed-out provider startup probes on Windows now cancel promptly when their deadline expires instead of waiting indefinitely.
- **Safer custom agent detection scaffolding:** Generating a custom agent detection config from the CLI now preserves seeded screen-recognition patterns and ambiguous process rules.

## [0.13.0] - 2026-12-14

### Added
- **Native Review, Markdown, and Mermaid panels on macOS and Windows:** Code reviews, Markdown documents, and Mermaid diagrams now render natively instead of inside embedded browser views, cutting memory usage and helper processes while keeping the workspace responsive.
- **Richer native code review and document reading:** Switch between Unified and side-by-side Split diffs with syntax highlighting, word-level change highlights, and inline file editing in Review. Markdown documents now load local images, render full GitHub-flavored Markdown (tables, footnotes, callouts, task lists, and syntax-highlighted code blocks with quick copy), and draw flowcharts with subgraphs, sequence diagrams with notes and frames, and state, class, and entity-relationship diagrams natively with zoom and copy controls.
- **Shortcuts, Spotlight, and Windows command-line discovery:** Search and open workspaces or trigger common actions from macOS Shortcuts and Spotlight (as well as iOS Shortcuts), and launch Programa directly from any Windows terminal with `programa`.

### Fixed
- **Cleaner "New since" scrollback marker:** Refined the "New since" divider and floating catch-up pill visuals so returning to unread terminal output feels lighter and easier to scan.
- **Phone access paused after a crash on Windows:** If Programa exits unexpectedly on Windows while a phone is paired, remote phone access now pauses automatically until you review and re-enable it, matching macOS.

## [0.12.0] - 2026-12-13

### Added
- **Nine more recognized coding agents on macOS and Windows:** Terminals running Amp, Cline, Droid, Goose, Grok, Kiro, Letta, Pi, and Qwen Code now automatically show their badge and live activity state (along with an Aider monogram badge), while short or ambiguous command names wait for screen confirmation before matching.
- **Unified Settings and explicit phone permissions:** Settings now uses one consistent layout across macOS and Windows. After pairing your phone, you choose what access it has, and granting a paired phone browser-control access through Browsee requires its own separate opt-in.
- **Saved Engine recommendation viewer:** Open a saved Engine recommendation report from Usage on macOS or Windows to inspect the recommended model and account, see why other choices are blocked, and watch freshness and expiration warnings update as time passes.
- **Verified checkpoint recaps and retriable tasks:** Resuming a role from a saved recap verifies the pinned snapshot before reading it, and creating local Ultron tasks can be retried safely without creating duplicates.
- **Verified companion app links on Windows:** Selecting a companion app in Windows Settings verifies the installed app before opening its access settings.

### Fixed
- **Phone access paused after a crash until reviewed:** If Programa exits unexpectedly while a phone is paired, remote phone access pauses automatically until you review and re-enable it on your Mac.
- **Safer Review undo:** Undoing an agent turn never overwrites changes you saved in the meantime, records only the files actually reverted, and restores deleted files reliably.
- **Interrupted-agent banner clears when an agent returns:** On both macOS and Windows, the interruption banner disappears as soon as a live agent resumes reporting activity, even without hook events.
- **Tracked jobs stay accurate across exits and tab moves:** On both macOS and Windows, background jobs end promptly when their wrapper process exits and stay tracked when you move panes or tabs.
- **Focus and typing stability:** Rapid split-pane creation keeps focus on the newly opened pane, typing an answer to an agent question holds incoming writes so your reply isn't clobbered, and helper approvals no longer read as the main agent's own question.
- **Windows Provider Usage and bracketed paste parity:** Claude stays visible in the Windows Provider Usage panel with your plan badge and clear signed-out or waiting states, and multi-line bracketed pastes send clean single line breaks into coding agents.
- **Cleaner sidebar, drag, and session recovery:** Restoring saved workspaces keeps folder hierarchy consistent, canceling or finishing a tab drag resets cleanly, cleared session holds cannot be revived by older saved writes, and shared task claims release automatically when their terminal closes.

## [0.11.0] - 2026-12-11

### Added
- **Scrollback landmark rail and "New since" catch-up marker:** Overflowing terminals now show a quiet right-edge landmark rail marking prompts, finished or failed commands, and agent transitions (working, waiting for input, done, or failed) with a hover preview lens. When output arrives while you are away from a terminal, a "New since" divider and floating catch-up pill mark where you left off. Jump between landmarks with `Cmd+Up` / `Cmd+Down` or jump straight to your catch-up marker with `Shift+Cmd+J`.
- **Automatic cleanup of agent-held resources:** Browser tab leases, live event subscriptions, and other per-seat resources are now automatically released when an agent finishes, fails, is put to sleep, or its pane or workspace closes, preventing stale leases and leftover watchers.

### Fixed
- **Dark-terminal top bar in Light Mode:** Removed the white strip behind the top toolbar when macOS is in Light Mode with dark terminals, extending your terminal background cleanly to the top edge and softly fading in a subtle frosted blur when you hover over the top bar.
- **No more hung OpenAI usage checks:** Timed-out or malformed OpenAI usage probes now cancel immediately and clean up their background helper process instead of hanging indefinitely.

## [0.10.0] - 2026-12-11

### Added
- **Working iPhone & Android companion out of the box:** Pairing a phone now turns on Mobile Remote Control automatically and picks up your open Git repositories so you can see workspaces, stream live terminal output, filter by Live Digest status, inspect full proof receipts, read full versioned recaps or compare any two versions, and launch tasks right away. The Android app now connects directly to your Mac over live peer-to-peer networking with full terminal, Ultron, and diff parity.
- **Live Digest, direct `@workspace` routing, and `/reroute`:** See at a glance what needs your input, what agents are working on, and what pull requests are ready to review. Mention `@workspace` to message a workspace directly, ask for `status` or `/digest` for an instant summary, or run `/reroute @workspace` to redirect your last message.
- **Unified Needs-You decision queue and resolved history:** Answer waiting permission prompts, agent questions, follow-up cards, usage-limit resume offers, and ready pull requests inline from one collapsible queue on iPhone and Android, and review past decisions in a persistent Resolved tab.
- **Proof receipts for agent turns and digests:** Attach build, test, Browsee, or accessibility check results (`pass`, `fail`, or `cannot_tell`) to agent turns and live digests on macOS, iPhone, and Android so unverified "done" claims surface clearly instead of silently turning green.
- **Versioned recaps and artifacts (`v1.md`, `v2.md`, …):** Publish and compare versioned recaps from the CLI (`programa recap publish`, `versions`, and `diff`), and read full versions or compare any two versions directly from your phone.
- **Stable Ultron sessions with `SOUL.md` and `BODY.md` memory:** Keep your personal rules and voice read-only in `~/.config/programa/SOUL.md` while Ultron saves compact living notes to `~/.config/programa/BODY.md`, searches skills, docs, and older notes on demand, and lets you inspect or update memory with `programa ultron memory`.
- **Automatic idle agent cleanup with seamless resume:** Long-idle agents in background panes are gently put to sleep to free memory without showing a crash warning, then automatically resume their session when you return.
- **Permission tiers and automatic MCP setup across coding CLIs:** Start the MCP server with `--tier` (`observe`, `collaborate`, or `full`) to scope allowed tools by role. `programa setup` now registers Programa's MCP server (and Browsee's when installed) across Claude Code, Codex CLI, Antigravity, Cursor, Windsurf, OpenCode, and Gemini CLI, with `programa doctor --json` reporting registration health.
- **Per-turn checkpoint timeline in Review:** Browse every saved turn checkpoint with file deltas, token and timing stats, and one-click revert to any earlier turn.
- **Side-by-side Race comparison panel:** Open parallel `programa race` comparisons from the Command Palette ("Open Race Comparison"), `programa race open`, or `programa race compare --open` to inspect commits, diff stats, and usage side by side, jump into Review, and pick a winner.

### Fixed
- **Mobile companion reliability and Ultron safety:** Fixed the blank loading spinner after pairing a phone, made tapping a push notification jump directly to the waiting workspace, unlocked changing your primary repository without turning off Mobile Access, scoped Ultron's built-in MCP tools to collaborative permissions by default, and stopped read-only turns from referencing unavailable tools.
- **Claude stays visible in the sidebar Provider Usage monitor:** Claude no longer disappears after an hour of idle time while its 5-hour or weekly usage window is still active, now shows your Claude plan badge, and surfaces a clear message when Claude Code is signed out or waiting for its first turn instead of silently vanishing.
- **Consistent `Cmd+V` pasting across Codex, Claude Code, and Antigravity:** Multi-line pastes normalize line endings cleanly and stay fast for plain text, clipboard images attach natively across all three coding agents (while keeping automatic temp-image paths in normal shells and editors), and modern terminal apps can read rich clipboard formats directly.
- **Smoother multi-line pasting and terminal stability:** Updated the built-in terminal engine to the latest Ghostty release (fixing rare resize/scroll crashes and unsafe links) and coalesced bracketed pastes so multi-line pastes do not submit early in coding agents.
- **Faster Claude and Antigravity usage timeout recovery:** Timed-out usage status checks now cancel immediately instead of waiting for background processes to exit on their own.
- **Windows keyboard and link improvements:** Added full Windows keyboard support (including key-up events) for modern shells and editors, fixed URL clicking on lines containing emoji or complex characters, and blocked unsafe terminal links across macOS and Windows.

## [0.9.0] - 2026-12-09

### Added
- **Native Metal 3D Model & Print Review Panel (`programa model open` / `model_open` MCP):** Open `.glb`, `.gltf`, `.stl` (binary & ASCII), `.obj`, `.3mf`, and `.usdz` files in a live-reloading split pane rendered natively on Metal (`SCNView`) with mm bounding-box dimensions, triangle count, volume (`cm³`), 256×256 mm build-plate grid, wireframe toggle, camera presets, camera-preserving hot-reload, and "Send to Agent" note + snapshot delivery.
- **Programa Rigs & MCP-Equipped Lead Operator (Ultron v2):** Explicit seat/task states (`working | waiting_for_human | blocked | done | failed`), durable local SQLite task queue (`ultron-tasks.sqlite`), metadata-only activity hooks, loopback SSE event stream (`GET /events` + `GET /health`), and shared 9-key `EventEnvelope` over `watch-events --envelope [--format sse]`.
- **Cross-App Darkroom Interop:** `programa doctor --json`, `programa context [--json]`, `programa --app-link-status` (`DarkroomAppLinkVersion: 1`), `programa ultron enqueue/dispatch` + `programa://dispatch` + `programa://settings/<section>` deep links, Browsee `runtime.json` + per-seat tab lease bridge, and Backbone Shared Brain context-pack bridge.
- **Global Hotkey Dropdown Terminal, Focus Follows Mouse, Named Workspace Sessions, and GitHub/Linear Issue → Worktree Workspace.**
- **Android Companion App & Mobile App Links:** Native Kotlin/Compose Android companion app (`android/`) with Google Play Internal Testing + `rolling` APK workflow, plus direct iPhone TestFlight and Android download links in Settings > Integrations.

### Changed
- **Darkroom macOS Suite Normalization:** Standardized `28×28 pt` toolbar/pane control hit targets (`20 pt` for dense tab-close buttons), unified `titlebarSeparatorStyle = .none` without competing 1pt titlebar hairlines in Liquid Glass mode, collapsing macOS System Settings hero header in Settings, and Apple HIG menu/ellipsis (`…`) normalization across menus, sidebar, and overlays.
- **Zero-Config Companion Auto-Connect:** Socket automation defaults to Password mode with an automatically generated `0600` 256-bit `socket-control-password` on first launch, and "Share Programa agent status with Mesinyer" is enabled by default.
- **Occlusion & Memory-Pressure Hygiene:** `RendererRealizationController` and `TabManager+GitMetadataPolling` pause/shed hidden warm Metal swap chains and background polling on hide, occlusion, sleep, and system memory pressure with 25% timer leeway.

### Fixed
- **Light/Dark Mode 2031 Theme Sync:** Reloads the Ghostty theme and OSC 11 background before emitting Mode 2031 color-scheme notifications, and broadcasts updates to all visible and hidden terminal surfaces so running TUIs (`agy`, Claude Code, Codex) update live without restarting.

## [0.8.0] - 2026-12-08

### Added
- The iPhone companion now opens to Mission Control (Workspaces & Agents) alongside a dedicated Ultron assistant tab. From Mission Control you can see every open workspace and terminal surface, approve waiting prompts or ready PRs in one tap, jump directly into Live Terminal or Changes, and launch new worktree agent workspaces with `+ New Task` without waiting on an LLM turn.
- Settings > Integrations > iPhone Companion now uses a single "Enable iPhone Remote Control" switch to grant workspace viewing, Ultron chat, terminal typing, and direct task launch together.
- The Provider Usage popover also shows your Antigravity limits. It runs `agy -p /usage` in the background and lists each model group's Weekly and 5h windows, for example "Gemini · Weekly". It appears once `agy` (1.1.11 or later) is installed and signed in, and usage warnings cover it too. See `docs/workspace-interface.md`.
- An agent without a bundled logo shows the icon of the Mac app it runs from in its tab and sidebar row, for example an agent running inside an editor app, instead of the terminal symbol. Programa finds the app from the agent's process, and from a short list of known apps for the agents that report no process. If no app is found, the terminal symbol stays.
- Antigravity (`agy`) is a known agent. A terminal running it shows the Antigravity logo in its tab and sidebar row, instead of the terminal symbol, for as long as `agy` runs. Antigravity shows no Working or Needs input status yet.
- An agent manifest's `recognize.process_names` now works: a terminal whose foreground command matches one gets that agent's logo and an idle state until the command exits, even when the screen never shows a known banner. A hook-reported agent still wins. See `docs/agent-detection-manifests.md`.
- `programa browsee install-mcp` registers browsee with Claude Code and Codex, so an agent in a Programa pane can open, read and click browsee tabs. Each pane's agent gets its own browsee session and sees only the tabs it opened, and when browsee is closed it starts in the background. It needs "Let other apps control my tabs" on in browsee. `File > Install browsee MCP…` runs it too. See `docs/browsee.md`.
- A terminal pane's header has an Open Review button that opens the Review panel for that terminal's changes, the same as the Open Review shortcut.
- Each file in the Review panel's uncommitted diff has an Edit button that lets you edit the file right in the diff. Save (or ⌘S) writes it to disk and Cancel discards the changes. If the file changed on disk while you were editing, Save refuses and asks you to edit again. Deleted, binary and very large files have no Edit button.

### Removed
- `programa aside` and `File > Install Aside Browser MCP…` are gone; `programa browsee install-mcp` takes their place. Servers it registered stay in your agent config until you remove them: `claude mcp remove --scope user aside`, `claude mcp remove --scope user aside-devtools`, `codex mcp remove aside`, `codex mcp remove aside-devtools`, and the `programa` entry under `mcp.servers` in `~/.aside/u/<account>/settings.json`.

### Changed
- The OpenAI credit balance in the Provider Usage popover is grouped and rounded to two decimals, such as "7,599.80 credits", instead of the raw number with ten decimals.
- iPhone alerts for agents that need you now wait up to five seconds and go out together. When several agents ask a question or want approval at once, you get one alert, "3 agents are waiting for you.", instead of one each. A prompt you answer at the Mac during that time sends no alert. A single prompt still alerts with its question or tool, a few seconds later. The limits on how often alerts go out are unchanged. See `docs/iphone-companion.md`.
- The Review panel no longer opens on its own. Agents were opening it whenever a diff was ready, often with nothing in it. Now only you open it: the pane header button, the sidebar link, the command palette or the Open Review Panel shortcut. `programa review open`, event routes and the phone are refused with a `disabled` error that says why. A new setting, Review Panel Opens (`app.reviewPanel`), changes this: `never` turns the panel off, and `agentsToo` lets agents open it again, but not when there is nothing to review (`review.open` then answers `"opened": false`). Panels you already have stay. The phone can no longer add a diff comment to a terminal that has no Review panel open, unless the setting is `agentsToo`. Test scripts that call `review.open` need `defaults write <bundle id> reviewPanel -string agentsToo`.
- Plain `claude` in a Programa terminal now starts with Claude Code agent teams on, the same as `programa claude-teams`, so teammates open as Programa panes. A `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS` you set yourself, including `0`, is left alone, and so is `claude` inside your own tmux or screen. Turn it off in Settings > Agents > Claude Agent Teams (`automation.claudeTeamsByDefault`). `programa claude-teams` still works and always turns teams on.
- Each terminal now keeps at most 10 MB of scrollback instead of Ghostty's 50 MB, so many long-running panes use far less memory. A `scrollback-limit-bytes` in your Ghostty config still wins. See `docs/troubleshooting.md`.

### Fixed
- Faster perceived responsiveness and lower idle CPU/footprint: tooltips appear after 350ms by default, Command Palette caches IDE/CLI availability and avoids ScrollView teardown per keystroke, hidden popovers skip offscreen layout work, Provider Usage shares its cache across windows, idle background timers disarm when inactive or caught up, and iPhone companion RPCs reuse pooled QUIC connections.
- Heavy output in one or more terminals can no longer stall typing and clicks in the rest of the app. Programa now handles terminal messages in short batches and returns to your input between them.
- `clear` and Cmd+K no longer push the current prompt into the scrollback you just cleared.
- Widening a window no longer crashes the app when the terminal holds multi-codepoint characters such as emoji sequences.
- Fixed memory leaks on shutdown and when a terminal closed with messages still queued, and a crash in crash-reporter setup.
- Pressing a key no longer redraws the terminal a second time, which also keeps scrollback compression from restarting on every keystroke.
- A wide character no longer shifts a prompt click one cell too far, and a working directory you can enter but not list no longer fails to start a shell.
- Color emoji and other color glyphs blend correctly on Metal, and a program streaming image chunks can no longer grow memory past the image storage limit.
- A restored terminal that stays quiet, or sits in a tab you never open, keeps its scrollback across the next relaunch or crash instead of coming back blank.
- Holding the right or middle mouse button and moving now reaches programs that read the mouse, so a tmux right-click menu follows the pointer and selects on release.
- `macos-option-as-alt = left` or `right` now treats only that Option key as Alt. Before, Programa could not tell the two keys apart, so `left` applied to both keys and `right` to neither.
- The pointer follows what the terminal asks for: a hand over a link, and the shape a program sets with OSC 22. Otherwise it is an I-beam.
- Text printed into a terminal can no longer pose as an agent's status and release an event route's `send` or `prompt` text. Programa gives each terminal a secret that its agent hooks put in their status reports, and only a report carrying it counts as the agent. A report without it, such as Claude Code's own status, still drives the sidebar as before, while routes follow the agent's hooks. See `docs/program-status.md`.
- Text printed into a terminal can no longer lift the refusal that protects an agent's permission or sign-in prompt, so a script can no longer press keys into the dialog after a faked status. Besides a key you press and `--answer-prompt`, it now lifts on the agent's hooks, its signed status, or the shell reporting it is back at its prompt, never on a status report printed without Programa's secret. Screen detection lifts only a prompt it detected itself. For a program that prints its own status without Programa's secret, or an agent inside plain SSH, the refusal now lasts until you answer the prompt at the keyboard or a script passes `--answer-prompt`. See `docs/socket-api.md`.
- Event routes of kind `run` and `review` fire only when the agent's state comes from Programa's agent hooks or a status report signed with the terminal's secret. Text printed into a terminal could claim an agent went idle and point a `run` at a directory of its choosing; such a state now counts the match, fires nothing and sets the route's last error to `refused: ...`. `notify` routes fire as before. Agents known only through screen detection, programs that print unsigned status, and hooked agents inside plain SSH stop firing `run` and `review` routes; a program can sign its reports with `PROGRAMA_STATUS_TOKEN` to keep them. See `docs/programa-json.md`.
- Claude Code's "Needs input" badge stays up while its permission dialog shows. A tool hook that ran late could flip the pane back to Working, lift the refusal that protects the dialog and clear its notification. Now only the hook that runs after a tool finishes or fails ends the stop. After you deny a tool, "Needs input" stays until that agent finishes another tool, you send your next prompt or Claude ends its turn. See `docs/program-status.md`.
- A tool that a parallel Claude Code helper finishes while another agent's permission dialog is up no longer flips the tab back to Working, reopens the dialog to `programa send` and routes, or clears its notification. The stop ends once every agent that asked for permission has moved on to its next tool. With a Claude Code older than 2.1.32, or hooks you installed with `programa claude install-integration` before this release, any finished tool still ends it; rerun the install to fix that. See `docs/program-status.md`.
- Printing a terminal reset, a shell prompt mark or an unsigned status clear no longer wipes what an agent's hooks last reported. The sidebar falls back to the hooks' state instead of clearing, and event routes keep waiting on the agent instead of dropping held text. See `docs/program-status.md`.
- A script waiting for an agent to go idle (`surface.wait` with `agent_state: "idle"`, or `agent.prompt`) keeps waiting while the agent shows a prompt you have not answered. Text printed during a permission prompt could claim the agent was idle and send the script's next prompt straight into the dialog. The wait now ends once you answer the prompt, Esc included, or the agent reports it moved on. See `docs/socket-api.md`.

## [0.7.0] - 2026-11-11

### Added
- The main window has a real macOS toolbar with the sidebar toggle, notifications and new tab buttons. It stays in full screen, and toolbar tooltips name each button's shortcut.
- The sidebar is a system sidebar. macOS draws its divider and collapse animation, and the width you drag it to is remembered per window across relaunches. It can be at most a third of the window.
- Scripts and other agents can no longer answer an agent's permission or sign-in prompt for you. While a pane shows one, `programa send`, `send-key`, `prompt-agent`, `handoff` and the matching socket and MCP calls send nothing and fail with `agent_awaiting_approval`. Questions and idle prompts are not affected. Pressing a key at the prompt lifts the refusal, `--answer-prompt` (`answer_prompt` over the socket) sends anyway, and Settings > Agents > Protect Approval Prompts (`automation.protectApprovalPrompts`) turns it off. See `docs/socket-api.md`.

### Fixed
- Force quitting an app you started from a terminal, such as a test browser, no longer kills other terminals. Each terminal now runs as its own launchd job, so a force quit only reaches the app and the terminal it came from. Terminals that were already open before you update stay exposed until you restart them.
- When an agent pane's shell dies, Programa keeps the workspace and types `claude --resume` back into a fresh shell, pinned or not. Unpinned workspaces used to close and lose the session.
- `workspace_create` with an `initial_command` such as `claude --resume <id>` runs the command in your login shell, so it finds `claude` on your PATH and the workspace stays open.
- Debug and smoke builds stop their session escrow helper after 30 minutes with no app connected, instead of leaving it running.
- Sending review comments no longer pastes them into an agent's permission or sign-in prompt. The Send to agent button and `programa review send` (`review.send_comments`) now send nothing while that prompt shows, keep your comments, and say to answer the prompt first.

## [0.6.0] - 2026-11-07

### Added
- A Storage button in the sidebar footer opens a popover with your free disk space, the worktrees Programa can remove, Xcode, Android and package manager caches, and how much disk each open workspace uses with its biggest build folders. Each Clean button shows what it would remove and removes nothing until you confirm. See `docs/workspace-interface.md`.
- `programa storage scan` lists every git worktree and developer cache with its size and the reason it would be kept, and `programa storage clean` removes merged worktrees and the caches their tools rebuild on their own. `--xcode`, `--android` and `--packages` limit a run to one kind of cache and `--dry-run` shows what would go. The `storage.scan` and `storage.clean` socket methods do the same.
- Every 6 hours Programa removes worktrees under `~/.programa/worktrees` whose branch is merged and that went unused for 24 hours, along with Xcode DerivedData, Gradle and package manager caches unused for 14 days and unavailable simulators. It keeps any worktree with uncommitted changes, an ignored `.env` file, an open workspace or a process running inside it. Turn it off with `worktrees.autoRemoveMerged` and `storage.autoCleanCaches`.
- When free space on your home volume drops below 20 GB, Programa sends one notification that opens the Storage popover. Change the threshold with `storage.lowDiskWarningGB`, or set it to 0 to turn the warning off.
- On macOS 26 each pane card has a header with split right, split down, zoom and close buttons that act on that pane, plus a new tab button when the pane has one tab. In a narrow pane the buttons drop out one at a time, and close always stays.
- Drag a tab out of the window and release it to open it in a new window, with its shell and scrollback intact. Press Escape during the drag to cancel.
- The "N helpers running" line on a sidebar row opens a popover with that workspace's helpers: Claude Code subagents, OSC 7501 child records and helpers reported over the socket. Each row shows the helper's state, task, run time and final report; copy the report or open it in a markdown pane beside the terminal. Finished helpers stay listed until you press Clear. See `docs/workspace-interface.md`.
- Programs that report OSC 7501 child records get one helper per child in that popover, with a progress bar, and a notification when a child needs your input on a pane you are not looking at.
- `programa resume` restarts the last Claude Code, Codex or OpenCode session that ended in a pane by typing its resume command into the pane's shell. After a restart, Resume Agent Session in the command palette does the same.
- Programa saves the files of a pane's git repository each time an agent starts a turn there. "Revert Files to Before Last Turn" in the review panel puts them back, and "Undo File Revert" reverses that. The agent's conversation is not rewound.
- When an agent turn changes files, the sidebar row shows how many changed, with a Review link that opens the review panel. Nothing opens on its own.
- Claude Code sessions in a Programa pane get the `programa-mcp` server and a short prompt pointing at the `programa` skill with no setup, and `programa codex install-integration` registers the server with Codex. See `docs/mcp-server.md`.
- An app connected to the socket can show the macOS banner for agent questions itself, so you get one banner per question instead of two. The new `notification.claim_banners` method holds Programa's own banner only while that app stays connected; the notification list, sidebar and Dock badge keep updating, and the banner comes back by itself when the app quits.
- `programa usage` shows how many tokens each Claude Code and Codex session used, grouped by workspace, read from the agents' own transcripts. It shows no cost, because the transcripts don't record one per session. See `docs/agent-usage.md`.
- Start work from a GitHub issue: `programa worktree create --from-issue 42` reads the issue with `gh`, names the branch after it and opens the worktree as a workspace. Add `--agent claude` (or `codex`, `opencode`) to start that agent on the issue right away.
- The review panel shows whether the workspace's pull request is ready to merge: its state, which checks are failing or still running, how many review conversations are unresolved, and whether merge conflicts or a missing review block it, with a link to the PR. It reads from the GitHub CLI (`gh`) when the panel opens or you press its refresh button.
- `programa opencode install-integration` registers the `programa-mcp` server in OpenCode's global `opencode.json`, so OpenCode agents get the Programa MCP tools. It leaves a customized entry and JSONC configs alone, and is untested against a live OpenCode.
- The `programa-mcp` server has `surface_send_paste` and `agent_needs_input` tools, so an agent can hand text to another pane without pressing Return and ask the user a blocking question without shelling out to `programa rpc`.
- Scripts can reply to a terminal prompt without the risk of it landing on a newer prompt: the new `surface.send_if_unchanged` socket method sends text and keys only while the screen still matches the `fingerprint` that `surface.read_text` now returns. `programa watch-events --needs-input` prints only agents waiting for the user.
- Paste another pane's recent output into the current pane's prompt as context, without submitting it, so you can keep typing. Use "Paste Context From Pane…" in the command palette or `programa handoff --from <pane>`; the new `surface.send_paste` socket method pastes text without pressing Return.
- Programs can report their status to Programa with the OSC 7501 Program Status Protocol. The sidebar shows working, blocked, done and error, an unfocused terminal gets a notification when a program finishes, fails or needs input, and `surface.list`, `system.tree` and `surface.wait` (`program_state`) expose it without ever returning the message text. Programa's own agent hooks emit it too, and it outranks hook and screen-detected state. See `docs/program-status.md`.
- A ports button in the sidebar footer shows what is listening on a port in each workspace, plus dev servers left running after their terminal closed, with Open, Copy URL, Reveal and Stop. `programa list-ports` and `programa stop-port` and the `ports.list` and `ports.stop` socket methods do the same from the command line.
- New `agent.needs_input` socket method reports a surface as blocked on the user and posts its notification in one call, instead of three separate calls that could fail independently.
- New `surface.resolve_tty` socket method finds the terminal surface for a tty without changing focus. `agent.spawn` returns the new terminal's `pane_id` and `pane_ref`, and `agent.detection.list` reports manifests it rejected in a `rejected` list.
- Tab colors and the Tab Color menu in the glass tab bar; pane tabs show their color as a tinted background.
- `programa wait-surface --agent-state <idle|working|blocked|any_change>` waits for the agent in a surface to reach a state.
- On Windows, pasting text with line breaks or control characters into a program that has not turned on bracketed paste (cmd.exe, PowerShell) asks first, with a preview.
- `programa aside install-mcp` also registers Programa in Aside's own MCP settings, so Aside can start agents in Programa panes and read their results. `uninstall-mcp` removes it and `programa aside status` shows it. See `docs/aside-browser.md`.

### Changed
- The terminal engine is updated to Ghostty's libghostty-vt 1.0 release (Zig 0.17 to build from source). Program status (OSC 7501) and kitty notifications (OSC 99) now use Ghostty's own parsers.
- Sidebar rows start with the running agent's icon, or a terminal symbol, and show one status line under the title, with the agent's state as a colored pill and how long ago the status changed on the right. Hover a row for a ••• button that opens its right-click menu. The directory line is hidden when it is `~` or repeats the title, and the selected row is a raised white pill while the window is active.
- The sidebar toggle, notifications bell and new workspace button sit right after the window's traffic lights.
- The sidebar slides in and out when you toggle it, and fades instead when Reduce Motion is on.
- The diagnostics log keeps weeks of history instead of about a day and a half, because it no longer records routine socket connections that open and close within a second.
- A workspace with a single tab hides its tab bar, along with the new-tab and split buttons, and leaves an empty strip in its place so the window can still be dragged from the top. A glass + button in that strip's right corner opens a new tab. The bar comes back when the pane gets a second tab or the workspace is split, so every split pane keeps its close and new-tab buttons.
- A focused terminal that has nothing new to show uses about half as much CPU. It stops waking up on every screen refresh after a quarter second of quiet and starts again on the next change.
- Only one copy of Programa runs at a time: launching a second copy brings the running app forward and exits.
- Closing a window with its red button or Close Window asks first when any of its workspaces has a running process, with the same confirmation as closing the last workspace. The socket method `window.close` still closes without asking.
- Splitting a pane or opening a pane from the socket or CLI no longer moves focus; only explicit focus commands do.
- Opening another app from a web page or a terminal link asks first, per link scheme. Your earlier "Always allow" choices for opening external apps are reset: the setting now stores one `bundleId|scheme` entry per choice, and bare bundle ids are ignored.
- Every trusted `programa.json` asks for approval once more after updating. Trust is now recorded per config file, and the dialog says so when a config was trusted before that change.
- `programa claude`, `codex` and `opencode` `install-integration` run without a terminal now need `--yes`.
- The CLI no longer connects to a dev, staging or tagged app's socket on its own. Point it at one with `--socket` or `PROGRAMA_SOCKET_PATH`.
- With `clipboard-write = ask` in your config, the prompt before an OSC 52 clipboard write shows a preview of the text, and "Always allow until this terminal closes" stops it for that terminal.
- Socket errors are consistent: a reference that does not resolve returns `not_found` (a malformed one stays `invalid_params`), splitting a workspace that already has four panes returns `limit_reached` before anything is created, and closing a window's last workspace returns `invalid_state`.
- `surface.send_text` and `agent.prompt` report `"queued": true` when the text waits for a terminal that is not attached yet. `surface.wait` resolves with `"outcome": "closed"` when its surface closes and caps `timeout_ms` at one hour.
- A workspace's `agent_state` counts only helpers that are still running; finished helpers are counted in the new `helper_outcomes` field of `workspace.list` and `system.tree`.
- Password mode closes a connection after five failed `auth.login` attempts and compares the password in constant time.
- Agent hooks fail open: outside Programa, or when the app is not reachable, they answer the agent normally and let it continue. The Codex installer keeps everything it writes to `config.toml` inside one `# BEGIN programa` block.
- Agent integration installers exit with a non-zero status when they fail.
- CLI commands accept `--flag=value` as well as `--flag value`.
- The tmux shim's `resize-pane` counts terminal cells, `capture-pane` shows the visible screen, and `send-keys` supports named keys.
- The Rust core is no longer part of the macOS app; it serves the Windows app only.
- Each workspace row now shows one agent indicator (Needs input, Working, or Idle) instead of the badge, status row, and notification text sometimes disagreeing with each other. It dims and shows "(stale)" after ten minutes with no update from the agent, and only clears when the agent itself reports it's resumed, not just from opening the workspace.
- `programa themes` lists and sets themes without the interactive picker, and the app no longer bundles a second copy of the ghostty command-line tool (about 6 MB smaller). Unknown theme names suggest close matches.

### Removed
- The Agent Overview window, replaced by the sidebar helpers popover. See `docs/removed/agent-overview-window.md`.
- The built-in browser, its panes, the `browser.*` socket methods and the matching CLI and MCP tools. Links open in your default browser. See `docs/removed/built-in-browser.md`.
- The library-validation and unsigned-executable-memory entitlements.
- The `programa codex install-hooks` and `uninstall-hooks` legacy aliases. Use `programa codex install-integration` and `uninstall-integration`.
- The `programa omo`, `omx` and `omc` wrappers for oh-my-openagent, Oh My Codex and Oh My Claude Code. The `programa claude`, `codex` and `opencode` integrations are unchanged. See `docs/removed/omo-omx-omc-wrappers.md` to restore them.

### Fixed
- When Claude Code is killed, its tab stays open with a banner offering Resume or Close, and processes the session left running are stopped.
- `programa resume` skips a Claude session that ended before its first prompt, since there is nothing to reopen.
- After a program is killed, the next prompt resets mouse reporting and the alternate screen, so the terminal stops acting as if the program were still running.
- Closing a split no longer flashes the empty panel view for a frame.
- The usage popover in the sidebar footer shows Claude's usage when Claude Code has written only one of its two rate limit windows. The Claude section was hidden in that case, so only OpenAI showed.
- Force quitting an app you launched from a pane no longer quits Programa and every pane with it. Panes no longer share Programa's privacy permissions, so macOS asks the first time a pane reads Desktop, Documents or Downloads.
- Pressing Esc to interrupt Claude Code no longer leaves its pane showing Working for good. Claude Code 2.1.295 and later reports its own status, so Programa's hooks stop writing it on top.
- A shell that survives a restart keeps updating its pane: its prompt state, folder, branch and ports reach the restored pane, so `programa resume` works there without `--force`. Before, the shell kept reporting to the pane id from before the restart.
- `programa handoff` pastes into a pane whose terminal has not started yet instead of failing.
- `programa aside install-mcp --with-devtools` connects `aside-devtools` to Aside wherever its remote debugging is listening, read from Aside's `DevToolsActivePort`, and `programa aside status` reports that endpoint. Both assumed port 9223, which Aside does not use. Turn on remote debugging in Aside at `chrome://inspect/#remote-debugging`.
- `programa race --agent opencode` now hands OpenCode the prompt with `--prompt`. OpenCode read the bare argument as a project path, so the prompt never arrived.
- With dozens of tabs in a pane, each tab keeps a width that shows its title instead of shrinking to one letter. The tab bar scrolls with a regular mouse wheel and keeps the selected tab in view.
- Renaming a tab, or a program changing its title, updates the tab bar right away.
- Launching a second build of Programa no longer cuts the running app's command line tool and agent hooks off. The new copy used to delete the running app's socket and take it over.
- Dragging the sidebar edge resizes the sidebar again instead of moving the whole window.
- The Window menu's Fill, Center, Move & Resize, Full Screen Tile and Move to Display items, and their shortcuts, work again. The main window had been marked not movable, which makes macOS disable all of them.
- The notifications popover now opens in minimal mode, the default layout. Show Notifications (⌘I), the sidebar bell and the menu bar icon's Show Notifications did nothing there.
- Port chips in the sidebar now show up again for terminals restored after relaunching Programa. The restored terminals kept their running shell, but port scanning never learned about them.
- A window closed with the red button no longer comes back on the next launch. Since 0.5.0 a closed window was kept alive for Dock reopen and then saved and restored like a visible one, so every restart opened an extra window of stale workspaces. Closed windows now stay closed across a relaunch and their shells are ended at startup.
- The agent status badge in a sidebar row stays readable in a narrow sidebar; the tab title is cut short instead. While the badge shows, a spinner character at the start of a program-set title (such as Claude Code's "◐" or "✳") is hidden, since the badge already shows the state.

## [0.5.0] - 2026-09-16

### Removed
- SSH remote workspaces and the `programa ssh` command. The remote daemon, its release assets, and the browser proxy routing that went with it are gone; workspaces are local only. See `docs/removed/ssh-remote-workspaces.md`.
- The mobile bridge and the iOS companion app, including the Phone tab in Settings and the iroh transport that shipped inside the app.
- The browser data import wizard, browser extensions, and the React Grab overlay. Design Mode stays and is reachable through the browser automation API.
- AppleScript support, the inline VS Code panel, and custom notification sound files. The system sound picker and the plain "Open in VS Code" menu item remain.
- Every removal is recorded under `docs/removed/`, with the commit to restore from and what we learned while it was in the app.

### Added
- Agent Overview is available from the command palette and an optional configurable shortcut, with name search and All, Needs input, and Failed filters.
- Notifications now include unread filtering, read/unread actions, subtitles, and expandable messages.
- Agent Overview now gives one place to see every Programa workspace, worktree, helper, and terminal. Claude helpers appear and finish automatically; terminal output stays hidden until requested. Users can open terminals, send messages, stop work, review changes, and copy output. New helpers open as nested workspaces in the same folder, or use a separate Git worktree only when they explicitly need one.
- A local Git workspace can now become a persistent worktree folder from its right-click menu. Worktree workspaces created from that menu nest beneath it, can be collapsed, and restore in the same hierarchy without changing or deleting their Git branches.
- Workspace colors are now remembered by local folder and automatically reused when that folder opens in a new workspace.
- New setting, off by default: open a browser split beside the terminal whenever a new agent workspace is created (⌘⇧C, `programa` helper agents, and `race`). Also `automation.openBrowserWithAgentSplits` in settings.json.
- Programa now runs natively on Windows (WinUI 3), sharing workspace, tab, split, and session semantics with the macOS app through a new Rust core. It's a preview: the download is unsigned (no Windows publisher-signing certificate yet), and interactive validation on real Windows hardware (pointer, IME, theme, accessibility) is still pending. Every rolling release now carries both `programa-macos.dmg` and `programa-windows.exe`.
- A shared Rust workspace core (`core/`) now carries the `programad` daemon — PTYs, a session write-ahead log, and socket-based state handoff — as groundwork for a single process that owns sessions across platforms. The daemon can hold the same workspace/pane/surface state the macOS app already keeps in-process, over its own socket. Nothing in the shipping macOS app talks to it yet (#345).
- The socket API's v2 method list now lives in one machine-readable contract; the Swift command catalog, CLI method names, and a typed Python test client are generated from it, and CI fails on any drift between them instead of surfacing it at runtime (#338).
- Claude Code, Codex, and OpenCode hooks now report normalized agent lifecycle events (session start/exit, turn start/complete/abort, permission requests, input requests, item progress) through one `agent.event` method, feeding the same sidebar working/blocked/idle state Programa already showed (#340).

### Changed
- The Windows download is 90 MB instead of 221 MB: the single-file bundle is compressed, only English and Japanese resources ship, and the native libraries are built size-optimized and stripped. Startup-critical terminal code keeps full optimization (#348).
- Removed unused UI helpers, speculative agent lookup state, impossible internal worktree outcomes, and orphan SSH fixtures. Development setup reuses the existing Zig validation; E2E and Depot workflows reuse the checksum-verified GhosttyKit downloader, and Depot preserves failing test exit codes.
- Tagged development builds automatically retain the current build and two recent inactive builds, preserving running apps and concurrent builds during cleanup.
- The releases page now holds one entry, the rolling release. Candidates stay private drafts (one kept for rollback) and milestone tags no longer publish a separate release (#349).
- Added `ProgramaCore`, one seam between the app and git-metadata probes, port scanning, session snapshots, and agent activity. Today's code sits behind it unchanged; later, an out-of-process core can replace it without scattering remote/local branches through the workspace model. Behavior is unchanged (#339).
- The release pipeline now builds, verifies, and publishes the macOS and Windows builds together from one rolling GitHub release, with matching build-specific archives kept for rollback.
- README now leads with what Programa actually is against tmux and cmux, with a refreshed hero screenshot (#343).

### Fixed
- Closing a window keeps its sessions available for reopening from the Dock or New Window. Explicitly closing a workspace still ends its sessions (#336).
- Failed session saves cancel quitting, and replacement instances wait for the previous instance to finish saving before restoring sessions (#336).
- Provider usage uses a compact layout with consistent remaining-capacity bars. Empty window chrome and tab strips support native dragging and the system titlebar double-click action.
- Autosave acknowledges completed disk writes, retries failures, and preserves prompt-save requests during an ongoing write. Saved sessions no longer expire solely because they remained unclaimed for an hour; fresh-shell recovery is labeled explicitly.
- Scrollback restoration tracks effective terminal colors without growing style history. Fully hidden windows can release all idle terminal graphics while retaining their sessions.
- Worktrees keep their requested workspace parent across session restore, and selected Solid Fill rows retain their workspace color rail.
- Terminals no longer break after the Mac sleeps. The session holder measured heartbeat silence on the wall clock, so any sleep longer than six seconds made it declare every terminal dead on wake and start reading the same PTYs the app was using; it now counts awake time only, and the app re-checks its sessions and redraws on wake (#351).
- Fixes from the September 11 audit: browser dialog and element-reference handling, review probes that surfaced git failures instead of empty diffs, update-check timeouts, scrollback privacy across session persistence, CLI authentication for alternate clients, hook installation edge cases, and several test harness races (#334).
- Idle CPU with an open window dropped from roughly 12 to 20 percent of a core to about 1 percent. The workspace pane overlay kept a display-rate animation timeline running for the life of every window; it now mounts one only while an attention flash is animating (#335).
- The dock icon no longer costs 32 MB of resident memory. The light and dark icon assets are declared as 512pt @2x, so AppKit decodes them at 1024 pixels instead of rasterizing a 2048 pixel copy (#335).
- Closing a workspace no longer leaves its Workspace object alive through the sidebar row's hover closure (#335).
- Windows terminal output could be lost right as a shell process exited: ConPTY output now drains through a bounded retry after the child exits instead of stopping early (#341).
- The release step that checks the Windows executable's version and identity now waits for the file to finish writing instead of racing it (#342).
- Pending review comments survive session restore and remain available for retry or copying when the source terminal cannot accept them.
- Incoming notifications no longer reset a valid keyboard selection in the Notifications page.
- Socket and typing-lag CI jobs cache the DerivedData paths they actually build into.
- Release publishing accepts the previous ten-asset candidate manifests again, so the first ship after the remote daemon removal no longer fails.
- Password-protected sockets work through MCP, and tmux wait signals have bounded ownership and lifetime.
- Session recovery now rejects oversized or structurally invalid snapshots before reconstruction, quarantines corrupt primaries, caps history scanning, elects escrow holders without unlinking live or indeterminate sockets, and terminates timed-out subprocess trees without leaving descendants or pipe readers behind.
- Browser downloads, history, review diffs, and automation state enforce bounds while data is read.
- Port settings are validated within the TCP range without trapping arithmetic, managed settings and directory trust mutations are serialized, and notification routing explicitly enters the main actor.
- CI now pins every external action by commit, builds and locates artifacts through job-specific DerivedData paths and enforces the repository's Zig 0.16.0 source of truth.
- Sparkle is updated to 2.9.6, which hardens delta-update destinations against symlinks, rejects package installation after signing validation fails, and safely moves installer archives.
- Provider usage now completes the Codex app-server handshake before reading limits, verifies Claude's current login before trusting its bounded fresh cache, hides signed-out providers, refreshes whenever its compact sidebar control opens, and sizes the popover to its visible content.
- The provider usage popover no longer reports that Claude and Codex usage could not be read: reading the Codex app server's silent stderr through `FileHandle.bytes` blocked Foundation's shared pipe reader, so both probes timed out together. A signed-out Claude CLI now hides the provider instead of showing an error, and the sidebar help and usage icons sit on a slightly wider pitch.
- Browser context-menu actions no longer crash when a Google redirect contains repeated query parameters.
- Crash recovery no longer opens a second window full of empty workspaces when only some detached terminal sessions can be reattached. The recovery window now contains only live recovered sessions and closes when none recover.
- Closing a window now tears down every timer, observer, task, panel, and workspace it owns, so closed windows cannot keep empty workspaces alive or reappear in a later session snapshot.
- The title-bar hide-sidebar button now always toggles the sidebar belonging to its own window instead of relying on whichever window was last active.
- Provider usage is now available on demand from a sidebar icon and shows every signed-in supported provider, without continuously polling while the popover is closed.
- Browser downloads now keep the completed temporary file available when moving it to the destination fails, so a finalization error cannot silently discard the download.
- An ordinary documentation-only commit on `main` can no longer strand the latest green app revision; it now starts CI and can drive the exact-tip release pipeline.
- Browser automation now reuses element references within a page, caps their count and selector bytes, bounds DOM visits and every snapshot payload field, preserves state across successful tab transfers, and finalizes failed transfers or closed tabs, workspaces, and windows exactly once.
- An unreadable browser history file no longer causes repeated disk reads on every omnibar keystroke.
- Clearing browser history now stays cleared after a temporary disk deletion failure or app termination.
- Escape now cancels in-progress terminal input for Japanese, Chinese, and Korean keyboards even while the command palette is still opening or has just closed.
- Cmd+D now confirms only the close alert in the window that received the shortcut, so another window's alert can no longer close the wrong tab or steal a split command.
- Concurrent Programa launches now use exact process identities and a durable per-target responsive state so overlapping contenders cannot force-close a healthy instance. Requests keep generation-owned cleanup, recognized stale state is pruned in bounded batches, live requesters are authenticated from running code, and an unresponsive instance can only be force-closed through a Cancel-first data-loss warning.
- Socket automation no longer hangs on split Unicode requests or unsubscribe races, and malformed telemetry can no longer crash the app or grow retained workspace state without bounds.
- Large command output no longer deadlocks the CLI or background Git checks, and stalled Git probes now time out instead of accumulating work.
- Browser favicons now have strict download and decode limits, so a hostile or broken site cannot consume unbounded memory or restore a stale icon after navigation.
- Restoring a damaged session no longer crashes when two saved panels share an ID, cancelling a system shutdown no longer leaves the next snapshot marked as a clean quit, and the configurable review shortcut works again.
- Browser automation now returns stable workspace and surface references, while obsolete native dialog state and macOS 11 compatibility branches have been removed. CI also fails clearly when a matching prebuilt GhosttyKit checksum is unavailable instead of silently compiling a different dependency from source.
- Closing a terminal tab or a workspace now actually ends the session. Anything running in it, an agent included, was being kept alive in the background after the tab disappeared: invisible, still using memory, and unable to talk back to the app. Quitting still preserves your sessions so they come back on the next launch.
- The app no longer freezes on the first launch after an update while it is restoring your terminals. Restoring a session with a long transcript could wedge the whole app: no window, no input, and force-quitting was the only way out, which lost every session you had open. Long transcripts also come back more smoothly now, instead of stalling the window until they finish.
- `programa` commands typed inside a restored terminal work again after an app update. They were being refused with "Access denied", which silently cut off any agent running in that pane until you opened a fresh one.
- Opening a second window no longer blanks the terminals in your existing window until you resize it; clicking back into the window now redraws it immediately.
- Restored terminals no longer come back garbled right after an app update: no more transcript fragments painted at the wrong column or letters swapped for digits mid-word, and no need to resize the window to fix it.
- Split-pane workspaces no longer show scattered, overlapping garbled text (the repeated corrupted spinner/"thinking" output some of you saw) when restoring a session, especially with uneven splits.
- Running agent sessions no longer get dropped to a bare shell when the app updates and relaunches; a session that's mid-handoff during that restart is now reliably reattached instead of lost, and restoring several sessions after an update no longer repeats a several-second wait for every one of them if a single handoff is stuck.
- A restart after an update no longer kills every terminal when the new app comes up faster than the background session-holder notices the old one is gone. The app now waits out that window instead of giving up, escrow sockets no longer leak into shell processes (which silently delayed that detection), and a session that falls back anyway keeps its reattach records on disk while its process is still alive instead of deleting them.

### Changed
- Provider usage now shows Claude's session and weekly limits plus OpenAI's unified ChatGPT limit, emphasizing remaining capacity, reset timing, and useful plan or credit context instead of model-specific rows.
- Application lifecycle, command-palette state, CLI and hook dispatch, and browser RPC session state now have dedicated owners, with CI line budgets preventing those entrypoints from growing back into cross-feature coordinators.
- The local diagnostics logger now keeps one file handle open between records and reopens it only after rotation, removing repeated directory checks and open/seek/close work from socket and session activity.
- Ghostty is updated to the current upstream implementation with complete Kitty graphics animation and placement support. Programa now builds the fork and helper tools with Zig 0.16.
- Background work is lighter: unchanged config reloads are ignored, idle output polling stops, duplicate update checks are gone, and update logs rotate at 1 MiB.
- Sidebar resizing now uses native macOS pointer capture, so the resize cursor and drag stay stable when crossing terminal or browser content. Command-palette, review-panel, find-field, and workspace telemetry updates also avoid unnecessary whole-window redraws.
- Hidden terminal panes now release their Metal renderer and IOSurface pool after a short idle period while keeping the shell, scrollback, and terminal state alive. Returning to the pane rebuilds its renderer before it becomes visible, so graphics memory scales with the terminals on screen instead of every workspace opened during the session.
- Terminal output subscriptions now take one bounded snapshot per surface and publish only the changed suffix, reducing main-thread work and memory churn for automation clients watching busy terminals.
- Less background churn under agent load: repeated identical progress and port reports no longer redraw workspaces, moving the mouse across a window no longer re-renders its chrome, and scrolling no longer builds debug strings that get thrown away.
- Closing a browser tab now clears its leftover automation state (scripts, dialog queues, download logs), and a browser download wait that times out no longer risks corrupting a file handle.
- The CLI now reconnects automatically instead of exiting when the app restarts (for example after an auto-update) or after an hour of inactivity; use `--no-reconnect` on `watch-events` if you want the old exit-on-disconnect behavior for scripts.
- Every auto-shipped build now carries its own version number (like 0.4.213) instead of every build showing 0.4.0, so you can tell which build you're on.
- Idle CPU use is lower: moving the mouse and checking git status for workspaces you're not looking at no longer do unnecessary background work.

### Added
- Terminal themes are now selectable in Settings with separate light and dark choices. The UI, `programa themes`, and `app.terminalTheme` in `settings.json` share one managed override and apply changes to open terminals without relaunching.
- A local diagnostics log at `~/Library/Logs/Programa/diagnostics.log` now records connection problems (like CLI socket errors) so issues can be diagnosed after the fact. It's a plain file on your machine; nothing in it is ever sent anywhere.

## [0.4.0] - 2026-08-03

### Fixed
- Restarting the app no longer garbles terminals. Restored sessions used to replay whatever escape state a killed program left behind — stuck mouse reporting flooding the prompt with `35;16;54M` noise, a layout broken until you resized the window (and for some people not even then: a shell stranded on the alternate screen, or with wrapping off, stays broken through any resize). The replay now restores the terminal's modes to sane defaults, sizes the grid before replaying instead of after, and leaves programs that genuinely survived the restart untouched.
- External monitors that wake up late no longer leave terminals with a wrong grid. The app now listens for display-configuration changes and re-applies the right scale, instead of trusting whatever screen was attached at window creation.

### Changed
- Hidden windows stop rendering. Minimizing a window, or fully covering it with another app, now tells the renderer to idle instead of drawing frames nobody can see.
- The background port scan runs at a fraction of its old cost: every 10 seconds instead of every 2, and not at all while no Programa window is visible. Prompt-triggered scans are unchanged, so port badges stay fresh while you work.
- The session-keeper process that preserves terminals across updates now cleans up after itself: it hands sessions back on relaunch, drops anything nobody reclaimed, and exits once it holds nothing — instead of accumulating forever. (If you ever saw stray `session-escrow-holder` processes in Activity Monitor, that's what this fixes.)
- Release builds are stripped and dead-code-eliminated, with debug symbols archived separately for crash symbolication — a substantially smaller download.
- Debug-only windows and controllers no longer ship in release builds at all.
- `settings.json` schema now tells the truth: removed three documented keys that nothing ever read, and fixed two browser keys whose documented names never matched what the app parses (`openTerminalLinksInProgramaBrowser`, `interceptTerminalOpenCommandInProgramaBrowser`).

### Added
- Session snapshot history: every launch now archives the previous window/workspace layout into `~/Library/Application Support/programa/session-history/` (best-effort, before anything can overwrite it), keeping the 10 newest. `programa snapshot list` shows archived snapshots (id, saved-at, clean/unclean shutdown, window/workspace/panel counts), and `programa snapshot restore [<id>|latest]` reopens one as new windows without touching anything already open. This recovers layouts previously lost to a cold boot, a forced shutdown, or a launch that skipped restore because it carried an explicit open intent. Also available over the socket as `snapshot.list`/`snapshot.restore`. Session snapshots now also record whether they were saved during an orderly quit.
- `programa worktree open --all`: opens every worktree of the resolved repo as a workspace in one call, instead of one `<path-or-branch>` at a time. Idempotent and never steals focus, same as a single `worktree open`; mutually exclusive with a positional target and with `--focus`.
- `programa race "<prompt>" [--n <count>] [--agent claude|opencode|codex] [--base <ref>] [--prefix <slug>] [--layout <name>]`: fans one prompt across N agents (default 3, max 8), each in its own isolated git worktree/workspace on branch `<prefix>/<index>` (default prefix `race`), then types the agent's launch command with the prompt into that workspace's terminal. v1 spawns the fleet only -- comparing and merging results is manual for now. Never steals focus; a failed index (branch/worktree collision) is reported and skipped without aborting the rest of the fleet.
- `programa.json` recipes: a `recipes` array alongside `commands` lets you share a library of prompt templates for your coding agent via git, reachable from the command palette. A recipe fills in any declared `{{name}}` parameters (prompted one at a time) and types the result into the focused terminal for you to review -- it never auto-submits, so you add your own instruction and press Return. Commands can now declare `parameters` too, substituted into `command` the same way. Both go through the same trust confirmation as every other `programa.json` entry, showing the fully substituted text before anything happens. See `docs/programa-json.md`.

## [0.3.0] - 2026-07-24

### Added
- Detached sessions: terminal processes now survive Programa quitting or crashing. An agent you leave running keeps going, and on the next launch the app reattaches to the live session with its scrollback intact, instead of restoring a dead transcript. Escrow of the PTY to a small detached holder keeps the child alive; reattach hands it back and resumes it live.
- Visual recaps: the markdown viewer now renders mermaid diagrams, GitHub-style callouts (NOTE/TIP/WARNING/…), and before/after code comparisons, and follows the system light/dark appearance natively. An agent can write a styled recap to `.programa/recaps/<name>.md` and open it beside the terminal with `programa recap open <name>`, so you read the important parts instead of scrolling raw output.
- Progress bars: build and install progress reported over OSC 9;4 (npm, cargo, and friends) now shows as a slim bar on the workspace, so you can see a long task moving without watching it.
- Agent diff review panel: open a panel beside an agent's terminal (`programa review open`, or the command palette) showing its worktree diff — uncommitted changes by default, or the whole branch vs a merge-base. Click a line (or shift-click a range) to attach a comment, then "Send to agent" delivers every pending comment back into that terminal's input as `path:line — comment`. Auto-refreshes when the agent finishes working; binary/huge files show as "not diffable" instead of dumping their content. Also available over the socket as `review.open/refresh/comment.add/comment.remove/comment.list/send_comments` for agents/automation.
- Native git worktree workflow: `programa worktree create <branch>` checks out a branch into its own worktree and opens it as a new workspace, placed next to its parent repo's workspace in the sidebar (with a small fork-glyph badge). `programa worktree open`/`remove`/`list` round out the lifecycle; `remove` never deletes the branch, and a dirty worktree requires an explicit `--force`. Also available over the socket as `worktree.create/open/remove/list` for agents/automation. New `worktrees.directory` setting (default `~/.programa/worktrees`) controls where new worktrees are created.
- Named layout configs: `programa layout save <name>` snapshots the current workspace's pane/split layout (geometry, working directories, browser URLs), and `programa layout apply <name>` replays it into a new or existing workspace — also reachable from the command palette as "Apply layout: <name>". `worktree create --layout <name>` applies a saved layout straight into a new worktree's workspace, with relative directories resolved against the worktree root.
- Codex integration now matches Claude Code: "Needs input" notifications, guaranteed cleanup when a session dies without a clean stop, an "Install Codex Integration…" menu item, and `programa codex install-integration` naming (the old install-hooks name still works). Also fixed duplicate desktop notifications for Codex sessions — suppression of raw terminal notifications now applies to any hook-managed agent, not just Claude Code.
- OpenCode integration: session status, "Needs input" and completion notifications now work for OpenCode too, via a small local plugin. "Install OpenCode Integration…" in the File menu (or programa opencode install-integration) shows exactly what will be written and asks first; uninstall is symmetric and never touches a file you've customized.
- File menu: "Install Claude Code Integration…" opens a terminal running `programa claude install-integration`, which shows the exact diff it wants to make to your Claude settings and asks before writing. It durably registers Programa's lifecycle hooks so the integration works from any terminal, not just inside Programa; hooks silently no-op elsewhere. Fully reversible with `programa claude uninstall-integration`; your own hooks are never touched.
- Closing a terminal is now undoable for 5 seconds: Cmd+Shift+T brings it back with its process still running — whether you closed it or an agent did. The confirmation dialog still appears when a command is actively running.
- Sidebar agent status badges (working/blocked/idle) now also work for CLIs with no installed integration — Gemini CLI, GitHub Copilot CLI, Cursor Agent, Aider — by pattern-matching what's visibly on screen against a small per-agent manifest, entirely on-device. A hooks-managed session (Claude Code, Codex, OpenCode) always takes priority: this only kicks in when nothing has reported a real status yet. New "Screen-Based Agent Detection" toggle in Settings → Automation, on by default. Manifests are user-overridable at `~/.config/programa/agent-detection/<agent>.json` for anyone who wants to tune the patterns for their own setup.

### Fixed
- The terminal no longer reserves an empty scrollbar gutter on the right when macOS "Show scroll bars" is set to Always; content uses the full width (Ghostty owns scrollback, so the AppKit scroller was doing nothing).
- The workspace color submenu no longer flickers open and closed while you hover it.
- Detached-session recovery no longer risks silently dropping output after a crash-time WAL rotation, and the session-persistence machinery no longer adds work to the render or keystroke paths.
- Socket telemetry commands no longer pay a full-application main-thread scan on every call, and concurrent socket clients can no longer observe each other's focus intent.

### Changed
- CLI target arguments no longer accept bare indexes: anywhere a command takes a window, workspace, pane, or surface, pass a UUID or short ref (workspace:2, surface:4). Indexes shift when things open or close, so agents holding one could hit the wrong target; the error now names the accepted formats. Positional options like reorder --index and browser tab ordinals are unchanged.
- New installs now start with the minimal workspace layout (theme already follows the system). Anyone who previously toggled the mode keeps their stored setting.
- CI and release policy checks now exercise executable helpers and built artifacts instead of asserting source-file text; release binaries are also checked for the expected architecture before signing.
- Debug and settings UI copy is fully localized in English and Japanese, and obsolete cmux branding and unassigned dark app-icon variants have been removed.
- Markdown panels now route full-document rendering through a renderer-neutral boundary while preserving the existing MarkdownUI appearance and macOS 14 support; relative document links and images resolve from the Markdown file's directory.
- Sparkle was upgraded to 2.9.4, with release builds now verifying the embedded framework version and its signed updater components before notarization.
- Second restructuring pass (internal, no behavior change): the remaining god files were split into per-concern files — `ContentView.swift` (7.9k → 5.8k lines), `GhosttyTerminalView.swift` (8.4k → stub, with `GhosttyApp`, `TerminalSurface`, `GhosttyNSView`, and the surface scroll view each in their own file), `Workspace.swift` (5.7k → 2.1k), and the browser Panel/View/Portal trio (13.1k → 6.1k across the three originals). The socket protocol's method list now lives in one `V2CommandCatalog` (the hand-maintained capabilities array is gone), 79 copy-pasted parameter-validation blocks collapsed onto a single helper, and per-command CLI help text moved into the command descriptor table, deleting the duplicate usage switch. Typing-latency-sensitive paths (`hitTest`, `forceRefresh`, key handling) were moved byte-for-byte, and CLI help output is byte-identical to the previous release.
- Whole-codebase restructuring pass (internal, no behavior change): the remote-daemon stack moved out of `Workspace.swift`, browser data-import out of `BrowserPanel.swift`, v2 browser automation out of `TerminalController.swift`, UI-test harnesses out of `AppDelegate.swift`, and `TabManager`/`GhosttyNSView`/`ContentView` split into per-concern files — the largest source files shrank by 3,000–5,000 lines each, cutting incremental build times. The copy-pasted v1 telemetry-handler skeleton, agent-wrapper commands (Go and Swift), and boilerplate settings accessors were each collapsed onto single shared implementations.

### Fixed
- Closing a terminal right after opening it no longer shows a spurious "close tab?" confirmation — before the shell has attached there is nothing to lose, so nothing to confirm. (ported from upstream cmux)
- High-resolution mouse wheels (Logitech free-spin and similar) no longer runaway-scroll in terminals: the 2x precise-delta boost now applies only to gesture-driven devices like trackpads and Magic Mouse. (ported from upstream cmux)
- Restored windows now find their monitor by a stable per-display identity instead of the raw display number, which macOS can silently reassign after unplugging a monitor or sleep/wake — so windows stop landing on the wrong screen or off-screen after display changes. Old saved sessions restore unchanged. (ported from upstream cmux)
- Sidebar titles for split workspaces now keep updating: the focused pane's title changes (Claude Code spinners, OSC titles) reach the sidebar even while the workspace is in the background, and switching panes re-derives the workspace title from the newly focused pane. Previously any workspace with more than one pane had its sidebar title frozen at whatever it was when the split was created.
- Shells and agent CLIs that rewrite the terminal title on every render (progress spinners, Claude Code) no longer flood the app with per-keystroke title updates — updates are coalesced to at most one per surface every 50ms, with the final title always delivered. Debug background logging also moved off the calling thread, so neither path can add typing latency anymore. (ported from upstream cmux)
- The app no longer crashes at launch on macOS 26+ when an SF Symbol is laid out before its window is visible — symbol raster sizes are now driven from an explicit frame instead of unresolved font metrics. (ported from upstream cmux)
- A terminal no longer goes blank until the next tab switch when an OSC completion notification toggles its unread ring — ring-only changes no longer rebind the terminal portal. (ported from upstream cmux)
- tmux-compat format strings now report real session/window identity: stable per-workspace session ids instead of `$0` everywhere, and only the actually-focused window claims `window_active`/`*` flags, so statuslines and scripts parsing across panes see correct state. (ported from upstream cmux)
- The bonsplit debug event log now uses non-throwing file APIs, removing a crash risk if the log file disappears mid-write. An opencode.json parse error also no longer leaks the user's home path into agent output.
- `programa.json`/`cmux.json` command configs now accept `//` and `/* */` comments and trailing commas, so a hand-edited config with a note like `// dev commands` no longer fails to load with a cryptic parse error.
- Release signing now proceeds inside-out without `--deep`, so the bundled `programa` and `ghostty` tools no longer inherit the app's camera, microphone, automation, JIT, or library-validation entitlements; the signed artifact is gated before notarization.
- Debug, Release, and Staging reload entrypoints now prepare GhosttyKit before building; Staging uses the canonical `Programa STAGING` name and `com.darkroom.programa.staging` identity.
- CI now retries only genuine SwiftPM resolution failures and always propagates XCTest failures, including deterministic failures reported as “0 unexpected.”
- CLI command lookup, help, and typed argument validation now complete before opening the app socket, so unknown or malformed invocations cannot connect or trigger focus side effects.
- CLI socket authentication now ignores symlinked, non-regular, foreign-owned, or group/world-accessible password files.
- GhosttyKit cache hits now bypass build locks, stale owners are recovered without stealing live builds, and validated frameworks publish atomically with ownership-safe cleanup.
- Rapid workspace switching and non-focus split reparenting now share one generation-checked focus owner, so delayed callbacks cannot move AppKit input back to a stale workspace or pane.
- Remote agent wrappers now avoid occupied implicit OpenCode ports, keep OMO package metadata isolated from the user's config, and use Programa-owned shim paths. The Release reload helper now locates and launches `Programa.app` after the rebrand.
- Remote-workspace localhost pages now use one browser/proxy alias contract (while accepting the legacy Programa alias), concurrent proxy connections use isolated serial executors so one stalled stream cannot block another, settings files keep applying valid sibling fields when one enum or numeric value is malformed, and browser suggestions contact only the search provider the user selected.
- JSON-RPC now rejects non-object `params` and boolean, fractional, or overflowing integer arguments instead of silently coercing them in workspace, surface, and pane operations. Session autosave change detection now derives from the exact snapshot being written, so same-count metadata and panel-title changes are not skipped.
- Port telemetry from shells and agents (`report_ports`, `clear_ports`) no longer blocks on the app's main thread, so a busy UI can't stall the socket.
- Notifications in multi-window sessions now respect which window owns the tab: the tab in front of you no longer fires an external banner, and background tabs in other windows are no longer misjudged as focused.
- Closing a pane now cleans up everything closing a single surface does — stale unread badges and leaked per-panel state are gone.
- `send`/`send_surface` now refresh the terminal after injecting text (parity with v2 `surface.send_text`), so socket-driven agents see output without a focus change.
- CI: removed a stale release guard that blocked all PRs after the first single-lane auto-ship, and fixed a startup race plus re-run churn in the typing-lag regression job.

## [0.2.0] - 2026-07-02

### Changed
- Completed the rename to **Programa** across the whole app and CLI. The command-line tool is now `programa`, and configuration lives in `~/.config/programa/` (`programa.json`, `settings.json`). Existing `~/.config/cmux` files, project-root `cmux.json`, and saved preferences are migrated automatically, so upgrading keeps your setup.

### Added
- Instant agent on a keystroke: Cmd+Shift+C opens a new workspace in your current project directory with Claude Code already launching. The shortcut is editable in Settings and settings.json, and the command is also in the command palette as "New Claude Code Workspace".
- New app icon.
- Setting to disable terminal scrollback persistence.
- Cmd+F find support in Markdown panels.
- `browser.proxy` config key for per-WebView proxy settings.

### Fixed
- Split-pane dividers are now visible on dark themes.
- Browser downloads, including those started from iframes/subframes, now save to ~/Downloads.
- VS Code serve-web port and sign-in now persist across restarts.
- VS Code sign-in popup no longer briefly shows about:blank before loading.
- Color-picker hue indicator no longer jumps while adjusting brightness.

## [0.1.0] - 2026-06-25
- First Programa release: forked from cmux and rebranded under Darkroom Engineering.
- Signed and notarized DMG distributed from the Programa repository with its own
  Sparkle auto-update feed.
