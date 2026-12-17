# task-board-loop

Autonomous multi-device task worker for [ons96/task-board](https://github.com/ons96/task-board) (GitHub Issues as work queue).

## How it differs from `../vps-gh-agent-loop/`

| | vps-gh-agent-loop | task-board-loop (this) |
|---|---|---|
| Work source | `BRAINSTORM.md` -> `SPEC.md` -> `TASKS.md` | GitHub issues with `status:new` and no `locked-by:*` |
| Coordination | GH Actions coordinator + wave graph (20 parallel slots) | GitHub assignees + labels (self-coordinating) |
| Execution env | GH Actions runners (public repo, free unlimited) | Any device w/ `opencode` + `gh` CLI (VPS, local, GH bot) |
| Isolation | Per-task PR against private staging branch | Per-issue git worktree on device |
| State | `STATE.md` schema v2 (slots array) | GitHub issue state (assignee + labels) |
| Use when | Big projects needing wave decomposition + multi-PR coordination | Quick task pickup, many small issues, multi-device fan-out |

## Files

- `task-board-loop.sh` - main loop: claim issue -> worktree -> /work -> PR -> cleanup
- `opencode-headless.sh` - bundled pure-mode wrapper for RAM-tight headless hosts (VPS)
- `task-board-loop-watchdog.service` - systemd unit: kill silent loops
- `task-board-loop-watchdog.timer` - systemd timer: runs watchdog every 10 min

## Quick start

```bash
# install on a device
cd task-board-loop
cp task-board-loop-watchdog.service ~/.config/systemd/user/
cp task-board-loop-watchdog.timer   ~/.config/systemd/user/
install -m 0755 task-board-loop-watchdog.sh ~/task-board-loop/task-board-loop-watchdog.sh
systemctl --user enable --now task-board-loop-watchdog.timer

# start the loop (runs forever, one issue at a time)
./task-board-loop.sh

# or once
./task-board-loop.sh --once

# or with limits
./task-board-loop.sh --max 3
./task-board-loop.sh --dry-run
# local-only simulation; no GitHub, provider, OpenCode, git, or network calls
./task-board-loop.sh --simulate
```

## Supervisor on VPS-155 (tmux)

The loop runs 24/7 in tmux on VPS-155 (`oci-agent-vnic`); zero autonomous load on the laptop.

```bash
# start (from laptop)
ssh ubuntu@<VPS155_IP> 'tmux new-session -d -s taskboard-loop -c ~/task-board-loop "env OPENCODE_HEADLESS=1 OPENCODE_MODEL=vps-gateway/coding-fast ./task-board-loop.sh"'
# watchdog kills silent loops (>30min no heartbeat), every 10min
ssh ubuntu@<VPS155_IP> 'systemctl --user enable --now task-board-loop-watchdog.timer'
# status
ssh ubuntu@<VPS155_IP> 'tmux ls | grep taskboard; cat /tmp/agent-loop.heartbeat'
# restart: pull latest, kill session, start again
ssh ubuntu@<VPS155_IP> 'git -C ~/task-board-loop pull --ff-only && tmux kill-session -t taskboard-loop'
# stop
ssh ubuntu@<VPS155_IP> 'tmux kill-session -t taskboard-loop'
```

Notes:

- `OPENCODE_MODEL` must exist in the device's `opencode.json` (155 uses `vps-gateway/coding-fast`; the default `nous/stealth/ox-alpha` is not configured there).
- Pre-claim guard: issues whose `project:` repo has no local checkout are skipped (`project:general` / unpinned run in the loop repo).
- `~/task-board-loop` on 155 is a git clone tracking `origin/main`; `loop-opencode.json` is device-local (untracked).

## How it works

1. Lists open issues with `status:new`, no assignee, no `locked-by:*`
2. Claims one (self-assigns, adds `status:in_progress`) - other devices skip
3. Creates git worktree `../worktrees/wt-N` on branch `work/N`
4. Runs local resilient OpenCode wrapper when installed, otherwise `opencode /work N` (30 min timeout, 2 retries)
5. PR via `gh`, comment on issue with result
6. Marks `status:done` only when the work is merged: if the pushed branch has a PR
   that is open or still a draft, the issue goes to `status:blocked` with a comment
   naming the branch and saying to merge first (a pushed branch is not landed work —
   `ALLOW_UNMERGED_DONE=1` restores the old behaviour for queues where opening a PR
   *is* the deliverable). On failure `status:blocked` — except allowlisted transient
   `blocked_reason` classes, which get one bounded recovery requeue back to
   `status:new` behind a `recovery-after:<epoch>` cooldown gate
7. Loops

## Coordination across devices

Each device identifies as a different GitHub user (machine user / personal / GH bot).
The loop only claims UNASSIGNED issues. Once claimed, others see it and skip.
Worktrees live on each device separately, so no branch collision.

## Required labels (must exist in task-board repo)

- `status:new` - work queue (issues must have this + no assignee + no `locked-by:*`)
- `status:in_progress` - locked (auto-added on claim)
- `status:done` - completed and merged (auto-added on success; an unmerged PR
  blocks this, see step 6)
- `status:blocked` - attempt cannot safely continue (auto-added on failure);
  carries one `blocked_reason:<value>` label and one `attempts:<n>` label

Priority labels: `priority:P0`..`priority:P9` (used for sort order)

Blocked attempts record a canonical `blocked_reason` class:
`provider_unavailable`, `transport_timeout`, `worktree_unavailable`,
`runner_timeout`, and `no_work_product` are transient and may be requeued
once per budget
(`MAX_RECOVERY_REQUEUES`, default 1) after a per-attempt cooldown/backoff
(`recovery-after:<epoch>` label); `needs_user`, `auth_required`,
`missing_checkout`, `destructive_request`, `ambiguous_request`, `tests_failed`,
`worktree_conflict`, and `execution_failed` stay blocked for a human.
Recovery releases only the recovering worker's own lock, preserves the
partial worktree, and strips recovery labels once the issue completes.

## Safety

- Partial completion (#927): the `/work` prompt tells the agent to skip only a
  blocked step, finish everything else, and mark the issue `status:blocked` with
  the exact missing input. The runner preserves that verdict and never upgrades
  a partial to `status:done`.
- Never force-pushes
- Never removes worktree with uncommitted changes (leaves for manual review)
- Heartbeat file written every iteration; watchdog kills silent loops > 30min.
  A sibling `.state` file (`active` or `paused`) lets the watchdog report a
  human-paused loop separately from a stuck one; a paused loop gets
  `WATCHDOG_PAUSED_MAX_AGE` (default 86400s) before it is killed.
- Stale-lock TTL sweep runs at startup and every `SWEEP_INTERVAL` (default 1800s):
  other-host `status:in_progress` locks idle longer than `LOCK_TTL` (default
  172800s = 48h) with no heartbeat-type comment are auto-released back to
  `status:new` with an explanatory comment; same-host locks are freed only if
  their PID is dead AND idle longer than `STALE_GRACE` (default 5400s = 90min).
  The loop never sweeps its own lock. `--dry-run` logs instead of freeing.
  Self-test: `./task-board-loop.sh --self-test`
- All actions logged to `/tmp/agent-loop-issue-N.log` + journal
- Non-interactive OpenCode runs prefer `~/.config/opencode/scripts/opencode-resilient.sh`, which retries only classified transient network/provider/transport failures and logs to `~/.local/state/opencode/resilience/`
- Issues with missing/blocked deps auto-skipped (see opencode `/work` Phase 0)
- By default, claims pause while the current user has an `opencode` or `omp` process; set `PAUSE_ON_HUMAN=0` only for unattended workers.
- `--simulate` is safe for local validation: it exercises issue/model selection, the probe payload, the verification threshold, and #944 recovery routing (per-reason requeue/blocked/cooldown decisions plus a fixture issue list through the real claimable filter) with mocks; it exits before `gh`, `curl`, OpenCode, git, or network setup.
- Set `SIMULATE_FAIL_FIRST=N` with `--simulate` to force a dead first attempt and verify fallback selection; invalid values fail without external calls.
- Active runs default to CPU niceness 10 and idle I/O priority; set `OPENCODE_NICE`, `OPENCODE_IONICE`, and optional `OPENCODE_MEMORY_MAX_MB` to tune resource limits.
- Set `OPENCODE_MODEL_CHAIN_FILE` to a plain-text, one-model-per-line inventory of recently probed models; comments and blank lines are ignored. No guessed built-in fallback exists. `FREE_MODEL_ALLOWLIST` remains mandatory for live runs and restricts inventory entries to operator-verified free-tier models.
- Set `FREE_MODEL_ALLOWLIST` to the comma-separated subset of the chain backed by current free-tier evidence; live runs fail closed when it is missing or excludes every candidate.
- Set `TASK_ALLOWED_SCOPES` to control which issues this worker claims. The default is `vps-155,gateway-40`, so the VPS loop stays specialized. The GitHub Actions runner is configured for `cross-device,github-actions`. Issues without a canonical scope tag are treated as `cross-device`, so they stay with the runner. A worker skips issues outside its configured scopes, and never claims an issue whose `project:` repo has no local checkout.

### Scope routing contract

| Worker | Scopes | Intended work |
|---|---|---|
| GitHub Actions runner | `cross-device`, `github-actions` | General repository coding, tests, Actions work |
| VPS-155 loop | `vps-155`, `gateway-40` | VPS-local and gateway operations |
| Laptop/manual loop | `device-local` | Laptop-only work |

At creation time every issue must carry exactly one `project:<repo>` label,
exactly one `priority:P0`..`priority:P9` label, exactly one `status:new`
label, and exactly one canonical scope tag: `cross-device`, `github-actions`,
`vps-155`, `gateway-40`, or `device-local`. Workers never broaden their own
scope and never fall back to the launch repo for issues pinned to another
project.

## Session-close reconciliation

Use `scripts/session-close-reconcile.py` only for the explicitly named current
OpenCode session. It defaults to dry-run and never selects sessions by age.

```bash
scripts/session-close-reconcile.py \
  --session-id ses_... --issue 900 --outcome done --ref 0123abc
scripts/session-close-reconcile.py \
  --session-id ses_... --issue 900 --outcome blocked \
  --reason 'needs supervised VPS validation'
scripts/session-close-reconcile.py --self-test
```

Add `--apply` only after reviewing the dry-run. A `done` close marks only that
session's pending/in-progress rows completed, requires a commit/PR reference,
and creates a database backup first. `blocked` and `deferred` preserve rows and
append evidence to `~/.local/share/opencode/session-reconciliations.log`.

## Resilience wrapper

Set `OPENCODE_BIN=opencode` to bypass the wrapper, or `OPENCODE_RESILIENCE_DISABLE=1` to keep the wrapper path but disable retry logic. The wrapper retries recoverable failures such as connection resets, timeouts, 429/5xx, gateway/tunnel drops, streaming aborts, and MCP transport resets. It does not retry auth/config/tool misuse failures such as 401/403, bad credentials, invalid config, syntax errors, missing files, or provider mapping errors.

## Resource use (VPS, 1GB RAM)

- Idle: ~5MB (bash + gh calls)
- Per-issue peak: ~150MB (opencode + npm modules) for up to 30 min
- Worktree: ~10-50MB per checked-out worktree
- Concurrent worktrees cap: 3-5 on 1GB VPS (monitor with `du -sh ../worktrees`)

## VPS headless runner

On RAM-tight headless hosts (e.g. 1GB VPS-155), the interactive OpenCode
config loads global plugins/MCPs that push startup past the loop's short
timeout. The bundled `opencode-headless.sh` wrapper sidesteps this:

- Sources and exports `~/.env` (so `{env:GATEWAY_API_KEY}` resolves)
- Runs `opencode --pure "$@"` (skips external plugins + MCPs, ~25s boot)
- Validates the binary exists and `GATEWAY_API_KEY` is nonempty
- Self-check: `./opencode-headless.sh --self-check` prints `opencode-headless: OK`
- `OPENCODE_BIN=/path/to/real/opencode` overrides and bypasses the wrapper

Enable in the loop by setting `OPENCODE_HEADLESS=1` (the wrapper is only
selected when that env is `1` and the bundled file is executable; explicit
`OPENCODE_BIN` always wins):

```bash
# PONG smoke (expect <30s, output "PONG"); pick a virtual model with a
# no-TPM-cap first candidate (agent-oracle -> NVIDIA NIM) since OpenCode's
# default agent system prompt is ~9k tokens — Groq's 12k TPM free tier rejects it.
OPENCODE_HEADLESS=1 timeout 120 ./task-board-loop.sh  # then Ctrl-C the loop
# or test the wrapper directly:
timeout 120 ./opencode-headless.sh run -m vps-gateway/agent-oracle "reply with exactly: PONG"
```

Normal interactive OpenCode on the same host is untouched — the wrapper is
loop-only. Use a virtual model whose first healthy candidate has no free-tier
TPM cap (e.g. `agent-oracle` / NVIDIA NIM) because OpenCode emits a large
default agent system prompt plus `tools` and `tool_choice`; small-TPM models
will return misleading "model not found" errors when the token window is exceeded.
