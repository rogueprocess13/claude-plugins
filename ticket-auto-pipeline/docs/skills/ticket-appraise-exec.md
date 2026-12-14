# ticket-appraise-exec

> Artifact executor for a Linear ticket that has already been investigated by /ticket-appraise. Reads the complexity score from notes.md, creates either simple-fix.md or an openspec change, assigns the ticket in Linear, posts the appraisal comment, and moves to Approve state. Run after /ticket-appraise has fully populated notes.md.

## What it does

Consumes the investigation findings from notes.md and produces the implementation artifact. For simple tickets it writes a concrete simple-fix.md with affected files and step-by-step instructions. For complex tickets it spawns an openspec change via `/opsx:propose`. Runs a regression guard to cross-reference the plan against prior art, and for complex tickets spawns an adversarial review agent to find gaps before implementation begins.

**New in 0.12.10:** For complex tickets, Step 3.7 derives a structured verification plan — determining role scope, navigation paths, expected behaviors, and test data requirements for each acceptance criterion. If any criterion cannot be fully derived, the pipeline pushes back with gate-stop codes (`VERIFY_PLAN_NO_ROLE_SCOPE`, `VERIFY_PLAN_NO_NAV_PATH`, `VERIFY_PLAN_VAGUE_BEHAVIOR`, `VERIFY_PLAN_NO_TEST_DATA`) before implementation starts. Role scope findings go to the project's app knowledge file (`APP_KNOWLEDGE_FILE`, resolved by `lib/app-knowledge-path.sh`): a `role rule` erratum in the wiki's `app/knowledge.md`, or a `## Role Scope Registry` entry in `{TICKETS_ROOT}/app-knowledge.md` when the project has no wiki. Step 3.8 scores verification readiness with `lib/verify-readiness.sh`, the same scorer as the entry gate; it is advisory and never stops the pipeline.

**Fixed in issue #363 (OPENSPEC_ARTIFACTS_UNTRACKED), moved by #912:** the openspec change dir is force-committed into the tickets repo (`lib/openspec-tracking-check.sh commit`) by the router before the entry gate (`lib/plan-commit.sh`, STEP_2_5 `pre_dispatch`), no longer by Step 3.4: the EXEC agent may not commit, so agents skipped it and checked coherence by hand. The commit goes — past any blanket `openspec/` ignore rule, since the tickets repo is this pipeline's designated durable home for the plan of record regardless of that convention. A commit failure is logged as a `gate-warn`, never a gate-stop; `ticket-implement`'s Step 5.5 re-checks tracking at close-out as a backstop. The whole Step 3.4 gate (complexity read, artifact check, `COMPLEXITY_ARTIFACT_MISMATCH` gate-stop and heartbeat) is one call to `lib/appraise-exec-coherence.sh`, which commits nothing. Since #919 a step agents may not run (a database reset, a destructive data command) is planned as a `- [ ] [human]` task, which `return-completeness-check.sh` still counts as open until a person ticks it. Since 0.113.0 the Step 3.8 readiness score is `lib/verify-readiness.sh`, shared with `gate-check.sh` Check 2.6; only the entry gate holds on it.

Posts a summary comment to Linear and moves the ticket to the Approve state.

**Reference files (skill-progressive-disclosure):** three parts of the skill live under `skills/ticket-appraise-exec/references/` and are read only for the complexity that uses them. Step 3 holds the load condition. A simple ticket reads `simple-fix-template.md` (the `simple-fix.md` template and its Completion Checklist rule). A complex ticket reads `adversarial-review.md` (the Step 3.6 reviewer prompt and the round-3 Approach review block) and `verification-plan.md` (the Step 3.7 inputs, derivation steps and push-back triggers). The `--from-step create-artifact` and `verify-plan-derived` resumes read the complex files too. A file that cannot be resolved logs `META|reference-missing|fail` and stops the run. The notes.md `## Verification Plan` schema, the Role Scope Registry write, the Step 5 comment and every gate stay in SKILL.md.

## Trigger

**Slash command:** `/ticket-appraise-exec <ID>`

