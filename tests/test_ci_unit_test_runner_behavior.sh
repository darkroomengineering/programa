#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/programa-ci-unit-runner.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

STUB_XCODEBUILD="$TMP_DIR/xcodebuild"
FAILURES=0

fail() {
  echo "FAIL: $*" >&2
  FAILURES=$((FAILURES + 1))
}

cat > "$STUB_XCODEBUILD" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "${TEST_CALL_COUNT:?}" ]]; then
  count="$(cat "$TEST_CALL_COUNT")"
fi

STATEFUL_TEST_CLASS="programaTests/AppDelegateShortcutRoutingTests"
STATEFUL_TEST_SKIP="${STATEFUL_TEST_CLASS}/testCmdWClosesWindowWhenClosingLastSurfaceInLastWorkspace"

log_call() {
  local args="$1"
  count=$((count + 1))
  printf '%s\n' "$count" > "$TEST_CALL_COUNT"
  printf '%s\n' "$args" >> "${TEST_ARGUMENT_LOG:?}"
}

case "${TEST_SCENARIO:?}" in
  slow-failure)
    log_call "$0 $*"
    echo "SwiftCompile fixture"
    echo "Ld fixture"
    echo "Test Case 'PrivateSuite.testExample' started."
    echo "Private assertion payload"
    # Wait for evidence while xcodebuild is still running, not just an exit summary.
    for ((i = 0; i < 50; i++)); do
      if [[ -s "$GITHUB_STEP_SUMMARY" ]]; then
        echo "Progress observed before exit"
        exit 65
      fi
      sleep 0.1
    done
    exit 1
    ;;
  stalled-shard)
    log_call "$0 $*"
    if [[ " $* " == *" -test-timeouts-enabled YES "* && " $* " == *" -default-test-execution-time-allowance 300 "* ]]; then
      echo "Test case exceeded its execution time allowance"
      exit 65
    fi
    exit 0
    ;;
  hang-after-*)
    log_call "$TEST_SCENARIO"
    while [[ "$1" != -resultBundlePath ]]; do shift; done
    bundle="$2"
    if [[ "$TEST_SCENARIO" != hang-after-missing-bundle ]]; then
      mkdir -p "$bundle"
    fi
    # Even if the parent exits on TERM, this child keeps tee's input open.
    (trap '' TERM; exec sleep 30) &
    echo "$!" >> "$TEST_HANG_PIDS"
    echo "Testing started"
    case "$TEST_SCENARIO" in
      hang-after-exit-70) trap 'exit 70' TERM ;;
      hang-after-exit-143) trap 'exit 143' TERM ;;
      hang-after-exit-zero) trap 'exit 0' TERM ;;
      hang-after-mixed) echo "** TEST FAILED **" ;;
      hang-after-wrong-path) bundle="$bundle.other" ;;
    esac
    if [[ "$TEST_SCENARIO" != hang-after-fake-line ]]; then
      printf '\nTest session results, code coverage, and logs:\n\t%s\n\n' "$bundle"
    fi
    case "$TEST_SCENARIO" in
      hang-after-failure) echo "** TEST FAILED **" ;;
      hang-after-partial-line) echo "** TEST SUCCEEDED *" ;;
      hang-after-truncated) printf '** TEST SUCCEEDED **\n** TEST FAIL' ;;
      hang-after-early-success)
        echo "** TEST SUCCEEDED **"
        echo "interleaved Test case 'Suite.testSlow()' started on 'runner'"
        sleep 3
        echo "** TEST FAILED **"
        ;;
      *) echo "** TEST SUCCEEDED **" ;;
    esac
    case "$TEST_SCENARIO" in
      hang-after-parent-success|hang-after-parent-failed-result) exit 0 ;;
      hang-after-parent-failure) exit 70 ;;
    esac
    wait
    exit 65
    ;;
  serial-retry|serial-failure)
    log_call "$0 $*"
    while [[ "$1" != -resultBundlePath ]]; do shift; done
    # Like xcodebuild, refuse to overwrite any earlier attempt's results.
    mkdir "$2"
    if [[ "$count" -eq 2 ]]; then
      if [[ "$TEST_SCENARIO" == serial-retry ]]; then
        echo "error: Could not resolve package dependencies"
        exit 74
      fi
      echo "Test Case '-[Serial001 testExample]' failed (0.1 seconds)."
      exit 65
    fi
    exit 0
    ;;
  split-stateful)
    log_call "$0 $*"
    echo "Test Suite 'All tests' passed"
    exit 0
    ;;
  swiftpm-once)
    log_call "$0"
    if [[ "$count" -eq 1 ]]; then
      echo "error: Could not resolve package dependencies"
      exit 74
    fi
    echo "Test Suite 'All tests' passed"
    exit 0
    ;;
  ordinary-xctest-failure)
    log_call "$0"
    echo "Test case 'SampleTests.testFailure()' failed on 'runner' (1.0 seconds)"
    echo "Test Case '-[SampleTests testOther]' failed (0.2 seconds)."
    echo "Unexpected assertion payload"
    echo "Executed 1 test, with 1 failure (1 unexpected) in 0.001 seconds"
    exit 65
    ;;
  deterministic-xctest-failure)
    log_call "$0"
    echo "Executed 10 tests, with 2 failures (0 unexpected) in 0.010 seconds"
    exit 65
    ;;
  *)
    log_call "$0"
    echo "unknown test scenario" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$STUB_XCODEBUILD"

