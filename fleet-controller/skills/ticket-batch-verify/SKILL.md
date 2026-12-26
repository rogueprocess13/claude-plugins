---
name: ticket-batch-verify
description: Parallel UAT verification for multiple Linear tickets. Spawns one agent per ticket — each navigates UAT, confirms the fix against acceptance criteria, and reports PASS/FAIL. Use when the user says "/ticket-batch-verify {ID1}, {ID2}, ..." or "batch verify these: {list}". Also supports Linear queries: "/ticket-batch-verify --from project:{name} state:UAT".
---

# Ticket Batch Verify

You have been given one or more ticket IDs as the argument. Execute all tickets in parallel — each ticket gets its own agent that runs the full verify sequence on UAT. Report a summary when all are done.

**Needs the `ticket-auto-pipeline` plugin.** Each agent runs that plugin's `ticket-verify` skill, and the `flow-run.sh` calls below are its synced scripts. If `/ticket-auto-pipeline:ticket-verify` is not an available skill, stop and tell the user to install `ticket-auto-pipeline`.

**Credentials:** Each agent auto-derives the test user from its ticket description (ticket-verify Step 1b5). The UAT password comes from `UAT_TEST_PASSWORD` (env or project CLAUDE.md field) — never a built-in default, and never echoed. No `--user`/`--password` flags needed. If a ticket lacks a user email in its description, the agent posts a comment asking for one and reports FAIL.

## Guard — Verify working directory

Run `basename "$(pwd)"`. If the result is NOT `tickets`, abort immediately and tell the user to `cd` to the tickets workspace and re-run.

---

## Step 0 — Clear context: Run `/clear`.

---

## Step 0.5 — Detect project context

Read `CLAUDE.md` and extract: `{UAT_URL}` (UAT environment URL), `{ISSUE_PREFIX}` (issue ID prefix, e.g. `CRE`). If no `UAT_URL`, abort — batch verify requires UAT.

---

## Step 0.6 — Create task tracker

Create a TaskCreate for every remaining step (Steps 1 through 4). Each task subject = the step heading. Mark each step completed as soon as it finishes. At session end, write a trace file:

```bash
cat > "$TICKETS_ROOT/batch-verify-{timestamp}.md" << 'TRACE'
# batch-verify session — {today}
**Tickets:** {N} submitted, {P} passed, {F} failed

## Results
{ticket ID} — PASS|FAIL — {key evidence or failure reason}
...
TRACE
```

---

## Step 1 — Resolve ticket IDs

**If `--from` flag is present** (e.g. `--from project:Orders state:UAT`):

Call `mcp__linear-server__list_issues` with the qualifiers from the `--from` value. Parse `project:<name>` → team parameter, `state:<name>` → state parameter, `label:<name>` → label parameter. Collect up to 10 matching issue IDs.

Common query: `--from state:UAT` — all tickets awaiting UAT verification.

**If explicit IDs** (comma or space-separated, e.g. `ABC-45, ABC-46, ABC-47`):

Parse the argument string. Split on commas and/or whitespace. Each token is a ticket ID. Deduplicate. Cap at 10 tickets — if more, warn and take the first 10.

Report the resolved list before spawning agents:

```
## Batch verify — {N} tickets on UAT

{TICKET-ID} — {title from quick Linear fetch}
...
```

Quick-fetch all tickets in parallel (multiple `get_issue` calls in one message) to show titles and confirm they're in UAT state. Warn if any are not in `UAT` state but proceed anyway.

---

## Step 2 — Spawn parallel agents

**All agents must be sent in a single message — one Agent tool call per ticket.** Each agent runs independently with no awareness of the others.

Agent prompt template (fill `{TICKET-ID}` per agent):

```
Verify ticket {TICKET-ID} on UAT. Run:

/ticket-auto-pipeline:ticket-verify --env uat --from-auto {TICKET-ID}

Follow the ticket-verify skill exactly. --from-auto means:
- No user prompts — never ask questions
- Auto-derive the test user email from the ticket description (Step 1b5)
- UAT password is resolved from `UAT_TEST_PASSWORD` (env or project CLAUDE.md field); never include it in the prompt text
- If no user email in the ticket, post a comment asking for one and report FAIL
- If login fails, post a comment and report FAIL
- If a step requires input you don't have, report it in WHAT_FAILED

After the verify run completes, return ONLY:
1. Verdict: PASS or FAIL
2. Which user was used (email)
3. If PASS — what confirmed the fix (1-2 sentences)
4. If FAIL — what went wrong (step number, expected vs observed)
5. The ticket title (from Linear)
6. Path to the ticket workspace directory (if found)
```

**Do not use `run_in_background`** — send all Agent calls in a single response so they execute concurrently. The orchestrator waits for all results.

---

## Step 3 — Collect results

As each agent returns, record:

| Field | Source |
|---|---|
| Ticket ID | Agent was spawned with it |
| Title | Agent result |
| Verdict | Agent result — PASS or FAIL |
| Evidence/Reason | Agent result |
| Workspace | Agent result path |