**Natural language:** (called after /ticket-appraise completes)

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket ID | CLI argument | Yes |
| notes.md | {ticket-dir}/notes.md | Yes (must contain ## Complexity with Score) |
| context.md | {ticket-dir}/context.md | Yes |
| LINEAR_API_KEY | Environment variable | Yes |
| REPOS_ROOT | CLAUDE.md | Yes |
| BE_SERVICES | CLAUDE.md | No |
| --from-auto flag | CLI (set by ticket-auto) | No |
| --from-step flag | CLI (crash recovery) | No |
| `APP_KNOWLEDGE_FILE` (from `lib/app-knowledge-path.sh`: `WIKI_ROOT/app/knowledge.md`, else `{TICKETS_ROOT}/app-knowledge.md`) | Project file (may be missing) | Step 3.7 only |
| test-users.json | Project-local (not bundled; copy from config/test-users.example.json) | Step 3.7 only |
| nav-hints/SKILL.md | Plugin skill file | Step 3.7 only |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| simple-fix.md | {ticket-dir}/simple-fix.md | Implementation plan for simple tickets |
| openspec change | openspec/changes/{name}/ | Design, tasks, and specs for complex tickets — committed into the tickets repo at Step 3.4 (#363) |
| Adversarial review | notes.md (## Adversarial Review) | Gap analysis from adversarial agent (complex only) |
| Regression risk table | notes.md (## Regression Risk) | Conflict detection against prior art |
| **Verification Plan** | **notes.md (## Verification Plan)** | **Per-criterion role scope, nav path, expected behavior, test data (complex only, Step 3.7)** |
| **Role rule** | **`APP_KNOWLEDGE_FILE`: a `role rule` erratum (wiki mode) or `## Role Scope Registry` (tickets mode)** | **Cumulative role scope findings for future appraisals (Step 3.7)** |
| Verification Readiness | notes.md (## Verification Readiness) | Advisory readiness verdict and prerequisite table, written by `verify-readiness.sh` (Step 3.8); the entry gate decides holds |
| Linear comment | Linear ticket | Appraisal summary posted to ticket |
| Linear state | Linear | Ticket moved to Approve + claimed |

## Step flow

```
Step 1   — Load ticket workspace
Step 1.5 — Create task tracker
Step 2.5 — ADR gate check
Step 3   — Create change artifacts (simple-fix.md or openspec change)
Step 3.4 — Complexity-coherence gate
Step 3.5 — Regression guard (cross-reference against prior art)
Step 3.6 — Adversarial review (complex tickets only)
Step 3.7 — Derive verification plan (complex tickets only)     ← NEW in 0.12.10
Step 3.8 — Verification readiness (advisory, never stops)
Step 4   — Check for re-appraisal skip
Step 5   — Post Linear comment
Step 6   — Set Linear state → Approve
Step 7   — Report to user
```

## How it works

```mermaid
flowchart TD
    A[Start: /ticket-appraise-exec] --> B[Step 1: Load workspace]
    B --> C{## Complexity in notes.md?}
    C -->|No| STOP1[Stop: run ticket-appraise first]
    C -->|Yes| D[Step 3: Create artifact]
    D --> E{COMPLEXITY}
    E -->|simple| F[Write simple-fix.md]
    E -->|complex| G[Spawn openspec change]
    F --> H[Step 3.4: Coherence gate]
    G --> H
    H --> I{Artifact matches complexity?}
    I -->|No| STOP2[Gate-stop: MISMATCH]
    I -->|Yes| J[Step 3.5: Regression guard]
    J --> K{COMPLEXITY}
    K -->|complex| L[Step 3.6: Adversarial review]
    K -->|simple| M[Step 3.8: Verification readiness, advisory]
    L --> N{BLOCKED?}
    N -->|Yes| STOP3[Gate-stop: ADVERSARIAL_BLOCKED]
    N -->|No| O[Step 3.7: Derive verification plan]
    O --> P{All criteria verifiable?}
    P -->|No| Q{--from-auto?}
    Q -->|Yes| STOP4[Gate-stop: INSUFFICIENT_INFO]
    Q -->|No| R[Warn user, allow override]
    R --> M
    P -->|Yes| M
    M --> S[Step 4: Re-appraisal check]
    S --> T[Step 5: Post Linear comment]
    T --> U[Step 6: Set Approve state]
```

## Push-back codes (Step 3.7)

These gate-stop codes halt the pipeline when a criterion cannot be fully derived. In `--from-auto` mode the pipeline stops immediately. In interactive mode the user can override and proceed with a partial plan.

| Gate-stop code | Trigger |
|----------------|---------|
| `VERIFY_PLAN_NO_ROLE_SCOPE` | Role scope cannot be determined for any criterion |
| `VERIFY_PLAN_NO_NAV_PATH` | Navigation path cannot be determined for any criterion |
| `VERIFY_PLAN_VAGUE_BEHAVIOR` | Expected behavior uses vague language with no observable outcome |
| `VERIFY_PLAN_NO_TEST_DATA` | Test data is required but no setup mechanism is documented |

## Verification Plan schema (Step 3.7 output)

Written to notes.md under `## Verification Plan`:

- **Metadata:** Date, derived-by, overall role scope
- **Role Scope Assessment table:** Feature area, affected roles, scope type (global/role-specific), confidence (high/medium/low), basis
- **Per-Criterion Verification table:** One row per acceptance criterion with role scope, navigation path, test data needed, expected behavior, and verifiable status

## Role Scope Registry (wiki ingestion)

After successful derivation, role scope findings go to `APP_KNOWLEDGE_FILE`. In wiki mode they are a `role rule` erratum that names the feature area (format in `skills/wiki-maintenance/references/app-knowledge-upkeep.md`), and `wiki-maintenance` folds it in. In tickets mode they are appended under `## Role Scope Registry`:

```
### {TICKET-ID} — {feature area}
- **Role scope:** {global | role-specific: {roles}}
- **Confidence:** {high|medium|low}
- **Source:** verification plan derivation (ticket-appraise-exec Step 3.7)
- **Date:** {today}
```

Duplicate ticket IDs (from re-appraisal) are handled by striking through the old entry. Wiki write failures are non-blocking.

## Related skills

- [`/ticket-appraise`](ticket-appraise.md) — investigation phase (must run first)
- [`/ticket-flow`](ticket-flow.md) — state transitions (called at Step 6)
- [`/ticket-implement`](ticket-implement.md) — consumes the artifact produced here
- [`/ticket-verify`](ticket-verify.md) — consumes the verification plan at test time
- [`/app-knowledge`](app-knowledge.md) — receives role scope registry entries
- [`/nav-hints`](nav-hints.md) — referenced for navigation path derivation
- [`/ticket-gate-reconcile`](ticket-gate-reconcile.md) — handles post-gate-hold re-approval
