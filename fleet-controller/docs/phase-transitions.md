# Phase transitions under phase-level dispatch

This page lists every transition of a ticket and says who makes it. It covers fleetd with `FLEET_PHASE_DISPATCH_ENABLE=true`. The manual router (`/ticket-auto`) makes the same transitions inside one session.

Two kinds of transition exist:

- A **stage transition** changes the ticket's manifest. Only `flow.sh` makes one, when a trigger from `workflow.json` is fired.
- A **step transition** is the choice of the next step of `dispatch-table.json`. Under phase dispatch fleetd makes it.

A test keeps the page in step with the code: `fleetd/tests/test_phase_transitions_doc.py` fails when a `workflow.json` trigger, a dispatch-table step, a routed step or a route function is not named here, and when the page names a trigger that no longer exists.

Words used below:

- **Control**: the fleetd process and what it runs between phases.
- **Worker**: one `claude -p` phase process that fleetd forks.
- **fleetd boundary**: a point where the worker has exited and fleetd decides what runs next. `phase_dispatch.transition_hook` is asked at every boundary, before each phase spawn and before each terminal. It allows everything today.

## 1. Stage transitions (`workflow.json` triggers)

"Inside worker" means a worker fires the trigger with no fleetd boundary before it. The last column says where the inputs of the decision come from.

| Trigger | Fired by | Process | Inside worker | Next fleetd boundary | Inputs of the decision |
|---|---|---|---|---|---|
| `appraise-start` | `lib/appraise-claim.sh` (ticket-appraise Step 4; only with no stage yet or at `Backlog`, never from a later stage) | worker (STEP_1) | yes | reap of STEP_1 | class from the worker's own sweep |
| `appraise-complete` | ticket-appraise-exec | worker (STEP_2) | yes | reap of STEP_2 | worker-written plan artifact |
| `human-approve` (provenance `policy`) | `lib/gate-check.sh` | control (`run_gate_check`, STEP_2_5, STEP_3) | no | the gate step itself | mode from the log, class and open questions from `notes.md`, approval from the manifest |
| `human-approve` (provenance `ledger` or `policy`), managed only | `fleetd/supervisor.py` `_stage_follows` | control, after the judge said yes to `STEP_4` | no | none: the worker starts in the same step | fleetd's ledger says which of the two; the manifest's stage only says whether there is something to move |
| `human-approve` (provenance `human`) | `skills/ticket-approve/approve.sh` | a person's terminal | no | next gate probe (`gate_hold.py`) | the person's answer, plan binding from the plan files |
| `human-reject` | `skills/ticket-reject/reject.sh` | a person's terminal | no | next gate probe | the person's answer |
| `implement-outcome` | `lib/implement-feedback.sh` (ticket-implement Step 4c) | worker (STEP_4) | yes | reap of STEP_4 | the worker's own outcome |
| `implement-complete` | fleetd post-dispatch item of STEP_4 (`run_flow_trigger`) | control, off the lock | no | the item runs at the boundary | step result of the reaped worker |
| `pr-review-pass-done` | no pipeline step fires it any more: `lib/pr-review-transition.sh` takes `pr-review-pass-merge-pending` for a pull request the pipeline merges itself, and `merge-observed` closes the ticket. Kept for a person's `flow.sh` call | a person's terminal | no | none needed | the person's own decision |
| `pr-review-pass-uat` | `lib/pr-review-transition.sh` (ticket-pr-review) | worker (STEP_4_6) | yes | reap of STEP_4_6 | the reviewer's verdict, UAT target and Branch Directive |
| `pr-review-pass-merge-pending` | `lib/pr-review-transition.sh` | worker (STEP_4_6) | yes | reap of STEP_4_6 | as above, plus the merge rule |
| `pr-review-fail` | `lib/pr-review-transition.sh` | worker (STEP_4_6) | yes | reap of STEP_4_6 | the reviewer's verdict |
| `merge-observed` | `lib/merge-poll.sh`; `merge-poll.sh --observe <ID> <owner/repo> <n> <runs.jsonl>` by hand, after a merge fleetd gave up on and cannot observe (the give-up notice gives the step) | control (fleetd cycle), or a person's terminal | no | none needed | pull request state read from GitHub; the manual call (run in the tickets root with `REPOS_ROOT` set) closes only on its own fresh `merged` read of exactly the pull request the ticket log names, never on a `runs.jsonl` record |
| `pr-iterate` (provenance `policy`) | ticket-pr-iterate | worker (`PR_ITERATE`) | yes | reap of `PR_ITERATE`, then the reapprove gate | review findings in the log |
| `uat-pass` | ticket-verify; fleet-controller's `ticket-batch-verify`, in the agents a person's session starts | worker (STEP_4_5) | yes | reap of STEP_4_5 | the worker's own verify result |
| `uat-fail` | ticket-verify; fleet-controller's `ticket-batch-verify`, in the agents a person's session starts | worker (STEP_4_5) | yes | reap of STEP_4_5 | the worker's own verify result |
| `needs-info` | ticket-critique; `gate_hold.py` for a human hold | worker, or control | yes for the worker | reap of the phase | critique score; the hold block in the log |
| `needs-info-resolved` | `approve.sh`; `gate_hold.clear_needs_info_on_release` | a person's terminal, or control | no | hold release | the hold's release |
| `needs-adr` | the shared phase preamble, on an ADR verdict | worker (any phase) | yes | reap of the phase | ADR store in the wiki |
| `needs-adr-resolved` | the shared phase preamble | worker (any phase) | yes | reap of the phase | ADR store in the wiki |
| `re-claim` | `lib/gate-reconcile-finish.sh` | worker (STEP_3_5) | yes | reap of STEP_3_5 | tracker comments read by the worker |
| `cancel` | `skills/ticket-cancel/cancel.sh` | a person's terminal | no | next dispatch or off-lock check (`_record_stale_reason`) | the person's command |
| `epic-integration-open` | `fleet-detect.sh` (epic readiness) | control (fleetd scan) | no | none needed | children's stages in the manifests |
| `epic-uat-start` | a person, through `flow.sh` | a person's terminal | no | none | the person's decision |
| `epic-uat-pass` | a person, through `flow.sh` | a person's terminal | no | none | the person's decision |

