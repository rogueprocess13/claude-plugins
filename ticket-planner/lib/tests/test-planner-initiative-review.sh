#!/usr/bin/env bash
# test-planner-initiative-review.sh — the initiative review lib
# (planner-initiative-review slice S1, tasks 2.2/2.3): planner-initiative-review.sh.
#
#   - pure helpers: _pir_norm, brief extraction, ticket index (`- [ ]` lines,
#     Out of Scope section, heading case-insensitive);
#   - A derivation: the port's pre-dedupe output equals derive_gaps.py's on the
#     synthetic fixture (A-raw.expected.json and derive-stats.expected.json were
#     produced by the reference, run with python3 -I); each D6 rule checked by
#     name; dedupe by brief line; enumeration count;
#   - B quote check: whitespace normalisation, paraphrase, no quote, unknown
#     source, the 12-finding cap, malformed input;
#   - flag parsing; _due once per gate run; _next prompt render; _apply on
#     valid / missing / malformed results and its META lines; _report.
#
# Optional live parity: PIR_DERIVE_GAPS_PY=<path to derive_gaps.py> also runs
# the reference on the fixture and compares (python3 -I). Not needed in CI.
#
# Every fixture is synthetic: no rehearsal ticket id, no user data.
#
# Run: bash ticket-planner/lib/tests/test-planner-initiative-review.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
FX="${SCRIPT_DIR}/fixtures/initiative-review"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"
unset PLANNER_INITIATIVE_REVIEW PLANNER_DRAFT_ID_PREFIX

source "${LIB_DIR}/planner-state.sh"
[ -f "${LIB_DIR}/planner-initiative-review.sh" ] && source "${LIB_DIR}/planner-initiative-review.sh"

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}
need() {
  local name="$1" fn
  shift
  for fn in "$@"; do
    if ! declare -f "$fn" >/dev/null; then
      fail "$name" "$fn missing"
      return 1
    fi
  done
  return 0
}
check() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "got [$2] want [$3]"; fi
}
contains() {
  case "$2" in
  *"$3"*) pass "$1" ;;
  *) fail "$1" "missing [$3] in [$2]" ;;
  esac
}
lacks() {
  case "$2" in
  *"$3"*) fail "$1" "unexpected [$3] in [$2]" ;;
  *) pass "$1" ;;
  esac
}

IDX="${WORK}/index.json"
build_index() {
  _pir_index_files "${FX}/intent.md" \
    DRAFT-api "${FX}/tickets/DRAFT-api.md" DRAFT-web "${FX}/tickets/DRAFT-web.md" >"$IDX"
}

# ── Pure helpers ────────────────────────────────────────────────────────────
echo "=== _pir_norm, brief, ticket index ==="
if need "pure helpers" _pir_norm _pir_brief _pir_ticket_index _pir_index_files; then
  check "norm collapses runs and trims" "$(printf '  a \t b\n\n c  ' | _pir_norm)" "a b c"
  check "norm of empty" "$(printf '' | _pir_norm)" ""
  brief=$(_pir_brief "${FX}/intent.md")
  check "brief starts at the Original Brief heading" "$(head -1 <<<"$brief")" "## Original Brief"
  check "brief ends before the Intent Seal" "$(printf '%s\n' "$brief" | grep -c 'Intent Seal\|sha256')" "0"
  contains "brief holds the out-of-scope line" "$brief" "> - Comments, tags, sharing and export."
  printf '# x\n\nno brief here\n' >"${WORK}/nobrief.md"
  if _pir_brief "${WORK}/nobrief.md" >/dev/null; then fail "no brief is rc 1" "rc 0"; else pass "no brief is rc 1"; fi
  if _pir_index_files "${WORK}/nobrief.md" >/dev/null; then fail "index without brief is rc 1" "rc 0"; else pass "index without brief is rc 1"; fi

  ti=$(_pir_ticket_index DRAFT-api "${FX}/tickets/DRAFT-api.md")
  check "criteria are the - [ ] lines" "$(jq '.["DRAFT-api"].crit | length' <<<"$ti")" "4"
  check "a criterion is normalised" "$(jq -r '.["DRAFT-api"].crit[2]' <<<"$ti")" \
    "- [ ] A missing title returns 422 with the message \`title can't be blank\`."
  check "out of scope section text" "$(jq -r '.["DRAFT-api"].oos' <<<"$ti")" "- Comments"
  tw=$(_pir_ticket_index DRAFT-web "${FX}/tickets/DRAFT-web.md")
  check "out of scope heading is case-insensitive" "$(jq -r '.["DRAFT-web"].oos' <<<"$tw")" "- Sharing notes with other users."
  lacks "Test User is not out of scope" "$(jq -r '.["DRAFT-web"].oos' <<<"$tw")" "sign-in"
  contains "body is the whole normalised text" "$(jq -r '.["DRAFT-api"].body' <<<"$ti")" \
    "An unknown note id returns 404 from the lookup helper. The notes helper"

  if build_index; then pass "index builds"; else fail "index builds" "rc $?"; fi
  check "index tickets" "$(jq -c '.tickets | keys' "$IDX")" '["DRAFT-api","DRAFT-web"]'
  check "brief line numbers are intent file lines" \
    "$(jq -r '.brief_lines[] | select(.t | startswith("> - Comments")) | .n' "$IDX")" "42"
