#!/usr/bin/env bash
# test-audit-run-checks.sh — lib/audit-run-checks.sh (ticket-audit Step 6
# deterministic checks, skill-deterministic-extraction 6a).
#
# Parity oracle: the pre-extraction Step 6 fences (main @ 267c17f) embedded
# below, run in one shell from the plugin root (they sourced `lib/…`
# relative to the CWD) with the variables the prose assumed set from the
# same ticket (each fence was its own shell, so the errexit the audit libs
# set at file scope is turned off again after every source). Two deliberate differences are applied to the oracle, not
# hidden: the fences joined text with a literal `\n` inside double quotes
# (two characters, not a newline), which the script fixes, so the oracle
# joins with a real newline; and the prose never defined
# `$acceptance_criteria`, so both sides use the script's definition (the
# `## Acceptance Criteria` section). Order and messages come from the prose.
#
# Usage: bash test-audit-run-checks.sh
set -eo pipefail

AR_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AR_LIB_DIR="$(cd "$AR_TEST_DIR/.." && pwd)"
ARC="$AR_LIB_DIR/audit-run-checks.sh"

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_same() {
  if [ "$2" = "$3" ]; then _ok "$1"; else
    _ko "$1"
    diff <(echo "$2") <(echo "$3") | sed 's/^/    /' || true
  fi
}
WS=$(mktemp -d)
trap 'rm -rf "$WS"' EXIT
export TICKET_AUDIT_STALE_DAYS=30
SVCS="attorney-service,billing-service,notification-service"

