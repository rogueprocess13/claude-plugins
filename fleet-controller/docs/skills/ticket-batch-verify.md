# ticket-batch-verify

> Parallel UAT verification for multiple Linear tickets. Spawns one agent per ticket -- each navigates UAT, confirms the fix against acceptance criteria, and reports PASS/FAIL. Use when the user says "/ticket-batch-verify <ID1>, <ID2>, ..." or "batch verify these: <list>". Also supports Linear queries: "/ticket-batch-verify --from project:<name> state:UAT".

## What it does

A fleet-controller skill (`/fleet-controller:ticket-batch-verify`; it was a ticket-auto-pipeline skill before fleet-controller 0.149.0). It needs the `ticket-auto-pipeline` plugin: each agent it starts runs that plugin's `ticket-verify` skill, and the state changes go through its `flow-run.sh`.

Runs UAT verification for multiple tickets in parallel. Resolves ticket IDs (up to 10), spawns one agent per ticket with `--env uat --from-auto` flags, and collects pass/fail results. Each agent auto-derives the test user from the ticket description and resolves the UAT password from `UAT_TEST_PASSWORD` (env or project CLAUDE.md field). On pass, automatically calls `uat-pass` to move the ticket to Done. On fail, posts findings to Linear and calls `uat-fail` to move back to Ready. UAT only -- no localhost support.

## Trigger

**Slash command:** `/fleet-controller:ticket-batch-verify <ID1>, <ID2>, ...` or `/fleet-controller:ticket-batch-verify --from state:UAT` (the short `/ticket-batch-verify` also works)

**Natural language:** batch verify these: <list>

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket IDs or --from query | CLI argument | Yes |
| LINEAR_API_KEY | Environment variable | Yes |
| UAT_URL | CLAUDE.md | Yes |
| ISSUE_PREFIX | CLAUDE.md | Yes |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| Batch trace | tickets/batch-verify-{timestamp}.md | Summary of all pass/fail results |
| Verification reports | Linear comments | Per-ticket pass/fail details |
| Linear state | Linear | PASS -> Done (uat-pass), FAIL -> Ready (uat-fail) |

## How it works

```mermaid
flowchart TD
    A[Start: /ticket-batch-verify] --> B[Step 1: Resolve ticket IDs]
    B --> C[Quick-fetch titles]
    C --> D[Step 2: Spawn parallel agents]
    D --> E[Agent 1: ticket-verify --env uat]
    D --> F[Agent 2: ticket-verify --env uat]
    D --> G[Agent N: ticket-verify --env uat]
    E --> H[Step 3: Collect results]
    F --> H
    G --> H
    H --> I{Per-ticket verdict}
    I -->|PASS| J[flow.sh uat-pass -> Done]
    I -->|FAIL| K[Post findings + flow.sh uat-fail -> Ready]
    J --> L[Step 4: Report summary]
    K --> L
```

## Related skills

- `/ticket-auto-pipeline:ticket-verify` -- individual UAT verification run by each agent (ticket-auto-pipeline plugin)
- `/ticket-auto-pipeline:ticket-flow` -- state transitions (uat-pass, uat-fail) (ticket-auto-pipeline plugin)