If any agent fails (error, timeout, no result) — mark it as `FAILED` and continue collecting from the rest. Do not re-spawn failed agents.

### For each PASS:

Each spawned agent already ran the full `ticket-verify --env uat` sequence (Step 2), which —
per `ticket-verify`'s own `verdict_gate` handling — writes this attempt's
`write_verifier_result` **before** calling `uat-pass` itself, so a ticket returning PASS here
has, in the overwhelmingly common case, *already* moved to Done inside the spawned agent, with
the correct verdict already on its own pipeline log. The call below is a redundant, idempotent
safety net for the rarer case where the inner agent's own transition attempt failed for a
non-gate reason (network blip, transient Linear error) and never got as far as `uat-pass` — it
is not this skill's own primary write path, and this skill does **not** call
`write_verifier_result` itself: doing so here, after the fact and with no attempt-tracking of
its own, would risk writing a second, less-precise record over the inner agent's real one.

Fire `uat-pass` through `lib/flow-run.sh` to move to Done:
```bash
bash ~/.claude/skills/lib/flow-run.sh --log-file "{LOG_FILE}" {TICKET-ID} uat-pass
_rc=$?
if [ "$_rc" -eq 11 ]; then
  # Gate-blocked (#368): a trailing FAIL/BLOCK for a DIFFERENT verifier/phase is still the
  # latest on record, or the ticket's pull request is not merged (flow.sh's stderr says
  # which). Not a verify failure: do not report it as one in Step 4. Mark it BLOCKED.
  # flow-run.sh has already written META|gate-stop|fail|VERDICT_GATE_BLOCKED + heartbeat.
  echo "uat-pass gate-blocked for {TICKET-ID}"
fi
# Any other non-zero exit is already logged by flow-run.sh (META|flow-error).
```
Record `_rc` alongside the ticket's row for Step 4 — `11` reports as `⏸️ BLOCKED`, not `✅ PASS`.

**If `_rc` was `11`**, post a comment distinct from the normal PASS comment — do **not** claim
Done:
```
⏸️ ticket-verify PASS, but Done transition BLOCKED — uat (batch)

This run's own verification passed. The ticket could **not** move to Done. `flow.sh` said why
(quote its `refusing` line): another check's FAIL/BLOCK is still the latest on record (a
person fixes it, or re-runs `/ticket-flow {TICKET-ID} uat-pass --override <reason>`), or the
pull request is not merged (a person merges it, then UAT runs again).
```

### For each FAIL:

Post the agent's findings to Linear as a comment on the ticket. Use the agent's evidence as the body:

```
❌ ticket-verify FAIL — uat (batch)

**Tested as:** {--user}
**Date:** {today}

{agent's failure evidence}

**Next step:** Run `/ticket-auto-pipeline:ticket-verify --env uat {TICKET-ID}` interactively to diagnose.
```

Then fire `uat-fail` through `lib/flow-run.sh` to move back to Ready:
```bash
bash ~/.claude/skills/lib/flow-run.sh --log-file "{LOG_FILE}" {TICKET-ID} uat-fail
_rc=$?
# flow-run.sh has already logged any non-zero exit (META|flow-error + heartbeat).
# uat-fail carries no verdict_gate, so exit 11 cannot occur; a failure is non-fatal — continue.
```

---

## Step 4 — Report

```
## Batch complete — {P}/{N} passed, {F}/{N} failed{, {G}/{N} blocked if G > 0}

| Ticket | Title | Verdict | Evidence |
|---|---|---|---|
| {ID} | {title} | ✅ PASS | {one-line evidence} |
| {ID} | {title} | ❌ FAIL | {one-line failure reason} |
| {ID} | {title} | ⏸️ BLOCKED | Verified PASS, but Done transition refused — trailing FAIL/BLOCK elsewhere on record |
| {ID} | FAILED | — | Agent error: {message} |
...

**Passed ({P}):** Already moved to Done via uat-pass.
**Failed ({F}):** Moved back to Ready via uat-fail. Failure details posted to Linear.
**Blocked ({G}):** Verified PASS but `uat-pass` was refused (`flow.sh` exit 11) — a trailing
FAIL/BLOCK verifier-result for a different check is still on record for this ticket. Still in
`UAT`, not moved. See the ticket's own pipeline log or the posted comment.
**Errors ({E}):** Agents that crashed — re-run individually.

**Trace:** batch-verify-{timestamp}.md
```

---

## Notes

- **Credentials are auto-derived** — each agent extracts the test user email from the ticket description. The password comes from `UAT_TEST_PASSWORD`. If a ticket lacks a user email, the agent posts a comment and fails gracefully.
- **Cap at 10 tickets** — beyond that, split into multiple batch runs.
- **Each agent gets its own browser tab** — Playwright agents operate independently.
- **UAT only** — batch verify doesn't support localhost. Local verification needs a running dev server and is inherently one-at-a-time.
- **State transitions are automatic** — PASS → Done, FAIL → Ready. No human review step per ticket, except a PASS that comes back `⏸️ BLOCKED` (issue #368's verdict gate): the ticket stays in `UAT` and needs a human to clear the other check's failure or pass `--override`.
