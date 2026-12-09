# programa shell integration for bash

_programa_socket_is_unix() {
    [[ -n "$PROGRAMA_SOCKET_PATH" && -S "$PROGRAMA_SOCKET_PATH" ]]
}

_programa_relay_cli_path() {
    if [[ -n "${PROGRAMA_BUNDLED_CLI_PATH:-}" && -x "${PROGRAMA_BUNDLED_CLI_PATH}" ]]; then
        printf '%s\n' "${PROGRAMA_BUNDLED_CLI_PATH}"
        return 0
    fi
    command -v programa 2>/dev/null
}

_programa_socket_uses_remote_relay() {
    [[ -n "$PROGRAMA_SOCKET_PATH" ]] || return 1
    [[ "$PROGRAMA_SOCKET_PATH" == /* ]] && return 1
    [[ "$PROGRAMA_SOCKET_PATH" == *:* ]] || return 1
    [[ -n "$(_programa_relay_cli_path)" ]]
}

_programa_has_port_scan_transport() {
    _programa_socket_is_unix && return 0
    _programa_socket_uses_remote_relay
}

_programa_json_escape() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//$'\n'/\\n}"
    value="${value//$'\r'/\\r}"
    value="${value//$'\t'/\\t}"
    printf '%s\n' "$value"
}

# Format a TTY report frame for callers that need the serialized request.
_programa_json_rpc_frame() {
    local method="$1"
    local params_json="$2"
    printf '%s\n' "{\"id\":1,\"method\":\"$method\",\"params\":$params_json}"
}

_programa_relay_rpc_bg() {
    local method="$1"
    local params="$2"
    local relay_cli=""
    _programa_has_port_scan_transport || return 1
    relay_cli="$(_programa_relay_cli_path)" || return 1
    local -a child_env=()
    _programa_socket_is_unix && child_env=(PROGRAMA_CLI_RESPONSE_TIMEOUT_SEC=1)
    {
        env "${child_env[@]}" "$relay_cli" rpc "$method" "$params" >/dev/null 2>&1 || true
    } >/dev/null 2>&1 &
    disown 2>/dev/null || true
}

_programa_relay_rpc() {
    local method="$1"
    local params="$2"
    local relay_cli=""
    local response=""
    _programa_has_port_scan_transport || return 1
    # Relay `programa rpc` exits nonzero on server error. The real remote CLI prints
    # only the JSON result payload on success, while some test stubs return the
    # full `{"ok":...}` envelope. Retry only on explicit `ok:false`.
    relay_cli="$(_programa_relay_cli_path)" || return 1
    local -a child_env=()
    _programa_socket_is_unix && child_env=(PROGRAMA_CLI_RESPONSE_TIMEOUT_SEC=1)
    response="$(env "${child_env[@]}" "$relay_cli" rpc "$method" "$params" 2>/dev/null)" || return 1
    response="${response//$'\n'/}"
    response="${response//$'\r'/}"
    [[ "$response" == *'"ok":false'* || "$response" == *'"ok": false'* ]] && return 1
    return 0
}

# Shell-state reports run before every command and prompt, so they must not wait on a CLI
# process (bash has no Unix-socket builtin). Each report runs the CLI in the background with
# the next ticket and waits (at most 2 s) until the previous ticket is done, so a `prompt`
# report never overtakes the `running` report before it. A finished background job can linger
# as a zombie, so tickets live in a per-shell file rather than in `kill -0` checks. Each report
# is the full shell state, so a report whose successor was already issued is skipped: a late
# `prompt` can never land after a newer `running`.
_PROGRAMA_SHELL_STATE_SEQ=0
_PROGRAMA_SHELL_STATE_RUNNER='ticket=$1 file=$2; shift 2; i=0
while [ "$ticket" -gt 1 ] && [ $i -lt 200 ]; do
    done_ticket=; { read -r done_ticket < "$file"; } 2>/dev/null
    [ "$done_ticket" = "$((ticket - 1))" ] && break
    sleep 0.01; i=$((i + 1))
done
latest=; { read -r latest < "$file.latest"; } 2>/dev/null
[ "${latest:-0}" -gt "$ticket" ] 2>/dev/null || PROGRAMA_CLI_RESPONSE_TIMEOUT_SEC=1 "$@" >/dev/null 2>&1
printf "%s\n" "$ticket" > "$file"'
_programa_relay_rpc_ordered_bg() {
    local method="$1"
    local params="$2"
    local relay_cli=""
    local file="${TMPDIR:-$HOME}/.programa-shell-state.$$"
    relay_cli="$(_programa_relay_cli_path)" || return 1
    _PROGRAMA_SHELL_STATE_SEQ=$((_PROGRAMA_SHELL_STATE_SEQ + 1))
    (( _PROGRAMA_SHELL_STATE_SEQ == 1 )) && printf '0\n' > "$file"
    printf '%s\n' "$_PROGRAMA_SHELL_STATE_SEQ" > "$file.latest"
    # Spawned from a subshell so the interactive shell registers no job (no "[1] PID" noise).
    ( /bin/sh -c "$_PROGRAMA_SHELL_STATE_RUNNER" programa-shell-state \
        "$_PROGRAMA_SHELL_STATE_SEQ" "$file" "$relay_cli" rpc "$method" "$params" >/dev/null 2>&1 & )
}

_programa_relay_workspace_id() {
    if [[ -n "$PROGRAMA_WORKSPACE_ID" ]]; then
        printf '%s\n' "$PROGRAMA_WORKSPACE_ID"
        return 0
    fi
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 1
    printf '%s\n' "$PROGRAMA_TAB_ID"
}

_programa_report_tty_via_relay() {
    _programa_socket_uses_remote_relay || return 1
    local workspace_id=""
    workspace_id="$(_programa_relay_workspace_id)" || return 1
    [[ -n "$_PROGRAMA_TTY_NAME" ]] || return 1

    local tty_name_json params
    tty_name_json="$(_programa_json_escape "$_PROGRAMA_TTY_NAME")"
    params="{\"workspace_id\":\"$workspace_id\",\"tty_name\":\"$tty_name_json\""
    if [[ -n "$PROGRAMA_PANEL_ID" ]]; then
        params+=",\"surface_id\":\"$PROGRAMA_PANEL_ID\""
    fi
    params+="}"
    _programa_relay_rpc "surface.report_tty" "$params"
}

_programa_ports_kick_via_relay() {
    local reason="${1:-command}"
    _programa_socket_uses_remote_relay || return 1
    local workspace_id=""
    workspace_id="$(_programa_relay_workspace_id)" || return 1
    local params="{\"workspace_id\":\"$workspace_id\",\"reason\":\"$reason\""
    if [[ -n "$PROGRAMA_PANEL_ID" ]]; then
        params+=",\"surface_id\":\"$PROGRAMA_PANEL_ID\""
    fi
    params+="}"
    _programa_relay_rpc_bg "surface.ports_kick" "$params"
}

_PROGRAMA_CLAUDE_WRAPPER="${_PROGRAMA_CLAUDE_WRAPPER:-}"
_programa_install_claude_wrapper() {
    local integration_dir="${PROGRAMA_SHELL_INTEGRATION_DIR:-}"
    local existing_type=""
    [[ -n "$integration_dir" ]] || return 0

    integration_dir="${integration_dir%/}"
    local bundle_dir="${integration_dir%/shell-integration}"
    local wrapper_path="$bundle_dir/bin/claude"
    [[ -x "$wrapper_path" ]] || return 0

    existing_type="$(type -t claude 2>/dev/null || true)"
    case "$existing_type" in
        alias|function)
            return 0
            ;;
    esac

    # Keep the bundled claude wrapper ahead of later PATH mutations. Install it
    # via eval so an existing `alias claude=...` cannot break parsing.
    _PROGRAMA_CLAUDE_WRAPPER="$wrapper_path"
    unalias claude >/dev/null 2>&1 || true
    eval 'claude() { "$_PROGRAMA_CLAUDE_WRAPPER" "$@"; }'
}
_programa_install_claude_wrapper
_programa_now() {
    printf '%s\n' "${EPOCHSECONDS:-$SECONDS}"
}

# Throttle heavy work to avoid prompt latency.
_PROGRAMA_PWD_LAST_PWD="${_PROGRAMA_PWD_LAST_PWD:-}"
_PROGRAMA_GIT_LAST_PWD="${_PROGRAMA_GIT_LAST_PWD:-}"
_PROGRAMA_GIT_LAST_RUN="${_PROGRAMA_GIT_LAST_RUN:-0}"
_PROGRAMA_GIT_JOB_PID="${_PROGRAMA_GIT_JOB_PID:-}"
_PROGRAMA_GIT_JOB_STARTED_AT="${_PROGRAMA_GIT_JOB_STARTED_AT:-0}"
_PROGRAMA_GIT_HEAD_LAST_PWD="${_PROGRAMA_GIT_HEAD_LAST_PWD:-}"
_PROGRAMA_GIT_HEAD_PATH="${_PROGRAMA_GIT_HEAD_PATH:-}"
_PROGRAMA_GIT_HEAD_SIGNATURE="${_PROGRAMA_GIT_HEAD_SIGNATURE:-}"
_PROGRAMA_PR_POLL_PID="${_PROGRAMA_PR_POLL_PID:-}"
_PROGRAMA_PR_POLL_PWD="${_PROGRAMA_PR_POLL_PWD:-}"
_PROGRAMA_PR_LAST_BRANCH="${_PROGRAMA_PR_LAST_BRANCH:-}"
_PROGRAMA_PR_NO_PR_BRANCH="${_PROGRAMA_PR_NO_PR_BRANCH:-}"
_PROGRAMA_PR_POLL_INTERVAL="${_PROGRAMA_PR_POLL_INTERVAL:-45}"
_PROGRAMA_PR_FORCE="${_PROGRAMA_PR_FORCE:-0}"
_PROGRAMA_PR_DEBUG="${_PROGRAMA_PR_DEBUG:-0}"
_PROGRAMA_ASYNC_JOB_TIMEOUT="${_PROGRAMA_ASYNC_JOB_TIMEOUT:-20}"

_PROGRAMA_PORTS_LAST_RUN="${_PROGRAMA_PORTS_LAST_RUN:-0}"
_PROGRAMA_SHELL_ACTIVITY_LAST="${_PROGRAMA_SHELL_ACTIVITY_LAST:-}"
_PROGRAMA_TTY_NAME="${_PROGRAMA_TTY_NAME:-}"
_PROGRAMA_TTY_REPORTED="${_PROGRAMA_TTY_REPORTED:-0}"
_PROGRAMA_TMUX_PUSH_SIGNATURE="${_PROGRAMA_TMUX_PUSH_SIGNATURE:-}"
_PROGRAMA_TMUX_PULL_SIGNATURE="${_PROGRAMA_TMUX_PULL_SIGNATURE:-}"
_PROGRAMA_TMUX_SYNC_KEYS=(
    PROGRAMA_BUNDLED_CLI_PATH
    PROGRAMA_BUNDLE_ID
    PROGRAMAD_UNIX_PATH
    PROGRAMA_REPO_ROOT
    PROGRAMA_DEBUG_LOG
    PROGRAMA_LOAD_GHOSTTY_ZSH_INTEGRATION
    PROGRAMA_PORT
    PROGRAMA_PORT_END
    PROGRAMA_PORT_RANGE
    PROGRAMA_REMOTE_DAEMON_ALLOW_LOCAL_BUILD
    PROGRAMA_SHELL_INTEGRATION
    PROGRAMA_SHELL_INTEGRATION_DIR
    PROGRAMA_SOCKET_ENABLE
    PROGRAMA_SOCKET_MODE
    PROGRAMA_SOCKET_PATH
    PROGRAMA_TAB_ID
    PROGRAMA_TAG
    PROGRAMA_WORKSPACE_ID
)
_PROGRAMA_TMUX_SURFACE_SCOPED_KEYS=(
    PROGRAMA_PANEL_ID
    PROGRAMA_SURFACE_ID
)

_programa_tmux_sync_key_is_managed() {
    local candidate="$1"
    local key
    for key in "${_PROGRAMA_TMUX_SYNC_KEYS[@]}"; do
        [[ "$key" == "$candidate" ]] && return 0
    done
    return 1
}

_programa_tmux_shell_env_signature() {
    local key value first=1
    for key in "${_PROGRAMA_TMUX_SYNC_KEYS[@]}"; do
        value="${!key}"
        [[ -n "$value" ]] || continue
        if (( first )); then
            printf '%s=%s' "$key" "$value"
            first=0
        else
            printf '\037%s=%s' "$key" "$value"
        fi
    done
}

_programa_tmux_publish_programa_environment() {
    [[ -z "$TMUX" ]] || return 0
    command -v tmux >/dev/null 2>&1 || return 0

    local signature
    signature="$(_programa_tmux_shell_env_signature)"
    [[ -n "$signature" ]] || return 0
    [[ "$signature" == "$_PROGRAMA_TMUX_PUSH_SIGNATURE" ]] && return 0

    local key value
    for key in "${_PROGRAMA_TMUX_SYNC_KEYS[@]}"; do
        value="${!key}"
        [[ -n "$value" ]] || continue
        tmux set-environment -g "$key" "$value" >/dev/null 2>&1 || return 0
    done

    for key in "${_PROGRAMA_TMUX_SURFACE_SCOPED_KEYS[@]}"; do
        tmux set-environment -gu "$key" >/dev/null 2>&1 || return 0
    done

    _PROGRAMA_TMUX_PUSH_SIGNATURE="$signature"
}

_programa_tmux_refresh_programa_environment() {
    [[ -n "$TMUX" ]] || return 0
    command -v tmux >/dev/null 2>&1 || return 0

    local output filtered line key value did_change=0
    output="$(tmux show-environment -g 2>/dev/null)" || return 0

    while IFS= read -r line; do
        [[ "$line" == PROGRAMA_* ]] || continue
        key="${line%%=*}"
        _programa_tmux_sync_key_is_managed "$key" || continue
        filtered+="${line}"$'\n'
    done <<< "$output"

    [[ -n "$filtered" ]] || return 0
    [[ "$filtered" == "$_PROGRAMA_TMUX_PULL_SIGNATURE" ]] && return 0

    while IFS= read -r line; do
        [[ "$line" == PROGRAMA_* ]] || continue
        key="${line%%=*}"
        _programa_tmux_sync_key_is_managed "$key" || continue
        value="${line#*=}"
        if [[ "${!key}" != "$value" ]]; then
            printf -v "$key" '%s' "$value"
            export "$key"
            did_change=1
        fi
    done <<< "$filtered"

    _PROGRAMA_TMUX_PULL_SIGNATURE="$filtered"
    if (( did_change )); then
        _PROGRAMA_TTY_REPORTED=0
        _PROGRAMA_SHELL_ACTIVITY_LAST=""
        _PROGRAMA_PWD_LAST_PWD=""
        _PROGRAMA_GIT_LAST_PWD=""
        _PROGRAMA_GIT_HEAD_LAST_PWD=""
        _PROGRAMA_GIT_HEAD_PATH=""
        _PROGRAMA_GIT_HEAD_SIGNATURE=""
        _PROGRAMA_PR_FORCE=1
        _programa_stop_pr_poll_loop
    fi
}

_programa_tmux_sync_programa_environment() {
    if [[ -n "$TMUX" ]]; then
        _programa_tmux_refresh_programa_environment
    else
        _programa_tmux_publish_programa_environment
    fi
}

_programa_git_resolve_head_path() {
    # Resolve the HEAD file path without invoking git (fast; works for worktrees).
    local dir="$PWD"
    while :; do
        if [[ -d "$dir/.git" ]]; then
            printf '%s\n' "$dir/.git/HEAD"
            return 0
        fi
        if [[ -f "$dir/.git" ]]; then
            local line gitdir
            IFS= read -r line < "$dir/.git" || line=""
            if [[ "$line" == gitdir:* ]]; then
                gitdir="${line#gitdir:}"
                gitdir="${gitdir## }"
                gitdir="${gitdir%% }"
                [[ -n "$gitdir" ]] || return 1
                [[ "$gitdir" != /* ]] && gitdir="$dir/$gitdir"
                printf '%s\n' "$gitdir/HEAD"
                return 0
            fi
        fi
        [[ "$dir" == "/" || -z "$dir" ]] && break
        dir="$(dirname "$dir")"
    done
    return 1
}

_programa_git_head_signature() {
    local head_path="$1"
    [[ -n "$head_path" && -r "$head_path" ]] || return 1
    local line
    IFS= read -r line < "$head_path" || return 1
    printf '%s\n' "$line"
}

_programa_report_tty_params() {
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 0
    [[ -n "$_PROGRAMA_TTY_NAME" ]] || return 0

    local workspace_id="" tty_name_json params
    workspace_id="$(_programa_relay_workspace_id)" || workspace_id="$PROGRAMA_TAB_ID"
    tty_name_json="$(_programa_json_escape "$_PROGRAMA_TTY_NAME")"
    params="{\"workspace_id\":\"$workspace_id\",\"tty_name\":\"$tty_name_json\""
    if [[ -z "$TMUX" ]]; then
        [[ -n "$PROGRAMA_PANEL_ID" ]] || return 0
        params+=",\"surface_id\":\"$PROGRAMA_PANEL_ID\""
    fi
    params+="}"

    printf '%s\n' "$params"
}

_programa_report_tty_payload() {
    local params=""
    params="$(_programa_report_tty_params)"
    [[ -n "$params" ]] || return 0
    _programa_json_rpc_frame "surface.report_tty" "$params"
}

_programa_report_tty_once() {
    # Send the TTY name to the app once per session so the batched port scanner
    # knows which TTY belongs to this panel.
    (( _PROGRAMA_TTY_REPORTED )) && return 0
    _programa_has_port_scan_transport || return 0

    if _programa_socket_is_unix; then
        local params=""
        params="$(_programa_report_tty_params)"
        [[ -n "$params" ]] || return 0
        _programa_relay_rpc "surface.report_tty" "$params" || return 0
        _PROGRAMA_TTY_REPORTED=1
    else
        [[ -n "$_PROGRAMA_TTY_NAME" ]] || return 0
        # Keep the first relay TTY report synchronous so the server can resolve
        # the target surface before command-start kicks begin their scan burst.
        _programa_report_tty_via_relay || return 0
        _PROGRAMA_TTY_REPORTED=1
    fi
}

_programa_report_shell_activity_state() {
    local state="$1"
    [[ -n "$state" ]] || return 0
    [[ -S "$PROGRAMA_SOCKET_PATH" ]] || return 0
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 0
    [[ -n "$PROGRAMA_PANEL_ID" ]] || return 0
    [[ "$_PROGRAMA_SHELL_ACTIVITY_LAST" == "$state" ]] && return 0
    local workspace_id="" state_json params
    workspace_id="$(_programa_relay_workspace_id)" || workspace_id="$PROGRAMA_TAB_ID"
    state_json="$(_programa_json_escape "$state")"
    params="{\"workspace_id\":\"$workspace_id\",\"surface_id\":\"$PROGRAMA_PANEL_ID\",\"state\":\"$state_json\"}"
    if (( BASH_SUBSHELL > 0 )); then
        # bash 4.4-5.2 runs preexec from PS0 in a `$(...)` subshell, where a ticket taken here
        # is lost to the parent; keep that one report synchronous so ordering still holds.
        _programa_relay_rpc "surface.report_shell_state" "$params" || return 0
    else
        _programa_relay_rpc_ordered_bg "surface.report_shell_state" "$params" || return 0
    fi
    _PROGRAMA_SHELL_ACTIVITY_LAST="$state"
}

_programa_ports_kick() {
    local reason="${1:-command}"
    # Lightweight: just tell the app to run a batched scan for this panel.
    # The app coalesces kicks across all panels and runs a single in-process scan.
    _programa_has_port_scan_transport || return 0
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 0
    if _programa_socket_is_unix; then
        [[ -n "$PROGRAMA_PANEL_ID" ]] || return 0
    fi
    _PROGRAMA_PORTS_LAST_RUN="$(_programa_now)"
    if _programa_socket_is_unix; then
        local workspace_id="" reason_json params
        workspace_id="$(_programa_relay_workspace_id)" || workspace_id="$PROGRAMA_TAB_ID"
        reason_json="$(_programa_json_escape "$reason")"
        params="{\"workspace_id\":\"$workspace_id\",\"surface_id\":\"$PROGRAMA_PANEL_ID\",\"reason\":\"$reason_json\"}"
        {
            _programa_relay_rpc "surface.ports_kick" "$params"
        } >/dev/null 2>&1 & disown
    else
        _programa_ports_kick_via_relay "$reason"
    fi
}

_programa_clear_pr_for_panel() {
    [[ -S "$PROGRAMA_SOCKET_PATH" ]] || return 0
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 0
    [[ -n "$PROGRAMA_PANEL_ID" ]] || return 0
    local workspace_id="" params
    workspace_id="$(_programa_relay_workspace_id)" || workspace_id="$PROGRAMA_TAB_ID"
    params="{\"workspace_id\":\"$workspace_id\",\"surface_id\":\"$PROGRAMA_PANEL_ID\"}"
    # Synchronous: must arrive before the next report_pr from the poll loop.
    _programa_relay_rpc "surface.clear_pr" "$params"
}

_programa_pr_output_indicates_no_pull_request() {
    local output="$1"
    output="$(printf '%s' "$output" | tr '[:upper:]' '[:lower:]')"
    [[ "$output" == *"no pull requests found"* \
        || "$output" == *"no pull request found"* \
        || "$output" == *"no pull requests associated"* \
        || "$output" == *"no pull request associated"* ]]
}

_programa_github_repo_slug_for_path() {
    local repo_path="$1"
    local remote_url="" path_part=""
    [[ -n "$repo_path" ]] || return 0

    remote_url="$(git -C "$repo_path" remote get-url origin 2>/dev/null)"
    [[ -n "$remote_url" ]] || return 0

    case "$remote_url" in
        git@github.com:*)
            path_part="${remote_url#git@github.com:}"
            ;;
        ssh://git@github.com/*)
            path_part="${remote_url#ssh://git@github.com/}"
            ;;
        https://github.com/*)
            path_part="${remote_url#https://github.com/}"
            ;;
        http://github.com/*)
            path_part="${remote_url#http://github.com/}"
            ;;
        git://github.com/*)
            path_part="${remote_url#git://github.com/}"
            ;;
        *)
            return 0
            ;;
    esac

    path_part="${path_part%.git}"
    [[ "$path_part" == */* ]] || return 0
    printf '%s\n' "$path_part"
}

