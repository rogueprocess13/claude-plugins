#!/usr/bin/env bash
# og-fixture.sh — shared test fixture for planner-open-gap-overlap slice C3b.
# Sourced by the planner test files that exercise the wired rule (scan, gate,
# halt report, describer, intake, Crosscheck). Test-only: never sourced by a
# lib.
#
# The intent is the recall fixture (result.json + assessment.json in
# recall/), rendered and sealed by grill-me's own grill_render +
# grill_seal_generate in a scratch work dir — never hand-hashed. Its Open Gaps
# hold an `edge_cases` row whose clauses overlap the two architecture-anchored
# rows of recall/proposal.md (list-invalid-paging, slug-empty-title).
#
# Callers set REPOS_ROOT and source planner-state.sh and the params lib (which
# sources planner-intent-gate.sh) first.
#
#   og_seal <out> [<jq filter>]   render + seal the recall intent to <out>; the
#                                 optional filter edits assessment.json first
#                                 (a second, different sealed intent). rc 1
#                                 when the result does not verify.
#   og_attach <INIT> <intent>     copy <intent> to artifacts/intent.md and log
#                                 META|intent|done through the real
#                                 planner_intent_gate + planner_intent_record.
#   og_arch <INIT>                architecture.md and discovery.md holding every
#                                 quote of the proposal, so every anchor
#                                 verifies (all rows are closed without the rule).
#   og_proposal <INIT>            recall/proposal.md to artifacts/ (API port row
#                                 re-anchored in discovery.md).
#   og_mark <INIT>                the specify-parameters-v1 and
#                                 open-gap-overlap-v1 markers.

OG_FIX="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OG_GRILL_LIB="$(cd "${OG_FIX}/../../../../../grill-me/lib" 2>/dev/null && pwd)"

og_seal() {
  local out="$1" filter="${2:-.}" w
  w=$(mktemp -d)
  cp "${OG_FIX}/recall/result.json" "${w}/"
  jq "$filter" "${OG_FIX}/recall/assessment.json" >"${w}/assessment.json" || {
    rm -rf "$w"
    return 1
  }
  # shellcheck disable=SC2016 # expanded by the inner shell
  CLAUDE_CODE_SESSION_ID="" timeout 60 bash -c '
    set -euo pipefail
    unset CLAUDE_CODE_SESSION_ID
    source "$1/grill-render.sh"; source "$1/grill-seal.sh"
    grill_render "$2/result.json" "$2/assessment.json" "$3"
    grill_seal_generate "$3" "$2"
  ' _ "$OG_GRILL_LIB" "$w" "$out" </dev/null >/dev/null 2>&1 || true
  rm -rf "$w"
  bash "${OG_GRILL_LIB}/grill-seal.sh" verify "$out" >/dev/null 2>&1
}

og_attach() {
  local init="$1" intent="$2" idir
  idir=$(planner_initiative_dir "$init") || return 1
  mkdir -p "${idir}/artifacts"
  cp "$intent" "${idir}/artifacts/intent.md"
  (
    planner_intent_gate "${idir}/artifacts/intent.md" >/dev/null 2>&1 &&
      planner_intent_record "$init" >/dev/null
  )
}

og_arch() {
  local idir
  idir=$(planner_initiative_dir "$1") || return 1
  mkdir -p "${idir}/artifacts"
  {
    echo "# Architecture"
    echo ""
    echo "Paging: A value that is not a non-negative integer falls back to the default (20 / 0). No error."
    echo "Slugs: Title that slugifies to an empty string is rejected."
    echo "Passwords: bcrypt with a cost of 10."
  } >"${idir}/artifacts/architecture.md"
  {
    echo "# Discovery"
    echo ""
    echo "The server listens on the Express API port 3000."
    echo "Profiles: the profile page lists the author's own articles."
  } >"${idir}/artifacts/discovery.md"
}

# og_proposal <INIT> — recall/proposal.md with the API port row anchored in
# discovery.md (the committed row quotes text the rendered intent does not
# hold), so only the rule decides which rows are open.
og_proposal() {
  local idir
  idir=$(planner_initiative_dir "$1") || return 1
  mkdir -p "${idir}/artifacts"
  sed 's/intent:"Express API port 3000"/discovery:"Express API port 3000"/' \
    "${OG_FIX}/recall/proposal.md" >"${idir}/artifacts/proposal.md"
}

og_mark() {
  planner_state_write "$1" META contract start specify-parameters-v1 >/dev/null
  planner_state_write "$1" META contract start open-gap-overlap-v1 >/dev/null
}

# og_unmarked_build <INIT> <sealed intent> — the byte-identity fixture (task
# 3.9): a specify-parameters-v1 initiative WITHOUT the open-gap-overlap-v1
# marker, at Review, whose sealed intent has an Open Gap that both
# architecture rows overlap. Only the paging quote is in architecture.md, so
# list-invalid-paging is closed by its anchor and slug-empty-title is open.
og_unmarked_build() {
  local init="$1" intent="$2" idir p
  planner_state_init "$init" "Conduit-lite" >/dev/null
  for p in Appraisal Discovery Architecture Specify; do
    planner_state_write "$init" "$p" run start fixture >/dev/null
    planner_state_write "$init" "$p" run done fixture >/dev/null
  done
  planner_state_write "$init" META contract start specify-parameters-v1 >/dev/null
  og_proposal "$init"
  og_arch "$init"
  idir=$(planner_initiative_dir "$init")
  echo "Paging: A value that is not a non-negative integer falls back to the default (20 / 0). No error." \
    >"${idir}/artifacts/architecture.md"
  # A stray marker line, so the gate's existing tripwire writes once.
  printf '\nNEEDS_HUMAN_DECISION — who owns the slug rule?\n' >>"${idir}/artifacts/proposal.md"
  og_attach "$init" "$intent"
}

# og_unmarked_outputs <INIT> <describer script> — scan output, gate return
# codes and state-log writes (two calls), halt report and describer JSON, one
# document. The state dir is printed as <STATE>; nothing else varies by run.
og_unmarked_outputs() {
  local init="$1" describer="$2" log n rc sd
  log=$(planner_state_log "$init")
  sd=$(planner_initiative_dir "$init")
  echo "## scan"
  planner_params_scan "$init"
  echo "## gate"
  n=$(wc -l <"$log")
  rc=0
  planner_specify_gate "$init" || rc=$?
  echo "rc=${rc}"
  rc=0
  planner_specify_gate "$init" || rc=$?
  echo "rc=${rc}"
  echo "## gate writes"
  tail -n +"$((n + 1))" "$log" | cut -d'|' -f2-
  echo "## halt report"
  planner_specify_halt_report "$init" "$sd" | sed "s#${sd}#<STATE>#g"
  echo "## describer"
  bash "$describer" "$init" --json
}
