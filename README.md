<h1 align="center">Programa</h1>
<p align="center">The open source terminal for running many coding agents at once and always knowing which one needs you. Native macOS on Ghostty, native Windows on WinUI.</p>

<p align="center">
  <a href="https://github.com/darkroomengineering/programa/releases/latest/download/programa-macos.dmg">
    <img src="./docs/assets/macos-badge.png" alt="Download Programa for macOS" width="180" />
  </a>
  <a href="#windows-preview">Windows development status</a>
</p>

<p align="center">
  <a href="https://x.com/darkroomdevs"><img src="https://img.shields.io/badge/@darkroomdevs-555?logo=x" alt="X / Twitter" /></a>
  <a href="https://darkroom.engineering"><img src="https://img.shields.io/badge/darkroom.engineering-555" alt="Darkroom Engineering" /></a>
  <a href="https://github.com/darkroomengineering/programa"><img src="https://img.shields.io/github/stars/darkroomengineering/programa?style=flat&logo=github&label=stars&color=4c71f2" alt="GitHub stars" /></a>
</p>

<p align="center"><a href="https://darkroom.engineering/incubator">A sidequest by Darkroom Engineering Incubator</a></p>

<p align="center">
  <img src="./docs/assets/main-first-image.png" alt="Programa: workspace sidebar with agent status, a Claude Code session waiting for input" width="900" />
</p>

Run many coding agents in parallel and always know which one needs you.