cat > "$TMP_DIR/xcrun" <<'PY'
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

if len(sys.argv) != 7 or sys.argv[1:6] != ["xcresulttool", "get", "test-results", "summary", "--path"]:
    sys.exit(2)
bundle = Path(sys.argv[6])
if not bundle.is_dir():
    sys.exit(1)
with (bundle.parent / "checked").open("a") as log:
    print(bundle.name, file=log)
print("private-tool-diagnostic", file=sys.stderr)
scenario = os.environ["TEST_SCENARIO"]
data = dict(result="Passed", totalTestCount=3, passedTests=2, skippedTests=1, failedTests=0,
            expectedFailures=0, testFailures=[], startTime=10, finishTime=11, title="private-test-title")
if scenario in ("hang-after-failed-result", "hang-after-parent-failed-result"):
    data.update(result="Failed", failedTests=1, passedTests=1)
elif scenario == "hang-after-unfinished":
    del data["finishTime"]
elif scenario == "hang-after-partial-count":
    data["passedTests"] = 1
elif scenario == "hang-after-skipped":
    data.update(passedTests=0, skippedTests=3)
elif scenario == "hang-after-malformed":
    print('{"result":"Passed",')
    sys.exit(0)
elif scenario == "hang-after-empty":
    sys.exit(0)
print(json.dumps(data))
if scenario == "hang-after-tool-error":
    sys.exit(1)
PY
chmod +x "$TMP_DIR/xcrun"

run_scenario() {
  local scenario="$1"
  local case_dir="$TMP_DIR/$scenario"
  local output="$case_dir/output.log"
  local runner="$ROOT_DIR/scripts/ci-run-unit-tests.sh"
  local unit_scope=""
  local shard=""
  local shard_count=1
  mkdir -p "$case_dir/home" "$case_dir/swiftpm-cache" "$case_dir/derived/GhosttyTabs-fixture"
  printf 'stale\n' > "$case_dir/swiftpm-cache/stale"
  printf 'stale\n' > "$case_dir/derived/GhosttyTabs-fixture/stale"
  : > "$case_dir/calls"
  : > "$case_dir/arguments"

  if [[ -n "${2:-}" ]]; then
    runner="$TMP_DIR/shard-fixture/scripts/ci-run-unit-tests.sh"
    unit_scope="split-stateful"
    shard="$2"
    shard_count=2
  elif [[ "$scenario" == "split-stateful" ]]; then
    unit_scope="split-stateful"
  elif [[ "$scenario" == "stalled-shard" || "$scenario" == "slow-failure" || "$scenario" == hang-after-* ]]; then
    unit_scope="split-stateful"
    shard=2
    shard_count=2
  fi

  SCENARIO_STATUS=0
  local start=$SECONDS
  PATH="$TMP_DIR:$PATH" \
  GITHUB_ACTIONS=true \
  HOME="$case_dir/home" \
  TEST_SCENARIO="$scenario" \
  TEST_CALL_COUNT="$case_dir/calls" \
  TEST_ARGUMENT_LOG="$case_dir/arguments" \
  TEST_HANG_PIDS="$case_dir/hang-pids" \
  GITHUB_STEP_SUMMARY="$case_dir/summary" \
  PROGRAMA_SOURCE_PACKAGES_DIR="$case_dir/private-package-path" \
  PROGRAMA_UNIT_TEST_EXIT_GRACE_SECONDS="${3:-0}" \
  PROGRAMA_UNIT_TEST_SCOPE="$unit_scope" \
  PROGRAMA_UNIT_TEST_SHARD="$shard" \
  PROGRAMA_UNIT_TEST_SHARD_COUNT="$shard_count" \
  PROGRAMA_RESULT_BUNDLE_ROOT="$case_dir/results" \
  PROGRAMA_XCODEBUILD_COMMAND="$STUB_XCODEBUILD" \
  PROGRAMA_TEST_OUTPUT_FILE="$output" \
  PROGRAMA_SWIFTPM_CACHE_DIR="$case_dir/swiftpm-cache" \
  PROGRAMA_DERIVED_DATA_DIR="$case_dir/derived" \
  "$runner" > "$case_dir/runner.out" 2>&1 || SCENARIO_STATUS=$?
  SCENARIO_SECONDS=$((SECONDS - start))
  SCENARIO_CALLS="$(cat "$case_dir/calls")"
  SCENARIO_DIR="$case_dir"
}

