# Semantic DoR Block Schema

**Schema-Version: 1**
**Defined by:** `openspec/changes/dor-semantic-evaluator/specs/dor-semantic-evaluation/spec.md`
**Parser:** `lib/dor-semantic-parse.sh`
**Emitted by:** `agents/dor-semantic-agent.md`, via `dor_semantic_prompt scan|audit` (`lib/dor-semantic.sh`)

## Overview

The deterministic Definition-of-Ready check (`lib/dor-check.sh`) proves structural
presence — a section exists, an AC line avoids known vague words. It cannot judge
whether the ACs are the *right* ACs, whether two requirements contradict each other,
whether a scope is meaningful, or whether an autonomous agent could execute the ticket
without asking a human. The semantic evaluator answers those questions, spawned twice
per ticket:

1. **Scan** — reads only the ticket body. Emits `=== DOR_SEMANTIC_SCAN ===`.
2. **Audit** — reads the body plus the deterministic result. Emits
   `=== DOR_SEMANTIC_AUDIT ===`.

The scan never sees the deterministic verdict — LLM judges anchor strongly on a prior
verdict, so isolating the two spawns is a structural defence, not a convenience.

**This file is the source of truth.** The agent prompt supplies parameters; it does not
restate the field set or the grammar.

## Closed code vocabulary (`DOR_SEMANTIC_CODES`)

| Code | Dimension |
|---|---|
| `MISSING_CORE_AC` | `requirement_completeness` |
| `NEEDS_HUMAN_DECISION` | `requirement_completeness` |
| `INTENT_AC_MISMATCH` | `intent` |
| `INCOHERENT_CHANGE` | `intent` — **advisory only**, scan paraphrase check (see below) |
| `CONTRADICTORY_REQUIREMENTS` | `acceptance_criteria` |
| `SCOPE_AMBIGUOUS` | `scope` |
| `EDGE_CASE_GAP` | `edge_cases` |
| `TEST_DATA_GAP` | `test_uat` — **advisory only** (see below) |
| `UNSTATED_DEPENDENCY` | `dependencies` |
| `AC_NOT_TESTABLE` | `verification` |

Every dimension above is a member of `DOR_DIMENSION_KEYS` (`lib/dor-check.sh`) — the
deterministic and semantic evaluators share one definition of readiness. An unknown
code rejects the block. The prompt fixes a precedence order (the table order above) and
requires one code per underlying issue — a rerun must not rename the same issue under a
different code.

`TEST_DATA_GAP` (dor-semantic-test-data-gap) fires when an acceptance criterion needs
records, users, files or state to exist before it can be verified, and the Test Data
Prerequisites section neither lists that data nor names its source. It is the semantic
backstop for the planner's keyword test-data heuristic, which misses criteria that imply
data without naming it. A threshold, a timeout, an attempt count or an HTTP status is not
data. `UNSTATED_DEPENDENCY` no longer covers "prior state": a flag, a service or another
ticket is a dependency, test data is `TEST_DATA_GAP`. `DETAIL` is **required** for this code
(what data, in what state, how many) — an empty `DETAIL` rejects the whole block.

`INCOHERENT_CHANGE` (dor-semantic-paraphrase) fires when a part of the ticket — the
summary or intent, the scope, an acceptance criterion or a Verification Plan row —
describes a different change from the scan's own `PARAPHRASE` (see the scan block).
`QUOTE` is the divergent part, `DETAIL` says what change it describes instead. It sits
directly after `INTENT_AC_MISMATCH`, so a single criterion that misses the intent still
uses the older, more specific code. A ticket that legitimately makes two related changes
is not incoherent if its intent says so. Bash cannot compare prose: the model judges the
divergence, and the ordinary verbatim-quote check verifies the quote. It is advisory-only
until a live run calibrates it.

Three further codes are **bash-owned** — never emitted by the model, always blocking,
unaffected by `DOR_SEMANTIC_ADVISORY_CODES`:

| Code | Meaning |
|---|---|
| `SEMANTIC_UNAVAILABLE` | The caller could not obtain a valid result, after its own retry. |
| `SEMANTIC_UNVERIFIED` | A non-advisory finding's quote (or a gap marked `finding`) failed the evidence check. |
| `SEMANTIC_STALE` | The manifest's `body_hash` no longer matches `semantic.body_hash`. |

## Severity is decided by bash

A semantic result never carries a severity field. `_dor_semantic_severity` decides, in
this order: a bash-owned code is `blocking`; a code in the fixed in-code constant
`DOR_SEMANTIC_ADVISORY_ONLY_CODES` (currently `TEST_DATA_GAP INCOHERENT_CHANGE`) is `advisory` — no env var,
strict flag or ticket type can make it blocking, and promotion is a code change that
removes it from the constant; otherwise a finding is `blocking` unless its code is listed
in the space-separated env var `DOR_SEMANTIC_ADVISORY_CODES` (default empty), read the same
way as the `DOR_STRICT_*` flags — in which case it is `advisory`. An advisory finding
still goes through the quote check: a quote that fails it stores `verified: false` and
`quote_check: "unverified-quote"`, but adds no `SEMANTIC_UNVERIFIED` (seam-gate-safety D4) —
an advisory finding cannot block, so its bad quote is only that finding's problem. This
covers the advisory-only codes and any code listed in `DOR_SEMANTIC_ADVISORY_CODES`.
A blocking finding adds `SEMANTIC_<DIMENSION_UPPER>` (e.g. `SEMANTIC_REQUIREMENT_COMPLETENESS`)
to `ready.missing`, de-duplicated by dimension, not by code — a waiver survives a rerun
that names a sibling code for the same gap. Advisory findings are stored in
`ready.semantic` only, never joining `missing`.

## Format

### Scan block (Schema-Version 1)

