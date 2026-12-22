#!/usr/bin/env bash
set -euo pipefail

# Pairs the iPhone app, running in a simulator, with the Mac app over the normal relays, checks from both
# sides that they are paired, then allows a command from the phone that an agent on the Mac asks for. Runs in .github/workflows/nightly-extended-tests.yml (phone-harness job)
# on a throwaway runner: it launches the Debug app, uses the general pasteboard and creates a simulator.
#
#   run-phone-harness.sh build   build the iPhone app and its UI tests for the simulator, boot it, launch the app
#   run-phone-harness.sh pair    pair the two apps and answer an agent's approval from the phone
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
            shutil.copy(source, upload / (name.group(1) + source.suffix))
PY
}

run_phone_test() {
  local test="$1" status=0
  xcodebuild test-without-building \
    -xctestrun "$(test_run_file "$PHONE_DERIVED_DATA")" \
    -destination "platform=iOS Simulator,id=$(cat "$PHONE_ID_FILE")" \
    -only-testing:"ProgramaUITests/PairingUITests/$test" \
    -resultBundlePath "$WORK_DIR/$test.xcresult" \
    > "$WORK_DIR/$test.log" 2>&1 || status=$?
  collect_screenshots "$WORK_DIR/$test.xcresult"
  return "$status"
}

build() {
  local phone app
  phone="$(xcrun simctl create "Programa Harness" "iPhone 17")"
  printf '%s\n' "$phone" > "$PHONE_ID_FILE"
  xcrun simctl boot "$phone"

  (cd ios && xcodegen generate)
  if ! xcodebuild build-for-testing \
    -project ios/Programa.xcodeproj -scheme Programa -configuration Debug \
    -destination "platform=iOS Simulator,id=$phone" \
    -derivedDataPath "$PHONE_DERIVED_DATA" \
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
  if ! run_phone_test testLaunchesToThePairingScreen; then
    cp "$WORK_DIR/testLaunchesToThePairingScreen.log" "$UPLOAD_DIR/phone-launch.log"
    tail -40 "$UPLOAD_DIR/phone-launch.log" >&2
    fail "the iPhone app built but did not reach its pairing screen"
  fi
  echo "The iPhone app launched to its pairing screen."
}

