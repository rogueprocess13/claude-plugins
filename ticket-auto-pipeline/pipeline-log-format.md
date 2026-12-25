# Pipeline Log Format

Shared format spec for ticket-auto pipeline logging. Skills read this to write progress entries directly to `$LOG_FILE` so the dashboard shows live updates.

## Format

```
ISO|PHASE|STEP|STATUS|MSG
```

Pipe-delimited, no escaping. `ISO` = UTC timestamp from `date -u +%Y-%m-%dT%H:%M:%SZ`.

## Usage

`$LOG_FILE` is an absolute path set by the orchestrator (e.g. `/path/to/logs/CRE-40-pipeline.log`). Write one line per step:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|complexity-sweep|start|Running complexity sweep" >> "$LOG_FILE"
```

Never use `>>` without a trailing newline on the echo string. Always quote `$LOG_FILE`.

## Statuses

| Status | Meaning |
|--------|---------|
| `start`   | Step began |
| `done`    | Step completed successfully |
| `fail`    | Step failed |
| `skip`    | Step skipped (not applicable) |
| `waiting` | Agent spawned, waiting for result |

## Phases & Steps

### APPRAISE
`setup-workspace` `complexity-sweep` `prior-art` `codebase-investigation` `claim-verify` `handoff`

### REPRODUCE
`reproduce` `setup` `plan` `execute`

### EXEC
`load-workspace` `create-artifact` `regression-guard` `adversarial-review` `post-linear` `handoff`

### GATE
`gate`

### IMPLEMENT
`check-approval` `detect-path` `checkout-branch` `implement` `run-tests` `code-review` `commit-push`

### VERIFY
`load-requirements` `launch-browser` `execute-steps` `evaluate` `report`

### PR-REVIEW
`fetch-ticket` `extract-requirements` `find-pr` `validate-diff` `post-findings` `merge-decision` `pr-reconcile`

### MAINTENANCE
`document` `maintenance` `prescan`

### PRESCAN (token-label only)
`PRESCAN` is a free-form token label for prescan spawns — NOT a resumable pipeline phase.
Prescan writes its own repo-scoped log at `~/.claude/logs/prescan-<repo-slug>.log`.
The router brackets auto-invoke prescan spawns as `MAINTENANCE|prescan|waiting`/`done` in the ticket log.

## Verdict tokens

`spawn_agent_post` (`lib/spawn-helper.sh`) prepends `VERDICT=` to `MSG` as `{VERDICT} — {MSG}`,
so `detect-resume.sh` greps a fixed token, never prose. For VERIFY `verify` / PR-REVIEW
`pr-review` the token is bash's: `lib/phase-route.sh` maps the parser's first `META|phase-result`
after post-spawn's `META|phase-route-anchor` (no record → FAIL / BLOCK), and `spawn_agent_post`
downgrades a less conservative router claim (`META|route-override|warn|`).

| Token   | Meaning                                  | Used by            |
|---------|-------------------------------------------|--------------------|
| `PASS`  | Verify UAT passed                        | VERIFY terminal    |
| `FAIL`  | Verify UAT failed (retryable)            | VERIFY terminal    |
| `OK`    | PR review verdict ✅ — no gaps           | PR-REVIEW terminal |
| `WARN`  | PR review verdict ⚠️ — gaps, iterate     | PR-REVIEW terminal |
| `BLOCK` | PR review verdict ❌ — blocking issues   | PR-REVIEW terminal |

### Relation to the phase-result `VERDICT` field

These are the **router's** tokens, written by `spawn_agent_post`. The `VERDICT` inside a
`=== PHASE_RESULT ===` block is the **agent's own** claim, on a different channel, and the
two vocabularies are not identical. They line up like this:

| Event | Router token (`spawn_agent_post`) | Phase-result `VERDICT` |
|---|---|---|
| VERIFY passed | `PASS` | `PASS` |
| VERIFY failed | `FAIL` | `FAIL` |
| PR review ✅ | **`OK`** | **`PASS`** |
| PR review ⚠️ | `WARN` | `WARN` |
| PR review ❌ | `BLOCK` | `BLOCK` |

`OK` and `PASS` denote the same ✅ event. The router keeps `OK` because `detect-resume.sh`
already counts on it; the phase-result enum keeps `PASS` because it is shared across all
three loop-bearing phases and a phase-specific synonym would make the enum
phase-dependent. A consumer correlating the two channels for the same run must apply this
mapping — it is the one place their vocabularies diverge.

Example:

```bash
spawn_agent_post TICKET_ID=CRE-40 RESULT=done VERDICT=PASS MSG="3/3 criteria met" NEXT_PHASE=PR-REVIEW
# writes: ...|VERIFY|verify|done|PASS — 3/3 criteria met
```

This is additive — schema version stays **1**. Older log lines written before this token set
existed simply have no token prefix; consumers that grep for the token (not just the phase)
treat those as non-matches, which is the correct conservative behavior (unknown verdict ≠ pass).

### PR feedback reconciliation cycle marker

`STEP_5_5`'s `pr-reconcile` terminal entry carries a `cycle#N` counter in `MSG` so
`detect-resume.sh` can compute `PR_FEEDBACK_CYCLE` — the number of reconciliation rounds
already run, capped at 3 (`PR_FEEDBACK_EXHAUSTED` gate-stop, see below):

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|PR-REVIEW|pr-reconcile|done|cycle#2 reconciled" >> "$LOG_FILE"
```

### Code review cycle marker

`IMPLEMENT`'s `code-review` terminal entry carries a `cycle#N` counter in `MSG`, same
convention as PR feedback reconciliation. The fix-and-re-review loop is capped at 3 cycles;
only `medium`-severity-and-above findings are blockers and drive another cycle, `low`-severity
findings are recorded to notes.md but never gate the commit. Exhausting all 3 cycles with
medium+ findings still open is a gate-stop (`CODE_REVIEW_EXHAUSTED`, see below):

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|code-review|done|cycle#1 clean" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|code-review|fail|cycle#3 CODE_REVIEW_EXHAUSTED" >> "$LOG_FILE"
```

## META entries

Non-phase metadata. `STEP` is the key, `MSG` is the value:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|title|info|CRE-40: Ticket title here" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|gate-result|info|simple — auto-approved" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|outcome|info|complete" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|outcome-label|info|Smooth" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|artifact|info|notes:/path/to/tickets/proj/epic/CRE-40--slug/notes.md" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|artifact|info|plan:/path/to/tickets/proj/epic/CRE-40--slug/simple-fix.md" >> "$LOG_FILE"
```

`artifact` entries are cumulative — each call adds a file to the dashboard's document list. `MSG` format: `{label}:{absolute path}`. Standard labels: `notes`, `plan`.

`outcome-label` is distinct from `outcome`: `outcome` (written once, last, by STEP_6) is the
pipeline run's final status; `outcome-label` (written by `outcome-label-check.sh` after every
implement) mirrors the Smooth/Rough/Hard Linear label confirmed for this ticket. The
auto-merge check in `ticket-auto/SKILL.md` reads `outcome-label`, not `outcome` — it needs
the ticket-quality verdict, not the pipeline-run verdict.

### Branch context entry

Written once by `resolve_branch_context` at pipeline start (preamble), before the first agent
spawn. Records the branch decisions for this run so crash-resume can recover them without
re-resolving.

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/CRE-123-fix-auth;uat-policy=per-ticket;merge-policy=" >> "$LOG_FILE"
```

`MSG` grammar: semicolon-delimited key=value pairs. Keys: `base` (always present),
`integration` (empty when base=integration), `source` (flag|epic-directive|default),
`ticket` (always present), `uat-policy` (per-ticket|epic), `merge-policy`
(manual|on-all-children-done|empty). Values MUST NOT contain `|` per the pipe-delimited format
constraint. Branch names are already validated to exclude `;` and `|` by `_validate_branch_name`,
so the semicolon grammar is safe.

`uat-policy` and `merge-policy` are appended in the order they were added, so a log written
before either key existed remains a valid prefix and still parses. `detect-resume.sh` resolves
an absent `uat-policy` to `per-ticket` rather than leaving it empty, so no consumer re-derives
the default — but resolves an absent `merge-policy` to empty, not a default: empty means the
ticket has no epic directive at all, which is a different signal from an epic explicitly
declaring `manual`. `ticket-pr-review` Step 6b reads `merge-policy` (alongside the pipeline's
`autonomy`) to decide whether it may merge a passing PR directly.

`env` (pipeline 0.228.0) is last: the ticket's environment branch (manifest `env`, else one
`env:<branch>` label), empty for most tickets. An older line without it reads as empty.

### UAT policy decision entry

Written at the UAT-vs-Done routing decision (`ticket-pr-review` Step 6a), and by
`ticket-verify` when it refuses a UAT run under `epic` policy. It records which policy was in
force so that any ticket reaching `Done` without an individual UAT step is explainable from the
log alone.

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|uat-policy|info|epic" >> "$LOG_FILE"
```

`MSG` is the resolved policy: `per-ticket` or `epic`. `epic`: `Review → Done` via
`pr-review-pass-done`. `per-ticket` with a UAT target: `Review → UAT` via `pr-review-pass-uat`.
`uat_decide_trigger` (`lib/branch-resolve.sh`) decides, never ambient environment.

