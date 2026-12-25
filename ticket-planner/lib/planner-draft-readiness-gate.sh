#!/usr/bin/env bash
# planner-draft-readiness-gate.sh — the draft readiness gate
# (openspec change planner-draft-readiness, slice S2b: design D1, D4–D7, D16).
#
# Before the first Linear write, every spec's would-be ticket body (the draft,
# planner-draft-readiness.sh) goes through the same deterministic DoR check
# and the same semantic evaluator Refinement runs on real tickets. Before
# a draft with a blocking finding halts the run with `DRAFT_NOT_READY`
# (nothing exists in Linear yet), the bounded revise loop in
# planner-draft-readiness-loop.sh (S3b) tries to fix the specs;
# PLANNER_DRAFT_REVISE_MAX_ROUNDS=0 keeps the halt-only gate.
#
# Bash cannot spawn agents, so SKILL.md drives the gate with the shared
# spawn-list loop (step 1d):
#
#   planner_draft_readiness_begin <INIT>   rc 0 run the loop, 2 passed with no
#                                          evaluation (skip / accepted), 3 halt
#                                          (re-run Crosscheck blocked), 1 error
#   planner_draft_readiness_next <INIT>    one spawn line per agent to run now,
#                                          "<slug>\t<kind>\t<subagent-type>\t<prompt-file>\t<result-file>",
#                                          or "done 0"
#   planner_draft_readiness_apply <INIT>   consumes the result files
#   planner_draft_readiness_gate <INIT>    rc 0 every draft ready, 3 blocked;
#                                          writes the fail and done lines
#   planner_draft_readiness_report <INIT>  the halt report (stdout)
#
# Other entry points:
#   planner_draft_readiness_accept <INIT> <reason>
#                                          `--accept DRAFT_NOT_READY:"…"`: binds
#                                          the accept to the combined draft hash
#                                          computed now (D5, D16)
#   planner_draft_readiness_combined_hash <INIT>
#                                          sha256 over "<slug> <body-hash>" lines
#                                          + the evaluator; composes in memory
#   planner_draft_readiness_state <INIT>   none|running|ready|accepted|blocked|stale|crosscheck
#                                          (read-only; the stop describer's input)
#
# State on disk, under artifacts/draft-readiness/ (D4): per spec `body.md`,
# `dor-result.json`, `scan-prompt.txt`, `scan-result.txt`, `audit-prompt.txt`,
# `audit-result.txt`, `semantic.json`, `attempts` ("<hash> <n>"), with
# DOR_SEMANTIC_BLOCKER_CONTEXT=true `blockers.txt` (the scan's --blockers
# input), `blockers.sig` (the blockers the verdict was judged with) and
# `blockers.full` (a pending full rescan), and `verdict` written last; at the root `.pending` (the last spawn list) and
# `blocked-specs` or `passed-specs` (spec file hashes of the last run, blocked
# or passed; begin re-runs Crosscheck when they differ from the specs, D5).
#
# The gate never calls Linear and never creates or writes a ticket or epic
# manifest. The semantic verdict is judged by ticket-auto-pipeline's own pure
# functions (dor_semantic_findings → dor_semantic_lineage_from with the
# draft's lineage.json as prior → dor_semantic_assemble →
# dor_semantic_blocking_codes), so drafts get the same findings, severity and
# SEMANTIC_* codes as Refinement without a copy of either (D3/D16 parity).
#
# Sourceable library — no set -euo pipefail.

_PLANNER_DRAFT_GATE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! declare -f planner_draft_readiness_refresh >/dev/null 2>&1; then
  # shellcheck source=planner-draft-readiness.sh
  source "${_PLANNER_DRAFT_GATE_LIB_DIR}/planner-draft-readiness.sh"
fi
if ! declare -f planner_draft_readiness_loop_close >/dev/null 2>&1; then
  # shellcheck source=planner-draft-readiness-loop.sh
  source "${_PLANNER_DRAFT_GATE_LIB_DIR}/planner-draft-readiness-loop.sh"
fi
if ! declare -f planner_initiative_review_due >/dev/null 2>&1; then
  # shellcheck source=planner-initiative-review.sh
  source "${_PLANNER_DRAFT_GATE_LIB_DIR}/planner-initiative-review.sh"
fi

PLANNER_DRAFT_AGENT_TYPE="ticket-auto-pipeline:dor-semantic-agent"
# Agent attempts per draft and body hash before its verdict is `unavailable`
# (one retry, as Refinement does — D5).
PLANNER_DRAFT_MAX_ATTEMPTS=2
# The codes that say the evaluator could not judge a draft (seam-gate-safety
# D4): a harness error, never a plan defect. A draft with one is
# `unevaluated`.
PLANNER_DRAFT_HARNESS_CODES="SEMANTIC_UNAVAILABLE SEMANTIC_UNVERIFIED"

# The draft gate's warn list. Empty or unset reads as the default (a host
# that exports it empty must not turn every harness error into a block by
# accident); `none` is the explicit way to make them block.
_planner_draft_warn_codes() {
  local w="${PLANNER_DRAFT_WARN_CODES:-SEMANTIC_UNAVAILABLE SEMANTIC_UNVERIFIED}"
  [ "$w" != "none" ] || w=""
  printf '%s' "$w"
}

# _planner_draft_share_exceeded <n> <m> — true when n/m is over
# PLANNER_DRAFT_UNEVALUATED_MAX_SHARE (default 0.25). An unreadable share
# counts as exceeded (fail closed); the config check refuses it first.
_planner_draft_share_exceeded() {
  local share="${PLANNER_DRAFT_UNEVALUATED_MAX_SHARE:-0.25}"
  [[ "$share" =~ ^(0(\.[0-9]+)?|1(\.0+)?)$ ]] || return 0
  awk -v n="$1" -v m="$2" -v s="$share" 'BEGIN { exit !(m > 0 && n / m > s) }'
}

_planner_draft_sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

_planner_draft_tid() { printf '%s%s' "$PLANNER_DRAFT_ID_PREFIX" "$1"; }

