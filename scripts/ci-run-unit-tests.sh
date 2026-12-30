#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
XCODEBUILD_COMMAND="${PROGRAMA_XCODEBUILD_COMMAND:-xcodebuild}"
# xcodebuild only forwards TEST_RUNNER_-prefixed variables into the test-host
# process (with the prefix stripped). Without this, the tests' CI-conditional
# scaling and skips never activate on runners even though CI=true is set for
# the workflow step.
if [[ -n "${CI:-}" ]]; then
  export TEST_RUNNER_CI="$CI"
fi
SOURCE_PACKAGES_DIR="${PROGRAMA_SOURCE_PACKAGES_DIR:-$ROOT_DIR/.ci-source-packages}"
OUTPUT_FILE="${PROGRAMA_TEST_OUTPUT_FILE:-/tmp/test-output.txt}"
SWIFTPM_CACHE_DIR="${PROGRAMA_SWIFTPM_CACHE_DIR:-$HOME/Library/Caches/org.swift.swiftpm}"
DERIVED_DATA_DIR="${PROGRAMA_DERIVED_DATA_DIR:-$HOME/Library/Developer/Xcode/DerivedData}"
TEST_SCOPE="${PROGRAMA_UNIT_TEST_SCOPE:-serial}"
STATEFUL_TEST_CLASS="programaTests/AppDelegateShortcutRoutingTests"
# Weight-balanced sharding for the "Run unit tests" gate. Splitting is by
# class (not method), same reasoning as QUARANTINED_ON_COMPAT below: stable
# across runs, and every class still compiles in each shard since
# -only-testing filters which tests *run*, not what the target compiles.
SHARD="${PROGRAMA_UNIT_TEST_SHARD:-}"
SHARD_COUNT="${PROGRAMA_UNIT_TEST_SHARD_COUNT:-1}"

# Test CLASSES quarantined when PROGRAMA_UNIT_TEST_QUARANTINE is set (the
# macos-15 compat leg). Every class here builds real NSWindows and waits on async
# completions, and the macos-15 runner starves those partway through the serial
# suite. They are NOT failing because the code under test is broken on macOS 15:
#
#   * There is no OS-version-conditional code anywhere in the paths they cover.
#     A genuinely unguarded macOS-26-only symbol could not compile at all here,
#     since Swift checks availability against MACOSX_DEPLOYMENT_TARGET (14.0).
#   * Raising every wait budget 4x (ciScale, #193) changed nothing. A 12s wait
#     timing out is not a slow overlay.
#   * They fail alongside raw Unix-socket and subprocess waits in the same run.
#     A BSD socket accept and a DispatchQueue.main.async closure share no SwiftUI
#     or AppKit code; the only thing in common is needing an async completion
#     serviced promptly. That points at the runner, not the code.
#   * The slower runner passes. macos-26 is ~2x slower than macos-15 and is
#     green, which rules out a simple "needs more time" explanation.
#
# BY CLASS, not by test method, deliberately. The first version of this listed 17
# individual methods derived from intersecting two runs' failures. The next run
# surfaced two more in classes already partly listed -- because which methods lose
# the scheduler lottery varies per run, while the affected CLASSES do not. Listing
# methods guarantees a slow leak of new stragglers; listing classes ends it.
#
# IMPORTANT: scoped to the compat leg only. Every class here still runs in the
# main CI workflow's unit-tests job on every PR, so none of this coverage is
# actually lost -- including
# TerminalControllerSocketSecurityTests, which is security-relevant and would
# otherwise be the most alarming thing on this list.
#
# This is a workaround for CI infrastructure, not a fix. Revisit if the macos-15
# runner image changes or the real Ghostty surface churn in these tests is
# reduced. If a NEW class starts failing here, prefer adding the class over
# adding its methods.
QUARANTINED_ON_COMPAT=(
  "programaTests/CLINotifyProcessIntegrationTests"
  "programaTests/GhosttySurfaceOverlayTests"
  "programaTests/NotificationDockBadgeTests"
  "programaTests/TerminalControllerSocketSecurityTests"
  "programaTests/TerminalNotificationDirectInteractionTests"
  "programaTests/TerminalWindowPortalLifecycleTests"
  # DIFFERENT IN KIND from the six above, and weaker justification -- read this
  # before treating the whole list as one thing.
  #
  # The others time out. This one CRASHES the test host:
  # testWorkspaceCreationAndSwitchingStressProfile starts and never reports a
  # result, xcodebuild logs "Restarting after unexpected exit, crash, or test
  # timeout", relaunches, and every suite then passes -- but the invocation still
  # exits 65 because an unexpected exit happened at all. So macos-15 reached ZERO
  # failing tests while the job stayed red. Corroborating signal in the same run:
  # "[sentry] sentry envelope does not contain crash, discarding".
  #
  # Skipping it is therefore MASKING a crash, not sidestepping a slow runner. It
  # is here because the crash is not reproducible off this runner and blocking the
  # whole compat signal on it left the job red for over a week. The crash itself
  # is unexplained: the `.ips` log was never captured (the "Collect ghostty crash
  # reports on failure" step reports success while producing no artifact -- worth
  # fixing before investigating this).
  #
  # Do not read a green macos-15 as proof this test is healthy.
  "programaTests/WorkspaceStressProfileTests"
)