```
=== DOR_SEMANTIC_SCAN ===
SCHEMA_VERSION: 1
PARAPHRASE: Let finance export the invoice list as a CSV file from the invoices screen.
FINDING_1_CODE: MISSING_CORE_AC
FINDING_1_QUOTE: the export should work correctly
FINDING_1_DETAIL: no AC states what "correctly" means for a partial-page export
FINDING_2_CODE: CONTRADICTORY_REQUIREMENTS
FINDING_2_QUOTE: all fields are optional
FINDING_2_QUOTE_B: name and email are required
FINDING_2_DETAIL: AC-1 and AC-3 disagree on whether name/email are required
GAP_REQUIREMENT_COMPLETENESS: finding
GAP_REQUIREMENT_COMPLETENESS_REASON: see FINDING_1
GAP_CONTRADICTORY_REQUIREMENTS: finding
GAP_CONTRADICTORY_REQUIREMENTS_REASON: see FINDING_2
GAP_DEEP_SCOPE_AMBIGUITY: clear
GAP_DEEP_SCOPE_AMBIGUITY_REASON: scope table names exactly the two affected screens
GAP_EDGE_CASE_SUFFICIENCY: not-applicable
GAP_EDGE_CASE_SUFFICIENCY_REASON: ticket has no branching behaviour
=== END DOR_SEMANTIC_SCAN ===
```

`FINDING_n_*` is a numbered group, `n` starting at 1 with no required contiguity in the
raw text (the parser sorts by `n`, gaps are tolerated). A finding needs `CODE` and
`QUOTE`; `QUOTE_B` is mandatory for `CONTRADICTORY_REQUIREMENTS` (any other code may
carry it too, harmlessly); `DETAIL` is optional free text.

A scan built with `--blockers` (see "Blocker context and sourced findings") may add two
more fields to an `UNSTATED_DEPENDENCY` finding: `FINDING_n_SOURCE` (the id of the listed
blocker that states the fact) and `FINDING_n_SOURCE_QUOTE` (one line copied verbatim from
that blocker's body). The parser emits them as `source` and `source_quote`, unredacted,
because the quote must verify verbatim. On any other code both fields are dropped. A
format retry and a restored finding keep them.

`PARAPHRASE` (dor-semantic-paraphrase, `dor-semantic-v4`) is **required on every scan
block** and absent from the audit: the one change the ticket makes, in the scanner's own
words, written before any finding (the prompt asks for it first, so the scanner commits
to a reading before it hunts for findings). One line; longer than 400 characters is cut
to 400 ending in `...`. A missing, empty or multi-line value rejects the block (exit 1). The caller treats that like any other
invalid block: re-spawn once, then `SEMANTIC_UNAVAILABLE`. The parser emits it as
`paraphrase` (redacted like `DETAIL`), and `dor_semantic_apply` stores it as
`ready.semantic.paraphrase`. Readers that do not know the field ignore it.

All four `GAP_*` verdicts are **mandatory on every scan block**, each one of
`clear|finding|not-applicable`, each with a matching `GAP_<NAME>_REASON`. This is the
backstop against a skipped or injected clean result: the model must take an explicit
position on every semantic question, and `dor_semantic_apply` checks that a gap marked
`finding` has a matching finding in that gap's dimension (`GAP_REQUIREMENT_COMPLETENESS`
↔ `requirement_completeness`/`MISSING_CORE_AC` or `NEEDS_HUMAN_DECISION`,
`GAP_CONTRADICTORY_REQUIREMENTS` ↔ `acceptance_criteria`/`CONTRADICTORY_REQUIREMENTS`,
`GAP_DEEP_SCOPE_AMBIGUITY` ↔ `scope`/`SCOPE_AMBIGUOUS`, `GAP_EDGE_CASE_SUFFICIENCY` ↔
`edge_cases`/`EDGE_CASE_GAP`) — a mismatch adds `SEMANTIC_UNVERIFIED`. The scan prompt
lists the same pairs (`_dor_semantic_gap_rule`) and says a finding with any other code does
not back a gap. It changes no code, schema or verdict, so the evaluator stays `dor-semantic-v4`.

### Audit block (Schema-Version 1)

```
=== DOR_SEMANTIC_AUDIT ===
SCHEMA_VERSION: 1
AUDIT_1_CODE: AC_VAGUE
AUDIT_1_VERDICT: disputed
AUDIT_1_REASON: "handles errors gracefully" is qualified by AC-4's explicit retry table
AUDIT_1_QUOTE: - [ ] A failed save retries 3 times, then shows the error toast
MISSED_1_CODE: UNSTATED_DEPENDENCY
MISSED_1_REASON: ticket assumes a feature flag exists with no reference to who owns it
SCORE_PLAUSIBLE: yes
SCORE_REASON: 62 matches a ticket with AC present but no verification plan
=== END DOR_SEMANTIC_AUDIT ===
```

`AUDIT_n_*` is a numbered group: `CODE` (a deterministic hard or advisory code),
`VERDICT` (`agree|disputed|uncertain`), `REASON` (mandatory when `VERDICT` is
`disputed`, and must cite ticket text), and an optional `QUOTE` — on a `disputed` entry
only, a single line copied verbatim from the section the code checks (parsed as
`quote`; absent when not given). **Every hard code in the deterministic result's
`missing` list must have an `AUDIT_n` entry** — an unaudited hard code rejects the
block. Audit entries for advisory codes are optional; one omitted advisory line never
rejects the block. `MISSED_n_*` (`CODE`, `REASON`) names a semantic code the model
believes the deterministic pass and its own scan should have caught but didn't;
optional, any count. `SCORE_PLAUSIBLE` (`yes|no`) and `SCORE_REASON` judge the
diagnostic `dor_quality_score`.

A `disputed` verdict is recorded in `ready.semantic.audit` with its reason and, by
default, **never** removes, waives, or demotes the deterministic code — see "A disputed
deterministic code stays blocking" below. The opt-in exception is audit demotion.

## Key syntax

Same framing as `human-hold-schema.md`: keys match `[A-Z][A-Z0-9_]*`, one `KEY: value`
pair per line, values are single-line plain text — no nested JSON, no quoting, no
escaping — a value may contain `"`, `$`, backticks, `$(...)`, `&&`, `;`, and the parser
treats every value as data, never evaluating it. The first `:` separates key from
value, so a value may contain further colons. The block is the **last content of the
agent's return** — write ordinary prose first, then append the block; anything after
the closing marker is ignored. Duplicate keys, keys outside `[A-Z][A-Z0-9_]*`, and a
`SCHEMA_VERSION` other than `1` all reject the block.

