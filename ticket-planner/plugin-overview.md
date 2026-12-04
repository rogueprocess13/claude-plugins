# plugin-overview.md — ticket-planner

Maintainer-facing overview of the ticket-planner plugin. Read this before adding features, modifying the state machine, or debugging planning failures.

## Design philosophy

**Determinism at the boundary.** Bash handles state (log parsing, position derivation, phase transition validation, entity idempotency, dependency acyclicity, confidence computation, spec validation). Agents handle reasoning (appraisal, discovery, architecture, proposal/spec synthesis, review, consensus, ticket body generation). The boundary is absolute — agents never mutate state directly; they write log entries the router reads.

**Stateless routing, copied from ticket-auto.** State lives in an append-only log. The router reads it to derive position. Each phase runs as an isolated agent with no inline reasoning between phases. Resume re-derives position by re-reading the log — zero in-memory state between invocations.

**Generate against the validator.** Every ticket is validated by `planned-ticket-check.sh` before creation. A ticket that fails validation is not created. Confidence is derived deterministically from concrete signals (services identified, symbols resolved, prior art, exploration depth, complexity) — never a uniform constant.

**Idempotency by design.** Every entity-creating phase records intent before the API call, checks existence before creating, and marks completion after success. A crash between intent and creation produces exactly one entity on resume.

## Component inventory

### State management

| Component | File | Role |
|-----------|------|------|
| State log helpers | `lib/planner-state.sh` | Log format, read/write/init, position derivation, phase sequence, transition validation, phase locking, state log repair |
| Phase router | `lib/planner-router.sh` | Reads state log, derives position, dispatches phase agents |
| Phase prompts | `lib/planner-phase-prompts.sh` | Per-phase agent prompt templates with input sanitization |

### Validation and gating

| Component | File | Role |
|-----------|------|------|
| Dependency validation | `lib/planner-deps-check.sh` | Acyclicity (`tsort`), topological sort, missing-target detection, cross-initiative (existing Linear ID) ref exemption |
| Ticket validation | `lib/planner-ticket-validate.sh` | Pre-creation validation, idempotency helpers, post-creation verification, dispatch gate |
| Spec validation | `lib/planner-spec-validate.sh` | Deterministic spec file validation — required sections + parseable Signals JSON |
| Context generation | `lib/planner-context-gen.sh` | Deterministic Planner Context block generation, confidence derivation from 5 concrete signals |

### Goldfish review