The features below describe the macOS app. A native Windows frontend using
WinUI 3 is in development, built on a Rust shared core (`core/`) that the macOS
app does not use.
See [Windows support](#windows-preview) and the
[Windows testing guide](docs/windows-testing.md).

- **Agent status, always visible.** Every workspace shows working, blocked, or idle. Claude Code, Codex, and OpenCode report it directly; agents without hooks (Gemini CLI, Copilot CLI, Cursor Agent, Aider) get it from reading the terminal screen against patterns you can override in `~/.config/programa/agent-detection/`.
- **Notifications built for agents.** A waiting agent's pane gets a ring, its tab lights up, and ⌘⇧U jumps to the latest unread.
- **Vertical workspace sidebar.** Git branch, PR status, working directory, listening ports, and the latest notification for every workspace, at a glance.
- **Storage cleanup.** The sidebar Storage button previews removable worktrees and developer caches before cleaning. Low-disk notifications open the panel. See [Storage](docs/workspace-interface.md#storage).
- **Diff review panel.** Split a review panel beside an agent's terminal, comment on the diff, and send the comments straight into the agent's input. It refreshes itself when the agent goes idle.
- **Git worktrees as workspaces.** `programa worktree create <branch>` checks out a worktree and opens it as its own workspace, badged under its parent repo. `programa worktree create --from-issue 42 --agent claude` starts from a GitHub issue instead: the branch is named after it and Claude Code gets the issue as its task. Once a branch is merged, Programa removes the worktree it created for it after it sits idle and clean for a day. `programa storage scan` shows worktree and developer cache sizes; `programa storage clean --dry-run --caches` previews cleanup across Xcode, Android and package caches. Select categories with `--xcode`, `--android`, `--packages`, narrow caches with repeatable `--item <id>`, or restrict worktrees with repeatable `--path <dir>`. Cache deletion rechecks running tools and preserves user data. Background automatic cache cleanup is controlled by `storage.autoCleanCaches` (default on); node_modules is excluded.
- **Race agents against each other.** `programa race "<prompt>"` fans one prompt across N agents (Claude Code, OpenCode, or Codex), each in its own isolated worktree/workspace, so you can compare approaches and merge the one you like.
- **Native and fast.** Swift/AppKit with libghostty rendering, no Electron. Reads your existing `~/.config/ghostty/config` for themes, fonts, and colors.

More: named layouts (`programa layout save/apply`), a markdown viewer panel, splits (⌘D / ⌘⇧D), a new Claude Code workspace in one keystroke (⌘⇧C), the command palette (⌘⇧P), and a CLI plus Unix-socket JSON-RPC API scriptable end to end.

## Install

<a href="https://github.com/darkroomengineering/programa/releases/latest/download/programa-macos.dmg">
  <img src="./docs/assets/macos-badge.png" alt="Download Programa for macOS" width="180" />
</a>

The macOS app auto-updates. Every commit on `main` that passes CI advances the
[rolling release](https://github.com/darkroomengineering/programa/releases/tag/rolling),
which provides `programa-macos.dmg`. macOS ships independently of Windows: the
Windows `programa-windows.exe` is attached to the same release when its build
passes. See [docs/release.md](docs/release.md).

Inside a Programa terminal the `programa` CLI is already on `PATH`. To use it from
any other terminal, run **Shell Command: Install 'programa' in PATH** from the
command palette (⌘⇧P). It symlinks `/usr/local/bin/programa` to the CLI inside the
app bundle and asks for an administrator password only if that folder is not
writable. Without it, call `/Applications/Programa.app/Contents/Resources/bin/programa`
directly.

On macOS, relaunch restores layout, directories, and scrollback.
Terminal processes survive Programa quitting or crashing, and the app
reattaches to them live on the next launch.

### Check an Engine mission

Pipe one Engine v1 mission snapshot into `programa mission` to see completed,
running and ready stages, free slots and the next step. For example, from an
Engine checkout with a blueprint run saved at `run.json` and two free workers:

```sh
bun run blueprints mission --state run.json --slots 2 --json | programa mission
```

The CLI reads up to 4 KiB of JSON locally. It opens no socket, starts no workers
and makes no approval decisions. Use `programa --json mission` to validate and
forward only the snapshot fields.
The Windows CLI does the same, so the command works in PowerShell too.

To show the mission in one workspace's sidebar, pipe the same snapshot into
`programa mission-status --workspace <id>`. It writes one plain-text line to that
workspace's `engine.mission` status and nothing else. The workspace is never taken
from focus or the environment, and an invalid id or snapshot sends nothing. macOS
also accepts a `workspace:N` ref; on Windows, pass the id from `programa list-workspaces`.
The line gets an icon and a color when the mission waits for a worker slot, waits for you,
or is blocked.

To keep a mission's workspaces together, nest each one under the workspace that leads it with
`programa workspace-parent --workspace <id> --parent <id>`, and use `--clear` to take it out
again. Closing the lead workspace leaves the others open.

### Windows preview

The Windows frontend uses WinUI 3 controls, and its workspace, tab, split, and
session state lives in the Rust shared core (`core/`). The macOS app keeps its
own AppKit/SwiftUI interface and Swift state model. Each frontend handles its
platform's rendering, input, window management, and accessibility.

The Windows download is `programa-windows.exe` on the same
[rolling release](https://github.com/darkroomengineering/programa/releases/tag/rolling)
as `programa-macos.dmg`, attached when the Windows build passes its automated
checks. Desktop interaction testing and macOS feature parity remain incomplete.

On an Apple Silicon Mac, test the Windows executable in a Windows 11 Arm VM;
Windows can run x64 executables through emulation. See the
[local setup and interaction checks](docs/windows-testing.md).

## Why not tmux, or cmux?

**tmux** multiplexes shells inside any terminal and keeps them alive when you disconnect. It knows nothing about what runs in them. With six agents in six panes, every one looks the same until you click through. There is no notification, no sidebar, no diff, and the whole UI is keyboard chords inside a text grid.

Programa keeps what tmux is good at and adds what agents need:

| | tmux | Programa |
|---|---|---|
| Sessions survive the app quitting or crashing | yes, detach and reattach | yes, on macOS and Windows: terminal processes keep running and the app reattaches live on relaunch |
| Which agent needs me | no | working, blocked, or idle per workspace; a ring on the pane, a lit tab, ⌘⇧U to the latest unread |
| Git branch, PR, ports, working directory per session | no | in the sidebar, always |
| Review an agent's diff and send comments back to it | no | built-in review panel |
| Scriptable from outside | tmux commands | a CLI, a Unix-socket JSON-RPC API with a published contract, and an MCP server |
| Rendering | your terminal | native Metal via libghostty on macOS, WinUI on Windows, no Electron |
| Works over SSH to a remote box | yes | not today; a headless core is in progress so a remote machine can host sessions |

**cmux** is where Programa started: a GPL fork of Manaflow's cmux, the same idea of a native Ghostty-based macOS terminal with vertical tabs and agent notifications. Programa has since gone its own way, narrowing the app to a fast local terminal and building the agent workflow on top:

- Agent status for agents without hooks (Gemini CLI, Copilot CLI, Cursor Agent, Aider) by reading the terminal screen against overridable patterns, on top of the hook-based reporting for Claude Code, Codex, and OpenCode.
- Normalized agent lifecycle events (turn started, permission requested, input needed, turn completed) over one socket method, so status comes from the agent, not from guessing.
- Live processes survive quit and crash, not just layout and scrollback.
- A diff review panel with line comments that go straight into the agent's input.
- Git worktrees as workspaces, and `programa race` to fan one prompt across several agents in isolated worktrees.
- An MCP server and an installable agent skill, so agents can split panes, read sibling output, and coordinate helpers without stealing your focus.
- A machine-readable socket API contract (`contracts/v2/methods.json`) that generates the app's command catalog and the CLI's method names, so those two cannot drift from it.
- Native Windows.

Programa is a terminal, notifications, workspaces, and a CLI to control all of it: primitives you compose yourself rather than a prescribed workflow. What you build with them is yours.

## Shortcuts

On macOS, ⌘⇧P opens the command palette, which lists every action. Full reference: [docs/keyboard-shortcuts.md](docs/keyboard-shortcuts.md). Everything is editable in `Settings → Keyboard Shortcuts`. Every other preference has a key in `~/.config/programa/settings.json`, documented in [docs/settings-json.md](docs/settings-json.md).

## Terminal themes

Choose separate light and dark Ghostty themes in `Settings → Terminal`, with matching CLI and `settings.json` support. See [docs/terminal-themes.md](docs/terminal-themes.md).

## Agent skill

Use the [iPhone companion](docs/iphone-companion.md) to start and continue Claude Code
worktree conversations from your phone over cellular.

Agents running inside programa (Claude Code, Codex, OpenCode) can drive the app itself, splitting panes, reading a sibling pane's output, spawning and coordinating a helper agent, all without stealing your focus. `programa claude/codex/opencode install-integration` installs [`SKILL.md`](SKILL.md) alongside the existing hooks; see [docs/agent-skill.md](docs/agent-skill.md) for the full walkthrough.

The same control surface is also available over MCP, for agents that speak it natively. Point your client at `Programa.app/Contents/Resources/bin/programa-mcp`; see [docs/mcp-server.md](docs/mcp-server.md). `programa browsee install-mcp` registers the browsee browser with Claude Code and Codex, so agents can drive its tabs; see [docs/browsee.md](docs/browsee.md).

## Community

[darkroom.engineering](https://darkroom.engineering) · [Issues](https://github.com/darkroomengineering/programa/issues) · [Discussions](https://github.com/darkroomengineering/programa/discussions) · [@darkroomdevs](https://x.com/darkroomdevs)

## License

[GPL-3.0-or-later](LICENSE). Programa began as a GPL fork of [cmux](https://github.com/manaflow-ai/cmux) by Manaflow, Inc.; modifications © Darkroom Engineering.
