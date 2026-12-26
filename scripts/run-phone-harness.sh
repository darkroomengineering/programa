#!/usr/bin/env bash
set -euo pipefail

# Pairs the iPhone app, running in a simulator, with the Mac app over the normal relays, then uses the phone
# against a stand-in agent, a scratch repository and the Mac's keep-awake hold. Each check runs on its own, so
# one failure leaves the rest of the results. Runs in .github/workflows/nightly-extended-tests.yml (phone-harness job)
# on a throwaway runner: it launches the Debug app, uses the general pasteboard and creates a simulator.
#
#   run-phone-harness.sh build   build the iPhone app and its UI tests for the simulator, boot it, launch the app
#   run-phone-harness.sh pair    pair the two apps and run the checks
#
# Required environment:
#   PROGRAMA_DERIVED_DATA_DIR   absolute DerivedData path holding the built Mac app and UI test bundle (pair)
#   PROGRAMA_PHONE_HARNESS_DIR  absolute work directory; <dir>/upload holds everything that is safe to upload
#
# The pairing code is a live credential for 300 seconds. It is only ever in a mode-600 file, on the two
# pasteboards and on screen as a QR code. Result bundles can hold a screenshot of that QR code, so they stay
# out of upload/, which gets named screenshots and logs that were searched for the code.

cd "$(dirname "$0")/.."

HARNESS_DIR="${PROGRAMA_PHONE_HARNESS_DIR:?set PROGRAMA_PHONE_HARNESS_DIR to an absolute path}"
[[ "$HARNESS_DIR" == /* ]] || { echo "PROGRAMA_PHONE_HARNESS_DIR must be absolute" >&2; exit 1; }
if [[ "${GITHUB_ACTIONS:-}" != "true" ]]; then
  echo "This launches the Debug app and takes over the pasteboard; run it on a CI runner." >&2
  exit 1
fi

UPLOAD_DIR="$HARNESS_DIR/upload"
WORK_DIR="$HARNESS_DIR/work"
PHONE_DERIVED_DATA="$HARNESS_DIR/derived-data"
PHONE_ID_FILE="$HARNESS_DIR/simulator-id"
mkdir -p "$UPLOAD_DIR" "$WORK_DIR"

fail() {
  echo "::error::$1" >&2
  exit 1
}

# The one .xctestrun a build-for-testing left in a DerivedData directory.
test_run_file() {
  local files=("$1"/Build/Products/*.xctestrun)
  [[ ${#files[@]} -eq 1 && -f "${files[0]}" ]] || fail "expected one .xctestrun in $1/Build/Products"
  printf '%s\n' "${files[0]}"
}

# Copies the screenshots a test attached under a "phone-" or "mac-" name. XCTest's own failure
# screenshots and recordings have other names and stay behind.
collect_screenshots() {
  local bundle="$1" exported="$1.attachments"
  [[ -d "$bundle" ]] || return 0
  xcrun xcresulttool export attachments --path "$bundle" --output-path "$exported" >/dev/null || return 0
  python3 - "$exported" "$UPLOAD_DIR" <<'PY'
import json, pathlib, re, shutil, sys

exported, upload = map(pathlib.Path, sys.argv[1:])
for test in json.loads((exported / "manifest.json").read_text()):
    for attachment in test["attachments"]:
        name = re.match(r"((?:phone|mac)-[a-z-]+)_", attachment["suggestedHumanReadableName"])
        if name:
            source = exported / attachment["exportedFileName"]
            target, number = upload / (name.group(1) + source.suffix), 1
            while target.exists():
                number += 1
                target = upload / f"{name.group(1)}-{number}{source.suffix}"
            shutil.copy(source, target)
PY
}

# Runs one phone test, "Class/testMethod", with NAME=value settings for it. LOG_NAME tells two runs apart.
run_phone_test() {
  local test="$1" name="${LOG_NAME:-${1#*/}}" status=0 setting
  shift
  # xcodebuild refuses a result bundle that is already there, and two checks run the same test.
  while [[ -e "$WORK_DIR/$name.xcresult" ]]; do name+="-again"; done
  local settings=()
  for setting in "$@"; do settings+=("TEST_RUNNER_PROGRAMA_PHONE_HARNESS_$setting"); done
  env ${settings[@]+"${settings[@]}"} xcodebuild test-without-building \
    -xctestrun "$(test_run_file "$PHONE_DERIVED_DATA")" \
    -destination "platform=iOS Simulator,id=$(cat "$PHONE_ID_FILE")" \
    -only-testing:"ProgramaUITests/$test" \
    -resultBundlePath "$WORK_DIR/$name.xcresult" \
    > "$WORK_DIR/$name.log" 2>&1 || status=$?
  collect_screenshots "$WORK_DIR/$name.xcresult"
  return "$status"
}