# Line number of the latest `META|draft-readiness|start` (empty: none).
_planner_draft_start_line() {
  local log
  log=$(planner_state_log "$1" 2>/dev/null) || return 1
  [ -f "$log" ] || return 0
  grep -n '^[^|]*|META|draft-readiness|start|' "$log" | tail -1 | cut -d: -f1
}

# Lines of the latest gate run (everything after its start line).
_planner_draft_run_lines() {
  local log start
  log=$(planner_state_log "$1" 2>/dev/null) || return 1
  start=$(_planner_draft_start_line "$1")
  [ -n "$start" ] || return 0
  tail -n "+$((start + 1))" "$log"
}

# "<slug>\t<sha256 of the spec file>" per spec, sorted.
_planner_draft_spec_hashes() {
  local specs_dir slug
  specs_dir=$(planner_ticketgen_specs_dir "$1") || return 1
  while IFS= read -r slug; do
    [ -n "$slug" ] && printf '%s\t%s\n' "$slug" "$(_planner_draft_sha <"${specs_dir}/${slug}.md")"
  done < <(planner_ticketgen_slugs "$specs_dir")
}

# planner_draft_readiness_combined_hash <INIT>
# Composes every draft in memory (no file written) and hashes the sorted
# "<slug> <body-hash>" lines plus the evaluator, so an accept binds to the
# exact text the evaluator judged. rc 1 when a draft does not compose.
planner_draft_readiness_combined_hash() {
  local init="$1" specs_dir slug body
  specs_dir=$(planner_ticketgen_specs_dir "$init") || return 1
  _planner_refinement_source_deps >/dev/null || return 1
  {
    while IFS= read -r slug; do
      [ -z "$slug" ] && continue
      body=$(planner_draft_readiness_compose "$init" "$slug") || return 1
      printf '%s %s\n' "$slug" "$(_dor_body_hash "$body")"
    done < <(planner_ticketgen_slugs "$specs_dir")
    printf 'evaluator %s\n' "${DOR_SEMANTIC_EVALUATOR:-}"
  } | _planner_draft_sha
}

# planner_draft_readiness_accept <INIT> <reason>
# Writes `META|draft-readiness|accepted|<combined-hash> <reason>`. Never
# touches planner_crosscheck_accept_set: the Crosscheck summary stays clean.
planner_draft_readiness_accept() {
  local init="$1" reason="$2" h
  if [ -z "${reason//[[:space:]]/}" ]; then
    echo "planner-draft-readiness: --accept DRAFT_NOT_READY needs a reason" >&2
    return 1
  fi
  h=$(planner_draft_readiness_combined_hash "$init") || {
    echo "planner-draft-readiness: cannot accept DRAFT_NOT_READY — the drafts do not compose (has Crosscheck passed?)" >&2
    return 1
  }
  planner_state_write "$init" "META" "draft-readiness" "accepted" "${h} ${reason}"
}

# The reason of an accept bound to <hash> (rc 1: none).
_planner_draft_accepted() {
  local log line
  log=$(planner_state_log "$1" 2>/dev/null) || return 1
  line=$(grep "^[^|]*|META|draft-readiness|accepted|${2} " "$log" 2>/dev/null | tail -1)
  [ -n "$line" ] || return 1
  printf '%s\n' "${line#*|META|draft-readiness|accepted|${2} }"
}

# The deterministic DoR pass for one draft (D5): ticket-auto's
# check_ticket_ready on body.md with Refinement's strict prefixes, written
# to dor-result.json (the shape the audit prompt reads). Writes no manifest:
# DRAFT-<slug> has none, and check_ticket_ready only reads one.
_planner_draft_det() {
  local init="$1" slug="$2" dir specs_dir type
  dir="$(planner_draft_readiness_root "$init")/${slug}"
  specs_dir=$(planner_ticketgen_specs_dir "$init") || return 1
  type=$(planner_ticketgen_spec_type "${specs_dir}/${slug}.md" 2>/dev/null) || type=""
  [ -n "$type" ] || type="feature"
  DOR_MISSING="" DOR_ADVISORY="" DOR_STATUS=""
  DOR_STRICT_TEST_DATA=true DOR_STRICT_VPLAN=true \
    check_ticket_ready "$(_planner_draft_tid "$slug")" --body "${dir}/body.md" --type "$type" --no-fetch >/dev/null 2>&1 || true
  case "${DOR_STATUS:-}" in
  ready | not-ready) ;;
  *) DOR_MISSING='["DOR_CHECK_UNAVAILABLE"]' DOR_ADVISORY='[]' DOR_STATUS="not-ready" ;;
  esac
  jq -nc --argjson m "${DOR_MISSING:-[]}" --argjson a "${DOR_ADVISORY:-[]}" --arg s "$DOR_STATUS" \
    '{missing: $m, advisory: $a, status: $s}' >"${dir}/dor-result.json.tmp" &&
    mv -f "${dir}/dor-result.json.tmp" "${dir}/dor-result.json"
}

# Failed agent attempts for <slug> on body <hash>.
_planner_draft_attempts() {
  local f h n
  f="$(planner_draft_readiness_root "$1")/$2/attempts"
  [ -f "$f" ] || {
    echo 0
    return 0
  }
  read -r h n <"$f"
  if [ "$h" = "$3" ] && [[ "$n" =~ ^[0-9]+$ ]]; then echo "$n"; else echo 0; fi
}

