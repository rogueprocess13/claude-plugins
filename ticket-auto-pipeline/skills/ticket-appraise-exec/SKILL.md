---
name: ticket-appraise-exec
description: Artifact executor for a Linear ticket that has already been investigated by /ticket-appraise. Reads the complexity score from notes.md, creates either simple-fix.md or an openspec change, assigns the ticket in Linear, posts the appraisal comment, and moves to Approve state. Run after /ticket-appraise has fully populated notes.md.
---

# Ticket Appraise — Executor

The argument is a ticket ID (e.g. `WIL-42`). `/ticket-appraise` must be complete: notes.md has `## Complexity` and a populated `## Initial Investigation`. Run the steps below in order.

## Pipeline Preamble

If `--from-auto` is present in the arguments, follow the auto-pipeline preamble in `~/.claude/skills/lib/skill-preamble-auto.md` with parameters: TICKET_ID=<from args>, PHASE=EXEC, HAS_LINEAR_ACCESS=true, LINEAR_OPS=save_comment, HAS_LOGGING=true, HAS_HEARTBEAT=true. Before starting, source the project context: `source ~/.claude/skills/lib/ticket-env.sh {TICKET_ID}`. Otherwise, follow the full pipeline preamble in `~/.claude/skills/lib/skill-preamble.md` with parameters: TICKET_ID=<from args>, PHASE=EXEC, FROM_FLAG=none, HAS_LINEAR_ACCESS=true, LINEAR_OPS=save_comment, HAS_GUARD=true, HAS_PROJECT_CONTEXT=true, PROJECT_CONTEXT_FIELDS=REPOS_ROOT,ISSUE_PREFIX,BE_SERVICES,BE_TEST_CMD, HAS_LOGGING=true, HAS_HEARTBEAT=true, HAS_STEP_DISPATCH=true, HAS_TASK_TRACKER=true

### Heartbeat points
Step 3.7 writes its own heartbeats inline; the Step 3.4 and 3.8 scripts write their own. Also write (event schema: `pipeline-heartbeat-format.md`):
- after reading complexity: `hb-wrap.sh decision "complexity-read" "info" "complexity: {simple|complex}" '{"score":"{COMPLEXITY}"}'`
- after writing the artifact: `hb-wrap.sh decision "artifact-created" "fired" "created {simple-fix|openspec}" '{"type":"{simple-fix|openspec}"}'`
- after the regression guard: `hb-wrap.sh decision "regression-verdict" "fired" "{CONFLICT|ADJACENT|SUPERSEDES|clear}" '{"verdict":"{CONFLICT|ADJACENT|SUPERSEDES|clear}"}'`
- MCP fallback used to post the comment (LINEAR_API_KEY unset): `hb-wrap.sh fallback "linear-api" "fired" "using MCP Linear tools" '{"reason":"LINEAR_API_KEY unset"}'`
- after the adversarial review: `hb-wrap.sh decision "adversarial-review" "fired" "{PASS|WARNINGS|BLOCKED}" '{"verdict":"{PASS|WARNINGS|BLOCKED}","issues":"{N}"}'`
- Step 4 skips Steps 5-6: `hb-wrap.sh decision "re-appraisal-skip" "info" "no changes detected, skipping Linear post"`

### Step dispatch
| `--from-step` value | Skip to | Restore from |
|---------------------|---------|--------------|
| `load-workspace` | Step 3 (create artifact) | notes.md `## Complexity` for COMPLEXITY; context.md for ticket metadata |
| `create-artifact` | Step 3.5 (regression guard) | simple-fix.md or openspec change already exists; complex: `references/adversarial-review.md` and `references/verification-plan.md` per the Step 3 condition |
| `regression-guard` | Step 4 (re-appraisal check) | `## ⚠️ Regression Risk` in notes.md if present |
| `verify-plan-derived` | Step 3.7 (derive verification plan) | `## Verification Plan` in notes.md if present; `references/verification-plan.md` per the Step 3 condition |
| `post-linear` | End — skill already complete | — |

---

## Step 1 — Load ticket workspace