test_progress_preserves_output_and_failure() {
  local fixture="$TMP_DIR/slow-failure"
  mkdir -p "$fixture/bin"
  printf '** TEST FAILED **\n' > "$fixture/output.log"
  # Inspect the previous shard's log before tee can truncate it itself.
  cat > "$fixture/bin/tee" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "$PROGRAMA_TEST_OUTPUT_FILE" && ! -s "$1" ]]; then
  : > "$1.cleared"
fi
exec /usr/bin/tee "$@"
EOF
  chmod +x "$fixture/bin/tee"
  PATH="$fixture/bin:$PATH" run_scenario slow-failure
  if [[ ! -f "$fixture/output.log.cleared" ]]; then
    fail "the hosted shard must clear the previous output before tee starts"
  fi
  if [[ "$SCENARIO_STATUS" -ne 65 || "$SCENARIO_CALLS" -ne 1 ]]; then
    fail "expected live progress before the stalled test exited 65 without a retry"
  fi
  local summary="$SCENARIO_DIR/summary"
  if [[ ! -s "$summary" ]] || grep -Evq '^- Unit progress pass=timed-shard attempt=1 elapsed=[0-9]+s last_phase=test bytes=[1-9][0-9]* free_mib=[0-9]+$' "$summary"; then
    fail "progress must contain only the last recognized phase and counters"
  fi
  if ! grep -q '^Unit progress ' "$SCENARIO_DIR/runner.out" ||
     ! grep -q '^Private assertion payload$' "$SCENARIO_DIR/output.log" ||
     grep -q 'Unit progress' "$SCENARIO_DIR/output.log"; then
    fail "progress should reach the runner without changing the test output"
  fi
}

prepare_shard_fixture() {
  local fixture="$TMP_DIR/shard-fixture"
  mkdir -p "$fixture/scripts" "$fixture/programaTests"
  cp "$ROOT_DIR/scripts/ci-run-unit-tests.sh" "$ROOT_DIR/scripts/list-programa-unit-test-classes.sh" \
    "$ROOT_DIR/scripts/ci-unit-test-failures.awk" "$fixture/scripts/"
}

serial_fixture() {
  local fixture="$TMP_DIR/shard-fixture" i
  prepare_shard_fixture
  # Keep every class on shard 2. Weight the last serial class first so we can
  # distinguish filter order from XCTest's alphabetical execution order.
  printf 'DEFAULT 1\nAppDelegateShortcutRoutingTests 1000\nSerial%03d 10\n' "$1" > "$fixture/scripts/unit-test-shard-weights.txt"
  {
    printf 'class %s: XCTestCase {}\n' AppDelegateShortcutRoutingTests CodexUsageSnapshotParserTests
    for ((i = 1; i <= $1; i++)); do printf 'class Serial%03d: XCTestCase {}\n' "$i"; done
  } > "$fixture/programaTests/Fixture.swift"
}

expect_watchdog_stop() {
  local scenario="$1" pid state
  run_scenario "$scenario" 2 "${2:-0}"
  if (( SCENARIO_SECONDS >= 25 )) || ! grep -q '^::warning::xcodebuild stopped' "$SCENARIO_DIR/runner.out"; then
    fail "$scenario must stop the hung pass before the child's 30s sleep ends"
  fi
  while IFS= read -r pid; do
    grep -Eq " role=child pid=$pid ppid=[0-9]+ pgid=[0-9]+ state=[^ ]+ cpu=[0-9:.]+$" "$SCENARIO_DIR/summary" ||
      fail "$scenario must record the child holding the output pipe before stopping it"
    state="$(ps -p "$pid" -o stat= 2>/dev/null || true)"
    if [[ "$state" =~ ^[[:space:]]*[^Z[:space:]] ]]; then
      fail "$scenario left a child holding the output pipe"
    fi
  done < "$SCENARIO_DIR/hang-pids"
  grep -q ' role=tee pid=' "$SCENARIO_DIR/summary" ||
    fail "$scenario must capture tee at the end of the grace period"
  if [[ "$scenario" == hang-after-parent-* ]]; then
    if grep -q ' role=build pid=' "$SCENARIO_DIR/summary"; then
      fail "$scenario must leave only the child holding the output pipe"
    fi
  else
    grep -q ' role=build pid=' "$SCENARIO_DIR/summary" ||
      fail "$scenario must capture the build at the end of the grace period"
  fi
  if ! grep -q '^- xcodebuild pass=' "$SCENARIO_DIR/summary" ||
     grep -Evq '^- (Unit progress|xcodebuild) pass=' "$SCENARIO_DIR/summary" ||
     grep -Eq 'private-|sleep 30|-resultBundlePath' "$SCENARIO_DIR/runner.out" "$SCENARIO_DIR/summary"; then
    fail "$scenario must report the stop without process arguments or result payloads"
  fi
}