_programa_pr_cache_prefix() {
    [[ -n "$PROGRAMA_PANEL_ID" ]] || return 1
    printf '%s\n' "/tmp/programa-pr-cache-${PROGRAMA_PANEL_ID}"
}

_programa_pr_force_signal_path() {
    [[ -n "$PROGRAMA_PANEL_ID" ]] || return 1
    printf '%s\n' "/tmp/programa-pr-force-${PROGRAMA_PANEL_ID}"
}

_programa_pr_debug_log() {
    (( _PROGRAMA_PR_DEBUG )) || return 0

    local branch="$1"
    local event="$2"
    local now
    now="$(_programa_now)"
    printf '%s\tbranch=%s\tevent=%s\n' "$now" "$branch" "$event" >> /tmp/programa-pr-debug.log
}

_programa_pr_cache_clear() {
    local prefix=""
    prefix="$(_programa_pr_cache_prefix 2>/dev/null || true)"
    if [[ -n "$prefix" ]]; then
        /bin/rm -f -- \
            "${prefix}.branch" \
            "${prefix}.repo" \
            "${prefix}.result" \
            "${prefix}.timestamp" \
            "${prefix}.no-pr-branch" \
            >/dev/null 2>&1 || true
    fi

    _PROGRAMA_PR_LAST_BRANCH=""
    _PROGRAMA_PR_NO_PR_BRANCH=""
}

