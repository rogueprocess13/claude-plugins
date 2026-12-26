#!/usr/bin/env bash
# test-readiness-waiver.sh — which readiness codes still count after the
# waivers, one table for every copy of the rule in this plugin
# (fixtures/readiness-waiver/table.tsv). The planner's readers run the same
# table in ticket-planner/lib/tests/test-planner-readiness-waiver.sh.
#
# Covers:
#   1. The `def unwaived:` jq line of manifest-write.sh gives the table's
#      answer for every row, and dor-semantic.sh uses that line, not a rule
#      of its own.
#   2. The four status rules of manifest-write.sh (set_ticket_readiness,
#      waive_ticket_readiness_code, set_ticket_semantic,
#      set_ticket_demotions) store the table's status.
#   3. No status rule or reader in the two files still subtracts the waiver
#      keys by hand.
#   4. The legacy waiver of manifest-backfill.sh keeps a ticket ready across
#      a later readiness scan, and still not across BODY_DRIFT.
#   5. waive_ticket_readiness_code still refuses BODY_DRIFT and
#      BODY_UNVERIFIED.
#   6. FLAG_NEEDS_INFO is waived by a person at a terminal only.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-readiness-waiver.sh

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/.."
TABLE="$SCRIPT_DIR/fixtures/readiness-waiver/table.tsv"

PASS=0
FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "PASS: $1"
}
_no() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1"
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export REPOS_ROOT="$WORK/repos"
unset CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION

# shellcheck source=/dev/null
source "$LIB_DIR/manifest-write.sh"

_def_of() { grep -m1 -o 'def unwaived:.*;' "$1"; }
_manifest() { echo "$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/$1/planner/manifest.json"; }
# _seed <tid> <missing json> <waived keys json> [body_hash]
_seed() {
  mkdir -p "$REPOS_ROOT/.ticket-auto/initiatives/_index" "$(dirname "$(_manifest "$1")")"
  echo "INIT-1" >"$REPOS_ROOT/.ticket-auto/initiatives/_index/$1.initiative"
  jq -nc --argjson m "$2" --argjson w "$3" --arg h "${4:-}" \
    '{type: "bug", initiative: "INIT-1", blocked_by: [], dispatch: false,
      ready: ({status: "not-ready", missing: $m, advisory: [],
               waived: ($w | map({(.): {by: "t", reason: "r"}}) | add // {})}
              + (if $h != "" then {body_hash: $h} else {} end))}' >"$(_manifest "$1")"
}
_status() { jq -r '.ready.status' "$(_manifest "$1")"; }

# ── 1. one text, the table's answers ─────────────────────────────────────────
DEF=$(_def_of "$LIB_DIR/manifest-write.sh")
if [ -n "$DEF" ] && [ "$_MANIFEST_JQ_UNWAIVED" = "$DEF" ] &&
  grep -q '"$_MANIFEST_JQ_UNWAIVED"'"'"'(unwaived | index($c)) != null' "$LIB_DIR/dor-semantic.sh"; then
  _ok "dor-semantic.sh uses manifest-write.sh's unwaived rule"
else
  _no "dor-semantic.sh uses manifest-write.sh's unwaived rule"
fi

n=0
while IFS=$'\t' read -r name missing waived want status; do
  case "$name" in '' | '#'*) continue ;; esac
  n=$((n + 1))
  tid="RW-$n"

  got=$(jq -nc --argjson m "$missing" --argjson w "$waived" \
    "${DEF:-def unwaived: error;}"' {missing: $m, waived: ($w | map({(.): {}}) | add // {})} | unwaived | sort' 2>/dev/null) || got="(jq failed)"
  if [ "$got" = "$want" ]; then _ok "rule: $name"; else _no "rule: $name (got $got, want $want)"; fi

  # ── 2. the four status rules ───────────────────────────────────────────────
  _seed "$tid" '[]' "$waived"
  set_ticket_readiness "$tid" not-ready "$missing" '[]' >/dev/null 2>&1
  got=$(_status "$tid")
  if [ "$got" = "$status" ]; then _ok "set_ticket_readiness: $name"; else _no "set_ticket_readiness: $name (got $got, want $status)"; fi

  _seed "$tid" "$missing" "$waived"
  waive_ticket_readiness_code "$tid" ZZ_NOT_MISSING t r >/dev/null 2>&1
  got=$(_status "$tid")
  if [ "$got" = "$status" ]; then _ok "waive_ticket_readiness_code: $name"; else _no "waive_ticket_readiness_code: $name (got $got, want $status)"; fi

  # set_ticket_semantic replaces the SEMANTIC_ codes of missing with the
  # verdict's own, so the row's are left out and the expected status is the
  # row's when it has none.
  if ! grep -q SEMANTIC_ <<<"$missing"; then
    _seed "$tid" "$missing" "$waived"
    set_ticket_semantic "$tid" '{"verdict":"ready","findings":[]}' >/dev/null 2>&1
    got=$(_status "$tid")
    if [ "$got" = "$status" ]; then _ok "set_ticket_semantic: $name"; else _no "set_ticket_semantic: $name (got $got, want $status)"; fi
  fi

  _seed "$tid" "$missing" "$waived" h1
  set_ticket_demotions "$tid" '{"ZZ_NOT_MISSING":{"by":"t","reason":"r","quote":"q","body_hash":"h1","evaluator":"e"}}' >/dev/null 2>&1
  got=$(_status "$tid")
  if [ "$got" = "$status" ]; then _ok "set_ticket_demotions: $name"; else _no "set_ticket_demotions: $name (got $got, want $status)"; fi