test_stopped_shard_requires_completed_results() {
  local scenario
  serial_fixture 97
  local checked=$'timed-shard-1.xcresult\nserial-shard-1-1.xcresult\nserial-shard-2-1.xcresult'
  expect_watchdog_stop hang-after-success
  if [[ "$SCENARIO_STATUS" -ne 0 || "$SCENARIO_CALLS" -ne 3 ]] ||
     [[ "$(cat "$SCENARIO_DIR/results/checked")" != "$checked" ]] ||
     [[ "$(grep -c '^::warning::xcodebuild stopped after a confirmed passing' "$SCENARIO_DIR/runner.out")" -ne 3 ]]; then
    fail "each stopped pass must verify its own successful xcresult and warn before continuing"
  fi

  expect_watchdog_stop hang-after-parent-success
  if [[ "$SCENARIO_STATUS" -ne 0 || "$SCENARIO_CALLS" -ne 3 ]] ||
     [[ "$(cat "$SCENARIO_DIR/results/checked")" != "$checked" ]] ||
     [[ "$(grep -c 'raw_exit=0 signal_match=False prior_exit=0 .*verification=passed' "$SCENARIO_DIR/summary")" -ne 3 ]]; then
    fail "an exited parent with a pipe-holding child must still verify every pass"
  fi

  mkdir -p "$TMP_DIR/hang-after-stale/results/timed-shard-1.xcresult"
  for scenario in failure mixed fake-line wrong-path partial-line truncated missing-bundle stale \
      failed-result unfinished partial-count skipped malformed empty tool-error exit-zero exit-70 exit-143 \
      parent-failure parent-failed-result; do
    expect_watchdog_stop "hang-after-$scenario"
    if [[ "$SCENARIO_STATUS" -eq 0 || "$SCENARIO_CALLS" -ne 1 ]] ||
       grep -q 'confirmed passing' "$SCENARIO_DIR/runner.out"; then
      fail "$scenario must fail without retrying or reporting a confirmed pass"
    fi
    if [[ "$scenario" == exit-70 && "$SCENARIO_STATUS" -ne 70 ]]; then
      fail "a SIGTERM handler's failure must keep its exit code"
    fi
    case "$scenario" in
      parent-failure)
        [[ "$SCENARIO_STATUS" -eq 70 && ! -e "$SCENARIO_DIR/results/checked" ]] ||
          fail "a parent's nonzero exit must stand without consulting the bundle"
        ;;
      parent-failed-result)
        grep -q 'raw_exit=0 signal_match=False prior_exit=0 .*verification=test-result' "$SCENARIO_DIR/summary" ||
          fail "a parent's zero exit must not override a failed bundle"
        ;;
      exit-zero)
        grep -q 'raw_exit=0 signal_match=False prior_exit=None .*verification=not-run' "$SCENARIO_DIR/summary" ||
          fail "a TERM handler's zero exit must not count as a prior clean exit"
        ;;
      exit-143)
        grep -q 'raw_exit=143 signal_match=False .*verification=not-run' "$SCENARIO_DIR/summary" ||
          fail "distinguish a handler's 143 from signal termination"
        ;;
      partial-count)
        grep -q 'signal_match=True .*verification=counts' "$SCENARIO_DIR/summary" ||
          fail "name the incomplete result counts without logging the payload"
        ;;
      tool-error)
        grep -q 'verification=tool-error' "$SCENARIO_DIR/summary" ||
          fail "distinguish tool failure from an unsuccessful test result"
        ;;
    esac
  done

  expect_watchdog_stop hang-after-early-success 1
  if [[ "$SCENARIO_STATUS" -eq 0 || "$SCENARIO_CALLS" -ne 1 ]] ||
     ! grep -Fxq '** TEST FAILED **' "$SCENARIO_DIR/output.log"; then
    fail "test progress after a printed success block must let the suite reach its real failure"
  fi
}

test_failure_counts_omit_test_names_and_payloads() {
  local report
  report="$(awk -f "$ROOT_DIR/scripts/ci-unit-test-counts.awk" <<'EOF'
Test Suite 'PrivateSuite' started at 12:00.
Test Case '-[programaTests.PrivateSuite testA]' started.
Test Case '-[programaTests.PrivateSuite testA]' passed (0.001 seconds).
Test case 'PrivateSuite.user's label' failed on 'Host' (0.021 seconds)
Test case 'PrivateSuite.testC()' skipped on 'Host' (0.001 seconds)
error: assertion payload: Test Case 'PrivateSuite.testD' failed
Test Case '-[programaTests.PrivateSuite testE]' started.
Test Case 'broken
EOF
  )"
  if [[ "$report" != 'Last XCTest pass (log records) started=2 passed=1 failed=1 skipped=1' ]]; then
    fail "report only XCTest record counts, including an interrupted case"
  fi
  if [[ "$(awk -f "$ROOT_DIR/scripts/ci-unit-test-counts.awk" </dev/null)" != 'Last XCTest pass (log records) started=0 passed=0 failed=0 skipped=0' ]]; then
    fail "distinguish an empty test log from a missing report"
  fi
}