fi

# ── A derivation ────────────────────────────────────────────────────────────
echo "=== A derivation (D6) ==="
if need "derive" _pir_derive_json _pir_dedupe && [ -s "$IDX" ]; then
  out=$(_pir_derive_json "$IDX" "${FX}/A-matrix.json")
  check "pre-dedupe findings equal derive_gaps.py's" \
    "$(jq -cS .findings <<<"$out")" "$(jq -cS . "${FX}/A-raw.expected.json")"
  check "stats equal derive_gaps.py's" "$(jq -cS .stats <<<"$out")" "$(jq -cS . "${FX}/derive-stats.expected.json")"
  f() { jq -c --arg r "$1" '.findings[] | select(.req == $r)' <<<"$out"; }
  check "unverified row dropped" "$(f R13)" ""
  contains "unverified row logged" "$(jq -r '.log[]' <<<"$out")" "UNVERIFIED_ROW R13"
  check "ungated quote ignored, row demoted to uncovered" "$(f R5 | jq -r '[.kind, .problem] | join("|")')" \
    "uncovered|[derived: no gated criterion]"
  contains "ungated quote logged" "$(jq -r '.log[]' <<<"$out")" "UNGATED_QUOTE R5 DRAFT-api"
  check "unknown ticket quote ignored, row still covered" "$(f R3)" ""
  check "demoted count" "$(jq .stats.demoted <<<"$out")" "2"
  check "implied-only spanning row is partial" "$(f R7 | jq -r '[.kind, .problem] | join("|")')" "partial|implied only"
  check "spanning row with a NONE place is partial, place named" "$(f R8 | jq -r '[.kind, .problem] | join("|")')" \
    "partial|Only the suite exit code is checked. Missing places: POST /api/notes"
  check "spanning row with no counting place but coverage is partial" "$(f R14 | jq -r .kind)" "partial"
  contains "worse-of raises a covered row" "$(jq -r '.log[]' <<<"$out")" "RAISED R14 COVERED->PARTIAL (derived PARTIAL)"
  check "agent PARTIAL over derived COVERED stays partial" "$(f R2 | jq -r .kind)" "partial"
  check "NONE row is uncovered" "$(f R6 | jq -r .kind)" "uncovered"
  check "quotes = brief quote + counting coverage" "$(f R2 | jq -c '[.quotes[].source]')" '["brief","DRAFT-api"]'
  check "enumeration count" "$(jq '.unenumerated | length' <<<"$out")" "2"
  contains "unquoted brief line is enumerated" "$(jq -r '.unenumerated[]' <<<"$out")" "The app runs on port 3000."
  lacks "Problem section is never enumerated" "$(jq -r '.unenumerated[]' <<<"$out")" "People lose notes"

  dd=$(jq .findings <<<"$out" | _pir_dedupe "$IDX")
  check "dedupe: one finding per brief line" "$(jq length <<<"$dd")" "6"
  oos=$(jq -c '.[] | select(.brief_line == 42)' <<<"$dd")
  check "dedupe: 3 rows on one line -> 1 finding" "$(jq -c .req <<<"$oos")" '["R10","R11","R12"]'
  check "dedupe: tickets union" "$(jq -c .tickets <<<"$oos")" '["DRAFT-api","DRAFT-web"]'
  check "dedupe: quotes union" "$(jq '.quotes | length' <<<"$oos")" "3"
  check "dedupe: most frequent owner" "$(jq -r .proposed_owner <<<"$oos")" "DRAFT-web"
  rules=$(jq -c '.[] | select(.brief_line == 36)' <<<"$dd")
  check "dedupe: uncovered wins over partial" "$(jq -r .kind <<<"$rules")" "uncovered"
  check "dedupe: reasons joined" "$(jq -r .problem <<<"$rules")" "No criterion checks the hash.; implied only"
  check "dedupe: ids renumbered in brief order" "$(jq -c '[.[] | .id]' <<<"$dd")" '["A1","A2","A3","A4","A5","A6"]'
  check "a quote spanning brief lines maps to the first" \
    "$(jq -rn --slurpfile i "$IDX" "${_PIR_JQ_DEFS}"' "every endpoint, > including each" | pir_lineof($i[0])')" "37"

  printf 'not json' >"${WORK}/bad-matrix.json"
  if _pir_derive_json "$IDX" "${WORK}/bad-matrix.json" >/dev/null; then fail "malformed matrix rc 1" "rc 0"; else pass "malformed matrix rc 1"; fi
  echo '{"rows": "x"}' >"${WORK}/bad-matrix.json"
  if _pir_derive_json "$IDX" "${WORK}/bad-matrix.json" >/dev/null; then fail "rows not an array rc 1" "rc 0"; else pass "rows not an array rc 1"; fi
  check "a bare row array is accepted" "$(jq '.rows' "${FX}/A-matrix.json" >"${WORK}/bare.json" && _pir_derive_json "$IDX" "${WORK}/bare.json" | jq .stats.rows)" "14"
