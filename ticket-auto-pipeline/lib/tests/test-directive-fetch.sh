#!/usr/bin/env bash
# test-directive-fetch.sh — lib/directive-fetch.sh, fleetd's fetch of a
# ticket's parent epic and its Branch Directive (control-recorded-facts
# slice 6a, design D8).
#
# The script runs as fleetd runs it (`bash directive-fetch.sh <TID>`), with
# a `curl` stub first on PATH that answers the tracker's GraphQL call from
# a fixture: no network. Its output is read with `kv_read`, never sourced.
#
# Usage: bash test-directive-fetch.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FETCH="$LIB_DIR/directive-fetch.sh"
# shellcheck source=../ticket-tmp.sh
source "$LIB_DIR/ticket-tmp.sh"

PASS=0
FAIL=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

_ok() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
_bad() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}
_eq() { # <name> <want> <got>
  if [ "$2" = "$3" ]; then _ok "$1"; else _bad "$1 (want '$2', got '$3')"; fi
}

# The curl stub: prints the fixture's body and an HTTP status line, and
# records each call.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo call >>"$DF_TEST_CALLS"
cat "$DF_TEST_BODY"
printf '\n%s' "${DF_TEST_STATUS:-200}"
STUB
chmod +x "$TMP/bin/curl"

# _issue <parent-json> — a GraphQL answer for the ticket TST-7.
_issue() {
  jq -n --argjson parent "$1" '{data: {issue: {id: "i-7", identifier: "TST-7",
    title: "t", description: "child", labels: {nodes: []}, parent: $parent}}}'
}

# _run <body file> [tid] — run the script; sets OUT and RC.
_run() {
  local body="$1" tid="TST-7"
  [ "$#" -ge 2 ] && tid="$2"
  : >"$TMP/calls"
  OUT=$(env -i PATH="$TMP/bin:$PATH" HOME="$TMP/home" LINEAR_API_KEY=test-key \
    LINEAR_MAX_RETRIES=1 DF_TEST_BODY="$body" DF_TEST_CALLS="$TMP/calls" \
    bash "$FETCH" "$tid" 2>"$TMP/err")
  RC=$?
}

# _read — the output as data, the names fleetd's parser reads.
_read() {
  DIRECTIVE_FETCH="(unset)" DIRECTIVE_EPIC="(unset)" DIRECTIVE_BRANCH="(unset)"
  DIRECTIVE_MERGE_POLICY="(unset)" DIRECTIVE_UAT_POLICY="(unset)"
  DIRECTIVE_BASE="(unset)" DIRECTIVE_SYNC_POLICY="(unset)"
  DIRECTIVE_SCHEMA_VERSION="(unset)" DIRECTIVE_BLOCK_SHA256="(unset)"
  kv_read DIRECTIVE_FETCH DIRECTIVE_EPIC DIRECTIVE_BRANCH \
    DIRECTIVE_MERGE_POLICY DIRECTIVE_UAT_POLICY DIRECTIVE_BASE \
    DIRECTIVE_SYNC_POLICY DIRECTIVE_SCHEMA_VERSION \
    DIRECTIVE_BLOCK_SHA256 <<<"$OUT"
}

BLOCK='## Branch Directive

**Schema-Version:** 1
**Branch:** epic/e-1-thing
**Base:** develop
**Merge Policy:** on-all-children-done
**Sync Policy:** none
**Created:** 2026-12-01T00:00:00Z'

# ── a valid directive ──────────────────────────────────────────────────────
_issue "$(jq -n --arg d "Epic text

$BLOCK" '{id: "e-1", identifier: "E-1", title: "e", description: $d}')" >"$TMP/ok.json"
_run "$TMP/ok.json"
_read
_eq "ok: exit 0" 0 "$RC"
_eq "ok: state" ok "$DIRECTIVE_FETCH"
_eq "ok: epic" E-1 "$DIRECTIVE_EPIC"
_eq "ok: branch" epic/e-1-thing "$DIRECTIVE_BRANCH"
_eq "ok: merge policy" on-all-children-done "$DIRECTIVE_MERGE_POLICY"
_eq "ok: an absent UAT Policy is its default" per-ticket "$DIRECTIVE_UAT_POLICY"
_eq "ok: base" develop "$DIRECTIVE_BASE"
_eq "ok: sync policy" none "$DIRECTIVE_SYNC_POLICY"
_eq "ok: schema version" 1 "$DIRECTIVE_SCHEMA_VERSION"
_eq "ok: one tracker call" 1 "$(wc -l <"$TMP/calls" | tr -d ' ')"
_eq "ok: no block hash" "" "$DIRECTIVE_BLOCK_SHA256"
_eq "ok: nine lines, fixed order" \
  "DIRECTIVE_FETCH DIRECTIVE_EPIC DIRECTIVE_BRANCH DIRECTIVE_MERGE_POLICY DIRECTIVE_UAT_POLICY DIRECTIVE_BASE DIRECTIVE_SYNC_POLICY DIRECTIVE_SCHEMA_VERSION DIRECTIVE_BLOCK_SHA256" \
  "$(cut -d= -f1 <<<"$OUT" | tr '\n' ' ' | sed 's/ $//')"