test_timed_out_pass_names_the_unfinished_test() {
  local report
  # A step timeout kills the pass mid-test: the stuck test has a start and no result.
  # Bash 3 parses the apostrophe in the fixture inside a command substitution.
  LC_ALL=C awk -f "$ROOT_DIR/scripts/ci-unit-test-failures.awk" > "$TMP_DIR/unfinished-report" <<'EOF'
Test Case '-[programaTests.Suite testDone]' started.
Test Case '-[programaTests.Suite testDone]' passed (0.001 seconds).
Test Case '-[programaTests.Suite testBroken]' started.
Test Case '-[programaTests.Suite testBroken]' failed (0.2 seconds).
Test Case '-[programaTests.Suite testAgain]' started.
Test Case '-[programaTests.Suite testAgain]' passed (0.001 seconds).
Test Case '-[programaTests.Suite testAgain]' started.
error: assertion payload: Test Case 'Suite.testPayload' started.
Test case 'Suite.user's label' started on 'Host'
Test Case '-[programaTests.Suite testStuck]' started.
EOF
  report="$(cat "$TMP_DIR/unfinished-report")"
  if [[ "$report" != $'### Failed tests (first 50)\n\n    -[programaTests.Suite testBroken]\n\n### Tests started without a result (first 50)\n\n    -[programaTests.Suite testAgain]\n    -[programaTests.Suite testStuck]' ]]; then
    fail "a timed-out pass must name failed and unfinished tests, and nothing else: $report"
  fi
  if [[ -n "$(LC_ALL=C awk -f "$ROOT_DIR/scripts/ci-unit-test-failures.awk" </dev/null)" ]]; then
    fail "an empty test log must produce no failure report"
  fi
}

test_shell_directory_reports_before_xctest_results() {
  local cwd=$'\033]7;kitty-shell-cwd://host/dir\007' log counts failures
  log="$(printf '%s\n' \
    "Test Case 'Suite.testDone' started." \
    "$cwd$cwd Test Case 'Suite.testIgnored' failed." \
    "${cwd}${cwd}Test Case 'Suite.testDone' passed (0.1 seconds)." \
    "${cwd}Test Case 'Suite.testBroken' failed (0.1 seconds)." \
    "unrelated output: Test Case 'Suite.testPayload' failed.")"
  counts="$(LC_ALL=C awk -f "$ROOT_DIR/scripts/ci-unit-test-counts.awk" <<<"$log")"
  failures="$(LC_ALL=C awk -f "$ROOT_DIR/scripts/ci-unit-test-failures.awk" <<<"$log")"
  [[ "$counts" == 'Last XCTest pass (log records) started=1 passed=1 failed=1 skipped=0' ]] ||
    fail "count results immediately following directory reports"
  [[ "$failures" == $'### Failed tests (first 50)\n\n    Suite.testBroken' ]] ||
    fail "ignore directory reports without treating arbitrary output as test results"
}

test_retries_one_real_swiftpm_resolution_failure() {
  run_scenario swiftpm-once
  if [[ "$SCENARIO_STATUS" -ne 0 ]]; then
    fail "SwiftPM transient failure did not recover on its single retry (status $SCENARIO_STATUS)"
  fi
  if [[ "$SCENARIO_CALLS" -ne 2 ]]; then
    fail "SwiftPM transient failure invoked xcodebuild $SCENARIO_CALLS times, expected exactly 2"
  fi
  if [[ -e "$SCENARIO_DIR/swiftpm-cache/stale" ]]; then
    fail "SwiftPM retry did not clear its cache before retrying"
  fi
  if [[ -d "$SCENARIO_DIR/derived/GhosttyTabs-fixture" ]]; then
    fail "SwiftPM retry did not clear matching DerivedData before retrying"
  fi
}

test_does_not_retry_ordinary_xctest_failure() {
  run_scenario ordinary-xctest-failure
  if [[ "$(grep '^::error::' "$SCENARIO_DIR/runner.out")" != $'::error::SampleTests.testFailure()\n::error::-[SampleTests testOther]' ]]; then
    fail "check annotations should contain only failing test identifiers"
  fi
  if [[ "$(cat "$SCENARIO_DIR/summary")" != $'### Failed tests (first 50)\n\n    SampleTests.testFailure()\n    -[SampleTests testOther]' ]]; then
    fail "summary should list only the failing test identifiers"
  fi
  if [[ "$SCENARIO_STATUS" -eq 0 ]]; then
    fail "ordinary XCTest failure was reported as success"
  fi
  if [[ "$SCENARIO_CALLS" -ne 1 ]]; then
    fail "ordinary XCTest failure invoked xcodebuild $SCENARIO_CALLS times, expected no retry"
  fi
}

test_propagates_deterministic_expected_failure() {
  run_scenario deterministic-xctest-failure
  if [[ "$SCENARIO_STATUS" -eq 0 ]]; then
    fail "deterministic XCTest assertion failure with '(0 unexpected)' was incorrectly reported as success"
  fi
  if [[ "$SCENARIO_CALLS" -ne 1 ]]; then
    fail "deterministic XCTest failure invoked xcodebuild $SCENARIO_CALLS times, expected no retry"
  fi
}