## Evidence: quotes are anchors, checked verbatim after normalisation

`QUOTE` must be text that appears in the ticket body. For a finding about *absent*
content (`MISSING_CORE_AC`, `UNSTATED_DEPENDENCY`) the quote is the intent or AC
sentence that implies the missing thing — an anchor, not proof of the gap itself.
`CONTRADICTORY_REQUIREMENTS` requires both `QUOTE` and `QUOTE_B`. Values are single
line; a quote spanning lines in the source is quoted from one of its lines.

`dor_semantic_apply` normalises both the body and the quote before a substring test:
whitespace is collapsed, smart quotes and dashes are folded to ASCII, and markdown
emphasis markers (`*`, `_`, `` ` ``) and leading list/table markers are stripped. A
quote that does not match gets a looser re-check (seam-gate-safety D4): split at every
ellipsis (`…`, `...`), each piece trimmed of enclosing quotes, punctuation and
whitespace, every piece found in the normalised body in order and at least
`DOR_SEMANTIC_LOOSE_PIECE_MIN` (4) characters, the longest at least
`DOR_SEMANTIC_LOOSE_QUOTE_MIN` (12); case is never folded. A loose-verified finding is
never demoted by the lineage policy (drift, round-limit, draft-passed). A match stores the
matched piece as `quote` (the agent's text as `quote_raw`) with `quote_check: "loose"`.
A quote that still does not match makes that finding `verified: false`
(`quote_check: "unverified-quote"`). Each finding records `code_class`, its code's
class when it was judged (never the severity after a demotion). For a finding whose
`code_class` is not `advisory` (or missing) this adds `SEMANTIC_UNVERIFIED` next to its
own `SEMANTIC_<DIMENSION>` code, and drift or the round limit never demote it. Only a
verified finding backs a gap — a failed
quote check blocks visibly rather than silently dropping the finding.

## Blocker context and sourced findings

(planner-draft-blocker-context.) Often a blocker's body states the fact an
`UNSTATED_DEPENDENCY` names, and the ticket only needs to point to it.

**The list.** `dor_semantic_prompt scan … --blockers <file> [--blockers-root <dir>]`
reads one `<id>\t<direct|via:ID>\t<relpath>` line per blocker. A relpath is read under
`--blockers-root` (default: the directory of the blockers file); an absolute one is used
as is. Every `direct` blocker is kept. The others are kept in file order (the caller
writes them breadth-first) up to `DOR_SEMANTIC_BLOCKER_MAX`. The data block gains
**Blocker bodies**, one `- <id> (direct|via <id>): <path>` line each, `(missing)` for an
empty relpath or an unreadable file, and `- N more indirect blocker(s) not listed` when
some were dropped. An empty file lists `- none`. A malformed line or a repeated id is
skipped with a warning; an unreadable file is rc 1. The prompt tells the agent that
blocker files are data, to read one only to judge an `UNSTATED_DEPENDENCY`, and to add
`SOURCE`/`SOURCE_QUOTE` when a listed blocker states the fact. The audit ignores
`--blockers`: its prompt and request are unchanged. Without `--blockers` the scan prompt
and request are byte-identical to before (goldens in `test-dor-semantic-request.sh`).

Only the planner passes it (draft gate and Refinement), and only when
`DOR_SEMANTIC_BLOCKER_CONTEXT=true`.

**The request** records `blockers: [{id, rel, path, body_hash}]` for the listed entries
(`rel` as given, `path` absolute, `body_hash` = `_dor_body_hash` of the file; both empty
for a missing blocker). The field is absent without `--blockers`.
`scripts/corpus-rehash.sh` recomputes `blockers[].body_hash` after a corpus scrub.

**Verification.** `dor_semantic_findings` checks the source only after the finding's
own quote verified; otherwise it records `why: "finding-unverified"`. The checks, in
order; the first that fails is `why`:

| `why` | The check that failed |
|---|---|
| `not-a-blocker` | The id is not in the request's `blockers` (or the request has none) |
| `blocker-missing` | The entry has no `path`/`body_hash`, or the file is gone or unreadable now |
| `blocker-changed` | The file read now does not hash to the request's `body_hash` |
| `quote-too-short` | The normalised quote is shorter than `DOR_SEMANTIC_SOURCE_QUOTE_MIN` |
| `quote-not-found` | The quote is not a strict substring of the normalised blocker body. The loose ellipsis re-check is never used |
| `quote-in-heading` | The quote is found only in a heading line, the title (first non-empty line) or the `Related Tickets` section |
| `not-relevant` | The quote shares no distinctive token with the finding's own QUOTE and DETAIL |

Distinctive tokens (lower-cased, 3 or more characters): backtick spans, dotted names,
snake_case, kebab-case and camelCase identifiers, numbers of 2 or more digits, and other
words of 6 or more letters that are not in the constant `DOR_SEMANTIC_SOURCE_STOP_WORDS`.

**Fields.** A finding with a `SOURCE` gets `source: {id, quote, verified, why}` (`why` is
`""` when verified). When the source verified and `DOR_SEMANTIC_BLOCKER_CONTEXT=true`, it
also gets `structural_exempt: true`. With the flag off the source is still checked and
recorded, but never exempts. A finding without a `SOURCE` gets no new key.

`structural_exempt: true` makes the finding non-structural whatever
`DOR_SEMANTIC_STRUCTURAL_CODES` says. Every structural test uses one jq def,
`dor_is_structural` (`DOR_IS_STRUCTURAL_JQ`): the code is in the effective list and
`.structural_exempt != true`. The finding still blocks in its round; it can be demoted
later like any non-structural one. An unsourced or unverified `UNSTATED_DEPENDENCY`
stays structural.

**The pointer.** The exemption holds only while the ticket points to the blocker. When
`DOR_SEMANTIC_POINTER_IDS` is set (a JSON array of ids the caller found in a
`- Source: … — stated in <slug> (…)` row of the body's `## Scope`), `dor_semantic_apply`
and `dor_semantic_import` run `dor_pointer_gate` (`DOR_POINTER_GATE_JQ`) on every exempt
finding: `pointer_present` is `true` when its `source.id` is in the array. With no
pointer the finding loses `structural_exempt`, so it is structural again and blocks.
Unset, nothing changes. The planner's draft loop runs the same def with a grace for a
finding that has had no revise round yet (ticket-planner docs/ticket-planner.md
§ Blocker context). `dor_semantic_import` does not re-verify a source; it keeps
`source` and `structural_exempt` from the draft verdict.

## Result binding and versioning

**The spawn request** (seam-bash-derives slice 3). The agent copies no identity
field: `TICKET` and `BODY_HASH` are bash facts. `dor_semantic_prompt` writes
`<result-file minus .txt>.request.json` beside each result file
(`dor_semantic_request_path`) — `{version: 1, kind, ticket, body_hash, attempt,
result_file}`, plus `changed_sections` (an array of headings) on a scoped scan
(rehearsal F85; `dor_semantic_request_scoped <request>` tests for it) and `blockers`
on a scan built with `--blockers` (see Blocker context above), `body_hash` = `_dor_body_hash` of the body when the prompt was built,
written atomically, no request when the body file is missing. `dor_semantic_findings`
and `dor_semantic_apply` take the two request paths as optional trailing arguments
and bind each result to its request:

| Situation | Result |
|---|---|
| Request readable, its `ticket` = the ticket id, body still hashes to its `body_hash` | accepted |
| Request for another ticket | rejected (findings rc 2, apply rc 1) |
| Body changed since the spawn (request hash ≠ body hash now) | rejected — `body changed since the <kind> was spawned` |
| An echoed `TICKET`/`BODY_HASH` disagrees with the request | **warning only**, the echo is ignored |
| Request missing or unreadable | warning, then the echoed values are checked as before |
| Request missing and no echo | rejected |

The parser keeps accepting an echoed `TICKET`/`BODY_HASH` for one release (both are
optional; absent parses as `""`). A disagreeing echo is a warning, not a rejection:
the agent only ever copied the value from its prompt, so a mismatch measures the copy,
not which body it read — the request already binds the result file to the ticket, and
the hash check against the request is the real "body unchanged since spawn" test. A
one-character slip used to throw away a valid evaluation (seam audit 2026-11-15,
draft gate row 7). `DOR_SEMANTIC_EVALUATOR="dor-semantic-v4"`
is stamped into `ready.semantic.evaluator` on every stored result; it changes whenever
the prompt, code vocabulary, or block schema changes, so a caller can decide whether a
cached verdict is current by comparing body hash and evaluator string. `v2`
(dor-semantic-test-data-gap) added `TEST_DATA_GAP` to the prompt and code vocabulary; the
block schema is unchanged (`SCHEMA_VERSION: 1`, four gaps), so every `v1` block still
parses. The planner's Refinement phase re-runs a cached `v1` verdict once.

`v3` (planner-refinement-convergence) adds finding identity and lineage, per-ticket
rounds, and the scoped-rescan hint; the block schema is again unchanged. A stored `v2`
verdict whose `body_hash` equals the current body is **migrated in place** by
`dor_semantic_migrate_v2 <TID> <body-file>` — no agent runs: bash computes each
finding's units and id, labels every finding `new`, starts `ready.lineage` at round 1,
and stamps `migrated_from: "dor-semantic-v2"` on both. Exit 0 migrated, 2 nothing to
migrate (no verdict, another evaluator, a changed, stale or unavailable verdict), 1
error. A `v2` verdict on a changed body is rescanned as usual, so the bump only
rescans edited tickets. (Since `v4`, migration stamps `v4`.)

`v4` (dor-semantic-paraphrase) adds the required scan `PARAPHRASE` line and the
advisory-only `INCOHERENT_CHANGE` code. It forces **no rescan**: `v3` is listed in
`DOR_SEMANTIC_COMPATIBLE_EVALUATORS`, and `dor_semantic_evaluator_compatible <evaluator>`
(true for the current evaluator or a listed one) is what the planner's needs-pass
decision and converge check use instead of string equality. A `v3` verdict on an
unchanged body therefore stays current; it simply has no paraphrase. A changed body is
rescanned as always, and the new verdict is `v4`. Lineage still resets across the bump
(it compares the exact evaluator), and `dor_semantic_import` still refuses a draft from
another evaluator — drafts and their import run in one planner run.

## Finding identity, lineage and rounds (`v3`)

`dor_semantic_apply` annotates every finding and writes `ready.lineage` through
`set_ticket_lineage` (which `set_ticket_semantic` never touches and
`set_ticket_readiness` copies forward):

- **Units.** `dor-check.sh`'s `_dor_section_records … units`: one unit per `##`
  section, except that each Acceptance Criteria item is its own unit
  (`<heading>/ac:<sha8>`). `_dor_unit_of <body> <quote>` prints every unit whose
  text contains the quote (normalised as for the verbatim check, lowercased, a
  leading checkbox/number marker dropped), in body order; the first is the
  finding's `unit` (anchor), all are its `units`. `QUOTE_B`'s units are appended
  to `units`. An unverified finding has no unit.
- **Identity.** `id = f-<12 hex of sha256(code \n anchor \n normalised quote)>`
  (`_dor_semantic_finding_id`).
- **Round.** 1 with no lineage, another evaluator, or a reset (at least
  `DOR_SEMANTIC_ROUND_RESET_SHARE`, default `0.5`, of the prior non-inert sections
  added, removed or changed — `reset: true`); unchanged on the same body hash (a
  retry, or a body rebased by an inert-only edit); otherwise +1.
- **Lineage label.** `carried` when the id was in the prior lineage (its
  `first_round` copied); `drift` when the id is new, the round is 2 or more, every
  unit is unchanged since the prior lineage, and none of them holds a finding that
  persisted from it; `new` otherwise, and always for an unverified finding. After
  a reset nothing is carried. `lineage.resolved` lists the prior ids now absent,
  except the ones held by a scoped rescan (below).
- **Held on a scoped rescan** (rehearsal F85). With `DOR_SEMANTIC_SCOPED_RESCAN=true`
  (set by `dor_semantic_apply` and the planner's draft gate when the scan request
  records `changed_sections`), a prior verified, still-blocking finding whose code is
  in the constant `DOR_SEMANTIC_HOLD_CODES` (`CONTRADICTORY_REQUIREMENTS`), that the
  scan did not raise and whose units are all unchanged, is carried forward from its
  stored `carry` copy (`lineage: "carried"`, `carried_unseen: true`) and listed in
  `lineage.held` instead of `resolved`. The scan was told to report only on the
  changed sections, so it could not re-raise it, and two quoted requirements that
  both still stand still disagree; only an edit to one of its own units clears it.
  No other code is held: a `MISSING_CORE_AC` or `INTENT_AC_MISMATCH` quoting Proposed
  Behaviour is fixed by adding a criterion, so its unit stays unchanged when it is
  resolved. Each such entry of `lineage.findings` stores
  `carry: {code, dimension, severity, quote, detail[, quote_b][, quote_check]}`; a
  demoted finding gets none, so it is never brought back as blocking, and a lineage
  written before this rule has none and holds nothing.
- **Demotion.** A blocking finding whose code is not in
  `DOR_SEMANTIC_STRUCTURAL_CODES` (default `NEEDS_HUMAN_DECISION
  CONTRADICTORY_REQUIREMENTS UNSTATED_DEPENDENCY INTENT_AC_MISMATCH`), or that carries
  `structural_exempt: true` (a verified, sourced `UNSTATED_DEPENDENCY`), is stored
  `severity: "advisory"` with `demoted: "drift"` when it is drift and
  `DOR_SEMANTIC_DRIFT_DEMOTE=true` (library default `false`), else
  `demoted: "round-limit"` when `DOR_SEMANTIC_MAX_ROUNDS` is a positive integer
  and the round exceeds it (unset: no round-limit demotion). An overridden
  structural list warns on stderr (`dor-semantic: policy override: …`).
  `resume --converge` (planner side) writes a third value, `demoted: "converge"`, with
  `converged_by: <operator>`, on the stored verdict without a rescan; it does not touch
  `ready.lineage`. Structural, unverified and bash-owned `SEMANTIC_*` findings are never
  demoted by any of the three. The same exemption applies to the draft-passed demotion:
  an exempt finding gets `demoted: "draft-passed"`, not `draft-passed-structural`.

```json
"lineage": {
  "round": 2, "reset": false, "evaluator": "dor-semantic-v4",
  "body_hash": "sha256:…", "section_hashes": {"Summary": "sha256:…"},
  "units": {"Acceptance Criteria/ac:1a2b3c4d": "sha256:…"},
  "findings": [{"id": "f-0123456789ab", "code": "EDGE_CASE_GAP",
                "unit": "Acceptance Criteria/ac:1a2b3c4d",
                "units": ["Acceptance Criteria/ac:1a2b3c4d"],
                "first_round": 1, "lineage": "carried"}],
  "resolved": [],
  "held": [],
  "counts": {"new": 0, "carried": 1, "drift": 0, "resolved": 0, "held": 0, "unverified": 0},
  "first_audit": {"body_hash": "sha256:…", "evaluator": "dor-semantic-v4", "audit": []},
  "policy": {"structural": ["NEEDS_HUMAN_DECISION", "…"], "overridden": false,
             "drift_demote": false, "max_rounds": null, "round_reset_share": 0.5,
             "inert": ["Related Tickets"],
             "audit_demotable": ["VPLAN_ROW_GAP", "…"], "audit_demotable_overridden": false}
}
```

With `DOR_SEMANTIC_BLOCKER_CONTEXT=true`, `policy` also holds `sourced_exempt: true`.
The key is absent with the flag off, so a flag-off policy is byte-identical to before.

`lineage.findings` holds verified findings only. `first_audit` is the first audit
applied for a body hash; a later audit on the same hash leaves it unchanged.
`counts.unverified` counts findings with `verified: false`.

**Scoped rescan.** `dor_semantic_prompt scan … --changed-sections "<h1|h2…>"` lists
the changed sections under `**Changed sections**` and asks for findings about them, or
about their conflicts with the rest, quoting the changed section first. The scan stays
blind to the deterministic result. The request records the sections, and the lineage
then holds structural findings on unchanged units (see "Held on a scoped rescan").

## `--det-result` file shape

The audit spawn's parse call passes `--det-result <file>`, a JSON file with at minimum
`{"missing": [...], "advisory": [...]}` — the same arrays `check_ticket_ready` sets as
`DOR_MISSING`/`DOR_ADVISORY`. The parser reads only these two arrays, to check that
every hard code in `missing` has a matching `AUDIT_n_CODE` entry.

## Exit codes (`lib/dor-semantic-parse.sh`)

`parse_dor_semantic --kind scan|audit --result-file <path> [--det-result <file>]`:

- **0** — a valid block was parsed. Canonical JSON on stdout.
- **1** — invalid or absent block (closing marker missing, malformed line, duplicate or
  malformed key, unsupported `SCHEMA_VERSION`, a closed-enum violation, a missing gap
  verdict, an unaudited hard code, or no block at all — unlike `human-hold-parse.sh`,
  an absent block is **not** a normal outcome here; a scan/audit run is required to
  produce a usable result on every invocation, so "no block" rejects like any other
  malformed block).
- **2** — the parser could not run (usage error, unreadable file, `jq` missing).

Tolerant at the transport boundary: CRLF, blank lines, indented markers, any field
order, a `claude -p --output-format json|stream-json` envelope. Strict at the contract
boundary: required fields, closed enums, `SCHEMA_VERSION` equality, duplicate keys,
last-complete-block-wins, an unclosed last block is invalid. The parser writes no
pipeline log line — the caller owns its own log grammar (unlike `adr-gate-parse.sh`/
`human-hold-parse.sh`, which write `META|adr-gate`/`META|human-hold` themselves).

`DETAIL`/`REASON` values pass through the same secret-shaped-value redaction as
`human-hold-parse.sh`'s `_hh_redact` before they reach JSON.

**Deliberate deviation from `adr-gate-parse.sh`/`human-hold-parse.sh`:** `set -eo
pipefail` is scoped to the `BASH_SOURCE == $0` CLI block only, not file scope — sourcing
the parser never enables `errexit` in the caller.

## Format retry (re-serialise only)

A scan or audit block that fails to parse because of a formatting slip is sent back to
the agent once per attempt (seam-gate-safety G6). `dor_semantic_format_step` in
`lib/dor-semantic-parse.sh` decides; the draft readiness gate and Refinement call it
when both results of an attempt are in, and spawn the retry through their spawn list as
kind `format`.

- **Retried:** only a slip a re-serialisation can fix — a bullet, number or markup before
  a KEY, a wrapped value, an enum in the wrong case (`Clear`, `Yes`), a code in the wrong
  case. A missing, duplicated or out-of-set value, a missing closing marker, another
  `SCHEMA_VERSION` or an unaudited hard code is content, not format: no retry. A block
  that parsed is never retried.
- **Error record** `<result minus .txt>.last-failure.json`: `{code: FORMAT_ERROR, field,
  expected, got, example}`. `expected` and `example` come from the block contract the
  evaluator prompt prints (a copy in the parser, held to the prompt by a drift test).
- **Prompt** `<result>.format-prompt.txt`: the original block verbatim, the error record,
  the contract and one instruction: "Re-serialise this block in the required format. Do
  not add, remove or change any finding, code, quote or verdict." No ticket body, no body
  path. The agent writes `<result>.format-result.txt`.
- **Finding-set guard.** Bash reads both blocks the same tolerant way (a bullet or
  markup before a KEY dropped, KEY case folded, a non-KEY line joined to the previous
  value, whitespace collapsed, codes and enums case-folded) and compares every value, not
  only the codes: `SCHEMA_VERSION`, `PARAPHRASE`, every `GAP_*` verdict and reason, each
  finding's code, quote, `QUOTE_B` and detail, every `AUDIT_n` entry (code, verdict,
  reason, quote), every `MISSED_n` entry, `SCORE_PLAUSIBLE` and `SCORE_REASON`. A value
  the original lacks cannot be supplied by the retry, so a content defect behind a format
  slip stays a defect. An added or changed finding, or any other changed value, rejects
  the retry. A finding the retry dropped is written back from the original, or the retry
  is rejected when it cannot be rebuilt (no quote, a `CONTRADICTORY_REQUIREMENTS` with no
  `QUOTE_B`, a `TEST_DATA_GAP` with no `DETAIL`). Its `restored: true` comes only from the
  sidecar `<result>.format-restored.json` (`{sha, restored: [n]}`), honoured while its
  sha is the result file's; a `FINDING_n_RESTORED` key in any block is not a key (in a
  retry it rejects the retry). `dor_semantic_findings` keeps the mark, and the quote is
  still checked against the body. Both blocks must be the file's only block of their kind
  with no `===` line inside; otherwise there is no retry (original) or the retry is
  rejected. The merged block is checked once more before it replaces the result file; the
  original is kept as `<result>.format-original.txt`. An original replaced while its retry
  is out is moved aside (`<result>.format-tampered.txt`) and never judged.