_programa_pr_request_probe() {
    local signal_path=""
    signal_path="$(_programa_pr_force_signal_path 2>/dev/null || true)"
    [[ -n "$signal_path" ]] || return 0
    : >| "$signal_path"
}

_programa_report_pr_for_path() {
    local repo_path="$1"
    local force_probe="${2:-0}"
    [[ -n "$repo_path" ]] || {
        _programa_pr_cache_clear
        _programa_clear_pr_for_panel
        return 0
    }
    [[ -d "$repo_path" ]] || {
        _programa_pr_cache_clear
        _programa_clear_pr_for_panel
        return 0
    }
    [[ -S "$PROGRAMA_SOCKET_PATH" ]] || return 0
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 0
    [[ -n "$PROGRAMA_PANEL_ID" ]] || return 0

    local branch repo_slug="" gh_output="" gh_error="" err_file="" gh_status number state url status_opt=""
    local now prefix="" branch_file="" repo_file="" result_file="" timestamp_file="" no_pr_branch_file=""
    local cache_branch="" cache_result="" cache_no_pr_branch=""
    local -a gh_repo_args=()
    now="$(_programa_now)"
    branch="$(git -C "$repo_path" branch --show-current 2>/dev/null)"
    if [[ -z "$branch" ]] || ! command -v gh >/dev/null 2>&1; then
        _programa_pr_debug_log "$branch" "cache-miss:clear"
        _programa_pr_cache_clear
        _programa_clear_pr_for_panel
        return 0
    fi

    prefix="$(_programa_pr_cache_prefix 2>/dev/null || true)"
    if [[ -n "$prefix" ]]; then
        branch_file="${prefix}.branch"
        repo_file="${prefix}.repo"
        result_file="${prefix}.result"
        timestamp_file="${prefix}.timestamp"
        no_pr_branch_file="${prefix}.no-pr-branch"
        [[ -r "$branch_file" ]] && cache_branch="$(<"$branch_file")"
        [[ -r "$result_file" ]] && cache_result="$(<"$result_file")"
        [[ -r "$no_pr_branch_file" ]] && cache_no_pr_branch="$(<"$no_pr_branch_file")"
    fi

    _PROGRAMA_PR_LAST_BRANCH="$cache_branch"
    _PROGRAMA_PR_NO_PR_BRANCH="$cache_no_pr_branch"
    if [[ "$cache_branch" == "$branch" && -n "$cache_result" ]]; then
        _programa_pr_debug_log "$branch" "cache-refresh"
    else
        _programa_pr_debug_log "$branch" "cache-miss"
    fi

    repo_slug="$(_programa_github_repo_slug_for_path "$repo_path")"
    if [[ -n "$repo_slug" ]]; then
        gh_repo_args=(--repo "$repo_slug")
    fi

    err_file="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/programa-gh-pr-view.XXXXXX" 2>/dev/null || true)"
    [[ -n "$err_file" ]] || return 1
    gh_output="$(
        builtin cd "$repo_path" 2>/dev/null \
            && gh pr view "$branch" \
                "${gh_repo_args[@]}" \
                --json number,state,url \
                --jq '[.number, .state, .url] | @tsv' \
                2>"$err_file"
    )"
    gh_status=$?
    if [[ -f "$err_file" ]]; then
        gh_error="$("/bin/cat" -- "$err_file" 2>/dev/null || true)"
        /bin/rm -f -- "$err_file" >/dev/null 2>&1 || true
    fi

    if (( gh_status != 0 )) || [[ -z "$gh_output" ]]; then
        if (( gh_status == 0 )) && [[ -z "$gh_output" ]]; then
            if [[ -n "$prefix" ]]; then
                printf '%s\n' "$branch" >| "$branch_file"
                printf '%s\n' "$repo_path" >| "$repo_file"
                printf '%s\n' "$now" >| "$timestamp_file"
                printf '%s\n' "none" >| "$result_file"
                printf '%s\n' "$branch" >| "$no_pr_branch_file"
            fi
            _PROGRAMA_PR_LAST_BRANCH="$branch"
            _PROGRAMA_PR_NO_PR_BRANCH="$branch"
            _programa_clear_pr_for_panel
            return 0
        fi
        if _programa_pr_output_indicates_no_pull_request "$gh_error"; then
            if [[ -n "$prefix" ]]; then
                printf '%s\n' "$branch" >| "$branch_file"
                printf '%s\n' "$repo_path" >| "$repo_file"
                printf '%s\n' "$now" >| "$timestamp_file"
                printf '%s\n' "none" >| "$result_file"
                printf '%s\n' "$branch" >| "$no_pr_branch_file"
            fi
            _PROGRAMA_PR_LAST_BRANCH="$branch"
            _PROGRAMA_PR_NO_PR_BRANCH="$branch"
            _programa_clear_pr_for_panel
            return 0
        fi

        # Always scope PR detection to the exact current branch. Preserve the
        # last-known PR badge when gh fails transiently, then retry on the next
        # background poll instead of showing a mismatched PR.
        return 1
    fi

    IFS=$'\t' read -r number state url <<< "$gh_output"
    if [[ -z "$number" || -z "$url" ]]; then
        return 1
    fi

    case "$state" in
        MERGED) status_opt="merged" ;;
        OPEN) status_opt="open" ;;
        CLOSED) status_opt="closed" ;;
        *) return 1 ;;
    esac

    if [[ -n "$prefix" ]]; then
        printf '%s\n' "$branch" >| "$branch_file"
        printf '%s\n' "$repo_path" >| "$repo_file"
        printf '%s\n' "$now" >| "$timestamp_file"
        printf '%s\t%s\t%s\t%s\n' "pr" "$number" "$state" "$url" >| "$result_file"
        /bin/rm -f -- "$no_pr_branch_file" >/dev/null 2>&1 || true
    fi
    _PROGRAMA_PR_LAST_BRANCH="$branch"
    _PROGRAMA_PR_NO_PR_BRANCH=""

    local workspace_id="" branch_json url_json params
    workspace_id="$(_programa_relay_workspace_id)" || workspace_id="$PROGRAMA_TAB_ID"
    branch_json="$(_programa_json_escape "$branch")"
    url_json="$(_programa_json_escape "$url")"
    params="{\"workspace_id\":\"$workspace_id\",\"surface_id\":\"$PROGRAMA_PANEL_ID\",\"number\":$number,\"url\":\"$url_json\",\"state\":\"$status_opt\",\"branch\":\"$branch_json\"}"
    _programa_relay_rpc "surface.report_pr" "$params"
}

