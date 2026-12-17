#!/usr/bin/env bash
set -euo pipefail

heartbeat="${HEARTBEAT_FILE:-/tmp/agent-loop.heartbeat}"
state_file="${HEARTBEAT_STATE_FILE:-${heartbeat}.state}"
pid_file="${LOOP_PID_FILE:-/tmp/task-board-loop.pid}"
max_age="${WATCHDOG_MAX_AGE:-1800}"
paused_max_age="${WATCHDOG_PAUSED_MAX_AGE:-86400}"
now="$(date +%s)"

if [[ "${1:-}" == "--self-test" && "${WATCHDOG_SELF_TEST_CHILD:-0}" != "1" ]]; then
  test_dir="$(mktemp -d)"
  trap 'rm -rf "$test_dir"' EXIT
  fails=0
  run_case() { # run_case name state hb_age max_age paused_max_age expect alive_expect
    local name="$1" state="$2" hb_age="$3" max_age="$4" paused_max="$5" expect="$6" alive_expect="$7" pid out alive
    bash -c 'exec -a task-board-loop.sh sleep 30' &
    pid=$!
    printf '%s\n' "$pid" > "$test_dir/pid"
    printf '2026-12-17T00:00:00Z\n' > "$test_dir/hb"
    touch -d "$hb_age" "$test_dir/hb"
    if [ -n "$state" ]; then printf '%s\n' "$state" > "$test_dir/hb.state"; else rm -f "$test_dir/hb.state"; fi
    out="$(WATCHDOG_SELF_TEST_CHILD=1 WATCHDOG_MAX_AGE="$max_age" WATCHDOG_PAUSED_MAX_AGE="$paused_max" HEARTBEAT_FILE="$test_dir/hb" HEARTBEAT_STATE_FILE="$test_dir/hb.state" LOOP_PID_FILE="$test_dir/pid" "$0" 2>&1 || true)"
    alive=0; kill -0 "$pid" 2>/dev/null && alive=1
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    case "$out" in
      *"$expect"*) echo "ok: $name ($out)" ;;
      *) echo "FAIL: $name (want $expect, got: $out)"; fails=$((fails+1)) ;;
    esac
    if [ "$alive" = "$alive_expect" ]; then echo "ok: $name alive=$alive"
    else echo "FAIL: $name alive=$alive (want $alive_expect)"; fails=$((fails+1)); fi
  }
  run_case 'stuck terminated' active '2 hours ago' 1 86400 'stuck: terminated' 0
  run_case 'paused healthy' paused '2 hours ago' 1 86400 'paused (human session active' 1
  run_case 'paused stale' paused '2 hours ago' 1 1 'stale paused heartbeat' 0
  run_case 'healthy active' active 'now' 1800 86400 'healthy (0s' 1
  [ "$fails" = 0 ] && echo "watchdog self-test: PASS" || { echo "watchdog self-test: $fails FAILURES"; exit 1; }
  exit 0
fi

[[ "$max_age" =~ ^[0-9]+$ ]] || { echo "invalid WATCHDOG_MAX_AGE" >&2; exit 2; }
[[ "$paused_max_age" =~ ^[0-9]+$ ]] || { echo "invalid WATCHDOG_PAUSED_MAX_AGE" >&2; exit 2; }
[[ -f "$heartbeat" && -f "$pid_file" ]] || { echo "watchdog: no managed loop"; exit 0; }
read -r pid < "$pid_file" || true
[[ "${pid:-}" =~ ^[1-9][0-9]*$ ]] || { echo "watchdog: invalid pid file" >&2; exit 2; }
kill -0 "$pid" 2>/dev/null || { echo "watchdog: managed pid is not running"; exit 0; }
cmd="$(ps -p "$pid" -o args= 2>/dev/null || true)"
[[ "$cmd" == *task-board-loop.sh* ]] || { echo "watchdog: pid identity mismatch; refusing to signal" >&2; exit 1; }
state='active'
if [[ -f "$state_file" ]]; then
  read -r state < "$state_file" || true
  case "$state" in
    active|paused) ;;
    *) echo "watchdog: invalid state '$state'; treating as active" >&2; state='active' ;;
  esac
fi
heartbeat_mtime="$(stat -c %Y "$heartbeat" 2>/dev/null || echo 0)"
[[ "$heartbeat_mtime" =~ ^[0-9]+$ ]] || { echo "watchdog: invalid heartbeat mtime" >&2; exit 2; }
age=$((now - heartbeat_mtime))
(( age >= 0 )) || { echo "watchdog: heartbeat timestamp is in the future" >&2; exit 2; }
if (( age <= max_age )); then echo "watchdog: healthy (${age}s, state=${state})"; exit 0; fi
if [[ "$state" == 'paused' ]]; then
  if (( age <= paused_max_age )); then echo "watchdog: paused (human session active, ${age}s)"; exit 0; fi
  kill -TERM "$pid"
  echo "watchdog: terminated managed pid $pid after ${age}s stale paused heartbeat (paused max ${paused_max_age}s)"
  exit 0
fi
kill -TERM "$pid"
echo "watchdog: stuck: terminated managed pid $pid after ${age}s stale heartbeat (state=active)"