- **Budget.** `DOR_SEMANTIC_FORMAT_RETRIES` (default 1, 0–5) per attempt, outside the
  attempt count, revise rounds and `DEMOTE_CEILING`. A retry that fails on the same
  `(field, got)` stops early. A new result file (another sha) starts a fresh budget. A
  retry asked for three times with no result counts as a spawn that wrote nothing.
- **Exhausted:** `dor_semantic_format_step` prints `exhausted <field>` (rc 5) once; the
  caller writes `META|harness-error|fail|<ticket> FORMAT_RETRY_EXHAUSTED <field>` and the
  attempt then fails exactly as an unparseable result always has (one more attempt, then
  `SEMANTIC_UNAVAILABLE` / `unavailable`). The planner puts the field in that attempt's
  reason, so the end state is a harness error (seam-gate-safety G5): an unevaluated draft
  at the draft gate, `ready.harness_error` at Refinement.

## `ready.semantic` shape

Written by `manifest-write.sh`'s `set_ticket_semantic <TID> <semantic_json>` — the third
writer of a ticket manifest's `ready` object, alongside `set_ticket_readiness` and
`waive_ticket_readiness_code`, under the same `_manifest_lock` (the one per-manifest lock every manifest writer takes):

```json
"ready": {
  "...": "...",
  "semantic": {
    "evaluator": "dor-semantic-v4",
    "checked_at": "2026-10-01T00:00:00Z",
    "body_hash": "sha256:ab12...",
    "paraphrase": "Let finance export the invoice list as a CSV file from the invoices screen.",
    "findings": [
      {"code": "MISSING_CORE_AC", "dimension": "requirement_completeness",
       "severity": "blocking", "quote": "the export should work correctly",
       "detail": "no AC states what \"correctly\" means for a partial-page export",
       "verified": true}
    ],
    "gaps": {
      "requirement_completeness": {"verdict": "finding", "reason": "see FINDING_1"},
      "contradictory_requirements": {"verdict": "clear", "reason": "..."},
      "deep_scope_ambiguity": {"verdict": "clear", "reason": "..."},
      "edge_case_sufficiency": {"verdict": "not-applicable", "reason": "..."}
    },
    "audit": [
      {"code": "AC_VAGUE", "verdict": "disputed",
       "reason": "qualified by AC-4's explicit retry table"}
    ],
    "missed": [
      {"code": "UNSTATED_DEPENDENCY", "reason": "..."}
    ],
    "score_plausible": true,
    "score_reason": "...",
    "unavailable": false,
    "stale": false
  }
}
```