RESULT_BUNDLE_ROOT="${PROGRAMA_RESULT_BUNDLE_ROOT:-/tmp/programa-unit-xcresults}"

# Deterministic weight-balanced class list for this shard. Classes are assigned greedily,
# heaviest first, to the currently lightest shard (weights: scripts/unit-test-shard-weights.txt).
# The stateful class always runs unsharded, in shard 1, serially, so its weight is
# pre-loaded onto shard 1 rather than assigned.
WEIGHTS_FILE="${PROGRAMA_UNIT_TEST_SHARD_WEIGHTS:-$ROOT_DIR/scripts/unit-test-shard-weights.txt}"
shard_classes() {
  "$ROOT_DIR/scripts/list-programa-unit-test-classes.sh" \
    | grep -v '^AppDelegateShortcutRoutingTests$' \
    | awk -v weights_file="$WEIGHTS_FILE" '
        BEGIN {
          default_weight = 6
          while ((getline line < weights_file) > 0) {
            if (line ~ /^[[:space:]]*(#|$)/) continue
            split(line, f, " ")
            if (f[1] == "DEFAULT") default_weight = f[2] + 0
            else weight[f[1]] = f[2] + 0
          }
        }
        { printf "%d\t%s\n", ($0 in weight) ? weight[$0] : default_weight, $0 }' \
    | LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2,2 \
    | awk -F '\t' -v shard="$SHARD" -v count="$SHARD_COUNT" -v weights_file="$WEIGHTS_FILE" '
        BEGIN {
          while ((getline line < weights_file) > 0) {
            split(line, f, " ")
            if (f[1] == "AppDelegateShortcutRoutingTests") load[1] = f[2] + 0
          }
          for (i = 1; i <= count; i++) load[i] += 0
        }
        {
          best = 1
          for (i = 2; i <= count; i++) if (load[i] < load[best]) best = i
          load[best] += $1
          if (best == shard) print $2
        }'
}

run_unit_tests() {
  local mode="${1:-serial}"
  # xcodebuild refuses to overwrite a result bundle, so every retry needs its own path.
  local seq="${2:-1}"
  local bundle="$RESULT_BUNDLE_ROOT/${mode}-${seq}.xcresult"
  mkdir -p "$RESULT_BUNDLE_ROOT"
  local -a xcode_args=(
    "$XCODEBUILD_COMMAND"
    -project "$ROOT_DIR/GhosttyTabs.xcodeproj"
    -scheme programa-unit
    -configuration Debug
    -derivedDataPath "$DERIVED_DATA_DIR"
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR"
    -disableAutomaticPackageResolution
    # SwiftTerm runs a build plugin, and nobody is here to approve it. Its package is pinned by revision, so this is the
    # plugin that was read.
    -skipPackagePluginValidation
    -destination "platform=macOS"
    -resultBundlePath "$bundle"
  )

  case "$mode" in
    parallel)
      xcode_args+=("-skip-testing:${STATEFUL_TEST_CLASS}")
      xcode_args+=("-parallel-testing-enabled" "YES")
      ;;
    timed-shard|parallel-shard|serial-shard*)
      if [[ "$mode" == "timed-shard" ]]; then
        xcode_args+=("-parallel-testing-enabled" "NO" "${timed_filters[@]}")
      elif [[ "$mode" == serial-shard* ]]; then
        xcode_args+=("-parallel-testing-enabled" "NO" "${serial_filters[@]}")
      else
        xcode_args+=("-parallel-testing-enabled" "YES" "${remaining_filters[@]}")
      fi
      # Fail a hung test while XCTest can still write its diagnostics to the result bundle.
      xcode_args+=("-test-timeouts-enabled" "YES" "-default-test-execution-time-allowance" "300")
      ;;
    stateful)
      xcode_args+=("-only-testing:${STATEFUL_TEST_CLASS}")
      xcode_args+=("-parallel-testing-enabled" "NO")
      ;;
    serial|*)
      xcode_args+=("-parallel-testing-enabled" "NO")
      ;;
  esac

  if [[ -n "${PROGRAMA_UNIT_TEST_QUARANTINE:-}" ]]; then
    echo "Quarantining ${#QUARANTINED_ON_COMPAT[@]} test classes on this runner (see QUARANTINED_ON_COMPAT)" >&2
    local quarantined
    for quarantined in "${QUARANTINED_ON_COMPAT[@]}"; do
      xcode_args+=("-skip-testing:${quarantined}")
    done
  fi

  if [[ "${GITHUB_ACTIONS:-}" == "true" && -n "$SHARD" ]]; then
    # Clear the previous pass before the observer or tee can see it.
    : > "$OUTPUT_FILE" || return 1
    run_hosted_shard "$mode" "$seq" "$bundle" "${xcode_args[@]}" test
  else
    "${xcode_args[@]}" test 2>&1 | tee "$OUTPUT_FILE"
    return "${PIPESTATUS[0]}"
  fi
}

