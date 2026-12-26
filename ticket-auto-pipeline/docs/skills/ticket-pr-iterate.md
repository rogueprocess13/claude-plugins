# ticket-pr-iterate

> Incorporates PR review findings back into the implementation plan. Reads the ticket-pr-review comment (or pr-review-session.md), parses gap items, appends a versioned PR Review #N section to the plan artifact, and resets Linear state so ticket-implement can pick up the changes. Use when the user says "/ticket-pr-iterate <ID>", "iterate on PR feedback for <ID>", or "fix review gaps for <ID>".

## What it does

Bridges the gap between PR review and re-implementation. Locates the PR review findings (from the GitHub PR comment or local session file), parses gap items with their requirement numbers and statuses, determines the iteration number, and appends a structured `## PR Review #N` section to the plan artifact (simple-fix.md or openspec tasks.md). Each gap includes a concrete "What needs to change" derived from the requirement and suggested fix. Updates Linear state to Ready with approved label so ticket-implement can process the gaps in a new round.

Only gaps are work. The review comment marks each row that is below the fix threshold with `(note)`; `pr-review-comment.sh parse` tags it `NOTE`, and this skill never plans a change for it. See [Gaps and notes](#gaps-and-notes).

## Trigger

**Slash command:** `/ticket-pr-iterate <ID>`

**Natural language:** iterate on PR feedback for <ID>, fix review gaps for <ID>

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket ID | CLI argument | Yes |
| context.md | {ticket-dir}/context.md | Yes |
| notes.md | {ticket-dir}/notes.md | Yes |
| Plan artifact | simple-fix.md or openspec tasks.md | Yes |
| PR review comment | GitHub PR (via gh pr view) | Yes (falls back to pr-review-session.md) |
| LINEAR_API_KEY | Environment variable | No (only for flow.sh) |
| --from-auto flag | CLI (set by ticket-auto) | No |
| --from-step flag | CLI (crash recovery) | No |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| PR Review #N section | Plan artifact | Structured gaps with implementation steps |
| notes.md update | {ticket-dir}/notes.md | Session log entry |
| Stage | Manifest | Ready + policy approval, reviewed/rejected cleared (no label added) |

## How it works

```mermaid
flowchart TD
    A[Start: /ticket-pr-iterate] --> B[Step 1: Load workspace]
    B --> C[Step 2: Find PR review findings]
    C --> D{PR found?}
    D -->|Yes| E[Fetch review comment]
    D -->|No| F{session file?}
    F -->|Yes| G[Read pr-review-session.md]
    F -->|No| STOP1[Stop: no findings]
    E --> H[Step 2b/2c: pr-review-comment.sh parse]
    G --> H
    H --> I{Verdict?}
    I -->|PASS| STOP2[Stop: no gaps]
    I -->|GAPS| J[Step 3: plan-append-review.sh next]
    J --> K{N > 3?}
    K -->|Yes| STOP3[Stop: manual intervention]
    K -->|No| L[Step 4: plan-append-review.sh append]
    L --> M[Atomic append + heading verify]
    M --> N[Step 5: Update notes.md]
    N --> O[Step 6: flow.sh pr-iterate]
    O --> P[Step 7: Report]
```

## Scripts

| Step | Script | Role |
|------|--------|------|
| 2b | `lib/pr-review-comment.sh fetch`, then `parse` | `fetch --log-file` keeps only the review comment the pipeline posted: the one whose comment number the review recorded in the ticket log (`META\|pr-review-comment\|info`). When the log records none (a review of an older version), only a comment whose author is the pipeline's own GitHub account or `github-actions[bot]`. Any other comment with the review heading is left out, a maintainer's too. `parse` reads the latest one kept: verdict, rows with a `GAP` / `NOTE` / `OK` tag and severity, next steps, `GAPS`, `NOTES`, `THRESHOLD` |
| 3 | `lib/plan-append-review.sh next` | Resolves the plan artifact and the next iteration N; exit 4 past 3 iterations |
| 4 | `lib/plan-append-review.sh append` | Appends the PR Review #N section atomically and logs `iterate-plan` |

## Gaps and notes

- **Work list.** Step 2c takes the `ROW` lines that `parse` tagged `GAP`. A `NOTE` row is already recorded in the ticket's `notes.md` by the review; this skill does not plan a change for it.
- **`parse` does not read the environment.** A row is a note only when its Severity cell in the comment ends in `(note)`. So the threshold that counts is the one the review used, even when `PR_REVIEW_FIX_SEVERITY` changed afterwards.
- **A comment in the old format** (no Severity column, written before 0.183.0) is read with every row that is not `✅` as a gap. That was the old rule.
- **The session file fallback.** When there is no PR and the skill reads `pr-review-session.md`, every row found there is a gap.
- **`GAPS`** counts gap rows only. A review that has notes and no gaps has a passing verdict, and this skill stops with "no gaps".

## Related skills

- [`/ticket-pr-review`](ticket-pr-review.md) -- produces the review findings consumed here
- [`/ticket-implement`](ticket-implement.md) -- processes the gaps in a new implementation round
- [`/ticket-flow`](ticket-flow.md) -- resets Linear state via pr-iterate trigger