build() {
  local phone app
  phone="$(xcrun simctl create "Programa Harness" "iPhone 17")"
  printf '%s\n' "$phone" > "$PHONE_ID_FILE"
  xcrun simctl boot "$phone"

  (cd ios && xcodegen generate)
  # SwiftTerm runs a build plugin, and nobody is here to approve it. Its package is pinned by revision, so
  # -skipPackagePluginValidation lets through the plugin that was read.
  if ! xcodebuild build-for-testing \
    -project ios/Programa.xcodeproj -scheme Programa -configuration Debug \
    -destination "platform=iOS Simulator,id=$phone" \
    -derivedDataPath "$PHONE_DERIVED_DATA" \
    -skipPackagePluginValidation \
    -onlyUsePackageVersionsFromResolvedFile \
    COMPILER_INDEX_STORE_ENABLE=NO > "$UPLOAD_DIR/phone-build.log" 2>&1; then
    grep -E "error:|BUILD FAILED" "$UPLOAD_DIR/phone-build.log" | sort -u | head -40 >&2 || true
    fail "the iPhone app did not build for the simulator"
  fi
  app="$PHONE_DERIVED_DATA/Build/Products/Debug-iphonesimulator/Programa.app"
  {
    xcodebuild -version
    echo "Simulator: $(xcrun simctl list devices | grep -F "$phone")"
    codesign -dv "$app" 2>&1 | grep -E "^(Identifier|Signature|TeamIdentifier)="
  } | tee "$UPLOAD_DIR/phone-build-summary.txt"

  xcrun simctl bootstatus "$phone"
  # Also warms the test runner up, so the pairing test starts well within the code's lifetime.
  if ! run_phone_test PairingUITests/testLaunchesToThePairingScreen; then
    cp "$WORK_DIR/testLaunchesToThePairingScreen.log" "$UPLOAD_DIR/phone-launch.log"
    tail -40 "$UPLOAD_DIR/phone-launch.log" >&2
    fail "the iPhone app built but did not reach its pairing screen"
  fi
  echo "The iPhone app launched to its pairing screen."
}

# --- At the Mac -------------------------------------------------------------------------------------

STEP=0
MAC_RUN=0
MAC_FAILED=0

# Runs one test of the Mac's side. The app is open as long as the test is.
start_mac_test() {
  MAC_RUN=$((MAC_RUN + 1))
  # xcodebuild strips TEST_RUNNER_ and passes the rest to the test runner.
  TEST_RUNNER_PROGRAMA_PHONE_HARNESS_FINISHED_FILE="$HARNESS_DIR/phone-finished-$MAC_RUN" \
    TEST_RUNNER_PROGRAMA_PHONE_HARNESS_STEPS_DIR="$STEPS_DIR" \
    TEST_RUNNER_PROGRAMA_PHONE_HARNESS_FIRST_STEP="$((STEP + 1))" \
    xcodebuild test-without-building \
    -xctestrun "$(test_run_file "${PROGRAMA_DERIVED_DATA_DIR:?set PROGRAMA_DERIVED_DATA_DIR to the built Mac app}")" \
    -destination "platform=macOS" \
    -only-testing:"programaUITests/MobileAccessPairingUITests/$1" \
    -resultBundlePath "$WORK_DIR/mac-$MAC_RUN.xcresult" \
    > "$WORK_DIR/mac-$MAC_RUN.log" 2>&1 &
  MAC_PID=$!
}

