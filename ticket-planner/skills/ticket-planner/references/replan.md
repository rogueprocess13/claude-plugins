# Replan mode

Read only when the mode is `replan` (SKILL.md step 6). Background:
`docs/ticket-planner.md` § Re-Planning.

Bash computes the facts below; you decide only what a regenerated ticket says.
Never work out by hand a value that a function here prints.

## 6. Replan mode

The initiative ID is the second argument. `PLUGIN_ROOT` and `planner-state.sh`
come from SKILL.md step 1.

### 6a. Flag, feedback, drift, readiness gaps, eligible tickets

```bash
source "${PLUGIN_ROOT}/lib/planner-replan.sh"
INIT="<INIT_ID>"
if ! planner_replan_flag_is_set "$INIT"; then
  echo "REPLAN=refused: ${INIT} has no Regenerate flag"
else
  echo "FEEDBACK_STATUS=$(planner_feedback_status "$INIT")"
  FEEDBACK=$(planner_feedback_read_all "$INIT")
  echo "FEEDBACK_FILES=$(planner_feedback_list "$INIT" | grep -c . || true)"
  echo "DRIFT=$(planner_drift_compute "$FEEDBACK" | jq -c .)"
  echo "READINESS_GAPS=$(planner_readiness_gaps_compute "$FEEDBACK" | jq -c .)"
  ELIGIBLE=$(planner_replan_eligible_tickets "$INIT") || echo "ELIGIBLE_ERROR=manifest reader not found"
  echo "ELIGIBLE=$(jq -c . <<<"$ELIGIBLE")"
fi
```

- `REPLAN=refused`: say that re-planning needs the `Regenerate` flag, and stop.
  Read no feedback.
- `FEEDBACK_STATUS` with `"status":"unreadable"`: name the files, and stop.
- `ELIGIBLE_ERROR`: say that ticket-auto-pipeline is not installed, and stop.
  With no manifest reader no ticket may be regenerated.

What the values mean:

1. **Drift** (`planner_drift_compute`): per ticket, `confidence_actual` minus
   `confidence_predicted`, so a negative number is overconfidence.
   `aggregate.systematic_overconfidence` is true when the average is below
   −0.15.
2. **Readiness gaps** (`planner_readiness_gaps_compute`) are report-only: summed
   gate-stop counts, per-code breakdowns and the union of `affected_tickets`.
   Never an input to the steps below.
3. **Eligible tickets** (`planner_replan_eligible_tickets`): the entity keys
   (`ticket-<slug>`) of created tickets whose local manifest reads `dispatch`
   not `true` and `stage` absent or `Backlog`. A ticket whose manifest cannot
   be read is not in the list. Regenerate these and no other ticket: a
   dispatched, in-progress, completed or merged ticket is never changed.

### 6b. Regenerate

For each key in `ELIGIBLE`, regenerate the Planner Context block with adjusted
confidence: apply the ticket's drift to its original signal. When
`aggregate.systematic_overconfidence` is true, apply the same penalty to every
regenerated ticket. Count the tickets regenerated, left unchanged (eligible,
nothing to adjust) and skipped (created, not in `ELIGIBLE`).

### 6c. Validate and record

```bash
source "${PLUGIN_ROOT}/lib/planner-replan.sh"
if planner_replan_validate_deps "<INIT_ID>"; then
  planner_replan_record "<INIT_ID>" "true" "<feedback file count>" \
    "<regenerated>" "<unchanged>" "<skipped>" '<DRIFT aggregate json>' '<READINESS_GAPS json>'
else
  echo "REPLAN=aborted: the dependency set has a cycle"
fi
```

The dependency set must stay acyclic. When regeneration removes a ticket that
others depend on, update the dependents first, or abort and record nothing.
`planner_replan_record` writes `META|replan-start`, `META|replan-drift`,
`META|replan-readiness-gaps` (the aggregate, or the literal `none`) and
`META|replan-result` with the three counts.

Report: the counts, the drift aggregate, the readiness gaps, and every ticket
that was skipped because it is dispatched or past `Backlog`.