done <"$TABLE"
[ "$n" -ge 8 ] || _no "the table has rows (read $n)"

# ── 3. no hand-made subtraction is left ──────────────────────────────────────
for f in manifest-write.sh dor-semantic.sh; do
  left=$(grep -nE 'waived[^;]*\| *keys|waived[^;]*has\(' "$LIB_DIR/$f" | grep -v 'def unwaived:' | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -z "$left" ]; then _ok "$f: every rule goes through unwaived"; else _no "$f: a waiver rule of its own is left: $left"; fi
done

# ── 4. the legacy waiver holds across a later scan ───────────────────────────
mkdir -p "$(dirname "$(_manifest RW-90)")"
echo "INIT-1" >"$REPOS_ROOT/.ticket-auto/initiatives/_index/RW-90.initiative"
echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false}' >"$(_manifest RW-90)"
rc=0
seed_ticket_legacy_readiness RW-90 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(jq -c '[.ready.status, .ready.missing, .ready.advisory, .ready.waived["*"].by, (.ready.checked_at | type)]' "$(_manifest RW-90)")" = '["ready",[],[],"legacy-backfill","string"]' ]; then
  _ok "the backfill's writer seeds ready with the legacy waiver"
else
  _no "the backfill's writer seeds ready with the legacy waiver (rc $rc)"
fi
set_ticket_readiness RW-90 not-ready '["AC_VAGUE"]' '[]' >/dev/null 2>&1
if [ "$(_status RW-90)" = "ready" ] && [ "$(jq -c '.ready.missing' "$(_manifest RW-90)")" = '["AC_VAGUE"]' ]; then
  _ok "a legacy waiver keeps the ticket ready at the next scan; missing still lists the code"
else
  _no "a legacy waiver keeps the ticket ready at the next scan (status $(_status RW-90))"
fi
set_ticket_readiness RW-90 not-ready '["AC_VAGUE","BODY_DRIFT"]' '[]' >/dev/null 2>&1
if [ "$(_status RW-90)" = "not-ready" ]; then
  _ok "a legacy waiver does not cover BODY_DRIFT"
else
  _no "a legacy waiver does not cover BODY_DRIFT"
fi

# ── 5. the two body codes are still not waivable by name ─────────────────────
_seed RW-91 '["BODY_DRIFT"]' '[]'
rc=0
waive_ticket_readiness_code RW-91 BODY_DRIFT t r >/dev/null 2>&1 || rc=$?
rc2=0
waive_ticket_readiness_code RW-91 BODY_UNVERIFIED t r >/dev/null 2>&1 || rc2=$?
if [ "$rc" -eq 3 ] && [ "$rc2" -eq 3 ] && [ "$(jq -c '.ready.waived' "$(_manifest RW-91)")" = '{}' ]; then
  _ok "BODY_DRIFT and BODY_UNVERIFIED are refused as waiver codes"
else
  _no "BODY_DRIFT and BODY_UNVERIFIED are refused as waiver codes (rc $rc, $rc2)"
fi

# ── 6. who may write the key * ───────────────────────────────────────────────
# Only the backfill's own writer, and only for a ticket that has no `ready`
# object yet. Every other caller is refused and nothing is written.
_seed RW-92 '["AC_VAGUE"]' '[]'
before=$(cksum <"$(_manifest RW-92)")
rc=0
waive_ticket_readiness_code RW-92 "*" someone "why" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 3 ] && [ "$before" = "$(cksum <"$(_manifest RW-92)")" ] && _ok "waive_ticket_readiness_code refuses the key *" ||
  _no "waive_ticket_readiness_code refuses the key * (rc $rc)"