| Component | File | Role |
|-----------|------|------|
| Goldfish lens | `lib/planner-goldfish.sh` | Context-withheld review before Review (planner-goldfish-review): due decision per proposal version, prompt and input copy, spawn-list NEXT/APPLY (requested by the Review `pre` gate's `SPAWN` line), result parse, not-run recording, status line, the Consensus block. Flag `PLANNER_GOLDFISH_REVIEW` (default off) |
| Goldfish agent | `agents/goldfish-review-agent.md` | `tools: Read, Grep, Glob, Write`; reads only the proposal copy and the listed repositories; writes `goldfish/review-goldfish.md` |
| Goldfish Crosscheck family | `lib/planner-crosscheck-goldfish.sh` | `GOLDFISH_UNADDRESSED` (warn only): undispositioned blocker/major goldfish findings or a missing status line in consensus.md |
| Code-span Crosscheck family | `lib/planner-crosscheck-codespan.sh` | `CODE_SPAN_EDGE_SPACE` (warn only): an inline code span that starts and ends with a space, which markdown (and Linear) shortens by one space at each end; also run by Specify's self-lint |
| Ticket-body rules and Crosscheck family | `lib/planner-body-template.sh`, `lib/planner-crosscheck-body.sh` | GitHub #773, contract `ticket-body-v2`: every spec declares `## Verify Mode` and (feature, improvement, API work) `## Errors and Edge Cases`; criteria are grouped, tagged `[unit]`/`[live]` and true on the PR branch; Scope lists the Technical Context files; security and identity decisions are `policy` parameters. Blocking: `VERIFY_MODE_INVALID`, `EDGE_CASES_MISSING`. Warn: `SCOPE_TC_MISMATCH`, `AC_COUNT_HIGH`, `AC_UNTAGGED`, `AC_POST_MERGE_STATE`, `SECURITY_DECISIONS_MISSING` |
| Personas | `lib/planner-personas.sh` | planner-persona-panel: finds the persona files of `ticket-auto-pipeline` (configured root, sibling directory, installed path), picks one per authoring phase, renders the `## Your perspective` block that `planner_prompt_for_phase` adds with `PLANNER_PHASE_PERSONAS=true` |
| Review panel | `lib/planner-panel.sh` | Persona reviewers before Review (`PLANNER_PERSONA_PANEL=true`): seat decision (`panel/seats.txt`), one prompt and result per seat and proposal version, parse, not-run recording, the combined goldfish + panel spawn list, the Consensus panel section, the `panel.<ID>` stop rows and the reopen of Consensus on an upheld objection |
| Panel agent | `agents/panel-review-agent.md` | `tools: Read, Grep, Glob, Write`; reads only `panel/input/` and the listed repositories; writes `panel/review-<seat>.md` |
| Panel Crosscheck family | `lib/planner-crosscheck-panel.sh` | `PANEL_UNADDRESSED` (warn only) and `PANEL_STOP_SKIPPED` (blocking: Consensus settled a security or product-owner blocker on its own) |
| UI foundation Crosscheck family | `lib/planner-crosscheck-ui-foundation.sh` | `UI_FOUNDATION_MISSING`, `UI_FOUNDATION_DUPLICATE`, `UI_FOUNDATION_NOT_BLOCKING` (all warn only): with two or more UI specs and no created ticket, the plan has one `ui-foundation` spec that every UI spec is directly blocked by, or one `ui-foundation:existing` statement. The Completed phase lists these warns in `COMPLETED.md` |
| Design map | `lib/planner-design-map.sh` | Bash-written table of screen, design files, spec and ticket per UI spec. A marked block in `specs/INDEX.md` (written at Crosscheck, refreshed with ticket ids at Completed) and the `## Design map` section of `COMPLETED.md`. A design file two specs name is marked; no design reference shows as `missing` |

### Linear integration

| Component | File | Role |
|-----------|------|------|
| Linear API client | `lib/planner-linear-api.sh` | GraphQL API with retry (3 attempts, exponential backoff), issue creation and retrieval |

### Headless Q&A

| Component | File | Role |
|-----------|------|------|
| Artifact Q&A | `lib/planner-artifact-qa.sh` | Answers a client's question back about the plan, read-only. The only planner code that spawns `claude`: its own `claude -p` subprocess, so the sandbox is set by this process and not inherited from a bypass-mode caller |

The sandbox has four layers, so no single CLI flag is load-bearing: a read-only snapshot of `artifacts/` (no links, dot-paths, `answers/` or agent files, size-capped); a restricted argv (`dontAsk`, `--restricted`, `Read,Grep,Glob` only, no MCP, cwd = snapshot, `env -i` allowlist, timeout and budget); a check of the session's `init` message; and a fingerprint re-check after the session. Any failure in layers 3–4 is rc 5 and is never retried. Ungrounded answers are downgraded to a fixed "not in the plan yet" sentence. The script writes only `qa.log` and `qa/<id>.json`, never `artifacts/`, `state.log` or the open question round.

### Re-planning

| Component | File | Role |
|-----------|------|------|
| Re-plan support | `lib/planner-replan.sh` | Regenerate flag detection, feedback ingestion, drift computation, scope restriction, post-replan validation |

### Testing

| File | Coverage |
|------|----------|
| `lib/tests/test-planner-state.sh` | State log read/write/init, position derivation, repair, duplicate detection (12 tests) |
| `lib/tests/test-planner-transitions.sh` | Phase transition validation, lifecycle scenarios (23 tests) |
| `lib/tests/test-planner-integration.sh` | End-to-end: state init → phase transitions → position derivation (28 tests) |
| `lib/tests/test-planner-generation.sh` | Idempotency: intent recording, entity existence, entity creation (23 tests) |
| `lib/tests/test-planner-replan.sh` | Re-plan: flag detection, feedback listing, drift computation, record (29 tests) |
| `lib/tests/test-planner-sanitize.sh` | Input sanitization: bidi chars, injection patterns, length limits (27 tests) |

## Architecture: Stateless Router

```
User invokes /ticket-planner plan "idea"
  → SKILL.md sources planner-state.sh + planner-router.sh
    → planner_state_init "$ID" "$IDEA"
    → planner_run "$ID" "$IDEA"
    → persist invocation config (planner_config_set) — flags become log entries
      → dispatch loop (one process per iteration):
        1. planner_position_derive → current phase
        2. planner_create_gate_check → refuse EpicGen/TicketGen unless authorized
        2a. Crosscheck is bash, not an agent: planner_crosscheck_run runs directly,
            a blocking finding stops the loop immediately (steps 3-5 skipped)
        2b. Refinement is also bash, not an agent (planner-refinement-phase):
            per-ticket deterministic DoR check + dor-semantic-agent scan/audit
            spawns, then planner_refinement_gate stamps the epic and decides
            halt vs. proceed (steps 3-5 skipped)
        2c. At Review, planner_specify_gate scans proposal.md for an open
            NEEDS_HUMAN_DECISION marker or (new initiatives) an open
            ## Parameters row and halts (exit 0, no agent spawned, no phase
            line) until it is answered, deferred or edited away; for those
            initiatives it runs again at Crosscheck (the second stop)
        3. planner_prompt_for_phase → agent prompt, config read back off disk
        4. Spawn isolated agent with prompt
        5. Agent writes state log entries via planner_state_write
        6. planner_should_stop_after → stop at the create gate or an --until
        7. Re-read position → next phase or done
      → plan stops after Crosscheck; resume --create continues
      → Completed → planner_position_derive returns "" → stop
```

### Phase dispatch

| # | Phase | Agent prompt | Key artifacts |
|---|-------|-------------|---------------|
| 1 | Appraisal | `planner_prompt_appraisal` | `appraisal.md` |
| 2 | Discovery | `planner_prompt_discovery` | `discovery.md` |
| 3 | Architecture | `planner_prompt_architecture` | `architecture.md` |
| 4 | Specify | `planner_prompt_specify` | `proposal.md`, `specs/*.md` |
| 5 | Review | `planner_prompt_review` | `review.md` |
| 6 | Consensus | `planner_prompt_consensus` | `proposal.md` (overwritten), `consensus.md` |
| 7 | Crosscheck | *(none — `planner_crosscheck_run`)* | `META|crosscheck` findings in state.log — **last artifact-only phase, gates EpicGen** |
| 8 | EpicGen | `planner_prompt_epicgen` | Linear epic — **first Linear write, gated on `--create`** |
| 9 | TicketGen | `planner_prompt_ticketgen` | Linear tickets, per-ticket `planner/body.md` |
| 10 | Refinement | *(none — bash + two `dor-semantic-agent` spawns per ticket)* | Per-ticket readiness verdicts; epic manifest `dispatch=true` once every child has one |
| 11 | Completed | `planner_prompt_completed` | `COMPLETED.md` |

## Phase merge history

The original design specified 12 phases. Four were merged in implementation:

| Original | Merged Into | Rationale |
|----------|------------|-----------|
| Proposal + OpenSpec | Specify (phase 4) | Proposal and spec writing share the same upstream artifacts; doing them in one pass avoids context loss between phases |
| StoryGen | TicketGen (phase 9) | Stories are always 1:1 with tickets — no separate decomposition step needed |
| Execution | Refinement (phase 10) | Stamping the epic manifest `dispatch=true` is a deterministic operation after every child ticket has a readiness verdict, not a reasoning phase. It lived in TicketGen until planner-refinement-phase moved it to the new Refinement phase, once readiness verdicts — not just ticket existence — became the gate |

The merge reduced phase count from 12 to 10 (11 after planner-refinement-phase added Refinement back as a genuinely new phase) without removing any capability. Phase agents produce all the same artifacts.

## Key design decisions

- **Phase sequence is single source of truth.** `planner_phase_sequence` in `planner-state.sh` is the canonical phase list. Position derivation, transition validation, and the dispatch table all derive from it. There is no second copy to drift.
- **Confidence from signals, not self-assessment.** The LLM writes raw signal values (services count, symbols count, prior art boolean, complexity enum, exploration depth enum). A deterministic bash function computes confidence from these. The LLM never sees its own confidence score — it can't game it.
- **Regenerate is an explicit flag.** Feedback is not read by default. The `Regenerate` flag must be set on the Planner Context block before `replan` will ingest feedback. This keeps planner runs reproducible and feedback ingestion a deliberate act.
- **Creation is authorized separately from planning.** `plan` ends at Crosscheck, the last artifact-only phase; EpicGen is the first Linear write and runs only for an initiative carrying `META|create-authorized|done`, written by `resume <ID> --create`. The default is a constant in the phase sequence rather than a flag, so nothing has to propagate correctly for the safe outcome to hold — and the authorization, being a log entry, survives a crashed router.
- **Parameters are declared once and checked deterministically (planner-specify-parameters).** For an initiative whose Specify started under `META|contract|start|specify-parameters-v1`, proposal.md carries a `## Parameters` registry (key, kind, value, anchored source). Must-ask kinds (policy, rounding, transaction, failure, fixed) with no verified source are asked in the same `SPECIFY_DECISION` round as open outcomes, and again before Crosscheck if Consensus left any open. Crosscheck's parameter family (`planner-crosscheck-params.sh`) then blocks any unit literal in an acceptance criterion or Expected cell that no decided row declares; `PARAM_LITERAL` can only be accepted per literal. Values are not rendered into tickets — specs hold the real values, and the check catches drift before Epic Gen.
- **Data ownership is declared, not inferred (planner-crosscheck-ownership).** Under `META|contract|start|spec-ownership-v1` (written on an initiative's first Specify dispatch only), each spec declares `## Writes` (key, op) and `## Reads` (key, source) tables. Crosscheck's ownership family (`planner-crosscheck-ownership.sh`) blocks on conflicting writers, unsupplied reads, double effect owners and unowned triggers, each accepted one instance at a time (or per current instance with `<CODE>@*`); reads and triggers become `blocked_by` edges in `artifacts/ownership-edges.json`, frozen per consumer once its ticket exists. Nothing is extracted from prose; the tables stay out of ticket bodies.
- **AC preconditions are declared, then checked against the schema (planner-ac-code-precondition; new initiatives, marked `ac-precondition-v1` on their first Specify dispatch).** Each spec's `## Preconditions` table names, per acceptance criterion, the stored starting state it needs (`Key`, Mode `state` or `input`, `null` / `value:` / `number:`, and a `code:` or `spec:` Basis). Crosscheck's family (`planner-crosscheck-ac-precondition.sh`) reads only strong facts from JPA entities and Liquibase XML changelogs in the Discovery-pinned tree, and blocks only when they definitely forbid the state (a NOT NULL column, a missing `STRING` enum constant, a number outside the integer type), accepted one instance at a time or with `@*`. Anything uncertain is counted on one `META|ac-precondition|done` info line, never a finding. A planned schema change in another spec downgrades the block to a warning. The table stays out of ticket bodies.
- **Crosscheck (#178) is the one phase that isn't an agent.** It runs the citation (#172) and cross-ticket propagation (#173) linters as plain bash, writes `META|crosscheck` findings, and stops the loop immediately on a blocking one rather than folding it into the phase-retry budget — a deterministic check re-run against unedited artifacts can't produce a different answer.
- **The epic is made dispatch-eligible by Refinement, not EpicGen or TicketGen.** Every issue the planner creates carries no labels. Dispatch eligibility is the epic manifest's `dispatch` field, a one-way `false`→`true` flag. Refinement's gate (`planner_refinement_gate` in `lib/planner-refinement.sh`) sets it through `stamp_epic_dispatch` only after every child ticket has a deterministic-and-semantic readiness verdict. This prevents fleet-controller from dispatching a partially-created or not-yet-evaluated initiative. (Historical: this flag replaced the retired `state:execution` Linear label, which TicketGen used to apply.)
- **Cross-plugin dependency on `planned-ticket-check.sh`.** The planner does not bundle its own ticket validator. It resolves `planned-ticket-check.sh` from ticket-auto-pipeline via a three-level fallback. This is deliberate — schema drift between planner output and pipeline consumption is a hard stop, not a silent degradation.

## Known sharp edges

See [CLAUDE.md § Known sharp edges](CLAUDE.md#known-sharp-edges) for the current list. Key items:

- Cross-plugin validator dependency (three-level fallback, hard stop on unavailable)
- `planner-artifacts.sh` lives in ticket-auto-pipeline, not planner
- Pipe character in state log message field can truncate naive `cut -f5` consumers
- Stale phase lock blocks resume until PID dies or lock is manually removed
- Prompt phase indices are hardcoded — changing phase sequence requires updating 9 prompt functions
- Phase prompts embed bash inside unquoted heredocs, so every `$`, backtick and trailing `\` intended for the agent's shell must be escaped. An unescaped one executes at prompt-generation time and lands in the prompt blank — this is not covered by type checking or linting, only by `test-planner-lib-root.sh`

## Related plugins

- [ticket-auto-pipeline](../ticket-auto-pipeline/) — Downstream consumer. Reads Planner Context blocks. Its appraise fast-path (`lib/appraise-fast-path.sh`) treats a ticket as planned when the ticket's local manifest exists, then fast-paths it when the block's `Pre-approved` field is `true` or its `Confidence` meets `FAST_PATH_CONFIDENCE_THRESHOLD` (default 0.85). No Linear label is read.
- [fleet-controller](../fleet-controller/) — Dispatch orchestrator. Finds dispatch-eligible initiatives by scanning local epic manifests for `dispatch=true` (`detect_initiative_dispatch` / `fleet_dispatch_initiative`), then dispatches child tickets to ticket-auto workers. No Linear query or label is involved in finding them.