test_supports_split_stateful_mode() {
  run_scenario split-stateful
  if [[ "$SCENARIO_STATUS" -ne 0 ]]; then
    fail "split-stateful mode reported failure as exit $SCENARIO_STATUS"
  fi
  if [[ "$SCENARIO_CALLS" -ne 2 ]]; then
    fail "split-stateful mode invoked xcodebuild $SCENARIO_CALLS times, expected two runs"
  fi

  local first_args second_args
  first_args="$(sed -n '1p' "$SCENARIO_DIR/arguments")"
  second_args="$(sed -n '2p' "$SCENARIO_DIR/arguments")"

  if ! echo "$first_args" | grep -q -- "programaTests/AppDelegateShortcutRoutingTests"; then
    fail "parallel split pass should skip AppDelegateShortcutRoutingTests"
  fi
  if ! echo "$first_args" | grep -q -- "-parallel-testing-enabled YES"; then
    fail "parallel split pass should enable parallel unit testing"
  fi
  if ! echo "$second_args" | grep -q -- "-only-testing:programaTests/AppDelegateShortcutRoutingTests"; then
    fail "stateful split pass should only run AppDelegateShortcutRoutingTests"
  fi
}

expect_shard_passes() {
  local actual
  actual="$(awk '{
    parallel = classes = ""
    for (i = 1; i <= NF; i++) {
      if ($i == "-parallel-testing-enabled") parallel = $(i + 1)
      if (sub(/^-only-testing:programaTests\//, "", $i) || $i ~ /^-skip-testing:/) classes = classes " " $i
    }
    print parallel classes
  }' "$SCENARIO_DIR/arguments")"
  if [[ "$SCENARIO_STATUS" -ne 0 || "$actual" != "$1" ]]; then
    fail "expected shard passes '$1', got '$actual' (exit $SCENARIO_STATUS)"
  fi
}

test_serial_shard_batches() {
  local timed="NO CodexUsageSnapshotParserTests" first second fixture="$TMP_DIR/shard-fixture"
  serial_fixture 96
  run_scenario split-stateful 2
  expect_shard_passes "$timed"$'\n'"NO Serial096$(printf ' Serial%03d' {1..95})"
  grep -Fq -- "-resultBundlePath $SCENARIO_DIR/results/serial-shard-1.xcresult " "$SCENARIO_DIR/arguments" ||
    fail "a single serial batch must keep the original result path"

  serial_fixture 97
  first="NO$(printf ' Serial%03d' {1..48})"
  second="NO$(printf ' Serial%03d' {49..97})"
  run_scenario serial-retry 2
  expect_shard_passes "$timed"$'\n'"$first"$'\n'"$first"$'\n'"$second"
  [[ -d "$SCENARIO_DIR/results/serial-shard-1-2.xcresult" ]] ||
    fail "a SwiftPM retry needs its own bundle for the same serial batch"

  run_scenario serial-failure 2
  if [[ "$SCENARIO_STATUS" -ne 65 || "$SCENARIO_CALLS" -ne 2 ]] ||
     [[ -e "$SCENARIO_DIR/results/serial-shard-2-1.xcresult" ]]; then
    fail "a failed serial batch must stop before the next batch without retrying"
  fi

  # Discovery and weighting use sort options. Interrupt only the final ordering.
  cat > "$fixture/sort" <<'EOF'
#!/usr/bin/env bash
if (( $# )); then exec /usr/bin/sort "$@"; fi
if [[ "$SORT_STATUS" == 0 ]]; then exec head -n 1; fi
cat
exit 1
EOF
  chmod +x "$fixture/sort"
  local status
  for status in 0 1; do
    PATH="$fixture:$PATH" SORT_STATUS="$status" run_scenario split-stateful 2
    if [[ "$SCENARIO_STATUS" -eq 0 || "$SCENARIO_CALLS" -ne 1 ]]; then
      fail "a failed or partial sort must stop before any serial batch runs"
    fi
  done
}

test_timing_suites_keep_their_weighted_shard() {
  local fixture="$TMP_DIR/shard-fixture"
  local source="$fixture/programaTests/Fixture.swift"
  prepare_shard_fixture
  cat > "$fixture/scripts/unit-test-shard-weights.txt" <<'EOF'
DEFAULT 1
AppDelegateShortcutRoutingTests 20
BulkTests 21
CodexUsageSnapshotParserTests 10
MermaidDiagramViewSecurityTests 8
EOF

  # The heavy class sends one timed suite to each shard. Every class must run exactly once.
  printf 'class %s: XCTestCase {}\n' AppDelegateShortcutRoutingTests BulkTests \
    CodexUsageSnapshotParserTests MermaidDiagramViewSecurityTests NewTests NewerTests > "$source"
  run_scenario split-stateful 1
  expect_shard_passes $'NO CodexUsageSnapshotParserTests\nYES NewerTests\nNO AppDelegateShortcutRoutingTests'
  run_scenario split-stateful 2
  expect_shard_passes $'NO MermaidDiagramViewSecurityTests\nNO BulkTests NewTests'

  # Both suites on one shard share one serial pass. An absent suite must never be requested.
  printf 'class %s: XCTestCase {}\n' AppDelegateShortcutRoutingTests \
    CodexUsageSnapshotParserTests MermaidDiagramViewSecurityTests NewTests > "$source"
  run_scenario split-stateful 2
  expect_shard_passes $'NO CodexUsageSnapshotParserTests MermaidDiagramViewSecurityTests\nNO NewTests'
  run_scenario stalled-shard 2
  if [[ "$SCENARIO_STATUS" -ne 65 || "$SCENARIO_CALLS" -ne 1 ]]; then
    fail "the timed pass must retain the XCTest timeout and fail without a retry"
  fi

  printf 'class %s: XCTestCase {}\n' AppDelegateShortcutRoutingTests NewTests > "$source"
  run_scenario split-stateful 2
  expect_shard_passes 'NO NewTests'
  run_scenario stalled-shard 2
  if [[ "$SCENARIO_STATUS" -ne 65 || "$SCENARIO_CALLS" -ne 1 ]]; then
    fail "the serial remainder must retain the XCTest timeout and fail without a retry"
  fi

  # Empty discovery cannot fall through to an unfiltered invocation.
  : > "$source"
  run_scenario split-stateful 2
  if [[ "$SCENARIO_STATUS" -eq 0 || -n "$SCENARIO_CALLS" ]]; then
    fail "empty discovery must fail before invoking xcodebuild"
  fi
  printf '%s\n' '#!/bin/bash' 'echo NewTests' 'exit 1' > "$fixture/scripts/list-programa-unit-test-classes.sh"
  run_scenario split-stateful 2
  if [[ "$SCENARIO_STATUS" -eq 0 || -n "$SCENARIO_CALLS" ]]; then
    fail "partial discovery must fail before invoking xcodebuild"
  fi
}

test_display_readiness_exhaustion_cannot_report_success() {
  # Execute the workflow's actual shell so a green CI result requires tests to
  # have run. The fixture never creates a ready display or launches a real app.
  if ! python3 - "$ROOT_DIR/.github/workflows/nightly-extended-tests.yml" "$TMP_DIR/display-readiness" <<'PY'
import os
from pathlib import Path
import subprocess
import sys

workflow = Path(sys.argv[1]).read_text().splitlines()
fixture = Path(sys.argv[2])
step_name = "- name: Run display resolution churn UI regression"
matches = [index for index, line in enumerate(workflow) if line.strip() == step_name]
if len(matches) != 1:
    raise SystemExit("Expected exactly one display resolution regression step")
step_indent = len(workflow[matches[0]]) - len(workflow[matches[0]].lstrip())
start = None
for index in range(matches[0] + 1, len(workflow)):
    line = workflow[index]
    line_indent = len(line) - len(line.lstrip())
    if line.strip() and line_indent <= step_indent:
        break
    if line_indent == step_indent + 2 and line.strip() == "run: |":
        start = index
        break
if start is None:
    raise SystemExit("Display resolution step must contain a literal shell block")
indent = len(workflow[start]) - len(workflow[start].lstrip()) + 2
block = []
for line in workflow[start + 1:]:
    if line.strip() and len(line) - len(line.lstrip()) < indent:
        break
    block.append(line[indent:])

bin_dir = fixture / "bin"
scripts = fixture / "scripts"
temporary = fixture / "tmp"
for directory in (bin_dir, scripts, temporary):
    directory.mkdir(parents=True)

# The step now attaches to the job's persistent virtual display instead of
# creating a second one, so it requires that display's ID file to already
# exist (written by the earlier "Create persistent virtual display" step).
(temporary / "programa-vdisplay-persistent.id").write_text("1\n")

def executable(path, body):
    path.write_text("#!/bin/bash\nset -euo pipefail\n" + body)
    path.chmod(0o755)

executable(bin_dir / "clang", '''
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then
    shift
    printf '#!/bin/bash\\nexit 0\\n' > "$1"
    chmod +x "$1"
    exit 0
  fi
  shift
done
exit 2
''')
executable(bin_dir / "sleep", "exit 0\n")
executable(bin_dir / "pkill", "exit 0\n")
executable(bin_dir / "uuidgen", "echo fixture-display\n")
executable(bin_dir / "xcodebuild", 'echo call >> "$TEST_DISPLAY_CALLS"\nexit 0\n')
executable(scripts / "locate-built-app.sh", 'printf "%s\\n" "$TEST_DISPLAY_APP"\n')
app = fixture / "Fixture.app"
(app / "Contents/MacOS").mkdir(parents=True)
executable(app / "Contents/MacOS/Programa DEV", "exit 0\n")

# Remap every absolute workflow scratch path, including cleanup targets, into
# this fixture, while preserving the workflow's shell quoting.
shell = "\n".join(block).replace("/tmp/", "${TEST_DISPLAY_TMP}/") + "\n"
script = fixture / "display-step.sh"
script.write_text(shell)
calls = fixture / "xcodebuild-calls"
environment = os.environ.copy()
environment.update({
    "PATH": f"{bin_dir}:/usr/bin:/bin",
    "TEST_DISPLAY_TMP": str(temporary),
    "TEST_DISPLAY_CALLS": str(calls),
    "TEST_DISPLAY_APP": str(app),
    "PROGRAMA_DERIVED_DATA_DIR": str(fixture / "derived"),
})
result = subprocess.run(
    ["/bin/bash", str(script)], cwd=fixture, env=environment,
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=15,
)
(fixture / "output.log").write_text(result.stdout)
if result.stdout.count("ERROR: Virtual display not ready after 12s") != 2:
    raise SystemExit("Fixture did not exercise both display readiness attempts:\n" + result.stdout)
if calls.exists() and calls.read_text().strip():
    raise SystemExit("Unready display must not invoke xcodebuild")
if result.returncode == 0:
    raise SystemExit("Display readiness exhausted both attempts without tests, but CI reported success")
PY
  then
    fail "display readiness exhaustion did not fail safely before invoking tests"
  fi
}

test_ui_regressions_cmd_d_shard_parity() {
  if ! python3 - "$ROOT_DIR/.github/workflows/ci.yml" "$ROOT_DIR/programaUITests/CloseWorkspaceCmdDUITests.swift" <<'PY'
from pathlib import Path
import re
import sys

workflow = Path(sys.argv[1]).read_text()
swift = Path(sys.argv[2]).read_text()

def step_block(name: str) -> str:
    lines = workflow.splitlines()
    target = f"- name: {name}"
    matches = [i for i, line in enumerate(lines) if line.strip() == target]
    if len(matches) != 1:
        raise SystemExit(f"Expected exactly one step named {name!r}, found {len(matches)}")
    step_indent = len(lines[matches[0]]) - len(lines[matches[0]].lstrip())
    out = []
    for line in lines[matches[0] + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= step_indent:
            break
        out.append(line)
    return "\n".join(out)

part1 = step_block("Run close-confirmation Cmd+D UI regressions (part 1)")
part2 = step_block("Run close-confirmation Cmd+D UI regressions (part 2)")

if not re.search(r'(?:^|[\s"\'])-only-testing:programaUITests/CloseWorkspaceCmdDUITests(?:$|[\s"\'])', part1):
    raise SystemExit("Part 1 must run the full CloseWorkspaceCmdDUITests class minus part 2's methods")

skipped = re.findall(r"-skip-testing:programaUITests/CloseWorkspaceCmdDUITests/([A-Za-z0-9_]+)", part1)
only2 = re.findall(r"-only-testing:programaUITests/CloseWorkspaceCmdDUITests/([A-Za-z0-9_]+)", part2)
if not skipped or skipped != only2:
    raise SystemExit(f"Part 1 skip list {skipped} does not match part 2 only-testing list {only2}")

defined = set(re.findall(r"\bfunc\s+(test[A-Za-z0-9_]+)\s*\(", swift))
missing = [m for m in only2 if m not in defined]
if missing:
    raise SystemExit(f"Part 2 lists test method(s) not in CloseWorkspaceCmdDUITests.swift: {missing}")

if "\n  ui-regressions:\n" not in workflow or "- ui-regressions-shard" not in workflow:
    raise SystemExit("Expected aggregate ui-regressions job depending on ui-regressions-shard")
PY
  then
    fail "ui-regressions Cmd+D shard split is out of sync or missing aggregate gate"
  fi
}

run_scenario stalled-shard
if [[ "$SCENARIO_STATUS" -ne 65 || "$SCENARIO_CALLS" -ne 1 ]] ||
   ! grep -q 'exceeded its execution time allowance' "$SCENARIO_DIR/output.log"; then
  fail "a stalled shard must report the XCTest timeout and exit 65 without a retry"
fi

test_progress_preserves_output_and_failure
test_stopped_shard_requires_completed_results
test_failure_counts_omit_test_names_and_payloads
test_timed_out_pass_names_the_unfinished_test
test_shell_directory_reports_before_xctest_results
test_retries_one_real_swiftpm_resolution_failure
test_does_not_retry_ordinary_xctest_failure
test_propagates_deterministic_expected_failure
test_supports_split_stateful_mode
test_serial_shard_batches
test_timing_suites_keep_their_weighted_shard
test_display_readiness_exhaustion_cannot_report_success
test_ui_regressions_cmd_d_shard_parity

if [[ "$FAILURES" -ne 0 ]]; then
  echo "FAIL: $FAILURES CI unit-test runner regression(s) detected" >&2
  exit 1
fi

echo "PASS: CI unit-test runner retries only SwiftPM flakes and propagates test failures"