When the PR is left for a human merge (`merge_blocked_reason` non-empty: autonomy `manual`, or
any epic `Merge Policy`), Step 6a passes `--merge-pending`. A per-ticket ticket then goes to
`UAT` even with no UAT target (#412). An epic child stays in `Review`
(`pr-review-pass-merge-pending`) until `merge-poll.sh` fires `merge-observed` (#765). Both
cases write one extra line naming the trigger and reason:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|uat-decision|info|trigger=pr-review-pass-uat; merge pending: epic Branch Directive Merge Policy: manual requires human merge" >> "$LOG_FILE"
```

**Epic children in `auto` mode** (auto-mode-epic-child-merge). `merge_epic_child_check`
(`lib/branch-resolve.sh`) lets the pipeline merge a child's pull request into its epic branch
whatever the epic's Merge Policy, the class and the outcome: the mode is `auto` (requested,
effective and fleetd's), the epic branch comes from the epic manifest and starts with `epic/`,
and GitHub says every pull request's base is that branch and its head is the ticket branch.
Step 6a then passes `--merge-deferred` (reviewed, stays in `Review` until `merge-observed`) and
writes `trigger=<trigger>; merge deferred: epic child into <epic branch>`. A merge under the
rule (Step 6b, `auto-merge.sh`) writes, just before its own merge line:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|merge-rule|info|epic-child: base=epic/checkout class=complex outcome=Hard" >> "$LOG_FILE"
```

The line is written only after GitHub merged the pull request at the head commit the rule
checked (`-f sha=` in Step 6b, `gh pr merge --match-head-commit` without `--auto` in
`auto-merge.sh`). A fork's pull request never holds the rule. Before that merge `auto-merge.sh`
skips with `META|pr-auto-merge|skip|EPIC_MERGE_BLOCKED: …` (Step 6b's latest merge decision is
`done|blocked:`), `EPIC_HEAD_UNREADABLE: …`, `EPIC_CHECKS_FAILING: …` or
`EPIC_CHECKS_UNREADABLE: …` (Step 6b's CI rule; "no checks reported" passes, as there).
`class` is `simple`, `complex` or `unknown`; `outcome` is the worst outcome label: `Hard`,
`Rough`, `Smooth` (every label `Smooth`) or `unknown`. The branch passed the rule's name check
(`epic/` and `[A-Za-z0-9._/-]` only). When the rule is off only because something could not be
read, one warning says why (the old rule then decides, and a person may have to merge):

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|merge-rule|warn|epic-child-unavailable: base-unreadable" >> "$LOG_FILE"
```

Reasons: `base-unreadable` (`gh pr view` failed), `default-branch-unreadable` (`gh repo view`
failed), `epic-manifest-unreadable` (the log names an integration branch and the epic manifest
could not be read), `control-directive-not-verified` (control facts on and fleetd's directive
for the epic branch is not `verified`). Both lines are data for people and the epic's
integration pull request; no gate reads them.

`mode-change` is written to the preamble's `META|autonomy` guard, not a silent re-append,
when a resume's `--mode` flag differs from the autonomy already recorded for this run —
gate decisions upstream were made under the old mode, so the switch must be visible, not
last-wins:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|mode-change|warn|auto (was semi-auto)" >> "$LOG_FILE"
```

The mode is the strictest `META|autonomy` line (`lib/autonomy.sh`; none is `manual`). A
stricter new mode also appends `META|autonomy|info|<new>` after `mode-change`.

### Reviewed commit entries (merge-at-reviewed-commit)

PR review Step 4 (`pr-set.sh diff --record`) writes one record per pull request it read, from
git and GitHub, never from agent text:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|pr-reviewed|info|acme/app#12 <40-hex commit> develop" >> "$LOG_FILE"
```

A review run starts at the latest `PR-REVIEW|find-pr|start` line and ends at the first
`PR-REVIEW|pr-review|done|` or `fail|` after it; the last record of a pull request in that run
counts. Every pipeline merge is bound to that commit, and one that is not at it skips with
`META|pr-auto-merge|skip|<code>: …` (`pr-merge-gate.sh`: `PR-REVIEW|merge-decision|done|blocked:
<code>`): `REVIEWED_HEAD_MOVED`, `REVIEWED_BASE_MOVED` and `REVIEWED_COMMIT_UNRECORDED` (no
record of the latest review run for it) go back to review; `REVIEWED_HEAD_UNREADABLE` is a
plain skip. Checks read for that commit: `CHECKS_PENDING` (still running after
`AUTO_MERGE_CHECKS_WAIT_SEC`), `CHECKS_FAILING`, `CHECKS_UNREADABLE`.

Before the PR review runs again, the router (`lib/rereview.sh mark`) or fleetd writes:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|rereview|info|acme/app#12 reason=REVIEWED_HEAD_MOVED cycle=1" >> "$LOG_FILE"
```

`cycle` counts these lines after a person's start point. Past `PR_REREVIEW_MAX` (default 2) the
ticket stops with `META|gate-stop|fail|REVIEW_HEAD_UNSTABLE: <pr> moved off its reviewed commit
after <n> re-reviews (<code>)`. `ITERATION` does not count a re-review.

Step 3 also writes `META|pr-reviewed|info|begin` (not a record). For this one release (owner's
decision D1, option A) a log with no `META|pr-reviewed` line at all, whose review run a pipeline
before 0.226.0 made (the last `META|version` or `version-change` line at or before the run's end;
none or unreadable counts as new), merges at the live head and says so:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|merge-rule|warn|reviewed-commit-unrecorded: merged at the live head" >> "$LOG_FILE"
```

### Blockers and starts (dispatch-faults-everywhere)

- `META|blockers|warn|open: <ids>`: a hand run (`NEW_RUN=true`, not a fleetd worker) of a ticket
  whose `blocked_by` ids are not done. A warning only; nothing reads it.
- `META|ticket-start|info|by=person epoch=<n> from-line=<l>`: fleetd (not managed) took a
  person's entry; with its record the loop counters count after line `<l>` (`lib/start-point.sh`).
  Alone it resets nothing, but uses up one `VERIFY_RESET_MAX` reset.

### Auto-mode entries (auto-mode-no-complexity-hold)

- `GATE|gate|done|auto-approved (<class> + auto, <human|policy>, open_human=<n>)`: entry-gate
  pass in `auto`.
- `META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — <cause>`: the policy approval was not
  read back; a hold line follows (`held: default`, or `PLAN_CHANGED_SINCE_APPROVAL` at reapprove).
- `IMPLEMENT|regression-risk|done|recorded, not gated (auto): risk=<id12>`: the check printed
  `REGRESSION_RISK_GATE=recorded` and emitted outbox event `regression-risk-recorded {risk}`.

### Corrections entries

When `ticket-implement` Step 4c Part 4 fails to write a CORRECTIONS block to notes.md, it emits a non-blocking warning:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|corrections-error|warn|append_correction failed" >> "$LOG_FILE"
```

`corrections-error` entries are always `warn` status — corrections are a feedback signal, not a pipeline gate. A missing correction never halts the pipeline.

### Gate-warn channel

The `gate-warn` channel carries non-blocking warnings: unlike `gate-stop`, it never changes the
phase result.

```
2026-01-01T00:00:00Z|META|gate-warn|info|RETURN_INCOMPLETE — UNCHECKED_BOXES (unchecked=2/5, artifact=openspec)
```

Gate-warn codes:
- `RETURN_INCOMPLETE` — `- [ ]` boxes left in tasks.md or simple-fix.md's
  `## Completion Checklist` (`return-completeness-check.sh`). In enforce mode a `gate-stop`
  triggering `IMPLEMENT_RETRY` (max 2).
- `ENV_NOTE_MISSING` — `info`: a changed environment repo lacks a valid
  `env-notes/<repo>/<branch>.md` (`lib/env-notes.sh`).
- `COMPLETION_CHECKLIST_MISSING` — simple-fix.md has no `## Completion Checklist`.
  Treated as `error` (exit 2); needs re-appraisal.
- `AC_DRIFT_AT_GATE`/`_AT_VERIFY`/`AC_DRIFT_UNKNOWN` — tracker vs `context.md` ACs (`lib/ac-drift.sh`).
`gate-warn` counters are tracked separately from `gate-stop` in retro.sh aggregation
(`GATE_WARN_TOTAL` vs `GATE_STOP_TOTAL`) — they drive Phase 2 false-positive measurement,
not severity classification.

### Gate fetch-attempt entries (tracker-read-failure-policy)

The entry gate's `_gate_fetch_issue` no longer gate-stops on the first unreadable/malformed
`get_issue` response — it holds (exit 1, `held: linear fetch failed`, the same shape as any
other entry-gate hold) for the first `GATE_FETCH_MAX_ATTEMPTS - 1` (default 3) consecutive
failures, and only gate-stops with `LINEAR_FETCH_FAILED` once that cap is reached:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|gate-fetch-fail|fail|attempt=1/3 ticket=CRE-40 get_issue(CRE-40) failed (see stderr/heartbeat for detail)" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|fail|held: linear fetch failed (attempt 1/3) — get_issue(CRE-40) failed (see stderr/heartbeat for detail)" >> "$LOG_FILE"
```

`gate-fetch-fail` is the attempt counter — `_gate_fetch_issue_fail` counts its own prior
occurrences in this same log file to compute the next attempt number, so it only bounds
retries the router itself dispatches or resumes (against the real pipeline log). Reapprove-gate
context (`_gate_reapprove`) is unaffected and still gate-stops on the first failure — a hold
there would be indistinguishable from an entry-gate hold to `detect-resume.sh`'s `GATE_HELD`
resume logic and would misroute.

`fleetd/gate_hold.py`'s reconcile probe uses a fresh scratch log every pass, so it cannot
see `gate-fetch-fail` over passes. Its own cap (`FLEET_GATE_FETCH_MAX_ATTEMPTS`,
default 3) counts a reconciler-only line in the real log since the store hold row's
`held_at`, which fleetd writes (a row without one: since the last `META|gate-held`):

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|gate-fetch-probe|fail|attempt=1/3" >> "$LOG_FILE"
```

### Fleet controller entries

The fleet controller writes these META entries when it intervenes:

```bash
# Intervention — fleet_kill_pipeline writes this when killing a pipeline
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|fleet-intervention|warn|KILL|reason=auto-kill" >> "$LOG_FILE"

# Outcome — fleet_kill_pipeline finalizes the pipeline with a stopped outcome
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|outcome|info|stopped: fleet-kill|auto-kill" >> "$LOG_FILE"

# Restart — fleet_restart_pipeline writes a restart entry (before restart marker)
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|fleet-restart|info|restart auto-restart" >> "$LOG_FILE"

# Restart marker — signals the skill layer to spawn a new pipeline agent
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|fleet-restart-marker|info|restart-intent auto-restart" >> "$LOG_FILE"
```

`fleet-restart-marker` entries are scanned by the monitor loop — each one triggers an `ACTION:spawn-restart` directive. `fleet-intervention` and `fleet-restart` entries serve as audit trail; `fleet_can_restart` counts `fleet-restart` entries to enforce the `FLEET_MAX_RESTARTS` circuit breaker.

### Cancel entries (GitHub #770)

Written only by `/ticket-cancel` (`skills/ticket-cancel/cancel.sh`), as a pair, outcome last. `cancelled:` reads as finished to fleet and never as Done to blocked-by. Detail: [docs/skills/ticket-cancel.md](docs/skills/ticket-cancel.md).

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|cancel|info|reason=duplicate; from=Approve; by=operator" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|outcome|info|cancelled: duplicate" >> "$LOG_FILE"
```

### Worker exit entries (worker-reap-recovery)

Written by fleetd (`fleet-controller/fleetd/supervisor.py`) at reap time, for every worker exit — natural or fleet-killed:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|worker-exit|done|code=0 type=exit gen=1 killed_by_fleet=false" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|worker-exit|fail|code=1 type=exit gen=2 killed_by_fleet=false" >> "$LOG_FILE"
```

`STATUS` is `done` only for a clean `exit_type=exit, exit_code=0`; anything else (non-zero exit, or a signal-derived `exit_type` such as `SIGINT`/`SIGKILL`) is `fail`. `MSG` carries the same fields as the per-generation `{tid}-gen{N}-exit.json` exit record: `code`, `type`, `gen`, and `killed_by_fleet` (`true` only when fleetd's own `kill_worker()` succeeded — never inferred from an exit code, since a headless `claude -p` worker exits 0 on SIGINT).

`stop-failure.sh` (the `StopFailure` hook) appends a second, independent entry when a worker's turn ends on an API error after retries are exhausted:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|worker-api-error|warn|turn ended on API error (session=<uuid>)" >> "$LOG_FILE"
```

Both are additive — schema version stays **1**.

### Verifier-result entries (Phase 0 RLVR)

Uniform verifier output from all verifier sites. Written by `write_verifier_result` in `lib/verifier-result.sh`. The MSG is a JSON object with fixed fields:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|verifier-result|info|{\"verifier\":\"gate_check\",\"verdict\":\"PASS\",\"score\":1.0,\"criteria_met\":1,\"criteria_total\":1,\"attempt\":1,\"phase\":\"GATE\"}" >> "$LOG_FILE"
```

JSON fields: `verifier` (identifier, e.g. `unit_tests`, `playwright_uat`, `gate_check`), `verdict` (PASS/FAIL/WARN/BLOCK), `score` (0.0–1.0 on the `_compute_actual_confidence` scale), `criteria_met` (integer), `criteria_total` (integer), `attempt` (integer), `phase` (pipeline phase token).

**MSG parsing rule** (applies to ALL consumers of verifier-result and model entries): join fields 5+ with awk (`awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}'`), NEVER `cut -f5`. JSON payloads contain `|` characters that `cut -f5` silently truncates.

### Model identity entries (Phase 0 RLVR)

Written by `spawn_agent_pre` at every agent spawn. Records which model executed each phase:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|model|info|{\"phase\":\"IMPLEMENT\",\"model\":\"claude-sonnet-4\"}" >> "$LOG_FILE"
```

The model value resolves from the `ANTHROPIC_MODEL` environment variable, falling back to `unknown` when unset or empty (G4: the "router context" branch documented earlier was never implemented). Downstream consumers SHALL treat `unknown` as a first-class identity, never an error. The same model value is also appended as `MODEL=<value>` to the spawn-meta file.

### Persona injection entries (debugger-persona-overlay)

Written by `ticket-implement` Step 2 after each `persona-select.sh` run (once per layer on a mixed ticket), and by `ticket-verify` Step 1g when `VERIFY_QA_PERSONA=true` (no `debug` field; `warn` when none loaded):

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|persona-select|info|base=backend-developer;spec=backend/java.md;debug=debug/jvm.md" >> "$LOG_FILE"
```

- `base` — the base role (`PERSONA_BASE` file name without `.md`).
- `spec` — `PERSONA_SPECIALIZER` relative to `personas/specializers/`, or `none`.
- `debug` — `PERSONA_DEBUG_SPECIALIZER` relative to `personas/specializers/`; `debugger` when on with no stack; `none` when off.

Verify then logs `META|qa-supporting|info|checks=<S>;criterion_fails=<F>;observations=<O>`.

It is a `META` line on purpose: `detect-resume.sh` derives `IMPLEMENT_FROM` from the last `IMPLEMENT|<step>|done|` line, so an `IMPLEMENT|persona-select|done|` line would resume at an unknown step. `lib/tests/test-persona-injection.sh` pins that the line leaves `RESUME_STEP` and `IMPLEMENT_FROM` unchanged.

### Pre-fix proof entries (pre-fix-fails-gate)

`lib/pre-fix-fails.sh check` (ticket-implement Step 4b, bug tickets) writes one per repo: `META|pre-fix-fails|info|verdict=<proved|proved-weak|unproven|skipped> reason=<why> repo=… mode=… rc_before=… rc_after=… base=<sha12> copied=<n> report=… secs=… tests=…` (early exits carry fewer fields). META for the resume reason below; evidence only, never a gate-stop or verifier result.

### Run identity entries (Branch A, Commercial Evidence MVP)

Written by `lib/run-identity.sh`, the single writer for these three META keys — both
`lib/ticket-preamble.sh` (fleetd path) and `skills/ticket-auto/SKILL.md` (manual router)
call into it rather than each stamping their own.

**Run window**: a "run" is the span from one `META|run-id` line to the next `META|outcome`
line (or EOF, if the run hasn't ended yet). A pipeline log can hold more than one run —
a ticket re-dispatched after a hold gets a second one. An **open run** exists iff the log's
last `META|run-id` line is later (by line position — the log is append-only) than its last
`META|outcome` line; `run_identity_current` reads this, and `run_identity_stamp` (without
`--new`) is a no-op whenever it finds one already open, which is what makes fleetd's
per-phase preamble re-entry collapse to one `META|run-id` line per run.

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|run-id|info|{\"run_id\":\"CRE-123-2026-09-05T18:00:00Z-4821\",\"gen\":null,\"trigger\":\"manual\",\"pid\":4821}" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|version|info|{\"ticket_auto\":\"0.39.0\",\"fleet\":null,\"cc\":\"2.1.261 (Claude Code)\",\"model_default\":null}" >> "$LOG_FILE"
```

`META|run-id` fields: `run_id` (string, `{TID}-{ISO}-{pid}`), `gen` (integer|null, from
`FLEET_GENERATION`, null until fleet-controller sets it), `trigger` (`fleetd`|`manual`, from
`FLEET_WORKER_PID` or `TICKET_RUN_TRIGGER=fleetd`), `pid` (integer).

`META|version` is written alongside `run-id` in the same `run_identity_stamp` call, one line
per run: `ticket_auto` (this plugin's `plugin.json` version), `fleet` (`FLEET_VERSION`, null
until fleet-controller sets it), `cc` (`CLAUDE_CODE_VERSION` or `claude --version`),
`model_default` (`ANTHROPIC_MODEL`). Every field resolves to `null` independently when its
source is unavailable — same precedent as `META|model`'s `unknown` fallback — so one missing
source never blocks the write of the other three or of the line itself.

#### `skills` and `skills_unresolved` — prompt fingerprints

The same line also carries a fingerprint of the **prompt material each spawnable skill
actually ran on**, because a plugin version is far coarser than a skill edit: dozens of
`SKILL.md` revisions ship under one `ticket_auto` version, and a retro window mixes them all.

```json
{"ticket_auto":"0.42.0","fleet":null,"cc":"2.1.261 (Claude Code)","model_default":null,
 "skills":{"ticket-implement":{"sha256":"274ea65f…","manifest_n":6},
           "ticket-verify":{"sha256":"unresolved","manifest_n":8,
                            "missing":["lib:skill-preamble-auto.md"]}},
 "skills_unresolved":1}
```

- `skills` — one entry per fingerprinted skill: `sha256` over that skill's manifest (path
  labels plus raw file bytes, in manifest order) and every dispatch-table `spawn` block naming
  it; `manifest_n` is the declared manifest length. A `missing` array appears only when the
  fingerprint could not be computed.
- `skills_unresolved` — how many entries have `sha256: "unresolved"`.

The manifests live in `skills/ticket-flow/dispatch-table.json`'s top-level `prompt_manifests`;
`hooks/skill-fingerprint.sh` computes the hashes once at `SessionStart` into
`~/.claude/skills/lib/skill-fingerprints.json`, and `lib/skill-version.sh` reads them fail-open.
An unresolvable fingerprint is reported as the literal string `"unresolved"` rather than a hash
over the readable subset — two genuinely different programs must never collide under one id.
A missing artifact degrades the field to `{}` / `0`, never the line.

Because `lib/run-summary.sh` copies the whole `META|version` object into the `run` record's
`versions` field, grouping outcomes by skill revision is a query, not new instrumentation:

```bash
jq -s '[.[] | select(.kind == "run")]
       | group_by(.versions.skills["ticket-implement"].sha256)
       | map({sha: .[0].versions.skills["ticket-implement"].sha256, n: length})' logs/runs.jsonl
```

**Limits of this attribution — all of them load-bearing when reading the numbers:**

- **Cross-plugin skills are not fingerprinted.** A skill rooted in another plugin's
  `CLAUDE_PLUGIN_ROOT` is unresolvable from ours. A change there does not move the fingerprint.
- **The fingerprint is session-scoped.** It is computed once at `SessionStart`, so a plugin
  upgrade mid-session stamps subsequent runs with the *previous* value until the next session.
  `generated_at` and `plugin_version` in the artifact make the skew inspectable after the fact.
- **Router and fleetd workers are separate sessions.** Each regenerates the artifact, so a
  staggered upgrade can briefly leave them on different values. A single run is never
  internally inconsistent — its stamp is written once by the process that owns it.
- **Files that execute without entering the prompt are out of scope.** `flow.sh`,
  `linear-api.sh`, `hb-wrap.sh` and friends change behaviour without moving any fingerprint;
  they are attributed by `ticket_auto` (the plugin version), which this line already carries.
- **A stale `~/.claude/skills/` copy is faithfully hashed.** `lib:` and `home:` labels resolve
  against the destination the agent actually reads by absolute path, not the plugin cache. That
  is deliberate — hashing the source would name material that did not run — but it means a
  fingerprint can legitimately differ from what the repo contains.
- **Cohorts are observational, not controlled.** Task mix drifts, models change underneath, and
  nothing is randomised. A difference between two fingerprint cohorts is *associated with* a
  revision, never *caused by* it, and any reporting surface must carry `n` and a time window.

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|ticket-meta|info|{\"createdAt\":\"2026-09-01T00:00:00Z\",\"startedAt\":null,\"estimate\":3,\"priority\":2,\"type\":\"bug\",\"planned\":true,\"labels\":[\"bug\",\"planned\"]}" >> "$LOG_FILE"
```

`META|ticket-meta` is ticket-scoped, not run-scoped: written once ever per ticket (guarded by
`grep -q '|META|ticket-meta|'`), since `createdAt`/`estimate`/`priority`/labels don't change
run to run. Requires `LINEAR_API_KEY`; no-ops silently without it, and fails soft on any
Linear error (never blocks the caller). `type` is the first ticket label matching a known
type in `lib/template-select.sh`, or `null` if none match.

All three are additive — schema version stays **1**. A log predating this change has no
`META|run-id` line; `pipeline-postmortem.sh`'s run_id derivation falls back to its prior
"ticket ID + log's first line ISO" behavior in that case.

#### `TICKET_RUN_ID` handoff and `trace-context` entries (langfuse-evidence-layer)

fleetd mints (or reuses an open run's) run identifier *before* it spawns a worker, because the
spawn environment and every trace identifier derived from run identity have to exist before the
worker's own preamble would otherwise mint one (`fleetd/supervisor.py`'s `_open_run_id`). It
hands that value down as the `TICKET_RUN_ID` env var; `run_identity_stamp` adopts it when opening
a new run — the exact `{TID}-{ISO}-{pid}` shape above, so a conforming value passes validation
and an empty or malformed one is refused, never propagated (the pipeline mints its own instead,
exactly as it does today when `TICKET_RUN_ID` is unset).

```bash
# propagation off (default) — a pure identity record, no trace_id/span_id
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|trace-context|info|{\"run_id\":\"CRE-123-2026-09-05T18:00:00Z-4821\",\"session_id\":\"3f9c…\",\"gen\":2,\"phase\":\"IMPLEMENT\",\"propagate\":false}" >> "$LOG_FILE"
# propagation on (FLEET_TRACE_PROPAGATE_ENABLE=true) — carries the derived pair too
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|trace-context|info|{\"run_id\":\"CRE-123-2026-09-05T18:00:00Z-4821\",\"session_id\":\"3f9c…\",\"gen\":2,\"phase\":\"IMPLEMENT\",\"propagate\":true,\"trace_id\":\"a1b2…\",\"span_id\":\"c3d4…\"}" >> "$LOG_FILE"
```

Written by fleetd (`Supervisor.spawn_phase_worker`) at spawn time for a phase-level worker,
carrying facts already known at that moment: the run id, the worker's own runtime session id
(the cheapest navigable link from a phase span to the agent runtime's own trace — see the OTel
exporter's `worker_session_id` metadata below), the generation, and the phase. `trace_id`/`span_id`
(trace-context-propagation) are added only when `FLEET_TRACE_PROPAGATE_ENABLE` is true **and** the
run id was already known at spawn time — derived deterministically from `(run_id, phase,
generation)` by `fleetd/otel.py`'s `derive_trace_context`, the same function the exporter itself
calls when adopting the recorded context (one implementation, two callers, TP1). With the flag off
this is a pure identity record with those two fields absent and `propagate: false`. Respects the
log's "nothing after outcome" rule (rule 6 below) — a race where the phase's own outcome landed
first skips the write rather than violating it. Best-effort throughout: a failure to read, guard,
derive, or write costs one line of trace addressability, never the spawn that already happened.

### pr-created, cache-tokens, complexity (Branch B, Commercial Evidence MVP)

Three additive META lines feed `lib/run-summary.sh`'s `run` event (see
"runs.jsonl" below).

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|pr-created|info|{\"pr\":42,\"url\":\"https://github.com/acme/repo/pull/42\",\"repo\":\"acme/repo\"}" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|cache-tokens|info|VERIFY:8/2" >> "$LOG_FILE"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|complexity|info|simple" >> "$LOG_FILE"
```

`pr-created` has one writer, `lib/pr-evidence.sh`'s `record_pr_created`, called by
`skills/ticket-verify/SKILL.md` (both the new-PR and existing-PR code paths, once per PR
per run) and by `lib/epic-branch.sh` for epic integration PRs (`"epic":true`, only when
`$LOG_FILE` is set). Fields: `pr` (integer), `url` (string), `repo` (`OWNER/REPO`), plus
`"backfill":true` on a record written by `pr_evidence_backfill`. `pipeline-finalize.sh`
runs that backfill just before `META|outcome`, and only when the run's window has no
`pr-created` record at all. A candidate (a GitHub PR URL on a VERIFY or PR-REVIEW line, or a
bare `checkout-pr` number) is recorded only when its repo is one of the ticket's worktree
remotes and `gh pr view` reports the ticket branch as its head. Anything unverifiable gets a
`META|pr-evidence|warn|` line instead, because agents link related PRs in free text there.
Readers prefer a non-backfill record whenever one exists (GitHub #525 — an agent that paraphrased the capture step left only an improvised
`VERIFY|pr-open|done|<url>` line, so merge-poll had no repo and recorded `unknown-repo`).
`pr-created` is preferred over the older `PR-REVIEW|checkout-pr|done|<N>` line (number
only, no URL/repo) wherever both exist in a run's window.

`cache-tokens` is written by `hooks/token-tracker.sh` alongside (never
instead of) the existing `META|tokens` line, as `${PHASE}:${CACHE_READ}/${CACHE_CREATE}`.
It is a separate grammar rather than a fourth `META|tokens` field because
four existing consumers (`supervisor.py`, `otel.py`, `dashboard.py`, dexter's
`logparse.py`) parse `META|tokens`'s payload by splitting every slash field —
adding one would silently corrupt all four.

`complexity` is written once per ticket by `lib/gate-check.sh`'s `_gate_entry`
(guarded by a grep for its own prior output, same pattern as
`META|ticket-meta`), present on both the standard gate route and the
planned-ticket fast-path — both flow through `_gate_entry`, so one guarded
write site covers both.

All three are additive — schema version stays **1**.

### complexity-axes, gate reconcile results (human-cost-evidence)

No gate reads these; hold messages name the axes. `META|complexity-axes|info|{"class","sweep","blast","axes":[{"name","weight"}],"source"}`
follows `META|complexity`, once per ticket; `source` is `sweep`, `blast-escalation`,
`fast-path-keyword`, `planner-strategy` or `unknown`. `gate-reconcile-finish.sh` logs
`GATE|reconcile|info|amended #N` when it appends to the plan, and
`GATE|reconcile|done|clean — answers recorded` for a clean pass that recorded answers.

### pr-review-severity, review-notes (review-finding-rule)

Evidence only; nothing routes on them. `pr-review-comment.sh verdict --log-file` writes, once per review,
`META|pr-review-severity|info|{"rule":2,"threshold","met","total","gaps","notes","rows":[{"n","status","agent","effective"}]}`:
`rows` holds the rows that are not `✅`, `status` is `partial` or `missing`, `agent` is the reviewer's
severity (`none`, `invalid` or one of the four words) and `effective` is the one bash used. No row
text. `META|review-notes|warn|notes.md not updated` means `review-notes.sh write` failed; the
review went on.

### Environment tickets (environment-branches)

`lib/env-tickets.sh` writes `META|env-tickets|done|<owner/repo>#<n> <repo>:<branch>=<TID>|skipped,...` once per merged pull request into a work branch, `skip|...` (note `Applies: no`, another base, two-user control) and `fail|<repo>:<branch> attempt=<k>/3|final: <why>`; after `META|outcome` they go to `runs.jsonl` (`kind:"env-tickets"`). An environment ticket logs `env=<branch>` in `META|branch-context` and `IMPLEMENT|env-carry|done|<repo> picked=<n> skipped=<m>` (`env-carry.sh`).

### runs.jsonl — post-outcome evidence channel (Branch B, Commercial Evidence MVP)

`META|outcome` stays the pipeline log's contractual last line (both terminal
classifiers — `supervisor.py`'s `_log_reached_terminal` and
`fleet-reconcile.sh`'s `fleet_ticket_terminal_state` — read only the log's
last line). Every fact that only becomes knowable **after** outcome — merge
truth, human approval, cost (Branch C) — is recorded instead in
`logs/runs.jsonl`, an append-only, `flock`-guarded file living beside the
pipeline logs. Nothing in this capability ever appends to the pipeline log
past `META|outcome`.

Five event kinds, one writer each, folded by consumers on `tid`/`run_id`:

```bash
# run — lib/run-summary.sh's run_summary_json, appended once per run by
# lib/pipeline-finalize.sh's post-outcome sequence (idempotent: guarded on
# an existing run event for this run_id).
{"kind":"run","tid":"CRE-40","run_id":"CRE-40-2026-09-05T18:00:00Z-4821","gen":null,"trigger":"manual","versions":{"ticket_auto":"0.41.0","fleet":null,"cc":"2.1.261","model_default":null},"models":["claude-sonnet-4"],"complexity":"simple","type":"bug","planned":false,"estimate":null,"autonomy":"auto","ticket_created_at":"2026-09-01T00:00:00Z","started_at":"2026-09-05T18:00:00Z","ended_at":"2026-09-05T18:10:00Z","outcome":"completed: STEP_6","exit_code":0,"gate_held_at":null,"resumed_after_hold_ms":null,"verify_attempts":1,"review_iterations":0,"review_notes":0,"review_rule":2,"fix_rounds":0,"reconcile_cycles":0,"readiness_stops":0,"gate_stops":[],"pr":{"pr":42,"url":"https://github.com/acme/repo/pull/42","repo":"acme/repo"},"merge_decision":"merged","tokens":{"in":1000,"out":500,"cache":100,"cache_read":80,"cache_write":20},"phase_elapsed_ms":{"VERIFY":5000},"human_hold_requested":false,"human_hold_parse_status":null,"dor_quality_score":72,"observed_at":"2026-09-05T18:10:01Z"}

# merge — lib/merge-poll.sh, the single merge-truth implementation. One or
# more per PR as state changes (open → merged/closed/stale/unknown-repo).
{"kind":"merge","tid":"CRE-40","pr":42,"repo":"acme/repo","state":"merged","merged_at":"2026-09-05T18:20:00Z","merge_sha":"abc123","base":"develop","merged_by":"jane","observed_at":"2026-09-05T18:20:05Z"}

# human — lib/pipeline-finalize.sh, once per run when the manifest holds an
# approval (approved_plan, else last_approval) or LINEAR_API_KEY is set.
# human_actions/comment_words: null without a key or on a failed fetch.
{"kind":"human","tid":"CRE-40","run_id":"CRE-40-2026-09-05T18:00:00Z-4821","approved_by":"Jane","approved_at":"2026-09-05T17:55:00Z","approval_provenance":"human","approval_state":"cleared","human_actions":2,"comment_words":37,"observed_at":"2026-09-05T18:10:01Z"}

# env-tickets — lib/env-tickets.sh: {kind, tid, line: "META|env-tickets|…", at}.

# cost — Branch C (fleet-controller), not written by this branch.
```

`run_summary_window LOG_FILE` (the lines from the last `META|run-id` to EOF)
scopes per-run counters (`verify_attempts`, `review_iterations`, `fix_rounds`,
`reconcile_cycles`, `readiness_stops`) to the current run — a held-then-resumed
ticket has two runs in one log, and a naive whole-log grep would double-count
the held run's attempts into the resumed run's. Most counters use `detect-resume.sh`'s
exact grep patterns, copied rather than sourced (that script has zombie-synthesis side
effects wrong to trigger from a post-outcome summarizer). `readiness_stops` instead
mirrors `exit-path.sh`'s `readiness` failure-class match: a `META|gate-stop|fail|`
line naming `TICKET_NOT_READY`/`PLANNED_BODY_INCOMPLETE`/`CRITIQUE_BLOCKED`, or a
`GATE|gate|fail|held: plan missing` entry-gate hold line (readiness-as-evidence,
dor-readiness-gate-foundation §9).

`review_notes` and `review_rule` come from the run's last `META|pr-review-severity` line (`0` and
`null` without one). `review_rule: 2` marks a run reviewed under the severity rule: minor findings
no longer cause a round, so `review_iterations` is lower than before for the same code.

`pipeline-finalize.sh`'s post-outcome sequence runs strictly after
`META|outcome` is on disk: (1) append the `run` event, guarded so a retried
finalize call never duplicates it; (2) if `run.pr` is present, a one-shot
`merge_poll_sweep` under `timeout 20`; (3) append the `human` event (see
above). Every step is wrapped `|| true` and never alters the
caller's exit code or touches the pipeline log.

`merge-poll.sh`'s candidate selection re-polls no more than once per
`MERGE_POLL_MIN_INTERVAL_SECS` (default 600) and marks a PR `state:"stale"`
once its run is older than `MERGE_POLL_MAX_AGE_DAYS` (default 14) with no
terminal state yet — converting "we stopped checking" into an honest event
instead of silence. A `pr` with no resolvable `repo` gets `state:"unknown-repo"`
exactly once, never retried. `base` (the PR's `baseRefName`, null when `gh`
reports none or on events written before the field existed) is additive, as
is `merged_by` (gh's `mergedBy.login`; evidence, not proof a person merged).

**Merge events gate dependents (GitHub #412).** `manifest-read.sh`'s
`ticket_pipeline_merge_state` — behind `ticket_pipeline_terminal_done`, the one
check fleet dispatch's blocked-by resolution, `detect_blocked_by` and
`epic_branch_children_done` all use — treats a `completed:*` run whose log names
a PR (`META|pr-created`, else `PR-REVIEW|checkout-pr`) as finished only once that
PR is merged: a `merge` event here with `state:"merged"` (and, when both sides
are known, `base` equal to the log's recorded `branch-context` `base=`), or —
when `gh` observed nothing decisive — the log's own `PR-REVIEW|merge-decision|done|merged`
or a human `META|manual-merge`/`META|pr-merged` line after the PR reference. An
`open` or `closed` observation, or no usable evidence at all (`stale`,
`unknown-repo`, no events), keeps dependents blocked. A completed run with no
PR is finished, as before. A `run` event's `pr` falls back to the whole log
when its window names none and borrows `repo` from an earlier `pr-created`.
With two or more repositories, the latest PR of each must be merged and a merge
line must name `o/r#N`; `META|manual-merge|info|not-needed o/r#N` skips one.

`human_hold_requested`/`human_hold_parse_status` (human-hold-protocol task 8.1) are
scoped to the same run window as the counters above: `true`/`"ok"` when the run's own
window carries a valid `META|human-hold` record, `true`/`"invalid"` for a malformed
one, `false`/`null` when the run never emitted one — the overwhelmingly common case.
Nothing else in the pipeline consumes this field; it exists to answer one question
before any further consumer is built on it — how often is `=== HUMAN_HOLD ===` ever
actually emitted (task 8.2) — because emission depends on an agent following a
preamble instruction and no bash gate can observe compliance, the same reason
`phase-result`'s own emission rate had to be measured rather than assumed.

`dor_quality_score` (dor-quality-score, task 10.3) is the ticket manifest's `ready.score` at the
moment `run_summary_json` ran — a number (0-100), or `null` when the manifest carries no cached
score (no readiness scan has run, or the ticket predates dor-quality-score). It is read once from
the manifest, never derived from the pipeline log, and is scoped to the whole ticket rather than
the current run window (a manifest's readiness verdict is not per-run). It exists purely for later
correlation — e.g. does a low `dor_quality_score` at dispatch time predict a higher
`verify_attempts`/`review_iterations`/`failure_class` — never as an input to any gate or dispatch
decision; nothing in `run-summary.sh`, `fleet-dispatch.sh`, or `fleet-notify.sh` branches on it. See
[docs/dor-readiness.md](docs/dor-readiness.md).

No schema change: `runs.jsonl` is created on first append, is independent of
the pipeline log's own schema version, and this section is purely additive.

### Phase-inspector entries (Phase 1 RLVR)

Written by bash (DET-SU-1): after IMPLEMENT, VERIFY and PR-REVIEW, `router-step.sh inspector` runs `inspect_verifiers` (`lib/inspect-verifiers.sh`) over the phase's `META|verifier-result` entries and appends the verdict with `"source":"bash"` (skipped when identical to the log's last line). The `guidance-extractor-agent` only classifies its patterns. `router-step.sh inspector-done` recomputes that verdict (never trusting `source`); if the phase's last line is missing or differs in `verdict`/`signals`, bash re-appends it with `agent_overridden:true`, so the last line is bash's. Advisory only — never gates the pipeline.

JSON fields:
- `phase` (string): pipeline phase being inspected — IMPLEMENT, VERIFY, or PR-REVIEW
- `verdict` (string): overall inspection verdict — PASS (0 patterns), WARN (≥1 WARN pattern, 0 FAIL), FAIL (≥1 FAIL pattern)
- `signals` (integer): count of detected defect patterns
- `detail` (string): human-readable summary, ≤ 200 characters
- `verifiers_consulted` (array of strings): verifier IDs read for this inspection
- `patterns` (array of objects): detected patterns, each with `pattern` (identifier), `severity` (warn/fail), `evidence` (specific citation)
- `source` (string): `bash` on library-written verdicts

Detection patterns (Phase 1, all WARN severity; the rules are `inspect_verifiers`'):
1. `flaky_tests` — one verifier both PASS and FAIL in one phase
2. `missing_requirement` — a review verifier PASS while a critique/audit verifier is WARN or FAIL
3. `trivial_pass` — a PASS with criteria_total == 1 (0 is outcome-scored; `gate_check` and `return_completeness` excluded)
4. `verdict_disagreement` — a PASS and a FAIL or BLOCK, only when `flaky_tests` did not fire
5. `incomplete_implementation` — PASS verifier + RETURN_INCOMPLETE gate-warn (IMPLEMENT inspection only — the gate-warn is attributed to the phase that writes it, not to the VERIFY / PR-REVIEW windows that span it)

**MSG parsing rule**: use awk-join (`awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}'`), never `cut -f5`. JSON payloads contain `|` characters.

**Advisory-only semantics**: phase-inspector verdicts are observational. They do not gate pipeline decisions. The router's retry/advance decisions use the phase agent's VERDICT, not the inspector verdict. Phase 2 (Guidance Store) may add optional gate integration after patterns are validated.

**Skip entries**: when no verifier-result entries exist for a phase (e.g., Phase 0 not yet shipped), `phase-inspector.sh` writes a skip entry with `verdict: "WARN"`, `signals: 0`, `verifiers_consulted: []`, and skips agent spawn — zero token burn on empty phases.

**Consumers**: Phase 2 Guidance Store (accumulate and classify), Phase 3 Post-Mortem (cross-run pattern analysis), Phase 4 Reward Shaping (prompt adjustment).

### Claim-verifier entries (ticket-appraise Step 3.5)

One entry per claim re-checked by the Step 3.5c claim check — negative-existential
assertions in `## Initial Investigation`/`## Blast Radius`, and `[agent-resolvable]` open
questions being closed inline. `MSG` carries the verdict and claim text (kept under 60 chars
where possible; longer claims are truncated — the full text and evidence live in notes.md, not
the log):

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|claim-verify|info|Claim 1: REFUTED — nothing reads JAVA_OPTS" >> "$LOG_FILE"
```

The step's overall result is a normal `META|gate-result` entry (see above), not a new gate-stop
code — a REFUTED verdict is a self-correcting loop within appraise (fix notes.md, re-verify),
not a structural failure requiring human intervention:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|gate-result|pass|claim-verify: 3 confirmed, 0 refuted, 1 unverifiable" >> "$LOG_FILE"
```

### Post-mortem entries (Phase 3 RLVR)

Written by `pipeline-postmortem.sh` at the end of every pipeline run (via the router's EXIT trap or fleet-controller's kill path). Provides end-of-run analysis: signal counts, exit path derivation, filed issue counts, and mislabeled-outcome detection.

```bash
# "started" marker — written before any analysis begins (idempotency anchor)
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|postmortem|info|{\"run_id\":\"CRE-123-2026-08-08T10:00:00Z\",\"status\":\"started\",\"exit_code\":1}" >> "$LOG_FILE"

# Summary entry — written after analysis completes
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|postmortem|info|{\"run_id\":\"CRE-123-2026-08-08T10:00:00Z\",\"status\":\"completed\",\"exit_path\":\"gate-stop:EXEC_NO_ARTIFACT\",\"signals\":1,\"filed\":0,\"skipped_known\":0,\"deferred_summary\":1,\"mislabeled_outcome\":\"false\"}" >> "$LOG_FILE"
```

**Status values**: `started` (analysis in progress), `completed` (analysis finished), `clean` (no signals found, no filing needed), `skipped` (gh unavailable, analysis skipped).

**Warn entries**: `skipped: gh unavailable` — written when `gh` CLI is not installed or not authenticated.

**Consumers**: fleet-dashboard.sh (AUTO-RETRO column), fleet-feedback.sh (mislabel detection), Phase 4 reward shaping.

**Fleet-kill ordering**: On fleet-killed pipelines, `META|postmortem` entries MAY appear after `META|outcome`. This is a sanctioned exception to rule 1: fleet-intervene.sh owns the outcome write on kill paths (outcome must be written by the kill path, not the postmortem script), and postmortem runs as a deferred epilogue.

### Planned/unplanned asymmetry

Confidence-weighted verdict processing applies only to planned tickets. Consumers of `META|verifier-result` SHALL check for `META|from-planned|info|true` before applying confidence weighting. Unplanned tickets get the verdict but not confidence-weighted treatment.

### Phase-result entries (rlvr-phase-result-contract)

A loop-bearing phase agent's own claimed verdict, made machine-readable. Written by
`lib/phase-result-parse.sh`, which parses the terminal `=== PHASE_RESULT ===` block from
the agent's captured return (`./logs/{TID}-{phase}-agent.log`). The MSG is a JSON object:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|phase-result|info|{\"schema_version\":1,\"phase\":\"VERIFY\",\"verifier\":\"playwright_uat\",\"claimed_verdict\":\"PASS\",\"criteria_met\":3,\"criteria_total\":3,\"attempt\":1,\"evidence\":\"exercised AC1-AC3\",\"unaddressed\":\"\",\"extra\":{},\"parse_status\":\"ok\",\"parse_error\":\"\"}" >> "$LOG_FILE"
```

JSON fields: `schema_version` (integer), `phase` (`IMPLEMENT`|`VERIFY`|`PR-REVIEW`),
`verifier` (one of the 14 established verifier ids), `claimed_verdict`
(`PASS`|`FAIL`|`WARN`|`BLOCK`|`UNKNOWN`), `criteria_met`, `criteria_total`, `attempt`
(integers), `evidence`, `unaddressed` (strings), `extra` (object of unknown keys the
emitter supplied), `parse_status` (`ok`|`invalid`|`absent`), `parse_error` (string).

The full field set, enums and worked examples are in
[docs/phase-result-schema.md](docs/phase-result-schema.md).

Emitted only for the three loop-bearing phases — the phases whose outcome is otherwise
recoverable only by reading agent prose. `APPRAISE`, `EXEC` and `GATE` already publish
their outcome via `META|gate-result` and `META|artifact`; `MAINTENANCE` returns its own
`PRESCAN_RESULT`.

`phase` is always populated, including on a rejected record, so a consumer can attribute
every entry with `jq` alone and never by position. A retried phase writes one entry per
attempt, each carrying its own `attempt`.

**MSG parsing rule**: join fields 5+ with awk (`awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}'`), NEVER `cut -f5` — JSON payloads contain `|`.

**Observe-only**: nothing routes on this channel today. The router continues to route on
its `RESULT=done|fail` and `VERDICT=` tokens. Emission rate must be measured in real runs
before any consumer reads it.

#### UNKNOWN fallback rule

Emission depends on an agent following a prompt instruction, and **no deterministic check
can observe whether an LLM followed an instruction**. An absent block, a malformed block,
or a `claimed_verdict` of `UNKNOWN` therefore means *absence of information* — never
failure, and never success.

A consumer that routes on phase results SHALL, on an absent or `UNKNOWN` claim, fall back
to the whole-run classification produced by `fleet_ticket_terminal_state`
(`fleet-controller/lib/fleet-reconcile.sh`) and proceed exactly as it does today. It
SHALL NOT synthesize a verdict, infer one from adjacent log lines, or read a missing
claim as either outcome.

Per-phase data is an enhancement over whole-run data, never a replacement that fails
closed. This rule is written down before any consumer exists so it is not decided under
pressure when the first one is.

### phase-result coexistence

`META|phase-result` is the agent's **claim**. `META|verifier-result` is a **verified**
result. They may coexist in the same log and SHALL NOT be double-counted: a consumer
computing verifier statistics SHALL read only `META|verifier-result`, and a consumer
computing per-phase routing signals SHALL read only `META|phase-result`.

The claim is deliberately never written through `write_verifier_result`. A claimed-PASS
sitting beside a verified-FAIL in the verifier array would trip detection pattern #1
(`flaky_tests`) and #4 (`verdict_disagreement`), inventing signals that do not exist. All
five verifier detection patterns are unaffected by this channel.

`META|phase-result` and `META|gate-warn|RETURN_INCOMPLETE` may likewise coexist — the
first is what the agent said, the second is what the artifact shows. Same rule: read one,
not both.

### Claim-delta entries (rlvr-verdict-recompute)

`META|phase-result` is the agent's claim. This channel is bash's independent
check of it — never a source of truth on its own, and never routed on in this
increment. Written by `lib/verdict-recompute.sh`, immediately after
`phase-result-parse.sh` at the same insertion point, VERIFY only. The MSG is a
JSON object:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|claim-delta|info|{\"phase\":\"VERIFY\",\"claimed_verdict\":\"PASS\",\"claimed_met\":3,\"claimed_total\":3,\"verified_verdict\":\"FAIL\",\"verified_met\":2,\"criteria_total\":3,\"delta\":1,\"direction\":\"optimistic\",\"evidence\":\"/path/to/verify-session.md\",\"evidence_state\":\"fresh\",\"attempt\":1}" >> "$LOG_FILE"
```

JSON fields: `phase` (`VERIFY` — the only phase implemented; IMPLEMENT and
PR-REVIEW recompute rules are deferred), `claimed_verdict`/`claimed_met`/
`claimed_total` (read from the phase's own `META|phase-result` claim, verbatim
— `claimed_verdict` includes `UNKNOWN`), `verified_verdict` (`PASS`|`FAIL`,
recomputed from `verify-session.md`'s `## Step trace` checkbox counts —
never from the claim), `verified_met`, `criteria_total` (the verified total),
`delta` (`claimed_met - verified_met`), `direction` (`aligned`|`optimistic`|
`pessimistic`|`unknown` — see below), `evidence` (the evidence file's path),
`evidence_state` (`fresh`|`fresh-unverified-phase-start`|`stale`|`missing`),
`attempt` (integer, carried from the claim).

**The verified verdict never trusts the claim.** `verify-session.md` must
exist and have a modification time later than the phase's own
`|VERIFY|verify|waiting|` bracket-open line, or `verified_met` is `0` and
`evidence_state` records why: `missing` (no file at all) or `stale` (the file
predates this attempt's bracket — left over from an earlier one).
`fresh-unverified-phase-start` is a third, honest middle state: the file is
present and its checkboxes are counted, but no pipeline log was available to
prove its mtime postdates this attempt (a standalone invocation with no
`--log-file`) — the count is used, but the freshness guarantee it normally
carries is not.

**`direction`**: `optimistic` when the claim exceeds the verified result,
`pessimistic` when the claim falls short, `aligned` when they match, and
`unknown` when the claim itself was `UNKNOWN` (no comparison is meaningful —
the entry still records the verified side).

**Observe-only, like `phase-result`**: nothing routes on this channel, no
gate-stop is emitted (`RETURN_CONTRACT_MISMATCH`/`CLAIM_DRIFT` do not exist
yet), and a recompute failure cannot halt a run. `direction`'s real-run
distribution must be reviewed before any consumer is proposed — see
`rlvr-verdict-recompute`'s deferred telemetry-review task.

### RETURN_INCOMPLETE coexistence

`META|gate-warn|RETURN_INCOMPLETE` and `META|verifier-result` may coexist in the same log. Downstream consumers SHALL read only the verifier-result line, never both, to avoid double-counting.

### Human-hold entries (human-hold-protocol)

An agent's request for human input, made durable and detectable instead of a silent
clean exit — `AskUserQuestion` is absent from the `claude -p` tool list, so prose plus
exit was previously the only channel a headless worker had. Written by
`lib/human-hold-parse.sh`, which parses the terminal `=== HUMAN_HOLD ===` block from
the agent's captured return. The MSG is a JSON object:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|human-hold|waiting|{\"schema_version\":1,\"phase\":\"APPRAISE\",\"reason\":\"SCOPE_UNDEFINED\",\"blocks\":\"notes.md#AC-2\",\"supersedes\":\"\",\"questions\":[{\"id\":1,\"text\":\"which archive?\"}],\"parse_status\":\"ok\",\"parse_error\":\"\"}" >> "$LOG_FILE"
```

JSON fields: `schema_version` (integer), `phase` (any pipeline phase — not restricted
to the loop-bearing three `phase-result` covers), `reason` (one of six closed values,
see [docs/human-hold-schema.md](docs/human-hold-schema.md)), `blocks` (the artifact
path plus section/AC id the answer would change — mandatory, the structural
park-versus-assume test), `supersedes` (the prior `hold_id`, when re-holding after a
partial answer), `questions` (array of `{id, text}`, `text` already secret-redacted),
`parse_status` (`ok`|`invalid`|`absent`), `parse_error` (string).

The full field set, enums and worked examples are in
[docs/human-hold-schema.md](docs/human-hold-schema.md).

**Status is `waiting`, not `info`** — unlike `phase-result`, this line names a state
the ticket is now in, not a claim about work already done.

**No block at all writes nothing.** Unlike `phase-result`'s `UNKNOWN`-on-absent
convention, "no hold requested" is the overwhelmingly common case and is a non-event:
`human-hold-parse.sh` writes nothing to the log when the agent's return carries no
`=== HUMAN_HOLD ===` block at all. An `invalid` record (a block was present but failed
the contract) IS still written — a swallowed ask is the defect this channel exists to
fix.

**The record never carries a `hold_id`.** The agent never has one to give —
`store.mint_hold_id` (fleetd, `fleet-controller/fleetd/store.py`) is the only minter,
and this parser never opens the fleet state store. This is what makes an `invalid`
record structurally unreleasable: there is nothing in it a release predicate could
match against.

`META|human-hold-released|info|<hold_id>` marks a release: `pipeline-finalize.sh` and
fleetd read a valid `human-hold` record with no later marker as unreleased. fleetd
writes it after the store release, then the `human-hold-released` event (`hold_id`,
key `<tid>:human-hold-released:<hold_id>`, else `…:block:<line hash>`). A retired or
`answered` (STEP_6) marker has no event.

### Assumption entries

`META|assumption|info|<what was assumed>` — the park-versus-assume rule's other
branch. When an agent's `BLOCKS` for a would-be human-hold names no real artifact
section (see `docs/human-hold-schema.md`), the preamble instructs it to record the
assumption it is making here and continue, rather than park. Free-text MSG, no JSON
envelope — this is a note for a human reader, not a machine contract.

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|assumption|info|No archived-record guidance in the ticket; assuming archived records are excluded from the export, per the existing 'active records only' default elsewhere in this service." >> "$LOG_FILE"
```

`META|assumption|warn|demoted <key>: <reason>` — one line per `[agent-assumed]` Open
Questions item that `lib/assumed-question.sh check --log-demoted` demotes
(agent-assumed-questions D4), written once per key and reason. `<key>` is 12 hex,
`<reason>` one of `shape`, `unreadable`, `source`, `quote-short`, `denied-topic`,
`ac-unknown`, `quote-not-found`, `ac-twice`, `late`, `over-cap`. A demoted item counts
as an open question.

`META|assumption|info|<key> ac=<n or -> source=<source>` — written once per valid
item by the entry gate pass in `auto` mode that records it (0.227.0), with the outbox
event `assumption-recorded` `{key, ac, source}` (idem `<tid>:assumption:<key>`). Readers
tell this shape from the free-text note above by its first word: 12 hex.

### ADR-gate entries (adr-governance-gate)

Every invocation of the reusable ADR gate (`skills/adr-gate/references/gate.md`, any phase, via
preamble § 8), regardless of verdict. Written by
`lib/adr-gate-parse.sh`, which self-parses the gate's own `=== ADR_GATE_RESULT ===`
block at the end of the gate's own run — this makes park rate measurable from the first
invocation, not only once a calling phase separately routes on the result. The MSG is a
JSON object:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|adr-gate|info|{\"schema_version\":1,\"adr_required\":true,\"verdict\":\"CREATED_PROPOSED\",\"adr_id\":\"ADR-0012\",\"governing_adr\":\"\",\"conflict\":\"\",\"human_decision_required\":true,\"rationale\":\"No existing ADR addresses webhook retry strategy.\",\"parse_status\":\"ok\",\"parse_error\":\"\"}" >> "$LOG_FILE"
```

JSON fields: `schema_version` (integer), `adr_required` (boolean), `verdict` (one of the
five closed values, see [docs/adr-gate-schema.md](docs/adr-gate-schema.md)), `adr_id`
(may be empty — `NOT_ARCHITECTURAL` carries none), `governing_adr` (`GOVERNED` only),
`conflict` (`CONFLICT` only), `human_decision_required` (boolean — `true` only for
`CREATED_PROPOSED`/`SUPERSEDE_REQUIRED`), `rationale` (always populated),
`parse_status` (`ok`|`invalid`), `parse_error` (string).

**Status is `info`, not `waiting`** — the gate itself never parks anything; it returns a
verdict and the calling phase decides separately whether to emit a `human-hold` or a
`gate-stop` entry on the strength of that verdict (see below).

**A rejected result IS still logged**, with `parse_status: "invalid"` and no usable
`verdict` — a swallowed verdict would make park rate unmeasurable, the same reasoning
`human-hold`'s invalid-record handling above uses. Unlike `human-hold`, there is no
`absent` case: the gate is required to emit a result on every invocation, so a missing
block is a parser failure like any other malformed block, not a normal non-event.

The full field set, closed verdict set and routing contract are in
[docs/adr-gate-schema.md](docs/adr-gate-schema.md).

A `CREATED_PROPOSED`/`SUPERSEDE_REQUIRED` verdict is followed by an ordinary
`META|human-hold` entry (`REASON: ARCH_COMMITMENT`) from the calling phase — this
channel and `human-hold` are siblings, not a replacement for one another. A `CONFLICT`
verdict is followed by `META|gate-stop|fail|ADR_CONFLICT` (see Gate-stop codes below)
instead of a hold.

### Body-drift entries (planner-refinement-convergence)

```
2026-10-22T10:00:00Z|META|body-drift|info|conflict
```

Written by `refinement_carryover_drift_check` (`lib/refinement-carryover.sh`), which
ticket-appraise Step 2.1 runs on every appraisal, when `LOG_FILE` is set. It applies only
to a planned ticket whose cached readiness is `ready` and whose `planner/body.md`
exists. It hashes the Linear description and compares it against the baseline the planner
recorded (`planner/linear-baseline.sha`, `lib/body-baseline.sh`). `MSG` is the drift
class: `adopt` (Linear changed, `body.md` did not), `conflict` (both changed, differently)
or `local-ahead` (`body.md` changed, Linear did not). `clean` and `rebaseline` write
nothing. Neither does a skip (`not-planned`, `not-ready`, `no-body`, `read-failed`).

The line is **info only and never blocks**. The hold comes from the Open Question the same
call adds to notes.md:
`- [needs-human] Linear description differs from the body Refinement evaluated (<class>) — run `/ticket-planner resume <INIT> --refresh-bodies` or confirm the Linear text. (carry-over body-drift:<hash12>)`.
`<hash12>` is the first 12 hex characters of `body_baseline_hash` of the Linear text. One
answered (struck-through) question therefore stays answered for that text, and a later
edit raises a new question. Gate-reconcile holds on it like any other `[needs-human]` item.
ticket-auto never writes the baseline or `body.md`; the planner owns both.

### Semantic DoR entries (dor-semantic-evaluator)

Unlike `adr-gate-parse.sh`/`human-hold-parse.sh` above, `lib/dor-semantic-parse.sh`'s
`parse_dor_semantic` **writes no pipeline log line at all** — the parser has no
`--log-file` parameter and no log-write path. It is a pure function from a result file
to canonical JSON on stdout, exit-coded 0/1/2; the caller owns its own log grammar.

The only caller today is the planner's Refinement phase (`planner-refinement-phase`),
which is not a `ticket-auto-pipeline` phase and does not write into a ticket's
`{tid}-pipeline.log` at all — it logs to the planner's own state log
(`state-log-format.md`, `ticket-planner`) under `Refinement|...`/`META|refinement-*`
keys. A future ticket-auto-pipeline caller of this parser would need to write its own
`META|dor-semantic|...` line (or similar) explicitly; nothing does that today.

## Schema version header

Every new pipeline log begins with a schema declaration as its first line:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >> "$LOG_FILE"
```

`detect-resume.sh` reads this line. On explicit version mismatch it emits `RESUME_STEP: SCHEMA_MISMATCH` and aborts rather than guessing. On absence in a non-empty log that otherwise matches the `ISO|PHASE|STEP|STATUS|MSG` format, it applies v0 grace: appends `|META|schema|info|1` and `|META|migration|info|v0-grace-applied` and continues.

Current schema version: **1**

The only writer of this line is `flow.sh` (`skills/ticket-flow/flow.sh:108`), and
`detect-resume.sh`'s `CURRENT_SCHEMA_VERSION` matches it exactly — the drift
that used to exist here (the reader expecting `2` while nothing ever emitted
that value, so every real log fell through the v0/v1 grace path instead of
the exact-match branch) is resolved: `1` is canonical, and a version bump
must accompany a real format change, not a mismatched constant
(tracker-client-consolidation, design D4).

This version number is **distinct from** `lib/heartbeat.sh:19`'s schema
version, which belongs to the separate heartbeat log (`ISO|CATEGORY|EVENT|STATUS|MSG|DETAIL`,
see [Heartbeat log format](pipeline-heartbeat-format.md)) — the two logs are
different files with independent schemas, and their version numbers have no
relationship to each other. Bumping one is never a reason to bump the other.

## Gate-stop codes

When `ticket-auto` halts a pipeline for a structural reason (missing artifact, ambiguous state), it emits:

```bash
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|gate-stop|fail|<CODE>" >> "$LOG_FILE"
```

| Code | Meaning |
|------|---------|
| `EXEC_NO_ARTIFACT` | Exec phase produced no artifact file (Phase 2) |
| `ENV_REPO_REFUSED` | An environment ticket would change a repo other than its environment repo (`env-carry.sh repo-check`) |
| `ENV_CHERRY_PICK_CONFLICT` | `env-carry.sh apply`: a carried commit conflicts; aborted, a person resolves it |
| `ENV_CARRY_UNREADABLE` | `env-carry.sh apply`: no readable `env_carry` or no environment |
| `COMPLEXITY_ARTIFACT_MISMATCH` | Complexity label and artifact type disagree (Phase 2) |
| `CRITIQUE_NOT_RUN` | Check 2.5: `APPRAISE\|critique\|start` logged but notes.md has no `## Readiness Critique` (the critique died) |
| `LINEAR_FETCH_FAILED` | Entry-gate `get_issue` failed or returned an unparseable payload. Reached only after `GATE_FETCH_MAX_ATTEMPTS` (default 3) consecutive holds (see "Gate fetch-attempt entries"); earlier attempts hold. `_gate_reapprove` still gate-stops on the first failure, never conflated with `APPROVAL_REVOKED` |
| `APPROVAL_REVOKED` | The local manifest records no approval at re-approve time — approval was never granted, or was cleared by `re-claim` / `/ticket-reject` (tracker-approval-by-script; the Linear `approved` label is no longer read) |
| `REGRESSION_RISK_UNACKNOWLEDGED` | ticket-implement Step 1 (`regression-risk.sh check`, #771): no human `regression_ack` in the manifest for the notes.md Regression Risk section as it stands. Only a person clears it; in `auto` a readable risk is recorded instead |
| `PLAN_CHANGED_SINCE_APPROVAL` | A `held:` line, not a gate-stop: the plan is not the one a person approved (`lib/plan-binding.sh`) |
| `REMEDIATION_BRIEF_TRUNCATED` | REMEDIATION_BRIEF from verify exceeded length limit (Phase 2) |
| `PR_REVIEW_VERDICT_UNPARSEABLE` | PR review returned no parseable ✅/⚠️/❌ verdict line (Phase 2) |
| `ADVERSARIAL_BLOCKED` | Adversarial review found blocking issues in the implementation plan (Phase 2). Detail is `ADVERSARIAL_BLOCKED — round N — …`; the `EXEC\|adversarial-review\|done\|BLOCKED` line is written just before it. From round 3 on the reviewer also does an approach review (`lib/adversarial-rounds.sh`, #203) |
| `REPRO_NOT_CONFIRMED` | Reproduce skill determined bug does not manifest on UAT (Step 1.5) |
| `REPRO_BLOCKED` | Reproduce skill blocked — insufficient detail in ticket (Step 1.5) |
| `PR_FEEDBACK_EXHAUSTED` | `PR_FEEDBACK_CYCLE` reached 3 — reconciliation cycle capped, needs human review (Step 5.5) |
| `PR_REVIEW_EXHAUSTED` | `ITERATION` reached 3 — the pr-review → pr-iterate → re-implement → verify cycle is capped, needs human review (Step 4.6) |
| `BRANCH_DIRECTIVE_INVALID` | Parent epic has a malformed `## Branch Directive` block — gate-stop, no fallback (preamble) |
| `CODE_REVIEW_EXHAUSTED` | Code-review fix-and-re-review loop reached 3 cycles with medium+ severity findings still open (Step 4b) |
| `RECONCILE_EXHAUSTED` | `RECONCILE_CYCLE` reached 3 — gate hold → re-approve → re-hold cycle capped, needs human review (Step 3.5) |
| `HUMAN_HOLD_EXHAUSTED` | A human-hold request would push `hold_attempts` past `FLEET_HOLD_MAX_ATTEMPTS` (default 3) — the ask → partial-answer → re-ask cycle is capped, needs human review. Written by fleetd, not the router (`human-hold-protocol`, mirrors `RECONCILE_EXHAUSTED`'s shape) |
| `ADR_CONFLICT` | The ADR gate returned `CONFLICT` — a phase's proposed approach contradicts an Accepted ADR. Not a park: the approach needs rethinking, not ratification (`adr-governance-gate`, see [docs/adr-gate-schema.md](docs/adr-gate-schema.md)) |
| `VERDICT_GATE_BLOCKED` | `flow.sh` refused a `verdict_gate`-declared trigger (`pr-review-pass-done`, `pr-review-pass-uat`, `uat-pass`) with exit `11`: a FAIL/BLOCK verifier-result for another `(verifier, phase)` pair is still the latest. Agent-emitted by verify/PR review (#368). Also written (by `flow-run.sh`, with `refused: its pull request is not merged`) when `uat-pass` is refused with exit `11` because the ticket's recorded pull request is not known to be merged; `flow.sh` writes `META\|merge-gate\|fail\|trigger=uat-pass pull request <n> is <state>, not merged` beside it. A person merges the pull request and the UAT step runs again; `--override` does not pass this check |
| `VERIFY_WORKTREE_FAILED` | `ticket-verify` Step 1.6a4 could not prepare an isolated verify worktree for an affected repo, or could not resolve `REPOS_ROOT` (`verify_env_init`). Agent-emitted |
| `VERIFY_SERVED_WRONG_WORKTREE` | `ticket-verify` Step 1.6b: a process listening on `LOCAL_URL`'s port (or a `VERIFY_SERVED_PORTS` port) runs from another checkout of a repo under test, on a different commit or with uncommitted changes, so the run would verify the wrong code ([#419](https://github.com/willard-pro/claude-plugins/issues/419)). `VERIFY_SERVED_WORKTREE_ENFORCE=false` writes it as a `gate-warn` instead. Agent-emitted |
| `VERIFY_SERVED_UNVERIFIED` | `ticket-verify` Step 1.6b could not tell which checkout is served (no visible listener, container port, or no verify worktree to compare with). A gate-stop only when `VERIFY_SERVED_WORKTREE_STRICT=true`; otherwise written as a `gate-warn` and verify proceeds. Only `LOCAL_URL`'s port can make the check pass: an extra `VERIFY_SERVED_PORTS` port that is ok does not cover an undecided `LOCAL_URL` port. Agent-emitted |
| `VERIFY_SEED_FAILED` | `ticket-verify` Step 1.6c: `lib/seed-apply.sh` could not load the test data of a merged test-data blocker — its `Seed command:` or `Verify command:` exited non-zero, or the ticket's manifest could not be read. Preceded by `VERIFY|seed-apply|fail|<blocker> <seed\|verify> command exited <rc>`; acceptance testing does not run, and the outbox gets a `gate-held` fact. The fix belongs in the test-data ticket's seed target or the environment (planner-test-data-derivation). Agent-emitted |
| `TICKET_NOT_READY` | Entry gate Check 2.7e: a planned ticket's `ensure_ticket_readiness` resolved not-ready/unavailable, or its manifest `flags` carry `needs-info` — evaluated independently, either condition gate-stops. Never fires for an ad-hoc ticket (`ticket_is_planned` scopes the whole 2.7 block). Clearing `needs-info` via `/ticket-approve` (`flow.sh <TID> needs-info-resolved`) un-gates immediately regardless of the cached readiness verdict (`dor-readiness-gate-foundation`, design.md Decisions 3 and 8) |

**Check 2.7 runs twice for a planned ticket** (issue #410). The router's STEP_1 runs
`gate-check.sh --mode planned` before the first APPRAISE spawn. It runs the same Check 2.7
function as the entry gate, so `NO_TEMPLATE_FOR_TYPE`, `PLANNED_BODY_INCOMPLETE` and
`TICKET_NOT_READY` can appear with no `APPRAISE` lines before them. On a pass it writes
`GATE|planned-precheck|done|`; when the issue fetch fails it writes `GATE|planned-precheck|skip|`
and leaves the decision to the entry gate. It never writes a `GATE|gate|` line, a hold, or a
`META|gate-fetch-fail` line, so `detect-resume.sh` routing and the entry gate's fetch-retry budget
are not affected. The entry gate still runs Check 2.7 again at STEP_2_5, because the body can change
in between.

## Ordering guarantees

1. **Outcome is final**: `META|outcome|info|<result>` MUST be the last substantive entry in the log. It SHALL be written after all MAINTENANCE phase steps and retro-trigger evaluation are complete, on every exit path (success, gate-stop, no-op, crash).
2. **Bracket uniqueness**: Each phase-step transition produces exactly one `waiting` entry and exactly one terminal entry (`done`, `fail`, or `skip`). Writers guard against duplicates by tail-checking the last log line before appending.
3. **Token META accuracy**: `META|tokens` lines carry the correct PHASE label matching the agent that consumed those tokens. The phase is resolved from the spawn-meta file (`ticket-auto-{ID}-spawn-meta.txt`), not the volatile ctx file.
4. **Retro-trigger before outcome**: `META|retro-trigger` SHALL appear before `META|outcome`, not after. Retro-trigger entries are idempotent — at most one per pipeline run.
5. **MAINTENANCE before outcome**: On success and no-op paths, all `MAINTENANCE|*` entries SHALL appear before `META|outcome`.
6. **Nothing follows outcome** (Branch B, Commercial Evidence MVP): no component SHALL append to the pipeline log after `META|outcome` has been written. Every post-outcome fact (merge truth, human approval, cost) goes to `logs/runs.jsonl` instead — see "runs.jsonl — post-outcome evidence channel" above. The sanctioned fleet-kill postmortem exception (rule 1's note above) predates this rule and is unaffected: it concerns `META|postmortem` timing relative to outcome, not a new pipeline-log append. Exception: `/ticket-cancel` appends its pair after a closed run; an outcome is still last.

## Rules

1. Write `|start|` before the step begins, `|done|` or `|fail|` after it finishes.
2. Only write steps you actually execute — don't pre-declare future steps.
3. `MSG` should be brief (under 60 chars). Put details in trace.md, not here.
4. If `$LOG_FILE` is unset, skip logging — don't create a file in the wrong place.
5. Before writing `waiting`, `done`, `fail`, or `retro-trigger` entries, tail-check the log: if the last line already contains the same `PHASE|STEP|STATUS` pattern, skip the duplicate write.

## Heartbeat log

A companion heartbeat log captures decisions, fallbacks, retries, and liveness signals at fine granularity. See [`pipeline-heartbeat-format.md`](pipeline-heartbeat-format.md) for the format specification.

## Claude log

A third companion log (`{TICKET-ID}-claude.log`) uses the same `ISO|PHASE|STEP|STATUS|MSG` format with no MSG length restriction. It is written by the orchestrator at three points per phase:

- **Before each agent spawn** — `STEP=handoff STATUS=info` with the full input context (complexity, artifact path, autonomy mode, from_step)
- **After each agent success** — `STATUS=done` with verbose result data (full paths, branch name, exact counts)
- **After each agent failure** — `STEP=context STATUS=fail` with diagnostic context (last heartbeat event, dir existence, resolved paths)

Written via `cl_write` / `cl_init` helpers in `lib/heartbeat.sh`. Available to sub-agents via `$CLAUDE_LOG_FILE` env var. Useful for container debugging where the 60-char MSG limit of the pipeline log hides critical context.
