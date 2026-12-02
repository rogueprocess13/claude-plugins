# ticket-implement

> Full implementation workflow for a Linear ticket that has been approved. Loads the ticket workspace, moves to Ready, sets up branches on affected repos, runs the implementation (simple-fix or openspec), commits, and pushes. PR creation and close-out are gated by /ticket-verify. Use when the user says "/ticket-implement <ID>", "implement ticket <ID>", "start implementing <ID>", or "work on <ID>" after appraisal/approval is done.

## What it does

Executes the implementation plan produced during appraisal. Checks the approval guard (requires `approved` or `rejected` label for UAT rework), identifies the implementation path (simple-fix.md for simple tickets, openspec change for complex), creates branches on all affected repos (branching from develop), runs the code changes, writes and runs tests, performs code review via spawned agent, rates actual complexity against the prediction (Smooth/Rough/Hard), and commits/pushes. Handles verification re-runs by reading remediation briefs from prior failures and appending verification sections to the plan.

**Fixed in issue #363 (OPENSPEC_ARTIFACTS_UNTRACKED):** Step 5.5, immediately after commit + push, asserts the plan artifact (openspec change dir, for complex tickets) is durably tracked in the tickets repo. This is a backstop, not the primary fix — the router commits the change dir before the entry gate (`plan-commit.sh`, #912) — so it only ever warns (`META|gate-warn`, `notes.md`, and the final report) and never gate-stops the pipeline. Since Step 4 `cd`s into a code worktree and nothing downstream `cd`s back, the very first action of the whole skill (before Step 0.6, so it survives a `--from-step` resume) captures `IMPLEMENT_TICKETS_ROOT="$(pwd)"`, and Step 5.5 passes it explicitly via `openspec-tracking-check.sh assert-warn ... --root "$IMPLEMENT_TICKETS_ROOT"` rather than trusting ambient CWD. `assert-warn` also writes the gate-warn and the notes.md entry.

**Reference files (skill-progressive-disclosure):** two parts of the skill live under `skills/ticket-implement/references/` and are read only when their trigger fires. The load condition sits after the Step dispatch table. `rework.md` holds the Step 2.5 REMEDIATION_BRIEF integrity check, the `## Verification #{N+1}` append and Part B (the `--remediation` debugger overlay and the Rework rule). It is read on a rework entry, when notes.md has more `Verification FAIL` entries than the plan has `## Verification #` sections, or on a `detect-path`/`checkout-branch`/`implement` resume while a rework is open. `feedback.md` holds the Step 4c mismatch comment and memory, the wiki errata entry and the CORRECTIONS writes. It is read only when a complexity mismatch or a wiki gap exists. A first attempt with no feedback reads neither. A file that cannot be resolved logs `META|reference-missing|fail` and stops the run. The outcome label, the `implement_tests` verifier result, the mismatch definition, the Part 3 wiki check and the no-halt rule stay in SKILL.md. The deterministic parts are scripts: `lib/remediation-check.sh` (Step 2.5 counts, `REWORK_OPEN`, the brief integrity check), `lib/implement-rate.sh` (the outcome label from fix cycles, discovery rounds and plan deviation) and `lib/implement-feedback.sh` (the outcome trigger, the verifier result, the mismatch decision, the wiki-check line and the CORRECTIONS writes).

**Pre-fix proof (`PRE_FIX_FAILS`: `warn` by default, or `off`).** On a bug ticket (`lib/pre-fix-fails.sh wanted`, through `ticket-type.sh`), once the Step 4b code review is clean and before the commit, the agent reads `references/pre-fix-fails.md`, names the regression test(s) for the bug, and runs `pre-fix-fails.sh check`. The script runs those tests on a temporary tree made of the merge base plus only the ticket's test files, then on the fix, and judges from JUnit XML: `proved` (fails before, passes after), `proved-weak` (errors or does not build before: real but weaker), `unproven <reason>` or `skipped`. It writes one `META|pre-fix-fails` line per repo and never blocks; an `unproven passes-before-fix` lets the agent strengthen the test once. The counts decide whether a later change enforces it.

## Trigger

**Slash command:** `/ticket-implement <ID>`

**Natural language:** implement ticket <ID>, start implementing <ID>, work on <ID>

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket ID | CLI argument | Yes |
| notes.md | {ticket-dir}/notes.md | Yes |
| context.md | {ticket-dir}/context.md | Yes |
| Plan artifact | simple-fix.md or openspec tasks.md | Yes |
| LINEAR_API_KEY | Environment variable | Yes |
| REPOS_ROOT | CLAUDE.md | Yes |
| BE_TEST_CMD | CLAUDE.md | No |
| FE_TEST_CMD | CLAUDE.md | No |
| --from-auto flag | CLI (set by ticket-auto) | No |
| --from-step flag | CLI (crash recovery) | No |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| Code changes | Affected repos | Implemented fix on feature branch |
| Unit tests | Affected repos | New/modified tests for changed logic |
| Outcome label | Linear | Smooth/Rough/Hard applied |
| Commit + push | Remote branch | Changes pushed to origin |
| Wiki errata | WIKI_ROOT flow files | Errata appended whenever a consulted wiki fact turns out wrong or missing — independent of complexity mismatch |
| Feedback memory | claude-mem | Pattern recorded for mismatch analysis (mismatch-gated) |
| Durability warning | notes.md, final report | ⚠️ appended when the plan artifact is untracked in the tickets repo (Step 5.5, #363) |

## How it works

```mermaid
flowchart TD
    A[Start: /ticket-implement] --> B[Step 1: Approval guard]
    B --> C{approved or rejected?}
    C -->|No| STOP1[Stop: not approved]
    C -->|Yes| D[Step 2: Detect path]
    D --> E{simple-fix.md exists?}
    E -->|Yes| F[Mode: simple-fix]
    E -->|No| G[Mode: openspec]
    F --> H[Step 2.5: Verify re-run check]
    G --> H
    H -->|rework entry| RW[Read references/rework.md]
    RW --> I
    H --> I[Step 3: Checkout + branch]
    I --> J[Step 4: Implement changes]
    J --> K[Step 4b: Write + run tests]
    K --> L{Tests pass?}
    L -->|No| J
    L -->|Yes| M[Step 4b: Code review]
    M --> N{Clean?}
    N -->|No| J
    N -->|Yes| O[Step 4c: Rate complexity]
    O -->|mismatch or wiki gap| FB[Read references/feedback.md]
    FB --> P
    O --> P[Step 5: Commit + push]
    P --> Q[Step 5.5: Plan artifact durability check]
    Q --> R{Tracked?}
    R -->|No| S[Warn: notes.md + report, never gate-stop]
    R -->|Yes| T[Step 6: Emit PHASE_RESULT]
    S --> T
```

## Related skills

- [`/ticket-appraise`](ticket-appraise.md) -- produces the investigation notes consumed here
- [`/ticket-appraise-exec`](ticket-appraise-exec.md) -- produces the plan artifact consumed here
- [`/ticket-verify`](ticket-verify.md) -- UAT verification that may trigger re-implementation
- [`/ticket-pr-review`](ticket-pr-review.md) -- PR alignment review after verification
- [`/ticket-flow`](ticket-flow.md) -- outcome label and state transitions
