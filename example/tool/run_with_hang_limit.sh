#!/usr/bin/env bash
# Usage: run_with_hang_limit.sh COMMAND [ARG...]
#
# Runs a `flutter test` command for the iOS simulator and stops it when it does
# not finish in time. On Flutter 3.50 the tool sometimes waits for ever after
# the Xcode build: it can miss the line that announces the app's Dart VM
# service, a race in the tool (flutter/flutter issue 181771, fixed on master,
# not in 3.50). A stopped run is logged and tried once more.
#
# A run that finishes exits 0 whatever the command returned, as `|| true` did
# before: assert_markers.sh judges the results. A run stopped twice exits 1.
#
# TEST_TIME_LIMIT       seconds for one try (default 1200)
# FIRST_TRY_TIME_LIMIT  seconds for the first try only, to rehearse the retry
# SIM_UDID              the simulator to inspect and to clean, if set
set -euo pipefail

[ $# -gt 0 ] || { echo "usage: $0 COMMAND [ARG...]" >&2; exit 2; }
limit=${TEST_TIME_LIMIT:-1200}
first_limit=${FIRST_TRY_TIME_LIMIT:-$limit}
for seconds in "$limit" "$first_limit"; do
  case $seconds in
    *[!0-9]* | 0*) echo "not a number of seconds above zero: $seconds" >&2; exit 2 ;;
  esac
done
udid=${SIM_UDID:-}
app=com.example.qualflareFlutterExample # the bundle id in example/ios
run_pid=    # the try in progress
helper_pid= # the simctl call in progress

# Starts a command in a process group of its own, so that everything it spawns
# can be stopped with it. The group's id is the command's pid, left in $!.
start_group() {
  set -m
  "$@" </dev/null &
  set +m
}

# Succeeds if process $2 ends within $1 seconds.
ends_within() {
  local end=$((SECONDS + $1))
  while kill -0 "$2" 2>/dev/null; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 1
  done
}

# TERM for the whole group, then KILL for whatever is left after 5 seconds.
stop_group() {
  kill -TERM -- "-$1" 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    kill -0 -- "-$1" 2>/dev/null || break
    sleep 1
  done
  kill -KILL -- "-$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

# limited SECONDS COMMAND...: for simctl calls, which can hang themselves.
limited() {
  local seconds=$1 status=0
  shift
  echo "\$ $*"
  start_group "$@"
  helper_pid=$!
  if ends_within "$seconds" "$helper_pid"; then
    wait "$helper_pid" || status=$?
  else
    echo "(no answer in ${seconds}s, stopped)"
    stop_group "$helper_pid"
    status=124
  fi
  helper_pid=
  return "$status"
}

# Lists the processes of group $1, if given, and those of the tools involved.
processes() {
  ps -axww -o pid,ppid,pgid,etime,command |
    awk -v group="${1:-}" 'NR == 1 || $3 == group ||
      (/flutter|dart|xcodebuild|simctl|Runner\.app/ && !/awk -v group=/)' |
    cut -c1-600 || true
}

# Called while the hung run is still alive. Nothing in here may fail the job.
diagnose() {
  echo "::group::What was still running when try $1 was stopped"
  processes "$run_pid"
  if [ -n "$udid" ]; then
    limited 20 xcrun simctl list devices booted || true
    # A line "The Dart VM service is listening on ..." here means the app
    # started. If the output above also stops at "Xcode build done", the tool
    # missed the line: the race named above.
    limited 60 xcrun simctl spawn "$udid" log show --style compact \
      --last "$(($2 / 60 + 2))m" \
      --predicate 'process == "Runner" AND eventMessage CONTAINS "Dart VM"' || true
  fi
  echo "::endgroup::"
}

# A log stream or a tool process that left the stopped run's group would
# carry on beside the second try.
kill_leftovers() {
  [ -n "$udid" ] || return 0
  pkill -KILL -f "simctl spawn $udid log stream" || true
  pkill -KILL -f "flutter_tools.*-d $udid" || true
}

# The simulator stays booted and only the app goes: the hang is in the tool,
# not in the simulator, and a reboot costs minutes. `bootstatus -b` boots it
# only if it has gone down.
clean_simulator() {
  [ -n "$udid" ] || return 0
  echo "::group::Remove the app from the simulator before the second try"
  limited 20 xcrun simctl terminate "$udid" "$app" || true
  limited 30 xcrun simctl uninstall "$udid" "$app" || true
  limited 120 xcrun simctl bootstatus "$udid" -b ||
    echo "::warning::The simulator did not report that it is booted."
  echo "::endgroup::"
}

# A cancelled job or the step's own timeout signals this script only, not the
# groups it started.
cancelled() {
  trap '' INT TERM
  printf '\n::endgroup::\n'
  echo "Cancelled. Still running:"
  processes "$run_pid"
  [ -z "$helper_pid" ] || kill -KILL -- "-$helper_pid" 2>/dev/null || true
  [ -z "$run_pid" ] || kill -KILL -- "-$run_pid" 2>/dev/null || true
  exit 130
}
trap cancelled INT TERM

for try in 1 2; do
  seconds=$limit
  [ "$try" = 2 ] || seconds=$first_limit
  echo "Try $try of 2: stopped if it is not done in ${seconds}s."
  start_group "$@"
  run_pid=$!
  if ends_within "$seconds" "$run_pid"; then
    status=0
    wait "$run_pid" || status=$?
    echo "Try $try finished with exit code $status."
    exit 0
  fi
  # The run may have left a line unfinished and a log group open.
  printf '\n::endgroup::\n'
  echo "::warning title=Hung test run::Try $try did not finish in ${seconds}s and was stopped."
  diagnose "$try" "$seconds"
  echo "Stopping try $try. Its last output may follow."
  stop_group "$run_pid"
  run_pid=
  kill_leftovers
  if [ "$try" = 1 ]; then
    # The second try must not inherit half a results file.
    for arg in "$@"; do
      case $arg in
        json:*) rm -f -- "${arg#json:}" ;;
        --file-reporter=json:*) rm -f -- "${arg#--file-reporter=json:}" ;;
      esac
    done
    clean_simulator
  fi
done
echo "::error title=Hung test run::Both tries were stopped at the time limit: the test run hung or was far too slow. See what was still running, above."
exit 1