# Lets the Mac test finish, ends it if it doesn't, and keeps its screenshots.
end_mac_test() {
  local status=0
  touch "$HARNESS_DIR/phone-finished-$MAC_RUN"
  for _ in {1..180}; do
    kill -0 "$MAC_PID" 2>/dev/null || break
    sleep 1
  done
  kill "$MAC_PID" 2>/dev/null || true
  wait "$MAC_PID" || status=$?
  collect_screenshots "$WORK_DIR/mac-$MAC_RUN.xcresult"
  return "$status"
}

# A step that failed can leave the app with a window or panel in the way, or closed. The phone stays paired.
restart_mac() {
  local log
  if [[ $MAC_RUN -ge 5 ]]; then
    echo "The Mac app was restarted $((MAC_RUN - 1)) times already." >&2
    return 1
  fi
  echo "Restarting the Mac app after a failed step."
  end_mac_test || true
  # The next launch may start the app's log over.
  for log in /tmp/programa-debug*.log; do
    [[ ! -f "$log" ]] || cp "$log" "$WORK_DIR/mac-app-$MAC_RUN-$(basename "$log")"
  done
  start_mac_test testGoesOnWithThePairedPhone
  MAC_STEP_WAIT=300 mac_step run "cd '$REPO'" || return 1
  MAC_FAILED=0
}

# What the app does while a step takes long: searched and uploaded like the logs.
sample_mac_app() {
  local app_pid
  app_pid="$(pgrep -n -x "Programa DEV")" || return 0
  sample "$app_pid" 3 -file "$WORK_DIR/mac-app-sample-$STEP.log" > /dev/null 2>&1 || true
}