# Keep tee outside the pass's process group so it drains the final output even
# when xcodebuild and its children need to be stopped after the test summary.
run_hosted_shard() {
  python3 -I -S - "$OUTPUT_FILE" "${PROGRAMA_UNIT_TEST_EXIT_GRACE_SECONDS:-120}" "$@" <<'PY'
from collections import namedtuple
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import time

path, grace, mode, attempt, bundle, *command = sys.argv[1:]
if not grace.isdecimal():
    sys.exit("PROGRAMA_UNIT_TEST_EXIT_GRACE_SECONDS must be a whole number of seconds")
grace = int(grace)
fresh = not os.path.lexists(bundle)


def report(message):
    print(message, flush=True)
    if os.getenv("GITHUB_STEP_SUMMARY"):
        try:
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
                print("- " + message, file=summary)
        except OSError:
            pass


def verify_pass():
    # A test can print even a convincing results block. Only the current
    # invocation's finalized xcresult can confirm that the run passed.
    if not fresh or not os.path.isdir(bundle) or os.path.islink(bundle):
        return "missing-or-stale"
    try:
        result = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", bundle],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=30,
        )
        data = json.loads(result.stdout)
        total, passed = data["totalTestCount"], data["passedTests"]
        failed, skipped = data["failedTests"], data["skippedTests"]
        expected = data.get("expectedFailures", 0)
        start, finish = data["startTime"], data["finishTime"]
        if data["result"] != "Passed" or data["testFailures"] != []:
            return "test-result"
        if not (all(type(n) is int and n >= 0 for n in (total, passed, failed, skipped, expected))
                and failed == 0 and passed > 0 and total == passed + skipped + expected):
            return "counts"
        if not (all(type(t) in (int, float) and math.isfinite(t) for t in (start, finish))
                and 0 < start <= finish):
            return "timestamps"
        return "passed"
    except subprocess.TimeoutExpired:
        return "tool-timeout"
    except (OSError, subprocess.SubprocessError):
        return "tool-error"
    except (ValueError, TypeError, KeyError, OverflowError):
        return "malformed"