# planner_draft_readiness_begin <INIT>
# Opens a gate run. Order (D1, D5):
#   1. an explicit `--until Crosscheck` skips the gate (`skip` line, rc 2);
#   2. `start` line;
#   3. specs changed since the last run, blocked or passed → planner_crosscheck_run
#      first; a blocking Crosscheck finding halts (rc 3);
#   4. recompose every draft (cache, D4) and run the deterministic pass;
#   5. an accept bound to the current combined hash passes (rc 2).
# rc 0 = run the spawn loop, then planner_draft_readiness_gate.
planner_draft_readiness_begin() {
  local init="$1" root specs_now prev slug hash status reason combined n=0
  if [ "$(planner_config_get "$init" "stop-after" 2>/dev/null)" = "Crosscheck" ]; then
    planner_state_write "$init" "META" "draft-readiness" "skip" "--until Crosscheck"
    return 2
  fi
  planner_draft_readiness_config_check || return 1
  root=$(planner_draft_readiness_root "$init") || return 1
  _planner_refinement_source_deps >/dev/null || return 1
  # A revise round left open by a crash: write nothing the round's guards
  # would see as an out-of-scope edit; `next` settles the round first.
  if [ -f "$(_pdl_round_file "$init")" ]; then
    planner_draft_revise_log "$init" "$(_pdl_round_snap "$init")" "META" "draft-readiness" "start" "evaluator=${DOR_SEMANTIC_EVALUATOR:-} resume-round"
    return 0
  fi
  planner_state_write "$init" "META" "draft-readiness" "start" "evaluator=${DOR_SEMANTIC_EVALUATOR:-}" || return 1
  rm -f "${root}/halt"
  # No round open: a pre-round copy left by an interrupted run is stale.
  _pdl_eval_drop "$init"

  # The last run's spec hashes: `blocked-specs` after a blocked run,
  # `passed-specs` after a passed one (only one of the two exists).
  local last_specs="${root}/blocked-specs"
  [ -f "$last_specs" ] || last_specs="${root}/passed-specs"
  if [ -f "$last_specs" ]; then
    specs_now=$(_planner_draft_spec_hashes "$init") || return 1
    prev=$(cat "$last_specs")
    if [ "$specs_now" != "$prev" ]; then
      declare -f planner_crosscheck_run >/dev/null 2>&1 ||
        source "${_PLANNER_DRAFT_GATE_LIB_DIR}/planner-crosscheck.sh"
      if ! planner_crosscheck_run "$init" >/dev/null 2>&1; then
        planner_state_write "$init" "META" "draft-readiness" "fail" "CROSSCHECK_BLOCKED specs changed since the last draft readiness run and Crosscheck now blocks"
        planner_state_write "$init" "META" "draft-readiness" "done" "blocked crosscheck"
        return 3
      fi
    fi
  fi

  # An `unavailable` verdict is retried on every new run, as Refinement
  # retries SEMANTIC_UNAVAILABLE on resume; within one run it stands.
  local vf
  for vf in "$root"/*/verdict; do
    [ -f "$vf" ] || continue
    if [ "$(cut -d' ' -f3 "$vf")" = "unavailable" ]; then
      rm -f "$vf" "$(dirname "$vf")/semantic.json" "$(dirname "$vf")/attempts" "$(dirname "$vf")/last-failure"
    fi
  done

  local refresh
  refresh=$(planner_draft_readiness_refresh "$init") || return 1
  planner_draft_readiness_spawns_begin "$init" || return 1
  while IFS=$'\t' read -r slug hash status; do
    [ -n "$slug" ] || continue
    n=$((n + 1))
    [ "$status" = "error" ] && continue
    _planner_draft_det "$init" "$slug" || return 1
  done <<<"$refresh"
  rm -f "${root}/.pending"

  if ! grep -q $'\terror$' <<<"$refresh"; then
    combined=$(
      printf '%s\n' "$refresh" | awk -F'\t' 'NF {print $1 " " $2}'
      printf 'evaluator %s\n' "${DOR_SEMANTIC_EVALUATOR:-}"
    )
    combined=$(printf '%s\n' "$combined" | _planner_draft_sha)
    if reason=$(_planner_draft_accepted "$init" "$combined"); then
      planner_state_write "$init" "META" "draft-readiness" "warn" "accepted ${combined} ${reason}"
      planner_state_write "$init" "META" "draft-readiness" "done" "accepted ${n}/${n}"
      return 2
    fi
  fi
  return 0
}

# planner_draft_readiness_next <INIT>
# Applies whatever results are already on disk (crash resume), then prints
# the next spawn list: a scan for each stale draft with no scan result, else
# an audit for each with a scan but no audit result — at most
# PLANNER_REFINEMENT_PARALLEL drafts per list. The audit is built only after
# the scan returned (the scan is blind by construction). Prints `done 0`
# when no draft needs an agent. Records the list in `.pending`.
planner_draft_readiness_next() {
  local init="$1" root slug hash status dir tid max emitted=0 out=""
  root=$(planner_draft_readiness_root "$init") || return 1
  # The spawn list is stdout's only content (strict contract, step 1e).
  # An open revise round settles first and writes nothing else meanwhile.
  if [ -f "$(_pdl_round_file "$init")" ]; then
    planner_draft_readiness_apply "$init" >&2 || return 1
    if [ -f "$(_pdl_round_file "$init")" ]; then
      _pdl_round_retry_list "$init"
      return
    fi
  fi
  local refresh="" revise=""
  refresh=$(planner_draft_readiness_refresh "$init") || return 1
  planner_draft_readiness_apply "$init" "$refresh" >&2 || return 1
  # A reverted revision changed a spec after the refresh: recompose.
  if [ -f "${root}/.recompose" ]; then
    rm -f "${root}/.recompose"
    refresh=$(planner_draft_readiness_refresh "$init") || return 1
  fi
  if [ -f "${root}/halt" ]; then
    refresh=""
  else
    refresh=$(_pdl_restatus "$init" "$refresh")
    _pdl_det_missing "$init" "$refresh" || return 1
  fi
  max="${PLANNER_REFINEMENT_PARALLEL:-4}"
  [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=4
  while IFS=$'\t' read -r slug hash status; do
    [ "$status" = "stale" ] || continue
    [ "$emitted" -lt "$max" ] || break
    dir="${root}/${slug}"
    tid=$(_planner_draft_tid "$slug")
    local attempt fl="" k aw
    attempt=$(($(_planner_draft_attempts "$init" "$slug" "$hash") + 1))
    # A format retry asked for by apply (seam-gate-safety G6): the agent
    # gets the original block, never the body.
    for k in scan audit; do
      if aw=$(dor_semantic_format_awaiting "${dir}/${k}-result.txt"); then
        fl+="${slug}"$'\t'"format"$'\t'"${PLANNER_DRAFT_AGENT_TYPE}"$'\t'"${aw%%$'\t'*}"$'\t'"${aw#*$'\t'}"$'\n'
      fi
    done
    if [ -n "$fl" ]; then
      out+="$fl"
      # Every spawn counts toward PLANNER_DRAFT_SPAWN_BUDGET.
      [ "$(printf '%s' "$fl" | grep -c .)" -lt 2 ] || emitted=$((emitted + 1))
    elif [ ! -s "${dir}/scan-result.txt" ]; then
      # After a revision (or any edit) the rescan is scoped to the changed
      # sections, as Refinement scopes its rescans.
      local cs
      local -a bl=()
      cs=$(_pdl_changed_sections "$dir")
      # Blocker context (planner-draft-blocker-context D2/D6): the scan gets
      # the draft's blocker list, written next to scan-prompt.txt. A draft
      # whose blockers changed since its last verdict is scanned in full.
      if planner_draft_readiness_blocker_context; then
        planner_draft_readiness_blockers_sig "$init" "$slug" >/dev/null || return 1
        bl=(--blockers "${dir}/${PLANNER_DRAFT_BLOCKERS_FILE}" --blockers-root "$root")
        if [ -f "${dir}/${PLANNER_DRAFT_BLOCKERS_FULL}" ]; then cs=""; fi
      fi
      if [ -n "$cs" ]; then
        dor_semantic_prompt scan --attempt "$attempt" --changed-sections "$cs" "${bl[@]}" "$tid" "${dir}/body.md" "${dir}/scan-result.txt" >"${dir}/scan-prompt.txt" || return 1
      else
        dor_semantic_prompt scan --attempt "$attempt" "${bl[@]}" "$tid" "${dir}/body.md" "${dir}/scan-result.txt" >"${dir}/scan-prompt.txt" || return 1
      fi
      out+="${slug}"$'\t'"scan"$'\t'"${PLANNER_DRAFT_AGENT_TYPE}"$'\t'"${dir}/scan-prompt.txt"$'\t'"${dir}/scan-result.txt"$'\n'
    elif [ ! -s "${dir}/audit-result.txt" ]; then
      dor_semantic_prompt audit --attempt "$attempt" "$tid" "${dir}/body.md" "${dir}/audit-result.txt" "${dir}/dor-result.json" >"${dir}/audit-prompt.txt" || return 1
      out+="${slug}"$'\t'"audit"$'\t'"${PLANNER_DRAFT_AGENT_TYPE}"$'\t'"${dir}/audit-prompt.txt"$'\t'"${dir}/audit-result.txt"$'\n'
    else
      continue
    fi
    emitted=$((emitted + 1))
  done <<<"$refresh"
  # Initiative review (planner-initiative-review D4, PLANNER_INITIATIVE_REVIEW=
  # shadow): two spawns in the gate run's first list, counted in the budget.
  if [ ! -f "${root}/halt" ] && planner_initiative_review_due "$init"; then
    local _pir
    _pir=$(planner_initiative_review_next "$init") || return 1
    out+="${_pir}"$'\n'
    emitted=$((emitted + $(grep -c . <<<"$_pir")))
  fi
  if [ -n "$out" ] && ! _pdl_budget_ok "$init" "$emitted"; then
    out=""
  elif [ -n "$out" ]; then
    _pdl_spawns_add "$init" "$emitted"
    [ "$(_pdl_max_rounds)" -gt 0 ] && _pdl_info "$init" 0 "$emitted"
  fi
  if [ -z "$out" ]; then
    rm -f "${root}/.pending"
    [ -f "${root}/halt" ] || revise=$(_pdl_revise_next "$init" "$refresh") || return 1
    if [ -n "$revise" ]; then
      printf '%s' "$revise"
      return 0
    fi
    echo "done 0"
    return 0
  fi
  printf '%s' "$out" >"${root}/.pending"
  printf '%s' "$out"
}

# _planner_draft_fail <INIT> <slug> <hash> [<reason>]
# One failed attempt for <slug> on <hash>. The result files move aside as
# scan-result.rejected.txt / audit-result.rejected.txt (the last attempt's
# kept for diagnosis, rehearsal F50) so the next attempt starts clean, and
# <reason> goes to `last-failure`. The second failure makes the verdict
# `unavailable` (blocks); semantic.json carries the reason, which the gate's
# `fail|<slug> SEMANTIC_UNAVAILABLE "<reason>"` line then shows.
_planner_draft_fail() {
  local init="$1" slug="$2" hash="$3" reason="${4:-}" dir n f
  dir="$(planner_draft_readiness_root "$init")/${slug}"
  n=$(($(_planner_draft_attempts "$init" "$slug" "$hash") + 1))
  printf '%s %s\n' "$hash" "$n" >"${dir}/attempts"
  if [ -s "${dir}/format-exhausted" ]; then
    reason="$(paste -sd';' "${dir}/format-exhausted"); ${reason:-unknown}"
    rm -f "${dir}/format-exhausted"
  fi
  reason=$(printf '%s' "${reason:-unknown}" | tr '\t\r\n' '   ' | cut -c1-300)
  printf 'attempt %s: %s\n' "$n" "$reason" >"${dir}/last-failure"
  for f in scan-result audit-result; do
    dor_semantic_format_clear "${dir}/${f}.txt" --all
    if [ -f "${dir}/${f}.txt" ]; then
      mv -f "${dir}/${f}.txt" "${dir}/${f}.rejected.txt"
    fi
  done
  if [ "$n" -ge "$PLANNER_DRAFT_MAX_ATTEMPTS" ]; then
    # Keyed to the current blockers, so the unavailable verdict stands for
    # the run instead of going stale on the next refresh (D6).
    if planner_draft_readiness_blocker_context; then
      local sig
      sig=$(planner_draft_readiness_blockers_sig "$init" "$slug") && _planner_draft_sig_write "$dir" "$sig"
    fi
    jq -nc --arg e "${DOR_SEMANTIC_EVALUATOR:-}" --arg h "$hash" --arg r "$reason" \
      '{evaluator: $e, body_hash: $h, unavailable: true, reason: $r, findings: [], gaps: {}, audit: [], missed: []}' \
      >"${dir}/semantic.json"
    planner_draft_readiness_verdict_write "$init" "$slug" "$hash" "${DOR_SEMANTIC_EVALUATOR:-}" unavailable
  fi
}

# _pdl_format_steps <INIT> <slug> <dir> <spawned-assoc-name>
# dor_semantic_format_step on both result files. rc 1 while a retry waits
# (the next spawn list carries it); rc 0 otherwise — the block parses now,
# or it does not and parsing below fails the attempt. An exhausted retry
# writes `META|harness-error|fail|<ticket> FORMAT_RETRY_EXHAUSTED <field>`
# and records it in <dir>/format-exhausted; the attempt then fails, and
# _planner_draft_fail puts the record in the reason. Two failed attempts make
# the draft `unavailable`, which the gate counts as unevaluated (D4).
_pdl_format_steps() {
  local init="$1" slug="$2" dir="$3" k r fk out rc wait=0
  local -n _sp="$4"
  for k in scan audit; do
    r="${dir}/${k}-result.txt"
    local -a fa=(--kind "$k" --result-file "$r")
    [ "$k" = "audit" ] && fa+=(--det-result "${dir}/dor-result.json")
    # The key in a variable: shfmt reads `a[x-y]` as arithmetic.
    fk="${r%.txt}.format-result.txt"
    [ -n "${_sp[$fk]:-}" ] && fa+=(--spawned)
    rc=0
    out=$(dor_semantic_format_step "${fa[@]}" 2>/dev/null) || rc=$?
    case "$rc" in
    4) wait=1 ;;
    5)
      planner_state_write "$init" "META" "harness-error" "fail" "$(_planner_draft_tid "$slug") FORMAT_RETRY_EXHAUSTED ${out#exhausted }"
      printf 'FORMAT_RETRY_EXHAUSTED %s\n' "${out#exhausted }" >>"${dir}/format-exhausted"
      ;;
    esac
  done
  [ "$wait" -eq 0 ]
}

# _pdl_parse_one <parser> scan|audit <dir>
# Parses <dir>/<kind>-result.txt. On success prints the parsed JSON (rc 0).
# On failure prints the reason (rc 1): the parser's parse_error, else its
# last stderr line (rehearsal F50: the reason used to be thrown away).
_pdl_parse_one() {
  local parse="$1" kind="$2" dir="$3" out err rc=0
  local -a extra=()
  [ "$kind" = "audit" ] && extra=(--det-result "${dir}/dor-result.json")
  err=$(mktemp) || return 1
  out=$(bash "$parse" --kind "$kind" --result-file "${dir}/${kind}-result.txt" "${extra[@]}" 2>"$err") || rc=$?
  if [ "$rc" -eq 0 ]; then
    rm -f "$err"
    printf '%s' "$out"
    return 0
  fi
  local why
  why=$(printf '%s' "$out" | jq -r '.parse_error // empty' 2>/dev/null) || why=""
  [ -n "$why" ] || why=$(grep -v 'WARN' "$err" | tail -1)
  rm -f "$err"
  printf '%s %s' "$kind" "${why:-parser exit ${rc}}"
  return 1
}

# planner_draft_readiness_apply <INIT> [<refresh-output>]
# For each stale draft: a spawn in `.pending` whose result file is missing
# is a failed attempt; a draft with both result files is parsed and judged.
# A parse or judge failure is a failed attempt. A judged draft gets
# semantic.json, then `verdict` (written last): blocked when the semantic
# result has a SEMANTIC_* code or dor-result.json a missing code.
planner_draft_readiness_apply() {
  local init="$1" refresh="${2:-}" root parse slug hash status dir kind type pf rf
  root=$(planner_draft_readiness_root "$init") || return 1
  [ -d "$root" ] || return 0
  _planner_refinement_source_deps >/dev/null || return 1
  if [ -f "$(_pdl_round_file "$init")" ]; then
    _pdl_round_apply "$init"
    return
  fi
  parse=$(_planner_refinement_resolve "dor-semantic-parse.sh") || {
    echo "planner-draft-readiness: dor-semantic-parse.sh not found (install ticket-auto-pipeline)" >&2
    return 1
  }
  [ -n "$refresh" ] || refresh=$(planner_draft_readiness_refresh "$init") || return 1
  local -A failed=() fspawned=()
  planner_initiative_review_apply "$init" >&2 || true
  if [ -f "${root}/.pending" ]; then
    while IFS=$'\t' read -r slug kind type pf rf; do
      [ -n "$slug" ] || continue
      # A format retry that wrote nothing is the retry's own failure
      # (dor_semantic_format_step --spawned), not a failed attempt.
      if [ "$kind" = "format" ]; then
        fspawned[$rf]=1
        continue
      fi
      [ -s "$rf" ] || failed[$slug]="${failed[$slug]:+${failed[$slug]}, }no ${kind} result written"
    done <"${root}/.pending"
    rm -f "${root}/.pending"
  fi
  while IFS=$'\t' read -r slug hash status; do
    [ "$status" = "stale" ] || continue
    dir="${root}/${slug}"
    if [ -n "${failed[$slug]:-}" ]; then
      _planner_draft_fail "$init" "$slug" "$hash" "${failed[$slug]}"
      continue
    fi
    [ -s "${dir}/scan-result.txt" ] && [ -s "${dir}/audit-result.txt" ] || continue
    # A format slip is re-serialised first (seam-gate-safety G6): a draft
    # waiting on a retry stays stale; an exhausted retry is a harness error
    # line, then the attempt fails below as it always did.
    _pdl_format_steps "$init" "$slug" "$dir" fspawned || continue
    local scan_json audit_json eval_json verdict=ready
    if ! scan_json=$(_pdl_parse_one "$parse" scan "$dir"); then
      _planner_draft_fail "$init" "$slug" "$hash" "$scan_json"
      continue
    fi
    if ! audit_json=$(_pdl_parse_one "$parse" audit "$dir"); then
      _planner_draft_fail "$init" "$slug" "$hash" "$audit_json"
      continue
    fi
    if ! eval_json=$(_pdl_evaluate "$(_planner_draft_tid "$slug")" "$dir" "$scan_json" "$audit_json"); then
      _planner_draft_fail "$init" "$slug" "$hash" "evaluation of the parsed scan and audit failed"
      continue
    fi
    # A revision that raised a new structural finding is reverted, not judged.
    local regress
    if regress=$(_pdl_regression "$init" "$slug" "$eval_json"); then
      _pdl_revert_regression "$init" "$slug" "$regress" || return 1
      continue
    fi
    printf '%s\n' "$eval_json" | jq -c '.semantic' >"${dir}/semantic.json.tmp" &&
      mv -f "${dir}/semantic.json.tmp" "${dir}/semantic.json" || return 1
    _pdl_missed_record "$dir"
    _pdl_lineage_write "$dir" "$(jq -c '.lineage' <<<"$eval_json")" || return 1
    if printf '%s\n' "$eval_json" | jq -e '.codes | length > 0' >/dev/null 2>&1 ||
      jq -es '.[] | (.missing // []) | length > 0' "${dir}/dor-result.json" >/dev/null 2>&1; then
      verdict=blocked
    fi
    planner_draft_readiness_sig_record "$dir" || return 1
    planner_draft_readiness_verdict_write "$init" "$slug" "$hash" "${DOR_SEMANTIC_EVALUATOR:-}" "$verdict" || return 1
    rm -f "${dir}/${PLANNER_DRAFT_BLOCKERS_FULL}"
  done <<<"$refresh"
  return 0
}

# _planner_draft_findings <dir>
# "<CODE>\t<quote>" per blocking finding of one draft: deterministic missing
# codes, blocking semantic findings, unverified non-advisory findings and
# gaps (SEMANTIC_UNVERIFIED), SEMANTIC_UNAVAILABLE. An advisory finding with
# an unverified quote is that finding's own problem (seam-gate-safety D4).
_planner_draft_findings() {
  local dir="$1"
  [ -f "${dir}/dor-result.json" ] && jq -r '(.missing // [])[] | . + "\t"' "${dir}/dor-result.json" 2>/dev/null
  [ -f "${dir}/semantic.json" ] && jq -r '
    if .unavailable == true then "SEMANTIC_UNAVAILABLE\t\(.reason // "")"
    else
      ((.findings // [])[] | select(.verified == true and .severity == "blocking")
        | "\(.code)\t\((.quote // .detail // "") | tostring | gsub("[\t\r\n]"; " "))"),
      ((.findings // [])[] | select(.verified == false and .code_class != "advisory")
        | "SEMANTIC_UNVERIFIED\t\(.code): \(.quote // "")"),
      ((.unverified_gaps // [])[] | "SEMANTIC_UNVERIFIED\tgap: \(.)")
    end' "${dir}/semantic.json" 2>/dev/null
  return 0
}

# planner_draft_readiness_gate <INIT>
# Closes the gate run: one `META|draft-readiness|fail|<slug> <CODE> "<quote>"`
# line per blocking finding, then `done|blocked n/m` (rc 3) or
# `done|ready m/m` (rc 0). A draft with no current verdict after the loop,
# or one that does not compose, blocks. A blocked run records the spec
# hashes so the next run re-runs Crosscheck when a spec changed (D5).
planner_draft_readiness_gate() {
  local init="$1" root slug hash status dir v_hash v_eval v_status total=0 blocked=0 code quote
  local warn_codes unevaluated=0 unevaluated_slugs="" harness=""
  warn_codes=" $(_planner_draft_warn_codes) "
  root=$(planner_draft_readiness_root "$init") || return 1
  _planner_refinement_source_deps >/dev/null || return 1
  local refresh halt=""
  refresh=$(planner_draft_readiness_refresh "$init") || return 1
  planner_draft_readiness_loop_close "$init" "$refresh" || return 1
  _pdl_eval_drop "$init"
  [ -f "${root}/halt" ] && halt=$(cat "${root}/halt")
  while IFS=$'\t' read -r slug hash status; do
    [ -n "$slug" ] || continue
    total=$((total + 1))
    dir="${root}/${slug}"
    local lines="" judged=0
    if [ "$status" = "error" ]; then
      lines="DRAFT_COMPOSE_FAILED"$'\t'
    else
      v_hash="" v_eval="" v_status=""
      [ -f "${dir}/verdict" ] && read -r v_hash v_eval v_status <"${dir}/verdict"
      if [ "$v_hash" != "$hash" ] || [ "$v_eval" != "${DOR_SEMANTIC_EVALUATOR:-}" ]; then
        lines="SEMANTIC_UNAVAILABLE"$'\t'"no verdict for the current draft"
      else
        judged=1
        lines=$(_planner_draft_findings "$dir")
        if [ -z "$lines" ] && [ "$v_status" != "ready" ]; then
          lines="SEMANTIC_${v_status^^}"$'\t'
        fi
      fi
    fi
    [ -n "$lines" ] || continue
    # A code in PLANNER_DRAFT_WARN_CODES (default: the evaluator's own output
    # could not be read, or a gap had no backing finding) says the draft was
    # not judged, not that it is not ready: it warns, and Refinement judges
    # the ticket again after create (block audit, iterations 01-06: none of
    # these blocks was a real defect). "no verdict for the current draft"
    # (the loop never judged it) still blocks.
    # A judged draft with a harness code is `unevaluated` (seam-gate-safety
    # D4) whether that code warns or blocks; the share check below halts
    # the run when too many are.
    local nblock=0 harness_draft=0
    while IFS=$'\t' read -r code quote; do
      [ -n "$code" ] || continue
      if [ "$judged" = 1 ] && [[ " ${PLANNER_DRAFT_HARNESS_CODES} " == *" ${code} "* ]]; then
        harness_draft=1
      fi
      quote=$(printf '%s' "$quote" | tr '\n\r"' "  '")
      if [ "$judged" = 1 ] && [[ "$warn_codes" == *" ${code} "* ]]; then
        planner_state_write "$init" "META" "draft-readiness" "warn" "${slug} ${code} \"${quote}\""
      else
        planner_state_write "$init" "META" "draft-readiness" "fail" "${slug} ${code} \"${quote}\""
        nblock=$((nblock + 1))
      fi
    done <<<"$lines"
    [ "$nblock" -gt 0 ] && blocked=$((blocked + 1))
    if [ "$harness_draft" = 1 ]; then
      unevaluated=$((unevaluated + 1))
      unevaluated_slugs+="${unevaluated_slugs:+,}${slug}"
    fi
  done <<<"$refresh"

  # Too many drafts the evaluator could not judge halt the run before any
  # Linear write (seam-gate-safety D4); fewer are reported, never silent.
  if [ "$unevaluated" -gt 0 ]; then
    if _planner_draft_share_exceeded "$unevaluated" "$total"; then
      harness="HARNESS_ERROR"
      planner_state_write "$init" "META" "draft-readiness" "fail" "(run) HARNESS_ERROR ${unevaluated}/${total} unevaluated"
    else
      planner_state_write "$init" "META" "draft-readiness" "warn" "(run) UNEVALUATED ${unevaluated}/${total} ${unevaluated_slugs}"
    fi
  fi

  _pdl_spawns_close "$init"
  if [ -n "$halt" ]; then
    quote="${halt#* }"
    planner_state_write "$init" "META" "draft-readiness" "fail" "(run) ${halt%% *} \"${quote//\"/\'}\""
  fi
  if [ "$blocked" -gt 0 ] || [ -n "$halt" ] || [ -n "$harness" ]; then
    _planner_draft_spec_hashes "$init" >"${root}/blocked-specs.tmp" &&
      mv -f "${root}/blocked-specs.tmp" "${root}/blocked-specs"
    rm -f "${root}/passed-specs"
    planner_state_write "$init" "META" "draft-readiness" "done" "blocked ${blocked}/${total}${halt:+ ${halt%% *}}${harness:+ ${harness}}"
    return 3
  fi
  # A spec edited after this point gets Crosscheck again at the next begin.
  _planner_draft_spec_hashes "$init" >"${root}/passed-specs.tmp" &&
    mv -f "${root}/passed-specs.tmp" "${root}/passed-specs"
  rm -f "${root}/blocked-specs"
  planner_state_write "$init" "META" "draft-readiness" "done" "ready ${total}/${total}"
  planner_draft_readiness_history_report "$init"
  planner_draft_readiness_security_report "$init"
  planner_draft_readiness_missed_report "$init"
  return 0
}

# _planner_draft_unjudged_report <run-lines>
# The gate's SEMANTIC_UNAVAILABLE / SEMANTIC_UNVERIFIED lines: drafts the
# evaluator could not judge (unevaluated, seam-gate-safety D4), with the
# run's unevaluated share. Prints nothing when there are none.
_planner_draft_unjudged_report() {
  local lines
  local share
  lines=$(printf '%s\n' "$1" | grep '^[^|]*|META|draft-readiness|warn|' | cut -d'|' -f5- |
    grep -E '^[^ ]+ SEMANTIC_[A-Z_]+ ') || lines=""
  share=$(printf '%s\n' "$1" | grep -E '^[^|]*\|META\|draft-readiness\|(warn|fail)\|\(run\) (UNEVALUATED|HARNESS_ERROR) ' |
    tail -1 | cut -d'|' -f5- | awk '{print $3}')
  [ -n "$lines" ] || [ -n "$share" ] || return 0
  echo "Not judged by the semantic evaluator (harness error, not a plan defect; Refinement judges these tickets after create):"
  [ -z "$share" ] || echo "  Unevaluated drafts: ${share} (the run halts above ${PLANNER_DRAFT_UNEVALUATED_MAX_SHARE:-0.25})"
  [ -z "$lines" ] || printf '%s\n' "$lines" | sed 's/^/  /'
  echo ""
}

# planner_draft_readiness_report <INIT>
# The halt report for the latest gate run, grouped by spec, from its fail
# lines. A run halted by the Crosscheck re-run prints Crosscheck's own
# remediation report instead.
planner_draft_readiness_report() {
  local init="$1" run state_dir done_msg slug code quote cur=""
  run=$(_planner_draft_run_lines "$init") || return 1
  state_dir=$(dirname "$(planner_state_log "$init")")
  done_msg=$(printf '%s\n' "$run" | grep '^[^|]*|META|draft-readiness|done|' | tail -1 | cut -d'|' -f5-)
  if [ "$done_msg" = "blocked crosscheck" ]; then
    declare -f planner_crosscheck_findings_report >/dev/null 2>&1 ||
      source "${_PLANNER_DRAFT_GATE_LIB_DIR}/planner-crosscheck.sh"
    echo "Draft readiness halted — specs changed since the last draft readiness run, and Crosscheck now blocks."
    echo ""
    planner_crosscheck_findings_report "$init"
    echo ""
    echo "Artifacts:  ${state_dir}/artifacts/"
    echo "Resume:     /ticket-planner resume ${init}"
    return 0
  fi
  case "$done_msg" in
  ready* | accepted*)
    echo "Draft readiness passed (${done_msg}) — nothing was created in Linear yet."
    echo ""
    _planner_draft_unjudged_report "$run"
    planner_draft_readiness_history_report "$init"
    planner_draft_readiness_security_report "$init"
    planner_draft_readiness_missed_report "$init"
    planner_initiative_review_report "$init"
    echo "Artifacts:  ${state_dir}/artifacts/draft-readiness/"
    return 0
    ;;
  "")
    echo "Draft readiness has not finished (no done line in the latest run)."
    echo "Resume:     /ticket-planner resume ${init}"
    return 0
    ;;
  esac
  echo "Draft readiness halted (${done_msg#blocked }) — nothing was created in Linear."
  printf '%s\n' "$run" | grep '^[^|]*|META|draft-readiness|fail|' | cut -d'|' -f5- |
    while read -r slug code quote; do
      if [ "$slug" != "$cur" ]; then
        echo ""
        if [ "$slug" = "(run)" ]; then
          echo "Run-level:"
        else
          echo "${slug} (artifacts/specs/${slug}.md)"
          if _pdl_synth_spec "$init" "$slug" 2>/dev/null; then
            local consumers
            consumers=$(_pdl_synth_consumers "$init" "$slug")
            echo "  Synthesized by Crosscheck (testdata-synth) and rewritten on every Crosscheck run: editing this spec does not last, and the gate does not revise it."
            if [ -n "$consumers" ]; then
              echo "  Fix the Source: generate rows in the Verification Notes of ${consumers} — data the test builds itself is \"built in the test: <what>\" with Source —."
            else
              echo "  No consumer is recorded in artifacts/testdata-synth.json. Fix the consumer's Source: generate rows, or accept if the finding is in the template itself."
            fi
          fi
        fi
        cur="$slug"
      fi
      if [ "$quote" = '""' ] || [ -z "$quote" ]; then
        echo "  - ${code}"
      else
        echo "  - ${code}: ${quote}"
      fi
    done
  echo ""
  _planner_draft_unjudged_report "$run"
  planner_draft_readiness_history_report "$init"
  planner_draft_readiness_security_report "$init"
  planner_draft_readiness_missed_report "$init"
  planner_initiative_review_report "$init"
  echo "Edit artifacts/specs/<slug>.md, then: /ticket-planner resume ${init}"
  echo "A draft pass does not guarantee Refinement passes; Refinement re-checks the real ticket bodies."
  echo "Accept as is: /ticket-planner resume ${init} --accept DRAFT_NOT_READY:\"<reason>\""
  echo "Artifacts:  ${state_dir}/artifacts/draft-readiness/"
}

# _planner_draft_state_sig <INIT> <slug> — the draft's current blocker sig
# (the form of blockers.sig) without writing to the workspace: each blocker's
# body is composed in memory into a private temp root, then read through
# dor-semantic's own loader, so the cap and hashes are a scan request's.
_planner_draft_state_sig() {
  local init="$1" slug="$2" t id kind rel s out rc=0
  t=$(mktemp -d "${TMPDIR:-/tmp}/planner-draft-state.XXXXXX") || return 1
  : >"${t}/blockers.txt"
  while IFS=$'\t' read -r id kind rel; do
    [ -n "$id" ] || continue
    s="${id#"$PLANNER_DRAFT_ID_PREFIX"}"
    rel=""
    if [[ "$s" =~ ^[A-Za-z0-9._-]+$ ]]; then
      if [ ! -f "${t}/${s}/body.md" ]; then
        mkdir -p "${t}/${s}" &&
          { planner_draft_readiness_compose "$init" "$s" >"${t}/${s}/body.md" 2>/dev/null || rm -f "${t}/${s}/body.md"; }
      fi
      if [ -f "${t}/${s}/body.md" ]; then rel="${s}/body.md"; fi
    fi
    printf '%s\t%s\t%s\n' "$id" "$kind" "$rel" >>"${t}/blockers.txt"
  done < <(planner_draft_readiness_blockers "$init" "$slug")
  if _dor_semantic_blockers_load "${t}/blockers.txt" "$t" 2>/dev/null; then
    out=$(_planner_draft_sig_of "$_DSB_JSON") || rc=1
  else
    rc=1
  fi
  rm -rf "$t"
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out"
}

# planner_draft_readiness_state <INIT>
# Read-only (composes in memory, writes nothing). Prints:
#   none        no gate run yet
#   running     the latest run has no done line
#   crosscheck  the latest run halted on the Crosscheck re-run
#   ready       the latest run passed
#   accepted    an accept bound to the current combined hash holds
#   blocked     the latest run blocked and every verdict is still current
#   stale       the latest run blocked but a draft or verdict changed since
planner_draft_readiness_state() {
  local init="$1" run done_msg root specs_dir slug body hash v_hash v_eval v_status combined
  run=$(_planner_draft_run_lines "$init") || return 1
  [ -n "$(_planner_draft_start_line "$init")" ] || {
    echo none
    return 0
  }
  done_msg=$(printf '%s\n' "$run" | grep '^[^|]*|META|draft-readiness|done|' | tail -1 | cut -d'|' -f5-)
  case "$done_msg" in
  "") echo running ;;
  "blocked crosscheck") echo crosscheck ;;
  ready* | accepted*) echo ready ;;
  blocked*)
    if combined=$(planner_draft_readiness_combined_hash "$init" 2>/dev/null) &&
      _planner_draft_accepted "$init" "$combined" >/dev/null; then
      echo accepted
      return 0
    fi
    root=$(planner_draft_readiness_root "$init") || return 1
    specs_dir=$(planner_ticketgen_specs_dir "$init") || return 1
    _planner_refinement_source_deps >/dev/null || return 1
    while IFS= read -r slug; do
      [ -n "$slug" ] || continue
      # A spec that no longer composes changed since the run: stale.
      body=$(planner_draft_readiness_compose "$init" "$slug" 2>/dev/null) || {
        echo stale
        return 0
      }
      hash=$(_dor_body_hash "$body")
      v_hash="" v_eval="" v_status=""
      [ -f "${root}/${slug}/verdict" ] && read -r v_hash v_eval v_status <"${root}/${slug}/verdict"
      if [ "$v_hash" != "$hash" ] || [ "$v_eval" != "${DOR_SEMANTIC_EVALUATOR:-}" ]; then
        echo stale
        return 0
      fi
      # Flag on: the refresh's rule (D6) — a verdict whose blockers.sig is
      # absent or differs from the current list is stale. The list is
      # computed from bodies composed in memory, so nothing is written.
      if [ -n "$v_hash" ] && planner_draft_readiness_blocker_context 2>/dev/null; then
        local cur_sig
        if ! cur_sig=$(_planner_draft_state_sig "$init" "$slug") ||
          [ ! -f "${root}/${slug}/${PLANNER_DRAFT_BLOCKERS_SIG}" ] ||
          [ "$(cat "${root}/${slug}/${PLANNER_DRAFT_BLOCKERS_SIG}")" != "$cur_sig" ]; then
          echo stale
          return 0
        fi
      fi
    done < <(planner_ticketgen_slugs "$specs_dir")
    echo blocked
    ;;
  *) echo running ;;
  esac
}

# planner_draft_readiness_blocked_findings <INIT>
# "<slug>\t<CODE>\t<quote>" per fail line of the latest gate run.
planner_draft_readiness_blocked_findings() {
  _planner_draft_run_lines "$1" | grep '^[^|]*|META|draft-readiness|fail|' | cut -d'|' -f5- |
    while read -r slug code quote; do
      [ "$code" = "" ] && continue
      printf '%s\t%s\t%s\n' "$slug" "$code" "$quote"
    done
}