_programa_child_pids() {
    local parent_pid="$1"
    [[ -n "$parent_pid" ]] || return 0
    /bin/ps -ax -o pid= -o ppid= 2>/dev/null | /usr/bin/awk -v parent="$parent_pid" '$2 == parent { print $1 }'
}

_programa_kill_process_tree() {
    local pid="$1"
    local signal="${2:-TERM}"
    local child_pid=""
    [[ -n "$pid" ]] || return 0

    while IFS= read -r child_pid; do
        [[ -n "$child_pid" ]] || continue
        [[ "$child_pid" == "$pid" ]] && continue
        _programa_kill_process_tree "$child_pid" "$signal"
    done < <(_programa_child_pids "$pid")

    kill "-$signal" "$pid" >/dev/null 2>&1 || true
}

_programa_run_pr_probe_with_timeout() {
    local repo_path="$1"
    local force_probe="${2:-0}"
    local probe_pid=""
    local started_at=""
    local now=""
    started_at="$(_programa_now)"
    now=$started_at

    (
        _programa_report_pr_for_path "$repo_path" "$force_probe"
    ) &
    probe_pid=$!

    while kill -0 "$probe_pid" >/dev/null 2>&1; do
        sleep 1
        now="$(_programa_now)"
        if (( _PROGRAMA_ASYNC_JOB_TIMEOUT > 0 )) && (( now - started_at >= _PROGRAMA_ASYNC_JOB_TIMEOUT )); then
            _programa_kill_process_tree "$probe_pid" TERM
            sleep 0.2
            if kill -0 "$probe_pid" >/dev/null 2>&1; then
                _programa_kill_process_tree "$probe_pid" KILL
                sleep 0.2
            fi
            if ! kill -0 "$probe_pid" >/dev/null 2>&1; then
                wait "$probe_pid" >/dev/null 2>&1 || true
            fi
            return 1
        fi
    done

    wait "$probe_pid"
}