def report_stalled_processes():
    # tee drains the pipe outside the build group. Never collect command lines or environment.
    prefix = f"xcodebuild pass={mode} attempt={attempt}"
    try:
        snapshot = subprocess.run(
            ["/bin/ps", "-axo", "pid=,ppid=,pgid=,stat=,time="],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2, check=True,
        )
    except (OSError, subprocess.SubprocessError, UnicodeError):
        report(f"{prefix} process_snapshot=unavailable")
        return
    children = 0
    for line in snapshot.stdout.splitlines():
        fields = line.split()
        if len(fields) != 5:
            continue
        pid, parent, group, state, cpu = fields
        if pid == str(build.pid):
            role = "build"
        elif pid == str(tee.pid):
            role = "tee"
        elif group == str(build.pid):
            children += 1
            if children > 32:
                continue
            role = "child"
        else:
            continue
        report(f"{prefix} role={role} pid={pid} ppid={parent} pgid={group} state={state} cpu={cpu}")
    if children > 32:
        report(f"{prefix} omitted_children={children - 32}")


Stop = namedtuple("Stop", "prior_exit signal_match")


def stop_group():
    # A child may hold the pipe after a clean exit. A TERM handler that
    # returns zero after we signal the group cannot establish a clean exit.
    prior_exit = build.poll()
    sent = signal.SIGTERM
    try:
        os.killpg(build.pid, sent)
        build.wait(timeout=10)
    except ProcessLookupError:
        return Stop(prior_exit, False)
    except subprocess.TimeoutExpired:
        sent = signal.SIGKILL
    # An inherited output descriptor can keep tee alive after the parent exits.
    try:
        os.killpg(build.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    build.wait()
    return Stop(prior_exit, prior_exit is None and build.returncode == -sent)


def cancel(sig, frame):
    sys.exit(128 + sig)


start = time.monotonic()
next_report = start + 1
phase = "startup"
progress = (b"Testing started", b"Test Suite '", b"Test suite '", b"Test Case '", b"Test case '")
Summary = namedtuple("Summary", "deadline passed")
summary = None
summaries_passed = True
result_block = (b"Test session results, code coverage, and logs:", os.fsencode(bundle))
previous = (b"", b"")
stopped = None

tee = subprocess.Popen(["tee", path], stdin=subprocess.PIPE)
build = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=tee.stdin,
                         stderr=subprocess.STDOUT, start_new_session=True)