pair() {
  umask 077
  local derived_data="${PROGRAMA_DERIVED_DATA_DIR:?set PROGRAMA_DERIVED_DATA_DIR to the built Mac app}"
  local phone_finished mac_pid phone_status=0 allow_status=0 mac_status=0
  local agent="$HARNESS_DIR/agent/claude" answer_file="$HARNESS_DIR/agent-answer"
  # Only shown, never run: the stand-in agent asks for it and reports which key came back. Short words,
  # because the hook hides a run of 24 or more letters, digits and dashes as a possible secret.
  local command="echo phone harness $RANDOM" answer=""
  mkdir -p "$(dirname "$agent")"
  clang -Wall -Wextra -o "$agent" scripts/phone-harness-agent.c
  # Global: the exit trap needs it.
  SECRET_DIR="$(mktemp -d "$HARNESS_DIR/secret.XXXXXX")"
  phone_finished="$HARNESS_DIR/phone-finished"
  rm -f "$phone_finished" "$answer_file"

  forget_code() {
    pbcopy < /dev/null || true
    rm -rf "$SECRET_DIR"
  }
  trap forget_code EXIT

  # xcodebuild strips TEST_RUNNER_ and passes the rest to the test runner.
  TEST_RUNNER_PROGRAMA_PHONE_HARNESS_FINISHED_FILE="$phone_finished" \
    TEST_RUNNER_PROGRAMA_PHONE_HARNESS_AGENT_COMMAND="'$agent' '$command' '$answer_file'" \
    xcodebuild test-without-building \
    -xctestrun "$(test_run_file "$derived_data")" \
    -destination "platform=macOS" \
    -only-testing:programaUITests/MobileAccessPairingUITests \
    -resultBundlePath "$WORK_DIR/mac.xcresult" \
    > "$WORK_DIR/mac.log" 2>&1 &
  mac_pid=$!

  echo "Waiting for the Mac test to copy a pairing code."
  pbcopy < /dev/null
  while kill -0 "$mac_pid" 2>/dev/null; do
    pbpaste > "$SECRET_DIR/code"
    if grep -q '^programa-pair://' "$SECRET_DIR/code"; then break; fi
    sleep 1
  done

  if grep -q '^programa-pair://' "$SECRET_DIR/code"; then
    echo "Got a pairing code ($(wc -c < "$SECRET_DIR/code" | tr -d ' ') bytes). Handing it to the phone."
    TEST_RUNNER_PROGRAMA_PHONE_HARNESS_CODE_FILE="$SECRET_DIR/code" \
      run_phone_test testPairsWithThePastedCode || phone_status=$?
    if [[ $phone_status -eq 0 ]]; then
      TEST_RUNNER_PROGRAMA_PHONE_HARNESS_COMMAND="$command" \
        run_phone_test testAllowsTheExactCommandTheAgentAsksFor || allow_status=$?
    fi
  else
    echo "The Mac test ended before it copied a pairing code." >&2
    phone_status=1
  fi
  # The agent writes its answer right after the key arrives.
  for _ in {1..10}; do
    [[ -s "$answer_file" ]] && break
    sleep 1
  done
  answer="$(cat "$answer_file" 2>/dev/null || true)"
  touch "$phone_finished"
  wait "$mac_pid" || mac_status=$?
  collect_screenshots "$WORK_DIR/mac.xcresult"

  publish_log "$WORK_DIR/mac.log" mac-test.log
  publish_log "$WORK_DIR/testPairsWithThePastedCode.log" phone-test.log
  publish_log "$WORK_DIR/testAllowsTheExactCommandTheAgentAsksFor.log" phone-allow-test.log
  local log
  for log in /tmp/programa-debug*.log; do
    publish_log "$log" "mac-app-$(basename "$log")"
  done

  echo "Phone lists the Mac as connected: $([[ $phone_status -eq 0 ]] && echo yes || echo no)" | tee "$UPLOAD_DIR/result.txt"
  # The Mac test takes this screenshot right after it checks the pairing.
  echo "Mac lists the phone as paired: $([[ -f "$UPLOAD_DIR/mac-paired.png" ]] && echo yes || echo no)" | tee -a "$UPLOAD_DIR/result.txt"
  echo "Mac test passed: $([[ $mac_status -eq 0 ]] && echo yes || echo no)" | tee -a "$UPLOAD_DIR/result.txt"
  echo "Agent asked for: $command" | tee -a "$UPLOAD_DIR/result.txt"
  echo "Agent received: ${answer:-nothing}" | tee -a "$UPLOAD_DIR/result.txt"
  [[ $phone_status -eq 0 && $allow_status -eq 0 && $mac_status -eq 0 && "$answer" == "allowed" ]] || {
    grep -hE "error:|Test Case .*(passed|failed|skipped)" "$UPLOAD_DIR"/*-test.log >&2 || true
    fail "the phone harness failed"
  }
}

# Copies a log to upload/ unless it holds the pairing code's ticket or token, encoded or not.
publish_log() {
  local log="$1" name="$2"
  [[ -f "$log" ]] || return 0
  if python3 - "$SECRET_DIR/code" "$log" <<'PY'
import pathlib, sys, urllib.parse

code, log = (pathlib.Path(p).read_bytes().decode("utf-8", "replace") for p in sys.argv[1:])
query = urllib.parse.parse_qs(urllib.parse.urlsplit(code.strip()).query)
secrets = [value for key in ("t", "k") for value in query.get(key, [])]
if code.strip() and len(secrets) != 2:
    sys.exit("could not read the pairing code's parts")
sys.exit(any(s in log or urllib.parse.quote(s, safe="") in log for s in secrets))
PY
  then
    cp "$log" "$UPLOAD_DIR/$name"
  else
    echo "::warning::$name withheld: it holds the pairing code or could not be checked"
  fi
}

case "${1:-}" in
  build) build ;;
  pair) pair ;;
  *) echo "Usage: $0 build|pair" >&2; exit 2 ;;
esac
