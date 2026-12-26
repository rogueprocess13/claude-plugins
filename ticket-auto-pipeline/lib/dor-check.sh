#!/usr/bin/env bash
# dor-check.sh — the Definition of Ready readiness check (dor-readiness-gate-
# foundation, extended by dor-quality-score). Sourceable bash library. Does
# NOT set -euo pipefail at file scope (caller controls error handling) —
# matching planned-ticket-body-check.sh's convention, since gate-check.sh and
# fleet-dispatch.sh both source this file and neither may have its own
# errexit/pipefail settings perturbed by doing so.
#
# Evaluates a ticket's readiness from its body alone — no tracker mutation,
# no model invocation. See design.md and
# openspec/changes/dor-readiness-gate-foundation/specs/ticket-readiness-gate/
# spec.md (promoted to openspec/specs/) and
# openspec/changes/dor-quality-score/{design.md,specs/} for the full decision
# record.
#
# Public API:
#   check_ticket_ready <TID> [--body <file>] [--type <type>]
#                       [--catalog <file>] [--no-fetch]
#     Sets DOR_STATUS (ready|not-ready|unavailable), DOR_MISSING (JSON array
#     of failing hard codes), DOR_ADVISORY (JSON array of failing advisory
#     codes), DOR_CHECKS (JSON object: code -> {pass, class, detail}),
#     DOR_SCORE (integer 0-100, diagnostic only, never part of the
#     ready/not-ready decision), DOR_DIMENSIONS (JSON object: dimension key
#     -> earned points or null when inapplicable), DOR_GAPS (JSON array of
#     semantic coverage gap names), DOR_BODY_HASH (sha256:<hex> of the
#     resolved body, or empty), DOR_SECTION_HASHES / DOR_UNIT_HASHES
#     (JSON objects from _dor_section_hashes / _dor_unit_hashes, or empty —
#     planner-refinement-convergence D4). Exit 0 ready, 1 not-ready, 2
#     unavailable (no body could be resolved).
#
#   ensure_ticket_readiness <TID> [--body <file>] [--type <type>]
#     The single resolution path every consumer of readiness should use
#     instead of a raw manifest read (design.md Decision 3 — self-healing
#     cache). Returns the manifest's cached `ready` verdict if present and
#     still fresh (body-hash checked against local sources only — see
#     Decision 7 in dor-quality-score/design.md); otherwise computes live via
#     check_ticket_ready and caches the result (including score/dimensions/
#     gaps/body_hash) via set_ticket_readiness before returning it. Sets the
#     same DOR_STATUS/DOR_MISSING/DOR_ADVISORY globals, plus DOR_SCORE/
#     DOR_DIMENSIONS/DOR_GAPS when present in the returned verdict, and
#     DOR_SEMANTIC — the cached `ready.semantic` object, or empty — on every
#     return path (dor-semantic-evaluator design.md Decision 12/spec
#     "Semantic verdict exposed to readers"). Exit 0 ready, 1 not-ready, 2
#     unavailable/uncacheable.
#
#   dor-check.sh --waive <TID> <CODE> <reason> [--by <name>]
#     CLI-only (direct execution): wraps waive_ticket_readiness_code and
#     prints the resulting status. The minimal operator escape hatch for a
#     hard-code false positive (design.md Decision 2's revision).
#     FLAG_NEEDS_INFO is a person's hold: exit 4, nothing written, unless a
#     person runs this in their own terminal.
#
# Hard codes (decide ready/not-ready): SCOPE_MISSING, NAV_PATH_MISSING,
# TEST_USER_MISSING, AC_MISSING, AC_VAGUE, REPRO_MISSING, FLAG_NEEDS_INFO,
# INTENT_MISSING, REPRO_NO_EXPECTED_ACTUAL.
# Advisory codes (reported, never block): TEST_USER_UNRESOLVED,
# TEST_DATA_MISSING, TEST_DATA_UNSEEDED, TEST_DATA_UNSOURCED (all three
# advisory on a legacy body; hard by default on a body carrying the Source
# contract — TEST_DATA_MISSING/TEST_DATA_UNSEEDED except on chore/security,
# demoted by an explicit DOR_STRICT_TEST_DATA=false; TEST_DATA_UNSOURCED
# demoted by DOR_STRICT_TEST_DATA_SOURCE=false — see the checks themselves
# and docs/dor-readiness.md), VPLAN_MISSING, VPLAN_ROW_GAP,
# VPLAN_UNVERIFIABLE, AC_IMPLEMENTATION_ONLY,
# VERIFICATION_REQUIRED_NOT_SELF_VERIFYING. DOR_STRICT_CATALOG/
# DOR_STRICT_TEST_DATA/DOR_STRICT_AC_IMPL/DOR_STRICT_VERIFICATION/
# DOR_STRICT_VPLAN (all default false) promote the catalog/test-data/
# impl-only/verification/verification-plan advisory codes to hard. The one
# exception is the contract case of TEST_DATA_MISSING/TEST_DATA_UNSEEDED
# (planner-test-data-derivation): there an unset DOR_STRICT_TEST_DATA means
# true, and only an explicit `false` demotes it.
# DOR_STRICT_VPLAN (planner-ready-by-construction) promotes VPLAN_MISSING,
# VPLAN_ROW_GAP and VPLAN_UNVERIFIABLE together — it does not affect the
# self-verifying-AC escape hatch (VPLAN_MISSING's "satisfied-by-ac" class,
# which stays non-blocking regardless of this flag) or
# VERIFICATION_REQUIRED_NOT_SELF_VERIFYING, which is governed by its own
# DOR_STRICT_VERIFICATION switch.
# ticket-body-v2 codes (GitHub #773, dor-body-v2.sh), judged only on a body
# that carries the contract, all advisory by default: VERIFY_MODE_INVALID
# (DOR_STRICT_VERIFY_MODE), EDGE_CASES_MISSING (DOR_STRICT_EDGE_CASES),
# AC_UNTAGGED / AC_COUNT_HIGH / AC_POST_MERGE_STATE (DOR_STRICT_AC_SHAPE),
# SCOPE_TC_MISMATCH (DOR_STRICT_SCOPE_FILES).
# DESIGN_REF_MISSING (GitHub #858, design-ref.sh): a feature/improvement UI
# ticket with a Navigation Path and no usable `## Design reference` —
# advisory, hard when the project declares DESIGN_ROOT.
#
# `dor_quality_score` and `semantic_coverage_gaps` are diagnostic only — they
# NEVER affect DOR_STATUS. See docs/dor-readiness.md.

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_DOR_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Declare-guard sourcing (planned-ticket-body-check.sh's convention, task
# 4.1) — a caller that already loaded these (gate-check.sh sources most of
# them at its own top) is not made to pay for a second parse, and no
# caller's own copy is clobbered.
if ! declare -f check_planned_body >/dev/null 2>&1 || ! declare -f _body_without_section >/dev/null 2>&1; then
  source "$_DOR_SCRIPT_DIR/planned-ticket-body-check.sh"
fi
# notes-parse.sh is deliberately NOT sourced here, unlike this block's other
# entries — it sets `set -eo pipefail` unconditionally at file scope like
# the audit libraries did, but unlike them several of its functions
# (get_complexity, get_test_users_by_role, ...) genuinely rely on that
# errexit being active for their own internal error_return-based early
# returns to work (confirmed by test-notes-parse.sh regressing when this
# was tried), so it isn't safe to fix with the same BASH_SOURCE guard
# without a wider audit that's out of this change's scope. resolve_test_
# user_catalog/get_test_users_by_role are used below only when a caller
# (gate-check.sh always has, by already sourcing notes-parse.sh itself at
# its own top under its own errexit) has already made them available;
# otherwise the catalog-dependent checks resolve to CATALOG_ABSENT, which
# never blocks — the same safe degradation as no catalog file existing.
if ! declare -f vplan_parse >/dev/null 2>&1; then
  source "$_DOR_SCRIPT_DIR/vplan-parse.sh"
fi
if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
  source "$_DOR_SCRIPT_DIR/manifest-read.sh"
fi
if ! declare -f set_ticket_readiness >/dev/null 2>&1; then
  source "$_DOR_SCRIPT_DIR/manifest-write.sh"
fi
if ! declare -f audit_ac_testability >/dev/null 2>&1; then
  source "$_DOR_SCRIPT_DIR/audit-ac-testability.sh"
fi
if ! declare -f audit_test_data_check >/dev/null 2>&1; then
  source "$_DOR_SCRIPT_DIR/audit-test-data-check.sh"
fi
# A copy of this file without its sibling (a partial sync) runs none of the
# ticket-body-v2 codes rather than failing the whole check.
if ! declare -f _dor_body_v2_checks >/dev/null 2>&1 && [ -f "$_DOR_SCRIPT_DIR/dor-body-v2.sh" ]; then
  source "$_DOR_SCRIPT_DIR/dor-body-v2.sh"
fi
# The same for the Design reference reader (GitHub #858).
if ! declare -f design_ref_parse >/dev/null 2>&1 && [ -f "$_DOR_SCRIPT_DIR/design-ref.sh" ]; then
  source "$_DOR_SCRIPT_DIR/design-ref.sh"
fi
# linear-api.sh is deliberately NOT sourced here — it sets `set -eo pipefail`
# unconditionally at file scope (a pre-existing leak this change does not
# fix, out of scope per design.md's Decision 11). Sourcing it would break
# this file's own "no set -e at file scope" contract. The live-fetch tier
# below is used only when a caller that already sourced linear-api.sh
# (gate-check.sh always has) has made get_issue available; otherwise that
# tier is skipped and DOR_STATUS resolves to unavailable/2 same as any other
# unreachable body source.

# ── Shared dimension vocabulary (dor-quality-score design.md Decision 6) ───
# The one place these keys are defined. Documented in
# docs/dor-readiness.md. `requirement_completeness` carries no weight — only
# a future semantic evaluator scores it (see ready.semantic in the manifest
# spec); it stays in the vocabulary array so the score's keys and the
# semantic evaluator's keys are drawn from one source.
DOR_DIMENSION_KEYS=(intent scope acceptance_criteria verification context test_uat dependencies constraints edge_cases completion requirement_completeness)

declare -A _DOR_DIMENSION_WEIGHTS=(
  [acceptance_criteria]=20
  [verification]=18
  [scope]=15
  [intent]=10
  [test_uat]=10
  [context]=8
  [completion]=5
  [dependencies]=5
  [constraints]=5
  [edge_cases]=4
)

# ── AC line pattern sets (design.md Decision 2/3/4) ─────────────────────────
# _DOR_OUTCOME_RE/_DOR_SELFVERIFY_RE deliberately do NOT match a bare
# backtick-quoted identifier — `PaymentRetryPolicy`, `InvoiceRepository` and
# similar class/file references are implementation detail, not an
# observable result, and matching them would let any AC that merely names a
# symbol dodge AC_IMPLEMENTATION_ONLY (every classifier below matches
# case-insensitively via `grep -qiP`, and AC lines are themselves
# lowercased by _dor_ac_lines, so an ALL_CAPS-vs-identifier distinction
# cannot survive either transform — a quoted *value*, never a quoted
# *name*, is the only safe backtick signal, and even that is covered below
# by the double-quote pattern instead). A bare 3-digit number in the HTTP
# status range (1xx-5xx) covers "returns 422"/"a 409 error" without
# requiring the word "status" immediately before it.
_DOR_IMPL_VERB_RE='\b(add|create|implement|refactor|migrate|wire|introduce|update|extract|rename|install|configure)\b'
_DOR_OUTCOME_RE='\b(returns?|responds?|displays?|shows?|renders?|emits?|logs?)\b|\b[1-5][0-9]{2}\b|within [0-9]+ ?(ms|s)\b|\bequals?\b|\bis (set|stored|visible|rejected|accepted)\b|\buser (can|cannot|sees)\b|error message|\bcount\b|[0-9]+ ?(ms|s|%|kb|mb)\b|"[^"]+"'
_DOR_SELFVERIFY_RE='\b[1-5][0-9]{2}\b|within [0-9]+ ?(ms|s)\b|\bequals?\b|\bis (set|stored|visible|rejected|accepted)\b|\buser (can|cannot|sees)\b|error message|[0-9]+ ?(ms|s|%|kb|mb)\b|"[^"]+"'
_DOR_EDGE_RE='\b(error|invalid|empty|expired|duplicate|limit|timeout|unauthori[sz]ed)\b'
_DOR_VAGUE_WIDENED_RE='\b(appropriate(ly)?|reasonabl[ey]|sufficient(ly)?|robust(ly)?|intuitive(ly)?|seamless(ly)?|graceful(ly)?)\b|\b(is|are|be|gets?) handled\b'
_DOR_BACKEND_CONTEXT_RE='`[A-Za-z0-9_./:-]*/[A-Za-z0-9_./:-]*`|\b(endpoint|controller|service|job|cron|worker|consumer|queue|CLI|command)\b'

# ── Internal helpers ─────────────────────────────────────────────────────

# _dor_test_user_content/_dor_test_data_content <body> — the same awk
# section-extraction pattern already used by planned-ticket-body-check.sh's
# _has_section_test_user/_has_section_scope, fixed per heading this file
# needs directly (no variable-built regex is ever passed to awk).
_dor_test_user_content() {
  awk '/^##[[:space:]]*Test User/ {found=1; next} found && /^##/ {exit} found {print}' <<<"$1"
}

# `## Test Data Provided` is excluded (planner-test-data-derivation): it is
# what a synthesized test-data chore SUPPLIES to its consumers, not data the
# ticket itself needs, so it is never read as this ticket's Test Data
# section — by this extractor or by _dor_td_items.
_dor_test_data_content() {
  awk '
    found && /^##/ {exit}
    /^##[[:space:]]*[Tt][Ee][Ss][Tt] [Dd][Aa][Tt][Aa]/ && tolower($0) !~ /^##[[:space:]]*test data provided/ {found=1; next}
    found {print}' <<<"$1"
}

# _dor_section_content <body> <alias-set-name> — one shared extractor for
# every new-hard-code section lookup (task 3.1). Alias sets are fixed
# literal lists defined right here — no caller-built regex ever reaches
# awk, matching _dor_test_user_content's safety convention. Tries each
# alias heading in order (case-insensitive), echoes the first non-blank
# section content found. Returns 1 when no alias heading yields content.
_dor_section_content() {
  local body="$1" set_name="$2"
  local -a aliases=()
  case "$set_name" in
  why) aliases=("Background / Motivation" "Motivation" "Problem" "Why" "Context" "Impact") ;;
  outcome) aliases=("Proposed Behaviour" "Proposed Changes" "Desired Outcome" "Goal" "Desired Behaviour" "Desired Behavior") ;;
  expected) aliases=("Expected Behaviour") ;;
  actual) aliases=("Actual Behaviour") ;;
  summary) aliases=("Summary") ;;
  out_of_scope) aliases=("Out of Scope") ;;
  constraints) aliases=("Constraints" "Non-functional" "Non-functional Requirements" "Performance" "Security") ;;
  dependencies) aliases=("Related Tickets" "Dependencies") ;;
  environment) aliases=("Environment") ;;
  *) return 1 ;;
  esac

  local a lower_a content
  for a in "${aliases[@]}"; do
    lower_a=$(echo "$a" | tr '[:upper:]' '[:lower:]')
    content=$(awk -v h="$lower_a" '
      { line = tolower($0) }
      line ~ ("^##[[:space:]]*" h "[[:space:]]*$") { found=1; next }
      found && /^##/ { exit }
      found { print }
    ' <<<"$body")
    if [ -n "$(echo "$content" | tr -d '[:space:]')" ]; then
      echo "$content"
      return 0
    fi
  done
  return 1
}

