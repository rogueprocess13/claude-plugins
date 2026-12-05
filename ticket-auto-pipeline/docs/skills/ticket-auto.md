# ticket-auto

> Fully autonomous ticket pipeline — appraise, exec, implement, PR review, merge. Thin stateless router that dispatches to per-phase agents. No inline LLM reasoning between phases. Requires zero user input beyond the ticket ID. In auto mode it stops only for an open question. Use when the user says "/ticket-auto <ID>", "auto <ID>", "process ticket <ID>", or "run ticket <ID> end to end".

## Autonomy modes

In `auto` mode the pipeline stops for a person only when it has a question it cannot answer.

| | `manual` | `semi-auto` | `auto` |
|---|---|---|---|
| Simple ticket at the gate | waits for a person | approved by policy | approved by policy |
| Complex ticket at the gate | waits for a person | waits for a person | approved by policy |
| Open `[needs-human]` question | waits for a person | waits for a person | waits for a person |
| Regression Risk | a person acknowledges it | a person acknowledges it | recorded, not gated |
| Pull request of a complex ticket | a person merges | a person merges | merged by the pipeline when the outcome is Smooth; else a person merges |

A ticket's mode is the strictest one its pipeline log records. A later run can tighten it and never loosen it. Limits of `auto` mode (a recorded risk is in notes.md and the plan, not in the tracker comment; a tracker comment on a policy-approved ticket is read by no one; a project with no required checks has only agent review before a pipeline merge; workers must run with no production credentials) are in the plugin [README](../../README.md#ticket-auto--autonomy-modes).

## What it does

The orchestrator that drives the entire ticket lifecycle from Backlog to Done. It is a thin stateless router: opens the run with one call to `lib/ticket-preamble.sh` (argument parsing, Linear preflight, pipeline log and run identity, branch resolution, autonomy, env file), reads pipeline log state via detect-resume.sh (direct bash invocation, not a Claude agent), dispatches named agent types for each phase, runs deterministic bash gates for approval and coherence checks, and manages retry loops for verification (up to 3 attempts) and PR iteration (up to 3 cycles). Every conditional between dispatches is a deterministic bash comparison -- zero inline LLM reasoning. All state lives in the pipeline log; the router re-reads it before every dispatch decision.

## Trigger

**Slash command:** `/ticket-auto <ID> [--auto|--semi-auto|--manual] [--from-planned] [--branch <name>]`

**Natural language:** auto <ID>, process ticket <ID>, run ticket <ID> end to end

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket ID | CLI argument | Yes |
| Autonomy mode | --auto/--semi-auto/--manual or TICKET_AUTONOMY env | No (defaults to manual) |
| LINEAR_API_KEY | Environment variable | Yes |
| REPOS_ROOT | CLAUDE.md | Yes |
| ISSUE_PREFIX | CLAUDE.md | Yes |
| CLAUDE.md fields | BE_SERVICES, WIKI_ROOT, UAT_URL, LOCAL_URL, etc. | No |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| Pipeline log | ./logs/{ID}-pipeline.log | Full phase-by-phase event stream |
| Heartbeat log | ./logs/{ID}-heartbeat.log | Decisions, fallbacks, gate results |
| Agent output logs | ./logs/{ID}-{phase}-agent.log | Per-phase agent transcripts |
| Ticket workspace | {ticket-dir}/ | Complete investigation and implementation artifacts |
| Linear state | Linear | Ticket advanced through full lifecycle |

## How it works

```mermaid
stateDiagram-v2
    [*] --> Preamble : ticket-preamble.sh
    Preamble --> [*] : preflight fail / gate-stop
    Preamble --> StateDetection
    StateDetection --> STEP_1_Appraise
    STEP_1_Appraise --> STEP_2_Exec
    STEP_2_Exec --> STEP_2_5_GateCheck
    STEP_2_5_GateCheck --> STEP_4_Implement : auto-approved
    STEP_2_5_GateCheck --> STEP_3_5_Reconcile : held→re-approved
    STEP_2_5_GateCheck --> [*] : gate-stop
    STEP_3_5_Reconcile --> STEP_4_Implement : clean pass
    STEP_3_5_Reconcile --> [*] : re-held
    STEP_4_Implement --> STEP_4_5_Verify
    STEP_4_5_Verify --> STEP_4_Implement : fail, retry<3
    STEP_4_5_Verify --> STEP_4_6_PRReview : pass
    STEP_4_6_PRReview --> STEP_4_Implement : gaps, iterate<3
    STEP_4_6_PRReview --> STEP_5_Document : clean
    STEP_5_Document --> STEP_6_Report
    STEP_6_Report --> [*]
```

## Scripts

| Step | Script | Role |
|------|--------|------|
| Prescan gate | `lib/prescan-run.sh gate` / `done` | Late-resume skip, repo walk, freshness check, lock probe; judges the prescan agent's return. The spawn stays in the skill |
| STEP_4 / 4_5 / 4_6 | `lib/router-step.sh post-spawn <PHASE>` | Capture, advisory phase-result parse, verdict recompute (VERIFY), return-completeness gate (IMPLEMENT) |
| STEP_4 / 4_5 / 4_6 | `lib/router-step.sh inspector` / `inspector-done` | Phase inspector context (advisory, `\|\| true`) and its capture |
| STEP_6 | `lib/router-step.sh retro-check` | The five retro-trigger conditions; prints `NEEDS_RETRO` |

## Related skills

- [`/ticket-appraise`](ticket-appraise.md) -- investigation phase agent
- [`/ticket-appraise-exec`](ticket-appraise-exec.md) -- artifact creation agent
- [`/ticket-implement`](ticket-implement.md) -- implementation phase agent
- [`/ticket-verify`](ticket-verify.md) -- Playwright UAT verification agent
- [`/ticket-pr-review`](ticket-pr-review.md) -- PR alignment review agent
- [`/ticket-flow`](ticket-flow.md) -- deterministic state machine executor
- [`/ticket-detect-resume`](ticket-detect-resume.md) -- pipeline log state parser (called as bash)
- [`/ticket-gate-reconcile`](ticket-gate-reconcile.md) -- post-hold comment reconciliation agent
