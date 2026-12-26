# ticket-pr-review

> Reviews a pull request by extracting requirements from its Linear ticket, validating the changed code against those requirements, and posting findings to the PR. Use when the user says "/ticket-pr-review <TICKET-ID>", "review PR for <TICKET-ID>", or "verify <TICKET-ID> against ticket".

## What it does

Performs a ticket-alignment review of a pull request. Fetches the Linear ticket to extract requirements, finds the associated PR via `gh pr list`, diffs the branch against its base, validates each requirement against the actual code changes, runs GitNexus structural impact analysis, and posts a coverage table as a GitHub comment. On pass, checks CI status, scans for conflict markers, and merges via REST API. On gaps, posts findings and applies the `rejected` label so ticket-pr-iterate can bridge to re-implementation.

Each row that is not `✅` carries a severity. Only rows at or above the fix threshold are gaps; the rest are notes, recorded and not fixed in this ticket. See [Severity, gaps and notes](#severity-gaps-and-notes).

## Trigger

**Slash command:** `/ticket-pr-review <TICKET-ID>`

**Natural language:** review PR for <TICKET-ID>, verify <TICKET-ID> against ticket

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket ID | CLI argument | Yes |
| LINEAR_API_KEY | Environment variable | Yes |
| GitHub token | gh CLI / GITHUB_PERSONAL_ACCESS_TOKEN | Yes |
| REPOS_ROOT | CLAUDE.md | Yes |
| --from-auto flag | CLI (set by ticket-auto) | No |
| --from-step flag | CLI (crash recovery) | No |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| Review comment | GitHub PR | Requirements coverage table (`# / Requirement / Severity / Status`), the `**Fix threshold:**` line and the verdict |
| pr-review-rows.tsv | {ticket-dir}/pr-review-rows.tsv | The coverage rows, written in Step 5: `N<TAB>requirement<TAB>status`, plus `<TAB>severity` on a row that is not `✅` |
| pr-review-comment.md | {ticket-dir}/pr-review-comment.md | The rendered comment, exactly as posted |
| Review Notes | {ticket-dir}/notes.md, `## Review Notes` | One block per PR with the note rows of its latest review |
| `META\|pr-review-severity` | Pipeline log | One evidence line per review: threshold, counts, and per row the reviewer's severity and the effective one |
| Linear label | Linear | reviewed or rejected applied |
| PR merge | GitHub | Squash merge via REST API (on pass) |
| pr-review-session.md | {ticket-dir}/pr-review-session.md | Session trace file |

## How it works

```mermaid
flowchart TD
    A[Start: /ticket-pr-review] --> B[Step 1: Fetch Linear ticket]
    B --> C[Step 2: Extract requirements]
    C --> D[Step 3: Find PR via gh pr list]
    D --> E{PR found?}
    E -->|No| STOP1[Stop: no PR]
    E -->|Yes| F[Step 4: Get changed code]
    F --> G[Step 4.5: GitNexus impact]
    G --> H[Step 5: Validate against diff,<br/>write pr-review-rows.tsv]
    H --> V[Step 5.6: pr-review-comment.sh verdict]
    V --> I[Step 6: Post findings,<br/>write Review Notes]
    I --> J{Verdict?}
    J -->|GAPS| K[Step 6a: pr-review-transition.sh<br/>pr-review-fail]
    J -->|PASS| L[Step 6a: pr-review-transition.sh<br/>uat_decide_trigger]
    K --> STOP2[Stop: gaps reported]
    L --> M[Step 6b: pr-merge-gate.sh]
    M --> N{Authorized, checks green,<br/>no conflict markers?}
    N -->|No| STOP3[Stop: blocked]
    N -->|Yes| O[Squash merge via REST API]
```

## Scripts

| Step | Script | Role |
|------|--------|------|
| 5.6 | `lib/pr-review-comment.sh verdict` | Computes the verdict from the rows, once, and writes `META\|pr-review-severity` |
| 6 | `lib/pr-review-comment.sh render` | Renders the findings comment from the same rows and the same rule |
| 6 | `lib/pr-review-comment.sh post` | Posts the rendered comment with REST, up to 3 tries. When every try failed: a `gaps` review stops before Step 6a (`PR-REVIEW\|post-findings\|fail\|comment not posted (3 tries)`, exit 1), because ticket-pr-iterate reads the gaps from the comment; a passed review goes on with one `META\|pr-review-comment\|warn` line. A posted comment is recorded as `META\|pr-review-comment\|info\|{"repo","pr","id"}` (`pr-set.sh comment` does the same for each pull request of a multi-repo ticket); ticket-pr-iterate takes the review by that number |
| 6 | `lib/review-notes.sh write` | Writes or removes the PR's block under `## Review Notes` in notes.md |
| 6a | `lib/pr-review-transition.sh` | Picks and fires the one Review trigger; exit 11 = verdict gate refused |
| 6b | `lib/pr-merge-gate.sh` | Merge authorization, CI buckets, conflict scan, REST merge; fails closed |

## Severity, gaps and notes

The reviewer sets a severity on each row that is not `✅`:

| Severity | Meaning |
|----------|---------|
| `blocker` | Incorrect behaviour, data loss or a security vulnerability |
| `major` | A real gap in the requirement |
| `minor`, `nit` | Worth noting; not fixed in this ticket by default |

Bash (`lib/pr-review-severity.sh`) then applies floors, in this order:

1. A `✅` row has no severity.
2. A missing severity, or a word that is not one of the four, is `major`.
3. A `❌` row is at least `major`.
4. A design row (its text starts with `Design: '`) is at least `major`.

The fix threshold is `PR_REVIEW_FIX_SEVERITY`: the environment first, then the tickets root `CLAUDE.md`, then `major`. A row at or above the threshold is a **gap**. A row below it is a **note**. `PR_REVIEW_FIX_SEVERITY: nit` makes every row that is not `✅` a gap, which was the rule before 0.183.0.

Bash does not check that the reviewer's severity is right beyond the floors. A `⚠️` row marked `minor` is a note. The PR comment and the log line both show it.

## The verdict

Step 5.6 runs `pr-review-comment.sh verdict` once. The agent copies its output; it no longer works the verdict out from the emoji.

| Key | Value |
|-----|-------|
| `VERDICT` | `gaps` when at least one row is a gap, else `pass` |
| `PHASE_VERDICT` | `BLOCK` when a gap row is `❌`, or when the ADR gate of Step 5.5 blocked; `WARN` for any other gap; else `PASS` |
| `MET`, `TOTAL` | `✅` rows and all rows |
| `GAPS`, `NOTES` | Rows at or above the threshold, and rows below it |
| `THRESHOLD` | The resolved threshold. Step 6 hands this value to `render` and `review-notes.sh`, so all three use the same one |

Where the output goes:

| Place | Takes |
|-------|-------|
| Step 5.6 `write_verifier_result` | `PHASE_VERDICT`, `MET`, `TOTAL` |
| Step 6a `pr-review-transition.sh --verdict` | `VERDICT` |
| Step 6b merge | Skipped when `VERDICT=gaps` or `PHASE_VERDICT=BLOCK` |
| Step 7 report | The verdict line of the rendered comment |
| Step 8 phase result | `PHASE_VERDICT` (`BLOCK` when the verdict gate refused the transition) |

A pass can have `MET` lower than `TOTAL`, because a note row is not `✅`. The comment then reads `✅ No gaps to fix — <n> notes recorded`. Two effects follow:

- The phase inspector's "review PASS + critique WARN" finding may appear more often. It is observe only.
- `review_iterations` in `runs.jsonl` is lower for the same code. `review_rule: 2` marks the runs made under this rule.

Nothing in bash checks that the agent copied the verdict faithfully. The router, `detect-resume.sh` and fleetd read the phase result as before. The `META|pr-review-severity` line and the phase result can be compared afterwards.

## Which trigger Step 6a fires

`pr-review-transition.sh` decides; the skill only passes `--verdict`.

- `--verdict gaps` fires `pr-review-fail`. There is no verdict gate on this path.
- `--verdict pass` fires the trigger `uat_decide_trigger` picks, after the `merge_blocked_reason` check.

A "human merge" is any of: autonomy `manual`, an epic `Merge Policy`, or a ticket that is not `simple`.

| UAT Policy | Human merge | Trigger | Result |
|------------|-------------|---------|--------|
| `epic` | No | `pr-review-pass-merge-pending` | Stays in `Review` until the pipeline's own merge is seen, then `Done` |
| `epic` | Yes | `pr-review-pass-merge-pending` | Stays in `Review`; `merge-poll.sh` moves it to `Done` when it sees the merge |
| `per-ticket` (default) | Yes, or a UAT target is set | `pr-review-pass-uat` | `UAT`; with a human merge, a person merges and fires `uat-pass` (refused with exit 11 while the pull request is not recorded as merged) |
| `per-ticket` (default) | No, and no UAT target | `pr-review-pass-merge-pending` | Stays in `Review` until the pipeline's own merge is seen, then `Done` |

Step 6a never fires `pr-review-pass-done`. The merge comes after it (Step 6b, the router's auto-merge or fleetd), and that code reads the checks and may refuse, so a ticket whose pull request is still open must not show `Done`. `merge-poll.sh` fires `merge-observed` (`Review → Done`) when it sees the merge: `pipeline-finalize.sh` runs it once at the end of the run, and fleetd runs it in its sweep. A ticket the pipeline merged is therefore `Done` one poll after the merge, not at the review. If the merge is refused, the ticket stays in `Review`, marked reviewed, until a person merges.

Exit `11` (the script prints `GATE_BLOCKED=true`) means the verdict gate refused the transition: another verifier's FAIL or BLOCK is still the latest. The merge is then skipped and the phase result is `BLOCK`.

## Review Notes

After the comment is posted, Step 6 calls `review-notes.sh write`. It keeps one block per PR under `## Review Notes` in the ticket's `notes.md`:

```
<!-- REVIEW-NOTES pr=42 -->
### PR #42 — 2026-12-04 (fix threshold: major)
- #4 ⚠️ minor — Error message names the field
<!-- /REVIEW-NOTES pr=42 -->
```

A later review of the same PR replaces the block. A review with no notes removes it. The rest of `notes.md` is not changed. When the write fails (for example, the lock on `notes.md` is not free in time), the skill logs `META|review-notes|warn|notes.md not updated` and the review goes on.

No phase creates a ticket from a note. A person decides whether a note becomes work.

## Related skills

- [`/ticket-pr-iterate`](ticket-pr-iterate.md) -- incorporates gap findings back into the plan
- [`/ticket-implement`](ticket-implement.md) -- produces the PR being reviewed
- [`/ticket-flow`](ticket-flow.md) -- applies reviewed/rejected label via flow.sh