# _dor_is_placeholder <text> [summary] — true (exit 0) when <text> is blank,
# a bare TBD/TODO/N/A/none marker, consists only of unfilled `{...}`
# template token(s), or (when a summary is given) is a near-restatement of
# it (token Jaccard >= 0.8 — same tokenizer approach as
# audit-title-similarity.sh).
_dor_is_placeholder() {
  local text="$1" summary="${2:-}"
  local trimmed
  trimmed=$(echo "$text" | tr -d '[:space:]')
  [ -z "$trimmed" ] && return 0

  local stripped
  stripped=$(echo "$text" | grep -viP '^\s*(TBD|TODO|N/?A|none)\s*$' | tr -d '[:space:]')
  [ -z "$stripped" ] && return 0

  # Unfilled template token: every non-blank line is a bare {...} — no
  # actual prose remains once brace-only lines are dropped.
  local no_braces
  no_braces=$(echo "$text" | grep -vP '^\s*\{[^}]*\}\s*$' | tr -d '[:space:]')
  [ -z "$no_braces" ] && return 0

  if [ -n "$summary" ]; then
    local set1 set2 intersection union score
    set1=$(echo "$text" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9[:space:]]//g' | tr -s '[:space:]' '\n' | sort -u | grep -v '^$')
    set2=$(echo "$summary" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9[:space:]]//g' | tr -s '[:space:]' '\n' | sort -u | grep -v '^$')
    if [ -n "$set1" ] && [ -n "$set2" ]; then
      intersection=$(comm -12 <(echo "$set1") <(echo "$set2") | wc -l)
      union=$(comm <(echo "$set1") <(echo "$set2") | wc -l)
      if [ "$union" -gt 0 ] 2>/dev/null; then
        score=$(awk -v i="$intersection" -v u="$union" 'BEGIN { printf "%.2f", i / u }')
        if awk -v s="$score" 'BEGIN { exit !(s >= 0.8) }'; then
          return 0
        fi
      fi
    fi
  fi

  return 1
}

# _dor_ac_lines <body> — Acceptance Criteria section lines, normalised
# (lowercase, collapsed whitespace, bullet/checkbox/number stripped) and
# deduplicated (task 4.1). Falls back to the whole body when no `##
# Acceptance Criteria` heading is found (mirrors _has_section_ac's loose
# checkbox-anywhere fallback). Shared by every AC-derived signal: AC_VAGUE,
# AC_IMPLEMENTATION_ONLY, VERIFICATION_REQUIRED_NOT_SELF_VERIFYING,
# VPLAN_MISSING's satisfied-by-AC rule, and the score/gaps computation.
_dor_ac_lines() {
  local body="$1" section
  section=$(awk '/^##[[:space:]]*Acceptance Criteria/ {found=1; next} found && /^##/ {exit} found {print}' <<<"$body")
  [ -n "$(echo "$section" | tr -d '[:space:]')" ] || section="$body"
  echo "$section" |
    grep -E '^[[:space:]]*(-[[:space:]]*\[[ xX]\]|-|\*|[0-9]+[.)])[[:space:]]+\S' |
    sed -E 's/^[[:space:]]*(-[[:space:]]*\[[ xX]\]|-|\*|[0-9]+[.)])[[:space:]]*//' |
    tr '[:upper:]' '[:lower:]' |
    sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//' |
    awk '!seen[$0]++ && length($0) > 0'
}

# Per-line classifiers (task 4.2/design.md Decision 2/4).
_dor_ac_is_impl() {
  grep -qiP "$_DOR_IMPL_VERB_RE" <<<"$1" 2>/dev/null
}
_dor_ac_is_outcome() {
  grep -qiP "$_DOR_OUTCOME_RE" <<<"$1" 2>/dev/null
}
_dor_ac_is_self_verifying() {
  grep -qiP "$_DOR_SELFVERIFY_RE" <<<"$1" 2>/dev/null
}
_dor_ac_is_edge_case() {
  grep -qiP "$_DOR_EDGE_RE" <<<"$1" 2>/dev/null
}

# _dor_ac_count <body> — approximate acceptance-criteria row count, used only
# to size VPLAN_ROW_GAP's comparison. Counts only inside the `## Acceptance
# Criteria` section (up to the next level-1/2 heading; `###` subsections stay
# in), so other checkbox lists — e.g. an Environment `- [X] Local` / `- [ ]
# UAT` checklist — never inflate it (#535). Falls back to the whole body only
# when that section is absent or empty. Checkbox items first (the documented
# `- [ ]` shape), falling back to any bullet/numbered/AC-prefixed line.
_dor_ac_count() {
  local body="$1" section n
  section=$(awk '/^##[[:space:]]*Acceptance Criteria/ {found=1; next} found && /^#/ && !/^###/ {exit} found {print}' <<<"$body")
  [ -n "$(echo "$section" | tr -d '[:space:]')" ] || section="$body"
  n=$(echo "$section" | grep -cP '^\s*- \[[ xX]\]\s' 2>/dev/null || true)
  n="${n//[^0-9]/}"
  if [ -z "$n" ] || [ "$n" -eq 0 ] 2>/dev/null; then
    n=$(echo "$section" | grep -cE '^\s*[-*]\s|^\s*[0-9]+[.)]\s|^\s*AC[:]' 2>/dev/null || true)
    n="${n//[^0-9]/}"
  fi
  [ -n "$n" ] || n=0
  echo "$n"
}

# _dor_test_user_resolves <body> <catalog-path> — exit 0 resolved, 1
# unresolved (task 4.6). An explicit email+password pair always resolves
# without touching the catalog; otherwise a role token is extracted from the
# section (a `role:` label or a backticked identifier) and checked against
# the catalog's roles[] via get_test_users_by_role. No extractable role is
# unresolved.
_dor_test_user_resolves() {
  local body="$1" catalog_path="$2" content role count
  content=$(_dor_test_user_content "$body")

  if grep -qiP 'email[:\s]*\S+@\S+\.\S+' <<<"$content" 2>/dev/null &&
    grep -qiP 'password' <<<"$content" 2>/dev/null; then
    return 0
  fi

  role=$(echo "$content" | grep -oiP '(role[:\s]*\K[A-Za-z_-]+|`\K[A-Za-z_-]+(?=`))' 2>/dev/null | head -1)
  [ -n "$role" ] || return 1

  count=$(get_test_users_by_role "$role" "$catalog_path" 2>/dev/null | jq 'length' 2>/dev/null || echo 0)
  [ "${count:-0}" -gt 0 ] 2>/dev/null
}

# _dor_test_data_state <body> — echoes missing|unseeded|ok (task 4.7). A
# heading absent, or present with only whitespace, is "missing". A heading
# present whose only non-blank lines are the loose check's own bare trigger
# words (planned-ticket-body-check.sh's _has_section_test_data accepts any
# of these appearing ANYWHERE with no further detail) is "unseeded" — that
# loose check is satisfied but no concrete data setup was actually
# described. Anything else is "ok".
_dor_test_data_state() {
  local body="$1" content trimmed stripped
  content=$(_dor_test_data_content "$body")
  trimmed=$(echo "$content" | tr -d '[:space:]')

  if [ -z "$trimmed" ]; then
    echo "missing"
    return
  fi

  stripped=$(echo "$content" |
    grep -viP '^\s*(test data( prerequisites)?:?|prerequisites?:?|n/?a|none|tbd|todo)\s*$' |
    tr -d '[:space:]')
  if [ -z "$stripped" ]; then
    echo "unseeded"
    return
  fi

  echo "ok"
}

# ── Test-data provenance (TEST_DATA_UNSOURCED, issue #505) ─────────────────
# Reads the `Source: <kind>[:<value>]` grammar defined by
# ticket-planner/docs/test-data-source.md (the contract; change it there
# first) from a ticket body's two documented ticket-level forms:
#   - `## Test Data Prerequisites` list items: `- <what>. Source: <source>`
#   - the Verification Plan table's `Test data needed` cell:
#     `<what> (Source: <source>)`
# Normalisation mirrors ticket-planner/lib/planner-crosscheck-testdata.sh:
# markers case-insensitive, `*` removed, `_` removed where it wraps a word,
# the LAST `Source:` wins, backticks ignored, trailing `.,;:!` stripped, kind
# lowercased, the same "none" phrasings. One deliberate difference: the
# `Source:` marker must not be glued to a preceding letter, so a cell reading
# `Resource: ...` is not a source.

# The closed kind set is the contract's; kept here as a literal list.
_DOR_TD_SOURCE_KINDS="exists seeded-by external generate none"

# Max items named in a TEST_DATA_UNSOURCED detail before summarising.
_DOR_TD_MAX_ITEMS=10

# What the #499 Verification Plan composer writes in a cell no Verification
# Notes entry covered.
_DOR_TD_NOT_RECORDED="not recorded in spec"

# _dor_td_safe <text> — one log-safe line: `|` → `/`, CR/LF → space.
_dor_td_safe() {
  printf '%s' "$1" | tr '|\r\n' '/  '
}

_dor_td_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# _dor_td_norm <text> — drop `*`/CR, unwrap `_word_`, canonicalise markers.
_dor_td_norm() {
  printf '%s' "$1" | tr -d '\r*' |
    sed -E 's/(^|[[:space:]])_+([A-Za-z])/\1\2/g; s/([A-Za-z.:])_+([[:space:]]|$)/\1\2/g' |
    sed -E 's/(^|[^A-Za-z])[Tt][Ee][Ss][Tt][ -]?[Dd][Aa][Tt][Aa][[:space:]]*:/\1Test data:/g; s/(^|[^A-Za-z])[Ss][Oo][Uu][Rr][Cc][Ee][[:space:]]*:/\1Source:/g'
}