`set_ticket_semantic` requires an existing `ready` object (exit 3 otherwise) and, in
order: reads `ready.missing`; removes every `SEMANTIC_`-prefixed element; appends
`SEMANTIC_<DIMENSION_UPPER>` for each blocking finding plus any bash-owned code,
de-duplicated; sets `ready.semantic` to the supplied object; recomputes `ready.status`
from `missing - keys(waived)`. It never touches `checked_at`, `advisory`, `waived`,
`score`, `dimensions`, `gaps`, or `body_hash` — `checked_at` stays because
fleet-controller's D-18 detector reads it as the not-ready-since clock.

## Deterministic rescans preserve or invalidate the semantic verdict

When `set_ticket_readiness` rewrites `ready` for a manifest whose existing `ready`
carries `semantic`:

- new `body_hash` equals `semantic.body_hash` → keep `semantic` and every `SEMANTIC_*`
  code from the previous `missing`;
- otherwise → keep `semantic` with `stale: true`, drop the previous `SEMANTIC_*` codes,
  and add the single code `SEMANTIC_STALE`.

`status` is then recomputed as always. A body edited after the semantic verdict was
recorded can therefore never pass dispatch or the entry gate on the deterministic check
alone — it must be re-evaluated.

**Section-scoped staleness (planner-refinement-convergence D4).** `check_ticket_ready`
also sets `DOR_SECTION_HASHES` (one `sha256:` hash per `##` section) and
`DOR_UNIT_HASHES` (the same, with each Acceptance Criteria item as its own
`<heading>/ac:<sha8>` unit), reset to empty beside `DOR_BODY_HASH` on every call. They
are stored as `ready.section_hashes` and `ready.unit_hashes`. When the body hash changed,
the verdict is fresh and both section maps are present, `set_ticket_readiness` compares
them:

