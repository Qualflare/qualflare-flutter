#!/usr/bin/env bash
# Usage: run_with_hang_limit.sh COMMAND [ARG...]
#
# Runs a `flutter test` command for the iOS simulator and stops it when it does
# not finish in time. On Flutter 3.50 the tool sometimes waits for ever after
# the Xcode build: it can miss the line that announces the app's Dart VM
# service, a race in the tool (flutter/flutter issue 181771, fixed on master,
# not in 3.50). A stopped run is logged and tried again, up to four tries.
#
# A try is stopped at its time limit, and much earlier when the app has run
# for CONNECT_TIME_LIMIT seconds and the tool has written nothing to its JSON
# results file since it appeared: the mark of the hang above. This early stop
# needs SIM_UDID and a `--file-reporter json:FILE` argument.
#
# A run that finishes exits 0 whatever the command returned, as `|| true` did
# before: assert_markers.sh judges the results. If no try finishes, exit 1.
#
# TEST_TIME_LIMIT       seconds for one try (default 1200); all tries together
#                       get twice that
# CONNECT_TIME_LIMIT    seconds the tool may take to write its first result
#                       once the app is running (default 120; healthy runs
#                       have needed 34 at most)
# FIRST_TRY_TIME_LIMIT  seconds for the first try only, to rehearse a retry
# SIM_UDID              the simulator to watch, to inspect and to clean
set -euo pipefail

[ $# -gt 0 ] || { echo "usage: $0 COMMAND [ARG...]" >&2; exit 2; }
limit=${TEST_TIME_LIMIT:-1200}
connect_limit=${CONNECT_TIME_LIMIT:-120}
first_limit=${FIRST_TRY_TIME_LIMIT:-$limit}
for seconds in "$limit" "$connect_limit" "$first_limit"; do
  case $seconds in
    *[!0-9]* | 0*) echo "not a number of seconds above zero: $seconds" >&2; exit 2 ;;
  esac
done
tries=4
udid=${SIM_UDID:-}
app=com.example.qualflareFlutterExample # the bundle id in example/ios
# The app's process on the simulator, as `ps` shows it.
app_process="/$udid/data/Containers/Bundle/Application/.*/Runner.app/Runner"
results=    # the file of `--file-reporter json:FILE`
for arg in "$@"; do
  case $arg in
    json:*) results=${arg#json:} ;;
    --file-reporter=json:*) results=${arg#--file-reporter=json:} ;;
  esac
done
run_pid=    # the try in progress
helper_pid= # the simctl call in progress

# Starts a command in a process group of its own, so that the tool and what
# it starts on the host can be stopped together. The group's id is the
# command's pid, left in $!.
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

# The size of the results file as a number, 0 while it does not exist.
results_size() {
  echo $(($({ wc -c < "$results"; } 2>/dev/null || echo 0)))
}

# The newest app process that was not there when the try began ($1), if any.
new_app() {
  local pid
  pid=$(pgrep -n -f "$app_process" || true)
  case " $1 " in *" $pid "*) pid='' ;; esac
  echo "$pid"
}

