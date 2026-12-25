# State Log Format

Shared format spec for ticket-planner state logging. Phase agents write progress entries to the state log so the router can derive position and resume after interruption. Same pipe-delimited convention as ticket-auto's pipeline log.

## Format

```
ISO|PHASE|STEP|STATUS|MSG
```

Pipe-delimited, no escaping. `ISO` = UTC timestamp from `date -u +%Y-%m-%dT%H:%M:%SZ`.

## Usage

Phase agents write entries via `planner_state_write` from `planner-state.sh`:

```bash
source "${CLAUDE_PLUGIN_ROOT}/lib/planner-state.sh"
planner_state_write "${initiative_id}" "Appraisal" "scope" "start" "Interpreting idea"
# ... do work ...
planner_state_write "${initiative_id}" "Appraisal" "scope" "done" "Scope summary written"
```

Direct writes (without `planner_state_write`) bypass duplicate detection, atomic flock, and pipe sanitization — avoid them.

A `done` for a phase and step whose last line is already `done` is a duplicate: it is not written, and `planner_state_write` returns **3** with a
`duplicate done for <Phase>/<step> not written (rc 3)` message on stderr (seam-bash-derives, rehearsal F70). Write a `start` line first to record a new run.

**Messages are for people.** No script reads a count or list out of the message of a line an agent writes; a value a check needs is derived by bash
from the artifacts into `artifacts/phase-results/<phase>.json` (for Specify, `specify.json`: the spec slugs on disk when Specify finished; for
Consensus, `consensus.json`: each finding's disposition from consensus.md's `### <id> — … — <disposition>` headings — no file when they cannot be
read). `COMPLETED.md` takes the epic id and the ticket ids and count from the intent files and the epic manifest, so the `META|ticketgen` lines
below are free text. Prompt-written lines whose message a script still reads: `EpicGen|create|done` `EPIC_ID=` (`planner_epic_id`,
`planner_ticketgen_generated_ts`), `META|adr-gate|fail` (`planner_adr_gate_blocked`) and `META|discovery|repo-ref`
(`planner_crosscheck_repo_refs`); `test-planner-corpus.sh` keeps that list.

## Statuses

| Status | Meaning |
|--------|---------|
| `start` | Step began |
| `done`  | Step completed successfully |
| `fail`  | Step failed — will be re-executed on resume (not terminal) |
| `skip`  | Step skipped (not applicable, terminal) |

`fail` is explicitly non-terminal. On resume, a phase that ended with `fail` is re-executed. Only `done` and `skip` advance to the next phase.

## Phases & Steps

Each phase has one primary step. Agents may write additional `start`/`done` pairs for sub-steps.

### Appraisal
`scope` — interpret idea, establish scope, identify affected services

### Discovery
`explore` — trace code paths, resolve symbols, find prior art

### Architecture
`design` — evaluate alternatives, select approach, write ADR

### Specify
`synthesize` — write proposal, per-ticket specs, signals JSON blocks

When no source states a business outcome, Specify writes `**Outcome:** NEEDS_HUMAN_DECISION — <question>` under a `### O<n>` heading of proposal.md's `## Business Outcomes`, then `done` as usual (planner-specify-waiting-on-human). The decision gate (`planner_specify_gate`, `lib/planner-specify-decisions.sh`) runs when the dispatch loop is about to dispatch Review (SKILL.md step 1c). With an open decision it halts the loop with `exit 0` and writes **no phase line** — no new status, and derivation still reads `Review`. An answer or a defer (`resume --answers`, binding `specify-answer:O<n>`) substitutes the marker line in proposal.md, one line for one line; so does a hand edit. The next gate call then finds nothing open and Review runs. Only `META|specify-gate` and `META|specify-answer` lines (below) record any of this.

**Parameters (planner-specify-parameters).** For a contract initiative — one whose log holds `META|contract|start|specify-parameters-v1`, written once when Specify is about to be dispatched — Specify also writes a `## Parameters` table in proposal.md (`Name | Key | Kind | Default | Value | Source`). The same gate counts an open parameter row as an open decision, so one `SPECIFY_DECISION` round asks both. It runs a second time when Crosscheck is about to be dispatched, for contract initiatives only, to catch rows and markers that Consensus added or reopened; that halt says it is a second stop. An answer (binding `specify-param:<key>`) rewrites the row line with Source `human:r<N>:<role>` and writes a `META|specify-param` line. Legacy initiatives (no marker) never get the second stop or the parameter rows.

### Review
`critique` — find gaps, risks, feasibility issues

`panel-uphold` — not written by the Review agent (planner-persona-panel). When a person answers a `panel.<ID>` parameter row with `uphold` and consensus.md does not mark that finding `accepted`, answer intake writes `Review|panel-uphold|start|<ids>` and `Review|panel-uphold|done|<ids> upheld by the owner: …`. The latest completed phase is then Review, so `planner_position_derive` returns Consensus and the loop runs it again. Written at most once per finding id.

