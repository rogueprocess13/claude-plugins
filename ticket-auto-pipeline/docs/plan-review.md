# Independent plan review (STEP_2_2)

GitHub #667. Under the ticket-auto router each phase runs as a subagent, and a subagent cannot spawn another agent. The adversarial review that `ticket-appraise-exec` Step 3.6 describes therefore ran inline, in the context that had just written the plan. By default the router now runs that review itself for complex tickets, as its own dispatch step, with a fresh read-only agent.

## The setting

`TICKET_ROUTER_PLAN_REVIEW`, set in the environment the router runs in (for example the `env` block of the tickets project's `.claude/settings.local.json`). Catalog entry: `fleet-controller/features.json`.

| Value | Which tickets get the independent review |
|---|---|
| `complex` (default, also when unset) | Complex tickets only. A simple ticket's STEP_2_2 logs `EXEC\|plan-review\|skip\|` and goes to the gate. |
| `true` | Every ticket, simple ones included. |
| `false` | None. `ticket-appraise-exec` Step 3.6 runs its inline self-review, as before. |
| anything else | Treated as `complex`. The preamble prints a warning on stderr. |

"Complex" is the score in notes.md `## Complexity` (`notes-parse.sh` `get_complexity`), the same value the entry gate reads. Nothing is re-scored. The value is known only after APPRAISE, so the preamble records the scope and `plan-review.sh prepare` applies it after EXEC.

Cost: one extra read-only agent spawn (`ticket-plan-review-agent`) per review round on each complex ticket, plus at most one EXEC re-run when the first round finds a blocker. With `true` the same applies to simple tickets.

The flag is read once per ticket, by `ticket-preamble.sh`, and recorded in the pipeline log:

| Line | Meaning |
|---|---|
| `META\|plan-review\|info\|router` | `complex`: the router runs STEP_2_2 and reviews a complex ticket. `ticket-appraise-exec` skips Step 3.6. |
| `META\|plan-review\|info\|router — every ticket` | `true`: the same, for every ticket. |
| `META\|plan-review\|info\|inline — …` | The flag was not `false`, but the caller does not run STEP_2_2 (a fleetd older than 0.78.0 under phase dispatch). Step 3.6 runs inline as before. |
| no line | `false`. Nothing changes. |

Every later reader asks `lib/plan-review.sh` (`mode`, `scope`), never the environment variable, so a ticket keeps one mode from start to finish. A ticket whose log already has a line keeps it when the default changes.

## What runs

1. STEP_2 (EXEC) writes the plan. In router mode Step 3.6 is skipped and `references/adversarial-review.md` is not read.
2. `detect-resume.sh` reports `PLAN_REVIEW: review` and `RESUME_STEP: STEP_2_2`.
3. `plan-review.sh prepare` skips simple tickets under `complex` (`EXEC|plan-review|skip|`) and writes the reviewer's instructions: ticket workspace, plan artifact, repositories root, result file.
4. The router spawns `ticket-plan-review-agent` (tools: Read, Grep, Glob, Write) on the `ticket-plan-review` skill. It gets no text from the phase that wrote the plan. It writes `plan-review.md` in the ticket workspace and returns one line.
5. `plan-review.sh done` reads that file and decides. No model reads the verdict.

## The rule for findings

The result file lists findings as `### F<n> — <blocker|major|minor|nit> — <title>`, or `None.`.

| Result | Verdict | What happens |
|---|---|---|
| `None.` | PASS | Advance to the entry gate (STEP_2_5). |
| Findings, no `blocker` | WARNINGS | Advance. The findings are appended to `notes.md` under `## Adversarial Review` and recorded as a WARN verifier result, so they travel with the ticket. |
| At least one `blocker`, under the cap | BLOCKED | One loop back: STEP_2 re-runs from `create-artifact` with `plan-review.md` as input, revises the plan, and STEP_2_2 reviews again. |
| At least one `blocker`, cap reached (third BLOCKED in a row) | BLOCKED | `META\|gate-stop\|fail\|ADVERSARIAL_BLOCKED — round N — …`. The pipeline stops. |
| File missing or malformed | none | `META\|gate-stop\|fail\|PLAN_REVIEW_NO_VERDICT`. The next run reviews again. Never a pass. |

The cap is `revise_loop.max_iterations` (3) on STEP_2_2 in `dispatch-table.json`: the number of BLOCKED verdicts since the last passing verdict or `ADVERSARIAL_BLOCKED` gate-stop, counted from the pipeline log. It was 2 until 0.189.0. On SUN-53 and SUN-54 (complex auth tickets) round 2 blocked on a new blocker, not a carried one, and round 3 passed both times, so a cap of 2 stopped plans that were converging.

The verdict records are the ones Step 3.6 writes inline (`EXEC|adversarial-review|done|<VERDICT>`, the `adversarial_review` verifier result, the `ADVERSARIAL_BLOCKED` gate-stop). So the verdict gate in `flow.sh`, `adversarial-override.sh`, `adversarial-rounds.sh` and the failure classification work unchanged. After a stop a person revises the plan and re-runs `/ticket-auto`, or accepts it with `adversarial-override.sh`.

## Resume

`plan-review.sh state <log>` reads the log alone:

| State | When | `detect-resume.sh` |
|---|---|---|
| `off` | no `router` line | unchanged |
| `review` | no verdict yet, or EXEC ran again after a BLOCKED verdict or after a skip that had nothing to judge (complexity not known, no plan artifact) | `STEP_2_2` |
| `revise` | latest verdict BLOCKED, under the cap, plan not revised yet | `STEP_2`, `EXEC_FROM=create-artifact` |
| `stopped` | latest verdict BLOCKED and its gate-stop written | `STEP_2` from `create-artifact` (the existing recovery) |
| `resolved` | latest verdict PASS or WARNINGS, or the review was skipped (a simple ticket's skip for good; any other skip until EXEC runs again) | `STEP_2_5` |

A review agent that died leaves `EXEC|plan-review|waiting|` open; zombie detection closes it and routes back to STEP_2_2.

## fleetd

A ticket-level fleetd worker is the router, so it runs STEP_2_2. fleetd **phase dispatch** runs it too (fleet-controller 0.78.0, pipeline 0.193.0): its preamble call sets `TICKET_PLAN_REVIEW_DISPATCH=fleetd`, so a new ticket's log records `router`, and the supervisor makes the same `plan-review.sh` calls as the router: `prepare` before the reviewer, `done` after it (which judges the result file and closes the bracket), and `revise` before the EXEC re-run of a BLOCKED plan. fleetd routes on the script's answer and never passes a plan with no verdict to the gate: a script that gives no answer ends the run (`PLAN_REVIEW_NO_VERDICT`, or `ROUTER_STEP_UNAVAILABLE` when the script is missing), with the reason in a `META|plan-review|fail|…` line. For a router-marked ticket fleetd also writes EXEC's `EXEC|exec|done` terminal line, which the script reads to tell a revised plan from the one it blocked. A ticket the review stopped at its cap and that is dispatched again goes to EXEC from `create-artifact` and then to a new review. fleetd passes the ticket's workspace as `--ticket-dir`; a workspace it cannot find is a stop, never a skip. The mark is written once: a ticket whose log already says `inline` keeps its inline review. With phase dispatch on and `TICKET_ROUTER_PLAN_REVIEW` unset, a new ticket is therefore marked `router` where it was `inline` before. Roll back both plugins together, or turn phase dispatch off: an older fleetd raises at STEP_2_2 on the new dispatch table. An older fleetd sets no variable and still records `inline`.

## Step 3.6 and ADVERSARIAL_SELF_REVIEW

STEP_2_2 runs after EXEC, so Step 3.6 can never see a finished independent review. It does not need to: in router mode it is skipped (it reads `plan-review.sh mode --log-file …`, which prints `unknown` and exits 3 when given no log path, never `inline`; and a stray `— self-review` verdict is ignored by `plan_review_state` in router mode), and its self-review, with `META|gate-warn|warn|ADVERSARIAL_SELF_REVIEW`, runs only when no independent review will follow: flag `false`, or a caller that does not run STEP_2_2 (`inline`: a fleetd before 0.78.0 under phase dispatch). A simple ticket never runs Step 3.6. So `ADVERSARIAL_SELF_REVIEW` in a log still means no independent reviewer saw that plan.

## Not covered

- The appraise claim check (`ticket-appraise` Step 3.5c, logged `CLAIM_VERIFY_SELF_CHECK`) and the implement code review still run inline: no phase agent can spawn a reviewer.
- With the flag on, the appraisal comment is posted before the review, so it carries no adversarial summary on a first-pass PASS or WARNINGS. The findings are in `notes.md` and `plan-review.md`.
