# Keyboard shortcuts

The reference below describes macOS. Every shortcut is editable in `Settings → Keyboard Shortcuts` and in `~/.config/programa/settings.json`. Settings groups the actions by area, filters them by name or keys (`cmd+d` or `⌘D`), warns when two actions share keys, and can reset or clear each one. `⌘ ⇧ P` opens the command palette, which lists every action.

The defaults come from `KeyboardShortcutSettings.Action` in `Sources/KeyboardShortcutSettings.swift`. `scripts/check-settings-docs.py` fails when an action in that enum is missing from the [action id table](#action-ids-and-chord-syntax) below.

The Windows frontend uses its own editable bindings under `windows.shortcuts`
in the same configuration file. See [Windows shortcuts](../windows/README.md#windows-behavior)
for defaults and [Windows testing](windows-testing.md) for validation status.

## Workspaces

| Shortcut | Action |
|----------|--------|
| ⌘ N | New workspace |
| ⌘ ⇧ C | New Claude Code workspace |
| ⌘ P | Go to workspace |
| ⌘ 1–8 | Jump to workspace 1–8 |
| ⌘ 9 | Jump to last workspace |
| ⌃ ⌘ ] | Next workspace |
| ⌃ ⌘ [ | Previous workspace |
| ⌘ ⇧ W | Close workspace |
| ⌘ ⇧ R | Rename workspace |
| ⌘ B | Toggle sidebar |
| ⌘ O | Open folder |
| ⌘ R | Rename tab |
| ⌘ ⇧ E | Edit workspace description |

## Surfaces

| Shortcut | Action |
|----------|--------|
| ⌘ T | New surface |
| ⌘ ⇧ ] | Next surface |
| ⌘ ⇧ [ | Previous surface |
| ⌃ Tab | Next surface |
| ⌃ ⇧ Tab | Previous surface |
| ⌃ 1–8 | Jump to surface 1–8 |
| ⌃ 9 | Jump to last surface |
| ⌘ ⇧ T | Reopen a terminal closed in the last 5 seconds |
| ⌘ W | Close tab (action `closeTab`) |
| ⌥ ⌘ T | Close other tabs in the pane |

## Split panes

| Shortcut | Action |
|----------|--------|
| ⌘ D | Split right |
| ⌘ ⇧ D | Split down |
| ⌘ ⇧ ↩ | Toggle pane zoom |
| ⌥ ⌘ ← → ↑ ↓ | Focus pane directionally |
| ⌘ ⇧ H | Flash focused panel |

## Notifications

| Shortcut | Action |
|----------|--------|
| ⌘ I | Show notifications panel |
| ⌘ ⇧ U | Jump to latest unread |

## Find

| Shortcut | Action |
|----------|--------|
| ⌘ F | Find |
| ⌘ G / ⌥ ⌘ G | Find next / previous |
| ⌘ ⇧ F | Hide find bar |
| ⌘ E | Use selection for find |

## Terminal

| Shortcut | Action |
|----------|--------|
| ⌘ K | Clear scrollback |
| ⌘ C | Copy (with selection) |
| ⌘ V | Paste |
| ⌘ + / ⌘ - | Increase / decrease font size (in a terminal pane) |
| ⌘ 0 | Reset font size (in a terminal pane) |
| ⌘ ⇧ M | Toggle terminal copy mode |
| { / } (in copy mode) | Jump to previous / next prompt |
| ⌘ ↑ | Jump to previous landmark |
| ⌘ ↓ | Jump to next landmark |
| ⌘ ⇧ J | Jump to new since marker |

## Window

| Shortcut | Action |
|----------|--------|
| ⌘ ⇧ N | New window |
| ⌃ ⌘ F | Toggle full screen |
| ⌥ ⌘ F | Send feedback |
| ⌃ ⌘ W | Close Window |
| ⌘ ⇧ P | Command palette |
| ⌘ , | Settings |
| ⌘ ⇧ , | Reload configuration |
| ⌘ Q | Quit |

Closing a window with its red button or Close Window ends its workspaces and their
terminal processes. When any workspace in the window has a running process, Programa
asks first, with the same confirmation as closing the last workspace. The socket
method `window.close` closes without asking. Close Surface and Close Workspace end the
selected session. Quitting is different: the next launch restores the windows that
were open at quit from session data.

## Review

| Shortcut | Action |
|----------|--------|
| (unbound by default) | Open review panel — set a custom shortcut in Settings → Keyboard Shortcuts |

The agent diff review panel (the pane header button, the sidebar link, the command palette or the shortcut above) shows the
worktree diff for a terminal surface, with line comments you can send back into the agent's
input. When the workspace has a GitHub pull request, the top of the panel shows its state, failing
and pending checks, unresolved review conversations, and merge conflicts or a missing review, read with `gh` when the panel opens or
you press a refresh button. No default keyboard shortcut ships for v1 to avoid colliding with existing bindings
(⌘⇧R is already Rename Workspace) — bind one yourself if you want a shortcut.

Only you open the panel by default: `programa review open` and event routes are refused unless `app.reviewPanel` is `agentsToo`. A diff comment from the phone does not open it either; it is in the panel when you do. `never` also turns off the button, the sidebar link, the command palette entry and the shortcut. See [settings.json](settings-json.md).

## Git worktrees & named layouts

The native git worktree workflow (`programa worktree ...`) and named layout configs
(`programa layout ...`, "Apply layout: <name>" in the command palette) add no new keyboard
shortcuts — CLI and command palette only, by design (not an oversight).

## Agent sessions

**Resume Agent Session** in the command palette types the focused terminal's last agent
session resume command (`claude --resume <id>`, `codex resume <id>` or `opencode --session <id>`)
at its shell prompt. It has no keyboard shortcut; `programa resume` does the same from the
command line. When an agent stops unexpectedly, the notice over its terminal has two palette
equivalents: **Resume Agent Session**, and **Dismiss Stopped Agent Notice** while the shell is
still running. If the whole pane was killed, Close Tab (`⌘ W`) closes it. See
[workspace-interface.md](workspace-interface.md#resume-an-agent-session).

## Action ids and chord syntax

Bind an action by setting its id under `shortcuts.bindings` in `~/.config/programa/settings.json`.
A value is one string for a single shortcut, or an array of two strings for a two-stroke chord:

```json
{
  "shortcuts": {
    "bindings": {
      "splitRight": "cmd+d",
      "newSurface": ["cmd+k", "cmd+t"]
    }
  }
}
```

A stroke is modifiers and one key joined by `+`. Modifiers are `cmd` (`command`, `⌘`),
`shift` (`⇧`), `opt` (`option`, `alt`, `⌥`) and `ctrl` (`control`, `⌃`). The first stroke of a
binding needs at least one modifier. The key is a single character or one of `left`, `right`,
`up`, `down`, `tab`, `return`, `space`, `comma`, `period`, `slash`, `backslash`, `semicolon`,
`quote`, `backtick`, `minus`, `plus`, `equals`, `leftbracket`, `rightbracket`. Unknown action ids
and invalid values are ignored and logged.

`selectSurfaceByNumber` and `selectWorkspaceByNumber` bind the digit `1`, and the same modifiers
apply to digits 1 to 9.

| Action id | Action | Default | Setting value |
|---|---|---|---|
| `openSettings` | Settings… | ⌘, | "cmd+," |
| `reloadConfiguration` | Reload Configuration | ⇧⌘, | "cmd+shift+," |
| `newWindow` | New Window | ⇧⌘N | "cmd+shift+n" |
| `closeWindow` | Close Window | ⌃⌘W | "cmd+ctrl+w" |
| `toggleFullScreen` | Toggle Full Screen | ⌃⌘F | "cmd+ctrl+f" |
| `toggleQuickTerminal` | Toggle Quick Terminal | (unbound) | (none) |
| `quit` | Quit Programa | ⌘Q | "cmd+q" |
| `toggleSidebar` | Toggle Sidebar | ⌘B | "cmd+b" |
| `newTab` | New Workspace | ⌘N | "cmd+n" |
| `newClaudeWorkspace` | New Claude Code Workspace | ⇧⌘C | "cmd+shift+c" |
| `openFolder` | Open Folder | ⌘O | "cmd+o" |
| `goToWorkspace` | Go to Workspace… | ⌘P | "cmd+p" |
| `commandPalette` | Command Palette… | ⇧⌘P | "cmd+shift+p" |
| `sendFeedback` | Send Feedback | ⌥⌘F | "cmd+opt+f" |
| `showNotifications` | Show Notifications | ⌘I | "cmd+i" |
| `jumpToUnread` | Jump to Latest Unread | ⇧⌘U | "cmd+shift+u" |
| `triggerFlash` | Flash Focused Panel | ⇧⌘H | "cmd+shift+h" |
| `nextSurface` | Next Surface | ⇧⌘] | "cmd+shift+]" |
| `prevSurface` | Previous Surface | ⇧⌘[ | "cmd+shift+[" |
| `selectSurfaceByNumber` | Select Surface 1…9 | ⌃1 | "ctrl+1" |
| `nextSidebarTab` | Next Workspace | ⌃⌘] | "cmd+ctrl+]" |
| `prevSidebarTab` | Previous Workspace | ⌃⌘[ | "cmd+ctrl+[" |
| `selectWorkspaceByNumber` | Select Workspace 1…9 | ⌘1 | "cmd+1" |
| `renameTab` | Rename Tab | ⌘R | "cmd+r" |
| `renameWorkspace` | Rename Workspace | ⇧⌘R | "cmd+shift+r" |
| `editWorkspaceDescription` | Edit Workspace Description | ⇧⌘E | "cmd+shift+e" |
| `closeTab` | Close Tab | ⌘W | "cmd+w" |
| `closeOtherTabsInPane` | Close Other Tabs in Pane | ⌥⌘T | "cmd+opt+t" |
| `closeWorkspace` | Close Workspace | ⇧⌘W | "cmd+shift+w" |
| `reopenClosedTerminal` | Reopen Closed Terminal | ⇧⌘T | "cmd+shift+t" |
| `newSurface` | New Surface | ⌘T | "cmd+t" |
| `toggleTerminalCopyMode` | Toggle Terminal Copy Mode | ⇧⌘M | "cmd+shift+m" |
| `jumpToPreviousLandmark` | Jump to Previous Landmark | ⌘↑ | "cmd+up" |
| `jumpToNextLandmark` | Jump to Next Landmark | ⌘↓ | "cmd+down" |
| `jumpToLastRead` | Jump to New Since Marker | ⇧⌘J | "cmd+shift+j" |
| `focusLeft` | Focus Pane Left | ⌥⌘← | "cmd+opt+left" |
| `focusRight` | Focus Pane Right | ⌥⌘→ | "cmd+opt+right" |
| `focusUp` | Focus Pane Up | ⌥⌘↑ | "cmd+opt+up" |
| `focusDown` | Focus Pane Down | ⌥⌘↓ | "cmd+opt+down" |
| `splitRight` | Split Right | ⌘D | "cmd+d" |
| `splitDown` | Split Down | ⇧⌘D | "cmd+shift+d" |
| `toggleSplitZoom` | Toggle Pane Zoom | ⇧⌘↩ | "cmd+shift+return" |
| `find` | Find… | ⌘F | "cmd+f" |
| `findNext` | Find Next | ⌘G | "cmd+g" |
| `findPrevious` | Find Previous | ⌥⌘G | "cmd+opt+g" |
| `hideFind` | Hide Find Bar | ⇧⌘F | "cmd+shift+f" |
| `useSelectionForFind` | Use Selection for Find | ⌘E | "cmd+e" |
| `openReview` | Open Review Panel | (unbound) | (none) |