# A UAT Policy that is given is printed as given.
_issue "$(jq -n --arg d "$BLOCK
**UAT Policy:** epic" '{id: "e-1", identifier: "E-1", title: "e", description: $d}')" >"$TMP/uat.json"
_run "$TMP/uat.json"
_read
_eq "uat epic: state" ok "$DIRECTIVE_FETCH"
_eq "uat epic: policy" epic "$DIRECTIVE_UAT_POLICY"

# ── no block, no parent, malformed, failed ────────────────────────────────
_issue '{"id": "e-1", "identifier": "E-1", "title": "e", "description": "no block here"}' >"$TMP/absent.json"
_run "$TMP/absent.json"
_read
_eq "absent: state" absent "$DIRECTIVE_FETCH"
_eq "absent: epic named" E-1 "$DIRECTIVE_EPIC"
_eq "absent: no branch" "" "$DIRECTIVE_BRANCH"
_eq "absent: no UAT policy printed" "" "$DIRECTIVE_UAT_POLICY"

_issue 'null' >"$TMP/orphan.json"
_run "$TMP/orphan.json"
_read
_eq "no-parent: state" no-parent "$DIRECTIVE_FETCH"
_eq "no-parent: no epic" "" "$DIRECTIVE_EPIC"

_issue "$(jq -n --arg d "${BLOCK/on-all-children-done/always}" \
  '{id: "e-1", identifier: "E-1", title: "e", description: $d}')" >"$TMP/bad.json"