fi

if [ -n "${PIR_DERIVE_GAPS_PY:-}" ] && command -v python3 >/dev/null 2>&1; then
  echo "=== live parity with derive_gaps.py ==="
  P="${WORK}/par"
  mkdir -p "${P}/inputs/iter-1/tickets" "${P}/run"
  cp "${FX}/intent.md" "${P}/inputs/iter-1/"
  cp "${FX}"/tickets/*.md "${P}/inputs/iter-1/tickets/"
  cp "${FX}/A-matrix.json" "${P}/run/"
  python3 -I "$PIR_DERIVE_GAPS_PY" "$P" "${P}/run" 1 >/dev/null
  check "live: findings" "$(jq -cS . "${P}/run/A.json")" "$(_pir_derive_json "$IDX" "${FX}/A-matrix.json" | jq -cS .findings)"
  check "live: stats" "$(head -1 "${P}/run/derive.txt" | jq -cS .)" "$(_pir_derive_json "$IDX" "${FX}/A-matrix.json" | jq -cS .stats)"
fi

# ── B quote check ───────────────────────────────────────────────────────────
echo "=== B quote check (D2) ==="
if need "verify b" _pir_verify_b_json && [ -s "$IDX" ]; then
  vb=$(_pir_verify_b_json "$IDX" "${FX}/B.json")
  check "verified findings" "$(jq -c '[.findings[].id]' <<<"$vb")" '["B1","B5"]'
  check "whitespace-normalised quote verifies" "$(jq -r '.findings[0].id' <<<"$vb")" "B1"
  check "paraphrase, no quote and unknown source are unverified" "$(jq .unverified <<<"$vb")" "3"
  check "not capped" "$(jq .capped <<<"$vb")" "false"
  jq '[range(0; 14) as $i | .[4] | .id = "B\($i + 1)"]' "${FX}/B.json" >"${WORK}/many.json"
  vm=$(_pir_verify_b_json "$IDX" "${WORK}/many.json")
  check "at most 12 findings" "$(jq '.findings | length' <<<"$vm")" "12"
  check "cap recorded" "$(jq .capped <<<"$vm")" "true"
  echo '{"id": "B1"}' >"${WORK}/obj.json"
  if _pir_verify_b_json "$IDX" "${WORK}/obj.json" >/dev/null; then fail "B not an array rc 1" "rc 0"; else pass "B not an array rc 1"; fi
  echo '[]' >"${WORK}/empty.json"
  check "empty B" "$(_pir_verify_b_json "$IDX" "${WORK}/empty.json" | jq -c '[(.findings | length), .unverified]')" "[0,0]"
fi

# ── Flag ────────────────────────────────────────────────────────────────────
echo "=== flag ==="
if need "flag" planner_initiative_review_enabled; then
  if (
    unset PLANNER_INITIATIVE_REVIEW
    planner_initiative_review_enabled
  ); then fail "unset is off" "rc 0"; else pass "unset is off"; fi
  if PLANNER_INITIATIVE_REVIEW=off planner_initiative_review_enabled; then fail "off is off" "rc 0"; else pass "off is off"; fi
  if PLANNER_INITIATIVE_REVIEW=shadow planner_initiative_review_enabled; then pass "shadow is on"; else fail "shadow is on" "rc 1"; fi
  err=$(
    PLANNER_INITIATIVE_REVIEW=junk planner_initiative_review_enabled 2>&1 >/dev/null
    echo "rc=$?"
  )
  contains "junk warns" "$err" "not off or shadow"
  contains "junk is off" "$err" "rc=1"
  err2=$(
    export PLANNER_INITIATIVE_REVIEW=junk
    planner_initiative_review_enabled 2>&1
    planner_initiative_review_enabled 2>&1
  )
  check "junk warns once per shell" "$(grep -c 'not off or shadow' <<<"$err2")" "1"
fi

# ── Gate hooks ──────────────────────────────────────────────────────────────
INIT="INIT-pir"
SD="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}"
ROOT="${SD}/artifacts/draft-readiness"
D="${ROOT}/_initiative"
HASH="aaaaaaaaaaaabbbbbbbbbbbbccccccccccccddddddddddddeeeeeeeeeeeeffff"

new_init() {
  rm -rf "$SD"
  mkdir -p "${SD}/artifacts/specs" "${ROOT}/api" "${ROOT}/web"
  cp "${FX}/intent.md" "${SD}/artifacts/intent.md"
  printf '# spec\n' >"${SD}/artifacts/specs/api.md"
  printf '# spec\n' >"${SD}/artifacts/specs/web.md"
  printf '# index\n' >"${SD}/artifacts/specs/INDEX.md"
  cp "${FX}/tickets/DRAFT-api.md" "${ROOT}/api/body.md"
  cp "${FX}/tickets/DRAFT-web.md" "${ROOT}/web/body.md"
  echo "0 ${HASH}" >"${ROOT}/spawns"
  printf '2026-12-01T00:00:00Z|META|draft-readiness|start|run\n' >"${SD}/state.log"
}
meta() { grep '|META|initiative-review|' "${SD}/state.log" | cut -d'|' -f4-; }

echo "=== _due / _next ==="
if need "hooks" planner_initiative_review_due planner_initiative_review_next \
  planner_initiative_review_apply planner_initiative_review_report; then
  new_init
  if (
    unset PLANNER_INITIATIVE_REVIEW
    planner_initiative_review_due "$INIT"
  ); then fail "flag off: not due" "rc 0"; else pass "flag off: not due"; fi
  export PLANNER_INITIATIVE_REVIEW=shadow
  if planner_initiative_review_due "$INIT"; then pass "shadow: due"; else fail "shadow: due" "rc 1"; fi

  lines=$(planner_initiative_review_next "$INIT")
  check "two spawn lines" "$(grep -c . <<<"$lines")" "2"
  check "A line" "$(sed -n 1p <<<"$lines")" \
    "_initiative"$'\t'"initiative-review-a"$'\t'"ticket-planner:initiative-review-a-agent"$'\t'"${D}/A-prompt.txt"$'\t'"${D}/A-matrix.json"
  check "B line" "$(sed -n 2p <<<"$lines")" \
    "_initiative"$'\t'"initiative-review-b"$'\t'"ticket-planner:initiative-review-b-agent"$'\t'"${D}/B-prompt.txt"$'\t'"${D}/B.json"
  pa=$(cat "${D}/A-prompt.txt")
  contains "prompt names the intent" "$pa" "- Intent (its \`## Original Brief\` section is the brief): ${SD}/artifacts/intent.md"
  contains "prompt ticket line" "$pa" "- Ticket DRAFT-api: ${ROOT}/api/body.md"
  contains "prompt second ticket line" "$pa" "- Ticket DRAFT-web: ${ROOT}/web/body.md"
  lacks "INDEX is not a ticket" "$pa" "DRAFT-INDEX"
  contains "prompt result path" "$pa" "- ${D}/A-matrix.json"
  contains "prompt files-read path" "$pa" "${D}/A-files-read.txt"
  contains "B prompt names agent b" "$(cat "${D}/B-prompt.txt")" "initiative-review-b-agent"
  check "pending holds the run hash" "$(cat "${D}/pending")" "$HASH"
  if planner_initiative_review_due "$INIT"; then fail "handed out: not due again" "rc 0"; else pass "handed out: not due again"; fi

  echo "=== _apply ==="
  cp "${FX}/A-matrix.json" "${D}/A-matrix.json"
  cp "${FX}/B.json" "${D}/B.json"
  planner_initiative_review_apply "$INIT"
  check "apply rc 0" "$?" "0"
  check "done line" "$(meta)" "done|aaaaaaaaaaaa A=6 B=2 unverified=3 rows=14 demoted=2 unenumerated=2"
  check "done holds the hash" "$(cat "${D}/done")" "$HASH"
  if [ -f "${D}/pending" ]; then fail "pending cleared" "still there"; else pass "pending cleared"; fi
  check "findings.json = A then B" "$(jq -c '[.[].id]' "${D}/findings.json")" '["A1","A2","A3","A4","A5","A6","B1","B5"]'
  check "A-raw.json is the reference output" "$(jq -cS . "${D}/A-raw.json")" "$(jq -cS . "${FX}/A-raw.expected.json")"
  check "derive.txt stats line" "$(head -1 "${D}/derive.txt" | jq -cS .)" "$(jq -cS . "${FX}/derive-stats.expected.json")"
  check "no revise findings written" "$(find "$ROOT" -name 'findings.r*.json' | wc -l | tr -d ' ')" "0"
  if planner_initiative_review_due "$INIT"; then fail "done: once per gate run" "rc 0"; else pass "done: once per gate run"; fi
  check "apply again is a no-op" "$(
    planner_initiative_review_apply "$INIT"
    meta | wc -l | tr -d ' '
  )" "1"

  rep=$(planner_initiative_review_report "$INIT")
  contains "report heading" "$rep" "## Initiative review (shadow"
  contains "report A line" "$rep" "- A6 [uncovered] brief line 42:"
  contains "report B line" "$rep" "- B5 [unowned, medium] DRAFT-api, DRAFT-web:"
  check "report quiet with flag off" "$(
    unset PLANNER_INITIATIVE_REVIEW
    planner_initiative_review_report "$INIT"
  )" ""

  # A new gate run (spec set changed) makes it due again.
  echo "0 ffff${HASH:4}" >"${ROOT}/spawns"
  if planner_initiative_review_due "$INIT"; then pass "new gate run: due"; else fail "new gate run: due" "rc 1"; fi

  echo "=== _apply: missing and malformed results ==="
  new_init
  planner_initiative_review_next "$INIT" >/dev/null
  printf '{"rows": [' >"${D}/A-matrix.json"
  planner_initiative_review_apply "$INIT"
  check "missing and malformed: rc 0" "$?" "0"
  m=$(meta)
  contains "A malformed" "$m" "fail|aaaaaaaaaaaa A NOT_RUN malformed"
  contains "B no result" "$m" "fail|aaaaaaaaaaaa B NOT_RUN no-result"
  lacks "no done line when neither ran" "$m" "done|"
  check "done recorded anyway (no retry)" "$(cat "${D}/done")" "$HASH"
  check "report quiet without findings" "$(planner_initiative_review_report "$INIT")" ""

  new_init
  planner_initiative_review_next "$INIT" >/dev/null
  cp "${FX}/B.json" "${D}/B.json"
  planner_initiative_review_apply "$INIT"
  m=$(meta)
  contains "A missing, B ran: fail line" "$m" "fail|aaaaaaaaaaaa A NOT_RUN no-result"
  contains "A missing, B ran: done line" "$m" "done|aaaaaaaaaaaa A=- B=2 unverified=3 rows=- demoted=- unenumerated=-"
  check "findings.json holds B only" "$(jq -c '[.[].id]' "${D}/findings.json")" '["B1","B5"]'

  echo "=== _due: revise round and no brief ==="
  new_init
  printf '2026-12-01T00:00:01Z|META|draft-revise|start|api round=1 findings=1\n' >>"${SD}/state.log"
  if planner_initiative_review_due "$INIT"; then fail "after a revise round: not due" "rc 0"; else pass "after a revise round: not due"; fi
  printf '2026-12-01T00:00:02Z|META|draft-readiness|start|run\n' >>"${SD}/state.log"
  if planner_initiative_review_due "$INIT"; then pass "a later gate run start: due"; else fail "a later gate run start: due" "rc 1"; fi

  new_init
  printf '# intent\n\nno brief\n' >"${SD}/artifacts/intent.md"
  if planner_initiative_review_due "$INIT"; then fail "no brief: not due" "rc 0"; else pass "no brief: not due"; fi
  check "no brief: skip line" "$(meta)" "skip|aaaaaaaaaaaa NO_BRIEF"
  planner_initiative_review_due "$INIT"
  check "no brief: skip written once" "$(meta | wc -l | tr -d ' ')" "1"

  new_init
  rm -f "${ROOT}/spawns"
  if planner_initiative_review_due "$INIT"; then fail "no gate run hash: not due" "rc 0"; else pass "no gate run hash: not due"; fi
  unset PLANNER_INITIATIVE_REVIEW
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