_programa_halt_pr_poll_loop() {
    if [[ -n "$_PROGRAMA_PR_POLL_PID" ]]; then
        # Process-group kill: background jobs are process-group leaders, so
        # negative PID kills the loop + all descendants (gh, sleep) without
        # the synchronous /bin/ps + awk of tree-kill (~5-13ms).
        kill -KILL -- -"$_PROGRAMA_PR_POLL_PID" 2>/dev/null || true
    fi
    local signal_path=""
    signal_path="$(_programa_pr_force_signal_path 2>/dev/null || true)"
    [[ -n "$signal_path" ]] && /bin/rm -f -- "$signal_path" >/dev/null 2>&1 || true
    _PROGRAMA_PR_POLL_PID=""
    _PROGRAMA_PR_POLL_PWD=""
}

_programa_stop_pr_poll_loop() {
    _programa_halt_pr_poll_loop
    _programa_pr_cache_clear
}

_programa_start_pr_poll_loop() {
    [[ -S "$PROGRAMA_SOCKET_PATH" ]] || return 0
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 0
    [[ -n "$PROGRAMA_PANEL_ID" ]] || return 0

    local watch_pwd="${1:-$PWD}"
    local force_restart="${2:-0}"
    local watch_shell_pid="$$"
    local interval="${_PROGRAMA_PR_POLL_INTERVAL:-45}"

    if [[ "$force_restart" != "1" && "$watch_pwd" == "$_PROGRAMA_PR_POLL_PWD" && -n "$_PROGRAMA_PR_POLL_PID" ]] \
        && kill -0 "$_PROGRAMA_PR_POLL_PID" 2>/dev/null; then
        return 0
    fi

    if [[ -n "$_PROGRAMA_PR_POLL_PID" ]] && kill -0 "$_PROGRAMA_PR_POLL_PID" 2>/dev/null; then
        _programa_halt_pr_poll_loop
    else
        _PROGRAMA_PR_POLL_PID=""
    fi
    _PROGRAMA_PR_POLL_PWD="$watch_pwd"

    (
        local signal_path=""
        signal_path="$(_programa_pr_force_signal_path 2>/dev/null || true)"
        while :; do
            kill -0 "$watch_shell_pid" 2>/dev/null || break
            local force_probe=0
            if [[ -n "$signal_path" && -f "$signal_path" ]]; then
                force_probe=1
                /bin/rm -f -- "$signal_path" >/dev/null 2>&1 || true
            fi
            _programa_run_pr_probe_with_timeout "$watch_pwd" "$force_probe" || true

            local slept=0
            while (( slept < interval )); do
                kill -0 "$watch_shell_pid" 2>/dev/null || exit 0
                if [[ -n "$signal_path" && -f "$signal_path" ]]; then
                    break
                fi
                sleep 1
                slept=$(( slept + 1 ))
            done
        done
    ) >/dev/null 2>&1 &
    _PROGRAMA_PR_POLL_PID=$!
    disown 2>/dev/null
}