### Consensus
`resolve` — address review findings, finalize proposal

**Owner questions (planner-consensus-questions-stop).** When `PLANNER_CONSENSUS_QUESTION_STOP` is `true` at the first Consensus dispatch (no `|Consensus|{step}|done|` line yet), the router writes `META|contract|start|consensus-questions-v1` before the agent runs. For such an initiative bash types each top-level bullet of consensus.md's `## Open Questions` as `- OPEN_QUESTION: {text} — Answer: PENDING` after Consensus. When Crosscheck is about to be dispatched, an unanswered question, or an owner answer not yet marked applied, halts the loop with `exit 0` and writes **no phase line** — derivation still reads `Crosscheck`. An answer through `resume --answers` (binding `consensus-answer:question:{n}`) adds a `META|consensus-answer` line (below); a hand edit in consensus.md adds nothing. Without the marker, nothing here changes.

### Crosscheck
`check` — run the citation ([#172](https://github.com/willard-pro/claude-plugins/issues/172)) and cross-ticket propagation ([#173](https://github.com/willard-pro/claude-plugins/issues/173)) linters; `fail` means at least one blocking finding, not an agent crash (see `META|crosscheck` below). The `done` message is `clean ({W} warn, {A} accepted) units=…` and the `fail` message `{B} blocking finding(s), {W} warn, {A} accepted — see META crosscheck entries units=…`. The trailing `units=` field (planner-halt-recall) is one whitespace-free token, `<check>:<n|UNTESTED>` pairs joined by commas, one per blocking check in `PLANNER_CROSSCHECK_UNIT_CHECKS` (`planner-crosscheck-units.sh`): how many units that check judged, `UNTESTED` for none. It is a measurement only and never changes the verdict. Logs written before it carry no field; `planner_crosscheck_units_latest` returns 1 for them
`testdata-synth` — test-data synthesis (planner-test-data-derivation), written after `check|start` and before any check family: `start`, then `done` with `{N} TD spec(s), {M} need(s)`. On failure there is no `fail` line (it would count as a phase failure); the `start` stays unclosed and each problem is a blocking `META|crosscheck|fail|TEST_DATA_SYNTH_FAILED …` finding. `planner_position_derive` ignores these lines

### EpicGen
`create` — create Linear epic with idempotency guard
`branch-directive` — decide and optionally append shared-branch directive to epic description

### TicketGen
`validate` — pre-creation dependency and spec validation
`create-gate` / `team` — create-gate re-check, team resolution (`fail` only — no `done` line, per-ticket progress is `META|ticketgen|…` below)
`verify` — post-creation verification (`planner_verify_tickets`). The **only** phase-named line TicketGen ever writes with status `done` — `fail` on a missing manifest, retried. Per-ticket generation progress (start/step/done) moved to `META|ticketgen|…` (planner-refinement-phase) so a verify failure can never hide behind an earlier `generate|done` line the way position derivation's "stop at the first done" rule used to let it. **Retired**: `dispatch-gate` — this phase no longer stamps the epic manifest's `dispatch` flag (historically the `state:execution` label); see Refinement below

### Refinement
Not an agent phase — driven by the dispatch loop as bash (`lib/planner-refinement.sh`), like Crosscheck. Writes no `start`/`fail` lines of its own; progress is `META|refinement|…` (see below) and the single terminal line:

`gate` — `done` once every child ticket has a deterministic-and-semantic readiness verdict *and* every one is ready (stamps the epic manifest `dispatch=true`); `skip` when the initiative is legacy (its log already carries the retired `TicketGen|dispatch-gate|done` line) — the epic is still stamped if not already, and the run advances straight to Completed. **A halt writes neither `done` nor `fail`** — only `META|refinement-gate|fail` (see below) — so `planner_phase_fail_count` never counts a halt as a retry, and `planner_position_derive` (which skips `META` lines) keeps returning `Refinement` until every child is ready.

### Completed
`summarize` — write completion summary, verify handoff readiness

## META Pseudo-Phase

`META` is a pseudo-phase for metadata entries outside the phase sequence:

| Step | Description |
|------|-------------|
| `schema` | Schema version declaration (must be first line: `META|schema|start|1`) |
| `initiative-id` | Initiative identifier |
| `idea` | The original business idea (pipes/newlines sanitized) |
| `intent` | Accepted grill-me intent: readiness, recommendation, seal hash. Written by `planner_intent_record` only when `artifacts/intent.md` passes the seal check and carries that hash |
| `replan` | Re-planning event: trigger, feedback runs, drift summary, counts (written as `replan-start`/`replan-drift`/`replan-result`, see `replan-readiness-gaps` below) |
| `replan-readiness-gaps` | readiness-feedback-loop. Written unconditionally by `planner_replan_record` between `replan-drift` and `replan-result`: the aggregated `summary.readiness_gaps` across every ingested feedback file (gate-stop counts, per-code breakdown, affected tickets), or the literal `none` when the sum carries no gaps. Report-only — surfaces `fleet-controller`'s readiness-gap scan for an operator to read; never changes regeneration logic (confidence adjustment, ticket selection, dependency validation) |
| `crosscheck` | One Crosscheck finding. `fail` = blocking (`{CODE} {message}`, blocks EpicGen — [#176](https://github.com/willard-pro/claude-plugins/issues/176)); `warn` = non-blocking (`info {CODE} {message}`); `accepted` = operator override via `resume <ID> --accept CODE:"reason"` (`{CODE} {reason}` when written at parse time, `{CODE} {message}` when a still-occurring finding is confirmed non-blocking on a later run — [#222](https://github.com/willard-pro/claude-plugins/issues/222)). `PARAM_LITERAL` is accepted per literal only: `--accept PARAM_LITERAL@{slug}:"{literal}"` writes `PARAM_LITERAL@{slug}={canonical} {literal}`, and a matching finding is written `accepted` as `PARAM_LITERAL@{slug}={canonical} {message}` — the instance token first, never the bare code, so no reader takes it for a code-wide accept. The four ownership instance codes (planner-crosscheck-ownership) work the same way: `OWN_MULTI_WRITER@{key}`, `OWN_MULTI_FIRE@{key}`, `OWN_NO_WRITER@{slug}/{key}`, `OWN_TRIGGER_UNOWNED@{slug}/{key}`, each record `{token} {reason}`; so does `AC_PRECONDITION_UNREACHABLE@{slug}/{key}/{requires}` (planner-ac-code-precondition; `{requires}` is `null`, `value={v}` or `number={n}`). A wildcard `--accept {CODE}@*:"{reason}"` writes one `accepted|{token} {reason}` line per distinct instance in the latest attempt, never a `{CODE}@*` line. One entry per finding, written by `planner_crosscheck_run` in `lib/planner-crosscheck.sh` |
| `project-gate` | Epic Gen's project gate stopped the phase (`planner_project_gate_check`, `lib/planner-project-gate.sh`). `warn` only: `no project configured but team project '{name}' matches this initiative — confirm with --project '{name}' or opt out with --no-project`. Deliberately not an `EpicGen\|…\|fail` line: the gate is deterministic, so the stop is not a failed attempt and does not count toward `PLANNER_MAX_PHASE_RETRIES`. `planner_project_gate_held` reads it back: the stop stands while this line is the latest project line (no later `EpicGen\|project\|…`) and neither `linear-project` nor `no-project` is set; the dispatch loop then halts after the agent (`planner_dispatch_gate post`, rc 3) and the stop describer reports `PROJECT_GATE`. A log written before this line existed holds `EpicGen\|project\|fail` instead, which the describer still reads |
| `adr-gate` | Architecture phase's ADR gate verdict (adr-governance-gate). `fail` = a blocking verdict (`{VERDICT} ADR_ID={id}`, one of `CREATED_PROPOSED`\|`SUPERSEDE_REQUIRED`\|`CONFLICT`) — halts the dispatch loop via `planner_adr_gate_blocked` in `lib/planner-adr-gate.sh`, mirroring the `crosscheck` halt above; the planner has no human-hold infrastructure, so there is no `waiting` status here the way `ticket-auto-pipeline`'s pipeline log has for `human-hold`. `NOT_ARCHITECTURAL`/`GOVERNED` verdicts write nothing here — the phase's own `Architecture\|design\|done` line is sufficient. Written by the Architecture phase agent per `planner-phase-prompts.sh` § 4.5 |
| `ticketgen` | TicketGen's per-ticket generation progress (planner-refinement-phase) — `start`/`step`/`done`, e.g. "Generating N planned tickets" / "Created TICK-1: \<title\>" / "N tickets created, M skipped, K failed validation" — free text for people: no script reads these messages (COMPLETED.md reads the intent files). Never a phase-named line — see TicketGen's own `verify` step above for why |
| `refinement` | Refinement's per-ticket progress and the legacy-skip marker (planner-refinement-phase). `skip\|legacy` when the initiative predates this change; otherwise informational progress as each ticket's deterministic/semantic pass completes. Written by `lib/planner-refinement.sh`. Three more shapes (planner-refinement-convergence): `step\|<TID> body adopted from Linear [<old8>→<new8>]` — Linear changed and `body.md` did not, so `body.md` took the Linear text and the baseline moved (old/new = first 8 hex of the baseline hashes); `warn\|<TID>: Linear read failed (<n>/<max>) — body drift not checked` per failed drift read, ending `— BODY_UNVERIFIED` once `<n>` reaches `PLANNER_REFINEMENT_DRIFT_MAX_FAILS`; and `warn\|policy override <TID> structural=<a,b,…> [audit_demotable=<…>] [<hash8>]` when the verdict's stored policy snapshot records an overridden `DOR_SEMANTIC_STRUCTURAL_CODES` or `DOR_AUDIT_DEMOTABLE_CODES` list (either part may appear alone), at most once per ticket per body hash |
| `human-hold` | One answered question round (planner-headless-questions). `start` then `done`, both `round={N} sha={sha256 of the answers file}`, written by `planner_answers_apply` (`lib/planner-answers.sh`) for `resume <ID> --answers <file>`: `start` before the bindings are applied, `done` after — always the last line the intake writes. The count of `done` lines is how `planner-stop-describe.sh` numbers the next round (`ROUND` = count + 1), and the `done` line is the replay key: the same file again is a no-op, a different file for the same round is refused. The `start` line also lets a later round's `done` past duplicate-done suppression |
| `consensus-answer` | One headless answer to a cited-artifact question ([#515](https://github.com/willard-pro/claude-plugins/issues/515)). `step`, `cited:{n} {answer} (round {N}, by {who})`, written by `planner_answers_apply` after `planner_cited_answer_set` rewrites the `Answer:` field of consensus.md's `n`th `CITED_ARTIFACT:` question, between that round's `human-hold` `start` and `done`. Audit only; Crosscheck reads the answer from consensus.md. Also `testdata:{slug} [{hash8}] {answer} (round {N}, by {who})` for a `TEST_DATA_IMPLIED` answer, written after `planner_testdata_answer_set` writes the `TESTDATA_CONFIRM` line. Also `question:{n} keep\|changed\|applied (round {N}, by {who})` for an owner question (planner-consensus-questions-stop): `keep` kept the plan default, `changed` is an owner answer that differs from the plan, `applied` marks such an answer applied. Written **before** `planner_consensus_questions_answer_set` rewrites consensus.md's `n`th `OPEN_QUESTION` line, and it never carries the answer text; recovery requires it before closing a round |
| `specify-answer` | One headless answer to a Specify business decision (planner-specify-waiting-on-human). `step`, `O{n} [{hash8}] answered\|deferred (round {N}, by {who}, {role})`, written by `planner_answers_apply` between that round's `human-hold` `start` and `done`, after proposal.md's marker line is replaced. **The answer text is deliberately not logged here**, unlike `consensus-answer`, which logs its closed-vocabulary value: a business decision is free text from a client, and it lives only in proposal.md and `artifacts/answers/round-{N}.json`. Do not add it "for consistency". Recovery reads these lines: a round with `start`, a `specify-answer` line for every answer and each rendered line already in proposal.md, but no `done`, gets its `done` on replay |
| `specify-param` | One headless answer to a `## Parameters` row (planner-specify-parameters). `step`, `{key} answered (round {N}, by {who}, {role})`, written by `planner_answers_apply` between that round's `human-hold` `start` and `done`. Like `specify-answer`, it **never carries the value**: the value lives only in proposal.md's row and in `artifacts/answers/round-{N}.json` (which also stores the `question` and `suggestion` the person saw). Recovery reads these lines the same way |
| `contract` | `start` only: the artifact contract version an initiative was planned under. `test-data-source-v1` is written by `planner_state_init`. `specify-parameters-v1` is written once by `planner_params_contract_mark` when Specify is about to be dispatched for the first time — no `Specify` `done` line and no `artifacts/specs/*.md` yet (never by `planner_state_init`, and never on a re-dispatch, so an initiative that ran Specify before the change stays legacy): it turns on the `## Parameters` registry, the second Specify stop before Crosscheck, and the Crosscheck parameter family. `spec-ownership-v1` (planner-crosscheck-ownership) turns on the `## Writes`/`## Reads` family, the ownership edges step and the `ownership-findings` describer note; `planner_ownership_contract_mark` writes it once, on the same first Specify dispatch, right after `specify-parameters-v1`. `ac-precondition-v1` (planner-ac-code-precondition) turns on the `## Preconditions` family, the `ac-precondition-findings` describer note and the draft-revise Preconditions projection check; `planner_acpre_contract_mark` writes it once, on the same first Specify dispatch, right after `spec-ownership-v1` `ticket-body-v2` (GitHub #773) is written last on that same first Specify dispatch by `planner_body_contract_mark`; it turns on the Crosscheck ticket-body family (`VERIFY_MODE_INVALID`, `EDGE_CASES_MISSING` and five warn codes). `consensus-questions-v1` (planner-consensus-questions-stop) is written once by `planner_consensus_questions_contract_mark` at the first Consensus dispatch, and only when `PLANNER_CONSENSUS_QUESTION_STOP` is `true` then; it turns on typed Open Questions, the owner-question stop before Crosscheck and the Consensus prompt rule. `open-gap-overlap-v1` (planner-open-gap-overlap) is written by `planner_params_gap_contract_mark` last on the first Specify dispatch, after `ticket-body-v2`, and only when `PLANNER_OPEN_GAP_OVERLAP` is `true` then; it turns on the Open Gaps rule in `planner_params_scan` and the `open-gap` warn lines below. `decisions-section-v1` (planner-decisions-report) is written by `planner_decisions_contract_mark` at a `pre … Crosscheck` dispatch, only when `PLANNER_DECISIONS_SECTION` is `true` then and no `Crosscheck\|check\|start` line exists yet. The Crosscheck lib writes that start line after `pre`, so a flag set during a gate halt before Crosscheck first starts still takes effect at the next `pre`. The marker turns on the `## Decisions` ticket-body section, the epic's `## Initiative decisions` section and the create gate's `Decisions:` counts line. It adds no log line of its own. |
| `ownership-edges` | `done` only: `{n} edge(s)`, written by `planner_crosscheck_run` for a `spec-ownership-v1` initiative after `artifacts/ownership-edges.json` is written (or removed, at 0 edges), right after the `testdata-synth` sub-step and before the first check family. Not a `Crosscheck\|{step}` line, so position derivation ignores it. A write failure writes no line and the blocking finding `OWN_EDGES_FAILED`. A legacy initiative gets neither |
| `ac-precondition` | `done` only, one per Crosscheck run of an `ac-precondition-v1` initiative: `{c} checked, {u} unchecked, {p} planned, {i} input[: {details}]`, written by `planner_crosscheck_ac_precondition` (`lib/planner-crosscheck-ac-precondition.sh`) before that run's AC precondition findings. `{details}` lists up to 300 characters of `{slug}/{key} ({reason})` for unchecked rows (a not-found entity or field names up to three nearest names), then ` and {n} more`. Unchecked rows are never findings. The step is in `PLANNER_REPEATABLE_META_STEPS`, so every run's line is kept. Not a `Crosscheck\|{step}` line, so position derivation ignores it. A legacy initiative gets none |
| `goldfish` | The goldfish review lens (planner-goldfish-review), one run per proposal version `{sha12}` (first 12 hex of proposal.md's sha256). `skip`: `{sha12} DISABLED` (`PLANNER_GOLDFISH_REVIEW` off). `start`: `{sha12} attempt={n}`. `warn`: `{sha12} attempt={n} {reason}` (a failed first attempt; the run stays due). `done`: `{sha12} findings={N} bm={blocker and major ids, comma-joined, or -}[ capped]`. `fail`: `{sha12} NOT_RUN {reason}`, reasons `no-result`, `malformed:{why}`, `contaminated:{path}`, `no-proposal`, `proposal-changed`; never a phase failure. Repeatable (`PLANNER_REPEATABLE_META_STEPS`): every version's lines are kept. Written by `lib/planner-goldfish.sh`; position derivation ignores it |
| `panel` | The review panel (planner-persona-panel), one run per proposal version `{sha12}` and seat (`product-owner`, `architect`, `qa-engineer`, `security`, `developer`). `skip`: `{sha12} DISABLED` (`PLANNER_PERSONA_PANEL` off), `{sha12} NOT_AVAILABLE` (no persona files), `{sha12} NO_PROPOSAL` or `{sha12} NO_SEATS`. `start`: `{sha12} {seat} attempt={n}`. `warn`: `{sha12} {seat} attempt={n} {reason}` (a failed first attempt; the seat stays due). `done`: `{sha12} {seat} findings={N} bm={blocker and major ids, or -} blockers={blocker ids, or -}[ capped]`. `fail`: `{sha12} {seat} NOT_RUN {reason}`, reason one of `no-persona`, `no-result`, `malformed:{why}`, `contaminated:{path or foreign-id:ID}`, `proposal-changed`. A `fail` here is never a phase failure. Repeatable (`PLANNER_REPEATABLE_META_STEPS`): every version's lines are kept. |
| `ui-foundation` | `warn` only (planner-ui-foundation-and-design-map): `planned-ticket-body-check.sh not found (install ticket-auto-pipeline) — the UI foundation check did not run`, once per Crosscheck run while the file is missing. Its own step, so no reader counts it as a Crosscheck finding. The family's findings themselves are `crosscheck` `warn` lines (`info UI_FOUNDATION_MISSING …`, `info UI_FOUNDATION_DUPLICATE …`, `info UI_FOUNDATION_NOT_BLOCKING …`); the Completed renderer lists those of the latest Crosscheck run in `COMPLETED.md` |
| `design-map` | `warn` only (planner-ui-foundation-and-design-map): the design-map block of `specs/INDEX.md` was not written. The message names the cause: a `ticket-auto-pipeline` file that was not found (`design-ref.sh`, `planned-ticket-body-check.sh`), a begin marker with no end marker, or a failed write. Never a finding; the Crosscheck result is unchanged |
| `persona` | `skip` only (planner-persona-panel): `NOT_AVAILABLE …` once per initiative when the persona files of `ticket-auto-pipeline` cannot be found, and `{Phase} NOT_AVAILABLE …` when the persona file of one authoring phase is missing. The prompts are then unchanged. |
| `specify-gate` | `warn` only: `{n} NEEDS_HUMAN_DECISION line(s) not asked: L{no} {reason}, … [proposal {sha8}]`, reason one of `outside`/`heading`/`duplicate`/`variant`/`prose`, or `param` for an invalid `## Parameters` row of a contract initiative (valid rows are skipped). Written by `planner_specify_gate` when proposal.md holds the token outside a well-formed marker, so the operator can see a decision the gate did not ask. At most once per proposal sha8. The line itself never blocks; a `variant` line under a `### O<n>` heading with no marker the scan takes is also a stop of the gate (`planner_specify_decisions_unasked`). The gate writes nothing else except the `open-gap` lines below |
| `open-gap` | `warn` only, `open-gap-overlap-v1` initiatives only (planner-open-gap-overlap): `<CODE> <detail> [proposal {sha8}]`. `OPEN_GAP_SKIPPED unresolved`: grill-me's `grill-seal.sh` was not found, so the rule is skipped and no row changes. `INTENT_UNVERIFIED <reason>`, reason `missing`, `edited` or `mismatch`: `artifacts/intent.md` did not verify, so every `architecture:`/`appraisal:`-anchored must-ask row is asked, at most 5. `OPEN_GAP_CAP <n> not asked: <key>,…`: more than 5 rows overlap an Open Gap; the rest keep their anchored status and are listed. Written by `planner_specify_gate` (`_planner_open_gap_tripwire`), each code at most once per proposal sha8. Never blocks |
| `initiative-abandoned` | `done` only: `<reason>`, written by `planner_initiative_abandon` after the initiative's Linear issues were cancelled. Cross-initiative Crosscheck checks (`planner-crosscheck-contracts.sh`) skip an initiative carrying it, so a re-plan of the same idea is not compared against its cancelled predecessor. One-way |
| `base-branch-source` | Where the Branch Directive base came from (planner-base-branch-config). `done`: `detected:<repo>=<branch>[,...]` (the value is also persisted as the `base-branch` config key) or, with no Discovery repo-ref, `project` (base: the project's `BASE_BRANCH`) or `default` (base `develop`). `fail`: `<CODE> <detail>`, CODE one of `BASE_BRANCH_AMBIGUOUS`/`BASE_BRANCH_UNRESOLVED`/`BASE_BRANCH_INVALID`, written by `planner_base_branch_resolve` when Epic Gen's prompt cannot render. Not written for an explicit base. A repo listed in `REPO_ENV_BRANCHES` (an environment repo) is never named: it takes no part in the detection or the check |
| `uat-policy-decision` | `done`: `policy=<p> reason=<explicit\|td-spec\|chain\|none\|error>`, Epic Gen's UAT policy decision (planner-ac-coverage-and-epic-uat). Separate from the `uat-policy` config key, so a resume never reads a decision back as the operator's choice |
| `refinement-gate` | `fail` = at least one child is not ready (`{n} of {m} not ready`, plus `, <u> not evaluated (harness error)` when some are), or `HARNESS_ERROR <u>/<m> unevaluated: <TID,...>` when more than `PLANNER_REFINEMENT_UNEVALUATED_MAX_SHARE` (default 0.25) of the children could not be judged, or the epic id could not be resolved from the state log (`no EpicGen EPIC_ID found in state log`) — this is the halt signal `planner_refinement_report` explains in full when the dispatch loop prints it. `warn` = `{u} of {m} not evaluated (harness error): <TID,...>`, written before a passing `Refinement\|gate\|done` whose message then reads `<r> of <m> tickets ready, <u> not evaluated (harness error), …` (seam-gate-safety D4: such a child stays not ready but does not halt the epic). Never `done` — a clean pass writes the phase-named `Refinement\|gate\|done` line instead (see Refinement above) |
| `refinement-testdata` | `warn` only (dor-semantic-test-data-gap): `<TID> TEST_DATA_GAP: "<quote>" — <detail> [<hash8>]`, one line per verified advisory `TEST_DATA_GAP` semantic finding, where `<hash8>` is the first 8 hex characters of the finding's `semantic.body_hash`. Written by `_planner_refinement_note_testdata` in `lib/planner-refinement.sh` after a successful `planner_refinement_apply`, at most once per ticket per body hash (an edited body records anew; a resume does not repeat it). **Never blocks**: it is not a gate signal, and a failed write never changes the apply's exit code. The Completed phase lists every such line under Warnings |
| `refinement-round` | `done` only (planner-refinement-convergence D3): `<TID> round=<n> new=<a> carried=<b> drift=<c> resolved=<d> unverified=<u> reset=<0\|1> [<hash8>]`, the per-ticket trend line read from `ready.lineage` after each successful `planner_refinement_apply`. `<hash8>` is the first 8 hex of `lineage.body_hash`. At most once per ticket per body hash (`_planner_refinement_note_round`). Report-only |
| `draft-readiness` | The draft readiness gate (planner-draft-readiness), scoped to the latest `start`. `start` per gate run; `fail`: `<slug> <CODE> "<quote>"` per blocking finding; `done`: `ready m/m` or `blocked n/m`; `skip` under `--until Crosscheck`; `warn` (incl. `<slug> SECURITY <CODE> <finding-id> "<quote>"` per security finding demoted at draft stage); `info` per revision-loop iteration (`round=<k> revise=<n> reevaluate=<m> spawns=<s>/<budget>`) and per demotion (`<slug> DEMOTED <CODE> round-limit\|drift <reason-class> <finding-id>`, class `assumed\|rebutted\|revised\|reverted\|failed\|untouched`, judged per finding); `accepted`: `<combined-hash> <reason>` from `--accept DRAFT_NOT_READY`. Run-level (seam-gate-safety D4): `fail|(run) HARNESS_ERROR <n>/<m> unevaluated` when more than `PLANNER_DRAFT_UNEVALUATED_MAX_SHARE` of the drafts could not be judged (the done line then ends ` HARNESS_ERROR`), else `warn|(run) UNEVALUATED <n>/<m> <slug,...>` |
| `harness-error` | The evaluator could not judge, a harness fault and not a plan defect (seam-gate-safety). `fail`: `<ticket> FORMAT_RETRY_EXHAUSTED <field>` when the DoR evaluator's format retry for one result was rejected or used up (G6); `<ticket>` is `DRAFT-<slug>` at the draft gate, the ticket id at Refinement. The attempt then fails as before, with the field in its reason (G5). `warn`: `<TID> SEMANTIC_UNAVAILABLE not evaluated after <n> attempt(s)` or `<TID> SEMANTIC_UNVERIFIED not evaluated`, when Refinement records `ready.harness_error` (G5). `planner-run-report.sh` counts every `harness-error` line |
| `draft-revise` | One spec revision round (planner-draft-readiness D14). `start`: `<slug> round=<N> findings=<k>`; `done`: `<slug> round=<N> status=<status> resolved=<a> rebutted=<b> unaddressed=<c> added=<x> extended=<y>` (plus ` assumed=<k>` when the round added assumptions); `info`: `<slug> REBUTTAL <CODE> <finding-id> "<reason>"`, `<slug> ASSUMED <CODE> <finding-id> "<assumption>"` (applied rounds only) or `<slug> SOURCE_UNMATCHED <finding-id>`; `warn`: unaddressed findings; `fail`: `<slug> round=<N> <REASON> "<detail>"` (incl. `CROSSCHECK_REGRESSION` and `REVISION_REGRESSION "<new structural codes>"`, both reverting an applied revision) |
| `refinement-draft-import` | Refinement carry-over of a draft verdict (planner-draft-readiness D13), one line per ticket with no semantic verdict whose spec's draft passed. `done`: `<TID> from=DRAFT-<slug> round=<n> demoted=<k> dropped=<d>` — the draft verdict was imported with no agent spawn. `skip`: `<TID> <reason> draft-passed round=<n>` — `<reason>` is `not-equivalent` (the body differs after id, link, `Generated` and markdown-rendering normalisation), `accepted` (the draft was blocked and accepted), `no-semantic`, `equivalence-unknown` or `import-refused:<rc>`; the ticket is scanned with its lineage seeded from the draft and the draft-passed policy. Absent when `PLANNER_DRAFT_VERDICT_IMPORT=false` or no draft passed. Also absent when a `decisions-section-v1` decision changed status after the drafts were `ready` (for example a `TESTDATA_CONFIRM` answer): carry-over recomposes the draft first, the draft reads `stale`, nothing is imported or seeded, and Refinement scans the real body in full |
| `refinement-dispute` | Audit demotion (D5, only under `PLANNER_REFINEMENT_AUDIT_DEMOTE=true`). `done`: `<TID> <CODE> demoted by audit dispute [<hash8>]`, one per demoted code, deduped per ticket, code and body hash. `warn`: `<TID> blanket dispute refused — more than <max> codes qualified, nothing demoted [<hash8>]` (deduped per ticket and body hash), or `<TID> audit demotion failed rc=<n> [<hash8>]`. Never changes the apply's exit code |
| `refinement-converge` | `resume --converge --only` (D10). `done`: `<TID> demoted=<n> by=<operator>` per converged ticket. `skip`: `<TID> refused — <reason>` when the ticket is not a child of the epic or its verdict is missing, unavailable, stale, for an edited `body.md` or from another evaluator |
| `refinement-after-completed` | `done` only: `<m> of <n> not ready after re-running Refinement on a Completed initiative`, written by `planner_refinement_after_completed_finish` when `--refresh-bodies` or `--converge` re-ran Refinement on a finished initiative. Replaces the gate line in that mode: no `Refinement\|gate` line and no epic re-stamp, so `planner_position_derive` still returns the empty string |
| `ticketgen` (`warn`) | `<TID> Linear stored a different rendering of the description — body.md now holds Linear's text [<old8>→<new8>]` (planner-refinement-convergence D6): TicketGen read the created description back, Linear's rendering differed from the composed `body.md`, so `body.md` took Linear's text before the baseline was recorded |

### Invocation config

A second group of `META` steps records what the operator asked for at invocation
time. These are written with status `done` by `planner_config_set` and read back by
`planner_config_get`:

| Step | Description |
|------|-------------|
| `create-authorized` | The operator passed `--create`. Until this entry exists, no phase may write to Linear |
| `stop-after` | Phase to stop after (`--until`). The literal `none` clears one an earlier invocation set |
| `linear-team` | Team key, name or id as given (`--team` / `LINEAR_TEAM_ID`) |
| `linear-team-id` | The team UUID Epic Gen resolved, reused verbatim by Ticket Gen |
| `linear-project` / `linear-milestone` | Project and milestone as given on the command line |
| `no-project` | `true` when `--no-project` was passed — a deliberate opt-out from any Linear project, which silences Epic Gen's project gate |
| `linear-project-id` / `linear-milestone-id` | The UUIDs Epic Gen resolved them to, reused verbatim by Ticket Gen |
| `branch-override` | `shared` or `no-shared`, from the branch flags |
| `uat-policy` | The Branch Directive UAT policy, per-ticket or epic, from `PLANNER_UAT_POLICY` (planner-test-data-derivation). Unset: Epic Gen derives the epic policy for a shared-branch epic with synthesized test-data specs |
| `base-branch` | The Branch Directive base, from `--base-branch` or `PLANNER_BASE_BRANCH` (planner-base-branch-config). Unset: Epic Gen detects it per Discovery-pinned repo and writes the detected value here, with a `base-branch-source` line |
| `merge-policy` | Directive merge policy (`manual`\|`on-all-children-done`) from `PLANNER_MERGE_POLICY`. Unset: `manual` |
| `sync-policy` | Directive sync policy from `PLANNER_SYNC_POLICY`. `none` is stored as `no-sync`, because `none` is the config clear marker. Unset: `rebase-on-base-change` |
| `refresh-bodies` | `true` when `--refresh-bodies` was passed (planner-refinement-phase), or a headless `flag:refresh-bodies` question was answered `yes` — a one-shot action, not a sticky setting: the dispatch loop clears it back to `none` immediately after Refinement consumes it, so a later plain `resume` does not keep re-fetching from Linear. Also honoured on a Completed initiative |
| `converge` | `<TID,TID,…> <operator>` when `--converge --only <TIDs> [--by <name>]` was passed (planner-refinement-convergence D10). One-shot like `refresh-bodies`: `planner_refinement_converge_consume` applies it after the deterministic scan and clears it back to `none` |

Config exists as log entries rather than shell variables because the dispatch loop
spans one process per phase — an `export` at argument-parsing time is gone by the next
iteration. Persisting the decision is what makes it survive both that boundary and a
crashed router.

Config steps are **last-write-wins** and are the one exception to duplicate-`done`
suppression: `resume --create` has to be able to override the stop point `plan`
recorded, and a suppressed re-write would leave the stale value in force. Read them
with `planner_config_get`, which takes the last matching entry.

## Schema

Schema version `1`. Declared as the first line of every state log:

```
2024-01-15T10:00:00Z|META|schema|start|1
```

`planner_state_init` writes this automatically. `planner_state_repair` validates it.

## Integrity

- **Duplicate detection:** `planner_state_write` rejects `done`→`done` for the same phase+step. Allows `fail`→`done` (retry pattern), and exempts the `META` invocation-config steps, which are last-write-wins. It also exempts the per-ticket `META` record steps in `PLANNER_REPEATABLE_META_STEPS` (`refinement-round`, `refinement-converge`, `refinement-dispute`, `refinement-after-completed`, `draft-readiness`, `goldfish`; `draft-revise`, `refinement-draft-import` and `ac-precondition` are appended when their libs are sourced), whose writers dedupe them themselves — without the exemption every per-ticket `done` line after the first would be dropped. A new per-ticket `META` step that writes `done` must be added to that list.
- **State log repair:** `planner_state_repair` validates every line (ISO format, known phase, valid status), drops invalid lines, strips trailing partial writes (crash mid-write).
- **Phase ordering:** `planner_position_derive` reads the log in reverse to find the last completed phase. Incomplete trailing entries (crash mid-phase) cause resume at that phase.
- **Pipe character safety:** The message field may contain arbitrary text from agent output. `planner_state_write` does not sanitize the message parameter — callers should avoid `|` in messages. `planner_state_repair` preserves trailing fields by reconstructing with `printf` rather than `cut`.
