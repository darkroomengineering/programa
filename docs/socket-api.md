# Socket API

Programa exposes a local control socket. Its protocol is v2 JSON-RPC: one JSON object per line
over a Unix domain socket. The CLI, the MCP server, shell integration and your own scripts all
use it. A line that does not start with `{` gets a terse `v1_removed` error. The
[command name index](#command-name-index) maps the line-protocol command names that older
scripts and bug reports use to their v2 methods.

The machine-readable contract is `contracts/v2/methods.json` (methods) and
`contracts/v2/protocol.json` (framing and auth handshake). See [Contract](#contract).

## Request path and threading

The listener runs off the main thread, so a slow or hostile client cannot stall the UI.
Handlers move work to the main actor only when they must.

```mermaid
sequenceDiagram
    participant C as Client (CLI, MCP, script)
    participant L as Listener (off-main)
    participant H as v2 handler
    participant M as Main actor

    C->>L: connect to the socket
    Note over L: programaOnly mode checks that the peer process<br/>descends from Programa
    opt password mode
        C->>L: auth.login {password}
        L-->>C: authenticated, or auth_failed
    end
    C->>L: request line {id, method, params}
    L->>H: parse, apply the auth gate, dispatch
    alt telemetry (surface.report_*, ports_kick, status/progress/log)
        H->>H: validate, dedupe and coalesce off-main
        H-)M: DispatchQueue.main.async, only when state changed
        H-->>L: result
    else focus-intent command, or a query that needs an exact snapshot
        H->>M: run on the main actor
        M-->>H: value
        H-->>L: result
    end
    L-->>C: response line {id, ok, result | error}
```

Rules that follow from the diagram:

- High-frequency telemetry never blocks on the main thread. It is parsed and deduplicated
  off-main, and the UI mutation is scheduled with `DispatchQueue.main.async` only when
  something changed.
- Commands that drive AppKit or Ghostty state (focus, select, open, close, send input) and
  queries that need an exact snapshot run on the main actor.
- Only explicit focus-intent commands (`focus_intent: true` in the contract) change in-app
  focus or selection. Every other command leaves the user's focus alone.
- `contracts/v2/methods.json` records each method's `threading` (`main` or `off_main`).

## Retrying `ultron.tasks.create` on macOS

Before the first request and after reconnecting, check that `system.capabilities`
returns `result.ultron_task_create_receipts: true` and uses the same
`ultron_task_queue_path`. Older servers can advertise v2 and this method but
silently ignore `create_event_id`. If the flag was absent on the first attempt,
is missing now, or the queue changed, do not retry a lost response. Reconcile
the original task first. Existing one-shot clients can omit the new field.

Set `params.create_event_id` to a unique, stable string for one logical creation.
Use 1–128 Unicode scalars without control characters or surrounding whitespace.
Keep the same task parameters on retry, including whether you supplied `params.id`.
The outer request `id` only correlates the socket response.

After a lost response, resend the same creation to the same local queue. The
response contains the original `result.task.id` and current state, even after
an app restart. Replays emit no new event. The queue stores a digest of the
normalized parameters alongside the two IDs. Receipts survive event log pruning.
The optional `source` label participates in the digest. Neither `source` nor
`workspace_id` authenticates the sender. IDs must be unique across producers
sharing the local queue. Keyed requests reject undocumented fields.

Reusing a create event ID with different task parameters or claiming an existing
task ID returns `invalid_params`. Use `ultron.tasks.update` to change a task.
Without a create event ID and explicit task ID, each request creates a new task.

## Security and discovery

### Mesinyer agent status

The Mac release enables **Share agent status with Mesinyer** in
**Settings → Integrations → Apps** by default. Mesinyer subscribes only when
you turn on **Show activity counts** in its Integrations settings. It uses the
workspace and pane IDs in each update to count agents by state. Messages,
terminal output, folder paths and workspace names stay out of this feed.

Programa opens a separate owner-only socket at
`/tmp/programa-agent-status-v1-<effective UID>/status.sock` (directory mode `0700`, socket
mode `0600`). Admission requires the same effective user and a running Mesinyer process
signed by the Darkroom team with identifier `engineering.darkroom.mesinyer`. Turning off
sharing closes active subscriptions.

The server sends newline-delimited JSON. Each frame replaces the previous snapshot. It
contains `contract: 1` and an `agents` array of records with just `workspace_id`,
`surface_id`, and `state` (`working`, `blocked`, or `idle`). The server sends a snapshot on
connect and after changes. More than 256 agents or a frame over 64 KiB closes the
connection without sending a partial snapshot. Client input closes the connection.
This stream has no RPC dispatch and requires no change to the control socket settings.

### Socket modes

The mode is `automation.socketControlMode` in `settings.json` or **Settings > Automation**.
The default is `programaOnly`.

| Mode | Shown in Settings as | Who can connect |
|---|---|---|
| `off` | Off | Nobody. The socket is not created. |
| `programaOnly` | Programa processes only | Processes started inside Programa terminals. The server checks that the peer process descends from Programa. |
| `automation` | Automation mode | Any process of the same macOS user. No ancestry check. |
| `password` | Password mode | Any process of the same macOS user that authenticates with the socket password. |
| `allowAll` | Full open access | Any local process and user, with no auth. The socket file is world-writable (`0666`); every other mode uses `0600`. Unsafe. |

Older spellings are accepted and normalized: `openAccess` and `fullOpenAccess` mean `allowAll`,
`notifications` means `automation`, `full` means `allowAll`.

Two environment variables override the setting for one launch. `PROGRAMA_SOCKET_ENABLE`
(`1`/`true`/`yes`/`on` or `0`/`false`/`no`/`off`) turns the socket on or off, and
`PROGRAMA_SOCKET_MODE` sets the mode. Disabling wins over a mode.

A client denied by `programaOnly` receives a plain-text line, `ERROR: Access denied — only
processes started inside Programa can connect`, and the connection closes. It is not a JSON
error envelope.

### Where the socket lives

The app listens on:

| Build | Path |
|---|---|
| Release | `~/Library/Application Support/programa/programa.sock` (the per-user file `programa-<uid>.sock` in the same folder is used when `programa.sock` exists but belongs to another user or is not a socket) |
| Debug | `/tmp/programa-debug.sock` |
| Tagged Debug (`reload.sh --tag <tag>`) | `/tmp/programa-debug-<tag>.sock` |
| Staging | `/tmp/programa-staging.sock` |

`PROGRAMA_SOCKET_PATH` overrides the listener path only for Debug and Staging builds, or when
`PROGRAMA_ALLOW_SOCKET_OVERRIDE=1` is set. A tagged Debug build ignores it unless that variable
is set too.

Programa terminals export both `PROGRAMA_SOCKET_PATH` and `PROGRAMA_SOCKET` set to the socket of the
app that started them.
The app also writes the path it is listening on to
`~/Library/Application Support/programa/last-socket-path`.

### How clients find it

The CLI and `programa-mcp` share one resolver (`CLI/SocketPathResolution.swift`). The requested
path is, in order of precedence:

1. `--socket <path>` (CLI only). An explicit flag is used as given, with no discovery.
2. `PROGRAMA_SOCKET_PATH`.
3. `PROGRAMA_SOCKET`. The CLI, `programa-mcp` and the Python test helpers read this name; the app
   only exports it. `PROGRAMA_SOCKET_PATH` wins when both are set.
4. The default, `~/Library/Application Support/programa/programa.sock`.

A path from an environment variable is used as given, unless it is one of the default paths.
When the requested path is the default (or nothing was requested), the client picks the first
candidate that accepts a connection, then the first candidate that exists as a socket file:

1. `/tmp/programa-debug-<slug>.sock` and `/tmp/programa-<slug>.sock` when `PROGRAMA_TAG` is set
   (`<slug>` is the tag lowercased, with runs of other characters replaced by `-`)
2. the requested path
3. `~/Library/Application Support/programa/programa.sock`
4. `/tmp/programa.sock`

If none exists, the requested path is used and the connection error names it. The client never
connects on its own to a dev (`/tmp/programa-debug.sock`), staging or tagged socket, or the one
recorded in `last-socket-path`, because a command meant for your app would land in a different
build. When such sockets are live, the CLI lists them on stderr; pass `--socket <path>` or set
`PROGRAMA_SOCKET_PATH` and `PROGRAMA_SOCKET` to use one.

Inside a Programa terminal, both variables point at the socket of the app that hosts it, so a
script run there talks to that app. To drive a different instance, such as a tagged build, set both
`PROGRAMA_SOCKET_PATH` and `PROGRAMA_SOCKET` to its socket.

### Password flow

`password` mode needs a password. Programa looks for it in this order:

1. `PROGRAMA_SOCKET_PASSWORD` in the environment
2. the file `~/Library/Application Support/programa/socket-control-password` (mode `0600`,
   written by **Settings > Automation**; `automation.socketPassword` in `settings.json`)

The CLI takes `--password <value>` or `--password-stdin` first, then `PROGRAMA_SOCKET_PASSWORD`,
then the saved password. `--password` puts the password in the process arguments, where other
processes can read it with `ps`. Prefer `PROGRAMA_SOCKET_PASSWORD`, the saved password, or
`--password-stdin`, which reads the password from the first line of stdin:

```bash
printf '%s\n' "$SECRET" | programa --password-stdin ping
```

`programa-mcp` takes `PROGRAMA_SOCKET_PASSWORD`, then the saved password.

A client authenticates once per connection:

```json
{"id":"1","method":"auth.login","params":{"password":"..."}}
{"id":"1","ok":true,"result":{"authenticated":true,"required":true}}
```

Until it succeeds, every other method returns `auth_required`. A wrong password returns
`auth_failed` and a missing one returns `invalid_params`. After five failed `auth.login`
attempts the server closes the connection. Failures also count across connections: after
five in a row, `auth.login` returns `auth_failed` without checking the password for 1
second, doubling with each further failure up to 60 seconds, until a login succeeds. Changing the password in Settings
invalidates existing authenticated connections. Outside password mode, `auth.login` succeeds
with `"required": false` and nothing else is needed.

Password mode keeps out processes that do not know the password. It is not a boundary against
other processes of the same macOS user: they can read the password file or the environment of
a process that has the password, so treat any same-user process as able to connect.

### Error codes

An error response is `{"id":..., "ok": false, "error": {"code": "...", "message": "..."}}`,
with an optional `data` field. Codes that any method can return:

| Code | Meaning |
|---|---|
| `v1_removed` | The line did not start with `{`. |
| `invalid_utf8` | The request was not valid UTF-8. |
| `parse_error` | The line was not valid JSON. |
| `invalid_request` | The JSON was not an object, `params` was not an object, or `method` was missing or empty. |
| `auth_required` | The socket is in password mode and this connection has not sent a successful `auth.login`. |
| `auth_failed` | `auth.login` had the wrong password. |
| `invalid_params` | A required parameter was missing or had the wrong type. |
| `not_found` | A referenced window, workspace, pane, surface or similar object does not exist, including a well-formed ref (`workspace:7`) or UUID that matches nothing. A malformed value is `invalid_params`. |
| `unavailable` | The app or a required subsystem cannot handle the request right now. Never used for a reference that does not resolve. |
| `internal_error` | An unexpected server-side failure. |
| `encode_error` | The server could not encode its own response. |

Individual methods add their own codes (for example `invalid_state`, `not_supported`, `timeout`,
`layout_not_found`, `worktree_dirty`). The full list per method is in `contracts/v2/methods.json`.
Two that scripts commonly meet:

- `limit_reached`: `surface.split` and `pane.create` on a workspace that already has four panes.
  The message is "Workspace already has the maximum of 4 panes" and `data` is
  `{"max_panes": 4}`. The check runs before anything is created.
- `invalid_state`: `workspace.close` on a window's last workspace. Close the window with
  `window.close` instead.

A `workspace_id`, `tab_id`, `pane_id` or `surface_id` that you pass and that does not resolve
returns `not_found`. The method never falls back to the focused workspace, pane or surface in that
case; only an omitted target means "the focused one". `workspace.create` returns `invalid_params`
when `cwd` is not an existing directory.

`workspace.create` runs `initial_command` as input in the user's login shell, with the shell's
startup configuration and PATH. The pane stays open after the command exits.

### Units

`pane.resize` takes `amount` in layout points along the resize axis. The handler defaults `amount` to 1
when it is omitted, although the contract marks it required. `programa resize-pane --amount <n>`
sends `n` as points. The tmux shim (`resize-pane -L|-R|-U|-D [n]`) takes `n` in terminal cells
(default 1) and `-x <columns>` / `-y <rows>` take absolute sizes; both convert to points with the
pane's `cell_width` / `cell_height` (cell size in layout points, from `pane.list`) before they call the method.

## Protocol sketch

Each request is one JSON object per line:

```json
{"id":"1","method":"workspace.list","params":{}}
```

Each response is one JSON object per line:

```json
{"id":"1","ok":true,"result":{...}}
```

Errors:

```json
{"id":"1","ok":false,"error":{"code":"not_found","message":"workspace not found"}}
```

Notes:
- `id` is echoed back when present (string or number).
- v2 methods accept **IDs**; v2 responses may include ephemeral `index` fields for ordering/debugging, but IDs are the stable handles.
- Short refs such as `workspace:3` or `surface:2` are numbered per app session: a ref keeps pointing at the same object while Programa runs, and the numbering starts over after a restart. Restored workspaces and surfaces also get new UUIDs, so a script that keeps ids across a restart has to look them up again, for example with `system.tree`.
- Auth (`auth.login`) is handled as a connection-level preamble before protocol dispatch, not as a regular method.

## Command name index

Each entry is a v2 method, preceded by its line-protocol command name when it has one
(`list_windows -> window.list`). The complete list of methods, with their params and results,
is `contracts/v2/methods.json`.

System:
- ping -> `system.ping` (liveness; the CLI's `ping` subcommand calls this and prints "PONG" on success)
- `system.identify` (params: `caller`, `surface_id`, `tab_id`, `window_id`, `workspace_id`). The result's `build` object carries the `commit` and the `source_fingerprint` the app was built from; `scripts/source-fingerprint.sh` prints the same hash for a checkout.
- `system.tree` (params: `all_windows`, `caller`, `window_id`, `workspace_id`). `window_id` lists that window and reports its focus in `active`, without selecting or raising it.
- `settings.open` (params: `activate`, `target`). Opens the Settings window. `target` is a category id (`general`, `appearance`, `terminal`, `notifications`, `agents`, `storage`, `automation`, `integrations`, `shortcuts`), a row id, or `keyboardShortcuts` (the Shortcuts category). A row id is the row's `settings.json` key where it has one (`automation.socketControlMode`, `app.terminalTheme`), `shortcuts.bindings.<action id>` for a keyboard shortcut (`shortcuts.bindings.splitRight`), or `<category>.<name>` for a row with no key (`notifications.desktopNotifications`, `general.resetAll`, `appearance.windowGlass`). A row target selects its category, scrolls to the row and highlights it briefly. An unknown target returns `invalid_params`. Without a target, the window opens on the category it last showed. Returns `opened`, `category` (the category it opened) and `target` (the id it opened; `keyboardShortcuts` is echoed as sent, with `category` `shortcuts`). `activate: false` shows the window without bringing Programa to the front.
- `shortcuts.list` (no params). Returns `shortcuts`: one `{id, display_string}` per keyboard shortcut action, as the app resolves it. `programa welcome` reads it.
- `feedback.open` (params: `activate`, `window_id`, `workspace_id`)
- `feedback.submit` (no params in the contract)

Windows:
- list_windows -> `window.list`
- current_window -> `window.current` (params: `window_id`; with it, answers for that window instead of the current one)
- focus_window -> `window.focus`
- new_window -> `window.create`
- close_window -> `window.close`
- move_workspace_to_window -> `workspace.move_to_window`

Workspaces:
- list_workspaces -> `workspace.list`
- new_workspace -> `workspace.create`
- select_workspace -> `workspace.select`
- current_workspace -> `workspace.current`
- close_workspace -> `workspace.close`
- `workspace.next`, `workspace.previous`, `workspace.last` (params: `surface_id`, `tab_id`, `window_id`, `workspace_id`)
- `workspace.reorder` (params: `workspace_id` (required), `index`, `before_workspace_id`, `after_workspace_id`, `surface_id`, `tab_id`, `window_id`)
- `workspace.set_parent` (params: `workspace_id` (required), `parent_workspace_id` (required, a workspace or `null`)). See "workspace.set_parent" below.
- `workspace.equalize_splits` (params: `orientation`, `surface_id`, `tab_id`, `window_id`, `workspace_id`)
- `workspace.action` (params: `action`, plus `title`, `description` or `color` for the actions that take them, and `surface_id`, `tab_id`, `window_id`, `workspace_id`). `action` is required, though the contract omits it: `pin`, `unpin`, `rename` (`title`), `clear_name`, `set_description` (`description`), `clear_description`, `move_up`, `move_down`, `move_top`, `close_others`, `close_above`, `close_below`, `mark_read`, `mark_unread`, `set_color` (`color`), `clear_color`.

Worktrees (see "worktree.* / layout.*" below):
- `worktree.create`
- `worktree.open`
- `worktree.remove`
- `worktree.list`

Storage (see "storage.*" below):
- `storage.scan`
- `storage.clean`

Layouts (see "worktree.* / layout.*" below):
- `layout.save`
- `layout.apply`
- `layout.list`

Session snapshot history (see `docs/plans/snapshot-restore.md`):
- `snapshot.list`
- `snapshot.restore`

Agent helpers (see "agent.task.*" below):
- `agent.task.start`, `agent.task.claim`, `agent.task.update`, `agent.task.finish`, `agent.task.finish_session`, `agent.task.list`, `agent.task.wait`

Agent asks (see "agent.ask" below):
- `agent.ask`, `agent.ask.close`

Browsee trusted panes (see "browsee.trust_key" below):
- `browsee.trust_key`

Approval gates (see "gate.*" below):
- `gate.open`, `gate.list`, `gate.resolve`

Agent detection (see "agent.detection.*" below):
- `agent.detection.list`
- `agent.detection.classify`

Surfaces / Splits:
- list_surfaces -> `surface.list`
- focus_surface / focus_surface_by_panel -> `surface.focus`
- new_split -> `surface.split`
- new_surface -> `surface.create`
- close_surface -> `surface.close`
- drag_surface_to_split -> `surface.drag_to_split`
- refresh_surfaces -> `surface.refresh`
- surface_health -> `surface.health`
- trigger_flash -> `surface.trigger_flash`
- `surface.current` (params: `surface_id`, `tab_id`, `window_id`, `workspace_id`)
- `surface.move` (params: `surface_id` (required), `pane_id`, `index`, `before_surface_id`, `after_surface_id`, `focus`, `window_id`, `workspace_id`)
- `surface.reorder` (params: `surface_id` (required), `index`, `before_surface_id`, `after_surface_id`)
- `surface.clear_history` (params: `surface_id`, `tab_id`, `window_id`, `workspace_id`)
- `tab.action`, and its alias `surface.action` (params: `action`, `title` for `rename`, and `surface_id`, `tab_id`, `window_id`, `workspace_id`). `action` is required, though the contract omits it: `rename` (`title`), `clear_name`, `close_left`, `close_right`, `close_others`, `new_terminal_right`, `pin`, `unpin`, `mark_read`, `mark_unread`.
- `surface.wait` (see "surface.wait" below)
- `agent.prompt` (see "agent.prompt" below)
- `subscribe`/`unsubscribe` (see "Socket Event Subscriptions" below)
- `routes.list` (see "Event routes" below)
- `review.open` / `review.refresh` / `review.comment.add` / `review.comment.remove` / `review.comment.list` / `review.send_comments` (see "Review Panel" below)

Surface Telemetry (report_*/ports/git/pr — off-main parse, main.async mutate; see "Socket
command threading policy" in the root `CLAUDE.md`):
- report_tty -> `surface.report_tty`
- ports_kick -> `surface.ports_kick`
- report_pwd -> `surface.report_pwd`. A `path` that is not absolute, or has a `.` or `..`
  component, is rejected with `invalid_params`. It does not have to exist: a shell behind the SSH
  relay reports a path on the remote machine.
- report_shell_state -> `surface.report_shell_state` (shares the `SocketFastPathState` dedup helper)
- report_git_branch -> `surface.report_git_branch`
- clear_git_branch -> `surface.clear_git_branch`
- report_pr / report_review -> `surface.report_pr`
- clear_pr -> `surface.clear_pr`
- report_ports -> `surface.report_ports`
- clear_ports -> `surface.clear_ports` (omit `surface_id` to clear all ports for the workspace)

Panes:
- list_panes -> `pane.list`
- focus_pane -> `pane.focus`
- list_pane_surfaces -> `pane.surfaces`
- new_pane -> `pane.create`
- `pane.last` (params: `surface_id`, `tab_id`, `window_id`, `workspace_id`)
- `pane.break` (params: `pane_id`, `focus`, `surface_id`, `tab_id`, `window_id`, `workspace_id`)
- `pane.join` (params: `target_pane_id` (required), `pane_id`, `surface_id`, `focus`)
- `pane.swap` (params: `pane_id` (required), `target_pane_id` (required), `focus`)

Input:
- send / send_surface -> `surface.send_text`
- send_key / send_key_surface -> `surface.send_key`

Sidebar Metadata (workspace-scoped — the set_status/log/set_progress/sidebar_state family
mutates a `Tab`/`Workspace`, not a specific surface; mutations are off-main + main.async,
reads use `v2MainSync` like sibling read methods):
- set_status -> `workspace.set_status`
- clear_status -> `workspace.clear_status`
- list_status -> `workspace.list_status`
- log -> `workspace.log`
- clear_log -> `workspace.clear_log`
- list_log -> `workspace.list_log`
- set_progress -> `workspace.set_progress`
- clear_progress -> `workspace.clear_progress`
- sidebar_state -> `workspace.sidebar_state`
- clear_agent_pid -> `workspace.clear_agent_pid`
- set_agent_pid -> `workspace.set_agent_pid`
- report_meta / clear_meta / list_meta -> alias of `workspace.set_status` / `clear_status` / `list_status`
- report_meta_block -> `workspace.report_meta_block`
- clear_meta_block -> `workspace.clear_meta_block`
- list_meta_blocks -> `workspace.list_meta_blocks`
- reset_sidebar -> `workspace.reset_sidebar`
- read_screen -> `surface.read_text` (already covered read_screen's scrollback/lines semantics)

Notifications:
- notify -> `notification.create`
- notify_surface -> `notification.create_for_surface`
- notify_target -> `notification.create_for_target`
- list_notifications -> `notification.list`
- clear_notifications -> `notification.clear` (accepts an optional `workspace_id` to scope the clear to one workspace; omitting it clears all notifications)
  - With `--json`, the CLI's `list-notifications` prints `{"notifications": [...]}` and `clear-notifications` prints `{"ok": true}`, plus `"workspace_id"` and `"workspace_ref"` when the clear was scoped to one workspace. See [notifications.md](notifications.md#cli-commands).
- set_app_focus -> `app.focus_override.set`
- simulate_app_active -> `app.simulate_active`
- reload_config -> `app.reload_config`
- `app.browsers` (lists known browsers with install/running status and the system default; see [`app.browsers`](#appbrowsers) below)

Debug / Test-only:
- set_shortcut -> `debug.shortcut.set`
- simulate_shortcut -> `debug.shortcut.simulate`
- simulate_type -> `debug.type`
- activate_app -> `debug.app.activate`
- is_terminal_focused -> `debug.terminal.is_focused`
- read_terminal_text -> `debug.terminal.read_text`
- render_stats -> `debug.terminal.render_stats`
- layout_debug -> `debug.layout`
- bonsplit_underflow_count / bonsplit_underflow_reset -> `debug.bonsplit_underflow.count` / `debug.bonsplit_underflow.reset`
- empty_panel_count / empty_panel_reset -> `debug.empty_panel.count` / `debug.empty_panel.reset`
- focus_notification -> `debug.notification.focus`
- flash_count / flash_reset -> `debug.flash.count` (`surface_id` required) / `debug.flash.reset`
- panel_snapshot / panel_snapshot_reset -> `debug.panel_snapshot` / `debug.panel_snapshot.reset`
- screenshot -> `debug.window.screenshot`
- `debug.settle` (params: `passes`, default 3, at most 20; `timeout_ms`, default 5000). Returns after `passes` sentinels, queued one after another on the main queue, have run; every visible window is laid out and committed on each pass. Malformed values are rejected with `invalid_params`. Tests call it through `ProgramaClient.settle()` instead of a fixed sleep after a command whose UI effect is queued with `DispatchQueue.main.async`. It does not wait for terminal output; use `surface.wait` for that.
- `debug.command_palette.toggle`, `debug.command_palette.visible`, `debug.command_palette.selection`, `debug.command_palette.results`, `debug.command_palette.rename_tab.open`, `debug.command_palette.rename_input.interact`, `debug.command_palette.rename_input.selection`, `debug.command_palette.rename_input.delete_backward` (params: `window_id`; `debug.command_palette.results` also takes `limit`)
- `debug.glass.set` (params: `enabled` (required), `surface` (required))
- `debug.portal.stats` (no params)
- `debug.samples.stats`, `debug.samples.reset` (params: `bucket`)
- `debug.sidebar.visible` (params: `window_id` (required))
- `debug.tab.tear_off` (params: `surface_id`, `x`, `y`, all required): moves a surface into a new window placed at a screen point, as a tab drag dropped outside every window does.
- `debug.terminals`, `debug.notification.banner_count`, `debug.notification.banner_reset` (see "Debug-only methods" below)

## `surface.wait` (#166)

Server-owned, event-driven wait on a single surface: block the connection (with a timeout)
until a condition is met, instead of the caller polling `surface.read_text` in a loop. One
request, one response — no subscription/unsubscribe pair to manage. CLI: `programa
wait-surface`.

Request params (exactly one of `pattern` / `exit` / `agent_state` / `program_state` is required):

| Field | Type | Required | Notes |
|---|---|---|---|
| `workspace_id` / `surface_id` | string (id or ref) | no | Same resolution as other `surface.*` methods; defaults to the current workspace's focused surface. |
| `pattern` | string | one of `pattern`/`exit`/`agent_state` | Regex (ICU/`NSRegularExpression` syntax) matched against the surface's current text (screen + scrollback) on every check. |
| `exit` | bool | one of `pattern`/`exit`/`agent_state` | Wait for the surface's child process to exit. |
| `agent_state` | string | one of `pattern`/`exit`/`agent_state` | Wait for the surface's #164 agent activity state to reach `idle`, `working`, `blocked`, or transition at all (`any_change`). |
| `program_state` | string | one of the conditions | Wait for the surface's OSC 7501 root record to reach `idle`, `working`, `done`, `blocked`, `error`, `cleared` (no root record), or transition at all (`any_change`). See `docs/program-status.md`. |
| `timeout_ms` | int | no | Default `30000`, at most `3600000` (one hour). Also accepts `timeout` (same units) for convenience. |
| `lines` | int | no | Caps how many trailing lines of scrollback `pattern` rereads per check (default `2000`); does not apply to `exit`/`agent_state`. |

Response (`ok: true`):

```json
{
  "id": "1",
  "ok": true,
  "result": {
    "workspace_id": "...", "workspace_ref": "workspace:1",
    "surface_id": "...", "surface_ref": "surface:2",
    "window_id": "...", "window_ref": "window:1",
    "condition": "pattern",
    "waited": true,
    "match": "BUILD SUCCEEDED"
  }
}
```

- `waited: false` means the condition was already true the instant the call arrived (a marker
  already present in scrollback, the surface had already exited, or its agent_state already
  satisfied the requested condition) — the caller never actually blocked.
- `match` is only present for `pattern` waits and is the substring the regex matched.
- `state` is only present for `agent_state` waits and is the observed value (`"idle"`,
  `"working"`, `"blocked"`, or `null` for "no state reported") at resolution.
- `source` is only present for `agent_state` waits and is the additive sibling
  (docs/plans/screen-manifest-detection.md) telling you *who* reported `state`: `"hooks"` (a
  lifecycle hook — Claude Code/Codex/OpenCode) or `"inferred"` (the screen-manifest detection
  engine pattern-matching the terminal buffer for agents with no installed hooks). `null` iff
  `state` is `null`. Hooks always win: a surface's source only ever reads `"inferred"` if no
  hook has ever reported for it. `"program"` means the program in the terminal reported its own
  status with OSC 7501 (`docs/program-status.md`); `surface.report_agent_state` rejects
  `source: "program"` with `invalid_params`. Manifest schema/authoring guidance for the `"inferred"` tier:
  `docs/agent-detection-manifests.md`.
- `program_state` is only present for `program_state` waits and is the root record's state at resolution (`null` when the surface has no root record). A surface with no root record satisfies only `cleared`, never `idle`.
- Timeout: `{"ok": false, "error": {"code": "timeout", "message": "...", "data": {"timeout_ms": N}}}`.
- If the target surface does not exist when the call arrives, the response is `not_found`.
- If the surface closes while the wait is in flight, the wait resolves at once with
  `ok: true` and `"outcome": "closed"`, so callers never wait out the full timeout to learn the
  surface is gone.

### `agent_state` condition values and the no-state rule

- `idle` — the surface's agent_state is `idle`, **or has never been reported at all**. Most
  terminals never report anything (no agent hooks installed), and a caller waiting for "idle"
  almost always means "not currently busy" — which is true of a bare terminal too. This is the
  one asymmetry versus `working`/`blocked`, which both require an actual explicit report; there
  is nothing to observe in the no-state case for those.

  An `idle` wait never resolves while the surface shows a prompt the person has not answered
  (a permission, sign-in or question prompt, or one of unknown kind), whatever agent_state
  reads. Printed bytes can move agent_state to `idle` (an unsigned OSC 7501 report), so a
  program printing `idle` during a permission prompt would otherwise tell an orchestrator to
  type its next prompt into the dialog. The wait resolves when the prompt closes and agent_state
  reads `idle` (or no state): the person answers it (any key, Esc included), a socket write is
  delivered to the surface, the agent's own report ends it, or the shell returns to its prompt.
  A printed `idle` during ordinary work, with no prompt showing, still resolves the wait.
  A prompt that only screen detection saw closes when the screen stops matching it, and
  printed output can cause that, so the hold is firm only for a prompt the agent reported.
  A held wait that the prompt's closing releases reads agent_state as it stands then, so a
  printed `idle` left over from the prompt resolves it as the agent starts on the answer;
  trust it no more than any other printed `idle`.
- `working` — the surface's agent_state is `working`.
- `blocked` — the surface's agent_state is `blocked` (a hook reported a permission/approval/
  question prompt — see #164).
- `any_change` — resolves on the *next* agent_state transition after the call arrives (including
  a transition to "no state" on clear/reset). Never counts as already-satisfied at registration
  time, even if the state happens to already differ from some caller-assumed baseline — there is
  nothing to compare against until a transition is actually observed.

Backpressure / disconnect: `surface.wait` holds its socket connection's dedicated thread for up
to `timeout_ms` (each connection is handled on its own thread — see `TerminalController.
handleClient` — so this never blocks other connections or the main thread). If the client
disconnects mid-wait, the in-flight `write()` of the eventual response simply fails and is
ignored; for the `exit`/`agent_state` conditions the registered watcher (in
`SurfaceExitWaitRegistry` / `AgentStateWaitRegistry`) still fires and is still cleaned up (the
callback is a fire-and-forget semaphore signal with nothing left to notify). There is no
server-side cap on concurrent waits; each is an independent blocked thread.

No-missed-events guarantee: the "is the condition already true?" check and "install the watcher"
step happen inside the same synchronous main-thread hop (`v2MainSync`), so a pattern marker
printed the instant the call arrives, a child-exit racing the call, or an agent_state change
racing the call, is always observed — see the doc comments on `SurfaceExitWaitRegistry`,
`AgentStateWaitRegistry`, and `TerminalController.v2SurfaceWait` in
`Sources/TerminalController+SurfaceWait.swift`. The `pattern` condition itself is polled
internally (Ghostty doesn't expose a push-based "surface content changed" callback the way it
does for child-exit) at a fixed ~100ms interval on the connection's own thread; `exit` and
`agent_state` are fully event-driven with no polling — `exit` off the same
`GHOSTTY_ACTION_SHOW_CHILD_EXITED` action that already closes the panel on process exit,
`agent_state` off the single main-thread mutation point for `Workspace.panelAgentStates`
(`Workspace.updatePanelAgentState`/`clearPanelAgentState`, always called from
`TerminalController+Telemetry.swift`'s `v2SurfaceReportAgentState`/`v2SurfaceClearAgentState` via
`DispatchQueue.main.async`), plus the surface's prompt closing (`TerminalSurface.noteDraftEvent`),
which releases the `idle` waits a prompt held.

Each `system.tree` surface item also has `shell_state`: `promptIdle`, `commandRunning`, `unknown`, or `null` when the shell has no integration. `programa resume` only types into a pane whose `shell_state` is `promptIdle` unless `--force` is passed.

### Tracked builds, tests, and servers

Run `programa run-job "Unit tests" -- swift test` in a Programa terminal to show the
command's progress in the workspace sidebar. The wrapper passes arguments and terminal streams
through and returns the command's exit status. A zero exit is `succeeded`, a nonzero exit is
`failed`, and signal termination is `exited`.

`surface.report_job` accepts `workspace_id`, `surface_id`, a caller-generated UUID `job_id`,
and `state`. Send `running` with a short display `name` before sending a terminal state for
the same ID. Reports are queued asynchronously and duplicate updates are safe. The `running`
report may carry the wrapper's `pid` (a positive integer): once that process is gone with no
terminal report, the next port scan marks the job `exited`, and a `running` job with no `pid`
becomes `exited` after 12 hours. A job follows its terminal when the terminal moves to another
workspace, so the terminal report still lands. `run-job` sends its pid on macOS and Windows.

`programa --json list-workspaces` (or the `workspace.list` RPC) returns each workspace's
`jobs` array. Each job has `id`, `name`, `state`, `surface_id`, `pid`, and `ports`.
Programa automatically tracks listening TCP processes found by its port scanner. Their jobs
show the process name, PID and ports, and become `exited` when the process stops appearing
as a listener. An agent-owned listener can have a null `surface_id` when no terminal
owns its TTY. Commands reported by `run-job` have a null `pid` and an empty `ports` array.
Each workspace keeps its active jobs and up to eight recent outcomes for open surfaces or
workspace-level listeners.

### `program_status` on `surface.list` and `system.tree`

Every terminal surface entry carries `program_status`: the surface's OSC 7501 root record, or
`null` when it has none. `agent_state` keeps its three values; `program_status.state` is how a
client tells `done` and `error` from `idle`.

```json
"program_status": {"state": "done", "kind": null, "progress": null, "app": "claude-code", "has_message": true, "updated_at": 1759800000.0}
```

Record text is never on the wire. The object has no `msg`, no `title` and no child ids, because
any process in a Programa terminal can read the socket and the protocol forbids revealing record
contents back to programs. `has_message` says whether a message exists. `app` is the identifier
the program chose, limited to 1-32 characters of `A-Za-z0-9_.+-`.

## `surface.resolve_tty`

Finds the terminal surface attached to a tty, for CLI hooks that bind their caller by tty.

| Field | Type | Required | Notes |
|---|---|---|---|
| `tty` | string | yes | A `/dev/ttysNNN` path or the bare name (`ttys004`). |

Returns `{"workspace_id", "workspace_ref", "surface_id", "surface_ref"}` for the one matching
terminal surface. Errors: `invalid_params` when `tty` is missing or empty, `not_found` when no
terminal surface has that tty. The lookup changes no focus or selection.

## `surface.send_paste`

Delivers text to a terminal as one paste and never presses Return, so an agent prompt keeps it as
a draft. `surface.send_text` instead turns every newline into a Return key, which submits in agent
TUIs. While the foreground program has bracketed paste on (DEC mode 2004) the newlines are kept
inside the paste; otherwise they become spaces, so a shell gets one line and runs nothing. CLI:
`programa handoff`, which reads another pane with `surface.read_text` and pastes it as context.

| Field | Type | Required | Notes |
|---|---|---|---|
| `text` | string | yes | Must not be empty. |
| `force` | boolean | no | Paste even while a person has unsent typed input in the terminal. See "Text delivery: `draft_in_progress`". |
| `answer_prompt` | boolean | no | Paste even while the terminal's agent waits on a permission or sign-in prompt. See "Approval prompts: `agent_awaiting_approval`". |
| `surface_id` | string | no | Target terminal; defaults to the focused surface of the resolved workspace. |
| `workspace_id` / `window_id` / `tab_id` | string | no | Same resolution as `surface.send_text`. |

Returns `{"workspace_id", "workspace_ref", "surface_id", "surface_ref", "window_id", "window_ref"}`
plus `"queued": true` when the terminal was not attached yet. Errors: `invalid_params` for missing
or empty `text` or a non-terminal surface, `not_found` for an unknown workspace or surface,
`agent_awaiting_approval` when the terminal's agent waits on a permission or sign-in prompt,
`draft_in_progress` when a person has unsent typed input in the terminal. Runs on main like
`surface.send_text` and changes no focus or selection.

## `surface.send_if_unchanged`

Sends input only if the terminal still shows what the caller last read, so a reply decided from
one read cannot land on a prompt that replaced it. `surface.read_text` returns a `fingerprint`
next to `text`: the lowercase hex SHA-256 of the UTF-8 bytes of exactly that `text`. Pass it back
as `expected_fingerprint` with the same target and read params. The method reads the screen the
way `surface.read_text` does, compares, and sends in one main-thread pass, so no other socket
command or terminal update runs between the check and the input.

| Field | Type | Required | Notes |
|---|---|---|---|
| `expected_fingerprint` | string | yes | The `fingerprint` from `surface.read_text`. Compared case-insensitively. |
| `text` | string | no | Sent like `surface.send_text` (newlines become Return). |
| `keys` | array of string | no | Key names `surface.send_key` accepts, sent in order after `text`. |
| `lines` / `scrollback` | integer / boolean | no | Same meaning and bounds as `surface.read_text`; use the values from the read that produced the fingerprint. |
| `force` | boolean | no | Send even while a person has unsent typed input in the terminal. |
| `answer_prompt` | boolean | no | Send even while the terminal's agent waits on a permission or sign-in prompt. |
| `surface_id` | string | no | Target terminal; defaults to the focused surface of the resolved workspace. |
| `workspace_id` / `window_id` / `tab_id` | string | no | Same resolution as `surface.send_text`. |

At least one of a non-empty `text` or a non-empty `keys` is required. Returns
`{"fingerprint", "workspace_id", "workspace_ref", "surface_id", "surface_ref", "window_id",
"window_ref"}`. Errors:

- `mismatch`: the screen changed. Nothing was sent. `data` is `{"current_fingerprint", "surface_id"}`;
  read again before deciding what to send.
- `agent_awaiting_approval`: the fingerprint matched, but the terminal's agent waits on a permission
  or sign-in prompt. Nothing was sent. Checked after `mismatch` and before `draft_in_progress`. See
  "Approval prompts: `agent_awaiting_approval`".
- `draft_in_progress`: the fingerprint matched, but a person has unsent typed input in the terminal.
  Nothing was sent. A draft typed before the read still matches the fingerprint, so this is checked
  after `mismatch`. See "Text delivery: `draft_in_progress`".
- `invalid_params`: missing `expected_fingerprint`, no `text` or `keys`, a wrong-typed `text` or
  `keys`, `lines` not greater than 0, an unknown key name (`data.key`, checked before anything is
  sent), or a non-terminal surface.
- `not_found`: unknown workspace or surface.
- `internal_error`: the terminal is not attached yet or its text could not be read.

Changes no focus or selection.

## Text delivery: `queued`

`surface.send_text`, `surface.send_paste` and `agent.prompt` include `"queued": true` in the result when the target
terminal was not attached yet and the text went to its pending queue; it is delivered once the
terminal attaches. The field is absent or `false` when the text was written directly.

## Text delivery: `draft_in_progress`

When a person has typed into a terminal and not submitted it, Programa refuses to write socket text
there, so agent text never mixes into that half-typed line or submits it. `surface.send_text`,
`surface.send_key`, `surface.send_paste` and `surface.send_if_unchanged` return
`draft_in_progress` and send nothing. `programa send`, `send-key`, `send-panel`, `send-key-panel`
and `handoff` print one line saying so and exit non-zero, as do the tmux shim's `send-keys`,
`paste-buffer` and `respawn-pane`, which point at `programa send --force` since tmux has no such
flag. `agent.prompt` (`programa prompt-agent`) waits for the draft to end instead, within its own `timeout_ms`, and returns `draft_in_progress`
only when that budget runs out first (see "`agent.prompt` (#166)").

- A draft starts when the person types, pastes, drops a file, or commits IME or dictation text in
  that terminal. Command shortcuts, arrows and other function keys do not start one.
- It ends when the person presses Return, Ctrl+C or Ctrl+U, or 60 seconds after their last
  keystroke there. Shift+Return and Option+Return insert a newline in agent prompts, so they do not
  end it, and an Enter that only confirms an IME conversion does not end it either.
- While the surface's agent shows a prompt (it reported `blocked`), the person's first key answers
  the prompt and does not start a draft; keys after it do. Escape answers a prompt too and never
  ends a draft. A draft typed before the prompt appeared is still held once the prompt closes.
- Terminal replies (cursor reports, color queries, focus reports) and socket writes never count as
  typing. Each terminal has its own draft, so a draft in one pane never blocks another.

`data` is `{"surface_id", "surface_ref", "draft_age_ms", "expires_in_ms"}`: how long ago the draft
started, and how long until it stops holding writes if the person types nothing more. The message
names the surface, for example `surface:3 has unsent typed input; nothing was sent`.

Pass `"force": true` to write anyway. A forced write that contains CR or LF, or the `enter`/`return`
key, submits the person's text along with it, so the terminal stops holding writes afterwards. The
Settings toggle Agents > Protect Unsent Typing (`automation.holdAgentTextWhileTyping` in
[settings.json](settings-json.md)) turns the check off; drafts are still tracked while it is off.
The check and the write run in one main-thread pass, and a refusal changes no focus or selection.

## Approval prompts: `agent_awaiting_approval`

While the agent in a terminal waits on a permission or sign-in prompt, Programa refuses socket
writes there, so a script or another agent cannot answer it for the person. A single key answers
such a prompt (a digit or Enter picks an option, `y`/`n` or Escape and Ctrl+C deny), so every write
is refused, not only writes that submit. `surface.send_text`, `surface.send_key`,
`surface.send_paste`, `surface.send_if_unchanged`, `agent.prompt` and `review.send_comments` return
`agent_awaiting_approval` and send nothing. `agent.prompt` fails at once instead of waiting, and
`review.send_comments` keeps the comments pending.
`programa send`, `send-key`, `send-panel`, `send-key-panel`, `prompt-agent` and `handoff` print one
line saying so and exit non-zero, as do the tmux shim's `send-keys`, `paste-buffer` and
`respawn-pane`, which point at `programa send --answer-prompt` since tmux has no such flag.

- The kind of prompt comes from the agent's report. `agent.needs_input` with `kind: "permission"`,
  `agent.event` `request.opened`, an OSC 7501 root `blocked` record with `kind=permission` or
  `kind=auth`, and a blocked screen match from screen-based agent detection are refused.
- Questions are not refused: `agent.needs_input` with `kind: "question"` or no kind,
  `agent.event` `user-input.requested`, OSC 7501 `kind=question` or no kind, and
  `surface.report_agent_state` `blocked`. Claude Code's idle prompt reports as a question, so
  `agent.prompt` to an idle helper still sends.
- The refusal lifts when a trusted report says the agent left `blocked`, when the person presses a
  key at the prompt (Return, Escape, Ctrl+C, or any typed key), when a write with `answer_prompt`
  is delivered, when `surface.clear_agent_state` runs, when the agent's hooks clear its state as it
  exits, when Programa's shell integration reports over the socket that the shell is back at its
  prompt (if the agent's hooks still show it `blocked`, the prompt mark the shell prints next ends
  it), and while the setting below is off. A shell prompt report from before the prompt appeared
  does not count, and a printed prompt mark alone never ends it. There is no timer: a prompt left alone for an hour
  still needs the person. `workspace.reset_sidebar` clears the badge but keeps a showing permission
  or sign-in prompt refused until one of these events.
- Trusted reports are the socket reports (hooks, `surface.report_agent_state`, `agent.event`) and
  [signed](program-status.md#signed-reports) OSC 7501 reports. Screen-based agent detection reads
  printed text, so it lifts only a refusal that nothing but screen detection reported.
  Any report can start a refusal, but an unsigned OSC 7501 report never lifts one: text printed in
  the pane can forge it. An unsigned `working`, `idle` or `state=clear`, a printed shell prompt
  mark and a terminal reset still move or clear `agent_state`, so `agent_state` can read `working`
  while writes are still refused. The reverse holds too: an unsigned `blocked` in `agent_state`
  does not keep a refusal up once a trusted report or `surface.clear_agent_state` lifts it. A program that prints its own unsigned status, or a hooked agent
  inside plain SSH, stays refused after its prompt closes until the person presses a key, a write
  passes `answer_prompt`, or another event above happens.
- A later `question` or kindless `blocked` report does not replace a showing permission or
  sign-in prompt.
- Any socket client can still lift the refusal by reporting the agent as `working` or `idle`, or
  by calling `surface.clear_agent_state`. The refusal stops agents that respect the error; it is
  not a boundary between clients of the same socket.
- A new `blocked` report re-arms it, so a second permission request in the same turn is
  protected again.

`data` is `{"surface_id", "surface_ref", "prompt_kind", "prompt_age_ms", "agent_state_source",
"stale"}`. `prompt_kind` is `"permission"` or `"auth"`. `prompt_age_ms` is how long the prompt has
shown. `agent_state_source` is the surface's `agent_state_source` (`hooks`, `inferred`, `program`,
or null), and `stale` is true when that report is old enough for the sidebar to dim it. The
message names the surface, for example `surface:3 is waiting on an approval prompt; nothing was
sent`. `review.send_comments` carries only the first four fields, for its source terminal, and has no
`answer_prompt`.

Pass `"answer_prompt": true` (`--answer-prompt` in the CLI) to write anyway, and only when the
person asked for it. `force` does not answer a prompt: a write that meets both a prompt and a draft
needs both flags, and the prompt is checked first. `surface.send_if_unchanged` checks `mismatch`
before both. The Settings toggle Agents > Protect Approval Prompts
(`automation.protectApprovalPrompts` in [settings.json](settings-json.md)) turns the check off;
prompts are still tracked while it is off. This is a floor, not a guarantee: an agent that reports
no state, or a prompt Programa does not hear about (for example inside tmux), is not protected.

## `agent.prompt` (#166)

Submit a prompt to an agent surface and wait for it to finish, in one request — built on
`surface.send_text`'s injection path plus `surface.wait`'s `agent_state` condition. CLI: `programa
prompt-agent`.

Request params:

| Field | Type | Required | Notes |
|---|---|---|---|
| `workspace_id` / `surface_id` | string (id or ref) | no | Same resolution as other `surface.*` methods; defaults to the current workspace's focused surface. |
| `text` | string | yes | The prompt. Enter is always submitted after it (trailing whitespace/newlines in `text` are trimmed first, so this never sends a stray blank line) — callers don't pass their own line ending. |
| `timeout_ms` | int | no | Overall budget for the agent to finish. Default `120000`. Also accepts `timeout`. |
| `working_grace_ms` | int | no | How long to wait for the agent to report it started working before giving up on observing that transition, capped by the remaining overall `timeout_ms` budget. Default `3000`. |
| `force` | boolean | no | Send right away even while a person has unsent typed input in the surface. Without it the call waits for that input to be submitted or cleared first (step 0 below; see "Text delivery: `draft_in_progress`"). |
| `answer_prompt` | boolean | no | Send even while the agent waits on a permission or sign-in prompt. Without it the call fails at once with `agent_awaiting_approval` (step A below). |

Response (`ok: true`):

```json
{
  "id": "1",
  "ok": true,
  "result": {
    "workspace_id": "...", "workspace_ref": "workspace:1",
    "surface_id": "...", "surface_ref": "surface:2",
    "window_id": "...", "window_ref": "window:1",
    "working_observed": true,
    "final_state": "idle"
  }
}
```

`warning` is present (success, not an error) when the surface never reported any `agent_state` at
all — neither before the prompt was sent nor during the grace window — which usually means agent
hooks were never installed for this surface.

When a person's draft held the prompt (step 0), the result also carries `held_ms`, the time spent
waiting for the draft to end, and `settle_ms`, the time spent letting the person's own turn go
first. Both are absent when the prompt was sent right away.

### Semantics (phased, event-driven except the draft hold)

A. **Refuse at an approval prompt.** If the agent waits on a permission or sign-in prompt, the
   call fails at once with `agent_awaiting_approval` and nothing is sent; it never holds for a
   prompt. Each main-thread hop of step 0 checks this before it reads the draft, so a prompt that
   appears while the call holds or settles refuses it too. `answer_prompt: true` skips this step.
0. **Hold for a person's draft.** If a person has unsent typed input in the surface, nothing is
   sent yet. The app re-reads the draft every 100 ms on the request's own connection thread. A
   closed surface resolves with `outcome: "closed"`, and a disconnected client ends the wait.
   - If `timeout_ms` runs out while the person is still drafting, the call fails with
     `{"code": "draft_in_progress", "data": {"held_ms", "timeout_ms", "surface_id", "surface_ref"}}`, and the
     prompt was never sent.
   - Once the draft ends (Return, Ctrl+C, Ctrl+U, or 60 seconds without a keystroke), the call
     settles: it waits up to `min(working_grace_ms, 1500)` ms for a `working` report, since one
     arriving now belongs to the turn the person just submitted. If `working` is seen (or the
     surface already reports it), it waits for `idle` within the remaining budget. If the budget
     runs out first, the call fails with `draft_in_progress` (`data` also carries `settle_ms`)
     and the prompt was never sent.
   - Then one main-thread hop re-reads the draft. If the person started typing again, the call
     goes back to holding; otherwise step 1 runs in that same hop, on the remaining budget.

   `draft_in_progress` and `agent_awaiting_approval` always mean nothing was sent, and `timeout`
   always means the prompt was sent. `force: true` skips this step.
1. **Send + register, atomically.** The text is sent via the exact same path
   `surface.send_text` uses, and — inside that *same* main-thread hop — the surface's
   `agent_state` at that instant is captured and a watcher for the next `working` transition is
   registered via `AgentStateWaitRegistry`. This closes the race where a hook reacts to the
   injected text before a separately-registered watcher would exist (the same atomic
   check+register pattern `surface.wait` uses).
2. **Grace window (`working_grace_ms`).** Wait for the `working` transition, capped by the
   remaining overall `timeout_ms` budget.
   - Observed → go to step 3.
   - Not observed by the time the grace window or overall deadline elapses → there is nothing
     further useful to wait for, so resolve immediately using whatever `agent_state` the surface
     already has (`working_observed: false`). This is deliberately not a timeout error: a prompt
     can finish faster than the grace window, or a hook simply may not fire for a trivial prompt.
3. **Wait for idle.** Having observed `working`, wait — for the *remaining* overall
   `timeout_ms` budget — for `agent_state` to reach `idle` (the same no-state-is-idle rule as
   `surface.wait` applies: a hook that clears its own state on session end also counts).
   Resolves with `working_observed: true`. As in `surface.wait`, `idle` does not count while the
   surface shows a prompt the person has not answered, so a printed `idle` during a permission
   prompt keeps the call waiting until the prompt closes. The settle in step 0 waits for `idle`
   the same way.
4. **Timeout.** If step 3's wait exceeds the remaining budget, the call fails with
   `{"code": "timeout", ...}` — the agent started working but never finished in time.

If the surface was already `working` when the prompt was sent (e.g. a second prompt queued while
one is running), step 2 is skipped entirely and the call goes straight to step 3.

## Review Panel (`review.*`, docs/plans/diff-review-panel.md)

Agent diff review panel: a panel beside a terminal surface showing its worktree diff
(uncommitted changes, or vs a branch merge-base), with line comments that get sent back into
the terminal's input as `path:start-end — text`. CLI: `programa review open|refresh|comment|send`.

### `review.open`

Opens a review panel split beside a terminal surface, only when the `app.reviewPanel` setting is `agentsToo`. Under `onDemand` (the default) and `never` it opens nothing and fails with `disabled`. Mirrors `markdown.open`'s param/response
shape, plus a `focus` param (default `false` — this command never activates the app or moves
focus unless the caller explicitly opts in).

| Field | Type | Required | Notes |
|---|---|---|---|
| `surface_id` | string (id or ref) | no | Source terminal surface to review + split from. Defaults to the focused surface. Its `panelDirectories` entry supplies the git working directory. |
| `workspace_id` / `window_id` | string | no | Same resolution as other `surface.*`/`markdown.*` methods. |
| `mode` | string | no | `"uncommitted"` (default) — diff vs `HEAD`, includes uncommitted changes. `"branch"` — diff vs merge-base with `base_branch` (falls back to local `main`, then `master`, if the requested base doesn't resolve). |
| `base_branch` | string | no | Only used when `mode: "branch"`. Default `"origin/main"`. |
| `direction` | string | no | Split direction, default `"right"`. |
| `focus` | bool | no | Default `false`. Only when `true` does this command activate the app/window and move pane focus to the new panel. |

Response (`ok: true`): `opened: true`, `window_id/_ref, workspace_id/_ref, pane_id/_ref, surface_id/_ref` (the new
review panel), plus `source_surface_id/_ref` (the terminal being reviewed), `mode`,
`base_branch`, `file_count`, and `diffable_file_count`.

When the diff is empty nothing opens: the response is `{"opened": false, "reason": "empty",
"source_surface_id/_ref", "mode", "base_branch", "file_count": 0, "diffable_file_count": 0}`.

Errors: `disabled` (`app.reviewPanel` is `onDemand` or `never`; the data carries `setting` and
`value`), `not_found` (no focused surface / source surface not found), `invalid_params` (bad
`mode`/`direction`), `unavailable` (resolved directory isn't inside a git worktree).

### `review.refresh`

Re-runs the diff for an existing review panel. `surface_id` (the review panel's own id) or
workspace-focused-review-panel fallback. Response: `{"file_count": N, "diffable_file_count": M,
"generated_at": <unix ts>}`. Never activates the app or moves focus.

### `review.comment.add` / `review.comment.remove` / `review.comment.list`

Pure in-memory comment metadata on a review panel, addressed by `surface_id` (the review panel).
`add` takes `file_path` (repo-relative), `start_line`/`end_line` (1-based, new-file line
numbers), `text` -> `{"comment_id": "..."}`. `remove` takes `comment_id` -> `{"ok": true}`.
`list` -> `{"comments": [{"id", "file_path", "start_line", "end_line", "text", "created_at",
"is_stale"}]}` — `is_stale` is `true` when a refresh could no longer find that file/line range
(the comment is never dropped, only flagged).

### `review.send_comments`

Serializes every pending comment (`path:start-end — text`, one per line, file-then-line order)
and sends it into the *source* terminal surface via the same path `surface.send_text` uses (with
Enter submitted after, like `agent.prompt`), then clears the sent comments.

| Field | Type | Required |
|---|---|---|
| `surface_id` | review panel id/ref | yes (or workspace-focused fallback) |
| `preamble` | string | no — override the default "Code review comments" preamble |

Response (`ok: true`): `{"sent_count": N, "target_surface_id"/"_ref": "..."}`. Sending zero
pending comments is a no-op (`sent_count: 0`), not an error.

While the source terminal's agent waits on a permission or sign-in prompt, the call fails with
`agent_awaiting_approval`, sends nothing and keeps every comment pending. `data` is
`{"surface_id", "surface_ref", "prompt_kind", "prompt_age_ms"}` for the source terminal. There is
no `answer_prompt` here: the person answers the prompt in that pane, then the comments are sent
again. The panel's Send to agent button refuses the same way and says why. The
`automation.protectApprovalPrompts` setting turns this off too. See "Approval prompts:
`agent_awaiting_approval`".

## Socket Event Subscriptions (#167)

`subscribe` upgrades the calling connection to receive pushed events — agent state changes
(#164), coalesced surface output, workspace lifecycle changes, and agent prompts for user
input — instead of the caller polling `surface.list`/`workspace.list`. Written before
implementation, per the issue's ask that backpressure/disconnect semantics be specified up front.

**This is not the front door.** `surface.wait` (one-shot conditions) and `agent.prompt` (submit +
wait) cover the common "wait for one thing" case in a single request/response round trip with no
queue/backpressure/reconnect model to manage. `subscribe` is for consumers that need *many*
events over time — dashboards, orchestrators, the menu bar of another machine — so a casual
caller never has to touch subscription machinery. CLI: `programa watch-events` (also positioned
as the advanced path, not the default way to wait for something). Its flags pick the classes:
`--agent-state`, `--workspace-lifecycle`, `--needs-input` and `--output <surface_id,...>`.
`programa watch-events --needs-input` alone prints only `needs_input` frames (plus any
`dropped` frame), for bridges that act only on agents waiting for the user.

Event routes from `programa.json` consume the same `agent_state`, `needs_input` and
`workspace_lifecycle` events inside the app, whether or not any client subscribes (see "Event
routes" below).

### `subscribe`

| Field | Type | Required | Notes |
|---|---|---|---|
| `classes` | array of string | yes | Any of `agent_state`, `output`, `workspace_lifecycle`, `needs_input`. Non-empty. |
| `surface_ids` | array of string (id or ref) | required iff `classes` includes `output` | `output` is opt-in per surface — broadcasting every surface's output to every subscriber by default would be prohibitively expensive. |

Response (`ok: true`): `{"subscription_id": "...", "classes": [...], "surface_ids": [...],
"max_queued_events": 256}`. A second `subscribe` on the same connection replaces the first
subscription (a connection has at most one).

### `unsubscribe`

No params. Tears down any live subscription on the calling connection; `ok: true` even if there
wasn't one, so a client doesn't need to track whether it subscribed.

### Event frames

Pushed events are **not** wrapped in the usual `{"id", "ok", "result"}` v2 envelope (there is no
request they're a response to) — each is its own single-line JSON object with an `"event"` key:

```json
{"event": "agent_state", "workspace_id": "...", "surface_id": "...", "state": "working", "source": "hooks", "ts": 1737590400.123}
{"event": "output", "workspace_id": "...", "surface_id": "...", "text": "new terminal output...", "ts": 1737590400.223}
{"event": "workspace_lifecycle", "kind": "renamed", "workspace_id": "...", "title": "new title", "ts": 1737590400.323}
{"event": "needs_input", "workspace_id": "...", "surface_id": "...", "kind": "question", "provider": "claude-code", "title": "Claude Code", "body": "Which branch should I rebase onto?", "ts": 1737590400.423}
{"event": "dropped", "count": 7}
```

- `agent_state.state` is `null` for a transition to "no state" (clear/reset) — same value shape
  as `surface.wait`'s `agent_state` result.
- `agent_state.source` is the same additive `"hooks" | "inferred" | null` sibling documented
  under `surface.wait`'s `agent_state` condition above (screen-manifest detection,
  docs/plans/screen-manifest-detection.md) — `null` iff `state` is `null`.
- `agent_state.program_status` is present only when `source` is `"program"`, with the same object `surface.list` returns. Frames fire when the presence changes, so a `done` to `error` change is delivered although both read `agent_state: "idle"`.
- `needs_input` fires once per `agent.needs_input` call, after its notification is posted, so
  `notification.list` already holds the matching entry. It fires whatever the agent-state
  precedence decides: also while OSC 7501 owns the surface's presence, and also when the
  surface is already `blocked`. `kind` and `provider` echo the call's params, and `title`,
  `subtitle`, and `body` are the posted notification's text (`title` includes the surface's
  custom title suffix, as in `notification.list`). A key whose value is empty or absent is
  omitted. The text comes from the hook's call and never from OSC 7501 record contents.
- The `agent_state` `"blocked"` frame for the same prompt may come from `source: "program"`
  (OSC 7501) or `"hooks"`, or not at all when the presence does not change, so pair
  `needs_input` with `agent_state` by `surface_id` rather than by order or source.
- `output.text` is the *newly appended* tail since the last tick for that surface, capped at
  4000 characters — never the full buffer, and never per-byte (see Backpressure below).
- `workspace_lifecycle.kind` is `created`, `closed`, or `renamed`. `renamed` fires only from the
  explicit rename entry point (tab-bar rename, `workspace.rename`) — not from automatic
  shell-title updates, which would otherwise flood subscribers on every `cd`.

### Backpressure

Each subscription owns a bounded, **drop-oldest** queue of **256 events**, drained on its own
dedicated serial dispatch queue — never on the thread that mutated app state (agent-state
mutation, output polling), so a slow or blocked client socket write never stalls a telemetry
mutation or the main thread. When the queue is full and a new event arrives, the oldest queued
event is evicted to make room (a client that's falling behind gets the *freshest* events, not a
growing backlog). Every time this happens, a `{"event": "dropped", "count": N}` frame is spliced
in ahead of the next real frame, so a client that sees one knows it may have missed events and
should re-sync current state with `surface.list`/`workspace.list` (frames carry `surface_id`/
`workspace_id` specifically so that re-sync is cheap and targeted).

`output` events are coalesced on a shared ~100ms poll tick across all watched surfaces (see
`TerminalController.v2StartOutputPollLoopIfNeeded`) — reusing the same point-in-time text read
`surface.wait`'s `pattern` condition uses, since Ghostty doesn't expose a push-based
"content changed" callback at the app layer. One thread total drives this regardless of
subscriber/surface count, and it is a no-op tick whenever nothing is being watched.

### Disconnect

The first failed `write()` (client gone) tears the subscription down immediately and unregisters
it from the broadcaster — no further events are enqueued for it. A connection's read loop
(`TerminalController.handleClient`) also unconditionally tears down any attached subscription
before closing the socket, covering client-initiated close and app shutdown alike. There is no
server-side cap on concurrent subscriptions.

## `worktree.*` / `layout.*` (docs/plans/worktree-and-layouts.md)

Native git worktree workflow + named layout configs. All
seven methods parse/validate params off-main; the actual git/filesystem I/O runs inside
`GitWorktreeManager`/`ProgramaLayoutStore` (blocking by construction, same pattern as
`GitMetadataProber`); `v2MainSync` is used only around the final `tabManager.addWorkspace` /
`closeWorkspace` mutation, matching `workspace.create`'s existing shape. None of the seven steal
focus by default — `worktree.create` and `worktree.open` accept an opt-in `focus: bool` (default
`false`), gated through the existing `v2FocusAllowed()`/`focusIntentV2Methods` mechanism.

### `worktree.create`

| Field | Type | Required | Notes |
|---|---|---|---|
| `repo` | string | yes | Any directory inside the repo; resolved via `git rev-parse --show-toplevel`. |
| `branch` | string | yes | Checked out if it already exists locally; otherwise created from `base`. |
| `base` | string | no | Ref to branch a new `branch` from. Default `HEAD`. Ignored if `branch` already exists. |
| `path` | string | no | Default `<worktrees.directory>/<repo-name>/<branch-slug>` (`worktrees.directory` setting, default `~/.programa/worktrees`). |
| `layout` | string | no | Name of a saved layout (`layout.save`) to apply into the new workspace, baseCwd = the worktree root. |
| `focus` | bool | no | Default `false`. |
| `wait_for_setup` | bool | no | Default `false`. Hold the reply until the repository's `worktreeSetup` copy and script have finished, so an agent started next finds its files and dependencies. Bounded by the script's `timeoutSeconds` (at most 1800). |

Result: `{"worktree": {"path", "branch", "repo"}, "workspace_id", "workspace_ref", "window_id", "window_ref", "provision": {...}}`.

`provision` reports the [`worktreeSetup`](programa-json.md#worktreesetup) run: `state` is `pending`,
`copying`, `setting_up`, `done`, `failed` or `skipped`. `skipped` carries a `reason`
(`not_configured`, `invalid_config`, `not_trusted`, `untrusted_ref` for an existing branch or a
base outside the main checkout's history, including an unmerged local branch, `no_main_checkout` for a bare repository). Without
`wait_for_setup` the state is whatever the run has reached when the reply is sent; the outcome
also appears in the workspace's sidebar log. `done` and `failed` carry a `copy` object
(`copied_files`, `copied_entries`, `skipped_existing_files`, `missing`, `problems`). `failed`
carries a `reason` (`exit_status`, `timed_out`, `launch_failed`, `copy_limit_exceeded`, `ignore_check_failed` when git could not say which files
the new worktree ignores), and
`setting_up` and a failed script carry `log_path`. The script's output is never in the reply;
read it from `log_path`.

Errors: `not_a_git_repo`, `branch_checked_out` (pre-detected via `git worktree list --porcelain`,
not git's error text), `worktree_path_exists`, `layout_not_found`, `git_command_failed`.

### `worktree.open`

| Field | Type | Required | Notes |
|---|---|---|---|
| `repo` | string | yes | Same resolution as `worktree.create`. |
| `path` | string | one of path/branch | Absolute or relative worktree path. |
| `branch` | string | one of path/branch | Matched against `git worktree list`. |
| `focus` | bool | no | Default `false`. |

Idempotent: if the worktree is already open as a workspace, returns that `workspace_id` instead
of creating a duplicate. Result shape matches `worktree.create`. Errors: `invalid_params`,
`worktree_not_found`.

### `worktree.remove`

| Field | Type | Required | Notes |
|---|---|---|---|
| `repo` | string | yes | |
| `path` / `branch` | string | one required | |
| `force` | bool | no | Only overrides git's dirty-worktree refusal; never passed for any other reason. Never deletes the branch. |

Result: `{"removed": true, "closed_workspace_id"?}`. Closes the associated workspace if it was
open. Errors: `invalid_params`, `worktree_not_found`, `worktree_dirty`, `git_command_failed`.

### `worktree.list`

`{repo?}` -> `{"repo", "worktrees": [{"path", "branch", "head", "is_open", "workspace_id"?, "workspace_ref"?}]}`.
Errors: `not_a_git_repo`.

### `layout.save`

`{name, force?}` -> `{"name", "path"}`. Captures the current workspace via
`Workspace.captureCustomLayout()` (pane/split tree, cwds — not
command/env/focus, which have no live "what's running" signal). Errors: `already_exists`
(unless `force`), `invalid_name`, `no_active_workspace`.

### `layout.apply`

`{name, workspace_id?, cwd?}` -> `{"workspace_id", "workspace_ref", "window_id"?, "window_ref"?}`.
If `workspace_id` is omitted, creates a new (never-focused) workspace first with `cwd` (or its
own default cwd), then applies the layout into it — the same `Workspace.applyCustomLayout`
engine `programa.json` layouts already use, so relative `cwd`s in the saved layout resolve
against the new workspace's root. Errors: `not_found`.

### `layout.list`

`{}` -> `{"layouts": [{"name", "saved_at"}]}`.

## `storage.*`

Disk usage of linked git worktrees and developer caches, with guarded cleanup. Backs `programa storage
scan|clean`. Both methods run off-main: git and the size walk run on the socket thread, and
`v2MainSync` only snapshots the directories open in workspaces. Neither fetches from the network
or calls `gh`.

Repos are found from every workspace's current directory and panel directories, plus the
worktrees under the `worktrees.directory` setting (`<dir>/<repo>/<branch-slug>`). For each repo
the main worktree is skipped. A worktree counts as merged when its HEAD is an ancestor of the
remote default branch (`origin/HEAD`, else `origin/main`, else `origin/master`, as last fetched)
or, when it is clean, when its branch's upstream is `[gone]` (a squash-merged, deleted remote
branch). Sizes are allocated bytes, not following symlinks; a walk stops after 30 seconds per
worktree and reports `size_partial: true`.

A worktree is removable only when all of these hold, checked in this order; the first that fails
is its `blocker`:

| `blocker` | Meaning |
|---|---|
| `external` | Not under `worktrees.directory`. Only `storage.clean` with `include_external: true` waives this. |
| `status_unknown` | git could not report the dirty, ignored-file or merged state. |
| `dirty` | Modified or untracked (not ignored) files. |
| `env_files` | Ignored `.env*` files outside `node_modules/`, including ones inside an ignored folder such as `build/`. `git worktree remove` deletes ignored files, and these are often the only copy of local secrets. No flag overrides this. |
| `ignored_files` | Background monitor only: ignored files outside rebuildable build and dependency folders (`node_modules`, `.build`, `build`, `dist`, `.next`, `.nuxt`, `.turbo`, `.cache`, `target`, `Pods`, `DerivedData`, `.gradle`, `coverage`, `__pycache__`, `.venv`, `venv`), such as a `.dev.vars`, a local database or a nested clone. The monitor deletes without asking, so it keeps these. `storage.scan` and `storage.clean` never return it, because a manual clean previews what it removes. |
| `not_merged` | Not merged by the rule above. |
| `open_in_workspace` | A workspace or panel directory is the worktree or inside it. |
| `process_running` | A process's current directory is the worktree or inside it. |
| `recently_used` | Its git `index`, `HEAD` or `logs/HEAD` changed within `worktrees.autoRemoveAfterHours` (default 24), or could not be read. |

Removal is `git worktree remove` without `--force`; branches are never deleted. The background
monitor applies the same rules every 6 hours when `worktrees.autoRemoveMerged` is on (default),
never to external worktrees, and also keeps worktrees with `ignored_files`.

### `storage.scan`

`{}` -> `{"worktrees": [{"repo_root", "path", "branch", "size_bytes", "size_partial",
"last_modified", "programa_created", "dirty", "ignored_env_files", "ignored_files", "merged",
"open_in_workspace", "process_running", "removable", "blocker"}], "total_bytes", "reclaimable_bytes"}`.
`removable`/`blocker` use the `storage.clean` rules with its default params (external worktrees
excluded, grace period applied), so a worktree the scan calls removable is one
`storage.clean` with `dry_run` lists. `ignored_files` reports ignored files outside rebuildable
folders; only the background monitor keeps a worktree for them. `last_modified` is ISO 8601 or
`null`; `branch`, `dirty`, `ignored_env_files`, `ignored_files`, `merged` and `blocker` may be
`null`.

The result also includes `caches`, an array of `{"id", "category", "title", "path", "size_bytes",
"size_partial", "last_used", "auto_cleanable", "blocker"}`. Categories are `xcode`, `android`
and `packages`; `path`, ISO 8601 `last_used`, and `blocker` may be `null`. `cache_totals` maps each
category to `{"total_bytes", "reclaimable_bytes", "size_partial"}`. Reclaimable cache bytes count
only automatic items without blockers. Worktree totals retain their worktree-only meaning.

Xcode includes DerivedData, unavailable simulators, CoreSimulator caches and older DeviceSupport
versions. Android includes Gradle caches, older wrapper distributions, safe project build output
and system images unused by AVDs. Packages includes Bun, npm, pnpm and Yarn caches. Node modules,
AVDs, available simulators, Xcode archives, Products and UserData are excluded. The newest
DeviceSupport folder per platform and newest Gradle distribution are excluded. Running tools
block their cache cleanup (`xcode_running`, `gradle_running`, `install_running`); booted simulators
block simulator cleanup. Unknown safety state keeps the item.

Package cache paths must have a recognizable cache or store component and cannot be a broad
shared cache root or lie inside a repository. Uncertain custom locations and failed tool path
queries are omitted. Yarn Berry is offered with an installed Yarn only when its version and
global cache location can be verified; a Classic or unrecognized Yarn installation leaves it
untouched. Without the manager executable, known cache locations use filesystem cleanup.

### `storage.clean`

| Field | Type | Required | Notes |
|---|---|---|---|
| `dry_run` | bool | no | Default `true`: report what would be removed without removing it. |
| `include_external` | bool | no | Default `false`. Also remove worktrees outside `worktrees.directory` that meet every other rule. |
| `ignore_grace_period` | bool | no | Default `false`. Skip the `recently_used` check, e.g. right after merging. |
| `categories` | string[] | no | Cache categories to include: `xcode`, `android`, `packages`. Default none. |
| `items` | string[] | no | Cache item ids. Restricts selected categories to these ids; without categories, selects matching ids across categories. |
| `paths` | string[] | no | Absolute directories. Restrict worktree removal to worktrees equal to or inside any directory. Does not restrict caches. Default unrestricted. |

Result: `{"removed": [path], "kept": [{"path", "blocker", "message"?}], "reclaimed_bytes",
"dry_run"}`. With `dry_run`, `removed` and `reclaimed_bytes` describe what would be removed.
Before removing, the open-workspace and process checks run again; a worktree git refuses to
remove is kept with `blocker: "git_refused"` and git's `message`.

The result also includes `caches_removed` (cache item objects), `caches_kept` (cache item objects
with the keeping reason in `blocker`) and `caches_reclaimed_bytes`. Dry runs report candidates
without deleting. Cache cleanup revalidates each candidate and running-tool blockers before
removing it; package managers use their own cleanup command when available. Explicit category
or item selection includes manual-only caches. The background pass, controlled independently by
`storage.autoCleanCaches` (default `true`), removes only unblocked automatic items every 6 hours.
DerivedData, Gradle build/transforms caches and package caches require 14 idle days for automatic
cleanup; pnpm prune, unavailable simulators and CoreSimulator caches are always automatic.

## `agent.detection.*` (docs/plans/screen-manifest-detection.md)

Backs the `programa agent-detection` CLI command (`list`/`scaffold`/`test`), which lets users
author their own screen-manifest for an agent programa doesn't ship a bundled manifest for.
`AgentManifestLoader` loads bundled manifests (`Resources/AgentDetection/*.json`) plus any user
override at `~/.config/programa/agent-detection/<agent-id>.json`; an override fully replaces the
bundled manifest for that agent id -- no field merge. `scaffold` itself has no dedicated method
-- it reuses `surface.read_text` for the screen capture and writes the starter file client-side,
but calls `agent.detection.list` first when scaffolding one of the eight bundled agent ids (see
below), to seed the new file from the bundled manifest's own patterns.

### `agent.detection.list`

`{}` -> `{"manifests": [{"agent", "display_name", "source", "process_names", "ambiguous_process_names", "screen_patterns", "shadows_bundled", "states"}]}`.
`source` is `"bundled"` or `"override"`. `shadows_bundled` is `true` when an override exists for
one of the eight ids in `AgentManifestLoader.bundledAgentIds` -- i.e. this entry silently
replaced a working bundled manifest. `screen_patterns` is the list of regex strings from
`recognize.screen_patterns` in the manifest, included so `agent-detection scaffold --force`
can preserve seeded screen patterns from the bundled manifest. `states` is the full state-rule
list (`bucket`, `priority`, `anchor_last_n_lines`, `patterns`, `confidence`, `source_notes`),
included so `agent-detection scaffold --force` can seed a forced override from what's currently
loaded instead of writing a blank manifest over a working one.

The result also carries `rejected`: manifest files that were not loaded because a pattern does
not compile, as `[{"agent", "path", "reason"}]`. It is empty when every manifest loaded, and
tells an author why their override is not active.

### `agent.detection.classify`

| Field | Type | Required | Notes |
|---|---|---|---|
| `workspace_id` / `surface_id` | string | no | Same resolution as `surface.read_text`; defaults to the focused surface. |
| `agent` | string | no | Test one manifest's state patterns directly, bypassing recognition -- the authoring shortcut right after `scaffold`, before `recognize.screen_patterns` is filled in. Omit to run the real recognition path (checks every loaded manifest's `recognize.screen_patterns` against the current screen, first match wins) the same way live detection would. |

Result: `{"requested_agent", "recognized_via" ("explicit"|"screen_pattern"|null), "agent", "display_name", "bucket", "confidence", "matched_pattern", "workspace_id"?, "surface_id"?}` (all
null when nothing was recognized/classified). Errors: `not_found` (unknown `agent`), plus
whatever `surface.read_text` can return for the target surface.

## `agent.spawn`

Starts an agent in a new workspace. A nested-workspace spawn returns `agent_id`,
`workspace_id`, `workspace_ref`, `pane_id`, `pane_ref`, `surface_id`, `surface_ref`, `focused`
and `agent`; `pane_id` and `pane_ref` identify the pane hosting the spawned terminal, so
callers can target it without a separate lookup. The new workspace is created without taking
focus.

A separate-worktree spawn waits for the repository's
[`worktreeSetup`](programa-json.md#worktreesetup). If it fails, the agent is not started and the
call fails with `setup_failed`. The worktree and its workspace are kept: the error data holds the
`provision` fields (`reason`, `log_path` for a failed script) plus `workspace_id`,
`workspace_ref` and `worktree` (`path`, `branch`, `repo`).

## `agent.ask` / `agent.ask.close`

An agent asks its owner to decide through a card in Ultra (Global) on the Mac and the paired
iPhone. `programa ask` and `programa close-ask` call these from inside the agent's terminal.
Both validate their params off the main thread, then bind and update the card in one short
main-thread pass. Neither changes focus or selection.

The binding is per terminal, not per process: the socket's peer process must be the terminal's
own process or one of its descendants, checked by walking its parents and confirming afterwards
that the pid still belongs to the same process. Anything running in that terminal can therefore
ask, or close an ask, for it; nothing in another terminal can.

| Param | Type | Required | Notes |
|---|---|---|---|
| `workspace_id` / `surface_id` | string (UUID) | yes | The calling terminal, as UUIDs (refs are refused). A peer outside it gets `permission_denied`. |
| `question` | string | `agent.ask` | At most 1024 bytes, not starting with `/`, no control or invisible characters other than newline and tab. |
| `options` | array of strings | `agent.ask` | 2 to 5 distinct options, each one line of at most 200 bytes that starts with a letter or digit, has no run of more than 3 spaces, contains no control or invisible characters, and is not one of Ultra's own button labels in English or Japanese (Ship, Hold, Allow, Deny, Send It, Start, Dismiss, Cancel, Don't Send, Show Me, Open Workspace). |
| `ask_id` | string | `agent.ask.close` | The id `agent.ask` returned. |

`agent.ask` returns `{"ask_id", "workspace_id", "surface_id"}` at once; it does not wait for the
answer. When the owner picks an option, Programa types it into that terminal as the agent's next
message, but only if the terminal still runs the agent session that asked and the agent waits
at its prompt. Otherwise the card settles with the reason and nothing is typed. A newer ask from
the same terminal marks the open one replaced, and a new turn from that terminal's agent (it was
answered in the terminal) marks it superseded. A terminal may open one ask per second, and at
most 8 asks are open across terminals; past either limit the call fails with `limit_reached`.
`unavailable` means no hook-reported agent session runs in that terminal, so
there is nothing to reply to.

`agent.ask.close` settles an open ask as closed and returns `{"ask_id", "closed"}`; `closed` is
false when the ask had already settled some other way (answered, replaced, dismissed).

On Windows both methods go over the control pipe. The terminal is named by the ids its environment
holds (`PROGRAMA_WORKSPACE_ID` and `PROGRAMA_SURFACE_ID`, `workspace-<hex>` style) or by UUIDs, and the
pipe's client process (`GetNamedPipeClientProcessId`) must descend from that terminal's shell, its
start time confirmed; a `_caller_pid` the client sends is replaced. The card shows in Ultra and on
the paired iPhone, as on macOS, and asks live in memory, so restarting the app drops them.

## `browsee.trust_key`

`programa browsee mcp` calls this from inside an agent's terminal to vouch for that terminal to
browsee, when "Trust Programa panes" is on in browsee (see [browsee.md](browsee.md#trusted-panes)).
It vouches only on a socket in `programaOnly` mode. In any other mode a process that never ran in
a terminal can type into one and start the CLI there, so the method answers `unavailable` with
`data.reason` `socket_mode` before it looks at the terminal. The caller is the process that opened the socket connection, as Programa recorded it when the
connection was set up: it must still be running and must be the terminal's own process or one of
its descendants. The terminal's own process is the one Programa started for it, recorded with its
start time then and saved with the terminal. A terminal restored after a relaunch vouches only while
the process under the saved process id still has that start time. A peer outside the terminal gets
`permission_denied`. A peer that has exited, before or during the check, gets `unavailable`, even
if another process now has its process id, and so does a terminal whose process has exited or
whose agent was interrupted.
Programa then checks the code signature of the running browsee and asks it for a single-use key
for the pane. The method changes no focus or selection and reads the terminal on the main thread
only to find its process, state and title; browsee is asked off the main thread, for at most one
second.

| Param | Type | Required | Notes |
|---|---|---|---|
| `surface_id` | string (UUID) | yes | The calling terminal. |

It returns `{"key", "pane_id"}`: 64 hex digits that work once within 60 seconds, and browsee's
name for the pane, `programa-<surface id>`. browsee trusts the key only for a connection whose
session is that `pane_id`. For a terminal named by the id it had before a relaunch, `pane_id`
carries its current id. `not_found` means the terminal is gone. `unavailable` means the caller
could not be identified, the terminal has no running process to vouch under, or browsee issued
no key, and then `data.reason` carries browsee's reason, such as `disabled` while the setting
is off, or `not_running`, `not_browsee` or `no_reply`. The key is meant for browsee-mcp's
`--trust-key-fd` pipe, so `programa rpc` refuses this method. That refusal is a guardrail, not a
guarantee: any process in the terminal can send this request on the socket itself.

## `workspace.set_parent`

Groups a workspace under another one in the sidebar, for example the workspaces of one mission.
`workspace_id` is the workspace to move and `parent_workspace_id` the one to nest it under. The
`parent_workspace_id` key is required: `null` returns the workspace to the top level, and leaves
one that is not grouped as it is. It returns `{ok, workspace_id, parent_workspace_id}` with both
ids as UUIDs (`parent_workspace_id` is `null` after ungrouping). Focus and selection never change.
A collapsed worktree folder named as the parent opens when it would hide the selected workspace or
has no nested workspace yet, and otherwise stays collapsed.

`not_found` means either workspace does not exist. `invalid_params` means a missing or malformed
param, or a group the sidebar cannot show: a workspace as its own parent, a parent that is itself
nested, a workspace that has nested workspaces of its own, one already nested as a worktree or an
agent helper, or two workspaces in different windows. Naming a new parent for a grouped workspace
moves it.

A group is only a place in the sidebar. A grouped workspace keeps its title, status and close
behavior, and gets no worktree or helper behavior. Closing the parent, or moving either workspace
to another window, returns the grouped workspaces to the top level. The group is saved with the
session. On macOS `workspace.list`, `workspace.current` and `system.tree` report it as
`mission_parent_workspace_id`, next to `worktree_parent_workspace_id` and
`agent_parent_workspace_id`.

## `gate.*`

Structured milestone approval gates: an agent pauses at a milestone with its verification results
attached, and the owner approves, asks for changes, or holds. None of the three methods changes
focus or selection.

`gate.open` takes `workspace_id`, `title` (at most 256 characters and 1024 UTF-8 bytes) and
`summary` (4000 characters and 16384 UTF-8 bytes), plus
optional `surface_id` (the agent's terminal), `diff_summary` (4000), `pr_label` (128),
`supersede_pending` and `receipts`. `supersede_pending` first marks the workspace's pending gates
superseded (only those of `surface_id` when it is given). `receipts` holds at most 32 objects:
`kind` (`build`, `test`, `browsee`, `ax`, `ci` or `command`) and `summary` (2000) are required;
`command` (1000), `artifact_path` (1024), `exit_code`, `verdict` (`pass`, `fail` or `cannot_tell`),
`recorded_at` (ISO 8601, no fractions of a second) and `id` are optional. Without a `verdict`, an
`exit_code` of 0 passes, any other code fails, and no code cannot tell. A `verdict` of `pass`
with an `exit_code` other than 0 is stored as `fail`. It returns `{ok, gate_id, gate}`.

A gate's `proof_verdict` is always rolled up from its receipts and fails closed: none, or any
that cannot tell, is `cannot_tell`; any `fail` is `fail`; all `pass` is `pass`. The agent writes its own receipts, so the app shows
the verdict as reported proof.

The app lists pending gates under Waiting for You in Notifications, the one that has waited longest
first.

`gate.list` takes `workspace_id`, `surface_id`, `state` (`pending`, `approved`,
`changes_requested`, `held` or `superseded`) and `limit` (1 to 200, default 50), and returns
`{gates, count}` newest first. A private workspace's gates are never listed.

`gate.resolve` takes `gate_id`, `outcome` (`approve`, `changes_requested`, `hold` or `supersede`),
`resolved_by` (`companion`, `terminal`, `autopilot` or `system`, default `terminal`), and per
outcome `note` (2000, `approve`), `deliver` (`approve`) and `feedback` (4000, required and
non-blank for `changes_requested`). A gate settled with the app's own Waiting for You buttons
reads `resolved_by: desktop`; `gate.resolve` refuses that value with `invalid_params`. A settled gate never reopens: resolving it again fails with
`conflict` and `data.state`; an unknown id is `not_found`. `changes_requested`, and `approve`
with `deliver`, type a message into the gate's terminal as the agent's next message, and the
reply's `delivery_status` says what happened: `delivered` (with `delivered_message`),
`not_requested`, `skipped_no_surface`, `skipped_private_workspace`, `skipped_auth_prompt` (a
sign-in is up), `skipped_busy_or_not_waiting` (a question or approval is up, the agent is
working, or text is typed there), `skipped_invalid_input` or `skipped_delivery_failed`. The gate
settles in every case. After Programa relaunches, a restored agent has to report through a hook
once before anything can be typed to it: feedback given before that is recorded but not delivered
(`skipped_busy_or_not_waiting`), and the Waiting for You row says so. Each settled gate is recorded, with who settled it, in the decision
history that Ultra's Needs You history reads; private workspaces are not recorded, and their
gates are not written to disk.

On Windows the three methods go over the control pipe. A workspace or surface id is a UUID or
the `workspace-<hex>` and `surface-<hex>` form the terminal's environment holds (short refs such
as `workspace:3` are not used there). Gates live in `%LOCALAPPDATA%\Programa\approval-gates.json`
and the history in `ultron-decisions.json` beside it, both written whole and atomically in the
user's profile folder, which is as private as that folder is (there is no `0600`).

## `agent.task.*`

The registry backs the sidebar helpers popover and the app-wide shared task board.
Race and worktree agents can use the board from any workspace in the same Programa
instance through `programa agent-task`, the MCP `agent_task_*` tools, or these socket methods.
The in-memory board holds 256 tasks. A new task evicts the oldest finished task that
no retained task, incoming dependency, or pending wait references. If none can be
evicted, creation returns `capacity_reached`.

Shared board tasks survive a restart. Programa writes them to `task-board-<bundle id>.json`
next to the session file whenever it saves the session, and reads them back once after the
session is restored. Only ids, dependencies, states, timestamps, descriptions, host, role and workspace references
are written; claim tokens, summaries, host sessions and terminal output are not. Finished tasks
keep their outcome. Unfinished tasks come back `idle` and unclaimed, and nothing starts, so a
previous claim token no longer works. A task that was claimed when Programa stopped is listed
with `interrupted: true` and `interrupted_surface_id`, the terminal that held it. While that
terminal is open again, for example because its session reconnected, only it can claim the
task; once it is gone, any terminal can. Persistence follows session restore: it is off with
`PROGRAMA_DISABLE_SESSION_RESTORE=1`. A launch that opens a path before session restore is
prepared skips the board too: it starts empty and leaves the file unchanged. A file Programa cannot read, such
as one written by a newer build, is not restored and is not overwritten during that launch. In-process helpers (`shared` false) are not kept.
A task is never written while any workspace it belonged to, where it was published or claimed
from, is private, even after that workspace closed or the app restarted. The file records each
task's workspaces by their lasting reference for this. Making a workspace private, or claiming a
task from a private workspace's terminal, rewrites the file at once; a launch that did not read the
file filters it in place, and a file it cannot read is deleted. If that write fails the file is
deleted; the next session save writes it again. Only the file itself is deleted: anything else at
its path, such as a folder, is left alone and the failure is logged.
A saved task of a workspace that is private now is not restored. A task that depends on one of
them keeps the dependency, so after a restart it reports that prerequisite `missing` and a claim
with `if_ready` refuses it. A task id that another task still lists as a prerequisite cannot be
published again: `agent.task.start` returns `conflict`.
This is separate from the Darky board (`board.*`), whose leases live on the server.

The states are `idle`, `working`, `blocked`, `completed`, `failed`, and `cancelled`.
Start, claim, update, and finish return `{"agent": {...}}`. Finish session and list
return `{"agents": [...], "count": N}`.

### `agent.task.start`

Reports a running helper or publishes an unclaimed shared task.

| Param | Required | Notes |
|---|---|---|
| `workspace_id` | yes | Workspace that owns the helper. |
| `host` | yes | Host name, such as `claude` or `codex`. |
| `agent_id` | no | Stable helper id. Programa creates one when omitted. |
| `parent_id` | no | Parent helper id, which must belong to the same workspace. |
| `surface_id` | no | Terminal surface in that workspace. |
| `session` | no | Host session id. |
| `task` | no | Short task description. |
| `role` | no | Helper role. |
| `summary` | no | Final report text. |
| `state` | no | Defaults to `working`. |
| `placement` | no | `runs_with_parent` (default), `nested_workspace` or `separate_worktree`. |
| `shared` | no | Set to `true` to publish an unclaimed board task in `idle` state. Omit `parent_id`, `surface_id`, and `state`. |
| `depends_on` | no | With `shared: true`, UUIDs of previously published shared tasks. The list is fixed when the task is created. |

### `agent.task.claim`

Pass the shared task's `agent_id` and your terminal's `surface_id`. The claim atomically sets the
task to `working` and records your surface and its workspace. Another surface's claim, or a
finished task, returns `conflict`. Save the top-level `claim_token` UUID from the first
successful claim. Same-surface retries return the task without the token.

Pass `if_ready: true` to claim only when every direct prerequisite reached `completed`. The
check and the claim happen in one step, so among concurrent claimants exactly one receives the
token and the rest get `conflict`. Otherwise the request returns `not_ready`, changes nothing,
and returns no token. `error.data.blocking` lists each prerequisite that is holding the task
back as `{"id": "...", "reason": "pending" | "failed" | "cancelled" | "missing"}`. `missing`
means the prerequisite is no longer on the board. A prerequisite must exist when its dependent
is published, so the board has no cycles. Without `if_ready` the claim behaves as before and
does not look at prerequisites. Programa does not start any work when a task becomes ready:
poll with `if_ready`, or wait first and then claim with `if_ready`.
On Windows, `if_ready` is not available: the Windows app has no local shared board (see `board.*`).

### `agent.task.update`

Updates a running helper. Params: `agent_id` (required), and any of `workspace_id`,
`surface_id`, `session`, `task`, `role` and `state`.
For shared tasks, supply the claiming terminal's `surface_id`. The workspace recorded
by the claim is fixed. A final state also requires `claim_token`, as for finish.

### `agent.task.finish`

Marks a helper as done. Params: `agent_id` (required), `state` (`completed`, the default,
`failed` or `cancelled`), `task`, and `summary`, the final report shown in the helpers popover.
For shared tasks, supply the claiming terminal's `surface_id` and its `claim_token`.
Closing that terminal cancels its outstanding tasks, clears their owner, and wakes
waiters once all prerequisites have finished.

### `agent.task.finish_session`

Finishes every helper still active for a host session when that session ends. Params: `host`
and `session` (both required), and `state` (`completed`, `failed` or `cancelled`; defaults to
`cancelled`).

### `agent.task.list`

All filters are optional. Pass `workspace_id`, `parent_id`, `include_finished` (defaults to
`true`), or `shared` (`true` for board tasks, `false` for helpers). Shared records include
`shared: true`, `depends_on`, `interrupted`, and a `surface_id` that is null until claimed.

### `agent.task.wait`

Pass the dependent task's `agent_id` and optionally `timeout_ms` (1–3,600,000,
default 30,000). The request returns `{"agent_id": "...", "dependencies": [{"id":"...", "state":"completed"}]}`
once all its direct dependencies reach a final state. Inspect the returned states before proceeding.
A timeout includes the pending dependency UUIDs in `error.data.pending`.

Publish prerequisites with `programa --json agent-task start "Prepare fixtures"` and use the
returned `agent.id` with `programa agent-task start "Check fixtures" --depends-on <uuid>`.
From a race or worktree terminal, run `programa agent-task list` and claim a task with
`token=$(programa --json agent-task claim <uuid> | jq -er .claim_token)`. The CLI
requires redirected claim output to keep the credential out of terminal history.
If the task has prerequisites, run
`programa --json agent-task wait <uuid>` before starting work, or claim with
`programa --json agent-task claim <uuid> --if-ready` to get the token only when they all completed. Report your outcome
with `PROGRAMA_CLAIM_TOKEN="$token" programa agent-task finish <uuid>`, using the token saved at claim time.

## `board.*`

Shared agent work on Darky's board (`/board/v1/*`), next to the in-memory `agent.task.*` registry.
The methods are `board.status`, `board.task.create`, `board.task.list`, `board.task.claim`,
`board.task.renew`, `board.task.post`, `board.task.complete` and `board.task.fail`; their params and
errors are in `contracts/v2/methods.json`. They run off the main thread, since each one is a network call.

The board is configured from the environment of the app, not from `settings.json`:
`PROGRAMA_DARKY_BOARD_URL` and `PROGRAMA_DARKY_BOARD_TOKEN` (or `DARKY_BOARD_URL` and `DARKY_BOARD_TOKEN`),
optionally `PROGRAMA_DARKY_BOARD_CHANNEL` for the default channel, and
`PROGRAMA_DARKY_BOARD_POLICY_REVISION`, `_GRANT`, `_ROLES`, `_CHANNELS` and `_REVOKED` (comma-separated sets,
and a boolean) for the policy. They are read once, on the first `board.*` call. The URL is `https://`, or
`http://` to an IPv4 loopback or Tailscale (`100.64.0.0/10`) address, without credentials, query or fragment;
the token is printable ASCII of at most 200 bytes. Requests carry the bearer token and an explicit
`Content-Length`, send only the fields Darky accepts, stay under 512 KiB and do not follow redirects.

With neither variable set, Programa is standalone: no `board.*` method makes a network call, each answers
`board_unconfigured` (`data.standalone_available` is true), and `agent.task.*` is unchanged. Only one of
the two, or an invalid value, answers `board_misconfigured`. A connected board's failures are never
absorbed into local state: `unavailable` (unreachable or 502/503/504), `unauthorized`, `rate_limited`
(`data.retry_after`), `conflict`, `not_found`, `board_error` (`data.board_code`), and for leased calls
`stale_lease` (`data.board_task_id`, `data.attempt`) and `attempt_mismatch`
(`data.expected_attempt`, `data.actual_attempt`). The policy (revision, grant, role, channel, revocation,
expiry) is validated apart from the lease before every create, claim, renew, post, complete and fail, and a
denial is `policy_denied` (`data.policy_code`) before any request is sent.

Every result that follows a task carries `identity`: `parent_issue` (Darky's `linear_issue`),
`board_task_id`, `role`, `attempt` (0 before the first claim) and `event_id` (the `idempotency_key` on
create). The five stay separate. `board.task.claim` returns `claimed: false` and null fields when no task is
queued; otherwise `lease_token`, `lease_expires_at` (UTC, milliseconds) and the `policy_revision`. Renew,
post, complete and fail take the claim's `board_task_id`, `lease_token`, `attempt`, `role` and `worker_id`.

On Windows the methods go over the control pipe and behave the same. The client is `System.Net.Http`. The
`agent.task.claim`, `agent.task.wait` and shared helper records of the macOS registry are not on Windows.

## `agent.event` (docs/plans/agent-events.md)

A normalized alternative to `surface.report_agent_state` for providers whose hooks carry more
structure than a bare `working|blocked|idle` string. Both methods write through the exact same
`updatePanelAgentState(source: .hooks)` path (`Sources/Workspace+SidebarTelemetry.swift`), so
hooks-always-win precedence and the `agent_state`/`agent_state_source` shape on `surface.list`,
`surface.wait`, and `subscribe` are unchanged — `agent.event` is a richer *input* to the same
tri-state model, not a new wire value.

| Field | Type | Required | Notes |
|---|---|---|---|
| `workspace_id` / `surface_id` | uuid | yes | Same resolution as other `surface.*` telemetry calls. |
| `event_type` | string | yes | One of: `session.started`, `session.exited`, `turn.started`, `turn.completed`, `turn.aborted`, `request.opened`, `request.resolved`, `user-input.requested`, `user-input.resolved`, `item.started`, `item.completed`. Case/whitespace-insensitive. Unrecognized values return `invalid_params`. |
| `provider` / `session_id` / `turn_id` / `item_id` / `label` / `resolution` | string | no | Passed through for future richer consumers (e.g. a turn-progress UI); not used for state classification in this pass. |
| `stop_reason` | string | no | `usage_limit` on a `turn.aborted` the agent ended at its usage limit (Claude Code's StopFailure with `error: rate_limit`). Only then does Global offer to resume a Claude Code terminal. Other values are ignored. |
| `transcript_path` | string | no | The transcript path the provider's hook reported (Claude Code sends it). Kept with the pane's resumable session: a Claude session whose transcript file is missing or empty is not resumed on relaunch. |

`event_type` maps to a tri-state write via `AgentEventNormalizer.classify` — see
docs/plans/agent-events.md's mapping table for the full list, and its "Provider coverage" table
for which providers' hooks (Claude Code, Codex, OpenCode) currently emit which event types.
`session.exited` clears the surface's agent state (same effect as `surface.clear_agent_state`);
every other recognized `event_type` applies a state and echoes `state`/`source: "hooks"`
alongside the same `workspace_id`/`workspace_ref`/`surface_id`/`surface_ref`/`event_type` fields
every other telemetry report echoes. Errors: `invalid_params` (missing/invalid
`workspace_id`/`surface_id`/`event_type`).

CLI: `programa agent-event --event <event_type> [--provider <p>] [--session-id <id>] [--turn-id <id>] [--item-id <id>] [--label <text>] [--resolution <r>] [--workspace <id|ref>] [--surface <id|ref>]`.

`surface.report_agent_state` and `agent.event` both also accept optional `provider`, `session_id`,
and `pid` params. They key the report to a hook session and register the pid for the stale-PID
watchdog and port scanning; a report without them still works and is left unkeyed.

`surface.report_agent_state` also accepts `route_only: true`, only with `state: "working"`
(anything else is `invalid_params`). Such a report moves only what event routes see of the agent,
never `agent_state`, the badge, helpers or ports, and it leaves a blocked route view alone unless
`resumed: true` says the sender claims the prompt was answered. Claude Code's PostToolUse hook sends
both while Claude reports its own status, and only once no agent in the terminal still has a
permission request open (`docs/program-status.md`, Authority).

On a plain (not `route_only`) `working` report, `resumed: false` says the sender cannot know the
prompt was answered: while the surface's routes' view, or an `agent_state` no program reports, is
`blocked`, the report changes nothing beyond the session's pid bookkeeping. Otherwise it applies
like any `working`. Claude Code's async PreToolUse hook sends it. A report that omits `resumed`
ends a stop as any `working` does.

## `agent.needs_input` (docs/plans/agent-state-unification.md)

Atomically reports a surface as blocked on user input and posts the matching notification, in one
socket round trip instead of three separate calls (`notification.create_for_target`,
`workspace.set_status`, `surface.report_agent_state`). Any one of those three can fail
independently; `agent.needs_input` can't leave the sidebar badge, the
notification panel, and agent supervision disagreeing with each other, because it's a single write.

| Field | Type | Required | Notes |
|---|---|---|---|
| `workspace_id` / `surface_id` | uuid | yes | Same resolution as other `surface.*` telemetry calls. |
| `provider` / `title` / `subtitle` / `body` | string | no | Notification content; same fields `notification.create_for_target` took. |
| `session_id` / `pid` | string / integer | no | Same as `agent.event`'s and `surface.report_agent_state`'s new optional fields — keys the report to a hook session and registers the pid for the watchdog. |
| `kind` | string | no | `"permission"` or `"question"`, for a future richer UI; not required for the tri-state write itself. |
| `option_count` | integer | no | With `kind: "question"`, how many numbered options the question offers, 1 to 9. The phone shows only those numbers, and Programa refuses a pick above it. Programa ignores a count outside 1 to 9. Omit it when unknown. |
| `option_labels` | array of strings | no | With `kind: "question"`, the labels of the numbered options in order, each cut to 60 characters. Programa uses the labels only when the array length equals a valid `option_count` and drops them otherwise. |
| `request_id` | string | no | Identifies one request across repeat reports of it, at most 128 characters. Once that request is answered, from the terminal or the phone, a later report with the same id changes nothing. A new request needs a new id. Omit it when the caller has none. |

Writes presence `state: "blocked"`, `source: "hooks"` through the same
`updatePanelAgentState` funnel every other agent-state write uses, then posts the notification and
updates `AgentSupervisionRegistry` in the same handler call. Existing methods
(`surface.report_agent_state`, `agent.event`, `notification.create_for_target`,
`workspace.set_status`) all keep working unchanged; `agent.needs_input` is additive, and installed
hook configuration on user machines doesn't need reinstalling to pick it up. Errors:
`invalid_params`, `not_found`.

## Event routes (`routes.list`)

Routes are the `routes` block of the global `programa.json` ([programa-json.md](programa-json.md#routes)).
`routes.list` takes no params and returns the routes in use, their counters, and the routes that
did not load. It runs on the main thread, so the counters and issues come from one snapshot.
CLI: `programa routes` (a table) and `programa --json routes` (this result).

```json
{
  "source": "file",
  "routes": [
    {"name": "blocked-question", "on": "agent/+/needs_input/question", "action": "notify",
     "matched": 3, "fired": 1, "throttled": 2, "busy": 0, "expired": 0, "last_error": null}
  ],
  "issues": [
    {"index": 2, "name": "bad", "message": "'on' may use '#' only as the last level: 'agent/#/x'"}
  ]
}
```

| Field | Notes |
|---|---|
| `source` | `"file"` for the global `programa.json`, `"debug_override"` while `debug.routes.load` holds. |
| `routes[].action` | `notify`, `send`, `prompt`, `run`, `review` or `attention`. |
| `routes[].matched` | Events that passed the topic and `when`. |
| `routes[].fired` | Actions run. |
| `routes[].throttled` | Matches the throttle dropped. |
| `routes[].busy` | Matches dropped while the route's last action still held it. |
| `routes[].expired` | Deliveries cancelled at their timeout. |
| `routes[].last_error` | The route's most recent error, or `null`. It stays until the routes are installed again. |
| `issues[]` | One per `routes` entry that did not load. `index` is its position in the array, or `null` when `routes` is not an array; `name` is `null` when the entry has none. |

Counters and last errors reset whenever the routes are installed again: when the global file's
settings change, and on every `debug.routes.load`. `busy` also counts `prompt` matches skipped
while a route's prompt turn holds the event's surface.

`last_error` is one of:

| Text | Meaning |
|---|---|
| `exited with status N` | A `run` command exited non-zero. |
| `timed out after N s` or `timed out after N ms` | A `run` command reached its timeout, waiting for a turn included. |
| `could not start: the surface's working directory is unknown or does not exist` | A `run` whose event has no resolvable `cwd`. |
| `could not start: <reason>` | A `run` command failed to start. |
| `never started: no run slot was free within N s` | A `run` command waited for one of the 4 run slots for its whole timeout. |
| `when.<field>: the regex ran longer than 50 ms and was stopped; the event did not match` | The `when` regexes of all routes share one 50 ms budget per event. This route's regex was stopped, or not started, because the budget ran out; the event counted as not matching. |
| `review: <code>: <message>` | `review.open` failed, for example `review: unavailable: Not a git repository: /path`. |
| `review: the event names no workspace` | A `review` route on an event without a workspace. |
| `refused: the surface has no agent; nothing was sent` | A `send` or `prompt` to a surface with no agent state. |
| `refused: a <kind> prompt is showing; nothing was sent` | A `send` or `prompt` during a permission or sign-in prompt. |
| `refused: the surface has unsent typed input; nothing was sent` | A `send` or `prompt` while a person has typed unsent input. |
| `refused: the agent's state reports name no session; nothing was sent` | A `send` or `prompt` to an agent known only from screen detection or from hooks reports without a `session_id`. |
| `refused: waiting for the agent to resume after it stopped for input` | A `send` or `prompt` after a `blocked` report or an `agent.needs_input` call, before the writer of that stop (or the program's own status) reported `working`. |
| `refused: the report that fired this route names no session; nothing was sent` | A `send` or `prompt` fired by an agent report without a `session_id` (OSC 7501 reports count as named). |
| `refused: the report that fired this route is the first from this agent; nothing was sent` | A `send` or `prompt` fired by the report that created the agent's state. |
| `pasted without submitting: no agent ready for a prompt` | A `prompt` to an agent that is blocked or stale. |
| `the agent stopped before the text was delivered` | A queued `send` or `prompt` whose agent state was cleared before it went out. |
| `the event's surface is gone` | A `send` or `prompt` whose surface no longer exists, or an event with no surface. |

## `notification.claim_banners`

Lets a connected client show the macOS banner for agent questions itself, so the user gets one
banner per question instead of one from Programa and one from the client. Mesinyer uses it to
replace Programa's banner with its own. The `needs_input` event names an approval's paths in full, so
a client that claims banners must hide paths itself before it shows one.

| Field | Type | Required | Notes |
|---|---|---|---|
| `kinds` | array of string | yes | Notification kinds to claim. The only kind is `needs_input`, the notification `agent.needs_input` posts. `[]` releases the claim. |

Response (`ok: true`): `{"claimed": ["needs_input"]}`, the kinds this connection now claims,
sorted. An unknown kind or a missing `kinds` returns `invalid_params` and leaves the existing
claim as it was. Requires the same authentication as any other method.

The claim belongs to the connection that made it. Calling again on the same connection replaces
its kinds, and the claim ends when the connection closes, however it closes (the client quits
or crashes, or the app shuts the listener down). Banners stay claimed while at least one live
connection claims the kind, so a client keeps its connection open for as long as it shows the
banners.

While `needs_input` is claimed, a notification from `agent.needs_input` still goes into the
notification list (`notification.list`), the sidebar and the Dock badge, the surface still
reports `blocked`, and subscribers still get the `needs_input` event frame. Only the macOS
banner, and the sound that comes with it, is skipped. The claim is read when each notification
is posted, so after the last claiming connection closes, the next `agent.needs_input` shows a
banner again. Notifications from `notification.create*`, terminal escape sequences and OSC 7501
are not affected.

## Workspace `agent_state` and `helper_outcomes`

`workspace.list` and `system.tree` entries carry an aggregate `agent_state` of `idle`,
`working` or `blocked`. It combines hook-reported and inferred surface states with helpers that
have not finished yet; a finished helper does not hold it at failed or completed. Finished
helpers are counted in `helper_outcomes`, for example
`{"failed": 1, "completed": 2, "cancelled": 0}`.

## `ports.list` / `ports.stop`

The ports hub in the sidebar footer and the `programa list-ports` / `programa stop-port` commands run on these two methods. Both run on the main actor, because they read the hub store and workspace list as one snapshot, and neither activates the app or changes focus.

### `ports.list`

Params: none. Returns the TCP ports that processes started from Programa terminals (and tracked agents) are listening on, plus processes left running after their panel closed.

```json
{
  "workspaces": [
    {"id": "<uuid>", "ref": "workspace:1", "title": "api",
     "ports": [{"port": 3000, "pid": 4242, "command": "node",
                "surface_id": "<uuid or null for agent-owned>", "surface_ref": "surface:3"}]}
  ],
  "left_running": [
    {"pid": 4300, "command": "node", "ports": [5173],
     "workspace_title": "web", "closed_at": "2026-10-02T09:15:00Z"}
  ]
}
```

A process counts as left running when it still listens about 5 seconds after its panel or workspace closed and its pid still belongs to the same program.

### `ports.stop`

Params: `pid` (integer, required). Sends SIGTERM, then SIGKILL if the process is still alive 3 seconds later, and returns `{"pid": <pid>, "signaled": true}` as soon as SIGTERM is sent. Only pids that `ports.list` reports can be stopped: any other pid, a pid that exited, and a pid that now belongs to a different program return `not_found`; `pid <= 1` and Programa's own pid return `invalid_params`; a failed `kill` returns `internal_error`.

## `app.browsers`

Reports which browsers are installed and which one is the default, so scripts don't have to
guess. Every terminal also gets the default browser in `PROGRAMA_DEFAULT_BROWSER` and
`PROGRAMA_DEFAULT_BROWSER_BUNDLE_ID`; see [environment-variables.md](environment-variables.md).

`{}` -> `{"default": "chrome", "browsers": [{"key": "chrome", "name": "Google Chrome", "bundle_id": "com.google.Chrome", "path": "/Applications/Google Chrome.app", "installed": true, "running": false}, ...]}`.

Read-only; no arguments. `browsers` covers the browsers `BrowserAvailability.knownBrowsers`
tracks in `Sources/Panels/BrowserAvailability.swift` (Safari, Chrome, Firefox, Arc, Brave, Edge,
Zen, Vivaldi, Opera, Opera GX, Orion, Dia, Perplexity Comet, Floorp, Waterfox, SigmaOS,
Sidekick, Helium, Atlas, Ladybird, Chromium, Ungoogled Chromium, Aside). `installed` is true
only when the app itself resolves (by bundle identifier via `NSWorkspace`, falling back to an
`/Applications`-style path scan). `running` matches
against `NSWorkspace.shared.runningApplications`. `default` is the short key of the system
default browser (`nil` if Launch Services can't resolve one), resolved the same way as
`PROGRAMA_DEFAULT_BROWSER`.

## Debug-only methods

`debug.*` methods, including `debug.terminals` (the window, workspace, pane and surface mapping
of every terminal), exist only in Debug builds. Release builds answer them with
`method_not_found`.

`debug.notification.banner_count` returns `{"count": N}`, the number of notifications handed to
the macOS banner path since launch or the last `debug.notification.banner_reset`. It counts
before the notification-permission check, so tests on a runner without permission still see
each hand-off.

`debug.routes.load` installs event routes for a test without writing the user's global
`programa.json`. `json` is required: `programa.json` text, decoded as the global file would be
(JSONC, a repeated key rejected, one issue per bad route), whose routes replace the file's until
the next call with `json: null`. A reload of the global file meanwhile is kept for later and does
not replace the test's routes. The result is `{"source", "routes": [names], "issues": [...]}`,
with `issues` shaped as in `routes.list`; with `json: null` it lists the file's routes again.
Text that is not a valid `programa.json` returns `invalid_params`. A test should end with
`json: null` so the next one starts from the file.

## Tests

`tests_v2/` contains socket integration tests, using `tests_v2/programa_client.py` where a client
helper is needed. `tests/` contains script and CLI tests; `programaTests/` contains
unit tests; `programaUITests/` contains UI tests. See [the testing layout](testing-layout.md)
for the harnesses and CI jobs that run them.

## Contract

`contracts/v2/methods.json` is the machine-readable source of truth for every v2 method:
its params as JSON Schema (required/optional, types, enums, ref formats), result shape,
error codes, `focus_intent`, `threading` (`main`/`off_main`), `auth_required`, and whether
it's DEBUG-only. `contracts/v2/protocol.json` covers the wire framing (JSON lines,
`id`/`method`/`params`, the `ok`/`error` envelope) and the `auth.login` handshake.

`scripts/gen-v2-contract.py` (stdlib-only) reads the contract and writes:

- `Sources/V2CommandCatalog.swift` -- the base/debug method-name arrays `system.capabilities`
  advertises.
- `CLI/V2MethodNames.swift` -- one named constant per method, which `CLI/*.swift` sends v2
  requests through instead of repeating string literals.

`scripts/check-v2-contract.sh` regenerates into a temp dir and diffs against the checked-in
copies; it runs in CI (`workflow-guard-tests`) and fails the build on any drift.
`tests_v2/test_v2_contract_matches_capabilities.py` checks the same thing at runtime, against
a live `system.capabilities` response.

**The rule this exists to enforce: a v2 handler's params, result shape, or error codes change
only after `contracts/v2/methods.json` changes first**, then regenerate
(`python3 scripts/gen-v2-contract.py`) before touching the handler. This keeps the CLI's method
names and `system.capabilities` from drifting away from the handlers (see `docs/removed/ssh-remote-workspaces.md`,
"What we learned", for the drift this prevents).

The contract's params, required lists, threading and `focus_intent` were extracted from the
handler bodies once. The generator does not re-derive them, so a handler change that is not
reflected in the contract is drift.

The MCP tools in `CLI-MCP/*Tools.swift` are hand-written. They do not come from the contract,
so a change to a method's params needs a matching edit to the tools that call it.