_programa_bash_cleanup() {
    _programa_stop_pr_poll_loop
}

_programa_command_starts_nested_shell() {
    local cmd="$1"
    local -a words=()
    read -r -a words <<< "$cmd"

    local index=0
    local word base
    while (( index < ${#words[@]} )); do
        word="${words[index]}"

        case "$word" in
            *=*)
                index=$(( index + 1 ))
                continue ;;
            exec|command|builtin|noglob|time)
                index=$(( index + 1 ))
                continue ;;
            env)
                index=$(( index + 1 ))
                while (( index < ${#words[@]} )); do
                    word="${words[index]}"
                    case "$word" in
                        -*|*=*)
                            index=$(( index + 1 ))
                            continue ;;
                    esac
                    break
                done
                continue ;;
        esac

        base="${word##*/}"
        case "$base" in
            bash|zsh|sh|fish|nu|nix-shell)
                return 0 ;;
            nix)
                local next_index=$(( index + 1 ))
                local next_word="${words[next_index]:-}"
                case "$next_word" in
                    develop|shell)
                        return 0 ;;
                esac ;;
        esac

        return 1
    done

    return 1
}

_programa_preexec_command() {
    local cmd="${1:-${BASH_COMMAND:-}}"
    _programa_tmux_sync_programa_environment

    local programa_has_unix_socket=0
    _programa_socket_is_unix && programa_has_unix_socket=1
    (( programa_has_unix_socket )) || _programa_has_port_scan_transport || return 0
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 0

    if [[ -z "$_PROGRAMA_TTY_NAME" ]]; then
        local t
        t="$(tty 2>/dev/null || true)"
        t="${t##*/}"
        [[ -n "$t" && "$t" != "not a tty" ]] && _PROGRAMA_TTY_NAME="$t"
    fi

    _programa_report_shell_activity_state running
    _programa_report_tty_once
    _programa_ports_kick command
    _programa_halt_pr_poll_loop
    if _programa_command_starts_nested_shell "$cmd"; then
        return 0
    fi
}

_programa_bash_preexec_hook() {
    _programa_preexec_command "$@"
}

