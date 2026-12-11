#!/usr/bin/env bash
# tb-mini - visibility + manual trigger for the mini-swe-agent worker on VPS-155.
#
#   tb-mini status          last runs, current run, RAM, timer state
#   tb-mini logs [N]        tail the newest log file
#   tb-mini run-now [task]  run one job in the foreground (manual trigger)
#   tb-mini timer           show systemd timer next/last run
#
# The timed path is tb-mini.service -> `tb-mini run-now`; the run dir carries a
# lockfile so the timer never stacks two agents on a 952MB box.
set -euo pipefail

DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
STATE="${TB_MINI_STATE:-$HOME/.local/state/tb-mini}"
LEDGER="$STATE/ledger.jsonl"
LOCK="$STATE/run.lock"
PY="$DIR/mini-run.py"

mkdir -p "$STATE/logs"
cmd="${1:-status}"

case "$cmd" in
  status)
    echo "worker: $(hostname)  harness: mini-swe-agent"
    echo "ram: $(free -m | awk '/Mem:/{printf "%sMB used / %sMB available",$3,$7}')"
    if [ -f "$LOCK" ]; then
      echo "state: RUNNING (pid $(cat "$LOCK" 2>/dev/null))"
    else
      echo "state: idle"
    fi
    echo "ledger: $LEDGER"
    if [ -s "$LEDGER" ]; then
      python3 - "$LEDGER" <<'EOF'
import json,sys
rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(f"runs: {len(rows)}  ok: {sum(1 for r in rows if r['exit']==0)}  "
      f"avg: {sum(r['dur_s'] for r in rows)/len(rows):.1f}s  "
      f"peak: {max(r['peak_mb'] for r in rows)}MB")
for r in rows[-5:]:
    print(f"  {r['started']}  exit={r['exit']:<3} {r['dur_s']:>6}s  {r['peak_mb']:>4}MB  {r['model']}  {r.get('label','')}")
EOF
    else
      echo "runs: none yet"
    fi
    ;;
  logs)
    f="$(ls -1t "$STATE"/logs/*.log 2>/dev/null | head -1 || true)"
    [ -n "$f" ] || { echo "no logs yet"; exit 0; }
    echo "== $f"
    tail -n "${2:-40}" "$f"
    ;;
  run-now)
    task="${2:-Run this exact command and nothing else: echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT}"
    if [ -f "$LOCK" ]; then
      echo "tb-mini: already running (lock $LOCK); refusing to stack agents"
      exit 1
    fi
    echo $$ > "$LOCK"
    trap 'command unlink "$LOCK" 2>/dev/null || true' EXIT
    python3 "$PY" -t "$task" --label manual
    ;;
  timer)
    systemctl --user list-timers tb-mini.timer --all 2>/dev/null || echo "tb-mini.timer not installed"
    systemctl --user status tb-mini.service --no-pager -n 5 2>/dev/null || true
    ;;
  *)
    sed -n '2,10p' "$0"
    exit 2
    ;;
esac