# _dor_td_is_none <data> — the contract's "no test data" phrasings, plus a
# bare em/en dash (a table cell left as `—`).
_dor_td_is_none() {
  local d
  d=$(_dor_td_trim "$1")
  d="${d#Test data:}"
  d=$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]' | tr -d '`')
  d=$(_dor_td_trim "$d")
  d="${d%%[.;,]*}"
  d=$(_dor_td_trim "$d")
  case "$d" in
  "" | none | none\ * | none\(* | n/a | n/a\ * | na | - | — | – | nothing | nothing\ * | \
    not\ applicable* | no\ special\ data* | no\ special\ test\ data* | no\ test\ data* | \
    no\ data\ required* | no\ data\ needed* | no\ setup* | no\ special\ setup*) return 0 ;;
  esac
  return 1
}

# _dor_td_is_test_built <data> — data the test builds itself with no stored
# state behind it (a token it signs), which has nothing to own: no Source or
# `Source: none` is correct for it. Mirrors ticket-planner's
# `_planner_testdata_is_test_built` (planner-crosscheck-testdata.sh) — keep
# them in step, so Crosscheck and this check agree on the same row
# (rehearsal F80). Naming stored records (a count like `1 user`, `in state`,
# `seeded`, `existing`, `registered`) keeps it a real need.
_dor_td_is_test_built() {
  local d
  d=$(printf '%s' "${1//\`/}" | tr '[:upper:]' '[:lower:]')
  [[ "$d" =~ (^|[^a-z])(test-built|test[[:space:]]built|built[[:space:]](in|by|inside|within)[[:space:]]the[[:space:]]test|built[[:space:]]in-test|(created|constructed|signed|generated)[[:space:]](in|by)[[:space:]]the[[:space:]]test|the[[:space:]]test[[:space:]](builds|creates|signs|constructs))([^a-z]|$) ]] || return 1
  [[ "$d" =~ (^|[^a-z0-9])[0-9]+[[:space:]]+[a-z] ]] && return 1
  [[ "$d" =~ (^|[^a-z])(in[[:space:]]state|seeded|seed|pre-existing|existing|registered)([^a-z]|$) ]] && return 1
  return 0
}

# _dor_td_is_not_recorded <data> — the #499 composer's placeholder cell.
_dor_td_is_not_recorded() {
  local d
  d=$(_dor_td_trim "$1")
  d=$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]')
  d="${d%.}"
  [ "$d" = "$_DOR_TD_NOT_RECORDED" ]
}

# _dor_td_legacy_sourced <data> — conservative provenance markers for a
# legacy body (issue #505's suggested heuristics). Never consulted for a
# body that carries the contract — there, only the grammar counts, so this
# check and the planner's Crosscheck cannot disagree on a contract ticket.
#   - "seeded/provided/generated/created/supplied/loaded/imported by <party>",
#     unless the WHOLE party (after an optional the/a/an) is a placeholder
#     word — "by someone", "by the business" are rejected, "by the business
#     team" is not;
#   - a path: contains `/` and either a file extension, a leading `./`,
#     `../` or `/`, or a trailing `/` (a directory); or a URI (`s3://…`,
#     `https://…`);
#   - a tracker id: 2-10 uppercase letters, `-`, a number, minus a list of
#     standards/product-code prefixes that share the shape.
_DOR_TD_BY_RE='\b(seeded|provided|generated|created|supplied|loaded|imported) by\s+(?>(?:(?:the|a|an)\s+)?)(?!(?:someone|somebody|anyone|whoever|tbd|tba|todo|business|them|us|tester|testers|qa|user|users|customer|client)\s*(?:[.,;:!?)]|$))[\w`./-]'
_DOR_TD_PATH_RE='(?:^|[\s(`])(?:\.{1,2}/|/)[\w.-]+|(?:^|[\s(`])[\w.-]+/[\w./-]*\.[A-Za-z][A-Za-z0-9]{0,5}\b|(?:^|[\s(`])[\w.-]+/(?:[\w.-]+/)*(?=[\s.,;:)`]|$)|\b[a-z][a-z0-9+.-]*://\S+'
_DOR_TD_TRACKER_RE='\b(?!(?:COVID|SKU|UTF|ISO|SHA|RFC|TLS|SSL|HTTP|AES|RSA|MD|CVE|PCI|WCAG|ECMA|IEEE|ANSI|SQL|HTML|CSS|ES|PO|INV|ORD|REF|ID|NO|EUR|USD|GBP|ZAR|GMT|UTC|IPV|SOC)-)[A-Z]{2,10}-[0-9]+\b'
_dor_td_legacy_sourced() {
  local d="$1"
  grep -qiP "$_DOR_TD_BY_RE" <<<"$d" 2>/dev/null && return 0
  grep -qP "$_DOR_TD_PATH_RE" <<<"$d" 2>/dev/null && return 0
  grep -qP "$_DOR_TD_TRACKER_RE" <<<"$d" 2>/dev/null && return 0
  return 1
}

# _dor_td_parse <normalised item text> — echoes
#   <has_source:0|1>\x1f<data>\x1f<kind>\x1f<value>
# The LAST `Source:` wins. The Verification Plan cell form
# `<what> (Source: <source>)` drops the closing paren, including when
# punctuation follows it (`(Source: seeded-by:pack).`). A `seeded-by` value
# is cut at its first whitespace, as Crosscheck does.
_dor_td_parse() {
  local text="$1" data src kind value paren=0 prev
  if [[ "$text" != *"Source:"* ]]; then
    printf '0\037%s\037\037\n' "$(_dor_td_trim "$text")"
    return
  fi
  data=$(_dor_td_trim "${text%Source:*}")
  src="${text##*Source:}"
  if [[ "$data" == *"(" ]]; then
    data=$(_dor_td_trim "${data%(}")
    paren=1
  fi
  src="${src//\`/}"
  src=$(_dor_td_trim "$src")
  prev=""
  while [ "$src" != "$prev" ]; do
    prev="$src"
    while [[ "$src" =~ [.,\;:!]$ ]]; do src="${src%?}"; done
    if [ "$paren" = "1" ] && [[ "$src" == *")" ]]; then
      src="${src%)}"
      paren=0
    fi
    src=$(_dor_td_trim "$src")
  done
  if [[ "$src" == *:* ]]; then
    kind="${src%%:*}"
    value="${src#*:}"
  else
    kind="${src%%[[:space:]]*}"
    value=""
  fi
  kind=$(_dor_td_trim "$kind" | tr '[:upper:]' '[:lower:]')
  value=$(_dor_td_trim "$value")
  if [ "$kind" = "seeded-by" ]; then
    value="${value%%[[:space:]]*}"
    while [[ "$value" =~ [.,\;:!\)]$ ]]; do value="${value%?}"; done
  fi
  printf '1\037%s\037%s\037%s\n' "$data" "$kind" "$value"
}

# _dor_td_known_kind <kind> — member of the contract's closed set?
_dor_td_known_kind() {
  [ -n "$1" ] || return 1
  case " ${_DOR_TD_SOURCE_KINDS} " in *" $1 "*) return 0 ;; esac
  return 1
}

# _dor_td_classify <normalised item text> <legacy:true|false>
# Echoes "<sourced|unsourced|na>\x1f<reason>".
_dor_td_classify() {
  local text="$1" legacy="$2" has data kind value
  IFS=$'\037' read -r has data kind value < <(_dor_td_parse "$text")
  if _dor_td_is_none "$data"; then
    printf 'na\037test data none\n'
    return
  fi
  if { [ "$has" = "0" ] || [ -z "$kind" ] || [ "$kind" = "none" ]; } && _dor_td_is_test_built "$data"; then
    printf 'na\037test data built by the test\n'
    return
  fi
  if _dor_td_is_not_recorded "$data" && [ "$has" = "0" ]; then
    printf 'unsourced\037verification note not recorded\n'
    return
  fi
  if [ "$has" = "1" ]; then
    case "$kind" in
    exists | external)
      if [ -n "$value" ]; then printf 'sourced\037%s\n' "$kind"; else printf 'unsourced\037%s with empty value\n' "$kind"; fi
      ;;
    seeded-by)
      if [[ "$value" =~ ^[A-Za-z0-9_-]+$ ]]; then printf 'sourced\037seeded-by\n'; else printf 'unsourced\037seeded-by without a slug\n'; fi
      ;;
    generate) printf 'unsourced\037generate\n' ;;
    none) printf 'unsourced\037Source none on non-empty test data\n' ;;
    "") printf 'unsourced\037empty Source\n' ;;
    *)
      # A legacy body's informal "Source: the staging DB" says where the
      # data comes from in prose; only a contract body holds it to the
      # closed kind set.
      if [ "$legacy" = "true" ]; then
        printf 'sourced\037informal Source\n'
      else
        printf 'unsourced\037unknown kind %s\n' "${kind:0:24}"
      fi
      ;;
    esac
    return
  fi
  if [ "$legacy" = "true" ] && _dor_td_legacy_sourced "$data"; then
    printf 'sourced\037legacy marker\n'
    return
  fi
  printf 'unsourced\037no Source\n'
}