_programa_reset_terminal_leftover_modes() {
    [[ -t 1 || -n "${PROGRAMA_TEST_FORCE_KEYBOARD_RESET:-}" ]] || return 0
    # A TUI killed mid-run (SIGKILL, a crash) leaves its modes on: mouse
    # reporting types reports like 35;1;13M at the prompt. The shell is the
    # foreground job here, before readline turns bracketed paste back on. A
    # hidden cursor comes back. Cursor-key mode (?1) stays, as in zsh, where
    # zle sets it after the prompt hook.
    printf '\033[?9l\033[?1000l\033[?1002l\033[?1003l\033[?1005l\033[?1006l\033[?1015l\033[?1016l\033[?1004l\033[?2004l\033[?25h'
    # Leaving the alternate screen restores a saved cursor; ESC 7 makes that
    # the prompt's own spot on Ghostty's primary screen. tmux and screen keep
    # the 1049 cursor apart from ESC 7, so there the prompt would jump.
    [[ -n "${TMUX:-}${STY:-}" ]] || printf '\033\067\033[?1049l'
}

_programa_prompt_command() {
    # Runs before the socket checks below: a pane whose app socket is gone
    # still has the dead TUI's mouse modes on.
    _programa_reset_terminal_leftover_modes
    _programa_tmux_sync_programa_environment

    local programa_has_unix_socket=0
    _programa_socket_is_unix && programa_has_unix_socket=1
    (( programa_has_unix_socket )) || _programa_has_port_scan_transport || return 0
    [[ -n "$PROGRAMA_TAB_ID" ]] || return 0

    if [[ -z "$_PROGRAMA_TTY_NAME" ]]; then
        local t
        t="$(tty 2>/dev/null || true)"
        t="${t##*/}"
        [[ "$t" != "not a tty" ]] && _PROGRAMA_TTY_NAME="$t"
    fi

    # Only report `prompt` when bash supports PS0 preexec (>= 4.4); on macOS's
    # /bin/bash 3.2 no preexec hook exists to transition back to `running`, so
    # reporting `prompt` alone pins the panel in `.promptIdle` and suppresses
    # close confirmation while a foreground command is running.
    if [[ -n "$PROGRAMA_PANEL_ID" ]] && (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
        _programa_report_shell_activity_state prompt
    fi
    _programa_report_tty_once

    local now
    now="$(_programa_now)"
    if (( ! programa_has_unix_socket )); then
        if (( now - _PROGRAMA_PORTS_LAST_RUN >= 10 )); then
            _programa_ports_kick refresh
        fi
        return 0
    fi

    [[ -n "$PROGRAMA_PANEL_ID" ]] || return 0
    local pwd="$PWD"

    # Post-wake socket writes can occasionally leave a probe process wedged.
    # If one probe is stale, clear the guard so fresh async probes can resume.
    if [[ -n "$_PROGRAMA_GIT_JOB_PID" ]]; then
        if ! kill -0 "$_PROGRAMA_GIT_JOB_PID" 2>/dev/null; then
            _PROGRAMA_GIT_JOB_PID=""
            _PROGRAMA_GIT_JOB_STARTED_AT=0
        elif (( _PROGRAMA_GIT_JOB_STARTED_AT > 0 )) && (( now - _PROGRAMA_GIT_JOB_STARTED_AT >= _PROGRAMA_ASYNC_JOB_TIMEOUT )); then
            _PROGRAMA_GIT_JOB_PID=""
            _PROGRAMA_GIT_JOB_STARTED_AT=0
        fi
    fi

    # Resolve TTY name once.
    if [[ -z "$_PROGRAMA_TTY_NAME" ]]; then
        local t
        t="$(tty 2>/dev/null || true)"
        t="${t##*/}"
        [[ "$t" != "not a tty" ]] && _PROGRAMA_TTY_NAME="$t"
    fi

    _programa_report_tty_once

    # CWD: keep the app in sync with the actual shell directory.
    if [[ "$pwd" != "$_PROGRAMA_PWD_LAST_PWD" ]]; then
        local workspace_id="" pwd_json params
        workspace_id="$(_programa_relay_workspace_id)" || workspace_id="$PROGRAMA_TAB_ID"
        pwd_json="$(_programa_json_escape "$pwd")"
        params="{\"workspace_id\":\"$workspace_id\",\"surface_id\":\"$PROGRAMA_PANEL_ID\",\"path\":\"$pwd_json\"}"
        if _programa_relay_rpc "surface.report_pwd" "$params"; then
            _PROGRAMA_PWD_LAST_PWD="$pwd"
        fi
    fi

    # Branch can change via aliases/tools while an older probe is still in flight.
    # Track .git/HEAD content so we can restart stale probes immediately.
    local git_head_changed=0
    if [[ "$pwd" != "$_PROGRAMA_GIT_HEAD_LAST_PWD" ]]; then
        _PROGRAMA_GIT_HEAD_LAST_PWD="$pwd"
        _PROGRAMA_GIT_HEAD_PATH="$(_programa_git_resolve_head_path 2>/dev/null || true)"
        _PROGRAMA_GIT_HEAD_SIGNATURE=""
    fi
    if [[ -n "$_PROGRAMA_GIT_HEAD_PATH" ]]; then
        local head_signature
        head_signature="$(_programa_git_head_signature "$_PROGRAMA_GIT_HEAD_PATH" 2>/dev/null || true)"
        if [[ -n "$head_signature" ]]; then
            if [[ -z "$_PROGRAMA_GIT_HEAD_SIGNATURE" ]]; then
                # The first observed HEAD value is just the session baseline.
                # Treating it as a branch change clears restore-seeded PR badges
                # before the first background probe can confirm the current PR.
                _PROGRAMA_GIT_HEAD_SIGNATURE="$head_signature"
            elif [[ "$head_signature" != "$_PROGRAMA_GIT_HEAD_SIGNATURE" ]]; then
                _PROGRAMA_GIT_HEAD_SIGNATURE="$head_signature"
                git_head_changed=1
                # Also invalidate the PR poller so it refreshes with the new branch.
                _PROGRAMA_PR_FORCE=1
            fi
        fi
    fi

    # Git branch/dirty can change without a directory change (e.g. `git checkout`),
    # so update on every prompt (still async + de-duped by the running-job check).
    # When pwd changes (cd into a different repo), kill the old probe and start fresh
    # so the sidebar picks up the new branch immediately.
    if [[ -n "$_PROGRAMA_GIT_JOB_PID" ]] && kill -0 "$_PROGRAMA_GIT_JOB_PID" 2>/dev/null; then
        if [[ "$pwd" != "$_PROGRAMA_GIT_LAST_PWD" || "$git_head_changed" == "1" ]]; then
            kill "$_PROGRAMA_GIT_JOB_PID" >/dev/null 2>&1 || true
            _PROGRAMA_GIT_JOB_PID=""
            _PROGRAMA_GIT_JOB_STARTED_AT=0
        fi
    fi

    if [[ -z "$_PROGRAMA_GIT_JOB_PID" ]] || ! kill -0 "$_PROGRAMA_GIT_JOB_PID" 2>/dev/null; then
        _PROGRAMA_GIT_LAST_PWD="$pwd"
        _PROGRAMA_GIT_LAST_RUN=$now
        (
            # Skip git operations if not in a git repository to avoid TCC prompts
            git rev-parse --git-dir >/dev/null 2>&1 || exit 0
            # No `git status` here: it runs the repository's configured commands
            # (core.fsmonitor, filter drivers). The app computes dirty with its hardened probe.
            local branch workspace_id="" params
            branch=$(git branch --show-current 2>/dev/null)
            workspace_id="$(_programa_relay_workspace_id)" || workspace_id="$PROGRAMA_TAB_ID"
            if [[ -n "$branch" ]]; then
                local branch_json
                branch_json="$(_programa_json_escape "$branch")"
                params="{\"workspace_id\":\"$workspace_id\",\"surface_id\":\"$PROGRAMA_PANEL_ID\",\"branch\":\"$branch_json\"}"
                _programa_relay_rpc "surface.report_git_branch" "$params"
            else
                params="{\"workspace_id\":\"$workspace_id\",\"surface_id\":\"$PROGRAMA_PANEL_ID\"}"
                _programa_relay_rpc "surface.clear_git_branch" "$params"
            fi
        ) >/dev/null 2>&1 &
        _PROGRAMA_GIT_JOB_PID=$!
        disown 2>/dev/null
        _PROGRAMA_GIT_JOB_STARTED_AT=$now
    fi

    # Pull request metadata is remote state. Keep polling while the shell sits
    # at a prompt so newly created or merged PRs appear without another command.
    local should_restart_pr_poll=0
    local should_signal_pr_probe=0
    local pr_context_changed=0
    if [[ -n "$_PROGRAMA_PR_POLL_PWD" && "$pwd" != "$_PROGRAMA_PR_POLL_PWD" ]]; then
        pr_context_changed=1
    elif [[ "$git_head_changed" == "1" ]]; then
        pr_context_changed=1
    fi
    if [[ "$pwd" != "$_PROGRAMA_PR_POLL_PWD" || "$git_head_changed" == "1" ]]; then
        should_restart_pr_poll=1
    elif (( _PROGRAMA_PR_FORCE )); then
        if [[ -n "$_PROGRAMA_PR_POLL_PID" ]] && kill -0 "$_PROGRAMA_PR_POLL_PID" 2>/dev/null; then
            should_signal_pr_probe=1
        else
            should_restart_pr_poll=1
        fi
    elif [[ -z "$_PROGRAMA_PR_POLL_PID" ]] || ! kill -0 "$_PROGRAMA_PR_POLL_PID" 2>/dev/null; then
        should_restart_pr_poll=1
    fi

    if (( pr_context_changed )); then
        _programa_pr_cache_clear
        _programa_clear_pr_for_panel
    fi

    if (( should_signal_pr_probe )); then
        _PROGRAMA_PR_FORCE=0
        _programa_pr_request_probe
    fi

    if (( should_restart_pr_poll )); then
        _PROGRAMA_PR_FORCE=0
        _programa_start_pr_poll_loop "$pwd" 1
    fi

    # Ports: lightweight kick to the app's batched scanner every ~10s.
    if (( now - _PROGRAMA_PORTS_LAST_RUN >= 10 )); then
        _programa_ports_kick refresh
    fi
}

_programa_install_prompt_command() {
    [[ -n "${_PROGRAMA_PROMPT_INSTALLED:-}" ]] && return 0
    _PROGRAMA_PROMPT_INSTALLED=1

    local decl
    decl="$(declare -p PROMPT_COMMAND 2>/dev/null || true)"
    if [[ "$decl" == "declare -a"* ]]; then
        local existing=0
        local item
        for item in "${PROMPT_COMMAND[@]}"; do
            [[ "$item" == "_programa_prompt_command" ]] && existing=1 && break
        done
        if (( existing == 0 )); then
            PROMPT_COMMAND=("_programa_prompt_command" "${PROMPT_COMMAND[@]}")
        fi
    else
        case ";$PROMPT_COMMAND;" in
            *";_programa_prompt_command;"*) ;;
            *)
                if [[ -n "$PROMPT_COMMAND" ]]; then
                    PROMPT_COMMAND="_programa_prompt_command;$PROMPT_COMMAND"
                else
                    PROMPT_COMMAND="_programa_prompt_command"
                fi
                ;;
        esac
    fi

        if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
        if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 3) )); then
            builtin readonly _PROGRAMA_BASH_PS0='${ _programa_bash_preexec_hook "$BASH_COMMAND"; }'
        else
            builtin readonly _PROGRAMA_BASH_PS0='$(_programa_bash_preexec_hook "$BASH_COMMAND" >/dev/null)'
        fi
        if [[ "$PS0" != *"${_PROGRAMA_BASH_PS0}"* ]]; then
            PS0=$PS0"${_PROGRAMA_BASH_PS0}"
        fi
    fi
}

# Ensure Resources/bin is at the front of PATH, and remove the app's
# Contents/MacOS entry so the GUI programa binary cannot shadow the CLI programa.
# Shell init (.bashrc/.bash_profile) may prepend other dirs after launch.
_programa_fix_path() {
    if [[ -n "${GHOSTTY_BIN_DIR:-}" ]]; then
        local gui_dir="${GHOSTTY_BIN_DIR%/}"
        local bin_dir="${gui_dir%/MacOS}/Resources/bin"
        if [[ -d "$bin_dir" ]]; then
            local new_path=":${PATH}:"
            new_path="${new_path//:${bin_dir}:/:}"
            new_path="${new_path//:${gui_dir}:/:}"
            new_path="${new_path#:}"
            new_path="${new_path%:}"
            PATH="${bin_dir}:${new_path}"
        fi
    fi
}
_programa_fix_path
unset -f _programa_fix_path

_programa_install_prompt_command
