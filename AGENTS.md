# task-board-loop worker rules

This repository contains the host-based task-board worker. GitHub Actions is
the preferred general-purpose worker because its runners have more CPU/RAM.

## Worker routing

- VPS-155 defaults to `TASK_ALLOWED_SCOPES=vps-155,gateway-40`.
- GitHub Actions owns `cross-device,github-actions` through its workflow scope filter.
- `device-local` stays on a user-controlled laptop.
- Untagged issues are treated as `cross-device` and stay with the runner.
- Never broaden a worker's scope to make an issue claimable. Fix labels or
  provide the required checkout instead.

## Task lifecycle

- `status:new`: eligible queue item.
- `status:in_progress` + `locked-by:*`: one worker owns it.
- `status:done`: verified work **and it is merged**. An open or draft PR is not
  done: the runner sets `status:blocked` and names the branch instead. Opening a
  PR is a step, not the finish line.
- `status:blocked`: the current attempt cannot safely continue; the comment
  must name the reason and whether a retry is appropriate.
- `status:needs-user`: human action is required; workers must not retry it.

Partial completion (#927): when one step needs user input, credentials, a
  decision, or an unavailable external resource, skip only that step and finish
  the rest. Then set `status:blocked` and comment `SKIP-BLOCKED: <exact input>`;
  never mark the issue done for skipped work. The runner preserves that state.

Transient provider, timeout, or infrastructure failures should be requeued
with evidence when safe. Do not invent solutions to ambiguous requirements,
missing credentials, destructive operations, or unavailable repository access.

Blocked attempts use one `blocked_reason:<value>` label and one `attempts:<n>`
label, whether left terminally blocked or queued for bounded recovery. Canonical
reasons are `provider_unavailable`, `transport_timeout`,
`worktree_unavailable`, `runner_timeout`, and `no_work_product` (allowlisted
for bounded retry),
plus `needs_user`, `auth_required`, `missing_checkout`, `destructive_request`,
`ambiguous_request`, `tests_failed`, `worktree_conflict`, and
`execution_failed` (not automatically retried). Comments record
`blocked_reason`, cumulative `attempts`, and `last_failure_class`. Recovery is
limited to one additional queue attempt by default, honors a per-attempt
cooldown/backoff (`recovery-after:<epoch>` gate), and must verify that the
issue is open and still held by the recovering worker before releasing its
lock. Preserve partial worktrees when a retry is queued; strip recovery labels
once the issue completes.

## Required work discipline

1. Read target-repository instructions before editing.
2. Work only in `work/<issue>` and its isolated worktree.
3. Run relevant tests and a secret scan.
4. Never push directly to `main`, force-push, expose secrets, or mark work done
   without a real diff/commit and verification evidence.

<!-- workspace-pointer -->
## Workspace policy (read before acting)

The autonomy default - act when the work is safe, recommended, reversible and
will not break anything - and the irreversible-change policy both live in
`~/CodingProjects/AGENTS.md`. They apply in this repo too. A rule stated below
overrides them only where it is more restrictive.