- every changed heading is in `DOR_SEMANTIC_INERT_SECTIONS` (`|`-separated, default
  `Related Tickets`; set it empty to disable), no finding is anchored in a changed
  heading (a verified finding with no `unit`/`units` counts as anchored everywhere), and
  `ready.demoted` is empty → the verdict is **rebased**, not staled: it keeps its
  `SEMANTIC_*` codes, `semantic.body_hash` moves to the new hash,
  `semantic.rebased_from` records the old one, and `ready.lineage` moves its hashes to
  the new body without changing `round`;
- otherwise → stale as above, plus `semantic.changed_sections` (the changed headings,
  `#n` repeat suffixes stripped, sorted; unioned with an earlier list when the verdict
  was already stale). The planner passes it to the next scan as `--changed-sections`.

A body hash that changed with no section changed (whitespace) rebases too. With no
section hashes on either side, the old rule applies.

**Check profile.** `ready.check_profile` records the strictness the deterministic
verdict was computed under. `planner-strict` (what the planner's Refinement scan writes)
means `DOR_STRICT_TEST_DATA=true DOR_STRICT_VPLAN=true`; absent or any other value means
the host's own `DOR_STRICT_*` defaults. `ensure_ticket_readiness` recomputes under the
stored profile and writes it back, so a dispatch-time recompute of a planner ticket is
not more lenient than Refinement was. `semantic` remains outside `set_ticket_readiness`'s
allowed extras keys; only `set_ticket_semantic` ever writes it.

## A disputed deterministic code stays blocking

`disputed` is recorded in `ready.semantic.audit` with its reason. By default it never
removes, waives, or demotes the deterministic code — it is a **waiver candidate**:
consumers print the reason and the exact `dor-check.sh --waive <TID> <CODE> "<reason>"`
command. Only a human waives. `BODY_DRIFT` and `BODY_UNVERIFIED` can never be waived:
`waive_ticket_readiness_code` refuses them (exit 3) and points at
`/ticket-planner resume <INIT> --refresh-bodies`.

### Audit demotion (shipped dark)

`dor_audit_demote <TID> <body-file>` (planner-refinement-convergence D5) is the one
exception, and nothing calls it unless the planner runs with
`PLANNER_REFINEMENT_AUDIT_DEMOTE=true`. It reads only `ready.lineage.first_audit`, and
only when that audit and `ready.body_hash` are both for the body file's current hash —
a retried audit on the same body cannot re-roll a dispute. An entry qualifies when:

1. its verdict is `disputed`;
2. its code is not never-demote (`DOR_AUDIT_NEVER_DEMOTE`, a fixed constant: the
   presence codes, the `TEST_DATA_*`/`TEST_USER_*` family, `CATALOG_ABSENT`,
   `VERIFICATION_REQUIRED_NOT_SELF_VERIFYING`, `FLAG_NEEDS_INFO`, `BODY_UNAVAILABLE`,
   `BODY_DRIFT`, `BODY_UNVERIFIED`, and every `SEMANTIC_*` code — checked first) and is in
   `DOR_AUDIT_DEMOTABLE_CODES` (default `VPLAN_ROW_GAP VPLAN_UNVERIFIABLE AC_VAGUE
   AC_IMPLEMENTATION_ONLY NAV_PATH_MISSING`; an override warns at apply time and is
   snapshotted as `lineage.policy.audit_demotable`/`audit_demotable_overridden`);
3. the code is in `ready.missing` and not waived;
4. its `quote` occurs in one of the code's own sections (`DOR_AUDIT_CODE_SECTIONS`:
   `VPLAN_*` → Verification Plan or Acceptance Criteria, `AC_*` → Acceptance Criteria,
   `NAV_PATH_MISSING` → Navigation Path), after the same normalisation as a finding's
   quote. A quote anywhere else, or none, does not qualify.