# Waits for the try, $1 seconds at most. Succeeds when it has ended. Fails
# with 1 at the time limit, and with 2 when the app has been running for
# $connect_limit seconds and the results file is the size it had before the
# app appeared: the tool seems not to be reading the app. Once the file has
# changed, only the time limit counts.
watch_run() {
  local end=$((SECONDS + $1)) next=0 old='' seen='' met='' since=0 size now pid
  local watching=''
  if [ -n "$udid" ] && [ -n "$results" ]; then
    watching=yes
    old=$(pgrep -f "$app_process" | tr '\n' ' ' || true)
    size=$(results_size)
  fi
  while kill -0 "$run_pid" 2>/dev/null; do
    [ "$SECONDS" -lt "$end" ] || return 1
    if [ -n "$watching" ] && [ "$SECONDS" -ge "$next" ]; then
      next=$((SECONDS + 5))
      now=$(results_size)
      pid=$(new_app "$old")
      if [ -z "$pid" ]; then
        seen=''
        # The size to compare with is the last one from before any app.
        [ -n "$met" ] || size=$now
      elif [ "$pid" != "$seen" ]; then
        seen=$pid
        met=yes
        since=$SECONDS
        echo "The app is running (pid $pid)."
      elif [ "$now" != "$size" ]; then
        echo "The tool wrote its first result $((SECONDS - since))s later."
        watching=''
      elif [ $((SECONDS - since)) -ge "$connect_limit" ]; then
        return 2
      fi
    fi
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
    # Lines "The Dart VM service is listening on ..." follow. One from the pid
    # in "The app is running" above means that this try's app announced itself
    # (older lines are from earlier runs). A tool that said nothing after it
    # missed the line: the race named above.
    limited 60 xcrun simctl spawn "$udid" log show --style compact \
      --last "$(($2 / 60 + 2))m" \
      --predicate 'process == "Runner" AND eventMessage CONTAINS "Dart VM"' || true
  fi
  echo "::endgroup::"
}

# A log stream or a tool process that left the stopped run's group would
# carry on beside the next try.
kill_leftovers() {
  [ -n "$udid" ] || return 0
  pkill -KILL -f "simctl spawn $udid log stream" || true
  pkill -KILL -f "flutter_tools.*-d $udid" || true
}

# The simulator stays booted and only the app goes: the race is in the tool,
# and a reboot costs minutes. `bootstatus -b` boots it only if it has gone
# down.
clean_simulator() {
  [ -n "$udid" ] || return 0
  echo "::group::Remove the app from the simulator before the next try"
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

# All tries together get twice the limit of one: keep the step's
# timeout-minutes a few minutes above that. A try is not started with less
# than a quarter of the limit left: too little to count on.
deadline=$((SECONDS + 2 * limit))
time_for_a_try() {
  [ $((deadline - SECONDS)) -gt $((limit / 4)) ]
}

try=0
while [ "$try" -lt "$tries" ] && time_for_a_try; do
  # A new try must not inherit half a results file.
  [ "$try" = 0 ] || [ -z "$results" ] || rm -f -- "$results"
  try=$((try + 1))
  seconds=$limit
  [ "$try" != 1 ] || seconds=$first_limit
  left=$((deadline - SECONDS))
  [ "$seconds" -le "$left" ] || seconds=$left
  early=
  [ -z "$udid" ] || [ -z "$results" ] ||
    early=", or if the app runs for ${connect_limit}s with no result"
  echo "Try $try of $tries: stopped if it is not done in ${seconds}s$early."
  began=$SECONDS
  start_group "$@"
  run_pid=$!
  reason=0
  watch_run "$seconds" || reason=$?
  if [ "$reason" = 0 ]; then
    status=0
    wait "$run_pid" || status=$?
    echo "Try $try finished with exit code $status."
    exit 0
  fi
  # The run may have left a line unfinished and a log group open.
  printf '\n::endgroup::\n'
  if [ "$reason" = 2 ]; then
    stopped="the app ran for ${connect_limit}s and the tool wrote no result"
  else
    stopped="it was not done in ${seconds}s"
  fi
  echo "::warning title=Hung test run::Try $try was stopped: $stopped."
  diagnose "$try" $((SECONDS - began))
  echo "Stopping try $try. Its last output may follow."
  stop_group "$run_pid"
  run_pid=
  kill_leftovers
  if [ "$try" -lt "$tries" ] && time_for_a_try; then
    clean_simulator
  fi
done
[ "$try" = "$tries" ] ||
  echo "No time is left for another try: all tries together get $((2 * limit))s."
echo "::error title=Hung test run::No try finished (stopped: $try). The test run hangs or is far too slow. See what was still running, above."
exit 1