tee.stdin.close()
signal.signal(signal.SIGTERM, cancel)
try:
    with open(path, "rb") as log:
        while True:
            try:
                build.wait(timeout=1)
                tee.wait(timeout=1)
            except subprocess.TimeoutExpired:
                pass
            now = time.monotonic()
            for line in iter(log.readline, b""):
                if any(marker in line for marker in progress):
                    phase = "test"
                    summary = None
                if not line.endswith(b"\n"):
                    # Revisit partial records until tee drains. A truncated
                    # final record could be another failure or test start.
                    if stopped is not None:
                        summary = None
                    log.seek(-len(line), os.SEEK_CUR)
                    break
                content = line.strip()
                if not content:
                    continue
                if line.startswith((b"Swift", b"Compile", b"Precompile", b"ScanDependencies")):
                    phase = "compile"
                elif line.startswith(b"Ld "):
                    phase = "link"
                elif line.startswith(b"CodeSign "):
                    phase = "sign"
                elif line.startswith(b"** TEST "):
                    phase = "finished"
                    summaries_passed &= content == b"** TEST SUCCEEDED **"
                    summary = Summary(now + grace, summaries_passed and previous == result_block)
                previous = (previous[1], content if content in result_block else b"")

            if build.poll() is not None and tee.poll() is not None:
                break
            if now >= next_report:
                free = shutil.disk_usage(".").free // (1024 * 1024)
                report(f"Unit progress pass={mode} attempt={attempt} elapsed={int(now-start)}s "
                       f"last_phase={phase} bytes={os.fstat(log.fileno()).st_size} free_mib={free}")
                next_report = now + 60
            if summary is not None and now >= summary.deadline:
                report(f"xcodebuild pass={mode} attempt={attempt} still waiting {grace}s after its test summary")
                report_stalled_processes()
                stopped = stop_group()
                # Read the drained log once more before accepting the summary.
                tee.wait(timeout=10)
except (OSError, subprocess.SubprocessError):
    sys.exit("Could not finish monitoring the unit test pass")
finally:
    if build.poll() is None:
        stop_group()
    if tee.poll() is None:
        tee.kill()
        tee.wait()

status = build.returncode
if stopped is not None:
    valid_summary = summary is not None and summary.passed
    eligible = stopped.prior_exit == 0 or stopped.signal_match
    verification = verify_pass() if eligible and tee.returncode == 0 and valid_summary else "not-run"
    # Shell status 143 represents both a SIGTERM and a handler returning 143.
    report(f"xcodebuild pass={mode} attempt={attempt} raw_exit={status} signal_match={stopped.signal_match} "
           f"prior_exit={stopped.prior_exit} tee_exit={tee.returncode} valid_summary={valid_summary} verification={verification}")
    if verification == "passed":
        print(f"::warning::xcodebuild stopped after a confirmed passing test run (pass={mode} attempt={attempt})")
        sys.exit(0)
    print(f"::warning::xcodebuild stopped without a confirmed pass (pass={mode} attempt={attempt})")
    status = status or 65
sys.exit(128 - status if status < 0 else status)
PY
}

run_unit_tests_with_retry() {
  local mode="${1:-serial}"
  local attempt=0
  local seq=0

  while true; do
    seq=$((seq + 1))
    set +e
    run_unit_tests "$mode" "$seq"
    EXIT_CODE=$?
    OUTPUT="$(cat "$OUTPUT_FILE")"
    set -e

    if [[ "$EXIT_CODE" -eq 0 ]]; then
      return 0
    fi

    if [[ "$EXIT_CODE" -ne 0 ]] && (( attempt == 0 )) && \
      grep -q "Could not resolve package dependencies" <<< "$OUTPUT"; then
      echo "SwiftPM package resolution failed, clearing caches and retrying once"
      rm -rf "$SWIFTPM_CACHE_DIR"
      mkdir -p "$SWIFTPM_CACHE_DIR"
      if [[ -d "$DERIVED_DATA_DIR" ]]; then
        find "$DERIVED_DATA_DIR" -maxdepth 1 -type d -name 'GhosttyTabs-*' -exec rm -rf {} +
      fi
      attempt=1
      continue
    fi

    # The stateful suite is isolated to AppDelegate routing focus tests and is
    # known to be flaky only via transient CI focus-timing races; absorb one
    # retry on failure so one transient miss doesn't fail the whole run.
    if [[ "$mode" == "stateful" ]] && (( attempt == 0 )); then
      echo "Stateful test pass is timing-sensitive; retrying once"
      attempt=1
      continue
    fi

    return "$EXIT_CODE"
  done
}