Two actions change the outside world and are not `flow.sh` triggers:

| Action | Done by | Process | Inside worker | Next fleetd boundary | Inputs |
|---|---|---|---|---|---|
| Pull request opened (`gh pr create`, `META\|pr-created`) | ticket-verify Step 6 | worker (STEP_4_5) | yes | reap of STEP_4_5 | the worker's branch |
| Pull request merged | the review agent's merge tool (ticket-pr-review Step 6b) | worker (STEP_4_6) | yes | reap of STEP_4_6 | the merge rule, read by the worker |
| Pull request merged | `orchestration.run_auto_merge` | control, off the lock | no | the item runs at the boundary | `gather_merge_inputs`: mode, Merge Policy and integration branch from the worker's env file; class from `notes.md`; outcome, pull request number and branch from the log; the review route from `phase-route.sh`, inside the bracket fleetd opened at the STEP_4_6 spawn (#1012); the repository from `META\|pr-created`; the pull request's head, state and base from GitHub; for an epic child in `auto` mode (auto-mode-epic-child-merge) also the epic manifest `$REPOS_ROOT/.ticket-auto/initiatives/<epic>/epic/manifest.json` (`children`, `branch`, through `worker_file`), `BASE_BRANCH` from `$REPOS_ROOT/CLAUDE.md`, and from GitHub `isCrossRepository`, `headRefOid`, the default branch and `gh pr checks` |

When the worker has already merged, fleetd writes `META|auto-merge|info|observed: merged by worker` and merges nothing.

## 2. Step transitions (fleetd)

fleetd stores the position of a ticket in its own store before it spawns a step. The next step is computed from the reaped worker's result and the ticket's log.