_run "$TMP/bad.json"
_read
_eq "malformed: state" malformed "$DIRECTIVE_FETCH"
_eq "malformed: epic named" E-1 "$DIRECTIVE_EPIC"
_eq "malformed: no field" "" "$DIRECTIVE_BRANCH$DIRECTIVE_MERGE_POLICY$DIRECTIVE_UAT_POLICY$DIRECTIVE_BASE"
# Slice 6b: the block's hash (only the hash, never the text), one per
# version: the same block gives the same hash, another block another.
if [[ "$DIRECTIVE_BLOCK_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  _ok "malformed: block hash printed"
else
  _bad "malformed: block hash printed ($DIRECTIVE_BLOCK_SHA256)"
fi
BAD_SHA="$DIRECTIVE_BLOCK_SHA256"
_run "$TMP/bad.json"
_read
_eq "malformed: same block, same hash" "$BAD_SHA" "$DIRECTIVE_BLOCK_SHA256"
_issue "$(jq -n --arg d "${BLOCK/on-all-children-done/yolo}" \
  '{id: "e-1", identifier: "E-1", title: "e", description: $d}')" >"$TMP/bad2.json"
_run "$TMP/bad2.json"
_read
_eq "malformed: other block: state" malformed "$DIRECTIVE_FETCH"
if [ -n "$DIRECTIVE_BLOCK_SHA256" ] && [ "$DIRECTIVE_BLOCK_SHA256" != "$BAD_SHA" ]; then
  _ok "malformed: other block, other hash"
else
  _bad "malformed: other block, other hash ($DIRECTIVE_BLOCK_SHA256)"
fi

# A branch value with shell text fails the checker: malformed, never printed.
_issue "$(jq -n --arg d "${BLOCK/epic\/e-1-thing/epic\/\$(touch $TMP/pwned)}" \
  '{id: "e-1", identifier: "E-1", title: "e", description: $d}')" >"$TMP/evil.json"
_run "$TMP/evil.json"
_read
_eq "shell text: malformed" malformed "$DIRECTIVE_FETCH"
if [ -e "$TMP/pwned" ]; then _bad "shell text: ran"; else _ok "shell text: nothing ran"; fi
if grep -q 'touch' <<<"$OUT"; then _bad "shell text: printed"; else _ok "shell text: not printed"; fi

echo '{"data": {"issue": null}}' >"$TMP/none.json"
_run "$TMP/none.json"
_read
_eq "failed: exit 0" 0 "$RC"
_eq "failed: state" failed "$DIRECTIVE_FETCH"
_eq "failed: no epic" "" "$DIRECTIVE_EPIC"

echo 'not json' >"$TMP/junk.json"
_run "$TMP/junk.json"
_read
_eq "junk answer: failed" failed "$DIRECTIVE_FETCH"

# A parent identifier that is not a plain ticket id is not trusted.
_issue '{"id": "e 1;x", "identifier": null, "title": "e", "description": "x"}' >"$TMP/oddid.json"
_run "$TMP/oddid.json"
_read
_eq "odd parent id: failed" failed "$DIRECTIVE_FETCH"

# A helper missing from the sourced files is `failed`, never `absent`
# (review 6A-5): without planned-ticket-check.sh the checker would read a
# parent that carries a directive as one with no block.
cp -R "$LIB_DIR" "$TMP/lib-nohelper"
rm -f "$TMP/lib-nohelper/planned-ticket-check.sh"
: >"$TMP/calls"
OUT=$(env -i PATH="$TMP/bin:$PATH" HOME="$TMP/home" LINEAR_API_KEY=test-key \
  LINEAR_MAX_RETRIES=1 DF_TEST_BODY="$TMP/ok.json" DF_TEST_CALLS="$TMP/calls" \
  bash "$TMP/lib-nohelper/directive-fetch.sh" TST-7 2>"$TMP/err")
RC=$?
_read
_eq "missing section helper: exit 0" 0 "$RC"
_eq "missing section helper: failed" failed "$DIRECTIVE_FETCH"
_eq "missing section helper: no tracker call" 0 "$(wc -l <"$TMP/calls" | tr -d ' ')"
if grep -q '_extract_md_section not defined' "$TMP/err"; then
  _ok "missing section helper: named"
else
  _bad "missing section helper: named ($(cat "$TMP/err"))"
fi

# The same for the checker's enum and timestamp helpers (review 6a round 2):
# without them every field reads as invalid, never as absent, but a missing
# one is still `failed` before any tracker call.
cp -R "$LIB_DIR" "$TMP/lib-noenum"
printf '\nunset -f _validate_enum\n' >>"$TMP/lib-noenum/planned-ticket-check.sh"
: >"$TMP/calls"
OUT=$(env -i PATH="$TMP/bin:$PATH" HOME="$TMP/home" LINEAR_API_KEY=test-key \
  LINEAR_MAX_RETRIES=1 DF_TEST_BODY="$TMP/ok.json" DF_TEST_CALLS="$TMP/calls" \
  bash "$TMP/lib-noenum/directive-fetch.sh" TST-7 2>"$TMP/err")
_read
_eq "missing enum helper: failed" failed "$DIRECTIVE_FETCH"
_eq "missing enum helper: no tracker call" 0 "$(wc -l <"$TMP/calls" | tr -d ' ')"
if grep -q '_validate_enum not defined' "$TMP/err"; then
  _ok "missing enum helper: named"
else
  _bad "missing enum helper: named ($(cat "$TMP/err"))"
fi
cp -R "$LIB_DIR" "$TMP/lib-notime"
printf '\nunset -f _validate_iso8601\n' >>"$TMP/lib-notime/planned-ticket-check.sh"
: >"$TMP/calls"
OUT=$(env -i PATH="$TMP/bin:$PATH" HOME="$TMP/home" LINEAR_API_KEY=test-key \
  LINEAR_MAX_RETRIES=1 DF_TEST_BODY="$TMP/ok.json" DF_TEST_CALLS="$TMP/calls" \
  bash "$TMP/lib-notime/directive-fetch.sh" TST-7 2>"$TMP/err")
_read
_eq "missing timestamp helper: failed" failed "$DIRECTIVE_FETCH"
if grep -q '_validate_iso8601 not defined' "$TMP/err"; then
  _ok "missing timestamp helper: named"
else
  _bad "missing timestamp helper: named ($(cat "$TMP/err"))"
fi

# ── usage ──────────────────────────────────────────────────────────────────
_run "$TMP/ok.json" '-x;rm'
_eq "bad ticket id: exit 2" 2 "$RC"
_eq "bad ticket id: no tracker call" 0 "$(wc -l <"$TMP/calls" | tr -d ' ')"
_run "$TMP/ok.json" ''
_eq "no ticket id: exit 2" 2 "$RC"

# The lib is sourced by nothing: running it is the only use, and sourcing
# it runs nothing.
OUT=$(bash -c 'source "$1"; declare -F directive_fetch_main >/dev/null && echo defined' _ "$FETCH" 2>/dev/null)
_eq "sourcing runs nothing" defined "$OUT"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