# _dor_td_items <body> — every test-data item the body names, one per line:
#   <label>\x1f<text>
# label: tdp#<n> (Test Data Prerequisites item) or vplan#<n> (Verification
# Plan row). Fenced code blocks are ignored.
#   - Test Data section: list items (`-`/`*`/`+`/`1.`/`1)`). Table data rows
#     are items too; prose lines count only when the section has neither (a
#     legacy free-text section).
#   - Nesting. A wrapped continuation line, an unindented line directly
#     under an item (no blank line between), and a nested sub-bullet WITHOUT
#     its own `Source:` are detail: they are appended to the item they sit
#     under. A nested sub-bullet WITH its own `Source:` is a test-data item
#     of its own — joining it would let a sibling's Source hide a
#     `generate`, because the last Source on a joined line wins. Its parent
#     stays an item (and is unsourced unless it has its own Source), except
#     when the parent is only a lead-in — its own text ends in `:` and has
#     no Source, like `- Upload files:` — which is dropped so that only its
#     children are counted. An unindented (lazy) continuation line that
#     carries its own `Source:` is likewise an item of its own, unless it is
#     a mid-sentence wrap (the item so far does not end in `.!?:;` and the
#     line starts lower-case), which joins.
#   - Verification Plan table: the `Test data needed` cell (header cell
#     containing "test data"), when non-empty.
#   - In either table, a `Source` header column is appended as
#     ` Source: <cell>` (last Source wins, so it overrides an inline one).
# Cells are split on unescaped `|` only: `\|` (how the #499 composer escapes
# a pipe inside a cell) is swapped for a sentinel first.
_dor_td_items() {
  printf '%s\n' "$1" | tr -d '\r' | awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function indent(s,   m) { m = s; gsub(/\t/, "    ", m); match(m, /^ */); return RLENGTH }
    function cells(line, arr,   n, i) {
      line = trim(line); gsub(/\\\|/, "\001", line)
      sub(/^\|/, "", line); sub(/\|$/, "", line)
      n = split(line, arr, "|")
      for (i = 1; i <= n; i++) gsub(/\001/, "|", arr[i])
      return n
    }
    function hassrc(s,   l) { l = tolower(s); gsub(/[*_]/, "", l); return l ~ /(^|[^a-z])source[ \t]*:/ }
    function leadin(s,   l) { l = s; gsub(/[*_`]/, "", l); l = trim(l); return !hassrc(s) && l ~ /:$/ }
    function additem(t) { ni++; txt[ni] = t; own[ni] = t; kids[ni] = 0; return ni }
    function append(i, t) { if (t != "") txt[i] = txt[i] " " t }
    function close_item() { open = 0 }
    /^[ \t]*```/ { fence = !fence; next }
    fence { next }
    /^##[ \t]/ && !/^###/ {
      close_item()
      h = tolower($0); sub(/^##[ \t]+/, "", h); gsub(/[*_]/, "", h)
      sec = ""
      if (index(h, "test data") == 1 && index(h, "test data provided") != 1) sec = "tdp"
      else if (index(h, "verification plan") == 1) sec = "vp"
      intable = 0
      next
    }
    /^#/ { close_item(); intable = 0; next }
    sec == "" { next }
    /^[ \t]*\|/ {
      close_item()
      if ($0 ~ /^[ \t]*\|[-:| \t]+\|?[ \t]*$/) next
      n = cells($0, c)
      if (!intable) {
        intable = 1; srccol = 0; tdcol = 0
        for (i = 1; i <= n; i++) {
          v = tolower(trim(c[i])); gsub(/[*_`]/, "", v)
          if (v == "source") srccol = i
          else if (index(v, "test data") > 0) tdcol = i
        }
        next
      }
      s = (srccol > 0 && srccol <= n) ? trim(c[srccol]) : ""
      if (sec == "tdp") {
        t = ""
        for (i = 1; i <= n; i++) {
          if (i == srccol) continue
          v = trim(c[i])
          if (v != "") t = t (t == "" ? "" : "; ") v
        }
        if (t != "" && s != "") t = t " Source: " s
        if (t != "") { listed = 1; additem(t) }
      } else if (sec == "vp" && tdcol > 0 && tdcol <= n) {
        v = trim(c[tdcol])
        if (v != "" && s != "") v = v " Source: " s
        if (v != "") { vn++; print "vplan#" vn "\037" v }
      }
      next
    }
    { intable = 0 }
    sec != "tdp" { next }
    /^[ \t]*$/ { blank = 1; next }
    /^[ \t]*([-*+]|[0-9]+[.)])[ \t]+/ {
      ind = indent($0)
      t = $0; sub(/^[ \t]*([-*+]|[0-9]+[.)])[ \t]+/, "", t); t = trim(t)
      blank = 0
      if (open && ind > curind) {
        if (t == "") next
        if (hassrc(t)) {
          # A sourced sub-bullet is its own item.
          tgt = additem(t); tgtind = ind; kids[par]++
        } else if (tgt != par && ind > tgtind) {
          append(tgt, t)
        } else {
          append(par, t); tgt = par; tgtind = curind
        }
        next
      }
      close_item()
      if (t != "") { par = additem(t); tgt = par; tgtind = ind; curind = ind; open = 1; listed = 1 }
      next
    }
    {
      t = trim($0)
      ind = indent($0)
      if (open && ind > curind) { append(tgt, t); blank = 0; next }
      if (open && !blank) {
        # Unindented (lazy) continuation. A mid-sentence wrap joins; a line
        # that starts a new sentence and carries its own Source is an item.
        if (hassrc(t) && !(txt[tgt] !~ /[.!?:;]$/ && t ~ /^[a-z]/)) {
          par = additem(t); tgt = par; tgtind = ind; curind = ind; blank = 0; next
        }
        append(tgt, t); blank = 0; next
      }
      close_item()
      pn++; prose[pn] = t
      blank = 0
    }
    END {
      for (i = 1; i <= ni; i++) {
        if (kids[i] > 0 && leadin(own[i])) continue
        tn++; print "tdp#" tn "\037" txt[i]
      }
      if (!listed) {
        for (i = 1; i <= pn; i++) {
          l = tolower(prose[i])
          if (l ~ /^(test data( prerequisites)?:?|prerequisites?:?|n\/?a|none|tbd|todo)$/) continue
          print "tdp#" i "\037" prose[i]
        }
      }
    }
  '
}

# _dor_test_data_source_state <body> — evaluates provenance. Sets, in the
# caller's scope (dynamic scoping, like _dor_score):
#   td_src_contract  true when the body carries the Source contract: at
#                    least one item's Source parses to a KNOWN kind. An
#                    informal "Data source: billing team" or "Source: the
#                    staging DB" does not make a contract body, and neither
#                    does a `## Planner Context` block on its own — a planned
#                    ticket written before ticket-planner 0.17.0 has one and
#                    no Source fields, and must keep passing.
#   td_src_total     items that name data (sourced + unsourced)
#   td_src_unsourced unsourced item count
#   td_src_detail    "<label> (<reason>); ..." for the unsourced items,
#                    capped at _DOR_TD_MAX_ITEMS, log-safe
_dor_test_data_source_state() {
  local body="$1" label text norm verdict reason legacy="true" has data kind value
  local -a labels=() texts=() listed=()
  td_src_contract="false"
  td_src_total=0
  td_src_unsourced=0
  td_src_detail=""

  while IFS=$'\037' read -r label text; do
    [ -n "$label" ] || continue
    norm=$(_dor_td_norm "$text")
    labels+=("$label")
    texts+=("$norm")
    if [ "$td_src_contract" = "false" ] && [[ "$norm" == *"Source:"* ]]; then
      IFS=$'\037' read -r has data kind value < <(_dor_td_parse "$norm")
      _dor_td_known_kind "$kind" && td_src_contract="true"
    fi
  done < <(_dor_td_items "$body")

  [ "$td_src_contract" = "true" ] && legacy="false"

  local i
  for ((i = 0; i < ${#labels[@]}; i++)); do
    IFS=$'\037' read -r verdict reason < <(_dor_td_classify "${texts[$i]}" "$legacy")
    case "$verdict" in
    sourced) td_src_total=$((td_src_total + 1)) ;;
    unsourced)
      td_src_total=$((td_src_total + 1))
      td_src_unsourced=$((td_src_unsourced + 1))
      listed+=("${labels[$i]} (${reason})")
      ;;
    esac
  done

  local out="" n=0 it
  for it in "${listed[@]}"; do
    n=$((n + 1))
    [ "$n" -le "$_DOR_TD_MAX_ITEMS" ] && out="${out}${out:+; }${it}"
  done
  [ "$n" -gt "$_DOR_TD_MAX_ITEMS" ] && out="${out}; and $((n - _DOR_TD_MAX_ITEMS)) more"
  td_src_detail=$(_dor_td_safe "$out")
}

# _dor_record <code> <pass:true|false|null> <class> <detail>
# Merges one entry into the running $DOR_CHECKS object.
_dor_record() {
  local code="$1" pass="$2" class="$3" detail="$4"
  DOR_CHECKS=$(jq -c --arg code "$code" --argjson pass "$pass" --arg class "$class" --arg detail "$detail" \
    '.[$code] = {pass: $pass, class: $class, detail: $detail}' <<<"$DOR_CHECKS")
}

# _dor_json_array <elements...> — bash array to a compact JSON array.
_dor_json_array() {
  if [ "$#" -eq 0 ]; then
    echo "[]"
    return
  fi
  printf '%s\n' "$@" | jq -R . | jq -cs .
}

# _dor_resolve_type <TID> <override>
_dor_resolve_type() {
  local tid="$1" override="$2" type=""
  if [ -n "$override" ]; then
    echo "$override"
    return
  fi
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    type=$(get_ticket_manifest_field "$tid" type 2>/dev/null) || type=""
  fi
  [ -n "$type" ] && [ "$type" != "null" ] || type="feature"
  echo "$type"
}

# _dor_resolve_body <TID> <body-file> <no-fetch> — echoes resolved body text
# (empty if none found). Source order matches design.md Decision 5's gate
# order: an explicit --body file, then the planner's body.md, then (unless
# --no-fetch) the live ticket description. rc 1, nothing printed: the
# planner's body.md was refused (two-user deployment); the tracker's text
# never stands in for it.
_dor_resolve_body() {
  local tid="$1" body_file="$2" no_fetch="$3" body=""

  if [ -n "$body_file" ] && [ -f "$body_file" ]; then
    body=$(cat "$body_file" 2>/dev/null || true)
  fi

  if [ -z "$body" ] && declare -f resolve_planner_dir >/dev/null 2>&1; then
    local pdir
    pdir=$(resolve_planner_dir "$tid" 2>/dev/null) || true
    [ -z "$pdir" ] || wz_view "$pdir/body.md" || return 1
    if [ -n "$pdir" ] && [ -f "$pdir/body.md" ]; then
      body=$(cat "$_WZ_PATH" 2>/dev/null || true)
    fi
  fi

  if [ -z "$body" ] && [ "$no_fetch" != "true" ] && declare -f get_issue >/dev/null 2>&1; then
    local issue_json
    issue_json=$(get_issue "$tid" 2>/dev/null) || issue_json=""
    if [ -n "$issue_json" ]; then
      body=$(echo "$issue_json" | jq -r '.description // ""' 2>/dev/null || true)
    fi
  fi

  echo "$body"
}

# _dor_body_hash <text> — echoes "sha256:<hex>", or empty if neither
# sha256sum nor shasum is available (task 5.4).
_dor_body_hash() {
  local text="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    echo "sha256:$(printf '%s' "$text" | sha256sum | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    echo "sha256:$(printf '%s' "$text" | shasum -a 256 | awk '{print $1}')"
  else
    echo ""
  fi
}

# ── Section and unit identity (planner-refinement-convergence D3/D4) ──────

# _dor_section_records <body> <mode:sections|units> — emits one
# NUL-terminated record per section (or unit): "<key>\x1f<normalised text>".
#
#   - Split on `##` headings (exactly two #s — `###` folds into its parent).
#     Lines inside a ``` or ~~~ fence are never headings.
#   - Text before the first heading is keyed `_preamble` (omitted when blank).
#   - A repeated heading is keyed `<heading>#2`, `#3`, ...
#   - Normalisation: CR stripped, trailing whitespace stripped per line,
#     leading and trailing blank lines dropped — so a stray blank line never
#     reads as an edit.
#
# In `units` mode, a section whose heading matches the Acceptance Criteria
# heading the same way `_dor_ac_lines` matches it (`^##[[:space:]]*
# Acceptance Criteria`) is split further: every list or checkbox item
# (`_dor_ac_lines`'s item pattern) is its own unit keyed
# `<heading>/ac:<sha8 of the normalised item>`, the normalisation being
# `_dor_ac_lines`'s (marker stripped, lowercased, whitespace collapsed). The
# section's non-item text, when not blank, stays a unit under `<heading>`.
# A repeated identical item yields one unit.
_dor_section_records() {
  local body="$1" mode="${2:-sections}"
  printf '%s\n' "$body" | tr -d '\r' | awk -v mode="$mode" '
    function rtrim(s) { sub(/[ \t]+$/, "", s); return s }
    function flush(   txt, n, i, s, e, out, key) {
      if (!started) return
      n = split(buf, L, "\n")
      # buf always ends in "\n", so L[n] is empty — drop it.
      if (n > 0 && L[n] == "") n--
      s = 1; e = n
      while (s <= e && L[s] ~ /^[ \t]*$/) s++
      while (e >= s && L[e] ~ /^[ \t]*$/) e--
      out = ""
      for (i = s; i <= e; i++) out = out (i > s ? "\n" : "") L[i]
      key = cur
      if (key == "_preamble" && out == "") { buf = ""; return }
      printf "%s\037%s\036", key, out
      buf = ""
    }
    BEGIN { cur = "_preamble"; started = 1; buf = ""; fence = 0 }
    {
      line = rtrim($0)
      if (line ~ /^ ? ? ?(```|~~~)/) { fence = !fence }
      if (!fence && line ~ /^##([^#]|$)/) {
        flush()
        h = line
        sub(/^##[ \t]*/, "", h)
        h = rtrim(h)
        seen[h]++
        cur = (seen[h] > 1) ? h "#" seen[h] : h
        next
      }
      buf = buf line "\n"
    }
    END { flush() }
  ' | tr '\036' '\000' | if [ "$mode" = "units" ]; then
    local key text item_re norm_re line norm sha
    item_re='^[[:space:]]*(-[[:space:]]*\[[ xX]\]|-|\*|[0-9]+[.)])[[:space:]]+[^[:space:]]'
    norm_re='^[[:space:]]*(-[[:space:]]*\[[ xX]\]|-|\*|[0-9]+[.)])[[:space:]]*'
    while IFS=$'\037' read -r -d '' key text; do
      if [[ "$key" == "Acceptance Criteria"* ]] &&
        grep -qE "$item_re" <<<"$text"; then
        local rest="" seen_items=" "
        while IFS= read -r line; do
          if [[ "$line" =~ $item_re ]]; then
            norm=$(printf '%s\n' "$line" | sed -E "s/${norm_re}//" | tr '[:upper:]' '[:lower:]' |
              sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')
            [ -n "$norm" ] || continue
            sha=$(printf '%s' "$norm" | sha256sum | cut -c1-8)
            case "$seen_items" in *" $sha "*) continue ;; esac
            seen_items="${seen_items}${sha} "
            printf '%s/ac:%s\037%s\000' "$key" "$sha" "$norm"
          else
            rest="${rest}${line}"$'\n'
          fi
        done <<<"$text"
        if [ -n "$(printf '%s' "$rest" | tr -d '[:space:]')" ]; then
          printf '%s\037%s\000' "$key" "${rest%$'\n'}"
        fi
      else
        printf '%s\037%s\000' "$key" "$text"
      fi
    done
  else
    cat
  fi
}

# _dor_records_to_hashes — reads _dor_section_records output on stdin and
# echoes a compact JSON object: key -> "sha256:<hex>" of the record's text
# (same format as _dor_body_hash). Empty object for empty input.
_dor_records_to_hashes() {
  local key text hash
  local -a pairs=()
  while IFS=$'\037' read -r -d '' key text; do
    hash=$(_dor_body_hash "$text")
    [ -n "$hash" ] || return 1
    pairs+=("$key" "$hash")
  done
  if [ "${#pairs[@]}" -eq 0 ]; then
    echo "{}"
    return 0
  fi
  printf '%s\n' "${pairs[@]}" | jq -R . | jq -cs '[range(0; length; 2) as $i | {(.[$i]): .[$i + 1]}] | add // {}'
}

# _dor_section_hashes <body> — JSON object: section key -> "sha256:<hex>".
# Keys per _dor_section_records (`_preamble`, `<heading>`, `<heading>#2`).
_dor_section_hashes() {
  _dor_section_records "$1" sections | _dor_records_to_hashes
}

# _dor_unit_hashes <body> — JSON object: unit key -> "sha256:<hex>". Equals
# the section map, except each Acceptance Criteria item is its own unit
# (`<heading>/ac:<sha8>`), the section key keeping only non-item text.
_dor_unit_hashes() {
  _dor_section_records "$1" units | _dor_records_to_hashes
}

# Check profiles (planner-refinement-convergence D9): the strictness a
# verdict was computed under, recorded as ready.check_profile so
# ensure_ticket_readiness re-applies it when it recomputes on a body change.
# `planner-strict` = DOR_STRICT_TEST_DATA=true DOR_STRICT_VPLAN=true — the
# prefix planner_refinement_scan uses. Any other value (or none) means the
# host's own DOR_STRICT_* defaults.
_dor_check_ticket_ready_profiled() {
  local profile="$1"
  shift
  case "$profile" in
  planner-strict)
    DOR_STRICT_TEST_DATA=true DOR_STRICT_VPLAN=true check_ticket_ready "$@"
    ;;
  *)
    check_ticket_ready "$@"
    ;;
  esac
}

# _dor_readiness_extras [<check_profile>] — the extras object every
# set_ticket_readiness call in this file writes, built from the globals
# check_ticket_ready just set: score/dimensions/gaps, plus body_hash,
# section_hashes and unit_hashes when computed, plus check_profile when given.
_dor_readiness_extras() {
  local profile="${1:-}"
  jq -nc --argjson score "${DOR_SCORE:-null}" --argjson dims "${DOR_DIMENSIONS:-null}" \
    --argjson gaps "${DOR_GAPS:-null}" --arg hash "${DOR_BODY_HASH:-}" \
    --argjson sec "${DOR_SECTION_HASHES:-null}" --argjson units "${DOR_UNIT_HASHES:-null}" \
    --arg profile "$profile" \
    '{score: $score, dimensions: $dims, gaps: $gaps}
     + (if $hash != "" then {body_hash: $hash} else {} end)
     + (if $sec != null then {section_hashes: $sec} else {} end)
     + (if $units != null then {unit_hashes: $units} else {} end)
     + (if $profile != "" then {check_profile: $profile} else {} end)'
}

# _dor_score — pure function over check_ticket_ready's own already-computed
# local variables (design.md Decision 4). Bash's dynamic scoping makes the
# caller's `local`s visible here without threading two dozen parameters
# through an explicit signature — this must only ever be called from inside
# check_ticket_ready, after every dimension input below has been computed.
# Sets DOR_SCORE (integer) and DOR_DIMENSIONS (JSON object, dimension key ->
# earned points or null when inapplicable).
_dor_score() {
  local -A dims=()

  # acceptance_criteria (20) — 0 if no AC; else mean over unique AC lines of
  # (not vague * not impl-only).
  if [ "$ac_count" -eq 0 ]; then
    dims[acceptance_criteria]="0"
  else
    local _sum=0 _idx2
    for ((_idx2 = 0; _idx2 < ac_count; _idx2++)); do
      local _ok=1
      [ "${ac_is_vague[$_idx2]}" = "1" ] && _ok=0
      if [ "${ac_is_impl[$_idx2]}" = "1" ] && [ "${ac_is_outcome[$_idx2]}" != "1" ]; then
        _ok=0
      fi
      _sum=$((_sum + _ok))
    done
    dims[acceptance_criteria]=$(awk -v s="$_sum" -v n="$ac_count" -v w=20 'BEGIN { printf "%.2f", (s / n) * w }')
  fi

  # verification (18) — 1 if vplan with >=1 verifiable and no row gap; else
  # self-verifying AC ratio; 0.5 floor if vplan present.
  if [ "$vplan_found" = "true" ]; then
    local _vfrac="1"
    if [ "${VPLAN_VERIFIABLE:-0}" -eq 0 ] 2>/dev/null; then _vfrac="0.5"; fi
    local _ac_cnt_raw
    _ac_cnt_raw=$(_dor_ac_count "$body")
    if [ "$_ac_cnt_raw" -gt 0 ] 2>/dev/null && [ "${VPLAN_ROWS:-0}" -lt "$_ac_cnt_raw" ] 2>/dev/null; then
      _vfrac="0.5"
    fi
    dims[verification]=$(awk -v f="$_vfrac" -v w=18 'BEGIN { printf "%.2f", f * w }')
  elif [ "$ac_count" -gt 0 ]; then
    dims[verification]=$(awk -v s="$selfverify_count" -v n="$ac_count" -v w=18 'BEGIN { printf "%.2f", (s / n) * w }')
  else
    dims[verification]="0"
  fi

  # scope (15) — 0 absent; 0.6 present; 1 present + layer column parseable.
  if [ "$scope_present" != "true" ]; then
    dims[scope]="0"
  else
    local _layers
    _layers=$(_scope_layers "$body" 2>/dev/null)
    if [ -n "$_layers" ]; then
      dims[scope]="15.00"
    else
      dims[scope]="9.00"
    fi
  fi

  # intent (10) — 0/0.5/1 for neither/one/both of why + outcome.
  local _intent_frac="0"
  if [ "$has_why" = "true" ] && [ "$has_outcome" = "true" ]; then
    _intent_frac="1"
  elif [ "$has_why" = "true" ] || [ "$has_outcome" = "true" ]; then
    _intent_frac="0.5"
  fi
  dims[intent]=$(awk -v f="$_intent_frac" -v w=10 'BEGIN { printf "%.2f", f * w }')

  # test_uat (10) — inapplicable for backend-only scope; else mean of
  # test-user present, resolvable-or-catalog-absent, test-data ok (half
  # credit when the data is described but TEST_DATA_UNSOURCED fired).
  if [ "$backend_only" = "true" ]; then
    dims[test_uat]=""
  else
    local _tu_ok=0 _td_ok=0 _tu_resolve_ok=0
    [ "$test_user_present" = "true" ] && _tu_ok=1
    { [ "$test_user_resolved_state" = "resolved" ] || [ "$test_user_resolved_state" = "unevaluated" ]; } && _tu_resolve_ok=1
    [ "$test_data_state" = "ok" ] && _td_ok=1
    [ "$test_data_state" = "ok" ] && [ "${test_data_unsourced:-false}" = "true" ] && _td_ok=0.5
    dims[test_uat]=$(awk -v a="$_tu_ok" -v b="$_tu_resolve_ok" -v c="$_td_ok" -v w=10 'BEGIN { printf "%.2f", ((a + b + c) / 3) * w }')
  fi

  # context (8) — FE: nav path present; BE: entry point named; + environment
  # present.
  local _ctx_frac="0"
  if [ "$backend_only" = "true" ]; then
    grep -qiP "$_DOR_BACKEND_CONTEXT_RE" <<<"$body" 2>/dev/null && _ctx_frac="0.6"
  else
    [ "$nav_path_present" = "true" ] && _ctx_frac="0.6"
  fi
  local _env_present="false"
  _dor_section_content "$body" environment >/dev/null 2>&1 && _env_present="true"
  if [ "$_env_present" = "true" ]; then
    _ctx_frac=$(awk -v f="$_ctx_frac" 'BEGIN { v = f + 0.4; if (v > 1) v = 1; printf "%.2f", v }')
  fi
  dims[context]=$(awk -v f="$_ctx_frac" -v w=8 'BEGIN { printf "%.2f", f * w }')

  # completion (5) — 1 if Out of Scope non-placeholder or AC count >= 2;
  # else 0.5 if AC present.
  local _oos_content=""
  _oos_content=$(_dor_section_content "$body" out_of_scope 2>/dev/null) || _oos_content=""
  if { [ -n "$_oos_content" ] && ! _dor_is_placeholder "$_oos_content"; } || [ "$ac_count" -ge 2 ]; then
    dims[completion]="5.00"
  elif [ "$ac_count" -gt 0 ]; then
    dims[completion]="2.50"
  else
    dims[completion]="0"
  fi

  # dependencies (5) — 1 if Related Tickets/Dependencies non-placeholder or
  # manifest blocked_by non-empty; 0.5 if section present with "none".
  local _dep_content="" _blocked_by_nonempty="false"
  _dep_content=$(_dor_section_content "$body" dependencies 2>/dev/null) || _dep_content=""
  if [ -n "${tid:-}" ] && declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    local _bb _bb_len
    _bb=$(get_ticket_manifest_field "$tid" blocked_by 2>/dev/null)
    _bb_len=$(echo "$_bb" | jq 'length' 2>/dev/null) || _bb_len=0
    [ "${_bb_len:-0}" -gt 0 ] 2>/dev/null && _blocked_by_nonempty="true"
  fi
  if { [ -n "$_dep_content" ] && ! _dor_is_placeholder "$_dep_content"; } || [ "$_blocked_by_nonempty" = "true" ]; then
    dims[dependencies]="5.00"
  elif [ -n "$_dep_content" ]; then
    dims[dependencies]="2.50"
  else
    dims[dependencies]="0"
  fi

  # constraints (5) — 1 if a Constraints/Non-functional/Performance/Security
  # section, or an AC with a numeric bound.
  local _constraints_content=""
  _constraints_content=$(_dor_section_content "$body" constraints 2>/dev/null) || _constraints_content=""
  local _has_numeric_bound="false" _idx3
  for ((_idx3 = 0; _idx3 < ac_count; _idx3++)); do
    grep -qP '[0-9]+ ?(ms|s|%|kb|mb)\b' <<<"${ac_lines[$_idx3]}" 2>/dev/null && _has_numeric_bound="true"
  done
  if { [ -n "$_constraints_content" ] && ! _dor_is_placeholder "$_constraints_content"; } || [ "$_has_numeric_bound" = "true" ]; then
    dims[constraints]="5.00"
  else
    dims[constraints]="0"
  fi

  # edge_cases (4) — min(1, distinct edge-case AC lines / 2).
  local _edge_count=0 _idx4
  for ((_idx4 = 0; _idx4 < ac_count; _idx4++)); do
    [ "${ac_is_edge[$_idx4]}" = "1" ] && _edge_count=$((_edge_count + 1))
  done
  dims[edge_cases]=$(awk -v e="$_edge_count" -v w=4 'BEGIN { f = e / 2; if (f > 1) f = 1; printf "%.2f", f * w }')

  # ── assemble DOR_DIMENSIONS + DOR_SCORE ──────────────────────────────────
  local dim_json="{}" total_earned="0" total_weight=0 _k
  for _k in "${DOR_DIMENSION_KEYS[@]}"; do
    if [ "$_k" = "requirement_completeness" ]; then
      dim_json=$(jq -c --arg k "$_k" '.[$k] = null' <<<"$dim_json")
      continue
    fi
    local _w="${_DOR_DIMENSION_WEIGHTS[$_k]:-0}"
    local _v="${dims[$_k]:-}"
    if [ -z "$_v" ]; then
      dim_json=$(jq -c --arg k "$_k" '.[$k] = null' <<<"$dim_json")
      continue
    fi
    dim_json=$(jq -c --arg k "$_k" --argjson v "$_v" '.[$k] = $v' <<<"$dim_json")
    total_earned=$(awk -v t="$total_earned" -v v="$_v" 'BEGIN { printf "%.4f", t + v }')
    total_weight=$((total_weight + _w))
  done

  DOR_DIMENSIONS="$dim_json"
  if [ "$total_weight" -gt 0 ]; then
    DOR_SCORE=$(awk -v e="$total_earned" -v t="$total_weight" 'BEGIN { printf "%.0f", (e / t) * 100 }')
  else
    DOR_SCORE=0
  fi
}

# _dor_gaps — derives DOR_GAPS from already-computed caller locals plus the
# just-computed DOR_DIMENSIONS (design.md Decision 5). Must run after
# _dor_score.
_dor_gaps() {
  local -a gaps=()
  [ "$ac_count" -gt 0 ] && gaps+=("requirement_completeness")
  [ "$ac_count" -ge 2 ] && gaps+=("contradictory_requirements")
  [ "$scope_present" = "true" ] && gaps+=("deep_scope_ambiguity")
  local _edge_frac
  _edge_frac=$(echo "$DOR_DIMENSIONS" | jq -r '.edge_cases // 0' 2>/dev/null)
  if awk -v f="${_edge_frac:-0}" 'BEGIN { exit !(f > 0) }'; then
    gaps+=("edge_case_sufficiency")
  fi
  DOR_GAPS=$(_dor_json_array "${gaps[@]}")
}

# ── Public API ────────────────────────────────────────────────────────────

# check_ticket_ready <TID> [--body <file>] [--type <type>] [--catalog <file>]
#                     [--no-fetch]
check_ticket_ready() {
  local tid="$1"
  shift || true
  local body_file="" type_override="" catalog_override="" no_fetch="false"
  while [ $# -gt 0 ]; do
    case "$1" in
    --body)
      body_file="${2:-}"
      shift 2
      ;;
    --type)
      type_override="${2:-}"
      shift 2
      ;;
    --catalog)
      catalog_override="${2:-}"
      shift 2
      ;;
    --no-fetch)
      no_fetch="true"
      shift
      ;;
    *) shift ;;
    esac
  done

  DOR_STATUS="unavailable"
  DOR_MISSING="[]"
  DOR_ADVISORY="[]"
  DOR_CHECKS="{}"
  DOR_SCORE=""
  DOR_DIMENSIONS="{}"
  DOR_GAPS="[]"
  DOR_BODY_HASH=""
  DOR_SECTION_HASHES=""
  DOR_UNIT_HASHES=""

  local type body
  type=$(_dor_resolve_type "$tid" "$type_override")
  body=$(_dor_resolve_body "$tid" "$body_file" "$no_fetch") || body=""

  if [ -z "$body" ]; then
    DOR_STATUS="unavailable"
    return 2
  fi

  DOR_BODY_HASH=$(_dor_body_hash "$body")
  # Section/unit identity (planner-refinement-convergence D4) — empty on any
  # failure, which set_ticket_readiness reads as "no hashes" (old stale rule).
  DOR_SECTION_HASHES=$(_dor_section_hashes "$body" 2>/dev/null) || DOR_SECTION_HASHES=""
  DOR_UNIT_HASHES=$(_dor_unit_hashes "$body" 2>/dev/null) || DOR_UNIT_HASHES=""

  # Every matcher below reads the body without its `## Decisions` section
  # (planner-decisions-report D7): its bullets record how decisions were
  # settled and must never count as a section, a criterion or test data.
  # The three hashes above keep the original, so a status change still
  # shows as a changed `Decisions` unit.
  body=$(_body_without_section "$body" "Decisions")

  local missing=() advisory=()
  local strict_catalog="${DOR_STRICT_CATALOG:-false}"
  local strict_test_data="${DOR_STRICT_TEST_DATA:-false}"
  local strict_ac_impl="${DOR_STRICT_AC_IMPL:-false}"
  local strict_verification="${DOR_STRICT_VERIFICATION:-false}"
  local strict_vplan="${DOR_STRICT_VPLAN:-false}"

  # ── Scope + structural hard codes ────────────────────────────────────────
  local backend_only="false"
  if _scope_is_backend_only "$body"; then
    backend_only="true"
  fi

  local scope_present="false"
  if _has_section_scope "$body"; then
    scope_present="true"
    _dor_record "SCOPE_MISSING" "false" "hard" "Scope table present"
  else
    missing+=("SCOPE_MISSING")
    _dor_record "SCOPE_MISSING" "true" "hard" "no Scope table found"
  fi

  if _has_section_ac "$body"; then
    _dor_record "AC_MISSING" "false" "hard" "Acceptance Criteria present"
  else
    missing+=("AC_MISSING")
    _dor_record "AC_MISSING" "true" "hard" "no Acceptance Criteria found"
  fi

  local test_user_present="false" nav_path_present="false"
  if [ "$backend_only" = "true" ]; then
    _dor_record "TEST_USER_MISSING" "null" "inapplicable" "backend-only scope"
    _dor_record "NAV_PATH_MISSING" "null" "inapplicable" "backend-only scope"
  else
    if _has_section_test_user "$body"; then
      test_user_present="true"
      _dor_record "TEST_USER_MISSING" "false" "hard" "Test User section present"
    else
      missing+=("TEST_USER_MISSING")
      _dor_record "TEST_USER_MISSING" "true" "hard" "no Test User section found"
    fi

    # chore and security have no Navigation Path in their templates, and
    # planned-ticket-body-check.sh requires one only on feature/improvement
    # (rehearsal F51: a no-page chore was blocked here with nothing the
    # planner could add).
    if [ "$type" = "chore" ] || [ "$type" = "security" ]; then
      _dor_record "NAV_PATH_MISSING" "null" "inapplicable" "type=$type, no Navigation Path section"
    elif _has_section_nav_path "$body"; then
      nav_path_present="true"
      _dor_record "NAV_PATH_MISSING" "false" "hard" "Navigation Path present"
    else
      missing+=("NAV_PATH_MISSING")
      _dor_record "NAV_PATH_MISSING" "true" "hard" "no Navigation Path found"
    fi
  fi

  if [ "$type" = "bug" ]; then
    if _has_section_repro_steps "$body"; then
      _dor_record "REPRO_MISSING" "false" "hard" "reproduction steps present"
    else
      missing+=("REPRO_MISSING")
      _dor_record "REPRO_MISSING" "true" "hard" "no reproduction steps found (bug)"
    fi
  else
    _dor_record "REPRO_MISSING" "null" "inapplicable" "type=$type, not a bug"
  fi

  # ── INTENT_MISSING (design.md Decision 1) ────────────────────────────────
  local summary_content why_content outcome_content has_why="false" has_outcome="false"
  summary_content=$(_dor_section_content "$body" summary) || summary_content=""
  if [ "$type" = "bug" ]; then
    why_content=$(_dor_section_content "$body" actual) || why_content=""
    outcome_content=$(_dor_section_content "$body" expected) || outcome_content=""
  else
    why_content=$(_dor_section_content "$body" why) || why_content=""
    outcome_content=$(_dor_section_content "$body" outcome) || outcome_content=""
  fi
  if [ -n "$why_content" ] && ! _dor_is_placeholder "$why_content" "$summary_content"; then
    has_why="true"
  fi
  if [ -n "$outcome_content" ] && ! _dor_is_placeholder "$outcome_content" "$summary_content"; then
    has_outcome="true"
  fi

  if [ "$has_why" = "true" ] && [ "$has_outcome" = "true" ]; then
    _dor_record "INTENT_MISSING" "false" "hard" "why and outcome both present"
  else
    missing+=("INTENT_MISSING")
    _dor_record "INTENT_MISSING" "true" "hard" "missing intent (why=$has_why outcome=$has_outcome)"
  fi

  # ── REPRO_NO_EXPECTED_ACTUAL (bug only, independent of REPRO_MISSING) ────
  if [ "$type" = "bug" ]; then
    local expected_content actual_content
    expected_content=$(_dor_section_content "$body" expected) || expected_content=""
    actual_content=$(_dor_section_content "$body" actual) || actual_content=""
    if [ -n "$expected_content" ] && ! _dor_is_placeholder "$expected_content" "$summary_content" &&
      [ -n "$actual_content" ] && ! _dor_is_placeholder "$actual_content" "$summary_content"; then
      _dor_record "REPRO_NO_EXPECTED_ACTUAL" "false" "hard" "expected and actual behaviour both present"
    else
      missing+=("REPRO_NO_EXPECTED_ACTUAL")
      _dor_record "REPRO_NO_EXPECTED_ACTUAL" "true" "hard" "missing expected/actual behaviour"
    fi
  else
    _dor_record "REPRO_NO_EXPECTED_ACTUAL" "null" "inapplicable" "type=$type, not a bug"
  fi

  # ── AC line derivation (single canonical extraction + per-line
  # classification, task 4.1/4.2 — reused by AC_VAGUE, AC_IMPLEMENTATION_ONLY,
  # VERIFICATION_REQUIRED_NOT_SELF_VERIFYING, VPLAN_MISSING's satisfied-by-AC
  # rule, and the score/gaps computation) ──────────────────────────────────
  local -a ac_lines=()
  local _al
  while IFS= read -r _al; do
    [ -n "$_al" ] && ac_lines+=("$_al")
  done < <(_dor_ac_lines "$body")
  local ac_count=${#ac_lines[@]}

  local -a ac_is_vague=() ac_is_impl=() ac_is_outcome=() ac_is_selfverify=() ac_is_edge=()
  local _idx
  for ((_idx = 0; _idx < ac_count; _idx++)); do
    _al="${ac_lines[$_idx]}"
    audit_ac_testability "$_al" >/dev/null 2>&1 || true
    if [ "${VAGUE_AC_COUNT:-0}" -gt 0 ] 2>/dev/null; then
      ac_is_vague+=("1")
    elif grep -qiP "$_DOR_VAGUE_WIDENED_RE" <<<"$_al" 2>/dev/null && ! _dor_ac_is_self_verifying "$_al"; then
      ac_is_vague+=("1")
    else
      ac_is_vague+=("0")
    fi
    _dor_ac_is_impl "$_al" && ac_is_impl+=("1") || ac_is_impl+=("0")
    _dor_ac_is_outcome "$_al" && ac_is_outcome+=("1") || ac_is_outcome+=("0")
    _dor_ac_is_self_verifying "$_al" && ac_is_selfverify+=("1") || ac_is_selfverify+=("0")
    _dor_ac_is_edge_case "$_al" && ac_is_edge+=("1") || ac_is_edge+=("0")
  done

  # ── AC_VAGUE — original audit_ac_testability patterns (per line) plus the
  # DoR-only widened pass (design.md Decision 3), merged into one code
  # (task 4.3). audit-ac-testability.sh itself is never modified. ─────────
  local vague_count=0 vague_lines_list=""
  for ((_idx = 0; _idx < ac_count; _idx++)); do
    if [ "${ac_is_vague[$_idx]}" = "1" ]; then
      vague_count=$((vague_count + 1))
      vague_lines_list="${vague_lines_list}${vague_lines_list:+|}${ac_lines[$_idx]:0:80}"
    fi
  done
  if [ "$vague_count" -gt 0 ]; then
    missing+=("AC_VAGUE")
    _dor_record "AC_VAGUE" "true" "hard" "${vague_count} vague acceptance criteria: ${vague_lines_list}"
  else
    _dor_record "AC_VAGUE" "false" "hard" "no vague acceptance criteria detected"
  fi

  # ── AC_IMPLEMENTATION_ONLY (task 4.4, design.md Decision 2) ──────────────
  local impl_only_count=0
  for ((_idx = 0; _idx < ac_count; _idx++)); do
    if [ "${ac_is_impl[$_idx]}" = "1" ] && [ "${ac_is_outcome[$_idx]}" != "1" ]; then
      impl_only_count=$((impl_only_count + 1))
    fi
  done
  local ac_impl_class="advisory"
  [ "$strict_ac_impl" = "true" ] && ac_impl_class="hard"
  if [ "$ac_count" -gt 0 ] && [ "$impl_only_count" -eq "$ac_count" ]; then
    _dor_record "AC_IMPLEMENTATION_ONLY" "true" "$ac_impl_class" "all ${ac_count} acceptance criteria are implementation-only"
    if [ "$strict_ac_impl" = "true" ]; then
      missing+=("AC_IMPLEMENTATION_ONLY")
    else
      advisory+=("AC_IMPLEMENTATION_ONLY")
    fi
  else
    _dor_record "AC_IMPLEMENTATION_ONLY" "false" "$ac_impl_class" "at least one outcome-bearing acceptance criterion, or no acceptance criteria"
  fi

  # ── VERIFICATION_REQUIRED_NOT_SELF_VERIFYING + VPLAN_* (task 4.5/4.6) ────
  local selfverify_count=0
  for ((_idx = 0; _idx < ac_count; _idx++)); do
    [ "${ac_is_selfverify[$_idx]}" = "1" ] && selfverify_count=$((selfverify_count + 1))
  done

  local vplan_found="false"
  if declare -f vplan_parse >/dev/null 2>&1 && vplan_parse "$body" 2>/dev/null; then
    vplan_found="true"
  fi

  local satisfied_by_ac="false"
  if [ "$vplan_found" != "true" ] && [ "$ac_count" -gt 0 ] && [ $((selfverify_count * 2)) -ge "$ac_count" ]; then
    satisfied_by_ac="true"
  fi

  local verification_class="advisory"
  [ "$strict_verification" = "true" ] && verification_class="hard"
  if [ "$vplan_found" != "true" ] && [ "$selfverify_count" -eq 0 ]; then
    _dor_record "VERIFICATION_REQUIRED_NOT_SELF_VERIFYING" "true" "$verification_class" "no Verification Plan and no self-verifying acceptance criteria"
    if [ "$strict_verification" = "true" ]; then
      missing+=("VERIFICATION_REQUIRED_NOT_SELF_VERIFYING")
    else
      advisory+=("VERIFICATION_REQUIRED_NOT_SELF_VERIFYING")
    fi
  else
    _dor_record "VERIFICATION_REQUIRED_NOT_SELF_VERIFYING" "false" "$verification_class" "Verification Plan present, or acceptance criteria are self-verifying"
  fi

  local vplan_class="advisory"
  [ "$strict_vplan" = "true" ] && vplan_class="hard"

  if [ "$vplan_found" = "true" ]; then
    _dor_record "VPLAN_MISSING" "false" "$vplan_class" "Verification Plan table present"

    if [ "${VPLAN_VERIFIABLE:-0}" -eq 0 ] 2>/dev/null; then
      _dor_record "VPLAN_UNVERIFIABLE" "true" "$vplan_class" "no criteria marked verifiable in the table"
      if [ "$strict_vplan" = "true" ]; then
        missing+=("VPLAN_UNVERIFIABLE")
      else
        advisory+=("VPLAN_UNVERIFIABLE")
      fi
    else
      _dor_record "VPLAN_UNVERIFIABLE" "false" "$vplan_class" "${VPLAN_VERIFIABLE} criteria marked verifiable"
    fi

    local ac_count_raw
    ac_count_raw=$(_dor_ac_count "$body")
    if [ "$ac_count_raw" -gt 0 ] 2>/dev/null && [ "${VPLAN_ROWS:-0}" -lt "$ac_count_raw" ] 2>/dev/null; then
      _dor_record "VPLAN_ROW_GAP" "true" "$vplan_class" "${VPLAN_ROWS} table rows vs ${ac_count_raw} acceptance criteria"
      if [ "$strict_vplan" = "true" ]; then
        missing+=("VPLAN_ROW_GAP")
      else
        advisory+=("VPLAN_ROW_GAP")
      fi
    else
      _dor_record "VPLAN_ROW_GAP" "false" "$vplan_class" "table rows cover acceptance criteria count"
    fi
  elif [ "$satisfied_by_ac" = "true" ]; then
    _dor_record "VPLAN_MISSING" "null" "satisfied-by-ac" "no Verification Plan table, but ${selfverify_count}/${ac_count} acceptance criteria are self-verifying"
    _dor_record "VPLAN_ROW_GAP" "null" "inapplicable" "VPLAN_MISSING satisfied by self-verifying AC"
    _dor_record "VPLAN_UNVERIFIABLE" "null" "inapplicable" "VPLAN_MISSING satisfied by self-verifying AC"
  else
    _dor_record "VPLAN_MISSING" "true" "$vplan_class" "no Verification Plan table found"
    if [ "$strict_vplan" = "true" ]; then
      missing+=("VPLAN_MISSING")
    else
      advisory+=("VPLAN_MISSING")
    fi
    _dor_record "VPLAN_ROW_GAP" "null" "inapplicable" "VPLAN_MISSING already covers this"
    _dor_record "VPLAN_UNVERIFIABLE" "null" "inapplicable" "VPLAN_MISSING already covers this"
  fi

  # FLAG_NEEDS_INFO — reported here for completeness (design.md Decision 3:
  # the *live* exclusion consumers actually gate on is
  # ticket_dispatch_blocked_by_flags, evaluated independently and always
  # fresh — never satisfied from this cached report).
  if declare -f ticket_dispatch_blocked_by_flags >/dev/null 2>&1 &&
    ticket_dispatch_blocked_by_flags "$tid" 2>/dev/null; then
    missing+=("FLAG_NEEDS_INFO")
    _dor_record "FLAG_NEEDS_INFO" "true" "hard" "manifest flags contain needs-info"
  else
    _dor_record "FLAG_NEEDS_INFO" "false" "hard" "no needs-info flag"
  fi

  # ── Advisory codes ────────────────────────────────────────────────────────

  # TEST_USER_UNRESOLVED / CATALOG_ABSENT
  local catalog_path=""
  if [ -n "$catalog_override" ]; then
    [ -f "$catalog_override" ] && catalog_path="$catalog_override"
  elif declare -f resolve_test_user_catalog >/dev/null 2>&1; then
    catalog_path=$(resolve_test_user_catalog 2>/dev/null) || catalog_path=""
  fi

  local test_user_class="advisory"
  [ "$strict_catalog" = "true" ] && test_user_class="hard"
  local test_user_resolved_state="inapplicable"

  if [ "$backend_only" != "true" ] && _has_section_test_user "$body"; then
    if [ -z "$catalog_path" ]; then
      _dor_record "CATALOG_ABSENT" "true" "informational" "no test-user catalog resolved on this host"
      _dor_record "TEST_USER_UNRESOLVED" "null" "unevaluated" "CATALOG_ABSENT"
      test_user_resolved_state="unevaluated"
    else
      if _dor_test_user_resolves "$body" "$catalog_path"; then
        _dor_record "TEST_USER_UNRESOLVED" "false" "$test_user_class" "test user resolves against catalog"
        test_user_resolved_state="resolved"
      else
        _dor_record "TEST_USER_UNRESOLVED" "true" "$test_user_class" "test user does not resolve against catalog"
        test_user_resolved_state="unresolved"
        if [ "$strict_catalog" = "true" ]; then
          missing+=("TEST_USER_UNRESOLVED")
        else
          advisory+=("TEST_USER_UNRESOLVED")
        fi
      fi
    fi
  else
    _dor_record "TEST_USER_UNRESOLVED" "null" "inapplicable" "no Test User section to resolve"
  fi

  # TEST_DATA_MISSING / TEST_DATA_UNSEEDED
  # Severity (planner-test-data-derivation, design.md Decision 11):
  #   - contract body (an item's Source — in Test Data Prerequisites or a
  #     Verification Plan `Test data needed` cell — parses to a known kind):
  #     hard by default. Like TEST_DATA_UNSOURCED below, the default lives
  #     here in code, not in a per-process env var, because Refinement
  #     caches the verdict and ticket-auto's gate may recompute it in another
  #     process. An explicit DOR_STRICT_TEST_DATA=false demotes it to
  #     advisory. `chore` and `security` bodies are exempt from the contract
  #     default (planned-ticket-body-check.sh does not require their Test
  #     Data Prerequisites section either) — a synthesized test-data chore
  #     must never fail readiness on its own missing section.
  #   - legacy body: advisory unless DOR_STRICT_TEST_DATA=true (unchanged).
  # The contract is detected from the whole body here — when the Test Data
  # section is absent, a Verification Plan cell's Source still marks it.
  local td_src_contract="false" td_src_total=0 td_src_unsourced=0 td_src_detail=""
  _dor_test_data_source_state "$body"

  local test_data_class="advisory"
  if [ "$td_src_contract" = "true" ] && [ "$type" != "chore" ] && [ "$type" != "security" ]; then
    [ "${DOR_STRICT_TEST_DATA:-true}" = "true" ] && test_data_class="hard"
  else
    [ "$strict_test_data" = "true" ] && test_data_class="hard"
  fi

  local test_data_state
  test_data_state=$(_dor_test_data_state "$body")
  case "$test_data_state" in
  missing)
    _dor_record "TEST_DATA_MISSING" "true" "$test_data_class" "no Test Data section found"
    _dor_record "TEST_DATA_UNSEEDED" "null" "inapplicable" "TEST_DATA_MISSING already covers this"
    if [ "$test_data_class" = "hard" ]; then
      missing+=("TEST_DATA_MISSING")
    else
      advisory+=("TEST_DATA_MISSING")
    fi
    ;;
  unseeded)
    _dor_record "TEST_DATA_MISSING" "false" "$test_data_class" "Test Data section present"
    _dor_record "TEST_DATA_UNSEEDED" "true" "$test_data_class" "Test Data section has no concrete detail"
    if [ "$test_data_class" = "hard" ]; then
      missing+=("TEST_DATA_UNSEEDED")
    else
      advisory+=("TEST_DATA_UNSEEDED")
    fi
    ;;
  *)
    _dor_record "TEST_DATA_MISSING" "false" "$test_data_class" "Test Data section present"
    _dor_record "TEST_DATA_UNSEEDED" "false" "$test_data_class" "Test Data section has concrete detail"
    ;;
  esac

  # TEST_DATA_UNSOURCED (issue #505) — the section names data, but an item
  # does not say where it comes from (ticket-planner/docs/test-data-source.md).
  # Severity:
  #   - contract body (an item's Source parses to a known kind): hard by
  #     default. The default must
  #     not depend on a per-process env var: Refinement caches the verdict
  #     in the manifest and ticket-auto's gate may recompute it in another
  #     process, and the two must agree. DOR_STRICT_TEST_DATA_SOURCE=false
  #     (set on every process of a host) demotes it to advisory.
  #   - legacy body (neither): advisory, with conservative prose markers and
  #     informal `Source:` text counting as a source; promoted to hard only
  #     by the existing DOR_STRICT_TEST_DATA switch.
  #   A planned ticket created before the Source contract (Planner Context
  #   block, no Source fields) is a legacy body: it never fails by default.
  # Inapplicable when TEST_DATA_MISSING/TEST_DATA_UNSEEDED already fired.
  # The provenance state was computed above, before TEST_DATA_MISSING.
  local test_data_unsourced="false"
  if [ "$test_data_state" = "ok" ]; then
    local td_src_class="advisory" td_src_kind="legacy"
    if [ "$td_src_contract" = "true" ]; then
      td_src_kind="contract"
      [ "${DOR_STRICT_TEST_DATA_SOURCE:-true}" = "true" ] && td_src_class="hard"
    else
      [ "$strict_test_data" = "true" ] && td_src_class="hard"
    fi
    if [ "$td_src_unsourced" -gt 0 ]; then
      test_data_unsourced="true"
      _dor_record "TEST_DATA_UNSOURCED" "true" "$td_src_class" \
        "${td_src_unsourced} of ${td_src_total} test-data items have no usable Source (${td_src_kind}): ${td_src_detail}"
      if [ "$td_src_class" = "hard" ]; then
        missing+=("TEST_DATA_UNSOURCED")
      else
        advisory+=("TEST_DATA_UNSOURCED")
      fi
    elif [ "$td_src_total" -eq 0 ]; then
      _dor_record "TEST_DATA_UNSOURCED" "false" "$td_src_class" "no test-data items name data (all none)"
    else
      _dor_record "TEST_DATA_UNSOURCED" "false" "$td_src_class" "all ${td_src_total} test-data items state a source (${td_src_kind})"
    fi
  else
    _dor_record "TEST_DATA_UNSOURCED" "null" "inapplicable" "TEST_DATA_MISSING/TEST_DATA_UNSEEDED already covers this"
  fi

  # ── ticket-body-v2 codes (GitHub #773, dor-body-v2.sh) ───────────────────
  # Judged only on a body that carries the contract; advisory unless the
  # code's DOR_STRICT_* switch is true. Appends to missing/advisory.
  if declare -f _dor_body_v2_checks >/dev/null 2>&1; then
    _dor_body_v2_checks "$body" "$type"
  fi

  # ── Design reference (GitHub #858) ───────────────────────────────────────
  _dor_design_ref_check "$body" "$type" "$backend_only" "$nav_path_present"

  DOR_MISSING=$(_dor_json_array "${missing[@]}")
  DOR_ADVISORY=$(_dor_json_array "${advisory[@]}")

  # ── Diagnostic score, dimensions, gaps (dor-quality-score) — computed
  # after every hard/advisory code so the score never influences DOR_STATUS
  # below, only reflects it. ────────────────────────────────────────────────
  _dor_score
  _dor_gaps

  if [ "${#missing[@]}" -eq 0 ]; then
    DOR_STATUS="ready"
    return 0
  fi
  DOR_STATUS="not-ready"
  return 1
}

# _dor_design_ref_check <body> <type> <backend_only> <nav_path_present> —
# DESIGN_REF_MISSING (GitHub #858). A UI ticket (feature or improvement, not
# backend-only, with a Navigation Path) needs a `## Design reference`
# section: design files plus a region table, or `**Design:** none — <reason>`.
# Advisory, and hard when the project declares DESIGN_ROOT (env, else the
# REPOS_ROOT CLAUDE.md field): only a project with design sources blocks on
# it. An invalid section fires the same code with the problem in its detail.
# Appends to the caller's missing/advisory arrays (bash dynamic scope).
_dor_design_ref_check() {
  local body="$1" type="$2" backend_only="$3" nav="$4" class="advisory" root=""
  if ! declare -f design_ref_parse >/dev/null 2>&1; then
    _dor_record "DESIGN_REF_MISSING" "null" "inapplicable" "design-ref.sh not available"
    return 0
  fi
  case "$type" in feature | improvement) ;; *)
    _dor_record "DESIGN_REF_MISSING" "null" "inapplicable" "type=${type:-unknown}"
    return 0
    ;;
  esac
  if [ "$backend_only" = "true" ] || [ "$nav" != "true" ]; then
    _dor_record "DESIGN_REF_MISSING" "null" "inapplicable" "no screen (backend-only or no Navigation Path)"
    return 0
  fi
  root=$(design_ref_root 2>/dev/null) || root=""
  [ -z "$root" ] || class="hard"
  design_ref_parse "$body"
  case "$DESIGN_REF" in
  present | none)
    _dor_record "DESIGN_REF_MISSING" "false" "$class" "Design reference: $DESIGN_REF"
    return 0
    ;;
  invalid) _dor_record "DESIGN_REF_MISSING" "true" "$class" "Design reference is not usable: ${DESIGN_REF_PROBLEM}" ;;
  *) _dor_record "DESIGN_REF_MISSING" "true" "$class" "UI ticket with a Navigation Path has no ## Design reference (design files and regions, or **Design:** none — <reason>)" ;;
  esac
  if [ "$class" = "hard" ]; then
    missing+=("DESIGN_REF_MISSING")
  else
    advisory+=("DESIGN_REF_MISSING")
  fi
}

# _dor_reconcile_cached_needs_info <TID> <ready_json>
# check_ticket_ready records FLAG_NEEDS_INFO in `missing` from the manifest's
# live `flags` at scan time, but a cached verdict is otherwise invalidated
# only by a body edit — so once `needs-info-resolved` cleared the flag (a
# released human hold, /ticket-approve), an unchanged-body cache hit kept
# reporting FLAG_NEEDS_INFO and the ticket stayed not-ready until a full
# re-appraisal rewrote the verdict. This re-derives just that one code from
# the live flag and, when it differs from the cache, writes the corrected
# verdict back through set_ticket_readiness (which recomputes `status`
# against the preserved waivers and keeps a semantic verdict whose
# body_hash still matches). Prints the (possibly rewritten) ready object;
# on any failure prints the input unchanged.
_dor_reconcile_cached_needs_info() {
  local tid="$1" ready_json="$2"
  local live="false"
  if declare -f ticket_dispatch_blocked_by_flags >/dev/null 2>&1 &&
    ticket_dispatch_blocked_by_flags "$tid" 2>/dev/null; then
    live="true"
  fi
  local cached
  cached=$(echo "$ready_json" | jq -r '((.missing // []) | index("FLAG_NEEDS_INFO")) != null' 2>/dev/null) || cached=""
  if [ -z "$cached" ] || [ "$cached" = "$live" ] || ! declare -f set_ticket_readiness >/dev/null 2>&1; then
    echo "$ready_json"
    return 0
  fi

  # SEMANTIC_* codes are dropped from the passed list: set_ticket_readiness
  # re-derives them itself from the old `missing` (carried forward on a
  # matching body_hash, collapsed to SEMANTIC_STALE otherwise).
  local new_missing advisory extras status
  new_missing=$(echo "$ready_json" | jq -c --argjson live "$live" \
    '[(.missing // [])[] | select(. != "FLAG_NEEDS_INFO" and (startswith("SEMANTIC_") | not))]
     + (if $live then ["FLAG_NEEDS_INFO"] else [] end)' 2>/dev/null) || new_missing=""
  advisory=$(echo "$ready_json" | jq -c '.advisory // []' 2>/dev/null) || advisory=""
  extras=$(echo "$ready_json" | jq -c '{score, dimensions, gaps, body_hash} | with_entries(select(.value != null))' 2>/dev/null) || extras=""
  if [ -z "$new_missing" ] || [ -z "$advisory" ] || [ -z "$extras" ]; then
    echo "$ready_json"
    return 0
  fi
  status="ready"
  [ "$new_missing" = "[]" ] || status="not-ready"

  local rewritten=""
  if set_ticket_readiness "$tid" "$status" "$new_missing" "$advisory" "$extras" >/dev/null 2>&1; then
    rewritten=$(get_ticket_manifest_field "$tid" ready 2>/dev/null) || rewritten=""
  fi
  if [ -n "$rewritten" ]; then
    echo "$rewritten"
  else
    echo "$ready_json"
  fi
}

# ensure_ticket_readiness <TID> [--body <file>] [--type <type>]
# The self-healing resolution path (design.md Decision 3). Trusts and
# returns a cached `ready` object when it is still fresh; computes and
# caches a live verdict when none exists yet, or when the cached object's
# body_hash no longer matches a locally-resolvable body (dor-quality-score
# design.md Decision 7). Only a concrete ready/not-ready verdict is ever
# cached — an `unavailable` live result (no body resolvable) is returned
# as-is without writing, since set_ticket_readiness only accepts
# ready|not-ready and a transient "no body yet" state deserves another
# attempt later, not a frozen cache entry.
ensure_ticket_readiness() {
  local tid="$1"
  shift || true
  local body_file="" type_override=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --body)
      body_file="${2:-}"
      shift 2
      ;;
    --type)
      type_override="${2:-}"
      shift 2
      ;;
    *) shift ;;
    esac
  done

  DOR_STATUS="unavailable"
  DOR_MISSING="[]"
  DOR_ADVISORY="[]"
  DOR_SCORE=""
  DOR_DIMENSIONS=""
  DOR_GAPS=""
  DOR_SEMANTIC=""

  local ready_json rc=0
  ready_json=$(get_ticket_manifest_field "$tid" ready 2>/dev/null) || rc=$?

  if [ "$rc" -eq 0 ] && [ -n "$ready_json" ]; then
    # Local-only body resolution (Decision 7) — --body file, then planner
    # body.md; NEVER a live tracker fetch on a cache hit (that would add a
    # Linear read to every fleet dispatch tick).
    local local_body="" local_body_path="" pdir="" body_view
    if [ -n "$body_file" ] && [ -f "$body_file" ]; then
      local_body=$(cat "$body_file" 2>/dev/null || true)
      local_body_path="$body_file"
    elif declare -f resolve_planner_dir >/dev/null 2>&1; then
      pdir=$(resolve_planner_dir "$tid" 2>/dev/null) || true
      # Refused (two-user deployment): the cached verdict may be for another
      # text than the one there now. Unavailable, never the cached "ready".
      [ -z "$pdir" ] || wz_view "$pdir/body.md" || return 2
      if [ -n "$pdir" ] && [ -f "$pdir/body.md" ]; then
        body_view="$_WZ_PATH"
        local_body=$(cat "$body_view" 2>/dev/null || true)
        local_body_path="$body_view"
      fi
    fi

    local cached_hash
    cached_hash=$(echo "$ready_json" | jq -r '.body_hash // ""' 2>/dev/null) || cached_hash=""

    local recompute="false"
    if [ -n "$local_body" ] && [ -n "$cached_hash" ]; then
      local fresh_hash
      fresh_hash=$(_dor_body_hash "$local_body")
      if [ -n "$fresh_hash" ] && [ "$fresh_hash" != "$cached_hash" ]; then
        recompute="true"
      fi
    fi

    if [ "$recompute" = "true" ]; then
      local extra_args=(--body "$local_body_path" --no-fetch)
      [ -n "$type_override" ] && extra_args+=(--type "$type_override")

      # Recompute under the strictness the cached verdict was computed with
      # (planner-refinement-convergence D9) — never the host's defaults
      # alone, or a planner-strict verdict would be silently replaced by a
      # laxer one at dispatch. The profile is carried into the new verdict.
      local check_profile
      check_profile=$(echo "$ready_json" | jq -r '.check_profile // ""' 2>/dev/null) || check_profile=""

      local check_rc=0
      _dor_check_ticket_ready_profiled "$check_profile" "$tid" "${extra_args[@]}" || check_rc=$?

      case "$DOR_STATUS" in
      ready | not-ready)
        local extras
        extras=$(_dor_readiness_extras "$check_profile")
        set_ticket_readiness "$tid" "$DOR_STATUS" "$DOR_MISSING" "$DOR_ADVISORY" "$extras" >/dev/null 2>&1 || true
        # set_ticket_readiness recomputes `status` against the manifest's
        # preserved `ready.waived` — a status this function's own caller
        # never sees unless it re-reads the write. Without this, a waiver
        # covering the only fresh failure would write status:"ready" to the
        # manifest while this call still reported/returned not-ready.
        local rewritten
        rewritten=$(get_ticket_manifest_field "$tid" ready 2>/dev/null)
        if [ -n "$rewritten" ]; then
          DOR_STATUS=$(echo "$rewritten" | jq -r '.status // "unavailable"' 2>/dev/null) || true
          DOR_SEMANTIC=$(echo "$rewritten" | jq -c 'if has("semantic") then .semantic else empty end' 2>/dev/null) || DOR_SEMANTIC=""
          [ "$DOR_STATUS" = "ready" ] && check_rc=0 || check_rc=1
        fi
        ;;
      esac
      return "$check_rc"
    fi

    # No local body, hash matches, or legacy cache with no hash — trust the
    # cached verdict, except for FLAG_NEEDS_INFO, which mirrors a live
    # manifest flag rather than the body (design.md Decision 3) and so is
    # never trusted from cache — re-derive it before reporting.
    ready_json=$(_dor_reconcile_cached_needs_info "$tid" "$ready_json")
    DOR_STATUS=$(echo "$ready_json" | jq -r '.status // "unavailable"' 2>/dev/null) || DOR_STATUS="unavailable"
    DOR_MISSING=$(echo "$ready_json" | jq -c '.missing // []' 2>/dev/null) || DOR_MISSING="[]"
    DOR_ADVISORY=$(echo "$ready_json" | jq -c '.advisory // []' 2>/dev/null) || DOR_ADVISORY="[]"
    DOR_SCORE=$(echo "$ready_json" | jq -r 'if has("score") then (.score | tostring) else empty end' 2>/dev/null) || DOR_SCORE=""
    DOR_DIMENSIONS=$(echo "$ready_json" | jq -c 'if has("dimensions") then .dimensions else empty end' 2>/dev/null) || DOR_DIMENSIONS=""
    DOR_GAPS=$(echo "$ready_json" | jq -c 'if has("gaps") then .gaps else empty end' 2>/dev/null) || DOR_GAPS=""
    DOR_SEMANTIC=$(echo "$ready_json" | jq -c 'if has("semantic") then .semantic else empty end' 2>/dev/null) || DOR_SEMANTIC=""
    [ "$DOR_STATUS" = "ready" ] && return 0
    return 1
  fi

  # Refused in a two-user deployment: a verdict may be there and cannot be
  # seen. Nothing is computed in its place.
  if manifest_refused "$rc"; then
    return 1
  fi

  # rc==2/3 (malformed manifest / usage error) resolves the same as no cache
  # at all: compute live below rather than propagating an opaque failure —
  # the live computation either succeeds (and caches, if a manifest path
  # resolves) or itself reports unavailable.

  local extra_args=()
  [ -n "$body_file" ] && extra_args+=(--body "$body_file")
  [ -n "$type_override" ] && extra_args+=(--type "$type_override")

  local check_rc=0
  check_ticket_ready "$tid" "${extra_args[@]}" || check_rc=$?

  case "$DOR_STATUS" in
  ready | not-ready)
    local extras
    extras=$(_dor_readiness_extras)
    set_ticket_readiness "$tid" "$DOR_STATUS" "$DOR_MISSING" "$DOR_ADVISORY" "$extras" >/dev/null 2>&1 || true
    # A manifest that already carried a semantic verdict (e.g. rc==2/3
    # malformed-manifest fallback above) keeps or stales it per
    # set_ticket_readiness's own preserve/stale rule — re-read it so this
    # path exports DOR_SEMANTIC exactly like the other two return paths.
    local _rewritten2
    _rewritten2=$(get_ticket_manifest_field "$tid" ready 2>/dev/null)
    [ -n "$_rewritten2" ] &&
      DOR_SEMANTIC=$(echo "$_rewritten2" | jq -c 'if has("semantic") then .semantic else empty end' 2>/dev/null) || DOR_SEMANTIC=""
    ;;
  esac

  return "$check_rc"
}