rc=0
waive_ticket_readiness_code RW-92 "*" legacy-backfill "migration-granted" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 3 ] && [ "$before" = "$(cksum <"$(_manifest RW-92)")" ] && _ok "also under the backfill's name" ||
  _no "also under the backfill's name (rc $rc)"
rc=0
out=$(bash "$LIB_DIR/dor-check.sh" --waive RW-92 '*' "why" 2>&1) || rc=$?
[ "$rc" -ne 0 ] && [ "$before" = "$(cksum <"$(_manifest RW-92)")" ] && grep -q "cannot be waived" <<<"$out" &&
  _ok "dor-check.sh --waive refuses the key *" || _no "dor-check.sh --waive refuses the key * (rc $rc: $out)"
rc=0
seed_ticket_legacy_readiness RW-92 >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 3 ] && [ "$before" = "$(cksum <"$(_manifest RW-92)")" ] && _ok "the backfill's writer refuses a ticket that already has a ready object" ||
  _no "the backfill's writer refuses a ticket that already has a ready object (rc $rc)"
rc=0
seed_ticket_legacy_readiness RW-90 >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 3 ] && _ok "and a second run on a ticket it seeded" || _no "and a second run on a ticket it seeded (rc $rc)"
rc=0
waive_ticket_readiness_code RW-92 AC_VAGUE someone "why" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] && [ "$(_status RW-92)" = "ready" ] && _ok "a waiver by name is unchanged" || _no "a waiver by name is unchanged (rc $rc)"

# ── 7. a needs-info hold under the legacy waiver ─────────────────────────────
# The readers of the stored status (ticket_is_ready: fleet's stalled-child
# detector, the epic counts) must see a held ticket as not ready.
_seed RW-93 '[]' '["*"]'
jq -c '.flags = ["needs-info"]' "$(_manifest RW-93)" >"$WORK/rw93" && mv "$WORK/rw93" "$(_manifest RW-93)"
set_ticket_readiness RW-93 not-ready '["FLAG_NEEDS_INFO"]' '[]' >/dev/null 2>&1
rc=0
ticket_is_ready RW-93 >/dev/null 2>&1 || rc=$?
[ "$(_status RW-93)" = "not-ready" ] && [ "$rc" -ne 0 ] && _ok "a needs-info hold under the legacy waiver reads not ready" ||
  _no "a needs-info hold under the legacy waiver reads not ready (status $(_status RW-93), ticket_is_ready rc $rc)"
set_ticket_readiness RW-93 ready '[]' '[]' >/dev/null 2>&1
rc=0
ticket_is_ready RW-93 >/dev/null 2>&1 || rc=$?
[ "$(_status RW-93)" = "ready" ] && [ "$rc" -eq 0 ] && _ok "and ready again once the hold is gone" ||
  _no "and ready again once the hold is gone (status $(_status RW-93), rc $rc)"

# ── 7. a needs-info hold is waived by a person at a terminal only ────────────
# shellcheck source=human-pty.sh
source "$SCRIPT_DIR/human-pty.sh"
human_pty_init
_seed RW-94 '["FLAG_NEEDS_INFO"]' '[]'
before=$(cksum <"$(_manifest RW-94)")
for who in session worker generation no-terminal; do
  case "$who" in
  session) _as=(human_env env CLAUDE_CODE_SESSION_ID=s) ;;
  worker) _as=(human_env env FLEET_WORKER_PID=$$) ;;
  generation) _as=(human_env env FLEET_GENERATION=1) ;;
  no-terminal) _as=(human_env setsid -w) ;;
  esac
  for how in cli lib; do
    rc=0
    if [ "$how" = cli ]; then
      "${_as[@]}" bash "$LIB_DIR/dor-check.sh" --waive RW-94 FLAG_NEEDS_INFO "why" >/dev/null 2>&1 || rc=$?
    else
      "${_as[@]}" bash -c 'source "$1" && waive_ticket_readiness_code RW-94 FLAG_NEEDS_INFO x why' _ "$LIB_DIR/manifest-write.sh" >/dev/null 2>&1 || rc=$?
    fi
    [ "$rc" -eq 4 ] && [ "$before" = "$(cksum <"$(_manifest RW-94)")" ] && _ok "needs-info waiver refused: $who, $how" ||
      _no "needs-info waiver refused: $who, $how (rc $rc)"
  done
done
rc=0
human_pty "" bash "$LIB_DIR/dor-check.sh" --waive RW-94 FLAG_NEEDS_INFO "why" --by alice >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] && [ "$(jq -r '.ready.waived.FLAG_NEEDS_INFO.by' "$(_manifest RW-94)")" = alice ] &&
  _ok "a person at a terminal waives it" || _no "a person at a terminal waives it (rc $rc)"

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