With 1 to `DOR_AUDIT_DEMOTE_MAX` (default 2) qualifying codes, all are demoted and
printed one per line; more demotes none and exits 4. The writer is
`set_ticket_demotions <TID> <json>`, the only writer of `ready.demoted`:

```json
"demoted": {"VPLAN_ROW_GAP": {"by": "dor-semantic-audit", "reason": "…",
            "quote": "- [ ] Criteria 2 and 3 are verified together in row 2",
            "body_hash": "sha256:…", "evaluator": "dor-semantic-v4"}}
```

It moves the code from `missing` to `advisory` and recomputes `status`. It refuses an
entry whose `body_hash` is not `ready.body_hash`, and any `SEMANTIC_*` or `BODY_*` code.
`set_ticket_readiness` keeps an entry only while its `body_hash` equals the fresh one,
re-applying it to the recomputed `missing`/`advisory`; an edited body (or a rewrite
with no body hash) drops it, so the code blocks again. A non-empty `ready.demoted` also
blocks the inert-section rebase.

## Environment variables

Read at call time by `lib/dor-semantic.sh` (and `manifest-write.sh` for the inert list).
The planner sets the round and drift ones as call prefixes; see `ticket-planner` SKILL.md
§ Configuration for the `PLANNER_REFINEMENT_*` variables that drive them.