| Step | Run as | Next step decided by | Routes |
|---|---|---|---|
| (before the first step) | control: preamble, then the prescan gate (`router_step.prescan_gate`) | supervisor | the stored position, else STEP_1 |
| `STEP_1` | worker (appraise) | `next_step` | STEP_1_5 for a bug, else STEP_2 |
| `STEP_1_5` | worker (reproduce) | `next_step` | STEP_2 |
| `STEP_2` | worker (exec) | `next_step`; revise read from the log | STEP_2_2 when plan review is on, else STEP_2_5 |
| `STEP_2_2` | control (`plan-review.sh`), then a reviewer worker | `route_plan_review`, `plan_review_skip_decision` | STEP_2_5, STEP_2 (retry), gate-stop |
| `STEP_2_5` | control: `plan-commit.sh`, then the entry gate | `next_step` on the gate's exit code | STEP_4, gate hold, terminal |
| `STEP_3` | control: entry gate (`run_gate_check`) | `next_step` on the gate's exit code | STEP_4, gate hold, terminal |
| `STEP_3_5` | worker (gate reconcile) | `next_step`, loop cap | STEP_4, gate hold, gate-stop (also a worker that failed and left no `GATE\|reconcile\|done` line: the run ends, a person starts it again) |
| `STEP_4` | worker (implement), then post-dispatch items | `next_step` | STEP_4_5 |
| `STEP_4_5` | worker (verify) inside the `VERIFY\|verify` bracket fleetd opens at the spawn and closes at the reap, then post-dispatch items | `next_step`, loop cap | STEP_4_6, STEP_4 (retry), gate-stop, a hold for a person that resumes at STEP_4_5 (a VERIFY BLOCK with its hold record, #1006; the record is written only with `FLEET_ROUTER_STEP_SHELL=true`) |
| `STEP_4_6` | control opens the `PR-REVIEW\|pr-review\|waiting\|` bracket, then worker (PR review), then `router-step.sh post-spawn` (anchor and verdict), merge and feedback check | `next_step`, `route_pr_feedback`, `route_rereview` (a merge skip `REVIEWED_HEAD_MOVED`, `REVIEWED_BASE_MOVED` or `REVIEWED_COMMIT_UNRECORDED`: control writes `META\|rereview` and spawns this step's PR review again; merge-at-reviewed-commit D6); no post-spawn record after its anchor is a fail (`_review_post_spawn_gate`) | STEP_5 (also when a person commented on the pull request: one notice, no route of its own), STEP_6, `PR_ITERATE`, terminal, gate-stop `PR_REVIEW_POST_SPAWN_FAILED`, STEP_4_6 (re-review), gate-stop `REVIEW_HEAD_UNSTABLE`; before the spawn, gate-stop `PR_REVIEW_EXHAUSTED` with no worker when the reviews in a row that ended BLOCK reached the loop's limit (`route_review_resume`; a review that ended BLOCK stops the run and leaves the position here, so a person's next dispatch reviews again) |
| `PR_ITERATE` | worker (PR iterate), then the reapprove gate | `next_step` on the gate's exit code | STEP_4, gate hold, terminal |
| `STEP_5` | two workers in sequence, then the closing work | `_advance_sequence_locked`, `_close_sequence_offlock` | next sub-step (`STEP_5#<i>`), then STEP_6 |
| `STEP_6` | control: worktree release, finalize | `next_step` | terminal |

Paths that are not a `next_step` result:

- **Plan review.** `route_plan_review` maps the script's decision. `plan_review_skip_decision` maps the script's state when no reviewer is spawned.
- **Sequence sub-steps.** `_advance_sequence_locked` moves from one sub-step to the next. The stored position is `STEP_5#<i>`; `phase_dispatch.parse_position` is the only parser.
- **Off-lock close.** Items that reach the network run after the lock is released. `_record_stale_reason` is asked before the job, before each item and before the merge call.
- **Reapprove gate.** After `PR_ITERATE`, fleetd runs `gate-check.sh --mode reapprove`.
- **Gate hold and release.** `gate_hold.py` holds a ticket as a store row and decides when the hold is over; it starts nothing. What follows a release is the supervisor's (`_hold_reconcile_pass`) and differs by kind. Managed: the ticket is queued at the recorded step before the row is cleared. Not managed, a `gate` hold that the entry gate or the reapprove gate released in this probe: one start is queued (reason `hold-released`, no `by`, so no loop limit is reset) and the queue pass goes on at the recorded step, when all of this holds after the probe (`_gate_start_refusal`): the manifest records the approval with provenance `human`, or `policy` on a ticket whose log is in effective mode `auto`; the log has no unreleased question to a person; and fleetd started the ticket before (a worker row of its store or one of its exit records). Any other gate pass (a policy approval in `semi-auto`, a manifest or mode that cannot be read, a ticket only a person ran by hand) is released as before, gets no start and one notice that names the resume. Not managed, a `gate` hold released because the ticket's own run already passed the gate (a person resumed it by hand): nothing is queued and no notice is sent. Not managed, a `human` hold, which a tracker comment releases: nothing is queued, one notice says so, and a person resumes the ticket (`fleet-dispatch.sh <EPIC> --resume`).
- **Decision hold and release.** Managed deployments only, section 7.
- **Queue pass, before the first step.** fleetd takes a ticket from the spawn queue in its queue pass, before the preamble. An entry with `wait_for_blockers: true` stays in the queue while a ticket of its manifest's `blocked_by` is not done, in every deployment since fleet 0.139.16 (managed only before). It is no step and writes no position: the next pass looks again, and the ticket reaches the row "(before the first step)" only when its blockers are done or a person's `bin/fleet-start.sh` dropped the wait. Inputs: the manifest's `blocked_by`, and each blocker's log and merge observations through `ticket_pipeline_merge_state`, all files a worker can write when not managed.

### Where the routing inputs come from

| Input | Source | Written by |
|---|---|---|
| Stored position | fleetd's store | control |
| Pending post-dispatch record | `<state dir>/<tid>-post-dispatch.json` | control |
| Generation and fence | fleetd's state dir | control |
| Phase result, verdict, gate-stop code | pipeline log | worker (and control for the lines named in `fleet-controller/CLAUDE.md`) |
| Loop counters | pipeline log | worker and control |
| Mode | pipeline log (`META\|autonomy`) | worker preamble |
| Class, open questions | `notes.md` | worker |
| Approval | ticket manifest | `flow.sh`, run by control, a worker or a person |
| Plan review decision | `plan-review.sh` over the reviewer's result file | worker-written file, script run by control |
| Pull request feedback | GitHub, through `pr-feedback-check.sh` | outside accounts, filtered by association |

Most decisions still rest on files a worker can write. `control-trust-debt.md` lists each such place.

## 3. Transitions that stay inside one worker

These happen with no fleetd boundary between them. A later check at "every transition" has to sit at the next boundary named in section 1, or the trigger has to move into fleetd.

- Appraise and the `appraise-start` trigger (STEP_1).
- Exec, the plan artifact and `appraise-complete` (STEP_2).
- Implement and `implement-outcome` (STEP_4).
- Verify, pull request creation, `uat-pass` and `uat-fail` (STEP_4_5).
- PR review, the `pr-review-*` triggers and the review agent's own merge (STEP_4_6).
- PR iterate and `pr-iterate` (`PR_ITERATE`).
- Gate reconcile and `re-claim` (STEP_3_5).
- `needs-info`, `needs-adr` and `needs-adr-resolved`, from any phase.

## 4. Paths where one process still runs several phases

- A person who starts `/ticket-auto` by hand. fleetd defers to a foreign run it sees at dispatch time; it does not stop one started later.
- Every run with `FLEET_PHASE_DISPATCH_ENABLE` off: one worker runs the whole ticket.
- `ticket-batch-verify` (this plugin's skill): each agent it starts runs the pipeline's whole `ticket-verify --env uat` for one ticket.
- The STEP_2 worker, which appraises the plan's inputs and writes the artifact in one session.
- The STEP_4_5 worker, which verifies, opens the pull request and fires the UAT triggers.

`supervisor.spawn_whole_ticket` is the one builder of a whole-ticket run. It refuses when phase dispatch is on.

## 5. One difference from the manual router

The manual router runs `verify-carry.sh check` before it dispatches STEP_4_5 and skips the verify when the script answers `VERIFY_CARRY=yes`. That call is prose in the router's skill, not a table item, so fleetd does not make it: under phase dispatch the verify always runs. The difference adds a verify and never removes one.

## 6. Where fleetd records control facts (`FLEET_CONTROL_FACTS`)

With the setting on (fleet-controller 0.105.0, control-recorded-facts slice 2) fleetd records at the boundaries of section 2 and adds no step and no trigger: a `phase-spawn` policy record after every step spawn (`spawn_phase`, also `PR_ITERATE`), facts at every step worker's reap and at the entry and reapprove gates, a `plan-approval` policy record when a gate passes and fleetd's rule gives `policy`, and a `ticket-terminal` note at `NEXT_TERMINAL` and a preamble gate-stop. A synchronous bash step (`STEP_2_5`, `STEP_3`, `STEP_6`), an inspector and a prescan worker get no `phase-spawn` record; the next spawn or reap of a table step covers them. Nothing reads what is recorded yet, and a ledger fault never stops a transition. Details: `docs/control-recorded-facts.md`.

Since fleet-controller 0.107.0 (slice 7) fleetd also records, at the same boundaries, the deciding log lines it writes itself: the STEP_4_6 review terminal and the plan-review `EXEC|exec|done` line at the reap, its own `META|gate-stop` lines (the hold reconcile pass, `HUMAN_HOLD_EXHAUSTED`, `LINEAR_FETCH_FAILED`, `finalize_terminal`) and the merge lines of `run_auto_merge` at STEP_6. With the setting on, three readers decide from those notes: the merge check (`_review_terminal`), the review loop cap (`ITERATION`, never below the notes' count) and the one-stop-per-hold check (`_gate_stop_recorded_for_hold`, for holds created since the current start of fleetd). No step, trigger or route is added, and every line is still written.

## 7. What each transition needs in a managed deployment

Control enforcement, slices E2c and E2d (fleet-controller 0.136.0 and 0.137.0). A managed fleetd asks `enforce.judge` before each worker (`_judged_locked`) and the same rule once more directly before the fork (`_enforce_guard`). Every step below also needs a person's start record of the run and settled facts, and from `STEP_3_5` on no open question. The gate steps (`STEP_2_5`, `STEP_3`) are not judged, and `STEP_6` only for an open question and before a retro worker: when that one may not start, the run ends as `done` without it. A ticket whose pull requests control itself saw merged is not held by a question: the rest of `STEP_5` is left out and the run ends. Any other run ends only when fleetd knows that no question is open, also after the retro worker. Elsewhere this section does not apply.

| Step | Needs | When it is missing |
|---|---|---|
| `STEP_1`, `STEP_1_5`, `STEP_2`, `STEP_2_2` | nothing more | - |
| `STEP_3_5` and every later one | no decision of a person that a reconcile worker of this run was started for and none has worked through, and before the run's first `STEP_4` no such answer at all (0.138.0) | back to `STEP_3_5` for one more worker; after that the run ends with `RECONCILE_NOT_FINISHED` |
| `STEP_4` | an approval that counts for the plan as it is now: the policy's in mode `auto` and for class `simple` in mode `semi-auto`, a person's otherwise, and a person's in every case after a rejection | fleetd writes the policy's. Else a hold of the kind `decision` |
| `STEP_4_5`, `STEP_4_6`, `PR_ITERATE`, `STEP_5`, `STEP_6` | a `STEP_4` spawn record of this run | back to `STEP_3`; to `STEP_3_5` when a person said no after that record |

A decision hold ends on a person's decision that names it: `approve` goes to `STEP_4`, `reject` to `STEP_3_5`. The answer to an open question goes to the step that asked when it was asked after `STEP_4` and the plan is the same, else to `STEP_3_5`. A gate reconcile that ends "held again" goes to `STEP_4`, where the rule asks the person. The entry and reapprove gates still run and can still hold with the kind `gate`, but only for the content they check: since 0.138.0 (pipeline 0.222.0) they ask nobody and read no approval, so a plan and a question are each put to a person once. When `STEP_4` may start, `_stage_follows` moves the ticket's stage to `Ready`; a move that fails stops nothing. Details: `docs/control-recorded-facts.md`, "Who approves".