# Step 6 fences (Checks 2-6, 8 and split step 1), main @ 267c17f, `\n` as a
# real newline. Prints each check's output under the script's headers.
_old() { # <ticket.json>
  (cd "$AR_LIB_DIR/.." && J="$1" SVCS="$SVCS" bash -c '
set +eo pipefail
ticket_json=$(cat "$J")
title=$(jq -r ".title" <<<"$ticket_json")
description=$(jq -r ".description // \"\"" <<<"$ticket_json")
labels=$(jq -r "[(.labels.nodes? // .labels // [])[]? | (.name? // .)] | join(\",\")" <<<"$ticket_json")
updatedAt=$(jq -r ".updatedAt" <<<"$ticket_json")
wiki_services_csv="$SVCS"; extra_patterns=""
source lib/planned-ticket-check.sh
set +eo pipefail
description_stripped="$(_strip_planner_context_block "$description")"
acceptance_criteria=$(_extract_md_section "$description" "Acceptance Criteria" 2>/dev/null | sed "1{/^## /d}")
NL=$'"'"'\n'"'"'
echo "=== CHECK 2 ==="
source lib/audit-ac-testability.sh
set +eo pipefail
audit_ac_testability "$acceptance_criteria"
echo "=== CHECK 3 ==="
source lib/audit-test-data-check.sh
set +eo pipefail
audit_test_data_check "${description}${NL}${acceptance_criteria}"
echo "=== CHECK 4 ==="
source lib/audit-scope-check.sh
set +eo pipefail
audit_scope_check "${title}${NL}${description_stripped}" "$wiki_services_csv" "$extra_patterns"
echo "=== CHECK 5 ==="
source lib/audit-repro-check.sh
set +eo pipefail
audit_repro_check "${description}${NL}${acceptance_criteria}" "$labels"
echo "=== CHECK 6 ==="
content="$(echo "$description_stripped $acceptance_criteria" | sed '"'"'s/[#*_`~>|\[\]()]//g'"'"')"
word_count=$(echo "$content" | wc -w)
if [ "$word_count" -lt 20 ]; then
  echo "BLOCKER: Empty ticket (< 20 substantive words)"
fi
echo "=== CHECK 8 ==="
stale_seconds=$((TICKET_AUDIT_STALE_DAYS * 86400))
updated_epoch=$(date -d "$updatedAt" +%s 2>/dev/null || echo 0)
now_epoch=$(date +%s)
age_seconds=$((now_epoch - updated_epoch))
if [ "$age_seconds" -gt "$stale_seconds" ]; then
  state_name="$(echo "$ticket_json" | jq -r ".state.name")"
  if [ "$state_name" = "Backlog" ] || [ "$state_name" = "Todo" ]; then
    echo "WARNING: Stale ticket (not updated in ${TICKET_AUDIT_STALE_DAYS}+ days, still in $state_name)"
  fi
fi
echo "=== SPLIT ==="
ticket_text="${title}${NL}${description_stripped}${NL}${acceptance_criteria}"
source lib/audit-size-check.sh
set +eo pipefail
audit_size_check "$ticket_text" "$wiki_services_csv"
' 2>/dev/null)
}
# The lib outputs of a section, for comparison with the oracle.
_section() { awk -v h="=== $2 ===" '$0 == h {s = 1; next} /^=== / {s = 0} s' <<<"$1"; }

_ticket() { # <name> <jq program>
  jq -n "$2" >"$WS/$1.json"
}
_ticket clean '{identifier:"T-1",title:"Attorney assignment export",description:"Add a CSV export to the attorney-service assignment page so staff can download the weekly list for reporting and audits without manual copying.\n\n## Acceptance Criteria\n1. The export button returns a CSV within 2 seconds\n2. The CSV has a header row\n",labels:{nodes:[{name:"feature"}]},updatedAt:(now|todate),state:{name:"Todo"}}'
_ticket messy '{identifier:"T-2",title:"Fix things",description:"Broken.\n\n## Acceptance Criteria\n1. It should work properly\n2. Given an existing user, it is fast\n\n## Planner Context\n**Affected Services:** attorney-service, billing-service, notification-service\n",labels:{nodes:[{name:"bug"}]},updatedAt:"2025-01-01T00:00:00Z",state:{name:"Backlog"}}'
_ticket big '{identifier:"T-3",title:"Rework attorney-service billing-service notification-service",description:("Long text. " * 220 + "\n\n## Acceptance Criteria\n1. a works\n2. b works\n3. c works\n4. d works\n5. e works\n6. f works\n7. g works\n"),labels:["feature"],updatedAt:(now|todate),state:{name:"In Progress"}}'

echo "=== parity with the Step 6 fences ==="
for t in clean messy big; do
  old=$(_old "$WS/$t.json") || true
  new=$(bash "$ARC" --ticket-json "$WS/$t.json" --wiki-services "$SVCS")
  for c in "CHECK 2" "CHECK 3" "CHECK 4" "CHECK 5" "SPLIT"; do
    _same "$t: $c output" "$(_section "$old" "$c")" "$(_section "$new" "$c")"
  done
  # Checks 6 and 8 printed findings; the script prints them as FINDING lines.
  _same "$t: CHECK 6 finding" "$(_section "$old" "CHECK 6" | sed 's/^BLOCKER: /FINDING=BLOCKER|/')" \
    "$(grep '^FINDING=BLOCKER|Empty' <<<"$new" || true)"
  _same "$t: CHECK 8 finding" "$(_section "$old" "CHECK 8" | sed 's/^WARNING: /FINDING=WARNING|/')" \
    "$(grep '^FINDING=WARNING|Stale' <<<"$new" || true)"
done

echo "=== findings and order ==="
new=$(bash "$ARC" --ticket-json "$WS/messy.json" --wiki-services "$SVCS")
_same "messy: headers in SKILL.md order" "CHECK 2,CHECK 3,CHECK 4,CHECK 5,CHECK 6,CHECK 8,SPLIT,RESULT" \
  "$(grep '^=== ' <<<"$new" | sed 's/=== \(.*\) ===/\1/' | paste -sd,)"
grep -q '^REVIEW=CHECK_2|.*should work properly' <<<"$new" && _ok "messy: vague AC sent to the LLM" || _ko "messy: CHECK_2 review: $new"
# messy's two numbered lines are numbered steps, so the bug with no steps at
# all is its own ticket.
_ticket norepro '{identifier:"T-4",title:"Fix export",description:"The attorney-service export is broken for staff since the last release and nobody can download the weekly list any more.",labels:{nodes:[{name:"bug"}]},updatedAt:(now|todate),state:{name:"Todo"}}'
grep -qx "FINDING=WARNING|Bug without repro steps: no numbered steps, action bullets, or 'Steps to reproduce' section found." \
  <<<"$(bash "$ARC" --ticket-json "$WS/norepro.json" --wiki-services "$SVCS" </dev/null)" &&
  _ok "norepro: bug without repro" || _ko "norepro: repro finding"
printf '{"title":"x","description":"Tiny.","labels":[],"updatedAt":"","state":{"name":"Done"}}' >"$WS/tiny.json"
grep -qx 'FINDING=BLOCKER|Empty ticket (< 20 substantive words)' <<<"$(bash "$ARC" --ticket-json "$WS/tiny.json")" &&
  _ok "tiny: empty ticket" || _ko "tiny: empty"
grep -qx 'FINDING=WARNING|Stale ticket (not updated in 30+ days, still in Backlog)' <<<"$new" && _ok "messy: stale" || _ko "messy: stale"
grep -q 'MATCHED_SERVICES=""' <<<"$(_section "$new" "CHECK 4")" && _ok "messy: Planner Context not counted as scope" ||
  _ko "messy: planner block counted: $(_section "$new" "CHECK 4")"
new=$(bash "$ARC" --ticket-json "$WS/big.json" --wiki-services "$SVCS")
grep -q '^FINDING=WARNING|Split candidate: ' <<<"$new" && _ok "big: split candidate" || _ko "big: split: $new"
! grep -q 'Stale\|Empty' <<<"$new" && _ok "big: not stale (In Progress), not empty" || _ko "big: $new"
new=$(bash "$ARC" --ticket-json "$WS/clean.json" --wiki-services "$SVCS")
[ -z "$(grep '^FINDING=\|^REVIEW=' <<<"$new")" ] && _ok "clean: no findings" || _ko "clean: $(grep '^FINDING=\|^REVIEW=' <<<"$new")"

echo "=== numbered lines (GNU grep has no \\d) ==="
# One lib call in its own shell, as audit-run-checks.sh makes it.
_lib() { # <lib> <function> <args...> -> output, then RC=<n>
  bash -c 'source "$1"; set +eo pipefail; f="$2"; shift 2; "$f" "$@"; echo "RC=$?"' _ "$AR_LIB_DIR/$1.sh" "${@:2}"
}
out=$(_lib audit-repro-check audit_repro_check $'1. Open x\n2. Click y\n3. See z' "bug")
_same "repro: three numbered steps" $'IS_BUG=true\nHAS_REPRO=true\nREPRO_COUNT=3\nREPRO_FOUND_PATTERN="numbered:3_steps"\nRC=0' "$out"
out=$(_lib audit-repro-check audit_repro_check $'1) Open x\n  2) Click y' "bug")
grep -qx 'REPRO_COUNT=2' <<<"$out" && grep -qx 'RC=0' <<<"$out" && _ok "repro: 1) form, indented" || _ko "repro: 1) form: $out"
out=$(_lib audit-repro-check audit_repro_check $'1. Open x\nd. not a step\nd) nor this' "bug")
grep -qx 'HAS_REPRO=false' <<<"$out" && grep -qx 'RC=1' <<<"$out" && _ok "repro: one numbered step and letter lines are no repro" || _ko "repro: letter lines: $out"
new=$(bash "$ARC" --ticket-json "$WS/messy.json" --wiki-services "$SVCS")
! grep -q '^FINDING=WARNING|Bug without repro' <<<"$new" && _ok "messy: two numbered lines are steps" || _ko "messy: repro finding on numbered lines"
out=$(_lib audit-repro-check audit_repro_check $'- Click save\n* open the page' "bug")
_same "repro: two action bullets" $'IS_BUG=true\nHAS_REPRO=true\nREPRO_COUNT=2\nREPRO_FOUND_PATTERN="action_bullets:2_steps"\nRC=0' "$out"
out=$(_lib audit-repro-check audit_repro_check $'Steps to reproduce:\n- Go to the export page' "bug")
grep -qx 'REPRO_FOUND_PATTERN="section_header:1_actions"' <<<"$out" && grep -qx 'RC=0' <<<"$out" &&
  _ok "repro: header and one action bullet" || _ko "repro: header: $out"
out=$(_lib audit-repro-check audit_repro_check $'- Click save\n- the page is slow' "bug")
grep -qx 'HAS_REPRO=false' <<<"$out" && _ok "repro: one action bullet is no repro" || _ko "repro: one bullet: $out"
out=$(_lib audit-ac-testability audit_ac_testability $'- a note\n1. It should work properly')
_same "testability: vague numbered line beside a bullet" $'VAGUE_AC_COUNT=1\nVAGUE_ACS="1. It should work properly"\nALL_CLEAR=false\nRC=1' "$out"
out=$(_lib audit-ac-testability audit_ac_testability $'Notes: it should work\n- a note\n1) The export returns a CSV\nd. looks good')
_same "testability: only bullet, numbered and AC: lines are criteria" $'VAGUE_AC_COUNT=0\nVAGUE_ACS=""\nALL_CLEAR=true\nRC=0' "$out"

# An empty first argument is empty text, never a wait on standard input.
jq -n '{title: "Export", description: "The export page is slow for large accounts.", labels: [], updatedAt: "2026-01-01T00:00:00Z", state: {name: "Todo"}, identifier: "AR-9"}' >"$WS/noac.json"
rc=0
out=$(timeout 3 bash "$ARC" --ticket-json "$WS/noac.json" < <(sleep 6)) || rc=$?
_same "no acceptance criteria: open stdin is not read" 0 "$rc"
grep -qx 'VAGUE_AC_COUNT=0' <<<"$out" && grep -q '^=== RESULT ===$' <<<"$out" &&
  _ok "no acceptance criteria: every check ran" || _ko "no acceptance criteria: output cut: $out"
for _l in audit-ac-testability:VAGUE_AC_COUNT=0 audit-test-data-check:ASSUMPTION_COUNT=0 audit-size-check:SIGNAL_COUNT=0; do
  rc=0
  out=$(timeout 3 bash "$AR_LIB_DIR/${_l%%:*}.sh" "" < <(sleep 6)) || rc=$?
  [ "$rc" != 124 ] && grep -qx "${_l#*:}" <<<"$out" && _ok "${_l%%:*}: empty argument is empty text" || _ko "${_l%%:*}: empty argument rc=$rc: $out"
done
out=$(printf '1. It should work properly\n' | bash "$AR_LIB_DIR/audit-ac-testability.sh" || true)
grep -qx 'VAGUE_AC_COUNT=1' <<<"$out" && _ok "testability: text on stdin is read when no argument is given" || _ko "testability: stdin: $out"

# Sourcing the overlap lib leaves the caller's shell options alone, so a loop
# over pairs goes on after a pair below the threshold (return 1).
# `sed -n 1p`, not `head -1`: head ends at the first line, and the writer's
# "Broken pipe" message would then be part of the output now and then.
out=$(bash -c 'source "$1"; audit_overlap_check "alpha beta gamma" "delta epsilon zeta" >/dev/null; echo after; audit_overlap_check "alpha beta gamma" "alpha beta gamma" | sed -n 1p' _ "$AR_LIB_DIR/audit-overlap-check.sh" 2>&1 || true)
_same "overlap: sourced, a pair below the threshold does not end the shell" $'after\nOVERLAP_SCORE=100' "$out"
rc=0
out=$(bash "$AR_LIB_DIR/audit-overlap-check.sh" "alpha beta gamma" "delta epsilon zeta") || rc=$?
grep -qx 'OVERLAP_SCORE=0' <<<"$out" && [ "$rc" = 1 ] && _ok "overlap: run directly, below the threshold exits 1" || _ko "overlap: direct rc=$rc: $out"

rc=0
echo '[]' >"$WS/bad.json"
bash "$ARC" --ticket-json "$WS/bad.json" >/dev/null 2>&1 || rc=$?
_same "non-object JSON exits 2" 2 "$rc"
rc=0
bash "$ARC" >/dev/null 2>&1 || rc=$?
_same "usage exits 2" 2 "$rc"

# ── audit-overlap-check.sh: score, threshold, shared terms, exit code ────────
# The header's contract: OVERLAP_SCORE 0–100, OVERLAP_THRESHOLD above at 50
# and over, OVERLAP_SHARED_TERMS, exit 0 above and 1 below.
OVL="$AR_LIB_DIR/audit-overlap-check.sh"
# _ovl <name> <score> <above|below> <shared terms> <rc> <AC text A> <AC text B>
_ovl() {
  local name="$1" out rc=0
  out=$(bash "$OVL" "$6" "$7" 2>&1 </dev/null) || rc=$?
  _same "overlap: $name" \
    "$(printf 'OVERLAP_SCORE=%s\nOVERLAP_THRESHOLD="%s"\nOVERLAP_SHARED_TERMS="%s"\nrc=%s' "$2" "$3" "$4" "$5")" \
    "$(printf '%s\nrc=%s' "$out" "$rc")"
}
_ovl "the same text" 100 above "alpha beta gamma" 0 "alpha beta gamma" "Alpha, BETA; gamma."
_ovl "no shared term" 0 below "" 1 "alpha beta gamma" "delta epsilon zeta"
_ovl "1 of 2 terms: 50 is above" 50 above "alpha" 0 "alpha beta" "alpha"
_ovl "1 of 3 terms: 33 is below" 33 below "alpha" 1 "alpha beta" "alpha gamma"
# 17 shared terms of 35 is 48.57, printed as 49: the highest score below.
_ovl_a=$(printf 'term%02d ' $(seq 1 26))
_ovl_b=$(printf 'term%02d ' $(seq 1 17) $(seq 27 35))
_ovl "17 of 35 terms: 49 is below" 49 below "term01 term02 term03 term04 term05 term06 term07 term08 term09 term10" 1 "$_ovl_a" "$_ovl_b"
# 18 of 36 is exactly 50.
_ovl_b=$(printf 'term%02d ' $(seq 1 18) $(seq 27 36))
_ovl "18 of 36 terms: 50 is above" 50 above "term01 term02 term03 term04 term05 term06 term07 term08 term09 term10" 0 "$_ovl_a" "$_ovl_b"
# Stop words, numbers and words under 3 characters are not terms; punctuation
# separates words.
_ovl "stop words, numbers and short words are dropped" 100 above "password reset user" 0 \
  "The user can reset a password in 300 ms" "user reset password"
_ovl "punctuation separates words" 100 above "login page" 0 "login-page" "login page"
# An empty text on either side is never an overlap.
_ovl "empty A" 0 below "" 1 "" "alpha beta gamma"
_ovl "empty B" 0 below "" 1 "alpha beta gamma" ""
# One side with no term left (only stop words and numbers) against real terms.
_ovl "no term on one side" 0 below "" 1 "the 12 of it" "alpha beta gamma"
# No term on either side: nothing to compare is not an overlap.
_ovl "no term on either side" 0 below "" 1 "привет мир" "другой текст"
_ovl "only stop words, numbers and short words on both sides" 0 below "" 1 "the 12 of it" "an 7 is ok"
# Sourced: the function sets the three variables the audit skill reads.
out=$(bash -c 'source "$1"; audit_overlap_check "alpha beta" "alpha" >/dev/null; echo "$? $OVERLAP_SCORE $OVERLAP_THRESHOLD [$OVERLAP_SHARED_TERMS]"; audit_overlap_check "" "alpha" >/dev/null; echo "$? $OVERLAP_SCORE $OVERLAP_THRESHOLD [$OVERLAP_SHARED_TERMS]"' _ "$OVL" 2>&1 </dev/null || true)
_same "overlap: sourced, the variables are set and reset per call" $'0 50 above [alpha]\n1 0 below []' "$out"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