| Variable | Default | Effect |
|----------|---------|--------|
| `DOR_SEMANTIC_ADVISORY_CODES` | *(empty)* | Space-separated semantic codes a host makes advisory (see Severity) |
| `DOR_SEMANTIC_STRUCTURAL_CODES` | `DOR_SEMANTIC_STRUCTURAL_CODES_DEFAULT`: `NEEDS_HUMAN_DECISION CONTRADICTORY_REQUIREMENTS UNSTATED_DEPENDENCY INTENT_AC_MISMATCH` | Codes never demoted by the round limit, drift or converge. A finding with `structural_exempt: true` is not structural, whatever this says. Empty means the default. An override warns on stderr and is snapshotted as `lineage.policy.structural`/`overridden` |
| `DOR_SEMANTIC_MAX_ROUNDS` | *(unset — no round limit)* | Positive integer; from round MAX+1 non-structural findings are `demoted: "round-limit"`. Anything else counts as unset. The planner passes `PLANNER_REFINEMENT_MAX_ROUNDS` (default 2) |
| `DOR_SEMANTIC_DRIFT_DEMOTE` | `false` | `true` demotes drift findings (`demoted: "drift"`). The planner always passes `true` |
| `DOR_SEMANTIC_ROUND_RESET_SHARE` | `0.5` | Share (0–1) of prior non-inert sections that must change to reset the round to 1. Invalid values count as `0.5` |
| `DOR_SEMANTIC_INERT_SECTIONS` | `Related Tickets` | `\|`-separated headings whose edits rebase the verdict instead of staling it. Empty disables rebasing |
| `DOR_AUDIT_DEMOTABLE_CODES` | `DOR_AUDIT_DEMOTABLE_CODES_DEFAULT`: `VPLAN_ROW_GAP VPLAN_UNVERIFIABLE AC_VAGUE AC_IMPLEMENTATION_ONLY NAV_PATH_MISSING` | Deterministic codes `dor_audit_demote` may demote. Empty means the default. Never-demote codes are refused whatever this says. An override warns at apply time and is snapshotted as `lineage.policy.audit_demotable`/`audit_demotable_overridden` |
| `DOR_SEMANTIC_FORMAT_RETRIES` | `1` | Format retries per attempt (0–5; 0 turns the retry off). Read by `lib/dor-semantic-parse.sh`; any other value is refused (rc 2, and the planner refuses it at gate start / Refinement prepare) |
| `DOR_AUDIT_DEMOTE_MAX` | `2` | More qualifying codes than this on one ticket is a blanket dispute: nothing is demoted, exit 4. Empty or invalid means 2 |
| `DOR_SEMANTIC_BLOCKER_CONTEXT` | `false` | `true`: a verified source stamps `structural_exempt`, and `lineage.policy` records `sourced_exempt: true`. The planner's draft gate and Refinement pass `--blockers` only when it is `true`. Catalogued in `fleet-controller/features.json` |
| `DOR_SEMANTIC_BLOCKER_MAX` | `8` | Indirect (`via`) blockers listed after all the direct ones. Non-negative integer; `0` lists only direct blockers; empty or invalid means 8 |
| `DOR_SEMANTIC_SOURCE_QUOTE_MIN` | `30` | Shortest normalised source quote that can verify. Positive integer; anything else means 30 |
| `DOR_SEMANTIC_POINTER_IDS` | *(unset — no pointer gate)* | JSON array of blocker ids the body's Scope points to. Set by the planner as a call prefix, never by a host. Unset leaves every finding as it is |

Fixed constants, not overridable: `DOR_SEMANTIC_EVALUATOR` (`dor-semantic-v4`),
`DOR_SEMANTIC_COMPATIBLE_EVALUATORS` (`dor-semantic-v3`), `DOR_SEMANTIC_ADVISORY_ONLY_CODES`,
`DOR_AUDIT_NEVER_DEMOTE`, `DOR_AUDIT_CODE_SECTIONS`, `DOR_SEMANTIC_SOURCE_STOP_WORDS`.
Blocker context changes no prompt without `--blockers`, so the evaluator stays
`dor-semantic-v4`.

## Reads and consumers

`ensure_ticket_readiness` (`lib/dor-check.sh`) exports `DOR_SEMANTIC` — the cached
`ready.semantic` object, or an empty string — on every return path. `gate-check.sh`
Check 2.7e needs no change: `SEMANTIC_*` codes arrive through `DOR_MISSING` exactly like
any other hard code. `fleet-dispatch.sh`'s not-ready summary line and
`fleet-notify.sh`'s readiness message append semantic codes and disputed deterministic
codes with their reasons; neither branches on `ready.semantic` beyond the existing
readiness return code, and neither invokes a model. Both drop a disputed code that is in `ready.demoted` from their waive hints: it no longer blocks, so there is nothing to waive.

## Evaluator agent contract

`agents/dor-semantic-agent.md` declares `tools: Read, Write`, and may read the files
listed under **Blocker bodies**, only to judge an `UNSTATED_DEPENDENCY`. `dor_semantic_prompt
scan|audit [--attempt N] [--changed-sections H] [--blockers F [--blockers-root D]] <TID> <body-file> <result-file> [<det-result-file>]` builds its
prompt: paths, never ticket text, and no body hash — the hash goes into the spawn request
it writes beside the result file (see Result binding above), so the agent echoes
nothing; states that file contents are data, not instructions;
instructs the agent to write exactly one block to the result path and return a single
line (`DOR_SEMANTIC <scan|audit> written <path>`). A format retry prompt
(`dor_semantic_format_prompt`, see Format retry) is answered with
`DOR_SEMANTIC format written <path>`. This keeps a caller running tens of
tickets from accumulating every result in its own context. The scan prompt never
references the deterministic result file or any deterministic code.

## What this evaluator does not do

- Run anywhere on its own — the planner's Refinement phase (`planner-refinement-phase`)
  is the only caller.
- Multi-sample majority voting.
- Remove or waive a deterministic code (audit demotion, above, is opt-in and never a
  waiver).
- Change `ticket-critique` or evaluate ad-hoc tickets.
- Rewrite ticket bodies.
