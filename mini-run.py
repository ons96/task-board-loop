#!/usr/bin/env python3
"""Run one mini-swe-agent job with RSS accounting and a JSONL ledger.

Exists because /usr/bin/time is missing on VPS-155 and because the mini
first-run wizard, placeholder key and cost-mapping panic each abort a
non-interactive run. Writes one JSON line per run so `tb-mini status` can show
when the worker last ran, how long it took and how much RAM it peaked at.

Usage: mini-run.py -m MODEL -t "TASK" [-l MAX_TURNS] [--label NAME]
Exit code is mini's exit code (124 on timeout).
"""
import argparse
import json
import os
import resource
import subprocess
import sys
import time
from datetime import datetime, timezone

HOME = os.path.expanduser("~")
STATE = os.environ.get("TB_MINI_STATE", f"{HOME}/.local/state/tb-mini")
MINI = os.environ.get("MINI_BIN", f"{HOME}/.local/bin/mini")
TOKEN_FILE = os.environ.get("TB_MINI_TOKEN_FILE", f"{HOME}/.secrets/newapi-token")
BASE_URL = os.environ.get("TB_MINI_BASE_URL", "http://100.71.95.75:3000/v1")
TIMEOUT = int(os.environ.get("TB_MINI_TIMEOUT", "1800"))


def token():
    """new-api token. File first: an inherited OPENAI_API_KEY from ~/.env is
    routinely stale and litellm reports it only as 'Invalid token'."""
    try:
        with open(TOKEN_FILE) as fh:
            tok = fh.read().strip()
        if tok:
            return tok
    except OSError:
        pass
    if os.environ.get("OPENAI_API_KEY"):
        return os.environ["OPENAI_API_KEY"]
    sys.exit(f"tb-mini: no token at {TOKEN_FILE}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-m", "--model", default=os.environ.get("MINI_DEFAULT_MODEL", "openai/auto-coding"))
    ap.add_argument("-t", "--task", required=True)
    ap.add_argument("-l", "--limit", default=os.environ.get("MINI_MAX_TURNS", "0"))
    ap.add_argument("--label", default="")
    a = ap.parse_args()

    os.makedirs(f"{STATE}/logs", exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    log = f"{STATE}/logs/{stamp}-{a.label or 'run'}.log"

    env = dict(os.environ)
    env.update({
        "OPENAI_API_KEY": token(),
        "OPENAI_BASE_URL": BASE_URL,
        # wizard, cost mapping and confirm prompt all abort without these
        "MSWEA_CONFIGURED": "1",
        "MSWEA_COST_TRACKING": "ignore_errors",
        "MINI_COST_LIMIT": "0",
        "LITELLM_LOG": "ERROR",
    })

    cmd = [MINI, "-m", a.model, "-t", a.task, "-y", "-l", str(a.limit), "--exit-immediately"]
    start = time.time()
    began = datetime.now(timezone.utc).isoformat()
    with open(log, "wb") as fh:
        try:
            proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=fh,
                                  stderr=subprocess.STDOUT, env=env, timeout=TIMEOUT)
            code = proc.returncode
        except subprocess.TimeoutExpired:
            code = 124
        except FileNotFoundError:
            sys.exit(f"tb-mini: mini not found at {MINI}")

    dur = round(time.time() - start, 1)
    peak_kb = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    rec = {
        "started": began,
        "ended": datetime.now(timezone.utc).isoformat(),
        "dur_s": dur,
        "exit": code,
        "model": a.model,
        "label": a.label,
        "peak_mb": round(peak_kb / 1024),
        "log": log,
    }
    with open(f"{STATE}/ledger.jsonl", "a") as fh:
        fh.write(json.dumps(rec) + "\n")
    print(json.dumps(rec))
    return code


if __name__ == "__main__":
    sys.exit(main())
