# Environment variables

The user-facing `PROGRAMA_*` and `PROGRAMAD_*` variables that Programa's app, CLI, MCP server,
shell integration, scripts and daemon read or set. Variables marked "Debug builds" are compiled out
of Release builds. Internal hand-offs between Programa's own processes and scripts (for example
`PROGRAMA_ZSH_RESTORE_TERM`, `PROGRAMA_RELOAD_LOCK_FD`, the `PROGRAMA_TEST_*` and
`PROGRAMA_LAG_*` test knobs) are not listed; they are not a stable interface.
`PROGRAMA_ISSUE_483_PORTAL_RECOVERY` is a Swift compile-time flag, not an environment variable.

## Set in every Programa terminal

Programa exports these into each terminal it spawns. The CLI, shell integration and agent hooks use
them to find the app and the terminal they run in.

| Variable | Meaning |
|---|---|
| `PROGRAMA_SURFACE_ID` | UUID of the surface (terminal) the shell runs in. The CLI uses it as the default `--surface`. |
| `PROGRAMA_PANEL_ID` | The same UUID as `PROGRAMA_SURFACE_ID`, under its older name. |
| `PROGRAMA_WORKSPACE_ID` | UUID of the workspace. The CLI uses it as the default `--workspace` for commands such as `send`, `notify` and `new-split`. |
| `PROGRAMA_TAB_ID` | The same UUID as `PROGRAMA_WORKSPACE_ID`, under its older name. `tab-action` and `rename-tab` use it as the default `--tab`. |
| `PROGRAMA_SOCKET_PATH` | Path of the control socket of the app that started the terminal. See [socket-api.md](socket-api.md#where-the-socket-lives). |
| `PROGRAMA_SOCKET` | The same path, kept for older scripts. |
| `PROGRAMA_BUNDLED_CLI_PATH` | Absolute path of the `programa` CLI inside the app bundle. Set only when that file is executable. |
| `PROGRAMA_BUNDLE_ID` | Bundle identifier of the running app. |
| `PROGRAMA_DEFAULT_BROWSER` | Short key of the system default browser (`chrome`, `safari`, `arc`, `aside`, ...), the same key `app.browsers` returns as `default`. A browser without a short key gets its bundle identifier. Resolved through Launch Services each time a terminal starts, and unset when it cannot be resolved. See [socket-api.md](socket-api.md#appbrowsers) for `app.browsers`. |
| `PROGRAMA_DEFAULT_BROWSER_BUNDLE_ID` | Bundle identifier of the system default browser. Unset when it cannot be resolved. |
| `PROGRAMA_PORT`, `PROGRAMA_PORT_END`, `PROGRAMA_PORT_RANGE` | First port, last port and size of the port range reserved for this terminal. Every terminal gets a block of 10 ports starting at 9100. |
| `PROGRAMA_SHELL_INTEGRATION` | `1` when shell integration is on (`sidebarShellIntegration`, on by default). |
| `PROGRAMA_SHELL_INTEGRATION_DIR` | Folder that holds the shell integration scripts. |
| `PROGRAMA_ZSH_ZDOTDIR` | The user's original `ZDOTDIR`, which the zsh integration restores after it loads. |
| `PROGRAMA_LOAD_GHOSTTY_ZSH_INTEGRATION`, `PROGRAMA_LOAD_GHOSTTY_BASH_INTEGRATION` | `1` when the integration should also load Ghostty's own zsh or bash integration. |
| `PROGRAMA_FISH_INTEGRATION_FILE`, `PROGRAMA_FISH_USER_CONFIG_ALREADY_LOADED`, `PROGRAMA_FISH_CONFIG_HOME` | Hand-off state between the app and the fish integration. |
| `PROGRAMA_CLAUDE_HOOKS_DISABLED` | `1` when Claude Code integration is off (`automation.claudeCodeIntegration`). The `claude` wrapper then runs the real binary untouched. |
| `PROGRAMA_CLAUDE_TEAMS_DISABLED` | `1` when `automation.claudeTeamsByDefault` is off. The `claude` wrapper then leaves agent teams off unless `CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS` is set. |

The zsh, bash and fish integrations also keep internal state in shell variables named
`_PROGRAMA_*` (git and pull request polling, tty reporting, tmux key syncing). They are not a
configuration surface.

## Control socket and authentication

Read by the app, the CLI and `programa-mcp`. Modes and discovery are described in
[socket-api.md](socket-api.md#security-and-discovery).

| Variable | Read by | Meaning |
|---|---|---|
| `PROGRAMA_SOCKET_PATH` | CLI, MCP, app | Socket path to use. The app honors it for Debug and Staging builds, or when `PROGRAMA_ALLOW_SOCKET_OVERRIDE` is truthy. |
| `PROGRAMA_SOCKET` | CLI, MCP | Second choice for the socket path. `PROGRAMA_SOCKET_PATH` wins when both are set. The app never reads it. |
| `PROGRAMA_SOCKET_PASSWORD` | CLI, MCP, app | Socket password for `password` mode. The CLI checks `--password` and `--password-stdin` first. The app checks it before the saved password file. |
| `PROGRAMA_SOCKET_MODE` | app | Socket mode for this launch: `off`, `programaOnly`, `automation`, `password` or `allowAll`. Overrides the setting. |
| `PROGRAMA_SOCKET_ENABLE` | app | `1`/`true`/`yes`/`on` or `0`/`false`/`no`/`off`. `0` turns the socket off regardless of the mode. |
| `PROGRAMA_ALLOW_SOCKET_OVERRIDE` | app | Truthy value lets `PROGRAMA_SOCKET_PATH` move the socket in a Release build or a tagged Debug build. |
| `PROGRAMA_TAG` | app, CLI | Name of a tagged build. The app uses it for the tag badge (at most 10 characters), for the tagged socket path, and to allow a Debug launch. The CLI adds `/tmp/programa-debug-<tag>.sock` to its socket search. An untagged Debug build refuses to launch. |

## Reading by the CLI and its wrappers

| Variable | Meaning |
|---|---|
| `PROGRAMA_PANE_ID` | Default pane target for the tmux-compatible commands when they are given none. |
| `PROGRAMA_COMMIT` | Commit hash the CLI and the About box show when the build has no embedded value. |
| `PROGRAMA_CLI_TTY_NAME`, `PROGRAMA_TTY_NAME` | Terminal device name that the agent hooks report for the surface. They fall back to `TTY` and `SSH_TTY`. |
| `PROGRAMA_CLI_RESPONSE_TIMEOUT_SEC` | CLI | Seconds the CLI waits for a socket response (default 15). |
| `PROGRAMA_CLAUDE_HOOK_STATE_PATH` | Overrides where the Claude hooks keep their session state file. The Codex and OpenCode hooks always use `~/.programa/codex-hook-sessions.json` and `~/.programa/opencode-hook-sessions.json`. |
| `PROGRAMA_AGENT_LAST_SESSIONS_PATH` | Overrides where the agent hooks record the last session each agent ended, which `programa resume` reads. The default is `~/.programa/agent-last-sessions.json`. |
| `PROGRAMA_CLAUDE_PID` | Process id of the Claude Code instance a hook belongs to. Set by the `claude` wrapper. |
| `PROGRAMA_CLAUDE_HOOK_PROGRAMA_BIN` | `programa` binary the `claude` wrapper's hooks call. |
| `PROGRAMA_STATUS_TOKEN` | A random secret Programa sets in each terminal's shell. Programa's agent hooks put it in their OSC 7501 reports as `programa_token`, so the app can tell them from status bytes anything else prints. It protects against bytes printed in the terminal, not against local code: any process running as the same user can read it, for example with `ps eww` on a program running in the pane or `launchctl print` on the pane's launchd job, and signed reports stay in the session's scrollback log. Never forwarded over SSH by Programa: do not add it to `SendEnv`, and the hooks leave it out of reports inside an SSH session. See `docs/program-status.md`. |
| `PROGRAMA_CLAUDE_NATIVE_STATUS` | `1` when Claude Code reports its own OSC 7501 status (2.1.295 or later, outside tmux/screen, not a background worker). Set by the `claude` wrapper; the hooks then leave that status to Claude. |
| `_PROGRAMA_CLAUDE_FLAGS_CACHE_KEY`, `_PROGRAMA_CLAUDE_FLAGS_CACHE_VAL` | Which optional flags (`--session-id`, `--mcp-config`, `--append-system-prompt`) and version-gated features (agent teams, Claude's own status, the StopFailure hook) the resolved `claude` binary supports, cached per binary path and mtime by the `claude` wrapper. |
| `PROGRAMA_ORIGINAL_NODE_OPTIONS`, `PROGRAMA_ORIGINAL_NODE_OPTIONS_PRESENT` | The caller's `NODE_OPTIONS`, saved so the wrappers can restore it. |
| `PROGRAMA_CLAUDE_TEAMS_PROGRAMA_BIN`, `PROGRAMA_CLAUDE_TEAMS_TERM` | `programa` binary and `TERM` for the Claude teams wrapper. |

## App behavior and diagnostics

| Variable | Meaning |
|---|---|
| `PROGRAMA_DISABLE_SESSION_RESTORE` | `1` skips session restore at launch. |
| `PROGRAMA_DIAGNOSTICS_LOG` | Overrides the diagnostics log path. The default is `~/Library/Logs/Programa/diagnostics.log`. See [troubleshooting.md](troubleshooting.md). |
| `PROGRAMA_DEBUG_LOG` | Debug builds. Path of the debug event log. Also turns on the background event log. |
| `PROGRAMA_DEBUG_BG` | Debug builds. `1` turns on the background event log. |
| `PROGRAMA_DEBUG_BG_LOG` | Debug builds. Path of the background event log. The default sits next to the debug log with `-bg` before `.log`, or at `~/Library/Logs/Programa/programa-bg.log` when `PROGRAMA_DEBUG_LOG` is unset. The log is not opened through a symlink or when another user owns the file. |
| `PROGRAMA_TYPING_TIMING_LOGS` | Debug builds. `1` logs typing-path timings. |
| `PROGRAMA_KEY_LATENCY_PROBE` | Debug builds. `1` turns on the verbose key latency probe (and the typing timing logs). |
| `PROGRAMA_FOCUS_DEBUG` | `1` logs focus changes. |
| `PROGRAMA_SHORTCUT_MONITOR_TRACE` | `1` traces the keyboard shortcut monitor. |
| `PROGRAMA_FORCE_OCCLUDED` | Debug builds. `1` makes every terminal behave as occluded, for tests. |
| `PROGRAMA_DEV_MUTATE_WORKSPACE_SELECTION_DURING_CREATION` | `1` or `true` changes the selection while a workspace is created, to exercise a race in tests. |
| `PROGRAMA_RUNTIME_DEBUG_BASE_URL`, `PROGRAMA_RUNTIME_DEBUG_TOKEN`, `PROGRAMA_RUNTIME_DEBUG_SESSION_ID` | All three together point the app at a runtime debug collector. Without all three the feature is off. |
| `PROGRAMA_SESSION_ESCROW_HOLDER_SOCKET` | Socket path handed to the session escrow holder process, so it stays out of the process command line. |
| `PROGRAMA_TEST_FORCE_WINDOW_GLASS`, `_TAB_BAR_GLASS`, `_SIDEBAR_GLASS`, `_OVERLAY_GLASS` | Force a glass surface on or off for `scripts/run-glass-perf-gate.sh`. |
| `PROGRAMA_UI_TEST_*` | Launch switches that the XCUITest suites in `programaUITests/` pass to the app. The app reads them only under test; `grep PROGRAMA_UI_TEST_ Sources` lists the names. |

## `programad`

The standalone daemon in `core/` is described in `core/docs/programad.md`.

| Variable | Meaning |
|---|---|
| `PROGRAMAD_PASSWORD` | Requires `auth.login` with this password. `--password-file PATH` is the file-based alternative. |

`PROGRAMAD_AUTH_TOKEN`, `PROGRAMA_SOCKET_PASSWORD` and `PROGRAMA_SOCKET_AUTH_TOKEN` are removed
from the environment of every child process the daemon starts.

`PROGRAMAD_UNIX_PATH`, `PROGRAMA_REMOTE_DAEMON_ALLOW_LOCAL_BUILD` and `PROGRAMA_REPO_ROOT` appear
only in the list of variables the zsh, bash and fish integrations sync with a tmux server's
global environment.
Nothing in the app, CLI, daemon or scripts sets or reads them.

## Build, reload and CI scripts

| Variable | Read by | Meaning |
|---|---|---|
| `ZIG_DIST_CACHE_DIR`, `ZIG_INSTALL_ROOT` | `install-zig.sh` | Where the checksum-verified zig tarball is kept (default `~/.cache/programa-zig-dist`, cached by CI) and where it is extracted (default `~/.local/share/programa-zig`). |
| `PROGRAMA_ENSURE_GHOSTTYKIT_COMMAND` | `reload.sh`, `reloadp.sh`, `reloads.sh` | Command to run instead of `scripts/ensure-ghosttykit.sh`. |
| `PROGRAMA_GHOSTTYKIT_CACHE_DIR` | `ensure-ghosttykit.sh` | GhosttyKit cache folder. Default `~/.cache/programa/ghosttykit`. |
| `PROGRAMA_GHOSTTYKIT_LOCK_TIMEOUT`, `PROGRAMA_GHOSTTYKIT_LOCK_POLL_INTERVAL` | `ensure-ghosttykit.sh` | Seconds to wait for the cache lock (default 300) and between polls (default 1). |
| `PROGRAMA_RELOAD_CACHE_MANAGED` | `reload.sh`, `tagged-build-cache.py` | `1` marks a reload that the tagged build cache already wraps. |
| `PROGRAMA_DERIVED_DATA_DIR` | CI scripts | DerivedData folder of the job. Required by `run-tests-v2-ci.sh` and `smoke-test-ci.sh`. |
| `PROGRAMA_XCODEBUILD_COMMAND`, `PROGRAMA_SOURCE_PACKAGES_DIR`, `PROGRAMA_SWIFTPM_CACHE_DIR`, `PROGRAMA_TEST_OUTPUT_FILE`, `PROGRAMA_RESULT_BUNDLE_ROOT` | `ci-run-unit-tests.sh` | `xcodebuild` command, Swift package and cache folders, output file and `.xcresult` folder. |
| `PROGRAMA_UNIT_TEST_SCOPE`, `PROGRAMA_UNIT_TEST_SHARD`, `PROGRAMA_UNIT_TEST_SHARD_COUNT`, `PROGRAMA_UNIT_TEST_QUARANTINE` | `ci-run-unit-tests.sh` | Which unit tests to run, and the quarantine list. |
| `PROGRAMA_BUN_COMMAND`, `PROGRAMA_NPM_COMMAND` | `install-create-dmg.sh` | Commands used to install `create-dmg`. |
| `PROGRAMA_LIPO_COMMAND` | `verify-release-architectures.sh` | `lipo` command. |
| `PROGRAMA_ALLOW_MUTABLE_ENCLOSURE` | `sparkle_generate_appcast.sh` | `1` allows a mutable Sparkle enclosure. For local experiments that never publish. |
| `PROGRAMA_PROVISION_PROFILE` | `sign-release-app.sh` | Path of the provisioning profile to embed. Release verification fails without one. |
| `PROGRAMA_WINDOWS_SIGN_SCRIPT` | `build-windows.ps1` | Script that signs the Windows executable. The build ships unsigned when it is unset. |
| `PROGRAMA_CI_BUILD`, `PROGRAMA_CI_COMMIT` | `ci.yml` | Build number and commit passed to `build-windows.ps1`. |
| `PROGRAMA_CLI_BIN` | `tests/test_cli_*.py` | Path of the `programa` CLI binary under test. |
| `PROGRAMA_CLI` | `tests_v2/` | Path of the `programa` CLI binary under test. |
| `PROGRAMA_MCP_BIN`, `PROGRAMA_MCP_E2E` | `tests_v2/test_mcp_server_e2e.py` | Path of `programa-mcp` under test, and the switch for the end-to-end run. |

## Test harness tuning

The Python suites in `tests_v2/` read prefixed knobs for loop counts, timeouts and budgets. Read
the top of each file for names and defaults.

| Prefix | File |
|---|---|
| `PROGRAMA_LAG_*` | `tests_v2/test_workspace_churn_up_arrow_lag.py` |
| `PROGRAMA_REFRESH_COST_*` | `tests_v2/test_text_input_refresh_cost.py` |
| `PROGRAMA_SPLIT_2PANE_*`, `PROGRAMA_SPLIT_FUZZ_*` | `tests_v2/test_split_cmd_d_ctrl_d_two_pane_frame_guard.py`, `tests_v2/test_split_cmd_d_ctrl_d_geometry_fuzz.py` |
| `PROGRAMA_PORTAL_ORPHAN_*` | `tests_v2/test_split_cmd_shift_d_ctrl_d_no_portal_orphans.py` |
| `PROGRAMA_WORKSPACE_STRESS_*` | `programaTests/WorkspaceStressProfileTests.swift` |

The `*_ALLOW_MAIN_SOCKET` variants (`PROGRAMA_LAG_`, `PROGRAMA_REFRESH_COST_`) let a harness run against the default production socket. Leave them unset
unless you mean it.

`PROGRAMA_ALLOW_STALE_BUILD=1` lets `tests_v2/programa_client.py` drive an app whose
`build.source_fingerprint` differs from the checkout. See [testing-layout.md](testing-layout.md#running-them).