Find the local directory (whole-ID match on `{TICKET-ID}--slug`, so `WIL-4` never finds
`WIL-42--...`; exit 2 lists several matches, exit 12 none):
```bash
bash ~/.claude/skills/lib/ticket-dir.sh ticket-dir "{TICKET-ID}" .
```

bash ~/.claude/skills/lib/plog.sh EXEC load-workspace start "Loading ticket workspace"

If not found → tell the user to run `/ticket-appraise {TICKET-ID}` first. Stop here.

Read both files:
- `context.md` — ticket scope, labels, affected areas
- `notes.md` — investigation findings, complexity score, open questions

**Verify notes.md is ready:** It must contain a `## Complexity` heading with `**Score:**` set. If missing, the planner has not completed — stop and tell the user to finish `/ticket-appraise {TICKET-ID}` first.

Extract from notes.md:
- `{COMPLEXITY}` — `simple` or `complex`
- `{AFFECTED_REPOS}` — repos mentioned in Initial Investigation
- `{OPEN_QUESTIONS}` — anything listed under Open Questions
- `{INVESTIGATION_BULLETS}` — 2-4 key bullets from Initial Investigation
- `{BLAST_RADIUS}` — if `## Blast Radius` section exists, extract the table rows (target, risk, d=1/d=2 callers, affected flows); otherwise `none`

bash ~/.claude/skills/lib/plog.sh EXEC load-workspace done "Loaded {COMPLEXITY}"

---

## Step 1.5 — Create task tracker

Interactive runs only: one tracker task per remaining step (2.5 to 7), per the full preamble. Skip under `--from-auto`.

---

## Step 2.5 — ADR gate check

Before drafting the artifact, check whether notes.md's `## Initial
Investigation` names a decision candidate that looks architectural, including one
`ticket-appraise` flagged but did not resolve at 3a.0b. If so, invoke the gate now (§ 8 ADR gate
in the shared preamble), **before** Step 3 writes the artifact, so the plan reflects a verdict.
A `CREATED_PROPOSED`, `SUPERSEDE_REQUIRED` or `CONFLICT` verdict holds or stops here, before any
artifact exists. Usually there is no candidate: skip straight to Step 3.

---

## Step 3 — Create change artifacts

bash ~/.claude/skills/lib/plog.sh EXEC create-artifact start "Creating artifact"

Branch on `{COMPLEXITY}` extracted from notes.md:

### Reference files (load condition)

**If `{COMPLEXITY}` = simple**, run `bash ~/.claude/skills/lib/skill-ref.sh ticket-appraise-exec references/simple-fix-template.md` before Step 3-Simple writes `simple-fix.md`. **If `{COMPLEXITY}` = complex**, run `bash ~/.claude/skills/lib/skill-ref.sh ticket-appraise-exec references/adversarial-review.md` before Step 3.6 runs the review (not when Step 3.6 is skipped) and `bash ~/.claude/skills/lib/skill-ref.sh ticket-appraise-exec references/verification-plan.md` before Step 3.7 derives the plan, including on a `--from-step` resume (`create-artifact`, `verify-plan-derived`) that skips this step. Read each printed path in full and do not continue until you have read it. If `skill-ref.sh` exits non-zero, run `bash ~/.claude/skills/lib/plog.sh META reference-missing fail "references/<file>.md"` with the file that failed and stop: never write `simple-fix.md`, the reviewer prompt or the verification plan from memory.

The plan cites each `[agent-assumed]` bullet it relies on as `assumption <key>` (the key `assumed-question.sh check "{TICKET_DIR}"` prints). A `--from-step` resume skips Step 1, so take `{COMPLEXITY}` from notes.md `## Complexity` with the Step 3.4 `get_complexity` call. After a context compaction, read the reference again before continuing the step it covers.

---

### Step 3-Simple (complexity = simple)

Create `simple-fix.md` in the ticket directory.

Moved to `references/simple-fix-template.md` (the Completion Checklist requirement and the `simple-fix.md` template), read per the Step 3 condition.

---

### Step 3-Complex (complexity = complex)

**Planner proposal reuse (planned tickets):** First check whether the ticket has a planner-authored proposal that can be adopted verbatim:

```bash
source ~/.claude/skills/lib/planner-artifacts.sh
source ~/.claude/skills/lib/appraise-exec-planned.sh
adopt_planner_proposal "{TICKET-ID}" "{change-name}" "$TAP_LOG"
case $? in
  0) echo "Planner proposal adopted — skipping re-derivation" ;;
  1) echo "No planner proposal found — deriving the plan"
     RUN_OPSX_PROPOSE=true ;;
  2) echo "ERROR: proposal copy failed — aborting" && exit 1 ;;
esac
```

**If RUN_OPSX_PROPOSE is true**, use the openspec CLI (no phase agent holds the Skill tool, #667): `openspec new change "{change-name}"`; while `openspec status --change "{change-name}" --json` lists an `applyRequires` artifact not `done`, run `openspec instructions <id> --change "{change-name}" --json` for a `ready` one and write its `outputPath` from `template` (`context`/`rules` constrain, never copy).

**Derive the change name:** `{ticket-id-lowercase}-{title-slug}` (e.g. `wil-42-upload-page-scroll`).

Use as context:

- The ticket ID, title, and description
- The affected repos and files from the investigation in notes.md
- Whether any **backend (BE) repos** are involved — use `{BE_SERVICES}` resolved in Step 0.5
- {If BLAST_RADIUS is not "none":} The blast radius table from notes.md — affected communities, execution flows, and high-risk targets

**Concurrency and auth state:** for a database write on an auth, session, limit, one-time-code, counter or balance path, `design.md` states each write's connection or transaction and the committed rows it must see (an auth library's own pool cannot see the caller's open transaction), how each check-then-act gate holds under parallel requests (row lock, atomic `INSERT … ON CONFLICT … RETURNING`, or count then refund), each no-session route's check order (cheapest rejection first, hashing and outbound calls last), what each credential or factor change removes in the same transaction (sessions, challenges, pending rows, verified flags), and every path that accepts a single-use secret and writes its replay guard. tasks.md tests each, parallel requests included.

**Unit test requirement (BE only):** After `tasks.md` is generated, check whether it contains a task for writing or updating unit tests. If the ticket touches any BE repo and no such task exists, add one explicitly:

```markdown
### Write unit tests for <service> changes
- Identify the service classes / methods modified in this ticket
- Write or update unit tests covering the new/changed logic
- Run `{BE_TEST_CMD}` in the affected repo and confirm all tests pass
```

Insert it after the main implementation tasks, before any commit/push tasks. **Human-only steps (#919):** a step an agent may not run (a database reset or drop such as `make reset-…`, any destructive data command, production access) is never an agent task: write it as `- [ ] [human] <exact command and why>`, in tasks.md or simple-fix.md's Completion Checklist. The box still counts as open until a person ticks it.

**After writing the artifact, immediately verify the file exists on disk before logging done:**
```bash
# simple path
[ ! -f "{TICKET_DIR}/simple-fix.md" ] && {
  bash ~/.claude/skills/lib/plog.sh META gate-stop fail "EXEC_NO_ARTIFACT — Write tool returned error or file missing after write"
  echo "ERROR: simple-fix.md was not written to disk. Check for hook blocks (PreToolUse errors) and retry." >&2
  exit 1
}
```

bash ~/.claude/skills/lib/plog.sh META artifact info "plan:{artifact_path}"
bash ~/.claude/skills/lib/plog.sh EXEC create-artifact done "{simple-fix|openspec}"
cl_write RETRO hint info "artifact path derived from TICKET_DIR={TICKET_DIR} — verify path resolution works when WORKSPACE_ROOT differs from default"

---

## Step 3.4 — Complexity-coherence gate

After writing the artifact, check that the declared complexity matches what was produced. Run it from the tickets repo root:
```bash
bash ~/.claude/skills/lib/appraise-exec-coherence.sh "{TICKET-ID}" "{TICKET_DIR}"
```

It reads `**Score:**` under `## Complexity` (`notes-parse.sh`), tests `simple-fix.md` and the openspec change dir (`ticket-dir.sh change-dir`, whole-ID match) on disk, and writes the coherence-check heartbeat. A mismatch is several matching change dirs, no score, `simple` with no `simple-fix.md`, or `complex` with no change dir `tasks.md`: it writes `META|gate-stop|fail|COMPLEXITY_ARTIFACT_MISMATCH — declared=… artifact=…` and exits 1. Then stop with a non-zero exit.

It commits nothing; do not commit the plan yourself: the router commits the change dir before the entry gate (`plan-commit.sh`, #912). Exit 0 → proceed to Step 3.5.

---

## Step 3.5 — Regression Guard

bash ~/.claude/skills/lib/plog.sh EXEC regression-guard start "Checking plan against prior art"

If notes.md `## Prior Art` says "No relevant prior art found." and has no `[local-ticket]` entries, skip to Step 4.

Otherwise:

**A. Extract affected files from the plan:**
- If `{COMPLEXITY}` = simple: read `simple-fix.md` → collect every file path listed under `## Affected files`
- If `{COMPLEXITY}` = complex: read `openspec/changes/{change-name}/tasks.md` → collect every file path mentioned in implementation tasks

**B. Cross-reference:** plan files, one per line, to `{TICKET_DIR}/plan-files.txt`. Per Prior Art hit with a ticket dir (`ticket-dir.sh ticket-dir {PRIOR-ID}`):
```bash
bash ~/.claude/skills/lib/regression-guard.sh overlap "{TICKET_DIR}/plan-files.txt" "{PRIOR_DIR}"
```
Exit 0: the printed paths (from its ai-context.md) are the overlaps. Exit 1 or no dir: a token in both the plan files and the hit's **Key finding**/**Incorporate** lines.

**C. For each overlapping file, perform conflict reasoning:**

Read the prior ticket's `simple-fix.md`, else its notes.md `## Initial Investigation`. Read the relevant section of the current plan for that same file. Then explicitly reason:

> "The prior fix did X to this file. The current plan does Y. Does Y undo, overwrite, or conflict with X?"

Assign a verdict:
- `CONFLICT` — the current plan would undo or overwrite the prior fix
- `ADJACENT` — same file, different lines/method/section, no direct conflict
- `SUPERSEDES` — current plan intentionally replaces the prior fix (document why)

**D. Write** one tab-separated row per overlap to `{TICKET_DIR}/regression-rows.tsv`: `{file}	{PRIOR-ID}	[local-ticket|mem]	{verdict}	{one sentence}`, then (a failure is a stop; never write the sections by hand):
```bash
bash ~/.claude/skills/lib/regression-guard.sh write "{TICKET-ID}" "{TICKET_DIR}/notes.md" "{TICKET_DIR}/regression-rows.tsv"
```
It gates CONFLICT, and SUPERSEDES of a ticket outside this epic and `blocked_by` (`## ⚠️ Regression Risk`); the rest go to `## Regression Notes`.

**E. Print** `REGRESSION_GUARD_WORST`; if `REGRESSION_GUARD_GATED` > 0 add: `Outside auto mode a person must run regression-ack.sh.`

If no overlap: write nothing — proceed silently.

bash ~/.claude/skills/lib/plog.sh EXEC regression-guard done "{CONFLICT|ADJACENT|SUPERSEDES|clear}"

### Post regression-guard: Record verifier result (Phase 0 RLVR)
```bash
source ~/.claude/skills/lib/verifier-result.sh
write_verifier_result verifier=regression_guard verdict=<PASS|WARN> criteria_met=<N> criteria_total=<M> attempt=1 phase=EXEC
```
Map: clear → PASS, CONFLICT → WARN, ADJACENT → WARN, SUPERSEDES → PASS.

---

## Step 3.6 — Adversarial Review (complex tickets only)

**Complex tickets only** (simple: skip to Step 4). Before reading `references/adversarial-review.md`, run `bash ~/.claude/skills/lib/plan-review.sh mode --log-file "$PWD/logs/{TICKET-ID}-pipeline.log"` in its own Bash call (never rely on `TAP_LOG`). If it prints `router`, skip to Step 3.7: the router reviews it. If it prints `unknown` (exit 3), stop and report, never self-review. Only `inline` runs the review below.

**Round awareness (GitHub #203).** Count the prior consecutive BLOCKED rounds in bash, never estimate:

```bash
source ~/.claude/skills/lib/adversarial-rounds.sh
ADV_PRIOR_BLOCKS=$(adversarial_round_count "${TAP_LOG:-}")
ADV_ROUND=$((ADV_PRIOR_BLOCKS + 1))
echo "ADV_PRIOR_BLOCKS=${ADV_PRIOR_BLOCKS} ADV_ROUND=${ADV_ROUND}"
bash ~/.claude/skills/lib/plog.sh EXEC adversarial-review start "Adversarial review (round ${ADV_ROUND})"
```

`ADV_PRIOR_BLOCKS` counts `ADVERSARIAL_BLOCKED` gate-stops since the last PASS/WARNINGS verdict (see `lib/adversarial-rounds.sh`). Shell variables do not survive between Bash calls: note the two printed values and substitute them wherever `{ADV_PRIOR_BLOCKS}` and `{ADV_ROUND}` appear below.

No phase agent holds the Agent tool (#667): run the reviewer prompt yourself, to find what's wrong, missing or under-specified, not to confirm. End the `done` line below with ` — self-review`, and log `plog.sh META gate-warn warn "ADVERSARIAL_SELF_REVIEW — no independent reviewer"`. **⚠️ MANDATORY:** the review is not the end of this skill: continue in the same turn through Steps 3.7 → 3.8 → 4 → 5 → 6 → 7; stopping here leaves the ticket with no Linear comment.

Moved to `references/adversarial-review.md` (the prompt, plus the Approach review from round 3 on, when `{ADV_PRIOR_BLOCKS}` ≥ 2), read per the Step 3 condition.

**When the review is done:**

Append it verbatim to notes.md under the `## Adversarial Review` heading. Do not reinterpret or summarise.

**Then keep going — do not stop here.** Evaluate the verdict below and proceed: Steps 3.7, 3.8, 4, 5 and 6 still run in this session.

**Record every verdict, BLOCKED included, before any gate-stop** (`done` line, then verifier result):

```bash
bash ~/.claude/skills/lib/plog.sh EXEC adversarial-review done "{PASS|WARNINGS|BLOCKED}"
```

### Post adversarial-review: Record verifier result (Phase 0 RLVR)
```bash
source ~/.claude/skills/lib/verifier-result.sh
write_verifier_result verifier=adversarial_review verdict=<PASS|WARN|BLOCK> criteria_met=<N> criteria_total=<M> attempt={ADV_ROUND} phase=EXEC
```
Map: PASS → PASS, WARNINGS → WARN, BLOCKED → BLOCK. `attempt` is `{ADV_ROUND}` from the round-awareness block above — not a fixed `1`.

**Gate on BLOCKED:** write the gate-stop **after** the `done` line above. Keep `ADVERSARIAL_BLOCKED` as the first word of the detail: `exit-path.sh`, `detect-resume.sh` and `adversarial-rounds.sh` all match it by prefix.

```bash
bash ~/.claude/skills/lib/plog.sh META gate-stop fail "ADVERSARIAL_BLOCKED — round {ADV_ROUND} — {ISSUE-ID} adversarial review found blocking issues"
```

Stop with non-zero exit so `ticket-auto` halts the pipeline. Tell the user:

```
⛔  ADVERSARIAL REVIEW — BLOCKED (round {ADV_ROUND})

The adversarial review for {TICKET-ID} found blocking issues.
See ## Adversarial Review in notes.md for details.

Fix the plan, then re-run /ticket-appraise-exec {TICKET-ID} --from-step create-artifact.
```

If `{ADV_ROUND}` ≥ 2, add this line to the message: `This plan has now been blocked {ADV_ROUND} times in a row. Before another detail pass, check whether the approach itself is the problem (see ### Approach review from round 3 on).` If the review contains `**Approach:** RECONSIDER`, quote its alternative in the message too.

If WARNINGS or PASS, proceed to Step 3.7, not Step 4: Steps 3.7 and 3.8 still run first.

---

## Step 3.7 — Derive Verification Plan

bash ~/.claude/skills/lib/plog.sh EXEC verify-plan-derived start "Deriving verification plan"

**Only run this step if `{COMPLEXITY}` = complex.** If simple, skip to Step 3.8.

Derive the notes.md `## Verification Plan` from the ticket and plan: what `ticket-verify` tests, as whom, and how to get there. If derivation fails, the ticket lacks information: push back before implementation.

Moved to `references/verification-plan.md` (inputs, derivation steps A–E per criterion, push-back triggers and their gate-stop codes, the interactive override), read per the Step 3 condition. Then write the plan below.

### Write verification plan to notes.md

After derivation (full, or partial with override), write the notes.md `## Verification Plan` section, replacing one from a prior run.

```markdown
## Verification Plan
**Date:** {today}
**Derived by:** ticket-appraise-exec Step 3.7
**Overall role scope:** {global | role-specific: {roles} | mixed}

### Role Scope Assessment

| Feature area | Affected roles | Scope type | Confidence | Basis |
|-------------|---------------|-----------|-----------|-------|
| {feature area} | {role list or "all"} | {global|role-specific} | {high|medium|low} | {explicit mention|code path|app-knowledge|route-map|heuristic} |

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|----------|-----------|----------------|-----------------|-------------------|-----------|
| 1 | {criterion text} | {global|role: {roles}} | {URL path or menu path} | {none|{data description}} | {expected outcome} | {✓|✗} |
| 2 | ... | ... | ... | ... | ... | ... |
```

**Verifiable column:** `✓` if role scope, nav path, expected behavior and test data are all set; `✗` otherwise (only in interactive override mode, since a gap triggers push-back).

### Record role scope (app knowledge)

Then record the role scope findings for future appraisals, in `APP_KNOWLEDGE_FILE`: a `role rule` erratum in wiki mode, the `## Role Scope Registry` entry in tickets mode, per `references/verification-plan.md` § Recording role scope.

**Non-blocking:** If the file cannot be written (permissions, disk full), log a warning and continue:
```bash
bash ~/.claude/skills/lib/plog.sh EXEC verify-plan-derived skip "Wiki write failed: {reason} — continuing"
```

### Heartbeat

After derivation completes:
- **Success (all criteria verifiable):** `hb-wrap.sh gate "verify-plan-derived" "ok" "CLEAR" '{"criteria":"{N}","verifiable":"{M}"}'`
- **Partial with override (interactive only):** `hb-wrap.sh gate "verify-plan-derived" "ok" "OVERRIDE" '{"criteria":"{N}","verifiable":"{M}","override":"true"}'`
- **Push-back (any criterion unverifiable, auto mode):** `hb-wrap.sh gate "verify-plan-derived" "fail" "INSUFFICIENT_INFO" '{"criteria":"{N}","verifiable":"{M}"}'`

bash ~/.claude/skills/lib/plog.sh EXEC verify-plan-derived done "{CLEAR|INSUFFICIENT_INFO}"

Proceed to Step 3.8.

---

## Step 3.8 — Verification readiness (advisory)

Score the plan against the verify phase's prerequisites. Run it from the tickets repo root, with `{ARTIFACT}` = `{TICKET_DIR}/simple-fix.md` (simple) or the change dir `openspec/changes/{change-name}` (complex):
```bash
bash ~/.claude/skills/lib/verify-readiness.sh "{TICKET-ID}" --ticket-dir "{TICKET_DIR}" --artifact "{ARTIFACT}"
```

It is the entry gate's scorer (`gate-check.sh` Check 2.6). It logs `EXEC|verify-readiness|start` and `done|{CLEAR|WARNINGS|INCOMPLETE} — advisory, …`, writes the `verify-readiness` heartbeat, replaces the notes.md `## Verification Readiness` section (a prerequisite table whose Source cell is the matching plan line), and prints `VR_STATUS=`, `VR_MODE=`, `VR_MISSING=`, `VR_MISSING_LIST=`. It always exits 0.

**This step never stops the pipeline** (the entry gate decides): proceed to Step 4. If `VR_STATUS=INCOMPLETE` and you are interactive (no `--from-auto`), tell the user which prerequisites are missing (`VR_MISSING_LIST`) and that the entry gate will hold the ticket unless the plan supplies them.

---

## Step 4 — Check for re-appraisal skip (after Step 3.8)

If notes.md `## Re-appraisal` says `**Changes detected:** no`, skip Steps 5 and 6 (no new comment or state change) and go to Step 7 (Report).

If no `## Re-appraisal` section exists (first run), or `**Changes detected:** yes`, continue to Step 5.

---

## Step 5 — Post a Linear comment

bash ~/.claude/skills/lib/plog.sh EXEC post-linear start "Posting appraisal comment"

Post a comment via the Linear access strategy (bash `save_comment` when `LINEAR_API_KEY` is set, MCP `save_comment` fallback otherwise) summarising the appraisal. Keep the `<!-- ticket-auto:appraisal -->` marker verbatim: gate reconcile finds the comment by it.

```
**Ticket appraised** — local workspace created. <!-- ticket-auto:appraisal -->

**Initial investigation:**
{2-4 bullets from Initial Investigation in notes.md}

**Open questions:**
{From notes.md Open Questions — or "None"}
{If any Open Questions bullet is tagged `[needs-human]`, append this line directly after the Open Questions block:}
⚠️ Answer the `[needs-human]` question(s) above in a comment before approving, or gate-reconcile holds it again.
{If the assumptions command below prints anything, append this block; else omit it:}
**Assumptions made** (the pipeline goes on with these in `auto` mode; reject the pull request if one is wrong. A changed criterion waits for a person's merge):
{the command's output, verbatim}

**Next step:**
{First concrete action from notes.md Next Steps}
```

If no Open Questions bullet is tagged `[needs-human]`, omit the warning line. The assumptions block is the output of `bash ~/.claude/skills/lib/assumed-question.sh list --markdown "{TICKET_DIR}" --log-file "{LOG_FILE}" --pending` (the valid `[agent-assumed]` bullets).

bash ~/.claude/skills/lib/plog.sh EXEC post-linear done "Comment posted"

Required: never log `skip`. A failed post logs `EXEC post-linear fail` and `META gate-warn warn "APPRAISAL_COMMENT_NOT_POSTED — <reason>"`; continue.

---

## Step 6 — Set Linear state → Approve

Delegate to the flow executor:

```bash
bash ~/.claude/skills/lib/flow-run.sh --log-file "{LOG_FILE}" {TICKET-ID} appraise-complete
_rc=$?
# flow-run.sh has already logged any non-zero exit (META|flow-error + heartbeat).
# appraise-complete carries no verdict_gate, so exit 11 cannot occur; a failure is non-fatal — continue.
```

This sets state → `Approve`, keeping all existing labels.

---

## Step 7 — Report to the user

bash ~/.claude/skills/lib/plog.sh EXEC handoff start "Writing final report"

```
## {TICKET-ID} appraisal complete

**Local directory:** `{relative path from tickets root}`

**Complexity:** {simple | complex}

**Artifacts created:**
- {simple-fix.md | openspec change: <change-name>}

{If adversarial review ran:}
**Adversarial review:** {PASS | WARNINGS} — {N issues found, or "no issues"}
{If WARNINGS: see ## Adversarial Review in notes.md before implementing}

**Open questions:**
{bullets or "None"}

**Next step:** {first action}

Linear updated — assigned to you, status → Approve + `claimed` (awaiting approval).

> **Full state lifecycle:**
> Todo + `claimed` (appraise) → Approve + `claimed` (end of exec) → Ready, manifest `approved: true` (a person runs `approve.sh`) → Review (after PR) → Done

To approve, run `bash ~/.claude/skills/ticket-approve/approve.sh {TICKET-ID}` in your own terminal, from the tickets root. Then `/ticket-implement {TICKET-ID}`.
```

bash ~/.claude/skills/lib/plog.sh EXEC handoff done "Reported to user"