# ── CLI (direct execution only) ──────────────────────────────────────────

if [ "${BASH_SOURCE[0]}" = "${0}" ] && [ "${1:-}" = "--waive" ]; then
  shift
  _WAIVE_TID="${1:-}"
  _WAIVE_CODE="${2:-}"
  _WAIVE_REASON="${3:-}"
  shift 3 2>/dev/null || true
  _WAIVE_BY="operator"
  while [ $# -gt 0 ]; do
    case "$1" in
    --by)
      _WAIVE_BY="${2:-operator}"
      shift 2
      ;;
    *) shift ;;
    esac
  done

  if [ -z "$_WAIVE_TID" ] || [ -z "$_WAIVE_CODE" ] || [ -z "$_WAIVE_REASON" ]; then
    echo "usage: dor-check.sh --waive <TID> <CODE> <reason> [--by <name>]" >&2
    exit 1
  fi

  if [ "$_WAIVE_CODE" = "*" ]; then
    echo "dor-check: '*' cannot be waived — name one code. Only the legacy backfill writes the wildcard, for a ticket with no readiness record yet." >&2
    exit 1
  fi

  _WAIVE_RC=0
  waive_ticket_readiness_code "$_WAIVE_TID" "$_WAIVE_CODE" "$_WAIVE_BY" "$_WAIVE_REASON" || _WAIVE_RC=$?
  if [ "$_WAIVE_RC" -ne 0 ]; then
    echo "dor-check: failed to record waiver for $_WAIVE_TID $_WAIVE_CODE" >&2
    [ "$_WAIVE_RC" -ne 4 ] || exit 4
    exit 1
  fi

  _WAIVE_STATUS=$(get_ticket_manifest_field "$_WAIVE_TID" ready 2>/dev/null | jq -r '.status // "unknown"' 2>/dev/null)
  echo "$_WAIVE_TID: $_WAIVE_CODE waived by $_WAIVE_BY — status now $_WAIVE_STATUS"
  exit 0
fi