# Asks the running Mac test for one step and waits for its verdict.
mac_step() {
  local action="$1" argument="${2:-}" verdict file second
  STEP=$((STEP + 1))
  printf '%s\n%s\n' "$action" "$argument" > "$STEPS_DIR/.next"
  mv "$STEPS_DIR/.next" "$STEPS_DIR/$STEP"
  for ((second = 1; second <= ${MAC_STEP_WAIT:-120}; second++)); do
    [[ $second -ne 45 ]] || sample_mac_app
    # The test runner is sandboxed, so its verdict is in its own container.
    for file in "$HOME"/Library/Containers/*/Data/tmp/"programa-phone-harness-step-$STEP" \
      "${TMPDIR:-/tmp}/programa-phone-harness-step-$STEP"; do
      [[ -f "$file" ]] || continue
      verdict="$(cat "$file")"
      [[ "$verdict" == "passed" ]] && return 0
      echo "The Mac step $STEP ($action) failed." >&2
      MAC_FAILED=1
      return 1
    done
    kill -0 "$MAC_PID" 2>/dev/null || break
    sleep 1
  done
  echo "The Mac step $STEP ($action) got no answer." >&2
  MAC_FAILED=1
  return 1
}

# Starts the stand-in agent in the Mac's terminal and waits until its hooks reported.
start_agent() {
  local mode="$1" argument line
  shift
  # A stand-in that is still there would read the command.
  stop_agent || return 1
  rm -f "$RECORD" "$RECORD.ready" "$RECORD.result"
  line="'$AGENT' $mode '$RECORD'"
  for argument in "$@"; do line+=" '$argument'"; done
  mac_step run "$line" || return 1
  for _ in {1..30}; do
    [[ -s "$RECORD.ready" ]] && return 0
    sleep 1
  done
  echo "The agent did not report ($(cat "$RECORD.result" 2>/dev/null || echo "no result"))." >&2
  return 1
}

# Ends the agent, if there is one. Fails while it still runs, and leaves its .pid so nothing else starts.
stop_agent() {
  local agent_pid
  [[ -s "$RECORD.pid" ]] || return 0
  agent_pid="$(cat "$RECORD.pid")"
  if [[ ! -s "$RECORD.result" ]]; then kill -TERM "$agent_pid" 2>/dev/null || true; fi
  for _ in {1..20}; do
    if [[ -s "$RECORD.result" ]] || ! kill -0 "$agent_pid" 2>/dev/null; then
      rm -f "$RECORD.pid"
      return 0
    fi
    sleep 1
  done
  echo "The agent (process $agent_pid) did not stop." >&2
  return 1
}

# Waits for the agent's result, which has to be the given one.
agent_ended() {
  for _ in {1..20}; do
    [[ -s "$RECORD.result" ]] && break
    sleep 1
  done
  [[ "$(cat "$RECORD.result" 2>/dev/null)" == "$1" ]] && return 0
  echo "The agent ended with \"$(cat "$RECORD.result" 2>/dev/null)\", not \"$1\"." >&2
  return 1
}

# Everything the terminal sent the agent, with control characters readable.
received() { cat -v "$RECORD" 2>/dev/null; }

agent_received() {
  for _ in {1..20}; do
    [[ "$(received)" == *"$1"* ]] && return 0
    sleep 1
  done
  echo "The agent received \"$(received)\", without \"$1\"." >&2
  return 1
}

keeps_awake() { [[ "$(pmset -g assertions)" == *"keeping this Mac awake"* ]]; }

# --- Checks -----------------------------------------------------------------------------------------
# Each runs inside `check`, where a failing command does not end the script, so every step returns.

phone() {
  local test="$1"
  shift
  rm -f "$READY_FILE" "$CHANGED_FILE"
  run_phone_test "WorkspaceUITests/$test" "WORKSPACE=$(basename "$REPO")" \
    "READY_FILE=$READY_FILE" "CHANGED_FILE=$CHANGED_FILE" "$@"
}

# Runs a phone test that stops halfway: once the phone shows its screen, `$1` changes the Mac. Fails when that
# change did not happen, whatever the test says.
phone_while() {
  local change="$1" test_pid changed=0
  shift
  rm -f "$READY_FILE" "$CHANGED_FILE"
  phone "$@" &
  test_pid=$!
  while [[ ! -f "$READY_FILE" ]] && kill -0 "$test_pid" 2>/dev/null; do sleep 1; done
  if [[ -f "$READY_FILE" ]]; then
    if "$change"; then changed=1; fi
    touch "$CHANGED_FILE"
  fi
  wait "$test_pid" && [[ $changed -eq 1 ]]
}

allows_a_command() {
  # Only shown, never run. Short words, because the hook hides a run of 24 or more letters, digits and dashes
  # as a possible secret.
  local command="echo phone harness $RANDOM"
  start_agent bash "$command" || return 1
  phone testAllowsTheExactCommandTheAgentAsksFor "COMMAND=$command" || return 1
  agent_ended allowed && [[ "$(received)" == "1" ]]
}

answers_an_edit() {
  start_agent edit "$REPO/notes.txt" || return 1
  phone testAnswersAFileEditFromItsTerminal "FILE_NAME=notes.txt" || return 1
  agent_ended allowed
}

picks_an_option() {
  start_agent ask "Which color fits best?" Red Blue || return 1
  phone testPicksAnOptionOfAQuestion "QUESTION=Which color fits best?" "FIRST_OPTION=Red" "SECOND_OPTION=Blue" || return 1
  agent_ended "picked 2" && [[ "$(received)" == "2" ]]
}

replies_and_escapes() {
  start_agent menu || return 1
  phone testRepliesToAMenuAndClosesItWithEscape "REPLY=hello from the keyboard" "SECOND_REPLY=hello from the app" || return 1
  agent_ended escape && agent_received "hello from the keyboard" && agent_received "hello from the app"
}

type_at_the_mac() { mac_step type xyz && agent_received xyz; }

refuses_while_typing() {
  local command="echo typing check $RANDOM"
  start_agent bash "$command" || return 1
  phone_while type_at_the_mac testAllowIsRefusedWhileThePersonTypesAtTheMac "COMMAND=$command" || return 1
  if [[ "$(received)" != "xyz" || -s "$RECORD.result" ]]; then
    echo "The refused answer reached the agent: \"$(received)\"." >&2
    return 1
  fi
}

refuses_enter_while_typing() {
  # The hook hides the address, so the card has no Allow and the command is answered from the terminal.
  start_agent bash "git log --author me@example.com" || return 1
  phone_while type_at_the_mac testAllowEnterIsRefusedWhileThePersonTypesAtTheMac "COMMAND=git log --author" || return 1
  if [[ "$(received)" != "xyz" || -s "$RECORD.result" ]]; then
    echo "The refused Return reached the agent: \"$(received)\"." >&2
    return 1
  fi
}

# With the default setting nothing opens on the Mac by itself; the panel shows the comment once it is opened.
comments_without_a_review_panel() {
  local comment="kept until review opens"
  mac_step expect-no-review || return 1
  phone testCommentsOnAChangedLine "LINE=phone change A" "OTHER_LINE=phone change B" "COMMENT=$comment" || return 1
  mac_step expect-no-review || return 1
  mac_step open-review a.txt || return 1
  mac_step expect-text "$comment" || return 1
  phone testDeletesItsComment "COMMENT=$comment"
}

comments_on_a_line() {
  mac_step open-review a.txt || return 1
  phone testCommentsOnAChangedLine "LINE=phone change A" "OTHER_LINE=phone change B" "COMMENT=check this line" || return 1
  mac_step expect-text "check this line"
}

sends_the_review() {
  start_agent listen || return 1
  mac_step comment "phone change B|from the mac" || return 1
  phone testSendsBothCommentsToTheAgent "COMMENT=check this line" "MAC_COMMENT=from the mac" || return 1
  agent_received "check this line" && agent_received "from the mac" || return 1
  # One bracketed paste and one Return, so one message.
  if [[ "$(received | grep -oF '^[[200~' | wc -l | tr -d ' ')" != 1 || "$(received)" != *'^[[201~^M' ]]; then
    echo "The comments did not arrive as one message: \"$(received)\"." >&2
    return 1
  fi
}

asks_for_a_fix() {
  start_agent listen || return 1
  phone testAsksTheAgentToFixAFile "FILE_NAME=a.txt" || return 1
  agent_received "a.txt" && agent_received '^[[201~^M'
}

change_b() { printf 'extra\n' >> "$REPO/b.txt"; }

refuses_a_stale_revert() {
  phone_while change_b testRefusesToRevertAFileThatChangedSinceItWasShown "FILE_NAME=b.txt" || return 1
  [[ "$(cat "$REPO/b.txt")" == $'base b\nphone change B\nextra' ]] && return 0
  echo "The refused revert changed b.txt." >&2
  return 1
}

reverts_a_file() {
  phone testRevertsAFileAfterNamingIt "FILE_NAME=a.txt" "LINE=phone change A" || return 1
  [[ "$(cat "$REPO/a.txt")" == "base a" ]] && return 0
  echo "a.txt was not restored." >&2
  return 1
}

stays_awake() {
  start_agent work || return 1
  sleep 3
  keeps_awake || { echo "No keep-awake hold while the agent works." >&2; return 1; }
  phone testShowsTheMacIsKeptAwake
}

can_sleep_again() {
  # The app lets go two minutes after the last agent stops.
  sleep 130
  if keeps_awake; then echo "The keep-awake hold outlived the agents." >&2; return 1; fi
  phone testShowsTheMacCanSleep
}

follows_the_setting() {
  local status=0
  start_agent work || return 1
  mac_step keep-awake off || return 1
  if keeps_awake; then echo "The keep-awake hold ignores the setting." >&2; status=1; fi
  phone testShowsKeepAwakeIsOff || status=1
  mac_step keep-awake on || return 1
  return "$status"
}

remove_access() { mac_step remove-access; }

clears_when_removed() {
  start_agent work || return 1
  sleep 3
  keeps_awake || { echo "No keep-awake hold before the phone is removed." >&2; return 1; }
  phone_while remove_access testClearsTheWorkspacesWhenAccessIsRemoved || return 1
  if [[ -s "$RECORD.result" ]]; then echo "The agent ended, so the hold proves nothing." >&2; return 1; fi
  keeps_awake || return 0
  echo "The keep-awake hold outlived the pairing." >&2
  return 1
}

pairs_again_with_everything_off() {
  phone testForgetsTheComputer || return 1
  pbcopy < /dev/null
  # What the logs hold so far can't include the next code, so a failure to read that one doesn't cost them.
  publish_logs
  : > "$SECRET_DIR/code-2"
  mac_step pair || return 1
  read_code "$SECRET_DIR/code-2" || return 1
  LOG_NAME=pairs-again run_phone_test PairingUITests/testPairsWithThePastedCode "CODE_FILE=$SECRET_DIR/code-2" || return 1
  mac_step expect-all-off && mac_step turn-off-access
}

FAILED=0

check() {
  local name="$1" verdict=pass
  shift
  if [[ $MAC_FAILED -eq 1 ]] || ! kill -0 "$MAC_PID" 2>/dev/null; then
    if ! restart_mac; then
      FAILED=1
      echo "FAIL: $name (not run: the Mac app did not come back)" | tee -a "$UPLOAD_DIR/result.txt"
      return 0
    fi
  fi
  "$@" || { verdict=FAIL; FAILED=1; }
  stop_agent || { verdict=FAIL; FAILED=1; }
  echo "$verdict: $name" | tee -a "$UPLOAD_DIR/result.txt"
}

# Waits until the pasteboard holds a pairing code and puts it in a file. Its size is all that is printed.
read_code() {
  while kill -0 "$MAC_PID" 2>/dev/null; do
    pbpaste > "$1"
    if grep -q '^programa-pair://' "$1"; then
      echo "Got a pairing code ($(wc -c < "$1" | tr -d ' ') bytes)."
      return 0
    fi
    sleep 1
  done
  echo "The Mac test ended before it copied a pairing code." >&2
  return 1
}

forget_codes() {
  pbcopy < /dev/null || true
  rm -rf "$SECRET_DIR"
}

pair() {
  umask 077
  local mac_status=0 log
  AGENT="$HARNESS_DIR/agent/claude"
  RECORD="$HARNESS_DIR/agent-record"
  REPO="$HARNESS_DIR/phone-check"
  STEPS_DIR="$HARNESS_DIR/steps"
  READY_FILE="$HARNESS_DIR/phone-ready"
  CHANGED_FILE="$HARNESS_DIR/mac-changed"
  rm -f "$HARNESS_DIR"/phone-finished-*
  mkdir -p "$(dirname "$AGENT")" "$STEPS_DIR"
  clang -Wall -Wextra -o "$AGENT" scripts/phone-harness-agent.c

  git init -q -b main "$REPO"
  for log in a b; do printf 'base %s\n' "$log" > "$REPO/$log.txt"; done
  git -C "$REPO" add -A
  git -C "$REPO" -c user.name=Check -c user.email=check@example.com -c commit.gpgsign=false commit -q -m base
  printf 'phone change A\n' >> "$REPO/a.txt"
  printf 'phone change B\n' >> "$REPO/b.txt"

  SECRET_DIR="$(mktemp -d "${RUNNER_TEMP:?}/programa-phone-harness.XXXXXX")"
  trap forget_codes EXIT
  pbcopy < /dev/null
  # Empty until the code is read: a pairing that starts below may leave a code nobody read.
  : > "$SECRET_DIR/code"

  start_mac_test testPairsWithThePhone

  : > "$UPLOAD_DIR/result.txt"
  echo "Waiting for the Mac test to copy a pairing code."
  if read_code "$SECRET_DIR/code" &&
    run_phone_test PairingUITests/testPairsWithThePastedCode "CODE_FILE=$SECRET_DIR/code" &&
    mac_step run "cd '$REPO'"; then
    echo "pass: the phone and the Mac pair" | tee -a "$UPLOAD_DIR/result.txt"
    # The simulator is slow while the phone fetches everything for the first time, so the first check comes after.
    phone testShowsTheSharedWorkspace || echo "The phone was slow to show the workspace; its log has the details."
    check "Allow on the phone answers the exact command" allows_a_command
    check "a file edit is answered from its terminal" answers_an_edit
    check "a question shows its options and takes a pick" picks_an_option
    check "a menu takes a typed reply and Esc" replies_and_escapes
    check "Allow is refused while the person types at the Mac" refuses_while_typing
    check "Allow (Enter) is refused while the person types at the Mac" refuses_enter_while_typing
    check "a comment waits on the Mac until Review is opened" comments_without_a_review_panel
    check "a comment from the phone shows on the Mac" comments_on_a_line
    check "both comments reach the agent as one message" sends_the_review
    check "Ask the Agent to Fix names the file" asks_for_a_fix
    check "a revert of a file that changed is refused" refuses_a_stale_revert
    check "a confirmed revert restores the file" reverts_a_file
    check "the Mac is kept awake while an agent works" stays_awake
    check "the Mac can sleep two minutes after the agents stop" can_sleep_again
    check "the phone says when the setting is off" follows_the_setting
    check "removing access clears the phone and the hold" clears_when_removed
    check "a new pairing starts with everything off" pairs_again_with_everything_off
  else
    FAILED=1
    echo "FAIL: the phone and the Mac pair" | tee -a "$UPLOAD_DIR/result.txt"
  fi
  end_mac_test || mac_status=$?

  publish_logs
  [[ $FAILED -eq 0 && $mac_status -eq 0 ]] || {
    grep -hE "error:" "$UPLOAD_DIR"/test-*.log >&2 || true
    fail "the phone harness failed"
  }
}

publish_logs() {
  local log
  for log in "$WORK_DIR"/*.log; do publish_log "$log" "test-$(basename "$log")"; done
  for log in /tmp/programa-debug*.log; do publish_log "$log" "mac-app-$(basename "$log")"; done
}

# Copies a log to upload/ unless it holds a pairing code's ticket or token, encoded or not. While any pairing
# that was started has no readable code to search for, no log is copied.
publish_log() {
  local log="$1" name="$2" copy="$WORK_DIR/log-to-check"
  [[ -f "$log" ]] || return 0
  # A log can grow while it is searched, so what is searched is what is uploaded.
  cp "$log" "$copy"
  if python3 - "$SECRET_DIR" "$copy" <<'PY'
import pathlib, sys, urllib.parse

log = pathlib.Path(sys.argv[2]).read_bytes().decode("utf-8", "replace")
codes = [path.read_text("utf-8", "replace").strip() for path in pathlib.Path(sys.argv[1]).iterdir()]
if not codes:
    sys.exit("no pairing code to search for")
for code in codes:
    if not code.startswith("programa-pair://"):
        sys.exit("a pairing was started but its code was not read")
    query = urllib.parse.parse_qs(urllib.parse.urlsplit(code).query)
    secrets = [value for key in ("t", "k") for value in query.get(key, [])]
    if len(secrets) != 2:
        sys.exit("could not read the pairing code's parts")
    if any(s in log or urllib.parse.quote(s, safe="") in log for s in secrets):
        sys.exit("found the pairing code")
PY
  then
    mv "$copy" "$UPLOAD_DIR/$name"
  else
    rm -f "$copy"
    echo "::warning::$name withheld: it holds the pairing code or could not be checked"
  fi
}

case "${1:-}" in
  build) build ;;
  pair) pair ;;
  *) echo "Usage: $0 build|pair" >&2; exit 2 ;;
esac