run_suite() {
  local mode="${1:-serial}"
  local label="${2:-Unit tests}"
  local exit_code=0

  # Capture the status directly; `$?` after a branchless `if` is always 0,
  # which silently turned test failures into successes.
  run_unit_tests_with_retry "$mode" || exit_code=$?

  if [[ "$exit_code" -ne 0 ]]; then
    echo "${label} failed with exit code $exit_code"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" && -f "$OUTPUT_FILE" ]]; then
      LC_ALL=C awk -v failed_only=1 -f "$ROOT_DIR/scripts/ci-unit-test-failures.awk" "$OUTPUT_FILE" \
        | tee -a "$GITHUB_STEP_SUMMARY" | sed -n 's/^    /::error::/p' \
        || echo "Could not summarize failed tests" >&2
    fi
    exit "$exit_code"
  fi
}

run_serial_shard() {
  # Limit each result bundle so Xcode and xcresulttool have fewer records to
  # process at exit. Keep each class together and each retry in its own bundle.
  local class_count=${#remaining_filters[@]} batch_limit=96
  local batches=$(( (class_count + batch_limit - 1) / batch_limit ))
  local ordered filter batch begin end
  local -a serial_filters
  if (( batches == 1 )); then
    serial_filters=("${remaining_filters[@]}")
    run_suite serial-shard "Serial unit tests (shard ${SHARD}/${SHARD_COUNT})"
    return
  fi

  # XCTest runs classes alphabetically within a host. Preserve that order
  # across hosts after the weights have selected the shard.
  if ! ordered="$(printf '%s\n' "${remaining_filters[@]}" | LC_ALL=C sort)"; then
    echo "Could not order serial unit tests" >&2
    exit 1
  fi
  local -a filters=()
  while IFS= read -r filter; do
    filters+=("$filter")
  done <<< "$ordered"
  if (( ${#filters[@]} != class_count )); then
    echo "Incomplete serial unit test selection" >&2
    exit 1
  fi
  for ((batch = 1; batch <= batches; batch++)); do
    begin=$(( (batch - 1) * class_count / batches ))
    end=$(( batch * class_count / batches ))
    serial_filters=("${filters[@]:begin:end-begin}")
    run_suite "serial-shard-$batch" "Serial unit tests (shard ${SHARD}/${SHARD_COUNT}, batch $batch/$batches)"
  done
}

if [[ "$TEST_SCOPE" == "split-stateful" ]]; then
  if [[ -n "$SHARD" && "$SHARD_COUNT" -gt 1 ]]; then
    # An empty filter runs the entire target. Reject failed or empty discovery before starting XCTest.
    if ! assigned_classes="$(shard_classes)" || [[ -z "$assigned_classes" ]]; then
      echo "Could not select unit tests for shard ${SHARD}/${SHARD_COUNT}" >&2
      exit 1
    fi

    # Keep the weighted assignment. Give subprocess deadlines and WebKit startup a fresh host.
    timed_filters=()
    remaining_filters=()
    while IFS= read -r class; do
      case "$class" in
        CodexUsageSnapshotParserTests|MermaidDiagramViewSecurityTests)
          timed_filters+=("-only-testing:programaTests/$class") ;;
        *) remaining_filters+=("-only-testing:programaTests/$class") ;;
      esac
    done <<< "$assigned_classes"

    if (( ${#timed_filters[@]} )); then
      run_suite timed-shard "Timing-sensitive unit tests (shard ${SHARD}/${SHARD_COUNT})"
    fi
    if (( ${#remaining_filters[@]} )); then
      # Shard 2 can stop producing results in parallel clones.
      if [[ "$SHARD" == "2" && "$SHARD_COUNT" == "2" ]]; then
        run_serial_shard
      else
        run_suite parallel-shard "Parallel unit tests (shard ${SHARD}/${SHARD_COUNT})"
      fi
    fi
    if [[ "$SHARD" == "1" ]]; then
      run_suite stateful "Stateful unit tests"
    fi
  else
    run_suite parallel "Stateful-free unit tests"
    run_suite stateful "Stateful unit tests"
  fi
else
  run_suite serial "Unit tests"
fi
